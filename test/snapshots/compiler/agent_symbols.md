# META
source_lines=2272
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
--   * every identifier of a project's file is matched to what the index says of it
--     (`tools/token_account.mdk`).  That places most uses the parse gives no position
--     for; the others are reported as unplaced, and an identifier nothing accounts for
--     makes an answer about a symbol so spelled incomplete.
--
-- A record field is chosen by its record's type, which the index does not have.  A
-- field use answers with every field of that name whose module the file reaches
-- through its imports, and is a certain answer only when there is one.

import array.{get as arrayAt}
import driver.search_roots.{DerivedProject(..), deriveProject, projectDirOf}
import driver.module_mint.{canonicalPathIds}
import driver.import_edges.{importSpellings, rekeyImports}
import driver.import_spelling.{moduleFileOf}
import driver.project_manifest.{readDeps}
import driver.diagnostic_value.{Diag}
import frontend.ast.{
  Decl(..), Loc(..), binopDispatchMethod, locLine, unopMethod
}
import frontend.import_qualifier.{moduleQualifier}
import frontend.lexer.{tokenizeWithOffsetPairs}
import frontend.parser.{parseWithPositionsOptPairs}
import frontend.resolve_builtins.{
  builtInEffects, primitiveConstructors, primitiveTypes
}
import hash_map.{
  HashMap, entries as hmEntries, get as hmGet, insertInPlace as hmSet,
  keys as hmKeys, new as hmNew, deleteInPlace as hmRemove, values as hmValues
}
import list.{
  findMap, head, indexed, last, reverse, sort, sortOn, take, unique, zip
}
import string.{
  contains, endsWith, join, lines as textLines, split, startsWith, stripPrefix,
  toLower, trim
}
import support.char.{isIdentChar}
import support.path.{canonicalOrSelf, dirOf}
import support.manifest.{manifestThere}
import support.source_index.{
  SourceIndex, indexSource, offsetToSourcePosition, sourcePositionToOffset,
  utf16PositionToOffset
}
import tools.index_entry.{ExternalUse(..), Extra(..)}
import tools.index_store.{Store, loadEntry, openStore, pruneStore, saveEntry}
import tools.load_reach.{reachLines}
import tools.packed_index.{
  PackedIndex, assemble, bindersAtToken, defsOf, importSitesOf, looseUsesNamed,
  looseUsesOf, packFile, usesOf
}
import tools.repo_listing.{ignoredWithoutSources}
import tools.refindex_data.{
  DeclForm(..), Declared(..), ImplSite(..), LooseUse(..), RefIndex(..)
}
import tools.refindex_held.{SymbolSources(..), Held, buildSymbolIndex}
import tools.refindex_module.{doctestDecls}
import tools.refindex_order.{enumerateWithin}
import tools.refindex_walk.{binaryKey, unaryKey}
import tools.refindex_keys.{mkKey, nsCtor, nsEffect, nsField, nsMethod, nsTy}
export import tools.source_tokens.{Tok(..), identifierTokens}
export import tools.doctest_code.{codeTokens}
import tools.name_places.{isUpperName}
import tools.doctest_code.{
  codeRecordHeads, doctestSources, doctestTokens, withDoctests
}
import tools.source_tokens.{
  identifierTokens, identifiersAmong, lastLineFrom, linesBelow
}
import tools.token_account.{
  accountFile, applyMoves, memberTokens, newAccounts, placeKey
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
-- own, and [snDependents] those of them that read this project.  [snWhole] is False
-- when the directory walk stopped at its limit.  [snLeft] are the identifiers of
-- project files that nothing in the index accounts for, by name, and [snExampleLeft]
-- those of them that a doctest's expression has.  The last three keep
-- one file each, the last one asked about.  [snFiles] is what was read, for `withTexts`.
-- [snWritten] are the imports of each project file, as `importSpellings` gives them, and
-- [snChecks] the results of checks of these sources, by what was checked, and
-- [snReaders] what such checks decided of the uses of a field, by its ordinal.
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
  snDependents : List String,
  snWhole : Bool,
  snAliases : HashMap String String,
  snRenames : HashMap String (List String),
  snLeft : HashMap String (List Site),
  snExampleLeft : HashMap String (List Site),
  snFiles : Files,
  snWritten : HashMap String (List (List String)),
  snChecks : HashMap String Checked,
  snReaders : HashMap Int (Option (List Site)),
  snLines : Recent (Array String),
  snTokens : Recent (List Tok),
  snHeads : Recent (HashMap Int Tok),
  snChars : Recent Text,
  snKept : Kept,
}

-- What the builds of one project keep of each file, for the next: [kpGround] says
-- what they were over beside the files, [kpIndexed] is what the index made of a
-- file, and [kpExtras] what its parse and its accounting gave.  A later build, over
-- other texts or with files more or fewer, uses what still holds and replaces the
-- rest; [kpWalked] are the files the last build indexed, which are the ones it could
-- not use again.  [kpStore] is where those are kept for a later process, and
-- [kpOwed] what is still to be written there, the files of [kpPaths] being all that
-- it is to hold when that is set.  [kpListed] says which files the last build had.
data Kept = Kept {
  kpGround : String,
  kpIndexed : HashMap String Held,
  kpExtras : HashMap String Extra,
  kpWalked : Ref (List String),
  kpStore : Option Store,
  kpOwed : Ref (List (String, Held, Extra)),
  kpPaths : Ref (Option (List String)),
  kpListed : Ref String,
}

newKept : String -> Option Store -> Kept
newKept ground store = Kept {
  kpGround = ground,
  kpIndexed = hmNew (),
  kpExtras = hmNew (),
  kpWalked = Ref [],
  kpStore = store,
  kpOwed = Ref [],
  kpPaths = Ref None,
  kpListed = Ref "",
}

-- Let go of what [kept] holds of a file that is not among [files], and have its
-- store do the same.
forgetGone : Kept -> Files -> Unit
forgetGone kept files =
  let paths = map (f => f.gaPath) files.flRows
  let listed = hashStringHex (join "\n" paths)
  if listed /= !kept.kpListed then
    let present = hmNew ()
    each (path => hmSet path () present) paths
    each
      (path =>
        if isNone (hmGet path present) then
          hmRemove path kept.kpIndexed
          hmRemove path kept.kpExtras)
      (hmKeys kept.kpIndexed ++ hmKeys kept.kpExtras)
    kept.kpListed := listed
    kept.kpPaths := Some paths

-- The store of a project, by what its builds are over (`groundOf`) and how many of
-- its files are its own.
type StoreFor = List String -> Int -> <IO> Option Store

-- What is kept of the files [files] when no build of this process was over their
-- ground: what their store holds of each text as it is now.
keptFromStore : StoreFor -> List String -> Files -> <IO> Kept
keptFromStore storeFor ground files =
  let own = count (f => not f.gaLibrary && isSome f.gaText) files.flRows
  let kept = newKept (groundKey ground) (storeFor ground own)
  each
    (store =>
      each
        (f =>
          let found = andThen f.gaText (text =>
            loadEntry store f.gaPath (hashStringHex text))
          match found
            None => ()
            Some (held, extra) =>
              hmSet f.gaPath held kept.kpIndexed
              hmSet f.gaPath extra kept.kpExtras)
        files.flRows)
    (toList kept.kpStore)
  kept

-- Note for the store what the build of [snap] indexed, which is what the store did
-- not have.  A prelude module is indexed by every build, so its entry would be read
-- by none.  Nothing is written here: the caller that waits for [snap] is not made
-- to wait for the store, and `flushStores` writes.
-- A file one of [buffers] stands for is left out: its text may never be saved.
oweWalked : List String -> Snapshot -> Unit
oweWalked buffers snap =
  let kept = snap.snKept
  let open = filterMap (real => hmGet real snap.snByReal) buffers
  if isSome kept.kpStore then
    each
      (path => match (hmGet path kept.kpIndexed, hmGet path kept.kpExtras)
        (Some held, Some extra) if not
          (isPrelude snap path || any (== path) open) =>
          kept.kpOwed := (path, held, extra) :: !kept.kpOwed
        _ => ())
      !kept.kpWalked

-- Write to the stores what the builds of [session] noted for them.  A server calls
-- this when it has answered; a session nobody calls it for writes nothing, and
-- reads what another wrote.
export
flushStores : Session -> <IO> Unit
flushStores session =
  each
    (snap =>
      let kept = snap.snKept
      each
        (store =>
          each
            ((path, held, extra) => saveEntry store path held extra)
            (reverse !kept.kpOwed)
          kept.kpOwed := []
          each (pruneStore store) (toList !kept.kpPaths)
          kept.kpPaths := None)
        (toList kept.kpStore))
    !session

isPrelude : Snapshot -> String -> Bool
isPrelude snap path =
  any
    (s => s.scModule == "core" || s.scModule == "runtime")
    (hmGet path snap.snSources)

-- What a build is over beside its files: the library, the project's directory and
-- the manifests, which name the packages and so the id of every module.  What is
-- kept of any file is for one of these.
groundOf : String -> String -> Files -> List String
groundOf stdlibDir root files =
  stdlibDir
    :: root
    :: map ((path, text) => "\{path} \{hashStringHex text}") files.flManifests

groundKey : List String -> String
groundKey ground = hashStringHex (join "\n" ground)

-- What the set of files makes of one of them beside the modules its imports name:
-- its module id, the file it really is, and its package.
placeOf : String -> Gathered -> String
placeOf mid f = "\{mid} \{f.gaReal} \{f.gaPackage.pkRoot} \{debug f.gaLibrary}"

-- What a check of a program found: whether it could be loaded, the diagnostics of each
-- file read, and the files read whose `main` gives something other than `Unit`.
public export data Checked = Checked {
  ckLoaded : Bool,
  ckFound : List (String, List Diag),
  ckValueMains : List String,
}

-- What [check] finds in the sources of [snap], which is the same whenever it is asked
-- under one [key].
export
checkedOnce : Snapshot -> String -> (Unit -> <e> Checked) -> <e> Checked
checkedOnce snap key check = match hmGet key snap.snChecks
  Some held => held
  None =>
    let found = check ()
    hmSet key found snap.snChecks
    found

-- Whether [snap] holds what a check found under [key].
export
wasChecked : Snapshot -> String -> Bool
wasChecked snap key = isSome (hmGet key snap.snChecks)

-- The second paths to the files of [snap], each with the path its file is
-- held under: what a link in the project gives a file.
export
secondPaths : Snapshot -> List (String, String)
secondPaths snap =
  filterMap
    ((path, real) => match hmGet real snap.snByReal
      Some held if held /= path => Some (path, held)
      _ => None)
    snap.snFiles.flSecond

-- The imports of a project file as it writes them (`importSpellings`).
export
writtenImports : Snapshot -> String -> List (List String)
writtenImports snap path = optionOr [] (hmGet path snap.snWritten)

-- The manifests read, as (path, text).
export
manifests : Snapshot -> List (String, String)
manifests snap = snap.snFiles.flManifests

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
  cvDependents : List String,
  cvWhole : Bool,
  -- the directories left out because git ignores them and no source is in them
  cvSkipped : List String,
}

export
coverageOf : Snapshot -> Coverage
coverageOf snap = Coverage {
  cvUnparsed = snap.snUnparsed,
  cvOthers = snap.snOthers,
  cvDependents = snap.snDependents,
  cvWhole = snap.snWhole,
  cvSkipped = snap.snFiles.flSkipped,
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

{- | The projects below [snap]'s own, which it does not search, with a file whose text
   [holds] accepts.  The files are read and nothing of them is kept, so a call that
   found nothing in [snap] can ask where else to look: a session's directory is often
   above the project it works on. -}
export
othersWith : Snapshot -> (String -> Bool) -> <IO> List String
othersWith snap holds =
  let closed dir = manifestThere dir
  let accepted path = match readFile path
    Ok text => holds text
    Err _ => False
  filter
    (dir => any accepted (fst (enumerateWithin walkLimit closed dir)))
    snap.snOthers

{- | Whether [word] is an identifier of the source [text], outside its comments and
   strings. -}
export
hasIdentifier : String -> String -> Bool
hasIdentifier word text =
  contains word text && any (t => t.tkText == word) (identifierTokens text)

-- The snapshot of the project the file or directory [path] is in, over the library at
-- [stdlibDir], as its files are now.  The session's own snapshot answers when no file
-- changed.
export
openSnapshot : Session -> String -> String -> <IO> Snapshot
openSnapshot session stdlibDir path =
  snapshotOf session stdlibDir (rootOf stdlibDir path)

-- The directory of the project a file or a directory at [path] is in: the one that
-- holds its manifest, or its own when no manifest is above it.
export
rootOf : String -> String -> <IO> String
rootOf stdlibDir path =
  let entry = match listDir path
    Ok _ => "\{path}/main.mdk"
    Err _ => path
  projectDirOf (deriveProject stdlibDir entry)

snapshotOf : Session -> String -> String -> <IO> Snapshot
snapshotOf session stdlibDir root =
  snapshotWith (openStore stdlibDir root) session stdlibDir root

-- `snapshotOf` with the store a first build over a set of files reads.
snapshotWith : StoreFor -> Session -> String -> String -> <IO> Snapshot
snapshotWith storeFor = snapshotFrom storeFor []

{- | The snapshot of the project at [root] as an editor has it: [buffers] holds the
   text of each open document by its real path, which is read in place of the file.  A
   buffer below [root] with no file yet is a file of the project. -}
export
snapshotOver : Session ->
  String ->
  String ->
  List (String, String) ->
  <IO> Snapshot
snapshotOver session stdlibDir root buffers =
  snapshotFrom (openStore stdlibDir root) buffers session stdlibDir root

snapshotFrom : StoreFor ->
  List (String, String) ->
  Session ->
  String ->
  String ->
  <IO> Snapshot
snapshotFrom storeFor buffers session stdlibDir root =
  let files = gatherWhole buffers stdlibDir root
  let id = digestOf root files
  -- [id] says nothing of the files a walk cut short did not read, and a check may
  -- have read one of them, so what was found then can be out of date.
  let isSame s = files.flWhole && s.snId == id && s.snRoot == root
  match find isSame !session
    Some snap =>
      session := snap :: filter (s => s.snId /= id) !session
      snap
    None =>
      let ground = groundOf stdlibDir root files
      let kept = match find (s => s.snRoot == root) !session
        Some old if old.snKept.kpGround == groundKey ground => old.snKept
        _ => keptFromStore storeFor ground files
      forgetGone kept files
      -- The snapshot being replaced is let go first, so the two are never both held.
      session :=
        take (keptSnapshots - 1) (filter (s => s.snRoot /= root) !session)
      let snap = buildSnapshot stdlibDir root id files kept
      oweWalked (map fst buffers) snap
      session := snap :: !session
      snap

-- Whether the project's files still hold what [snap] read from them.
export
isCurrent : String -> Snapshot -> <IO> Bool
isCurrent stdlibDir snap =
  let files = gatherFiles snap.snFiles.flSkipped [] stdlibDir snap.snRoot
  digestOf snap.snRoot files == snap.snId

-- The snapshot of the same files with other texts for some, by path.  No session holds
-- it, and nothing is written.
export
withTexts : String -> HashMap String String -> Snapshot -> <IO> Snapshot
withTexts stdlibDir texts snap =
  let edited f = match hmGet f.gaPath texts
    Some text => { f | gaText = Some text }
    None => f
  let rows = map edited snap.snFiles.flRows
  let files = { snap.snFiles | flRows = rows }
  buildSnapshot
    stdlibDir
    snap.snRoot
    (digestOf snap.snRoot files)
    files
    snap.snKept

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

-- [flSecond] are the project's paths that lead to a file another path was
-- gathered under, each with the file's real path: a link gives a file a second
-- path, and an import can be written through either.
-- [flReach] is a line for each directory, source and manifest a load of the
-- project can read (`load_reach.reachLines`), which is more than the rows: a
-- library's test files, the directories a module is looked for in, and the
-- places links lead to.
data Files = Files {
  flRows : List Gathered,
  flSecond : List (String, String),
  flReach : List String,
  flOthers : List String,
  flDependents : List String,
  flManifests : List (String, String),
  flWhole : Bool,
  flDeps : List (String, String),
  flSkipped : List String,
}

-- `gatherFiles` of every directory, and, when a walk stopped at its limit, again
-- without those git ignores that hold no source.  git is asked only then, so a
-- project within the limit does not wait for it.
gatherWhole : List (String, String) -> String -> String -> <IO> Files
gatherWhole buffers stdlibDir root =
  let files = gatherFiles [] buffers stdlibDir root
  if files.flWhole then
    files
  else match flatMap ignoredWithoutSources (root :: map snd files.flDeps)
    [] => files
    skipped => gatherFiles skipped buffers stdlibDir root

-- The files of the project at [root] and of what it reads, but for the directories
-- [skipped].  [buffers] are texts that stand for those of the files at their real
-- paths.
gatherFiles : List String ->
  List (String, String) ->
  String ->
  String ->
  <IO> Files
gatherFiles skipped buffers stdlibDir root =
  let leftOut = hmNew ()
  each (dir => hmSet (canonicalOrSelf dir) () leftOut) skipped
  let isSkipped real = isSome (hmGet real leftOut)
  let texts = hmNew ()
  each ((real, text) => hmSet real text texts) buffers
  let own = Package { pkRoot = root, pkDeps = readDeps root }
  let deps = dependencyPackages [canonicalOrSelf root] own.pkDeps
  let library = Package { pkRoot = stdlibDir, pkDeps = [] }
  let seen = hmNew ()
  let whole = Ref True
  let others = Ref []
  let second = Ref []
  let isDependency =
    dir =>
      let real = canonicalOrSelf dir
      any (p => canonicalOrSelf p.pkRoot == real) deps
  let libraryReal = canonicalOrSelf stdlibDir
  -- The imports of another project are read from its own directory, so its files
  -- would be indexed wrongly from here.  The library below a project is left to the
  -- walk that reads it as the library: a file is in a snapshot once, and as the
  -- project's it would be no answer to a search of the library.
  let isOther =
    dir =>
      if manifestThere dir && not (isDependency dir) then
        others := dir :: !others
        True
      else
        let real = canonicalOrSelf dir
        real == libraryReal || isSkipped real
  let onDisk = filesOf texts seen second whole isOther False own
  let read =
    flatMap
      (filesOf
        texts
        seen
        second
        whole
        (dir => not (isEmpty skipped) && isSkipped (canonicalOrSelf dir))
        True)
      (deps ++ [library])
  -- A row's text is in the digest by its row, which a buffer can stand for.
  let (reach, reachedAll) =
    reachLines
      walkLimit
      isSkipped
      (real => isSome (hmGet real seen))
      (root :: map (p => p.pkRoot) deps ++ [stdlibDir])
  let unsaved = filterMap (unsavedFile seen (reverse !others) own) buffers
  let project = onDisk ++ unsaved
  let nested =
    allNested whole isDependency (canonicalOrSelf root) (reverse !others)
  Files {
    flRows = project ++ read,
    flSecond = reverse !second,
    flReach = reach,
    flOthers = reverse !others,
    flDependents = filter (dependsOn root) nested,
    flManifests =
      map
        (dir =>
          let path = "\{dir}/medaka.toml"
          (path, optionOr "" (toOption (readFile path))))
        (root :: map (p => p.pkRoot) deps ++ nested),
    flWhole = !whole && reachedAll,
    flDeps = flatMap (p => p.pkDeps) (own :: deps),
    flSkipped = skipped,
  }

-- The projects [dirs] and those below them, each once: a link can lead to one that is
-- met already, or back to the project at the real path [own].
allNested : Ref Bool ->
  (String -> <IO> Bool) ->
  String ->
  List String ->
  <IO> List String
allNested whole isDependency own dirs =
  let met = hmNew ()
  hmSet own () met
  let isNew dir =
    let real = canonicalOrSelf dir
    let new = isNone (hmGet real met)
    hmSet real () met
    new
  let below dir =
    let found = Ref []
    let closed sub =
      if manifestThere sub then
        if not (isDependency sub) then found := sub :: !found
        True
      else
        False
    let (_, complete) = enumerateWithin walkLimit closed dir
    if not complete then whole := False
    dir :: flatMap below (filter isNew (reverse !found))
  flatMap below (filter isNew dirs)

dependsOn : String -> String -> <IO> Bool
dependsOn root dir =
  let real = canonicalOrSelf root
  any
    (p => canonicalOrSelf p.pkRoot == real)
    (dependencyPackages [canonicalOrSelf dir] (readDeps dir))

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

-- The file of [own] a buffer of the real path [real] will be, when no file is there.
unsavedFile : HashMap String Unit ->
  List String ->
  Package ->
  (String, String) ->
  <IO> Option Gathered
unsavedFile seen others own (real, text) =
  let below dir = stripPrefix "\{canonicalOrSelf dir}/" real
  match below own.pkRoot
    Some rest if endsWith ".mdk" real
      && isNone (hmGet real seen)
      && not (any (dir => isSome (below dir)) others) => Some Gathered {
      gaPath = "\{own.pkRoot}/\{rest}",
      gaReal = real,
      gaPackage = own,
      gaLibrary = False,
      gaText = Some text,
    }
    _ => None

-- A library's test file is no row: it declares nothing a search of the project
-- answers with.
filesOf : HashMap String String ->
  HashMap String Unit ->
  Ref (List (String, String)) ->
  Ref Bool ->
  (String -> <IO> Bool) ->
  Bool ->
  Package ->
  <IO> List Gathered
filesOf texts seen second whole closed isLibrary pkg =
  let (paths, complete) = enumerateWithin walkLimit closed pkg.pkRoot
  if not complete then whole := False
  let found = map (path => (path, canonicalOrSelf path)) paths
  -- A file is held under its own path, and a link to it gives a second one, whichever
  -- the walk met first.
  let top = canonicalOrSelf pkg.pkRoot
  let isOwn (path, real) =
    map (rest => "\{top}/\{rest}") (stripPrefix "\{pkg.pkRoot}/" path)
      == Some real
  let held = hmNew ()
  each ((path, real) => if isOwn (path, real) then hmSet real path held) found
  let isSecond path real =
    isSome (hmGet real seen) || any (/= path) (hmGet real held)
  filterMap
    ((path, real) =>
      if isSecond path real then
        if not isLibrary then second := (path, real) :: !second
        None
      else if isLibrary && endsWith "_test.mdk" path then
        None
      else
        hmSet real () seen
        Some Gathered {
          gaPath = path,
          gaReal = real,
          gaPackage = pkg,
          gaLibrary = isLibrary,
          gaText = match hmGet real texts
            Some text => Some text
            None => toOption (readFile path),
        })
    found

digestOfText : Option String -> String
digestOfText text = optionOr "?" (map hashStringHex text)

digestOf : String -> Files -> String
digestOf root files =
  hashStringHex
    (join
      "\n"
      (buildFingerprint ()
        :: root
        :: map
            ((path, text) => "\{path} \{hashStringHex text}")
            files.flManifests
          ++ map (f => "\{f.gaPath} \{digestOfText f.gaText}") files.flRows
          ++ map ((path, real) => "\{path} -> \{real}") files.flSecond
          ++ files.flReach))

buildSnapshot : String -> String -> String -> Files -> Kept -> <IO> Snapshot
buildSnapshot stdlibDir root id files kept =
  let roots = if root == stdlibDir then [root] else [root, stdlibDir]
  let sources = hmNew ()
  let byReal = hmNew ()
  let packages = hmNew ()
  let sites = hmNew ()
  let idOf = canonicalPathIds files.flDeps roots
  let ids = map (f => (idOf f.gaPath, f)) files.flRows
  each
    ((mid, f) =>
      hmSet f.gaReal f.gaPath byReal
      hmSet f.gaPath (placeOf mid f) sites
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
  let finder = Finder {
    fdLibrary = stdlibDir,
    fdSources = sources,
    fdByReal = byReal,
    fdFound = hmNew (),
  }
  let targetOf path = importTarget finder (hmGet path packages) path
  -- whether each file is an entry, and the modules its imports were looked up by
  let asked = hmNew ()
  -- What is kept of a file is used again only while the set of files makes of it
  -- what it did, and its imports name the modules they did.
  let holding = hmNew ()
  let holds path = match hmGet path holding
    Some known => known
    None =>
      let known = match hmGet path kept.kpExtras
        None => False
        Some extra =>
          any (== extra.exSite) (hmGet path sites)
            && all
              ((spelling, was) =>
                map targetText (targetOf path extra.exEntry spelling) == was)
              extra.exAsked
      hmSet path known holding
      known
  let tally = newTally ()
  let isOwn = path => any (s => not s.scLibrary) (hmGet path sources)
  let written = hmNew ()
  let lastLines = hmNew ()
  let belows = hmNew ()
  let noteBelow path below =
    hmSet path below belows
    hmSet path (lastLineFrom below) lastLines
  let exampleSources = hmNew ()
  let parse =
    path src =>
      let (tokens, offsets) = tokenizeWithOffsetPairs src
      match parseWithPositionsOptPairs src tokens offsets
        None =>
          unparsed := path :: !unparsed
          None
        Some (decls, positions) =>
          if isOwn path then
            hmSet path (importSpellings decls) written
            let examples = doctestSources src
            let inExamples = doctestTokens examples
            hmSet path examples exampleSources
            hmSet path (linesOfTokens inExamples) tally.tlExampleLines
            hmSet
              path
              (withDoctests inExamples (identifiersAmong src tokens offsets))
              tally.tlTokens
          noteBelow path (linesBelow src tokens offsets)
          let entry = isEntry path decls
          let lookups = Ref []
          let keyOf spelling =
            let found = targetOf path entry spelling
            lookups := (spelling, map targetText found) :: !lookups
            map (s => s.scModule) found
          let rekeyed = rekeyImports keyOf decls
          hmSet path (entry, reverse !lookups) asked
          Some (rekeyed, positions)
  -- the files indexed or used again, the last first
  let order = Ref []
  kept.kpWalked := []
  buildSymbolIndex SymbolSources {
    siRead = path => map (s => s.scText) (hmGet path sources),
    siParse = parse,
    siExamples = path => doctestDecls (optionOr [] (hmGet path exampleSources)),
    siWalked =
      whole rows path =>
        if whole then accountWalked tally rows path
        let (entry, lookups) = optionOr (False, []) (hmGet path asked)
        hmSet
          path
          Extra {
            exSite = optionOr "" (hmGet path sites),
            exEntry = entry,
            exAsked = lookups,
            exWritten = hmGet path written,
            exBelow = hmGet path belows,
            exLeft = hmGet path tally.tlOwn,
            exExampleLines = hmGet path tally.tlExampleLines,
            exPack = packFile rows,
            exDeclared = reverse rows.declared,
            exImpls = rows.impls,
            exModules = hmEntries rows.modules,
            exAliases = hmEntries rows.aliases,
            exRenames = hmEntries rows.renames,
            exExternal = externalUses rows,
          }
          kept.kpExtras
        kept.kpWalked := path :: !kept.kpWalked
        order := path :: !order,
    siRoots = roots,
    siProject = idsOf False ids,
    siLibrary = idsOf True ids,
    siHeld = path => if holds path then hmGet path kept.kpIndexed else None,
    siKeep = path held => hmSet path held kept.kpIndexed,
    siReused =
      path => match hmGet path kept.kpExtras
        None => ()
        Some extra =>
          each
            (spellings => hmSet path spellings written)
            (toList extra.exWritten)
          each (noteBelow path) (toList extra.exBelow)
          each
            (lines => hmSet path lines tally.tlExampleLines)
            (toList extra.exExampleLines)
          each (fileLeft tally path) (toList extra.exLeft)
          order := path :: !order,
  }
  let extras = filterMap (path => hmGet path kept.kpExtras) (reverse !order)
  let declared = flatMap (e => e.exDeclared) extras
  addUndeclared declared (flatMap (e => e.exExternal) extras) tally
  let lastLine path = optionOr identity (hmGet path lastLines)
  let symbols = symbolsOf sources lastLine declared
  let imports = hmNew ()
  let aliases = hmNew ()
  let renames = hmNew ()
  each
    (e =>
      each ((mid, uses) => hmSet mid uses imports) e.exModules
      each ((key, target) => hmSet key target aliases) e.exAliases
      each
        ((key, spellings) =>
          hmSet key (spellings ++ optionOr [] (hmGet key renames)) renames)
        e.exRenames)
    extras
  Snapshot {
    snId = id,
    snRoot = root,
    snIndex = assemble (map (e => e.exPack) extras),
    snImpls = fold (held e => e.exImpls ++ held) [] extras,
    snImports = imports,
    snSources = sources,
    snByReal = byReal,
    snSymbols = arrayFromList symbols,
    snByKey = groupSymbols symbols,
    snUnparsed = sort !unparsed,
    snOthers = files.flOthers,
    snDependents = files.flDependents,
    snAliases = aliases,
    snRenames = renames,
    snLeft = tally.tlLeft,
    snExampleLeft = tally.tlExampleLeft,
    snWhole = files.flWhole,
    snFiles = files,
    snWritten = written,
    snChecks = hmNew (),
    snReaders = hmNew (),
    snLines = Ref None,
    snHeads = Ref None,
    snTokens = Ref None,
    snChars = Ref None,
    snKept = kept,
  }

-- What matching the identifiers of the project's files to the index collects.
-- [tlTokens] holds what the parse read of each file until the index has walked it,
-- and [tlOwn] the identifiers of each file that nothing accounts for.  [tlLeft] has
-- those by name, but for the ones on the lines of a doctest's expression,
-- [tlExampleLines], which are in [tlExampleLeft]: an example that names nothing fails
-- when it is run, and what it names is not a use to wait for.
data Tally = Tally {
  tlFiles : HashMap String Unit,
  tlTokens : HashMap String (List Tok),
  tlLeft : HashMap String (List Site),
  tlOwn : HashMap String (List Tok),
  tlExampleLines : HashMap String (HashMap Int Unit),
  tlExampleLeft : HashMap String (List Site),
}

newTally : Unit -> Tally
newTally () = Tally {
  tlFiles = hmNew (),
  tlTokens = hmNew (),
  tlLeft = hmNew (),
  tlOwn = hmNew (),
  tlExampleLines = hmNew (),
  tlExampleLeft = hmNew (),
}

-- Match the identifiers of the file [path] to what the index recorded walking it,
-- [rows], which completes them with the places that gives and moves the uses that
-- were not where the parse said.
accountWalked : Tally -> RefIndex -> String -> Unit
accountWalked tally rows path = match hmGet path tally.tlTokens
  None => ()
  Some toks =>
    hmRemove path tally.tlTokens
    let members = filter (d => not d.dcExact) rows.declared
    let accounts = newAccounts ()
    let left = accountFile accounts rows path toks members
    applyMoves accounts rows
    hmSet path left tally.tlOwn
    fileLeft tally path left

-- File the identifiers [left] of the project file [path] that nothing accounts for.
fileLeft : Tally -> String -> List Tok -> Unit
fileLeft tally path left =
  hmSet path () tally.tlFiles
  each (t => fileSite tally t.tkText (Site path t.tkLoc)) left

-- File the place [site] as one of [name] that nothing accounts for.
fileSite : Tally -> String -> Site -> Unit
fileSite tally name (site@(Site path loc)) =
  let onExample =
    any
      (lines => isSome (hmGet (locLine loc) lines))
      (hmGet path tally.tlExampleLines)
  let table = if onExample then tally.tlExampleLeft else tally.tlLeft
  hmSet name (site :: optionOr [] (hmGet name table)) table

linesOfTokens : List Tok -> HashMap Int Unit
linesOfTokens tokens =
  let lines = hmNew ()
  each (t => hmSet (locLine t.tkLoc) () lines) tokens
  lines

-- The uses [rows] has of names that no source declares: those of a key the index
-- made for one, by namespace and name.
externalUses : RefIndex -> List ExternalUse
externalUses rows =
  let external key = match split "\t" key
    ["?ext", ns, name] => Some (ns, name)
    _ => None
  let use path loc (ns, name) =
    ExternalUse { xuNs = ns, xuName = name, xuPath = path, xuLoc = loc }
  flatMap
      ((key, uses) => match external key
        Some named => map ((path, loc) => use path loc named) !uses
        None => [])
      (hmEntries rows.refs)
    ++ flatMap
      ((_, uses) =>
        filterMap
          (u =>
            map
              (use u.luUri (Loc "" u.luFirst 0 u.luLast 0))
              (external u.luKey))
          !uses)
      (hmEntries rows.looseIn)

-- File as left over each of the uses [external] in a project file of a name that
-- nothing declares and the language does not have.  A field access is filed by its
-- name alone, so it is one only when no record anywhere has the field.
addUndeclared : List Declared -> List ExternalUse -> Tally -> Unit
addUndeclared declared external tally =
  let fields = hmNew ()
  each (d => if d.dcNs == nsField then hmSet d.dcName () fields) declared
  each
    (use =>
      if not (isBuiltinName use.xuNs use.xuName)
        && not (use.xuNs == nsField && isSome (hmGet use.xuName fields))
        && isSome (hmGet use.xuPath tally.tlFiles) then
        fileSite tally use.xuName (Site use.xuPath use.xuLoc))
    external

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

-- What finds the module an import names: the library, the sources of a build by
-- path and by the file each really is, and in [fdFound] what each search gave.
data Finder = Finder {
  fdLibrary : String,
  fdSources : HashMap String Source,
  fdByReal : HashMap String String,
  fdFound : HashMap String (Option Source),
}

-- The source an import spelled [spelling] in the file [path] names, by the loader's
-- own search.  A program or a test file is a load's entry, so with [entry] its
-- directory is searched before its package's; any other module is read through its
-- package's directory first.  A search is made once for a directory, a package and
-- a spelling.
importTarget : Finder ->
  Option Package ->
  String ->
  Bool ->
  String ->
  <IO> Option Source
importTarget finder pkg path entry spelling =
  let home = dirOf path
  let (root, deps) = match pkg
    Some p => (p.pkRoot, p.pkDeps)
    None => (home, [])
  let search =
    "\{debug entry} \{debug (isSome pkg)}\n\{home}\n\{root}\n\{spelling}"
  match hmGet search finder.fdFound
    Some found => found
    None =>
      let roots =
        if entry then
          [home, root, finder.fdLibrary]
        else
          [root, finder.fdLibrary, home]
      let found = do
        file <- moduleFileOf deps roots spelling
        known <- hmGet (canonicalOrSelf file) finder.fdByReal
        hmGet known finder.fdSources
      hmSet search found finder.fdFound
      found

-- A source as a kept lookup names it: the module, and the file it is in, since a
-- project's file and a library's can be one module.
targetText : Source -> String
targetText source = "\{source.scModule}\t\{source.scPath}"

isEntry : String -> List Decl -> Bool
isEntry path decls = endsWith "_test.mdk" path || any declaresMain decls

declaresMain : Decl -> Bool
declaresMain (DFunDef _ "main" _ _ _ _) = True
declaresMain (DAttrib _ inner) = declaresMain inner
declaresMain _ = False

-- ── symbols ──────────────────────────────────────────────────────────────────

-- The declared names, the project's before the library's, in source order.
symbolsOf : HashMap String Source ->
  (String -> Int -> Int) ->
  List Declared ->
  List Symbol
symbolsOf sources lastLine declared =
  let groups = hmNew ()
  let order = Ref []
  each (addDeclared sources lastLine groups order) declared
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
-- one symbol.  The first site in the file is its definition.  [lastLine] is where what
-- starts on a line of a file ends.
addDeclared : HashMap String Source ->
  (String -> Int -> Int) ->
  HashMap String Symbol ->
  Ref (List String) ->
  Declared ->
  Unit
addDeclared sources lastLine groups order d =
  let end = lastLine d.dcUri d.dcLast
  let group = "\{d.dcKey}\t\{optionOr "" d.dcOwner}"
  match hmGet group groups
    Some s =>
      let (Site path _) = s.sySite
      let rows =
        if path == d.dcUri then (d.dcFirst, end) :: s.syRows else s.syRows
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
          syLast = end,
          syRows = [(d.dcFirst, end)],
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
pathInSnapshot : Snapshot -> String -> <FileRead> Option String
pathInSnapshot snap file = hmGet (canonicalOrSelf file) snap.snByReal

-- Every declared name, the project's before the library's.
export
allSymbols : Snapshot -> List Symbol
allSymbols snap = toList snap.snSymbols

export
packedIndexOf : Snapshot -> PackedIndex
packedIndexOf snap = snap.snIndex

export
implSites : Snapshot -> List ImplSite
implSites snap = snap.snImpls

-- The project's files, in path order, without its library's.
export
projectSources : Snapshot -> List Source
projectSources snap =
  sortOn
    (s => s.scPath)
    (filter (s => not s.scLibrary) (hmValues snap.snSources))

-- The modules each module imports, by module id.
export
importsByModule : Snapshot -> HashMap String (List String)
importsByModule snap = snap.snImports

{- | The module an import spelled [spelling] in the file [path] names. -}
export
moduleSource : Snapshot -> String -> String -> Option Source
moduleSource snap path spelling = do
  importer <- hmGet path snap.snSources
  imported <- hmGet importer.scModule snap.snImports
  mid <- find
    (m => m == spelling || endsWith ".\{spelling}" m)
    (filter (== spelling) imported ++ imported)
  find (s => s.scModule == mid) (hmValues snap.snSources)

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

tokensOf : Snapshot -> String -> List Tok
tokensOf snap = recall snap snap.snTokens codeTokens

-- The lines of a source, kept for the file last asked for.
export
linesOf : Snapshot -> String -> Array String
linesOf snap = recall snap snap.snLines (textLines >> arrayFromList)

{- | The text of the line a site starts on. -}
export
lineAt : Snapshot -> Site -> Option String
lineAt snap (Site path loc) = arrayAt (locLine loc - 1) (linesOf snap path)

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
targetAt snap path _ tok = match (
  bindersAtToken snap.snIndex path tok.tkLoc,
  looseKeysAt snap path tok,
)
  ([], []) => NoName
  ([], loose) =>
    let targets = flatMap (targetsOfKey snap path tok) loose
    let many =
      "a declaration uses `\{tok.tkText}` for each of these, and which is meant here is not known"
    match (loose, targets)
      ([_], _) => answerOf tok many targets
      (_, []) => NoName
      _ => OneOf many targets
  (keys, _) =>
    answerOf
      tok
      "`\{tok.tkText}` is bound by more than one import"
      (flatMap (targetsOfKey snap path tok) keys)

-- Every identifier of the project's files that nothing in the index accounts for, or
-- that nothing declares.
export
leftOver : Snapshot -> List Site
leftOver snap = ordered (flatMap snd (hmEntries snap.snLeft))

-- The places in [path] where a doctest's expression has the word [name] and the index
-- cannot say what it names there.  A place a parse did not give is a line.
export
unknownInExamples : Snapshot -> String -> String -> List Loc
unknownInExamples snap path name =
  filterMap
    ((Site at loc) => if at == path then Some loc else None)
    (optionOr [] (hmGet name snap.snExampleLeft))

-- Whether the index cannot say what the identifier [tok] of [path] is.
export
isUnaccounted : Snapshot -> String -> Tok -> Bool
isUnaccounted snap path tok =
  any
    ((Site at loc) => at == path && placeKey loc == placeKey tok.tkLoc)
    (optionOr [] (hmGet tok.tkText snap.snLeft))

-- [why] is the reason for several targets that are not all fields.
answerOf : Tok -> String -> List Target -> Answer
answerOf tok _ [] = Unbound tok.tkText
answerOf tok _ ts
  | all isField ts && readsRef tok =
    OneOf
      "`.\{refField}` reads a `Ref`, or a record's field of that name; the type of what is before it decides"
      ts
answerOf _ _ [t] = Names t
answerOf (Tok { tkText = name, ... }) why ts =
  OneOf
    (if all isField ts then
      "`\{name}` is a record field, which is chosen by the record's type; these are the fields of that name this file can reach"
    else
      why)
    ts

readsRef : Tok -> Bool
readsRef tok = tok.tkAfterDot && tok.tkText == refField

export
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

-- The fields [name] may mean at [tok]: the one whose declaration holds the token, that
-- of the constructor whose braces it is in, else each one declared in a module the file
-- reaches.
fieldsAt : Snapshot -> String -> Tok -> String -> List Symbol
fieldsAt snap path tok name =
  let reached = modulesReached snap path
  let known = flatMap (m => symbolsOfKey snap (mkKey m nsField name)) reached
  match filter (declares path (locLine tok.tkLoc)) known
    [] => match filter (fieldOfHead snap path tok.tkLoc) known
      [] => known
      headed => headed
    own => own

{- | The fields a pun may stand for: `x` of `P { x }`, which is a variable too. -}
export
punnedFields : Snapshot -> String -> Tok -> List Symbol
punnedFields snap path tok =
  if tok.tkBraced then
    modulesReached snap path
      |> flatMap (m => symbolsOfKey snap (mkKey m nsField tok.tkText))
      |> filter (fieldOfHead snap path tok.tkLoc)
  else
    []

-- Whether the place [loc] is in the braces of a constructor of the record that declares
-- the field [s].
fieldOfHead : Snapshot -> String -> Loc -> Symbol -> Bool
fieldOfHead snap path loc s = any (declaredWith s) (headSymbols snap path loc)

-- What the constructor whose braces hold the name at [loc] directly may be.
headSymbols : Snapshot -> String -> Loc -> List Symbol
headSymbols snap path loc = optionOr [] (do
  tok <- hmGet (placeKey loc) (headsOf snap path)
  if isUpperName tok.tkText then Some (symbolsAt snap path tok) else None)

symbolsAt : Snapshot -> String -> Tok -> List Symbol
symbolsAt snap path tok =
  let targets = match targetAt snap path [] tok
    Names t => [t]
    OneOf _ ts => ts
    _ => []
  filterMap
    (t => match t
      OfSymbol s => Some s
      OfLocal _ _ => None)
    targets

{- | The value a field is read from or updated in, when it is a name: `r` at `x` of
   `r.x` and of `{ r | x = 1 }`. -}
export
recordRead : Snapshot -> String -> Tok -> Option Tok
recordRead snap path tok =
  if tok.tkAfterDot then
    let (Loc _ line col _ _) = tok.tkLoc
    find
      (t => match t.tkLoc
        Loc _ _ _ endLine endCol => endLine == line && endCol == col - 1)
      (tokensOf snap path)
  else
    hmGet (placeKey tok.tkLoc) (headsOf snap path)

{- | The types and constructors in reach of the file [path] that [name] may be, its
   qualifier left aside. -}
export
typesNamed : Snapshot -> String -> String -> List Symbol
typesNamed snap path name =
  let bare = optionOr name (last (split "." name))
  modulesReached snap path
    |> flatMap (m =>
      symbolsOfKey snap (mkKey m nsTy bare)
        ++ symbolsOfKey snap (mkKey m nsCtor bare))

{- | The fields the declaration of [s] has. -}
export
fieldsBeside : Snapshot -> Symbol -> List Symbol
fieldsBeside snap s =
  filter (t => t.syKind == KindField && declaredWith s t) (allSymbols snap)

-- Whether two symbols are of one declaration.
declaredWith : Symbol -> Symbol -> Bool
declaredWith s t =
  let (Site here _) = s.sySite
  let (Site there _) = t.sySite
  here == there && s.syFirst == t.syFirst

-- What says which record the braces are of that a name is directly in, by the name's
-- place: a constructor, or the value they update (`recordHeads`).
headsOf : Snapshot -> String -> HashMap Int Tok
headsOf snap = recall snap snap.snHeads (src =>
  let heads = hmNew ()
  let tokens = hmNew ()
  each (t => hmSet (placeKey t.tkLoc) t tokens) (codeTokens src)
  each
    ((label, head) => match hmGet (placeKey head) tokens
      Some tok => hmSet (placeKey label) tok heads
      None => ())
    (codeRecordHeads src)
  heads)

declares : String -> Int -> Symbol -> Bool
declares path line s =
  let (Site at _) = s.sySite
  at == path && s.syFirst <= line && line <= s.syLast

-- Those of [others] that some file of the project reaches which reaches [s] too.
export
reachedWith : Snapshot -> Symbol -> List Symbol -> List Symbol
reachedWith _ _ [] = []
reachedWith snap s others =
  let beside = hmNew ()
  each
    (file =>
      let reached = modulesReached snap file.scPath
      if any (== s.syModule) reached then each (m => hmSet m () beside) reached)
    (projectSources snap)
  filter (t => isSome (hmGet t.syModule beside)) others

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

-- The binders of the uses the token may be one of.
looseKeysAt : Snapshot -> String -> Tok -> List String
looseKeysAt snap path tok =
  let line = locLine tok.tkLoc
  looseUsesNamed snap.snIndex path tok.tkText
    |> filter (u => isNone u.luAt && u.luFirst <= line && line <= u.luLast)
    |> map (u => u.luKey)
    |> unique

-- ── definition ───────────────────────────────────────────────────────────────

-- Where a binder is defined: one site.  A function's is its signature, or its first
-- clause without one; a method's is in its interface, never in an `impl`.
export
definitionSite : Snapshot -> Target -> Option Site
definitionSite snap (OfLocal key _) = head (localSites snap key)
definitionSite snap (OfSymbol s)
  | s.syExact = Some s.sySite
  | otherwise = Some (memberSite snap s)

{- | [target] with the other symbol its word declares: `data R = { … }` writes the type's
   name and its constructor's with one. -}
export
withTwin : Snapshot -> Target -> List Target
withTwin _ (OfLocal key name) = [OfLocal key name]
withTwin snap (OfSymbol s)
  | isTypeOrConstructor s =
    let site = definitionSite snap (OfSymbol s) |> map siteOrder
    let isTwin t =
      t.syOrdinal /= s.syOrdinal
        && t.syName == s.syName
        && t.syModule == s.syModule
        && isTypeOrConstructor t
        && map siteOrder (definitionSite snap (OfSymbol t)) == site
    OfSymbol s :: map OfSymbol (filter isTwin (allSymbols snap))
  | otherwise = [OfSymbol s]

isTypeOrConstructor : Symbol -> Bool
isTypeOrConstructor s = s.syKind == KindType || s.syKind == KindConstructor

-- The binding sites of a local whose place is known.
localSites : Snapshot -> String -> List Site
localSites snap key =
  ordered (filter isPlaced (map siteOf (defsOf snap.snIndex key)))

isPlaced : Site -> Bool
isPlaced (Site _ loc) = locLine loc > 0

siteOf : (String, Loc) -> Site
siteOf (path, loc) = Site path loc

export
siteOrder : Site -> (String, Int, Int)
siteOrder (Site path loc) = (path, locLine loc, locCol loc)

-- The own tokens of a constructor or field the parse placed at its type's name: a
-- field has one in each variant that declares it.  A short-form record writes its
-- constructor nowhere, so the type's name stays the answer.
memberSites : Snapshot -> Symbol -> List Site
memberSites snap s =
  let (Site path loc) = s.sySite
  let ns = if s.syKind == KindField then nsField else nsCtor
  match memberTokens (tokensOf snap path) ns s.syName s.syFirst s.syLast loc
    [] => [s.sySite]
    toks => map (t => Site path t.tkLoc) toks

memberSite : Snapshot -> Symbol -> Site
memberSite snap s = optionOr s.sySite (head (memberSites snap s))

-- ── references ───────────────────────────────────────────────────────────────

-- [rfSites] are certain.  [rfUnplaced] counts uses by the declaration they are in,
-- whose own position is not known; [rfPossible] are field accesses that may read
-- this field or another of its name.  [rfImports] are the import members naming it.
-- [rfUnaccounted] are identifiers spelled as the target whose meaning is not known, and
-- [rfSpellings] the forms of syntax that apply it without its name.  [rfOperators] are
-- the operators that call it, which do not write its name either: a rename leaves them.
public export data References = References {
  rfSites : List Site,
  rfOperators : List Site,
  rfImports : List Site,
  rfUnplaced : List (Site, Int),
  rfPossible : List Site,
  rfUnaccounted : List Site,
  rfSpellings : List String,
}

noReferences : References
noReferences = References {
  rfSites = [],
  rfOperators = [],
  rfImports = [],
  rfUnplaced = [],
  rfPossible = [],
  rfUnaccounted = [],
  rfSpellings = [],
}

{- | What [decide] says of the uses of the field [s] that the index cannot tell from
   another record's, asked once for these sources. -}
export
readersOnce : Snapshot ->
  Symbol ->
  (Unit -> <e> Option (List Site)) ->
  <e> Option (List Site)
readersOnce snap s decide = match hmGet s.syOrdinal snap.snReaders
  Some known => known
  None =>
    let found = decide ()
    hmSet s.syOrdinal found snap.snReaders
    found

-- Every use of [target] in the project, with its declaration sites and the clause heads
-- of its `impl`s when [withDefinition].  Library files are not searched.
export
references : Snapshot -> Bool -> Target -> References
references snap withDefinition target =
  let found = match target
    OfLocal key _ => usesOfKey snap withDefinition None key
    OfSymbol s =>
      if s.syKind == KindField then
        fieldReferences snap withDefinition s
      else
        usesOfKey snap withDefinition (Some s) s.syKey
  let unknown = unaccounted snap target
  let places = hmNew ()
  each (s => hmSet (siteKey s) () places) unknown
  { found |
    rfSites = filter (s => isNone (hmGet (siteKey s) places)) found.rfSites,
    rfUnaccounted = unknown,
    rfOperators = operatorSites snap target,
    rfSpellings = spellingsOf target,
  }

siteKey : Site -> String
siteKey (Site path loc) = "\{path}\t\{intToString (placeKey loc)}"

-- The identifiers of the project spelled as [target], under any name an import gives
-- it, that the index does not account for or finds no declaration of.
export
unaccounted : Snapshot -> Target -> List Site
unaccounted snap (OfLocal key name) =
  let files = map ((Site path _) => path) (localSites snap key)
  filter
    ((Site path _) => any (== path) files)
    (optionOr [] (hmGet name snap.snLeft))
unaccounted snap (OfSymbol s) =
  let names = s.syName :: optionOr [] (hmGet s.syKey snap.snRenames)
  ordered
    (flatMap (name => optionOr [] (hmGet name snap.snLeft)) (unique names))

-- A name of the language itself, which no source declares.
export
isBuiltinName : String -> String -> Bool
isBuiltinName ns name
  | ns == nsTy = contains' name primitiveTypes
  | ns == nsCtor = contains' name primitiveConstructors
  | ns == nsEffect = contains' name builtInEffects
  | ns == nsField = name == refField
  | otherwise = False
  where
    contains' x xs = any (== x) xs

-- The field that reads a `Ref`.
export
refField : String
refField = "value"

-- The forms of syntax that apply a prelude function without writing its name.
spellingsOf : Target -> List String
spellingsOf (OfSymbol s)
  | s.syModule == "core" = toList (syntaxOf s.syName)
spellingsOf _ = []

-- The operators of the project that call a prelude method.
operatorSites : Snapshot -> Target -> List Site
operatorSites snap (OfSymbol s)
  | s.syModule == "core" =
    operatorsOf s.syName
      |> flatMap (key => map siteOf (usesOf snap.snIndex key))
      |> filter isPlaced
      |> ordered
operatorSites _ _ = []

-- The keys of the operators that dispatch through the prelude method [name].
operatorsOf : String -> List String
operatorsOf name =
  let calls method op = method op == Some name
  let binary = filter (calls binopDispatchMethod) [
    "==", "/=", "<", ">", "<=", ">=", "++", "+", "-", "*", "/", "%"
  ]
  map binaryKey binary ++ map unaryKey (filter (calls unopMethod) ["-"])

syntaxOf : String -> Option String
syntaxOf ("andThen" | "pure") = Some "`do` blocks"
syntaxOf ("deferThen" | "deferPure") = Some "`defer` blocks"
syntaxOf "display" = Some "`\\{…}` in strings"
syntaxOf "fromEntries" = Some "`Name { … }` literals"
syntaxOf "fromInt" = Some "number literals"
syntaxOf ("index" | "slice" | "sliceInclusiveEnd") = Some "`e[…]`"
syntaxOf ("arbitrary" | "shrink") = Some "`prop` parameters"
syntaxOf _ = None

usesOfKey : Snapshot -> Bool -> Option Symbol -> String -> References
usesOfKey snap withDefinition symbol key =
  let index = snap.snIndex
  let declared = if withDefinition then declarationSites snap symbol key else []
  let (placed, unnamed) = partitionSites snap (map siteOf (usesOf index key))
  let (loose, unplaced) = splitLoose snap (looseUsesOf index key)
  { noReferences |
    rfSites = ordered (declared ++ placed ++ loose),
    rfImports = ordered (map siteOf (importSitesOf index key)),
    rfUnplaced = map (s => (s, 1)) unnamed ++ unplaced,
  }

export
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
      filter (isOwnSite s) (map siteOf (defsOf snap.snIndex key))
    else
      memberSites snap s
  filter (inProjectSite snap) sites

-- Two records of one module file their fields of one name under one key.  Of the
-- definitions with a field's key, its own are those on the lines of its declaration.
isOwnSite : Symbol -> Site -> Bool
isOwnSite s (Site path loc) =
  let (Site home _) = s.sySite
  s.syKind /= KindField
    || path == home
      && any
        ((first, last) => locLine loc >= first && locLine loc <= last)
        s.syRows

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

-- The labels a variable's token stands for, and the uses no token was found for, by the
-- lines of their declaration with how many each holds.
splitLoose : Snapshot -> List LooseUse -> (List Site, List (Site, Int))
splitLoose snap uses =
  let own = filter (u => inProject snap u.luUri) uses
  let counts = hmNew ()
  let order = Ref []
  each
    (u =>
      if isNone u.luAt then
        let site = Site u.luUri (Loc "" u.luFirst 0 u.luLast 0)
        let id = siteKey site
        match hmGet id counts
          Some n => hmSet id (n + 1) counts
          None =>
            order := site :: !order
            hmSet id 1 counts)
    own
  (
    filterMap (u => map (Site u.luUri) u.luAt) own,
    map
      (site => (site, optionOr 0 (hmGet (siteKey site) counts)))
      (reverse !order),
  )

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
  let mayReadRef = if s.syName == refField then followsDot snap else _ => False
  -- a use may be of [s] and is of no other field, or may be of another too
  let reading (site@(Site path loc)) =
    let c = certain path
    if not (any (== s.syOrdinal) c) then
      (False, False)
    else if length c == 1 then
      (True, mayReadRef site)
    else match headSymbols snap path loc
      [] => (True, True)
      heads => (any (declaredWith s) heads, length heads > 1)
  let read = map (site => (site, reading site)) sites
  let mine =
    filterMap
      ((site, how) => if how == (True, False) then Some site else None)
      read
  let shared =
    filterMap
      ((site, how) => if how == (True, True) then Some site else None)
      read
  let declared =
    if withDefinition then declarationSites snap (Some s) s.syKey else []
  { noReferences |
    rfSites = ordered (declared ++ mine),
    rfUnplaced =
      filter
        ((Site path _, _) => any (== s.syOrdinal) (certain path))
        (flatMap (r => r.rfUnplaced) filed),
    rfPossible = ordered shared,
  }

-- Whether the name at a site is read from the value before a `.`.
export
followsDot : Snapshot -> Site -> Bool
followsDot snap (Site path loc) =
  any
    (t => t.tkAfterDot && placeKey t.tkLoc == placeKey loc)
    (tokensOf snap path)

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
  KindType =>
    let named = headOfAlias snap s.syKey
    let isIt key = headOfAlias snap key == named
    Some (instances snap (i => any isIt i.isTypes) None)
  KindMethod =>
    let iface = mkKey s.syModule nsTy (optionOr "" s.syOwner)
    Some (instances snap (i => i.isIface == iface) (Some s.syName))
  _ => None

-- The symbols an `impl` of [s] names in its header: the interface, for a method.
export
implSubjects : Snapshot -> Symbol -> List Symbol
implSubjects snap s = match s.syOwner
  Some owner if s.syKind == KindMethod =>
    filter
      (o => o.syKind == KindInterface)
      (optionOr [] (hmGet (mkKey s.syModule nsTy owner) snap.snByKey))
  _ => [s]

-- The type an alias stands for, through any other alias; another type's own key.
headOfAlias : Snapshot -> String -> String
headOfAlias snap = go aliasLimit
  where
    go fuel key = match hmGet key snap.snAliases
      Some head if fuel > 0 => go (fuel - 1) head
      _ => key

-- An alias of itself is an error the compiler reports; this only ends on it.
aliasLimit : Int
aliasLimit = 100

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
  -- Whether only what another module can import is kept.
  fiExported : Bool,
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
      && (s.syPublic || not wanted.fiExported)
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

export
inScope : Scope -> Symbol -> Bool
inScope Everywhere _ = True
inScope InProject s = not s.syLibrary
inScope InLibrary s = s.syLibrary

splitQuery : String -> (String, String)
splitQuery text = match reverse (split "." (trim text))
  name :: m :: ms => (join "." (reverse (m :: ms)), name)
  _ => ("", trim text)

{- | The declarations with exactly the name [text] writes: the project's, or the
   library's when the project has none.

   [text] is a name, and before it, to narrow, the dotted path of its module, of
   its owner (a field's record, a method's interface) or of both, and a kind
   word: `get`, `map.get`, `Gate.name`, `field tools.gate.Gate.name`.  A module
   may be written as code qualifies by it: `HashMap.get` for `hash_map.get`.  A
   module's whole id means that module before one whose id ends in it. -}
export
named : Snapshot -> String -> List Symbol
named snap text =
  let (kind, dotted) = match filter (/= "") (split " " (trim text))
    [word, rest] => (find (k => kindName k == word) symbolKinds, rest)
    _ => (None, trim text)
  let (within, name) = splitQuery dotted
  let isUnder path = within == path || endsWith ".\{within}" path
  -- A derived qualifier is one word, and starts with a capital as no module id does.
  let qualifies s =
    not (contains "." within) && moduleQualifier s.syModule == within
  let keep s =
    s.syName == name
      && (kind == None || kind == Some s.syKind)
      && (within == ""
        || isUnder s.syModule
        || qualifies s
        || option False (o => isUnder "\{s.syModule}.\{o}") s.syOwner)
  let found = filter keep (toList snap.snSymbols)
  -- A module written whole is that module: `list.get` is the library's `list`, and
  -- not the `fixtures.list` of a project.
  let whole = match filter (s => s.syModule == within) found
    [] => found
    exact => exact
  match filter (s => not s.syLibrary) whole
    [] => whole
    own => own

{- | Every kind of symbol, in the order a caller is told of them. -}
export
symbolKinds : List SymbolKind
symbolKinds = [
  KindValue,
  KindType,
  KindInterface,
  KindConstructor,
  KindField,
  KindMethod,
  KindEffect,
]

-- ── what a symbol says ───────────────────────────────────────────────────────

-- [dtSignature] is source text: a value's signature or first clause line, a type's
-- declaration, or the line a member is written on.
public export data Detail = Detail {
  dtSymbol : Symbol,
  dtSite : Site,
  dtSignature : String,
  dtDoc : String,
}

-- The details of [symbols], reading each file's comments once.  [docsAbove] gives the
-- doc comment above each of some lines of a source (`tools/doc.mdk`): the caller
-- hands it in, since what this module imports is what a kept entry is made by
-- (`tools/index_maker.mdk`), and the renderer of docs is no part of that.
export
detailsOf : (String -> List Int -> List String) ->
  Snapshot ->
  List Symbol ->
  List Detail
detailsOf docsAbove snap symbols =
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
        (zip sites texts))
    paths
  filterMap (s => hmGet s.syOrdinal docs) symbols

isMemberKind : SymbolKind -> Bool
isMemberKind k = k == KindConstructor || k == KindField || k == KindMethod

docLine : (Symbol, Site) -> Int
docLine (s, Site _ loc) =
  if isMemberKind s.syKind then locLine loc else s.syFirst

detail : Snapshot -> Symbol -> Site -> String -> Detail
detail snap s site doc = Detail {
  dtSymbol = s,
  dtSite = site,
  dtSignature = writtenAt snap s site,
  dtDoc = doc,
}

{- | What a search shows of [s] beside its name: a value's signature, a member's
   line, and the first lines of any other declaration. -}
export
signatureOf : Snapshot -> Symbol -> String
signatureOf snap s = writtenAt snap s s.sySite

writtenAt : Snapshot -> Symbol -> Site -> String
writtenAt snap s (Site path loc) =
  let text = linesOf snap path
  trim (if isMemberKind s.syKind then
    sliceLines text (locLine loc) (locLine loc)
  else if s.syKind == KindValue then
    sliceLines text s.syFirst (signatureEnd text s)
  else
    sliceLines text s.syFirst (min s.syLast (s.syFirst + 11)))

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
(DUse false (UseGroup ("driver" "search_roots") ((mem "DerivedProject" true) (mem "deriveProject" false) (mem "projectDirOf" false))))
(DUse false (UseGroup ("driver" "module_mint") ((mem "canonicalPathIds" false))))
(DUse false (UseGroup ("driver" "import_edges") ((mem "importSpellings" false) (mem "rekeyImports" false))))
(DUse false (UseGroup ("driver" "import_spelling") ((mem "moduleFileOf" false))))
(DUse false (UseGroup ("driver" "project_manifest") ((mem "readDeps" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true) (mem "binopDispatchMethod" false) (mem "locLine" false) (mem "unopMethod" false))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "moduleQualifier" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseWithPositionsOptPairs" false))))
(DUse false (UseGroup ("frontend" "resolve_builtins") ((mem "builtInEffects" false) (mem "primitiveConstructors" false) (mem "primitiveTypes" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "entries" false "hmEntries") (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "keys" false "hmKeys") (mem "new" false "hmNew") (mem "deleteInPlace" false "hmRemove") (mem "values" false "hmValues"))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "head" false) (mem "indexed" false) (mem "last" false) (mem "reverse" false) (mem "sort" false) (mem "sortOn" false) (mem "take" false) (mem "unique" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "endsWith" false) (mem "join" false) (mem "lines" false "textLines") (mem "split" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "toLower" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "dirOf" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "manifestThere" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "offsetToSourcePosition" false) (mem "sourcePositionToOffset" false) (mem "utf16PositionToOffset" false))))
(DUse false (UseGroup ("tools" "index_entry") ((mem "ExternalUse" true) (mem "Extra" true))))
(DUse false (UseGroup ("tools" "index_store") ((mem "Store" false) (mem "loadEntry" false) (mem "openStore" false) (mem "pruneStore" false) (mem "saveEntry" false))))
(DUse false (UseGroup ("tools" "load_reach") ((mem "reachLines" false))))
(DUse false (UseGroup ("tools" "packed_index") ((mem "PackedIndex" false) (mem "assemble" false) (mem "bindersAtToken" false) (mem "defsOf" false) (mem "importSitesOf" false) (mem "looseUsesNamed" false) (mem "looseUsesOf" false) (mem "packFile" false) (mem "usesOf" false))))
(DUse false (UseGroup ("tools" "repo_listing") ((mem "ignoredWithoutSources" false))))
(DUse false (UseGroup ("tools" "refindex_data") ((mem "DeclForm" true) (mem "Declared" true) (mem "ImplSite" true) (mem "LooseUse" true) (mem "RefIndex" true))))
(DUse false (UseGroup ("tools" "refindex_held") ((mem "SymbolSources" true) (mem "Held" false) (mem "buildSymbolIndex" false))))
(DUse false (UseGroup ("tools" "refindex_module") ((mem "doctestDecls" false))))
(DUse false (UseGroup ("tools" "refindex_order") ((mem "enumerateWithin" false))))
(DUse false (UseGroup ("tools" "refindex_walk") ((mem "binaryKey" false) (mem "unaryKey" false))))
(DUse false (UseGroup ("tools" "refindex_keys") ((mem "mkKey" false) (mem "nsCtor" false) (mem "nsEffect" false) (mem "nsField" false) (mem "nsMethod" false) (mem "nsTy" false))))
(DUse true (UseGroup ("tools" "source_tokens") ((mem "Tok" true) (mem "identifierTokens" false))))
(DUse true (UseGroup ("tools" "doctest_code") ((mem "codeTokens" false))))
(DUse false (UseGroup ("tools" "name_places") ((mem "isUpperName" false))))
(DUse false (UseGroup ("tools" "doctest_code") ((mem "codeRecordHeads" false) (mem "doctestSources" false) (mem "doctestTokens" false) (mem "withDoctests" false))))
(DUse false (UseGroup ("tools" "source_tokens") ((mem "identifierTokens" false) (mem "identifiersAmong" false) (mem "lastLineFrom" false) (mem "linesBelow" false))))
(DUse false (UseGroup ("tools" "token_account") ((mem "accountFile" false) (mem "applyMoves" false) (mem "memberTokens" false) (mem "newAccounts" false) (mem "placeKey" false))))
(DData Public "Source" () ((variant "Source" (ConNamed (field "scPath" (TyCon "String")) (field "scModule" (TyCon "String")) (field "scText" (TyCon "String")) (field "scLibrary" (TyCon "Bool"))))) ())
(DData Abstract "Snapshot" () ((variant "Snapshot" (ConNamed (field "snId" (TyCon "String")) (field "snRoot" (TyCon "String")) (field "snIndex" (TyCon "PackedIndex")) (field "snImpls" (TyApp (TyCon "List") (TyCon "ImplSite"))) (field "snImports" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "snSources" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Source"))) (field "snByReal" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "snSymbols" (TyApp (TyCon "Array") (TyCon "Symbol"))) (field "snByKey" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Symbol")))) (field "snUnparsed" (TyApp (TyCon "List") (TyCon "String"))) (field "snOthers" (TyApp (TyCon "List") (TyCon "String"))) (field "snDependents" (TyApp (TyCon "List") (TyCon "String"))) (field "snWhole" (TyCon "Bool")) (field "snAliases" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "snRenames" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "snLeft" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Site")))) (field "snExampleLeft" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Site")))) (field "snFiles" (TyCon "Files")) (field "snWritten" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))))) (field "snChecks" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Checked"))) (field "snReaders" (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Site"))))) (field "snLines" (TyApp (TyCon "Recent") (TyApp (TyCon "Array") (TyCon "String")))) (field "snTokens" (TyApp (TyCon "Recent") (TyApp (TyCon "List") (TyCon "Tok")))) (field "snHeads" (TyApp (TyCon "Recent") (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyCon "Tok")))) (field "snChars" (TyApp (TyCon "Recent") (TyCon "Text"))) (field "snKept" (TyCon "Kept"))))) ())
(DData Private "Kept" () ((variant "Kept" (ConNamed (field "kpGround" (TyCon "String")) (field "kpIndexed" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Held"))) (field "kpExtras" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Extra"))) (field "kpWalked" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "kpStore" (TyApp (TyCon "Option") (TyCon "Store"))) (field "kpOwed" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Held") (TyCon "Extra"))))) (field "kpPaths" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))) (field "kpListed" (TyApp (TyCon "Ref") (TyCon "String")))))) ())
(DTypeSig false "newKept" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Store")) (TyCon "Kept"))))
(DFunDef false "newKept" ((PVar "ground") (PVar "store")) (ERecordCreate "Kept" ((fa "kpGround" (EVar "ground")) (fa "kpIndexed" (EApp (EVar "hmNew") (ELit LUnit))) (fa "kpExtras" (EApp (EVar "hmNew") (ELit LUnit))) (fa "kpWalked" (EApp (EVar "Ref") (EListLit))) (fa "kpStore" (EVar "store")) (fa "kpOwed" (EApp (EVar "Ref") (EListLit))) (fa "kpPaths" (EApp (EVar "Ref") (EVar "None"))) (fa "kpListed" (EApp (EVar "Ref") (ELit (LString "")))))))
(DTypeSig false "forgetGone" (TyFun (TyCon "Kept") (TyFun (TyCon "Files") (TyCon "Unit"))))
(DFunDef false "forgetGone" ((PVar "kept") (PVar "files")) (EBlock (DoLet false false (PVar "paths") (EApp (EApp (EVar "map") (ELam ((PVar "f")) (EFieldAccess (EVar "f") "gaPath"))) (EFieldAccess (EVar "files") "flRows"))) (DoLet false false (PVar "listed") (EApp (EVar "hashStringHex") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "paths")))) (DoExpr (EIf (EBinOp "/=" (EVar "listed") (EUnOp "!" (EFieldAccess (EVar "kept") "kpListed"))) (EBlock (DoLet false false (PVar "present") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (ELit LUnit)) (EVar "present")))) (EVar "paths"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "path")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "present"))) (EBlock (DoExpr (EApp (EApp (EVar "hmRemove") (EVar "path")) (EFieldAccess (EVar "kept") "kpIndexed"))) (DoExpr (EApp (EApp (EVar "hmRemove") (EVar "path")) (EFieldAccess (EVar "kept") "kpExtras")))) (ELit LUnit)))) (EBinOp "++" (EApp (EVar "hmKeys") (EFieldAccess (EVar "kept") "kpIndexed")) (EApp (EVar "hmKeys") (EFieldAccess (EVar "kept") "kpExtras"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "kept") "kpListed")) (EVar "listed"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "kept") "kpPaths")) (EApp (EVar "Some") (EVar "paths"))))) (ELit LUnit)))))
(DTypeAlias false "StoreFor" () (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Store"))))))
(DTypeSig false "keptFromStore" (TyFun (TyCon "StoreFor") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Files") (TyEffect ("IO") None (TyCon "Kept"))))))
(DFunDef false "keptFromStore" ((PVar "storeFor") (PVar "ground") (PVar "files")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "count") (ELam ((PVar "f")) (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "f") "gaLibrary")) (EApp (EVar "isSome") (EFieldAccess (EVar "f") "gaText"))))) (EFieldAccess (EVar "files") "flRows"))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "newKept") (EApp (EVar "groundKey") (EVar "ground"))) (EApp (EApp (EVar "storeFor") (EVar "ground")) (EVar "own")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "store")) (EApp (EApp (EVar "each") (ELam ((PVar "f")) (EBlock (DoLet false false (PVar "found") (EApp (EApp (EVar "andThen") (EFieldAccess (EVar "f") "gaText")) (ELam ((PVar "text")) (EApp (EApp (EApp (EVar "loadEntry") (EVar "store")) (EFieldAccess (EVar "f") "gaPath")) (EApp (EVar "hashStringHex") (EVar "text")))))) (DoExpr (EMatch (EVar "found") (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PTuple (PVar "held") (PVar "extra"))) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "f") "gaPath")) (EVar "held")) (EFieldAccess (EVar "kept") "kpIndexed"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "f") "gaPath")) (EVar "extra")) (EFieldAccess (EVar "kept") "kpExtras")))))))))) (EFieldAccess (EVar "files") "flRows")))) (EApp (EVar "toList") (EFieldAccess (EVar "kept") "kpStore")))) (DoExpr (EVar "kept"))))
(DTypeSig false "oweWalked" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Snapshot") (TyCon "Unit"))))
(DFunDef false "oweWalked" ((PVar "buffers") (PVar "snap")) (EBlock (DoLet false false (PVar "kept") (EFieldAccess (EVar "snap") "snKept")) (DoLet false false (PVar "open") (EApp (EApp (EVar "filterMap") (ELam ((PVar "real")) (EApp (EApp (EVar "hmGet") (EVar "real")) (EFieldAccess (EVar "snap") "snByReal")))) (EVar "buffers"))) (DoExpr (EIf (EApp (EVar "isSome") (EFieldAccess (EVar "kept") "kpStore")) (EApp (EApp (EVar "each") (ELam ((PVar "path")) (EMatch (ETuple (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "kept") "kpIndexed")) (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "kept") "kpExtras"))) (arm (PTuple (PCon "Some" (PVar "held")) (PCon "Some" (PVar "extra"))) ((GBool (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "isPrelude") (EVar "snap")) (EVar "path")) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "path")))) (EVar "open")))))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "kept") "kpOwed")) (EBinOp "::" (ETuple (EVar "path") (EVar "held") (EVar "extra")) (EUnOp "!" (EFieldAccess (EVar "kept") "kpOwed"))))) (arm PWild () (ELit LUnit))))) (EUnOp "!" (EFieldAccess (EVar "kept") "kpWalked"))) (ELit LUnit)))))
(DTypeSig true "flushStores" (TyFun (TyCon "Session") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "flushStores" ((PVar "session")) (EApp (EApp (EVar "each") (ELam ((PVar "snap")) (EBlock (DoLet false false (PVar "kept") (EFieldAccess (EVar "snap") "snKept")) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "store")) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "path") (PVar "held") (PVar "extra"))) (EApp (EApp (EApp (EApp (EVar "saveEntry") (EVar "store")) (EVar "path")) (EVar "held")) (EVar "extra")))) (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "kept") "kpOwed"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "kept") "kpOwed")) (EListLit))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "pruneStore") (EVar "store"))) (EApp (EVar "toList") (EUnOp "!" (EFieldAccess (EVar "kept") "kpPaths"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "kept") "kpPaths")) (EVar "None")))))) (EApp (EVar "toList") (EFieldAccess (EVar "kept") "kpStore"))))))) (EUnOp "!" (EVar "session"))))
(DTypeSig false "isPrelude" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isPrelude" ((PVar "snap") (PVar "path")) (EApp (EApp (EVar "any") (ELam ((PVar "s")) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "s") "scModule") (ELit (LString "core"))) (EBinOp "==" (EFieldAccess (EVar "s") "scModule") (ELit (LString "runtime")))))) (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "snap") "snSources"))))
(DTypeSig false "groundOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Files") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "groundOf" ((PVar "stdlibDir") (PVar "root") (PVar "files")) (EBinOp "::" (EVar "stdlibDir") (EBinOp "::" (EVar "root") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "path") (PVar "text"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "hashStringHex") (EVar "text")))) (ELit (LString ""))))) (EFieldAccess (EVar "files") "flManifests")))))
(DTypeSig false "groundKey" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "groundKey" ((PVar "ground")) (EApp (EVar "hashStringHex") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "ground"))))
(DTypeSig false "placeOf" (TyFun (TyCon "String") (TyFun (TyCon "Gathered") (TyCon "String"))))
(DFunDef false "placeOf" ((PVar "mid") (PVar "f")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "f") "gaReal"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "f") "gaPackage") "pkRoot"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EFieldAccess (EVar "f") "gaLibrary")))) (ELit (LString ""))))
(DData Public "Checked" () ((variant "Checked" (ConNamed (field "ckLoaded" (TyCon "Bool")) (field "ckFound" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))) (field "ckValueMains" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "checkedOnce" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyCon "Checked"))) (TyEffect () (Some "e") (TyCon "Checked"))))))
(DFunDef false "checkedOnce" ((PVar "snap") (PVar "key") (PVar "check")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "snap") "snChecks")) (arm (PCon "Some" (PVar "held")) () (EVar "held")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "found") (EApp (EVar "check") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "key")) (EVar "found")) (EFieldAccess (EVar "snap") "snChecks"))) (DoExpr (EVar "found"))))))
(DTypeSig true "wasChecked" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "wasChecked" ((PVar "snap") (PVar "key")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "snap") "snChecks"))))
(DTypeSig true "secondPaths" (TyFun (TyCon "Snapshot") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "secondPaths" ((PVar "snap")) (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "path") (PVar "real"))) (EMatch (EApp (EApp (EVar "hmGet") (EVar "real")) (EFieldAccess (EVar "snap") "snByReal")) (arm (PCon "Some" (PVar "held")) ((GBool (EBinOp "/=" (EVar "held") (EVar "path")))) (EApp (EVar "Some") (ETuple (EVar "path") (EVar "held")))) (arm PWild () (EVar "None"))))) (EFieldAccess (EFieldAccess (EVar "snap") "snFiles") "flSecond")))
(DTypeSig true "writtenImports" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "writtenImports" ((PVar "snap") (PVar "path")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "snap") "snWritten"))))
(DTypeSig true "manifests" (TyFun (TyCon "Snapshot") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "manifests" ((PVar "snap")) (EFieldAccess (EFieldAccess (EVar "snap") "snFiles") "flManifests"))
(DTypeAlias false "Recent" ("a") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyVar "a")))))
(DTypeSig false "recall" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "Recent") (TyVar "a")) (TyFun (TyFun (TyCon "String") (TyVar "a")) (TyFun (TyCon "String") (TyVar "a"))))))
(DFunDef false "recall" ((PVar "snap") (PVar "recent") (PVar "make") (PVar "path")) (EMatch (EUnOp "!" (EVar "recent")) (arm (PCon "Some" (PTuple (PVar "held") (PVar "value"))) ((GBool (EBinOp "==" (EVar "held") (EVar "path")))) (EVar "value")) (arm PWild () (EBlock (DoLet false false (PVar "value") (EApp (EVar "make") (EApp (EApp (EVar "textOf") (EVar "snap")) (EVar "path")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "recent")) (EApp (EVar "Some") (ETuple (EVar "path") (EVar "value"))))) (DoExpr (EVar "value"))))))
(DTypeSig true "snapshotId" (TyFun (TyCon "Snapshot") (TyCon "String")))
(DFunDef false "snapshotId" ((PVar "snap")) (EFieldAccess (EVar "snap") "snId"))
(DTypeSig true "snapshotRoot" (TyFun (TyCon "Snapshot") (TyCon "String")))
(DFunDef false "snapshotRoot" ((PVar "snap")) (EFieldAccess (EVar "snap") "snRoot"))
(DData Public "Coverage" () ((variant "Coverage" (ConNamed (field "cvUnparsed" (TyApp (TyCon "List") (TyCon "String"))) (field "cvOthers" (TyApp (TyCon "List") (TyCon "String"))) (field "cvDependents" (TyApp (TyCon "List") (TyCon "String"))) (field "cvWhole" (TyCon "Bool")) (field "cvSkipped" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "coverageOf" (TyFun (TyCon "Snapshot") (TyCon "Coverage")))
(DFunDef false "coverageOf" ((PVar "snap")) (ERecordCreate "Coverage" ((fa "cvUnparsed" (EFieldAccess (EVar "snap") "snUnparsed")) (fa "cvOthers" (EFieldAccess (EVar "snap") "snOthers")) (fa "cvDependents" (EFieldAccess (EVar "snap") "snDependents")) (fa "cvWhole" (EFieldAccess (EVar "snap") "snWhole")) (fa "cvSkipped" (EFieldAccess (EFieldAccess (EVar "snap") "snFiles") "flSkipped")))))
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
(DTypeSig true "othersWith" (TyFun (TyCon "Snapshot") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "othersWith" ((PVar "snap") (PVar "holds")) (EBlock (DoLet false true (PVar "closed") (ELam ((PVar "dir")) (EApp (EVar "manifestThere") (EVar "dir")))) (DoLet false true (PVar "accepted") (ELam ((PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "text")) () (EApp (EVar "holds") (EVar "text"))) (arm (PCon "Err" PWild) () (EVar "False"))))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "dir")) (EApp (EApp (EVar "any") (EVar "accepted")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "enumerateWithin") (EVar "walkLimit")) (EVar "closed")) (EVar "dir")))))) (EFieldAccess (EVar "snap") "snOthers")))))
(DTypeSig true "hasIdentifier" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "hasIdentifier" ((PVar "word") (PVar "text")) (EBinOp "&&" (EApp (EApp (EVar "contains") (EVar "word")) (EVar "text")) (EApp (EApp (EVar "any") (ELam ((PVar "t")) (EBinOp "==" (EFieldAccess (EVar "t") "tkText") (EVar "word")))) (EApp (EVar "identifierTokens") (EVar "text")))))
(DTypeSig true "openSnapshot" (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Snapshot"))))))
(DFunDef false "openSnapshot" ((PVar "session") (PVar "stdlibDir") (PVar "path")) (EApp (EApp (EApp (EVar "snapshotOf") (EVar "session")) (EVar "stdlibDir")) (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "path"))))
(DTypeSig true "rootOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "rootOf" ((PVar "stdlibDir") (PVar "path")) (EBlock (DoLet false false (PVar "entry") (EMatch (EApp (EVar "listDir") (EVar "path")) (arm (PCon "Ok" PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "/main.mdk")))) (arm (PCon "Err" PWild) () (EVar "path")))) (DoExpr (EApp (EVar "projectDirOf") (EApp (EApp (EVar "deriveProject") (EVar "stdlibDir")) (EVar "entry"))))))
(DTypeSig false "snapshotOf" (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Snapshot"))))))
(DFunDef false "snapshotOf" ((PVar "session") (PVar "stdlibDir") (PVar "root")) (EApp (EApp (EApp (EApp (EVar "snapshotWith") (EApp (EApp (EVar "openStore") (EVar "stdlibDir")) (EVar "root"))) (EVar "session")) (EVar "stdlibDir")) (EVar "root")))
(DTypeSig false "snapshotWith" (TyFun (TyCon "StoreFor") (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Snapshot")))))))
(DFunDef false "snapshotWith" ((PVar "storeFor")) (EApp (EApp (EVar "snapshotFrom") (EVar "storeFor")) (EListLit)))
(DTypeSig true "snapshotOver" (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyCon "Snapshot")))))))
(DFunDef false "snapshotOver" ((PVar "session") (PVar "stdlibDir") (PVar "root") (PVar "buffers")) (EApp (EApp (EApp (EApp (EApp (EVar "snapshotFrom") (EApp (EApp (EVar "openStore") (EVar "stdlibDir")) (EVar "root"))) (EVar "buffers")) (EVar "session")) (EVar "stdlibDir")) (EVar "root")))
(DTypeSig false "snapshotFrom" (TyFun (TyCon "StoreFor") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Snapshot"))))))))
(DFunDef false "snapshotFrom" ((PVar "storeFor") (PVar "buffers") (PVar "session") (PVar "stdlibDir") (PVar "root")) (EBlock (DoLet false false (PVar "files") (EApp (EApp (EApp (EVar "gatherWhole") (EVar "buffers")) (EVar "stdlibDir")) (EVar "root"))) (DoLet false false (PVar "id") (EApp (EApp (EVar "digestOf") (EVar "root")) (EVar "files"))) (DoLet false true (PVar "isSame") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "files") "flWhole") (EBinOp "==" (EFieldAccess (EVar "s") "snId") (EVar "id"))) (EBinOp "==" (EFieldAccess (EVar "s") "snRoot") (EVar "root"))))) (DoExpr (EMatch (EApp (EApp (EVar "find") (EVar "isSame")) (EUnOp "!" (EVar "session"))) (arm (PCon "Some" (PVar "snap")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "session")) (EBinOp "::" (EVar "snap") (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EBinOp "/=" (EFieldAccess (EVar "s") "snId") (EVar "id")))) (EUnOp "!" (EVar "session")))))) (DoExpr (EVar "snap")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "ground") (EApp (EApp (EApp (EVar "groundOf") (EVar "stdlibDir")) (EVar "root")) (EVar "files"))) (DoLet false false (PVar "kept") (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "s")) (EBinOp "==" (EFieldAccess (EVar "s") "snRoot") (EVar "root")))) (EUnOp "!" (EVar "session"))) (arm (PCon "Some" (PVar "old")) ((GBool (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "old") "snKept") "kpGround") (EApp (EVar "groundKey") (EVar "ground"))))) (EFieldAccess (EVar "old") "snKept")) (arm PWild () (EApp (EApp (EApp (EVar "keptFromStore") (EVar "storeFor")) (EVar "ground")) (EVar "files"))))) (DoExpr (EApp (EApp (EVar "forgetGone") (EVar "kept")) (EVar "files"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "session")) (EApp (EApp (EVar "take") (EBinOp "-" (EVar "keptSnapshots") (ELit (LInt 1)))) (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EBinOp "/=" (EFieldAccess (EVar "s") "snRoot") (EVar "root")))) (EUnOp "!" (EVar "session")))))) (DoLet false false (PVar "snap") (EApp (EApp (EApp (EApp (EApp (EVar "buildSnapshot") (EVar "stdlibDir")) (EVar "root")) (EVar "id")) (EVar "files")) (EVar "kept"))) (DoExpr (EApp (EApp (EVar "oweWalked") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "buffers"))) (EVar "snap"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "session")) (EBinOp "::" (EVar "snap") (EUnOp "!" (EVar "session"))))) (DoExpr (EVar "snap"))))))))
(DTypeSig true "isCurrent" (TyFun (TyCon "String") (TyFun (TyCon "Snapshot") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "isCurrent" ((PVar "stdlibDir") (PVar "snap")) (EBlock (DoLet false false (PVar "files") (EApp (EApp (EApp (EApp (EVar "gatherFiles") (EFieldAccess (EFieldAccess (EVar "snap") "snFiles") "flSkipped")) (EListLit)) (EVar "stdlibDir")) (EFieldAccess (EVar "snap") "snRoot"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "digestOf") (EFieldAccess (EVar "snap") "snRoot")) (EVar "files")) (EFieldAccess (EVar "snap") "snId")))))
(DTypeSig true "withTexts" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyCon "Snapshot") (TyEffect ("IO") None (TyCon "Snapshot"))))))
(DFunDef false "withTexts" ((PVar "stdlibDir") (PVar "texts") (PVar "snap")) (EBlock (DoLet false true (PVar "edited") (ELam ((PVar "f")) (EMatch (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "f") "gaPath")) (EVar "texts")) (arm (PCon "Some" (PVar "text")) () (ERecordUpdate (EVar "f") ((fa "gaText" (EApp (EVar "Some") (EVar "text")))))) (arm (PCon "None") () (EVar "f"))))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "map") (EVar "edited")) (EFieldAccess (EFieldAccess (EVar "snap") "snFiles") "flRows"))) (DoLet false false (PVar "files") (ERecordUpdate (EFieldAccess (EVar "snap") "snFiles") ((fa "flRows" (EVar "rows"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "buildSnapshot") (EVar "stdlibDir")) (EFieldAccess (EVar "snap") "snRoot")) (EApp (EApp (EVar "digestOf") (EFieldAccess (EVar "snap") "snRoot")) (EVar "files"))) (EVar "files")) (EFieldAccess (EVar "snap") "snKept")))))
(DData Private "Package" () ((variant "Package" (ConNamed (field "pkRoot" (TyCon "String")) (field "pkDeps" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))) ())
(DData Private "Gathered" () ((variant "Gathered" (ConNamed (field "gaPath" (TyCon "String")) (field "gaReal" (TyCon "String")) (field "gaPackage" (TyCon "Package")) (field "gaLibrary" (TyCon "Bool")) (field "gaText" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DData Private "Files" () ((variant "Files" (ConNamed (field "flRows" (TyApp (TyCon "List") (TyCon "Gathered"))) (field "flSecond" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "flReach" (TyApp (TyCon "List") (TyCon "String"))) (field "flOthers" (TyApp (TyCon "List") (TyCon "String"))) (field "flDependents" (TyApp (TyCon "List") (TyCon "String"))) (field "flManifests" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "flWhole" (TyCon "Bool")) (field "flDeps" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "flSkipped" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "gatherWhole" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Files"))))))
(DFunDef false "gatherWhole" ((PVar "buffers") (PVar "stdlibDir") (PVar "root")) (EBlock (DoLet false false (PVar "files") (EApp (EApp (EApp (EApp (EVar "gatherFiles") (EListLit)) (EVar "buffers")) (EVar "stdlibDir")) (EVar "root"))) (DoExpr (EIf (EFieldAccess (EVar "files") "flWhole") (EVar "files") (EMatch (EApp (EApp (EVar "flatMap") (EVar "ignoredWithoutSources")) (EBinOp "::" (EVar "root") (EApp (EApp (EVar "map") (EVar "snd")) (EFieldAccess (EVar "files") "flDeps")))) (arm (PList) () (EVar "files")) (arm (PVar "skipped") () (EApp (EApp (EApp (EApp (EVar "gatherFiles") (EVar "skipped")) (EVar "buffers")) (EVar "stdlibDir")) (EVar "root"))))))))
(DTypeSig false "gatherFiles" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Files")))))))
(DFunDef false "gatherFiles" ((PVar "skipped") (PVar "buffers") (PVar "stdlibDir") (PVar "root")) (EBlock (DoLet false false (PVar "leftOut") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "dir")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (ELit LUnit)) (EVar "leftOut")))) (EVar "skipped"))) (DoLet false true (PVar "isSkipped") (ELam ((PVar "real")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "leftOut"))))) (DoLet false false (PVar "texts") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "real") (PVar "text"))) (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (EVar "text")) (EVar "texts")))) (EVar "buffers"))) (DoLet false false (PVar "own") (ERecordCreate "Package" ((fa "pkRoot" (EVar "root")) (fa "pkDeps" (EApp (EVar "readDeps") (EVar "root")))))) (DoLet false false (PVar "deps") (EApp (EApp (EVar "dependencyPackages") (EListLit (EApp (EVar "canonicalOrSelf") (EVar "root")))) (EFieldAccess (EVar "own") "pkDeps"))) (DoLet false false (PVar "library") (ERecordCreate "Package" ((fa "pkRoot" (EVar "stdlibDir")) (fa "pkDeps" (EListLit))))) (DoLet false false (PVar "seen") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "whole") (EApp (EVar "Ref") (EVar "True"))) (DoLet false false (PVar "others") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "second") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "isDependency") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (DoExpr (EApp (EApp (EVar "any") (ELam ((PVar "p")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "p") "pkRoot")) (EVar "real")))) (EVar "deps")))))) (DoLet false false (PVar "libraryReal") (EApp (EVar "canonicalOrSelf") (EVar "stdlibDir"))) (DoLet false false (PVar "isOther") (ELam ((PVar "dir")) (EIf (EBinOp "&&" (EApp (EVar "manifestThere") (EVar "dir")) (EApp (EVar "not") (EApp (EVar "isDependency") (EVar "dir")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "others")) (EBinOp "::" (EVar "dir") (EUnOp "!" (EVar "others"))))) (DoExpr (EVar "True"))) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (DoExpr (EBinOp "||" (EBinOp "==" (EVar "real") (EVar "libraryReal")) (EApp (EVar "isSkipped") (EVar "real")))))))) (DoLet false false (PVar "onDisk") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "filesOf") (EVar "texts")) (EVar "seen")) (EVar "second")) (EVar "whole")) (EVar "isOther")) (EVar "False")) (EVar "own"))) (DoLet false false (PVar "read") (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "filesOf") (EVar "texts")) (EVar "seen")) (EVar "second")) (EVar "whole")) (ELam ((PVar "dir")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "skipped"))) (EApp (EVar "isSkipped") (EApp (EVar "canonicalOrSelf") (EVar "dir")))))) (EVar "True"))) (EBinOp "++" (EVar "deps") (EListLit (EVar "library"))))) (DoLet false false (PTuple (PVar "reach") (PVar "reachedAll")) (EApp (EApp (EApp (EApp (EVar "reachLines") (EVar "walkLimit")) (EVar "isSkipped")) (ELam ((PVar "real")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "seen"))))) (EBinOp "::" (EVar "root") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EFieldAccess (EVar "p") "pkRoot"))) (EVar "deps")) (EListLit (EVar "stdlibDir")))))) (DoLet false false (PVar "unsaved") (EApp (EApp (EVar "filterMap") (EApp (EApp (EApp (EVar "unsavedFile") (EVar "seen")) (EApp (EVar "reverse") (EUnOp "!" (EVar "others")))) (EVar "own"))) (EVar "buffers"))) (DoLet false false (PVar "project") (EBinOp "++" (EVar "onDisk") (EVar "unsaved"))) (DoLet false false (PVar "nested") (EApp (EApp (EApp (EApp (EVar "allNested") (EVar "whole")) (EVar "isDependency")) (EApp (EVar "canonicalOrSelf") (EVar "root"))) (EApp (EVar "reverse") (EUnOp "!" (EVar "others"))))) (DoExpr (ERecordCreate "Files" ((fa "flRows" (EBinOp "++" (EVar "project") (EVar "read"))) (fa "flSecond" (EApp (EVar "reverse") (EUnOp "!" (EVar "second")))) (fa "flReach" (EVar "reach")) (fa "flOthers" (EApp (EVar "reverse") (EUnOp "!" (EVar "others")))) (fa "flDependents" (EApp (EApp (EVar "filter") (EApp (EVar "dependsOn") (EVar "root"))) (EVar "nested"))) (fa "flManifests" (EApp (EApp (EVar "map") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml")))) (DoExpr (ETuple (EVar "path") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "toOption") (EApp (EVar "readFile") (EVar "path"))))))))) (EBinOp "::" (EVar "root") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EFieldAccess (EVar "p") "pkRoot"))) (EVar "deps")) (EVar "nested"))))) (fa "flWhole" (EBinOp "&&" (EUnOp "!" (EVar "whole")) (EVar "reachedAll"))) (fa "flDeps" (EApp (EApp (EVar "flatMap") (ELam ((PVar "p")) (EFieldAccess (EVar "p") "pkDeps"))) (EBinOp "::" (EVar "own") (EVar "deps")))) (fa "flSkipped" (EVar "skipped")))))))
(DTypeSig false "allNested" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "allNested" ((PVar "whole") (PVar "isDependency") (PVar "own") (PVar "dirs")) (EBlock (DoLet false false (PVar "met") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "own")) (ELit LUnit)) (EVar "met"))) (DoLet false true (PVar "isNew") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (DoLet false false (PVar "new") (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "met")))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ELit LUnit)) (EVar "met"))) (DoExpr (EVar "new"))))) (DoLet false true (PVar "below") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "found") (EApp (EVar "Ref") (EListLit))) (DoLet false true (PVar "closed") (ELam ((PVar "sub")) (EIf (EApp (EVar "manifestThere") (EVar "sub")) (EBlock (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "isDependency") (EVar "sub"))) (EApp (EApp (EVar "$setRef") (EVar "found")) (EBinOp "::" (EVar "sub") (EUnOp "!" (EVar "found")))) (ELit LUnit))) (DoExpr (EVar "True"))) (EVar "False")))) (DoLet false false (PTuple PWild (PVar "complete")) (EApp (EApp (EApp (EVar "enumerateWithin") (EVar "walkLimit")) (EVar "closed")) (EVar "dir"))) (DoExpr (EIf (EApp (EVar "not") (EVar "complete")) (EApp (EApp (EVar "$setRef") (EVar "whole")) (EVar "False")) (ELit LUnit))) (DoExpr (EBinOp "::" (EVar "dir") (EApp (EApp (EVar "flatMap") (EVar "below")) (EApp (EApp (EVar "filter") (EVar "isNew")) (EApp (EVar "reverse") (EUnOp "!" (EVar "found")))))))))) (DoExpr (EApp (EApp (EVar "flatMap") (EVar "below")) (EApp (EApp (EVar "filter") (EVar "isNew")) (EVar "dirs"))))))
(DTypeSig false "dependsOn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "dependsOn" ((PVar "root") (PVar "dir")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (DoExpr (EApp (EApp (EVar "any") (ELam ((PVar "p")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "p") "pkRoot")) (EVar "real")))) (EApp (EApp (EVar "dependencyPackages") (EListLit (EApp (EVar "canonicalOrSelf") (EVar "dir")))) (EApp (EVar "readDeps") (EVar "dir")))))))
(DTypeSig false "dependencyPackages" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Package"))))))
(DFunDef false "dependencyPackages" (PWild (PList)) (EListLit))
(DFunDef false "dependencyPackages" ((PVar "seen") (PCons (PTuple PWild (PVar "dir")) (PVar "rest"))) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (DoExpr (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "real")))) (EVar "seen")) (EApp (EApp (EVar "dependencyPackages") (EVar "seen")) (EVar "rest")) (EBlock (DoLet false false (PVar "found") (ERecordCreate "Package" ((fa "pkRoot" (EVar "dir")) (fa "pkDeps" (EApp (EVar "readDeps") (EVar "dir")))))) (DoExpr (EBinOp "::" (EVar "found") (EApp (EApp (EVar "dependencyPackages") (EBinOp "::" (EVar "real") (EVar "seen"))) (EBinOp "++" (EVar "rest") (EFieldAccess (EVar "found") "pkDeps"))))))))))
(DTypeSig false "unsavedFile" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Package") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Gathered"))))))))
(DFunDef false "unsavedFile" ((PVar "seen") (PVar "others") (PVar "own") (PTuple (PVar "real") (PVar "text"))) (EBlock (DoLet false true (PVar "below") (ELam ((PVar "dir")) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (EVar "dir")))) (ELit (LString "/")))) (EVar "real")))) (DoExpr (EMatch (EApp (EVar "below") (EFieldAccess (EVar "own") "pkRoot")) (arm (PCon "Some" (PVar "rest")) ((GBool (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "real")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "seen")))) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "dir")) (EApp (EVar "isSome") (EApp (EVar "below") (EVar "dir"))))) (EVar "others")))))) (EApp (EVar "Some") (ERecordCreate "Gathered" ((fa "gaPath" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "own") "pkRoot"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString "")))) (fa "gaReal" (EVar "real")) (fa "gaPackage" (EVar "own")) (fa "gaLibrary" (EVar "False")) (fa "gaText" (EApp (EVar "Some") (EVar "text"))))))) (arm PWild () (EVar "None"))))))
(DTypeSig false "filesOf" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyCon "Bool") (TyFun (TyCon "Package") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Gathered")))))))))))
(DFunDef false "filesOf" ((PVar "texts") (PVar "seen") (PVar "second") (PVar "whole") (PVar "closed") (PVar "isLibrary") (PVar "pkg")) (EBlock (DoLet false false (PTuple (PVar "paths") (PVar "complete")) (EApp (EApp (EApp (EVar "enumerateWithin") (EVar "walkLimit")) (EVar "closed")) (EFieldAccess (EVar "pkg") "pkRoot"))) (DoExpr (EIf (EApp (EVar "not") (EVar "complete")) (EApp (EApp (EVar "$setRef") (EVar "whole")) (EVar "False")) (ELit LUnit))) (DoLet false false (PVar "found") (EApp (EApp (EVar "map") (ELam ((PVar "path")) (ETuple (EVar "path") (EApp (EVar "canonicalOrSelf") (EVar "path"))))) (EVar "paths"))) (DoLet false false (PVar "top") (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "pkg") "pkRoot"))) (DoLet false true (PVar "isOwn") (ELam ((PTuple (PVar "path") (PVar "real"))) (EBinOp "==" (EApp (EApp (EVar "map") (ELam ((PVar "rest")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "top"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString ""))))) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "pkg") "pkRoot"))) (ELit (LString "/")))) (EVar "path"))) (EApp (EVar "Some") (EVar "real"))))) (DoLet false false (PVar "held") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "path") (PVar "real"))) (EIf (EApp (EVar "isOwn") (ETuple (EVar "path") (EVar "real"))) (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (EVar "path")) (EVar "held")) (ELit LUnit)))) (EVar "found"))) (DoLet false true (PVar "isSecond") (ELam ((PVar "path")) (ELam ((PVar "real")) (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "seen"))) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "path")))) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "held"))))))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "path") (PVar "real"))) (EIf (EApp (EApp (EVar "isSecond") (EVar "path")) (EVar "real")) (EBlock (DoExpr (EIf (EApp (EVar "not") (EVar "isLibrary")) (EApp (EApp (EVar "$setRef") (EVar "second")) (EBinOp "::" (ETuple (EVar "path") (EVar "real")) (EUnOp "!" (EVar "second")))) (ELit LUnit))) (DoExpr (EVar "None"))) (EIf (EBinOp "&&" (EVar "isLibrary") (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "path"))) (EVar "None") (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EApp (EVar "Some") (ERecordCreate "Gathered" ((fa "gaPath" (EVar "path")) (fa "gaReal" (EVar "real")) (fa "gaPackage" (EVar "pkg")) (fa "gaLibrary" (EVar "isLibrary")) (fa "gaText" (EMatch (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "texts")) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "Some") (EVar "text"))) (arm (PCon "None") () (EApp (EVar "toOption") (EApp (EVar "readFile") (EVar "path"))))))))))))))) (EVar "found")))))
(DTypeSig false "digestOfText" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))
(DFunDef false "digestOfText" ((PVar "text")) (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EApp (EApp (EVar "map") (EVar "hashStringHex")) (EVar "text"))))
(DTypeSig false "digestOf" (TyFun (TyCon "String") (TyFun (TyCon "Files") (TyCon "String"))))
(DFunDef false "digestOf" ((PVar "root") (PVar "files")) (EApp (EVar "hashStringHex") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "::" (EApp (EVar "buildFingerprint") (ELit LUnit)) (EBinOp "::" (EVar "root") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "path") (PVar "text"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "hashStringHex") (EVar "text")))) (ELit (LString ""))))) (EFieldAccess (EVar "files") "flManifests")) (EApp (EApp (EVar "map") (ELam ((PVar "f")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "f") "gaPath"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "digestOfText") (EFieldAccess (EVar "f") "gaText")))) (ELit (LString ""))))) (EFieldAccess (EVar "files") "flRows"))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "path") (PVar "real"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EVar "real"))) (ELit (LString ""))))) (EFieldAccess (EVar "files") "flSecond"))) (EFieldAccess (EVar "files") "flReach")))))))
(DTypeSig false "buildSnapshot" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Files") (TyFun (TyCon "Kept") (TyEffect ("IO") None (TyCon "Snapshot"))))))))
(DFunDef false "buildSnapshot" ((PVar "stdlibDir") (PVar "root") (PVar "id") (PVar "files") (PVar "kept")) (EBlock (DoLet false false (PVar "roots") (EIf (EBinOp "==" (EVar "root") (EVar "stdlibDir")) (EListLit (EVar "root")) (EListLit (EVar "root") (EVar "stdlibDir")))) (DoLet false false (PVar "sources") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "byReal") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "packages") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "sites") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "idOf") (EApp (EApp (EVar "canonicalPathIds") (EFieldAccess (EVar "files") "flDeps")) (EVar "roots"))) (DoLet false false (PVar "ids") (EApp (EApp (EVar "map") (ELam ((PVar "f")) (ETuple (EApp (EVar "idOf") (EFieldAccess (EVar "f") "gaPath")) (EVar "f")))) (EFieldAccess (EVar "files") "flRows"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "mid") (PVar "f"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "f") "gaReal")) (EFieldAccess (EVar "f") "gaPath")) (EVar "byReal"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "f") "gaPath")) (EApp (EApp (EVar "placeOf") (EVar "mid")) (EVar "f"))) (EVar "sites"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "f") "gaPath")) (EFieldAccess (EVar "f") "gaPackage")) (EVar "packages"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "f") "gaPath")) (ERecordCreate "Source" ((fa "scPath" (EFieldAccess (EVar "f") "gaPath")) (fa "scModule" (EVar "mid")) (fa "scText" (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EFieldAccess (EVar "f") "gaText"))) (fa "scLibrary" (EFieldAccess (EVar "f") "gaLibrary"))))) (EVar "sources")))))) (EVar "ids"))) (DoLet false false (PVar "unparsed") (EApp (EVar "Ref") (EApp (EApp (EVar "map") (ELam ((PVar "f")) (EFieldAccess (EVar "f") "gaPath"))) (EApp (EApp (EVar "filter") (EVar "unreadable")) (EFieldAccess (EVar "files") "flRows"))))) (DoLet false false (PVar "finder") (ERecordCreate "Finder" ((fa "fdLibrary" (EVar "stdlibDir")) (fa "fdSources" (EVar "sources")) (fa "fdByReal" (EVar "byReal")) (fa "fdFound" (EApp (EVar "hmNew") (ELit LUnit)))))) (DoLet false true (PVar "targetOf") (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "importTarget") (EVar "finder")) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "packages"))) (EVar "path")))) (DoLet false false (PVar "asked") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "holding") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "holds") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "holding")) (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "known") (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "kept") "kpExtras")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "extra")) () (EBinOp "&&" (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "extra") "exSite")))) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "sites"))) (EApp (EApp (EVar "all") (ELam ((PTuple (PVar "spelling") (PVar "was"))) (EBinOp "==" (EApp (EApp (EVar "map") (EVar "targetText")) (EApp (EApp (EApp (EVar "targetOf") (EVar "path")) (EFieldAccess (EVar "extra") "exEntry")) (EVar "spelling"))) (EVar "was")))) (EFieldAccess (EVar "extra") "exAsked")))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "known")) (EVar "holding"))) (DoExpr (EVar "known"))))))) (DoLet false false (PVar "tally") (EApp (EVar "newTally") (ELit LUnit))) (DoLet false false (PVar "isOwn") (ELam ((PVar "path")) (EApp (EApp (EVar "any") (ELam ((PVar "s")) (EApp (EVar "not") (EFieldAccess (EVar "s") "scLibrary")))) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "sources"))))) (DoLet false false (PVar "written") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "lastLines") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "belows") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "noteBelow") (ELam ((PVar "path")) (ELam ((PVar "below")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "below")) (EVar "belows"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EApp (EVar "lastLineFrom") (EVar "below"))) (EVar "lastLines"))))))) (DoLet false false (PVar "exampleSources") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "parse") (ELam ((PVar "path") (PVar "src")) (EBlock (DoLet false false (PTuple (PVar "tokens") (PVar "offsets")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "parseWithPositionsOptPairs") (EVar "src")) (EVar "tokens")) (EVar "offsets")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "unparsed")) (EBinOp "::" (EVar "path") (EUnOp "!" (EVar "unparsed"))))) (DoExpr (EVar "None")))) (arm (PCon "Some" (PTuple (PVar "decls") (PVar "positions"))) () (EBlock (DoExpr (EIf (EApp (EVar "isOwn") (EVar "path")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EApp (EVar "importSpellings") (EVar "decls"))) (EVar "written"))) (DoLet false false (PVar "examples") (EApp (EVar "doctestSources") (EVar "src"))) (DoLet false false (PVar "inExamples") (EApp (EVar "doctestTokens") (EVar "examples"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "examples")) (EVar "exampleSources"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EApp (EVar "linesOfTokens") (EVar "inExamples"))) (EFieldAccess (EVar "tally") "tlExampleLines"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EApp (EApp (EVar "withDoctests") (EVar "inExamples")) (EApp (EApp (EApp (EVar "identifiersAmong") (EVar "src")) (EVar "tokens")) (EVar "offsets")))) (EFieldAccess (EVar "tally") "tlTokens")))) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "noteBelow") (EVar "path")) (EApp (EApp (EApp (EVar "linesBelow") (EVar "src")) (EVar "tokens")) (EVar "offsets")))) (DoLet false false (PVar "entry") (EApp (EApp (EVar "isEntry") (EVar "path")) (EVar "decls"))) (DoLet false false (PVar "lookups") (EApp (EVar "Ref") (EListLit))) (DoLet false true (PVar "keyOf") (ELam ((PVar "spelling")) (EBlock (DoLet false false (PVar "found") (EApp (EApp (EApp (EVar "targetOf") (EVar "path")) (EVar "entry")) (EVar "spelling"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "lookups")) (EBinOp "::" (ETuple (EVar "spelling") (EApp (EApp (EVar "map") (EVar "targetText")) (EVar "found"))) (EUnOp "!" (EVar "lookups"))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scModule"))) (EVar "found")))))) (DoLet false false (PVar "rekeyed") (EApp (EApp (EVar "rekeyImports") (EVar "keyOf")) (EVar "decls"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (ETuple (EVar "entry") (EApp (EVar "reverse") (EUnOp "!" (EVar "lookups"))))) (EVar "asked"))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "rekeyed") (EVar "positions"))))))))))) (DoLet false false (PVar "order") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "kept") "kpWalked")) (EListLit))) (DoExpr (EApp (EVar "buildSymbolIndex") (ERecordCreate "SymbolSources" ((fa "siRead" (ELam ((PVar "path")) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scText"))) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "sources"))))) (fa "siParse" (EVar "parse")) (fa "siExamples" (ELam ((PVar "path")) (EApp (EVar "doctestDecls") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "exampleSources")))))) (fa "siWalked" (ELam ((PVar "whole") (PVar "rows") (PVar "path")) (EBlock (DoExpr (EIf (EVar "whole") (EApp (EApp (EApp (EVar "accountWalked") (EVar "tally")) (EVar "rows")) (EVar "path")) (ELit LUnit))) (DoLet false false (PTuple (PVar "entry") (PVar "lookups")) (EApp (EApp (EVar "optionOr") (ETuple (EVar "False") (EListLit))) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "asked")))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (ERecordCreate "Extra" ((fa "exSite" (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "sites")))) (fa "exEntry" (EVar "entry")) (fa "exAsked" (EVar "lookups")) (fa "exWritten" (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "written"))) (fa "exBelow" (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "belows"))) (fa "exLeft" (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "tally") "tlOwn"))) (fa "exExampleLines" (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "tally") "tlExampleLines"))) (fa "exPack" (EApp (EVar "packFile") (EVar "rows"))) (fa "exDeclared" (EApp (EVar "reverse") (EFieldAccess (EVar "rows") "declared"))) (fa "exImpls" (EFieldAccess (EVar "rows") "impls")) (fa "exModules" (EApp (EVar "hmEntries") (EFieldAccess (EVar "rows") "modules"))) (fa "exAliases" (EApp (EVar "hmEntries") (EFieldAccess (EVar "rows") "aliases"))) (fa "exRenames" (EApp (EVar "hmEntries") (EFieldAccess (EVar "rows") "renames"))) (fa "exExternal" (EApp (EVar "externalUses") (EVar "rows")))))) (EFieldAccess (EVar "kept") "kpExtras"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "kept") "kpWalked")) (EBinOp "::" (EVar "path") (EUnOp "!" (EFieldAccess (EVar "kept") "kpWalked"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "path") (EUnOp "!" (EVar "order")))))))) (fa "siRoots" (EVar "roots")) (fa "siProject" (EApp (EApp (EVar "idsOf") (EVar "False")) (EVar "ids"))) (fa "siLibrary" (EApp (EApp (EVar "idsOf") (EVar "True")) (EVar "ids"))) (fa "siHeld" (ELam ((PVar "path")) (EIf (EApp (EVar "holds") (EVar "path")) (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "kept") "kpIndexed")) (EVar "None")))) (fa "siKeep" (ELam ((PVar "path") (PVar "held")) (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "held")) (EFieldAccess (EVar "kept") "kpIndexed")))) (fa "siReused" (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "kept") "kpExtras")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "extra")) () (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "spellings")) (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "spellings")) (EVar "written")))) (EApp (EVar "toList") (EFieldAccess (EVar "extra") "exWritten")))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "noteBelow") (EVar "path"))) (EApp (EVar "toList") (EFieldAccess (EVar "extra") "exBelow")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "lines")) (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "lines")) (EFieldAccess (EVar "tally") "tlExampleLines")))) (EApp (EVar "toList") (EFieldAccess (EVar "extra") "exExampleLines")))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EVar "fileLeft") (EVar "tally")) (EVar "path"))) (EApp (EVar "toList") (EFieldAccess (EVar "extra") "exLeft")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "path") (EUnOp "!" (EVar "order")))))))))))))) (DoLet false false (PVar "extras") (EApp (EApp (EVar "filterMap") (ELam ((PVar "path")) (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "kept") "kpExtras")))) (EApp (EVar "reverse") (EUnOp "!" (EVar "order"))))) (DoLet false false (PVar "declared") (EApp (EApp (EVar "flatMap") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "exDeclared"))) (EVar "extras"))) (DoExpr (EApp (EApp (EApp (EVar "addUndeclared") (EVar "declared")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "exExternal"))) (EVar "extras"))) (EVar "tally"))) (DoLet false true (PVar "lastLine") (ELam ((PVar "path")) (EApp (EApp (EVar "optionOr") (EVar "identity")) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "lastLines"))))) (DoLet false false (PVar "symbols") (EApp (EApp (EApp (EVar "symbolsOf") (EVar "sources")) (EVar "lastLine")) (EVar "declared"))) (DoLet false false (PVar "imports") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "aliases") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "renames") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "e")) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "mid") (PVar "uses"))) (EApp (EApp (EApp (EVar "hmSet") (EVar "mid")) (EVar "uses")) (EVar "imports")))) (EFieldAccess (EVar "e") "exModules"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "key") (PVar "target"))) (EApp (EApp (EApp (EVar "hmSet") (EVar "key")) (EVar "target")) (EVar "aliases")))) (EFieldAccess (EVar "e") "exAliases"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "key") (PVar "spellings"))) (EApp (EApp (EApp (EVar "hmSet") (EVar "key")) (EBinOp "++" (EVar "spellings") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "key")) (EVar "renames"))))) (EVar "renames")))) (EFieldAccess (EVar "e") "exRenames")))))) (EVar "extras"))) (DoExpr (ERecordCreate "Snapshot" ((fa "snId" (EVar "id")) (fa "snRoot" (EVar "root")) (fa "snIndex" (EApp (EVar "assemble") (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "exPack"))) (EVar "extras")))) (fa "snImpls" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "held") (PVar "e")) (EBinOp "++" (EFieldAccess (EVar "e") "exImpls") (EVar "held")))) (EListLit)) (EVar "extras"))) (fa "snImports" (EVar "imports")) (fa "snSources" (EVar "sources")) (fa "snByReal" (EVar "byReal")) (fa "snSymbols" (EApp (EVar "arrayFromList") (EVar "symbols"))) (fa "snByKey" (EApp (EVar "groupSymbols") (EVar "symbols"))) (fa "snUnparsed" (EApp (EVar "sort") (EUnOp "!" (EVar "unparsed")))) (fa "snOthers" (EFieldAccess (EVar "files") "flOthers")) (fa "snDependents" (EFieldAccess (EVar "files") "flDependents")) (fa "snAliases" (EVar "aliases")) (fa "snRenames" (EVar "renames")) (fa "snLeft" (EFieldAccess (EVar "tally") "tlLeft")) (fa "snExampleLeft" (EFieldAccess (EVar "tally") "tlExampleLeft")) (fa "snWhole" (EFieldAccess (EVar "files") "flWhole")) (fa "snFiles" (EVar "files")) (fa "snWritten" (EVar "written")) (fa "snChecks" (EApp (EVar "hmNew") (ELit LUnit))) (fa "snReaders" (EApp (EVar "hmNew") (ELit LUnit))) (fa "snLines" (EApp (EVar "Ref") (EVar "None"))) (fa "snHeads" (EApp (EVar "Ref") (EVar "None"))) (fa "snTokens" (EApp (EVar "Ref") (EVar "None"))) (fa "snChars" (EApp (EVar "Ref") (EVar "None"))) (fa "snKept" (EVar "kept")))))))
(DData Private "Tally" () ((variant "Tally" (ConNamed (field "tlFiles" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "tlTokens" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Tok")))) (field "tlLeft" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Site")))) (field "tlOwn" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Tok")))) (field "tlExampleLines" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyCon "Unit")))) (field "tlExampleLeft" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Site"))))))) ())
(DTypeSig false "newTally" (TyFun (TyCon "Unit") (TyCon "Tally")))
(DFunDef false "newTally" ((PLit LUnit)) (ERecordCreate "Tally" ((fa "tlFiles" (EApp (EVar "hmNew") (ELit LUnit))) (fa "tlTokens" (EApp (EVar "hmNew") (ELit LUnit))) (fa "tlLeft" (EApp (EVar "hmNew") (ELit LUnit))) (fa "tlOwn" (EApp (EVar "hmNew") (ELit LUnit))) (fa "tlExampleLines" (EApp (EVar "hmNew") (ELit LUnit))) (fa "tlExampleLeft" (EApp (EVar "hmNew") (ELit LUnit))))))
(DTypeSig false "accountWalked" (TyFun (TyCon "Tally") (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "accountWalked" ((PVar "tally") (PVar "rows") (PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "tally") "tlTokens")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "toks")) () (EBlock (DoExpr (EApp (EApp (EVar "hmRemove") (EVar "path")) (EFieldAccess (EVar "tally") "tlTokens"))) (DoLet false false (PVar "members") (EApp (EApp (EVar "filter") (ELam ((PVar "d")) (EApp (EVar "not") (EFieldAccess (EVar "d") "dcExact")))) (EFieldAccess (EVar "rows") "declared"))) (DoLet false false (PVar "accounts") (EApp (EVar "newAccounts") (ELit LUnit))) (DoLet false false (PVar "left") (EApp (EApp (EApp (EApp (EApp (EVar "accountFile") (EVar "accounts")) (EVar "rows")) (EVar "path")) (EVar "toks")) (EVar "members"))) (DoExpr (EApp (EApp (EVar "applyMoves") (EVar "accounts")) (EVar "rows"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "left")) (EFieldAccess (EVar "tally") "tlOwn"))) (DoExpr (EApp (EApp (EApp (EVar "fileLeft") (EVar "tally")) (EVar "path")) (EVar "left")))))))
(DTypeSig false "fileLeft" (TyFun (TyCon "Tally") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyCon "Unit")))))
(DFunDef false "fileLeft" ((PVar "tally") (PVar "path") (PVar "left")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (ELit LUnit)) (EFieldAccess (EVar "tally") "tlFiles"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "fileSite") (EVar "tally")) (EFieldAccess (EVar "t") "tkText")) (EApp (EApp (EVar "Site") (EVar "path")) (EFieldAccess (EVar "t") "tkLoc"))))) (EVar "left")))))
(DTypeSig false "fileSite" (TyFun (TyCon "Tally") (TyFun (TyCon "String") (TyFun (TyCon "Site") (TyCon "Unit")))))
(DFunDef false "fileSite" ((PVar "tally") (PVar "name") (PAs "site" (PCon "Site" (PVar "path") (PVar "loc")))) (EBlock (DoLet false false (PVar "onExample") (EApp (EApp (EVar "any") (ELam ((PVar "lines")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EApp (EVar "locLine") (EVar "loc"))) (EVar "lines"))))) (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "tally") "tlExampleLines")))) (DoLet false false (PVar "table") (EIf (EVar "onExample") (EFieldAccess (EVar "tally") "tlExampleLeft") (EFieldAccess (EVar "tally") "tlLeft"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "name")) (EBinOp "::" (EVar "site") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "name")) (EVar "table"))))) (EVar "table")))))
(DTypeSig false "linesOfTokens" (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "linesOfTokens" ((PVar "tokens")) (EBlock (DoLet false false (PVar "lines") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "locLine") (EFieldAccess (EVar "t") "tkLoc"))) (ELit LUnit)) (EVar "lines")))) (EVar "tokens"))) (DoExpr (EVar "lines"))))
(DTypeSig false "externalUses" (TyFun (TyCon "RefIndex") (TyApp (TyCon "List") (TyCon "ExternalUse"))))
(DFunDef false "externalUses" ((PVar "rows")) (EBlock (DoLet false true (PVar "external") (ELam ((PVar "key")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\t"))) (EVar "key")) (arm (PList (PLit (LString "?ext")) (PVar "ns") (PVar "name")) () (EApp (EVar "Some") (ETuple (EVar "ns") (EVar "name")))) (arm PWild () (EVar "None"))))) (DoLet false true (PVar "use") (ELam ((PVar "path")) (ELam ((PVar "loc")) (ELam ((PTuple (PVar "ns") (PVar "name"))) (ERecordCreate "ExternalUse" ((fa "xuNs" (EVar "ns")) (fa "xuName" (EVar "name")) (fa "xuPath" (EVar "path")) (fa "xuLoc" (EVar "loc")))))))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "key") (PVar "uses"))) (EMatch (EApp (EVar "external") (EVar "key")) (arm (PCon "Some" (PVar "named")) () (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "path") (PVar "loc"))) (EApp (EApp (EApp (EVar "use") (EVar "path")) (EVar "loc")) (EVar "named")))) (EUnOp "!" (EVar "uses")))) (arm (PCon "None") () (EListLit))))) (EApp (EVar "hmEntries") (EFieldAccess (EVar "rows") "refs"))) (EApp (EApp (EVar "flatMap") (ELam ((PTuple PWild (PVar "uses"))) (EApp (EApp (EVar "filterMap") (ELam ((PVar "u")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "use") (EFieldAccess (EVar "u") "luUri")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EFieldAccess (EVar "u") "luFirst")) (ELit (LInt 0))) (EFieldAccess (EVar "u") "luLast")) (ELit (LInt 0))))) (EApp (EVar "external") (EFieldAccess (EVar "u") "luKey"))))) (EUnOp "!" (EVar "uses"))))) (EApp (EVar "hmEntries") (EFieldAccess (EVar "rows") "looseIn")))))))
(DTypeSig false "addUndeclared" (TyFun (TyApp (TyCon "List") (TyCon "Declared")) (TyFun (TyApp (TyCon "List") (TyCon "ExternalUse")) (TyFun (TyCon "Tally") (TyCon "Unit")))))
(DFunDef false "addUndeclared" ((PVar "declared") (PVar "external") (PVar "tally")) (EBlock (DoLet false false (PVar "fields") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "d")) (EIf (EBinOp "==" (EFieldAccess (EVar "d") "dcNs") (EVar "nsField")) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "d") "dcName")) (ELit LUnit)) (EVar "fields")) (ELit LUnit)))) (EVar "declared"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "use")) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "isBuiltinName") (EFieldAccess (EVar "use") "xuNs")) (EFieldAccess (EVar "use") "xuName"))) (EApp (EVar "not") (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "use") "xuNs") (EVar "nsField")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "use") "xuName")) (EVar "fields")))))) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "use") "xuPath")) (EFieldAccess (EVar "tally") "tlFiles")))) (EApp (EApp (EApp (EVar "fileSite") (EVar "tally")) (EFieldAccess (EVar "use") "xuName")) (EApp (EApp (EVar "Site") (EFieldAccess (EVar "use") "xuPath")) (EFieldAccess (EVar "use") "xuLoc"))) (ELit LUnit)))) (EVar "external")))))
(DTypeSig false "unreadable" (TyFun (TyCon "Gathered") (TyCon "Bool")))
(DFunDef false "unreadable" ((PVar "f")) (EApp (EVar "isNone") (EFieldAccess (EVar "f") "gaText")))
(DTypeSig false "idsOf" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Gathered"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "idsOf" ((PVar "isLibrary") (PVar "ids")) (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "mid") (PVar "f"))) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "f") "gaLibrary") (EVar "isLibrary")) (EApp (EVar "isSome") (EFieldAccess (EVar "f") "gaText"))) (EApp (EVar "Some") (ETuple (EVar "mid") (EFieldAccess (EVar "f") "gaPath"))) (EVar "None")))) (EVar "ids")))
(DData Private "Finder" () ((variant "Finder" (ConNamed (field "fdLibrary" (TyCon "String")) (field "fdSources" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Source"))) (field "fdByReal" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "fdFound" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Source"))))))) ())
(DTypeSig false "importTarget" (TyFun (TyCon "Finder") (TyFun (TyApp (TyCon "Option") (TyCon "Package")) (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Source")))))))))
(DFunDef false "importTarget" ((PVar "finder") (PVar "pkg") (PVar "path") (PVar "entry") (PVar "spelling")) (EBlock (DoLet false false (PVar "home") (EApp (EVar "dirOf") (EVar "path"))) (DoLet false false (PTuple (PVar "root") (PVar "deps")) (EMatch (EVar "pkg") (arm (PCon "Some" (PVar "p")) () (ETuple (EFieldAccess (EVar "p") "pkRoot") (EFieldAccess (EVar "p") "pkDeps"))) (arm (PCon "None") () (ETuple (EVar "home") (EListLit))))) (DoLet false false (PVar "search") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "entry")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EApp (EVar "isSome") (EVar "pkg"))))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "home"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "spelling"))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "hmGet") (EVar "search")) (EFieldAccess (EVar "finder") "fdFound")) (arm (PCon "Some" (PVar "found")) () (EVar "found")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "roots") (EIf (EVar "entry") (EListLit (EVar "home") (EVar "root") (EFieldAccess (EVar "finder") "fdLibrary")) (EListLit (EVar "root") (EFieldAccess (EVar "finder") "fdLibrary") (EVar "home")))) (DoLet false false (PVar "found") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "moduleFileOf") (EVar "deps")) (EVar "roots")) (EVar "spelling"))) (ELam ((PVar "file")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "hmGet") (EApp (EVar "canonicalOrSelf") (EVar "file"))) (EFieldAccess (EVar "finder") "fdByReal"))) (ELam ((PVar "known")) (EApp (EApp (EVar "hmGet") (EVar "known")) (EFieldAccess (EVar "finder") "fdSources"))))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "search")) (EVar "found")) (EFieldAccess (EVar "finder") "fdFound"))) (DoExpr (EVar "found"))))))))
(DTypeSig false "targetText" (TyFun (TyCon "Source") (TyCon "String")))
(DFunDef false "targetText" ((PVar "source")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "source") "scModule"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "source") "scPath"))) (ELit (LString ""))))
(DTypeSig false "isEntry" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool"))))
(DFunDef false "isEntry" ((PVar "path") (PVar "decls")) (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "path")) (EApp (EApp (EVar "any") (EVar "declaresMain")) (EVar "decls"))))
(DTypeSig false "declaresMain" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "declaresMain" ((PCon "DFunDef" PWild (PLit (LString "main")) PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "declaresMain" ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "declaresMain") (EVar "inner")))
(DFunDef false "declaresMain" (PWild) (EVar "False"))
(DTypeSig false "symbolsOf" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Source")) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "Declared")) (TyApp (TyCon "List") (TyCon "Symbol"))))))
(DFunDef false "symbolsOf" ((PVar "sources") (PVar "lastLine") (PVar "declared")) (EBlock (DoLet false false (PVar "groups") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "order") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EApp (EApp (EVar "addDeclared") (EVar "sources")) (EVar "lastLine")) (EVar "groups")) (EVar "order"))) (EVar "declared"))) (DoLet false false (PVar "found") (EApp (EApp (EVar "filterMap") (ELam ((PVar "group")) (EApp (EApp (EVar "hmGet") (EVar "group")) (EVar "groups")))) (EUnOp "!" (EVar "order")))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "i") (PVar "s"))) (ERecordUpdate (EVar "s") ((fa "syOrdinal" (EVar "i")))))) (EApp (EVar "indexed") (EApp (EApp (EVar "sortOn") (ELam ((PVar "s")) (EBlock (DoLet false false (PCon "Site" (PVar "path") (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) (EFieldAccess (EVar "s") "sySite")) (DoExpr (ETuple (EApp (EVar "projectFirst") (EFieldAccess (EVar "s") "syLibrary")) (EVar "path") (EVar "line") (EVar "col") (EFieldAccess (EVar "s") "syName")))))) (EVar "found")))))))
(DTypeSig false "projectFirst" (TyFun (TyCon "Bool") (TyCon "Int")))
(DFunDef false "projectFirst" ((PVar "isLibrary")) (EIf (EVar "isLibrary") (ELit (LInt 1)) (ELit (LInt 0))))
(DTypeSig false "addDeclared" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Source")) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Int"))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Symbol")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Declared") (TyCon "Unit")))))))
(DFunDef false "addDeclared" ((PVar "sources") (PVar "lastLine") (PVar "groups") (PVar "order") (PVar "d")) (EBlock (DoLet false false (PVar "end") (EApp (EApp (EVar "lastLine") (EFieldAccess (EVar "d") "dcUri")) (EFieldAccess (EVar "d") "dcLast"))) (DoLet false false (PVar "group") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "dcKey"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EFieldAccess (EVar "d") "dcOwner")))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "hmGet") (EVar "group")) (EVar "groups")) (arm (PCon "Some" (PVar "s")) () (EBlock (DoLet false false (PCon "Site" (PVar "path") PWild) (EFieldAccess (EVar "s") "sySite")) (DoLet false false (PVar "rows") (EIf (EBinOp "==" (EVar "path") (EFieldAccess (EVar "d") "dcUri")) (EBinOp "::" (ETuple (EFieldAccess (EVar "d") "dcFirst") (EVar "end")) (EFieldAccess (EVar "s") "syRows")) (EFieldAccess (EVar "s") "syRows"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "group")) (ERecordUpdate (EVar "s") ((fa "syPublic" (EBinOp "||" (EFieldAccess (EVar "s") "syPublic") (EFieldAccess (EVar "d") "dcPublic"))) (fa "syRows" (EVar "rows"))))) (EVar "groups"))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "group") (EUnOp "!" (EVar "order"))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "group")) (ERecordCreate "Symbol" ((fa "syOrdinal" (ELit (LInt 0))) (fa "syKey" (EFieldAccess (EVar "d") "dcKey")) (fa "syKind" (EApp (EVar "kindOf") (EVar "d"))) (fa "syName" (EFieldAccess (EVar "d") "dcName")) (fa "syModule" (EFieldAccess (EVar "d") "dcModule")) (fa "syOwner" (EFieldAccess (EVar "d") "dcOwner")) (fa "sySite" (EApp (EApp (EVar "Site") (EFieldAccess (EVar "d") "dcUri")) (EFieldAccess (EVar "d") "dcLoc"))) (fa "syExact" (EFieldAccess (EVar "d") "dcExact")) (fa "syPublic" (EFieldAccess (EVar "d") "dcPublic")) (fa "syLibrary" (EApp (EApp (EApp (EVar "option") (EVar "False")) (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scLibrary"))) (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "d") "dcUri")) (EVar "sources")))) (fa "syFirst" (EFieldAccess (EVar "d") "dcFirst")) (fa "syLast" (EVar "end")) (fa "syRows" (EListLit (ETuple (EFieldAccess (EVar "d") "dcFirst") (EVar "end"))))))) (EVar "groups")))))))))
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
(DTypeSig true "pathInSnapshot" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "pathInSnapshot" ((PVar "snap") (PVar "file")) (EApp (EApp (EVar "hmGet") (EApp (EVar "canonicalOrSelf") (EVar "file"))) (EFieldAccess (EVar "snap") "snByReal")))
(DTypeSig true "allSymbols" (TyFun (TyCon "Snapshot") (TyApp (TyCon "List") (TyCon "Symbol"))))
(DFunDef false "allSymbols" ((PVar "snap")) (EApp (EVar "toList") (EFieldAccess (EVar "snap") "snSymbols")))
(DTypeSig true "packedIndexOf" (TyFun (TyCon "Snapshot") (TyCon "PackedIndex")))
(DFunDef false "packedIndexOf" ((PVar "snap")) (EFieldAccess (EVar "snap") "snIndex"))
(DTypeSig true "implSites" (TyFun (TyCon "Snapshot") (TyApp (TyCon "List") (TyCon "ImplSite"))))
(DFunDef false "implSites" ((PVar "snap")) (EFieldAccess (EVar "snap") "snImpls"))
(DTypeSig true "projectSources" (TyFun (TyCon "Snapshot") (TyApp (TyCon "List") (TyCon "Source"))))
(DFunDef false "projectSources" ((PVar "snap")) (EApp (EApp (EVar "sortOn") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scPath"))) (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EApp (EVar "not") (EFieldAccess (EVar "s") "scLibrary")))) (EApp (EVar "hmValues") (EFieldAccess (EVar "snap") "snSources")))))
(DTypeSig true "importsByModule" (TyFun (TyCon "Snapshot") (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "importsByModule" ((PVar "snap")) (EFieldAccess (EVar "snap") "snImports"))
(DTypeSig true "moduleSource" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Source"))))))
(DFunDef false "moduleSource" ((PVar "snap") (PVar "path") (PVar "spelling")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "snap") "snSources"))) (ELam ((PVar "importer")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "importer") "scModule")) (EFieldAccess (EVar "snap") "snImports"))) (ELam ((PVar "imported")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "find") (ELam ((PVar "m")) (EBinOp "||" (EBinOp "==" (EVar "m") (EVar "spelling")) (EApp (EApp (EVar "endsWith") (EBinOp "++" (EBinOp "++" (ELit (LString ".")) (EApp (EVar "$core.display") (EVar "spelling"))) (ELit (LString "")))) (EVar "m"))))) (EBinOp "++" (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "spelling")))) (EVar "imported")) (EVar "imported")))) (ELam ((PVar "mid")) (EApp (EApp (EVar "find") (ELam ((PVar "s")) (EBinOp "==" (EFieldAccess (EVar "s") "scModule") (EVar "mid")))) (EApp (EVar "hmValues") (EFieldAccess (EVar "snap") "snSources"))))))))))
(DTypeSig true "sourceText" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "sourceText" ((PVar "snap") (PVar "path")) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scText"))) (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "snap") "snSources"))))
(DTypeSig true "handleOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyCon "String"))))
(DFunDef false "handleOf" ((PVar "snap") (PVar "s")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "snap") "snId"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "s") "syOrdinal")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString ""))))
(DData Public "HandleError" () ((variant "MalformedHandle" (ConPos)) (variant "StaleHandle" (ConPos (TyCon "String")))) ())
(DTypeSig true "resolveHandle" (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "HandleError")) (TyTuple (TyCon "Snapshot") (TyCon "Symbol"))))))))
(DFunDef false "resolveHandle" ((PVar "session") (PVar "stdlibDir") (PVar "handle")) (EMatch (EApp (EApp (EVar "split") (ELit (LString ":"))) (EVar "handle")) (arm (PCons (PVar "id") (PCons (PVar "place") (PVar "name"))) () (EMatch (EApp (EVar "stringToInt") (EVar "place")) (arm (PCon "None") () (EApp (EVar "Err") (EVar "MalformedHandle"))) (arm (PCon "Some" (PVar "i")) () (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "s")) (EBinOp "==" (EFieldAccess (EVar "s") "snId") (EVar "id")))) (EUnOp "!" (EVar "session"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "StaleHandle") (EApp (EApp (EVar "join") (ELit (LString ":"))) (EVar "name"))))) (arm (PCon "Some" (PVar "held")) () (EBlock (DoLet false false (PVar "now") (EApp (EApp (EApp (EVar "snapshotOf") (EVar "session")) (EVar "stdlibDir")) (EFieldAccess (EVar "held") "snRoot"))) (DoExpr (EIf (EBinOp "/=" (EFieldAccess (EVar "now") "snId") (EVar "id")) (EApp (EVar "Err") (EApp (EVar "StaleHandle") (EApp (EApp (EVar "join") (ELit (LString ":"))) (EVar "name")))) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EFieldAccess (EVar "now") "snSymbols")))) (EApp (EVar "Err") (EVar "MalformedHandle")) (EBlock (DoLet false false (PVar "symbol") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "now") "snSymbols"))) (DoExpr (EIf (EBinOp "==" (EFieldAccess (EVar "symbol") "syName") (EApp (EApp (EVar "join") (ELit (LString ":"))) (EVar "name"))) (EApp (EVar "Ok") (ETuple (EVar "now") (EVar "symbol"))) (EApp (EVar "Err") (EVar "MalformedHandle")))))))))))))) (arm PWild () (EApp (EVar "Err") (EVar "MalformedHandle")))))
(DTypeSig false "tokensOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Tok")))))
(DFunDef false "tokensOf" ((PVar "snap")) (EApp (EApp (EApp (EVar "recall") (EVar "snap")) (EFieldAccess (EVar "snap") "snTokens")) (EVar "codeTokens")))
(DTypeSig true "linesOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyApp (TyCon "Array") (TyCon "String")))))
(DFunDef false "linesOf" ((PVar "snap")) (EApp (EApp (EApp (EVar "recall") (EVar "snap")) (EFieldAccess (EVar "snap") "snLines")) (EBinOp ">>" (EVar "textLines") (EVar "arrayFromList"))))
(DTypeSig true "lineAt" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Site") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "lineAt" ((PVar "snap") (PCon "Site" (PVar "path") (PVar "loc"))) (EApp (EApp (EVar "arrayAt") (EBinOp "-" (EApp (EVar "locLine") (EVar "loc")) (ELit (LInt 1)))) (EApp (EApp (EVar "linesOf") (EVar "snap")) (EVar "path"))))
(DTypeSig true "tokenAt" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Tok")))))))
(DFunDef false "tokenAt" ((PVar "src") (PVar "tokens") (PVar "line") (PVar "col")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "utf16PositionToOffset") (EApp (EVar "indexSource") (EVar "src"))) (EVar "line")) (EVar "col"))) (ELam ((PVar "offset")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToSourcePosition") (EApp (EVar "indexSource") (EVar "src"))) (EVar "offset"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "l") (PVar "c")) () (EApp (EApp (EVar "find") (ELam ((PVar "t")) (EBlock (DoLet false false (PCon "Loc" PWild (PVar "sl") (PVar "sc") PWild (PVar "ec")) (EFieldAccess (EVar "t") "tkLoc")) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "sl") (EVar "l")) (EBinOp "<=" (EVar "sc") (EVar "c"))) (EBinOp "<=" (EVar "c") (EVar "ec"))))))) (EVar "tokens")))))))))
(DTypeSig true "tokensOnLine" (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Tok")))))
(DFunDef false "tokensOnLine" ((PVar "tokens") (PVar "line")) (EApp (EApp (EVar "filter") (ELam ((PVar "t")) (EBinOp "==" (EApp (EVar "locLine") (EFieldAccess (EVar "t") "tkLoc")) (EBinOp "+" (EVar "line") (ELit (LInt 1)))))) (EVar "tokens")))
(DTypeSig false "locCol" (TyFun (TyCon "Loc") (TyCon "Int")))
(DFunDef false "locCol" ((PCon "Loc" PWild PWild (PVar "c") PWild PWild)) (EVar "c"))
(DData Public "Target" () ((variant "OfSymbol" (ConPos (TyCon "Symbol"))) (variant "OfLocal" (ConPos (TyCon "String") (TyCon "String")))) ())
(DData Public "Answer" () ((variant "Names" (ConPos (TyCon "Target"))) (variant "OneOf" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "Target")))) (variant "Unbound" (ConPos (TyCon "String"))) (variant "NoName" (ConPos))) ())
(DTypeSig true "targetAt" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyCon "Tok") (TyCon "Answer"))))))
(DFunDef false "targetAt" ((PVar "snap") (PVar "path") PWild (PVar "tok")) (EMatch (ETuple (EApp (EApp (EApp (EVar "bindersAtToken") (EFieldAccess (EVar "snap") "snIndex")) (EVar "path")) (EFieldAccess (EVar "tok") "tkLoc")) (EApp (EApp (EApp (EVar "looseKeysAt") (EVar "snap")) (EVar "path")) (EVar "tok"))) (arm (PTuple (PList) (PList)) () (EVar "NoName")) (arm (PTuple (PList) (PVar "loose")) () (EBlock (DoLet false false (PVar "targets") (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "targetsOfKey") (EVar "snap")) (EVar "path")) (EVar "tok"))) (EVar "loose"))) (DoLet false false (PVar "many") (EBinOp "++" (EBinOp "++" (ELit (LString "a declaration uses `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "tok") "tkText"))) (ELit (LString "` for each of these, and which is meant here is not known")))) (DoExpr (EMatch (ETuple (EVar "loose") (EVar "targets")) (arm (PTuple (PList PWild) PWild) () (EApp (EApp (EApp (EVar "answerOf") (EVar "tok")) (EVar "many")) (EVar "targets"))) (arm (PTuple PWild (PList)) () (EVar "NoName")) (arm PWild () (EApp (EApp (EVar "OneOf") (EVar "many")) (EVar "targets"))))))) (arm (PTuple (PVar "keys") PWild) () (EApp (EApp (EApp (EVar "answerOf") (EVar "tok")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "tok") "tkText"))) (ELit (LString "` is bound by more than one import")))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "targetsOfKey") (EVar "snap")) (EVar "path")) (EVar "tok"))) (EVar "keys"))))))
(DTypeSig true "leftOver" (TyFun (TyCon "Snapshot") (TyApp (TyCon "List") (TyCon "Site"))))
(DFunDef false "leftOver" ((PVar "snap")) (EApp (EVar "ordered") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EApp (EVar "hmEntries") (EFieldAccess (EVar "snap") "snLeft")))))
(DTypeSig true "unknownInExamples" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Loc"))))))
(DFunDef false "unknownInExamples" ((PVar "snap") (PVar "path") (PVar "name")) (EApp (EApp (EVar "filterMap") (ELam ((PCon "Site" (PVar "at") (PVar "loc"))) (EIf (EBinOp "==" (EVar "at") (EVar "path")) (EApp (EVar "Some") (EVar "loc")) (EVar "None")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "name")) (EFieldAccess (EVar "snap") "snExampleLeft")))))
(DTypeSig true "isUnaccounted" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Tok") (TyCon "Bool")))))
(DFunDef false "isUnaccounted" ((PVar "snap") (PVar "path") (PVar "tok")) (EApp (EApp (EVar "any") (ELam ((PCon "Site" (PVar "at") (PVar "loc"))) (EBinOp "&&" (EBinOp "==" (EVar "at") (EVar "path")) (EBinOp "==" (EApp (EVar "placeKey") (EVar "loc")) (EApp (EVar "placeKey") (EFieldAccess (EVar "tok") "tkLoc")))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "tok") "tkText")) (EFieldAccess (EVar "snap") "snLeft")))))
(DTypeSig false "answerOf" (TyFun (TyCon "Tok") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyCon "Answer")))))
(DFunDef false "answerOf" ((PVar "tok") PWild (PList)) (EApp (EVar "Unbound") (EFieldAccess (EVar "tok") "tkText")))
(DFunDef false "answerOf" ((PVar "tok") PWild (PVar "ts")) (EIf (EBinOp "&&" (EApp (EApp (EVar "all") (EVar "isField")) (EVar "ts")) (EApp (EVar "readsRef") (EVar "tok"))) (EApp (EApp (EVar "OneOf") (EBinOp "++" (EBinOp "++" (ELit (LString "`.")) (EApp (EVar "$core.display") (EVar "refField"))) (ELit (LString "` reads a `Ref`, or a record's field of that name; the type of what is before it decides")))) (EVar "ts")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "answerOf" (PWild PWild (PList (PVar "t"))) (EApp (EVar "Names") (EVar "t")))
(DFunDef false "answerOf" ((PRec "Tok" ((rf "tkText" (PVar "name"))) true) (PVar "why") (PVar "ts")) (EApp (EApp (EVar "OneOf") (EIf (EApp (EApp (EVar "all") (EVar "isField")) (EVar "ts")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a record field, which is chosen by the record's type; these are the fields of that name this file can reach"))) (EVar "why"))) (EVar "ts")))
(DTypeSig false "readsRef" (TyFun (TyCon "Tok") (TyCon "Bool")))
(DFunDef false "readsRef" ((PVar "tok")) (EBinOp "&&" (EFieldAccess (EVar "tok") "tkAfterDot") (EBinOp "==" (EFieldAccess (EVar "tok") "tkText") (EVar "refField"))))
(DTypeSig true "isField" (TyFun (TyCon "Target") (TyCon "Bool")))
(DFunDef false "isField" ((PCon "OfSymbol" (PVar "s"))) (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindField")))
(DFunDef false "isField" ((PCon "OfLocal" PWild PWild)) (EVar "False"))
(DTypeSig false "targetsOfKey" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Tok") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Target")))))))
(DFunDef false "targetsOfKey" ((PVar "snap") (PVar "path") (PVar "tok") (PVar "key")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\t"))) (EVar "key")) (arm (PList PWild (PLit (LString "local")) (PVar "name") PWild) () (EListLit (EApp (EApp (EVar "OfLocal") (EVar "key")) (EVar "name")))) (arm (PList PWild (PVar "ns") (PVar "name")) () (EIf (EBinOp "==" (EVar "ns") (EVar "nsField")) (EApp (EApp (EVar "map") (EVar "OfSymbol")) (EApp (EApp (EApp (EApp (EVar "fieldsAt") (EVar "snap")) (EVar "path")) (EVar "tok")) (EVar "name"))) (EApp (EApp (EVar "map") (EVar "OfSymbol")) (EApp (EApp (EVar "symbolsOfKey") (EVar "snap")) (EVar "key"))))) (arm PWild () (EListLit))))
(DTypeSig false "fieldsAt" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Tok") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Symbol")))))))
(DFunDef false "fieldsAt" ((PVar "snap") (PVar "path") (PVar "tok") (PVar "name")) (EBlock (DoLet false false (PVar "reached") (EApp (EApp (EVar "modulesReached") (EVar "snap")) (EVar "path"))) (DoLet false false (PVar "known") (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EApp (EApp (EVar "symbolsOfKey") (EVar "snap")) (EApp (EApp (EApp (EVar "mkKey") (EVar "m")) (EVar "nsField")) (EVar "name"))))) (EVar "reached"))) (DoExpr (EMatch (EApp (EApp (EVar "filter") (EApp (EApp (EVar "declares") (EVar "path")) (EApp (EVar "locLine") (EFieldAccess (EVar "tok") "tkLoc")))) (EVar "known")) (arm (PList) () (EMatch (EApp (EApp (EVar "filter") (EApp (EApp (EApp (EVar "fieldOfHead") (EVar "snap")) (EVar "path")) (EFieldAccess (EVar "tok") "tkLoc"))) (EVar "known")) (arm (PList) () (EVar "known")) (arm (PVar "headed") () (EVar "headed")))) (arm (PVar "own") () (EVar "own"))))))
(DTypeSig true "punnedFields" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Tok") (TyApp (TyCon "List") (TyCon "Symbol"))))))
(DFunDef false "punnedFields" ((PVar "snap") (PVar "path") (PVar "tok")) (EIf (EFieldAccess (EVar "tok") "tkBraced") (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "modulesReached") (EVar "snap")) (EVar "path")) (EApp (EVar "flatMap") (ELam ((PVar "m")) (EApp (EApp (EVar "symbolsOfKey") (EVar "snap")) (EApp (EApp (EApp (EVar "mkKey") (EVar "m")) (EVar "nsField")) (EFieldAccess (EVar "tok") "tkText")))))) (EApp (EVar "filter") (EApp (EApp (EApp (EVar "fieldOfHead") (EVar "snap")) (EVar "path")) (EFieldAccess (EVar "tok") "tkLoc")))) (EListLit)))
(DTypeSig false "fieldOfHead" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Symbol") (TyCon "Bool"))))))
(DFunDef false "fieldOfHead" ((PVar "snap") (PVar "path") (PVar "loc") (PVar "s")) (EApp (EApp (EVar "any") (EApp (EVar "declaredWith") (EVar "s"))) (EApp (EApp (EApp (EVar "headSymbols") (EVar "snap")) (EVar "path")) (EVar "loc"))))
(DTypeSig false "headSymbols" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "Symbol"))))))
(DFunDef false "headSymbols" ((PVar "snap") (PVar "path") (PVar "loc")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "hmGet") (EApp (EVar "placeKey") (EVar "loc"))) (EApp (EApp (EVar "headsOf") (EVar "snap")) (EVar "path")))) (ELam ((PVar "tok")) (EIf (EApp (EVar "isUpperName") (EFieldAccess (EVar "tok") "tkText")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "symbolsAt") (EVar "snap")) (EVar "path")) (EVar "tok"))) (EVar "None"))))))
(DTypeSig false "symbolsAt" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Tok") (TyApp (TyCon "List") (TyCon "Symbol"))))))
(DFunDef false "symbolsAt" ((PVar "snap") (PVar "path") (PVar "tok")) (EBlock (DoLet false false (PVar "targets") (EMatch (EApp (EApp (EApp (EApp (EVar "targetAt") (EVar "snap")) (EVar "path")) (EListLit)) (EVar "tok")) (arm (PCon "Names" (PVar "t")) () (EListLit (EVar "t"))) (arm (PCon "OneOf" PWild (PVar "ts")) () (EVar "ts")) (arm PWild () (EListLit)))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PCon "OfSymbol" (PVar "s")) () (EApp (EVar "Some") (EVar "s"))) (arm (PCon "OfLocal" PWild PWild) () (EVar "None"))))) (EVar "targets")))))
(DTypeSig true "recordRead" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Tok") (TyApp (TyCon "Option") (TyCon "Tok"))))))
(DFunDef false "recordRead" ((PVar "snap") (PVar "path") (PVar "tok")) (EIf (EFieldAccess (EVar "tok") "tkAfterDot") (EBlock (DoLet false false (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild) (EFieldAccess (EVar "tok") "tkLoc")) (DoExpr (EApp (EApp (EVar "find") (ELam ((PVar "t")) (EMatch (EFieldAccess (EVar "t") "tkLoc") (arm (PCon "Loc" PWild PWild PWild (PVar "endLine") (PVar "endCol")) () (EBinOp "&&" (EBinOp "==" (EVar "endLine") (EVar "line")) (EBinOp "==" (EVar "endCol") (EBinOp "-" (EVar "col") (ELit (LInt 1))))))))) (EApp (EApp (EVar "tokensOf") (EVar "snap")) (EVar "path"))))) (EApp (EApp (EVar "hmGet") (EApp (EVar "placeKey") (EFieldAccess (EVar "tok") "tkLoc"))) (EApp (EApp (EVar "headsOf") (EVar "snap")) (EVar "path")))))
(DTypeSig true "typesNamed" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Symbol"))))))
(DFunDef false "typesNamed" ((PVar "snap") (PVar "path") (PVar "name")) (EBlock (DoLet false false (PVar "bare") (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "name"))))) (DoExpr (EBinOp "|>" (EApp (EApp (EVar "modulesReached") (EVar "snap")) (EVar "path")) (EApp (EVar "flatMap") (ELam ((PVar "m")) (EBinOp "++" (EApp (EApp (EVar "symbolsOfKey") (EVar "snap")) (EApp (EApp (EApp (EVar "mkKey") (EVar "m")) (EVar "nsTy")) (EVar "bare"))) (EApp (EApp (EVar "symbolsOfKey") (EVar "snap")) (EApp (EApp (EApp (EVar "mkKey") (EVar "m")) (EVar "nsCtor")) (EVar "bare"))))))))))
(DTypeSig true "fieldsBeside" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyApp (TyCon "List") (TyCon "Symbol")))))
(DFunDef false "fieldsBeside" ((PVar "snap") (PVar "s")) (EApp (EApp (EVar "filter") (ELam ((PVar "t")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "t") "syKind") (EVar "KindField")) (EApp (EApp (EVar "declaredWith") (EVar "s")) (EVar "t"))))) (EApp (EVar "allSymbols") (EVar "snap"))))
(DTypeSig false "declaredWith" (TyFun (TyCon "Symbol") (TyFun (TyCon "Symbol") (TyCon "Bool"))))
(DFunDef false "declaredWith" ((PVar "s") (PVar "t")) (EBlock (DoLet false false (PCon "Site" (PVar "here") PWild) (EFieldAccess (EVar "s") "sySite")) (DoLet false false (PCon "Site" (PVar "there") PWild) (EFieldAccess (EVar "t") "sySite")) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "here") (EVar "there")) (EBinOp "==" (EFieldAccess (EVar "s") "syFirst") (EFieldAccess (EVar "t") "syFirst"))))))
(DTypeSig false "headsOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyCon "Tok")))))
(DFunDef false "headsOf" ((PVar "snap")) (EApp (EApp (EApp (EVar "recall") (EVar "snap")) (EFieldAccess (EVar "snap") "snHeads")) (ELam ((PVar "src")) (EBlock (DoLet false false (PVar "heads") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "tokens") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "placeKey") (EFieldAccess (EVar "t") "tkLoc"))) (EVar "t")) (EVar "tokens")))) (EApp (EVar "codeTokens") (EVar "src")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "label") (PVar "head"))) (EMatch (EApp (EApp (EVar "hmGet") (EApp (EVar "placeKey") (EVar "head"))) (EVar "tokens")) (arm (PCon "Some" (PVar "tok")) () (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "placeKey") (EVar "label"))) (EVar "tok")) (EVar "heads"))) (arm (PCon "None") () (ELit LUnit))))) (EApp (EVar "codeRecordHeads") (EVar "src")))) (DoExpr (EVar "heads"))))))
(DTypeSig false "declares" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Symbol") (TyCon "Bool")))))
(DFunDef false "declares" ((PVar "path") (PVar "line") (PVar "s")) (EBlock (DoLet false false (PCon "Site" (PVar "at") PWild) (EFieldAccess (EVar "s") "sySite")) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "at") (EVar "path")) (EBinOp "<=" (EFieldAccess (EVar "s") "syFirst") (EVar "line"))) (EBinOp "<=" (EVar "line") (EFieldAccess (EVar "s") "syLast"))))))
(DTypeSig true "reachedWith" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyFun (TyApp (TyCon "List") (TyCon "Symbol")) (TyApp (TyCon "List") (TyCon "Symbol"))))))
(DFunDef false "reachedWith" (PWild PWild (PList)) (EListLit))
(DFunDef false "reachedWith" ((PVar "snap") (PVar "s") (PVar "others")) (EBlock (DoLet false false (PVar "beside") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "file")) (EBlock (DoLet false false (PVar "reached") (EApp (EApp (EVar "modulesReached") (EVar "snap")) (EFieldAccess (EVar "file") "scPath"))) (DoExpr (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "s") "syModule")))) (EVar "reached")) (EApp (EApp (EVar "each") (ELam ((PVar "m")) (EApp (EApp (EApp (EVar "hmSet") (EVar "m")) (ELit LUnit)) (EVar "beside")))) (EVar "reached")) (ELit LUnit)))))) (EApp (EVar "projectSources") (EVar "snap")))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "t")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "t") "syModule")) (EVar "beside"))))) (EVar "others")))))
(DTypeSig false "modulesReached" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "modulesReached" ((PVar "snap") (PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "snap") "snSources")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "source")) () (EBlock (DoLet false false (PVar "seen") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "order") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "visitModules") (EFieldAccess (EVar "snap") "snImports")) (EVar "seen")) (EVar "order")) (EListLit (EFieldAccess (EVar "source") "scModule") (ELit (LString "core"))))) (DoExpr (EApp (EVar "reverse") (EUnOp "!" (EVar "order"))))))))
(DTypeSig false "visitModules" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "visitModules" ((PVar "imports") (PVar "seen") (PVar "order")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "m") (PVar "rest"))) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "m")) (EVar "seen"))) (EApp (EVar "go") (EVar "rest")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "m")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "m") (EUnOp "!" (EVar "order"))))) (DoExpr (EApp (EVar "go") (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "m")) (EVar "imports"))) (EVar "rest"))))))))) (EVar "go")))
(DTypeSig false "looseKeysAt" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Tok") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "looseKeysAt" ((PVar "snap") (PVar "path") (PVar "tok")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "locLine") (EFieldAccess (EVar "tok") "tkLoc"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EVar "looseUsesNamed") (EFieldAccess (EVar "snap") "snIndex")) (EVar "path")) (EFieldAccess (EVar "tok") "tkText")) (EApp (EVar "filter") (ELam ((PVar "u")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNone") (EFieldAccess (EVar "u") "luAt")) (EBinOp "<=" (EFieldAccess (EVar "u") "luFirst") (EVar "line"))) (EBinOp "<=" (EVar "line") (EFieldAccess (EVar "u") "luLast")))))) (EApp (EVar "map") (ELam ((PVar "u")) (EFieldAccess (EVar "u") "luKey")))) (EVar "unique")))))
(DTypeSig true "definitionSite" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Target") (TyApp (TyCon "Option") (TyCon "Site")))))
(DFunDef false "definitionSite" ((PVar "snap") (PCon "OfLocal" (PVar "key") PWild)) (EApp (EVar "head") (EApp (EApp (EVar "localSites") (EVar "snap")) (EVar "key"))))
(DFunDef false "definitionSite" ((PVar "snap") (PCon "OfSymbol" (PVar "s"))) (EIf (EFieldAccess (EVar "s") "syExact") (EApp (EVar "Some") (EFieldAccess (EVar "s") "sySite")) (EIf (EVar "otherwise") (EApp (EVar "Some") (EApp (EApp (EVar "memberSite") (EVar "snap")) (EVar "s"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "withTwin" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Target") (TyApp (TyCon "List") (TyCon "Target")))))
(DFunDef false "withTwin" (PWild (PCon "OfLocal" (PVar "key") (PVar "name"))) (EListLit (EApp (EApp (EVar "OfLocal") (EVar "key")) (EVar "name"))))
(DFunDef false "withTwin" ((PVar "snap") (PCon "OfSymbol" (PVar "s"))) (EIf (EApp (EVar "isTypeOrConstructor") (EVar "s")) (EBlock (DoLet false false (PVar "site") (EBinOp "|>" (EApp (EApp (EVar "definitionSite") (EVar "snap")) (EApp (EVar "OfSymbol") (EVar "s"))) (EApp (EVar "map") (EVar "siteOrder")))) (DoLet false true (PVar "isTwin") (ELam ((PVar "t")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "t") "syOrdinal") (EFieldAccess (EVar "s") "syOrdinal")) (EBinOp "==" (EFieldAccess (EVar "t") "syName") (EFieldAccess (EVar "s") "syName"))) (EBinOp "==" (EFieldAccess (EVar "t") "syModule") (EFieldAccess (EVar "s") "syModule"))) (EApp (EVar "isTypeOrConstructor") (EVar "t"))) (EBinOp "==" (EApp (EApp (EVar "map") (EVar "siteOrder")) (EApp (EApp (EVar "definitionSite") (EVar "snap")) (EApp (EVar "OfSymbol") (EVar "t")))) (EVar "site"))))) (DoExpr (EBinOp "::" (EApp (EVar "OfSymbol") (EVar "s")) (EApp (EApp (EVar "map") (EVar "OfSymbol")) (EApp (EApp (EVar "filter") (EVar "isTwin")) (EApp (EVar "allSymbols") (EVar "snap"))))))) (EIf (EVar "otherwise") (EListLit (EApp (EVar "OfSymbol") (EVar "s"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isTypeOrConstructor" (TyFun (TyCon "Symbol") (TyCon "Bool")))
(DFunDef false "isTypeOrConstructor" ((PVar "s")) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindType")) (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindConstructor"))))
(DTypeSig false "localSites" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Site")))))
(DFunDef false "localSites" ((PVar "snap") (PVar "key")) (EApp (EVar "ordered") (EApp (EApp (EVar "filter") (EVar "isPlaced")) (EApp (EApp (EVar "map") (EVar "siteOf")) (EApp (EApp (EVar "defsOf") (EFieldAccess (EVar "snap") "snIndex")) (EVar "key"))))))
(DTypeSig false "isPlaced" (TyFun (TyCon "Site") (TyCon "Bool")))
(DFunDef false "isPlaced" ((PCon "Site" PWild (PVar "loc"))) (EBinOp ">" (EApp (EVar "locLine") (EVar "loc")) (ELit (LInt 0))))
(DTypeSig false "siteOf" (TyFun (TyTuple (TyCon "String") (TyCon "Loc")) (TyCon "Site")))
(DFunDef false "siteOf" ((PTuple (PVar "path") (PVar "loc"))) (EApp (EApp (EVar "Site") (EVar "path")) (EVar "loc")))
(DTypeSig true "siteOrder" (TyFun (TyCon "Site") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "siteOrder" ((PCon "Site" (PVar "path") (PVar "loc"))) (ETuple (EVar "path") (EApp (EVar "locLine") (EVar "loc")) (EApp (EVar "locCol") (EVar "loc"))))
(DTypeSig false "memberSites" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyApp (TyCon "List") (TyCon "Site")))))
(DFunDef false "memberSites" ((PVar "snap") (PVar "s")) (EBlock (DoLet false false (PCon "Site" (PVar "path") (PVar "loc")) (EFieldAccess (EVar "s") "sySite")) (DoLet false false (PVar "ns") (EIf (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindField")) (EVar "nsField") (EVar "nsCtor"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "memberTokens") (EApp (EApp (EVar "tokensOf") (EVar "snap")) (EVar "path"))) (EVar "ns")) (EFieldAccess (EVar "s") "syName")) (EFieldAccess (EVar "s") "syFirst")) (EFieldAccess (EVar "s") "syLast")) (EVar "loc")) (arm (PList) () (EListLit (EFieldAccess (EVar "s") "sySite"))) (arm (PVar "toks") () (EApp (EApp (EVar "map") (ELam ((PVar "t")) (EApp (EApp (EVar "Site") (EVar "path")) (EFieldAccess (EVar "t") "tkLoc")))) (EVar "toks")))))))
(DTypeSig false "memberSite" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyCon "Site"))))
(DFunDef false "memberSite" ((PVar "snap") (PVar "s")) (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "s") "sySite")) (EApp (EVar "head") (EApp (EApp (EVar "memberSites") (EVar "snap")) (EVar "s")))))
(DData Public "References" () ((variant "References" (ConNamed (field "rfSites" (TyApp (TyCon "List") (TyCon "Site"))) (field "rfOperators" (TyApp (TyCon "List") (TyCon "Site"))) (field "rfImports" (TyApp (TyCon "List") (TyCon "Site"))) (field "rfUnplaced" (TyApp (TyCon "List") (TyTuple (TyCon "Site") (TyCon "Int")))) (field "rfPossible" (TyApp (TyCon "List") (TyCon "Site"))) (field "rfUnaccounted" (TyApp (TyCon "List") (TyCon "Site"))) (field "rfSpellings" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "noReferences" (TyCon "References"))
(DFunDef false "noReferences" () (ERecordCreate "References" ((fa "rfSites" (EListLit)) (fa "rfOperators" (EListLit)) (fa "rfImports" (EListLit)) (fa "rfUnplaced" (EListLit)) (fa "rfPossible" (EListLit)) (fa "rfUnaccounted" (EListLit)) (fa "rfSpellings" (EListLit)))))
(DTypeSig true "readersOnce" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Site"))))) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Site"))))))))
(DFunDef false "readersOnce" ((PVar "snap") (PVar "s") (PVar "decide")) (EMatch (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "s") "syOrdinal")) (EFieldAccess (EVar "snap") "snReaders")) (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "found") (EApp (EVar "decide") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "s") "syOrdinal")) (EVar "found")) (EFieldAccess (EVar "snap") "snReaders"))) (DoExpr (EVar "found"))))))
(DTypeSig true "references" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Bool") (TyFun (TyCon "Target") (TyCon "References")))))
(DFunDef false "references" ((PVar "snap") (PVar "withDefinition") (PVar "target")) (EBlock (DoLet false false (PVar "found") (EMatch (EVar "target") (arm (PCon "OfLocal" (PVar "key") PWild) () (EApp (EApp (EApp (EApp (EVar "usesOfKey") (EVar "snap")) (EVar "withDefinition")) (EVar "None")) (EVar "key"))) (arm (PCon "OfSymbol" (PVar "s")) () (EIf (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindField")) (EApp (EApp (EApp (EVar "fieldReferences") (EVar "snap")) (EVar "withDefinition")) (EVar "s")) (EApp (EApp (EApp (EApp (EVar "usesOfKey") (EVar "snap")) (EVar "withDefinition")) (EApp (EVar "Some") (EVar "s"))) (EFieldAccess (EVar "s") "syKey")))))) (DoLet false false (PVar "unknown") (EApp (EApp (EVar "unaccounted") (EVar "snap")) (EVar "target"))) (DoLet false false (PVar "places") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "siteKey") (EVar "s"))) (ELit LUnit)) (EVar "places")))) (EVar "unknown"))) (DoExpr (ERecordUpdate (EVar "found") ((fa "rfSites" (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EApp (EVar "siteKey") (EVar "s"))) (EVar "places"))))) (EFieldAccess (EVar "found") "rfSites"))) (fa "rfUnaccounted" (EVar "unknown")) (fa "rfOperators" (EApp (EApp (EVar "operatorSites") (EVar "snap")) (EVar "target"))) (fa "rfSpellings" (EApp (EVar "spellingsOf") (EVar "target"))))))))
(DTypeSig false "siteKey" (TyFun (TyCon "Site") (TyCon "String")))
(DFunDef false "siteKey" ((PCon "Site" (PVar "path") (PVar "loc"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "placeKey") (EVar "loc"))))) (ELit (LString ""))))
(DTypeSig true "unaccounted" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Target") (TyApp (TyCon "List") (TyCon "Site")))))
(DFunDef false "unaccounted" ((PVar "snap") (PCon "OfLocal" (PVar "key") (PVar "name"))) (EBlock (DoLet false false (PVar "files") (EApp (EApp (EVar "map") (ELam ((PCon "Site" (PVar "path") PWild)) (EVar "path"))) (EApp (EApp (EVar "localSites") (EVar "snap")) (EVar "key")))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PCon "Site" (PVar "path") PWild)) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "path")))) (EVar "files")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "name")) (EFieldAccess (EVar "snap") "snLeft")))))))
(DFunDef false "unaccounted" ((PVar "snap") (PCon "OfSymbol" (PVar "s"))) (EBlock (DoLet false false (PVar "names") (EBinOp "::" (EFieldAccess (EVar "s") "syName") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "s") "syKey")) (EFieldAccess (EVar "snap") "snRenames"))))) (DoExpr (EApp (EVar "ordered") (EApp (EApp (EVar "flatMap") (ELam ((PVar "name")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "name")) (EFieldAccess (EVar "snap") "snLeft"))))) (EApp (EVar "unique") (EVar "names")))))))
(DTypeSig true "isBuiltinName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isBuiltinName" ((PVar "ns") (PVar "name")) (ELetGroup ((lgb "contains'" (clause ((PVar "x") (PVar "xs")) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "x")))) (EVar "xs"))))) (EIf (EBinOp "==" (EVar "ns") (EVar "nsTy")) (EApp (EApp (EVar "contains'") (EVar "name")) (EVar "primitiveTypes")) (EIf (EBinOp "==" (EVar "ns") (EVar "nsCtor")) (EApp (EApp (EVar "contains'") (EVar "name")) (EVar "primitiveConstructors")) (EIf (EBinOp "==" (EVar "ns") (EVar "nsEffect")) (EApp (EApp (EVar "contains'") (EVar "name")) (EVar "builtInEffects")) (EIf (EBinOp "==" (EVar "ns") (EVar "nsField")) (EBinOp "==" (EVar "name") (EVar "refField")) (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit)))))))))
(DTypeSig true "refField" (TyCon "String"))
(DFunDef false "refField" () (ELit (LString "value")))
(DTypeSig false "spellingsOf" (TyFun (TyCon "Target") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "spellingsOf" ((PCon "OfSymbol" (PVar "s"))) (EIf (EBinOp "==" (EFieldAccess (EVar "s") "syModule") (ELit (LString "core"))) (EApp (EVar "toList") (EApp (EVar "syntaxOf") (EFieldAccess (EVar "s") "syName"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "spellingsOf" (PWild) (EListLit))
(DTypeSig false "operatorSites" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Target") (TyApp (TyCon "List") (TyCon "Site")))))
(DFunDef false "operatorSites" ((PVar "snap") (PCon "OfSymbol" (PVar "s"))) (EIf (EBinOp "==" (EFieldAccess (EVar "s") "syModule") (ELit (LString "core"))) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "operatorsOf") (EFieldAccess (EVar "s") "syName")) (EApp (EVar "flatMap") (ELam ((PVar "key")) (EApp (EApp (EVar "map") (EVar "siteOf")) (EApp (EApp (EVar "usesOf") (EFieldAccess (EVar "snap") "snIndex")) (EVar "key")))))) (EApp (EVar "filter") (EVar "isPlaced"))) (EVar "ordered")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "operatorSites" (PWild PWild) (EListLit))
(DTypeSig false "operatorsOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "operatorsOf" ((PVar "name")) (EBlock (DoLet false true (PVar "calls") (ELam ((PVar "method")) (ELam ((PVar "op")) (EBinOp "==" (EApp (EVar "method") (EVar "op")) (EApp (EVar "Some") (EVar "name")))))) (DoLet false false (PVar "binary") (EApp (EApp (EVar "filter") (EApp (EVar "calls") (EVar "binopDispatchMethod"))) (EListLit (ELit (LString "==")) (ELit (LString "/=")) (ELit (LString "<")) (ELit (LString ">")) (ELit (LString "<=")) (ELit (LString ">=")) (ELit (LString "++")) (ELit (LString "+")) (ELit (LString "-")) (ELit (LString "*")) (ELit (LString "/")) (ELit (LString "%"))))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "map") (EVar "binaryKey")) (EVar "binary")) (EApp (EApp (EVar "map") (EVar "unaryKey")) (EApp (EApp (EVar "filter") (EApp (EVar "calls") (EVar "unopMethod"))) (EListLit (ELit (LString "-")))))))))
(DTypeSig false "syntaxOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "syntaxOf" ((POr (PLit (LString "andThen")) (PLit (LString "pure")))) (EApp (EVar "Some") (ELit (LString "`do` blocks"))))
(DFunDef false "syntaxOf" ((POr (PLit (LString "deferThen")) (PLit (LString "deferPure")))) (EApp (EVar "Some") (ELit (LString "`defer` blocks"))))
(DFunDef false "syntaxOf" ((PLit (LString "display"))) (EApp (EVar "Some") (ELit (LString "`\\{…}` in strings"))))
(DFunDef false "syntaxOf" ((PLit (LString "fromEntries"))) (EApp (EVar "Some") (ELit (LString "`Name { … }` literals"))))
(DFunDef false "syntaxOf" ((PLit (LString "fromInt"))) (EApp (EVar "Some") (ELit (LString "number literals"))))
(DFunDef false "syntaxOf" ((POr (PLit (LString "index")) (PLit (LString "slice")) (PLit (LString "sliceInclusiveEnd")))) (EApp (EVar "Some") (ELit (LString "`e[…]`"))))
(DFunDef false "syntaxOf" ((POr (PLit (LString "arbitrary")) (PLit (LString "shrink")))) (EApp (EVar "Some") (ELit (LString "`prop` parameters"))))
(DFunDef false "syntaxOf" (PWild) (EVar "None"))
(DTypeSig false "usesOfKey" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Symbol")) (TyFun (TyCon "String") (TyCon "References"))))))
(DFunDef false "usesOfKey" ((PVar "snap") (PVar "withDefinition") (PVar "symbol") (PVar "key")) (EBlock (DoLet false false (PVar "index") (EFieldAccess (EVar "snap") "snIndex")) (DoLet false false (PVar "declared") (EIf (EVar "withDefinition") (EApp (EApp (EApp (EVar "declarationSites") (EVar "snap")) (EVar "symbol")) (EVar "key")) (EListLit))) (DoLet false false (PTuple (PVar "placed") (PVar "unnamed")) (EApp (EApp (EVar "partitionSites") (EVar "snap")) (EApp (EApp (EVar "map") (EVar "siteOf")) (EApp (EApp (EVar "usesOf") (EVar "index")) (EVar "key"))))) (DoLet false false (PTuple (PVar "loose") (PVar "unplaced")) (EApp (EApp (EVar "splitLoose") (EVar "snap")) (EApp (EApp (EVar "looseUsesOf") (EVar "index")) (EVar "key")))) (DoExpr (ERecordUpdate (EVar "noReferences") ((fa "rfSites" (EApp (EVar "ordered") (EBinOp "++" (EBinOp "++" (EVar "declared") (EVar "placed")) (EVar "loose")))) (fa "rfImports" (EApp (EVar "ordered") (EApp (EApp (EVar "map") (EVar "siteOf")) (EApp (EApp (EVar "importSitesOf") (EVar "index")) (EVar "key"))))) (fa "rfUnplaced" (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "s")) (ETuple (EVar "s") (ELit (LInt 1))))) (EVar "unnamed")) (EVar "unplaced"))))))))
(DTypeSig true "ordered" (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyCon "List") (TyCon "Site"))))
(DFunDef false "ordered" ((PVar "sites")) (EApp (EApp (EVar "map") (ELam ((PTuple PWild (PVar "s"))) (EVar "s"))) (EApp (EVar "dedupe") (EApp (EApp (EVar "sortOn") (EVar "fst")) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (ETuple (EApp (EVar "siteOrder") (EVar "s")) (EVar "s")))) (EVar "sites"))))))
(DTypeSig false "dedupe" (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Int")) (TyCon "Site"))) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Int")) (TyCon "Site")))))
(DFunDef false "dedupe" ((PCons (PVar "a") (PCons (PVar "b") (PVar "rest")))) (EIf (EBinOp "==" (EApp (EVar "fst") (EVar "a")) (EApp (EVar "fst") (EVar "b"))) (EApp (EVar "dedupe") (EBinOp "::" (EVar "a") (EVar "rest"))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "a") (EApp (EVar "dedupe") (EBinOp "::" (EVar "b") (EVar "rest")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "dedupe" ((PVar "xs")) (EVar "xs"))
(DTypeSig false "declarationSites" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "Option") (TyCon "Symbol")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Site"))))))
(DFunDef false "declarationSites" ((PVar "snap") (PCon "None") (PVar "key")) (EApp (EApp (EVar "localSites") (EVar "snap")) (EVar "key")))
(DFunDef false "declarationSites" ((PVar "snap") (PCon "Some" (PVar "s")) (PVar "key")) (EBlock (DoLet false false (PVar "sites") (EIf (EFieldAccess (EVar "s") "syExact") (EApp (EApp (EVar "filter") (EApp (EVar "isOwnSite") (EVar "s"))) (EApp (EApp (EVar "map") (EVar "siteOf")) (EApp (EApp (EVar "defsOf") (EFieldAccess (EVar "snap") "snIndex")) (EVar "key")))) (EApp (EApp (EVar "memberSites") (EVar "snap")) (EVar "s")))) (DoExpr (EApp (EApp (EVar "filter") (EApp (EVar "inProjectSite") (EVar "snap"))) (EVar "sites")))))
(DTypeSig false "isOwnSite" (TyFun (TyCon "Symbol") (TyFun (TyCon "Site") (TyCon "Bool"))))
(DFunDef false "isOwnSite" ((PVar "s") (PCon "Site" (PVar "path") (PVar "loc"))) (EBlock (DoLet false false (PCon "Site" (PVar "home") PWild) (EFieldAccess (EVar "s") "sySite")) (DoExpr (EBinOp "||" (EBinOp "/=" (EFieldAccess (EVar "s") "syKind") (EVar "KindField")) (EBinOp "&&" (EBinOp "==" (EVar "path") (EVar "home")) (EApp (EApp (EVar "any") (ELam ((PTuple (PVar "first") (PVar "last"))) (EBinOp "&&" (EBinOp ">=" (EApp (EVar "locLine") (EVar "loc")) (EVar "first")) (EBinOp "<=" (EApp (EVar "locLine") (EVar "loc")) (EVar "last"))))) (EFieldAccess (EVar "s") "syRows")))))))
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
(DTypeSig false "splitLoose" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "LooseUse")) (TyTuple (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyCon "List") (TyTuple (TyCon "Site") (TyCon "Int")))))))
(DFunDef false "splitLoose" ((PVar "snap") (PVar "uses")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "filter") (ELam ((PVar "u")) (EApp (EApp (EVar "inProject") (EVar "snap")) (EFieldAccess (EVar "u") "luUri")))) (EVar "uses"))) (DoLet false false (PVar "counts") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "order") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "u")) (EIf (EApp (EVar "isNone") (EFieldAccess (EVar "u") "luAt")) (EBlock (DoLet false false (PVar "site") (EApp (EApp (EVar "Site") (EFieldAccess (EVar "u") "luUri")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EFieldAccess (EVar "u") "luFirst")) (ELit (LInt 0))) (EFieldAccess (EVar "u") "luLast")) (ELit (LInt 0))))) (DoLet false false (PVar "id") (EApp (EVar "siteKey") (EVar "site"))) (DoExpr (EMatch (EApp (EApp (EVar "hmGet") (EVar "id")) (EVar "counts")) (arm (PCon "Some" (PVar "n")) () (EApp (EApp (EApp (EVar "hmSet") (EVar "id")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "counts"))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "site") (EUnOp "!" (EVar "order"))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "id")) (ELit (LInt 1))) (EVar "counts")))))))) (ELit LUnit)))) (EVar "own"))) (DoExpr (ETuple (EApp (EApp (EVar "filterMap") (ELam ((PVar "u")) (EApp (EApp (EVar "map") (EApp (EVar "Site") (EFieldAccess (EVar "u") "luUri"))) (EFieldAccess (EVar "u") "luAt")))) (EVar "own")) (EApp (EApp (EVar "map") (ELam ((PVar "site")) (ETuple (EVar "site") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "hmGet") (EApp (EVar "siteKey") (EVar "site"))) (EVar "counts")))))) (EApp (EVar "reverse") (EUnOp "!" (EVar "order"))))))))
(DTypeSig false "fieldReferences" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Bool") (TyFun (TyCon "Symbol") (TyCon "References")))))
(DFunDef false "fieldReferences" ((PVar "snap") (PVar "withDefinition") (PVar "s")) (EBlock (DoLet false false (PVar "keys") (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "?ext\t")) (EApp (EVar "$core.display") (EVar "nsField"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EApp (EApp (EApp (EVar "mkKey") (EVar "m")) (EVar "nsField")) (EFieldAccess (EVar "s") "syName")))) (EApp (EVar "unique") (EApp (EApp (EVar "filterMap") (ELam ((PVar "x")) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "x") "syKind") (EVar "KindField")) (EBinOp "==" (EFieldAccess (EVar "x") "syName") (EFieldAccess (EVar "s") "syName"))) (EApp (EVar "Some") (EFieldAccess (EVar "x") "syModule")) (EVar "None")))) (EApp (EVar "toList") (EFieldAccess (EVar "snap") "snSymbols"))))))) (DoLet false false (PVar "filed") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "usesOfKey") (EVar "snap")) (EVar "False")) (EVar "None"))) (EVar "keys"))) (DoLet false false (PVar "answers") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "certain") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "answers")) (arm (PCon "Some" (PVar "b")) () (EVar "b")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EApp (EApp (EVar "symbolsOfKey") (EVar "snap")) (EApp (EApp (EApp (EVar "mkKey") (EVar "m")) (EVar "nsField")) (EFieldAccess (EVar "s") "syName"))))) (EApp (EApp (EVar "modulesReached") (EVar "snap")) (EVar "path")))) (DoLet false false (PVar "b") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EFieldAccess (EVar "x") "syOrdinal"))) (EVar "names"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "b")) (EVar "answers"))) (DoExpr (EVar "b"))))))) (DoLet false false (PVar "sites") (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "rfSites"))) (EVar "filed"))) (DoLet false false (PVar "mayReadRef") (EIf (EBinOp "==" (EFieldAccess (EVar "s") "syName") (EVar "refField")) (EApp (EVar "followsDot") (EVar "snap")) (ELam (PWild) (EVar "False")))) (DoLet false true (PVar "reading") (ELam ((PAs "site" (PCon "Site" (PVar "path") (PVar "loc")))) (EBlock (DoLet false false (PVar "c") (EApp (EVar "certain") (EVar "path"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "s") "syOrdinal")))) (EVar "c"))) (ETuple (EVar "False") (EVar "False")) (EIf (EBinOp "==" (EApp (EVar "length") (EVar "c")) (ELit (LInt 1))) (ETuple (EVar "True") (EApp (EVar "mayReadRef") (EVar "site"))) (EMatch (EApp (EApp (EApp (EVar "headSymbols") (EVar "snap")) (EVar "path")) (EVar "loc")) (arm (PList) () (ETuple (EVar "True") (EVar "True"))) (arm (PVar "heads") () (ETuple (EApp (EApp (EVar "any") (EApp (EVar "declaredWith") (EVar "s"))) (EVar "heads")) (EBinOp ">" (EApp (EVar "length") (EVar "heads")) (ELit (LInt 1)))))))))))) (DoLet false false (PVar "read") (EApp (EApp (EVar "map") (ELam ((PVar "site")) (ETuple (EVar "site") (EApp (EVar "reading") (EVar "site"))))) (EVar "sites"))) (DoLet false false (PVar "mine") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "site") (PVar "how"))) (EIf (EBinOp "==" (EVar "how") (ETuple (EVar "True") (EVar "False"))) (EApp (EVar "Some") (EVar "site")) (EVar "None")))) (EVar "read"))) (DoLet false false (PVar "shared") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "site") (PVar "how"))) (EIf (EBinOp "==" (EVar "how") (ETuple (EVar "True") (EVar "True"))) (EApp (EVar "Some") (EVar "site")) (EVar "None")))) (EVar "read"))) (DoLet false false (PVar "declared") (EIf (EVar "withDefinition") (EApp (EApp (EApp (EVar "declarationSites") (EVar "snap")) (EApp (EVar "Some") (EVar "s"))) (EFieldAccess (EVar "s") "syKey")) (EListLit))) (DoExpr (ERecordUpdate (EVar "noReferences") ((fa "rfSites" (EApp (EVar "ordered") (EBinOp "++" (EVar "declared") (EVar "mine")))) (fa "rfUnplaced" (EApp (EApp (EVar "filter") (ELam ((PTuple (PCon "Site" (PVar "path") PWild) PWild)) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "s") "syOrdinal")))) (EApp (EVar "certain") (EVar "path"))))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "rfUnplaced"))) (EVar "filed")))) (fa "rfPossible" (EApp (EVar "ordered") (EVar "shared"))))))))
(DTypeSig true "followsDot" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Site") (TyCon "Bool"))))
(DFunDef false "followsDot" ((PVar "snap") (PCon "Site" (PVar "path") (PVar "loc"))) (EApp (EApp (EVar "any") (ELam ((PVar "t")) (EBinOp "&&" (EFieldAccess (EVar "t") "tkAfterDot") (EBinOp "==" (EApp (EVar "placeKey") (EFieldAccess (EVar "t") "tkLoc")) (EApp (EVar "placeKey") (EVar "loc")))))) (EApp (EApp (EVar "tokensOf") (EVar "snap")) (EVar "path"))))
(DData Public "Implementation" () ((variant "Implementation" (ConNamed (field "imInterface" (TyCon "String")) (field "imHeader" (TyCon "String")) (field "imSite" (TyCon "Site")) (field "imMethod" (TyApp (TyCon "Option") (TyCon "Site"))) (field "imDerived" (TyCon "Bool")) (field "imLibrary" (TyCon "Bool"))))) ())
(DTypeSig true "implementations" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Implementation"))))))
(DFunDef false "implementations" ((PVar "snap") (PVar "s")) (EMatch (EFieldAccess (EVar "s") "syKind") (arm (PCon "KindInterface") () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "instances") (EVar "snap")) (ELam ((PVar "i")) (EBinOp "==" (EFieldAccess (EVar "i") "isIface") (EFieldAccess (EVar "s") "syKey")))) (EVar "None")))) (arm (PCon "KindType") () (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "headOfAlias") (EVar "snap")) (EFieldAccess (EVar "s") "syKey"))) (DoLet false true (PVar "isIt") (ELam ((PVar "key")) (EBinOp "==" (EApp (EApp (EVar "headOfAlias") (EVar "snap")) (EVar "key")) (EVar "named")))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EVar "instances") (EVar "snap")) (ELam ((PVar "i")) (EApp (EApp (EVar "any") (EVar "isIt")) (EFieldAccess (EVar "i") "isTypes")))) (EVar "None")))))) (arm (PCon "KindMethod") () (EBlock (DoLet false false (PVar "iface") (EApp (EApp (EApp (EVar "mkKey") (EFieldAccess (EVar "s") "syModule")) (EVar "nsTy")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EFieldAccess (EVar "s") "syOwner")))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EVar "instances") (EVar "snap")) (ELam ((PVar "i")) (EBinOp "==" (EFieldAccess (EVar "i") "isIface") (EVar "iface")))) (EApp (EVar "Some") (EFieldAccess (EVar "s") "syName"))))))) (arm PWild () (EVar "None"))))
(DTypeSig true "implSubjects" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyApp (TyCon "List") (TyCon "Symbol")))))
(DFunDef false "implSubjects" ((PVar "snap") (PVar "s")) (EMatch (EFieldAccess (EVar "s") "syOwner") (arm (PCon "Some" (PVar "owner")) ((GBool (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindMethod")))) (EApp (EApp (EVar "filter") (ELam ((PVar "o")) (EBinOp "==" (EFieldAccess (EVar "o") "syKind") (EVar "KindInterface")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EApp (EApp (EApp (EVar "mkKey") (EFieldAccess (EVar "s") "syModule")) (EVar "nsTy")) (EVar "owner"))) (EFieldAccess (EVar "snap") "snByKey"))))) (arm PWild () (EListLit (EVar "s")))))
(DTypeSig false "headOfAlias" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "headOfAlias" ((PVar "snap")) (ELetGroup ((lgb "go" (clause ((PVar "fuel") (PVar "key")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "snap") "snAliases")) (arm (PCon "Some" (PVar "head")) ((GBool (EBinOp ">" (EVar "fuel") (ELit (LInt 0))))) (EApp (EApp (EVar "go") (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (EVar "head"))) (arm PWild () (EVar "key")))))) (EApp (EVar "go") (EVar "aliasLimit"))))
(DTypeSig false "aliasLimit" (TyCon "Int"))
(DFunDef false "aliasLimit" () (ELit (LInt 100)))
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
(DData Public "Filter" () ((variant "Filter" (ConNamed (field "fiText" (TyCon "String")) (field "fiKind" (TyApp (TyCon "Option") (TyCon "SymbolKind"))) (field "fiScope" (TyCon "Scope")) (field "fiExported" (TyCon "Bool"))))) ())
(DTypeSig true "search" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Filter") (TyApp (TyCon "List") (TyCon "Symbol")))))
(DFunDef false "search" ((PVar "snap") (PVar "wanted")) (EBlock (DoLet false false (PTuple (PVar "inModule") (PVar "name")) (EApp (EVar "splitQuery") (EFieldAccess (EVar "wanted") "fiText"))) (DoLet false false (PVar "lowered") (EApp (EVar "toLower") (EVar "name"))) (DoLet false true (PVar "rank") (ELam ((PVar "s")) (EIf (EBinOp "==" (EFieldAccess (EVar "s") "syName") (EVar "name")) (ELit (LInt 0)) (EBlock (DoLet false false (PVar "own") (EApp (EVar "toLower") (EFieldAccess (EVar "s") "syName"))) (DoExpr (EIf (EBinOp "==" (EVar "own") (EVar "lowered")) (ELit (LInt 1)) (EIf (EApp (EApp (EVar "startsWith") (EVar "lowered")) (EVar "own")) (ELit (LInt 2)) (EIf (EApp (EApp (EVar "contains") (EVar "lowered")) (EVar "own")) (ELit (LInt 3)) (ELit (LInt 4)))))))))) (DoLet false true (PVar "keep") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "wanted") "fiKind") (EVar "None")) (EBinOp "==" (EFieldAccess (EVar "wanted") "fiKind") (EApp (EVar "Some") (EFieldAccess (EVar "s") "syKind")))) (EApp (EApp (EVar "inScope") (EFieldAccess (EVar "wanted") "fiScope")) (EVar "s"))) (EBinOp "||" (EFieldAccess (EVar "s") "syPublic") (EApp (EVar "not") (EFieldAccess (EVar "wanted") "fiExported")))) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "inModule") (ELit (LString ""))) (EBinOp "==" (EFieldAccess (EVar "s") "syModule") (EVar "inModule"))) (EApp (EApp (EVar "endsWith") (EBinOp "++" (EBinOp "++" (ELit (LString ".")) (EApp (EVar "$core.display") (EVar "inModule"))) (ELit (LString "")))) (EFieldAccess (EVar "s") "syModule")))))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "toList") (EFieldAccess (EVar "snap") "snSymbols")) (EApp (EVar "filterMap") (ELam ((PVar "s")) (EIf (EApp (EVar "keep") (EVar "s")) (EBlock (DoLet false false (PVar "r") (EApp (EVar "rank") (EVar "s"))) (DoExpr (EIf (EBinOp "<" (EVar "r") (ELit (LInt 4))) (EApp (EVar "Some") (ETuple (EVar "r") (EVar "s"))) (EVar "None")))) (EVar "None"))))) (EApp (EVar "sortOn") (ELam ((PTuple (PVar "r") (PVar "s"))) (ETuple (EVar "r") (EFieldAccess (EVar "s") "syOrdinal"))))) (EApp (EVar "map") (EVar "snd"))))))
(DTypeSig true "inScope" (TyFun (TyCon "Scope") (TyFun (TyCon "Symbol") (TyCon "Bool"))))
(DFunDef false "inScope" ((PCon "Everywhere") PWild) (EVar "True"))
(DFunDef false "inScope" ((PCon "InProject") (PVar "s")) (EApp (EVar "not") (EFieldAccess (EVar "s") "syLibrary")))
(DFunDef false "inScope" ((PCon "InLibrary") (PVar "s")) (EFieldAccess (EVar "s") "syLibrary"))
(DTypeSig false "splitQuery" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "splitQuery" ((PVar "text")) (EMatch (EApp (EVar "reverse") (EApp (EApp (EVar "split") (ELit (LString "."))) (EApp (EVar "trim") (EVar "text")))) (arm (PCons (PVar "name") (PCons (PVar "m") (PVar "ms"))) () (ETuple (EApp (EApp (EVar "join") (ELit (LString "."))) (EApp (EVar "reverse") (EBinOp "::" (EVar "m") (EVar "ms")))) (EVar "name"))) (arm PWild () (ETuple (ELit (LString "")) (EApp (EVar "trim") (EVar "text"))))))
(DTypeSig true "named" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Symbol")))))
(DFunDef false "named" ((PVar "snap") (PVar "text")) (EBlock (DoLet false false (PTuple (PVar "kind") (PVar "dotted")) (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString " "))) (EApp (EVar "trim") (EVar "text")))) (arm (PList (PVar "word") (PVar "rest")) () (ETuple (EApp (EApp (EVar "find") (ELam ((PVar "k")) (EBinOp "==" (EApp (EVar "kindName") (EVar "k")) (EVar "word")))) (EVar "symbolKinds")) (EVar "rest"))) (arm PWild () (ETuple (EVar "None") (EApp (EVar "trim") (EVar "text")))))) (DoLet false false (PTuple (PVar "within") (PVar "name")) (EApp (EVar "splitQuery") (EVar "dotted"))) (DoLet false true (PVar "isUnder") (ELam ((PVar "path")) (EBinOp "||" (EBinOp "==" (EVar "within") (EVar "path")) (EApp (EApp (EVar "endsWith") (EBinOp "++" (EBinOp "++" (ELit (LString ".")) (EApp (EVar "$core.display") (EVar "within"))) (ELit (LString "")))) (EVar "path"))))) (DoLet false true (PVar "qualifies") (ELam ((PVar "s")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "."))) (EVar "within"))) (EBinOp "==" (EApp (EVar "moduleQualifier") (EFieldAccess (EVar "s") "syModule")) (EVar "within"))))) (DoLet false true (PVar "keep") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "s") "syName") (EVar "name")) (EBinOp "||" (EBinOp "==" (EVar "kind") (EVar "None")) (EBinOp "==" (EVar "kind") (EApp (EVar "Some") (EFieldAccess (EVar "s") "syKind"))))) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "within") (ELit (LString ""))) (EApp (EVar "isUnder") (EFieldAccess (EVar "s") "syModule"))) (EApp (EVar "qualifies") (EVar "s"))) (EApp (EApp (EApp (EVar "option") (EVar "False")) (ELam ((PVar "o")) (EApp (EVar "isUnder") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syModule"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString "")))))) (EFieldAccess (EVar "s") "syOwner")))))) (DoLet false false (PVar "found") (EApp (EApp (EVar "filter") (EVar "keep")) (EApp (EVar "toList") (EFieldAccess (EVar "snap") "snSymbols")))) (DoLet false false (PVar "whole") (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EBinOp "==" (EFieldAccess (EVar "s") "syModule") (EVar "within")))) (EVar "found")) (arm (PList) () (EVar "found")) (arm (PVar "exact") () (EVar "exact")))) (DoExpr (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EApp (EVar "not") (EFieldAccess (EVar "s") "syLibrary")))) (EVar "whole")) (arm (PList) () (EVar "whole")) (arm (PVar "own") () (EVar "own"))))))
(DTypeSig true "symbolKinds" (TyApp (TyCon "List") (TyCon "SymbolKind")))
(DFunDef false "symbolKinds" () (EListLit (EVar "KindValue") (EVar "KindType") (EVar "KindInterface") (EVar "KindConstructor") (EVar "KindField") (EVar "KindMethod") (EVar "KindEffect")))
(DData Public "Detail" () ((variant "Detail" (ConNamed (field "dtSymbol" (TyCon "Symbol")) (field "dtSite" (TyCon "Site")) (field "dtSignature" (TyCon "String")) (field "dtDoc" (TyCon "String"))))) ())
(DTypeSig true "detailsOf" (TyFun (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Symbol")) (TyApp (TyCon "List") (TyCon "Detail"))))))
(DFunDef false "detailsOf" ((PVar "docsAbove") (PVar "snap") (PVar "symbols")) (EBlock (DoLet false false (PVar "docs") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "byFile") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "s")) (EBlock (DoLet false false (PCon "Site" (PVar "path") PWild) (EFieldAccess (EVar "s") "sySite")) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EBinOp "::" (EVar "s") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "byFile"))))) (EVar "byFile")))))) (EVar "symbols"))) (DoLet false false (PVar "paths") (EApp (EVar "unique") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (ELet false (PCon "Site" (PVar "path") PWild) (EFieldAccess (EVar "s") "sySite") (EVar "path")))) (EVar "symbols")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "byFile")))) (DoLet false false (PVar "sites") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (ETuple (EVar "s") (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "s") "sySite")) (EApp (EApp (EVar "definitionSite") (EVar "snap")) (EApp (EVar "OfSymbol") (EVar "s"))))))) (EVar "own"))) (DoLet false false (PVar "texts") (EApp (EApp (EVar "docsAbove") (EApp (EApp (EVar "textOf") (EVar "snap")) (EVar "path"))) (EApp (EApp (EVar "map") (EVar "docLine")) (EVar "sites")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PTuple (PVar "s") (PVar "site")) (PVar "doc"))) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "s") "syOrdinal")) (EApp (EApp (EApp (EApp (EVar "detail") (EVar "snap")) (EVar "s")) (EVar "site")) (EVar "doc"))) (EVar "docs")))) (EApp (EApp (EVar "zip") (EVar "sites")) (EVar "texts"))))))) (EVar "paths"))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PVar "s")) (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "s") "syOrdinal")) (EVar "docs")))) (EVar "symbols")))))
(DTypeSig false "isMemberKind" (TyFun (TyCon "SymbolKind") (TyCon "Bool")))
(DFunDef false "isMemberKind" ((PVar "k")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "k") (EVar "KindConstructor")) (EBinOp "==" (EVar "k") (EVar "KindField"))) (EBinOp "==" (EVar "k") (EVar "KindMethod"))))
(DTypeSig false "docLine" (TyFun (TyTuple (TyCon "Symbol") (TyCon "Site")) (TyCon "Int")))
(DFunDef false "docLine" ((PTuple (PVar "s") (PCon "Site" PWild (PVar "loc")))) (EIf (EApp (EVar "isMemberKind") (EFieldAccess (EVar "s") "syKind")) (EApp (EVar "locLine") (EVar "loc")) (EFieldAccess (EVar "s") "syFirst")))
(DTypeSig false "detail" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyFun (TyCon "Site") (TyFun (TyCon "String") (TyCon "Detail"))))))
(DFunDef false "detail" ((PVar "snap") (PVar "s") (PVar "site") (PVar "doc")) (ERecordCreate "Detail" ((fa "dtSymbol" (EVar "s")) (fa "dtSite" (EVar "site")) (fa "dtSignature" (EApp (EApp (EApp (EVar "writtenAt") (EVar "snap")) (EVar "s")) (EVar "site"))) (fa "dtDoc" (EVar "doc")))))
(DTypeSig true "signatureOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyCon "String"))))
(DFunDef false "signatureOf" ((PVar "snap") (PVar "s")) (EApp (EApp (EApp (EVar "writtenAt") (EVar "snap")) (EVar "s")) (EFieldAccess (EVar "s") "sySite")))
(DTypeSig false "writtenAt" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyFun (TyCon "Site") (TyCon "String")))))
(DFunDef false "writtenAt" ((PVar "snap") (PVar "s") (PCon "Site" (PVar "path") (PVar "loc"))) (EBlock (DoLet false false (PVar "text") (EApp (EApp (EVar "linesOf") (EVar "snap")) (EVar "path"))) (DoExpr (EApp (EVar "trim") (EIf (EApp (EVar "isMemberKind") (EFieldAccess (EVar "s") "syKind")) (EApp (EApp (EApp (EVar "sliceLines") (EVar "text")) (EApp (EVar "locLine") (EVar "loc"))) (EApp (EVar "locLine") (EVar "loc"))) (EIf (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindValue")) (EApp (EApp (EApp (EVar "sliceLines") (EVar "text")) (EFieldAccess (EVar "s") "syFirst")) (EApp (EApp (EVar "signatureEnd") (EVar "text")) (EVar "s"))) (EApp (EApp (EApp (EVar "sliceLines") (EVar "text")) (EFieldAccess (EVar "s") "syFirst")) (EApp (EApp (EVar "min") (EFieldAccess (EVar "s") "syLast")) (EBinOp "+" (EFieldAccess (EVar "s") "syFirst") (ELit (LInt 11)))))))))))
(DTypeSig false "signatureEnd" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Symbol") (TyCon "Int"))))
(DFunDef false "signatureEnd" ((PVar "text") (PVar "s")) (EBlock (DoLet false false (PCon "Site" PWild (PVar "loc")) (EFieldAccess (EVar "s") "sySite")) (DoLet false false (PVar "head") (EApp (EApp (EApp (EVar "sliceLines") (EVar "text")) (EApp (EVar "locLine") (EVar "loc"))) (EApp (EVar "locLine") (EVar "loc")))) (DoLet false false (PVar "after") (EApp (EApp (EApp (EVar "stringSlice") (EApp (EApp (EVar "min") (EApp (EVar "stringLength") (EVar "head"))) (EBinOp "+" (EApp (EVar "locCol") (EVar "loc")) (EApp (EVar "stringLength") (EFieldAccess (EVar "s") "syName"))))) (EApp (EVar "stringLength") (EVar "head"))) (EVar "head"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString ":"))) (EApp (EVar "trim") (EVar "after"))) (EFieldAccess (EVar "s") "syLast") (EApp (EVar "locLine") (EVar "loc"))))))
(DTypeSig true "declarationText" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyCon "String"))))
(DFunDef false "declarationText" ((PVar "snap") (PVar "s")) (EBlock (DoLet false false (PCon "Site" (PVar "path") PWild) (EFieldAccess (EVar "s") "sySite")) (DoLet false false (PVar "rows") (EIf (EApp (EVar "isMemberKind") (EFieldAccess (EVar "s") "syKind")) (EListLit (ETuple (EFieldAccess (EVar "s") "syFirst") (EFieldAccess (EVar "s") "syLast"))) (EApp (EVar "unique") (EApp (EVar "sort") (EFieldAccess (EVar "s") "syRows"))))) (DoExpr (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "a") (PVar "b"))) (EApp (EApp (EApp (EVar "sliceLines") (EApp (EApp (EVar "linesOf") (EVar "snap")) (EVar "path"))) (EVar "a")) (EVar "b")))) (EVar "rows"))))))
(DTypeSig false "sliceLines" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "sliceLines" ((PVar "rows") (PVar "first") (PVar "last")) (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EVar "filterMap") (ELam ((PVar "n")) (EApp (EApp (EVar "arrayAt") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rows")))) (ERangeList (EVar "first") (EVar "last") true))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "get" false "arrayAt"))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "DerivedProject" true) (mem "deriveProject" false) (mem "projectDirOf" false))))
(DUse false (UseGroup ("driver" "module_mint") ((mem "canonicalPathIds" false))))
(DUse false (UseGroup ("driver" "import_edges") ((mem "importSpellings" false) (mem "rekeyImports" false))))
(DUse false (UseGroup ("driver" "import_spelling") ((mem "moduleFileOf" false))))
(DUse false (UseGroup ("driver" "project_manifest") ((mem "readDeps" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true) (mem "binopDispatchMethod" false) (mem "locLine" false) (mem "unopMethod" false))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "moduleQualifier" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseWithPositionsOptPairs" false))))
(DUse false (UseGroup ("frontend" "resolve_builtins") ((mem "builtInEffects" false) (mem "primitiveConstructors" false) (mem "primitiveTypes" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "entries" false "hmEntries") (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "keys" false "hmKeys") (mem "new" false "hmNew") (mem "deleteInPlace" false "hmRemove") (mem "values" false "hmValues"))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "head" false) (mem "indexed" false) (mem "last" false) (mem "reverse" false) (mem "sort" false) (mem "sortOn" false) (mem "take" false) (mem "unique" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "endsWith" false) (mem "join" false) (mem "lines" false "textLines") (mem "split" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "toLower" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "dirOf" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "manifestThere" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "offsetToSourcePosition" false) (mem "sourcePositionToOffset" false) (mem "utf16PositionToOffset" false))))
(DUse false (UseGroup ("tools" "index_entry") ((mem "ExternalUse" true) (mem "Extra" true))))
(DUse false (UseGroup ("tools" "index_store") ((mem "Store" false) (mem "loadEntry" false) (mem "openStore" false) (mem "pruneStore" false) (mem "saveEntry" false))))
(DUse false (UseGroup ("tools" "load_reach") ((mem "reachLines" false))))
(DUse false (UseGroup ("tools" "packed_index") ((mem "PackedIndex" false) (mem "assemble" false) (mem "bindersAtToken" false) (mem "defsOf" false) (mem "importSitesOf" false) (mem "looseUsesNamed" false) (mem "looseUsesOf" false) (mem "packFile" false) (mem "usesOf" false))))
(DUse false (UseGroup ("tools" "repo_listing") ((mem "ignoredWithoutSources" false))))
(DUse false (UseGroup ("tools" "refindex_data") ((mem "DeclForm" true) (mem "Declared" true) (mem "ImplSite" true) (mem "LooseUse" true) (mem "RefIndex" true))))
(DUse false (UseGroup ("tools" "refindex_held") ((mem "SymbolSources" true) (mem "Held" false) (mem "buildSymbolIndex" false))))
(DUse false (UseGroup ("tools" "refindex_module") ((mem "doctestDecls" false))))
(DUse false (UseGroup ("tools" "refindex_order") ((mem "enumerateWithin" false))))
(DUse false (UseGroup ("tools" "refindex_walk") ((mem "binaryKey" false) (mem "unaryKey" false))))
(DUse false (UseGroup ("tools" "refindex_keys") ((mem "mkKey" false) (mem "nsCtor" false) (mem "nsEffect" false) (mem "nsField" false) (mem "nsMethod" false) (mem "nsTy" false))))
(DUse true (UseGroup ("tools" "source_tokens") ((mem "Tok" true) (mem "identifierTokens" false))))
(DUse true (UseGroup ("tools" "doctest_code") ((mem "codeTokens" false))))
(DUse false (UseGroup ("tools" "name_places") ((mem "isUpperName" false))))
(DUse false (UseGroup ("tools" "doctest_code") ((mem "codeRecordHeads" false) (mem "doctestSources" false) (mem "doctestTokens" false) (mem "withDoctests" false))))
(DUse false (UseGroup ("tools" "source_tokens") ((mem "identifierTokens" false) (mem "identifiersAmong" false) (mem "lastLineFrom" false) (mem "linesBelow" false))))
(DUse false (UseGroup ("tools" "token_account") ((mem "accountFile" false) (mem "applyMoves" false) (mem "memberTokens" false) (mem "newAccounts" false) (mem "placeKey" false))))
(DData Public "Source" () ((variant "Source" (ConNamed (field "scPath" (TyCon "String")) (field "scModule" (TyCon "String")) (field "scText" (TyCon "String")) (field "scLibrary" (TyCon "Bool"))))) ())
(DData Abstract "Snapshot" () ((variant "Snapshot" (ConNamed (field "snId" (TyCon "String")) (field "snRoot" (TyCon "String")) (field "snIndex" (TyCon "PackedIndex")) (field "snImpls" (TyApp (TyCon "List") (TyCon "ImplSite"))) (field "snImports" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "snSources" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Source"))) (field "snByReal" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "snSymbols" (TyApp (TyCon "Array") (TyCon "Symbol"))) (field "snByKey" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Symbol")))) (field "snUnparsed" (TyApp (TyCon "List") (TyCon "String"))) (field "snOthers" (TyApp (TyCon "List") (TyCon "String"))) (field "snDependents" (TyApp (TyCon "List") (TyCon "String"))) (field "snWhole" (TyCon "Bool")) (field "snAliases" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "snRenames" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "snLeft" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Site")))) (field "snExampleLeft" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Site")))) (field "snFiles" (TyCon "Files")) (field "snWritten" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))))) (field "snChecks" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Checked"))) (field "snReaders" (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Site"))))) (field "snLines" (TyApp (TyCon "Recent") (TyApp (TyCon "Array") (TyCon "String")))) (field "snTokens" (TyApp (TyCon "Recent") (TyApp (TyCon "List") (TyCon "Tok")))) (field "snHeads" (TyApp (TyCon "Recent") (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyCon "Tok")))) (field "snChars" (TyApp (TyCon "Recent") (TyCon "Text"))) (field "snKept" (TyCon "Kept"))))) ())
(DData Private "Kept" () ((variant "Kept" (ConNamed (field "kpGround" (TyCon "String")) (field "kpIndexed" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Held"))) (field "kpExtras" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Extra"))) (field "kpWalked" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "kpStore" (TyApp (TyCon "Option") (TyCon "Store"))) (field "kpOwed" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Held") (TyCon "Extra"))))) (field "kpPaths" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))) (field "kpListed" (TyApp (TyCon "Ref") (TyCon "String")))))) ())
(DTypeSig false "newKept" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Store")) (TyCon "Kept"))))
(DFunDef false "newKept" ((PVar "ground") (PVar "store")) (ERecordCreate "Kept" ((fa "kpGround" (EVar "ground")) (fa "kpIndexed" (EApp (EVar "hmNew") (ELit LUnit))) (fa "kpExtras" (EApp (EVar "hmNew") (ELit LUnit))) (fa "kpWalked" (EApp (EVar "Ref") (EListLit))) (fa "kpStore" (EVar "store")) (fa "kpOwed" (EApp (EVar "Ref") (EListLit))) (fa "kpPaths" (EApp (EVar "Ref") (EVar "None"))) (fa "kpListed" (EApp (EVar "Ref") (ELit (LString "")))))))
(DTypeSig false "forgetGone" (TyFun (TyCon "Kept") (TyFun (TyCon "Files") (TyCon "Unit"))))
(DFunDef false "forgetGone" ((PVar "kept") (PVar "files")) (EBlock (DoLet false false (PVar "paths") (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (EFieldAccess (EVar "f") "gaPath"))) (EFieldAccess (EVar "files") "flRows"))) (DoLet false false (PVar "listed") (EApp (EVar "hashStringHex") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "paths")))) (DoExpr (EIf (EBinOp "/=" (EVar "listed") (EUnOp "!" (EFieldAccess (EVar "kept") "kpListed"))) (EBlock (DoLet false false (PVar "present") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (ELit LUnit)) (EVar "present")))) (EVar "paths"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "path")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "present"))) (EBlock (DoExpr (EApp (EApp (EVar "hmRemove") (EVar "path")) (EFieldAccess (EVar "kept") "kpIndexed"))) (DoExpr (EApp (EApp (EVar "hmRemove") (EVar "path")) (EFieldAccess (EVar "kept") "kpExtras")))) (ELit LUnit)))) (EBinOp "++" (EApp (EVar "hmKeys") (EFieldAccess (EVar "kept") "kpIndexed")) (EApp (EVar "hmKeys") (EFieldAccess (EVar "kept") "kpExtras"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "kept") "kpListed")) (EVar "listed"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "kept") "kpPaths")) (EApp (EVar "Some") (EVar "paths"))))) (ELit LUnit)))))
(DTypeAlias false "StoreFor" () (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Store"))))))
(DTypeSig false "keptFromStore" (TyFun (TyCon "StoreFor") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Files") (TyEffect ("IO") None (TyCon "Kept"))))))
(DFunDef false "keptFromStore" ((PVar "storeFor") (PVar "ground") (PVar "files")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EDictApp "count") (ELam ((PVar "f")) (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "f") "gaLibrary")) (EApp (EVar "isSome") (EFieldAccess (EVar "f") "gaText"))))) (EFieldAccess (EVar "files") "flRows"))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "newKept") (EApp (EVar "groundKey") (EVar "ground"))) (EApp (EApp (EVar "storeFor") (EVar "ground")) (EVar "own")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "store")) (EApp (EApp (EDictApp "each") (ELam ((PVar "f")) (EBlock (DoLet false false (PVar "found") (EApp (EApp (EMethodRef "andThen") (EFieldAccess (EVar "f") "gaText")) (ELam ((PVar "text")) (EApp (EApp (EApp (EVar "loadEntry") (EVar "store")) (EFieldAccess (EVar "f") "gaPath")) (EApp (EVar "hashStringHex") (EVar "text")))))) (DoExpr (EMatch (EVar "found") (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PTuple (PVar "held") (PVar "extra"))) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "f") "gaPath")) (EVar "held")) (EFieldAccess (EVar "kept") "kpIndexed"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "f") "gaPath")) (EVar "extra")) (EFieldAccess (EVar "kept") "kpExtras")))))))))) (EFieldAccess (EVar "files") "flRows")))) (EApp (EMethodRef "toList") (EFieldAccess (EVar "kept") "kpStore")))) (DoExpr (EVar "kept"))))
(DTypeSig false "oweWalked" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Snapshot") (TyCon "Unit"))))
(DFunDef false "oweWalked" ((PVar "buffers") (PVar "snap")) (EBlock (DoLet false false (PVar "kept") (EFieldAccess (EVar "snap") "snKept")) (DoLet false false (PVar "open") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "real")) (EApp (EApp (EVar "hmGet") (EVar "real")) (EFieldAccess (EVar "snap") "snByReal")))) (EVar "buffers"))) (DoExpr (EIf (EApp (EVar "isSome") (EFieldAccess (EVar "kept") "kpStore")) (EApp (EApp (EDictApp "each") (ELam ((PVar "path")) (EMatch (ETuple (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "kept") "kpIndexed")) (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "kept") "kpExtras"))) (arm (PTuple (PCon "Some" (PVar "held")) (PCon "Some" (PVar "extra"))) ((GBool (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "isPrelude") (EVar "snap")) (EVar "path")) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "path")))) (EVar "open")))))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "kept") "kpOwed")) (EBinOp "::" (ETuple (EVar "path") (EVar "held") (EVar "extra")) (EUnOp "!" (EFieldAccess (EVar "kept") "kpOwed"))))) (arm PWild () (ELit LUnit))))) (EUnOp "!" (EFieldAccess (EVar "kept") "kpWalked"))) (ELit LUnit)))))
(DTypeSig true "flushStores" (TyFun (TyCon "Session") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "flushStores" ((PVar "session")) (EApp (EApp (EDictApp "each") (ELam ((PVar "snap")) (EBlock (DoLet false false (PVar "kept") (EFieldAccess (EVar "snap") "snKept")) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "store")) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "path") (PVar "held") (PVar "extra"))) (EApp (EApp (EApp (EApp (EVar "saveEntry") (EVar "store")) (EVar "path")) (EVar "held")) (EVar "extra")))) (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "kept") "kpOwed"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "kept") "kpOwed")) (EListLit))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "pruneStore") (EVar "store"))) (EApp (EMethodRef "toList") (EUnOp "!" (EFieldAccess (EVar "kept") "kpPaths"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "kept") "kpPaths")) (EVar "None")))))) (EApp (EMethodRef "toList") (EFieldAccess (EVar "kept") "kpStore"))))))) (EUnOp "!" (EVar "session"))))
(DTypeSig false "isPrelude" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isPrelude" ((PVar "snap") (PVar "path")) (EApp (EApp (EDictApp "any") (ELam ((PVar "s")) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "s") "scModule") (ELit (LString "core"))) (EBinOp "==" (EFieldAccess (EVar "s") "scModule") (ELit (LString "runtime")))))) (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "snap") "snSources"))))
(DTypeSig false "groundOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Files") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "groundOf" ((PVar "stdlibDir") (PVar "root") (PVar "files")) (EBinOp "::" (EVar "stdlibDir") (EBinOp "::" (EVar "root") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "path") (PVar "text"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "hashStringHex") (EVar "text")))) (ELit (LString ""))))) (EFieldAccess (EVar "files") "flManifests")))))
(DTypeSig false "groundKey" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "groundKey" ((PVar "ground")) (EApp (EVar "hashStringHex") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "ground"))))
(DTypeSig false "placeOf" (TyFun (TyCon "String") (TyFun (TyCon "Gathered") (TyCon "String"))))
(DFunDef false "placeOf" ((PVar "mid") (PVar "f")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "f") "gaReal"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "f") "gaPackage") "pkRoot"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EFieldAccess (EVar "f") "gaLibrary")))) (ELit (LString ""))))
(DData Public "Checked" () ((variant "Checked" (ConNamed (field "ckLoaded" (TyCon "Bool")) (field "ckFound" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))) (field "ckValueMains" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "checkedOnce" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyCon "Checked"))) (TyEffect () (Some "e") (TyCon "Checked"))))))
(DFunDef false "checkedOnce" ((PVar "snap") (PVar "key") (PVar "check")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "snap") "snChecks")) (arm (PCon "Some" (PVar "held")) () (EVar "held")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "found") (EApp (EVar "check") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "key")) (EVar "found")) (EFieldAccess (EVar "snap") "snChecks"))) (DoExpr (EVar "found"))))))
(DTypeSig true "wasChecked" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "wasChecked" ((PVar "snap") (PVar "key")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "snap") "snChecks"))))
(DTypeSig true "secondPaths" (TyFun (TyCon "Snapshot") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "secondPaths" ((PVar "snap")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "path") (PVar "real"))) (EMatch (EApp (EApp (EVar "hmGet") (EVar "real")) (EFieldAccess (EVar "snap") "snByReal")) (arm (PCon "Some" (PVar "held")) ((GBool (EBinOp "/=" (EVar "held") (EVar "path")))) (EApp (EVar "Some") (ETuple (EVar "path") (EVar "held")))) (arm PWild () (EVar "None"))))) (EFieldAccess (EFieldAccess (EVar "snap") "snFiles") "flSecond")))
(DTypeSig true "writtenImports" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "writtenImports" ((PVar "snap") (PVar "path")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "snap") "snWritten"))))
(DTypeSig true "manifests" (TyFun (TyCon "Snapshot") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "manifests" ((PVar "snap")) (EFieldAccess (EFieldAccess (EVar "snap") "snFiles") "flManifests"))
(DTypeAlias false "Recent" ("a") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyVar "a")))))
(DTypeSig false "recall" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "Recent") (TyVar "a")) (TyFun (TyFun (TyCon "String") (TyVar "a")) (TyFun (TyCon "String") (TyVar "a"))))))
(DFunDef false "recall" ((PVar "snap") (PVar "recent") (PVar "make") (PVar "path")) (EMatch (EUnOp "!" (EVar "recent")) (arm (PCon "Some" (PTuple (PVar "held") (PVar "value"))) ((GBool (EBinOp "==" (EVar "held") (EVar "path")))) (EVar "value")) (arm PWild () (EBlock (DoLet false false (PVar "value") (EApp (EVar "make") (EApp (EApp (EVar "textOf") (EVar "snap")) (EVar "path")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "recent")) (EApp (EVar "Some") (ETuple (EVar "path") (EVar "value"))))) (DoExpr (EVar "value"))))))
(DTypeSig true "snapshotId" (TyFun (TyCon "Snapshot") (TyCon "String")))
(DFunDef false "snapshotId" ((PVar "snap")) (EFieldAccess (EVar "snap") "snId"))
(DTypeSig true "snapshotRoot" (TyFun (TyCon "Snapshot") (TyCon "String")))
(DFunDef false "snapshotRoot" ((PVar "snap")) (EFieldAccess (EVar "snap") "snRoot"))
(DData Public "Coverage" () ((variant "Coverage" (ConNamed (field "cvUnparsed" (TyApp (TyCon "List") (TyCon "String"))) (field "cvOthers" (TyApp (TyCon "List") (TyCon "String"))) (field "cvDependents" (TyApp (TyCon "List") (TyCon "String"))) (field "cvWhole" (TyCon "Bool")) (field "cvSkipped" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "coverageOf" (TyFun (TyCon "Snapshot") (TyCon "Coverage")))
(DFunDef false "coverageOf" ((PVar "snap")) (ERecordCreate "Coverage" ((fa "cvUnparsed" (EFieldAccess (EVar "snap") "snUnparsed")) (fa "cvOthers" (EFieldAccess (EVar "snap") "snOthers")) (fa "cvDependents" (EFieldAccess (EVar "snap") "snDependents")) (fa "cvWhole" (EFieldAccess (EVar "snap") "snWhole")) (fa "cvSkipped" (EFieldAccess (EFieldAccess (EVar "snap") "snFiles") "flSkipped")))))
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
(DTypeSig true "othersWith" (TyFun (TyCon "Snapshot") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "othersWith" ((PVar "snap") (PVar "holds")) (EBlock (DoLet false true (PVar "closed") (ELam ((PVar "dir")) (EApp (EVar "manifestThere") (EVar "dir")))) (DoLet false true (PVar "accepted") (ELam ((PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "text")) () (EApp (EVar "holds") (EVar "text"))) (arm (PCon "Err" PWild) () (EVar "False"))))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "dir")) (EApp (EApp (EDictApp "any") (EVar "accepted")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "enumerateWithin") (EVar "walkLimit")) (EVar "closed")) (EVar "dir")))))) (EFieldAccess (EVar "snap") "snOthers")))))
(DTypeSig true "hasIdentifier" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "hasIdentifier" ((PVar "word") (PVar "text")) (EBinOp "&&" (EApp (EApp (EVar "contains") (EVar "word")) (EVar "text")) (EApp (EApp (EDictApp "any") (ELam ((PVar "t")) (EBinOp "==" (EFieldAccess (EVar "t") "tkText") (EVar "word")))) (EApp (EVar "identifierTokens") (EVar "text")))))
(DTypeSig true "openSnapshot" (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Snapshot"))))))
(DFunDef false "openSnapshot" ((PVar "session") (PVar "stdlibDir") (PVar "path")) (EApp (EApp (EApp (EVar "snapshotOf") (EVar "session")) (EVar "stdlibDir")) (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "path"))))
(DTypeSig true "rootOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "rootOf" ((PVar "stdlibDir") (PVar "path")) (EBlock (DoLet false false (PVar "entry") (EMatch (EApp (EVar "listDir") (EVar "path")) (arm (PCon "Ok" PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "/main.mdk")))) (arm (PCon "Err" PWild) () (EVar "path")))) (DoExpr (EApp (EVar "projectDirOf") (EApp (EApp (EVar "deriveProject") (EVar "stdlibDir")) (EVar "entry"))))))
(DTypeSig false "snapshotOf" (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Snapshot"))))))
(DFunDef false "snapshotOf" ((PVar "session") (PVar "stdlibDir") (PVar "root")) (EApp (EApp (EApp (EApp (EVar "snapshotWith") (EApp (EApp (EVar "openStore") (EVar "stdlibDir")) (EVar "root"))) (EVar "session")) (EVar "stdlibDir")) (EVar "root")))
(DTypeSig false "snapshotWith" (TyFun (TyCon "StoreFor") (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Snapshot")))))))
(DFunDef false "snapshotWith" ((PVar "storeFor")) (EApp (EApp (EVar "snapshotFrom") (EVar "storeFor")) (EListLit)))
(DTypeSig true "snapshotOver" (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyCon "Snapshot")))))))
(DFunDef false "snapshotOver" ((PVar "session") (PVar "stdlibDir") (PVar "root") (PVar "buffers")) (EApp (EApp (EApp (EApp (EApp (EVar "snapshotFrom") (EApp (EApp (EVar "openStore") (EVar "stdlibDir")) (EVar "root"))) (EVar "buffers")) (EVar "session")) (EVar "stdlibDir")) (EVar "root")))
(DTypeSig false "snapshotFrom" (TyFun (TyCon "StoreFor") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Snapshot"))))))))
(DFunDef false "snapshotFrom" ((PVar "storeFor") (PVar "buffers") (PVar "session") (PVar "stdlibDir") (PVar "root")) (EBlock (DoLet false false (PVar "files") (EApp (EApp (EApp (EVar "gatherWhole") (EVar "buffers")) (EVar "stdlibDir")) (EVar "root"))) (DoLet false false (PVar "id") (EApp (EApp (EVar "digestOf") (EVar "root")) (EVar "files"))) (DoLet false true (PVar "isSame") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "files") "flWhole") (EBinOp "==" (EFieldAccess (EVar "s") "snId") (EVar "id"))) (EBinOp "==" (EFieldAccess (EVar "s") "snRoot") (EVar "root"))))) (DoExpr (EMatch (EApp (EApp (EDictApp "find") (EVar "isSame")) (EUnOp "!" (EVar "session"))) (arm (PCon "Some" (PVar "snap")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "session")) (EBinOp "::" (EVar "snap") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EBinOp "/=" (EFieldAccess (EVar "s") "snId") (EVar "id")))) (EUnOp "!" (EVar "session")))))) (DoExpr (EVar "snap")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "ground") (EApp (EApp (EApp (EVar "groundOf") (EVar "stdlibDir")) (EVar "root")) (EVar "files"))) (DoLet false false (PVar "kept") (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "s")) (EBinOp "==" (EFieldAccess (EVar "s") "snRoot") (EVar "root")))) (EUnOp "!" (EVar "session"))) (arm (PCon "Some" (PVar "old")) ((GBool (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "old") "snKept") "kpGround") (EApp (EVar "groundKey") (EVar "ground"))))) (EFieldAccess (EVar "old") "snKept")) (arm PWild () (EApp (EApp (EApp (EVar "keptFromStore") (EVar "storeFor")) (EVar "ground")) (EVar "files"))))) (DoExpr (EApp (EApp (EVar "forgetGone") (EVar "kept")) (EVar "files"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "session")) (EApp (EApp (EVar "take") (EBinOp "-" (EVar "keptSnapshots") (ELit (LInt 1)))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EBinOp "/=" (EFieldAccess (EVar "s") "snRoot") (EVar "root")))) (EUnOp "!" (EVar "session")))))) (DoLet false false (PVar "snap") (EApp (EApp (EApp (EApp (EApp (EVar "buildSnapshot") (EVar "stdlibDir")) (EVar "root")) (EVar "id")) (EVar "files")) (EVar "kept"))) (DoExpr (EApp (EApp (EVar "oweWalked") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "buffers"))) (EVar "snap"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "session")) (EBinOp "::" (EVar "snap") (EUnOp "!" (EVar "session"))))) (DoExpr (EVar "snap"))))))))
(DTypeSig true "isCurrent" (TyFun (TyCon "String") (TyFun (TyCon "Snapshot") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "isCurrent" ((PVar "stdlibDir") (PVar "snap")) (EBlock (DoLet false false (PVar "files") (EApp (EApp (EApp (EApp (EVar "gatherFiles") (EFieldAccess (EFieldAccess (EVar "snap") "snFiles") "flSkipped")) (EListLit)) (EVar "stdlibDir")) (EFieldAccess (EVar "snap") "snRoot"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "digestOf") (EFieldAccess (EVar "snap") "snRoot")) (EVar "files")) (EFieldAccess (EVar "snap") "snId")))))
(DTypeSig true "withTexts" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyCon "Snapshot") (TyEffect ("IO") None (TyCon "Snapshot"))))))
(DFunDef false "withTexts" ((PVar "stdlibDir") (PVar "texts") (PVar "snap")) (EBlock (DoLet false true (PVar "edited") (ELam ((PVar "f")) (EMatch (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "f") "gaPath")) (EVar "texts")) (arm (PCon "Some" (PVar "text")) () (ERecordUpdate (EVar "f") ((fa "gaText" (EApp (EVar "Some") (EVar "text")))))) (arm (PCon "None") () (EVar "f"))))) (DoLet false false (PVar "rows") (EApp (EApp (EMethodRef "map") (EVar "edited")) (EFieldAccess (EFieldAccess (EVar "snap") "snFiles") "flRows"))) (DoLet false false (PVar "files") (ERecordUpdate (EFieldAccess (EVar "snap") "snFiles") ((fa "flRows" (EVar "rows"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "buildSnapshot") (EVar "stdlibDir")) (EFieldAccess (EVar "snap") "snRoot")) (EApp (EApp (EVar "digestOf") (EFieldAccess (EVar "snap") "snRoot")) (EVar "files"))) (EVar "files")) (EFieldAccess (EVar "snap") "snKept")))))
(DData Private "Package" () ((variant "Package" (ConNamed (field "pkRoot" (TyCon "String")) (field "pkDeps" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))) ())
(DData Private "Gathered" () ((variant "Gathered" (ConNamed (field "gaPath" (TyCon "String")) (field "gaReal" (TyCon "String")) (field "gaPackage" (TyCon "Package")) (field "gaLibrary" (TyCon "Bool")) (field "gaText" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DData Private "Files" () ((variant "Files" (ConNamed (field "flRows" (TyApp (TyCon "List") (TyCon "Gathered"))) (field "flSecond" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "flReach" (TyApp (TyCon "List") (TyCon "String"))) (field "flOthers" (TyApp (TyCon "List") (TyCon "String"))) (field "flDependents" (TyApp (TyCon "List") (TyCon "String"))) (field "flManifests" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "flWhole" (TyCon "Bool")) (field "flDeps" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "flSkipped" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "gatherWhole" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Files"))))))
(DFunDef false "gatherWhole" ((PVar "buffers") (PVar "stdlibDir") (PVar "root")) (EBlock (DoLet false false (PVar "files") (EApp (EApp (EApp (EApp (EVar "gatherFiles") (EListLit)) (EVar "buffers")) (EVar "stdlibDir")) (EVar "root"))) (DoExpr (EIf (EFieldAccess (EVar "files") "flWhole") (EVar "files") (EMatch (EApp (EApp (EDictApp "flatMap") (EVar "ignoredWithoutSources")) (EBinOp "::" (EVar "root") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EFieldAccess (EVar "files") "flDeps")))) (arm (PList) () (EVar "files")) (arm (PVar "skipped") () (EApp (EApp (EApp (EApp (EVar "gatherFiles") (EVar "skipped")) (EVar "buffers")) (EVar "stdlibDir")) (EVar "root"))))))))
(DTypeSig false "gatherFiles" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Files")))))))
(DFunDef false "gatherFiles" ((PVar "skipped") (PVar "buffers") (PVar "stdlibDir") (PVar "root")) (EBlock (DoLet false false (PVar "leftOut") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "dir")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (ELit LUnit)) (EVar "leftOut")))) (EVar "skipped"))) (DoLet false true (PVar "isSkipped") (ELam ((PVar "real")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "leftOut"))))) (DoLet false false (PVar "texts") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "real") (PVar "text"))) (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (EVar "text")) (EVar "texts")))) (EVar "buffers"))) (DoLet false false (PVar "own") (ERecordCreate "Package" ((fa "pkRoot" (EVar "root")) (fa "pkDeps" (EApp (EVar "readDeps") (EVar "root")))))) (DoLet false false (PVar "deps") (EApp (EApp (EVar "dependencyPackages") (EListLit (EApp (EVar "canonicalOrSelf") (EVar "root")))) (EFieldAccess (EVar "own") "pkDeps"))) (DoLet false false (PVar "library") (ERecordCreate "Package" ((fa "pkRoot" (EVar "stdlibDir")) (fa "pkDeps" (EListLit))))) (DoLet false false (PVar "seen") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "whole") (EApp (EVar "Ref") (EVar "True"))) (DoLet false false (PVar "others") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "second") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "isDependency") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (DoExpr (EApp (EApp (EDictApp "any") (ELam ((PVar "p")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "p") "pkRoot")) (EVar "real")))) (EVar "deps")))))) (DoLet false false (PVar "libraryReal") (EApp (EVar "canonicalOrSelf") (EVar "stdlibDir"))) (DoLet false false (PVar "isOther") (ELam ((PVar "dir")) (EIf (EBinOp "&&" (EApp (EVar "manifestThere") (EVar "dir")) (EApp (EVar "not") (EApp (EVar "isDependency") (EVar "dir")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "others")) (EBinOp "::" (EVar "dir") (EUnOp "!" (EVar "others"))))) (DoExpr (EVar "True"))) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (DoExpr (EBinOp "||" (EBinOp "==" (EVar "real") (EVar "libraryReal")) (EApp (EVar "isSkipped") (EVar "real")))))))) (DoLet false false (PVar "onDisk") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "filesOf") (EVar "texts")) (EVar "seen")) (EVar "second")) (EVar "whole")) (EVar "isOther")) (EVar "False")) (EVar "own"))) (DoLet false false (PVar "read") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "filesOf") (EVar "texts")) (EVar "seen")) (EVar "second")) (EVar "whole")) (ELam ((PVar "dir")) (EBinOp "&&" (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "skipped"))) (EApp (EVar "isSkipped") (EApp (EVar "canonicalOrSelf") (EVar "dir")))))) (EVar "True"))) (EBinOp "++" (EVar "deps") (EListLit (EVar "library"))))) (DoLet false false (PTuple (PVar "reach") (PVar "reachedAll")) (EApp (EApp (EApp (EApp (EVar "reachLines") (EVar "walkLimit")) (EVar "isSkipped")) (ELam ((PVar "real")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "seen"))))) (EBinOp "::" (EVar "root") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EFieldAccess (EVar "p") "pkRoot"))) (EVar "deps")) (EListLit (EVar "stdlibDir")))))) (DoLet false false (PVar "unsaved") (EApp (EApp (EMethodRef "filterMap") (EApp (EApp (EApp (EVar "unsavedFile") (EVar "seen")) (EApp (EVar "reverse") (EUnOp "!" (EVar "others")))) (EVar "own"))) (EVar "buffers"))) (DoLet false false (PVar "project") (EBinOp "++" (EVar "onDisk") (EVar "unsaved"))) (DoLet false false (PVar "nested") (EApp (EApp (EApp (EApp (EVar "allNested") (EVar "whole")) (EVar "isDependency")) (EApp (EVar "canonicalOrSelf") (EVar "root"))) (EApp (EVar "reverse") (EUnOp "!" (EVar "others"))))) (DoExpr (ERecordCreate "Files" ((fa "flRows" (EBinOp "++" (EVar "project") (EVar "read"))) (fa "flSecond" (EApp (EVar "reverse") (EUnOp "!" (EVar "second")))) (fa "flReach" (EVar "reach")) (fa "flOthers" (EApp (EVar "reverse") (EUnOp "!" (EVar "others")))) (fa "flDependents" (EApp (EApp (EMethodRef "filter") (EApp (EVar "dependsOn") (EVar "root"))) (EVar "nested"))) (fa "flManifests" (EApp (EApp (EMethodRef "map") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml")))) (DoExpr (ETuple (EVar "path") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "toOption") (EApp (EVar "readFile") (EVar "path"))))))))) (EBinOp "::" (EVar "root") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EFieldAccess (EVar "p") "pkRoot"))) (EVar "deps")) (EVar "nested"))))) (fa "flWhole" (EBinOp "&&" (EUnOp "!" (EVar "whole")) (EVar "reachedAll"))) (fa "flDeps" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "p")) (EFieldAccess (EVar "p") "pkDeps"))) (EBinOp "::" (EVar "own") (EVar "deps")))) (fa "flSkipped" (EVar "skipped")))))))
(DTypeSig false "allNested" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "allNested" ((PVar "whole") (PVar "isDependency") (PVar "own") (PVar "dirs")) (EBlock (DoLet false false (PVar "met") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "own")) (ELit LUnit)) (EVar "met"))) (DoLet false true (PVar "isNew") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (DoLet false false (PVar "new") (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "met")))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ELit LUnit)) (EVar "met"))) (DoExpr (EVar "new"))))) (DoLet false true (PVar "below") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "found") (EApp (EVar "Ref") (EListLit))) (DoLet false true (PVar "closed") (ELam ((PVar "sub")) (EIf (EApp (EVar "manifestThere") (EMethodRef "sub")) (EBlock (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "isDependency") (EMethodRef "sub"))) (EApp (EApp (EVar "$setRef") (EVar "found")) (EBinOp "::" (EMethodRef "sub") (EUnOp "!" (EVar "found")))) (ELit LUnit))) (DoExpr (EVar "True"))) (EVar "False")))) (DoLet false false (PTuple PWild (PVar "complete")) (EApp (EApp (EApp (EVar "enumerateWithin") (EVar "walkLimit")) (EVar "closed")) (EVar "dir"))) (DoExpr (EIf (EApp (EVar "not") (EVar "complete")) (EApp (EApp (EVar "$setRef") (EVar "whole")) (EVar "False")) (ELit LUnit))) (DoExpr (EBinOp "::" (EVar "dir") (EApp (EApp (EDictApp "flatMap") (EVar "below")) (EApp (EApp (EMethodRef "filter") (EVar "isNew")) (EApp (EVar "reverse") (EUnOp "!" (EVar "found")))))))))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EVar "below")) (EApp (EApp (EMethodRef "filter") (EVar "isNew")) (EVar "dirs"))))))
(DTypeSig false "dependsOn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "dependsOn" ((PVar "root") (PVar "dir")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (DoExpr (EApp (EApp (EDictApp "any") (ELam ((PVar "p")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "p") "pkRoot")) (EVar "real")))) (EApp (EApp (EVar "dependencyPackages") (EListLit (EApp (EVar "canonicalOrSelf") (EVar "dir")))) (EApp (EVar "readDeps") (EVar "dir")))))))
(DTypeSig false "dependencyPackages" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Package"))))))
(DFunDef false "dependencyPackages" (PWild (PList)) (EListLit))
(DFunDef false "dependencyPackages" ((PVar "seen") (PCons (PTuple PWild (PVar "dir")) (PVar "rest"))) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "real")))) (EVar "seen")) (EApp (EApp (EVar "dependencyPackages") (EVar "seen")) (EVar "rest")) (EBlock (DoLet false false (PVar "found") (ERecordCreate "Package" ((fa "pkRoot" (EVar "dir")) (fa "pkDeps" (EApp (EVar "readDeps") (EVar "dir")))))) (DoExpr (EBinOp "::" (EVar "found") (EApp (EApp (EVar "dependencyPackages") (EBinOp "::" (EVar "real") (EVar "seen"))) (EBinOp "++" (EVar "rest") (EFieldAccess (EVar "found") "pkDeps"))))))))))
(DTypeSig false "unsavedFile" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Package") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Gathered"))))))))
(DFunDef false "unsavedFile" ((PVar "seen") (PVar "others") (PVar "own") (PTuple (PVar "real") (PVar "text"))) (EBlock (DoLet false true (PVar "below") (ELam ((PVar "dir")) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (EVar "dir")))) (ELit (LString "/")))) (EVar "real")))) (DoExpr (EMatch (EApp (EVar "below") (EFieldAccess (EVar "own") "pkRoot")) (arm (PCon "Some" (PVar "rest")) ((GBool (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "real")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "seen")))) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "dir")) (EApp (EVar "isSome") (EApp (EVar "below") (EVar "dir"))))) (EVar "others")))))) (EApp (EVar "Some") (ERecordCreate "Gathered" ((fa "gaPath" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "own") "pkRoot"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString "")))) (fa "gaReal" (EVar "real")) (fa "gaPackage" (EVar "own")) (fa "gaLibrary" (EVar "False")) (fa "gaText" (EApp (EVar "Some") (EVar "text"))))))) (arm PWild () (EVar "None"))))))
(DTypeSig false "filesOf" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyCon "Bool") (TyFun (TyCon "Package") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Gathered")))))))))))
(DFunDef false "filesOf" ((PVar "texts") (PVar "seen") (PVar "second") (PVar "whole") (PVar "closed") (PVar "isLibrary") (PVar "pkg")) (EBlock (DoLet false false (PTuple (PVar "paths") (PVar "complete")) (EApp (EApp (EApp (EVar "enumerateWithin") (EVar "walkLimit")) (EVar "closed")) (EFieldAccess (EVar "pkg") "pkRoot"))) (DoExpr (EIf (EApp (EVar "not") (EVar "complete")) (EApp (EApp (EVar "$setRef") (EVar "whole")) (EVar "False")) (ELit LUnit))) (DoLet false false (PVar "found") (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (ETuple (EVar "path") (EApp (EVar "canonicalOrSelf") (EVar "path"))))) (EVar "paths"))) (DoLet false false (PVar "top") (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "pkg") "pkRoot"))) (DoLet false true (PVar "isOwn") (ELam ((PTuple (PVar "path") (PVar "real"))) (EBinOp "==" (EApp (EApp (EMethodRef "map") (ELam ((PVar "rest")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "top"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString ""))))) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "pkg") "pkRoot"))) (ELit (LString "/")))) (EVar "path"))) (EApp (EVar "Some") (EVar "real"))))) (DoLet false false (PVar "held") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "path") (PVar "real"))) (EIf (EApp (EVar "isOwn") (ETuple (EVar "path") (EVar "real"))) (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (EVar "path")) (EVar "held")) (ELit LUnit)))) (EVar "found"))) (DoLet false true (PVar "isSecond") (ELam ((PVar "path")) (ELam ((PVar "real")) (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "seen"))) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "path")))) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "held"))))))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "path") (PVar "real"))) (EIf (EApp (EApp (EVar "isSecond") (EVar "path")) (EVar "real")) (EBlock (DoExpr (EIf (EApp (EVar "not") (EVar "isLibrary")) (EApp (EApp (EVar "$setRef") (EVar "second")) (EBinOp "::" (ETuple (EVar "path") (EVar "real")) (EUnOp "!" (EVar "second")))) (ELit LUnit))) (DoExpr (EVar "None"))) (EIf (EBinOp "&&" (EVar "isLibrary") (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "path"))) (EVar "None") (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EApp (EVar "Some") (ERecordCreate "Gathered" ((fa "gaPath" (EVar "path")) (fa "gaReal" (EVar "real")) (fa "gaPackage" (EVar "pkg")) (fa "gaLibrary" (EVar "isLibrary")) (fa "gaText" (EMatch (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "texts")) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "Some") (EVar "text"))) (arm (PCon "None") () (EApp (EVar "toOption") (EApp (EVar "readFile") (EVar "path"))))))))))))))) (EVar "found")))))
(DTypeSig false "digestOfText" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))
(DFunDef false "digestOfText" ((PVar "text")) (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EApp (EApp (EMethodRef "map") (EVar "hashStringHex")) (EVar "text"))))
(DTypeSig false "digestOf" (TyFun (TyCon "String") (TyFun (TyCon "Files") (TyCon "String"))))
(DFunDef false "digestOf" ((PVar "root") (PVar "files")) (EApp (EVar "hashStringHex") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "::" (EApp (EVar "buildFingerprint") (ELit LUnit)) (EBinOp "::" (EVar "root") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "path") (PVar "text"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "hashStringHex") (EVar "text")))) (ELit (LString ""))))) (EFieldAccess (EVar "files") "flManifests")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "f") "gaPath"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "digestOfText") (EFieldAccess (EVar "f") "gaText")))) (ELit (LString ""))))) (EFieldAccess (EVar "files") "flRows"))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "path") (PVar "real"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EVar "real"))) (ELit (LString ""))))) (EFieldAccess (EVar "files") "flSecond"))) (EFieldAccess (EVar "files") "flReach")))))))
(DTypeSig false "buildSnapshot" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Files") (TyFun (TyCon "Kept") (TyEffect ("IO") None (TyCon "Snapshot"))))))))
(DFunDef false "buildSnapshot" ((PVar "stdlibDir") (PVar "root") (PVar "id") (PVar "files") (PVar "kept")) (EBlock (DoLet false false (PVar "roots") (EIf (EBinOp "==" (EVar "root") (EVar "stdlibDir")) (EListLit (EVar "root")) (EListLit (EVar "root") (EVar "stdlibDir")))) (DoLet false false (PVar "sources") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "byReal") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "packages") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "sites") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "idOf") (EApp (EApp (EVar "canonicalPathIds") (EFieldAccess (EVar "files") "flDeps")) (EVar "roots"))) (DoLet false false (PVar "ids") (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (ETuple (EApp (EVar "idOf") (EFieldAccess (EVar "f") "gaPath")) (EVar "f")))) (EFieldAccess (EVar "files") "flRows"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "mid") (PVar "f"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "f") "gaReal")) (EFieldAccess (EVar "f") "gaPath")) (EVar "byReal"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "f") "gaPath")) (EApp (EApp (EVar "placeOf") (EVar "mid")) (EVar "f"))) (EVar "sites"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "f") "gaPath")) (EFieldAccess (EVar "f") "gaPackage")) (EVar "packages"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "f") "gaPath")) (ERecordCreate "Source" ((fa "scPath" (EFieldAccess (EVar "f") "gaPath")) (fa "scModule" (EVar "mid")) (fa "scText" (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EFieldAccess (EVar "f") "gaText"))) (fa "scLibrary" (EFieldAccess (EVar "f") "gaLibrary"))))) (EVar "sources")))))) (EVar "ids"))) (DoLet false false (PVar "unparsed") (EApp (EVar "Ref") (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (EFieldAccess (EVar "f") "gaPath"))) (EApp (EApp (EMethodRef "filter") (EVar "unreadable")) (EFieldAccess (EVar "files") "flRows"))))) (DoLet false false (PVar "finder") (ERecordCreate "Finder" ((fa "fdLibrary" (EVar "stdlibDir")) (fa "fdSources" (EVar "sources")) (fa "fdByReal" (EVar "byReal")) (fa "fdFound" (EApp (EVar "hmNew") (ELit LUnit)))))) (DoLet false true (PVar "targetOf") (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "importTarget") (EVar "finder")) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "packages"))) (EVar "path")))) (DoLet false false (PVar "asked") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "holding") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "holds") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "holding")) (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "known") (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "kept") "kpExtras")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "extra")) () (EBinOp "&&" (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "extra") "exSite")))) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "sites"))) (EApp (EApp (EDictApp "all") (ELam ((PTuple (PVar "spelling") (PVar "was"))) (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "targetText")) (EApp (EApp (EApp (EVar "targetOf") (EVar "path")) (EFieldAccess (EVar "extra") "exEntry")) (EVar "spelling"))) (EVar "was")))) (EFieldAccess (EVar "extra") "exAsked")))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "known")) (EVar "holding"))) (DoExpr (EVar "known"))))))) (DoLet false false (PVar "tally") (EApp (EVar "newTally") (ELit LUnit))) (DoLet false false (PVar "isOwn") (ELam ((PVar "path")) (EApp (EApp (EDictApp "any") (ELam ((PVar "s")) (EApp (EVar "not") (EFieldAccess (EVar "s") "scLibrary")))) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "sources"))))) (DoLet false false (PVar "written") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "lastLines") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "belows") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "noteBelow") (ELam ((PVar "path")) (ELam ((PVar "below")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "below")) (EVar "belows"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EApp (EVar "lastLineFrom") (EVar "below"))) (EVar "lastLines"))))))) (DoLet false false (PVar "exampleSources") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "parse") (ELam ((PVar "path") (PVar "src")) (EBlock (DoLet false false (PTuple (PVar "tokens") (PVar "offsets")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "parseWithPositionsOptPairs") (EVar "src")) (EVar "tokens")) (EVar "offsets")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "unparsed")) (EBinOp "::" (EVar "path") (EUnOp "!" (EVar "unparsed"))))) (DoExpr (EVar "None")))) (arm (PCon "Some" (PTuple (PVar "decls") (PVar "positions"))) () (EBlock (DoExpr (EIf (EApp (EVar "isOwn") (EVar "path")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EApp (EVar "importSpellings") (EVar "decls"))) (EVar "written"))) (DoLet false false (PVar "examples") (EApp (EVar "doctestSources") (EVar "src"))) (DoLet false false (PVar "inExamples") (EApp (EVar "doctestTokens") (EVar "examples"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "examples")) (EVar "exampleSources"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EApp (EVar "linesOfTokens") (EVar "inExamples"))) (EFieldAccess (EVar "tally") "tlExampleLines"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EApp (EApp (EVar "withDoctests") (EVar "inExamples")) (EApp (EApp (EApp (EVar "identifiersAmong") (EVar "src")) (EVar "tokens")) (EVar "offsets")))) (EFieldAccess (EVar "tally") "tlTokens")))) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "noteBelow") (EVar "path")) (EApp (EApp (EApp (EVar "linesBelow") (EVar "src")) (EVar "tokens")) (EVar "offsets")))) (DoLet false false (PVar "entry") (EApp (EApp (EVar "isEntry") (EVar "path")) (EVar "decls"))) (DoLet false false (PVar "lookups") (EApp (EVar "Ref") (EListLit))) (DoLet false true (PVar "keyOf") (ELam ((PVar "spelling")) (EBlock (DoLet false false (PVar "found") (EApp (EApp (EApp (EVar "targetOf") (EVar "path")) (EVar "entry")) (EVar "spelling"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "lookups")) (EBinOp "::" (ETuple (EVar "spelling") (EApp (EApp (EMethodRef "map") (EVar "targetText")) (EVar "found"))) (EUnOp "!" (EVar "lookups"))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scModule"))) (EVar "found")))))) (DoLet false false (PVar "rekeyed") (EApp (EApp (EVar "rekeyImports") (EVar "keyOf")) (EVar "decls"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (ETuple (EVar "entry") (EApp (EVar "reverse") (EUnOp "!" (EVar "lookups"))))) (EVar "asked"))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "rekeyed") (EVar "positions"))))))))))) (DoLet false false (PVar "order") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "kept") "kpWalked")) (EListLit))) (DoExpr (EApp (EVar "buildSymbolIndex") (ERecordCreate "SymbolSources" ((fa "siRead" (ELam ((PVar "path")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scText"))) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "sources"))))) (fa "siParse" (EVar "parse")) (fa "siExamples" (ELam ((PVar "path")) (EApp (EVar "doctestDecls") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "exampleSources")))))) (fa "siWalked" (ELam ((PVar "whole") (PVar "rows") (PVar "path")) (EBlock (DoExpr (EIf (EVar "whole") (EApp (EApp (EApp (EVar "accountWalked") (EVar "tally")) (EVar "rows")) (EVar "path")) (ELit LUnit))) (DoLet false false (PTuple (PVar "entry") (PVar "lookups")) (EApp (EApp (EVar "optionOr") (ETuple (EVar "False") (EListLit))) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "asked")))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (ERecordCreate "Extra" ((fa "exSite" (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "sites")))) (fa "exEntry" (EVar "entry")) (fa "exAsked" (EVar "lookups")) (fa "exWritten" (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "written"))) (fa "exBelow" (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "belows"))) (fa "exLeft" (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "tally") "tlOwn"))) (fa "exExampleLines" (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "tally") "tlExampleLines"))) (fa "exPack" (EApp (EVar "packFile") (EVar "rows"))) (fa "exDeclared" (EApp (EVar "reverse") (EFieldAccess (EVar "rows") "declared"))) (fa "exImpls" (EFieldAccess (EVar "rows") "impls")) (fa "exModules" (EApp (EVar "hmEntries") (EFieldAccess (EVar "rows") "modules"))) (fa "exAliases" (EApp (EVar "hmEntries") (EFieldAccess (EVar "rows") "aliases"))) (fa "exRenames" (EApp (EVar "hmEntries") (EFieldAccess (EVar "rows") "renames"))) (fa "exExternal" (EApp (EVar "externalUses") (EVar "rows")))))) (EFieldAccess (EVar "kept") "kpExtras"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "kept") "kpWalked")) (EBinOp "::" (EVar "path") (EUnOp "!" (EFieldAccess (EVar "kept") "kpWalked"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "path") (EUnOp "!" (EVar "order")))))))) (fa "siRoots" (EVar "roots")) (fa "siProject" (EApp (EApp (EVar "idsOf") (EVar "False")) (EVar "ids"))) (fa "siLibrary" (EApp (EApp (EVar "idsOf") (EVar "True")) (EVar "ids"))) (fa "siHeld" (ELam ((PVar "path")) (EIf (EApp (EVar "holds") (EVar "path")) (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "kept") "kpIndexed")) (EVar "None")))) (fa "siKeep" (ELam ((PVar "path") (PVar "held")) (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "held")) (EFieldAccess (EVar "kept") "kpIndexed")))) (fa "siReused" (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "kept") "kpExtras")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "extra")) () (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "spellings")) (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "spellings")) (EVar "written")))) (EApp (EMethodRef "toList") (EFieldAccess (EVar "extra") "exWritten")))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "noteBelow") (EVar "path"))) (EApp (EMethodRef "toList") (EFieldAccess (EVar "extra") "exBelow")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "lines")) (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "lines")) (EFieldAccess (EVar "tally") "tlExampleLines")))) (EApp (EMethodRef "toList") (EFieldAccess (EVar "extra") "exExampleLines")))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "fileLeft") (EVar "tally")) (EVar "path"))) (EApp (EMethodRef "toList") (EFieldAccess (EVar "extra") "exLeft")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "path") (EUnOp "!" (EVar "order")))))))))))))) (DoLet false false (PVar "extras") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "path")) (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "kept") "kpExtras")))) (EApp (EVar "reverse") (EUnOp "!" (EVar "order"))))) (DoLet false false (PVar "declared") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "exDeclared"))) (EVar "extras"))) (DoExpr (EApp (EApp (EApp (EVar "addUndeclared") (EVar "declared")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "exExternal"))) (EVar "extras"))) (EVar "tally"))) (DoLet false true (PVar "lastLine") (ELam ((PVar "path")) (EApp (EApp (EVar "optionOr") (EVar "identity")) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "lastLines"))))) (DoLet false false (PVar "symbols") (EApp (EApp (EApp (EVar "symbolsOf") (EVar "sources")) (EVar "lastLine")) (EVar "declared"))) (DoLet false false (PVar "imports") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "aliases") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "renames") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "e")) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "mid") (PVar "uses"))) (EApp (EApp (EApp (EVar "hmSet") (EVar "mid")) (EVar "uses")) (EVar "imports")))) (EFieldAccess (EVar "e") "exModules"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "key") (PVar "target"))) (EApp (EApp (EApp (EVar "hmSet") (EVar "key")) (EVar "target")) (EVar "aliases")))) (EFieldAccess (EVar "e") "exAliases"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "key") (PVar "spellings"))) (EApp (EApp (EApp (EVar "hmSet") (EVar "key")) (EBinOp "++" (EVar "spellings") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "key")) (EVar "renames"))))) (EVar "renames")))) (EFieldAccess (EVar "e") "exRenames")))))) (EVar "extras"))) (DoExpr (ERecordCreate "Snapshot" ((fa "snId" (EVar "id")) (fa "snRoot" (EVar "root")) (fa "snIndex" (EApp (EVar "assemble") (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "exPack"))) (EVar "extras")))) (fa "snImpls" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "held") (PVar "e")) (EBinOp "++" (EFieldAccess (EVar "e") "exImpls") (EVar "held")))) (EListLit)) (EVar "extras"))) (fa "snImports" (EVar "imports")) (fa "snSources" (EVar "sources")) (fa "snByReal" (EVar "byReal")) (fa "snSymbols" (EApp (EVar "arrayFromList") (EVar "symbols"))) (fa "snByKey" (EApp (EVar "groupSymbols") (EVar "symbols"))) (fa "snUnparsed" (EApp (EVar "sort") (EUnOp "!" (EVar "unparsed")))) (fa "snOthers" (EFieldAccess (EVar "files") "flOthers")) (fa "snDependents" (EFieldAccess (EVar "files") "flDependents")) (fa "snAliases" (EVar "aliases")) (fa "snRenames" (EVar "renames")) (fa "snLeft" (EFieldAccess (EVar "tally") "tlLeft")) (fa "snExampleLeft" (EFieldAccess (EVar "tally") "tlExampleLeft")) (fa "snWhole" (EFieldAccess (EVar "files") "flWhole")) (fa "snFiles" (EVar "files")) (fa "snWritten" (EVar "written")) (fa "snChecks" (EApp (EVar "hmNew") (ELit LUnit))) (fa "snReaders" (EApp (EVar "hmNew") (ELit LUnit))) (fa "snLines" (EApp (EVar "Ref") (EVar "None"))) (fa "snHeads" (EApp (EVar "Ref") (EVar "None"))) (fa "snTokens" (EApp (EVar "Ref") (EVar "None"))) (fa "snChars" (EApp (EVar "Ref") (EVar "None"))) (fa "snKept" (EVar "kept")))))))
(DData Private "Tally" () ((variant "Tally" (ConNamed (field "tlFiles" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "tlTokens" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Tok")))) (field "tlLeft" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Site")))) (field "tlOwn" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Tok")))) (field "tlExampleLines" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyCon "Unit")))) (field "tlExampleLeft" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Site"))))))) ())
(DTypeSig false "newTally" (TyFun (TyCon "Unit") (TyCon "Tally")))
(DFunDef false "newTally" ((PLit LUnit)) (ERecordCreate "Tally" ((fa "tlFiles" (EApp (EVar "hmNew") (ELit LUnit))) (fa "tlTokens" (EApp (EVar "hmNew") (ELit LUnit))) (fa "tlLeft" (EApp (EVar "hmNew") (ELit LUnit))) (fa "tlOwn" (EApp (EVar "hmNew") (ELit LUnit))) (fa "tlExampleLines" (EApp (EVar "hmNew") (ELit LUnit))) (fa "tlExampleLeft" (EApp (EVar "hmNew") (ELit LUnit))))))
(DTypeSig false "accountWalked" (TyFun (TyCon "Tally") (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "accountWalked" ((PVar "tally") (PVar "rows") (PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "tally") "tlTokens")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "toks")) () (EBlock (DoExpr (EApp (EApp (EVar "hmRemove") (EVar "path")) (EFieldAccess (EVar "tally") "tlTokens"))) (DoLet false false (PVar "members") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "d")) (EApp (EVar "not") (EFieldAccess (EVar "d") "dcExact")))) (EFieldAccess (EVar "rows") "declared"))) (DoLet false false (PVar "accounts") (EApp (EVar "newAccounts") (ELit LUnit))) (DoLet false false (PVar "left") (EApp (EApp (EApp (EApp (EApp (EVar "accountFile") (EVar "accounts")) (EVar "rows")) (EVar "path")) (EVar "toks")) (EVar "members"))) (DoExpr (EApp (EApp (EVar "applyMoves") (EVar "accounts")) (EVar "rows"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "left")) (EFieldAccess (EVar "tally") "tlOwn"))) (DoExpr (EApp (EApp (EApp (EVar "fileLeft") (EVar "tally")) (EVar "path")) (EVar "left")))))))
(DTypeSig false "fileLeft" (TyFun (TyCon "Tally") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyCon "Unit")))))
(DFunDef false "fileLeft" ((PVar "tally") (PVar "path") (PVar "left")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (ELit LUnit)) (EFieldAccess (EVar "tally") "tlFiles"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "fileSite") (EVar "tally")) (EFieldAccess (EVar "t") "tkText")) (EApp (EApp (EVar "Site") (EVar "path")) (EFieldAccess (EVar "t") "tkLoc"))))) (EVar "left")))))
(DTypeSig false "fileSite" (TyFun (TyCon "Tally") (TyFun (TyCon "String") (TyFun (TyCon "Site") (TyCon "Unit")))))
(DFunDef false "fileSite" ((PVar "tally") (PVar "name") (PAs "site" (PCon "Site" (PVar "path") (PVar "loc")))) (EBlock (DoLet false false (PVar "onExample") (EApp (EApp (EDictApp "any") (ELam ((PVar "lines")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EApp (EVar "locLine") (EVar "loc"))) (EVar "lines"))))) (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "tally") "tlExampleLines")))) (DoLet false false (PVar "table") (EIf (EVar "onExample") (EFieldAccess (EVar "tally") "tlExampleLeft") (EFieldAccess (EVar "tally") "tlLeft"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "name")) (EBinOp "::" (EVar "site") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "name")) (EVar "table"))))) (EVar "table")))))
(DTypeSig false "linesOfTokens" (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "linesOfTokens" ((PVar "tokens")) (EBlock (DoLet false false (PVar "lines") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "locLine") (EFieldAccess (EVar "t") "tkLoc"))) (ELit LUnit)) (EVar "lines")))) (EVar "tokens"))) (DoExpr (EVar "lines"))))
(DTypeSig false "externalUses" (TyFun (TyCon "RefIndex") (TyApp (TyCon "List") (TyCon "ExternalUse"))))
(DFunDef false "externalUses" ((PVar "rows")) (EBlock (DoLet false true (PVar "external") (ELam ((PVar "key")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\t"))) (EVar "key")) (arm (PList (PLit (LString "?ext")) (PVar "ns") (PVar "name")) () (EApp (EVar "Some") (ETuple (EVar "ns") (EVar "name")))) (arm PWild () (EVar "None"))))) (DoLet false true (PVar "use") (ELam ((PVar "path")) (ELam ((PVar "loc")) (ELam ((PTuple (PVar "ns") (PVar "name"))) (ERecordCreate "ExternalUse" ((fa "xuNs" (EVar "ns")) (fa "xuName" (EVar "name")) (fa "xuPath" (EVar "path")) (fa "xuLoc" (EVar "loc")))))))) (DoExpr (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "key") (PVar "uses"))) (EMatch (EApp (EVar "external") (EVar "key")) (arm (PCon "Some" (PVar "named")) () (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "path") (PVar "loc"))) (EApp (EApp (EApp (EVar "use") (EVar "path")) (EVar "loc")) (EVar "named")))) (EUnOp "!" (EVar "uses")))) (arm (PCon "None") () (EListLit))))) (EApp (EVar "hmEntries") (EFieldAccess (EVar "rows") "refs"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple PWild (PVar "uses"))) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "u")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "use") (EFieldAccess (EVar "u") "luUri")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EFieldAccess (EVar "u") "luFirst")) (ELit (LInt 0))) (EFieldAccess (EVar "u") "luLast")) (ELit (LInt 0))))) (EApp (EVar "external") (EFieldAccess (EVar "u") "luKey"))))) (EUnOp "!" (EVar "uses"))))) (EApp (EVar "hmEntries") (EFieldAccess (EVar "rows") "looseIn")))))))
(DTypeSig false "addUndeclared" (TyFun (TyApp (TyCon "List") (TyCon "Declared")) (TyFun (TyApp (TyCon "List") (TyCon "ExternalUse")) (TyFun (TyCon "Tally") (TyCon "Unit")))))
(DFunDef false "addUndeclared" ((PVar "declared") (PVar "external") (PVar "tally")) (EBlock (DoLet false false (PVar "fields") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "d")) (EIf (EBinOp "==" (EFieldAccess (EVar "d") "dcNs") (EVar "nsField")) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "d") "dcName")) (ELit LUnit)) (EVar "fields")) (ELit LUnit)))) (EVar "declared"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "use")) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "isBuiltinName") (EFieldAccess (EVar "use") "xuNs")) (EFieldAccess (EVar "use") "xuName"))) (EApp (EVar "not") (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "use") "xuNs") (EVar "nsField")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "use") "xuName")) (EVar "fields")))))) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "use") "xuPath")) (EFieldAccess (EVar "tally") "tlFiles")))) (EApp (EApp (EApp (EVar "fileSite") (EVar "tally")) (EFieldAccess (EVar "use") "xuName")) (EApp (EApp (EVar "Site") (EFieldAccess (EVar "use") "xuPath")) (EFieldAccess (EVar "use") "xuLoc"))) (ELit LUnit)))) (EVar "external")))))
(DTypeSig false "unreadable" (TyFun (TyCon "Gathered") (TyCon "Bool")))
(DFunDef false "unreadable" ((PVar "f")) (EApp (EVar "isNone") (EFieldAccess (EVar "f") "gaText")))
(DTypeSig false "idsOf" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Gathered"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "idsOf" ((PVar "isLibrary") (PVar "ids")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "mid") (PVar "f"))) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "f") "gaLibrary") (EVar "isLibrary")) (EApp (EVar "isSome") (EFieldAccess (EVar "f") "gaText"))) (EApp (EVar "Some") (ETuple (EVar "mid") (EFieldAccess (EVar "f") "gaPath"))) (EVar "None")))) (EVar "ids")))
(DData Private "Finder" () ((variant "Finder" (ConNamed (field "fdLibrary" (TyCon "String")) (field "fdSources" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Source"))) (field "fdByReal" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "fdFound" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Source"))))))) ())
(DTypeSig false "importTarget" (TyFun (TyCon "Finder") (TyFun (TyApp (TyCon "Option") (TyCon "Package")) (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Source")))))))))
(DFunDef false "importTarget" ((PVar "finder") (PVar "pkg") (PVar "path") (PVar "entry") (PVar "spelling")) (EBlock (DoLet false false (PVar "home") (EApp (EVar "dirOf") (EVar "path"))) (DoLet false false (PTuple (PVar "root") (PVar "deps")) (EMatch (EVar "pkg") (arm (PCon "Some" (PVar "p")) () (ETuple (EFieldAccess (EVar "p") "pkRoot") (EFieldAccess (EVar "p") "pkDeps"))) (arm (PCon "None") () (ETuple (EVar "home") (EListLit))))) (DoLet false false (PVar "search") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "entry")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EApp (EVar "isSome") (EVar "pkg"))))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "home"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "spelling"))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "hmGet") (EVar "search")) (EFieldAccess (EVar "finder") "fdFound")) (arm (PCon "Some" (PVar "found")) () (EVar "found")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "roots") (EIf (EVar "entry") (EListLit (EVar "home") (EVar "root") (EFieldAccess (EVar "finder") "fdLibrary")) (EListLit (EVar "root") (EFieldAccess (EVar "finder") "fdLibrary") (EVar "home")))) (DoLet false false (PVar "found") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "moduleFileOf") (EVar "deps")) (EVar "roots")) (EVar "spelling"))) (ELam ((PVar "file")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "hmGet") (EApp (EVar "canonicalOrSelf") (EVar "file"))) (EFieldAccess (EVar "finder") "fdByReal"))) (ELam ((PVar "known")) (EApp (EApp (EVar "hmGet") (EVar "known")) (EFieldAccess (EVar "finder") "fdSources"))))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "search")) (EVar "found")) (EFieldAccess (EVar "finder") "fdFound"))) (DoExpr (EVar "found"))))))))
(DTypeSig false "targetText" (TyFun (TyCon "Source") (TyCon "String")))
(DFunDef false "targetText" ((PVar "source")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "source") "scModule"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "source") "scPath"))) (ELit (LString ""))))
(DTypeSig false "isEntry" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool"))))
(DFunDef false "isEntry" ((PVar "path") (PVar "decls")) (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "path")) (EApp (EApp (EDictApp "any") (EVar "declaresMain")) (EVar "decls"))))
(DTypeSig false "declaresMain" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "declaresMain" ((PCon "DFunDef" PWild (PLit (LString "main")) PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "declaresMain" ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "declaresMain") (EVar "inner")))
(DFunDef false "declaresMain" (PWild) (EVar "False"))
(DTypeSig false "symbolsOf" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Source")) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "Declared")) (TyApp (TyCon "List") (TyCon "Symbol"))))))
(DFunDef false "symbolsOf" ((PVar "sources") (PVar "lastLine") (PVar "declared")) (EBlock (DoLet false false (PVar "groups") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "order") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EApp (EVar "addDeclared") (EVar "sources")) (EVar "lastLine")) (EVar "groups")) (EVar "order"))) (EVar "declared"))) (DoLet false false (PVar "found") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "group")) (EApp (EApp (EVar "hmGet") (EVar "group")) (EVar "groups")))) (EUnOp "!" (EVar "order")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "i") (PVar "s"))) (ERecordUpdate (EVar "s") ((fa "syOrdinal" (EVar "i")))))) (EApp (EVar "indexed") (EApp (EApp (EVar "sortOn") (ELam ((PVar "s")) (EBlock (DoLet false false (PCon "Site" (PVar "path") (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) (EFieldAccess (EVar "s") "sySite")) (DoExpr (ETuple (EApp (EVar "projectFirst") (EFieldAccess (EVar "s") "syLibrary")) (EVar "path") (EVar "line") (EVar "col") (EFieldAccess (EVar "s") "syName")))))) (EVar "found")))))))
(DTypeSig false "projectFirst" (TyFun (TyCon "Bool") (TyCon "Int")))
(DFunDef false "projectFirst" ((PVar "isLibrary")) (EIf (EVar "isLibrary") (ELit (LInt 1)) (ELit (LInt 0))))
(DTypeSig false "addDeclared" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Source")) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Int"))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Symbol")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Declared") (TyCon "Unit")))))))
(DFunDef false "addDeclared" ((PVar "sources") (PVar "lastLine") (PVar "groups") (PVar "order") (PVar "d")) (EBlock (DoLet false false (PVar "end") (EApp (EApp (EVar "lastLine") (EFieldAccess (EVar "d") "dcUri")) (EFieldAccess (EVar "d") "dcLast"))) (DoLet false false (PVar "group") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "dcKey"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EFieldAccess (EVar "d") "dcOwner")))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "hmGet") (EVar "group")) (EVar "groups")) (arm (PCon "Some" (PVar "s")) () (EBlock (DoLet false false (PCon "Site" (PVar "path") PWild) (EFieldAccess (EVar "s") "sySite")) (DoLet false false (PVar "rows") (EIf (EBinOp "==" (EVar "path") (EFieldAccess (EVar "d") "dcUri")) (EBinOp "::" (ETuple (EFieldAccess (EVar "d") "dcFirst") (EVar "end")) (EFieldAccess (EVar "s") "syRows")) (EFieldAccess (EVar "s") "syRows"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "group")) (ERecordUpdate (EVar "s") ((fa "syPublic" (EBinOp "||" (EFieldAccess (EVar "s") "syPublic") (EFieldAccess (EVar "d") "dcPublic"))) (fa "syRows" (EVar "rows"))))) (EVar "groups"))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "group") (EUnOp "!" (EVar "order"))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "group")) (ERecordCreate "Symbol" ((fa "syOrdinal" (ELit (LInt 0))) (fa "syKey" (EFieldAccess (EVar "d") "dcKey")) (fa "syKind" (EApp (EVar "kindOf") (EVar "d"))) (fa "syName" (EFieldAccess (EVar "d") "dcName")) (fa "syModule" (EFieldAccess (EVar "d") "dcModule")) (fa "syOwner" (EFieldAccess (EVar "d") "dcOwner")) (fa "sySite" (EApp (EApp (EVar "Site") (EFieldAccess (EVar "d") "dcUri")) (EFieldAccess (EVar "d") "dcLoc"))) (fa "syExact" (EFieldAccess (EVar "d") "dcExact")) (fa "syPublic" (EFieldAccess (EVar "d") "dcPublic")) (fa "syLibrary" (EApp (EApp (EApp (EVar "option") (EVar "False")) (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scLibrary"))) (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "d") "dcUri")) (EVar "sources")))) (fa "syFirst" (EFieldAccess (EVar "d") "dcFirst")) (fa "syLast" (EVar "end")) (fa "syRows" (EListLit (ETuple (EFieldAccess (EVar "d") "dcFirst") (EVar "end"))))))) (EVar "groups")))))))))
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
(DTypeSig true "pathInSnapshot" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "pathInSnapshot" ((PVar "snap") (PVar "file")) (EApp (EApp (EVar "hmGet") (EApp (EVar "canonicalOrSelf") (EVar "file"))) (EFieldAccess (EVar "snap") "snByReal")))
(DTypeSig true "allSymbols" (TyFun (TyCon "Snapshot") (TyApp (TyCon "List") (TyCon "Symbol"))))
(DFunDef false "allSymbols" ((PVar "snap")) (EApp (EMethodRef "toList") (EFieldAccess (EVar "snap") "snSymbols")))
(DTypeSig true "packedIndexOf" (TyFun (TyCon "Snapshot") (TyCon "PackedIndex")))
(DFunDef false "packedIndexOf" ((PVar "snap")) (EFieldAccess (EVar "snap") "snIndex"))
(DTypeSig true "implSites" (TyFun (TyCon "Snapshot") (TyApp (TyCon "List") (TyCon "ImplSite"))))
(DFunDef false "implSites" ((PVar "snap")) (EFieldAccess (EVar "snap") "snImpls"))
(DTypeSig true "projectSources" (TyFun (TyCon "Snapshot") (TyApp (TyCon "List") (TyCon "Source"))))
(DFunDef false "projectSources" ((PVar "snap")) (EApp (EApp (EVar "sortOn") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scPath"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EApp (EVar "not") (EFieldAccess (EVar "s") "scLibrary")))) (EApp (EVar "hmValues") (EFieldAccess (EVar "snap") "snSources")))))
(DTypeSig true "importsByModule" (TyFun (TyCon "Snapshot") (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "importsByModule" ((PVar "snap")) (EFieldAccess (EVar "snap") "snImports"))
(DTypeSig true "moduleSource" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Source"))))))
(DFunDef false "moduleSource" ((PVar "snap") (PVar "path") (PVar "spelling")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "snap") "snSources"))) (ELam ((PVar "importer")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "importer") "scModule")) (EFieldAccess (EVar "snap") "snImports"))) (ELam ((PVar "imported")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EDictApp "find") (ELam ((PVar "m")) (EBinOp "||" (EBinOp "==" (EVar "m") (EVar "spelling")) (EApp (EApp (EVar "endsWith") (EBinOp "++" (EBinOp "++" (ELit (LString ".")) (EApp (EVar "$core.display") (EVar "spelling"))) (ELit (LString "")))) (EVar "m"))))) (EBinOp "++" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "spelling")))) (EVar "imported")) (EVar "imported")))) (ELam ((PVar "mid")) (EApp (EApp (EDictApp "find") (ELam ((PVar "s")) (EBinOp "==" (EFieldAccess (EVar "s") "scModule") (EVar "mid")))) (EApp (EVar "hmValues") (EFieldAccess (EVar "snap") "snSources"))))))))))
(DTypeSig true "sourceText" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "sourceText" ((PVar "snap") (PVar "path")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scText"))) (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "snap") "snSources"))))
(DTypeSig true "handleOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyCon "String"))))
(DFunDef false "handleOf" ((PVar "snap") (PVar "s")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "snap") "snId"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "s") "syOrdinal")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString ""))))
(DData Public "HandleError" () ((variant "MalformedHandle" (ConPos)) (variant "StaleHandle" (ConPos (TyCon "String")))) ())
(DTypeSig true "resolveHandle" (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "HandleError")) (TyTuple (TyCon "Snapshot") (TyCon "Symbol"))))))))
(DFunDef false "resolveHandle" ((PVar "session") (PVar "stdlibDir") (PVar "handle")) (EMatch (EApp (EApp (EVar "split") (ELit (LString ":"))) (EVar "handle")) (arm (PCons (PVar "id") (PCons (PVar "place") (PVar "name"))) () (EMatch (EApp (EVar "stringToInt") (EVar "place")) (arm (PCon "None") () (EApp (EVar "Err") (EVar "MalformedHandle"))) (arm (PCon "Some" (PVar "i")) () (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "s")) (EBinOp "==" (EFieldAccess (EVar "s") "snId") (EVar "id")))) (EUnOp "!" (EVar "session"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "StaleHandle") (EApp (EApp (EVar "join") (ELit (LString ":"))) (EVar "name"))))) (arm (PCon "Some" (PVar "held")) () (EBlock (DoLet false false (PVar "now") (EApp (EApp (EApp (EVar "snapshotOf") (EVar "session")) (EVar "stdlibDir")) (EFieldAccess (EVar "held") "snRoot"))) (DoExpr (EIf (EBinOp "/=" (EFieldAccess (EVar "now") "snId") (EVar "id")) (EApp (EVar "Err") (EApp (EVar "StaleHandle") (EApp (EApp (EVar "join") (ELit (LString ":"))) (EVar "name")))) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EFieldAccess (EVar "now") "snSymbols")))) (EApp (EVar "Err") (EVar "MalformedHandle")) (EBlock (DoLet false false (PVar "symbol") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "now") "snSymbols"))) (DoExpr (EIf (EBinOp "==" (EFieldAccess (EVar "symbol") "syName") (EApp (EApp (EVar "join") (ELit (LString ":"))) (EVar "name"))) (EApp (EVar "Ok") (ETuple (EVar "now") (EVar "symbol"))) (EApp (EVar "Err") (EVar "MalformedHandle")))))))))))))) (arm PWild () (EApp (EVar "Err") (EVar "MalformedHandle")))))
(DTypeSig false "tokensOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Tok")))))
(DFunDef false "tokensOf" ((PVar "snap")) (EApp (EApp (EApp (EVar "recall") (EVar "snap")) (EFieldAccess (EVar "snap") "snTokens")) (EVar "codeTokens")))
(DTypeSig true "linesOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyApp (TyCon "Array") (TyCon "String")))))
(DFunDef false "linesOf" ((PVar "snap")) (EApp (EApp (EApp (EVar "recall") (EVar "snap")) (EFieldAccess (EVar "snap") "snLines")) (EBinOp ">>" (EVar "textLines") (EVar "arrayFromList"))))
(DTypeSig true "lineAt" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Site") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "lineAt" ((PVar "snap") (PCon "Site" (PVar "path") (PVar "loc"))) (EApp (EApp (EVar "arrayAt") (EBinOp "-" (EApp (EVar "locLine") (EVar "loc")) (ELit (LInt 1)))) (EApp (EApp (EVar "linesOf") (EVar "snap")) (EVar "path"))))
(DTypeSig true "tokenAt" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Tok")))))))
(DFunDef false "tokenAt" ((PVar "src") (PVar "tokens") (PVar "line") (PVar "col")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "utf16PositionToOffset") (EApp (EVar "indexSource") (EVar "src"))) (EVar "line")) (EVar "col"))) (ELam ((PVar "offset")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToSourcePosition") (EApp (EVar "indexSource") (EVar "src"))) (EVar "offset"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "l") (PVar "c")) () (EApp (EApp (EDictApp "find") (ELam ((PVar "t")) (EBlock (DoLet false false (PCon "Loc" PWild (PVar "sl") (PVar "sc") PWild (PVar "ec")) (EFieldAccess (EVar "t") "tkLoc")) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "sl") (EVar "l")) (EBinOp "<=" (EVar "sc") (EVar "c"))) (EBinOp "<=" (EVar "c") (EVar "ec"))))))) (EVar "tokens")))))))))
(DTypeSig true "tokensOnLine" (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Tok")))))
(DFunDef false "tokensOnLine" ((PVar "tokens") (PVar "line")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "t")) (EBinOp "==" (EApp (EVar "locLine") (EFieldAccess (EVar "t") "tkLoc")) (EBinOp "+" (EVar "line") (ELit (LInt 1)))))) (EVar "tokens")))
(DTypeSig false "locCol" (TyFun (TyCon "Loc") (TyCon "Int")))
(DFunDef false "locCol" ((PCon "Loc" PWild PWild (PVar "c") PWild PWild)) (EVar "c"))
(DData Public "Target" () ((variant "OfSymbol" (ConPos (TyCon "Symbol"))) (variant "OfLocal" (ConPos (TyCon "String") (TyCon "String")))) ())
(DData Public "Answer" () ((variant "Names" (ConPos (TyCon "Target"))) (variant "OneOf" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "Target")))) (variant "Unbound" (ConPos (TyCon "String"))) (variant "NoName" (ConPos))) ())
(DTypeSig true "targetAt" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyCon "Tok") (TyCon "Answer"))))))
(DFunDef false "targetAt" ((PVar "snap") (PVar "path") PWild (PVar "tok")) (EMatch (ETuple (EApp (EApp (EApp (EVar "bindersAtToken") (EFieldAccess (EVar "snap") "snIndex")) (EVar "path")) (EFieldAccess (EVar "tok") "tkLoc")) (EApp (EApp (EApp (EVar "looseKeysAt") (EVar "snap")) (EVar "path")) (EVar "tok"))) (arm (PTuple (PList) (PList)) () (EVar "NoName")) (arm (PTuple (PList) (PVar "loose")) () (EBlock (DoLet false false (PVar "targets") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "targetsOfKey") (EVar "snap")) (EVar "path")) (EVar "tok"))) (EVar "loose"))) (DoLet false false (PVar "many") (EBinOp "++" (EBinOp "++" (ELit (LString "a declaration uses `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "tok") "tkText"))) (ELit (LString "` for each of these, and which is meant here is not known")))) (DoExpr (EMatch (ETuple (EVar "loose") (EVar "targets")) (arm (PTuple (PList PWild) PWild) () (EApp (EApp (EApp (EVar "answerOf") (EVar "tok")) (EVar "many")) (EVar "targets"))) (arm (PTuple PWild (PList)) () (EVar "NoName")) (arm PWild () (EApp (EApp (EVar "OneOf") (EVar "many")) (EVar "targets"))))))) (arm (PTuple (PVar "keys") PWild) () (EApp (EApp (EApp (EVar "answerOf") (EVar "tok")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "tok") "tkText"))) (ELit (LString "` is bound by more than one import")))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "targetsOfKey") (EVar "snap")) (EVar "path")) (EVar "tok"))) (EVar "keys"))))))
(DTypeSig true "leftOver" (TyFun (TyCon "Snapshot") (TyApp (TyCon "List") (TyCon "Site"))))
(DFunDef false "leftOver" ((PVar "snap")) (EApp (EVar "ordered") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EApp (EVar "hmEntries") (EFieldAccess (EVar "snap") "snLeft")))))
(DTypeSig true "unknownInExamples" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Loc"))))))
(DFunDef false "unknownInExamples" ((PVar "snap") (PVar "path") (PVar "name")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PCon "Site" (PVar "at") (PVar "loc"))) (EIf (EBinOp "==" (EVar "at") (EVar "path")) (EApp (EVar "Some") (EVar "loc")) (EVar "None")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "name")) (EFieldAccess (EVar "snap") "snExampleLeft")))))
(DTypeSig true "isUnaccounted" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Tok") (TyCon "Bool")))))
(DFunDef false "isUnaccounted" ((PVar "snap") (PVar "path") (PVar "tok")) (EApp (EApp (EDictApp "any") (ELam ((PCon "Site" (PVar "at") (PVar "loc"))) (EBinOp "&&" (EBinOp "==" (EVar "at") (EVar "path")) (EBinOp "==" (EApp (EVar "placeKey") (EVar "loc")) (EApp (EVar "placeKey") (EFieldAccess (EVar "tok") "tkLoc")))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "tok") "tkText")) (EFieldAccess (EVar "snap") "snLeft")))))
(DTypeSig false "answerOf" (TyFun (TyCon "Tok") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyCon "Answer")))))
(DFunDef false "answerOf" ((PVar "tok") PWild (PList)) (EApp (EVar "Unbound") (EFieldAccess (EVar "tok") "tkText")))
(DFunDef false "answerOf" ((PVar "tok") PWild (PVar "ts")) (EIf (EBinOp "&&" (EApp (EApp (EDictApp "all") (EVar "isField")) (EVar "ts")) (EApp (EVar "readsRef") (EVar "tok"))) (EApp (EApp (EVar "OneOf") (EBinOp "++" (EBinOp "++" (ELit (LString "`.")) (EApp (EVar "$core.display") (EVar "refField"))) (ELit (LString "` reads a `Ref`, or a record's field of that name; the type of what is before it decides")))) (EVar "ts")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "answerOf" (PWild PWild (PList (PVar "t"))) (EApp (EVar "Names") (EVar "t")))
(DFunDef false "answerOf" ((PRec "Tok" ((rf "tkText" (PVar "name"))) true) (PVar "why") (PVar "ts")) (EApp (EApp (EVar "OneOf") (EIf (EApp (EApp (EDictApp "all") (EVar "isField")) (EVar "ts")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a record field, which is chosen by the record's type; these are the fields of that name this file can reach"))) (EVar "why"))) (EVar "ts")))
(DTypeSig false "readsRef" (TyFun (TyCon "Tok") (TyCon "Bool")))
(DFunDef false "readsRef" ((PVar "tok")) (EBinOp "&&" (EFieldAccess (EVar "tok") "tkAfterDot") (EBinOp "==" (EFieldAccess (EVar "tok") "tkText") (EVar "refField"))))
(DTypeSig true "isField" (TyFun (TyCon "Target") (TyCon "Bool")))
(DFunDef false "isField" ((PCon "OfSymbol" (PVar "s"))) (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindField")))
(DFunDef false "isField" ((PCon "OfLocal" PWild PWild)) (EVar "False"))
(DTypeSig false "targetsOfKey" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Tok") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Target")))))))
(DFunDef false "targetsOfKey" ((PVar "snap") (PVar "path") (PVar "tok") (PVar "key")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\t"))) (EVar "key")) (arm (PList PWild (PLit (LString "local")) (PVar "name") PWild) () (EListLit (EApp (EApp (EVar "OfLocal") (EVar "key")) (EVar "name")))) (arm (PList PWild (PVar "ns") (PVar "name")) () (EIf (EBinOp "==" (EVar "ns") (EVar "nsField")) (EApp (EApp (EMethodRef "map") (EVar "OfSymbol")) (EApp (EApp (EApp (EApp (EVar "fieldsAt") (EVar "snap")) (EVar "path")) (EVar "tok")) (EVar "name"))) (EApp (EApp (EMethodRef "map") (EVar "OfSymbol")) (EApp (EApp (EVar "symbolsOfKey") (EVar "snap")) (EVar "key"))))) (arm PWild () (EListLit))))
(DTypeSig false "fieldsAt" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Tok") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Symbol")))))))
(DFunDef false "fieldsAt" ((PVar "snap") (PVar "path") (PVar "tok") (PVar "name")) (EBlock (DoLet false false (PVar "reached") (EApp (EApp (EVar "modulesReached") (EVar "snap")) (EVar "path"))) (DoLet false false (PVar "known") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EApp (EApp (EVar "symbolsOfKey") (EVar "snap")) (EApp (EApp (EApp (EVar "mkKey") (EVar "m")) (EVar "nsField")) (EVar "name"))))) (EVar "reached"))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filter") (EApp (EApp (EVar "declares") (EVar "path")) (EApp (EVar "locLine") (EFieldAccess (EVar "tok") "tkLoc")))) (EVar "known")) (arm (PList) () (EMatch (EApp (EApp (EMethodRef "filter") (EApp (EApp (EApp (EVar "fieldOfHead") (EVar "snap")) (EVar "path")) (EFieldAccess (EVar "tok") "tkLoc"))) (EVar "known")) (arm (PList) () (EVar "known")) (arm (PVar "headed") () (EVar "headed")))) (arm (PVar "own") () (EVar "own"))))))
(DTypeSig true "punnedFields" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Tok") (TyApp (TyCon "List") (TyCon "Symbol"))))))
(DFunDef false "punnedFields" ((PVar "snap") (PVar "path") (PVar "tok")) (EIf (EFieldAccess (EVar "tok") "tkBraced") (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "modulesReached") (EVar "snap")) (EVar "path")) (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EApp (EApp (EVar "symbolsOfKey") (EVar "snap")) (EApp (EApp (EApp (EVar "mkKey") (EVar "m")) (EVar "nsField")) (EFieldAccess (EVar "tok") "tkText")))))) (EApp (EMethodRef "filter") (EApp (EApp (EApp (EVar "fieldOfHead") (EVar "snap")) (EVar "path")) (EFieldAccess (EVar "tok") "tkLoc")))) (EListLit)))
(DTypeSig false "fieldOfHead" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Symbol") (TyCon "Bool"))))))
(DFunDef false "fieldOfHead" ((PVar "snap") (PVar "path") (PVar "loc") (PVar "s")) (EApp (EApp (EDictApp "any") (EApp (EVar "declaredWith") (EVar "s"))) (EApp (EApp (EApp (EVar "headSymbols") (EVar "snap")) (EVar "path")) (EVar "loc"))))
(DTypeSig false "headSymbols" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "Symbol"))))))
(DFunDef false "headSymbols" ((PVar "snap") (PVar "path") (PVar "loc")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "hmGet") (EApp (EVar "placeKey") (EVar "loc"))) (EApp (EApp (EVar "headsOf") (EVar "snap")) (EVar "path")))) (ELam ((PVar "tok")) (EIf (EApp (EVar "isUpperName") (EFieldAccess (EVar "tok") "tkText")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "symbolsAt") (EVar "snap")) (EVar "path")) (EVar "tok"))) (EVar "None"))))))
(DTypeSig false "symbolsAt" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Tok") (TyApp (TyCon "List") (TyCon "Symbol"))))))
(DFunDef false "symbolsAt" ((PVar "snap") (PVar "path") (PVar "tok")) (EBlock (DoLet false false (PVar "targets") (EMatch (EApp (EApp (EApp (EApp (EVar "targetAt") (EVar "snap")) (EVar "path")) (EListLit)) (EVar "tok")) (arm (PCon "Names" (PVar "t")) () (EListLit (EVar "t"))) (arm (PCon "OneOf" PWild (PVar "ts")) () (EVar "ts")) (arm PWild () (EListLit)))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PCon "OfSymbol" (PVar "s")) () (EApp (EVar "Some") (EVar "s"))) (arm (PCon "OfLocal" PWild PWild) () (EVar "None"))))) (EVar "targets")))))
(DTypeSig true "recordRead" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Tok") (TyApp (TyCon "Option") (TyCon "Tok"))))))
(DFunDef false "recordRead" ((PVar "snap") (PVar "path") (PVar "tok")) (EIf (EFieldAccess (EVar "tok") "tkAfterDot") (EBlock (DoLet false false (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild) (EFieldAccess (EVar "tok") "tkLoc")) (DoExpr (EApp (EApp (EDictApp "find") (ELam ((PVar "t")) (EMatch (EFieldAccess (EVar "t") "tkLoc") (arm (PCon "Loc" PWild PWild PWild (PVar "endLine") (PVar "endCol")) () (EBinOp "&&" (EBinOp "==" (EVar "endLine") (EVar "line")) (EBinOp "==" (EVar "endCol") (EBinOp "-" (EVar "col") (ELit (LInt 1))))))))) (EApp (EApp (EVar "tokensOf") (EVar "snap")) (EVar "path"))))) (EApp (EApp (EVar "hmGet") (EApp (EVar "placeKey") (EFieldAccess (EVar "tok") "tkLoc"))) (EApp (EApp (EVar "headsOf") (EVar "snap")) (EVar "path")))))
(DTypeSig true "typesNamed" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Symbol"))))))
(DFunDef false "typesNamed" ((PVar "snap") (PVar "path") (PVar "name")) (EBlock (DoLet false false (PVar "bare") (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "name"))))) (DoExpr (EBinOp "|>" (EApp (EApp (EVar "modulesReached") (EVar "snap")) (EVar "path")) (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EBinOp "++" (EApp (EApp (EVar "symbolsOfKey") (EVar "snap")) (EApp (EApp (EApp (EVar "mkKey") (EVar "m")) (EVar "nsTy")) (EVar "bare"))) (EApp (EApp (EVar "symbolsOfKey") (EVar "snap")) (EApp (EApp (EApp (EVar "mkKey") (EVar "m")) (EVar "nsCtor")) (EVar "bare"))))))))))
(DTypeSig true "fieldsBeside" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyApp (TyCon "List") (TyCon "Symbol")))))
(DFunDef false "fieldsBeside" ((PVar "snap") (PVar "s")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "t")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "t") "syKind") (EVar "KindField")) (EApp (EApp (EVar "declaredWith") (EVar "s")) (EVar "t"))))) (EApp (EVar "allSymbols") (EVar "snap"))))
(DTypeSig false "declaredWith" (TyFun (TyCon "Symbol") (TyFun (TyCon "Symbol") (TyCon "Bool"))))
(DFunDef false "declaredWith" ((PVar "s") (PVar "t")) (EBlock (DoLet false false (PCon "Site" (PVar "here") PWild) (EFieldAccess (EVar "s") "sySite")) (DoLet false false (PCon "Site" (PVar "there") PWild) (EFieldAccess (EVar "t") "sySite")) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "here") (EVar "there")) (EBinOp "==" (EFieldAccess (EVar "s") "syFirst") (EFieldAccess (EVar "t") "syFirst"))))))
(DTypeSig false "headsOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyCon "Tok")))))
(DFunDef false "headsOf" ((PVar "snap")) (EApp (EApp (EApp (EVar "recall") (EVar "snap")) (EFieldAccess (EVar "snap") "snHeads")) (ELam ((PVar "src")) (EBlock (DoLet false false (PVar "heads") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "tokens") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "placeKey") (EFieldAccess (EVar "t") "tkLoc"))) (EVar "t")) (EVar "tokens")))) (EApp (EVar "codeTokens") (EVar "src")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "label") (PVar "head"))) (EMatch (EApp (EApp (EVar "hmGet") (EApp (EVar "placeKey") (EVar "head"))) (EVar "tokens")) (arm (PCon "Some" (PVar "tok")) () (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "placeKey") (EVar "label"))) (EVar "tok")) (EVar "heads"))) (arm (PCon "None") () (ELit LUnit))))) (EApp (EVar "codeRecordHeads") (EVar "src")))) (DoExpr (EVar "heads"))))))
(DTypeSig false "declares" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Symbol") (TyCon "Bool")))))
(DFunDef false "declares" ((PVar "path") (PVar "line") (PVar "s")) (EBlock (DoLet false false (PCon "Site" (PVar "at") PWild) (EFieldAccess (EVar "s") "sySite")) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "at") (EVar "path")) (EBinOp "<=" (EFieldAccess (EVar "s") "syFirst") (EVar "line"))) (EBinOp "<=" (EVar "line") (EFieldAccess (EVar "s") "syLast"))))))
(DTypeSig true "reachedWith" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyFun (TyApp (TyCon "List") (TyCon "Symbol")) (TyApp (TyCon "List") (TyCon "Symbol"))))))
(DFunDef false "reachedWith" (PWild PWild (PList)) (EListLit))
(DFunDef false "reachedWith" ((PVar "snap") (PVar "s") (PVar "others")) (EBlock (DoLet false false (PVar "beside") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "file")) (EBlock (DoLet false false (PVar "reached") (EApp (EApp (EVar "modulesReached") (EVar "snap")) (EFieldAccess (EVar "file") "scPath"))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "s") "syModule")))) (EVar "reached")) (EApp (EApp (EDictApp "each") (ELam ((PVar "m")) (EApp (EApp (EApp (EVar "hmSet") (EVar "m")) (ELit LUnit)) (EVar "beside")))) (EVar "reached")) (ELit LUnit)))))) (EApp (EVar "projectSources") (EVar "snap")))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "t")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "t") "syModule")) (EVar "beside"))))) (EVar "others")))))
(DTypeSig false "modulesReached" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "modulesReached" ((PVar "snap") (PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "snap") "snSources")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "source")) () (EBlock (DoLet false false (PVar "seen") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "order") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "visitModules") (EFieldAccess (EVar "snap") "snImports")) (EVar "seen")) (EVar "order")) (EListLit (EFieldAccess (EVar "source") "scModule") (ELit (LString "core"))))) (DoExpr (EApp (EVar "reverse") (EUnOp "!" (EVar "order"))))))))
(DTypeSig false "visitModules" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "visitModules" ((PVar "imports") (PVar "seen") (PVar "order")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "m") (PVar "rest"))) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "m")) (EVar "seen"))) (EApp (EVar "go") (EVar "rest")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "m")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "m") (EUnOp "!" (EVar "order"))))) (DoExpr (EApp (EVar "go") (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "m")) (EVar "imports"))) (EVar "rest"))))))))) (EVar "go")))
(DTypeSig false "looseKeysAt" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Tok") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "looseKeysAt" ((PVar "snap") (PVar "path") (PVar "tok")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "locLine") (EFieldAccess (EVar "tok") "tkLoc"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EVar "looseUsesNamed") (EFieldAccess (EVar "snap") "snIndex")) (EVar "path")) (EFieldAccess (EVar "tok") "tkText")) (EApp (EMethodRef "filter") (ELam ((PVar "u")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNone") (EFieldAccess (EVar "u") "luAt")) (EBinOp "<=" (EFieldAccess (EVar "u") "luFirst") (EVar "line"))) (EBinOp "<=" (EVar "line") (EFieldAccess (EVar "u") "luLast")))))) (EApp (EMethodRef "map") (ELam ((PVar "u")) (EFieldAccess (EVar "u") "luKey")))) (EVar "unique")))))
(DTypeSig true "definitionSite" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Target") (TyApp (TyCon "Option") (TyCon "Site")))))
(DFunDef false "definitionSite" ((PVar "snap") (PCon "OfLocal" (PVar "key") PWild)) (EApp (EVar "head") (EApp (EApp (EVar "localSites") (EVar "snap")) (EVar "key"))))
(DFunDef false "definitionSite" ((PVar "snap") (PCon "OfSymbol" (PVar "s"))) (EIf (EFieldAccess (EVar "s") "syExact") (EApp (EVar "Some") (EFieldAccess (EVar "s") "sySite")) (EIf (EVar "otherwise") (EApp (EVar "Some") (EApp (EApp (EVar "memberSite") (EVar "snap")) (EVar "s"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "withTwin" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Target") (TyApp (TyCon "List") (TyCon "Target")))))
(DFunDef false "withTwin" (PWild (PCon "OfLocal" (PVar "key") (PVar "name"))) (EListLit (EApp (EApp (EVar "OfLocal") (EVar "key")) (EVar "name"))))
(DFunDef false "withTwin" ((PVar "snap") (PCon "OfSymbol" (PVar "s"))) (EIf (EApp (EVar "isTypeOrConstructor") (EVar "s")) (EBlock (DoLet false false (PVar "site") (EBinOp "|>" (EApp (EApp (EVar "definitionSite") (EVar "snap")) (EApp (EVar "OfSymbol") (EVar "s"))) (EApp (EMethodRef "map") (EVar "siteOrder")))) (DoLet false true (PVar "isTwin") (ELam ((PVar "t")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "t") "syOrdinal") (EFieldAccess (EVar "s") "syOrdinal")) (EBinOp "==" (EFieldAccess (EVar "t") "syName") (EFieldAccess (EVar "s") "syName"))) (EBinOp "==" (EFieldAccess (EVar "t") "syModule") (EFieldAccess (EVar "s") "syModule"))) (EApp (EVar "isTypeOrConstructor") (EVar "t"))) (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "siteOrder")) (EApp (EApp (EVar "definitionSite") (EVar "snap")) (EApp (EVar "OfSymbol") (EVar "t")))) (EVar "site"))))) (DoExpr (EBinOp "::" (EApp (EVar "OfSymbol") (EVar "s")) (EApp (EApp (EMethodRef "map") (EVar "OfSymbol")) (EApp (EApp (EMethodRef "filter") (EVar "isTwin")) (EApp (EVar "allSymbols") (EVar "snap"))))))) (EIf (EVar "otherwise") (EListLit (EApp (EVar "OfSymbol") (EVar "s"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isTypeOrConstructor" (TyFun (TyCon "Symbol") (TyCon "Bool")))
(DFunDef false "isTypeOrConstructor" ((PVar "s")) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindType")) (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindConstructor"))))
(DTypeSig false "localSites" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Site")))))
(DFunDef false "localSites" ((PVar "snap") (PVar "key")) (EApp (EVar "ordered") (EApp (EApp (EMethodRef "filter") (EVar "isPlaced")) (EApp (EApp (EMethodRef "map") (EVar "siteOf")) (EApp (EApp (EVar "defsOf") (EFieldAccess (EVar "snap") "snIndex")) (EVar "key"))))))
(DTypeSig false "isPlaced" (TyFun (TyCon "Site") (TyCon "Bool")))
(DFunDef false "isPlaced" ((PCon "Site" PWild (PVar "loc"))) (EBinOp ">" (EApp (EVar "locLine") (EVar "loc")) (ELit (LInt 0))))
(DTypeSig false "siteOf" (TyFun (TyTuple (TyCon "String") (TyCon "Loc")) (TyCon "Site")))
(DFunDef false "siteOf" ((PTuple (PVar "path") (PVar "loc"))) (EApp (EApp (EVar "Site") (EVar "path")) (EVar "loc")))
(DTypeSig true "siteOrder" (TyFun (TyCon "Site") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "siteOrder" ((PCon "Site" (PVar "path") (PVar "loc"))) (ETuple (EVar "path") (EApp (EVar "locLine") (EVar "loc")) (EApp (EVar "locCol") (EVar "loc"))))
(DTypeSig false "memberSites" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyApp (TyCon "List") (TyCon "Site")))))
(DFunDef false "memberSites" ((PVar "snap") (PVar "s")) (EBlock (DoLet false false (PCon "Site" (PVar "path") (PVar "loc")) (EFieldAccess (EVar "s") "sySite")) (DoLet false false (PVar "ns") (EIf (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindField")) (EVar "nsField") (EVar "nsCtor"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "memberTokens") (EApp (EApp (EVar "tokensOf") (EVar "snap")) (EVar "path"))) (EVar "ns")) (EFieldAccess (EVar "s") "syName")) (EFieldAccess (EVar "s") "syFirst")) (EFieldAccess (EVar "s") "syLast")) (EVar "loc")) (arm (PList) () (EListLit (EFieldAccess (EVar "s") "sySite"))) (arm (PVar "toks") () (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (EApp (EApp (EVar "Site") (EVar "path")) (EFieldAccess (EVar "t") "tkLoc")))) (EVar "toks")))))))
(DTypeSig false "memberSite" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyCon "Site"))))
(DFunDef false "memberSite" ((PVar "snap") (PVar "s")) (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "s") "sySite")) (EApp (EVar "head") (EApp (EApp (EVar "memberSites") (EVar "snap")) (EVar "s")))))
(DData Public "References" () ((variant "References" (ConNamed (field "rfSites" (TyApp (TyCon "List") (TyCon "Site"))) (field "rfOperators" (TyApp (TyCon "List") (TyCon "Site"))) (field "rfImports" (TyApp (TyCon "List") (TyCon "Site"))) (field "rfUnplaced" (TyApp (TyCon "List") (TyTuple (TyCon "Site") (TyCon "Int")))) (field "rfPossible" (TyApp (TyCon "List") (TyCon "Site"))) (field "rfUnaccounted" (TyApp (TyCon "List") (TyCon "Site"))) (field "rfSpellings" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "noReferences" (TyCon "References"))
(DFunDef false "noReferences" () (ERecordCreate "References" ((fa "rfSites" (EListLit)) (fa "rfOperators" (EListLit)) (fa "rfImports" (EListLit)) (fa "rfUnplaced" (EListLit)) (fa "rfPossible" (EListLit)) (fa "rfUnaccounted" (EListLit)) (fa "rfSpellings" (EListLit)))))
(DTypeSig true "readersOnce" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Site"))))) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Site"))))))))
(DFunDef false "readersOnce" ((PVar "snap") (PVar "s") (PVar "decide")) (EMatch (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "s") "syOrdinal")) (EFieldAccess (EVar "snap") "snReaders")) (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "found") (EApp (EVar "decide") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "s") "syOrdinal")) (EVar "found")) (EFieldAccess (EVar "snap") "snReaders"))) (DoExpr (EVar "found"))))))
(DTypeSig true "references" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Bool") (TyFun (TyCon "Target") (TyCon "References")))))
(DFunDef false "references" ((PVar "snap") (PVar "withDefinition") (PVar "target")) (EBlock (DoLet false false (PVar "found") (EMatch (EVar "target") (arm (PCon "OfLocal" (PVar "key") PWild) () (EApp (EApp (EApp (EApp (EVar "usesOfKey") (EVar "snap")) (EVar "withDefinition")) (EVar "None")) (EVar "key"))) (arm (PCon "OfSymbol" (PVar "s")) () (EIf (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindField")) (EApp (EApp (EApp (EVar "fieldReferences") (EVar "snap")) (EVar "withDefinition")) (EVar "s")) (EApp (EApp (EApp (EApp (EVar "usesOfKey") (EVar "snap")) (EVar "withDefinition")) (EApp (EVar "Some") (EVar "s"))) (EFieldAccess (EVar "s") "syKey")))))) (DoLet false false (PVar "unknown") (EApp (EApp (EVar "unaccounted") (EVar "snap")) (EVar "target"))) (DoLet false false (PVar "places") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "siteKey") (EVar "s"))) (ELit LUnit)) (EVar "places")))) (EVar "unknown"))) (DoExpr (ERecordUpdate (EVar "found") ((fa "rfSites" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EApp (EVar "siteKey") (EVar "s"))) (EVar "places"))))) (EFieldAccess (EVar "found") "rfSites"))) (fa "rfUnaccounted" (EVar "unknown")) (fa "rfOperators" (EApp (EApp (EVar "operatorSites") (EVar "snap")) (EVar "target"))) (fa "rfSpellings" (EApp (EVar "spellingsOf") (EVar "target"))))))))
(DTypeSig false "siteKey" (TyFun (TyCon "Site") (TyCon "String")))
(DFunDef false "siteKey" ((PCon "Site" (PVar "path") (PVar "loc"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "placeKey") (EVar "loc"))))) (ELit (LString ""))))
(DTypeSig true "unaccounted" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Target") (TyApp (TyCon "List") (TyCon "Site")))))
(DFunDef false "unaccounted" ((PVar "snap") (PCon "OfLocal" (PVar "key") (PVar "name"))) (EBlock (DoLet false false (PVar "files") (EApp (EApp (EMethodRef "map") (ELam ((PCon "Site" (PVar "path") PWild)) (EVar "path"))) (EApp (EApp (EVar "localSites") (EVar "snap")) (EVar "key")))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PCon "Site" (PVar "path") PWild)) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "path")))) (EVar "files")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "name")) (EFieldAccess (EVar "snap") "snLeft")))))))
(DFunDef false "unaccounted" ((PVar "snap") (PCon "OfSymbol" (PVar "s"))) (EBlock (DoLet false false (PVar "names") (EBinOp "::" (EFieldAccess (EVar "s") "syName") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "s") "syKey")) (EFieldAccess (EVar "snap") "snRenames"))))) (DoExpr (EApp (EVar "ordered") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "name")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "name")) (EFieldAccess (EVar "snap") "snLeft"))))) (EApp (EVar "unique") (EVar "names")))))))
(DTypeSig true "isBuiltinName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isBuiltinName" ((PVar "ns") (PVar "name")) (ELetGroup ((lgb "contains'" (clause ((PVar "x") (PVar "xs")) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "x")))) (EVar "xs"))))) (EIf (EBinOp "==" (EVar "ns") (EVar "nsTy")) (EApp (EApp (EVar "contains'") (EVar "name")) (EVar "primitiveTypes")) (EIf (EBinOp "==" (EVar "ns") (EVar "nsCtor")) (EApp (EApp (EVar "contains'") (EVar "name")) (EVar "primitiveConstructors")) (EIf (EBinOp "==" (EVar "ns") (EVar "nsEffect")) (EApp (EApp (EVar "contains'") (EVar "name")) (EVar "builtInEffects")) (EIf (EBinOp "==" (EVar "ns") (EVar "nsField")) (EBinOp "==" (EVar "name") (EVar "refField")) (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit)))))))))
(DTypeSig true "refField" (TyCon "String"))
(DFunDef false "refField" () (ELit (LString "value")))
(DTypeSig false "spellingsOf" (TyFun (TyCon "Target") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "spellingsOf" ((PCon "OfSymbol" (PVar "s"))) (EIf (EBinOp "==" (EFieldAccess (EVar "s") "syModule") (ELit (LString "core"))) (EApp (EMethodRef "toList") (EApp (EVar "syntaxOf") (EFieldAccess (EVar "s") "syName"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "spellingsOf" (PWild) (EListLit))
(DTypeSig false "operatorSites" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Target") (TyApp (TyCon "List") (TyCon "Site")))))
(DFunDef false "operatorSites" ((PVar "snap") (PCon "OfSymbol" (PVar "s"))) (EIf (EBinOp "==" (EFieldAccess (EVar "s") "syModule") (ELit (LString "core"))) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "operatorsOf") (EFieldAccess (EVar "s") "syName")) (EApp (EDictApp "flatMap") (ELam ((PVar "key")) (EApp (EApp (EMethodRef "map") (EVar "siteOf")) (EApp (EApp (EVar "usesOf") (EFieldAccess (EVar "snap") "snIndex")) (EVar "key")))))) (EApp (EMethodRef "filter") (EVar "isPlaced"))) (EVar "ordered")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "operatorSites" (PWild PWild) (EListLit))
(DTypeSig false "operatorsOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "operatorsOf" ((PVar "name")) (EBlock (DoLet false true (PVar "calls") (ELam ((PVar "method")) (ELam ((PVar "op")) (EBinOp "==" (EApp (EVar "method") (EVar "op")) (EApp (EVar "Some") (EVar "name")))))) (DoLet false false (PVar "binary") (EApp (EApp (EMethodRef "filter") (EApp (EVar "calls") (EVar "binopDispatchMethod"))) (EListLit (ELit (LString "==")) (ELit (LString "/=")) (ELit (LString "<")) (ELit (LString ">")) (ELit (LString "<=")) (ELit (LString ">=")) (ELit (LString "++")) (ELit (LString "+")) (ELit (LString "-")) (ELit (LString "*")) (ELit (LString "/")) (ELit (LString "%"))))) (DoExpr (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "binaryKey")) (EVar "binary")) (EApp (EApp (EMethodRef "map") (EVar "unaryKey")) (EApp (EApp (EMethodRef "filter") (EApp (EVar "calls") (EVar "unopMethod"))) (EListLit (ELit (LString "-")))))))))
(DTypeSig false "syntaxOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "syntaxOf" ((POr (PLit (LString "andThen")) (PLit (LString "pure")))) (EApp (EVar "Some") (ELit (LString "`do` blocks"))))
(DFunDef false "syntaxOf" ((POr (PLit (LString "deferThen")) (PLit (LString "deferPure")))) (EApp (EVar "Some") (ELit (LString "`defer` blocks"))))
(DFunDef false "syntaxOf" ((PLit (LString "display"))) (EApp (EVar "Some") (ELit (LString "`\\{…}` in strings"))))
(DFunDef false "syntaxOf" ((PLit (LString "fromEntries"))) (EApp (EVar "Some") (ELit (LString "`Name { … }` literals"))))
(DFunDef false "syntaxOf" ((PLit (LString "fromInt"))) (EApp (EVar "Some") (ELit (LString "number literals"))))
(DFunDef false "syntaxOf" ((POr (PLit (LString "index")) (PLit (LString "slice")) (PLit (LString "sliceInclusiveEnd")))) (EApp (EVar "Some") (ELit (LString "`e[…]`"))))
(DFunDef false "syntaxOf" ((POr (PLit (LString "arbitrary")) (PLit (LString "shrink")))) (EApp (EVar "Some") (ELit (LString "`prop` parameters"))))
(DFunDef false "syntaxOf" (PWild) (EVar "None"))
(DTypeSig false "usesOfKey" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Symbol")) (TyFun (TyCon "String") (TyCon "References"))))))
(DFunDef false "usesOfKey" ((PVar "snap") (PVar "withDefinition") (PVar "symbol") (PVar "key")) (EBlock (DoLet false false (PVar "index") (EFieldAccess (EVar "snap") "snIndex")) (DoLet false false (PVar "declared") (EIf (EVar "withDefinition") (EApp (EApp (EApp (EVar "declarationSites") (EVar "snap")) (EVar "symbol")) (EVar "key")) (EListLit))) (DoLet false false (PTuple (PVar "placed") (PVar "unnamed")) (EApp (EApp (EVar "partitionSites") (EVar "snap")) (EApp (EApp (EMethodRef "map") (EVar "siteOf")) (EApp (EApp (EVar "usesOf") (EMethodRef "index")) (EVar "key"))))) (DoLet false false (PTuple (PVar "loose") (PVar "unplaced")) (EApp (EApp (EVar "splitLoose") (EVar "snap")) (EApp (EApp (EVar "looseUsesOf") (EMethodRef "index")) (EVar "key")))) (DoExpr (ERecordUpdate (EVar "noReferences") ((fa "rfSites" (EApp (EVar "ordered") (EBinOp "++" (EBinOp "++" (EVar "declared") (EVar "placed")) (EVar "loose")))) (fa "rfImports" (EApp (EVar "ordered") (EApp (EApp (EMethodRef "map") (EVar "siteOf")) (EApp (EApp (EVar "importSitesOf") (EMethodRef "index")) (EVar "key"))))) (fa "rfUnplaced" (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (ETuple (EVar "s") (ELit (LInt 1))))) (EVar "unnamed")) (EVar "unplaced"))))))))
(DTypeSig true "ordered" (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyCon "List") (TyCon "Site"))))
(DFunDef false "ordered" ((PVar "sites")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple PWild (PVar "s"))) (EVar "s"))) (EApp (EVar "dedupe") (EApp (EApp (EVar "sortOn") (EVar "fst")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (ETuple (EApp (EVar "siteOrder") (EVar "s")) (EVar "s")))) (EVar "sites"))))))
(DTypeSig false "dedupe" (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Int")) (TyCon "Site"))) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Int")) (TyCon "Site")))))
(DFunDef false "dedupe" ((PCons (PVar "a") (PCons (PVar "b") (PVar "rest")))) (EIf (EBinOp "==" (EApp (EVar "fst") (EVar "a")) (EApp (EVar "fst") (EVar "b"))) (EApp (EVar "dedupe") (EBinOp "::" (EVar "a") (EVar "rest"))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "a") (EApp (EVar "dedupe") (EBinOp "::" (EVar "b") (EVar "rest")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "dedupe" ((PVar "xs")) (EVar "xs"))
(DTypeSig false "declarationSites" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "Option") (TyCon "Symbol")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Site"))))))
(DFunDef false "declarationSites" ((PVar "snap") (PCon "None") (PVar "key")) (EApp (EApp (EVar "localSites") (EVar "snap")) (EVar "key")))
(DFunDef false "declarationSites" ((PVar "snap") (PCon "Some" (PVar "s")) (PVar "key")) (EBlock (DoLet false false (PVar "sites") (EIf (EFieldAccess (EVar "s") "syExact") (EApp (EApp (EMethodRef "filter") (EApp (EVar "isOwnSite") (EVar "s"))) (EApp (EApp (EMethodRef "map") (EVar "siteOf")) (EApp (EApp (EVar "defsOf") (EFieldAccess (EVar "snap") "snIndex")) (EVar "key")))) (EApp (EApp (EVar "memberSites") (EVar "snap")) (EVar "s")))) (DoExpr (EApp (EApp (EMethodRef "filter") (EApp (EVar "inProjectSite") (EVar "snap"))) (EVar "sites")))))
(DTypeSig false "isOwnSite" (TyFun (TyCon "Symbol") (TyFun (TyCon "Site") (TyCon "Bool"))))
(DFunDef false "isOwnSite" ((PVar "s") (PCon "Site" (PVar "path") (PVar "loc"))) (EBlock (DoLet false false (PCon "Site" (PVar "home") PWild) (EFieldAccess (EVar "s") "sySite")) (DoExpr (EBinOp "||" (EBinOp "/=" (EFieldAccess (EVar "s") "syKind") (EVar "KindField")) (EBinOp "&&" (EBinOp "==" (EVar "path") (EVar "home")) (EApp (EApp (EDictApp "any") (ELam ((PTuple (PVar "first") (PVar "last"))) (EBinOp "&&" (EBinOp ">=" (EApp (EVar "locLine") (EVar "loc")) (EVar "first")) (EBinOp "<=" (EApp (EVar "locLine") (EVar "loc")) (EVar "last"))))) (EFieldAccess (EVar "s") "syRows")))))))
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
(DTypeSig false "splitLoose" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "LooseUse")) (TyTuple (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyCon "List") (TyTuple (TyCon "Site") (TyCon "Int")))))))
(DFunDef false "splitLoose" ((PVar "snap") (PVar "uses")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "u")) (EApp (EApp (EVar "inProject") (EVar "snap")) (EFieldAccess (EVar "u") "luUri")))) (EVar "uses"))) (DoLet false false (PVar "counts") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "order") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "u")) (EIf (EApp (EVar "isNone") (EFieldAccess (EVar "u") "luAt")) (EBlock (DoLet false false (PVar "site") (EApp (EApp (EVar "Site") (EFieldAccess (EVar "u") "luUri")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EFieldAccess (EVar "u") "luFirst")) (ELit (LInt 0))) (EFieldAccess (EVar "u") "luLast")) (ELit (LInt 0))))) (DoLet false false (PVar "id") (EApp (EVar "siteKey") (EVar "site"))) (DoExpr (EMatch (EApp (EApp (EVar "hmGet") (EVar "id")) (EVar "counts")) (arm (PCon "Some" (PVar "n")) () (EApp (EApp (EApp (EVar "hmSet") (EVar "id")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "counts"))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "site") (EUnOp "!" (EVar "order"))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "id")) (ELit (LInt 1))) (EVar "counts")))))))) (ELit LUnit)))) (EVar "own"))) (DoExpr (ETuple (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "u")) (EApp (EApp (EMethodRef "map") (EApp (EVar "Site") (EFieldAccess (EVar "u") "luUri"))) (EFieldAccess (EVar "u") "luAt")))) (EVar "own")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "site")) (ETuple (EVar "site") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "hmGet") (EApp (EVar "siteKey") (EVar "site"))) (EVar "counts")))))) (EApp (EVar "reverse") (EUnOp "!" (EVar "order"))))))))
(DTypeSig false "fieldReferences" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Bool") (TyFun (TyCon "Symbol") (TyCon "References")))))
(DFunDef false "fieldReferences" ((PVar "snap") (PVar "withDefinition") (PVar "s")) (EBlock (DoLet false false (PVar "keys") (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "?ext\t")) (EApp (EVar "$core.display") (EVar "nsField"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EApp (EApp (EApp (EVar "mkKey") (EVar "m")) (EVar "nsField")) (EFieldAccess (EVar "s") "syName")))) (EApp (EVar "unique") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "x")) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "x") "syKind") (EVar "KindField")) (EBinOp "==" (EFieldAccess (EVar "x") "syName") (EFieldAccess (EVar "s") "syName"))) (EApp (EVar "Some") (EFieldAccess (EVar "x") "syModule")) (EVar "None")))) (EApp (EMethodRef "toList") (EFieldAccess (EVar "snap") "snSymbols"))))))) (DoLet false false (PVar "filed") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "usesOfKey") (EVar "snap")) (EVar "False")) (EVar "None"))) (EVar "keys"))) (DoLet false false (PVar "answers") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "certain") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "answers")) (arm (PCon "Some" (PVar "b")) () (EVar "b")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "names") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EApp (EApp (EVar "symbolsOfKey") (EVar "snap")) (EApp (EApp (EApp (EVar "mkKey") (EVar "m")) (EVar "nsField")) (EFieldAccess (EVar "s") "syName"))))) (EApp (EApp (EVar "modulesReached") (EVar "snap")) (EVar "path")))) (DoLet false false (PVar "b") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EFieldAccess (EVar "x") "syOrdinal"))) (EVar "names"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "b")) (EVar "answers"))) (DoExpr (EVar "b"))))))) (DoLet false false (PVar "sites") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "rfSites"))) (EVar "filed"))) (DoLet false false (PVar "mayReadRef") (EIf (EBinOp "==" (EFieldAccess (EVar "s") "syName") (EVar "refField")) (EApp (EVar "followsDot") (EVar "snap")) (ELam (PWild) (EVar "False")))) (DoLet false true (PVar "reading") (ELam ((PAs "site" (PCon "Site" (PVar "path") (PVar "loc")))) (EBlock (DoLet false false (PVar "c") (EApp (EVar "certain") (EVar "path"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "s") "syOrdinal")))) (EVar "c"))) (ETuple (EVar "False") (EVar "False")) (EIf (EBinOp "==" (EApp (EMethodRef "length") (EVar "c")) (ELit (LInt 1))) (ETuple (EVar "True") (EApp (EVar "mayReadRef") (EVar "site"))) (EMatch (EApp (EApp (EApp (EVar "headSymbols") (EVar "snap")) (EVar "path")) (EVar "loc")) (arm (PList) () (ETuple (EVar "True") (EVar "True"))) (arm (PVar "heads") () (ETuple (EApp (EApp (EDictApp "any") (EApp (EVar "declaredWith") (EVar "s"))) (EVar "heads")) (EBinOp ">" (EApp (EMethodRef "length") (EVar "heads")) (ELit (LInt 1)))))))))))) (DoLet false false (PVar "read") (EApp (EApp (EMethodRef "map") (ELam ((PVar "site")) (ETuple (EVar "site") (EApp (EVar "reading") (EVar "site"))))) (EVar "sites"))) (DoLet false false (PVar "mine") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "site") (PVar "how"))) (EIf (EBinOp "==" (EVar "how") (ETuple (EVar "True") (EVar "False"))) (EApp (EVar "Some") (EVar "site")) (EVar "None")))) (EVar "read"))) (DoLet false false (PVar "shared") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "site") (PVar "how"))) (EIf (EBinOp "==" (EVar "how") (ETuple (EVar "True") (EVar "True"))) (EApp (EVar "Some") (EVar "site")) (EVar "None")))) (EVar "read"))) (DoLet false false (PVar "declared") (EIf (EVar "withDefinition") (EApp (EApp (EApp (EVar "declarationSites") (EVar "snap")) (EApp (EVar "Some") (EVar "s"))) (EFieldAccess (EVar "s") "syKey")) (EListLit))) (DoExpr (ERecordUpdate (EVar "noReferences") ((fa "rfSites" (EApp (EVar "ordered") (EBinOp "++" (EVar "declared") (EVar "mine")))) (fa "rfUnplaced" (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PCon "Site" (PVar "path") PWild) PWild)) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "s") "syOrdinal")))) (EApp (EVar "certain") (EVar "path"))))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "rfUnplaced"))) (EVar "filed")))) (fa "rfPossible" (EApp (EVar "ordered") (EVar "shared"))))))))
(DTypeSig true "followsDot" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Site") (TyCon "Bool"))))
(DFunDef false "followsDot" ((PVar "snap") (PCon "Site" (PVar "path") (PVar "loc"))) (EApp (EApp (EDictApp "any") (ELam ((PVar "t")) (EBinOp "&&" (EFieldAccess (EVar "t") "tkAfterDot") (EBinOp "==" (EApp (EVar "placeKey") (EFieldAccess (EVar "t") "tkLoc")) (EApp (EVar "placeKey") (EVar "loc")))))) (EApp (EApp (EVar "tokensOf") (EVar "snap")) (EVar "path"))))
(DData Public "Implementation" () ((variant "Implementation" (ConNamed (field "imInterface" (TyCon "String")) (field "imHeader" (TyCon "String")) (field "imSite" (TyCon "Site")) (field "imMethod" (TyApp (TyCon "Option") (TyCon "Site"))) (field "imDerived" (TyCon "Bool")) (field "imLibrary" (TyCon "Bool"))))) ())
(DTypeSig true "implementations" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Implementation"))))))
(DFunDef false "implementations" ((PVar "snap") (PVar "s")) (EMatch (EFieldAccess (EVar "s") "syKind") (arm (PCon "KindInterface") () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "instances") (EVar "snap")) (ELam ((PVar "i")) (EBinOp "==" (EFieldAccess (EVar "i") "isIface") (EFieldAccess (EVar "s") "syKey")))) (EVar "None")))) (arm (PCon "KindType") () (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "headOfAlias") (EVar "snap")) (EFieldAccess (EVar "s") "syKey"))) (DoLet false true (PVar "isIt") (ELam ((PVar "key")) (EBinOp "==" (EApp (EApp (EVar "headOfAlias") (EVar "snap")) (EVar "key")) (EVar "named")))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EVar "instances") (EVar "snap")) (ELam ((PVar "i")) (EApp (EApp (EDictApp "any") (EVar "isIt")) (EFieldAccess (EVar "i") "isTypes")))) (EVar "None")))))) (arm (PCon "KindMethod") () (EBlock (DoLet false false (PVar "iface") (EApp (EApp (EApp (EVar "mkKey") (EFieldAccess (EVar "s") "syModule")) (EVar "nsTy")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EFieldAccess (EVar "s") "syOwner")))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EVar "instances") (EVar "snap")) (ELam ((PVar "i")) (EBinOp "==" (EFieldAccess (EVar "i") "isIface") (EVar "iface")))) (EApp (EVar "Some") (EFieldAccess (EVar "s") "syName"))))))) (arm PWild () (EVar "None"))))
(DTypeSig true "implSubjects" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyApp (TyCon "List") (TyCon "Symbol")))))
(DFunDef false "implSubjects" ((PVar "snap") (PVar "s")) (EMatch (EFieldAccess (EVar "s") "syOwner") (arm (PCon "Some" (PVar "owner")) ((GBool (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindMethod")))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "o")) (EBinOp "==" (EFieldAccess (EVar "o") "syKind") (EVar "KindInterface")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EApp (EApp (EApp (EVar "mkKey") (EFieldAccess (EVar "s") "syModule")) (EVar "nsTy")) (EVar "owner"))) (EFieldAccess (EVar "snap") "snByKey"))))) (arm PWild () (EListLit (EVar "s")))))
(DTypeSig false "headOfAlias" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "headOfAlias" ((PVar "snap")) (ELetGroup ((lgb "go" (clause ((PVar "fuel") (PVar "key")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "snap") "snAliases")) (arm (PCon "Some" (PVar "head")) ((GBool (EBinOp ">" (EVar "fuel") (ELit (LInt 0))))) (EApp (EApp (EVar "go") (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (EVar "head"))) (arm PWild () (EVar "key")))))) (EApp (EVar "go") (EVar "aliasLimit"))))
(DTypeSig false "aliasLimit" (TyCon "Int"))
(DFunDef false "aliasLimit" () (ELit (LInt 100)))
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
(DData Public "Filter" () ((variant "Filter" (ConNamed (field "fiText" (TyCon "String")) (field "fiKind" (TyApp (TyCon "Option") (TyCon "SymbolKind"))) (field "fiScope" (TyCon "Scope")) (field "fiExported" (TyCon "Bool"))))) ())
(DTypeSig true "search" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Filter") (TyApp (TyCon "List") (TyCon "Symbol")))))
(DFunDef false "search" ((PVar "snap") (PVar "wanted")) (EBlock (DoLet false false (PTuple (PVar "inModule") (PVar "name")) (EApp (EVar "splitQuery") (EFieldAccess (EVar "wanted") "fiText"))) (DoLet false false (PVar "lowered") (EApp (EVar "toLower") (EVar "name"))) (DoLet false true (PVar "rank") (ELam ((PVar "s")) (EIf (EBinOp "==" (EFieldAccess (EVar "s") "syName") (EVar "name")) (ELit (LInt 0)) (EBlock (DoLet false false (PVar "own") (EApp (EVar "toLower") (EFieldAccess (EVar "s") "syName"))) (DoExpr (EIf (EBinOp "==" (EVar "own") (EVar "lowered")) (ELit (LInt 1)) (EIf (EApp (EApp (EVar "startsWith") (EVar "lowered")) (EVar "own")) (ELit (LInt 2)) (EIf (EApp (EApp (EVar "contains") (EVar "lowered")) (EVar "own")) (ELit (LInt 3)) (ELit (LInt 4)))))))))) (DoLet false true (PVar "keep") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "wanted") "fiKind") (EVar "None")) (EBinOp "==" (EFieldAccess (EVar "wanted") "fiKind") (EApp (EVar "Some") (EFieldAccess (EVar "s") "syKind")))) (EApp (EApp (EVar "inScope") (EFieldAccess (EVar "wanted") "fiScope")) (EVar "s"))) (EBinOp "||" (EFieldAccess (EVar "s") "syPublic") (EApp (EVar "not") (EFieldAccess (EVar "wanted") "fiExported")))) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "inModule") (ELit (LString ""))) (EBinOp "==" (EFieldAccess (EVar "s") "syModule") (EVar "inModule"))) (EApp (EApp (EVar "endsWith") (EBinOp "++" (EBinOp "++" (ELit (LString ".")) (EApp (EVar "$core.display") (EVar "inModule"))) (ELit (LString "")))) (EFieldAccess (EVar "s") "syModule")))))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EMethodRef "toList") (EFieldAccess (EVar "snap") "snSymbols")) (EApp (EMethodRef "filterMap") (ELam ((PVar "s")) (EIf (EApp (EVar "keep") (EVar "s")) (EBlock (DoLet false false (PVar "r") (EApp (EVar "rank") (EVar "s"))) (DoExpr (EIf (EBinOp "<" (EVar "r") (ELit (LInt 4))) (EApp (EVar "Some") (ETuple (EVar "r") (EVar "s"))) (EVar "None")))) (EVar "None"))))) (EApp (EVar "sortOn") (ELam ((PTuple (PVar "r") (PVar "s"))) (ETuple (EVar "r") (EFieldAccess (EVar "s") "syOrdinal"))))) (EApp (EMethodRef "map") (EVar "snd"))))))
(DTypeSig true "inScope" (TyFun (TyCon "Scope") (TyFun (TyCon "Symbol") (TyCon "Bool"))))
(DFunDef false "inScope" ((PCon "Everywhere") PWild) (EVar "True"))
(DFunDef false "inScope" ((PCon "InProject") (PVar "s")) (EApp (EVar "not") (EFieldAccess (EVar "s") "syLibrary")))
(DFunDef false "inScope" ((PCon "InLibrary") (PVar "s")) (EFieldAccess (EVar "s") "syLibrary"))
(DTypeSig false "splitQuery" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "splitQuery" ((PVar "text")) (EMatch (EApp (EVar "reverse") (EApp (EApp (EVar "split") (ELit (LString "."))) (EApp (EVar "trim") (EVar "text")))) (arm (PCons (PVar "name") (PCons (PVar "m") (PVar "ms"))) () (ETuple (EApp (EApp (EVar "join") (ELit (LString "."))) (EApp (EVar "reverse") (EBinOp "::" (EVar "m") (EVar "ms")))) (EVar "name"))) (arm PWild () (ETuple (ELit (LString "")) (EApp (EVar "trim") (EVar "text"))))))
(DTypeSig true "named" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Symbol")))))
(DFunDef false "named" ((PVar "snap") (PVar "text")) (EBlock (DoLet false false (PTuple (PVar "kind") (PVar "dotted")) (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString " "))) (EApp (EVar "trim") (EVar "text")))) (arm (PList (PVar "word") (PVar "rest")) () (ETuple (EApp (EApp (EDictApp "find") (ELam ((PVar "k")) (EBinOp "==" (EApp (EVar "kindName") (EVar "k")) (EVar "word")))) (EVar "symbolKinds")) (EVar "rest"))) (arm PWild () (ETuple (EVar "None") (EApp (EVar "trim") (EVar "text")))))) (DoLet false false (PTuple (PVar "within") (PVar "name")) (EApp (EVar "splitQuery") (EVar "dotted"))) (DoLet false true (PVar "isUnder") (ELam ((PVar "path")) (EBinOp "||" (EBinOp "==" (EVar "within") (EVar "path")) (EApp (EApp (EVar "endsWith") (EBinOp "++" (EBinOp "++" (ELit (LString ".")) (EApp (EVar "$core.display") (EVar "within"))) (ELit (LString "")))) (EVar "path"))))) (DoLet false true (PVar "qualifies") (ELam ((PVar "s")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "."))) (EVar "within"))) (EBinOp "==" (EApp (EVar "moduleQualifier") (EFieldAccess (EVar "s") "syModule")) (EVar "within"))))) (DoLet false true (PVar "keep") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "s") "syName") (EVar "name")) (EBinOp "||" (EBinOp "==" (EVar "kind") (EVar "None")) (EBinOp "==" (EVar "kind") (EApp (EVar "Some") (EFieldAccess (EVar "s") "syKind"))))) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "within") (ELit (LString ""))) (EApp (EVar "isUnder") (EFieldAccess (EVar "s") "syModule"))) (EApp (EVar "qualifies") (EVar "s"))) (EApp (EApp (EApp (EVar "option") (EVar "False")) (ELam ((PVar "o")) (EApp (EVar "isUnder") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syModule"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString "")))))) (EFieldAccess (EVar "s") "syOwner")))))) (DoLet false false (PVar "found") (EApp (EApp (EMethodRef "filter") (EVar "keep")) (EApp (EMethodRef "toList") (EFieldAccess (EVar "snap") "snSymbols")))) (DoLet false false (PVar "whole") (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EBinOp "==" (EFieldAccess (EVar "s") "syModule") (EVar "within")))) (EVar "found")) (arm (PList) () (EVar "found")) (arm (PVar "exact") () (EVar "exact")))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EApp (EVar "not") (EFieldAccess (EVar "s") "syLibrary")))) (EVar "whole")) (arm (PList) () (EVar "whole")) (arm (PVar "own") () (EVar "own"))))))
(DTypeSig true "symbolKinds" (TyApp (TyCon "List") (TyCon "SymbolKind")))
(DFunDef false "symbolKinds" () (EListLit (EVar "KindValue") (EVar "KindType") (EVar "KindInterface") (EVar "KindConstructor") (EVar "KindField") (EVar "KindMethod") (EVar "KindEffect")))
(DData Public "Detail" () ((variant "Detail" (ConNamed (field "dtSymbol" (TyCon "Symbol")) (field "dtSite" (TyCon "Site")) (field "dtSignature" (TyCon "String")) (field "dtDoc" (TyCon "String"))))) ())
(DTypeSig true "detailsOf" (TyFun (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Symbol")) (TyApp (TyCon "List") (TyCon "Detail"))))))
(DFunDef false "detailsOf" ((PVar "docsAbove") (PVar "snap") (PVar "symbols")) (EBlock (DoLet false false (PVar "docs") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "byFile") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "s")) (EBlock (DoLet false false (PCon "Site" (PVar "path") PWild) (EFieldAccess (EVar "s") "sySite")) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EBinOp "::" (EVar "s") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "byFile"))))) (EVar "byFile")))))) (EVar "symbols"))) (DoLet false false (PVar "paths") (EApp (EVar "unique") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (ELet false (PCon "Site" (PVar "path") PWild) (EFieldAccess (EVar "s") "sySite") (EVar "path")))) (EVar "symbols")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "byFile")))) (DoLet false false (PVar "sites") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (ETuple (EVar "s") (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "s") "sySite")) (EApp (EApp (EVar "definitionSite") (EVar "snap")) (EApp (EVar "OfSymbol") (EVar "s"))))))) (EVar "own"))) (DoLet false false (PVar "texts") (EApp (EApp (EVar "docsAbove") (EApp (EApp (EVar "textOf") (EVar "snap")) (EVar "path"))) (EApp (EApp (EMethodRef "map") (EVar "docLine")) (EVar "sites")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PTuple (PVar "s") (PVar "site")) (PVar "doc"))) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "s") "syOrdinal")) (EApp (EApp (EApp (EApp (EVar "detail") (EVar "snap")) (EVar "s")) (EVar "site")) (EVar "doc"))) (EVar "docs")))) (EApp (EApp (EVar "zip") (EVar "sites")) (EVar "texts"))))))) (EVar "paths"))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "s")) (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "s") "syOrdinal")) (EVar "docs")))) (EVar "symbols")))))
(DTypeSig false "isMemberKind" (TyFun (TyCon "SymbolKind") (TyCon "Bool")))
(DFunDef false "isMemberKind" ((PVar "k")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "k") (EVar "KindConstructor")) (EBinOp "==" (EVar "k") (EVar "KindField"))) (EBinOp "==" (EVar "k") (EVar "KindMethod"))))
(DTypeSig false "docLine" (TyFun (TyTuple (TyCon "Symbol") (TyCon "Site")) (TyCon "Int")))
(DFunDef false "docLine" ((PTuple (PVar "s") (PCon "Site" PWild (PVar "loc")))) (EIf (EApp (EVar "isMemberKind") (EFieldAccess (EVar "s") "syKind")) (EApp (EVar "locLine") (EVar "loc")) (EFieldAccess (EVar "s") "syFirst")))
(DTypeSig false "detail" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyFun (TyCon "Site") (TyFun (TyCon "String") (TyCon "Detail"))))))
(DFunDef false "detail" ((PVar "snap") (PVar "s") (PVar "site") (PVar "doc")) (ERecordCreate "Detail" ((fa "dtSymbol" (EVar "s")) (fa "dtSite" (EVar "site")) (fa "dtSignature" (EApp (EApp (EApp (EVar "writtenAt") (EVar "snap")) (EVar "s")) (EVar "site"))) (fa "dtDoc" (EVar "doc")))))
(DTypeSig true "signatureOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyCon "String"))))
(DFunDef false "signatureOf" ((PVar "snap") (PVar "s")) (EApp (EApp (EApp (EVar "writtenAt") (EVar "snap")) (EVar "s")) (EFieldAccess (EVar "s") "sySite")))
(DTypeSig false "writtenAt" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyFun (TyCon "Site") (TyCon "String")))))
(DFunDef false "writtenAt" ((PVar "snap") (PVar "s") (PCon "Site" (PVar "path") (PVar "loc"))) (EBlock (DoLet false false (PVar "text") (EApp (EApp (EVar "linesOf") (EVar "snap")) (EVar "path"))) (DoExpr (EApp (EVar "trim") (EIf (EApp (EVar "isMemberKind") (EFieldAccess (EVar "s") "syKind")) (EApp (EApp (EApp (EVar "sliceLines") (EVar "text")) (EApp (EVar "locLine") (EVar "loc"))) (EApp (EVar "locLine") (EVar "loc"))) (EIf (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindValue")) (EApp (EApp (EApp (EVar "sliceLines") (EVar "text")) (EFieldAccess (EVar "s") "syFirst")) (EApp (EApp (EVar "signatureEnd") (EVar "text")) (EVar "s"))) (EApp (EApp (EApp (EVar "sliceLines") (EVar "text")) (EFieldAccess (EVar "s") "syFirst")) (EApp (EApp (EMethodRef "min") (EFieldAccess (EVar "s") "syLast")) (EBinOp "+" (EFieldAccess (EVar "s") "syFirst") (ELit (LInt 11)))))))))))
(DTypeSig false "signatureEnd" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Symbol") (TyCon "Int"))))
(DFunDef false "signatureEnd" ((PVar "text") (PVar "s")) (EBlock (DoLet false false (PCon "Site" PWild (PVar "loc")) (EFieldAccess (EVar "s") "sySite")) (DoLet false false (PVar "head") (EApp (EApp (EApp (EVar "sliceLines") (EVar "text")) (EApp (EVar "locLine") (EVar "loc"))) (EApp (EVar "locLine") (EVar "loc")))) (DoLet false false (PVar "after") (EApp (EApp (EApp (EVar "stringSlice") (EApp (EApp (EMethodRef "min") (EApp (EVar "stringLength") (EVar "head"))) (EBinOp "+" (EApp (EVar "locCol") (EVar "loc")) (EApp (EVar "stringLength") (EFieldAccess (EVar "s") "syName"))))) (EApp (EVar "stringLength") (EVar "head"))) (EVar "head"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString ":"))) (EApp (EVar "trim") (EVar "after"))) (EFieldAccess (EVar "s") "syLast") (EApp (EVar "locLine") (EVar "loc"))))))
(DTypeSig true "declarationText" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyCon "String"))))
(DFunDef false "declarationText" ((PVar "snap") (PVar "s")) (EBlock (DoLet false false (PCon "Site" (PVar "path") PWild) (EFieldAccess (EVar "s") "sySite")) (DoLet false false (PVar "rows") (EIf (EApp (EVar "isMemberKind") (EFieldAccess (EVar "s") "syKind")) (EListLit (ETuple (EFieldAccess (EVar "s") "syFirst") (EFieldAccess (EVar "s") "syLast"))) (EApp (EVar "unique") (EApp (EVar "sort") (EFieldAccess (EVar "s") "syRows"))))) (DoExpr (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "a") (PVar "b"))) (EApp (EApp (EApp (EVar "sliceLines") (EApp (EApp (EVar "linesOf") (EVar "snap")) (EVar "path"))) (EVar "a")) (EVar "b")))) (EVar "rows"))))))
(DTypeSig false "sliceLines" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "sliceLines" ((PVar "rows") (PVar "first") (PVar "last")) (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "n")) (EApp (EApp (EVar "arrayAt") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rows")))) (ERangeList (EVar "first") (EVar "last") true))))
