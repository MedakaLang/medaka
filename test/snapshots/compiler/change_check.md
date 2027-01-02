# META
source_lines=1130
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/change_check.mdk — what a change of some files does to the diagnostics
-- of a project, without writing it.
--
-- Both sides are checked by this compiler, under one target profile, from the texts of
-- one `Snapshot`; the change replaces some of them in memory.  What a check of a file
-- reports covers every module the file imports, so the files to check are the programs
-- and test files that lead to a changed file: each file nothing else among the
-- dependents imports, and each one that reads other files on its own than below them.
-- Checking those checks every dependent.
--
-- The entries that can be are loaded together, so that a module many of them import is
-- checked once (`Joint`).  The work is bounded by the number of files the checks load,
-- and a caller may bound the time of the checks made one by one: those a changed file
-- needs are made whatever they take, and each other one is started only while the caller
-- allows.  A dependent left out is listed, never passed over.  So is one whose types were not checked, because a name in
-- it, or in a file it imports, does not resolve.

import types.tc_drive.{DriveInputs(..)}
import driver.diagnostic_value.{Diag(..), diagIdKind, diagIdText, eachPlace}
import driver.interface_files.{PreludeInputs(..)}
import driver.diagnostics.{
  CheckDrive(..), ProjectAnalysis(..), ProjectLoad(..), analyzeProjectResolved,
  checkQuery, diagIsError, freshLoad
}
import driver.stdlib_exports.{stdlibExportsReader}
import driver.main_shape.{mainShapeWarnings}
import driver.load_records.{idAndDecls}
import driver.project_manifest.{readDeps}
import driver.module_trust.{stdlibOwnership}
import driver.search_roots.{targetSearchRoots}
import driver.profile_select.{carryManifestProfile}
import frontend.ast.{Decl, Loc(..), Ns(..)}
import frontend.name_scope.{declaredNames}
import frontend.parser.{parseLocatedResult}
import hash_map.{HashMap, get as hmGet, insertInPlace as hmSet, new as hmNew}
import hash_map as H
import list.{head, indexed, partition, reverse, sort, sortOn, take, unique}
import string.{
  chars, contains as hasText, endsWith, replaceAll, split, stripPrefix,
  stripSuffix
}
import support.char.{isDigit, isLower}
import support.ordmap.{OrdMap, omEmpty}
import support.path.{canonicalOrSelf, dirOf}
import support.util.{joinWith, lookupAssoc}
import tools.agent_symbols.{
  Checked(..), Snapshot, Source(..), checkedOnce, importsByModule,
  pathInSnapshot, projectSources, secondPaths, snapshotRoot, sourceText,
  wasChecked, writtenImports
}
import tools.diagnostic_delta.{Delta(..), Finding(..), deltaOf}
import tools.target_gate.{withTargetRefusal}
import tools.text_edits.{FileEdit(..)}
import types.publish.{PartialAnalysis(..), PubScheme(..), TcReport(..)}
import types.repr.{Mono(..), Scheme(..), normalize}
import types.target_profile.{profileName, selectedProfile}
import types.typecheck.{driveInputsFor}

-- [ccEntries] are the programs and tests the checks loaded, [ccJoint] of them in one
-- load, and [ccChecked] the project's files those checks read.  [ccUnchecked] are the
-- dependents the bound left out, and
-- [ccAsModules] the programs checked only as modules of that one load, whose `main` no
-- check judged.
-- [ccUntypedBefore] and [ccUntypedAfter] are files whose types were not checked on that
-- side.  A diagnostic that is missing after the change from such a file is in
-- [ccUnknown], not among the ones that are gone.  [ccCompared] is False where only the
-- changed sources were checked (`checkAfterFirst`).
public export data ChangeCheck = ChangeCheck {
  ccDelta : Delta,
  ccUnknown : List Finding,
  ccEntries : List String,
  ccJoint : Int,
  ccAsModules : List String,
  ccChecked : List String,
  ccUnchecked : List String,
  ccUntypedBefore : List String,
  ccUntypedAfter : List String,
  ccProfile : Option String,
  ccCompared : Bool,
}

-- ── dependents ───────────────────────────────────────────────────────────────

-- The project's import graph.  A load looks for the imports of its entry in the entry's
-- directory, its home, before the project's, and for those of any other file after it
-- (`driver.import_edges.contextRootOf`), so one file can import different ones in two loads.
data Graph = Graph {
  -- which files may import a file, whatever the entry
  grImporters : HashMap String (List String),
  -- [grReads entry path] is what the file at [path] imports in a load of [entry]
  grReads : String -> String -> List String,
  -- whether a directory is the home of a file some import could mean
  grIsHome : String -> Bool,
  -- how many files a load of the files together reads, the library's included
  grWeight : List String -> Int,
}

graphOf : String -> Snapshot -> <IO> Graph
graphOf stdlibDir snap =
  let sources = projectSources snap
  let root = snapshotRoot snap
  -- A file by each path that leads to it: an import through a link in the
  -- project reads the file the link stands for.
  let second = secondPaths snap
  let files = hmNew ()
  each (s => hmSet s.scPath s.scPath files) sources
  each
    ((path, held) => if isNone (hmGet path files) then hmSet path held files)
    second
  let homes =
    unique
      (root
        :: map (s => dirOf s.scPath) sources
          ++ map ((path, _) => dirOf path) second)
  let shared =
    if root == stdlibDir || fileExists "\{root}/medaka.toml" then [root] else []
  let packages = setOf (map fst (readDeps root))
  let fileAt path = hmGet path files
  let importsOf =
    path =>
      map
        (filter (m => isNone (hmGet (firstSegment m) packages)))
        (writtenImports snap path)
  let spellings =
    unique (flatMap (s => flatMap identity (importsOf s.scPath)) sources)
  let heldIn dir =
    filter (path => isSome (fileAt path)) (map (fileOfImport dir) spellings)
  let homeKey = remembered (home =>
    if any (== home) shared then "" else joinWith "\n" (heldIn home))
  let reads dirs path =
    let here m = map (dir => fileOfImport dir m) dirs
    unique
      (filterMap
        (ms => head (filterMap fileAt (flatMap here ms)))
        (importsOf path))
  let readsOf = hmNew ()
  let places = remembered (m =>
    unique (filterMap fileAt (map (dir => fileOfImport dir m) homes)))
  let importers = hmNew ()
  each
    (s =>
      each
        (p => hmSet p (s.scPath :: optionOr [] (hmGet p importers)) importers)
        (unique (flatMap places (flatMap identity (importsOf s.scPath)))))
    sources
  let modules = importsByModule snap
  let moduleOf = hmNew ()
  each (s => hmSet s.scPath s.scModule moduleOf) sources
  Graph {
    grImporters = importers,
    grReads =
      entry =>
        let home = dirOf entry
        let key = homeKey home
        path =>
          let isEntry = path == entry
          rememberedIn
            readsOf
            "\{if isEntry then "1" else "0"}\{key}\t\{path}"
            (() =>
              reads
                (if isEntry then home :: shared else shared ++ [home])
                path),
    grIsHome = home => homeKey home /= "",
    grWeight =
      paths =>
        length
          (closure
            (importedBy modules)
            (filterMap (path => hmGet path moduleOf) paths ++ ["core"])),
  }

importedBy : HashMap String (List String) -> String -> List String
importedBy table x = optionOr [] (hmGet x table)

export
firstSegment : String -> String
firstSegment spelling = optionOr spelling (head (split "." spelling))

-- The files of [snap]'s project that import a module of a package among [packages].
export
packageReaders : Snapshot -> List String -> List String
packageReaders snap packages =
  let wanted = setOf packages
  let readsOne path =
    any
      (any (m => isSome (hmGet (firstSegment m) wanted)))
      (writtenImports snap path)
  filter readsOne (map (s => s.scPath) (projectSources snap))

-- The dependencies of the project at [root], by the names its imports use, through
-- which it reads a project among [changed] (canonical directories): one of them, or
-- one that depends on one of them in turn.
export
reachingPackages : String -> HashMap String Unit -> <IO> List String
reachingPackages root changed =
  let manifests = hmNew ()
  let depsOf real = match hmGet real manifests
    Some deps => deps
    None =>
      let deps = map (dep => canonicalOrSelf (snd dep)) (readDeps real)
      hmSet real deps manifests
      deps
  -- One search for each dependency, with its own set of directories met: an
  -- answer found while a cycle is open is not the answer of a directory on
  -- it, so none is kept from one search to the next.
  let reaches start =
    let met = hmNew ()
    let go real =
      if isSome (hmGet real met) then
        False
      else
        hmSet real () met
        isSome (hmGet real changed) || any go (depsOf real)
    go start
  map fst (filter (dep => reaches (canonicalOrSelf (snd dep))) (readDeps root))

fileOfImport : String -> String -> String
fileOfImport dir spelling = "\{dir}/\{replaceAll "." "/" spelling}.mdk"

-- [f], which computes each answer once.
export
remembered : (String -> <e> a) -> String -> <e> a
remembered f =
  let table = hmNew ()
  x => rememberedIn table x (() => f x)

rememberedIn : HashMap String a -> String -> (Unit -> <e> a) -> <e> a
rememberedIn table key make = match hmGet key table
  Some held => held
  None =>
    let value = make ()
    hmSet key value table
    value

-- The file a test file is the sibling of.  A load of the test reads that file only
-- when the test imports it, and then sees its private names.
subjectOf : (String -> Bool) -> String -> Option String
subjectOf exists path =
  if endsWith "_test.mdk" path then
    let subject = "\{stringSlice 0 (stringLength path - 9) path}.mdk"
    if exists subject then Some subject else None
  else
    None

-- [starts] and everything [next] leads to from them, in the order met.
closure : (String -> List String) -> List String -> List String
closure next starts =
  let seen = hmNew ()
  let order = Ref []
  visit next seen order starts
  reverse !order

visit : (String -> List String) ->
  HashMap String Unit ->
  Ref (List String) ->
  List String ->
  Unit
visit next seen order = go
  where
    go [] = ()
    go (x :: rest) =
      if isSome (hmGet x seen) then
        go rest
      else
        hmSet x () seen
        order := x :: !order
        go (next x ++ rest)

-- The project's files a load of [entry] reads.
loadedBy : Graph -> String -> List String
loadedBy graph entry = closure (graph.grReads entry) [entry]

-- The files to check one by one, the dependents of the change the checks reach, and the
-- others.  The first [scNeeded] of [scEntries] are the checks the changed files need,
-- and [scLeft] says how many more checks would reach the dependents the bound left out.
-- [scLater] are the programs of the joint load that the bound leaves no check of their
-- own for.
data Scope = Scope {
  scEntries : List String,
  scNeeded : Int,
  scLeft : Int,
  scLater : List String,
  scReached : List String,
  scUnreached : List String,
}

-- The entries a change of the files [changed] may show in: each file that nothing else
-- among the dependents imports, each program ([isProgram]), and each file that reads
-- other files on its own than below them.  A check of a program judges its `main`,
-- which the load of a file that imports the program does not, so a program is an
-- entry whatever imports it.
entriesIn : Graph -> (String -> Bool) -> List String -> List Entry
entriesIn graph isProgram changed =
  let mayDepend = closure (importedBy graph.grImporters) changed
  let among = setOf mayDepend
  let isTop path =
    isProgram path
      || not
        (any
          (p => p /= path && isSome (hmGet p among))
          (importedBy graph.grImporters path))
  let own = remembered (path => joinWith "\n" (loadedBy graph path))
  let entryOf = entryFor graph isProgram own changed
  let tops = filterMap entryOf (filter isTop mayDepend)
  let settled = setOf (flatMap (e => e.enAlike) tops)
  -- Any other file reads other files on its own than below the tops, or is in a cycle.
  -- What is met last is the furthest from the change.
  let others =
    filterMap
      (path =>
        if isSome (hmGet path settled) then
          None
        else
          let found = entryOf path
          each
            (p => hmSet p () settled)
            (flatMap (e => e.enAlike) (toList found))
          found)
      (reverse mayDepend)
  tops ++ others

-- The checks to make one by one for a change of the files [changed], loading about
-- [limit] files in all, beside a joint load of [members].  [programs] are the members
-- to check as programs too: the changed ones whatever the bound, the others within it.
-- Every changed file is checked, whatever the bound (`coverChanged`).
scopeAmong : Int ->
  List String ->
  List Entry ->
  List Entry ->
  List String ->
  Scope
scopeAmong limit changed entries members programs =
  let taken = setOf (map (e => e.enPath) members)
  let isProgram = setOf programs
  let asked = setOf changed
  let state = Chosen {
    chLeft = Ref limit,
    chDone = hmNew (),
    chSettled = hmNew (),
    chTaken = hmNew (),
    chEntries = Ref [],
  }
  each
    (e =>
      each (p => hmSet p () state.chDone) e.enCovers
      each (p => hmSet p () state.chSettled) e.enAlike)
    members
  let (own, later) =
    partition
      (e => isSome (hmGet e.enPath asked))
      (filter (e => isSome (hmGet e.enPath isProgram)) members)
  each (choose state) own
  let rest = filter (e => isNone (hmGet e.enPath taken)) entries
  -- A changed program is checked as one whatever the bound and whatever else reaches it.
  each
    (choose state)
    (filter (e => e.enProgram && isSome (hmGet e.enPath asked)) rest)
  coverChanged state rest changed
  let needed = length !state.chEntries
  let byReach = sortOn (e => (0 - length e.enCovers, e.enPath))
  each (e => if e.enWeight <= !state.chLeft then choose state e) (byReach later)
  let ranked = byReach rest
  each (coverWithin state) ranked
  let chosen = reverse !state.chEntries
  let isChosen = setOf chosen
  let reached = H.keys state.chDone
  let left = filter (brings state) rest
  let isLeft p = isNone (hmGet p state.chDone)
  let unreached =
    unique
      (sort
        (map (e => e.enPath) left
          ++ filter isLeft (flatMap (e => e.enCovers) rest)))
  -- The same choice with no bound says how many checks the bound left out.
  state.chLeft := sum (map (e => e.enWeight) rest)
  each (coverWithin state) ranked
  Scope {
    scEntries = chosen,
    scNeeded = needed,
    scLeft = length !state.chEntries - length chosen,
    scLater =
      filter (p => isNone (hmGet p isChosen)) (map (e => e.enPath) later),
    scReached = reached,
    scUnreached = unreached,
  }

-- [path] as an entry, when its load reads a changed file.  [own] is what a load of a file
-- reads, one a line.
entryFor : Graph ->
  (String -> Bool) ->
  (String -> String) ->
  List String ->
  String ->
  Option Entry
entryFor graph isProgram own changed path =
  let read = loadedBy graph path
  let held = setOf read
  let importers = hmNew ()
  each
    (file =>
      each
        (p => hmSet p (file :: importedBy importers p) importers)
        (graph.grReads path file))
    read
  let isAlike p =
    not (graph.grIsHome (dirOf p) || graph.grIsHome (dirOf path))
      || all (file => isSome (hmGet file held)) (split "\n" (own p))
  match filter (p => isSome (hmGet p held)) changed
    [] => None
    hit =>
      let leading = closure (importedBy importers) hit
      Some Entry {
        enPath = path,
        enCovers = leading,
        enAlike = filter isAlike leading,
        enWeight = graph.grWeight [path],
        enProgram = isProgram path,
      }

-- [enCovers] are the files that lead to a changed one in a load of [enPath], and
-- [enAlike] those of them that read nothing else in a load of their own.  [enProgram]
-- says the file declares `main`.
data Entry = Entry {
  enPath : String,
  enCovers : List String,
  enAlike : List String,
  enWeight : Int,
  enProgram : Bool,
}

-- Whether the source [text] declares `main`, as its parse says.  A text that does
-- not parse declares nothing to judge, and each load that reads it says so.  Only a
-- text that has the word is parsed.
export
declaresMain : String -> Bool
declaresMain text =
  hasText "main" text
    && (match parseLocatedResult text
      Ok decls => any (== "main") (declaredNames NsValue decls)
      Err _ => False)

-- What is chosen so far: the files that may still be loaded, the dependents reached,
-- those that need no load of their own, the entries taken, and the same, last first.
data Chosen = Chosen {
  chLeft : Ref Int,
  chDone : HashMap String Unit,
  chSettled : HashMap String Unit,
  chTaken : HashMap String Unit,
  chEntries : Ref (List String),
}

choose : Chosen -> Entry -> Unit
choose state e =
  hmSet e.enPath () state.chTaken
  state.chEntries := e.enPath :: !state.chEntries
  state.chLeft := !state.chLeft - e.enWeight
  each (p => hmSet p () state.chDone) e.enCovers
  each (p => hmSet p () state.chSettled) e.enAlike

-- Entries until every file of [changed] is reached: each time the one that reaches the
-- most of the files left, and of several the test of one of them, then the lightest.
coverChanged : Chosen -> List Entry -> List String -> Unit
coverChanged state entries changed = go ()
  where
    go _ =
      let left = setOf (filter (p => isNone (hmGet p state.chDone)) changed)
      match sortOn fst (filterMap (rankOf (p => isSome (hmGet p left))) entries)
        [] => ()
        (_, e) :: _ =>
          choose state e
          go ()

rankOf : (String -> Bool) -> Entry -> Option ((Int, Int, Int, String), Entry)
rankOf isLeft e =
  let reached = count isLeft e.enCovers
  let plain = if isNone (subjectOf isLeft e.enPath) then 1 else 0
  if reached == 0 then
    None
  else
    Some ((0 - reached, plain, e.enWeight, e.enPath), e)

-- Whether a check of [e] would find what no check taken so far does: a file not yet
-- read as it is read under [e], or the program [e] itself.
brings : Chosen -> Entry -> Bool
brings state e =
  isNone (hmGet e.enPath state.chTaken)
    && (e.enProgram || any (p => isNone (hmGet p state.chSettled)) e.enAlike)

coverWithin : Chosen -> Entry -> Unit
coverWithin state e =
  if brings state e && e.enWeight <= !state.chLeft then choose state e

export
setOf : List String -> HashMap String Unit
setOf xs =
  let table = hmNew ()
  each (x => hmSet x () table) xs
  table

-- ── many entries in one load ─────────────────────────────────────────────────

-- Entries to load together, from a file that imports each of them and that the project
-- does not hold.  A check of an entry checks every module of its load, so the checks of
-- a hundred tests check the modules they share a hundred times; one load checks each
-- module once.  What a check finds in a module does not depend on the unrelated modules
-- loaded beside it: an `impl` is in scope by import, and is declared with its interface
-- or its type.
--
-- An entry is loaded so when it can be imported by its path below the project's
-- directory, and when every file of its load imports the same files there as under the
-- entry itself (`driver.import_edges.contextRootOf`).  A check of a program also judges what
-- its `main` gives, which a load that imports the program does not; a `main` that gives
-- `Unit` leaves nothing to judge (`types.entry_outcome.mainIsUnitNow`), and a program
-- with any other is checked on its own too (`ownChecks`).  The load says which they
-- are: a module it could not type has no `main` to judge either.  A target profile judges an
-- entry as well, so under one every entry is checked alone.
data Joint = Joint { jnPath : String, jnText : String, jnMembers : List Entry }

-- The file a joint load starts from.  A test may import tests.
jointFile : String
jointFile = "medaka_joint_check_test.mdk"

-- A joint load of those of [entries] that can be in one, when they are two or more and
-- the load reads no more than [limit] files.
jointOf : Snapshot -> Graph -> Int -> List Entry -> Option Joint
jointOf snap graph limit entries =
  let root = snapshotRoot snap
  let path = "\{root}/\{jointFile}"
  let isAlike e =
    all
      (file => graph.grReads e.enPath file == graph.grReads path file)
      (loadedBy graph e.enPath)
  let members =
    filterMap
      (e => match spellingOf root e.enPath
        Some spelling if isAlike e => Some (e, spelling)
        _ => None)
      entries
  if length members < 2
    || isSome (sourceText snap path)
    || loadedTogether graph (map fst members) > limit then
    None
  else
    Some Joint {
      jnPath = path,
      jnText =
        joinWith
          ""
          (map
            ((i, (_, spelling)) => "import \{spelling} as J\{intToString i}\n")
            (indexed members)),
      jnMembers = map fst members,
    }

-- How the file at [path] is imported from [root], when its path below it spells a
-- module.
spellingOf : String -> String -> Option String
spellingOf root path = do
  below <- stripPrefix "\{root}/" path
  name <- stripSuffix ".mdk" below
  let segments = split "/" name
  if all isSegment segments then Some (joinWith "." segments) else None

isSegment : String -> Bool
isSegment segment = match chars segment
  first :: rest =>
    isLower first && all (c => isLower c || isDigit c || c == '_') rest
  [] => False

-- What names a joint load among the checks a snapshot keeps.
jointKey : Joint -> String
jointKey joint = "joint\t\{joinWith "\n" (map (e => e.enPath) joint.jnMembers)}"

-- What a load of [joint] finds in the files it reads, when it reads every member with
-- all it imports.  An error about a whole graph may hold in the load of one member, of
-- several or of none, so a load with one stands for no member's.  Two impls that
-- conflict are such an error, and so is one C symbol bound at two signatures; each is
-- filed under the module whose impl or binding is the second (`graphVerdicts`).  A
-- warning about two impls is of modules one of which imports the other, so it holds in
-- every load that reads its file.
checkJoint : PreludeInputs ->
  Snapshot ->
  Ref (OrdMap (List Decl)) ->
  (String -> Option String) ->
  Joint ->
  <IO> Checked
checkJoint toolchain snap parses textAt joint =
  let checked =
    checkEntry
      toolchain
      snap
      parses
      (Some (joint.jnPath, joint.jnText))
      textAt
      joint.jnPath
  let own = filter ((path, _) => path /= joint.jnPath) checked.ckFound
  let read = setOf (map fst own)
  let ofGraph =
    any
      ((path, ds) =>
        any (d => path == joint.jnPath && diagIsError d || isGraphVerdict d) ds)
      checked.ckFound
  { checked |
    ckLoaded =
      checked.ckLoaded
        && not ofGraph
        && all (e => isSome (hmGet e.enPath read)) joint.jnMembers,
    ckFound = own,
  }

-- The codes of the errors about a whole graph that are filed under a module of it.
graphVerdicts : List String
graphVerdicts = ["T-CONFLICTING-IMPL", "T-FFI-SYMBOL-SIGNATURE"]

isGraphVerdict : Diag -> Bool
isGraphVerdict (d@(Diag _ code _ _ _ _ _)) =
  diagIsError d && any (== diagIdText code) graphVerdicts

-- A joint load of those of [entries] that [check] can load together, with what it
-- finds.  No load stands for a check of each entry under a target profile.  A file that
-- cannot be read at all stops every load that reads it, so the entries that read it
-- are left to checks of their own.  An error about the whole joint graph is in one of
-- the two files it is about, so the entries that read that file and those that do not
-- may each load together: the more numerous are tried again.
jointChecked : Snapshot ->
  Graph ->
  Int ->
  Option String ->
  (Joint -> <IO> Checked) ->
  List Entry ->
  <IO> Option (Joint, Checked)
jointChecked snap graph limit profile check entries = match profile
  Some _ => None
  None => go jointRetries entries
  where
    go left among = match jointOf snap graph limit among
      None => None
      Some joint =>
        let found = check joint
        if found.ckLoaded then
          Some (joint, found)
        else
          let withAny isBad =
            map fst (filter ((_, ds) => any isBad ds) found.ckFound)
          let ofGraph = withAny isGraphVerdict
          let broken =
            setOf (if isEmpty ofGraph then withAny diagIsError else ofGraph)
          let reads e =
            any (p => isSome (hmGet p broken)) (loadedBy graph e.enPath)
          let (readers, spared) = partition reads joint.jnMembers
          let next =
            if not (isEmpty ofGraph) && length readers > length spared then
              readers
            else
              spared
          if left == 0 || length next == length joint.jnMembers then
            None
          else
            go (left - 1) next

-- How many files a joint load of [members] reads.
loadedTogether : Graph -> List Entry -> Int
loadedTogether _ [] = 0
loadedTogether graph members = graph.grWeight (map (e => e.enPath) members)

-- How many times a joint load is tried again with fewer entries.
jointRetries : Int
jointRetries = 2

-- The members of [joint] to check as programs too: those whose `main` gives a value in
-- a load of [found].
ownChecks : Joint -> List Checked -> List String
ownChecks joint found =
  let given = setOf (flatMap (c => c.ckValueMains) found)
  filter
    (path => isSome (hmGet path given))
    (map (e => e.enPath) joint.jnMembers)

-- ── the checks ───────────────────────────────────────────────────────────────

-- What the checks of one side found.  [sdRead] are the files read, [sdUntyped] those of
-- them whose types were not checked, and [sdWaiting] the entries whose check was not
-- started.
data Side = Side {
  sdFindings : List Finding,
  sdRead : HashMap String Unit,
  sdUntyped : HashMap String Unit,
  sdWaiting : List String,
}

-- The delta of [edits] over the dependents of the files they change.
export
checkChange : PreludeInputs ->
  Snapshot ->
  Int ->
  (String -> Loc -> List Loc) ->
  List FileEdit ->
  <IO> ChangeCheck
checkChange = checkChangeWith False

{- | `checkChange` for a change that is right when the project checks after it, as a
   rename is: the project as it is gets checked only when the changed one has an error,
   to tell which errors are new.  With none, [ccCompared] is False, the diagnostics
   after the change are all in `dlKept`, and nothing is said to be new or gone. -}
export
checkAfterFirst : PreludeInputs ->
  Snapshot ->
  Int ->
  (String -> Loc -> List Loc) ->
  List FileEdit ->
  <IO> ChangeCheck
checkAfterFirst = checkChangeWith True

checkChangeWith : Bool ->
  PreludeInputs ->
  Snapshot ->
  Int ->
  (String -> Loc -> List Loc) ->
  List FileEdit ->
  <IO> ChangeCheck
checkChangeWith afterFirst toolchain snap limit move edits =
  let changed = map (e => e.fePath) edits
  let graph = graphOf toolchain.pnStdlibDir snap
  let profile = projectProfile toolchain (snapshotRoot snap)
  let texts = hmNew ()
  each (e => hmSet e.fePath e.feAfter texts) edits
  let textAfter path = match hmGet path texts
    Some text => Some text
    None => sourceText snap path
  let parses = Ref omEmpty
  let check = checkEntry toolchain snap parses None
  let keyOf what = "\{optionOr "" profile}\t\{what}"
  let entries =
    entriesIn
      graph
      (remembered (path => option False declaresMain (textAfter path)))
      changed
  -- Each load of the changed sources is made once, whichever side asks first.
  let loadsAfter = hmNew ()
  let once key load = match hmGet key loadsAfter
    Some found => found
    None =>
      let found = load ()
      hmSet key found loadsAfter
      found
  let jointAfter joint = once (jointKey joint) (() =>
    checkJoint toolchain snap parses textAfter joint)
  let entryAfter entry = once "entry\t\{entry}" (() => check textAfter entry)
  let alone =
    if afterFirst then
      afterAlone
        snap
        graph
        limit
        profile
        changed
        entries
        (jointChecked snap graph limit profile jointAfter entries)
        entryAfter
    else
      None
  match alone
    Some clean => clean
    None =>
      let jointBefore =
        jointChecked
          snap
          graph
          limit
          profile
          (joint => checkedOnce snap (keyOf (jointKey joint)) (() =>
            checkJoint toolchain snap parses (sourceText snap) joint))
          entries
      let together = andThen jointBefore ((joint, found) =>
        let foundAfter = jointAfter joint
        if foundAfter.ckLoaded then Some (joint, found, foundAfter) else None)
      let (members, programs) = match together
        Some (joint, found, foundAfter) => (
          joint.jnMembers,
          ownChecks joint [found, foundAfter],
        )
        None => ([], [])
      let scope =
        scopeAmong
          (limit - loadedTogether graph members)
          changed
          entries
          members
          programs
      let loads =
        toList (map ((j, _, _) => j.jnPath) together) ++ scope.scEntries
      let before = sideOf graph loads (entry => match together
        Some (j, found, _) if j.jnPath == entry => Some found
        _ =>
          Some
            (checkedOnce snap (keyOf entry) (() =>
              check (sourceText snap) entry)))
      let after = sideOf graph loads (entry => match together
        Some (j, _, found) if j.jnPath == entry => Some found
        _ => Some (entryAfter entry))
      let found = deltaOf move before.sdFindings after.sdFindings
      let isUnknown f = isSome (hmGet f.fdFile after.sdUntyped)
      let read = filter (isProjectFile snap) (H.keys before.sdRead)
      let isMissing p =
        not
          (any
            (table => isSome (hmGet p table))
            [before.sdRead, before.sdUntyped, after.sdRead, after.sdUntyped])
      ChangeCheck {
        ccDelta = { found | dlGone = filter (not << isUnknown) found.dlGone },
        ccUnknown = filter isUnknown found.dlGone,
        ccEntries = map (e => e.enPath) members ++ scope.scEntries,
        ccJoint = length members,
        ccAsModules = scope.scLater,
        ccChecked = sort read,
        ccUnchecked =
          unique (sort (scope.scUnreached ++ filter isMissing scope.scReached)),
        ccUntypedBefore = sort (H.keys before.sdUntyped),
        ccUntypedAfter = sort (H.keys after.sdUntyped),
        ccProfile = profile,
        ccCompared = True,
      }

-- The check of the changed sources alone, where it finds no error and leaves no file
-- untyped: [joint] is the one load of them that `jointChecked` chose, and [entryAfter]
-- checks one entry of them.
afterAlone : Snapshot ->
  Graph ->
  Int ->
  Option String ->
  List String ->
  List Entry ->
  Option (Joint, Checked) ->
  (String -> <IO> Checked) ->
  <IO> Option ChangeCheck
afterAlone snap graph limit profile changed entries joint entryAfter =
  let (members, programs) = match joint
    Some (j, found) => (j.jnMembers, ownChecks j [found])
    None => ([], [])
  let scope =
    scopeAmong
      (limit - loadedTogether graph members)
      changed
      entries
      members
      programs
  let loads = toList (map ((j, _) => j.jnPath) joint) ++ scope.scEntries
  let after = sideOf graph loads (entry => match joint
    Some (j, found) if j.jnPath == entry => Some found
    _ => Some (entryAfter entry))
  if any (f => diagIsError f.fdDiag) after.sdFindings
    || H.size after.sdUntyped > 0 then
    None
  else
    let isMissing p = isNone (hmGet p after.sdRead)
    Some ChangeCheck {
      ccDelta = Delta {
        dlNew = [],
        dlGone = [],
        dlKept = map (f => (f, f)) after.sdFindings,
        dlUnclear = [],
      },
      ccUnknown = [],
      ccEntries = map (e => e.enPath) members ++ scope.scEntries,
      ccJoint = length members,
      ccAsModules = scope.scLater,
      ccChecked = sort (filter (isProjectFile snap) (H.keys after.sdRead)),
      ccUnchecked =
        unique (sort (scope.scUnreached ++ filter isMissing scope.scReached)),
      ccUntypedBefore = [],
      ccUntypedAfter = [],
      ccProfile = profile,
      ccCompared = False,
    }

-- What a check of some files and of their dependents found, as the snapshot has them.
-- [skDependents] are the files that may depend on the files asked for, [skUnchecked]
-- those of them the bounds left out, and [skUntyped] the files whose types were not
-- checked.  [skFindings] are of every file the checks read.  [skEntries] are the
-- programs and tests loaded, [skJoint] of them in one load, in [skMade] checks.
-- [skWaiting] checks that reach more dependents were not started, and [skLeft] more are
-- beyond the bound on files.  [skAsModules] are the programs checked only as modules of
-- the one load, whose `main` no check judged.
public export data ScopeCheck = ScopeCheck {
  skFindings : List Finding,
  skEntries : List String,
  skJoint : Int,
  skMade : Int,
  skAsModules : List String,
  skWaiting : Int,
  skLeft : Int,
  skChecked : List String,
  skDependents : List String,
  skUnchecked : List String,
  skUntyped : List String,
  skProfile : Option String,
}

-- The diagnostics of [files] and of every file of the project that depends on them.
-- A check that [files] do not need, and that the snapshot does not hold, is started only
-- when [mayStart] says so.
export
checkScope : PreludeInputs ->
  Snapshot ->
  Int ->
  (Unit -> <IO> Bool) ->
  List String ->
  <IO> ScopeCheck
checkScope toolchain snap limit mayStart files =
  let graph = graphOf toolchain.pnStdlibDir snap
  let profile = projectProfile toolchain (snapshotRoot snap)
  let parses = Ref omEmpty
  let check = checkEntry toolchain snap parses None (sourceText snap)
  let keyOf what = "\{optionOr "" profile}\t\{what}"
  let entries =
    entriesIn
      graph
      (remembered (path => option False declaresMain (sourceText snap path)))
      files
  let together =
    jointChecked
      snap
      graph
      limit
      profile
      (joint => checkedOnce snap (keyOf (jointKey joint)) (() =>
        checkJoint toolchain snap parses (sourceText snap) joint))
      entries
  let (members, programs) = match together
    Some (joint, found) => (joint.jnMembers, ownChecks joint [found])
    None => ([], [])
  let scope =
    scopeAmong
      (limit - loadedTogether graph members)
      files
      entries
      members
      programs
  let needed = setOf (take scope.scNeeded scope.scEntries)
  let loads = toList (map ((j, _) => j.jnPath) together) ++ scope.scEntries
  let side = sideOf graph loads (entry => match together
    Some (j, found) if j.jnPath == entry => Some found
    _ =>
      let key = keyOf entry
      if isSome (hmGet entry needed) || wasChecked snap key || mayStart () then
        Some (checkedOnce snap key (() => check entry))
      else
        None)
  let asked = setOf files
  let isRead p = isSome (hmGet p side.sdRead) || isSome (hmGet p side.sdUntyped)
  -- A program whose own check did not start, and that another load read, was
  -- checked as a module only.  A member of the joint load waits on no check the
  -- bound counts; any other program is counted among the checks left as well.
  let isJoint = setOf programs
  let isProgram =
    setOf
      (programs
        ++ map
          (e => e.enPath)
          (filter (e => e.enProgram && isRead e.enPath) entries))
  let asModules = filter (p => isSome (hmGet p isProgram)) side.sdWaiting
  let waiting = filter (p => isNone (hmGet p isJoint)) side.sdWaiting
  ScopeCheck {
    skFindings = side.sdFindings,
    skEntries = map (e => e.enPath) members ++ scope.scEntries,
    skJoint = length members,
    skMade = length loads - length side.sdWaiting,
    skAsModules = asModules ++ scope.scLater,
    skWaiting = length waiting,
    skLeft = scope.scLeft,
    skChecked = sort (filter (isProjectFile snap) (H.keys side.sdRead)),
    skDependents =
      filter
        (p => isNone (hmGet p asked))
        (closure (importedBy graph.grImporters) files),
    skUnchecked =
      unique
        (sort (scope.scUnreached ++ filter (not << isRead) scope.scReached)),
    skUntyped = sort (H.keys side.sdUntyped),
    skProfile = profile,
  }

isProjectFile : Snapshot -> String -> Bool
isProjectFile snap =
  let own = setOf (map (s => s.scPath) (projectSources snap))
  path => isSome (hmGet path own)

-- Selects the profile every check of the project at [root] runs under.
projectProfile : PreludeInputs -> String -> <IO> Option String
projectProfile toolchain root =
  match carryManifestProfile toolchain.pnStdlibDir "\{root}/main.mdk"
    Ok () => map profileName !selectedProfile
    -- the load reports the manifest
    Err _ => None

-- [check] gives `None` for an entry whose check it does not start.
sideOf : Graph -> List String -> (String -> <IO> Option Checked) -> <IO> Side
sideOf graph entries check =
  let side = Side {
    sdFindings = [],
    sdRead = hmNew (),
    sdUntyped = hmNew (),
    sdWaiting = [],
  }
  let seen = hmNew ()
  let waiting = Ref []
  let findings =
    flatMap
      (entry => match check entry
        None =>
          waiting := entry :: !waiting
          []
        Some (Checked loaded found _) =>
          each ((p, _) => hmSet p () side.sdRead) found
          each
            (p => hmSet p () side.sdUntyped)
            (if loaded then
              untypedAmong graph entry found
            else
              loadedBy graph entry)
          filter
            (isFirst seen)
            (flatMap
              ((file, diags) =>
                map
                  (d => Finding { fdFile = file, fdDiag = d })
                  (flatMap eachPlace diags))
              found))
      entries
  { side | sdFindings = findings, sdWaiting = reverse !waiting }

-- Files of several programs are reported once for each.
isFirst : HashMap String Unit -> Finding -> Bool
isFirst seen f =
  let (Diag _ code message loc _ _ _) = f.fdDiag
  let place = match loc
    Some (Loc _ sl sc el ec) => "\{sl}:\{sc}:\{el}:\{ec}"
    None => "-"
  let mark = if diagIsError f.fdDiag then "error" else "warning"
  let key = joinWith "\t" [f.fdFile, place, mark, diagIdText code, message]
  let first = isNone (hmGet key seen)
  hmSet key () seen
  first

-- The files with a name that does not resolve, and every file that imports one, in a
-- load of [entry].
untypedAmong : Graph -> String -> List (String, List Diag) -> List String
untypedAmong graph entry found =
  let unresolved =
    filterMap
      ((file, diags) => if any isResolveError diags then Some file else None)
      found
  if isEmpty unresolved then
    []
  else
    let importers = hmNew ()
    each
      ((file, _) =>
        each
          (p => hmSet p (file :: importedBy importers p) importers)
          (graph.grReads entry file))
      found
    closure (importedBy importers) unresolved

isResolveError : Diag -> Bool
isResolveError (d@(Diag _ code _ _ _ _ _)) =
  diagIsError d && diagIdKind code == "resolve"

-- What a check of [entry] finds in every file it reads.  [extra] is a file the snapshot
-- does not hold, with its text.
checkEntry : PreludeInputs ->
  Snapshot ->
  Ref (OrdMap (List Decl)) ->
  Option (String, String) ->
  (String -> Option String) ->
  String ->
  <IO> Checked
checkEntry toolchain snap parses extra textAt entry =
  let stdlibDir = toolchain.pnStdlibDir
  let roots = targetSearchRoots stdlibDir entry
  let read path = match extra
    Some (held, text) if held == path => Some text
    _ => andThen (pathInSnapshot snap path) textAt
  let owned mods =
    let (flat, names) =
      stdlibOwnership entry roots stdlibDir (map idAndDecls mods)
    (
      driveInputsFor !selectedProfile flat names,
      omEmpty,
    )
  let load = { freshLoad read entry roots toolchain.pnRuntimeSrc toolchain.pnCoreSrc |
    plParseCache = parses,
    plFacts = Some owned,
  }
  let analysis =
    analyzeProjectResolved
      (stdlibExportsReader roots)
      (checkQuery load stdlibDir)
  let judged =
    withTargetRefusal toolchain entry analysis.paDrive analysis.paDiags
  let found =
    map
      ((path, diags) => (optionOr path (pathInSnapshot snap path), diags))
      judged
  let clean = not (any ((_, diags) => any diagIsError diags) found)
  let shape = match andThen (textAt entry) (parseLocatedResult >> toOption)
    Some decls if clean => [(entry, mainShapeWarnings [] [] [] decls)]
    _ => []
  let inSnapshot path = optionOr path (pathInSnapshot snap path)
  let pathOf = option [] (drive => drive.cdPaths) analysis.paDrive
  let valueMains = match analysis.paKeyed
    Some ((report, _), _) =>
      filterMap
        ((mid, schemes) => match lookupAssoc "main" schemes
          Some published if not (givesUnit published.psScheme) =>
            map inSnapshot (lookupAssoc mid pathOf)
          _ => None)
        report.trPartial.paSchemes
    None => []
  Checked {
    ckLoaded = isSome analysis.paKeyed,
    ckFound = found ++ shape,
    ckValueMains = valueMains,
  }

givesUnit : Scheme -> Bool
givesUnit (Forall _ _ _ _ _ t) = match normalize t
  TCon "Unit" _ => True
  _ => False
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_drive") ((mem "DriveInputs" true))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" true) (mem "diagIdKind" false) (mem "diagIdText" false) (mem "eachPlace" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "CheckDrive" true) (mem "ProjectAnalysis" true) (mem "ProjectLoad" true) (mem "analyzeProjectResolved" false) (mem "checkQuery" false) (mem "diagIsError" false) (mem "freshLoad" false))))
(DUse false (UseGroup ("driver" "stdlib_exports") ((mem "stdlibExportsReader" false))))
(DUse false (UseGroup ("driver" "main_shape") ((mem "mainShapeWarnings" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "idAndDecls" false))))
(DUse false (UseGroup ("driver" "project_manifest") ((mem "readDeps" false))))
(DUse false (UseGroup ("driver" "module_trust") ((mem "stdlibOwnership" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetSearchRoots" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryManifestProfile" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "Loc" true) (mem "Ns" true))))
(DUse false (UseGroup ("frontend" "name_scope") ((mem "declaredNames" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseLocatedResult" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseAlias ("hash_map") "H"))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "indexed" false) (mem "partition" false) (mem "reverse" false) (mem "sort" false) (mem "sortOn" false) (mem "take" false) (mem "unique" false))))
(DUse false (UseGroup ("string") ((mem "chars" false) (mem "contains" false "hasText") (mem "endsWith" false) (mem "replaceAll" false) (mem "split" false) (mem "stripPrefix" false) (mem "stripSuffix" false))))
(DUse false (UseGroup ("support" "char") ((mem "isDigit" false) (mem "isLower" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "dirOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "lookupAssoc" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Checked" true) (mem "Snapshot" false) (mem "Source" true) (mem "checkedOnce" false) (mem "importsByModule" false) (mem "pathInSnapshot" false) (mem "projectSources" false) (mem "secondPaths" false) (mem "snapshotRoot" false) (mem "sourceText" false) (mem "wasChecked" false) (mem "writtenImports" false))))
(DUse false (UseGroup ("tools" "diagnostic_delta") ((mem "Delta" true) (mem "Finding" true) (mem "deltaOf" false))))
(DUse false (UseGroup ("tools" "target_gate") ((mem "withTargetRefusal" false))))
(DUse false (UseGroup ("tools" "text_edits") ((mem "FileEdit" true))))
(DUse false (UseGroup ("types" "publish") ((mem "PartialAnalysis" true) (mem "PubScheme" true) (mem "TcReport" true))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "profileName" false) (mem "selectedProfile" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "driveInputsFor" false))))
(DData Public "ChangeCheck" () ((variant "ChangeCheck" (ConNamed (field "ccDelta" (TyCon "Delta")) (field "ccUnknown" (TyApp (TyCon "List") (TyCon "Finding"))) (field "ccEntries" (TyApp (TyCon "List") (TyCon "String"))) (field "ccJoint" (TyCon "Int")) (field "ccAsModules" (TyApp (TyCon "List") (TyCon "String"))) (field "ccChecked" (TyApp (TyCon "List") (TyCon "String"))) (field "ccUnchecked" (TyApp (TyCon "List") (TyCon "String"))) (field "ccUntypedBefore" (TyApp (TyCon "List") (TyCon "String"))) (field "ccUntypedAfter" (TyApp (TyCon "List") (TyCon "String"))) (field "ccProfile" (TyApp (TyCon "Option") (TyCon "String"))) (field "ccCompared" (TyCon "Bool"))))) ())
(DData Private "Graph" () ((variant "Graph" (ConNamed (field "grImporters" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "grReads" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "grIsHome" (TyFun (TyCon "String") (TyCon "Bool"))) (field "grWeight" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int")))))) ())
(DTypeSig false "graphOf" (TyFun (TyCon "String") (TyFun (TyCon "Snapshot") (TyEffect ("IO") None (TyCon "Graph")))))
(DFunDef false "graphOf" ((PVar "stdlibDir") (PVar "snap")) (EBlock (DoLet false false (PVar "sources") (EApp (EVar "projectSources") (EVar "snap"))) (DoLet false false (PVar "root") (EApp (EVar "snapshotRoot") (EVar "snap"))) (DoLet false false (PVar "second") (EApp (EVar "secondPaths") (EVar "snap"))) (DoLet false false (PVar "files") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "s") "scPath")) (EFieldAccess (EVar "s") "scPath")) (EVar "files")))) (EVar "sources"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "path") (PVar "held"))) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "files"))) (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "held")) (EVar "files")) (ELit LUnit)))) (EVar "second"))) (DoLet false false (PVar "homes") (EApp (EVar "unique") (EBinOp "::" (EVar "root") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EVar "dirOf") (EFieldAccess (EVar "s") "scPath")))) (EVar "sources")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "path") PWild)) (EApp (EVar "dirOf") (EVar "path")))) (EVar "second")))))) (DoLet false false (PVar "shared") (EIf (EBinOp "||" (EBinOp "==" (EVar "root") (EVar "stdlibDir")) (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka.toml"))))) (EListLit (EVar "root")) (EListLit))) (DoLet false false (PVar "packages") (EApp (EVar "setOf") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "readDeps") (EVar "root"))))) (DoLet false true (PVar "fileAt") (ELam ((PVar "path")) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "files")))) (DoLet false false (PVar "importsOf") (ELam ((PVar "path")) (EApp (EApp (EVar "map") (EApp (EVar "filter") (ELam ((PVar "m")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EApp (EVar "firstSegment") (EVar "m"))) (EVar "packages")))))) (EApp (EApp (EVar "writtenImports") (EVar "snap")) (EVar "path"))))) (DoLet false false (PVar "spellings") (EApp (EVar "unique") (EApp (EApp (EVar "flatMap") (ELam ((PVar "s")) (EApp (EApp (EVar "flatMap") (EVar "identity")) (EApp (EVar "importsOf") (EFieldAccess (EVar "s") "scPath"))))) (EVar "sources")))) (DoLet false true (PVar "heldIn") (ELam ((PVar "dir")) (EApp (EApp (EVar "filter") (ELam ((PVar "path")) (EApp (EVar "isSome") (EApp (EVar "fileAt") (EVar "path"))))) (EApp (EApp (EVar "map") (EApp (EVar "fileOfImport") (EVar "dir"))) (EVar "spellings"))))) (DoLet false false (PVar "homeKey") (EApp (EVar "remembered") (ELam ((PVar "home")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "home")))) (EVar "shared")) (ELit (LString "")) (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EVar "heldIn") (EVar "home"))))))) (DoLet false true (PVar "reads") (ELam ((PVar "dirs")) (ELam ((PVar "path")) (EBlock (DoLet false true (PVar "here") (ELam ((PVar "m")) (EApp (EApp (EVar "map") (ELam ((PVar "dir")) (EApp (EApp (EVar "fileOfImport") (EVar "dir")) (EVar "m")))) (EVar "dirs")))) (DoExpr (EApp (EVar "unique") (EApp (EApp (EVar "filterMap") (ELam ((PVar "ms")) (EApp (EVar "head") (EApp (EApp (EVar "filterMap") (EVar "fileAt")) (EApp (EApp (EVar "flatMap") (EVar "here")) (EVar "ms")))))) (EApp (EVar "importsOf") (EVar "path"))))))))) (DoLet false false (PVar "readsOf") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "places") (EApp (EVar "remembered") (ELam ((PVar "m")) (EApp (EVar "unique") (EApp (EApp (EVar "filterMap") (EVar "fileAt")) (EApp (EApp (EVar "map") (ELam ((PVar "dir")) (EApp (EApp (EVar "fileOfImport") (EVar "dir")) (EVar "m")))) (EVar "homes"))))))) (DoLet false false (PVar "importers") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "s")) (EApp (EApp (EVar "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (EBinOp "::" (EFieldAccess (EVar "s") "scPath") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "importers"))))) (EVar "importers")))) (EApp (EVar "unique") (EApp (EApp (EVar "flatMap") (EVar "places")) (EApp (EApp (EVar "flatMap") (EVar "identity")) (EApp (EVar "importsOf") (EFieldAccess (EVar "s") "scPath")))))))) (EVar "sources"))) (DoLet false false (PVar "modules") (EApp (EVar "importsByModule") (EVar "snap"))) (DoLet false false (PVar "moduleOf") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "s") "scPath")) (EFieldAccess (EVar "s") "scModule")) (EVar "moduleOf")))) (EVar "sources"))) (DoExpr (ERecordCreate "Graph" ((fa "grImporters" (EVar "importers")) (fa "grReads" (ELam ((PVar "entry")) (EBlock (DoLet false false (PVar "home") (EApp (EVar "dirOf") (EVar "entry"))) (DoLet false false (PVar "key") (EApp (EVar "homeKey") (EVar "home"))) (DoExpr (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "isEntry") (EBinOp "==" (EVar "path") (EVar "entry"))) (DoExpr (EApp (EApp (EApp (EVar "rememberedIn") (EVar "readsOf")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EIf (EVar "isEntry") (ELit (LString "1")) (ELit (LString "0"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "")))) (ELam ((PLit LUnit)) (EApp (EApp (EVar "reads") (EIf (EVar "isEntry") (EBinOp "::" (EVar "home") (EVar "shared")) (EBinOp "++" (EVar "shared") (EListLit (EVar "home"))))) (EVar "path"))))))))))) (fa "grIsHome" (ELam ((PVar "home")) (EBinOp "/=" (EApp (EVar "homeKey") (EVar "home")) (ELit (LString ""))))) (fa "grWeight" (ELam ((PVar "paths")) (EApp (EVar "length") (EApp (EApp (EVar "closure") (EApp (EVar "importedBy") (EVar "modules"))) (EBinOp "++" (EApp (EApp (EVar "filterMap") (ELam ((PVar "path")) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "moduleOf")))) (EVar "paths")) (EListLit (ELit (LString "core")))))))))))))
(DTypeSig false "importedBy" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "importedBy" ((PVar "table") (PVar "x")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "x")) (EVar "table"))))
(DTypeSig true "firstSegment" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstSegment" ((PVar "spelling")) (EApp (EApp (EVar "optionOr") (EVar "spelling")) (EApp (EVar "head") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "spelling")))))
(DTypeSig true "packageReaders" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "packageReaders" ((PVar "snap") (PVar "packages")) (EBlock (DoLet false false (PVar "wanted") (EApp (EVar "setOf") (EVar "packages"))) (DoLet false true (PVar "readsOne") (ELam ((PVar "path")) (EApp (EApp (EVar "any") (EApp (EVar "any") (ELam ((PVar "m")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EApp (EVar "firstSegment") (EVar "m"))) (EVar "wanted")))))) (EApp (EApp (EVar "writtenImports") (EVar "snap")) (EVar "path"))))) (DoExpr (EApp (EApp (EVar "filter") (EVar "readsOne")) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scPath"))) (EApp (EVar "projectSources") (EVar "snap")))))))
(DTypeSig true "reachingPackages" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "reachingPackages" ((PVar "root") (PVar "changed")) (EBlock (DoLet false false (PVar "manifests") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "depsOf") (ELam ((PVar "real")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "manifests")) (arm (PCon "Some" (PVar "deps")) () (EVar "deps")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "deps") (EApp (EApp (EVar "map") (ELam ((PVar "dep")) (EApp (EVar "canonicalOrSelf") (EApp (EVar "snd") (EVar "dep"))))) (EApp (EVar "readDeps") (EVar "real")))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (EVar "deps")) (EVar "manifests"))) (DoExpr (EVar "deps"))))))) (DoLet false true (PVar "reaches") (ELam ((PVar "start")) (EBlock (DoLet false false (PVar "met") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "go") (ELam ((PVar "real")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "met"))) (EVar "False") (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ELit LUnit)) (EVar "met"))) (DoExpr (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "changed"))) (EApp (EApp (EVar "any") (EVar "go")) (EApp (EVar "depsOf") (EVar "real"))))))))) (DoExpr (EApp (EVar "go") (EVar "start")))))) (DoExpr (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "filter") (ELam ((PVar "dep")) (EApp (EVar "reaches") (EApp (EVar "canonicalOrSelf") (EApp (EVar "snd") (EVar "dep")))))) (EApp (EVar "readDeps") (EVar "root")))))))
(DTypeSig false "fileOfImport" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "fileOfImport" ((PVar "dir") (PVar "spelling")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "."))) (ELit (LString "/"))) (EVar "spelling")))) (ELit (LString ".mdk"))))
(DTypeSig true "remembered" (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyVar "a"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyVar "a")))))
(DFunDef false "remembered" ((PVar "f")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (ELam ((PVar "x")) (EApp (EApp (EApp (EVar "rememberedIn") (EVar "table")) (EVar "x")) (ELam ((PLit LUnit)) (EApp (EVar "f") (EVar "x"))))))))
(DTypeSig false "rememberedIn" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyVar "a")) (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyEffect () (Some "e") (TyVar "a"))))))
(DFunDef false "rememberedIn" ((PVar "table") (PVar "key") (PVar "make")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "key")) (EVar "table")) (arm (PCon "Some" (PVar "held")) () (EVar "held")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "value") (EApp (EVar "make") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "key")) (EVar "value")) (EVar "table"))) (DoExpr (EVar "value"))))))
(DTypeSig false "subjectOf" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "subjectOf" ((PVar "exists") (PVar "path")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "path")) (EBlock (DoLet false false (PVar "subject") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "path")) (ELit (LInt 9)))) (EVar "path")))) (ELit (LString ".mdk")))) (DoExpr (EIf (EApp (EVar "exists") (EVar "subject")) (EApp (EVar "Some") (EVar "subject")) (EVar "None")))) (EVar "None")))
(DTypeSig false "closure" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "closure" ((PVar "next") (PVar "starts")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "order") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "visit") (EVar "next")) (EVar "seen")) (EVar "order")) (EVar "starts"))) (DoExpr (EApp (EVar "reverse") (EUnOp "!" (EVar "order"))))))
(DTypeSig false "visit" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "visit" ((PVar "next") (PVar "seen") (PVar "order")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "x") (PVar "rest"))) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "x")) (EVar "seen"))) (EApp (EVar "go") (EVar "rest")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "x")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "order"))))) (DoExpr (EApp (EVar "go") (EBinOp "++" (EApp (EVar "next") (EVar "x")) (EVar "rest"))))))))) (EVar "go")))
(DTypeSig false "loadedBy" (TyFun (TyCon "Graph") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "loadedBy" ((PVar "graph") (PVar "entry")) (EApp (EApp (EVar "closure") (EApp (EFieldAccess (EVar "graph") "grReads") (EVar "entry"))) (EListLit (EVar "entry"))))
(DData Private "Scope" () ((variant "Scope" (ConNamed (field "scEntries" (TyApp (TyCon "List") (TyCon "String"))) (field "scNeeded" (TyCon "Int")) (field "scLeft" (TyCon "Int")) (field "scLater" (TyApp (TyCon "List") (TyCon "String"))) (field "scReached" (TyApp (TyCon "List") (TyCon "String"))) (field "scUnreached" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "entriesIn" (TyFun (TyCon "Graph") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Entry"))))))
(DFunDef false "entriesIn" ((PVar "graph") (PVar "isProgram") (PVar "changed")) (EBlock (DoLet false false (PVar "mayDepend") (EApp (EApp (EVar "closure") (EApp (EVar "importedBy") (EFieldAccess (EVar "graph") "grImporters"))) (EVar "changed"))) (DoLet false false (PVar "among") (EApp (EVar "setOf") (EVar "mayDepend"))) (DoLet false true (PVar "isTop") (ELam ((PVar "path")) (EBinOp "||" (EApp (EVar "isProgram") (EVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "p")) (EBinOp "&&" (EBinOp "/=" (EVar "p") (EVar "path")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "among")))))) (EApp (EApp (EVar "importedBy") (EFieldAccess (EVar "graph") "grImporters")) (EVar "path"))))))) (DoLet false false (PVar "own") (EApp (EVar "remembered") (ELam ((PVar "path")) (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EVar "loadedBy") (EVar "graph")) (EVar "path")))))) (DoLet false false (PVar "entryOf") (EApp (EApp (EApp (EApp (EVar "entryFor") (EVar "graph")) (EVar "isProgram")) (EVar "own")) (EVar "changed"))) (DoLet false false (PVar "tops") (EApp (EApp (EVar "filterMap") (EVar "entryOf")) (EApp (EApp (EVar "filter") (EVar "isTop")) (EVar "mayDepend")))) (DoLet false false (PVar "settled") (EApp (EVar "setOf") (EApp (EApp (EVar "flatMap") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enAlike"))) (EVar "tops")))) (DoLet false false (PVar "others") (EApp (EApp (EVar "filterMap") (ELam ((PVar "path")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "settled"))) (EVar "None") (EBlock (DoLet false false (PVar "found") (EApp (EVar "entryOf") (EVar "path"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EVar "settled")))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enAlike"))) (EApp (EVar "toList") (EVar "found"))))) (DoExpr (EVar "found")))))) (EApp (EVar "reverse") (EVar "mayDepend")))) (DoExpr (EBinOp "++" (EVar "tops") (EVar "others")))))
(DTypeSig false "scopeAmong" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Scope")))))))
(DFunDef false "scopeAmong" ((PVar "limit") (PVar "changed") (PVar "entries") (PVar "members") (PVar "programs")) (EBlock (DoLet false false (PVar "taken") (EApp (EVar "setOf") (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enPath"))) (EVar "members")))) (DoLet false false (PVar "isProgram") (EApp (EVar "setOf") (EVar "programs"))) (DoLet false false (PVar "asked") (EApp (EVar "setOf") (EVar "changed"))) (DoLet false false (PVar "state") (ERecordCreate "Chosen" ((fa "chLeft" (EApp (EVar "Ref") (EVar "limit"))) (fa "chDone" (EApp (EVar "hmNew") (ELit LUnit))) (fa "chSettled" (EApp (EVar "hmNew") (ELit LUnit))) (fa "chTaken" (EApp (EVar "hmNew") (ELit LUnit))) (fa "chEntries" (EApp (EVar "Ref") (EListLit)))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "e")) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EFieldAccess (EVar "state") "chDone")))) (EFieldAccess (EVar "e") "enCovers"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EFieldAccess (EVar "state") "chSettled")))) (EFieldAccess (EVar "e") "enAlike")))))) (EVar "members"))) (DoLet false false (PTuple (PVar "own") (PVar "later")) (EApp (EApp (EVar "partition") (ELam ((PVar "e")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "e") "enPath")) (EVar "asked"))))) (EApp (EApp (EVar "filter") (ELam ((PVar "e")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "e") "enPath")) (EVar "isProgram"))))) (EVar "members")))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "choose") (EVar "state"))) (EVar "own"))) (DoLet false false (PVar "rest") (EApp (EApp (EVar "filter") (ELam ((PVar "e")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "e") "enPath")) (EVar "taken"))))) (EVar "entries"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "choose") (EVar "state"))) (EApp (EApp (EVar "filter") (ELam ((PVar "e")) (EBinOp "&&" (EFieldAccess (EVar "e") "enProgram") (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "e") "enPath")) (EVar "asked")))))) (EVar "rest")))) (DoExpr (EApp (EApp (EApp (EVar "coverChanged") (EVar "state")) (EVar "rest")) (EVar "changed"))) (DoLet false false (PVar "needed") (EApp (EVar "length") (EUnOp "!" (EFieldAccess (EVar "state") "chEntries")))) (DoLet false false (PVar "byReach") (EApp (EVar "sortOn") (ELam ((PVar "e")) (ETuple (EBinOp "-" (ELit (LInt 0)) (EApp (EVar "length") (EFieldAccess (EVar "e") "enCovers"))) (EFieldAccess (EVar "e") "enPath"))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "e")) (EIf (EBinOp "<=" (EFieldAccess (EVar "e") "enWeight") (EUnOp "!" (EFieldAccess (EVar "state") "chLeft"))) (EApp (EApp (EVar "choose") (EVar "state")) (EVar "e")) (ELit LUnit)))) (EApp (EVar "byReach") (EVar "later")))) (DoLet false false (PVar "ranked") (EApp (EVar "byReach") (EVar "rest"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "coverWithin") (EVar "state"))) (EVar "ranked"))) (DoLet false false (PVar "chosen") (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "state") "chEntries")))) (DoLet false false (PVar "isChosen") (EApp (EVar "setOf") (EVar "chosen"))) (DoLet false false (PVar "reached") (EApp (EVar "H.keys") (EFieldAccess (EVar "state") "chDone"))) (DoLet false false (PVar "left") (EApp (EApp (EVar "filter") (EApp (EVar "brings") (EVar "state"))) (EVar "rest"))) (DoLet false true (PVar "isLeft") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "p")) (EFieldAccess (EVar "state") "chDone"))))) (DoLet false false (PVar "unreached") (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enPath"))) (EVar "left")) (EApp (EApp (EVar "filter") (EVar "isLeft")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enCovers"))) (EVar "rest"))))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "chLeft")) (EApp (EVar "sum") (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enWeight"))) (EVar "rest"))))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "coverWithin") (EVar "state"))) (EVar "ranked"))) (DoExpr (ERecordCreate "Scope" ((fa "scEntries" (EVar "chosen")) (fa "scNeeded" (EVar "needed")) (fa "scLeft" (EBinOp "-" (EApp (EVar "length") (EUnOp "!" (EFieldAccess (EVar "state") "chEntries"))) (EApp (EVar "length") (EVar "chosen")))) (fa "scLater" (EApp (EApp (EVar "filter") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "isChosen"))))) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enPath"))) (EVar "later")))) (fa "scReached" (EVar "reached")) (fa "scUnreached" (EVar "unreached")))))))
(DTypeSig false "entryFor" (TyFun (TyCon "Graph") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Entry"))))))))
(DFunDef false "entryFor" ((PVar "graph") (PVar "isProgram") (PVar "own") (PVar "changed") (PVar "path")) (EBlock (DoLet false false (PVar "read") (EApp (EApp (EVar "loadedBy") (EVar "graph")) (EVar "path"))) (DoLet false false (PVar "held") (EApp (EVar "setOf") (EVar "read"))) (DoLet false false (PVar "importers") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "file")) (EApp (EApp (EVar "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (EBinOp "::" (EVar "file") (EApp (EApp (EVar "importedBy") (EVar "importers")) (EVar "p")))) (EVar "importers")))) (EApp (EApp (EFieldAccess (EVar "graph") "grReads") (EVar "path")) (EVar "file"))))) (EVar "read"))) (DoLet false true (PVar "isAlike") (ELam ((PVar "p")) (EBinOp "||" (EApp (EVar "not") (EBinOp "||" (EApp (EFieldAccess (EVar "graph") "grIsHome") (EApp (EVar "dirOf") (EVar "p"))) (EApp (EFieldAccess (EVar "graph") "grIsHome") (EApp (EVar "dirOf") (EVar "path"))))) (EApp (EApp (EVar "all") (ELam ((PVar "file")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "file")) (EVar "held"))))) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EApp (EVar "own") (EVar "p"))))))) (DoExpr (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "p")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "held"))))) (EVar "changed")) (arm (PList) () (EVar "None")) (arm (PVar "hit") () (EBlock (DoLet false false (PVar "leading") (EApp (EApp (EVar "closure") (EApp (EVar "importedBy") (EVar "importers"))) (EVar "hit"))) (DoExpr (EApp (EVar "Some") (ERecordCreate "Entry" ((fa "enPath" (EVar "path")) (fa "enCovers" (EVar "leading")) (fa "enAlike" (EApp (EApp (EVar "filter") (EVar "isAlike")) (EVar "leading"))) (fa "enWeight" (EApp (EFieldAccess (EVar "graph") "grWeight") (EListLit (EVar "path")))) (fa "enProgram" (EApp (EVar "isProgram") (EVar "path")))))))))))))
(DData Private "Entry" () ((variant "Entry" (ConNamed (field "enPath" (TyCon "String")) (field "enCovers" (TyApp (TyCon "List") (TyCon "String"))) (field "enAlike" (TyApp (TyCon "List") (TyCon "String"))) (field "enWeight" (TyCon "Int")) (field "enProgram" (TyCon "Bool"))))) ())
(DTypeSig true "declaresMain" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "declaresMain" ((PVar "text")) (EBinOp "&&" (EApp (EApp (EVar "hasText") (ELit (LString "main"))) (EVar "text")) (EMatch (EApp (EVar "parseLocatedResult") (EVar "text")) (arm (PCon "Ok" (PVar "decls")) () (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "main"))))) (EApp (EApp (EVar "declaredNames") (EVar "NsValue")) (EVar "decls")))) (arm (PCon "Err" PWild) () (EVar "False")))))
(DData Private "Chosen" () ((variant "Chosen" (ConNamed (field "chLeft" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "chDone" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "chSettled" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "chTaken" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "chEntries" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DTypeSig false "choose" (TyFun (TyCon "Chosen") (TyFun (TyCon "Entry") (TyCon "Unit"))))
(DFunDef false "choose" ((PVar "state") (PVar "e")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "e") "enPath")) (ELit LUnit)) (EFieldAccess (EVar "state") "chTaken"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "chEntries")) (EBinOp "::" (EFieldAccess (EVar "e") "enPath") (EUnOp "!" (EFieldAccess (EVar "state") "chEntries"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "chLeft")) (EBinOp "-" (EUnOp "!" (EFieldAccess (EVar "state") "chLeft")) (EFieldAccess (EVar "e") "enWeight")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EFieldAccess (EVar "state") "chDone")))) (EFieldAccess (EVar "e") "enCovers"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EFieldAccess (EVar "state") "chSettled")))) (EFieldAccess (EVar "e") "enAlike")))))
(DTypeSig false "coverChanged" (TyFun (TyCon "Chosen") (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "coverChanged" ((PVar "state") (PVar "entries") (PVar "changed")) (ELetGroup ((lgb "go" (clause (PWild) (EBlock (DoLet false false (PVar "left") (EApp (EVar "setOf") (EApp (EApp (EVar "filter") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "p")) (EFieldAccess (EVar "state") "chDone"))))) (EVar "changed")))) (DoExpr (EMatch (EApp (EApp (EVar "sortOn") (EVar "fst")) (EApp (EApp (EVar "filterMap") (EApp (EVar "rankOf") (ELam ((PVar "p")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "left")))))) (EVar "entries"))) (arm (PList) () (ELit LUnit)) (arm (PCons (PTuple PWild (PVar "e")) PWild) () (EBlock (DoExpr (EApp (EApp (EVar "choose") (EVar "state")) (EVar "e"))) (DoExpr (EApp (EVar "go") (ELit LUnit))))))))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig false "rankOf" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "Entry") (TyApp (TyCon "Option") (TyTuple (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "String")) (TyCon "Entry"))))))
(DFunDef false "rankOf" ((PVar "isLeft") (PVar "e")) (EBlock (DoLet false false (PVar "reached") (EApp (EApp (EVar "count") (EVar "isLeft")) (EFieldAccess (EVar "e") "enCovers"))) (DoLet false false (PVar "plain") (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "subjectOf") (EVar "isLeft")) (EFieldAccess (EVar "e") "enPath"))) (ELit (LInt 1)) (ELit (LInt 0)))) (DoExpr (EIf (EBinOp "==" (EVar "reached") (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (ETuple (ETuple (EBinOp "-" (ELit (LInt 0)) (EVar "reached")) (EVar "plain") (EFieldAccess (EVar "e") "enWeight") (EFieldAccess (EVar "e") "enPath")) (EVar "e")))))))
(DTypeSig false "brings" (TyFun (TyCon "Chosen") (TyFun (TyCon "Entry") (TyCon "Bool"))))
(DFunDef false "brings" ((PVar "state") (PVar "e")) (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "e") "enPath")) (EFieldAccess (EVar "state") "chTaken"))) (EBinOp "||" (EFieldAccess (EVar "e") "enProgram") (EApp (EApp (EVar "any") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "p")) (EFieldAccess (EVar "state") "chSettled"))))) (EFieldAccess (EVar "e") "enAlike")))))
(DTypeSig false "coverWithin" (TyFun (TyCon "Chosen") (TyFun (TyCon "Entry") (TyCon "Unit"))))
(DFunDef false "coverWithin" ((PVar "state") (PVar "e")) (EIf (EBinOp "&&" (EApp (EApp (EVar "brings") (EVar "state")) (EVar "e")) (EBinOp "<=" (EFieldAccess (EVar "e") "enWeight") (EUnOp "!" (EFieldAccess (EVar "state") "chLeft")))) (EApp (EApp (EVar "choose") (EVar "state")) (EVar "e")) (ELit LUnit)))
(DTypeSig true "setOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "setOf" ((PVar "xs")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "x")) (EApp (EApp (EApp (EVar "hmSet") (EVar "x")) (ELit LUnit)) (EVar "table")))) (EVar "xs"))) (DoExpr (EVar "table"))))
(DData Private "Joint" () ((variant "Joint" (ConNamed (field "jnPath" (TyCon "String")) (field "jnText" (TyCon "String")) (field "jnMembers" (TyApp (TyCon "List") (TyCon "Entry")))))) ())
(DTypeSig false "jointFile" (TyCon "String"))
(DFunDef false "jointFile" () (ELit (LString "medaka_joint_check_test.mdk")))
(DTypeSig false "jointOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Graph") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyApp (TyCon "Option") (TyCon "Joint")))))))
(DFunDef false "jointOf" ((PVar "snap") (PVar "graph") (PVar "limit") (PVar "entries")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "snapshotRoot") (EVar "snap"))) (DoLet false false (PVar "path") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "jointFile"))) (ELit (LString "")))) (DoLet false true (PVar "isAlike") (ELam ((PVar "e")) (EApp (EApp (EVar "all") (ELam ((PVar "file")) (EBinOp "==" (EApp (EApp (EFieldAccess (EVar "graph") "grReads") (EFieldAccess (EVar "e") "enPath")) (EVar "file")) (EApp (EApp (EFieldAccess (EVar "graph") "grReads") (EVar "path")) (EVar "file"))))) (EApp (EApp (EVar "loadedBy") (EVar "graph")) (EFieldAccess (EVar "e") "enPath"))))) (DoLet false false (PVar "members") (EApp (EApp (EVar "filterMap") (ELam ((PVar "e")) (EMatch (EApp (EApp (EVar "spellingOf") (EVar "root")) (EFieldAccess (EVar "e") "enPath")) (arm (PCon "Some" (PVar "spelling")) ((GBool (EApp (EVar "isAlike") (EVar "e")))) (EApp (EVar "Some") (ETuple (EVar "e") (EVar "spelling")))) (arm PWild () (EVar "None"))))) (EVar "entries"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "<" (EApp (EVar "length") (EVar "members")) (ELit (LInt 2))) (EApp (EVar "isSome") (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path")))) (EBinOp ">" (EApp (EApp (EVar "loadedTogether") (EVar "graph")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "members"))) (EVar "limit"))) (EVar "None") (EApp (EVar "Some") (ERecordCreate "Joint" ((fa "jnPath" (EVar "path")) (fa "jnText" (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "i") (PTuple PWild (PVar "spelling")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "spelling"))) (ELit (LString " as J"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "\n"))))) (EApp (EVar "indexed") (EVar "members"))))) (fa "jnMembers" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "members"))))))))))
(DTypeSig false "spellingOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "spellingOf" ((PVar "root") (PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/")))) (EVar "path"))) (ELam ((PVar "below")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripSuffix") (ELit (LString ".mdk"))) (EVar "below"))) (ELam ((PVar "name")) (ELet false (PVar "segments") (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "name")) (EIf (EApp (EApp (EVar "all") (EVar "isSegment")) (EVar "segments")) (EApp (EVar "Some") (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EVar "segments"))) (EVar "None"))))))))
(DTypeSig false "isSegment" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isSegment" ((PVar "segment")) (EMatch (EApp (EVar "chars") (EVar "segment")) (arm (PCons (PVar "first") (PVar "rest")) () (EBinOp "&&" (EApp (EVar "isLower") (EVar "first")) (EApp (EApp (EVar "all") (ELam ((PVar "c")) (EBinOp "||" (EBinOp "||" (EApp (EVar "isLower") (EVar "c")) (EApp (EVar "isDigit") (EVar "c"))) (EBinOp "==" (EVar "c") (ELit (LChar "_")))))) (EVar "rest")))) (arm (PList) () (EVar "False"))))
(DTypeSig false "jointKey" (TyFun (TyCon "Joint") (TyCon "String")))
(DFunDef false "jointKey" ((PVar "joint")) (EBinOp "++" (EBinOp "++" (ELit (LString "joint\t")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enPath"))) (EFieldAccess (EVar "joint") "jnMembers"))))) (ELit (LString ""))))
(DTypeSig false "checkJoint" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "Joint") (TyEffect ("IO") None (TyCon "Checked"))))))))
(DFunDef false "checkJoint" ((PVar "toolchain") (PVar "snap") (PVar "parses") (PVar "textAt") (PVar "joint")) (EBlock (DoLet false false (PVar "checked") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkEntry") (EVar "toolchain")) (EVar "snap")) (EVar "parses")) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "joint") "jnPath") (EFieldAccess (EVar "joint") "jnText")))) (EVar "textAt")) (EFieldAccess (EVar "joint") "jnPath"))) (DoLet false false (PVar "own") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "path") PWild)) (EBinOp "/=" (EVar "path") (EFieldAccess (EVar "joint") "jnPath")))) (EFieldAccess (EVar "checked") "ckFound"))) (DoLet false false (PVar "read") (EApp (EVar "setOf") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "own")))) (DoLet false false (PVar "ofGraph") (EApp (EApp (EVar "any") (ELam ((PTuple (PVar "path") (PVar "ds"))) (EApp (EApp (EVar "any") (ELam ((PVar "d")) (EBinOp "||" (EBinOp "&&" (EBinOp "==" (EVar "path") (EFieldAccess (EVar "joint") "jnPath")) (EApp (EVar "diagIsError") (EVar "d"))) (EApp (EVar "isGraphVerdict") (EVar "d"))))) (EVar "ds")))) (EFieldAccess (EVar "checked") "ckFound"))) (DoExpr (ERecordUpdate (EVar "checked") ((fa "ckLoaded" (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "checked") "ckLoaded") (EApp (EVar "not") (EVar "ofGraph"))) (EApp (EApp (EVar "all") (ELam ((PVar "e")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "e") "enPath")) (EVar "read"))))) (EFieldAccess (EVar "joint") "jnMembers")))) (fa "ckFound" (EVar "own")))))))
(DTypeSig false "graphVerdicts" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "graphVerdicts" () (EListLit (ELit (LString "T-CONFLICTING-IMPL")) (ELit (LString "T-FFI-SYMBOL-SIGNATURE"))))
(DTypeSig false "isGraphVerdict" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isGraphVerdict" ((PAs "d" (PCon "Diag" PWild (PVar "code") PWild PWild PWild PWild PWild))) (EBinOp "&&" (EApp (EVar "diagIsError") (EVar "d")) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "diagIdText") (EVar "code"))))) (EVar "graphVerdicts"))))
(DTypeSig false "jointChecked" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Graph") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyFun (TyCon "Joint") (TyEffect ("IO") None (TyCon "Checked"))) (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "Joint") (TyCon "Checked")))))))))))
(DFunDef false "jointChecked" ((PVar "snap") (PVar "graph") (PVar "limit") (PVar "profile") (PVar "check") (PVar "entries")) (ELetGroup ((lgb "go" (clause ((PVar "left") (PVar "among")) (EMatch (EApp (EApp (EApp (EApp (EVar "jointOf") (EVar "snap")) (EVar "graph")) (EVar "limit")) (EVar "among")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PVar "joint")) () (EBlock (DoLet false false (PVar "found") (EApp (EVar "check") (EVar "joint"))) (DoExpr (EIf (EFieldAccess (EVar "found") "ckLoaded") (EApp (EVar "Some") (ETuple (EVar "joint") (EVar "found"))) (EBlock (DoLet false true (PVar "withAny") (ELam ((PVar "isBad")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "ds"))) (EApp (EApp (EVar "any") (EVar "isBad")) (EVar "ds")))) (EFieldAccess (EVar "found") "ckFound"))))) (DoLet false false (PVar "ofGraph") (EApp (EVar "withAny") (EVar "isGraphVerdict"))) (DoLet false false (PVar "broken") (EApp (EVar "setOf") (EIf (EApp (EVar "isEmpty") (EVar "ofGraph")) (EApp (EVar "withAny") (EVar "diagIsError")) (EVar "ofGraph")))) (DoLet false true (PVar "reads") (ELam ((PVar "e")) (EApp (EApp (EVar "any") (ELam ((PVar "p")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "broken"))))) (EApp (EApp (EVar "loadedBy") (EVar "graph")) (EFieldAccess (EVar "e") "enPath"))))) (DoLet false false (PTuple (PVar "readers") (PVar "spared")) (EApp (EApp (EVar "partition") (EVar "reads")) (EFieldAccess (EVar "joint") "jnMembers"))) (DoLet false false (PVar "next") (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "ofGraph"))) (EBinOp ">" (EApp (EVar "length") (EVar "readers")) (EApp (EVar "length") (EVar "spared")))) (EVar "readers") (EVar "spared"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "left") (ELit (LInt 0))) (EBinOp "==" (EApp (EVar "length") (EVar "next")) (EApp (EVar "length") (EFieldAccess (EVar "joint") "jnMembers")))) (EVar "None") (EApp (EApp (EVar "go") (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EVar "next"))))))))))))) (EMatch (EVar "profile") (arm (PCon "Some" PWild) () (EVar "None")) (arm (PCon "None") () (EApp (EApp (EVar "go") (EVar "jointRetries")) (EVar "entries"))))))
(DTypeSig false "loadedTogether" (TyFun (TyCon "Graph") (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyCon "Int"))))
(DFunDef false "loadedTogether" (PWild (PList)) (ELit (LInt 0)))
(DFunDef false "loadedTogether" ((PVar "graph") (PVar "members")) (EApp (EFieldAccess (EVar "graph") "grWeight") (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enPath"))) (EVar "members"))))
(DTypeSig false "jointRetries" (TyCon "Int"))
(DFunDef false "jointRetries" () (ELit (LInt 2)))
(DTypeSig false "ownChecks" (TyFun (TyCon "Joint") (TyFun (TyApp (TyCon "List") (TyCon "Checked")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ownChecks" ((PVar "joint") (PVar "found")) (EBlock (DoLet false false (PVar "given") (EApp (EVar "setOf") (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "ckValueMains"))) (EVar "found")))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "path")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "given"))))) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enPath"))) (EFieldAccess (EVar "joint") "jnMembers"))))))
(DData Private "Side" () ((variant "Side" (ConNamed (field "sdFindings" (TyApp (TyCon "List") (TyCon "Finding"))) (field "sdRead" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "sdUntyped" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "sdWaiting" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "checkChange" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyEffect ("IO") None (TyCon "ChangeCheck"))))))))
(DFunDef false "checkChange" () (EApp (EVar "checkChangeWith") (EVar "False")))
(DTypeSig true "checkAfterFirst" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyEffect ("IO") None (TyCon "ChangeCheck"))))))))
(DFunDef false "checkAfterFirst" () (EApp (EVar "checkChangeWith") (EVar "True")))
(DTypeSig false "checkChangeWith" (TyFun (TyCon "Bool") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyEffect ("IO") None (TyCon "ChangeCheck")))))))))
(DFunDef false "checkChangeWith" ((PVar "afterFirst") (PVar "toolchain") (PVar "snap") (PVar "limit") (PVar "move") (PVar "edits")) (EBlock (DoLet false false (PVar "changed") (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "fePath"))) (EVar "edits"))) (DoLet false false (PVar "graph") (EApp (EApp (EVar "graphOf") (EFieldAccess (EVar "toolchain") "pnStdlibDir")) (EVar "snap"))) (DoLet false false (PVar "profile") (EApp (EApp (EVar "projectProfile") (EVar "toolchain")) (EApp (EVar "snapshotRoot") (EVar "snap")))) (DoLet false false (PVar "texts") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "e")) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "e") "fePath")) (EFieldAccess (EVar "e") "feAfter")) (EVar "texts")))) (EVar "edits"))) (DoLet false true (PVar "textAfter") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "texts")) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "Some") (EVar "text"))) (arm (PCon "None") () (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path")))))) (DoLet false false (PVar "parses") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "check") (EApp (EApp (EApp (EApp (EVar "checkEntry") (EVar "toolchain")) (EVar "snap")) (EVar "parses")) (EVar "None"))) (DoLet false true (PVar "keyOf") (ELam ((PVar "what")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EVar "profile")))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString ""))))) (DoLet false false (PVar "entries") (EApp (EApp (EApp (EVar "entriesIn") (EVar "graph")) (EApp (EVar "remembered") (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (EVar "declaresMain")) (EApp (EVar "textAfter") (EVar "path")))))) (EVar "changed"))) (DoLet false false (PVar "loadsAfter") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "once") (ELam ((PVar "key")) (ELam ((PVar "load")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "key")) (EVar "loadsAfter")) (arm (PCon "Some" (PVar "found")) () (EVar "found")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "found") (EApp (EVar "load") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "key")) (EVar "found")) (EVar "loadsAfter"))) (DoExpr (EVar "found")))))))) (DoLet false true (PVar "jointAfter") (ELam ((PVar "joint")) (EApp (EApp (EVar "once") (EApp (EVar "jointKey") (EVar "joint"))) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EVar "checkJoint") (EVar "toolchain")) (EVar "snap")) (EVar "parses")) (EVar "textAfter")) (EVar "joint")))))) (DoLet false true (PVar "entryAfter") (ELam ((PVar "entry")) (EApp (EApp (EVar "once") (EBinOp "++" (EBinOp "++" (ELit (LString "entry\t")) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString "")))) (ELam ((PLit LUnit)) (EApp (EApp (EVar "check") (EVar "textAfter")) (EVar "entry")))))) (DoLet false false (PVar "alone") (EIf (EVar "afterFirst") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "afterAlone") (EVar "snap")) (EVar "graph")) (EVar "limit")) (EVar "profile")) (EVar "changed")) (EVar "entries")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "jointChecked") (EVar "snap")) (EVar "graph")) (EVar "limit")) (EVar "profile")) (EVar "jointAfter")) (EVar "entries"))) (EVar "entryAfter")) (EVar "None"))) (DoExpr (EMatch (EVar "alone") (arm (PCon "Some" (PVar "clean")) () (EVar "clean")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "jointBefore") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "jointChecked") (EVar "snap")) (EVar "graph")) (EVar "limit")) (EVar "profile")) (ELam ((PVar "joint")) (EApp (EApp (EApp (EVar "checkedOnce") (EVar "snap")) (EApp (EVar "keyOf") (EApp (EVar "jointKey") (EVar "joint")))) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EVar "checkJoint") (EVar "toolchain")) (EVar "snap")) (EVar "parses")) (EApp (EVar "sourceText") (EVar "snap"))) (EVar "joint")))))) (EVar "entries"))) (DoLet false false (PVar "together") (EApp (EApp (EVar "andThen") (EVar "jointBefore")) (ELam ((PTuple (PVar "joint") (PVar "found"))) (EBlock (DoLet false false (PVar "foundAfter") (EApp (EVar "jointAfter") (EVar "joint"))) (DoExpr (EIf (EFieldAccess (EVar "foundAfter") "ckLoaded") (EApp (EVar "Some") (ETuple (EVar "joint") (EVar "found") (EVar "foundAfter"))) (EVar "None"))))))) (DoLet false false (PTuple (PVar "members") (PVar "programs")) (EMatch (EVar "together") (arm (PCon "Some" (PTuple (PVar "joint") (PVar "found") (PVar "foundAfter"))) () (ETuple (EFieldAccess (EVar "joint") "jnMembers") (EApp (EApp (EVar "ownChecks") (EVar "joint")) (EListLit (EVar "found") (EVar "foundAfter"))))) (arm (PCon "None") () (ETuple (EListLit) (EListLit))))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EApp (EApp (EVar "scopeAmong") (EBinOp "-" (EVar "limit") (EApp (EApp (EVar "loadedTogether") (EVar "graph")) (EVar "members")))) (EVar "changed")) (EVar "entries")) (EVar "members")) (EVar "programs"))) (DoLet false false (PVar "loads") (EBinOp "++" (EApp (EVar "toList") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "j") PWild PWild)) (EFieldAccess (EVar "j") "jnPath"))) (EVar "together"))) (EFieldAccess (EVar "scope") "scEntries"))) (DoLet false false (PVar "before") (EApp (EApp (EApp (EVar "sideOf") (EVar "graph")) (EVar "loads")) (ELam ((PVar "entry")) (EMatch (EVar "together") (arm (PCon "Some" (PTuple (PVar "j") (PVar "found") PWild)) ((GBool (EBinOp "==" (EFieldAccess (EVar "j") "jnPath") (EVar "entry")))) (EApp (EVar "Some") (EVar "found"))) (arm PWild () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "checkedOnce") (EVar "snap")) (EApp (EVar "keyOf") (EVar "entry"))) (ELam ((PLit LUnit)) (EApp (EApp (EVar "check") (EApp (EVar "sourceText") (EVar "snap"))) (EVar "entry")))))))))) (DoLet false false (PVar "after") (EApp (EApp (EApp (EVar "sideOf") (EVar "graph")) (EVar "loads")) (ELam ((PVar "entry")) (EMatch (EVar "together") (arm (PCon "Some" (PTuple (PVar "j") PWild (PVar "found"))) ((GBool (EBinOp "==" (EFieldAccess (EVar "j") "jnPath") (EVar "entry")))) (EApp (EVar "Some") (EVar "found"))) (arm PWild () (EApp (EVar "Some") (EApp (EVar "entryAfter") (EVar "entry")))))))) (DoLet false false (PVar "found") (EApp (EApp (EApp (EVar "deltaOf") (EVar "move")) (EFieldAccess (EVar "before") "sdFindings")) (EFieldAccess (EVar "after") "sdFindings"))) (DoLet false true (PVar "isUnknown") (ELam ((PVar "f")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "f") "fdFile")) (EFieldAccess (EVar "after") "sdUntyped"))))) (DoLet false false (PVar "read") (EApp (EApp (EVar "filter") (EApp (EVar "isProjectFile") (EVar "snap"))) (EApp (EVar "H.keys") (EFieldAccess (EVar "before") "sdRead")))) (DoLet false true (PVar "isMissing") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "table")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "table"))))) (EListLit (EFieldAccess (EVar "before") "sdRead") (EFieldAccess (EVar "before") "sdUntyped") (EFieldAccess (EVar "after") "sdRead") (EFieldAccess (EVar "after") "sdUntyped")))))) (DoExpr (ERecordCreate "ChangeCheck" ((fa "ccDelta" (ERecordUpdate (EVar "found") ((fa "dlGone" (EApp (EApp (EVar "filter") (EBinOp "<<" (EVar "not") (EVar "isUnknown"))) (EFieldAccess (EVar "found") "dlGone")))))) (fa "ccUnknown" (EApp (EApp (EVar "filter") (EVar "isUnknown")) (EFieldAccess (EVar "found") "dlGone"))) (fa "ccEntries" (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enPath"))) (EVar "members")) (EFieldAccess (EVar "scope") "scEntries"))) (fa "ccJoint" (EApp (EVar "length") (EVar "members"))) (fa "ccAsModules" (EFieldAccess (EVar "scope") "scLater")) (fa "ccChecked" (EApp (EVar "sort") (EVar "read"))) (fa "ccUnchecked" (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EFieldAccess (EVar "scope") "scUnreached") (EApp (EApp (EVar "filter") (EVar "isMissing")) (EFieldAccess (EVar "scope") "scReached")))))) (fa "ccUntypedBefore" (EApp (EVar "sort") (EApp (EVar "H.keys") (EFieldAccess (EVar "before") "sdUntyped")))) (fa "ccUntypedAfter" (EApp (EVar "sort") (EApp (EVar "H.keys") (EFieldAccess (EVar "after") "sdUntyped")))) (fa "ccProfile" (EVar "profile")) (fa "ccCompared" (EVar "True")))))))))))
(DTypeSig false "afterAlone" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Graph") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Joint") (TyCon "Checked"))) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Checked"))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "ChangeCheck"))))))))))))
(DFunDef false "afterAlone" ((PVar "snap") (PVar "graph") (PVar "limit") (PVar "profile") (PVar "changed") (PVar "entries") (PVar "joint") (PVar "entryAfter")) (EBlock (DoLet false false (PTuple (PVar "members") (PVar "programs")) (EMatch (EVar "joint") (arm (PCon "Some" (PTuple (PVar "j") (PVar "found"))) () (ETuple (EFieldAccess (EVar "j") "jnMembers") (EApp (EApp (EVar "ownChecks") (EVar "j")) (EListLit (EVar "found"))))) (arm (PCon "None") () (ETuple (EListLit) (EListLit))))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EApp (EApp (EVar "scopeAmong") (EBinOp "-" (EVar "limit") (EApp (EApp (EVar "loadedTogether") (EVar "graph")) (EVar "members")))) (EVar "changed")) (EVar "entries")) (EVar "members")) (EVar "programs"))) (DoLet false false (PVar "loads") (EBinOp "++" (EApp (EVar "toList") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "j") PWild)) (EFieldAccess (EVar "j") "jnPath"))) (EVar "joint"))) (EFieldAccess (EVar "scope") "scEntries"))) (DoLet false false (PVar "after") (EApp (EApp (EApp (EVar "sideOf") (EVar "graph")) (EVar "loads")) (ELam ((PVar "entry")) (EMatch (EVar "joint") (arm (PCon "Some" (PTuple (PVar "j") (PVar "found"))) ((GBool (EBinOp "==" (EFieldAccess (EVar "j") "jnPath") (EVar "entry")))) (EApp (EVar "Some") (EVar "found"))) (arm PWild () (EApp (EVar "Some") (EApp (EVar "entryAfter") (EVar "entry")))))))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "any") (ELam ((PVar "f")) (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")))) (EFieldAccess (EVar "after") "sdFindings")) (EBinOp ">" (EApp (EVar "H.size") (EFieldAccess (EVar "after") "sdUntyped")) (ELit (LInt 0)))) (EVar "None") (EBlock (DoLet false true (PVar "isMissing") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "p")) (EFieldAccess (EVar "after") "sdRead"))))) (DoExpr (EApp (EVar "Some") (ERecordCreate "ChangeCheck" ((fa "ccDelta" (ERecordCreate "Delta" ((fa "dlNew" (EListLit)) (fa "dlGone" (EListLit)) (fa "dlKept" (EApp (EApp (EVar "map") (ELam ((PVar "f")) (ETuple (EVar "f") (EVar "f")))) (EFieldAccess (EVar "after") "sdFindings"))) (fa "dlUnclear" (EListLit))))) (fa "ccUnknown" (EListLit)) (fa "ccEntries" (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enPath"))) (EVar "members")) (EFieldAccess (EVar "scope") "scEntries"))) (fa "ccJoint" (EApp (EVar "length") (EVar "members"))) (fa "ccAsModules" (EFieldAccess (EVar "scope") "scLater")) (fa "ccChecked" (EApp (EVar "sort") (EApp (EApp (EVar "filter") (EApp (EVar "isProjectFile") (EVar "snap"))) (EApp (EVar "H.keys") (EFieldAccess (EVar "after") "sdRead"))))) (fa "ccUnchecked" (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EFieldAccess (EVar "scope") "scUnreached") (EApp (EApp (EVar "filter") (EVar "isMissing")) (EFieldAccess (EVar "scope") "scReached")))))) (fa "ccUntypedBefore" (EListLit)) (fa "ccUntypedAfter" (EListLit)) (fa "ccProfile" (EVar "profile")) (fa "ccCompared" (EVar "False")))))))))))
(DData Public "ScopeCheck" () ((variant "ScopeCheck" (ConNamed (field "skFindings" (TyApp (TyCon "List") (TyCon "Finding"))) (field "skEntries" (TyApp (TyCon "List") (TyCon "String"))) (field "skJoint" (TyCon "Int")) (field "skMade" (TyCon "Int")) (field "skAsModules" (TyApp (TyCon "List") (TyCon "String"))) (field "skWaiting" (TyCon "Int")) (field "skLeft" (TyCon "Int")) (field "skChecked" (TyApp (TyCon "List") (TyCon "String"))) (field "skDependents" (TyApp (TyCon "List") (TyCon "String"))) (field "skUnchecked" (TyApp (TyCon "List") (TyCon "String"))) (field "skUntyped" (TyApp (TyCon "List") (TyCon "String"))) (field "skProfile" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig true "checkScope" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "ScopeCheck"))))))))
(DFunDef false "checkScope" ((PVar "toolchain") (PVar "snap") (PVar "limit") (PVar "mayStart") (PVar "files")) (EBlock (DoLet false false (PVar "graph") (EApp (EApp (EVar "graphOf") (EFieldAccess (EVar "toolchain") "pnStdlibDir")) (EVar "snap"))) (DoLet false false (PVar "profile") (EApp (EApp (EVar "projectProfile") (EVar "toolchain")) (EApp (EVar "snapshotRoot") (EVar "snap")))) (DoLet false false (PVar "parses") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "check") (EApp (EApp (EApp (EApp (EApp (EVar "checkEntry") (EVar "toolchain")) (EVar "snap")) (EVar "parses")) (EVar "None")) (EApp (EVar "sourceText") (EVar "snap")))) (DoLet false true (PVar "keyOf") (ELam ((PVar "what")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EVar "profile")))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString ""))))) (DoLet false false (PVar "entries") (EApp (EApp (EApp (EVar "entriesIn") (EVar "graph")) (EApp (EVar "remembered") (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (EVar "declaresMain")) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path")))))) (EVar "files"))) (DoLet false false (PVar "together") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "jointChecked") (EVar "snap")) (EVar "graph")) (EVar "limit")) (EVar "profile")) (ELam ((PVar "joint")) (EApp (EApp (EApp (EVar "checkedOnce") (EVar "snap")) (EApp (EVar "keyOf") (EApp (EVar "jointKey") (EVar "joint")))) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EVar "checkJoint") (EVar "toolchain")) (EVar "snap")) (EVar "parses")) (EApp (EVar "sourceText") (EVar "snap"))) (EVar "joint")))))) (EVar "entries"))) (DoLet false false (PTuple (PVar "members") (PVar "programs")) (EMatch (EVar "together") (arm (PCon "Some" (PTuple (PVar "joint") (PVar "found"))) () (ETuple (EFieldAccess (EVar "joint") "jnMembers") (EApp (EApp (EVar "ownChecks") (EVar "joint")) (EListLit (EVar "found"))))) (arm (PCon "None") () (ETuple (EListLit) (EListLit))))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EApp (EApp (EVar "scopeAmong") (EBinOp "-" (EVar "limit") (EApp (EApp (EVar "loadedTogether") (EVar "graph")) (EVar "members")))) (EVar "files")) (EVar "entries")) (EVar "members")) (EVar "programs"))) (DoLet false false (PVar "needed") (EApp (EVar "setOf") (EApp (EApp (EVar "take") (EFieldAccess (EVar "scope") "scNeeded")) (EFieldAccess (EVar "scope") "scEntries")))) (DoLet false false (PVar "loads") (EBinOp "++" (EApp (EVar "toList") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "j") PWild)) (EFieldAccess (EVar "j") "jnPath"))) (EVar "together"))) (EFieldAccess (EVar "scope") "scEntries"))) (DoLet false false (PVar "side") (EApp (EApp (EApp (EVar "sideOf") (EVar "graph")) (EVar "loads")) (ELam ((PVar "entry")) (EMatch (EVar "together") (arm (PCon "Some" (PTuple (PVar "j") (PVar "found"))) ((GBool (EBinOp "==" (EFieldAccess (EVar "j") "jnPath") (EVar "entry")))) (EApp (EVar "Some") (EVar "found"))) (arm PWild () (EBlock (DoLet false false (PVar "key") (EApp (EVar "keyOf") (EVar "entry"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "entry")) (EVar "needed"))) (EApp (EApp (EVar "wasChecked") (EVar "snap")) (EVar "key"))) (EApp (EVar "mayStart") (ELit LUnit))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "checkedOnce") (EVar "snap")) (EVar "key")) (ELam ((PLit LUnit)) (EApp (EVar "check") (EVar "entry"))))) (EVar "None"))))))))) (DoLet false false (PVar "asked") (EApp (EVar "setOf") (EVar "files"))) (DoLet false true (PVar "isRead") (ELam ((PVar "p")) (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "p")) (EFieldAccess (EVar "side") "sdRead"))) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "p")) (EFieldAccess (EVar "side") "sdUntyped")))))) (DoLet false false (PVar "isJoint") (EApp (EVar "setOf") (EVar "programs"))) (DoLet false false (PVar "isProgram") (EApp (EVar "setOf") (EBinOp "++" (EVar "programs") (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enPath"))) (EApp (EApp (EVar "filter") (ELam ((PVar "e")) (EBinOp "&&" (EFieldAccess (EVar "e") "enProgram") (EApp (EVar "isRead") (EFieldAccess (EVar "e") "enPath"))))) (EVar "entries")))))) (DoLet false false (PVar "asModules") (EApp (EApp (EVar "filter") (ELam ((PVar "p")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "isProgram"))))) (EFieldAccess (EVar "side") "sdWaiting"))) (DoLet false false (PVar "waiting") (EApp (EApp (EVar "filter") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "isJoint"))))) (EFieldAccess (EVar "side") "sdWaiting"))) (DoExpr (ERecordCreate "ScopeCheck" ((fa "skFindings" (EFieldAccess (EVar "side") "sdFindings")) (fa "skEntries" (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enPath"))) (EVar "members")) (EFieldAccess (EVar "scope") "scEntries"))) (fa "skJoint" (EApp (EVar "length") (EVar "members"))) (fa "skMade" (EBinOp "-" (EApp (EVar "length") (EVar "loads")) (EApp (EVar "length") (EFieldAccess (EVar "side") "sdWaiting")))) (fa "skAsModules" (EBinOp "++" (EVar "asModules") (EFieldAccess (EVar "scope") "scLater"))) (fa "skWaiting" (EApp (EVar "length") (EVar "waiting"))) (fa "skLeft" (EFieldAccess (EVar "scope") "scLeft")) (fa "skChecked" (EApp (EVar "sort") (EApp (EApp (EVar "filter") (EApp (EVar "isProjectFile") (EVar "snap"))) (EApp (EVar "H.keys") (EFieldAccess (EVar "side") "sdRead"))))) (fa "skDependents" (EApp (EApp (EVar "filter") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "asked"))))) (EApp (EApp (EVar "closure") (EApp (EVar "importedBy") (EFieldAccess (EVar "graph") "grImporters"))) (EVar "files")))) (fa "skUnchecked" (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EFieldAccess (EVar "scope") "scUnreached") (EApp (EApp (EVar "filter") (EBinOp "<<" (EVar "not") (EVar "isRead"))) (EFieldAccess (EVar "scope") "scReached")))))) (fa "skUntyped" (EApp (EVar "sort") (EApp (EVar "H.keys") (EFieldAccess (EVar "side") "sdUntyped")))) (fa "skProfile" (EVar "profile")))))))
(DTypeSig false "isProjectFile" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isProjectFile" ((PVar "snap")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "setOf") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scPath"))) (EApp (EVar "projectSources") (EVar "snap"))))) (DoExpr (ELam ((PVar "path")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "own")))))))
(DTypeSig false "projectProfile" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "projectProfile" ((PVar "toolchain") (PVar "root")) (EMatch (EApp (EApp (EVar "carryManifestProfile") (EFieldAccess (EVar "toolchain") "pnStdlibDir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/main.mdk")))) (arm (PCon "Ok" (PLit LUnit)) () (EApp (EApp (EVar "map") (EVar "profileName")) (EUnOp "!" (EVar "selectedProfile")))) (arm (PCon "Err" PWild) () (EVar "None"))))
(DTypeSig false "sideOf" (TyFun (TyCon "Graph") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Checked")))) (TyEffect ("IO") None (TyCon "Side"))))))
(DFunDef false "sideOf" ((PVar "graph") (PVar "entries") (PVar "check")) (EBlock (DoLet false false (PVar "side") (ERecordCreate "Side" ((fa "sdFindings" (EListLit)) (fa "sdRead" (EApp (EVar "hmNew") (ELit LUnit))) (fa "sdUntyped" (EApp (EVar "hmNew") (ELit LUnit))) (fa "sdWaiting" (EListLit))))) (DoLet false false (PVar "seen") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "waiting") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "findings") (EApp (EApp (EVar "flatMap") (ELam ((PVar "entry")) (EMatch (EApp (EVar "check") (EVar "entry")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "waiting")) (EBinOp "::" (EVar "entry") (EUnOp "!" (EVar "waiting"))))) (DoExpr (EListLit)))) (arm (PCon "Some" (PCon "Checked" (PVar "loaded") (PVar "found") PWild)) () (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "p") PWild)) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EFieldAccess (EVar "side") "sdRead")))) (EVar "found"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EFieldAccess (EVar "side") "sdUntyped")))) (EIf (EVar "loaded") (EApp (EApp (EApp (EVar "untypedAmong") (EVar "graph")) (EVar "entry")) (EVar "found")) (EApp (EApp (EVar "loadedBy") (EVar "graph")) (EVar "entry"))))) (DoExpr (EApp (EApp (EVar "filter") (EApp (EVar "isFirst") (EVar "seen"))) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "file") (PVar "diags"))) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (ERecordCreate "Finding" ((fa "fdFile" (EVar "file")) (fa "fdDiag" (EVar "d")))))) (EApp (EApp (EVar "flatMap") (EVar "eachPlace")) (EVar "diags"))))) (EVar "found"))))))))) (EVar "entries"))) (DoExpr (ERecordUpdate (EVar "side") ((fa "sdFindings" (EVar "findings")) (fa "sdWaiting" (EApp (EVar "reverse") (EUnOp "!" (EVar "waiting")))))))))
(DTypeSig false "isFirst" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Finding") (TyCon "Bool"))))
(DFunDef false "isFirst" ((PVar "seen") (PVar "f")) (EBlock (DoLet false false (PCon "Diag" PWild (PVar "code") (PVar "message") (PVar "loc") PWild PWild PWild) (EFieldAccess (EVar "f") "fdDiag")) (DoLet false false (PVar "place") (EMatch (EVar "loc") (arm (PCon "Some" (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sl"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "sc"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "el"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "ec"))) (ELit (LString "")))) (arm (PCon "None") () (ELit (LString "-"))))) (DoLet false false (PVar "mark") (EIf (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")) (ELit (LString "error")) (ELit (LString "warning")))) (DoLet false false (PVar "key") (EApp (EApp (EVar "joinWith") (ELit (LString "\t"))) (EListLit (EFieldAccess (EVar "f") "fdFile") (EVar "place") (EVar "mark") (EApp (EVar "diagIdText") (EVar "code")) (EVar "message")))) (DoLet false false (PVar "first") (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "key")) (EVar "seen")))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "key")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EVar "first"))))
(DTypeSig false "untypedAmong" (TyFun (TyCon "Graph") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "untypedAmong" ((PVar "graph") (PVar "entry") (PVar "found")) (EBlock (DoLet false false (PVar "unresolved") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "file") (PVar "diags"))) (EIf (EApp (EApp (EVar "any") (EVar "isResolveError")) (EVar "diags")) (EApp (EVar "Some") (EVar "file")) (EVar "None")))) (EVar "found"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "unresolved")) (EListLit) (EBlock (DoLet false false (PVar "importers") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "file") PWild)) (EApp (EApp (EVar "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (EBinOp "::" (EVar "file") (EApp (EApp (EVar "importedBy") (EVar "importers")) (EVar "p")))) (EVar "importers")))) (EApp (EApp (EFieldAccess (EVar "graph") "grReads") (EVar "entry")) (EVar "file"))))) (EVar "found"))) (DoExpr (EApp (EApp (EVar "closure") (EApp (EVar "importedBy") (EVar "importers"))) (EVar "unresolved"))))))))
(DTypeSig false "isResolveError" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isResolveError" ((PAs "d" (PCon "Diag" PWild (PVar "code") PWild PWild PWild PWild PWild))) (EBinOp "&&" (EApp (EVar "diagIsError") (EVar "d")) (EBinOp "==" (EApp (EVar "diagIdKind") (EVar "code")) (ELit (LString "resolve")))))
(DTypeSig false "checkEntry" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Checked")))))))))
(DFunDef false "checkEntry" ((PVar "toolchain") (PVar "snap") (PVar "parses") (PVar "extra") (PVar "textAt") (PVar "entry")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "toolchain") "pnStdlibDir")) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "entry"))) (DoLet false true (PVar "read") (ELam ((PVar "path")) (EMatch (EVar "extra") (arm (PCon "Some" (PTuple (PVar "held") (PVar "text"))) ((GBool (EBinOp "==" (EVar "held") (EVar "path")))) (EApp (EVar "Some") (EVar "text"))) (arm PWild () (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "pathInSnapshot") (EVar "snap")) (EVar "path"))) (EVar "textAt")))))) (DoLet false true (PVar "owned") (ELam ((PVar "mods")) (EBlock (DoLet false false (PTuple (PVar "flat") (PVar "names")) (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EVar "entry")) (EVar "roots")) (EVar "stdlibDir")) (EApp (EApp (EVar "map") (EVar "idAndDecls")) (EVar "mods")))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "flat")) (EVar "names")) (EVar "omEmpty")))))) (DoLet false false (PVar "load") (ERecordUpdate (EApp (EApp (EApp (EApp (EApp (EVar "freshLoad") (EVar "read")) (EVar "entry")) (EVar "roots")) (EFieldAccess (EVar "toolchain") "pnRuntimeSrc")) (EFieldAccess (EVar "toolchain") "pnCoreSrc")) ((fa "plParseCache" (EVar "parses")) (fa "plFacts" (EApp (EVar "Some") (EVar "owned")))))) (DoLet false false (PVar "analysis") (EApp (EApp (EVar "analyzeProjectResolved") (EApp (EVar "stdlibExportsReader") (EVar "roots"))) (EApp (EApp (EVar "checkQuery") (EVar "load")) (EVar "stdlibDir")))) (DoLet false false (PVar "judged") (EApp (EApp (EApp (EApp (EVar "withTargetRefusal") (EVar "toolchain")) (EVar "entry")) (EFieldAccess (EVar "analysis") "paDrive")) (EFieldAccess (EVar "analysis") "paDiags"))) (DoLet false false (PVar "found") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "path") (PVar "diags"))) (ETuple (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "pathInSnapshot") (EVar "snap")) (EVar "path"))) (EVar "diags")))) (EVar "judged"))) (DoLet false false (PVar "clean") (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PTuple PWild (PVar "diags"))) (EApp (EApp (EVar "any") (EVar "diagIsError")) (EVar "diags")))) (EVar "found")))) (DoLet false false (PVar "shape") (EMatch (EApp (EApp (EVar "andThen") (EApp (EVar "textAt") (EVar "entry"))) (EBinOp ">>" (EVar "parseLocatedResult") (EVar "toOption"))) (arm (PCon "Some" (PVar "decls")) ((GBool (EVar "clean"))) (EListLit (ETuple (EVar "entry") (EApp (EApp (EApp (EApp (EVar "mainShapeWarnings") (EListLit)) (EListLit)) (EListLit)) (EVar "decls"))))) (arm PWild () (EListLit)))) (DoLet false true (PVar "inSnapshot") (ELam ((PVar "path")) (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "pathInSnapshot") (EVar "snap")) (EVar "path"))))) (DoLet false false (PVar "pathOf") (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "drive")) (EFieldAccess (EVar "drive") "cdPaths"))) (EFieldAccess (EVar "analysis") "paDrive"))) (DoLet false false (PVar "valueMains") (EMatch (EFieldAccess (EVar "analysis") "paKeyed") (arm (PCon "Some" (PTuple (PTuple (PVar "report") PWild) PWild)) () (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "mid") (PVar "schemes"))) (EMatch (EApp (EApp (EVar "lookupAssoc") (ELit (LString "main"))) (EVar "schemes")) (arm (PCon "Some" (PVar "published")) ((GBool (EApp (EVar "not") (EApp (EVar "givesUnit") (EFieldAccess (EVar "published") "psScheme"))))) (EApp (EApp (EVar "map") (EVar "inSnapshot")) (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EVar "pathOf")))) (arm PWild () (EVar "None"))))) (EFieldAccess (EFieldAccess (EVar "report") "trPartial") "paSchemes"))) (arm (PCon "None") () (EListLit)))) (DoExpr (ERecordCreate "Checked" ((fa "ckLoaded" (EApp (EVar "isSome") (EFieldAccess (EVar "analysis") "paKeyed"))) (fa "ckFound" (EBinOp "++" (EVar "found") (EVar "shape"))) (fa "ckValueMains" (EVar "valueMains")))))))
(DTypeSig false "givesUnit" (TyFun (TyCon "Scheme") (TyCon "Bool")))
(DFunDef false "givesUnit" ((PCon "Forall" PWild PWild PWild PWild PWild (PVar "t"))) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TCon" (PLit (LString "Unit")) PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_drive") ((mem "DriveInputs" true))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" true) (mem "diagIdKind" false) (mem "diagIdText" false) (mem "eachPlace" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "CheckDrive" true) (mem "ProjectAnalysis" true) (mem "ProjectLoad" true) (mem "analyzeProjectResolved" false) (mem "checkQuery" false) (mem "diagIsError" false) (mem "freshLoad" false))))
(DUse false (UseGroup ("driver" "stdlib_exports") ((mem "stdlibExportsReader" false))))
(DUse false (UseGroup ("driver" "main_shape") ((mem "mainShapeWarnings" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "idAndDecls" false))))
(DUse false (UseGroup ("driver" "project_manifest") ((mem "readDeps" false))))
(DUse false (UseGroup ("driver" "module_trust") ((mem "stdlibOwnership" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetSearchRoots" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryManifestProfile" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "Loc" true) (mem "Ns" true))))
(DUse false (UseGroup ("frontend" "name_scope") ((mem "declaredNames" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseLocatedResult" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseAlias ("hash_map") "H"))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "indexed" false) (mem "partition" false) (mem "reverse" false) (mem "sort" false) (mem "sortOn" false) (mem "take" false) (mem "unique" false))))
(DUse false (UseGroup ("string") ((mem "chars" false) (mem "contains" false "hasText") (mem "endsWith" false) (mem "replaceAll" false) (mem "split" false) (mem "stripPrefix" false) (mem "stripSuffix" false))))
(DUse false (UseGroup ("support" "char") ((mem "isDigit" false) (mem "isLower" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "dirOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "lookupAssoc" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Checked" true) (mem "Snapshot" false) (mem "Source" true) (mem "checkedOnce" false) (mem "importsByModule" false) (mem "pathInSnapshot" false) (mem "projectSources" false) (mem "secondPaths" false) (mem "snapshotRoot" false) (mem "sourceText" false) (mem "wasChecked" false) (mem "writtenImports" false))))
(DUse false (UseGroup ("tools" "diagnostic_delta") ((mem "Delta" true) (mem "Finding" true) (mem "deltaOf" false))))
(DUse false (UseGroup ("tools" "target_gate") ((mem "withTargetRefusal" false))))
(DUse false (UseGroup ("tools" "text_edits") ((mem "FileEdit" true))))
(DUse false (UseGroup ("types" "publish") ((mem "PartialAnalysis" true) (mem "PubScheme" true) (mem "TcReport" true))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "profileName" false) (mem "selectedProfile" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "driveInputsFor" false))))
(DData Public "ChangeCheck" () ((variant "ChangeCheck" (ConNamed (field "ccDelta" (TyCon "Delta")) (field "ccUnknown" (TyApp (TyCon "List") (TyCon "Finding"))) (field "ccEntries" (TyApp (TyCon "List") (TyCon "String"))) (field "ccJoint" (TyCon "Int")) (field "ccAsModules" (TyApp (TyCon "List") (TyCon "String"))) (field "ccChecked" (TyApp (TyCon "List") (TyCon "String"))) (field "ccUnchecked" (TyApp (TyCon "List") (TyCon "String"))) (field "ccUntypedBefore" (TyApp (TyCon "List") (TyCon "String"))) (field "ccUntypedAfter" (TyApp (TyCon "List") (TyCon "String"))) (field "ccProfile" (TyApp (TyCon "Option") (TyCon "String"))) (field "ccCompared" (TyCon "Bool"))))) ())
(DData Private "Graph" () ((variant "Graph" (ConNamed (field "grImporters" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "grReads" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "grIsHome" (TyFun (TyCon "String") (TyCon "Bool"))) (field "grWeight" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int")))))) ())
(DTypeSig false "graphOf" (TyFun (TyCon "String") (TyFun (TyCon "Snapshot") (TyEffect ("IO") None (TyCon "Graph")))))
(DFunDef false "graphOf" ((PVar "stdlibDir") (PVar "snap")) (EBlock (DoLet false false (PVar "sources") (EApp (EVar "projectSources") (EVar "snap"))) (DoLet false false (PVar "root") (EApp (EVar "snapshotRoot") (EVar "snap"))) (DoLet false false (PVar "second") (EApp (EVar "secondPaths") (EVar "snap"))) (DoLet false false (PVar "files") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "s") "scPath")) (EFieldAccess (EVar "s") "scPath")) (EVar "files")))) (EVar "sources"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "path") (PVar "held"))) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "files"))) (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "held")) (EVar "files")) (ELit LUnit)))) (EVar "second"))) (DoLet false false (PVar "homes") (EApp (EVar "unique") (EBinOp "::" (EVar "root") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EVar "dirOf") (EFieldAccess (EVar "s") "scPath")))) (EVar "sources")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "path") PWild)) (EApp (EVar "dirOf") (EVar "path")))) (EVar "second")))))) (DoLet false false (PVar "shared") (EIf (EBinOp "||" (EBinOp "==" (EVar "root") (EVar "stdlibDir")) (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka.toml"))))) (EListLit (EVar "root")) (EListLit))) (DoLet false false (PVar "packages") (EApp (EVar "setOf") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "readDeps") (EVar "root"))))) (DoLet false true (PVar "fileAt") (ELam ((PVar "path")) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "files")))) (DoLet false false (PVar "importsOf") (ELam ((PVar "path")) (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "filter") (ELam ((PVar "m")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EApp (EVar "firstSegment") (EVar "m"))) (EVar "packages")))))) (EApp (EApp (EVar "writtenImports") (EVar "snap")) (EVar "path"))))) (DoLet false false (PVar "spellings") (EApp (EVar "unique") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "s")) (EApp (EApp (EDictApp "flatMap") (EVar "identity")) (EApp (EVar "importsOf") (EFieldAccess (EVar "s") "scPath"))))) (EVar "sources")))) (DoLet false true (PVar "heldIn") (ELam ((PVar "dir")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EApp (EVar "isSome") (EApp (EVar "fileAt") (EVar "path"))))) (EApp (EApp (EMethodRef "map") (EApp (EVar "fileOfImport") (EVar "dir"))) (EVar "spellings"))))) (DoLet false false (PVar "homeKey") (EApp (EVar "remembered") (ELam ((PVar "home")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "home")))) (EVar "shared")) (ELit (LString "")) (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EVar "heldIn") (EVar "home"))))))) (DoLet false true (PVar "reads") (ELam ((PVar "dirs")) (ELam ((PVar "path")) (EBlock (DoLet false true (PVar "here") (ELam ((PVar "m")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "dir")) (EApp (EApp (EVar "fileOfImport") (EVar "dir")) (EVar "m")))) (EVar "dirs")))) (DoExpr (EApp (EVar "unique") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "ms")) (EApp (EVar "head") (EApp (EApp (EMethodRef "filterMap") (EVar "fileAt")) (EApp (EApp (EDictApp "flatMap") (EVar "here")) (EVar "ms")))))) (EApp (EVar "importsOf") (EVar "path"))))))))) (DoLet false false (PVar "readsOf") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "places") (EApp (EVar "remembered") (ELam ((PVar "m")) (EApp (EVar "unique") (EApp (EApp (EMethodRef "filterMap") (EVar "fileAt")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "dir")) (EApp (EApp (EVar "fileOfImport") (EVar "dir")) (EVar "m")))) (EVar "homes"))))))) (DoLet false false (PVar "importers") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "s")) (EApp (EApp (EDictApp "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (EBinOp "::" (EFieldAccess (EVar "s") "scPath") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "importers"))))) (EVar "importers")))) (EApp (EVar "unique") (EApp (EApp (EDictApp "flatMap") (EVar "places")) (EApp (EApp (EDictApp "flatMap") (EVar "identity")) (EApp (EVar "importsOf") (EFieldAccess (EVar "s") "scPath")))))))) (EVar "sources"))) (DoLet false false (PVar "modules") (EApp (EVar "importsByModule") (EVar "snap"))) (DoLet false false (PVar "moduleOf") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "s") "scPath")) (EFieldAccess (EVar "s") "scModule")) (EVar "moduleOf")))) (EVar "sources"))) (DoExpr (ERecordCreate "Graph" ((fa "grImporters" (EVar "importers")) (fa "grReads" (ELam ((PVar "entry")) (EBlock (DoLet false false (PVar "home") (EApp (EVar "dirOf") (EVar "entry"))) (DoLet false false (PVar "key") (EApp (EVar "homeKey") (EVar "home"))) (DoExpr (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "isEntry") (EBinOp "==" (EVar "path") (EVar "entry"))) (DoExpr (EApp (EApp (EApp (EVar "rememberedIn") (EVar "readsOf")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EIf (EVar "isEntry") (ELit (LString "1")) (ELit (LString "0"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "")))) (ELam ((PLit LUnit)) (EApp (EApp (EVar "reads") (EIf (EVar "isEntry") (EBinOp "::" (EVar "home") (EVar "shared")) (EBinOp "++" (EVar "shared") (EListLit (EVar "home"))))) (EVar "path"))))))))))) (fa "grIsHome" (ELam ((PVar "home")) (EBinOp "/=" (EApp (EVar "homeKey") (EVar "home")) (ELit (LString ""))))) (fa "grWeight" (ELam ((PVar "paths")) (EApp (EMethodRef "length") (EApp (EApp (EVar "closure") (EApp (EVar "importedBy") (EVar "modules"))) (EBinOp "++" (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "path")) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "moduleOf")))) (EVar "paths")) (EListLit (ELit (LString "core")))))))))))))
(DTypeSig false "importedBy" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "importedBy" ((PVar "table") (PVar "x")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "x")) (EVar "table"))))
(DTypeSig true "firstSegment" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstSegment" ((PVar "spelling")) (EApp (EApp (EVar "optionOr") (EVar "spelling")) (EApp (EVar "head") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "spelling")))))
(DTypeSig true "packageReaders" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "packageReaders" ((PVar "snap") (PVar "packages")) (EBlock (DoLet false false (PVar "wanted") (EApp (EVar "setOf") (EVar "packages"))) (DoLet false true (PVar "readsOne") (ELam ((PVar "path")) (EApp (EApp (EDictApp "any") (EApp (EDictApp "any") (ELam ((PVar "m")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EApp (EVar "firstSegment") (EVar "m"))) (EVar "wanted")))))) (EApp (EApp (EVar "writtenImports") (EVar "snap")) (EVar "path"))))) (DoExpr (EApp (EApp (EMethodRef "filter") (EVar "readsOne")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scPath"))) (EApp (EVar "projectSources") (EVar "snap")))))))
(DTypeSig true "reachingPackages" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "reachingPackages" ((PVar "root") (PVar "changed")) (EBlock (DoLet false false (PVar "manifests") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "depsOf") (ELam ((PVar "real")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "manifests")) (arm (PCon "Some" (PVar "deps")) () (EVar "deps")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "deps") (EApp (EApp (EMethodRef "map") (ELam ((PVar "dep")) (EApp (EVar "canonicalOrSelf") (EApp (EVar "snd") (EVar "dep"))))) (EApp (EVar "readDeps") (EVar "real")))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (EVar "deps")) (EVar "manifests"))) (DoExpr (EVar "deps"))))))) (DoLet false true (PVar "reaches") (ELam ((PVar "start")) (EBlock (DoLet false false (PVar "met") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "go") (ELam ((PVar "real")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "met"))) (EVar "False") (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ELit LUnit)) (EVar "met"))) (DoExpr (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "changed"))) (EApp (EApp (EDictApp "any") (EVar "go")) (EApp (EVar "depsOf") (EVar "real"))))))))) (DoExpr (EApp (EVar "go") (EVar "start")))))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "dep")) (EApp (EVar "reaches") (EApp (EVar "canonicalOrSelf") (EApp (EVar "snd") (EVar "dep")))))) (EApp (EVar "readDeps") (EVar "root")))))))
(DTypeSig false "fileOfImport" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "fileOfImport" ((PVar "dir") (PVar "spelling")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "."))) (ELit (LString "/"))) (EVar "spelling")))) (ELit (LString ".mdk"))))
(DTypeSig true "remembered" (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyVar "a"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyVar "a")))))
(DFunDef false "remembered" ((PVar "f")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (ELam ((PVar "x")) (EApp (EApp (EApp (EVar "rememberedIn") (EVar "table")) (EVar "x")) (ELam ((PLit LUnit)) (EApp (EVar "f") (EVar "x"))))))))
(DTypeSig false "rememberedIn" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyVar "a")) (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyEffect () (Some "e") (TyVar "a"))))))
(DFunDef false "rememberedIn" ((PVar "table") (PVar "key") (PVar "make")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "key")) (EVar "table")) (arm (PCon "Some" (PVar "held")) () (EVar "held")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "value") (EApp (EVar "make") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "key")) (EVar "value")) (EVar "table"))) (DoExpr (EVar "value"))))))
(DTypeSig false "subjectOf" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "subjectOf" ((PVar "exists") (PVar "path")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "path")) (EBlock (DoLet false false (PVar "subject") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "path")) (ELit (LInt 9)))) (EVar "path")))) (ELit (LString ".mdk")))) (DoExpr (EIf (EApp (EVar "exists") (EVar "subject")) (EApp (EVar "Some") (EVar "subject")) (EVar "None")))) (EVar "None")))
(DTypeSig false "closure" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "closure" ((PVar "next") (PVar "starts")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "order") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "visit") (EVar "next")) (EVar "seen")) (EVar "order")) (EVar "starts"))) (DoExpr (EApp (EVar "reverse") (EUnOp "!" (EVar "order"))))))
(DTypeSig false "visit" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "visit" ((PVar "next") (PVar "seen") (PVar "order")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "x") (PVar "rest"))) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "x")) (EVar "seen"))) (EApp (EVar "go") (EVar "rest")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "x")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "order"))))) (DoExpr (EApp (EVar "go") (EBinOp "++" (EApp (EVar "next") (EVar "x")) (EVar "rest"))))))))) (EVar "go")))
(DTypeSig false "loadedBy" (TyFun (TyCon "Graph") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "loadedBy" ((PVar "graph") (PVar "entry")) (EApp (EApp (EVar "closure") (EApp (EFieldAccess (EVar "graph") "grReads") (EVar "entry"))) (EListLit (EVar "entry"))))
(DData Private "Scope" () ((variant "Scope" (ConNamed (field "scEntries" (TyApp (TyCon "List") (TyCon "String"))) (field "scNeeded" (TyCon "Int")) (field "scLeft" (TyCon "Int")) (field "scLater" (TyApp (TyCon "List") (TyCon "String"))) (field "scReached" (TyApp (TyCon "List") (TyCon "String"))) (field "scUnreached" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "entriesIn" (TyFun (TyCon "Graph") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Entry"))))))
(DFunDef false "entriesIn" ((PVar "graph") (PVar "isProgram") (PVar "changed")) (EBlock (DoLet false false (PVar "mayDepend") (EApp (EApp (EVar "closure") (EApp (EVar "importedBy") (EFieldAccess (EVar "graph") "grImporters"))) (EVar "changed"))) (DoLet false false (PVar "among") (EApp (EVar "setOf") (EVar "mayDepend"))) (DoLet false true (PVar "isTop") (ELam ((PVar "path")) (EBinOp "||" (EApp (EVar "isProgram") (EVar "path")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "p")) (EBinOp "&&" (EBinOp "/=" (EVar "p") (EVar "path")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "among")))))) (EApp (EApp (EVar "importedBy") (EFieldAccess (EVar "graph") "grImporters")) (EVar "path"))))))) (DoLet false false (PVar "own") (EApp (EVar "remembered") (ELam ((PVar "path")) (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EVar "loadedBy") (EVar "graph")) (EVar "path")))))) (DoLet false false (PVar "entryOf") (EApp (EApp (EApp (EApp (EVar "entryFor") (EVar "graph")) (EVar "isProgram")) (EVar "own")) (EVar "changed"))) (DoLet false false (PVar "tops") (EApp (EApp (EMethodRef "filterMap") (EVar "entryOf")) (EApp (EApp (EMethodRef "filter") (EVar "isTop")) (EVar "mayDepend")))) (DoLet false false (PVar "settled") (EApp (EVar "setOf") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enAlike"))) (EVar "tops")))) (DoLet false false (PVar "others") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "path")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "settled"))) (EVar "None") (EBlock (DoLet false false (PVar "found") (EApp (EVar "entryOf") (EVar "path"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EVar "settled")))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enAlike"))) (EApp (EMethodRef "toList") (EVar "found"))))) (DoExpr (EVar "found")))))) (EApp (EVar "reverse") (EVar "mayDepend")))) (DoExpr (EBinOp "++" (EVar "tops") (EVar "others")))))
(DTypeSig false "scopeAmong" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Scope")))))))
(DFunDef false "scopeAmong" ((PVar "limit") (PVar "changed") (PVar "entries") (PVar "members") (PVar "programs")) (EBlock (DoLet false false (PVar "taken") (EApp (EVar "setOf") (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enPath"))) (EVar "members")))) (DoLet false false (PVar "isProgram") (EApp (EVar "setOf") (EVar "programs"))) (DoLet false false (PVar "asked") (EApp (EVar "setOf") (EVar "changed"))) (DoLet false false (PVar "state") (ERecordCreate "Chosen" ((fa "chLeft" (EApp (EVar "Ref") (EVar "limit"))) (fa "chDone" (EApp (EVar "hmNew") (ELit LUnit))) (fa "chSettled" (EApp (EVar "hmNew") (ELit LUnit))) (fa "chTaken" (EApp (EVar "hmNew") (ELit LUnit))) (fa "chEntries" (EApp (EVar "Ref") (EListLit)))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "e")) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EFieldAccess (EVar "state") "chDone")))) (EFieldAccess (EVar "e") "enCovers"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EFieldAccess (EVar "state") "chSettled")))) (EFieldAccess (EVar "e") "enAlike")))))) (EVar "members"))) (DoLet false false (PTuple (PVar "own") (PVar "later")) (EApp (EApp (EVar "partition") (ELam ((PVar "e")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "e") "enPath")) (EVar "asked"))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "e")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "e") "enPath")) (EVar "isProgram"))))) (EVar "members")))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "choose") (EVar "state"))) (EVar "own"))) (DoLet false false (PVar "rest") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "e")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "e") "enPath")) (EVar "taken"))))) (EVar "entries"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "choose") (EVar "state"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "e")) (EBinOp "&&" (EFieldAccess (EVar "e") "enProgram") (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "e") "enPath")) (EVar "asked")))))) (EVar "rest")))) (DoExpr (EApp (EApp (EApp (EVar "coverChanged") (EVar "state")) (EVar "rest")) (EVar "changed"))) (DoLet false false (PVar "needed") (EApp (EMethodRef "length") (EUnOp "!" (EFieldAccess (EVar "state") "chEntries")))) (DoLet false false (PVar "byReach") (EApp (EVar "sortOn") (ELam ((PVar "e")) (ETuple (EBinOp "-" (ELit (LInt 0)) (EApp (EMethodRef "length") (EFieldAccess (EVar "e") "enCovers"))) (EFieldAccess (EVar "e") "enPath"))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "e")) (EIf (EBinOp "<=" (EFieldAccess (EVar "e") "enWeight") (EUnOp "!" (EFieldAccess (EVar "state") "chLeft"))) (EApp (EApp (EVar "choose") (EVar "state")) (EVar "e")) (ELit LUnit)))) (EApp (EVar "byReach") (EVar "later")))) (DoLet false false (PVar "ranked") (EApp (EVar "byReach") (EVar "rest"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "coverWithin") (EVar "state"))) (EVar "ranked"))) (DoLet false false (PVar "chosen") (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "state") "chEntries")))) (DoLet false false (PVar "isChosen") (EApp (EVar "setOf") (EVar "chosen"))) (DoLet false false (PVar "reached") (EApp (EVar "H.keys") (EFieldAccess (EVar "state") "chDone"))) (DoLet false false (PVar "left") (EApp (EApp (EMethodRef "filter") (EApp (EVar "brings") (EVar "state"))) (EVar "rest"))) (DoLet false true (PVar "isLeft") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "p")) (EFieldAccess (EVar "state") "chDone"))))) (DoLet false false (PVar "unreached") (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enPath"))) (EVar "left")) (EApp (EApp (EMethodRef "filter") (EVar "isLeft")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enCovers"))) (EVar "rest"))))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "chLeft")) (EApp (EDictApp "sum") (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enWeight"))) (EVar "rest"))))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "coverWithin") (EVar "state"))) (EVar "ranked"))) (DoExpr (ERecordCreate "Scope" ((fa "scEntries" (EVar "chosen")) (fa "scNeeded" (EVar "needed")) (fa "scLeft" (EBinOp "-" (EApp (EMethodRef "length") (EUnOp "!" (EFieldAccess (EVar "state") "chEntries"))) (EApp (EMethodRef "length") (EVar "chosen")))) (fa "scLater" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "isChosen"))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enPath"))) (EVar "later")))) (fa "scReached" (EVar "reached")) (fa "scUnreached" (EVar "unreached")))))))
(DTypeSig false "entryFor" (TyFun (TyCon "Graph") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Entry"))))))))
(DFunDef false "entryFor" ((PVar "graph") (PVar "isProgram") (PVar "own") (PVar "changed") (PVar "path")) (EBlock (DoLet false false (PVar "read") (EApp (EApp (EVar "loadedBy") (EVar "graph")) (EVar "path"))) (DoLet false false (PVar "held") (EApp (EVar "setOf") (EVar "read"))) (DoLet false false (PVar "importers") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "file")) (EApp (EApp (EDictApp "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (EBinOp "::" (EVar "file") (EApp (EApp (EVar "importedBy") (EVar "importers")) (EVar "p")))) (EVar "importers")))) (EApp (EApp (EFieldAccess (EVar "graph") "grReads") (EVar "path")) (EVar "file"))))) (EVar "read"))) (DoLet false true (PVar "isAlike") (ELam ((PVar "p")) (EBinOp "||" (EApp (EVar "not") (EBinOp "||" (EApp (EFieldAccess (EVar "graph") "grIsHome") (EApp (EVar "dirOf") (EVar "p"))) (EApp (EFieldAccess (EVar "graph") "grIsHome") (EApp (EVar "dirOf") (EVar "path"))))) (EApp (EApp (EDictApp "all") (ELam ((PVar "file")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "file")) (EVar "held"))))) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EApp (EVar "own") (EVar "p"))))))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "p")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "held"))))) (EVar "changed")) (arm (PList) () (EVar "None")) (arm (PVar "hit") () (EBlock (DoLet false false (PVar "leading") (EApp (EApp (EVar "closure") (EApp (EVar "importedBy") (EVar "importers"))) (EVar "hit"))) (DoExpr (EApp (EVar "Some") (ERecordCreate "Entry" ((fa "enPath" (EVar "path")) (fa "enCovers" (EVar "leading")) (fa "enAlike" (EApp (EApp (EMethodRef "filter") (EVar "isAlike")) (EVar "leading"))) (fa "enWeight" (EApp (EFieldAccess (EVar "graph") "grWeight") (EListLit (EVar "path")))) (fa "enProgram" (EApp (EVar "isProgram") (EVar "path")))))))))))))
(DData Private "Entry" () ((variant "Entry" (ConNamed (field "enPath" (TyCon "String")) (field "enCovers" (TyApp (TyCon "List") (TyCon "String"))) (field "enAlike" (TyApp (TyCon "List") (TyCon "String"))) (field "enWeight" (TyCon "Int")) (field "enProgram" (TyCon "Bool"))))) ())
(DTypeSig true "declaresMain" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "declaresMain" ((PVar "text")) (EBinOp "&&" (EApp (EApp (EVar "hasText") (ELit (LString "main"))) (EVar "text")) (EMatch (EApp (EVar "parseLocatedResult") (EVar "text")) (arm (PCon "Ok" (PVar "decls")) () (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "main"))))) (EApp (EApp (EVar "declaredNames") (EVar "NsValue")) (EVar "decls")))) (arm (PCon "Err" PWild) () (EVar "False")))))
(DData Private "Chosen" () ((variant "Chosen" (ConNamed (field "chLeft" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "chDone" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "chSettled" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "chTaken" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "chEntries" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DTypeSig false "choose" (TyFun (TyCon "Chosen") (TyFun (TyCon "Entry") (TyCon "Unit"))))
(DFunDef false "choose" ((PVar "state") (PVar "e")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "e") "enPath")) (ELit LUnit)) (EFieldAccess (EVar "state") "chTaken"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "chEntries")) (EBinOp "::" (EFieldAccess (EVar "e") "enPath") (EUnOp "!" (EFieldAccess (EVar "state") "chEntries"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "chLeft")) (EBinOp "-" (EUnOp "!" (EFieldAccess (EVar "state") "chLeft")) (EFieldAccess (EVar "e") "enWeight")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EFieldAccess (EVar "state") "chDone")))) (EFieldAccess (EVar "e") "enCovers"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EFieldAccess (EVar "state") "chSettled")))) (EFieldAccess (EVar "e") "enAlike")))))
(DTypeSig false "coverChanged" (TyFun (TyCon "Chosen") (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "coverChanged" ((PVar "state") (PVar "entries") (PVar "changed")) (ELetGroup ((lgb "go" (clause (PWild) (EBlock (DoLet false false (PVar "left") (EApp (EVar "setOf") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "p")) (EFieldAccess (EVar "state") "chDone"))))) (EVar "changed")))) (DoExpr (EMatch (EApp (EApp (EVar "sortOn") (EVar "fst")) (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "rankOf") (ELam ((PVar "p")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "left")))))) (EVar "entries"))) (arm (PList) () (ELit LUnit)) (arm (PCons (PTuple PWild (PVar "e")) PWild) () (EBlock (DoExpr (EApp (EApp (EVar "choose") (EVar "state")) (EVar "e"))) (DoExpr (EApp (EVar "go") (ELit LUnit))))))))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig false "rankOf" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "Entry") (TyApp (TyCon "Option") (TyTuple (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "String")) (TyCon "Entry"))))))
(DFunDef false "rankOf" ((PVar "isLeft") (PVar "e")) (EBlock (DoLet false false (PVar "reached") (EApp (EApp (EDictApp "count") (EVar "isLeft")) (EFieldAccess (EVar "e") "enCovers"))) (DoLet false false (PVar "plain") (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "subjectOf") (EVar "isLeft")) (EFieldAccess (EVar "e") "enPath"))) (ELit (LInt 1)) (ELit (LInt 0)))) (DoExpr (EIf (EBinOp "==" (EVar "reached") (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (ETuple (ETuple (EBinOp "-" (ELit (LInt 0)) (EVar "reached")) (EVar "plain") (EFieldAccess (EVar "e") "enWeight") (EFieldAccess (EVar "e") "enPath")) (EVar "e")))))))
(DTypeSig false "brings" (TyFun (TyCon "Chosen") (TyFun (TyCon "Entry") (TyCon "Bool"))))
(DFunDef false "brings" ((PVar "state") (PVar "e")) (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "e") "enPath")) (EFieldAccess (EVar "state") "chTaken"))) (EBinOp "||" (EFieldAccess (EVar "e") "enProgram") (EApp (EApp (EDictApp "any") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "p")) (EFieldAccess (EVar "state") "chSettled"))))) (EFieldAccess (EVar "e") "enAlike")))))
(DTypeSig false "coverWithin" (TyFun (TyCon "Chosen") (TyFun (TyCon "Entry") (TyCon "Unit"))))
(DFunDef false "coverWithin" ((PVar "state") (PVar "e")) (EIf (EBinOp "&&" (EApp (EApp (EVar "brings") (EVar "state")) (EVar "e")) (EBinOp "<=" (EFieldAccess (EVar "e") "enWeight") (EUnOp "!" (EFieldAccess (EVar "state") "chLeft")))) (EApp (EApp (EVar "choose") (EVar "state")) (EVar "e")) (ELit LUnit)))
(DTypeSig true "setOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "setOf" ((PVar "xs")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "x")) (EApp (EApp (EApp (EVar "hmSet") (EVar "x")) (ELit LUnit)) (EVar "table")))) (EVar "xs"))) (DoExpr (EVar "table"))))
(DData Private "Joint" () ((variant "Joint" (ConNamed (field "jnPath" (TyCon "String")) (field "jnText" (TyCon "String")) (field "jnMembers" (TyApp (TyCon "List") (TyCon "Entry")))))) ())
(DTypeSig false "jointFile" (TyCon "String"))
(DFunDef false "jointFile" () (ELit (LString "medaka_joint_check_test.mdk")))
(DTypeSig false "jointOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Graph") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyApp (TyCon "Option") (TyCon "Joint")))))))
(DFunDef false "jointOf" ((PVar "snap") (PVar "graph") (PVar "limit") (PVar "entries")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "snapshotRoot") (EVar "snap"))) (DoLet false false (PVar "path") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "jointFile"))) (ELit (LString "")))) (DoLet false true (PVar "isAlike") (ELam ((PVar "e")) (EApp (EApp (EDictApp "all") (ELam ((PVar "file")) (EBinOp "==" (EApp (EApp (EFieldAccess (EVar "graph") "grReads") (EFieldAccess (EVar "e") "enPath")) (EVar "file")) (EApp (EApp (EFieldAccess (EVar "graph") "grReads") (EVar "path")) (EVar "file"))))) (EApp (EApp (EVar "loadedBy") (EVar "graph")) (EFieldAccess (EVar "e") "enPath"))))) (DoLet false false (PVar "members") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "e")) (EMatch (EApp (EApp (EVar "spellingOf") (EVar "root")) (EFieldAccess (EVar "e") "enPath")) (arm (PCon "Some" (PVar "spelling")) ((GBool (EApp (EVar "isAlike") (EVar "e")))) (EApp (EVar "Some") (ETuple (EVar "e") (EVar "spelling")))) (arm PWild () (EVar "None"))))) (EVar "entries"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "<" (EApp (EMethodRef "length") (EVar "members")) (ELit (LInt 2))) (EApp (EVar "isSome") (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path")))) (EBinOp ">" (EApp (EApp (EVar "loadedTogether") (EVar "graph")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "members"))) (EVar "limit"))) (EVar "None") (EApp (EVar "Some") (ERecordCreate "Joint" ((fa "jnPath" (EVar "path")) (fa "jnText" (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "i") (PTuple PWild (PVar "spelling")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "spelling"))) (ELit (LString " as J"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "\n"))))) (EApp (EVar "indexed") (EVar "members"))))) (fa "jnMembers" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "members"))))))))))
(DTypeSig false "spellingOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "spellingOf" ((PVar "root") (PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/")))) (EVar "path"))) (ELam ((PVar "below")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripSuffix") (ELit (LString ".mdk"))) (EVar "below"))) (ELam ((PVar "name")) (ELet false (PVar "segments") (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "name")) (EIf (EApp (EApp (EDictApp "all") (EVar "isSegment")) (EVar "segments")) (EApp (EVar "Some") (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EVar "segments"))) (EVar "None"))))))))
(DTypeSig false "isSegment" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isSegment" ((PVar "segment")) (EMatch (EApp (EVar "chars") (EVar "segment")) (arm (PCons (PVar "first") (PVar "rest")) () (EBinOp "&&" (EApp (EVar "isLower") (EVar "first")) (EApp (EApp (EDictApp "all") (ELam ((PVar "c")) (EBinOp "||" (EBinOp "||" (EApp (EVar "isLower") (EVar "c")) (EApp (EVar "isDigit") (EVar "c"))) (EBinOp "==" (EVar "c") (ELit (LChar "_")))))) (EVar "rest")))) (arm (PList) () (EVar "False"))))
(DTypeSig false "jointKey" (TyFun (TyCon "Joint") (TyCon "String")))
(DFunDef false "jointKey" ((PVar "joint")) (EBinOp "++" (EBinOp "++" (ELit (LString "joint\t")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enPath"))) (EFieldAccess (EVar "joint") "jnMembers"))))) (ELit (LString ""))))
(DTypeSig false "checkJoint" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "Joint") (TyEffect ("IO") None (TyCon "Checked"))))))))
(DFunDef false "checkJoint" ((PVar "toolchain") (PVar "snap") (PVar "parses") (PVar "textAt") (PVar "joint")) (EBlock (DoLet false false (PVar "checked") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkEntry") (EVar "toolchain")) (EVar "snap")) (EVar "parses")) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "joint") "jnPath") (EFieldAccess (EVar "joint") "jnText")))) (EVar "textAt")) (EFieldAccess (EVar "joint") "jnPath"))) (DoLet false false (PVar "own") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "path") PWild)) (EBinOp "/=" (EVar "path") (EFieldAccess (EVar "joint") "jnPath")))) (EFieldAccess (EVar "checked") "ckFound"))) (DoLet false false (PVar "read") (EApp (EVar "setOf") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "own")))) (DoLet false false (PVar "ofGraph") (EApp (EApp (EDictApp "any") (ELam ((PTuple (PVar "path") (PVar "ds"))) (EApp (EApp (EDictApp "any") (ELam ((PVar "d")) (EBinOp "||" (EBinOp "&&" (EBinOp "==" (EVar "path") (EFieldAccess (EVar "joint") "jnPath")) (EApp (EVar "diagIsError") (EVar "d"))) (EApp (EVar "isGraphVerdict") (EVar "d"))))) (EVar "ds")))) (EFieldAccess (EVar "checked") "ckFound"))) (DoExpr (ERecordUpdate (EVar "checked") ((fa "ckLoaded" (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "checked") "ckLoaded") (EApp (EVar "not") (EVar "ofGraph"))) (EApp (EApp (EDictApp "all") (ELam ((PVar "e")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "e") "enPath")) (EVar "read"))))) (EFieldAccess (EVar "joint") "jnMembers")))) (fa "ckFound" (EVar "own")))))))
(DTypeSig false "graphVerdicts" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "graphVerdicts" () (EListLit (ELit (LString "T-CONFLICTING-IMPL")) (ELit (LString "T-FFI-SYMBOL-SIGNATURE"))))
(DTypeSig false "isGraphVerdict" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isGraphVerdict" ((PAs "d" (PCon "Diag" PWild (PVar "code") PWild PWild PWild PWild PWild))) (EBinOp "&&" (EApp (EVar "diagIsError") (EVar "d")) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "diagIdText") (EVar "code"))))) (EVar "graphVerdicts"))))
(DTypeSig false "jointChecked" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Graph") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyFun (TyCon "Joint") (TyEffect ("IO") None (TyCon "Checked"))) (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "Joint") (TyCon "Checked")))))))))))
(DFunDef false "jointChecked" ((PVar "snap") (PVar "graph") (PVar "limit") (PVar "profile") (PVar "check") (PVar "entries")) (ELetGroup ((lgb "go" (clause ((PVar "left") (PVar "among")) (EMatch (EApp (EApp (EApp (EApp (EVar "jointOf") (EVar "snap")) (EVar "graph")) (EVar "limit")) (EVar "among")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PVar "joint")) () (EBlock (DoLet false false (PVar "found") (EApp (EVar "check") (EVar "joint"))) (DoExpr (EIf (EFieldAccess (EVar "found") "ckLoaded") (EApp (EVar "Some") (ETuple (EVar "joint") (EVar "found"))) (EBlock (DoLet false true (PVar "withAny") (ELam ((PVar "isBad")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "ds"))) (EApp (EApp (EDictApp "any") (EVar "isBad")) (EVar "ds")))) (EFieldAccess (EVar "found") "ckFound"))))) (DoLet false false (PVar "ofGraph") (EApp (EVar "withAny") (EVar "isGraphVerdict"))) (DoLet false false (PVar "broken") (EApp (EVar "setOf") (EIf (EApp (EMethodRef "isEmpty") (EVar "ofGraph")) (EApp (EVar "withAny") (EVar "diagIsError")) (EVar "ofGraph")))) (DoLet false true (PVar "reads") (ELam ((PVar "e")) (EApp (EApp (EDictApp "any") (ELam ((PVar "p")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "broken"))))) (EApp (EApp (EVar "loadedBy") (EVar "graph")) (EFieldAccess (EVar "e") "enPath"))))) (DoLet false false (PTuple (PVar "readers") (PVar "spared")) (EApp (EApp (EVar "partition") (EVar "reads")) (EFieldAccess (EVar "joint") "jnMembers"))) (DoLet false false (PVar "next") (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "ofGraph"))) (EBinOp ">" (EApp (EMethodRef "length") (EVar "readers")) (EApp (EMethodRef "length") (EVar "spared")))) (EVar "readers") (EVar "spared"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "left") (ELit (LInt 0))) (EBinOp "==" (EApp (EMethodRef "length") (EVar "next")) (EApp (EMethodRef "length") (EFieldAccess (EVar "joint") "jnMembers")))) (EVar "None") (EApp (EApp (EVar "go") (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EVar "next"))))))))))))) (EMatch (EVar "profile") (arm (PCon "Some" PWild) () (EVar "None")) (arm (PCon "None") () (EApp (EApp (EVar "go") (EVar "jointRetries")) (EVar "entries"))))))
(DTypeSig false "loadedTogether" (TyFun (TyCon "Graph") (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyCon "Int"))))
(DFunDef false "loadedTogether" (PWild (PList)) (ELit (LInt 0)))
(DFunDef false "loadedTogether" ((PVar "graph") (PVar "members")) (EApp (EFieldAccess (EVar "graph") "grWeight") (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enPath"))) (EVar "members"))))
(DTypeSig false "jointRetries" (TyCon "Int"))
(DFunDef false "jointRetries" () (ELit (LInt 2)))
(DTypeSig false "ownChecks" (TyFun (TyCon "Joint") (TyFun (TyApp (TyCon "List") (TyCon "Checked")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ownChecks" ((PVar "joint") (PVar "found")) (EBlock (DoLet false false (PVar "given") (EApp (EVar "setOf") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "ckValueMains"))) (EVar "found")))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "given"))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enPath"))) (EFieldAccess (EVar "joint") "jnMembers"))))))
(DData Private "Side" () ((variant "Side" (ConNamed (field "sdFindings" (TyApp (TyCon "List") (TyCon "Finding"))) (field "sdRead" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "sdUntyped" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "sdWaiting" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "checkChange" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyEffect ("IO") None (TyCon "ChangeCheck"))))))))
(DFunDef false "checkChange" () (EApp (EVar "checkChangeWith") (EVar "False")))
(DTypeSig true "checkAfterFirst" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyEffect ("IO") None (TyCon "ChangeCheck"))))))))
(DFunDef false "checkAfterFirst" () (EApp (EVar "checkChangeWith") (EVar "True")))
(DTypeSig false "checkChangeWith" (TyFun (TyCon "Bool") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyEffect ("IO") None (TyCon "ChangeCheck")))))))))
(DFunDef false "checkChangeWith" ((PVar "afterFirst") (PVar "toolchain") (PVar "snap") (PVar "limit") (PVar "move") (PVar "edits")) (EBlock (DoLet false false (PVar "changed") (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "fePath"))) (EVar "edits"))) (DoLet false false (PVar "graph") (EApp (EApp (EVar "graphOf") (EFieldAccess (EVar "toolchain") "pnStdlibDir")) (EVar "snap"))) (DoLet false false (PVar "profile") (EApp (EApp (EVar "projectProfile") (EVar "toolchain")) (EApp (EVar "snapshotRoot") (EVar "snap")))) (DoLet false false (PVar "texts") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "e")) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "e") "fePath")) (EFieldAccess (EVar "e") "feAfter")) (EVar "texts")))) (EVar "edits"))) (DoLet false true (PVar "textAfter") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "texts")) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "Some") (EVar "text"))) (arm (PCon "None") () (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path")))))) (DoLet false false (PVar "parses") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "check") (EApp (EApp (EApp (EApp (EVar "checkEntry") (EVar "toolchain")) (EVar "snap")) (EVar "parses")) (EVar "None"))) (DoLet false true (PVar "keyOf") (ELam ((PVar "what")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EVar "profile")))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString ""))))) (DoLet false false (PVar "entries") (EApp (EApp (EApp (EVar "entriesIn") (EVar "graph")) (EApp (EVar "remembered") (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (EVar "declaresMain")) (EApp (EVar "textAfter") (EVar "path")))))) (EVar "changed"))) (DoLet false false (PVar "loadsAfter") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "once") (ELam ((PVar "key")) (ELam ((PVar "load")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "key")) (EVar "loadsAfter")) (arm (PCon "Some" (PVar "found")) () (EVar "found")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "found") (EApp (EVar "load") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "key")) (EVar "found")) (EVar "loadsAfter"))) (DoExpr (EVar "found")))))))) (DoLet false true (PVar "jointAfter") (ELam ((PVar "joint")) (EApp (EApp (EVar "once") (EApp (EVar "jointKey") (EVar "joint"))) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EVar "checkJoint") (EVar "toolchain")) (EVar "snap")) (EVar "parses")) (EVar "textAfter")) (EVar "joint")))))) (DoLet false true (PVar "entryAfter") (ELam ((PVar "entry")) (EApp (EApp (EVar "once") (EBinOp "++" (EBinOp "++" (ELit (LString "entry\t")) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString "")))) (ELam ((PLit LUnit)) (EApp (EApp (EVar "check") (EVar "textAfter")) (EVar "entry")))))) (DoLet false false (PVar "alone") (EIf (EVar "afterFirst") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "afterAlone") (EVar "snap")) (EVar "graph")) (EVar "limit")) (EVar "profile")) (EVar "changed")) (EVar "entries")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "jointChecked") (EVar "snap")) (EVar "graph")) (EVar "limit")) (EVar "profile")) (EVar "jointAfter")) (EVar "entries"))) (EVar "entryAfter")) (EVar "None"))) (DoExpr (EMatch (EVar "alone") (arm (PCon "Some" (PVar "clean")) () (EVar "clean")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "jointBefore") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "jointChecked") (EVar "snap")) (EVar "graph")) (EVar "limit")) (EVar "profile")) (ELam ((PVar "joint")) (EApp (EApp (EApp (EVar "checkedOnce") (EVar "snap")) (EApp (EVar "keyOf") (EApp (EVar "jointKey") (EVar "joint")))) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EVar "checkJoint") (EVar "toolchain")) (EVar "snap")) (EVar "parses")) (EApp (EVar "sourceText") (EVar "snap"))) (EVar "joint")))))) (EVar "entries"))) (DoLet false false (PVar "together") (EApp (EApp (EMethodRef "andThen") (EVar "jointBefore")) (ELam ((PTuple (PVar "joint") (PVar "found"))) (EBlock (DoLet false false (PVar "foundAfter") (EApp (EVar "jointAfter") (EVar "joint"))) (DoExpr (EIf (EFieldAccess (EVar "foundAfter") "ckLoaded") (EApp (EVar "Some") (ETuple (EVar "joint") (EVar "found") (EVar "foundAfter"))) (EVar "None"))))))) (DoLet false false (PTuple (PVar "members") (PVar "programs")) (EMatch (EVar "together") (arm (PCon "Some" (PTuple (PVar "joint") (PVar "found") (PVar "foundAfter"))) () (ETuple (EFieldAccess (EVar "joint") "jnMembers") (EApp (EApp (EVar "ownChecks") (EVar "joint")) (EListLit (EVar "found") (EVar "foundAfter"))))) (arm (PCon "None") () (ETuple (EListLit) (EListLit))))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EApp (EApp (EVar "scopeAmong") (EBinOp "-" (EVar "limit") (EApp (EApp (EVar "loadedTogether") (EVar "graph")) (EVar "members")))) (EVar "changed")) (EVar "entries")) (EVar "members")) (EVar "programs"))) (DoLet false false (PVar "loads") (EBinOp "++" (EApp (EMethodRef "toList") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "j") PWild PWild)) (EFieldAccess (EVar "j") "jnPath"))) (EVar "together"))) (EFieldAccess (EVar "scope") "scEntries"))) (DoLet false false (PVar "before") (EApp (EApp (EApp (EVar "sideOf") (EVar "graph")) (EVar "loads")) (ELam ((PVar "entry")) (EMatch (EVar "together") (arm (PCon "Some" (PTuple (PVar "j") (PVar "found") PWild)) ((GBool (EBinOp "==" (EFieldAccess (EVar "j") "jnPath") (EVar "entry")))) (EApp (EVar "Some") (EVar "found"))) (arm PWild () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "checkedOnce") (EVar "snap")) (EApp (EVar "keyOf") (EVar "entry"))) (ELam ((PLit LUnit)) (EApp (EApp (EVar "check") (EApp (EVar "sourceText") (EVar "snap"))) (EVar "entry")))))))))) (DoLet false false (PVar "after") (EApp (EApp (EApp (EVar "sideOf") (EVar "graph")) (EVar "loads")) (ELam ((PVar "entry")) (EMatch (EVar "together") (arm (PCon "Some" (PTuple (PVar "j") PWild (PVar "found"))) ((GBool (EBinOp "==" (EFieldAccess (EVar "j") "jnPath") (EVar "entry")))) (EApp (EVar "Some") (EVar "found"))) (arm PWild () (EApp (EVar "Some") (EApp (EVar "entryAfter") (EVar "entry")))))))) (DoLet false false (PVar "found") (EApp (EApp (EApp (EVar "deltaOf") (EVar "move")) (EFieldAccess (EVar "before") "sdFindings")) (EFieldAccess (EVar "after") "sdFindings"))) (DoLet false true (PVar "isUnknown") (ELam ((PVar "f")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "f") "fdFile")) (EFieldAccess (EVar "after") "sdUntyped"))))) (DoLet false false (PVar "read") (EApp (EApp (EMethodRef "filter") (EApp (EVar "isProjectFile") (EVar "snap"))) (EApp (EVar "H.keys") (EFieldAccess (EVar "before") "sdRead")))) (DoLet false true (PVar "isMissing") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "table")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "table"))))) (EListLit (EFieldAccess (EVar "before") "sdRead") (EFieldAccess (EVar "before") "sdUntyped") (EFieldAccess (EVar "after") "sdRead") (EFieldAccess (EVar "after") "sdUntyped")))))) (DoExpr (ERecordCreate "ChangeCheck" ((fa "ccDelta" (ERecordUpdate (EVar "found") ((fa "dlGone" (EApp (EApp (EMethodRef "filter") (EBinOp "<<" (EVar "not") (EVar "isUnknown"))) (EFieldAccess (EVar "found") "dlGone")))))) (fa "ccUnknown" (EApp (EApp (EMethodRef "filter") (EVar "isUnknown")) (EFieldAccess (EVar "found") "dlGone"))) (fa "ccEntries" (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enPath"))) (EVar "members")) (EFieldAccess (EVar "scope") "scEntries"))) (fa "ccJoint" (EApp (EMethodRef "length") (EVar "members"))) (fa "ccAsModules" (EFieldAccess (EVar "scope") "scLater")) (fa "ccChecked" (EApp (EVar "sort") (EVar "read"))) (fa "ccUnchecked" (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EFieldAccess (EVar "scope") "scUnreached") (EApp (EApp (EMethodRef "filter") (EVar "isMissing")) (EFieldAccess (EVar "scope") "scReached")))))) (fa "ccUntypedBefore" (EApp (EVar "sort") (EApp (EVar "H.keys") (EFieldAccess (EVar "before") "sdUntyped")))) (fa "ccUntypedAfter" (EApp (EVar "sort") (EApp (EVar "H.keys") (EFieldAccess (EVar "after") "sdUntyped")))) (fa "ccProfile" (EVar "profile")) (fa "ccCompared" (EVar "True")))))))))))
(DTypeSig false "afterAlone" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Graph") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Joint") (TyCon "Checked"))) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Checked"))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "ChangeCheck"))))))))))))
(DFunDef false "afterAlone" ((PVar "snap") (PVar "graph") (PVar "limit") (PVar "profile") (PVar "changed") (PVar "entries") (PVar "joint") (PVar "entryAfter")) (EBlock (DoLet false false (PTuple (PVar "members") (PVar "programs")) (EMatch (EVar "joint") (arm (PCon "Some" (PTuple (PVar "j") (PVar "found"))) () (ETuple (EFieldAccess (EVar "j") "jnMembers") (EApp (EApp (EVar "ownChecks") (EVar "j")) (EListLit (EVar "found"))))) (arm (PCon "None") () (ETuple (EListLit) (EListLit))))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EApp (EApp (EVar "scopeAmong") (EBinOp "-" (EVar "limit") (EApp (EApp (EVar "loadedTogether") (EVar "graph")) (EVar "members")))) (EVar "changed")) (EVar "entries")) (EVar "members")) (EVar "programs"))) (DoLet false false (PVar "loads") (EBinOp "++" (EApp (EMethodRef "toList") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "j") PWild)) (EFieldAccess (EVar "j") "jnPath"))) (EVar "joint"))) (EFieldAccess (EVar "scope") "scEntries"))) (DoLet false false (PVar "after") (EApp (EApp (EApp (EVar "sideOf") (EVar "graph")) (EVar "loads")) (ELam ((PVar "entry")) (EMatch (EVar "joint") (arm (PCon "Some" (PTuple (PVar "j") (PVar "found"))) ((GBool (EBinOp "==" (EFieldAccess (EVar "j") "jnPath") (EVar "entry")))) (EApp (EVar "Some") (EVar "found"))) (arm PWild () (EApp (EVar "Some") (EApp (EVar "entryAfter") (EVar "entry")))))))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EDictApp "any") (ELam ((PVar "f")) (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")))) (EFieldAccess (EVar "after") "sdFindings")) (EBinOp ">" (EApp (EVar "H.size") (EFieldAccess (EVar "after") "sdUntyped")) (ELit (LInt 0)))) (EVar "None") (EBlock (DoLet false true (PVar "isMissing") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "p")) (EFieldAccess (EVar "after") "sdRead"))))) (DoExpr (EApp (EVar "Some") (ERecordCreate "ChangeCheck" ((fa "ccDelta" (ERecordCreate "Delta" ((fa "dlNew" (EListLit)) (fa "dlGone" (EListLit)) (fa "dlKept" (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (ETuple (EVar "f") (EVar "f")))) (EFieldAccess (EVar "after") "sdFindings"))) (fa "dlUnclear" (EListLit))))) (fa "ccUnknown" (EListLit)) (fa "ccEntries" (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enPath"))) (EVar "members")) (EFieldAccess (EVar "scope") "scEntries"))) (fa "ccJoint" (EApp (EMethodRef "length") (EVar "members"))) (fa "ccAsModules" (EFieldAccess (EVar "scope") "scLater")) (fa "ccChecked" (EApp (EVar "sort") (EApp (EApp (EMethodRef "filter") (EApp (EVar "isProjectFile") (EVar "snap"))) (EApp (EVar "H.keys") (EFieldAccess (EVar "after") "sdRead"))))) (fa "ccUnchecked" (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EFieldAccess (EVar "scope") "scUnreached") (EApp (EApp (EMethodRef "filter") (EVar "isMissing")) (EFieldAccess (EVar "scope") "scReached")))))) (fa "ccUntypedBefore" (EListLit)) (fa "ccUntypedAfter" (EListLit)) (fa "ccProfile" (EVar "profile")) (fa "ccCompared" (EVar "False")))))))))))
(DData Public "ScopeCheck" () ((variant "ScopeCheck" (ConNamed (field "skFindings" (TyApp (TyCon "List") (TyCon "Finding"))) (field "skEntries" (TyApp (TyCon "List") (TyCon "String"))) (field "skJoint" (TyCon "Int")) (field "skMade" (TyCon "Int")) (field "skAsModules" (TyApp (TyCon "List") (TyCon "String"))) (field "skWaiting" (TyCon "Int")) (field "skLeft" (TyCon "Int")) (field "skChecked" (TyApp (TyCon "List") (TyCon "String"))) (field "skDependents" (TyApp (TyCon "List") (TyCon "String"))) (field "skUnchecked" (TyApp (TyCon "List") (TyCon "String"))) (field "skUntyped" (TyApp (TyCon "List") (TyCon "String"))) (field "skProfile" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig true "checkScope" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "ScopeCheck"))))))))
(DFunDef false "checkScope" ((PVar "toolchain") (PVar "snap") (PVar "limit") (PVar "mayStart") (PVar "files")) (EBlock (DoLet false false (PVar "graph") (EApp (EApp (EVar "graphOf") (EFieldAccess (EVar "toolchain") "pnStdlibDir")) (EVar "snap"))) (DoLet false false (PVar "profile") (EApp (EApp (EVar "projectProfile") (EVar "toolchain")) (EApp (EVar "snapshotRoot") (EVar "snap")))) (DoLet false false (PVar "parses") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "check") (EApp (EApp (EApp (EApp (EApp (EVar "checkEntry") (EVar "toolchain")) (EVar "snap")) (EVar "parses")) (EVar "None")) (EApp (EVar "sourceText") (EVar "snap")))) (DoLet false true (PVar "keyOf") (ELam ((PVar "what")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EVar "profile")))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString ""))))) (DoLet false false (PVar "entries") (EApp (EApp (EApp (EVar "entriesIn") (EVar "graph")) (EApp (EVar "remembered") (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (EVar "declaresMain")) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path")))))) (EVar "files"))) (DoLet false false (PVar "together") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "jointChecked") (EVar "snap")) (EVar "graph")) (EVar "limit")) (EVar "profile")) (ELam ((PVar "joint")) (EApp (EApp (EApp (EVar "checkedOnce") (EVar "snap")) (EApp (EVar "keyOf") (EApp (EVar "jointKey") (EVar "joint")))) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EVar "checkJoint") (EVar "toolchain")) (EVar "snap")) (EVar "parses")) (EApp (EVar "sourceText") (EVar "snap"))) (EVar "joint")))))) (EVar "entries"))) (DoLet false false (PTuple (PVar "members") (PVar "programs")) (EMatch (EVar "together") (arm (PCon "Some" (PTuple (PVar "joint") (PVar "found"))) () (ETuple (EFieldAccess (EVar "joint") "jnMembers") (EApp (EApp (EVar "ownChecks") (EVar "joint")) (EListLit (EVar "found"))))) (arm (PCon "None") () (ETuple (EListLit) (EListLit))))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EApp (EApp (EVar "scopeAmong") (EBinOp "-" (EVar "limit") (EApp (EApp (EVar "loadedTogether") (EVar "graph")) (EVar "members")))) (EVar "files")) (EVar "entries")) (EVar "members")) (EVar "programs"))) (DoLet false false (PVar "needed") (EApp (EVar "setOf") (EApp (EApp (EVar "take") (EFieldAccess (EVar "scope") "scNeeded")) (EFieldAccess (EVar "scope") "scEntries")))) (DoLet false false (PVar "loads") (EBinOp "++" (EApp (EMethodRef "toList") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "j") PWild)) (EFieldAccess (EVar "j") "jnPath"))) (EVar "together"))) (EFieldAccess (EVar "scope") "scEntries"))) (DoLet false false (PVar "side") (EApp (EApp (EApp (EVar "sideOf") (EVar "graph")) (EVar "loads")) (ELam ((PVar "entry")) (EMatch (EVar "together") (arm (PCon "Some" (PTuple (PVar "j") (PVar "found"))) ((GBool (EBinOp "==" (EFieldAccess (EVar "j") "jnPath") (EVar "entry")))) (EApp (EVar "Some") (EVar "found"))) (arm PWild () (EBlock (DoLet false false (PVar "key") (EApp (EVar "keyOf") (EVar "entry"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "entry")) (EVar "needed"))) (EApp (EApp (EVar "wasChecked") (EVar "snap")) (EVar "key"))) (EApp (EVar "mayStart") (ELit LUnit))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "checkedOnce") (EVar "snap")) (EVar "key")) (ELam ((PLit LUnit)) (EApp (EVar "check") (EVar "entry"))))) (EVar "None"))))))))) (DoLet false false (PVar "asked") (EApp (EVar "setOf") (EVar "files"))) (DoLet false true (PVar "isRead") (ELam ((PVar "p")) (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "p")) (EFieldAccess (EVar "side") "sdRead"))) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "p")) (EFieldAccess (EVar "side") "sdUntyped")))))) (DoLet false false (PVar "isJoint") (EApp (EVar "setOf") (EVar "programs"))) (DoLet false false (PVar "isProgram") (EApp (EVar "setOf") (EBinOp "++" (EVar "programs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enPath"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "e")) (EBinOp "&&" (EFieldAccess (EVar "e") "enProgram") (EApp (EVar "isRead") (EFieldAccess (EVar "e") "enPath"))))) (EVar "entries")))))) (DoLet false false (PVar "asModules") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "p")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "isProgram"))))) (EFieldAccess (EVar "side") "sdWaiting"))) (DoLet false false (PVar "waiting") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "isJoint"))))) (EFieldAccess (EVar "side") "sdWaiting"))) (DoExpr (ERecordCreate "ScopeCheck" ((fa "skFindings" (EFieldAccess (EVar "side") "sdFindings")) (fa "skEntries" (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enPath"))) (EVar "members")) (EFieldAccess (EVar "scope") "scEntries"))) (fa "skJoint" (EApp (EMethodRef "length") (EVar "members"))) (fa "skMade" (EBinOp "-" (EApp (EMethodRef "length") (EVar "loads")) (EApp (EMethodRef "length") (EFieldAccess (EVar "side") "sdWaiting")))) (fa "skAsModules" (EBinOp "++" (EVar "asModules") (EFieldAccess (EVar "scope") "scLater"))) (fa "skWaiting" (EApp (EMethodRef "length") (EVar "waiting"))) (fa "skLeft" (EFieldAccess (EVar "scope") "scLeft")) (fa "skChecked" (EApp (EVar "sort") (EApp (EApp (EMethodRef "filter") (EApp (EVar "isProjectFile") (EVar "snap"))) (EApp (EVar "H.keys") (EFieldAccess (EVar "side") "sdRead"))))) (fa "skDependents" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "asked"))))) (EApp (EApp (EVar "closure") (EApp (EVar "importedBy") (EFieldAccess (EVar "graph") "grImporters"))) (EVar "files")))) (fa "skUnchecked" (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EFieldAccess (EVar "scope") "scUnreached") (EApp (EApp (EMethodRef "filter") (EBinOp "<<" (EVar "not") (EVar "isRead"))) (EFieldAccess (EVar "scope") "scReached")))))) (fa "skUntyped" (EApp (EVar "sort") (EApp (EVar "H.keys") (EFieldAccess (EVar "side") "sdUntyped")))) (fa "skProfile" (EVar "profile")))))))
(DTypeSig false "isProjectFile" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isProjectFile" ((PVar "snap")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "setOf") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scPath"))) (EApp (EVar "projectSources") (EVar "snap"))))) (DoExpr (ELam ((PVar "path")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "own")))))))
(DTypeSig false "projectProfile" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "projectProfile" ((PVar "toolchain") (PVar "root")) (EMatch (EApp (EApp (EVar "carryManifestProfile") (EFieldAccess (EVar "toolchain") "pnStdlibDir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/main.mdk")))) (arm (PCon "Ok" (PLit LUnit)) () (EApp (EApp (EMethodRef "map") (EVar "profileName")) (EUnOp "!" (EVar "selectedProfile")))) (arm (PCon "Err" PWild) () (EVar "None"))))
(DTypeSig false "sideOf" (TyFun (TyCon "Graph") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Checked")))) (TyEffect ("IO") None (TyCon "Side"))))))
(DFunDef false "sideOf" ((PVar "graph") (PVar "entries") (PVar "check")) (EBlock (DoLet false false (PVar "side") (ERecordCreate "Side" ((fa "sdFindings" (EListLit)) (fa "sdRead" (EApp (EVar "hmNew") (ELit LUnit))) (fa "sdUntyped" (EApp (EVar "hmNew") (ELit LUnit))) (fa "sdWaiting" (EListLit))))) (DoLet false false (PVar "seen") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "waiting") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "findings") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "entry")) (EMatch (EApp (EVar "check") (EVar "entry")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "waiting")) (EBinOp "::" (EVar "entry") (EUnOp "!" (EVar "waiting"))))) (DoExpr (EListLit)))) (arm (PCon "Some" (PCon "Checked" (PVar "loaded") (PVar "found") PWild)) () (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "p") PWild)) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EFieldAccess (EVar "side") "sdRead")))) (EVar "found"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EFieldAccess (EVar "side") "sdUntyped")))) (EIf (EVar "loaded") (EApp (EApp (EApp (EVar "untypedAmong") (EVar "graph")) (EVar "entry")) (EVar "found")) (EApp (EApp (EVar "loadedBy") (EVar "graph")) (EVar "entry"))))) (DoExpr (EApp (EApp (EMethodRef "filter") (EApp (EVar "isFirst") (EVar "seen"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "file") (PVar "diags"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (ERecordCreate "Finding" ((fa "fdFile" (EVar "file")) (fa "fdDiag" (EVar "d")))))) (EApp (EApp (EDictApp "flatMap") (EVar "eachPlace")) (EVar "diags"))))) (EVar "found"))))))))) (EVar "entries"))) (DoExpr (ERecordUpdate (EVar "side") ((fa "sdFindings" (EVar "findings")) (fa "sdWaiting" (EApp (EVar "reverse") (EUnOp "!" (EVar "waiting")))))))))
(DTypeSig false "isFirst" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Finding") (TyCon "Bool"))))
(DFunDef false "isFirst" ((PVar "seen") (PVar "f")) (EBlock (DoLet false false (PCon "Diag" PWild (PVar "code") (PVar "message") (PVar "loc") PWild PWild PWild) (EFieldAccess (EVar "f") "fdDiag")) (DoLet false false (PVar "place") (EMatch (EVar "loc") (arm (PCon "Some" (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sl"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "sc"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "el"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "ec"))) (ELit (LString "")))) (arm (PCon "None") () (ELit (LString "-"))))) (DoLet false false (PVar "mark") (EIf (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")) (ELit (LString "error")) (ELit (LString "warning")))) (DoLet false false (PVar "key") (EApp (EApp (EVar "joinWith") (ELit (LString "\t"))) (EListLit (EFieldAccess (EVar "f") "fdFile") (EVar "place") (EVar "mark") (EApp (EVar "diagIdText") (EVar "code")) (EVar "message")))) (DoLet false false (PVar "first") (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "key")) (EVar "seen")))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "key")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EVar "first"))))
(DTypeSig false "untypedAmong" (TyFun (TyCon "Graph") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "untypedAmong" ((PVar "graph") (PVar "entry") (PVar "found")) (EBlock (DoLet false false (PVar "unresolved") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "file") (PVar "diags"))) (EIf (EApp (EApp (EDictApp "any") (EVar "isResolveError")) (EVar "diags")) (EApp (EVar "Some") (EVar "file")) (EVar "None")))) (EVar "found"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "unresolved")) (EListLit) (EBlock (DoLet false false (PVar "importers") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "file") PWild)) (EApp (EApp (EDictApp "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (EBinOp "::" (EVar "file") (EApp (EApp (EVar "importedBy") (EVar "importers")) (EVar "p")))) (EVar "importers")))) (EApp (EApp (EFieldAccess (EVar "graph") "grReads") (EVar "entry")) (EVar "file"))))) (EVar "found"))) (DoExpr (EApp (EApp (EVar "closure") (EApp (EVar "importedBy") (EVar "importers"))) (EVar "unresolved"))))))))
(DTypeSig false "isResolveError" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isResolveError" ((PAs "d" (PCon "Diag" PWild (PVar "code") PWild PWild PWild PWild PWild))) (EBinOp "&&" (EApp (EVar "diagIsError") (EVar "d")) (EBinOp "==" (EApp (EVar "diagIdKind") (EVar "code")) (ELit (LString "resolve")))))
(DTypeSig false "checkEntry" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Checked")))))))))
(DFunDef false "checkEntry" ((PVar "toolchain") (PVar "snap") (PVar "parses") (PVar "extra") (PVar "textAt") (PVar "entry")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "toolchain") "pnStdlibDir")) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "entry"))) (DoLet false true (PVar "read") (ELam ((PVar "path")) (EMatch (EVar "extra") (arm (PCon "Some" (PTuple (PVar "held") (PVar "text"))) ((GBool (EBinOp "==" (EVar "held") (EVar "path")))) (EApp (EVar "Some") (EVar "text"))) (arm PWild () (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "pathInSnapshot") (EVar "snap")) (EVar "path"))) (EVar "textAt")))))) (DoLet false true (PVar "owned") (ELam ((PVar "mods")) (EBlock (DoLet false false (PTuple (PVar "flat") (PVar "names")) (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EVar "entry")) (EVar "roots")) (EVar "stdlibDir")) (EApp (EApp (EMethodRef "map") (EVar "idAndDecls")) (EVar "mods")))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EDictApp "flat")) (EVar "names")) (EVar "omEmpty")))))) (DoLet false false (PVar "load") (ERecordUpdate (EApp (EApp (EApp (EApp (EApp (EVar "freshLoad") (EVar "read")) (EVar "entry")) (EVar "roots")) (EFieldAccess (EVar "toolchain") "pnRuntimeSrc")) (EFieldAccess (EVar "toolchain") "pnCoreSrc")) ((fa "plParseCache" (EVar "parses")) (fa "plFacts" (EApp (EVar "Some") (EVar "owned")))))) (DoLet false false (PVar "analysis") (EApp (EApp (EVar "analyzeProjectResolved") (EApp (EVar "stdlibExportsReader") (EVar "roots"))) (EApp (EApp (EVar "checkQuery") (EVar "load")) (EVar "stdlibDir")))) (DoLet false false (PVar "judged") (EApp (EApp (EApp (EApp (EVar "withTargetRefusal") (EVar "toolchain")) (EVar "entry")) (EFieldAccess (EVar "analysis") "paDrive")) (EFieldAccess (EVar "analysis") "paDiags"))) (DoLet false false (PVar "found") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "path") (PVar "diags"))) (ETuple (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "pathInSnapshot") (EVar "snap")) (EVar "path"))) (EVar "diags")))) (EVar "judged"))) (DoLet false false (PVar "clean") (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PTuple PWild (PVar "diags"))) (EApp (EApp (EDictApp "any") (EVar "diagIsError")) (EVar "diags")))) (EVar "found")))) (DoLet false false (PVar "shape") (EMatch (EApp (EApp (EMethodRef "andThen") (EApp (EVar "textAt") (EVar "entry"))) (EBinOp ">>" (EVar "parseLocatedResult") (EVar "toOption"))) (arm (PCon "Some" (PVar "decls")) ((GBool (EVar "clean"))) (EListLit (ETuple (EVar "entry") (EApp (EApp (EApp (EApp (EVar "mainShapeWarnings") (EListLit)) (EListLit)) (EListLit)) (EVar "decls"))))) (arm PWild () (EListLit)))) (DoLet false true (PVar "inSnapshot") (ELam ((PVar "path")) (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "pathInSnapshot") (EVar "snap")) (EVar "path"))))) (DoLet false false (PVar "pathOf") (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "drive")) (EFieldAccess (EVar "drive") "cdPaths"))) (EFieldAccess (EVar "analysis") "paDrive"))) (DoLet false false (PVar "valueMains") (EMatch (EFieldAccess (EVar "analysis") "paKeyed") (arm (PCon "Some" (PTuple (PTuple (PVar "report") PWild) PWild)) () (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "mid") (PVar "schemes"))) (EMatch (EApp (EApp (EVar "lookupAssoc") (ELit (LString "main"))) (EVar "schemes")) (arm (PCon "Some" (PVar "published")) ((GBool (EApp (EVar "not") (EApp (EVar "givesUnit") (EFieldAccess (EVar "published") "psScheme"))))) (EApp (EApp (EMethodRef "map") (EVar "inSnapshot")) (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EVar "pathOf")))) (arm PWild () (EVar "None"))))) (EFieldAccess (EFieldAccess (EVar "report") "trPartial") "paSchemes"))) (arm (PCon "None") () (EListLit)))) (DoExpr (ERecordCreate "Checked" ((fa "ckLoaded" (EApp (EVar "isSome") (EFieldAccess (EVar "analysis") "paKeyed"))) (fa "ckFound" (EBinOp "++" (EVar "found") (EVar "shape"))) (fa "ckValueMains" (EVar "valueMains")))))))
(DTypeSig false "givesUnit" (TyFun (TyCon "Scheme") (TyCon "Bool")))
(DFunDef false "givesUnit" ((PCon "Forall" PWild PWild PWild PWild PWild (PVar "t"))) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TCon" (PLit (LString "Unit")) PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
