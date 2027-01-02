# META
source_lines=645
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/test_cmd.mdk — `medaka test` of one file, from its path to its
-- report: the arm that prints and the arm that returns the rows as data, and
-- whether the compiled engines share one probe (`mergingEngine`).
--
-- Both arms gate a file, prepare its trees and run its phases through the same
-- functions, so they cannot disagree on what the file's rows are.  Each phase and
-- each step before it is a module of its own (`tools/test_*.mdk`); this one holds
-- only their order.  The probe decision is here because it reads the prepared
-- trees and the property phase, which `tools/native_probe.mdk` cannot import
-- without a cycle.

import tools.target_parse.{
  TestTarget(..), parseTargetResult, targetExamples, targetPropLines,
  targetUnder
}
import driver.loader.{namelessFault}
import driver.load_graph.{packageFaultsOf}
import driver.search_roots.{targetSearchRoots}
import driver.source_read.{readKeptTarget}
import driver.install_root.{installedRoot}
import driver.prelude_sources.{readPreludeSources}
import driver.interface_files.{PreludeInputs}
import driver.profile_select.{carryManifestProfile}
import types.target_profile.{profileName, selectedProfile}
import eval.abort.{currentEvalFile}
import tools.doctest.{
  RunResult, Engine, engineName, DoctestBatch, hasUseDecls, exampleExpected,
  printNotRun
}
import tools.native_probe.{NativeArmResults, runMergedNativeArms}
import tools.probe_backend.{ProbeSubject(..), probeBackendOf}
import tools.prop_runner.{hasProps}
import tools.test_pins.{TargetPins}
import tools.test_pins_report.{
  GradedProp, GradedTest, gradeProps, gradeTests, knownRedCountProps,
  knownRedCountTests
}
import driver.front_gate.{entryParseErrorText}
import support.util.{envOr, listLen, isNonEmptyL, anyList, preludeModuleId}
import support.path.{dirOf, baseOf, canonicalOrSelf}
import support.stage_count.{stageExit}
import tools.test_decls.{
  nativeTestArmsOf, testDeclsReportPinned, testRowsForPins
}
import tools.test_doctests.{doctestReport, runChosenOn}
import tools.test_gate.{
  TestReportError(..), gateRefusal, loadFailure, printRefusal, refusalKind,
  renderTestReportError
}
import tools.test_options.{
  Report(..), TestOptions, engineNotReady, enginesReady
}
import tools.test_props.{nativePropPhase, propsReportPinned}
import tools.test_report.{
  GradedReport(..), Tally(..), cliCountFailedGradedProps,
  cliCountFailedGradedTests, cliCountPassedGradedProps,
  cliCountPassedGradedTests, gradedTestHumanFailureCounts, noTally,
  printGradedPropRows, printGradedTestRows, printPropSummary, printTotalLine,
  notRunClosing, quietPropRows, reportDoctests, tallyAdd, gradedTestNotRunCount,
  printUnbuilt, unbuiltProps, unbuiltTestReasons
}
import tools.test_seed.{armAbortReport}
import tools.test_selection.{
  filterExamplesByName, filterMatchedNothing, filterMatchedNothingNotice,
  loadTargetPins, notRunLines, runsLaterPhases, runsTests
}
import tools.test_trees.{
  EngineRows(..), MultiRequest(..), ProgramTrees, StdlibTrees(..), TestPrelude,
  heldByGroup, holdTestPrelude, phaseTrees, prepareMulti,
  singleExamplesResolved, singleFileGate, singlePhaseTrees, testPrelude,
  treeUseOf, unreadTrees
}
import tools.test_walk.{walkAckEnv, walkAckLine}
import tools.test_worker.{evalWorkerFor, interpretedDoctests}

-- Whether every doctest, `test "…"` and `prop "…"` of the file passed.  A file with
-- none passed; one that cannot be read, or whose prelude cannot, did not.
--
-- `options.engines` names the engines, each of which reports its own results,
-- `options.cases` the samples a property takes, and `options.filter` a text the
-- names of what runs contain.  The prelude is read from the directory of `runtimeP`,
-- so `coreP` must be the `core.mdk` beside it; any other path is refused.
export
runTest : TestOptions ->
  Report ->
  String ->
  String ->
  String ->
  List String ->
  <IO> Bool
runTest options report runtimeP coreP target roots
  | not (besideRuntime runtimeP coreP) =
    ePutStrLn
      "error: `core.mdk` must be the one beside `runtime.mdk`, got `\{coreP}`"
    False
  | otherwise = match prepareTarget options.engines (dirOf runtimeP) target
    Err failure =>
      printRefusal target "not loaded" (renderTestReportError failure)
      False
    Ok _ => runTestUnderProfile options report runtimeP target roots

-- What a target needs before anything is built, in the order it is checked:
-- the package graph of the target's load, judged as `medaka check` judges it
-- with the stdlib directory [stdlibDir]; every selected engine's tools; then
-- the target's project profile.  The first failure: a package fault as the
-- load failure `check` prints, a missing tool as the error line to print.  The
-- profile step selects the manifest's profile and reports nothing, since the
-- graph already judged the manifest.
prepareTarget : List Engine ->
  String ->
  String ->
  <IO> Result TestReportError Unit
prepareTarget engines stdlibDir target =
  let roots = targetSearchRoots stdlibDir target
  match orElse (namelessFault target) (packageFaultsOf target roots)
    Some le => Err (loadFailure stdlibDir target le)
    None => match enginesReady engines
      Err m => Err (TestSetupError (engineNotReady target m))
      Ok _ =>
        bestEffort
          "the package graph judged the manifest above"
          (carryManifestProfile stdlibDir target)
        Ok ()

-- Is [coreP] the `core.mdk` in the directory [runtimeP] is in?  The directories
-- are compared resolved, so `//`, `.` and a symlinked directory name the same
-- place however they are spelled.
besideRuntime : String -> String -> <IO> Bool
besideRuntime runtimeP coreP =
  baseOf coreP == "core.mdk"
    && canonicalOrSelf (dirOf coreP) == canonicalOrSelf (dirOf runtimeP)

-- What a run says of a project with the target profile [profile]: it is the `main` of
-- a program that the profile judges, and a run has nothing to say of a test's row.
export
unheldNote : String -> String
unheldNote profile =
  "note: the project's target profile `\{profile}` judges what `main` performs; no test is held to it, so a test that passes may use what the target does not serve"

-- `runTest` once the target's project profile is the selected one.
runTestUnderProfile : TestOptions ->
  Report ->
  String ->
  String ->
  List String ->
  <IO> Bool
runTestUnderProfile options report runtimeP path roots =
  -- A run of several files says it once for all of them.
  if report == EveryRow && envOr walkAckEnv "" == "" then
    each (ePutStrLn << unheldNote << profileName) (toList !selectedProfile)
  match readPreludeSources (dirOf runtimeP)
    Err e =>
      printRefusal path "no prelude" e
      False
    Ok inputs => match readKeptTarget "test" path
      Err e =>
        printRefusal path "not readable" e
        False
      -- A parse error in the target's own source must print the same located
      -- `file:L:C:` diagnostic `medaka check` prints, not the unlocated panic that
      -- the memoized `targetRaw` under `targetUnder` would raise.  So gate on
      -- the non-panicking `parseTargetResult` first; returning False makes the
      -- caller exit nonzero.
      Ok source => match parseTargetResult source
        Err e =>
          printRefusal
            path
            "parse error"
            (entryParseErrorText (dirOf runtimeP) source path roots e)
          False
        Ok _ =>
          let target = targetUnder roots path source
          match loadTargetPins target
            Err err =>
              printRefusal path "pin error" err
              False
            Ok pins =>
              holdTestPrelude True inputs
              -- The prelude halves go through the content-keyed `desugaredPrelude`
              -- memo; only the user source is parsed and desugared fresh here.
              driveAll report TestRun {
                options = options,
                prelude = testPrelude inputs,
                target = target,
                pins = pins,
              }

-- One run of a file: what was asked of it, the prelude and the file it reads, and the
-- failures the file is pinned to have.
data TestRun = TestRun {
  options : TestOptions,
  prelude : TestPrelude,
  target : TestTarget,
  pins : TargetPins,
}

driveAll : Report -> TestRun -> <IO> Bool
driveAll report run
  | hasUseDecls run.target.decls = driveMulti report run
  | otherwise = match singleFileGate run.prelude run.target
    Err err =>
      refuse run err
      False
    Ok held => driveSingle report run held

refuse : TestRun -> TestReportError -> <IO> Unit
refuse run err =
  printRefusal run.target.path (refusalKind err) (gateRefusal run.target err)

driveMulti : Report -> TestRun -> <IO> Bool
driveMulti report run =
  currentEvalFile := run.target.path
  let examples =
    filterExamplesByName run.options.filter (targetExamples run.target.source)
  let gated = prepareMulti MultiRequest {
    prelude = run.prelude,
    target = run.target,
    treeUse = treeUseOf run.options.engines run.target,
    examples = examples,
    stdlibTrees = FromShippedFiles,
    held = _ => heldByGroup run.options run.target,
  }
  match gated
    Err err =>
      refuse run err
      False
    Ok (prepared, judged) =>
      if filterMatchedNothing run.options.filter run.target then
        filterMatchedNothingNotice run.target.path
        False
      else
        let trees = phaseTrees run.options.engines run.target prepared
        let merged = multiNativeRuns run trees judged
        armAbortReport run.options.engines
        let interpreted = interpretedDoctests run.options run.prelude run.target
        let (doctestsOk, doctests) =
          runDoctests report run interpreted merged judged
        let (laterOk, later) = runLaterPhases report run trees merged
        closeReport run (doctestsOk && laterOk) (doctests :: later)

-- The prelude-only arm.  Its prop and `test "…"` phases share one elaboration,
-- which does not happen for a module that declares nothing for it to run.
driveSingle : Report -> TestRun -> Option ProgramTrees -> <IO> Bool
driveSingle report run held =
  currentEvalFile := run.target.path
  let examples =
    filterExamplesByName run.options.filter (targetExamples run.target.source)
  if filterMatchedNothing run.options.filter run.target then
    filterMatchedNothingNotice run.target.path
    False
  else
    let (batch, _) = singleExamplesResolved run.prelude run.target examples
    let elaborate =
      _ => singlePhaseTrees run.options.engines run.prelude run.target held
    let (early, merged) = singleNativeRuns run elaborate batch
    armAbortReport run.options.engines
    let interpreted = interpretedDoctests run.options run.prelude run.target
    let (doctestsOk, doctests) = runDoctests report run interpreted merged batch
    let (laterOk, later) =
      if runsLaterPhases run.options run.target then
        let trees = match early
          Some elaborated => elaborated
          None => elaborate ()
        runLaterPhases report run trees merged
      else
        (True, [])
    closeReport run (doctestsOk && laterOk) (doctests :: later)

-- The phases after the doctests, in order: the interpreter worker, which
-- answers for both, then the properties, then the `test "…"` decls.  The
-- tallies are one per phase.
runLaterPhases : Report ->
  TestRun ->
  Result String ProgramTrees ->
  Option NativeArmResults ->
  <IO> (Bool, List Tally)
runLaterPhases report run trees merged =
  let worker = evalWorkerFor run.options run.prelude run.target run.pins trees
  let rows = EngineRows { merged, worker }
  let (propsOk, props) = runPropsPinned report run trees rows
  let (testsOk, tests) = runTestDeclsPinned report run rows
  (propsOk && testsOk, [props, tests])

-- `runLaterPhases` with the graded rows returned and nothing printed.
laterPhaseRows : TestRun ->
  Result String ProgramTrees ->
  Option NativeArmResults ->
  <IO> (List GradedProp, List GradedTest)
laterPhaseRows run trees merged =
  let worker = evalWorkerFor run.options run.prelude run.target run.pins trees
  let rows = EngineRows { merged, worker }
  let props = propsReportPinned run.options run.target run.pins trees rows
  let tests = testDeclsReportPinned run.options run.target run.pins rows
  (gradeProps run.pins props, gradeTests run.pins (testRowsForPins tests))

-- Ends a printed report: why its programs did not build, when one did not, the total
-- over its phases, then how many lines read as an example and were not run.  Such a
-- line compared its result with nothing, so the file did not pass whatever
-- its tests did, and that is the report's last line.  Returns whether the
-- file passed.
closeReport : TestRun -> Bool -> List Tally -> <IO> Bool
closeReport run ok tallies =
  let noneRan = printUnbuilt run.target.path tallies
  if not noneRan then printTotalLine run.options.engines run.target.path tallies
  match notRunLines run.options.filter run.target
    [] => ok
    missed =>
      putStrLn (notRunClosing run.target.path (listLen missed))
      False

-- The compiled arms share one merged probe when one compiled engine runs alone,
-- the file is not the prelude, and its arms would otherwise build two probes or
-- more.  The prelude keeps one probe per arm: neither arm's probe splices its
-- source, so there is no copy for them to share.  A file
-- with a smoke example also keeps them.  A smoke example is a unit function its
-- own section calls (`native_doctest.mdk` `valueLine`), so a merged binary would
-- run it once; the split stands only because no gate measures the merged probe
-- for such a file.  Under a second engine the property plan would be made before the
-- interpreter's doctest elaboration, between it and the later reads of the
-- pair, so those runs keep one probe per arm.
mergingEngine : TestRun -> DoctestBatch -> Option Engine
mergingEngine run batch = match run.options.engines
  [engine] if isSome (probeBackendOf engine)
    && run.target.moduleId /= preludeModuleId
    && not (anyList (e => isNone (exampleExpected e)) batch.examples)
    && nativeProbeCount run engine batch >= 2 => Some engine
  _ => None

-- The probes the compiled arms build one per arm: the doctests, the batch of
-- ordinary tests, each test pinned as an expected error of [engine], and the
-- properties.
nativeProbeCount : TestRun -> Engine -> DoctestBatch -> Int
nativeProbeCount run engine batch =
  let doctests = if isNonEmptyL batch.examples then 1 else 0
  let tests = match nativeTestArmsOf run.options run.target run.pins engine
    Some (_, pinned) => 1 + listLen pinned
    None => 0
  let props = if hasProps run.target.decls then 1 else 0
  doctests + tests + props

-- `nativeRunsFor` on the import-bearing arm, whose pair is already prepared.
multiNativeRuns : TestRun ->
  Result String ProgramTrees ->
  DoctestBatch ->
  <IO> Option NativeArmResults
multiNativeRuns run trees batch =
  nativeRunsFor (mergingEngine run batch) run trees batch

-- `nativeRunsFor` on the prelude-only arm, with the pair it prepares early when
-- the merged probe needs it: a merged probe plans the properties before the
-- doctest phase, and the native doctest arm reads no tree, so nothing that
-- phase evaluates is elaborated in between.  The first component is that early
-- pair, None when each arm runs on a probe of its own; [trees] builds it.
singleNativeRuns : TestRun ->
  (Unit -> <IO> Result String ProgramTrees) ->
  DoctestBatch ->
  <IO> (Option (Result String ProgramTrees), Option NativeArmResults)
singleNativeRuns run trees batch =
  let merging = mergingEngine run batch
  let early =
    if isSome merging && runsLaterPhases run.options run.target then
      Some (trees ())
    else
      None
  let merged = nativeRunsFor merging run (optionOr unreadTrees early) batch
  (early, merged)

-- The compiled arms' results from one merged probe (`tools/native_probe.mdk`)
-- run before the phases, or None when each arm runs on a probe of its own.
-- [merging] is the engine whose arms merge (`mergingEngine`); [trees] what the
-- property phase reads.
nativeRunsFor : Option Engine ->
  TestRun ->
  Result String ProgramTrees ->
  DoctestBatch ->
  <IO> Option NativeArmResults
nativeRunsFor merging run trees batch = do
  engine <- merging
  backend <- probeBackendOf engine
  Some
    (runMergedNativeArms
      (ProbeSubject backend run.target.path run.target.source)
      (if isNonEmptyL batch.examples then Some batch else None)
      (nativeTestArmsOf run.options run.target run.pins engine)
      (nativePropPhase run.options run.target run.pins engine trees))

runDoctests : Report ->
  TestRun ->
  (DoctestBatch -> <IO> RunResult) ->
  Option NativeArmResults ->
  DoctestBatch ->
  <IO> (Bool, Tally)
runDoctests report run interpreted merged batch =
  match report
    EveryRow => putStrLn ("running doctests in " ++ run.target.path)
    OmitPlainPasses => ()
  printNotRun run.target.path (notRunLines run.options.filter run.target)
  match batch.examples
    [] =>
      match report
        EveryRow => putStrLn "  (no doctests found)"
        OmitPlainPasses => ()
      (True, noTally)
    _ => runEngines run.options.engines report run.target.path (engine =>
      runChosenOn engine run.target interpreted merged batch)

-- Run the doctests under each requested engine in turn, AND-ing pass/fail
-- across engines. With exactly one engine (the default `[EngNative]`, or
-- `--engines eval`) no engine tag is printed and only ONE build/run happens.
-- With more than one, each engine's block is labelled so the reports (and
-- their independent pass/fail) don't run together.
runEngines : List Engine ->
  Report ->
  String ->
  (Engine -> <IO> RunResult) ->
  <IO> (Bool, Tally)
runEngines [engine] report path run = reportDoctests report path (run engine)
runEngines engines report path run = runEnginesTagged engines report path run

runEnginesTagged : List Engine ->
  Report ->
  String ->
  (Engine -> <IO> RunResult) ->
  <IO> (Bool, Tally)
runEnginesTagged engines report path run = go engines
  where
    go [] = (True, noTally)
    go (engine :: rest) =
      putStrLn ""
      putStrLn "-- \{engineName engine} --"
      let (ok, tally) = reportDoctests report path (run engine)
      let (restOk, restTally) = go rest
      (ok && restOk, tallyAdd tally restTally)

-- Evaluate the file's `prop "…"` decls in the shared elaboration's root
-- environment.  `evalModulesRootEnvFacts` exposes the prelude globals (eq/compare)
-- the prop bodies need, and the bodies themselves come from the ELABORATED root
-- module (dict-passed call sites) so the file's own `=>`-constrained fns (set's
-- `fromList`/`wellFormed`) get their leading dict argument — raw bodies would
-- under-apply the now-dict-passed call and `force` a partial closure, so every
-- prop would "fail".
runPropsPinned : Report ->
  TestRun ->
  Result String ProgramTrees ->
  EngineRows ->
  <IO> (Bool, Tally)
runPropsPinned report run trees rows
  | not (hasProps run.target.decls) = (True, noTally)
  | otherwise = match trees
    Err err =>
      ePutStrLn err
      (False, noTally)
    Ok _ =>
      let graded =
        gradeProps
          run.pins
          (propsReportPinned run.options run.target run.pins trees rows)
      let unbuilt = toList (unbuiltProps graded)
      let ok = match unbuilt
        [] => printPropSection report run.target.path graded
        _ => False
      (
        ok,
        Tally {
          tallyPassed = cliCountPassedGradedProps graded,
          tallyFailed = cliCountFailedGradedProps graded,
          tallyErrors = 0,
          tallyKnownRed = knownRedCountProps graded,
          tallyNotRun = if isEmpty unbuilt then 0 else listLen graded,
          tallyUnbuilt = unbuilt,
        },
      )

printPropSection : Report -> String -> List GradedProp -> <IO> Bool
printPropSection report target graded =
  let ok = printGradedPropRows None (quietPropRows report graded)
  printPropSummary target graded
  ok

-- ── test phase ──────────────────────────────────────────────────────────────
-- Runs, and prints, only for a file that declares `test "…"`.  Each body is
-- evaluated to an `Expectation` and reported as a doctest is.  A panic in a body is
-- not caught and ends the run.  The bodies come from the elaborated root module, so
-- that their calls of `expectEqual` and the like carry the dictionary argument.

-- `engines` selects the execution engine(s) the same way the doctest phase's
-- does, and each engine's block is labelled when there is more than one.
runTestDeclsPinned : Report -> TestRun -> EngineRows -> <IO> (Bool, Tally)
runTestDeclsPinned report run rows
  | not (runsTests run.options run.target) = (True, noTally)
  | otherwise =
    let graded =
      gradeTests
        run.pins
        (testRowsForPins
          (testDeclsReportPinned run.options run.target run.pins rows))
    let ok =
      printGradedTestRows run.options.engines report run.target.path graded
    (
      ok,
      Tally {
        tallyPassed = cliCountPassedGradedTests graded,
        tallyFailed = cliCountFailedGradedTests graded,
        tallyErrors = snd (gradedTestHumanFailureCounts graded),
        tallyKnownRed = knownRedCountTests graded,
        tallyNotRun = gradedTestNotRunCount graded,
        tallyUnbuilt = unbuiltTestReasons graded,
      },
    )

-- ── the structured report: `--json` and `medaka mcp`'s medaka_test ───────────
-- The printing arm's run returned as data.  It loads, gates and runs a file
-- through the functions the printing arm uses, so the two cannot disagree on
-- what a file's rows are, only on how they are shown.  A file its gate refuses
-- returns that error and no rows.  The rows keep each raw result beside its pin
-- verdict; the status and the counts are read off the verdict.
--
-- Rows are under the engines the caller asks for.  An interpreter-only run cannot
-- see a miscompile, so a caller that asked for the interpreter presents its rows
-- as passing under eval, never as an unqualified pass.
--
-- Under `PropsOnly` the `test "…"` phase is not evaluated: medaka_test passes it,
-- because the tool does not report that phase.
export
runTestGradedReport : TestOptions ->
  PreludeInputs ->
  TestTarget ->
  <IO> Result TestReportError GradedReport
runTestGradedReport options inputs target = do
  _ <- prepareTarget options.engines inputs.pnStdlibDir target.path
  pins <- mapErr TestSetupError (loadTargetPins target)
  reportPinned options inputs target pins

-- `runTestGradedReport` once the target's project profile is the selected one.
reportPinned : TestOptions ->
  PreludeInputs ->
  TestTarget ->
  TargetPins ->
  <IO> Result TestReportError GradedReport
reportPinned options inputs target pins =
  let run = TestRun {
    options = options,
    prelude = testPrelude inputs,
    target = target,
    pins = pins,
  }
  -- A panic during a graded run names the target, as `driveSingle`/`driveMulti`
  -- do for the printing arm.
  currentEvalFile := target.path
  if hasUseDecls target.decls then
    reportMulti run
  else
    map (held => reportSingle run held) (singleFileGate run.prelude target)

-- The import-bearing arm of `runTestGradedReport`: the SAME one load + one
-- elaboration + one gate `medaka test`'s printing arm uses (`driveMulti`), so
-- MCP and the CLI can never disagree about a module.
reportMulti : TestRun -> <IO> Result TestReportError GradedReport
reportMulti run =
  let examples =
    filterExamplesByName run.options.filter (targetExamples run.target.source)
  let gated = prepareMulti MultiRequest {
    prelude = run.prelude,
    target = run.target,
    treeUse = treeUseOf run.options.engines run.target,
    examples = examples,
    stdlibTrees = FromSource,
    held = _ => False,
  }
  map
    ((prepared, judged) =>
      let trees = phaseTrees run.options.engines run.target prepared
      let merged = multiNativeRuns run trees judged
      armAbortReport run.options.engines
      let doctests =
        doctestReport
          run.options
          run.target
          (interpretedDoctests run.options run.prelude run.target)
          merged
          judged
      let (props, tests) = laterPhaseRows run trees merged
      GradedReport {
        doctests = doctests,
        props = props,
        propLines = reportedPropLines run.target props,
        tests = tests,
        notRun = notRunLines run.options.filter run.target,
      })
    gated

-- The prelude-only arm: the prop and `test "…"` phases share one elaboration,
-- which is not built for a module that declares nothing for it to run.
reportSingle : TestRun -> Option ProgramTrees -> <IO> GradedReport
reportSingle run held =
  let examples =
    filterExamplesByName run.options.filter (targetExamples run.target.source)
  let (batch, _) = singleExamplesResolved run.prelude run.target examples
  let elaborate =
    _ => singlePhaseTrees run.options.engines run.prelude run.target held
  let (early, merged) = singleNativeRuns run elaborate batch
  armAbortReport run.options.engines
  let doctests =
    doctestReport
      run.options
      run.target
      (interpretedDoctests run.options run.prelude run.target)
      merged
      batch
  let (props, tests) =
    if runsLaterPhases run.options run.target then
      let trees = match early
        Some elaborated => elaborated
        None => elaborate ()
      laterPhaseRows run trees merged
    else
      ([], [])
  GradedReport {
    doctests = doctests,
    props = props,
    propLines = reportedPropLines run.target props,
    tests = tests,
    notRun = notRunLines run.options.filter run.target,
  }

-- The lines a report's property rows need: none when it has no such row.
reportedPropLines : TestTarget -> List a -> List (String, Int)
reportedPropLines _ [] = []
reportedPropLines target _ = targetPropLines target.source

-- Original single-file path, unchanged: read <MEDAKA_ROOT>/stdlib sources,
-- build search roots, run `runTest`, exit 1 on any failure/read-error.
export
runTestOne : TestOptions -> Report -> String -> <IO> Unit
runTestOne options report target =
  let root = installedRoot ()
  let rtPath = root ++ "/stdlib/runtime.mdk"
  let corePath = root ++ "/stdlib/core.mdk"
  let stdlibDir = root ++ "/stdlib"
  let roots = targetSearchRoots stdlibDir target
  let ok = runTest options report rtPath corePath target roots
  if not ok then
    stageExit 1
  else if envOr walkAckEnv "" == target then
    putStrLn (walkAckLine target)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "target_parse") ((mem "TestTarget" true) (mem "parseTargetResult" false) (mem "targetExamples" false) (mem "targetPropLines" false) (mem "targetUnder" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "namelessFault" false))))
(DUse false (UseGroup ("driver" "load_graph") ((mem "packageFaultsOf" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetSearchRoots" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "readKeptTarget" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("driver" "prelude_sources") ((mem "readPreludeSources" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryManifestProfile" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "profileName" false) (mem "selectedProfile" false))))
(DUse false (UseGroup ("eval" "abort") ((mem "currentEvalFile" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "RunResult" false) (mem "Engine" false) (mem "engineName" false) (mem "DoctestBatch" false) (mem "hasUseDecls" false) (mem "exampleExpected" false) (mem "printNotRun" false))))
(DUse false (UseGroup ("tools" "native_probe") ((mem "NativeArmResults" false) (mem "runMergedNativeArms" false))))
(DUse false (UseGroup ("tools" "probe_backend") ((mem "ProbeSubject" true) (mem "probeBackendOf" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "hasProps" false))))
(DUse false (UseGroup ("tools" "test_pins") ((mem "TargetPins" false))))
(DUse false (UseGroup ("tools" "test_pins_report") ((mem "GradedProp" false) (mem "GradedTest" false) (mem "gradeProps" false) (mem "gradeTests" false) (mem "knownRedCountProps" false) (mem "knownRedCountTests" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "entryParseErrorText" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false) (mem "listLen" false) (mem "isNonEmptyL" false) (mem "anyList" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "baseOf" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("tools" "test_decls") ((mem "nativeTestArmsOf" false) (mem "testDeclsReportPinned" false) (mem "testRowsForPins" false))))
(DUse false (UseGroup ("tools" "test_doctests") ((mem "doctestReport" false) (mem "runChosenOn" false))))
(DUse false (UseGroup ("tools" "test_gate") ((mem "TestReportError" true) (mem "gateRefusal" false) (mem "loadFailure" false) (mem "printRefusal" false) (mem "refusalKind" false) (mem "renderTestReportError" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "Report" true) (mem "TestOptions" false) (mem "engineNotReady" false) (mem "enginesReady" false))))
(DUse false (UseGroup ("tools" "test_props") ((mem "nativePropPhase" false) (mem "propsReportPinned" false))))
(DUse false (UseGroup ("tools" "test_report") ((mem "GradedReport" true) (mem "Tally" true) (mem "cliCountFailedGradedProps" false) (mem "cliCountFailedGradedTests" false) (mem "cliCountPassedGradedProps" false) (mem "cliCountPassedGradedTests" false) (mem "gradedTestHumanFailureCounts" false) (mem "noTally" false) (mem "printGradedPropRows" false) (mem "printGradedTestRows" false) (mem "printPropSummary" false) (mem "printTotalLine" false) (mem "notRunClosing" false) (mem "quietPropRows" false) (mem "reportDoctests" false) (mem "tallyAdd" false) (mem "gradedTestNotRunCount" false) (mem "printUnbuilt" false) (mem "unbuiltProps" false) (mem "unbuiltTestReasons" false))))
(DUse false (UseGroup ("tools" "test_seed") ((mem "armAbortReport" false))))
(DUse false (UseGroup ("tools" "test_selection") ((mem "filterExamplesByName" false) (mem "filterMatchedNothing" false) (mem "filterMatchedNothingNotice" false) (mem "loadTargetPins" false) (mem "notRunLines" false) (mem "runsLaterPhases" false) (mem "runsTests" false))))
(DUse false (UseGroup ("tools" "test_trees") ((mem "EngineRows" true) (mem "MultiRequest" true) (mem "ProgramTrees" false) (mem "StdlibTrees" true) (mem "TestPrelude" false) (mem "heldByGroup" false) (mem "holdTestPrelude" false) (mem "phaseTrees" false) (mem "prepareMulti" false) (mem "singleExamplesResolved" false) (mem "singleFileGate" false) (mem "singlePhaseTrees" false) (mem "testPrelude" false) (mem "treeUseOf" false) (mem "unreadTrees" false))))
(DUse false (UseGroup ("tools" "test_walk") ((mem "walkAckEnv" false) (mem "walkAckLine" false))))
(DUse false (UseGroup ("tools" "test_worker") ((mem "evalWorkerFor" false) (mem "interpretedDoctests" false))))
(DTypeSig true "runTest" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool")))))))))
(DFunDef false "runTest" ((PVar "options") (PVar "report") (PVar "runtimeP") (PVar "coreP") (PVar "target") (PVar "roots")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "besideRuntime") (EVar "runtimeP")) (EVar "coreP"))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "error: `core.mdk` must be the one beside `runtime.mdk`, got `")) (EApp (EVar "$core.display") (EVar "coreP"))) (ELit (LString "`"))))) (DoExpr (EVar "False"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "prepareTarget") (EFieldAccess (EVar "options") "engines")) (EApp (EVar "dirOf") (EVar "runtimeP"))) (EVar "target")) (arm (PCon "Err" (PVar "failure")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "printRefusal") (EVar "target")) (ELit (LString "not loaded"))) (EApp (EVar "renderTestReportError") (EVar "failure")))) (DoExpr (EVar "False")))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "runTestUnderProfile") (EVar "options")) (EVar "report")) (EVar "runtimeP")) (EVar "target")) (EVar "roots")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "prepareTarget" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "Unit")))))))
(DFunDef false "prepareTarget" ((PVar "engines") (PVar "stdlibDir") (PVar "target")) (EBlock (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoExpr (EMatch (EApp (EApp (EVar "orElse") (EApp (EVar "namelessFault") (EVar "target"))) (EApp (EApp (EVar "packageFaultsOf") (EVar "target")) (EVar "roots"))) (arm (PCon "Some" (PVar "le")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "loadFailure") (EVar "stdlibDir")) (EVar "target")) (EVar "le")))) (arm (PCon "None") () (EMatch (EApp (EVar "enginesReady") (EVar "engines")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EApp (EVar "TestSetupError") (EApp (EApp (EVar "engineNotReady") (EVar "target")) (EVar "m"))))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the package graph judged the manifest above"))) (EApp (EApp (EVar "carryManifestProfile") (EVar "stdlibDir")) (EVar "target")))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))))))))
(DTypeSig false "besideRuntime" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "besideRuntime" ((PVar "runtimeP") (PVar "coreP")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "baseOf") (EVar "coreP")) (ELit (LString "core.mdk"))) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EVar "coreP"))) (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EVar "runtimeP"))))))
(DTypeSig true "unheldNote" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unheldNote" ((PVar "profile")) (EBinOp "++" (EBinOp "++" (ELit (LString "note: the project's target profile `")) (EApp (EVar "$core.display") (EVar "profile"))) (ELit (LString "` judges what `main` performs; no test is held to it, so a test that passes may use what the target does not serve"))))
(DTypeSig false "runTestUnderProfile" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool"))))))))
(DFunDef false "runTestUnderProfile" ((PVar "options") (PVar "report") (PVar "runtimeP") (PVar "path") (PVar "roots")) (EBlock (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "report") (EVar "EveryRow")) (EBinOp "==" (EApp (EApp (EVar "envOr") (EVar "walkAckEnv")) (ELit (LString ""))) (ELit (LString "")))) (EApp (EApp (EVar "each") (EBinOp "<<" (EBinOp "<<" (EVar "ePutStrLn") (EVar "unheldNote")) (EVar "profileName"))) (EApp (EVar "toList") (EUnOp "!" (EVar "selectedProfile")))) (ELit LUnit))) (DoExpr (EMatch (EApp (EVar "readPreludeSources") (EApp (EVar "dirOf") (EVar "runtimeP"))) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "printRefusal") (EVar "path")) (ELit (LString "no prelude"))) (EVar "e"))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PVar "inputs")) () (EMatch (EApp (EApp (EVar "readKeptTarget") (ELit (LString "test"))) (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "printRefusal") (EVar "path")) (ELit (LString "not readable"))) (EVar "e"))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PVar "source")) () (EMatch (EApp (EVar "parseTargetResult") (EVar "source")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "printRefusal") (EVar "path")) (ELit (LString "parse error"))) (EApp (EApp (EApp (EApp (EApp (EVar "entryParseErrorText") (EApp (EVar "dirOf") (EVar "runtimeP"))) (EVar "source")) (EVar "path")) (EVar "roots")) (EVar "e")))) (DoExpr (EVar "False")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "target") (EApp (EApp (EApp (EVar "targetUnder") (EVar "roots")) (EVar "path")) (EVar "source"))) (DoExpr (EMatch (EApp (EVar "loadTargetPins") (EVar "target")) (arm (PCon "Err" (PVar "err")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "printRefusal") (EVar "path")) (ELit (LString "pin error"))) (EVar "err"))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PVar "pins")) () (EBlock (DoExpr (EApp (EApp (EVar "holdTestPrelude") (EVar "True")) (EVar "inputs"))) (DoExpr (EApp (EApp (EVar "driveAll") (EVar "report")) (ERecordCreate "TestRun" ((fa "options" (EVar "options")) (fa "prelude" (EApp (EVar "testPrelude") (EVar "inputs"))) (fa "target" (EVar "target")) (fa "pins" (EVar "pins"))))))))))))))))))))
(DData Private "TestRun" () ((variant "TestRun" (ConNamed (field "options" (TyCon "TestOptions")) (field "prelude" (TyCon "TestPrelude")) (field "target" (TyCon "TestTarget")) (field "pins" (TyCon "TargetPins"))))) ())
(DTypeSig false "driveAll" (TyFun (TyCon "Report") (TyFun (TyCon "TestRun") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "driveAll" ((PVar "report") (PVar "run")) (EIf (EApp (EVar "hasUseDecls") (EFieldAccess (EFieldAccess (EVar "run") "target") "decls")) (EApp (EApp (EVar "driveMulti") (EVar "report")) (EVar "run")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "singleFileGate") (EFieldAccess (EVar "run") "prelude")) (EFieldAccess (EVar "run") "target")) (arm (PCon "Err" (PVar "err")) () (EBlock (DoExpr (EApp (EApp (EVar "refuse") (EVar "run")) (EVar "err"))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PVar "held")) () (EApp (EApp (EApp (EVar "driveSingle") (EVar "report")) (EVar "run")) (EVar "held")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "refuse" (TyFun (TyCon "TestRun") (TyFun (TyCon "TestReportError") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "refuse" ((PVar "run") (PVar "err")) (EApp (EApp (EApp (EVar "printRefusal") (EFieldAccess (EFieldAccess (EVar "run") "target") "path")) (EApp (EVar "refusalKind") (EVar "err"))) (EApp (EApp (EVar "gateRefusal") (EFieldAccess (EVar "run") "target")) (EVar "err"))))
(DTypeSig false "driveMulti" (TyFun (TyCon "Report") (TyFun (TyCon "TestRun") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "driveMulti" ((PVar "report") (PVar "run")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EFieldAccess (EFieldAccess (EVar "run") "target") "path"))) (DoLet false false (PVar "examples") (EApp (EApp (EVar "filterExamplesByName") (EFieldAccess (EFieldAccess (EVar "run") "options") "filter")) (EApp (EVar "targetExamples") (EFieldAccess (EFieldAccess (EVar "run") "target") "source")))) (DoLet false false (PVar "gated") (EApp (EVar "prepareMulti") (ERecordCreate "MultiRequest" ((fa "prelude" (EFieldAccess (EVar "run") "prelude")) (fa "target" (EFieldAccess (EVar "run") "target")) (fa "treeUse" (EApp (EApp (EVar "treeUseOf") (EFieldAccess (EFieldAccess (EVar "run") "options") "engines")) (EFieldAccess (EVar "run") "target"))) (fa "examples" (EVar "examples")) (fa "stdlibTrees" (EVar "FromShippedFiles")) (fa "held" (ELam (PWild) (EApp (EApp (EVar "heldByGroup") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "target")))))))) (DoExpr (EMatch (EVar "gated") (arm (PCon "Err" (PVar "err")) () (EBlock (DoExpr (EApp (EApp (EVar "refuse") (EVar "run")) (EVar "err"))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PTuple (PVar "prepared") (PVar "judged"))) () (EIf (EApp (EApp (EVar "filterMatchedNothing") (EFieldAccess (EFieldAccess (EVar "run") "options") "filter")) (EFieldAccess (EVar "run") "target")) (EBlock (DoExpr (EApp (EVar "filterMatchedNothingNotice") (EFieldAccess (EFieldAccess (EVar "run") "target") "path"))) (DoExpr (EVar "False"))) (EBlock (DoLet false false (PVar "trees") (EApp (EApp (EApp (EVar "phaseTrees") (EFieldAccess (EFieldAccess (EVar "run") "options") "engines")) (EFieldAccess (EVar "run") "target")) (EVar "prepared"))) (DoLet false false (PVar "merged") (EApp (EApp (EApp (EVar "multiNativeRuns") (EVar "run")) (EVar "trees")) (EVar "judged"))) (DoExpr (EApp (EVar "armAbortReport") (EFieldAccess (EFieldAccess (EVar "run") "options") "engines"))) (DoLet false false (PVar "interpreted") (EApp (EApp (EApp (EVar "interpretedDoctests") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "prelude")) (EFieldAccess (EVar "run") "target"))) (DoLet false false (PTuple (PVar "doctestsOk") (PVar "doctests")) (EApp (EApp (EApp (EApp (EApp (EVar "runDoctests") (EVar "report")) (EVar "run")) (EVar "interpreted")) (EVar "merged")) (EVar "judged"))) (DoLet false false (PTuple (PVar "laterOk") (PVar "later")) (EApp (EApp (EApp (EApp (EVar "runLaterPhases") (EVar "report")) (EVar "run")) (EVar "trees")) (EVar "merged"))) (DoExpr (EApp (EApp (EApp (EVar "closeReport") (EVar "run")) (EBinOp "&&" (EVar "doctestsOk") (EVar "laterOk"))) (EBinOp "::" (EVar "doctests") (EVar "later")))))))))))
(DTypeSig false "driveSingle" (TyFun (TyCon "Report") (TyFun (TyCon "TestRun") (TyFun (TyApp (TyCon "Option") (TyCon "ProgramTrees")) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "driveSingle" ((PVar "report") (PVar "run") (PVar "held")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EFieldAccess (EFieldAccess (EVar "run") "target") "path"))) (DoLet false false (PVar "examples") (EApp (EApp (EVar "filterExamplesByName") (EFieldAccess (EFieldAccess (EVar "run") "options") "filter")) (EApp (EVar "targetExamples") (EFieldAccess (EFieldAccess (EVar "run") "target") "source")))) (DoExpr (EIf (EApp (EApp (EVar "filterMatchedNothing") (EFieldAccess (EFieldAccess (EVar "run") "options") "filter")) (EFieldAccess (EVar "run") "target")) (EBlock (DoExpr (EApp (EVar "filterMatchedNothingNotice") (EFieldAccess (EFieldAccess (EVar "run") "target") "path"))) (DoExpr (EVar "False"))) (EBlock (DoLet false false (PTuple (PVar "batch") PWild) (EApp (EApp (EApp (EVar "singleExamplesResolved") (EFieldAccess (EVar "run") "prelude")) (EFieldAccess (EVar "run") "target")) (EVar "examples"))) (DoLet false false (PVar "elaborate") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "singlePhaseTrees") (EFieldAccess (EFieldAccess (EVar "run") "options") "engines")) (EFieldAccess (EVar "run") "prelude")) (EFieldAccess (EVar "run") "target")) (EVar "held")))) (DoLet false false (PTuple (PVar "early") (PVar "merged")) (EApp (EApp (EApp (EVar "singleNativeRuns") (EVar "run")) (EVar "elaborate")) (EVar "batch"))) (DoExpr (EApp (EVar "armAbortReport") (EFieldAccess (EFieldAccess (EVar "run") "options") "engines"))) (DoLet false false (PVar "interpreted") (EApp (EApp (EApp (EVar "interpretedDoctests") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "prelude")) (EFieldAccess (EVar "run") "target"))) (DoLet false false (PTuple (PVar "doctestsOk") (PVar "doctests")) (EApp (EApp (EApp (EApp (EApp (EVar "runDoctests") (EVar "report")) (EVar "run")) (EVar "interpreted")) (EVar "merged")) (EVar "batch"))) (DoLet false false (PTuple (PVar "laterOk") (PVar "later")) (EIf (EApp (EApp (EVar "runsLaterPhases") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "target")) (EBlock (DoLet false false (PVar "trees") (EMatch (EVar "early") (arm (PCon "Some" (PVar "elaborated")) () (EVar "elaborated")) (arm (PCon "None") () (EApp (EVar "elaborate") (ELit LUnit))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "runLaterPhases") (EVar "report")) (EVar "run")) (EVar "trees")) (EVar "merged")))) (ETuple (EVar "True") (EListLit)))) (DoExpr (EApp (EApp (EApp (EVar "closeReport") (EVar "run")) (EBinOp "&&" (EVar "doctestsOk") (EVar "laterOk"))) (EBinOp "::" (EVar "doctests") (EVar "later")))))))))
(DTypeSig false "runLaterPhases" (TyFun (TyCon "Report") (TyFun (TyCon "TestRun") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "Tally")))))))))
(DFunDef false "runLaterPhases" ((PVar "report") (PVar "run") (PVar "trees") (PVar "merged")) (EBlock (DoLet false false (PVar "worker") (EApp (EApp (EApp (EApp (EApp (EVar "evalWorkerFor") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "prelude")) (EFieldAccess (EVar "run") "target")) (EFieldAccess (EVar "run") "pins")) (EVar "trees"))) (DoLet false false (PVar "rows") (EHeadAnnot (EApp (EVar "$core.fromEntries") (EListLit (EVar "merged") (EVar "worker"))) (TyApp (TyCon "EngineRows") (TyVar "_a")))) (DoLet false false (PTuple (PVar "propsOk") (PVar "props")) (EApp (EApp (EApp (EApp (EVar "runPropsPinned") (EVar "report")) (EVar "run")) (EVar "trees")) (EVar "rows"))) (DoLet false false (PTuple (PVar "testsOk") (PVar "tests")) (EApp (EApp (EApp (EVar "runTestDeclsPinned") (EVar "report")) (EVar "run")) (EVar "rows"))) (DoExpr (ETuple (EBinOp "&&" (EVar "propsOk") (EVar "testsOk")) (EListLit (EVar "props") (EVar "tests"))))))
(DTypeSig false "laterPhaseRows" (TyFun (TyCon "TestRun") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "GradedProp")) (TyApp (TyCon "List") (TyCon "GradedTest"))))))))
(DFunDef false "laterPhaseRows" ((PVar "run") (PVar "trees") (PVar "merged")) (EBlock (DoLet false false (PVar "worker") (EApp (EApp (EApp (EApp (EApp (EVar "evalWorkerFor") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "prelude")) (EFieldAccess (EVar "run") "target")) (EFieldAccess (EVar "run") "pins")) (EVar "trees"))) (DoLet false false (PVar "rows") (EHeadAnnot (EApp (EVar "$core.fromEntries") (EListLit (EVar "merged") (EVar "worker"))) (TyApp (TyCon "EngineRows") (TyVar "_a")))) (DoLet false false (PVar "props") (EApp (EApp (EApp (EApp (EApp (EVar "propsReportPinned") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "target")) (EFieldAccess (EVar "run") "pins")) (EVar "trees")) (EVar "rows"))) (DoLet false false (PVar "tests") (EApp (EApp (EApp (EApp (EVar "testDeclsReportPinned") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "target")) (EFieldAccess (EVar "run") "pins")) (EVar "rows"))) (DoExpr (ETuple (EApp (EApp (EVar "gradeProps") (EFieldAccess (EVar "run") "pins")) (EVar "props")) (EApp (EApp (EVar "gradeTests") (EFieldAccess (EVar "run") "pins")) (EApp (EVar "testRowsForPins") (EVar "tests")))))))
(DTypeSig false "closeReport" (TyFun (TyCon "TestRun") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Tally")) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "closeReport" ((PVar "run") (PVar "ok") (PVar "tallies")) (EBlock (DoLet false false (PVar "noneRan") (EApp (EApp (EVar "printUnbuilt") (EFieldAccess (EFieldAccess (EVar "run") "target") "path")) (EVar "tallies"))) (DoExpr (EIf (EApp (EVar "not") (EVar "noneRan")) (EApp (EApp (EApp (EVar "printTotalLine") (EFieldAccess (EFieldAccess (EVar "run") "options") "engines")) (EFieldAccess (EFieldAccess (EVar "run") "target") "path")) (EVar "tallies")) (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EVar "notRunLines") (EFieldAccess (EFieldAccess (EVar "run") "options") "filter")) (EFieldAccess (EVar "run") "target")) (arm (PList) () (EVar "ok")) (arm (PVar "missed") () (EBlock (DoExpr (EApp (EVar "putStrLn") (EApp (EApp (EVar "notRunClosing") (EFieldAccess (EFieldAccess (EVar "run") "target") "path")) (EApp (EVar "listLen") (EVar "missed"))))) (DoExpr (EVar "False"))))))))
(DTypeSig false "mergingEngine" (TyFun (TyCon "TestRun") (TyFun (TyCon "DoctestBatch") (TyApp (TyCon "Option") (TyCon "Engine")))))
(DFunDef false "mergingEngine" ((PVar "run") (PVar "batch")) (EMatch (EFieldAccess (EFieldAccess (EVar "run") "options") "engines") (arm (PList (PVar "engine")) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "probeBackendOf") (EVar "engine"))) (EBinOp "/=" (EFieldAccess (EFieldAccess (EVar "run") "target") "moduleId") (EVar "preludeModuleId"))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EApp (EVar "isNone") (EApp (EVar "exampleExpected") (EVar "e"))))) (EFieldAccess (EVar "batch") "examples")))) (EBinOp ">=" (EApp (EApp (EApp (EVar "nativeProbeCount") (EVar "run")) (EVar "engine")) (EVar "batch")) (ELit (LInt 2)))))) (EApp (EVar "Some") (EVar "engine"))) (arm PWild () (EVar "None"))))
(DTypeSig false "nativeProbeCount" (TyFun (TyCon "TestRun") (TyFun (TyCon "Engine") (TyFun (TyCon "DoctestBatch") (TyCon "Int")))))
(DFunDef false "nativeProbeCount" ((PVar "run") (PVar "engine") (PVar "batch")) (EBlock (DoLet false false (PVar "doctests") (EIf (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "batch") "examples")) (ELit (LInt 1)) (ELit (LInt 0)))) (DoLet false false (PVar "tests") (EMatch (EApp (EApp (EApp (EApp (EVar "nativeTestArmsOf") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "target")) (EFieldAccess (EVar "run") "pins")) (EVar "engine")) (arm (PCon "Some" (PTuple PWild (PVar "pinned"))) () (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "listLen") (EVar "pinned")))) (arm (PCon "None") () (ELit (LInt 0))))) (DoLet false false (PVar "props") (EIf (EApp (EVar "hasProps") (EFieldAccess (EFieldAccess (EVar "run") "target") "decls")) (ELit (LInt 1)) (ELit (LInt 0)))) (DoExpr (EBinOp "+" (EBinOp "+" (EVar "doctests") (EVar "tests")) (EVar "props")))))
(DTypeSig false "multiNativeRuns" (TyFun (TyCon "TestRun") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "NativeArmResults")))))))
(DFunDef false "multiNativeRuns" ((PVar "run") (PVar "trees") (PVar "batch")) (EApp (EApp (EApp (EApp (EVar "nativeRunsFor") (EApp (EApp (EVar "mergingEngine") (EVar "run")) (EVar "batch"))) (EVar "run")) (EVar "trees")) (EVar "batch")))
(DTypeSig false "singleNativeRuns" (TyFun (TyCon "TestRun") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")))) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees"))) (TyApp (TyCon "Option") (TyCon "NativeArmResults"))))))))
(DFunDef false "singleNativeRuns" ((PVar "run") (PVar "trees") (PVar "batch")) (EBlock (DoLet false false (PVar "merging") (EApp (EApp (EVar "mergingEngine") (EVar "run")) (EVar "batch"))) (DoLet false false (PVar "early") (EIf (EBinOp "&&" (EApp (EVar "isSome") (EVar "merging")) (EApp (EApp (EVar "runsLaterPhases") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "target"))) (EApp (EVar "Some") (EApp (EVar "trees") (ELit LUnit))) (EVar "None"))) (DoLet false false (PVar "merged") (EApp (EApp (EApp (EApp (EVar "nativeRunsFor") (EVar "merging")) (EVar "run")) (EApp (EApp (EVar "optionOr") (EVar "unreadTrees")) (EVar "early"))) (EVar "batch"))) (DoExpr (ETuple (EVar "early") (EVar "merged")))))
(DTypeSig false "nativeRunsFor" (TyFun (TyApp (TyCon "Option") (TyCon "Engine")) (TyFun (TyCon "TestRun") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "NativeArmResults"))))))))
(DFunDef false "nativeRunsFor" ((PVar "merging") (PVar "run") (PVar "trees") (PVar "batch")) (EApp (EApp (EVar "$core.andThen") (EVar "merging")) (ELam ((PVar "engine")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "probeBackendOf") (EVar "engine"))) (ELam ((PVar "backend")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "runMergedNativeArms") (EApp (EApp (EApp (EVar "ProbeSubject") (EVar "backend")) (EFieldAccess (EFieldAccess (EVar "run") "target") "path")) (EFieldAccess (EFieldAccess (EVar "run") "target") "source"))) (EIf (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "batch") "examples")) (EApp (EVar "Some") (EVar "batch")) (EVar "None"))) (EApp (EApp (EApp (EApp (EVar "nativeTestArmsOf") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "target")) (EFieldAccess (EVar "run") "pins")) (EVar "engine"))) (EApp (EApp (EApp (EApp (EApp (EVar "nativePropPhase") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "target")) (EFieldAccess (EVar "run") "pins")) (EVar "engine")) (EVar "trees")))))))))
(DTypeSig false "runDoctests" (TyFun (TyCon "Report") (TyFun (TyCon "TestRun") (TyFun (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyCon "RunResult"))) (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally")))))))))
(DFunDef false "runDoctests" ((PVar "report") (PVar "run") (PVar "interpreted") (PVar "merged") (PVar "batch")) (EBlock (DoExpr (EMatch (EVar "report") (arm (PCon "EveryRow") () (EApp (EVar "putStrLn") (EBinOp "++" (ELit (LString "running doctests in ")) (EFieldAccess (EFieldAccess (EVar "run") "target") "path")))) (arm (PCon "OmitPlainPasses") () (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "printNotRun") (EFieldAccess (EFieldAccess (EVar "run") "target") "path")) (EApp (EApp (EVar "notRunLines") (EFieldAccess (EFieldAccess (EVar "run") "options") "filter")) (EFieldAccess (EVar "run") "target")))) (DoExpr (EMatch (EFieldAccess (EVar "batch") "examples") (arm (PList) () (EBlock (DoExpr (EMatch (EVar "report") (arm (PCon "EveryRow") () (EApp (EVar "putStrLn") (ELit (LString "  (no doctests found)")))) (arm (PCon "OmitPlainPasses") () (ELit LUnit)))) (DoExpr (ETuple (EVar "True") (EVar "noTally"))))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "runEngines") (EFieldAccess (EFieldAccess (EVar "run") "options") "engines")) (EVar "report")) (EFieldAccess (EFieldAccess (EVar "run") "target") "path")) (ELam ((PVar "engine")) (EApp (EApp (EApp (EApp (EApp (EVar "runChosenOn") (EVar "engine")) (EFieldAccess (EVar "run") "target")) (EVar "interpreted")) (EVar "merged")) (EVar "batch")))))))))
(DTypeSig false "runEngines" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Engine") (TyEffect ("IO") None (TyCon "RunResult"))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally"))))))))
(DFunDef false "runEngines" ((PList (PVar "engine")) (PVar "report") (PVar "path") (PVar "run")) (EApp (EApp (EApp (EVar "reportDoctests") (EVar "report")) (EVar "path")) (EApp (EVar "run") (EVar "engine"))))
(DFunDef false "runEngines" ((PVar "engines") (PVar "report") (PVar "path") (PVar "run")) (EApp (EApp (EApp (EApp (EVar "runEnginesTagged") (EVar "engines")) (EVar "report")) (EVar "path")) (EVar "run")))
(DTypeSig false "runEnginesTagged" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Engine") (TyEffect ("IO") None (TyCon "RunResult"))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally"))))))))
(DFunDef false "runEnginesTagged" ((PVar "engines") (PVar "report") (PVar "path") (PVar "run")) (ELetGroup ((lgb "go" (clause ((PList)) (ETuple (EVar "True") (EVar "noTally"))) (clause ((PCons (PVar "engine") (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "putStrLn") (ELit (LString "")))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "-- ")) (EApp (EVar "$core.display") (EApp (EVar "engineName") (EVar "engine")))) (ELit (LString " --"))))) (DoLet false false (PTuple (PVar "ok") (PVar "tally")) (EApp (EApp (EApp (EVar "reportDoctests") (EVar "report")) (EVar "path")) (EApp (EVar "run") (EVar "engine")))) (DoLet false false (PTuple (PVar "restOk") (PVar "restTally")) (EApp (EVar "go") (EVar "rest"))) (DoExpr (ETuple (EBinOp "&&" (EVar "ok") (EVar "restOk")) (EApp (EApp (EVar "tallyAdd") (EVar "tally")) (EVar "restTally")))))))) (EApp (EVar "go") (EVar "engines"))))
(DTypeSig false "runPropsPinned" (TyFun (TyCon "Report") (TyFun (TyCon "TestRun") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "EngineRows") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally"))))))))
(DFunDef false "runPropsPinned" ((PVar "report") (PVar "run") (PVar "trees") (PVar "rows")) (EIf (EApp (EVar "not") (EApp (EVar "hasProps") (EFieldAccess (EFieldAccess (EVar "run") "target") "decls"))) (ETuple (EVar "True") (EVar "noTally")) (EIf (EVar "otherwise") (EMatch (EVar "trees") (arm (PCon "Err" (PVar "err")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "err"))) (DoExpr (ETuple (EVar "False") (EVar "noTally"))))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "graded") (EApp (EApp (EVar "gradeProps") (EFieldAccess (EVar "run") "pins")) (EApp (EApp (EApp (EApp (EApp (EVar "propsReportPinned") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "target")) (EFieldAccess (EVar "run") "pins")) (EVar "trees")) (EVar "rows")))) (DoLet false false (PVar "unbuilt") (EApp (EVar "toList") (EApp (EVar "unbuiltProps") (EVar "graded")))) (DoLet false false (PVar "ok") (EMatch (EVar "unbuilt") (arm (PList) () (EApp (EApp (EApp (EVar "printPropSection") (EVar "report")) (EFieldAccess (EFieldAccess (EVar "run") "target") "path")) (EVar "graded"))) (arm PWild () (EVar "False")))) (DoExpr (ETuple (EVar "ok") (ERecordCreate "Tally" ((fa "tallyPassed" (EApp (EVar "cliCountPassedGradedProps") (EVar "graded"))) (fa "tallyFailed" (EApp (EVar "cliCountFailedGradedProps") (EVar "graded"))) (fa "tallyErrors" (ELit (LInt 0))) (fa "tallyKnownRed" (EApp (EVar "knownRedCountProps") (EVar "graded"))) (fa "tallyNotRun" (EIf (EApp (EVar "isEmpty") (EVar "unbuilt")) (ELit (LInt 0)) (EApp (EVar "listLen") (EVar "graded")))) (fa "tallyUnbuilt" (EVar "unbuilt"))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "printPropSection" (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "printPropSection" ((PVar "report") (PVar "target") (PVar "graded")) (EBlock (DoLet false false (PVar "ok") (EApp (EApp (EVar "printGradedPropRows") (EVar "None")) (EApp (EApp (EVar "quietPropRows") (EVar "report")) (EVar "graded")))) (DoExpr (EApp (EApp (EVar "printPropSummary") (EVar "target")) (EVar "graded"))) (DoExpr (EVar "ok"))))
(DTypeSig false "runTestDeclsPinned" (TyFun (TyCon "Report") (TyFun (TyCon "TestRun") (TyFun (TyCon "EngineRows") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally")))))))
(DFunDef false "runTestDeclsPinned" ((PVar "report") (PVar "run") (PVar "rows")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "runsTests") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "target"))) (ETuple (EVar "True") (EVar "noTally")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "graded") (EApp (EApp (EVar "gradeTests") (EFieldAccess (EVar "run") "pins")) (EApp (EVar "testRowsForPins") (EApp (EApp (EApp (EApp (EVar "testDeclsReportPinned") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "target")) (EFieldAccess (EVar "run") "pins")) (EVar "rows"))))) (DoLet false false (PVar "ok") (EApp (EApp (EApp (EApp (EVar "printGradedTestRows") (EFieldAccess (EFieldAccess (EVar "run") "options") "engines")) (EVar "report")) (EFieldAccess (EFieldAccess (EVar "run") "target") "path")) (EVar "graded"))) (DoExpr (ETuple (EVar "ok") (ERecordCreate "Tally" ((fa "tallyPassed" (EApp (EVar "cliCountPassedGradedTests") (EVar "graded"))) (fa "tallyFailed" (EApp (EVar "cliCountFailedGradedTests") (EVar "graded"))) (fa "tallyErrors" (EApp (EVar "snd") (EApp (EVar "gradedTestHumanFailureCounts") (EVar "graded")))) (fa "tallyKnownRed" (EApp (EVar "knownRedCountTests") (EVar "graded"))) (fa "tallyNotRun" (EApp (EVar "gradedTestNotRunCount") (EVar "graded"))) (fa "tallyUnbuilt" (EApp (EVar "unbuiltTestReasons") (EVar "graded")))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "runTestGradedReport" (TyFun (TyCon "TestOptions") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")))))))
(DFunDef false "runTestGradedReport" ((PVar "options") (PVar "inputs") (PVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "prepareTarget") (EFieldAccess (EVar "options") "engines")) (EFieldAccess (EVar "inputs") "pnStdlibDir")) (EFieldAccess (EVar "target") "path"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "TestSetupError")) (EApp (EVar "loadTargetPins") (EVar "target")))) (ELam ((PVar "pins")) (EApp (EApp (EApp (EApp (EVar "reportPinned") (EVar "options")) (EVar "inputs")) (EVar "target")) (EVar "pins")))))))
(DTypeSig false "reportPinned" (TyFun (TyCon "TestOptions") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport"))))))))
(DFunDef false "reportPinned" ((PVar "options") (PVar "inputs") (PVar "target") (PVar "pins")) (EBlock (DoLet false false (PVar "run") (ERecordCreate "TestRun" ((fa "options" (EVar "options")) (fa "prelude" (EApp (EVar "testPrelude") (EVar "inputs"))) (fa "target" (EVar "target")) (fa "pins" (EVar "pins"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EFieldAccess (EVar "target") "path"))) (DoExpr (EIf (EApp (EVar "hasUseDecls") (EFieldAccess (EVar "target") "decls")) (EApp (EVar "reportMulti") (EVar "run")) (EApp (EApp (EVar "map") (ELam ((PVar "held")) (EApp (EApp (EVar "reportSingle") (EVar "run")) (EVar "held")))) (EApp (EApp (EVar "singleFileGate") (EFieldAccess (EVar "run") "prelude")) (EVar "target")))))))
(DTypeSig false "reportMulti" (TyFun (TyCon "TestRun") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")))))
(DFunDef false "reportMulti" ((PVar "run")) (EBlock (DoLet false false (PVar "examples") (EApp (EApp (EVar "filterExamplesByName") (EFieldAccess (EFieldAccess (EVar "run") "options") "filter")) (EApp (EVar "targetExamples") (EFieldAccess (EFieldAccess (EVar "run") "target") "source")))) (DoLet false false (PVar "gated") (EApp (EVar "prepareMulti") (ERecordCreate "MultiRequest" ((fa "prelude" (EFieldAccess (EVar "run") "prelude")) (fa "target" (EFieldAccess (EVar "run") "target")) (fa "treeUse" (EApp (EApp (EVar "treeUseOf") (EFieldAccess (EFieldAccess (EVar "run") "options") "engines")) (EFieldAccess (EVar "run") "target"))) (fa "examples" (EVar "examples")) (fa "stdlibTrees" (EVar "FromSource")) (fa "held" (ELam (PWild) (EVar "False"))))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "prepared") (PVar "judged"))) (EBlock (DoLet false false (PVar "trees") (EApp (EApp (EApp (EVar "phaseTrees") (EFieldAccess (EFieldAccess (EVar "run") "options") "engines")) (EFieldAccess (EVar "run") "target")) (EVar "prepared"))) (DoLet false false (PVar "merged") (EApp (EApp (EApp (EVar "multiNativeRuns") (EVar "run")) (EVar "trees")) (EVar "judged"))) (DoExpr (EApp (EVar "armAbortReport") (EFieldAccess (EFieldAccess (EVar "run") "options") "engines"))) (DoLet false false (PVar "doctests") (EApp (EApp (EApp (EApp (EApp (EVar "doctestReport") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "target")) (EApp (EApp (EApp (EVar "interpretedDoctests") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "prelude")) (EFieldAccess (EVar "run") "target"))) (EVar "merged")) (EVar "judged"))) (DoLet false false (PTuple (PVar "props") (PVar "tests")) (EApp (EApp (EApp (EVar "laterPhaseRows") (EVar "run")) (EVar "trees")) (EVar "merged"))) (DoExpr (ERecordCreate "GradedReport" ((fa "doctests" (EVar "doctests")) (fa "props" (EVar "props")) (fa "propLines" (EApp (EApp (EVar "reportedPropLines") (EFieldAccess (EVar "run") "target")) (EVar "props"))) (fa "tests" (EVar "tests")) (fa "notRun" (EApp (EApp (EVar "notRunLines") (EFieldAccess (EFieldAccess (EVar "run") "options") "filter")) (EFieldAccess (EVar "run") "target"))))))))) (EVar "gated")))))
(DTypeSig false "reportSingle" (TyFun (TyCon "TestRun") (TyFun (TyApp (TyCon "Option") (TyCon "ProgramTrees")) (TyEffect ("IO") None (TyCon "GradedReport")))))
(DFunDef false "reportSingle" ((PVar "run") (PVar "held")) (EBlock (DoLet false false (PVar "examples") (EApp (EApp (EVar "filterExamplesByName") (EFieldAccess (EFieldAccess (EVar "run") "options") "filter")) (EApp (EVar "targetExamples") (EFieldAccess (EFieldAccess (EVar "run") "target") "source")))) (DoLet false false (PTuple (PVar "batch") PWild) (EApp (EApp (EApp (EVar "singleExamplesResolved") (EFieldAccess (EVar "run") "prelude")) (EFieldAccess (EVar "run") "target")) (EVar "examples"))) (DoLet false false (PVar "elaborate") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "singlePhaseTrees") (EFieldAccess (EFieldAccess (EVar "run") "options") "engines")) (EFieldAccess (EVar "run") "prelude")) (EFieldAccess (EVar "run") "target")) (EVar "held")))) (DoLet false false (PTuple (PVar "early") (PVar "merged")) (EApp (EApp (EApp (EVar "singleNativeRuns") (EVar "run")) (EVar "elaborate")) (EVar "batch"))) (DoExpr (EApp (EVar "armAbortReport") (EFieldAccess (EFieldAccess (EVar "run") "options") "engines"))) (DoLet false false (PVar "doctests") (EApp (EApp (EApp (EApp (EApp (EVar "doctestReport") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "target")) (EApp (EApp (EApp (EVar "interpretedDoctests") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "prelude")) (EFieldAccess (EVar "run") "target"))) (EVar "merged")) (EVar "batch"))) (DoLet false false (PTuple (PVar "props") (PVar "tests")) (EIf (EApp (EApp (EVar "runsLaterPhases") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "target")) (EBlock (DoLet false false (PVar "trees") (EMatch (EVar "early") (arm (PCon "Some" (PVar "elaborated")) () (EVar "elaborated")) (arm (PCon "None") () (EApp (EVar "elaborate") (ELit LUnit))))) (DoExpr (EApp (EApp (EApp (EVar "laterPhaseRows") (EVar "run")) (EVar "trees")) (EVar "merged")))) (ETuple (EListLit) (EListLit)))) (DoExpr (ERecordCreate "GradedReport" ((fa "doctests" (EVar "doctests")) (fa "props" (EVar "props")) (fa "propLines" (EApp (EApp (EVar "reportedPropLines") (EFieldAccess (EVar "run") "target")) (EVar "props"))) (fa "tests" (EVar "tests")) (fa "notRun" (EApp (EApp (EVar "notRunLines") (EFieldAccess (EFieldAccess (EVar "run") "options") "filter")) (EFieldAccess (EVar "run") "target"))))))))
(DTypeSig false "reportedPropLines" (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "reportedPropLines" (PWild (PList)) (EListLit))
(DFunDef false "reportedPropLines" ((PVar "target") PWild) (EApp (EVar "targetPropLines") (EFieldAccess (EVar "target") "source")))
(DTypeSig true "runTestOne" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "runTestOne" ((PVar "options") (PVar "report") (PVar "target")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "rtPath") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib/runtime.mdk")))) (DoLet false false (PVar "corePath") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib/core.mdk")))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "ok") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runTest") (EVar "options")) (EVar "report")) (EVar "rtPath")) (EVar "corePath")) (EVar "target")) (EVar "roots"))) (DoExpr (EIf (EApp (EVar "not") (EVar "ok")) (EApp (EVar "stageExit") (ELit (LInt 1))) (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (EVar "walkAckEnv")) (ELit (LString ""))) (EVar "target")) (EApp (EVar "putStrLn") (EApp (EVar "walkAckLine") (EVar "target"))) (ELit LUnit))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "target_parse") ((mem "TestTarget" true) (mem "parseTargetResult" false) (mem "targetExamples" false) (mem "targetPropLines" false) (mem "targetUnder" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "namelessFault" false))))
(DUse false (UseGroup ("driver" "load_graph") ((mem "packageFaultsOf" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetSearchRoots" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "readKeptTarget" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("driver" "prelude_sources") ((mem "readPreludeSources" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryManifestProfile" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "profileName" false) (mem "selectedProfile" false))))
(DUse false (UseGroup ("eval" "abort") ((mem "currentEvalFile" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "RunResult" false) (mem "Engine" false) (mem "engineName" false) (mem "DoctestBatch" false) (mem "hasUseDecls" false) (mem "exampleExpected" false) (mem "printNotRun" false))))
(DUse false (UseGroup ("tools" "native_probe") ((mem "NativeArmResults" false) (mem "runMergedNativeArms" false))))
(DUse false (UseGroup ("tools" "probe_backend") ((mem "ProbeSubject" true) (mem "probeBackendOf" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "hasProps" false))))
(DUse false (UseGroup ("tools" "test_pins") ((mem "TargetPins" false))))
(DUse false (UseGroup ("tools" "test_pins_report") ((mem "GradedProp" false) (mem "GradedTest" false) (mem "gradeProps" false) (mem "gradeTests" false) (mem "knownRedCountProps" false) (mem "knownRedCountTests" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "entryParseErrorText" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false) (mem "listLen" false) (mem "isNonEmptyL" false) (mem "anyList" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "baseOf" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("tools" "test_decls") ((mem "nativeTestArmsOf" false) (mem "testDeclsReportPinned" false) (mem "testRowsForPins" false))))
(DUse false (UseGroup ("tools" "test_doctests") ((mem "doctestReport" false) (mem "runChosenOn" false))))
(DUse false (UseGroup ("tools" "test_gate") ((mem "TestReportError" true) (mem "gateRefusal" false) (mem "loadFailure" false) (mem "printRefusal" false) (mem "refusalKind" false) (mem "renderTestReportError" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "Report" true) (mem "TestOptions" false) (mem "engineNotReady" false) (mem "enginesReady" false))))
(DUse false (UseGroup ("tools" "test_props") ((mem "nativePropPhase" false) (mem "propsReportPinned" false))))
(DUse false (UseGroup ("tools" "test_report") ((mem "GradedReport" true) (mem "Tally" true) (mem "cliCountFailedGradedProps" false) (mem "cliCountFailedGradedTests" false) (mem "cliCountPassedGradedProps" false) (mem "cliCountPassedGradedTests" false) (mem "gradedTestHumanFailureCounts" false) (mem "noTally" false) (mem "printGradedPropRows" false) (mem "printGradedTestRows" false) (mem "printPropSummary" false) (mem "printTotalLine" false) (mem "notRunClosing" false) (mem "quietPropRows" false) (mem "reportDoctests" false) (mem "tallyAdd" false) (mem "gradedTestNotRunCount" false) (mem "printUnbuilt" false) (mem "unbuiltProps" false) (mem "unbuiltTestReasons" false))))
(DUse false (UseGroup ("tools" "test_seed") ((mem "armAbortReport" false))))
(DUse false (UseGroup ("tools" "test_selection") ((mem "filterExamplesByName" false) (mem "filterMatchedNothing" false) (mem "filterMatchedNothingNotice" false) (mem "loadTargetPins" false) (mem "notRunLines" false) (mem "runsLaterPhases" false) (mem "runsTests" false))))
(DUse false (UseGroup ("tools" "test_trees") ((mem "EngineRows" true) (mem "MultiRequest" true) (mem "ProgramTrees" false) (mem "StdlibTrees" true) (mem "TestPrelude" false) (mem "heldByGroup" false) (mem "holdTestPrelude" false) (mem "phaseTrees" false) (mem "prepareMulti" false) (mem "singleExamplesResolved" false) (mem "singleFileGate" false) (mem "singlePhaseTrees" false) (mem "testPrelude" false) (mem "treeUseOf" false) (mem "unreadTrees" false))))
(DUse false (UseGroup ("tools" "test_walk") ((mem "walkAckEnv" false) (mem "walkAckLine" false))))
(DUse false (UseGroup ("tools" "test_worker") ((mem "evalWorkerFor" false) (mem "interpretedDoctests" false))))
(DTypeSig true "runTest" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool")))))))))
(DFunDef false "runTest" ((PVar "options") (PVar "report") (PVar "runtimeP") (PVar "coreP") (PVar "target") (PVar "roots")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "besideRuntime") (EVar "runtimeP")) (EVar "coreP"))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "error: `core.mdk` must be the one beside `runtime.mdk`, got `")) (EApp (EVar "$core.display") (EVar "coreP"))) (ELit (LString "`"))))) (DoExpr (EVar "False"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "prepareTarget") (EFieldAccess (EVar "options") "engines")) (EApp (EVar "dirOf") (EVar "runtimeP"))) (EVar "target")) (arm (PCon "Err" (PVar "failure")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "printRefusal") (EVar "target")) (ELit (LString "not loaded"))) (EApp (EVar "renderTestReportError") (EVar "failure")))) (DoExpr (EVar "False")))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "runTestUnderProfile") (EVar "options")) (EVar "report")) (EVar "runtimeP")) (EVar "target")) (EVar "roots")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "prepareTarget" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "Unit")))))))
(DFunDef false "prepareTarget" ((PVar "engines") (PVar "stdlibDir") (PVar "target")) (EBlock (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoExpr (EMatch (EApp (EApp (EMethodRef "orElse") (EApp (EVar "namelessFault") (EVar "target"))) (EApp (EApp (EVar "packageFaultsOf") (EVar "target")) (EVar "roots"))) (arm (PCon "Some" (PVar "le")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "loadFailure") (EVar "stdlibDir")) (EVar "target")) (EVar "le")))) (arm (PCon "None") () (EMatch (EApp (EVar "enginesReady") (EVar "engines")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EApp (EVar "TestSetupError") (EApp (EApp (EVar "engineNotReady") (EVar "target")) (EVar "m"))))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the package graph judged the manifest above"))) (EApp (EApp (EVar "carryManifestProfile") (EVar "stdlibDir")) (EVar "target")))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))))))))
(DTypeSig false "besideRuntime" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "besideRuntime" ((PVar "runtimeP") (PVar "coreP")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "baseOf") (EVar "coreP")) (ELit (LString "core.mdk"))) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EVar "coreP"))) (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EVar "runtimeP"))))))
(DTypeSig true "unheldNote" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unheldNote" ((PVar "profile")) (EBinOp "++" (EBinOp "++" (ELit (LString "note: the project's target profile `")) (EApp (EVar "$core.display") (EVar "profile"))) (ELit (LString "` judges what `main` performs; no test is held to it, so a test that passes may use what the target does not serve"))))
(DTypeSig false "runTestUnderProfile" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool"))))))))
(DFunDef false "runTestUnderProfile" ((PVar "options") (PVar "report") (PVar "runtimeP") (PVar "path") (PVar "roots")) (EBlock (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "report") (EVar "EveryRow")) (EBinOp "==" (EApp (EApp (EVar "envOr") (EVar "walkAckEnv")) (ELit (LString ""))) (ELit (LString "")))) (EApp (EApp (EDictApp "each") (EBinOp "<<" (EBinOp "<<" (EVar "ePutStrLn") (EVar "unheldNote")) (EVar "profileName"))) (EApp (EMethodRef "toList") (EUnOp "!" (EVar "selectedProfile")))) (ELit LUnit))) (DoExpr (EMatch (EApp (EVar "readPreludeSources") (EApp (EVar "dirOf") (EVar "runtimeP"))) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "printRefusal") (EVar "path")) (ELit (LString "no prelude"))) (EVar "e"))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PVar "inputs")) () (EMatch (EApp (EApp (EVar "readKeptTarget") (ELit (LString "test"))) (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "printRefusal") (EVar "path")) (ELit (LString "not readable"))) (EVar "e"))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PVar "source")) () (EMatch (EApp (EVar "parseTargetResult") (EVar "source")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "printRefusal") (EVar "path")) (ELit (LString "parse error"))) (EApp (EApp (EApp (EApp (EApp (EVar "entryParseErrorText") (EApp (EVar "dirOf") (EVar "runtimeP"))) (EVar "source")) (EVar "path")) (EVar "roots")) (EVar "e")))) (DoExpr (EVar "False")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "target") (EApp (EApp (EApp (EVar "targetUnder") (EVar "roots")) (EVar "path")) (EVar "source"))) (DoExpr (EMatch (EApp (EVar "loadTargetPins") (EVar "target")) (arm (PCon "Err" (PVar "err")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "printRefusal") (EVar "path")) (ELit (LString "pin error"))) (EVar "err"))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PVar "pins")) () (EBlock (DoExpr (EApp (EApp (EVar "holdTestPrelude") (EVar "True")) (EVar "inputs"))) (DoExpr (EApp (EApp (EVar "driveAll") (EVar "report")) (ERecordCreate "TestRun" ((fa "options" (EVar "options")) (fa "prelude" (EApp (EVar "testPrelude") (EVar "inputs"))) (fa "target" (EVar "target")) (fa "pins" (EVar "pins"))))))))))))))))))))
(DData Private "TestRun" () ((variant "TestRun" (ConNamed (field "options" (TyCon "TestOptions")) (field "prelude" (TyCon "TestPrelude")) (field "target" (TyCon "TestTarget")) (field "pins" (TyCon "TargetPins"))))) ())
(DTypeSig false "driveAll" (TyFun (TyCon "Report") (TyFun (TyCon "TestRun") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "driveAll" ((PVar "report") (PVar "run")) (EIf (EApp (EVar "hasUseDecls") (EFieldAccess (EFieldAccess (EVar "run") "target") "decls")) (EApp (EApp (EVar "driveMulti") (EVar "report")) (EVar "run")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "singleFileGate") (EFieldAccess (EVar "run") "prelude")) (EFieldAccess (EVar "run") "target")) (arm (PCon "Err" (PVar "err")) () (EBlock (DoExpr (EApp (EApp (EVar "refuse") (EVar "run")) (EVar "err"))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PVar "held")) () (EApp (EApp (EApp (EVar "driveSingle") (EVar "report")) (EVar "run")) (EVar "held")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "refuse" (TyFun (TyCon "TestRun") (TyFun (TyCon "TestReportError") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "refuse" ((PVar "run") (PVar "err")) (EApp (EApp (EApp (EVar "printRefusal") (EFieldAccess (EFieldAccess (EVar "run") "target") "path")) (EApp (EVar "refusalKind") (EVar "err"))) (EApp (EApp (EVar "gateRefusal") (EFieldAccess (EVar "run") "target")) (EVar "err"))))
(DTypeSig false "driveMulti" (TyFun (TyCon "Report") (TyFun (TyCon "TestRun") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "driveMulti" ((PVar "report") (PVar "run")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EFieldAccess (EFieldAccess (EVar "run") "target") "path"))) (DoLet false false (PVar "examples") (EApp (EApp (EVar "filterExamplesByName") (EFieldAccess (EFieldAccess (EVar "run") "options") "filter")) (EApp (EVar "targetExamples") (EFieldAccess (EFieldAccess (EVar "run") "target") "source")))) (DoLet false false (PVar "gated") (EApp (EVar "prepareMulti") (ERecordCreate "MultiRequest" ((fa "prelude" (EFieldAccess (EVar "run") "prelude")) (fa "target" (EFieldAccess (EVar "run") "target")) (fa "treeUse" (EApp (EApp (EVar "treeUseOf") (EFieldAccess (EFieldAccess (EVar "run") "options") "engines")) (EFieldAccess (EVar "run") "target"))) (fa "examples" (EVar "examples")) (fa "stdlibTrees" (EVar "FromShippedFiles")) (fa "held" (ELam (PWild) (EApp (EApp (EVar "heldByGroup") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "target")))))))) (DoExpr (EMatch (EVar "gated") (arm (PCon "Err" (PVar "err")) () (EBlock (DoExpr (EApp (EApp (EVar "refuse") (EVar "run")) (EVar "err"))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PTuple (PVar "prepared") (PVar "judged"))) () (EIf (EApp (EApp (EVar "filterMatchedNothing") (EFieldAccess (EFieldAccess (EVar "run") "options") "filter")) (EFieldAccess (EVar "run") "target")) (EBlock (DoExpr (EApp (EVar "filterMatchedNothingNotice") (EFieldAccess (EFieldAccess (EVar "run") "target") "path"))) (DoExpr (EVar "False"))) (EBlock (DoLet false false (PVar "trees") (EApp (EApp (EApp (EVar "phaseTrees") (EFieldAccess (EFieldAccess (EVar "run") "options") "engines")) (EFieldAccess (EVar "run") "target")) (EVar "prepared"))) (DoLet false false (PVar "merged") (EApp (EApp (EApp (EVar "multiNativeRuns") (EVar "run")) (EVar "trees")) (EVar "judged"))) (DoExpr (EApp (EVar "armAbortReport") (EFieldAccess (EFieldAccess (EVar "run") "options") "engines"))) (DoLet false false (PVar "interpreted") (EApp (EApp (EApp (EVar "interpretedDoctests") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "prelude")) (EFieldAccess (EVar "run") "target"))) (DoLet false false (PTuple (PVar "doctestsOk") (PVar "doctests")) (EApp (EApp (EApp (EApp (EApp (EVar "runDoctests") (EVar "report")) (EVar "run")) (EVar "interpreted")) (EVar "merged")) (EVar "judged"))) (DoLet false false (PTuple (PVar "laterOk") (PVar "later")) (EApp (EApp (EApp (EApp (EVar "runLaterPhases") (EVar "report")) (EVar "run")) (EVar "trees")) (EVar "merged"))) (DoExpr (EApp (EApp (EApp (EVar "closeReport") (EVar "run")) (EBinOp "&&" (EVar "doctestsOk") (EVar "laterOk"))) (EBinOp "::" (EVar "doctests") (EVar "later")))))))))))
(DTypeSig false "driveSingle" (TyFun (TyCon "Report") (TyFun (TyCon "TestRun") (TyFun (TyApp (TyCon "Option") (TyCon "ProgramTrees")) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "driveSingle" ((PVar "report") (PVar "run") (PVar "held")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EFieldAccess (EFieldAccess (EVar "run") "target") "path"))) (DoLet false false (PVar "examples") (EApp (EApp (EVar "filterExamplesByName") (EFieldAccess (EFieldAccess (EVar "run") "options") "filter")) (EApp (EVar "targetExamples") (EFieldAccess (EFieldAccess (EVar "run") "target") "source")))) (DoExpr (EIf (EApp (EApp (EVar "filterMatchedNothing") (EFieldAccess (EFieldAccess (EVar "run") "options") "filter")) (EFieldAccess (EVar "run") "target")) (EBlock (DoExpr (EApp (EVar "filterMatchedNothingNotice") (EFieldAccess (EFieldAccess (EVar "run") "target") "path"))) (DoExpr (EVar "False"))) (EBlock (DoLet false false (PTuple (PVar "batch") PWild) (EApp (EApp (EApp (EVar "singleExamplesResolved") (EFieldAccess (EVar "run") "prelude")) (EFieldAccess (EVar "run") "target")) (EVar "examples"))) (DoLet false false (PVar "elaborate") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "singlePhaseTrees") (EFieldAccess (EFieldAccess (EVar "run") "options") "engines")) (EFieldAccess (EVar "run") "prelude")) (EFieldAccess (EVar "run") "target")) (EVar "held")))) (DoLet false false (PTuple (PVar "early") (PVar "merged")) (EApp (EApp (EApp (EVar "singleNativeRuns") (EVar "run")) (EVar "elaborate")) (EVar "batch"))) (DoExpr (EApp (EVar "armAbortReport") (EFieldAccess (EFieldAccess (EVar "run") "options") "engines"))) (DoLet false false (PVar "interpreted") (EApp (EApp (EApp (EVar "interpretedDoctests") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "prelude")) (EFieldAccess (EVar "run") "target"))) (DoLet false false (PTuple (PVar "doctestsOk") (PVar "doctests")) (EApp (EApp (EApp (EApp (EApp (EVar "runDoctests") (EVar "report")) (EVar "run")) (EVar "interpreted")) (EVar "merged")) (EVar "batch"))) (DoLet false false (PTuple (PVar "laterOk") (PVar "later")) (EIf (EApp (EApp (EVar "runsLaterPhases") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "target")) (EBlock (DoLet false false (PVar "trees") (EMatch (EVar "early") (arm (PCon "Some" (PVar "elaborated")) () (EVar "elaborated")) (arm (PCon "None") () (EApp (EVar "elaborate") (ELit LUnit))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "runLaterPhases") (EVar "report")) (EVar "run")) (EVar "trees")) (EVar "merged")))) (ETuple (EVar "True") (EListLit)))) (DoExpr (EApp (EApp (EApp (EVar "closeReport") (EVar "run")) (EBinOp "&&" (EVar "doctestsOk") (EVar "laterOk"))) (EBinOp "::" (EVar "doctests") (EVar "later")))))))))
(DTypeSig false "runLaterPhases" (TyFun (TyCon "Report") (TyFun (TyCon "TestRun") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "Tally")))))))))
(DFunDef false "runLaterPhases" ((PVar "report") (PVar "run") (PVar "trees") (PVar "merged")) (EBlock (DoLet false false (PVar "worker") (EApp (EApp (EApp (EApp (EApp (EVar "evalWorkerFor") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "prelude")) (EFieldAccess (EVar "run") "target")) (EFieldAccess (EVar "run") "pins")) (EVar "trees"))) (DoLet false false (PVar "rows") (EHeadAnnot (EApp (EVar "$core.fromEntries") (EListLit (EVar "merged") (EVar "worker"))) (TyApp (TyCon "EngineRows") (TyVar "_a")))) (DoLet false false (PTuple (PVar "propsOk") (PVar "props")) (EApp (EApp (EApp (EApp (EVar "runPropsPinned") (EVar "report")) (EVar "run")) (EVar "trees")) (EVar "rows"))) (DoLet false false (PTuple (PVar "testsOk") (PVar "tests")) (EApp (EApp (EApp (EVar "runTestDeclsPinned") (EVar "report")) (EVar "run")) (EVar "rows"))) (DoExpr (ETuple (EBinOp "&&" (EVar "propsOk") (EVar "testsOk")) (EListLit (EVar "props") (EVar "tests"))))))
(DTypeSig false "laterPhaseRows" (TyFun (TyCon "TestRun") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "GradedProp")) (TyApp (TyCon "List") (TyCon "GradedTest"))))))))
(DFunDef false "laterPhaseRows" ((PVar "run") (PVar "trees") (PVar "merged")) (EBlock (DoLet false false (PVar "worker") (EApp (EApp (EApp (EApp (EApp (EVar "evalWorkerFor") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "prelude")) (EFieldAccess (EVar "run") "target")) (EFieldAccess (EVar "run") "pins")) (EVar "trees"))) (DoLet false false (PVar "rows") (EHeadAnnot (EApp (EVar "$core.fromEntries") (EListLit (EVar "merged") (EVar "worker"))) (TyApp (TyCon "EngineRows") (TyVar "_a")))) (DoLet false false (PVar "props") (EApp (EApp (EApp (EApp (EApp (EVar "propsReportPinned") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "target")) (EFieldAccess (EVar "run") "pins")) (EVar "trees")) (EVar "rows"))) (DoLet false false (PVar "tests") (EApp (EApp (EApp (EApp (EVar "testDeclsReportPinned") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "target")) (EFieldAccess (EVar "run") "pins")) (EVar "rows"))) (DoExpr (ETuple (EApp (EApp (EVar "gradeProps") (EFieldAccess (EVar "run") "pins")) (EVar "props")) (EApp (EApp (EVar "gradeTests") (EFieldAccess (EVar "run") "pins")) (EApp (EVar "testRowsForPins") (EVar "tests")))))))
(DTypeSig false "closeReport" (TyFun (TyCon "TestRun") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Tally")) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "closeReport" ((PVar "run") (PVar "ok") (PVar "tallies")) (EBlock (DoLet false false (PVar "noneRan") (EApp (EApp (EVar "printUnbuilt") (EFieldAccess (EFieldAccess (EVar "run") "target") "path")) (EVar "tallies"))) (DoExpr (EIf (EApp (EVar "not") (EVar "noneRan")) (EApp (EApp (EApp (EVar "printTotalLine") (EFieldAccess (EFieldAccess (EVar "run") "options") "engines")) (EFieldAccess (EFieldAccess (EVar "run") "target") "path")) (EVar "tallies")) (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EVar "notRunLines") (EFieldAccess (EFieldAccess (EVar "run") "options") "filter")) (EFieldAccess (EVar "run") "target")) (arm (PList) () (EVar "ok")) (arm (PVar "missed") () (EBlock (DoExpr (EApp (EVar "putStrLn") (EApp (EApp (EVar "notRunClosing") (EFieldAccess (EFieldAccess (EVar "run") "target") "path")) (EApp (EVar "listLen") (EVar "missed"))))) (DoExpr (EVar "False"))))))))
(DTypeSig false "mergingEngine" (TyFun (TyCon "TestRun") (TyFun (TyCon "DoctestBatch") (TyApp (TyCon "Option") (TyCon "Engine")))))
(DFunDef false "mergingEngine" ((PVar "run") (PVar "batch")) (EMatch (EFieldAccess (EFieldAccess (EVar "run") "options") "engines") (arm (PList (PVar "engine")) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "probeBackendOf") (EVar "engine"))) (EBinOp "/=" (EFieldAccess (EFieldAccess (EVar "run") "target") "moduleId") (EVar "preludeModuleId"))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EApp (EVar "isNone") (EApp (EVar "exampleExpected") (EVar "e"))))) (EFieldAccess (EVar "batch") "examples")))) (EBinOp ">=" (EApp (EApp (EApp (EVar "nativeProbeCount") (EVar "run")) (EVar "engine")) (EVar "batch")) (ELit (LInt 2)))))) (EApp (EVar "Some") (EVar "engine"))) (arm PWild () (EVar "None"))))
(DTypeSig false "nativeProbeCount" (TyFun (TyCon "TestRun") (TyFun (TyCon "Engine") (TyFun (TyCon "DoctestBatch") (TyCon "Int")))))
(DFunDef false "nativeProbeCount" ((PVar "run") (PVar "engine") (PVar "batch")) (EBlock (DoLet false false (PVar "doctests") (EIf (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "batch") "examples")) (ELit (LInt 1)) (ELit (LInt 0)))) (DoLet false false (PVar "tests") (EMatch (EApp (EApp (EApp (EApp (EVar "nativeTestArmsOf") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "target")) (EFieldAccess (EVar "run") "pins")) (EVar "engine")) (arm (PCon "Some" (PTuple PWild (PVar "pinned"))) () (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "listLen") (EVar "pinned")))) (arm (PCon "None") () (ELit (LInt 0))))) (DoLet false false (PVar "props") (EIf (EApp (EVar "hasProps") (EFieldAccess (EFieldAccess (EVar "run") "target") "decls")) (ELit (LInt 1)) (ELit (LInt 0)))) (DoExpr (EBinOp "+" (EBinOp "+" (EVar "doctests") (EVar "tests")) (EVar "props")))))
(DTypeSig false "multiNativeRuns" (TyFun (TyCon "TestRun") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "NativeArmResults")))))))
(DFunDef false "multiNativeRuns" ((PVar "run") (PVar "trees") (PVar "batch")) (EApp (EApp (EApp (EApp (EVar "nativeRunsFor") (EApp (EApp (EVar "mergingEngine") (EVar "run")) (EVar "batch"))) (EVar "run")) (EVar "trees")) (EVar "batch")))
(DTypeSig false "singleNativeRuns" (TyFun (TyCon "TestRun") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")))) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees"))) (TyApp (TyCon "Option") (TyCon "NativeArmResults"))))))))
(DFunDef false "singleNativeRuns" ((PVar "run") (PVar "trees") (PVar "batch")) (EBlock (DoLet false false (PVar "merging") (EApp (EApp (EVar "mergingEngine") (EVar "run")) (EVar "batch"))) (DoLet false false (PVar "early") (EIf (EBinOp "&&" (EApp (EVar "isSome") (EVar "merging")) (EApp (EApp (EVar "runsLaterPhases") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "target"))) (EApp (EVar "Some") (EApp (EVar "trees") (ELit LUnit))) (EVar "None"))) (DoLet false false (PVar "merged") (EApp (EApp (EApp (EApp (EVar "nativeRunsFor") (EVar "merging")) (EVar "run")) (EApp (EApp (EVar "optionOr") (EVar "unreadTrees")) (EVar "early"))) (EVar "batch"))) (DoExpr (ETuple (EVar "early") (EVar "merged")))))
(DTypeSig false "nativeRunsFor" (TyFun (TyApp (TyCon "Option") (TyCon "Engine")) (TyFun (TyCon "TestRun") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "NativeArmResults"))))))))
(DFunDef false "nativeRunsFor" ((PVar "merging") (PVar "run") (PVar "trees") (PVar "batch")) (EApp (EApp (EVar "$core.andThen") (EVar "merging")) (ELam ((PVar "engine")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "probeBackendOf") (EVar "engine"))) (ELam ((PVar "backend")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "runMergedNativeArms") (EApp (EApp (EApp (EVar "ProbeSubject") (EVar "backend")) (EFieldAccess (EFieldAccess (EVar "run") "target") "path")) (EFieldAccess (EFieldAccess (EVar "run") "target") "source"))) (EIf (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "batch") "examples")) (EApp (EVar "Some") (EVar "batch")) (EVar "None"))) (EApp (EApp (EApp (EApp (EVar "nativeTestArmsOf") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "target")) (EFieldAccess (EVar "run") "pins")) (EVar "engine"))) (EApp (EApp (EApp (EApp (EApp (EVar "nativePropPhase") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "target")) (EFieldAccess (EVar "run") "pins")) (EVar "engine")) (EVar "trees")))))))))
(DTypeSig false "runDoctests" (TyFun (TyCon "Report") (TyFun (TyCon "TestRun") (TyFun (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyCon "RunResult"))) (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally")))))))))
(DFunDef false "runDoctests" ((PVar "report") (PVar "run") (PVar "interpreted") (PVar "merged") (PVar "batch")) (EBlock (DoExpr (EMatch (EVar "report") (arm (PCon "EveryRow") () (EApp (EVar "putStrLn") (EBinOp "++" (ELit (LString "running doctests in ")) (EFieldAccess (EFieldAccess (EVar "run") "target") "path")))) (arm (PCon "OmitPlainPasses") () (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "printNotRun") (EFieldAccess (EFieldAccess (EVar "run") "target") "path")) (EApp (EApp (EVar "notRunLines") (EFieldAccess (EFieldAccess (EVar "run") "options") "filter")) (EFieldAccess (EVar "run") "target")))) (DoExpr (EMatch (EFieldAccess (EVar "batch") "examples") (arm (PList) () (EBlock (DoExpr (EMatch (EVar "report") (arm (PCon "EveryRow") () (EApp (EVar "putStrLn") (ELit (LString "  (no doctests found)")))) (arm (PCon "OmitPlainPasses") () (ELit LUnit)))) (DoExpr (ETuple (EVar "True") (EVar "noTally"))))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "runEngines") (EFieldAccess (EFieldAccess (EVar "run") "options") "engines")) (EVar "report")) (EFieldAccess (EFieldAccess (EVar "run") "target") "path")) (ELam ((PVar "engine")) (EApp (EApp (EApp (EApp (EApp (EVar "runChosenOn") (EVar "engine")) (EFieldAccess (EVar "run") "target")) (EVar "interpreted")) (EVar "merged")) (EVar "batch")))))))))
(DTypeSig false "runEngines" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Engine") (TyEffect ("IO") None (TyCon "RunResult"))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally"))))))))
(DFunDef false "runEngines" ((PList (PVar "engine")) (PVar "report") (PVar "path") (PVar "run")) (EApp (EApp (EApp (EVar "reportDoctests") (EVar "report")) (EVar "path")) (EApp (EVar "run") (EVar "engine"))))
(DFunDef false "runEngines" ((PVar "engines") (PVar "report") (PVar "path") (PVar "run")) (EApp (EApp (EApp (EApp (EVar "runEnginesTagged") (EVar "engines")) (EVar "report")) (EVar "path")) (EVar "run")))
(DTypeSig false "runEnginesTagged" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Engine") (TyEffect ("IO") None (TyCon "RunResult"))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally"))))))))
(DFunDef false "runEnginesTagged" ((PVar "engines") (PVar "report") (PVar "path") (PVar "run")) (ELetGroup ((lgb "go" (clause ((PList)) (ETuple (EVar "True") (EVar "noTally"))) (clause ((PCons (PVar "engine") (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "putStrLn") (ELit (LString "")))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "-- ")) (EApp (EVar "$core.display") (EApp (EVar "engineName") (EVar "engine")))) (ELit (LString " --"))))) (DoLet false false (PTuple (PVar "ok") (PVar "tally")) (EApp (EApp (EApp (EVar "reportDoctests") (EVar "report")) (EVar "path")) (EApp (EVar "run") (EVar "engine")))) (DoLet false false (PTuple (PVar "restOk") (PVar "restTally")) (EApp (EVar "go") (EVar "rest"))) (DoExpr (ETuple (EBinOp "&&" (EVar "ok") (EVar "restOk")) (EApp (EApp (EVar "tallyAdd") (EVar "tally")) (EVar "restTally")))))))) (EApp (EVar "go") (EVar "engines"))))
(DTypeSig false "runPropsPinned" (TyFun (TyCon "Report") (TyFun (TyCon "TestRun") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "EngineRows") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally"))))))))
(DFunDef false "runPropsPinned" ((PVar "report") (PVar "run") (PVar "trees") (PVar "rows")) (EIf (EApp (EVar "not") (EApp (EVar "hasProps") (EFieldAccess (EFieldAccess (EVar "run") "target") "decls"))) (ETuple (EVar "True") (EVar "noTally")) (EIf (EVar "otherwise") (EMatch (EVar "trees") (arm (PCon "Err" (PVar "err")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "err"))) (DoExpr (ETuple (EVar "False") (EVar "noTally"))))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "graded") (EApp (EApp (EVar "gradeProps") (EFieldAccess (EVar "run") "pins")) (EApp (EApp (EApp (EApp (EApp (EVar "propsReportPinned") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "target")) (EFieldAccess (EVar "run") "pins")) (EVar "trees")) (EVar "rows")))) (DoLet false false (PVar "unbuilt") (EApp (EMethodRef "toList") (EApp (EVar "unbuiltProps") (EVar "graded")))) (DoLet false false (PVar "ok") (EMatch (EVar "unbuilt") (arm (PList) () (EApp (EApp (EApp (EVar "printPropSection") (EVar "report")) (EFieldAccess (EFieldAccess (EVar "run") "target") "path")) (EVar "graded"))) (arm PWild () (EVar "False")))) (DoExpr (ETuple (EVar "ok") (ERecordCreate "Tally" ((fa "tallyPassed" (EApp (EVar "cliCountPassedGradedProps") (EVar "graded"))) (fa "tallyFailed" (EApp (EVar "cliCountFailedGradedProps") (EVar "graded"))) (fa "tallyErrors" (ELit (LInt 0))) (fa "tallyKnownRed" (EApp (EVar "knownRedCountProps") (EVar "graded"))) (fa "tallyNotRun" (EIf (EApp (EMethodRef "isEmpty") (EVar "unbuilt")) (ELit (LInt 0)) (EApp (EVar "listLen") (EVar "graded")))) (fa "tallyUnbuilt" (EVar "unbuilt"))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "printPropSection" (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "printPropSection" ((PVar "report") (PVar "target") (PVar "graded")) (EBlock (DoLet false false (PVar "ok") (EApp (EApp (EVar "printGradedPropRows") (EVar "None")) (EApp (EApp (EVar "quietPropRows") (EVar "report")) (EVar "graded")))) (DoExpr (EApp (EApp (EVar "printPropSummary") (EVar "target")) (EVar "graded"))) (DoExpr (EVar "ok"))))
(DTypeSig false "runTestDeclsPinned" (TyFun (TyCon "Report") (TyFun (TyCon "TestRun") (TyFun (TyCon "EngineRows") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally")))))))
(DFunDef false "runTestDeclsPinned" ((PVar "report") (PVar "run") (PVar "rows")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "runsTests") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "target"))) (ETuple (EVar "True") (EVar "noTally")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "graded") (EApp (EApp (EVar "gradeTests") (EFieldAccess (EVar "run") "pins")) (EApp (EVar "testRowsForPins") (EApp (EApp (EApp (EApp (EVar "testDeclsReportPinned") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "target")) (EFieldAccess (EVar "run") "pins")) (EVar "rows"))))) (DoLet false false (PVar "ok") (EApp (EApp (EApp (EApp (EVar "printGradedTestRows") (EFieldAccess (EFieldAccess (EVar "run") "options") "engines")) (EVar "report")) (EFieldAccess (EFieldAccess (EVar "run") "target") "path")) (EVar "graded"))) (DoExpr (ETuple (EVar "ok") (ERecordCreate "Tally" ((fa "tallyPassed" (EApp (EVar "cliCountPassedGradedTests") (EVar "graded"))) (fa "tallyFailed" (EApp (EVar "cliCountFailedGradedTests") (EVar "graded"))) (fa "tallyErrors" (EApp (EVar "snd") (EApp (EVar "gradedTestHumanFailureCounts") (EVar "graded")))) (fa "tallyKnownRed" (EApp (EVar "knownRedCountTests") (EVar "graded"))) (fa "tallyNotRun" (EApp (EVar "gradedTestNotRunCount") (EVar "graded"))) (fa "tallyUnbuilt" (EApp (EVar "unbuiltTestReasons") (EVar "graded")))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "runTestGradedReport" (TyFun (TyCon "TestOptions") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")))))))
(DFunDef false "runTestGradedReport" ((PVar "options") (PVar "inputs") (PVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "prepareTarget") (EFieldAccess (EVar "options") "engines")) (EFieldAccess (EVar "inputs") "pnStdlibDir")) (EFieldAccess (EVar "target") "path"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "TestSetupError")) (EApp (EVar "loadTargetPins") (EVar "target")))) (ELam ((PVar "pins")) (EApp (EApp (EApp (EApp (EVar "reportPinned") (EVar "options")) (EVar "inputs")) (EVar "target")) (EVar "pins")))))))
(DTypeSig false "reportPinned" (TyFun (TyCon "TestOptions") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport"))))))))
(DFunDef false "reportPinned" ((PVar "options") (PVar "inputs") (PVar "target") (PVar "pins")) (EBlock (DoLet false false (PVar "run") (ERecordCreate "TestRun" ((fa "options" (EVar "options")) (fa "prelude" (EApp (EVar "testPrelude") (EVar "inputs"))) (fa "target" (EVar "target")) (fa "pins" (EVar "pins"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EFieldAccess (EVar "target") "path"))) (DoExpr (EIf (EApp (EVar "hasUseDecls") (EFieldAccess (EVar "target") "decls")) (EApp (EVar "reportMulti") (EVar "run")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "held")) (EApp (EApp (EVar "reportSingle") (EVar "run")) (EVar "held")))) (EApp (EApp (EVar "singleFileGate") (EFieldAccess (EVar "run") "prelude")) (EVar "target")))))))
(DTypeSig false "reportMulti" (TyFun (TyCon "TestRun") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")))))
(DFunDef false "reportMulti" ((PVar "run")) (EBlock (DoLet false false (PVar "examples") (EApp (EApp (EVar "filterExamplesByName") (EFieldAccess (EFieldAccess (EVar "run") "options") "filter")) (EApp (EVar "targetExamples") (EFieldAccess (EFieldAccess (EVar "run") "target") "source")))) (DoLet false false (PVar "gated") (EApp (EVar "prepareMulti") (ERecordCreate "MultiRequest" ((fa "prelude" (EFieldAccess (EVar "run") "prelude")) (fa "target" (EFieldAccess (EVar "run") "target")) (fa "treeUse" (EApp (EApp (EVar "treeUseOf") (EFieldAccess (EFieldAccess (EVar "run") "options") "engines")) (EFieldAccess (EVar "run") "target"))) (fa "examples" (EVar "examples")) (fa "stdlibTrees" (EVar "FromSource")) (fa "held" (ELam (PWild) (EVar "False"))))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "prepared") (PVar "judged"))) (EBlock (DoLet false false (PVar "trees") (EApp (EApp (EApp (EVar "phaseTrees") (EFieldAccess (EFieldAccess (EVar "run") "options") "engines")) (EFieldAccess (EVar "run") "target")) (EVar "prepared"))) (DoLet false false (PVar "merged") (EApp (EApp (EApp (EVar "multiNativeRuns") (EVar "run")) (EVar "trees")) (EVar "judged"))) (DoExpr (EApp (EVar "armAbortReport") (EFieldAccess (EFieldAccess (EVar "run") "options") "engines"))) (DoLet false false (PVar "doctests") (EApp (EApp (EApp (EApp (EApp (EVar "doctestReport") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "target")) (EApp (EApp (EApp (EVar "interpretedDoctests") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "prelude")) (EFieldAccess (EVar "run") "target"))) (EVar "merged")) (EVar "judged"))) (DoLet false false (PTuple (PVar "props") (PVar "tests")) (EApp (EApp (EApp (EVar "laterPhaseRows") (EVar "run")) (EVar "trees")) (EVar "merged"))) (DoExpr (ERecordCreate "GradedReport" ((fa "doctests" (EVar "doctests")) (fa "props" (EVar "props")) (fa "propLines" (EApp (EApp (EVar "reportedPropLines") (EFieldAccess (EVar "run") "target")) (EVar "props"))) (fa "tests" (EVar "tests")) (fa "notRun" (EApp (EApp (EVar "notRunLines") (EFieldAccess (EFieldAccess (EVar "run") "options") "filter")) (EFieldAccess (EVar "run") "target"))))))))) (EVar "gated")))))
(DTypeSig false "reportSingle" (TyFun (TyCon "TestRun") (TyFun (TyApp (TyCon "Option") (TyCon "ProgramTrees")) (TyEffect ("IO") None (TyCon "GradedReport")))))
(DFunDef false "reportSingle" ((PVar "run") (PVar "held")) (EBlock (DoLet false false (PVar "examples") (EApp (EApp (EVar "filterExamplesByName") (EFieldAccess (EFieldAccess (EVar "run") "options") "filter")) (EApp (EVar "targetExamples") (EFieldAccess (EFieldAccess (EVar "run") "target") "source")))) (DoLet false false (PTuple (PVar "batch") PWild) (EApp (EApp (EApp (EVar "singleExamplesResolved") (EFieldAccess (EVar "run") "prelude")) (EFieldAccess (EVar "run") "target")) (EVar "examples"))) (DoLet false false (PVar "elaborate") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "singlePhaseTrees") (EFieldAccess (EFieldAccess (EVar "run") "options") "engines")) (EFieldAccess (EVar "run") "prelude")) (EFieldAccess (EVar "run") "target")) (EVar "held")))) (DoLet false false (PTuple (PVar "early") (PVar "merged")) (EApp (EApp (EApp (EVar "singleNativeRuns") (EVar "run")) (EVar "elaborate")) (EVar "batch"))) (DoExpr (EApp (EVar "armAbortReport") (EFieldAccess (EFieldAccess (EVar "run") "options") "engines"))) (DoLet false false (PVar "doctests") (EApp (EApp (EApp (EApp (EApp (EVar "doctestReport") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "target")) (EApp (EApp (EApp (EVar "interpretedDoctests") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "prelude")) (EFieldAccess (EVar "run") "target"))) (EVar "merged")) (EVar "batch"))) (DoLet false false (PTuple (PVar "props") (PVar "tests")) (EIf (EApp (EApp (EVar "runsLaterPhases") (EFieldAccess (EVar "run") "options")) (EFieldAccess (EVar "run") "target")) (EBlock (DoLet false false (PVar "trees") (EMatch (EVar "early") (arm (PCon "Some" (PVar "elaborated")) () (EVar "elaborated")) (arm (PCon "None") () (EApp (EVar "elaborate") (ELit LUnit))))) (DoExpr (EApp (EApp (EApp (EVar "laterPhaseRows") (EVar "run")) (EVar "trees")) (EVar "merged")))) (ETuple (EListLit) (EListLit)))) (DoExpr (ERecordCreate "GradedReport" ((fa "doctests" (EVar "doctests")) (fa "props" (EVar "props")) (fa "propLines" (EApp (EApp (EVar "reportedPropLines") (EFieldAccess (EVar "run") "target")) (EVar "props"))) (fa "tests" (EVar "tests")) (fa "notRun" (EApp (EApp (EVar "notRunLines") (EFieldAccess (EFieldAccess (EVar "run") "options") "filter")) (EFieldAccess (EVar "run") "target"))))))))
(DTypeSig false "reportedPropLines" (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "reportedPropLines" (PWild (PList)) (EListLit))
(DFunDef false "reportedPropLines" ((PVar "target") PWild) (EApp (EVar "targetPropLines") (EFieldAccess (EVar "target") "source")))
(DTypeSig true "runTestOne" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "runTestOne" ((PVar "options") (PVar "report") (PVar "target")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "rtPath") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib/runtime.mdk")))) (DoLet false false (PVar "corePath") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib/core.mdk")))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "ok") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runTest") (EVar "options")) (EVar "report")) (EVar "rtPath")) (EVar "corePath")) (EVar "target")) (EVar "roots"))) (DoExpr (EIf (EApp (EVar "not") (EVar "ok")) (EApp (EVar "stageExit") (ELit (LInt 1))) (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (EVar "walkAckEnv")) (ELit (LString ""))) (EVar "target")) (EApp (EVar "putStrLn") (EApp (EVar "walkAckLine") (EVar "target"))) (ELit LUnit))))))
