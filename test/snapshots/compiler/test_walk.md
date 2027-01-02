# META
source_lines=366
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/test_walk.mdk — a `medaka test` run over a directory: one child
-- process per file, the command line and environment each child gets, and how
-- the parent reads a child's result back.

import tools.doctest.{engineName}
import tools.test_groups.{closeGroupWalk, groupWalkEnv, openGroupWalk}
import tools.probe_transcript.{
  boundCommand, seedAssignments, testChildWords, testTimeoutRef
}
import support.util.{
  envOr, testFileSuffix, filterList, endsWith, joinWith, splitNl, startsWith,
  anyList, gitAsksOnly
}
import support.cli_targets.{lintPathJoin}
import support.ordmap.{omEmpty, omFromNames, omHasKey}
import string.{lastIndexOf, replaceAll, split, words}
import list.{take, uniqueBy, zipWith}
import driver.load_graph.{packageFaultsOf}
import driver.search_roots.{projectRootOfPath, targetSearchRoots}
import test_process.{testJobs}
import support.timer.{perfEnabled}
import tools.test_gate.{loadFailure, notRunLead, renderTestReportError}
import tools.test_options.{Report(..), TestRequest(..)}
import tools.test_report.{
  countsSep, plainKind, propRowArrow, propRowLead, propertyKind, summaryCounts,
  notRunWords, summaryLead, totalKind
}
import tools.test_seed.{dropSeedLine}
import tools.test_selection.{filterMatchedNothingText, substringMatch}
import tools.test_trees.{perfRow}
import int as Int

-- Whether [files] holds every `*_test.mdk` git tracks under the directories of
-- [targets], the projects in [unentered] apart (`expandTestTarget`).  The walk
-- finds a file by listing directories, so what it can miss is one its rules
-- pass over, such as a file in a dot-directory; a test that is passed over
-- without a word reads as one that passed.  The expected side is git's own
-- list, so a new test file needs no entry anywhere; a file git tracks and the
-- working tree no longer holds was not passed over.
--
-- Git is asked from inside each directory and answers relative to it, and the
-- walk names a file by the directory as it was given, so the two are compared
-- in one form wherever the repository's root or the working directory is.
export
checkTestMdkRoster : List String ->
  List String ->
  List String ->
  <Exec, FileRead, Stderr> Bool
checkTestMdkRoster targets unentered files =
  let walked = omFromNames files omEmpty
  let apart = omFromNames unentered omEmpty
  let left file = any (dir => omHasKey dir apart) (ancestors file)
  let missing =
    filter
      (file => not (omHasKey file walked || left file) && fileExists file)
      (flatMap trackedTests targets)
  match missing
    [] => True
    _ =>
      ePutStrLn
        "medaka test: git-tracked but not discovered: \{joinWith ", " missing}"
      False

-- The test files git tracks under the directory [target], named as the walk
-- names them; none for a file, or where git does not answer.
trackedTests : String -> <Exec, FileRead> List String
trackedTests target =
  let asked = gitAsksOnly ++ ["-C", target, "ls-files", "-z"]
  match (listDir target, runCommand "git" asked)
    (Ok _, Ok (0, out, _)) =>
      map
        (lintPathJoin target)
        (filterList (endsWith testFileSuffix) (split "\0" out))
    _ => []

-- What a run says of the projects in [unentered] it ran no test of, those a
-- target of the same run covers left out.
export
unenteredNote : List String -> List String -> Option String
unenteredNote files unentered =
  let run = omFromNames (flatMap ancestors files) omEmpty
  match filter (dir => not (omHasKey dir run)) unentered
    [] => None
    [dir] =>
      Some
        "medaka test: `\{dir}` is a project of its own, and its tests were not run; name it as a target to run them"
    dirs =>
      let shown = joinWith ", " (map (dir => "`\{dir}`") (take 3 dirs))
      let more =
        if length dirs > 3 then
          " and \{intToString (length dirs - 3)} more"
        else
          ""
      Some
        "medaka test: \{shown}\{more} are projects of their own, and their tests were not run; name one as a target to run them"

-- The directories [path] is under, as its own text names them.
ancestors : String -> List String
ancestors path = match lastIndexOf "/" path
  Some at if at > 0 =>
    let dir = stringSlice 0 at path
    dir :: ancestors dir
  _ => []

-- The arguments of the `medaka test` that tests the one file [f] of a walk.
testChildArgs : TestRequest -> String -> List String
testChildArgs request f =
  let options = request.rqOptions
  testChildWords ()
    ++ [
      f,
      "--engines",
      joinWith "," (map engineName options.engines),
      "--cases",
      intToString options.cases,
    ]
    ++ (match request.rqReport
      EveryRow => []
      OmitPlainPasses => ["--quiet"])
    ++ (match options.filter
      Some s => ["--filter", s]
      None => [])
    ++ (match request.rqSeed
      Some s => ["--seed", intToString s]
      None => [])
    ++ (match !testTimeoutRef
      Some n => ["--timeout", intToString n]
      None => [])

-- Tests each of [found], and says whether any failed: a test of it did, it
-- could not be read or parsed, or its process died.  Each file has a child
-- process of its own, so a panic in one ends that child alone: what it printed
-- is shown, it is named as died, and the walk goes on.  The child is this same
-- binary (`executablePath ()`) and not what `MEDAKA` names, which the gate
-- runner sets for other purposes.
export
testFilesGo : TestRequest -> String -> List String -> <IO> WalkOutcome
testFilesGo request stdlibDir found =
  let options = request.rqOptions
  let (files, faulted) = sayPackageFaults stdlibDir found
  let medaka = executablePath ()
  let childArgvs = map (testChildArgs request) files
  let jobs = testJobs ()
  let groups = perfRow "test-group" "build" (_ =>
    openGroupWalk medaka options.engines options.filter stdlibDir jobs files)
  let prefix =
    childJobsPrefix (min jobs (length files)) jobs
      ++ childGcMarkersPrefix (envOr "GC_MARKERS" "") jobs
      ++ groupWalkEnv groups
  let (program, _) = boundCommand "env" []
  let childCommand words = snd (boundCommand "env" words)
  let argvs =
    zipWith
      (f argv =>
        childCommand
          (seedAssignments ()
            ++ prefix
            ++ childAckPrefix f
            ++ [medaka]
            ++ argv))
      files
      childArgvs
  let walk =
    if jobs <= 1 then
      testFilesSerial program files argvs nothingWalked
    else
      testFilesReport files (runCommandBatch program jobs argvs) nothingWalked
  closeGroupWalk groups
  -- With `--filter`, a directory run fails when no file matched anything: a
  -- file whose tests all miss the filter is not a failure, but a filter that
  -- misses every file is as much an error as it is for a single file.
  { walk |
    walkFailed =
      walk.walkFailed
        || faulted
        || isSome options.filter && not walk.walkNotMissed,
    walkNotMissed = walk.walkNotMissed || faulted,
  }

-- The [files] of a project whose package graph can be read, and whether any
-- file is left out because its project's cannot.  Such a fault is the
-- project's, not a file's, so it is said once, as `medaka check` words it, with
-- the count of the files it keeps from running.
sayPackageFaults : String -> List String -> <IO> (List String, Bool)
sayPackageFaults stdlibDir files =
  let rooted = map (f => (projectRootOfPath stdlibDir f, f)) files
  let filesOf project = map snd (filter (r => fst r == project) rooted)
  let faulted =
    filterMap
      ((project, f) => do
        fault <- packageFaultsOf f (targetSearchRoots stdlibDir f)
        Some (project, renderTestReportError (loadFailure stdlibDir f fault)))
      (uniqueBy (a b => fst a == fst b) rooted)
  each
    ((project, text) =>
      ePutStrLn
        "\{text}\nmedaka test: its \{intToString (length (filesOf project))} test file(s) were not run")
    faulted
  let refused = map fst faulted
  (
    map snd (filter (r => not (elem (fst r) refused)) rooted),
    not (isEmpty faulted),
  )

-- The `env` assignment that splits the core budget (an explicit
-- MEDAKA_TEST_JOBS, else every core) between the `outer` children that run at
-- once, so what each child fans out to itself does not multiply it.
childJobsPrefix : Int -> Int -> List String
childJobsPrefix outer budget =
  ["MEDAKA_TEST_JOBS=\{intToString (max 1 (budget / max 1 outer))}"]

-- Concurrent children already keep every core busy, so Boehm's per-core marker
-- threads add CPU without shortening wall. The caller's own GC_MARKERS (any
-- non-empty value) wins; a serial run (budget 1) is left on the runtime default.
childGcMarkersPrefix : String -> Int -> List String
childGcMarkersPrefix caller budget =
  if caller /= "" || budget <= 1 then [] else ["GC_MARKERS=1"]

-- A walked child that ran its file to the end and passed says so in one line,
-- which the parent removes from what it shows. A quiet child prints nothing
-- else for a file with no failing row, so its silence alone does not tell a
-- finished run from a process that ended early. The variable names the file,
-- so a `medaka test` that a test of that file starts on another file prints
-- no line.
export
walkAckEnv : String
walkAckEnv = "MEDAKA_TEST_WALK_ACK"

export
walkAckLine : String -> String
walkAckLine file = "medaka test: \{file}: ran to the end"

childAckPrefix : String -> List String
childAckPrefix file = ["\{walkAckEnv}=\{file}"]

dropAckLine : String -> String -> String
dropAckLine file out = replaceAll (walkAckLine file ++ "\n") "" out

-- What a directory walk has found so far: some file failed, some child printed
-- a seed line, and some child was not a filter miss. A child that did not start
-- or that died is not a miss, so only a child that ran and matched nothing
-- leaves the last field False.
public export data WalkOutcome = WalkOutcome {
  walkFailed : Bool,
  walkSeed : Bool,
  walkNotMissed : Bool,
}

nothingWalked : WalkOutcome
nothingWalked =
  WalkOutcome { walkFailed = False, walkSeed = False, walkNotMissed = False }

walkJoin : WalkOutcome -> WalkOutcome -> WalkOutcome
walkJoin (WalkOutcome f s n) (WalkOutcome f2 s2 n2) =
  WalkOutcome (f || f2) (s || s2) (n || n2)

-- One child at a time, each file's result printed as it completes, so a hang
-- or kill part-way keeps the earlier files' output. A batch prints nothing
-- until every file finishes.
testFilesSerial : String ->
  List String ->
  List (List String) ->
  WalkOutcome ->
  <IO> WalkOutcome
testFilesSerial medaka (f :: rest) (argv :: argvs) acc =
  let one = testFilesReport [f] [runCommand medaka argv] nothingWalked
  testFilesSerial medaka rest argvs (walkJoin acc one)
testFilesSerial _ _ _ acc = acc

-- Prints each file's captured child result in input order, so a concurrent
-- batch reads exactly like the serial walk it replaces. A child that matched
-- nothing under `--filter` is neither a failure nor a dead runner; its own
-- notice line still prints.
testFilesReport : List String ->
  List (Result String (Int, String, String)) ->
  WalkOutcome ->
  <IO> WalkOutcome
testFilesReport (f :: rest) (r :: results) acc =
  let one = match r
    Err e =>
      ePutStrLn "medaka test: \{f}: failed to start test runner: \{e}"
      WalkOutcome True False True
    Ok (code, out, err) =>
      let (shown, seenLine) = dropSeedLine (dropAckLine f out)
      putStr shown
      -- `putStr` writes to buffered <Stdout>; `ePutStr`/`ePutStrLn` below write
      -- straight through to unbuffered <Stderr>. Under a merged capture
      -- (`2>&1`), the stderr write can hit disk before this file's still-
      -- buffered stdout content flushes, splicing this file's DEAD notice
      -- into the MIDDLE of an earlier or later file's own output. Flushing
      -- here pins the ordering: this file's captured stdout is fully on disk
      -- before any stderr write for it (or the next file) can occur.
      flushStdout ()
      if code == 0 && not (childDied f code out) then
        if perfEnabled () then each ePutStrLn (perfRowsOf err)
        WalkOutcome False seenLine True
      else
        let (shownErr, seenNote) = dropSeedLine err
        ePutStr shownErr
        let missed = childMatchedNothing f code out err
        if not missed
          && childDied f code out
          && not (childGateFailed f err) then
          ePutStrLn
            "medaka test: \{f}: test runner died (child exited \{intToString code})"
        WalkOutcome (not missed) (seenLine || seenNote) (not missed)
  testFilesReport rest results (walkJoin acc one)
testFilesReport _ _ acc = acc

-- The `MEDAKA_PERF` rows on a child's stderr.  A passing child's stderr is
-- otherwise not shown, and the rows are what the caller asked to see.
perfRowsOf : String -> List String
perfRowsOf err = filter (startsWith "[perf]") (splitNl err)

-- A child matched nothing iff it printed the one notice for its file, closed no
-- report and exited 1. The notice is the child's only signal, and a file of
-- `test "…"` decls without doctests skips the whole-file typecheck, so an
-- unselected ill-typed or panicking test is a miss too; a file that does not
-- parse or typecheck prints no notice and is a failed file (`childGateFailed`).
childMatchedNothing : String -> Int -> String -> String -> Bool
childMatchedNothing file code out err =
  code == 1
    && not (anyList (reportClosingLine file) (splitNl out))
    && anyList (== filterMatchedNothingText file) (splitNl err)

-- A child that refused its file before any test ran closed its report on stderr
-- (`printRefusal`); the located error above that line is the file's failure, so it
-- is not also a dead runner.
childGateFailed : String -> String -> Bool
childGateFailed file err = anyList (startsWith (notRunLead file)) (splitNl err)

-- A child that exits 0 printed the line that says it ran its file to the end
-- (`walkAckLine`); without it the process ended before the run did. A child
-- that exits 1 after closing its report only found failing tests; any other
-- status, or no closing line on its stdout, means it did not finish. A closing
-- line is any section's summary, so a child that exits 1 after one section's
-- summary is read as finished and gets no notice. An interpreter panic in a
-- property or `test` body cannot do that: the isolated worker turns it into an
-- errored row and the section still closes.
childDied : String -> Int -> String -> Bool
childDied file code out
  | code == 0 = not (anyList (== walkAckLine file) (splitNl out))
  | otherwise =
    code /= 1 || not (anyList (reportClosingLine file) (splitNl out))

-- A summary line for `file`, or a property result row.
reportClosingLine : String -> String -> Bool
reportClosingLine file line =
  anyList
      (kind => summaryLineFor (summaryLead file kind) line)
      [plainKind, totalKind, propertyKind]
    || startsWith propRowLead line && substringMatch propRowArrow line
    || startsWith (summaryLead file plainKind) line && endsWith notRunWords line
    || startsWith (notRunLead file) line

summaryLineFor : String -> String -> Bool
summaryLineFor lead line
  | not (startsWith lead line) = False
  | otherwise =
    let rest = stringSlice (stringLength lead) (stringLength line) line
    match words rest
      [] => False
      count :: _ => match map Int.parse (split countsSep count)
        [Some passed, Some total] =>
          startsWith (summaryCounts passed total) rest
        _ => False
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "doctest") ((mem "engineName" false))))
(DUse false (UseGroup ("tools" "test_groups") ((mem "closeGroupWalk" false) (mem "groupWalkEnv" false) (mem "openGroupWalk" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "boundCommand" false) (mem "seedAssignments" false) (mem "testChildWords" false) (mem "testTimeoutRef" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false) (mem "testFileSuffix" false) (mem "filterList" false) (mem "endsWith" false) (mem "joinWith" false) (mem "splitNl" false) (mem "startsWith" false) (mem "anyList" false) (mem "gitAsksOnly" false))))
(DUse false (UseGroup ("support" "cli_targets") ((mem "lintPathJoin" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("string") ((mem "lastIndexOf" false) (mem "replaceAll" false) (mem "split" false) (mem "words" false))))
(DUse false (UseGroup ("list") ((mem "take" false) (mem "uniqueBy" false) (mem "zipWith" false))))
(DUse false (UseGroup ("driver" "load_graph") ((mem "packageFaultsOf" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "projectRootOfPath" false) (mem "targetSearchRoots" false))))
(DUse false (UseGroup ("test_process") ((mem "testJobs" false))))
(DUse false (UseGroup ("support" "timer") ((mem "perfEnabled" false))))
(DUse false (UseGroup ("tools" "test_gate") ((mem "loadFailure" false) (mem "notRunLead" false) (mem "renderTestReportError" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "Report" true) (mem "TestRequest" true))))
(DUse false (UseGroup ("tools" "test_report") ((mem "countsSep" false) (mem "plainKind" false) (mem "propRowArrow" false) (mem "propRowLead" false) (mem "propertyKind" false) (mem "summaryCounts" false) (mem "notRunWords" false) (mem "summaryLead" false) (mem "totalKind" false))))
(DUse false (UseGroup ("tools" "test_seed") ((mem "dropSeedLine" false))))
(DUse false (UseGroup ("tools" "test_selection") ((mem "filterMatchedNothingText" false) (mem "substringMatch" false))))
(DUse false (UseGroup ("tools" "test_trees") ((mem "perfRow" false))))
(DUse false (UseAlias ("int") "Int"))
(DTypeSig true "checkTestMdkRoster" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("Exec" "FileRead" "Stderr") None (TyCon "Bool"))))))
(DFunDef false "checkTestMdkRoster" ((PVar "targets") (PVar "unentered") (PVar "files")) (EBlock (DoLet false false (PVar "walked") (EApp (EApp (EVar "omFromNames") (EVar "files")) (EVar "omEmpty"))) (DoLet false false (PVar "apart") (EApp (EApp (EVar "omFromNames") (EVar "unentered")) (EVar "omEmpty"))) (DoLet false true (PVar "left") (ELam ((PVar "file")) (EApp (EApp (EVar "any") (ELam ((PVar "dir")) (EApp (EApp (EVar "omHasKey") (EVar "dir")) (EVar "apart")))) (EApp (EVar "ancestors") (EVar "file"))))) (DoLet false false (PVar "missing") (EApp (EApp (EVar "filter") (ELam ((PVar "file")) (EBinOp "&&" (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "file")) (EVar "walked")) (EApp (EVar "left") (EVar "file")))) (EApp (EVar "fileExists") (EVar "file"))))) (EApp (EApp (EVar "flatMap") (EVar "trackedTests")) (EVar "targets")))) (DoExpr (EMatch (EVar "missing") (arm (PList) () (EVar "True")) (arm PWild () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: git-tracked but not discovered: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "missing")))) (ELit (LString ""))))) (DoExpr (EVar "False"))))))))
(DTypeSig false "trackedTests" (TyFun (TyCon "String") (TyEffect ("Exec" "FileRead") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "trackedTests" ((PVar "target")) (EBlock (DoLet false false (PVar "asked") (EBinOp "++" (EVar "gitAsksOnly") (EListLit (ELit (LString "-C")) (EVar "target") (ELit (LString "ls-files")) (ELit (LString "-z"))))) (DoExpr (EMatch (ETuple (EApp (EVar "listDir") (EVar "target")) (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EVar "asked"))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild))) () (EApp (EApp (EVar "map") (EApp (EVar "lintPathJoin") (EVar "target"))) (EApp (EApp (EVar "filterList") (EApp (EVar "endsWith") (EVar "testFileSuffix"))) (EApp (EApp (EVar "split") (ELit (LString "\0"))) (EVar "out"))))) (arm PWild () (EListLit))))))
(DTypeSig true "unenteredNote" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "unenteredNote" ((PVar "files") (PVar "unentered")) (EBlock (DoLet false false (PVar "run") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (EVar "ancestors")) (EVar "files"))) (EVar "omEmpty"))) (DoExpr (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "dir")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "dir")) (EVar "run"))))) (EVar "unentered")) (arm (PList) () (EVar "None")) (arm (PList (PVar "dir")) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: `")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "` is a project of its own, and its tests were not run; name it as a target to run them"))))) (arm (PVar "dirs") () (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "`"))))) (EApp (EApp (EVar "take") (ELit (LInt 3))) (EVar "dirs"))))) (DoLet false false (PVar "more") (EIf (EBinOp ">" (EApp (EVar "length") (EVar "dirs")) (ELit (LInt 3))) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EApp (EVar "length") (EVar "dirs")) (ELit (LInt 3)))))) (ELit (LString " more"))) (ELit (LString "")))) (DoExpr (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "more"))) (ELit (LString " are projects of their own, and their tests were not run; name one as a target to run them")))))))))))
(DTypeSig false "ancestors" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ancestors" ((PVar "path")) (EMatch (EApp (EApp (EVar "lastIndexOf") (ELit (LString "/"))) (EVar "path")) (arm (PCon "Some" (PVar "at")) ((GBool (EBinOp ">" (EVar "at") (ELit (LInt 0))))) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "at")) (EVar "path"))) (DoExpr (EBinOp "::" (EVar "dir") (EApp (EVar "ancestors") (EVar "dir")))))) (arm PWild () (EListLit))))
(DTypeSig false "testChildArgs" (TyFun (TyCon "TestRequest") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "testChildArgs" ((PVar "request") (PVar "f")) (EBlock (DoLet false false (PVar "options") (EFieldAccess (EVar "request") "rqOptions")) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "testChildWords") (ELit LUnit)) (EListLit (EVar "f") (ELit (LString "--engines")) (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EApp (EVar "map") (EVar "engineName")) (EFieldAccess (EVar "options") "engines"))) (ELit (LString "--cases")) (EApp (EVar "intToString") (EFieldAccess (EVar "options") "cases")))) (EMatch (EFieldAccess (EVar "request") "rqReport") (arm (PCon "EveryRow") () (EListLit)) (arm (PCon "OmitPlainPasses") () (EListLit (ELit (LString "--quiet")))))) (EMatch (EFieldAccess (EVar "options") "filter") (arm (PCon "Some" (PVar "s")) () (EListLit (ELit (LString "--filter")) (EVar "s"))) (arm (PCon "None") () (EListLit)))) (EMatch (EFieldAccess (EVar "request") "rqSeed") (arm (PCon "Some" (PVar "s")) () (EListLit (ELit (LString "--seed")) (EApp (EVar "intToString") (EVar "s")))) (arm (PCon "None") () (EListLit)))) (EMatch (EUnOp "!" (EVar "testTimeoutRef")) (arm (PCon "Some" (PVar "n")) () (EListLit (ELit (LString "--timeout")) (EApp (EVar "intToString") (EVar "n")))) (arm (PCon "None") () (EListLit)))))))
(DTypeSig true "testFilesGo" (TyFun (TyCon "TestRequest") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "WalkOutcome"))))))
(DFunDef false "testFilesGo" ((PVar "request") (PVar "stdlibDir") (PVar "found")) (EBlock (DoLet false false (PVar "options") (EFieldAccess (EVar "request") "rqOptions")) (DoLet false false (PTuple (PVar "files") (PVar "faulted")) (EApp (EApp (EVar "sayPackageFaults") (EVar "stdlibDir")) (EVar "found"))) (DoLet false false (PVar "medaka") (EApp (EVar "executablePath") (ELit LUnit))) (DoLet false false (PVar "childArgvs") (EApp (EApp (EVar "map") (EApp (EVar "testChildArgs") (EVar "request"))) (EVar "files"))) (DoLet false false (PVar "jobs") (EApp (EVar "testJobs") (ELit LUnit))) (DoLet false false (PVar "groups") (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-group"))) (ELit (LString "build"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "openGroupWalk") (EVar "medaka")) (EFieldAccess (EVar "options") "engines")) (EFieldAccess (EVar "options") "filter")) (EVar "stdlibDir")) (EVar "jobs")) (EVar "files"))))) (DoLet false false (PVar "prefix") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "childJobsPrefix") (EApp (EApp (EVar "min") (EVar "jobs")) (EApp (EVar "length") (EVar "files")))) (EVar "jobs")) (EApp (EApp (EVar "childGcMarkersPrefix") (EApp (EApp (EVar "envOr") (ELit (LString "GC_MARKERS"))) (ELit (LString "")))) (EVar "jobs"))) (EApp (EVar "groupWalkEnv") (EVar "groups")))) (DoLet false false (PTuple (PVar "program") PWild) (EApp (EApp (EVar "boundCommand") (ELit (LString "env"))) (EListLit))) (DoLet false true (PVar "childCommand") (ELam ((PVar "words")) (EApp (EVar "snd") (EApp (EApp (EVar "boundCommand") (ELit (LString "env"))) (EVar "words"))))) (DoLet false false (PVar "argvs") (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "f") (PVar "argv")) (EApp (EVar "childCommand") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "seedAssignments") (ELit LUnit)) (EVar "prefix")) (EApp (EVar "childAckPrefix") (EVar "f"))) (EListLit (EVar "medaka"))) (EVar "argv"))))) (EVar "files")) (EVar "childArgvs"))) (DoLet false false (PVar "walk") (EIf (EBinOp "<=" (EVar "jobs") (ELit (LInt 1))) (EApp (EApp (EApp (EApp (EVar "testFilesSerial") (EVar "program")) (EVar "files")) (EVar "argvs")) (EVar "nothingWalked")) (EApp (EApp (EApp (EVar "testFilesReport") (EVar "files")) (EApp (EApp (EApp (EVar "runCommandBatch") (EVar "program")) (EVar "jobs")) (EVar "argvs"))) (EVar "nothingWalked")))) (DoExpr (EApp (EVar "closeGroupWalk") (EVar "groups"))) (DoExpr (ERecordUpdate (EVar "walk") ((fa "walkFailed" (EBinOp "||" (EBinOp "||" (EFieldAccess (EVar "walk") "walkFailed") (EVar "faulted")) (EBinOp "&&" (EApp (EVar "isSome") (EFieldAccess (EVar "options") "filter")) (EApp (EVar "not") (EFieldAccess (EVar "walk") "walkNotMissed"))))) (fa "walkNotMissed" (EBinOp "||" (EFieldAccess (EVar "walk") "walkNotMissed") (EVar "faulted"))))))))
(DTypeSig false "sayPackageFaults" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))))
(DFunDef false "sayPackageFaults" ((PVar "stdlibDir") (PVar "files")) (EBlock (DoLet false false (PVar "rooted") (EApp (EApp (EVar "map") (ELam ((PVar "f")) (ETuple (EApp (EApp (EVar "projectRootOfPath") (EVar "stdlibDir")) (EVar "f")) (EVar "f")))) (EVar "files"))) (DoLet false true (PVar "filesOf") (ELam ((PVar "project")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (EBinOp "==" (EApp (EVar "fst") (EVar "r")) (EVar "project")))) (EVar "rooted"))))) (DoLet false false (PVar "faulted") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "project") (PVar "f"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "packageFaultsOf") (EVar "f")) (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "f")))) (ELam ((PVar "fault")) (EApp (EVar "Some") (ETuple (EVar "project") (EApp (EVar "renderTestReportError") (EApp (EApp (EApp (EVar "loadFailure") (EVar "stdlibDir")) (EVar "f")) (EVar "fault"))))))))) (EApp (EApp (EVar "uniqueBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EApp (EVar "fst") (EVar "a")) (EApp (EVar "fst") (EVar "b"))))) (EVar "rooted")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "project") (PVar "text"))) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "\nmedaka test: its "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "length") (EApp (EVar "filesOf") (EVar "project")))))) (ELit (LString " test file(s) were not run")))))) (EVar "faulted"))) (DoLet false false (PVar "refused") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "faulted"))) (DoExpr (ETuple (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EApp (EVar "fst") (EVar "r"))) (EVar "refused"))))) (EVar "rooted"))) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "faulted")))))))
(DTypeSig false "childJobsPrefix" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "childJobsPrefix" ((PVar "outer") (PVar "budget")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_TEST_JOBS=")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "max") (ELit (LInt 1))) (EBinOp "/" (EVar "budget") (EApp (EApp (EVar "max") (ELit (LInt 1))) (EVar "outer"))))))) (ELit (LString "")))))
(DTypeSig false "childGcMarkersPrefix" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "childGcMarkersPrefix" ((PVar "caller") (PVar "budget")) (EIf (EBinOp "||" (EBinOp "/=" (EVar "caller") (ELit (LString ""))) (EBinOp "<=" (EVar "budget") (ELit (LInt 1)))) (EListLit) (EListLit (ELit (LString "GC_MARKERS=1")))))
(DTypeSig true "walkAckEnv" (TyCon "String"))
(DFunDef false "walkAckEnv" () (ELit (LString "MEDAKA_TEST_WALK_ACK")))
(DTypeSig true "walkAckLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "walkAckLine" ((PVar "file")) (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": ran to the end"))))
(DTypeSig false "childAckPrefix" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "childAckPrefix" ((PVar "file")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "walkAckEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "")))))
(DTypeSig false "dropAckLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "dropAckLine" ((PVar "file") (PVar "out")) (EApp (EApp (EApp (EVar "replaceAll") (EBinOp "++" (EApp (EVar "walkAckLine") (EVar "file")) (ELit (LString "\n")))) (ELit (LString ""))) (EVar "out")))
(DData Public "WalkOutcome" () ((variant "WalkOutcome" (ConNamed (field "walkFailed" (TyCon "Bool")) (field "walkSeed" (TyCon "Bool")) (field "walkNotMissed" (TyCon "Bool"))))) ())
(DTypeSig false "nothingWalked" (TyCon "WalkOutcome"))
(DFunDef false "nothingWalked" () (ERecordCreate "WalkOutcome" ((fa "walkFailed" (EVar "False")) (fa "walkSeed" (EVar "False")) (fa "walkNotMissed" (EVar "False")))))
(DTypeSig false "walkJoin" (TyFun (TyCon "WalkOutcome") (TyFun (TyCon "WalkOutcome") (TyCon "WalkOutcome"))))
(DFunDef false "walkJoin" ((PCon "WalkOutcome" (PVar "f") (PVar "s") (PVar "n")) (PCon "WalkOutcome" (PVar "f2") (PVar "s2") (PVar "n2"))) (EApp (EApp (EApp (EVar "WalkOutcome") (EBinOp "||" (EVar "f") (EVar "f2"))) (EBinOp "||" (EVar "s") (EVar "s2"))) (EBinOp "||" (EVar "n") (EVar "n2"))))
(DTypeSig false "testFilesSerial" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "WalkOutcome") (TyEffect ("IO") None (TyCon "WalkOutcome")))))))
(DFunDef false "testFilesSerial" ((PVar "medaka") (PCons (PVar "f") (PVar "rest")) (PCons (PVar "argv") (PVar "argvs")) (PVar "acc")) (EBlock (DoLet false false (PVar "one") (EApp (EApp (EApp (EVar "testFilesReport") (EListLit (EVar "f"))) (EListLit (EApp (EApp (EVar "runCommand") (EVar "medaka")) (EVar "argv")))) (EVar "nothingWalked"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "testFilesSerial") (EVar "medaka")) (EVar "rest")) (EVar "argvs")) (EApp (EApp (EVar "walkJoin") (EVar "acc")) (EVar "one"))))))
(DFunDef false "testFilesSerial" (PWild PWild PWild (PVar "acc")) (EVar "acc"))
(DTypeSig false "testFilesReport" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")))) (TyFun (TyCon "WalkOutcome") (TyEffect ("IO") None (TyCon "WalkOutcome"))))))
(DFunDef false "testFilesReport" ((PCons (PVar "f") (PVar "rest")) (PCons (PVar "r") (PVar "results")) (PVar "acc")) (EBlock (DoLet false false (PVar "one") (EMatch (EVar "r") (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString ": failed to start test runner: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EVar "WalkOutcome") (EVar "True")) (EVar "False")) (EVar "True"))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "err"))) () (EBlock (DoLet false false (PTuple (PVar "shown") (PVar "seenLine")) (EApp (EVar "dropSeedLine") (EApp (EApp (EVar "dropAckLine") (EVar "f")) (EVar "out")))) (DoExpr (EApp (EVar "putStr") (EVar "shown"))) (DoExpr (EApp (EVar "flushStdout") (ELit LUnit))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "code") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "childDied") (EVar "f")) (EVar "code")) (EVar "out")))) (EBlock (DoExpr (EIf (EApp (EVar "perfEnabled") (ELit LUnit)) (EApp (EApp (EVar "each") (EVar "ePutStrLn")) (EApp (EVar "perfRowsOf") (EVar "err"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "WalkOutcome") (EVar "False")) (EVar "seenLine")) (EVar "True")))) (EBlock (DoLet false false (PTuple (PVar "shownErr") (PVar "seenNote")) (EApp (EVar "dropSeedLine") (EVar "err"))) (DoExpr (EApp (EVar "ePutStr") (EVar "shownErr"))) (DoLet false false (PVar "missed") (EApp (EApp (EApp (EApp (EVar "childMatchedNothing") (EVar "f")) (EVar "code")) (EVar "out")) (EVar "err"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "missed")) (EApp (EApp (EApp (EVar "childDied") (EVar "f")) (EVar "code")) (EVar "out"))) (EApp (EVar "not") (EApp (EApp (EVar "childGateFailed") (EVar "f")) (EVar "err")))) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString ": test runner died (child exited "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ")")))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "WalkOutcome") (EApp (EVar "not") (EVar "missed"))) (EBinOp "||" (EVar "seenLine") (EVar "seenNote"))) (EApp (EVar "not") (EVar "missed"))))))))))) (DoExpr (EApp (EApp (EApp (EVar "testFilesReport") (EVar "rest")) (EVar "results")) (EApp (EApp (EVar "walkJoin") (EVar "acc")) (EVar "one"))))))
(DFunDef false "testFilesReport" (PWild PWild (PVar "acc")) (EVar "acc"))
(DTypeSig false "perfRowsOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "perfRowsOf" ((PVar "err")) (EApp (EApp (EVar "filter") (EApp (EVar "startsWith") (ELit (LString "[perf]")))) (EApp (EVar "splitNl") (EVar "err"))))
(DTypeSig false "childMatchedNothing" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "childMatchedNothing" ((PVar "file") (PVar "code") (PVar "out") (PVar "err")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "code") (ELit (LInt 1))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EVar "reportClosingLine") (EVar "file"))) (EApp (EVar "splitNl") (EVar "out"))))) (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "filterMatchedNothingText") (EVar "file"))))) (EApp (EVar "splitNl") (EVar "err")))))
(DTypeSig false "childGateFailed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "childGateFailed" ((PVar "file") (PVar "err")) (EApp (EApp (EVar "anyList") (EApp (EVar "startsWith") (EApp (EVar "notRunLead") (EVar "file")))) (EApp (EVar "splitNl") (EVar "err"))))
(DTypeSig false "childDied" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "childDied" ((PVar "file") (PVar "code") (PVar "out")) (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "walkAckLine") (EVar "file"))))) (EApp (EVar "splitNl") (EVar "out")))) (EIf (EVar "otherwise") (EBinOp "||" (EBinOp "/=" (EVar "code") (ELit (LInt 1))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EVar "reportClosingLine") (EVar "file"))) (EApp (EVar "splitNl") (EVar "out"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "reportClosingLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "reportClosingLine" ((PVar "file") (PVar "line")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "anyList") (ELam ((PVar "kind")) (EApp (EApp (EVar "summaryLineFor") (EApp (EApp (EVar "summaryLead") (EVar "file")) (EVar "kind"))) (EVar "line")))) (EListLit (EVar "plainKind") (EVar "totalKind") (EVar "propertyKind"))) (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EVar "propRowLead")) (EVar "line")) (EApp (EApp (EVar "substringMatch") (EVar "propRowArrow")) (EVar "line")))) (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EApp (EApp (EVar "summaryLead") (EVar "file")) (EVar "plainKind"))) (EVar "line")) (EApp (EApp (EVar "endsWith") (EVar "notRunWords")) (EVar "line")))) (EApp (EApp (EVar "startsWith") (EApp (EVar "notRunLead") (EVar "file"))) (EVar "line"))))
(DTypeSig false "summaryLineFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "summaryLineFor" ((PVar "lead") (PVar "line")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (EVar "lead")) (EVar "line"))) (EVar "False") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "lead"))) (EApp (EVar "stringLength") (EVar "line"))) (EVar "line"))) (DoExpr (EMatch (EApp (EVar "words") (EVar "rest")) (arm (PList) () (EVar "False")) (arm (PCons (PVar "count") PWild) () (EMatch (EApp (EApp (EVar "map") (EVar "Int.parse")) (EApp (EApp (EVar "split") (EVar "countsSep")) (EVar "count"))) (arm (PList (PCon "Some" (PVar "passed")) (PCon "Some" (PVar "total"))) () (EApp (EApp (EVar "startsWith") (EApp (EApp (EVar "summaryCounts") (EVar "passed")) (EVar "total"))) (EVar "rest"))) (arm PWild () (EVar "False"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "doctest") ((mem "engineName" false))))
(DUse false (UseGroup ("tools" "test_groups") ((mem "closeGroupWalk" false) (mem "groupWalkEnv" false) (mem "openGroupWalk" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "boundCommand" false) (mem "seedAssignments" false) (mem "testChildWords" false) (mem "testTimeoutRef" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false) (mem "testFileSuffix" false) (mem "filterList" false) (mem "endsWith" false) (mem "joinWith" false) (mem "splitNl" false) (mem "startsWith" false) (mem "anyList" false) (mem "gitAsksOnly" false))))
(DUse false (UseGroup ("support" "cli_targets") ((mem "lintPathJoin" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("string") ((mem "lastIndexOf" false) (mem "replaceAll" false) (mem "split" false) (mem "words" false))))
(DUse false (UseGroup ("list") ((mem "take" false) (mem "uniqueBy" false) (mem "zipWith" false))))
(DUse false (UseGroup ("driver" "load_graph") ((mem "packageFaultsOf" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "projectRootOfPath" false) (mem "targetSearchRoots" false))))
(DUse false (UseGroup ("test_process") ((mem "testJobs" false))))
(DUse false (UseGroup ("support" "timer") ((mem "perfEnabled" false))))
(DUse false (UseGroup ("tools" "test_gate") ((mem "loadFailure" false) (mem "notRunLead" false) (mem "renderTestReportError" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "Report" true) (mem "TestRequest" true))))
(DUse false (UseGroup ("tools" "test_report") ((mem "countsSep" false) (mem "plainKind" false) (mem "propRowArrow" false) (mem "propRowLead" false) (mem "propertyKind" false) (mem "summaryCounts" false) (mem "notRunWords" false) (mem "summaryLead" false) (mem "totalKind" false))))
(DUse false (UseGroup ("tools" "test_seed") ((mem "dropSeedLine" false))))
(DUse false (UseGroup ("tools" "test_selection") ((mem "filterMatchedNothingText" false) (mem "substringMatch" false))))
(DUse false (UseGroup ("tools" "test_trees") ((mem "perfRow" false))))
(DUse false (UseAlias ("int") "Int"))
(DTypeSig true "checkTestMdkRoster" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("Exec" "FileRead" "Stderr") None (TyCon "Bool"))))))
(DFunDef false "checkTestMdkRoster" ((PVar "targets") (PVar "unentered") (PVar "files")) (EBlock (DoLet false false (PVar "walked") (EApp (EApp (EVar "omFromNames") (EVar "files")) (EVar "omEmpty"))) (DoLet false false (PVar "apart") (EApp (EApp (EVar "omFromNames") (EVar "unentered")) (EVar "omEmpty"))) (DoLet false true (PVar "left") (ELam ((PVar "file")) (EApp (EApp (EDictApp "any") (ELam ((PVar "dir")) (EApp (EApp (EVar "omHasKey") (EVar "dir")) (EVar "apart")))) (EApp (EVar "ancestors") (EVar "file"))))) (DoLet false false (PVar "missing") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "file")) (EBinOp "&&" (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "file")) (EVar "walked")) (EApp (EVar "left") (EVar "file")))) (EApp (EVar "fileExists") (EVar "file"))))) (EApp (EApp (EDictApp "flatMap") (EVar "trackedTests")) (EVar "targets")))) (DoExpr (EMatch (EVar "missing") (arm (PList) () (EVar "True")) (arm PWild () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: git-tracked but not discovered: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "missing")))) (ELit (LString ""))))) (DoExpr (EVar "False"))))))))
(DTypeSig false "trackedTests" (TyFun (TyCon "String") (TyEffect ("Exec" "FileRead") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "trackedTests" ((PVar "target")) (EBlock (DoLet false false (PVar "asked") (EBinOp "++" (EVar "gitAsksOnly") (EListLit (ELit (LString "-C")) (EVar "target") (ELit (LString "ls-files")) (ELit (LString "-z"))))) (DoExpr (EMatch (ETuple (EApp (EVar "listDir") (EVar "target")) (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EVar "asked"))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild))) () (EApp (EApp (EMethodRef "map") (EApp (EVar "lintPathJoin") (EVar "target"))) (EApp (EApp (EVar "filterList") (EApp (EVar "endsWith") (EVar "testFileSuffix"))) (EApp (EApp (EVar "split") (ELit (LString "\0"))) (EVar "out"))))) (arm PWild () (EListLit))))))
(DTypeSig true "unenteredNote" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "unenteredNote" ((PVar "files") (PVar "unentered")) (EBlock (DoLet false false (PVar "run") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (EVar "ancestors")) (EVar "files"))) (EVar "omEmpty"))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "dir")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "dir")) (EVar "run"))))) (EVar "unentered")) (arm (PList) () (EVar "None")) (arm (PList (PVar "dir")) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: `")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "` is a project of its own, and its tests were not run; name it as a target to run them"))))) (arm (PVar "dirs") () (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "`"))))) (EApp (EApp (EVar "take") (ELit (LInt 3))) (EVar "dirs"))))) (DoLet false false (PVar "more") (EIf (EBinOp ">" (EApp (EMethodRef "length") (EVar "dirs")) (ELit (LInt 3))) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EApp (EMethodRef "length") (EVar "dirs")) (ELit (LInt 3)))))) (ELit (LString " more"))) (ELit (LString "")))) (DoExpr (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "more"))) (ELit (LString " are projects of their own, and their tests were not run; name one as a target to run them")))))))))))
(DTypeSig false "ancestors" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ancestors" ((PVar "path")) (EMatch (EApp (EApp (EVar "lastIndexOf") (ELit (LString "/"))) (EVar "path")) (arm (PCon "Some" (PVar "at")) ((GBool (EBinOp ">" (EVar "at") (ELit (LInt 0))))) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "at")) (EVar "path"))) (DoExpr (EBinOp "::" (EVar "dir") (EApp (EVar "ancestors") (EVar "dir")))))) (arm PWild () (EListLit))))
(DTypeSig false "testChildArgs" (TyFun (TyCon "TestRequest") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "testChildArgs" ((PVar "request") (PVar "f")) (EBlock (DoLet false false (PVar "options") (EFieldAccess (EVar "request") "rqOptions")) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "testChildWords") (ELit LUnit)) (EListLit (EVar "f") (ELit (LString "--engines")) (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EApp (EMethodRef "map") (EVar "engineName")) (EFieldAccess (EVar "options") "engines"))) (ELit (LString "--cases")) (EApp (EVar "intToString") (EFieldAccess (EVar "options") "cases")))) (EMatch (EFieldAccess (EVar "request") "rqReport") (arm (PCon "EveryRow") () (EListLit)) (arm (PCon "OmitPlainPasses") () (EListLit (ELit (LString "--quiet")))))) (EMatch (EFieldAccess (EVar "options") "filter") (arm (PCon "Some" (PVar "s")) () (EListLit (ELit (LString "--filter")) (EVar "s"))) (arm (PCon "None") () (EListLit)))) (EMatch (EFieldAccess (EVar "request") "rqSeed") (arm (PCon "Some" (PVar "s")) () (EListLit (ELit (LString "--seed")) (EApp (EVar "intToString") (EVar "s")))) (arm (PCon "None") () (EListLit)))) (EMatch (EUnOp "!" (EVar "testTimeoutRef")) (arm (PCon "Some" (PVar "n")) () (EListLit (ELit (LString "--timeout")) (EApp (EVar "intToString") (EVar "n")))) (arm (PCon "None") () (EListLit)))))))
(DTypeSig true "testFilesGo" (TyFun (TyCon "TestRequest") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "WalkOutcome"))))))
(DFunDef false "testFilesGo" ((PVar "request") (PVar "stdlibDir") (PVar "found")) (EBlock (DoLet false false (PVar "options") (EFieldAccess (EVar "request") "rqOptions")) (DoLet false false (PTuple (PVar "files") (PVar "faulted")) (EApp (EApp (EVar "sayPackageFaults") (EVar "stdlibDir")) (EVar "found"))) (DoLet false false (PVar "medaka") (EApp (EVar "executablePath") (ELit LUnit))) (DoLet false false (PVar "childArgvs") (EApp (EApp (EMethodRef "map") (EApp (EVar "testChildArgs") (EVar "request"))) (EVar "files"))) (DoLet false false (PVar "jobs") (EApp (EVar "testJobs") (ELit LUnit))) (DoLet false false (PVar "groups") (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-group"))) (ELit (LString "build"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "openGroupWalk") (EVar "medaka")) (EFieldAccess (EVar "options") "engines")) (EFieldAccess (EVar "options") "filter")) (EVar "stdlibDir")) (EVar "jobs")) (EVar "files"))))) (DoLet false false (PVar "prefix") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "childJobsPrefix") (EApp (EApp (EMethodRef "min") (EVar "jobs")) (EApp (EMethodRef "length") (EVar "files")))) (EVar "jobs")) (EApp (EApp (EVar "childGcMarkersPrefix") (EApp (EApp (EVar "envOr") (ELit (LString "GC_MARKERS"))) (ELit (LString "")))) (EVar "jobs"))) (EApp (EVar "groupWalkEnv") (EVar "groups")))) (DoLet false false (PTuple (PVar "program") PWild) (EApp (EApp (EVar "boundCommand") (ELit (LString "env"))) (EListLit))) (DoLet false true (PVar "childCommand") (ELam ((PVar "words")) (EApp (EVar "snd") (EApp (EApp (EVar "boundCommand") (ELit (LString "env"))) (EVar "words"))))) (DoLet false false (PVar "argvs") (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "f") (PVar "argv")) (EApp (EVar "childCommand") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "seedAssignments") (ELit LUnit)) (EVar "prefix")) (EApp (EVar "childAckPrefix") (EVar "f"))) (EListLit (EVar "medaka"))) (EVar "argv"))))) (EVar "files")) (EVar "childArgvs"))) (DoLet false false (PVar "walk") (EIf (EBinOp "<=" (EVar "jobs") (ELit (LInt 1))) (EApp (EApp (EApp (EApp (EVar "testFilesSerial") (EVar "program")) (EVar "files")) (EVar "argvs")) (EVar "nothingWalked")) (EApp (EApp (EApp (EVar "testFilesReport") (EVar "files")) (EApp (EApp (EApp (EVar "runCommandBatch") (EVar "program")) (EVar "jobs")) (EVar "argvs"))) (EVar "nothingWalked")))) (DoExpr (EApp (EVar "closeGroupWalk") (EVar "groups"))) (DoExpr (ERecordUpdate (EVar "walk") ((fa "walkFailed" (EBinOp "||" (EBinOp "||" (EFieldAccess (EVar "walk") "walkFailed") (EVar "faulted")) (EBinOp "&&" (EApp (EVar "isSome") (EFieldAccess (EVar "options") "filter")) (EApp (EVar "not") (EFieldAccess (EVar "walk") "walkNotMissed"))))) (fa "walkNotMissed" (EBinOp "||" (EFieldAccess (EVar "walk") "walkNotMissed") (EVar "faulted"))))))))
(DTypeSig false "sayPackageFaults" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))))
(DFunDef false "sayPackageFaults" ((PVar "stdlibDir") (PVar "files")) (EBlock (DoLet false false (PVar "rooted") (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (ETuple (EApp (EApp (EVar "projectRootOfPath") (EVar "stdlibDir")) (EVar "f")) (EVar "f")))) (EVar "files"))) (DoLet false true (PVar "filesOf") (ELam ((PVar "project")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (EBinOp "==" (EApp (EVar "fst") (EVar "r")) (EVar "project")))) (EVar "rooted"))))) (DoLet false false (PVar "faulted") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "project") (PVar "f"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "packageFaultsOf") (EVar "f")) (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "f")))) (ELam ((PVar "fault")) (EApp (EVar "Some") (ETuple (EVar "project") (EApp (EVar "renderTestReportError") (EApp (EApp (EApp (EVar "loadFailure") (EVar "stdlibDir")) (EVar "f")) (EVar "fault"))))))))) (EApp (EApp (EVar "uniqueBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EApp (EVar "fst") (EVar "a")) (EApp (EVar "fst") (EVar "b"))))) (EVar "rooted")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "project") (PVar "text"))) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "\nmedaka test: its "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EMethodRef "length") (EApp (EVar "filesOf") (EVar "project")))))) (ELit (LString " test file(s) were not run")))))) (EVar "faulted"))) (DoLet false false (PVar "refused") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "faulted"))) (DoExpr (ETuple (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EApp (EVar "fst") (EVar "r"))) (EVar "refused"))))) (EVar "rooted"))) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "faulted")))))))
(DTypeSig false "childJobsPrefix" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "childJobsPrefix" ((PVar "outer") (PVar "budget")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_TEST_JOBS=")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EBinOp "/" (EVar "budget") (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EVar "outer"))))))) (ELit (LString "")))))
(DTypeSig false "childGcMarkersPrefix" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "childGcMarkersPrefix" ((PVar "caller") (PVar "budget")) (EIf (EBinOp "||" (EBinOp "/=" (EVar "caller") (ELit (LString ""))) (EBinOp "<=" (EVar "budget") (ELit (LInt 1)))) (EListLit) (EListLit (ELit (LString "GC_MARKERS=1")))))
(DTypeSig true "walkAckEnv" (TyCon "String"))
(DFunDef false "walkAckEnv" () (ELit (LString "MEDAKA_TEST_WALK_ACK")))
(DTypeSig true "walkAckLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "walkAckLine" ((PVar "file")) (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": ran to the end"))))
(DTypeSig false "childAckPrefix" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "childAckPrefix" ((PVar "file")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "walkAckEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "")))))
(DTypeSig false "dropAckLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "dropAckLine" ((PVar "file") (PVar "out")) (EApp (EApp (EApp (EVar "replaceAll") (EBinOp "++" (EApp (EVar "walkAckLine") (EVar "file")) (ELit (LString "\n")))) (ELit (LString ""))) (EVar "out")))
(DData Public "WalkOutcome" () ((variant "WalkOutcome" (ConNamed (field "walkFailed" (TyCon "Bool")) (field "walkSeed" (TyCon "Bool")) (field "walkNotMissed" (TyCon "Bool"))))) ())
(DTypeSig false "nothingWalked" (TyCon "WalkOutcome"))
(DFunDef false "nothingWalked" () (ERecordCreate "WalkOutcome" ((fa "walkFailed" (EVar "False")) (fa "walkSeed" (EVar "False")) (fa "walkNotMissed" (EVar "False")))))
(DTypeSig false "walkJoin" (TyFun (TyCon "WalkOutcome") (TyFun (TyCon "WalkOutcome") (TyCon "WalkOutcome"))))
(DFunDef false "walkJoin" ((PCon "WalkOutcome" (PVar "f") (PVar "s") (PVar "n")) (PCon "WalkOutcome" (PVar "f2") (PVar "s2") (PVar "n2"))) (EApp (EApp (EApp (EVar "WalkOutcome") (EBinOp "||" (EVar "f") (EVar "f2"))) (EBinOp "||" (EVar "s") (EVar "s2"))) (EBinOp "||" (EVar "n") (EVar "n2"))))
(DTypeSig false "testFilesSerial" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "WalkOutcome") (TyEffect ("IO") None (TyCon "WalkOutcome")))))))
(DFunDef false "testFilesSerial" ((PVar "medaka") (PCons (PVar "f") (PVar "rest")) (PCons (PVar "argv") (PVar "argvs")) (PVar "acc")) (EBlock (DoLet false false (PVar "one") (EApp (EApp (EApp (EVar "testFilesReport") (EListLit (EVar "f"))) (EListLit (EApp (EApp (EVar "runCommand") (EVar "medaka")) (EVar "argv")))) (EVar "nothingWalked"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "testFilesSerial") (EVar "medaka")) (EVar "rest")) (EVar "argvs")) (EApp (EApp (EVar "walkJoin") (EVar "acc")) (EVar "one"))))))
(DFunDef false "testFilesSerial" (PWild PWild PWild (PVar "acc")) (EVar "acc"))
(DTypeSig false "testFilesReport" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")))) (TyFun (TyCon "WalkOutcome") (TyEffect ("IO") None (TyCon "WalkOutcome"))))))
(DFunDef false "testFilesReport" ((PCons (PVar "f") (PVar "rest")) (PCons (PVar "r") (PVar "results")) (PVar "acc")) (EBlock (DoLet false false (PVar "one") (EMatch (EVar "r") (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString ": failed to start test runner: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EVar "WalkOutcome") (EVar "True")) (EVar "False")) (EVar "True"))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "err"))) () (EBlock (DoLet false false (PTuple (PVar "shown") (PVar "seenLine")) (EApp (EVar "dropSeedLine") (EApp (EApp (EVar "dropAckLine") (EVar "f")) (EVar "out")))) (DoExpr (EApp (EVar "putStr") (EVar "shown"))) (DoExpr (EApp (EVar "flushStdout") (ELit LUnit))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "code") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "childDied") (EVar "f")) (EVar "code")) (EVar "out")))) (EBlock (DoExpr (EIf (EApp (EVar "perfEnabled") (ELit LUnit)) (EApp (EApp (EDictApp "each") (EVar "ePutStrLn")) (EApp (EVar "perfRowsOf") (EVar "err"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "WalkOutcome") (EVar "False")) (EVar "seenLine")) (EVar "True")))) (EBlock (DoLet false false (PTuple (PVar "shownErr") (PVar "seenNote")) (EApp (EVar "dropSeedLine") (EVar "err"))) (DoExpr (EApp (EVar "ePutStr") (EVar "shownErr"))) (DoLet false false (PVar "missed") (EApp (EApp (EApp (EApp (EVar "childMatchedNothing") (EVar "f")) (EVar "code")) (EVar "out")) (EVar "err"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "missed")) (EApp (EApp (EApp (EVar "childDied") (EVar "f")) (EVar "code")) (EVar "out"))) (EApp (EVar "not") (EApp (EApp (EVar "childGateFailed") (EVar "f")) (EVar "err")))) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString ": test runner died (child exited "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ")")))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "WalkOutcome") (EApp (EVar "not") (EVar "missed"))) (EBinOp "||" (EVar "seenLine") (EVar "seenNote"))) (EApp (EVar "not") (EVar "missed"))))))))))) (DoExpr (EApp (EApp (EApp (EVar "testFilesReport") (EVar "rest")) (EVar "results")) (EApp (EApp (EVar "walkJoin") (EVar "acc")) (EVar "one"))))))
(DFunDef false "testFilesReport" (PWild PWild (PVar "acc")) (EVar "acc"))
(DTypeSig false "perfRowsOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "perfRowsOf" ((PVar "err")) (EApp (EApp (EMethodRef "filter") (EApp (EVar "startsWith") (ELit (LString "[perf]")))) (EApp (EVar "splitNl") (EVar "err"))))
(DTypeSig false "childMatchedNothing" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "childMatchedNothing" ((PVar "file") (PVar "code") (PVar "out") (PVar "err")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "code") (ELit (LInt 1))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EVar "reportClosingLine") (EVar "file"))) (EApp (EVar "splitNl") (EVar "out"))))) (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "filterMatchedNothingText") (EVar "file"))))) (EApp (EVar "splitNl") (EVar "err")))))
(DTypeSig false "childGateFailed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "childGateFailed" ((PVar "file") (PVar "err")) (EApp (EApp (EVar "anyList") (EApp (EVar "startsWith") (EApp (EVar "notRunLead") (EVar "file")))) (EApp (EVar "splitNl") (EVar "err"))))
(DTypeSig false "childDied" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "childDied" ((PVar "file") (PVar "code") (PVar "out")) (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "walkAckLine") (EVar "file"))))) (EApp (EVar "splitNl") (EVar "out")))) (EIf (EVar "otherwise") (EBinOp "||" (EBinOp "/=" (EVar "code") (ELit (LInt 1))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EVar "reportClosingLine") (EVar "file"))) (EApp (EVar "splitNl") (EVar "out"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "reportClosingLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "reportClosingLine" ((PVar "file") (PVar "line")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "anyList") (ELam ((PVar "kind")) (EApp (EApp (EVar "summaryLineFor") (EApp (EApp (EVar "summaryLead") (EVar "file")) (EVar "kind"))) (EVar "line")))) (EListLit (EVar "plainKind") (EVar "totalKind") (EVar "propertyKind"))) (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EVar "propRowLead")) (EVar "line")) (EApp (EApp (EVar "substringMatch") (EVar "propRowArrow")) (EVar "line")))) (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EApp (EApp (EVar "summaryLead") (EVar "file")) (EVar "plainKind"))) (EVar "line")) (EApp (EApp (EVar "endsWith") (EVar "notRunWords")) (EVar "line")))) (EApp (EApp (EVar "startsWith") (EApp (EVar "notRunLead") (EVar "file"))) (EVar "line"))))
(DTypeSig false "summaryLineFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "summaryLineFor" ((PVar "lead") (PVar "line")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (EVar "lead")) (EVar "line"))) (EVar "False") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "lead"))) (EApp (EVar "stringLength") (EVar "line"))) (EVar "line"))) (DoExpr (EMatch (EApp (EVar "words") (EVar "rest")) (arm (PList) () (EVar "False")) (arm (PCons (PVar "count") PWild) () (EMatch (EApp (EApp (EMethodRef "map") (EVar "Int.parse")) (EApp (EApp (EVar "split") (EVar "countsSep")) (EDictApp "count"))) (arm (PList (PCon "Some" (PVar "passed")) (PCon "Some" (PVar "total"))) () (EApp (EApp (EVar "startsWith") (EApp (EApp (EVar "summaryCounts") (EVar "passed")) (EVar "total"))) (EVar "rest"))) (arm PWild () (EVar "False"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
