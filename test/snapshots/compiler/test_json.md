# META
source_lines=255
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/test_json.mdk — the `medaka test --json` envelope: the graded
-- rows of one file rendered as JSON.

import tools.doctest.{
  Example, ExResult(..), NotRun(..), RunResult(..), Engine, engineName,
  runDetails, runPassed, runFailed, runErrors, exampleInput, exampleLine,
  exResultJsonFields
}
import tools.prop_runner.{
  propResultName, propResultDetail, propResultEngine, propResultSeed,
  propResultCases, propResultFailureKind
}
import tools.eval_props.{propFailureKindJson}
import tools.probe_transcript.{testSeedRef}
import tools.test_pins_report.{
  GradedProp, GradedTest, gradedPropPassed, gradedTestPassed, gradedPropRaw,
  gradedTestRaw, knownRedCountProps, knownRedCountTests, gradedPropStatus,
  gradedPropRawStatus, gradedPropIssue, gradedPropPinDetail, gradedTestStatus,
  gradedTestRawStatus, gradedTestIssue, gradedTestPinDetail
}
import json.{Json(..), jObject, jArray}
import tools.test_gate.{TestReportError, renderTestReportError}
import tools.test_report.{
  GradedReport(..), cliCountFailedGradedProps, cliCountFailedGradedTests,
  cliCountPassedGradedProps, cliCountPassedGradedTests, gradedRows,
  propLineField
}

cliAllDoctestRunsOk : List (Engine, RunResult) -> Bool
cliAllDoctestRunsOk [] = True
cliAllDoctestRunsOk ((_, run) :: rest) =
  runFailed run == 0 && runErrors run == 0 && cliAllDoctestRunsOk rest

-- Every engine's doctest run as one: the counts add, the examples follow in
-- engine order.  The `doctests` block and the `summary` count a row once per
-- engine that ran it.
cliMergedDoctestRun : List (Engine, RunResult) -> RunResult
cliMergedDoctestRun runs = fold addRun (RunResult 0 0 0 0 []) runs
  where
    addRun (RunResult t p f e d) (_, RunResult t2 p2 f2 e2 d2) =
      RunResult (t + t2) (p + p2) (f + f2) (e + e2) (d ++ d2)

-- The same rows as mcp.mdk's `exampleJson` plus the row's `engine`, which the
-- MCP envelope leaves out because an `mcp` call runs one engine.
cliExampleJson : Engine -> (Example, ExResult) -> Json
cliExampleJson engine (ex, res) =
  jObject
    ([
        ("line", JInt (exampleLine ex)),
        ("input", JString (exampleInput ex)),
        ("engine", JString (engineName engine)),
      ]
      ++ exResultJsonFields res)

cliDoctestsJson : List (Engine, RunResult) -> Json
-- mcp.mdk's `doctestsJson` builds the same four counts from its one run;
-- sharing them would add an export to tools/doctest.mdk for two four-line
-- bodies.
cliDoctestsJson runs =
  let run = cliMergedDoctestRun runs
  jObject [
    ("total", JInt (runPassed run + runFailed run + runErrors run)),
    ("passed", JInt (runPassed run)),
    ("failed", JInt (runFailed run)),
    ("errors", JInt (runErrors run)),
    ("examples", jArray (flatMap cliEngineExamplesJson runs)),
  ]

cliEngineExamplesJson : (Engine, RunResult) -> List Json
cliEngineExamplesJson (engine, run) =
  map (cliExampleJson engine) (runDetails run)

-- The comment lines that look like an example and were not run; no field when the
-- file has none.
export
cliNotRunField : List NotRun -> List (String, Json)
cliNotRunField [] = []
cliNotRunField lines = [
  (
    "notRun",
    jArray
      (map
        ((NotRun line text) =>
          jObject [("line", JInt line), ("text", JString text)])
        lines),
  ),
]

cliTypeErrorField : Result TestReportError a -> List (String, Json)
cliTypeErrorField (Err err) =
  [("typeError", JString (renderTestReportError err))]
cliTypeErrorField (Ok _) = []

-- The engines whose doctest runs a report holds, in run order.
export
cliDoctestRunEngineNames : List (Engine, RunResult) -> List Engine
cliDoctestRunEngineNames [] = []
cliDoctestRunEngineNames ((e, _) :: rest) = e :: cliDoctestRunEngineNames rest

-- The engine an envelope's top-level `engine` field names: the first requested.
export
cliPrimaryEngineName : List Engine -> String
cliPrimaryEngineName [] = "unknown"
cliPrimaryEngineName (e :: _) = engineName e

-- Ledger-aware JSON keeps raw operands/detail and only changes the reported
-- status for a held pin. Drained and changed pins remain failures with their
-- raw outcome visible; `issue` and `pin` explain why the command is red.
export
cliGradedTestReportOk : Result TestReportError GradedReport -> Bool
cliGradedTestReportOk (Err _) = False
cliGradedTestReportOk (Ok graded) =
  cliAllDoctestRunsOk graded.doctests
    && allGradedPropsPass graded.props
    && allGradedTestsPass graded.tests
    && noneNotRun graded.notRun

-- A line that reads as an example and was not run compared its result with
-- nothing, so a report that names one is not a pass.
export
noneNotRun : List NotRun -> Bool
noneNotRun [] = True
noneNotRun _ = False

allGradedPropsPass : List GradedProp -> Bool
allGradedPropsPass [] = True
allGradedPropsPass (row :: rest) =
  gradedPropPassed row && allGradedPropsPass rest

allGradedTestsPass : List GradedTest -> Bool
allGradedTestsPass [] = True
allGradedTestsPass (row :: rest) =
  gradedTestPassed row && allGradedTestsPass rest

cliGradedPropJson : List (String, Int) -> GradedProp -> Json
cliGradedPropJson lines row =
  let raw = gradedPropRaw row
  jObject
    ([
        ("engine", JString (propResultEngine raw)),
        ("name", JString (propResultName raw)),
      ]
      ++ propLineField lines row
      ++ [
        ("status", JString (gradedPropStatus row)),
        ("rawStatus", JString (gradedPropRawStatus row)),
        ("detail", JString (propResultDetail raw)),
        ("failureKind", propFailureKindJson (propResultFailureKind raw)),
        ("seed", JInt (propResultSeed raw)),
        ("cases", JInt (propResultCases raw)),
      ]
      ++ cliIssueField (gradedPropIssue row)
      ++ cliPinField (gradedPropPinDetail row))

cliGradedTestJson : GradedTest -> Json
cliGradedTestJson row =
  let (engine, name, line, raw) = gradedTestRaw row
  jObject
    ([
        ("name", JString name),
        ("line", JInt line),
        ("engine", JString engine),
        ("status", JString (gradedTestStatus row)),
        ("rawStatus", JString (gradedTestRawStatus row)),
      ]
      ++ cliRawTestOperands raw
      ++ cliIssueField (gradedTestIssue row)
      ++ cliPinField (gradedTestPinDetail row))

cliRawTestOperands : ExResult -> List (String, Json)
cliRawTestOperands (Pass expected actual) = [
  ("expected", JString expected),
  ("actual", JString actual),
]
cliRawTestOperands (Fail detail expected actual) =
  [("expected", JString expected), ("actual", JString actual)]
    ++ (if detail == "" then [] else [("detail", JString detail)])
cliRawTestOperands (Errored detail) = [("detail", JString detail)]

cliIssueField : Option Int -> List (String, Json)
cliIssueField None = []
cliIssueField (Some issue) = [("issue", JInt issue)]

cliPinField : Option String -> List (String, Json)
cliPinField None = []
cliPinField (Some detail) = [("pin", JString detail)]

-- The full envelope: doctests + properties (same shape medaka_test's
-- `testReportJson` uses) PLUS a `tests` array for `test "…"` decls, and a
-- `summary` folding all three phases together — the field `testReportJson`
-- cannot provide, because it never runs the `test "…"` phase.
--
-- A row is counted once per engine that ran it: the `doctests` block and the
-- `summary` add every engine's examples, and each example, property and test
-- row names its own `engine`, so the same row under two engines can be told
-- apart.  The top-level `engine` is the first-requested engine, the field
-- medaka_test's envelope carries.
export
cliGradedTestReportJson : String ->
  List Engine ->
  Result TestReportError GradedReport ->
  Json
cliGradedTestReportJson path engines outcome =
  let GradedReport { doctests, props, propLines, tests, notRun } =
    gradedRows outcome
  let runEngines =
    if isOk outcome then cliDoctestRunEngineNames doctests else engines
  let known = knownRedCountProps props + knownRedCountTests tests
  let merged = cliMergedDoctestRun doctests
  jObject
    ([
        ("file", JString path),
        ("engine", JString (cliPrimaryEngineName runEngines)),
      ]
      ++ cliTypeErrorField outcome
      ++ [
        ("doctests", cliDoctestsJson doctests),
        ("properties", jArray (map (cliGradedPropJson propLines) props)),
        ("tests", jArray (map cliGradedTestJson tests)),
      ]
      ++ cliNotRunField notRun
      ++ [
        (
          "summary",
          jObject [
            (
              "passed",
              JInt
                (runPassed merged
                  + cliCountPassedGradedProps props
                  + cliCountPassedGradedTests tests),
            ),
            (
              "failed",
              JInt
                (runFailed merged
                  + runErrors merged
                  + cliCountFailedGradedProps props
                  + cliCountFailedGradedTests tests),
            ),
            ("knownRed", JInt known),
            ("ok", JBool (cliGradedTestReportOk outcome)),
          ],
        ),
      ])

-- Adds the run seed as a top-level `seed` member when the run failed, the
-- JSON twin of the failing run's seed line; a green run and a refusal (a type
-- error, where nothing ran) keep their envelope unchanged.
export
cliSeedOnFailure : Result TestReportError GradedReport -> Json -> <IO> Json
cliSeedOnFailure outcome report = match (outcome, report, !testSeedRef)
  (Ok _, JObject pairs, Some n) if not (cliGradedTestReportOk outcome) =>
    jObject (toList pairs ++ [("seed", JInt n)])
  _ => report
# DESUGAR
(DUse false (UseGroup ("tools" "doctest") ((mem "Example" false) (mem "ExResult" true) (mem "NotRun" true) (mem "RunResult" true) (mem "Engine" false) (mem "engineName" false) (mem "runDetails" false) (mem "runPassed" false) (mem "runFailed" false) (mem "runErrors" false) (mem "exampleInput" false) (mem "exampleLine" false) (mem "exResultJsonFields" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "propResultName" false) (mem "propResultDetail" false) (mem "propResultEngine" false) (mem "propResultSeed" false) (mem "propResultCases" false) (mem "propResultFailureKind" false))))
(DUse false (UseGroup ("tools" "eval_props") ((mem "propFailureKindJson" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "testSeedRef" false))))
(DUse false (UseGroup ("tools" "test_pins_report") ((mem "GradedProp" false) (mem "GradedTest" false) (mem "gradedPropPassed" false) (mem "gradedTestPassed" false) (mem "gradedPropRaw" false) (mem "gradedTestRaw" false) (mem "knownRedCountProps" false) (mem "knownRedCountTests" false) (mem "gradedPropStatus" false) (mem "gradedPropRawStatus" false) (mem "gradedPropIssue" false) (mem "gradedPropPinDetail" false) (mem "gradedTestStatus" false) (mem "gradedTestRawStatus" false) (mem "gradedTestIssue" false) (mem "gradedTestPinDetail" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false))))
(DUse false (UseGroup ("tools" "test_gate") ((mem "TestReportError" false) (mem "renderTestReportError" false))))
(DUse false (UseGroup ("tools" "test_report") ((mem "GradedReport" true) (mem "cliCountFailedGradedProps" false) (mem "cliCountFailedGradedTests" false) (mem "cliCountPassedGradedProps" false) (mem "cliCountPassedGradedTests" false) (mem "gradedRows" false) (mem "propLineField" false))))
(DTypeSig false "cliAllDoctestRunsOk" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyCon "Bool")))
(DFunDef false "cliAllDoctestRunsOk" ((PList)) (EVar "True"))
(DFunDef false "cliAllDoctestRunsOk" ((PCons (PTuple PWild (PVar "run")) (PVar "rest"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "runFailed") (EVar "run")) (ELit (LInt 0))) (EBinOp "==" (EApp (EVar "runErrors") (EVar "run")) (ELit (LInt 0)))) (EApp (EVar "cliAllDoctestRunsOk") (EVar "rest"))))
(DTypeSig false "cliMergedDoctestRun" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyCon "RunResult")))
(DFunDef false "cliMergedDoctestRun" ((PVar "runs")) (ELetGroup ((lgb "addRun" (clause ((PCon "RunResult" (PVar "t") (PVar "p") (PVar "f") (PVar "e") (PVar "d")) (PTuple PWild (PCon "RunResult" (PVar "t2") (PVar "p2") (PVar "f2") (PVar "e2") (PVar "d2")))) (EApp (EApp (EApp (EApp (EApp (EVar "RunResult") (EBinOp "+" (EVar "t") (EVar "t2"))) (EBinOp "+" (EVar "p") (EVar "p2"))) (EBinOp "+" (EVar "f") (EVar "f2"))) (EBinOp "+" (EVar "e") (EVar "e2"))) (EBinOp "++" (EVar "d") (EVar "d2")))))) (EApp (EApp (EApp (EVar "fold") (EVar "addRun")) (EApp (EApp (EApp (EApp (EApp (EVar "RunResult") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit))) (EVar "runs"))))
(DTypeSig false "cliExampleJson" (TyFun (TyCon "Engine") (TyFun (TyTuple (TyCon "Example") (TyCon "ExResult")) (TyCon "Json"))))
(DFunDef false "cliExampleJson" ((PVar "engine") (PTuple (PVar "ex") (PVar "res"))) (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EApp (EVar "exampleLine") (EVar "ex")))) (ETuple (ELit (LString "input")) (EApp (EVar "JString") (EApp (EVar "exampleInput") (EVar "ex")))) (ETuple (ELit (LString "engine")) (EApp (EVar "JString") (EApp (EVar "engineName") (EVar "engine"))))) (EApp (EVar "exResultJsonFields") (EVar "res")))))
(DTypeSig false "cliDoctestsJson" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyCon "Json")))
(DFunDef false "cliDoctestsJson" ((PVar "runs")) (EBlock (DoLet false false (PVar "run") (EApp (EVar "cliMergedDoctestRun") (EVar "runs"))) (DoExpr (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "total")) (EApp (EVar "JInt") (EBinOp "+" (EBinOp "+" (EApp (EVar "runPassed") (EVar "run")) (EApp (EVar "runFailed") (EVar "run"))) (EApp (EVar "runErrors") (EVar "run"))))) (ETuple (ELit (LString "passed")) (EApp (EVar "JInt") (EApp (EVar "runPassed") (EVar "run")))) (ETuple (ELit (LString "failed")) (EApp (EVar "JInt") (EApp (EVar "runFailed") (EVar "run")))) (ETuple (ELit (LString "errors")) (EApp (EVar "JInt") (EApp (EVar "runErrors") (EVar "run")))) (ETuple (ELit (LString "examples")) (EApp (EVar "jArray") (EApp (EApp (EVar "flatMap") (EVar "cliEngineExamplesJson")) (EVar "runs")))))))))
(DTypeSig false "cliEngineExamplesJson" (TyFun (TyTuple (TyCon "Engine") (TyCon "RunResult")) (TyApp (TyCon "List") (TyCon "Json"))))
(DFunDef false "cliEngineExamplesJson" ((PTuple (PVar "engine") (PVar "run"))) (EApp (EApp (EVar "map") (EApp (EVar "cliExampleJson") (EVar "engine"))) (EApp (EVar "runDetails") (EVar "run"))))
(DTypeSig true "cliNotRunField" (TyFun (TyApp (TyCon "List") (TyCon "NotRun")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "cliNotRunField" ((PList)) (EListLit))
(DFunDef false "cliNotRunField" ((PVar "lines")) (EListLit (ETuple (ELit (LString "notRun")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (ELam ((PCon "NotRun" (PVar "line") (PVar "text"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EVar "line"))) (ETuple (ELit (LString "text")) (EApp (EVar "JString") (EVar "text"))))))) (EVar "lines"))))))
(DTypeSig false "cliTypeErrorField" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "cliTypeErrorField" ((PCon "Err" (PVar "err"))) (EListLit (ETuple (ELit (LString "typeError")) (EApp (EVar "JString") (EApp (EVar "renderTestReportError") (EVar "err"))))))
(DFunDef false "cliTypeErrorField" ((PCon "Ok" PWild)) (EListLit))
(DTypeSig true "cliDoctestRunEngineNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyApp (TyCon "List") (TyCon "Engine"))))
(DFunDef false "cliDoctestRunEngineNames" ((PList)) (EListLit))
(DFunDef false "cliDoctestRunEngineNames" ((PCons (PTuple (PVar "e") PWild) (PVar "rest"))) (EBinOp "::" (EVar "e") (EApp (EVar "cliDoctestRunEngineNames") (EVar "rest"))))
(DTypeSig true "cliPrimaryEngineName" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "String")))
(DFunDef false "cliPrimaryEngineName" ((PList)) (ELit (LString "unknown")))
(DFunDef false "cliPrimaryEngineName" ((PCons (PVar "e") PWild)) (EApp (EVar "engineName") (EVar "e")))
(DTypeSig true "cliGradedTestReportOk" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")) (TyCon "Bool")))
(DFunDef false "cliGradedTestReportOk" ((PCon "Err" PWild)) (EVar "False"))
(DFunDef false "cliGradedTestReportOk" ((PCon "Ok" (PVar "graded"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "cliAllDoctestRunsOk") (EFieldAccess (EVar "graded") "doctests")) (EApp (EVar "allGradedPropsPass") (EFieldAccess (EVar "graded") "props"))) (EApp (EVar "allGradedTestsPass") (EFieldAccess (EVar "graded") "tests"))) (EApp (EVar "noneNotRun") (EFieldAccess (EVar "graded") "notRun"))))
(DTypeSig true "noneNotRun" (TyFun (TyApp (TyCon "List") (TyCon "NotRun")) (TyCon "Bool")))
(DFunDef false "noneNotRun" ((PList)) (EVar "True"))
(DFunDef false "noneNotRun" (PWild) (EVar "False"))
(DTypeSig false "allGradedPropsPass" (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyCon "Bool")))
(DFunDef false "allGradedPropsPass" ((PList)) (EVar "True"))
(DFunDef false "allGradedPropsPass" ((PCons (PVar "row") (PVar "rest"))) (EBinOp "&&" (EApp (EVar "gradedPropPassed") (EVar "row")) (EApp (EVar "allGradedPropsPass") (EVar "rest"))))
(DTypeSig false "allGradedTestsPass" (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyCon "Bool")))
(DFunDef false "allGradedTestsPass" ((PList)) (EVar "True"))
(DFunDef false "allGradedTestsPass" ((PCons (PVar "row") (PVar "rest"))) (EBinOp "&&" (EApp (EVar "gradedTestPassed") (EVar "row")) (EApp (EVar "allGradedTestsPass") (EVar "rest"))))
(DTypeSig false "cliGradedPropJson" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "GradedProp") (TyCon "Json"))))
(DFunDef false "cliGradedPropJson" ((PVar "lines") (PVar "row")) (EBlock (DoLet false false (PVar "raw") (EApp (EVar "gradedPropRaw") (EVar "row"))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "engine")) (EApp (EVar "JString") (EApp (EVar "propResultEngine") (EVar "raw")))) (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EApp (EVar "propResultName") (EVar "raw"))))) (EApp (EApp (EVar "propLineField") (EVar "lines")) (EVar "row"))) (EListLit (ETuple (ELit (LString "status")) (EApp (EVar "JString") (EApp (EVar "gradedPropStatus") (EVar "row")))) (ETuple (ELit (LString "rawStatus")) (EApp (EVar "JString") (EApp (EVar "gradedPropRawStatus") (EVar "row")))) (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EApp (EVar "propResultDetail") (EVar "raw")))) (ETuple (ELit (LString "failureKind")) (EApp (EVar "propFailureKindJson") (EApp (EVar "propResultFailureKind") (EVar "raw")))) (ETuple (ELit (LString "seed")) (EApp (EVar "JInt") (EApp (EVar "propResultSeed") (EVar "raw")))) (ETuple (ELit (LString "cases")) (EApp (EVar "JInt") (EApp (EVar "propResultCases") (EVar "raw")))))) (EApp (EVar "cliIssueField") (EApp (EVar "gradedPropIssue") (EVar "row")))) (EApp (EVar "cliPinField") (EApp (EVar "gradedPropPinDetail") (EVar "row"))))))))
(DTypeSig false "cliGradedTestJson" (TyFun (TyCon "GradedTest") (TyCon "Json")))
(DFunDef false "cliGradedTestJson" ((PVar "row")) (EBlock (DoLet false false (PTuple (PVar "engine") (PVar "name") (PVar "line") (PVar "raw")) (EApp (EVar "gradedTestRaw") (EVar "row"))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EVar "line"))) (ETuple (ELit (LString "engine")) (EApp (EVar "JString") (EVar "engine"))) (ETuple (ELit (LString "status")) (EApp (EVar "JString") (EApp (EVar "gradedTestStatus") (EVar "row")))) (ETuple (ELit (LString "rawStatus")) (EApp (EVar "JString") (EApp (EVar "gradedTestRawStatus") (EVar "row"))))) (EApp (EVar "cliRawTestOperands") (EVar "raw"))) (EApp (EVar "cliIssueField") (EApp (EVar "gradedTestIssue") (EVar "row")))) (EApp (EVar "cliPinField") (EApp (EVar "gradedTestPinDetail") (EVar "row"))))))))
(DTypeSig false "cliRawTestOperands" (TyFun (TyCon "ExResult") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "cliRawTestOperands" ((PCon "Pass" (PVar "expected") (PVar "actual"))) (EListLit (ETuple (ELit (LString "expected")) (EApp (EVar "JString") (EVar "expected"))) (ETuple (ELit (LString "actual")) (EApp (EVar "JString") (EVar "actual")))))
(DFunDef false "cliRawTestOperands" ((PCon "Fail" (PVar "detail") (PVar "expected") (PVar "actual"))) (EBinOp "++" (EListLit (ETuple (ELit (LString "expected")) (EApp (EVar "JString") (EVar "expected"))) (ETuple (ELit (LString "actual")) (EApp (EVar "JString") (EVar "actual")))) (EIf (EBinOp "==" (EVar "detail") (ELit (LString ""))) (EListLit) (EListLit (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EVar "detail")))))))
(DFunDef false "cliRawTestOperands" ((PCon "Errored" (PVar "detail"))) (EListLit (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EVar "detail")))))
(DTypeSig false "cliIssueField" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "cliIssueField" ((PCon "None")) (EListLit))
(DFunDef false "cliIssueField" ((PCon "Some" (PVar "issue"))) (EListLit (ETuple (ELit (LString "issue")) (EApp (EVar "JInt") (EVar "issue")))))
(DTypeSig false "cliPinField" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "cliPinField" ((PCon "None")) (EListLit))
(DFunDef false "cliPinField" ((PCon "Some" (PVar "detail"))) (EListLit (ETuple (ELit (LString "pin")) (EApp (EVar "JString") (EVar "detail")))))
(DTypeSig true "cliGradedTestReportJson" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")) (TyCon "Json")))))
(DFunDef false "cliGradedTestReportJson" ((PVar "path") (PVar "engines") (PVar "outcome")) (EBlock (DoLet false false (PRec "GradedReport" ((rf "doctests" None) (rf "props" None) (rf "propLines" None) (rf "tests" None) (rf "notRun" None)) false) (EApp (EVar "gradedRows") (EVar "outcome"))) (DoLet false false (PVar "runEngines") (EIf (EApp (EVar "isOk") (EVar "outcome")) (EApp (EVar "cliDoctestRunEngineNames") (EVar "doctests")) (EVar "engines"))) (DoLet false false (PVar "known") (EBinOp "+" (EApp (EVar "knownRedCountProps") (EVar "props")) (EApp (EVar "knownRedCountTests") (EVar "tests")))) (DoLet false false (PVar "merged") (EApp (EVar "cliMergedDoctestRun") (EVar "doctests"))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "path"))) (ETuple (ELit (LString "engine")) (EApp (EVar "JString") (EApp (EVar "cliPrimaryEngineName") (EVar "runEngines"))))) (EApp (EVar "cliTypeErrorField") (EVar "outcome"))) (EListLit (ETuple (ELit (LString "doctests")) (EApp (EVar "cliDoctestsJson") (EVar "doctests"))) (ETuple (ELit (LString "properties")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EApp (EVar "cliGradedPropJson") (EVar "propLines"))) (EVar "props")))) (ETuple (ELit (LString "tests")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "cliGradedTestJson")) (EVar "tests")))))) (EApp (EVar "cliNotRunField") (EVar "notRun"))) (EListLit (ETuple (ELit (LString "summary")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "passed")) (EApp (EVar "JInt") (EBinOp "+" (EBinOp "+" (EApp (EVar "runPassed") (EVar "merged")) (EApp (EVar "cliCountPassedGradedProps") (EVar "props"))) (EApp (EVar "cliCountPassedGradedTests") (EVar "tests"))))) (ETuple (ELit (LString "failed")) (EApp (EVar "JInt") (EBinOp "+" (EBinOp "+" (EBinOp "+" (EApp (EVar "runFailed") (EVar "merged")) (EApp (EVar "runErrors") (EVar "merged"))) (EApp (EVar "cliCountFailedGradedProps") (EVar "props"))) (EApp (EVar "cliCountFailedGradedTests") (EVar "tests"))))) (ETuple (ELit (LString "knownRed")) (EApp (EVar "JInt") (EVar "known"))) (ETuple (ELit (LString "ok")) (EApp (EVar "JBool") (EApp (EVar "cliGradedTestReportOk") (EVar "outcome")))))))))))))
(DTypeSig true "cliSeedOnFailure" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")) (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "Json")))))
(DFunDef false "cliSeedOnFailure" ((PVar "outcome") (PVar "report")) (EMatch (ETuple (EVar "outcome") (EVar "report") (EUnOp "!" (EVar "testSeedRef"))) (arm (PTuple (PCon "Ok" PWild) (PCon "JObject" (PVar "pairs")) (PCon "Some" (PVar "n"))) ((GBool (EApp (EVar "not") (EApp (EVar "cliGradedTestReportOk") (EVar "outcome"))))) (EApp (EVar "jObject") (EBinOp "++" (EApp (EVar "toList") (EVar "pairs")) (EListLit (ETuple (ELit (LString "seed")) (EApp (EVar "JInt") (EVar "n"))))))) (arm PWild () (EVar "report"))))
# MARK
(DUse false (UseGroup ("tools" "doctest") ((mem "Example" false) (mem "ExResult" true) (mem "NotRun" true) (mem "RunResult" true) (mem "Engine" false) (mem "engineName" false) (mem "runDetails" false) (mem "runPassed" false) (mem "runFailed" false) (mem "runErrors" false) (mem "exampleInput" false) (mem "exampleLine" false) (mem "exResultJsonFields" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "propResultName" false) (mem "propResultDetail" false) (mem "propResultEngine" false) (mem "propResultSeed" false) (mem "propResultCases" false) (mem "propResultFailureKind" false))))
(DUse false (UseGroup ("tools" "eval_props") ((mem "propFailureKindJson" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "testSeedRef" false))))
(DUse false (UseGroup ("tools" "test_pins_report") ((mem "GradedProp" false) (mem "GradedTest" false) (mem "gradedPropPassed" false) (mem "gradedTestPassed" false) (mem "gradedPropRaw" false) (mem "gradedTestRaw" false) (mem "knownRedCountProps" false) (mem "knownRedCountTests" false) (mem "gradedPropStatus" false) (mem "gradedPropRawStatus" false) (mem "gradedPropIssue" false) (mem "gradedPropPinDetail" false) (mem "gradedTestStatus" false) (mem "gradedTestRawStatus" false) (mem "gradedTestIssue" false) (mem "gradedTestPinDetail" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false))))
(DUse false (UseGroup ("tools" "test_gate") ((mem "TestReportError" false) (mem "renderTestReportError" false))))
(DUse false (UseGroup ("tools" "test_report") ((mem "GradedReport" true) (mem "cliCountFailedGradedProps" false) (mem "cliCountFailedGradedTests" false) (mem "cliCountPassedGradedProps" false) (mem "cliCountPassedGradedTests" false) (mem "gradedRows" false) (mem "propLineField" false))))
(DTypeSig false "cliAllDoctestRunsOk" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyCon "Bool")))
(DFunDef false "cliAllDoctestRunsOk" ((PList)) (EVar "True"))
(DFunDef false "cliAllDoctestRunsOk" ((PCons (PTuple PWild (PVar "run")) (PVar "rest"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "runFailed") (EVar "run")) (ELit (LInt 0))) (EBinOp "==" (EApp (EVar "runErrors") (EVar "run")) (ELit (LInt 0)))) (EApp (EVar "cliAllDoctestRunsOk") (EVar "rest"))))
(DTypeSig false "cliMergedDoctestRun" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyCon "RunResult")))
(DFunDef false "cliMergedDoctestRun" ((PVar "runs")) (ELetGroup ((lgb "addRun" (clause ((PCon "RunResult" (PVar "t") (PVar "p") (PVar "f") (PVar "e") (PVar "d")) (PTuple PWild (PCon "RunResult" (PVar "t2") (PVar "p2") (PVar "f2") (PVar "e2") (PVar "d2")))) (EApp (EApp (EApp (EApp (EApp (EVar "RunResult") (EBinOp "+" (EVar "t") (EVar "t2"))) (EBinOp "+" (EVar "p") (EVar "p2"))) (EBinOp "+" (EVar "f") (EVar "f2"))) (EBinOp "+" (EVar "e") (EVar "e2"))) (EBinOp "++" (EVar "d") (EVar "d2")))))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "addRun")) (EApp (EApp (EApp (EApp (EApp (EVar "RunResult") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit))) (EVar "runs"))))
(DTypeSig false "cliExampleJson" (TyFun (TyCon "Engine") (TyFun (TyTuple (TyCon "Example") (TyCon "ExResult")) (TyCon "Json"))))
(DFunDef false "cliExampleJson" ((PVar "engine") (PTuple (PVar "ex") (PVar "res"))) (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EApp (EVar "exampleLine") (EVar "ex")))) (ETuple (ELit (LString "input")) (EApp (EVar "JString") (EApp (EVar "exampleInput") (EVar "ex")))) (ETuple (ELit (LString "engine")) (EApp (EVar "JString") (EApp (EVar "engineName") (EVar "engine"))))) (EApp (EVar "exResultJsonFields") (EVar "res")))))
(DTypeSig false "cliDoctestsJson" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyCon "Json")))
(DFunDef false "cliDoctestsJson" ((PVar "runs")) (EBlock (DoLet false false (PVar "run") (EApp (EVar "cliMergedDoctestRun") (EVar "runs"))) (DoExpr (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "total")) (EApp (EVar "JInt") (EBinOp "+" (EBinOp "+" (EApp (EVar "runPassed") (EVar "run")) (EApp (EVar "runFailed") (EVar "run"))) (EApp (EVar "runErrors") (EVar "run"))))) (ETuple (ELit (LString "passed")) (EApp (EVar "JInt") (EApp (EVar "runPassed") (EVar "run")))) (ETuple (ELit (LString "failed")) (EApp (EVar "JInt") (EApp (EVar "runFailed") (EVar "run")))) (ETuple (ELit (LString "errors")) (EApp (EVar "JInt") (EApp (EVar "runErrors") (EVar "run")))) (ETuple (ELit (LString "examples")) (EApp (EVar "jArray") (EApp (EApp (EDictApp "flatMap") (EVar "cliEngineExamplesJson")) (EVar "runs")))))))))
(DTypeSig false "cliEngineExamplesJson" (TyFun (TyTuple (TyCon "Engine") (TyCon "RunResult")) (TyApp (TyCon "List") (TyCon "Json"))))
(DFunDef false "cliEngineExamplesJson" ((PTuple (PVar "engine") (PVar "run"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "cliExampleJson") (EVar "engine"))) (EApp (EVar "runDetails") (EVar "run"))))
(DTypeSig true "cliNotRunField" (TyFun (TyApp (TyCon "List") (TyCon "NotRun")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "cliNotRunField" ((PList)) (EListLit))
(DFunDef false "cliNotRunField" ((PVar "lines")) (EListLit (ETuple (ELit (LString "notRun")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (ELam ((PCon "NotRun" (PVar "line") (PVar "text"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EVar "line"))) (ETuple (ELit (LString "text")) (EApp (EVar "JString") (EVar "text"))))))) (EVar "lines"))))))
(DTypeSig false "cliTypeErrorField" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "cliTypeErrorField" ((PCon "Err" (PVar "err"))) (EListLit (ETuple (ELit (LString "typeError")) (EApp (EVar "JString") (EApp (EVar "renderTestReportError") (EVar "err"))))))
(DFunDef false "cliTypeErrorField" ((PCon "Ok" PWild)) (EListLit))
(DTypeSig true "cliDoctestRunEngineNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyApp (TyCon "List") (TyCon "Engine"))))
(DFunDef false "cliDoctestRunEngineNames" ((PList)) (EListLit))
(DFunDef false "cliDoctestRunEngineNames" ((PCons (PTuple (PVar "e") PWild) (PVar "rest"))) (EBinOp "::" (EVar "e") (EApp (EVar "cliDoctestRunEngineNames") (EVar "rest"))))
(DTypeSig true "cliPrimaryEngineName" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "String")))
(DFunDef false "cliPrimaryEngineName" ((PList)) (ELit (LString "unknown")))
(DFunDef false "cliPrimaryEngineName" ((PCons (PVar "e") PWild)) (EApp (EVar "engineName") (EVar "e")))
(DTypeSig true "cliGradedTestReportOk" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")) (TyCon "Bool")))
(DFunDef false "cliGradedTestReportOk" ((PCon "Err" PWild)) (EVar "False"))
(DFunDef false "cliGradedTestReportOk" ((PCon "Ok" (PVar "graded"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "cliAllDoctestRunsOk") (EFieldAccess (EVar "graded") "doctests")) (EApp (EVar "allGradedPropsPass") (EFieldAccess (EVar "graded") "props"))) (EApp (EVar "allGradedTestsPass") (EFieldAccess (EVar "graded") "tests"))) (EApp (EVar "noneNotRun") (EFieldAccess (EVar "graded") "notRun"))))
(DTypeSig true "noneNotRun" (TyFun (TyApp (TyCon "List") (TyCon "NotRun")) (TyCon "Bool")))
(DFunDef false "noneNotRun" ((PList)) (EVar "True"))
(DFunDef false "noneNotRun" (PWild) (EVar "False"))
(DTypeSig false "allGradedPropsPass" (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyCon "Bool")))
(DFunDef false "allGradedPropsPass" ((PList)) (EVar "True"))
(DFunDef false "allGradedPropsPass" ((PCons (PVar "row") (PVar "rest"))) (EBinOp "&&" (EApp (EVar "gradedPropPassed") (EVar "row")) (EApp (EVar "allGradedPropsPass") (EVar "rest"))))
(DTypeSig false "allGradedTestsPass" (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyCon "Bool")))
(DFunDef false "allGradedTestsPass" ((PList)) (EVar "True"))
(DFunDef false "allGradedTestsPass" ((PCons (PVar "row") (PVar "rest"))) (EBinOp "&&" (EApp (EVar "gradedTestPassed") (EVar "row")) (EApp (EVar "allGradedTestsPass") (EVar "rest"))))
(DTypeSig false "cliGradedPropJson" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "GradedProp") (TyCon "Json"))))
(DFunDef false "cliGradedPropJson" ((PVar "lines") (PVar "row")) (EBlock (DoLet false false (PVar "raw") (EApp (EVar "gradedPropRaw") (EVar "row"))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "engine")) (EApp (EVar "JString") (EApp (EVar "propResultEngine") (EVar "raw")))) (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EApp (EVar "propResultName") (EVar "raw"))))) (EApp (EApp (EVar "propLineField") (EVar "lines")) (EVar "row"))) (EListLit (ETuple (ELit (LString "status")) (EApp (EVar "JString") (EApp (EVar "gradedPropStatus") (EVar "row")))) (ETuple (ELit (LString "rawStatus")) (EApp (EVar "JString") (EApp (EVar "gradedPropRawStatus") (EVar "row")))) (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EApp (EVar "propResultDetail") (EVar "raw")))) (ETuple (ELit (LString "failureKind")) (EApp (EVar "propFailureKindJson") (EApp (EVar "propResultFailureKind") (EVar "raw")))) (ETuple (ELit (LString "seed")) (EApp (EVar "JInt") (EApp (EVar "propResultSeed") (EVar "raw")))) (ETuple (ELit (LString "cases")) (EApp (EVar "JInt") (EApp (EVar "propResultCases") (EVar "raw")))))) (EApp (EVar "cliIssueField") (EApp (EVar "gradedPropIssue") (EVar "row")))) (EApp (EVar "cliPinField") (EApp (EVar "gradedPropPinDetail") (EVar "row"))))))))
(DTypeSig false "cliGradedTestJson" (TyFun (TyCon "GradedTest") (TyCon "Json")))
(DFunDef false "cliGradedTestJson" ((PVar "row")) (EBlock (DoLet false false (PTuple (PVar "engine") (PVar "name") (PVar "line") (PVar "raw")) (EApp (EVar "gradedTestRaw") (EVar "row"))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EVar "line"))) (ETuple (ELit (LString "engine")) (EApp (EVar "JString") (EVar "engine"))) (ETuple (ELit (LString "status")) (EApp (EVar "JString") (EApp (EVar "gradedTestStatus") (EVar "row")))) (ETuple (ELit (LString "rawStatus")) (EApp (EVar "JString") (EApp (EVar "gradedTestRawStatus") (EVar "row"))))) (EApp (EVar "cliRawTestOperands") (EVar "raw"))) (EApp (EVar "cliIssueField") (EApp (EVar "gradedTestIssue") (EVar "row")))) (EApp (EVar "cliPinField") (EApp (EVar "gradedTestPinDetail") (EVar "row"))))))))
(DTypeSig false "cliRawTestOperands" (TyFun (TyCon "ExResult") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "cliRawTestOperands" ((PCon "Pass" (PVar "expected") (PVar "actual"))) (EListLit (ETuple (ELit (LString "expected")) (EApp (EVar "JString") (EVar "expected"))) (ETuple (ELit (LString "actual")) (EApp (EVar "JString") (EVar "actual")))))
(DFunDef false "cliRawTestOperands" ((PCon "Fail" (PVar "detail") (PVar "expected") (PVar "actual"))) (EBinOp "++" (EListLit (ETuple (ELit (LString "expected")) (EApp (EVar "JString") (EVar "expected"))) (ETuple (ELit (LString "actual")) (EApp (EVar "JString") (EVar "actual")))) (EIf (EBinOp "==" (EVar "detail") (ELit (LString ""))) (EListLit) (EListLit (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EVar "detail")))))))
(DFunDef false "cliRawTestOperands" ((PCon "Errored" (PVar "detail"))) (EListLit (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EVar "detail")))))
(DTypeSig false "cliIssueField" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "cliIssueField" ((PCon "None")) (EListLit))
(DFunDef false "cliIssueField" ((PCon "Some" (PVar "issue"))) (EListLit (ETuple (ELit (LString "issue")) (EApp (EVar "JInt") (EVar "issue")))))
(DTypeSig false "cliPinField" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "cliPinField" ((PCon "None")) (EListLit))
(DFunDef false "cliPinField" ((PCon "Some" (PVar "detail"))) (EListLit (ETuple (ELit (LString "pin")) (EApp (EVar "JString") (EVar "detail")))))
(DTypeSig true "cliGradedTestReportJson" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")) (TyCon "Json")))))
(DFunDef false "cliGradedTestReportJson" ((PVar "path") (PVar "engines") (PVar "outcome")) (EBlock (DoLet false false (PRec "GradedReport" ((rf "doctests" None) (rf "props" None) (rf "propLines" None) (rf "tests" None) (rf "notRun" None)) false) (EApp (EVar "gradedRows") (EVar "outcome"))) (DoLet false false (PVar "runEngines") (EIf (EApp (EVar "isOk") (EVar "outcome")) (EApp (EVar "cliDoctestRunEngineNames") (EVar "doctests")) (EVar "engines"))) (DoLet false false (PVar "known") (EBinOp "+" (EApp (EVar "knownRedCountProps") (EVar "props")) (EApp (EVar "knownRedCountTests") (EVar "tests")))) (DoLet false false (PVar "merged") (EApp (EVar "cliMergedDoctestRun") (EVar "doctests"))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "path"))) (ETuple (ELit (LString "engine")) (EApp (EVar "JString") (EApp (EVar "cliPrimaryEngineName") (EVar "runEngines"))))) (EApp (EVar "cliTypeErrorField") (EVar "outcome"))) (EListLit (ETuple (ELit (LString "doctests")) (EApp (EVar "cliDoctestsJson") (EVar "doctests"))) (ETuple (ELit (LString "properties")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EApp (EVar "cliGradedPropJson") (EVar "propLines"))) (EVar "props")))) (ETuple (ELit (LString "tests")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "cliGradedTestJson")) (EVar "tests")))))) (EApp (EVar "cliNotRunField") (EVar "notRun"))) (EListLit (ETuple (ELit (LString "summary")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "passed")) (EApp (EVar "JInt") (EBinOp "+" (EBinOp "+" (EApp (EVar "runPassed") (EVar "merged")) (EApp (EVar "cliCountPassedGradedProps") (EVar "props"))) (EApp (EVar "cliCountPassedGradedTests") (EVar "tests"))))) (ETuple (ELit (LString "failed")) (EApp (EVar "JInt") (EBinOp "+" (EBinOp "+" (EBinOp "+" (EApp (EVar "runFailed") (EVar "merged")) (EApp (EVar "runErrors") (EVar "merged"))) (EApp (EVar "cliCountFailedGradedProps") (EVar "props"))) (EApp (EVar "cliCountFailedGradedTests") (EVar "tests"))))) (ETuple (ELit (LString "knownRed")) (EApp (EVar "JInt") (EVar "known"))) (ETuple (ELit (LString "ok")) (EApp (EVar "JBool") (EApp (EVar "cliGradedTestReportOk") (EVar "outcome")))))))))))))
(DTypeSig true "cliSeedOnFailure" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")) (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "Json")))))
(DFunDef false "cliSeedOnFailure" ((PVar "outcome") (PVar "report")) (EMatch (ETuple (EVar "outcome") (EVar "report") (EUnOp "!" (EVar "testSeedRef"))) (arm (PTuple (PCon "Ok" PWild) (PCon "JObject" (PVar "pairs")) (PCon "Some" (PVar "n"))) ((GBool (EApp (EVar "not") (EApp (EVar "cliGradedTestReportOk") (EVar "outcome"))))) (EApp (EVar "jObject") (EBinOp "++" (EApp (EMethodRef "toList") (EVar "pairs")) (EListLit (ETuple (ELit (LString "seed")) (EApp (EVar "JInt") (EVar "n"))))))) (arm PWild () (EVar "report"))))
