# META
source_lines=1357
stages=DESUGAR,MARK
# SOURCE
-- The declaration index lint rules query about modules other than the one they
-- are linting.
--
-- One `IndexRow` per declared name: a value, a constructor, a type, an
-- interface or an interface method, keyed by (module id, namespace, name).  A
-- row carries the DECLARED signature as the parser wrote it, never an inferred
-- type, so an unsigned binding is a row with no signature and a rule must
-- abstain on it.  Ambiguity is kept: a lookup returns every candidate, and
-- there is deliberately no "the row for X".
--
-- Rows are extracted from a file's parse (`rowsOfDecls`) and cached per file in
-- a sexp shard keyed by (format version, stamp, path, content hash).  A shard
-- that does not answer for exactly this content is a miss and the file is
-- parsed again, so a stale, corrupt or foreign shard can cost time and never
-- an answer.  A shard's signatures are kept as text and decoded when a lookup
-- asks for one (`rowSig`), because a run reads thousands of rows and asks about
-- a handful of signatures.
--
-- The stdlib's rows are stored exported-only: an unexported stdlib row answers
-- no query a user's code can make.  The index is a per-run value; nothing here
-- keeps rows alive after the run that built them.
--
-- Every accessor asks the index a `Query` through `asked`, and an index made by
-- `recording` logs each question with a digest of its answer.  `medaka lint
-- --cache` hands each file's rules such an index and stores the log with their
-- findings; the findings hold for as long as today's index gives every logged
-- question the logged digest (`answersHold`).  A rule cannot learn anything
-- from the index that the log does not cover: the type is abstract and no
-- accessor reads a scope except through `asked`.
--
-- This module reads no inferred types and imports nothing from `types/`.

import frontend.ast.{
  Loc(..),
  Ty(..),
  EffAtomTy(..),
  Constraint(..),
  Decl(..),
  DataVis(..),
  Variant(..),
  ConPayload(..),
  Field(..),
  IfaceMethod(..),
  ExternDecl(..),
  LetBind(..),
  tyConUnresolved,
}
import frontend.ast_codec.{sexpTy, readTy}
import support.sexp_value.{
  SExp(..),
  SexpCursor,
  renderSExp,
  atomText,
  cursorOf,
  cursorFailed,
  cursorAtEnd,
  cursorOpen,
  cursorClose,
  cursorInt,
  cursorAtom,
  cursorChar,
  cursorList,
  cursorPeek,
  cursorAdvance,
  cursorFail,
  cursorSkipText,
  isCloseByte,
}
import support.util.{
  joinWith,
  listLen,
  filterList,
  anyList,
  allList,
  startsWith,
  insertNames,
  isEmptyL,
  isNonEmptyL,
}
import string.{trimAscii, split, splitOnce, endsWith}
import hash_map.{HashMap, new, insertInPlace, has, getOr, entries}
import list.{partition, sortBy, reverse, unique, lookup}
import path.{basename, dirname}
import fs.{makeDirAll}
import io.{runVerb}
import frontend.parser.{Positions, ParseError}

-- ── rows ────────────────────────────────────────────────────────────────────

public export data RowKind =
  | RkValue
  | RkCtor
  | RkType
  | RkIface
  | RkMethod
  deriving (Eq)

-- Two namespaces, as the reference index keys binders: a type and a
-- constructor of the same name never collide.
public export data Ns = NsValue | NsType deriving (Eq)

-- A declared signature: absent (an unsigned binding), a parsed type, or the
-- text of a shard's type, which `rowSig` decodes on demand.
export data SigSlot = NoSig | SigVal Ty | SigRaw String

-- `ixrModule` is the module's key, the loader's (`canonicalPathId`) with the
-- stdlib or the project root as the one root.  `ixrParent` is a constructor's type or
-- a method's interface and "" otherwise.  `ixrFields` names a record
-- constructor's fields.  `ixrArity` is a constructor's field count and a type's
-- or interface's parameter count.  `ixrLoc` is the definition site and is not
-- part of a row's digest.
public export data IndexRow = IndexRow {
  ixrModule : String,
  ixrName : String,
  ixrKind : RowKind,
  ixrSig : SigSlot,
  ixrParent : String,
  ixrFields : List String,
  ixrArity : Int,
  ixrExported : Bool,
  ixrLoc : Option Loc,
}

rowNs : RowKind -> Ns
rowNs RkValue = NsValue
rowNs RkCtor = NsValue
rowNs RkMethod = NsValue
rowNs RkType = NsType
rowNs RkIface = NsType

-- The declared signature, decoded if the row holds it as text.  A text that
-- does not decode answers `None`: a rule abstains rather than act on a half
-- type.
export
rowSig : IndexRow -> Option Ty
rowSig r = sigOfSlot r.ixrSig

sigOfSlot : SigSlot -> Option Ty
sigOfSlot NoSig = None
sigOfSlot (SigVal t) = Some t
sigOfSlot (SigRaw text) =
  let cur = cursorOf text
  let t = readOptTy cur
  if cursorFailed cur || not (cursorAtEnd cur) then None else t

export
rowHasSig : IndexRow -> Bool
rowHasSig r = match r.ixrSig
  NoSig => False
  SigVal _ => True
  SigRaw _ => True

mkRow : String ->
  String ->
  RowKind ->
  SigSlot ->
  String ->
  List String ->
  Int ->
  Bool ->
  Option Loc ->
  IndexRow
mkRow m n k sig parent fields arity exp loc = IndexRow {
  ixrModule = m,
  ixrName = n,
  ixrKind = k,
  ixrSig = sig,
  ixrParent = parent,
  ixrFields = fields,
  ixrArity = arity,
  ixrExported = exp,
  ixrLoc = loc,
}

-- ── rows of one parsed file ─────────────────────────────────────────────────

-- Signatured declarations first (in source order), then the values that have a
-- body and no signature.
export
rowsOfDecls : String -> List Decl -> List IndexRow
rowsOfDecls modId decls =
  let signed = new ()
  let sigRows = flatMap (sigRowsOf modId signed) decls
  let seen = new ()
  sigRows ++ flatMap (unsignedRowsOf modId signed seen) decls

sigOf : Ty -> SigSlot
sigOf t = SigVal (stripTy t)

sigRowsOf : String -> HashMap String Unit -> Decl -> List IndexRow
sigRowsOf m signed d0 = go d0
  where
    go (DTypeSig pub name ty loc) =
      insertInPlace name () signed
      [mkRow m name RkValue (sigOf ty) "" [] 0 pub (Some loc)]
    go (DExtern (ExternDecl { edPub = pub, edName = name, edTy = ty, edLoc = loc, ... })) =
      insertInPlace name () signed
      [mkRow m name RkValue (sigOf ty) "" [] 0 pub (Some loc)]
    go (DAttrib _ d) = go d
    go (DData { dataVis = vis, dataName = name, dataParams = ps, dataCtors = ctors, dataNameLoc = loc, ... }) =
      mkRow m name RkType NoSig "" [] (listLen ps) (visExported vis) loc
        :: map (ctorRow m name ps (isPublicVis vis) loc) ctors
    go (DNewtype { newtypePub = pub, newtypeName = name, newtypeParams = ps, newtypeCtor = c, newtypeFieldTy = fty, newtypeNameLoc = loc, ... }) = [
      mkRow m name RkType NoSig "" [] (listLen ps) pub loc,
      mkRow m c RkCtor (sigOf (TyFun fty (resultTy name ps))) name [] 1 pub loc,
    ]
    go (DTypeAlias { tyAliasPub = pub, tyAliasName = name, tyAliasParams = ps, tyAliasRhs = rhs, tyAliasNameLoc = loc, ... }) =
      [mkRow m name RkType (sigOf rhs) "" [] (listLen ps) pub loc]
    go (DInterface { pub = pub, name = name, typarams = ps, methods = ms, ifaceNameLoc = loc, ... }) =
      mkRow m name RkIface NoSig "" [] (listLen ps) pub loc
        :: filterMap (methodRow m name pub) ms
    go _ = []

isPublicVis : DataVis -> Bool
isPublicVis VisPublic = True
isPublicVis VisAbstract = False
isPublicVis VisPrivate = False

visExported : DataVis -> Bool
visExported VisPrivate = False
visExported VisAbstract = True
visExported VisPublic = True

-- `T a b` for a type named `T` with parameters `a b`.
resultTy : String -> List String -> Ty
resultTy name params =
  fold (t p => TyApp t (TyVar p)) (tyConUnresolved name None) params

-- `f1 -> f2 -> ... -> result`.
funTy : List Ty -> Ty -> Ty
funTy [] result = result
funTy (t :: rest) result = TyFun t (funTy rest result)

ctorRow : String ->
  String ->
  List String ->
  Bool ->
  Option Loc ->
  Variant ->
  IndexRow
ctorRow m parent ps exp loc (Variant c (ConPos tys)) =
  mkRow
    m
    c
    RkCtor
    (sigOf (funTy tys (resultTy parent ps)))
    parent
    []
    (listLen tys)
    exp
    loc
ctorRow m parent ps exp loc (Variant c (ConNamed fields _)) =
  mkRow
    m
    c
    RkCtor
    (sigOf (funTy (map fieldTy fields) (resultTy parent ps)))
    parent
    (map fieldName fields)
    (listLen fields)
    exp
    loc

fieldTy : Field -> Ty
fieldTy (Field _ t) = t

fieldName : Field -> String
fieldName (Field n _) = n

-- The row of a method's signature line.  A default body is a line of its own in
-- the parsed interface, typed `_`, and declares no second method.
methodRow : String -> String -> Bool -> IfaceMethod -> Option IndexRow
methodRow _ _ _ (IfaceMethod _ (TyVar "_") _ _) = None
methodRow m iface pub (IfaceMethod n ty _ loc) =
  Some (mkRow m n RkMethod (sigOf ty) iface [] 0 pub loc)

-- A value with a body and no signature: a row with no signature.
unsignedRowsOf : String ->
  HashMap String Unit ->
  HashMap String Unit ->
  Decl ->
  List IndexRow
unsignedRowsOf m signed seen x0 = go x0
  where
    go (DFunDef pub name _ _ loc _) = unsignedRow m signed seen pub name loc
    go (DLetGroup pub binds) = flatMap (b => letRow m signed seen pub b) binds
    go (DAttrib _ d) = go d
    go _ = []

letRow : String ->
  HashMap String Unit ->
  HashMap String Unit ->
  Bool ->
  LetBind ->
  List IndexRow
letRow m signed seen pub (LetBind n _ loc _) =
  unsignedRow m signed seen pub n loc

unsignedRow : String ->
  HashMap String Unit ->
  HashMap String Unit ->
  Bool ->
  String ->
  Loc ->
  List IndexRow
unsignedRow m signed seen pub name loc
  | has name signed || has name seen = []
  | otherwise =
    insertInPlace name () seen
    [mkRow m name RkValue NoSig "" [] 0 pub (Some loc)]

-- A signature's own spans point into the file that declared it and answer
-- nothing an index query asks, so a row's type carries none: every `Loc` in it
-- is dropped, in type constructors, effect atoms, and constraints and
-- their arguments alike.  This keeps an edit that only moves lines from changing any row's
-- digest.
stripTy : Ty -> Ty
stripTy (TyCon { tyConName = n, tyConOrigin = o, ... }) =
  TyCon { tyConName = n, tyConLoc = None, tyConOrigin = o }
stripTy (TyVar v) = TyVar v
stripTy (TyApp a b) = TyApp (stripTy a) (stripTy b)
stripTy (TyFun a b) = TyFun (stripTy a) (stripTy b)
stripTy (TyTuple ts) = TyTuple (map stripTy ts)
stripTy (TyEffect atoms vs t) = TyEffect (map stripAtom atoms) vs (stripTy t)
stripTy (TyConstrained cs t) =
  TyConstrained (map stripConstraint cs) (stripTy t)
stripTy (TyNamed n t e) = TyNamed n (stripTy t) (map stripAtom e)
stripTy (TyQual t ps _) = TyQual (stripTy t) ps None
stripTy (TyRow atoms vs _) = TyRow (map stripAtom atoms) vs None
stripTy (TyAuth ps _) = TyAuth ps None

stripAtom : EffAtomTy -> EffAtomTy
stripAtom a = { a | eatLoc = None }

stripConstraint : Constraint -> Constraint
stripConstraint c =
  { c | constraintArgs = map stripTy c.constraintArgs, constraintLoc = None }

-- The rows the stdlib scope keeps: the exported ones, plus the host primitives
-- of `runtime`.  A primitive is in scope in every program though `runtime.mdk`
-- does not export it, so a call to one has a declared signature to read.  Its
-- row stays `ixrExported = False`, which keeps it out of `ixsNames` and
-- `ixsModules` (the names a rule treats as importable stdlib API).
export
stdlibKeptRows : List IndexRow -> List IndexRow
stdlibKeptRows rows = filterList keptInStdlib rows

keptInStdlib : IndexRow -> Bool
keptInStdlib r = r.ixrExported || r.ixrModule == "runtime"

-- ── the row digest ──────────────────────────────────────────────────────────

kindTag : RowKind -> String
kindTag RkValue = "v"
kindTag RkCtor = "c"
kindTag RkType = "t"
kindTag RkIface = "i"
kindTag RkMethod = "m"

kindOfTag : Int -> Option RowKind
kindOfTag 118 = Some RkValue
kindOfTag 99 = Some RkCtor
kindOfTag 116 = Some RkType
kindOfTag 105 = Some RkIface
kindOfTag 109 = Some RkMethod
kindOfTag _ = None

-- The text of a signature slot as stored: `()` for none, `(<ty>)` otherwise.
slotText : SigSlot -> String
slotText NoSig = "()"
slotText (SigVal t) = renderSExp (SList [sexpTy t])
slotText (SigRaw text) = text

-- Everything about a row except where it is defined.
rowKeyText : IndexRow -> String
rowKeyText r = joinWith "\t" [
  r.ixrModule,
  r.ixrName,
  kindTag r.ixrKind,
  slotText r.ixrSig,
  r.ixrParent,
  joinWith "," r.ixrFields,
  intToString r.ixrArity,
  if r.ixrExported then "t" else "f",
]

-- A digest of rows that moves when a name, module, kind, signature, arity,
-- field list or export changes, or when the rows change order, and does not
-- move when only a position does.  Order counts because a rule may act on the
-- first of several candidates.
rowsDigest : List IndexRow -> String
rowsDigest rows =
  let joined = joinWith "\n" (map rowKeyText rows)
  "\{hashStringHex joined}.\{stringLength joined}"

-- ── shard codec ─────────────────────────────────────────────────────────────

-- Bump when the shard schema changes in a way an old shard would decode into
-- something wrong rather than fail to decode.
rowFormatVersion : Int
rowFormatVersion = 5

sexpOptLoc : Option Loc -> SExp
sexpOptLoc None = SList []
sexpOptLoc (Some (Loc _ a b c d)) = SList [
  SAtom (intToString a),
  SAtom (intToString b),
  SAtom (intToString c),
  SAtom (intToString d),
]

-- The location's file is the shard's own path, restored on load.
readOptLoc : String -> SexpCursor -> Option Loc
readOptLoc path cur =
  cursorOpen cur
  if isCloseByte (cursorPeek cur) then
    cursorAdvance cur
    None
  else
    let a = cursorInt cur
    let b = cursorInt cur
    let c = cursorInt cur
    let d = cursorInt cur
    cursorClose cur
    Some (Loc path a b c d)

-- The shard text: version, stamp, path, content hash, module id, rows digest,
-- rows.  A row that holds its signature as text is written with that text.
encodeRowShard : String -> String -> String -> String -> List IndexRow -> String
encodeRowShard stamp path hash modId rows =
  renderShard stamp path hash modId (rowsDigest rows) (map rowText rows)

-- The signature is already text, so it is written into the row verbatim.
rowText : IndexRow -> String
rowText r =
  "(\{atomText r.ixrName} \{kindTag r.ixrKind} \{slotText r.ixrSig} \{atomText r.ixrParent} \{renderSExp (SList (map SAtom r.ixrFields))} \{intToString r.ixrArity} \{if r.ixrExported then "t" else "f"} \{renderSExp (sexpOptLoc r.ixrLoc)})"

renderShard : String ->
  String ->
  String ->
  String ->
  String ->
  List String ->
  String
renderShard stamp path hash modId digest rowTexts =
  "(\{intToString rowFormatVersion} \{atomText stamp} \{atomText path} \{atomText hash} \{atomText modId} \{atomText digest} (\{joinWith " " rowTexts}))"

readBoolTF : SexpCursor -> Bool
readBoolTF cur =
  let c = cursorChar cur
  if c == 116 then True else if c == 102 then False else cursorFail cur False

-- A signature slot is left as text; `()` is no signature.
readSlot : SexpCursor -> SigSlot
readSlot cur =
  let text = cursorSkipText cur
  if text == "()" then NoSig else SigRaw text

readRow : String -> String -> SexpCursor -> IndexRow
readRow path m cur =
  cursorOpen cur
  let n = cursorAtom cur
  let k = match kindOfTag (cursorChar cur)
    Some kk => kk
    None => cursorFail cur RkValue
  let sig = readSlot cur
  let parent = cursorAtom cur
  let fields = cursorList cursorAtom cur
  let arity = cursorInt cur
  let exp = readBoolTF cur
  let loc = readOptLoc path cur
  cursorClose cur
  mkRow m n k sig parent fields arity exp loc

readOptTy : SexpCursor -> Option Ty
readOptTy cur =
  cursorOpen cur
  if isCloseByte (cursorPeek cur) then
    cursorAdvance cur
    None
  else
    let t = readTy cur
    cursorClose cur
    Some t

-- (module id, rows digest, rows), or `None` on any doubt: a wrong version,
-- stamp, path or content hash, a malformed body, or trailing text.
decodeRowShard : String ->
  String ->
  String ->
  String ->
  Option (String, String, List IndexRow)
decodeRowShard stamp path hash text =
  let cur = cursorOf text
  cursorOpen cur
  let v = cursorInt cur
  let st = cursorAtom cur
  let p = cursorAtom cur
  let h = cursorAtom cur
  if cursorFailed cur
    || v /= rowFormatVersion
    || st /= stamp
    || p /= path
    || h /= hash then
    None
  else
    let m = cursorAtom cur
    let digest = cursorAtom cur
    let rows = cursorList (readRow path m) cur
    cursorClose cur
    if cursorFailed cur || not (cursorAtEnd cur) then
      None
    else
      Some (m, digest, rows)

-- ── the per-file row cache ──────────────────────────────────────────────────

-- The directory name of the row cache.  Stdlib rows live under
-- `${XDG_CACHE_HOME:-$HOME/.cache}/medaka/<indexCacheDir>`; a project's under
-- `<project root>/.medaka/<indexCacheDir>` (or under `MEDAKA_LINT_CACHE_DIR`, see
-- `lintCacheBaseOf`).  `medaka lint` writes both without
-- being asked (docs/ops/CLI-CONFORMANCE.md).
indexCacheDir : String
indexCacheDir = "lint-index"

-- Where the stdlib's shards go, or "" when there is no home to put them in.
export
stdlibShardDir : Unit -> <IO> String
stdlibShardDir _ =
  stdlibShardDirOf
    (optionOr "" (getEnv "XDG_CACHE_HOME"))
    (optionOr "" (getEnv "HOME"))

-- The shard directory for a given `XDG_CACHE_HOME` and `HOME`.  A relative
-- value is not a directory the XDG base-directory specification allows, and
-- one would be created under the working directory (or, mis-joined, at the
-- filesystem root), so it is ignored like an unset one.
stdlibShardDirOf : String -> String -> String
stdlibShardDirOf xdg home =
  if startsWith "/" xdg then
    "\{xdg}/medaka/\{indexCacheDir}"
  else if startsWith "/" home then
    "\{home}/.cache/medaka/\{indexCacheDir}"
  else
    ""

-- The value of `MEDAKA_LINT_CACHE_DIR`, "" when unset.
export
lintCacheOverride : Unit -> <IO> String
lintCacheOverride _ = optionOr "" (getEnv "MEDAKA_LINT_CACHE_DIR")

-- The directory a project's lint caches (row shards and answer cache) live in,
-- for an override value and the project root.  A relative or empty override is
-- ignored, like a relative `XDG_CACHE_HOME`.  An override directory may serve
-- several roots, so each root gets its own subdirectory, keyed by a hash of
-- the root: one root's stored answers can never answer another root's.
export
lintCacheBaseOf : String -> String -> String
lintCacheBaseOf override root =
  if startsWith "/" override then
    "\{override}/\{hashStringHex root}"
  else
    "\{root}/.medaka"

export
projectShardDirOf : String -> String -> String
projectShardDirOf override root =
  "\{lintCacheBaseOf override root}/\{indexCacheDir}"

-- The shard of `path` in `dir`.  The name is the file's own name plus a hash
-- of its full path and nothing else, so the directory holds one shard per
-- distinct path however often the stamp or the content changes: a changed
-- stamp or content rewrites the same file.  The path is also stored in the
-- shard and checked on load, so a name collision costs a miss and never a
-- wrong answer.
rowShardPath : String -> String -> String
rowShardPath dir path = "\{dir}/\{basename path}.\{hashStringHex path}.sx"

-- The content key a shard is checked against: the 64-bit digest of the source.
rowContentHash : String -> String
rowContentHash src = hashStringHex src

-- A file's rows and their digest, from its shard when the shard answers for
-- this exact content, else from a parse (and the shard is rewritten).  `Err`
-- carries the source and the parse error for the caller's diagnostic.  An
-- unreadable file has no rows.  `dir` "" means no cache.  `stdlibScope` keeps
-- the exported rows and the `runtime` primitives, in the shard and in the result.
export
fileRows : Bool ->
  (String -> Result ParseError (List Decl, Positions)) ->
  String ->
  String ->
  String ->
  String ->
  <IO> Result (String, ParseError) (String, List IndexRow)
fileRows stdlibScope parse dir stamp modId path = match readFile path
  Err _ => Ok ("", [])
  Ok src =>
    let hash = rowContentHash src
    let shardStamp = if stdlibScope then "\{stamp}/x" else stamp
    let sp = rowShardPath dir path
    let cached =
      if dir == "" then
        None
      else match readFile sp
        Ok text => decodeRowShard shardStamp path hash text
        Err _ => None
    match cached
      Some (_, digest, rows) => Ok (digest, rows)
      None => match parse src
        Err e => Err (src, e)
        Ok (decls, _) =>
          let all = map (atPath path) (rowsOfDecls modId decls)
          let rows = if stdlibScope then stdlibKeptRows all else all
          let _ =
            if dir == "" then
              ()
            else
              writeShard dir sp (encodeRowShard shardStamp path hash modId rows)
          Ok (rowsDigest rows, rows)

-- A row's location is in the file the shard describes.
atPath : String -> IndexRow -> IndexRow
atPath path r = match r.ixrLoc
  Some (Loc _ a b c d) => { r | ixrLoc = Some (Loc path a b c d) }
  None => r

-- The cache is best-effort: a shard that cannot be written is a miss on the
-- next run, so a failed `makeDirAll` or `makeStagingDir` is skipped silently.
writeShard : String -> String -> String -> <IO> Unit
writeShard dir sp text = match makeDirAll dir
  Err _ => ()
  Ok _ => match makeStagingDir dir
    Err _ => ()
    Ok tmp =>
      stageAndRename tmp sp text
      bestEffort
        "removing the staging dir; a failed write leaves the staged file in it, so it is non-empty"
        (removeDir tmp)

-- A staging dir unique to THIS process, inside `dir`: `rename(2)` fails across
-- filesystems, so it cannot be in /tmp.  `mktemp -d` makes the name because the
-- RNG is seeded identically per process, so two concurrent runs would draw the
-- same "random" name.
export
makeStagingDir : String -> <IO> Result String String
makeStagingDir dir = match runVerb "mktemp" ["-d", "\{dir}/.staging_XXXXXX"]
  Err e => Err e
  Ok (0, out, _) =>
    let made = trimAscii out
    if made == "" then Err "mktemp -d printed no path" else Ok made
  Ok (code, _, err) => Err "mktemp -d exited \{intToString code}: \{err}"

-- Stage `text` under the staging dir `tmp`, then rename it onto `dest` (same
-- filesystem, as `tmp` is inside `dest`'s directory), so a reader sees `dest`
-- whole or not at all.  Best-effort: a failed write leaves nothing at `dest`.
export
stageAndRename : String -> String -> String -> <IO> Unit
stageAndRename tmp dest text =
  let staged = "\{tmp}/shard.sx"
  match writeFile staged text
    Err _ => ()
    Ok _ => match rename staged dest
      Err _ =>
        bestEffort
          "removing the staged file after a failed rename; the shard is simply not written"
          (removeFile staged)
      Ok _ => ()

-- ── the index ───────────────────────────────────────────────────────────────

-- One scope's rows, grouped by name in input order.  `ixsNames` and
-- `ixsModules` describe the exported signed values only: the names and modules
-- a rule can ask `rowsNamed` about with a signature in hand.  `ixsDigest`
-- moves whenever any row of the scope does, or the rows change order.
data IndexScope = IndexScope {
  ixsByName : HashMap String (List IndexRow),
  ixsRows : List IndexRow,
  ixsNames : List String,
  ixsModules : List String,
  ixsWords : Ref (Option (HashMap String Unit)),
  ixsModulePaths : Ref (Option (HashMap String Unit)),
  ixsDigest : String,
}

-- The stdlib's rows and the project's, the project's rows again split by the
-- root each was read under (`ProjectRoot`), which of one file's
-- wildcard-imported modules are files of the project (`withLocalModStates`),
-- and, on an index a file's rules are handed under `--cache`, the log of what
-- they asked (`recording`).  A project index holds both scopes, and a rule that
-- wants the stdlib alone asks the stdlib scope.  The project scope holds every
-- root of the run; a rule whose verdict must not depend on which other
-- projects a run lints asks the scope of its file's own root (`RootScope`).
-- The type is abstract: the accessors below are the only way to read it, and
-- each one goes through `asked`, so nothing a rule learns from the index
-- escapes the log.
export data ProjectIndex =
  ProjectIndex IndexScope IndexScope (List ProjectRoot) (List (String, Bool)) (Option (HashMap String String))

-- The rows of the files under one project root (a canonical directory path),
-- with the combined digest of their row digests, and the projects it depends
-- on, each as (the name it is declared under, its root).  The scope is grouped
-- on the first question about this root, so a run that asks none pays nothing.
data ProjectRoot = ProjectRoot {
  prRoot : String,
  prRows : List IndexRow,
  prDigest : String,
  prDeps : List (String, String),
  prScope : Ref (Option IndexScope),
}

emptyScope : IndexScope
emptyScope = IndexScope {
  ixsByName = new (),
  ixsRows = [],
  ixsNames = [],
  ixsModules = [],
  ixsWords = Ref None,
  ixsModulePaths = Ref None,
  ixsDigest = "",
}

export
emptyProjectIndex : ProjectIndex
emptyProjectIndex = ProjectIndex emptyScope emptyScope [] [] None

-- The same, each scope carrying the combined digest of its files' row digests
-- (`combineDigests`); a scope given no digest digests its rows itself.
export
mkProjectIndexWith : String ->
  String ->
  List IndexRow ->
  List IndexRow ->
  ProjectIndex
mkProjectIndexWith stdDigest projDigest stdlibRows projectRows =
  ProjectIndex
    (mkScope stdDigest stdlibRows)
    (mkScope projDigest projectRows)
    []
    []
    None

-- The index over the stdlib's rows and those of each project root, given as
-- (canonical root, the row digests of its files, their rows).  The project
-- scope is every root's rows in the order given, with the combined digest of
-- every file's row digest, as `mkProjectIndexWith` would have it.  A run of
-- one root shares that scope with the root rather than grouping it twice.
export
mkProjectIndexRoots : String ->
  List IndexRow ->
  List (String, List String, List IndexRow) ->
  ProjectIndex
mkProjectIndexRoots stdDigest stdlibRows roots =
  mkProjectIndexDeps stdDigest stdlibRows roots [] []

-- `mkProjectIndexRoots` with dependencies: `depRoots` are the projects read
-- only because a linted root depends on them, given like `roots` and kept out
-- of the project scope, and `deps` names each root's dependencies, transitively,
-- as (name, root).  A root's scope (`RootScope`) holds its own rows and those
-- of its dependencies, each dependency's module ids under the name it is
-- declared as, as an importer spells them.
export
mkProjectIndexDeps : String ->
  List IndexRow ->
  List (String, List String, List IndexRow) ->
  List (String, List String, List IndexRow) ->
  List (String, List (String, String)) ->
  ProjectIndex
mkProjectIndexDeps stdDigest stdlibRows roots depRoots deps =
  let proj =
    mkScope
      (combineDigests (flatMap ((_, ds, _) => ds) roots))
      (flatMap ((_, _, rows) => rows) roots)
  let shared = listLen roots == 1
  ProjectIndex
    (mkScope stdDigest stdlibRows)
    proj
    (map (projectRoot shared proj deps) roots
      ++ map (projectRoot False proj []) depRoots)
    []
    None

projectRoot : Bool ->
  IndexScope ->
  List (String, List (String, String)) ->
  (String, List String, List IndexRow) ->
  ProjectRoot
projectRoot shared proj deps (root, digests, rows) =
  let rootDeps = optionOr [] (lookup root deps)
  ProjectRoot {
    prRoot = root,
    prRows = rows,
    prDigest = combineDigests digests,
    prDeps = rootDeps,
    prScope = Ref (if shared && isEmptyL rootDeps then Some proj else None),
  }

-- One digest for a list of per-file row digests, in file order.  It moves when
-- a file's names, kinds, signatures, arities, fields, exports or row order
-- move, and not when only a position or a body does.
export
combineDigests : List String -> String
combineDigests digests =
  let joined = joinWith ";" digests
  "\{listLen digests}.\{hashStringHex joined}.\{stringLength joined}"

-- Every row of both scopes in one string: the stdlib scope's digest, then the
-- project scope's, then, when a root has dependencies, every root's
-- dependencies with their digests.  Equal fingerprints mean every question has
-- the answer it had, so it is the fast half of a cached finding's key
-- (`answersHold` is the other).
export
indexFingerprint : ProjectIndex -> String
indexFingerprint ix =
  let _ = asked ix (QScope StdlibScope)
  let _ = asked ix (QScope ProjectScope)
  "\{scopeDigestOf ix StdlibScope}/\{scopeDigestOf ix ProjectScope}\{depsFingerprint ix}"

depsFingerprint : ProjectIndex -> String
depsFingerprint (ProjectIndex _ _ roots _ _) =
  match filterList (r => isNonEmptyL r.prDeps) roots
    [] => ""
    withDeps =>
      let edges = map (r => "\{r.prRoot}>\{depsText roots r}") withDeps
      "/\{combineDigests edges}"

-- A root's dependencies, each named with its root and digest.
depsText : List ProjectRoot -> ProjectRoot -> String
depsText roots r =
  joinWith
    ","
    (map ((name, d) => "\{name}=\{d.prRoot}:\{d.prDigest}") (depsOf roots r))

-- A root's dependencies that the index read, each with the name it is
-- declared under.
depsOf : List ProjectRoot -> ProjectRoot -> List (String, ProjectRoot)
depsOf roots r = flatMap (depNamed roots) r.prDeps

depNamed : List ProjectRoot -> (String, String) -> List (String, ProjectRoot)
depNamed roots (name, depRoot) =
  map (d => (name, d)) (filterList (d => d.prRoot == depRoot) roots)

mkScope : String -> List IndexRow -> IndexScope
mkScope digest rows =
  let m = new ()
  -- prepending the rows last-first keeps each name's rows in input order
  each
    (r => insertInPlace r.ixrName (r :: getOr [] r.ixrName m) m)
    (reverse rows)
  let signed = filterList isExportedSigValue rows
  IndexScope {
    ixsByName = m,
    ixsRows = rows,
    ixsNames = sortedUnique (map rowName signed),
    ixsModules = sortedUnique (map rowModule signed),
    ixsWords = Ref None,
    ixsModulePaths = Ref None,
    ixsDigest = if digest == "" then rowsDigest rows else digest,
  }

-- The bare words a scope declares besides its row names: every record field
-- of a constructor row and every dot-separated segment of a module id.  Built
-- on the first `QWord` question, so a run that asks none pays nothing.
scopeWords : IndexScope -> HashMap String Unit
scopeWords s = match !s.ixsWords
  Some words => words
  None =>
    let words = new ()
    wordsInto "" s.ixsRows words
    s.ixsWords := Some words
    words

-- A scope's rows come grouped by module, so a module id is split once per run
-- of its rows rather than once per row.
wordsInto : String -> List IndexRow -> HashMap String Unit -> Unit
wordsInto _ [] _ = ()
wordsInto prev (r :: rest) words =
  insertNames r.ixrFields words
  if r.ixrModule == prev then () else insertNames (split "." r.ixrModule) words
  wordsInto r.ixrModule rest words

-- Every spelling a scope's module ids answer to: `a.b.c`, `b.c` and `c` for the
-- module `a.b.c`.  Built on the first `QModule` question.
scopeModulePaths : IndexScope -> HashMap String Unit
scopeModulePaths s = match !s.ixsModulePaths
  Some paths => paths
  None =>
    let paths = new ()
    each
      (m => insertNames (pathTails m) paths)
      (sortedUnique (map rowModule s.ixsRows))
    s.ixsModulePaths := Some paths
    paths

pathTails : String -> List String
pathTails path = match splitOnce "." path
  Some (_, rest) => path :: pathTails rest
  None => [path]

isExportedSigValue : IndexRow -> Bool
isExportedSigValue r = r.ixrKind == RkValue && r.ixrExported && rowHasSig r

rowName : IndexRow -> String
rowName r = r.ixrName

rowModule : IndexRow -> String
rowModule r = r.ixrModule

sortedUnique : List String -> List String
sortedUnique xs = dropRepeats (sortBy stringCompare xs)

-- The input is sorted, so equal names are adjacent.
dropRepeats : List String -> List String
dropRepeats [] = []
dropRepeats [x] = [x]
dropRepeats (a :: b :: rest) =
  if a == b then dropRepeats (b :: rest) else a :: dropRepeats (b :: rest)

scopeNamed : IndexScope -> Ns -> String -> List IndexRow
scopeNamed s ns name =
  filterList (r => rowNs r.ixrKind == ns) (getOr [] name s.ixsByName)

-- Which set of an index's rows a question is about: the project's (every root
-- of the run), the stdlib's, or those of the one project root named.
data Scope = ProjectScope | StdlibScope | RootScope String deriving (Eq)

scopeOf : ProjectIndex -> Scope -> IndexScope
scopeOf (ProjectIndex _ proj _ _ _) ProjectScope = proj
scopeOf (ProjectIndex std _ _ _ _) StdlibScope = std
scopeOf (ProjectIndex _ _ roots _ _) (RootScope root) = rootScope root roots

-- A root the index did not read has no rows.
rootScope : String -> List ProjectRoot -> IndexScope
rootScope root roots = match filterList (r => r.prRoot == root) roots
  [] => emptyScope
  r :: _ => match !r.prScope
    Some s => s
    None =>
      let s = withDepsScope roots r
      r.prScope := Some s
      s

-- A root's own rows, then each dependency's with its module ids under the name
-- the dependency is declared as.
withDepsScope : List ProjectRoot -> ProjectRoot -> IndexScope
withDepsScope known r = match depsOf known r
  [] => mkScope r.prDigest r.prRows
  found =>
    mkScope
      (combineDigests (r.prDigest :: map depDigest found))
      (r.prRows ++ flatMap depRows found)

depDigest : (String, ProjectRoot) -> String
depDigest (name, d) = "\{name}=\{d.prDigest}"

depRows : (String, ProjectRoot) -> List IndexRow
depRows (name, d) =
  map (row => { row | ixrModule = "\{name}.\{row.ixrModule}" }) d.prRows

-- The deepest root of the index that `path` lies under, or "" when none does.
-- The roots are the project roots of the linted files (the nearest
-- `medaka.toml` above each, or its own directory), and no other root lies
-- between a linted file and its own root, so the deepest root above a linted
-- file is its own project.
ownerRootOf : List ProjectRoot -> String -> String
ownerRootOf roots path = go "" roots
  where
    go best [] = best
    go best (r :: rest) =
      if stringLength r.prRoot > stringLength best
        && startsWith "\{r.prRoot}/" path then
        go r.prRoot rest
      else
        go best rest

scopeDigestOf : ProjectIndex -> Scope -> String
scopeDigestOf ix scope =
  let s = scopeOf ix scope
  s.ixsDigest

-- ── questions and their answers ─────────────────────────────────────────────

-- Every question a rule can ask: the rows of a scope named `name` in `ns`;
-- every row of a scope; whether a word is a record field or module segment of
-- a scope (`QWord`); whether a dotted path is a module id of a scope or the last
-- segments of one (`QModule`); whether any row of the project or stdlib scope is in a
-- module; whether a stdlib module exports a signed value; whether a module the
-- file imports with `*` is a file of the project (`QLocalMod`, answered from
-- the states `withLocalModStates` was given); which root of the index a file
-- path lies under (`QOwner`).  Each accessor below asks one or two of these and
-- nothing else.
data Query =
  | QNamed Scope Ns String
  | QScope Scope
  | QKnows String
  | QValueModule String
  | QLocalMod String
  | QWord Scope String
  | QModule Scope String
  | QOwner String

-- What the index returns for a `Query`.  The constructors are kinds of reply,
-- not failure and success.
data Reply = ARows (List IndexRow) | AYes Bool | AText String

answerOf : ProjectIndex -> Query -> Reply
answerOf ix (QNamed scope ns name) =
  ARows (scopeNamed (scopeOf ix scope) ns name)
answerOf ix (QScope scope) =
  let s = scopeOf ix scope
  ARows s.ixsRows
answerOf ix (QKnows modId) =
  let inModule = r => r.ixrModule == modId
  let proj = scopeOf ix ProjectScope
  let std = scopeOf ix StdlibScope
  AYes (anyList inModule proj.ixsRows || anyList inModule std.ixsRows)
answerOf ix (QValueModule modId) =
  let std = scopeOf ix StdlibScope
  AYes (elem modId std.ixsModules)
answerOf ix (QLocalMod modId) = AYes (localModState ix modId == Some True)
answerOf ix (QWord scope word) = AYes (has word (scopeWords (scopeOf ix scope)))
answerOf ix (QModule scope path) =
  AYes (has path (scopeModulePaths (scopeOf ix scope)))
answerOf (ProjectIndex _ _ roots _ _) (QOwner path) =
  AText (ownerRootOf roots path)

-- Whether `modId` is a file of the project, where the file's states say; `None`
-- for a module they do not cover.
localModState : ProjectIndex -> String -> Option Bool
localModState (ProjectIndex _ _ _ states _) modId = lookup modId states

-- What an answer is compared by when a cached finding is checked against
-- today's index.  Rows are digested in the order returned, every field but the
-- location included (`rowKeyText`), so the empty answer, a second candidate, a
-- moved definition and an export or kind change each digest differently.  A
-- whole scope is its digest.
answerDigest : ProjectIndex -> Query -> Reply -> String
answerDigest ix (QScope scope) _ = scopeDigestOf ix scope
answerDigest ix (QLocalMod modId) _ = match localModState ix modId
  Some True => "t"
  Some False => "f"
  None => "?"
answerDigest _ _ (ARows rows) = rowsDigest rows
answerDigest _ _ (AYes yes) = if yes then "t" else "f"
answerDigest _ _ (AText text) = text

-- A question as stored with the findings that depended on it.  A root scope is
-- stored without its root: the one `QOwner` question of the same log names it
-- (`answersHold`), so a file's many questions do not each repeat a path.
queryKey : Query -> String
queryKey (QNamed scope ns name) = "n\{scopeTag scope}\{nsTag ns}:\{name}"
queryKey (QScope scope) = "a\{scopeTag scope}"
queryKey (QKnows modId) = "k:\{modId}"
queryKey (QValueModule modId) = "m:\{modId}"
queryKey (QLocalMod modId) = "l:\{modId}"
queryKey (QWord scope word) = "w\{scopeTag scope}:\{word}"
queryKey (QModule scope path) = "p\{scopeTag scope}:\{path}"
queryKey (QOwner path) = "o:\{path}"

scopeTag : Scope -> String
scopeTag ProjectScope = "p"
scopeTag StdlibScope = "s"
scopeTag (RootScope _) = "r"

nsTag : Ns -> String
nsTag NsValue = "v"
nsTag NsType = "t"

-- The question a stored key names, or `None` for a key this binary does not
-- write; such a key holds no answer, so its findings are re-made.  A root
-- scope comes back with the root `root` (`answersHold` passes the one its log's
-- `QOwner` answer named).
readQuery : String -> String -> Option Query
readQuery root key =
  let n = stringLength key
  let tag = stringSlice 0 1 key
  if tag == "n" && n >= 4 && stringSlice 3 4 key == ":" then match (
    scopeOfTag root (stringSlice 1 2 key),
    nsOfTag (stringSlice 2 3 key),
  )
    (Some scope, Some ns) => Some (QNamed scope ns (stringSlice 4 n key))
    _ => None
  else if tag == "a" && n == 2 then
    map QScope (scopeOfTag root (stringSlice 1 2 key))
  else if tag == "k" && n >= 2 && stringSlice 1 2 key == ":" then
    Some (QKnows (stringSlice 2 n key))
  else if tag == "m" && n >= 2 && stringSlice 1 2 key == ":" then
    Some (QValueModule (stringSlice 2 n key))
  else if tag == "l" && n >= 2 && stringSlice 1 2 key == ":" then
    Some (QLocalMod (stringSlice 2 n key))
  else if tag == "w" && n >= 3 && stringSlice 2 3 key == ":" then
    map
      (scope => QWord scope (stringSlice 3 n key))
      (scopeOfTag root (stringSlice 1 2 key))
  else if tag == "p" && n >= 3 && stringSlice 2 3 key == ":" then
    map
      (scope => QModule scope (stringSlice 3 n key))
      (scopeOfTag root (stringSlice 1 2 key))
  else if tag == "o" && n >= 2 && stringSlice 1 2 key == ":" then
    Some (QOwner (stringSlice 2 n key))
  else
    None

scopeOfTag : String -> String -> Option Scope
scopeOfTag root t =
  if t == "p" then
    Some ProjectScope
  else if t == "s" then
    Some StdlibScope
  else if t == "r" then
    Some (RootScope root)
  else
    None

nsOfTag : String -> Option Ns
nsOfTag t =
  if t == "v" then Some NsValue else if t == "t" then Some NsType else None

-- The scopes whose digest decides a question's answer: once a rule has asked
-- for every row of those scopes, the narrower question adds nothing to the log.
scopesOf : Query -> List Scope
scopesOf (QNamed scope _ _) = [scope]
scopesOf (QScope _) = []
scopesOf (QKnows _) = [ProjectScope, StdlibScope]
scopesOf (QValueModule _) = [StdlibScope]
scopesOf (QLocalMod _) = []
scopesOf (QWord scope _) = [scope]
scopesOf (QModule scope _) = [scope]
scopesOf (QOwner _) = []

-- The one way any accessor reads the index: answers `q`, and on a recording
-- index logs the question with the digest of its answer.
asked : ProjectIndex -> Query -> Reply
asked ix q =
  let a = answerOf ix q
  let _ = match ix
    ProjectIndex _ _ _ _ (Some log) => logAnswer log ix q a
    ProjectIndex _ _ _ _ None => ()
  a

logAnswer : HashMap String String -> ProjectIndex -> Query -> Reply -> Unit
logAnswer log ix q a =
  if subsumed log q then
    ()
  else
    insertInPlace (queryKey q) (answerDigest ix q a) log

subsumed : HashMap String String -> Query -> Bool
subsumed log q = match scopesOf q
  [] => False
  scopes => allList (s => has (queryKey (QScope s)) log) scopes

rowsAsked : ProjectIndex -> Query -> List IndexRow
rowsAsked ix q = match asked ix q
  ARows rows => rows
  _ => []

yesAsked : ProjectIndex -> Query -> Bool
yesAsked ix q = match asked ix q
  AYes yes => yes
  _ => False

textAsked : ProjectIndex -> Query -> String
textAsked ix q = match asked ix q
  AText text => text
  _ => ""

-- ── recording ───────────────────────────────────────────────────────────────

-- The same index with an empty log, for one file's rules.
export
recording : ProjectIndex -> ProjectIndex
recording (ProjectIndex std proj roots locals _) =
  ProjectIndex std proj roots locals (Some (new ()))

-- A question as stored (`queryKey`) and the digest of the answer it had.
public export data Answer = Answer {
  ansQuestion : String,
  ansDigest : String,
} deriving (Eq, Debug)

-- What the rules handed `ix` asked, each question with the digest of its
-- answer, sorted by question.  A question a later whole-scope question covers
-- is dropped.  Empty on an index that is not recording.
export
recordedAnswers : ProjectIndex -> List Answer
recordedAnswers (ProjectIndex _ _ _ _ None) = []
recordedAnswers (ProjectIndex _ _ _ _ (Some log)) =
  sortBy
    (x y => stringCompare x.ansQuestion y.ansQuestion)
    (map
      ((key, digest) => Answer { ansQuestion = key, ansDigest = digest })
      (filterList (kv => not (keyCovered log (fst kv))) (entries log)))

keyCovered : HashMap String String -> String -> Bool
keyCovered log key = match readQuery "" key
  Some q => subsumed log q
  None => False

-- Whether `ix` gives every recorded question an answer with the recorded
-- digest.  A question this binary cannot read does not hold.  A root-scope
-- question is asked of the root the log's `QOwner` answers named; a log whose
-- owner questions named two roots does not hold, since its root-scope keys
-- cannot say which they meant.  The questions are asked like any other, so on
-- a recording index they are logged too.
export
answersHold : ProjectIndex -> List Answer -> Bool
answersHold ix recorded =
  match unique (map ansDigestOf (filterList isOwnerAnswer recorded))
    [] => allList (answerHolds ix "") recorded
    [root] => allList (answerHolds ix root) recorded
    _ => False

isOwnerAnswer : Answer -> Bool
isOwnerAnswer a = startsWith "o:" a.ansQuestion

ansDigestOf : Answer -> String
ansDigestOf a = a.ansDigest

answerHolds : ProjectIndex -> String -> Answer -> Bool
answerHolds ix root a = match readQuery root a.ansQuestion
  None => False
  Some q => answerDigest ix q (asked ix q) == a.ansDigest

-- ── the accessors ───────────────────────────────────────────────────────────

-- Every candidate for `name` in `ns`: the project's rows, then the stdlib's.
export
rowsNamed : ProjectIndex -> Ns -> String -> List IndexRow
rowsNamed ix ns name =
  rowsAsked ix (QNamed ProjectScope ns name)
    ++ rowsAsked ix (QNamed StdlibScope ns name)

-- The stdlib's candidates alone.
export
stdlibRowsNamed : ProjectIndex -> Ns -> String -> List IndexRow
stdlibRowsNamed ix ns name = rowsAsked ix (QNamed StdlibScope ns name)

-- The project's candidates alone.
export
projectRowsNamed : ProjectIndex -> Ns -> String -> List IndexRow
projectRowsNamed ix ns name = rowsAsked ix (QNamed ProjectScope ns name)

-- Candidates for `name` declared in module `modId` (still a list: a name can
-- be a value and a constructor, or be declared twice).
export
rowsIn : ProjectIndex -> String -> Ns -> String -> List IndexRow
rowsIn ix modId ns name =
  filterList (r => r.ixrModule == modId) (rowsNamed ix ns name)

-- Every row of a scope, in file order.
export
stdlibRows : ProjectIndex -> List IndexRow
stdlibRows ix = rowsAsked ix (QScope StdlibScope)

export
projectRows : ProjectIndex -> List IndexRow
projectRows ix = rowsAsked ix (QScope ProjectScope)

-- The sorted names of the stdlib's exported signed values.
export
stdlibValueNames : ProjectIndex -> List String
stdlibValueNames ix =
  let _ = asked ix (QScope StdlibScope)
  let std = scopeOf ix StdlibScope
  std.ixsNames

-- Whether `modId` is a stdlib module that exports a signed value.  The index can
-- vouch for nothing about any other module.
export
stdlibHasValueModule : ProjectIndex -> String -> Bool
stdlibHasValueModule ix modId = yesAsked ix (QValueModule modId)

-- Whether any row of module `modId` is in the index: an abstain test for a
-- module the index never read.
export
indexKnowsModule : ProjectIndex -> String -> Bool
indexKnowsModule ix modId = yesAsked ix (QKnows modId)

-- The project root a file belongs to, as the index read it.  Abstract: the
-- only way to have one is `fileRootOf`, which logs the question, so every
-- root-scope question in a log is about a root the log names.
export data FileRoot = FileRoot String

-- The project root of the index that the file at canonical `path` belongs to;
-- the root "" when the index read none it lies under.  The answer is logged, so
-- a finding made against one root is not served once the file belongs to
-- another.
export
fileRootOf : ProjectIndex -> String -> FileRoot
fileRootOf ix path = FileRoot (textAsked ix (QOwner path))

-- Every candidate for `name` in `ns` among the rows of the file's project root,
-- then the stdlib's: never a row of another project the run happens to read.
export
rootRowsNamed : ProjectIndex -> FileRoot -> Ns -> String -> List IndexRow
rootRowsNamed ix (FileRoot root) ns name =
  rowsAsked ix (QNamed (RootScope root) ns name)
    ++ rowsAsked ix (QNamed StdlibScope ns name)

-- Whether `word` is a record field of some constructor row or a segment of
-- some module id, among the rows of the file's project root or the stdlib's.
export
rootKnowsWord : ProjectIndex -> FileRoot -> String -> Bool
rootKnowsWord ix (FileRoot root) word =
  yesAsked ix (QWord (RootScope root) word)
    || yesAsked ix (QWord StdlibScope word)

-- The rows named `name` in the project of the file at canonical `file`, parted into
-- those of the modules `path` names, by a whole id (`tools.lint`) or its last
-- segments (`lint`), and the rest.  `None` when the index cannot vouch for the
-- answer:
--   * `path` names no module there, or `path.name` is a module itself;
--   * `path` names a stdlib module, of which the index holds only the exports;
--   * the file lies in the root directory itself.  For a file under no manifest
--     that is any directory, and the ones below it are no part of its project.
export
rootModuleRowsNamed : ProjectIndex ->
  String ->
  String ->
  String ->
  Option (List IndexRow, List IndexRow)
rootModuleRowsNamed ix file path name =
  let root = textAsked ix (QOwner file)
  let scope = RootScope root
  if dirname file /= root
    && not (yesAsked ix (QModule StdlibScope path))
    && yesAsked ix (QModule scope path)
    && not (yesAsked ix (QModule scope "\{path}.\{name}")) then
    Some
      (partition
        (r => r.ixrModule == path || endsWith ".\{path}" r.ixrModule)
        (rowsAsked ix (QNamed scope NsValue name)
          ++ rowsAsked ix (QNamed scope NsType name)))
  else
    None

-- The same index told which modules a file imports with `*` are files of the
-- project (`True`) and which are not.  A module the states do not name answers
-- `?`, which no recorded answer equals.
export
withLocalModStates : List (String, Bool) -> ProjectIndex -> ProjectIndex
withLocalModStates states (ProjectIndex std proj roots _ log) =
  ProjectIndex std proj roots states log

-- Whether `modId` is a file of the project, asked as one question so a
-- recording index logs the answer, present or absent.
export
localModAsked : ProjectIndex -> String -> Bool
localModAsked ix modId = yesAsked ix (QLocalMod modId)

-- The module a recorded question asks about, when it is a `QLocalMod`.
export
localModOfKey : String -> Option String
localModOfKey key = match readQuery "" key
  Some (QLocalMod modId) => Some modId
  _ => None
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Ty" true) (mem "EffAtomTy" true) (mem "Constraint" true) (mem "Decl" true) (mem "DataVis" true) (mem "Variant" true) (mem "ConPayload" true) (mem "Field" true) (mem "IfaceMethod" true) (mem "ExternDecl" true) (mem "LetBind" true) (mem "tyConUnresolved" false))))
(DUse false (UseGroup ("frontend" "ast_codec") ((mem "sexpTy" false) (mem "readTy" false))))
(DUse false (UseGroup ("support" "sexp_value") ((mem "SExp" true) (mem "SexpCursor" false) (mem "renderSExp" false) (mem "atomText" false) (mem "cursorOf" false) (mem "cursorFailed" false) (mem "cursorAtEnd" false) (mem "cursorOpen" false) (mem "cursorClose" false) (mem "cursorInt" false) (mem "cursorAtom" false) (mem "cursorChar" false) (mem "cursorList" false) (mem "cursorPeek" false) (mem "cursorAdvance" false) (mem "cursorFail" false) (mem "cursorSkipText" false) (mem "isCloseByte" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "listLen" false) (mem "filterList" false) (mem "anyList" false) (mem "allList" false) (mem "startsWith" false) (mem "insertNames" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false))))
(DUse false (UseGroup ("string") ((mem "trimAscii" false) (mem "split" false) (mem "splitOnce" false) (mem "endsWith" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "insertInPlace" false) (mem "has" false) (mem "getOr" false) (mem "entries" false))))
(DUse false (UseGroup ("list") ((mem "partition" false) (mem "sortBy" false) (mem "reverse" false) (mem "unique" false) (mem "lookup" false))))
(DUse false (UseGroup ("path") ((mem "basename" false) (mem "dirname" false))))
(DUse false (UseGroup ("fs") ((mem "makeDirAll" false))))
(DUse false (UseGroup ("io") ((mem "runVerb" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" false) (mem "ParseError" false))))
(DData Public "RowKind" () ((variant "RkValue" (ConPos)) (variant "RkCtor" (ConPos)) (variant "RkType" (ConPos)) (variant "RkIface" (ConPos)) (variant "RkMethod" (ConPos))) ())
(DImpl true "Eq" ((TyCon "RowKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "RkValue") (PCon "RkValue")) () (EVar "True")) (arm (PTuple (PCon "RkCtor") (PCon "RkCtor")) () (EVar "True")) (arm (PTuple (PCon "RkType") (PCon "RkType")) () (EVar "True")) (arm (PTuple (PCon "RkIface") (PCon "RkIface")) () (EVar "True")) (arm (PTuple (PCon "RkMethod") (PCon "RkMethod")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "Ns" () ((variant "NsValue" (ConPos)) (variant "NsType" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Ns")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NsValue") (PCon "NsValue")) () (EVar "True")) (arm (PTuple (PCon "NsType") (PCon "NsType")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Abstract "SigSlot" () ((variant "NoSig" (ConPos)) (variant "SigVal" (ConPos (TyCon "Ty"))) (variant "SigRaw" (ConPos (TyCon "String")))) ())
(DData Public "IndexRow" () ((variant "IndexRow" (ConNamed (field "ixrModule" (TyCon "String")) (field "ixrName" (TyCon "String")) (field "ixrKind" (TyCon "RowKind")) (field "ixrSig" (TyCon "SigSlot")) (field "ixrParent" (TyCon "String")) (field "ixrFields" (TyApp (TyCon "List") (TyCon "String"))) (field "ixrArity" (TyCon "Int")) (field "ixrExported" (TyCon "Bool")) (field "ixrLoc" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DTypeSig false "rowNs" (TyFun (TyCon "RowKind") (TyCon "Ns")))
(DFunDef false "rowNs" ((PCon "RkValue")) (EVar "NsValue"))
(DFunDef false "rowNs" ((PCon "RkCtor")) (EVar "NsValue"))
(DFunDef false "rowNs" ((PCon "RkMethod")) (EVar "NsValue"))
(DFunDef false "rowNs" ((PCon "RkType")) (EVar "NsType"))
(DFunDef false "rowNs" ((PCon "RkIface")) (EVar "NsType"))
(DTypeSig true "rowSig" (TyFun (TyCon "IndexRow") (TyApp (TyCon "Option") (TyCon "Ty"))))
(DFunDef false "rowSig" ((PVar "r")) (EApp (EVar "sigOfSlot") (EFieldAccess (EVar "r") "ixrSig")))
(DTypeSig false "sigOfSlot" (TyFun (TyCon "SigSlot") (TyApp (TyCon "Option") (TyCon "Ty"))))
(DFunDef false "sigOfSlot" ((PCon "NoSig")) (EVar "None"))
(DFunDef false "sigOfSlot" ((PCon "SigVal" (PVar "t"))) (EApp (EVar "Some") (EVar "t")))
(DFunDef false "sigOfSlot" ((PCon "SigRaw" (PVar "text"))) (EBlock (DoLet false false (PVar "cur") (EApp (EVar "cursorOf") (EVar "text"))) (DoLet false false (PVar "t") (EApp (EVar "readOptTy") (EVar "cur"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "cursorFailed") (EVar "cur")) (EApp (EVar "not") (EApp (EVar "cursorAtEnd") (EVar "cur")))) (EVar "None") (EVar "t")))))
(DTypeSig true "rowHasSig" (TyFun (TyCon "IndexRow") (TyCon "Bool")))
(DFunDef false "rowHasSig" ((PVar "r")) (EMatch (EFieldAccess (EVar "r") "ixrSig") (arm (PCon "NoSig") () (EVar "False")) (arm (PCon "SigVal" PWild) () (EVar "True")) (arm (PCon "SigRaw" PWild) () (EVar "True"))))
(DTypeSig false "mkRow" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "RowKind") (TyFun (TyCon "SigSlot") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "IndexRow")))))))))))
(DFunDef false "mkRow" ((PVar "m") (PVar "n") (PVar "k") (PVar "sig") (PVar "parent") (PVar "fields") (PVar "arity") (PVar "exp") (PVar "loc")) (ERecordCreate "IndexRow" ((fa "ixrModule" (EVar "m")) (fa "ixrName" (EVar "n")) (fa "ixrKind" (EVar "k")) (fa "ixrSig" (EVar "sig")) (fa "ixrParent" (EVar "parent")) (fa "ixrFields" (EVar "fields")) (fa "ixrArity" (EVar "arity")) (fa "ixrExported" (EVar "exp")) (fa "ixrLoc" (EVar "loc")))))
(DTypeSig true "rowsOfDecls" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "IndexRow")))))
(DFunDef false "rowsOfDecls" ((PVar "modId") (PVar "decls")) (EBlock (DoLet false false (PVar "signed") (EApp (EVar "new") (ELit LUnit))) (DoLet false false (PVar "sigRows") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "sigRowsOf") (EVar "modId")) (EVar "signed"))) (EVar "decls"))) (DoLet false false (PVar "seen") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EBinOp "++" (EVar "sigRows") (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "unsignedRowsOf") (EVar "modId")) (EVar "signed")) (EVar "seen"))) (EVar "decls"))))))
(DTypeSig false "sigOf" (TyFun (TyCon "Ty") (TyCon "SigSlot")))
(DFunDef false "sigOf" ((PVar "t")) (EApp (EVar "SigVal") (EApp (EVar "stripTy") (EVar "t"))))
(DTypeSig false "sigRowsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "IndexRow"))))))
(DFunDef false "sigRowsOf" ((PVar "m") (PVar "signed") (PVar "d0")) (ELetGroup ((lgb "go" (clause ((PCon "DTypeSig" (PVar "pub") (PVar "name") (PVar "ty") (PVar "loc"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "name")) (ELit LUnit)) (EVar "signed"))) (DoExpr (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkRow") (EVar "m")) (EVar "name")) (EVar "RkValue")) (EApp (EVar "sigOf") (EVar "ty"))) (ELit (LString ""))) (EListLit)) (ELit (LInt 0))) (EVar "pub")) (EApp (EVar "Some") (EVar "loc"))))))) (clause ((PCon "DExtern" (PRec "ExternDecl" ((rf "edPub" (PVar "pub")) (rf "edName" (PVar "name")) (rf "edTy" (PVar "ty")) (rf "edLoc" (PVar "loc"))) true))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "name")) (ELit LUnit)) (EVar "signed"))) (DoExpr (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkRow") (EVar "m")) (EVar "name")) (EVar "RkValue")) (EApp (EVar "sigOf") (EVar "ty"))) (ELit (LString ""))) (EListLit)) (ELit (LInt 0))) (EVar "pub")) (EApp (EVar "Some") (EVar "loc"))))))) (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "name")) (rf "dataParams" (PVar "ps")) (rf "dataCtors" (PVar "ctors")) (rf "dataNameLoc" (PVar "loc"))) true)) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkRow") (EVar "m")) (EVar "name")) (EVar "RkType")) (EVar "NoSig")) (ELit (LString ""))) (EListLit)) (EApp (EVar "listLen") (EVar "ps"))) (EApp (EVar "visExported") (EVar "vis"))) (EVar "loc")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EApp (EVar "ctorRow") (EVar "m")) (EVar "name")) (EVar "ps")) (EApp (EVar "isPublicVis") (EVar "vis"))) (EVar "loc"))) (EVar "ctors")))) (clause ((PRec "DNewtype" ((rf "newtypePub" (PVar "pub")) (rf "newtypeName" (PVar "name")) (rf "newtypeParams" (PVar "ps")) (rf "newtypeCtor" (PVar "c")) (rf "newtypeFieldTy" (PVar "fty")) (rf "newtypeNameLoc" (PVar "loc"))) true)) (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkRow") (EVar "m")) (EVar "name")) (EVar "RkType")) (EVar "NoSig")) (ELit (LString ""))) (EListLit)) (EApp (EVar "listLen") (EVar "ps"))) (EVar "pub")) (EVar "loc")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkRow") (EVar "m")) (EVar "c")) (EVar "RkCtor")) (EApp (EVar "sigOf") (EApp (EApp (EVar "TyFun") (EVar "fty")) (EApp (EApp (EVar "resultTy") (EVar "name")) (EVar "ps"))))) (EVar "name")) (EListLit)) (ELit (LInt 1))) (EVar "pub")) (EVar "loc")))) (clause ((PRec "DTypeAlias" ((rf "tyAliasPub" (PVar "pub")) (rf "tyAliasName" (PVar "name")) (rf "tyAliasParams" (PVar "ps")) (rf "tyAliasRhs" (PVar "rhs")) (rf "tyAliasNameLoc" (PVar "loc"))) true)) (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkRow") (EVar "m")) (EVar "name")) (EVar "RkType")) (EApp (EVar "sigOf") (EVar "rhs"))) (ELit (LString ""))) (EListLit)) (EApp (EVar "listLen") (EVar "ps"))) (EVar "pub")) (EVar "loc")))) (clause ((PRec "DInterface" ((rf "pub" (PVar "pub")) (rf "name" (PVar "name")) (rf "typarams" (PVar "ps")) (rf "methods" (PVar "ms")) (rf "ifaceNameLoc" (PVar "loc"))) true)) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkRow") (EVar "m")) (EVar "name")) (EVar "RkIface")) (EVar "NoSig")) (ELit (LString ""))) (EListLit)) (EApp (EVar "listLen") (EVar "ps"))) (EVar "pub")) (EVar "loc")) (EApp (EApp (EVar "filterMap") (EApp (EApp (EApp (EVar "methodRow") (EVar "m")) (EVar "name")) (EVar "pub"))) (EVar "ms")))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "d0"))))
(DTypeSig false "isPublicVis" (TyFun (TyCon "DataVis") (TyCon "Bool")))
(DFunDef false "isPublicVis" ((PCon "VisPublic")) (EVar "True"))
(DFunDef false "isPublicVis" ((PCon "VisAbstract")) (EVar "False"))
(DFunDef false "isPublicVis" ((PCon "VisPrivate")) (EVar "False"))
(DTypeSig false "visExported" (TyFun (TyCon "DataVis") (TyCon "Bool")))
(DFunDef false "visExported" ((PCon "VisPrivate")) (EVar "False"))
(DFunDef false "visExported" ((PCon "VisAbstract")) (EVar "True"))
(DFunDef false "visExported" ((PCon "VisPublic")) (EVar "True"))
(DTypeSig false "resultTy" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty"))))
(DFunDef false "resultTy" ((PVar "name") (PVar "params")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "t") (PVar "p")) (EApp (EApp (EVar "TyApp") (EVar "t")) (EApp (EVar "TyVar") (EVar "p"))))) (EApp (EApp (EVar "tyConUnresolved") (EVar "name")) (EVar "None"))) (EVar "params")))
(DTypeSig false "funTy" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "funTy" ((PList) (PVar "result")) (EVar "result"))
(DFunDef false "funTy" ((PCons (PVar "t") (PVar "rest")) (PVar "result")) (EApp (EApp (EVar "TyFun") (EVar "t")) (EApp (EApp (EVar "funTy") (EVar "rest")) (EVar "result"))))
(DTypeSig false "ctorRow" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Variant") (TyCon "IndexRow"))))))))
(DFunDef false "ctorRow" ((PVar "m") (PVar "parent") (PVar "ps") (PVar "exp") (PVar "loc") (PCon "Variant" (PVar "c") (PCon "ConPos" (PVar "tys")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkRow") (EVar "m")) (EVar "c")) (EVar "RkCtor")) (EApp (EVar "sigOf") (EApp (EApp (EVar "funTy") (EVar "tys")) (EApp (EApp (EVar "resultTy") (EVar "parent")) (EVar "ps"))))) (EVar "parent")) (EListLit)) (EApp (EVar "listLen") (EVar "tys"))) (EVar "exp")) (EVar "loc")))
(DFunDef false "ctorRow" ((PVar "m") (PVar "parent") (PVar "ps") (PVar "exp") (PVar "loc") (PCon "Variant" (PVar "c") (PCon "ConNamed" (PVar "fields") PWild))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkRow") (EVar "m")) (EVar "c")) (EVar "RkCtor")) (EApp (EVar "sigOf") (EApp (EApp (EVar "funTy") (EApp (EApp (EVar "map") (EVar "fieldTy")) (EVar "fields"))) (EApp (EApp (EVar "resultTy") (EVar "parent")) (EVar "ps"))))) (EVar "parent")) (EApp (EApp (EVar "map") (EVar "fieldName")) (EVar "fields"))) (EApp (EVar "listLen") (EVar "fields"))) (EVar "exp")) (EVar "loc")))
(DTypeSig false "fieldTy" (TyFun (TyCon "Field") (TyCon "Ty")))
(DFunDef false "fieldTy" ((PCon "Field" PWild (PVar "t"))) (EVar "t"))
(DTypeSig false "fieldName" (TyFun (TyCon "Field") (TyCon "String")))
(DFunDef false "fieldName" ((PCon "Field" (PVar "n") PWild)) (EVar "n"))
(DTypeSig false "methodRow" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "Option") (TyCon "IndexRow")))))))
(DFunDef false "methodRow" (PWild PWild PWild (PCon "IfaceMethod" PWild (PCon "TyVar" (PLit (LString "_"))) PWild PWild)) (EVar "None"))
(DFunDef false "methodRow" ((PVar "m") (PVar "iface") (PVar "pub") (PCon "IfaceMethod" (PVar "n") (PVar "ty") PWild (PVar "loc"))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkRow") (EVar "m")) (EVar "n")) (EVar "RkMethod")) (EApp (EVar "sigOf") (EVar "ty"))) (EVar "iface")) (EListLit)) (ELit (LInt 0))) (EVar "pub")) (EVar "loc"))))
(DTypeSig false "unsignedRowsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "IndexRow")))))))
(DFunDef false "unsignedRowsOf" ((PVar "m") (PVar "signed") (PVar "seen") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "DFunDef" (PVar "pub") (PVar "name") PWild PWild (PVar "loc") PWild)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "unsignedRow") (EVar "m")) (EVar "signed")) (EVar "seen")) (EVar "pub")) (EVar "name")) (EVar "loc"))) (clause ((PCon "DLetGroup" (PVar "pub") (PVar "binds"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "b")) (EApp (EApp (EApp (EApp (EApp (EVar "letRow") (EVar "m")) (EVar "signed")) (EVar "seen")) (EVar "pub")) (EVar "b")))) (EVar "binds"))) (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "letRow" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Bool") (TyFun (TyCon "LetBind") (TyApp (TyCon "List") (TyCon "IndexRow"))))))))
(DFunDef false "letRow" ((PVar "m") (PVar "signed") (PVar "seen") (PVar "pub") (PCon "LetBind" (PVar "n") PWild (PVar "loc") PWild)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "unsignedRow") (EVar "m")) (EVar "signed")) (EVar "seen")) (EVar "pub")) (EVar "n")) (EVar "loc")))
(DTypeSig false "unsignedRow" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "IndexRow")))))))))
(DFunDef false "unsignedRow" ((PVar "m") (PVar "signed") (PVar "seen") (PVar "pub") (PVar "name") (PVar "loc")) (EIf (EBinOp "||" (EApp (EApp (EVar "has") (EVar "name")) (EVar "signed")) (EApp (EApp (EVar "has") (EVar "name")) (EVar "seen"))) (EListLit) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkRow") (EVar "m")) (EVar "name")) (EVar "RkValue")) (EVar "NoSig")) (ELit (LString ""))) (EListLit)) (ELit (LInt 0))) (EVar "pub")) (EApp (EVar "Some") (EVar "loc")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "stripTy" (TyFun (TyCon "Ty") (TyCon "Ty")))
(DFunDef false "stripTy" ((PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) true)) (ERecordCreate "TyCon" ((fa "tyConName" (EVar "n")) (fa "tyConLoc" (EVar "None")) (fa "tyConOrigin" (EVar "o")))))
(DFunDef false "stripTy" ((PCon "TyVar" (PVar "v"))) (EApp (EVar "TyVar") (EVar "v")))
(DFunDef false "stripTy" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "TyApp") (EApp (EVar "stripTy") (EVar "a"))) (EApp (EVar "stripTy") (EVar "b"))))
(DFunDef false "stripTy" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "TyFun") (EApp (EVar "stripTy") (EVar "a"))) (EApp (EVar "stripTy") (EVar "b"))))
(DFunDef false "stripTy" ((PCon "TyTuple" (PVar "ts"))) (EApp (EVar "TyTuple") (EApp (EApp (EVar "map") (EVar "stripTy")) (EVar "ts"))))
(DFunDef false "stripTy" ((PCon "TyEffect" (PVar "atoms") (PVar "vs") (PVar "t"))) (EApp (EApp (EApp (EVar "TyEffect") (EApp (EApp (EVar "map") (EVar "stripAtom")) (EVar "atoms"))) (EVar "vs")) (EApp (EVar "stripTy") (EVar "t"))))
(DFunDef false "stripTy" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EApp (EApp (EVar "TyConstrained") (EApp (EApp (EVar "map") (EVar "stripConstraint")) (EVar "cs"))) (EApp (EVar "stripTy") (EVar "t"))))
(DFunDef false "stripTy" ((PCon "TyNamed" (PVar "n") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EVar "TyNamed") (EVar "n")) (EApp (EVar "stripTy") (EVar "t"))) (EApp (EApp (EVar "map") (EVar "stripAtom")) (EVar "e"))))
(DFunDef false "stripTy" ((PCon "TyQual" (PVar "t") (PVar "ps") PWild)) (EApp (EApp (EApp (EVar "TyQual") (EApp (EVar "stripTy") (EVar "t"))) (EVar "ps")) (EVar "None")))
(DFunDef false "stripTy" ((PCon "TyRow" (PVar "atoms") (PVar "vs") PWild)) (EApp (EApp (EApp (EVar "TyRow") (EApp (EApp (EVar "map") (EVar "stripAtom")) (EVar "atoms"))) (EVar "vs")) (EVar "None")))
(DFunDef false "stripTy" ((PCon "TyAuth" (PVar "ps") PWild)) (EApp (EApp (EVar "TyAuth") (EVar "ps")) (EVar "None")))
(DTypeSig false "stripAtom" (TyFun (TyCon "EffAtomTy") (TyCon "EffAtomTy")))
(DFunDef false "stripAtom" ((PVar "a")) (ERecordUpdate (EVar "a") ((fa "eatLoc" (EVar "None")))))
(DTypeSig false "stripConstraint" (TyFun (TyCon "Constraint") (TyCon "Constraint")))
(DFunDef false "stripConstraint" ((PVar "c")) (ERecordUpdate (EVar "c") ((fa "constraintArgs" (EApp (EApp (EVar "map") (EVar "stripTy")) (EFieldAccess (EVar "c") "constraintArgs"))) (fa "constraintLoc" (EVar "None")))))
(DTypeSig true "stdlibKeptRows" (TyFun (TyApp (TyCon "List") (TyCon "IndexRow")) (TyApp (TyCon "List") (TyCon "IndexRow"))))
(DFunDef false "stdlibKeptRows" ((PVar "rows")) (EApp (EApp (EVar "filterList") (EVar "keptInStdlib")) (EVar "rows")))
(DTypeSig false "keptInStdlib" (TyFun (TyCon "IndexRow") (TyCon "Bool")))
(DFunDef false "keptInStdlib" ((PVar "r")) (EBinOp "||" (EFieldAccess (EVar "r") "ixrExported") (EBinOp "==" (EFieldAccess (EVar "r") "ixrModule") (ELit (LString "runtime")))))
(DTypeSig false "kindTag" (TyFun (TyCon "RowKind") (TyCon "String")))
(DFunDef false "kindTag" ((PCon "RkValue")) (ELit (LString "v")))
(DFunDef false "kindTag" ((PCon "RkCtor")) (ELit (LString "c")))
(DFunDef false "kindTag" ((PCon "RkType")) (ELit (LString "t")))
(DFunDef false "kindTag" ((PCon "RkIface")) (ELit (LString "i")))
(DFunDef false "kindTag" ((PCon "RkMethod")) (ELit (LString "m")))
(DTypeSig false "kindOfTag" (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "RowKind"))))
(DFunDef false "kindOfTag" ((PLit (LInt 118))) (EApp (EVar "Some") (EVar "RkValue")))
(DFunDef false "kindOfTag" ((PLit (LInt 99))) (EApp (EVar "Some") (EVar "RkCtor")))
(DFunDef false "kindOfTag" ((PLit (LInt 116))) (EApp (EVar "Some") (EVar "RkType")))
(DFunDef false "kindOfTag" ((PLit (LInt 105))) (EApp (EVar "Some") (EVar "RkIface")))
(DFunDef false "kindOfTag" ((PLit (LInt 109))) (EApp (EVar "Some") (EVar "RkMethod")))
(DFunDef false "kindOfTag" (PWild) (EVar "None"))
(DTypeSig false "slotText" (TyFun (TyCon "SigSlot") (TyCon "String")))
(DFunDef false "slotText" ((PCon "NoSig")) (ELit (LString "()")))
(DFunDef false "slotText" ((PCon "SigVal" (PVar "t"))) (EApp (EVar "renderSExp") (EApp (EVar "SList") (EListLit (EApp (EVar "sexpTy") (EVar "t"))))))
(DFunDef false "slotText" ((PCon "SigRaw" (PVar "text"))) (EVar "text"))
(DTypeSig false "rowKeyText" (TyFun (TyCon "IndexRow") (TyCon "String")))
(DFunDef false "rowKeyText" ((PVar "r")) (EApp (EApp (EVar "joinWith") (ELit (LString "\t"))) (EListLit (EFieldAccess (EVar "r") "ixrModule") (EFieldAccess (EVar "r") "ixrName") (EApp (EVar "kindTag") (EFieldAccess (EVar "r") "ixrKind")) (EApp (EVar "slotText") (EFieldAccess (EVar "r") "ixrSig")) (EFieldAccess (EVar "r") "ixrParent") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EFieldAccess (EVar "r") "ixrFields")) (EApp (EVar "intToString") (EFieldAccess (EVar "r") "ixrArity")) (EIf (EFieldAccess (EVar "r") "ixrExported") (ELit (LString "t")) (ELit (LString "f"))))))
(DTypeSig false "rowsDigest" (TyFun (TyApp (TyCon "List") (TyCon "IndexRow")) (TyCon "String")))
(DFunDef false "rowsDigest" ((PVar "rows")) (EBlock (DoLet false false (PVar "joined") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EVar "map") (EVar "rowKeyText")) (EVar "rows")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "hashStringHex") (EVar "joined")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "stringLength") (EVar "joined")))) (ELit (LString ""))))))
(DTypeSig false "rowFormatVersion" (TyCon "Int"))
(DFunDef false "rowFormatVersion" () (ELit (LInt 5)))
(DTypeSig false "sexpOptLoc" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "SExp")))
(DFunDef false "sexpOptLoc" ((PCon "None")) (EApp (EVar "SList") (EListLit)))
(DFunDef false "sexpOptLoc" ((PCon "Some" (PCon "Loc" PWild (PVar "a") (PVar "b") (PVar "c") (PVar "d")))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (EApp (EVar "intToString") (EVar "a"))) (EApp (EVar "SAtom") (EApp (EVar "intToString") (EVar "b"))) (EApp (EVar "SAtom") (EApp (EVar "intToString") (EVar "c"))) (EApp (EVar "SAtom") (EApp (EVar "intToString") (EVar "d"))))))
(DTypeSig false "readOptLoc" (TyFun (TyCon "String") (TyFun (TyCon "SexpCursor") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "readOptLoc" ((PVar "path") (PVar "cur")) (EBlock (DoExpr (EApp (EVar "cursorOpen") (EVar "cur"))) (DoExpr (EIf (EApp (EVar "isCloseByte") (EApp (EVar "cursorPeek") (EVar "cur"))) (EBlock (DoExpr (EApp (EVar "cursorAdvance") (EVar "cur"))) (DoExpr (EVar "None"))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "cursorInt") (EVar "cur"))) (DoLet false false (PVar "b") (EApp (EVar "cursorInt") (EVar "cur"))) (DoLet false false (PVar "c") (EApp (EVar "cursorInt") (EVar "cur"))) (DoLet false false (PVar "d") (EApp (EVar "cursorInt") (EVar "cur"))) (DoExpr (EApp (EVar "cursorClose") (EVar "cur"))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "path")) (EVar "a")) (EVar "b")) (EVar "c")) (EVar "d")))))))))
(DTypeSig false "encodeRowShard" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IndexRow")) (TyCon "String")))))))
(DFunDef false "encodeRowShard" ((PVar "stamp") (PVar "path") (PVar "hash") (PVar "modId") (PVar "rows")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "renderShard") (EVar "stamp")) (EVar "path")) (EVar "hash")) (EVar "modId")) (EApp (EVar "rowsDigest") (EVar "rows"))) (EApp (EApp (EVar "map") (EVar "rowText")) (EVar "rows"))))
(DTypeSig false "rowText" (TyFun (TyCon "IndexRow") (TyCon "String")))
(DFunDef false "rowText" ((PVar "r")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EVar "atomText") (EFieldAccess (EVar "r") "ixrName")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "kindTag") (EFieldAccess (EVar "r") "ixrKind")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "slotText") (EFieldAccess (EVar "r") "ixrSig")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "atomText") (EFieldAccess (EVar "r") "ixrParent")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "renderSExp") (EApp (EVar "SList") (EApp (EApp (EVar "map") (EVar "SAtom")) (EFieldAccess (EVar "r") "ixrFields")))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "r") "ixrArity")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EIf (EFieldAccess (EVar "r") "ixrExported") (ELit (LString "t")) (ELit (LString "f"))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "renderSExp") (EApp (EVar "sexpOptLoc") (EFieldAccess (EVar "r") "ixrLoc"))))) (ELit (LString ")"))))
(DTypeSig false "renderShard" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))))))
(DFunDef false "renderShard" ((PVar "stamp") (PVar "path") (PVar "hash") (PVar "modId") (PVar "digest") (PVar "rowTexts")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "rowFormatVersion")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "atomText") (EVar "stamp")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "atomText") (EVar "path")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "atomText") (EVar "hash")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "atomText") (EVar "modId")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "atomText") (EVar "digest")))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EVar "rowTexts")))) (ELit (LString "))"))))
(DTypeSig false "readBoolTF" (TyFun (TyCon "SexpCursor") (TyCon "Bool")))
(DFunDef false "readBoolTF" ((PVar "cur")) (EBlock (DoLet false false (PVar "c") (EApp (EVar "cursorChar") (EVar "cur"))) (DoExpr (EIf (EBinOp "==" (EVar "c") (ELit (LInt 116))) (EVar "True") (EIf (EBinOp "==" (EVar "c") (ELit (LInt 102))) (EVar "False") (EApp (EApp (EVar "cursorFail") (EVar "cur")) (EVar "False")))))))
(DTypeSig false "readSlot" (TyFun (TyCon "SexpCursor") (TyCon "SigSlot")))
(DFunDef false "readSlot" ((PVar "cur")) (EBlock (DoLet false false (PVar "text") (EApp (EVar "cursorSkipText") (EVar "cur"))) (DoExpr (EIf (EBinOp "==" (EVar "text") (ELit (LString "()"))) (EVar "NoSig") (EApp (EVar "SigRaw") (EVar "text"))))))
(DTypeSig false "readRow" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "SexpCursor") (TyCon "IndexRow")))))
(DFunDef false "readRow" ((PVar "path") (PVar "m") (PVar "cur")) (EBlock (DoExpr (EApp (EVar "cursorOpen") (EVar "cur"))) (DoLet false false (PVar "n") (EApp (EVar "cursorAtom") (EVar "cur"))) (DoLet false false (PVar "k") (EMatch (EApp (EVar "kindOfTag") (EApp (EVar "cursorChar") (EVar "cur"))) (arm (PCon "Some" (PVar "kk")) () (EVar "kk")) (arm (PCon "None") () (EApp (EApp (EVar "cursorFail") (EVar "cur")) (EVar "RkValue"))))) (DoLet false false (PVar "sig") (EApp (EVar "readSlot") (EVar "cur"))) (DoLet false false (PVar "parent") (EApp (EVar "cursorAtom") (EVar "cur"))) (DoLet false false (PVar "fields") (EApp (EApp (EVar "cursorList") (EVar "cursorAtom")) (EVar "cur"))) (DoLet false false (PVar "arity") (EApp (EVar "cursorInt") (EVar "cur"))) (DoLet false false (PVar "exp") (EApp (EVar "readBoolTF") (EVar "cur"))) (DoLet false false (PVar "loc") (EApp (EApp (EVar "readOptLoc") (EVar "path")) (EVar "cur"))) (DoExpr (EApp (EVar "cursorClose") (EVar "cur"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkRow") (EVar "m")) (EVar "n")) (EVar "k")) (EVar "sig")) (EVar "parent")) (EVar "fields")) (EVar "arity")) (EVar "exp")) (EVar "loc")))))
(DTypeSig false "readOptTy" (TyFun (TyCon "SexpCursor") (TyApp (TyCon "Option") (TyCon "Ty"))))
(DFunDef false "readOptTy" ((PVar "cur")) (EBlock (DoExpr (EApp (EVar "cursorOpen") (EVar "cur"))) (DoExpr (EIf (EApp (EVar "isCloseByte") (EApp (EVar "cursorPeek") (EVar "cur"))) (EBlock (DoExpr (EApp (EVar "cursorAdvance") (EVar "cur"))) (DoExpr (EVar "None"))) (EBlock (DoLet false false (PVar "t") (EApp (EVar "readTy") (EVar "cur"))) (DoExpr (EApp (EVar "cursorClose") (EVar "cur"))) (DoExpr (EApp (EVar "Some") (EVar "t"))))))))
(DTypeSig false "decodeRowShard" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "IndexRow")))))))))
(DFunDef false "decodeRowShard" ((PVar "stamp") (PVar "path") (PVar "hash") (PVar "text")) (EBlock (DoLet false false (PVar "cur") (EApp (EVar "cursorOf") (EVar "text"))) (DoExpr (EApp (EVar "cursorOpen") (EVar "cur"))) (DoLet false false (PVar "v") (EApp (EVar "cursorInt") (EVar "cur"))) (DoLet false false (PVar "st") (EApp (EVar "cursorAtom") (EVar "cur"))) (DoLet false false (PVar "p") (EApp (EVar "cursorAtom") (EVar "cur"))) (DoLet false false (PVar "h") (EApp (EVar "cursorAtom") (EVar "cur"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "cursorFailed") (EVar "cur")) (EBinOp "/=" (EVar "v") (EVar "rowFormatVersion"))) (EBinOp "/=" (EVar "st") (EVar "stamp"))) (EBinOp "/=" (EVar "p") (EVar "path"))) (EBinOp "/=" (EVar "h") (EVar "hash"))) (EVar "None") (EBlock (DoLet false false (PVar "m") (EApp (EVar "cursorAtom") (EVar "cur"))) (DoLet false false (PVar "digest") (EApp (EVar "cursorAtom") (EVar "cur"))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "cursorList") (EApp (EApp (EVar "readRow") (EVar "path")) (EVar "m"))) (EVar "cur"))) (DoExpr (EApp (EVar "cursorClose") (EVar "cur"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "cursorFailed") (EVar "cur")) (EApp (EVar "not") (EApp (EVar "cursorAtEnd") (EVar "cur")))) (EVar "None") (EApp (EVar "Some") (ETuple (EVar "m") (EVar "digest") (EVar "rows"))))))))))
(DTypeSig false "indexCacheDir" (TyCon "String"))
(DFunDef false "indexCacheDir" () (ELit (LString "lint-index")))
(DTypeSig true "stdlibShardDir" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "stdlibShardDir" (PWild) (EApp (EApp (EVar "stdlibShardDirOf") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "XDG_CACHE_HOME"))))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "HOME"))))))
(DTypeSig false "stdlibShardDirOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "stdlibShardDirOf" ((PVar "xdg") (PVar "home")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "xdg")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "xdg"))) (ELit (LString "/medaka/"))) (EApp (EVar "$core.display") (EVar "indexCacheDir"))) (ELit (LString ""))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "home")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "home"))) (ELit (LString "/.cache/medaka/"))) (EApp (EVar "$core.display") (EVar "indexCacheDir"))) (ELit (LString ""))) (ELit (LString "")))))
(DTypeSig true "lintCacheOverride" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "lintCacheOverride" (PWild) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_LINT_CACHE_DIR")))))
(DTypeSig true "lintCacheBaseOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "lintCacheBaseOf" ((PVar "override") (PVar "root")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "override")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "override"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "hashStringHex") (EVar "root")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/.medaka")))))
(DTypeSig true "projectShardDirOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "projectShardDirOf" ((PVar "override") (PVar "root")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "lintCacheBaseOf") (EVar "override")) (EVar "root")))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "indexCacheDir"))) (ELit (LString ""))))
(DTypeSig false "rowShardPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "rowShardPath" ((PVar "dir") (PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "basename") (EVar "path")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "hashStringHex") (EVar "path")))) (ELit (LString ".sx"))))
(DTypeSig false "rowContentHash" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "rowContentHash" ((PVar "src")) (EApp (EVar "hashStringHex") (EVar "src")))
(DTypeSig true "fileRows" (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "String") (TyCon "ParseError"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "IndexRow"))))))))))))
(DFunDef false "fileRows" ((PVar "stdlibScope") (PVar "parse") (PVar "dir") (PVar "stamp") (PVar "modId") (PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" PWild) () (EApp (EVar "Ok") (ETuple (ELit (LString "")) (EListLit)))) (arm (PCon "Ok" (PVar "src")) () (EBlock (DoLet false false (PVar "hash") (EApp (EVar "rowContentHash") (EVar "src"))) (DoLet false false (PVar "shardStamp") (EIf (EVar "stdlibScope") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stamp"))) (ELit (LString "/x"))) (EVar "stamp"))) (DoLet false false (PVar "sp") (EApp (EApp (EVar "rowShardPath") (EVar "dir")) (EVar "path"))) (DoLet false false (PVar "cached") (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (EVar "None") (EMatch (EApp (EVar "readFile") (EVar "sp")) (arm (PCon "Ok" (PVar "text")) () (EApp (EApp (EApp (EApp (EVar "decodeRowShard") (EVar "shardStamp")) (EVar "path")) (EVar "hash")) (EVar "text"))) (arm (PCon "Err" PWild) () (EVar "None"))))) (DoExpr (EMatch (EVar "cached") (arm (PCon "Some" (PTuple PWild (PVar "digest") (PVar "rows"))) () (EApp (EVar "Ok") (ETuple (EVar "digest") (EVar "rows")))) (arm (PCon "None") () (EMatch (EApp (EVar "parse") (EVar "src")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (ETuple (EVar "src") (EVar "e")))) (arm (PCon "Ok" (PTuple (PVar "decls") PWild)) () (EBlock (DoLet false false (PVar "all") (EApp (EApp (EVar "map") (EApp (EVar "atPath") (EVar "path"))) (EApp (EApp (EVar "rowsOfDecls") (EVar "modId")) (EVar "decls")))) (DoLet false false (PVar "rows") (EIf (EVar "stdlibScope") (EApp (EVar "stdlibKeptRows") (EVar "all")) (EVar "all"))) (DoLet false false PWild (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (ELit LUnit) (EApp (EApp (EApp (EVar "writeShard") (EVar "dir")) (EVar "sp")) (EApp (EApp (EApp (EApp (EApp (EVar "encodeRowShard") (EVar "shardStamp")) (EVar "path")) (EVar "hash")) (EVar "modId")) (EVar "rows"))))) (DoExpr (EApp (EVar "Ok") (ETuple (EApp (EVar "rowsDigest") (EVar "rows")) (EVar "rows"))))))))))))))
(DTypeSig false "atPath" (TyFun (TyCon "String") (TyFun (TyCon "IndexRow") (TyCon "IndexRow"))))
(DFunDef false "atPath" ((PVar "path") (PVar "r")) (EMatch (EFieldAccess (EVar "r") "ixrLoc") (arm (PCon "Some" (PCon "Loc" PWild (PVar "a") (PVar "b") (PVar "c") (PVar "d"))) () (ERecordUpdate (EVar "r") ((fa "ixrLoc" (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "path")) (EVar "a")) (EVar "b")) (EVar "c")) (EVar "d"))))))) (arm (PCon "None") () (EVar "r"))))
(DTypeSig false "writeShard" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "writeShard" ((PVar "dir") (PVar "sp") (PVar "text")) (EMatch (EApp (EVar "makeDirAll") (EVar "dir")) (arm (PCon "Err" PWild) () (ELit LUnit)) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "makeStagingDir") (EVar "dir")) (arm (PCon "Err" PWild) () (ELit LUnit)) (arm (PCon "Ok" (PVar "tmp")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "stageAndRename") (EVar "tmp")) (EVar "sp")) (EVar "text"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "removing the staging dir; a failed write leaves the staged file in it, so it is non-empty"))) (EApp (EVar "removeDir") (EVar "tmp"))))))))))
(DTypeSig true "makeStagingDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "makeStagingDir" ((PVar "dir")) (EMatch (EApp (EApp (EVar "runVerb") (ELit (LString "mktemp"))) (EListLit (ELit (LString "-d")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/.staging_XXXXXX"))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBlock (DoLet false false (PVar "made") (EApp (EVar "trimAscii") (EVar "out"))) (DoExpr (EIf (EBinOp "==" (EVar "made") (ELit (LString ""))) (EApp (EVar "Err") (ELit (LString "mktemp -d printed no path"))) (EApp (EVar "Ok") (EVar "made")))))) (arm (PCon "Ok" (PTuple (PVar "code") PWild (PVar "err"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "mktemp -d exited ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "err"))) (ELit (LString "")))))))
(DTypeSig true "stageAndRename" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "stageAndRename" ((PVar "tmp") (PVar "dest") (PVar "text")) (EBlock (DoLet false false (PVar "staged") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "tmp"))) (ELit (LString "/shard.sx")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "staged")) (EVar "text")) (arm (PCon "Err" PWild) () (ELit LUnit)) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "rename") (EVar "staged")) (EVar "dest")) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "bestEffort") (ELit (LString "removing the staged file after a failed rename; the shard is simply not written"))) (EApp (EVar "removeFile") (EVar "staged")))) (arm (PCon "Ok" PWild) () (ELit LUnit))))))))
(DData Private "IndexScope" () ((variant "IndexScope" (ConNamed (field "ixsByName" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "IndexRow")))) (field "ixsRows" (TyApp (TyCon "List") (TyCon "IndexRow"))) (field "ixsNames" (TyApp (TyCon "List") (TyCon "String"))) (field "ixsModules" (TyApp (TyCon "List") (TyCon "String"))) (field "ixsWords" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))))) (field "ixsModulePaths" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))))) (field "ixsDigest" (TyCon "String"))))) ())
(DData Abstract "ProjectIndex" () ((variant "ProjectIndex" (ConPos (TyCon "IndexScope") (TyCon "IndexScope") (TyApp (TyCon "List") (TyCon "ProjectRoot")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Bool"))) (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")))))) ())
(DData Private "ProjectRoot" () ((variant "ProjectRoot" (ConNamed (field "prRoot" (TyCon "String")) (field "prRows" (TyApp (TyCon "List") (TyCon "IndexRow"))) (field "prDigest" (TyCon "String")) (field "prDeps" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "prScope" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "IndexScope"))))))) ())
(DTypeSig false "emptyScope" (TyCon "IndexScope"))
(DFunDef false "emptyScope" () (ERecordCreate "IndexScope" ((fa "ixsByName" (EApp (EVar "new") (ELit LUnit))) (fa "ixsRows" (EListLit)) (fa "ixsNames" (EListLit)) (fa "ixsModules" (EListLit)) (fa "ixsWords" (EApp (EVar "Ref") (EVar "None"))) (fa "ixsModulePaths" (EApp (EVar "Ref") (EVar "None"))) (fa "ixsDigest" (ELit (LString ""))))))
(DTypeSig true "emptyProjectIndex" (TyCon "ProjectIndex"))
(DFunDef false "emptyProjectIndex" () (EApp (EApp (EApp (EApp (EApp (EVar "ProjectIndex") (EVar "emptyScope")) (EVar "emptyScope")) (EListLit)) (EListLit)) (EVar "None")))
(DTypeSig true "mkProjectIndexWith" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IndexRow")) (TyFun (TyApp (TyCon "List") (TyCon "IndexRow")) (TyCon "ProjectIndex"))))))
(DFunDef false "mkProjectIndexWith" ((PVar "stdDigest") (PVar "projDigest") (PVar "stdlibRows") (PVar "projectRows")) (EApp (EApp (EApp (EApp (EApp (EVar "ProjectIndex") (EApp (EApp (EVar "mkScope") (EVar "stdDigest")) (EVar "stdlibRows"))) (EApp (EApp (EVar "mkScope") (EVar "projDigest")) (EVar "projectRows"))) (EListLit)) (EListLit)) (EVar "None")))
(DTypeSig true "mkProjectIndexRoots" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IndexRow")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "IndexRow")))) (TyCon "ProjectIndex")))))
(DFunDef false "mkProjectIndexRoots" ((PVar "stdDigest") (PVar "stdlibRows") (PVar "roots")) (EApp (EApp (EApp (EApp (EApp (EVar "mkProjectIndexDeps") (EVar "stdDigest")) (EVar "stdlibRows")) (EVar "roots")) (EListLit)) (EListLit)))
(DTypeSig true "mkProjectIndexDeps" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IndexRow")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "IndexRow")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "IndexRow")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (TyCon "ProjectIndex")))))))
(DFunDef false "mkProjectIndexDeps" ((PVar "stdDigest") (PVar "stdlibRows") (PVar "roots") (PVar "depRoots") (PVar "deps")) (EBlock (DoLet false false (PVar "proj") (EApp (EApp (EVar "mkScope") (EApp (EVar "combineDigests") (EApp (EApp (EVar "flatMap") (ELam ((PTuple PWild (PVar "ds") PWild)) (EVar "ds"))) (EVar "roots")))) (EApp (EApp (EVar "flatMap") (ELam ((PTuple PWild PWild (PVar "rows"))) (EVar "rows"))) (EVar "roots")))) (DoLet false false (PVar "shared") (EBinOp "==" (EApp (EVar "listLen") (EVar "roots")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "ProjectIndex") (EApp (EApp (EVar "mkScope") (EVar "stdDigest")) (EVar "stdlibRows"))) (EVar "proj")) (EBinOp "++" (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "projectRoot") (EVar "shared")) (EVar "proj")) (EVar "deps"))) (EVar "roots")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "projectRoot") (EVar "False")) (EVar "proj")) (EListLit))) (EVar "depRoots")))) (EListLit)) (EVar "None")))))
(DTypeSig false "projectRoot" (TyFun (TyCon "Bool") (TyFun (TyCon "IndexScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "IndexRow"))) (TyCon "ProjectRoot"))))))
(DFunDef false "projectRoot" ((PVar "shared") (PVar "proj") (PVar "deps") (PTuple (PVar "root") (PVar "digests") (PVar "rows"))) (EBlock (DoLet false false (PVar "rootDeps") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookup") (EVar "root")) (EVar "deps")))) (DoExpr (ERecordCreate "ProjectRoot" ((fa "prRoot" (EVar "root")) (fa "prRows" (EVar "rows")) (fa "prDigest" (EApp (EVar "combineDigests") (EVar "digests"))) (fa "prDeps" (EVar "rootDeps")) (fa "prScope" (EApp (EVar "Ref") (EIf (EBinOp "&&" (EVar "shared") (EApp (EVar "isEmptyL") (EVar "rootDeps"))) (EApp (EVar "Some") (EVar "proj")) (EVar "None")))))))))
(DTypeSig true "combineDigests" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "combineDigests" ((PVar "digests")) (EBlock (DoLet false false (PVar "joined") (EApp (EApp (EVar "joinWith") (ELit (LString ";"))) (EVar "digests"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "listLen") (EVar "digests")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "hashStringHex") (EVar "joined")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "stringLength") (EVar "joined")))) (ELit (LString ""))))))
(DTypeSig true "indexFingerprint" (TyFun (TyCon "ProjectIndex") (TyCon "String")))
(DFunDef false "indexFingerprint" ((PVar "ix")) (EBlock (DoLet false false PWild (EApp (EApp (EVar "asked") (EVar "ix")) (EApp (EVar "QScope") (EVar "StdlibScope")))) (DoLet false false PWild (EApp (EApp (EVar "asked") (EVar "ix")) (EApp (EVar "QScope") (EVar "ProjectScope")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "scopeDigestOf") (EVar "ix")) (EVar "StdlibScope")))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "scopeDigestOf") (EVar "ix")) (EVar "ProjectScope")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "depsFingerprint") (EVar "ix")))) (ELit (LString ""))))))
(DTypeSig false "depsFingerprint" (TyFun (TyCon "ProjectIndex") (TyCon "String")))
(DFunDef false "depsFingerprint" ((PCon "ProjectIndex" PWild PWild (PVar "roots") PWild PWild)) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "r") "prDeps")))) (EVar "roots")) (arm (PList) () (ELit (LString ""))) (arm (PVar "withDeps") () (EBlock (DoLet false false (PVar "edges") (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "prRoot"))) (ELit (LString ">"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "depsText") (EVar "roots")) (EVar "r")))) (ELit (LString ""))))) (EVar "withDeps"))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "/")) (EApp (EVar "$core.display") (EApp (EVar "combineDigests") (EVar "edges")))) (ELit (LString ""))))))))
(DTypeSig false "depsText" (TyFun (TyApp (TyCon "List") (TyCon "ProjectRoot")) (TyFun (TyCon "ProjectRoot") (TyCon "String"))))
(DFunDef false "depsText" ((PVar "roots") (PVar "r")) (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "name") (PVar "d"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "prRoot"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "prDigest"))) (ELit (LString ""))))) (EApp (EApp (EVar "depsOf") (EVar "roots")) (EVar "r")))))
(DTypeSig false "depsOf" (TyFun (TyApp (TyCon "List") (TyCon "ProjectRoot")) (TyFun (TyCon "ProjectRoot") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ProjectRoot"))))))
(DFunDef false "depsOf" ((PVar "roots") (PVar "r")) (EApp (EApp (EVar "flatMap") (EApp (EVar "depNamed") (EVar "roots"))) (EFieldAccess (EVar "r") "prDeps")))
(DTypeSig false "depNamed" (TyFun (TyApp (TyCon "List") (TyCon "ProjectRoot")) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ProjectRoot"))))))
(DFunDef false "depNamed" ((PVar "roots") (PTuple (PVar "name") (PVar "depRoot"))) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (ETuple (EVar "name") (EVar "d")))) (EApp (EApp (EVar "filterList") (ELam ((PVar "d")) (EBinOp "==" (EFieldAccess (EVar "d") "prRoot") (EVar "depRoot")))) (EVar "roots"))))
(DTypeSig false "mkScope" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IndexRow")) (TyCon "IndexScope"))))
(DFunDef false "mkScope" ((PVar "digest") (PVar "rows")) (EBlock (DoLet false false (PVar "m") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "r")) (EApp (EApp (EApp (EVar "insertInPlace") (EFieldAccess (EVar "r") "ixrName")) (EBinOp "::" (EVar "r") (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EFieldAccess (EVar "r") "ixrName")) (EVar "m")))) (EVar "m")))) (EApp (EVar "reverse") (EVar "rows")))) (DoLet false false (PVar "signed") (EApp (EApp (EVar "filterList") (EVar "isExportedSigValue")) (EVar "rows"))) (DoExpr (ERecordCreate "IndexScope" ((fa "ixsByName" (EVar "m")) (fa "ixsRows" (EVar "rows")) (fa "ixsNames" (EApp (EVar "sortedUnique") (EApp (EApp (EVar "map") (EVar "rowName")) (EVar "signed")))) (fa "ixsModules" (EApp (EVar "sortedUnique") (EApp (EApp (EVar "map") (EVar "rowModule")) (EVar "signed")))) (fa "ixsWords" (EApp (EVar "Ref") (EVar "None"))) (fa "ixsModulePaths" (EApp (EVar "Ref") (EVar "None"))) (fa "ixsDigest" (EIf (EBinOp "==" (EVar "digest") (ELit (LString ""))) (EApp (EVar "rowsDigest") (EVar "rows")) (EVar "digest"))))))))
(DTypeSig false "scopeWords" (TyFun (TyCon "IndexScope") (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "scopeWords" ((PVar "s")) (EMatch (EUnOp "!" (EFieldAccess (EVar "s") "ixsWords")) (arm (PCon "Some" (PVar "words")) () (EVar "words")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "words") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "wordsInto") (ELit (LString ""))) (EFieldAccess (EVar "s") "ixsRows")) (EVar "words"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "s") "ixsWords")) (EApp (EVar "Some") (EVar "words")))) (DoExpr (EVar "words"))))))
(DTypeSig false "wordsInto" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IndexRow")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyCon "Unit")))))
(DFunDef false "wordsInto" (PWild (PList) PWild) (ELit LUnit))
(DFunDef false "wordsInto" ((PVar "prev") (PCons (PVar "r") (PVar "rest")) (PVar "words")) (EBlock (DoExpr (EApp (EApp (EVar "insertNames") (EFieldAccess (EVar "r") "ixrFields")) (EVar "words"))) (DoExpr (EIf (EBinOp "==" (EFieldAccess (EVar "r") "ixrModule") (EVar "prev")) (ELit LUnit) (EApp (EApp (EVar "insertNames") (EApp (EApp (EVar "split") (ELit (LString "."))) (EFieldAccess (EVar "r") "ixrModule"))) (EVar "words")))) (DoExpr (EApp (EApp (EApp (EVar "wordsInto") (EFieldAccess (EVar "r") "ixrModule")) (EVar "rest")) (EVar "words")))))
(DTypeSig false "scopeModulePaths" (TyFun (TyCon "IndexScope") (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "scopeModulePaths" ((PVar "s")) (EMatch (EUnOp "!" (EFieldAccess (EVar "s") "ixsModulePaths")) (arm (PCon "Some" (PVar "paths")) () (EVar "paths")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "paths") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "m")) (EApp (EApp (EVar "insertNames") (EApp (EVar "pathTails") (EVar "m"))) (EVar "paths")))) (EApp (EVar "sortedUnique") (EApp (EApp (EVar "map") (EVar "rowModule")) (EFieldAccess (EVar "s") "ixsRows"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "s") "ixsModulePaths")) (EApp (EVar "Some") (EVar "paths")))) (DoExpr (EVar "paths"))))))
(DTypeSig false "pathTails" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "pathTails" ((PVar "path")) (EMatch (EApp (EApp (EVar "splitOnce") (ELit (LString "."))) (EVar "path")) (arm (PCon "Some" (PTuple PWild (PVar "rest"))) () (EBinOp "::" (EVar "path") (EApp (EVar "pathTails") (EVar "rest")))) (arm (PCon "None") () (EListLit (EVar "path")))))
(DTypeSig false "isExportedSigValue" (TyFun (TyCon "IndexRow") (TyCon "Bool")))
(DFunDef false "isExportedSigValue" ((PVar "r")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "r") "ixrKind") (EVar "RkValue")) (EFieldAccess (EVar "r") "ixrExported")) (EApp (EVar "rowHasSig") (EVar "r"))))
(DTypeSig false "rowName" (TyFun (TyCon "IndexRow") (TyCon "String")))
(DFunDef false "rowName" ((PVar "r")) (EFieldAccess (EVar "r") "ixrName"))
(DTypeSig false "rowModule" (TyFun (TyCon "IndexRow") (TyCon "String")))
(DFunDef false "rowModule" ((PVar "r")) (EFieldAccess (EVar "r") "ixrModule"))
(DTypeSig false "sortedUnique" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "sortedUnique" ((PVar "xs")) (EApp (EVar "dropRepeats") (EApp (EApp (EVar "sortBy") (EVar "stringCompare")) (EVar "xs"))))
(DTypeSig false "dropRepeats" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dropRepeats" ((PList)) (EListLit))
(DFunDef false "dropRepeats" ((PList (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "dropRepeats" ((PCons (PVar "a") (PCons (PVar "b") (PVar "rest")))) (EIf (EBinOp "==" (EVar "a") (EVar "b")) (EApp (EVar "dropRepeats") (EBinOp "::" (EVar "b") (EVar "rest"))) (EBinOp "::" (EVar "a") (EApp (EVar "dropRepeats") (EBinOp "::" (EVar "b") (EVar "rest"))))))
(DTypeSig false "scopeNamed" (TyFun (TyCon "IndexScope") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "IndexRow"))))))
(DFunDef false "scopeNamed" ((PVar "s") (PVar "ns") (PVar "name")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EBinOp "==" (EApp (EVar "rowNs") (EFieldAccess (EVar "r") "ixrKind")) (EVar "ns")))) (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EVar "name")) (EFieldAccess (EVar "s") "ixsByName"))))
(DData Private "Scope" () ((variant "ProjectScope" (ConPos)) (variant "StdlibScope" (ConPos)) (variant "RootScope" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "Scope")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ProjectScope") (PCon "ProjectScope")) () (EVar "True")) (arm (PTuple (PCon "StdlibScope") (PCon "StdlibScope")) () (EVar "True")) (arm (PTuple (PCon "RootScope" (PVar "$der$a0")) (PCon "RootScope" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "scopeOf" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "Scope") (TyCon "IndexScope"))))
(DFunDef false "scopeOf" ((PCon "ProjectIndex" PWild (PVar "proj") PWild PWild PWild) (PCon "ProjectScope")) (EVar "proj"))
(DFunDef false "scopeOf" ((PCon "ProjectIndex" (PVar "std") PWild PWild PWild PWild) (PCon "StdlibScope")) (EVar "std"))
(DFunDef false "scopeOf" ((PCon "ProjectIndex" PWild PWild (PVar "roots") PWild PWild) (PCon "RootScope" (PVar "root"))) (EApp (EApp (EVar "rootScope") (EVar "root")) (EVar "roots")))
(DTypeSig false "rootScope" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ProjectRoot")) (TyCon "IndexScope"))))
(DFunDef false "rootScope" ((PVar "root") (PVar "roots")) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EBinOp "==" (EFieldAccess (EVar "r") "prRoot") (EVar "root")))) (EVar "roots")) (arm (PList) () (EVar "emptyScope")) (arm (PCons (PVar "r") PWild) () (EMatch (EUnOp "!" (EFieldAccess (EVar "r") "prScope")) (arm (PCon "Some" (PVar "s")) () (EVar "s")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "s") (EApp (EApp (EVar "withDepsScope") (EVar "roots")) (EVar "r"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "r") "prScope")) (EApp (EVar "Some") (EVar "s")))) (DoExpr (EVar "s"))))))))
(DTypeSig false "withDepsScope" (TyFun (TyApp (TyCon "List") (TyCon "ProjectRoot")) (TyFun (TyCon "ProjectRoot") (TyCon "IndexScope"))))
(DFunDef false "withDepsScope" ((PVar "known") (PVar "r")) (EMatch (EApp (EApp (EVar "depsOf") (EVar "known")) (EVar "r")) (arm (PList) () (EApp (EApp (EVar "mkScope") (EFieldAccess (EVar "r") "prDigest")) (EFieldAccess (EVar "r") "prRows"))) (arm (PVar "found") () (EApp (EApp (EVar "mkScope") (EApp (EVar "combineDigests") (EBinOp "::" (EFieldAccess (EVar "r") "prDigest") (EApp (EApp (EVar "map") (EVar "depDigest")) (EVar "found"))))) (EBinOp "++" (EFieldAccess (EVar "r") "prRows") (EApp (EApp (EVar "flatMap") (EVar "depRows")) (EVar "found")))))))
(DTypeSig false "depDigest" (TyFun (TyTuple (TyCon "String") (TyCon "ProjectRoot")) (TyCon "String")))
(DFunDef false "depDigest" ((PTuple (PVar "name") (PVar "d"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "prDigest"))) (ELit (LString ""))))
(DTypeSig false "depRows" (TyFun (TyTuple (TyCon "String") (TyCon "ProjectRoot")) (TyApp (TyCon "List") (TyCon "IndexRow"))))
(DFunDef false "depRows" ((PTuple (PVar "name") (PVar "d"))) (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ERecordUpdate (EVar "row") ((fa "ixrModule" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EFieldAccess (EVar "row") "ixrModule"))) (ELit (LString "")))))))) (EFieldAccess (EVar "d") "prRows")))
(DTypeSig false "ownerRootOf" (TyFun (TyApp (TyCon "List") (TyCon "ProjectRoot")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ownerRootOf" ((PVar "roots") (PVar "path")) (ELetGroup ((lgb "go" (clause ((PVar "best") (PList)) (EVar "best")) (clause ((PVar "best") (PCons (PVar "r") (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EFieldAccess (EVar "r") "prRoot")) (EApp (EVar "stringLength") (EVar "best"))) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "prRoot"))) (ELit (LString "/")))) (EVar "path"))) (EApp (EApp (EVar "go") (EFieldAccess (EVar "r") "prRoot")) (EVar "rest")) (EApp (EApp (EVar "go") (EVar "best")) (EVar "rest")))))) (EApp (EApp (EVar "go") (ELit (LString ""))) (EVar "roots"))))
(DTypeSig false "scopeDigestOf" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "Scope") (TyCon "String"))))
(DFunDef false "scopeDigestOf" ((PVar "ix") (PVar "scope")) (EBlock (DoLet false false (PVar "s") (EApp (EApp (EVar "scopeOf") (EVar "ix")) (EVar "scope"))) (DoExpr (EFieldAccess (EVar "s") "ixsDigest"))))
(DData Private "Query" () ((variant "QNamed" (ConPos (TyCon "Scope") (TyCon "Ns") (TyCon "String"))) (variant "QScope" (ConPos (TyCon "Scope"))) (variant "QKnows" (ConPos (TyCon "String"))) (variant "QValueModule" (ConPos (TyCon "String"))) (variant "QLocalMod" (ConPos (TyCon "String"))) (variant "QWord" (ConPos (TyCon "Scope") (TyCon "String"))) (variant "QModule" (ConPos (TyCon "Scope") (TyCon "String"))) (variant "QOwner" (ConPos (TyCon "String")))) ())
(DData Private "Reply" () ((variant "ARows" (ConPos (TyApp (TyCon "List") (TyCon "IndexRow")))) (variant "AYes" (ConPos (TyCon "Bool"))) (variant "AText" (ConPos (TyCon "String")))) ())
(DTypeSig false "answerOf" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "Query") (TyCon "Reply"))))
(DFunDef false "answerOf" ((PVar "ix") (PCon "QNamed" (PVar "scope") (PVar "ns") (PVar "name"))) (EApp (EVar "ARows") (EApp (EApp (EApp (EVar "scopeNamed") (EApp (EApp (EVar "scopeOf") (EVar "ix")) (EVar "scope"))) (EVar "ns")) (EVar "name"))))
(DFunDef false "answerOf" ((PVar "ix") (PCon "QScope" (PVar "scope"))) (EBlock (DoLet false false (PVar "s") (EApp (EApp (EVar "scopeOf") (EVar "ix")) (EVar "scope"))) (DoExpr (EApp (EVar "ARows") (EFieldAccess (EVar "s") "ixsRows")))))
(DFunDef false "answerOf" ((PVar "ix") (PCon "QKnows" (PVar "modId"))) (EBlock (DoLet false false (PVar "inModule") (ELam ((PVar "r")) (EBinOp "==" (EFieldAccess (EVar "r") "ixrModule") (EVar "modId")))) (DoLet false false (PVar "proj") (EApp (EApp (EVar "scopeOf") (EVar "ix")) (EVar "ProjectScope"))) (DoLet false false (PVar "std") (EApp (EApp (EVar "scopeOf") (EVar "ix")) (EVar "StdlibScope"))) (DoExpr (EApp (EVar "AYes") (EBinOp "||" (EApp (EApp (EVar "anyList") (EVar "inModule")) (EFieldAccess (EVar "proj") "ixsRows")) (EApp (EApp (EVar "anyList") (EVar "inModule")) (EFieldAccess (EVar "std") "ixsRows")))))))
(DFunDef false "answerOf" ((PVar "ix") (PCon "QValueModule" (PVar "modId"))) (EBlock (DoLet false false (PVar "std") (EApp (EApp (EVar "scopeOf") (EVar "ix")) (EVar "StdlibScope"))) (DoExpr (EApp (EVar "AYes") (EApp (EApp (EVar "elem") (EVar "modId")) (EFieldAccess (EVar "std") "ixsModules"))))))
(DFunDef false "answerOf" ((PVar "ix") (PCon "QLocalMod" (PVar "modId"))) (EApp (EVar "AYes") (EBinOp "==" (EApp (EApp (EVar "localModState") (EVar "ix")) (EVar "modId")) (EApp (EVar "Some") (EVar "True")))))
(DFunDef false "answerOf" ((PVar "ix") (PCon "QWord" (PVar "scope") (PVar "word"))) (EApp (EVar "AYes") (EApp (EApp (EVar "has") (EVar "word")) (EApp (EVar "scopeWords") (EApp (EApp (EVar "scopeOf") (EVar "ix")) (EVar "scope"))))))
(DFunDef false "answerOf" ((PVar "ix") (PCon "QModule" (PVar "scope") (PVar "path"))) (EApp (EVar "AYes") (EApp (EApp (EVar "has") (EVar "path")) (EApp (EVar "scopeModulePaths") (EApp (EApp (EVar "scopeOf") (EVar "ix")) (EVar "scope"))))))
(DFunDef false "answerOf" ((PCon "ProjectIndex" PWild PWild (PVar "roots") PWild PWild) (PCon "QOwner" (PVar "path"))) (EApp (EVar "AText") (EApp (EApp (EVar "ownerRootOf") (EVar "roots")) (EVar "path"))))
(DTypeSig false "localModState" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Bool")))))
(DFunDef false "localModState" ((PCon "ProjectIndex" PWild PWild PWild (PVar "states") PWild) (PVar "modId")) (EApp (EApp (EVar "lookup") (EVar "modId")) (EVar "states")))
(DTypeSig false "answerDigest" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "Query") (TyFun (TyCon "Reply") (TyCon "String")))))
(DFunDef false "answerDigest" ((PVar "ix") (PCon "QScope" (PVar "scope")) PWild) (EApp (EApp (EVar "scopeDigestOf") (EVar "ix")) (EVar "scope")))
(DFunDef false "answerDigest" ((PVar "ix") (PCon "QLocalMod" (PVar "modId")) PWild) (EMatch (EApp (EApp (EVar "localModState") (EVar "ix")) (EVar "modId")) (arm (PCon "Some" (PCon "True")) () (ELit (LString "t"))) (arm (PCon "Some" (PCon "False")) () (ELit (LString "f"))) (arm (PCon "None") () (ELit (LString "?")))))
(DFunDef false "answerDigest" (PWild PWild (PCon "ARows" (PVar "rows"))) (EApp (EVar "rowsDigest") (EVar "rows")))
(DFunDef false "answerDigest" (PWild PWild (PCon "AYes" (PVar "yes"))) (EIf (EVar "yes") (ELit (LString "t")) (ELit (LString "f"))))
(DFunDef false "answerDigest" (PWild PWild (PCon "AText" (PVar "text"))) (EVar "text"))
(DTypeSig false "queryKey" (TyFun (TyCon "Query") (TyCon "String")))
(DFunDef false "queryKey" ((PCon "QNamed" (PVar "scope") (PVar "ns") (PVar "name"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "n")) (EApp (EVar "$core.display") (EApp (EVar "scopeTag") (EVar "scope")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "nsTag") (EVar "ns")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DFunDef false "queryKey" ((PCon "QScope" (PVar "scope"))) (EBinOp "++" (EBinOp "++" (ELit (LString "a")) (EApp (EVar "$core.display") (EApp (EVar "scopeTag") (EVar "scope")))) (ELit (LString ""))))
(DFunDef false "queryKey" ((PCon "QKnows" (PVar "modId"))) (EBinOp "++" (EBinOp "++" (ELit (LString "k:")) (EApp (EVar "$core.display") (EVar "modId"))) (ELit (LString ""))))
(DFunDef false "queryKey" ((PCon "QValueModule" (PVar "modId"))) (EBinOp "++" (EBinOp "++" (ELit (LString "m:")) (EApp (EVar "$core.display") (EVar "modId"))) (ELit (LString ""))))
(DFunDef false "queryKey" ((PCon "QLocalMod" (PVar "modId"))) (EBinOp "++" (EBinOp "++" (ELit (LString "l:")) (EApp (EVar "$core.display") (EVar "modId"))) (ELit (LString ""))))
(DFunDef false "queryKey" ((PCon "QWord" (PVar "scope") (PVar "word"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "w")) (EApp (EVar "$core.display") (EApp (EVar "scopeTag") (EVar "scope")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString ""))))
(DFunDef false "queryKey" ((PCon "QModule" (PVar "scope") (PVar "path"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "p")) (EApp (EVar "$core.display") (EApp (EVar "scopeTag") (EVar "scope")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))))
(DFunDef false "queryKey" ((PCon "QOwner" (PVar "path"))) (EBinOp "++" (EBinOp "++" (ELit (LString "o:")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))))
(DTypeSig false "scopeTag" (TyFun (TyCon "Scope") (TyCon "String")))
(DFunDef false "scopeTag" ((PCon "ProjectScope")) (ELit (LString "p")))
(DFunDef false "scopeTag" ((PCon "StdlibScope")) (ELit (LString "s")))
(DFunDef false "scopeTag" ((PCon "RootScope" PWild)) (ELit (LString "r")))
(DTypeSig false "nsTag" (TyFun (TyCon "Ns") (TyCon "String")))
(DFunDef false "nsTag" ((PCon "NsValue")) (ELit (LString "v")))
(DFunDef false "nsTag" ((PCon "NsType")) (ELit (LString "t")))
(DTypeSig false "readQuery" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Query")))))
(DFunDef false "readQuery" ((PVar "root") (PVar "key")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "key"))) (DoLet false false (PVar "tag") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "key"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "tag") (ELit (LString "n"))) (EBinOp ">=" (EVar "n") (ELit (LInt 4)))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 3))) (ELit (LInt 4))) (EVar "key")) (ELit (LString ":")))) (EMatch (ETuple (EApp (EApp (EVar "scopeOfTag") (EVar "root")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (ELit (LInt 2))) (EVar "key"))) (EApp (EVar "nsOfTag") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (ELit (LInt 3))) (EVar "key")))) (arm (PTuple (PCon "Some" (PVar "scope")) (PCon "Some" (PVar "ns"))) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "QNamed") (EVar "scope")) (EVar "ns")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 4))) (EVar "n")) (EVar "key"))))) (arm PWild () (EVar "None"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "tag") (ELit (LString "a"))) (EBinOp "==" (EVar "n") (ELit (LInt 2)))) (EApp (EApp (EVar "map") (EVar "QScope")) (EApp (EApp (EVar "scopeOfTag") (EVar "root")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (ELit (LInt 2))) (EVar "key")))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "tag") (ELit (LString "k"))) (EBinOp ">=" (EVar "n") (ELit (LInt 2)))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (ELit (LInt 2))) (EVar "key")) (ELit (LString ":")))) (EApp (EVar "Some") (EApp (EVar "QKnows") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EVar "n")) (EVar "key")))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "tag") (ELit (LString "m"))) (EBinOp ">=" (EVar "n") (ELit (LInt 2)))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (ELit (LInt 2))) (EVar "key")) (ELit (LString ":")))) (EApp (EVar "Some") (EApp (EVar "QValueModule") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EVar "n")) (EVar "key")))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "tag") (ELit (LString "l"))) (EBinOp ">=" (EVar "n") (ELit (LInt 2)))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (ELit (LInt 2))) (EVar "key")) (ELit (LString ":")))) (EApp (EVar "Some") (EApp (EVar "QLocalMod") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EVar "n")) (EVar "key")))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "tag") (ELit (LString "w"))) (EBinOp ">=" (EVar "n") (ELit (LInt 3)))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (ELit (LInt 3))) (EVar "key")) (ELit (LString ":")))) (EApp (EApp (EVar "map") (ELam ((PVar "scope")) (EApp (EApp (EVar "QWord") (EVar "scope")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 3))) (EVar "n")) (EVar "key"))))) (EApp (EApp (EVar "scopeOfTag") (EVar "root")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (ELit (LInt 2))) (EVar "key")))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "tag") (ELit (LString "p"))) (EBinOp ">=" (EVar "n") (ELit (LInt 3)))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (ELit (LInt 3))) (EVar "key")) (ELit (LString ":")))) (EApp (EApp (EVar "map") (ELam ((PVar "scope")) (EApp (EApp (EVar "QModule") (EVar "scope")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 3))) (EVar "n")) (EVar "key"))))) (EApp (EApp (EVar "scopeOfTag") (EVar "root")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (ELit (LInt 2))) (EVar "key")))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "tag") (ELit (LString "o"))) (EBinOp ">=" (EVar "n") (ELit (LInt 2)))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (ELit (LInt 2))) (EVar "key")) (ELit (LString ":")))) (EApp (EVar "Some") (EApp (EVar "QOwner") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EVar "n")) (EVar "key")))) (EVar "None"))))))))))))
(DTypeSig false "scopeOfTag" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Scope")))))
(DFunDef false "scopeOfTag" ((PVar "root") (PVar "t")) (EIf (EBinOp "==" (EVar "t") (ELit (LString "p"))) (EApp (EVar "Some") (EVar "ProjectScope")) (EIf (EBinOp "==" (EVar "t") (ELit (LString "s"))) (EApp (EVar "Some") (EVar "StdlibScope")) (EIf (EBinOp "==" (EVar "t") (ELit (LString "r"))) (EApp (EVar "Some") (EApp (EVar "RootScope") (EVar "root"))) (EVar "None")))))
(DTypeSig false "nsOfTag" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Ns"))))
(DFunDef false "nsOfTag" ((PVar "t")) (EIf (EBinOp "==" (EVar "t") (ELit (LString "v"))) (EApp (EVar "Some") (EVar "NsValue")) (EIf (EBinOp "==" (EVar "t") (ELit (LString "t"))) (EApp (EVar "Some") (EVar "NsType")) (EVar "None"))))
(DTypeSig false "scopesOf" (TyFun (TyCon "Query") (TyApp (TyCon "List") (TyCon "Scope"))))
(DFunDef false "scopesOf" ((PCon "QNamed" (PVar "scope") PWild PWild)) (EListLit (EVar "scope")))
(DFunDef false "scopesOf" ((PCon "QScope" PWild)) (EListLit))
(DFunDef false "scopesOf" ((PCon "QKnows" PWild)) (EListLit (EVar "ProjectScope") (EVar "StdlibScope")))
(DFunDef false "scopesOf" ((PCon "QValueModule" PWild)) (EListLit (EVar "StdlibScope")))
(DFunDef false "scopesOf" ((PCon "QLocalMod" PWild)) (EListLit))
(DFunDef false "scopesOf" ((PCon "QWord" (PVar "scope") PWild)) (EListLit (EVar "scope")))
(DFunDef false "scopesOf" ((PCon "QModule" (PVar "scope") PWild)) (EListLit (EVar "scope")))
(DFunDef false "scopesOf" ((PCon "QOwner" PWild)) (EListLit))
(DTypeSig false "asked" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "Query") (TyCon "Reply"))))
(DFunDef false "asked" ((PVar "ix") (PVar "q")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "answerOf") (EVar "ix")) (EVar "q"))) (DoLet false false PWild (EMatch (EVar "ix") (arm (PCon "ProjectIndex" PWild PWild PWild PWild (PCon "Some" (PVar "log"))) () (EApp (EApp (EApp (EApp (EVar "logAnswer") (EVar "log")) (EVar "ix")) (EVar "q")) (EVar "a"))) (arm (PCon "ProjectIndex" PWild PWild PWild PWild (PCon "None")) () (ELit LUnit)))) (DoExpr (EVar "a"))))
(DTypeSig false "logAnswer" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "Query") (TyFun (TyCon "Reply") (TyCon "Unit"))))))
(DFunDef false "logAnswer" ((PVar "log") (PVar "ix") (PVar "q") (PVar "a")) (EIf (EApp (EApp (EVar "subsumed") (EVar "log")) (EVar "q")) (ELit LUnit) (EApp (EApp (EApp (EVar "insertInPlace") (EApp (EVar "queryKey") (EVar "q"))) (EApp (EApp (EApp (EVar "answerDigest") (EVar "ix")) (EVar "q")) (EVar "a"))) (EVar "log"))))
(DTypeSig false "subsumed" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyCon "Query") (TyCon "Bool"))))
(DFunDef false "subsumed" ((PVar "log") (PVar "q")) (EMatch (EApp (EVar "scopesOf") (EVar "q")) (arm (PList) () (EVar "False")) (arm (PVar "scopes") () (EApp (EApp (EVar "allList") (ELam ((PVar "s")) (EApp (EApp (EVar "has") (EApp (EVar "queryKey") (EApp (EVar "QScope") (EVar "s")))) (EVar "log")))) (EVar "scopes")))))
(DTypeSig false "rowsAsked" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "Query") (TyApp (TyCon "List") (TyCon "IndexRow")))))
(DFunDef false "rowsAsked" ((PVar "ix") (PVar "q")) (EMatch (EApp (EApp (EVar "asked") (EVar "ix")) (EVar "q")) (arm (PCon "ARows" (PVar "rows")) () (EVar "rows")) (arm PWild () (EListLit))))
(DTypeSig false "yesAsked" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "Query") (TyCon "Bool"))))
(DFunDef false "yesAsked" ((PVar "ix") (PVar "q")) (EMatch (EApp (EApp (EVar "asked") (EVar "ix")) (EVar "q")) (arm (PCon "AYes" (PVar "yes")) () (EVar "yes")) (arm PWild () (EVar "False"))))
(DTypeSig false "textAsked" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "Query") (TyCon "String"))))
(DFunDef false "textAsked" ((PVar "ix") (PVar "q")) (EMatch (EApp (EApp (EVar "asked") (EVar "ix")) (EVar "q")) (arm (PCon "AText" (PVar "text")) () (EVar "text")) (arm PWild () (ELit (LString "")))))
(DTypeSig true "recording" (TyFun (TyCon "ProjectIndex") (TyCon "ProjectIndex")))
(DFunDef false "recording" ((PCon "ProjectIndex" (PVar "std") (PVar "proj") (PVar "roots") (PVar "locals") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "ProjectIndex") (EVar "std")) (EVar "proj")) (EVar "roots")) (EVar "locals")) (EApp (EVar "Some") (EApp (EVar "new") (ELit LUnit)))))
(DData Public "Answer" () ((variant "Answer" (ConNamed (field "ansQuestion" (TyCon "String")) (field "ansDigest" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "Answer")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Answer" ((rf "ansQuestion" (PVar "$der$a0")) (rf "ansDigest" (PVar "$der$a1"))) false) (PRec "Answer" ((rf "ansQuestion" (PVar "$der$b0")) (rf "ansDigest" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "Answer")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Answer" ((rf "ansQuestion" (PVar "$der$a0")) (rf "ansDigest" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Answer {")) (ELit (LString " ansQuestion = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", ansDigest = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DTypeSig true "recordedAnswers" (TyFun (TyCon "ProjectIndex") (TyApp (TyCon "List") (TyCon "Answer"))))
(DFunDef false "recordedAnswers" ((PCon "ProjectIndex" PWild PWild PWild PWild (PCon "None"))) (EListLit))
(DFunDef false "recordedAnswers" ((PCon "ProjectIndex" PWild PWild PWild PWild (PCon "Some" (PVar "log")))) (EApp (EApp (EVar "sortBy") (ELam ((PVar "x") (PVar "y")) (EApp (EApp (EVar "stringCompare") (EFieldAccess (EVar "x") "ansQuestion")) (EFieldAccess (EVar "y") "ansQuestion")))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "key") (PVar "digest"))) (ERecordCreate "Answer" ((fa "ansQuestion" (EVar "key")) (fa "ansDigest" (EVar "digest")))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "kv")) (EApp (EVar "not") (EApp (EApp (EVar "keyCovered") (EVar "log")) (EApp (EVar "fst") (EVar "kv")))))) (EApp (EVar "entries") (EVar "log"))))))
(DTypeSig false "keyCovered" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "keyCovered" ((PVar "log") (PVar "key")) (EMatch (EApp (EApp (EVar "readQuery") (ELit (LString ""))) (EVar "key")) (arm (PCon "Some" (PVar "q")) () (EApp (EApp (EVar "subsumed") (EVar "log")) (EVar "q"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "answersHold" (TyFun (TyCon "ProjectIndex") (TyFun (TyApp (TyCon "List") (TyCon "Answer")) (TyCon "Bool"))))
(DFunDef false "answersHold" ((PVar "ix") (PVar "recorded")) (EMatch (EApp (EVar "unique") (EApp (EApp (EVar "map") (EVar "ansDigestOf")) (EApp (EApp (EVar "filterList") (EVar "isOwnerAnswer")) (EVar "recorded")))) (arm (PList) () (EApp (EApp (EVar "allList") (EApp (EApp (EVar "answerHolds") (EVar "ix")) (ELit (LString "")))) (EVar "recorded"))) (arm (PList (PVar "root")) () (EApp (EApp (EVar "allList") (EApp (EApp (EVar "answerHolds") (EVar "ix")) (EVar "root"))) (EVar "recorded"))) (arm PWild () (EVar "False"))))
(DTypeSig false "isOwnerAnswer" (TyFun (TyCon "Answer") (TyCon "Bool")))
(DFunDef false "isOwnerAnswer" ((PVar "a")) (EApp (EApp (EVar "startsWith") (ELit (LString "o:"))) (EFieldAccess (EVar "a") "ansQuestion")))
(DTypeSig false "ansDigestOf" (TyFun (TyCon "Answer") (TyCon "String")))
(DFunDef false "ansDigestOf" ((PVar "a")) (EFieldAccess (EVar "a") "ansDigest"))
(DTypeSig false "answerHolds" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "String") (TyFun (TyCon "Answer") (TyCon "Bool")))))
(DFunDef false "answerHolds" ((PVar "ix") (PVar "root") (PVar "a")) (EMatch (EApp (EApp (EVar "readQuery") (EVar "root")) (EFieldAccess (EVar "a") "ansQuestion")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "q")) () (EBinOp "==" (EApp (EApp (EApp (EVar "answerDigest") (EVar "ix")) (EVar "q")) (EApp (EApp (EVar "asked") (EVar "ix")) (EVar "q"))) (EFieldAccess (EVar "a") "ansDigest")))))
(DTypeSig true "rowsNamed" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "IndexRow"))))))
(DFunDef false "rowsNamed" ((PVar "ix") (PVar "ns") (PVar "name")) (EBinOp "++" (EApp (EApp (EVar "rowsAsked") (EVar "ix")) (EApp (EApp (EApp (EVar "QNamed") (EVar "ProjectScope")) (EVar "ns")) (EVar "name"))) (EApp (EApp (EVar "rowsAsked") (EVar "ix")) (EApp (EApp (EApp (EVar "QNamed") (EVar "StdlibScope")) (EVar "ns")) (EVar "name")))))
(DTypeSig true "stdlibRowsNamed" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "IndexRow"))))))
(DFunDef false "stdlibRowsNamed" ((PVar "ix") (PVar "ns") (PVar "name")) (EApp (EApp (EVar "rowsAsked") (EVar "ix")) (EApp (EApp (EApp (EVar "QNamed") (EVar "StdlibScope")) (EVar "ns")) (EVar "name"))))
(DTypeSig true "projectRowsNamed" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "IndexRow"))))))
(DFunDef false "projectRowsNamed" ((PVar "ix") (PVar "ns") (PVar "name")) (EApp (EApp (EVar "rowsAsked") (EVar "ix")) (EApp (EApp (EApp (EVar "QNamed") (EVar "ProjectScope")) (EVar "ns")) (EVar "name"))))
(DTypeSig true "rowsIn" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "String") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "IndexRow")))))))
(DFunDef false "rowsIn" ((PVar "ix") (PVar "modId") (PVar "ns") (PVar "name")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EBinOp "==" (EFieldAccess (EVar "r") "ixrModule") (EVar "modId")))) (EApp (EApp (EApp (EVar "rowsNamed") (EVar "ix")) (EVar "ns")) (EVar "name"))))
(DTypeSig true "stdlibRows" (TyFun (TyCon "ProjectIndex") (TyApp (TyCon "List") (TyCon "IndexRow"))))
(DFunDef false "stdlibRows" ((PVar "ix")) (EApp (EApp (EVar "rowsAsked") (EVar "ix")) (EApp (EVar "QScope") (EVar "StdlibScope"))))
(DTypeSig true "projectRows" (TyFun (TyCon "ProjectIndex") (TyApp (TyCon "List") (TyCon "IndexRow"))))
(DFunDef false "projectRows" ((PVar "ix")) (EApp (EApp (EVar "rowsAsked") (EVar "ix")) (EApp (EVar "QScope") (EVar "ProjectScope"))))
(DTypeSig true "stdlibValueNames" (TyFun (TyCon "ProjectIndex") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "stdlibValueNames" ((PVar "ix")) (EBlock (DoLet false false PWild (EApp (EApp (EVar "asked") (EVar "ix")) (EApp (EVar "QScope") (EVar "StdlibScope")))) (DoLet false false (PVar "std") (EApp (EApp (EVar "scopeOf") (EVar "ix")) (EVar "StdlibScope"))) (DoExpr (EFieldAccess (EVar "std") "ixsNames"))))
(DTypeSig true "stdlibHasValueModule" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "stdlibHasValueModule" ((PVar "ix") (PVar "modId")) (EApp (EApp (EVar "yesAsked") (EVar "ix")) (EApp (EVar "QValueModule") (EVar "modId"))))
(DTypeSig true "indexKnowsModule" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "indexKnowsModule" ((PVar "ix") (PVar "modId")) (EApp (EApp (EVar "yesAsked") (EVar "ix")) (EApp (EVar "QKnows") (EVar "modId"))))
(DData Abstract "FileRoot" () ((variant "FileRoot" (ConPos (TyCon "String")))) ())
(DTypeSig true "fileRootOf" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "String") (TyCon "FileRoot"))))
(DFunDef false "fileRootOf" ((PVar "ix") (PVar "path")) (EApp (EVar "FileRoot") (EApp (EApp (EVar "textAsked") (EVar "ix")) (EApp (EVar "QOwner") (EVar "path")))))
(DTypeSig true "rootRowsNamed" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "FileRoot") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "IndexRow")))))))
(DFunDef false "rootRowsNamed" ((PVar "ix") (PCon "FileRoot" (PVar "root")) (PVar "ns") (PVar "name")) (EBinOp "++" (EApp (EApp (EVar "rowsAsked") (EVar "ix")) (EApp (EApp (EApp (EVar "QNamed") (EApp (EVar "RootScope") (EVar "root"))) (EVar "ns")) (EVar "name"))) (EApp (EApp (EVar "rowsAsked") (EVar "ix")) (EApp (EApp (EApp (EVar "QNamed") (EVar "StdlibScope")) (EVar "ns")) (EVar "name")))))
(DTypeSig true "rootKnowsWord" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "FileRoot") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "rootKnowsWord" ((PVar "ix") (PCon "FileRoot" (PVar "root")) (PVar "word")) (EBinOp "||" (EApp (EApp (EVar "yesAsked") (EVar "ix")) (EApp (EApp (EVar "QWord") (EApp (EVar "RootScope") (EVar "root"))) (EVar "word"))) (EApp (EApp (EVar "yesAsked") (EVar "ix")) (EApp (EApp (EVar "QWord") (EVar "StdlibScope")) (EVar "word")))))
(DTypeSig true "rootModuleRowsNamed" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "IndexRow")) (TyApp (TyCon "List") (TyCon "IndexRow")))))))))
(DFunDef false "rootModuleRowsNamed" ((PVar "ix") (PVar "file") (PVar "path") (PVar "name")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "textAsked") (EVar "ix")) (EApp (EVar "QOwner") (EVar "file")))) (DoLet false false (PVar "scope") (EApp (EVar "RootScope") (EVar "root"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EApp (EVar "dirname") (EVar "file")) (EVar "root")) (EApp (EVar "not") (EApp (EApp (EVar "yesAsked") (EVar "ix")) (EApp (EApp (EVar "QModule") (EVar "StdlibScope")) (EVar "path"))))) (EApp (EApp (EVar "yesAsked") (EVar "ix")) (EApp (EApp (EVar "QModule") (EVar "scope")) (EVar "path")))) (EApp (EVar "not") (EApp (EApp (EVar "yesAsked") (EVar "ix")) (EApp (EApp (EVar "QModule") (EVar "scope")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))))) (EApp (EVar "Some") (EApp (EApp (EVar "partition") (ELam ((PVar "r")) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "r") "ixrModule") (EVar "path")) (EApp (EApp (EVar "endsWith") (EBinOp "++" (EBinOp "++" (ELit (LString ".")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "")))) (EFieldAccess (EVar "r") "ixrModule"))))) (EBinOp "++" (EApp (EApp (EVar "rowsAsked") (EVar "ix")) (EApp (EApp (EApp (EVar "QNamed") (EVar "scope")) (EVar "NsValue")) (EVar "name"))) (EApp (EApp (EVar "rowsAsked") (EVar "ix")) (EApp (EApp (EApp (EVar "QNamed") (EVar "scope")) (EVar "NsType")) (EVar "name")))))) (EVar "None")))))
(DTypeSig true "withLocalModStates" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Bool"))) (TyFun (TyCon "ProjectIndex") (TyCon "ProjectIndex"))))
(DFunDef false "withLocalModStates" ((PVar "states") (PCon "ProjectIndex" (PVar "std") (PVar "proj") (PVar "roots") PWild (PVar "log"))) (EApp (EApp (EApp (EApp (EApp (EVar "ProjectIndex") (EVar "std")) (EVar "proj")) (EVar "roots")) (EVar "states")) (EVar "log")))
(DTypeSig true "localModAsked" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "localModAsked" ((PVar "ix") (PVar "modId")) (EApp (EApp (EVar "yesAsked") (EVar "ix")) (EApp (EVar "QLocalMod") (EVar "modId"))))
(DTypeSig true "localModOfKey" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "localModOfKey" ((PVar "key")) (EMatch (EApp (EApp (EVar "readQuery") (ELit (LString ""))) (EVar "key")) (arm (PCon "Some" (PCon "QLocalMod" (PVar "modId"))) () (EApp (EVar "Some") (EVar "modId"))) (arm PWild () (EVar "None"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Ty" true) (mem "EffAtomTy" true) (mem "Constraint" true) (mem "Decl" true) (mem "DataVis" true) (mem "Variant" true) (mem "ConPayload" true) (mem "Field" true) (mem "IfaceMethod" true) (mem "ExternDecl" true) (mem "LetBind" true) (mem "tyConUnresolved" false))))
(DUse false (UseGroup ("frontend" "ast_codec") ((mem "sexpTy" false) (mem "readTy" false))))
(DUse false (UseGroup ("support" "sexp_value") ((mem "SExp" true) (mem "SexpCursor" false) (mem "renderSExp" false) (mem "atomText" false) (mem "cursorOf" false) (mem "cursorFailed" false) (mem "cursorAtEnd" false) (mem "cursorOpen" false) (mem "cursorClose" false) (mem "cursorInt" false) (mem "cursorAtom" false) (mem "cursorChar" false) (mem "cursorList" false) (mem "cursorPeek" false) (mem "cursorAdvance" false) (mem "cursorFail" false) (mem "cursorSkipText" false) (mem "isCloseByte" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "listLen" false) (mem "filterList" false) (mem "anyList" false) (mem "allList" false) (mem "startsWith" false) (mem "insertNames" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false))))
(DUse false (UseGroup ("string") ((mem "trimAscii" false) (mem "split" false) (mem "splitOnce" false) (mem "endsWith" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "insertInPlace" false) (mem "has" false) (mem "getOr" false) (mem "entries" false))))
(DUse false (UseGroup ("list") ((mem "partition" false) (mem "sortBy" false) (mem "reverse" false) (mem "unique" false) (mem "lookup" false))))
(DUse false (UseGroup ("path") ((mem "basename" false) (mem "dirname" false))))
(DUse false (UseGroup ("fs") ((mem "makeDirAll" false))))
(DUse false (UseGroup ("io") ((mem "runVerb" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" false) (mem "ParseError" false))))
(DData Public "RowKind" () ((variant "RkValue" (ConPos)) (variant "RkCtor" (ConPos)) (variant "RkType" (ConPos)) (variant "RkIface" (ConPos)) (variant "RkMethod" (ConPos))) ())
(DImpl true "Eq" ((TyCon "RowKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "RkValue") (PCon "RkValue")) () (EVar "True")) (arm (PTuple (PCon "RkCtor") (PCon "RkCtor")) () (EVar "True")) (arm (PTuple (PCon "RkType") (PCon "RkType")) () (EVar "True")) (arm (PTuple (PCon "RkIface") (PCon "RkIface")) () (EVar "True")) (arm (PTuple (PCon "RkMethod") (PCon "RkMethod")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "Ns" () ((variant "NsValue" (ConPos)) (variant "NsType" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Ns")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NsValue") (PCon "NsValue")) () (EVar "True")) (arm (PTuple (PCon "NsType") (PCon "NsType")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Abstract "SigSlot" () ((variant "NoSig" (ConPos)) (variant "SigVal" (ConPos (TyCon "Ty"))) (variant "SigRaw" (ConPos (TyCon "String")))) ())
(DData Public "IndexRow" () ((variant "IndexRow" (ConNamed (field "ixrModule" (TyCon "String")) (field "ixrName" (TyCon "String")) (field "ixrKind" (TyCon "RowKind")) (field "ixrSig" (TyCon "SigSlot")) (field "ixrParent" (TyCon "String")) (field "ixrFields" (TyApp (TyCon "List") (TyCon "String"))) (field "ixrArity" (TyCon "Int")) (field "ixrExported" (TyCon "Bool")) (field "ixrLoc" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DTypeSig false "rowNs" (TyFun (TyCon "RowKind") (TyCon "Ns")))
(DFunDef false "rowNs" ((PCon "RkValue")) (EVar "NsValue"))
(DFunDef false "rowNs" ((PCon "RkCtor")) (EVar "NsValue"))
(DFunDef false "rowNs" ((PCon "RkMethod")) (EVar "NsValue"))
(DFunDef false "rowNs" ((PCon "RkType")) (EVar "NsType"))
(DFunDef false "rowNs" ((PCon "RkIface")) (EVar "NsType"))
(DTypeSig true "rowSig" (TyFun (TyCon "IndexRow") (TyApp (TyCon "Option") (TyCon "Ty"))))
(DFunDef false "rowSig" ((PVar "r")) (EApp (EVar "sigOfSlot") (EFieldAccess (EVar "r") "ixrSig")))
(DTypeSig false "sigOfSlot" (TyFun (TyCon "SigSlot") (TyApp (TyCon "Option") (TyCon "Ty"))))
(DFunDef false "sigOfSlot" ((PCon "NoSig")) (EVar "None"))
(DFunDef false "sigOfSlot" ((PCon "SigVal" (PVar "t"))) (EApp (EVar "Some") (EVar "t")))
(DFunDef false "sigOfSlot" ((PCon "SigRaw" (PVar "text"))) (EBlock (DoLet false false (PVar "cur") (EApp (EVar "cursorOf") (EVar "text"))) (DoLet false false (PVar "t") (EApp (EVar "readOptTy") (EVar "cur"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "cursorFailed") (EVar "cur")) (EApp (EVar "not") (EApp (EVar "cursorAtEnd") (EVar "cur")))) (EVar "None") (EVar "t")))))
(DTypeSig true "rowHasSig" (TyFun (TyCon "IndexRow") (TyCon "Bool")))
(DFunDef false "rowHasSig" ((PVar "r")) (EMatch (EFieldAccess (EVar "r") "ixrSig") (arm (PCon "NoSig") () (EVar "False")) (arm (PCon "SigVal" PWild) () (EVar "True")) (arm (PCon "SigRaw" PWild) () (EVar "True"))))
(DTypeSig false "mkRow" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "RowKind") (TyFun (TyCon "SigSlot") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "IndexRow")))))))))))
(DFunDef false "mkRow" ((PVar "m") (PVar "n") (PVar "k") (PVar "sig") (PVar "parent") (PVar "fields") (PVar "arity") (PVar "exp") (PVar "loc")) (ERecordCreate "IndexRow" ((fa "ixrModule" (EVar "m")) (fa "ixrName" (EVar "n")) (fa "ixrKind" (EVar "k")) (fa "ixrSig" (EVar "sig")) (fa "ixrParent" (EVar "parent")) (fa "ixrFields" (EVar "fields")) (fa "ixrArity" (EVar "arity")) (fa "ixrExported" (EVar "exp")) (fa "ixrLoc" (EVar "loc")))))
(DTypeSig true "rowsOfDecls" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "IndexRow")))))
(DFunDef false "rowsOfDecls" ((PVar "modId") (PVar "decls")) (EBlock (DoLet false false (PVar "signed") (EApp (EVar "new") (ELit LUnit))) (DoLet false false (PVar "sigRows") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "sigRowsOf") (EVar "modId")) (EVar "signed"))) (EVar "decls"))) (DoLet false false (PVar "seen") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EBinOp "++" (EVar "sigRows") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "unsignedRowsOf") (EVar "modId")) (EVar "signed")) (EVar "seen"))) (EVar "decls"))))))
(DTypeSig false "sigOf" (TyFun (TyCon "Ty") (TyCon "SigSlot")))
(DFunDef false "sigOf" ((PVar "t")) (EApp (EVar "SigVal") (EApp (EVar "stripTy") (EVar "t"))))
(DTypeSig false "sigRowsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "IndexRow"))))))
(DFunDef false "sigRowsOf" ((PVar "m") (PVar "signed") (PVar "d0")) (ELetGroup ((lgb "go" (clause ((PCon "DTypeSig" (PVar "pub") (PVar "name") (PVar "ty") (PVar "loc"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "name")) (ELit LUnit)) (EVar "signed"))) (DoExpr (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkRow") (EVar "m")) (EVar "name")) (EVar "RkValue")) (EApp (EVar "sigOf") (EVar "ty"))) (ELit (LString ""))) (EListLit)) (ELit (LInt 0))) (EVar "pub")) (EApp (EVar "Some") (EVar "loc"))))))) (clause ((PCon "DExtern" (PRec "ExternDecl" ((rf "edPub" (PVar "pub")) (rf "edName" (PVar "name")) (rf "edTy" (PVar "ty")) (rf "edLoc" (PVar "loc"))) true))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "name")) (ELit LUnit)) (EVar "signed"))) (DoExpr (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkRow") (EVar "m")) (EVar "name")) (EVar "RkValue")) (EApp (EVar "sigOf") (EVar "ty"))) (ELit (LString ""))) (EListLit)) (ELit (LInt 0))) (EVar "pub")) (EApp (EVar "Some") (EVar "loc"))))))) (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "name")) (rf "dataParams" (PVar "ps")) (rf "dataCtors" (PVar "ctors")) (rf "dataNameLoc" (PVar "loc"))) true)) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkRow") (EVar "m")) (EVar "name")) (EVar "RkType")) (EVar "NoSig")) (ELit (LString ""))) (EListLit)) (EApp (EVar "listLen") (EVar "ps"))) (EApp (EVar "visExported") (EVar "vis"))) (EVar "loc")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EApp (EVar "ctorRow") (EVar "m")) (EVar "name")) (EVar "ps")) (EApp (EVar "isPublicVis") (EVar "vis"))) (EVar "loc"))) (EVar "ctors")))) (clause ((PRec "DNewtype" ((rf "newtypePub" (PVar "pub")) (rf "newtypeName" (PVar "name")) (rf "newtypeParams" (PVar "ps")) (rf "newtypeCtor" (PVar "c")) (rf "newtypeFieldTy" (PVar "fty")) (rf "newtypeNameLoc" (PVar "loc"))) true)) (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkRow") (EVar "m")) (EVar "name")) (EVar "RkType")) (EVar "NoSig")) (ELit (LString ""))) (EListLit)) (EApp (EVar "listLen") (EVar "ps"))) (EVar "pub")) (EVar "loc")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkRow") (EVar "m")) (EVar "c")) (EVar "RkCtor")) (EApp (EVar "sigOf") (EApp (EApp (EVar "TyFun") (EVar "fty")) (EApp (EApp (EVar "resultTy") (EVar "name")) (EVar "ps"))))) (EVar "name")) (EListLit)) (ELit (LInt 1))) (EVar "pub")) (EVar "loc")))) (clause ((PRec "DTypeAlias" ((rf "tyAliasPub" (PVar "pub")) (rf "tyAliasName" (PVar "name")) (rf "tyAliasParams" (PVar "ps")) (rf "tyAliasRhs" (PVar "rhs")) (rf "tyAliasNameLoc" (PVar "loc"))) true)) (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkRow") (EVar "m")) (EVar "name")) (EVar "RkType")) (EApp (EVar "sigOf") (EVar "rhs"))) (ELit (LString ""))) (EListLit)) (EApp (EVar "listLen") (EVar "ps"))) (EVar "pub")) (EVar "loc")))) (clause ((PRec "DInterface" ((rf "pub" (PVar "pub")) (rf "name" (PVar "name")) (rf "typarams" (PVar "ps")) (rf "methods" (PVar "ms")) (rf "ifaceNameLoc" (PVar "loc"))) true)) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkRow") (EVar "m")) (EVar "name")) (EVar "RkIface")) (EVar "NoSig")) (ELit (LString ""))) (EListLit)) (EApp (EVar "listLen") (EVar "ps"))) (EVar "pub")) (EVar "loc")) (EApp (EApp (EMethodRef "filterMap") (EApp (EApp (EApp (EVar "methodRow") (EVar "m")) (EVar "name")) (EVar "pub"))) (EVar "ms")))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "d0"))))
(DTypeSig false "isPublicVis" (TyFun (TyCon "DataVis") (TyCon "Bool")))
(DFunDef false "isPublicVis" ((PCon "VisPublic")) (EVar "True"))
(DFunDef false "isPublicVis" ((PCon "VisAbstract")) (EVar "False"))
(DFunDef false "isPublicVis" ((PCon "VisPrivate")) (EVar "False"))
(DTypeSig false "visExported" (TyFun (TyCon "DataVis") (TyCon "Bool")))
(DFunDef false "visExported" ((PCon "VisPrivate")) (EVar "False"))
(DFunDef false "visExported" ((PCon "VisAbstract")) (EVar "True"))
(DFunDef false "visExported" ((PCon "VisPublic")) (EVar "True"))
(DTypeSig false "resultTy" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty"))))
(DFunDef false "resultTy" ((PVar "name") (PVar "params")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "t") (PVar "p")) (EApp (EApp (EVar "TyApp") (EVar "t")) (EApp (EVar "TyVar") (EVar "p"))))) (EApp (EApp (EVar "tyConUnresolved") (EVar "name")) (EVar "None"))) (EVar "params")))
(DTypeSig false "funTy" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "funTy" ((PList) (PVar "result")) (EVar "result"))
(DFunDef false "funTy" ((PCons (PVar "t") (PVar "rest")) (PVar "result")) (EApp (EApp (EVar "TyFun") (EVar "t")) (EApp (EApp (EVar "funTy") (EVar "rest")) (EVar "result"))))
(DTypeSig false "ctorRow" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Variant") (TyCon "IndexRow"))))))))
(DFunDef false "ctorRow" ((PVar "m") (PVar "parent") (PVar "ps") (PVar "exp") (PVar "loc") (PCon "Variant" (PVar "c") (PCon "ConPos" (PVar "tys")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkRow") (EVar "m")) (EVar "c")) (EVar "RkCtor")) (EApp (EVar "sigOf") (EApp (EApp (EVar "funTy") (EVar "tys")) (EApp (EApp (EVar "resultTy") (EVar "parent")) (EVar "ps"))))) (EVar "parent")) (EListLit)) (EApp (EVar "listLen") (EVar "tys"))) (EVar "exp")) (EVar "loc")))
(DFunDef false "ctorRow" ((PVar "m") (PVar "parent") (PVar "ps") (PVar "exp") (PVar "loc") (PCon "Variant" (PVar "c") (PCon "ConNamed" (PVar "fields") PWild))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkRow") (EVar "m")) (EVar "c")) (EVar "RkCtor")) (EApp (EVar "sigOf") (EApp (EApp (EVar "funTy") (EApp (EApp (EMethodRef "map") (EVar "fieldTy")) (EVar "fields"))) (EApp (EApp (EVar "resultTy") (EVar "parent")) (EVar "ps"))))) (EVar "parent")) (EApp (EApp (EMethodRef "map") (EVar "fieldName")) (EVar "fields"))) (EApp (EVar "listLen") (EVar "fields"))) (EVar "exp")) (EVar "loc")))
(DTypeSig false "fieldTy" (TyFun (TyCon "Field") (TyCon "Ty")))
(DFunDef false "fieldTy" ((PCon "Field" PWild (PVar "t"))) (EVar "t"))
(DTypeSig false "fieldName" (TyFun (TyCon "Field") (TyCon "String")))
(DFunDef false "fieldName" ((PCon "Field" (PVar "n") PWild)) (EVar "n"))
(DTypeSig false "methodRow" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "Option") (TyCon "IndexRow")))))))
(DFunDef false "methodRow" (PWild PWild PWild (PCon "IfaceMethod" PWild (PCon "TyVar" (PLit (LString "_"))) PWild PWild)) (EVar "None"))
(DFunDef false "methodRow" ((PVar "m") (PVar "iface") (PVar "pub") (PCon "IfaceMethod" (PVar "n") (PVar "ty") PWild (PVar "loc"))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkRow") (EVar "m")) (EVar "n")) (EVar "RkMethod")) (EApp (EVar "sigOf") (EVar "ty"))) (EVar "iface")) (EListLit)) (ELit (LInt 0))) (EVar "pub")) (EVar "loc"))))
(DTypeSig false "unsignedRowsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "IndexRow")))))))
(DFunDef false "unsignedRowsOf" ((PVar "m") (PVar "signed") (PVar "seen") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "DFunDef" (PVar "pub") (PVar "name") PWild PWild (PVar "loc") PWild)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "unsignedRow") (EVar "m")) (EVar "signed")) (EVar "seen")) (EVar "pub")) (EVar "name")) (EVar "loc"))) (clause ((PCon "DLetGroup" (PVar "pub") (PVar "binds"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "b")) (EApp (EApp (EApp (EApp (EApp (EVar "letRow") (EVar "m")) (EVar "signed")) (EVar "seen")) (EVar "pub")) (EVar "b")))) (EVar "binds"))) (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "letRow" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Bool") (TyFun (TyCon "LetBind") (TyApp (TyCon "List") (TyCon "IndexRow"))))))))
(DFunDef false "letRow" ((PVar "m") (PVar "signed") (PVar "seen") (PVar "pub") (PCon "LetBind" (PVar "n") PWild (PVar "loc") PWild)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "unsignedRow") (EVar "m")) (EVar "signed")) (EVar "seen")) (EVar "pub")) (EVar "n")) (EVar "loc")))
(DTypeSig false "unsignedRow" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "IndexRow")))))))))
(DFunDef false "unsignedRow" ((PVar "m") (PVar "signed") (PVar "seen") (PVar "pub") (PVar "name") (PVar "loc")) (EIf (EBinOp "||" (EApp (EApp (EVar "has") (EVar "name")) (EVar "signed")) (EApp (EApp (EVar "has") (EVar "name")) (EVar "seen"))) (EListLit) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkRow") (EVar "m")) (EVar "name")) (EVar "RkValue")) (EVar "NoSig")) (ELit (LString ""))) (EListLit)) (ELit (LInt 0))) (EVar "pub")) (EApp (EVar "Some") (EVar "loc")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "stripTy" (TyFun (TyCon "Ty") (TyCon "Ty")))
(DFunDef false "stripTy" ((PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) true)) (ERecordCreate "TyCon" ((fa "tyConName" (EVar "n")) (fa "tyConLoc" (EVar "None")) (fa "tyConOrigin" (EVar "o")))))
(DFunDef false "stripTy" ((PCon "TyVar" (PVar "v"))) (EApp (EVar "TyVar") (EVar "v")))
(DFunDef false "stripTy" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "TyApp") (EApp (EVar "stripTy") (EVar "a"))) (EApp (EVar "stripTy") (EVar "b"))))
(DFunDef false "stripTy" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "TyFun") (EApp (EVar "stripTy") (EVar "a"))) (EApp (EVar "stripTy") (EVar "b"))))
(DFunDef false "stripTy" ((PCon "TyTuple" (PVar "ts"))) (EApp (EVar "TyTuple") (EApp (EApp (EMethodRef "map") (EVar "stripTy")) (EVar "ts"))))
(DFunDef false "stripTy" ((PCon "TyEffect" (PVar "atoms") (PVar "vs") (PVar "t"))) (EApp (EApp (EApp (EVar "TyEffect") (EApp (EApp (EMethodRef "map") (EVar "stripAtom")) (EVar "atoms"))) (EVar "vs")) (EApp (EVar "stripTy") (EVar "t"))))
(DFunDef false "stripTy" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EApp (EApp (EVar "TyConstrained") (EApp (EApp (EMethodRef "map") (EVar "stripConstraint")) (EVar "cs"))) (EApp (EVar "stripTy") (EVar "t"))))
(DFunDef false "stripTy" ((PCon "TyNamed" (PVar "n") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EVar "TyNamed") (EVar "n")) (EApp (EVar "stripTy") (EVar "t"))) (EApp (EApp (EMethodRef "map") (EVar "stripAtom")) (EVar "e"))))
(DFunDef false "stripTy" ((PCon "TyQual" (PVar "t") (PVar "ps") PWild)) (EApp (EApp (EApp (EVar "TyQual") (EApp (EVar "stripTy") (EVar "t"))) (EVar "ps")) (EVar "None")))
(DFunDef false "stripTy" ((PCon "TyRow" (PVar "atoms") (PVar "vs") PWild)) (EApp (EApp (EApp (EVar "TyRow") (EApp (EApp (EMethodRef "map") (EVar "stripAtom")) (EVar "atoms"))) (EVar "vs")) (EVar "None")))
(DFunDef false "stripTy" ((PCon "TyAuth" (PVar "ps") PWild)) (EApp (EApp (EVar "TyAuth") (EVar "ps")) (EVar "None")))
(DTypeSig false "stripAtom" (TyFun (TyCon "EffAtomTy") (TyCon "EffAtomTy")))
(DFunDef false "stripAtom" ((PVar "a")) (ERecordUpdate (EVar "a") ((fa "eatLoc" (EVar "None")))))
(DTypeSig false "stripConstraint" (TyFun (TyCon "Constraint") (TyCon "Constraint")))
(DFunDef false "stripConstraint" ((PVar "c")) (ERecordUpdate (EVar "c") ((fa "constraintArgs" (EApp (EApp (EMethodRef "map") (EVar "stripTy")) (EFieldAccess (EVar "c") "constraintArgs"))) (fa "constraintLoc" (EVar "None")))))
(DTypeSig true "stdlibKeptRows" (TyFun (TyApp (TyCon "List") (TyCon "IndexRow")) (TyApp (TyCon "List") (TyCon "IndexRow"))))
(DFunDef false "stdlibKeptRows" ((PVar "rows")) (EApp (EApp (EVar "filterList") (EVar "keptInStdlib")) (EVar "rows")))
(DTypeSig false "keptInStdlib" (TyFun (TyCon "IndexRow") (TyCon "Bool")))
(DFunDef false "keptInStdlib" ((PVar "r")) (EBinOp "||" (EFieldAccess (EVar "r") "ixrExported") (EBinOp "==" (EFieldAccess (EVar "r") "ixrModule") (ELit (LString "runtime")))))
(DTypeSig false "kindTag" (TyFun (TyCon "RowKind") (TyCon "String")))
(DFunDef false "kindTag" ((PCon "RkValue")) (ELit (LString "v")))
(DFunDef false "kindTag" ((PCon "RkCtor")) (ELit (LString "c")))
(DFunDef false "kindTag" ((PCon "RkType")) (ELit (LString "t")))
(DFunDef false "kindTag" ((PCon "RkIface")) (ELit (LString "i")))
(DFunDef false "kindTag" ((PCon "RkMethod")) (ELit (LString "m")))
(DTypeSig false "kindOfTag" (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "RowKind"))))
(DFunDef false "kindOfTag" ((PLit (LInt 118))) (EApp (EVar "Some") (EVar "RkValue")))
(DFunDef false "kindOfTag" ((PLit (LInt 99))) (EApp (EVar "Some") (EVar "RkCtor")))
(DFunDef false "kindOfTag" ((PLit (LInt 116))) (EApp (EVar "Some") (EVar "RkType")))
(DFunDef false "kindOfTag" ((PLit (LInt 105))) (EApp (EVar "Some") (EVar "RkIface")))
(DFunDef false "kindOfTag" ((PLit (LInt 109))) (EApp (EVar "Some") (EVar "RkMethod")))
(DFunDef false "kindOfTag" (PWild) (EVar "None"))
(DTypeSig false "slotText" (TyFun (TyCon "SigSlot") (TyCon "String")))
(DFunDef false "slotText" ((PCon "NoSig")) (ELit (LString "()")))
(DFunDef false "slotText" ((PCon "SigVal" (PVar "t"))) (EApp (EVar "renderSExp") (EApp (EVar "SList") (EListLit (EApp (EVar "sexpTy") (EVar "t"))))))
(DFunDef false "slotText" ((PCon "SigRaw" (PVar "text"))) (EVar "text"))
(DTypeSig false "rowKeyText" (TyFun (TyCon "IndexRow") (TyCon "String")))
(DFunDef false "rowKeyText" ((PVar "r")) (EApp (EApp (EVar "joinWith") (ELit (LString "\t"))) (EListLit (EFieldAccess (EVar "r") "ixrModule") (EFieldAccess (EVar "r") "ixrName") (EApp (EVar "kindTag") (EFieldAccess (EVar "r") "ixrKind")) (EApp (EVar "slotText") (EFieldAccess (EVar "r") "ixrSig")) (EFieldAccess (EVar "r") "ixrParent") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EFieldAccess (EVar "r") "ixrFields")) (EApp (EVar "intToString") (EFieldAccess (EVar "r") "ixrArity")) (EIf (EFieldAccess (EVar "r") "ixrExported") (ELit (LString "t")) (ELit (LString "f"))))))
(DTypeSig false "rowsDigest" (TyFun (TyApp (TyCon "List") (TyCon "IndexRow")) (TyCon "String")))
(DFunDef false "rowsDigest" ((PVar "rows")) (EBlock (DoLet false false (PVar "joined") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EMethodRef "map") (EVar "rowKeyText")) (EVar "rows")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "hashStringHex") (EVar "joined")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "stringLength") (EVar "joined")))) (ELit (LString ""))))))
(DTypeSig false "rowFormatVersion" (TyCon "Int"))
(DFunDef false "rowFormatVersion" () (ELit (LInt 5)))
(DTypeSig false "sexpOptLoc" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "SExp")))
(DFunDef false "sexpOptLoc" ((PCon "None")) (EApp (EVar "SList") (EListLit)))
(DFunDef false "sexpOptLoc" ((PCon "Some" (PCon "Loc" PWild (PVar "a") (PVar "b") (PVar "c") (PVar "d")))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (EApp (EVar "intToString") (EVar "a"))) (EApp (EVar "SAtom") (EApp (EVar "intToString") (EVar "b"))) (EApp (EVar "SAtom") (EApp (EVar "intToString") (EVar "c"))) (EApp (EVar "SAtom") (EApp (EVar "intToString") (EVar "d"))))))
(DTypeSig false "readOptLoc" (TyFun (TyCon "String") (TyFun (TyCon "SexpCursor") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "readOptLoc" ((PVar "path") (PVar "cur")) (EBlock (DoExpr (EApp (EVar "cursorOpen") (EVar "cur"))) (DoExpr (EIf (EApp (EVar "isCloseByte") (EApp (EVar "cursorPeek") (EVar "cur"))) (EBlock (DoExpr (EApp (EVar "cursorAdvance") (EVar "cur"))) (DoExpr (EVar "None"))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "cursorInt") (EVar "cur"))) (DoLet false false (PVar "b") (EApp (EVar "cursorInt") (EVar "cur"))) (DoLet false false (PVar "c") (EApp (EVar "cursorInt") (EVar "cur"))) (DoLet false false (PVar "d") (EApp (EVar "cursorInt") (EVar "cur"))) (DoExpr (EApp (EVar "cursorClose") (EVar "cur"))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "path")) (EVar "a")) (EVar "b")) (EVar "c")) (EVar "d")))))))))
(DTypeSig false "encodeRowShard" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IndexRow")) (TyCon "String")))))))
(DFunDef false "encodeRowShard" ((PVar "stamp") (PVar "path") (PVar "hash") (PVar "modId") (PVar "rows")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "renderShard") (EVar "stamp")) (EVar "path")) (EMethodRef "hash")) (EVar "modId")) (EApp (EVar "rowsDigest") (EVar "rows"))) (EApp (EApp (EMethodRef "map") (EVar "rowText")) (EVar "rows"))))
(DTypeSig false "rowText" (TyFun (TyCon "IndexRow") (TyCon "String")))
(DFunDef false "rowText" ((PVar "r")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EVar "atomText") (EFieldAccess (EVar "r") "ixrName")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "kindTag") (EFieldAccess (EVar "r") "ixrKind")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "slotText") (EFieldAccess (EVar "r") "ixrSig")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "atomText") (EFieldAccess (EVar "r") "ixrParent")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "renderSExp") (EApp (EVar "SList") (EApp (EApp (EMethodRef "map") (EVar "SAtom")) (EFieldAccess (EVar "r") "ixrFields")))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "r") "ixrArity")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EIf (EFieldAccess (EVar "r") "ixrExported") (ELit (LString "t")) (ELit (LString "f"))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "renderSExp") (EApp (EVar "sexpOptLoc") (EFieldAccess (EVar "r") "ixrLoc"))))) (ELit (LString ")"))))
(DTypeSig false "renderShard" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))))))
(DFunDef false "renderShard" ((PVar "stamp") (PVar "path") (PVar "hash") (PVar "modId") (PVar "digest") (PVar "rowTexts")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "rowFormatVersion")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "atomText") (EVar "stamp")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "atomText") (EVar "path")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "atomText") (EMethodRef "hash")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "atomText") (EVar "modId")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "atomText") (EVar "digest")))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EVar "rowTexts")))) (ELit (LString "))"))))
(DTypeSig false "readBoolTF" (TyFun (TyCon "SexpCursor") (TyCon "Bool")))
(DFunDef false "readBoolTF" ((PVar "cur")) (EBlock (DoLet false false (PVar "c") (EApp (EVar "cursorChar") (EVar "cur"))) (DoExpr (EIf (EBinOp "==" (EVar "c") (ELit (LInt 116))) (EVar "True") (EIf (EBinOp "==" (EVar "c") (ELit (LInt 102))) (EVar "False") (EApp (EApp (EVar "cursorFail") (EVar "cur")) (EVar "False")))))))
(DTypeSig false "readSlot" (TyFun (TyCon "SexpCursor") (TyCon "SigSlot")))
(DFunDef false "readSlot" ((PVar "cur")) (EBlock (DoLet false false (PVar "text") (EApp (EVar "cursorSkipText") (EVar "cur"))) (DoExpr (EIf (EBinOp "==" (EVar "text") (ELit (LString "()"))) (EVar "NoSig") (EApp (EVar "SigRaw") (EVar "text"))))))
(DTypeSig false "readRow" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "SexpCursor") (TyCon "IndexRow")))))
(DFunDef false "readRow" ((PVar "path") (PVar "m") (PVar "cur")) (EBlock (DoExpr (EApp (EVar "cursorOpen") (EVar "cur"))) (DoLet false false (PVar "n") (EApp (EVar "cursorAtom") (EVar "cur"))) (DoLet false false (PVar "k") (EMatch (EApp (EVar "kindOfTag") (EApp (EVar "cursorChar") (EVar "cur"))) (arm (PCon "Some" (PVar "kk")) () (EVar "kk")) (arm (PCon "None") () (EApp (EApp (EVar "cursorFail") (EVar "cur")) (EVar "RkValue"))))) (DoLet false false (PVar "sig") (EApp (EVar "readSlot") (EVar "cur"))) (DoLet false false (PVar "parent") (EApp (EVar "cursorAtom") (EVar "cur"))) (DoLet false false (PVar "fields") (EApp (EApp (EVar "cursorList") (EVar "cursorAtom")) (EVar "cur"))) (DoLet false false (PVar "arity") (EApp (EVar "cursorInt") (EVar "cur"))) (DoLet false false (PVar "exp") (EApp (EVar "readBoolTF") (EVar "cur"))) (DoLet false false (PVar "loc") (EApp (EApp (EVar "readOptLoc") (EVar "path")) (EVar "cur"))) (DoExpr (EApp (EVar "cursorClose") (EVar "cur"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkRow") (EVar "m")) (EVar "n")) (EVar "k")) (EVar "sig")) (EVar "parent")) (EVar "fields")) (EVar "arity")) (EVar "exp")) (EVar "loc")))))
(DTypeSig false "readOptTy" (TyFun (TyCon "SexpCursor") (TyApp (TyCon "Option") (TyCon "Ty"))))
(DFunDef false "readOptTy" ((PVar "cur")) (EBlock (DoExpr (EApp (EVar "cursorOpen") (EVar "cur"))) (DoExpr (EIf (EApp (EVar "isCloseByte") (EApp (EVar "cursorPeek") (EVar "cur"))) (EBlock (DoExpr (EApp (EVar "cursorAdvance") (EVar "cur"))) (DoExpr (EVar "None"))) (EBlock (DoLet false false (PVar "t") (EApp (EVar "readTy") (EVar "cur"))) (DoExpr (EApp (EVar "cursorClose") (EVar "cur"))) (DoExpr (EApp (EVar "Some") (EVar "t"))))))))
(DTypeSig false "decodeRowShard" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "IndexRow")))))))))
(DFunDef false "decodeRowShard" ((PVar "stamp") (PVar "path") (PVar "hash") (PVar "text")) (EBlock (DoLet false false (PVar "cur") (EApp (EVar "cursorOf") (EVar "text"))) (DoExpr (EApp (EVar "cursorOpen") (EVar "cur"))) (DoLet false false (PVar "v") (EApp (EVar "cursorInt") (EVar "cur"))) (DoLet false false (PVar "st") (EApp (EVar "cursorAtom") (EVar "cur"))) (DoLet false false (PVar "p") (EApp (EVar "cursorAtom") (EVar "cur"))) (DoLet false false (PVar "h") (EApp (EVar "cursorAtom") (EVar "cur"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "cursorFailed") (EVar "cur")) (EBinOp "/=" (EVar "v") (EVar "rowFormatVersion"))) (EBinOp "/=" (EVar "st") (EVar "stamp"))) (EBinOp "/=" (EVar "p") (EVar "path"))) (EBinOp "/=" (EVar "h") (EMethodRef "hash"))) (EVar "None") (EBlock (DoLet false false (PVar "m") (EApp (EVar "cursorAtom") (EVar "cur"))) (DoLet false false (PVar "digest") (EApp (EVar "cursorAtom") (EVar "cur"))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "cursorList") (EApp (EApp (EVar "readRow") (EVar "path")) (EVar "m"))) (EVar "cur"))) (DoExpr (EApp (EVar "cursorClose") (EVar "cur"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "cursorFailed") (EVar "cur")) (EApp (EVar "not") (EApp (EVar "cursorAtEnd") (EVar "cur")))) (EVar "None") (EApp (EVar "Some") (ETuple (EVar "m") (EVar "digest") (EVar "rows"))))))))))
(DTypeSig false "indexCacheDir" (TyCon "String"))
(DFunDef false "indexCacheDir" () (ELit (LString "lint-index")))
(DTypeSig true "stdlibShardDir" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "stdlibShardDir" (PWild) (EApp (EApp (EVar "stdlibShardDirOf") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "XDG_CACHE_HOME"))))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "HOME"))))))
(DTypeSig false "stdlibShardDirOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "stdlibShardDirOf" ((PVar "xdg") (PVar "home")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "xdg")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "xdg"))) (ELit (LString "/medaka/"))) (EApp (EVar "$core.display") (EVar "indexCacheDir"))) (ELit (LString ""))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "home")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "home"))) (ELit (LString "/.cache/medaka/"))) (EApp (EVar "$core.display") (EVar "indexCacheDir"))) (ELit (LString ""))) (ELit (LString "")))))
(DTypeSig true "lintCacheOverride" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "lintCacheOverride" (PWild) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_LINT_CACHE_DIR")))))
(DTypeSig true "lintCacheBaseOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "lintCacheBaseOf" ((PVar "override") (PVar "root")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "override")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "override"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "hashStringHex") (EVar "root")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/.medaka")))))
(DTypeSig true "projectShardDirOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "projectShardDirOf" ((PVar "override") (PVar "root")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "lintCacheBaseOf") (EVar "override")) (EVar "root")))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "indexCacheDir"))) (ELit (LString ""))))
(DTypeSig false "rowShardPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "rowShardPath" ((PVar "dir") (PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "basename") (EVar "path")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "hashStringHex") (EVar "path")))) (ELit (LString ".sx"))))
(DTypeSig false "rowContentHash" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "rowContentHash" ((PVar "src")) (EApp (EVar "hashStringHex") (EVar "src")))
(DTypeSig true "fileRows" (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "String") (TyCon "ParseError"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "IndexRow"))))))))))))
(DFunDef false "fileRows" ((PVar "stdlibScope") (PVar "parse") (PVar "dir") (PVar "stamp") (PVar "modId") (PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" PWild) () (EApp (EVar "Ok") (ETuple (ELit (LString "")) (EListLit)))) (arm (PCon "Ok" (PVar "src")) () (EBlock (DoLet false false (PVar "hash") (EApp (EVar "rowContentHash") (EVar "src"))) (DoLet false false (PVar "shardStamp") (EIf (EVar "stdlibScope") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stamp"))) (ELit (LString "/x"))) (EVar "stamp"))) (DoLet false false (PVar "sp") (EApp (EApp (EVar "rowShardPath") (EVar "dir")) (EVar "path"))) (DoLet false false (PVar "cached") (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (EVar "None") (EMatch (EApp (EVar "readFile") (EVar "sp")) (arm (PCon "Ok" (PVar "text")) () (EApp (EApp (EApp (EApp (EVar "decodeRowShard") (EVar "shardStamp")) (EVar "path")) (EMethodRef "hash")) (EVar "text"))) (arm (PCon "Err" PWild) () (EVar "None"))))) (DoExpr (EMatch (EVar "cached") (arm (PCon "Some" (PTuple PWild (PVar "digest") (PVar "rows"))) () (EApp (EVar "Ok") (ETuple (EVar "digest") (EVar "rows")))) (arm (PCon "None") () (EMatch (EApp (EVar "parse") (EVar "src")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (ETuple (EVar "src") (EVar "e")))) (arm (PCon "Ok" (PTuple (PVar "decls") PWild)) () (EBlock (DoLet false false (PVar "all") (EApp (EApp (EMethodRef "map") (EApp (EVar "atPath") (EVar "path"))) (EApp (EApp (EVar "rowsOfDecls") (EVar "modId")) (EVar "decls")))) (DoLet false false (PVar "rows") (EIf (EVar "stdlibScope") (EApp (EVar "stdlibKeptRows") (EDictApp "all")) (EDictApp "all"))) (DoLet false false PWild (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (ELit LUnit) (EApp (EApp (EApp (EVar "writeShard") (EVar "dir")) (EVar "sp")) (EApp (EApp (EApp (EApp (EApp (EVar "encodeRowShard") (EVar "shardStamp")) (EVar "path")) (EMethodRef "hash")) (EVar "modId")) (EVar "rows"))))) (DoExpr (EApp (EVar "Ok") (ETuple (EApp (EVar "rowsDigest") (EVar "rows")) (EVar "rows"))))))))))))))
(DTypeSig false "atPath" (TyFun (TyCon "String") (TyFun (TyCon "IndexRow") (TyCon "IndexRow"))))
(DFunDef false "atPath" ((PVar "path") (PVar "r")) (EMatch (EFieldAccess (EVar "r") "ixrLoc") (arm (PCon "Some" (PCon "Loc" PWild (PVar "a") (PVar "b") (PVar "c") (PVar "d"))) () (ERecordUpdate (EVar "r") ((fa "ixrLoc" (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "path")) (EVar "a")) (EVar "b")) (EVar "c")) (EVar "d"))))))) (arm (PCon "None") () (EVar "r"))))
(DTypeSig false "writeShard" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "writeShard" ((PVar "dir") (PVar "sp") (PVar "text")) (EMatch (EApp (EVar "makeDirAll") (EVar "dir")) (arm (PCon "Err" PWild) () (ELit LUnit)) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "makeStagingDir") (EVar "dir")) (arm (PCon "Err" PWild) () (ELit LUnit)) (arm (PCon "Ok" (PVar "tmp")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "stageAndRename") (EVar "tmp")) (EVar "sp")) (EVar "text"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "removing the staging dir; a failed write leaves the staged file in it, so it is non-empty"))) (EApp (EVar "removeDir") (EVar "tmp"))))))))))
(DTypeSig true "makeStagingDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "makeStagingDir" ((PVar "dir")) (EMatch (EApp (EApp (EVar "runVerb") (ELit (LString "mktemp"))) (EListLit (ELit (LString "-d")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/.staging_XXXXXX"))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBlock (DoLet false false (PVar "made") (EApp (EVar "trimAscii") (EVar "out"))) (DoExpr (EIf (EBinOp "==" (EVar "made") (ELit (LString ""))) (EApp (EVar "Err") (ELit (LString "mktemp -d printed no path"))) (EApp (EVar "Ok") (EVar "made")))))) (arm (PCon "Ok" (PTuple (PVar "code") PWild (PVar "err"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "mktemp -d exited ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "err"))) (ELit (LString "")))))))
(DTypeSig true "stageAndRename" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "stageAndRename" ((PVar "tmp") (PVar "dest") (PVar "text")) (EBlock (DoLet false false (PVar "staged") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "tmp"))) (ELit (LString "/shard.sx")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "staged")) (EVar "text")) (arm (PCon "Err" PWild) () (ELit LUnit)) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "rename") (EVar "staged")) (EVar "dest")) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "bestEffort") (ELit (LString "removing the staged file after a failed rename; the shard is simply not written"))) (EApp (EVar "removeFile") (EVar "staged")))) (arm (PCon "Ok" PWild) () (ELit LUnit))))))))
(DData Private "IndexScope" () ((variant "IndexScope" (ConNamed (field "ixsByName" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "IndexRow")))) (field "ixsRows" (TyApp (TyCon "List") (TyCon "IndexRow"))) (field "ixsNames" (TyApp (TyCon "List") (TyCon "String"))) (field "ixsModules" (TyApp (TyCon "List") (TyCon "String"))) (field "ixsWords" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))))) (field "ixsModulePaths" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))))) (field "ixsDigest" (TyCon "String"))))) ())
(DData Abstract "ProjectIndex" () ((variant "ProjectIndex" (ConPos (TyCon "IndexScope") (TyCon "IndexScope") (TyApp (TyCon "List") (TyCon "ProjectRoot")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Bool"))) (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")))))) ())
(DData Private "ProjectRoot" () ((variant "ProjectRoot" (ConNamed (field "prRoot" (TyCon "String")) (field "prRows" (TyApp (TyCon "List") (TyCon "IndexRow"))) (field "prDigest" (TyCon "String")) (field "prDeps" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "prScope" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "IndexScope"))))))) ())
(DTypeSig false "emptyScope" (TyCon "IndexScope"))
(DFunDef false "emptyScope" () (ERecordCreate "IndexScope" ((fa "ixsByName" (EApp (EVar "new") (ELit LUnit))) (fa "ixsRows" (EListLit)) (fa "ixsNames" (EListLit)) (fa "ixsModules" (EListLit)) (fa "ixsWords" (EApp (EVar "Ref") (EVar "None"))) (fa "ixsModulePaths" (EApp (EVar "Ref") (EVar "None"))) (fa "ixsDigest" (ELit (LString ""))))))
(DTypeSig true "emptyProjectIndex" (TyCon "ProjectIndex"))
(DFunDef false "emptyProjectIndex" () (EApp (EApp (EApp (EApp (EApp (EVar "ProjectIndex") (EVar "emptyScope")) (EVar "emptyScope")) (EListLit)) (EListLit)) (EVar "None")))
(DTypeSig true "mkProjectIndexWith" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IndexRow")) (TyFun (TyApp (TyCon "List") (TyCon "IndexRow")) (TyCon "ProjectIndex"))))))
(DFunDef false "mkProjectIndexWith" ((PVar "stdDigest") (PVar "projDigest") (PVar "stdlibRows") (PVar "projectRows")) (EApp (EApp (EApp (EApp (EApp (EVar "ProjectIndex") (EApp (EApp (EVar "mkScope") (EVar "stdDigest")) (EVar "stdlibRows"))) (EApp (EApp (EVar "mkScope") (EVar "projDigest")) (EVar "projectRows"))) (EListLit)) (EListLit)) (EVar "None")))
(DTypeSig true "mkProjectIndexRoots" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IndexRow")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "IndexRow")))) (TyCon "ProjectIndex")))))
(DFunDef false "mkProjectIndexRoots" ((PVar "stdDigest") (PVar "stdlibRows") (PVar "roots")) (EApp (EApp (EApp (EApp (EApp (EVar "mkProjectIndexDeps") (EVar "stdDigest")) (EVar "stdlibRows")) (EVar "roots")) (EListLit)) (EListLit)))
(DTypeSig true "mkProjectIndexDeps" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IndexRow")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "IndexRow")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "IndexRow")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (TyCon "ProjectIndex")))))))
(DFunDef false "mkProjectIndexDeps" ((PVar "stdDigest") (PVar "stdlibRows") (PVar "roots") (PVar "depRoots") (PVar "deps")) (EBlock (DoLet false false (PVar "proj") (EApp (EApp (EVar "mkScope") (EApp (EVar "combineDigests") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple PWild (PVar "ds") PWild)) (EVar "ds"))) (EVar "roots")))) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple PWild PWild (PVar "rows"))) (EVar "rows"))) (EVar "roots")))) (DoLet false false (PVar "shared") (EBinOp "==" (EApp (EVar "listLen") (EVar "roots")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "ProjectIndex") (EApp (EApp (EVar "mkScope") (EVar "stdDigest")) (EVar "stdlibRows"))) (EVar "proj")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "projectRoot") (EVar "shared")) (EVar "proj")) (EVar "deps"))) (EVar "roots")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "projectRoot") (EVar "False")) (EVar "proj")) (EListLit))) (EVar "depRoots")))) (EListLit)) (EVar "None")))))
(DTypeSig false "projectRoot" (TyFun (TyCon "Bool") (TyFun (TyCon "IndexScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "IndexRow"))) (TyCon "ProjectRoot"))))))
(DFunDef false "projectRoot" ((PVar "shared") (PVar "proj") (PVar "deps") (PTuple (PVar "root") (PVar "digests") (PVar "rows"))) (EBlock (DoLet false false (PVar "rootDeps") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookup") (EVar "root")) (EVar "deps")))) (DoExpr (ERecordCreate "ProjectRoot" ((fa "prRoot" (EVar "root")) (fa "prRows" (EVar "rows")) (fa "prDigest" (EApp (EVar "combineDigests") (EVar "digests"))) (fa "prDeps" (EVar "rootDeps")) (fa "prScope" (EApp (EVar "Ref") (EIf (EBinOp "&&" (EVar "shared") (EApp (EVar "isEmptyL") (EVar "rootDeps"))) (EApp (EVar "Some") (EVar "proj")) (EVar "None")))))))))
(DTypeSig true "combineDigests" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "combineDigests" ((PVar "digests")) (EBlock (DoLet false false (PVar "joined") (EApp (EApp (EVar "joinWith") (ELit (LString ";"))) (EVar "digests"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "listLen") (EVar "digests")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "hashStringHex") (EVar "joined")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "stringLength") (EVar "joined")))) (ELit (LString ""))))))
(DTypeSig true "indexFingerprint" (TyFun (TyCon "ProjectIndex") (TyCon "String")))
(DFunDef false "indexFingerprint" ((PVar "ix")) (EBlock (DoLet false false PWild (EApp (EApp (EVar "asked") (EVar "ix")) (EApp (EVar "QScope") (EVar "StdlibScope")))) (DoLet false false PWild (EApp (EApp (EVar "asked") (EVar "ix")) (EApp (EVar "QScope") (EVar "ProjectScope")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "scopeDigestOf") (EVar "ix")) (EVar "StdlibScope")))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "scopeDigestOf") (EVar "ix")) (EVar "ProjectScope")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "depsFingerprint") (EVar "ix")))) (ELit (LString ""))))))
(DTypeSig false "depsFingerprint" (TyFun (TyCon "ProjectIndex") (TyCon "String")))
(DFunDef false "depsFingerprint" ((PCon "ProjectIndex" PWild PWild (PVar "roots") PWild PWild)) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "r") "prDeps")))) (EVar "roots")) (arm (PList) () (ELit (LString ""))) (arm (PVar "withDeps") () (EBlock (DoLet false false (PVar "edges") (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "prRoot"))) (ELit (LString ">"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "depsText") (EVar "roots")) (EVar "r")))) (ELit (LString ""))))) (EVar "withDeps"))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "/")) (EApp (EVar "$core.display") (EApp (EVar "combineDigests") (EVar "edges")))) (ELit (LString ""))))))))
(DTypeSig false "depsText" (TyFun (TyApp (TyCon "List") (TyCon "ProjectRoot")) (TyFun (TyCon "ProjectRoot") (TyCon "String"))))
(DFunDef false "depsText" ((PVar "roots") (PVar "r")) (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "name") (PVar "d"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "prRoot"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "prDigest"))) (ELit (LString ""))))) (EApp (EApp (EVar "depsOf") (EVar "roots")) (EVar "r")))))
(DTypeSig false "depsOf" (TyFun (TyApp (TyCon "List") (TyCon "ProjectRoot")) (TyFun (TyCon "ProjectRoot") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ProjectRoot"))))))
(DFunDef false "depsOf" ((PVar "roots") (PVar "r")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "depNamed") (EVar "roots"))) (EFieldAccess (EVar "r") "prDeps")))
(DTypeSig false "depNamed" (TyFun (TyApp (TyCon "List") (TyCon "ProjectRoot")) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ProjectRoot"))))))
(DFunDef false "depNamed" ((PVar "roots") (PTuple (PVar "name") (PVar "depRoot"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (ETuple (EVar "name") (EVar "d")))) (EApp (EApp (EVar "filterList") (ELam ((PVar "d")) (EBinOp "==" (EFieldAccess (EVar "d") "prRoot") (EVar "depRoot")))) (EVar "roots"))))
(DTypeSig false "mkScope" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IndexRow")) (TyCon "IndexScope"))))
(DFunDef false "mkScope" ((PVar "digest") (PVar "rows")) (EBlock (DoLet false false (PVar "m") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "r")) (EApp (EApp (EApp (EVar "insertInPlace") (EFieldAccess (EVar "r") "ixrName")) (EBinOp "::" (EVar "r") (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EFieldAccess (EVar "r") "ixrName")) (EVar "m")))) (EVar "m")))) (EApp (EVar "reverse") (EVar "rows")))) (DoLet false false (PVar "signed") (EApp (EApp (EVar "filterList") (EVar "isExportedSigValue")) (EVar "rows"))) (DoExpr (ERecordCreate "IndexScope" ((fa "ixsByName" (EVar "m")) (fa "ixsRows" (EVar "rows")) (fa "ixsNames" (EApp (EVar "sortedUnique") (EApp (EApp (EMethodRef "map") (EVar "rowName")) (EVar "signed")))) (fa "ixsModules" (EApp (EVar "sortedUnique") (EApp (EApp (EMethodRef "map") (EVar "rowModule")) (EVar "signed")))) (fa "ixsWords" (EApp (EVar "Ref") (EVar "None"))) (fa "ixsModulePaths" (EApp (EVar "Ref") (EVar "None"))) (fa "ixsDigest" (EIf (EBinOp "==" (EVar "digest") (ELit (LString ""))) (EApp (EVar "rowsDigest") (EVar "rows")) (EVar "digest"))))))))
(DTypeSig false "scopeWords" (TyFun (TyCon "IndexScope") (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "scopeWords" ((PVar "s")) (EMatch (EUnOp "!" (EFieldAccess (EVar "s") "ixsWords")) (arm (PCon "Some" (PVar "words")) () (EVar "words")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "words") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "wordsInto") (ELit (LString ""))) (EFieldAccess (EVar "s") "ixsRows")) (EVar "words"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "s") "ixsWords")) (EApp (EVar "Some") (EVar "words")))) (DoExpr (EVar "words"))))))
(DTypeSig false "wordsInto" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IndexRow")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyCon "Unit")))))
(DFunDef false "wordsInto" (PWild (PList) PWild) (ELit LUnit))
(DFunDef false "wordsInto" ((PVar "prev") (PCons (PVar "r") (PVar "rest")) (PVar "words")) (EBlock (DoExpr (EApp (EApp (EVar "insertNames") (EFieldAccess (EVar "r") "ixrFields")) (EVar "words"))) (DoExpr (EIf (EBinOp "==" (EFieldAccess (EVar "r") "ixrModule") (EVar "prev")) (ELit LUnit) (EApp (EApp (EVar "insertNames") (EApp (EApp (EVar "split") (ELit (LString "."))) (EFieldAccess (EVar "r") "ixrModule"))) (EVar "words")))) (DoExpr (EApp (EApp (EApp (EVar "wordsInto") (EFieldAccess (EVar "r") "ixrModule")) (EVar "rest")) (EVar "words")))))
(DTypeSig false "scopeModulePaths" (TyFun (TyCon "IndexScope") (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "scopeModulePaths" ((PVar "s")) (EMatch (EUnOp "!" (EFieldAccess (EVar "s") "ixsModulePaths")) (arm (PCon "Some" (PVar "paths")) () (EVar "paths")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "paths") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "m")) (EApp (EApp (EVar "insertNames") (EApp (EVar "pathTails") (EVar "m"))) (EVar "paths")))) (EApp (EVar "sortedUnique") (EApp (EApp (EMethodRef "map") (EVar "rowModule")) (EFieldAccess (EVar "s") "ixsRows"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "s") "ixsModulePaths")) (EApp (EVar "Some") (EVar "paths")))) (DoExpr (EVar "paths"))))))
(DTypeSig false "pathTails" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "pathTails" ((PVar "path")) (EMatch (EApp (EApp (EVar "splitOnce") (ELit (LString "."))) (EVar "path")) (arm (PCon "Some" (PTuple PWild (PVar "rest"))) () (EBinOp "::" (EVar "path") (EApp (EVar "pathTails") (EVar "rest")))) (arm (PCon "None") () (EListLit (EVar "path")))))
(DTypeSig false "isExportedSigValue" (TyFun (TyCon "IndexRow") (TyCon "Bool")))
(DFunDef false "isExportedSigValue" ((PVar "r")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "r") "ixrKind") (EVar "RkValue")) (EFieldAccess (EVar "r") "ixrExported")) (EApp (EVar "rowHasSig") (EVar "r"))))
(DTypeSig false "rowName" (TyFun (TyCon "IndexRow") (TyCon "String")))
(DFunDef false "rowName" ((PVar "r")) (EFieldAccess (EVar "r") "ixrName"))
(DTypeSig false "rowModule" (TyFun (TyCon "IndexRow") (TyCon "String")))
(DFunDef false "rowModule" ((PVar "r")) (EFieldAccess (EVar "r") "ixrModule"))
(DTypeSig false "sortedUnique" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "sortedUnique" ((PVar "xs")) (EApp (EVar "dropRepeats") (EApp (EApp (EVar "sortBy") (EVar "stringCompare")) (EVar "xs"))))
(DTypeSig false "dropRepeats" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dropRepeats" ((PList)) (EListLit))
(DFunDef false "dropRepeats" ((PList (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "dropRepeats" ((PCons (PVar "a") (PCons (PVar "b") (PVar "rest")))) (EIf (EBinOp "==" (EVar "a") (EVar "b")) (EApp (EVar "dropRepeats") (EBinOp "::" (EVar "b") (EVar "rest"))) (EBinOp "::" (EVar "a") (EApp (EVar "dropRepeats") (EBinOp "::" (EVar "b") (EVar "rest"))))))
(DTypeSig false "scopeNamed" (TyFun (TyCon "IndexScope") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "IndexRow"))))))
(DFunDef false "scopeNamed" ((PVar "s") (PVar "ns") (PVar "name")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EBinOp "==" (EApp (EVar "rowNs") (EFieldAccess (EVar "r") "ixrKind")) (EVar "ns")))) (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EVar "name")) (EFieldAccess (EVar "s") "ixsByName"))))
(DData Private "Scope" () ((variant "ProjectScope" (ConPos)) (variant "StdlibScope" (ConPos)) (variant "RootScope" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "Scope")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ProjectScope") (PCon "ProjectScope")) () (EVar "True")) (arm (PTuple (PCon "StdlibScope") (PCon "StdlibScope")) () (EVar "True")) (arm (PTuple (PCon "RootScope" (PVar "$der$a0")) (PCon "RootScope" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "scopeOf" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "Scope") (TyCon "IndexScope"))))
(DFunDef false "scopeOf" ((PCon "ProjectIndex" PWild (PVar "proj") PWild PWild PWild) (PCon "ProjectScope")) (EVar "proj"))
(DFunDef false "scopeOf" ((PCon "ProjectIndex" (PVar "std") PWild PWild PWild PWild) (PCon "StdlibScope")) (EVar "std"))
(DFunDef false "scopeOf" ((PCon "ProjectIndex" PWild PWild (PVar "roots") PWild PWild) (PCon "RootScope" (PVar "root"))) (EApp (EApp (EVar "rootScope") (EVar "root")) (EVar "roots")))
(DTypeSig false "rootScope" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ProjectRoot")) (TyCon "IndexScope"))))
(DFunDef false "rootScope" ((PVar "root") (PVar "roots")) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EBinOp "==" (EFieldAccess (EVar "r") "prRoot") (EVar "root")))) (EVar "roots")) (arm (PList) () (EVar "emptyScope")) (arm (PCons (PVar "r") PWild) () (EMatch (EUnOp "!" (EFieldAccess (EVar "r") "prScope")) (arm (PCon "Some" (PVar "s")) () (EVar "s")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "s") (EApp (EApp (EVar "withDepsScope") (EVar "roots")) (EVar "r"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "r") "prScope")) (EApp (EVar "Some") (EVar "s")))) (DoExpr (EVar "s"))))))))
(DTypeSig false "withDepsScope" (TyFun (TyApp (TyCon "List") (TyCon "ProjectRoot")) (TyFun (TyCon "ProjectRoot") (TyCon "IndexScope"))))
(DFunDef false "withDepsScope" ((PVar "known") (PVar "r")) (EMatch (EApp (EApp (EVar "depsOf") (EVar "known")) (EVar "r")) (arm (PList) () (EApp (EApp (EVar "mkScope") (EFieldAccess (EVar "r") "prDigest")) (EFieldAccess (EVar "r") "prRows"))) (arm (PVar "found") () (EApp (EApp (EVar "mkScope") (EApp (EVar "combineDigests") (EBinOp "::" (EFieldAccess (EVar "r") "prDigest") (EApp (EApp (EMethodRef "map") (EVar "depDigest")) (EVar "found"))))) (EBinOp "++" (EFieldAccess (EVar "r") "prRows") (EApp (EApp (EDictApp "flatMap") (EVar "depRows")) (EVar "found")))))))
(DTypeSig false "depDigest" (TyFun (TyTuple (TyCon "String") (TyCon "ProjectRoot")) (TyCon "String")))
(DFunDef false "depDigest" ((PTuple (PVar "name") (PVar "d"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "prDigest"))) (ELit (LString ""))))
(DTypeSig false "depRows" (TyFun (TyTuple (TyCon "String") (TyCon "ProjectRoot")) (TyApp (TyCon "List") (TyCon "IndexRow"))))
(DFunDef false "depRows" ((PTuple (PVar "name") (PVar "d"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ERecordUpdate (EVar "row") ((fa "ixrModule" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EFieldAccess (EVar "row") "ixrModule"))) (ELit (LString "")))))))) (EFieldAccess (EVar "d") "prRows")))
(DTypeSig false "ownerRootOf" (TyFun (TyApp (TyCon "List") (TyCon "ProjectRoot")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ownerRootOf" ((PVar "roots") (PVar "path")) (ELetGroup ((lgb "go" (clause ((PVar "best") (PList)) (EVar "best")) (clause ((PVar "best") (PCons (PVar "r") (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EFieldAccess (EVar "r") "prRoot")) (EApp (EVar "stringLength") (EVar "best"))) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "prRoot"))) (ELit (LString "/")))) (EVar "path"))) (EApp (EApp (EVar "go") (EFieldAccess (EVar "r") "prRoot")) (EVar "rest")) (EApp (EApp (EVar "go") (EVar "best")) (EVar "rest")))))) (EApp (EApp (EVar "go") (ELit (LString ""))) (EVar "roots"))))
(DTypeSig false "scopeDigestOf" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "Scope") (TyCon "String"))))
(DFunDef false "scopeDigestOf" ((PVar "ix") (PVar "scope")) (EBlock (DoLet false false (PVar "s") (EApp (EApp (EVar "scopeOf") (EVar "ix")) (EVar "scope"))) (DoExpr (EFieldAccess (EVar "s") "ixsDigest"))))
(DData Private "Query" () ((variant "QNamed" (ConPos (TyCon "Scope") (TyCon "Ns") (TyCon "String"))) (variant "QScope" (ConPos (TyCon "Scope"))) (variant "QKnows" (ConPos (TyCon "String"))) (variant "QValueModule" (ConPos (TyCon "String"))) (variant "QLocalMod" (ConPos (TyCon "String"))) (variant "QWord" (ConPos (TyCon "Scope") (TyCon "String"))) (variant "QModule" (ConPos (TyCon "Scope") (TyCon "String"))) (variant "QOwner" (ConPos (TyCon "String")))) ())
(DData Private "Reply" () ((variant "ARows" (ConPos (TyApp (TyCon "List") (TyCon "IndexRow")))) (variant "AYes" (ConPos (TyCon "Bool"))) (variant "AText" (ConPos (TyCon "String")))) ())
(DTypeSig false "answerOf" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "Query") (TyCon "Reply"))))
(DFunDef false "answerOf" ((PVar "ix") (PCon "QNamed" (PVar "scope") (PVar "ns") (PVar "name"))) (EApp (EVar "ARows") (EApp (EApp (EApp (EVar "scopeNamed") (EApp (EApp (EVar "scopeOf") (EVar "ix")) (EVar "scope"))) (EVar "ns")) (EVar "name"))))
(DFunDef false "answerOf" ((PVar "ix") (PCon "QScope" (PVar "scope"))) (EBlock (DoLet false false (PVar "s") (EApp (EApp (EVar "scopeOf") (EVar "ix")) (EVar "scope"))) (DoExpr (EApp (EVar "ARows") (EFieldAccess (EVar "s") "ixsRows")))))
(DFunDef false "answerOf" ((PVar "ix") (PCon "QKnows" (PVar "modId"))) (EBlock (DoLet false false (PVar "inModule") (ELam ((PVar "r")) (EBinOp "==" (EFieldAccess (EVar "r") "ixrModule") (EVar "modId")))) (DoLet false false (PVar "proj") (EApp (EApp (EVar "scopeOf") (EVar "ix")) (EVar "ProjectScope"))) (DoLet false false (PVar "std") (EApp (EApp (EVar "scopeOf") (EVar "ix")) (EVar "StdlibScope"))) (DoExpr (EApp (EVar "AYes") (EBinOp "||" (EApp (EApp (EVar "anyList") (EVar "inModule")) (EFieldAccess (EVar "proj") "ixsRows")) (EApp (EApp (EVar "anyList") (EVar "inModule")) (EFieldAccess (EVar "std") "ixsRows")))))))
(DFunDef false "answerOf" ((PVar "ix") (PCon "QValueModule" (PVar "modId"))) (EBlock (DoLet false false (PVar "std") (EApp (EApp (EVar "scopeOf") (EVar "ix")) (EVar "StdlibScope"))) (DoExpr (EApp (EVar "AYes") (EApp (EApp (EDictApp "elem") (EVar "modId")) (EFieldAccess (EVar "std") "ixsModules"))))))
(DFunDef false "answerOf" ((PVar "ix") (PCon "QLocalMod" (PVar "modId"))) (EApp (EVar "AYes") (EBinOp "==" (EApp (EApp (EVar "localModState") (EVar "ix")) (EVar "modId")) (EApp (EVar "Some") (EVar "True")))))
(DFunDef false "answerOf" ((PVar "ix") (PCon "QWord" (PVar "scope") (PVar "word"))) (EApp (EVar "AYes") (EApp (EApp (EVar "has") (EVar "word")) (EApp (EVar "scopeWords") (EApp (EApp (EVar "scopeOf") (EVar "ix")) (EVar "scope"))))))
(DFunDef false "answerOf" ((PVar "ix") (PCon "QModule" (PVar "scope") (PVar "path"))) (EApp (EVar "AYes") (EApp (EApp (EVar "has") (EVar "path")) (EApp (EVar "scopeModulePaths") (EApp (EApp (EVar "scopeOf") (EVar "ix")) (EVar "scope"))))))
(DFunDef false "answerOf" ((PCon "ProjectIndex" PWild PWild (PVar "roots") PWild PWild) (PCon "QOwner" (PVar "path"))) (EApp (EVar "AText") (EApp (EApp (EVar "ownerRootOf") (EVar "roots")) (EVar "path"))))
(DTypeSig false "localModState" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Bool")))))
(DFunDef false "localModState" ((PCon "ProjectIndex" PWild PWild PWild (PVar "states") PWild) (PVar "modId")) (EApp (EApp (EVar "lookup") (EVar "modId")) (EVar "states")))
(DTypeSig false "answerDigest" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "Query") (TyFun (TyCon "Reply") (TyCon "String")))))
(DFunDef false "answerDigest" ((PVar "ix") (PCon "QScope" (PVar "scope")) PWild) (EApp (EApp (EVar "scopeDigestOf") (EVar "ix")) (EVar "scope")))
(DFunDef false "answerDigest" ((PVar "ix") (PCon "QLocalMod" (PVar "modId")) PWild) (EMatch (EApp (EApp (EVar "localModState") (EVar "ix")) (EVar "modId")) (arm (PCon "Some" (PCon "True")) () (ELit (LString "t"))) (arm (PCon "Some" (PCon "False")) () (ELit (LString "f"))) (arm (PCon "None") () (ELit (LString "?")))))
(DFunDef false "answerDigest" (PWild PWild (PCon "ARows" (PVar "rows"))) (EApp (EVar "rowsDigest") (EVar "rows")))
(DFunDef false "answerDigest" (PWild PWild (PCon "AYes" (PVar "yes"))) (EIf (EVar "yes") (ELit (LString "t")) (ELit (LString "f"))))
(DFunDef false "answerDigest" (PWild PWild (PCon "AText" (PVar "text"))) (EVar "text"))
(DTypeSig false "queryKey" (TyFun (TyCon "Query") (TyCon "String")))
(DFunDef false "queryKey" ((PCon "QNamed" (PVar "scope") (PVar "ns") (PVar "name"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "n")) (EApp (EVar "$core.display") (EApp (EVar "scopeTag") (EVar "scope")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "nsTag") (EVar "ns")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DFunDef false "queryKey" ((PCon "QScope" (PVar "scope"))) (EBinOp "++" (EBinOp "++" (ELit (LString "a")) (EApp (EVar "$core.display") (EApp (EVar "scopeTag") (EVar "scope")))) (ELit (LString ""))))
(DFunDef false "queryKey" ((PCon "QKnows" (PVar "modId"))) (EBinOp "++" (EBinOp "++" (ELit (LString "k:")) (EApp (EVar "$core.display") (EVar "modId"))) (ELit (LString ""))))
(DFunDef false "queryKey" ((PCon "QValueModule" (PVar "modId"))) (EBinOp "++" (EBinOp "++" (ELit (LString "m:")) (EApp (EVar "$core.display") (EVar "modId"))) (ELit (LString ""))))
(DFunDef false "queryKey" ((PCon "QLocalMod" (PVar "modId"))) (EBinOp "++" (EBinOp "++" (ELit (LString "l:")) (EApp (EVar "$core.display") (EVar "modId"))) (ELit (LString ""))))
(DFunDef false "queryKey" ((PCon "QWord" (PVar "scope") (PVar "word"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "w")) (EApp (EVar "$core.display") (EApp (EVar "scopeTag") (EVar "scope")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString ""))))
(DFunDef false "queryKey" ((PCon "QModule" (PVar "scope") (PVar "path"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "p")) (EApp (EVar "$core.display") (EApp (EVar "scopeTag") (EVar "scope")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))))
(DFunDef false "queryKey" ((PCon "QOwner" (PVar "path"))) (EBinOp "++" (EBinOp "++" (ELit (LString "o:")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))))
(DTypeSig false "scopeTag" (TyFun (TyCon "Scope") (TyCon "String")))
(DFunDef false "scopeTag" ((PCon "ProjectScope")) (ELit (LString "p")))
(DFunDef false "scopeTag" ((PCon "StdlibScope")) (ELit (LString "s")))
(DFunDef false "scopeTag" ((PCon "RootScope" PWild)) (ELit (LString "r")))
(DTypeSig false "nsTag" (TyFun (TyCon "Ns") (TyCon "String")))
(DFunDef false "nsTag" ((PCon "NsValue")) (ELit (LString "v")))
(DFunDef false "nsTag" ((PCon "NsType")) (ELit (LString "t")))
(DTypeSig false "readQuery" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Query")))))
(DFunDef false "readQuery" ((PVar "root") (PVar "key")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "key"))) (DoLet false false (PVar "tag") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "key"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "tag") (ELit (LString "n"))) (EBinOp ">=" (EVar "n") (ELit (LInt 4)))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 3))) (ELit (LInt 4))) (EVar "key")) (ELit (LString ":")))) (EMatch (ETuple (EApp (EApp (EVar "scopeOfTag") (EVar "root")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (ELit (LInt 2))) (EVar "key"))) (EApp (EVar "nsOfTag") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (ELit (LInt 3))) (EVar "key")))) (arm (PTuple (PCon "Some" (PVar "scope")) (PCon "Some" (PVar "ns"))) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "QNamed") (EVar "scope")) (EVar "ns")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 4))) (EVar "n")) (EVar "key"))))) (arm PWild () (EVar "None"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "tag") (ELit (LString "a"))) (EBinOp "==" (EVar "n") (ELit (LInt 2)))) (EApp (EApp (EMethodRef "map") (EVar "QScope")) (EApp (EApp (EVar "scopeOfTag") (EVar "root")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (ELit (LInt 2))) (EVar "key")))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "tag") (ELit (LString "k"))) (EBinOp ">=" (EVar "n") (ELit (LInt 2)))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (ELit (LInt 2))) (EVar "key")) (ELit (LString ":")))) (EApp (EVar "Some") (EApp (EVar "QKnows") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EVar "n")) (EVar "key")))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "tag") (ELit (LString "m"))) (EBinOp ">=" (EVar "n") (ELit (LInt 2)))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (ELit (LInt 2))) (EVar "key")) (ELit (LString ":")))) (EApp (EVar "Some") (EApp (EVar "QValueModule") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EVar "n")) (EVar "key")))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "tag") (ELit (LString "l"))) (EBinOp ">=" (EVar "n") (ELit (LInt 2)))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (ELit (LInt 2))) (EVar "key")) (ELit (LString ":")))) (EApp (EVar "Some") (EApp (EVar "QLocalMod") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EVar "n")) (EVar "key")))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "tag") (ELit (LString "w"))) (EBinOp ">=" (EVar "n") (ELit (LInt 3)))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (ELit (LInt 3))) (EVar "key")) (ELit (LString ":")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "scope")) (EApp (EApp (EVar "QWord") (EVar "scope")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 3))) (EVar "n")) (EVar "key"))))) (EApp (EApp (EVar "scopeOfTag") (EVar "root")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (ELit (LInt 2))) (EVar "key")))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "tag") (ELit (LString "p"))) (EBinOp ">=" (EVar "n") (ELit (LInt 3)))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (ELit (LInt 3))) (EVar "key")) (ELit (LString ":")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "scope")) (EApp (EApp (EVar "QModule") (EVar "scope")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 3))) (EVar "n")) (EVar "key"))))) (EApp (EApp (EVar "scopeOfTag") (EVar "root")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (ELit (LInt 2))) (EVar "key")))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "tag") (ELit (LString "o"))) (EBinOp ">=" (EVar "n") (ELit (LInt 2)))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (ELit (LInt 2))) (EVar "key")) (ELit (LString ":")))) (EApp (EVar "Some") (EApp (EVar "QOwner") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EVar "n")) (EVar "key")))) (EVar "None"))))))))))))
(DTypeSig false "scopeOfTag" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Scope")))))
(DFunDef false "scopeOfTag" ((PVar "root") (PVar "t")) (EIf (EBinOp "==" (EVar "t") (ELit (LString "p"))) (EApp (EVar "Some") (EVar "ProjectScope")) (EIf (EBinOp "==" (EVar "t") (ELit (LString "s"))) (EApp (EVar "Some") (EVar "StdlibScope")) (EIf (EBinOp "==" (EVar "t") (ELit (LString "r"))) (EApp (EVar "Some") (EApp (EVar "RootScope") (EVar "root"))) (EVar "None")))))
(DTypeSig false "nsOfTag" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Ns"))))
(DFunDef false "nsOfTag" ((PVar "t")) (EIf (EBinOp "==" (EVar "t") (ELit (LString "v"))) (EApp (EVar "Some") (EVar "NsValue")) (EIf (EBinOp "==" (EVar "t") (ELit (LString "t"))) (EApp (EVar "Some") (EVar "NsType")) (EVar "None"))))
(DTypeSig false "scopesOf" (TyFun (TyCon "Query") (TyApp (TyCon "List") (TyCon "Scope"))))
(DFunDef false "scopesOf" ((PCon "QNamed" (PVar "scope") PWild PWild)) (EListLit (EVar "scope")))
(DFunDef false "scopesOf" ((PCon "QScope" PWild)) (EListLit))
(DFunDef false "scopesOf" ((PCon "QKnows" PWild)) (EListLit (EVar "ProjectScope") (EVar "StdlibScope")))
(DFunDef false "scopesOf" ((PCon "QValueModule" PWild)) (EListLit (EVar "StdlibScope")))
(DFunDef false "scopesOf" ((PCon "QLocalMod" PWild)) (EListLit))
(DFunDef false "scopesOf" ((PCon "QWord" (PVar "scope") PWild)) (EListLit (EVar "scope")))
(DFunDef false "scopesOf" ((PCon "QModule" (PVar "scope") PWild)) (EListLit (EVar "scope")))
(DFunDef false "scopesOf" ((PCon "QOwner" PWild)) (EListLit))
(DTypeSig false "asked" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "Query") (TyCon "Reply"))))
(DFunDef false "asked" ((PVar "ix") (PVar "q")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "answerOf") (EVar "ix")) (EVar "q"))) (DoLet false false PWild (EMatch (EVar "ix") (arm (PCon "ProjectIndex" PWild PWild PWild PWild (PCon "Some" (PVar "log"))) () (EApp (EApp (EApp (EApp (EVar "logAnswer") (EVar "log")) (EVar "ix")) (EVar "q")) (EVar "a"))) (arm (PCon "ProjectIndex" PWild PWild PWild PWild (PCon "None")) () (ELit LUnit)))) (DoExpr (EVar "a"))))
(DTypeSig false "logAnswer" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "Query") (TyFun (TyCon "Reply") (TyCon "Unit"))))))
(DFunDef false "logAnswer" ((PVar "log") (PVar "ix") (PVar "q") (PVar "a")) (EIf (EApp (EApp (EVar "subsumed") (EVar "log")) (EVar "q")) (ELit LUnit) (EApp (EApp (EApp (EVar "insertInPlace") (EApp (EVar "queryKey") (EVar "q"))) (EApp (EApp (EApp (EVar "answerDigest") (EVar "ix")) (EVar "q")) (EVar "a"))) (EVar "log"))))
(DTypeSig false "subsumed" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyCon "Query") (TyCon "Bool"))))
(DFunDef false "subsumed" ((PVar "log") (PVar "q")) (EMatch (EApp (EVar "scopesOf") (EVar "q")) (arm (PList) () (EVar "False")) (arm (PVar "scopes") () (EApp (EApp (EVar "allList") (ELam ((PVar "s")) (EApp (EApp (EVar "has") (EApp (EVar "queryKey") (EApp (EVar "QScope") (EVar "s")))) (EVar "log")))) (EVar "scopes")))))
(DTypeSig false "rowsAsked" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "Query") (TyApp (TyCon "List") (TyCon "IndexRow")))))
(DFunDef false "rowsAsked" ((PVar "ix") (PVar "q")) (EMatch (EApp (EApp (EVar "asked") (EVar "ix")) (EVar "q")) (arm (PCon "ARows" (PVar "rows")) () (EVar "rows")) (arm PWild () (EListLit))))
(DTypeSig false "yesAsked" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "Query") (TyCon "Bool"))))
(DFunDef false "yesAsked" ((PVar "ix") (PVar "q")) (EMatch (EApp (EApp (EVar "asked") (EVar "ix")) (EVar "q")) (arm (PCon "AYes" (PVar "yes")) () (EVar "yes")) (arm PWild () (EVar "False"))))
(DTypeSig false "textAsked" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "Query") (TyCon "String"))))
(DFunDef false "textAsked" ((PVar "ix") (PVar "q")) (EMatch (EApp (EApp (EVar "asked") (EVar "ix")) (EVar "q")) (arm (PCon "AText" (PVar "text")) () (EVar "text")) (arm PWild () (ELit (LString "")))))
(DTypeSig true "recording" (TyFun (TyCon "ProjectIndex") (TyCon "ProjectIndex")))
(DFunDef false "recording" ((PCon "ProjectIndex" (PVar "std") (PVar "proj") (PVar "roots") (PVar "locals") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "ProjectIndex") (EVar "std")) (EVar "proj")) (EVar "roots")) (EVar "locals")) (EApp (EVar "Some") (EApp (EVar "new") (ELit LUnit)))))
(DData Public "Answer" () ((variant "Answer" (ConNamed (field "ansQuestion" (TyCon "String")) (field "ansDigest" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "Answer")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Answer" ((rf "ansQuestion" (PVar "$der$a0")) (rf "ansDigest" (PVar "$der$a1"))) false) (PRec "Answer" ((rf "ansQuestion" (PVar "$der$b0")) (rf "ansDigest" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "Answer")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Answer" ((rf "ansQuestion" (PVar "$der$a0")) (rf "ansDigest" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Answer {")) (ELit (LString " ansQuestion = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", ansDigest = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DTypeSig true "recordedAnswers" (TyFun (TyCon "ProjectIndex") (TyApp (TyCon "List") (TyCon "Answer"))))
(DFunDef false "recordedAnswers" ((PCon "ProjectIndex" PWild PWild PWild PWild (PCon "None"))) (EListLit))
(DFunDef false "recordedAnswers" ((PCon "ProjectIndex" PWild PWild PWild PWild (PCon "Some" (PVar "log")))) (EApp (EApp (EVar "sortBy") (ELam ((PVar "x") (PVar "y")) (EApp (EApp (EVar "stringCompare") (EFieldAccess (EVar "x") "ansQuestion")) (EFieldAccess (EVar "y") "ansQuestion")))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "key") (PVar "digest"))) (ERecordCreate "Answer" ((fa "ansQuestion" (EVar "key")) (fa "ansDigest" (EVar "digest")))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "kv")) (EApp (EVar "not") (EApp (EApp (EVar "keyCovered") (EVar "log")) (EApp (EVar "fst") (EVar "kv")))))) (EApp (EVar "entries") (EVar "log"))))))
(DTypeSig false "keyCovered" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "keyCovered" ((PVar "log") (PVar "key")) (EMatch (EApp (EApp (EVar "readQuery") (ELit (LString ""))) (EVar "key")) (arm (PCon "Some" (PVar "q")) () (EApp (EApp (EVar "subsumed") (EVar "log")) (EVar "q"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "answersHold" (TyFun (TyCon "ProjectIndex") (TyFun (TyApp (TyCon "List") (TyCon "Answer")) (TyCon "Bool"))))
(DFunDef false "answersHold" ((PVar "ix") (PVar "recorded")) (EMatch (EApp (EVar "unique") (EApp (EApp (EMethodRef "map") (EVar "ansDigestOf")) (EApp (EApp (EVar "filterList") (EVar "isOwnerAnswer")) (EVar "recorded")))) (arm (PList) () (EApp (EApp (EVar "allList") (EApp (EApp (EVar "answerHolds") (EVar "ix")) (ELit (LString "")))) (EVar "recorded"))) (arm (PList (PVar "root")) () (EApp (EApp (EVar "allList") (EApp (EApp (EVar "answerHolds") (EVar "ix")) (EVar "root"))) (EVar "recorded"))) (arm PWild () (EVar "False"))))
(DTypeSig false "isOwnerAnswer" (TyFun (TyCon "Answer") (TyCon "Bool")))
(DFunDef false "isOwnerAnswer" ((PVar "a")) (EApp (EApp (EVar "startsWith") (ELit (LString "o:"))) (EFieldAccess (EVar "a") "ansQuestion")))
(DTypeSig false "ansDigestOf" (TyFun (TyCon "Answer") (TyCon "String")))
(DFunDef false "ansDigestOf" ((PVar "a")) (EFieldAccess (EVar "a") "ansDigest"))
(DTypeSig false "answerHolds" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "String") (TyFun (TyCon "Answer") (TyCon "Bool")))))
(DFunDef false "answerHolds" ((PVar "ix") (PVar "root") (PVar "a")) (EMatch (EApp (EApp (EVar "readQuery") (EVar "root")) (EFieldAccess (EVar "a") "ansQuestion")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "q")) () (EBinOp "==" (EApp (EApp (EApp (EVar "answerDigest") (EVar "ix")) (EVar "q")) (EApp (EApp (EVar "asked") (EVar "ix")) (EVar "q"))) (EFieldAccess (EVar "a") "ansDigest")))))
(DTypeSig true "rowsNamed" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "IndexRow"))))))
(DFunDef false "rowsNamed" ((PVar "ix") (PVar "ns") (PVar "name")) (EBinOp "++" (EApp (EApp (EVar "rowsAsked") (EVar "ix")) (EApp (EApp (EApp (EVar "QNamed") (EVar "ProjectScope")) (EVar "ns")) (EVar "name"))) (EApp (EApp (EVar "rowsAsked") (EVar "ix")) (EApp (EApp (EApp (EVar "QNamed") (EVar "StdlibScope")) (EVar "ns")) (EVar "name")))))
(DTypeSig true "stdlibRowsNamed" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "IndexRow"))))))
(DFunDef false "stdlibRowsNamed" ((PVar "ix") (PVar "ns") (PVar "name")) (EApp (EApp (EVar "rowsAsked") (EVar "ix")) (EApp (EApp (EApp (EVar "QNamed") (EVar "StdlibScope")) (EVar "ns")) (EVar "name"))))
(DTypeSig true "projectRowsNamed" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "IndexRow"))))))
(DFunDef false "projectRowsNamed" ((PVar "ix") (PVar "ns") (PVar "name")) (EApp (EApp (EVar "rowsAsked") (EVar "ix")) (EApp (EApp (EApp (EVar "QNamed") (EVar "ProjectScope")) (EVar "ns")) (EVar "name"))))
(DTypeSig true "rowsIn" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "String") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "IndexRow")))))))
(DFunDef false "rowsIn" ((PVar "ix") (PVar "modId") (PVar "ns") (PVar "name")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EBinOp "==" (EFieldAccess (EVar "r") "ixrModule") (EVar "modId")))) (EApp (EApp (EApp (EVar "rowsNamed") (EVar "ix")) (EVar "ns")) (EVar "name"))))
(DTypeSig true "stdlibRows" (TyFun (TyCon "ProjectIndex") (TyApp (TyCon "List") (TyCon "IndexRow"))))
(DFunDef false "stdlibRows" ((PVar "ix")) (EApp (EApp (EVar "rowsAsked") (EVar "ix")) (EApp (EVar "QScope") (EVar "StdlibScope"))))
(DTypeSig true "projectRows" (TyFun (TyCon "ProjectIndex") (TyApp (TyCon "List") (TyCon "IndexRow"))))
(DFunDef false "projectRows" ((PVar "ix")) (EApp (EApp (EVar "rowsAsked") (EVar "ix")) (EApp (EVar "QScope") (EVar "ProjectScope"))))
(DTypeSig true "stdlibValueNames" (TyFun (TyCon "ProjectIndex") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "stdlibValueNames" ((PVar "ix")) (EBlock (DoLet false false PWild (EApp (EApp (EVar "asked") (EVar "ix")) (EApp (EVar "QScope") (EVar "StdlibScope")))) (DoLet false false (PVar "std") (EApp (EApp (EVar "scopeOf") (EVar "ix")) (EVar "StdlibScope"))) (DoExpr (EFieldAccess (EVar "std") "ixsNames"))))
(DTypeSig true "stdlibHasValueModule" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "stdlibHasValueModule" ((PVar "ix") (PVar "modId")) (EApp (EApp (EVar "yesAsked") (EVar "ix")) (EApp (EVar "QValueModule") (EVar "modId"))))
(DTypeSig true "indexKnowsModule" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "indexKnowsModule" ((PVar "ix") (PVar "modId")) (EApp (EApp (EVar "yesAsked") (EVar "ix")) (EApp (EVar "QKnows") (EVar "modId"))))
(DData Abstract "FileRoot" () ((variant "FileRoot" (ConPos (TyCon "String")))) ())
(DTypeSig true "fileRootOf" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "String") (TyCon "FileRoot"))))
(DFunDef false "fileRootOf" ((PVar "ix") (PVar "path")) (EApp (EVar "FileRoot") (EApp (EApp (EVar "textAsked") (EVar "ix")) (EApp (EVar "QOwner") (EVar "path")))))
(DTypeSig true "rootRowsNamed" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "FileRoot") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "IndexRow")))))))
(DFunDef false "rootRowsNamed" ((PVar "ix") (PCon "FileRoot" (PVar "root")) (PVar "ns") (PVar "name")) (EBinOp "++" (EApp (EApp (EVar "rowsAsked") (EVar "ix")) (EApp (EApp (EApp (EVar "QNamed") (EApp (EVar "RootScope") (EVar "root"))) (EVar "ns")) (EVar "name"))) (EApp (EApp (EVar "rowsAsked") (EVar "ix")) (EApp (EApp (EApp (EVar "QNamed") (EVar "StdlibScope")) (EVar "ns")) (EVar "name")))))
(DTypeSig true "rootKnowsWord" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "FileRoot") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "rootKnowsWord" ((PVar "ix") (PCon "FileRoot" (PVar "root")) (PVar "word")) (EBinOp "||" (EApp (EApp (EVar "yesAsked") (EVar "ix")) (EApp (EApp (EVar "QWord") (EApp (EVar "RootScope") (EVar "root"))) (EVar "word"))) (EApp (EApp (EVar "yesAsked") (EVar "ix")) (EApp (EApp (EVar "QWord") (EVar "StdlibScope")) (EVar "word")))))
(DTypeSig true "rootModuleRowsNamed" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "IndexRow")) (TyApp (TyCon "List") (TyCon "IndexRow")))))))))
(DFunDef false "rootModuleRowsNamed" ((PVar "ix") (PVar "file") (PVar "path") (PVar "name")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "textAsked") (EVar "ix")) (EApp (EVar "QOwner") (EVar "file")))) (DoLet false false (PVar "scope") (EApp (EVar "RootScope") (EVar "root"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EApp (EVar "dirname") (EVar "file")) (EVar "root")) (EApp (EVar "not") (EApp (EApp (EVar "yesAsked") (EVar "ix")) (EApp (EApp (EVar "QModule") (EVar "StdlibScope")) (EVar "path"))))) (EApp (EApp (EVar "yesAsked") (EVar "ix")) (EApp (EApp (EVar "QModule") (EVar "scope")) (EVar "path")))) (EApp (EVar "not") (EApp (EApp (EVar "yesAsked") (EVar "ix")) (EApp (EApp (EVar "QModule") (EVar "scope")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))))) (EApp (EVar "Some") (EApp (EApp (EVar "partition") (ELam ((PVar "r")) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "r") "ixrModule") (EVar "path")) (EApp (EApp (EVar "endsWith") (EBinOp "++" (EBinOp "++" (ELit (LString ".")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "")))) (EFieldAccess (EVar "r") "ixrModule"))))) (EBinOp "++" (EApp (EApp (EVar "rowsAsked") (EVar "ix")) (EApp (EApp (EApp (EVar "QNamed") (EVar "scope")) (EVar "NsValue")) (EVar "name"))) (EApp (EApp (EVar "rowsAsked") (EVar "ix")) (EApp (EApp (EApp (EVar "QNamed") (EVar "scope")) (EVar "NsType")) (EVar "name")))))) (EVar "None")))))
(DTypeSig true "withLocalModStates" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Bool"))) (TyFun (TyCon "ProjectIndex") (TyCon "ProjectIndex"))))
(DFunDef false "withLocalModStates" ((PVar "states") (PCon "ProjectIndex" (PVar "std") (PVar "proj") (PVar "roots") PWild (PVar "log"))) (EApp (EApp (EApp (EApp (EApp (EVar "ProjectIndex") (EVar "std")) (EVar "proj")) (EVar "roots")) (EVar "states")) (EVar "log")))
(DTypeSig true "localModAsked" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "localModAsked" ((PVar "ix") (PVar "modId")) (EApp (EApp (EVar "yesAsked") (EVar "ix")) (EApp (EVar "QLocalMod") (EVar "modId"))))
(DTypeSig true "localModOfKey" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "localModOfKey" ((PVar "key")) (EMatch (EApp (EApp (EVar "readQuery") (ELit (LString ""))) (EVar "key")) (arm (PCon "Some" (PCon "QLocalMod" (PVar "modId"))) () (EApp (EVar "Some") (EVar "modId"))) (arm PWild () (EVar "None"))))
