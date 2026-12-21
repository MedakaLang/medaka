# META
source_lines=1273
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/agent_symbols.mdk — symbol search and navigation over one snapshot
-- of a project's sources, for tools that answer an agent.
--
-- A `Snapshot` is the text of every file of a project and of the library it reads,
-- with the index `tools/refindex.mdk` builds from one parse of each.  Its id is a
-- digest of those texts, so equal sources give equal ids, in any process.
--
-- Which declaration a name means is the index's answer and never this module's.  Two
-- things are added to it here, both from the lexer's tokens:
--   * a position is matched to a use by its token, so text in a comment or a string is
--     never a symbol;
--   * a use the parse gives no position for (a constructor in a pattern, a constraint
--     head, a field label: `LooseUse`) is placed when its declaration holds exactly as
--     many unaccounted tokens of that name as it has such uses, all of one binder.
--     Otherwise it is reported as unplaced.
--
-- A record field is chosen by its record's type, which the index does not have.  A
-- field use answers with every field of that name whose module the file reaches
-- through its imports, and is a certain answer only when there is one.

import array.{get as arrayAt}
import driver.loader.{
  DerivedProject(..),
  canonicalPathId,
  deriveProject,
  moduleFileOf,
  projectDirOf,
  readDeps,
  rekeyImports,
}
import frontend.ast.{Decl(..), Loc(..)}
import frontend.lexer.{Token(..), tokenizeWithOffsetPairs}
import frontend.parser.{parseWithPositionsOpt}
import hash_map.{HashMap, get as hmGet, insertInPlace as hmSet, new as hmNew}
import list.{findMap, head, indexed, reverse, sort, sortOn, take, unique}
import string.{
  contains, endsWith, join, lines as textLines, split, startsWith, toLower, trim
}
import support.char.{isIdentChar}
import support.path.{canonicalOrSelf, dirOf}
import support.source_index.{
  SourceIndex,
  indexSource,
  offsetToSourcePosition,
  sourcePositionToOffset,
  utf16PositionToOffset,
}
import tools.doc.{docsAbove}
import tools.packed_index.{
  PackedIndex, bindersAtToken, defsOf, importSitesOf, looseUsesNamed,
  looseUsesOf, occurrenceStarts, pack, usesOf
}
import tools.refindex.{
  DeclForm(..),
  Declared(..),
  ImplSite(..),
  LooseUse(..),
  RefIndex(..),
  SymbolSources(..),
  buildSymbolIndex,
  enumerateWithin,
  mkKey,
  nsCtor,
  nsEffect,
  nsField,
  nsMethod,
  nsTy,
}

-- ── snapshots ────────────────────────────────────────────────────────────────

-- One file: its text, its module id, and whether it belongs to the library.
public export data Source = Source {
  scPath : String,
  scModule : String,
  scText : String,
  scLibrary : Bool,
}

-- [snRoot] is the project directory as the caller spelled it.  [snUnparsed] are the
-- project files that hold no indexed declaration because they do not parse or cannot
-- be read.  [snOthers] are the directories below [snRoot] that are projects of their
-- own.  [snWhole] is False when the directory walk stopped at its limit.  The last
-- three keep one file each, the last one asked about.
export data Snapshot = Snapshot {
  snId : String,
  snRoot : String,
  snIndex : PackedIndex,
  snImpls : List ImplSite,
  snImports : HashMap String (List String),
  snSources : HashMap String Source,
  snByReal : HashMap String String,
  snSymbols : Array Symbol,
  snByKey : HashMap String (List Symbol),
  snUnparsed : List String,
  snOthers : List String,
  snWhole : Bool,
  snLines : Recent (Array String),
  snTokens : Recent (List Tok),
  snChars : Recent Text,
}

-- A value made from the text of one file, with the file's path.
type Recent a = Ref (Option (String, a))

recall : Snapshot -> Recent a -> (String -> a) -> String -> a
recall snap recent make path = match !recent
  Some (held, value) if held == path => value
  _ =>
    let value = make (textOf snap path)
    recent := Some (path, value)
    value

export
snapshotId : Snapshot -> String
snapshotId snap = snap.snId

export
snapshotRoot : Snapshot -> String
snapshotRoot snap = snap.snRoot

-- What the snapshot does not cover.
public export data Coverage = Coverage {
  cvUnparsed : List String,
  cvOthers : List String,
  cvWhole : Bool,
}

export
coverageOf : Snapshot -> Coverage
coverageOf snap = Coverage {
  cvUnparsed = snap.snUnparsed,
  cvOthers = snap.snOthers,
  cvWhole = snap.snWhole,
}

public export data Site = Site String Loc

public export data SymbolKind =
  | KindValue
  | KindType
  | KindInterface
  | KindConstructor
  | KindField
  | KindMethod
  | KindEffect
  deriving (Eq)

export
kindName : SymbolKind -> String
kindName KindValue = "value"
kindName KindType = "type"
kindName KindInterface = "interface"
kindName KindConstructor = "constructor"
kindName KindField = "field"
kindName KindMethod = "method"
kindName KindEffect = "effect"

-- One declared name.  [syFirst] and [syLast] are the lines of the declaration that
-- states its type: a value's signature when it has one.  [sySite] is approximate
-- while [syExact] is False; `definitionSite` places it.  [syRows] are the lines of each
-- of its declarations in that file: a signature and clauses, last first.
public export data Symbol = Symbol {
  syOrdinal : Int,
  syKey : String,
  syKind : SymbolKind,
  syName : String,
  syModule : String,
  syOwner : Option String,
  sySite : Site,
  syExact : Bool,
  syPublic : Bool,
  syLibrary : Bool,
  syFirst : Int,
  syLast : Int,
  syRows : List (Int, Int),
}

-- The snapshots a server keeps, newest first.
export type Session = Ref (List Snapshot)

export
newSession : Unit -> Session
newSession () = Ref []

keptSnapshots : Int
keptSnapshots = 2

-- The directory entries one project walk may visit.  It ends the walk of a directory
-- that is no project, such as a home directory holding one loose file.
walkLimit : Int
walkLimit = 100000

-- The snapshot of the project the file or directory [path] is in, over the library at
-- [stdlibDir], as its files are now.  The session's own snapshot answers when no file
-- changed.
export
openSnapshot : Session -> String -> String -> <IO> Snapshot
openSnapshot session stdlibDir path =
  snapshotOf session stdlibDir (rootOf stdlibDir path)

rootOf : String -> String -> <IO> String
rootOf stdlibDir path =
  let entry = match listDir path
    Ok _ => "\{path}/main.mdk"
    Err _ => path
  projectDirOf (deriveProject stdlibDir entry)

snapshotOf : Session -> String -> String -> <IO> Snapshot
snapshotOf session stdlibDir root =
  let files = gatherFiles stdlibDir root
  let id = digestOf root files
  match find (s => s.snId == id && s.snRoot == root) !session
    Some snap =>
      session := snap :: filter (s => s.snId /= id) !session
      snap
    None =>
      -- The snapshot being replaced is let go first, so the two are never both held.
      session :=
        take (keptSnapshots - 1) (filter (s => s.snRoot /= root) !session)
      let snap = buildSnapshot stdlibDir root id files
      session := snap :: !session
      snap

-- A package of the load: its directory and the dependencies its manifest names.
data Package = Package { pkRoot : String, pkDeps : List (String, String) }

-- A file with its real path, the package it is in, and its text when it is readable.
data Gathered = Gathered {
  gaPath : String,
  gaReal : String,
  gaPackage : Package,
  gaLibrary : Bool,
  gaText : Option String,
}

data Files = Files {
  flRows : List Gathered,
  flOthers : List String,
  flWhole : Bool,
  flDeps : List (String, String),
}

gatherFiles : String -> String -> <IO> Files
gatherFiles stdlibDir root =
  let own = Package { pkRoot = root, pkDeps = readDeps root }
  let deps = dependencyPackages [canonicalOrSelf root] own.pkDeps
  let library = Package { pkRoot = stdlibDir, pkDeps = [] }
  let seen = hmNew ()
  let whole = Ref True
  let others = Ref []
  let isDependency =
    dir =>
      let real = canonicalOrSelf dir
      any (p => canonicalOrSelf p.pkRoot == real) deps
  -- The imports of another project are read from its own directory, so its files
  -- would be indexed wrongly from here.
  let isOther =
    dir =>
      if fileExists "\{dir}/medaka.toml" && not (isDependency dir) then
        others := dir :: !others
        True
      else
        False
  let project = filesOf seen whole isOther False own
  let read = flatMap (filesOf seen whole (_ => False) True) (deps ++ [library])
  Files {
    flRows = project ++ read,
    flOthers = reverse !others,
    flWhole = !whole,
    flDeps = flatMap (p => p.pkDeps) (own :: deps),
  }

-- The packages [deps] name, and theirs, each once.  [seen] holds real directories.
dependencyPackages : List String -> List (String, String) -> <IO> List Package
dependencyPackages _ [] = []
dependencyPackages seen ((_, dir) :: rest) =
  let real = canonicalOrSelf dir
  if any (== real) seen then
    dependencyPackages seen rest
  else
    let found = Package { pkRoot = dir, pkDeps = readDeps dir }
    found :: dependencyPackages (real :: seen) (rest ++ found.pkDeps)

-- A library's test files declare nothing a project can import.
filesOf : HashMap String Unit ->
  Ref Bool ->
  (String -> <IO> Bool) ->
  Bool ->
  Package ->
  <IO> List Gathered
filesOf seen whole closed isLibrary pkg =
  let (paths, complete) = enumerateWithin walkLimit closed pkg.pkRoot
  if not complete then whole := False
  filterMap
    (path =>
      let real = canonicalOrSelf path
      if isSome (hmGet real seen) || isLibrary && endsWith "_test.mdk" path then
        None
      else
        hmSet real () seen
        Some Gathered {
          gaPath = path,
          gaReal = real,
          gaPackage = pkg,
          gaLibrary = isLibrary,
          gaText = okOf (readFile path),
        })
    paths

okOf : Result e a -> Option a
okOf (Ok x) = Some x
okOf (Err _) = None

digestOf : String -> Files -> String
digestOf root files =
  hashStringHex
    (join
      "\n"
      (buildFingerprint ()
        :: root
        :: map
          (f => "\{f.gaPath} \{optionOr "?" (map hashStringHex f.gaText)}")
          files.flRows))

buildSnapshot : String -> String -> String -> Files -> <IO> Snapshot
buildSnapshot stdlibDir root id files =
  let roots = if root == stdlibDir then [root] else [root, stdlibDir]
  let sources = hmNew ()
  let byReal = hmNew ()
  let packages = hmNew ()
  let ids =
    map (f => (canonicalPathId files.flDeps roots f.gaPath, f)) files.flRows
  each
    ((mid, f) =>
      hmSet f.gaReal f.gaPath byReal
      hmSet f.gaPath f.gaPackage packages
      hmSet
        f.gaPath
        Source {
          scPath = f.gaPath,
          scModule = mid,
          scText = optionOr "" f.gaText,
          scLibrary = f.gaLibrary,
        }
        sources)
    ids
  let unparsed = Ref (map (f => f.gaPath) (filter unreadable files.flRows))
  let keyOf = importKeys stdlibDir sources byReal
  let parse =
    path src => match parseWithPositionsOpt src
      None =>
        unparsed := path :: !unparsed
        None
      Some (decls, positions) => Some (
        rekeyImports (keyOf (hmGet path packages) path decls) decls,
        positions,
      )
  let index = buildSymbolIndex SymbolSources {
    siRead = path => map (s => s.scText) (hmGet path sources),
    siParse = parse,
    siRoots = roots,
    siProject = idsOf False ids,
    siLibrary = idsOf True ids,
  }
  let symbols = symbolsOf sources index
  Snapshot {
    snId = id,
    snRoot = root,
    snIndex = pack index,
    snImpls = index.impls,
    snImports = index.modules,
    snSources = sources,
    snByReal = byReal,
    snSymbols = arrayFromList symbols,
    snByKey = groupSymbols symbols,
    snUnparsed = sort !unparsed,
    snOthers = files.flOthers,
    snWhole = files.flWhole,
    snLines = Ref None,
    snTokens = Ref None,
    snChars = Ref None,
  }

unreadable : Gathered -> Bool
unreadable f = isNone f.gaText

idsOf : Bool -> List (String, Gathered) -> List (String, String)
idsOf isLibrary ids =
  filterMap
    ((mid, f) =>
      if f.gaLibrary == isLibrary && isSome f.gaText then
        Some (mid, f.gaPath)
      else
        None)
    ids

-- The module id an import in a file names, by the loader's own search.  A program or
-- a test file is a load's entry, so its directory is searched before its package's;
-- any other module is read through its package's directory first.
importKeys : String ->
  HashMap String Source ->
  HashMap String String ->
  Option Package ->
  String ->
  List Decl ->
  String ->
  <IO> Option String
importKeys stdlibDir sources byReal pkg path decls =
  let home = dirOf path
  let (root, deps) = match pkg
    Some p => (p.pkRoot, p.pkDeps)
    None => (home, [])
  let roots =
    if isEntry path decls then
      [home, root, stdlibDir]
    else
      [root, stdlibDir, home]
  spelling => do
    file <- moduleFileOf deps roots spelling
    known <- hmGet (canonicalOrSelf file) byReal
    source <- hmGet known sources
    Some source.scModule

isEntry : String -> List Decl -> Bool
isEntry path decls = endsWith "_test.mdk" path || any declaresMain decls

declaresMain : Decl -> Bool
declaresMain (DFunDef _ "main" _ _ _ _) = True
declaresMain (DAttrib _ inner) = declaresMain inner
declaresMain _ = False

-- ── symbols ──────────────────────────────────────────────────────────────────

-- The declared names, the project's before the library's, in source order.
symbolsOf : HashMap String Source -> RefIndex -> List Symbol
symbolsOf sources index =
  let groups = hmNew ()
  let order = Ref []
  each (addDeclared sources groups order) (reverse index.declared)
  let found = filterMap (group => hmGet group groups) !order
  map
    ((i, s) => { s | syOrdinal = i })
    (indexed
      (sortOn
        (s =>
          let (Site path (Loc _ line col _ _)) = s.sySite
          (projectFirst s.syLibrary, path, line, col, s.syName))
        found))

projectFirst : Bool -> Int
projectFirst isLibrary = if isLibrary then 1 else 0

-- The clauses of a function, its signature, and the variants repeating one field are
-- one symbol.  The first site in the file is its definition.
addDeclared : HashMap String Source ->
  HashMap String Symbol ->
  Ref (List String) ->
  Declared ->
  Unit
addDeclared sources groups order d =
  let group = "\{d.dcKey}\t\{optionOr "" d.dcOwner}"
  match hmGet group groups
    Some s =>
      let (Site path _) = s.sySite
      let rows =
        if path == d.dcUri then (d.dcFirst, d.dcLast) :: s.syRows else s.syRows
      hmSet
        group
        { s | syPublic = s.syPublic || d.dcPublic, syRows = rows }
        groups
    None =>
      order := group :: !order
      hmSet
        group
        Symbol {
          syOrdinal = 0,
          syKey = d.dcKey,
          syKind = kindOf d,
          syName = d.dcName,
          syModule = d.dcModule,
          syOwner = d.dcOwner,
          sySite = Site d.dcUri d.dcLoc,
          syExact = d.dcExact,
          syPublic = d.dcPublic,
          syLibrary = option False (s => s.scLibrary) (hmGet d.dcUri sources),
          syFirst = d.dcFirst,
          syLast = d.dcLast,
          syRows = [(d.dcFirst, d.dcLast)],
        }
        groups

option : b -> (a -> b) -> Option a -> b
option fallback f x = optionOr fallback (map f x)

kindOf : Declared -> SymbolKind
kindOf d
  | d.dcNs == nsTy =
    if d.dcForm == FormInterface then KindInterface else KindType
  | d.dcNs == nsCtor = KindConstructor
  | d.dcNs == nsField = KindField
  | d.dcNs == nsMethod = KindMethod
  | d.dcNs == nsEffect = KindEffect
  | otherwise = KindValue

groupSymbols : List Symbol -> HashMap String (List Symbol)
groupSymbols symbols =
  let table = hmNew ()
  each
    (s => hmSet s.syKey (s :: optionOr [] (hmGet s.syKey table)) table)
    (reverse symbols)
  table

symbolsOfKey : Snapshot -> String -> List Symbol
symbolsOfKey snap key = optionOr [] (hmGet key snap.snByKey)

textOf : Snapshot -> String -> String
textOf snap path = option "" (s => s.scText) (hmGet path snap.snSources)

inProject : Snapshot -> String -> Bool
inProject snap path =
  option False (s => not s.scLibrary) (hmGet path snap.snSources)

-- The path the snapshot names the caller's [file] by.
export
pathInSnapshot : Snapshot -> String -> <IO> Option String
pathInSnapshot snap file = hmGet (canonicalOrSelf file) snap.snByReal

-- The text of a file as the snapshot read it.
export
sourceText : Snapshot -> String -> Option String
sourceText snap path = map (s => s.scText) (hmGet path snap.snSources)

-- ── handles ──────────────────────────────────────────────────────────────────

-- A symbol's handle: the snapshot, the symbol's place in it, and its name, which only
-- a refusal reads.
export
handleOf : Snapshot -> Symbol -> String
handleOf snap s = "\{snap.snId}:\{intToString s.syOrdinal}:\{s.syName}"

-- Two refusals with different remedies, not a value that may be missing.
-- lint-disable-next-line rule-clone-type
public export data HandleError =
  | MalformedHandle
  -- of another snapshot: the sources changed, or another server gave it.  The name it
  -- stood for.
  | StaleHandle String

-- The snapshot and symbol a handle names, when the project it came from still has the
-- same sources.
export
resolveHandle : Session ->
  String ->
  String ->
  <IO> Result HandleError (Snapshot, Symbol)
resolveHandle session stdlibDir handle = match split ":" handle
  id :: place :: name => match stringToInt place
    None => Err MalformedHandle
    Some i => match find (s => s.snId == id) !session
      None => Err (StaleHandle (join ":" name))
      Some held =>
        let now = snapshotOf session stdlibDir held.snRoot
        if now.snId /= id then
          Err (StaleHandle (join ":" name))
        else if i < 0 || i >= arrayLength now.snSymbols then
          Err MalformedHandle
        else
          let symbol = arrayGetUnsafe i now.snSymbols
          if symbol.syName == join ":" name then
            Ok (now, symbol)
          else
            Err MalformedHandle
  _ => Err MalformedHandle

-- ── tokens ───────────────────────────────────────────────────────────────────

-- An identifier token.  [tkQualifier] marks an upper-case one a `.` follows, and
-- [tkLabel] one a `:` follows.
public export data Tok = Tok {
  tkText : String,
  tkLoc : Loc,
  tkQualifier : Bool,
  tkLabel : Bool,
}

-- The identifiers of a source, in order.  A comment or a string holds none; the
-- expression in a `\{…}` hole does.
export
identifierTokens : String -> List Tok
identifierTokens src =
  let index = indexSource src
  let (tokens, offsets) = tokenizeWithOffsetPairs src
  go index tokens offsets
  where
    go index (t :: ts) ((start, end) :: os) = match named t
      Some (text, upper) => match locBetween index start end
        Some loc =>
          Tok {
              tkText = text,
              tkLoc = loc,
              tkQualifier = upper && nextIs isDot ts,
              tkLabel = nextIs isColon ts,
            }
            :: go index ts os
        None => go index ts os
      None => go index ts os
    go _ _ _ = []
    named (TIdent x) = Some (x, False)
    named (TUpper x) = Some (x, True)
    named _ = None
    nextIs p (t :: _) = p t
    nextIs _ [] = False
    isDot TDot = True
    isDot _ = False
    isColon TColon = True
    isColon _ = False

tokensOf : Snapshot -> String -> List Tok
tokensOf snap = recall snap snap.snTokens identifierTokens

linesOf : Snapshot -> String -> Array String
linesOf snap = recall snap snap.snLines (textLines >> arrayFromList)

locBetween : SourceIndex -> Int -> Int -> Option Loc
locBetween index start end = do
  (sl, sc) <- offsetToSourcePosition index start
  (el, ec) <- offsetToSourcePosition index end
  Some (Loc "" sl sc el ec)

-- The identifier at a zero-based line and UTF-16 column, its end included.
export
tokenAt : String -> List Tok -> Int -> Int -> Option Tok
tokenAt src tokens line col = do
  offset <- utf16PositionToOffset (indexSource src) line col
  (l, c) <- offsetToSourcePosition (indexSource src) offset
  find
    (t =>
      let (Loc _ sl sc _ ec) = t.tkLoc
      sl == l && sc <= c && c <= ec)
    tokens

-- The identifiers on a zero-based line.
export
tokensOnLine : List Tok -> Int -> List Tok
tokensOnLine tokens line = filter (t => locLine t.tkLoc == line + 1) tokens

locLine : Loc -> Int
locLine (Loc _ l _ _ _) = l

locCol : Loc -> Int
locCol (Loc _ _ c _ _) = c

-- ── what a position names ────────────────────────────────────────────────────

-- A binder: a declared symbol, or a local, which has only a key.
public export data Target = OfSymbol Symbol | OfLocal String String

public export data Answer =
  | Names Target
  -- two imports bind the name, or the fields a record access may read
  | OneOf String (List Target)
  -- the name has no declaration the index knows
  | Unbound String
  | NoName

-- What the identifier [tok] of the file [path] names.
export
targetAt : Snapshot -> String -> List Tok -> Tok -> Answer
targetAt snap path tokens tok = match memberAt snap path tok
  Some s => Names (OfSymbol s)
  None =>
    let keys = match bindersAtToken snap.snIndex path tok.tkLoc
      [] => if tok.tkQualifier then [] else looseKeysAt snap path tokens tok
      found => found
    match keys
      [] => NoName
      _ => answerOf tok.tkText (flatMap (targetsOfKey snap path tok) keys)

-- The constructor or field [tok] declares, when the index has no position for it.
memberAt : Snapshot -> String -> Tok -> Option Symbol
memberAt snap path tok =
  let declaresIt s =
    not s.syExact
      && s.syName == tok.tkText
      && declares path (locLine tok.tkLoc) s
      && siteOrder (memberSite snap s)
        == (path, locLine tok.tkLoc, locCol tok.tkLoc)
      && siteOrder (memberSite snap s) /= siteOrder s.sySite
  find declaresIt (toList snap.snSymbols)

answerOf : String -> List Target -> Answer
answerOf name [] = Unbound name
answerOf _ [t] = Names t
answerOf name ts = OneOf (whyMany name ts) ts

whyMany : String -> List Target -> String
whyMany name ts =
  if all isField ts then
    "`\{name}` is a record field, which is chosen by the record's type; these are the fields of that name this file can reach"
  else
    "`\{name}` is bound by more than one import"

isField : Target -> Bool
isField (OfSymbol s) = s.syKind == KindField
isField (OfLocal _ _) = False

targetsOfKey : Snapshot -> String -> Tok -> String -> List Target
targetsOfKey snap path tok key = match split "\t" key
  [_, "local", name, _] => [OfLocal key name]
  [_, ns, name] =>
    if ns == nsField then
      map OfSymbol (fieldsAt snap path tok name)
    else
      map OfSymbol (symbolsOfKey snap key)
  _ => []

-- The fields [name] may mean at [tok]: the one whose declaration holds the token, else
-- each one declared in a module the file reaches.
fieldsAt : Snapshot -> String -> Tok -> String -> List Symbol
fieldsAt snap path tok name =
  let reached = modulesReached snap path
  let known = flatMap (m => symbolsOfKey snap (mkKey m nsField name)) reached
  match filter (declares path (locLine tok.tkLoc)) known
    [] => known
    own => own

declares : String -> Int -> Symbol -> Bool
declares path line s =
  let (Site at _) = s.sySite
  at == path && s.syFirst <= line && line <= s.syLast

-- The module of [path] and every module its imports reach, the prelude included.
modulesReached : Snapshot -> String -> List String
modulesReached snap path = match hmGet path snap.snSources
  None => []
  Some source =>
    let seen = hmNew ()
    let order = Ref []
    visitModules snap.snImports seen order [source.scModule, "core"]
    reverse !order

visitModules : HashMap String (List String) ->
  HashMap String Unit ->
  Ref (List String) ->
  List String ->
  Unit
visitModules imports seen order = go
  where
    go [] = ()
    go (m :: rest) =
      if isSome (hmGet m seen) then
        go rest
      else
        hmSet m () seen
        order := m :: !order
        go (optionOr [] (hmGet m imports) ++ rest)

-- ── uses without a position ──────────────────────────────────────────────────

-- The declaration and name a set of loose uses share.  A use that says where it is
-- (`luAt`) needs no such search.
data Group = Group {
  gpUri : String,
  gpFirst : Int,
  gpLast : Int,
  gpName : String,
}

groupOf : LooseUse -> Group
groupOf u = Group {
  gpUri = u.luUri,
  gpFirst = u.luFirst,
  gpLast = u.luLast,
  gpName = u.luName,
}

inGroup : Group -> LooseUse -> Bool
inGroup g u = isNone u.luAt && u.luFirst == g.gpFirst && u.luName == g.gpName

-- The loose uses of one declaration's name, and the tokens there that could be them:
-- those of that name no located occurrence accounts for.
groupTokens : Snapshot -> List Tok -> Group -> (List LooseUse, List Tok)
groupTokens snap tokens g =
  let uses = filter (inGroup g) (looseUsesNamed snap.snIndex g.gpUri g.gpName)
  let named =
    filter
      (t =>
        t.tkText == g.gpName
          && not t.tkQualifier
          && g.gpFirst <= locLine t.tkLoc
          && locLine t.tkLoc <= g.gpLast)
      tokens
  let taken = occurrenceStarts snap.snIndex g.gpUri g.gpFirst g.gpLast
  (uses, filter (t => not (any (== placeOf t.tkLoc) taken)) named)

placeOf : Loc -> (Int, Int)
placeOf loc = (locLine loc, locCol loc)

-- The binders of the loose uses the token can be one of.
looseKeysAt : Snapshot -> String -> List Tok -> Tok -> List String
looseKeysAt snap path tokens tok =
  let line = locLine tok.tkLoc
  let here =
    filter
      (u => isNone u.luAt && u.luFirst <= line && line <= u.luLast)
      (looseUsesNamed snap.snIndex path tok.tkText)
  match here
    [] => []
    u :: _ =>
      let (uses, free) = groupTokens snap tokens (groupOf u)
      if any (t => placeOf t.tkLoc == placeOf tok.tkLoc) free then
        unique (map (x => x.luKey) uses)
      else
        []

-- ── definition ───────────────────────────────────────────────────────────────

-- Where a binder is defined: one site.  A function's is its signature, or its first
-- clause without one; a method's is in its interface, never in an `impl`.
export
definitionSite : Snapshot -> Target -> Option Site
definitionSite snap (OfLocal key _) = head (localSites snap key)
definitionSite snap (OfSymbol s)
  | s.syExact = Some s.sySite
  | otherwise = Some (memberSite snap s)

-- The binding sites of a local whose place is known.
localSites : Snapshot -> String -> List Site
localSites snap key =
  let binders = filter (u => u.luBinder) (looseUsesOf snap.snIndex key)
  let (placed, _) = placeLoose snap key binders
  ordered (filter isPlaced (map siteOf (defsOf snap.snIndex key)) ++ placed)

isPlaced : Site -> Bool
isPlaced (Site _ loc) = locLine loc > 0

siteOf : (String, Loc) -> Site
siteOf (path, loc) = Site path loc

export
siteOrder : Site -> (String, Int, Int)
siteOrder (Site path loc) = (path, locLine loc, locCol loc)

-- The own token of a constructor or field the parse placed at its type's name: the
-- first one of that name in the declaration, past the type's own.  A short-form record
-- writes its constructor nowhere else, so the type's name stays the answer.
memberSite : Snapshot -> Symbol -> Site
memberSite snap s =
  let (Site path loc) = s.sySite
  let candidate t =
    t.tkText == s.syName
      && s.syFirst <= locLine t.tkLoc
      && locLine t.tkLoc <= s.syLast
      && placeOf t.tkLoc /= placeOf loc
      && (t.tkLabel || s.syKind == KindConstructor && not t.tkQualifier)
  match find candidate (tokensOf snap path)
    Some t => Site path t.tkLoc
    None => s.sySite

-- ── references ───────────────────────────────────────────────────────────────

-- [rfSites] are certain.  [rfUnplaced] counts uses by the declaration they are in,
-- whose own position is not known; [rfPossible] counts field accesses that may read
-- this field or another of its name.  [rfImports] are the import members naming it.
public export data References = References {
  rfSites : List Site,
  rfImports : List Site,
  rfUnplaced : List (Site, Int),
  rfPossible : Int,
}

noReferences : References
noReferences =
  References { rfSites = [], rfImports = [], rfUnplaced = [], rfPossible = 0 }

-- Every use of [target] in the project, with its declaration sites and the clause heads
-- of its `impl`s when [withDefinition].  Library files are not searched.
export
references : Snapshot -> Bool -> Target -> References
references snap withDefinition (OfLocal key _) =
  usesOfKey snap withDefinition None key
references snap withDefinition (OfSymbol s) =
  if s.syKind == KindField then
    fieldReferences snap withDefinition s
  else
    usesOfKey snap withDefinition (Some s) s.syKey

usesOfKey : Snapshot -> Bool -> Option Symbol -> String -> References
usesOfKey snap withDefinition symbol key =
  let index = snap.snIndex
  let declared = if withDefinition then declarationSites snap symbol key else []
  let (placed, unnamed) = partitionSites snap (map siteOf (usesOf index key))
  let (loose, unplaced) =
    placeLoose snap key (filter (u => not u.luBinder) (looseUsesOf index key))
  References {
    rfSites = ordered (declared ++ placed ++ loose),
    rfImports = ordered (map siteOf (importSitesOf index key)),
    rfUnplaced = map (s => (s, 1)) unnamed ++ unplaced,
    rfPossible = 0,
  }

ordered : List Site -> List Site
ordered sites =
  map ((_, s) => s) (dedupe (sortOn fst (map (s => (siteOrder s, s)) sites)))

dedupe : List ((String, Int, Int), Site) -> List ((String, Int, Int), Site)
dedupe (a :: b :: rest)
  | fst a == fst b = dedupe (a :: rest)
  | otherwise = a :: dedupe (b :: rest)
dedupe xs = xs

declarationSites : Snapshot -> Option Symbol -> String -> List Site
declarationSites snap None key = localSites snap key
declarationSites snap (Some s) key =
  let sites =
    if s.syExact then
      map siteOf (defsOf snap.snIndex key)
    else
      [memberSite snap s]
  filter (inProjectSite snap) sites

inProjectSite : Snapshot -> Site -> Bool
inProjectSite snap (Site path _) = inProject snap path

-- The project sites that are a whole identifier in the source, and those that are not.
partitionSites : Snapshot -> List Site -> (List Site, List Site)
partitionSites snap sites =
  let good = Ref []
  let bad = Ref []
  each
    (site =>
      if inProjectSite snap site then
        if isIdentifierSite snap site then
          good := site :: !good
        else
          bad := site :: !bad)
    sites
  (!good, !bad)

data Text = Text { txIndex : SourceIndex, txChars : Array Char }

textIn : Snapshot -> String -> Text
textIn snap = recall snap snap.snChars (src => Text {
  txIndex = indexSource src,
  txChars = stringToChars src,
})

isIdentifierSite : Snapshot -> Site -> Bool
isIdentifierSite snap (Site path (Loc _ sl sc el ec)) =
  let text = textIn snap path
  match (
    sourcePositionToOffset text.txIndex sl sc,
    sourcePositionToOffset text.txIndex el ec,
  )
    (Some start, Some end) =>
      let ident i =
        i >= 0
          && i < arrayLength text.txChars
          && isIdentChar (arrayGetUnsafe i text.txChars)
      start < end
        && not (ident (start - 1))
        && not (ident end)
        && allBetween ident start end
    _ => False

allBetween : (Int -> Bool) -> Int -> Int -> Bool
allBetween p start end = go start
  where
    go i = i >= end || p i && go (i + 1)

-- The tokens of the loose uses of [key] where they are certain, and the declarations
-- where they are not, with how many each holds.
placeLoose : Snapshot ->
  String ->
  List LooseUse ->
  (List Site, List (Site, Int))
placeLoose snap key uses =
  let own = filter (u => inProject snap u.luUri) uses
  let located = filterMap (u => map (Site u.luUri) u.luAt) own
  let placed = Ref []
  let unplaced = Ref []
  each
    (g =>
      let (sharing, free) = groupTokens snap (tokensOf snap g.gpUri) g
      if length sharing == length free
        && not (any (u => u.luKey /= key) sharing) then
        placed := map (t => Site g.gpUri t.tkLoc) free ++ !placed
      else
        let site = Site g.gpUri (Loc "" g.gpFirst 0 g.gpLast 0)
        let held = count (u => u.luKey == key) sharing
        unplaced := (site, held) :: !unplaced)
    (groupsOf (filter (u => isNone u.luAt) own))
  (located ++ !placed, reverse !unplaced)

groupsOf : List LooseUse -> List Group
groupsOf uses =
  let seen = hmNew ()
  filterMap
    (u =>
      let id = "\{u.luUri}\t\{intToString u.luFirst}\t\{u.luName}"
      match hmGet id seen
        Some _ => None
        None =>
          hmSet id () seen
          Some (groupOf u))
    uses

-- A field's uses are filed by name in each module's own index, so every project file is
-- asked, and a file that reaches another field of the name counts as possible.
fieldReferences : Snapshot -> Bool -> Symbol -> References
fieldReferences snap withDefinition s =
  let keys =
    "?ext\t\{nsField}\t\{s.syName}"
      :: map
        (m => mkKey m nsField s.syName)
        (unique
          (filterMap
            (x =>
              if x.syKind == KindField && x.syName == s.syName then
                Some x.syModule
              else
                None)
            (toList snap.snSymbols)))
  let filed = map (usesOfKey snap False None) keys
  let answers = hmNew ()
  let certain path = match hmGet path answers
    Some b => b
    None =>
      let names =
        flatMap
          (m => symbolsOfKey snap (mkKey m nsField s.syName))
          (modulesReached snap path)
      let b = map (x => x.syOrdinal) names
      hmSet path b answers
      b
  let sites = flatMap (r => r.rfSites) filed
  let mine = filter ((Site path _) => certain path == [s.syOrdinal]) sites
  let shared =
    filter
      ((Site path _) =>
        let c = certain path
        length c > 1 && any (== s.syOrdinal) c)
      sites
  let declared =
    if withDefinition then
      filter (inProjectSite snap) (toList (definitionSite snap (OfSymbol s)))
    else
      []
  { noReferences |
    rfSites = ordered (declared ++ mine),
    rfUnplaced =
      filter
        ((Site path _, _) => any (== s.syOrdinal) (certain path))
        (flatMap (r => r.rfUnplaced) filed),
    rfPossible = length shared,
  }

-- ── implementations ──────────────────────────────────────────────────────────

-- One instance.  [imMethod] is the clause head of the method asked about, `None` when
-- the instance takes the interface's default or the question was not about a method.
public export data Implementation = Implementation {
  imInterface : String,
  imHeader : String,
  imSite : Site,
  imMethod : Option Site,
  imDerived : Bool,
  imLibrary : Bool,
}

-- The instances of an interface, of a type, or of the interface a method belongs to;
-- `None` for a symbol of any other kind.
export
implementations : Snapshot -> Symbol -> Option (List Implementation)
implementations snap s = match s.syKind
  KindInterface => Some (instances snap (i => i.isIface == s.syKey) None)
  KindType => Some (instances snap (i => any (== s.syKey) i.isTypes) None)
  KindMethod =>
    let iface = mkKey s.syModule nsTy (optionOr "" s.syOwner)
    Some (instances snap (i => i.isIface == iface) (Some s.syName))
  _ => None

instances : Snapshot ->
  (ImplSite -> Bool) ->
  Option String ->
  List Implementation
instances snap wanted method =
  let rows = map (implementationOf snap method) (filter wanted snap.snImpls)
  sortOn (r => (projectFirst r.imLibrary, siteOrder r.imSite)) rows

implementationOf : Snapshot -> Option String -> ImplSite -> Implementation
implementationOf snap method i =
  let iface = lastField i.isIface
  Implementation {
    imInterface = iface,
    imHeader = headerOf snap iface i,
    imSite = Site i.isUri i.isLoc,
    imMethod = do
      name <- method
      loc <- findMap ((n, l) => if n == name then Some l else None) i.isMethods
      Some (Site i.isUri loc),
    imDerived = i.isDerived,
    imLibrary = not (inProject snap i.isUri),
  }

lastField : String -> String
lastField key = match reverse (split "\t" key)
  name :: _ => name
  [] => key

headerOf : Snapshot -> String -> ImplSite -> String
headerOf snap iface i =
  if i.isDerived then
    "\{join " " (map lastField i.isTypes)} deriving \{iface}"
  else
    let line =
      sliceLines (linesOf snap i.isUri) (locLine i.isLoc) (locLine i.isLoc)
    trim (if endsWith " where" line then
      stringSlice 0 (stringLength line - 6) line
    else
      line)

-- ── search ───────────────────────────────────────────────────────────────────

public export data Scope = InProject | InLibrary | Everywhere deriving (Eq)

-- [fiText] matches a name that contains it, letter case aside; `m.name` asks for names
-- containing `name` in modules whose id ends in `m`.
public export data Filter = Filter {
  fiText : String,
  fiKind : Option SymbolKind,
  fiScope : Scope,
}

-- The symbols [filter] keeps: a whole-name match first, then a prefix, then the rest,
-- each in the snapshot's order.
export
search : Snapshot -> Filter -> List Symbol
search snap wanted =
  let (inModule, name) = splitQuery wanted.fiText
  let lowered = toLower name
  let rank s =
    if s.syName == name then
      0
    else
      let own = toLower s.syName
      if own == lowered then
        1
      else if startsWith lowered own then
        2
      else if contains lowered own then
        3
      else
        4
  let keep s =
    (wanted.fiKind == None || wanted.fiKind == Some s.syKind)
      && inScope wanted.fiScope s
      && (inModule == ""
        || s.syModule == inModule
        || endsWith ".\{inModule}" s.syModule)
  toList snap.snSymbols
    |> filterMap (s =>
      if keep s then
        let r = rank s
        if r < 4 then Some (r, s) else None
      else
        None)
    |> sortOn ((r, s) => (r, s.syOrdinal))
    |> map snd

inScope : Scope -> Symbol -> Bool
inScope Everywhere _ = True
inScope InProject s = not s.syLibrary
inScope InLibrary s = s.syLibrary

splitQuery : String -> (String, String)
splitQuery text = match reverse (split "." (trim text))
  name :: m :: ms => (join "." (reverse (m :: ms)), name)
  _ => ("", trim text)

-- ── what a symbol says ───────────────────────────────────────────────────────

-- [dtSignature] is source text: a value's signature or first clause line, a type's
-- declaration, or the line a member is written on.
public export data Detail = Detail {
  dtSymbol : Symbol,
  dtSite : Site,
  dtSignature : String,
  dtDoc : String,
}

-- The details of [symbols], reading each file's comments once.
export
detailsOf : Snapshot -> List Symbol -> List Detail
detailsOf snap symbols =
  let docs = hmNew ()
  let byFile = hmNew ()
  each
    (s =>
      let (Site path _) = s.sySite
      hmSet path (s :: optionOr [] (hmGet path byFile)) byFile)
    symbols
  let paths = unique (map (s => let (Site path _) = s.sySite in path) symbols)
  each
    (path =>
      let own = optionOr [] (hmGet path byFile)
      let sites =
        map (s => (s, optionOr s.sySite (definitionSite snap (OfSymbol s)))) own
      let texts = docsAbove (textOf snap path) (map docLine sites)
      each
        (((s, site), doc) => hmSet s.syOrdinal (detail snap s site doc) docs)
        (zipDocs sites texts))
    paths
  filterMap (s => hmGet s.syOrdinal docs) symbols

zipDocs : List a -> List String -> List (a, String)
zipDocs (a :: as') (d :: ds) = (a, d) :: zipDocs as' ds
zipDocs _ _ = []

isMemberKind : SymbolKind -> Bool
isMemberKind k = k == KindConstructor || k == KindField || k == KindMethod

docLine : (Symbol, Site) -> Int
docLine (s, Site _ loc) =
  if isMemberKind s.syKind then locLine loc else s.syFirst

detail : Snapshot -> Symbol -> Site -> String -> Detail
detail snap s site doc =
  let (Site path loc) = site
  let text = linesOf snap path
  let written =
    if isMemberKind s.syKind then
      sliceLines text (locLine loc) (locLine loc)
    else if s.syKind == KindValue then
      sliceLines text s.syFirst (signatureEnd text s)
    else
      sliceLines text s.syFirst (min s.syLast (s.syFirst + 11))
  Detail {
    dtSymbol = s,
    dtSite = site,
    dtSignature = trim written,
    dtDoc = doc,
  }

-- A signature is shown whole; a function without one shows its first clause's line.
signatureEnd : Array String -> Symbol -> Int
signatureEnd text s =
  let (Site _ loc) = s.sySite
  let head = sliceLines text (locLine loc) (locLine loc)
  let after =
    stringSlice
      (min (stringLength head) (locCol loc + stringLength s.syName))
      (stringLength head)
      head
  if startsWith ":" (trim after) then s.syLast else locLine loc

-- The whole declaration of a symbol, or of the type or interface it is a member of.
export
declarationText : Snapshot -> Symbol -> String
declarationText snap s =
  let (Site path _) = s.sySite
  let rows =
    if isMemberKind s.syKind then
      [(s.syFirst, s.syLast)]
    else
      unique (sort s.syRows)
  join "\n" (map ((a, b) => sliceLines (linesOf snap path) a b) rows)

-- Lines [first] to [last] of [text], 1-based.
sliceLines : Array String -> Int -> Int -> String
sliceLines rows first last =
  join "\n" (filterMap (n => arrayAt (n - 1) rows) [first..=last])
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "get" false "arrayAt"))))
(DUse false (UseGroup ("driver" "loader") ((mem "DerivedProject" true) (mem "canonicalPathId" false) (mem "deriveProject" false) (mem "moduleFileOf" false) (mem "projectDirOf" false) (mem "readDeps" false) (mem "rekeyImports" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseWithPositionsOpt" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "head" false) (mem "indexed" false) (mem "reverse" false) (mem "sort" false) (mem "sortOn" false) (mem "take" false) (mem "unique" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "endsWith" false) (mem "join" false) (mem "lines" false "textLines") (mem "split" false) (mem "startsWith" false) (mem "toLower" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "dirOf" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "offsetToSourcePosition" false) (mem "sourcePositionToOffset" false) (mem "utf16PositionToOffset" false))))
(DUse false (UseGroup ("tools" "doc") ((mem "docsAbove" false))))
(DUse false (UseGroup ("tools" "packed_index") ((mem "PackedIndex" false) (mem "bindersAtToken" false) (mem "defsOf" false) (mem "importSitesOf" false) (mem "looseUsesNamed" false) (mem "looseUsesOf" false) (mem "occurrenceStarts" false) (mem "pack" false) (mem "usesOf" false))))
(DUse false (UseGroup ("tools" "refindex") ((mem "DeclForm" true) (mem "Declared" true) (mem "ImplSite" true) (mem "LooseUse" true) (mem "RefIndex" true) (mem "SymbolSources" true) (mem "buildSymbolIndex" false) (mem "enumerateWithin" false) (mem "mkKey" false) (mem "nsCtor" false) (mem "nsEffect" false) (mem "nsField" false) (mem "nsMethod" false) (mem "nsTy" false))))
(DData Public "Source" () ((variant "Source" (ConNamed (field "scPath" (TyCon "String")) (field "scModule" (TyCon "String")) (field "scText" (TyCon "String")) (field "scLibrary" (TyCon "Bool"))))) ())
(DData Abstract "Snapshot" () ((variant "Snapshot" (ConNamed (field "snId" (TyCon "String")) (field "snRoot" (TyCon "String")) (field "snIndex" (TyCon "PackedIndex")) (field "snImpls" (TyApp (TyCon "List") (TyCon "ImplSite"))) (field "snImports" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "snSources" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Source"))) (field "snByReal" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "snSymbols" (TyApp (TyCon "Array") (TyCon "Symbol"))) (field "snByKey" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Symbol")))) (field "snUnparsed" (TyApp (TyCon "List") (TyCon "String"))) (field "snOthers" (TyApp (TyCon "List") (TyCon "String"))) (field "snWhole" (TyCon "Bool")) (field "snLines" (TyApp (TyCon "Recent") (TyApp (TyCon "Array") (TyCon "String")))) (field "snTokens" (TyApp (TyCon "Recent") (TyApp (TyCon "List") (TyCon "Tok")))) (field "snChars" (TyApp (TyCon "Recent") (TyCon "Text")))))) ())
(DTypeAlias false "Recent" ("a") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyVar "a")))))
(DTypeSig false "recall" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "Recent") (TyVar "a")) (TyFun (TyFun (TyCon "String") (TyVar "a")) (TyFun (TyCon "String") (TyVar "a"))))))
(DFunDef false "recall" ((PVar "snap") (PVar "recent") (PVar "make") (PVar "path")) (EMatch (EUnOp "!" (EVar "recent")) (arm (PCon "Some" (PTuple (PVar "held") (PVar "value"))) ((GBool (EBinOp "==" (EVar "held") (EVar "path")))) (EVar "value")) (arm PWild () (EBlock (DoLet false false (PVar "value") (EApp (EVar "make") (EApp (EApp (EVar "textOf") (EVar "snap")) (EVar "path")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "recent")) (EApp (EVar "Some") (ETuple (EVar "path") (EVar "value"))))) (DoExpr (EVar "value"))))))
(DTypeSig true "snapshotId" (TyFun (TyCon "Snapshot") (TyCon "String")))
(DFunDef false "snapshotId" ((PVar "snap")) (EFieldAccess (EVar "snap") "snId"))
(DTypeSig true "snapshotRoot" (TyFun (TyCon "Snapshot") (TyCon "String")))
(DFunDef false "snapshotRoot" ((PVar "snap")) (EFieldAccess (EVar "snap") "snRoot"))
(DData Public "Coverage" () ((variant "Coverage" (ConNamed (field "cvUnparsed" (TyApp (TyCon "List") (TyCon "String"))) (field "cvOthers" (TyApp (TyCon "List") (TyCon "String"))) (field "cvWhole" (TyCon "Bool"))))) ())
(DTypeSig true "coverageOf" (TyFun (TyCon "Snapshot") (TyCon "Coverage")))
(DFunDef false "coverageOf" ((PVar "snap")) (ERecordCreate "Coverage" ((fa "cvUnparsed" (EFieldAccess (EVar "snap") "snUnparsed")) (fa "cvOthers" (EFieldAccess (EVar "snap") "snOthers")) (fa "cvWhole" (EFieldAccess (EVar "snap") "snWhole")))))
(DData Public "Site" () ((variant "Site" (ConPos (TyCon "String") (TyCon "Loc")))) ())
(DData Public "SymbolKind" () ((variant "KindValue" (ConPos)) (variant "KindType" (ConPos)) (variant "KindInterface" (ConPos)) (variant "KindConstructor" (ConPos)) (variant "KindField" (ConPos)) (variant "KindMethod" (ConPos)) (variant "KindEffect" (ConPos))) ())
(DImpl true "Eq" ((TyCon "SymbolKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "KindValue") (PCon "KindValue")) () (EVar "True")) (arm (PTuple (PCon "KindType") (PCon "KindType")) () (EVar "True")) (arm (PTuple (PCon "KindInterface") (PCon "KindInterface")) () (EVar "True")) (arm (PTuple (PCon "KindConstructor") (PCon "KindConstructor")) () (EVar "True")) (arm (PTuple (PCon "KindField") (PCon "KindField")) () (EVar "True")) (arm (PTuple (PCon "KindMethod") (PCon "KindMethod")) () (EVar "True")) (arm (PTuple (PCon "KindEffect") (PCon "KindEffect")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig true "kindName" (TyFun (TyCon "SymbolKind") (TyCon "String")))
(DFunDef false "kindName" ((PCon "KindValue")) (ELit (LString "value")))
(DFunDef false "kindName" ((PCon "KindType")) (ELit (LString "type")))
(DFunDef false "kindName" ((PCon "KindInterface")) (ELit (LString "interface")))
(DFunDef false "kindName" ((PCon "KindConstructor")) (ELit (LString "constructor")))
(DFunDef false "kindName" ((PCon "KindField")) (ELit (LString "field")))
(DFunDef false "kindName" ((PCon "KindMethod")) (ELit (LString "method")))
(DFunDef false "kindName" ((PCon "KindEffect")) (ELit (LString "effect")))
(DData Public "Symbol" () ((variant "Symbol" (ConNamed (field "syOrdinal" (TyCon "Int")) (field "syKey" (TyCon "String")) (field "syKind" (TyCon "SymbolKind")) (field "syName" (TyCon "String")) (field "syModule" (TyCon "String")) (field "syOwner" (TyApp (TyCon "Option") (TyCon "String"))) (field "sySite" (TyCon "Site")) (field "syExact" (TyCon "Bool")) (field "syPublic" (TyCon "Bool")) (field "syLibrary" (TyCon "Bool")) (field "syFirst" (TyCon "Int")) (field "syLast" (TyCon "Int")) (field "syRows" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))) ())
(DTypeAlias true "Session" () (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Snapshot"))))
(DTypeSig true "newSession" (TyFun (TyCon "Unit") (TyCon "Session")))
(DFunDef false "newSession" ((PLit LUnit)) (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "keptSnapshots" (TyCon "Int"))
(DFunDef false "keptSnapshots" () (ELit (LInt 2)))
(DTypeSig false "walkLimit" (TyCon "Int"))
(DFunDef false "walkLimit" () (ELit (LInt 100000)))
(DTypeSig true "openSnapshot" (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Snapshot"))))))
(DFunDef false "openSnapshot" ((PVar "session") (PVar "stdlibDir") (PVar "path")) (EApp (EApp (EApp (EVar "snapshotOf") (EVar "session")) (EVar "stdlibDir")) (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "path"))))
(DTypeSig false "rootOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "rootOf" ((PVar "stdlibDir") (PVar "path")) (EBlock (DoLet false false (PVar "entry") (EMatch (EApp (EVar "listDir") (EVar "path")) (arm (PCon "Ok" PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "/main.mdk")))) (arm (PCon "Err" PWild) () (EVar "path")))) (DoExpr (EApp (EVar "projectDirOf") (EApp (EApp (EVar "deriveProject") (EVar "stdlibDir")) (EVar "entry"))))))
(DTypeSig false "snapshotOf" (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Snapshot"))))))
(DFunDef false "snapshotOf" ((PVar "session") (PVar "stdlibDir") (PVar "root")) (EBlock (DoLet false false (PVar "files") (EApp (EApp (EVar "gatherFiles") (EVar "stdlibDir")) (EVar "root"))) (DoLet false false (PVar "id") (EApp (EApp (EVar "digestOf") (EVar "root")) (EVar "files"))) (DoExpr (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "s") "snId") (EVar "id")) (EBinOp "==" (EFieldAccess (EVar "s") "snRoot") (EVar "root"))))) (EUnOp "!" (EVar "session"))) (arm (PCon "Some" (PVar "snap")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "session")) (EBinOp "::" (EVar "snap") (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EBinOp "/=" (EFieldAccess (EVar "s") "snId") (EVar "id")))) (EUnOp "!" (EVar "session")))))) (DoExpr (EVar "snap")))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "session")) (EApp (EApp (EVar "take") (EBinOp "-" (EVar "keptSnapshots") (ELit (LInt 1)))) (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EBinOp "/=" (EFieldAccess (EVar "s") "snRoot") (EVar "root")))) (EUnOp "!" (EVar "session")))))) (DoLet false false (PVar "snap") (EApp (EApp (EApp (EApp (EVar "buildSnapshot") (EVar "stdlibDir")) (EVar "root")) (EVar "id")) (EVar "files"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "session")) (EBinOp "::" (EVar "snap") (EUnOp "!" (EVar "session"))))) (DoExpr (EVar "snap"))))))))
(DData Private "Package" () ((variant "Package" (ConNamed (field "pkRoot" (TyCon "String")) (field "pkDeps" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))) ())
(DData Private "Gathered" () ((variant "Gathered" (ConNamed (field "gaPath" (TyCon "String")) (field "gaReal" (TyCon "String")) (field "gaPackage" (TyCon "Package")) (field "gaLibrary" (TyCon "Bool")) (field "gaText" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DData Private "Files" () ((variant "Files" (ConNamed (field "flRows" (TyApp (TyCon "List") (TyCon "Gathered"))) (field "flOthers" (TyApp (TyCon "List") (TyCon "String"))) (field "flWhole" (TyCon "Bool")) (field "flDeps" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))) ())
(DTypeSig false "gatherFiles" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Files")))))
(DFunDef false "gatherFiles" ((PVar "stdlibDir") (PVar "root")) (EBlock (DoLet false false (PVar "own") (ERecordCreate "Package" ((fa "pkRoot" (EVar "root")) (fa "pkDeps" (EApp (EVar "readDeps") (EVar "root")))))) (DoLet false false (PVar "deps") (EApp (EApp (EVar "dependencyPackages") (EListLit (EApp (EVar "canonicalOrSelf") (EVar "root")))) (EFieldAccess (EVar "own") "pkDeps"))) (DoLet false false (PVar "library") (ERecordCreate "Package" ((fa "pkRoot" (EVar "stdlibDir")) (fa "pkDeps" (EListLit))))) (DoLet false false (PVar "seen") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "whole") (EApp (EVar "Ref") (EVar "True"))) (DoLet false false (PVar "others") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "isDependency") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (DoExpr (EApp (EApp (EVar "any") (ELam ((PVar "p")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "p") "pkRoot")) (EVar "real")))) (EVar "deps")))))) (DoLet false false (PVar "isOther") (ELam ((PVar "dir")) (EIf (EBinOp "&&" (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml")))) (EApp (EVar "not") (EApp (EVar "isDependency") (EVar "dir")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "others")) (EBinOp "::" (EVar "dir") (EUnOp "!" (EVar "others"))))) (DoExpr (EVar "True"))) (EVar "False")))) (DoLet false false (PVar "project") (EApp (EApp (EApp (EApp (EApp (EVar "filesOf") (EVar "seen")) (EVar "whole")) (EVar "isOther")) (EVar "False")) (EVar "own"))) (DoLet false false (PVar "read") (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EApp (EVar "filesOf") (EVar "seen")) (EVar "whole")) (ELam (PWild) (EVar "False"))) (EVar "True"))) (EBinOp "++" (EVar "deps") (EListLit (EVar "library"))))) (DoExpr (ERecordCreate "Files" ((fa "flRows" (EBinOp "++" (EVar "project") (EVar "read"))) (fa "flOthers" (EApp (EVar "reverse") (EUnOp "!" (EVar "others")))) (fa "flWhole" (EUnOp "!" (EVar "whole"))) (fa "flDeps" (EApp (EApp (EVar "flatMap") (ELam ((PVar "p")) (EFieldAccess (EVar "p") "pkDeps"))) (EBinOp "::" (EVar "own") (EVar "deps")))))))))
(DTypeSig false "dependencyPackages" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Package"))))))
(DFunDef false "dependencyPackages" (PWild (PList)) (EListLit))
(DFunDef false "dependencyPackages" ((PVar "seen") (PCons (PTuple PWild (PVar "dir")) (PVar "rest"))) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (DoExpr (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "real")))) (EVar "seen")) (EApp (EApp (EVar "dependencyPackages") (EVar "seen")) (EVar "rest")) (EBlock (DoLet false false (PVar "found") (ERecordCreate "Package" ((fa "pkRoot" (EVar "dir")) (fa "pkDeps" (EApp (EVar "readDeps") (EVar "dir")))))) (DoExpr (EBinOp "::" (EVar "found") (EApp (EApp (EVar "dependencyPackages") (EBinOp "::" (EVar "real") (EVar "seen"))) (EBinOp "++" (EVar "rest") (EFieldAccess (EVar "found") "pkDeps"))))))))))
(DTypeSig false "filesOf" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyCon "Bool") (TyFun (TyCon "Package") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Gathered")))))))))
(DFunDef false "filesOf" ((PVar "seen") (PVar "whole") (PVar "closed") (PVar "isLibrary") (PVar "pkg")) (EBlock (DoLet false false (PTuple (PVar "paths") (PVar "complete")) (EApp (EApp (EApp (EVar "enumerateWithin") (EVar "walkLimit")) (EVar "closed")) (EFieldAccess (EVar "pkg") "pkRoot"))) (DoExpr (EIf (EApp (EVar "not") (EVar "complete")) (EApp (EApp (EVar "$setRef") (EVar "whole")) (EVar "False")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "path"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "seen"))) (EBinOp "&&" (EVar "isLibrary") (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "path")))) (EVar "None") (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EApp (EVar "Some") (ERecordCreate "Gathered" ((fa "gaPath" (EVar "path")) (fa "gaReal" (EVar "real")) (fa "gaPackage" (EVar "pkg")) (fa "gaLibrary" (EVar "isLibrary")) (fa "gaText" (EApp (EVar "okOf") (EApp (EVar "readFile") (EVar "path")))))))))))))) (EVar "paths")))))
(DTypeSig false "okOf" (TyFun (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "okOf" ((PCon "Ok" (PVar "x"))) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "okOf" ((PCon "Err" PWild)) (EVar "None"))
(DTypeSig false "digestOf" (TyFun (TyCon "String") (TyFun (TyCon "Files") (TyCon "String"))))
(DFunDef false "digestOf" ((PVar "root") (PVar "files")) (EApp (EVar "hashStringHex") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "::" (EApp (EVar "buildFingerprint") (ELit LUnit)) (EBinOp "::" (EVar "root") (EApp (EApp (EVar "map") (ELam ((PVar "f")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "f") "gaPath"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EApp (EApp (EVar "map") (EVar "hashStringHex")) (EFieldAccess (EVar "f") "gaText"))))) (ELit (LString ""))))) (EFieldAccess (EVar "files") "flRows")))))))
(DTypeSig false "buildSnapshot" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Files") (TyEffect ("IO") None (TyCon "Snapshot")))))))
(DFunDef false "buildSnapshot" ((PVar "stdlibDir") (PVar "root") (PVar "id") (PVar "files")) (EBlock (DoLet false false (PVar "roots") (EIf (EBinOp "==" (EVar "root") (EVar "stdlibDir")) (EListLit (EVar "root")) (EListLit (EVar "root") (EVar "stdlibDir")))) (DoLet false false (PVar "sources") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "byReal") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "packages") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "ids") (EApp (EApp (EVar "map") (ELam ((PVar "f")) (ETuple (EApp (EApp (EApp (EVar "canonicalPathId") (EFieldAccess (EVar "files") "flDeps")) (EVar "roots")) (EFieldAccess (EVar "f") "gaPath")) (EVar "f")))) (EFieldAccess (EVar "files") "flRows"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "mid") (PVar "f"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "f") "gaReal")) (EFieldAccess (EVar "f") "gaPath")) (EVar "byReal"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "f") "gaPath")) (EFieldAccess (EVar "f") "gaPackage")) (EVar "packages"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "f") "gaPath")) (ERecordCreate "Source" ((fa "scPath" (EFieldAccess (EVar "f") "gaPath")) (fa "scModule" (EVar "mid")) (fa "scText" (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EFieldAccess (EVar "f") "gaText"))) (fa "scLibrary" (EFieldAccess (EVar "f") "gaLibrary"))))) (EVar "sources")))))) (EVar "ids"))) (DoLet false false (PVar "unparsed") (EApp (EVar "Ref") (EApp (EApp (EVar "map") (ELam ((PVar "f")) (EFieldAccess (EVar "f") "gaPath"))) (EApp (EApp (EVar "filter") (EVar "unreadable")) (EFieldAccess (EVar "files") "flRows"))))) (DoLet false false (PVar "keyOf") (EApp (EApp (EApp (EVar "importKeys") (EVar "stdlibDir")) (EVar "sources")) (EVar "byReal"))) (DoLet false false (PVar "parse") (ELam ((PVar "path") (PVar "src")) (EMatch (EApp (EVar "parseWithPositionsOpt") (EVar "src")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "unparsed")) (EBinOp "::" (EVar "path") (EUnOp "!" (EVar "unparsed"))))) (DoExpr (EVar "None")))) (arm (PCon "Some" (PTuple (PVar "decls") (PVar "positions"))) () (EApp (EVar "Some") (ETuple (EApp (EApp (EVar "rekeyImports") (EApp (EApp (EApp (EVar "keyOf") (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "packages"))) (EVar "path")) (EVar "decls"))) (EVar "decls")) (EVar "positions"))))))) (DoLet false false (PVar "index") (EApp (EVar "buildSymbolIndex") (ERecordCreate "SymbolSources" ((fa "siRead" (ELam ((PVar "path")) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scText"))) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "sources"))))) (fa "siParse" (EVar "parse")) (fa "siRoots" (EVar "roots")) (fa "siProject" (EApp (EApp (EVar "idsOf") (EVar "False")) (EVar "ids"))) (fa "siLibrary" (EApp (EApp (EVar "idsOf") (EVar "True")) (EVar "ids"))))))) (DoLet false false (PVar "symbols") (EApp (EApp (EVar "symbolsOf") (EVar "sources")) (EVar "index"))) (DoExpr (ERecordCreate "Snapshot" ((fa "snId" (EVar "id")) (fa "snRoot" (EVar "root")) (fa "snIndex" (EApp (EVar "pack") (EVar "index"))) (fa "snImpls" (EFieldAccess (EVar "index") "impls")) (fa "snImports" (EFieldAccess (EVar "index") "modules")) (fa "snSources" (EVar "sources")) (fa "snByReal" (EVar "byReal")) (fa "snSymbols" (EApp (EVar "arrayFromList") (EVar "symbols"))) (fa "snByKey" (EApp (EVar "groupSymbols") (EVar "symbols"))) (fa "snUnparsed" (EApp (EVar "sort") (EUnOp "!" (EVar "unparsed")))) (fa "snOthers" (EFieldAccess (EVar "files") "flOthers")) (fa "snWhole" (EFieldAccess (EVar "files") "flWhole")) (fa "snLines" (EApp (EVar "Ref") (EVar "None"))) (fa "snTokens" (EApp (EVar "Ref") (EVar "None"))) (fa "snChars" (EApp (EVar "Ref") (EVar "None"))))))))
(DTypeSig false "unreadable" (TyFun (TyCon "Gathered") (TyCon "Bool")))
(DFunDef false "unreadable" ((PVar "f")) (EApp (EVar "isNone") (EFieldAccess (EVar "f") "gaText")))
(DTypeSig false "idsOf" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Gathered"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "idsOf" ((PVar "isLibrary") (PVar "ids")) (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "mid") (PVar "f"))) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "f") "gaLibrary") (EVar "isLibrary")) (EApp (EVar "isSome") (EFieldAccess (EVar "f") "gaText"))) (EApp (EVar "Some") (ETuple (EVar "mid") (EFieldAccess (EVar "f") "gaPath"))) (EVar "None")))) (EVar "ids")))
(DTypeSig false "importKeys" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Source")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Package")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))))))
(DFunDef false "importKeys" ((PVar "stdlibDir") (PVar "sources") (PVar "byReal") (PVar "pkg") (PVar "path") (PVar "decls")) (EBlock (DoLet false false (PVar "home") (EApp (EVar "dirOf") (EVar "path"))) (DoLet false false (PTuple (PVar "root") (PVar "deps")) (EMatch (EVar "pkg") (arm (PCon "Some" (PVar "p")) () (ETuple (EFieldAccess (EVar "p") "pkRoot") (EFieldAccess (EVar "p") "pkDeps"))) (arm (PCon "None") () (ETuple (EVar "home") (EListLit))))) (DoLet false false (PVar "roots") (EIf (EApp (EApp (EVar "isEntry") (EVar "path")) (EVar "decls")) (EListLit (EVar "home") (EVar "root") (EVar "stdlibDir")) (EListLit (EVar "root") (EVar "stdlibDir") (EVar "home")))) (DoExpr (ELam ((PVar "spelling")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "moduleFileOf") (EVar "deps")) (EVar "roots")) (EVar "spelling"))) (ELam ((PVar "file")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "hmGet") (EApp (EVar "canonicalOrSelf") (EVar "file"))) (EVar "byReal"))) (ELam ((PVar "known")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "hmGet") (EVar "known")) (EVar "sources"))) (ELam ((PVar "source")) (EApp (EVar "Some") (EFieldAccess (EVar "source") "scModule"))))))))))))
(DTypeSig false "isEntry" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool"))))
(DFunDef false "isEntry" ((PVar "path") (PVar "decls")) (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "path")) (EApp (EApp (EVar "any") (EVar "declaresMain")) (EVar "decls"))))
(DTypeSig false "declaresMain" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "declaresMain" ((PCon "DFunDef" PWild (PLit (LString "main")) PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "declaresMain" ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "declaresMain") (EVar "inner")))
(DFunDef false "declaresMain" (PWild) (EVar "False"))
(DTypeSig false "symbolsOf" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Source")) (TyFun (TyCon "RefIndex") (TyApp (TyCon "List") (TyCon "Symbol")))))
(DFunDef false "symbolsOf" ((PVar "sources") (PVar "index")) (EBlock (DoLet false false (PVar "groups") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "order") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EApp (EVar "addDeclared") (EVar "sources")) (EVar "groups")) (EVar "order"))) (EApp (EVar "reverse") (EFieldAccess (EVar "index") "declared")))) (DoLet false false (PVar "found") (EApp (EApp (EVar "filterMap") (ELam ((PVar "group")) (EApp (EApp (EVar "hmGet") (EVar "group")) (EVar "groups")))) (EUnOp "!" (EVar "order")))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "i") (PVar "s"))) (ERecordUpdate (EVar "s") ((fa "syOrdinal" (EVar "i")))))) (EApp (EVar "indexed") (EApp (EApp (EVar "sortOn") (ELam ((PVar "s")) (EBlock (DoLet false false (PCon "Site" (PVar "path") (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) (EFieldAccess (EVar "s") "sySite")) (DoExpr (ETuple (EApp (EVar "projectFirst") (EFieldAccess (EVar "s") "syLibrary")) (EVar "path") (EVar "line") (EVar "col") (EFieldAccess (EVar "s") "syName")))))) (EVar "found")))))))
(DTypeSig false "projectFirst" (TyFun (TyCon "Bool") (TyCon "Int")))
(DFunDef false "projectFirst" ((PVar "isLibrary")) (EIf (EVar "isLibrary") (ELit (LInt 1)) (ELit (LInt 0))))
(DTypeSig false "addDeclared" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Source")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Symbol")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Declared") (TyCon "Unit"))))))
(DFunDef false "addDeclared" ((PVar "sources") (PVar "groups") (PVar "order") (PVar "d")) (EBlock (DoLet false false (PVar "group") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "dcKey"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EFieldAccess (EVar "d") "dcOwner")))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "hmGet") (EVar "group")) (EVar "groups")) (arm (PCon "Some" (PVar "s")) () (EBlock (DoLet false false (PCon "Site" (PVar "path") PWild) (EFieldAccess (EVar "s") "sySite")) (DoLet false false (PVar "rows") (EIf (EBinOp "==" (EVar "path") (EFieldAccess (EVar "d") "dcUri")) (EBinOp "::" (ETuple (EFieldAccess (EVar "d") "dcFirst") (EFieldAccess (EVar "d") "dcLast")) (EFieldAccess (EVar "s") "syRows")) (EFieldAccess (EVar "s") "syRows"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "group")) (ERecordUpdate (EVar "s") ((fa "syPublic" (EBinOp "||" (EFieldAccess (EVar "s") "syPublic") (EFieldAccess (EVar "d") "dcPublic"))) (fa "syRows" (EVar "rows"))))) (EVar "groups"))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "group") (EUnOp "!" (EVar "order"))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "group")) (ERecordCreate "Symbol" ((fa "syOrdinal" (ELit (LInt 0))) (fa "syKey" (EFieldAccess (EVar "d") "dcKey")) (fa "syKind" (EApp (EVar "kindOf") (EVar "d"))) (fa "syName" (EFieldAccess (EVar "d") "dcName")) (fa "syModule" (EFieldAccess (EVar "d") "dcModule")) (fa "syOwner" (EFieldAccess (EVar "d") "dcOwner")) (fa "sySite" (EApp (EApp (EVar "Site") (EFieldAccess (EVar "d") "dcUri")) (EFieldAccess (EVar "d") "dcLoc"))) (fa "syExact" (EFieldAccess (EVar "d") "dcExact")) (fa "syPublic" (EFieldAccess (EVar "d") "dcPublic")) (fa "syLibrary" (EApp (EApp (EApp (EVar "option") (EVar "False")) (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scLibrary"))) (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "d") "dcUri")) (EVar "sources")))) (fa "syFirst" (EFieldAccess (EVar "d") "dcFirst")) (fa "syLast" (EFieldAccess (EVar "d") "dcLast")) (fa "syRows" (EListLit (ETuple (EFieldAccess (EVar "d") "dcFirst") (EFieldAccess (EVar "d") "dcLast"))))))) (EVar "groups")))))))))
(DTypeSig false "option" (TyFun (TyVar "b") (TyFun (TyFun (TyVar "a") (TyVar "b")) (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyVar "b")))))
(DFunDef false "option" ((PVar "fallback") (PVar "f") (PVar "x")) (EApp (EApp (EVar "optionOr") (EVar "fallback")) (EApp (EApp (EVar "map") (EVar "f")) (EVar "x"))))
(DTypeSig false "kindOf" (TyFun (TyCon "Declared") (TyCon "SymbolKind")))
(DFunDef false "kindOf" ((PVar "d")) (EIf (EBinOp "==" (EFieldAccess (EVar "d") "dcNs") (EVar "nsTy")) (EIf (EBinOp "==" (EFieldAccess (EVar "d") "dcForm") (EVar "FormInterface")) (EVar "KindInterface") (EVar "KindType")) (EIf (EBinOp "==" (EFieldAccess (EVar "d") "dcNs") (EVar "nsCtor")) (EVar "KindConstructor") (EIf (EBinOp "==" (EFieldAccess (EVar "d") "dcNs") (EVar "nsField")) (EVar "KindField") (EIf (EBinOp "==" (EFieldAccess (EVar "d") "dcNs") (EVar "nsMethod")) (EVar "KindMethod") (EIf (EBinOp "==" (EFieldAccess (EVar "d") "dcNs") (EVar "nsEffect")) (EVar "KindEffect") (EIf (EVar "otherwise") (EVar "KindValue") (EApp (EVar "$fallthrough") (ELit LUnit)))))))))
(DTypeSig false "groupSymbols" (TyFun (TyApp (TyCon "List") (TyCon "Symbol")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Symbol")))))
(DFunDef false "groupSymbols" ((PVar "symbols")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "s") "syKey")) (EBinOp "::" (EVar "s") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "s") "syKey")) (EVar "table"))))) (EVar "table")))) (EApp (EVar "reverse") (EVar "symbols")))) (DoExpr (EVar "table"))))
(DTypeSig false "symbolsOfKey" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Symbol")))))
(DFunDef false "symbolsOfKey" ((PVar "snap") (PVar "key")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "snap") "snByKey"))))
(DTypeSig false "textOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "textOf" ((PVar "snap") (PVar "path")) (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scText"))) (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "snap") "snSources"))))
(DTypeSig false "inProject" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "inProject" ((PVar "snap") (PVar "path")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (ELam ((PVar "s")) (EApp (EVar "not") (EFieldAccess (EVar "s") "scLibrary")))) (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "snap") "snSources"))))
(DTypeSig true "pathInSnapshot" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "pathInSnapshot" ((PVar "snap") (PVar "file")) (EApp (EApp (EVar "hmGet") (EApp (EVar "canonicalOrSelf") (EVar "file"))) (EFieldAccess (EVar "snap") "snByReal")))
(DTypeSig true "sourceText" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "sourceText" ((PVar "snap") (PVar "path")) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scText"))) (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "snap") "snSources"))))
(DTypeSig true "handleOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyCon "String"))))
(DFunDef false "handleOf" ((PVar "snap") (PVar "s")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "snap") "snId"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "s") "syOrdinal")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString ""))))
(DData Public "HandleError" () ((variant "MalformedHandle" (ConPos)) (variant "StaleHandle" (ConPos (TyCon "String")))) ())
(DTypeSig true "resolveHandle" (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "HandleError")) (TyTuple (TyCon "Snapshot") (TyCon "Symbol"))))))))
(DFunDef false "resolveHandle" ((PVar "session") (PVar "stdlibDir") (PVar "handle")) (EMatch (EApp (EApp (EVar "split") (ELit (LString ":"))) (EVar "handle")) (arm (PCons (PVar "id") (PCons (PVar "place") (PVar "name"))) () (EMatch (EApp (EVar "stringToInt") (EVar "place")) (arm (PCon "None") () (EApp (EVar "Err") (EVar "MalformedHandle"))) (arm (PCon "Some" (PVar "i")) () (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "s")) (EBinOp "==" (EFieldAccess (EVar "s") "snId") (EVar "id")))) (EUnOp "!" (EVar "session"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "StaleHandle") (EApp (EApp (EVar "join") (ELit (LString ":"))) (EVar "name"))))) (arm (PCon "Some" (PVar "held")) () (EBlock (DoLet false false (PVar "now") (EApp (EApp (EApp (EVar "snapshotOf") (EVar "session")) (EVar "stdlibDir")) (EFieldAccess (EVar "held") "snRoot"))) (DoExpr (EIf (EBinOp "/=" (EFieldAccess (EVar "now") "snId") (EVar "id")) (EApp (EVar "Err") (EApp (EVar "StaleHandle") (EApp (EApp (EVar "join") (ELit (LString ":"))) (EVar "name")))) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EFieldAccess (EVar "now") "snSymbols")))) (EApp (EVar "Err") (EVar "MalformedHandle")) (EBlock (DoLet false false (PVar "symbol") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "now") "snSymbols"))) (DoExpr (EIf (EBinOp "==" (EFieldAccess (EVar "symbol") "syName") (EApp (EApp (EVar "join") (ELit (LString ":"))) (EVar "name"))) (EApp (EVar "Ok") (ETuple (EVar "now") (EVar "symbol"))) (EApp (EVar "Err") (EVar "MalformedHandle")))))))))))))) (arm PWild () (EApp (EVar "Err") (EVar "MalformedHandle")))))
(DData Public "Tok" () ((variant "Tok" (ConNamed (field "tkText" (TyCon "String")) (field "tkLoc" (TyCon "Loc")) (field "tkQualifier" (TyCon "Bool")) (field "tkLabel" (TyCon "Bool"))))) ())
(DTypeSig true "identifierTokens" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Tok"))))
(DFunDef false "identifierTokens" ((PVar "src")) (ELetGroup ((lgb "go" (clause ((PVar "index") (PCons (PVar "t") (PVar "ts")) (PCons (PTuple (PVar "start") (PVar "end")) (PVar "os"))) (EMatch (EApp (EVar "named") (EVar "t")) (arm (PCon "Some" (PTuple (PVar "text") (PVar "upper"))) () (EMatch (EApp (EApp (EApp (EVar "locBetween") (EVar "index")) (EVar "start")) (EVar "end")) (arm (PCon "Some" (PVar "loc")) () (EBinOp "::" (ERecordCreate "Tok" ((fa "tkText" (EVar "text")) (fa "tkLoc" (EVar "loc")) (fa "tkQualifier" (EBinOp "&&" (EVar "upper") (EApp (EApp (EVar "nextIs") (EVar "isDot")) (EVar "ts")))) (fa "tkLabel" (EApp (EApp (EVar "nextIs") (EVar "isColon")) (EVar "ts"))))) (EApp (EApp (EApp (EVar "go") (EVar "index")) (EVar "ts")) (EVar "os")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "go") (EVar "index")) (EVar "ts")) (EVar "os"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "go") (EVar "index")) (EVar "ts")) (EVar "os"))))) (clause (PWild PWild PWild) (EListLit))) (lgb "named" (clause ((PCon "TIdent" (PVar "x"))) (EApp (EVar "Some") (ETuple (EVar "x") (EVar "False")))) (clause ((PCon "TUpper" (PVar "x"))) (EApp (EVar "Some") (ETuple (EVar "x") (EVar "True")))) (clause (PWild) (EVar "None"))) (lgb "nextIs" (clause ((PVar "p") (PCons (PVar "t") PWild)) (EApp (EVar "p") (EVar "t"))) (clause (PWild (PList)) (EVar "False"))) (lgb "isDot" (clause ((PCon "TDot")) (EVar "True")) (clause (PWild) (EVar "False"))) (lgb "isColon" (clause ((PCon "TColon")) (EVar "True")) (clause (PWild) (EVar "False")))) (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "src"))) (DoLet false false (PTuple (PVar "tokens") (PVar "offsets")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "index")) (EVar "tokens")) (EVar "offsets"))))))
(DTypeSig false "tokensOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Tok")))))
(DFunDef false "tokensOf" ((PVar "snap")) (EApp (EApp (EApp (EVar "recall") (EVar "snap")) (EFieldAccess (EVar "snap") "snTokens")) (EVar "identifierTokens")))
(DTypeSig false "linesOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyApp (TyCon "Array") (TyCon "String")))))
(DFunDef false "linesOf" ((PVar "snap")) (EApp (EApp (EApp (EVar "recall") (EVar "snap")) (EFieldAccess (EVar "snap") "snLines")) (EBinOp ">>" (EVar "textLines") (EVar "arrayFromList"))))
(DTypeSig false "locBetween" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "locBetween" ((PVar "index") (PVar "start") (PVar "end")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToSourcePosition") (EVar "index")) (EVar "start"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "sl") (PVar "sc")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToSourcePosition") (EVar "index")) (EVar "end"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "el") (PVar "ec")) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec"))))))))))))
(DTypeSig true "tokenAt" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Tok")))))))
(DFunDef false "tokenAt" ((PVar "src") (PVar "tokens") (PVar "line") (PVar "col")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "utf16PositionToOffset") (EApp (EVar "indexSource") (EVar "src"))) (EVar "line")) (EVar "col"))) (ELam ((PVar "offset")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToSourcePosition") (EApp (EVar "indexSource") (EVar "src"))) (EVar "offset"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "l") (PVar "c")) () (EApp (EApp (EVar "find") (ELam ((PVar "t")) (EBlock (DoLet false false (PCon "Loc" PWild (PVar "sl") (PVar "sc") PWild (PVar "ec")) (EFieldAccess (EVar "t") "tkLoc")) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "sl") (EVar "l")) (EBinOp "<=" (EVar "sc") (EVar "c"))) (EBinOp "<=" (EVar "c") (EVar "ec"))))))) (EVar "tokens")))))))))
(DTypeSig true "tokensOnLine" (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Tok")))))
(DFunDef false "tokensOnLine" ((PVar "tokens") (PVar "line")) (EApp (EApp (EVar "filter") (ELam ((PVar "t")) (EBinOp "==" (EApp (EVar "locLine") (EFieldAccess (EVar "t") "tkLoc")) (EBinOp "+" (EVar "line") (ELit (LInt 1)))))) (EVar "tokens")))
(DTypeSig false "locLine" (TyFun (TyCon "Loc") (TyCon "Int")))
(DFunDef false "locLine" ((PCon "Loc" PWild (PVar "l") PWild PWild PWild)) (EVar "l"))
(DTypeSig false "locCol" (TyFun (TyCon "Loc") (TyCon "Int")))
(DFunDef false "locCol" ((PCon "Loc" PWild PWild (PVar "c") PWild PWild)) (EVar "c"))
(DData Public "Target" () ((variant "OfSymbol" (ConPos (TyCon "Symbol"))) (variant "OfLocal" (ConPos (TyCon "String") (TyCon "String")))) ())
(DData Public "Answer" () ((variant "Names" (ConPos (TyCon "Target"))) (variant "OneOf" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "Target")))) (variant "Unbound" (ConPos (TyCon "String"))) (variant "NoName" (ConPos))) ())
(DTypeSig true "targetAt" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyCon "Tok") (TyCon "Answer"))))))
(DFunDef false "targetAt" ((PVar "snap") (PVar "path") (PVar "tokens") (PVar "tok")) (EMatch (EApp (EApp (EApp (EVar "memberAt") (EVar "snap")) (EVar "path")) (EVar "tok")) (arm (PCon "Some" (PVar "s")) () (EApp (EVar "Names") (EApp (EVar "OfSymbol") (EVar "s")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "keys") (EMatch (EApp (EApp (EApp (EVar "bindersAtToken") (EFieldAccess (EVar "snap") "snIndex")) (EVar "path")) (EFieldAccess (EVar "tok") "tkLoc")) (arm (PList) () (EIf (EFieldAccess (EVar "tok") "tkQualifier") (EListLit) (EApp (EApp (EApp (EApp (EVar "looseKeysAt") (EVar "snap")) (EVar "path")) (EVar "tokens")) (EVar "tok")))) (arm (PVar "found") () (EVar "found")))) (DoExpr (EMatch (EVar "keys") (arm (PList) () (EVar "NoName")) (arm PWild () (EApp (EApp (EVar "answerOf") (EFieldAccess (EVar "tok") "tkText")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "targetsOfKey") (EVar "snap")) (EVar "path")) (EVar "tok"))) (EVar "keys"))))))))))
(DTypeSig false "memberAt" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Tok") (TyApp (TyCon "Option") (TyCon "Symbol"))))))
(DFunDef false "memberAt" ((PVar "snap") (PVar "path") (PVar "tok")) (EBlock (DoLet false true (PVar "declaresIt") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "s") "syExact")) (EBinOp "==" (EFieldAccess (EVar "s") "syName") (EFieldAccess (EVar "tok") "tkText"))) (EApp (EApp (EApp (EVar "declares") (EVar "path")) (EApp (EVar "locLine") (EFieldAccess (EVar "tok") "tkLoc"))) (EVar "s"))) (EBinOp "==" (EApp (EVar "siteOrder") (EApp (EApp (EVar "memberSite") (EVar "snap")) (EVar "s"))) (ETuple (EVar "path") (EApp (EVar "locLine") (EFieldAccess (EVar "tok") "tkLoc")) (EApp (EVar "locCol") (EFieldAccess (EVar "tok") "tkLoc"))))) (EBinOp "/=" (EApp (EVar "siteOrder") (EApp (EApp (EVar "memberSite") (EVar "snap")) (EVar "s"))) (EApp (EVar "siteOrder") (EFieldAccess (EVar "s") "sySite")))))) (DoExpr (EApp (EApp (EVar "find") (EVar "declaresIt")) (EApp (EVar "toList") (EFieldAccess (EVar "snap") "snSymbols"))))))
(DTypeSig false "answerOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyCon "Answer"))))
(DFunDef false "answerOf" ((PVar "name") (PList)) (EApp (EVar "Unbound") (EVar "name")))
(DFunDef false "answerOf" (PWild (PList (PVar "t"))) (EApp (EVar "Names") (EVar "t")))
(DFunDef false "answerOf" ((PVar "name") (PVar "ts")) (EApp (EApp (EVar "OneOf") (EApp (EApp (EVar "whyMany") (EVar "name")) (EVar "ts"))) (EVar "ts")))
(DTypeSig false "whyMany" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyCon "String"))))
(DFunDef false "whyMany" ((PVar "name") (PVar "ts")) (EIf (EApp (EApp (EVar "all") (EVar "isField")) (EVar "ts")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a record field, which is chosen by the record's type; these are the fields of that name this file can reach"))) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is bound by more than one import")))))
(DTypeSig false "isField" (TyFun (TyCon "Target") (TyCon "Bool")))
(DFunDef false "isField" ((PCon "OfSymbol" (PVar "s"))) (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindField")))
(DFunDef false "isField" ((PCon "OfLocal" PWild PWild)) (EVar "False"))
(DTypeSig false "targetsOfKey" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Tok") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Target")))))))
(DFunDef false "targetsOfKey" ((PVar "snap") (PVar "path") (PVar "tok") (PVar "key")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\t"))) (EVar "key")) (arm (PList PWild (PLit (LString "local")) (PVar "name") PWild) () (EListLit (EApp (EApp (EVar "OfLocal") (EVar "key")) (EVar "name")))) (arm (PList PWild (PVar "ns") (PVar "name")) () (EIf (EBinOp "==" (EVar "ns") (EVar "nsField")) (EApp (EApp (EVar "map") (EVar "OfSymbol")) (EApp (EApp (EApp (EApp (EVar "fieldsAt") (EVar "snap")) (EVar "path")) (EVar "tok")) (EVar "name"))) (EApp (EApp (EVar "map") (EVar "OfSymbol")) (EApp (EApp (EVar "symbolsOfKey") (EVar "snap")) (EVar "key"))))) (arm PWild () (EListLit))))
(DTypeSig false "fieldsAt" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Tok") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Symbol")))))))
(DFunDef false "fieldsAt" ((PVar "snap") (PVar "path") (PVar "tok") (PVar "name")) (EBlock (DoLet false false (PVar "reached") (EApp (EApp (EVar "modulesReached") (EVar "snap")) (EVar "path"))) (DoLet false false (PVar "known") (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EApp (EApp (EVar "symbolsOfKey") (EVar "snap")) (EApp (EApp (EApp (EVar "mkKey") (EVar "m")) (EVar "nsField")) (EVar "name"))))) (EVar "reached"))) (DoExpr (EMatch (EApp (EApp (EVar "filter") (EApp (EApp (EVar "declares") (EVar "path")) (EApp (EVar "locLine") (EFieldAccess (EVar "tok") "tkLoc")))) (EVar "known")) (arm (PList) () (EVar "known")) (arm (PVar "own") () (EVar "own"))))))
(DTypeSig false "declares" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Symbol") (TyCon "Bool")))))
(DFunDef false "declares" ((PVar "path") (PVar "line") (PVar "s")) (EBlock (DoLet false false (PCon "Site" (PVar "at") PWild) (EFieldAccess (EVar "s") "sySite")) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "at") (EVar "path")) (EBinOp "<=" (EFieldAccess (EVar "s") "syFirst") (EVar "line"))) (EBinOp "<=" (EVar "line") (EFieldAccess (EVar "s") "syLast"))))))
(DTypeSig false "modulesReached" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "modulesReached" ((PVar "snap") (PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "snap") "snSources")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "source")) () (EBlock (DoLet false false (PVar "seen") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "order") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "visitModules") (EFieldAccess (EVar "snap") "snImports")) (EVar "seen")) (EVar "order")) (EListLit (EFieldAccess (EVar "source") "scModule") (ELit (LString "core"))))) (DoExpr (EApp (EVar "reverse") (EUnOp "!" (EVar "order"))))))))
(DTypeSig false "visitModules" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "visitModules" ((PVar "imports") (PVar "seen") (PVar "order")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "m") (PVar "rest"))) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "m")) (EVar "seen"))) (EApp (EVar "go") (EVar "rest")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "m")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "m") (EUnOp "!" (EVar "order"))))) (DoExpr (EApp (EVar "go") (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "m")) (EVar "imports"))) (EVar "rest"))))))))) (EVar "go")))
(DData Private "Group" () ((variant "Group" (ConNamed (field "gpUri" (TyCon "String")) (field "gpFirst" (TyCon "Int")) (field "gpLast" (TyCon "Int")) (field "gpName" (TyCon "String"))))) ())
(DTypeSig false "groupOf" (TyFun (TyCon "LooseUse") (TyCon "Group")))
(DFunDef false "groupOf" ((PVar "u")) (ERecordCreate "Group" ((fa "gpUri" (EFieldAccess (EVar "u") "luUri")) (fa "gpFirst" (EFieldAccess (EVar "u") "luFirst")) (fa "gpLast" (EFieldAccess (EVar "u") "luLast")) (fa "gpName" (EFieldAccess (EVar "u") "luName")))))
(DTypeSig false "inGroup" (TyFun (TyCon "Group") (TyFun (TyCon "LooseUse") (TyCon "Bool"))))
(DFunDef false "inGroup" ((PVar "g") (PVar "u")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNone") (EFieldAccess (EVar "u") "luAt")) (EBinOp "==" (EFieldAccess (EVar "u") "luFirst") (EFieldAccess (EVar "g") "gpFirst"))) (EBinOp "==" (EFieldAccess (EVar "u") "luName") (EFieldAccess (EVar "g") "gpName"))))
(DTypeSig false "groupTokens" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyCon "Group") (TyTuple (TyApp (TyCon "List") (TyCon "LooseUse")) (TyApp (TyCon "List") (TyCon "Tok")))))))
(DFunDef false "groupTokens" ((PVar "snap") (PVar "tokens") (PVar "g")) (EBlock (DoLet false false (PVar "uses") (EApp (EApp (EVar "filter") (EApp (EVar "inGroup") (EVar "g"))) (EApp (EApp (EApp (EVar "looseUsesNamed") (EFieldAccess (EVar "snap") "snIndex")) (EFieldAccess (EVar "g") "gpUri")) (EFieldAccess (EVar "g") "gpName")))) (DoLet false false (PVar "named") (EApp (EApp (EVar "filter") (ELam ((PVar "t")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "t") "tkText") (EFieldAccess (EVar "g") "gpName")) (EApp (EVar "not") (EFieldAccess (EVar "t") "tkQualifier"))) (EBinOp "<=" (EFieldAccess (EVar "g") "gpFirst") (EApp (EVar "locLine") (EFieldAccess (EVar "t") "tkLoc")))) (EBinOp "<=" (EApp (EVar "locLine") (EFieldAccess (EVar "t") "tkLoc")) (EFieldAccess (EVar "g") "gpLast"))))) (EVar "tokens"))) (DoLet false false (PVar "taken") (EApp (EApp (EApp (EApp (EVar "occurrenceStarts") (EFieldAccess (EVar "snap") "snIndex")) (EFieldAccess (EVar "g") "gpUri")) (EFieldAccess (EVar "g") "gpFirst")) (EFieldAccess (EVar "g") "gpLast"))) (DoExpr (ETuple (EVar "uses") (EApp (EApp (EVar "filter") (ELam ((PVar "t")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "placeOf") (EFieldAccess (EVar "t") "tkLoc"))))) (EVar "taken"))))) (EVar "named"))))))
(DTypeSig false "placeOf" (TyFun (TyCon "Loc") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "placeOf" ((PVar "loc")) (ETuple (EApp (EVar "locLine") (EVar "loc")) (EApp (EVar "locCol") (EVar "loc"))))
(DTypeSig false "looseKeysAt" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyCon "Tok") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "looseKeysAt" ((PVar "snap") (PVar "path") (PVar "tokens") (PVar "tok")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "locLine") (EFieldAccess (EVar "tok") "tkLoc"))) (DoLet false false (PVar "here") (EApp (EApp (EVar "filter") (ELam ((PVar "u")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNone") (EFieldAccess (EVar "u") "luAt")) (EBinOp "<=" (EFieldAccess (EVar "u") "luFirst") (EVar "line"))) (EBinOp "<=" (EVar "line") (EFieldAccess (EVar "u") "luLast"))))) (EApp (EApp (EApp (EVar "looseUsesNamed") (EFieldAccess (EVar "snap") "snIndex")) (EVar "path")) (EFieldAccess (EVar "tok") "tkText")))) (DoExpr (EMatch (EVar "here") (arm (PList) () (EListLit)) (arm (PCons (PVar "u") PWild) () (EBlock (DoLet false false (PTuple (PVar "uses") (PVar "free")) (EApp (EApp (EApp (EVar "groupTokens") (EVar "snap")) (EVar "tokens")) (EApp (EVar "groupOf") (EVar "u")))) (DoExpr (EIf (EApp (EApp (EVar "any") (ELam ((PVar "t")) (EBinOp "==" (EApp (EVar "placeOf") (EFieldAccess (EVar "t") "tkLoc")) (EApp (EVar "placeOf") (EFieldAccess (EVar "tok") "tkLoc"))))) (EVar "free")) (EApp (EVar "unique") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EFieldAccess (EVar "x") "luKey"))) (EVar "uses"))) (EListLit)))))))))
(DTypeSig true "definitionSite" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Target") (TyApp (TyCon "Option") (TyCon "Site")))))
(DFunDef false "definitionSite" ((PVar "snap") (PCon "OfLocal" (PVar "key") PWild)) (EApp (EVar "head") (EApp (EApp (EVar "localSites") (EVar "snap")) (EVar "key"))))
(DFunDef false "definitionSite" ((PVar "snap") (PCon "OfSymbol" (PVar "s"))) (EIf (EFieldAccess (EVar "s") "syExact") (EApp (EVar "Some") (EFieldAccess (EVar "s") "sySite")) (EIf (EVar "otherwise") (EApp (EVar "Some") (EApp (EApp (EVar "memberSite") (EVar "snap")) (EVar "s"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "localSites" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Site")))))
(DFunDef false "localSites" ((PVar "snap") (PVar "key")) (EBlock (DoLet false false (PVar "binders") (EApp (EApp (EVar "filter") (ELam ((PVar "u")) (EFieldAccess (EVar "u") "luBinder"))) (EApp (EApp (EVar "looseUsesOf") (EFieldAccess (EVar "snap") "snIndex")) (EVar "key")))) (DoLet false false (PTuple (PVar "placed") PWild) (EApp (EApp (EApp (EVar "placeLoose") (EVar "snap")) (EVar "key")) (EVar "binders"))) (DoExpr (EApp (EVar "ordered") (EBinOp "++" (EApp (EApp (EVar "filter") (EVar "isPlaced")) (EApp (EApp (EVar "map") (EVar "siteOf")) (EApp (EApp (EVar "defsOf") (EFieldAccess (EVar "snap") "snIndex")) (EVar "key")))) (EVar "placed"))))))
(DTypeSig false "isPlaced" (TyFun (TyCon "Site") (TyCon "Bool")))
(DFunDef false "isPlaced" ((PCon "Site" PWild (PVar "loc"))) (EBinOp ">" (EApp (EVar "locLine") (EVar "loc")) (ELit (LInt 0))))
(DTypeSig false "siteOf" (TyFun (TyTuple (TyCon "String") (TyCon "Loc")) (TyCon "Site")))
(DFunDef false "siteOf" ((PTuple (PVar "path") (PVar "loc"))) (EApp (EApp (EVar "Site") (EVar "path")) (EVar "loc")))
(DTypeSig true "siteOrder" (TyFun (TyCon "Site") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "siteOrder" ((PCon "Site" (PVar "path") (PVar "loc"))) (ETuple (EVar "path") (EApp (EVar "locLine") (EVar "loc")) (EApp (EVar "locCol") (EVar "loc"))))
(DTypeSig false "memberSite" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyCon "Site"))))
(DFunDef false "memberSite" ((PVar "snap") (PVar "s")) (EBlock (DoLet false false (PCon "Site" (PVar "path") (PVar "loc")) (EFieldAccess (EVar "s") "sySite")) (DoLet false true (PVar "candidate") (ELam ((PVar "t")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "t") "tkText") (EFieldAccess (EVar "s") "syName")) (EBinOp "<=" (EFieldAccess (EVar "s") "syFirst") (EApp (EVar "locLine") (EFieldAccess (EVar "t") "tkLoc")))) (EBinOp "<=" (EApp (EVar "locLine") (EFieldAccess (EVar "t") "tkLoc")) (EFieldAccess (EVar "s") "syLast"))) (EBinOp "/=" (EApp (EVar "placeOf") (EFieldAccess (EVar "t") "tkLoc")) (EApp (EVar "placeOf") (EVar "loc")))) (EBinOp "||" (EFieldAccess (EVar "t") "tkLabel") (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindConstructor")) (EApp (EVar "not") (EFieldAccess (EVar "t") "tkQualifier"))))))) (DoExpr (EMatch (EApp (EApp (EVar "find") (EVar "candidate")) (EApp (EApp (EVar "tokensOf") (EVar "snap")) (EVar "path"))) (arm (PCon "Some" (PVar "t")) () (EApp (EApp (EVar "Site") (EVar "path")) (EFieldAccess (EVar "t") "tkLoc"))) (arm (PCon "None") () (EFieldAccess (EVar "s") "sySite"))))))
(DData Public "References" () ((variant "References" (ConNamed (field "rfSites" (TyApp (TyCon "List") (TyCon "Site"))) (field "rfImports" (TyApp (TyCon "List") (TyCon "Site"))) (field "rfUnplaced" (TyApp (TyCon "List") (TyTuple (TyCon "Site") (TyCon "Int")))) (field "rfPossible" (TyCon "Int"))))) ())
(DTypeSig false "noReferences" (TyCon "References"))
(DFunDef false "noReferences" () (ERecordCreate "References" ((fa "rfSites" (EListLit)) (fa "rfImports" (EListLit)) (fa "rfUnplaced" (EListLit)) (fa "rfPossible" (ELit (LInt 0))))))
(DTypeSig true "references" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Bool") (TyFun (TyCon "Target") (TyCon "References")))))
(DFunDef false "references" ((PVar "snap") (PVar "withDefinition") (PCon "OfLocal" (PVar "key") PWild)) (EApp (EApp (EApp (EApp (EVar "usesOfKey") (EVar "snap")) (EVar "withDefinition")) (EVar "None")) (EVar "key")))
(DFunDef false "references" ((PVar "snap") (PVar "withDefinition") (PCon "OfSymbol" (PVar "s"))) (EIf (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindField")) (EApp (EApp (EApp (EVar "fieldReferences") (EVar "snap")) (EVar "withDefinition")) (EVar "s")) (EApp (EApp (EApp (EApp (EVar "usesOfKey") (EVar "snap")) (EVar "withDefinition")) (EApp (EVar "Some") (EVar "s"))) (EFieldAccess (EVar "s") "syKey"))))
(DTypeSig false "usesOfKey" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Symbol")) (TyFun (TyCon "String") (TyCon "References"))))))
(DFunDef false "usesOfKey" ((PVar "snap") (PVar "withDefinition") (PVar "symbol") (PVar "key")) (EBlock (DoLet false false (PVar "index") (EFieldAccess (EVar "snap") "snIndex")) (DoLet false false (PVar "declared") (EIf (EVar "withDefinition") (EApp (EApp (EApp (EVar "declarationSites") (EVar "snap")) (EVar "symbol")) (EVar "key")) (EListLit))) (DoLet false false (PTuple (PVar "placed") (PVar "unnamed")) (EApp (EApp (EVar "partitionSites") (EVar "snap")) (EApp (EApp (EVar "map") (EVar "siteOf")) (EApp (EApp (EVar "usesOf") (EVar "index")) (EVar "key"))))) (DoLet false false (PTuple (PVar "loose") (PVar "unplaced")) (EApp (EApp (EApp (EVar "placeLoose") (EVar "snap")) (EVar "key")) (EApp (EApp (EVar "filter") (ELam ((PVar "u")) (EApp (EVar "not") (EFieldAccess (EVar "u") "luBinder")))) (EApp (EApp (EVar "looseUsesOf") (EVar "index")) (EVar "key"))))) (DoExpr (ERecordCreate "References" ((fa "rfSites" (EApp (EVar "ordered") (EBinOp "++" (EBinOp "++" (EVar "declared") (EVar "placed")) (EVar "loose")))) (fa "rfImports" (EApp (EVar "ordered") (EApp (EApp (EVar "map") (EVar "siteOf")) (EApp (EApp (EVar "importSitesOf") (EVar "index")) (EVar "key"))))) (fa "rfUnplaced" (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "s")) (ETuple (EVar "s") (ELit (LInt 1))))) (EVar "unnamed")) (EVar "unplaced"))) (fa "rfPossible" (ELit (LInt 0))))))))
(DTypeSig false "ordered" (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyCon "List") (TyCon "Site"))))
(DFunDef false "ordered" ((PVar "sites")) (EApp (EApp (EVar "map") (ELam ((PTuple PWild (PVar "s"))) (EVar "s"))) (EApp (EVar "dedupe") (EApp (EApp (EVar "sortOn") (EVar "fst")) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (ETuple (EApp (EVar "siteOrder") (EVar "s")) (EVar "s")))) (EVar "sites"))))))
(DTypeSig false "dedupe" (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Int")) (TyCon "Site"))) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Int")) (TyCon "Site")))))
(DFunDef false "dedupe" ((PCons (PVar "a") (PCons (PVar "b") (PVar "rest")))) (EIf (EBinOp "==" (EApp (EVar "fst") (EVar "a")) (EApp (EVar "fst") (EVar "b"))) (EApp (EVar "dedupe") (EBinOp "::" (EVar "a") (EVar "rest"))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "a") (EApp (EVar "dedupe") (EBinOp "::" (EVar "b") (EVar "rest")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "dedupe" ((PVar "xs")) (EVar "xs"))
(DTypeSig false "declarationSites" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "Option") (TyCon "Symbol")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Site"))))))
(DFunDef false "declarationSites" ((PVar "snap") (PCon "None") (PVar "key")) (EApp (EApp (EVar "localSites") (EVar "snap")) (EVar "key")))
(DFunDef false "declarationSites" ((PVar "snap") (PCon "Some" (PVar "s")) (PVar "key")) (EBlock (DoLet false false (PVar "sites") (EIf (EFieldAccess (EVar "s") "syExact") (EApp (EApp (EVar "map") (EVar "siteOf")) (EApp (EApp (EVar "defsOf") (EFieldAccess (EVar "snap") "snIndex")) (EVar "key"))) (EListLit (EApp (EApp (EVar "memberSite") (EVar "snap")) (EVar "s"))))) (DoExpr (EApp (EApp (EVar "filter") (EApp (EVar "inProjectSite") (EVar "snap"))) (EVar "sites")))))
(DTypeSig false "inProjectSite" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Site") (TyCon "Bool"))))
(DFunDef false "inProjectSite" ((PVar "snap") (PCon "Site" (PVar "path") PWild)) (EApp (EApp (EVar "inProject") (EVar "snap")) (EVar "path")))
(DTypeSig false "partitionSites" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyTuple (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyCon "List") (TyCon "Site"))))))
(DFunDef false "partitionSites" ((PVar "snap") (PVar "sites")) (EBlock (DoLet false false (PVar "good") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "bad") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "site")) (EIf (EApp (EApp (EVar "inProjectSite") (EVar "snap")) (EVar "site")) (EIf (EApp (EApp (EVar "isIdentifierSite") (EVar "snap")) (EVar "site")) (EApp (EApp (EVar "$setRef") (EVar "good")) (EBinOp "::" (EVar "site") (EUnOp "!" (EVar "good")))) (EApp (EApp (EVar "$setRef") (EVar "bad")) (EBinOp "::" (EVar "site") (EUnOp "!" (EVar "bad"))))) (ELit LUnit)))) (EVar "sites"))) (DoExpr (ETuple (EUnOp "!" (EVar "good")) (EUnOp "!" (EVar "bad"))))))
(DData Private "Text" () ((variant "Text" (ConNamed (field "txIndex" (TyCon "SourceIndex")) (field "txChars" (TyApp (TyCon "Array") (TyCon "Char")))))) ())
(DTypeSig false "textIn" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyCon "Text"))))
(DFunDef false "textIn" ((PVar "snap")) (EApp (EApp (EApp (EVar "recall") (EVar "snap")) (EFieldAccess (EVar "snap") "snChars")) (ELam ((PVar "src")) (ERecordCreate "Text" ((fa "txIndex" (EApp (EVar "indexSource") (EVar "src"))) (fa "txChars" (EApp (EVar "stringToChars") (EVar "src"))))))))
(DTypeSig false "isIdentifierSite" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Site") (TyCon "Bool"))))
(DFunDef false "isIdentifierSite" ((PVar "snap") (PCon "Site" (PVar "path") (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")))) (EBlock (DoLet false false (PVar "text") (EApp (EApp (EVar "textIn") (EVar "snap")) (EVar "path"))) (DoExpr (EMatch (ETuple (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EFieldAccess (EVar "text") "txIndex")) (EVar "sl")) (EVar "sc")) (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EFieldAccess (EVar "text") "txIndex")) (EVar "el")) (EVar "ec"))) (arm (PTuple (PCon "Some" (PVar "start")) (PCon "Some" (PVar "end"))) () (EBlock (DoLet false true (PVar "ident") (ELam ((PVar "i")) (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "i") (ELit (LInt 0))) (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EFieldAccess (EVar "text") "txChars")))) (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "text") "txChars")))))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "start") (EVar "end")) (EApp (EVar "not") (EApp (EVar "ident") (EBinOp "-" (EVar "start") (ELit (LInt 1)))))) (EApp (EVar "not") (EApp (EVar "ident") (EVar "end")))) (EApp (EApp (EApp (EVar "allBetween") (EVar "ident")) (EVar "start")) (EVar "end")))))) (arm PWild () (EVar "False"))))))
(DTypeSig false "allBetween" (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "allBetween" ((PVar "p") (PVar "start") (PVar "end")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EBinOp "||" (EBinOp ">=" (EVar "i") (EVar "end")) (EBinOp "&&" (EApp (EVar "p") (EVar "i")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (EApp (EVar "go") (EVar "start"))))
(DTypeSig false "placeLoose" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "LooseUse")) (TyTuple (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyCon "List") (TyTuple (TyCon "Site") (TyCon "Int"))))))))
(DFunDef false "placeLoose" ((PVar "snap") (PVar "key") (PVar "uses")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "filter") (ELam ((PVar "u")) (EApp (EApp (EVar "inProject") (EVar "snap")) (EFieldAccess (EVar "u") "luUri")))) (EVar "uses"))) (DoLet false false (PVar "located") (EApp (EApp (EVar "filterMap") (ELam ((PVar "u")) (EApp (EApp (EVar "map") (EApp (EVar "Site") (EFieldAccess (EVar "u") "luUri"))) (EFieldAccess (EVar "u") "luAt")))) (EVar "own"))) (DoLet false false (PVar "placed") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "unplaced") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "g")) (EBlock (DoLet false false (PTuple (PVar "sharing") (PVar "free")) (EApp (EApp (EApp (EVar "groupTokens") (EVar "snap")) (EApp (EApp (EVar "tokensOf") (EVar "snap")) (EFieldAccess (EVar "g") "gpUri"))) (EVar "g"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "length") (EVar "sharing")) (EApp (EVar "length") (EVar "free"))) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "u")) (EBinOp "/=" (EFieldAccess (EVar "u") "luKey") (EVar "key")))) (EVar "sharing")))) (EApp (EApp (EVar "$setRef") (EVar "placed")) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "t")) (EApp (EApp (EVar "Site") (EFieldAccess (EVar "g") "gpUri")) (EFieldAccess (EVar "t") "tkLoc")))) (EVar "free")) (EUnOp "!" (EVar "placed")))) (EBlock (DoLet false false (PVar "site") (EApp (EApp (EVar "Site") (EFieldAccess (EVar "g") "gpUri")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EFieldAccess (EVar "g") "gpFirst")) (ELit (LInt 0))) (EFieldAccess (EVar "g") "gpLast")) (ELit (LInt 0))))) (DoLet false false (PVar "held") (EApp (EApp (EVar "count") (ELam ((PVar "u")) (EBinOp "==" (EFieldAccess (EVar "u") "luKey") (EVar "key")))) (EVar "sharing"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "unplaced")) (EBinOp "::" (ETuple (EVar "site") (EVar "held")) (EUnOp "!" (EVar "unplaced"))))))))))) (EApp (EVar "groupsOf") (EApp (EApp (EVar "filter") (ELam ((PVar "u")) (EApp (EVar "isNone") (EFieldAccess (EVar "u") "luAt")))) (EVar "own"))))) (DoExpr (ETuple (EBinOp "++" (EVar "located") (EUnOp "!" (EVar "placed"))) (EApp (EVar "reverse") (EUnOp "!" (EVar "unplaced")))))))
(DTypeSig false "groupsOf" (TyFun (TyApp (TyCon "List") (TyCon "LooseUse")) (TyApp (TyCon "List") (TyCon "Group"))))
(DFunDef false "groupsOf" ((PVar "uses")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PVar "u")) (EBlock (DoLet false false (PVar "id") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "u") "luUri"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "u") "luFirst")))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "u") "luName"))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "hmGet") (EVar "id")) (EVar "seen")) (arm (PCon "Some" PWild) () (EVar "None")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "id")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EApp (EVar "Some") (EApp (EVar "groupOf") (EVar "u"))))))))))) (EVar "uses")))))
(DTypeSig false "fieldReferences" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Bool") (TyFun (TyCon "Symbol") (TyCon "References")))))
(DFunDef false "fieldReferences" ((PVar "snap") (PVar "withDefinition") (PVar "s")) (EBlock (DoLet false false (PVar "keys") (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "?ext\t")) (EApp (EVar "$core.display") (EVar "nsField"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EApp (EApp (EApp (EVar "mkKey") (EVar "m")) (EVar "nsField")) (EFieldAccess (EVar "s") "syName")))) (EApp (EVar "unique") (EApp (EApp (EVar "filterMap") (ELam ((PVar "x")) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "x") "syKind") (EVar "KindField")) (EBinOp "==" (EFieldAccess (EVar "x") "syName") (EFieldAccess (EVar "s") "syName"))) (EApp (EVar "Some") (EFieldAccess (EVar "x") "syModule")) (EVar "None")))) (EApp (EVar "toList") (EFieldAccess (EVar "snap") "snSymbols"))))))) (DoLet false false (PVar "filed") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "usesOfKey") (EVar "snap")) (EVar "False")) (EVar "None"))) (EVar "keys"))) (DoLet false false (PVar "answers") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "certain") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "answers")) (arm (PCon "Some" (PVar "b")) () (EVar "b")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EApp (EApp (EVar "symbolsOfKey") (EVar "snap")) (EApp (EApp (EApp (EVar "mkKey") (EVar "m")) (EVar "nsField")) (EFieldAccess (EVar "s") "syName"))))) (EApp (EApp (EVar "modulesReached") (EVar "snap")) (EVar "path")))) (DoLet false false (PVar "b") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EFieldAccess (EVar "x") "syOrdinal"))) (EVar "names"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "b")) (EVar "answers"))) (DoExpr (EVar "b"))))))) (DoLet false false (PVar "sites") (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "rfSites"))) (EVar "filed"))) (DoLet false false (PVar "mine") (EApp (EApp (EVar "filter") (ELam ((PCon "Site" (PVar "path") PWild)) (EBinOp "==" (EApp (EVar "certain") (EVar "path")) (EListLit (EFieldAccess (EVar "s") "syOrdinal"))))) (EVar "sites"))) (DoLet false false (PVar "shared") (EApp (EApp (EVar "filter") (ELam ((PCon "Site" (PVar "path") PWild)) (EBlock (DoLet false false (PVar "c") (EApp (EVar "certain") (EVar "path"))) (DoExpr (EBinOp "&&" (EBinOp ">" (EApp (EVar "length") (EVar "c")) (ELit (LInt 1))) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "s") "syOrdinal")))) (EVar "c"))))))) (EVar "sites"))) (DoLet false false (PVar "declared") (EIf (EVar "withDefinition") (EApp (EApp (EVar "filter") (EApp (EVar "inProjectSite") (EVar "snap"))) (EApp (EVar "toList") (EApp (EApp (EVar "definitionSite") (EVar "snap")) (EApp (EVar "OfSymbol") (EVar "s"))))) (EListLit))) (DoExpr (ERecordUpdate (EVar "noReferences") ((fa "rfSites" (EApp (EVar "ordered") (EBinOp "++" (EVar "declared") (EVar "mine")))) (fa "rfUnplaced" (EApp (EApp (EVar "filter") (ELam ((PTuple (PCon "Site" (PVar "path") PWild) PWild)) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "s") "syOrdinal")))) (EApp (EVar "certain") (EVar "path"))))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "rfUnplaced"))) (EVar "filed")))) (fa "rfPossible" (EApp (EVar "length") (EVar "shared"))))))))
(DData Public "Implementation" () ((variant "Implementation" (ConNamed (field "imInterface" (TyCon "String")) (field "imHeader" (TyCon "String")) (field "imSite" (TyCon "Site")) (field "imMethod" (TyApp (TyCon "Option") (TyCon "Site"))) (field "imDerived" (TyCon "Bool")) (field "imLibrary" (TyCon "Bool"))))) ())
(DTypeSig true "implementations" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Implementation"))))))
(DFunDef false "implementations" ((PVar "snap") (PVar "s")) (EMatch (EFieldAccess (EVar "s") "syKind") (arm (PCon "KindInterface") () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "instances") (EVar "snap")) (ELam ((PVar "i")) (EBinOp "==" (EFieldAccess (EVar "i") "isIface") (EFieldAccess (EVar "s") "syKey")))) (EVar "None")))) (arm (PCon "KindType") () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "instances") (EVar "snap")) (ELam ((PVar "i")) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "s") "syKey")))) (EFieldAccess (EVar "i") "isTypes")))) (EVar "None")))) (arm (PCon "KindMethod") () (EBlock (DoLet false false (PVar "iface") (EApp (EApp (EApp (EVar "mkKey") (EFieldAccess (EVar "s") "syModule")) (EVar "nsTy")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EFieldAccess (EVar "s") "syOwner")))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EVar "instances") (EVar "snap")) (ELam ((PVar "i")) (EBinOp "==" (EFieldAccess (EVar "i") "isIface") (EVar "iface")))) (EApp (EVar "Some") (EFieldAccess (EVar "s") "syName"))))))) (arm PWild () (EVar "None"))))
(DTypeSig false "instances" (TyFun (TyCon "Snapshot") (TyFun (TyFun (TyCon "ImplSite") (TyCon "Bool")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Implementation"))))))
(DFunDef false "instances" ((PVar "snap") (PVar "wanted") (PVar "method")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "map") (EApp (EApp (EVar "implementationOf") (EVar "snap")) (EVar "method"))) (EApp (EApp (EVar "filter") (EVar "wanted")) (EFieldAccess (EVar "snap") "snImpls")))) (DoExpr (EApp (EApp (EVar "sortOn") (ELam ((PVar "r")) (ETuple (EApp (EVar "projectFirst") (EFieldAccess (EVar "r") "imLibrary")) (EApp (EVar "siteOrder") (EFieldAccess (EVar "r") "imSite"))))) (EVar "rows")))))
(DTypeSig false "implementationOf" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "ImplSite") (TyCon "Implementation")))))
(DFunDef false "implementationOf" ((PVar "snap") (PVar "method") (PVar "i")) (EBlock (DoLet false false (PVar "iface") (EApp (EVar "lastField") (EFieldAccess (EVar "i") "isIface"))) (DoExpr (ERecordCreate "Implementation" ((fa "imInterface" (EVar "iface")) (fa "imHeader" (EApp (EApp (EApp (EVar "headerOf") (EVar "snap")) (EVar "iface")) (EVar "i"))) (fa "imSite" (EApp (EApp (EVar "Site") (EFieldAccess (EVar "i") "isUri")) (EFieldAccess (EVar "i") "isLoc"))) (fa "imMethod" (EApp (EApp (EVar "$core.andThen") (EVar "method")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "n") (PVar "l"))) (EIf (EBinOp "==" (EVar "n") (EVar "name")) (EApp (EVar "Some") (EVar "l")) (EVar "None")))) (EFieldAccess (EVar "i") "isMethods"))) (ELam ((PVar "loc")) (EApp (EVar "Some") (EApp (EApp (EVar "Site") (EFieldAccess (EVar "i") "isUri")) (EVar "loc")))))))) (fa "imDerived" (EFieldAccess (EVar "i") "isDerived")) (fa "imLibrary" (EApp (EVar "not") (EApp (EApp (EVar "inProject") (EVar "snap")) (EFieldAccess (EVar "i") "isUri")))))))))
(DTypeSig false "lastField" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "lastField" ((PVar "key")) (EMatch (EApp (EVar "reverse") (EApp (EApp (EVar "split") (ELit (LString "\t"))) (EVar "key"))) (arm (PCons (PVar "name") PWild) () (EVar "name")) (arm (PList) () (EVar "key"))))
(DTypeSig false "headerOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "ImplSite") (TyCon "String")))))
(DFunDef false "headerOf" ((PVar "snap") (PVar "iface") (PVar "i")) (EIf (EFieldAccess (EVar "i") "isDerived") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString " "))) (EApp (EApp (EVar "map") (EVar "lastField")) (EFieldAccess (EVar "i") "isTypes"))))) (ELit (LString " deriving "))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString ""))) (EBlock (DoLet false false (PVar "line") (EApp (EApp (EApp (EVar "sliceLines") (EApp (EApp (EVar "linesOf") (EVar "snap")) (EFieldAccess (EVar "i") "isUri"))) (EApp (EVar "locLine") (EFieldAccess (EVar "i") "isLoc"))) (EApp (EVar "locLine") (EFieldAccess (EVar "i") "isLoc")))) (DoExpr (EApp (EVar "trim") (EIf (EApp (EApp (EVar "endsWith") (ELit (LString " where"))) (EVar "line")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "line")) (ELit (LInt 6)))) (EVar "line")) (EVar "line")))))))
(DData Public "Scope" () ((variant "InProject" (ConPos)) (variant "InLibrary" (ConPos)) (variant "Everywhere" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Scope")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "InProject") (PCon "InProject")) () (EVar "True")) (arm (PTuple (PCon "InLibrary") (PCon "InLibrary")) () (EVar "True")) (arm (PTuple (PCon "Everywhere") (PCon "Everywhere")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "Filter" () ((variant "Filter" (ConNamed (field "fiText" (TyCon "String")) (field "fiKind" (TyApp (TyCon "Option") (TyCon "SymbolKind"))) (field "fiScope" (TyCon "Scope"))))) ())
(DTypeSig true "search" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Filter") (TyApp (TyCon "List") (TyCon "Symbol")))))
(DFunDef false "search" ((PVar "snap") (PVar "wanted")) (EBlock (DoLet false false (PTuple (PVar "inModule") (PVar "name")) (EApp (EVar "splitQuery") (EFieldAccess (EVar "wanted") "fiText"))) (DoLet false false (PVar "lowered") (EApp (EVar "toLower") (EVar "name"))) (DoLet false true (PVar "rank") (ELam ((PVar "s")) (EIf (EBinOp "==" (EFieldAccess (EVar "s") "syName") (EVar "name")) (ELit (LInt 0)) (EBlock (DoLet false false (PVar "own") (EApp (EVar "toLower") (EFieldAccess (EVar "s") "syName"))) (DoExpr (EIf (EBinOp "==" (EVar "own") (EVar "lowered")) (ELit (LInt 1)) (EIf (EApp (EApp (EVar "startsWith") (EVar "lowered")) (EVar "own")) (ELit (LInt 2)) (EIf (EApp (EApp (EVar "contains") (EVar "lowered")) (EVar "own")) (ELit (LInt 3)) (ELit (LInt 4)))))))))) (DoLet false true (PVar "keep") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "wanted") "fiKind") (EVar "None")) (EBinOp "==" (EFieldAccess (EVar "wanted") "fiKind") (EApp (EVar "Some") (EFieldAccess (EVar "s") "syKind")))) (EApp (EApp (EVar "inScope") (EFieldAccess (EVar "wanted") "fiScope")) (EVar "s"))) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "inModule") (ELit (LString ""))) (EBinOp "==" (EFieldAccess (EVar "s") "syModule") (EVar "inModule"))) (EApp (EApp (EVar "endsWith") (EBinOp "++" (EBinOp "++" (ELit (LString ".")) (EApp (EVar "$core.display") (EVar "inModule"))) (ELit (LString "")))) (EFieldAccess (EVar "s") "syModule")))))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "toList") (EFieldAccess (EVar "snap") "snSymbols")) (EApp (EVar "filterMap") (ELam ((PVar "s")) (EIf (EApp (EVar "keep") (EVar "s")) (EBlock (DoLet false false (PVar "r") (EApp (EVar "rank") (EVar "s"))) (DoExpr (EIf (EBinOp "<" (EVar "r") (ELit (LInt 4))) (EApp (EVar "Some") (ETuple (EVar "r") (EVar "s"))) (EVar "None")))) (EVar "None"))))) (EApp (EVar "sortOn") (ELam ((PTuple (PVar "r") (PVar "s"))) (ETuple (EVar "r") (EFieldAccess (EVar "s") "syOrdinal"))))) (EApp (EVar "map") (EVar "snd"))))))
(DTypeSig false "inScope" (TyFun (TyCon "Scope") (TyFun (TyCon "Symbol") (TyCon "Bool"))))
(DFunDef false "inScope" ((PCon "Everywhere") PWild) (EVar "True"))
(DFunDef false "inScope" ((PCon "InProject") (PVar "s")) (EApp (EVar "not") (EFieldAccess (EVar "s") "syLibrary")))
(DFunDef false "inScope" ((PCon "InLibrary") (PVar "s")) (EFieldAccess (EVar "s") "syLibrary"))
(DTypeSig false "splitQuery" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "splitQuery" ((PVar "text")) (EMatch (EApp (EVar "reverse") (EApp (EApp (EVar "split") (ELit (LString "."))) (EApp (EVar "trim") (EVar "text")))) (arm (PCons (PVar "name") (PCons (PVar "m") (PVar "ms"))) () (ETuple (EApp (EApp (EVar "join") (ELit (LString "."))) (EApp (EVar "reverse") (EBinOp "::" (EVar "m") (EVar "ms")))) (EVar "name"))) (arm PWild () (ETuple (ELit (LString "")) (EApp (EVar "trim") (EVar "text"))))))
(DData Public "Detail" () ((variant "Detail" (ConNamed (field "dtSymbol" (TyCon "Symbol")) (field "dtSite" (TyCon "Site")) (field "dtSignature" (TyCon "String")) (field "dtDoc" (TyCon "String"))))) ())
(DTypeSig true "detailsOf" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Symbol")) (TyApp (TyCon "List") (TyCon "Detail")))))
(DFunDef false "detailsOf" ((PVar "snap") (PVar "symbols")) (EBlock (DoLet false false (PVar "docs") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "byFile") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "s")) (EBlock (DoLet false false (PCon "Site" (PVar "path") PWild) (EFieldAccess (EVar "s") "sySite")) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EBinOp "::" (EVar "s") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "byFile"))))) (EVar "byFile")))))) (EVar "symbols"))) (DoLet false false (PVar "paths") (EApp (EVar "unique") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (ELet false (PCon "Site" (PVar "path") PWild) (EFieldAccess (EVar "s") "sySite") (EVar "path")))) (EVar "symbols")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "byFile")))) (DoLet false false (PVar "sites") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (ETuple (EVar "s") (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "s") "sySite")) (EApp (EApp (EVar "definitionSite") (EVar "snap")) (EApp (EVar "OfSymbol") (EVar "s"))))))) (EVar "own"))) (DoLet false false (PVar "texts") (EApp (EApp (EVar "docsAbove") (EApp (EApp (EVar "textOf") (EVar "snap")) (EVar "path"))) (EApp (EApp (EVar "map") (EVar "docLine")) (EVar "sites")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PTuple (PVar "s") (PVar "site")) (PVar "doc"))) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "s") "syOrdinal")) (EApp (EApp (EApp (EApp (EVar "detail") (EVar "snap")) (EVar "s")) (EVar "site")) (EVar "doc"))) (EVar "docs")))) (EApp (EApp (EVar "zipDocs") (EVar "sites")) (EVar "texts"))))))) (EVar "paths"))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PVar "s")) (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "s") "syOrdinal")) (EVar "docs")))) (EVar "symbols")))))
(DTypeSig false "zipDocs" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyCon "String"))))))
(DFunDef false "zipDocs" ((PCons (PVar "a") (PVar "as'")) (PCons (PVar "d") (PVar "ds"))) (EBinOp "::" (ETuple (EVar "a") (EVar "d")) (EApp (EApp (EVar "zipDocs") (EVar "as'")) (EVar "ds"))))
(DFunDef false "zipDocs" (PWild PWild) (EListLit))
(DTypeSig false "isMemberKind" (TyFun (TyCon "SymbolKind") (TyCon "Bool")))
(DFunDef false "isMemberKind" ((PVar "k")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "k") (EVar "KindConstructor")) (EBinOp "==" (EVar "k") (EVar "KindField"))) (EBinOp "==" (EVar "k") (EVar "KindMethod"))))
(DTypeSig false "docLine" (TyFun (TyTuple (TyCon "Symbol") (TyCon "Site")) (TyCon "Int")))
(DFunDef false "docLine" ((PTuple (PVar "s") (PCon "Site" PWild (PVar "loc")))) (EIf (EApp (EVar "isMemberKind") (EFieldAccess (EVar "s") "syKind")) (EApp (EVar "locLine") (EVar "loc")) (EFieldAccess (EVar "s") "syFirst")))
(DTypeSig false "detail" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyFun (TyCon "Site") (TyFun (TyCon "String") (TyCon "Detail"))))))
(DFunDef false "detail" ((PVar "snap") (PVar "s") (PVar "site") (PVar "doc")) (EBlock (DoLet false false (PCon "Site" (PVar "path") (PVar "loc")) (EVar "site")) (DoLet false false (PVar "text") (EApp (EApp (EVar "linesOf") (EVar "snap")) (EVar "path"))) (DoLet false false (PVar "written") (EIf (EApp (EVar "isMemberKind") (EFieldAccess (EVar "s") "syKind")) (EApp (EApp (EApp (EVar "sliceLines") (EVar "text")) (EApp (EVar "locLine") (EVar "loc"))) (EApp (EVar "locLine") (EVar "loc"))) (EIf (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindValue")) (EApp (EApp (EApp (EVar "sliceLines") (EVar "text")) (EFieldAccess (EVar "s") "syFirst")) (EApp (EApp (EVar "signatureEnd") (EVar "text")) (EVar "s"))) (EApp (EApp (EApp (EVar "sliceLines") (EVar "text")) (EFieldAccess (EVar "s") "syFirst")) (EApp (EApp (EVar "min") (EFieldAccess (EVar "s") "syLast")) (EBinOp "+" (EFieldAccess (EVar "s") "syFirst") (ELit (LInt 11)))))))) (DoExpr (ERecordCreate "Detail" ((fa "dtSymbol" (EVar "s")) (fa "dtSite" (EVar "site")) (fa "dtSignature" (EApp (EVar "trim") (EVar "written"))) (fa "dtDoc" (EVar "doc")))))))
(DTypeSig false "signatureEnd" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Symbol") (TyCon "Int"))))
(DFunDef false "signatureEnd" ((PVar "text") (PVar "s")) (EBlock (DoLet false false (PCon "Site" PWild (PVar "loc")) (EFieldAccess (EVar "s") "sySite")) (DoLet false false (PVar "head") (EApp (EApp (EApp (EVar "sliceLines") (EVar "text")) (EApp (EVar "locLine") (EVar "loc"))) (EApp (EVar "locLine") (EVar "loc")))) (DoLet false false (PVar "after") (EApp (EApp (EApp (EVar "stringSlice") (EApp (EApp (EVar "min") (EApp (EVar "stringLength") (EVar "head"))) (EBinOp "+" (EApp (EVar "locCol") (EVar "loc")) (EApp (EVar "stringLength") (EFieldAccess (EVar "s") "syName"))))) (EApp (EVar "stringLength") (EVar "head"))) (EVar "head"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString ":"))) (EApp (EVar "trim") (EVar "after"))) (EFieldAccess (EVar "s") "syLast") (EApp (EVar "locLine") (EVar "loc"))))))
(DTypeSig true "declarationText" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyCon "String"))))
(DFunDef false "declarationText" ((PVar "snap") (PVar "s")) (EBlock (DoLet false false (PCon "Site" (PVar "path") PWild) (EFieldAccess (EVar "s") "sySite")) (DoLet false false (PVar "rows") (EIf (EApp (EVar "isMemberKind") (EFieldAccess (EVar "s") "syKind")) (EListLit (ETuple (EFieldAccess (EVar "s") "syFirst") (EFieldAccess (EVar "s") "syLast"))) (EApp (EVar "unique") (EApp (EVar "sort") (EFieldAccess (EVar "s") "syRows"))))) (DoExpr (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "a") (PVar "b"))) (EApp (EApp (EApp (EVar "sliceLines") (EApp (EApp (EVar "linesOf") (EVar "snap")) (EVar "path"))) (EVar "a")) (EVar "b")))) (EVar "rows"))))))
(DTypeSig false "sliceLines" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "sliceLines" ((PVar "rows") (PVar "first") (PVar "last")) (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EVar "filterMap") (ELam ((PVar "n")) (EApp (EApp (EVar "arrayAt") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rows")))) (ERangeList (EVar "first") (EVar "last") true))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "get" false "arrayAt"))))
(DUse false (UseGroup ("driver" "loader") ((mem "DerivedProject" true) (mem "canonicalPathId" false) (mem "deriveProject" false) (mem "moduleFileOf" false) (mem "projectDirOf" false) (mem "readDeps" false) (mem "rekeyImports" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseWithPositionsOpt" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "head" false) (mem "indexed" false) (mem "reverse" false) (mem "sort" false) (mem "sortOn" false) (mem "take" false) (mem "unique" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "endsWith" false) (mem "join" false) (mem "lines" false "textLines") (mem "split" false) (mem "startsWith" false) (mem "toLower" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "dirOf" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "offsetToSourcePosition" false) (mem "sourcePositionToOffset" false) (mem "utf16PositionToOffset" false))))
(DUse false (UseGroup ("tools" "doc") ((mem "docsAbove" false))))
(DUse false (UseGroup ("tools" "packed_index") ((mem "PackedIndex" false) (mem "bindersAtToken" false) (mem "defsOf" false) (mem "importSitesOf" false) (mem "looseUsesNamed" false) (mem "looseUsesOf" false) (mem "occurrenceStarts" false) (mem "pack" false) (mem "usesOf" false))))
(DUse false (UseGroup ("tools" "refindex") ((mem "DeclForm" true) (mem "Declared" true) (mem "ImplSite" true) (mem "LooseUse" true) (mem "RefIndex" true) (mem "SymbolSources" true) (mem "buildSymbolIndex" false) (mem "enumerateWithin" false) (mem "mkKey" false) (mem "nsCtor" false) (mem "nsEffect" false) (mem "nsField" false) (mem "nsMethod" false) (mem "nsTy" false))))
(DData Public "Source" () ((variant "Source" (ConNamed (field "scPath" (TyCon "String")) (field "scModule" (TyCon "String")) (field "scText" (TyCon "String")) (field "scLibrary" (TyCon "Bool"))))) ())
(DData Abstract "Snapshot" () ((variant "Snapshot" (ConNamed (field "snId" (TyCon "String")) (field "snRoot" (TyCon "String")) (field "snIndex" (TyCon "PackedIndex")) (field "snImpls" (TyApp (TyCon "List") (TyCon "ImplSite"))) (field "snImports" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "snSources" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Source"))) (field "snByReal" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "snSymbols" (TyApp (TyCon "Array") (TyCon "Symbol"))) (field "snByKey" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Symbol")))) (field "snUnparsed" (TyApp (TyCon "List") (TyCon "String"))) (field "snOthers" (TyApp (TyCon "List") (TyCon "String"))) (field "snWhole" (TyCon "Bool")) (field "snLines" (TyApp (TyCon "Recent") (TyApp (TyCon "Array") (TyCon "String")))) (field "snTokens" (TyApp (TyCon "Recent") (TyApp (TyCon "List") (TyCon "Tok")))) (field "snChars" (TyApp (TyCon "Recent") (TyCon "Text")))))) ())
(DTypeAlias false "Recent" ("a") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyVar "a")))))
(DTypeSig false "recall" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "Recent") (TyVar "a")) (TyFun (TyFun (TyCon "String") (TyVar "a")) (TyFun (TyCon "String") (TyVar "a"))))))
(DFunDef false "recall" ((PVar "snap") (PVar "recent") (PVar "make") (PVar "path")) (EMatch (EUnOp "!" (EVar "recent")) (arm (PCon "Some" (PTuple (PVar "held") (PVar "value"))) ((GBool (EBinOp "==" (EVar "held") (EVar "path")))) (EVar "value")) (arm PWild () (EBlock (DoLet false false (PVar "value") (EApp (EVar "make") (EApp (EApp (EVar "textOf") (EVar "snap")) (EVar "path")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "recent")) (EApp (EVar "Some") (ETuple (EVar "path") (EVar "value"))))) (DoExpr (EVar "value"))))))
(DTypeSig true "snapshotId" (TyFun (TyCon "Snapshot") (TyCon "String")))
(DFunDef false "snapshotId" ((PVar "snap")) (EFieldAccess (EVar "snap") "snId"))
(DTypeSig true "snapshotRoot" (TyFun (TyCon "Snapshot") (TyCon "String")))
(DFunDef false "snapshotRoot" ((PVar "snap")) (EFieldAccess (EVar "snap") "snRoot"))
(DData Public "Coverage" () ((variant "Coverage" (ConNamed (field "cvUnparsed" (TyApp (TyCon "List") (TyCon "String"))) (field "cvOthers" (TyApp (TyCon "List") (TyCon "String"))) (field "cvWhole" (TyCon "Bool"))))) ())
(DTypeSig true "coverageOf" (TyFun (TyCon "Snapshot") (TyCon "Coverage")))
(DFunDef false "coverageOf" ((PVar "snap")) (ERecordCreate "Coverage" ((fa "cvUnparsed" (EFieldAccess (EVar "snap") "snUnparsed")) (fa "cvOthers" (EFieldAccess (EVar "snap") "snOthers")) (fa "cvWhole" (EFieldAccess (EVar "snap") "snWhole")))))
(DData Public "Site" () ((variant "Site" (ConPos (TyCon "String") (TyCon "Loc")))) ())
(DData Public "SymbolKind" () ((variant "KindValue" (ConPos)) (variant "KindType" (ConPos)) (variant "KindInterface" (ConPos)) (variant "KindConstructor" (ConPos)) (variant "KindField" (ConPos)) (variant "KindMethod" (ConPos)) (variant "KindEffect" (ConPos))) ())
(DImpl true "Eq" ((TyCon "SymbolKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "KindValue") (PCon "KindValue")) () (EVar "True")) (arm (PTuple (PCon "KindType") (PCon "KindType")) () (EVar "True")) (arm (PTuple (PCon "KindInterface") (PCon "KindInterface")) () (EVar "True")) (arm (PTuple (PCon "KindConstructor") (PCon "KindConstructor")) () (EVar "True")) (arm (PTuple (PCon "KindField") (PCon "KindField")) () (EVar "True")) (arm (PTuple (PCon "KindMethod") (PCon "KindMethod")) () (EVar "True")) (arm (PTuple (PCon "KindEffect") (PCon "KindEffect")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig true "kindName" (TyFun (TyCon "SymbolKind") (TyCon "String")))
(DFunDef false "kindName" ((PCon "KindValue")) (ELit (LString "value")))
(DFunDef false "kindName" ((PCon "KindType")) (ELit (LString "type")))
(DFunDef false "kindName" ((PCon "KindInterface")) (ELit (LString "interface")))
(DFunDef false "kindName" ((PCon "KindConstructor")) (ELit (LString "constructor")))
(DFunDef false "kindName" ((PCon "KindField")) (ELit (LString "field")))
(DFunDef false "kindName" ((PCon "KindMethod")) (ELit (LString "method")))
(DFunDef false "kindName" ((PCon "KindEffect")) (ELit (LString "effect")))
(DData Public "Symbol" () ((variant "Symbol" (ConNamed (field "syOrdinal" (TyCon "Int")) (field "syKey" (TyCon "String")) (field "syKind" (TyCon "SymbolKind")) (field "syName" (TyCon "String")) (field "syModule" (TyCon "String")) (field "syOwner" (TyApp (TyCon "Option") (TyCon "String"))) (field "sySite" (TyCon "Site")) (field "syExact" (TyCon "Bool")) (field "syPublic" (TyCon "Bool")) (field "syLibrary" (TyCon "Bool")) (field "syFirst" (TyCon "Int")) (field "syLast" (TyCon "Int")) (field "syRows" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))) ())
(DTypeAlias true "Session" () (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Snapshot"))))
(DTypeSig true "newSession" (TyFun (TyCon "Unit") (TyCon "Session")))
(DFunDef false "newSession" ((PLit LUnit)) (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "keptSnapshots" (TyCon "Int"))
(DFunDef false "keptSnapshots" () (ELit (LInt 2)))
(DTypeSig false "walkLimit" (TyCon "Int"))
(DFunDef false "walkLimit" () (ELit (LInt 100000)))
(DTypeSig true "openSnapshot" (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Snapshot"))))))
(DFunDef false "openSnapshot" ((PVar "session") (PVar "stdlibDir") (PVar "path")) (EApp (EApp (EApp (EVar "snapshotOf") (EVar "session")) (EVar "stdlibDir")) (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "path"))))
(DTypeSig false "rootOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "rootOf" ((PVar "stdlibDir") (PVar "path")) (EBlock (DoLet false false (PVar "entry") (EMatch (EApp (EVar "listDir") (EVar "path")) (arm (PCon "Ok" PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "/main.mdk")))) (arm (PCon "Err" PWild) () (EVar "path")))) (DoExpr (EApp (EVar "projectDirOf") (EApp (EApp (EVar "deriveProject") (EVar "stdlibDir")) (EVar "entry"))))))
(DTypeSig false "snapshotOf" (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Snapshot"))))))
(DFunDef false "snapshotOf" ((PVar "session") (PVar "stdlibDir") (PVar "root")) (EBlock (DoLet false false (PVar "files") (EApp (EApp (EVar "gatherFiles") (EVar "stdlibDir")) (EVar "root"))) (DoLet false false (PVar "id") (EApp (EApp (EVar "digestOf") (EVar "root")) (EVar "files"))) (DoExpr (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "s") "snId") (EVar "id")) (EBinOp "==" (EFieldAccess (EVar "s") "snRoot") (EVar "root"))))) (EUnOp "!" (EVar "session"))) (arm (PCon "Some" (PVar "snap")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "session")) (EBinOp "::" (EVar "snap") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EBinOp "/=" (EFieldAccess (EVar "s") "snId") (EVar "id")))) (EUnOp "!" (EVar "session")))))) (DoExpr (EVar "snap")))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "session")) (EApp (EApp (EVar "take") (EBinOp "-" (EVar "keptSnapshots") (ELit (LInt 1)))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EBinOp "/=" (EFieldAccess (EVar "s") "snRoot") (EVar "root")))) (EUnOp "!" (EVar "session")))))) (DoLet false false (PVar "snap") (EApp (EApp (EApp (EApp (EVar "buildSnapshot") (EVar "stdlibDir")) (EVar "root")) (EVar "id")) (EVar "files"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "session")) (EBinOp "::" (EVar "snap") (EUnOp "!" (EVar "session"))))) (DoExpr (EVar "snap"))))))))
(DData Private "Package" () ((variant "Package" (ConNamed (field "pkRoot" (TyCon "String")) (field "pkDeps" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))) ())
(DData Private "Gathered" () ((variant "Gathered" (ConNamed (field "gaPath" (TyCon "String")) (field "gaReal" (TyCon "String")) (field "gaPackage" (TyCon "Package")) (field "gaLibrary" (TyCon "Bool")) (field "gaText" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DData Private "Files" () ((variant "Files" (ConNamed (field "flRows" (TyApp (TyCon "List") (TyCon "Gathered"))) (field "flOthers" (TyApp (TyCon "List") (TyCon "String"))) (field "flWhole" (TyCon "Bool")) (field "flDeps" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))) ())
(DTypeSig false "gatherFiles" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Files")))))
(DFunDef false "gatherFiles" ((PVar "stdlibDir") (PVar "root")) (EBlock (DoLet false false (PVar "own") (ERecordCreate "Package" ((fa "pkRoot" (EVar "root")) (fa "pkDeps" (EApp (EVar "readDeps") (EVar "root")))))) (DoLet false false (PVar "deps") (EApp (EApp (EVar "dependencyPackages") (EListLit (EApp (EVar "canonicalOrSelf") (EVar "root")))) (EFieldAccess (EVar "own") "pkDeps"))) (DoLet false false (PVar "library") (ERecordCreate "Package" ((fa "pkRoot" (EVar "stdlibDir")) (fa "pkDeps" (EListLit))))) (DoLet false false (PVar "seen") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "whole") (EApp (EVar "Ref") (EVar "True"))) (DoLet false false (PVar "others") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "isDependency") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (DoExpr (EApp (EApp (EDictApp "any") (ELam ((PVar "p")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "p") "pkRoot")) (EVar "real")))) (EVar "deps")))))) (DoLet false false (PVar "isOther") (ELam ((PVar "dir")) (EIf (EBinOp "&&" (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml")))) (EApp (EVar "not") (EApp (EVar "isDependency") (EVar "dir")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "others")) (EBinOp "::" (EVar "dir") (EUnOp "!" (EVar "others"))))) (DoExpr (EVar "True"))) (EVar "False")))) (DoLet false false (PVar "project") (EApp (EApp (EApp (EApp (EApp (EVar "filesOf") (EVar "seen")) (EVar "whole")) (EVar "isOther")) (EVar "False")) (EVar "own"))) (DoLet false false (PVar "read") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EApp (EVar "filesOf") (EVar "seen")) (EVar "whole")) (ELam (PWild) (EVar "False"))) (EVar "True"))) (EBinOp "++" (EVar "deps") (EListLit (EVar "library"))))) (DoExpr (ERecordCreate "Files" ((fa "flRows" (EBinOp "++" (EVar "project") (EVar "read"))) (fa "flOthers" (EApp (EVar "reverse") (EUnOp "!" (EVar "others")))) (fa "flWhole" (EUnOp "!" (EVar "whole"))) (fa "flDeps" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "p")) (EFieldAccess (EVar "p") "pkDeps"))) (EBinOp "::" (EVar "own") (EVar "deps")))))))))
(DTypeSig false "dependencyPackages" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Package"))))))
(DFunDef false "dependencyPackages" (PWild (PList)) (EListLit))
(DFunDef false "dependencyPackages" ((PVar "seen") (PCons (PTuple PWild (PVar "dir")) (PVar "rest"))) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "real")))) (EVar "seen")) (EApp (EApp (EVar "dependencyPackages") (EVar "seen")) (EVar "rest")) (EBlock (DoLet false false (PVar "found") (ERecordCreate "Package" ((fa "pkRoot" (EVar "dir")) (fa "pkDeps" (EApp (EVar "readDeps") (EVar "dir")))))) (DoExpr (EBinOp "::" (EVar "found") (EApp (EApp (EVar "dependencyPackages") (EBinOp "::" (EVar "real") (EVar "seen"))) (EBinOp "++" (EVar "rest") (EFieldAccess (EVar "found") "pkDeps"))))))))))
(DTypeSig false "filesOf" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyCon "Bool") (TyFun (TyCon "Package") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Gathered")))))))))
(DFunDef false "filesOf" ((PVar "seen") (PVar "whole") (PVar "closed") (PVar "isLibrary") (PVar "pkg")) (EBlock (DoLet false false (PTuple (PVar "paths") (PVar "complete")) (EApp (EApp (EApp (EVar "enumerateWithin") (EVar "walkLimit")) (EVar "closed")) (EFieldAccess (EVar "pkg") "pkRoot"))) (DoExpr (EIf (EApp (EVar "not") (EVar "complete")) (EApp (EApp (EVar "$setRef") (EVar "whole")) (EVar "False")) (ELit LUnit))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "path"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "seen"))) (EBinOp "&&" (EVar "isLibrary") (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "path")))) (EVar "None") (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EApp (EVar "Some") (ERecordCreate "Gathered" ((fa "gaPath" (EVar "path")) (fa "gaReal" (EVar "real")) (fa "gaPackage" (EVar "pkg")) (fa "gaLibrary" (EVar "isLibrary")) (fa "gaText" (EApp (EVar "okOf") (EApp (EVar "readFile") (EVar "path")))))))))))))) (EVar "paths")))))
(DTypeSig false "okOf" (TyFun (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "okOf" ((PCon "Ok" (PVar "x"))) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "okOf" ((PCon "Err" PWild)) (EVar "None"))
(DTypeSig false "digestOf" (TyFun (TyCon "String") (TyFun (TyCon "Files") (TyCon "String"))))
(DFunDef false "digestOf" ((PVar "root") (PVar "files")) (EApp (EVar "hashStringHex") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "::" (EApp (EVar "buildFingerprint") (ELit LUnit)) (EBinOp "::" (EVar "root") (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "f") "gaPath"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EApp (EApp (EMethodRef "map") (EVar "hashStringHex")) (EFieldAccess (EVar "f") "gaText"))))) (ELit (LString ""))))) (EFieldAccess (EVar "files") "flRows")))))))
(DTypeSig false "buildSnapshot" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Files") (TyEffect ("IO") None (TyCon "Snapshot")))))))
(DFunDef false "buildSnapshot" ((PVar "stdlibDir") (PVar "root") (PVar "id") (PVar "files")) (EBlock (DoLet false false (PVar "roots") (EIf (EBinOp "==" (EVar "root") (EVar "stdlibDir")) (EListLit (EVar "root")) (EListLit (EVar "root") (EVar "stdlibDir")))) (DoLet false false (PVar "sources") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "byReal") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "packages") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "ids") (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (ETuple (EApp (EApp (EApp (EVar "canonicalPathId") (EFieldAccess (EVar "files") "flDeps")) (EVar "roots")) (EFieldAccess (EVar "f") "gaPath")) (EVar "f")))) (EFieldAccess (EVar "files") "flRows"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "mid") (PVar "f"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "f") "gaReal")) (EFieldAccess (EVar "f") "gaPath")) (EVar "byReal"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "f") "gaPath")) (EFieldAccess (EVar "f") "gaPackage")) (EVar "packages"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "f") "gaPath")) (ERecordCreate "Source" ((fa "scPath" (EFieldAccess (EVar "f") "gaPath")) (fa "scModule" (EVar "mid")) (fa "scText" (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EFieldAccess (EVar "f") "gaText"))) (fa "scLibrary" (EFieldAccess (EVar "f") "gaLibrary"))))) (EVar "sources")))))) (EVar "ids"))) (DoLet false false (PVar "unparsed") (EApp (EVar "Ref") (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (EFieldAccess (EVar "f") "gaPath"))) (EApp (EApp (EMethodRef "filter") (EVar "unreadable")) (EFieldAccess (EVar "files") "flRows"))))) (DoLet false false (PVar "keyOf") (EApp (EApp (EApp (EVar "importKeys") (EVar "stdlibDir")) (EVar "sources")) (EVar "byReal"))) (DoLet false false (PVar "parse") (ELam ((PVar "path") (PVar "src")) (EMatch (EApp (EVar "parseWithPositionsOpt") (EVar "src")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "unparsed")) (EBinOp "::" (EVar "path") (EUnOp "!" (EVar "unparsed"))))) (DoExpr (EVar "None")))) (arm (PCon "Some" (PTuple (PVar "decls") (PVar "positions"))) () (EApp (EVar "Some") (ETuple (EApp (EApp (EVar "rekeyImports") (EApp (EApp (EApp (EVar "keyOf") (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "packages"))) (EVar "path")) (EVar "decls"))) (EVar "decls")) (EVar "positions"))))))) (DoLet false false (PVar "index") (EApp (EVar "buildSymbolIndex") (ERecordCreate "SymbolSources" ((fa "siRead" (ELam ((PVar "path")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scText"))) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "sources"))))) (fa "siParse" (EVar "parse")) (fa "siRoots" (EVar "roots")) (fa "siProject" (EApp (EApp (EVar "idsOf") (EVar "False")) (EVar "ids"))) (fa "siLibrary" (EApp (EApp (EVar "idsOf") (EVar "True")) (EVar "ids"))))))) (DoLet false false (PVar "symbols") (EApp (EApp (EVar "symbolsOf") (EVar "sources")) (EMethodRef "index"))) (DoExpr (ERecordCreate "Snapshot" ((fa "snId" (EVar "id")) (fa "snRoot" (EVar "root")) (fa "snIndex" (EApp (EVar "pack") (EMethodRef "index"))) (fa "snImpls" (EFieldAccess (EMethodRef "index") "impls")) (fa "snImports" (EFieldAccess (EMethodRef "index") "modules")) (fa "snSources" (EVar "sources")) (fa "snByReal" (EVar "byReal")) (fa "snSymbols" (EApp (EVar "arrayFromList") (EVar "symbols"))) (fa "snByKey" (EApp (EVar "groupSymbols") (EVar "symbols"))) (fa "snUnparsed" (EApp (EVar "sort") (EUnOp "!" (EVar "unparsed")))) (fa "snOthers" (EFieldAccess (EVar "files") "flOthers")) (fa "snWhole" (EFieldAccess (EVar "files") "flWhole")) (fa "snLines" (EApp (EVar "Ref") (EVar "None"))) (fa "snTokens" (EApp (EVar "Ref") (EVar "None"))) (fa "snChars" (EApp (EVar "Ref") (EVar "None"))))))))
(DTypeSig false "unreadable" (TyFun (TyCon "Gathered") (TyCon "Bool")))
(DFunDef false "unreadable" ((PVar "f")) (EApp (EVar "isNone") (EFieldAccess (EVar "f") "gaText")))
(DTypeSig false "idsOf" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Gathered"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "idsOf" ((PVar "isLibrary") (PVar "ids")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "mid") (PVar "f"))) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "f") "gaLibrary") (EVar "isLibrary")) (EApp (EVar "isSome") (EFieldAccess (EVar "f") "gaText"))) (EApp (EVar "Some") (ETuple (EVar "mid") (EFieldAccess (EVar "f") "gaPath"))) (EVar "None")))) (EVar "ids")))
(DTypeSig false "importKeys" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Source")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Package")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))))))
(DFunDef false "importKeys" ((PVar "stdlibDir") (PVar "sources") (PVar "byReal") (PVar "pkg") (PVar "path") (PVar "decls")) (EBlock (DoLet false false (PVar "home") (EApp (EVar "dirOf") (EVar "path"))) (DoLet false false (PTuple (PVar "root") (PVar "deps")) (EMatch (EVar "pkg") (arm (PCon "Some" (PVar "p")) () (ETuple (EFieldAccess (EVar "p") "pkRoot") (EFieldAccess (EVar "p") "pkDeps"))) (arm (PCon "None") () (ETuple (EVar "home") (EListLit))))) (DoLet false false (PVar "roots") (EIf (EApp (EApp (EVar "isEntry") (EVar "path")) (EVar "decls")) (EListLit (EVar "home") (EVar "root") (EVar "stdlibDir")) (EListLit (EVar "root") (EVar "stdlibDir") (EVar "home")))) (DoExpr (ELam ((PVar "spelling")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "moduleFileOf") (EVar "deps")) (EVar "roots")) (EVar "spelling"))) (ELam ((PVar "file")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "hmGet") (EApp (EVar "canonicalOrSelf") (EVar "file"))) (EVar "byReal"))) (ELam ((PVar "known")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "hmGet") (EVar "known")) (EVar "sources"))) (ELam ((PVar "source")) (EApp (EVar "Some") (EFieldAccess (EVar "source") "scModule"))))))))))))
(DTypeSig false "isEntry" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool"))))
(DFunDef false "isEntry" ((PVar "path") (PVar "decls")) (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "path")) (EApp (EApp (EDictApp "any") (EVar "declaresMain")) (EVar "decls"))))
(DTypeSig false "declaresMain" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "declaresMain" ((PCon "DFunDef" PWild (PLit (LString "main")) PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "declaresMain" ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "declaresMain") (EVar "inner")))
(DFunDef false "declaresMain" (PWild) (EVar "False"))
(DTypeSig false "symbolsOf" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Source")) (TyFun (TyCon "RefIndex") (TyApp (TyCon "List") (TyCon "Symbol")))))
(DFunDef false "symbolsOf" ((PVar "sources") (PVar "index")) (EBlock (DoLet false false (PVar "groups") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "order") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EVar "addDeclared") (EVar "sources")) (EVar "groups")) (EVar "order"))) (EApp (EVar "reverse") (EFieldAccess (EMethodRef "index") "declared")))) (DoLet false false (PVar "found") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "group")) (EApp (EApp (EVar "hmGet") (EVar "group")) (EVar "groups")))) (EUnOp "!" (EVar "order")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "i") (PVar "s"))) (ERecordUpdate (EVar "s") ((fa "syOrdinal" (EVar "i")))))) (EApp (EVar "indexed") (EApp (EApp (EVar "sortOn") (ELam ((PVar "s")) (EBlock (DoLet false false (PCon "Site" (PVar "path") (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) (EFieldAccess (EVar "s") "sySite")) (DoExpr (ETuple (EApp (EVar "projectFirst") (EFieldAccess (EVar "s") "syLibrary")) (EVar "path") (EVar "line") (EVar "col") (EFieldAccess (EVar "s") "syName")))))) (EVar "found")))))))
(DTypeSig false "projectFirst" (TyFun (TyCon "Bool") (TyCon "Int")))
(DFunDef false "projectFirst" ((PVar "isLibrary")) (EIf (EVar "isLibrary") (ELit (LInt 1)) (ELit (LInt 0))))
(DTypeSig false "addDeclared" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Source")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Symbol")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Declared") (TyCon "Unit"))))))
(DFunDef false "addDeclared" ((PVar "sources") (PVar "groups") (PVar "order") (PVar "d")) (EBlock (DoLet false false (PVar "group") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "dcKey"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EFieldAccess (EVar "d") "dcOwner")))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "hmGet") (EVar "group")) (EVar "groups")) (arm (PCon "Some" (PVar "s")) () (EBlock (DoLet false false (PCon "Site" (PVar "path") PWild) (EFieldAccess (EVar "s") "sySite")) (DoLet false false (PVar "rows") (EIf (EBinOp "==" (EVar "path") (EFieldAccess (EVar "d") "dcUri")) (EBinOp "::" (ETuple (EFieldAccess (EVar "d") "dcFirst") (EFieldAccess (EVar "d") "dcLast")) (EFieldAccess (EVar "s") "syRows")) (EFieldAccess (EVar "s") "syRows"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "group")) (ERecordUpdate (EVar "s") ((fa "syPublic" (EBinOp "||" (EFieldAccess (EVar "s") "syPublic") (EFieldAccess (EVar "d") "dcPublic"))) (fa "syRows" (EVar "rows"))))) (EVar "groups"))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "group") (EUnOp "!" (EVar "order"))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "group")) (ERecordCreate "Symbol" ((fa "syOrdinal" (ELit (LInt 0))) (fa "syKey" (EFieldAccess (EVar "d") "dcKey")) (fa "syKind" (EApp (EVar "kindOf") (EVar "d"))) (fa "syName" (EFieldAccess (EVar "d") "dcName")) (fa "syModule" (EFieldAccess (EVar "d") "dcModule")) (fa "syOwner" (EFieldAccess (EVar "d") "dcOwner")) (fa "sySite" (EApp (EApp (EVar "Site") (EFieldAccess (EVar "d") "dcUri")) (EFieldAccess (EVar "d") "dcLoc"))) (fa "syExact" (EFieldAccess (EVar "d") "dcExact")) (fa "syPublic" (EFieldAccess (EVar "d") "dcPublic")) (fa "syLibrary" (EApp (EApp (EApp (EVar "option") (EVar "False")) (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scLibrary"))) (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "d") "dcUri")) (EVar "sources")))) (fa "syFirst" (EFieldAccess (EVar "d") "dcFirst")) (fa "syLast" (EFieldAccess (EVar "d") "dcLast")) (fa "syRows" (EListLit (ETuple (EFieldAccess (EVar "d") "dcFirst") (EFieldAccess (EVar "d") "dcLast"))))))) (EVar "groups")))))))))
(DTypeSig false "option" (TyFun (TyVar "b") (TyFun (TyFun (TyVar "a") (TyVar "b")) (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyVar "b")))))
(DFunDef false "option" ((PVar "fallback") (PVar "f") (PVar "x")) (EApp (EApp (EVar "optionOr") (EVar "fallback")) (EApp (EApp (EMethodRef "map") (EVar "f")) (EVar "x"))))
(DTypeSig false "kindOf" (TyFun (TyCon "Declared") (TyCon "SymbolKind")))
(DFunDef false "kindOf" ((PVar "d")) (EIf (EBinOp "==" (EFieldAccess (EVar "d") "dcNs") (EVar "nsTy")) (EIf (EBinOp "==" (EFieldAccess (EVar "d") "dcForm") (EVar "FormInterface")) (EVar "KindInterface") (EVar "KindType")) (EIf (EBinOp "==" (EFieldAccess (EVar "d") "dcNs") (EVar "nsCtor")) (EVar "KindConstructor") (EIf (EBinOp "==" (EFieldAccess (EVar "d") "dcNs") (EVar "nsField")) (EVar "KindField") (EIf (EBinOp "==" (EFieldAccess (EVar "d") "dcNs") (EVar "nsMethod")) (EVar "KindMethod") (EIf (EBinOp "==" (EFieldAccess (EVar "d") "dcNs") (EVar "nsEffect")) (EVar "KindEffect") (EIf (EVar "otherwise") (EVar "KindValue") (EApp (EVar "$fallthrough") (ELit LUnit)))))))))
(DTypeSig false "groupSymbols" (TyFun (TyApp (TyCon "List") (TyCon "Symbol")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Symbol")))))
(DFunDef false "groupSymbols" ((PVar "symbols")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "s") "syKey")) (EBinOp "::" (EVar "s") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "s") "syKey")) (EVar "table"))))) (EVar "table")))) (EApp (EVar "reverse") (EVar "symbols")))) (DoExpr (EVar "table"))))
(DTypeSig false "symbolsOfKey" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Symbol")))))
(DFunDef false "symbolsOfKey" ((PVar "snap") (PVar "key")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "snap") "snByKey"))))
(DTypeSig false "textOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "textOf" ((PVar "snap") (PVar "path")) (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scText"))) (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "snap") "snSources"))))
(DTypeSig false "inProject" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "inProject" ((PVar "snap") (PVar "path")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (ELam ((PVar "s")) (EApp (EVar "not") (EFieldAccess (EVar "s") "scLibrary")))) (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "snap") "snSources"))))
(DTypeSig true "pathInSnapshot" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "pathInSnapshot" ((PVar "snap") (PVar "file")) (EApp (EApp (EVar "hmGet") (EApp (EVar "canonicalOrSelf") (EVar "file"))) (EFieldAccess (EVar "snap") "snByReal")))
(DTypeSig true "sourceText" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "sourceText" ((PVar "snap") (PVar "path")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scText"))) (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "snap") "snSources"))))
(DTypeSig true "handleOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyCon "String"))))
(DFunDef false "handleOf" ((PVar "snap") (PVar "s")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "snap") "snId"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "s") "syOrdinal")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString ""))))
(DData Public "HandleError" () ((variant "MalformedHandle" (ConPos)) (variant "StaleHandle" (ConPos (TyCon "String")))) ())
(DTypeSig true "resolveHandle" (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "HandleError")) (TyTuple (TyCon "Snapshot") (TyCon "Symbol"))))))))
(DFunDef false "resolveHandle" ((PVar "session") (PVar "stdlibDir") (PVar "handle")) (EMatch (EApp (EApp (EVar "split") (ELit (LString ":"))) (EVar "handle")) (arm (PCons (PVar "id") (PCons (PVar "place") (PVar "name"))) () (EMatch (EApp (EVar "stringToInt") (EVar "place")) (arm (PCon "None") () (EApp (EVar "Err") (EVar "MalformedHandle"))) (arm (PCon "Some" (PVar "i")) () (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "s")) (EBinOp "==" (EFieldAccess (EVar "s") "snId") (EVar "id")))) (EUnOp "!" (EVar "session"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "StaleHandle") (EApp (EApp (EVar "join") (ELit (LString ":"))) (EVar "name"))))) (arm (PCon "Some" (PVar "held")) () (EBlock (DoLet false false (PVar "now") (EApp (EApp (EApp (EVar "snapshotOf") (EVar "session")) (EVar "stdlibDir")) (EFieldAccess (EVar "held") "snRoot"))) (DoExpr (EIf (EBinOp "/=" (EFieldAccess (EVar "now") "snId") (EVar "id")) (EApp (EVar "Err") (EApp (EVar "StaleHandle") (EApp (EApp (EVar "join") (ELit (LString ":"))) (EVar "name")))) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EFieldAccess (EVar "now") "snSymbols")))) (EApp (EVar "Err") (EVar "MalformedHandle")) (EBlock (DoLet false false (PVar "symbol") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "now") "snSymbols"))) (DoExpr (EIf (EBinOp "==" (EFieldAccess (EVar "symbol") "syName") (EApp (EApp (EVar "join") (ELit (LString ":"))) (EVar "name"))) (EApp (EVar "Ok") (ETuple (EVar "now") (EVar "symbol"))) (EApp (EVar "Err") (EVar "MalformedHandle")))))))))))))) (arm PWild () (EApp (EVar "Err") (EVar "MalformedHandle")))))
(DData Public "Tok" () ((variant "Tok" (ConNamed (field "tkText" (TyCon "String")) (field "tkLoc" (TyCon "Loc")) (field "tkQualifier" (TyCon "Bool")) (field "tkLabel" (TyCon "Bool"))))) ())
(DTypeSig true "identifierTokens" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Tok"))))
(DFunDef false "identifierTokens" ((PVar "src")) (ELetGroup ((lgb "go" (clause ((PVar "index") (PCons (PVar "t") (PVar "ts")) (PCons (PTuple (PVar "start") (PVar "end")) (PVar "os"))) (EMatch (EApp (EVar "named") (EVar "t")) (arm (PCon "Some" (PTuple (PVar "text") (PVar "upper"))) () (EMatch (EApp (EApp (EApp (EVar "locBetween") (EMethodRef "index")) (EVar "start")) (EVar "end")) (arm (PCon "Some" (PVar "loc")) () (EBinOp "::" (ERecordCreate "Tok" ((fa "tkText" (EVar "text")) (fa "tkLoc" (EVar "loc")) (fa "tkQualifier" (EBinOp "&&" (EVar "upper") (EApp (EApp (EVar "nextIs") (EVar "isDot")) (EVar "ts")))) (fa "tkLabel" (EApp (EApp (EVar "nextIs") (EVar "isColon")) (EVar "ts"))))) (EApp (EApp (EApp (EVar "go") (EMethodRef "index")) (EVar "ts")) (EVar "os")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "go") (EMethodRef "index")) (EVar "ts")) (EVar "os"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "go") (EMethodRef "index")) (EVar "ts")) (EVar "os"))))) (clause (PWild PWild PWild) (EListLit))) (lgb "named" (clause ((PCon "TIdent" (PVar "x"))) (EApp (EVar "Some") (ETuple (EVar "x") (EVar "False")))) (clause ((PCon "TUpper" (PVar "x"))) (EApp (EVar "Some") (ETuple (EVar "x") (EVar "True")))) (clause (PWild) (EVar "None"))) (lgb "nextIs" (clause ((PVar "p") (PCons (PVar "t") PWild)) (EApp (EVar "p") (EVar "t"))) (clause (PWild (PList)) (EVar "False"))) (lgb "isDot" (clause ((PCon "TDot")) (EVar "True")) (clause (PWild) (EVar "False"))) (lgb "isColon" (clause ((PCon "TColon")) (EVar "True")) (clause (PWild) (EVar "False")))) (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "src"))) (DoLet false false (PTuple (PVar "tokens") (PVar "offsets")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EMethodRef "index")) (EVar "tokens")) (EVar "offsets"))))))
(DTypeSig false "tokensOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Tok")))))
(DFunDef false "tokensOf" ((PVar "snap")) (EApp (EApp (EApp (EVar "recall") (EVar "snap")) (EFieldAccess (EVar "snap") "snTokens")) (EVar "identifierTokens")))
(DTypeSig false "linesOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyApp (TyCon "Array") (TyCon "String")))))
(DFunDef false "linesOf" ((PVar "snap")) (EApp (EApp (EApp (EVar "recall") (EVar "snap")) (EFieldAccess (EVar "snap") "snLines")) (EBinOp ">>" (EVar "textLines") (EVar "arrayFromList"))))
(DTypeSig false "locBetween" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "locBetween" ((PVar "index") (PVar "start") (PVar "end")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToSourcePosition") (EMethodRef "index")) (EVar "start"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "sl") (PVar "sc")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToSourcePosition") (EMethodRef "index")) (EVar "end"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "el") (PVar "ec")) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec"))))))))))))
(DTypeSig true "tokenAt" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Tok")))))))
(DFunDef false "tokenAt" ((PVar "src") (PVar "tokens") (PVar "line") (PVar "col")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "utf16PositionToOffset") (EApp (EVar "indexSource") (EVar "src"))) (EVar "line")) (EVar "col"))) (ELam ((PVar "offset")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToSourcePosition") (EApp (EVar "indexSource") (EVar "src"))) (EVar "offset"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "l") (PVar "c")) () (EApp (EApp (EDictApp "find") (ELam ((PVar "t")) (EBlock (DoLet false false (PCon "Loc" PWild (PVar "sl") (PVar "sc") PWild (PVar "ec")) (EFieldAccess (EVar "t") "tkLoc")) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "sl") (EVar "l")) (EBinOp "<=" (EVar "sc") (EVar "c"))) (EBinOp "<=" (EVar "c") (EVar "ec"))))))) (EVar "tokens")))))))))
(DTypeSig true "tokensOnLine" (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Tok")))))
(DFunDef false "tokensOnLine" ((PVar "tokens") (PVar "line")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "t")) (EBinOp "==" (EApp (EVar "locLine") (EFieldAccess (EVar "t") "tkLoc")) (EBinOp "+" (EVar "line") (ELit (LInt 1)))))) (EVar "tokens")))
(DTypeSig false "locLine" (TyFun (TyCon "Loc") (TyCon "Int")))
(DFunDef false "locLine" ((PCon "Loc" PWild (PVar "l") PWild PWild PWild)) (EVar "l"))
(DTypeSig false "locCol" (TyFun (TyCon "Loc") (TyCon "Int")))
(DFunDef false "locCol" ((PCon "Loc" PWild PWild (PVar "c") PWild PWild)) (EVar "c"))
(DData Public "Target" () ((variant "OfSymbol" (ConPos (TyCon "Symbol"))) (variant "OfLocal" (ConPos (TyCon "String") (TyCon "String")))) ())
(DData Public "Answer" () ((variant "Names" (ConPos (TyCon "Target"))) (variant "OneOf" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "Target")))) (variant "Unbound" (ConPos (TyCon "String"))) (variant "NoName" (ConPos))) ())
(DTypeSig true "targetAt" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyCon "Tok") (TyCon "Answer"))))))
(DFunDef false "targetAt" ((PVar "snap") (PVar "path") (PVar "tokens") (PVar "tok")) (EMatch (EApp (EApp (EApp (EVar "memberAt") (EVar "snap")) (EVar "path")) (EVar "tok")) (arm (PCon "Some" (PVar "s")) () (EApp (EVar "Names") (EApp (EVar "OfSymbol") (EVar "s")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "keys") (EMatch (EApp (EApp (EApp (EVar "bindersAtToken") (EFieldAccess (EVar "snap") "snIndex")) (EVar "path")) (EFieldAccess (EVar "tok") "tkLoc")) (arm (PList) () (EIf (EFieldAccess (EVar "tok") "tkQualifier") (EListLit) (EApp (EApp (EApp (EApp (EVar "looseKeysAt") (EVar "snap")) (EVar "path")) (EVar "tokens")) (EVar "tok")))) (arm (PVar "found") () (EVar "found")))) (DoExpr (EMatch (EVar "keys") (arm (PList) () (EVar "NoName")) (arm PWild () (EApp (EApp (EVar "answerOf") (EFieldAccess (EVar "tok") "tkText")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "targetsOfKey") (EVar "snap")) (EVar "path")) (EVar "tok"))) (EVar "keys"))))))))))
(DTypeSig false "memberAt" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Tok") (TyApp (TyCon "Option") (TyCon "Symbol"))))))
(DFunDef false "memberAt" ((PVar "snap") (PVar "path") (PVar "tok")) (EBlock (DoLet false true (PVar "declaresIt") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "s") "syExact")) (EBinOp "==" (EFieldAccess (EVar "s") "syName") (EFieldAccess (EVar "tok") "tkText"))) (EApp (EApp (EApp (EVar "declares") (EVar "path")) (EApp (EVar "locLine") (EFieldAccess (EVar "tok") "tkLoc"))) (EVar "s"))) (EBinOp "==" (EApp (EVar "siteOrder") (EApp (EApp (EVar "memberSite") (EVar "snap")) (EVar "s"))) (ETuple (EVar "path") (EApp (EVar "locLine") (EFieldAccess (EVar "tok") "tkLoc")) (EApp (EVar "locCol") (EFieldAccess (EVar "tok") "tkLoc"))))) (EBinOp "/=" (EApp (EVar "siteOrder") (EApp (EApp (EVar "memberSite") (EVar "snap")) (EVar "s"))) (EApp (EVar "siteOrder") (EFieldAccess (EVar "s") "sySite")))))) (DoExpr (EApp (EApp (EDictApp "find") (EVar "declaresIt")) (EApp (EMethodRef "toList") (EFieldAccess (EVar "snap") "snSymbols"))))))
(DTypeSig false "answerOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyCon "Answer"))))
(DFunDef false "answerOf" ((PVar "name") (PList)) (EApp (EVar "Unbound") (EVar "name")))
(DFunDef false "answerOf" (PWild (PList (PVar "t"))) (EApp (EVar "Names") (EVar "t")))
(DFunDef false "answerOf" ((PVar "name") (PVar "ts")) (EApp (EApp (EVar "OneOf") (EApp (EApp (EVar "whyMany") (EVar "name")) (EVar "ts"))) (EVar "ts")))
(DTypeSig false "whyMany" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyCon "String"))))
(DFunDef false "whyMany" ((PVar "name") (PVar "ts")) (EIf (EApp (EApp (EDictApp "all") (EVar "isField")) (EVar "ts")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a record field, which is chosen by the record's type; these are the fields of that name this file can reach"))) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is bound by more than one import")))))
(DTypeSig false "isField" (TyFun (TyCon "Target") (TyCon "Bool")))
(DFunDef false "isField" ((PCon "OfSymbol" (PVar "s"))) (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindField")))
(DFunDef false "isField" ((PCon "OfLocal" PWild PWild)) (EVar "False"))
(DTypeSig false "targetsOfKey" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Tok") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Target")))))))
(DFunDef false "targetsOfKey" ((PVar "snap") (PVar "path") (PVar "tok") (PVar "key")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\t"))) (EVar "key")) (arm (PList PWild (PLit (LString "local")) (PVar "name") PWild) () (EListLit (EApp (EApp (EVar "OfLocal") (EVar "key")) (EVar "name")))) (arm (PList PWild (PVar "ns") (PVar "name")) () (EIf (EBinOp "==" (EVar "ns") (EVar "nsField")) (EApp (EApp (EMethodRef "map") (EVar "OfSymbol")) (EApp (EApp (EApp (EApp (EVar "fieldsAt") (EVar "snap")) (EVar "path")) (EVar "tok")) (EVar "name"))) (EApp (EApp (EMethodRef "map") (EVar "OfSymbol")) (EApp (EApp (EVar "symbolsOfKey") (EVar "snap")) (EVar "key"))))) (arm PWild () (EListLit))))
(DTypeSig false "fieldsAt" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Tok") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Symbol")))))))
(DFunDef false "fieldsAt" ((PVar "snap") (PVar "path") (PVar "tok") (PVar "name")) (EBlock (DoLet false false (PVar "reached") (EApp (EApp (EVar "modulesReached") (EVar "snap")) (EVar "path"))) (DoLet false false (PVar "known") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EApp (EApp (EVar "symbolsOfKey") (EVar "snap")) (EApp (EApp (EApp (EVar "mkKey") (EVar "m")) (EVar "nsField")) (EVar "name"))))) (EVar "reached"))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filter") (EApp (EApp (EVar "declares") (EVar "path")) (EApp (EVar "locLine") (EFieldAccess (EVar "tok") "tkLoc")))) (EVar "known")) (arm (PList) () (EVar "known")) (arm (PVar "own") () (EVar "own"))))))
(DTypeSig false "declares" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Symbol") (TyCon "Bool")))))
(DFunDef false "declares" ((PVar "path") (PVar "line") (PVar "s")) (EBlock (DoLet false false (PCon "Site" (PVar "at") PWild) (EFieldAccess (EVar "s") "sySite")) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "at") (EVar "path")) (EBinOp "<=" (EFieldAccess (EVar "s") "syFirst") (EVar "line"))) (EBinOp "<=" (EVar "line") (EFieldAccess (EVar "s") "syLast"))))))
(DTypeSig false "modulesReached" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "modulesReached" ((PVar "snap") (PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "snap") "snSources")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "source")) () (EBlock (DoLet false false (PVar "seen") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "order") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "visitModules") (EFieldAccess (EVar "snap") "snImports")) (EVar "seen")) (EVar "order")) (EListLit (EFieldAccess (EVar "source") "scModule") (ELit (LString "core"))))) (DoExpr (EApp (EVar "reverse") (EUnOp "!" (EVar "order"))))))))
(DTypeSig false "visitModules" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "visitModules" ((PVar "imports") (PVar "seen") (PVar "order")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "m") (PVar "rest"))) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "m")) (EVar "seen"))) (EApp (EVar "go") (EVar "rest")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "m")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "m") (EUnOp "!" (EVar "order"))))) (DoExpr (EApp (EVar "go") (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "m")) (EVar "imports"))) (EVar "rest"))))))))) (EVar "go")))
(DData Private "Group" () ((variant "Group" (ConNamed (field "gpUri" (TyCon "String")) (field "gpFirst" (TyCon "Int")) (field "gpLast" (TyCon "Int")) (field "gpName" (TyCon "String"))))) ())
(DTypeSig false "groupOf" (TyFun (TyCon "LooseUse") (TyCon "Group")))
(DFunDef false "groupOf" ((PVar "u")) (ERecordCreate "Group" ((fa "gpUri" (EFieldAccess (EVar "u") "luUri")) (fa "gpFirst" (EFieldAccess (EVar "u") "luFirst")) (fa "gpLast" (EFieldAccess (EVar "u") "luLast")) (fa "gpName" (EFieldAccess (EVar "u") "luName")))))
(DTypeSig false "inGroup" (TyFun (TyCon "Group") (TyFun (TyCon "LooseUse") (TyCon "Bool"))))
(DFunDef false "inGroup" ((PVar "g") (PVar "u")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNone") (EFieldAccess (EVar "u") "luAt")) (EBinOp "==" (EFieldAccess (EVar "u") "luFirst") (EFieldAccess (EVar "g") "gpFirst"))) (EBinOp "==" (EFieldAccess (EVar "u") "luName") (EFieldAccess (EVar "g") "gpName"))))
(DTypeSig false "groupTokens" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyCon "Group") (TyTuple (TyApp (TyCon "List") (TyCon "LooseUse")) (TyApp (TyCon "List") (TyCon "Tok")))))))
(DFunDef false "groupTokens" ((PVar "snap") (PVar "tokens") (PVar "g")) (EBlock (DoLet false false (PVar "uses") (EApp (EApp (EMethodRef "filter") (EApp (EVar "inGroup") (EVar "g"))) (EApp (EApp (EApp (EVar "looseUsesNamed") (EFieldAccess (EVar "snap") "snIndex")) (EFieldAccess (EVar "g") "gpUri")) (EFieldAccess (EVar "g") "gpName")))) (DoLet false false (PVar "named") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "t")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "t") "tkText") (EFieldAccess (EVar "g") "gpName")) (EApp (EVar "not") (EFieldAccess (EVar "t") "tkQualifier"))) (EBinOp "<=" (EFieldAccess (EVar "g") "gpFirst") (EApp (EVar "locLine") (EFieldAccess (EVar "t") "tkLoc")))) (EBinOp "<=" (EApp (EVar "locLine") (EFieldAccess (EVar "t") "tkLoc")) (EFieldAccess (EVar "g") "gpLast"))))) (EVar "tokens"))) (DoLet false false (PVar "taken") (EApp (EApp (EApp (EApp (EVar "occurrenceStarts") (EFieldAccess (EVar "snap") "snIndex")) (EFieldAccess (EVar "g") "gpUri")) (EFieldAccess (EVar "g") "gpFirst")) (EFieldAccess (EVar "g") "gpLast"))) (DoExpr (ETuple (EVar "uses") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "t")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "placeOf") (EFieldAccess (EVar "t") "tkLoc"))))) (EVar "taken"))))) (EVar "named"))))))
(DTypeSig false "placeOf" (TyFun (TyCon "Loc") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "placeOf" ((PVar "loc")) (ETuple (EApp (EVar "locLine") (EVar "loc")) (EApp (EVar "locCol") (EVar "loc"))))
(DTypeSig false "looseKeysAt" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyCon "Tok") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "looseKeysAt" ((PVar "snap") (PVar "path") (PVar "tokens") (PVar "tok")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "locLine") (EFieldAccess (EVar "tok") "tkLoc"))) (DoLet false false (PVar "here") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "u")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNone") (EFieldAccess (EVar "u") "luAt")) (EBinOp "<=" (EFieldAccess (EVar "u") "luFirst") (EVar "line"))) (EBinOp "<=" (EVar "line") (EFieldAccess (EVar "u") "luLast"))))) (EApp (EApp (EApp (EVar "looseUsesNamed") (EFieldAccess (EVar "snap") "snIndex")) (EVar "path")) (EFieldAccess (EVar "tok") "tkText")))) (DoExpr (EMatch (EVar "here") (arm (PList) () (EListLit)) (arm (PCons (PVar "u") PWild) () (EBlock (DoLet false false (PTuple (PVar "uses") (PVar "free")) (EApp (EApp (EApp (EVar "groupTokens") (EVar "snap")) (EVar "tokens")) (EApp (EVar "groupOf") (EVar "u")))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "t")) (EBinOp "==" (EApp (EVar "placeOf") (EFieldAccess (EVar "t") "tkLoc")) (EApp (EVar "placeOf") (EFieldAccess (EVar "tok") "tkLoc"))))) (EVar "free")) (EApp (EVar "unique") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EFieldAccess (EVar "x") "luKey"))) (EVar "uses"))) (EListLit)))))))))
(DTypeSig true "definitionSite" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Target") (TyApp (TyCon "Option") (TyCon "Site")))))
(DFunDef false "definitionSite" ((PVar "snap") (PCon "OfLocal" (PVar "key") PWild)) (EApp (EVar "head") (EApp (EApp (EVar "localSites") (EVar "snap")) (EVar "key"))))
(DFunDef false "definitionSite" ((PVar "snap") (PCon "OfSymbol" (PVar "s"))) (EIf (EFieldAccess (EVar "s") "syExact") (EApp (EVar "Some") (EFieldAccess (EVar "s") "sySite")) (EIf (EVar "otherwise") (EApp (EVar "Some") (EApp (EApp (EVar "memberSite") (EVar "snap")) (EVar "s"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "localSites" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Site")))))
(DFunDef false "localSites" ((PVar "snap") (PVar "key")) (EBlock (DoLet false false (PVar "binders") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "u")) (EFieldAccess (EVar "u") "luBinder"))) (EApp (EApp (EVar "looseUsesOf") (EFieldAccess (EVar "snap") "snIndex")) (EVar "key")))) (DoLet false false (PTuple (PVar "placed") PWild) (EApp (EApp (EApp (EVar "placeLoose") (EVar "snap")) (EVar "key")) (EVar "binders"))) (DoExpr (EApp (EVar "ordered") (EBinOp "++" (EApp (EApp (EMethodRef "filter") (EVar "isPlaced")) (EApp (EApp (EMethodRef "map") (EVar "siteOf")) (EApp (EApp (EVar "defsOf") (EFieldAccess (EVar "snap") "snIndex")) (EVar "key")))) (EVar "placed"))))))
(DTypeSig false "isPlaced" (TyFun (TyCon "Site") (TyCon "Bool")))
(DFunDef false "isPlaced" ((PCon "Site" PWild (PVar "loc"))) (EBinOp ">" (EApp (EVar "locLine") (EVar "loc")) (ELit (LInt 0))))
(DTypeSig false "siteOf" (TyFun (TyTuple (TyCon "String") (TyCon "Loc")) (TyCon "Site")))
(DFunDef false "siteOf" ((PTuple (PVar "path") (PVar "loc"))) (EApp (EApp (EVar "Site") (EVar "path")) (EVar "loc")))
(DTypeSig true "siteOrder" (TyFun (TyCon "Site") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "siteOrder" ((PCon "Site" (PVar "path") (PVar "loc"))) (ETuple (EVar "path") (EApp (EVar "locLine") (EVar "loc")) (EApp (EVar "locCol") (EVar "loc"))))
(DTypeSig false "memberSite" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyCon "Site"))))
(DFunDef false "memberSite" ((PVar "snap") (PVar "s")) (EBlock (DoLet false false (PCon "Site" (PVar "path") (PVar "loc")) (EFieldAccess (EVar "s") "sySite")) (DoLet false true (PVar "candidate") (ELam ((PVar "t")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "t") "tkText") (EFieldAccess (EVar "s") "syName")) (EBinOp "<=" (EFieldAccess (EVar "s") "syFirst") (EApp (EVar "locLine") (EFieldAccess (EVar "t") "tkLoc")))) (EBinOp "<=" (EApp (EVar "locLine") (EFieldAccess (EVar "t") "tkLoc")) (EFieldAccess (EVar "s") "syLast"))) (EBinOp "/=" (EApp (EVar "placeOf") (EFieldAccess (EVar "t") "tkLoc")) (EApp (EVar "placeOf") (EVar "loc")))) (EBinOp "||" (EFieldAccess (EVar "t") "tkLabel") (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindConstructor")) (EApp (EVar "not") (EFieldAccess (EVar "t") "tkQualifier"))))))) (DoExpr (EMatch (EApp (EApp (EDictApp "find") (EVar "candidate")) (EApp (EApp (EVar "tokensOf") (EVar "snap")) (EVar "path"))) (arm (PCon "Some" (PVar "t")) () (EApp (EApp (EVar "Site") (EVar "path")) (EFieldAccess (EVar "t") "tkLoc"))) (arm (PCon "None") () (EFieldAccess (EVar "s") "sySite"))))))
(DData Public "References" () ((variant "References" (ConNamed (field "rfSites" (TyApp (TyCon "List") (TyCon "Site"))) (field "rfImports" (TyApp (TyCon "List") (TyCon "Site"))) (field "rfUnplaced" (TyApp (TyCon "List") (TyTuple (TyCon "Site") (TyCon "Int")))) (field "rfPossible" (TyCon "Int"))))) ())
(DTypeSig false "noReferences" (TyCon "References"))
(DFunDef false "noReferences" () (ERecordCreate "References" ((fa "rfSites" (EListLit)) (fa "rfImports" (EListLit)) (fa "rfUnplaced" (EListLit)) (fa "rfPossible" (ELit (LInt 0))))))
(DTypeSig true "references" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Bool") (TyFun (TyCon "Target") (TyCon "References")))))
(DFunDef false "references" ((PVar "snap") (PVar "withDefinition") (PCon "OfLocal" (PVar "key") PWild)) (EApp (EApp (EApp (EApp (EVar "usesOfKey") (EVar "snap")) (EVar "withDefinition")) (EVar "None")) (EVar "key")))
(DFunDef false "references" ((PVar "snap") (PVar "withDefinition") (PCon "OfSymbol" (PVar "s"))) (EIf (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindField")) (EApp (EApp (EApp (EVar "fieldReferences") (EVar "snap")) (EVar "withDefinition")) (EVar "s")) (EApp (EApp (EApp (EApp (EVar "usesOfKey") (EVar "snap")) (EVar "withDefinition")) (EApp (EVar "Some") (EVar "s"))) (EFieldAccess (EVar "s") "syKey"))))
(DTypeSig false "usesOfKey" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Symbol")) (TyFun (TyCon "String") (TyCon "References"))))))
(DFunDef false "usesOfKey" ((PVar "snap") (PVar "withDefinition") (PVar "symbol") (PVar "key")) (EBlock (DoLet false false (PVar "index") (EFieldAccess (EVar "snap") "snIndex")) (DoLet false false (PVar "declared") (EIf (EVar "withDefinition") (EApp (EApp (EApp (EVar "declarationSites") (EVar "snap")) (EVar "symbol")) (EVar "key")) (EListLit))) (DoLet false false (PTuple (PVar "placed") (PVar "unnamed")) (EApp (EApp (EVar "partitionSites") (EVar "snap")) (EApp (EApp (EMethodRef "map") (EVar "siteOf")) (EApp (EApp (EVar "usesOf") (EMethodRef "index")) (EVar "key"))))) (DoLet false false (PTuple (PVar "loose") (PVar "unplaced")) (EApp (EApp (EApp (EVar "placeLoose") (EVar "snap")) (EVar "key")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "u")) (EApp (EVar "not") (EFieldAccess (EVar "u") "luBinder")))) (EApp (EApp (EVar "looseUsesOf") (EMethodRef "index")) (EVar "key"))))) (DoExpr (ERecordCreate "References" ((fa "rfSites" (EApp (EVar "ordered") (EBinOp "++" (EBinOp "++" (EVar "declared") (EVar "placed")) (EVar "loose")))) (fa "rfImports" (EApp (EVar "ordered") (EApp (EApp (EMethodRef "map") (EVar "siteOf")) (EApp (EApp (EVar "importSitesOf") (EMethodRef "index")) (EVar "key"))))) (fa "rfUnplaced" (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (ETuple (EVar "s") (ELit (LInt 1))))) (EVar "unnamed")) (EVar "unplaced"))) (fa "rfPossible" (ELit (LInt 0))))))))
(DTypeSig false "ordered" (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyCon "List") (TyCon "Site"))))
(DFunDef false "ordered" ((PVar "sites")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple PWild (PVar "s"))) (EVar "s"))) (EApp (EVar "dedupe") (EApp (EApp (EVar "sortOn") (EVar "fst")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (ETuple (EApp (EVar "siteOrder") (EVar "s")) (EVar "s")))) (EVar "sites"))))))
(DTypeSig false "dedupe" (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Int")) (TyCon "Site"))) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Int")) (TyCon "Site")))))
(DFunDef false "dedupe" ((PCons (PVar "a") (PCons (PVar "b") (PVar "rest")))) (EIf (EBinOp "==" (EApp (EVar "fst") (EVar "a")) (EApp (EVar "fst") (EVar "b"))) (EApp (EVar "dedupe") (EBinOp "::" (EVar "a") (EVar "rest"))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "a") (EApp (EVar "dedupe") (EBinOp "::" (EVar "b") (EVar "rest")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "dedupe" ((PVar "xs")) (EVar "xs"))
(DTypeSig false "declarationSites" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "Option") (TyCon "Symbol")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Site"))))))
(DFunDef false "declarationSites" ((PVar "snap") (PCon "None") (PVar "key")) (EApp (EApp (EVar "localSites") (EVar "snap")) (EVar "key")))
(DFunDef false "declarationSites" ((PVar "snap") (PCon "Some" (PVar "s")) (PVar "key")) (EBlock (DoLet false false (PVar "sites") (EIf (EFieldAccess (EVar "s") "syExact") (EApp (EApp (EMethodRef "map") (EVar "siteOf")) (EApp (EApp (EVar "defsOf") (EFieldAccess (EVar "snap") "snIndex")) (EVar "key"))) (EListLit (EApp (EApp (EVar "memberSite") (EVar "snap")) (EVar "s"))))) (DoExpr (EApp (EApp (EMethodRef "filter") (EApp (EVar "inProjectSite") (EVar "snap"))) (EVar "sites")))))
(DTypeSig false "inProjectSite" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Site") (TyCon "Bool"))))
(DFunDef false "inProjectSite" ((PVar "snap") (PCon "Site" (PVar "path") PWild)) (EApp (EApp (EVar "inProject") (EVar "snap")) (EVar "path")))
(DTypeSig false "partitionSites" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyTuple (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyCon "List") (TyCon "Site"))))))
(DFunDef false "partitionSites" ((PVar "snap") (PVar "sites")) (EBlock (DoLet false false (PVar "good") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "bad") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "site")) (EIf (EApp (EApp (EVar "inProjectSite") (EVar "snap")) (EVar "site")) (EIf (EApp (EApp (EVar "isIdentifierSite") (EVar "snap")) (EVar "site")) (EApp (EApp (EVar "$setRef") (EVar "good")) (EBinOp "::" (EVar "site") (EUnOp "!" (EVar "good")))) (EApp (EApp (EVar "$setRef") (EVar "bad")) (EBinOp "::" (EVar "site") (EUnOp "!" (EVar "bad"))))) (ELit LUnit)))) (EVar "sites"))) (DoExpr (ETuple (EUnOp "!" (EVar "good")) (EUnOp "!" (EVar "bad"))))))
(DData Private "Text" () ((variant "Text" (ConNamed (field "txIndex" (TyCon "SourceIndex")) (field "txChars" (TyApp (TyCon "Array") (TyCon "Char")))))) ())
(DTypeSig false "textIn" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyCon "Text"))))
(DFunDef false "textIn" ((PVar "snap")) (EApp (EApp (EApp (EVar "recall") (EVar "snap")) (EFieldAccess (EVar "snap") "snChars")) (ELam ((PVar "src")) (ERecordCreate "Text" ((fa "txIndex" (EApp (EVar "indexSource") (EVar "src"))) (fa "txChars" (EApp (EVar "stringToChars") (EVar "src"))))))))
(DTypeSig false "isIdentifierSite" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Site") (TyCon "Bool"))))
(DFunDef false "isIdentifierSite" ((PVar "snap") (PCon "Site" (PVar "path") (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")))) (EBlock (DoLet false false (PVar "text") (EApp (EApp (EVar "textIn") (EVar "snap")) (EVar "path"))) (DoExpr (EMatch (ETuple (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EFieldAccess (EVar "text") "txIndex")) (EVar "sl")) (EVar "sc")) (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EFieldAccess (EVar "text") "txIndex")) (EVar "el")) (EVar "ec"))) (arm (PTuple (PCon "Some" (PVar "start")) (PCon "Some" (PVar "end"))) () (EBlock (DoLet false true (PVar "ident") (ELam ((PVar "i")) (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "i") (ELit (LInt 0))) (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EFieldAccess (EVar "text") "txChars")))) (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "text") "txChars")))))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "start") (EVar "end")) (EApp (EVar "not") (EApp (EVar "ident") (EBinOp "-" (EVar "start") (ELit (LInt 1)))))) (EApp (EVar "not") (EApp (EVar "ident") (EVar "end")))) (EApp (EApp (EApp (EVar "allBetween") (EVar "ident")) (EVar "start")) (EVar "end")))))) (arm PWild () (EVar "False"))))))
(DTypeSig false "allBetween" (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "allBetween" ((PVar "p") (PVar "start") (PVar "end")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EBinOp "||" (EBinOp ">=" (EVar "i") (EVar "end")) (EBinOp "&&" (EApp (EVar "p") (EVar "i")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (EApp (EVar "go") (EVar "start"))))
(DTypeSig false "placeLoose" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "LooseUse")) (TyTuple (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyCon "List") (TyTuple (TyCon "Site") (TyCon "Int"))))))))
(DFunDef false "placeLoose" ((PVar "snap") (PVar "key") (PVar "uses")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "u")) (EApp (EApp (EVar "inProject") (EVar "snap")) (EFieldAccess (EVar "u") "luUri")))) (EVar "uses"))) (DoLet false false (PVar "located") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "u")) (EApp (EApp (EMethodRef "map") (EApp (EVar "Site") (EFieldAccess (EVar "u") "luUri"))) (EFieldAccess (EVar "u") "luAt")))) (EVar "own"))) (DoLet false false (PVar "placed") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "unplaced") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "g")) (EBlock (DoLet false false (PTuple (PVar "sharing") (PVar "free")) (EApp (EApp (EApp (EVar "groupTokens") (EVar "snap")) (EApp (EApp (EVar "tokensOf") (EVar "snap")) (EFieldAccess (EVar "g") "gpUri"))) (EVar "g"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "length") (EVar "sharing")) (EApp (EMethodRef "length") (EVar "free"))) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "u")) (EBinOp "/=" (EFieldAccess (EVar "u") "luKey") (EVar "key")))) (EVar "sharing")))) (EApp (EApp (EVar "$setRef") (EVar "placed")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (EApp (EApp (EVar "Site") (EFieldAccess (EVar "g") "gpUri")) (EFieldAccess (EVar "t") "tkLoc")))) (EVar "free")) (EUnOp "!" (EVar "placed")))) (EBlock (DoLet false false (PVar "site") (EApp (EApp (EVar "Site") (EFieldAccess (EVar "g") "gpUri")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EFieldAccess (EVar "g") "gpFirst")) (ELit (LInt 0))) (EFieldAccess (EVar "g") "gpLast")) (ELit (LInt 0))))) (DoLet false false (PVar "held") (EApp (EApp (EDictApp "count") (ELam ((PVar "u")) (EBinOp "==" (EFieldAccess (EVar "u") "luKey") (EVar "key")))) (EVar "sharing"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "unplaced")) (EBinOp "::" (ETuple (EVar "site") (EVar "held")) (EUnOp "!" (EVar "unplaced"))))))))))) (EApp (EVar "groupsOf") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "u")) (EApp (EVar "isNone") (EFieldAccess (EVar "u") "luAt")))) (EVar "own"))))) (DoExpr (ETuple (EBinOp "++" (EVar "located") (EUnOp "!" (EVar "placed"))) (EApp (EVar "reverse") (EUnOp "!" (EVar "unplaced")))))))
(DTypeSig false "groupsOf" (TyFun (TyApp (TyCon "List") (TyCon "LooseUse")) (TyApp (TyCon "List") (TyCon "Group"))))
(DFunDef false "groupsOf" ((PVar "uses")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "u")) (EBlock (DoLet false false (PVar "id") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "u") "luUri"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "u") "luFirst")))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "u") "luName"))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "hmGet") (EVar "id")) (EVar "seen")) (arm (PCon "Some" PWild) () (EVar "None")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "id")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EApp (EVar "Some") (EApp (EVar "groupOf") (EVar "u"))))))))))) (EVar "uses")))))
(DTypeSig false "fieldReferences" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Bool") (TyFun (TyCon "Symbol") (TyCon "References")))))
(DFunDef false "fieldReferences" ((PVar "snap") (PVar "withDefinition") (PVar "s")) (EBlock (DoLet false false (PVar "keys") (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "?ext\t")) (EApp (EVar "$core.display") (EVar "nsField"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EApp (EApp (EApp (EVar "mkKey") (EVar "m")) (EVar "nsField")) (EFieldAccess (EVar "s") "syName")))) (EApp (EVar "unique") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "x")) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "x") "syKind") (EVar "KindField")) (EBinOp "==" (EFieldAccess (EVar "x") "syName") (EFieldAccess (EVar "s") "syName"))) (EApp (EVar "Some") (EFieldAccess (EVar "x") "syModule")) (EVar "None")))) (EApp (EMethodRef "toList") (EFieldAccess (EVar "snap") "snSymbols"))))))) (DoLet false false (PVar "filed") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "usesOfKey") (EVar "snap")) (EVar "False")) (EVar "None"))) (EVar "keys"))) (DoLet false false (PVar "answers") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "certain") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "answers")) (arm (PCon "Some" (PVar "b")) () (EVar "b")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "names") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EApp (EApp (EVar "symbolsOfKey") (EVar "snap")) (EApp (EApp (EApp (EVar "mkKey") (EVar "m")) (EVar "nsField")) (EFieldAccess (EVar "s") "syName"))))) (EApp (EApp (EVar "modulesReached") (EVar "snap")) (EVar "path")))) (DoLet false false (PVar "b") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EFieldAccess (EVar "x") "syOrdinal"))) (EVar "names"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "b")) (EVar "answers"))) (DoExpr (EVar "b"))))))) (DoLet false false (PVar "sites") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "rfSites"))) (EVar "filed"))) (DoLet false false (PVar "mine") (EApp (EApp (EMethodRef "filter") (ELam ((PCon "Site" (PVar "path") PWild)) (EBinOp "==" (EApp (EVar "certain") (EVar "path")) (EListLit (EFieldAccess (EVar "s") "syOrdinal"))))) (EVar "sites"))) (DoLet false false (PVar "shared") (EApp (EApp (EMethodRef "filter") (ELam ((PCon "Site" (PVar "path") PWild)) (EBlock (DoLet false false (PVar "c") (EApp (EVar "certain") (EVar "path"))) (DoExpr (EBinOp "&&" (EBinOp ">" (EApp (EMethodRef "length") (EVar "c")) (ELit (LInt 1))) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "s") "syOrdinal")))) (EVar "c"))))))) (EVar "sites"))) (DoLet false false (PVar "declared") (EIf (EVar "withDefinition") (EApp (EApp (EMethodRef "filter") (EApp (EVar "inProjectSite") (EVar "snap"))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "definitionSite") (EVar "snap")) (EApp (EVar "OfSymbol") (EVar "s"))))) (EListLit))) (DoExpr (ERecordUpdate (EVar "noReferences") ((fa "rfSites" (EApp (EVar "ordered") (EBinOp "++" (EVar "declared") (EVar "mine")))) (fa "rfUnplaced" (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PCon "Site" (PVar "path") PWild) PWild)) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "s") "syOrdinal")))) (EApp (EVar "certain") (EVar "path"))))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "rfUnplaced"))) (EVar "filed")))) (fa "rfPossible" (EApp (EMethodRef "length") (EVar "shared"))))))))
(DData Public "Implementation" () ((variant "Implementation" (ConNamed (field "imInterface" (TyCon "String")) (field "imHeader" (TyCon "String")) (field "imSite" (TyCon "Site")) (field "imMethod" (TyApp (TyCon "Option") (TyCon "Site"))) (field "imDerived" (TyCon "Bool")) (field "imLibrary" (TyCon "Bool"))))) ())
(DTypeSig true "implementations" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Implementation"))))))
(DFunDef false "implementations" ((PVar "snap") (PVar "s")) (EMatch (EFieldAccess (EVar "s") "syKind") (arm (PCon "KindInterface") () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "instances") (EVar "snap")) (ELam ((PVar "i")) (EBinOp "==" (EFieldAccess (EVar "i") "isIface") (EFieldAccess (EVar "s") "syKey")))) (EVar "None")))) (arm (PCon "KindType") () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "instances") (EVar "snap")) (ELam ((PVar "i")) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "s") "syKey")))) (EFieldAccess (EVar "i") "isTypes")))) (EVar "None")))) (arm (PCon "KindMethod") () (EBlock (DoLet false false (PVar "iface") (EApp (EApp (EApp (EVar "mkKey") (EFieldAccess (EVar "s") "syModule")) (EVar "nsTy")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EFieldAccess (EVar "s") "syOwner")))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EVar "instances") (EVar "snap")) (ELam ((PVar "i")) (EBinOp "==" (EFieldAccess (EVar "i") "isIface") (EVar "iface")))) (EApp (EVar "Some") (EFieldAccess (EVar "s") "syName"))))))) (arm PWild () (EVar "None"))))
(DTypeSig false "instances" (TyFun (TyCon "Snapshot") (TyFun (TyFun (TyCon "ImplSite") (TyCon "Bool")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Implementation"))))))
(DFunDef false "instances" ((PVar "snap") (PVar "wanted") (PVar "method")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "implementationOf") (EVar "snap")) (EVar "method"))) (EApp (EApp (EMethodRef "filter") (EVar "wanted")) (EFieldAccess (EVar "snap") "snImpls")))) (DoExpr (EApp (EApp (EVar "sortOn") (ELam ((PVar "r")) (ETuple (EApp (EVar "projectFirst") (EFieldAccess (EVar "r") "imLibrary")) (EApp (EVar "siteOrder") (EFieldAccess (EVar "r") "imSite"))))) (EVar "rows")))))
(DTypeSig false "implementationOf" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "ImplSite") (TyCon "Implementation")))))
(DFunDef false "implementationOf" ((PVar "snap") (PVar "method") (PVar "i")) (EBlock (DoLet false false (PVar "iface") (EApp (EVar "lastField") (EFieldAccess (EVar "i") "isIface"))) (DoExpr (ERecordCreate "Implementation" ((fa "imInterface" (EVar "iface")) (fa "imHeader" (EApp (EApp (EApp (EVar "headerOf") (EVar "snap")) (EVar "iface")) (EVar "i"))) (fa "imSite" (EApp (EApp (EVar "Site") (EFieldAccess (EVar "i") "isUri")) (EFieldAccess (EVar "i") "isLoc"))) (fa "imMethod" (EApp (EApp (EVar "$core.andThen") (EVar "method")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "n") (PVar "l"))) (EIf (EBinOp "==" (EVar "n") (EVar "name")) (EApp (EVar "Some") (EVar "l")) (EVar "None")))) (EFieldAccess (EVar "i") "isMethods"))) (ELam ((PVar "loc")) (EApp (EVar "Some") (EApp (EApp (EVar "Site") (EFieldAccess (EVar "i") "isUri")) (EVar "loc")))))))) (fa "imDerived" (EFieldAccess (EVar "i") "isDerived")) (fa "imLibrary" (EApp (EVar "not") (EApp (EApp (EVar "inProject") (EVar "snap")) (EFieldAccess (EVar "i") "isUri")))))))))
(DTypeSig false "lastField" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "lastField" ((PVar "key")) (EMatch (EApp (EVar "reverse") (EApp (EApp (EVar "split") (ELit (LString "\t"))) (EVar "key"))) (arm (PCons (PVar "name") PWild) () (EVar "name")) (arm (PList) () (EVar "key"))))
(DTypeSig false "headerOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "ImplSite") (TyCon "String")))))
(DFunDef false "headerOf" ((PVar "snap") (PVar "iface") (PVar "i")) (EIf (EFieldAccess (EVar "i") "isDerived") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EVar "lastField")) (EFieldAccess (EVar "i") "isTypes"))))) (ELit (LString " deriving "))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString ""))) (EBlock (DoLet false false (PVar "line") (EApp (EApp (EApp (EVar "sliceLines") (EApp (EApp (EVar "linesOf") (EVar "snap")) (EFieldAccess (EVar "i") "isUri"))) (EApp (EVar "locLine") (EFieldAccess (EVar "i") "isLoc"))) (EApp (EVar "locLine") (EFieldAccess (EVar "i") "isLoc")))) (DoExpr (EApp (EVar "trim") (EIf (EApp (EApp (EVar "endsWith") (ELit (LString " where"))) (EVar "line")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "line")) (ELit (LInt 6)))) (EVar "line")) (EVar "line")))))))
(DData Public "Scope" () ((variant "InProject" (ConPos)) (variant "InLibrary" (ConPos)) (variant "Everywhere" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Scope")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "InProject") (PCon "InProject")) () (EVar "True")) (arm (PTuple (PCon "InLibrary") (PCon "InLibrary")) () (EVar "True")) (arm (PTuple (PCon "Everywhere") (PCon "Everywhere")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "Filter" () ((variant "Filter" (ConNamed (field "fiText" (TyCon "String")) (field "fiKind" (TyApp (TyCon "Option") (TyCon "SymbolKind"))) (field "fiScope" (TyCon "Scope"))))) ())
(DTypeSig true "search" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Filter") (TyApp (TyCon "List") (TyCon "Symbol")))))
(DFunDef false "search" ((PVar "snap") (PVar "wanted")) (EBlock (DoLet false false (PTuple (PVar "inModule") (PVar "name")) (EApp (EVar "splitQuery") (EFieldAccess (EVar "wanted") "fiText"))) (DoLet false false (PVar "lowered") (EApp (EVar "toLower") (EVar "name"))) (DoLet false true (PVar "rank") (ELam ((PVar "s")) (EIf (EBinOp "==" (EFieldAccess (EVar "s") "syName") (EVar "name")) (ELit (LInt 0)) (EBlock (DoLet false false (PVar "own") (EApp (EVar "toLower") (EFieldAccess (EVar "s") "syName"))) (DoExpr (EIf (EBinOp "==" (EVar "own") (EVar "lowered")) (ELit (LInt 1)) (EIf (EApp (EApp (EVar "startsWith") (EVar "lowered")) (EVar "own")) (ELit (LInt 2)) (EIf (EApp (EApp (EVar "contains") (EVar "lowered")) (EVar "own")) (ELit (LInt 3)) (ELit (LInt 4)))))))))) (DoLet false true (PVar "keep") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "wanted") "fiKind") (EVar "None")) (EBinOp "==" (EFieldAccess (EVar "wanted") "fiKind") (EApp (EVar "Some") (EFieldAccess (EVar "s") "syKind")))) (EApp (EApp (EVar "inScope") (EFieldAccess (EVar "wanted") "fiScope")) (EVar "s"))) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "inModule") (ELit (LString ""))) (EBinOp "==" (EFieldAccess (EVar "s") "syModule") (EVar "inModule"))) (EApp (EApp (EVar "endsWith") (EBinOp "++" (EBinOp "++" (ELit (LString ".")) (EApp (EVar "$core.display") (EVar "inModule"))) (ELit (LString "")))) (EFieldAccess (EVar "s") "syModule")))))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EMethodRef "toList") (EFieldAccess (EVar "snap") "snSymbols")) (EApp (EMethodRef "filterMap") (ELam ((PVar "s")) (EIf (EApp (EVar "keep") (EVar "s")) (EBlock (DoLet false false (PVar "r") (EApp (EVar "rank") (EVar "s"))) (DoExpr (EIf (EBinOp "<" (EVar "r") (ELit (LInt 4))) (EApp (EVar "Some") (ETuple (EVar "r") (EVar "s"))) (EVar "None")))) (EVar "None"))))) (EApp (EVar "sortOn") (ELam ((PTuple (PVar "r") (PVar "s"))) (ETuple (EVar "r") (EFieldAccess (EVar "s") "syOrdinal"))))) (EApp (EMethodRef "map") (EVar "snd"))))))
(DTypeSig false "inScope" (TyFun (TyCon "Scope") (TyFun (TyCon "Symbol") (TyCon "Bool"))))
(DFunDef false "inScope" ((PCon "Everywhere") PWild) (EVar "True"))
(DFunDef false "inScope" ((PCon "InProject") (PVar "s")) (EApp (EVar "not") (EFieldAccess (EVar "s") "syLibrary")))
(DFunDef false "inScope" ((PCon "InLibrary") (PVar "s")) (EFieldAccess (EVar "s") "syLibrary"))
(DTypeSig false "splitQuery" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "splitQuery" ((PVar "text")) (EMatch (EApp (EVar "reverse") (EApp (EApp (EVar "split") (ELit (LString "."))) (EApp (EVar "trim") (EVar "text")))) (arm (PCons (PVar "name") (PCons (PVar "m") (PVar "ms"))) () (ETuple (EApp (EApp (EVar "join") (ELit (LString "."))) (EApp (EVar "reverse") (EBinOp "::" (EVar "m") (EVar "ms")))) (EVar "name"))) (arm PWild () (ETuple (ELit (LString "")) (EApp (EVar "trim") (EVar "text"))))))
(DData Public "Detail" () ((variant "Detail" (ConNamed (field "dtSymbol" (TyCon "Symbol")) (field "dtSite" (TyCon "Site")) (field "dtSignature" (TyCon "String")) (field "dtDoc" (TyCon "String"))))) ())
(DTypeSig true "detailsOf" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Symbol")) (TyApp (TyCon "List") (TyCon "Detail")))))
(DFunDef false "detailsOf" ((PVar "snap") (PVar "symbols")) (EBlock (DoLet false false (PVar "docs") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "byFile") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "s")) (EBlock (DoLet false false (PCon "Site" (PVar "path") PWild) (EFieldAccess (EVar "s") "sySite")) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EBinOp "::" (EVar "s") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "byFile"))))) (EVar "byFile")))))) (EVar "symbols"))) (DoLet false false (PVar "paths") (EApp (EVar "unique") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (ELet false (PCon "Site" (PVar "path") PWild) (EFieldAccess (EVar "s") "sySite") (EVar "path")))) (EVar "symbols")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "byFile")))) (DoLet false false (PVar "sites") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (ETuple (EVar "s") (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "s") "sySite")) (EApp (EApp (EVar "definitionSite") (EVar "snap")) (EApp (EVar "OfSymbol") (EVar "s"))))))) (EVar "own"))) (DoLet false false (PVar "texts") (EApp (EApp (EVar "docsAbove") (EApp (EApp (EVar "textOf") (EVar "snap")) (EVar "path"))) (EApp (EApp (EMethodRef "map") (EVar "docLine")) (EVar "sites")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PTuple (PVar "s") (PVar "site")) (PVar "doc"))) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "s") "syOrdinal")) (EApp (EApp (EApp (EApp (EVar "detail") (EVar "snap")) (EVar "s")) (EVar "site")) (EVar "doc"))) (EVar "docs")))) (EApp (EApp (EVar "zipDocs") (EVar "sites")) (EVar "texts"))))))) (EVar "paths"))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "s")) (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "s") "syOrdinal")) (EVar "docs")))) (EVar "symbols")))))
(DTypeSig false "zipDocs" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyCon "String"))))))
(DFunDef false "zipDocs" ((PCons (PVar "a") (PVar "as'")) (PCons (PVar "d") (PVar "ds"))) (EBinOp "::" (ETuple (EVar "a") (EVar "d")) (EApp (EApp (EVar "zipDocs") (EVar "as'")) (EVar "ds"))))
(DFunDef false "zipDocs" (PWild PWild) (EListLit))
(DTypeSig false "isMemberKind" (TyFun (TyCon "SymbolKind") (TyCon "Bool")))
(DFunDef false "isMemberKind" ((PVar "k")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "k") (EVar "KindConstructor")) (EBinOp "==" (EVar "k") (EVar "KindField"))) (EBinOp "==" (EVar "k") (EVar "KindMethod"))))
(DTypeSig false "docLine" (TyFun (TyTuple (TyCon "Symbol") (TyCon "Site")) (TyCon "Int")))
(DFunDef false "docLine" ((PTuple (PVar "s") (PCon "Site" PWild (PVar "loc")))) (EIf (EApp (EVar "isMemberKind") (EFieldAccess (EVar "s") "syKind")) (EApp (EVar "locLine") (EVar "loc")) (EFieldAccess (EVar "s") "syFirst")))
(DTypeSig false "detail" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyFun (TyCon "Site") (TyFun (TyCon "String") (TyCon "Detail"))))))
(DFunDef false "detail" ((PVar "snap") (PVar "s") (PVar "site") (PVar "doc")) (EBlock (DoLet false false (PCon "Site" (PVar "path") (PVar "loc")) (EVar "site")) (DoLet false false (PVar "text") (EApp (EApp (EVar "linesOf") (EVar "snap")) (EVar "path"))) (DoLet false false (PVar "written") (EIf (EApp (EVar "isMemberKind") (EFieldAccess (EVar "s") "syKind")) (EApp (EApp (EApp (EVar "sliceLines") (EVar "text")) (EApp (EVar "locLine") (EVar "loc"))) (EApp (EVar "locLine") (EVar "loc"))) (EIf (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindValue")) (EApp (EApp (EApp (EVar "sliceLines") (EVar "text")) (EFieldAccess (EVar "s") "syFirst")) (EApp (EApp (EVar "signatureEnd") (EVar "text")) (EVar "s"))) (EApp (EApp (EApp (EVar "sliceLines") (EVar "text")) (EFieldAccess (EVar "s") "syFirst")) (EApp (EApp (EMethodRef "min") (EFieldAccess (EVar "s") "syLast")) (EBinOp "+" (EFieldAccess (EVar "s") "syFirst") (ELit (LInt 11)))))))) (DoExpr (ERecordCreate "Detail" ((fa "dtSymbol" (EVar "s")) (fa "dtSite" (EVar "site")) (fa "dtSignature" (EApp (EVar "trim") (EVar "written"))) (fa "dtDoc" (EVar "doc")))))))
(DTypeSig false "signatureEnd" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Symbol") (TyCon "Int"))))
(DFunDef false "signatureEnd" ((PVar "text") (PVar "s")) (EBlock (DoLet false false (PCon "Site" PWild (PVar "loc")) (EFieldAccess (EVar "s") "sySite")) (DoLet false false (PVar "head") (EApp (EApp (EApp (EVar "sliceLines") (EVar "text")) (EApp (EVar "locLine") (EVar "loc"))) (EApp (EVar "locLine") (EVar "loc")))) (DoLet false false (PVar "after") (EApp (EApp (EApp (EVar "stringSlice") (EApp (EApp (EMethodRef "min") (EApp (EVar "stringLength") (EVar "head"))) (EBinOp "+" (EApp (EVar "locCol") (EVar "loc")) (EApp (EVar "stringLength") (EFieldAccess (EVar "s") "syName"))))) (EApp (EVar "stringLength") (EVar "head"))) (EVar "head"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString ":"))) (EApp (EVar "trim") (EVar "after"))) (EFieldAccess (EVar "s") "syLast") (EApp (EVar "locLine") (EVar "loc"))))))
(DTypeSig true "declarationText" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyCon "String"))))
(DFunDef false "declarationText" ((PVar "snap") (PVar "s")) (EBlock (DoLet false false (PCon "Site" (PVar "path") PWild) (EFieldAccess (EVar "s") "sySite")) (DoLet false false (PVar "rows") (EIf (EApp (EVar "isMemberKind") (EFieldAccess (EVar "s") "syKind")) (EListLit (ETuple (EFieldAccess (EVar "s") "syFirst") (EFieldAccess (EVar "s") "syLast"))) (EApp (EVar "unique") (EApp (EVar "sort") (EFieldAccess (EVar "s") "syRows"))))) (DoExpr (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "a") (PVar "b"))) (EApp (EApp (EApp (EVar "sliceLines") (EApp (EApp (EVar "linesOf") (EVar "snap")) (EVar "path"))) (EVar "a")) (EVar "b")))) (EVar "rows"))))))
(DTypeSig false "sliceLines" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "sliceLines" ((PVar "rows") (PVar "first") (PVar "last")) (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "n")) (EApp (EApp (EVar "arrayAt") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rows")))) (ERangeList (EVar "first") (EVar "last") true))))
