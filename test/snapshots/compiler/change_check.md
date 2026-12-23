# META
source_lines=613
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
-- The work is bounded by the number of files the checks load, and a caller may bound
-- its time: the checks a changed file needs are made whatever they take, and each other
-- one is started only while the caller allows.  A dependent left out is listed, never
-- passed over.  So is one whose types were not checked, because a name in
-- it, or in a file it imports, does not resolve.

import driver.diagnostic_value.{Diag(..), diagIdKind, diagIdText}
import driver.diagnostics.{
  ProjectLoad(..), analyzeProjectResolved, checkQuery, diagIsError, freshLoad,
  mainShapeWarnings, stdlibExportsReader
}
import driver.loader.{
  dropPathTriple, readDeps, stdlibOwnership, targetSearchRoots
}
import driver.profile_select.{carryManifestProfile}
import frontend.ast.{Decl, Loc(..)}
import frontend.parser.{parseLocatedResult}
import hash_map.{HashMap, get as hmGet, insertInPlace as hmSet, new as hmNew}
import hash_map as H
import list.{head, reverse, sort, sortOn, take, unique}
import string.{endsWith, replaceAll, split}
import support.ordmap.{OrdMap, omEmpty}
import support.path.{dirOf}
import support.util.{joinWith}
import tools.agent_symbols.{
  Checked, Snapshot, Source(..), checkedOnce, importsByModule, pathInSnapshot,
  projectSources, snapshotRoot, sourceText, wasChecked, writtenImports
}
import tools.diagnostic_delta.{Delta(..), Finding(..), Matching, deltaOf}
import tools.target_gate.{withTargetRefusal}
import tools.text_edits.{FileEdit(..)}
import types.target_profile.{profileName, selectedProfile}
import types.typecheck.{driveInputsFor}
import types.tc_types.{DriveInputs(..)}

-- The compiler's own inputs to every check.
public export data Toolchain = Toolchain {
  tcStdlibDir : String,
  tcRuntimeSrc : String,
  tcCoreSrc : String,
}

-- [ccEntries] are the files whose check was asked for and [ccChecked] the project's
-- files those checks read.  [ccUnchecked] are the dependents the bound left out, which
-- [ccLeft] more checks would reach.
-- [ccUntypedBefore] and [ccUntypedAfter] are files whose types were not checked on that
-- side.  A diagnostic that is missing after the change from such a file is in
-- [ccUnknown], not among the ones that are gone.
public export data ChangeCheck = ChangeCheck {
  ccDelta : Delta,
  ccUnknown : List Finding,
  ccEntries : List String,
  ccChecked : List String,
  ccUnchecked : List String,
  ccUntypedBefore : List String,
  ccUntypedAfter : List String,
  ccLeft : Int,
  ccProfile : Option String,
}

-- ── dependents ───────────────────────────────────────────────────────────────

-- The project's import graph.  A load looks for the imports of its entry in the entry's
-- directory, its home, before the project's, and for those of any other file after it
-- (`driver.loader.contextRootOf`), so one file can import different ones in two loads.
data Graph = Graph {
  -- which files may import a file, whatever the entry
  grImporters : HashMap String (List String),
  -- [grReads entry path] is what the file at [path] imports in a load of [entry]
  grReads : String -> String -> List String,
  -- whether a directory is the home of a file some import could mean
  grIsHome : String -> Bool,
  -- how many files a load of the file reads, the library's included
  grWeight : String -> Int,
}

graphOf : String -> Snapshot -> <IO> Graph
graphOf stdlibDir snap =
  let sources = projectSources snap
  let root = snapshotRoot snap
  let files = setOf (map (s => s.scPath) sources)
  let homes = unique (root :: map (s => dirOf s.scPath) sources)
  let shared =
    if root == stdlibDir || fileExists "\{root}/medaka.toml" then [root] else []
  let packages = setOf (map fst (readDeps root))
  let isFile path = isSome (hmGet path files)
  let importsOf =
    path =>
      map
        (filter (m => isNone (hmGet (firstSegment m) packages)))
        (writtenImports snap path)
  let subject path = toList (subjectOf isFile path)
  let spellings =
    unique (flatMap (s => flatMap identity (importsOf s.scPath)) sources)
  let heldIn dir = filter isFile (map (fileOfImport dir) spellings)
  let homeKey = remembered (home =>
    if any (== home) shared then "" else joinWith "\n" (heldIn home))
  let reads dirs path =
    let here m = map (dir => fileOfImport dir m) dirs
    unique
      (subject path
        ++ filterMap (ms => find isFile (flatMap here ms)) (importsOf path))
  let readsOf = hmNew ()
  let places = remembered (m =>
    unique (filter isFile (map (dir => fileOfImport dir m) homes)))
  let importers = hmNew ()
  each
    (s =>
      each
        (p => hmSet p (s.scPath :: optionOr [] (hmGet p importers)) importers)
        (unique
          (subject s.scPath
            ++ flatMap places (flatMap identity (importsOf s.scPath)))))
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
      path =>
        length
          (closure
            (importedBy modules)
            (toList (hmGet path moduleOf) ++ ["core"])),
  }

importedBy : HashMap String (List String) -> String -> List String
importedBy table x = optionOr [] (hmGet x table)

firstSegment : String -> String
firstSegment spelling = optionOr spelling (head (split "." spelling))

fileOfImport : String -> String -> String
fileOfImport dir spelling = "\{dir}/\{replaceAll "." "/" spelling}.mdk"

-- [f], which computes each answer once.
remembered : (String -> a) -> String -> a
remembered f =
  let table = hmNew ()
  x => rememberedIn table x (() => f x)

rememberedIn : HashMap String a -> String -> (Unit -> a) -> a
rememberedIn table key make = match hmGet key table
  Some held => held
  None =>
    let value = make ()
    hmSet key value table
    value

-- The file a test file is the sibling of.  It sees that file's private names.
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

-- The files to check, the dependents of the change those checks reach, and the others.
-- The first [scNeeded] of [scEntries] are the checks the changed files need, and
-- [scLeft] says how many more checks would reach the dependents the bound left out.
data Scope = Scope {
  scEntries : List String,
  scNeeded : Int,
  scLeft : Int,
  scReached : List String,
  scUnreached : List String,
}

-- The checks for a change of the files [changed], loading about [limit] files in all.
-- Every changed file is checked, whatever the bound (`coverChanged`).
scopeIn : Graph -> Int -> List String -> Scope
scopeIn graph limit changed =
  let mayDepend = closure (importedBy graph.grImporters) changed
  let among = setOf mayDepend
  let isTop path =
    not
      (any
        (p => p /= path && isSome (hmGet p among))
        (importedBy graph.grImporters path))
  let own = remembered (path => joinWith "\n" (loadedBy graph path))
  let entryOf = entryFor graph own changed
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
  let entries = tops ++ others
  let state = Chosen {
    chLeft = Ref limit,
    chDone = hmNew (),
    chSettled = hmNew (),
    chEntries = Ref [],
  }
  coverChanged state entries changed
  let needed = length !state.chEntries
  let ranked = sortOn (e => (0 - length e.enCovers, e.enPath)) entries
  each (coverWithin state) ranked
  let chosen = reverse !state.chEntries
  let reached = H.keys state.chDone
  let left = filter (brings state) entries
  let isLeft p = isNone (hmGet p state.chDone)
  let unreached =
    unique
      (sort
        (map (e => e.enPath) left
          ++ filter isLeft (flatMap (e => e.enCovers) entries)))
  -- The same choice with no bound says how many checks the bound left out.
  state.chLeft := sum (map (e => e.enWeight) entries)
  each (coverWithin state) ranked
  Scope {
    scEntries = chosen,
    scNeeded = needed,
    scLeft = length !state.chEntries - length chosen,
    scReached = reached,
    scUnreached = unreached,
  }

-- [path] as an entry, when its load reads a changed file.  [own] is what a load of a file
-- reads, one a line.
entryFor : Graph -> (String -> String) -> List String -> String -> Option Entry
entryFor graph own changed path =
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
        enWeight = graph.grWeight path,
      }

-- [enCovers] are the files that lead to a changed one in a load of [enPath], and
-- [enAlike] those of them that read nothing else in a load of their own.
data Entry = Entry {
  enPath : String,
  enCovers : List String,
  enAlike : List String,
  enWeight : Int,
}

-- What is chosen so far: the files that may still be loaded, the dependents reached,
-- those that need no load of their own, and the entries, last first.
data Chosen = Chosen {
  chLeft : Ref Int,
  chDone : HashMap String Unit,
  chSettled : HashMap String Unit,
  chEntries : Ref (List String),
}

choose : Chosen -> Entry -> Unit
choose state e =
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

brings : Chosen -> Entry -> Bool
brings state e = any (p => isNone (hmGet p state.chSettled)) e.enAlike

coverWithin : Chosen -> Entry -> Unit
coverWithin state e =
  if brings state e && e.enWeight <= !state.chLeft then choose state e

setOf : List String -> HashMap String Unit
setOf xs =
  let table = hmNew ()
  each (x => hmSet x () table) xs
  table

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
checkChange : Toolchain ->
  Snapshot ->
  Int ->
  Matching ->
  List FileEdit ->
  <IO> ChangeCheck
checkChange toolchain snap limit matching edits =
  let changed = map (e => e.fePath) edits
  let graph = graphOf toolchain.tcStdlibDir snap
  let scope = scopeIn graph limit changed
  let profile = projectProfile toolchain (snapshotRoot snap)
  let texts = hmNew ()
  each (e => hmSet e.fePath e.feAfter texts) edits
  let parses = Ref omEmpty
  let check = checkEntry toolchain snap parses
  let before = sideOf graph scope.scEntries (entry =>
    Some
      (checkedOnce snap "\{optionOr "" profile}\t\{entry}" (() =>
        check (sourceText snap) entry)))
  let textAfter path = match hmGet path texts
    Some text => Some text
    None => sourceText snap path
  let after = sideOf graph scope.scEntries (Some << check textAfter)
  let found = deltaOf matching before.sdFindings after.sdFindings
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
    ccEntries = scope.scEntries,
    ccChecked = sort read,
    ccUnchecked =
      unique (sort (scope.scUnreached ++ filter isMissing scope.scReached)),
    ccUntypedBefore = sort (H.keys before.sdUntyped),
    ccUntypedAfter = sort (H.keys after.sdUntyped),
    ccLeft = scope.scLeft,
    ccProfile = profile,
  }

-- What a check of some files and of their dependents found, as the snapshot has them.
-- [skDependents] are the files that may depend on the files asked for, [skUnchecked]
-- those of them the bounds left out, and [skUntyped] the files whose types were not
-- checked.  [skFindings] are of every file the checks read.  Of the checks in
-- [skEntries], [skWaiting] were not started, and [skLeft] more are beyond the bound on
-- files.
public export data ScopeCheck = ScopeCheck {
  skFindings : List Finding,
  skEntries : List String,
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
checkScope : Toolchain ->
  Snapshot ->
  Int ->
  (Unit -> <IO> Bool) ->
  List String ->
  <IO> ScopeCheck
checkScope toolchain snap limit mayStart files =
  let graph = graphOf toolchain.tcStdlibDir snap
  let scope = scopeIn graph limit files
  let profile = projectProfile toolchain (snapshotRoot snap)
  let check = checkEntry toolchain snap (Ref omEmpty) (sourceText snap)
  let needed = setOf (take scope.scNeeded scope.scEntries)
  let side = sideOf graph scope.scEntries (entry =>
    let key = "\{optionOr "" profile}\t\{entry}"
    if isSome (hmGet entry needed) || wasChecked snap key || mayStart () then
      Some (checkedOnce snap key (() => check entry))
    else
      None)
  let asked = setOf files
  let isRead p = isSome (hmGet p side.sdRead) || isSome (hmGet p side.sdUntyped)
  ScopeCheck {
    skFindings = side.sdFindings,
    skEntries = scope.scEntries,
    skWaiting = length side.sdWaiting,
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
projectProfile : Toolchain -> String -> <IO> Option String
projectProfile toolchain root =
  match carryManifestProfile toolchain.tcStdlibDir "\{root}/main.mdk"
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
        Some (loaded, found) =>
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
                map (d => Finding { fdFile = file, fdDiag = d }) diags)
              found))
      entries
  { side | sdFindings = findings, sdWaiting = reverse !waiting }

-- Files of several programs are reported once for each.
isFirst : HashMap String Unit -> Finding -> Bool
isFirst seen f =
  let (Diag _ code message loc _ _) = f.fdDiag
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
isResolveError (d@(Diag _ code _ _ _ _)) =
  diagIsError d && diagIdKind code == "resolve"

-- The diagnostics of every file a check of [entry] reads, and whether the program could
-- be loaded at all.
checkEntry : Toolchain ->
  Snapshot ->
  Ref (OrdMap (List Decl)) ->
  (String -> Option String) ->
  String ->
  <IO> Checked
checkEntry toolchain snap parses textAt entry =
  let stdlibDir = toolchain.tcStdlibDir
  let roots = targetSearchRoots stdlibDir entry
  let read path = andThen (pathInSnapshot snap path) textAt
  let owned mods =
    let (flat, names) =
      stdlibOwnership entry roots stdlibDir (map dropPathTriple mods)
    (
      driveInputsFor !selectedProfile flat names,
      omEmpty,
    )
  let load = { freshLoad read entry roots toolchain.tcRuntimeSrc toolchain.tcCoreSrc |
    plParseCache = parses,
    plFacts = Some owned,
  }
  let analysis =
    analyzeProjectResolved
      (stdlibExportsReader stdlibDir)
      (checkQuery load stdlibDir)
  let judged =
    withTargetRefusal
      toolchain.tcRuntimeSrc
      toolchain.tcCoreSrc
      entry
      analysis.paDrive
      analysis.paDiags
  let found =
    map
      ((path, diags) => (optionOr path (pathInSnapshot snap path), diags))
      judged
  let clean = not (any ((_, diags) => any diagIsError diags) found)
  let shape = match andThen (textAt entry) (parseLocatedResult >> toOption)
    Some decls if clean => [(entry, mainShapeWarnings [] [] [] decls)]
    _ => []
  (isSome analysis.paKeyed, found ++ shape)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" true) (mem "diagIdKind" false) (mem "diagIdText" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "ProjectLoad" true) (mem "analyzeProjectResolved" false) (mem "checkQuery" false) (mem "diagIsError" false) (mem "freshLoad" false) (mem "mainShapeWarnings" false) (mem "stdlibExportsReader" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "dropPathTriple" false) (mem "readDeps" false) (mem "stdlibOwnership" false) (mem "targetSearchRoots" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryManifestProfile" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "Loc" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseLocatedResult" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseAlias ("hash_map") "H"))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "reverse" false) (mem "sort" false) (mem "sortOn" false) (mem "take" false) (mem "unique" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "replaceAll" false) (mem "split" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Checked" false) (mem "Snapshot" false) (mem "Source" true) (mem "checkedOnce" false) (mem "importsByModule" false) (mem "pathInSnapshot" false) (mem "projectSources" false) (mem "snapshotRoot" false) (mem "sourceText" false) (mem "wasChecked" false) (mem "writtenImports" false))))
(DUse false (UseGroup ("tools" "diagnostic_delta") ((mem "Delta" true) (mem "Finding" true) (mem "Matching" false) (mem "deltaOf" false))))
(DUse false (UseGroup ("tools" "target_gate") ((mem "withTargetRefusal" false))))
(DUse false (UseGroup ("tools" "text_edits") ((mem "FileEdit" true))))
(DUse false (UseGroup ("types" "target_profile") ((mem "profileName" false) (mem "selectedProfile" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "driveInputsFor" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveInputs" true))))
(DData Public "Toolchain" () ((variant "Toolchain" (ConNamed (field "tcStdlibDir" (TyCon "String")) (field "tcRuntimeSrc" (TyCon "String")) (field "tcCoreSrc" (TyCon "String"))))) ())
(DData Public "ChangeCheck" () ((variant "ChangeCheck" (ConNamed (field "ccDelta" (TyCon "Delta")) (field "ccUnknown" (TyApp (TyCon "List") (TyCon "Finding"))) (field "ccEntries" (TyApp (TyCon "List") (TyCon "String"))) (field "ccChecked" (TyApp (TyCon "List") (TyCon "String"))) (field "ccUnchecked" (TyApp (TyCon "List") (TyCon "String"))) (field "ccUntypedBefore" (TyApp (TyCon "List") (TyCon "String"))) (field "ccUntypedAfter" (TyApp (TyCon "List") (TyCon "String"))) (field "ccLeft" (TyCon "Int")) (field "ccProfile" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DData Private "Graph" () ((variant "Graph" (ConNamed (field "grImporters" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "grReads" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "grIsHome" (TyFun (TyCon "String") (TyCon "Bool"))) (field "grWeight" (TyFun (TyCon "String") (TyCon "Int")))))) ())
(DTypeSig false "graphOf" (TyFun (TyCon "String") (TyFun (TyCon "Snapshot") (TyEffect ("IO") None (TyCon "Graph")))))
(DFunDef false "graphOf" ((PVar "stdlibDir") (PVar "snap")) (EBlock (DoLet false false (PVar "sources") (EApp (EVar "projectSources") (EVar "snap"))) (DoLet false false (PVar "root") (EApp (EVar "snapshotRoot") (EVar "snap"))) (DoLet false false (PVar "files") (EApp (EVar "setOf") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scPath"))) (EVar "sources")))) (DoLet false false (PVar "homes") (EApp (EVar "unique") (EBinOp "::" (EVar "root") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EVar "dirOf") (EFieldAccess (EVar "s") "scPath")))) (EVar "sources"))))) (DoLet false false (PVar "shared") (EIf (EBinOp "||" (EBinOp "==" (EVar "root") (EVar "stdlibDir")) (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka.toml"))))) (EListLit (EVar "root")) (EListLit))) (DoLet false false (PVar "packages") (EApp (EVar "setOf") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "readDeps") (EVar "root"))))) (DoLet false true (PVar "isFile") (ELam ((PVar "path")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "files"))))) (DoLet false false (PVar "importsOf") (ELam ((PVar "path")) (EApp (EApp (EVar "map") (EApp (EVar "filter") (ELam ((PVar "m")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EApp (EVar "firstSegment") (EVar "m"))) (EVar "packages")))))) (EApp (EApp (EVar "writtenImports") (EVar "snap")) (EVar "path"))))) (DoLet false true (PVar "subject") (ELam ((PVar "path")) (EApp (EVar "toList") (EApp (EApp (EVar "subjectOf") (EVar "isFile")) (EVar "path"))))) (DoLet false false (PVar "spellings") (EApp (EVar "unique") (EApp (EApp (EVar "flatMap") (ELam ((PVar "s")) (EApp (EApp (EVar "flatMap") (EVar "identity")) (EApp (EVar "importsOf") (EFieldAccess (EVar "s") "scPath"))))) (EVar "sources")))) (DoLet false true (PVar "heldIn") (ELam ((PVar "dir")) (EApp (EApp (EVar "filter") (EVar "isFile")) (EApp (EApp (EVar "map") (EApp (EVar "fileOfImport") (EVar "dir"))) (EVar "spellings"))))) (DoLet false false (PVar "homeKey") (EApp (EVar "remembered") (ELam ((PVar "home")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "home")))) (EVar "shared")) (ELit (LString "")) (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EVar "heldIn") (EVar "home"))))))) (DoLet false true (PVar "reads") (ELam ((PVar "dirs")) (ELam ((PVar "path")) (EBlock (DoLet false true (PVar "here") (ELam ((PVar "m")) (EApp (EApp (EVar "map") (ELam ((PVar "dir")) (EApp (EApp (EVar "fileOfImport") (EVar "dir")) (EVar "m")))) (EVar "dirs")))) (DoExpr (EApp (EVar "unique") (EBinOp "++" (EApp (EVar "subject") (EVar "path")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "ms")) (EApp (EApp (EVar "find") (EVar "isFile")) (EApp (EApp (EVar "flatMap") (EVar "here")) (EVar "ms"))))) (EApp (EVar "importsOf") (EVar "path")))))))))) (DoLet false false (PVar "readsOf") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "places") (EApp (EVar "remembered") (ELam ((PVar "m")) (EApp (EVar "unique") (EApp (EApp (EVar "filter") (EVar "isFile")) (EApp (EApp (EVar "map") (ELam ((PVar "dir")) (EApp (EApp (EVar "fileOfImport") (EVar "dir")) (EVar "m")))) (EVar "homes"))))))) (DoLet false false (PVar "importers") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "s")) (EApp (EApp (EVar "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (EBinOp "::" (EFieldAccess (EVar "s") "scPath") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "importers"))))) (EVar "importers")))) (EApp (EVar "unique") (EBinOp "++" (EApp (EVar "subject") (EFieldAccess (EVar "s") "scPath")) (EApp (EApp (EVar "flatMap") (EVar "places")) (EApp (EApp (EVar "flatMap") (EVar "identity")) (EApp (EVar "importsOf") (EFieldAccess (EVar "s") "scPath"))))))))) (EVar "sources"))) (DoLet false false (PVar "modules") (EApp (EVar "importsByModule") (EVar "snap"))) (DoLet false false (PVar "moduleOf") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "s") "scPath")) (EFieldAccess (EVar "s") "scModule")) (EVar "moduleOf")))) (EVar "sources"))) (DoExpr (ERecordCreate "Graph" ((fa "grImporters" (EVar "importers")) (fa "grReads" (ELam ((PVar "entry")) (EBlock (DoLet false false (PVar "home") (EApp (EVar "dirOf") (EVar "entry"))) (DoLet false false (PVar "key") (EApp (EVar "homeKey") (EVar "home"))) (DoExpr (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "isEntry") (EBinOp "==" (EVar "path") (EVar "entry"))) (DoExpr (EApp (EApp (EApp (EVar "rememberedIn") (EVar "readsOf")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EIf (EVar "isEntry") (ELit (LString "1")) (ELit (LString "0"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "")))) (ELam ((PLit LUnit)) (EApp (EApp (EVar "reads") (EIf (EVar "isEntry") (EBinOp "::" (EVar "home") (EVar "shared")) (EBinOp "++" (EVar "shared") (EListLit (EVar "home"))))) (EVar "path"))))))))))) (fa "grIsHome" (ELam ((PVar "home")) (EBinOp "/=" (EApp (EVar "homeKey") (EVar "home")) (ELit (LString ""))))) (fa "grWeight" (ELam ((PVar "path")) (EApp (EVar "length") (EApp (EApp (EVar "closure") (EApp (EVar "importedBy") (EVar "modules"))) (EBinOp "++" (EApp (EVar "toList") (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "moduleOf"))) (EListLit (ELit (LString "core")))))))))))))
(DTypeSig false "importedBy" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "importedBy" ((PVar "table") (PVar "x")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "x")) (EVar "table"))))
(DTypeSig false "firstSegment" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstSegment" ((PVar "spelling")) (EApp (EApp (EVar "optionOr") (EVar "spelling")) (EApp (EVar "head") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "spelling")))))
(DTypeSig false "fileOfImport" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "fileOfImport" ((PVar "dir") (PVar "spelling")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "."))) (ELit (LString "/"))) (EVar "spelling")))) (ELit (LString ".mdk"))))
(DTypeSig false "remembered" (TyFun (TyFun (TyCon "String") (TyVar "a")) (TyFun (TyCon "String") (TyVar "a"))))
(DFunDef false "remembered" ((PVar "f")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (ELam ((PVar "x")) (EApp (EApp (EApp (EVar "rememberedIn") (EVar "table")) (EVar "x")) (ELam ((PLit LUnit)) (EApp (EVar "f") (EVar "x"))))))))
(DTypeSig false "rememberedIn" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyVar "a")) (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyVar "a")) (TyVar "a")))))
(DFunDef false "rememberedIn" ((PVar "table") (PVar "key") (PVar "make")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "key")) (EVar "table")) (arm (PCon "Some" (PVar "held")) () (EVar "held")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "value") (EApp (EVar "make") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "key")) (EVar "value")) (EVar "table"))) (DoExpr (EVar "value"))))))
(DTypeSig false "subjectOf" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "subjectOf" ((PVar "exists") (PVar "path")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "path")) (EBlock (DoLet false false (PVar "subject") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "path")) (ELit (LInt 9)))) (EVar "path")))) (ELit (LString ".mdk")))) (DoExpr (EIf (EApp (EVar "exists") (EVar "subject")) (EApp (EVar "Some") (EVar "subject")) (EVar "None")))) (EVar "None")))
(DTypeSig false "closure" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "closure" ((PVar "next") (PVar "starts")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "order") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "visit") (EVar "next")) (EVar "seen")) (EVar "order")) (EVar "starts"))) (DoExpr (EApp (EVar "reverse") (EUnOp "!" (EVar "order"))))))
(DTypeSig false "visit" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "visit" ((PVar "next") (PVar "seen") (PVar "order")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "x") (PVar "rest"))) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "x")) (EVar "seen"))) (EApp (EVar "go") (EVar "rest")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "x")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "order"))))) (DoExpr (EApp (EVar "go") (EBinOp "++" (EApp (EVar "next") (EVar "x")) (EVar "rest"))))))))) (EVar "go")))
(DTypeSig false "loadedBy" (TyFun (TyCon "Graph") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "loadedBy" ((PVar "graph") (PVar "entry")) (EApp (EApp (EVar "closure") (EApp (EFieldAccess (EVar "graph") "grReads") (EVar "entry"))) (EListLit (EVar "entry"))))
(DData Private "Scope" () ((variant "Scope" (ConNamed (field "scEntries" (TyApp (TyCon "List") (TyCon "String"))) (field "scNeeded" (TyCon "Int")) (field "scLeft" (TyCon "Int")) (field "scReached" (TyApp (TyCon "List") (TyCon "String"))) (field "scUnreached" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "scopeIn" (TyFun (TyCon "Graph") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Scope")))))
(DFunDef false "scopeIn" ((PVar "graph") (PVar "limit") (PVar "changed")) (EBlock (DoLet false false (PVar "mayDepend") (EApp (EApp (EVar "closure") (EApp (EVar "importedBy") (EFieldAccess (EVar "graph") "grImporters"))) (EVar "changed"))) (DoLet false false (PVar "among") (EApp (EVar "setOf") (EVar "mayDepend"))) (DoLet false true (PVar "isTop") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "p")) (EBinOp "&&" (EBinOp "/=" (EVar "p") (EVar "path")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "among")))))) (EApp (EApp (EVar "importedBy") (EFieldAccess (EVar "graph") "grImporters")) (EVar "path")))))) (DoLet false false (PVar "own") (EApp (EVar "remembered") (ELam ((PVar "path")) (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EVar "loadedBy") (EVar "graph")) (EVar "path")))))) (DoLet false false (PVar "entryOf") (EApp (EApp (EApp (EVar "entryFor") (EVar "graph")) (EVar "own")) (EVar "changed"))) (DoLet false false (PVar "tops") (EApp (EApp (EVar "filterMap") (EVar "entryOf")) (EApp (EApp (EVar "filter") (EVar "isTop")) (EVar "mayDepend")))) (DoLet false false (PVar "settled") (EApp (EVar "setOf") (EApp (EApp (EVar "flatMap") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enAlike"))) (EVar "tops")))) (DoLet false false (PVar "others") (EApp (EApp (EVar "filterMap") (ELam ((PVar "path")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "settled"))) (EVar "None") (EBlock (DoLet false false (PVar "found") (EApp (EVar "entryOf") (EVar "path"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EVar "settled")))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enAlike"))) (EApp (EVar "toList") (EVar "found"))))) (DoExpr (EVar "found")))))) (EApp (EVar "reverse") (EVar "mayDepend")))) (DoLet false false (PVar "entries") (EBinOp "++" (EVar "tops") (EVar "others"))) (DoLet false false (PVar "state") (ERecordCreate "Chosen" ((fa "chLeft" (EApp (EVar "Ref") (EVar "limit"))) (fa "chDone" (EApp (EVar "hmNew") (ELit LUnit))) (fa "chSettled" (EApp (EVar "hmNew") (ELit LUnit))) (fa "chEntries" (EApp (EVar "Ref") (EListLit)))))) (DoExpr (EApp (EApp (EApp (EVar "coverChanged") (EVar "state")) (EVar "entries")) (EVar "changed"))) (DoLet false false (PVar "needed") (EApp (EVar "length") (EUnOp "!" (EFieldAccess (EVar "state") "chEntries")))) (DoLet false false (PVar "ranked") (EApp (EApp (EVar "sortOn") (ELam ((PVar "e")) (ETuple (EBinOp "-" (ELit (LInt 0)) (EApp (EVar "length") (EFieldAccess (EVar "e") "enCovers"))) (EFieldAccess (EVar "e") "enPath")))) (EVar "entries"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "coverWithin") (EVar "state"))) (EVar "ranked"))) (DoLet false false (PVar "chosen") (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "state") "chEntries")))) (DoLet false false (PVar "reached") (EApp (EVar "H.keys") (EFieldAccess (EVar "state") "chDone"))) (DoLet false false (PVar "left") (EApp (EApp (EVar "filter") (EApp (EVar "brings") (EVar "state"))) (EVar "entries"))) (DoLet false true (PVar "isLeft") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "p")) (EFieldAccess (EVar "state") "chDone"))))) (DoLet false false (PVar "unreached") (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enPath"))) (EVar "left")) (EApp (EApp (EVar "filter") (EVar "isLeft")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enCovers"))) (EVar "entries"))))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "chLeft")) (EApp (EVar "sum") (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enWeight"))) (EVar "entries"))))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "coverWithin") (EVar "state"))) (EVar "ranked"))) (DoExpr (ERecordCreate "Scope" ((fa "scEntries" (EVar "chosen")) (fa "scNeeded" (EVar "needed")) (fa "scLeft" (EBinOp "-" (EApp (EVar "length") (EUnOp "!" (EFieldAccess (EVar "state") "chEntries"))) (EApp (EVar "length") (EVar "chosen")))) (fa "scReached" (EVar "reached")) (fa "scUnreached" (EVar "unreached")))))))
(DTypeSig false "entryFor" (TyFun (TyCon "Graph") (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Entry")))))))
(DFunDef false "entryFor" ((PVar "graph") (PVar "own") (PVar "changed") (PVar "path")) (EBlock (DoLet false false (PVar "read") (EApp (EApp (EVar "loadedBy") (EVar "graph")) (EVar "path"))) (DoLet false false (PVar "held") (EApp (EVar "setOf") (EVar "read"))) (DoLet false false (PVar "importers") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "file")) (EApp (EApp (EVar "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (EBinOp "::" (EVar "file") (EApp (EApp (EVar "importedBy") (EVar "importers")) (EVar "p")))) (EVar "importers")))) (EApp (EApp (EFieldAccess (EVar "graph") "grReads") (EVar "path")) (EVar "file"))))) (EVar "read"))) (DoLet false true (PVar "isAlike") (ELam ((PVar "p")) (EBinOp "||" (EApp (EVar "not") (EBinOp "||" (EApp (EFieldAccess (EVar "graph") "grIsHome") (EApp (EVar "dirOf") (EVar "p"))) (EApp (EFieldAccess (EVar "graph") "grIsHome") (EApp (EVar "dirOf") (EVar "path"))))) (EApp (EApp (EVar "all") (ELam ((PVar "file")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "file")) (EVar "held"))))) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EApp (EVar "own") (EVar "p"))))))) (DoExpr (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "p")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "held"))))) (EVar "changed")) (arm (PList) () (EVar "None")) (arm (PVar "hit") () (EBlock (DoLet false false (PVar "leading") (EApp (EApp (EVar "closure") (EApp (EVar "importedBy") (EVar "importers"))) (EVar "hit"))) (DoExpr (EApp (EVar "Some") (ERecordCreate "Entry" ((fa "enPath" (EVar "path")) (fa "enCovers" (EVar "leading")) (fa "enAlike" (EApp (EApp (EVar "filter") (EVar "isAlike")) (EVar "leading"))) (fa "enWeight" (EApp (EFieldAccess (EVar "graph") "grWeight") (EVar "path")))))))))))))
(DData Private "Entry" () ((variant "Entry" (ConNamed (field "enPath" (TyCon "String")) (field "enCovers" (TyApp (TyCon "List") (TyCon "String"))) (field "enAlike" (TyApp (TyCon "List") (TyCon "String"))) (field "enWeight" (TyCon "Int"))))) ())
(DData Private "Chosen" () ((variant "Chosen" (ConNamed (field "chLeft" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "chDone" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "chSettled" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "chEntries" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DTypeSig false "choose" (TyFun (TyCon "Chosen") (TyFun (TyCon "Entry") (TyCon "Unit"))))
(DFunDef false "choose" ((PVar "state") (PVar "e")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "chEntries")) (EBinOp "::" (EFieldAccess (EVar "e") "enPath") (EUnOp "!" (EFieldAccess (EVar "state") "chEntries"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "chLeft")) (EBinOp "-" (EUnOp "!" (EFieldAccess (EVar "state") "chLeft")) (EFieldAccess (EVar "e") "enWeight")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EFieldAccess (EVar "state") "chDone")))) (EFieldAccess (EVar "e") "enCovers"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EFieldAccess (EVar "state") "chSettled")))) (EFieldAccess (EVar "e") "enAlike")))))
(DTypeSig false "coverChanged" (TyFun (TyCon "Chosen") (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "coverChanged" ((PVar "state") (PVar "entries") (PVar "changed")) (ELetGroup ((lgb "go" (clause (PWild) (EBlock (DoLet false false (PVar "left") (EApp (EVar "setOf") (EApp (EApp (EVar "filter") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "p")) (EFieldAccess (EVar "state") "chDone"))))) (EVar "changed")))) (DoExpr (EMatch (EApp (EApp (EVar "sortOn") (EVar "fst")) (EApp (EApp (EVar "filterMap") (EApp (EVar "rankOf") (ELam ((PVar "p")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "left")))))) (EVar "entries"))) (arm (PList) () (ELit LUnit)) (arm (PCons (PTuple PWild (PVar "e")) PWild) () (EBlock (DoExpr (EApp (EApp (EVar "choose") (EVar "state")) (EVar "e"))) (DoExpr (EApp (EVar "go") (ELit LUnit))))))))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig false "rankOf" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "Entry") (TyApp (TyCon "Option") (TyTuple (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "String")) (TyCon "Entry"))))))
(DFunDef false "rankOf" ((PVar "isLeft") (PVar "e")) (EBlock (DoLet false false (PVar "reached") (EApp (EApp (EVar "count") (EVar "isLeft")) (EFieldAccess (EVar "e") "enCovers"))) (DoLet false false (PVar "plain") (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "subjectOf") (EVar "isLeft")) (EFieldAccess (EVar "e") "enPath"))) (ELit (LInt 1)) (ELit (LInt 0)))) (DoExpr (EIf (EBinOp "==" (EVar "reached") (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (ETuple (ETuple (EBinOp "-" (ELit (LInt 0)) (EVar "reached")) (EVar "plain") (EFieldAccess (EVar "e") "enWeight") (EFieldAccess (EVar "e") "enPath")) (EVar "e")))))))
(DTypeSig false "brings" (TyFun (TyCon "Chosen") (TyFun (TyCon "Entry") (TyCon "Bool"))))
(DFunDef false "brings" ((PVar "state") (PVar "e")) (EApp (EApp (EVar "any") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "p")) (EFieldAccess (EVar "state") "chSettled"))))) (EFieldAccess (EVar "e") "enAlike")))
(DTypeSig false "coverWithin" (TyFun (TyCon "Chosen") (TyFun (TyCon "Entry") (TyCon "Unit"))))
(DFunDef false "coverWithin" ((PVar "state") (PVar "e")) (EIf (EBinOp "&&" (EApp (EApp (EVar "brings") (EVar "state")) (EVar "e")) (EBinOp "<=" (EFieldAccess (EVar "e") "enWeight") (EUnOp "!" (EFieldAccess (EVar "state") "chLeft")))) (EApp (EApp (EVar "choose") (EVar "state")) (EVar "e")) (ELit LUnit)))
(DTypeSig false "setOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "setOf" ((PVar "xs")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "x")) (EApp (EApp (EApp (EVar "hmSet") (EVar "x")) (ELit LUnit)) (EVar "table")))) (EVar "xs"))) (DoExpr (EVar "table"))))
(DData Private "Side" () ((variant "Side" (ConNamed (field "sdFindings" (TyApp (TyCon "List") (TyCon "Finding"))) (field "sdRead" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "sdUntyped" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "sdWaiting" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "checkChange" (TyFun (TyCon "Toolchain") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Int") (TyFun (TyCon "Matching") (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyEffect ("IO") None (TyCon "ChangeCheck"))))))))
(DFunDef false "checkChange" ((PVar "toolchain") (PVar "snap") (PVar "limit") (PVar "matching") (PVar "edits")) (EBlock (DoLet false false (PVar "changed") (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "fePath"))) (EVar "edits"))) (DoLet false false (PVar "graph") (EApp (EApp (EVar "graphOf") (EFieldAccess (EVar "toolchain") "tcStdlibDir")) (EVar "snap"))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EVar "scopeIn") (EVar "graph")) (EVar "limit")) (EVar "changed"))) (DoLet false false (PVar "profile") (EApp (EApp (EVar "projectProfile") (EVar "toolchain")) (EApp (EVar "snapshotRoot") (EVar "snap")))) (DoLet false false (PVar "texts") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "e")) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "e") "fePath")) (EFieldAccess (EVar "e") "feAfter")) (EVar "texts")))) (EVar "edits"))) (DoLet false false (PVar "parses") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "check") (EApp (EApp (EApp (EVar "checkEntry") (EVar "toolchain")) (EVar "snap")) (EVar "parses"))) (DoLet false false (PVar "before") (EApp (EApp (EApp (EVar "sideOf") (EVar "graph")) (EFieldAccess (EVar "scope") "scEntries")) (ELam ((PVar "entry")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "checkedOnce") (EVar "snap")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EVar "profile")))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString "")))) (ELam ((PLit LUnit)) (EApp (EApp (EVar "check") (EApp (EVar "sourceText") (EVar "snap"))) (EVar "entry")))))))) (DoLet false true (PVar "textAfter") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "texts")) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "Some") (EVar "text"))) (arm (PCon "None") () (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path")))))) (DoLet false false (PVar "after") (EApp (EApp (EApp (EVar "sideOf") (EVar "graph")) (EFieldAccess (EVar "scope") "scEntries")) (EBinOp "<<" (EVar "Some") (EApp (EVar "check") (EVar "textAfter"))))) (DoLet false false (PVar "found") (EApp (EApp (EApp (EVar "deltaOf") (EVar "matching")) (EFieldAccess (EVar "before") "sdFindings")) (EFieldAccess (EVar "after") "sdFindings"))) (DoLet false true (PVar "isUnknown") (ELam ((PVar "f")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "f") "fdFile")) (EFieldAccess (EVar "after") "sdUntyped"))))) (DoLet false false (PVar "read") (EApp (EApp (EVar "filter") (EApp (EVar "isProjectFile") (EVar "snap"))) (EApp (EVar "H.keys") (EFieldAccess (EVar "before") "sdRead")))) (DoLet false true (PVar "isMissing") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "table")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "table"))))) (EListLit (EFieldAccess (EVar "before") "sdRead") (EFieldAccess (EVar "before") "sdUntyped") (EFieldAccess (EVar "after") "sdRead") (EFieldAccess (EVar "after") "sdUntyped")))))) (DoExpr (ERecordCreate "ChangeCheck" ((fa "ccDelta" (ERecordUpdate (EVar "found") ((fa "dlGone" (EApp (EApp (EVar "filter") (EBinOp "<<" (EVar "not") (EVar "isUnknown"))) (EFieldAccess (EVar "found") "dlGone")))))) (fa "ccUnknown" (EApp (EApp (EVar "filter") (EVar "isUnknown")) (EFieldAccess (EVar "found") "dlGone"))) (fa "ccEntries" (EFieldAccess (EVar "scope") "scEntries")) (fa "ccChecked" (EApp (EVar "sort") (EVar "read"))) (fa "ccUnchecked" (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EFieldAccess (EVar "scope") "scUnreached") (EApp (EApp (EVar "filter") (EVar "isMissing")) (EFieldAccess (EVar "scope") "scReached")))))) (fa "ccUntypedBefore" (EApp (EVar "sort") (EApp (EVar "H.keys") (EFieldAccess (EVar "before") "sdUntyped")))) (fa "ccUntypedAfter" (EApp (EVar "sort") (EApp (EVar "H.keys") (EFieldAccess (EVar "after") "sdUntyped")))) (fa "ccLeft" (EFieldAccess (EVar "scope") "scLeft")) (fa "ccProfile" (EVar "profile")))))))
(DData Public "ScopeCheck" () ((variant "ScopeCheck" (ConNamed (field "skFindings" (TyApp (TyCon "List") (TyCon "Finding"))) (field "skEntries" (TyApp (TyCon "List") (TyCon "String"))) (field "skWaiting" (TyCon "Int")) (field "skLeft" (TyCon "Int")) (field "skChecked" (TyApp (TyCon "List") (TyCon "String"))) (field "skDependents" (TyApp (TyCon "List") (TyCon "String"))) (field "skUnchecked" (TyApp (TyCon "List") (TyCon "String"))) (field "skUntyped" (TyApp (TyCon "List") (TyCon "String"))) (field "skProfile" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig true "checkScope" (TyFun (TyCon "Toolchain") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "ScopeCheck"))))))))
(DFunDef false "checkScope" ((PVar "toolchain") (PVar "snap") (PVar "limit") (PVar "mayStart") (PVar "files")) (EBlock (DoLet false false (PVar "graph") (EApp (EApp (EVar "graphOf") (EFieldAccess (EVar "toolchain") "tcStdlibDir")) (EVar "snap"))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EVar "scopeIn") (EVar "graph")) (EVar "limit")) (EVar "files"))) (DoLet false false (PVar "profile") (EApp (EApp (EVar "projectProfile") (EVar "toolchain")) (EApp (EVar "snapshotRoot") (EVar "snap")))) (DoLet false false (PVar "check") (EApp (EApp (EApp (EApp (EVar "checkEntry") (EVar "toolchain")) (EVar "snap")) (EApp (EVar "Ref") (EVar "omEmpty"))) (EApp (EVar "sourceText") (EVar "snap")))) (DoLet false false (PVar "needed") (EApp (EVar "setOf") (EApp (EApp (EVar "take") (EFieldAccess (EVar "scope") "scNeeded")) (EFieldAccess (EVar "scope") "scEntries")))) (DoLet false false (PVar "side") (EApp (EApp (EApp (EVar "sideOf") (EVar "graph")) (EFieldAccess (EVar "scope") "scEntries")) (ELam ((PVar "entry")) (EBlock (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EVar "profile")))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "entry")) (EVar "needed"))) (EApp (EApp (EVar "wasChecked") (EVar "snap")) (EVar "key"))) (EApp (EVar "mayStart") (ELit LUnit))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "checkedOnce") (EVar "snap")) (EVar "key")) (ELam ((PLit LUnit)) (EApp (EVar "check") (EVar "entry"))))) (EVar "None"))))))) (DoLet false false (PVar "asked") (EApp (EVar "setOf") (EVar "files"))) (DoLet false true (PVar "isRead") (ELam ((PVar "p")) (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "p")) (EFieldAccess (EVar "side") "sdRead"))) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "p")) (EFieldAccess (EVar "side") "sdUntyped")))))) (DoExpr (ERecordCreate "ScopeCheck" ((fa "skFindings" (EFieldAccess (EVar "side") "sdFindings")) (fa "skEntries" (EFieldAccess (EVar "scope") "scEntries")) (fa "skWaiting" (EApp (EVar "length") (EFieldAccess (EVar "side") "sdWaiting"))) (fa "skLeft" (EFieldAccess (EVar "scope") "scLeft")) (fa "skChecked" (EApp (EVar "sort") (EApp (EApp (EVar "filter") (EApp (EVar "isProjectFile") (EVar "snap"))) (EApp (EVar "H.keys") (EFieldAccess (EVar "side") "sdRead"))))) (fa "skDependents" (EApp (EApp (EVar "filter") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "asked"))))) (EApp (EApp (EVar "closure") (EApp (EVar "importedBy") (EFieldAccess (EVar "graph") "grImporters"))) (EVar "files")))) (fa "skUnchecked" (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EFieldAccess (EVar "scope") "scUnreached") (EApp (EApp (EVar "filter") (EBinOp "<<" (EVar "not") (EVar "isRead"))) (EFieldAccess (EVar "scope") "scReached")))))) (fa "skUntyped" (EApp (EVar "sort") (EApp (EVar "H.keys") (EFieldAccess (EVar "side") "sdUntyped")))) (fa "skProfile" (EVar "profile")))))))
(DTypeSig false "isProjectFile" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isProjectFile" ((PVar "snap")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "setOf") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scPath"))) (EApp (EVar "projectSources") (EVar "snap"))))) (DoExpr (ELam ((PVar "path")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "own")))))))
(DTypeSig false "projectProfile" (TyFun (TyCon "Toolchain") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "projectProfile" ((PVar "toolchain") (PVar "root")) (EMatch (EApp (EApp (EVar "carryManifestProfile") (EFieldAccess (EVar "toolchain") "tcStdlibDir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/main.mdk")))) (arm (PCon "Ok" (PLit LUnit)) () (EApp (EApp (EVar "map") (EVar "profileName")) (EUnOp "!" (EVar "selectedProfile")))) (arm (PCon "Err" PWild) () (EVar "None"))))
(DTypeSig false "sideOf" (TyFun (TyCon "Graph") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Checked")))) (TyEffect ("IO") None (TyCon "Side"))))))
(DFunDef false "sideOf" ((PVar "graph") (PVar "entries") (PVar "check")) (EBlock (DoLet false false (PVar "side") (ERecordCreate "Side" ((fa "sdFindings" (EListLit)) (fa "sdRead" (EApp (EVar "hmNew") (ELit LUnit))) (fa "sdUntyped" (EApp (EVar "hmNew") (ELit LUnit))) (fa "sdWaiting" (EListLit))))) (DoLet false false (PVar "seen") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "waiting") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "findings") (EApp (EApp (EVar "flatMap") (ELam ((PVar "entry")) (EMatch (EApp (EVar "check") (EVar "entry")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "waiting")) (EBinOp "::" (EVar "entry") (EUnOp "!" (EVar "waiting"))))) (DoExpr (EListLit)))) (arm (PCon "Some" (PTuple (PVar "loaded") (PVar "found"))) () (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "p") PWild)) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EFieldAccess (EVar "side") "sdRead")))) (EVar "found"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EFieldAccess (EVar "side") "sdUntyped")))) (EIf (EVar "loaded") (EApp (EApp (EApp (EVar "untypedAmong") (EVar "graph")) (EVar "entry")) (EVar "found")) (EApp (EApp (EVar "loadedBy") (EVar "graph")) (EVar "entry"))))) (DoExpr (EApp (EApp (EVar "filter") (EApp (EVar "isFirst") (EVar "seen"))) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "file") (PVar "diags"))) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (ERecordCreate "Finding" ((fa "fdFile" (EVar "file")) (fa "fdDiag" (EVar "d")))))) (EVar "diags")))) (EVar "found"))))))))) (EVar "entries"))) (DoExpr (ERecordUpdate (EVar "side") ((fa "sdFindings" (EVar "findings")) (fa "sdWaiting" (EApp (EVar "reverse") (EUnOp "!" (EVar "waiting")))))))))
(DTypeSig false "isFirst" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Finding") (TyCon "Bool"))))
(DFunDef false "isFirst" ((PVar "seen") (PVar "f")) (EBlock (DoLet false false (PCon "Diag" PWild (PVar "code") (PVar "message") (PVar "loc") PWild PWild) (EFieldAccess (EVar "f") "fdDiag")) (DoLet false false (PVar "place") (EMatch (EVar "loc") (arm (PCon "Some" (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sl"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "sc"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "el"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "ec"))) (ELit (LString "")))) (arm (PCon "None") () (ELit (LString "-"))))) (DoLet false false (PVar "mark") (EIf (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")) (ELit (LString "error")) (ELit (LString "warning")))) (DoLet false false (PVar "key") (EApp (EApp (EVar "joinWith") (ELit (LString "\t"))) (EListLit (EFieldAccess (EVar "f") "fdFile") (EVar "place") (EVar "mark") (EApp (EVar "diagIdText") (EVar "code")) (EVar "message")))) (DoLet false false (PVar "first") (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "key")) (EVar "seen")))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "key")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EVar "first"))))
(DTypeSig false "untypedAmong" (TyFun (TyCon "Graph") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "untypedAmong" ((PVar "graph") (PVar "entry") (PVar "found")) (EBlock (DoLet false false (PVar "unresolved") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "file") (PVar "diags"))) (EIf (EApp (EApp (EVar "any") (EVar "isResolveError")) (EVar "diags")) (EApp (EVar "Some") (EVar "file")) (EVar "None")))) (EVar "found"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "unresolved")) (EListLit) (EBlock (DoLet false false (PVar "importers") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "file") PWild)) (EApp (EApp (EVar "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (EBinOp "::" (EVar "file") (EApp (EApp (EVar "importedBy") (EVar "importers")) (EVar "p")))) (EVar "importers")))) (EApp (EApp (EFieldAccess (EVar "graph") "grReads") (EVar "entry")) (EVar "file"))))) (EVar "found"))) (DoExpr (EApp (EApp (EVar "closure") (EApp (EVar "importedBy") (EVar "importers"))) (EVar "unresolved"))))))))
(DTypeSig false "isResolveError" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isResolveError" ((PAs "d" (PCon "Diag" PWild (PVar "code") PWild PWild PWild PWild))) (EBinOp "&&" (EApp (EVar "diagIsError") (EVar "d")) (EBinOp "==" (EApp (EVar "diagIdKind") (EVar "code")) (ELit (LString "resolve")))))
(DTypeSig false "checkEntry" (TyFun (TyCon "Toolchain") (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Checked"))))))))
(DFunDef false "checkEntry" ((PVar "toolchain") (PVar "snap") (PVar "parses") (PVar "textAt") (PVar "entry")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "toolchain") "tcStdlibDir")) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "entry"))) (DoLet false true (PVar "read") (ELam ((PVar "path")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "pathInSnapshot") (EVar "snap")) (EVar "path"))) (EVar "textAt")))) (DoLet false true (PVar "owned") (ELam ((PVar "mods")) (EBlock (DoLet false false (PTuple (PVar "flat") (PVar "names")) (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EVar "entry")) (EVar "roots")) (EVar "stdlibDir")) (EApp (EApp (EVar "map") (EVar "dropPathTriple")) (EVar "mods")))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "flat")) (EVar "names")) (EVar "omEmpty")))))) (DoLet false false (PVar "load") (ERecordUpdate (EApp (EApp (EApp (EApp (EApp (EVar "freshLoad") (EVar "read")) (EVar "entry")) (EVar "roots")) (EFieldAccess (EVar "toolchain") "tcRuntimeSrc")) (EFieldAccess (EVar "toolchain") "tcCoreSrc")) ((fa "plParseCache" (EVar "parses")) (fa "plFacts" (EApp (EVar "Some") (EVar "owned")))))) (DoLet false false (PVar "analysis") (EApp (EApp (EVar "analyzeProjectResolved") (EApp (EVar "stdlibExportsReader") (EVar "stdlibDir"))) (EApp (EApp (EVar "checkQuery") (EVar "load")) (EVar "stdlibDir")))) (DoLet false false (PVar "judged") (EApp (EApp (EApp (EApp (EApp (EVar "withTargetRefusal") (EFieldAccess (EVar "toolchain") "tcRuntimeSrc")) (EFieldAccess (EVar "toolchain") "tcCoreSrc")) (EVar "entry")) (EFieldAccess (EVar "analysis") "paDrive")) (EFieldAccess (EVar "analysis") "paDiags"))) (DoLet false false (PVar "found") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "path") (PVar "diags"))) (ETuple (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "pathInSnapshot") (EVar "snap")) (EVar "path"))) (EVar "diags")))) (EVar "judged"))) (DoLet false false (PVar "clean") (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PTuple PWild (PVar "diags"))) (EApp (EApp (EVar "any") (EVar "diagIsError")) (EVar "diags")))) (EVar "found")))) (DoLet false false (PVar "shape") (EMatch (EApp (EApp (EVar "andThen") (EApp (EVar "textAt") (EVar "entry"))) (EBinOp ">>" (EVar "parseLocatedResult") (EVar "toOption"))) (arm (PCon "Some" (PVar "decls")) ((GBool (EVar "clean"))) (EListLit (ETuple (EVar "entry") (EApp (EApp (EApp (EApp (EVar "mainShapeWarnings") (EListLit)) (EListLit)) (EListLit)) (EVar "decls"))))) (arm PWild () (EListLit)))) (DoExpr (ETuple (EApp (EVar "isSome") (EFieldAccess (EVar "analysis") "paKeyed")) (EBinOp "++" (EVar "found") (EVar "shape"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" true) (mem "diagIdKind" false) (mem "diagIdText" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "ProjectLoad" true) (mem "analyzeProjectResolved" false) (mem "checkQuery" false) (mem "diagIsError" false) (mem "freshLoad" false) (mem "mainShapeWarnings" false) (mem "stdlibExportsReader" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "dropPathTriple" false) (mem "readDeps" false) (mem "stdlibOwnership" false) (mem "targetSearchRoots" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryManifestProfile" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "Loc" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseLocatedResult" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseAlias ("hash_map") "H"))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "reverse" false) (mem "sort" false) (mem "sortOn" false) (mem "take" false) (mem "unique" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "replaceAll" false) (mem "split" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Checked" false) (mem "Snapshot" false) (mem "Source" true) (mem "checkedOnce" false) (mem "importsByModule" false) (mem "pathInSnapshot" false) (mem "projectSources" false) (mem "snapshotRoot" false) (mem "sourceText" false) (mem "wasChecked" false) (mem "writtenImports" false))))
(DUse false (UseGroup ("tools" "diagnostic_delta") ((mem "Delta" true) (mem "Finding" true) (mem "Matching" false) (mem "deltaOf" false))))
(DUse false (UseGroup ("tools" "target_gate") ((mem "withTargetRefusal" false))))
(DUse false (UseGroup ("tools" "text_edits") ((mem "FileEdit" true))))
(DUse false (UseGroup ("types" "target_profile") ((mem "profileName" false) (mem "selectedProfile" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "driveInputsFor" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveInputs" true))))
(DData Public "Toolchain" () ((variant "Toolchain" (ConNamed (field "tcStdlibDir" (TyCon "String")) (field "tcRuntimeSrc" (TyCon "String")) (field "tcCoreSrc" (TyCon "String"))))) ())
(DData Public "ChangeCheck" () ((variant "ChangeCheck" (ConNamed (field "ccDelta" (TyCon "Delta")) (field "ccUnknown" (TyApp (TyCon "List") (TyCon "Finding"))) (field "ccEntries" (TyApp (TyCon "List") (TyCon "String"))) (field "ccChecked" (TyApp (TyCon "List") (TyCon "String"))) (field "ccUnchecked" (TyApp (TyCon "List") (TyCon "String"))) (field "ccUntypedBefore" (TyApp (TyCon "List") (TyCon "String"))) (field "ccUntypedAfter" (TyApp (TyCon "List") (TyCon "String"))) (field "ccLeft" (TyCon "Int")) (field "ccProfile" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DData Private "Graph" () ((variant "Graph" (ConNamed (field "grImporters" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "grReads" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "grIsHome" (TyFun (TyCon "String") (TyCon "Bool"))) (field "grWeight" (TyFun (TyCon "String") (TyCon "Int")))))) ())
(DTypeSig false "graphOf" (TyFun (TyCon "String") (TyFun (TyCon "Snapshot") (TyEffect ("IO") None (TyCon "Graph")))))
(DFunDef false "graphOf" ((PVar "stdlibDir") (PVar "snap")) (EBlock (DoLet false false (PVar "sources") (EApp (EVar "projectSources") (EVar "snap"))) (DoLet false false (PVar "root") (EApp (EVar "snapshotRoot") (EVar "snap"))) (DoLet false false (PVar "files") (EApp (EVar "setOf") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scPath"))) (EVar "sources")))) (DoLet false false (PVar "homes") (EApp (EVar "unique") (EBinOp "::" (EVar "root") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EVar "dirOf") (EFieldAccess (EVar "s") "scPath")))) (EVar "sources"))))) (DoLet false false (PVar "shared") (EIf (EBinOp "||" (EBinOp "==" (EVar "root") (EVar "stdlibDir")) (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka.toml"))))) (EListLit (EVar "root")) (EListLit))) (DoLet false false (PVar "packages") (EApp (EVar "setOf") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "readDeps") (EVar "root"))))) (DoLet false true (PVar "isFile") (ELam ((PVar "path")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "files"))))) (DoLet false false (PVar "importsOf") (ELam ((PVar "path")) (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "filter") (ELam ((PVar "m")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EApp (EVar "firstSegment") (EVar "m"))) (EVar "packages")))))) (EApp (EApp (EVar "writtenImports") (EVar "snap")) (EVar "path"))))) (DoLet false true (PVar "subject") (ELam ((PVar "path")) (EApp (EMethodRef "toList") (EApp (EApp (EVar "subjectOf") (EVar "isFile")) (EVar "path"))))) (DoLet false false (PVar "spellings") (EApp (EVar "unique") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "s")) (EApp (EApp (EDictApp "flatMap") (EVar "identity")) (EApp (EVar "importsOf") (EFieldAccess (EVar "s") "scPath"))))) (EVar "sources")))) (DoLet false true (PVar "heldIn") (ELam ((PVar "dir")) (EApp (EApp (EMethodRef "filter") (EVar "isFile")) (EApp (EApp (EMethodRef "map") (EApp (EVar "fileOfImport") (EVar "dir"))) (EVar "spellings"))))) (DoLet false false (PVar "homeKey") (EApp (EVar "remembered") (ELam ((PVar "home")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "home")))) (EVar "shared")) (ELit (LString "")) (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EVar "heldIn") (EVar "home"))))))) (DoLet false true (PVar "reads") (ELam ((PVar "dirs")) (ELam ((PVar "path")) (EBlock (DoLet false true (PVar "here") (ELam ((PVar "m")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "dir")) (EApp (EApp (EVar "fileOfImport") (EVar "dir")) (EVar "m")))) (EVar "dirs")))) (DoExpr (EApp (EVar "unique") (EBinOp "++" (EApp (EVar "subject") (EVar "path")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "ms")) (EApp (EApp (EDictApp "find") (EVar "isFile")) (EApp (EApp (EDictApp "flatMap") (EVar "here")) (EVar "ms"))))) (EApp (EVar "importsOf") (EVar "path")))))))))) (DoLet false false (PVar "readsOf") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "places") (EApp (EVar "remembered") (ELam ((PVar "m")) (EApp (EVar "unique") (EApp (EApp (EMethodRef "filter") (EVar "isFile")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "dir")) (EApp (EApp (EVar "fileOfImport") (EVar "dir")) (EVar "m")))) (EVar "homes"))))))) (DoLet false false (PVar "importers") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "s")) (EApp (EApp (EDictApp "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (EBinOp "::" (EFieldAccess (EVar "s") "scPath") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "importers"))))) (EVar "importers")))) (EApp (EVar "unique") (EBinOp "++" (EApp (EVar "subject") (EFieldAccess (EVar "s") "scPath")) (EApp (EApp (EDictApp "flatMap") (EVar "places")) (EApp (EApp (EDictApp "flatMap") (EVar "identity")) (EApp (EVar "importsOf") (EFieldAccess (EVar "s") "scPath"))))))))) (EVar "sources"))) (DoLet false false (PVar "modules") (EApp (EVar "importsByModule") (EVar "snap"))) (DoLet false false (PVar "moduleOf") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "s") "scPath")) (EFieldAccess (EVar "s") "scModule")) (EVar "moduleOf")))) (EVar "sources"))) (DoExpr (ERecordCreate "Graph" ((fa "grImporters" (EVar "importers")) (fa "grReads" (ELam ((PVar "entry")) (EBlock (DoLet false false (PVar "home") (EApp (EVar "dirOf") (EVar "entry"))) (DoLet false false (PVar "key") (EApp (EVar "homeKey") (EVar "home"))) (DoExpr (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "isEntry") (EBinOp "==" (EVar "path") (EVar "entry"))) (DoExpr (EApp (EApp (EApp (EVar "rememberedIn") (EVar "readsOf")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EIf (EVar "isEntry") (ELit (LString "1")) (ELit (LString "0"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "")))) (ELam ((PLit LUnit)) (EApp (EApp (EVar "reads") (EIf (EVar "isEntry") (EBinOp "::" (EVar "home") (EVar "shared")) (EBinOp "++" (EVar "shared") (EListLit (EVar "home"))))) (EVar "path"))))))))))) (fa "grIsHome" (ELam ((PVar "home")) (EBinOp "/=" (EApp (EVar "homeKey") (EVar "home")) (ELit (LString ""))))) (fa "grWeight" (ELam ((PVar "path")) (EApp (EMethodRef "length") (EApp (EApp (EVar "closure") (EApp (EVar "importedBy") (EVar "modules"))) (EBinOp "++" (EApp (EMethodRef "toList") (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "moduleOf"))) (EListLit (ELit (LString "core")))))))))))))
(DTypeSig false "importedBy" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "importedBy" ((PVar "table") (PVar "x")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "x")) (EVar "table"))))
(DTypeSig false "firstSegment" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstSegment" ((PVar "spelling")) (EApp (EApp (EVar "optionOr") (EVar "spelling")) (EApp (EVar "head") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "spelling")))))
(DTypeSig false "fileOfImport" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "fileOfImport" ((PVar "dir") (PVar "spelling")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "."))) (ELit (LString "/"))) (EVar "spelling")))) (ELit (LString ".mdk"))))
(DTypeSig false "remembered" (TyFun (TyFun (TyCon "String") (TyVar "a")) (TyFun (TyCon "String") (TyVar "a"))))
(DFunDef false "remembered" ((PVar "f")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (ELam ((PVar "x")) (EApp (EApp (EApp (EVar "rememberedIn") (EVar "table")) (EVar "x")) (ELam ((PLit LUnit)) (EApp (EVar "f") (EVar "x"))))))))
(DTypeSig false "rememberedIn" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyVar "a")) (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyVar "a")) (TyVar "a")))))
(DFunDef false "rememberedIn" ((PVar "table") (PVar "key") (PVar "make")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "key")) (EVar "table")) (arm (PCon "Some" (PVar "held")) () (EVar "held")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "value") (EApp (EVar "make") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "key")) (EVar "value")) (EVar "table"))) (DoExpr (EVar "value"))))))
(DTypeSig false "subjectOf" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "subjectOf" ((PVar "exists") (PVar "path")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "path")) (EBlock (DoLet false false (PVar "subject") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "path")) (ELit (LInt 9)))) (EVar "path")))) (ELit (LString ".mdk")))) (DoExpr (EIf (EApp (EVar "exists") (EVar "subject")) (EApp (EVar "Some") (EVar "subject")) (EVar "None")))) (EVar "None")))
(DTypeSig false "closure" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "closure" ((PVar "next") (PVar "starts")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "order") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "visit") (EVar "next")) (EVar "seen")) (EVar "order")) (EVar "starts"))) (DoExpr (EApp (EVar "reverse") (EUnOp "!" (EVar "order"))))))
(DTypeSig false "visit" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "visit" ((PVar "next") (PVar "seen") (PVar "order")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "x") (PVar "rest"))) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "x")) (EVar "seen"))) (EApp (EVar "go") (EVar "rest")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "x")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "order"))))) (DoExpr (EApp (EVar "go") (EBinOp "++" (EApp (EVar "next") (EVar "x")) (EVar "rest"))))))))) (EVar "go")))
(DTypeSig false "loadedBy" (TyFun (TyCon "Graph") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "loadedBy" ((PVar "graph") (PVar "entry")) (EApp (EApp (EVar "closure") (EApp (EFieldAccess (EVar "graph") "grReads") (EVar "entry"))) (EListLit (EVar "entry"))))
(DData Private "Scope" () ((variant "Scope" (ConNamed (field "scEntries" (TyApp (TyCon "List") (TyCon "String"))) (field "scNeeded" (TyCon "Int")) (field "scLeft" (TyCon "Int")) (field "scReached" (TyApp (TyCon "List") (TyCon "String"))) (field "scUnreached" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "scopeIn" (TyFun (TyCon "Graph") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Scope")))))
(DFunDef false "scopeIn" ((PVar "graph") (PVar "limit") (PVar "changed")) (EBlock (DoLet false false (PVar "mayDepend") (EApp (EApp (EVar "closure") (EApp (EVar "importedBy") (EFieldAccess (EVar "graph") "grImporters"))) (EVar "changed"))) (DoLet false false (PVar "among") (EApp (EVar "setOf") (EVar "mayDepend"))) (DoLet false true (PVar "isTop") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "p")) (EBinOp "&&" (EBinOp "/=" (EVar "p") (EVar "path")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "among")))))) (EApp (EApp (EVar "importedBy") (EFieldAccess (EVar "graph") "grImporters")) (EVar "path")))))) (DoLet false false (PVar "own") (EApp (EVar "remembered") (ELam ((PVar "path")) (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EVar "loadedBy") (EVar "graph")) (EVar "path")))))) (DoLet false false (PVar "entryOf") (EApp (EApp (EApp (EVar "entryFor") (EVar "graph")) (EVar "own")) (EVar "changed"))) (DoLet false false (PVar "tops") (EApp (EApp (EMethodRef "filterMap") (EVar "entryOf")) (EApp (EApp (EMethodRef "filter") (EVar "isTop")) (EVar "mayDepend")))) (DoLet false false (PVar "settled") (EApp (EVar "setOf") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enAlike"))) (EVar "tops")))) (DoLet false false (PVar "others") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "path")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "settled"))) (EVar "None") (EBlock (DoLet false false (PVar "found") (EApp (EVar "entryOf") (EVar "path"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EVar "settled")))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enAlike"))) (EApp (EMethodRef "toList") (EVar "found"))))) (DoExpr (EVar "found")))))) (EApp (EVar "reverse") (EVar "mayDepend")))) (DoLet false false (PVar "entries") (EBinOp "++" (EVar "tops") (EVar "others"))) (DoLet false false (PVar "state") (ERecordCreate "Chosen" ((fa "chLeft" (EApp (EVar "Ref") (EVar "limit"))) (fa "chDone" (EApp (EVar "hmNew") (ELit LUnit))) (fa "chSettled" (EApp (EVar "hmNew") (ELit LUnit))) (fa "chEntries" (EApp (EVar "Ref") (EListLit)))))) (DoExpr (EApp (EApp (EApp (EVar "coverChanged") (EVar "state")) (EVar "entries")) (EVar "changed"))) (DoLet false false (PVar "needed") (EApp (EMethodRef "length") (EUnOp "!" (EFieldAccess (EVar "state") "chEntries")))) (DoLet false false (PVar "ranked") (EApp (EApp (EVar "sortOn") (ELam ((PVar "e")) (ETuple (EBinOp "-" (ELit (LInt 0)) (EApp (EMethodRef "length") (EFieldAccess (EVar "e") "enCovers"))) (EFieldAccess (EVar "e") "enPath")))) (EVar "entries"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "coverWithin") (EVar "state"))) (EVar "ranked"))) (DoLet false false (PVar "chosen") (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "state") "chEntries")))) (DoLet false false (PVar "reached") (EApp (EVar "H.keys") (EFieldAccess (EVar "state") "chDone"))) (DoLet false false (PVar "left") (EApp (EApp (EMethodRef "filter") (EApp (EVar "brings") (EVar "state"))) (EVar "entries"))) (DoLet false true (PVar "isLeft") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "p")) (EFieldAccess (EVar "state") "chDone"))))) (DoLet false false (PVar "unreached") (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enPath"))) (EVar "left")) (EApp (EApp (EMethodRef "filter") (EVar "isLeft")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enCovers"))) (EVar "entries"))))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "chLeft")) (EApp (EDictApp "sum") (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "enWeight"))) (EVar "entries"))))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "coverWithin") (EVar "state"))) (EVar "ranked"))) (DoExpr (ERecordCreate "Scope" ((fa "scEntries" (EVar "chosen")) (fa "scNeeded" (EVar "needed")) (fa "scLeft" (EBinOp "-" (EApp (EMethodRef "length") (EUnOp "!" (EFieldAccess (EVar "state") "chEntries"))) (EApp (EMethodRef "length") (EVar "chosen")))) (fa "scReached" (EVar "reached")) (fa "scUnreached" (EVar "unreached")))))))
(DTypeSig false "entryFor" (TyFun (TyCon "Graph") (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Entry")))))))
(DFunDef false "entryFor" ((PVar "graph") (PVar "own") (PVar "changed") (PVar "path")) (EBlock (DoLet false false (PVar "read") (EApp (EApp (EVar "loadedBy") (EVar "graph")) (EVar "path"))) (DoLet false false (PVar "held") (EApp (EVar "setOf") (EVar "read"))) (DoLet false false (PVar "importers") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "file")) (EApp (EApp (EDictApp "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (EBinOp "::" (EVar "file") (EApp (EApp (EVar "importedBy") (EVar "importers")) (EVar "p")))) (EVar "importers")))) (EApp (EApp (EFieldAccess (EVar "graph") "grReads") (EVar "path")) (EVar "file"))))) (EVar "read"))) (DoLet false true (PVar "isAlike") (ELam ((PVar "p")) (EBinOp "||" (EApp (EVar "not") (EBinOp "||" (EApp (EFieldAccess (EVar "graph") "grIsHome") (EApp (EVar "dirOf") (EVar "p"))) (EApp (EFieldAccess (EVar "graph") "grIsHome") (EApp (EVar "dirOf") (EVar "path"))))) (EApp (EApp (EDictApp "all") (ELam ((PVar "file")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "file")) (EVar "held"))))) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EApp (EVar "own") (EVar "p"))))))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "p")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "held"))))) (EVar "changed")) (arm (PList) () (EVar "None")) (arm (PVar "hit") () (EBlock (DoLet false false (PVar "leading") (EApp (EApp (EVar "closure") (EApp (EVar "importedBy") (EVar "importers"))) (EVar "hit"))) (DoExpr (EApp (EVar "Some") (ERecordCreate "Entry" ((fa "enPath" (EVar "path")) (fa "enCovers" (EVar "leading")) (fa "enAlike" (EApp (EApp (EMethodRef "filter") (EVar "isAlike")) (EVar "leading"))) (fa "enWeight" (EApp (EFieldAccess (EVar "graph") "grWeight") (EVar "path")))))))))))))
(DData Private "Entry" () ((variant "Entry" (ConNamed (field "enPath" (TyCon "String")) (field "enCovers" (TyApp (TyCon "List") (TyCon "String"))) (field "enAlike" (TyApp (TyCon "List") (TyCon "String"))) (field "enWeight" (TyCon "Int"))))) ())
(DData Private "Chosen" () ((variant "Chosen" (ConNamed (field "chLeft" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "chDone" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "chSettled" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "chEntries" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DTypeSig false "choose" (TyFun (TyCon "Chosen") (TyFun (TyCon "Entry") (TyCon "Unit"))))
(DFunDef false "choose" ((PVar "state") (PVar "e")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "chEntries")) (EBinOp "::" (EFieldAccess (EVar "e") "enPath") (EUnOp "!" (EFieldAccess (EVar "state") "chEntries"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "chLeft")) (EBinOp "-" (EUnOp "!" (EFieldAccess (EVar "state") "chLeft")) (EFieldAccess (EVar "e") "enWeight")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EFieldAccess (EVar "state") "chDone")))) (EFieldAccess (EVar "e") "enCovers"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EFieldAccess (EVar "state") "chSettled")))) (EFieldAccess (EVar "e") "enAlike")))))
(DTypeSig false "coverChanged" (TyFun (TyCon "Chosen") (TyFun (TyApp (TyCon "List") (TyCon "Entry")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "coverChanged" ((PVar "state") (PVar "entries") (PVar "changed")) (ELetGroup ((lgb "go" (clause (PWild) (EBlock (DoLet false false (PVar "left") (EApp (EVar "setOf") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "p")) (EFieldAccess (EVar "state") "chDone"))))) (EVar "changed")))) (DoExpr (EMatch (EApp (EApp (EVar "sortOn") (EVar "fst")) (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "rankOf") (ELam ((PVar "p")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "left")))))) (EVar "entries"))) (arm (PList) () (ELit LUnit)) (arm (PCons (PTuple PWild (PVar "e")) PWild) () (EBlock (DoExpr (EApp (EApp (EVar "choose") (EVar "state")) (EVar "e"))) (DoExpr (EApp (EVar "go") (ELit LUnit))))))))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig false "rankOf" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "Entry") (TyApp (TyCon "Option") (TyTuple (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "String")) (TyCon "Entry"))))))
(DFunDef false "rankOf" ((PVar "isLeft") (PVar "e")) (EBlock (DoLet false false (PVar "reached") (EApp (EApp (EDictApp "count") (EVar "isLeft")) (EFieldAccess (EVar "e") "enCovers"))) (DoLet false false (PVar "plain") (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "subjectOf") (EVar "isLeft")) (EFieldAccess (EVar "e") "enPath"))) (ELit (LInt 1)) (ELit (LInt 0)))) (DoExpr (EIf (EBinOp "==" (EVar "reached") (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (ETuple (ETuple (EBinOp "-" (ELit (LInt 0)) (EVar "reached")) (EVar "plain") (EFieldAccess (EVar "e") "enWeight") (EFieldAccess (EVar "e") "enPath")) (EVar "e")))))))
(DTypeSig false "brings" (TyFun (TyCon "Chosen") (TyFun (TyCon "Entry") (TyCon "Bool"))))
(DFunDef false "brings" ((PVar "state") (PVar "e")) (EApp (EApp (EDictApp "any") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "p")) (EFieldAccess (EVar "state") "chSettled"))))) (EFieldAccess (EVar "e") "enAlike")))
(DTypeSig false "coverWithin" (TyFun (TyCon "Chosen") (TyFun (TyCon "Entry") (TyCon "Unit"))))
(DFunDef false "coverWithin" ((PVar "state") (PVar "e")) (EIf (EBinOp "&&" (EApp (EApp (EVar "brings") (EVar "state")) (EVar "e")) (EBinOp "<=" (EFieldAccess (EVar "e") "enWeight") (EUnOp "!" (EFieldAccess (EVar "state") "chLeft")))) (EApp (EApp (EVar "choose") (EVar "state")) (EVar "e")) (ELit LUnit)))
(DTypeSig false "setOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "setOf" ((PVar "xs")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "x")) (EApp (EApp (EApp (EVar "hmSet") (EVar "x")) (ELit LUnit)) (EVar "table")))) (EVar "xs"))) (DoExpr (EVar "table"))))
(DData Private "Side" () ((variant "Side" (ConNamed (field "sdFindings" (TyApp (TyCon "List") (TyCon "Finding"))) (field "sdRead" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "sdUntyped" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "sdWaiting" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "checkChange" (TyFun (TyCon "Toolchain") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Int") (TyFun (TyCon "Matching") (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyEffect ("IO") None (TyCon "ChangeCheck"))))))))
(DFunDef false "checkChange" ((PVar "toolchain") (PVar "snap") (PVar "limit") (PVar "matching") (PVar "edits")) (EBlock (DoLet false false (PVar "changed") (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "fePath"))) (EVar "edits"))) (DoLet false false (PVar "graph") (EApp (EApp (EVar "graphOf") (EFieldAccess (EVar "toolchain") "tcStdlibDir")) (EVar "snap"))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EVar "scopeIn") (EVar "graph")) (EVar "limit")) (EVar "changed"))) (DoLet false false (PVar "profile") (EApp (EApp (EVar "projectProfile") (EVar "toolchain")) (EApp (EVar "snapshotRoot") (EVar "snap")))) (DoLet false false (PVar "texts") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "e")) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "e") "fePath")) (EFieldAccess (EVar "e") "feAfter")) (EVar "texts")))) (EVar "edits"))) (DoLet false false (PVar "parses") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "check") (EApp (EApp (EApp (EVar "checkEntry") (EVar "toolchain")) (EVar "snap")) (EVar "parses"))) (DoLet false false (PVar "before") (EApp (EApp (EApp (EVar "sideOf") (EVar "graph")) (EFieldAccess (EVar "scope") "scEntries")) (ELam ((PVar "entry")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "checkedOnce") (EVar "snap")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EVar "profile")))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString "")))) (ELam ((PLit LUnit)) (EApp (EApp (EVar "check") (EApp (EVar "sourceText") (EVar "snap"))) (EVar "entry")))))))) (DoLet false true (PVar "textAfter") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "texts")) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "Some") (EVar "text"))) (arm (PCon "None") () (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path")))))) (DoLet false false (PVar "after") (EApp (EApp (EApp (EVar "sideOf") (EVar "graph")) (EFieldAccess (EVar "scope") "scEntries")) (EBinOp "<<" (EVar "Some") (EApp (EVar "check") (EVar "textAfter"))))) (DoLet false false (PVar "found") (EApp (EApp (EApp (EVar "deltaOf") (EVar "matching")) (EFieldAccess (EVar "before") "sdFindings")) (EFieldAccess (EVar "after") "sdFindings"))) (DoLet false true (PVar "isUnknown") (ELam ((PVar "f")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "f") "fdFile")) (EFieldAccess (EVar "after") "sdUntyped"))))) (DoLet false false (PVar "read") (EApp (EApp (EMethodRef "filter") (EApp (EVar "isProjectFile") (EVar "snap"))) (EApp (EVar "H.keys") (EFieldAccess (EVar "before") "sdRead")))) (DoLet false true (PVar "isMissing") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "table")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "table"))))) (EListLit (EFieldAccess (EVar "before") "sdRead") (EFieldAccess (EVar "before") "sdUntyped") (EFieldAccess (EVar "after") "sdRead") (EFieldAccess (EVar "after") "sdUntyped")))))) (DoExpr (ERecordCreate "ChangeCheck" ((fa "ccDelta" (ERecordUpdate (EVar "found") ((fa "dlGone" (EApp (EApp (EMethodRef "filter") (EBinOp "<<" (EVar "not") (EVar "isUnknown"))) (EFieldAccess (EVar "found") "dlGone")))))) (fa "ccUnknown" (EApp (EApp (EMethodRef "filter") (EVar "isUnknown")) (EFieldAccess (EVar "found") "dlGone"))) (fa "ccEntries" (EFieldAccess (EVar "scope") "scEntries")) (fa "ccChecked" (EApp (EVar "sort") (EVar "read"))) (fa "ccUnchecked" (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EFieldAccess (EVar "scope") "scUnreached") (EApp (EApp (EMethodRef "filter") (EVar "isMissing")) (EFieldAccess (EVar "scope") "scReached")))))) (fa "ccUntypedBefore" (EApp (EVar "sort") (EApp (EVar "H.keys") (EFieldAccess (EVar "before") "sdUntyped")))) (fa "ccUntypedAfter" (EApp (EVar "sort") (EApp (EVar "H.keys") (EFieldAccess (EVar "after") "sdUntyped")))) (fa "ccLeft" (EFieldAccess (EVar "scope") "scLeft")) (fa "ccProfile" (EVar "profile")))))))
(DData Public "ScopeCheck" () ((variant "ScopeCheck" (ConNamed (field "skFindings" (TyApp (TyCon "List") (TyCon "Finding"))) (field "skEntries" (TyApp (TyCon "List") (TyCon "String"))) (field "skWaiting" (TyCon "Int")) (field "skLeft" (TyCon "Int")) (field "skChecked" (TyApp (TyCon "List") (TyCon "String"))) (field "skDependents" (TyApp (TyCon "List") (TyCon "String"))) (field "skUnchecked" (TyApp (TyCon "List") (TyCon "String"))) (field "skUntyped" (TyApp (TyCon "List") (TyCon "String"))) (field "skProfile" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig true "checkScope" (TyFun (TyCon "Toolchain") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "ScopeCheck"))))))))
(DFunDef false "checkScope" ((PVar "toolchain") (PVar "snap") (PVar "limit") (PVar "mayStart") (PVar "files")) (EBlock (DoLet false false (PVar "graph") (EApp (EApp (EVar "graphOf") (EFieldAccess (EVar "toolchain") "tcStdlibDir")) (EVar "snap"))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EVar "scopeIn") (EVar "graph")) (EVar "limit")) (EVar "files"))) (DoLet false false (PVar "profile") (EApp (EApp (EVar "projectProfile") (EVar "toolchain")) (EApp (EVar "snapshotRoot") (EVar "snap")))) (DoLet false false (PVar "check") (EApp (EApp (EApp (EApp (EVar "checkEntry") (EVar "toolchain")) (EVar "snap")) (EApp (EVar "Ref") (EVar "omEmpty"))) (EApp (EVar "sourceText") (EVar "snap")))) (DoLet false false (PVar "needed") (EApp (EVar "setOf") (EApp (EApp (EVar "take") (EFieldAccess (EVar "scope") "scNeeded")) (EFieldAccess (EVar "scope") "scEntries")))) (DoLet false false (PVar "side") (EApp (EApp (EApp (EVar "sideOf") (EVar "graph")) (EFieldAccess (EVar "scope") "scEntries")) (ELam ((PVar "entry")) (EBlock (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EVar "profile")))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "entry")) (EVar "needed"))) (EApp (EApp (EVar "wasChecked") (EVar "snap")) (EVar "key"))) (EApp (EVar "mayStart") (ELit LUnit))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "checkedOnce") (EVar "snap")) (EVar "key")) (ELam ((PLit LUnit)) (EApp (EVar "check") (EVar "entry"))))) (EVar "None"))))))) (DoLet false false (PVar "asked") (EApp (EVar "setOf") (EVar "files"))) (DoLet false true (PVar "isRead") (ELam ((PVar "p")) (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "p")) (EFieldAccess (EVar "side") "sdRead"))) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "p")) (EFieldAccess (EVar "side") "sdUntyped")))))) (DoExpr (ERecordCreate "ScopeCheck" ((fa "skFindings" (EFieldAccess (EVar "side") "sdFindings")) (fa "skEntries" (EFieldAccess (EVar "scope") "scEntries")) (fa "skWaiting" (EApp (EMethodRef "length") (EFieldAccess (EVar "side") "sdWaiting"))) (fa "skLeft" (EFieldAccess (EVar "scope") "scLeft")) (fa "skChecked" (EApp (EVar "sort") (EApp (EApp (EMethodRef "filter") (EApp (EVar "isProjectFile") (EVar "snap"))) (EApp (EVar "H.keys") (EFieldAccess (EVar "side") "sdRead"))))) (fa "skDependents" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "asked"))))) (EApp (EApp (EVar "closure") (EApp (EVar "importedBy") (EFieldAccess (EVar "graph") "grImporters"))) (EVar "files")))) (fa "skUnchecked" (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EFieldAccess (EVar "scope") "scUnreached") (EApp (EApp (EMethodRef "filter") (EBinOp "<<" (EVar "not") (EVar "isRead"))) (EFieldAccess (EVar "scope") "scReached")))))) (fa "skUntyped" (EApp (EVar "sort") (EApp (EVar "H.keys") (EFieldAccess (EVar "side") "sdUntyped")))) (fa "skProfile" (EVar "profile")))))))
(DTypeSig false "isProjectFile" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isProjectFile" ((PVar "snap")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "setOf") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scPath"))) (EApp (EVar "projectSources") (EVar "snap"))))) (DoExpr (ELam ((PVar "path")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "own")))))))
(DTypeSig false "projectProfile" (TyFun (TyCon "Toolchain") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "projectProfile" ((PVar "toolchain") (PVar "root")) (EMatch (EApp (EApp (EVar "carryManifestProfile") (EFieldAccess (EVar "toolchain") "tcStdlibDir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/main.mdk")))) (arm (PCon "Ok" (PLit LUnit)) () (EApp (EApp (EMethodRef "map") (EVar "profileName")) (EUnOp "!" (EVar "selectedProfile")))) (arm (PCon "Err" PWild) () (EVar "None"))))
(DTypeSig false "sideOf" (TyFun (TyCon "Graph") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Checked")))) (TyEffect ("IO") None (TyCon "Side"))))))
(DFunDef false "sideOf" ((PVar "graph") (PVar "entries") (PVar "check")) (EBlock (DoLet false false (PVar "side") (ERecordCreate "Side" ((fa "sdFindings" (EListLit)) (fa "sdRead" (EApp (EVar "hmNew") (ELit LUnit))) (fa "sdUntyped" (EApp (EVar "hmNew") (ELit LUnit))) (fa "sdWaiting" (EListLit))))) (DoLet false false (PVar "seen") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "waiting") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "findings") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "entry")) (EMatch (EApp (EVar "check") (EVar "entry")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "waiting")) (EBinOp "::" (EVar "entry") (EUnOp "!" (EVar "waiting"))))) (DoExpr (EListLit)))) (arm (PCon "Some" (PTuple (PVar "loaded") (PVar "found"))) () (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "p") PWild)) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EFieldAccess (EVar "side") "sdRead")))) (EVar "found"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EFieldAccess (EVar "side") "sdUntyped")))) (EIf (EVar "loaded") (EApp (EApp (EApp (EVar "untypedAmong") (EVar "graph")) (EVar "entry")) (EVar "found")) (EApp (EApp (EVar "loadedBy") (EVar "graph")) (EVar "entry"))))) (DoExpr (EApp (EApp (EMethodRef "filter") (EApp (EVar "isFirst") (EVar "seen"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "file") (PVar "diags"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (ERecordCreate "Finding" ((fa "fdFile" (EVar "file")) (fa "fdDiag" (EVar "d")))))) (EVar "diags")))) (EVar "found"))))))))) (EVar "entries"))) (DoExpr (ERecordUpdate (EVar "side") ((fa "sdFindings" (EVar "findings")) (fa "sdWaiting" (EApp (EVar "reverse") (EUnOp "!" (EVar "waiting")))))))))
(DTypeSig false "isFirst" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Finding") (TyCon "Bool"))))
(DFunDef false "isFirst" ((PVar "seen") (PVar "f")) (EBlock (DoLet false false (PCon "Diag" PWild (PVar "code") (PVar "message") (PVar "loc") PWild PWild) (EFieldAccess (EVar "f") "fdDiag")) (DoLet false false (PVar "place") (EMatch (EVar "loc") (arm (PCon "Some" (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sl"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "sc"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "el"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "ec"))) (ELit (LString "")))) (arm (PCon "None") () (ELit (LString "-"))))) (DoLet false false (PVar "mark") (EIf (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")) (ELit (LString "error")) (ELit (LString "warning")))) (DoLet false false (PVar "key") (EApp (EApp (EVar "joinWith") (ELit (LString "\t"))) (EListLit (EFieldAccess (EVar "f") "fdFile") (EVar "place") (EVar "mark") (EApp (EVar "diagIdText") (EVar "code")) (EVar "message")))) (DoLet false false (PVar "first") (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "key")) (EVar "seen")))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "key")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EVar "first"))))
(DTypeSig false "untypedAmong" (TyFun (TyCon "Graph") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "untypedAmong" ((PVar "graph") (PVar "entry") (PVar "found")) (EBlock (DoLet false false (PVar "unresolved") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "file") (PVar "diags"))) (EIf (EApp (EApp (EDictApp "any") (EVar "isResolveError")) (EVar "diags")) (EApp (EVar "Some") (EVar "file")) (EVar "None")))) (EVar "found"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "unresolved")) (EListLit) (EBlock (DoLet false false (PVar "importers") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "file") PWild)) (EApp (EApp (EDictApp "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (EBinOp "::" (EVar "file") (EApp (EApp (EVar "importedBy") (EVar "importers")) (EVar "p")))) (EVar "importers")))) (EApp (EApp (EFieldAccess (EVar "graph") "grReads") (EVar "entry")) (EVar "file"))))) (EVar "found"))) (DoExpr (EApp (EApp (EVar "closure") (EApp (EVar "importedBy") (EVar "importers"))) (EVar "unresolved"))))))))
(DTypeSig false "isResolveError" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isResolveError" ((PAs "d" (PCon "Diag" PWild (PVar "code") PWild PWild PWild PWild))) (EBinOp "&&" (EApp (EVar "diagIsError") (EVar "d")) (EBinOp "==" (EApp (EVar "diagIdKind") (EVar "code")) (ELit (LString "resolve")))))
(DTypeSig false "checkEntry" (TyFun (TyCon "Toolchain") (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Checked"))))))))
(DFunDef false "checkEntry" ((PVar "toolchain") (PVar "snap") (PVar "parses") (PVar "textAt") (PVar "entry")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "toolchain") "tcStdlibDir")) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "entry"))) (DoLet false true (PVar "read") (ELam ((PVar "path")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "pathInSnapshot") (EVar "snap")) (EVar "path"))) (EVar "textAt")))) (DoLet false true (PVar "owned") (ELam ((PVar "mods")) (EBlock (DoLet false false (PTuple (PVar "flat") (PVar "names")) (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EVar "entry")) (EVar "roots")) (EVar "stdlibDir")) (EApp (EApp (EMethodRef "map") (EVar "dropPathTriple")) (EVar "mods")))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EDictApp "flat")) (EVar "names")) (EVar "omEmpty")))))) (DoLet false false (PVar "load") (ERecordUpdate (EApp (EApp (EApp (EApp (EApp (EVar "freshLoad") (EVar "read")) (EVar "entry")) (EVar "roots")) (EFieldAccess (EVar "toolchain") "tcRuntimeSrc")) (EFieldAccess (EVar "toolchain") "tcCoreSrc")) ((fa "plParseCache" (EVar "parses")) (fa "plFacts" (EApp (EVar "Some") (EVar "owned")))))) (DoLet false false (PVar "analysis") (EApp (EApp (EVar "analyzeProjectResolved") (EApp (EVar "stdlibExportsReader") (EVar "stdlibDir"))) (EApp (EApp (EVar "checkQuery") (EVar "load")) (EVar "stdlibDir")))) (DoLet false false (PVar "judged") (EApp (EApp (EApp (EApp (EApp (EVar "withTargetRefusal") (EFieldAccess (EVar "toolchain") "tcRuntimeSrc")) (EFieldAccess (EVar "toolchain") "tcCoreSrc")) (EVar "entry")) (EFieldAccess (EVar "analysis") "paDrive")) (EFieldAccess (EVar "analysis") "paDiags"))) (DoLet false false (PVar "found") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "path") (PVar "diags"))) (ETuple (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "pathInSnapshot") (EVar "snap")) (EVar "path"))) (EVar "diags")))) (EVar "judged"))) (DoLet false false (PVar "clean") (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PTuple PWild (PVar "diags"))) (EApp (EApp (EDictApp "any") (EVar "diagIsError")) (EVar "diags")))) (EVar "found")))) (DoLet false false (PVar "shape") (EMatch (EApp (EApp (EMethodRef "andThen") (EApp (EVar "textAt") (EVar "entry"))) (EBinOp ">>" (EVar "parseLocatedResult") (EVar "toOption"))) (arm (PCon "Some" (PVar "decls")) ((GBool (EVar "clean"))) (EListLit (ETuple (EVar "entry") (EApp (EApp (EApp (EApp (EVar "mainShapeWarnings") (EListLit)) (EListLit)) (EListLit)) (EVar "decls"))))) (arm PWild () (EListLit)))) (DoExpr (ETuple (EApp (EVar "isSome") (EFieldAccess (EVar "analysis") "paKeyed")) (EBinOp "++" (EVar "found") (EVar "shape"))))))
