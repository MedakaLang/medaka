# META
source_lines=262
stages=DESUGAR,MARK
# SOURCE
-- `medaka test`: its flags read into `TestOptions`, and the forms of its target: one
-- file, one file with `--json`, a directory or several targets, the project around the
-- working directory.  One file's run is `tools/test_cmd.mdk`.

import driver.cli_args.{requireArgs}
import driver.cli_diagnostics.{
  flushStaleNoticeProse, dieMsg, seedCheckPrelude, reportChildTrees, testDie,
  testExit
}
import driver.install_root.{installedRoot}
import driver.prelude_sources.{readPreludeSources}
import driver.interface_files.{PreludeInputs(..), shippedInputs}
import support.stage_count.{stageExit}
import support.path.{canonicalOrSelf}
import args.{Args(..), flag, flagValue}
import tools.target_parse.{parsedTarget, parseTargetResult}
import driver.source_read.{readKeptTarget}
import driver.entry_file.{typedFile}
import driver.search_roots.{targetSearchRoots, findProjectRoot}
import driver.front_gate.{entryParseErrorText}
import driver.run_envelope.{pendingEnvelopeExtras}
import json.{Json(..), render}
import eval.abort.{runJsonMode}
import tools.test_cmd.{runTestGradedReport, runTestOne, unheldNote}
import driver.profile_select.{carryManifestProfile}
import types.target_profile.{profileName, selectedProfile}
import list.{unique}
import tools.test_json.{
  cliGradedTestReportOk, cliGradedTestReportJson, cliSeedOnFailure
}
import tools.test_options.{
  testArgSpec, parseTestEngines, parseTestCasesFlag, parseTestIntFlag,
  parseTestQuiet, parseTestTimeoutFlag, adoptTestPolicy, enginesRootFault,
  PhaseScope(..), Report(..), TestOptions(..), TestRequest(..)
}
import tools.test_gate.{TestReportError(..)}
import tools.test_report.{GradedReport}
import tools.test_seed.{initTestSeed, printTestSeedLine}
import tools.test_selection.{
  filterMatchedNothing, filterMatchedNothingText, selectedCounts
}
import tools.test_walk.{checkTestMdkRoster, testFilesGo, unenteredNote}
import tools.test_worker.{runEvalWorkerCmd}
import driver.staleness_guard.{buildSources}
import tools.probe_transcript.{PolicySource(..), testSeedRef, testTimeoutRef}
import tools.prop_runner.{seedPropRng}
import tools.test_record.{
  TestRecord, closeTestRecord, openTestRecord, recordSelected
}
import support.cli_targets.{expandTestTarget}

-- [held] is the policy a parent run was given (`testChildWords`).
export
runTestCmd : Option PolicySource -> List String -> <IO> Unit
runTestCmd held argv0 =
  let a = requireArgs testArgSpec argv0
  if flag "--eval-worker" a then
    flushStaleNoticeProse ()
    runEvalWorkerCmd a
  else match requestOf held a
    Err msg => testDie "medaka test: \{msg}"
    Ok request => match enginesRootFault request.rqOptions.engines
      Some why => testDie "medaka test: \{why}"
      None => runTestTargets request (flag "--json" a) a.positionals

-- What the flags ask for, with the run's seeds and policy set from them.
requestOf : Option PolicySource -> Args -> <IO> Result String TestRequest
requestOf held a = do
  engines <- parseTestEngines a
  cases <- parseTestCasesFlag a
  seed <- parseTestIntFlag "--seed" a
  report <- parseTestQuiet a
  timeout <- parseTestTimeoutFlag a
  let _ = testTimeoutRef := timeout
  let _ = match seed
    Some s => seedPropRng s
    None => ()
  () <- initTestSeed ()
  () <- adoptTestPolicy held a engines
  Ok TestRequest {
    rqOptions = TestOptions {
      engines = engines,
      cases = optionOr 100 cases,
      filter = flagValue "--filter" a,
      phases = PropsAndTests,
    },
    rqReport = report,
    rqSeed = seed,
  }

runTestTargets : TestRequest -> Bool -> List String -> <IO> Unit
runTestTargets request jsonMode [] =
  if jsonMode then
    testDie
      "medaka test --json: needs a single file.mdk target; with no target, medaka test runs the whole enclosing project"
  else
    runTestProjectCmd request
runTestTargets request jsonMode [target] = match listDir target
  Err _ =>
    if jsonMode then
      runTestJsonCmd request.rqOptions (typedFile target)
    else
      runTestOne request.rqOptions request.rqReport (typedFile target)
  Ok _ =>
    if jsonMode then
      testDie
        "medaka test --json: directory targets are not supported; pass a single file.mdk target"
    else
      runTestManyTargets request [target]
runTestTargets request jsonMode targets =
  if jsonMode then
    testDie "medaka test --json: exactly one file.mdk target is supported"
  else
    runTestManyTargets request targets

-- `medaka test` with no target: tests the project the working directory is in, by
-- the nearest `medaka.toml` at or above it, and names its root on stderr, since a
-- run started in a subdirectory tests more than that.
runTestProjectCmd : TestRequest -> <IO> Unit
runTestProjectCmd request =
  let cwd = canonicalOrSelf "."
  match findProjectRoot cwd
    None =>
      dieMsg
        "medaka test: no target given and no medaka.toml in \{cwd} or any directory above it; pass a file.mdk or directory target, or run inside a project"
    Some root =>
      ePutStrLn "medaka test: no target given; testing the project at \{root}"
      runTestManyTargets request [root]

-- `medaka test --json <file.mdk>`: one JSON object on stdout, and exit 1 when the
-- run failed.  An aborted run writes its envelope to stderr and leaves stdout
-- empty.
runTestJsonCmd : TestOptions -> String -> <IO> Unit
runTestJsonCmd options path =
  -- An eval-engine panic aborts this process before the report prints; the
  -- panic chokepoint then emits the `run --json` envelope on stderr, so the
  -- seed rides in it.
  runJsonMode := True
  pendingEnvelopeExtras := match !testSeedRef
    Some n => [("seed", JInt n)]
    None => []
  let root = installedRoot ()
  let stdlibDir = root ++ "/stdlib"
  let record = openTestRecord stdlibDir path buildSources
  let outcome = do
    inputs <- readPreludeSources stdlibDir
    let _ = seedCheckPrelude inputs
    match testSourceOrRefusal stdlibDir path
      Err refusal => Ok (Err refusal)
      Ok source => testJsonOutcome options record inputs path source
  let r = map (printTestJson options path) outcome
  closeTestRecord record
  match r
    Err e => testDie e
    Ok ok => if ok then flushStaleNoticeProse () else testExit 1

-- Prints the report of [path] and answers whether it passed.
printTestJson : TestOptions ->
  String ->
  Result TestReportError GradedReport ->
  <IO> Bool
printTestJson options path outcome =
  let report = cliGradedTestReportJson path options.engines outcome
  putStrLn (render (cliSeedOnFailure outcome report))
  cliGradedTestReportOk outcome

-- The report of the target [path] whose text [source] parses, or why no part of it
-- was selected.
testJsonOutcome : TestOptions ->
  Option TestRecord ->
  PreludeInputs ->
  String ->
  String ->
  <IO> Result String (Result TestReportError GradedReport)
testJsonOutcome options record inputs path source =
  let stdlibDir = inputs.pnStdlibDir
  let target = parsedTarget stdlibDir path source
  recordSelected
    record
    [
      ("\{stdlibDir}/runtime.mdk", inputs.pnRuntimeSrc),
      ("\{stdlibDir}/core.mdk", inputs.pnCoreSrc),
    ]
    source
    (_ => selectedCounts options.filter target)
  if filterMatchedNothing options.filter target then
    Err (filterMatchedNothingText path)
  else
    Ok (runTestGradedReport options inputs target)

-- The text of the test target [path], or the refusal of one that cannot be read or
-- does not parse, in the words the human arm prints (`runTestUnderProfile`).  The
-- report carries it as it carries a failed typecheck.
testSourceOrRefusal : String -> String -> <IO> Result TestReportError String
testSourceOrRefusal stdlibDir path = do
  source <- mapErr TestSetupError (readKeptTarget "test" path)
  match parseTargetResult source
    Err e =>
      Err
        (TestSetupError
          (entryParseErrorText
            stdlibDir
            source
            path
            (targetSearchRoots stdlibDir path)
            e))
    Ok _ => Ok source

-- Directories, projects or several targets: every file they hold is tested.  Targets
-- that hold none are an error (docs/ops/CLI-CONFORMANCE.md §3), since a run that
-- tested nothing must not pass.
runTestManyTargets : TestRequest -> List String -> <IO> Unit
runTestManyTargets request targets =
  let expanded =
    map
      (target => expandTestTarget (isSome (findProjectRoot target)) target)
      targets
  let files = flatMap fst expanded
  let unentered = flatMap snd expanded
  each ePutStrLn (toList (unenteredNote files unentered))
  match files
    [] => dieMsg "medaka test: no .mdk files found"
    _ =>
      let root = installedRoot ()
      let rtPath = root ++ "/stdlib/runtime.mdk"
      let corePath = root ++ "/stdlib/core.mdk"
      let stdlibDir = root ++ "/stdlib"
      let rosterOk = checkTestMdkRoster targets unentered files
      reportSupervisedTrees stdlibDir rtPath corePath
      if request.rqReport == EveryRow then
        each (ePutStrLn << unheldNote) (profilesOf stdlibDir targets)
      let walk = testFilesGo request stdlibDir files
      if walk.walkFailed || not rosterOk then
        if walk.walkSeed then printTestSeedLine ()
        stageExit 1

-- The target profiles of the projects [targets] are in, each once.  None is left
-- selected: each child selects its own file's.
profilesOf : String -> List String -> <IO> List String
profilesOf stdlibDir targets =
  let profileAt target =
    bestEffort
      "the child that tests a file reports its manifest"
      (carryManifestProfile stdlibDir (if isOk (listDir target) then
        "\{target}/main.mdk"
      else
        target))
    let found = map profileName !selectedProfile
    selectedProfile := None
    found
  unique (filterMap profileAt targets)

-- The trees' verdict for a `test` run that hands every file to a child process:
-- the children hold the trees and a passing child's stderr is not shown, so this
-- process reports it, from the files' header and digest alone.
reportSupervisedTrees : String -> String -> String -> <IO> Unit
reportSupervisedTrees stdlibDir rtPath corePath = match (
  readFile rtPath,
  readFile corePath,
)
  (Ok rsrc, Ok csrc) => reportChildTrees (shippedInputs stdlibDir rsrc csrc)
  _ => ()
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "cli_args") ((mem "requireArgs" false))))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "flushStaleNoticeProse" false) (mem "dieMsg" false) (mem "seedCheckPrelude" false) (mem "reportChildTrees" false) (mem "testDie" false) (mem "testExit" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("driver" "prelude_sources") ((mem "readPreludeSources" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true) (mem "shippedInputs" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("args") ((mem "Args" true) (mem "flag" false) (mem "flagValue" false))))
(DUse false (UseGroup ("tools" "target_parse") ((mem "parsedTarget" false) (mem "parseTargetResult" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "readKeptTarget" false))))
(DUse false (UseGroup ("driver" "entry_file") ((mem "typedFile" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetSearchRoots" false) (mem "findProjectRoot" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "entryParseErrorText" false))))
(DUse false (UseGroup ("driver" "run_envelope") ((mem "pendingEnvelopeExtras" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "render" false))))
(DUse false (UseGroup ("eval" "abort") ((mem "runJsonMode" false))))
(DUse false (UseGroup ("tools" "test_cmd") ((mem "runTestGradedReport" false) (mem "runTestOne" false) (mem "unheldNote" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryManifestProfile" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "profileName" false) (mem "selectedProfile" false))))
(DUse false (UseGroup ("list") ((mem "unique" false))))
(DUse false (UseGroup ("tools" "test_json") ((mem "cliGradedTestReportOk" false) (mem "cliGradedTestReportJson" false) (mem "cliSeedOnFailure" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "testArgSpec" false) (mem "parseTestEngines" false) (mem "parseTestCasesFlag" false) (mem "parseTestIntFlag" false) (mem "parseTestQuiet" false) (mem "parseTestTimeoutFlag" false) (mem "adoptTestPolicy" false) (mem "enginesRootFault" false) (mem "PhaseScope" true) (mem "Report" true) (mem "TestOptions" true) (mem "TestRequest" true))))
(DUse false (UseGroup ("tools" "test_gate") ((mem "TestReportError" true))))
(DUse false (UseGroup ("tools" "test_report") ((mem "GradedReport" false))))
(DUse false (UseGroup ("tools" "test_seed") ((mem "initTestSeed" false) (mem "printTestSeedLine" false))))
(DUse false (UseGroup ("tools" "test_selection") ((mem "filterMatchedNothing" false) (mem "filterMatchedNothingText" false) (mem "selectedCounts" false))))
(DUse false (UseGroup ("tools" "test_walk") ((mem "checkTestMdkRoster" false) (mem "testFilesGo" false) (mem "unenteredNote" false))))
(DUse false (UseGroup ("tools" "test_worker") ((mem "runEvalWorkerCmd" false))))
(DUse false (UseGroup ("driver" "staleness_guard") ((mem "buildSources" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "PolicySource" true) (mem "testSeedRef" false) (mem "testTimeoutRef" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "seedPropRng" false))))
(DUse false (UseGroup ("tools" "test_record") ((mem "TestRecord" false) (mem "closeTestRecord" false) (mem "openTestRecord" false) (mem "recordSelected" false))))
(DUse false (UseGroup ("support" "cli_targets") ((mem "expandTestTarget" false))))
(DTypeSig true "runTestCmd" (TyFun (TyApp (TyCon "Option") (TyCon "PolicySource")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "runTestCmd" ((PVar "held") (PVar "argv0")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "testArgSpec")) (EVar "argv0"))) (DoExpr (EIf (EApp (EApp (EVar "flag") (ELit (LString "--eval-worker"))) (EVar "a")) (EBlock (DoExpr (EApp (EVar "flushStaleNoticeProse") (ELit LUnit))) (DoExpr (EApp (EVar "runEvalWorkerCmd") (EVar "a")))) (EMatch (EApp (EApp (EVar "requestOf") (EVar "held")) (EVar "a")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "testDie") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "request")) () (EMatch (EApp (EVar "enginesRootFault") (EFieldAccess (EFieldAccess (EVar "request") "rqOptions") "engines")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "testDie") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "runTestTargets") (EVar "request")) (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a"))) (EFieldAccess (EVar "a") "positionals"))))))))))
(DTypeSig false "requestOf" (TyFun (TyApp (TyCon "Option") (TyCon "PolicySource")) (TyFun (TyCon "Args") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "TestRequest"))))))
(DFunDef false "requestOf" ((PVar "held") (PVar "a")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseTestEngines") (EVar "a"))) (ELam ((PVar "engines")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseTestCasesFlag") (EVar "a"))) (ELam ((PVar "cases")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseTestIntFlag") (ELit (LString "--seed"))) (EVar "a"))) (ELam ((PVar "seed")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseTestQuiet") (EVar "a"))) (ELam ((PVar "report")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseTestTimeoutFlag") (EVar "a"))) (ELam ((PVar "timeout")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "testTimeoutRef")) (EVar "timeout")) (ELet false PWild (EMatch (EVar "seed") (arm (PCon "Some" (PVar "s")) () (EApp (EVar "seedPropRng") (EVar "s"))) (arm (PCon "None") () (ELit LUnit))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "initTestSeed") (ELit LUnit))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "adoptTestPolicy") (EVar "held")) (EVar "a")) (EVar "engines"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "Ok") (ERecordCreate "TestRequest" ((fa "rqOptions" (ERecordCreate "TestOptions" ((fa "engines" (EVar "engines")) (fa "cases" (EApp (EApp (EVar "optionOr") (ELit (LInt 100))) (EVar "cases"))) (fa "filter" (EApp (EApp (EVar "flagValue") (ELit (LString "--filter"))) (EVar "a"))) (fa "phases" (EVar "PropsAndTests"))))) (fa "rqReport" (EVar "report")) (fa "rqSeed" (EVar "seed"))))))))))))))))))))))))))
(DTypeSig false "runTestTargets" (TyFun (TyCon "TestRequest") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "runTestTargets" ((PVar "request") (PVar "jsonMode") (PList)) (EIf (EVar "jsonMode") (EApp (EVar "testDie") (ELit (LString "medaka test --json: needs a single file.mdk target; with no target, medaka test runs the whole enclosing project"))) (EApp (EVar "runTestProjectCmd") (EVar "request"))))
(DFunDef false "runTestTargets" ((PVar "request") (PVar "jsonMode") (PList (PVar "target"))) (EMatch (EApp (EVar "listDir") (EVar "target")) (arm (PCon "Err" PWild) () (EIf (EVar "jsonMode") (EApp (EApp (EVar "runTestJsonCmd") (EFieldAccess (EVar "request") "rqOptions")) (EApp (EVar "typedFile") (EVar "target"))) (EApp (EApp (EApp (EVar "runTestOne") (EFieldAccess (EVar "request") "rqOptions")) (EFieldAccess (EVar "request") "rqReport")) (EApp (EVar "typedFile") (EVar "target"))))) (arm (PCon "Ok" PWild) () (EIf (EVar "jsonMode") (EApp (EVar "testDie") (ELit (LString "medaka test --json: directory targets are not supported; pass a single file.mdk target"))) (EApp (EApp (EVar "runTestManyTargets") (EVar "request")) (EListLit (EVar "target")))))))
(DFunDef false "runTestTargets" ((PVar "request") (PVar "jsonMode") (PVar "targets")) (EIf (EVar "jsonMode") (EApp (EVar "testDie") (ELit (LString "medaka test --json: exactly one file.mdk target is supported"))) (EApp (EApp (EVar "runTestManyTargets") (EVar "request")) (EVar "targets"))))
(DTypeSig false "runTestProjectCmd" (TyFun (TyCon "TestRequest") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runTestProjectCmd" ((PVar "request")) (EBlock (DoLet false false (PVar "cwd") (EApp (EVar "canonicalOrSelf") (ELit (LString ".")))) (DoExpr (EMatch (EApp (EVar "findProjectRoot") (EVar "cwd")) (arm (PCon "None") () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: no target given and no medaka.toml in ")) (EApp (EVar "$core.display") (EVar "cwd"))) (ELit (LString " or any directory above it; pass a file.mdk or directory target, or run inside a project"))))) (arm (PCon "Some" (PVar "root")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: no target given; testing the project at ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "runTestManyTargets") (EVar "request")) (EListLit (EVar "root"))))))))))
(DTypeSig false "runTestJsonCmd" (TyFun (TyCon "TestOptions") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "runTestJsonCmd" ((PVar "options") (PVar "path")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "runJsonMode")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "pendingEnvelopeExtras")) (EMatch (EUnOp "!" (EVar "testSeedRef")) (arm (PCon "Some" (PVar "n")) () (EListLit (ETuple (ELit (LString "seed")) (EApp (EVar "JInt") (EVar "n"))))) (arm (PCon "None") () (EListLit))))) (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "record") (EApp (EApp (EApp (EVar "openTestRecord") (EVar "stdlibDir")) (EVar "path")) (EVar "buildSources"))) (DoLet false false (PVar "outcome") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EVar "stdlibDir"))) (ELam ((PVar "inputs")) (ELet false PWild (EApp (EVar "seedCheckPrelude") (EVar "inputs")) (EMatch (EApp (EApp (EVar "testSourceOrRefusal") (EVar "stdlibDir")) (EVar "path")) (arm (PCon "Err" (PVar "refusal")) () (EApp (EVar "Ok") (EApp (EVar "Err") (EVar "refusal")))) (arm (PCon "Ok" (PVar "source")) () (EApp (EApp (EApp (EApp (EApp (EVar "testJsonOutcome") (EVar "options")) (EVar "record")) (EVar "inputs")) (EVar "path")) (EVar "source")))))))) (DoLet false false (PVar "r") (EApp (EApp (EVar "map") (EApp (EApp (EVar "printTestJson") (EVar "options")) (EVar "path"))) (EVar "outcome"))) (DoExpr (EApp (EVar "closeTestRecord") (EVar "record"))) (DoExpr (EMatch (EVar "r") (arm (PCon "Err" (PVar "e")) () (EApp (EVar "testDie") (EVar "e"))) (arm (PCon "Ok" (PVar "ok")) () (EIf (EVar "ok") (EApp (EVar "flushStaleNoticeProse") (ELit LUnit)) (EApp (EVar "testExit") (ELit (LInt 1)))))))))
(DTypeSig false "printTestJson" (TyFun (TyCon "TestOptions") (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "printTestJson" ((PVar "options") (PVar "path") (PVar "outcome")) (EBlock (DoLet false false (PVar "report") (EApp (EApp (EApp (EVar "cliGradedTestReportJson") (EVar "path")) (EFieldAccess (EVar "options") "engines")) (EVar "outcome"))) (DoExpr (EApp (EVar "putStrLn") (EApp (EVar "render") (EApp (EApp (EVar "cliSeedOnFailure") (EVar "outcome")) (EVar "report"))))) (DoExpr (EApp (EVar "cliGradedTestReportOk") (EVar "outcome")))))
(DTypeSig false "testJsonOutcome" (TyFun (TyCon "TestOptions") (TyFun (TyApp (TyCon "Option") (TyCon "TestRecord")) (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport"))))))))))
(DFunDef false "testJsonOutcome" ((PVar "options") (PVar "record") (PVar "inputs") (PVar "path") (PVar "source")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "inputs") "pnStdlibDir")) (DoLet false false (PVar "target") (EApp (EApp (EApp (EVar "parsedTarget") (EVar "stdlibDir")) (EVar "path")) (EVar "source"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordSelected") (EVar "record")) (EListLit (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibDir"))) (ELit (LString "/runtime.mdk"))) (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibDir"))) (ELit (LString "/core.mdk"))) (EFieldAccess (EVar "inputs") "pnCoreSrc")))) (EVar "source")) (ELam (PWild) (EApp (EApp (EVar "selectedCounts") (EFieldAccess (EVar "options") "filter")) (EVar "target"))))) (DoExpr (EIf (EApp (EApp (EVar "filterMatchedNothing") (EFieldAccess (EVar "options") "filter")) (EVar "target")) (EApp (EVar "Err") (EApp (EVar "filterMatchedNothingText") (EVar "path"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "runTestGradedReport") (EVar "options")) (EVar "inputs")) (EVar "target")))))))
(DTypeSig false "testSourceOrRefusal" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "String"))))))
(DFunDef false "testSourceOrRefusal" ((PVar "stdlibDir") (PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "TestSetupError")) (EApp (EApp (EVar "readKeptTarget") (ELit (LString "test"))) (EVar "path")))) (ELam ((PVar "source")) (EMatch (EApp (EVar "parseTargetResult") (EVar "source")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "TestSetupError") (EApp (EApp (EApp (EApp (EApp (EVar "entryParseErrorText") (EVar "stdlibDir")) (EVar "source")) (EVar "path")) (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "path"))) (EVar "e"))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EVar "source")))))))
(DTypeSig false "runTestManyTargets" (TyFun (TyCon "TestRequest") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "runTestManyTargets" ((PVar "request") (PVar "targets")) (EBlock (DoLet false false (PVar "expanded") (EApp (EApp (EVar "map") (ELam ((PVar "target")) (EApp (EApp (EVar "expandTestTarget") (EApp (EVar "isSome") (EApp (EVar "findProjectRoot") (EVar "target")))) (EVar "target")))) (EVar "targets"))) (DoLet false false (PVar "files") (EApp (EApp (EVar "flatMap") (EVar "fst")) (EVar "expanded"))) (DoLet false false (PVar "unentered") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "expanded"))) (DoExpr (EApp (EApp (EVar "each") (EVar "ePutStrLn")) (EApp (EVar "toList") (EApp (EApp (EVar "unenteredNote") (EVar "files")) (EVar "unentered"))))) (DoExpr (EMatch (EVar "files") (arm (PList) () (EApp (EVar "dieMsg") (ELit (LString "medaka test: no .mdk files found")))) (arm PWild () (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "rtPath") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib/runtime.mdk")))) (DoLet false false (PVar "corePath") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib/core.mdk")))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "rosterOk") (EApp (EApp (EApp (EVar "checkTestMdkRoster") (EVar "targets")) (EVar "unentered")) (EVar "files"))) (DoExpr (EApp (EApp (EApp (EVar "reportSupervisedTrees") (EVar "stdlibDir")) (EVar "rtPath")) (EVar "corePath"))) (DoExpr (EIf (EBinOp "==" (EFieldAccess (EVar "request") "rqReport") (EVar "EveryRow")) (EApp (EApp (EVar "each") (EBinOp "<<" (EVar "ePutStrLn") (EVar "unheldNote"))) (EApp (EApp (EVar "profilesOf") (EVar "stdlibDir")) (EVar "targets"))) (ELit LUnit))) (DoLet false false (PVar "walk") (EApp (EApp (EApp (EVar "testFilesGo") (EVar "request")) (EVar "stdlibDir")) (EVar "files"))) (DoExpr (EIf (EBinOp "||" (EFieldAccess (EVar "walk") "walkFailed") (EApp (EVar "not") (EVar "rosterOk"))) (EBlock (DoExpr (EIf (EFieldAccess (EVar "walk") "walkSeed") (EApp (EVar "printTestSeedLine") (ELit LUnit)) (ELit LUnit))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))) (ELit LUnit)))))))))
(DTypeSig false "profilesOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "profilesOf" ((PVar "stdlibDir") (PVar "targets")) (EBlock (DoLet false true (PVar "profileAt") (ELam ((PVar "target")) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child that tests a file reports its manifest"))) (EApp (EApp (EVar "carryManifestProfile") (EVar "stdlibDir")) (EIf (EApp (EVar "isOk") (EApp (EVar "listDir") (EVar "target"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "/main.mdk"))) (EVar "target"))))) (DoLet false false (PVar "found") (EApp (EApp (EVar "map") (EVar "profileName")) (EUnOp "!" (EVar "selectedProfile")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "None"))) (DoExpr (EVar "found"))))) (DoExpr (EApp (EVar "unique") (EApp (EApp (EVar "filterMap") (EVar "profileAt")) (EVar "targets"))))))
(DTypeSig false "reportSupervisedTrees" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "reportSupervisedTrees" ((PVar "stdlibDir") (PVar "rtPath") (PVar "corePath")) (EMatch (ETuple (EApp (EVar "readFile") (EVar "rtPath")) (EApp (EVar "readFile") (EVar "corePath"))) (arm (PTuple (PCon "Ok" (PVar "rsrc")) (PCon "Ok" (PVar "csrc"))) () (EApp (EVar "reportChildTrees") (EApp (EApp (EApp (EVar "shippedInputs") (EVar "stdlibDir")) (EVar "rsrc")) (EVar "csrc")))) (arm PWild () (ELit LUnit))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "cli_args") ((mem "requireArgs" false))))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "flushStaleNoticeProse" false) (mem "dieMsg" false) (mem "seedCheckPrelude" false) (mem "reportChildTrees" false) (mem "testDie" false) (mem "testExit" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("driver" "prelude_sources") ((mem "readPreludeSources" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true) (mem "shippedInputs" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("args") ((mem "Args" true) (mem "flag" false) (mem "flagValue" false))))
(DUse false (UseGroup ("tools" "target_parse") ((mem "parsedTarget" false) (mem "parseTargetResult" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "readKeptTarget" false))))
(DUse false (UseGroup ("driver" "entry_file") ((mem "typedFile" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetSearchRoots" false) (mem "findProjectRoot" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "entryParseErrorText" false))))
(DUse false (UseGroup ("driver" "run_envelope") ((mem "pendingEnvelopeExtras" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "render" false))))
(DUse false (UseGroup ("eval" "abort") ((mem "runJsonMode" false))))
(DUse false (UseGroup ("tools" "test_cmd") ((mem "runTestGradedReport" false) (mem "runTestOne" false) (mem "unheldNote" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryManifestProfile" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "profileName" false) (mem "selectedProfile" false))))
(DUse false (UseGroup ("list") ((mem "unique" false))))
(DUse false (UseGroup ("tools" "test_json") ((mem "cliGradedTestReportOk" false) (mem "cliGradedTestReportJson" false) (mem "cliSeedOnFailure" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "testArgSpec" false) (mem "parseTestEngines" false) (mem "parseTestCasesFlag" false) (mem "parseTestIntFlag" false) (mem "parseTestQuiet" false) (mem "parseTestTimeoutFlag" false) (mem "adoptTestPolicy" false) (mem "enginesRootFault" false) (mem "PhaseScope" true) (mem "Report" true) (mem "TestOptions" true) (mem "TestRequest" true))))
(DUse false (UseGroup ("tools" "test_gate") ((mem "TestReportError" true))))
(DUse false (UseGroup ("tools" "test_report") ((mem "GradedReport" false))))
(DUse false (UseGroup ("tools" "test_seed") ((mem "initTestSeed" false) (mem "printTestSeedLine" false))))
(DUse false (UseGroup ("tools" "test_selection") ((mem "filterMatchedNothing" false) (mem "filterMatchedNothingText" false) (mem "selectedCounts" false))))
(DUse false (UseGroup ("tools" "test_walk") ((mem "checkTestMdkRoster" false) (mem "testFilesGo" false) (mem "unenteredNote" false))))
(DUse false (UseGroup ("tools" "test_worker") ((mem "runEvalWorkerCmd" false))))
(DUse false (UseGroup ("driver" "staleness_guard") ((mem "buildSources" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "PolicySource" true) (mem "testSeedRef" false) (mem "testTimeoutRef" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "seedPropRng" false))))
(DUse false (UseGroup ("tools" "test_record") ((mem "TestRecord" false) (mem "closeTestRecord" false) (mem "openTestRecord" false) (mem "recordSelected" false))))
(DUse false (UseGroup ("support" "cli_targets") ((mem "expandTestTarget" false))))
(DTypeSig true "runTestCmd" (TyFun (TyApp (TyCon "Option") (TyCon "PolicySource")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "runTestCmd" ((PVar "held") (PVar "argv0")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "testArgSpec")) (EVar "argv0"))) (DoExpr (EIf (EApp (EApp (EVar "flag") (ELit (LString "--eval-worker"))) (EVar "a")) (EBlock (DoExpr (EApp (EVar "flushStaleNoticeProse") (ELit LUnit))) (DoExpr (EApp (EVar "runEvalWorkerCmd") (EVar "a")))) (EMatch (EApp (EApp (EVar "requestOf") (EVar "held")) (EVar "a")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "testDie") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "request")) () (EMatch (EApp (EVar "enginesRootFault") (EFieldAccess (EFieldAccess (EVar "request") "rqOptions") "engines")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "testDie") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "runTestTargets") (EVar "request")) (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a"))) (EFieldAccess (EVar "a") "positionals"))))))))))
(DTypeSig false "requestOf" (TyFun (TyApp (TyCon "Option") (TyCon "PolicySource")) (TyFun (TyCon "Args") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "TestRequest"))))))
(DFunDef false "requestOf" ((PVar "held") (PVar "a")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseTestEngines") (EVar "a"))) (ELam ((PVar "engines")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseTestCasesFlag") (EVar "a"))) (ELam ((PVar "cases")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseTestIntFlag") (ELit (LString "--seed"))) (EVar "a"))) (ELam ((PVar "seed")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseTestQuiet") (EVar "a"))) (ELam ((PVar "report")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseTestTimeoutFlag") (EVar "a"))) (ELam ((PVar "timeout")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "testTimeoutRef")) (EVar "timeout")) (ELet false PWild (EMatch (EVar "seed") (arm (PCon "Some" (PVar "s")) () (EApp (EVar "seedPropRng") (EVar "s"))) (arm (PCon "None") () (ELit LUnit))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "initTestSeed") (ELit LUnit))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "adoptTestPolicy") (EVar "held")) (EVar "a")) (EVar "engines"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "Ok") (ERecordCreate "TestRequest" ((fa "rqOptions" (ERecordCreate "TestOptions" ((fa "engines" (EVar "engines")) (fa "cases" (EApp (EApp (EVar "optionOr") (ELit (LInt 100))) (EVar "cases"))) (fa "filter" (EApp (EApp (EVar "flagValue") (ELit (LString "--filter"))) (EVar "a"))) (fa "phases" (EVar "PropsAndTests"))))) (fa "rqReport" (EVar "report")) (fa "rqSeed" (EVar "seed"))))))))))))))))))))))))))
(DTypeSig false "runTestTargets" (TyFun (TyCon "TestRequest") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "runTestTargets" ((PVar "request") (PVar "jsonMode") (PList)) (EIf (EVar "jsonMode") (EApp (EVar "testDie") (ELit (LString "medaka test --json: needs a single file.mdk target; with no target, medaka test runs the whole enclosing project"))) (EApp (EVar "runTestProjectCmd") (EVar "request"))))
(DFunDef false "runTestTargets" ((PVar "request") (PVar "jsonMode") (PList (PVar "target"))) (EMatch (EApp (EVar "listDir") (EVar "target")) (arm (PCon "Err" PWild) () (EIf (EVar "jsonMode") (EApp (EApp (EVar "runTestJsonCmd") (EFieldAccess (EVar "request") "rqOptions")) (EApp (EVar "typedFile") (EVar "target"))) (EApp (EApp (EApp (EVar "runTestOne") (EFieldAccess (EVar "request") "rqOptions")) (EFieldAccess (EVar "request") "rqReport")) (EApp (EVar "typedFile") (EVar "target"))))) (arm (PCon "Ok" PWild) () (EIf (EVar "jsonMode") (EApp (EVar "testDie") (ELit (LString "medaka test --json: directory targets are not supported; pass a single file.mdk target"))) (EApp (EApp (EVar "runTestManyTargets") (EVar "request")) (EListLit (EVar "target")))))))
(DFunDef false "runTestTargets" ((PVar "request") (PVar "jsonMode") (PVar "targets")) (EIf (EVar "jsonMode") (EApp (EVar "testDie") (ELit (LString "medaka test --json: exactly one file.mdk target is supported"))) (EApp (EApp (EVar "runTestManyTargets") (EVar "request")) (EVar "targets"))))
(DTypeSig false "runTestProjectCmd" (TyFun (TyCon "TestRequest") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runTestProjectCmd" ((PVar "request")) (EBlock (DoLet false false (PVar "cwd") (EApp (EVar "canonicalOrSelf") (ELit (LString ".")))) (DoExpr (EMatch (EApp (EVar "findProjectRoot") (EVar "cwd")) (arm (PCon "None") () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: no target given and no medaka.toml in ")) (EApp (EVar "$core.display") (EVar "cwd"))) (ELit (LString " or any directory above it; pass a file.mdk or directory target, or run inside a project"))))) (arm (PCon "Some" (PVar "root")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: no target given; testing the project at ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "runTestManyTargets") (EVar "request")) (EListLit (EVar "root"))))))))))
(DTypeSig false "runTestJsonCmd" (TyFun (TyCon "TestOptions") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "runTestJsonCmd" ((PVar "options") (PVar "path")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "runJsonMode")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "pendingEnvelopeExtras")) (EMatch (EUnOp "!" (EVar "testSeedRef")) (arm (PCon "Some" (PVar "n")) () (EListLit (ETuple (ELit (LString "seed")) (EApp (EVar "JInt") (EVar "n"))))) (arm (PCon "None") () (EListLit))))) (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "record") (EApp (EApp (EApp (EVar "openTestRecord") (EVar "stdlibDir")) (EVar "path")) (EVar "buildSources"))) (DoLet false false (PVar "outcome") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EVar "stdlibDir"))) (ELam ((PVar "inputs")) (ELet false PWild (EApp (EVar "seedCheckPrelude") (EVar "inputs")) (EMatch (EApp (EApp (EVar "testSourceOrRefusal") (EVar "stdlibDir")) (EVar "path")) (arm (PCon "Err" (PVar "refusal")) () (EApp (EVar "Ok") (EApp (EVar "Err") (EVar "refusal")))) (arm (PCon "Ok" (PVar "source")) () (EApp (EApp (EApp (EApp (EApp (EVar "testJsonOutcome") (EVar "options")) (EVar "record")) (EVar "inputs")) (EVar "path")) (EVar "source")))))))) (DoLet false false (PVar "r") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "printTestJson") (EVar "options")) (EVar "path"))) (EVar "outcome"))) (DoExpr (EApp (EVar "closeTestRecord") (EVar "record"))) (DoExpr (EMatch (EVar "r") (arm (PCon "Err" (PVar "e")) () (EApp (EVar "testDie") (EVar "e"))) (arm (PCon "Ok" (PVar "ok")) () (EIf (EVar "ok") (EApp (EVar "flushStaleNoticeProse") (ELit LUnit)) (EApp (EVar "testExit") (ELit (LInt 1)))))))))
(DTypeSig false "printTestJson" (TyFun (TyCon "TestOptions") (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "printTestJson" ((PVar "options") (PVar "path") (PVar "outcome")) (EBlock (DoLet false false (PVar "report") (EApp (EApp (EApp (EVar "cliGradedTestReportJson") (EVar "path")) (EFieldAccess (EVar "options") "engines")) (EVar "outcome"))) (DoExpr (EApp (EVar "putStrLn") (EApp (EVar "render") (EApp (EApp (EVar "cliSeedOnFailure") (EVar "outcome")) (EVar "report"))))) (DoExpr (EApp (EVar "cliGradedTestReportOk") (EVar "outcome")))))
(DTypeSig false "testJsonOutcome" (TyFun (TyCon "TestOptions") (TyFun (TyApp (TyCon "Option") (TyCon "TestRecord")) (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport"))))))))))
(DFunDef false "testJsonOutcome" ((PVar "options") (PVar "record") (PVar "inputs") (PVar "path") (PVar "source")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "inputs") "pnStdlibDir")) (DoLet false false (PVar "target") (EApp (EApp (EApp (EVar "parsedTarget") (EVar "stdlibDir")) (EVar "path")) (EVar "source"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordSelected") (EVar "record")) (EListLit (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibDir"))) (ELit (LString "/runtime.mdk"))) (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibDir"))) (ELit (LString "/core.mdk"))) (EFieldAccess (EVar "inputs") "pnCoreSrc")))) (EVar "source")) (ELam (PWild) (EApp (EApp (EVar "selectedCounts") (EFieldAccess (EVar "options") "filter")) (EVar "target"))))) (DoExpr (EIf (EApp (EApp (EVar "filterMatchedNothing") (EFieldAccess (EVar "options") "filter")) (EVar "target")) (EApp (EVar "Err") (EApp (EVar "filterMatchedNothingText") (EVar "path"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "runTestGradedReport") (EVar "options")) (EVar "inputs")) (EVar "target")))))))
(DTypeSig false "testSourceOrRefusal" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "String"))))))
(DFunDef false "testSourceOrRefusal" ((PVar "stdlibDir") (PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "TestSetupError")) (EApp (EApp (EVar "readKeptTarget") (ELit (LString "test"))) (EVar "path")))) (ELam ((PVar "source")) (EMatch (EApp (EVar "parseTargetResult") (EVar "source")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "TestSetupError") (EApp (EApp (EApp (EApp (EApp (EVar "entryParseErrorText") (EVar "stdlibDir")) (EVar "source")) (EVar "path")) (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "path"))) (EVar "e"))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EVar "source")))))))
(DTypeSig false "runTestManyTargets" (TyFun (TyCon "TestRequest") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "runTestManyTargets" ((PVar "request") (PVar "targets")) (EBlock (DoLet false false (PVar "expanded") (EApp (EApp (EMethodRef "map") (ELam ((PVar "target")) (EApp (EApp (EVar "expandTestTarget") (EApp (EVar "isSome") (EApp (EVar "findProjectRoot") (EVar "target")))) (EVar "target")))) (EVar "targets"))) (DoLet false false (PVar "files") (EApp (EApp (EDictApp "flatMap") (EVar "fst")) (EVar "expanded"))) (DoLet false false (PVar "unentered") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "expanded"))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "ePutStrLn")) (EApp (EMethodRef "toList") (EApp (EApp (EVar "unenteredNote") (EVar "files")) (EVar "unentered"))))) (DoExpr (EMatch (EVar "files") (arm (PList) () (EApp (EVar "dieMsg") (ELit (LString "medaka test: no .mdk files found")))) (arm PWild () (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "rtPath") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib/runtime.mdk")))) (DoLet false false (PVar "corePath") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib/core.mdk")))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "rosterOk") (EApp (EApp (EApp (EVar "checkTestMdkRoster") (EVar "targets")) (EVar "unentered")) (EVar "files"))) (DoExpr (EApp (EApp (EApp (EVar "reportSupervisedTrees") (EVar "stdlibDir")) (EVar "rtPath")) (EVar "corePath"))) (DoExpr (EIf (EBinOp "==" (EFieldAccess (EVar "request") "rqReport") (EVar "EveryRow")) (EApp (EApp (EDictApp "each") (EBinOp "<<" (EVar "ePutStrLn") (EVar "unheldNote"))) (EApp (EApp (EVar "profilesOf") (EVar "stdlibDir")) (EVar "targets"))) (ELit LUnit))) (DoLet false false (PVar "walk") (EApp (EApp (EApp (EVar "testFilesGo") (EVar "request")) (EVar "stdlibDir")) (EVar "files"))) (DoExpr (EIf (EBinOp "||" (EFieldAccess (EVar "walk") "walkFailed") (EApp (EVar "not") (EVar "rosterOk"))) (EBlock (DoExpr (EIf (EFieldAccess (EVar "walk") "walkSeed") (EApp (EVar "printTestSeedLine") (ELit LUnit)) (ELit LUnit))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))) (ELit LUnit)))))))))
(DTypeSig false "profilesOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "profilesOf" ((PVar "stdlibDir") (PVar "targets")) (EBlock (DoLet false true (PVar "profileAt") (ELam ((PVar "target")) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child that tests a file reports its manifest"))) (EApp (EApp (EVar "carryManifestProfile") (EVar "stdlibDir")) (EIf (EApp (EVar "isOk") (EApp (EVar "listDir") (EVar "target"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "/main.mdk"))) (EVar "target"))))) (DoLet false false (PVar "found") (EApp (EApp (EMethodRef "map") (EVar "profileName")) (EUnOp "!" (EVar "selectedProfile")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "None"))) (DoExpr (EVar "found"))))) (DoExpr (EApp (EVar "unique") (EApp (EApp (EMethodRef "filterMap") (EVar "profileAt")) (EVar "targets"))))))
(DTypeSig false "reportSupervisedTrees" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "reportSupervisedTrees" ((PVar "stdlibDir") (PVar "rtPath") (PVar "corePath")) (EMatch (ETuple (EApp (EVar "readFile") (EVar "rtPath")) (EApp (EVar "readFile") (EVar "corePath"))) (arm (PTuple (PCon "Ok" (PVar "rsrc")) (PCon "Ok" (PVar "csrc"))) () (EApp (EVar "reportChildTrees") (EApp (EApp (EApp (EVar "shippedInputs") (EVar "stdlibDir")) (EVar "rsrc")) (EVar "csrc")))) (arm PWild () (ELit LUnit))))
