# META
source_lines=666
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
import driver.loader.{
  namelessFault, packageFaultsOf, targetSearchRoots, readKeptTarget
}
import driver.build_cmd.{readPreludeSources, defaultMedakaRoot}
import driver.interface_files.{PreludeInputs}
import driver.profile_select.{carryManifestProfile}
import eval.eval.{currentEvalFile}
import tools.doctest.{
  RunResult, Engine, engineName, DoctestBatch, hasUseDecls, exampleExpected,
  printNotRun
}
import tools.native_probe.{NativeArmResults, runMergedNativeArms}
import tools.probe_backend.{probeBackendOf}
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
  TestReportError(..), gateRefusal, loadFailure, renderTestReportError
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
  notRunClosing, quietPropRows, reportDoctests, tallyAdd
}
import tools.test_seed.{armAbortReport, seedHintUnless}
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

-- Returns True iff every doctest AND every prop passed.  A file that parses
-- clean with zero doctests/props is vacuously True (nothing ran, nothing
-- failed).  A read error — on either prelude source OR the target itself —
-- returns False (P0-212): a file that couldn't even be opened is a FAILURE,
-- not a vacuous pass, so callers that gate `exit 1` on this Bool (rather than
-- on the printed report, since the report is prose, not a signal) see it.
-- `options.engines` selects the engine(s) that run doctests, `test "…"`
-- declarations and properties — `[EngNative]` (the default),
-- `[EngInterp]` under `--engines eval`, or an explicit `--engines eval,native`
-- list. Each selected engine reports its own results.
-- `options.cases` is the prop sample count (`--cases`); `options.filter` keeps
-- the doctests, `test "…"` and `prop "…"` whose names contain it (`--filter`).
-- The prelude is read from the directory of `runtimeP`, so `coreP` must be the
-- `core.mdk` beside it; any other path is refused.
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
      ePutStrLn (renderTestReportError failure)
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

-- `runTest` once the target's project profile is the selected one.
runTestUnderProfile : TestOptions ->
  Report ->
  String ->
  String ->
  List String ->
  <IO> Bool
runTestUnderProfile options report runtimeP path roots =
  match readPreludeSources (dirOf runtimeP)
    Err e =>
      ePutStrLn e
      False
    Ok inputs => match readKeptTarget "test" path
      Err e =>
        ePutStrLn e
        False
      -- A parse error in the target's own source must print the same located
      -- `file:L:C:` diagnostic `medaka check` prints, not the unlocated panic that
      -- the memoized `targetRaw` under `targetUnder` would raise.  So gate on
      -- the non-panicking `parseTargetResult` first; returning False makes the
      -- caller exit nonzero.
      Ok source => match parseTargetResult source
        Err e =>
          ePutStrLn (entryParseErrorText (dirOf runtimeP) source path roots e)
          False
        Ok _ =>
          let target = targetUnder roots path source
          match loadTargetPins target
            Err err =>
              ePutStrLn err
              False
            Ok pins =>
              holdTestPrelude True inputs
              -- The prelude halves go through the content-keyed `desugaredPrelude`
              -- memo; only the user source is parsed and desugared fresh here.
              driveAll options report (testPrelude inputs) target pins

driveAll : TestOptions ->
  Report ->
  TestPrelude ->
  TestTarget ->
  TargetPins ->
  <IO> Bool
driveAll options report prelude target pins
  | hasUseDecls target.decls = driveMulti options report prelude target pins
  | otherwise = match singleFileGate prelude target
    Err err =>
      ePutStrLn (gateRefusal target err)
      False
    Ok held => driveSingle options report prelude target held pins

driveMulti : TestOptions ->
  Report ->
  TestPrelude ->
  TestTarget ->
  TargetPins ->
  <IO> Bool
driveMulti options report prelude target pins =
  currentEvalFile := target.path
  let examples =
    filterExamplesByName options.filter (targetExamples target.source)
  let held = heldByGroup options target
  let gated = prepareMulti MultiRequest {
    prelude = prelude,
    target = target,
    treeUse = treeUseOf options.engines target,
    examples = examples,
    stdlibTrees = FromShippedFiles,
    held = held,
  }
  match gated
    Err err =>
      ePutStrLn (gateRefusal target err)
      False
    Ok (prepared, judged) =>
      if filterMatchedNothing options.filter target then
        filterMatchedNothingNotice target.path
        False
      else
        let trees = phaseTrees options.engines target prepared
        let merged = multiNativeRuns options target pins trees judged
        armAbortReport options.engines
        let interpreted = interpretedDoctests options prelude target
        let (doctestsOk, doctests) =
          runDoctests options report target interpreted merged judged
        let (laterOk, later) =
          runLaterPhases options report prelude target pins trees merged
        closeReport options target (doctestsOk && laterOk) (doctests :: later)

-- The prelude-only arm.  Its prop and `test "…"` phases share one elaboration,
-- which does not happen for a module that declares nothing for it to run.
driveSingle : TestOptions ->
  Report ->
  TestPrelude ->
  TestTarget ->
  Option ProgramTrees ->
  TargetPins ->
  <IO> Bool
driveSingle options report prelude target held pins =
  currentEvalFile := target.path
  let examples =
    filterExamplesByName options.filter (targetExamples target.source)
  if filterMatchedNothing options.filter target then
    filterMatchedNothingNotice target.path
    False
  else
    let (batch, _) = singleExamplesResolved prelude target examples
    let elaborate = _ => singlePhaseTrees options.engines prelude target held
    let (early, merged) = singleNativeRuns options target pins elaborate batch
    armAbortReport options.engines
    let interpreted = interpretedDoctests options prelude target
    let (doctestsOk, doctests) =
      runDoctests options report target interpreted merged batch
    let (laterOk, later) =
      if runsLaterPhases options target then
        let trees = match early
          Some elaborated => elaborated
          None => elaborate ()
        runLaterPhases options report prelude target pins trees merged
      else
        (True, [])
    closeReport options target (doctestsOk && laterOk) (doctests :: later)

-- The phases after the doctests, in order: the interpreter worker, which
-- answers for both, then the properties, then the `test "…"` decls.  The
-- tallies are one per phase.
runLaterPhases : TestOptions ->
  Report ->
  TestPrelude ->
  TestTarget ->
  TargetPins ->
  Result String ProgramTrees ->
  Option NativeArmResults ->
  <IO> (Bool, List Tally)
runLaterPhases options report prelude target pins trees merged =
  let worker = evalWorkerFor options prelude target pins trees
  let rows = EngineRows { merged, worker }
  let (propsOk, props) = runPropsPinned options report target pins trees rows
  let (testsOk, tests) = runTestDeclsPinned options report target pins rows
  (propsOk && testsOk, [props, tests])

-- `runLaterPhases` with the graded rows returned and nothing printed.
laterPhaseRows : TestOptions ->
  TestPrelude ->
  TestTarget ->
  TargetPins ->
  Result String ProgramTrees ->
  Option NativeArmResults ->
  <IO> (List GradedProp, List GradedTest)
laterPhaseRows options prelude target pins trees merged =
  let worker = evalWorkerFor options prelude target pins trees
  let rows = EngineRows { merged, worker }
  let props = propsReportPinned options target pins trees rows
  let tests = testDeclsReportPinned options target pins rows
  (gradeProps pins props, gradeTests pins (testRowsForPins tests))

-- Ends a printed report: the total over its phases, the seed line when a test
-- failed, then how many lines read as an example and were not run.  Such a
-- line compared its result with nothing, so the file did not pass whatever
-- its tests did, and that is the report's last line.  Returns whether the
-- file passed.
closeReport : TestOptions -> TestTarget -> Bool -> List Tally -> <IO> Bool
closeReport options target ok tallies =
  printTotalLine options.engines target.path tallies
  let tested = seedHintUnless ok
  match notRunLines options.filter target
    [] => tested
    missed =>
      putStrLn (notRunClosing target.path (listLen missed))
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
mergingEngine : TestOptions ->
  TestTarget ->
  TargetPins ->
  DoctestBatch ->
  Option Engine
mergingEngine options target pins batch = match options.engines
  [engine] if isSome (probeBackendOf engine)
    && target.moduleId /= preludeModuleId
    && not (anyList (e => isNone (exampleExpected e)) batch.examples)
    && nativeProbeCount options target pins engine batch >= 2 => Some engine
  _ => None

-- The probes the compiled arms build one per arm: the doctests, the batch of
-- ordinary tests, each test pinned as an expected error of [engine], and the
-- properties.
nativeProbeCount : TestOptions ->
  TestTarget ->
  TargetPins ->
  Engine ->
  DoctestBatch ->
  Int
nativeProbeCount options target pins engine batch =
  let doctests = if isNonEmptyL batch.examples then 1 else 0
  let tests = match nativeTestArmsOf options target pins engine
    Some (_, pinned) => 1 + listLen pinned
    None => 0
  let props = if hasProps target.decls then 1 else 0
  doctests + tests + props

-- `nativeRunsFor` on the import-bearing arm, whose pair is already prepared.
multiNativeRuns : TestOptions ->
  TestTarget ->
  TargetPins ->
  Result String ProgramTrees ->
  DoctestBatch ->
  <IO> Option NativeArmResults
multiNativeRuns options target pins trees batch =
  nativeRunsFor
    (mergingEngine options target pins batch)
    options
    target
    pins
    trees
    batch

-- `nativeRunsFor` on the prelude-only arm, with the pair it prepares early when
-- the merged probe needs it: a merged probe plans the properties before the
-- doctest phase, and the native doctest arm reads no tree, so nothing that
-- phase evaluates is elaborated in between.  The first component is that early
-- pair, None when each arm runs on a probe of its own; [trees] builds it.
singleNativeRuns : TestOptions ->
  TestTarget ->
  TargetPins ->
  (Unit -> <IO> Result String ProgramTrees) ->
  DoctestBatch ->
  <IO> (Option (Result String ProgramTrees), Option NativeArmResults)
singleNativeRuns options target pins trees batch =
  let merging = mergingEngine options target pins batch
  let early =
    if isSome merging && runsLaterPhases options target then
      Some (trees ())
    else
      None
  let merged =
    nativeRunsFor merging options target pins (optionOr unreadTrees early) batch
  (early, merged)

-- The compiled arms' results from one merged probe (`tools/native_probe.mdk`)
-- run before the phases, or None when each arm runs on a probe of its own.
-- [merging] is the engine whose arms merge (`mergingEngine`); [trees] what the
-- property phase reads.
nativeRunsFor : Option Engine ->
  TestOptions ->
  TestTarget ->
  TargetPins ->
  Result String ProgramTrees ->
  DoctestBatch ->
  <IO> Option NativeArmResults
nativeRunsFor merging options target pins trees batch = do
  engine <- merging
  backend <- probeBackendOf engine
  Some
    (runMergedNativeArms
      backend
      target.path
      target.source
      (if isNonEmptyL batch.examples then Some batch else None)
      (nativeTestArmsOf options target pins engine)
      (nativePropPhase options target pins engine trees))

runDoctests : TestOptions ->
  Report ->
  TestTarget ->
  (DoctestBatch -> <IO> RunResult) ->
  Option NativeArmResults ->
  DoctestBatch ->
  <IO> (Bool, Tally)
runDoctests options report target interpreted merged batch =
  match report
    EveryRow => putStrLn ("running doctests in " ++ target.path)
    OmitPlainPasses => ()
  printNotRun target.path (notRunLines options.filter target)
  match batch.examples
    [] =>
      match report
        EveryRow => putStrLn "  (no doctests found)"
        OmitPlainPasses => ()
      (True, noTally)
    _ => runEngines options.engines report target.path (engine =>
      runChosenOn engine target interpreted merged batch)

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
runPropsPinned : TestOptions ->
  Report ->
  TestTarget ->
  TargetPins ->
  Result String ProgramTrees ->
  EngineRows ->
  <IO> (Bool, Tally)
runPropsPinned options report target pins trees rows
  | not (hasProps target.decls) = (True, noTally)
  | otherwise = match trees
    Err err =>
      ePutStrLn err
      (False, noTally)
    Ok _ =>
      let graded =
        gradeProps pins (propsReportPinned options target pins trees rows)
      let ok = printGradedPropRows None (quietPropRows report graded)
      printPropSummary target.path graded
      (
        ok,
        Tally {
          tallyPassed = cliCountPassedGradedProps graded,
          tallyFailed = cliCountFailedGradedProps graded,
          tallyErrors = 0,
          tallyKnownRed = knownRedCountProps graded,
        },
      )

-- ── test phase (Phase 127 restored 2026-07-11) ───────────────────────────────
-- Symmetric with the prop phase: only runs (and prints) if the file declares
-- `test "…"` decls.  Each body is evaluated to an `Expectation` VALUE (panics are
-- NOT caught — a genuinely-crashing body aborts the run), and the pass/fail is
-- reported with the SAME shape as the doctest phase (RunResult/ExResult + loc +
-- summary + exit code), per P0-6.  Discovery reads the same shared elaboration
-- the prop phase does, and — like it — pulls the DTest bodies from the
-- ELABORATED root module so their `expectEqual`/… call sites carry the dict
-- argument (`import test`'s constrained assertions).

-- `engines` selects the execution engine(s) the same way the doctest phase's
-- does, and each engine's block is labelled when there is more than one.
runTestDeclsPinned : TestOptions ->
  Report ->
  TestTarget ->
  TargetPins ->
  EngineRows ->
  <IO> (Bool, Tally)
runTestDeclsPinned options report target pins rows
  | not (runsTests options target) = (True, noTally)
  | otherwise =
    let graded =
      gradeTests
        pins
        (testRowsForPins (testDeclsReportPinned options target pins rows))
    let ok = printGradedTestRows options.engines report target.path graded
    (
      ok,
      Tally {
        tallyPassed = cliCountPassedGradedTests graded,
        tallyFailed = cliCountFailedGradedTests graded,
        tallyErrors = snd (gradedTestHumanFailureCounts graded),
        tallyKnownRed = knownRedCountTests graded,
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
  let prelude = testPrelude inputs
  -- A panic during a graded run names the target, as `driveSingle`/`driveMulti`
  -- do for the printing arm.
  currentEvalFile := target.path
  if hasUseDecls target.decls then
    reportMulti options prelude target pins
  else
    map
      (held => reportSingle options prelude target held pins)
      (singleFileGate prelude target)

-- The import-bearing arm of `runTestGradedReport`: the SAME one load + one
-- elaboration + one gate `medaka test`'s printing arm uses (`driveMulti`), so
-- MCP and the CLI can never disagree about a module.
reportMulti : TestOptions ->
  TestPrelude ->
  TestTarget ->
  TargetPins ->
  <IO> Result TestReportError GradedReport
reportMulti options prelude target pins =
  let examples =
    filterExamplesByName options.filter (targetExamples target.source)
  let gated = prepareMulti MultiRequest {
    prelude = prelude,
    target = target,
    treeUse = treeUseOf options.engines target,
    examples = examples,
    stdlibTrees = FromSource,
    held = False,
  }
  map
    ((prepared, judged) =>
      let trees = phaseTrees options.engines target prepared
      let merged = multiNativeRuns options target pins trees judged
      armAbortReport options.engines
      let doctests =
        doctestReport
          options
          target
          (interpretedDoctests options prelude target)
          merged
          judged
      let (props, tests) =
        laterPhaseRows options prelude target pins trees merged
      GradedReport {
        doctests = doctests,
        props = props,
        propLines = reportedPropLines target props,
        tests = tests,
        notRun = notRunLines options.filter target,
      })
    gated

-- The prelude-only arm: the prop and `test "…"` phases share one elaboration,
-- which is not built for a module that declares nothing for it to run.
reportSingle : TestOptions ->
  TestPrelude ->
  TestTarget ->
  Option ProgramTrees ->
  TargetPins ->
  <IO> GradedReport
reportSingle options prelude target held pins =
  let examples =
    filterExamplesByName options.filter (targetExamples target.source)
  let (batch, _) = singleExamplesResolved prelude target examples
  let elaborate = _ => singlePhaseTrees options.engines prelude target held
  let (early, merged) = singleNativeRuns options target pins elaborate batch
  armAbortReport options.engines
  let doctests =
    doctestReport
      options
      target
      (interpretedDoctests options prelude target)
      merged
      batch
  let (props, tests) =
    if runsLaterPhases options target then
      let trees = match early
        Some elaborated => elaborated
        None => elaborate ()
      laterPhaseRows options prelude target pins trees merged
    else
      ([], [])
  GradedReport {
    doctests = doctests,
    props = props,
    propLines = reportedPropLines target props,
    tests = tests,
    notRun = notRunLines options.filter target,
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
  let root = envOr "MEDAKA_ROOT" (defaultMedakaRoot ())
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
(DUse false (UseGroup ("driver" "loader") ((mem "namelessFault" false) (mem "packageFaultsOf" false) (mem "targetSearchRoots" false) (mem "readKeptTarget" false))))
(DUse false (UseGroup ("driver" "build_cmd") ((mem "readPreludeSources" false) (mem "defaultMedakaRoot" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryManifestProfile" false))))
(DUse false (UseGroup ("eval" "eval") ((mem "currentEvalFile" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "RunResult" false) (mem "Engine" false) (mem "engineName" false) (mem "DoctestBatch" false) (mem "hasUseDecls" false) (mem "exampleExpected" false) (mem "printNotRun" false))))
(DUse false (UseGroup ("tools" "native_probe") ((mem "NativeArmResults" false) (mem "runMergedNativeArms" false))))
(DUse false (UseGroup ("tools" "probe_backend") ((mem "probeBackendOf" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "hasProps" false))))
(DUse false (UseGroup ("tools" "test_pins") ((mem "TargetPins" false))))
(DUse false (UseGroup ("tools" "test_pins_report") ((mem "GradedProp" false) (mem "GradedTest" false) (mem "gradeProps" false) (mem "gradeTests" false) (mem "knownRedCountProps" false) (mem "knownRedCountTests" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "entryParseErrorText" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false) (mem "listLen" false) (mem "isNonEmptyL" false) (mem "anyList" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "baseOf" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("tools" "test_decls") ((mem "nativeTestArmsOf" false) (mem "testDeclsReportPinned" false) (mem "testRowsForPins" false))))
(DUse false (UseGroup ("tools" "test_doctests") ((mem "doctestReport" false) (mem "runChosenOn" false))))
(DUse false (UseGroup ("tools" "test_gate") ((mem "TestReportError" true) (mem "gateRefusal" false) (mem "loadFailure" false) (mem "renderTestReportError" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "Report" true) (mem "TestOptions" false) (mem "engineNotReady" false) (mem "enginesReady" false))))
(DUse false (UseGroup ("tools" "test_props") ((mem "nativePropPhase" false) (mem "propsReportPinned" false))))
(DUse false (UseGroup ("tools" "test_report") ((mem "GradedReport" true) (mem "Tally" true) (mem "cliCountFailedGradedProps" false) (mem "cliCountFailedGradedTests" false) (mem "cliCountPassedGradedProps" false) (mem "cliCountPassedGradedTests" false) (mem "gradedTestHumanFailureCounts" false) (mem "noTally" false) (mem "printGradedPropRows" false) (mem "printGradedTestRows" false) (mem "printPropSummary" false) (mem "printTotalLine" false) (mem "notRunClosing" false) (mem "quietPropRows" false) (mem "reportDoctests" false) (mem "tallyAdd" false))))
(DUse false (UseGroup ("tools" "test_seed") ((mem "armAbortReport" false) (mem "seedHintUnless" false))))
(DUse false (UseGroup ("tools" "test_selection") ((mem "filterExamplesByName" false) (mem "filterMatchedNothing" false) (mem "filterMatchedNothingNotice" false) (mem "loadTargetPins" false) (mem "notRunLines" false) (mem "runsLaterPhases" false) (mem "runsTests" false))))
(DUse false (UseGroup ("tools" "test_trees") ((mem "EngineRows" true) (mem "MultiRequest" true) (mem "ProgramTrees" false) (mem "StdlibTrees" true) (mem "TestPrelude" false) (mem "heldByGroup" false) (mem "holdTestPrelude" false) (mem "phaseTrees" false) (mem "prepareMulti" false) (mem "singleExamplesResolved" false) (mem "singleFileGate" false) (mem "singlePhaseTrees" false) (mem "testPrelude" false) (mem "treeUseOf" false) (mem "unreadTrees" false))))
(DUse false (UseGroup ("tools" "test_walk") ((mem "walkAckEnv" false) (mem "walkAckLine" false))))
(DUse false (UseGroup ("tools" "test_worker") ((mem "evalWorkerFor" false) (mem "interpretedDoctests" false))))
(DTypeSig true "runTest" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool")))))))))
(DFunDef false "runTest" ((PVar "options") (PVar "report") (PVar "runtimeP") (PVar "coreP") (PVar "target") (PVar "roots")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "besideRuntime") (EVar "runtimeP")) (EVar "coreP"))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "error: `core.mdk` must be the one beside `runtime.mdk`, got `")) (EApp (EVar "$core.display") (EVar "coreP"))) (ELit (LString "`"))))) (DoExpr (EVar "False"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "prepareTarget") (EFieldAccess (EVar "options") "engines")) (EApp (EVar "dirOf") (EVar "runtimeP"))) (EVar "target")) (arm (PCon "Err" (PVar "failure")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EVar "renderTestReportError") (EVar "failure")))) (DoExpr (EVar "False")))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "runTestUnderProfile") (EVar "options")) (EVar "report")) (EVar "runtimeP")) (EVar "target")) (EVar "roots")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "prepareTarget" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "Unit")))))))
(DFunDef false "prepareTarget" ((PVar "engines") (PVar "stdlibDir") (PVar "target")) (EBlock (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoExpr (EMatch (EApp (EApp (EVar "orElse") (EApp (EVar "namelessFault") (EVar "target"))) (EApp (EApp (EVar "packageFaultsOf") (EVar "target")) (EVar "roots"))) (arm (PCon "Some" (PVar "le")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "loadFailure") (EVar "stdlibDir")) (EVar "target")) (EVar "le")))) (arm (PCon "None") () (EMatch (EApp (EVar "enginesReady") (EVar "engines")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EApp (EVar "TestSetupError") (EApp (EApp (EVar "engineNotReady") (EVar "target")) (EVar "m"))))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the package graph judged the manifest above"))) (EApp (EApp (EVar "carryManifestProfile") (EVar "stdlibDir")) (EVar "target")))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))))))))
(DTypeSig false "besideRuntime" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "besideRuntime" ((PVar "runtimeP") (PVar "coreP")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "baseOf") (EVar "coreP")) (ELit (LString "core.mdk"))) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EVar "coreP"))) (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EVar "runtimeP"))))))
(DTypeSig false "runTestUnderProfile" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool"))))))))
(DFunDef false "runTestUnderProfile" ((PVar "options") (PVar "report") (PVar "runtimeP") (PVar "path") (PVar "roots")) (EMatch (EApp (EVar "readPreludeSources") (EApp (EVar "dirOf") (EVar "runtimeP"))) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "e"))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PVar "inputs")) () (EMatch (EApp (EApp (EVar "readKeptTarget") (ELit (LString "test"))) (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "e"))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PVar "source")) () (EMatch (EApp (EVar "parseTargetResult") (EVar "source")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EApp (EApp (EApp (EVar "entryParseErrorText") (EApp (EVar "dirOf") (EVar "runtimeP"))) (EVar "source")) (EVar "path")) (EVar "roots")) (EVar "e")))) (DoExpr (EVar "False")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "target") (EApp (EApp (EApp (EVar "targetUnder") (EVar "roots")) (EVar "path")) (EVar "source"))) (DoExpr (EMatch (EApp (EVar "loadTargetPins") (EVar "target")) (arm (PCon "Err" (PVar "err")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "err"))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PVar "pins")) () (EBlock (DoExpr (EApp (EApp (EVar "holdTestPrelude") (EVar "True")) (EVar "inputs"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "driveAll") (EVar "options")) (EVar "report")) (EApp (EVar "testPrelude") (EVar "inputs"))) (EVar "target")) (EVar "pins")))))))))))))))
(DTypeSig false "driveAll" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyEffect ("IO") None (TyCon "Bool"))))))))
(DFunDef false "driveAll" ((PVar "options") (PVar "report") (PVar "prelude") (PVar "target") (PVar "pins")) (EIf (EApp (EVar "hasUseDecls") (EFieldAccess (EVar "target") "decls")) (EApp (EApp (EApp (EApp (EApp (EVar "driveMulti") (EVar "options")) (EVar "report")) (EVar "prelude")) (EVar "target")) (EVar "pins")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "singleFileGate") (EVar "prelude")) (EVar "target")) (arm (PCon "Err" (PVar "err")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "gateRefusal") (EVar "target")) (EVar "err")))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PVar "held")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "driveSingle") (EVar "options")) (EVar "report")) (EVar "prelude")) (EVar "target")) (EVar "held")) (EVar "pins")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "driveMulti" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyEffect ("IO") None (TyCon "Bool"))))))))
(DFunDef false "driveMulti" ((PVar "options") (PVar "report") (PVar "prelude") (PVar "target") (PVar "pins")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EFieldAccess (EVar "target") "path"))) (DoLet false false (PVar "examples") (EApp (EApp (EVar "filterExamplesByName") (EFieldAccess (EVar "options") "filter")) (EApp (EVar "targetExamples") (EFieldAccess (EVar "target") "source")))) (DoLet false false (PVar "held") (EApp (EApp (EVar "heldByGroup") (EVar "options")) (EVar "target"))) (DoLet false false (PVar "gated") (EApp (EVar "prepareMulti") (ERecordCreate "MultiRequest" ((fa "prelude" (EVar "prelude")) (fa "target" (EVar "target")) (fa "treeUse" (EApp (EApp (EVar "treeUseOf") (EFieldAccess (EVar "options") "engines")) (EVar "target"))) (fa "examples" (EVar "examples")) (fa "stdlibTrees" (EVar "FromShippedFiles")) (fa "held" (EVar "held")))))) (DoExpr (EMatch (EVar "gated") (arm (PCon "Err" (PVar "err")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "gateRefusal") (EVar "target")) (EVar "err")))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PTuple (PVar "prepared") (PVar "judged"))) () (EIf (EApp (EApp (EVar "filterMatchedNothing") (EFieldAccess (EVar "options") "filter")) (EVar "target")) (EBlock (DoExpr (EApp (EVar "filterMatchedNothingNotice") (EFieldAccess (EVar "target") "path"))) (DoExpr (EVar "False"))) (EBlock (DoLet false false (PVar "trees") (EApp (EApp (EApp (EVar "phaseTrees") (EFieldAccess (EVar "options") "engines")) (EVar "target")) (EVar "prepared"))) (DoLet false false (PVar "merged") (EApp (EApp (EApp (EApp (EApp (EVar "multiNativeRuns") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "judged"))) (DoExpr (EApp (EVar "armAbortReport") (EFieldAccess (EVar "options") "engines"))) (DoLet false false (PVar "interpreted") (EApp (EApp (EApp (EVar "interpretedDoctests") (EVar "options")) (EVar "prelude")) (EVar "target"))) (DoLet false false (PTuple (PVar "doctestsOk") (PVar "doctests")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runDoctests") (EVar "options")) (EVar "report")) (EVar "target")) (EVar "interpreted")) (EVar "merged")) (EVar "judged"))) (DoLet false false (PTuple (PVar "laterOk") (PVar "later")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runLaterPhases") (EVar "options")) (EVar "report")) (EVar "prelude")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "merged"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "closeReport") (EVar "options")) (EVar "target")) (EBinOp "&&" (EVar "doctestsOk") (EVar "laterOk"))) (EBinOp "::" (EVar "doctests") (EVar "later")))))))))))
(DTypeSig false "driveSingle" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "Option") (TyCon "ProgramTrees")) (TyFun (TyCon "TargetPins") (TyEffect ("IO") None (TyCon "Bool")))))))))
(DFunDef false "driveSingle" ((PVar "options") (PVar "report") (PVar "prelude") (PVar "target") (PVar "held") (PVar "pins")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EFieldAccess (EVar "target") "path"))) (DoLet false false (PVar "examples") (EApp (EApp (EVar "filterExamplesByName") (EFieldAccess (EVar "options") "filter")) (EApp (EVar "targetExamples") (EFieldAccess (EVar "target") "source")))) (DoExpr (EIf (EApp (EApp (EVar "filterMatchedNothing") (EFieldAccess (EVar "options") "filter")) (EVar "target")) (EBlock (DoExpr (EApp (EVar "filterMatchedNothingNotice") (EFieldAccess (EVar "target") "path"))) (DoExpr (EVar "False"))) (EBlock (DoLet false false (PTuple (PVar "batch") PWild) (EApp (EApp (EApp (EVar "singleExamplesResolved") (EVar "prelude")) (EVar "target")) (EVar "examples"))) (DoLet false false (PVar "elaborate") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "singlePhaseTrees") (EFieldAccess (EVar "options") "engines")) (EVar "prelude")) (EVar "target")) (EVar "held")))) (DoLet false false (PTuple (PVar "early") (PVar "merged")) (EApp (EApp (EApp (EApp (EApp (EVar "singleNativeRuns") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "elaborate")) (EVar "batch"))) (DoExpr (EApp (EVar "armAbortReport") (EFieldAccess (EVar "options") "engines"))) (DoLet false false (PVar "interpreted") (EApp (EApp (EApp (EVar "interpretedDoctests") (EVar "options")) (EVar "prelude")) (EVar "target"))) (DoLet false false (PTuple (PVar "doctestsOk") (PVar "doctests")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runDoctests") (EVar "options")) (EVar "report")) (EVar "target")) (EVar "interpreted")) (EVar "merged")) (EVar "batch"))) (DoLet false false (PTuple (PVar "laterOk") (PVar "later")) (EIf (EApp (EApp (EVar "runsLaterPhases") (EVar "options")) (EVar "target")) (EBlock (DoLet false false (PVar "trees") (EMatch (EVar "early") (arm (PCon "Some" (PVar "elaborated")) () (EVar "elaborated")) (arm (PCon "None") () (EApp (EVar "elaborate") (ELit LUnit))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runLaterPhases") (EVar "options")) (EVar "report")) (EVar "prelude")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "merged")))) (ETuple (EVar "True") (EListLit)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "closeReport") (EVar "options")) (EVar "target")) (EBinOp "&&" (EVar "doctestsOk") (EVar "laterOk"))) (EBinOp "::" (EVar "doctests") (EVar "later")))))))))
(DTypeSig false "runLaterPhases" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "Tally"))))))))))))
(DFunDef false "runLaterPhases" ((PVar "options") (PVar "report") (PVar "prelude") (PVar "target") (PVar "pins") (PVar "trees") (PVar "merged")) (EBlock (DoLet false false (PVar "worker") (EApp (EApp (EApp (EApp (EApp (EVar "evalWorkerFor") (EVar "options")) (EVar "prelude")) (EVar "target")) (EVar "pins")) (EVar "trees"))) (DoLet false false (PVar "rows") (EHeadAnnot (EApp (EVar "$core.fromEntries") (EListLit (EVar "merged") (EVar "worker"))) (TyApp (TyCon "EngineRows") (TyVar "_a")))) (DoLet false false (PTuple (PVar "propsOk") (PVar "props")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPropsPinned") (EVar "options")) (EVar "report")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "rows"))) (DoLet false false (PTuple (PVar "testsOk") (PVar "tests")) (EApp (EApp (EApp (EApp (EApp (EVar "runTestDeclsPinned") (EVar "options")) (EVar "report")) (EVar "target")) (EVar "pins")) (EVar "rows"))) (DoExpr (ETuple (EBinOp "&&" (EVar "propsOk") (EVar "testsOk")) (EListLit (EVar "props") (EVar "tests"))))))
(DTypeSig false "laterPhaseRows" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "GradedProp")) (TyApp (TyCon "List") (TyCon "GradedTest")))))))))))
(DFunDef false "laterPhaseRows" ((PVar "options") (PVar "prelude") (PVar "target") (PVar "pins") (PVar "trees") (PVar "merged")) (EBlock (DoLet false false (PVar "worker") (EApp (EApp (EApp (EApp (EApp (EVar "evalWorkerFor") (EVar "options")) (EVar "prelude")) (EVar "target")) (EVar "pins")) (EVar "trees"))) (DoLet false false (PVar "rows") (EHeadAnnot (EApp (EVar "$core.fromEntries") (EListLit (EVar "merged") (EVar "worker"))) (TyApp (TyCon "EngineRows") (TyVar "_a")))) (DoLet false false (PVar "props") (EApp (EApp (EApp (EApp (EApp (EVar "propsReportPinned") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "rows"))) (DoLet false false (PVar "tests") (EApp (EApp (EApp (EApp (EVar "testDeclsReportPinned") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "rows"))) (DoExpr (ETuple (EApp (EApp (EVar "gradeProps") (EVar "pins")) (EVar "props")) (EApp (EApp (EVar "gradeTests") (EVar "pins")) (EApp (EVar "testRowsForPins") (EVar "tests")))))))
(DTypeSig false "closeReport" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Tally")) (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "closeReport" ((PVar "options") (PVar "target") (PVar "ok") (PVar "tallies")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "printTotalLine") (EFieldAccess (EVar "options") "engines")) (EFieldAccess (EVar "target") "path")) (EVar "tallies"))) (DoLet false false (PVar "tested") (EApp (EVar "seedHintUnless") (EVar "ok"))) (DoExpr (EMatch (EApp (EApp (EVar "notRunLines") (EFieldAccess (EVar "options") "filter")) (EVar "target")) (arm (PList) () (EVar "tested")) (arm (PVar "missed") () (EBlock (DoExpr (EApp (EVar "putStrLn") (EApp (EApp (EVar "notRunClosing") (EFieldAccess (EVar "target") "path")) (EApp (EVar "listLen") (EVar "missed"))))) (DoExpr (EVar "False"))))))))
(DTypeSig false "mergingEngine" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "DoctestBatch") (TyApp (TyCon "Option") (TyCon "Engine")))))))
(DFunDef false "mergingEngine" ((PVar "options") (PVar "target") (PVar "pins") (PVar "batch")) (EMatch (EFieldAccess (EVar "options") "engines") (arm (PList (PVar "engine")) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "probeBackendOf") (EVar "engine"))) (EBinOp "/=" (EFieldAccess (EVar "target") "moduleId") (EVar "preludeModuleId"))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EApp (EVar "isNone") (EApp (EVar "exampleExpected") (EVar "e"))))) (EFieldAccess (EVar "batch") "examples")))) (EBinOp ">=" (EApp (EApp (EApp (EApp (EApp (EVar "nativeProbeCount") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine")) (EVar "batch")) (ELit (LInt 2)))))) (EApp (EVar "Some") (EVar "engine"))) (arm PWild () (EVar "None"))))
(DTypeSig false "nativeProbeCount" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "Engine") (TyFun (TyCon "DoctestBatch") (TyCon "Int")))))))
(DFunDef false "nativeProbeCount" ((PVar "options") (PVar "target") (PVar "pins") (PVar "engine") (PVar "batch")) (EBlock (DoLet false false (PVar "doctests") (EIf (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "batch") "examples")) (ELit (LInt 1)) (ELit (LInt 0)))) (DoLet false false (PVar "tests") (EMatch (EApp (EApp (EApp (EApp (EVar "nativeTestArmsOf") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine")) (arm (PCon "Some" (PTuple PWild (PVar "pinned"))) () (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "listLen") (EVar "pinned")))) (arm (PCon "None") () (ELit (LInt 0))))) (DoLet false false (PVar "props") (EIf (EApp (EVar "hasProps") (EFieldAccess (EVar "target") "decls")) (ELit (LInt 1)) (ELit (LInt 0)))) (DoExpr (EBinOp "+" (EBinOp "+" (EVar "doctests") (EVar "tests")) (EVar "props")))))
(DTypeSig false "multiNativeRuns" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "NativeArmResults")))))))))
(DFunDef false "multiNativeRuns" ((PVar "options") (PVar "target") (PVar "pins") (PVar "trees") (PVar "batch")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeRunsFor") (EApp (EApp (EApp (EApp (EVar "mergingEngine") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "batch"))) (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "batch")))
(DTypeSig false "singleNativeRuns" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")))) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees"))) (TyApp (TyCon "Option") (TyCon "NativeArmResults"))))))))))
(DFunDef false "singleNativeRuns" ((PVar "options") (PVar "target") (PVar "pins") (PVar "trees") (PVar "batch")) (EBlock (DoLet false false (PVar "merging") (EApp (EApp (EApp (EApp (EVar "mergingEngine") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "batch"))) (DoLet false false (PVar "early") (EIf (EBinOp "&&" (EApp (EVar "isSome") (EVar "merging")) (EApp (EApp (EVar "runsLaterPhases") (EVar "options")) (EVar "target"))) (EApp (EVar "Some") (EApp (EVar "trees") (ELit LUnit))) (EVar "None"))) (DoLet false false (PVar "merged") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeRunsFor") (EVar "merging")) (EVar "options")) (EVar "target")) (EVar "pins")) (EApp (EApp (EVar "optionOr") (EVar "unreadTrees")) (EVar "early"))) (EVar "batch"))) (DoExpr (ETuple (EVar "early") (EVar "merged")))))
(DTypeSig false "nativeRunsFor" (TyFun (TyApp (TyCon "Option") (TyCon "Engine")) (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "NativeArmResults"))))))))))
(DFunDef false "nativeRunsFor" ((PVar "merging") (PVar "options") (PVar "target") (PVar "pins") (PVar "trees") (PVar "batch")) (EApp (EApp (EVar "$core.andThen") (EVar "merging")) (ELam ((PVar "engine")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "probeBackendOf") (EVar "engine"))) (ELam ((PVar "backend")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runMergedNativeArms") (EVar "backend")) (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "target") "source")) (EIf (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "batch") "examples")) (EApp (EVar "Some") (EVar "batch")) (EVar "None"))) (EApp (EApp (EApp (EApp (EVar "nativeTestArmsOf") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine"))) (EApp (EApp (EApp (EApp (EApp (EVar "nativePropPhase") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine")) (EVar "trees")))))))))
(DTypeSig false "runDoctests" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "TestTarget") (TyFun (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyCon "RunResult"))) (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally"))))))))))
(DFunDef false "runDoctests" ((PVar "options") (PVar "report") (PVar "target") (PVar "interpreted") (PVar "merged") (PVar "batch")) (EBlock (DoExpr (EMatch (EVar "report") (arm (PCon "EveryRow") () (EApp (EVar "putStrLn") (EBinOp "++" (ELit (LString "running doctests in ")) (EFieldAccess (EVar "target") "path")))) (arm (PCon "OmitPlainPasses") () (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "printNotRun") (EFieldAccess (EVar "target") "path")) (EApp (EApp (EVar "notRunLines") (EFieldAccess (EVar "options") "filter")) (EVar "target")))) (DoExpr (EMatch (EFieldAccess (EVar "batch") "examples") (arm (PList) () (EBlock (DoExpr (EMatch (EVar "report") (arm (PCon "EveryRow") () (EApp (EVar "putStrLn") (ELit (LString "  (no doctests found)")))) (arm (PCon "OmitPlainPasses") () (ELit LUnit)))) (DoExpr (ETuple (EVar "True") (EVar "noTally"))))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "runEngines") (EFieldAccess (EVar "options") "engines")) (EVar "report")) (EFieldAccess (EVar "target") "path")) (ELam ((PVar "engine")) (EApp (EApp (EApp (EApp (EApp (EVar "runChosenOn") (EVar "engine")) (EVar "target")) (EVar "interpreted")) (EVar "merged")) (EVar "batch")))))))))
(DTypeSig false "runEngines" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Engine") (TyEffect ("IO") None (TyCon "RunResult"))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally"))))))))
(DFunDef false "runEngines" ((PList (PVar "engine")) (PVar "report") (PVar "path") (PVar "run")) (EApp (EApp (EApp (EVar "reportDoctests") (EVar "report")) (EVar "path")) (EApp (EVar "run") (EVar "engine"))))
(DFunDef false "runEngines" ((PVar "engines") (PVar "report") (PVar "path") (PVar "run")) (EApp (EApp (EApp (EApp (EVar "runEnginesTagged") (EVar "engines")) (EVar "report")) (EVar "path")) (EVar "run")))
(DTypeSig false "runEnginesTagged" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Engine") (TyEffect ("IO") None (TyCon "RunResult"))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally"))))))))
(DFunDef false "runEnginesTagged" ((PVar "engines") (PVar "report") (PVar "path") (PVar "run")) (ELetGroup ((lgb "go" (clause ((PList)) (ETuple (EVar "True") (EVar "noTally"))) (clause ((PCons (PVar "engine") (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "putStrLn") (ELit (LString "")))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "-- ")) (EApp (EVar "$core.display") (EApp (EVar "engineName") (EVar "engine")))) (ELit (LString " --"))))) (DoLet false false (PTuple (PVar "ok") (PVar "tally")) (EApp (EApp (EApp (EVar "reportDoctests") (EVar "report")) (EVar "path")) (EApp (EVar "run") (EVar "engine")))) (DoLet false false (PTuple (PVar "restOk") (PVar "restTally")) (EApp (EVar "go") (EVar "rest"))) (DoExpr (ETuple (EBinOp "&&" (EVar "ok") (EVar "restOk")) (EApp (EApp (EVar "tallyAdd") (EVar "tally")) (EVar "restTally")))))))) (EApp (EVar "go") (EVar "engines"))))
(DTypeSig false "runPropsPinned" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "EngineRows") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally"))))))))))
(DFunDef false "runPropsPinned" ((PVar "options") (PVar "report") (PVar "target") (PVar "pins") (PVar "trees") (PVar "rows")) (EIf (EApp (EVar "not") (EApp (EVar "hasProps") (EFieldAccess (EVar "target") "decls"))) (ETuple (EVar "True") (EVar "noTally")) (EIf (EVar "otherwise") (EMatch (EVar "trees") (arm (PCon "Err" (PVar "err")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "err"))) (DoExpr (ETuple (EVar "False") (EVar "noTally"))))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "graded") (EApp (EApp (EVar "gradeProps") (EVar "pins")) (EApp (EApp (EApp (EApp (EApp (EVar "propsReportPinned") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "rows")))) (DoLet false false (PVar "ok") (EApp (EApp (EVar "printGradedPropRows") (EVar "None")) (EApp (EApp (EVar "quietPropRows") (EVar "report")) (EVar "graded")))) (DoExpr (EApp (EApp (EVar "printPropSummary") (EFieldAccess (EVar "target") "path")) (EVar "graded"))) (DoExpr (ETuple (EVar "ok") (ERecordCreate "Tally" ((fa "tallyPassed" (EApp (EVar "cliCountPassedGradedProps") (EVar "graded"))) (fa "tallyFailed" (EApp (EVar "cliCountFailedGradedProps") (EVar "graded"))) (fa "tallyErrors" (ELit (LInt 0))) (fa "tallyKnownRed" (EApp (EVar "knownRedCountProps") (EVar "graded")))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "runTestDeclsPinned" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "EngineRows") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally")))))))))
(DFunDef false "runTestDeclsPinned" ((PVar "options") (PVar "report") (PVar "target") (PVar "pins") (PVar "rows")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "runsTests") (EVar "options")) (EVar "target"))) (ETuple (EVar "True") (EVar "noTally")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "graded") (EApp (EApp (EVar "gradeTests") (EVar "pins")) (EApp (EVar "testRowsForPins") (EApp (EApp (EApp (EApp (EVar "testDeclsReportPinned") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "rows"))))) (DoLet false false (PVar "ok") (EApp (EApp (EApp (EApp (EVar "printGradedTestRows") (EFieldAccess (EVar "options") "engines")) (EVar "report")) (EFieldAccess (EVar "target") "path")) (EVar "graded"))) (DoExpr (ETuple (EVar "ok") (ERecordCreate "Tally" ((fa "tallyPassed" (EApp (EVar "cliCountPassedGradedTests") (EVar "graded"))) (fa "tallyFailed" (EApp (EVar "cliCountFailedGradedTests") (EVar "graded"))) (fa "tallyErrors" (EApp (EVar "snd") (EApp (EVar "gradedTestHumanFailureCounts") (EVar "graded")))) (fa "tallyKnownRed" (EApp (EVar "knownRedCountTests") (EVar "graded")))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "runTestGradedReport" (TyFun (TyCon "TestOptions") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")))))))
(DFunDef false "runTestGradedReport" ((PVar "options") (PVar "inputs") (PVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "prepareTarget") (EFieldAccess (EVar "options") "engines")) (EFieldAccess (EVar "inputs") "pnStdlibDir")) (EFieldAccess (EVar "target") "path"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "TestSetupError")) (EApp (EVar "loadTargetPins") (EVar "target")))) (ELam ((PVar "pins")) (EApp (EApp (EApp (EApp (EVar "reportPinned") (EVar "options")) (EVar "inputs")) (EVar "target")) (EVar "pins")))))))
(DTypeSig false "reportPinned" (TyFun (TyCon "TestOptions") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport"))))))))
(DFunDef false "reportPinned" ((PVar "options") (PVar "inputs") (PVar "target") (PVar "pins")) (EBlock (DoLet false false (PVar "prelude") (EApp (EVar "testPrelude") (EVar "inputs"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EFieldAccess (EVar "target") "path"))) (DoExpr (EIf (EApp (EVar "hasUseDecls") (EFieldAccess (EVar "target") "decls")) (EApp (EApp (EApp (EApp (EVar "reportMulti") (EVar "options")) (EVar "prelude")) (EVar "target")) (EVar "pins")) (EApp (EApp (EVar "map") (ELam ((PVar "held")) (EApp (EApp (EApp (EApp (EApp (EVar "reportSingle") (EVar "options")) (EVar "prelude")) (EVar "target")) (EVar "held")) (EVar "pins")))) (EApp (EApp (EVar "singleFileGate") (EVar "prelude")) (EVar "target")))))))
(DTypeSig false "reportMulti" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport"))))))))
(DFunDef false "reportMulti" ((PVar "options") (PVar "prelude") (PVar "target") (PVar "pins")) (EBlock (DoLet false false (PVar "examples") (EApp (EApp (EVar "filterExamplesByName") (EFieldAccess (EVar "options") "filter")) (EApp (EVar "targetExamples") (EFieldAccess (EVar "target") "source")))) (DoLet false false (PVar "gated") (EApp (EVar "prepareMulti") (ERecordCreate "MultiRequest" ((fa "prelude" (EVar "prelude")) (fa "target" (EVar "target")) (fa "treeUse" (EApp (EApp (EVar "treeUseOf") (EFieldAccess (EVar "options") "engines")) (EVar "target"))) (fa "examples" (EVar "examples")) (fa "stdlibTrees" (EVar "FromSource")) (fa "held" (EVar "False")))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "prepared") (PVar "judged"))) (EBlock (DoLet false false (PVar "trees") (EApp (EApp (EApp (EVar "phaseTrees") (EFieldAccess (EVar "options") "engines")) (EVar "target")) (EVar "prepared"))) (DoLet false false (PVar "merged") (EApp (EApp (EApp (EApp (EApp (EVar "multiNativeRuns") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "judged"))) (DoExpr (EApp (EVar "armAbortReport") (EFieldAccess (EVar "options") "engines"))) (DoLet false false (PVar "doctests") (EApp (EApp (EApp (EApp (EApp (EVar "doctestReport") (EVar "options")) (EVar "target")) (EApp (EApp (EApp (EVar "interpretedDoctests") (EVar "options")) (EVar "prelude")) (EVar "target"))) (EVar "merged")) (EVar "judged"))) (DoLet false false (PTuple (PVar "props") (PVar "tests")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "laterPhaseRows") (EVar "options")) (EVar "prelude")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "merged"))) (DoExpr (ERecordCreate "GradedReport" ((fa "doctests" (EVar "doctests")) (fa "props" (EVar "props")) (fa "propLines" (EApp (EApp (EVar "reportedPropLines") (EVar "target")) (EVar "props"))) (fa "tests" (EVar "tests")) (fa "notRun" (EApp (EApp (EVar "notRunLines") (EFieldAccess (EVar "options") "filter")) (EVar "target"))))))))) (EVar "gated")))))
(DTypeSig false "reportSingle" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "Option") (TyCon "ProgramTrees")) (TyFun (TyCon "TargetPins") (TyEffect ("IO") None (TyCon "GradedReport"))))))))
(DFunDef false "reportSingle" ((PVar "options") (PVar "prelude") (PVar "target") (PVar "held") (PVar "pins")) (EBlock (DoLet false false (PVar "examples") (EApp (EApp (EVar "filterExamplesByName") (EFieldAccess (EVar "options") "filter")) (EApp (EVar "targetExamples") (EFieldAccess (EVar "target") "source")))) (DoLet false false (PTuple (PVar "batch") PWild) (EApp (EApp (EApp (EVar "singleExamplesResolved") (EVar "prelude")) (EVar "target")) (EVar "examples"))) (DoLet false false (PVar "elaborate") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "singlePhaseTrees") (EFieldAccess (EVar "options") "engines")) (EVar "prelude")) (EVar "target")) (EVar "held")))) (DoLet false false (PTuple (PVar "early") (PVar "merged")) (EApp (EApp (EApp (EApp (EApp (EVar "singleNativeRuns") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "elaborate")) (EVar "batch"))) (DoExpr (EApp (EVar "armAbortReport") (EFieldAccess (EVar "options") "engines"))) (DoLet false false (PVar "doctests") (EApp (EApp (EApp (EApp (EApp (EVar "doctestReport") (EVar "options")) (EVar "target")) (EApp (EApp (EApp (EVar "interpretedDoctests") (EVar "options")) (EVar "prelude")) (EVar "target"))) (EVar "merged")) (EVar "batch"))) (DoLet false false (PTuple (PVar "props") (PVar "tests")) (EIf (EApp (EApp (EVar "runsLaterPhases") (EVar "options")) (EVar "target")) (EBlock (DoLet false false (PVar "trees") (EMatch (EVar "early") (arm (PCon "Some" (PVar "elaborated")) () (EVar "elaborated")) (arm (PCon "None") () (EApp (EVar "elaborate") (ELit LUnit))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "laterPhaseRows") (EVar "options")) (EVar "prelude")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "merged")))) (ETuple (EListLit) (EListLit)))) (DoExpr (ERecordCreate "GradedReport" ((fa "doctests" (EVar "doctests")) (fa "props" (EVar "props")) (fa "propLines" (EApp (EApp (EVar "reportedPropLines") (EVar "target")) (EVar "props"))) (fa "tests" (EVar "tests")) (fa "notRun" (EApp (EApp (EVar "notRunLines") (EFieldAccess (EVar "options") "filter")) (EVar "target"))))))))
(DTypeSig false "reportedPropLines" (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "reportedPropLines" (PWild (PList)) (EListLit))
(DFunDef false "reportedPropLines" ((PVar "target") PWild) (EApp (EVar "targetPropLines") (EFieldAccess (EVar "target") "source")))
(DTypeSig true "runTestOne" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "runTestOne" ((PVar "options") (PVar "report") (PVar "target")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "rtPath") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib/runtime.mdk")))) (DoLet false false (PVar "corePath") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib/core.mdk")))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "ok") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runTest") (EVar "options")) (EVar "report")) (EVar "rtPath")) (EVar "corePath")) (EVar "target")) (EVar "roots"))) (DoExpr (EIf (EApp (EVar "not") (EVar "ok")) (EApp (EVar "stageExit") (ELit (LInt 1))) (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (EVar "walkAckEnv")) (ELit (LString ""))) (EVar "target")) (EApp (EVar "putStrLn") (EApp (EVar "walkAckLine") (EVar "target"))) (ELit LUnit))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "target_parse") ((mem "TestTarget" true) (mem "parseTargetResult" false) (mem "targetExamples" false) (mem "targetPropLines" false) (mem "targetUnder" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "namelessFault" false) (mem "packageFaultsOf" false) (mem "targetSearchRoots" false) (mem "readKeptTarget" false))))
(DUse false (UseGroup ("driver" "build_cmd") ((mem "readPreludeSources" false) (mem "defaultMedakaRoot" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryManifestProfile" false))))
(DUse false (UseGroup ("eval" "eval") ((mem "currentEvalFile" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "RunResult" false) (mem "Engine" false) (mem "engineName" false) (mem "DoctestBatch" false) (mem "hasUseDecls" false) (mem "exampleExpected" false) (mem "printNotRun" false))))
(DUse false (UseGroup ("tools" "native_probe") ((mem "NativeArmResults" false) (mem "runMergedNativeArms" false))))
(DUse false (UseGroup ("tools" "probe_backend") ((mem "probeBackendOf" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "hasProps" false))))
(DUse false (UseGroup ("tools" "test_pins") ((mem "TargetPins" false))))
(DUse false (UseGroup ("tools" "test_pins_report") ((mem "GradedProp" false) (mem "GradedTest" false) (mem "gradeProps" false) (mem "gradeTests" false) (mem "knownRedCountProps" false) (mem "knownRedCountTests" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "entryParseErrorText" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false) (mem "listLen" false) (mem "isNonEmptyL" false) (mem "anyList" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "baseOf" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("tools" "test_decls") ((mem "nativeTestArmsOf" false) (mem "testDeclsReportPinned" false) (mem "testRowsForPins" false))))
(DUse false (UseGroup ("tools" "test_doctests") ((mem "doctestReport" false) (mem "runChosenOn" false))))
(DUse false (UseGroup ("tools" "test_gate") ((mem "TestReportError" true) (mem "gateRefusal" false) (mem "loadFailure" false) (mem "renderTestReportError" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "Report" true) (mem "TestOptions" false) (mem "engineNotReady" false) (mem "enginesReady" false))))
(DUse false (UseGroup ("tools" "test_props") ((mem "nativePropPhase" false) (mem "propsReportPinned" false))))
(DUse false (UseGroup ("tools" "test_report") ((mem "GradedReport" true) (mem "Tally" true) (mem "cliCountFailedGradedProps" false) (mem "cliCountFailedGradedTests" false) (mem "cliCountPassedGradedProps" false) (mem "cliCountPassedGradedTests" false) (mem "gradedTestHumanFailureCounts" false) (mem "noTally" false) (mem "printGradedPropRows" false) (mem "printGradedTestRows" false) (mem "printPropSummary" false) (mem "printTotalLine" false) (mem "notRunClosing" false) (mem "quietPropRows" false) (mem "reportDoctests" false) (mem "tallyAdd" false))))
(DUse false (UseGroup ("tools" "test_seed") ((mem "armAbortReport" false) (mem "seedHintUnless" false))))
(DUse false (UseGroup ("tools" "test_selection") ((mem "filterExamplesByName" false) (mem "filterMatchedNothing" false) (mem "filterMatchedNothingNotice" false) (mem "loadTargetPins" false) (mem "notRunLines" false) (mem "runsLaterPhases" false) (mem "runsTests" false))))
(DUse false (UseGroup ("tools" "test_trees") ((mem "EngineRows" true) (mem "MultiRequest" true) (mem "ProgramTrees" false) (mem "StdlibTrees" true) (mem "TestPrelude" false) (mem "heldByGroup" false) (mem "holdTestPrelude" false) (mem "phaseTrees" false) (mem "prepareMulti" false) (mem "singleExamplesResolved" false) (mem "singleFileGate" false) (mem "singlePhaseTrees" false) (mem "testPrelude" false) (mem "treeUseOf" false) (mem "unreadTrees" false))))
(DUse false (UseGroup ("tools" "test_walk") ((mem "walkAckEnv" false) (mem "walkAckLine" false))))
(DUse false (UseGroup ("tools" "test_worker") ((mem "evalWorkerFor" false) (mem "interpretedDoctests" false))))
(DTypeSig true "runTest" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool")))))))))
(DFunDef false "runTest" ((PVar "options") (PVar "report") (PVar "runtimeP") (PVar "coreP") (PVar "target") (PVar "roots")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "besideRuntime") (EVar "runtimeP")) (EVar "coreP"))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "error: `core.mdk` must be the one beside `runtime.mdk`, got `")) (EApp (EVar "$core.display") (EVar "coreP"))) (ELit (LString "`"))))) (DoExpr (EVar "False"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "prepareTarget") (EFieldAccess (EVar "options") "engines")) (EApp (EVar "dirOf") (EVar "runtimeP"))) (EVar "target")) (arm (PCon "Err" (PVar "failure")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EVar "renderTestReportError") (EVar "failure")))) (DoExpr (EVar "False")))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "runTestUnderProfile") (EVar "options")) (EVar "report")) (EVar "runtimeP")) (EVar "target")) (EVar "roots")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "prepareTarget" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "Unit")))))))
(DFunDef false "prepareTarget" ((PVar "engines") (PVar "stdlibDir") (PVar "target")) (EBlock (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoExpr (EMatch (EApp (EApp (EMethodRef "orElse") (EApp (EVar "namelessFault") (EVar "target"))) (EApp (EApp (EVar "packageFaultsOf") (EVar "target")) (EVar "roots"))) (arm (PCon "Some" (PVar "le")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "loadFailure") (EVar "stdlibDir")) (EVar "target")) (EVar "le")))) (arm (PCon "None") () (EMatch (EApp (EVar "enginesReady") (EVar "engines")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EApp (EVar "TestSetupError") (EApp (EApp (EVar "engineNotReady") (EVar "target")) (EVar "m"))))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the package graph judged the manifest above"))) (EApp (EApp (EVar "carryManifestProfile") (EVar "stdlibDir")) (EVar "target")))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))))))))
(DTypeSig false "besideRuntime" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "besideRuntime" ((PVar "runtimeP") (PVar "coreP")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "baseOf") (EVar "coreP")) (ELit (LString "core.mdk"))) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EVar "coreP"))) (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EVar "runtimeP"))))))
(DTypeSig false "runTestUnderProfile" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool"))))))))
(DFunDef false "runTestUnderProfile" ((PVar "options") (PVar "report") (PVar "runtimeP") (PVar "path") (PVar "roots")) (EMatch (EApp (EVar "readPreludeSources") (EApp (EVar "dirOf") (EVar "runtimeP"))) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "e"))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PVar "inputs")) () (EMatch (EApp (EApp (EVar "readKeptTarget") (ELit (LString "test"))) (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "e"))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PVar "source")) () (EMatch (EApp (EVar "parseTargetResult") (EVar "source")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EApp (EApp (EApp (EVar "entryParseErrorText") (EApp (EVar "dirOf") (EVar "runtimeP"))) (EVar "source")) (EVar "path")) (EVar "roots")) (EVar "e")))) (DoExpr (EVar "False")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "target") (EApp (EApp (EApp (EVar "targetUnder") (EVar "roots")) (EVar "path")) (EVar "source"))) (DoExpr (EMatch (EApp (EVar "loadTargetPins") (EVar "target")) (arm (PCon "Err" (PVar "err")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "err"))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PVar "pins")) () (EBlock (DoExpr (EApp (EApp (EVar "holdTestPrelude") (EVar "True")) (EVar "inputs"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "driveAll") (EVar "options")) (EVar "report")) (EApp (EVar "testPrelude") (EVar "inputs"))) (EVar "target")) (EVar "pins")))))))))))))))
(DTypeSig false "driveAll" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyEffect ("IO") None (TyCon "Bool"))))))))
(DFunDef false "driveAll" ((PVar "options") (PVar "report") (PVar "prelude") (PVar "target") (PVar "pins")) (EIf (EApp (EVar "hasUseDecls") (EFieldAccess (EVar "target") "decls")) (EApp (EApp (EApp (EApp (EApp (EVar "driveMulti") (EVar "options")) (EVar "report")) (EVar "prelude")) (EVar "target")) (EVar "pins")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "singleFileGate") (EVar "prelude")) (EVar "target")) (arm (PCon "Err" (PVar "err")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "gateRefusal") (EVar "target")) (EVar "err")))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PVar "held")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "driveSingle") (EVar "options")) (EVar "report")) (EVar "prelude")) (EVar "target")) (EVar "held")) (EVar "pins")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "driveMulti" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyEffect ("IO") None (TyCon "Bool"))))))))
(DFunDef false "driveMulti" ((PVar "options") (PVar "report") (PVar "prelude") (PVar "target") (PVar "pins")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EFieldAccess (EVar "target") "path"))) (DoLet false false (PVar "examples") (EApp (EApp (EVar "filterExamplesByName") (EFieldAccess (EVar "options") "filter")) (EApp (EVar "targetExamples") (EFieldAccess (EVar "target") "source")))) (DoLet false false (PVar "held") (EApp (EApp (EVar "heldByGroup") (EVar "options")) (EVar "target"))) (DoLet false false (PVar "gated") (EApp (EVar "prepareMulti") (ERecordCreate "MultiRequest" ((fa "prelude" (EVar "prelude")) (fa "target" (EVar "target")) (fa "treeUse" (EApp (EApp (EVar "treeUseOf") (EFieldAccess (EVar "options") "engines")) (EVar "target"))) (fa "examples" (EVar "examples")) (fa "stdlibTrees" (EVar "FromShippedFiles")) (fa "held" (EVar "held")))))) (DoExpr (EMatch (EVar "gated") (arm (PCon "Err" (PVar "err")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "gateRefusal") (EVar "target")) (EVar "err")))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PTuple (PVar "prepared") (PVar "judged"))) () (EIf (EApp (EApp (EVar "filterMatchedNothing") (EFieldAccess (EVar "options") "filter")) (EVar "target")) (EBlock (DoExpr (EApp (EVar "filterMatchedNothingNotice") (EFieldAccess (EVar "target") "path"))) (DoExpr (EVar "False"))) (EBlock (DoLet false false (PVar "trees") (EApp (EApp (EApp (EVar "phaseTrees") (EFieldAccess (EVar "options") "engines")) (EVar "target")) (EVar "prepared"))) (DoLet false false (PVar "merged") (EApp (EApp (EApp (EApp (EApp (EVar "multiNativeRuns") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "judged"))) (DoExpr (EApp (EVar "armAbortReport") (EFieldAccess (EVar "options") "engines"))) (DoLet false false (PVar "interpreted") (EApp (EApp (EApp (EVar "interpretedDoctests") (EVar "options")) (EVar "prelude")) (EVar "target"))) (DoLet false false (PTuple (PVar "doctestsOk") (PVar "doctests")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runDoctests") (EVar "options")) (EVar "report")) (EVar "target")) (EVar "interpreted")) (EVar "merged")) (EVar "judged"))) (DoLet false false (PTuple (PVar "laterOk") (PVar "later")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runLaterPhases") (EVar "options")) (EVar "report")) (EVar "prelude")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "merged"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "closeReport") (EVar "options")) (EVar "target")) (EBinOp "&&" (EVar "doctestsOk") (EVar "laterOk"))) (EBinOp "::" (EVar "doctests") (EVar "later")))))))))))
(DTypeSig false "driveSingle" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "Option") (TyCon "ProgramTrees")) (TyFun (TyCon "TargetPins") (TyEffect ("IO") None (TyCon "Bool")))))))))
(DFunDef false "driveSingle" ((PVar "options") (PVar "report") (PVar "prelude") (PVar "target") (PVar "held") (PVar "pins")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EFieldAccess (EVar "target") "path"))) (DoLet false false (PVar "examples") (EApp (EApp (EVar "filterExamplesByName") (EFieldAccess (EVar "options") "filter")) (EApp (EVar "targetExamples") (EFieldAccess (EVar "target") "source")))) (DoExpr (EIf (EApp (EApp (EVar "filterMatchedNothing") (EFieldAccess (EVar "options") "filter")) (EVar "target")) (EBlock (DoExpr (EApp (EVar "filterMatchedNothingNotice") (EFieldAccess (EVar "target") "path"))) (DoExpr (EVar "False"))) (EBlock (DoLet false false (PTuple (PVar "batch") PWild) (EApp (EApp (EApp (EVar "singleExamplesResolved") (EVar "prelude")) (EVar "target")) (EVar "examples"))) (DoLet false false (PVar "elaborate") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "singlePhaseTrees") (EFieldAccess (EVar "options") "engines")) (EVar "prelude")) (EVar "target")) (EVar "held")))) (DoLet false false (PTuple (PVar "early") (PVar "merged")) (EApp (EApp (EApp (EApp (EApp (EVar "singleNativeRuns") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "elaborate")) (EVar "batch"))) (DoExpr (EApp (EVar "armAbortReport") (EFieldAccess (EVar "options") "engines"))) (DoLet false false (PVar "interpreted") (EApp (EApp (EApp (EVar "interpretedDoctests") (EVar "options")) (EVar "prelude")) (EVar "target"))) (DoLet false false (PTuple (PVar "doctestsOk") (PVar "doctests")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runDoctests") (EVar "options")) (EVar "report")) (EVar "target")) (EVar "interpreted")) (EVar "merged")) (EVar "batch"))) (DoLet false false (PTuple (PVar "laterOk") (PVar "later")) (EIf (EApp (EApp (EVar "runsLaterPhases") (EVar "options")) (EVar "target")) (EBlock (DoLet false false (PVar "trees") (EMatch (EVar "early") (arm (PCon "Some" (PVar "elaborated")) () (EVar "elaborated")) (arm (PCon "None") () (EApp (EVar "elaborate") (ELit LUnit))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runLaterPhases") (EVar "options")) (EVar "report")) (EVar "prelude")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "merged")))) (ETuple (EVar "True") (EListLit)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "closeReport") (EVar "options")) (EVar "target")) (EBinOp "&&" (EVar "doctestsOk") (EVar "laterOk"))) (EBinOp "::" (EVar "doctests") (EVar "later")))))))))
(DTypeSig false "runLaterPhases" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "Tally"))))))))))))
(DFunDef false "runLaterPhases" ((PVar "options") (PVar "report") (PVar "prelude") (PVar "target") (PVar "pins") (PVar "trees") (PVar "merged")) (EBlock (DoLet false false (PVar "worker") (EApp (EApp (EApp (EApp (EApp (EVar "evalWorkerFor") (EVar "options")) (EVar "prelude")) (EVar "target")) (EVar "pins")) (EVar "trees"))) (DoLet false false (PVar "rows") (EHeadAnnot (EApp (EVar "$core.fromEntries") (EListLit (EVar "merged") (EVar "worker"))) (TyApp (TyCon "EngineRows") (TyVar "_a")))) (DoLet false false (PTuple (PVar "propsOk") (PVar "props")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPropsPinned") (EVar "options")) (EVar "report")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "rows"))) (DoLet false false (PTuple (PVar "testsOk") (PVar "tests")) (EApp (EApp (EApp (EApp (EApp (EVar "runTestDeclsPinned") (EVar "options")) (EVar "report")) (EVar "target")) (EVar "pins")) (EVar "rows"))) (DoExpr (ETuple (EBinOp "&&" (EVar "propsOk") (EVar "testsOk")) (EListLit (EVar "props") (EVar "tests"))))))
(DTypeSig false "laterPhaseRows" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "GradedProp")) (TyApp (TyCon "List") (TyCon "GradedTest")))))))))))
(DFunDef false "laterPhaseRows" ((PVar "options") (PVar "prelude") (PVar "target") (PVar "pins") (PVar "trees") (PVar "merged")) (EBlock (DoLet false false (PVar "worker") (EApp (EApp (EApp (EApp (EApp (EVar "evalWorkerFor") (EVar "options")) (EVar "prelude")) (EVar "target")) (EVar "pins")) (EVar "trees"))) (DoLet false false (PVar "rows") (EHeadAnnot (EApp (EVar "$core.fromEntries") (EListLit (EVar "merged") (EVar "worker"))) (TyApp (TyCon "EngineRows") (TyVar "_a")))) (DoLet false false (PVar "props") (EApp (EApp (EApp (EApp (EApp (EVar "propsReportPinned") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "rows"))) (DoLet false false (PVar "tests") (EApp (EApp (EApp (EApp (EVar "testDeclsReportPinned") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "rows"))) (DoExpr (ETuple (EApp (EApp (EVar "gradeProps") (EVar "pins")) (EVar "props")) (EApp (EApp (EVar "gradeTests") (EVar "pins")) (EApp (EVar "testRowsForPins") (EVar "tests")))))))
(DTypeSig false "closeReport" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Tally")) (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "closeReport" ((PVar "options") (PVar "target") (PVar "ok") (PVar "tallies")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "printTotalLine") (EFieldAccess (EVar "options") "engines")) (EFieldAccess (EVar "target") "path")) (EVar "tallies"))) (DoLet false false (PVar "tested") (EApp (EVar "seedHintUnless") (EVar "ok"))) (DoExpr (EMatch (EApp (EApp (EVar "notRunLines") (EFieldAccess (EVar "options") "filter")) (EVar "target")) (arm (PList) () (EVar "tested")) (arm (PVar "missed") () (EBlock (DoExpr (EApp (EVar "putStrLn") (EApp (EApp (EVar "notRunClosing") (EFieldAccess (EVar "target") "path")) (EApp (EVar "listLen") (EVar "missed"))))) (DoExpr (EVar "False"))))))))
(DTypeSig false "mergingEngine" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "DoctestBatch") (TyApp (TyCon "Option") (TyCon "Engine")))))))
(DFunDef false "mergingEngine" ((PVar "options") (PVar "target") (PVar "pins") (PVar "batch")) (EMatch (EFieldAccess (EVar "options") "engines") (arm (PList (PVar "engine")) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "probeBackendOf") (EVar "engine"))) (EBinOp "/=" (EFieldAccess (EVar "target") "moduleId") (EVar "preludeModuleId"))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EApp (EVar "isNone") (EApp (EVar "exampleExpected") (EVar "e"))))) (EFieldAccess (EVar "batch") "examples")))) (EBinOp ">=" (EApp (EApp (EApp (EApp (EApp (EVar "nativeProbeCount") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine")) (EVar "batch")) (ELit (LInt 2)))))) (EApp (EVar "Some") (EVar "engine"))) (arm PWild () (EVar "None"))))
(DTypeSig false "nativeProbeCount" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "Engine") (TyFun (TyCon "DoctestBatch") (TyCon "Int")))))))
(DFunDef false "nativeProbeCount" ((PVar "options") (PVar "target") (PVar "pins") (PVar "engine") (PVar "batch")) (EBlock (DoLet false false (PVar "doctests") (EIf (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "batch") "examples")) (ELit (LInt 1)) (ELit (LInt 0)))) (DoLet false false (PVar "tests") (EMatch (EApp (EApp (EApp (EApp (EVar "nativeTestArmsOf") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine")) (arm (PCon "Some" (PTuple PWild (PVar "pinned"))) () (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "listLen") (EVar "pinned")))) (arm (PCon "None") () (ELit (LInt 0))))) (DoLet false false (PVar "props") (EIf (EApp (EVar "hasProps") (EFieldAccess (EVar "target") "decls")) (ELit (LInt 1)) (ELit (LInt 0)))) (DoExpr (EBinOp "+" (EBinOp "+" (EVar "doctests") (EVar "tests")) (EVar "props")))))
(DTypeSig false "multiNativeRuns" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "NativeArmResults")))))))))
(DFunDef false "multiNativeRuns" ((PVar "options") (PVar "target") (PVar "pins") (PVar "trees") (PVar "batch")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeRunsFor") (EApp (EApp (EApp (EApp (EVar "mergingEngine") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "batch"))) (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "batch")))
(DTypeSig false "singleNativeRuns" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")))) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees"))) (TyApp (TyCon "Option") (TyCon "NativeArmResults"))))))))))
(DFunDef false "singleNativeRuns" ((PVar "options") (PVar "target") (PVar "pins") (PVar "trees") (PVar "batch")) (EBlock (DoLet false false (PVar "merging") (EApp (EApp (EApp (EApp (EVar "mergingEngine") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "batch"))) (DoLet false false (PVar "early") (EIf (EBinOp "&&" (EApp (EVar "isSome") (EVar "merging")) (EApp (EApp (EVar "runsLaterPhases") (EVar "options")) (EVar "target"))) (EApp (EVar "Some") (EApp (EVar "trees") (ELit LUnit))) (EVar "None"))) (DoLet false false (PVar "merged") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeRunsFor") (EVar "merging")) (EVar "options")) (EVar "target")) (EVar "pins")) (EApp (EApp (EVar "optionOr") (EVar "unreadTrees")) (EVar "early"))) (EVar "batch"))) (DoExpr (ETuple (EVar "early") (EVar "merged")))))
(DTypeSig false "nativeRunsFor" (TyFun (TyApp (TyCon "Option") (TyCon "Engine")) (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "NativeArmResults"))))))))))
(DFunDef false "nativeRunsFor" ((PVar "merging") (PVar "options") (PVar "target") (PVar "pins") (PVar "trees") (PVar "batch")) (EApp (EApp (EVar "$core.andThen") (EVar "merging")) (ELam ((PVar "engine")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "probeBackendOf") (EVar "engine"))) (ELam ((PVar "backend")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runMergedNativeArms") (EVar "backend")) (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "target") "source")) (EIf (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "batch") "examples")) (EApp (EVar "Some") (EVar "batch")) (EVar "None"))) (EApp (EApp (EApp (EApp (EVar "nativeTestArmsOf") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine"))) (EApp (EApp (EApp (EApp (EApp (EVar "nativePropPhase") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine")) (EVar "trees")))))))))
(DTypeSig false "runDoctests" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "TestTarget") (TyFun (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyCon "RunResult"))) (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally"))))))))))
(DFunDef false "runDoctests" ((PVar "options") (PVar "report") (PVar "target") (PVar "interpreted") (PVar "merged") (PVar "batch")) (EBlock (DoExpr (EMatch (EVar "report") (arm (PCon "EveryRow") () (EApp (EVar "putStrLn") (EBinOp "++" (ELit (LString "running doctests in ")) (EFieldAccess (EVar "target") "path")))) (arm (PCon "OmitPlainPasses") () (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "printNotRun") (EFieldAccess (EVar "target") "path")) (EApp (EApp (EVar "notRunLines") (EFieldAccess (EVar "options") "filter")) (EVar "target")))) (DoExpr (EMatch (EFieldAccess (EVar "batch") "examples") (arm (PList) () (EBlock (DoExpr (EMatch (EVar "report") (arm (PCon "EveryRow") () (EApp (EVar "putStrLn") (ELit (LString "  (no doctests found)")))) (arm (PCon "OmitPlainPasses") () (ELit LUnit)))) (DoExpr (ETuple (EVar "True") (EVar "noTally"))))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "runEngines") (EFieldAccess (EVar "options") "engines")) (EVar "report")) (EFieldAccess (EVar "target") "path")) (ELam ((PVar "engine")) (EApp (EApp (EApp (EApp (EApp (EVar "runChosenOn") (EVar "engine")) (EVar "target")) (EVar "interpreted")) (EVar "merged")) (EVar "batch")))))))))
(DTypeSig false "runEngines" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Engine") (TyEffect ("IO") None (TyCon "RunResult"))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally"))))))))
(DFunDef false "runEngines" ((PList (PVar "engine")) (PVar "report") (PVar "path") (PVar "run")) (EApp (EApp (EApp (EVar "reportDoctests") (EVar "report")) (EVar "path")) (EApp (EVar "run") (EVar "engine"))))
(DFunDef false "runEngines" ((PVar "engines") (PVar "report") (PVar "path") (PVar "run")) (EApp (EApp (EApp (EApp (EVar "runEnginesTagged") (EVar "engines")) (EVar "report")) (EVar "path")) (EVar "run")))
(DTypeSig false "runEnginesTagged" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Engine") (TyEffect ("IO") None (TyCon "RunResult"))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally"))))))))
(DFunDef false "runEnginesTagged" ((PVar "engines") (PVar "report") (PVar "path") (PVar "run")) (ELetGroup ((lgb "go" (clause ((PList)) (ETuple (EVar "True") (EVar "noTally"))) (clause ((PCons (PVar "engine") (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "putStrLn") (ELit (LString "")))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "-- ")) (EApp (EVar "$core.display") (EApp (EVar "engineName") (EVar "engine")))) (ELit (LString " --"))))) (DoLet false false (PTuple (PVar "ok") (PVar "tally")) (EApp (EApp (EApp (EVar "reportDoctests") (EVar "report")) (EVar "path")) (EApp (EVar "run") (EVar "engine")))) (DoLet false false (PTuple (PVar "restOk") (PVar "restTally")) (EApp (EVar "go") (EVar "rest"))) (DoExpr (ETuple (EBinOp "&&" (EVar "ok") (EVar "restOk")) (EApp (EApp (EVar "tallyAdd") (EVar "tally")) (EVar "restTally")))))))) (EApp (EVar "go") (EVar "engines"))))
(DTypeSig false "runPropsPinned" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "EngineRows") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally"))))))))))
(DFunDef false "runPropsPinned" ((PVar "options") (PVar "report") (PVar "target") (PVar "pins") (PVar "trees") (PVar "rows")) (EIf (EApp (EVar "not") (EApp (EVar "hasProps") (EFieldAccess (EVar "target") "decls"))) (ETuple (EVar "True") (EVar "noTally")) (EIf (EVar "otherwise") (EMatch (EVar "trees") (arm (PCon "Err" (PVar "err")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "err"))) (DoExpr (ETuple (EVar "False") (EVar "noTally"))))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "graded") (EApp (EApp (EVar "gradeProps") (EVar "pins")) (EApp (EApp (EApp (EApp (EApp (EVar "propsReportPinned") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "rows")))) (DoLet false false (PVar "ok") (EApp (EApp (EVar "printGradedPropRows") (EVar "None")) (EApp (EApp (EVar "quietPropRows") (EVar "report")) (EVar "graded")))) (DoExpr (EApp (EApp (EVar "printPropSummary") (EFieldAccess (EVar "target") "path")) (EVar "graded"))) (DoExpr (ETuple (EVar "ok") (ERecordCreate "Tally" ((fa "tallyPassed" (EApp (EVar "cliCountPassedGradedProps") (EVar "graded"))) (fa "tallyFailed" (EApp (EVar "cliCountFailedGradedProps") (EVar "graded"))) (fa "tallyErrors" (ELit (LInt 0))) (fa "tallyKnownRed" (EApp (EVar "knownRedCountProps") (EVar "graded")))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "runTestDeclsPinned" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "EngineRows") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally")))))))))
(DFunDef false "runTestDeclsPinned" ((PVar "options") (PVar "report") (PVar "target") (PVar "pins") (PVar "rows")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "runsTests") (EVar "options")) (EVar "target"))) (ETuple (EVar "True") (EVar "noTally")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "graded") (EApp (EApp (EVar "gradeTests") (EVar "pins")) (EApp (EVar "testRowsForPins") (EApp (EApp (EApp (EApp (EVar "testDeclsReportPinned") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "rows"))))) (DoLet false false (PVar "ok") (EApp (EApp (EApp (EApp (EVar "printGradedTestRows") (EFieldAccess (EVar "options") "engines")) (EVar "report")) (EFieldAccess (EVar "target") "path")) (EVar "graded"))) (DoExpr (ETuple (EVar "ok") (ERecordCreate "Tally" ((fa "tallyPassed" (EApp (EVar "cliCountPassedGradedTests") (EVar "graded"))) (fa "tallyFailed" (EApp (EVar "cliCountFailedGradedTests") (EVar "graded"))) (fa "tallyErrors" (EApp (EVar "snd") (EApp (EVar "gradedTestHumanFailureCounts") (EVar "graded")))) (fa "tallyKnownRed" (EApp (EVar "knownRedCountTests") (EVar "graded")))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "runTestGradedReport" (TyFun (TyCon "TestOptions") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")))))))
(DFunDef false "runTestGradedReport" ((PVar "options") (PVar "inputs") (PVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "prepareTarget") (EFieldAccess (EVar "options") "engines")) (EFieldAccess (EVar "inputs") "pnStdlibDir")) (EFieldAccess (EVar "target") "path"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "TestSetupError")) (EApp (EVar "loadTargetPins") (EVar "target")))) (ELam ((PVar "pins")) (EApp (EApp (EApp (EApp (EVar "reportPinned") (EVar "options")) (EVar "inputs")) (EVar "target")) (EVar "pins")))))))
(DTypeSig false "reportPinned" (TyFun (TyCon "TestOptions") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport"))))))))
(DFunDef false "reportPinned" ((PVar "options") (PVar "inputs") (PVar "target") (PVar "pins")) (EBlock (DoLet false false (PVar "prelude") (EApp (EVar "testPrelude") (EVar "inputs"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EFieldAccess (EVar "target") "path"))) (DoExpr (EIf (EApp (EVar "hasUseDecls") (EFieldAccess (EVar "target") "decls")) (EApp (EApp (EApp (EApp (EVar "reportMulti") (EVar "options")) (EVar "prelude")) (EVar "target")) (EVar "pins")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "held")) (EApp (EApp (EApp (EApp (EApp (EVar "reportSingle") (EVar "options")) (EVar "prelude")) (EVar "target")) (EVar "held")) (EVar "pins")))) (EApp (EApp (EVar "singleFileGate") (EVar "prelude")) (EVar "target")))))))
(DTypeSig false "reportMulti" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport"))))))))
(DFunDef false "reportMulti" ((PVar "options") (PVar "prelude") (PVar "target") (PVar "pins")) (EBlock (DoLet false false (PVar "examples") (EApp (EApp (EVar "filterExamplesByName") (EFieldAccess (EVar "options") "filter")) (EApp (EVar "targetExamples") (EFieldAccess (EVar "target") "source")))) (DoLet false false (PVar "gated") (EApp (EVar "prepareMulti") (ERecordCreate "MultiRequest" ((fa "prelude" (EVar "prelude")) (fa "target" (EVar "target")) (fa "treeUse" (EApp (EApp (EVar "treeUseOf") (EFieldAccess (EVar "options") "engines")) (EVar "target"))) (fa "examples" (EVar "examples")) (fa "stdlibTrees" (EVar "FromSource")) (fa "held" (EVar "False")))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "prepared") (PVar "judged"))) (EBlock (DoLet false false (PVar "trees") (EApp (EApp (EApp (EVar "phaseTrees") (EFieldAccess (EVar "options") "engines")) (EVar "target")) (EVar "prepared"))) (DoLet false false (PVar "merged") (EApp (EApp (EApp (EApp (EApp (EVar "multiNativeRuns") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "judged"))) (DoExpr (EApp (EVar "armAbortReport") (EFieldAccess (EVar "options") "engines"))) (DoLet false false (PVar "doctests") (EApp (EApp (EApp (EApp (EApp (EVar "doctestReport") (EVar "options")) (EVar "target")) (EApp (EApp (EApp (EVar "interpretedDoctests") (EVar "options")) (EVar "prelude")) (EVar "target"))) (EVar "merged")) (EVar "judged"))) (DoLet false false (PTuple (PVar "props") (PVar "tests")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "laterPhaseRows") (EVar "options")) (EVar "prelude")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "merged"))) (DoExpr (ERecordCreate "GradedReport" ((fa "doctests" (EVar "doctests")) (fa "props" (EVar "props")) (fa "propLines" (EApp (EApp (EVar "reportedPropLines") (EVar "target")) (EVar "props"))) (fa "tests" (EVar "tests")) (fa "notRun" (EApp (EApp (EVar "notRunLines") (EFieldAccess (EVar "options") "filter")) (EVar "target"))))))))) (EVar "gated")))))
(DTypeSig false "reportSingle" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "Option") (TyCon "ProgramTrees")) (TyFun (TyCon "TargetPins") (TyEffect ("IO") None (TyCon "GradedReport"))))))))
(DFunDef false "reportSingle" ((PVar "options") (PVar "prelude") (PVar "target") (PVar "held") (PVar "pins")) (EBlock (DoLet false false (PVar "examples") (EApp (EApp (EVar "filterExamplesByName") (EFieldAccess (EVar "options") "filter")) (EApp (EVar "targetExamples") (EFieldAccess (EVar "target") "source")))) (DoLet false false (PTuple (PVar "batch") PWild) (EApp (EApp (EApp (EVar "singleExamplesResolved") (EVar "prelude")) (EVar "target")) (EVar "examples"))) (DoLet false false (PVar "elaborate") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "singlePhaseTrees") (EFieldAccess (EVar "options") "engines")) (EVar "prelude")) (EVar "target")) (EVar "held")))) (DoLet false false (PTuple (PVar "early") (PVar "merged")) (EApp (EApp (EApp (EApp (EApp (EVar "singleNativeRuns") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "elaborate")) (EVar "batch"))) (DoExpr (EApp (EVar "armAbortReport") (EFieldAccess (EVar "options") "engines"))) (DoLet false false (PVar "doctests") (EApp (EApp (EApp (EApp (EApp (EVar "doctestReport") (EVar "options")) (EVar "target")) (EApp (EApp (EApp (EVar "interpretedDoctests") (EVar "options")) (EVar "prelude")) (EVar "target"))) (EVar "merged")) (EVar "batch"))) (DoLet false false (PTuple (PVar "props") (PVar "tests")) (EIf (EApp (EApp (EVar "runsLaterPhases") (EVar "options")) (EVar "target")) (EBlock (DoLet false false (PVar "trees") (EMatch (EVar "early") (arm (PCon "Some" (PVar "elaborated")) () (EVar "elaborated")) (arm (PCon "None") () (EApp (EVar "elaborate") (ELit LUnit))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "laterPhaseRows") (EVar "options")) (EVar "prelude")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "merged")))) (ETuple (EListLit) (EListLit)))) (DoExpr (ERecordCreate "GradedReport" ((fa "doctests" (EVar "doctests")) (fa "props" (EVar "props")) (fa "propLines" (EApp (EApp (EVar "reportedPropLines") (EVar "target")) (EVar "props"))) (fa "tests" (EVar "tests")) (fa "notRun" (EApp (EApp (EVar "notRunLines") (EFieldAccess (EVar "options") "filter")) (EVar "target"))))))))
(DTypeSig false "reportedPropLines" (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "reportedPropLines" (PWild (PList)) (EListLit))
(DFunDef false "reportedPropLines" ((PVar "target") PWild) (EApp (EVar "targetPropLines") (EFieldAccess (EVar "target") "source")))
(DTypeSig true "runTestOne" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "runTestOne" ((PVar "options") (PVar "report") (PVar "target")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "rtPath") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib/runtime.mdk")))) (DoLet false false (PVar "corePath") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib/core.mdk")))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "ok") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runTest") (EVar "options")) (EVar "report")) (EVar "rtPath")) (EVar "corePath")) (EVar "target")) (EVar "roots"))) (DoExpr (EIf (EApp (EVar "not") (EVar "ok")) (EApp (EVar "stageExit") (ELit (LInt 1))) (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (EVar "walkAckEnv")) (ELit (LString ""))) (EVar "target")) (EApp (EVar "putStrLn") (EApp (EVar "walkAckLine") (EVar "target"))) (ELit LUnit))))))
