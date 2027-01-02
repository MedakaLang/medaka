# META
source_lines=650
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/test_report.mdk — the graded rows of a run and the human report
-- printed from them: each phase's rows, its summary line, and the closing total.
--
-- For a file with doctests and a property the report is
--
--   running doctests in <file>
--     ok   <file>:<line>: <input>
--     FAIL <file>:<line>: <input>
--          expected: <e>
--            actual: <a>
--     ERROR <file>:<line>: <input>
--           <msg>
--   <blank>
--   <file>: P/T passed[ (F failed, E errors)]
--   Testing "<prop>" [<engine>] ... OK (100 tests passed)
--   <blank>
--   <file>: properties P/T passed
--   <blank>
--   <file>: total P/T passed

import tools.doctest.{
  Example, ExResult(..), NotRun, withoutPrinted, RunResult, Engine, engineName,
  doctestFailSuffix, printDoctestDetails, runDetails, runPassed, runFailed,
  runErrors, runUnrun, didNotRun, noVerdictText, notRunPart
}
import tools.prop_runner.{
  propResultName, propResultPassed, propResultDetail, propResultEngine,
  propResultSeed, propResultCases, propResultFailureKind, PropFailureKind(..)
}
import tools.test_pins_report.{
  rawTestPassed, GradedProp, GradedTest, gradedPropPassed, gradedTestPassed,
  gradedPropRaw, gradedTestRaw, knownRedCountProps, knownRedCountTests,
  gradedPropStatus, gradedPropPinDetail, gradedTestStatus, gradedTestPinDetail
}
import support.util.{
  listLen, joinNl, filterList, isNonEmptyL, joinWith, lookupAssoc, splitNl
}
import string.{indexOf, splitOnce}
import list.{somes, unique, uniqueBy}
import json.{Json(..)}
import tools.test_gate.{TestReportError, notRunLine}
import tools.test_options.{Report(..)}
import tools.test_seed.{seedBeforeSummary}

-- The graded rows of one file that passed its gate.  [propLines] is the line of
-- each property, by name (`tools.target_parse.targetPropLines`).
public export data GradedReport = GradedReport {
  doctests : List (Engine, RunResult),
  props : List GradedProp,
  propLines : List (String, Int),
  tests : List GradedTest,
  notRun : List NotRun,
}

-- The `line` field of one property's row, given each property's line.
export
propLineField : List (String, Int) -> GradedProp -> List (String, Json)
propLineField lines row =
  toList
    (map
      (line => ("line", JInt line))
      (lookupAssoc (propResultName (gradedPropRaw row)) lines))

-- The rows an envelope shows for [outcome]: none for a file refused before any
-- phase ran.
export
gradedRows : Result TestReportError GradedReport -> GradedReport
gradedRows outcome =
  resultOr
    GradedReport {
      doctests = [],
      props = [],
      propLines = [],
      tests = [],
      notRun = [],
    }
    outcome

-- The per-example lines and the `(F failed, E errors)` suffix live in
-- `compiler/tools/doctest.mdk`, beside `RunResult`: a native engine must
-- report a `RunResult` identically to this one, and three copies of the printer
-- is how that silently stops being true.
export
reportDoctests : Report -> String -> RunResult -> <IO> (Bool, Tally)
reportDoctests report target result =
  let unbuilt = toList (unbuiltReason (map snd (runDetails result)))
  match unbuilt
    [] => printDoctests report target result
    _ => ()
  (
    runFailed result == 0 && runErrors result == 0,
    Tally {
      tallyPassed = runPassed result,
      tallyFailed = runFailed result + runErrors result,
      tallyErrors = runErrors result - runUnrun result,
      tallyKnownRed = 0,
      tallyNotRun = runUnrun result,
      tallyUnbuilt = unbuilt,
    },
  )

printDoctests : Report -> String -> RunResult -> <IO> Unit
printDoctests report target result =
  printDoctestDetails target (quietDoctestRows report (runDetails result))
  let total = runPassed result + runFailed result + runErrors result
  seedBeforeSummary (total - runPassed result - runUnrun result)
  putStr ("\n" ++ summaryLineText target plainKind (runPassed result) total)
  putStr (doctestFailSuffix result)
  putStr "\n"

-- Why a section's program did not build, when none of its [results] is anything
-- else.  Such a section prints no rows: `printUnbuilt` gives the reason once for the
-- file.
unbuiltReason : List ExResult -> Option String
unbuiltReason results = match traverse unbuiltText results
  Some (reason :: _) => Some reason
  _ => None

unbuiltText : ExResult -> Option String
unbuiltText (Unbuilt why) = Some why
unbuiltText _ = None

-- `unbuiltReason` of the `test` rows of one engine.  A row a pin expects to fail so
-- is a verdict.
unbuiltTests : List GradedTest -> Option String
unbuiltTests rows
  | any gradedTestPassed rows = None
  | otherwise =
    unbuiltReason
      (map
        (row =>
          let (_, _, _, raw) = gradedTestRaw row
          raw)
        rows)

-- `unbuiltReason` of the property rows.
export
unbuiltProps : List GradedProp -> Option String
unbuiltProps rows
  | any gradedPropPassed rows = None
  | otherwise =
    unbuiltReason
      (map
        (row =>
          let raw = gradedPropRaw row
          match propResultFailureKind raw
            Some PropBuildError => Unbuilt (propResultDetail raw)
            _ => Errored (propResultDetail raw))
        rows)

-- Why the programs that hold a report's tests did not build, each reason once.
export
unbuiltReasons : GradedReport -> List String
unbuiltReasons graded =
  let doctests =
    filterMap
      ((_, run) => unbuiltReason (map snd (runDetails run)))
      graded.doctests
  distinctReasons
    (doctests
      ++ toList (unbuiltProps graded.props)
      ++ unbuiltTestReasons graded.tests)

-- The reasons of the `test` rows, one for each engine whose program did not build.
export
unbuiltTestReasons : List GradedTest -> List String
unbuiltTestReasons rows =
  let engineOf row =
    let (engine, _, _, _) = gradedTestRaw row
    engine
  let engines = unique (map engineOf rows)
  filterMap (engine => unbuiltTests (gradedTestsForEngine engine rows)) engines

-- Each section's runner puts its own name before what the build said, and the same
-- fault stops them all: a reason that differs from an earlier one by that name alone
-- is left out.
distinctReasons : List String -> List String
distinctReasons = uniqueBy (on (==) afterRunner)

afterRunner : String -> String
afterRunner reason = option reason snd (splitOnce " runner: " reason)

-- Ends the report of a file with sections whose program did not build: each reason,
-- and, when no test of the file ran, the line that says so in place of a count.
-- Whether it printed that line.
export
printUnbuilt : String -> List Tally -> <IO> Bool
printUnbuilt target tallies =
  let whole = fold tallyAdd noTally tallies
  match distinctReasons whole.tallyUnbuilt
    [] => False
    reasons =>
      each (reason => putStrLn (indentVerdictMsg reason)) reasons
      let none = whole.tallyNotRun == tallyRows whole
      if none then putStrLn "\n\{notRunLine target "build failed"}"
      none

-- One phase's rows as the report's total line counts them: passed, failed
-- (failures and errors), known-red.  They are the numbers `--json` `summary`
-- carries, so the two cannot disagree.
-- `tallyErrors` and `tallyNotRun` count the rows of `tallyFailed` that errored and
-- that did not run rather than failed, so the total line can split them as each
-- section's line does.  `tallyUnbuilt` is why the phase's programs did not build.
public export data Tally = Tally {
  tallyPassed : Int,
  tallyFailed : Int,
  tallyErrors : Int,
  tallyKnownRed : Int,
  tallyNotRun : Int,
  tallyUnbuilt : List String,
}

export
noTally : Tally
noTally = Tally {
  tallyPassed = 0,
  tallyFailed = 0,
  tallyErrors = 0,
  tallyKnownRed = 0,
  tallyNotRun = 0,
  tallyUnbuilt = [],
}

export
tallyAdd : Tally -> Tally -> Tally
tallyAdd a b = Tally {
  tallyPassed = a.tallyPassed + b.tallyPassed,
  tallyFailed = a.tallyFailed + b.tallyFailed,
  tallyErrors = a.tallyErrors + b.tallyErrors,
  tallyKnownRed = a.tallyKnownRed + b.tallyKnownRed,
  tallyNotRun = a.tallyNotRun + b.tallyNotRun,
  tallyUnbuilt = a.tallyUnbuilt ++ b.tallyUnbuilt,
}

tallyRows : Tally -> Int
tallyRows t = t.tallyPassed + t.tallyFailed + t.tallyKnownRed

-- Closes a report that shows more than one section, or one section under more
-- than one engine: those print several summary lines, and a failure that
-- belongs to no summary line (a prop that did not build) is counted only here.
-- `total` keeps the line out of the `<file>: P/T passed` shape the per-engine
-- summaries have.
export
printTotalLine : List Engine -> String -> List Tally -> <IO> Unit
printTotalLine engines target tallies =
  let shown = count (t => tallyRows t > 0) tallies
  let several = shown >= 2 || shown >= 1 && listLen engines >= 2
  let unbuilt = any (t => isNonEmptyL t.tallyUnbuilt) tallies
  if several || unbuilt then
    putStrLn ("\n" ++ totalLineText target (fold tallyAdd noTally tallies))

totalLineText : String -> Tally -> String
totalLineText target t =
  summaryLineText target totalKind t.tallyPassed (tallyRows t)
    ++ totalLineSuffix t

-- The `<target>: P/T passed` line: `plainKind` for one section's summary,
-- `totalKind` for the closing total.
-- `childDied` recognises a finished report by these same pieces.
summaryLineText : String -> String -> Int -> Int -> String
summaryLineText target kind passed total =
  summaryLead target kind ++ summaryCounts passed total

export
summaryLead : String -> String -> String
summaryLead target kind = "\{target}: \{kind}"

export
plainKind : String
plainKind = ""

export
totalKind : String
totalKind = "total "

export
propertyKind : String
propertyKind = "properties "

export
summaryCounts : Int -> Int -> String
summaryCounts passed total =
  "\{intToString passed}\{countsSep}\{intToString total} passed"

export
countsSep : String
countsSep = "/"

-- The last line of the report of a file with [n] lines that read as examples
-- and were not run: the file did not pass, whatever its tests did.  A walk
-- of a directory reads it as a line that closes the file's report.
export
notRunClosing : String -> Int -> String
notRunClosing target n =
  "\{summaryLead target plainKind}\{intToString n} \{notRunWords}"

export
notRunWords : String
notRunWords = "not run, which fails the run"

-- A property result row opens with this prefix and carries no file name.
propRowPrefix : String -> String -> String
propRowPrefix name engine = "\{propRowLead}\{name}\" [\{engine}\{propRowArrow}"

export
propRowLead : String
propRowLead = "Testing \""

export
propRowArrow : String
propRowArrow = "] ... "

totalLineSuffix : Tally -> String
totalLineSuffix t =
  let e = t.tallyErrors
  let k = t.tallyKnownRed
  let n = t.tallyNotRun
  let f = t.tallyFailed - e - n
  let parts = [
    if f > 0 || e + n == 0 then Some "\{intToString f} failed" else None,
    if e > 0 then Some "\{intToString e} errors" else None,
    if k > 0 then Some "\{intToString k} known-red" else None,
    if n > 0 then Some "\{intToString n} not run" else None,
  ]
  if f + e + k + n == 0 then "" else " (\{joinWith ", " (somes parts)})"

-- The `<target>: properties P/T passed` line that closes the property phase,
-- as the doctest and `test` phases close with theirs; under `--quiet` it is
-- the only line a passing property leaves.
export
printPropSummary : String -> List GradedProp -> <IO> Unit
printPropSummary _ [] = ()
printPropSummary target rows =
  seedBeforeSummary (cliCountFailedGradedProps rows)
  putStr
    ("\n"
      ++ summaryLineText
        target
        propertyKind
        (cliCountPassedGradedProps rows)
        (listLen rows))
  putStr
    (gradedTestSummarySuffix
      (cliCountFailedGradedProps rows)
      0
      (knownRedCountProps rows)
      0)
  putStr "\n"

-- `told` is the long detail the rows above last printed in full, with the
-- name of the property that printed it.  A file that does not build gives
-- every one of its properties the same error, and the report prints it under
-- the first only.
export
printGradedPropRows : Option (String, String) -> List GradedProp -> <IO> Bool
printGradedPropRows _ [] = True
printGradedPropRows told (row :: rest) =
  let raw = gradedPropRaw row
  let fullDetail = propResultDetail raw
  let ownDetail = withoutPrinted fullDetail
  let shownDetail = match toldProp told ownDetail
    Some first => "the same error as \"\{first}\", above"
    None => ownDetail
  let rawDetail = match gradedPropPinDetail row
    Some pin => "\{shownDetail}; \{pin}"
    None => shownDetail
  let detail =
    if propResultPassed raw && rawDetail == "" then
      "\{intToString (propResultCases raw)} tests passed"
    else
      rawDetail
  putStrLn
    "\{propRowPrefix (propResultName raw) (propResultEngine raw)}\{gradedPropHumanStatus row} (\{detail})"
  let _ =
    if gradedPropStatus row == "pass" then
      ()
    else
      putStrLn
        "  Seed: \{intToString (propResultSeed raw)}; Cases: \{intToString (propResultCases raw)}"
  let _ = match printedPart ownDetail fullDetail
    "" => ()
    printed => putStrLn (joinNl (map ("  " ++ _) (splitNl printed)))
  let nextTold =
    if isLongDetail ownDetail && isNone (toldProp told ownDetail) then
      Some (ownDetail, propResultName raw)
    else
      told
  let restPassed = printGradedPropRows nextTold rest
  gradedPropPassed row && restPassed

-- The lines of [full] after [plain], its first part: what the replay of a
-- failed law's counterexample printed, under the stream headings.
printedPart : String -> String -> String
printedPart plain full
  | stringLength full > stringLength plain =
    stringSlice (stringLength plain + 1) (stringLength full) full
  | otherwise = ""

-- The name of the property above that printed `detail` in full, when one did.
-- A one-line detail is as short as a pointer to it, so it is printed each time.
toldProp : Option (String, String) -> String -> Option String
toldProp (Some (shown, name)) detail =
  if shown == detail && isLongDetail detail then Some name else None
toldProp None _ = None

isLongDetail : String -> Bool
isLongDetail detail = isSome (indexOf "\n" detail)

gradedPropHumanStatus : GradedProp -> String
gradedPropHumanStatus row
  | gradedPropStatus row == "known-red" = "KNOWN-RED"
  | gradedPropPassed row = "OK"
  | otherwise = "FAILED"

export
printGradedTestRows : List Engine ->
  Report ->
  String ->
  List GradedTest ->
  <IO> Bool
printGradedTestRows [] _ _ _ = True
printGradedTestRows [engine] report target rows =
  printGradedTestGroup
    report
    target
    (gradedTestsForEngine (engineName engine) rows)
printGradedTestRows engines report target rows =
  printGradedTestEngineGroups engines report target rows

printGradedTestEngineGroups : List Engine ->
  Report ->
  String ->
  List GradedTest ->
  <IO> Bool
printGradedTestEngineGroups xs0 report target rows = go xs0
  where
    go [] = True
    go (engine :: rest) =
      putStrLn ""
      putStrLn "-- \{engineName engine} --"
      let passed =
        printGradedTestGroup
          report
          target
          (gradedTestsForEngine (engineName engine) rows)
      let restPassed = go rest
      passed && restPassed

gradedTestsForEngine : String -> List GradedTest -> List GradedTest
gradedTestsForEngine _ [] = []
gradedTestsForEngine engine (row :: rest) =
  let next = gradedTestsForEngine engine rest
  let (rowEngine, _, _, _) = gradedTestRaw row
  if rowEngine == engine then row :: next else next

-- Reuses the doctest reporting SHAPE (`ok`/`FAIL <f>:<line>: <name>`, then the
-- `<f>: P/T passed[ (F failed, E errors)]` summary). Returns True iff every
-- test passed.
printGradedTestGroup : Report -> String -> List GradedTest -> <IO> Bool
printGradedTestGroup report target rows = match unbuiltTests rows
  Some _ => False
  None => printGradedTestSection report target rows

printGradedTestSection : Report -> String -> List GradedTest -> <IO> Bool
printGradedTestSection report target rows =
  let passed = printGradedTestLines report target (quietTestRows report rows)
  let passedCount = cliCountPassedGradedTests rows
  let (failedCount, errorCount) = gradedTestHumanFailureCounts rows
  let knownRed = knownRedCountTests rows
  let notRun = gradedTestNotRunCount rows
  let total = listLen rows
  seedBeforeSummary (failedCount + errorCount)
  putStr ("\n" ++ summaryLineText target plainKind passedCount total)
  putStr (gradedTestSummarySuffix failedCount errorCount knownRed notRun)
  putStr "\n"
  passed

printGradedTestLines : Report -> String -> List GradedTest -> <IO> Bool
printGradedTestLines report target rows = go None rows
  where
    go _ [] = True
    go told (row :: rest) =
      let (engine, name, line, raw) = gradedTestRaw row
      let label = "\{name} [\{engine}]"
      if report == EveryRow then printTestRunning target line label
      let _ =
        if gradedTestStatus row == "known-red" then
          putStrLn
            "  known-red \{target}:\{intToString line}: \{label} (\{gradedTestPinDetailText row})"
        else do
          let _ = printTestVerdict target told line label raw
          match gradedTestPinDetail row
            Some detail => putStrLn "  pin: \{detail}"
            None => ()
      let restPassed = go (toldAfter told line raw) rest
      gradedTestPassed row && restPassed

-- The long error the rows above last printed in full, with the line of the
-- test that printed it.  A file that does not build gives every one of its
-- tests the same error, and the report prints it under the first only.
toldAfter : Option (String, Int) -> Int -> ExResult -> Option (String, Int)
toldAfter told line raw = match noVerdictText raw
  "" => told
  msg => if isSome (toldLine told msg) then told else Some (msg, line)

-- The line of the test above that printed `msg` in full, when one did.  A
-- one-line error is as short as a pointer to it, so it is printed each time.
toldLine : Option (String, Int) -> String -> Option Int
toldLine (Some (shown, line)) msg =
  if shown == msg && isSome (indexOf "\n" msg) then Some line else None
toldLine None _ = None

-- Human summaries preserve raw test failures and errors, while a held pin gets
-- its own count rather than being laundered into the pass numerator.
export
gradedTestHumanFailureCounts : List GradedTest -> (Int, Int)
gradedTestHumanFailureCounts [] = (0, 0)
gradedTestHumanFailureCounts (row :: rest) =
  let (failed, errors) = gradedTestHumanFailureCounts rest
  if gradedTestStatus row == "known-red" then
    (failed, errors)
  else
    let (_, _, _, raw) = gradedTestRaw row
    match raw
      Pass _ _ =>
        if gradedTestPassed row then (failed, errors) else (failed + 1, errors)
      Fail _ _ _ => (failed + 1, errors)
      Errored _ => (failed, errors + 1)
      _ => (failed, errors)

-- The tests that did not run, which `gradedTestHumanFailureCounts` leaves out.
export
gradedTestNotRunCount : List GradedTest -> Int
gradedTestNotRunCount rows =
  count
    (row =>
      let (_, _, _, raw) = gradedTestRaw row
      didNotRun raw && gradedTestStatus row /= "known-red")
    rows

gradedTestSummarySuffix : Int -> Int -> Int -> Int -> String
gradedTestSummarySuffix failed errors knownRed notRun
  | failed + errors + knownRed + notRun == 0 = ""
  | otherwise =
    " (\{intToString failed} failed, \{intToString errors} errors, \{intToString knownRed} known-red\{notRunPart notRun})"

gradedTestPinDetailText : GradedTest -> String
gradedTestPinDetailText row = optionOr "" (gradedTestPinDetail row)

-- The `running` line is part of the pinned `medaka test` output
-- (test/diff_compiler_fmt_test.mdk). It does not attribute a death: the rows
-- print after the whole phase has run, in the interpreter worker or the
-- compiled probe, and a panic is uncatchable by design, so the worker or probe
-- names the test that was running in that test's own errored row.
-- `--quiet` drops this line for every row: a row it keeps prints its location
-- and name on its own verdict line, which this line would only repeat.
printTestRunning : String -> Int -> String -> <IO> Unit
printTestRunning target line name =
  putStrLn "  running \{target}:\{intToString line}: \{name}"

-- What `--quiet` leaves of a doctest phase's rows: everything but a pass.
quietDoctestRows : Report ->
  List (Example, ExResult) ->
  List (Example, ExResult)
quietDoctestRows EveryRow rows = rows
quietDoctestRows OmitPlainPasses rows =
  filterList (row => not (isPassResult (snd row))) rows

isPassResult : ExResult -> Bool
isPassResult (Pass _ _) = True
isPassResult _ = False

-- A row that passed with no pin verdict attached.  A pin's verdict (held,
-- drained, changed) is information about the ledger, so it is never plain.
gradedTestPlainPass : GradedTest -> Bool
gradedTestPlainPass row =
  gradedTestPassed row && isNone (gradedTestPinDetail row)

gradedPropPlainPass : GradedProp -> Bool
gradedPropPlainPass row =
  gradedPropPassed row && isNone (gradedPropPinDetail row)

quietTestRows : Report -> List GradedTest -> List GradedTest
quietTestRows EveryRow rows = rows
quietTestRows OmitPlainPasses rows =
  filterList (row => not (gradedTestPlainPass row)) rows

export
quietPropRows : Report -> List GradedProp -> List GradedProp
quietPropRows EveryRow rows = rows
quietPropRows OmitPlainPasses rows =
  filterList (row => not (gradedPropPlainPass row)) rows

-- Prefixes every line of `msg` with the 7-space runner indent, not just the
-- first — a multi-line message (e.g. `expectNoFindings`'s `unlines`-joined
-- body) would otherwise read as outdented against the surrounding report.
indentVerdictMsg : String -> String
indentVerdictMsg msg = joinNl (map ("       " ++ _) (splitNl msg))

printTestVerdict : String ->
  Option (String, Int) ->
  Int ->
  String ->
  ExResult ->
  <IO> Unit
printTestVerdict target told line name result =
  let loc = "\{target}:\{intToString line}"
  match result
    Pass _ _ => putStrLn "  ok   \{loc}: \{name}"
    Fail msg _ _ =>
      putStrLn "  FAIL \{loc}: \{name}"
      putStrLn (indentVerdictMsg msg)
    Errored msg =>
      putStrLn "  FAIL \{loc}: \{name}"
      putStrLn (indentVerdictMsg (erroredText target told result msg))
    Unbuilt why =>
      putStrLn "  NOT RUN \{loc}: \{name}"
      putStrLn (indentVerdictMsg (erroredText target told result why))
    Unrun why =>
      putStrLn "  NOT RUN \{loc}: \{name}"
      putStrLn (indentVerdictMsg (erroredText target told result why))

-- [msg], what [result] says of itself, or the test above that said the same.
erroredText : String -> Option (String, Int) -> ExResult -> String -> String
erroredText target told result msg = match toldLine told (noVerdictText result)
  Some first => "the same error as \{target}:\{intToString first}, above"
  None => msg

export
cliCountPassedGradedProps : List GradedProp -> Int
cliCountPassedGradedProps rows =
  count
    (row => propResultPassed (gradedPropRaw row) && gradedPropPassed row)
    rows

export
cliCountFailedGradedProps : List GradedProp -> Int
cliCountFailedGradedProps rows = count (row => not (gradedPropPassed row)) rows

export
cliCountPassedGradedTests : List GradedTest -> Int
cliCountPassedGradedTests [] = 0
cliCountPassedGradedTests (row :: rest) =
  let (_, _, _, raw) = gradedTestRaw row
  (if rawTestPassed raw && gradedTestPassed row then 1 else 0)
    + cliCountPassedGradedTests rest

export
cliCountFailedGradedTests : List GradedTest -> Int
cliCountFailedGradedTests rows = count (row => not (gradedTestPassed row)) rows
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "doctest") ((mem "Example" false) (mem "ExResult" true) (mem "NotRun" false) (mem "withoutPrinted" false) (mem "RunResult" false) (mem "Engine" false) (mem "engineName" false) (mem "doctestFailSuffix" false) (mem "printDoctestDetails" false) (mem "runDetails" false) (mem "runPassed" false) (mem "runFailed" false) (mem "runErrors" false) (mem "runUnrun" false) (mem "didNotRun" false) (mem "noVerdictText" false) (mem "notRunPart" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "propResultName" false) (mem "propResultPassed" false) (mem "propResultDetail" false) (mem "propResultEngine" false) (mem "propResultSeed" false) (mem "propResultCases" false) (mem "propResultFailureKind" false) (mem "PropFailureKind" true))))
(DUse false (UseGroup ("tools" "test_pins_report") ((mem "rawTestPassed" false) (mem "GradedProp" false) (mem "GradedTest" false) (mem "gradedPropPassed" false) (mem "gradedTestPassed" false) (mem "gradedPropRaw" false) (mem "gradedTestRaw" false) (mem "knownRedCountProps" false) (mem "knownRedCountTests" false) (mem "gradedPropStatus" false) (mem "gradedPropPinDetail" false) (mem "gradedTestStatus" false) (mem "gradedTestPinDetail" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "joinNl" false) (mem "filterList" false) (mem "isNonEmptyL" false) (mem "joinWith" false) (mem "lookupAssoc" false) (mem "splitNl" false))))
(DUse false (UseGroup ("string") ((mem "indexOf" false) (mem "splitOnce" false))))
(DUse false (UseGroup ("list") ((mem "somes" false) (mem "unique" false) (mem "uniqueBy" false))))
(DUse false (UseGroup ("json") ((mem "Json" true))))
(DUse false (UseGroup ("tools" "test_gate") ((mem "TestReportError" false) (mem "notRunLine" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "Report" true))))
(DUse false (UseGroup ("tools" "test_seed") ((mem "seedBeforeSummary" false))))
(DData Public "GradedReport" () ((variant "GradedReport" (ConNamed (field "doctests" (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult")))) (field "props" (TyApp (TyCon "List") (TyCon "GradedProp"))) (field "propLines" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))) (field "tests" (TyApp (TyCon "List") (TyCon "GradedTest"))) (field "notRun" (TyApp (TyCon "List") (TyCon "NotRun")))))) ())
(DTypeSig true "propLineField" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "GradedProp") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "propLineField" ((PVar "lines") (PVar "row")) (EApp (EVar "toList") (EApp (EApp (EVar "map") (ELam ((PVar "line")) (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EVar "line"))))) (EApp (EApp (EVar "lookupAssoc") (EApp (EVar "propResultName") (EApp (EVar "gradedPropRaw") (EVar "row")))) (EVar "lines")))))
(DTypeSig true "gradedRows" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")) (TyCon "GradedReport")))
(DFunDef false "gradedRows" ((PVar "outcome")) (EApp (EApp (EVar "resultOr") (ERecordCreate "GradedReport" ((fa "doctests" (EListLit)) (fa "props" (EListLit)) (fa "propLines" (EListLit)) (fa "tests" (EListLit)) (fa "notRun" (EListLit))))) (EVar "outcome")))
(DTypeSig true "reportDoctests" (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyCon "RunResult") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally")))))))
(DFunDef false "reportDoctests" ((PVar "report") (PVar "target") (PVar "result")) (EBlock (DoLet false false (PVar "unbuilt") (EApp (EVar "toList") (EApp (EVar "unbuiltReason") (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "runDetails") (EVar "result")))))) (DoExpr (EMatch (EVar "unbuilt") (arm (PList) () (EApp (EApp (EApp (EVar "printDoctests") (EVar "report")) (EVar "target")) (EVar "result"))) (arm PWild () (ELit LUnit)))) (DoExpr (ETuple (EBinOp "&&" (EBinOp "==" (EApp (EVar "runFailed") (EVar "result")) (ELit (LInt 0))) (EBinOp "==" (EApp (EVar "runErrors") (EVar "result")) (ELit (LInt 0)))) (ERecordCreate "Tally" ((fa "tallyPassed" (EApp (EVar "runPassed") (EVar "result"))) (fa "tallyFailed" (EBinOp "+" (EApp (EVar "runFailed") (EVar "result")) (EApp (EVar "runErrors") (EVar "result")))) (fa "tallyErrors" (EBinOp "-" (EApp (EVar "runErrors") (EVar "result")) (EApp (EVar "runUnrun") (EVar "result")))) (fa "tallyKnownRed" (ELit (LInt 0))) (fa "tallyNotRun" (EApp (EVar "runUnrun") (EVar "result"))) (fa "tallyUnbuilt" (EVar "unbuilt"))))))))
(DTypeSig false "printDoctests" (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyCon "RunResult") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "printDoctests" ((PVar "report") (PVar "target") (PVar "result")) (EBlock (DoExpr (EApp (EApp (EVar "printDoctestDetails") (EVar "target")) (EApp (EApp (EVar "quietDoctestRows") (EVar "report")) (EApp (EVar "runDetails") (EVar "result"))))) (DoLet false false (PVar "total") (EBinOp "+" (EBinOp "+" (EApp (EVar "runPassed") (EVar "result")) (EApp (EVar "runFailed") (EVar "result"))) (EApp (EVar "runErrors") (EVar "result")))) (DoExpr (EApp (EVar "seedBeforeSummary") (EBinOp "-" (EBinOp "-" (EVar "total") (EApp (EVar "runPassed") (EVar "result"))) (EApp (EVar "runUnrun") (EVar "result"))))) (DoExpr (EApp (EVar "putStr") (EBinOp "++" (ELit (LString "\n")) (EApp (EApp (EApp (EApp (EVar "summaryLineText") (EVar "target")) (EVar "plainKind")) (EApp (EVar "runPassed") (EVar "result"))) (EVar "total"))))) (DoExpr (EApp (EVar "putStr") (EApp (EVar "doctestFailSuffix") (EVar "result")))) (DoExpr (EApp (EVar "putStr") (ELit (LString "\n"))))))
(DTypeSig false "unbuiltReason" (TyFun (TyApp (TyCon "List") (TyCon "ExResult")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "unbuiltReason" ((PVar "results")) (EMatch (EApp (EApp (EVar "traverse") (EVar "unbuiltText")) (EVar "results")) (arm (PCon "Some" (PCons (PVar "reason") PWild)) () (EApp (EVar "Some") (EVar "reason"))) (arm PWild () (EVar "None"))))
(DTypeSig false "unbuiltText" (TyFun (TyCon "ExResult") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "unbuiltText" ((PCon "Unbuilt" (PVar "why"))) (EApp (EVar "Some") (EVar "why")))
(DFunDef false "unbuiltText" (PWild) (EVar "None"))
(DTypeSig false "unbuiltTests" (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "unbuiltTests" ((PVar "rows")) (EIf (EApp (EApp (EVar "any") (EVar "gradedTestPassed")) (EVar "rows")) (EVar "None") (EIf (EVar "otherwise") (EApp (EVar "unbuiltReason") (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EBlock (DoLet false false (PTuple PWild PWild PWild (PVar "raw")) (EApp (EVar "gradedTestRaw") (EVar "row"))) (DoExpr (EVar "raw"))))) (EVar "rows"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "unbuiltProps" (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "unbuiltProps" ((PVar "rows")) (EIf (EApp (EApp (EVar "any") (EVar "gradedPropPassed")) (EVar "rows")) (EVar "None") (EIf (EVar "otherwise") (EApp (EVar "unbuiltReason") (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EBlock (DoLet false false (PVar "raw") (EApp (EVar "gradedPropRaw") (EVar "row"))) (DoExpr (EMatch (EApp (EVar "propResultFailureKind") (EVar "raw")) (arm (PCon "Some" (PCon "PropBuildError")) () (EApp (EVar "Unbuilt") (EApp (EVar "propResultDetail") (EVar "raw")))) (arm PWild () (EApp (EVar "Errored") (EApp (EVar "propResultDetail") (EVar "raw"))))))))) (EVar "rows"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "unbuiltReasons" (TyFun (TyCon "GradedReport") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "unbuiltReasons" ((PVar "graded")) (EBlock (DoLet false false (PVar "doctests") (EApp (EApp (EVar "filterMap") (ELam ((PTuple PWild (PVar "run"))) (EApp (EVar "unbuiltReason") (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "runDetails") (EVar "run")))))) (EFieldAccess (EVar "graded") "doctests"))) (DoExpr (EApp (EVar "distinctReasons") (EBinOp "++" (EBinOp "++" (EVar "doctests") (EApp (EVar "toList") (EApp (EVar "unbuiltProps") (EFieldAccess (EVar "graded") "props")))) (EApp (EVar "unbuiltTestReasons") (EFieldAccess (EVar "graded") "tests")))))))
(DTypeSig true "unbuiltTestReasons" (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "unbuiltTestReasons" ((PVar "rows")) (EBlock (DoLet false true (PVar "engineOf") (ELam ((PVar "row")) (EBlock (DoLet false false (PTuple (PVar "engine") PWild PWild PWild) (EApp (EVar "gradedTestRaw") (EVar "row"))) (DoExpr (EVar "engine"))))) (DoLet false false (PVar "engines") (EApp (EVar "unique") (EApp (EApp (EVar "map") (EVar "engineOf")) (EVar "rows")))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PVar "engine")) (EApp (EVar "unbuiltTests") (EApp (EApp (EVar "gradedTestsForEngine") (EVar "engine")) (EVar "rows"))))) (EVar "engines")))))
(DTypeSig false "distinctReasons" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "distinctReasons" () (EApp (EVar "uniqueBy") (EApp (EApp (EVar "on") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "==" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "afterRunner"))))
(DTypeSig false "afterRunner" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "afterRunner" ((PVar "reason")) (EApp (EApp (EApp (EVar "option") (EVar "reason")) (EVar "snd")) (EApp (EApp (EVar "splitOnce") (ELit (LString " runner: "))) (EVar "reason"))))
(DTypeSig true "printUnbuilt" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Tally")) (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "printUnbuilt" ((PVar "target") (PVar "tallies")) (EBlock (DoLet false false (PVar "whole") (EApp (EApp (EApp (EVar "fold") (EVar "tallyAdd")) (EVar "noTally")) (EVar "tallies"))) (DoExpr (EMatch (EApp (EVar "distinctReasons") (EFieldAccess (EVar "whole") "tallyUnbuilt")) (arm (PList) () (EVar "False")) (arm (PVar "reasons") () (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "reason")) (EApp (EVar "putStrLn") (EApp (EVar "indentVerdictMsg") (EVar "reason"))))) (EVar "reasons"))) (DoLet false false (PVar "none") (EBinOp "==" (EFieldAccess (EVar "whole") "tallyNotRun") (EApp (EVar "tallyRows") (EVar "whole")))) (DoExpr (EIf (EVar "none") (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "\n")) (EApp (EVar "$core.display") (EApp (EApp (EVar "notRunLine") (EVar "target")) (ELit (LString "build failed"))))) (ELit (LString "")))) (ELit LUnit))) (DoExpr (EVar "none"))))))))
(DData Public "Tally" () ((variant "Tally" (ConNamed (field "tallyPassed" (TyCon "Int")) (field "tallyFailed" (TyCon "Int")) (field "tallyErrors" (TyCon "Int")) (field "tallyKnownRed" (TyCon "Int")) (field "tallyNotRun" (TyCon "Int")) (field "tallyUnbuilt" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "noTally" (TyCon "Tally"))
(DFunDef false "noTally" () (ERecordCreate "Tally" ((fa "tallyPassed" (ELit (LInt 0))) (fa "tallyFailed" (ELit (LInt 0))) (fa "tallyErrors" (ELit (LInt 0))) (fa "tallyKnownRed" (ELit (LInt 0))) (fa "tallyNotRun" (ELit (LInt 0))) (fa "tallyUnbuilt" (EListLit)))))
(DTypeSig true "tallyAdd" (TyFun (TyCon "Tally") (TyFun (TyCon "Tally") (TyCon "Tally"))))
(DFunDef false "tallyAdd" ((PVar "a") (PVar "b")) (ERecordCreate "Tally" ((fa "tallyPassed" (EBinOp "+" (EFieldAccess (EVar "a") "tallyPassed") (EFieldAccess (EVar "b") "tallyPassed"))) (fa "tallyFailed" (EBinOp "+" (EFieldAccess (EVar "a") "tallyFailed") (EFieldAccess (EVar "b") "tallyFailed"))) (fa "tallyErrors" (EBinOp "+" (EFieldAccess (EVar "a") "tallyErrors") (EFieldAccess (EVar "b") "tallyErrors"))) (fa "tallyKnownRed" (EBinOp "+" (EFieldAccess (EVar "a") "tallyKnownRed") (EFieldAccess (EVar "b") "tallyKnownRed"))) (fa "tallyNotRun" (EBinOp "+" (EFieldAccess (EVar "a") "tallyNotRun") (EFieldAccess (EVar "b") "tallyNotRun"))) (fa "tallyUnbuilt" (EBinOp "++" (EFieldAccess (EVar "a") "tallyUnbuilt") (EFieldAccess (EVar "b") "tallyUnbuilt"))))))
(DTypeSig false "tallyRows" (TyFun (TyCon "Tally") (TyCon "Int")))
(DFunDef false "tallyRows" ((PVar "t")) (EBinOp "+" (EBinOp "+" (EFieldAccess (EVar "t") "tallyPassed") (EFieldAccess (EVar "t") "tallyFailed")) (EFieldAccess (EVar "t") "tallyKnownRed")))
(DTypeSig true "printTotalLine" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Tally")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "printTotalLine" ((PVar "engines") (PVar "target") (PVar "tallies")) (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EVar "count") (ELam ((PVar "t")) (EBinOp ">" (EApp (EVar "tallyRows") (EVar "t")) (ELit (LInt 0))))) (EVar "tallies"))) (DoLet false false (PVar "several") (EBinOp "||" (EBinOp ">=" (EVar "shown") (ELit (LInt 2))) (EBinOp "&&" (EBinOp ">=" (EVar "shown") (ELit (LInt 1))) (EBinOp ">=" (EApp (EVar "listLen") (EVar "engines")) (ELit (LInt 2)))))) (DoLet false false (PVar "unbuilt") (EApp (EApp (EVar "any") (ELam ((PVar "t")) (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "t") "tallyUnbuilt")))) (EVar "tallies"))) (DoExpr (EIf (EBinOp "||" (EVar "several") (EVar "unbuilt")) (EApp (EVar "putStrLn") (EBinOp "++" (ELit (LString "\n")) (EApp (EApp (EVar "totalLineText") (EVar "target")) (EApp (EApp (EApp (EVar "fold") (EVar "tallyAdd")) (EVar "noTally")) (EVar "tallies"))))) (ELit LUnit)))))
(DTypeSig false "totalLineText" (TyFun (TyCon "String") (TyFun (TyCon "Tally") (TyCon "String"))))
(DFunDef false "totalLineText" ((PVar "target") (PVar "t")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "summaryLineText") (EVar "target")) (EVar "totalKind")) (EFieldAccess (EVar "t") "tallyPassed")) (EApp (EVar "tallyRows") (EVar "t"))) (EApp (EVar "totalLineSuffix") (EVar "t"))))
(DTypeSig false "summaryLineText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "summaryLineText" ((PVar "target") (PVar "kind") (PVar "passed") (PVar "total")) (EBinOp "++" (EApp (EApp (EVar "summaryLead") (EVar "target")) (EVar "kind")) (EApp (EApp (EVar "summaryCounts") (EVar "passed")) (EVar "total"))))
(DTypeSig true "summaryLead" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "summaryLead" ((PVar "target") (PVar "kind")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString ""))))
(DTypeSig true "plainKind" (TyCon "String"))
(DFunDef false "plainKind" () (ELit (LString "")))
(DTypeSig true "totalKind" (TyCon "String"))
(DFunDef false "totalKind" () (ELit (LString "total ")))
(DTypeSig true "propertyKind" (TyCon "String"))
(DFunDef false "propertyKind" () (ELit (LString "properties ")))
(DTypeSig true "summaryCounts" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "summaryCounts" ((PVar "passed") (PVar "total")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "passed")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "countsSep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "total")))) (ELit (LString " passed"))))
(DTypeSig true "countsSep" (TyCon "String"))
(DFunDef false "countsSep" () (ELit (LString "/")))
(DTypeSig true "notRunClosing" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "notRunClosing" ((PVar "target") (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "summaryLead") (EVar "target")) (EVar "plainKind")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "notRunWords"))) (ELit (LString ""))))
(DTypeSig true "notRunWords" (TyCon "String"))
(DFunDef false "notRunWords" () (ELit (LString "not run, which fails the run")))
(DTypeSig false "propRowPrefix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "propRowPrefix" ((PVar "name") (PVar "engine")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "propRowLead"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "\" ["))) (EApp (EVar "$core.display") (EVar "engine"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "propRowArrow"))) (ELit (LString ""))))
(DTypeSig true "propRowLead" (TyCon "String"))
(DFunDef false "propRowLead" () (ELit (LString "Testing \"")))
(DTypeSig true "propRowArrow" (TyCon "String"))
(DFunDef false "propRowArrow" () (ELit (LString "] ... ")))
(DTypeSig false "totalLineSuffix" (TyFun (TyCon "Tally") (TyCon "String")))
(DFunDef false "totalLineSuffix" ((PVar "t")) (EBlock (DoLet false false (PVar "e") (EFieldAccess (EVar "t") "tallyErrors")) (DoLet false false (PVar "k") (EFieldAccess (EVar "t") "tallyKnownRed")) (DoLet false false (PVar "n") (EFieldAccess (EVar "t") "tallyNotRun")) (DoLet false false (PVar "f") (EBinOp "-" (EBinOp "-" (EFieldAccess (EVar "t") "tallyFailed") (EVar "e")) (EVar "n"))) (DoLet false false (PVar "parts") (EListLit (EIf (EBinOp "||" (EBinOp ">" (EVar "f") (ELit (LInt 0))) (EBinOp "==" (EBinOp "+" (EVar "e") (EVar "n")) (ELit (LInt 0)))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "f")))) (ELit (LString " failed")))) (EVar "None")) (EIf (EBinOp ">" (EVar "e") (ELit (LInt 0))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "e")))) (ELit (LString " errors")))) (EVar "None")) (EIf (EBinOp ">" (EVar "k") (ELit (LInt 0))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString " known-red")))) (EVar "None")) (EIf (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " not run")))) (EVar "None")))) (DoExpr (EIf (EBinOp "==" (EBinOp "+" (EBinOp "+" (EBinOp "+" (EVar "f") (EVar "e")) (EVar "k")) (EVar "n")) (ELit (LInt 0))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EVar "somes") (EVar "parts"))))) (ELit (LString ")")))))))
(DTypeSig true "printPropSummary" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "printPropSummary" (PWild (PList)) (ELit LUnit))
(DFunDef false "printPropSummary" ((PVar "target") (PVar "rows")) (EBlock (DoExpr (EApp (EVar "seedBeforeSummary") (EApp (EVar "cliCountFailedGradedProps") (EVar "rows")))) (DoExpr (EApp (EVar "putStr") (EBinOp "++" (ELit (LString "\n")) (EApp (EApp (EApp (EApp (EVar "summaryLineText") (EVar "target")) (EVar "propertyKind")) (EApp (EVar "cliCountPassedGradedProps") (EVar "rows"))) (EApp (EVar "listLen") (EVar "rows")))))) (DoExpr (EApp (EVar "putStr") (EApp (EApp (EApp (EApp (EVar "gradedTestSummarySuffix") (EApp (EVar "cliCountFailedGradedProps") (EVar "rows"))) (ELit (LInt 0))) (EApp (EVar "knownRedCountProps") (EVar "rows"))) (ELit (LInt 0))))) (DoExpr (EApp (EVar "putStr") (ELit (LString "\n"))))))
(DTypeSig true "printGradedPropRows" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "printGradedPropRows" (PWild (PList)) (EVar "True"))
(DFunDef false "printGradedPropRows" ((PVar "told") (PCons (PVar "row") (PVar "rest"))) (EBlock (DoLet false false (PVar "raw") (EApp (EVar "gradedPropRaw") (EVar "row"))) (DoLet false false (PVar "fullDetail") (EApp (EVar "propResultDetail") (EVar "raw"))) (DoLet false false (PVar "ownDetail") (EApp (EVar "withoutPrinted") (EVar "fullDetail"))) (DoLet false false (PVar "shownDetail") (EMatch (EApp (EApp (EVar "toldProp") (EVar "told")) (EVar "ownDetail")) (arm (PCon "Some" (PVar "first")) () (EBinOp "++" (EBinOp "++" (ELit (LString "the same error as \"")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString "\", above")))) (arm (PCon "None") () (EVar "ownDetail")))) (DoLet false false (PVar "rawDetail") (EMatch (EApp (EVar "gradedPropPinDetail") (EVar "row")) (arm (PCon "Some" (PVar "pin")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "shownDetail"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "pin"))) (ELit (LString "")))) (arm (PCon "None") () (EVar "shownDetail")))) (DoLet false false (PVar "detail") (EIf (EBinOp "&&" (EApp (EVar "propResultPassed") (EVar "raw")) (EBinOp "==" (EVar "rawDetail") (ELit (LString "")))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "propResultCases") (EVar "raw"))))) (ELit (LString " tests passed"))) (EVar "rawDetail"))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "propRowPrefix") (EApp (EVar "propResultName") (EVar "raw"))) (EApp (EVar "propResultEngine") (EVar "raw"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "gradedPropHumanStatus") (EVar "row")))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "detail"))) (ELit (LString ")"))))) (DoLet false false PWild (EIf (EBinOp "==" (EApp (EVar "gradedPropStatus") (EVar "row")) (ELit (LString "pass"))) (ELit LUnit) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  Seed: ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "propResultSeed") (EVar "raw"))))) (ELit (LString "; Cases: "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "propResultCases") (EVar "raw"))))) (ELit (LString "")))))) (DoLet false false PWild (EMatch (EApp (EApp (EVar "printedPart") (EVar "ownDetail")) (EVar "fullDetail")) (arm (PLit (LString "")) () (ELit LUnit)) (arm (PVar "printed") () (EApp (EVar "putStrLn") (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "  ")) (EVar "$sec$s")))) (EApp (EVar "splitNl") (EVar "printed")))))))) (DoLet false false (PVar "nextTold") (EIf (EBinOp "&&" (EApp (EVar "isLongDetail") (EVar "ownDetail")) (EApp (EVar "isNone") (EApp (EApp (EVar "toldProp") (EVar "told")) (EVar "ownDetail")))) (EApp (EVar "Some") (ETuple (EVar "ownDetail") (EApp (EVar "propResultName") (EVar "raw")))) (EVar "told"))) (DoLet false false (PVar "restPassed") (EApp (EApp (EVar "printGradedPropRows") (EVar "nextTold")) (EVar "rest"))) (DoExpr (EBinOp "&&" (EApp (EVar "gradedPropPassed") (EVar "row")) (EVar "restPassed")))))
(DTypeSig false "printedPart" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "printedPart" ((PVar "plain") (PVar "full")) (EIf (EBinOp ">" (EApp (EVar "stringLength") (EVar "full")) (EApp (EVar "stringLength") (EVar "plain"))) (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EApp (EVar "stringLength") (EVar "plain")) (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "full"))) (EVar "full")) (EIf (EVar "otherwise") (ELit (LString "")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "toldProp" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "toldProp" ((PCon "Some" (PTuple (PVar "shown") (PVar "name"))) (PVar "detail")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "shown") (EVar "detail")) (EApp (EVar "isLongDetail") (EVar "detail"))) (EApp (EVar "Some") (EVar "name")) (EVar "None")))
(DFunDef false "toldProp" ((PCon "None") PWild) (EVar "None"))
(DTypeSig false "isLongDetail" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isLongDetail" ((PVar "detail")) (EApp (EVar "isSome") (EApp (EApp (EVar "indexOf") (ELit (LString "\n"))) (EVar "detail"))))
(DTypeSig false "gradedPropHumanStatus" (TyFun (TyCon "GradedProp") (TyCon "String")))
(DFunDef false "gradedPropHumanStatus" ((PVar "row")) (EIf (EBinOp "==" (EApp (EVar "gradedPropStatus") (EVar "row")) (ELit (LString "known-red"))) (ELit (LString "KNOWN-RED")) (EIf (EApp (EVar "gradedPropPassed") (EVar "row")) (ELit (LString "OK")) (EIf (EVar "otherwise") (ELit (LString "FAILED")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "printGradedTestRows" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "printGradedTestRows" ((PList) PWild PWild PWild) (EVar "True"))
(DFunDef false "printGradedTestRows" ((PList (PVar "engine")) (PVar "report") (PVar "target") (PVar "rows")) (EApp (EApp (EApp (EVar "printGradedTestGroup") (EVar "report")) (EVar "target")) (EApp (EApp (EVar "gradedTestsForEngine") (EApp (EVar "engineName") (EVar "engine"))) (EVar "rows"))))
(DFunDef false "printGradedTestRows" ((PVar "engines") (PVar "report") (PVar "target") (PVar "rows")) (EApp (EApp (EApp (EApp (EVar "printGradedTestEngineGroups") (EVar "engines")) (EVar "report")) (EVar "target")) (EVar "rows")))
(DTypeSig false "printGradedTestEngineGroups" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "printGradedTestEngineGroups" ((PVar "xs0") (PVar "report") (PVar "target") (PVar "rows")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "True")) (clause ((PCons (PVar "engine") (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "putStrLn") (ELit (LString "")))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "-- ")) (EApp (EVar "$core.display") (EApp (EVar "engineName") (EVar "engine")))) (ELit (LString " --"))))) (DoLet false false (PVar "passed") (EApp (EApp (EApp (EVar "printGradedTestGroup") (EVar "report")) (EVar "target")) (EApp (EApp (EVar "gradedTestsForEngine") (EApp (EVar "engineName") (EVar "engine"))) (EVar "rows")))) (DoLet false false (PVar "restPassed") (EApp (EVar "go") (EVar "rest"))) (DoExpr (EBinOp "&&" (EVar "passed") (EVar "restPassed"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "gradedTestsForEngine" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyApp (TyCon "List") (TyCon "GradedTest")))))
(DFunDef false "gradedTestsForEngine" (PWild (PList)) (EListLit))
(DFunDef false "gradedTestsForEngine" ((PVar "engine") (PCons (PVar "row") (PVar "rest"))) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "gradedTestsForEngine") (EVar "engine")) (EVar "rest"))) (DoLet false false (PTuple (PVar "rowEngine") PWild PWild PWild) (EApp (EVar "gradedTestRaw") (EVar "row"))) (DoExpr (EIf (EBinOp "==" (EVar "rowEngine") (EVar "engine")) (EBinOp "::" (EVar "row") (EVar "next")) (EVar "next")))))
(DTypeSig false "printGradedTestGroup" (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "printGradedTestGroup" ((PVar "report") (PVar "target") (PVar "rows")) (EMatch (EApp (EVar "unbuiltTests") (EVar "rows")) (arm (PCon "Some" PWild) () (EVar "False")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "printGradedTestSection") (EVar "report")) (EVar "target")) (EVar "rows")))))
(DTypeSig false "printGradedTestSection" (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "printGradedTestSection" ((PVar "report") (PVar "target") (PVar "rows")) (EBlock (DoLet false false (PVar "passed") (EApp (EApp (EApp (EVar "printGradedTestLines") (EVar "report")) (EVar "target")) (EApp (EApp (EVar "quietTestRows") (EVar "report")) (EVar "rows")))) (DoLet false false (PVar "passedCount") (EApp (EVar "cliCountPassedGradedTests") (EVar "rows"))) (DoLet false false (PTuple (PVar "failedCount") (PVar "errorCount")) (EApp (EVar "gradedTestHumanFailureCounts") (EVar "rows"))) (DoLet false false (PVar "knownRed") (EApp (EVar "knownRedCountTests") (EVar "rows"))) (DoLet false false (PVar "notRun") (EApp (EVar "gradedTestNotRunCount") (EVar "rows"))) (DoLet false false (PVar "total") (EApp (EVar "listLen") (EVar "rows"))) (DoExpr (EApp (EVar "seedBeforeSummary") (EBinOp "+" (EVar "failedCount") (EVar "errorCount")))) (DoExpr (EApp (EVar "putStr") (EBinOp "++" (ELit (LString "\n")) (EApp (EApp (EApp (EApp (EVar "summaryLineText") (EVar "target")) (EVar "plainKind")) (EVar "passedCount")) (EVar "total"))))) (DoExpr (EApp (EVar "putStr") (EApp (EApp (EApp (EApp (EVar "gradedTestSummarySuffix") (EVar "failedCount")) (EVar "errorCount")) (EVar "knownRed")) (EVar "notRun")))) (DoExpr (EApp (EVar "putStr") (ELit (LString "\n")))) (DoExpr (EVar "passed"))))
(DTypeSig false "printGradedTestLines" (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "printGradedTestLines" ((PVar "report") (PVar "target") (PVar "rows")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EVar "True")) (clause ((PVar "told") (PCons (PVar "row") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "engine") (PVar "name") (PVar "line") (PVar "raw")) (EApp (EVar "gradedTestRaw") (EVar "row"))) (DoLet false false (PVar "label") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " ["))) (EApp (EVar "$core.display") (EVar "engine"))) (ELit (LString "]")))) (DoExpr (EIf (EBinOp "==" (EVar "report") (EVar "EveryRow")) (EApp (EApp (EApp (EVar "printTestRunning") (EVar "target")) (EVar "line")) (EVar "label")) (ELit LUnit))) (DoLet false false PWild (EIf (EBinOp "==" (EApp (EVar "gradedTestStatus") (EVar "row")) (ELit (LString "known-red"))) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  known-red ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EVar "gradedTestPinDetailText") (EVar "row")))) (ELit (LString ")")))) (ELet false PWild (EApp (EApp (EApp (EApp (EApp (EVar "printTestVerdict") (EVar "target")) (EVar "told")) (EVar "line")) (EVar "label")) (EVar "raw")) (EMatch (EApp (EVar "gradedTestPinDetail") (EVar "row")) (arm (PCon "Some" (PVar "detail")) () (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "  pin: ")) (EApp (EVar "$core.display") (EVar "detail"))) (ELit (LString ""))))) (arm (PCon "None") () (ELit LUnit)))))) (DoLet false false (PVar "restPassed") (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "toldAfter") (EVar "told")) (EVar "line")) (EVar "raw"))) (EVar "rest"))) (DoExpr (EBinOp "&&" (EApp (EVar "gradedTestPassed") (EVar "row")) (EVar "restPassed"))))))) (EApp (EApp (EVar "go") (EVar "None")) (EVar "rows"))))
(DTypeSig false "toldAfter" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyCon "ExResult") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))))))
(DFunDef false "toldAfter" ((PVar "told") (PVar "line") (PVar "raw")) (EMatch (EApp (EVar "noVerdictText") (EVar "raw")) (arm (PLit (LString "")) () (EVar "told")) (arm (PVar "msg") () (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "toldLine") (EVar "told")) (EVar "msg"))) (EVar "told") (EApp (EVar "Some") (ETuple (EVar "msg") (EVar "line")))))))
(DTypeSig false "toldLine" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "toldLine" ((PCon "Some" (PTuple (PVar "shown") (PVar "line"))) (PVar "msg")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "shown") (EVar "msg")) (EApp (EVar "isSome") (EApp (EApp (EVar "indexOf") (ELit (LString "\n"))) (EVar "msg")))) (EApp (EVar "Some") (EVar "line")) (EVar "None")))
(DFunDef false "toldLine" ((PCon "None") PWild) (EVar "None"))
(DTypeSig true "gradedTestHumanFailureCounts" (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "gradedTestHumanFailureCounts" ((PList)) (ETuple (ELit (LInt 0)) (ELit (LInt 0))))
(DFunDef false "gradedTestHumanFailureCounts" ((PCons (PVar "row") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "failed") (PVar "errors")) (EApp (EVar "gradedTestHumanFailureCounts") (EVar "rest"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "gradedTestStatus") (EVar "row")) (ELit (LString "known-red"))) (ETuple (EVar "failed") (EVar "errors")) (EBlock (DoLet false false (PTuple PWild PWild PWild (PVar "raw")) (EApp (EVar "gradedTestRaw") (EVar "row"))) (DoExpr (EMatch (EVar "raw") (arm (PCon "Pass" PWild PWild) () (EIf (EApp (EVar "gradedTestPassed") (EVar "row")) (ETuple (EVar "failed") (EVar "errors")) (ETuple (EBinOp "+" (EVar "failed") (ELit (LInt 1))) (EVar "errors")))) (arm (PCon "Fail" PWild PWild PWild) () (ETuple (EBinOp "+" (EVar "failed") (ELit (LInt 1))) (EVar "errors"))) (arm (PCon "Errored" PWild) () (ETuple (EVar "failed") (EBinOp "+" (EVar "errors") (ELit (LInt 1))))) (arm PWild () (ETuple (EVar "failed") (EVar "errors"))))))))))
(DTypeSig true "gradedTestNotRunCount" (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyCon "Int")))
(DFunDef false "gradedTestNotRunCount" ((PVar "rows")) (EApp (EApp (EVar "count") (ELam ((PVar "row")) (EBlock (DoLet false false (PTuple PWild PWild PWild (PVar "raw")) (EApp (EVar "gradedTestRaw") (EVar "row"))) (DoExpr (EBinOp "&&" (EApp (EVar "didNotRun") (EVar "raw")) (EBinOp "/=" (EApp (EVar "gradedTestStatus") (EVar "row")) (ELit (LString "known-red")))))))) (EVar "rows")))
(DTypeSig false "gradedTestSummarySuffix" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "gradedTestSummarySuffix" ((PVar "failed") (PVar "errors") (PVar "knownRed") (PVar "notRun")) (EIf (EBinOp "==" (EBinOp "+" (EBinOp "+" (EBinOp "+" (EVar "failed") (EVar "errors")) (EVar "knownRed")) (EVar "notRun")) (ELit (LInt 0))) (ELit (LString "")) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "failed")))) (ELit (LString " failed, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "errors")))) (ELit (LString " errors, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "knownRed")))) (ELit (LString " known-red"))) (EApp (EVar "$core.display") (EApp (EVar "notRunPart") (EVar "notRun")))) (ELit (LString ")"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "gradedTestPinDetailText" (TyFun (TyCon "GradedTest") (TyCon "String")))
(DFunDef false "gradedTestPinDetailText" ((PVar "row")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "gradedTestPinDetail") (EVar "row"))))
(DTypeSig false "printTestRunning" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "printTestRunning" ((PVar "target") (PVar "line") (PVar "name")) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  running ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))
(DTypeSig false "quietDoctestRows" (TyFun (TyCon "Report") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Example") (TyCon "ExResult"))) (TyApp (TyCon "List") (TyTuple (TyCon "Example") (TyCon "ExResult"))))))
(DFunDef false "quietDoctestRows" ((PCon "EveryRow") (PVar "rows")) (EVar "rows"))
(DFunDef false "quietDoctestRows" ((PCon "OmitPlainPasses") (PVar "rows")) (EApp (EApp (EVar "filterList") (ELam ((PVar "row")) (EApp (EVar "not") (EApp (EVar "isPassResult") (EApp (EVar "snd") (EVar "row")))))) (EVar "rows")))
(DTypeSig false "isPassResult" (TyFun (TyCon "ExResult") (TyCon "Bool")))
(DFunDef false "isPassResult" ((PCon "Pass" PWild PWild)) (EVar "True"))
(DFunDef false "isPassResult" (PWild) (EVar "False"))
(DTypeSig false "gradedTestPlainPass" (TyFun (TyCon "GradedTest") (TyCon "Bool")))
(DFunDef false "gradedTestPlainPass" ((PVar "row")) (EBinOp "&&" (EApp (EVar "gradedTestPassed") (EVar "row")) (EApp (EVar "isNone") (EApp (EVar "gradedTestPinDetail") (EVar "row")))))
(DTypeSig false "gradedPropPlainPass" (TyFun (TyCon "GradedProp") (TyCon "Bool")))
(DFunDef false "gradedPropPlainPass" ((PVar "row")) (EBinOp "&&" (EApp (EVar "gradedPropPassed") (EVar "row")) (EApp (EVar "isNone") (EApp (EVar "gradedPropPinDetail") (EVar "row")))))
(DTypeSig false "quietTestRows" (TyFun (TyCon "Report") (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyApp (TyCon "List") (TyCon "GradedTest")))))
(DFunDef false "quietTestRows" ((PCon "EveryRow") (PVar "rows")) (EVar "rows"))
(DFunDef false "quietTestRows" ((PCon "OmitPlainPasses") (PVar "rows")) (EApp (EApp (EVar "filterList") (ELam ((PVar "row")) (EApp (EVar "not") (EApp (EVar "gradedTestPlainPass") (EVar "row"))))) (EVar "rows")))
(DTypeSig true "quietPropRows" (TyFun (TyCon "Report") (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyApp (TyCon "List") (TyCon "GradedProp")))))
(DFunDef false "quietPropRows" ((PCon "EveryRow") (PVar "rows")) (EVar "rows"))
(DFunDef false "quietPropRows" ((PCon "OmitPlainPasses") (PVar "rows")) (EApp (EApp (EVar "filterList") (ELam ((PVar "row")) (EApp (EVar "not") (EApp (EVar "gradedPropPlainPass") (EVar "row"))))) (EVar "rows")))
(DTypeSig false "indentVerdictMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "indentVerdictMsg" ((PVar "msg")) (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "       ")) (EVar "$sec$s")))) (EApp (EVar "splitNl") (EVar "msg")))))
(DTypeSig false "printTestVerdict" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "ExResult") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "printTestVerdict" ((PVar "target") (PVar "told") (PVar "line") (PVar "name") (PVar "result")) (EBlock (DoLet false false (PVar "loc") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString "")))) (DoExpr (EMatch (EVar "result") (arm (PCon "Pass" PWild PWild) () (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ok   ")) (EApp (EVar "$core.display") (EVar "loc"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (arm (PCon "Fail" (PVar "msg") PWild PWild) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  FAIL ")) (EApp (EVar "$core.display") (EVar "loc"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "putStrLn") (EApp (EVar "indentVerdictMsg") (EVar "msg")))))) (arm (PCon "Errored" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  FAIL ")) (EApp (EVar "$core.display") (EVar "loc"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "putStrLn") (EApp (EVar "indentVerdictMsg") (EApp (EApp (EApp (EApp (EVar "erroredText") (EVar "target")) (EVar "told")) (EVar "result")) (EVar "msg"))))))) (arm (PCon "Unbuilt" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  NOT RUN ")) (EApp (EVar "$core.display") (EVar "loc"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "putStrLn") (EApp (EVar "indentVerdictMsg") (EApp (EApp (EApp (EApp (EVar "erroredText") (EVar "target")) (EVar "told")) (EVar "result")) (EVar "why"))))))) (arm (PCon "Unrun" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  NOT RUN ")) (EApp (EVar "$core.display") (EVar "loc"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "putStrLn") (EApp (EVar "indentVerdictMsg") (EApp (EApp (EApp (EApp (EVar "erroredText") (EVar "target")) (EVar "told")) (EVar "result")) (EVar "why")))))))))))
(DTypeSig false "erroredText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "ExResult") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "erroredText" ((PVar "target") (PVar "told") (PVar "result") (PVar "msg")) (EMatch (EApp (EApp (EVar "toldLine") (EVar "told")) (EApp (EVar "noVerdictText") (EVar "result"))) (arm (PCon "Some" (PVar "first")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the same error as ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "first")))) (ELit (LString ", above")))) (arm (PCon "None") () (EVar "msg"))))
(DTypeSig true "cliCountPassedGradedProps" (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyCon "Int")))
(DFunDef false "cliCountPassedGradedProps" ((PVar "rows")) (EApp (EApp (EVar "count") (ELam ((PVar "row")) (EBinOp "&&" (EApp (EVar "propResultPassed") (EApp (EVar "gradedPropRaw") (EVar "row"))) (EApp (EVar "gradedPropPassed") (EVar "row"))))) (EVar "rows")))
(DTypeSig true "cliCountFailedGradedProps" (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyCon "Int")))
(DFunDef false "cliCountFailedGradedProps" ((PVar "rows")) (EApp (EApp (EVar "count") (ELam ((PVar "row")) (EApp (EVar "not") (EApp (EVar "gradedPropPassed") (EVar "row"))))) (EVar "rows")))
(DTypeSig true "cliCountPassedGradedTests" (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyCon "Int")))
(DFunDef false "cliCountPassedGradedTests" ((PList)) (ELit (LInt 0)))
(DFunDef false "cliCountPassedGradedTests" ((PCons (PVar "row") (PVar "rest"))) (EBlock (DoLet false false (PTuple PWild PWild PWild (PVar "raw")) (EApp (EVar "gradedTestRaw") (EVar "row"))) (DoExpr (EBinOp "+" (EIf (EBinOp "&&" (EApp (EVar "rawTestPassed") (EVar "raw")) (EApp (EVar "gradedTestPassed") (EVar "row"))) (ELit (LInt 1)) (ELit (LInt 0))) (EApp (EVar "cliCountPassedGradedTests") (EVar "rest"))))))
(DTypeSig true "cliCountFailedGradedTests" (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyCon "Int")))
(DFunDef false "cliCountFailedGradedTests" ((PVar "rows")) (EApp (EApp (EVar "count") (ELam ((PVar "row")) (EApp (EVar "not") (EApp (EVar "gradedTestPassed") (EVar "row"))))) (EVar "rows")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "doctest") ((mem "Example" false) (mem "ExResult" true) (mem "NotRun" false) (mem "withoutPrinted" false) (mem "RunResult" false) (mem "Engine" false) (mem "engineName" false) (mem "doctestFailSuffix" false) (mem "printDoctestDetails" false) (mem "runDetails" false) (mem "runPassed" false) (mem "runFailed" false) (mem "runErrors" false) (mem "runUnrun" false) (mem "didNotRun" false) (mem "noVerdictText" false) (mem "notRunPart" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "propResultName" false) (mem "propResultPassed" false) (mem "propResultDetail" false) (mem "propResultEngine" false) (mem "propResultSeed" false) (mem "propResultCases" false) (mem "propResultFailureKind" false) (mem "PropFailureKind" true))))
(DUse false (UseGroup ("tools" "test_pins_report") ((mem "rawTestPassed" false) (mem "GradedProp" false) (mem "GradedTest" false) (mem "gradedPropPassed" false) (mem "gradedTestPassed" false) (mem "gradedPropRaw" false) (mem "gradedTestRaw" false) (mem "knownRedCountProps" false) (mem "knownRedCountTests" false) (mem "gradedPropStatus" false) (mem "gradedPropPinDetail" false) (mem "gradedTestStatus" false) (mem "gradedTestPinDetail" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "joinNl" false) (mem "filterList" false) (mem "isNonEmptyL" false) (mem "joinWith" false) (mem "lookupAssoc" false) (mem "splitNl" false))))
(DUse false (UseGroup ("string") ((mem "indexOf" false) (mem "splitOnce" false))))
(DUse false (UseGroup ("list") ((mem "somes" false) (mem "unique" false) (mem "uniqueBy" false))))
(DUse false (UseGroup ("json") ((mem "Json" true))))
(DUse false (UseGroup ("tools" "test_gate") ((mem "TestReportError" false) (mem "notRunLine" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "Report" true))))
(DUse false (UseGroup ("tools" "test_seed") ((mem "seedBeforeSummary" false))))
(DData Public "GradedReport" () ((variant "GradedReport" (ConNamed (field "doctests" (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult")))) (field "props" (TyApp (TyCon "List") (TyCon "GradedProp"))) (field "propLines" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))) (field "tests" (TyApp (TyCon "List") (TyCon "GradedTest"))) (field "notRun" (TyApp (TyCon "List") (TyCon "NotRun")))))) ())
(DTypeSig true "propLineField" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "GradedProp") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "propLineField" ((PVar "lines") (PVar "row")) (EApp (EMethodRef "toList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "line")) (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EVar "line"))))) (EApp (EApp (EVar "lookupAssoc") (EApp (EVar "propResultName") (EApp (EVar "gradedPropRaw") (EVar "row")))) (EVar "lines")))))
(DTypeSig true "gradedRows" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")) (TyCon "GradedReport")))
(DFunDef false "gradedRows" ((PVar "outcome")) (EApp (EApp (EVar "resultOr") (ERecordCreate "GradedReport" ((fa "doctests" (EListLit)) (fa "props" (EListLit)) (fa "propLines" (EListLit)) (fa "tests" (EListLit)) (fa "notRun" (EListLit))))) (EVar "outcome")))
(DTypeSig true "reportDoctests" (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyCon "RunResult") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally")))))))
(DFunDef false "reportDoctests" ((PVar "report") (PVar "target") (PVar "result")) (EBlock (DoLet false false (PVar "unbuilt") (EApp (EMethodRef "toList") (EApp (EVar "unbuiltReason") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "runDetails") (EVar "result")))))) (DoExpr (EMatch (EVar "unbuilt") (arm (PList) () (EApp (EApp (EApp (EVar "printDoctests") (EVar "report")) (EVar "target")) (EVar "result"))) (arm PWild () (ELit LUnit)))) (DoExpr (ETuple (EBinOp "&&" (EBinOp "==" (EApp (EVar "runFailed") (EVar "result")) (ELit (LInt 0))) (EBinOp "==" (EApp (EVar "runErrors") (EVar "result")) (ELit (LInt 0)))) (ERecordCreate "Tally" ((fa "tallyPassed" (EApp (EVar "runPassed") (EVar "result"))) (fa "tallyFailed" (EBinOp "+" (EApp (EVar "runFailed") (EVar "result")) (EApp (EVar "runErrors") (EVar "result")))) (fa "tallyErrors" (EBinOp "-" (EApp (EVar "runErrors") (EVar "result")) (EApp (EVar "runUnrun") (EVar "result")))) (fa "tallyKnownRed" (ELit (LInt 0))) (fa "tallyNotRun" (EApp (EVar "runUnrun") (EVar "result"))) (fa "tallyUnbuilt" (EVar "unbuilt"))))))))
(DTypeSig false "printDoctests" (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyCon "RunResult") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "printDoctests" ((PVar "report") (PVar "target") (PVar "result")) (EBlock (DoExpr (EApp (EApp (EVar "printDoctestDetails") (EVar "target")) (EApp (EApp (EVar "quietDoctestRows") (EVar "report")) (EApp (EVar "runDetails") (EVar "result"))))) (DoLet false false (PVar "total") (EBinOp "+" (EBinOp "+" (EApp (EVar "runPassed") (EVar "result")) (EApp (EVar "runFailed") (EVar "result"))) (EApp (EVar "runErrors") (EVar "result")))) (DoExpr (EApp (EVar "seedBeforeSummary") (EBinOp "-" (EBinOp "-" (EVar "total") (EApp (EVar "runPassed") (EVar "result"))) (EApp (EVar "runUnrun") (EVar "result"))))) (DoExpr (EApp (EVar "putStr") (EBinOp "++" (ELit (LString "\n")) (EApp (EApp (EApp (EApp (EVar "summaryLineText") (EVar "target")) (EVar "plainKind")) (EApp (EVar "runPassed") (EVar "result"))) (EVar "total"))))) (DoExpr (EApp (EVar "putStr") (EApp (EVar "doctestFailSuffix") (EVar "result")))) (DoExpr (EApp (EVar "putStr") (ELit (LString "\n"))))))
(DTypeSig false "unbuiltReason" (TyFun (TyApp (TyCon "List") (TyCon "ExResult")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "unbuiltReason" ((PVar "results")) (EMatch (EApp (EApp (EMethodRef "traverse") (EVar "unbuiltText")) (EVar "results")) (arm (PCon "Some" (PCons (PVar "reason") PWild)) () (EApp (EVar "Some") (EVar "reason"))) (arm PWild () (EVar "None"))))
(DTypeSig false "unbuiltText" (TyFun (TyCon "ExResult") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "unbuiltText" ((PCon "Unbuilt" (PVar "why"))) (EApp (EVar "Some") (EVar "why")))
(DFunDef false "unbuiltText" (PWild) (EVar "None"))
(DTypeSig false "unbuiltTests" (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "unbuiltTests" ((PVar "rows")) (EIf (EApp (EApp (EDictApp "any") (EVar "gradedTestPassed")) (EVar "rows")) (EVar "None") (EIf (EVar "otherwise") (EApp (EVar "unbuiltReason") (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EBlock (DoLet false false (PTuple PWild PWild PWild (PVar "raw")) (EApp (EVar "gradedTestRaw") (EVar "row"))) (DoExpr (EVar "raw"))))) (EVar "rows"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "unbuiltProps" (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "unbuiltProps" ((PVar "rows")) (EIf (EApp (EApp (EDictApp "any") (EVar "gradedPropPassed")) (EVar "rows")) (EVar "None") (EIf (EVar "otherwise") (EApp (EVar "unbuiltReason") (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EBlock (DoLet false false (PVar "raw") (EApp (EVar "gradedPropRaw") (EVar "row"))) (DoExpr (EMatch (EApp (EVar "propResultFailureKind") (EVar "raw")) (arm (PCon "Some" (PCon "PropBuildError")) () (EApp (EVar "Unbuilt") (EApp (EVar "propResultDetail") (EVar "raw")))) (arm PWild () (EApp (EVar "Errored") (EApp (EVar "propResultDetail") (EVar "raw"))))))))) (EVar "rows"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "unbuiltReasons" (TyFun (TyCon "GradedReport") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "unbuiltReasons" ((PVar "graded")) (EBlock (DoLet false false (PVar "doctests") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple PWild (PVar "run"))) (EApp (EVar "unbuiltReason") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "runDetails") (EVar "run")))))) (EFieldAccess (EVar "graded") "doctests"))) (DoExpr (EApp (EVar "distinctReasons") (EBinOp "++" (EBinOp "++" (EVar "doctests") (EApp (EMethodRef "toList") (EApp (EVar "unbuiltProps") (EFieldAccess (EVar "graded") "props")))) (EApp (EVar "unbuiltTestReasons") (EFieldAccess (EVar "graded") "tests")))))))
(DTypeSig true "unbuiltTestReasons" (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "unbuiltTestReasons" ((PVar "rows")) (EBlock (DoLet false true (PVar "engineOf") (ELam ((PVar "row")) (EBlock (DoLet false false (PTuple (PVar "engine") PWild PWild PWild) (EApp (EVar "gradedTestRaw") (EVar "row"))) (DoExpr (EVar "engine"))))) (DoLet false false (PVar "engines") (EApp (EVar "unique") (EApp (EApp (EMethodRef "map") (EVar "engineOf")) (EVar "rows")))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "engine")) (EApp (EVar "unbuiltTests") (EApp (EApp (EVar "gradedTestsForEngine") (EVar "engine")) (EVar "rows"))))) (EVar "engines")))))
(DTypeSig false "distinctReasons" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "distinctReasons" () (EApp (EVar "uniqueBy") (EApp (EApp (EVar "on") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "==" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "afterRunner"))))
(DTypeSig false "afterRunner" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "afterRunner" ((PVar "reason")) (EApp (EApp (EApp (EVar "option") (EVar "reason")) (EVar "snd")) (EApp (EApp (EVar "splitOnce") (ELit (LString " runner: "))) (EVar "reason"))))
(DTypeSig true "printUnbuilt" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Tally")) (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "printUnbuilt" ((PVar "target") (PVar "tallies")) (EBlock (DoLet false false (PVar "whole") (EApp (EApp (EApp (EMethodRef "fold") (EVar "tallyAdd")) (EVar "noTally")) (EVar "tallies"))) (DoExpr (EMatch (EApp (EVar "distinctReasons") (EFieldAccess (EVar "whole") "tallyUnbuilt")) (arm (PList) () (EVar "False")) (arm (PVar "reasons") () (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "reason")) (EApp (EVar "putStrLn") (EApp (EVar "indentVerdictMsg") (EVar "reason"))))) (EVar "reasons"))) (DoLet false false (PVar "none") (EBinOp "==" (EFieldAccess (EVar "whole") "tallyNotRun") (EApp (EVar "tallyRows") (EVar "whole")))) (DoExpr (EIf (EVar "none") (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "\n")) (EApp (EVar "$core.display") (EApp (EApp (EVar "notRunLine") (EVar "target")) (ELit (LString "build failed"))))) (ELit (LString "")))) (ELit LUnit))) (DoExpr (EVar "none"))))))))
(DData Public "Tally" () ((variant "Tally" (ConNamed (field "tallyPassed" (TyCon "Int")) (field "tallyFailed" (TyCon "Int")) (field "tallyErrors" (TyCon "Int")) (field "tallyKnownRed" (TyCon "Int")) (field "tallyNotRun" (TyCon "Int")) (field "tallyUnbuilt" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "noTally" (TyCon "Tally"))
(DFunDef false "noTally" () (ERecordCreate "Tally" ((fa "tallyPassed" (ELit (LInt 0))) (fa "tallyFailed" (ELit (LInt 0))) (fa "tallyErrors" (ELit (LInt 0))) (fa "tallyKnownRed" (ELit (LInt 0))) (fa "tallyNotRun" (ELit (LInt 0))) (fa "tallyUnbuilt" (EListLit)))))
(DTypeSig true "tallyAdd" (TyFun (TyCon "Tally") (TyFun (TyCon "Tally") (TyCon "Tally"))))
(DFunDef false "tallyAdd" ((PVar "a") (PVar "b")) (ERecordCreate "Tally" ((fa "tallyPassed" (EBinOp "+" (EFieldAccess (EVar "a") "tallyPassed") (EFieldAccess (EVar "b") "tallyPassed"))) (fa "tallyFailed" (EBinOp "+" (EFieldAccess (EVar "a") "tallyFailed") (EFieldAccess (EVar "b") "tallyFailed"))) (fa "tallyErrors" (EBinOp "+" (EFieldAccess (EVar "a") "tallyErrors") (EFieldAccess (EVar "b") "tallyErrors"))) (fa "tallyKnownRed" (EBinOp "+" (EFieldAccess (EVar "a") "tallyKnownRed") (EFieldAccess (EVar "b") "tallyKnownRed"))) (fa "tallyNotRun" (EBinOp "+" (EFieldAccess (EVar "a") "tallyNotRun") (EFieldAccess (EVar "b") "tallyNotRun"))) (fa "tallyUnbuilt" (EBinOp "++" (EFieldAccess (EVar "a") "tallyUnbuilt") (EFieldAccess (EVar "b") "tallyUnbuilt"))))))
(DTypeSig false "tallyRows" (TyFun (TyCon "Tally") (TyCon "Int")))
(DFunDef false "tallyRows" ((PVar "t")) (EBinOp "+" (EBinOp "+" (EFieldAccess (EVar "t") "tallyPassed") (EFieldAccess (EVar "t") "tallyFailed")) (EFieldAccess (EVar "t") "tallyKnownRed")))
(DTypeSig true "printTotalLine" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Tally")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "printTotalLine" ((PVar "engines") (PVar "target") (PVar "tallies")) (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EDictApp "count") (ELam ((PVar "t")) (EBinOp ">" (EApp (EVar "tallyRows") (EVar "t")) (ELit (LInt 0))))) (EVar "tallies"))) (DoLet false false (PVar "several") (EBinOp "||" (EBinOp ">=" (EVar "shown") (ELit (LInt 2))) (EBinOp "&&" (EBinOp ">=" (EVar "shown") (ELit (LInt 1))) (EBinOp ">=" (EApp (EVar "listLen") (EVar "engines")) (ELit (LInt 2)))))) (DoLet false false (PVar "unbuilt") (EApp (EApp (EDictApp "any") (ELam ((PVar "t")) (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "t") "tallyUnbuilt")))) (EVar "tallies"))) (DoExpr (EIf (EBinOp "||" (EVar "several") (EVar "unbuilt")) (EApp (EVar "putStrLn") (EBinOp "++" (ELit (LString "\n")) (EApp (EApp (EVar "totalLineText") (EVar "target")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "tallyAdd")) (EVar "noTally")) (EVar "tallies"))))) (ELit LUnit)))))
(DTypeSig false "totalLineText" (TyFun (TyCon "String") (TyFun (TyCon "Tally") (TyCon "String"))))
(DFunDef false "totalLineText" ((PVar "target") (PVar "t")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "summaryLineText") (EVar "target")) (EVar "totalKind")) (EFieldAccess (EVar "t") "tallyPassed")) (EApp (EVar "tallyRows") (EVar "t"))) (EApp (EVar "totalLineSuffix") (EVar "t"))))
(DTypeSig false "summaryLineText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "summaryLineText" ((PVar "target") (PVar "kind") (PVar "passed") (PVar "total")) (EBinOp "++" (EApp (EApp (EVar "summaryLead") (EVar "target")) (EVar "kind")) (EApp (EApp (EVar "summaryCounts") (EVar "passed")) (EVar "total"))))
(DTypeSig true "summaryLead" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "summaryLead" ((PVar "target") (PVar "kind")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString ""))))
(DTypeSig true "plainKind" (TyCon "String"))
(DFunDef false "plainKind" () (ELit (LString "")))
(DTypeSig true "totalKind" (TyCon "String"))
(DFunDef false "totalKind" () (ELit (LString "total ")))
(DTypeSig true "propertyKind" (TyCon "String"))
(DFunDef false "propertyKind" () (ELit (LString "properties ")))
(DTypeSig true "summaryCounts" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "summaryCounts" ((PVar "passed") (PVar "total")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "passed")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "countsSep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "total")))) (ELit (LString " passed"))))
(DTypeSig true "countsSep" (TyCon "String"))
(DFunDef false "countsSep" () (ELit (LString "/")))
(DTypeSig true "notRunClosing" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "notRunClosing" ((PVar "target") (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "summaryLead") (EVar "target")) (EVar "plainKind")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "notRunWords"))) (ELit (LString ""))))
(DTypeSig true "notRunWords" (TyCon "String"))
(DFunDef false "notRunWords" () (ELit (LString "not run, which fails the run")))
(DTypeSig false "propRowPrefix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "propRowPrefix" ((PVar "name") (PVar "engine")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "propRowLead"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "\" ["))) (EApp (EVar "$core.display") (EVar "engine"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "propRowArrow"))) (ELit (LString ""))))
(DTypeSig true "propRowLead" (TyCon "String"))
(DFunDef false "propRowLead" () (ELit (LString "Testing \"")))
(DTypeSig true "propRowArrow" (TyCon "String"))
(DFunDef false "propRowArrow" () (ELit (LString "] ... ")))
(DTypeSig false "totalLineSuffix" (TyFun (TyCon "Tally") (TyCon "String")))
(DFunDef false "totalLineSuffix" ((PVar "t")) (EBlock (DoLet false false (PVar "e") (EFieldAccess (EVar "t") "tallyErrors")) (DoLet false false (PVar "k") (EFieldAccess (EVar "t") "tallyKnownRed")) (DoLet false false (PVar "n") (EFieldAccess (EVar "t") "tallyNotRun")) (DoLet false false (PVar "f") (EBinOp "-" (EBinOp "-" (EFieldAccess (EVar "t") "tallyFailed") (EVar "e")) (EVar "n"))) (DoLet false false (PVar "parts") (EListLit (EIf (EBinOp "||" (EBinOp ">" (EVar "f") (ELit (LInt 0))) (EBinOp "==" (EBinOp "+" (EVar "e") (EVar "n")) (ELit (LInt 0)))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "f")))) (ELit (LString " failed")))) (EVar "None")) (EIf (EBinOp ">" (EVar "e") (ELit (LInt 0))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "e")))) (ELit (LString " errors")))) (EVar "None")) (EIf (EBinOp ">" (EVar "k") (ELit (LInt 0))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString " known-red")))) (EVar "None")) (EIf (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " not run")))) (EVar "None")))) (DoExpr (EIf (EBinOp "==" (EBinOp "+" (EBinOp "+" (EBinOp "+" (EVar "f") (EVar "e")) (EVar "k")) (EVar "n")) (ELit (LInt 0))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EVar "somes") (EVar "parts"))))) (ELit (LString ")")))))))
(DTypeSig true "printPropSummary" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "printPropSummary" (PWild (PList)) (ELit LUnit))
(DFunDef false "printPropSummary" ((PVar "target") (PVar "rows")) (EBlock (DoExpr (EApp (EVar "seedBeforeSummary") (EApp (EVar "cliCountFailedGradedProps") (EVar "rows")))) (DoExpr (EApp (EVar "putStr") (EBinOp "++" (ELit (LString "\n")) (EApp (EApp (EApp (EApp (EVar "summaryLineText") (EVar "target")) (EVar "propertyKind")) (EApp (EVar "cliCountPassedGradedProps") (EVar "rows"))) (EApp (EVar "listLen") (EVar "rows")))))) (DoExpr (EApp (EVar "putStr") (EApp (EApp (EApp (EApp (EVar "gradedTestSummarySuffix") (EApp (EVar "cliCountFailedGradedProps") (EVar "rows"))) (ELit (LInt 0))) (EApp (EVar "knownRedCountProps") (EVar "rows"))) (ELit (LInt 0))))) (DoExpr (EApp (EVar "putStr") (ELit (LString "\n"))))))
(DTypeSig true "printGradedPropRows" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "printGradedPropRows" (PWild (PList)) (EVar "True"))
(DFunDef false "printGradedPropRows" ((PVar "told") (PCons (PVar "row") (PVar "rest"))) (EBlock (DoLet false false (PVar "raw") (EApp (EVar "gradedPropRaw") (EVar "row"))) (DoLet false false (PVar "fullDetail") (EApp (EVar "propResultDetail") (EVar "raw"))) (DoLet false false (PVar "ownDetail") (EApp (EVar "withoutPrinted") (EVar "fullDetail"))) (DoLet false false (PVar "shownDetail") (EMatch (EApp (EApp (EVar "toldProp") (EVar "told")) (EVar "ownDetail")) (arm (PCon "Some" (PVar "first")) () (EBinOp "++" (EBinOp "++" (ELit (LString "the same error as \"")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString "\", above")))) (arm (PCon "None") () (EVar "ownDetail")))) (DoLet false false (PVar "rawDetail") (EMatch (EApp (EVar "gradedPropPinDetail") (EVar "row")) (arm (PCon "Some" (PVar "pin")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "shownDetail"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "pin"))) (ELit (LString "")))) (arm (PCon "None") () (EVar "shownDetail")))) (DoLet false false (PVar "detail") (EIf (EBinOp "&&" (EApp (EVar "propResultPassed") (EVar "raw")) (EBinOp "==" (EVar "rawDetail") (ELit (LString "")))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "propResultCases") (EVar "raw"))))) (ELit (LString " tests passed"))) (EVar "rawDetail"))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "propRowPrefix") (EApp (EVar "propResultName") (EVar "raw"))) (EApp (EVar "propResultEngine") (EVar "raw"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "gradedPropHumanStatus") (EVar "row")))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "detail"))) (ELit (LString ")"))))) (DoLet false false PWild (EIf (EBinOp "==" (EApp (EVar "gradedPropStatus") (EVar "row")) (ELit (LString "pass"))) (ELit LUnit) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  Seed: ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "propResultSeed") (EVar "raw"))))) (ELit (LString "; Cases: "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "propResultCases") (EVar "raw"))))) (ELit (LString "")))))) (DoLet false false PWild (EMatch (EApp (EApp (EVar "printedPart") (EVar "ownDetail")) (EVar "fullDetail")) (arm (PLit (LString "")) () (ELit LUnit)) (arm (PVar "printed") () (EApp (EVar "putStrLn") (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "  ")) (EVar "$sec$s")))) (EApp (EVar "splitNl") (EVar "printed")))))))) (DoLet false false (PVar "nextTold") (EIf (EBinOp "&&" (EApp (EVar "isLongDetail") (EVar "ownDetail")) (EApp (EVar "isNone") (EApp (EApp (EVar "toldProp") (EVar "told")) (EVar "ownDetail")))) (EApp (EVar "Some") (ETuple (EVar "ownDetail") (EApp (EVar "propResultName") (EVar "raw")))) (EVar "told"))) (DoLet false false (PVar "restPassed") (EApp (EApp (EVar "printGradedPropRows") (EVar "nextTold")) (EVar "rest"))) (DoExpr (EBinOp "&&" (EApp (EVar "gradedPropPassed") (EVar "row")) (EVar "restPassed")))))
(DTypeSig false "printedPart" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "printedPart" ((PVar "plain") (PVar "full")) (EIf (EBinOp ">" (EApp (EVar "stringLength") (EVar "full")) (EApp (EVar "stringLength") (EVar "plain"))) (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EApp (EVar "stringLength") (EVar "plain")) (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "full"))) (EVar "full")) (EIf (EVar "otherwise") (ELit (LString "")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "toldProp" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "toldProp" ((PCon "Some" (PTuple (PVar "shown") (PVar "name"))) (PVar "detail")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "shown") (EVar "detail")) (EApp (EVar "isLongDetail") (EVar "detail"))) (EApp (EVar "Some") (EVar "name")) (EVar "None")))
(DFunDef false "toldProp" ((PCon "None") PWild) (EVar "None"))
(DTypeSig false "isLongDetail" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isLongDetail" ((PVar "detail")) (EApp (EVar "isSome") (EApp (EApp (EVar "indexOf") (ELit (LString "\n"))) (EVar "detail"))))
(DTypeSig false "gradedPropHumanStatus" (TyFun (TyCon "GradedProp") (TyCon "String")))
(DFunDef false "gradedPropHumanStatus" ((PVar "row")) (EIf (EBinOp "==" (EApp (EVar "gradedPropStatus") (EVar "row")) (ELit (LString "known-red"))) (ELit (LString "KNOWN-RED")) (EIf (EApp (EVar "gradedPropPassed") (EVar "row")) (ELit (LString "OK")) (EIf (EVar "otherwise") (ELit (LString "FAILED")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "printGradedTestRows" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "printGradedTestRows" ((PList) PWild PWild PWild) (EVar "True"))
(DFunDef false "printGradedTestRows" ((PList (PVar "engine")) (PVar "report") (PVar "target") (PVar "rows")) (EApp (EApp (EApp (EVar "printGradedTestGroup") (EVar "report")) (EVar "target")) (EApp (EApp (EVar "gradedTestsForEngine") (EApp (EVar "engineName") (EVar "engine"))) (EVar "rows"))))
(DFunDef false "printGradedTestRows" ((PVar "engines") (PVar "report") (PVar "target") (PVar "rows")) (EApp (EApp (EApp (EApp (EVar "printGradedTestEngineGroups") (EVar "engines")) (EVar "report")) (EVar "target")) (EVar "rows")))
(DTypeSig false "printGradedTestEngineGroups" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "printGradedTestEngineGroups" ((PVar "xs0") (PVar "report") (PVar "target") (PVar "rows")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "True")) (clause ((PCons (PVar "engine") (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "putStrLn") (ELit (LString "")))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "-- ")) (EApp (EVar "$core.display") (EApp (EVar "engineName") (EVar "engine")))) (ELit (LString " --"))))) (DoLet false false (PVar "passed") (EApp (EApp (EApp (EVar "printGradedTestGroup") (EVar "report")) (EVar "target")) (EApp (EApp (EVar "gradedTestsForEngine") (EApp (EVar "engineName") (EVar "engine"))) (EVar "rows")))) (DoLet false false (PVar "restPassed") (EApp (EVar "go") (EVar "rest"))) (DoExpr (EBinOp "&&" (EVar "passed") (EVar "restPassed"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "gradedTestsForEngine" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyApp (TyCon "List") (TyCon "GradedTest")))))
(DFunDef false "gradedTestsForEngine" (PWild (PList)) (EListLit))
(DFunDef false "gradedTestsForEngine" ((PVar "engine") (PCons (PVar "row") (PVar "rest"))) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "gradedTestsForEngine") (EVar "engine")) (EVar "rest"))) (DoLet false false (PTuple (PVar "rowEngine") PWild PWild PWild) (EApp (EVar "gradedTestRaw") (EVar "row"))) (DoExpr (EIf (EBinOp "==" (EVar "rowEngine") (EVar "engine")) (EBinOp "::" (EVar "row") (EVar "next")) (EVar "next")))))
(DTypeSig false "printGradedTestGroup" (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "printGradedTestGroup" ((PVar "report") (PVar "target") (PVar "rows")) (EMatch (EApp (EVar "unbuiltTests") (EVar "rows")) (arm (PCon "Some" PWild) () (EVar "False")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "printGradedTestSection") (EVar "report")) (EVar "target")) (EVar "rows")))))
(DTypeSig false "printGradedTestSection" (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "printGradedTestSection" ((PVar "report") (PVar "target") (PVar "rows")) (EBlock (DoLet false false (PVar "passed") (EApp (EApp (EApp (EVar "printGradedTestLines") (EVar "report")) (EVar "target")) (EApp (EApp (EVar "quietTestRows") (EVar "report")) (EVar "rows")))) (DoLet false false (PVar "passedCount") (EApp (EVar "cliCountPassedGradedTests") (EVar "rows"))) (DoLet false false (PTuple (PVar "failedCount") (PVar "errorCount")) (EApp (EVar "gradedTestHumanFailureCounts") (EVar "rows"))) (DoLet false false (PVar "knownRed") (EApp (EVar "knownRedCountTests") (EVar "rows"))) (DoLet false false (PVar "notRun") (EApp (EVar "gradedTestNotRunCount") (EVar "rows"))) (DoLet false false (PVar "total") (EApp (EVar "listLen") (EVar "rows"))) (DoExpr (EApp (EVar "seedBeforeSummary") (EBinOp "+" (EVar "failedCount") (EVar "errorCount")))) (DoExpr (EApp (EVar "putStr") (EBinOp "++" (ELit (LString "\n")) (EApp (EApp (EApp (EApp (EVar "summaryLineText") (EVar "target")) (EVar "plainKind")) (EVar "passedCount")) (EVar "total"))))) (DoExpr (EApp (EVar "putStr") (EApp (EApp (EApp (EApp (EVar "gradedTestSummarySuffix") (EVar "failedCount")) (EVar "errorCount")) (EVar "knownRed")) (EVar "notRun")))) (DoExpr (EApp (EVar "putStr") (ELit (LString "\n")))) (DoExpr (EVar "passed"))))
(DTypeSig false "printGradedTestLines" (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "printGradedTestLines" ((PVar "report") (PVar "target") (PVar "rows")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EVar "True")) (clause ((PVar "told") (PCons (PVar "row") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "engine") (PVar "name") (PVar "line") (PVar "raw")) (EApp (EVar "gradedTestRaw") (EVar "row"))) (DoLet false false (PVar "label") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " ["))) (EApp (EVar "$core.display") (EVar "engine"))) (ELit (LString "]")))) (DoExpr (EIf (EBinOp "==" (EVar "report") (EVar "EveryRow")) (EApp (EApp (EApp (EVar "printTestRunning") (EVar "target")) (EVar "line")) (EVar "label")) (ELit LUnit))) (DoLet false false PWild (EIf (EBinOp "==" (EApp (EVar "gradedTestStatus") (EVar "row")) (ELit (LString "known-red"))) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  known-red ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EVar "gradedTestPinDetailText") (EVar "row")))) (ELit (LString ")")))) (ELet false PWild (EApp (EApp (EApp (EApp (EApp (EVar "printTestVerdict") (EVar "target")) (EVar "told")) (EVar "line")) (EVar "label")) (EVar "raw")) (EMatch (EApp (EVar "gradedTestPinDetail") (EVar "row")) (arm (PCon "Some" (PVar "detail")) () (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "  pin: ")) (EApp (EVar "$core.display") (EVar "detail"))) (ELit (LString ""))))) (arm (PCon "None") () (ELit LUnit)))))) (DoLet false false (PVar "restPassed") (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "toldAfter") (EVar "told")) (EVar "line")) (EVar "raw"))) (EVar "rest"))) (DoExpr (EBinOp "&&" (EApp (EVar "gradedTestPassed") (EVar "row")) (EVar "restPassed"))))))) (EApp (EApp (EVar "go") (EVar "None")) (EVar "rows"))))
(DTypeSig false "toldAfter" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyCon "ExResult") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))))))
(DFunDef false "toldAfter" ((PVar "told") (PVar "line") (PVar "raw")) (EMatch (EApp (EVar "noVerdictText") (EVar "raw")) (arm (PLit (LString "")) () (EVar "told")) (arm (PVar "msg") () (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "toldLine") (EVar "told")) (EVar "msg"))) (EVar "told") (EApp (EVar "Some") (ETuple (EVar "msg") (EVar "line")))))))
(DTypeSig false "toldLine" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "toldLine" ((PCon "Some" (PTuple (PVar "shown") (PVar "line"))) (PVar "msg")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "shown") (EVar "msg")) (EApp (EVar "isSome") (EApp (EApp (EVar "indexOf") (ELit (LString "\n"))) (EVar "msg")))) (EApp (EVar "Some") (EVar "line")) (EVar "None")))
(DFunDef false "toldLine" ((PCon "None") PWild) (EVar "None"))
(DTypeSig true "gradedTestHumanFailureCounts" (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "gradedTestHumanFailureCounts" ((PList)) (ETuple (ELit (LInt 0)) (ELit (LInt 0))))
(DFunDef false "gradedTestHumanFailureCounts" ((PCons (PVar "row") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "failed") (PVar "errors")) (EApp (EVar "gradedTestHumanFailureCounts") (EVar "rest"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "gradedTestStatus") (EVar "row")) (ELit (LString "known-red"))) (ETuple (EVar "failed") (EVar "errors")) (EBlock (DoLet false false (PTuple PWild PWild PWild (PVar "raw")) (EApp (EVar "gradedTestRaw") (EVar "row"))) (DoExpr (EMatch (EVar "raw") (arm (PCon "Pass" PWild PWild) () (EIf (EApp (EVar "gradedTestPassed") (EVar "row")) (ETuple (EVar "failed") (EVar "errors")) (ETuple (EBinOp "+" (EVar "failed") (ELit (LInt 1))) (EVar "errors")))) (arm (PCon "Fail" PWild PWild PWild) () (ETuple (EBinOp "+" (EVar "failed") (ELit (LInt 1))) (EVar "errors"))) (arm (PCon "Errored" PWild) () (ETuple (EVar "failed") (EBinOp "+" (EVar "errors") (ELit (LInt 1))))) (arm PWild () (ETuple (EVar "failed") (EVar "errors"))))))))))
(DTypeSig true "gradedTestNotRunCount" (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyCon "Int")))
(DFunDef false "gradedTestNotRunCount" ((PVar "rows")) (EApp (EApp (EDictApp "count") (ELam ((PVar "row")) (EBlock (DoLet false false (PTuple PWild PWild PWild (PVar "raw")) (EApp (EVar "gradedTestRaw") (EVar "row"))) (DoExpr (EBinOp "&&" (EApp (EVar "didNotRun") (EVar "raw")) (EBinOp "/=" (EApp (EVar "gradedTestStatus") (EVar "row")) (ELit (LString "known-red")))))))) (EVar "rows")))
(DTypeSig false "gradedTestSummarySuffix" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "gradedTestSummarySuffix" ((PVar "failed") (PVar "errors") (PVar "knownRed") (PVar "notRun")) (EIf (EBinOp "==" (EBinOp "+" (EBinOp "+" (EBinOp "+" (EVar "failed") (EVar "errors")) (EVar "knownRed")) (EVar "notRun")) (ELit (LInt 0))) (ELit (LString "")) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "failed")))) (ELit (LString " failed, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "errors")))) (ELit (LString " errors, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "knownRed")))) (ELit (LString " known-red"))) (EApp (EVar "$core.display") (EApp (EVar "notRunPart") (EVar "notRun")))) (ELit (LString ")"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "gradedTestPinDetailText" (TyFun (TyCon "GradedTest") (TyCon "String")))
(DFunDef false "gradedTestPinDetailText" ((PVar "row")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "gradedTestPinDetail") (EVar "row"))))
(DTypeSig false "printTestRunning" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "printTestRunning" ((PVar "target") (PVar "line") (PVar "name")) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  running ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))
(DTypeSig false "quietDoctestRows" (TyFun (TyCon "Report") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Example") (TyCon "ExResult"))) (TyApp (TyCon "List") (TyTuple (TyCon "Example") (TyCon "ExResult"))))))
(DFunDef false "quietDoctestRows" ((PCon "EveryRow") (PVar "rows")) (EVar "rows"))
(DFunDef false "quietDoctestRows" ((PCon "OmitPlainPasses") (PVar "rows")) (EApp (EApp (EVar "filterList") (ELam ((PVar "row")) (EApp (EVar "not") (EApp (EVar "isPassResult") (EApp (EVar "snd") (EVar "row")))))) (EVar "rows")))
(DTypeSig false "isPassResult" (TyFun (TyCon "ExResult") (TyCon "Bool")))
(DFunDef false "isPassResult" ((PCon "Pass" PWild PWild)) (EVar "True"))
(DFunDef false "isPassResult" (PWild) (EVar "False"))
(DTypeSig false "gradedTestPlainPass" (TyFun (TyCon "GradedTest") (TyCon "Bool")))
(DFunDef false "gradedTestPlainPass" ((PVar "row")) (EBinOp "&&" (EApp (EVar "gradedTestPassed") (EVar "row")) (EApp (EVar "isNone") (EApp (EVar "gradedTestPinDetail") (EVar "row")))))
(DTypeSig false "gradedPropPlainPass" (TyFun (TyCon "GradedProp") (TyCon "Bool")))
(DFunDef false "gradedPropPlainPass" ((PVar "row")) (EBinOp "&&" (EApp (EVar "gradedPropPassed") (EVar "row")) (EApp (EVar "isNone") (EApp (EVar "gradedPropPinDetail") (EVar "row")))))
(DTypeSig false "quietTestRows" (TyFun (TyCon "Report") (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyApp (TyCon "List") (TyCon "GradedTest")))))
(DFunDef false "quietTestRows" ((PCon "EveryRow") (PVar "rows")) (EVar "rows"))
(DFunDef false "quietTestRows" ((PCon "OmitPlainPasses") (PVar "rows")) (EApp (EApp (EVar "filterList") (ELam ((PVar "row")) (EApp (EVar "not") (EApp (EVar "gradedTestPlainPass") (EVar "row"))))) (EVar "rows")))
(DTypeSig true "quietPropRows" (TyFun (TyCon "Report") (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyApp (TyCon "List") (TyCon "GradedProp")))))
(DFunDef false "quietPropRows" ((PCon "EveryRow") (PVar "rows")) (EVar "rows"))
(DFunDef false "quietPropRows" ((PCon "OmitPlainPasses") (PVar "rows")) (EApp (EApp (EVar "filterList") (ELam ((PVar "row")) (EApp (EVar "not") (EApp (EVar "gradedPropPlainPass") (EVar "row"))))) (EVar "rows")))
(DTypeSig false "indentVerdictMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "indentVerdictMsg" ((PVar "msg")) (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "       ")) (EVar "$sec$s")))) (EApp (EVar "splitNl") (EVar "msg")))))
(DTypeSig false "printTestVerdict" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "ExResult") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "printTestVerdict" ((PVar "target") (PVar "told") (PVar "line") (PVar "name") (PVar "result")) (EBlock (DoLet false false (PVar "loc") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString "")))) (DoExpr (EMatch (EVar "result") (arm (PCon "Pass" PWild PWild) () (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ok   ")) (EApp (EVar "$core.display") (EVar "loc"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (arm (PCon "Fail" (PVar "msg") PWild PWild) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  FAIL ")) (EApp (EVar "$core.display") (EVar "loc"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "putStrLn") (EApp (EVar "indentVerdictMsg") (EVar "msg")))))) (arm (PCon "Errored" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  FAIL ")) (EApp (EVar "$core.display") (EVar "loc"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "putStrLn") (EApp (EVar "indentVerdictMsg") (EApp (EApp (EApp (EApp (EVar "erroredText") (EVar "target")) (EVar "told")) (EVar "result")) (EVar "msg"))))))) (arm (PCon "Unbuilt" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  NOT RUN ")) (EApp (EVar "$core.display") (EVar "loc"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "putStrLn") (EApp (EVar "indentVerdictMsg") (EApp (EApp (EApp (EApp (EVar "erroredText") (EVar "target")) (EVar "told")) (EVar "result")) (EVar "why"))))))) (arm (PCon "Unrun" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  NOT RUN ")) (EApp (EVar "$core.display") (EVar "loc"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "putStrLn") (EApp (EVar "indentVerdictMsg") (EApp (EApp (EApp (EApp (EVar "erroredText") (EVar "target")) (EVar "told")) (EVar "result")) (EVar "why")))))))))))
(DTypeSig false "erroredText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "ExResult") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "erroredText" ((PVar "target") (PVar "told") (PVar "result") (PVar "msg")) (EMatch (EApp (EApp (EVar "toldLine") (EVar "told")) (EApp (EVar "noVerdictText") (EVar "result"))) (arm (PCon "Some" (PVar "first")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the same error as ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "first")))) (ELit (LString ", above")))) (arm (PCon "None") () (EVar "msg"))))
(DTypeSig true "cliCountPassedGradedProps" (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyCon "Int")))
(DFunDef false "cliCountPassedGradedProps" ((PVar "rows")) (EApp (EApp (EDictApp "count") (ELam ((PVar "row")) (EBinOp "&&" (EApp (EVar "propResultPassed") (EApp (EVar "gradedPropRaw") (EVar "row"))) (EApp (EVar "gradedPropPassed") (EVar "row"))))) (EVar "rows")))
(DTypeSig true "cliCountFailedGradedProps" (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyCon "Int")))
(DFunDef false "cliCountFailedGradedProps" ((PVar "rows")) (EApp (EApp (EDictApp "count") (ELam ((PVar "row")) (EApp (EVar "not") (EApp (EVar "gradedPropPassed") (EVar "row"))))) (EVar "rows")))
(DTypeSig true "cliCountPassedGradedTests" (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyCon "Int")))
(DFunDef false "cliCountPassedGradedTests" ((PList)) (ELit (LInt 0)))
(DFunDef false "cliCountPassedGradedTests" ((PCons (PVar "row") (PVar "rest"))) (EBlock (DoLet false false (PTuple PWild PWild PWild (PVar "raw")) (EApp (EVar "gradedTestRaw") (EVar "row"))) (DoExpr (EBinOp "+" (EIf (EBinOp "&&" (EApp (EVar "rawTestPassed") (EVar "raw")) (EApp (EVar "gradedTestPassed") (EVar "row"))) (ELit (LInt 1)) (ELit (LInt 0))) (EApp (EVar "cliCountPassedGradedTests") (EVar "rest"))))))
(DTypeSig true "cliCountFailedGradedTests" (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyCon "Int")))
(DFunDef false "cliCountFailedGradedTests" ((PVar "rows")) (EApp (EApp (EDictApp "count") (ELam ((PVar "row")) (EApp (EVar "not") (EApp (EVar "gradedTestPassed") (EVar "row"))))) (EVar "rows")))
