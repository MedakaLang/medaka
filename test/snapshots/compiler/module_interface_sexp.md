# META
source_lines=992
stages=DESUGAR,MARK
# SOURCE
-- A module's interface as a file: `ModuleInterface` written as an `SExp` per
-- section and read back, framed by `types.interface_frame`.
--
-- The header carries the module's `FileKey`, field by field, and the writer's
-- high-water (the largest existential or pattern-authority id its sections hold),
-- so a reader knows what the file was written for before it
-- looks at a section:
--   (medaka-module <version> (module <id>) (source <digest>)
--     (imports ((<module> <digest>) ...)) (prelude (<digest> ...))
--     (compiler <identity>) (format <n>) (high <n>) (sections <n>)
--     (digest <hex>))
-- The key is a function of the module's import closure, never of a process: it
-- holds digests, no serial and no path.  A section is one interface valid under
-- the joins it lists (the join is a section tag, not a key field), one line per
-- section:
--   (section (joins (<join> ...)) <interface>)   a join is a list of `atom`
--   (module-interface <field> x21)               `ModuleInterface`, field
--                                                order, less what is below
-- The header's digest covers the line after it, the index, and nothing else:
--   (index <n> <high> (carried <length> <sha256>) (entry <joins> <length> <sha256>) ...)
-- followed by the carried block and then the `n` section lines.  The index repeats
-- the header's high-water so that the digest covers it: a reader refuses a header
-- whose `(high n)` is not the index's.  An entry's joins are the section's, its
-- length is the section line's byte length and its digest that line's SHA-256.
-- The carried block is the raw-tree diagnostics of the module's own body (guard and
-- clause exhaustiveness, `deriving`, prelude-method shadows), a function of the
-- module's source and import closure, so one per file and not one per join:
--   (carried (<tcdiag> ...))                    empty, with length 0, when there are none
-- A reader that wants one section checks the header, the index and that section,
-- and hashes nothing else; one that wants the block checks the same and the block.
-- Not written, and read back as the receiver's or as empty: the key and its text
-- (the receiver's own `ModuleKey`), the serial (a process-global count, minted
-- afresh on read), `miPrivate` (read only for the subject of a test sibling),
-- `miEvTable` (a graph-dependent table no diagnostics reader reads),
-- `miInvocationView` (read only for a module in the capture set, which is never
-- served from a file) and `miTrees` (no file holds trees).
-- Every number in an interface is a plain integer: binder and evidence ordinals
-- are process-global values this codec neither relocates nor interprets, and the
-- header's high-water is returned for the caller to raise its counters with.  A
-- quantified id is not counted: it is replaced by a fresh variable when a scheme is
-- instantiated (`tc_unify.mdk:instantiate`).
-- The scheme-level nodes are `types.interface_sexp`'s; the others are written here:
--   (moddiags <id> (<binding> ...) (<tcdiag> ...) (<tcdiag> ...))
--   (tcdiag <code> <severity> <loc-opt> <message> <opt> <fix-opt>)
--   (loc <file> <int> <int> <int> <int>)      a fix is a `(<loc> <text>)` pair
--   (export <pub> <alt> <extern> <dictionary>)   `FrozenExport`
--   none | (some <pub>) | same                the <alt>: `same` is the standalone
--                                             alternative that renders as <pub>
--   (grant <arity> (<name> ...) <tails>)      `MethodGrant`
--   (<id> <name> <type> (<type>?) <bool>)     `BinderRow`; an id of module
--                                             `""` is its bare ordinal
-- A file whose key the reader's gate calls stale is refused before its digest
-- is checked and before any section is decoded.  A reader returns `Err`, never a
-- partial value, for a stale key, a lying digest, a torn or extended text, a
-- version other than `moduleFormatVersion`, an unknown tag or a truncated list;
-- the facts doors' reader (`factsSectionReader`) is the exception inside the two
-- fields it steps over: there a malformed node is not seen, and it returns `Ok`
-- with both fields empty.
-- What a section reader (`decodeModuleSectionGated`, over the full reader; the
-- facts doors serve through `factsSectionReader`) guarantees: the header, the
-- index, the file's length and the chosen section are intact.  It never hashes
-- the other sections, so one whose bytes lie is not noticed there;
-- `decodeModuleFileGated` verifies every section and refuses such a file.
import frontend.ast.{BinderId(..), Loc(..)}
import frontend.ast_codec.{sexpBinderId}
import list.{mapAccum}
import string as S
import support.diag_codes.{codeOfText, codeText}
import support.sexp_value.{
  SExp(..), SexpCursor, SexpError(..), atomBool, atomInt, cursorAtEnd,
  cursorAtom, cursorClose, cursorOf, cursorOffset, cursorOpen, cursorPeek,
  cursorSkip, cursorSkipText, expectAtom, isCloseByte, parseSExp, renderSExp
}
import types.effect_rows.{Atom}
import types.interface_frame as F
import types.interface_ids.{canonicalIds, effIdsTag}
import types.interface_frame.{
  InterfaceFault(..), framedFilePrefix, openFramed, openFramedPrefix, sha256Hex,
  verifyDigest
}
import types.interface_sexp.{
  Reader, at, atomSExp, decCtorPop, decDataCtors, decDeclared, decDeclaredQual,
  decDispatch, decFunSlots, decFunSlotsQual, decJoins, decMethodSlots,
  decMethodSlotsQual, decPairAtoms, decRecordPop, decStoredRows, pairAtoms,
  boolNode, bindingUnder, bindingSExp, cDeclaredPrefixSExp, dataVisSExp,
  ifaceRefSExp, intNode, listOfSExp, listSExp, methodPredicateSlotSExp, misfit,
  optionOfSExp, optionSExp, pairOfSExp, pairSExp, predicateSlotSExp,
  pubSchemeUnder, pubSchemeSExp, recordInfoSExp, refuse, spellingPopSExp,
  storedRowsSExp, tabKeySExp, tagged, tripleSExp, variantSExp, vecOblUnder,
  vecOblSExp, withoutPaths
}
import types.module_interface.{
  FileKey(..), FrozenExport(..), ModuleInterface(..), ModuleKey(..),
  freshModuleSerial, moduleKeyText
}
import types.prelude_interface.{joinKey}
import types.publish.{ModDiags, PubScheme, TcDiag(..), Behind(..)}
import types.runtime_types.{
  BinderRow(..), RuntimeType, runtimeTypeFromName, runtimeTypeName
}
import types.tc_types.{MethodGrant(..), PublishedInvocationView(..)}

-- ── the value ───────────────────────────────────────────────────────────────

-- One interface of a file, with the IO joins it is valid under.
public export data ModuleSection = ModuleSection {
  msJoins : List (List Atom),
  msInterface : ModuleInterface,
}

-- Facts-only and tree files share a keyed, indexed container. The section
-- reader owns the bytes checked by each index entry's digest.
public export data ModuleFileCodec = ModuleFileCodec {
  mfTag : String,
  -- The text of an interface in a section: all of the section but its joins.
  mfBody : ModuleInterface -> String,
  -- The section of the joins it is given over a text `mfBody` gave.
  mfLine : List (List Atom) -> String -> String,
  mfDecode : SectionReader,
}

-- A reader of one section line [text] of a facts file, over the receiver's
-- [key], whose refusals are named under [path].
export type SectionReader = ModuleKey -> String -> String -> Result InterfaceFault ModuleSection

-- The facts file's codec as the writer uses it.  A decoder names the section
-- reader it reads with through `factsFileCodecReading`.
export
factsFileCodec : ModuleFileCodec
factsFileCodec = factsFileCodecReading fullSectionReader

-- The facts file's codec reading its sections with [reader].
export
factsFileCodecReading : SectionReader -> ModuleFileCodec
factsFileCodecReading reader = ModuleFileCodec {
  mfTag = fileTag,
  mfBody = sectionBody,
  mfLine = sectionLine,
  mfDecode = reader,
}

export
moduleFormatVersion : Int
moduleFormatVersion = 19

fileTag : String
fileTag = "medaka-module"

-- Whether [text] opens as a module interface file, whatever its format version.
export
isModuleFile : String -> Bool
isModuleFile text = S.startsWith "(\{fileTag} " text

-- ── writing ─────────────────────────────────────────────────────────────────

moduleHeaderFields : FileKey -> Int -> List SExp
moduleHeaderFields k high = [
  tagged "module" [SAtom k.fkModule],
  tagged "source" [SAtom k.fkSource],
  tagged "imports" [listSExp (pairSExp SAtom SAtom) k.fkImports],
  tagged "prelude" [listSExp SAtom k.fkPrelude],
  tagged "compiler" [SAtom k.fkCompiler],
  tagged "format" [intNode k.fkFormat],
  tagged "high" [intNode high],
]

locNode : Loc -> SExp
locNode (Loc file a b c d) =
  tagged "loc" [SAtom file, intNode a, intNode b, intNode c, intNode d]

diagNode : TcDiag -> SExp
diagNode (TcDiag code severity loc message help fix behind) =
  tagged
    "tcdiag"
    ([
        SAtom (codeText code),
        intNode severity,
        optionSExp locNode loc,
        SAtom message,
        optionSExp SAtom help,
        optionSExp (pairSExp locNode SAtom) fix,
      ]
      ++ placesNodes behind)

-- The other places of a folded report.  The types of a clash are for the fold of the
-- module's own check, which is over, so they are not kept.
placesNodes : Behind -> List SExp
placesNodes (TcAlsoAt clause others) = [SAtom clause, listSExp diagNode others]
placesNodes (TcClash _) = []
placesNodes TcAlone = []

-- The carried block's line: none for no diagnostics.
export
carriedText : List TcDiag -> String
carriedText [] = ""
carriedText diags =
  renderSExp (tagged "carried" [listSExp diagNode diags]) ++ "\n"

modDiagsNode : ModDiags -> SExp
modDiagsNode (mid, (schemes, errs, warns)) = tagged "moddiags" [
  SAtom mid,
  listSExp (b => bindingSExp (fst b) (snd b)) schemes,
  listSExp diagNode errs,
  listSExp diagNode warns,
]

exportNode : FrozenExport -> SExp
exportNode fe =
  let scheme = pubSchemeSExp fe.feScheme
  tagged "export" [
    scheme,
    standaloneNode scheme fe.feStandalone,
    boolNode fe.feExtern,
    boolNode fe.feDictionary,
  ]

-- An export's standalone alternative beside its scheme's node [scheme]: the atom
-- `same` when it renders as the scheme does, `none` or `(some <pub>)` otherwise.
standaloneNode : SExp -> Option PubScheme -> SExp
standaloneNode scheme (Some alt) =
  let node = pubSchemeSExp alt
  if node == scheme then SAtom "same" else tagged "some" [node]
standaloneNode _ None = SAtom "none"

export
grantNode : MethodGrant -> SExp
grantNode g = tagged "grant" [
  intNode g.mgArity,
  listSExp SAtom g.mgNames,
  intNode g.mgTails,
]

binderNode : BinderRow -> SExp
binderNode row = SList [
  sexpBinderId row.brId,
  SAtom row.brName,
  SAtom (runtimeTypeName row.brType),
  optionList (map (t => SAtom (runtimeTypeName t)) row.brReturns),
  boolNode row.brSigned,
]

-- A binder's return type is a list of at most one element, not `optionSExp`'s
-- none/some pair: `decBinder` reads it back with the list reader.
optionList : Option SExp -> SExp
optionList None = SList []
optionList (Some x) = SList [x]

-- A constructor pattern over every field, so a field added to the record is a
-- build error here until it has an arm.  The fields the module header notes as
-- not written are bound to `_`.
interfaceNode : ModuleInterface -> SExp
interfaceNode (ModuleInterface _key _keyText _serial _content row exports _private dispatchIdx dataCtors ctorPop recordPop funSlots funSlotsQual declared declaredQual methodSlots methodSlotsQual schemeObls existentials patternAuth anyEx _evTable binders topIds grants sticky storedReads _view _trees) = tagged
  "module-interface"
  [
    modDiagsNode row,
    listSExp (pairSExp SAtom exportNode) exports,
    listSExp (pairSExp (pairSExp ifaceRefSExp SAtom) intNode) dispatchIdx,
    listSExp
      (pairSExp
        tabKeySExp
        (tripleSExp dataVisSExp (listSExp SAtom) (listSExp variantSExp)))
      dataCtors,
    spellingPopSExp pubSchemeSExp ctorPop,
    spellingPopSExp recordInfoSExp recordPop,
    listSExp (pairSExp SAtom (listSExp predicateSlotSExp)) funSlots,
    listSExp (pairSExp pairAtoms (listSExp predicateSlotSExp)) funSlotsQual,
    listSExp (pairSExp SAtom cDeclaredPrefixSExp) declared,
    listSExp (pairSExp pairAtoms cDeclaredPrefixSExp) declaredQual,
    listSExp (pairSExp SAtom (listSExp methodPredicateSlotSExp)) methodSlots,
    listSExp
      (pairSExp pairAtoms (listSExp methodPredicateSlotSExp))
      methodSlotsQual,
    listSExp (pairSExp pairAtoms (listSExp vecOblSExp)) schemeObls,
    listSExp intNode existentials,
    listSExp intNode patternAuth,
    boolNode anyEx,
    listSExp binderNode binders,
    listSExp (pairSExp SAtom (listSExp intNode)) topIds,
    listSExp (pairSExp SAtom grantNode) grants,
    listSExp (pairSExp SAtom diagNode) sticky,
    storedRowsSExp storedReads,
  ]

-- What an importer's check observes of [mi], as text: its interface without
-- the binder rows, the diagnostics and the diagnostics row's schemes, which no
-- importer reads (a check's row holds the scheme of every binding of the
-- module, the ones it does not export among them, for the report of a module
-- checked as an entry), with every variable id renamed by first appearance
-- (`interface_ids.canonicalIds`) and a sticky diagnostic without its location.
-- Two checks of a module give one text exactly when they leave its importers
-- the same interface.
export
observedInterfaceText : ModuleInterface -> String
observedInterfaceText mi =
  let (mid, _) = mi.miRow
  let effIds = ids => tagged effIdsTag [listSExp intNode ids]
  renderSExp
    (canonicalIds
      (tagged "observed" [
        interfaceNode { mi |
          miRow = (mid, ([], [], [])),
          miBinders = [],
          miExistentials = [],
          miPatternAuth = [],
          miTopIds = [],
          miSticky = [],
        },
        effIds mi.miExistentials,
        effIds mi.miPatternAuth,
        listSExp (pairSExp SAtom effIds) mi.miTopIds,
        listSExp (pairSExp SAtom stickyNode) mi.miSticky,
      ]))

stickyNode : TcDiag -> SExp
stickyNode (TcDiag code severity _ message _ _ _) =
  SList [SAtom (codeText code), intNode severity, SAtom message]

-- The identity of a module whose declarations as an importer reads them have
-- the digest [decls], whose check left the interface text [observed]
-- (`observedInterfaceText`), and whose imports have the identities [imports]:
-- what `ModuleInterface.miContent` holds.
export
observedIdentity : String -> String -> List (String, String) -> String
observedIdentity decls observed imports =
  sha256Hex
    (S.join
      "\n"
      ("mdk-observed-1"
        :: decls
        :: sha256Hex observed
        :: map ((i, ident) => "\{i}=\{ident}") imports))

sectionBody : ModuleInterface -> String
sectionBody mi = renderSExp (interfaceNode mi)

joinsNode : List (List Atom) -> SExp
joinsNode joins = tagged "joins" [listSExp (listSExp atomSExp) joins]

-- The line `renderSExp` writes for the node `section` of [joins] and the
-- interface whose text is [body]: a list is written as its items with one
-- space between them.
sectionLine : List (List Atom) -> String -> String
sectionLine joins body = "(section \{renderSExp (joinsNode joins)} \{body})\n"

-- The index line of the sections [lines], each the joins and the text of one,
-- under the writer's high-water [high], with the carried block [carried] (its
-- text).
indexLine : Int -> String -> List (List (List Atom), String) -> String
indexLine high carried lines =
  renderSExp
      (tagged
        "index"
        (intNode (length lines)
          :: intNode high
          :: tagged "carried" [
            intNode (S.byteLength carried),
            SAtom (sha256Hex carried),
          ]
          :: map
            ((joins, text) => tagged "entry" [
              joinsNode joins,
              intNode (S.byteLength text),
              SAtom (sha256Hex text),
            ])
            lines))
    ++ "\n"

-- The file for [sections] under [key], whose existential and pattern-authority ids
-- are all at most [high].
export
encodeModuleFile : FileKey -> Int -> List ModuleSection -> String
encodeModuleFile = encodeModuleFileWith factsFileCodec

export
encodeModuleFileWith : ModuleFileCodec ->
  FileKey ->
  Int ->
  List ModuleSection ->
  String
encodeModuleFileWith codec key high = encodeModuleFileCarrying codec key high []

-- `encodeModuleFileWith` with the carried block [carried] in the file.
export
encodeModuleFileCarrying : ModuleFileCodec ->
  FileKey ->
  Int ->
  List TcDiag ->
  List ModuleSection ->
  String
encodeModuleFileCarrying codec key high carried sections =
  encodeModuleFileOf
    codec
    key
    high
    (carriedText carried)
    (map (s => (s.msJoins, codec.mfBody s.msInterface)) sections)

-- `encodeModuleFileCarrying` for what is already written: [block] is the
-- carried block (`carriedText`), and each of [bodies] is the joins of a section
-- and the text `codec.mfBody` gave for its interface.  A writer that compares
-- two sections by their text writes each once.
export
encodeModuleFileOf : ModuleFileCodec ->
  FileKey ->
  Int ->
  String ->
  List (List (List Atom), String) ->
  String
encodeModuleFileOf codec key high block bodies =
  let lines = map ((joins, body) => (joins, codec.mfLine joins body)) bodies
  framedFilePrefix
    codec.mfTag
    moduleFormatVersion
    (moduleHeaderFields key high
      ++ [tagged "sections" [intNode (length lines)]])
    (indexLine high block lines)
    (block ++ stringJoin "" (map snd lines))

-- ── reading ─────────────────────────────────────────────────────────────────

decLoc : Reader Loc
decLoc path (SList [SAtom "loc", f, a, b, c, d]) = do
  file <- expectAtom (at path "loc" 1) f
  a1 <- atomInt (at path "loc" 2) a
  b1 <- atomInt (at path "loc" 3) b
  c1 <- atomInt (at path "loc" 4) c
  d1 <- atomInt (at path "loc" 5) d
  Ok (Loc file a1 b1 c1 d1)
decLoc path node = misfit path [("loc", 5)] node

decDiag : Reader TcDiag
decDiag path (SList ((SAtom "tcdiag") :: c :: s :: l :: m :: h :: f :: places)) =
  do
    name <- expectAtom (at path "tcdiag" 1) c
    code <- match codeOfText name
      Some known => Ok known
      None => refuse (at path "tcdiag" 1) c "not a live diagnostic code"
    severity <- atomInt (at path "tcdiag" 2) s
    loc <- optionOfSExp decLoc (at path "tcdiag" 3) l
    message <- expectAtom (at path "tcdiag" 4) m
    help <- optionOfSExp expectAtom (at path "tcdiag" 5) h
    fix <- optionOfSExp (pairOfSExp decLoc expectAtom) (at path "tcdiag" 6) f
    behind <- match places
      [] => Ok TcAlone
      [clause, others] =>
        map2
          TcAlsoAt
          (expectAtom (at path "tcdiag" 7) clause)
          (listOfSExp decDiag (at path "tcdiag" 8) others)
      _ =>
        refuse path (SList places) "expected no places, or a clause and a list"
    Ok (TcDiag code severity loc message help fix behind)
decDiag path node = misfit path [("tcdiag", 6)] node

decModDiags : Reader ModDiags
decModDiags path (SList [SAtom "moddiags", m, ss, es, ws]) = do
  mid <- expectAtom (at path "moddiags" 1) m
  schemes <- listOfSExp bindingUnder (at path "moddiags" 2) ss
  errs <- listOfSExp decDiag (at path "moddiags" 3) es
  warns <- listOfSExp decDiag (at path "moddiags" 4) ws
  Ok (mid, (schemes, errs, warns))
decModDiags path node = misfit path [("moddiags", 4)] node

-- A standalone alternative: `none`, `(some <pub>)`, or `same` for [scheme] itself.
decStandalone : PubScheme -> Reader (Option PubScheme)
decStandalone scheme _ (SAtom "same") = Ok (Some scheme)
decStandalone _ _ (SAtom "none") = Ok None
decStandalone _ path (SList [SAtom "some", x]) =
  map Some (pubSchemeUnder (at path "some" 1) x)
decStandalone _ path node =
  misfit path [("none", 0), ("same", 0), ("some", 1)] node

decExport : Reader FrozenExport
decExport path (SList [SAtom "export", s, alt, ext, dict]) = do
  scheme <- pubSchemeUnder (at path "export" 1) s
  standalone <- decStandalone scheme (at path "export" 2) alt
  isExtern <- atomBool (at path "export" 3) ext
  dictionary <- atomBool (at path "export" 4) dict
  Ok FrozenExport {
    feScheme = scheme,
    feStandalone = standalone,
    feExtern = isExtern,
    feDictionary = dictionary,
  }
decExport path node = misfit path [("export", 4)] node

export
decGrant : Reader MethodGrant
decGrant path (SList [SAtom "grant", a, ns, t]) = do
  arity <- atomInt (at path "grant" 1) a
  names <- listOfSExp expectAtom (at path "grant" 2) ns
  tails <- atomInt (at path "grant" 3) t
  Ok MethodGrant { mgArity = arity, mgNames = names, mgTails = tails }
decGrant path node = misfit path [("grant", 3)] node

decBinderId : Reader BinderId
decBinderId path (SAtom n) = map (BinderId "") (atomInt path (SAtom n))
decBinderId path (SList [SAtom m, n]) = map (BinderId m) (atomInt path n)
decBinderId path node = refuse path node "expected a binder id"

decRuntimeType : Reader RuntimeType
decRuntimeType path node = do
  name <- expectAtom path node
  match runtimeTypeFromName name
    Some t => Ok t
    None => refuse path node "unknown runtime type"

decBinder : Reader BinderRow
decBinder path (SList [i, n, t, r, s]) = do
  bid <- decBinderId (at path "binder" 1) i
  name <- expectAtom (at path "binder" 2) n
  ty <- decRuntimeType (at path "binder" 3) t
  returns <- listOfSExp decRuntimeType (at path "binder" 4) r
  signed <- atomBool (at path "binder" 5) s
  returned <- match returns
    [] => Ok None
    [x] => Ok (Some x)
    _ => refuse (at path "binder" 4) r "expected at most one type"
  Ok BinderRow {
    brId = bid,
    brName = name,
    brType = ty,
    brReturns = returned,
    brSigned = signed,
  }
decBinder path node = refuse path node "expected a binder row of five fields"

-- The interface of a section, over the receiver's own key and a serial minted for
-- it: the serial is the receiver's identity for this interface, never the
-- writer's.  The three fields a file does not hold are read back empty.
decInterface : ModuleKey -> Reader ModuleInterface
decInterface key path (SList [SAtom "module-interface", n1, n2, n3, n4, n5, n6, n7, n8, n9, n10, n11, n12, n13, n14, n15, n16, n17, n18, n19, n20, n21]) =
  do
    let p = at path "module-interface"
    row <- decModDiags (p 1) n1
    exports <- listOfSExp (pairOfSExp expectAtom decExport) (p 2) n2
    dispatchIdx <- decDispatch (p 3) n3
    dataCtors <- decDataCtors (p 4) n4
    ctorPop <- decCtorPop (p 5) n5
    recordPop <- decRecordPop (p 6) n6
    funSlots <- decFunSlots (p 7) n7
    funSlotsQual <- decFunSlotsQual (p 8) n8
    declared <- decDeclared (p 9) n9
    declaredQual <- decDeclaredQual (p 10) n10
    methodSlots <- decMethodSlots (p 11) n11
    methodSlotsQual <- decMethodSlotsQual (p 12) n12
    schemeObls <- listOfSExp
      (pairOfSExp decPairAtoms (listOfSExp vecOblUnder))
      (p 13)
      n13
    existentials <- listOfSExp atomInt (p 14) n14
    patternAuth <- listOfSExp atomInt (p 15) n15
    anyEx <- atomBool (p 16) n16
    binders <- listOfSExp decBinder (p binderField) n17
    topIds <- listOfSExp (pairOfSExp expectAtom (listOfSExp atomInt)) (p 18) n18
    grants <- listOfSExp (pairOfSExp expectAtom decGrant) (p 19) n19
    sticky <- listOfSExp (pairOfSExp expectAtom decDiag) (p 20) n20
    storedReads <- decStoredRows (p 21) n21
    Ok ModuleInterface {
      miKey = key,
      miKeyText = moduleKeyText key,
      miSerial = freshModuleSerial (),
      miContent = "",
      miRow = row,
      miExports = exports,
      miPrivate = [],
      miDispatchIdx = dispatchIdx,
      miDataCtors = dataCtors,
      miCtorPop = ctorPop,
      miRecordPop = recordPop,
      miFunSlots = funSlots,
      miFunSlotsQual = funSlotsQual,
      miDeclared = declared,
      miDeclaredQual = declaredQual,
      miMethodSlots = methodSlots,
      miMethodSlotsQual = methodSlotsQual,
      miSchemeOblsQual = schemeObls,
      miExistentials = existentials,
      miPatternAuth = patternAuth,
      miAnyExistentials = anyEx,
      miEvTable = [],
      miBinders = binders,
      miTopIds = topIds,
      miMethodGrants = grants,
      miSticky = sticky,
      miStoredReads = storedReads,
      miInvocationView = PublishedInvocationView [] [] [],
      miTrees = None,
    }
decInterface _ path node = misfit path [("module-interface", 21)] node

decSection : ModuleKey -> Reader ModuleSection
decSection key path (SList [SAtom "section", js, i]) = do
  joins <- decJoins (at path "section" 1) js
  value <- decInterface key (at path "section" 2) i
  Ok ModuleSection { msJoins = joins, msInterface = value }
decSection _ path node = misfit path [("section", 2)] node

-- Every field of the section, decoded: the reader of every door but the facts
-- doors.
export
fullSectionReader : SectionReader
fullSectionReader key path text = mapErr Malformed (do
  node <- parseSExp text
  decSection key path node)

-- The facts doors' reader (`check`, `check --json`, the MCP check tool and
-- `run --engine vm`, through `interface_files.readSeedSection`).  It steps over
-- two fields without building them and gives each the empty value
-- `decInterface` gives a field no file holds:
--   the diagnostics row's scheme list, read back as `[]`: its only readers are
--   keyed by the entry module (`typecheck.setMainSchemeIfEntry`,
--   `diagnostics.publishedEntrySchemes`), which is never served from a file,
--   and `publish.graphCells` finds no live cell in a scheme decoded from one;
--   the binder rows (`miBinders`), read back as `[]`: their only reader is
--   `cpBinders` (the tree drives and `interface write`), and the VM's policy
--   empties them before replay (`serve_policy.fileServed`).
-- A section it refuses is read again by `fullSectionReader`, whose refusal it
-- returns; a malformed node inside a field it steps over is not seen.
export
factsSectionReader : SectionReader
factsSectionReader key path text = match skimSection key path text
  Ok section => Ok section
  Err _ => fullSectionReader key path text

-- The interface field that holds the binder rows, and the first field after the
-- diagnostics row: the positions `decInterface` reads and `skimSection` steps
-- over.
binderField : Int
binderField = 17

firstSkimmedField : Int
firstSkimmedField = 2

-- The section of [text] with the diagnostics row's schemes and the binder rows
-- stepped over: every other node is parsed from its own slice of the text.
skimSection : ModuleKey -> String -> String -> Result SexpError ModuleSection
skimSection key path text =
  let cur = cursorOf text
  cursorOpen cur
  let sectionTag = cursorAtom cur
  let joins = cursorSkipText cur
  cursorOpen cur
  let interfaceTag = cursorAtom cur
  cursorOpen cur
  let rowTag = cursorAtom cur
  let rowId = cursorAtom cur
  cursorSkip cur
  let errs = cursorSkipText cur
  let warns = cursorSkipText cur
  cursorClose cur
  let fields = skimFields cur firstSkimmedField
  cursorClose cur
  cursorClose cur
  if not (cursorAtEnd cur) then
    Err SexpError {
      seOffset = cursorOffset cur,
      sePath = path,
      seWhat = "not a section the facts reader can step through",
    }
  else do
    joinsNode <- parseSExp joins
    errsNode <- parseSExp errs
    warnsNode <- parseSExp warns
    rest <- fields
    let row = SList [SAtom rowTag, SAtom rowId, SList [], errsNode, warnsNode]
    decSection
      key
      path
      (SList [
        SAtom sectionTag,
        joinsNode,
        SList (SAtom interfaceTag :: row :: rest),
      ])

-- The interface's fields from field [i] to its close, each parsed from its own
-- slice of the text, the binder rows stepped over and read as `()`.
skimFields : SexpCursor -> Int -> Result SexpError (List SExp)
skimFields cur i =
  let c = cursorPeek cur
  if c < 0 || isCloseByte c then
    Ok []
  else if i == binderField then
    cursorSkip cur
    map (SList [] :: _) (skimFields cur (i + 1))
  else do
    node <- parseSExp (cursorSkipText cur)
    rest <- skimFields cur (i + 1)
    Ok (node :: rest)

-- The file key of the header's fields, the writer's high-water and the section
-- count after it.
readHeaderFields : List SExp -> Result SexpError (FileKey, Int, Int)
readHeaderFields [SList [SAtom "module", m], SList [SAtom "source", s], SList [SAtom "imports", imps], SList [SAtom "prelude", pre], SList [SAtom "compiler", c], SList [SAtom "format", f], SList [SAtom "high", h], SList [SAtom "sections", n]] =
  do
    modId <- expectAtom "header/module" m
    source <- expectAtom "header/source" s
    imports <- listOfSExp decPairAtoms "header/imports" imps
    prelude <- listOfSExp expectAtom "header/prelude" pre
    compiler <- expectAtom "header/compiler" c
    format <- atomInt "header/format" f
    high <- atomInt "header/high" h
    count <- atomInt "header/sections" n
    Ok (
      FileKey {
        fkModule = modId,
        fkSource = source,
        fkImports = imports,
        fkPrelude = prelude,
        fkCompiler = compiler,
        fkFormat = format,
      },
      high,
      count,
    )
readHeaderFields _ = Err SexpError {
  seOffset = 0,
  sePath = "header",
  seWhat =
    "expected the module, source, imports, prelude, compiler, format, high and sections fields",
}

-- The component a key differs from [expected] in, if it does.  A compiler
-- identity missing on either side is never fresh: two unstamped compilers would
-- otherwise read each other's files as their own.
export
keyDifference : FileKey -> FileKey -> Option String
keyDifference expected k
  | k.fkModule /= expected.fkModule = Some "module"
  | k.fkSource /= expected.fkSource = Some "source"
  | k.fkImports /= expected.fkImports = Some "imports"
  | k.fkPrelude /= expected.fkPrelude = Some "prelude"
  | k.fkCompiler == "" || expected.fkCompiler == "" = Some "compiler"
  | k.fkCompiler /= expected.fkCompiler = Some "compiler"
  | k.fkFormat /= expected.fkFormat = Some "format"
  | otherwise = None

-- The fields between the version and the digest of a header.
headerFieldCount : Int
headerFieldCount = 8

-- The key a file's header claims, read off that line alone: the version and the
-- header's shape are checked, the digest and the sections are not.
export
readModuleFileKey : String -> Result InterfaceFault FileKey
readModuleFileKey = readModuleFileKeyWith factsFileCodec

export
readModuleFileKeyWith : ModuleFileCodec ->
  String ->
  Result InterfaceFault FileKey
readModuleFileKeyWith codec text = do
  (fields, _, _) <- openFramed
    codec.mfTag
    moduleFormatVersion
    headerFieldCount
    text
  (key, _, _) <- mapErr Malformed (readHeaderFields fields)
  Ok key

-- One index entry: the joins of a section, the byte length of its line and the
-- digest of that line, then where the section sits: its ordinal and its byte
-- offset from the end of the index.
data IndexEntry = IndexEntry {
  ieJoins : List (List Atom),
  ieLength : Int,
  ieDigest : String,
  ieOrdinal : Int,
  ieOffset : Int,
}

-- The byte length and digest of a section line, the nodes [n] and [d] at slots
-- [i] and [i + 1] of the entry [head], whose length may not be negative.
decLengthDigest : String ->
  String ->
  Int ->
  SExp ->
  SExp ->
  Result SexpError (Int, String)
decLengthDigest path head i n d = do
  len <- atomInt (at path head i) n
  digest <- expectAtom (at path head (i + 1)) d
  if len < 0 then
    refuse (at path head i) n "a negative length"
  else
    Ok (len, digest)

decEntry : Reader IndexEntry
decEntry path (SList [SAtom "entry", js, n, d]) = do
  joins <- decJoins (at path "entry" 1) js
  (len, digest) <- decLengthDigest path "entry" 2 n d
  Ok IndexEntry {
    ieJoins = joins,
    ieLength = len,
    ieDigest = digest,
    ieOrdinal = 0,
    ieOffset = 0,
  }
decEntry path node = misfit path [("entry", 3)] node

-- The carried block's byte length and digest, as the index lists them.
data CarriedEntry = CarriedEntry { ceLength : Int, ceDigest : String }

decCarried : Reader CarriedEntry
decCarried path (SList [SAtom "carried", n, d]) = do
  (len, digest) <- decLengthDigest path "carried" 1 n d
  Ok CarriedEntry { ceLength = len, ceDigest = digest }
decCarried path node = misfit path [("carried", 2)] node

-- The carried entry and the entries of the index line [prefix], whose count and
-- high-water the header says are [count] and [high].
readIndex : Int ->
  Int ->
  String ->
  Result SexpError (CarriedEntry, List IndexEntry)
readIndex high count prefix = do
  node <- parseSExp prefix
  match node
    SList ((SAtom "index") :: n :: h :: c :: entries) => do
      declared <- atomInt "index/index.1" n
      indexHigh <- atomInt "index/index.2" h
      carried <- withoutPaths (p => decCarried p c) "index/index.3"
      rows <- withoutPaths (p => listOfSExp decEntry p (SList entries)) "index"
      if declared /= count || length rows /= count then
        Err SexpError {
          seOffset = 0,
          sePath = "header/sections.1",
          seWhat =
            "header counts \{count} section(s), the index lists \{length rows}",
        }
      else if indexHigh /= high then
        Err SexpError {
          seOffset = 0,
          sePath = "header/high.1",
          seWhat =
            "header high-water \{high}, the index (which the digest covers) says \{indexHigh}",
        }
      else
        Ok (carried, snd (mapAccum placeEntry (0, carried.ceLength) rows))
    _ => misfit "index" [("index", 3)] node

-- [e] placed after the sections before it: [state] is their count and length.
placeEntry : (Int, Int) -> IndexEntry -> ((Int, Int), IndexEntry)
placeEntry (n, offset) e =
  ((n + 1, offset + e.ieLength), { e | ieOrdinal = n, ieOffset = offset })

-- The file's text after the index must be as long as the entries say, which
-- refuses a torn or extended file before any section is hashed.
checkLength : CarriedEntry ->
  List IndexEntry ->
  String ->
  Result InterfaceFault Unit
checkLength carried entries rest =
  let want = carried.ceLength + sum (map (e => e.ieLength) entries)
  let have = S.byteLength rest
  if want /= have then
    F.refuse
      "file"
      "the index lists \{want} byte(s) of sections, the file holds \{have}"
  else
    Ok ()

-- The section [e] of [rest], read once its text matches its digest and its joins
-- the index's.
readSection : ModuleFileCodec ->
  ModuleKey ->
  String ->
  IndexEntry ->
  Result InterfaceFault ModuleSection
readSection codec receiver rest e =
  let path = "file/\{e.ieOrdinal}"
  let text = stringSliceBytes e.ieOffset (e.ieOffset + e.ieLength) rest
  if sha256Hex text /= e.ieDigest then
    F.refuse path "the section does not match its digest"
  else do
    section <- withoutPaths (p => codec.mfDecode receiver p text) path
    if map joinKey section.msJoins /= map joinKey e.ieJoins then
      F.refuse path "the section's joins are not the index's"
    else
      Ok section

-- The carried block of [rest] (the text after the index), once its digest matches
-- the index's.
readCarried : CarriedEntry -> String -> Result InterfaceFault (List TcDiag)
readCarried carried rest
  | carried.ceLength == 0 = Ok []
  | otherwise =
    let text = stringSliceBytes 0 carried.ceLength rest
    if sha256Hex text /= carried.ceDigest then
      F.refuse "file/carried" "the carried block does not match its digest"
    else
      mapErr Malformed (do
        node <- parseSExp text
        match node
          SList [SAtom "carried", ds] =>
            withoutPaths (p => listOfSExp decDiag p ds) "carried"
          _ => misfit "carried" [("carried", 1)] node)

-- The writer's high-water, the index's carried entry and entries and the text
-- after the index, once [gate] has found the header's key fresh and the index
-- matches its digest.
openGated : ModuleFileCodec ->
  (FileKey -> Option String) ->
  String ->
  Result InterfaceFault (Int, CarriedEntry, List IndexEntry, String)
openGated codec gate text = do
  (fields, digest, prefix, rest) <- openFramedPrefix
    codec.mfTag
    moduleFormatVersion
    headerFieldCount
    text
  (key, high, count) <- mapErr Malformed (readHeaderFields fields)
  _ <- stale (gate key)
  _ <- verifyDigest digest prefix
  (carried, entries) <- mapErr Malformed (readIndex high count prefix)
  Ok (high, carried, entries, rest)

-- The writer's high-water and the file's sections, read over the receiver's
-- in-process [receiver] key, once [gate] has found the header's key fresh.  The
-- order is the version, the header, the gate, the index's digest, the file's
-- length, then each section's digest and its decode, so a stale key never has
-- its body decoded and no section is read unhashed.
export
decodeModuleFileGated : (FileKey -> Option String) ->
  ModuleKey ->
  String ->
  Result InterfaceFault (Int, List ModuleSection)
decodeModuleFileGated =
  decodeModuleFileGatedWith (factsFileCodecReading fullSectionReader)

export
decodeModuleFileGatedWith : ModuleFileCodec ->
  (FileKey -> Option String) ->
  ModuleKey ->
  String ->
  Result InterfaceFault (Int, List ModuleSection)
decodeModuleFileGatedWith codec gate receiver text = do
  (high, carried, entries, rest) <- openGated codec gate text
  _ <- checkLength carried entries rest
  _ <- readCarried carried rest
  sections <- traverse (readSection codec receiver rest) entries
  Ok (high, sections)

-- The writer's high-water and the one interface of the file valid under a join
-- [holds] accepts, read over the receiver's in-process [receiver] key once [gate]
-- has found the header's key fresh; `None` when no section lists such a join.  The
-- order is `decodeModuleFileGated`'s, but the index is the one digest checked
-- before the choice, and only the chosen section is hashed and decoded.
export
decodeModuleSectionGated : (FileKey -> Option String) ->
  (List (List Atom) -> Bool) ->
  ModuleKey ->
  String ->
  Result InterfaceFault (Int, Option ModuleInterface)
decodeModuleSectionGated =
  decodeModuleSectionGatedWith (factsFileCodecReading fullSectionReader)

export
decodeModuleSectionGatedWith : ModuleFileCodec ->
  (FileKey -> Option String) ->
  (List (List Atom) -> Bool) ->
  ModuleKey ->
  String ->
  Result InterfaceFault (Int, Option ModuleInterface)
decodeModuleSectionGatedWith codec gate holds receiver text = do
  (high, found) <- decodeModuleSectionCarriedWith codec gate holds receiver text
  Ok (high, map fst found)

-- `decodeModuleSectionGatedWith` with the file's carried block beside the
-- interface; the block is hashed and decoded only when a section is chosen.
export
decodeModuleSectionCarriedWith : ModuleFileCodec ->
  (FileKey -> Option String) ->
  (List (List Atom) -> Bool) ->
  ModuleKey ->
  String ->
  Result InterfaceFault (Int, Option (ModuleInterface, List TcDiag))
decodeModuleSectionCarriedWith codec gate holds receiver text = do
  (high, carried, entries, rest) <- openGated codec gate text
  match find (e => holds e.ieJoins) entries
    None => Ok (high, None)
    Some e => do
      _ <- checkLength carried entries rest
      section <- readSection codec receiver rest e
      diags <- readCarried carried rest
      Ok (high, Some (section.msInterface, diags))

-- `interface_frame.gated` over a `FileKey`: that gate is typed on `InterfaceKey`,
-- and this one has already run, so it takes the component it found.
stale : Option String -> Result InterfaceFault Unit
stale None = Ok ()
stale (Some component) = Err (StaleKey component)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" true) (mem "Loc" true))))
(DUse false (UseGroup ("frontend" "ast_codec") ((mem "sexpBinderId" false))))
(DUse false (UseGroup ("list") ((mem "mapAccum" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "codeOfText" false) (mem "codeText" false))))
(DUse false (UseGroup ("support" "sexp_value") ((mem "SExp" true) (mem "SexpCursor" false) (mem "SexpError" true) (mem "atomBool" false) (mem "atomInt" false) (mem "cursorAtEnd" false) (mem "cursorAtom" false) (mem "cursorClose" false) (mem "cursorOf" false) (mem "cursorOffset" false) (mem "cursorOpen" false) (mem "cursorPeek" false) (mem "cursorSkip" false) (mem "cursorSkipText" false) (mem "expectAtom" false) (mem "isCloseByte" false) (mem "parseSExp" false) (mem "renderSExp" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" false))))
(DUse false (UseAlias ("types" "interface_frame") "F"))
(DUse false (UseGroup ("types" "interface_ids") ((mem "canonicalIds" false) (mem "effIdsTag" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "InterfaceFault" true) (mem "framedFilePrefix" false) (mem "openFramed" false) (mem "openFramedPrefix" false) (mem "sha256Hex" false) (mem "verifyDigest" false))))
(DUse false (UseGroup ("types" "interface_sexp") ((mem "Reader" false) (mem "at" false) (mem "atomSExp" false) (mem "decCtorPop" false) (mem "decDataCtors" false) (mem "decDeclared" false) (mem "decDeclaredQual" false) (mem "decDispatch" false) (mem "decFunSlots" false) (mem "decFunSlotsQual" false) (mem "decJoins" false) (mem "decMethodSlots" false) (mem "decMethodSlotsQual" false) (mem "decPairAtoms" false) (mem "decRecordPop" false) (mem "decStoredRows" false) (mem "pairAtoms" false) (mem "boolNode" false) (mem "bindingUnder" false) (mem "bindingSExp" false) (mem "cDeclaredPrefixSExp" false) (mem "dataVisSExp" false) (mem "ifaceRefSExp" false) (mem "intNode" false) (mem "listOfSExp" false) (mem "listSExp" false) (mem "methodPredicateSlotSExp" false) (mem "misfit" false) (mem "optionOfSExp" false) (mem "optionSExp" false) (mem "pairOfSExp" false) (mem "pairSExp" false) (mem "predicateSlotSExp" false) (mem "pubSchemeUnder" false) (mem "pubSchemeSExp" false) (mem "recordInfoSExp" false) (mem "refuse" false) (mem "spellingPopSExp" false) (mem "storedRowsSExp" false) (mem "tabKeySExp" false) (mem "tagged" false) (mem "tripleSExp" false) (mem "variantSExp" false) (mem "vecOblUnder" false) (mem "vecOblSExp" false) (mem "withoutPaths" false))))
(DUse false (UseGroup ("types" "module_interface") ((mem "FileKey" true) (mem "FrozenExport" true) (mem "ModuleInterface" true) (mem "ModuleKey" true) (mem "freshModuleSerial" false) (mem "moduleKeyText" false))))
(DUse false (UseGroup ("types" "prelude_interface") ((mem "joinKey" false))))
(DUse false (UseGroup ("types" "publish") ((mem "ModDiags" false) (mem "PubScheme" false) (mem "TcDiag" true) (mem "Behind" true))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" true) (mem "RuntimeType" false) (mem "runtimeTypeFromName" false) (mem "runtimeTypeName" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "MethodGrant" true) (mem "PublishedInvocationView" true))))
(DData Public "ModuleSection" () ((variant "ModuleSection" (ConNamed (field "msJoins" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom")))) (field "msInterface" (TyCon "ModuleInterface"))))) ())
(DData Public "ModuleFileCodec" () ((variant "ModuleFileCodec" (ConNamed (field "mfTag" (TyCon "String")) (field "mfBody" (TyFun (TyCon "ModuleInterface") (TyCon "String"))) (field "mfLine" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyFun (TyCon "String") (TyCon "String")))) (field "mfDecode" (TyCon "SectionReader"))))) ())
(DTypeAlias true "SectionReader" () (TyFun (TyCon "ModuleKey") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyCon "ModuleSection"))))))
(DTypeSig true "factsFileCodec" (TyCon "ModuleFileCodec"))
(DFunDef false "factsFileCodec" () (EApp (EVar "factsFileCodecReading") (EVar "fullSectionReader")))
(DTypeSig true "factsFileCodecReading" (TyFun (TyCon "SectionReader") (TyCon "ModuleFileCodec")))
(DFunDef false "factsFileCodecReading" ((PVar "reader")) (ERecordCreate "ModuleFileCodec" ((fa "mfTag" (EVar "fileTag")) (fa "mfBody" (EVar "sectionBody")) (fa "mfLine" (EVar "sectionLine")) (fa "mfDecode" (EVar "reader")))))
(DTypeSig true "moduleFormatVersion" (TyCon "Int"))
(DFunDef false "moduleFormatVersion" () (ELit (LInt 19)))
(DTypeSig false "fileTag" (TyCon "String"))
(DFunDef false "fileTag" () (ELit (LString "medaka-module")))
(DTypeSig true "isModuleFile" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isModuleFile" ((PVar "text")) (EApp (EApp (EVar "S.startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "fileTag"))) (ELit (LString " ")))) (EVar "text")))
(DTypeSig false "moduleHeaderFields" (TyFun (TyCon "FileKey") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "SExp")))))
(DFunDef false "moduleHeaderFields" ((PVar "k") (PVar "high")) (EListLit (EApp (EApp (EVar "tagged") (ELit (LString "module"))) (EListLit (EApp (EVar "SAtom") (EFieldAccess (EVar "k") "fkModule")))) (EApp (EApp (EVar "tagged") (ELit (LString "source"))) (EListLit (EApp (EVar "SAtom") (EFieldAccess (EVar "k") "fkSource")))) (EApp (EApp (EVar "tagged") (ELit (LString "imports"))) (EListLit (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EVar "SAtom"))) (EFieldAccess (EVar "k") "fkImports")))) (EApp (EApp (EVar "tagged") (ELit (LString "prelude"))) (EListLit (EApp (EApp (EVar "listSExp") (EVar "SAtom")) (EFieldAccess (EVar "k") "fkPrelude")))) (EApp (EApp (EVar "tagged") (ELit (LString "compiler"))) (EListLit (EApp (EVar "SAtom") (EFieldAccess (EVar "k") "fkCompiler")))) (EApp (EApp (EVar "tagged") (ELit (LString "format"))) (EListLit (EApp (EVar "intNode") (EFieldAccess (EVar "k") "fkFormat")))) (EApp (EApp (EVar "tagged") (ELit (LString "high"))) (EListLit (EApp (EVar "intNode") (EVar "high"))))))
(DTypeSig false "locNode" (TyFun (TyCon "Loc") (TyCon "SExp")))
(DFunDef false "locNode" ((PCon "Loc" (PVar "file") (PVar "a") (PVar "b") (PVar "c") (PVar "d"))) (EApp (EApp (EVar "tagged") (ELit (LString "loc"))) (EListLit (EApp (EVar "SAtom") (EVar "file")) (EApp (EVar "intNode") (EVar "a")) (EApp (EVar "intNode") (EVar "b")) (EApp (EVar "intNode") (EVar "c")) (EApp (EVar "intNode") (EVar "d")))))
(DTypeSig false "diagNode" (TyFun (TyCon "TcDiag") (TyCon "SExp")))
(DFunDef false "diagNode" ((PCon "TcDiag" (PVar "code") (PVar "severity") (PVar "loc") (PVar "message") (PVar "help") (PVar "fix") (PVar "behind"))) (EApp (EApp (EVar "tagged") (ELit (LString "tcdiag"))) (EBinOp "++" (EListLit (EApp (EVar "SAtom") (EApp (EVar "codeText") (EVar "code"))) (EApp (EVar "intNode") (EVar "severity")) (EApp (EApp (EVar "optionSExp") (EVar "locNode")) (EVar "loc")) (EApp (EVar "SAtom") (EVar "message")) (EApp (EApp (EVar "optionSExp") (EVar "SAtom")) (EVar "help")) (EApp (EApp (EVar "optionSExp") (EApp (EApp (EVar "pairSExp") (EVar "locNode")) (EVar "SAtom"))) (EVar "fix"))) (EApp (EVar "placesNodes") (EVar "behind")))))
(DTypeSig false "placesNodes" (TyFun (TyCon "Behind") (TyApp (TyCon "List") (TyCon "SExp"))))
(DFunDef false "placesNodes" ((PCon "TcAlsoAt" (PVar "clause") (PVar "others"))) (EListLit (EApp (EVar "SAtom") (EVar "clause")) (EApp (EApp (EVar "listSExp") (EVar "diagNode")) (EVar "others"))))
(DFunDef false "placesNodes" ((PCon "TcClash" PWild)) (EListLit))
(DFunDef false "placesNodes" ((PCon "TcAlone")) (EListLit))
(DTypeSig true "carriedText" (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyCon "String")))
(DFunDef false "carriedText" ((PList)) (ELit (LString "")))
(DFunDef false "carriedText" ((PVar "diags")) (EBinOp "++" (EApp (EVar "renderSExp") (EApp (EApp (EVar "tagged") (ELit (LString "carried"))) (EListLit (EApp (EApp (EVar "listSExp") (EVar "diagNode")) (EVar "diags"))))) (ELit (LString "\n"))))
(DTypeSig false "modDiagsNode" (TyFun (TyCon "ModDiags") (TyCon "SExp")))
(DFunDef false "modDiagsNode" ((PTuple (PVar "mid") (PTuple (PVar "schemes") (PVar "errs") (PVar "warns")))) (EApp (EApp (EVar "tagged") (ELit (LString "moddiags"))) (EListLit (EApp (EVar "SAtom") (EVar "mid")) (EApp (EApp (EVar "listSExp") (ELam ((PVar "b")) (EApp (EApp (EVar "bindingSExp") (EApp (EVar "fst") (EVar "b"))) (EApp (EVar "snd") (EVar "b"))))) (EVar "schemes")) (EApp (EApp (EVar "listSExp") (EVar "diagNode")) (EVar "errs")) (EApp (EApp (EVar "listSExp") (EVar "diagNode")) (EVar "warns")))))
(DTypeSig false "exportNode" (TyFun (TyCon "FrozenExport") (TyCon "SExp")))
(DFunDef false "exportNode" ((PVar "fe")) (EBlock (DoLet false false (PVar "scheme") (EApp (EVar "pubSchemeSExp") (EFieldAccess (EVar "fe") "feScheme"))) (DoExpr (EApp (EApp (EVar "tagged") (ELit (LString "export"))) (EListLit (EVar "scheme") (EApp (EApp (EVar "standaloneNode") (EVar "scheme")) (EFieldAccess (EVar "fe") "feStandalone")) (EApp (EVar "boolNode") (EFieldAccess (EVar "fe") "feExtern")) (EApp (EVar "boolNode") (EFieldAccess (EVar "fe") "feDictionary")))))))
(DTypeSig false "standaloneNode" (TyFun (TyCon "SExp") (TyFun (TyApp (TyCon "Option") (TyCon "PubScheme")) (TyCon "SExp"))))
(DFunDef false "standaloneNode" ((PVar "scheme") (PCon "Some" (PVar "alt"))) (EBlock (DoLet false false (PVar "node") (EApp (EVar "pubSchemeSExp") (EVar "alt"))) (DoExpr (EIf (EBinOp "==" (EVar "node") (EVar "scheme")) (EApp (EVar "SAtom") (ELit (LString "same"))) (EApp (EApp (EVar "tagged") (ELit (LString "some"))) (EListLit (EVar "node")))))))
(DFunDef false "standaloneNode" (PWild (PCon "None")) (EApp (EVar "SAtom") (ELit (LString "none"))))
(DTypeSig true "grantNode" (TyFun (TyCon "MethodGrant") (TyCon "SExp")))
(DFunDef false "grantNode" ((PVar "g")) (EApp (EApp (EVar "tagged") (ELit (LString "grant"))) (EListLit (EApp (EVar "intNode") (EFieldAccess (EVar "g") "mgArity")) (EApp (EApp (EVar "listSExp") (EVar "SAtom")) (EFieldAccess (EVar "g") "mgNames")) (EApp (EVar "intNode") (EFieldAccess (EVar "g") "mgTails")))))
(DTypeSig false "binderNode" (TyFun (TyCon "BinderRow") (TyCon "SExp")))
(DFunDef false "binderNode" ((PVar "row")) (EApp (EVar "SList") (EListLit (EApp (EVar "sexpBinderId") (EFieldAccess (EVar "row") "brId")) (EApp (EVar "SAtom") (EFieldAccess (EVar "row") "brName")) (EApp (EVar "SAtom") (EApp (EVar "runtimeTypeName") (EFieldAccess (EVar "row") "brType"))) (EApp (EVar "optionList") (EApp (EApp (EVar "map") (ELam ((PVar "t")) (EApp (EVar "SAtom") (EApp (EVar "runtimeTypeName") (EVar "t"))))) (EFieldAccess (EVar "row") "brReturns"))) (EApp (EVar "boolNode") (EFieldAccess (EVar "row") "brSigned")))))
(DTypeSig false "optionList" (TyFun (TyApp (TyCon "Option") (TyCon "SExp")) (TyCon "SExp")))
(DFunDef false "optionList" ((PCon "None")) (EApp (EVar "SList") (EListLit)))
(DFunDef false "optionList" ((PCon "Some" (PVar "x"))) (EApp (EVar "SList") (EListLit (EVar "x"))))
(DTypeSig false "interfaceNode" (TyFun (TyCon "ModuleInterface") (TyCon "SExp")))
(DFunDef false "interfaceNode" ((PCon "ModuleInterface" (PVar "_key") (PVar "_keyText") (PVar "_serial") (PVar "_content") (PVar "row") (PVar "exports") (PVar "_private") (PVar "dispatchIdx") (PVar "dataCtors") (PVar "ctorPop") (PVar "recordPop") (PVar "funSlots") (PVar "funSlotsQual") (PVar "declared") (PVar "declaredQual") (PVar "methodSlots") (PVar "methodSlotsQual") (PVar "schemeObls") (PVar "existentials") (PVar "patternAuth") (PVar "anyEx") (PVar "_evTable") (PVar "binders") (PVar "topIds") (PVar "grants") (PVar "sticky") (PVar "storedReads") (PVar "_view") (PVar "_trees"))) (EApp (EApp (EVar "tagged") (ELit (LString "module-interface"))) (EListLit (EApp (EVar "modDiagsNode") (EVar "row")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EVar "exportNode"))) (EVar "exports")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EApp (EApp (EVar "pairSExp") (EVar "ifaceRefSExp")) (EVar "SAtom"))) (EVar "intNode"))) (EVar "dispatchIdx")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "tabKeySExp")) (EApp (EApp (EApp (EVar "tripleSExp") (EVar "dataVisSExp")) (EApp (EVar "listSExp") (EVar "SAtom"))) (EApp (EVar "listSExp") (EVar "variantSExp"))))) (EVar "dataCtors")) (EApp (EApp (EVar "spellingPopSExp") (EVar "pubSchemeSExp")) (EVar "ctorPop")) (EApp (EApp (EVar "spellingPopSExp") (EVar "recordInfoSExp")) (EVar "recordPop")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EApp (EVar "listSExp") (EVar "predicateSlotSExp")))) (EVar "funSlots")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "pairAtoms")) (EApp (EVar "listSExp") (EVar "predicateSlotSExp")))) (EVar "funSlotsQual")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EVar "cDeclaredPrefixSExp"))) (EVar "declared")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "pairAtoms")) (EVar "cDeclaredPrefixSExp"))) (EVar "declaredQual")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EApp (EVar "listSExp") (EVar "methodPredicateSlotSExp")))) (EVar "methodSlots")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "pairAtoms")) (EApp (EVar "listSExp") (EVar "methodPredicateSlotSExp")))) (EVar "methodSlotsQual")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "pairAtoms")) (EApp (EVar "listSExp") (EVar "vecOblSExp")))) (EVar "schemeObls")) (EApp (EApp (EVar "listSExp") (EVar "intNode")) (EVar "existentials")) (EApp (EApp (EVar "listSExp") (EVar "intNode")) (EVar "patternAuth")) (EApp (EVar "boolNode") (EVar "anyEx")) (EApp (EApp (EVar "listSExp") (EVar "binderNode")) (EVar "binders")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EApp (EVar "listSExp") (EVar "intNode")))) (EVar "topIds")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EVar "grantNode"))) (EVar "grants")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EVar "diagNode"))) (EVar "sticky")) (EApp (EVar "storedRowsSExp") (EVar "storedReads")))))
(DTypeSig true "observedInterfaceText" (TyFun (TyCon "ModuleInterface") (TyCon "String")))
(DFunDef false "observedInterfaceText" ((PVar "mi")) (EBlock (DoLet false false (PTuple (PVar "mid") PWild) (EFieldAccess (EVar "mi") "miRow")) (DoLet false false (PVar "effIds") (ELam ((PVar "ids")) (EApp (EApp (EVar "tagged") (EVar "effIdsTag")) (EListLit (EApp (EApp (EVar "listSExp") (EVar "intNode")) (EVar "ids")))))) (DoExpr (EApp (EVar "renderSExp") (EApp (EVar "canonicalIds") (EApp (EApp (EVar "tagged") (ELit (LString "observed"))) (EListLit (EApp (EVar "interfaceNode") (ERecordUpdate (EVar "mi") ((fa "miRow" (ETuple (EVar "mid") (ETuple (EListLit) (EListLit) (EListLit)))) (fa "miBinders" (EListLit)) (fa "miExistentials" (EListLit)) (fa "miPatternAuth" (EListLit)) (fa "miTopIds" (EListLit)) (fa "miSticky" (EListLit))))) (EApp (EVar "effIds") (EFieldAccess (EVar "mi") "miExistentials")) (EApp (EVar "effIds") (EFieldAccess (EVar "mi") "miPatternAuth")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EVar "effIds"))) (EFieldAccess (EVar "mi") "miTopIds")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EVar "stickyNode"))) (EFieldAccess (EVar "mi") "miSticky")))))))))
(DTypeSig false "stickyNode" (TyFun (TyCon "TcDiag") (TyCon "SExp")))
(DFunDef false "stickyNode" ((PCon "TcDiag" (PVar "code") (PVar "severity") PWild (PVar "message") PWild PWild PWild)) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (EApp (EVar "codeText") (EVar "code"))) (EApp (EVar "intNode") (EVar "severity")) (EApp (EVar "SAtom") (EVar "message")))))
(DTypeSig true "observedIdentity" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String")))))
(DFunDef false "observedIdentity" ((PVar "decls") (PVar "observed") (PVar "imports")) (EApp (EVar "sha256Hex") (EApp (EApp (EVar "S.join") (ELit (LString "\n"))) (EBinOp "::" (ELit (LString "mdk-observed-1")) (EBinOp "::" (EVar "decls") (EBinOp "::" (EApp (EVar "sha256Hex") (EVar "observed")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "i") (PVar "ident"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "ident"))) (ELit (LString ""))))) (EVar "imports"))))))))
(DTypeSig false "sectionBody" (TyFun (TyCon "ModuleInterface") (TyCon "String")))
(DFunDef false "sectionBody" ((PVar "mi")) (EApp (EVar "renderSExp") (EApp (EVar "interfaceNode") (EVar "mi"))))
(DTypeSig false "joinsNode" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyCon "SExp")))
(DFunDef false "joinsNode" ((PVar "joins")) (EApp (EApp (EVar "tagged") (ELit (LString "joins"))) (EListLit (EApp (EApp (EVar "listSExp") (EApp (EVar "listSExp") (EVar "atomSExp"))) (EVar "joins")))))
(DTypeSig false "sectionLine" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "sectionLine" ((PVar "joins") (PVar "body")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(section ")) (EApp (EVar "$core.display") (EApp (EVar "renderSExp") (EApp (EVar "joinsNode") (EVar "joins"))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "body"))) (ELit (LString ")\n"))))
(DTypeSig false "indexLine" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyCon "String"))) (TyCon "String")))))
(DFunDef false "indexLine" ((PVar "high") (PVar "carried") (PVar "lines")) (EBinOp "++" (EApp (EVar "renderSExp") (EApp (EApp (EVar "tagged") (ELit (LString "index"))) (EBinOp "::" (EApp (EVar "intNode") (EApp (EVar "length") (EVar "lines"))) (EBinOp "::" (EApp (EVar "intNode") (EVar "high")) (EBinOp "::" (EApp (EApp (EVar "tagged") (ELit (LString "carried"))) (EListLit (EApp (EVar "intNode") (EApp (EVar "S.byteLength") (EVar "carried"))) (EApp (EVar "SAtom") (EApp (EVar "sha256Hex") (EVar "carried"))))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "joins") (PVar "text"))) (EApp (EApp (EVar "tagged") (ELit (LString "entry"))) (EListLit (EApp (EVar "joinsNode") (EVar "joins")) (EApp (EVar "intNode") (EApp (EVar "S.byteLength") (EVar "text"))) (EApp (EVar "SAtom") (EApp (EVar "sha256Hex") (EVar "text"))))))) (EVar "lines"))))))) (ELit (LString "\n"))))
(DTypeSig true "encodeModuleFile" (TyFun (TyCon "FileKey") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "ModuleSection")) (TyCon "String")))))
(DFunDef false "encodeModuleFile" () (EApp (EVar "encodeModuleFileWith") (EVar "factsFileCodec")))
(DTypeSig true "encodeModuleFileWith" (TyFun (TyCon "ModuleFileCodec") (TyFun (TyCon "FileKey") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "ModuleSection")) (TyCon "String"))))))
(DFunDef false "encodeModuleFileWith" ((PVar "codec") (PVar "key") (PVar "high")) (EApp (EApp (EApp (EApp (EVar "encodeModuleFileCarrying") (EVar "codec")) (EVar "key")) (EVar "high")) (EListLit)))
(DTypeSig true "encodeModuleFileCarrying" (TyFun (TyCon "ModuleFileCodec") (TyFun (TyCon "FileKey") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyFun (TyApp (TyCon "List") (TyCon "ModuleSection")) (TyCon "String")))))))
(DFunDef false "encodeModuleFileCarrying" ((PVar "codec") (PVar "key") (PVar "high") (PVar "carried") (PVar "sections")) (EApp (EApp (EApp (EApp (EApp (EVar "encodeModuleFileOf") (EVar "codec")) (EVar "key")) (EVar "high")) (EApp (EVar "carriedText") (EVar "carried"))) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (ETuple (EFieldAccess (EVar "s") "msJoins") (EApp (EFieldAccess (EVar "codec") "mfBody") (EFieldAccess (EVar "s") "msInterface"))))) (EVar "sections"))))
(DTypeSig true "encodeModuleFileOf" (TyFun (TyCon "ModuleFileCodec") (TyFun (TyCon "FileKey") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyCon "String"))) (TyCon "String")))))))
(DFunDef false "encodeModuleFileOf" ((PVar "codec") (PVar "key") (PVar "high") (PVar "block") (PVar "bodies")) (EBlock (DoLet false false (PVar "lines") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "joins") (PVar "body"))) (ETuple (EVar "joins") (EApp (EApp (EFieldAccess (EVar "codec") "mfLine") (EVar "joins")) (EVar "body"))))) (EVar "bodies"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "framedFilePrefix") (EFieldAccess (EVar "codec") "mfTag")) (EVar "moduleFormatVersion")) (EBinOp "++" (EApp (EApp (EVar "moduleHeaderFields") (EVar "key")) (EVar "high")) (EListLit (EApp (EApp (EVar "tagged") (ELit (LString "sections"))) (EListLit (EApp (EVar "intNode") (EApp (EVar "length") (EVar "lines")))))))) (EApp (EApp (EApp (EVar "indexLine") (EVar "high")) (EVar "block")) (EVar "lines"))) (EBinOp "++" (EVar "block") (EApp (EApp (EVar "stringJoin") (ELit (LString ""))) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "lines"))))))))
(DTypeSig false "decLoc" (TyApp (TyCon "Reader") (TyCon "Loc")))
(DFunDef false "decLoc" ((PVar "path") (PCon "SList" (PList (PCon "SAtom" (PLit (LString "loc"))) (PVar "f") (PVar "a") (PVar "b") (PVar "c") (PVar "d")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expectAtom") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "loc"))) (ELit (LInt 1)))) (EVar "f"))) (ELam ((PVar "file")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "loc"))) (ELit (LInt 2)))) (EVar "a"))) (ELam ((PVar "a1")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "loc"))) (ELit (LInt 3)))) (EVar "b"))) (ELam ((PVar "b1")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "loc"))) (ELit (LInt 4)))) (EVar "c"))) (ELam ((PVar "c1")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "loc"))) (ELit (LInt 5)))) (EVar "d"))) (ELam ((PVar "d1")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "a1")) (EVar "b1")) (EVar "c1")) (EVar "d1"))))))))))))))
(DFunDef false "decLoc" ((PVar "path") (PVar "node")) (EApp (EApp (EApp (EVar "misfit") (EVar "path")) (EListLit (ETuple (ELit (LString "loc")) (ELit (LInt 5))))) (EVar "node")))
(DTypeSig false "decDiag" (TyApp (TyCon "Reader") (TyCon "TcDiag")))
(DFunDef false "decDiag" ((PVar "path") (PCon "SList" (PCons (PCon "SAtom" (PLit (LString "tcdiag"))) (PCons (PVar "c") (PCons (PVar "s") (PCons (PVar "l") (PCons (PVar "m") (PCons (PVar "h") (PCons (PVar "f") (PVar "places")))))))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expectAtom") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "tcdiag"))) (ELit (LInt 1)))) (EVar "c"))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "codeOfText") (EVar "name")) (arm (PCon "Some" (PVar "known")) () (EApp (EVar "Ok") (EVar "known"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "refuse") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "tcdiag"))) (ELit (LInt 1)))) (EVar "c")) (ELit (LString "not a live diagnostic code")))))) (ELam ((PVar "code")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "tcdiag"))) (ELit (LInt 2)))) (EVar "s"))) (ELam ((PVar "severity")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "optionOfSExp") (EVar "decLoc")) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "tcdiag"))) (ELit (LInt 3)))) (EVar "l"))) (ELam ((PVar "loc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expectAtom") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "tcdiag"))) (ELit (LInt 4)))) (EVar "m"))) (ELam ((PVar "message")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "optionOfSExp") (EVar "expectAtom")) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "tcdiag"))) (ELit (LInt 5)))) (EVar "h"))) (ELam ((PVar "help")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "optionOfSExp") (EApp (EApp (EVar "pairOfSExp") (EVar "decLoc")) (EVar "expectAtom"))) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "tcdiag"))) (ELit (LInt 6)))) (EVar "f"))) (ELam ((PVar "fix")) (EApp (EApp (EVar "$core.andThen") (EMatch (EVar "places") (arm (PList) () (EApp (EVar "Ok") (EVar "TcAlone"))) (arm (PList (PVar "clause") (PVar "others")) () (EApp (EApp (EApp (EVar "map2") (EVar "TcAlsoAt")) (EApp (EApp (EVar "expectAtom") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "tcdiag"))) (ELit (LInt 7)))) (EVar "clause"))) (EApp (EApp (EApp (EVar "listOfSExp") (EVar "decDiag")) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "tcdiag"))) (ELit (LInt 8)))) (EVar "others")))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "path")) (EApp (EVar "SList") (EVar "places"))) (ELit (LString "expected no places, or a clause and a list")))))) (ELam ((PVar "behind")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (EVar "severity")) (EVar "loc")) (EVar "message")) (EVar "help")) (EVar "fix")) (EVar "behind"))))))))))))))))))))
(DFunDef false "decDiag" ((PVar "path") (PVar "node")) (EApp (EApp (EApp (EVar "misfit") (EVar "path")) (EListLit (ETuple (ELit (LString "tcdiag")) (ELit (LInt 6))))) (EVar "node")))
(DTypeSig false "decModDiags" (TyApp (TyCon "Reader") (TyCon "ModDiags")))
(DFunDef false "decModDiags" ((PVar "path") (PCon "SList" (PList (PCon "SAtom" (PLit (LString "moddiags"))) (PVar "m") (PVar "ss") (PVar "es") (PVar "ws")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expectAtom") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "moddiags"))) (ELit (LInt 1)))) (EVar "m"))) (ELam ((PVar "mid")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EVar "bindingUnder")) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "moddiags"))) (ELit (LInt 2)))) (EVar "ss"))) (ELam ((PVar "schemes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EVar "decDiag")) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "moddiags"))) (ELit (LInt 3)))) (EVar "es"))) (ELam ((PVar "errs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EVar "decDiag")) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "moddiags"))) (ELit (LInt 4)))) (EVar "ws"))) (ELam ((PVar "warns")) (EApp (EVar "Ok") (ETuple (EVar "mid") (ETuple (EVar "schemes") (EVar "errs") (EVar "warns")))))))))))))
(DFunDef false "decModDiags" ((PVar "path") (PVar "node")) (EApp (EApp (EApp (EVar "misfit") (EVar "path")) (EListLit (ETuple (ELit (LString "moddiags")) (ELit (LInt 4))))) (EVar "node")))
(DTypeSig false "decStandalone" (TyFun (TyCon "PubScheme") (TyApp (TyCon "Reader") (TyApp (TyCon "Option") (TyCon "PubScheme")))))
(DFunDef false "decStandalone" ((PVar "scheme") PWild (PCon "SAtom" (PLit (LString "same")))) (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "scheme"))))
(DFunDef false "decStandalone" (PWild PWild (PCon "SAtom" (PLit (LString "none")))) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "decStandalone" (PWild (PVar "path") (PCon "SList" (PList (PCon "SAtom" (PLit (LString "some"))) (PVar "x")))) (EApp (EApp (EVar "map") (EVar "Some")) (EApp (EApp (EVar "pubSchemeUnder") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "some"))) (ELit (LInt 1)))) (EVar "x"))))
(DFunDef false "decStandalone" (PWild (PVar "path") (PVar "node")) (EApp (EApp (EApp (EVar "misfit") (EVar "path")) (EListLit (ETuple (ELit (LString "none")) (ELit (LInt 0))) (ETuple (ELit (LString "same")) (ELit (LInt 0))) (ETuple (ELit (LString "some")) (ELit (LInt 1))))) (EVar "node")))
(DTypeSig false "decExport" (TyApp (TyCon "Reader") (TyCon "FrozenExport")))
(DFunDef false "decExport" ((PVar "path") (PCon "SList" (PList (PCon "SAtom" (PLit (LString "export"))) (PVar "s") (PVar "alt") (PVar "ext") (PVar "dict")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "pubSchemeUnder") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "export"))) (ELit (LInt 1)))) (EVar "s"))) (ELam ((PVar "scheme")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "decStandalone") (EVar "scheme")) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "export"))) (ELit (LInt 2)))) (EVar "alt"))) (ELam ((PVar "standalone")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomBool") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "export"))) (ELit (LInt 3)))) (EVar "ext"))) (ELam ((PVar "isExtern")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomBool") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "export"))) (ELit (LInt 4)))) (EVar "dict"))) (ELam ((PVar "dictionary")) (EApp (EVar "Ok") (ERecordCreate "FrozenExport" ((fa "feScheme" (EVar "scheme")) (fa "feStandalone" (EVar "standalone")) (fa "feExtern" (EVar "isExtern")) (fa "feDictionary" (EVar "dictionary"))))))))))))))
(DFunDef false "decExport" ((PVar "path") (PVar "node")) (EApp (EApp (EApp (EVar "misfit") (EVar "path")) (EListLit (ETuple (ELit (LString "export")) (ELit (LInt 4))))) (EVar "node")))
(DTypeSig true "decGrant" (TyApp (TyCon "Reader") (TyCon "MethodGrant")))
(DFunDef false "decGrant" ((PVar "path") (PCon "SList" (PList (PCon "SAtom" (PLit (LString "grant"))) (PVar "a") (PVar "ns") (PVar "t")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "grant"))) (ELit (LInt 1)))) (EVar "a"))) (ELam ((PVar "arity")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EVar "expectAtom")) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "grant"))) (ELit (LInt 2)))) (EVar "ns"))) (ELam ((PVar "names")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "grant"))) (ELit (LInt 3)))) (EVar "t"))) (ELam ((PVar "tails")) (EApp (EVar "Ok") (ERecordCreate "MethodGrant" ((fa "mgArity" (EVar "arity")) (fa "mgNames" (EVar "names")) (fa "mgTails" (EVar "tails"))))))))))))
(DFunDef false "decGrant" ((PVar "path") (PVar "node")) (EApp (EApp (EApp (EVar "misfit") (EVar "path")) (EListLit (ETuple (ELit (LString "grant")) (ELit (LInt 3))))) (EVar "node")))
(DTypeSig false "decBinderId" (TyApp (TyCon "Reader") (TyCon "BinderId")))
(DFunDef false "decBinderId" ((PVar "path") (PCon "SAtom" (PVar "n"))) (EApp (EApp (EVar "map") (EApp (EVar "BinderId") (ELit (LString "")))) (EApp (EApp (EVar "atomInt") (EVar "path")) (EApp (EVar "SAtom") (EVar "n")))))
(DFunDef false "decBinderId" ((PVar "path") (PCon "SList" (PList (PCon "SAtom" (PVar "m")) (PVar "n")))) (EApp (EApp (EVar "map") (EApp (EVar "BinderId") (EVar "m"))) (EApp (EApp (EVar "atomInt") (EVar "path")) (EVar "n"))))
(DFunDef false "decBinderId" ((PVar "path") (PVar "node")) (EApp (EApp (EApp (EVar "refuse") (EVar "path")) (EVar "node")) (ELit (LString "expected a binder id"))))
(DTypeSig false "decRuntimeType" (TyApp (TyCon "Reader") (TyCon "RuntimeType")))
(DFunDef false "decRuntimeType" ((PVar "path") (PVar "node")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expectAtom") (EVar "path")) (EVar "node"))) (ELam ((PVar "name")) (EMatch (EApp (EVar "runtimeTypeFromName") (EVar "name")) (arm (PCon "Some" (PVar "t")) () (EApp (EVar "Ok") (EVar "t"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "refuse") (EVar "path")) (EVar "node")) (ELit (LString "unknown runtime type"))))))))
(DTypeSig false "decBinder" (TyApp (TyCon "Reader") (TyCon "BinderRow")))
(DFunDef false "decBinder" ((PVar "path") (PCon "SList" (PList (PVar "i") (PVar "n") (PVar "t") (PVar "r") (PVar "s")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decBinderId") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "binder"))) (ELit (LInt 1)))) (EVar "i"))) (ELam ((PVar "bid")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expectAtom") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "binder"))) (ELit (LInt 2)))) (EVar "n"))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decRuntimeType") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "binder"))) (ELit (LInt 3)))) (EVar "t"))) (ELam ((PVar "ty")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EVar "decRuntimeType")) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "binder"))) (ELit (LInt 4)))) (EVar "r"))) (ELam ((PVar "returns")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomBool") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "binder"))) (ELit (LInt 5)))) (EVar "s"))) (ELam ((PVar "signed")) (EApp (EApp (EVar "$core.andThen") (EMatch (EVar "returns") (arm (PList) () (EApp (EVar "Ok") (EVar "None"))) (arm (PList (PVar "x")) () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "x")))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "binder"))) (ELit (LInt 4)))) (EVar "r")) (ELit (LString "expected at most one type")))))) (ELam ((PVar "returned")) (EApp (EVar "Ok") (ERecordCreate "BinderRow" ((fa "brId" (EVar "bid")) (fa "brName" (EVar "name")) (fa "brType" (EVar "ty")) (fa "brReturns" (EVar "returned")) (fa "brSigned" (EVar "signed"))))))))))))))))))
(DFunDef false "decBinder" ((PVar "path") (PVar "node")) (EApp (EApp (EApp (EVar "refuse") (EVar "path")) (EVar "node")) (ELit (LString "expected a binder row of five fields"))))
(DTypeSig false "decInterface" (TyFun (TyCon "ModuleKey") (TyApp (TyCon "Reader") (TyCon "ModuleInterface"))))
(DFunDef false "decInterface" ((PVar "key") (PVar "path") (PCon "SList" (PList (PCon "SAtom" (PLit (LString "module-interface"))) (PVar "n1") (PVar "n2") (PVar "n3") (PVar "n4") (PVar "n5") (PVar "n6") (PVar "n7") (PVar "n8") (PVar "n9") (PVar "n10") (PVar "n11") (PVar "n12") (PVar "n13") (PVar "n14") (PVar "n15") (PVar "n16") (PVar "n17") (PVar "n18") (PVar "n19") (PVar "n20") (PVar "n21")))) (ELet false (PVar "p") (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "module-interface"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decModDiags") (EApp (EVar "p") (ELit (LInt 1)))) (EVar "n1"))) (ELam ((PVar "row")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EApp (EApp (EVar "pairOfSExp") (EVar "expectAtom")) (EVar "decExport"))) (EApp (EVar "p") (ELit (LInt 2)))) (EVar "n2"))) (ELam ((PVar "exports")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decDispatch") (EApp (EVar "p") (ELit (LInt 3)))) (EVar "n3"))) (ELam ((PVar "dispatchIdx")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decDataCtors") (EApp (EVar "p") (ELit (LInt 4)))) (EVar "n4"))) (ELam ((PVar "dataCtors")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decCtorPop") (EApp (EVar "p") (ELit (LInt 5)))) (EVar "n5"))) (ELam ((PVar "ctorPop")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decRecordPop") (EApp (EVar "p") (ELit (LInt 6)))) (EVar "n6"))) (ELam ((PVar "recordPop")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decFunSlots") (EApp (EVar "p") (ELit (LInt 7)))) (EVar "n7"))) (ELam ((PVar "funSlots")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decFunSlotsQual") (EApp (EVar "p") (ELit (LInt 8)))) (EVar "n8"))) (ELam ((PVar "funSlotsQual")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decDeclared") (EApp (EVar "p") (ELit (LInt 9)))) (EVar "n9"))) (ELam ((PVar "declared")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decDeclaredQual") (EApp (EVar "p") (ELit (LInt 10)))) (EVar "n10"))) (ELam ((PVar "declaredQual")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decMethodSlots") (EApp (EVar "p") (ELit (LInt 11)))) (EVar "n11"))) (ELam ((PVar "methodSlots")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decMethodSlotsQual") (EApp (EVar "p") (ELit (LInt 12)))) (EVar "n12"))) (ELam ((PVar "methodSlotsQual")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EApp (EApp (EVar "pairOfSExp") (EVar "decPairAtoms")) (EApp (EVar "listOfSExp") (EVar "vecOblUnder")))) (EApp (EVar "p") (ELit (LInt 13)))) (EVar "n13"))) (ELam ((PVar "schemeObls")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EVar "atomInt")) (EApp (EVar "p") (ELit (LInt 14)))) (EVar "n14"))) (ELam ((PVar "existentials")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EVar "atomInt")) (EApp (EVar "p") (ELit (LInt 15)))) (EVar "n15"))) (ELam ((PVar "patternAuth")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomBool") (EApp (EVar "p") (ELit (LInt 16)))) (EVar "n16"))) (ELam ((PVar "anyEx")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EVar "decBinder")) (EApp (EVar "p") (EVar "binderField"))) (EVar "n17"))) (ELam ((PVar "binders")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EApp (EApp (EVar "pairOfSExp") (EVar "expectAtom")) (EApp (EVar "listOfSExp") (EVar "atomInt")))) (EApp (EVar "p") (ELit (LInt 18)))) (EVar "n18"))) (ELam ((PVar "topIds")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EApp (EApp (EVar "pairOfSExp") (EVar "expectAtom")) (EVar "decGrant"))) (EApp (EVar "p") (ELit (LInt 19)))) (EVar "n19"))) (ELam ((PVar "grants")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EApp (EApp (EVar "pairOfSExp") (EVar "expectAtom")) (EVar "decDiag"))) (EApp (EVar "p") (ELit (LInt 20)))) (EVar "n20"))) (ELam ((PVar "sticky")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decStoredRows") (EApp (EVar "p") (ELit (LInt 21)))) (EVar "n21"))) (ELam ((PVar "storedReads")) (EApp (EVar "Ok") (ERecordCreate "ModuleInterface" ((fa "miKey" (EVar "key")) (fa "miKeyText" (EApp (EVar "moduleKeyText") (EVar "key"))) (fa "miSerial" (EApp (EVar "freshModuleSerial") (ELit LUnit))) (fa "miContent" (ELit (LString ""))) (fa "miRow" (EVar "row")) (fa "miExports" (EVar "exports")) (fa "miPrivate" (EListLit)) (fa "miDispatchIdx" (EVar "dispatchIdx")) (fa "miDataCtors" (EVar "dataCtors")) (fa "miCtorPop" (EVar "ctorPop")) (fa "miRecordPop" (EVar "recordPop")) (fa "miFunSlots" (EVar "funSlots")) (fa "miFunSlotsQual" (EVar "funSlotsQual")) (fa "miDeclared" (EVar "declared")) (fa "miDeclaredQual" (EVar "declaredQual")) (fa "miMethodSlots" (EVar "methodSlots")) (fa "miMethodSlotsQual" (EVar "methodSlotsQual")) (fa "miSchemeOblsQual" (EVar "schemeObls")) (fa "miExistentials" (EVar "existentials")) (fa "miPatternAuth" (EVar "patternAuth")) (fa "miAnyExistentials" (EVar "anyEx")) (fa "miEvTable" (EListLit)) (fa "miBinders" (EVar "binders")) (fa "miTopIds" (EVar "topIds")) (fa "miMethodGrants" (EVar "grants")) (fa "miSticky" (EVar "sticky")) (fa "miStoredReads" (EVar "storedReads")) (fa "miInvocationView" (EApp (EApp (EApp (EVar "PublishedInvocationView") (EListLit)) (EListLit)) (EListLit))) (fa "miTrees" (EVar "None")))))))))))))))))))))))))))))))))))))))))))))))))
(DFunDef false "decInterface" (PWild (PVar "path") (PVar "node")) (EApp (EApp (EApp (EVar "misfit") (EVar "path")) (EListLit (ETuple (ELit (LString "module-interface")) (ELit (LInt 21))))) (EVar "node")))
(DTypeSig false "decSection" (TyFun (TyCon "ModuleKey") (TyApp (TyCon "Reader") (TyCon "ModuleSection"))))
(DFunDef false "decSection" ((PVar "key") (PVar "path") (PCon "SList" (PList (PCon "SAtom" (PLit (LString "section"))) (PVar "js") (PVar "i")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decJoins") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "section"))) (ELit (LInt 1)))) (EVar "js"))) (ELam ((PVar "joins")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "decInterface") (EVar "key")) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "section"))) (ELit (LInt 2)))) (EVar "i"))) (ELam ((PVar "value")) (EApp (EVar "Ok") (ERecordCreate "ModuleSection" ((fa "msJoins" (EVar "joins")) (fa "msInterface" (EVar "value"))))))))))
(DFunDef false "decSection" (PWild (PVar "path") (PVar "node")) (EApp (EApp (EApp (EVar "misfit") (EVar "path")) (EListLit (ETuple (ELit (LString "section")) (ELit (LInt 2))))) (EVar "node")))
(DTypeSig true "fullSectionReader" (TyCon "SectionReader"))
(DFunDef false "fullSectionReader" ((PVar "key") (PVar "path") (PVar "text")) (EApp (EApp (EVar "mapErr") (EVar "Malformed")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseSExp") (EVar "text"))) (ELam ((PVar "node")) (EApp (EApp (EApp (EVar "decSection") (EVar "key")) (EVar "path")) (EVar "node"))))))
(DTypeSig true "factsSectionReader" (TyCon "SectionReader"))
(DFunDef false "factsSectionReader" ((PVar "key") (PVar "path") (PVar "text")) (EMatch (EApp (EApp (EApp (EVar "skimSection") (EVar "key")) (EVar "path")) (EVar "text")) (arm (PCon "Ok" (PVar "section")) () (EApp (EVar "Ok") (EVar "section"))) (arm (PCon "Err" PWild) () (EApp (EApp (EApp (EVar "fullSectionReader") (EVar "key")) (EVar "path")) (EVar "text")))))
(DTypeSig false "binderField" (TyCon "Int"))
(DFunDef false "binderField" () (ELit (LInt 17)))
(DTypeSig false "firstSkimmedField" (TyCon "Int"))
(DFunDef false "firstSkimmedField" () (ELit (LInt 2)))
(DTypeSig false "skimSection" (TyFun (TyCon "ModuleKey") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "SexpError")) (TyCon "ModuleSection"))))))
(DFunDef false "skimSection" ((PVar "key") (PVar "path") (PVar "text")) (EBlock (DoLet false false (PVar "cur") (EApp (EVar "cursorOf") (EVar "text"))) (DoExpr (EApp (EVar "cursorOpen") (EVar "cur"))) (DoLet false false (PVar "sectionTag") (EApp (EVar "cursorAtom") (EVar "cur"))) (DoLet false false (PVar "joins") (EApp (EVar "cursorSkipText") (EVar "cur"))) (DoExpr (EApp (EVar "cursorOpen") (EVar "cur"))) (DoLet false false (PVar "interfaceTag") (EApp (EVar "cursorAtom") (EVar "cur"))) (DoExpr (EApp (EVar "cursorOpen") (EVar "cur"))) (DoLet false false (PVar "rowTag") (EApp (EVar "cursorAtom") (EVar "cur"))) (DoLet false false (PVar "rowId") (EApp (EVar "cursorAtom") (EVar "cur"))) (DoExpr (EApp (EVar "cursorSkip") (EVar "cur"))) (DoLet false false (PVar "errs") (EApp (EVar "cursorSkipText") (EVar "cur"))) (DoLet false false (PVar "warns") (EApp (EVar "cursorSkipText") (EVar "cur"))) (DoExpr (EApp (EVar "cursorClose") (EVar "cur"))) (DoLet false false (PVar "fields") (EApp (EApp (EVar "skimFields") (EVar "cur")) (EVar "firstSkimmedField"))) (DoExpr (EApp (EVar "cursorClose") (EVar "cur"))) (DoExpr (EApp (EVar "cursorClose") (EVar "cur"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "cursorAtEnd") (EVar "cur"))) (EApp (EVar "Err") (ERecordCreate "SexpError" ((fa "seOffset" (EApp (EVar "cursorOffset") (EVar "cur"))) (fa "sePath" (EVar "path")) (fa "seWhat" (ELit (LString "not a section the facts reader can step through")))))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseSExp") (EVar "joins"))) (ELam ((PVar "joinsNode")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseSExp") (EVar "errs"))) (ELam ((PVar "errsNode")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseSExp") (EVar "warns"))) (ELam ((PVar "warnsNode")) (EApp (EApp (EVar "$core.andThen") (EVar "fields")) (ELam ((PVar "rest")) (ELet false (PVar "row") (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (EVar "rowTag")) (EApp (EVar "SAtom") (EVar "rowId")) (EApp (EVar "SList") (EListLit)) (EVar "errsNode") (EVar "warnsNode"))) (EApp (EApp (EApp (EVar "decSection") (EVar "key")) (EVar "path")) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (EVar "sectionTag")) (EVar "joinsNode") (EApp (EVar "SList") (EBinOp "::" (EApp (EVar "SAtom") (EVar "interfaceTag")) (EBinOp "::" (EVar "row") (EVar "rest"))))))))))))))))))))
(DTypeSig false "skimFields" (TyFun (TyCon "SexpCursor") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "SexpError")) (TyApp (TyCon "List") (TyCon "SExp"))))))
(DFunDef false "skimFields" ((PVar "cur") (PVar "i")) (EBlock (DoLet false false (PVar "c") (EApp (EVar "cursorPeek") (EVar "cur"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "c") (ELit (LInt 0))) (EApp (EVar "isCloseByte") (EVar "c"))) (EApp (EVar "Ok") (EListLit)) (EIf (EBinOp "==" (EVar "i") (EVar "binderField")) (EBlock (DoExpr (EApp (EVar "cursorSkip") (EVar "cur"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EApp (EVar "SList") (EListLit)) (EVar "$sec$s")))) (EApp (EApp (EVar "skimFields") (EVar "cur")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseSExp") (EApp (EVar "cursorSkipText") (EVar "cur")))) (ELam ((PVar "node")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "skimFields") (EVar "cur")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (ELam ((PVar "rest")) (EApp (EVar "Ok") (EBinOp "::" (EVar "node") (EVar "rest"))))))))))))
(DTypeSig false "readHeaderFields" (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyApp (TyApp (TyCon "Result") (TyCon "SexpError")) (TyTuple (TyCon "FileKey") (TyCon "Int") (TyCon "Int")))))
(DFunDef false "readHeaderFields" ((PList (PCon "SList" (PList (PCon "SAtom" (PLit (LString "module"))) (PVar "m"))) (PCon "SList" (PList (PCon "SAtom" (PLit (LString "source"))) (PVar "s"))) (PCon "SList" (PList (PCon "SAtom" (PLit (LString "imports"))) (PVar "imps"))) (PCon "SList" (PList (PCon "SAtom" (PLit (LString "prelude"))) (PVar "pre"))) (PCon "SList" (PList (PCon "SAtom" (PLit (LString "compiler"))) (PVar "c"))) (PCon "SList" (PList (PCon "SAtom" (PLit (LString "format"))) (PVar "f"))) (PCon "SList" (PList (PCon "SAtom" (PLit (LString "high"))) (PVar "h"))) (PCon "SList" (PList (PCon "SAtom" (PLit (LString "sections"))) (PVar "n"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expectAtom") (ELit (LString "header/module"))) (EVar "m"))) (ELam ((PVar "modId")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expectAtom") (ELit (LString "header/source"))) (EVar "s"))) (ELam ((PVar "source")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EVar "decPairAtoms")) (ELit (LString "header/imports"))) (EVar "imps"))) (ELam ((PVar "imports")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EVar "expectAtom")) (ELit (LString "header/prelude"))) (EVar "pre"))) (ELam ((PVar "prelude")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expectAtom") (ELit (LString "header/compiler"))) (EVar "c"))) (ELam ((PVar "compiler")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (ELit (LString "header/format"))) (EVar "f"))) (ELam ((PVar "format")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (ELit (LString "header/high"))) (EVar "h"))) (ELam ((PVar "high")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (ELit (LString "header/sections"))) (EVar "n"))) (ELam ((PVar "count")) (EApp (EVar "Ok") (ETuple (ERecordCreate "FileKey" ((fa "fkModule" (EVar "modId")) (fa "fkSource" (EVar "source")) (fa "fkImports" (EVar "imports")) (fa "fkPrelude" (EVar "prelude")) (fa "fkCompiler" (EVar "compiler")) (fa "fkFormat" (EVar "format")))) (EVar "high") (EVar "count"))))))))))))))))))))
(DFunDef false "readHeaderFields" (PWild) (EApp (EVar "Err") (ERecordCreate "SexpError" ((fa "seOffset" (ELit (LInt 0))) (fa "sePath" (ELit (LString "header"))) (fa "seWhat" (ELit (LString "expected the module, source, imports, prelude, compiler, format, high and sections fields")))))))
(DTypeSig true "keyDifference" (TyFun (TyCon "FileKey") (TyFun (TyCon "FileKey") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "keyDifference" ((PVar "expected") (PVar "k")) (EIf (EBinOp "/=" (EFieldAccess (EVar "k") "fkModule") (EFieldAccess (EVar "expected") "fkModule")) (EApp (EVar "Some") (ELit (LString "module"))) (EIf (EBinOp "/=" (EFieldAccess (EVar "k") "fkSource") (EFieldAccess (EVar "expected") "fkSource")) (EApp (EVar "Some") (ELit (LString "source"))) (EIf (EBinOp "/=" (EFieldAccess (EVar "k") "fkImports") (EFieldAccess (EVar "expected") "fkImports")) (EApp (EVar "Some") (ELit (LString "imports"))) (EIf (EBinOp "/=" (EFieldAccess (EVar "k") "fkPrelude") (EFieldAccess (EVar "expected") "fkPrelude")) (EApp (EVar "Some") (ELit (LString "prelude"))) (EIf (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "k") "fkCompiler") (ELit (LString ""))) (EBinOp "==" (EFieldAccess (EVar "expected") "fkCompiler") (ELit (LString "")))) (EApp (EVar "Some") (ELit (LString "compiler"))) (EIf (EBinOp "/=" (EFieldAccess (EVar "k") "fkCompiler") (EFieldAccess (EVar "expected") "fkCompiler")) (EApp (EVar "Some") (ELit (LString "compiler"))) (EIf (EBinOp "/=" (EFieldAccess (EVar "k") "fkFormat") (EFieldAccess (EVar "expected") "fkFormat")) (EApp (EVar "Some") (ELit (LString "format"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))
(DTypeSig false "headerFieldCount" (TyCon "Int"))
(DFunDef false "headerFieldCount" () (ELit (LInt 8)))
(DTypeSig true "readModuleFileKey" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyCon "FileKey"))))
(DFunDef false "readModuleFileKey" () (EApp (EVar "readModuleFileKeyWith") (EVar "factsFileCodec")))
(DTypeSig true "readModuleFileKeyWith" (TyFun (TyCon "ModuleFileCodec") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyCon "FileKey")))))
(DFunDef false "readModuleFileKeyWith" ((PVar "codec") (PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "openFramed") (EFieldAccess (EVar "codec") "mfTag")) (EVar "moduleFormatVersion")) (EVar "headerFieldCount")) (EVar "text"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "fields") PWild PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "Malformed")) (EApp (EVar "readHeaderFields") (EVar "fields")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "key") PWild PWild) () (EApp (EVar "Ok") (EVar "key")))))))))))
(DData Private "IndexEntry" () ((variant "IndexEntry" (ConNamed (field "ieJoins" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom")))) (field "ieLength" (TyCon "Int")) (field "ieDigest" (TyCon "String")) (field "ieOrdinal" (TyCon "Int")) (field "ieOffset" (TyCon "Int"))))) ())
(DTypeSig false "decLengthDigest" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "SExp") (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "SexpError")) (TyTuple (TyCon "Int") (TyCon "String")))))))))
(DFunDef false "decLengthDigest" ((PVar "path") (PVar "head") (PVar "i") (PVar "n") (PVar "d")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (EApp (EApp (EApp (EVar "at") (EVar "path")) (EVar "head")) (EVar "i"))) (EVar "n"))) (ELam ((PVar "len")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expectAtom") (EApp (EApp (EApp (EVar "at") (EVar "path")) (EVar "head")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EVar "d"))) (ELam ((PVar "digest")) (EIf (EBinOp "<" (EVar "len") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "refuse") (EApp (EApp (EApp (EVar "at") (EVar "path")) (EVar "head")) (EVar "i"))) (EVar "n")) (ELit (LString "a negative length"))) (EApp (EVar "Ok") (ETuple (EVar "len") (EVar "digest")))))))))
(DTypeSig false "decEntry" (TyApp (TyCon "Reader") (TyCon "IndexEntry")))
(DFunDef false "decEntry" ((PVar "path") (PCon "SList" (PList (PCon "SAtom" (PLit (LString "entry"))) (PVar "js") (PVar "n") (PVar "d")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decJoins") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "entry"))) (ELit (LInt 1)))) (EVar "js"))) (ELam ((PVar "joins")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "decLengthDigest") (EVar "path")) (ELit (LString "entry"))) (ELit (LInt 2))) (EVar "n")) (EVar "d"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "len") (PVar "digest")) () (EApp (EVar "Ok") (ERecordCreate "IndexEntry" ((fa "ieJoins" (EVar "joins")) (fa "ieLength" (EVar "len")) (fa "ieDigest" (EVar "digest")) (fa "ieOrdinal" (ELit (LInt 0))) (fa "ieOffset" (ELit (LInt 0)))))))))))))
(DFunDef false "decEntry" ((PVar "path") (PVar "node")) (EApp (EApp (EApp (EVar "misfit") (EVar "path")) (EListLit (ETuple (ELit (LString "entry")) (ELit (LInt 3))))) (EVar "node")))
(DData Private "CarriedEntry" () ((variant "CarriedEntry" (ConNamed (field "ceLength" (TyCon "Int")) (field "ceDigest" (TyCon "String"))))) ())
(DTypeSig false "decCarried" (TyApp (TyCon "Reader") (TyCon "CarriedEntry")))
(DFunDef false "decCarried" ((PVar "path") (PCon "SList" (PList (PCon "SAtom" (PLit (LString "carried"))) (PVar "n") (PVar "d")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "decLengthDigest") (EVar "path")) (ELit (LString "carried"))) (ELit (LInt 1))) (EVar "n")) (EVar "d"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "len") (PVar "digest")) () (EApp (EVar "Ok") (ERecordCreate "CarriedEntry" ((fa "ceLength" (EVar "len")) (fa "ceDigest" (EVar "digest"))))))))))
(DFunDef false "decCarried" ((PVar "path") (PVar "node")) (EApp (EApp (EApp (EVar "misfit") (EVar "path")) (EListLit (ETuple (ELit (LString "carried")) (ELit (LInt 2))))) (EVar "node")))
(DTypeSig false "readIndex" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "SexpError")) (TyTuple (TyCon "CarriedEntry") (TyApp (TyCon "List") (TyCon "IndexEntry"))))))))
(DFunDef false "readIndex" ((PVar "high") (PVar "count") (PVar "prefix")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseSExp") (EVar "prefix"))) (ELam ((PVar "node")) (EMatch (EVar "node") (arm (PCon "SList" (PCons (PCon "SAtom" (PLit (LString "index"))) (PCons (PVar "n") (PCons (PVar "h") (PCons (PVar "c") (PVar "entries")))))) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (ELit (LString "index/index.1"))) (EVar "n"))) (ELam ((PVar "declared")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (ELit (LString "index/index.2"))) (EVar "h"))) (ELam ((PVar "indexHigh")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "withoutPaths") (ELam ((PVar "p")) (EApp (EApp (EVar "decCarried") (EVar "p")) (EVar "c")))) (ELit (LString "index/index.3")))) (ELam ((PVar "carried")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "withoutPaths") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "listOfSExp") (EVar "decEntry")) (EVar "p")) (EApp (EVar "SList") (EVar "entries"))))) (ELit (LString "index")))) (ELam ((PVar "rows")) (EIf (EBinOp "||" (EBinOp "/=" (EVar "declared") (EVar "count")) (EBinOp "/=" (EApp (EVar "length") (EVar "rows")) (EVar "count"))) (EApp (EVar "Err") (ERecordCreate "SexpError" ((fa "seOffset" (ELit (LInt 0))) (fa "sePath" (ELit (LString "header/sections.1"))) (fa "seWhat" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "header counts ")) (EApp (EVar "$core.display") (EVar "count"))) (ELit (LString " section(s), the index lists "))) (EApp (EVar "$core.display") (EApp (EVar "length") (EVar "rows")))) (ELit (LString ""))))))) (EIf (EBinOp "/=" (EVar "indexHigh") (EVar "high")) (EApp (EVar "Err") (ERecordCreate "SexpError" ((fa "seOffset" (ELit (LInt 0))) (fa "sePath" (ELit (LString "header/high.1"))) (fa "seWhat" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "header high-water ")) (EApp (EVar "$core.display") (EVar "high"))) (ELit (LString ", the index (which the digest covers) says "))) (EApp (EVar "$core.display") (EVar "indexHigh"))) (ELit (LString ""))))))) (EApp (EVar "Ok") (ETuple (EVar "carried") (EApp (EVar "snd") (EApp (EApp (EApp (EVar "mapAccum") (EVar "placeEntry")) (ETuple (ELit (LInt 0)) (EFieldAccess (EVar "carried") "ceLength"))) (EVar "rows")))))))))))))))) (arm PWild () (EApp (EApp (EApp (EVar "misfit") (ELit (LString "index"))) (EListLit (ETuple (ELit (LString "index")) (ELit (LInt 3))))) (EVar "node")))))))
(DTypeSig false "placeEntry" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "IndexEntry") (TyTuple (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "IndexEntry")))))
(DFunDef false "placeEntry" ((PTuple (PVar "n") (PVar "offset")) (PVar "e")) (ETuple (ETuple (EBinOp "+" (EVar "n") (ELit (LInt 1))) (EBinOp "+" (EVar "offset") (EFieldAccess (EVar "e") "ieLength"))) (ERecordUpdate (EVar "e") ((fa "ieOrdinal" (EVar "n")) (fa "ieOffset" (EVar "offset"))))))
(DTypeSig false "checkLength" (TyFun (TyCon "CarriedEntry") (TyFun (TyApp (TyCon "List") (TyCon "IndexEntry")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyCon "Unit"))))))
(DFunDef false "checkLength" ((PVar "carried") (PVar "entries") (PVar "rest")) (EBlock (DoLet false false (PVar "want") (EBinOp "+" (EFieldAccess (EVar "carried") "ceLength") (EApp (EVar "sum") (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "ieLength"))) (EVar "entries"))))) (DoLet false false (PVar "have") (EApp (EVar "S.byteLength") (EVar "rest"))) (DoExpr (EIf (EBinOp "/=" (EVar "want") (EVar "have")) (EApp (EApp (EVar "F.refuse") (ELit (LString "file"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the index lists ")) (EApp (EVar "$core.display") (EVar "want"))) (ELit (LString " byte(s) of sections, the file holds "))) (EApp (EVar "$core.display") (EVar "have"))) (ELit (LString "")))) (EApp (EVar "Ok") (ELit LUnit))))))
(DTypeSig false "readSection" (TyFun (TyCon "ModuleFileCodec") (TyFun (TyCon "ModuleKey") (TyFun (TyCon "String") (TyFun (TyCon "IndexEntry") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyCon "ModuleSection")))))))
(DFunDef false "readSection" ((PVar "codec") (PVar "receiver") (PVar "rest") (PVar "e")) (EBlock (DoLet false false (PVar "path") (EBinOp "++" (EBinOp "++" (ELit (LString "file/")) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "ieOrdinal"))) (ELit (LString "")))) (DoLet false false (PVar "text") (EApp (EApp (EApp (EVar "stringSliceBytes") (EFieldAccess (EVar "e") "ieOffset")) (EBinOp "+" (EFieldAccess (EVar "e") "ieOffset") (EFieldAccess (EVar "e") "ieLength"))) (EVar "rest"))) (DoExpr (EIf (EBinOp "/=" (EApp (EVar "sha256Hex") (EVar "text")) (EFieldAccess (EVar "e") "ieDigest")) (EApp (EApp (EVar "F.refuse") (EVar "path")) (ELit (LString "the section does not match its digest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "withoutPaths") (ELam ((PVar "p")) (EApp (EApp (EApp (EFieldAccess (EVar "codec") "mfDecode") (EVar "receiver")) (EVar "p")) (EVar "text")))) (EVar "path"))) (ELam ((PVar "section")) (EIf (EBinOp "/=" (EApp (EApp (EVar "map") (EVar "joinKey")) (EFieldAccess (EVar "section") "msJoins")) (EApp (EApp (EVar "map") (EVar "joinKey")) (EFieldAccess (EVar "e") "ieJoins"))) (EApp (EApp (EVar "F.refuse") (EVar "path")) (ELit (LString "the section's joins are not the index's"))) (EApp (EVar "Ok") (EVar "section")))))))))
(DTypeSig false "readCarried" (TyFun (TyCon "CarriedEntry") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyApp (TyCon "List") (TyCon "TcDiag"))))))
(DFunDef false "readCarried" ((PVar "carried") (PVar "rest")) (EIf (EBinOp "==" (EFieldAccess (EVar "carried") "ceLength") (ELit (LInt 0))) (EApp (EVar "Ok") (EListLit)) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "text") (EApp (EApp (EApp (EVar "stringSliceBytes") (ELit (LInt 0))) (EFieldAccess (EVar "carried") "ceLength")) (EVar "rest"))) (DoExpr (EIf (EBinOp "/=" (EApp (EVar "sha256Hex") (EVar "text")) (EFieldAccess (EVar "carried") "ceDigest")) (EApp (EApp (EVar "F.refuse") (ELit (LString "file/carried"))) (ELit (LString "the carried block does not match its digest"))) (EApp (EApp (EVar "mapErr") (EVar "Malformed")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseSExp") (EVar "text"))) (ELam ((PVar "node")) (EMatch (EVar "node") (arm (PCon "SList" (PList (PCon "SAtom" (PLit (LString "carried"))) (PVar "ds"))) () (EApp (EApp (EVar "withoutPaths") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "listOfSExp") (EVar "decDiag")) (EVar "p")) (EVar "ds")))) (ELit (LString "carried")))) (arm PWild () (EApp (EApp (EApp (EVar "misfit") (ELit (LString "carried"))) (EListLit (ETuple (ELit (LString "carried")) (ELit (LInt 1))))) (EVar "node")))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "openGated" (TyFun (TyCon "ModuleFileCodec") (TyFun (TyFun (TyCon "FileKey") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyTuple (TyCon "Int") (TyCon "CarriedEntry") (TyApp (TyCon "List") (TyCon "IndexEntry")) (TyCon "String")))))))
(DFunDef false "openGated" ((PVar "codec") (PVar "gate") (PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "openFramedPrefix") (EFieldAccess (EVar "codec") "mfTag")) (EVar "moduleFormatVersion")) (EVar "headerFieldCount")) (EVar "text"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "fields") (PVar "digest") (PVar "prefix") (PVar "rest")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "Malformed")) (EApp (EVar "readHeaderFields") (EVar "fields")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "key") (PVar "high") (PVar "count")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "stale") (EApp (EVar "gate") (EVar "key")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "verifyDigest") (EVar "digest")) (EVar "prefix"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "Malformed")) (EApp (EApp (EApp (EVar "readIndex") (EVar "high")) (EVar "count")) (EVar "prefix")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "carried") (PVar "entries")) () (EApp (EVar "Ok") (ETuple (EVar "high") (EVar "carried") (EVar "entries") (EVar "rest"))))))))))))))))))))
(DTypeSig true "decodeModuleFileGated" (TyFun (TyFun (TyCon "FileKey") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "ModuleKey") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "ModuleSection"))))))))
(DFunDef false "decodeModuleFileGated" () (EApp (EVar "decodeModuleFileGatedWith") (EApp (EVar "factsFileCodecReading") (EVar "fullSectionReader"))))
(DTypeSig true "decodeModuleFileGatedWith" (TyFun (TyCon "ModuleFileCodec") (TyFun (TyFun (TyCon "FileKey") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "ModuleKey") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "ModuleSection")))))))))
(DFunDef false "decodeModuleFileGatedWith" ((PVar "codec") (PVar "gate") (PVar "receiver") (PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "openGated") (EVar "codec")) (EVar "gate")) (EVar "text"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "high") (PVar "carried") (PVar "entries") (PVar "rest")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "checkLength") (EVar "carried")) (EVar "entries")) (EVar "rest"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readCarried") (EVar "carried")) (EVar "rest"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (EApp (EApp (EApp (EVar "readSection") (EVar "codec")) (EVar "receiver")) (EVar "rest"))) (EVar "entries"))) (ELam ((PVar "sections")) (EApp (EVar "Ok") (ETuple (EVar "high") (EVar "sections"))))))))))))))
(DTypeSig true "decodeModuleSectionGated" (TyFun (TyFun (TyCon "FileKey") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyCon "Bool")) (TyFun (TyCon "ModuleKey") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyCon "ModuleInterface")))))))))
(DFunDef false "decodeModuleSectionGated" () (EApp (EVar "decodeModuleSectionGatedWith") (EApp (EVar "factsFileCodecReading") (EVar "fullSectionReader"))))
(DTypeSig true "decodeModuleSectionGatedWith" (TyFun (TyCon "ModuleFileCodec") (TyFun (TyFun (TyCon "FileKey") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyCon "Bool")) (TyFun (TyCon "ModuleKey") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyCon "ModuleInterface"))))))))))
(DFunDef false "decodeModuleSectionGatedWith" ((PVar "codec") (PVar "gate") (PVar "holds") (PVar "receiver") (PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "decodeModuleSectionCarriedWith") (EVar "codec")) (EVar "gate")) (EVar "holds")) (EVar "receiver")) (EVar "text"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "high") (PVar "found")) () (EApp (EVar "Ok") (ETuple (EVar "high") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "found")))))))))
(DTypeSig true "decodeModuleSectionCarriedWith" (TyFun (TyCon "ModuleFileCodec") (TyFun (TyFun (TyCon "FileKey") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyCon "Bool")) (TyFun (TyCon "ModuleKey") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "ModuleInterface") (TyApp (TyCon "List") (TyCon "TcDiag"))))))))))))
(DFunDef false "decodeModuleSectionCarriedWith" ((PVar "codec") (PVar "gate") (PVar "holds") (PVar "receiver") (PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "openGated") (EVar "codec")) (EVar "gate")) (EVar "text"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "high") (PVar "carried") (PVar "entries") (PVar "rest")) () (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "e")) (EApp (EVar "holds") (EFieldAccess (EVar "e") "ieJoins")))) (EVar "entries")) (arm (PCon "None") () (EApp (EVar "Ok") (ETuple (EVar "high") (EVar "None")))) (arm (PCon "Some" (PVar "e")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "checkLength") (EVar "carried")) (EVar "entries")) (EVar "rest"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "readSection") (EVar "codec")) (EVar "receiver")) (EVar "rest")) (EVar "e"))) (ELam ((PVar "section")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readCarried") (EVar "carried")) (EVar "rest"))) (ELam ((PVar "diags")) (EApp (EVar "Ok") (ETuple (EVar "high") (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "section") "msInterface") (EVar "diags"))))))))))))))))))
(DTypeSig false "stale" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyCon "Unit"))))
(DFunDef false "stale" ((PCon "None")) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "stale" ((PCon "Some" (PVar "component"))) (EApp (EVar "Err") (EApp (EVar "StaleKey") (EVar "component"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" true) (mem "Loc" true))))
(DUse false (UseGroup ("frontend" "ast_codec") ((mem "sexpBinderId" false))))
(DUse false (UseGroup ("list") ((mem "mapAccum" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "codeOfText" false) (mem "codeText" false))))
(DUse false (UseGroup ("support" "sexp_value") ((mem "SExp" true) (mem "SexpCursor" false) (mem "SexpError" true) (mem "atomBool" false) (mem "atomInt" false) (mem "cursorAtEnd" false) (mem "cursorAtom" false) (mem "cursorClose" false) (mem "cursorOf" false) (mem "cursorOffset" false) (mem "cursorOpen" false) (mem "cursorPeek" false) (mem "cursorSkip" false) (mem "cursorSkipText" false) (mem "expectAtom" false) (mem "isCloseByte" false) (mem "parseSExp" false) (mem "renderSExp" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" false))))
(DUse false (UseAlias ("types" "interface_frame") "F"))
(DUse false (UseGroup ("types" "interface_ids") ((mem "canonicalIds" false) (mem "effIdsTag" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "InterfaceFault" true) (mem "framedFilePrefix" false) (mem "openFramed" false) (mem "openFramedPrefix" false) (mem "sha256Hex" false) (mem "verifyDigest" false))))
(DUse false (UseGroup ("types" "interface_sexp") ((mem "Reader" false) (mem "at" false) (mem "atomSExp" false) (mem "decCtorPop" false) (mem "decDataCtors" false) (mem "decDeclared" false) (mem "decDeclaredQual" false) (mem "decDispatch" false) (mem "decFunSlots" false) (mem "decFunSlotsQual" false) (mem "decJoins" false) (mem "decMethodSlots" false) (mem "decMethodSlotsQual" false) (mem "decPairAtoms" false) (mem "decRecordPop" false) (mem "decStoredRows" false) (mem "pairAtoms" false) (mem "boolNode" false) (mem "bindingUnder" false) (mem "bindingSExp" false) (mem "cDeclaredPrefixSExp" false) (mem "dataVisSExp" false) (mem "ifaceRefSExp" false) (mem "intNode" false) (mem "listOfSExp" false) (mem "listSExp" false) (mem "methodPredicateSlotSExp" false) (mem "misfit" false) (mem "optionOfSExp" false) (mem "optionSExp" false) (mem "pairOfSExp" false) (mem "pairSExp" false) (mem "predicateSlotSExp" false) (mem "pubSchemeUnder" false) (mem "pubSchemeSExp" false) (mem "recordInfoSExp" false) (mem "refuse" false) (mem "spellingPopSExp" false) (mem "storedRowsSExp" false) (mem "tabKeySExp" false) (mem "tagged" false) (mem "tripleSExp" false) (mem "variantSExp" false) (mem "vecOblUnder" false) (mem "vecOblSExp" false) (mem "withoutPaths" false))))
(DUse false (UseGroup ("types" "module_interface") ((mem "FileKey" true) (mem "FrozenExport" true) (mem "ModuleInterface" true) (mem "ModuleKey" true) (mem "freshModuleSerial" false) (mem "moduleKeyText" false))))
(DUse false (UseGroup ("types" "prelude_interface") ((mem "joinKey" false))))
(DUse false (UseGroup ("types" "publish") ((mem "ModDiags" false) (mem "PubScheme" false) (mem "TcDiag" true) (mem "Behind" true))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" true) (mem "RuntimeType" false) (mem "runtimeTypeFromName" false) (mem "runtimeTypeName" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "MethodGrant" true) (mem "PublishedInvocationView" true))))
(DData Public "ModuleSection" () ((variant "ModuleSection" (ConNamed (field "msJoins" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom")))) (field "msInterface" (TyCon "ModuleInterface"))))) ())
(DData Public "ModuleFileCodec" () ((variant "ModuleFileCodec" (ConNamed (field "mfTag" (TyCon "String")) (field "mfBody" (TyFun (TyCon "ModuleInterface") (TyCon "String"))) (field "mfLine" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyFun (TyCon "String") (TyCon "String")))) (field "mfDecode" (TyCon "SectionReader"))))) ())
(DTypeAlias true "SectionReader" () (TyFun (TyCon "ModuleKey") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyCon "ModuleSection"))))))
(DTypeSig true "factsFileCodec" (TyCon "ModuleFileCodec"))
(DFunDef false "factsFileCodec" () (EApp (EVar "factsFileCodecReading") (EVar "fullSectionReader")))
(DTypeSig true "factsFileCodecReading" (TyFun (TyCon "SectionReader") (TyCon "ModuleFileCodec")))
(DFunDef false "factsFileCodecReading" ((PVar "reader")) (ERecordCreate "ModuleFileCodec" ((fa "mfTag" (EVar "fileTag")) (fa "mfBody" (EVar "sectionBody")) (fa "mfLine" (EVar "sectionLine")) (fa "mfDecode" (EVar "reader")))))
(DTypeSig true "moduleFormatVersion" (TyCon "Int"))
(DFunDef false "moduleFormatVersion" () (ELit (LInt 19)))
(DTypeSig false "fileTag" (TyCon "String"))
(DFunDef false "fileTag" () (ELit (LString "medaka-module")))
(DTypeSig true "isModuleFile" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isModuleFile" ((PVar "text")) (EApp (EApp (EVar "S.startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "fileTag"))) (ELit (LString " ")))) (EVar "text")))
(DTypeSig false "moduleHeaderFields" (TyFun (TyCon "FileKey") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "SExp")))))
(DFunDef false "moduleHeaderFields" ((PVar "k") (PVar "high")) (EListLit (EApp (EApp (EVar "tagged") (ELit (LString "module"))) (EListLit (EApp (EVar "SAtom") (EFieldAccess (EVar "k") "fkModule")))) (EApp (EApp (EVar "tagged") (ELit (LString "source"))) (EListLit (EApp (EVar "SAtom") (EFieldAccess (EVar "k") "fkSource")))) (EApp (EApp (EVar "tagged") (ELit (LString "imports"))) (EListLit (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EVar "SAtom"))) (EFieldAccess (EVar "k") "fkImports")))) (EApp (EApp (EVar "tagged") (ELit (LString "prelude"))) (EListLit (EApp (EApp (EVar "listSExp") (EVar "SAtom")) (EFieldAccess (EVar "k") "fkPrelude")))) (EApp (EApp (EVar "tagged") (ELit (LString "compiler"))) (EListLit (EApp (EVar "SAtom") (EFieldAccess (EVar "k") "fkCompiler")))) (EApp (EApp (EVar "tagged") (ELit (LString "format"))) (EListLit (EApp (EVar "intNode") (EFieldAccess (EVar "k") "fkFormat")))) (EApp (EApp (EVar "tagged") (ELit (LString "high"))) (EListLit (EApp (EVar "intNode") (EVar "high"))))))
(DTypeSig false "locNode" (TyFun (TyCon "Loc") (TyCon "SExp")))
(DFunDef false "locNode" ((PCon "Loc" (PVar "file") (PVar "a") (PVar "b") (PVar "c") (PVar "d"))) (EApp (EApp (EVar "tagged") (ELit (LString "loc"))) (EListLit (EApp (EVar "SAtom") (EVar "file")) (EApp (EVar "intNode") (EVar "a")) (EApp (EVar "intNode") (EVar "b")) (EApp (EVar "intNode") (EVar "c")) (EApp (EVar "intNode") (EVar "d")))))
(DTypeSig false "diagNode" (TyFun (TyCon "TcDiag") (TyCon "SExp")))
(DFunDef false "diagNode" ((PCon "TcDiag" (PVar "code") (PVar "severity") (PVar "loc") (PVar "message") (PVar "help") (PVar "fix") (PVar "behind"))) (EApp (EApp (EVar "tagged") (ELit (LString "tcdiag"))) (EBinOp "++" (EListLit (EApp (EVar "SAtom") (EApp (EVar "codeText") (EVar "code"))) (EApp (EVar "intNode") (EVar "severity")) (EApp (EApp (EVar "optionSExp") (EVar "locNode")) (EVar "loc")) (EApp (EVar "SAtom") (EVar "message")) (EApp (EApp (EVar "optionSExp") (EVar "SAtom")) (EVar "help")) (EApp (EApp (EVar "optionSExp") (EApp (EApp (EVar "pairSExp") (EVar "locNode")) (EVar "SAtom"))) (EVar "fix"))) (EApp (EVar "placesNodes") (EVar "behind")))))
(DTypeSig false "placesNodes" (TyFun (TyCon "Behind") (TyApp (TyCon "List") (TyCon "SExp"))))
(DFunDef false "placesNodes" ((PCon "TcAlsoAt" (PVar "clause") (PVar "others"))) (EListLit (EApp (EVar "SAtom") (EVar "clause")) (EApp (EApp (EVar "listSExp") (EVar "diagNode")) (EVar "others"))))
(DFunDef false "placesNodes" ((PCon "TcClash" PWild)) (EListLit))
(DFunDef false "placesNodes" ((PCon "TcAlone")) (EListLit))
(DTypeSig true "carriedText" (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyCon "String")))
(DFunDef false "carriedText" ((PList)) (ELit (LString "")))
(DFunDef false "carriedText" ((PVar "diags")) (EBinOp "++" (EApp (EVar "renderSExp") (EApp (EApp (EVar "tagged") (ELit (LString "carried"))) (EListLit (EApp (EApp (EVar "listSExp") (EVar "diagNode")) (EVar "diags"))))) (ELit (LString "\n"))))
(DTypeSig false "modDiagsNode" (TyFun (TyCon "ModDiags") (TyCon "SExp")))
(DFunDef false "modDiagsNode" ((PTuple (PVar "mid") (PTuple (PVar "schemes") (PVar "errs") (PVar "warns")))) (EApp (EApp (EVar "tagged") (ELit (LString "moddiags"))) (EListLit (EApp (EVar "SAtom") (EVar "mid")) (EApp (EApp (EVar "listSExp") (ELam ((PVar "b")) (EApp (EApp (EVar "bindingSExp") (EApp (EVar "fst") (EVar "b"))) (EApp (EVar "snd") (EVar "b"))))) (EVar "schemes")) (EApp (EApp (EVar "listSExp") (EVar "diagNode")) (EVar "errs")) (EApp (EApp (EVar "listSExp") (EVar "diagNode")) (EVar "warns")))))
(DTypeSig false "exportNode" (TyFun (TyCon "FrozenExport") (TyCon "SExp")))
(DFunDef false "exportNode" ((PVar "fe")) (EBlock (DoLet false false (PVar "scheme") (EApp (EVar "pubSchemeSExp") (EFieldAccess (EVar "fe") "feScheme"))) (DoExpr (EApp (EApp (EVar "tagged") (ELit (LString "export"))) (EListLit (EVar "scheme") (EApp (EApp (EVar "standaloneNode") (EVar "scheme")) (EFieldAccess (EVar "fe") "feStandalone")) (EApp (EVar "boolNode") (EFieldAccess (EVar "fe") "feExtern")) (EApp (EVar "boolNode") (EFieldAccess (EVar "fe") "feDictionary")))))))
(DTypeSig false "standaloneNode" (TyFun (TyCon "SExp") (TyFun (TyApp (TyCon "Option") (TyCon "PubScheme")) (TyCon "SExp"))))
(DFunDef false "standaloneNode" ((PVar "scheme") (PCon "Some" (PVar "alt"))) (EBlock (DoLet false false (PVar "node") (EApp (EVar "pubSchemeSExp") (EVar "alt"))) (DoExpr (EIf (EBinOp "==" (EVar "node") (EVar "scheme")) (EApp (EVar "SAtom") (ELit (LString "same"))) (EApp (EApp (EVar "tagged") (ELit (LString "some"))) (EListLit (EVar "node")))))))
(DFunDef false "standaloneNode" (PWild (PCon "None")) (EApp (EVar "SAtom") (ELit (LString "none"))))
(DTypeSig true "grantNode" (TyFun (TyCon "MethodGrant") (TyCon "SExp")))
(DFunDef false "grantNode" ((PVar "g")) (EApp (EApp (EVar "tagged") (ELit (LString "grant"))) (EListLit (EApp (EVar "intNode") (EFieldAccess (EVar "g") "mgArity")) (EApp (EApp (EVar "listSExp") (EVar "SAtom")) (EFieldAccess (EVar "g") "mgNames")) (EApp (EVar "intNode") (EFieldAccess (EVar "g") "mgTails")))))
(DTypeSig false "binderNode" (TyFun (TyCon "BinderRow") (TyCon "SExp")))
(DFunDef false "binderNode" ((PVar "row")) (EApp (EVar "SList") (EListLit (EApp (EVar "sexpBinderId") (EFieldAccess (EVar "row") "brId")) (EApp (EVar "SAtom") (EFieldAccess (EVar "row") "brName")) (EApp (EVar "SAtom") (EApp (EVar "runtimeTypeName") (EFieldAccess (EVar "row") "brType"))) (EApp (EVar "optionList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (EApp (EVar "SAtom") (EApp (EVar "runtimeTypeName") (EVar "t"))))) (EFieldAccess (EVar "row") "brReturns"))) (EApp (EVar "boolNode") (EFieldAccess (EVar "row") "brSigned")))))
(DTypeSig false "optionList" (TyFun (TyApp (TyCon "Option") (TyCon "SExp")) (TyCon "SExp")))
(DFunDef false "optionList" ((PCon "None")) (EApp (EVar "SList") (EListLit)))
(DFunDef false "optionList" ((PCon "Some" (PVar "x"))) (EApp (EVar "SList") (EListLit (EVar "x"))))
(DTypeSig false "interfaceNode" (TyFun (TyCon "ModuleInterface") (TyCon "SExp")))
(DFunDef false "interfaceNode" ((PCon "ModuleInterface" (PVar "_key") (PVar "_keyText") (PVar "_serial") (PVar "_content") (PVar "row") (PVar "exports") (PVar "_private") (PVar "dispatchIdx") (PVar "dataCtors") (PVar "ctorPop") (PVar "recordPop") (PVar "funSlots") (PVar "funSlotsQual") (PVar "declared") (PVar "declaredQual") (PVar "methodSlots") (PVar "methodSlotsQual") (PVar "schemeObls") (PVar "existentials") (PVar "patternAuth") (PVar "anyEx") (PVar "_evTable") (PVar "binders") (PVar "topIds") (PVar "grants") (PVar "sticky") (PVar "storedReads") (PVar "_view") (PVar "_trees"))) (EApp (EApp (EVar "tagged") (ELit (LString "module-interface"))) (EListLit (EApp (EVar "modDiagsNode") (EVar "row")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EVar "exportNode"))) (EVar "exports")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EApp (EApp (EVar "pairSExp") (EVar "ifaceRefSExp")) (EVar "SAtom"))) (EVar "intNode"))) (EVar "dispatchIdx")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "tabKeySExp")) (EApp (EApp (EApp (EVar "tripleSExp") (EVar "dataVisSExp")) (EApp (EVar "listSExp") (EVar "SAtom"))) (EApp (EVar "listSExp") (EVar "variantSExp"))))) (EVar "dataCtors")) (EApp (EApp (EVar "spellingPopSExp") (EVar "pubSchemeSExp")) (EVar "ctorPop")) (EApp (EApp (EVar "spellingPopSExp") (EVar "recordInfoSExp")) (EVar "recordPop")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EApp (EVar "listSExp") (EVar "predicateSlotSExp")))) (EVar "funSlots")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "pairAtoms")) (EApp (EVar "listSExp") (EVar "predicateSlotSExp")))) (EVar "funSlotsQual")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EVar "cDeclaredPrefixSExp"))) (EVar "declared")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "pairAtoms")) (EVar "cDeclaredPrefixSExp"))) (EVar "declaredQual")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EApp (EVar "listSExp") (EVar "methodPredicateSlotSExp")))) (EVar "methodSlots")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "pairAtoms")) (EApp (EVar "listSExp") (EVar "methodPredicateSlotSExp")))) (EVar "methodSlotsQual")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "pairAtoms")) (EApp (EVar "listSExp") (EVar "vecOblSExp")))) (EVar "schemeObls")) (EApp (EApp (EVar "listSExp") (EVar "intNode")) (EVar "existentials")) (EApp (EApp (EVar "listSExp") (EVar "intNode")) (EVar "patternAuth")) (EApp (EVar "boolNode") (EVar "anyEx")) (EApp (EApp (EVar "listSExp") (EVar "binderNode")) (EVar "binders")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EApp (EVar "listSExp") (EVar "intNode")))) (EVar "topIds")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EVar "grantNode"))) (EVar "grants")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EVar "diagNode"))) (EVar "sticky")) (EApp (EVar "storedRowsSExp") (EVar "storedReads")))))
(DTypeSig true "observedInterfaceText" (TyFun (TyCon "ModuleInterface") (TyCon "String")))
(DFunDef false "observedInterfaceText" ((PVar "mi")) (EBlock (DoLet false false (PTuple (PVar "mid") PWild) (EFieldAccess (EVar "mi") "miRow")) (DoLet false false (PVar "effIds") (ELam ((PVar "ids")) (EApp (EApp (EVar "tagged") (EVar "effIdsTag")) (EListLit (EApp (EApp (EVar "listSExp") (EVar "intNode")) (EVar "ids")))))) (DoExpr (EApp (EVar "renderSExp") (EApp (EVar "canonicalIds") (EApp (EApp (EVar "tagged") (ELit (LString "observed"))) (EListLit (EApp (EVar "interfaceNode") (ERecordUpdate (EVar "mi") ((fa "miRow" (ETuple (EVar "mid") (ETuple (EListLit) (EListLit) (EListLit)))) (fa "miBinders" (EListLit)) (fa "miExistentials" (EListLit)) (fa "miPatternAuth" (EListLit)) (fa "miTopIds" (EListLit)) (fa "miSticky" (EListLit))))) (EApp (EVar "effIds") (EFieldAccess (EVar "mi") "miExistentials")) (EApp (EVar "effIds") (EFieldAccess (EVar "mi") "miPatternAuth")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EVar "effIds"))) (EFieldAccess (EVar "mi") "miTopIds")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EVar "stickyNode"))) (EFieldAccess (EVar "mi") "miSticky")))))))))
(DTypeSig false "stickyNode" (TyFun (TyCon "TcDiag") (TyCon "SExp")))
(DFunDef false "stickyNode" ((PCon "TcDiag" (PVar "code") (PVar "severity") PWild (PVar "message") PWild PWild PWild)) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (EApp (EVar "codeText") (EVar "code"))) (EApp (EVar "intNode") (EVar "severity")) (EApp (EVar "SAtom") (EVar "message")))))
(DTypeSig true "observedIdentity" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String")))))
(DFunDef false "observedIdentity" ((PVar "decls") (PVar "observed") (PVar "imports")) (EApp (EVar "sha256Hex") (EApp (EApp (EVar "S.join") (ELit (LString "\n"))) (EBinOp "::" (ELit (LString "mdk-observed-1")) (EBinOp "::" (EVar "decls") (EBinOp "::" (EApp (EVar "sha256Hex") (EVar "observed")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "i") (PVar "ident"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "ident"))) (ELit (LString ""))))) (EVar "imports"))))))))
(DTypeSig false "sectionBody" (TyFun (TyCon "ModuleInterface") (TyCon "String")))
(DFunDef false "sectionBody" ((PVar "mi")) (EApp (EVar "renderSExp") (EApp (EVar "interfaceNode") (EVar "mi"))))
(DTypeSig false "joinsNode" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyCon "SExp")))
(DFunDef false "joinsNode" ((PVar "joins")) (EApp (EApp (EVar "tagged") (ELit (LString "joins"))) (EListLit (EApp (EApp (EVar "listSExp") (EApp (EVar "listSExp") (EVar "atomSExp"))) (EVar "joins")))))
(DTypeSig false "sectionLine" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "sectionLine" ((PVar "joins") (PVar "body")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(section ")) (EApp (EVar "$core.display") (EApp (EVar "renderSExp") (EApp (EVar "joinsNode") (EVar "joins"))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "body"))) (ELit (LString ")\n"))))
(DTypeSig false "indexLine" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyCon "String"))) (TyCon "String")))))
(DFunDef false "indexLine" ((PVar "high") (PVar "carried") (PVar "lines")) (EBinOp "++" (EApp (EVar "renderSExp") (EApp (EApp (EVar "tagged") (ELit (LString "index"))) (EBinOp "::" (EApp (EVar "intNode") (EApp (EMethodRef "length") (EVar "lines"))) (EBinOp "::" (EApp (EVar "intNode") (EVar "high")) (EBinOp "::" (EApp (EApp (EVar "tagged") (ELit (LString "carried"))) (EListLit (EApp (EVar "intNode") (EApp (EVar "S.byteLength") (EVar "carried"))) (EApp (EVar "SAtom") (EApp (EVar "sha256Hex") (EVar "carried"))))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "joins") (PVar "text"))) (EApp (EApp (EVar "tagged") (ELit (LString "entry"))) (EListLit (EApp (EVar "joinsNode") (EVar "joins")) (EApp (EVar "intNode") (EApp (EVar "S.byteLength") (EVar "text"))) (EApp (EVar "SAtom") (EApp (EVar "sha256Hex") (EVar "text"))))))) (EVar "lines"))))))) (ELit (LString "\n"))))
(DTypeSig true "encodeModuleFile" (TyFun (TyCon "FileKey") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "ModuleSection")) (TyCon "String")))))
(DFunDef false "encodeModuleFile" () (EApp (EVar "encodeModuleFileWith") (EVar "factsFileCodec")))
(DTypeSig true "encodeModuleFileWith" (TyFun (TyCon "ModuleFileCodec") (TyFun (TyCon "FileKey") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "ModuleSection")) (TyCon "String"))))))
(DFunDef false "encodeModuleFileWith" ((PVar "codec") (PVar "key") (PVar "high")) (EApp (EApp (EApp (EApp (EVar "encodeModuleFileCarrying") (EVar "codec")) (EVar "key")) (EVar "high")) (EListLit)))
(DTypeSig true "encodeModuleFileCarrying" (TyFun (TyCon "ModuleFileCodec") (TyFun (TyCon "FileKey") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyFun (TyApp (TyCon "List") (TyCon "ModuleSection")) (TyCon "String")))))))
(DFunDef false "encodeModuleFileCarrying" ((PVar "codec") (PVar "key") (PVar "high") (PVar "carried") (PVar "sections")) (EApp (EApp (EApp (EApp (EApp (EVar "encodeModuleFileOf") (EVar "codec")) (EVar "key")) (EVar "high")) (EApp (EVar "carriedText") (EVar "carried"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (ETuple (EFieldAccess (EVar "s") "msJoins") (EApp (EFieldAccess (EVar "codec") "mfBody") (EFieldAccess (EVar "s") "msInterface"))))) (EVar "sections"))))
(DTypeSig true "encodeModuleFileOf" (TyFun (TyCon "ModuleFileCodec") (TyFun (TyCon "FileKey") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyCon "String"))) (TyCon "String")))))))
(DFunDef false "encodeModuleFileOf" ((PVar "codec") (PVar "key") (PVar "high") (PVar "block") (PVar "bodies")) (EBlock (DoLet false false (PVar "lines") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "joins") (PVar "body"))) (ETuple (EVar "joins") (EApp (EApp (EFieldAccess (EVar "codec") "mfLine") (EVar "joins")) (EVar "body"))))) (EVar "bodies"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "framedFilePrefix") (EFieldAccess (EVar "codec") "mfTag")) (EVar "moduleFormatVersion")) (EBinOp "++" (EApp (EApp (EVar "moduleHeaderFields") (EVar "key")) (EVar "high")) (EListLit (EApp (EApp (EVar "tagged") (ELit (LString "sections"))) (EListLit (EApp (EVar "intNode") (EApp (EMethodRef "length") (EVar "lines")))))))) (EApp (EApp (EApp (EVar "indexLine") (EVar "high")) (EVar "block")) (EVar "lines"))) (EBinOp "++" (EVar "block") (EApp (EApp (EVar "stringJoin") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "lines"))))))))
(DTypeSig false "decLoc" (TyApp (TyCon "Reader") (TyCon "Loc")))
(DFunDef false "decLoc" ((PVar "path") (PCon "SList" (PList (PCon "SAtom" (PLit (LString "loc"))) (PVar "f") (PVar "a") (PVar "b") (PVar "c") (PVar "d")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expectAtom") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "loc"))) (ELit (LInt 1)))) (EVar "f"))) (ELam ((PVar "file")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "loc"))) (ELit (LInt 2)))) (EVar "a"))) (ELam ((PVar "a1")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "loc"))) (ELit (LInt 3)))) (EVar "b"))) (ELam ((PVar "b1")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "loc"))) (ELit (LInt 4)))) (EVar "c"))) (ELam ((PVar "c1")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "loc"))) (ELit (LInt 5)))) (EVar "d"))) (ELam ((PVar "d1")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "a1")) (EVar "b1")) (EVar "c1")) (EVar "d1"))))))))))))))
(DFunDef false "decLoc" ((PVar "path") (PVar "node")) (EApp (EApp (EApp (EVar "misfit") (EVar "path")) (EListLit (ETuple (ELit (LString "loc")) (ELit (LInt 5))))) (EVar "node")))
(DTypeSig false "decDiag" (TyApp (TyCon "Reader") (TyCon "TcDiag")))
(DFunDef false "decDiag" ((PVar "path") (PCon "SList" (PCons (PCon "SAtom" (PLit (LString "tcdiag"))) (PCons (PVar "c") (PCons (PVar "s") (PCons (PVar "l") (PCons (PVar "m") (PCons (PVar "h") (PCons (PVar "f") (PVar "places")))))))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expectAtom") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "tcdiag"))) (ELit (LInt 1)))) (EVar "c"))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "codeOfText") (EVar "name")) (arm (PCon "Some" (PVar "known")) () (EApp (EVar "Ok") (EVar "known"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "refuse") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "tcdiag"))) (ELit (LInt 1)))) (EVar "c")) (ELit (LString "not a live diagnostic code")))))) (ELam ((PVar "code")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "tcdiag"))) (ELit (LInt 2)))) (EVar "s"))) (ELam ((PVar "severity")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "optionOfSExp") (EVar "decLoc")) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "tcdiag"))) (ELit (LInt 3)))) (EVar "l"))) (ELam ((PVar "loc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expectAtom") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "tcdiag"))) (ELit (LInt 4)))) (EVar "m"))) (ELam ((PVar "message")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "optionOfSExp") (EVar "expectAtom")) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "tcdiag"))) (ELit (LInt 5)))) (EVar "h"))) (ELam ((PVar "help")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "optionOfSExp") (EApp (EApp (EVar "pairOfSExp") (EVar "decLoc")) (EVar "expectAtom"))) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "tcdiag"))) (ELit (LInt 6)))) (EVar "f"))) (ELam ((PVar "fix")) (EApp (EApp (EVar "$core.andThen") (EMatch (EVar "places") (arm (PList) () (EApp (EVar "Ok") (EVar "TcAlone"))) (arm (PList (PVar "clause") (PVar "others")) () (EApp (EApp (EApp (EDictApp "map2") (EVar "TcAlsoAt")) (EApp (EApp (EVar "expectAtom") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "tcdiag"))) (ELit (LInt 7)))) (EVar "clause"))) (EApp (EApp (EApp (EVar "listOfSExp") (EVar "decDiag")) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "tcdiag"))) (ELit (LInt 8)))) (EVar "others")))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "path")) (EApp (EVar "SList") (EVar "places"))) (ELit (LString "expected no places, or a clause and a list")))))) (ELam ((PVar "behind")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (EVar "severity")) (EVar "loc")) (EVar "message")) (EVar "help")) (EVar "fix")) (EVar "behind"))))))))))))))))))))
(DFunDef false "decDiag" ((PVar "path") (PVar "node")) (EApp (EApp (EApp (EVar "misfit") (EVar "path")) (EListLit (ETuple (ELit (LString "tcdiag")) (ELit (LInt 6))))) (EVar "node")))
(DTypeSig false "decModDiags" (TyApp (TyCon "Reader") (TyCon "ModDiags")))
(DFunDef false "decModDiags" ((PVar "path") (PCon "SList" (PList (PCon "SAtom" (PLit (LString "moddiags"))) (PVar "m") (PVar "ss") (PVar "es") (PVar "ws")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expectAtom") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "moddiags"))) (ELit (LInt 1)))) (EVar "m"))) (ELam ((PVar "mid")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EVar "bindingUnder")) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "moddiags"))) (ELit (LInt 2)))) (EVar "ss"))) (ELam ((PVar "schemes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EVar "decDiag")) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "moddiags"))) (ELit (LInt 3)))) (EVar "es"))) (ELam ((PVar "errs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EVar "decDiag")) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "moddiags"))) (ELit (LInt 4)))) (EVar "ws"))) (ELam ((PVar "warns")) (EApp (EVar "Ok") (ETuple (EVar "mid") (ETuple (EVar "schemes") (EVar "errs") (EVar "warns")))))))))))))
(DFunDef false "decModDiags" ((PVar "path") (PVar "node")) (EApp (EApp (EApp (EVar "misfit") (EVar "path")) (EListLit (ETuple (ELit (LString "moddiags")) (ELit (LInt 4))))) (EVar "node")))
(DTypeSig false "decStandalone" (TyFun (TyCon "PubScheme") (TyApp (TyCon "Reader") (TyApp (TyCon "Option") (TyCon "PubScheme")))))
(DFunDef false "decStandalone" ((PVar "scheme") PWild (PCon "SAtom" (PLit (LString "same")))) (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "scheme"))))
(DFunDef false "decStandalone" (PWild PWild (PCon "SAtom" (PLit (LString "none")))) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "decStandalone" (PWild (PVar "path") (PCon "SList" (PList (PCon "SAtom" (PLit (LString "some"))) (PVar "x")))) (EApp (EApp (EMethodRef "map") (EVar "Some")) (EApp (EApp (EVar "pubSchemeUnder") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "some"))) (ELit (LInt 1)))) (EVar "x"))))
(DFunDef false "decStandalone" (PWild (PVar "path") (PVar "node")) (EApp (EApp (EApp (EVar "misfit") (EVar "path")) (EListLit (ETuple (ELit (LString "none")) (ELit (LInt 0))) (ETuple (ELit (LString "same")) (ELit (LInt 0))) (ETuple (ELit (LString "some")) (ELit (LInt 1))))) (EVar "node")))
(DTypeSig false "decExport" (TyApp (TyCon "Reader") (TyCon "FrozenExport")))
(DFunDef false "decExport" ((PVar "path") (PCon "SList" (PList (PCon "SAtom" (PLit (LString "export"))) (PVar "s") (PVar "alt") (PVar "ext") (PVar "dict")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "pubSchemeUnder") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "export"))) (ELit (LInt 1)))) (EVar "s"))) (ELam ((PVar "scheme")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "decStandalone") (EVar "scheme")) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "export"))) (ELit (LInt 2)))) (EVar "alt"))) (ELam ((PVar "standalone")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomBool") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "export"))) (ELit (LInt 3)))) (EVar "ext"))) (ELam ((PVar "isExtern")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomBool") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "export"))) (ELit (LInt 4)))) (EVar "dict"))) (ELam ((PVar "dictionary")) (EApp (EVar "Ok") (ERecordCreate "FrozenExport" ((fa "feScheme" (EVar "scheme")) (fa "feStandalone" (EVar "standalone")) (fa "feExtern" (EVar "isExtern")) (fa "feDictionary" (EVar "dictionary"))))))))))))))
(DFunDef false "decExport" ((PVar "path") (PVar "node")) (EApp (EApp (EApp (EVar "misfit") (EVar "path")) (EListLit (ETuple (ELit (LString "export")) (ELit (LInt 4))))) (EVar "node")))
(DTypeSig true "decGrant" (TyApp (TyCon "Reader") (TyCon "MethodGrant")))
(DFunDef false "decGrant" ((PVar "path") (PCon "SList" (PList (PCon "SAtom" (PLit (LString "grant"))) (PVar "a") (PVar "ns") (PVar "t")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "grant"))) (ELit (LInt 1)))) (EVar "a"))) (ELam ((PVar "arity")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EVar "expectAtom")) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "grant"))) (ELit (LInt 2)))) (EVar "ns"))) (ELam ((PVar "names")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "grant"))) (ELit (LInt 3)))) (EVar "t"))) (ELam ((PVar "tails")) (EApp (EVar "Ok") (ERecordCreate "MethodGrant" ((fa "mgArity" (EVar "arity")) (fa "mgNames" (EVar "names")) (fa "mgTails" (EVar "tails"))))))))))))
(DFunDef false "decGrant" ((PVar "path") (PVar "node")) (EApp (EApp (EApp (EVar "misfit") (EVar "path")) (EListLit (ETuple (ELit (LString "grant")) (ELit (LInt 3))))) (EVar "node")))
(DTypeSig false "decBinderId" (TyApp (TyCon "Reader") (TyCon "BinderId")))
(DFunDef false "decBinderId" ((PVar "path") (PCon "SAtom" (PVar "n"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "BinderId") (ELit (LString "")))) (EApp (EApp (EVar "atomInt") (EVar "path")) (EApp (EVar "SAtom") (EVar "n")))))
(DFunDef false "decBinderId" ((PVar "path") (PCon "SList" (PList (PCon "SAtom" (PVar "m")) (PVar "n")))) (EApp (EApp (EMethodRef "map") (EApp (EVar "BinderId") (EVar "m"))) (EApp (EApp (EVar "atomInt") (EVar "path")) (EVar "n"))))
(DFunDef false "decBinderId" ((PVar "path") (PVar "node")) (EApp (EApp (EApp (EVar "refuse") (EVar "path")) (EVar "node")) (ELit (LString "expected a binder id"))))
(DTypeSig false "decRuntimeType" (TyApp (TyCon "Reader") (TyCon "RuntimeType")))
(DFunDef false "decRuntimeType" ((PVar "path") (PVar "node")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expectAtom") (EVar "path")) (EVar "node"))) (ELam ((PVar "name")) (EMatch (EApp (EVar "runtimeTypeFromName") (EVar "name")) (arm (PCon "Some" (PVar "t")) () (EApp (EVar "Ok") (EVar "t"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "refuse") (EVar "path")) (EVar "node")) (ELit (LString "unknown runtime type"))))))))
(DTypeSig false "decBinder" (TyApp (TyCon "Reader") (TyCon "BinderRow")))
(DFunDef false "decBinder" ((PVar "path") (PCon "SList" (PList (PVar "i") (PVar "n") (PVar "t") (PVar "r") (PVar "s")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decBinderId") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "binder"))) (ELit (LInt 1)))) (EVar "i"))) (ELam ((PVar "bid")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expectAtom") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "binder"))) (ELit (LInt 2)))) (EVar "n"))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decRuntimeType") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "binder"))) (ELit (LInt 3)))) (EVar "t"))) (ELam ((PVar "ty")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EVar "decRuntimeType")) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "binder"))) (ELit (LInt 4)))) (EVar "r"))) (ELam ((PVar "returns")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomBool") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "binder"))) (ELit (LInt 5)))) (EVar "s"))) (ELam ((PVar "signed")) (EApp (EApp (EVar "$core.andThen") (EMatch (EVar "returns") (arm (PList) () (EApp (EVar "Ok") (EVar "None"))) (arm (PList (PVar "x")) () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "x")))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "binder"))) (ELit (LInt 4)))) (EVar "r")) (ELit (LString "expected at most one type")))))) (ELam ((PVar "returned")) (EApp (EVar "Ok") (ERecordCreate "BinderRow" ((fa "brId" (EVar "bid")) (fa "brName" (EVar "name")) (fa "brType" (EVar "ty")) (fa "brReturns" (EVar "returned")) (fa "brSigned" (EVar "signed"))))))))))))))))))
(DFunDef false "decBinder" ((PVar "path") (PVar "node")) (EApp (EApp (EApp (EVar "refuse") (EVar "path")) (EVar "node")) (ELit (LString "expected a binder row of five fields"))))
(DTypeSig false "decInterface" (TyFun (TyCon "ModuleKey") (TyApp (TyCon "Reader") (TyCon "ModuleInterface"))))
(DFunDef false "decInterface" ((PVar "key") (PVar "path") (PCon "SList" (PList (PCon "SAtom" (PLit (LString "module-interface"))) (PVar "n1") (PVar "n2") (PVar "n3") (PVar "n4") (PVar "n5") (PVar "n6") (PVar "n7") (PVar "n8") (PVar "n9") (PVar "n10") (PVar "n11") (PVar "n12") (PVar "n13") (PVar "n14") (PVar "n15") (PVar "n16") (PVar "n17") (PVar "n18") (PVar "n19") (PVar "n20") (PVar "n21")))) (ELet false (PVar "p") (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "module-interface"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decModDiags") (EApp (EVar "p") (ELit (LInt 1)))) (EVar "n1"))) (ELam ((PVar "row")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EApp (EApp (EVar "pairOfSExp") (EVar "expectAtom")) (EVar "decExport"))) (EApp (EVar "p") (ELit (LInt 2)))) (EVar "n2"))) (ELam ((PVar "exports")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decDispatch") (EApp (EVar "p") (ELit (LInt 3)))) (EVar "n3"))) (ELam ((PVar "dispatchIdx")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decDataCtors") (EApp (EVar "p") (ELit (LInt 4)))) (EVar "n4"))) (ELam ((PVar "dataCtors")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decCtorPop") (EApp (EVar "p") (ELit (LInt 5)))) (EVar "n5"))) (ELam ((PVar "ctorPop")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decRecordPop") (EApp (EVar "p") (ELit (LInt 6)))) (EVar "n6"))) (ELam ((PVar "recordPop")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decFunSlots") (EApp (EVar "p") (ELit (LInt 7)))) (EVar "n7"))) (ELam ((PVar "funSlots")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decFunSlotsQual") (EApp (EVar "p") (ELit (LInt 8)))) (EVar "n8"))) (ELam ((PVar "funSlotsQual")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decDeclared") (EApp (EVar "p") (ELit (LInt 9)))) (EVar "n9"))) (ELam ((PVar "declared")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decDeclaredQual") (EApp (EVar "p") (ELit (LInt 10)))) (EVar "n10"))) (ELam ((PVar "declaredQual")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decMethodSlots") (EApp (EVar "p") (ELit (LInt 11)))) (EVar "n11"))) (ELam ((PVar "methodSlots")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decMethodSlotsQual") (EApp (EVar "p") (ELit (LInt 12)))) (EVar "n12"))) (ELam ((PVar "methodSlotsQual")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EApp (EApp (EVar "pairOfSExp") (EVar "decPairAtoms")) (EApp (EVar "listOfSExp") (EVar "vecOblUnder")))) (EApp (EVar "p") (ELit (LInt 13)))) (EVar "n13"))) (ELam ((PVar "schemeObls")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EVar "atomInt")) (EApp (EVar "p") (ELit (LInt 14)))) (EVar "n14"))) (ELam ((PVar "existentials")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EVar "atomInt")) (EApp (EVar "p") (ELit (LInt 15)))) (EVar "n15"))) (ELam ((PVar "patternAuth")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomBool") (EApp (EVar "p") (ELit (LInt 16)))) (EVar "n16"))) (ELam ((PVar "anyEx")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EVar "decBinder")) (EApp (EVar "p") (EVar "binderField"))) (EVar "n17"))) (ELam ((PVar "binders")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EApp (EApp (EVar "pairOfSExp") (EVar "expectAtom")) (EApp (EVar "listOfSExp") (EVar "atomInt")))) (EApp (EVar "p") (ELit (LInt 18)))) (EVar "n18"))) (ELam ((PVar "topIds")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EApp (EApp (EVar "pairOfSExp") (EVar "expectAtom")) (EVar "decGrant"))) (EApp (EVar "p") (ELit (LInt 19)))) (EVar "n19"))) (ELam ((PVar "grants")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EApp (EApp (EVar "pairOfSExp") (EVar "expectAtom")) (EVar "decDiag"))) (EApp (EVar "p") (ELit (LInt 20)))) (EVar "n20"))) (ELam ((PVar "sticky")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decStoredRows") (EApp (EVar "p") (ELit (LInt 21)))) (EVar "n21"))) (ELam ((PVar "storedReads")) (EApp (EVar "Ok") (ERecordCreate "ModuleInterface" ((fa "miKey" (EVar "key")) (fa "miKeyText" (EApp (EVar "moduleKeyText") (EVar "key"))) (fa "miSerial" (EApp (EVar "freshModuleSerial") (ELit LUnit))) (fa "miContent" (ELit (LString ""))) (fa "miRow" (EVar "row")) (fa "miExports" (EVar "exports")) (fa "miPrivate" (EListLit)) (fa "miDispatchIdx" (EVar "dispatchIdx")) (fa "miDataCtors" (EVar "dataCtors")) (fa "miCtorPop" (EVar "ctorPop")) (fa "miRecordPop" (EVar "recordPop")) (fa "miFunSlots" (EVar "funSlots")) (fa "miFunSlotsQual" (EVar "funSlotsQual")) (fa "miDeclared" (EVar "declared")) (fa "miDeclaredQual" (EVar "declaredQual")) (fa "miMethodSlots" (EVar "methodSlots")) (fa "miMethodSlotsQual" (EVar "methodSlotsQual")) (fa "miSchemeOblsQual" (EVar "schemeObls")) (fa "miExistentials" (EVar "existentials")) (fa "miPatternAuth" (EVar "patternAuth")) (fa "miAnyExistentials" (EVar "anyEx")) (fa "miEvTable" (EListLit)) (fa "miBinders" (EVar "binders")) (fa "miTopIds" (EVar "topIds")) (fa "miMethodGrants" (EVar "grants")) (fa "miSticky" (EVar "sticky")) (fa "miStoredReads" (EVar "storedReads")) (fa "miInvocationView" (EApp (EApp (EApp (EVar "PublishedInvocationView") (EListLit)) (EListLit)) (EListLit))) (fa "miTrees" (EVar "None")))))))))))))))))))))))))))))))))))))))))))))))))
(DFunDef false "decInterface" (PWild (PVar "path") (PVar "node")) (EApp (EApp (EApp (EVar "misfit") (EVar "path")) (EListLit (ETuple (ELit (LString "module-interface")) (ELit (LInt 21))))) (EVar "node")))
(DTypeSig false "decSection" (TyFun (TyCon "ModuleKey") (TyApp (TyCon "Reader") (TyCon "ModuleSection"))))
(DFunDef false "decSection" ((PVar "key") (PVar "path") (PCon "SList" (PList (PCon "SAtom" (PLit (LString "section"))) (PVar "js") (PVar "i")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decJoins") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "section"))) (ELit (LInt 1)))) (EVar "js"))) (ELam ((PVar "joins")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "decInterface") (EVar "key")) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "section"))) (ELit (LInt 2)))) (EVar "i"))) (ELam ((PVar "value")) (EApp (EVar "Ok") (ERecordCreate "ModuleSection" ((fa "msJoins" (EVar "joins")) (fa "msInterface" (EVar "value"))))))))))
(DFunDef false "decSection" (PWild (PVar "path") (PVar "node")) (EApp (EApp (EApp (EVar "misfit") (EVar "path")) (EListLit (ETuple (ELit (LString "section")) (ELit (LInt 2))))) (EVar "node")))
(DTypeSig true "fullSectionReader" (TyCon "SectionReader"))
(DFunDef false "fullSectionReader" ((PVar "key") (PVar "path") (PVar "text")) (EApp (EApp (EVar "mapErr") (EVar "Malformed")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseSExp") (EVar "text"))) (ELam ((PVar "node")) (EApp (EApp (EApp (EVar "decSection") (EVar "key")) (EVar "path")) (EVar "node"))))))
(DTypeSig true "factsSectionReader" (TyCon "SectionReader"))
(DFunDef false "factsSectionReader" ((PVar "key") (PVar "path") (PVar "text")) (EMatch (EApp (EApp (EApp (EVar "skimSection") (EVar "key")) (EVar "path")) (EVar "text")) (arm (PCon "Ok" (PVar "section")) () (EApp (EVar "Ok") (EVar "section"))) (arm (PCon "Err" PWild) () (EApp (EApp (EApp (EVar "fullSectionReader") (EVar "key")) (EVar "path")) (EVar "text")))))
(DTypeSig false "binderField" (TyCon "Int"))
(DFunDef false "binderField" () (ELit (LInt 17)))
(DTypeSig false "firstSkimmedField" (TyCon "Int"))
(DFunDef false "firstSkimmedField" () (ELit (LInt 2)))
(DTypeSig false "skimSection" (TyFun (TyCon "ModuleKey") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "SexpError")) (TyCon "ModuleSection"))))))
(DFunDef false "skimSection" ((PVar "key") (PVar "path") (PVar "text")) (EBlock (DoLet false false (PVar "cur") (EApp (EVar "cursorOf") (EVar "text"))) (DoExpr (EApp (EVar "cursorOpen") (EVar "cur"))) (DoLet false false (PVar "sectionTag") (EApp (EVar "cursorAtom") (EVar "cur"))) (DoLet false false (PVar "joins") (EApp (EVar "cursorSkipText") (EVar "cur"))) (DoExpr (EApp (EVar "cursorOpen") (EVar "cur"))) (DoLet false false (PVar "interfaceTag") (EApp (EVar "cursorAtom") (EVar "cur"))) (DoExpr (EApp (EVar "cursorOpen") (EVar "cur"))) (DoLet false false (PVar "rowTag") (EApp (EVar "cursorAtom") (EVar "cur"))) (DoLet false false (PVar "rowId") (EApp (EVar "cursorAtom") (EVar "cur"))) (DoExpr (EApp (EVar "cursorSkip") (EVar "cur"))) (DoLet false false (PVar "errs") (EApp (EVar "cursorSkipText") (EVar "cur"))) (DoLet false false (PVar "warns") (EApp (EVar "cursorSkipText") (EVar "cur"))) (DoExpr (EApp (EVar "cursorClose") (EVar "cur"))) (DoLet false false (PVar "fields") (EApp (EApp (EVar "skimFields") (EVar "cur")) (EVar "firstSkimmedField"))) (DoExpr (EApp (EVar "cursorClose") (EVar "cur"))) (DoExpr (EApp (EVar "cursorClose") (EVar "cur"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "cursorAtEnd") (EVar "cur"))) (EApp (EVar "Err") (ERecordCreate "SexpError" ((fa "seOffset" (EApp (EVar "cursorOffset") (EVar "cur"))) (fa "sePath" (EVar "path")) (fa "seWhat" (ELit (LString "not a section the facts reader can step through")))))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseSExp") (EVar "joins"))) (ELam ((PVar "joinsNode")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseSExp") (EVar "errs"))) (ELam ((PVar "errsNode")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseSExp") (EVar "warns"))) (ELam ((PVar "warnsNode")) (EApp (EApp (EVar "$core.andThen") (EVar "fields")) (ELam ((PVar "rest")) (ELet false (PVar "row") (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (EVar "rowTag")) (EApp (EVar "SAtom") (EVar "rowId")) (EApp (EVar "SList") (EListLit)) (EVar "errsNode") (EVar "warnsNode"))) (EApp (EApp (EApp (EVar "decSection") (EVar "key")) (EVar "path")) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (EVar "sectionTag")) (EVar "joinsNode") (EApp (EVar "SList") (EBinOp "::" (EApp (EVar "SAtom") (EVar "interfaceTag")) (EBinOp "::" (EVar "row") (EVar "rest"))))))))))))))))))))
(DTypeSig false "skimFields" (TyFun (TyCon "SexpCursor") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "SexpError")) (TyApp (TyCon "List") (TyCon "SExp"))))))
(DFunDef false "skimFields" ((PVar "cur") (PVar "i")) (EBlock (DoLet false false (PVar "c") (EApp (EVar "cursorPeek") (EVar "cur"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "c") (ELit (LInt 0))) (EApp (EVar "isCloseByte") (EVar "c"))) (EApp (EVar "Ok") (EListLit)) (EIf (EBinOp "==" (EVar "i") (EVar "binderField")) (EBlock (DoExpr (EApp (EVar "cursorSkip") (EVar "cur"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EApp (EVar "SList") (EListLit)) (EVar "$sec$s")))) (EApp (EApp (EVar "skimFields") (EVar "cur")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseSExp") (EApp (EVar "cursorSkipText") (EVar "cur")))) (ELam ((PVar "node")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "skimFields") (EVar "cur")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (ELam ((PVar "rest")) (EApp (EVar "Ok") (EBinOp "::" (EVar "node") (EVar "rest"))))))))))))
(DTypeSig false "readHeaderFields" (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyApp (TyApp (TyCon "Result") (TyCon "SexpError")) (TyTuple (TyCon "FileKey") (TyCon "Int") (TyCon "Int")))))
(DFunDef false "readHeaderFields" ((PList (PCon "SList" (PList (PCon "SAtom" (PLit (LString "module"))) (PVar "m"))) (PCon "SList" (PList (PCon "SAtom" (PLit (LString "source"))) (PVar "s"))) (PCon "SList" (PList (PCon "SAtom" (PLit (LString "imports"))) (PVar "imps"))) (PCon "SList" (PList (PCon "SAtom" (PLit (LString "prelude"))) (PVar "pre"))) (PCon "SList" (PList (PCon "SAtom" (PLit (LString "compiler"))) (PVar "c"))) (PCon "SList" (PList (PCon "SAtom" (PLit (LString "format"))) (PVar "f"))) (PCon "SList" (PList (PCon "SAtom" (PLit (LString "high"))) (PVar "h"))) (PCon "SList" (PList (PCon "SAtom" (PLit (LString "sections"))) (PVar "n"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expectAtom") (ELit (LString "header/module"))) (EVar "m"))) (ELam ((PVar "modId")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expectAtom") (ELit (LString "header/source"))) (EVar "s"))) (ELam ((PVar "source")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EVar "decPairAtoms")) (ELit (LString "header/imports"))) (EVar "imps"))) (ELam ((PVar "imports")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EVar "expectAtom")) (ELit (LString "header/prelude"))) (EVar "pre"))) (ELam ((PVar "prelude")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expectAtom") (ELit (LString "header/compiler"))) (EVar "c"))) (ELam ((PVar "compiler")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (ELit (LString "header/format"))) (EVar "f"))) (ELam ((PVar "format")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (ELit (LString "header/high"))) (EVar "h"))) (ELam ((PVar "high")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (ELit (LString "header/sections"))) (EVar "n"))) (ELam ((PVar "count")) (EApp (EVar "Ok") (ETuple (ERecordCreate "FileKey" ((fa "fkModule" (EVar "modId")) (fa "fkSource" (EVar "source")) (fa "fkImports" (EVar "imports")) (fa "fkPrelude" (EVar "prelude")) (fa "fkCompiler" (EVar "compiler")) (fa "fkFormat" (EVar "format")))) (EVar "high") (EDictApp "count"))))))))))))))))))))
(DFunDef false "readHeaderFields" (PWild) (EApp (EVar "Err") (ERecordCreate "SexpError" ((fa "seOffset" (ELit (LInt 0))) (fa "sePath" (ELit (LString "header"))) (fa "seWhat" (ELit (LString "expected the module, source, imports, prelude, compiler, format, high and sections fields")))))))
(DTypeSig true "keyDifference" (TyFun (TyCon "FileKey") (TyFun (TyCon "FileKey") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "keyDifference" ((PVar "expected") (PVar "k")) (EIf (EBinOp "/=" (EFieldAccess (EVar "k") "fkModule") (EFieldAccess (EVar "expected") "fkModule")) (EApp (EVar "Some") (ELit (LString "module"))) (EIf (EBinOp "/=" (EFieldAccess (EVar "k") "fkSource") (EFieldAccess (EVar "expected") "fkSource")) (EApp (EVar "Some") (ELit (LString "source"))) (EIf (EBinOp "/=" (EFieldAccess (EVar "k") "fkImports") (EFieldAccess (EVar "expected") "fkImports")) (EApp (EVar "Some") (ELit (LString "imports"))) (EIf (EBinOp "/=" (EFieldAccess (EVar "k") "fkPrelude") (EFieldAccess (EVar "expected") "fkPrelude")) (EApp (EVar "Some") (ELit (LString "prelude"))) (EIf (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "k") "fkCompiler") (ELit (LString ""))) (EBinOp "==" (EFieldAccess (EVar "expected") "fkCompiler") (ELit (LString "")))) (EApp (EVar "Some") (ELit (LString "compiler"))) (EIf (EBinOp "/=" (EFieldAccess (EVar "k") "fkCompiler") (EFieldAccess (EVar "expected") "fkCompiler")) (EApp (EVar "Some") (ELit (LString "compiler"))) (EIf (EBinOp "/=" (EFieldAccess (EVar "k") "fkFormat") (EFieldAccess (EVar "expected") "fkFormat")) (EApp (EVar "Some") (ELit (LString "format"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))
(DTypeSig false "headerFieldCount" (TyCon "Int"))
(DFunDef false "headerFieldCount" () (ELit (LInt 8)))
(DTypeSig true "readModuleFileKey" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyCon "FileKey"))))
(DFunDef false "readModuleFileKey" () (EApp (EVar "readModuleFileKeyWith") (EVar "factsFileCodec")))
(DTypeSig true "readModuleFileKeyWith" (TyFun (TyCon "ModuleFileCodec") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyCon "FileKey")))))
(DFunDef false "readModuleFileKeyWith" ((PVar "codec") (PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "openFramed") (EFieldAccess (EVar "codec") "mfTag")) (EVar "moduleFormatVersion")) (EVar "headerFieldCount")) (EVar "text"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "fields") PWild PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "Malformed")) (EApp (EVar "readHeaderFields") (EVar "fields")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "key") PWild PWild) () (EApp (EVar "Ok") (EVar "key")))))))))))
(DData Private "IndexEntry" () ((variant "IndexEntry" (ConNamed (field "ieJoins" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom")))) (field "ieLength" (TyCon "Int")) (field "ieDigest" (TyCon "String")) (field "ieOrdinal" (TyCon "Int")) (field "ieOffset" (TyCon "Int"))))) ())
(DTypeSig false "decLengthDigest" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "SExp") (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "SexpError")) (TyTuple (TyCon "Int") (TyCon "String")))))))))
(DFunDef false "decLengthDigest" ((PVar "path") (PVar "head") (PVar "i") (PVar "n") (PVar "d")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (EApp (EApp (EApp (EVar "at") (EVar "path")) (EVar "head")) (EVar "i"))) (EVar "n"))) (ELam ((PVar "len")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expectAtom") (EApp (EApp (EApp (EVar "at") (EVar "path")) (EVar "head")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EVar "d"))) (ELam ((PVar "digest")) (EIf (EBinOp "<" (EVar "len") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "refuse") (EApp (EApp (EApp (EVar "at") (EVar "path")) (EVar "head")) (EVar "i"))) (EVar "n")) (ELit (LString "a negative length"))) (EApp (EVar "Ok") (ETuple (EVar "len") (EVar "digest")))))))))
(DTypeSig false "decEntry" (TyApp (TyCon "Reader") (TyCon "IndexEntry")))
(DFunDef false "decEntry" ((PVar "path") (PCon "SList" (PList (PCon "SAtom" (PLit (LString "entry"))) (PVar "js") (PVar "n") (PVar "d")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decJoins") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "entry"))) (ELit (LInt 1)))) (EVar "js"))) (ELam ((PVar "joins")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "decLengthDigest") (EVar "path")) (ELit (LString "entry"))) (ELit (LInt 2))) (EVar "n")) (EVar "d"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "len") (PVar "digest")) () (EApp (EVar "Ok") (ERecordCreate "IndexEntry" ((fa "ieJoins" (EVar "joins")) (fa "ieLength" (EVar "len")) (fa "ieDigest" (EVar "digest")) (fa "ieOrdinal" (ELit (LInt 0))) (fa "ieOffset" (ELit (LInt 0)))))))))))))
(DFunDef false "decEntry" ((PVar "path") (PVar "node")) (EApp (EApp (EApp (EVar "misfit") (EVar "path")) (EListLit (ETuple (ELit (LString "entry")) (ELit (LInt 3))))) (EVar "node")))
(DData Private "CarriedEntry" () ((variant "CarriedEntry" (ConNamed (field "ceLength" (TyCon "Int")) (field "ceDigest" (TyCon "String"))))) ())
(DTypeSig false "decCarried" (TyApp (TyCon "Reader") (TyCon "CarriedEntry")))
(DFunDef false "decCarried" ((PVar "path") (PCon "SList" (PList (PCon "SAtom" (PLit (LString "carried"))) (PVar "n") (PVar "d")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "decLengthDigest") (EVar "path")) (ELit (LString "carried"))) (ELit (LInt 1))) (EVar "n")) (EVar "d"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "len") (PVar "digest")) () (EApp (EVar "Ok") (ERecordCreate "CarriedEntry" ((fa "ceLength" (EVar "len")) (fa "ceDigest" (EVar "digest"))))))))))
(DFunDef false "decCarried" ((PVar "path") (PVar "node")) (EApp (EApp (EApp (EVar "misfit") (EVar "path")) (EListLit (ETuple (ELit (LString "carried")) (ELit (LInt 2))))) (EVar "node")))
(DTypeSig false "readIndex" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "SexpError")) (TyTuple (TyCon "CarriedEntry") (TyApp (TyCon "List") (TyCon "IndexEntry"))))))))
(DFunDef false "readIndex" ((PVar "high") (PVar "count") (PVar "prefix")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseSExp") (EVar "prefix"))) (ELam ((PVar "node")) (EMatch (EVar "node") (arm (PCon "SList" (PCons (PCon "SAtom" (PLit (LString "index"))) (PCons (PVar "n") (PCons (PVar "h") (PCons (PVar "c") (PVar "entries")))))) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (ELit (LString "index/index.1"))) (EVar "n"))) (ELam ((PVar "declared")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (ELit (LString "index/index.2"))) (EVar "h"))) (ELam ((PVar "indexHigh")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "withoutPaths") (ELam ((PVar "p")) (EApp (EApp (EVar "decCarried") (EVar "p")) (EVar "c")))) (ELit (LString "index/index.3")))) (ELam ((PVar "carried")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "withoutPaths") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "listOfSExp") (EVar "decEntry")) (EVar "p")) (EApp (EVar "SList") (EVar "entries"))))) (ELit (LString "index")))) (ELam ((PVar "rows")) (EIf (EBinOp "||" (EBinOp "/=" (EVar "declared") (EDictApp "count")) (EBinOp "/=" (EApp (EMethodRef "length") (EVar "rows")) (EDictApp "count"))) (EApp (EVar "Err") (ERecordCreate "SexpError" ((fa "seOffset" (ELit (LInt 0))) (fa "sePath" (ELit (LString "header/sections.1"))) (fa "seWhat" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "header counts ")) (EApp (EVar "$core.display") (EDictApp "count"))) (ELit (LString " section(s), the index lists "))) (EApp (EVar "$core.display") (EApp (EMethodRef "length") (EVar "rows")))) (ELit (LString ""))))))) (EIf (EBinOp "/=" (EVar "indexHigh") (EVar "high")) (EApp (EVar "Err") (ERecordCreate "SexpError" ((fa "seOffset" (ELit (LInt 0))) (fa "sePath" (ELit (LString "header/high.1"))) (fa "seWhat" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "header high-water ")) (EApp (EVar "$core.display") (EVar "high"))) (ELit (LString ", the index (which the digest covers) says "))) (EApp (EVar "$core.display") (EVar "indexHigh"))) (ELit (LString ""))))))) (EApp (EVar "Ok") (ETuple (EVar "carried") (EApp (EVar "snd") (EApp (EApp (EApp (EVar "mapAccum") (EVar "placeEntry")) (ETuple (ELit (LInt 0)) (EFieldAccess (EVar "carried") "ceLength"))) (EVar "rows")))))))))))))))) (arm PWild () (EApp (EApp (EApp (EVar "misfit") (ELit (LString "index"))) (EListLit (ETuple (ELit (LString "index")) (ELit (LInt 3))))) (EVar "node")))))))
(DTypeSig false "placeEntry" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "IndexEntry") (TyTuple (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "IndexEntry")))))
(DFunDef false "placeEntry" ((PTuple (PVar "n") (PVar "offset")) (PVar "e")) (ETuple (ETuple (EBinOp "+" (EVar "n") (ELit (LInt 1))) (EBinOp "+" (EVar "offset") (EFieldAccess (EVar "e") "ieLength"))) (ERecordUpdate (EVar "e") ((fa "ieOrdinal" (EVar "n")) (fa "ieOffset" (EVar "offset"))))))
(DTypeSig false "checkLength" (TyFun (TyCon "CarriedEntry") (TyFun (TyApp (TyCon "List") (TyCon "IndexEntry")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyCon "Unit"))))))
(DFunDef false "checkLength" ((PVar "carried") (PVar "entries") (PVar "rest")) (EBlock (DoLet false false (PVar "want") (EBinOp "+" (EFieldAccess (EVar "carried") "ceLength") (EApp (EDictApp "sum") (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "ieLength"))) (EVar "entries"))))) (DoLet false false (PVar "have") (EApp (EVar "S.byteLength") (EVar "rest"))) (DoExpr (EIf (EBinOp "/=" (EVar "want") (EVar "have")) (EApp (EApp (EVar "F.refuse") (ELit (LString "file"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the index lists ")) (EApp (EVar "$core.display") (EVar "want"))) (ELit (LString " byte(s) of sections, the file holds "))) (EApp (EVar "$core.display") (EVar "have"))) (ELit (LString "")))) (EApp (EVar "Ok") (ELit LUnit))))))
(DTypeSig false "readSection" (TyFun (TyCon "ModuleFileCodec") (TyFun (TyCon "ModuleKey") (TyFun (TyCon "String") (TyFun (TyCon "IndexEntry") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyCon "ModuleSection")))))))
(DFunDef false "readSection" ((PVar "codec") (PVar "receiver") (PVar "rest") (PVar "e")) (EBlock (DoLet false false (PVar "path") (EBinOp "++" (EBinOp "++" (ELit (LString "file/")) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "ieOrdinal"))) (ELit (LString "")))) (DoLet false false (PVar "text") (EApp (EApp (EApp (EVar "stringSliceBytes") (EFieldAccess (EVar "e") "ieOffset")) (EBinOp "+" (EFieldAccess (EVar "e") "ieOffset") (EFieldAccess (EVar "e") "ieLength"))) (EVar "rest"))) (DoExpr (EIf (EBinOp "/=" (EApp (EVar "sha256Hex") (EVar "text")) (EFieldAccess (EVar "e") "ieDigest")) (EApp (EApp (EVar "F.refuse") (EVar "path")) (ELit (LString "the section does not match its digest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "withoutPaths") (ELam ((PVar "p")) (EApp (EApp (EApp (EFieldAccess (EVar "codec") "mfDecode") (EVar "receiver")) (EVar "p")) (EVar "text")))) (EVar "path"))) (ELam ((PVar "section")) (EIf (EBinOp "/=" (EApp (EApp (EMethodRef "map") (EVar "joinKey")) (EFieldAccess (EVar "section") "msJoins")) (EApp (EApp (EMethodRef "map") (EVar "joinKey")) (EFieldAccess (EVar "e") "ieJoins"))) (EApp (EApp (EVar "F.refuse") (EVar "path")) (ELit (LString "the section's joins are not the index's"))) (EApp (EVar "Ok") (EVar "section")))))))))
(DTypeSig false "readCarried" (TyFun (TyCon "CarriedEntry") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyApp (TyCon "List") (TyCon "TcDiag"))))))
(DFunDef false "readCarried" ((PVar "carried") (PVar "rest")) (EIf (EBinOp "==" (EFieldAccess (EVar "carried") "ceLength") (ELit (LInt 0))) (EApp (EVar "Ok") (EListLit)) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "text") (EApp (EApp (EApp (EVar "stringSliceBytes") (ELit (LInt 0))) (EFieldAccess (EVar "carried") "ceLength")) (EVar "rest"))) (DoExpr (EIf (EBinOp "/=" (EApp (EVar "sha256Hex") (EVar "text")) (EFieldAccess (EVar "carried") "ceDigest")) (EApp (EApp (EVar "F.refuse") (ELit (LString "file/carried"))) (ELit (LString "the carried block does not match its digest"))) (EApp (EApp (EVar "mapErr") (EVar "Malformed")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseSExp") (EVar "text"))) (ELam ((PVar "node")) (EMatch (EVar "node") (arm (PCon "SList" (PList (PCon "SAtom" (PLit (LString "carried"))) (PVar "ds"))) () (EApp (EApp (EVar "withoutPaths") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "listOfSExp") (EVar "decDiag")) (EVar "p")) (EVar "ds")))) (ELit (LString "carried")))) (arm PWild () (EApp (EApp (EApp (EVar "misfit") (ELit (LString "carried"))) (EListLit (ETuple (ELit (LString "carried")) (ELit (LInt 1))))) (EVar "node")))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "openGated" (TyFun (TyCon "ModuleFileCodec") (TyFun (TyFun (TyCon "FileKey") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyTuple (TyCon "Int") (TyCon "CarriedEntry") (TyApp (TyCon "List") (TyCon "IndexEntry")) (TyCon "String")))))))
(DFunDef false "openGated" ((PVar "codec") (PVar "gate") (PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "openFramedPrefix") (EFieldAccess (EVar "codec") "mfTag")) (EVar "moduleFormatVersion")) (EVar "headerFieldCount")) (EVar "text"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "fields") (PVar "digest") (PVar "prefix") (PVar "rest")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "Malformed")) (EApp (EVar "readHeaderFields") (EVar "fields")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "key") (PVar "high") (PVar "count")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "stale") (EApp (EVar "gate") (EVar "key")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "verifyDigest") (EVar "digest")) (EVar "prefix"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "Malformed")) (EApp (EApp (EApp (EVar "readIndex") (EVar "high")) (EDictApp "count")) (EVar "prefix")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "carried") (PVar "entries")) () (EApp (EVar "Ok") (ETuple (EVar "high") (EVar "carried") (EVar "entries") (EVar "rest"))))))))))))))))))))
(DTypeSig true "decodeModuleFileGated" (TyFun (TyFun (TyCon "FileKey") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "ModuleKey") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "ModuleSection"))))))))
(DFunDef false "decodeModuleFileGated" () (EApp (EVar "decodeModuleFileGatedWith") (EApp (EVar "factsFileCodecReading") (EVar "fullSectionReader"))))
(DTypeSig true "decodeModuleFileGatedWith" (TyFun (TyCon "ModuleFileCodec") (TyFun (TyFun (TyCon "FileKey") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "ModuleKey") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "ModuleSection")))))))))
(DFunDef false "decodeModuleFileGatedWith" ((PVar "codec") (PVar "gate") (PVar "receiver") (PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "openGated") (EVar "codec")) (EVar "gate")) (EVar "text"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "high") (PVar "carried") (PVar "entries") (PVar "rest")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "checkLength") (EVar "carried")) (EVar "entries")) (EVar "rest"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readCarried") (EVar "carried")) (EVar "rest"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (EApp (EApp (EApp (EVar "readSection") (EVar "codec")) (EVar "receiver")) (EVar "rest"))) (EVar "entries"))) (ELam ((PVar "sections")) (EApp (EVar "Ok") (ETuple (EVar "high") (EVar "sections"))))))))))))))
(DTypeSig true "decodeModuleSectionGated" (TyFun (TyFun (TyCon "FileKey") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyCon "Bool")) (TyFun (TyCon "ModuleKey") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyCon "ModuleInterface")))))))))
(DFunDef false "decodeModuleSectionGated" () (EApp (EVar "decodeModuleSectionGatedWith") (EApp (EVar "factsFileCodecReading") (EVar "fullSectionReader"))))
(DTypeSig true "decodeModuleSectionGatedWith" (TyFun (TyCon "ModuleFileCodec") (TyFun (TyFun (TyCon "FileKey") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyCon "Bool")) (TyFun (TyCon "ModuleKey") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyCon "ModuleInterface"))))))))))
(DFunDef false "decodeModuleSectionGatedWith" ((PVar "codec") (PVar "gate") (PVar "holds") (PVar "receiver") (PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "decodeModuleSectionCarriedWith") (EVar "codec")) (EVar "gate")) (EVar "holds")) (EVar "receiver")) (EVar "text"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "high") (PVar "found")) () (EApp (EVar "Ok") (ETuple (EVar "high") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "found")))))))))
(DTypeSig true "decodeModuleSectionCarriedWith" (TyFun (TyCon "ModuleFileCodec") (TyFun (TyFun (TyCon "FileKey") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyCon "Bool")) (TyFun (TyCon "ModuleKey") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "ModuleInterface") (TyApp (TyCon "List") (TyCon "TcDiag"))))))))))))
(DFunDef false "decodeModuleSectionCarriedWith" ((PVar "codec") (PVar "gate") (PVar "holds") (PVar "receiver") (PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "openGated") (EVar "codec")) (EVar "gate")) (EVar "text"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "high") (PVar "carried") (PVar "entries") (PVar "rest")) () (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "e")) (EApp (EVar "holds") (EFieldAccess (EVar "e") "ieJoins")))) (EVar "entries")) (arm (PCon "None") () (EApp (EVar "Ok") (ETuple (EVar "high") (EVar "None")))) (arm (PCon "Some" (PVar "e")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "checkLength") (EVar "carried")) (EVar "entries")) (EVar "rest"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "readSection") (EVar "codec")) (EVar "receiver")) (EVar "rest")) (EVar "e"))) (ELam ((PVar "section")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readCarried") (EVar "carried")) (EVar "rest"))) (ELam ((PVar "diags")) (EApp (EVar "Ok") (ETuple (EVar "high") (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "section") "msInterface") (EVar "diags"))))))))))))))))))
(DTypeSig false "stale" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyCon "Unit"))))
(DFunDef false "stale" ((PCon "None")) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "stale" ((PCon "Some" (PVar "component"))) (EApp (EVar "Err") (EApp (EVar "StaleKey") (EVar "component"))))
