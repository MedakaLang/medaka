# META
source_lines=727
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/test_worker.mdk — the interpreter child of `medaka test`: the
-- parent that starts it, supervises it and attributes its aborts, and the child's
-- own body (`runEvalWorker`).
--
-- A panic is not catchable in Medaka, so every property, `test "…"` body and
-- doctest example the interpreter evaluates runs in this child.  `tools/eval_props.mdk` owns the
-- transcript between the two.

import frontend.ast.{Decl}
import tools.target_parse.{
  TestTarget, parsedTarget, parseTargetResult, targetExamples
}
import driver.source_read.{readSource}
import driver.install_root.{installedRoot}
import driver.prelude_sources.{readPreludeSources}
import driver.interface_files.{PreludeInputs}
import eval.eval.{evalModulesRootEvalEnvFacts}
import eval.value.{Value, EvalEnv}
import eval.abort.{currentEvalFile}
import eval.output.{readOutput, resetOutput}
import eval.random_externs.{seedRunRng}
import eval.externs.{testCapableExterns}
import tools.doctest.{
  ExResult(..), TestRow(..), withPrinted, Engine(..), DoctestBatch, Example,
  RunResult, exampleLabel, exampleLine, hasUseDecls, judgeExample, runResultOf
}
import tools.test_doctests.{
  DoctestTrees(..), ExampleEnv, exampleEnv, renderOneExample
}
import tools.prop_plan.{PlanEnv, PlanError, customPlansReachable}
import tools.prop_runner.{
  streamPreparedPropRequests, PreparedPropRequest, PropHelper, PropResult(..),
  PropStatus(..), PropFailureKind(..), PropRequest(..)
}
import tools.eval_props.{
  EvalWorkerRequest(..), EvalWorkerRows(..), emitEvalPropPrepared,
  emitEvalPropRow, emitEvalTestRow, emitEvalPropRows, emitEvalPropEnd,
  decodeEvalPropRows, decodeEvalPropPrefix, startEvalPropWorker,
  takeEvalPropBootstrap
}
import tools.probe_transcript.{abortLine, testSeedRef, timedOutText}
import tools.probe_watch.{WatchFrom(..), runWatched}
import tools.test_pins.{TargetPins}
import tools.test_runner.{NamedTest(..), runOneTestEnv, uncapableExternsEnv}
import support.util.{isNonEmptyL, joinNl, splitNl}
import support.path.{dirOf, joinPath}
import support.stage_count.{forwardStageLines, stageExit}
import json.{Json(..), asString, parse as parseJson, render}
import args.{Args(..)}
import driver.cli_diagnostics.{dieMsg}
import list.{drop, indexed, zipWith}
import string.{splitOnce, startsWith, trimAscii}
import tools.test_decls.{rootTestsOf, uncapableExternsMsg}
import tools.test_gate.{TestReportError, gateRefusal}
import tools.test_options.{PhaseScope(..), TestOptions, hasInterpEngine}
import tools.test_props.{
  HelperValidation, helperProtocolResult, planProps, preparedPlanError,
  preparedPlans, preparedResults, rejectUnbridged, validateHelperPlans
}
import tools.test_selection.{filterExamplesByName, propRequestsFor}
import tools.test_trees.{
  MultiRequest(..), ProgramTrees, StdlibTrees(..), TestPrelude, TreeUse(..),
  holdTestPrelude, prepareMulti, prepareSingle, singleExamplesResolved,
  testPrelude
}
import int as Int

-- The worker's rows for a file under [engines], or none when no interpreter
-- engine runs, the trees are unavailable, or nothing was selected.
export
evalWorkerFor : TestOptions ->
  TestPrelude ->
  TestTarget ->
  TargetPins ->
  Result String ProgramTrees ->
  <IO> EvalWorkerRows
evalWorkerFor _ _ _ _ (Err _) = EvalWorkerRows [] []
evalWorkerFor options prelude target pins (Ok trees)
  | not (hasInterpEngine options.engines) = EvalWorkerRows [] []
  | otherwise =
    let stdlibDir = prelude.inputs.pnStdlibDir
    let props = propRequestsFor options target pins EngInterp
    let tests = match options.phases
      PropsAndTests => rootTestsOf options.filter target trees.modules
      PropsOnly => []
    superviseEvalWorker
      (propWorkerCli stdlibDir)
      (dirOf stdlibDir)
      target.path
      options.filter
      (evalWorkerRequests props tests)

-- The interpreter's results for the examples of [batch], from a child of their
-- own: their trees hold the examples' bindings, which the other phases' do not.
export
interpretedDoctests : TestOptions ->
  TestPrelude ->
  TestTarget ->
  DoctestBatch ->
  <IO> RunResult
interpretedDoctests options prelude target batch =
  let stdlibDir = prelude.inputs.pnStdlibDir
  let requests =
    map
      ((index, ex) =>
        EvalExampleRequest index (exampleLabel ex) (exampleLine ex))
      (indexed batch.examples)
  let (EvalWorkerRows _ rows) =
    superviseEvalWorker
      (propWorkerCli stdlibDir)
      (dirOf stdlibDir)
      target.path
      options.filter
      requests
  runResultOf (zipWith (ex row => (ex, row.result)) batch.examples rows)

-- The evaluator child runs every selected law and `test` of a file in one
-- process, so refs and memoized globals stay shared between them. A panic
-- aborts the process: the rows it finished stand, the first request without one
-- takes the abort detail, and the rest run in a fresh child with a fresh root
-- environment. The worker is the binary the user ran when this process is the
-- `medaka test` CLI (the one caller that adopts a run seed, `initTestSeed`), so
-- its verdicts are that binary's own. A frozen test entry that calls this
-- shared library is not the CLI: its worker is the CLI beside the caller's
-- stdlib root. Either way the worker reads that same stdlib root, which
-- `superviseEvalWorker` hands it as MEDAKA_ROOT; the environment never names
-- the worker.
propWorkerCli : String -> <IO> String
propWorkerCli stdlibDir = match !testSeedRef
  Some _ => executablePath ()
  None => joinPath (dirOf stdlibDir) "medaka"

appendWorkerRows : EvalWorkerRows -> EvalWorkerRows -> EvalWorkerRows
appendWorkerRows (EvalWorkerRows props tests) (EvalWorkerRows moreProps moreTests) =
  EvalWorkerRows (props ++ moreProps) (tests ++ moreTests)

-- The properties first, then each test by its position among [tests].
evalWorkerRequests : List PropRequest ->
  List NamedTest ->
  List EvalWorkerRequest
evalWorkerRequests props tests =
  map EvalPropRequest props
    ++ map
      (indexedTest => match indexedTest
        (index, t) => EvalTestRequest index t.name t.line)
      (indexed tests)

-- [root] is the parent's install root: the worker reads its stdlib from there,
-- whichever binary [medaka] is. When a child's requests hold a `test` or an
-- example, what the worker wrote to stderr reaches this process's stderr, so a
-- body's own stderr output is not lost and the panic that killed the worker is on
-- that stream too; an example's row says what that panic was, so its line is left
-- out. A properties-only worker stays quiet, as the property child always was.
superviseEvalWorker : String ->
  String ->
  String ->
  Option String ->
  List EvalWorkerRequest ->
  <IO> EvalWorkerRows
superviseEvalWorker medaka root target filterOpt requests0 = run requests0
  where
    run [] = EvalWorkerRows [] []
    run requests =
      let argv =
        ["test", "--eval-worker"] ++ workerPositionals target filterOpt requests
      let words = ["MEDAKA_ROOT=\{root}", medaka] ++ argv
      match runWatched FromFirstMark words
        Err message =>
          workerRuntimeRequestRows
            requests
            "could not start interpreter property worker: \{message}"
            "could not start interpreter test worker: \{message}"
        Ok (code, stdout, workerErr) =>
          let stderr = forwardStageLines workerErr
          let quoted = abortLine (splitNl stderr)
          if any isTestRequest requests then ePutStr stderr
          if any isExampleRequest requests then
            ePutStr
              (joinNl (filter (l => trimAscii l /= quoted) (splitNl stderr)))
          let propDetail =
            workerAbortDetail
              "interpreter property worker batch aborted"
              code
              stderr
          let testDetail =
            if any isExampleRequest requests then
              workerAbortDetail "the interpreter stopped" code stderr
            else
              workerAbortDetail "interpreter test worker aborted" code stderr
          match takeEvalPropBootstrap stdout
            Err message =>
              if code == 0 then
                workerProtocolRows requests message
              else
                workerRuntimeRequestRows requests propDetail testDetail
            Ok (nonce, transcript) =>
              if code == 0 then
                let decoded = decodeEvalPropRows nonce requests transcript
                match decoded
                  Ok rows => rows
                  Err message => workerProtocolRows requests message
              else
                let (decided, later) =
                  attributeEvalAbort
                    requests
                    propDetail
                    testDetail
                    (decodeEvalPropPrefix nonce requests transcript)
                appendWorkerRows decided (run later)

-- [finished] is what the aborted child printed before it died, None when it
-- never prepared. The first request after the finished rows ran when the child
-- died; the ones behind it never started and run again. Returns the rows
-- decided now, and the requests to run again.
attributeEvalAbort : List EvalWorkerRequest ->
  String ->
  String ->
  Option EvalWorkerRows ->
  (EvalWorkerRows, List EvalWorkerRequest)
attributeEvalAbort requests propDetail testDetail None =
  (workerRuntimeRequestRows requests propDetail testDetail, [])
attributeEvalAbort requests propDetail testDetail (Some (finished@(EvalWorkerRows props tests))) =
  match drop (length props + length tests) requests
    [] => (workerRuntimeRequestRows requests propDetail testDetail, [])
    culprit :: later => (
      appendWorkerRows
        finished
        (workerRuntimeRequestRows
          [culprit]
          propDetail
          (if startsWith "timed out: " testDetail then
            testDetail
          else
            "\{testDetail}; the abort happened while this \{requestNoun culprit} was running")),
      later,
    )

-- [summary] says what aborted; the detail quotes the panic's own line from the
-- worker's stderr, and without one the first non-empty line (`abortLine`).  In a
-- checked program the only name the interpreter finds no value for is an extern it
-- does not implement, which a compiled engine may.
workerAbortDetail : String -> Int -> String -> String
workerAbortDetail summary code stderr =
  let quoted = abortLine (splitNl stderr)
  match splitOnce "[E-PANIC]: unbound identifier: " quoted
    Some (_, name) =>
      "the interpreter does not provide the extern `\{name}`, which the run reached; `medaka test --engines native` compiles it"
    None => match timedOutText quoted
      Some text => text
      None =>
        "\{summary} (exit \{intToString code})"
          ++ (if quoted == "" then "" else " — \{quoted}")

requestNoun : EvalWorkerRequest -> String
requestNoun (EvalExampleRequest _ _ _) = "example"
requestNoun _ = "test"

-- The target, the filter, the property count, then each request's fields: the
-- properties as name, seed, cases and the tests and examples as kind, index,
-- name, line, each a JSON string.
workerPositionals : String ->
  Option String ->
  List EvalWorkerRequest ->
  List String
workerPositionals target filterOpt requests =
  target
    :: render (optionOr JNull (map JString filterOpt))
    :: render (JString (intToString (length (workerPropRequests requests))))
    :: workerRequestPositionals requests

workerRequestPositionals : List EvalWorkerRequest -> List String
workerRequestPositionals [] = []
workerRequestPositionals ((EvalPropRequest (PropRequest name seed cases)) :: rest) =
  render (JString name)
    :: render (JString (intToString seed))
    :: render (JString (intToString cases))
    :: workerRequestPositionals rest
workerRequestPositionals ((EvalTestRequest index name line) :: rest) =
  placedPositionals "test" index name line ++ workerRequestPositionals rest
workerRequestPositionals ((EvalExampleRequest index label line) :: rest) =
  placedPositionals "example" index label line ++ workerRequestPositionals rest

placedPositionals : String -> Int -> String -> Int -> List String
placedPositionals kind index name line =
  map
    (field => render (JString field))
    [kind, intToString index, name, intToString line]

workerPropRequests : List EvalWorkerRequest -> List PropRequest
workerPropRequests = filterMap (request => match request
  EvalPropRequest propRequest => Some propRequest
  _ => None)

isTestRequest : EvalWorkerRequest -> Bool
isTestRequest (EvalTestRequest _ _ _) = True
isTestRequest _ = False

isExampleRequest : EvalWorkerRequest -> Bool
isExampleRequest (EvalExampleRequest _ _ _) = True
isExampleRequest _ = False

-- Each requested test or example as an errored row carrying [message].
erroredTestRows : List EvalWorkerRequest -> String -> List TestRow
erroredTestRows requests message =
  filterMap
    (request => match request
      EvalTestRequest _ name line => Some (TestRow name line (Errored message))
      EvalExampleRequest _ label line =>
        Some (TestRow label line (Errored message))
      EvalPropRequest _ => None)
    requests

-- A property worker's runtime-error rows.
workerRuntimeRows : List PropRequest -> String -> List PropResult
workerRuntimeRows [] _ = []
workerRuntimeRows ((PropRequest name seed cases) :: rest) message =
  PropResult
      "eval"
      name
      PropErroredResult
      (Some PropRuntimeError)
      message
      seed
      cases
    :: workerRuntimeRows rest message

-- Every request errored: a property with [propDetail] as a runtime error, a
-- test with [testDetail].
workerRuntimeRequestRows : List EvalWorkerRequest ->
  String ->
  String ->
  EvalWorkerRows
workerRuntimeRequestRows requests propDetail testDetail =
  EvalWorkerRows
    (workerRuntimeRows (workerPropRequests requests) propDetail)
    (erroredTestRows requests testDetail)

-- Every request errored with [message] as a protocol error.
workerProtocolRows : List EvalWorkerRequest -> String -> EvalWorkerRows
workerProtocolRows requests message =
  EvalWorkerRows
    (map (helperProtocolResult "eval" message) (workerPropRequests requests))
    (erroredTestRows requests message)

-- The supervisor sends the target, the `--filter` value (a JSON string, or
-- null for none), the property count N, N JSON-string encoded exact `(name,
-- seed, cases)` triples, then one `(kind, index, name, line)` group per `test`
-- or doctest example: `kind` is "test" or "example" and `index` its position
-- among the file's selected ones. These are
-- internal replay requests, so they do not share normal test's target
-- expansion or user-facing defaulting rules.
export
runEvalWorkerCmd : Args -> <IO> Unit
runEvalWorkerCmd a = match parseEvalWorkerPositionals a.positionals
  Err message => dieMsg "medaka test --eval-worker: \{message}"
  Ok (target, filterOpt, requests) => runEvalWorker target filterOpt requests

parseEvalWorkerPositionals : List String ->
  Result String (String, Option String, List EvalWorkerRequest)
parseEvalWorkerPositionals (target :: filterText :: countText :: fields) = do
  filterOpt <- parseWorkerFilter filterText
  count <- parseWorkerInt "property count" countText
  requests <- parseEvalWorkerRequests count fields
  Ok (target, filterOpt, requests)
parseEvalWorkerPositionals _ =
  Err "expected a target, a filter, a property count and the requests"

parseWorkerFilter : String -> Result String (Option String)
parseWorkerFilter text = match parseJson text
  Ok JNull => Ok None
  Ok (JString filter) => Ok (Some filter)
  _ => Err "the filter is not a JSON string or null"

-- [count] property triples, then the test and example groups.
parseEvalWorkerRequests : Int ->
  List String ->
  Result String (List EvalWorkerRequest)
parseEvalWorkerRequests 0 fields = parseEvalTestRequests fields
parseEvalWorkerRequests count (nameText :: seedText :: casesText :: rest) = do
  name <- parseWorkerField "name" nameText
  seed <- parseWorkerInt "seed" seedText
  cases <- parseWorkerInt "cases" casesText
  if cases <= 0 then
    Err "property request \{debug name} has a non-positive case budget"
  else do
    requests <- parseEvalWorkerRequests (count - 1) rest
    Ok (EvalPropRequest (PropRequest name seed cases) :: requests)
parseEvalWorkerRequests _ _ =
  Err "property requests must be name, seed, cases triples"

parseEvalTestRequests : List String -> Result String (List EvalWorkerRequest)
parseEvalTestRequests [] = Ok []
parseEvalTestRequests (kindText :: indexText :: nameText :: lineText :: rest) =
  do
    kind <- parseWorkerField "kind" kindText
    index <- parseWorkerInt "test index" indexText
    name <- parseWorkerField "name" nameText
    line <- parseWorkerInt "test line" lineText
    requests <- parseEvalTestRequests rest
    match kind
      "test" => Ok (EvalTestRequest index name line :: requests)
      "example" => Ok (EvalExampleRequest index name line :: requests)
      _ => Err "unknown request kind \{debug kind}"
parseEvalTestRequests _ =
  Err "test and example requests must be kind, index, name, line groups"

parseWorkerInt : String -> String -> Result String Int
parseWorkerInt role text = do
  field <- parseWorkerField role text
  match Int.parse field
    Some value => Ok value
    None => Err "property request \{role} is not an integer: \{debug field}"

parseWorkerField : String -> String -> Result String String
parseWorkerField role text = match parseJson text
  Ok json => match asString json
    Some field => Ok field
    None => Err "property request \{role} is not a JSON string"
  Err _ => Err "property request \{role} is not a JSON string"
-- The internal worker reuses the normal loading, elaboration, helper injection,
-- and actual-root-environment paths. It runs the property requests, then the
-- `test` requests, or a list of examples (`runExampleRequests`).
runEvalWorker : String -> Option String -> List EvalWorkerRequest -> <IO> Unit
runEvalWorker target filterOpt requests =
  let nonce = startEvalPropWorker ()
  let root = installedRoot ()
  let stdlibDir = joinPath root "stdlib"
  match readPreludeSources stdlibDir
    Err message => evalWorkerDie "could not read the prelude: \{message}"
    Ok inputs => match readSource target
      Err message => evalWorkerDie "could not read worker target: \{message}"
      Ok source => match parseTargetResult source
        Err _ => evalWorkerDie "could not parse worker target"
        Ok _ =>
          let parsed = parsedTarget stdlibDir target source
          runEvalWorkerSource parsed nonce filterOpt requests inputs

evalWorkerDie : String -> <IO> Unit
evalWorkerDie message = do
  let _ = ePutStrLn "medaka test --eval-worker: \{message}"
  stageExit 1

runEvalWorkerSource : TestTarget ->
  String ->
  Option String ->
  List EvalWorkerRequest ->
  PreludeInputs ->
  <IO> Unit
runEvalWorkerSource target nonce filterOpt requests inputs =
  holdTestPrelude False inputs
  let prelude = testPrelude inputs
  currentEvalFile := target.path
  if any isExampleRequest requests then
    let examples = filterExamplesByName filterOpt (targetExamples target.source)
    runExampleRequests nonce prelude target examples requests
    emitEvalPropEnd nonce
  else if hasUseDecls target.decls then
    let prepared = prepareMulti MultiRequest {
      prelude = prelude,
      target = target,
      treeUse = TreesAsWritten,
      examples = [],
      stdlibTrees = FromSource,
      held = _ => False,
    }
    match prepared
      Err err => evalWorkerDie (gateRefusal target err)
      Ok (work, _) =>
        runEvalRequestRows nonce (work ()) target filterOpt requests
        emitEvalPropEnd nonce
  else
    -- No gate here: the parent refused an ill-typed target before spawning
    -- this worker (`driveAll`).
    let trees = prepareSingle prelude target
    runEvalRequestRows nonce (Ok trees) target filterOpt requests
    emitEvalPropEnd nonce

-- The [examples] the requests number, each judged and its row out before the next
-- one starts.  What an example prints is no part of its row.
runExampleRequests : String ->
  TestPrelude ->
  TestTarget ->
  List Example ->
  List EvalWorkerRequest ->
  <IO> Unit
runExampleRequests nonce prelude target examples requests =
  match exampleTrees prelude target examples
    Err err => evalWorkerDie (gateRefusal target err)
    Ok (trees, batch) =>
      let env = exampleEnv trees batch
      emitEvalPropPrepared nonce
      seedTestDraws ()
      each
        ((tag, request) => emitExampleRow nonce tag env batch request)
        (indexed requests)

-- The trees the examples run in, with resolve's verdict on each example in the
-- batch.
exampleTrees : TestPrelude ->
  TestTarget ->
  List Example ->
  <IO> Result TestReportError (DoctestTrees, DoctestBatch)
exampleTrees prelude target examples
  | hasUseDecls target.decls =
    map
      ((work, batch) => (DtPair (work ()), batch))
      (prepareMulti MultiRequest {
        prelude = prelude,
        target = target,
        treeUse = TreesWithExamples,
        examples = examples,
        stdlibTrees = FromShippedFiles,
        held = _ => False,
      })
  | otherwise =
    let (batch, program) = singleExamplesResolved prelude target examples
    Ok (DtSingle prelude target program, batch)

emitExampleRow : String ->
  Int ->
  Result String ExampleEnv ->
  DoctestBatch ->
  EvalWorkerRequest ->
  <IO> Unit
emitExampleRow nonce tag env batch (EvalExampleRequest index label line) =
  resetOutput ()
  match (drop index batch.examples, drop index batch.bindings)
    (ex :: _, synth :: _) if exampleLine ex == line =>
      let rendered = andThen env (e => renderOneExample e synth index ex)
      emitEvalTestRow nonce tag label line (judgeExample rendered synth ex)
    _ =>
      emitEvalTestRow
        nonce
        tag
        label
        line
        (Errored
          "the interpreter's child selected different examples than its parent: none at index \{intToString index}, line \{intToString line}")
emitExampleRow _ _ _ _ _ = ()

emitWorkerRuntimeRows : String -> List PropRequest -> String -> <IO> Unit
emitWorkerRuntimeRows nonce requests detail =
  emitEvalPropRows nonce (workerRuntimeRows requests detail)

emitPlanErrorRows : String -> PlanError -> List PropRequest -> <IO> Unit
emitPlanErrorRows nonce err requests =
  emitEvalPropRows
    nonce
    (preparedResults (map (preparedPlanError "eval" err) requests))

-- Every row reaches stdout through [nonce]'s framing, one at a time as it is
-- known.
runEvalRequestRows : String ->
  Result String ProgramTrees ->
  TestTarget ->
  Option String ->
  List EvalWorkerRequest ->
  <IO> Unit
runEvalRequestRows nonce pair target filterOpt requests =
  let props = workerPropRequests requests
  if isNonEmptyL props then runEvalPropRows nonce pair target props
  if any isTestRequest requests then
    runEvalTestRows nonce pair target filterOpt requests

runEvalPropRows : String ->
  Result String ProgramTrees ->
  TestTarget ->
  List PropRequest ->
  <IO> Unit
runEvalPropRows nonce (Err message) _ requests =
  emitWorkerRuntimeRows
    nonce
    requests
    "interpreter property worker could not prepare properties: \{message}"
runEvalPropRows nonce (Ok trees) target requests =
  match planProps target trees requests
    Err err => emitPlanErrorRows nonce err requests
    Ok (planEnv, rows) =>
      let plans = preparedPlans rows
      match customPlansReachable planEnv plans
        [] => runEvalPreparedRows nonce planEnv [] rows trees
        _ =>
          validateHelperPlans planEnv trees plans
            |> runValidatedEvalRequests nonce target requests

-- The rows whose bridge did not elaborate report that; the rest run over the
-- graph [validation] elaborated.
runValidatedEvalRequests : String ->
  TestTarget ->
  List PropRequest ->
  HelperValidation ->
  <IO> Unit
runValidatedEvalRequests nonce target requests validation =
  match planProps target validation.trees requests
    Err err => emitPlanErrorRows nonce err requests
    Ok (planEnv, planned) =>
      let rows = rejectUnbridged planEnv "eval" validation planned
      runEvalPreparedRows nonce planEnv validation.helpers rows validation.trees

-- The marker goes out once the root environment exists and before the first
-- law runs; each row follows as its law finishes.
runEvalPreparedRows : String ->
  PlanEnv ->
  List PropHelper ->
  List PreparedPropRequest ->
  ProgramTrees ->
  <IO> Unit
runEvalPreparedRows nonce env helpers rows trees = withRootEvalEnv
  trees
  (evalEnv =>
    emitEvalPropPrepared nonce
    streamPreparedPropRequests
      env
      helpers
      rows
      evalEnv
      (programDecls trees)
      (emitEvalPropRow nonce))

-- [consume] over the root environment of [trees], inside the bracket of the
-- facts of the elaboration that produced them.
withRootEvalEnv : ProgramTrees -> (EvalEnv (Value <IO>) -> <IO> a) -> <IO> a
withRootEvalEnv trees consume =
  consume
    (evalModulesRootEvalEnvFacts
      trees.facts
      (testCapableExterns ())
      trees.core
      trees.modules)

-- The elaborated core and every elaborated module as one list.
programDecls : ProgramTrees -> List Decl
programDecls trees = trees.core ++ flatMap snd trees.modules

-- The `test` requests of the mixed [requests] list, which also holds the
-- properties before them; a row's tag is its request's position in the list.
-- The marker is already out when a property request ran first. The capability
-- refusal is the parent's own (`uncapableExternsEnv`), decided over the whole
-- file's selected tests before any body runs. Each row goes out the moment its
-- body finishes. A request whose index, name or line disagrees with the
-- worker's own selection gets an error row and runs nothing.
--
-- The program's random stream restarts from the run's seed before the first
-- body, so a test draws what it draws in a run without properties or a filter
-- (`seedTestDraws`). A worker started after a culprit restarts it too: the
-- compiler cannot read the stream's state, so the tests after a culprit draw
-- from the seed again, not from where the culprit left it.
runEvalTestRows : String ->
  Result String ProgramTrees ->
  TestTarget ->
  Option String ->
  List EvalWorkerRequest ->
  <IO> Unit
runEvalTestRows nonce (Err message) _ _ requests =
  if markerOut requests then () else emitEvalPropPrepared nonce
  emitTestRequestErrors
    nonce
    "interpreter test worker could not prepare tests: \{message}"
    requests
runEvalTestRows nonce (Ok trees) target filterOpt requests = withRootEvalEnv
  trees
  (evalEnv =>
    if markerOut requests then () else emitEvalPropPrepared nonce
    seedTestDraws ()
    let tests = rootTestsOf filterOpt target trees.modules
    let refused =
      uncapableExternsEnv
        (trees.written.runtime ++ programDecls trees)
        evalEnv
        tests
    match refused
      [] => runRequestedTests nonce evalEnv tests requests
      names =>
        emitTestRequestErrors
          nonce
          (uncapableExternsMsg target.path names)
          requests)

-- True when a property request ran first, so the `prepared` marker is out.
markerOut : List EvalWorkerRequest -> Bool
markerOut requests = isNonEmptyL (workerPropRequests requests)

-- The run's seed is the worker's MEDAKA_SEED (`runUnderSeed`).
seedTestDraws : Unit -> <IO> Unit
seedTestDraws _ = match flatMap Int.parse (getEnv "MEDAKA_SEED")
  Some seed => seedRunRng seed
  None => ()

runRequestedTests : String ->
  EvalEnv (Value <IO>) ->
  List NamedTest ->
  List EvalWorkerRequest ->
  <IO> Unit
runRequestedTests nonce env tests requests0 = go 0 requests0
  where
    go _ [] = ()
    go tag ((EvalTestRequest index name line) :: rest) =
      match drop index tests
        (NamedTest selectedName selectedLine body) :: _ if selectedName == name
          && selectedLine == line =>
          resetOutput ()
          let result = runOneTestEnv env body
          emitEvalTestRow
            nonce
            tag
            name
            line
            (withPrinted (readOutput ()) "" result)
        _ =>
          emitEvalTestRow
            nonce
            tag
            name
            line
            (Errored
              "interpreter test worker selected different tests than its parent: no test \{debug name} at index \{intToString index}, line \{intToString line}")
      go (tag + 1) rest
    go tag (_ :: rest) = go (tag + 1) rest

emitTestRequestErrors : String -> String -> List EvalWorkerRequest -> <IO> Unit
emitTestRequestErrors nonce message requests0 = go 0 requests0
  where
    go _ [] = ()
    go tag ((EvalTestRequest _ name line) :: rest) =
      emitEvalTestRow nonce tag name line (Errored message)
      go (tag + 1) rest
    go tag (_ :: rest) = go (tag + 1) rest
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("tools" "target_parse") ((mem "TestTarget" false) (mem "parsedTarget" false) (mem "parseTargetResult" false) (mem "targetExamples" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "readSource" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("driver" "prelude_sources") ((mem "readPreludeSources" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("eval" "eval") ((mem "evalModulesRootEvalEnvFacts" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" false) (mem "EvalEnv" false))))
(DUse false (UseGroup ("eval" "abort") ((mem "currentEvalFile" false))))
(DUse false (UseGroup ("eval" "output") ((mem "readOutput" false) (mem "resetOutput" false))))
(DUse false (UseGroup ("eval" "random_externs") ((mem "seedRunRng" false))))
(DUse false (UseGroup ("eval" "externs") ((mem "testCapableExterns" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "ExResult" true) (mem "TestRow" true) (mem "withPrinted" false) (mem "Engine" true) (mem "DoctestBatch" false) (mem "Example" false) (mem "RunResult" false) (mem "exampleLabel" false) (mem "exampleLine" false) (mem "hasUseDecls" false) (mem "judgeExample" false) (mem "runResultOf" false))))
(DUse false (UseGroup ("tools" "test_doctests") ((mem "DoctestTrees" true) (mem "ExampleEnv" false) (mem "exampleEnv" false) (mem "renderOneExample" false))))
(DUse false (UseGroup ("tools" "prop_plan") ((mem "PlanEnv" false) (mem "PlanError" false) (mem "customPlansReachable" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "streamPreparedPropRequests" false) (mem "PreparedPropRequest" false) (mem "PropHelper" false) (mem "PropResult" true) (mem "PropStatus" true) (mem "PropFailureKind" true) (mem "PropRequest" true))))
(DUse false (UseGroup ("tools" "eval_props") ((mem "EvalWorkerRequest" true) (mem "EvalWorkerRows" true) (mem "emitEvalPropPrepared" false) (mem "emitEvalPropRow" false) (mem "emitEvalTestRow" false) (mem "emitEvalPropRows" false) (mem "emitEvalPropEnd" false) (mem "decodeEvalPropRows" false) (mem "decodeEvalPropPrefix" false) (mem "startEvalPropWorker" false) (mem "takeEvalPropBootstrap" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "abortLine" false) (mem "testSeedRef" false) (mem "timedOutText" false))))
(DUse false (UseGroup ("tools" "probe_watch") ((mem "WatchFrom" true) (mem "runWatched" false))))
(DUse false (UseGroup ("tools" "test_pins") ((mem "TargetPins" false))))
(DUse false (UseGroup ("tools" "test_runner") ((mem "NamedTest" true) (mem "runOneTestEnv" false) (mem "uncapableExternsEnv" false))))
(DUse false (UseGroup ("support" "util") ((mem "isNonEmptyL" false) (mem "joinNl" false) (mem "splitNl" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "joinPath" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "forwardStageLines" false) (mem "stageExit" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "asString" false) (mem "parse" false "parseJson") (mem "render" false))))
(DUse false (UseGroup ("args") ((mem "Args" true))))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "dieMsg" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "indexed" false) (mem "zipWith" false))))
(DUse false (UseGroup ("string") ((mem "splitOnce" false) (mem "startsWith" false) (mem "trimAscii" false))))
(DUse false (UseGroup ("tools" "test_decls") ((mem "rootTestsOf" false) (mem "uncapableExternsMsg" false))))
(DUse false (UseGroup ("tools" "test_gate") ((mem "TestReportError" false) (mem "gateRefusal" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "PhaseScope" true) (mem "TestOptions" false) (mem "hasInterpEngine" false))))
(DUse false (UseGroup ("tools" "test_props") ((mem "HelperValidation" false) (mem "helperProtocolResult" false) (mem "planProps" false) (mem "preparedPlanError" false) (mem "preparedPlans" false) (mem "preparedResults" false) (mem "rejectUnbridged" false) (mem "validateHelperPlans" false))))
(DUse false (UseGroup ("tools" "test_selection") ((mem "filterExamplesByName" false) (mem "propRequestsFor" false))))
(DUse false (UseGroup ("tools" "test_trees") ((mem "MultiRequest" true) (mem "ProgramTrees" false) (mem "StdlibTrees" true) (mem "TestPrelude" false) (mem "TreeUse" true) (mem "holdTestPrelude" false) (mem "prepareMulti" false) (mem "prepareSingle" false) (mem "singleExamplesResolved" false) (mem "testPrelude" false))))
(DUse false (UseAlias ("int") "Int"))
(DTypeSig true "evalWorkerFor" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyEffect ("IO") None (TyCon "EvalWorkerRows"))))))))
(DFunDef false "evalWorkerFor" (PWild PWild PWild PWild (PCon "Err" PWild)) (EApp (EApp (EVar "EvalWorkerRows") (EListLit)) (EListLit)))
(DFunDef false "evalWorkerFor" ((PVar "options") (PVar "prelude") (PVar "target") (PVar "pins") (PCon "Ok" (PVar "trees"))) (EIf (EApp (EVar "not") (EApp (EVar "hasInterpEngine") (EFieldAccess (EVar "options") "engines"))) (EApp (EApp (EVar "EvalWorkerRows") (EListLit)) (EListLit)) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EFieldAccess (EVar "prelude") "inputs") "pnStdlibDir")) (DoLet false false (PVar "props") (EApp (EApp (EApp (EApp (EVar "propRequestsFor") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "EngInterp"))) (DoLet false false (PVar "tests") (EMatch (EFieldAccess (EVar "options") "phases") (arm (PCon "PropsAndTests") () (EApp (EApp (EApp (EVar "rootTestsOf") (EFieldAccess (EVar "options") "filter")) (EVar "target")) (EFieldAccess (EVar "trees") "modules"))) (arm (PCon "PropsOnly") () (EListLit)))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "superviseEvalWorker") (EApp (EVar "propWorkerCli") (EVar "stdlibDir"))) (EApp (EVar "dirOf") (EVar "stdlibDir"))) (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "options") "filter")) (EApp (EApp (EVar "evalWorkerRequests") (EVar "props")) (EVar "tests"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "interpretedDoctests" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyCon "RunResult")))))))
(DFunDef false "interpretedDoctests" ((PVar "options") (PVar "prelude") (PVar "target") (PVar "batch")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EFieldAccess (EVar "prelude") "inputs") "pnStdlibDir")) (DoLet false false (PVar "requests") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "index") (PVar "ex"))) (EApp (EApp (EApp (EVar "EvalExampleRequest") (EVar "index")) (EApp (EVar "exampleLabel") (EVar "ex"))) (EApp (EVar "exampleLine") (EVar "ex"))))) (EApp (EVar "indexed") (EFieldAccess (EVar "batch") "examples")))) (DoLet false false (PCon "EvalWorkerRows" PWild (PVar "rows")) (EApp (EApp (EApp (EApp (EApp (EVar "superviseEvalWorker") (EApp (EVar "propWorkerCli") (EVar "stdlibDir"))) (EApp (EVar "dirOf") (EVar "stdlibDir"))) (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "options") "filter")) (EVar "requests"))) (DoExpr (EApp (EVar "runResultOf") (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "ex") (PVar "row")) (ETuple (EVar "ex") (EFieldAccess (EVar "row") "result")))) (EFieldAccess (EVar "batch") "examples")) (EVar "rows"))))))
(DTypeSig false "propWorkerCli" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "propWorkerCli" ((PVar "stdlibDir")) (EMatch (EUnOp "!" (EVar "testSeedRef")) (arm (PCon "Some" PWild) () (EApp (EVar "executablePath") (ELit LUnit))) (arm (PCon "None") () (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "stdlibDir"))) (ELit (LString "medaka"))))))
(DTypeSig false "appendWorkerRows" (TyFun (TyCon "EvalWorkerRows") (TyFun (TyCon "EvalWorkerRows") (TyCon "EvalWorkerRows"))))
(DFunDef false "appendWorkerRows" ((PCon "EvalWorkerRows" (PVar "props") (PVar "tests")) (PCon "EvalWorkerRows" (PVar "moreProps") (PVar "moreTests"))) (EApp (EApp (EVar "EvalWorkerRows") (EBinOp "++" (EVar "props") (EVar "moreProps"))) (EBinOp "++" (EVar "tests") (EVar "moreTests"))))
(DTypeSig false "evalWorkerRequests" (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyApp (TyCon "List") (TyCon "NamedTest")) (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")))))
(DFunDef false "evalWorkerRequests" ((PVar "props") (PVar "tests")) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "EvalPropRequest")) (EVar "props")) (EApp (EApp (EVar "map") (ELam ((PVar "indexedTest")) (EMatch (EVar "indexedTest") (arm (PTuple (PVar "index") (PVar "t")) () (EApp (EApp (EApp (EVar "EvalTestRequest") (EVar "index")) (EFieldAccess (EVar "t") "name")) (EFieldAccess (EVar "t") "line")))))) (EApp (EVar "indexed") (EVar "tests")))))
(DTypeSig false "superviseEvalWorker" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "EvalWorkerRows"))))))))
(DFunDef false "superviseEvalWorker" ((PVar "medaka") (PVar "root") (PVar "target") (PVar "filterOpt") (PVar "requests0")) (ELetGroup ((lgb "run" (clause ((PList)) (EApp (EApp (EVar "EvalWorkerRows") (EListLit)) (EListLit))) (clause ((PVar "requests")) (EBlock (DoLet false false (PVar "argv") (EBinOp "++" (EListLit (ELit (LString "test")) (ELit (LString "--eval-worker"))) (EApp (EApp (EApp (EVar "workerPositionals") (EVar "target")) (EVar "filterOpt")) (EVar "requests")))) (DoLet false false (PVar "words") (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_ROOT=")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ""))) (EVar "medaka")) (EVar "argv"))) (DoExpr (EMatch (EApp (EApp (EVar "runWatched") (EVar "FromFirstMark")) (EVar "words")) (arm (PCon "Err" (PVar "message")) () (EApp (EApp (EApp (EVar "workerRuntimeRequestRows") (EVar "requests")) (EBinOp "++" (EBinOp "++" (ELit (LString "could not start interpreter property worker: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))) (EBinOp "++" (EBinOp "++" (ELit (LString "could not start interpreter test worker: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "stdout") (PVar "workerErr"))) () (EBlock (DoLet false false (PVar "stderr") (EApp (EVar "forwardStageLines") (EVar "workerErr"))) (DoLet false false (PVar "quoted") (EApp (EVar "abortLine") (EApp (EVar "splitNl") (EVar "stderr")))) (DoExpr (EIf (EApp (EApp (EVar "any") (EVar "isTestRequest")) (EVar "requests")) (EApp (EVar "ePutStr") (EVar "stderr")) (ELit LUnit))) (DoExpr (EIf (EApp (EApp (EVar "any") (EVar "isExampleRequest")) (EVar "requests")) (EApp (EVar "ePutStr") (EApp (EVar "joinNl") (EApp (EApp (EVar "filter") (ELam ((PVar "l")) (EBinOp "/=" (EApp (EVar "trimAscii") (EVar "l")) (EVar "quoted")))) (EApp (EVar "splitNl") (EVar "stderr"))))) (ELit LUnit))) (DoLet false false (PVar "propDetail") (EApp (EApp (EApp (EVar "workerAbortDetail") (ELit (LString "interpreter property worker batch aborted"))) (EVar "code")) (EVar "stderr"))) (DoLet false false (PVar "testDetail") (EIf (EApp (EApp (EVar "any") (EVar "isExampleRequest")) (EVar "requests")) (EApp (EApp (EApp (EVar "workerAbortDetail") (ELit (LString "the interpreter stopped"))) (EVar "code")) (EVar "stderr")) (EApp (EApp (EApp (EVar "workerAbortDetail") (ELit (LString "interpreter test worker aborted"))) (EVar "code")) (EVar "stderr")))) (DoExpr (EMatch (EApp (EVar "takeEvalPropBootstrap") (EVar "stdout")) (arm (PCon "Err" (PVar "message")) () (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (EApp (EApp (EVar "workerProtocolRows") (EVar "requests")) (EVar "message")) (EApp (EApp (EApp (EVar "workerRuntimeRequestRows") (EVar "requests")) (EVar "propDetail")) (EVar "testDetail")))) (arm (PCon "Ok" (PTuple (PVar "nonce") (PVar "transcript"))) () (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (EBlock (DoLet false false (PVar "decoded") (EApp (EApp (EApp (EVar "decodeEvalPropRows") (EVar "nonce")) (EVar "requests")) (EVar "transcript"))) (DoExpr (EMatch (EVar "decoded") (arm (PCon "Ok" (PVar "rows")) () (EVar "rows")) (arm (PCon "Err" (PVar "message")) () (EApp (EApp (EVar "workerProtocolRows") (EVar "requests")) (EVar "message")))))) (EBlock (DoLet false false (PTuple (PVar "decided") (PVar "later")) (EApp (EApp (EApp (EApp (EVar "attributeEvalAbort") (EVar "requests")) (EVar "propDetail")) (EVar "testDetail")) (EApp (EApp (EApp (EVar "decodeEvalPropPrefix") (EVar "nonce")) (EVar "requests")) (EVar "transcript")))) (DoExpr (EApp (EApp (EVar "appendWorkerRows") (EVar "decided")) (EApp (EVar "run") (EVar "later"))))))))))))))))) (EApp (EVar "run") (EVar "requests0"))))
(DTypeSig false "attributeEvalAbort" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "EvalWorkerRows")) (TyTuple (TyCon "EvalWorkerRows") (TyApp (TyCon "List") (TyCon "EvalWorkerRequest"))))))))
(DFunDef false "attributeEvalAbort" ((PVar "requests") (PVar "propDetail") (PVar "testDetail") (PCon "None")) (ETuple (EApp (EApp (EApp (EVar "workerRuntimeRequestRows") (EVar "requests")) (EVar "propDetail")) (EVar "testDetail")) (EListLit)))
(DFunDef false "attributeEvalAbort" ((PVar "requests") (PVar "propDetail") (PVar "testDetail") (PCon "Some" (PAs "finished" (PCon "EvalWorkerRows" (PVar "props") (PVar "tests"))))) (EMatch (EApp (EApp (EVar "drop") (EBinOp "+" (EApp (EVar "length") (EVar "props")) (EApp (EVar "length") (EVar "tests")))) (EVar "requests")) (arm (PList) () (ETuple (EApp (EApp (EApp (EVar "workerRuntimeRequestRows") (EVar "requests")) (EVar "propDetail")) (EVar "testDetail")) (EListLit))) (arm (PCons (PVar "culprit") (PVar "later")) () (ETuple (EApp (EApp (EVar "appendWorkerRows") (EVar "finished")) (EApp (EApp (EApp (EVar "workerRuntimeRequestRows") (EListLit (EVar "culprit"))) (EVar "propDetail")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "timed out: "))) (EVar "testDetail")) (EVar "testDetail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "testDetail"))) (ELit (LString "; the abort happened while this "))) (EApp (EVar "$core.display") (EApp (EVar "requestNoun") (EVar "culprit")))) (ELit (LString " was running")))))) (EVar "later")))))
(DTypeSig false "workerAbortDetail" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "workerAbortDetail" ((PVar "summary") (PVar "code") (PVar "stderr")) (EBlock (DoLet false false (PVar "quoted") (EApp (EVar "abortLine") (EApp (EVar "splitNl") (EVar "stderr")))) (DoExpr (EMatch (EApp (EApp (EVar "splitOnce") (ELit (LString "[E-PANIC]: unbound identifier: "))) (EVar "quoted")) (arm (PCon "Some" (PTuple PWild (PVar "name"))) () (EBinOp "++" (EBinOp "++" (ELit (LString "the interpreter does not provide the extern `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`, which the run reached; `medaka test --engines native` compiles it")))) (arm (PCon "None") () (EMatch (EApp (EVar "timedOutText") (EVar "quoted")) (arm (PCon "Some" (PVar "text")) () (EVar "text")) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "summary"))) (ELit (LString " (exit "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ")"))) (EIf (EBinOp "==" (EVar "quoted") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString " — ")) (EApp (EVar "$core.display") (EVar "quoted"))) (ELit (LString ""))))))))))))
(DTypeSig false "requestNoun" (TyFun (TyCon "EvalWorkerRequest") (TyCon "String")))
(DFunDef false "requestNoun" ((PCon "EvalExampleRequest" PWild PWild PWild)) (ELit (LString "example")))
(DFunDef false "requestNoun" (PWild) (ELit (LString "test")))
(DTypeSig false "workerPositionals" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "workerPositionals" ((PVar "target") (PVar "filterOpt") (PVar "requests")) (EBinOp "::" (EVar "target") (EBinOp "::" (EApp (EVar "render") (EApp (EApp (EVar "optionOr") (EVar "JNull")) (EApp (EApp (EVar "map") (EVar "JString")) (EVar "filterOpt")))) (EBinOp "::" (EApp (EVar "render") (EApp (EVar "JString") (EApp (EVar "intToString") (EApp (EVar "length") (EApp (EVar "workerPropRequests") (EVar "requests")))))) (EApp (EVar "workerRequestPositionals") (EVar "requests"))))))
(DTypeSig false "workerRequestPositionals" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "workerRequestPositionals" ((PList)) (EListLit))
(DFunDef false "workerRequestPositionals" ((PCons (PCon "EvalPropRequest" (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases"))) (PVar "rest"))) (EBinOp "::" (EApp (EVar "render") (EApp (EVar "JString") (EVar "name"))) (EBinOp "::" (EApp (EVar "render") (EApp (EVar "JString") (EApp (EVar "intToString") (EVar "seed")))) (EBinOp "::" (EApp (EVar "render") (EApp (EVar "JString") (EApp (EVar "intToString") (EVar "cases")))) (EApp (EVar "workerRequestPositionals") (EVar "rest"))))))
(DFunDef false "workerRequestPositionals" ((PCons (PCon "EvalTestRequest" (PVar "index") (PVar "name") (PVar "line")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "placedPositionals") (ELit (LString "test"))) (EVar "index")) (EVar "name")) (EVar "line")) (EApp (EVar "workerRequestPositionals") (EVar "rest"))))
(DFunDef false "workerRequestPositionals" ((PCons (PCon "EvalExampleRequest" (PVar "index") (PVar "label") (PVar "line")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "placedPositionals") (ELit (LString "example"))) (EVar "index")) (EVar "label")) (EVar "line")) (EApp (EVar "workerRequestPositionals") (EVar "rest"))))
(DTypeSig false "placedPositionals" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "placedPositionals" ((PVar "kind") (PVar "index") (PVar "name") (PVar "line")) (EApp (EApp (EVar "map") (ELam ((PVar "field")) (EApp (EVar "render") (EApp (EVar "JString") (EVar "field"))))) (EListLit (EVar "kind") (EApp (EVar "intToString") (EVar "index")) (EVar "name") (EApp (EVar "intToString") (EVar "line")))))
(DTypeSig false "workerPropRequests" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyApp (TyCon "List") (TyCon "PropRequest"))))
(DFunDef false "workerPropRequests" () (EApp (EVar "filterMap") (ELam ((PVar "request")) (EMatch (EVar "request") (arm (PCon "EvalPropRequest" (PVar "propRequest")) () (EApp (EVar "Some") (EVar "propRequest"))) (arm PWild () (EVar "None"))))))
(DTypeSig false "isTestRequest" (TyFun (TyCon "EvalWorkerRequest") (TyCon "Bool")))
(DFunDef false "isTestRequest" ((PCon "EvalTestRequest" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isTestRequest" (PWild) (EVar "False"))
(DTypeSig false "isExampleRequest" (TyFun (TyCon "EvalWorkerRequest") (TyCon "Bool")))
(DFunDef false "isExampleRequest" ((PCon "EvalExampleRequest" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isExampleRequest" (PWild) (EVar "False"))
(DTypeSig false "erroredTestRows" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "TestRow")))))
(DFunDef false "erroredTestRows" ((PVar "requests") (PVar "message")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "request")) (EMatch (EVar "request") (arm (PCon "EvalTestRequest" PWild (PVar "name") (PVar "line")) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "TestRow") (EVar "name")) (EVar "line")) (EApp (EVar "Errored") (EVar "message"))))) (arm (PCon "EvalExampleRequest" PWild (PVar "label") (PVar "line")) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "TestRow") (EVar "label")) (EVar "line")) (EApp (EVar "Errored") (EVar "message"))))) (arm (PCon "EvalPropRequest" PWild) () (EVar "None"))))) (EVar "requests")))
(DTypeSig false "workerRuntimeRows" (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "PropResult")))))
(DFunDef false "workerRuntimeRows" ((PList) PWild) (EListLit))
(DFunDef false "workerRuntimeRows" ((PCons (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases")) (PVar "rest")) (PVar "message")) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (ELit (LString "eval"))) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropRuntimeError"))) (EVar "message")) (EVar "seed")) (EVar "cases")) (EApp (EApp (EVar "workerRuntimeRows") (EVar "rest")) (EVar "message"))))
(DTypeSig false "workerRuntimeRequestRows" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "EvalWorkerRows")))))
(DFunDef false "workerRuntimeRequestRows" ((PVar "requests") (PVar "propDetail") (PVar "testDetail")) (EApp (EApp (EVar "EvalWorkerRows") (EApp (EApp (EVar "workerRuntimeRows") (EApp (EVar "workerPropRequests") (EVar "requests"))) (EVar "propDetail"))) (EApp (EApp (EVar "erroredTestRows") (EVar "requests")) (EVar "testDetail"))))
(DTypeSig false "workerProtocolRows" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyFun (TyCon "String") (TyCon "EvalWorkerRows"))))
(DFunDef false "workerProtocolRows" ((PVar "requests") (PVar "message")) (EApp (EApp (EVar "EvalWorkerRows") (EApp (EApp (EVar "map") (EApp (EApp (EVar "helperProtocolResult") (ELit (LString "eval"))) (EVar "message"))) (EApp (EVar "workerPropRequests") (EVar "requests")))) (EApp (EApp (EVar "erroredTestRows") (EVar "requests")) (EVar "message"))))
(DTypeSig true "runEvalWorkerCmd" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runEvalWorkerCmd" ((PVar "a")) (EMatch (EApp (EVar "parseEvalWorkerPositionals") (EFieldAccess (EVar "a") "positionals")) (arm (PCon "Err" (PVar "message")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test --eval-worker: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "target") (PVar "filterOpt") (PVar "requests"))) () (EApp (EApp (EApp (EVar "runEvalWorker") (EVar "target")) (EVar "filterOpt")) (EVar "requests")))))
(DTypeSig false "parseEvalWorkerPositionals" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyCon "EvalWorkerRequest"))))))
(DFunDef false "parseEvalWorkerPositionals" ((PCons (PVar "target") (PCons (PVar "filterText") (PCons (PVar "countText") (PVar "fields"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseWorkerFilter") (EVar "filterText"))) (ELam ((PVar "filterOpt")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerInt") (ELit (LString "property count"))) (EVar "countText"))) (ELam ((PVar "count")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseEvalWorkerRequests") (EVar "count")) (EVar "fields"))) (ELam ((PVar "requests")) (EApp (EVar "Ok") (ETuple (EVar "target") (EVar "filterOpt") (EVar "requests"))))))))))
(DFunDef false "parseEvalWorkerPositionals" (PWild) (EApp (EVar "Err") (ELit (LString "expected a target, a filter, a property count and the requests"))))
(DTypeSig false "parseWorkerFilter" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "parseWorkerFilter" ((PVar "text")) (EMatch (EApp (EVar "parseJson") (EVar "text")) (arm (PCon "Ok" (PCon "JNull")) () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "Ok" (PCon "JString" (PVar "filter"))) () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "filter")))) (arm PWild () (EApp (EVar "Err") (ELit (LString "the filter is not a JSON string or null"))))))
(DTypeSig false "parseEvalWorkerRequests" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "EvalWorkerRequest"))))))
(DFunDef false "parseEvalWorkerRequests" ((PLit (LInt 0)) (PVar "fields")) (EApp (EVar "parseEvalTestRequests") (EVar "fields")))
(DFunDef false "parseEvalWorkerRequests" ((PVar "count") (PCons (PVar "nameText") (PCons (PVar "seedText") (PCons (PVar "casesText") (PVar "rest"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerField") (ELit (LString "name"))) (EVar "nameText"))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerInt") (ELit (LString "seed"))) (EVar "seedText"))) (ELam ((PVar "seed")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerInt") (ELit (LString "cases"))) (EVar "casesText"))) (ELam ((PVar "cases")) (EIf (EBinOp "<=" (EVar "cases") (ELit (LInt 0))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "property request ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "name")))) (ELit (LString " has a non-positive case budget")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseEvalWorkerRequests") (EBinOp "-" (EVar "count") (ELit (LInt 1)))) (EVar "rest"))) (ELam ((PVar "requests")) (EApp (EVar "Ok") (EBinOp "::" (EApp (EVar "EvalPropRequest") (EApp (EApp (EApp (EVar "PropRequest") (EVar "name")) (EVar "seed")) (EVar "cases"))) (EVar "requests")))))))))))))
(DFunDef false "parseEvalWorkerRequests" (PWild PWild) (EApp (EVar "Err") (ELit (LString "property requests must be name, seed, cases triples"))))
(DTypeSig false "parseEvalTestRequests" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")))))
(DFunDef false "parseEvalTestRequests" ((PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "parseEvalTestRequests" ((PCons (PVar "kindText") (PCons (PVar "indexText") (PCons (PVar "nameText") (PCons (PVar "lineText") (PVar "rest")))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerField") (ELit (LString "kind"))) (EVar "kindText"))) (ELam ((PVar "kind")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerInt") (ELit (LString "test index"))) (EVar "indexText"))) (ELam ((PVar "index")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerField") (ELit (LString "name"))) (EVar "nameText"))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerInt") (ELit (LString "test line"))) (EVar "lineText"))) (ELam ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseEvalTestRequests") (EVar "rest"))) (ELam ((PVar "requests")) (EMatch (EVar "kind") (arm (PLit (LString "test")) () (EApp (EVar "Ok") (EBinOp "::" (EApp (EApp (EApp (EVar "EvalTestRequest") (EVar "index")) (EVar "name")) (EVar "line")) (EVar "requests")))) (arm (PLit (LString "example")) () (EApp (EVar "Ok") (EBinOp "::" (EApp (EApp (EApp (EVar "EvalExampleRequest") (EVar "index")) (EVar "name")) (EVar "line")) (EVar "requests")))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "unknown request kind ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "kind")))) (ELit (LString "")))))))))))))))))
(DFunDef false "parseEvalTestRequests" (PWild) (EApp (EVar "Err") (ELit (LString "test and example requests must be kind, index, name, line groups"))))
(DTypeSig false "parseWorkerInt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "parseWorkerInt" ((PVar "role") (PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerField") (EVar "role")) (EVar "text"))) (ELam ((PVar "field")) (EMatch (EApp (EVar "Int.parse") (EVar "field")) (arm (PCon "Some" (PVar "value")) () (EApp (EVar "Ok") (EVar "value"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "property request ")) (EApp (EVar "$core.display") (EVar "role"))) (ELit (LString " is not an integer: "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "field")))) (ELit (LString "")))))))))
(DTypeSig false "parseWorkerField" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "parseWorkerField" ((PVar "role") (PVar "text")) (EMatch (EApp (EVar "parseJson") (EVar "text")) (arm (PCon "Ok" (PVar "json")) () (EMatch (EApp (EVar "asString") (EVar "json")) (arm (PCon "Some" (PVar "field")) () (EApp (EVar "Ok") (EVar "field"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "property request ")) (EApp (EVar "$core.display") (EVar "role"))) (ELit (LString " is not a JSON string"))))))) (arm (PCon "Err" PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "property request ")) (EApp (EVar "$core.display") (EVar "role"))) (ELit (LString " is not a JSON string")))))))
(DTypeSig false "runEvalWorker" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "runEvalWorker" ((PVar "target") (PVar "filterOpt") (PVar "requests")) (EBlock (DoLet false false (PVar "nonce") (EApp (EVar "startEvalPropWorker") (ELit LUnit))) (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "stdlibDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib")))) (DoExpr (EMatch (EApp (EVar "readPreludeSources") (EVar "stdlibDir")) (arm (PCon "Err" (PVar "message")) () (EApp (EVar "evalWorkerDie") (EBinOp "++" (EBinOp "++" (ELit (LString "could not read the prelude: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "inputs")) () (EMatch (EApp (EVar "readSource") (EVar "target")) (arm (PCon "Err" (PVar "message")) () (EApp (EVar "evalWorkerDie") (EBinOp "++" (EBinOp "++" (ELit (LString "could not read worker target: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "source")) () (EMatch (EApp (EVar "parseTargetResult") (EVar "source")) (arm (PCon "Err" PWild) () (EApp (EVar "evalWorkerDie") (ELit (LString "could not parse worker target")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "parsed") (EApp (EApp (EApp (EVar "parsedTarget") (EVar "stdlibDir")) (EVar "target")) (EVar "source"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "runEvalWorkerSource") (EVar "parsed")) (EVar "nonce")) (EVar "filterOpt")) (EVar "requests")) (EVar "inputs")))))))))))))
(DTypeSig false "evalWorkerDie" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "evalWorkerDie" ((PVar "message")) (ELet false PWild (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test --eval-worker: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))) (EApp (EVar "stageExit") (ELit (LInt 1)))))
(DTypeSig false "runEvalWorkerSource" (TyFun (TyCon "TestTarget") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "runEvalWorkerSource" ((PVar "target") (PVar "nonce") (PVar "filterOpt") (PVar "requests") (PVar "inputs")) (EBlock (DoExpr (EApp (EApp (EVar "holdTestPrelude") (EVar "False")) (EVar "inputs"))) (DoLet false false (PVar "prelude") (EApp (EVar "testPrelude") (EVar "inputs"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EFieldAccess (EVar "target") "path"))) (DoExpr (EIf (EApp (EApp (EVar "any") (EVar "isExampleRequest")) (EVar "requests")) (EBlock (DoLet false false (PVar "examples") (EApp (EApp (EVar "filterExamplesByName") (EVar "filterOpt")) (EApp (EVar "targetExamples") (EFieldAccess (EVar "target") "source")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "runExampleRequests") (EVar "nonce")) (EVar "prelude")) (EVar "target")) (EVar "examples")) (EVar "requests"))) (DoExpr (EApp (EVar "emitEvalPropEnd") (EVar "nonce")))) (EIf (EApp (EVar "hasUseDecls") (EFieldAccess (EVar "target") "decls")) (EBlock (DoLet false false (PVar "prepared") (EApp (EVar "prepareMulti") (ERecordCreate "MultiRequest" ((fa "prelude" (EVar "prelude")) (fa "target" (EVar "target")) (fa "treeUse" (EVar "TreesAsWritten")) (fa "examples" (EListLit)) (fa "stdlibTrees" (EVar "FromSource")) (fa "held" (ELam (PWild) (EVar "False"))))))) (DoExpr (EMatch (EVar "prepared") (arm (PCon "Err" (PVar "err")) () (EApp (EVar "evalWorkerDie") (EApp (EApp (EVar "gateRefusal") (EVar "target")) (EVar "err")))) (arm (PCon "Ok" (PTuple (PVar "work") PWild)) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "runEvalRequestRows") (EVar "nonce")) (EApp (EVar "work") (ELit LUnit))) (EVar "target")) (EVar "filterOpt")) (EVar "requests"))) (DoExpr (EApp (EVar "emitEvalPropEnd") (EVar "nonce")))))))) (EBlock (DoLet false false (PVar "trees") (EApp (EApp (EVar "prepareSingle") (EVar "prelude")) (EVar "target"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "runEvalRequestRows") (EVar "nonce")) (EApp (EVar "Ok") (EVar "trees"))) (EVar "target")) (EVar "filterOpt")) (EVar "requests"))) (DoExpr (EApp (EVar "emitEvalPropEnd") (EVar "nonce")))))))))
(DTypeSig false "runExampleRequests" (TyFun (TyCon "String") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "runExampleRequests" ((PVar "nonce") (PVar "prelude") (PVar "target") (PVar "examples") (PVar "requests")) (EMatch (EApp (EApp (EApp (EVar "exampleTrees") (EVar "prelude")) (EVar "target")) (EVar "examples")) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "evalWorkerDie") (EApp (EApp (EVar "gateRefusal") (EVar "target")) (EVar "err")))) (arm (PCon "Ok" (PTuple (PVar "trees") (PVar "batch"))) () (EBlock (DoLet false false (PVar "env") (EApp (EApp (EVar "exampleEnv") (EVar "trees")) (EVar "batch"))) (DoExpr (EApp (EVar "emitEvalPropPrepared") (EVar "nonce"))) (DoExpr (EApp (EVar "seedTestDraws") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "tag") (PVar "request"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitExampleRow") (EVar "nonce")) (EVar "tag")) (EVar "env")) (EVar "batch")) (EVar "request")))) (EApp (EVar "indexed") (EVar "requests"))))))))
(DTypeSig false "exampleTrees" (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyTuple (TyCon "DoctestTrees") (TyCon "DoctestBatch"))))))))
(DFunDef false "exampleTrees" ((PVar "prelude") (PVar "target") (PVar "examples")) (EIf (EApp (EVar "hasUseDecls") (EFieldAccess (EVar "target") "decls")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "work") (PVar "batch"))) (ETuple (EApp (EVar "DtPair") (EApp (EVar "work") (ELit LUnit))) (EVar "batch")))) (EApp (EVar "prepareMulti") (ERecordCreate "MultiRequest" ((fa "prelude" (EVar "prelude")) (fa "target" (EVar "target")) (fa "treeUse" (EVar "TreesWithExamples")) (fa "examples" (EVar "examples")) (fa "stdlibTrees" (EVar "FromShippedFiles")) (fa "held" (ELam (PWild) (EVar "False"))))))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PTuple (PVar "batch") (PVar "program")) (EApp (EApp (EApp (EVar "singleExamplesResolved") (EVar "prelude")) (EVar "target")) (EVar "examples"))) (DoExpr (EApp (EVar "Ok") (ETuple (EApp (EApp (EApp (EVar "DtSingle") (EVar "prelude")) (EVar "target")) (EVar "program")) (EVar "batch"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "emitExampleRow" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ExampleEnv")) (TyFun (TyCon "DoctestBatch") (TyFun (TyCon "EvalWorkerRequest") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "emitExampleRow" ((PVar "nonce") (PVar "tag") (PVar "env") (PVar "batch") (PCon "EvalExampleRequest" (PVar "index") (PVar "label") (PVar "line"))) (EBlock (DoExpr (EApp (EVar "resetOutput") (ELit LUnit))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "drop") (EVar "index")) (EFieldAccess (EVar "batch") "examples")) (EApp (EApp (EVar "drop") (EVar "index")) (EFieldAccess (EVar "batch") "bindings"))) (arm (PTuple (PCons (PVar "ex") PWild) (PCons (PVar "synth") PWild)) ((GBool (EBinOp "==" (EApp (EVar "exampleLine") (EVar "ex")) (EVar "line")))) (EBlock (DoLet false false (PVar "rendered") (EApp (EApp (EVar "andThen") (EVar "env")) (ELam ((PVar "e")) (EApp (EApp (EApp (EApp (EVar "renderOneExample") (EVar "e")) (EVar "synth")) (EVar "index")) (EVar "ex"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitEvalTestRow") (EVar "nonce")) (EVar "tag")) (EVar "label")) (EVar "line")) (EApp (EApp (EApp (EVar "judgeExample") (EVar "rendered")) (EVar "synth")) (EVar "ex")))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EVar "emitEvalTestRow") (EVar "nonce")) (EVar "tag")) (EVar "label")) (EVar "line")) (EApp (EVar "Errored") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the interpreter's child selected different examples than its parent: none at index ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "index")))) (ELit (LString ", line "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ""))))))))))
(DFunDef false "emitExampleRow" (PWild PWild PWild PWild PWild) (ELit LUnit))
(DTypeSig false "emitWorkerRuntimeRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "emitWorkerRuntimeRows" ((PVar "nonce") (PVar "requests") (PVar "detail")) (EApp (EApp (EVar "emitEvalPropRows") (EVar "nonce")) (EApp (EApp (EVar "workerRuntimeRows") (EVar "requests")) (EVar "detail"))))
(DTypeSig false "emitPlanErrorRows" (TyFun (TyCon "String") (TyFun (TyCon "PlanError") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "emitPlanErrorRows" ((PVar "nonce") (PVar "err") (PVar "requests")) (EApp (EApp (EVar "emitEvalPropRows") (EVar "nonce")) (EApp (EVar "preparedResults") (EApp (EApp (EVar "map") (EApp (EApp (EVar "preparedPlanError") (ELit (LString "eval"))) (EVar "err"))) (EVar "requests")))))
(DTypeSig false "runEvalRequestRows" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "runEvalRequestRows" ((PVar "nonce") (PVar "pair") (PVar "target") (PVar "filterOpt") (PVar "requests")) (EBlock (DoLet false false (PVar "props") (EApp (EVar "workerPropRequests") (EVar "requests"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "props")) (EApp (EApp (EApp (EApp (EVar "runEvalPropRows") (EVar "nonce")) (EVar "pair")) (EVar "target")) (EVar "props")) (ELit LUnit))) (DoExpr (EIf (EApp (EApp (EVar "any") (EVar "isTestRequest")) (EVar "requests")) (EApp (EApp (EApp (EApp (EApp (EVar "runEvalTestRows") (EVar "nonce")) (EVar "pair")) (EVar "target")) (EVar "filterOpt")) (EVar "requests")) (ELit LUnit)))))
(DTypeSig false "runEvalPropRows" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "runEvalPropRows" ((PVar "nonce") (PCon "Err" (PVar "message")) PWild (PVar "requests")) (EApp (EApp (EApp (EVar "emitWorkerRuntimeRows") (EVar "nonce")) (EVar "requests")) (EBinOp "++" (EBinOp "++" (ELit (LString "interpreter property worker could not prepare properties: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))))
(DFunDef false "runEvalPropRows" ((PVar "nonce") (PCon "Ok" (PVar "trees")) (PVar "target") (PVar "requests")) (EMatch (EApp (EApp (EApp (EVar "planProps") (EVar "target")) (EVar "trees")) (EVar "requests")) (arm (PCon "Err" (PVar "err")) () (EApp (EApp (EApp (EVar "emitPlanErrorRows") (EVar "nonce")) (EVar "err")) (EVar "requests"))) (arm (PCon "Ok" (PTuple (PVar "planEnv") (PVar "rows"))) () (EBlock (DoLet false false (PVar "plans") (EApp (EVar "preparedPlans") (EVar "rows"))) (DoExpr (EMatch (EApp (EApp (EVar "customPlansReachable") (EVar "planEnv")) (EVar "plans")) (arm (PList) () (EApp (EApp (EApp (EApp (EApp (EVar "runEvalPreparedRows") (EVar "nonce")) (EVar "planEnv")) (EListLit)) (EVar "rows")) (EVar "trees"))) (arm PWild () (EBinOp "|>" (EApp (EApp (EApp (EVar "validateHelperPlans") (EVar "planEnv")) (EVar "trees")) (EVar "plans")) (EApp (EApp (EApp (EVar "runValidatedEvalRequests") (EVar "nonce")) (EVar "target")) (EVar "requests"))))))))))
(DTypeSig false "runValidatedEvalRequests" (TyFun (TyCon "String") (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyCon "HelperValidation") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "runValidatedEvalRequests" ((PVar "nonce") (PVar "target") (PVar "requests") (PVar "validation")) (EMatch (EApp (EApp (EApp (EVar "planProps") (EVar "target")) (EFieldAccess (EVar "validation") "trees")) (EVar "requests")) (arm (PCon "Err" (PVar "err")) () (EApp (EApp (EApp (EVar "emitPlanErrorRows") (EVar "nonce")) (EVar "err")) (EVar "requests"))) (arm (PCon "Ok" (PTuple (PVar "planEnv") (PVar "planned"))) () (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EApp (EVar "rejectUnbridged") (EVar "planEnv")) (ELit (LString "eval"))) (EVar "validation")) (EVar "planned"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "runEvalPreparedRows") (EVar "nonce")) (EVar "planEnv")) (EFieldAccess (EVar "validation") "helpers")) (EVar "rows")) (EFieldAccess (EVar "validation") "trees")))))))
(DTypeSig false "runEvalPreparedRows" (TyFun (TyCon "String") (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyCon "PropHelper")) (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyFun (TyCon "ProgramTrees") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "runEvalPreparedRows" ((PVar "nonce") (PVar "env") (PVar "helpers") (PVar "rows") (PVar "trees")) (EApp (EApp (EVar "withRootEvalEnv") (EVar "trees")) (ELam ((PVar "evalEnv")) (EBlock (DoExpr (EApp (EVar "emitEvalPropPrepared") (EVar "nonce"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "streamPreparedPropRequests") (EVar "env")) (EVar "helpers")) (EVar "rows")) (EVar "evalEnv")) (EApp (EVar "programDecls") (EVar "trees"))) (EApp (EVar "emitEvalPropRow") (EVar "nonce"))))))))
(DTypeSig false "withRootEvalEnv" (TyFun (TyCon "ProgramTrees") (TyFun (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyRow ("IO") None))) (TyEffect ("IO") None (TyVar "a"))) (TyEffect ("IO") None (TyVar "a")))))
(DFunDef false "withRootEvalEnv" ((PVar "trees") (PVar "consume")) (EApp (EVar "consume") (EApp (EApp (EApp (EApp (EVar "evalModulesRootEvalEnvFacts") (EFieldAccess (EVar "trees") "facts")) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EFieldAccess (EVar "trees") "core")) (EFieldAccess (EVar "trees") "modules"))))
(DTypeSig false "programDecls" (TyFun (TyCon "ProgramTrees") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "programDecls" ((PVar "trees")) (EBinOp "++" (EFieldAccess (EVar "trees") "core") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EFieldAccess (EVar "trees") "modules"))))
(DTypeSig false "runEvalTestRows" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "runEvalTestRows" ((PVar "nonce") (PCon "Err" (PVar "message")) PWild PWild (PVar "requests")) (EBlock (DoExpr (EIf (EApp (EVar "markerOut") (EVar "requests")) (ELit LUnit) (EApp (EVar "emitEvalPropPrepared") (EVar "nonce")))) (DoExpr (EApp (EApp (EApp (EVar "emitTestRequestErrors") (EVar "nonce")) (EBinOp "++" (EBinOp "++" (ELit (LString "interpreter test worker could not prepare tests: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))) (EVar "requests")))))
(DFunDef false "runEvalTestRows" ((PVar "nonce") (PCon "Ok" (PVar "trees")) (PVar "target") (PVar "filterOpt") (PVar "requests")) (EApp (EApp (EVar "withRootEvalEnv") (EVar "trees")) (ELam ((PVar "evalEnv")) (EBlock (DoExpr (EIf (EApp (EVar "markerOut") (EVar "requests")) (ELit LUnit) (EApp (EVar "emitEvalPropPrepared") (EVar "nonce")))) (DoExpr (EApp (EVar "seedTestDraws") (ELit LUnit))) (DoLet false false (PVar "tests") (EApp (EApp (EApp (EVar "rootTestsOf") (EVar "filterOpt")) (EVar "target")) (EFieldAccess (EVar "trees") "modules"))) (DoLet false false (PVar "refused") (EApp (EApp (EApp (EVar "uncapableExternsEnv") (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "trees") "written") "runtime") (EApp (EVar "programDecls") (EVar "trees")))) (EVar "evalEnv")) (EVar "tests"))) (DoExpr (EMatch (EVar "refused") (arm (PList) () (EApp (EApp (EApp (EApp (EVar "runRequestedTests") (EVar "nonce")) (EVar "evalEnv")) (EVar "tests")) (EVar "requests"))) (arm (PVar "names") () (EApp (EApp (EApp (EVar "emitTestRequestErrors") (EVar "nonce")) (EApp (EApp (EVar "uncapableExternsMsg") (EFieldAccess (EVar "target") "path")) (EVar "names"))) (EVar "requests")))))))))
(DTypeSig false "markerOut" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyCon "Bool")))
(DFunDef false "markerOut" ((PVar "requests")) (EApp (EVar "isNonEmptyL") (EApp (EVar "workerPropRequests") (EVar "requests"))))
(DTypeSig false "seedTestDraws" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "seedTestDraws" (PWild) (EMatch (EApp (EApp (EVar "flatMap") (EVar "Int.parse")) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_SEED")))) (arm (PCon "Some" (PVar "seed")) () (EApp (EVar "seedRunRng") (EVar "seed"))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "runRequestedTests" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyRow ("IO") None))) (TyFun (TyApp (TyCon "List") (TyCon "NamedTest")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "runRequestedTests" ((PVar "nonce") (PVar "env") (PVar "tests") (PVar "requests0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ELit LUnit)) (clause ((PVar "tag") (PCons (PCon "EvalTestRequest" (PVar "index") (PVar "name") (PVar "line")) (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "drop") (EVar "index")) (EVar "tests")) (arm (PCons (PCon "NamedTest" (PVar "selectedName") (PVar "selectedLine") (PVar "body")) PWild) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "selectedName") (EVar "name")) (EBinOp "==" (EVar "selectedLine") (EVar "line"))))) (EBlock (DoExpr (EApp (EVar "resetOutput") (ELit LUnit))) (DoLet false false (PVar "result") (EApp (EApp (EVar "runOneTestEnv") (EVar "env")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitEvalTestRow") (EVar "nonce")) (EVar "tag")) (EVar "name")) (EVar "line")) (EApp (EApp (EApp (EVar "withPrinted") (EApp (EVar "readOutput") (ELit LUnit))) (ELit (LString ""))) (EVar "result")))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EVar "emitEvalTestRow") (EVar "nonce")) (EVar "tag")) (EVar "name")) (EVar "line")) (EApp (EVar "Errored") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "interpreter test worker selected different tests than its parent: no test ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "name")))) (ELit (LString " at index "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "index")))) (ELit (LString ", line "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString "")))))))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "tag") (ELit (LInt 1)))) (EVar "rest"))))) (clause ((PVar "tag") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "tag") (ELit (LInt 1)))) (EVar "rest"))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "requests0"))))
(DTypeSig false "emitTestRequestErrors" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "emitTestRequestErrors" ((PVar "nonce") (PVar "message") (PVar "requests0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ELit LUnit)) (clause ((PVar "tag") (PCons (PCon "EvalTestRequest" PWild (PVar "name") (PVar "line")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitEvalTestRow") (EVar "nonce")) (EVar "tag")) (EVar "name")) (EVar "line")) (EApp (EVar "Errored") (EVar "message")))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "tag") (ELit (LInt 1)))) (EVar "rest"))))) (clause ((PVar "tag") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "tag") (ELit (LInt 1)))) (EVar "rest"))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "requests0"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("tools" "target_parse") ((mem "TestTarget" false) (mem "parsedTarget" false) (mem "parseTargetResult" false) (mem "targetExamples" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "readSource" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("driver" "prelude_sources") ((mem "readPreludeSources" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("eval" "eval") ((mem "evalModulesRootEvalEnvFacts" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" false) (mem "EvalEnv" false))))
(DUse false (UseGroup ("eval" "abort") ((mem "currentEvalFile" false))))
(DUse false (UseGroup ("eval" "output") ((mem "readOutput" false) (mem "resetOutput" false))))
(DUse false (UseGroup ("eval" "random_externs") ((mem "seedRunRng" false))))
(DUse false (UseGroup ("eval" "externs") ((mem "testCapableExterns" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "ExResult" true) (mem "TestRow" true) (mem "withPrinted" false) (mem "Engine" true) (mem "DoctestBatch" false) (mem "Example" false) (mem "RunResult" false) (mem "exampleLabel" false) (mem "exampleLine" false) (mem "hasUseDecls" false) (mem "judgeExample" false) (mem "runResultOf" false))))
(DUse false (UseGroup ("tools" "test_doctests") ((mem "DoctestTrees" true) (mem "ExampleEnv" false) (mem "exampleEnv" false) (mem "renderOneExample" false))))
(DUse false (UseGroup ("tools" "prop_plan") ((mem "PlanEnv" false) (mem "PlanError" false) (mem "customPlansReachable" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "streamPreparedPropRequests" false) (mem "PreparedPropRequest" false) (mem "PropHelper" false) (mem "PropResult" true) (mem "PropStatus" true) (mem "PropFailureKind" true) (mem "PropRequest" true))))
(DUse false (UseGroup ("tools" "eval_props") ((mem "EvalWorkerRequest" true) (mem "EvalWorkerRows" true) (mem "emitEvalPropPrepared" false) (mem "emitEvalPropRow" false) (mem "emitEvalTestRow" false) (mem "emitEvalPropRows" false) (mem "emitEvalPropEnd" false) (mem "decodeEvalPropRows" false) (mem "decodeEvalPropPrefix" false) (mem "startEvalPropWorker" false) (mem "takeEvalPropBootstrap" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "abortLine" false) (mem "testSeedRef" false) (mem "timedOutText" false))))
(DUse false (UseGroup ("tools" "probe_watch") ((mem "WatchFrom" true) (mem "runWatched" false))))
(DUse false (UseGroup ("tools" "test_pins") ((mem "TargetPins" false))))
(DUse false (UseGroup ("tools" "test_runner") ((mem "NamedTest" true) (mem "runOneTestEnv" false) (mem "uncapableExternsEnv" false))))
(DUse false (UseGroup ("support" "util") ((mem "isNonEmptyL" false) (mem "joinNl" false) (mem "splitNl" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "joinPath" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "forwardStageLines" false) (mem "stageExit" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "asString" false) (mem "parse" false "parseJson") (mem "render" false))))
(DUse false (UseGroup ("args") ((mem "Args" true))))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "dieMsg" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "indexed" false) (mem "zipWith" false))))
(DUse false (UseGroup ("string") ((mem "splitOnce" false) (mem "startsWith" false) (mem "trimAscii" false))))
(DUse false (UseGroup ("tools" "test_decls") ((mem "rootTestsOf" false) (mem "uncapableExternsMsg" false))))
(DUse false (UseGroup ("tools" "test_gate") ((mem "TestReportError" false) (mem "gateRefusal" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "PhaseScope" true) (mem "TestOptions" false) (mem "hasInterpEngine" false))))
(DUse false (UseGroup ("tools" "test_props") ((mem "HelperValidation" false) (mem "helperProtocolResult" false) (mem "planProps" false) (mem "preparedPlanError" false) (mem "preparedPlans" false) (mem "preparedResults" false) (mem "rejectUnbridged" false) (mem "validateHelperPlans" false))))
(DUse false (UseGroup ("tools" "test_selection") ((mem "filterExamplesByName" false) (mem "propRequestsFor" false))))
(DUse false (UseGroup ("tools" "test_trees") ((mem "MultiRequest" true) (mem "ProgramTrees" false) (mem "StdlibTrees" true) (mem "TestPrelude" false) (mem "TreeUse" true) (mem "holdTestPrelude" false) (mem "prepareMulti" false) (mem "prepareSingle" false) (mem "singleExamplesResolved" false) (mem "testPrelude" false))))
(DUse false (UseAlias ("int") "Int"))
(DTypeSig true "evalWorkerFor" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyEffect ("IO") None (TyCon "EvalWorkerRows"))))))))
(DFunDef false "evalWorkerFor" (PWild PWild PWild PWild (PCon "Err" PWild)) (EApp (EApp (EVar "EvalWorkerRows") (EListLit)) (EListLit)))
(DFunDef false "evalWorkerFor" ((PVar "options") (PVar "prelude") (PVar "target") (PVar "pins") (PCon "Ok" (PVar "trees"))) (EIf (EApp (EVar "not") (EApp (EVar "hasInterpEngine") (EFieldAccess (EVar "options") "engines"))) (EApp (EApp (EVar "EvalWorkerRows") (EListLit)) (EListLit)) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EFieldAccess (EVar "prelude") "inputs") "pnStdlibDir")) (DoLet false false (PVar "props") (EApp (EApp (EApp (EApp (EVar "propRequestsFor") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "EngInterp"))) (DoLet false false (PVar "tests") (EMatch (EFieldAccess (EVar "options") "phases") (arm (PCon "PropsAndTests") () (EApp (EApp (EApp (EVar "rootTestsOf") (EFieldAccess (EVar "options") "filter")) (EVar "target")) (EFieldAccess (EVar "trees") "modules"))) (arm (PCon "PropsOnly") () (EListLit)))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "superviseEvalWorker") (EApp (EVar "propWorkerCli") (EVar "stdlibDir"))) (EApp (EVar "dirOf") (EVar "stdlibDir"))) (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "options") "filter")) (EApp (EApp (EVar "evalWorkerRequests") (EVar "props")) (EVar "tests"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "interpretedDoctests" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyCon "RunResult")))))))
(DFunDef false "interpretedDoctests" ((PVar "options") (PVar "prelude") (PVar "target") (PVar "batch")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EFieldAccess (EVar "prelude") "inputs") "pnStdlibDir")) (DoLet false false (PVar "requests") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "index") (PVar "ex"))) (EApp (EApp (EApp (EVar "EvalExampleRequest") (EMethodRef "index")) (EApp (EVar "exampleLabel") (EVar "ex"))) (EApp (EVar "exampleLine") (EVar "ex"))))) (EApp (EVar "indexed") (EFieldAccess (EVar "batch") "examples")))) (DoLet false false (PCon "EvalWorkerRows" PWild (PVar "rows")) (EApp (EApp (EApp (EApp (EApp (EVar "superviseEvalWorker") (EApp (EVar "propWorkerCli") (EVar "stdlibDir"))) (EApp (EVar "dirOf") (EVar "stdlibDir"))) (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "options") "filter")) (EVar "requests"))) (DoExpr (EApp (EVar "runResultOf") (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "ex") (PVar "row")) (ETuple (EVar "ex") (EFieldAccess (EVar "row") "result")))) (EFieldAccess (EVar "batch") "examples")) (EVar "rows"))))))
(DTypeSig false "propWorkerCli" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "propWorkerCli" ((PVar "stdlibDir")) (EMatch (EUnOp "!" (EVar "testSeedRef")) (arm (PCon "Some" PWild) () (EApp (EVar "executablePath") (ELit LUnit))) (arm (PCon "None") () (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "stdlibDir"))) (ELit (LString "medaka"))))))
(DTypeSig false "appendWorkerRows" (TyFun (TyCon "EvalWorkerRows") (TyFun (TyCon "EvalWorkerRows") (TyCon "EvalWorkerRows"))))
(DFunDef false "appendWorkerRows" ((PCon "EvalWorkerRows" (PVar "props") (PVar "tests")) (PCon "EvalWorkerRows" (PVar "moreProps") (PVar "moreTests"))) (EApp (EApp (EVar "EvalWorkerRows") (EBinOp "++" (EVar "props") (EVar "moreProps"))) (EBinOp "++" (EVar "tests") (EVar "moreTests"))))
(DTypeSig false "evalWorkerRequests" (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyApp (TyCon "List") (TyCon "NamedTest")) (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")))))
(DFunDef false "evalWorkerRequests" ((PVar "props") (PVar "tests")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "EvalPropRequest")) (EVar "props")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "indexedTest")) (EMatch (EVar "indexedTest") (arm (PTuple (PVar "index") (PVar "t")) () (EApp (EApp (EApp (EVar "EvalTestRequest") (EMethodRef "index")) (EFieldAccess (EVar "t") "name")) (EFieldAccess (EVar "t") "line")))))) (EApp (EVar "indexed") (EVar "tests")))))
(DTypeSig false "superviseEvalWorker" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "EvalWorkerRows"))))))))
(DFunDef false "superviseEvalWorker" ((PVar "medaka") (PVar "root") (PVar "target") (PVar "filterOpt") (PVar "requests0")) (ELetGroup ((lgb "run" (clause ((PList)) (EApp (EApp (EVar "EvalWorkerRows") (EListLit)) (EListLit))) (clause ((PVar "requests")) (EBlock (DoLet false false (PVar "argv") (EBinOp "++" (EListLit (ELit (LString "test")) (ELit (LString "--eval-worker"))) (EApp (EApp (EApp (EVar "workerPositionals") (EVar "target")) (EVar "filterOpt")) (EVar "requests")))) (DoLet false false (PVar "words") (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_ROOT=")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ""))) (EVar "medaka")) (EVar "argv"))) (DoExpr (EMatch (EApp (EApp (EVar "runWatched") (EVar "FromFirstMark")) (EVar "words")) (arm (PCon "Err" (PVar "message")) () (EApp (EApp (EApp (EVar "workerRuntimeRequestRows") (EVar "requests")) (EBinOp "++" (EBinOp "++" (ELit (LString "could not start interpreter property worker: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))) (EBinOp "++" (EBinOp "++" (ELit (LString "could not start interpreter test worker: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "stdout") (PVar "workerErr"))) () (EBlock (DoLet false false (PVar "stderr") (EApp (EVar "forwardStageLines") (EVar "workerErr"))) (DoLet false false (PVar "quoted") (EApp (EVar "abortLine") (EApp (EVar "splitNl") (EVar "stderr")))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (EVar "isTestRequest")) (EVar "requests")) (EApp (EVar "ePutStr") (EVar "stderr")) (ELit LUnit))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (EVar "isExampleRequest")) (EVar "requests")) (EApp (EVar "ePutStr") (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "l")) (EBinOp "/=" (EApp (EVar "trimAscii") (EVar "l")) (EVar "quoted")))) (EApp (EVar "splitNl") (EVar "stderr"))))) (ELit LUnit))) (DoLet false false (PVar "propDetail") (EApp (EApp (EApp (EVar "workerAbortDetail") (ELit (LString "interpreter property worker batch aborted"))) (EVar "code")) (EVar "stderr"))) (DoLet false false (PVar "testDetail") (EIf (EApp (EApp (EDictApp "any") (EVar "isExampleRequest")) (EVar "requests")) (EApp (EApp (EApp (EVar "workerAbortDetail") (ELit (LString "the interpreter stopped"))) (EVar "code")) (EVar "stderr")) (EApp (EApp (EApp (EVar "workerAbortDetail") (ELit (LString "interpreter test worker aborted"))) (EVar "code")) (EVar "stderr")))) (DoExpr (EMatch (EApp (EVar "takeEvalPropBootstrap") (EVar "stdout")) (arm (PCon "Err" (PVar "message")) () (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (EApp (EApp (EVar "workerProtocolRows") (EVar "requests")) (EVar "message")) (EApp (EApp (EApp (EVar "workerRuntimeRequestRows") (EVar "requests")) (EVar "propDetail")) (EVar "testDetail")))) (arm (PCon "Ok" (PTuple (PVar "nonce") (PVar "transcript"))) () (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (EBlock (DoLet false false (PVar "decoded") (EApp (EApp (EApp (EVar "decodeEvalPropRows") (EVar "nonce")) (EVar "requests")) (EVar "transcript"))) (DoExpr (EMatch (EVar "decoded") (arm (PCon "Ok" (PVar "rows")) () (EVar "rows")) (arm (PCon "Err" (PVar "message")) () (EApp (EApp (EVar "workerProtocolRows") (EVar "requests")) (EVar "message")))))) (EBlock (DoLet false false (PTuple (PVar "decided") (PVar "later")) (EApp (EApp (EApp (EApp (EVar "attributeEvalAbort") (EVar "requests")) (EVar "propDetail")) (EVar "testDetail")) (EApp (EApp (EApp (EVar "decodeEvalPropPrefix") (EVar "nonce")) (EVar "requests")) (EVar "transcript")))) (DoExpr (EApp (EApp (EVar "appendWorkerRows") (EVar "decided")) (EApp (EVar "run") (EVar "later"))))))))))))))))) (EApp (EVar "run") (EVar "requests0"))))
(DTypeSig false "attributeEvalAbort" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "EvalWorkerRows")) (TyTuple (TyCon "EvalWorkerRows") (TyApp (TyCon "List") (TyCon "EvalWorkerRequest"))))))))
(DFunDef false "attributeEvalAbort" ((PVar "requests") (PVar "propDetail") (PVar "testDetail") (PCon "None")) (ETuple (EApp (EApp (EApp (EVar "workerRuntimeRequestRows") (EVar "requests")) (EVar "propDetail")) (EVar "testDetail")) (EListLit)))
(DFunDef false "attributeEvalAbort" ((PVar "requests") (PVar "propDetail") (PVar "testDetail") (PCon "Some" (PAs "finished" (PCon "EvalWorkerRows" (PVar "props") (PVar "tests"))))) (EMatch (EApp (EApp (EVar "drop") (EBinOp "+" (EApp (EMethodRef "length") (EVar "props")) (EApp (EMethodRef "length") (EVar "tests")))) (EVar "requests")) (arm (PList) () (ETuple (EApp (EApp (EApp (EVar "workerRuntimeRequestRows") (EVar "requests")) (EVar "propDetail")) (EVar "testDetail")) (EListLit))) (arm (PCons (PVar "culprit") (PVar "later")) () (ETuple (EApp (EApp (EVar "appendWorkerRows") (EVar "finished")) (EApp (EApp (EApp (EVar "workerRuntimeRequestRows") (EListLit (EVar "culprit"))) (EVar "propDetail")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "timed out: "))) (EVar "testDetail")) (EVar "testDetail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "testDetail"))) (ELit (LString "; the abort happened while this "))) (EApp (EVar "$core.display") (EApp (EVar "requestNoun") (EVar "culprit")))) (ELit (LString " was running")))))) (EVar "later")))))
(DTypeSig false "workerAbortDetail" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "workerAbortDetail" ((PVar "summary") (PVar "code") (PVar "stderr")) (EBlock (DoLet false false (PVar "quoted") (EApp (EVar "abortLine") (EApp (EVar "splitNl") (EVar "stderr")))) (DoExpr (EMatch (EApp (EApp (EVar "splitOnce") (ELit (LString "[E-PANIC]: unbound identifier: "))) (EVar "quoted")) (arm (PCon "Some" (PTuple PWild (PVar "name"))) () (EBinOp "++" (EBinOp "++" (ELit (LString "the interpreter does not provide the extern `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`, which the run reached; `medaka test --engines native` compiles it")))) (arm (PCon "None") () (EMatch (EApp (EVar "timedOutText") (EVar "quoted")) (arm (PCon "Some" (PVar "text")) () (EVar "text")) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "summary"))) (ELit (LString " (exit "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ")"))) (EIf (EBinOp "==" (EVar "quoted") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString " — ")) (EApp (EVar "$core.display") (EVar "quoted"))) (ELit (LString ""))))))))))))
(DTypeSig false "requestNoun" (TyFun (TyCon "EvalWorkerRequest") (TyCon "String")))
(DFunDef false "requestNoun" ((PCon "EvalExampleRequest" PWild PWild PWild)) (ELit (LString "example")))
(DFunDef false "requestNoun" (PWild) (ELit (LString "test")))
(DTypeSig false "workerPositionals" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "workerPositionals" ((PVar "target") (PVar "filterOpt") (PVar "requests")) (EBinOp "::" (EVar "target") (EBinOp "::" (EApp (EVar "render") (EApp (EApp (EVar "optionOr") (EVar "JNull")) (EApp (EApp (EMethodRef "map") (EVar "JString")) (EVar "filterOpt")))) (EBinOp "::" (EApp (EVar "render") (EApp (EVar "JString") (EApp (EVar "intToString") (EApp (EMethodRef "length") (EApp (EVar "workerPropRequests") (EVar "requests")))))) (EApp (EVar "workerRequestPositionals") (EVar "requests"))))))
(DTypeSig false "workerRequestPositionals" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "workerRequestPositionals" ((PList)) (EListLit))
(DFunDef false "workerRequestPositionals" ((PCons (PCon "EvalPropRequest" (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases"))) (PVar "rest"))) (EBinOp "::" (EApp (EVar "render") (EApp (EVar "JString") (EVar "name"))) (EBinOp "::" (EApp (EVar "render") (EApp (EVar "JString") (EApp (EVar "intToString") (EVar "seed")))) (EBinOp "::" (EApp (EVar "render") (EApp (EVar "JString") (EApp (EVar "intToString") (EVar "cases")))) (EApp (EVar "workerRequestPositionals") (EVar "rest"))))))
(DFunDef false "workerRequestPositionals" ((PCons (PCon "EvalTestRequest" (PVar "index") (PVar "name") (PVar "line")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "placedPositionals") (ELit (LString "test"))) (EMethodRef "index")) (EVar "name")) (EVar "line")) (EApp (EVar "workerRequestPositionals") (EVar "rest"))))
(DFunDef false "workerRequestPositionals" ((PCons (PCon "EvalExampleRequest" (PVar "index") (PVar "label") (PVar "line")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "placedPositionals") (ELit (LString "example"))) (EMethodRef "index")) (EVar "label")) (EVar "line")) (EApp (EVar "workerRequestPositionals") (EVar "rest"))))
(DTypeSig false "placedPositionals" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "placedPositionals" ((PVar "kind") (PVar "index") (PVar "name") (PVar "line")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "field")) (EApp (EVar "render") (EApp (EVar "JString") (EVar "field"))))) (EListLit (EVar "kind") (EApp (EVar "intToString") (EMethodRef "index")) (EVar "name") (EApp (EVar "intToString") (EVar "line")))))
(DTypeSig false "workerPropRequests" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyApp (TyCon "List") (TyCon "PropRequest"))))
(DFunDef false "workerPropRequests" () (EApp (EMethodRef "filterMap") (ELam ((PVar "request")) (EMatch (EVar "request") (arm (PCon "EvalPropRequest" (PVar "propRequest")) () (EApp (EVar "Some") (EVar "propRequest"))) (arm PWild () (EVar "None"))))))
(DTypeSig false "isTestRequest" (TyFun (TyCon "EvalWorkerRequest") (TyCon "Bool")))
(DFunDef false "isTestRequest" ((PCon "EvalTestRequest" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isTestRequest" (PWild) (EVar "False"))
(DTypeSig false "isExampleRequest" (TyFun (TyCon "EvalWorkerRequest") (TyCon "Bool")))
(DFunDef false "isExampleRequest" ((PCon "EvalExampleRequest" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isExampleRequest" (PWild) (EVar "False"))
(DTypeSig false "erroredTestRows" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "TestRow")))))
(DFunDef false "erroredTestRows" ((PVar "requests") (PVar "message")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "request")) (EMatch (EVar "request") (arm (PCon "EvalTestRequest" PWild (PVar "name") (PVar "line")) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "TestRow") (EVar "name")) (EVar "line")) (EApp (EVar "Errored") (EVar "message"))))) (arm (PCon "EvalExampleRequest" PWild (PVar "label") (PVar "line")) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "TestRow") (EVar "label")) (EVar "line")) (EApp (EVar "Errored") (EVar "message"))))) (arm (PCon "EvalPropRequest" PWild) () (EVar "None"))))) (EVar "requests")))
(DTypeSig false "workerRuntimeRows" (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "PropResult")))))
(DFunDef false "workerRuntimeRows" ((PList) PWild) (EListLit))
(DFunDef false "workerRuntimeRows" ((PCons (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases")) (PVar "rest")) (PVar "message")) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (ELit (LString "eval"))) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropRuntimeError"))) (EVar "message")) (EVar "seed")) (EVar "cases")) (EApp (EApp (EVar "workerRuntimeRows") (EVar "rest")) (EVar "message"))))
(DTypeSig false "workerRuntimeRequestRows" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "EvalWorkerRows")))))
(DFunDef false "workerRuntimeRequestRows" ((PVar "requests") (PVar "propDetail") (PVar "testDetail")) (EApp (EApp (EVar "EvalWorkerRows") (EApp (EApp (EVar "workerRuntimeRows") (EApp (EVar "workerPropRequests") (EVar "requests"))) (EVar "propDetail"))) (EApp (EApp (EVar "erroredTestRows") (EVar "requests")) (EVar "testDetail"))))
(DTypeSig false "workerProtocolRows" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyFun (TyCon "String") (TyCon "EvalWorkerRows"))))
(DFunDef false "workerProtocolRows" ((PVar "requests") (PVar "message")) (EApp (EApp (EVar "EvalWorkerRows") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "helperProtocolResult") (ELit (LString "eval"))) (EVar "message"))) (EApp (EVar "workerPropRequests") (EVar "requests")))) (EApp (EApp (EVar "erroredTestRows") (EVar "requests")) (EVar "message"))))
(DTypeSig true "runEvalWorkerCmd" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runEvalWorkerCmd" ((PVar "a")) (EMatch (EApp (EVar "parseEvalWorkerPositionals") (EFieldAccess (EVar "a") "positionals")) (arm (PCon "Err" (PVar "message")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test --eval-worker: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "target") (PVar "filterOpt") (PVar "requests"))) () (EApp (EApp (EApp (EVar "runEvalWorker") (EVar "target")) (EVar "filterOpt")) (EVar "requests")))))
(DTypeSig false "parseEvalWorkerPositionals" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyCon "EvalWorkerRequest"))))))
(DFunDef false "parseEvalWorkerPositionals" ((PCons (PVar "target") (PCons (PVar "filterText") (PCons (PVar "countText") (PVar "fields"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseWorkerFilter") (EVar "filterText"))) (ELam ((PVar "filterOpt")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerInt") (ELit (LString "property count"))) (EVar "countText"))) (ELam ((PVar "count")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseEvalWorkerRequests") (EDictApp "count")) (EVar "fields"))) (ELam ((PVar "requests")) (EApp (EVar "Ok") (ETuple (EVar "target") (EVar "filterOpt") (EVar "requests"))))))))))
(DFunDef false "parseEvalWorkerPositionals" (PWild) (EApp (EVar "Err") (ELit (LString "expected a target, a filter, a property count and the requests"))))
(DTypeSig false "parseWorkerFilter" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "parseWorkerFilter" ((PVar "text")) (EMatch (EApp (EVar "parseJson") (EVar "text")) (arm (PCon "Ok" (PCon "JNull")) () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "Ok" (PCon "JString" (PVar "filter"))) () (EApp (EVar "Ok") (EApp (EVar "Some") (EMethodRef "filter")))) (arm PWild () (EApp (EVar "Err") (ELit (LString "the filter is not a JSON string or null"))))))
(DTypeSig false "parseEvalWorkerRequests" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "EvalWorkerRequest"))))))
(DFunDef false "parseEvalWorkerRequests" ((PLit (LInt 0)) (PVar "fields")) (EApp (EVar "parseEvalTestRequests") (EVar "fields")))
(DFunDef false "parseEvalWorkerRequests" ((PVar "count") (PCons (PVar "nameText") (PCons (PVar "seedText") (PCons (PVar "casesText") (PVar "rest"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerField") (ELit (LString "name"))) (EVar "nameText"))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerInt") (ELit (LString "seed"))) (EVar "seedText"))) (ELam ((PVar "seed")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerInt") (ELit (LString "cases"))) (EVar "casesText"))) (ELam ((PVar "cases")) (EIf (EBinOp "<=" (EVar "cases") (ELit (LInt 0))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "property request ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "name")))) (ELit (LString " has a non-positive case budget")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseEvalWorkerRequests") (EBinOp "-" (EDictApp "count") (ELit (LInt 1)))) (EVar "rest"))) (ELam ((PVar "requests")) (EApp (EVar "Ok") (EBinOp "::" (EApp (EVar "EvalPropRequest") (EApp (EApp (EApp (EVar "PropRequest") (EVar "name")) (EVar "seed")) (EVar "cases"))) (EVar "requests")))))))))))))
(DFunDef false "parseEvalWorkerRequests" (PWild PWild) (EApp (EVar "Err") (ELit (LString "property requests must be name, seed, cases triples"))))
(DTypeSig false "parseEvalTestRequests" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")))))
(DFunDef false "parseEvalTestRequests" ((PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "parseEvalTestRequests" ((PCons (PVar "kindText") (PCons (PVar "indexText") (PCons (PVar "nameText") (PCons (PVar "lineText") (PVar "rest")))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerField") (ELit (LString "kind"))) (EVar "kindText"))) (ELam ((PVar "kind")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerInt") (ELit (LString "test index"))) (EVar "indexText"))) (ELam ((PVar "index")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerField") (ELit (LString "name"))) (EVar "nameText"))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerInt") (ELit (LString "test line"))) (EVar "lineText"))) (ELam ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseEvalTestRequests") (EVar "rest"))) (ELam ((PVar "requests")) (EMatch (EVar "kind") (arm (PLit (LString "test")) () (EApp (EVar "Ok") (EBinOp "::" (EApp (EApp (EApp (EVar "EvalTestRequest") (EMethodRef "index")) (EVar "name")) (EVar "line")) (EVar "requests")))) (arm (PLit (LString "example")) () (EApp (EVar "Ok") (EBinOp "::" (EApp (EApp (EApp (EVar "EvalExampleRequest") (EMethodRef "index")) (EVar "name")) (EVar "line")) (EVar "requests")))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "unknown request kind ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "kind")))) (ELit (LString "")))))))))))))))))
(DFunDef false "parseEvalTestRequests" (PWild) (EApp (EVar "Err") (ELit (LString "test and example requests must be kind, index, name, line groups"))))
(DTypeSig false "parseWorkerInt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "parseWorkerInt" ((PVar "role") (PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerField") (EVar "role")) (EVar "text"))) (ELam ((PVar "field")) (EMatch (EApp (EVar "Int.parse") (EVar "field")) (arm (PCon "Some" (PVar "value")) () (EApp (EVar "Ok") (EVar "value"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "property request ")) (EApp (EVar "$core.display") (EVar "role"))) (ELit (LString " is not an integer: "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "field")))) (ELit (LString "")))))))))
(DTypeSig false "parseWorkerField" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "parseWorkerField" ((PVar "role") (PVar "text")) (EMatch (EApp (EVar "parseJson") (EVar "text")) (arm (PCon "Ok" (PVar "json")) () (EMatch (EApp (EVar "asString") (EVar "json")) (arm (PCon "Some" (PVar "field")) () (EApp (EVar "Ok") (EVar "field"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "property request ")) (EApp (EVar "$core.display") (EVar "role"))) (ELit (LString " is not a JSON string"))))))) (arm (PCon "Err" PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "property request ")) (EApp (EVar "$core.display") (EVar "role"))) (ELit (LString " is not a JSON string")))))))
(DTypeSig false "runEvalWorker" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "runEvalWorker" ((PVar "target") (PVar "filterOpt") (PVar "requests")) (EBlock (DoLet false false (PVar "nonce") (EApp (EVar "startEvalPropWorker") (ELit LUnit))) (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "stdlibDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib")))) (DoExpr (EMatch (EApp (EVar "readPreludeSources") (EVar "stdlibDir")) (arm (PCon "Err" (PVar "message")) () (EApp (EVar "evalWorkerDie") (EBinOp "++" (EBinOp "++" (ELit (LString "could not read the prelude: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "inputs")) () (EMatch (EApp (EVar "readSource") (EVar "target")) (arm (PCon "Err" (PVar "message")) () (EApp (EVar "evalWorkerDie") (EBinOp "++" (EBinOp "++" (ELit (LString "could not read worker target: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "source")) () (EMatch (EApp (EVar "parseTargetResult") (EVar "source")) (arm (PCon "Err" PWild) () (EApp (EVar "evalWorkerDie") (ELit (LString "could not parse worker target")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "parsed") (EApp (EApp (EApp (EVar "parsedTarget") (EVar "stdlibDir")) (EVar "target")) (EVar "source"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "runEvalWorkerSource") (EVar "parsed")) (EVar "nonce")) (EVar "filterOpt")) (EVar "requests")) (EVar "inputs")))))))))))))
(DTypeSig false "evalWorkerDie" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "evalWorkerDie" ((PVar "message")) (ELet false PWild (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test --eval-worker: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))) (EApp (EVar "stageExit") (ELit (LInt 1)))))
(DTypeSig false "runEvalWorkerSource" (TyFun (TyCon "TestTarget") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "runEvalWorkerSource" ((PVar "target") (PVar "nonce") (PVar "filterOpt") (PVar "requests") (PVar "inputs")) (EBlock (DoExpr (EApp (EApp (EVar "holdTestPrelude") (EVar "False")) (EVar "inputs"))) (DoLet false false (PVar "prelude") (EApp (EVar "testPrelude") (EVar "inputs"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EFieldAccess (EVar "target") "path"))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (EVar "isExampleRequest")) (EVar "requests")) (EBlock (DoLet false false (PVar "examples") (EApp (EApp (EVar "filterExamplesByName") (EVar "filterOpt")) (EApp (EVar "targetExamples") (EFieldAccess (EVar "target") "source")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "runExampleRequests") (EVar "nonce")) (EVar "prelude")) (EVar "target")) (EVar "examples")) (EVar "requests"))) (DoExpr (EApp (EVar "emitEvalPropEnd") (EVar "nonce")))) (EIf (EApp (EVar "hasUseDecls") (EFieldAccess (EVar "target") "decls")) (EBlock (DoLet false false (PVar "prepared") (EApp (EVar "prepareMulti") (ERecordCreate "MultiRequest" ((fa "prelude" (EVar "prelude")) (fa "target" (EVar "target")) (fa "treeUse" (EVar "TreesAsWritten")) (fa "examples" (EListLit)) (fa "stdlibTrees" (EVar "FromSource")) (fa "held" (ELam (PWild) (EVar "False"))))))) (DoExpr (EMatch (EVar "prepared") (arm (PCon "Err" (PVar "err")) () (EApp (EVar "evalWorkerDie") (EApp (EApp (EVar "gateRefusal") (EVar "target")) (EVar "err")))) (arm (PCon "Ok" (PTuple (PVar "work") PWild)) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "runEvalRequestRows") (EVar "nonce")) (EApp (EVar "work") (ELit LUnit))) (EVar "target")) (EVar "filterOpt")) (EVar "requests"))) (DoExpr (EApp (EVar "emitEvalPropEnd") (EVar "nonce")))))))) (EBlock (DoLet false false (PVar "trees") (EApp (EApp (EVar "prepareSingle") (EVar "prelude")) (EVar "target"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "runEvalRequestRows") (EVar "nonce")) (EApp (EVar "Ok") (EVar "trees"))) (EVar "target")) (EVar "filterOpt")) (EVar "requests"))) (DoExpr (EApp (EVar "emitEvalPropEnd") (EVar "nonce")))))))))
(DTypeSig false "runExampleRequests" (TyFun (TyCon "String") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "runExampleRequests" ((PVar "nonce") (PVar "prelude") (PVar "target") (PVar "examples") (PVar "requests")) (EMatch (EApp (EApp (EApp (EVar "exampleTrees") (EVar "prelude")) (EVar "target")) (EVar "examples")) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "evalWorkerDie") (EApp (EApp (EVar "gateRefusal") (EVar "target")) (EVar "err")))) (arm (PCon "Ok" (PTuple (PVar "trees") (PVar "batch"))) () (EBlock (DoLet false false (PVar "env") (EApp (EApp (EVar "exampleEnv") (EVar "trees")) (EVar "batch"))) (DoExpr (EApp (EVar "emitEvalPropPrepared") (EVar "nonce"))) (DoExpr (EApp (EVar "seedTestDraws") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "tag") (PVar "request"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitExampleRow") (EVar "nonce")) (EVar "tag")) (EVar "env")) (EVar "batch")) (EVar "request")))) (EApp (EVar "indexed") (EVar "requests"))))))))
(DTypeSig false "exampleTrees" (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyTuple (TyCon "DoctestTrees") (TyCon "DoctestBatch"))))))))
(DFunDef false "exampleTrees" ((PVar "prelude") (PVar "target") (PVar "examples")) (EIf (EApp (EVar "hasUseDecls") (EFieldAccess (EVar "target") "decls")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "work") (PVar "batch"))) (ETuple (EApp (EVar "DtPair") (EApp (EVar "work") (ELit LUnit))) (EVar "batch")))) (EApp (EVar "prepareMulti") (ERecordCreate "MultiRequest" ((fa "prelude" (EVar "prelude")) (fa "target" (EVar "target")) (fa "treeUse" (EVar "TreesWithExamples")) (fa "examples" (EVar "examples")) (fa "stdlibTrees" (EVar "FromShippedFiles")) (fa "held" (ELam (PWild) (EVar "False"))))))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PTuple (PVar "batch") (PVar "program")) (EApp (EApp (EApp (EVar "singleExamplesResolved") (EVar "prelude")) (EVar "target")) (EVar "examples"))) (DoExpr (EApp (EVar "Ok") (ETuple (EApp (EApp (EApp (EVar "DtSingle") (EVar "prelude")) (EVar "target")) (EVar "program")) (EVar "batch"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "emitExampleRow" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ExampleEnv")) (TyFun (TyCon "DoctestBatch") (TyFun (TyCon "EvalWorkerRequest") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "emitExampleRow" ((PVar "nonce") (PVar "tag") (PVar "env") (PVar "batch") (PCon "EvalExampleRequest" (PVar "index") (PVar "label") (PVar "line"))) (EBlock (DoExpr (EApp (EVar "resetOutput") (ELit LUnit))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "drop") (EMethodRef "index")) (EFieldAccess (EVar "batch") "examples")) (EApp (EApp (EVar "drop") (EMethodRef "index")) (EFieldAccess (EVar "batch") "bindings"))) (arm (PTuple (PCons (PVar "ex") PWild) (PCons (PVar "synth") PWild)) ((GBool (EBinOp "==" (EApp (EVar "exampleLine") (EVar "ex")) (EVar "line")))) (EBlock (DoLet false false (PVar "rendered") (EApp (EApp (EMethodRef "andThen") (EVar "env")) (ELam ((PVar "e")) (EApp (EApp (EApp (EApp (EVar "renderOneExample") (EVar "e")) (EVar "synth")) (EMethodRef "index")) (EVar "ex"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitEvalTestRow") (EVar "nonce")) (EVar "tag")) (EVar "label")) (EVar "line")) (EApp (EApp (EApp (EVar "judgeExample") (EVar "rendered")) (EVar "synth")) (EVar "ex")))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EVar "emitEvalTestRow") (EVar "nonce")) (EVar "tag")) (EVar "label")) (EVar "line")) (EApp (EVar "Errored") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the interpreter's child selected different examples than its parent: none at index ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EMethodRef "index")))) (ELit (LString ", line "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ""))))))))))
(DFunDef false "emitExampleRow" (PWild PWild PWild PWild PWild) (ELit LUnit))
(DTypeSig false "emitWorkerRuntimeRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "emitWorkerRuntimeRows" ((PVar "nonce") (PVar "requests") (PVar "detail")) (EApp (EApp (EVar "emitEvalPropRows") (EVar "nonce")) (EApp (EApp (EVar "workerRuntimeRows") (EVar "requests")) (EVar "detail"))))
(DTypeSig false "emitPlanErrorRows" (TyFun (TyCon "String") (TyFun (TyCon "PlanError") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "emitPlanErrorRows" ((PVar "nonce") (PVar "err") (PVar "requests")) (EApp (EApp (EVar "emitEvalPropRows") (EVar "nonce")) (EApp (EVar "preparedResults") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "preparedPlanError") (ELit (LString "eval"))) (EVar "err"))) (EVar "requests")))))
(DTypeSig false "runEvalRequestRows" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "runEvalRequestRows" ((PVar "nonce") (PVar "pair") (PVar "target") (PVar "filterOpt") (PVar "requests")) (EBlock (DoLet false false (PVar "props") (EApp (EVar "workerPropRequests") (EVar "requests"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "props")) (EApp (EApp (EApp (EApp (EVar "runEvalPropRows") (EVar "nonce")) (EVar "pair")) (EVar "target")) (EVar "props")) (ELit LUnit))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (EVar "isTestRequest")) (EVar "requests")) (EApp (EApp (EApp (EApp (EApp (EVar "runEvalTestRows") (EVar "nonce")) (EVar "pair")) (EVar "target")) (EVar "filterOpt")) (EVar "requests")) (ELit LUnit)))))
(DTypeSig false "runEvalPropRows" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "runEvalPropRows" ((PVar "nonce") (PCon "Err" (PVar "message")) PWild (PVar "requests")) (EApp (EApp (EApp (EVar "emitWorkerRuntimeRows") (EVar "nonce")) (EVar "requests")) (EBinOp "++" (EBinOp "++" (ELit (LString "interpreter property worker could not prepare properties: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))))
(DFunDef false "runEvalPropRows" ((PVar "nonce") (PCon "Ok" (PVar "trees")) (PVar "target") (PVar "requests")) (EMatch (EApp (EApp (EApp (EVar "planProps") (EVar "target")) (EVar "trees")) (EVar "requests")) (arm (PCon "Err" (PVar "err")) () (EApp (EApp (EApp (EVar "emitPlanErrorRows") (EVar "nonce")) (EVar "err")) (EVar "requests"))) (arm (PCon "Ok" (PTuple (PVar "planEnv") (PVar "rows"))) () (EBlock (DoLet false false (PVar "plans") (EApp (EVar "preparedPlans") (EVar "rows"))) (DoExpr (EMatch (EApp (EApp (EVar "customPlansReachable") (EVar "planEnv")) (EVar "plans")) (arm (PList) () (EApp (EApp (EApp (EApp (EApp (EVar "runEvalPreparedRows") (EVar "nonce")) (EVar "planEnv")) (EListLit)) (EVar "rows")) (EVar "trees"))) (arm PWild () (EBinOp "|>" (EApp (EApp (EApp (EVar "validateHelperPlans") (EVar "planEnv")) (EVar "trees")) (EVar "plans")) (EApp (EApp (EApp (EVar "runValidatedEvalRequests") (EVar "nonce")) (EVar "target")) (EVar "requests"))))))))))
(DTypeSig false "runValidatedEvalRequests" (TyFun (TyCon "String") (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyCon "HelperValidation") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "runValidatedEvalRequests" ((PVar "nonce") (PVar "target") (PVar "requests") (PVar "validation")) (EMatch (EApp (EApp (EApp (EVar "planProps") (EVar "target")) (EFieldAccess (EVar "validation") "trees")) (EVar "requests")) (arm (PCon "Err" (PVar "err")) () (EApp (EApp (EApp (EVar "emitPlanErrorRows") (EVar "nonce")) (EVar "err")) (EVar "requests"))) (arm (PCon "Ok" (PTuple (PVar "planEnv") (PVar "planned"))) () (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EApp (EVar "rejectUnbridged") (EVar "planEnv")) (ELit (LString "eval"))) (EVar "validation")) (EVar "planned"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "runEvalPreparedRows") (EVar "nonce")) (EVar "planEnv")) (EFieldAccess (EVar "validation") "helpers")) (EVar "rows")) (EFieldAccess (EVar "validation") "trees")))))))
(DTypeSig false "runEvalPreparedRows" (TyFun (TyCon "String") (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyCon "PropHelper")) (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyFun (TyCon "ProgramTrees") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "runEvalPreparedRows" ((PVar "nonce") (PVar "env") (PVar "helpers") (PVar "rows") (PVar "trees")) (EApp (EApp (EVar "withRootEvalEnv") (EVar "trees")) (ELam ((PVar "evalEnv")) (EBlock (DoExpr (EApp (EVar "emitEvalPropPrepared") (EVar "nonce"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "streamPreparedPropRequests") (EVar "env")) (EVar "helpers")) (EVar "rows")) (EVar "evalEnv")) (EApp (EVar "programDecls") (EVar "trees"))) (EApp (EVar "emitEvalPropRow") (EVar "nonce"))))))))
(DTypeSig false "withRootEvalEnv" (TyFun (TyCon "ProgramTrees") (TyFun (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyRow ("IO") None))) (TyEffect ("IO") None (TyVar "a"))) (TyEffect ("IO") None (TyVar "a")))))
(DFunDef false "withRootEvalEnv" ((PVar "trees") (PVar "consume")) (EApp (EVar "consume") (EApp (EApp (EApp (EApp (EVar "evalModulesRootEvalEnvFacts") (EFieldAccess (EVar "trees") "facts")) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EFieldAccess (EVar "trees") "core")) (EFieldAccess (EVar "trees") "modules"))))
(DTypeSig false "programDecls" (TyFun (TyCon "ProgramTrees") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "programDecls" ((PVar "trees")) (EBinOp "++" (EFieldAccess (EVar "trees") "core") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EFieldAccess (EVar "trees") "modules"))))
(DTypeSig false "runEvalTestRows" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "runEvalTestRows" ((PVar "nonce") (PCon "Err" (PVar "message")) PWild PWild (PVar "requests")) (EBlock (DoExpr (EIf (EApp (EVar "markerOut") (EVar "requests")) (ELit LUnit) (EApp (EVar "emitEvalPropPrepared") (EVar "nonce")))) (DoExpr (EApp (EApp (EApp (EVar "emitTestRequestErrors") (EVar "nonce")) (EBinOp "++" (EBinOp "++" (ELit (LString "interpreter test worker could not prepare tests: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))) (EVar "requests")))))
(DFunDef false "runEvalTestRows" ((PVar "nonce") (PCon "Ok" (PVar "trees")) (PVar "target") (PVar "filterOpt") (PVar "requests")) (EApp (EApp (EVar "withRootEvalEnv") (EVar "trees")) (ELam ((PVar "evalEnv")) (EBlock (DoExpr (EIf (EApp (EVar "markerOut") (EVar "requests")) (ELit LUnit) (EApp (EVar "emitEvalPropPrepared") (EVar "nonce")))) (DoExpr (EApp (EVar "seedTestDraws") (ELit LUnit))) (DoLet false false (PVar "tests") (EApp (EApp (EApp (EVar "rootTestsOf") (EVar "filterOpt")) (EVar "target")) (EFieldAccess (EVar "trees") "modules"))) (DoLet false false (PVar "refused") (EApp (EApp (EApp (EVar "uncapableExternsEnv") (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "trees") "written") "runtime") (EApp (EVar "programDecls") (EVar "trees")))) (EVar "evalEnv")) (EVar "tests"))) (DoExpr (EMatch (EVar "refused") (arm (PList) () (EApp (EApp (EApp (EApp (EVar "runRequestedTests") (EVar "nonce")) (EVar "evalEnv")) (EVar "tests")) (EVar "requests"))) (arm (PVar "names") () (EApp (EApp (EApp (EVar "emitTestRequestErrors") (EVar "nonce")) (EApp (EApp (EVar "uncapableExternsMsg") (EFieldAccess (EVar "target") "path")) (EVar "names"))) (EVar "requests")))))))))
(DTypeSig false "markerOut" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyCon "Bool")))
(DFunDef false "markerOut" ((PVar "requests")) (EApp (EVar "isNonEmptyL") (EApp (EVar "workerPropRequests") (EVar "requests"))))
(DTypeSig false "seedTestDraws" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "seedTestDraws" (PWild) (EMatch (EApp (EApp (EDictApp "flatMap") (EVar "Int.parse")) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_SEED")))) (arm (PCon "Some" (PVar "seed")) () (EApp (EVar "seedRunRng") (EVar "seed"))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "runRequestedTests" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyRow ("IO") None))) (TyFun (TyApp (TyCon "List") (TyCon "NamedTest")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "runRequestedTests" ((PVar "nonce") (PVar "env") (PVar "tests") (PVar "requests0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ELit LUnit)) (clause ((PVar "tag") (PCons (PCon "EvalTestRequest" (PVar "index") (PVar "name") (PVar "line")) (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "drop") (EMethodRef "index")) (EVar "tests")) (arm (PCons (PCon "NamedTest" (PVar "selectedName") (PVar "selectedLine") (PVar "body")) PWild) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "selectedName") (EVar "name")) (EBinOp "==" (EVar "selectedLine") (EVar "line"))))) (EBlock (DoExpr (EApp (EVar "resetOutput") (ELit LUnit))) (DoLet false false (PVar "result") (EApp (EApp (EVar "runOneTestEnv") (EVar "env")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitEvalTestRow") (EVar "nonce")) (EVar "tag")) (EVar "name")) (EVar "line")) (EApp (EApp (EApp (EVar "withPrinted") (EApp (EVar "readOutput") (ELit LUnit))) (ELit (LString ""))) (EVar "result")))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EVar "emitEvalTestRow") (EVar "nonce")) (EVar "tag")) (EVar "name")) (EVar "line")) (EApp (EVar "Errored") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "interpreter test worker selected different tests than its parent: no test ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "name")))) (ELit (LString " at index "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EMethodRef "index")))) (ELit (LString ", line "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString "")))))))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "tag") (ELit (LInt 1)))) (EVar "rest"))))) (clause ((PVar "tag") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "tag") (ELit (LInt 1)))) (EVar "rest"))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "requests0"))))
(DTypeSig false "emitTestRequestErrors" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "emitTestRequestErrors" ((PVar "nonce") (PVar "message") (PVar "requests0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ELit LUnit)) (clause ((PVar "tag") (PCons (PCon "EvalTestRequest" PWild (PVar "name") (PVar "line")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitEvalTestRow") (EVar "nonce")) (EVar "tag")) (EVar "name")) (EVar "line")) (EApp (EVar "Errored") (EVar "message")))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "tag") (ELit (LInt 1)))) (EVar "rest"))))) (clause ((PVar "tag") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "tag") (ELit (LInt 1)))) (EVar "rest"))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "requests0"))))
