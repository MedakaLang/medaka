# META
source_lines=1460
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/agent_rename.mdk — renaming a symbol of one snapshot, or saying why
-- not.
--
-- The edits are those of the occurrences `tools/agent_symbols.mdk` is certain of.  They
-- are given out only when all of these hold:
--   * the new name is legal for what it names, and nothing declares it already in the
--     same namespace of the same module;
--   * the references of the symbol are complete: every use is placed, in files that all
--     parse, and nothing outside the project could name the symbol;
--   * the edited sources, indexed again in memory, have the same occurrences as before,
--     each naming what it named before, with only the renamed symbol under a new name.
-- The last is what finds a capture, in either direction: a use of the renamed symbol
-- that now means something else, or a use of another symbol that now means this one.
--
-- An alias keeps its name: after `import m.{old as f}`, uses of `f` are not touched.

import driver.diagnostic_value.{Diag(..)}
import frontend.ast.{Loc(..)}
import frontend.lexer.{Token(..), tokenizeWithOffsetPairs}
import array.{get as arrayGet}
import hash_map.{HashMap, get as hmGet, insertInPlace as hmSet, new as hmNew}
import hash_map as H
import list.{indexed, reverse, sort, take, takeWhile, unique, zip}
import string.{contains, endsWith, join, lines, split, startsWith, trim, words}
import support.char.{isDigit, isIdentChar, isUpper}
import support.source_index.{
  indexSource, offsetToSourcePosition, sourcePositionToOffset
}
import tools.agent_symbols.{
  Coverage(..),
  Implementation(..),
  References(..),
  Site(..),
  Snapshot,
  Source(..),
  Symbol(..),
  SymbolKind(..),
  Target(..),
  Tok(..),
  allSymbols,
  coverageOf,
  declarationText,
  definitionSite,
  codeTokens,
  implSites,
  implementations,
  isBuiltinName,
  kindName,
  followsDot,
  leftOver,
  ordered,
  manifests,
  packedIndexOf,
  projectSources,
  reachedWith,
  refField,
  readersOnce,
  withTwin,
  references,
  snapshotRoot,
  sourceText,
  unaccounted,
  unknownInExamples,
  withTexts,
}
import tools.field_uses.{FieldCheck(..), renamedAmong, settle, undecidedAll}
import tools.diagnostic_delta.{Finding(..)}
import tools.packed_index.{
  TokenRow(..), allLooseUses, looseUsesNamed, packedTexts, tokenRowsIn
}
import tools.refindex.{
  ImplSite(..), LooseUse(..), nsCtor, nsEffect, nsField, nsTy
}
import tools.text_edits.{FileEdit(..), TextEdit(..), editFile}

-- Why there are no edits: a code for programs, a sentence, and the places it is about.
public export data Refusal = Refusal {
  rfCode : String,
  rfWhy : String,
  rfPlaces : List Site,
}

-- [rnNames] says what is renamed.  [rnMentions] are the places where a comment or a
-- string holds the old name and is not edited.  [rnStale] are those of them that name
-- what is renamed and nothing else, [rnMarked] those of these that are written as code
-- (`mentionsOf`), and [rnProse] the ones `withProse` edited.  [rnExported] says other projects can
-- import what is renamed.  [rnKept] are the uses of a field of the old name that read
-- another record, as a check found, and keep it.
public export data Rename = Rename {
  rnNames : String,
  rnOld : String,
  rnNew : String,
  rnEdits : List FileEdit,
  rnMentions : List Site,
  rnStale : List Site,
  rnMarked : List Site,
  rnProse : List Site,
  rnExported : Bool,
  rnKept : List Site,
}

refuse : String -> String -> List Site -> Result Refusal a
refuse code why places =
  Err Refusal { rfCode = code, rfWhy = why, rfPlaces = places }

{- | The uses of a field's name that read the field of [target], among those the index
   cannot tell from another record's: what [check] says of the project with the field
   renamed, as a rename of it decides them.  Nothing is written.  `None` where the
   checks decide nothing. -}
export
readersOf : (List FileEdit -> <IO> FieldCheck) ->
  Snapshot ->
  Target ->
  <IO> Option (List Site)
readersOf check snap target =
  let targets = withTwin snap target
  let old = nameOf target
  -- A name no record is likely to have: one a reached record has is refused.
  let new = "\{old}Zq7"
  match checkFields snap targets new
    Err _ => None
    Ok [] => Some []
    Ok undecided => toOption (readOnce check snap target (old, new) undecided)

-- The uses among [undecided] that read the field [target], decided once for the
-- sources of [snap]: which they are does not depend on the new name.  A refusal is
-- not kept, since its text is about one rename.
readOnce : (List FileEdit -> <IO> FieldCheck) ->
  Snapshot ->
  Target ->
  (String, String) ->
  List Site ->
  <IO> Result Refusal (List Site)
readOnce check snap target (old, new) undecided =
  let fresh _ =
    decided
      check
      (editsOf snap (withTwin snap target) old new)
      (old, new)
      undecided
  match target
    OfLocal _ _ => fresh ()
    OfSymbol s =>
      let refusal = Ref None
      let known = readersOnce snap s (_ => match fresh ()
        Ok read => Some read
        Err r =>
          refusal := Some r
          None)
      match (known, !refusal)
        (Some read, _) => Ok read
        (None, Some r) => Err r
        (None, None) => fresh ()

{- | What becomes of a name that a derived instance writes into the program's output, as
   `Debug` does a constructor's: it is fixed, or the output changes with it. -}
public export data DerivedNames = DerivedFixed | DerivedFollow deriving (Eq)

{- | Whether [target] may be renamed at all, whatever its new name: it is declared in the
   project, and nothing but the project's sources goes by its name. -}
export
mayRename : DerivedNames -> Snapshot -> Target -> Result Refusal Unit
mayRename derived snap target = do
  checkOwned snap (withTwin snap target)
  checkFixedNames derived snap (withTwin snap target) (nameOf target)

-- The rename of [target] to [new] over the project of [snap], whose standard library is
-- at [stdlibDir].  [check] is the compiler's word on the project with edits made, which
-- decides the uses of a field that the index cannot (`tools.field_uses`).
export
planRename : DerivedNames ->
  (List FileEdit -> <IO> FieldCheck) ->
  String ->
  Snapshot ->
  Target ->
  String ->
  <IO> Result Refusal Rename
planRename derived check stdlibDir snap target new =
  let targets = withTwin snap target
  let old = nameOf target
  do
    checkCoverage snap targets old new
    checkName targets old new
    checkOwned snap targets
    checkFixedNames derived snap targets new
    checkManifests snap targets [old, new]
    checkClash snap targets new
    checkAliases snap targets new
    undecided <- checkFields snap targets new
    read <- match undecided
      [] => Ok []
      _ => readOnce check snap target (old, new) undecided
    edits <- editsOf snap targets old new read
    let byUse = not (isEmpty undecided) || sharesKey snap targets
    verified stdlibDir snap targets (old, new) byUse edits
    let renamed = placesOf read
    let mentions = mentionsOf snap targets old edits
    Ok Rename {
      rnNames = join " and " (map targetText targets),
      rnOld = old,
      rnNew = new,
      rnEdits = edits,
      rnMentions = mentions.mnAll,
      rnStale = mentions.mnStale,
      rnMarked = mentions.mnMarked,
      rnProse = [],
      rnExported = any (s => s.syPublic) (symbolsAmong targets),
      rnKept = filter (s => isNone (hmGet (siteText s) renamed)) undecided,
    }

placesOf : List Site -> HashMap String Unit
placesOf sites =
  let table = hmNew ()
  each (s => hmSet (siteText s) () table) sites
  table

-- Whether a renamed field has the key of a field that is not renamed: two records of
-- one module with a field of the name.
sharesKey : Snapshot -> List Target -> Bool
sharesKey snap targets =
  let fields = filter (s => s.syKind == KindField) (symbolsAmong targets)
  let isRenamed t = any (s => s.syOrdinal == t.syOrdinal) fields
  not (isEmpty fields)
    && any
      (t =>
        t.syKind == KindField
          && not (isRenamed t)
          && any (s => s.syKey == t.syKey) fields)
      (allSymbols snap)

siteText : Site -> String
siteText (Site path loc) = "\{path}\t\{startKey loc}"

-- How many checks may decide the uses of one field.  Each turns the uses the last
-- one's errors were at: one for the names that do not resolve, which hide the types of
-- their file, one for the types, and one more for each use turned on a guess.
fieldRounds : Int
fieldRounds = 8

-- The uses among [undecided] that read the renamed field: those that are errors until
-- they have the new name.  [editsWith] are the rename's edits with a set of them made.
decided : (List FileEdit -> <IO> FieldCheck) ->
  (List Site -> Result Refusal (List FileEdit)) ->
  (String, String) ->
  List Site ->
  <IO> Result Refusal (List Site)
decided check editsWith (old, new) undecided = go 1
  where
    choices = undecidedAll undecided
    undecidable why places =
      refuse
        "undecidedField"
        "some uses of a field `\{old}` may read another record's field of that name or a `Ref`, where the type before the `.` decides, and \{why}"
        places
    go round =
      let read = renamedAmong choices undecided
      match editsWith read
        Err refusal => Err refusal
        Ok edits =>
          let found = check edits
          let places =
            filterMap
              (f => match f.fdDiag
                Diag _ _ _ (Some loc) _ _ _ => Some (Site f.fdFile loc)
                _ => None)
              found.fcErrors
          let first = match found.fcErrors
            (Finding { fdDiag = (Diag _ _ message _ _ _ _) }) :: _ => message
            [] => ""
          let unread = hmNew ()
          each (path => hmSet path () unread) found.fcUnread
          let unseen =
            filter ((Site path _) => isSome (hmGet path unread)) undecided
          match found.fcWhyNot
            Some why => undecidable why undecided
            None if not (isEmpty unseen) =>
              undecidable
                "\{intToString (length unseen)} of them are in files that a check of the rename did not read: a higher `limit` checks more"
                unseen
            None if isEmpty found.fcErrors => Ok read
            None if round >= fieldRounds =>
              undecidable
                "\{intToString fieldRounds} checks of the project did not settle which. The last has these errors, at places in the text as renamed so far, of which the first is: \{first}"
                places
            None if settle
                old
                new
                (startAfter edits)
                undecided
                choices
                found.fcErrors
              == 0 =>
              undecidable
                "a check with the declaration renamed has errors that are at none of them. They are at these places in the text as renamed so far, and the first is: \{first}"
                places
            None => go (round + 1)

-- Where a use starts once [edits] are made.  A rename moves nothing to another line.
startAfter : List FileEdit -> Site -> (Int, Int)
startAfter edits =
  let rows = hmNew ()
  each (e => hmSet e.fePath (linesOf e) rows) edits
  (Site path (Loc _ line col _ _)) => match hmGet path rows
    Some moved => (line, colAfter moved line col)
    None => (line, col)

-- ── what is renamed ──────────────────────────────────────────────────────────

export
nameOf : Target -> String
nameOf (OfSymbol s) = s.syName
nameOf (OfLocal _ name) = name

keyOf : Target -> String
keyOf (OfSymbol s) = s.syKey
keyOf (OfLocal key _) = key

kindOf : Target -> Option SymbolKind
kindOf (OfSymbol s) = Some s.syKind
kindOf (OfLocal _ _) = None

targetText : Target -> String
targetText (OfSymbol s) =
  "the \{kindName s.syKind} `\{s.syName}` of `\{s.syModule}`"
targetText (OfLocal _ name) = "the local `\{name}`"

siteOf : Snapshot -> Symbol -> Option Site
siteOf snap s = definitionSite snap (OfSymbol s)

symbolsAmong : List Target -> List Symbol
symbolsAmong targets =
  filterMap
    (t => match t
      OfSymbol s => Some s
      OfLocal _ _ => None)
    targets

-- ── what may not be renamed ──────────────────────────────────────────────────

checkName : List Target -> String -> String -> Result Refusal Unit
checkName targets old new =
  let kinds = filterMap kindOf targets
  let upper = any isUpperKind kinds
  let what = match kinds
    [] => "local"
    k :: _ => kindName k
  if new == old then
    refuse "sameName" "it is called `\{old}` already" []
  else match nameClass new
    Some isUpper if isUpper == upper => Ok ()
    Some _ if upper =>
      refuse
        "invalidName"
        "the name of a \{what} starts with an upper-case letter, and `\{new}` does not"
        []
    Some _ =>
      refuse
        "invalidName"
        "the name of a \{what} starts with a lower-case letter or `_`, and `\{new}` does not"
        []
    None =>
      refuse
        "invalidName"
        "`\{new}` is not a name: it is a reserved word or not an identifier"
        []

isUpperKind : SymbolKind -> Bool
isUpperKind KindType = True
isUpperKind KindInterface = True
isUpperKind KindConstructor = True
isUpperKind KindEffect = True
isUpperKind _ = False

-- Whether a text is one identifier by the lexer, and then whether an upper-case one.
nameClass : String -> Option Bool
nameClass text = match fst (tokenizeWithOffsetPairs text)
  (TIdent x) :: _ if x == text => Some False
  (TUpper x) :: _ if x == text => Some True
  _ => None

checkOwned : Snapshot -> List Target -> Result Refusal Unit
checkOwned snap targets = match filter (s => s.syLibrary) (symbolsAmong targets)
  [] => Ok ()
  s :: _ =>
    refuse
      "notInProject"
      "`\{s.syName}` is declared in `\{s.syModule}`, outside the project at \{snapshotRoot snap}"
      (toList (siteOf snap s))

-- Names something other than the project's sources depends on: `main`, the C symbol of
-- an `extern`, and the names a derived instance turns into text.
checkFixedNames : DerivedNames ->
  Snapshot ->
  List Target ->
  String ->
  Result Refusal Unit
checkFixedNames derived snap targets new =
  let symbols = symbolsAmong targets
  let isMain s = s.syKind == KindValue && s.syName == "main"
  match (
    find isMain symbols,
    find (isExtern snap) symbols,
    if derived == DerivedFixed then
      filterMap (textInstance snap) symbols
    else
      [],
  )
    (Some s, _, _) =>
      refuse
        "fixedName"
        "`main` is where a program starts, so it keeps its name"
        (toList (siteOf snap s))
    _ if new == "main" && any (s => s.syKind == KindValue) symbols =>
      refuse
        "fixedName"
        "`main` is where a program starts, so a value called `main` would become one"
        []
    (_, Some s, _) =>
      refuse
        "foreignName"
        "`\{s.syName}` is an `extern`, whose name the foreign side defines"
        (toList (siteOf snap s))
    (_, _, (s, i) :: _) => refuse
      "derivedText"
      "the `\{i.imInterface}` instance derived for `\{optionOr s.syName s.syOwner}` writes the \{kindName s.syKind} name `\{s.syName}` into its output, so renaming it changes what the program does"
      [i.imSite]
    _ => Ok ()

-- A manifest grants and requires effects by the labels' names, so it reads differently
-- once a label it names, or one it already has a line for, is another.
checkManifests : Snapshot -> List Target -> List String -> Result Refusal Unit
checkManifests snap targets labels =
  if all (t => kindOf t /= Some KindEffect) targets then
    Ok ()
  else match flatMap (labelLines labels) (manifests snap)
    [] => Ok ()
    sites =>
      refuse
        "namedInManifest"
        "a manifest names \{join " or " (map (l => "`\{l}`") labels)}, and a rename does not edit it; change it by hand together with the sources"
        sites

labelLines : List String -> (String, String) -> List Site
labelLines labels (path, text) =
  let holds row =
    not (startsWith "#" (trim row))
      && any (label => not (isEmpty (wordOffsets label row))) labels
  filterMap
    ((i, row) =>
      if holds row then
        Some (Site path (Loc "" (i + 1) 0 (i + 1) (stringLength row)))
      else
        None)
    (indexed (lines text))

isExtern : Snapshot -> Symbol -> Bool
isExtern snap s =
  let before = takeWhile (/= s.syName) (words (declarationText snap s))
  s.syKind == KindValue && any (== "extern") before

-- The derived instance that shows a constructor's or a field's name.
textInstance : Snapshot -> Symbol -> Option (Symbol, Implementation)
textInstance snap s =
  if s.syKind == KindConstructor || s.syKind == KindField then do
    owner <- s.syOwner
    holder <- find
      (t =>
        t.syKind == KindType && t.syName == owner && t.syModule == s.syModule)
      (allSymbols snap)
    rows <- implementations snap holder
    shown <- find
      (i =>
        i.imDerived && any (== i.imInterface) ["Debug", "Display", "Generic"])
      rows
    Some (s, shown)
  else
    None

-- What the index does not hold could name the symbol, or already use the new name.
checkCoverage : Snapshot ->
  List Target ->
  String ->
  String ->
  <IO> Result Refusal Unit
checkCoverage snap targets old new =
  let coverage = coverageOf snap
  let holds path =
    let text = optionOr "" (sourceText snap path)
    not (isEmpty (wordOffsets old text) && isEmpty (wordOffsets new text))
  match (filter holds coverage.cvUnparsed, coverage.cvDependents)
    _ if not coverage.cvWhole =>
      refuse
        "projectTooLarge"
        "the project has more files than one call reads, so a use could be missed"
        []
    (paths@(_ :: _), _) =>
      refuse
        "unparsedFile"
        "`\{old}` or `\{new}` stands in a file that does not parse, so what it names there is not known"
        (map startOfFile paths)
    (_, dir :: _) if any (s => s.syPublic) (symbolsAmong targets) =>
      refuse
        "usedByOtherProject"
        "the project at \{dir} depends on this one, and its uses are not searched"
        []
    _ => match ordered (flatMap (unknownIdentifiers snap new) targets)
      [] => Ok ()
      sites =>
        refuse
          "unknownUse"
          "what these identifiers mean is not known, and they may be uses of `\{old}` or come to mean `\{new}`"
          sites

-- The identifiers the index has no meaning for that a rename of [target] could concern:
-- those spelled as it, under any name an import gives it, or as the new name.
unknownIdentifiers : Snapshot -> String -> Target -> List Site
unknownIdentifiers snap new (OfLocal key name) =
  unaccounted snap (OfLocal key name) ++ unaccounted snap (OfLocal key new)
unknownIdentifiers snap new (OfSymbol s) =
  let rowAt = rowReader snap
  let wordAt (Site path (Loc _ line col _ end)) =
    map (stringSlice col end) (rowAt path line)
  unaccounted snap (OfSymbol s)
    ++ filter (site => wordAt site == Some new) (leftOver snap)

-- The text of a line of a file, by its path and number.  A file is split into its lines
-- once, at its first line asked for.
rowReader : Snapshot -> String -> Int -> Option String
rowReader snap =
  let rows = hmNew ()
  let rowsOf path = match hmGet path rows
    Some known => known
    None =>
      let found = arrayFromList (option [] lines (sourceText snap path))
      hmSet path found rows
      found
  path line => arrayGet (line - 1) (rowsOf path)

startOfFile : String -> Site
startOfFile path = Site path (Loc "" 1 0 1 0)

-- ── clashes ──────────────────────────────────────────────────────────────────

-- The names that cannot be shared by two declarations of a module: values and methods
-- together, types and interfaces together, and each other kind by itself.
spaceOf : SymbolKind -> Int
spaceOf KindValue = 0
spaceOf KindMethod = 0
spaceOf KindType = 1
spaceOf KindInterface = 1
spaceOf KindConstructor = 2
spaceOf KindEffect = 3
spaceOf KindField = 4

namespaceOf : SymbolKind -> String
namespaceOf KindType = nsTy
namespaceOf KindInterface = nsTy
namespaceOf KindConstructor = nsCtor
namespaceOf KindEffect = nsEffect
namespaceOf KindField = nsField
namespaceOf _ = ""

checkClash : Snapshot -> List Target -> String -> Result Refusal Unit
checkClash snap targets new =
  let symbols = symbolsAmong targets
  let taken = filter (s => s.syName == new) (allSymbols snap)
  let clashes s =
    filter
      (t =>
        t.syModule == s.syModule
          && spaceOf t.syKind == spaceOf s.syKind
          && (s.syKind /= KindField || t.syOwner == s.syOwner))
      taken
  -- docs/spec/SHADOW-SEMANTICS.md NS3: a module cannot declare a constructor or an
  -- interface of the prelude's name.
  let reserved s =
    filter
      (t =>
        t.syModule == "core"
          && t.syKind == s.syKind
          && (s.syKind == KindConstructor || s.syKind == KindInterface))
      taken
  let isBuiltin s = isBuiltinName (namespaceOf s.syKind) new
  match (flatMap clashes symbols, flatMap reserved symbols)
    _ if any isBuiltin (filter (s => s.syKind /= KindField) symbols) =>
      refuse
        "clash"
        "`\{new}` is a name of the language itself, which a module cannot declare"
        []
    (t :: _, _) =>
      refuse
        "clash"
        "`\{t.syModule}` already declares the \{kindName t.syKind} `\{new}`"
        (toList (siteOf snap t))
    (_, t :: _) =>
      refuse
        "clash"
        "the prelude declares the \{kindName t.syKind} `\{new}`, and a module cannot declare it again"
        (toList (siteOf snap t))
    _ => Ok ()

-- After `import m.{old as f}`, `f` is the symbol already, and the import would say
-- `f as f`.
checkAliases : Snapshot -> List Target -> String -> Result Refusal Unit
checkAliases snap targets new =
  let rowAt = rowReader snap
  -- The rest of a site's line.
  let textAfter (Site path (Loc _ line _ _ end)) =
    map (row => stringSlice end (stringLength row) row) (rowAt path line)
  let isAlias site = match textAfter site
    Some rest => take 1 (wordOffsets "as \{new}" (trim rest)) == [0]
    None => False
  let imports = flatMap (t => (references snap False t).rfImports) targets
  match filter isAlias imports
    [] => Ok ()
    sites =>
      refuse
        "clash"
        "an import gives it the name `\{new}` already; take the `as \{new}` away first"
        sites

-- A field is chosen by its record's type.  Where a file can reach two fields of one
-- name, the index cannot say which one a use reads, and those uses are the result: a
-- check decides them.  The one field of the language, the `.value` of a `Ref`, is
-- reached everywhere.  A new name that a reached record has already is refused, since
-- then a use with the wrong name of the two need not be an error.
checkFields : Snapshot -> List Target -> String -> Result Refusal (List Site)
checkFields snap targets new =
  match filter (s => s.syKind == KindField) (symbolsAmong targets)
    [] => Ok []
    s :: _ =>
      let others name =
        filter
            (t =>
              t.syKind == KindField
                && t.syName == name
                && t.syOrdinal /= s.syOrdinal)
            (allSymbols snap)
          |> reachedWith snap s
      let sites = filterMap (siteOf snap)
      let found = references snap False (OfSymbol s)
      if new == refField then
        refuse
          "undecidedField"
          "`.\{refField}` also reads a `Ref`, so a use of the renamed field would mean that one wherever the record's type is not written"
          (filter (followsDot snap) found.rfSites)
      else match others new
        [] => Ok found.rfPossible
        ts =>
          refuse
            "undecidedField"
            "a file that reaches this record reaches another field `\{new}`, and which one a use reads would depend on the record's type"
            (sites ts)

-- ── edits ────────────────────────────────────────────────────────────────────

-- [read] are the uses a check decided: they are edited with those the index knows.
editsOf : Snapshot ->
  List Target ->
  String ->
  String ->
  List Site ->
  Result Refusal (List FileEdit)
editsOf snap targets old new read =
  let found = map (references snap True) targets
  let unplaced = flatMap (r => r.rfUnplaced) found
  let byFile = hmNew ()
  each
    ((site@(Site path _)) =>
      hmSet path (site :: optionOr [] (hmGet path byFile)) byFile)
    (flatMap (r => r.rfSites ++ r.rfImports) found ++ read)
  let isField = any (t => kindOf t == Some KindField) targets
  if not (isEmpty unplaced) then
    refuse
      "unplacedUse"
      "uses of `\{old}` in these declarations cannot be told from another name there"
      (map fst unplaced)
  else if H.size byFile == 0 then
    refuse "unplacedUse" "the place where `\{old}` is bound is not known" []
  else
    traverseResult
      (path =>
        fileEdits snap isField old new path (optionOr [] (hmGet path byFile)))
      (sort (H.keys byFile))

traverseResult : (a -> Result e b) -> List a -> Result e (List b)
traverseResult _ [] = Ok []
traverseResult f (x :: xs) = do
  y <- f x
  ys <- traverseResult f xs
  Ok (y :: ys)

fileEdits : Snapshot ->
  Bool ->
  String ->
  String ->
  String ->
  List Site ->
  Result Refusal FileEdit
fileEdits snap isField old new path sites =
  let text = optionOr "" (sourceText snap path)
  let index = indexSource text
  let written = hmNew ()
  each (t => hmSet (startKey t.tkLoc) t.tkText written) (codeTokens text)
  let puns = punPlaces snap path old
  let part (Site _ (loc@(Loc _ sl sc el ec))) = do
    from <- sourcePositionToOffset index sl sc
    to <- sourcePositionToOffset index el ec
    Some (from, to, replacementAt isField puns old new loc)
  let known (Site _ loc) = hmGet (startKey loc) written
  match filter (s => isNone (known s)) sites
    [] =>
      let own = filter (s => known s == Some old) sites
      match editFile path text (unique (filterMap part own))
        Ok edit => Ok edit
        Err _ =>
          refuse "unplacedUse" "the uses of `\{old}` in \{path} overlap" sites
    lost =>
      refuse "unplacedUse" "a use of `\{old}` is not at a word of its own" lost

startKey : Loc -> String
startKey (Loc _ line col _ _) = "\{line}:\{col}"

-- A field and a local written as one word, `R { x }`: the renamed one of the two gets a
-- word of its own.
replacementAt : Bool -> HashMap String Unit -> String -> String -> Loc -> String
replacementAt isField puns old new loc =
  if isNone (hmGet (startKey loc) puns) then
    new
  else if isField then
    "\{new} = \{old}"
  else
    "\{old} = \{new}"

punPlaces : Snapshot -> String -> String -> HashMap String Unit
punPlaces snap path old =
  let table = hmNew ()
  each
    (u => match u.luAt
      Some loc => hmSet (startKey loc) () table
      None => ())
    (looseUsesNamed (packedIndexOf snap) path old)
  table

-- ── verification ─────────────────────────────────────────────────────────────

-- One occurrence: a place, and the key of what is named there.
data Occurrence = Occurrence Loc String

-- What the edits do to the index: [reNames] is each renamed key's new one, [reOwners]
-- the modules whose renamed type or interface owns members, [reFiles] the edited files.
-- [reByUse] says a field of the old name is renamed use by use: an edited file may
-- keep some, those at no place of [reEdited], and of the fields declared with one key,
-- two records' of one module, only those of [reTargets] are renamed.
data Renaming = Renaming {
  reNames : HashMap String String,
  reOld : String,
  reNew : String,
  reIsField : Bool,
  reByUse : Bool,
  reEdited : HashMap String Unit,
  reTargets : HashMap Int Unit,
  reOwners : HashMap String Unit,
  reFiles : HashMap String FileEdit,
}

renamingOf : List Target ->
  (String, String) ->
  Bool ->
  List FileEdit ->
  Renaming
renamingOf targets (old, new) byUse edits =
  let names = hmNew ()
  let owners = hmNew ()
  let files = hmNew ()
  let edited = hmNew ()
  let ordinals = hmNew ()
  each (s => hmSet s.syOrdinal () ordinals) (symbolsAmong targets)
  each
    (e =>
      each (t => hmSet (siteText (Site e.fePath t.teAt)) () edited) e.feEdits)
    edits
  each (t => hmSet (keyOf t) (renamedKey new (keyOf t)) names) targets
  each
    (s =>
      if s.syKind == KindType || s.syKind == KindInterface then
        hmSet s.syModule () owners)
    (symbolsAmong targets)
  each (e => hmSet e.fePath e files) edits
  Renaming {
    reNames = names,
    reOld = old,
    reNew = new,
    reIsField = any (t => kindOf t == Some KindField) targets,
    reByUse = byUse,
    reEdited = edited,
    reTargets = ordinals,
    reOwners = owners,
    reFiles = files,
  }

renamedKey : String -> String -> String
renamedKey new key = match split "\t" key
  mid :: ns :: _ :: rest => join "\t" (mid :: ns :: new :: rest)
  _ => key

-- A field's uses are filed under its name in the module they are in, so there the name
-- decides, in the files that are edited: of every use, or by use of the one at [at].
keyAfter : Renaming -> String -> Option Loc -> String -> String
keyAfter r path at key =
  let isOldField = r.reIsField && endsWith "\t\{nsField}\t\{r.reOld}" key
  let isEdited = match at
    Some loc => isSome (hmGet (siteText (Site path loc)) r.reEdited)
    None => False
  if r.reByUse && isOldField then
    filed r (if isEdited then renamedKey r.reNew key else key)
  else match hmGet key r.reNames
    Some renamed => renamed
    None =>
      if isOldField && isSome (hmGet path r.reFiles) then
        renamedKey r.reNew key
      else
        key

-- A use of a field is filed in its module when the module declares a field of the name,
-- and with the names that have no declaration otherwise.  A rename by use can leave a
-- module with uses of a name it no longer declares, or bring it uses of one it never
-- did, so there the two names are compared as filed the second way.
filed : Renaming -> String -> String
filed r key = match split "\t" key
  [_, ns, name] if r.reByUse
    && ns == nsField
    && (name == r.reOld || name == r.reNew) => "?ext\t\{ns}\t\{name}"
  _ => key

verified : String ->
  Snapshot ->
  List Target ->
  (String, String) ->
  Bool ->
  List FileEdit ->
  <IO> Result Refusal Unit
verified stdlibDir snap targets names byUse edits =
  let texts = hmNew ()
  each (e => hmSet e.fePath e.feAfter texts) edits
  let after = withTexts stdlibDir texts snap
  let r = renamingOf targets names byUse edits
  let before = (coverageOf snap).cvUnparsed
  let broken =
    filter (path => not (any (== path) before)) (coverageOf after).cvUnparsed
  match broken
    [] if length (leftOver after) /= length (leftOver snap) =>
      refuse
        "changesMeaning"
        "in the renamed source, identifiers on these lines would have no meaning or more than one"
        (linesBeyond (leftOver snap) (leftOver after))
    [] => do
      sameOccurrences snap after r
      sameLooseUses snap after r
      sameDeclarations snap after r
    paths =>
      refuse
        "wouldNotParse"
        "the renamed source would not parse"
        (map startOfFile paths)

-- The lines of [now] that hold more sites than in [before].  A rename moves nothing to
-- another line.
linesBeyond : List Site -> List Site -> List Site
linesBeyond before now =
  let table = hmNew ()
  let keyAt (Site path loc) = "\{path}:\{intToString (lineOf loc)}"
  let tally n site =
    hmSet (keyAt site) (optionOr 0 (hmGet (keyAt site) table) + n) table
  each (tally (-1)) before
  each (tally 1) now
  filterMap
    ((site@(Site path loc)) =>
      if optionOr 0 (hmGet (keyAt site) table) > 0 then
        Some (Site path (Loc "" (lineOf loc) 0 (lineOf loc) 0))
      else
        None)
    now

-- The edits of a file by line.  A renamed word is one line's, so an edit moves only what
-- follows it there.
type Lines = HashMap Int (List TextEdit)

linesOf : FileEdit -> Lines
linesOf edit =
  let table = hmNew ()
  each
    (e =>
      let line = lineOf e.teAt
      hmSet line (e :: optionOr [] (hmGet line table)) table)
    edit.feEdits
  table

lineOf : Loc -> Int
lineOf (Loc _ line _ _ _) = line

colAfter : Lines -> Int -> Int -> Int
colAfter rows line col =
  let before =
    filter
      (e =>
        let (Loc _ _ _ _ end) = e.teAt
        end <= col)
      (optionOr [] (hmGet line rows))
  col + sum (map (e => stringLength e.teNew - (e.teTo - e.teFrom)) before)

-- Where an occurrence is after the edits.  The word of a pun becomes two, of which the
-- local is the second.
placeAfter : Renaming -> Lines -> Loc -> Loc
placeAfter r rows (loc@(Loc _ sl sc el ec)) = match editAt rows loc
  Some e =>
    let word = if r.reIsField && e.teNew /= r.reNew then r.reOld else r.reNew
    let end = colAfter rows sl sc + stringLength e.teNew
    Loc "" sl (end - stringLength word) sl end
  None => Loc "" sl (colAfter rows sl sc) el (colAfter rows el ec)

editAt : Lines -> Loc -> Option TextEdit
editAt rows loc =
  find
    (e => startKey e.teAt == startKey loc)
    (optionOr [] (hmGet (lineOf loc) rows))

spanKey : Loc -> String
spanKey (Loc _ sl sc el ec) = "\{sl}:\{sc}:\{el}:\{ec}"

sameOccurrences : Snapshot -> Snapshot -> Renaming -> Result Refusal Unit
sameOccurrences snap after r =
  let before = packedTexts (packedIndexOf snap)
  let now = packedTexts (packedIndexOf after)
  let numbers = hmNew ()
  each ((n, text) => hmSet text n numbers) (indexed (toList now))
  let same =
    arrayFromList
      (map (key => optionOr (-1) (hmGet key numbers)) (toList before))
  let agree (TokenRow a i) (TokenRow b j) = a == b && arrayGetUnsafe i same == j
  let check path =
    let xs = tokenRowsIn (packedIndexOf snap) path
    let ys = tokenRowsIn (packedIndexOf after) path
    match hmGet path r.reFiles
      None if length xs == length ys && all ((x, y) => agree x y) (zip xs ys) =>
        Ok ()
      edit =>
        let rows = optionOrElse hmNew (map linesOf edit)
        sameRows
          (snap, after)
          r
          path
          rows
          (map
            ((TokenRow loc k) => Occurrence loc (arrayGetUnsafe k before))
            xs)
          (map ((TokenRow loc k) => Occurrence loc (arrayGetUnsafe k now)) ys)
  firstRefusal check (map (s => s.scPath) (projectSources snap))

firstRefusal : (a -> Result Refusal Unit) -> List a -> Result Refusal Unit
firstRefusal _ [] = Ok ()
firstRefusal check (x :: xs) = do
  check x
  firstRefusal check xs

-- The labels the edits of puns write: where each stands afterwards, and its use before.
labelsOf : Snapshot -> Renaming -> String -> Lines -> List (Loc, LooseUse)
labelsOf snap r path rows =
  let label = if r.reIsField then r.reNew else r.reOld
  filterMap
    (u => do
      loc <- u.luAt
      edit <- editAt rows loc
      let (Loc _ line col _ _) = edit.teAt
      let start = colAfter rows line col
      Some (Loc "" line start line (start + stringLength label), u))
    (looseUsesNamed (packedIndexOf snap) path r.reOld)

sameRows : (Snapshot, Snapshot) ->
  Renaming ->
  String ->
  Lines ->
  List Occurrence ->
  List Occurrence ->
  Result Refusal Unit
sameRows (snap, after) r path rows before now =
  let held =
    byPlace (map ((Occurrence loc key) => (spanKey loc, filed r key)) now)
  let labels =
    byPlace
      (map
        ((loc, u) => (spanKey loc, filed r (keyAfter r path u.luAt u.luKey)))
        (labelsOf snap r path rows))
  let moved =
    map
      ((Occurrence loc key) => (
        loc,
        spanKey (placeAfter r rows loc),
        key,
        filed r (keyAfter r path (Some loc) key),
      ))
      before
  let wanted = byPlace (map ((_, at, _, key) => (at, key)) moved)
  let has table at key = any (== key) (optionOr [] (hmGet at table))
  let lost = find ((_, at, _, key) => not (has held at key)) moved
  let isNewcomer (Occurrence loc key) =
    not
      (has wanted (spanKey loc) (filed r key)
        || has labels (spanKey loc) (filed r key))
  match (lost, find isNewcomer now)
    (Some (loc, at, was, key), _) =>
      Err
        (captured
          (snap, after)
          r
          (Site path loc)
          was
          key
          (optionOr [] (hmGet at held)))
    (_, Some (Occurrence loc key)) => refuse
      "changesMeaning"
      "in the renamed source, this line would name \{keyText after key}, which it does not now"
      [Site path (Loc "" (lineOf loc) 0 (lineOf loc) 0)]
    _ => Ok ()

byPlace : List (String, String) -> HashMap String (List String)
byPlace pairs =
  let table = hmNew ()
  each ((at, key) => hmSet at (key :: optionOr [] (hmGet at table)) table) pairs
  table

-- One use would mean [now] instead of [wanted], which was [was].
captured : (Snapshot, Snapshot) ->
  Renaming ->
  Site ->
  String ->
  String ->
  List String ->
  Refusal
captured (snap, after) r site was wanted now =
  let others = unique (filter (/= wanted) now)
  let instead = match others
    [] => "nothing"
    keys => join " or " (map (keyText after) keys)
  let isRenamed key = any (== key) (H.values r.reNames)
  let why =
    if was /= wanted then
      "written `\{r.reNew}`, this use of `\{r.reOld}` would mean \{instead}"
    else if any isRenamed others then
      "this use of `\{r.reNew}` means \{keyText snap was}, and would come to mean the renamed `\{r.reOld}`"
    else
      "this use of \{keyText snap was} would come to mean \{instead}"
  let rivals =
    filter
      (s => any (== s.syKey) others && not (isRenamed s.syKey))
      (allSymbols snap)
  Refusal {
    rfCode = "capture",
    rfWhy = why,
    rfPlaces = site :: filterMap (siteOf snap) rivals,
  }

keyText : Snapshot -> String -> String
keyText snap key = match split "\t" key
  [_, "local", name, _] => "the local `\{name}`"
  "?ext" :: _ :: name :: _ => "`\{name}`, which has no declaration"
  mid :: _ :: name :: _ =>
    let kind = match find (s => s.syKey == key) (allSymbols snap)
      Some s => kindName s.syKind
      None => "name"
    "the \{kind} `\{name}` of `\{mid}`"
  _ => "`\{key}`"

-- The uses without a place, by declaration, name and binder.
sameLooseUses : Snapshot -> Snapshot -> Renaming -> Result Refusal Unit
sameLooseUses snap after r =
  let inProject = hmNew ()
  each (s => hmSet s.scPath () inProject) (projectSources snap)
  let own u = isSome (hmGet u.luUri inProject)
  let puns = hmNew ()
  each
    (edit =>
      each
        ((_, u) => hmSet (looseAt u) u puns)
        (labelsOf snap r edit.fePath (linesOf edit)))
    (H.values r.reFiles)
  let isPun u = isSome u.luAt && isSome (hmGet (looseAt u) puns)
  let renamed u =
    let key = keyAfter r u.luUri u.luAt u.luKey
    let name =
      if key /= filed r u.luKey && u.luName == r.reOld then
        r.reNew
      else
        u.luName
    looseText name (filed r key) u
  let counted = hmNew ()
  let add n text = hmSet text (optionOr 0 (hmGet text counted) + n) counted
  each
    (u => if own u && not (isPun u) then add 1 (renamed u))
    (allLooseUses (packedIndexOf snap))
  each
    (u => if own u then add (-1) (looseText u.luName (filed r u.luKey) u))
    (allLooseUses (packedIndexOf after))
  -- A pun's label is afterwards a use with a place or one without, as its form has it.
  each
    (u => if optionOr 0 (hmGet (renamed u) counted) < 0 then add 1 (renamed u))
    (H.values puns)
  match find ((_, n) => n /= 0) (H.entries counted)
    None => Ok ()
    Some (text, _) => match split "\t" text
      path :: first :: last :: name :: _ =>
        let line t = optionOr 1 (stringToInt t)
        refuse
          "capture"
          "a `\{name}` in this declaration would come to mean something else"
          [Site path (Loc "" (line first) 0 (line last) 0)]
      _ => refuse "capture" "a use would come to mean something else" []

looseAt : LooseUse -> String
looseAt u = "\{u.luUri}\t\{optionOr "" (map startKey u.luAt)}"

looseText : String -> String -> LooseUse -> String
looseText name key u = join "\t" [
  u.luUri,
  intToString u.luFirst,
  intToString u.luLast,
  name,
  key,
  if u.luBinder then "binder" else "use",
]

sameDeclarations : Snapshot -> Snapshot -> Renaming -> Result Refusal Unit
sameDeclarations snap after r =
  let own snapshot = filter (s => not s.syLibrary) (allSymbols snapshot)
  let isRenamed s = not r.reByUse || isSome (hmGet s.syOrdinal r.reTargets)
  let renamed s =
    let key =
      if isRenamed s then
        optionOr s.syKey (hmGet s.syKey r.reNames)
      else
        s.syKey
    let owner =
      if s.syOwner == Some r.reOld && isSome (hmGet s.syModule r.reOwners) then
        r.reNew
      else
        optionOr "" s.syOwner
    symbolText (if key /= s.syKey then r.reNew else s.syName) key owner s
  let now s = symbolText s.syName s.syKey (optionOr "" s.syOwner) s
  let mapped key = optionOr key (hmGet key r.reNames)
  let symbolsAgree = sort (map renamed (own snap)) == sort (map now (own after))
  let instancesAgree =
    sort (map (instanceText mapped) (implSites snap))
      == sort (map (instanceText identity) (implSites after))
  if symbolsAgree && instancesAgree then
    Ok ()
  else
    refuse
      "changesMeaning"
      "the renamed source would not declare the same things as this one"
      []

symbolText : String -> String -> String -> Symbol -> String
symbolText name key owner s =
  let (Site path _) = s.sySite
  join "\t" [
    path,
    kindName s.syKind,
    name,
    key,
    owner,
    if s.syPublic then "public" else "private",
    intToString s.syFirst,
    intToString s.syLast,
  ]

instanceText : (String -> String) -> ImplSite -> String
instanceText rename i =
  join
    "\t"
    (i.isUri
      :: intToString (lineOf i.isLoc)
      :: rename i.isIface
      :: (if i.isDerived then "derived" else "written")
      :: map rename i.isTypes)

-- ── mentions ─────────────────────────────────────────────────────────────────

-- [mnAll] are the places where a comment or a string holds the word.  A doctest's
-- expression is code, not such a place: its names are uses (`tools/doctest_code.mdk`).
-- [mnStale] are those that name what is renamed and nothing else: a comment or the
-- title of a `test`, in a file where every `old` of the code is renamed.  A string a
-- program reads is never one, and neither is a title that the project's pins name a
-- test by.  [mnMarked] are the stale ones that are written as code and not as a word of
-- a sentence: between backticks or brackets, or a name with a capital, a digit or an
-- underscore inside.
data Mentions = Mentions {
  mnAll : List Site,
  mnStale : List Site,
  mnMarked : List Site,
}

mentionsOf : Snapshot -> List Target -> String -> List FileEdit -> <IO> Mentions
mentionsOf snap targets old edits =
  if isEmpty (symbolsAmong targets) then
    Mentions { mnAll = [], mnStale = [], mnMarked = [] }
  else
    let edited = hmNew ()
    each
      (e =>
        let places = hmNew ()
        each (t => hmSet (startKey t.teAt) () places) e.feEdits
        hmSet e.fePath places edited)
      edits
    let pins =
      resultOr "" (readFile "\{snapshotRoot snap}/medaka-test-pins.toml")
    let found =
      map
        (s =>
          mentionsIn
            (unknownInExamples snap s.scPath old)
            (hmGet s.scPath edited)
            pins
            s.scPath
            s.scText
            old)
        (projectSources snap)
    Mentions {
      mnAll = flatMap (m => m.mnAll) found,
      mnStale = flatMap (m => m.mnStale) found,
      mnMarked = flatMap (m => m.mnMarked) found,
    }

-- [unknown] are the places where a doctest has the word and it names nothing the index
-- knows: no rename edits those either.  [edited] are the places the rename edits in
-- the file, if any.
mentionsIn : List Loc ->
  Option (HashMap String Unit) ->
  String ->
  String ->
  String ->
  String ->
  Mentions
mentionsIn unknown edited pins path text old = match wordOffsets old text
  [] => Mentions { mnAll = [], mnStale = [], mnMarked = [] }
  offsets =>
    let code = codeTokens text
    let onlyRenamed = match edited
      Some places =>
        all
          (t => t.tkText /= old || isSome (hmGet (startKey t.tkLoc) places))
          code
      None => False
    let found = proseAmong code unknown path text old offsets
    let strings = if onlyRenamed then stringSpans text else []
    let isProse (from, _) =
      match find ((start, end, _) => start <= from && from < end) strings
        None => True
        Some (start, end, True) =>
          not (contains "name = \{stringSlice start end text}" pins)
        Some _ => False
    let stale = if onlyRenamed then filter isProse found else []
    let quoted (from, _) = isBetween ["`", "["] text old from
    let marked = if isCompound old then stale else filter quoted stale
    Mentions {
      mnAll = map snd found,
      mnStale = map snd stale,
      mnMarked = map snd marked,
    }

-- Those of [offsets], where [old] stands as a word of [text], that are no token of its
-- code: places in a comment or a string, and the [unknown] ones of its doctests.
proseAmong : List Tok ->
  List Loc ->
  String ->
  String ->
  String ->
  List Int ->
  List (Int, Site)
proseAmong code unknown path text old offsets =
  let index = indexSource text
  let tokens = hmNew ()
  let isUnknown (Loc _ line col _ _) =
    any
      ((Loc _ sl sc el ec) =>
        sl <= line
          && line <= el
          && (sc == 0 && ec == 0 || sl == line && sc == col))
      unknown
  each
    (t => if not (isUnknown t.tkLoc) then hmSet (startKey t.tkLoc) () tokens)
    code
  filterMap
    (from => do
      (sl, sc) <- offsetToSourcePosition index from
      (el, ec) <- offsetToSourcePosition index (from + stringLength old)
      let loc = Loc "" sl sc el ec
      if isNone (hmGet (startKey loc) tokens) then
        Some (from, Site path loc)
      else
        None)
    offsets

-- Whether [old], at the offset [from] of [text], stands between one of [opening] and
-- what closes it.
isBetween : List String -> String -> String -> Int -> Bool
isBetween opening text old from =
  let size = stringLength old
  let before = stringSlice (from - 1) from text
  let after = stringSlice (from + size) (from + size + 1) text
  elem before opening && after == (if before == "[" then "]" else before)

{- | Where the comments and strings of the project hold the word [name]: text, where no
   binder says what it names.  First the places that write it as a name: between
   backticks, brackets or the quotes of a string, and every place when the word is
   spelled as no word of a sentence is.  Then how many more places have it.

   Telling a comment from code takes the tokens of a file, so a name whose text more
   than `mostHolding` files have is not looked for: the last number is how many have
   it, and 0 for a name that was. -}
export
wordMentions : Snapshot -> String -> (List Site, Int, Int)
wordMentions snap name =
  let holding = filter (s => contains name s.scText) (projectSources snap)
  if length holding > mostHolding then
    ([], 0, length holding)
  else
    let found =
      flatMap
        (s => match wordOffsets name s.scText
          [] => []
          offsets =>
            map
              ((from, site) =>
                (isBetween ["`", "[", "\""] s.scText name from, site))
              (proseAmong
                (codeTokens s.scText)
                (unknownInExamples snap s.scPath name)
                s.scPath
                s.scText
                name
                offsets))
        holding
    let named = if isCompound name then found else filter fst found
    (map snd named, length found - length named, 0)

{- | The most files whose comments and strings one call reads for a name. -}
export
mostHolding : Int
mostHolding = 40

-- Whether [name] is spelled as no word of a sentence is: with a capital, a digit or an
-- underscore after its first letter.
isCompound : String -> Bool
isCompound name = match toList (stringToChars name)
  _ :: rest => any (c => isUpper c || isDigit c || c == '_') rest
  [] => False

-- The string literals of [text]: where each starts and ends, and whether it is the
-- title of a `test`.
stringSpans : String -> List (Int, Int, Bool)
stringSpans text =
  let (tokens, offsets) = tokenizeWithOffsetPairs text
  go TEof [] tokens offsets
  where
    go before spans (t :: ts) ((start, end) :: os) =
      if isText t then
        go t ((start, end, isTest before) :: spans) ts os
      else
        go t spans ts os
    go _ spans _ _ = spans
    isText (TString _) = True
    isText (TInterpOpen _) = True
    isText (TInterpMid _) = True
    isText (TInterpEnd _) = True
    -- Bound: the four tokens above are every one that holds the text of a string.
    -- lint-disable-next-line rule-walker-wildcard
    isText _ = False
    isTest TTest = True
    -- Bound: a title follows the one token `test`.
    -- lint-disable-next-line rule-walker-wildcard
    isTest _ = False

{- | The mentions of [plan] that are not stale: strings a program reads, and the places
   of files where the old word is also another name. -}
export
otherMentions : Rename -> List Site
otherMentions plan =
  let stale = placesOf plan.rnStale
  filter (s => isNone (hmGet (siteText s) stale)) plan.rnMentions

{- | [plan] with the comments and test titles edited too that name what is renamed and
   nothing else: all of them if [all], else those written as code. -}
export
withProse : Bool -> Rename -> Rename
withProse all plan = match if all then plan.rnStale else plan.rnMarked
  [] => plan
  stale =>
    let byFile = hmNew ()
    each
      ((site@(Site path _)) =>
        hmSet path (site :: optionOr [] (hmGet path byFile)) byFile)
      stale
    let done = hmNew ()
    let widened e = match hmGet e.fePath byFile
      None => e
      Some sites =>
        let index = indexSource e.feBefore
        let part (Site _ (Loc _ sl sc el ec)) = do
          from <- sourcePositionToOffset index sl sc
          to <- sourcePositionToOffset index el ec
          Some (from, to, plan.rnNew)
        let parts = filterMap part sites
        let kept = map (t => (t.teFrom, t.teTo, t.teNew)) e.feEdits
        match editFile e.fePath e.feBefore (kept ++ parts)
          Ok edit if length parts == length sites =>
            each (s => hmSet (siteText s) () done) sites
            edit
          _ => e
    let edits = map widened plan.rnEdits
    let isDone s = isSome (hmGet (siteText s) done)
    { plan |
      rnEdits = edits,
      rnMentions = filter (s => not (isDone s)) plan.rnMentions,
      rnStale = filter (s => not (isDone s)) plan.rnStale,
      rnMarked = filter (s => not (isDone s)) plan.rnMarked,
      rnProse = filter isDone stale,
    }

-- The offsets at which [word] stands as a whole identifier in [text].
wordOffsets : String -> String -> List Int
wordOffsets word text =
  if word == "" || not (contains word text) then
    []
  else
    let chars = stringToChars text
    let target = stringToChars word
    let n = arrayLength chars
    let size = arrayLength target
    let ident i = i >= 0 && i < n && isIdentChar (arrayGetUnsafe i chars)
    offsetsFrom ident chars target (n - size) 0 []

offsetsFrom : (Int -> Bool) ->
  Array Char ->
  Array Char ->
  Int ->
  Int ->
  List Int ->
  List Int
offsetsFrom ident chars target last = go
  where
    size = arrayLength target
    go i acc
      | i > last = reverse acc
      | standsAt i 0 && not (ident (i - 1)) && not (ident (i + size)) =
        go (i + size) (i :: acc)
      | otherwise = go (i + 1) acc
    standsAt at i =
      i == size
        || arrayGetUnsafe (at + i) chars == arrayGetUnsafe i target
          && standsAt at (i + 1)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("array") ((mem "get" false "arrayGet"))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseAlias ("hash_map") "H"))
(DUse false (UseGroup ("list") ((mem "indexed" false) (mem "reverse" false) (mem "sort" false) (mem "take" false) (mem "takeWhile" false) (mem "unique" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "endsWith" false) (mem "join" false) (mem "lines" false) (mem "split" false) (mem "startsWith" false) (mem "trim" false) (mem "words" false))))
(DUse false (UseGroup ("support" "char") ((mem "isDigit" false) (mem "isIdentChar" false) (mem "isUpper" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "indexSource" false) (mem "offsetToSourcePosition" false) (mem "sourcePositionToOffset" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Coverage" true) (mem "Implementation" true) (mem "References" true) (mem "Site" true) (mem "Snapshot" false) (mem "Source" true) (mem "Symbol" true) (mem "SymbolKind" true) (mem "Target" true) (mem "Tok" true) (mem "allSymbols" false) (mem "coverageOf" false) (mem "declarationText" false) (mem "definitionSite" false) (mem "codeTokens" false) (mem "implSites" false) (mem "implementations" false) (mem "isBuiltinName" false) (mem "kindName" false) (mem "followsDot" false) (mem "leftOver" false) (mem "ordered" false) (mem "manifests" false) (mem "packedIndexOf" false) (mem "projectSources" false) (mem "reachedWith" false) (mem "refField" false) (mem "readersOnce" false) (mem "withTwin" false) (mem "references" false) (mem "snapshotRoot" false) (mem "sourceText" false) (mem "unaccounted" false) (mem "unknownInExamples" false) (mem "withTexts" false))))
(DUse false (UseGroup ("tools" "field_uses") ((mem "FieldCheck" true) (mem "renamedAmong" false) (mem "settle" false) (mem "undecidedAll" false))))
(DUse false (UseGroup ("tools" "diagnostic_delta") ((mem "Finding" true))))
(DUse false (UseGroup ("tools" "packed_index") ((mem "TokenRow" true) (mem "allLooseUses" false) (mem "looseUsesNamed" false) (mem "packedTexts" false) (mem "tokenRowsIn" false))))
(DUse false (UseGroup ("tools" "refindex") ((mem "ImplSite" true) (mem "LooseUse" true) (mem "nsCtor" false) (mem "nsEffect" false) (mem "nsField" false) (mem "nsTy" false))))
(DUse false (UseGroup ("tools" "text_edits") ((mem "FileEdit" true) (mem "TextEdit" true) (mem "editFile" false))))
(DData Public "Refusal" () ((variant "Refusal" (ConNamed (field "rfCode" (TyCon "String")) (field "rfWhy" (TyCon "String")) (field "rfPlaces" (TyApp (TyCon "List") (TyCon "Site")))))) ())
(DData Public "Rename" () ((variant "Rename" (ConNamed (field "rnNames" (TyCon "String")) (field "rnOld" (TyCon "String")) (field "rnNew" (TyCon "String")) (field "rnEdits" (TyApp (TyCon "List") (TyCon "FileEdit"))) (field "rnMentions" (TyApp (TyCon "List") (TyCon "Site"))) (field "rnStale" (TyApp (TyCon "List") (TyCon "Site"))) (field "rnMarked" (TyApp (TyCon "List") (TyCon "Site"))) (field "rnProse" (TyApp (TyCon "List") (TyCon "Site"))) (field "rnExported" (TyCon "Bool")) (field "rnKept" (TyApp (TyCon "List") (TyCon "Site")))))) ())
(DTypeSig false "refuse" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyVar "a"))))))
(DFunDef false "refuse" ((PVar "code") (PVar "why") (PVar "places")) (EApp (EVar "Err") (ERecordCreate "Refusal" ((fa "rfCode" (EVar "code")) (fa "rfWhy" (EVar "why")) (fa "rfPlaces" (EVar "places"))))))
(DTypeSig true "readersOf" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyEffect ("IO") None (TyCon "FieldCheck"))) (TyFun (TyCon "Snapshot") (TyFun (TyCon "Target") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Site"))))))))
(DFunDef false "readersOf" ((PVar "check") (PVar "snap") (PVar "target")) (EBlock (DoLet false false (PVar "targets") (EApp (EApp (EVar "withTwin") (EVar "snap")) (EVar "target"))) (DoLet false false (PVar "old") (EApp (EVar "nameOf") (EVar "target"))) (DoLet false false (PVar "new") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "old"))) (ELit (LString "Zq7")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "checkFields") (EVar "snap")) (EVar "targets")) (EVar "new")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PList)) () (EApp (EVar "Some") (EListLit))) (arm (PCon "Ok" (PVar "undecided")) () (EApp (EVar "toOption") (EApp (EApp (EApp (EApp (EApp (EVar "readOnce") (EVar "check")) (EVar "snap")) (EVar "target")) (ETuple (EVar "old") (EVar "new"))) (EVar "undecided"))))))))
(DTypeSig false "readOnce" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyEffect ("IO") None (TyCon "FieldCheck"))) (TyFun (TyCon "Snapshot") (TyFun (TyCon "Target") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyApp (TyCon "List") (TyCon "Site"))))))))))
(DFunDef false "readOnce" ((PVar "check") (PVar "snap") (PVar "target") (PTuple (PVar "old") (PVar "new")) (PVar "undecided")) (EBlock (DoLet false true (PVar "fresh") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "decided") (EVar "check")) (EApp (EApp (EApp (EApp (EVar "editsOf") (EVar "snap")) (EApp (EApp (EVar "withTwin") (EVar "snap")) (EVar "target"))) (EVar "old")) (EVar "new"))) (ETuple (EVar "old") (EVar "new"))) (EVar "undecided")))) (DoExpr (EMatch (EVar "target") (arm (PCon "OfLocal" PWild PWild) () (EApp (EVar "fresh") (ELit LUnit))) (arm (PCon "OfSymbol" (PVar "s")) () (EBlock (DoLet false false (PVar "refusal") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false (PVar "known") (EApp (EApp (EApp (EVar "readersOnce") (EVar "snap")) (EVar "s")) (ELam (PWild) (EMatch (EApp (EVar "fresh") (ELit LUnit)) (arm (PCon "Ok" (PVar "read")) () (EApp (EVar "Some") (EVar "read"))) (arm (PCon "Err" (PVar "r")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "refusal")) (EApp (EVar "Some") (EVar "r")))) (DoExpr (EVar "None")))))))) (DoExpr (EMatch (ETuple (EVar "known") (EUnOp "!" (EVar "refusal"))) (arm (PTuple (PCon "Some" (PVar "read")) PWild) () (EApp (EVar "Ok") (EVar "read"))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "r"))) () (EApp (EVar "Err") (EVar "r"))) (arm (PTuple (PCon "None") (PCon "None")) () (EApp (EVar "fresh") (ELit LUnit)))))))))))
(DData Public "DerivedNames" () ((variant "DerivedFixed" (ConPos)) (variant "DerivedFollow" (ConPos))) ())
(DImpl true "Eq" ((TyCon "DerivedNames")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "DerivedFixed") (PCon "DerivedFixed")) () (EVar "True")) (arm (PTuple (PCon "DerivedFollow") (PCon "DerivedFollow")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig true "mayRename" (TyFun (TyCon "DerivedNames") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Target") (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "Unit"))))))
(DFunDef false "mayRename" ((PVar "derived") (PVar "snap") (PVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "checkOwned") (EVar "snap")) (EApp (EApp (EVar "withTwin") (EVar "snap")) (EVar "target")))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "checkFixedNames") (EVar "derived")) (EVar "snap")) (EApp (EApp (EVar "withTwin") (EVar "snap")) (EVar "target"))) (EApp (EVar "nameOf") (EVar "target"))))))
(DTypeSig true "planRename" (TyFun (TyCon "DerivedNames") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyEffect ("IO") None (TyCon "FieldCheck"))) (TyFun (TyCon "String") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Target") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "Rename"))))))))))
(DFunDef false "planRename" ((PVar "derived") (PVar "check") (PVar "stdlibDir") (PVar "snap") (PVar "target") (PVar "new")) (EBlock (DoLet false false (PVar "targets") (EApp (EApp (EVar "withTwin") (EVar "snap")) (EVar "target"))) (DoLet false false (PVar "old") (EApp (EVar "nameOf") (EVar "target"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "checkCoverage") (EVar "snap")) (EVar "targets")) (EVar "old")) (EVar "new"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "checkName") (EVar "targets")) (EVar "old")) (EVar "new"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "checkOwned") (EVar "snap")) (EVar "targets"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "checkFixedNames") (EVar "derived")) (EVar "snap")) (EVar "targets")) (EVar "new"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "checkManifests") (EVar "snap")) (EVar "targets")) (EListLit (EVar "old") (EVar "new")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "checkClash") (EVar "snap")) (EVar "targets")) (EVar "new"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "checkAliases") (EVar "snap")) (EVar "targets")) (EVar "new"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "checkFields") (EVar "snap")) (EVar "targets")) (EVar "new"))) (ELam ((PVar "undecided")) (EApp (EApp (EVar "$core.andThen") (EMatch (EVar "undecided") (arm (PList) () (EApp (EVar "Ok") (EListLit))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EVar "readOnce") (EVar "check")) (EVar "snap")) (EVar "target")) (ETuple (EVar "old") (EVar "new"))) (EVar "undecided"))))) (ELam ((PVar "read")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "editsOf") (EVar "snap")) (EVar "targets")) (EVar "old")) (EVar "new")) (EVar "read"))) (ELam ((PVar "edits")) (ELet false (PVar "byUse") (EBinOp "||" (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "undecided"))) (EApp (EApp (EVar "sharesKey") (EVar "snap")) (EVar "targets"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "verified") (EVar "stdlibDir")) (EVar "snap")) (EVar "targets")) (ETuple (EVar "old") (EVar "new"))) (EVar "byUse")) (EVar "edits"))) (ELam (PWild) (ELet false (PVar "renamed") (EApp (EVar "placesOf") (EVar "read")) (ELet false (PVar "mentions") (EApp (EApp (EApp (EApp (EVar "mentionsOf") (EVar "snap")) (EVar "targets")) (EVar "old")) (EVar "edits")) (EApp (EVar "Ok") (ERecordCreate "Rename" ((fa "rnNames" (EApp (EApp (EVar "join") (ELit (LString " and "))) (EApp (EApp (EVar "map") (EVar "targetText")) (EVar "targets")))) (fa "rnOld" (EVar "old")) (fa "rnNew" (EVar "new")) (fa "rnEdits" (EVar "edits")) (fa "rnMentions" (EFieldAccess (EVar "mentions") "mnAll")) (fa "rnStale" (EFieldAccess (EVar "mentions") "mnStale")) (fa "rnMarked" (EFieldAccess (EVar "mentions") "mnMarked")) (fa "rnProse" (EListLit)) (fa "rnExported" (EApp (EApp (EVar "any") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "syPublic"))) (EApp (EVar "symbolsAmong") (EVar "targets")))) (fa "rnKept" (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EApp (EVar "siteText") (EVar "s"))) (EVar "renamed"))))) (EVar "undecided"))))))))))))))))))))))))))))))))))
(DTypeSig false "placesOf" (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "placesOf" ((PVar "sites")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "siteText") (EVar "s"))) (ELit LUnit)) (EVar "table")))) (EVar "sites"))) (DoExpr (EVar "table"))))
(DTypeSig false "sharesKey" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyCon "Bool"))))
(DFunDef false "sharesKey" ((PVar "snap") (PVar "targets")) (EBlock (DoLet false false (PVar "fields") (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindField")))) (EApp (EVar "symbolsAmong") (EVar "targets")))) (DoLet false true (PVar "isRenamed") (ELam ((PVar "t")) (EApp (EApp (EVar "any") (ELam ((PVar "s")) (EBinOp "==" (EFieldAccess (EVar "s") "syOrdinal") (EFieldAccess (EVar "t") "syOrdinal")))) (EVar "fields")))) (DoExpr (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "fields"))) (EApp (EApp (EVar "any") (ELam ((PVar "t")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "t") "syKind") (EVar "KindField")) (EApp (EVar "not") (EApp (EVar "isRenamed") (EVar "t")))) (EApp (EApp (EVar "any") (ELam ((PVar "s")) (EBinOp "==" (EFieldAccess (EVar "s") "syKey") (EFieldAccess (EVar "t") "syKey")))) (EVar "fields"))))) (EApp (EVar "allSymbols") (EVar "snap")))))))
(DTypeSig false "siteText" (TyFun (TyCon "Site") (TyCon "String")))
(DFunDef false "siteText" ((PCon "Site" (PVar "path") (PVar "loc"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "startKey") (EVar "loc")))) (ELit (LString ""))))
(DTypeSig false "fieldRounds" (TyCon "Int"))
(DFunDef false "fieldRounds" () (ELit (LInt 8)))
(DTypeSig false "decided" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyEffect ("IO") None (TyCon "FieldCheck"))) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyApp (TyCon "List") (TyCon "FileEdit")))) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyApp (TyCon "List") (TyCon "Site")))))))))
(DFunDef false "decided" ((PVar "check") (PVar "editsWith") (PTuple (PVar "old") (PVar "new")) (PVar "undecided")) (ELetGroup ((lgb "choices" (clause () (EApp (EVar "undecidedAll") (EVar "undecided")))) (lgb "undecidable" (clause ((PVar "why") (PVar "places")) (EApp (EApp (EApp (EVar "refuse") (ELit (LString "undecidedField"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "some uses of a field `")) (EApp (EVar "$core.display") (EVar "old"))) (ELit (LString "` may read another record's field of that name or a `Ref`, where the type before the `.` decides, and "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))) (EVar "places")))) (lgb "go" (clause ((PVar "round")) (EBlock (DoLet false false (PVar "read") (EApp (EApp (EVar "renamedAmong") (EVar "choices")) (EVar "undecided"))) (DoExpr (EMatch (EApp (EVar "editsWith") (EVar "read")) (arm (PCon "Err" (PVar "refusal")) () (EApp (EVar "Err") (EVar "refusal"))) (arm (PCon "Ok" (PVar "edits")) () (EBlock (DoLet false false (PVar "found") (EApp (EVar "check") (EVar "edits"))) (DoLet false false (PVar "places") (EApp (EApp (EVar "filterMap") (ELam ((PVar "f")) (EMatch (EFieldAccess (EVar "f") "fdDiag") (arm (PCon "Diag" PWild PWild PWild (PCon "Some" (PVar "loc")) PWild PWild PWild) () (EApp (EVar "Some") (EApp (EApp (EVar "Site") (EFieldAccess (EVar "f") "fdFile")) (EVar "loc")))) (arm PWild () (EVar "None"))))) (EFieldAccess (EVar "found") "fcErrors"))) (DoLet false false (PVar "first") (EMatch (EFieldAccess (EVar "found") "fcErrors") (arm (PCons (PRec "Finding" ((rf "fdDiag" (PCon "Diag" PWild PWild (PVar "message") PWild PWild PWild PWild))) false) PWild) () (EVar "message")) (arm (PList) () (ELit (LString ""))))) (DoLet false false (PVar "unread") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (ELit LUnit)) (EVar "unread")))) (EFieldAccess (EVar "found") "fcUnread"))) (DoLet false false (PVar "unseen") (EApp (EApp (EVar "filter") (ELam ((PCon "Site" (PVar "path") PWild)) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "unread"))))) (EVar "undecided"))) (DoExpr (EMatch (EFieldAccess (EVar "found") "fcWhyNot") (arm (PCon "Some" (PVar "why")) () (EApp (EApp (EVar "undecidable") (EVar "why")) (EVar "undecided"))) (arm (PCon "None") ((GBool (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "unseen"))))) (EApp (EApp (EVar "undecidable") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "length") (EVar "unseen"))))) (ELit (LString " of them are in files that a check of the rename did not read: a higher `limit` checks more")))) (EVar "unseen"))) (arm (PCon "None") ((GBool (EApp (EVar "isEmpty") (EFieldAccess (EVar "found") "fcErrors")))) (EApp (EVar "Ok") (EVar "read"))) (arm (PCon "None") ((GBool (EBinOp ">=" (EVar "round") (EVar "fieldRounds")))) (EApp (EApp (EVar "undecidable") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "fieldRounds")))) (ELit (LString " checks of the project did not settle which. The last has these errors, at places in the text as renamed so far, of which the first is: "))) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString "")))) (EVar "places"))) (arm (PCon "None") ((GBool (EBinOp "==" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "settle") (EVar "old")) (EVar "new")) (EApp (EVar "startAfter") (EVar "edits"))) (EVar "undecided")) (EVar "choices")) (EFieldAccess (EVar "found") "fcErrors")) (ELit (LInt 0))))) (EApp (EApp (EVar "undecidable") (EBinOp "++" (EBinOp "++" (ELit (LString "a check with the declaration renamed has errors that are at none of them. They are at these places in the text as renamed so far, and the first is: ")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString "")))) (EVar "places"))) (arm (PCon "None") () (EApp (EVar "go") (EBinOp "+" (EVar "round") (ELit (LInt 1))))))))))))))) (EApp (EVar "go") (ELit (LInt 1)))))
(DTypeSig false "startAfter" (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyFun (TyCon "Site") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "startAfter" ((PVar "edits")) (EBlock (DoLet false false (PVar "rows") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "e")) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "e") "fePath")) (EApp (EVar "linesOf") (EVar "e"))) (EVar "rows")))) (EVar "edits"))) (DoExpr (ELam ((PCon "Site" (PVar "path") (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild))) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "rows")) (arm (PCon "Some" (PVar "moved")) () (ETuple (EVar "line") (EApp (EApp (EApp (EVar "colAfter") (EVar "moved")) (EVar "line")) (EVar "col")))) (arm (PCon "None") () (ETuple (EVar "line") (EVar "col"))))))))
(DTypeSig true "nameOf" (TyFun (TyCon "Target") (TyCon "String")))
(DFunDef false "nameOf" ((PCon "OfSymbol" (PVar "s"))) (EFieldAccess (EVar "s") "syName"))
(DFunDef false "nameOf" ((PCon "OfLocal" PWild (PVar "name"))) (EVar "name"))
(DTypeSig false "keyOf" (TyFun (TyCon "Target") (TyCon "String")))
(DFunDef false "keyOf" ((PCon "OfSymbol" (PVar "s"))) (EFieldAccess (EVar "s") "syKey"))
(DFunDef false "keyOf" ((PCon "OfLocal" (PVar "key") PWild)) (EVar "key"))
(DTypeSig false "kindOf" (TyFun (TyCon "Target") (TyApp (TyCon "Option") (TyCon "SymbolKind"))))
(DFunDef false "kindOf" ((PCon "OfSymbol" (PVar "s"))) (EApp (EVar "Some") (EFieldAccess (EVar "s") "syKind")))
(DFunDef false "kindOf" ((PCon "OfLocal" PWild PWild)) (EVar "None"))
(DTypeSig false "targetText" (TyFun (TyCon "Target") (TyCon "String")))
(DFunDef false "targetText" ((PCon "OfSymbol" (PVar "s"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EFieldAccess (EVar "s") "syKind")))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syModule"))) (ELit (LString "`"))))
(DFunDef false "targetText" ((PCon "OfLocal" PWild (PVar "name"))) (EBinOp "++" (EBinOp "++" (ELit (LString "the local `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))))
(DTypeSig false "siteOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyApp (TyCon "Option") (TyCon "Site")))))
(DFunDef false "siteOf" ((PVar "snap") (PVar "s")) (EApp (EApp (EVar "definitionSite") (EVar "snap")) (EApp (EVar "OfSymbol") (EVar "s"))))
(DTypeSig false "symbolsAmong" (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyApp (TyCon "List") (TyCon "Symbol"))))
(DFunDef false "symbolsAmong" ((PVar "targets")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PCon "OfSymbol" (PVar "s")) () (EApp (EVar "Some") (EVar "s"))) (arm (PCon "OfLocal" PWild PWild) () (EVar "None"))))) (EVar "targets")))
(DTypeSig false "checkName" (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "Unit"))))))
(DFunDef false "checkName" ((PVar "targets") (PVar "old") (PVar "new")) (EBlock (DoLet false false (PVar "kinds") (EApp (EApp (EVar "filterMap") (EVar "kindOf")) (EVar "targets"))) (DoLet false false (PVar "upper") (EApp (EApp (EVar "any") (EVar "isUpperKind")) (EVar "kinds"))) (DoLet false false (PVar "what") (EMatch (EVar "kinds") (arm (PList) () (ELit (LString "local"))) (arm (PCons (PVar "k") PWild) () (EApp (EVar "kindName") (EVar "k"))))) (DoExpr (EIf (EBinOp "==" (EVar "new") (EVar "old")) (EApp (EApp (EApp (EVar "refuse") (ELit (LString "sameName"))) (EBinOp "++" (EBinOp "++" (ELit (LString "it is called `")) (EApp (EVar "$core.display") (EVar "old"))) (ELit (LString "` already")))) (EListLit)) (EMatch (EApp (EVar "nameClass") (EVar "new")) (arm (PCon "Some" (PVar "isUpper")) ((GBool (EBinOp "==" (EVar "isUpper") (EVar "upper")))) (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Some" PWild) ((GBool (EVar "upper"))) (EApp (EApp (EApp (EVar "refuse") (ELit (LString "invalidName"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the name of a ")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString " starts with an upper-case letter, and `"))) (EApp (EVar "$core.display") (EVar "new"))) (ELit (LString "` does not")))) (EListLit))) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "invalidName"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the name of a ")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString " starts with a lower-case letter or `_`, and `"))) (EApp (EVar "$core.display") (EVar "new"))) (ELit (LString "` does not")))) (EListLit))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "invalidName"))) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "new"))) (ELit (LString "` is not a name: it is a reserved word or not an identifier")))) (EListLit))))))))
(DTypeSig false "isUpperKind" (TyFun (TyCon "SymbolKind") (TyCon "Bool")))
(DFunDef false "isUpperKind" ((PCon "KindType")) (EVar "True"))
(DFunDef false "isUpperKind" ((PCon "KindInterface")) (EVar "True"))
(DFunDef false "isUpperKind" ((PCon "KindConstructor")) (EVar "True"))
(DFunDef false "isUpperKind" ((PCon "KindEffect")) (EVar "True"))
(DFunDef false "isUpperKind" (PWild) (EVar "False"))
(DTypeSig false "nameClass" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Bool"))))
(DFunDef false "nameClass" ((PVar "text")) (EMatch (EApp (EVar "fst") (EApp (EVar "tokenizeWithOffsetPairs") (EVar "text"))) (arm (PCons (PCon "TIdent" (PVar "x")) PWild) ((GBool (EBinOp "==" (EVar "x") (EVar "text")))) (EApp (EVar "Some") (EVar "False"))) (arm (PCons (PCon "TUpper" (PVar "x")) PWild) ((GBool (EBinOp "==" (EVar "x") (EVar "text")))) (EApp (EVar "Some") (EVar "True"))) (arm PWild () (EVar "None"))))
(DTypeSig false "checkOwned" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "Unit")))))
(DFunDef false "checkOwned" ((PVar "snap") (PVar "targets")) (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "syLibrary"))) (EApp (EVar "symbolsAmong") (EVar "targets"))) (arm (PList) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCons (PVar "s") PWild) () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "notInProject"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString "` is declared in `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syModule"))) (ELit (LString "`, outside the project at "))) (EApp (EVar "$core.display") (EApp (EVar "snapshotRoot") (EVar "snap")))) (ELit (LString "")))) (EApp (EVar "toList") (EApp (EApp (EVar "siteOf") (EVar "snap")) (EVar "s")))))))
(DTypeSig false "checkFixedNames" (TyFun (TyCon "DerivedNames") (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "Unit")))))))
(DFunDef false "checkFixedNames" ((PVar "derived") (PVar "snap") (PVar "targets") (PVar "new")) (EBlock (DoLet false false (PVar "symbols") (EApp (EVar "symbolsAmong") (EVar "targets"))) (DoLet false true (PVar "isMain") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindValue")) (EBinOp "==" (EFieldAccess (EVar "s") "syName") (ELit (LString "main")))))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "find") (EVar "isMain")) (EVar "symbols")) (EApp (EApp (EVar "find") (EApp (EVar "isExtern") (EVar "snap"))) (EVar "symbols")) (EIf (EBinOp "==" (EVar "derived") (EVar "DerivedFixed")) (EApp (EApp (EVar "filterMap") (EApp (EVar "textInstance") (EVar "snap"))) (EVar "symbols")) (EListLit))) (arm (PTuple (PCon "Some" (PVar "s")) PWild PWild) () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "fixedName"))) (ELit (LString "`main` is where a program starts, so it keeps its name"))) (EApp (EVar "toList") (EApp (EApp (EVar "siteOf") (EVar "snap")) (EVar "s"))))) (arm PWild ((GBool (EBinOp "&&" (EBinOp "==" (EVar "new") (ELit (LString "main"))) (EApp (EApp (EVar "any") (ELam ((PVar "s")) (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindValue")))) (EVar "symbols"))))) (EApp (EApp (EApp (EVar "refuse") (ELit (LString "fixedName"))) (ELit (LString "`main` is where a program starts, so a value called `main` would become one"))) (EListLit))) (arm (PTuple PWild (PCon "Some" (PVar "s")) PWild) () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "foreignName"))) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString "` is an `extern`, whose name the foreign side defines")))) (EApp (EVar "toList") (EApp (EApp (EVar "siteOf") (EVar "snap")) (EVar "s"))))) (arm (PTuple PWild PWild (PCons (PTuple (PVar "s") (PVar "i")) PWild)) () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "derivedText"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "i") "imInterface"))) (ELit (LString "` instance derived for `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "s") "syName")) (EFieldAccess (EVar "s") "syOwner")))) (ELit (LString "` writes the "))) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EFieldAccess (EVar "s") "syKind")))) (ELit (LString " name `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString "` into its output, so renaming it changes what the program does")))) (EListLit (EFieldAccess (EVar "i") "imSite")))) (arm PWild () (EApp (EVar "Ok") (ELit LUnit)))))))
(DTypeSig false "checkManifests" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "Unit"))))))
(DFunDef false "checkManifests" ((PVar "snap") (PVar "targets") (PVar "labels")) (EIf (EApp (EApp (EVar "all") (ELam ((PVar "t")) (EBinOp "/=" (EApp (EVar "kindOf") (EVar "t")) (EApp (EVar "Some") (EVar "KindEffect"))))) (EVar "targets")) (EApp (EVar "Ok") (ELit LUnit)) (EMatch (EApp (EApp (EVar "flatMap") (EApp (EVar "labelLines") (EVar "labels"))) (EApp (EVar "manifests") (EVar "snap"))) (arm (PList) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PVar "sites") () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "namedInManifest"))) (EBinOp "++" (EBinOp "++" (ELit (LString "a manifest names ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString " or "))) (EApp (EApp (EVar "map") (ELam ((PVar "l")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "`"))))) (EVar "labels"))))) (ELit (LString ", and a rename does not edit it; change it by hand together with the sources")))) (EVar "sites"))))))
(DTypeSig false "labelLines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Site")))))
(DFunDef false "labelLines" ((PVar "labels") (PTuple (PVar "path") (PVar "text"))) (EBlock (DoLet false true (PVar "holds") (ELam ((PVar "row")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "#"))) (EApp (EVar "trim") (EVar "row")))) (EApp (EApp (EVar "any") (ELam ((PVar "label")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EApp (EApp (EVar "wordOffsets") (EVar "label")) (EVar "row")))))) (EVar "labels"))))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "i") (PVar "row"))) (EIf (EApp (EVar "holds") (EVar "row")) (EApp (EVar "Some") (EApp (EApp (EVar "Site") (EVar "path")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 0))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "row"))))) (EVar "None")))) (EApp (EVar "indexed") (EApp (EVar "lines") (EVar "text")))))))
(DTypeSig false "isExtern" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyCon "Bool"))))
(DFunDef false "isExtern" ((PVar "snap") (PVar "s")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EVar "takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EFieldAccess (EVar "s") "syName")))) (EApp (EVar "words") (EApp (EApp (EVar "declarationText") (EVar "snap")) (EVar "s"))))) (DoExpr (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindValue")) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "extern"))))) (EVar "before"))))))
(DTypeSig false "textInstance" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyApp (TyCon "Option") (TyTuple (TyCon "Symbol") (TyCon "Implementation"))))))
(DFunDef false "textInstance" ((PVar "snap") (PVar "s")) (EIf (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindConstructor")) (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindField"))) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "s") "syOwner")) (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "find") (ELam ((PVar "t")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "t") "syKind") (EVar "KindType")) (EBinOp "==" (EFieldAccess (EVar "t") "syName") (EVar "owner"))) (EBinOp "==" (EFieldAccess (EVar "t") "syModule") (EFieldAccess (EVar "s") "syModule"))))) (EApp (EVar "allSymbols") (EVar "snap")))) (ELam ((PVar "holder")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "implementations") (EVar "snap")) (EVar "holder"))) (ELam ((PVar "rows")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "find") (ELam ((PVar "i")) (EBinOp "&&" (EFieldAccess (EVar "i") "imDerived") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "i") "imInterface")))) (EListLit (ELit (LString "Debug")) (ELit (LString "Display")) (ELit (LString "Generic"))))))) (EVar "rows"))) (ELam ((PVar "shown")) (EApp (EVar "Some") (ETuple (EVar "s") (EVar "shown"))))))))))) (EVar "None")))
(DTypeSig false "checkCoverage" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "Unit"))))))))
(DFunDef false "checkCoverage" ((PVar "snap") (PVar "targets") (PVar "old") (PVar "new")) (EBlock (DoLet false false (PVar "coverage") (EApp (EVar "coverageOf") (EVar "snap"))) (DoLet false true (PVar "holds") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "text") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path")))) (DoExpr (EApp (EVar "not") (EBinOp "&&" (EApp (EVar "isEmpty") (EApp (EApp (EVar "wordOffsets") (EVar "old")) (EVar "text"))) (EApp (EVar "isEmpty") (EApp (EApp (EVar "wordOffsets") (EVar "new")) (EVar "text"))))))))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "filter") (EVar "holds")) (EFieldAccess (EVar "coverage") "cvUnparsed")) (EFieldAccess (EVar "coverage") "cvDependents")) (arm PWild ((GBool (EApp (EVar "not") (EFieldAccess (EVar "coverage") "cvWhole")))) (EApp (EApp (EApp (EVar "refuse") (ELit (LString "projectTooLarge"))) (ELit (LString "the project has more files than one call reads, so a use could be missed"))) (EListLit))) (arm (PTuple (PAs "paths" (PCons PWild PWild)) PWild) () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "unparsedFile"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "old"))) (ELit (LString "` or `"))) (EApp (EVar "$core.display") (EVar "new"))) (ELit (LString "` stands in a file that does not parse, so what it names there is not known")))) (EApp (EApp (EVar "map") (EVar "startOfFile")) (EVar "paths")))) (arm (PTuple PWild (PCons (PVar "dir") PWild)) ((GBool (EApp (EApp (EVar "any") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "syPublic"))) (EApp (EVar "symbolsAmong") (EVar "targets"))))) (EApp (EApp (EApp (EVar "refuse") (ELit (LString "usedByOtherProject"))) (EBinOp "++" (EBinOp "++" (ELit (LString "the project at ")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString " depends on this one, and its uses are not searched")))) (EListLit))) (arm PWild () (EMatch (EApp (EVar "ordered") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "unknownIdentifiers") (EVar "snap")) (EVar "new"))) (EVar "targets"))) (arm (PList) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PVar "sites") () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "unknownUse"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "what these identifiers mean is not known, and they may be uses of `")) (EApp (EVar "$core.display") (EVar "old"))) (ELit (LString "` or come to mean `"))) (EApp (EVar "$core.display") (EVar "new"))) (ELit (LString "`")))) (EVar "sites")))))))))
(DTypeSig false "unknownIdentifiers" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Target") (TyApp (TyCon "List") (TyCon "Site"))))))
(DFunDef false "unknownIdentifiers" ((PVar "snap") (PVar "new") (PCon "OfLocal" (PVar "key") (PVar "name"))) (EBinOp "++" (EApp (EApp (EVar "unaccounted") (EVar "snap")) (EApp (EApp (EVar "OfLocal") (EVar "key")) (EVar "name"))) (EApp (EApp (EVar "unaccounted") (EVar "snap")) (EApp (EApp (EVar "OfLocal") (EVar "key")) (EVar "new")))))
(DFunDef false "unknownIdentifiers" ((PVar "snap") (PVar "new") (PCon "OfSymbol" (PVar "s"))) (EBlock (DoLet false false (PVar "rowAt") (EApp (EVar "rowReader") (EVar "snap"))) (DoLet false true (PVar "wordAt") (ELam ((PCon "Site" (PVar "path") (PCon "Loc" PWild (PVar "line") (PVar "col") PWild (PVar "end")))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "stringSlice") (EVar "col")) (EVar "end"))) (EApp (EApp (EVar "rowAt") (EVar "path")) (EVar "line"))))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "unaccounted") (EVar "snap")) (EApp (EVar "OfSymbol") (EVar "s"))) (EApp (EApp (EVar "filter") (ELam ((PVar "site")) (EBinOp "==" (EApp (EVar "wordAt") (EVar "site")) (EApp (EVar "Some") (EVar "new"))))) (EApp (EVar "leftOver") (EVar "snap")))))))
(DTypeSig false "rowReader" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "rowReader" ((PVar "snap")) (EBlock (DoLet false false (PVar "rows") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "rowsOf") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "rows")) (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "found") (EApp (EVar "arrayFromList") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "lines")) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path"))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "found")) (EVar "rows"))) (DoExpr (EVar "found"))))))) (DoExpr (ELam ((PVar "path") (PVar "line")) (EApp (EApp (EVar "arrayGet") (EBinOp "-" (EVar "line") (ELit (LInt 1)))) (EApp (EVar "rowsOf") (EVar "path")))))))
(DTypeSig false "startOfFile" (TyFun (TyCon "String") (TyCon "Site")))
(DFunDef false "startOfFile" ((PVar "path")) (EApp (EApp (EVar "Site") (EVar "path")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 1))) (ELit (LInt 0)))))
(DTypeSig false "spaceOf" (TyFun (TyCon "SymbolKind") (TyCon "Int")))
(DFunDef false "spaceOf" ((PCon "KindValue")) (ELit (LInt 0)))
(DFunDef false "spaceOf" ((PCon "KindMethod")) (ELit (LInt 0)))
(DFunDef false "spaceOf" ((PCon "KindType")) (ELit (LInt 1)))
(DFunDef false "spaceOf" ((PCon "KindInterface")) (ELit (LInt 1)))
(DFunDef false "spaceOf" ((PCon "KindConstructor")) (ELit (LInt 2)))
(DFunDef false "spaceOf" ((PCon "KindEffect")) (ELit (LInt 3)))
(DFunDef false "spaceOf" ((PCon "KindField")) (ELit (LInt 4)))
(DTypeSig false "namespaceOf" (TyFun (TyCon "SymbolKind") (TyCon "String")))
(DFunDef false "namespaceOf" ((PCon "KindType")) (EVar "nsTy"))
(DFunDef false "namespaceOf" ((PCon "KindInterface")) (EVar "nsTy"))
(DFunDef false "namespaceOf" ((PCon "KindConstructor")) (EVar "nsCtor"))
(DFunDef false "namespaceOf" ((PCon "KindEffect")) (EVar "nsEffect"))
(DFunDef false "namespaceOf" ((PCon "KindField")) (EVar "nsField"))
(DFunDef false "namespaceOf" (PWild) (ELit (LString "")))
(DTypeSig false "checkClash" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "Unit"))))))
(DFunDef false "checkClash" ((PVar "snap") (PVar "targets") (PVar "new")) (EBlock (DoLet false false (PVar "symbols") (EApp (EVar "symbolsAmong") (EVar "targets"))) (DoLet false false (PVar "taken") (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EBinOp "==" (EFieldAccess (EVar "s") "syName") (EVar "new")))) (EApp (EVar "allSymbols") (EVar "snap")))) (DoLet false true (PVar "clashes") (ELam ((PVar "s")) (EApp (EApp (EVar "filter") (ELam ((PVar "t")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "t") "syModule") (EFieldAccess (EVar "s") "syModule")) (EBinOp "==" (EApp (EVar "spaceOf") (EFieldAccess (EVar "t") "syKind")) (EApp (EVar "spaceOf") (EFieldAccess (EVar "s") "syKind")))) (EBinOp "||" (EBinOp "/=" (EFieldAccess (EVar "s") "syKind") (EVar "KindField")) (EBinOp "==" (EFieldAccess (EVar "t") "syOwner") (EFieldAccess (EVar "s") "syOwner")))))) (EVar "taken")))) (DoLet false true (PVar "reserved") (ELam ((PVar "s")) (EApp (EApp (EVar "filter") (ELam ((PVar "t")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "t") "syModule") (ELit (LString "core"))) (EBinOp "==" (EFieldAccess (EVar "t") "syKind") (EFieldAccess (EVar "s") "syKind"))) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindConstructor")) (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindInterface")))))) (EVar "taken")))) (DoLet false true (PVar "isBuiltin") (ELam ((PVar "s")) (EApp (EApp (EVar "isBuiltinName") (EApp (EVar "namespaceOf") (EFieldAccess (EVar "s") "syKind"))) (EVar "new")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "flatMap") (EVar "clashes")) (EVar "symbols")) (EApp (EApp (EVar "flatMap") (EVar "reserved")) (EVar "symbols"))) (arm PWild ((GBool (EApp (EApp (EVar "any") (EVar "isBuiltin")) (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EBinOp "/=" (EFieldAccess (EVar "s") "syKind") (EVar "KindField")))) (EVar "symbols"))))) (EApp (EApp (EApp (EVar "refuse") (ELit (LString "clash"))) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "new"))) (ELit (LString "` is a name of the language itself, which a module cannot declare")))) (EListLit))) (arm (PTuple (PCons (PVar "t") PWild) PWild) () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "clash"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "t") "syModule"))) (ELit (LString "` already declares the "))) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EFieldAccess (EVar "t") "syKind")))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EVar "new"))) (ELit (LString "`")))) (EApp (EVar "toList") (EApp (EApp (EVar "siteOf") (EVar "snap")) (EVar "t"))))) (arm (PTuple PWild (PCons (PVar "t") PWild)) () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "clash"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the prelude declares the ")) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EFieldAccess (EVar "t") "syKind")))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EVar "new"))) (ELit (LString "`, and a module cannot declare it again")))) (EApp (EVar "toList") (EApp (EApp (EVar "siteOf") (EVar "snap")) (EVar "t"))))) (arm PWild () (EApp (EVar "Ok") (ELit LUnit)))))))
(DTypeSig false "checkAliases" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "Unit"))))))
(DFunDef false "checkAliases" ((PVar "snap") (PVar "targets") (PVar "new")) (EBlock (DoLet false false (PVar "rowAt") (EApp (EVar "rowReader") (EVar "snap"))) (DoLet false true (PVar "textAfter") (ELam ((PCon "Site" (PVar "path") (PCon "Loc" PWild (PVar "line") PWild PWild (PVar "end")))) (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "end")) (EApp (EVar "stringLength") (EVar "row"))) (EVar "row")))) (EApp (EApp (EVar "rowAt") (EVar "path")) (EVar "line"))))) (DoLet false true (PVar "isAlias") (ELam ((PVar "site")) (EMatch (EApp (EVar "textAfter") (EVar "site")) (arm (PCon "Some" (PVar "rest")) () (EBinOp "==" (EApp (EApp (EVar "take") (ELit (LInt 1))) (EApp (EApp (EVar "wordOffsets") (EBinOp "++" (EBinOp "++" (ELit (LString "as ")) (EApp (EVar "$core.display") (EVar "new"))) (ELit (LString "")))) (EApp (EVar "trim") (EVar "rest")))) (EListLit (ELit (LInt 0))))) (arm (PCon "None") () (EVar "False"))))) (DoLet false false (PVar "imports") (EApp (EApp (EVar "flatMap") (ELam ((PVar "t")) (EFieldAccess (EApp (EApp (EApp (EVar "references") (EVar "snap")) (EVar "False")) (EVar "t")) "rfImports"))) (EVar "targets"))) (DoExpr (EMatch (EApp (EApp (EVar "filter") (EVar "isAlias")) (EVar "imports")) (arm (PList) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PVar "sites") () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "clash"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "an import gives it the name `")) (EApp (EVar "$core.display") (EVar "new"))) (ELit (LString "` already; take the `as "))) (EApp (EVar "$core.display") (EVar "new"))) (ELit (LString "` away first")))) (EVar "sites")))))))
(DTypeSig false "checkFields" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyApp (TyCon "List") (TyCon "Site")))))))
(DFunDef false "checkFields" ((PVar "snap") (PVar "targets") (PVar "new")) (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindField")))) (EApp (EVar "symbolsAmong") (EVar "targets"))) (arm (PList) () (EApp (EVar "Ok") (EListLit))) (arm (PCons (PVar "s") PWild) () (EBlock (DoLet false true (PVar "others") (ELam ((PVar "name")) (EBinOp "|>" (EApp (EApp (EVar "filter") (ELam ((PVar "t")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "t") "syKind") (EVar "KindField")) (EBinOp "==" (EFieldAccess (EVar "t") "syName") (EVar "name"))) (EBinOp "/=" (EFieldAccess (EVar "t") "syOrdinal") (EFieldAccess (EVar "s") "syOrdinal"))))) (EApp (EVar "allSymbols") (EVar "snap"))) (EApp (EApp (EVar "reachedWith") (EVar "snap")) (EVar "s"))))) (DoLet false false (PVar "sites") (EApp (EVar "filterMap") (EApp (EVar "siteOf") (EVar "snap")))) (DoLet false false (PVar "found") (EApp (EApp (EApp (EVar "references") (EVar "snap")) (EVar "False")) (EApp (EVar "OfSymbol") (EVar "s")))) (DoExpr (EIf (EBinOp "==" (EVar "new") (EVar "refField")) (EApp (EApp (EApp (EVar "refuse") (ELit (LString "undecidedField"))) (EBinOp "++" (EBinOp "++" (ELit (LString "`.")) (EApp (EVar "$core.display") (EVar "refField"))) (ELit (LString "` also reads a `Ref`, so a use of the renamed field would mean that one wherever the record's type is not written")))) (EApp (EApp (EVar "filter") (EApp (EVar "followsDot") (EVar "snap"))) (EFieldAccess (EVar "found") "rfSites"))) (EMatch (EApp (EVar "others") (EVar "new")) (arm (PList) () (EApp (EVar "Ok") (EFieldAccess (EVar "found") "rfPossible"))) (arm (PVar "ts") () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "undecidedField"))) (EBinOp "++" (EBinOp "++" (ELit (LString "a file that reaches this record reaches another field `")) (EApp (EVar "$core.display") (EVar "new"))) (ELit (LString "`, and which one a use reads would depend on the record's type")))) (EApp (EVar "sites") (EVar "ts")))))))))))
(DTypeSig false "editsOf" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyApp (TyCon "List") (TyCon "FileEdit")))))))))
(DFunDef false "editsOf" ((PVar "snap") (PVar "targets") (PVar "old") (PVar "new") (PVar "read")) (EBlock (DoLet false false (PVar "found") (EApp (EApp (EVar "map") (EApp (EApp (EVar "references") (EVar "snap")) (EVar "True"))) (EVar "targets"))) (DoLet false false (PVar "unplaced") (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "rfUnplaced"))) (EVar "found"))) (DoLet false false (PVar "byFile") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PAs "site" (PCon "Site" (PVar "path") PWild))) (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EBinOp "::" (EVar "site") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "byFile"))))) (EVar "byFile")))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EBinOp "++" (EFieldAccess (EVar "r") "rfSites") (EFieldAccess (EVar "r") "rfImports")))) (EVar "found")) (EVar "read")))) (DoLet false false (PVar "isField") (EApp (EApp (EVar "any") (ELam ((PVar "t")) (EBinOp "==" (EApp (EVar "kindOf") (EVar "t")) (EApp (EVar "Some") (EVar "KindField"))))) (EVar "targets"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "unplaced"))) (EApp (EApp (EApp (EVar "refuse") (ELit (LString "unplacedUse"))) (EBinOp "++" (EBinOp "++" (ELit (LString "uses of `")) (EApp (EVar "$core.display") (EVar "old"))) (ELit (LString "` in these declarations cannot be told from another name there")))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "unplaced"))) (EIf (EBinOp "==" (EApp (EVar "H.size") (EVar "byFile")) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "refuse") (ELit (LString "unplacedUse"))) (EBinOp "++" (EBinOp "++" (ELit (LString "the place where `")) (EApp (EVar "$core.display") (EVar "old"))) (ELit (LString "` is bound is not known")))) (EListLit)) (EApp (EApp (EVar "traverseResult") (ELam ((PVar "path")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fileEdits") (EVar "snap")) (EVar "isField")) (EVar "old")) (EVar "new")) (EVar "path")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "byFile")))))) (EApp (EVar "sort") (EApp (EVar "H.keys") (EVar "byFile")))))))))
(DTypeSig false "traverseResult" (TyFun (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyVar "b"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyApp (TyCon "List") (TyVar "b"))))))
(DFunDef false "traverseResult" (PWild (PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "traverseResult" ((PVar "f") (PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "f") (EVar "x"))) (ELam ((PVar "y")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverseResult") (EVar "f")) (EVar "xs"))) (ELam ((PVar "ys")) (EApp (EVar "Ok") (EBinOp "::" (EVar "y") (EVar "ys"))))))))
(DTypeSig false "fileEdits" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "FileEdit")))))))))
(DFunDef false "fileEdits" ((PVar "snap") (PVar "isField") (PVar "old") (PVar "new") (PVar "path") (PVar "sites")) (EBlock (DoLet false false (PVar "text") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path")))) (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "text"))) (DoLet false false (PVar "written") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "startKey") (EFieldAccess (EVar "t") "tkLoc"))) (EFieldAccess (EVar "t") "tkText")) (EVar "written")))) (EApp (EVar "codeTokens") (EVar "text")))) (DoLet false false (PVar "puns") (EApp (EApp (EApp (EVar "punPlaces") (EVar "snap")) (EVar "path")) (EVar "old"))) (DoLet false true (PVar "part") (ELam ((PCon "Site" PWild (PAs "loc" (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EVar "sl")) (EVar "sc"))) (ELam ((PVar "from")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EVar "el")) (EVar "ec"))) (ELam ((PVar "to")) (EApp (EVar "Some") (ETuple (EVar "from") (EVar "to") (EApp (EApp (EApp (EApp (EApp (EVar "replacementAt") (EVar "isField")) (EVar "puns")) (EVar "old")) (EVar "new")) (EVar "loc")))))))))) (DoLet false true (PVar "known") (ELam ((PCon "Site" PWild (PVar "loc"))) (EApp (EApp (EVar "hmGet") (EApp (EVar "startKey") (EVar "loc"))) (EVar "written")))) (DoExpr (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EApp (EVar "isNone") (EApp (EVar "known") (EVar "s"))))) (EVar "sites")) (arm (PList) () (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EBinOp "==" (EApp (EVar "known") (EVar "s")) (EApp (EVar "Some") (EVar "old"))))) (EVar "sites"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "editFile") (EVar "path")) (EVar "text")) (EApp (EVar "unique") (EApp (EApp (EVar "filterMap") (EVar "part")) (EVar "own")))) (arm (PCon "Ok" (PVar "edit")) () (EApp (EVar "Ok") (EVar "edit"))) (arm (PCon "Err" PWild) () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "unplacedUse"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the uses of `")) (EApp (EVar "$core.display") (EVar "old"))) (ELit (LString "` in "))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " overlap")))) (EVar "sites"))))))) (arm (PVar "lost") () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "unplacedUse"))) (EBinOp "++" (EBinOp "++" (ELit (LString "a use of `")) (EApp (EVar "$core.display") (EVar "old"))) (ELit (LString "` is not at a word of its own")))) (EVar "lost")))))))
(DTypeSig false "startKey" (TyFun (TyCon "Loc") (TyCon "String")))
(DFunDef false "startKey" ((PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString ""))))
(DTypeSig false "replacementAt" (TyFun (TyCon "Bool") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "String")))))))
(DFunDef false "replacementAt" ((PVar "isField") (PVar "puns") (PVar "old") (PVar "new") (PVar "loc")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EApp (EVar "startKey") (EVar "loc"))) (EVar "puns"))) (EVar "new") (EIf (EVar "isField") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "new"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "old"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "old"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "new"))) (ELit (LString ""))))))
(DTypeSig false "punPlaces" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "punPlaces" ((PVar "snap") (PVar "path") (PVar "old")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "u")) (EMatch (EFieldAccess (EVar "u") "luAt") (arm (PCon "Some" (PVar "loc")) () (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "startKey") (EVar "loc"))) (ELit LUnit)) (EVar "table"))) (arm (PCon "None") () (ELit LUnit))))) (EApp (EApp (EApp (EVar "looseUsesNamed") (EApp (EVar "packedIndexOf") (EVar "snap"))) (EVar "path")) (EVar "old")))) (DoExpr (EVar "table"))))
(DData Private "Occurrence" () ((variant "Occurrence" (ConPos (TyCon "Loc") (TyCon "String")))) ())
(DData Private "Renaming" () ((variant "Renaming" (ConNamed (field "reNames" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "reOld" (TyCon "String")) (field "reNew" (TyCon "String")) (field "reIsField" (TyCon "Bool")) (field "reByUse" (TyCon "Bool")) (field "reEdited" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "reTargets" (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyCon "Unit"))) (field "reOwners" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "reFiles" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "FileEdit")))))) ())
(DTypeSig false "renamingOf" (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyCon "Renaming"))))))
(DFunDef false "renamingOf" ((PVar "targets") (PTuple (PVar "old") (PVar "new")) (PVar "byUse") (PVar "edits")) (EBlock (DoLet false false (PVar "names") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "owners") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "files") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "edited") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "ordinals") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "s") "syOrdinal")) (ELit LUnit)) (EVar "ordinals")))) (EApp (EVar "symbolsAmong") (EVar "targets")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "e")) (EApp (EApp (EVar "each") (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "siteText") (EApp (EApp (EVar "Site") (EFieldAccess (EVar "e") "fePath")) (EFieldAccess (EVar "t") "teAt")))) (ELit LUnit)) (EVar "edited")))) (EFieldAccess (EVar "e") "feEdits")))) (EVar "edits"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "keyOf") (EVar "t"))) (EApp (EApp (EVar "renamedKey") (EVar "new")) (EApp (EVar "keyOf") (EVar "t")))) (EVar "names")))) (EVar "targets"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "s")) (EIf (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindType")) (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindInterface"))) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "s") "syModule")) (ELit LUnit)) (EVar "owners")) (ELit LUnit)))) (EApp (EVar "symbolsAmong") (EVar "targets")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "e")) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "e") "fePath")) (EVar "e")) (EVar "files")))) (EVar "edits"))) (DoExpr (ERecordCreate "Renaming" ((fa "reNames" (EVar "names")) (fa "reOld" (EVar "old")) (fa "reNew" (EVar "new")) (fa "reIsField" (EApp (EApp (EVar "any") (ELam ((PVar "t")) (EBinOp "==" (EApp (EVar "kindOf") (EVar "t")) (EApp (EVar "Some") (EVar "KindField"))))) (EVar "targets"))) (fa "reByUse" (EVar "byUse")) (fa "reEdited" (EVar "edited")) (fa "reTargets" (EVar "ordinals")) (fa "reOwners" (EVar "owners")) (fa "reFiles" (EVar "files")))))))
(DTypeSig false "renamedKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "renamedKey" ((PVar "new") (PVar "key")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\t"))) (EVar "key")) (arm (PCons (PVar "mid") (PCons (PVar "ns") (PCons PWild (PVar "rest")))) () (EApp (EApp (EVar "join") (ELit (LString "\t"))) (EBinOp "::" (EVar "mid") (EBinOp "::" (EVar "ns") (EBinOp "::" (EVar "new") (EVar "rest")))))) (arm PWild () (EVar "key"))))
(DTypeSig false "keyAfter" (TyFun (TyCon "Renaming") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "keyAfter" ((PVar "r") (PVar "path") (PVar "at") (PVar "key")) (EBlock (DoLet false false (PVar "isOldField") (EBinOp "&&" (EFieldAccess (EVar "r") "reIsField") (EApp (EApp (EVar "endsWith") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\t")) (EApp (EVar "$core.display") (EVar "nsField"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "reOld"))) (ELit (LString "")))) (EVar "key")))) (DoLet false false (PVar "isEdited") (EMatch (EVar "at") (arm (PCon "Some" (PVar "loc")) () (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EApp (EVar "siteText") (EApp (EApp (EVar "Site") (EVar "path")) (EVar "loc")))) (EFieldAccess (EVar "r") "reEdited")))) (arm (PCon "None") () (EVar "False")))) (DoExpr (EIf (EBinOp "&&" (EFieldAccess (EVar "r") "reByUse") (EVar "isOldField")) (EApp (EApp (EVar "filed") (EVar "r")) (EIf (EVar "isEdited") (EApp (EApp (EVar "renamedKey") (EFieldAccess (EVar "r") "reNew")) (EVar "key")) (EVar "key"))) (EMatch (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "r") "reNames")) (arm (PCon "Some" (PVar "renamed")) () (EVar "renamed")) (arm (PCon "None") () (EIf (EBinOp "&&" (EVar "isOldField") (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "r") "reFiles")))) (EApp (EApp (EVar "renamedKey") (EFieldAccess (EVar "r") "reNew")) (EVar "key")) (EVar "key"))))))))
(DTypeSig false "filed" (TyFun (TyCon "Renaming") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "filed" ((PVar "r") (PVar "key")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\t"))) (EVar "key")) (arm (PList PWild (PVar "ns") (PVar "name")) ((GBool (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "r") "reByUse") (EBinOp "==" (EVar "ns") (EVar "nsField"))) (EBinOp "||" (EBinOp "==" (EVar "name") (EFieldAccess (EVar "r") "reOld")) (EBinOp "==" (EVar "name") (EFieldAccess (EVar "r") "reNew")))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "?ext\t")) (EApp (EVar "$core.display") (EVar "ns"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (arm PWild () (EVar "key"))))
(DTypeSig false "verified" (TyFun (TyCon "String") (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "Unit"))))))))))
(DFunDef false "verified" ((PVar "stdlibDir") (PVar "snap") (PVar "targets") (PVar "names") (PVar "byUse") (PVar "edits")) (EBlock (DoLet false false (PVar "texts") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "e")) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "e") "fePath")) (EFieldAccess (EVar "e") "feAfter")) (EVar "texts")))) (EVar "edits"))) (DoLet false false (PVar "after") (EApp (EApp (EApp (EVar "withTexts") (EVar "stdlibDir")) (EVar "texts")) (EVar "snap"))) (DoLet false false (PVar "r") (EApp (EApp (EApp (EApp (EVar "renamingOf") (EVar "targets")) (EVar "names")) (EVar "byUse")) (EVar "edits"))) (DoLet false false (PVar "before") (EFieldAccess (EApp (EVar "coverageOf") (EVar "snap")) "cvUnparsed")) (DoLet false false (PVar "broken") (EApp (EApp (EVar "filter") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "path")))) (EVar "before"))))) (EFieldAccess (EApp (EVar "coverageOf") (EVar "after")) "cvUnparsed"))) (DoExpr (EMatch (EVar "broken") (arm (PList) ((GBool (EBinOp "/=" (EApp (EVar "length") (EApp (EVar "leftOver") (EVar "after"))) (EApp (EVar "length") (EApp (EVar "leftOver") (EVar "snap")))))) (EApp (EApp (EApp (EVar "refuse") (ELit (LString "changesMeaning"))) (ELit (LString "in the renamed source, identifiers on these lines would have no meaning or more than one"))) (EApp (EApp (EVar "linesBeyond") (EApp (EVar "leftOver") (EVar "snap"))) (EApp (EVar "leftOver") (EVar "after"))))) (arm (PList) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sameOccurrences") (EVar "snap")) (EVar "after")) (EVar "r"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sameLooseUses") (EVar "snap")) (EVar "after")) (EVar "r"))) (ELam (PWild) (EApp (EApp (EApp (EVar "sameDeclarations") (EVar "snap")) (EVar "after")) (EVar "r"))))))) (arm (PVar "paths") () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "wouldNotParse"))) (ELit (LString "the renamed source would not parse"))) (EApp (EApp (EVar "map") (EVar "startOfFile")) (EVar "paths"))))))))
(DTypeSig false "linesBeyond" (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyCon "List") (TyCon "Site")))))
(DFunDef false "linesBeyond" ((PVar "before") (PVar "now")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "keyAt") (ELam ((PCon "Site" (PVar "path") (PVar "loc"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "lineOf") (EVar "loc"))))) (ELit (LString ""))))) (DoLet false true (PVar "tally") (ELam ((PVar "n")) (ELam ((PVar "site")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "keyAt") (EVar "site"))) (EBinOp "+" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "hmGet") (EApp (EVar "keyAt") (EVar "site"))) (EVar "table"))) (EVar "n"))) (EVar "table"))))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "tally") (EUnOp "-" (ELit (LInt 1))))) (EVar "before"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "tally") (ELit (LInt 1)))) (EVar "now"))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PAs "site" (PCon "Site" (PVar "path") (PVar "loc")))) (EIf (EBinOp ">" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "hmGet") (EApp (EVar "keyAt") (EVar "site"))) (EVar "table"))) (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EVar "Site") (EVar "path")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EApp (EVar "lineOf") (EVar "loc"))) (ELit (LInt 0))) (EApp (EVar "lineOf") (EVar "loc"))) (ELit (LInt 0))))) (EVar "None")))) (EVar "now")))))
(DTypeAlias false "Lines" () (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "TextEdit"))))
(DTypeSig false "linesOf" (TyFun (TyCon "FileEdit") (TyCon "Lines")))
(DFunDef false "linesOf" ((PVar "edit")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "e")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "lineOf") (EFieldAccess (EVar "e") "teAt"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "line")) (EBinOp "::" (EVar "e") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "line")) (EVar "table"))))) (EVar "table")))))) (EFieldAccess (EVar "edit") "feEdits"))) (DoExpr (EVar "table"))))
(DTypeSig false "lineOf" (TyFun (TyCon "Loc") (TyCon "Int")))
(DFunDef false "lineOf" ((PCon "Loc" PWild (PVar "line") PWild PWild PWild)) (EVar "line"))
(DTypeSig false "colAfter" (TyFun (TyCon "Lines") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "colAfter" ((PVar "rows") (PVar "line") (PVar "col")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EVar "filter") (ELam ((PVar "e")) (EBlock (DoLet false false (PCon "Loc" PWild PWild PWild PWild (PVar "end")) (EFieldAccess (EVar "e") "teAt")) (DoExpr (EBinOp "<=" (EVar "end") (EVar "col")))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "line")) (EVar "rows"))))) (DoExpr (EBinOp "+" (EVar "col") (EApp (EVar "sum") (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EBinOp "-" (EApp (EVar "stringLength") (EFieldAccess (EVar "e") "teNew")) (EBinOp "-" (EFieldAccess (EVar "e") "teTo") (EFieldAccess (EVar "e") "teFrom"))))) (EVar "before")))))))
(DTypeSig false "placeAfter" (TyFun (TyCon "Renaming") (TyFun (TyCon "Lines") (TyFun (TyCon "Loc") (TyCon "Loc")))))
(DFunDef false "placeAfter" ((PVar "r") (PVar "rows") (PAs "loc" (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")))) (EMatch (EApp (EApp (EVar "editAt") (EVar "rows")) (EVar "loc")) (arm (PCon "Some" (PVar "e")) () (EBlock (DoLet false false (PVar "word") (EIf (EBinOp "&&" (EFieldAccess (EVar "r") "reIsField") (EBinOp "/=" (EFieldAccess (EVar "e") "teNew") (EFieldAccess (EVar "r") "reNew"))) (EFieldAccess (EVar "r") "reOld") (EFieldAccess (EVar "r") "reNew"))) (DoLet false false (PVar "end") (EBinOp "+" (EApp (EApp (EApp (EVar "colAfter") (EVar "rows")) (EVar "sl")) (EVar "sc")) (EApp (EVar "stringLength") (EFieldAccess (EVar "e") "teNew")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "sl")) (EBinOp "-" (EVar "end") (EApp (EVar "stringLength") (EVar "word")))) (EVar "sl")) (EVar "end"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "sl")) (EApp (EApp (EApp (EVar "colAfter") (EVar "rows")) (EVar "sl")) (EVar "sc"))) (EVar "el")) (EApp (EApp (EApp (EVar "colAfter") (EVar "rows")) (EVar "el")) (EVar "ec"))))))
(DTypeSig false "editAt" (TyFun (TyCon "Lines") (TyFun (TyCon "Loc") (TyApp (TyCon "Option") (TyCon "TextEdit")))))
(DFunDef false "editAt" ((PVar "rows") (PVar "loc")) (EApp (EApp (EVar "find") (ELam ((PVar "e")) (EBinOp "==" (EApp (EVar "startKey") (EFieldAccess (EVar "e") "teAt")) (EApp (EVar "startKey") (EVar "loc"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EApp (EVar "lineOf") (EVar "loc"))) (EVar "rows")))))
(DTypeSig false "spanKey" (TyFun (TyCon "Loc") (TyCon "String")))
(DFunDef false "spanKey" ((PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sl"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "sc"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "el"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "ec"))) (ELit (LString ""))))
(DTypeSig false "sameOccurrences" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Renaming") (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "Unit"))))))
(DFunDef false "sameOccurrences" ((PVar "snap") (PVar "after") (PVar "r")) (EBlock (DoLet false false (PVar "before") (EApp (EVar "packedTexts") (EApp (EVar "packedIndexOf") (EVar "snap")))) (DoLet false false (PVar "now") (EApp (EVar "packedTexts") (EApp (EVar "packedIndexOf") (EVar "after")))) (DoLet false false (PVar "numbers") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "n") (PVar "text"))) (EApp (EApp (EApp (EVar "hmSet") (EVar "text")) (EVar "n")) (EVar "numbers")))) (EApp (EVar "indexed") (EApp (EVar "toList") (EVar "now"))))) (DoLet false false (PVar "same") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (ELam ((PVar "key")) (EApp (EApp (EVar "optionOr") (EUnOp "-" (ELit (LInt 1)))) (EApp (EApp (EVar "hmGet") (EVar "key")) (EVar "numbers"))))) (EApp (EVar "toList") (EVar "before"))))) (DoLet false true (PVar "agree") (ELam ((PCon "TokenRow" (PVar "a") (PVar "i"))) (ELam ((PCon "TokenRow" (PVar "b") (PVar "j"))) (EBinOp "&&" (EBinOp "==" (EVar "a") (EVar "b")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "same")) (EVar "j")))))) (DoLet false true (PVar "check") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "xs") (EApp (EApp (EVar "tokenRowsIn") (EApp (EVar "packedIndexOf") (EVar "snap"))) (EVar "path"))) (DoLet false false (PVar "ys") (EApp (EApp (EVar "tokenRowsIn") (EApp (EVar "packedIndexOf") (EVar "after"))) (EVar "path"))) (DoExpr (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "r") "reFiles")) (arm (PCon "None") ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EVar "length") (EVar "xs")) (EApp (EVar "length") (EVar "ys"))) (EApp (EApp (EVar "all") (ELam ((PTuple (PVar "x") (PVar "y"))) (EApp (EApp (EVar "agree") (EVar "x")) (EVar "y")))) (EApp (EApp (EVar "zip") (EVar "xs")) (EVar "ys")))))) (EApp (EVar "Ok") (ELit LUnit))) (arm (PVar "edit") () (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "optionOrElse") (EVar "hmNew")) (EApp (EApp (EVar "map") (EVar "linesOf")) (EVar "edit")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "sameRows") (ETuple (EVar "snap") (EVar "after"))) (EVar "r")) (EVar "path")) (EVar "rows")) (EApp (EApp (EVar "map") (ELam ((PCon "TokenRow" (PVar "loc") (PVar "k"))) (EApp (EApp (EVar "Occurrence") (EVar "loc")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "before"))))) (EVar "xs"))) (EApp (EApp (EVar "map") (ELam ((PCon "TokenRow" (PVar "loc") (PVar "k"))) (EApp (EApp (EVar "Occurrence") (EVar "loc")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "now"))))) (EVar "ys"))))))))))) (DoExpr (EApp (EApp (EVar "firstRefusal") (EVar "check")) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scPath"))) (EApp (EVar "projectSources") (EVar "snap")))))))
(DTypeSig false "firstRefusal" (TyFun (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "Unit")))))
(DFunDef false "firstRefusal" (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "firstRefusal" ((PVar "check") (PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "check") (EVar "x"))) (ELam (PWild) (EApp (EApp (EVar "firstRefusal") (EVar "check")) (EVar "xs")))))
(DTypeSig false "labelsOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Renaming") (TyFun (TyCon "String") (TyFun (TyCon "Lines") (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "LooseUse"))))))))
(DFunDef false "labelsOf" ((PVar "snap") (PVar "r") (PVar "path") (PVar "rows")) (EBlock (DoLet false false (PVar "label") (EIf (EFieldAccess (EVar "r") "reIsField") (EFieldAccess (EVar "r") "reNew") (EFieldAccess (EVar "r") "reOld"))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PVar "u")) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "u") "luAt")) (ELam ((PVar "loc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "editAt") (EVar "rows")) (EVar "loc"))) (ELam ((PVar "edit")) (ELet false (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild) (EFieldAccess (EVar "edit") "teAt") (ELet false (PVar "start") (EApp (EApp (EApp (EVar "colAfter") (EVar "rows")) (EVar "line")) (EVar "col")) (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "line")) (EVar "start")) (EVar "line")) (EBinOp "+" (EVar "start") (EApp (EVar "stringLength") (EVar "label")))) (EVar "u"))))))))))) (EApp (EApp (EApp (EVar "looseUsesNamed") (EApp (EVar "packedIndexOf") (EVar "snap"))) (EVar "path")) (EFieldAccess (EVar "r") "reOld"))))))
(DTypeSig false "sameRows" (TyFun (TyTuple (TyCon "Snapshot") (TyCon "Snapshot")) (TyFun (TyCon "Renaming") (TyFun (TyCon "String") (TyFun (TyCon "Lines") (TyFun (TyApp (TyCon "List") (TyCon "Occurrence")) (TyFun (TyApp (TyCon "List") (TyCon "Occurrence")) (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "Unit")))))))))
(DFunDef false "sameRows" ((PTuple (PVar "snap") (PVar "after")) (PVar "r") (PVar "path") (PVar "rows") (PVar "before") (PVar "now")) (EBlock (DoLet false false (PVar "held") (EApp (EVar "byPlace") (EApp (EApp (EVar "map") (ELam ((PCon "Occurrence" (PVar "loc") (PVar "key"))) (ETuple (EApp (EVar "spanKey") (EVar "loc")) (EApp (EApp (EVar "filed") (EVar "r")) (EVar "key"))))) (EVar "now")))) (DoLet false false (PVar "labels") (EApp (EVar "byPlace") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "loc") (PVar "u"))) (ETuple (EApp (EVar "spanKey") (EVar "loc")) (EApp (EApp (EVar "filed") (EVar "r")) (EApp (EApp (EApp (EApp (EVar "keyAfter") (EVar "r")) (EVar "path")) (EFieldAccess (EVar "u") "luAt")) (EFieldAccess (EVar "u") "luKey")))))) (EApp (EApp (EApp (EApp (EVar "labelsOf") (EVar "snap")) (EVar "r")) (EVar "path")) (EVar "rows"))))) (DoLet false false (PVar "moved") (EApp (EApp (EVar "map") (ELam ((PCon "Occurrence" (PVar "loc") (PVar "key"))) (ETuple (EVar "loc") (EApp (EVar "spanKey") (EApp (EApp (EApp (EVar "placeAfter") (EVar "r")) (EVar "rows")) (EVar "loc"))) (EVar "key") (EApp (EApp (EVar "filed") (EVar "r")) (EApp (EApp (EApp (EApp (EVar "keyAfter") (EVar "r")) (EVar "path")) (EApp (EVar "Some") (EVar "loc"))) (EVar "key")))))) (EVar "before"))) (DoLet false false (PVar "wanted") (EApp (EVar "byPlace") (EApp (EApp (EVar "map") (ELam ((PTuple PWild (PVar "at") PWild (PVar "key"))) (ETuple (EVar "at") (EVar "key")))) (EVar "moved")))) (DoLet false true (PVar "has") (ELam ((PVar "table")) (ELam ((PVar "at")) (ELam ((PVar "key")) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "key")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "at")) (EVar "table")))))))) (DoLet false false (PVar "lost") (EApp (EApp (EVar "find") (ELam ((PTuple PWild (PVar "at") PWild (PVar "key"))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "has") (EVar "held")) (EVar "at")) (EVar "key"))))) (EVar "moved"))) (DoLet false true (PVar "isNewcomer") (ELam ((PCon "Occurrence" (PVar "loc") (PVar "key"))) (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EApp (EVar "has") (EVar "wanted")) (EApp (EVar "spanKey") (EVar "loc"))) (EApp (EApp (EVar "filed") (EVar "r")) (EVar "key"))) (EApp (EApp (EApp (EVar "has") (EVar "labels")) (EApp (EVar "spanKey") (EVar "loc"))) (EApp (EApp (EVar "filed") (EVar "r")) (EVar "key"))))))) (DoExpr (EMatch (ETuple (EVar "lost") (EApp (EApp (EVar "find") (EVar "isNewcomer")) (EVar "now"))) (arm (PTuple (PCon "Some" (PTuple (PVar "loc") (PVar "at") (PVar "was") (PVar "key"))) PWild) () (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "captured") (ETuple (EVar "snap") (EVar "after"))) (EVar "r")) (EApp (EApp (EVar "Site") (EVar "path")) (EVar "loc"))) (EVar "was")) (EVar "key")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "at")) (EVar "held")))))) (arm (PTuple PWild (PCon "Some" (PCon "Occurrence" (PVar "loc") (PVar "key")))) () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "changesMeaning"))) (EBinOp "++" (EBinOp "++" (ELit (LString "in the renamed source, this line would name ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "keyText") (EVar "after")) (EVar "key")))) (ELit (LString ", which it does not now")))) (EListLit (EApp (EApp (EVar "Site") (EVar "path")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EApp (EVar "lineOf") (EVar "loc"))) (ELit (LInt 0))) (EApp (EVar "lineOf") (EVar "loc"))) (ELit (LInt 0))))))) (arm PWild () (EApp (EVar "Ok") (ELit LUnit)))))))
(DTypeSig false "byPlace" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "byPlace" ((PVar "pairs")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "at") (PVar "key"))) (EApp (EApp (EApp (EVar "hmSet") (EVar "at")) (EBinOp "::" (EVar "key") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "at")) (EVar "table"))))) (EVar "table")))) (EVar "pairs"))) (DoExpr (EVar "table"))))
(DTypeSig false "captured" (TyFun (TyTuple (TyCon "Snapshot") (TyCon "Snapshot")) (TyFun (TyCon "Renaming") (TyFun (TyCon "Site") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Refusal"))))))))
(DFunDef false "captured" ((PTuple (PVar "snap") (PVar "after")) (PVar "r") (PVar "site") (PVar "was") (PVar "wanted") (PVar "now")) (EBlock (DoLet false false (PVar "others") (EApp (EVar "unique") (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "wanted")))) (EVar "now")))) (DoLet false false (PVar "instead") (EMatch (EVar "others") (arm (PList) () (ELit (LString "nothing"))) (arm (PVar "keys") () (EApp (EApp (EVar "join") (ELit (LString " or "))) (EApp (EApp (EVar "map") (EApp (EVar "keyText") (EVar "after"))) (EVar "keys")))))) (DoLet false true (PVar "isRenamed") (ELam ((PVar "key")) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "key")))) (EApp (EVar "H.values") (EFieldAccess (EVar "r") "reNames"))))) (DoLet false false (PVar "why") (EIf (EBinOp "/=" (EVar "was") (EVar "wanted")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "written `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "reNew"))) (ELit (LString "`, this use of `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "reOld"))) (ELit (LString "` would mean "))) (EApp (EVar "$core.display") (EVar "instead"))) (ELit (LString ""))) (EIf (EApp (EApp (EVar "any") (EVar "isRenamed")) (EVar "others")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "this use of `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "reNew"))) (ELit (LString "` means "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "keyText") (EVar "snap")) (EVar "was")))) (ELit (LString ", and would come to mean the renamed `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "reOld"))) (ELit (LString "`"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "this use of ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "keyText") (EVar "snap")) (EVar "was")))) (ELit (LString " would come to mean "))) (EApp (EVar "$core.display") (EVar "instead"))) (ELit (LString "")))))) (DoLet false false (PVar "rivals") (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EBinOp "&&" (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "s") "syKey")))) (EVar "others")) (EApp (EVar "not") (EApp (EVar "isRenamed") (EFieldAccess (EVar "s") "syKey")))))) (EApp (EVar "allSymbols") (EVar "snap")))) (DoExpr (ERecordCreate "Refusal" ((fa "rfCode" (ELit (LString "capture"))) (fa "rfWhy" (EVar "why")) (fa "rfPlaces" (EBinOp "::" (EVar "site") (EApp (EApp (EVar "filterMap") (EApp (EVar "siteOf") (EVar "snap"))) (EVar "rivals")))))))))
(DTypeSig false "keyText" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "keyText" ((PVar "snap") (PVar "key")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\t"))) (EVar "key")) (arm (PList PWild (PLit (LString "local")) (PVar "name") PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "the local `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`")))) (arm (PCons (PLit (LString "?ext")) (PCons PWild (PCons (PVar "name") PWild))) () (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`, which has no declaration")))) (arm (PCons (PVar "mid") (PCons PWild (PCons (PVar "name") PWild))) () (EBlock (DoLet false false (PVar "kind") (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "s")) (EBinOp "==" (EFieldAccess (EVar "s") "syKey") (EVar "key")))) (EApp (EVar "allSymbols") (EVar "snap"))) (arm (PCon "Some" (PVar "s")) () (EApp (EVar "kindName") (EFieldAccess (EVar "s") "syKind"))) (arm (PCon "None") () (ELit (LString "name"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "`")))))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "`"))))))
(DTypeSig false "sameLooseUses" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Renaming") (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "Unit"))))))
(DFunDef false "sameLooseUses" ((PVar "snap") (PVar "after") (PVar "r")) (EBlock (DoLet false false (PVar "inProject") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "s") "scPath")) (ELit LUnit)) (EVar "inProject")))) (EApp (EVar "projectSources") (EVar "snap")))) (DoLet false true (PVar "own") (ELam ((PVar "u")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "u") "luUri")) (EVar "inProject"))))) (DoLet false false (PVar "puns") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "edit")) (EApp (EApp (EVar "each") (ELam ((PTuple PWild (PVar "u"))) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "looseAt") (EVar "u"))) (EVar "u")) (EVar "puns")))) (EApp (EApp (EApp (EApp (EVar "labelsOf") (EVar "snap")) (EVar "r")) (EFieldAccess (EVar "edit") "fePath")) (EApp (EVar "linesOf") (EVar "edit")))))) (EApp (EVar "H.values") (EFieldAccess (EVar "r") "reFiles")))) (DoLet false true (PVar "isPun") (ELam ((PVar "u")) (EBinOp "&&" (EApp (EVar "isSome") (EFieldAccess (EVar "u") "luAt")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EApp (EVar "looseAt") (EVar "u"))) (EVar "puns")))))) (DoLet false true (PVar "renamed") (ELam ((PVar "u")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EApp (EApp (EVar "keyAfter") (EVar "r")) (EFieldAccess (EVar "u") "luUri")) (EFieldAccess (EVar "u") "luAt")) (EFieldAccess (EVar "u") "luKey"))) (DoLet false false (PVar "name") (EIf (EBinOp "&&" (EBinOp "/=" (EVar "key") (EApp (EApp (EVar "filed") (EVar "r")) (EFieldAccess (EVar "u") "luKey"))) (EBinOp "==" (EFieldAccess (EVar "u") "luName") (EFieldAccess (EVar "r") "reOld"))) (EFieldAccess (EVar "r") "reNew") (EFieldAccess (EVar "u") "luName"))) (DoExpr (EApp (EApp (EApp (EVar "looseText") (EVar "name")) (EApp (EApp (EVar "filed") (EVar "r")) (EVar "key"))) (EVar "u")))))) (DoLet false false (PVar "counted") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "add") (ELam ((PVar "n")) (ELam ((PVar "text")) (EApp (EApp (EApp (EVar "hmSet") (EVar "text")) (EBinOp "+" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "hmGet") (EVar "text")) (EVar "counted"))) (EVar "n"))) (EVar "counted"))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "u")) (EIf (EBinOp "&&" (EApp (EVar "own") (EVar "u")) (EApp (EVar "not") (EApp (EVar "isPun") (EVar "u")))) (EApp (EApp (EVar "add") (ELit (LInt 1))) (EApp (EVar "renamed") (EVar "u"))) (ELit LUnit)))) (EApp (EVar "allLooseUses") (EApp (EVar "packedIndexOf") (EVar "snap"))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "u")) (EIf (EApp (EVar "own") (EVar "u")) (EApp (EApp (EVar "add") (EUnOp "-" (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "looseText") (EFieldAccess (EVar "u") "luName")) (EApp (EApp (EVar "filed") (EVar "r")) (EFieldAccess (EVar "u") "luKey"))) (EVar "u"))) (ELit LUnit)))) (EApp (EVar "allLooseUses") (EApp (EVar "packedIndexOf") (EVar "after"))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "u")) (EIf (EBinOp "<" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "hmGet") (EApp (EVar "renamed") (EVar "u"))) (EVar "counted"))) (ELit (LInt 0))) (EApp (EApp (EVar "add") (ELit (LInt 1))) (EApp (EVar "renamed") (EVar "u"))) (ELit LUnit)))) (EApp (EVar "H.values") (EVar "puns")))) (DoExpr (EMatch (EApp (EApp (EVar "find") (ELam ((PTuple PWild (PVar "n"))) (EBinOp "/=" (EVar "n") (ELit (LInt 0))))) (EApp (EVar "H.entries") (EVar "counted"))) (arm (PCon "None") () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Some" (PTuple (PVar "text") PWild)) () (EMatch (EApp (EApp (EVar "split") (ELit (LString "\t"))) (EVar "text")) (arm (PCons (PVar "path") (PCons (PVar "first") (PCons (PVar "last") (PCons (PVar "name") PWild)))) () (EBlock (DoLet false true (PVar "line") (ELam ((PVar "t")) (EApp (EApp (EVar "optionOr") (ELit (LInt 1))) (EApp (EVar "stringToInt") (EVar "t"))))) (DoExpr (EApp (EApp (EApp (EVar "refuse") (ELit (LString "capture"))) (EBinOp "++" (EBinOp "++" (ELit (LString "a `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` in this declaration would come to mean something else")))) (EListLit (EApp (EApp (EVar "Site") (EVar "path")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EApp (EVar "line") (EVar "first"))) (ELit (LInt 0))) (EApp (EVar "line") (EVar "last"))) (ELit (LInt 0))))))))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "capture"))) (ELit (LString "a use would come to mean something else"))) (EListLit)))))))))
(DTypeSig false "looseAt" (TyFun (TyCon "LooseUse") (TyCon "String")))
(DFunDef false "looseAt" ((PVar "u")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "u") "luUri"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "map") (EVar "startKey")) (EFieldAccess (EVar "u") "luAt"))))) (ELit (LString ""))))
(DTypeSig false "looseText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LooseUse") (TyCon "String")))))
(DFunDef false "looseText" ((PVar "name") (PVar "key") (PVar "u")) (EApp (EApp (EVar "join") (ELit (LString "\t"))) (EListLit (EFieldAccess (EVar "u") "luUri") (EApp (EVar "intToString") (EFieldAccess (EVar "u") "luFirst")) (EApp (EVar "intToString") (EFieldAccess (EVar "u") "luLast")) (EVar "name") (EVar "key") (EIf (EFieldAccess (EVar "u") "luBinder") (ELit (LString "binder")) (ELit (LString "use"))))))
(DTypeSig false "sameDeclarations" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Renaming") (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "Unit"))))))
(DFunDef false "sameDeclarations" ((PVar "snap") (PVar "after") (PVar "r")) (EBlock (DoLet false true (PVar "own") (ELam ((PVar "snapshot")) (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EApp (EVar "not") (EFieldAccess (EVar "s") "syLibrary")))) (EApp (EVar "allSymbols") (EVar "snapshot"))))) (DoLet false true (PVar "isRenamed") (ELam ((PVar "s")) (EBinOp "||" (EApp (EVar "not") (EFieldAccess (EVar "r") "reByUse")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "s") "syOrdinal")) (EFieldAccess (EVar "r") "reTargets")))))) (DoLet false true (PVar "renamed") (ELam ((PVar "s")) (EBlock (DoLet false false (PVar "key") (EIf (EApp (EVar "isRenamed") (EVar "s")) (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "s") "syKey")) (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "s") "syKey")) (EFieldAccess (EVar "r") "reNames"))) (EFieldAccess (EVar "s") "syKey"))) (DoLet false false (PVar "owner") (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "s") "syOwner") (EApp (EVar "Some") (EFieldAccess (EVar "r") "reOld"))) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "s") "syModule")) (EFieldAccess (EVar "r") "reOwners")))) (EFieldAccess (EVar "r") "reNew") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EFieldAccess (EVar "s") "syOwner")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "symbolText") (EIf (EBinOp "/=" (EVar "key") (EFieldAccess (EVar "s") "syKey")) (EFieldAccess (EVar "r") "reNew") (EFieldAccess (EVar "s") "syName"))) (EVar "key")) (EVar "owner")) (EVar "s")))))) (DoLet false true (PVar "now") (ELam ((PVar "s")) (EApp (EApp (EApp (EApp (EVar "symbolText") (EFieldAccess (EVar "s") "syName")) (EFieldAccess (EVar "s") "syKey")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EFieldAccess (EVar "s") "syOwner"))) (EVar "s")))) (DoLet false true (PVar "mapped") (ELam ((PVar "key")) (EApp (EApp (EVar "optionOr") (EVar "key")) (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "r") "reNames"))))) (DoLet false false (PVar "symbolsAgree") (EBinOp "==" (EApp (EVar "sort") (EApp (EApp (EVar "map") (EVar "renamed")) (EApp (EVar "own") (EVar "snap")))) (EApp (EVar "sort") (EApp (EApp (EVar "map") (EVar "now")) (EApp (EVar "own") (EVar "after")))))) (DoLet false false (PVar "instancesAgree") (EBinOp "==" (EApp (EVar "sort") (EApp (EApp (EVar "map") (EApp (EVar "instanceText") (EVar "mapped"))) (EApp (EVar "implSites") (EVar "snap")))) (EApp (EVar "sort") (EApp (EApp (EVar "map") (EApp (EVar "instanceText") (EVar "identity"))) (EApp (EVar "implSites") (EVar "after")))))) (DoExpr (EIf (EBinOp "&&" (EVar "symbolsAgree") (EVar "instancesAgree")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EApp (EApp (EVar "refuse") (ELit (LString "changesMeaning"))) (ELit (LString "the renamed source would not declare the same things as this one"))) (EListLit))))))
(DTypeSig false "symbolText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Symbol") (TyCon "String"))))))
(DFunDef false "symbolText" ((PVar "name") (PVar "key") (PVar "owner") (PVar "s")) (EBlock (DoLet false false (PCon "Site" (PVar "path") PWild) (EFieldAccess (EVar "s") "sySite")) (DoExpr (EApp (EApp (EVar "join") (ELit (LString "\t"))) (EListLit (EVar "path") (EApp (EVar "kindName") (EFieldAccess (EVar "s") "syKind")) (EVar "name") (EVar "key") (EVar "owner") (EIf (EFieldAccess (EVar "s") "syPublic") (ELit (LString "public")) (ELit (LString "private"))) (EApp (EVar "intToString") (EFieldAccess (EVar "s") "syFirst")) (EApp (EVar "intToString") (EFieldAccess (EVar "s") "syLast")))))))
(DTypeSig false "instanceText" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "ImplSite") (TyCon "String"))))
(DFunDef false "instanceText" ((PVar "rename") (PVar "i")) (EApp (EApp (EVar "join") (ELit (LString "\t"))) (EBinOp "::" (EFieldAccess (EVar "i") "isUri") (EBinOp "::" (EApp (EVar "intToString") (EApp (EVar "lineOf") (EFieldAccess (EVar "i") "isLoc"))) (EBinOp "::" (EApp (EVar "rename") (EFieldAccess (EVar "i") "isIface")) (EBinOp "::" (EIf (EFieldAccess (EVar "i") "isDerived") (ELit (LString "derived")) (ELit (LString "written"))) (EApp (EApp (EVar "map") (EVar "rename")) (EFieldAccess (EVar "i") "isTypes"))))))))
(DData Private "Mentions" () ((variant "Mentions" (ConNamed (field "mnAll" (TyApp (TyCon "List") (TyCon "Site"))) (field "mnStale" (TyApp (TyCon "List") (TyCon "Site"))) (field "mnMarked" (TyApp (TyCon "List") (TyCon "Site")))))) ())
(DTypeSig false "mentionsOf" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyEffect ("IO") None (TyCon "Mentions")))))))
(DFunDef false "mentionsOf" ((PVar "snap") (PVar "targets") (PVar "old") (PVar "edits")) (EIf (EApp (EVar "isEmpty") (EApp (EVar "symbolsAmong") (EVar "targets"))) (ERecordCreate "Mentions" ((fa "mnAll" (EListLit)) (fa "mnStale" (EListLit)) (fa "mnMarked" (EListLit)))) (EBlock (DoLet false false (PVar "edited") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "e")) (EBlock (DoLet false false (PVar "places") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "startKey") (EFieldAccess (EVar "t") "teAt"))) (ELit LUnit)) (EVar "places")))) (EFieldAccess (EVar "e") "feEdits"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "e") "fePath")) (EVar "places")) (EVar "edited")))))) (EVar "edits"))) (DoLet false false (PVar "pins") (EApp (EApp (EVar "resultOr") (ELit (LString ""))) (EApp (EVar "readFile") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "snapshotRoot") (EVar "snap")))) (ELit (LString "/medaka-test-pins.toml")))))) (DoLet false false (PVar "found") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mentionsIn") (EApp (EApp (EApp (EVar "unknownInExamples") (EVar "snap")) (EFieldAccess (EVar "s") "scPath")) (EVar "old"))) (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "s") "scPath")) (EVar "edited"))) (EVar "pins")) (EFieldAccess (EVar "s") "scPath")) (EFieldAccess (EVar "s") "scText")) (EVar "old")))) (EApp (EVar "projectSources") (EVar "snap")))) (DoExpr (ERecordCreate "Mentions" ((fa "mnAll" (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "mnAll"))) (EVar "found"))) (fa "mnStale" (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "mnStale"))) (EVar "found"))) (fa "mnMarked" (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "mnMarked"))) (EVar "found")))))))))
(DTypeSig false "mentionsIn" (TyFun (TyApp (TyCon "List") (TyCon "Loc")) (TyFun (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Mentions"))))))))
(DFunDef false "mentionsIn" ((PVar "unknown") (PVar "edited") (PVar "pins") (PVar "path") (PVar "text") (PVar "old")) (EMatch (EApp (EApp (EVar "wordOffsets") (EVar "old")) (EVar "text")) (arm (PList) () (ERecordCreate "Mentions" ((fa "mnAll" (EListLit)) (fa "mnStale" (EListLit)) (fa "mnMarked" (EListLit))))) (arm (PVar "offsets") () (EBlock (DoLet false false (PVar "code") (EApp (EVar "codeTokens") (EVar "text"))) (DoLet false false (PVar "onlyRenamed") (EMatch (EVar "edited") (arm (PCon "Some" (PVar "places")) () (EApp (EApp (EVar "all") (ELam ((PVar "t")) (EBinOp "||" (EBinOp "/=" (EFieldAccess (EVar "t") "tkText") (EVar "old")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EApp (EVar "startKey") (EFieldAccess (EVar "t") "tkLoc"))) (EVar "places")))))) (EVar "code"))) (arm (PCon "None") () (EVar "False")))) (DoLet false false (PVar "found") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "proseAmong") (EVar "code")) (EVar "unknown")) (EVar "path")) (EVar "text")) (EVar "old")) (EVar "offsets"))) (DoLet false false (PVar "strings") (EIf (EVar "onlyRenamed") (EApp (EVar "stringSpans") (EVar "text")) (EListLit))) (DoLet false true (PVar "isProse") (ELam ((PTuple (PVar "from") PWild)) (EMatch (EApp (EApp (EVar "find") (ELam ((PTuple (PVar "start") (PVar "end") PWild)) (EBinOp "&&" (EBinOp "<=" (EVar "start") (EVar "from")) (EBinOp "<" (EVar "from") (EVar "end"))))) (EVar "strings")) (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PTuple (PVar "start") (PVar "end") (PCon "True"))) () (EApp (EVar "not") (EApp (EApp (EVar "contains") (EBinOp "++" (EBinOp "++" (ELit (LString "name = ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (EVar "start")) (EVar "end")) (EVar "text")))) (ELit (LString "")))) (EVar "pins")))) (arm (PCon "Some" PWild) () (EVar "False"))))) (DoLet false false (PVar "stale") (EIf (EVar "onlyRenamed") (EApp (EApp (EVar "filter") (EVar "isProse")) (EVar "found")) (EListLit))) (DoLet false true (PVar "quoted") (ELam ((PTuple (PVar "from") PWild)) (EApp (EApp (EApp (EApp (EVar "isBetween") (EListLit (ELit (LString "`")) (ELit (LString "[")))) (EVar "text")) (EVar "old")) (EVar "from")))) (DoLet false false (PVar "marked") (EIf (EApp (EVar "isCompound") (EVar "old")) (EVar "stale") (EApp (EApp (EVar "filter") (EVar "quoted")) (EVar "stale")))) (DoExpr (ERecordCreate "Mentions" ((fa "mnAll" (EApp (EApp (EVar "map") (EVar "snd")) (EVar "found"))) (fa "mnStale" (EApp (EApp (EVar "map") (EVar "snd")) (EVar "stale"))) (fa "mnMarked" (EApp (EApp (EVar "map") (EVar "snd")) (EVar "marked"))))))))))
(DTypeSig false "proseAmong" (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyApp (TyCon "List") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Site"))))))))))
(DFunDef false "proseAmong" ((PVar "code") (PVar "unknown") (PVar "path") (PVar "text") (PVar "old") (PVar "offsets")) (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "text"))) (DoLet false false (PVar "tokens") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "isUnknown") (ELam ((PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) (EApp (EApp (EVar "any") (ELam ((PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "<=" (EVar "sl") (EVar "line")) (EBinOp "<=" (EVar "line") (EVar "el"))) (EBinOp "||" (EBinOp "&&" (EBinOp "==" (EVar "sc") (ELit (LInt 0))) (EBinOp "==" (EVar "ec") (ELit (LInt 0)))) (EBinOp "&&" (EBinOp "==" (EVar "sl") (EVar "line")) (EBinOp "==" (EVar "sc") (EVar "col"))))))) (EVar "unknown")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "t")) (EIf (EApp (EVar "not") (EApp (EVar "isUnknown") (EFieldAccess (EVar "t") "tkLoc"))) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "startKey") (EFieldAccess (EVar "t") "tkLoc"))) (ELit LUnit)) (EVar "tokens")) (ELit LUnit)))) (EVar "code"))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PVar "from")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToSourcePosition") (EVar "index")) (EVar "from"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "sl") (PVar "sc")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToSourcePosition") (EVar "index")) (EBinOp "+" (EVar "from") (EApp (EVar "stringLength") (EVar "old"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "el") (PVar "ec")) () (ELet false (PVar "loc") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EApp (EVar "startKey") (EVar "loc"))) (EVar "tokens"))) (EApp (EVar "Some") (ETuple (EVar "from") (EApp (EApp (EVar "Site") (EVar "path")) (EVar "loc")))) (EVar "None"))))))))))))) (EVar "offsets")))))
(DTypeSig false "isBetween" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "isBetween" ((PVar "opening") (PVar "text") (PVar "old") (PVar "from")) (EBlock (DoLet false false (PVar "size") (EApp (EVar "stringLength") (EVar "old"))) (DoLet false false (PVar "before") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "from") (ELit (LInt 1)))) (EVar "from")) (EVar "text"))) (DoLet false false (PVar "after") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "from") (EVar "size"))) (EBinOp "+" (EBinOp "+" (EVar "from") (EVar "size")) (ELit (LInt 1)))) (EVar "text"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "elem") (EVar "before")) (EVar "opening")) (EBinOp "==" (EVar "after") (EIf (EBinOp "==" (EVar "before") (ELit (LString "["))) (ELit (LString "]")) (EVar "before")))))))
(DTypeSig true "wordMentions" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Site")) (TyCon "Int") (TyCon "Int")))))
(DFunDef false "wordMentions" ((PVar "snap") (PVar "name")) (EBlock (DoLet false false (PVar "holding") (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EApp (EApp (EVar "contains") (EVar "name")) (EFieldAccess (EVar "s") "scText")))) (EApp (EVar "projectSources") (EVar "snap")))) (DoExpr (EIf (EBinOp ">" (EApp (EVar "length") (EVar "holding")) (EVar "mostHolding")) (ETuple (EListLit) (ELit (LInt 0)) (EApp (EVar "length") (EVar "holding"))) (EBlock (DoLet false false (PVar "found") (EApp (EApp (EVar "flatMap") (ELam ((PVar "s")) (EMatch (EApp (EApp (EVar "wordOffsets") (EVar "name")) (EFieldAccess (EVar "s") "scText")) (arm (PList) () (EListLit)) (arm (PVar "offsets") () (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "from") (PVar "site"))) (ETuple (EApp (EApp (EApp (EApp (EVar "isBetween") (EListLit (ELit (LString "`")) (ELit (LString "[")) (ELit (LString "\"")))) (EFieldAccess (EVar "s") "scText")) (EVar "name")) (EVar "from")) (EVar "site")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "proseAmong") (EApp (EVar "codeTokens") (EFieldAccess (EVar "s") "scText"))) (EApp (EApp (EApp (EVar "unknownInExamples") (EVar "snap")) (EFieldAccess (EVar "s") "scPath")) (EVar "name"))) (EFieldAccess (EVar "s") "scPath")) (EFieldAccess (EVar "s") "scText")) (EVar "name")) (EVar "offsets"))))))) (EVar "holding"))) (DoLet false false (PVar "named") (EIf (EApp (EVar "isCompound") (EVar "name")) (EVar "found") (EApp (EApp (EVar "filter") (EVar "fst")) (EVar "found")))) (DoExpr (ETuple (EApp (EApp (EVar "map") (EVar "snd")) (EVar "named")) (EBinOp "-" (EApp (EVar "length") (EVar "found")) (EApp (EVar "length") (EVar "named"))) (ELit (LInt 0)))))))))
(DTypeSig true "mostHolding" (TyCon "Int"))
(DFunDef false "mostHolding" () (ELit (LInt 40)))
(DTypeSig false "isCompound" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCompound" ((PVar "name")) (EMatch (EApp (EVar "toList") (EApp (EVar "stringToChars") (EVar "name"))) (arm (PCons PWild (PVar "rest")) () (EApp (EApp (EVar "any") (ELam ((PVar "c")) (EBinOp "||" (EBinOp "||" (EApp (EVar "isUpper") (EVar "c")) (EApp (EVar "isDigit") (EVar "c"))) (EBinOp "==" (EVar "c") (ELit (LChar "_")))))) (EVar "rest"))) (arm (PList) () (EVar "False"))))
(DTypeSig false "stringSpans" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "stringSpans" ((PVar "text")) (ELetGroup ((lgb "go" (clause ((PVar "before") (PVar "spans") (PCons (PVar "t") (PVar "ts")) (PCons (PTuple (PVar "start") (PVar "end")) (PVar "os"))) (EIf (EApp (EVar "isText") (EVar "t")) (EApp (EApp (EApp (EApp (EVar "go") (EVar "t")) (EBinOp "::" (ETuple (EVar "start") (EVar "end") (EApp (EVar "isTest") (EVar "before"))) (EVar "spans"))) (EVar "ts")) (EVar "os")) (EApp (EApp (EApp (EApp (EVar "go") (EVar "t")) (EVar "spans")) (EVar "ts")) (EVar "os")))) (clause (PWild (PVar "spans") PWild PWild) (EVar "spans"))) (lgb "isText" (clause ((PCon "TString" PWild)) (EVar "True")) (clause ((PCon "TInterpOpen" PWild)) (EVar "True")) (clause ((PCon "TInterpMid" PWild)) (EVar "True")) (clause ((PCon "TInterpEnd" PWild)) (EVar "True")) (clause (PWild) (EVar "False"))) (lgb "isTest" (clause ((PCon "TTest")) (EVar "True")) (clause (PWild) (EVar "False")))) (EBlock (DoLet false false (PTuple (PVar "tokens") (PVar "offsets")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "text"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "go") (EVar "TEof")) (EListLit)) (EVar "tokens")) (EVar "offsets"))))))
(DTypeSig true "otherMentions" (TyFun (TyCon "Rename") (TyApp (TyCon "List") (TyCon "Site"))))
(DFunDef false "otherMentions" ((PVar "plan")) (EBlock (DoLet false false (PVar "stale") (EApp (EVar "placesOf") (EFieldAccess (EVar "plan") "rnStale"))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EApp (EVar "siteText") (EVar "s"))) (EVar "stale"))))) (EFieldAccess (EVar "plan") "rnMentions")))))
(DTypeSig true "withProse" (TyFun (TyCon "Bool") (TyFun (TyCon "Rename") (TyCon "Rename"))))
(DFunDef false "withProse" ((PVar "all") (PVar "plan")) (EMatch (EIf (EVar "all") (EFieldAccess (EVar "plan") "rnStale") (EFieldAccess (EVar "plan") "rnMarked")) (arm (PList) () (EVar "plan")) (arm (PVar "stale") () (EBlock (DoLet false false (PVar "byFile") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PAs "site" (PCon "Site" (PVar "path") PWild))) (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EBinOp "::" (EVar "site") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "byFile"))))) (EVar "byFile")))) (EVar "stale"))) (DoLet false false (PVar "done") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "widened") (ELam ((PVar "e")) (EMatch (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "e") "fePath")) (EVar "byFile")) (arm (PCon "None") () (EVar "e")) (arm (PCon "Some" (PVar "sites")) () (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EFieldAccess (EVar "e") "feBefore"))) (DoLet false true (PVar "part") (ELam ((PCon "Site" PWild (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EVar "sl")) (EVar "sc"))) (ELam ((PVar "from")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EVar "el")) (EVar "ec"))) (ELam ((PVar "to")) (EApp (EVar "Some") (ETuple (EVar "from") (EVar "to") (EFieldAccess (EVar "plan") "rnNew"))))))))) (DoLet false false (PVar "parts") (EApp (EApp (EVar "filterMap") (EVar "part")) (EVar "sites"))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "map") (ELam ((PVar "t")) (ETuple (EFieldAccess (EVar "t") "teFrom") (EFieldAccess (EVar "t") "teTo") (EFieldAccess (EVar "t") "teNew")))) (EFieldAccess (EVar "e") "feEdits"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "editFile") (EFieldAccess (EVar "e") "fePath")) (EFieldAccess (EVar "e") "feBefore")) (EBinOp "++" (EVar "kept") (EVar "parts"))) (arm (PCon "Ok" (PVar "edit")) ((GBool (EBinOp "==" (EApp (EVar "length") (EVar "parts")) (EApp (EVar "length") (EVar "sites"))))) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "siteText") (EVar "s"))) (ELit LUnit)) (EVar "done")))) (EVar "sites"))) (DoExpr (EVar "edit")))) (arm PWild () (EVar "e"))))))))) (DoLet false false (PVar "edits") (EApp (EApp (EVar "map") (EVar "widened")) (EFieldAccess (EVar "plan") "rnEdits"))) (DoLet false true (PVar "isDone") (ELam ((PVar "s")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EApp (EVar "siteText") (EVar "s"))) (EVar "done"))))) (DoExpr (ERecordUpdate (EVar "plan") ((fa "rnEdits" (EVar "edits")) (fa "rnMentions" (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EApp (EVar "not") (EApp (EVar "isDone") (EVar "s"))))) (EFieldAccess (EVar "plan") "rnMentions"))) (fa "rnStale" (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EApp (EVar "not") (EApp (EVar "isDone") (EVar "s"))))) (EFieldAccess (EVar "plan") "rnStale"))) (fa "rnMarked" (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EApp (EVar "not") (EApp (EVar "isDone") (EVar "s"))))) (EFieldAccess (EVar "plan") "rnMarked"))) (fa "rnProse" (EApp (EApp (EVar "filter") (EVar "isDone")) (EVar "stale"))))))))))
(DTypeSig false "wordOffsets" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "wordOffsets" ((PVar "word") (PVar "text")) (EIf (EBinOp "||" (EBinOp "==" (EVar "word") (ELit (LString ""))) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "word")) (EVar "text")))) (EListLit) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "text"))) (DoLet false false (PVar "target") (EApp (EVar "stringToChars") (EVar "word"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "chars"))) (DoLet false false (PVar "size") (EApp (EVar "arrayLength") (EVar "target"))) (DoLet false true (PVar "ident") (ELam ((PVar "i")) (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "i") (ELit (LInt 0))) (EBinOp "<" (EVar "i") (EVar "n"))) (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "chars")))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "offsetsFrom") (EVar "ident")) (EVar "chars")) (EVar "target")) (EBinOp "-" (EVar "n") (EVar "size"))) (ELit (LInt 0))) (EListLit))))))
(DTypeSig false "offsetsFrom" (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))))))
(DFunDef false "offsetsFrom" ((PVar "ident") (PVar "chars") (PVar "target") (PVar "last")) (ELetGroup ((lgb "size" (clause () (EApp (EVar "arrayLength") (EVar "target")))) (lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">" (EVar "i") (EVar "last")) (EApp (EVar "reverse") (EVar "acc")) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "standsAt") (EVar "i")) (ELit (LInt 0))) (EApp (EVar "not") (EApp (EVar "ident") (EBinOp "-" (EVar "i") (ELit (LInt 1)))))) (EApp (EVar "not") (EApp (EVar "ident") (EBinOp "+" (EVar "i") (EVar "size"))))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (EVar "size"))) (EBinOp "::" (EVar "i") (EVar "acc"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (lgb "standsAt" (clause ((PVar "at") (PVar "i")) (EBinOp "||" (EBinOp "==" (EVar "i") (EVar "size")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "at") (EVar "i"))) (EVar "chars")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "target"))) (EApp (EApp (EVar "standsAt") (EVar "at")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (EVar "go")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("array") ((mem "get" false "arrayGet"))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseAlias ("hash_map") "H"))
(DUse false (UseGroup ("list") ((mem "indexed" false) (mem "reverse" false) (mem "sort" false) (mem "take" false) (mem "takeWhile" false) (mem "unique" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "endsWith" false) (mem "join" false) (mem "lines" false) (mem "split" false) (mem "startsWith" false) (mem "trim" false) (mem "words" false))))
(DUse false (UseGroup ("support" "char") ((mem "isDigit" false) (mem "isIdentChar" false) (mem "isUpper" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "indexSource" false) (mem "offsetToSourcePosition" false) (mem "sourcePositionToOffset" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Coverage" true) (mem "Implementation" true) (mem "References" true) (mem "Site" true) (mem "Snapshot" false) (mem "Source" true) (mem "Symbol" true) (mem "SymbolKind" true) (mem "Target" true) (mem "Tok" true) (mem "allSymbols" false) (mem "coverageOf" false) (mem "declarationText" false) (mem "definitionSite" false) (mem "codeTokens" false) (mem "implSites" false) (mem "implementations" false) (mem "isBuiltinName" false) (mem "kindName" false) (mem "followsDot" false) (mem "leftOver" false) (mem "ordered" false) (mem "manifests" false) (mem "packedIndexOf" false) (mem "projectSources" false) (mem "reachedWith" false) (mem "refField" false) (mem "readersOnce" false) (mem "withTwin" false) (mem "references" false) (mem "snapshotRoot" false) (mem "sourceText" false) (mem "unaccounted" false) (mem "unknownInExamples" false) (mem "withTexts" false))))
(DUse false (UseGroup ("tools" "field_uses") ((mem "FieldCheck" true) (mem "renamedAmong" false) (mem "settle" false) (mem "undecidedAll" false))))
(DUse false (UseGroup ("tools" "diagnostic_delta") ((mem "Finding" true))))
(DUse false (UseGroup ("tools" "packed_index") ((mem "TokenRow" true) (mem "allLooseUses" false) (mem "looseUsesNamed" false) (mem "packedTexts" false) (mem "tokenRowsIn" false))))
(DUse false (UseGroup ("tools" "refindex") ((mem "ImplSite" true) (mem "LooseUse" true) (mem "nsCtor" false) (mem "nsEffect" false) (mem "nsField" false) (mem "nsTy" false))))
(DUse false (UseGroup ("tools" "text_edits") ((mem "FileEdit" true) (mem "TextEdit" true) (mem "editFile" false))))
(DData Public "Refusal" () ((variant "Refusal" (ConNamed (field "rfCode" (TyCon "String")) (field "rfWhy" (TyCon "String")) (field "rfPlaces" (TyApp (TyCon "List") (TyCon "Site")))))) ())
(DData Public "Rename" () ((variant "Rename" (ConNamed (field "rnNames" (TyCon "String")) (field "rnOld" (TyCon "String")) (field "rnNew" (TyCon "String")) (field "rnEdits" (TyApp (TyCon "List") (TyCon "FileEdit"))) (field "rnMentions" (TyApp (TyCon "List") (TyCon "Site"))) (field "rnStale" (TyApp (TyCon "List") (TyCon "Site"))) (field "rnMarked" (TyApp (TyCon "List") (TyCon "Site"))) (field "rnProse" (TyApp (TyCon "List") (TyCon "Site"))) (field "rnExported" (TyCon "Bool")) (field "rnKept" (TyApp (TyCon "List") (TyCon "Site")))))) ())
(DTypeSig false "refuse" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyVar "a"))))))
(DFunDef false "refuse" ((PVar "code") (PVar "why") (PVar "places")) (EApp (EVar "Err") (ERecordCreate "Refusal" ((fa "rfCode" (EVar "code")) (fa "rfWhy" (EVar "why")) (fa "rfPlaces" (EVar "places"))))))
(DTypeSig true "readersOf" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyEffect ("IO") None (TyCon "FieldCheck"))) (TyFun (TyCon "Snapshot") (TyFun (TyCon "Target") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Site"))))))))
(DFunDef false "readersOf" ((PVar "check") (PVar "snap") (PVar "target")) (EBlock (DoLet false false (PVar "targets") (EApp (EApp (EVar "withTwin") (EVar "snap")) (EVar "target"))) (DoLet false false (PVar "old") (EApp (EVar "nameOf") (EVar "target"))) (DoLet false false (PVar "new") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "old"))) (ELit (LString "Zq7")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "checkFields") (EVar "snap")) (EVar "targets")) (EVar "new")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PList)) () (EApp (EVar "Some") (EListLit))) (arm (PCon "Ok" (PVar "undecided")) () (EApp (EVar "toOption") (EApp (EApp (EApp (EApp (EApp (EVar "readOnce") (EVar "check")) (EVar "snap")) (EVar "target")) (ETuple (EVar "old") (EVar "new"))) (EVar "undecided"))))))))
(DTypeSig false "readOnce" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyEffect ("IO") None (TyCon "FieldCheck"))) (TyFun (TyCon "Snapshot") (TyFun (TyCon "Target") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyApp (TyCon "List") (TyCon "Site"))))))))))
(DFunDef false "readOnce" ((PVar "check") (PVar "snap") (PVar "target") (PTuple (PVar "old") (PVar "new")) (PVar "undecided")) (EBlock (DoLet false true (PVar "fresh") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "decided") (EVar "check")) (EApp (EApp (EApp (EApp (EVar "editsOf") (EVar "snap")) (EApp (EApp (EVar "withTwin") (EVar "snap")) (EVar "target"))) (EVar "old")) (EVar "new"))) (ETuple (EVar "old") (EVar "new"))) (EVar "undecided")))) (DoExpr (EMatch (EVar "target") (arm (PCon "OfLocal" PWild PWild) () (EApp (EVar "fresh") (ELit LUnit))) (arm (PCon "OfSymbol" (PVar "s")) () (EBlock (DoLet false false (PVar "refusal") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false (PVar "known") (EApp (EApp (EApp (EVar "readersOnce") (EVar "snap")) (EVar "s")) (ELam (PWild) (EMatch (EApp (EVar "fresh") (ELit LUnit)) (arm (PCon "Ok" (PVar "read")) () (EApp (EVar "Some") (EVar "read"))) (arm (PCon "Err" (PVar "r")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "refusal")) (EApp (EVar "Some") (EVar "r")))) (DoExpr (EVar "None")))))))) (DoExpr (EMatch (ETuple (EVar "known") (EUnOp "!" (EVar "refusal"))) (arm (PTuple (PCon "Some" (PVar "read")) PWild) () (EApp (EVar "Ok") (EVar "read"))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "r"))) () (EApp (EVar "Err") (EVar "r"))) (arm (PTuple (PCon "None") (PCon "None")) () (EApp (EVar "fresh") (ELit LUnit)))))))))))
(DData Public "DerivedNames" () ((variant "DerivedFixed" (ConPos)) (variant "DerivedFollow" (ConPos))) ())
(DImpl true "Eq" ((TyCon "DerivedNames")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "DerivedFixed") (PCon "DerivedFixed")) () (EVar "True")) (arm (PTuple (PCon "DerivedFollow") (PCon "DerivedFollow")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig true "mayRename" (TyFun (TyCon "DerivedNames") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Target") (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "Unit"))))))
(DFunDef false "mayRename" ((PVar "derived") (PVar "snap") (PVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "checkOwned") (EVar "snap")) (EApp (EApp (EVar "withTwin") (EVar "snap")) (EVar "target")))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "checkFixedNames") (EVar "derived")) (EVar "snap")) (EApp (EApp (EVar "withTwin") (EVar "snap")) (EVar "target"))) (EApp (EVar "nameOf") (EVar "target"))))))
(DTypeSig true "planRename" (TyFun (TyCon "DerivedNames") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyEffect ("IO") None (TyCon "FieldCheck"))) (TyFun (TyCon "String") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Target") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "Rename"))))))))))
(DFunDef false "planRename" ((PVar "derived") (PVar "check") (PVar "stdlibDir") (PVar "snap") (PVar "target") (PVar "new")) (EBlock (DoLet false false (PVar "targets") (EApp (EApp (EVar "withTwin") (EVar "snap")) (EVar "target"))) (DoLet false false (PVar "old") (EApp (EVar "nameOf") (EVar "target"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "checkCoverage") (EVar "snap")) (EVar "targets")) (EVar "old")) (EVar "new"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "checkName") (EVar "targets")) (EVar "old")) (EVar "new"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "checkOwned") (EVar "snap")) (EVar "targets"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "checkFixedNames") (EVar "derived")) (EVar "snap")) (EVar "targets")) (EVar "new"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "checkManifests") (EVar "snap")) (EVar "targets")) (EListLit (EVar "old") (EVar "new")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "checkClash") (EVar "snap")) (EVar "targets")) (EVar "new"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "checkAliases") (EVar "snap")) (EVar "targets")) (EVar "new"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "checkFields") (EVar "snap")) (EVar "targets")) (EVar "new"))) (ELam ((PVar "undecided")) (EApp (EApp (EVar "$core.andThen") (EMatch (EVar "undecided") (arm (PList) () (EApp (EVar "Ok") (EListLit))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EVar "readOnce") (EVar "check")) (EVar "snap")) (EVar "target")) (ETuple (EVar "old") (EVar "new"))) (EVar "undecided"))))) (ELam ((PVar "read")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "editsOf") (EVar "snap")) (EVar "targets")) (EVar "old")) (EVar "new")) (EVar "read"))) (ELam ((PVar "edits")) (ELet false (PVar "byUse") (EBinOp "||" (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "undecided"))) (EApp (EApp (EVar "sharesKey") (EVar "snap")) (EVar "targets"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "verified") (EVar "stdlibDir")) (EVar "snap")) (EVar "targets")) (ETuple (EVar "old") (EVar "new"))) (EVar "byUse")) (EVar "edits"))) (ELam (PWild) (ELet false (PVar "renamed") (EApp (EVar "placesOf") (EVar "read")) (ELet false (PVar "mentions") (EApp (EApp (EApp (EApp (EVar "mentionsOf") (EVar "snap")) (EVar "targets")) (EVar "old")) (EVar "edits")) (EApp (EVar "Ok") (ERecordCreate "Rename" ((fa "rnNames" (EApp (EApp (EVar "join") (ELit (LString " and "))) (EApp (EApp (EMethodRef "map") (EVar "targetText")) (EVar "targets")))) (fa "rnOld" (EVar "old")) (fa "rnNew" (EVar "new")) (fa "rnEdits" (EVar "edits")) (fa "rnMentions" (EFieldAccess (EVar "mentions") "mnAll")) (fa "rnStale" (EFieldAccess (EVar "mentions") "mnStale")) (fa "rnMarked" (EFieldAccess (EVar "mentions") "mnMarked")) (fa "rnProse" (EListLit)) (fa "rnExported" (EApp (EApp (EDictApp "any") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "syPublic"))) (EApp (EVar "symbolsAmong") (EVar "targets")))) (fa "rnKept" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EApp (EVar "siteText") (EVar "s"))) (EVar "renamed"))))) (EVar "undecided"))))))))))))))))))))))))))))))))))
(DTypeSig false "placesOf" (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "placesOf" ((PVar "sites")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "siteText") (EVar "s"))) (ELit LUnit)) (EVar "table")))) (EVar "sites"))) (DoExpr (EVar "table"))))
(DTypeSig false "sharesKey" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyCon "Bool"))))
(DFunDef false "sharesKey" ((PVar "snap") (PVar "targets")) (EBlock (DoLet false false (PVar "fields") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindField")))) (EApp (EVar "symbolsAmong") (EVar "targets")))) (DoLet false true (PVar "isRenamed") (ELam ((PVar "t")) (EApp (EApp (EDictApp "any") (ELam ((PVar "s")) (EBinOp "==" (EFieldAccess (EVar "s") "syOrdinal") (EFieldAccess (EVar "t") "syOrdinal")))) (EVar "fields")))) (DoExpr (EBinOp "&&" (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "fields"))) (EApp (EApp (EDictApp "any") (ELam ((PVar "t")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "t") "syKind") (EVar "KindField")) (EApp (EVar "not") (EApp (EVar "isRenamed") (EVar "t")))) (EApp (EApp (EDictApp "any") (ELam ((PVar "s")) (EBinOp "==" (EFieldAccess (EVar "s") "syKey") (EFieldAccess (EVar "t") "syKey")))) (EVar "fields"))))) (EApp (EVar "allSymbols") (EVar "snap")))))))
(DTypeSig false "siteText" (TyFun (TyCon "Site") (TyCon "String")))
(DFunDef false "siteText" ((PCon "Site" (PVar "path") (PVar "loc"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "startKey") (EVar "loc")))) (ELit (LString ""))))
(DTypeSig false "fieldRounds" (TyCon "Int"))
(DFunDef false "fieldRounds" () (ELit (LInt 8)))
(DTypeSig false "decided" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyEffect ("IO") None (TyCon "FieldCheck"))) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyApp (TyCon "List") (TyCon "FileEdit")))) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyApp (TyCon "List") (TyCon "Site")))))))))
(DFunDef false "decided" ((PVar "check") (PVar "editsWith") (PTuple (PVar "old") (PVar "new")) (PVar "undecided")) (ELetGroup ((lgb "choices" (clause () (EApp (EVar "undecidedAll") (EVar "undecided")))) (lgb "undecidable" (clause ((PVar "why") (PVar "places")) (EApp (EApp (EApp (EVar "refuse") (ELit (LString "undecidedField"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "some uses of a field `")) (EApp (EVar "$core.display") (EVar "old"))) (ELit (LString "` may read another record's field of that name or a `Ref`, where the type before the `.` decides, and "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))) (EVar "places")))) (lgb "go" (clause ((PVar "round")) (EBlock (DoLet false false (PVar "read") (EApp (EApp (EVar "renamedAmong") (EVar "choices")) (EVar "undecided"))) (DoExpr (EMatch (EApp (EVar "editsWith") (EVar "read")) (arm (PCon "Err" (PVar "refusal")) () (EApp (EVar "Err") (EVar "refusal"))) (arm (PCon "Ok" (PVar "edits")) () (EBlock (DoLet false false (PVar "found") (EApp (EVar "check") (EVar "edits"))) (DoLet false false (PVar "places") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "f")) (EMatch (EFieldAccess (EVar "f") "fdDiag") (arm (PCon "Diag" PWild PWild PWild (PCon "Some" (PVar "loc")) PWild PWild PWild) () (EApp (EVar "Some") (EApp (EApp (EVar "Site") (EFieldAccess (EVar "f") "fdFile")) (EVar "loc")))) (arm PWild () (EVar "None"))))) (EFieldAccess (EVar "found") "fcErrors"))) (DoLet false false (PVar "first") (EMatch (EFieldAccess (EVar "found") "fcErrors") (arm (PCons (PRec "Finding" ((rf "fdDiag" (PCon "Diag" PWild PWild (PVar "message") PWild PWild PWild PWild))) false) PWild) () (EVar "message")) (arm (PList) () (ELit (LString ""))))) (DoLet false false (PVar "unread") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (ELit LUnit)) (EVar "unread")))) (EFieldAccess (EVar "found") "fcUnread"))) (DoLet false false (PVar "unseen") (EApp (EApp (EMethodRef "filter") (ELam ((PCon "Site" (PVar "path") PWild)) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "unread"))))) (EVar "undecided"))) (DoExpr (EMatch (EFieldAccess (EVar "found") "fcWhyNot") (arm (PCon "Some" (PVar "why")) () (EApp (EApp (EVar "undecidable") (EVar "why")) (EVar "undecided"))) (arm (PCon "None") ((GBool (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "unseen"))))) (EApp (EApp (EVar "undecidable") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EMethodRef "length") (EVar "unseen"))))) (ELit (LString " of them are in files that a check of the rename did not read: a higher `limit` checks more")))) (EVar "unseen"))) (arm (PCon "None") ((GBool (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "found") "fcErrors")))) (EApp (EVar "Ok") (EVar "read"))) (arm (PCon "None") ((GBool (EBinOp ">=" (EVar "round") (EVar "fieldRounds")))) (EApp (EApp (EVar "undecidable") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "fieldRounds")))) (ELit (LString " checks of the project did not settle which. The last has these errors, at places in the text as renamed so far, of which the first is: "))) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString "")))) (EVar "places"))) (arm (PCon "None") ((GBool (EBinOp "==" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "settle") (EVar "old")) (EVar "new")) (EApp (EVar "startAfter") (EVar "edits"))) (EVar "undecided")) (EVar "choices")) (EFieldAccess (EVar "found") "fcErrors")) (ELit (LInt 0))))) (EApp (EApp (EVar "undecidable") (EBinOp "++" (EBinOp "++" (ELit (LString "a check with the declaration renamed has errors that are at none of them. They are at these places in the text as renamed so far, and the first is: ")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString "")))) (EVar "places"))) (arm (PCon "None") () (EApp (EVar "go") (EBinOp "+" (EVar "round") (ELit (LInt 1))))))))))))))) (EApp (EVar "go") (ELit (LInt 1)))))
(DTypeSig false "startAfter" (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyFun (TyCon "Site") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "startAfter" ((PVar "edits")) (EBlock (DoLet false false (PVar "rows") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "e")) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "e") "fePath")) (EApp (EVar "linesOf") (EVar "e"))) (EVar "rows")))) (EVar "edits"))) (DoExpr (ELam ((PCon "Site" (PVar "path") (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild))) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "rows")) (arm (PCon "Some" (PVar "moved")) () (ETuple (EVar "line") (EApp (EApp (EApp (EVar "colAfter") (EVar "moved")) (EVar "line")) (EVar "col")))) (arm (PCon "None") () (ETuple (EVar "line") (EVar "col"))))))))
(DTypeSig true "nameOf" (TyFun (TyCon "Target") (TyCon "String")))
(DFunDef false "nameOf" ((PCon "OfSymbol" (PVar "s"))) (EFieldAccess (EVar "s") "syName"))
(DFunDef false "nameOf" ((PCon "OfLocal" PWild (PVar "name"))) (EVar "name"))
(DTypeSig false "keyOf" (TyFun (TyCon "Target") (TyCon "String")))
(DFunDef false "keyOf" ((PCon "OfSymbol" (PVar "s"))) (EFieldAccess (EVar "s") "syKey"))
(DFunDef false "keyOf" ((PCon "OfLocal" (PVar "key") PWild)) (EVar "key"))
(DTypeSig false "kindOf" (TyFun (TyCon "Target") (TyApp (TyCon "Option") (TyCon "SymbolKind"))))
(DFunDef false "kindOf" ((PCon "OfSymbol" (PVar "s"))) (EApp (EVar "Some") (EFieldAccess (EVar "s") "syKind")))
(DFunDef false "kindOf" ((PCon "OfLocal" PWild PWild)) (EVar "None"))
(DTypeSig false "targetText" (TyFun (TyCon "Target") (TyCon "String")))
(DFunDef false "targetText" ((PCon "OfSymbol" (PVar "s"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EFieldAccess (EVar "s") "syKind")))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syModule"))) (ELit (LString "`"))))
(DFunDef false "targetText" ((PCon "OfLocal" PWild (PVar "name"))) (EBinOp "++" (EBinOp "++" (ELit (LString "the local `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))))
(DTypeSig false "siteOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyApp (TyCon "Option") (TyCon "Site")))))
(DFunDef false "siteOf" ((PVar "snap") (PVar "s")) (EApp (EApp (EVar "definitionSite") (EVar "snap")) (EApp (EVar "OfSymbol") (EVar "s"))))
(DTypeSig false "symbolsAmong" (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyApp (TyCon "List") (TyCon "Symbol"))))
(DFunDef false "symbolsAmong" ((PVar "targets")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PCon "OfSymbol" (PVar "s")) () (EApp (EVar "Some") (EVar "s"))) (arm (PCon "OfLocal" PWild PWild) () (EVar "None"))))) (EVar "targets")))
(DTypeSig false "checkName" (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "Unit"))))))
(DFunDef false "checkName" ((PVar "targets") (PVar "old") (PVar "new")) (EBlock (DoLet false false (PVar "kinds") (EApp (EApp (EMethodRef "filterMap") (EVar "kindOf")) (EVar "targets"))) (DoLet false false (PVar "upper") (EApp (EApp (EDictApp "any") (EVar "isUpperKind")) (EVar "kinds"))) (DoLet false false (PVar "what") (EMatch (EVar "kinds") (arm (PList) () (ELit (LString "local"))) (arm (PCons (PVar "k") PWild) () (EApp (EVar "kindName") (EVar "k"))))) (DoExpr (EIf (EBinOp "==" (EVar "new") (EVar "old")) (EApp (EApp (EApp (EVar "refuse") (ELit (LString "sameName"))) (EBinOp "++" (EBinOp "++" (ELit (LString "it is called `")) (EApp (EVar "$core.display") (EVar "old"))) (ELit (LString "` already")))) (EListLit)) (EMatch (EApp (EVar "nameClass") (EVar "new")) (arm (PCon "Some" (PVar "isUpper")) ((GBool (EBinOp "==" (EVar "isUpper") (EVar "upper")))) (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Some" PWild) ((GBool (EVar "upper"))) (EApp (EApp (EApp (EVar "refuse") (ELit (LString "invalidName"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the name of a ")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString " starts with an upper-case letter, and `"))) (EApp (EVar "$core.display") (EVar "new"))) (ELit (LString "` does not")))) (EListLit))) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "invalidName"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the name of a ")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString " starts with a lower-case letter or `_`, and `"))) (EApp (EVar "$core.display") (EVar "new"))) (ELit (LString "` does not")))) (EListLit))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "invalidName"))) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "new"))) (ELit (LString "` is not a name: it is a reserved word or not an identifier")))) (EListLit))))))))
(DTypeSig false "isUpperKind" (TyFun (TyCon "SymbolKind") (TyCon "Bool")))
(DFunDef false "isUpperKind" ((PCon "KindType")) (EVar "True"))
(DFunDef false "isUpperKind" ((PCon "KindInterface")) (EVar "True"))
(DFunDef false "isUpperKind" ((PCon "KindConstructor")) (EVar "True"))
(DFunDef false "isUpperKind" ((PCon "KindEffect")) (EVar "True"))
(DFunDef false "isUpperKind" (PWild) (EVar "False"))
(DTypeSig false "nameClass" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Bool"))))
(DFunDef false "nameClass" ((PVar "text")) (EMatch (EApp (EVar "fst") (EApp (EVar "tokenizeWithOffsetPairs") (EVar "text"))) (arm (PCons (PCon "TIdent" (PVar "x")) PWild) ((GBool (EBinOp "==" (EVar "x") (EVar "text")))) (EApp (EVar "Some") (EVar "False"))) (arm (PCons (PCon "TUpper" (PVar "x")) PWild) ((GBool (EBinOp "==" (EVar "x") (EVar "text")))) (EApp (EVar "Some") (EVar "True"))) (arm PWild () (EVar "None"))))
(DTypeSig false "checkOwned" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "Unit")))))
(DFunDef false "checkOwned" ((PVar "snap") (PVar "targets")) (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "syLibrary"))) (EApp (EVar "symbolsAmong") (EVar "targets"))) (arm (PList) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCons (PVar "s") PWild) () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "notInProject"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString "` is declared in `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syModule"))) (ELit (LString "`, outside the project at "))) (EApp (EVar "$core.display") (EApp (EVar "snapshotRoot") (EVar "snap")))) (ELit (LString "")))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "siteOf") (EVar "snap")) (EVar "s")))))))
(DTypeSig false "checkFixedNames" (TyFun (TyCon "DerivedNames") (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "Unit")))))))
(DFunDef false "checkFixedNames" ((PVar "derived") (PVar "snap") (PVar "targets") (PVar "new")) (EBlock (DoLet false false (PVar "symbols") (EApp (EVar "symbolsAmong") (EVar "targets"))) (DoLet false true (PVar "isMain") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindValue")) (EBinOp "==" (EFieldAccess (EVar "s") "syName") (ELit (LString "main")))))) (DoExpr (EMatch (ETuple (EApp (EApp (EDictApp "find") (EVar "isMain")) (EVar "symbols")) (EApp (EApp (EDictApp "find") (EApp (EVar "isExtern") (EVar "snap"))) (EVar "symbols")) (EIf (EBinOp "==" (EVar "derived") (EVar "DerivedFixed")) (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "textInstance") (EVar "snap"))) (EVar "symbols")) (EListLit))) (arm (PTuple (PCon "Some" (PVar "s")) PWild PWild) () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "fixedName"))) (ELit (LString "`main` is where a program starts, so it keeps its name"))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "siteOf") (EVar "snap")) (EVar "s"))))) (arm PWild ((GBool (EBinOp "&&" (EBinOp "==" (EVar "new") (ELit (LString "main"))) (EApp (EApp (EDictApp "any") (ELam ((PVar "s")) (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindValue")))) (EVar "symbols"))))) (EApp (EApp (EApp (EVar "refuse") (ELit (LString "fixedName"))) (ELit (LString "`main` is where a program starts, so a value called `main` would become one"))) (EListLit))) (arm (PTuple PWild (PCon "Some" (PVar "s")) PWild) () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "foreignName"))) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString "` is an `extern`, whose name the foreign side defines")))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "siteOf") (EVar "snap")) (EVar "s"))))) (arm (PTuple PWild PWild (PCons (PTuple (PVar "s") (PVar "i")) PWild)) () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "derivedText"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "i") "imInterface"))) (ELit (LString "` instance derived for `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "s") "syName")) (EFieldAccess (EVar "s") "syOwner")))) (ELit (LString "` writes the "))) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EFieldAccess (EVar "s") "syKind")))) (ELit (LString " name `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString "` into its output, so renaming it changes what the program does")))) (EListLit (EFieldAccess (EVar "i") "imSite")))) (arm PWild () (EApp (EVar "Ok") (ELit LUnit)))))))
(DTypeSig false "checkManifests" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "Unit"))))))
(DFunDef false "checkManifests" ((PVar "snap") (PVar "targets") (PVar "labels")) (EIf (EApp (EApp (EDictApp "all") (ELam ((PVar "t")) (EBinOp "/=" (EApp (EVar "kindOf") (EVar "t")) (EApp (EVar "Some") (EVar "KindEffect"))))) (EVar "targets")) (EApp (EVar "Ok") (ELit LUnit)) (EMatch (EApp (EApp (EDictApp "flatMap") (EApp (EVar "labelLines") (EVar "labels"))) (EApp (EVar "manifests") (EVar "snap"))) (arm (PList) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PVar "sites") () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "namedInManifest"))) (EBinOp "++" (EBinOp "++" (ELit (LString "a manifest names ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString " or "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "l")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "`"))))) (EVar "labels"))))) (ELit (LString ", and a rename does not edit it; change it by hand together with the sources")))) (EVar "sites"))))))
(DTypeSig false "labelLines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Site")))))
(DFunDef false "labelLines" ((PVar "labels") (PTuple (PVar "path") (PVar "text"))) (EBlock (DoLet false true (PVar "holds") (ELam ((PVar "row")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "#"))) (EApp (EVar "trim") (EVar "row")))) (EApp (EApp (EDictApp "any") (ELam ((PVar "label")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EApp (EApp (EVar "wordOffsets") (EVar "label")) (EVar "row")))))) (EVar "labels"))))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "i") (PVar "row"))) (EIf (EApp (EVar "holds") (EVar "row")) (EApp (EVar "Some") (EApp (EApp (EVar "Site") (EVar "path")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 0))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "row"))))) (EVar "None")))) (EApp (EVar "indexed") (EApp (EVar "lines") (EVar "text")))))))
(DTypeSig false "isExtern" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyCon "Bool"))))
(DFunDef false "isExtern" ((PVar "snap") (PVar "s")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EVar "takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EFieldAccess (EVar "s") "syName")))) (EApp (EVar "words") (EApp (EApp (EVar "declarationText") (EVar "snap")) (EVar "s"))))) (DoExpr (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindValue")) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "extern"))))) (EVar "before"))))))
(DTypeSig false "textInstance" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyApp (TyCon "Option") (TyTuple (TyCon "Symbol") (TyCon "Implementation"))))))
(DFunDef false "textInstance" ((PVar "snap") (PVar "s")) (EIf (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindConstructor")) (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindField"))) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "s") "syOwner")) (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EDictApp "find") (ELam ((PVar "t")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "t") "syKind") (EVar "KindType")) (EBinOp "==" (EFieldAccess (EVar "t") "syName") (EVar "owner"))) (EBinOp "==" (EFieldAccess (EVar "t") "syModule") (EFieldAccess (EVar "s") "syModule"))))) (EApp (EVar "allSymbols") (EVar "snap")))) (ELam ((PVar "holder")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "implementations") (EVar "snap")) (EVar "holder"))) (ELam ((PVar "rows")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EDictApp "find") (ELam ((PVar "i")) (EBinOp "&&" (EFieldAccess (EVar "i") "imDerived") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "i") "imInterface")))) (EListLit (ELit (LString "Debug")) (ELit (LString "Display")) (ELit (LString "Generic"))))))) (EVar "rows"))) (ELam ((PVar "shown")) (EApp (EVar "Some") (ETuple (EVar "s") (EVar "shown"))))))))))) (EVar "None")))
(DTypeSig false "checkCoverage" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "Unit"))))))))
(DFunDef false "checkCoverage" ((PVar "snap") (PVar "targets") (PVar "old") (PVar "new")) (EBlock (DoLet false false (PVar "coverage") (EApp (EVar "coverageOf") (EVar "snap"))) (DoLet false true (PVar "holds") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "text") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path")))) (DoExpr (EApp (EVar "not") (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EApp (EApp (EVar "wordOffsets") (EVar "old")) (EVar "text"))) (EApp (EMethodRef "isEmpty") (EApp (EApp (EVar "wordOffsets") (EVar "new")) (EVar "text"))))))))) (DoExpr (EMatch (ETuple (EApp (EApp (EMethodRef "filter") (EVar "holds")) (EFieldAccess (EVar "coverage") "cvUnparsed")) (EFieldAccess (EVar "coverage") "cvDependents")) (arm PWild ((GBool (EApp (EVar "not") (EFieldAccess (EVar "coverage") "cvWhole")))) (EApp (EApp (EApp (EVar "refuse") (ELit (LString "projectTooLarge"))) (ELit (LString "the project has more files than one call reads, so a use could be missed"))) (EListLit))) (arm (PTuple (PAs "paths" (PCons PWild PWild)) PWild) () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "unparsedFile"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "old"))) (ELit (LString "` or `"))) (EApp (EVar "$core.display") (EVar "new"))) (ELit (LString "` stands in a file that does not parse, so what it names there is not known")))) (EApp (EApp (EMethodRef "map") (EVar "startOfFile")) (EVar "paths")))) (arm (PTuple PWild (PCons (PVar "dir") PWild)) ((GBool (EApp (EApp (EDictApp "any") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "syPublic"))) (EApp (EVar "symbolsAmong") (EVar "targets"))))) (EApp (EApp (EApp (EVar "refuse") (ELit (LString "usedByOtherProject"))) (EBinOp "++" (EBinOp "++" (ELit (LString "the project at ")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString " depends on this one, and its uses are not searched")))) (EListLit))) (arm PWild () (EMatch (EApp (EVar "ordered") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "unknownIdentifiers") (EVar "snap")) (EVar "new"))) (EVar "targets"))) (arm (PList) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PVar "sites") () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "unknownUse"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "what these identifiers mean is not known, and they may be uses of `")) (EApp (EVar "$core.display") (EVar "old"))) (ELit (LString "` or come to mean `"))) (EApp (EVar "$core.display") (EVar "new"))) (ELit (LString "`")))) (EVar "sites")))))))))
(DTypeSig false "unknownIdentifiers" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Target") (TyApp (TyCon "List") (TyCon "Site"))))))
(DFunDef false "unknownIdentifiers" ((PVar "snap") (PVar "new") (PCon "OfLocal" (PVar "key") (PVar "name"))) (EBinOp "++" (EApp (EApp (EVar "unaccounted") (EVar "snap")) (EApp (EApp (EVar "OfLocal") (EVar "key")) (EVar "name"))) (EApp (EApp (EVar "unaccounted") (EVar "snap")) (EApp (EApp (EVar "OfLocal") (EVar "key")) (EVar "new")))))
(DFunDef false "unknownIdentifiers" ((PVar "snap") (PVar "new") (PCon "OfSymbol" (PVar "s"))) (EBlock (DoLet false false (PVar "rowAt") (EApp (EVar "rowReader") (EVar "snap"))) (DoLet false true (PVar "wordAt") (ELam ((PCon "Site" (PVar "path") (PCon "Loc" PWild (PVar "line") (PVar "col") PWild (PVar "end")))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "stringSlice") (EVar "col")) (EVar "end"))) (EApp (EApp (EVar "rowAt") (EVar "path")) (EVar "line"))))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "unaccounted") (EVar "snap")) (EApp (EVar "OfSymbol") (EVar "s"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "site")) (EBinOp "==" (EApp (EVar "wordAt") (EVar "site")) (EApp (EVar "Some") (EVar "new"))))) (EApp (EVar "leftOver") (EVar "snap")))))))
(DTypeSig false "rowReader" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "rowReader" ((PVar "snap")) (EBlock (DoLet false false (PVar "rows") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "rowsOf") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "rows")) (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "found") (EApp (EVar "arrayFromList") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "lines")) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path"))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "found")) (EVar "rows"))) (DoExpr (EVar "found"))))))) (DoExpr (ELam ((PVar "path") (PVar "line")) (EApp (EApp (EVar "arrayGet") (EBinOp "-" (EVar "line") (ELit (LInt 1)))) (EApp (EVar "rowsOf") (EVar "path")))))))
(DTypeSig false "startOfFile" (TyFun (TyCon "String") (TyCon "Site")))
(DFunDef false "startOfFile" ((PVar "path")) (EApp (EApp (EVar "Site") (EVar "path")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 1))) (ELit (LInt 0)))))
(DTypeSig false "spaceOf" (TyFun (TyCon "SymbolKind") (TyCon "Int")))
(DFunDef false "spaceOf" ((PCon "KindValue")) (ELit (LInt 0)))
(DFunDef false "spaceOf" ((PCon "KindMethod")) (ELit (LInt 0)))
(DFunDef false "spaceOf" ((PCon "KindType")) (ELit (LInt 1)))
(DFunDef false "spaceOf" ((PCon "KindInterface")) (ELit (LInt 1)))
(DFunDef false "spaceOf" ((PCon "KindConstructor")) (ELit (LInt 2)))
(DFunDef false "spaceOf" ((PCon "KindEffect")) (ELit (LInt 3)))
(DFunDef false "spaceOf" ((PCon "KindField")) (ELit (LInt 4)))
(DTypeSig false "namespaceOf" (TyFun (TyCon "SymbolKind") (TyCon "String")))
(DFunDef false "namespaceOf" ((PCon "KindType")) (EVar "nsTy"))
(DFunDef false "namespaceOf" ((PCon "KindInterface")) (EVar "nsTy"))
(DFunDef false "namespaceOf" ((PCon "KindConstructor")) (EVar "nsCtor"))
(DFunDef false "namespaceOf" ((PCon "KindEffect")) (EVar "nsEffect"))
(DFunDef false "namespaceOf" ((PCon "KindField")) (EVar "nsField"))
(DFunDef false "namespaceOf" (PWild) (ELit (LString "")))
(DTypeSig false "checkClash" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "Unit"))))))
(DFunDef false "checkClash" ((PVar "snap") (PVar "targets") (PVar "new")) (EBlock (DoLet false false (PVar "symbols") (EApp (EVar "symbolsAmong") (EVar "targets"))) (DoLet false false (PVar "taken") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EBinOp "==" (EFieldAccess (EVar "s") "syName") (EVar "new")))) (EApp (EVar "allSymbols") (EVar "snap")))) (DoLet false true (PVar "clashes") (ELam ((PVar "s")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "t")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "t") "syModule") (EFieldAccess (EVar "s") "syModule")) (EBinOp "==" (EApp (EVar "spaceOf") (EFieldAccess (EVar "t") "syKind")) (EApp (EVar "spaceOf") (EFieldAccess (EVar "s") "syKind")))) (EBinOp "||" (EBinOp "/=" (EFieldAccess (EVar "s") "syKind") (EVar "KindField")) (EBinOp "==" (EFieldAccess (EVar "t") "syOwner") (EFieldAccess (EVar "s") "syOwner")))))) (EVar "taken")))) (DoLet false true (PVar "reserved") (ELam ((PVar "s")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "t")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "t") "syModule") (ELit (LString "core"))) (EBinOp "==" (EFieldAccess (EVar "t") "syKind") (EFieldAccess (EVar "s") "syKind"))) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindConstructor")) (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindInterface")))))) (EVar "taken")))) (DoLet false true (PVar "isBuiltin") (ELam ((PVar "s")) (EApp (EApp (EVar "isBuiltinName") (EApp (EVar "namespaceOf") (EFieldAccess (EVar "s") "syKind"))) (EVar "new")))) (DoExpr (EMatch (ETuple (EApp (EApp (EDictApp "flatMap") (EVar "clashes")) (EVar "symbols")) (EApp (EApp (EDictApp "flatMap") (EVar "reserved")) (EVar "symbols"))) (arm PWild ((GBool (EApp (EApp (EDictApp "any") (EVar "isBuiltin")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EBinOp "/=" (EFieldAccess (EVar "s") "syKind") (EVar "KindField")))) (EVar "symbols"))))) (EApp (EApp (EApp (EVar "refuse") (ELit (LString "clash"))) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "new"))) (ELit (LString "` is a name of the language itself, which a module cannot declare")))) (EListLit))) (arm (PTuple (PCons (PVar "t") PWild) PWild) () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "clash"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "t") "syModule"))) (ELit (LString "` already declares the "))) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EFieldAccess (EVar "t") "syKind")))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EVar "new"))) (ELit (LString "`")))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "siteOf") (EVar "snap")) (EVar "t"))))) (arm (PTuple PWild (PCons (PVar "t") PWild)) () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "clash"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the prelude declares the ")) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EFieldAccess (EVar "t") "syKind")))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EVar "new"))) (ELit (LString "`, and a module cannot declare it again")))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "siteOf") (EVar "snap")) (EVar "t"))))) (arm PWild () (EApp (EVar "Ok") (ELit LUnit)))))))
(DTypeSig false "checkAliases" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "Unit"))))))
(DFunDef false "checkAliases" ((PVar "snap") (PVar "targets") (PVar "new")) (EBlock (DoLet false false (PVar "rowAt") (EApp (EVar "rowReader") (EVar "snap"))) (DoLet false true (PVar "textAfter") (ELam ((PCon "Site" (PVar "path") (PCon "Loc" PWild (PVar "line") PWild PWild (PVar "end")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "end")) (EApp (EVar "stringLength") (EVar "row"))) (EVar "row")))) (EApp (EApp (EVar "rowAt") (EVar "path")) (EVar "line"))))) (DoLet false true (PVar "isAlias") (ELam ((PVar "site")) (EMatch (EApp (EVar "textAfter") (EVar "site")) (arm (PCon "Some" (PVar "rest")) () (EBinOp "==" (EApp (EApp (EVar "take") (ELit (LInt 1))) (EApp (EApp (EVar "wordOffsets") (EBinOp "++" (EBinOp "++" (ELit (LString "as ")) (EApp (EVar "$core.display") (EVar "new"))) (ELit (LString "")))) (EApp (EVar "trim") (EVar "rest")))) (EListLit (ELit (LInt 0))))) (arm (PCon "None") () (EVar "False"))))) (DoLet false false (PVar "imports") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "t")) (EFieldAccess (EApp (EApp (EApp (EVar "references") (EVar "snap")) (EVar "False")) (EVar "t")) "rfImports"))) (EVar "targets"))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filter") (EVar "isAlias")) (EVar "imports")) (arm (PList) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PVar "sites") () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "clash"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "an import gives it the name `")) (EApp (EVar "$core.display") (EVar "new"))) (ELit (LString "` already; take the `as "))) (EApp (EVar "$core.display") (EVar "new"))) (ELit (LString "` away first")))) (EVar "sites")))))))
(DTypeSig false "checkFields" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyApp (TyCon "List") (TyCon "Site")))))))
(DFunDef false "checkFields" ((PVar "snap") (PVar "targets") (PVar "new")) (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindField")))) (EApp (EVar "symbolsAmong") (EVar "targets"))) (arm (PList) () (EApp (EVar "Ok") (EListLit))) (arm (PCons (PVar "s") PWild) () (EBlock (DoLet false true (PVar "others") (ELam ((PVar "name")) (EBinOp "|>" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "t")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "t") "syKind") (EVar "KindField")) (EBinOp "==" (EFieldAccess (EVar "t") "syName") (EVar "name"))) (EBinOp "/=" (EFieldAccess (EVar "t") "syOrdinal") (EFieldAccess (EVar "s") "syOrdinal"))))) (EApp (EVar "allSymbols") (EVar "snap"))) (EApp (EApp (EVar "reachedWith") (EVar "snap")) (EVar "s"))))) (DoLet false false (PVar "sites") (EApp (EMethodRef "filterMap") (EApp (EVar "siteOf") (EVar "snap")))) (DoLet false false (PVar "found") (EApp (EApp (EApp (EVar "references") (EVar "snap")) (EVar "False")) (EApp (EVar "OfSymbol") (EVar "s")))) (DoExpr (EIf (EBinOp "==" (EVar "new") (EVar "refField")) (EApp (EApp (EApp (EVar "refuse") (ELit (LString "undecidedField"))) (EBinOp "++" (EBinOp "++" (ELit (LString "`.")) (EApp (EVar "$core.display") (EVar "refField"))) (ELit (LString "` also reads a `Ref`, so a use of the renamed field would mean that one wherever the record's type is not written")))) (EApp (EApp (EMethodRef "filter") (EApp (EVar "followsDot") (EVar "snap"))) (EFieldAccess (EVar "found") "rfSites"))) (EMatch (EApp (EVar "others") (EVar "new")) (arm (PList) () (EApp (EVar "Ok") (EFieldAccess (EVar "found") "rfPossible"))) (arm (PVar "ts") () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "undecidedField"))) (EBinOp "++" (EBinOp "++" (ELit (LString "a file that reaches this record reaches another field `")) (EApp (EVar "$core.display") (EVar "new"))) (ELit (LString "`, and which one a use reads would depend on the record's type")))) (EApp (EVar "sites") (EVar "ts")))))))))))
(DTypeSig false "editsOf" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyApp (TyCon "List") (TyCon "FileEdit")))))))))
(DFunDef false "editsOf" ((PVar "snap") (PVar "targets") (PVar "old") (PVar "new") (PVar "read")) (EBlock (DoLet false false (PVar "found") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "references") (EVar "snap")) (EVar "True"))) (EVar "targets"))) (DoLet false false (PVar "unplaced") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "rfUnplaced"))) (EVar "found"))) (DoLet false false (PVar "byFile") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PAs "site" (PCon "Site" (PVar "path") PWild))) (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EBinOp "::" (EVar "site") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "byFile"))))) (EVar "byFile")))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EBinOp "++" (EFieldAccess (EVar "r") "rfSites") (EFieldAccess (EVar "r") "rfImports")))) (EVar "found")) (EVar "read")))) (DoLet false false (PVar "isField") (EApp (EApp (EDictApp "any") (ELam ((PVar "t")) (EBinOp "==" (EApp (EVar "kindOf") (EVar "t")) (EApp (EVar "Some") (EVar "KindField"))))) (EVar "targets"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "unplaced"))) (EApp (EApp (EApp (EVar "refuse") (ELit (LString "unplacedUse"))) (EBinOp "++" (EBinOp "++" (ELit (LString "uses of `")) (EApp (EVar "$core.display") (EVar "old"))) (ELit (LString "` in these declarations cannot be told from another name there")))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "unplaced"))) (EIf (EBinOp "==" (EApp (EVar "H.size") (EVar "byFile")) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "refuse") (ELit (LString "unplacedUse"))) (EBinOp "++" (EBinOp "++" (ELit (LString "the place where `")) (EApp (EVar "$core.display") (EVar "old"))) (ELit (LString "` is bound is not known")))) (EListLit)) (EApp (EApp (EVar "traverseResult") (ELam ((PVar "path")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fileEdits") (EVar "snap")) (EVar "isField")) (EVar "old")) (EVar "new")) (EVar "path")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "byFile")))))) (EApp (EVar "sort") (EApp (EVar "H.keys") (EVar "byFile")))))))))
(DTypeSig false "traverseResult" (TyFun (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyVar "b"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyApp (TyCon "List") (TyVar "b"))))))
(DFunDef false "traverseResult" (PWild (PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "traverseResult" ((PVar "f") (PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "f") (EVar "x"))) (ELam ((PVar "y")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverseResult") (EVar "f")) (EVar "xs"))) (ELam ((PVar "ys")) (EApp (EVar "Ok") (EBinOp "::" (EVar "y") (EVar "ys"))))))))
(DTypeSig false "fileEdits" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "FileEdit")))))))))
(DFunDef false "fileEdits" ((PVar "snap") (PVar "isField") (PVar "old") (PVar "new") (PVar "path") (PVar "sites")) (EBlock (DoLet false false (PVar "text") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path")))) (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "text"))) (DoLet false false (PVar "written") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "startKey") (EFieldAccess (EVar "t") "tkLoc"))) (EFieldAccess (EVar "t") "tkText")) (EVar "written")))) (EApp (EVar "codeTokens") (EVar "text")))) (DoLet false false (PVar "puns") (EApp (EApp (EApp (EVar "punPlaces") (EVar "snap")) (EVar "path")) (EVar "old"))) (DoLet false true (PVar "part") (ELam ((PCon "Site" PWild (PAs "loc" (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EVar "sl")) (EVar "sc"))) (ELam ((PVar "from")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EVar "el")) (EVar "ec"))) (ELam ((PVar "to")) (EApp (EVar "Some") (ETuple (EVar "from") (EVar "to") (EApp (EApp (EApp (EApp (EApp (EVar "replacementAt") (EVar "isField")) (EVar "puns")) (EVar "old")) (EVar "new")) (EVar "loc")))))))))) (DoLet false true (PVar "known") (ELam ((PCon "Site" PWild (PVar "loc"))) (EApp (EApp (EVar "hmGet") (EApp (EVar "startKey") (EVar "loc"))) (EVar "written")))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EApp (EVar "isNone") (EApp (EVar "known") (EVar "s"))))) (EVar "sites")) (arm (PList) () (EBlock (DoLet false false (PVar "own") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EBinOp "==" (EApp (EVar "known") (EVar "s")) (EApp (EVar "Some") (EVar "old"))))) (EVar "sites"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "editFile") (EVar "path")) (EVar "text")) (EApp (EVar "unique") (EApp (EApp (EMethodRef "filterMap") (EVar "part")) (EVar "own")))) (arm (PCon "Ok" (PVar "edit")) () (EApp (EVar "Ok") (EVar "edit"))) (arm (PCon "Err" PWild) () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "unplacedUse"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the uses of `")) (EApp (EVar "$core.display") (EVar "old"))) (ELit (LString "` in "))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " overlap")))) (EVar "sites"))))))) (arm (PVar "lost") () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "unplacedUse"))) (EBinOp "++" (EBinOp "++" (ELit (LString "a use of `")) (EApp (EVar "$core.display") (EVar "old"))) (ELit (LString "` is not at a word of its own")))) (EVar "lost")))))))
(DTypeSig false "startKey" (TyFun (TyCon "Loc") (TyCon "String")))
(DFunDef false "startKey" ((PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString ""))))
(DTypeSig false "replacementAt" (TyFun (TyCon "Bool") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "String")))))))
(DFunDef false "replacementAt" ((PVar "isField") (PVar "puns") (PVar "old") (PVar "new") (PVar "loc")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EApp (EVar "startKey") (EVar "loc"))) (EVar "puns"))) (EVar "new") (EIf (EVar "isField") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "new"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "old"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "old"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "new"))) (ELit (LString ""))))))
(DTypeSig false "punPlaces" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "punPlaces" ((PVar "snap") (PVar "path") (PVar "old")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "u")) (EMatch (EFieldAccess (EVar "u") "luAt") (arm (PCon "Some" (PVar "loc")) () (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "startKey") (EVar "loc"))) (ELit LUnit)) (EVar "table"))) (arm (PCon "None") () (ELit LUnit))))) (EApp (EApp (EApp (EVar "looseUsesNamed") (EApp (EVar "packedIndexOf") (EVar "snap"))) (EVar "path")) (EVar "old")))) (DoExpr (EVar "table"))))
(DData Private "Occurrence" () ((variant "Occurrence" (ConPos (TyCon "Loc") (TyCon "String")))) ())
(DData Private "Renaming" () ((variant "Renaming" (ConNamed (field "reNames" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "reOld" (TyCon "String")) (field "reNew" (TyCon "String")) (field "reIsField" (TyCon "Bool")) (field "reByUse" (TyCon "Bool")) (field "reEdited" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "reTargets" (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyCon "Unit"))) (field "reOwners" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "reFiles" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "FileEdit")))))) ())
(DTypeSig false "renamingOf" (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyCon "Renaming"))))))
(DFunDef false "renamingOf" ((PVar "targets") (PTuple (PVar "old") (PVar "new")) (PVar "byUse") (PVar "edits")) (EBlock (DoLet false false (PVar "names") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "owners") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "files") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "edited") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "ordinals") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "s") "syOrdinal")) (ELit LUnit)) (EVar "ordinals")))) (EApp (EVar "symbolsAmong") (EVar "targets")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "e")) (EApp (EApp (EDictApp "each") (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "siteText") (EApp (EApp (EVar "Site") (EFieldAccess (EVar "e") "fePath")) (EFieldAccess (EVar "t") "teAt")))) (ELit LUnit)) (EVar "edited")))) (EFieldAccess (EVar "e") "feEdits")))) (EVar "edits"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "keyOf") (EVar "t"))) (EApp (EApp (EVar "renamedKey") (EVar "new")) (EApp (EVar "keyOf") (EVar "t")))) (EVar "names")))) (EVar "targets"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "s")) (EIf (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindType")) (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindInterface"))) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "s") "syModule")) (ELit LUnit)) (EVar "owners")) (ELit LUnit)))) (EApp (EVar "symbolsAmong") (EVar "targets")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "e")) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "e") "fePath")) (EVar "e")) (EVar "files")))) (EVar "edits"))) (DoExpr (ERecordCreate "Renaming" ((fa "reNames" (EVar "names")) (fa "reOld" (EVar "old")) (fa "reNew" (EVar "new")) (fa "reIsField" (EApp (EApp (EDictApp "any") (ELam ((PVar "t")) (EBinOp "==" (EApp (EVar "kindOf") (EVar "t")) (EApp (EVar "Some") (EVar "KindField"))))) (EVar "targets"))) (fa "reByUse" (EVar "byUse")) (fa "reEdited" (EVar "edited")) (fa "reTargets" (EVar "ordinals")) (fa "reOwners" (EVar "owners")) (fa "reFiles" (EVar "files")))))))
(DTypeSig false "renamedKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "renamedKey" ((PVar "new") (PVar "key")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\t"))) (EVar "key")) (arm (PCons (PVar "mid") (PCons (PVar "ns") (PCons PWild (PVar "rest")))) () (EApp (EApp (EVar "join") (ELit (LString "\t"))) (EBinOp "::" (EVar "mid") (EBinOp "::" (EVar "ns") (EBinOp "::" (EVar "new") (EVar "rest")))))) (arm PWild () (EVar "key"))))
(DTypeSig false "keyAfter" (TyFun (TyCon "Renaming") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "keyAfter" ((PVar "r") (PVar "path") (PVar "at") (PVar "key")) (EBlock (DoLet false false (PVar "isOldField") (EBinOp "&&" (EFieldAccess (EVar "r") "reIsField") (EApp (EApp (EVar "endsWith") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\t")) (EApp (EVar "$core.display") (EVar "nsField"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "reOld"))) (ELit (LString "")))) (EVar "key")))) (DoLet false false (PVar "isEdited") (EMatch (EVar "at") (arm (PCon "Some" (PVar "loc")) () (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EApp (EVar "siteText") (EApp (EApp (EVar "Site") (EVar "path")) (EVar "loc")))) (EFieldAccess (EVar "r") "reEdited")))) (arm (PCon "None") () (EVar "False")))) (DoExpr (EIf (EBinOp "&&" (EFieldAccess (EVar "r") "reByUse") (EVar "isOldField")) (EApp (EApp (EVar "filed") (EVar "r")) (EIf (EVar "isEdited") (EApp (EApp (EVar "renamedKey") (EFieldAccess (EVar "r") "reNew")) (EVar "key")) (EVar "key"))) (EMatch (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "r") "reNames")) (arm (PCon "Some" (PVar "renamed")) () (EVar "renamed")) (arm (PCon "None") () (EIf (EBinOp "&&" (EVar "isOldField") (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "r") "reFiles")))) (EApp (EApp (EVar "renamedKey") (EFieldAccess (EVar "r") "reNew")) (EVar "key")) (EVar "key"))))))))
(DTypeSig false "filed" (TyFun (TyCon "Renaming") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "filed" ((PVar "r") (PVar "key")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\t"))) (EVar "key")) (arm (PList PWild (PVar "ns") (PVar "name")) ((GBool (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "r") "reByUse") (EBinOp "==" (EVar "ns") (EVar "nsField"))) (EBinOp "||" (EBinOp "==" (EVar "name") (EFieldAccess (EVar "r") "reOld")) (EBinOp "==" (EVar "name") (EFieldAccess (EVar "r") "reNew")))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "?ext\t")) (EApp (EVar "$core.display") (EVar "ns"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (arm PWild () (EVar "key"))))
(DTypeSig false "verified" (TyFun (TyCon "String") (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "Unit"))))))))))
(DFunDef false "verified" ((PVar "stdlibDir") (PVar "snap") (PVar "targets") (PVar "names") (PVar "byUse") (PVar "edits")) (EBlock (DoLet false false (PVar "texts") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "e")) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "e") "fePath")) (EFieldAccess (EVar "e") "feAfter")) (EVar "texts")))) (EVar "edits"))) (DoLet false false (PVar "after") (EApp (EApp (EApp (EVar "withTexts") (EVar "stdlibDir")) (EVar "texts")) (EVar "snap"))) (DoLet false false (PVar "r") (EApp (EApp (EApp (EApp (EVar "renamingOf") (EVar "targets")) (EVar "names")) (EVar "byUse")) (EVar "edits"))) (DoLet false false (PVar "before") (EFieldAccess (EApp (EVar "coverageOf") (EVar "snap")) "cvUnparsed")) (DoLet false false (PVar "broken") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "path")))) (EVar "before"))))) (EFieldAccess (EApp (EVar "coverageOf") (EVar "after")) "cvUnparsed"))) (DoExpr (EMatch (EVar "broken") (arm (PList) ((GBool (EBinOp "/=" (EApp (EMethodRef "length") (EApp (EVar "leftOver") (EVar "after"))) (EApp (EMethodRef "length") (EApp (EVar "leftOver") (EVar "snap")))))) (EApp (EApp (EApp (EVar "refuse") (ELit (LString "changesMeaning"))) (ELit (LString "in the renamed source, identifiers on these lines would have no meaning or more than one"))) (EApp (EApp (EVar "linesBeyond") (EApp (EVar "leftOver") (EVar "snap"))) (EApp (EVar "leftOver") (EVar "after"))))) (arm (PList) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sameOccurrences") (EVar "snap")) (EVar "after")) (EVar "r"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sameLooseUses") (EVar "snap")) (EVar "after")) (EVar "r"))) (ELam (PWild) (EApp (EApp (EApp (EVar "sameDeclarations") (EVar "snap")) (EVar "after")) (EVar "r"))))))) (arm (PVar "paths") () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "wouldNotParse"))) (ELit (LString "the renamed source would not parse"))) (EApp (EApp (EMethodRef "map") (EVar "startOfFile")) (EVar "paths"))))))))
(DTypeSig false "linesBeyond" (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyCon "List") (TyCon "Site")))))
(DFunDef false "linesBeyond" ((PVar "before") (PVar "now")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "keyAt") (ELam ((PCon "Site" (PVar "path") (PVar "loc"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "lineOf") (EVar "loc"))))) (ELit (LString ""))))) (DoLet false true (PVar "tally") (ELam ((PVar "n")) (ELam ((PVar "site")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "keyAt") (EVar "site"))) (EBinOp "+" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "hmGet") (EApp (EVar "keyAt") (EVar "site"))) (EVar "table"))) (EVar "n"))) (EVar "table"))))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "tally") (EUnOp "-" (ELit (LInt 1))))) (EVar "before"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "tally") (ELit (LInt 1)))) (EVar "now"))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PAs "site" (PCon "Site" (PVar "path") (PVar "loc")))) (EIf (EBinOp ">" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "hmGet") (EApp (EVar "keyAt") (EVar "site"))) (EVar "table"))) (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EVar "Site") (EVar "path")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EApp (EVar "lineOf") (EVar "loc"))) (ELit (LInt 0))) (EApp (EVar "lineOf") (EVar "loc"))) (ELit (LInt 0))))) (EVar "None")))) (EVar "now")))))
(DTypeAlias false "Lines" () (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "TextEdit"))))
(DTypeSig false "linesOf" (TyFun (TyCon "FileEdit") (TyCon "Lines")))
(DFunDef false "linesOf" ((PVar "edit")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "e")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "lineOf") (EFieldAccess (EVar "e") "teAt"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "line")) (EBinOp "::" (EVar "e") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "line")) (EVar "table"))))) (EVar "table")))))) (EFieldAccess (EVar "edit") "feEdits"))) (DoExpr (EVar "table"))))
(DTypeSig false "lineOf" (TyFun (TyCon "Loc") (TyCon "Int")))
(DFunDef false "lineOf" ((PCon "Loc" PWild (PVar "line") PWild PWild PWild)) (EVar "line"))
(DTypeSig false "colAfter" (TyFun (TyCon "Lines") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "colAfter" ((PVar "rows") (PVar "line") (PVar "col")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "e")) (EBlock (DoLet false false (PCon "Loc" PWild PWild PWild PWild (PVar "end")) (EFieldAccess (EVar "e") "teAt")) (DoExpr (EBinOp "<=" (EVar "end") (EVar "col")))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "line")) (EVar "rows"))))) (DoExpr (EBinOp "+" (EVar "col") (EApp (EDictApp "sum") (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EBinOp "-" (EApp (EVar "stringLength") (EFieldAccess (EVar "e") "teNew")) (EBinOp "-" (EFieldAccess (EVar "e") "teTo") (EFieldAccess (EVar "e") "teFrom"))))) (EVar "before")))))))
(DTypeSig false "placeAfter" (TyFun (TyCon "Renaming") (TyFun (TyCon "Lines") (TyFun (TyCon "Loc") (TyCon "Loc")))))
(DFunDef false "placeAfter" ((PVar "r") (PVar "rows") (PAs "loc" (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")))) (EMatch (EApp (EApp (EVar "editAt") (EVar "rows")) (EVar "loc")) (arm (PCon "Some" (PVar "e")) () (EBlock (DoLet false false (PVar "word") (EIf (EBinOp "&&" (EFieldAccess (EVar "r") "reIsField") (EBinOp "/=" (EFieldAccess (EVar "e") "teNew") (EFieldAccess (EVar "r") "reNew"))) (EFieldAccess (EVar "r") "reOld") (EFieldAccess (EVar "r") "reNew"))) (DoLet false false (PVar "end") (EBinOp "+" (EApp (EApp (EApp (EVar "colAfter") (EVar "rows")) (EVar "sl")) (EVar "sc")) (EApp (EVar "stringLength") (EFieldAccess (EVar "e") "teNew")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "sl")) (EBinOp "-" (EVar "end") (EApp (EVar "stringLength") (EVar "word")))) (EVar "sl")) (EVar "end"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "sl")) (EApp (EApp (EApp (EVar "colAfter") (EVar "rows")) (EVar "sl")) (EVar "sc"))) (EVar "el")) (EApp (EApp (EApp (EVar "colAfter") (EVar "rows")) (EVar "el")) (EVar "ec"))))))
(DTypeSig false "editAt" (TyFun (TyCon "Lines") (TyFun (TyCon "Loc") (TyApp (TyCon "Option") (TyCon "TextEdit")))))
(DFunDef false "editAt" ((PVar "rows") (PVar "loc")) (EApp (EApp (EDictApp "find") (ELam ((PVar "e")) (EBinOp "==" (EApp (EVar "startKey") (EFieldAccess (EVar "e") "teAt")) (EApp (EVar "startKey") (EVar "loc"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EApp (EVar "lineOf") (EVar "loc"))) (EVar "rows")))))
(DTypeSig false "spanKey" (TyFun (TyCon "Loc") (TyCon "String")))
(DFunDef false "spanKey" ((PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sl"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "sc"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "el"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "ec"))) (ELit (LString ""))))
(DTypeSig false "sameOccurrences" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Renaming") (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "Unit"))))))
(DFunDef false "sameOccurrences" ((PVar "snap") (PVar "after") (PVar "r")) (EBlock (DoLet false false (PVar "before") (EApp (EVar "packedTexts") (EApp (EVar "packedIndexOf") (EVar "snap")))) (DoLet false false (PVar "now") (EApp (EVar "packedTexts") (EApp (EVar "packedIndexOf") (EVar "after")))) (DoLet false false (PVar "numbers") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "n") (PVar "text"))) (EApp (EApp (EApp (EVar "hmSet") (EVar "text")) (EVar "n")) (EVar "numbers")))) (EApp (EVar "indexed") (EApp (EMethodRef "toList") (EVar "now"))))) (DoLet false false (PVar "same") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "key")) (EApp (EApp (EVar "optionOr") (EUnOp "-" (ELit (LInt 1)))) (EApp (EApp (EVar "hmGet") (EVar "key")) (EVar "numbers"))))) (EApp (EMethodRef "toList") (EVar "before"))))) (DoLet false true (PVar "agree") (ELam ((PCon "TokenRow" (PVar "a") (PVar "i"))) (ELam ((PCon "TokenRow" (PVar "b") (PVar "j"))) (EBinOp "&&" (EBinOp "==" (EVar "a") (EVar "b")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "same")) (EVar "j")))))) (DoLet false true (PVar "check") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "xs") (EApp (EApp (EVar "tokenRowsIn") (EApp (EVar "packedIndexOf") (EVar "snap"))) (EVar "path"))) (DoLet false false (PVar "ys") (EApp (EApp (EVar "tokenRowsIn") (EApp (EVar "packedIndexOf") (EVar "after"))) (EVar "path"))) (DoExpr (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "r") "reFiles")) (arm (PCon "None") ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "length") (EVar "xs")) (EApp (EMethodRef "length") (EVar "ys"))) (EApp (EApp (EDictApp "all") (ELam ((PTuple (PVar "x") (PVar "y"))) (EApp (EApp (EVar "agree") (EVar "x")) (EVar "y")))) (EApp (EApp (EVar "zip") (EVar "xs")) (EVar "ys")))))) (EApp (EVar "Ok") (ELit LUnit))) (arm (PVar "edit") () (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "optionOrElse") (EVar "hmNew")) (EApp (EApp (EMethodRef "map") (EVar "linesOf")) (EVar "edit")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "sameRows") (ETuple (EVar "snap") (EVar "after"))) (EVar "r")) (EVar "path")) (EVar "rows")) (EApp (EApp (EMethodRef "map") (ELam ((PCon "TokenRow" (PVar "loc") (PVar "k"))) (EApp (EApp (EVar "Occurrence") (EVar "loc")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "before"))))) (EVar "xs"))) (EApp (EApp (EMethodRef "map") (ELam ((PCon "TokenRow" (PVar "loc") (PVar "k"))) (EApp (EApp (EVar "Occurrence") (EVar "loc")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "now"))))) (EVar "ys"))))))))))) (DoExpr (EApp (EApp (EVar "firstRefusal") (EVar "check")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scPath"))) (EApp (EVar "projectSources") (EVar "snap")))))))
(DTypeSig false "firstRefusal" (TyFun (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "Unit")))))
(DFunDef false "firstRefusal" (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "firstRefusal" ((PVar "check") (PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "check") (EVar "x"))) (ELam (PWild) (EApp (EApp (EVar "firstRefusal") (EVar "check")) (EVar "xs")))))
(DTypeSig false "labelsOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Renaming") (TyFun (TyCon "String") (TyFun (TyCon "Lines") (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "LooseUse"))))))))
(DFunDef false "labelsOf" ((PVar "snap") (PVar "r") (PVar "path") (PVar "rows")) (EBlock (DoLet false false (PVar "label") (EIf (EFieldAccess (EVar "r") "reIsField") (EFieldAccess (EVar "r") "reNew") (EFieldAccess (EVar "r") "reOld"))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "u")) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "u") "luAt")) (ELam ((PVar "loc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "editAt") (EVar "rows")) (EVar "loc"))) (ELam ((PVar "edit")) (ELet false (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild) (EFieldAccess (EVar "edit") "teAt") (ELet false (PVar "start") (EApp (EApp (EApp (EVar "colAfter") (EVar "rows")) (EVar "line")) (EVar "col")) (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "line")) (EVar "start")) (EVar "line")) (EBinOp "+" (EVar "start") (EApp (EVar "stringLength") (EVar "label")))) (EVar "u"))))))))))) (EApp (EApp (EApp (EVar "looseUsesNamed") (EApp (EVar "packedIndexOf") (EVar "snap"))) (EVar "path")) (EFieldAccess (EVar "r") "reOld"))))))
(DTypeSig false "sameRows" (TyFun (TyTuple (TyCon "Snapshot") (TyCon "Snapshot")) (TyFun (TyCon "Renaming") (TyFun (TyCon "String") (TyFun (TyCon "Lines") (TyFun (TyApp (TyCon "List") (TyCon "Occurrence")) (TyFun (TyApp (TyCon "List") (TyCon "Occurrence")) (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "Unit")))))))))
(DFunDef false "sameRows" ((PTuple (PVar "snap") (PVar "after")) (PVar "r") (PVar "path") (PVar "rows") (PVar "before") (PVar "now")) (EBlock (DoLet false false (PVar "held") (EApp (EVar "byPlace") (EApp (EApp (EMethodRef "map") (ELam ((PCon "Occurrence" (PVar "loc") (PVar "key"))) (ETuple (EApp (EVar "spanKey") (EVar "loc")) (EApp (EApp (EVar "filed") (EVar "r")) (EVar "key"))))) (EVar "now")))) (DoLet false false (PVar "labels") (EApp (EVar "byPlace") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "loc") (PVar "u"))) (ETuple (EApp (EVar "spanKey") (EVar "loc")) (EApp (EApp (EVar "filed") (EVar "r")) (EApp (EApp (EApp (EApp (EVar "keyAfter") (EVar "r")) (EVar "path")) (EFieldAccess (EVar "u") "luAt")) (EFieldAccess (EVar "u") "luKey")))))) (EApp (EApp (EApp (EApp (EVar "labelsOf") (EVar "snap")) (EVar "r")) (EVar "path")) (EVar "rows"))))) (DoLet false false (PVar "moved") (EApp (EApp (EMethodRef "map") (ELam ((PCon "Occurrence" (PVar "loc") (PVar "key"))) (ETuple (EVar "loc") (EApp (EVar "spanKey") (EApp (EApp (EApp (EVar "placeAfter") (EVar "r")) (EVar "rows")) (EVar "loc"))) (EVar "key") (EApp (EApp (EVar "filed") (EVar "r")) (EApp (EApp (EApp (EApp (EVar "keyAfter") (EVar "r")) (EVar "path")) (EApp (EVar "Some") (EVar "loc"))) (EVar "key")))))) (EVar "before"))) (DoLet false false (PVar "wanted") (EApp (EVar "byPlace") (EApp (EApp (EMethodRef "map") (ELam ((PTuple PWild (PVar "at") PWild (PVar "key"))) (ETuple (EVar "at") (EVar "key")))) (EVar "moved")))) (DoLet false true (PVar "has") (ELam ((PVar "table")) (ELam ((PVar "at")) (ELam ((PVar "key")) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "key")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "at")) (EVar "table")))))))) (DoLet false false (PVar "lost") (EApp (EApp (EDictApp "find") (ELam ((PTuple PWild (PVar "at") PWild (PVar "key"))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "has") (EVar "held")) (EVar "at")) (EVar "key"))))) (EVar "moved"))) (DoLet false true (PVar "isNewcomer") (ELam ((PCon "Occurrence" (PVar "loc") (PVar "key"))) (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EApp (EVar "has") (EVar "wanted")) (EApp (EVar "spanKey") (EVar "loc"))) (EApp (EApp (EVar "filed") (EVar "r")) (EVar "key"))) (EApp (EApp (EApp (EVar "has") (EVar "labels")) (EApp (EVar "spanKey") (EVar "loc"))) (EApp (EApp (EVar "filed") (EVar "r")) (EVar "key"))))))) (DoExpr (EMatch (ETuple (EVar "lost") (EApp (EApp (EDictApp "find") (EVar "isNewcomer")) (EVar "now"))) (arm (PTuple (PCon "Some" (PTuple (PVar "loc") (PVar "at") (PVar "was") (PVar "key"))) PWild) () (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "captured") (ETuple (EVar "snap") (EVar "after"))) (EVar "r")) (EApp (EApp (EVar "Site") (EVar "path")) (EVar "loc"))) (EVar "was")) (EVar "key")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "at")) (EVar "held")))))) (arm (PTuple PWild (PCon "Some" (PCon "Occurrence" (PVar "loc") (PVar "key")))) () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "changesMeaning"))) (EBinOp "++" (EBinOp "++" (ELit (LString "in the renamed source, this line would name ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "keyText") (EVar "after")) (EVar "key")))) (ELit (LString ", which it does not now")))) (EListLit (EApp (EApp (EVar "Site") (EVar "path")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EApp (EVar "lineOf") (EVar "loc"))) (ELit (LInt 0))) (EApp (EVar "lineOf") (EVar "loc"))) (ELit (LInt 0))))))) (arm PWild () (EApp (EVar "Ok") (ELit LUnit)))))))
(DTypeSig false "byPlace" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "byPlace" ((PVar "pairs")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "at") (PVar "key"))) (EApp (EApp (EApp (EVar "hmSet") (EVar "at")) (EBinOp "::" (EVar "key") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "at")) (EVar "table"))))) (EVar "table")))) (EVar "pairs"))) (DoExpr (EVar "table"))))
(DTypeSig false "captured" (TyFun (TyTuple (TyCon "Snapshot") (TyCon "Snapshot")) (TyFun (TyCon "Renaming") (TyFun (TyCon "Site") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Refusal"))))))))
(DFunDef false "captured" ((PTuple (PVar "snap") (PVar "after")) (PVar "r") (PVar "site") (PVar "was") (PVar "wanted") (PVar "now")) (EBlock (DoLet false false (PVar "others") (EApp (EVar "unique") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "wanted")))) (EVar "now")))) (DoLet false false (PVar "instead") (EMatch (EVar "others") (arm (PList) () (ELit (LString "nothing"))) (arm (PVar "keys") () (EApp (EApp (EVar "join") (ELit (LString " or "))) (EApp (EApp (EMethodRef "map") (EApp (EVar "keyText") (EVar "after"))) (EVar "keys")))))) (DoLet false true (PVar "isRenamed") (ELam ((PVar "key")) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "key")))) (EApp (EVar "H.values") (EFieldAccess (EVar "r") "reNames"))))) (DoLet false false (PVar "why") (EIf (EBinOp "/=" (EVar "was") (EVar "wanted")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "written `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "reNew"))) (ELit (LString "`, this use of `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "reOld"))) (ELit (LString "` would mean "))) (EApp (EVar "$core.display") (EVar "instead"))) (ELit (LString ""))) (EIf (EApp (EApp (EDictApp "any") (EVar "isRenamed")) (EVar "others")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "this use of `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "reNew"))) (ELit (LString "` means "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "keyText") (EVar "snap")) (EVar "was")))) (ELit (LString ", and would come to mean the renamed `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "reOld"))) (ELit (LString "`"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "this use of ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "keyText") (EVar "snap")) (EVar "was")))) (ELit (LString " would come to mean "))) (EApp (EVar "$core.display") (EVar "instead"))) (ELit (LString "")))))) (DoLet false false (PVar "rivals") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EBinOp "&&" (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "s") "syKey")))) (EVar "others")) (EApp (EVar "not") (EApp (EVar "isRenamed") (EFieldAccess (EVar "s") "syKey")))))) (EApp (EVar "allSymbols") (EVar "snap")))) (DoExpr (ERecordCreate "Refusal" ((fa "rfCode" (ELit (LString "capture"))) (fa "rfWhy" (EVar "why")) (fa "rfPlaces" (EBinOp "::" (EVar "site") (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "siteOf") (EVar "snap"))) (EVar "rivals")))))))))
(DTypeSig false "keyText" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "keyText" ((PVar "snap") (PVar "key")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\t"))) (EVar "key")) (arm (PList PWild (PLit (LString "local")) (PVar "name") PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "the local `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`")))) (arm (PCons (PLit (LString "?ext")) (PCons PWild (PCons (PVar "name") PWild))) () (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`, which has no declaration")))) (arm (PCons (PVar "mid") (PCons PWild (PCons (PVar "name") PWild))) () (EBlock (DoLet false false (PVar "kind") (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "s")) (EBinOp "==" (EFieldAccess (EVar "s") "syKey") (EVar "key")))) (EApp (EVar "allSymbols") (EVar "snap"))) (arm (PCon "Some" (PVar "s")) () (EApp (EVar "kindName") (EFieldAccess (EVar "s") "syKind"))) (arm (PCon "None") () (ELit (LString "name"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "`")))))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "`"))))))
(DTypeSig false "sameLooseUses" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Renaming") (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "Unit"))))))
(DFunDef false "sameLooseUses" ((PVar "snap") (PVar "after") (PVar "r")) (EBlock (DoLet false false (PVar "inProject") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "s") "scPath")) (ELit LUnit)) (EVar "inProject")))) (EApp (EVar "projectSources") (EVar "snap")))) (DoLet false true (PVar "own") (ELam ((PVar "u")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "u") "luUri")) (EVar "inProject"))))) (DoLet false false (PVar "puns") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "edit")) (EApp (EApp (EDictApp "each") (ELam ((PTuple PWild (PVar "u"))) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "looseAt") (EVar "u"))) (EVar "u")) (EVar "puns")))) (EApp (EApp (EApp (EApp (EVar "labelsOf") (EVar "snap")) (EVar "r")) (EFieldAccess (EVar "edit") "fePath")) (EApp (EVar "linesOf") (EVar "edit")))))) (EApp (EVar "H.values") (EFieldAccess (EVar "r") "reFiles")))) (DoLet false true (PVar "isPun") (ELam ((PVar "u")) (EBinOp "&&" (EApp (EVar "isSome") (EFieldAccess (EVar "u") "luAt")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EApp (EVar "looseAt") (EVar "u"))) (EVar "puns")))))) (DoLet false true (PVar "renamed") (ELam ((PVar "u")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EApp (EApp (EVar "keyAfter") (EVar "r")) (EFieldAccess (EVar "u") "luUri")) (EFieldAccess (EVar "u") "luAt")) (EFieldAccess (EVar "u") "luKey"))) (DoLet false false (PVar "name") (EIf (EBinOp "&&" (EBinOp "/=" (EVar "key") (EApp (EApp (EVar "filed") (EVar "r")) (EFieldAccess (EVar "u") "luKey"))) (EBinOp "==" (EFieldAccess (EVar "u") "luName") (EFieldAccess (EVar "r") "reOld"))) (EFieldAccess (EVar "r") "reNew") (EFieldAccess (EVar "u") "luName"))) (DoExpr (EApp (EApp (EApp (EVar "looseText") (EVar "name")) (EApp (EApp (EVar "filed") (EVar "r")) (EVar "key"))) (EVar "u")))))) (DoLet false false (PVar "counted") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "add") (ELam ((PVar "n")) (ELam ((PVar "text")) (EApp (EApp (EApp (EVar "hmSet") (EVar "text")) (EBinOp "+" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "hmGet") (EVar "text")) (EVar "counted"))) (EVar "n"))) (EVar "counted"))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "u")) (EIf (EBinOp "&&" (EApp (EVar "own") (EVar "u")) (EApp (EVar "not") (EApp (EVar "isPun") (EVar "u")))) (EApp (EApp (EMethodRef "add") (ELit (LInt 1))) (EApp (EVar "renamed") (EVar "u"))) (ELit LUnit)))) (EApp (EVar "allLooseUses") (EApp (EVar "packedIndexOf") (EVar "snap"))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "u")) (EIf (EApp (EVar "own") (EVar "u")) (EApp (EApp (EMethodRef "add") (EUnOp "-" (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "looseText") (EFieldAccess (EVar "u") "luName")) (EApp (EApp (EVar "filed") (EVar "r")) (EFieldAccess (EVar "u") "luKey"))) (EVar "u"))) (ELit LUnit)))) (EApp (EVar "allLooseUses") (EApp (EVar "packedIndexOf") (EVar "after"))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "u")) (EIf (EBinOp "<" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "hmGet") (EApp (EVar "renamed") (EVar "u"))) (EVar "counted"))) (ELit (LInt 0))) (EApp (EApp (EMethodRef "add") (ELit (LInt 1))) (EApp (EVar "renamed") (EVar "u"))) (ELit LUnit)))) (EApp (EVar "H.values") (EVar "puns")))) (DoExpr (EMatch (EApp (EApp (EDictApp "find") (ELam ((PTuple PWild (PVar "n"))) (EBinOp "/=" (EVar "n") (ELit (LInt 0))))) (EApp (EVar "H.entries") (EVar "counted"))) (arm (PCon "None") () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Some" (PTuple (PVar "text") PWild)) () (EMatch (EApp (EApp (EVar "split") (ELit (LString "\t"))) (EVar "text")) (arm (PCons (PVar "path") (PCons (PVar "first") (PCons (PVar "last") (PCons (PVar "name") PWild)))) () (EBlock (DoLet false true (PVar "line") (ELam ((PVar "t")) (EApp (EApp (EVar "optionOr") (ELit (LInt 1))) (EApp (EVar "stringToInt") (EVar "t"))))) (DoExpr (EApp (EApp (EApp (EVar "refuse") (ELit (LString "capture"))) (EBinOp "++" (EBinOp "++" (ELit (LString "a `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` in this declaration would come to mean something else")))) (EListLit (EApp (EApp (EVar "Site") (EVar "path")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EApp (EVar "line") (EVar "first"))) (ELit (LInt 0))) (EApp (EVar "line") (EVar "last"))) (ELit (LInt 0))))))))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (ELit (LString "capture"))) (ELit (LString "a use would come to mean something else"))) (EListLit)))))))))
(DTypeSig false "looseAt" (TyFun (TyCon "LooseUse") (TyCon "String")))
(DFunDef false "looseAt" ((PVar "u")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "u") "luUri"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (EVar "startKey")) (EFieldAccess (EVar "u") "luAt"))))) (ELit (LString ""))))
(DTypeSig false "looseText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LooseUse") (TyCon "String")))))
(DFunDef false "looseText" ((PVar "name") (PVar "key") (PVar "u")) (EApp (EApp (EVar "join") (ELit (LString "\t"))) (EListLit (EFieldAccess (EVar "u") "luUri") (EApp (EVar "intToString") (EFieldAccess (EVar "u") "luFirst")) (EApp (EVar "intToString") (EFieldAccess (EVar "u") "luLast")) (EVar "name") (EVar "key") (EIf (EFieldAccess (EVar "u") "luBinder") (ELit (LString "binder")) (ELit (LString "use"))))))
(DTypeSig false "sameDeclarations" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Renaming") (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyCon "Unit"))))))
(DFunDef false "sameDeclarations" ((PVar "snap") (PVar "after") (PVar "r")) (EBlock (DoLet false true (PVar "own") (ELam ((PVar "snapshot")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EApp (EVar "not") (EFieldAccess (EVar "s") "syLibrary")))) (EApp (EVar "allSymbols") (EVar "snapshot"))))) (DoLet false true (PVar "isRenamed") (ELam ((PVar "s")) (EBinOp "||" (EApp (EVar "not") (EFieldAccess (EVar "r") "reByUse")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "s") "syOrdinal")) (EFieldAccess (EVar "r") "reTargets")))))) (DoLet false true (PVar "renamed") (ELam ((PVar "s")) (EBlock (DoLet false false (PVar "key") (EIf (EApp (EVar "isRenamed") (EVar "s")) (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "s") "syKey")) (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "s") "syKey")) (EFieldAccess (EVar "r") "reNames"))) (EFieldAccess (EVar "s") "syKey"))) (DoLet false false (PVar "owner") (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "s") "syOwner") (EApp (EVar "Some") (EFieldAccess (EVar "r") "reOld"))) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "s") "syModule")) (EFieldAccess (EVar "r") "reOwners")))) (EFieldAccess (EVar "r") "reNew") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EFieldAccess (EVar "s") "syOwner")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "symbolText") (EIf (EBinOp "/=" (EVar "key") (EFieldAccess (EVar "s") "syKey")) (EFieldAccess (EVar "r") "reNew") (EFieldAccess (EVar "s") "syName"))) (EVar "key")) (EVar "owner")) (EVar "s")))))) (DoLet false true (PVar "now") (ELam ((PVar "s")) (EApp (EApp (EApp (EApp (EVar "symbolText") (EFieldAccess (EVar "s") "syName")) (EFieldAccess (EVar "s") "syKey")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EFieldAccess (EVar "s") "syOwner"))) (EVar "s")))) (DoLet false true (PVar "mapped") (ELam ((PVar "key")) (EApp (EApp (EVar "optionOr") (EVar "key")) (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "r") "reNames"))))) (DoLet false false (PVar "symbolsAgree") (EBinOp "==" (EApp (EVar "sort") (EApp (EApp (EMethodRef "map") (EVar "renamed")) (EApp (EVar "own") (EVar "snap")))) (EApp (EVar "sort") (EApp (EApp (EMethodRef "map") (EVar "now")) (EApp (EVar "own") (EVar "after")))))) (DoLet false false (PVar "instancesAgree") (EBinOp "==" (EApp (EVar "sort") (EApp (EApp (EMethodRef "map") (EApp (EVar "instanceText") (EVar "mapped"))) (EApp (EVar "implSites") (EVar "snap")))) (EApp (EVar "sort") (EApp (EApp (EMethodRef "map") (EApp (EVar "instanceText") (EVar "identity"))) (EApp (EVar "implSites") (EVar "after")))))) (DoExpr (EIf (EBinOp "&&" (EVar "symbolsAgree") (EVar "instancesAgree")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EApp (EApp (EVar "refuse") (ELit (LString "changesMeaning"))) (ELit (LString "the renamed source would not declare the same things as this one"))) (EListLit))))))
(DTypeSig false "symbolText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Symbol") (TyCon "String"))))))
(DFunDef false "symbolText" ((PVar "name") (PVar "key") (PVar "owner") (PVar "s")) (EBlock (DoLet false false (PCon "Site" (PVar "path") PWild) (EFieldAccess (EVar "s") "sySite")) (DoExpr (EApp (EApp (EVar "join") (ELit (LString "\t"))) (EListLit (EVar "path") (EApp (EVar "kindName") (EFieldAccess (EVar "s") "syKind")) (EVar "name") (EVar "key") (EVar "owner") (EIf (EFieldAccess (EVar "s") "syPublic") (ELit (LString "public")) (ELit (LString "private"))) (EApp (EVar "intToString") (EFieldAccess (EVar "s") "syFirst")) (EApp (EVar "intToString") (EFieldAccess (EVar "s") "syLast")))))))
(DTypeSig false "instanceText" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "ImplSite") (TyCon "String"))))
(DFunDef false "instanceText" ((PVar "rename") (PVar "i")) (EApp (EApp (EVar "join") (ELit (LString "\t"))) (EBinOp "::" (EFieldAccess (EVar "i") "isUri") (EBinOp "::" (EApp (EVar "intToString") (EApp (EVar "lineOf") (EFieldAccess (EVar "i") "isLoc"))) (EBinOp "::" (EApp (EVar "rename") (EFieldAccess (EVar "i") "isIface")) (EBinOp "::" (EIf (EFieldAccess (EVar "i") "isDerived") (ELit (LString "derived")) (ELit (LString "written"))) (EApp (EApp (EMethodRef "map") (EVar "rename")) (EFieldAccess (EVar "i") "isTypes"))))))))
(DData Private "Mentions" () ((variant "Mentions" (ConNamed (field "mnAll" (TyApp (TyCon "List") (TyCon "Site"))) (field "mnStale" (TyApp (TyCon "List") (TyCon "Site"))) (field "mnMarked" (TyApp (TyCon "List") (TyCon "Site")))))) ())
(DTypeSig false "mentionsOf" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyEffect ("IO") None (TyCon "Mentions")))))))
(DFunDef false "mentionsOf" ((PVar "snap") (PVar "targets") (PVar "old") (PVar "edits")) (EIf (EApp (EMethodRef "isEmpty") (EApp (EVar "symbolsAmong") (EVar "targets"))) (ERecordCreate "Mentions" ((fa "mnAll" (EListLit)) (fa "mnStale" (EListLit)) (fa "mnMarked" (EListLit)))) (EBlock (DoLet false false (PVar "edited") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "e")) (EBlock (DoLet false false (PVar "places") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "startKey") (EFieldAccess (EVar "t") "teAt"))) (ELit LUnit)) (EVar "places")))) (EFieldAccess (EVar "e") "feEdits"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "e") "fePath")) (EVar "places")) (EVar "edited")))))) (EVar "edits"))) (DoLet false false (PVar "pins") (EApp (EApp (EVar "resultOr") (ELit (LString ""))) (EApp (EVar "readFile") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "snapshotRoot") (EVar "snap")))) (ELit (LString "/medaka-test-pins.toml")))))) (DoLet false false (PVar "found") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mentionsIn") (EApp (EApp (EApp (EVar "unknownInExamples") (EVar "snap")) (EFieldAccess (EVar "s") "scPath")) (EVar "old"))) (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "s") "scPath")) (EVar "edited"))) (EVar "pins")) (EFieldAccess (EVar "s") "scPath")) (EFieldAccess (EVar "s") "scText")) (EVar "old")))) (EApp (EVar "projectSources") (EVar "snap")))) (DoExpr (ERecordCreate "Mentions" ((fa "mnAll" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "mnAll"))) (EVar "found"))) (fa "mnStale" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "mnStale"))) (EVar "found"))) (fa "mnMarked" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "mnMarked"))) (EVar "found")))))))))
(DTypeSig false "mentionsIn" (TyFun (TyApp (TyCon "List") (TyCon "Loc")) (TyFun (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Mentions"))))))))
(DFunDef false "mentionsIn" ((PVar "unknown") (PVar "edited") (PVar "pins") (PVar "path") (PVar "text") (PVar "old")) (EMatch (EApp (EApp (EVar "wordOffsets") (EVar "old")) (EVar "text")) (arm (PList) () (ERecordCreate "Mentions" ((fa "mnAll" (EListLit)) (fa "mnStale" (EListLit)) (fa "mnMarked" (EListLit))))) (arm (PVar "offsets") () (EBlock (DoLet false false (PVar "code") (EApp (EVar "codeTokens") (EVar "text"))) (DoLet false false (PVar "onlyRenamed") (EMatch (EVar "edited") (arm (PCon "Some" (PVar "places")) () (EApp (EApp (EDictApp "all") (ELam ((PVar "t")) (EBinOp "||" (EBinOp "/=" (EFieldAccess (EVar "t") "tkText") (EVar "old")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EApp (EVar "startKey") (EFieldAccess (EVar "t") "tkLoc"))) (EVar "places")))))) (EVar "code"))) (arm (PCon "None") () (EVar "False")))) (DoLet false false (PVar "found") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "proseAmong") (EVar "code")) (EVar "unknown")) (EVar "path")) (EVar "text")) (EVar "old")) (EVar "offsets"))) (DoLet false false (PVar "strings") (EIf (EVar "onlyRenamed") (EApp (EVar "stringSpans") (EVar "text")) (EListLit))) (DoLet false true (PVar "isProse") (ELam ((PTuple (PVar "from") PWild)) (EMatch (EApp (EApp (EDictApp "find") (ELam ((PTuple (PVar "start") (PVar "end") PWild)) (EBinOp "&&" (EBinOp "<=" (EVar "start") (EVar "from")) (EBinOp "<" (EVar "from") (EVar "end"))))) (EVar "strings")) (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PTuple (PVar "start") (PVar "end") (PCon "True"))) () (EApp (EVar "not") (EApp (EApp (EVar "contains") (EBinOp "++" (EBinOp "++" (ELit (LString "name = ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (EVar "start")) (EVar "end")) (EVar "text")))) (ELit (LString "")))) (EVar "pins")))) (arm (PCon "Some" PWild) () (EVar "False"))))) (DoLet false false (PVar "stale") (EIf (EVar "onlyRenamed") (EApp (EApp (EMethodRef "filter") (EVar "isProse")) (EVar "found")) (EListLit))) (DoLet false true (PVar "quoted") (ELam ((PTuple (PVar "from") PWild)) (EApp (EApp (EApp (EApp (EVar "isBetween") (EListLit (ELit (LString "`")) (ELit (LString "[")))) (EVar "text")) (EVar "old")) (EVar "from")))) (DoLet false false (PVar "marked") (EIf (EApp (EVar "isCompound") (EVar "old")) (EVar "stale") (EApp (EApp (EMethodRef "filter") (EVar "quoted")) (EVar "stale")))) (DoExpr (ERecordCreate "Mentions" ((fa "mnAll" (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "found"))) (fa "mnStale" (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "stale"))) (fa "mnMarked" (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "marked"))))))))))
(DTypeSig false "proseAmong" (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyApp (TyCon "List") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Site"))))))))))
(DFunDef false "proseAmong" ((PVar "code") (PVar "unknown") (PVar "path") (PVar "text") (PVar "old") (PVar "offsets")) (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "text"))) (DoLet false false (PVar "tokens") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "isUnknown") (ELam ((PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) (EApp (EApp (EDictApp "any") (ELam ((PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "<=" (EVar "sl") (EVar "line")) (EBinOp "<=" (EVar "line") (EVar "el"))) (EBinOp "||" (EBinOp "&&" (EBinOp "==" (EVar "sc") (ELit (LInt 0))) (EBinOp "==" (EVar "ec") (ELit (LInt 0)))) (EBinOp "&&" (EBinOp "==" (EVar "sl") (EVar "line")) (EBinOp "==" (EVar "sc") (EVar "col"))))))) (EVar "unknown")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "t")) (EIf (EApp (EVar "not") (EApp (EVar "isUnknown") (EFieldAccess (EVar "t") "tkLoc"))) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "startKey") (EFieldAccess (EVar "t") "tkLoc"))) (ELit LUnit)) (EVar "tokens")) (ELit LUnit)))) (EVar "code"))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "from")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToSourcePosition") (EMethodRef "index")) (EVar "from"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "sl") (PVar "sc")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToSourcePosition") (EMethodRef "index")) (EBinOp "+" (EVar "from") (EApp (EVar "stringLength") (EVar "old"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "el") (PVar "ec")) () (ELet false (PVar "loc") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EApp (EVar "startKey") (EVar "loc"))) (EVar "tokens"))) (EApp (EVar "Some") (ETuple (EVar "from") (EApp (EApp (EVar "Site") (EVar "path")) (EVar "loc")))) (EVar "None"))))))))))))) (EVar "offsets")))))
(DTypeSig false "isBetween" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "isBetween" ((PVar "opening") (PVar "text") (PVar "old") (PVar "from")) (EBlock (DoLet false false (PVar "size") (EApp (EVar "stringLength") (EVar "old"))) (DoLet false false (PVar "before") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "from") (ELit (LInt 1)))) (EVar "from")) (EVar "text"))) (DoLet false false (PVar "after") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "from") (EVar "size"))) (EBinOp "+" (EBinOp "+" (EVar "from") (EVar "size")) (ELit (LInt 1)))) (EVar "text"))) (DoExpr (EBinOp "&&" (EApp (EApp (EDictApp "elem") (EVar "before")) (EVar "opening")) (EBinOp "==" (EVar "after") (EIf (EBinOp "==" (EVar "before") (ELit (LString "["))) (ELit (LString "]")) (EVar "before")))))))
(DTypeSig true "wordMentions" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Site")) (TyCon "Int") (TyCon "Int")))))
(DFunDef false "wordMentions" ((PVar "snap") (PVar "name")) (EBlock (DoLet false false (PVar "holding") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EApp (EApp (EVar "contains") (EVar "name")) (EFieldAccess (EVar "s") "scText")))) (EApp (EVar "projectSources") (EVar "snap")))) (DoExpr (EIf (EBinOp ">" (EApp (EMethodRef "length") (EVar "holding")) (EVar "mostHolding")) (ETuple (EListLit) (ELit (LInt 0)) (EApp (EMethodRef "length") (EVar "holding"))) (EBlock (DoLet false false (PVar "found") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "s")) (EMatch (EApp (EApp (EVar "wordOffsets") (EVar "name")) (EFieldAccess (EVar "s") "scText")) (arm (PList) () (EListLit)) (arm (PVar "offsets") () (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "from") (PVar "site"))) (ETuple (EApp (EApp (EApp (EApp (EVar "isBetween") (EListLit (ELit (LString "`")) (ELit (LString "[")) (ELit (LString "\"")))) (EFieldAccess (EVar "s") "scText")) (EVar "name")) (EVar "from")) (EVar "site")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "proseAmong") (EApp (EVar "codeTokens") (EFieldAccess (EVar "s") "scText"))) (EApp (EApp (EApp (EVar "unknownInExamples") (EVar "snap")) (EFieldAccess (EVar "s") "scPath")) (EVar "name"))) (EFieldAccess (EVar "s") "scPath")) (EFieldAccess (EVar "s") "scText")) (EVar "name")) (EVar "offsets"))))))) (EVar "holding"))) (DoLet false false (PVar "named") (EIf (EApp (EVar "isCompound") (EVar "name")) (EVar "found") (EApp (EApp (EMethodRef "filter") (EVar "fst")) (EVar "found")))) (DoExpr (ETuple (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "named")) (EBinOp "-" (EApp (EMethodRef "length") (EVar "found")) (EApp (EMethodRef "length") (EVar "named"))) (ELit (LInt 0)))))))))
(DTypeSig true "mostHolding" (TyCon "Int"))
(DFunDef false "mostHolding" () (ELit (LInt 40)))
(DTypeSig false "isCompound" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCompound" ((PVar "name")) (EMatch (EApp (EMethodRef "toList") (EApp (EVar "stringToChars") (EVar "name"))) (arm (PCons PWild (PVar "rest")) () (EApp (EApp (EDictApp "any") (ELam ((PVar "c")) (EBinOp "||" (EBinOp "||" (EApp (EVar "isUpper") (EVar "c")) (EApp (EVar "isDigit") (EVar "c"))) (EBinOp "==" (EVar "c") (ELit (LChar "_")))))) (EVar "rest"))) (arm (PList) () (EVar "False"))))
(DTypeSig false "stringSpans" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "stringSpans" ((PVar "text")) (ELetGroup ((lgb "go" (clause ((PVar "before") (PVar "spans") (PCons (PVar "t") (PVar "ts")) (PCons (PTuple (PVar "start") (PVar "end")) (PVar "os"))) (EIf (EApp (EVar "isText") (EVar "t")) (EApp (EApp (EApp (EApp (EVar "go") (EVar "t")) (EBinOp "::" (ETuple (EVar "start") (EVar "end") (EApp (EVar "isTest") (EVar "before"))) (EVar "spans"))) (EVar "ts")) (EVar "os")) (EApp (EApp (EApp (EApp (EVar "go") (EVar "t")) (EVar "spans")) (EVar "ts")) (EVar "os")))) (clause (PWild (PVar "spans") PWild PWild) (EVar "spans"))) (lgb "isText" (clause ((PCon "TString" PWild)) (EVar "True")) (clause ((PCon "TInterpOpen" PWild)) (EVar "True")) (clause ((PCon "TInterpMid" PWild)) (EVar "True")) (clause ((PCon "TInterpEnd" PWild)) (EVar "True")) (clause (PWild) (EVar "False"))) (lgb "isTest" (clause ((PCon "TTest")) (EVar "True")) (clause (PWild) (EVar "False")))) (EBlock (DoLet false false (PTuple (PVar "tokens") (PVar "offsets")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "text"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "go") (EVar "TEof")) (EListLit)) (EVar "tokens")) (EVar "offsets"))))))
(DTypeSig true "otherMentions" (TyFun (TyCon "Rename") (TyApp (TyCon "List") (TyCon "Site"))))
(DFunDef false "otherMentions" ((PVar "plan")) (EBlock (DoLet false false (PVar "stale") (EApp (EVar "placesOf") (EFieldAccess (EVar "plan") "rnStale"))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EApp (EVar "siteText") (EVar "s"))) (EVar "stale"))))) (EFieldAccess (EVar "plan") "rnMentions")))))
(DTypeSig true "withProse" (TyFun (TyCon "Bool") (TyFun (TyCon "Rename") (TyCon "Rename"))))
(DFunDef false "withProse" ((PVar "all") (PVar "plan")) (EMatch (EIf (EDictApp "all") (EFieldAccess (EVar "plan") "rnStale") (EFieldAccess (EVar "plan") "rnMarked")) (arm (PList) () (EVar "plan")) (arm (PVar "stale") () (EBlock (DoLet false false (PVar "byFile") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PAs "site" (PCon "Site" (PVar "path") PWild))) (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EBinOp "::" (EVar "site") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "byFile"))))) (EVar "byFile")))) (EVar "stale"))) (DoLet false false (PVar "done") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "widened") (ELam ((PVar "e")) (EMatch (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "e") "fePath")) (EVar "byFile")) (arm (PCon "None") () (EVar "e")) (arm (PCon "Some" (PVar "sites")) () (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EFieldAccess (EVar "e") "feBefore"))) (DoLet false true (PVar "part") (ELam ((PCon "Site" PWild (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EVar "sl")) (EVar "sc"))) (ELam ((PVar "from")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EVar "el")) (EVar "ec"))) (ELam ((PVar "to")) (EApp (EVar "Some") (ETuple (EVar "from") (EVar "to") (EFieldAccess (EVar "plan") "rnNew"))))))))) (DoLet false false (PVar "parts") (EApp (EApp (EMethodRef "filterMap") (EVar "part")) (EVar "sites"))) (DoLet false false (PVar "kept") (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (ETuple (EFieldAccess (EVar "t") "teFrom") (EFieldAccess (EVar "t") "teTo") (EFieldAccess (EVar "t") "teNew")))) (EFieldAccess (EVar "e") "feEdits"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "editFile") (EFieldAccess (EVar "e") "fePath")) (EFieldAccess (EVar "e") "feBefore")) (EBinOp "++" (EVar "kept") (EVar "parts"))) (arm (PCon "Ok" (PVar "edit")) ((GBool (EBinOp "==" (EApp (EMethodRef "length") (EVar "parts")) (EApp (EMethodRef "length") (EVar "sites"))))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "siteText") (EVar "s"))) (ELit LUnit)) (EVar "done")))) (EVar "sites"))) (DoExpr (EVar "edit")))) (arm PWild () (EVar "e"))))))))) (DoLet false false (PVar "edits") (EApp (EApp (EMethodRef "map") (EVar "widened")) (EFieldAccess (EVar "plan") "rnEdits"))) (DoLet false true (PVar "isDone") (ELam ((PVar "s")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EApp (EVar "siteText") (EVar "s"))) (EVar "done"))))) (DoExpr (ERecordUpdate (EVar "plan") ((fa "rnEdits" (EVar "edits")) (fa "rnMentions" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EApp (EVar "not") (EApp (EVar "isDone") (EVar "s"))))) (EFieldAccess (EVar "plan") "rnMentions"))) (fa "rnStale" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EApp (EVar "not") (EApp (EVar "isDone") (EVar "s"))))) (EFieldAccess (EVar "plan") "rnStale"))) (fa "rnMarked" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EApp (EVar "not") (EApp (EVar "isDone") (EVar "s"))))) (EFieldAccess (EVar "plan") "rnMarked"))) (fa "rnProse" (EApp (EApp (EMethodRef "filter") (EVar "isDone")) (EVar "stale"))))))))))
(DTypeSig false "wordOffsets" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "wordOffsets" ((PVar "word") (PVar "text")) (EIf (EBinOp "||" (EBinOp "==" (EVar "word") (ELit (LString ""))) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "word")) (EVar "text")))) (EListLit) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "text"))) (DoLet false false (PVar "target") (EApp (EVar "stringToChars") (EVar "word"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "chars"))) (DoLet false false (PVar "size") (EApp (EVar "arrayLength") (EVar "target"))) (DoLet false true (PVar "ident") (ELam ((PVar "i")) (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "i") (ELit (LInt 0))) (EBinOp "<" (EVar "i") (EVar "n"))) (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "chars")))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "offsetsFrom") (EVar "ident")) (EVar "chars")) (EVar "target")) (EBinOp "-" (EVar "n") (EVar "size"))) (ELit (LInt 0))) (EListLit))))))
(DTypeSig false "offsetsFrom" (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))))))
(DFunDef false "offsetsFrom" ((PVar "ident") (PVar "chars") (PVar "target") (PVar "last")) (ELetGroup ((lgb "size" (clause () (EApp (EVar "arrayLength") (EVar "target")))) (lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">" (EVar "i") (EVar "last")) (EApp (EVar "reverse") (EVar "acc")) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "standsAt") (EVar "i")) (ELit (LInt 0))) (EApp (EVar "not") (EApp (EVar "ident") (EBinOp "-" (EVar "i") (ELit (LInt 1)))))) (EApp (EVar "not") (EApp (EVar "ident") (EBinOp "+" (EVar "i") (EVar "size"))))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (EVar "size"))) (EBinOp "::" (EVar "i") (EVar "acc"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (lgb "standsAt" (clause ((PVar "at") (PVar "i")) (EBinOp "||" (EBinOp "==" (EVar "i") (EVar "size")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "at") (EVar "i"))) (EVar "chars")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "target"))) (EApp (EApp (EVar "standsAt") (EVar "at")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (EVar "go")))
