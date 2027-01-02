# META
source_lines=353
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/mcp_run_tests.mdk — the MCP tool `medaka_test`: its schema, the run of one
-- file's tests, and the report as JSON.

import driver.diag_json.{cjFileDiags}
import driver.diagnostic_value.{messageText, diagIsError, FileDiags(..)}
import driver.errors_beside.{errorsBeside}
import driver.interface_files.{PreludeInputs}
import driver.judge_text.{judgeText}
import driver.search_roots.{targetSearchRoots}
import frontend.desugar.{desugarStamped}
import frontend.parser.{parseResult}
import json.{Json(..), jObject, jArray, get}
import support.util.{joinWith}
import tools.doctest.{
  Example, ExResult(..), exResultJsonFields, RunResult(..), Engine(..),
  engineName, exampleInput, exampleLine, runPassed, runFailed, runErrors,
  runDetails, noVerdictText
}
import tools.eval_props.{propFailureKindJson}
import tools.lsp_message.{fieldStr}
import tools.mcp_reply.{
  ReplyBody(..), ToolReply, succeeded, toolArgError, cannotReadFile
}
import tools.prop_runner.{
  propResultName, propResultDetail, propResultEngine, propResultSeed,
  propResultCases, propResultFailureKind
}
import tools.target_parse.{TestTarget(..), singleRootId}
import tools.test_cmd.{runTestGradedReport}
import tools.test_gate.{TestReportError(..)}
import tools.test_json.{
  cliAllDoctestRunsOk, cliNotRunField, cliPrimaryEngineName, noneNotRun
}
import tools.test_options.{PhaseScope(..), TestOptions(..)}
import tools.test_pins_report.{
  GradedTest, gradedTestIssue, gradedTestPinDetail, gradedTestRaw,
  gradedTestStatus, knownRedCountTests, GradedProp, gradedPropRaw,
  gradedPropPassed, gradedPropStatus, gradedPropRawStatus, gradedPropIssue,
  gradedPropPinDetail, knownRedCountProps
}
import tools.test_report.{
  GradedReport(..), cliCountFailedGradedTests, cliCountPassedGradedTests,
  cliCountPassedGradedProps, cliCountFailedGradedProps, gradedRows,
  propLineField
}

-- The engine of a call that names none: the default of `medaka test`
-- (`parseTestEngines`, tools/test_options.mdk), so that both give one verdict.
mcpTestDefaultEngines : List Engine
mcpTestDefaultEngines = [EngNative]

mcpTestEngineHasNative : List Engine -> Bool
mcpTestEngineHasNative [] = False
mcpTestEngineHasNative (EngNative :: _) = True
mcpTestEngineHasNative (_ :: rest) = mcpTestEngineHasNative rest

-- The `engine` argument.  A value that is neither engine's name, null included, is an
-- error and not the default.
mcpTestEnginesArg : Json -> Result String (List Engine)
mcpTestEnginesArg args = match get "engine" args
  None => Ok mcpTestDefaultEngines
  Some (JString "native") => Ok [EngNative]
  Some (JString "eval") => Ok [EngInterp]
  Some (JString other) =>
    Err
      "medaka_test: unknown engine '\{other}' — 'engine' must be \"native\" (default) or \"eval\""
  Some _ =>
    Err
      "medaka_test: 'engine' must be a string, \"native\" (default) or \"eval\""

-- What a reader has to know of results the engines [engines] gave (#81).
mcpTestCaveat : List Engine -> String
mcpTestCaveat engines
  | mcpTestEngineHasNative engines =
    "Results are under the NATIVE backend, the same engine `medaka test` defaults to, for doctests, property tests and `test` blocks. If the native build is unavailable (no clang), engine \"eval\" asks for the interpreter instead."
  | otherwise =
    "⚠️ RESULTS ARE UNDER THE INTERPRETER (\{engineName EngInterp}), NOT the native backend — report as \"passes under eval\", never unqualified (#81)."

export
mcpTestDescription : String
mcpTestDescription =
  "Run one file's doctests, property tests and `test` blocks, as `medaka test <file>` does; `filter` runs those whose name contains it. Each call is a native build unless `engine` is \"eval\". The tests are held to no policy and may read, write and start what this server may (installed on Linux, it has no network); `medaka manifest --tests <file>` prints what they perform."

-- inputSchema: `file` (path), required.
export
medakaTestSchema : Json
medakaTestSchema = jObject [
  ("type", JString "object"),
  (
    "properties",
    jObject [
      (
        "file",
        jObject [
          ("type", JString "string"),
          (
            "description",
            JString "The .mdk file.",
          ),
        ],
      ),
      (
        "engine",
        jObject [
          ("type", JString "string"),
          ("enum", jArray [JString "native", JString "eval"]),
          (
            "description",
            JString "\"native\" is the default.",
          ),
        ],
      ),
      (
        "filter",
        jObject [
          ("type", JString "string"),
          (
            "description",
            JString
              "Run only the doctests, properties and tests whose name holds this text.",
          ),
        ],
      ),
    ],
  ),
  ("required", jArray [JString "file"]),
]

exampleJson : (Example, ExResult) -> Json
-- The CLI's `cliExampleJson` (test_json.mdk) renders the same fields through
-- the shared `exResultJsonFields`; it keeps the unadjusted `line` and adds an
-- `engine` per row, which this one-engine call omits.
exampleJson (ex, res) =
  jObject
    ([("line", JInt (exampleLine ex - 1)), ("input", JString (exampleInput ex))]
      ++ exResultJsonFields res)

doctestsJson : RunResult -> Json
-- test_json.mdk's `cliDoctestsJson` builds the same four counts from the merged
-- per-engine runs; sharing them would add an export to tools/doctest.mdk for
-- two four-line bodies.
doctestsJson run = jObject [
  ("total", JInt (runPassed run + runFailed run + runErrors run)),
  ("passed", JInt (runPassed run)),
  ("failed", JInt (runFailed run)),
  ("errors", JInt (runErrors run)),
  ("examples", jArray (map exampleJson (runDetails run))),
]

propJson : List (String, Int) -> GradedProp -> Json
-- Same fields as test_json.mdk's private `cliGradedPropJson`; each module owns
-- its own `--json` envelope, and exporting the CLI's row builder for one
-- ten-line function is not worth the widened surface.
-- lint-disable-next-line rule-duplicate-body
propJson lines row =
  let p = gradedPropRaw row
  jObject
    ([
        ("engine", JString (propResultEngine p)),
        ("name", JString (propResultName p)),
      ]
      ++ propLineField lines row
      ++ [
        ("status", JString (gradedPropStatus row)),
        ("rawStatus", JString (gradedPropRawStatus row)),
        ("detail", JString (propResultDetail p)),
        ("failureKind", propFailureKindJson (propResultFailureKind p)),
        ("seed", JInt (propResultSeed p)),
        ("cases", JInt (propResultCases p)),
      ]
      ++ issueField (gradedPropIssue row)
      ++ pinField (gradedPropPinDetail row))

issueField : Option Int -> List (String, Json)
issueField None = []
issueField (Some issue) = [("issue", JInt issue)]

pinField : Option String -> List (String, Json)
pinField None = []
pinField (Some detail) = [("pin", JString detail)]

-- The doctest run of the one engine a call has, or none for a refused file.
primaryDoctestRun : List (Engine, RunResult) -> RunResult
primaryDoctestRun [] = RunResult 0 0 0 0 []
primaryDoctestRun ((_, run) :: _) = run

-- The run OVERALL passed iff the module type-checked
-- AND every engine's doctest run and every property passed.  A refused file ran
-- no phase, so it did not pass.
testReportOk : Result TestReportError GradedReport -> Bool
testReportOk (Err _) = False
testReportOk (Ok graded) =
  cliAllDoctestRunsOk graded.doctests
    && all gradedPropPassed graded.props
    && cliCountFailedGradedTests graded.tests == 0
    && noneNotRun graded.notRun

-- Setup, parse, and typecheck failures expose `typeError`; on rejection,
-- `doctests`/`properties`/`summary` are then the untouched empty defaults
-- (mirrors the CLI's `runTest`, which never reaches `driveAll` on a gate
-- failure either). Diagnostic messages and structured ranges are separate;
-- setup errors retain their original text.
typeErrorField : Result TestReportError a -> List (String, Json)
typeErrorField (Ok _) = []
typeErrorField (Err (TestSetupError errText)) = [("typeError", JString errText)]
typeErrorField (Err (TestDiagnosticError files)) = [
  (
    "typeError",
    JString (joinWith "\n" (flatMap testDiagnosticMessages files)),
  ),
  ("typeDiagnostics", jArray (map cjFileDiags files)),
]

testDiagnosticMessages : FileDiags -> List String
testDiagnosticMessages file = map messageText (filter diagIsError file.diags)

-- One `test "…"` declaration's row.  A pass gives no operands: a file has many,
-- and what a passing comparison compared is not what a caller reads.
testRowJson : GradedTest -> Json
testRowJson row =
  let (_, name, line, raw) = gradedTestRaw row
  let operands = match raw
    Pass _ _ => []
    Fail detail expected actual =>
      [("expected", JString expected), ("actual", JString actual)]
        ++ (if detail == "" then [] else [("detail", JString detail)])
    _ => [("detail", JString (noVerdictText raw))]
  jObject
    ([
        ("name", JString name),
        ("line", JInt line),
        ("status", JString (gradedTestStatus row)),
      ]
      ++ operands
      ++ option [] (n => [("issue", JInt n)]) (gradedTestIssue row)
      ++ option [] (text => [("pin", JString text)]) (gradedTestPinDetail row))

-- The report as JSON.  `engine` and `note` name the engine that ran, or for a refused file
-- the one [requested], so that a reader who has not seen the tool's description is told.
-- `note` reaches only a session answered in `JsonText` style; the summary of a `Structured`
-- one names the engine instead.
testReportJson : String ->
  List Engine ->
  Result TestReportError GradedReport ->
  Json
testReportJson path requested outcome =
  let GradedReport { doctests, props, propLines, tests, notRun } =
    gradedRows outcome
  let engines = if isOk outcome then map fst doctests else requested
  jObject
    ([
        ("file", JString path),
        ("engine", JString (cliPrimaryEngineName engines)),
        ("note", JString (mcpTestCaveat engines)),
      ]
      ++ typeErrorField outcome
      ++ [
        ("doctests", doctestsJson (primaryDoctestRun doctests)),
        ("properties", jArray (map (propJson propLines) props)),
        ("tests", jArray (map testRowJson tests)),
      ]
      ++ cliNotRunField notRun
      ++ [
        (
          "summary",
          jObject [
            (
              "passed",
              JInt
                (runPassed (primaryDoctestRun doctests)
                  + cliCountPassedGradedProps props
                  + cliCountPassedGradedTests tests),
            ),
            (
              "failed",
              JInt
                (runFailed (primaryDoctestRun doctests)
                  + runErrors (primaryDoctestRun doctests)
                  + cliCountFailedGradedProps props
                  + cliCountFailedGradedTests tests),
            ),
            (
              "knownRed",
              JInt (knownRedCountProps props + knownRedCountTests tests),
            ),
            ("ok", JBool (testReportOk outcome)),
          ],
        ),
      ])

-- The answer to a run of `file`'s tests.  A file the typechecker refuses, or a failed
-- example, property or test, is in the report's `summary.ok`, not in `isError`; a file
-- that cannot be read is an argument error.
--
-- Neither engine evaluates anything here: a compiled probe is a process of its
-- own, and so is the interpreter's child (`tools/test_worker.mdk`).
export
runTestTool : PreludeInputs -> Json -> <IO> ToolReply
runTestTool prelude args = match fieldStr "file" args
  None =>
    toolArgError
      "medaka_test: missing or invalid argument — require 'file' (string)"
  Some path => match mcpTestEnginesArg args
    Err msg => toolArgError msg
    Ok engines => match readFile path
      Err e => cannotReadFile "medaka_test" path e
      Ok tsrc =>
        testReply
          (testFileReport prelude engines (fieldStr "filter" args) path tsrc)

-- A report as the tool's reply: its verdict is in the report, not in `isError`.
testReply : Json -> ToolReply
testReply report = succeeded (TestReport report)

-- What `medaka test <file>` runs: doctests, properties and `test "…"` declarations,
-- those whose name holds [only] when it is given.
testFileReport : PreludeInputs ->
  List Engine ->
  Option String ->
  String ->
  String ->
  <IO> Json
testFileReport prelude engines only path tsrc =
  let outcome = match parseResult tsrc
    Err err =>
      let judge = judgeText prelude.pnStdlibDir path
      Err
        (TestDiagnosticError [
          FileDiags {
            path = path,
            source = tsrc,
            diags = errorsBeside judge path tsrc err,
          },
        ])
    Ok decls =>
      let roots = targetSearchRoots prelude.pnStdlibDir path
      let moduleId = singleRootId roots path
      runTestGradedReport
        TestOptions {
          engines = engines,
          cases = 100,
          filter = only,
          phases = PropsAndTests,
        }
        prelude
        TestTarget {
          path = path,
          source = tsrc,
          decls = desugarStamped moduleId "" decls,
          roots = roots,
          moduleId = moduleId,
        }
  testReportJson path engines outcome
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diag_json") ((mem "cjFileDiags" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "messageText" false) (mem "diagIsError" false) (mem "FileDiags" true))))
(DUse false (UseGroup ("driver" "errors_beside") ((mem "errorsBeside" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("driver" "judge_text") ((mem "judgeText" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetSearchRoots" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugarStamped" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseResult" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false) (mem "get" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Example" false) (mem "ExResult" true) (mem "exResultJsonFields" false) (mem "RunResult" true) (mem "Engine" true) (mem "engineName" false) (mem "exampleInput" false) (mem "exampleLine" false) (mem "runPassed" false) (mem "runFailed" false) (mem "runErrors" false) (mem "runDetails" false) (mem "noVerdictText" false))))
(DUse false (UseGroup ("tools" "eval_props") ((mem "propFailureKindJson" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "fieldStr" false))))
(DUse false (UseGroup ("tools" "mcp_reply") ((mem "ReplyBody" true) (mem "ToolReply" false) (mem "succeeded" false) (mem "toolArgError" false) (mem "cannotReadFile" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "propResultName" false) (mem "propResultDetail" false) (mem "propResultEngine" false) (mem "propResultSeed" false) (mem "propResultCases" false) (mem "propResultFailureKind" false))))
(DUse false (UseGroup ("tools" "target_parse") ((mem "TestTarget" true) (mem "singleRootId" false))))
(DUse false (UseGroup ("tools" "test_cmd") ((mem "runTestGradedReport" false))))
(DUse false (UseGroup ("tools" "test_gate") ((mem "TestReportError" true))))
(DUse false (UseGroup ("tools" "test_json") ((mem "cliAllDoctestRunsOk" false) (mem "cliNotRunField" false) (mem "cliPrimaryEngineName" false) (mem "noneNotRun" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "PhaseScope" true) (mem "TestOptions" true))))
(DUse false (UseGroup ("tools" "test_pins_report") ((mem "GradedTest" false) (mem "gradedTestIssue" false) (mem "gradedTestPinDetail" false) (mem "gradedTestRaw" false) (mem "gradedTestStatus" false) (mem "knownRedCountTests" false) (mem "GradedProp" false) (mem "gradedPropRaw" false) (mem "gradedPropPassed" false) (mem "gradedPropStatus" false) (mem "gradedPropRawStatus" false) (mem "gradedPropIssue" false) (mem "gradedPropPinDetail" false) (mem "knownRedCountProps" false))))
(DUse false (UseGroup ("tools" "test_report") ((mem "GradedReport" true) (mem "cliCountFailedGradedTests" false) (mem "cliCountPassedGradedTests" false) (mem "cliCountPassedGradedProps" false) (mem "cliCountFailedGradedProps" false) (mem "gradedRows" false) (mem "propLineField" false))))
(DTypeSig false "mcpTestDefaultEngines" (TyApp (TyCon "List") (TyCon "Engine")))
(DFunDef false "mcpTestDefaultEngines" () (EListLit (EVar "EngNative")))
(DTypeSig false "mcpTestEngineHasNative" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "Bool")))
(DFunDef false "mcpTestEngineHasNative" ((PList)) (EVar "False"))
(DFunDef false "mcpTestEngineHasNative" ((PCons (PCon "EngNative") PWild)) (EVar "True"))
(DFunDef false "mcpTestEngineHasNative" ((PCons PWild (PVar "rest"))) (EApp (EVar "mcpTestEngineHasNative") (EVar "rest")))
(DTypeSig false "mcpTestEnginesArg" (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Engine")))))
(DFunDef false "mcpTestEnginesArg" ((PVar "args")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "engine"))) (EVar "args")) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "mcpTestDefaultEngines"))) (arm (PCon "Some" (PCon "JString" (PLit (LString "native")))) () (EApp (EVar "Ok") (EListLit (EVar "EngNative")))) (arm (PCon "Some" (PCon "JString" (PLit (LString "eval")))) () (EApp (EVar "Ok") (EListLit (EVar "EngInterp")))) (arm (PCon "Some" (PCon "JString" (PVar "other"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_test: unknown engine '")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "' — 'engine' must be \"native\" (default) or \"eval\""))))) (arm (PCon "Some" PWild) () (EApp (EVar "Err") (ELit (LString "medaka_test: 'engine' must be a string, \"native\" (default) or \"eval\""))))))
(DTypeSig false "mcpTestCaveat" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "String")))
(DFunDef false "mcpTestCaveat" ((PVar "engines")) (EIf (EApp (EVar "mcpTestEngineHasNative") (EVar "engines")) (ELit (LString "Results are under the NATIVE backend, the same engine `medaka test` defaults to, for doctests, property tests and `test` blocks. If the native build is unavailable (no clang), engine \"eval\" asks for the interpreter instead.")) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (ELit (LString "⚠️ RESULTS ARE UNDER THE INTERPRETER (")) (EApp (EVar "$core.display") (EApp (EVar "engineName") (EVar "EngInterp")))) (ELit (LString "), NOT the native backend — report as \"passes under eval\", never unqualified (#81)."))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "mcpTestDescription" (TyCon "String"))
(DFunDef false "mcpTestDescription" () (ELit (LString "Run one file's doctests, property tests and `test` blocks, as `medaka test <file>` does; `filter` runs those whose name contains it. Each call is a native build unless `engine` is \"eval\". The tests are held to no policy and may read, write and start what this server may (installed on Linux, it has no network); `medaka manifest --tests <file>` prints what they perform.")))
(DTypeSig true "medakaTestSchema" (TyCon "Json"))
(DFunDef false "medakaTestSchema" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "object")))) (ETuple (ELit (LString "properties")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "The .mdk file."))))))) (ETuple (ELit (LString "engine")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "enum")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (ELit (LString "native"))) (EApp (EVar "JString") (ELit (LString "eval")))))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "\"native\" is the default."))))))) (ETuple (ELit (LString "filter")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Run only the doctests, properties and tests whose name holds this text.")))))))))) (ETuple (ELit (LString "required")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (ELit (LString "file")))))))))
(DTypeSig false "exampleJson" (TyFun (TyTuple (TyCon "Example") (TyCon "ExResult")) (TyCon "Json")))
(DFunDef false "exampleJson" ((PTuple (PVar "ex") (PVar "res"))) (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EBinOp "-" (EApp (EVar "exampleLine") (EVar "ex")) (ELit (LInt 1))))) (ETuple (ELit (LString "input")) (EApp (EVar "JString") (EApp (EVar "exampleInput") (EVar "ex"))))) (EApp (EVar "exResultJsonFields") (EVar "res")))))
(DTypeSig false "doctestsJson" (TyFun (TyCon "RunResult") (TyCon "Json")))
(DFunDef false "doctestsJson" ((PVar "run")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "total")) (EApp (EVar "JInt") (EBinOp "+" (EBinOp "+" (EApp (EVar "runPassed") (EVar "run")) (EApp (EVar "runFailed") (EVar "run"))) (EApp (EVar "runErrors") (EVar "run"))))) (ETuple (ELit (LString "passed")) (EApp (EVar "JInt") (EApp (EVar "runPassed") (EVar "run")))) (ETuple (ELit (LString "failed")) (EApp (EVar "JInt") (EApp (EVar "runFailed") (EVar "run")))) (ETuple (ELit (LString "errors")) (EApp (EVar "JInt") (EApp (EVar "runErrors") (EVar "run")))) (ETuple (ELit (LString "examples")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "exampleJson")) (EApp (EVar "runDetails") (EVar "run"))))))))
(DTypeSig false "propJson" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "GradedProp") (TyCon "Json"))))
(DFunDef false "propJson" ((PVar "lines") (PVar "row")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "gradedPropRaw") (EVar "row"))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "engine")) (EApp (EVar "JString") (EApp (EVar "propResultEngine") (EVar "p")))) (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EApp (EVar "propResultName") (EVar "p"))))) (EApp (EApp (EVar "propLineField") (EVar "lines")) (EVar "row"))) (EListLit (ETuple (ELit (LString "status")) (EApp (EVar "JString") (EApp (EVar "gradedPropStatus") (EVar "row")))) (ETuple (ELit (LString "rawStatus")) (EApp (EVar "JString") (EApp (EVar "gradedPropRawStatus") (EVar "row")))) (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EApp (EVar "propResultDetail") (EVar "p")))) (ETuple (ELit (LString "failureKind")) (EApp (EVar "propFailureKindJson") (EApp (EVar "propResultFailureKind") (EVar "p")))) (ETuple (ELit (LString "seed")) (EApp (EVar "JInt") (EApp (EVar "propResultSeed") (EVar "p")))) (ETuple (ELit (LString "cases")) (EApp (EVar "JInt") (EApp (EVar "propResultCases") (EVar "p")))))) (EApp (EVar "issueField") (EApp (EVar "gradedPropIssue") (EVar "row")))) (EApp (EVar "pinField") (EApp (EVar "gradedPropPinDetail") (EVar "row"))))))))
(DTypeSig false "issueField" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "issueField" ((PCon "None")) (EListLit))
(DFunDef false "issueField" ((PCon "Some" (PVar "issue"))) (EListLit (ETuple (ELit (LString "issue")) (EApp (EVar "JInt") (EVar "issue")))))
(DTypeSig false "pinField" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "pinField" ((PCon "None")) (EListLit))
(DFunDef false "pinField" ((PCon "Some" (PVar "detail"))) (EListLit (ETuple (ELit (LString "pin")) (EApp (EVar "JString") (EVar "detail")))))
(DTypeSig false "primaryDoctestRun" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyCon "RunResult")))
(DFunDef false "primaryDoctestRun" ((PList)) (EApp (EApp (EApp (EApp (EApp (EVar "RunResult") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit)))
(DFunDef false "primaryDoctestRun" ((PCons (PTuple PWild (PVar "run")) PWild)) (EVar "run"))
(DTypeSig false "testReportOk" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")) (TyCon "Bool")))
(DFunDef false "testReportOk" ((PCon "Err" PWild)) (EVar "False"))
(DFunDef false "testReportOk" ((PCon "Ok" (PVar "graded"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "cliAllDoctestRunsOk") (EFieldAccess (EVar "graded") "doctests")) (EApp (EApp (EVar "all") (EVar "gradedPropPassed")) (EFieldAccess (EVar "graded") "props"))) (EBinOp "==" (EApp (EVar "cliCountFailedGradedTests") (EFieldAccess (EVar "graded") "tests")) (ELit (LInt 0)))) (EApp (EVar "noneNotRun") (EFieldAccess (EVar "graded") "notRun"))))
(DTypeSig false "typeErrorField" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "typeErrorField" ((PCon "Ok" PWild)) (EListLit))
(DFunDef false "typeErrorField" ((PCon "Err" (PCon "TestSetupError" (PVar "errText")))) (EListLit (ETuple (ELit (LString "typeError")) (EApp (EVar "JString") (EVar "errText")))))
(DFunDef false "typeErrorField" ((PCon "Err" (PCon "TestDiagnosticError" (PVar "files")))) (EListLit (ETuple (ELit (LString "typeError")) (EApp (EVar "JString") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EVar "flatMap") (EVar "testDiagnosticMessages")) (EVar "files"))))) (ETuple (ELit (LString "typeDiagnostics")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "cjFileDiags")) (EVar "files"))))))
(DTypeSig false "testDiagnosticMessages" (TyFun (TyCon "FileDiags") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "testDiagnosticMessages" ((PVar "file")) (EApp (EApp (EVar "map") (EVar "messageText")) (EApp (EApp (EVar "filter") (EVar "diagIsError")) (EFieldAccess (EVar "file") "diags"))))
(DTypeSig false "testRowJson" (TyFun (TyCon "GradedTest") (TyCon "Json")))
(DFunDef false "testRowJson" ((PVar "row")) (EBlock (DoLet false false (PTuple PWild (PVar "name") (PVar "line") (PVar "raw")) (EApp (EVar "gradedTestRaw") (EVar "row"))) (DoLet false false (PVar "operands") (EMatch (EVar "raw") (arm (PCon "Pass" PWild PWild) () (EListLit)) (arm (PCon "Fail" (PVar "detail") (PVar "expected") (PVar "actual")) () (EBinOp "++" (EListLit (ETuple (ELit (LString "expected")) (EApp (EVar "JString") (EVar "expected"))) (ETuple (ELit (LString "actual")) (EApp (EVar "JString") (EVar "actual")))) (EIf (EBinOp "==" (EVar "detail") (ELit (LString ""))) (EListLit) (EListLit (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EVar "detail"))))))) (arm PWild () (EListLit (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EApp (EVar "noVerdictText") (EVar "raw")))))))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EVar "line"))) (ETuple (ELit (LString "status")) (EApp (EVar "JString") (EApp (EVar "gradedTestStatus") (EVar "row"))))) (EVar "operands")) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "n")) (EListLit (ETuple (ELit (LString "issue")) (EApp (EVar "JInt") (EVar "n")))))) (EApp (EVar "gradedTestIssue") (EVar "row")))) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "text")) (EListLit (ETuple (ELit (LString "pin")) (EApp (EVar "JString") (EVar "text")))))) (EApp (EVar "gradedTestPinDetail") (EVar "row"))))))))
(DTypeSig false "testReportJson" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")) (TyCon "Json")))))
(DFunDef false "testReportJson" ((PVar "path") (PVar "requested") (PVar "outcome")) (EBlock (DoLet false false (PRec "GradedReport" ((rf "doctests" None) (rf "props" None) (rf "propLines" None) (rf "tests" None) (rf "notRun" None)) false) (EApp (EVar "gradedRows") (EVar "outcome"))) (DoLet false false (PVar "engines") (EIf (EApp (EVar "isOk") (EVar "outcome")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "doctests")) (EVar "requested"))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "path"))) (ETuple (ELit (LString "engine")) (EApp (EVar "JString") (EApp (EVar "cliPrimaryEngineName") (EVar "engines")))) (ETuple (ELit (LString "note")) (EApp (EVar "JString") (EApp (EVar "mcpTestCaveat") (EVar "engines"))))) (EApp (EVar "typeErrorField") (EVar "outcome"))) (EListLit (ETuple (ELit (LString "doctests")) (EApp (EVar "doctestsJson") (EApp (EVar "primaryDoctestRun") (EVar "doctests")))) (ETuple (ELit (LString "properties")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EApp (EVar "propJson") (EVar "propLines"))) (EVar "props")))) (ETuple (ELit (LString "tests")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "testRowJson")) (EVar "tests")))))) (EApp (EVar "cliNotRunField") (EVar "notRun"))) (EListLit (ETuple (ELit (LString "summary")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "passed")) (EApp (EVar "JInt") (EBinOp "+" (EBinOp "+" (EApp (EVar "runPassed") (EApp (EVar "primaryDoctestRun") (EVar "doctests"))) (EApp (EVar "cliCountPassedGradedProps") (EVar "props"))) (EApp (EVar "cliCountPassedGradedTests") (EVar "tests"))))) (ETuple (ELit (LString "failed")) (EApp (EVar "JInt") (EBinOp "+" (EBinOp "+" (EBinOp "+" (EApp (EVar "runFailed") (EApp (EVar "primaryDoctestRun") (EVar "doctests"))) (EApp (EVar "runErrors") (EApp (EVar "primaryDoctestRun") (EVar "doctests")))) (EApp (EVar "cliCountFailedGradedProps") (EVar "props"))) (EApp (EVar "cliCountFailedGradedTests") (EVar "tests"))))) (ETuple (ELit (LString "knownRed")) (EApp (EVar "JInt") (EBinOp "+" (EApp (EVar "knownRedCountProps") (EVar "props")) (EApp (EVar "knownRedCountTests") (EVar "tests"))))) (ETuple (ELit (LString "ok")) (EApp (EVar "JBool") (EApp (EVar "testReportOk") (EVar "outcome")))))))))))))
(DTypeSig true "runTestTool" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))
(DFunDef false "runTestTool" ((PVar "prelude") (PVar "args")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (arm (PCon "None") () (EApp (EVar "toolArgError") (ELit (LString "medaka_test: missing or invalid argument — require 'file' (string)")))) (arm (PCon "Some" (PVar "path")) () (EMatch (EApp (EVar "mcpTestEnginesArg") (EVar "args")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "toolArgError") (EVar "msg"))) (arm (PCon "Ok" (PVar "engines")) () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_test"))) (EVar "path")) (EVar "e"))) (arm (PCon "Ok" (PVar "tsrc")) () (EApp (EVar "testReply") (EApp (EApp (EApp (EApp (EApp (EVar "testFileReport") (EVar "prelude")) (EVar "engines")) (EApp (EApp (EVar "fieldStr") (ELit (LString "filter"))) (EVar "args"))) (EVar "path")) (EVar "tsrc"))))))))))
(DTypeSig false "testReply" (TyFun (TyCon "Json") (TyCon "ToolReply")))
(DFunDef false "testReply" ((PVar "report")) (EApp (EVar "succeeded") (EApp (EVar "TestReport") (EVar "report"))))
(DTypeSig false "testFileReport" (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Json"))))))))
(DFunDef false "testFileReport" ((PVar "prelude") (PVar "engines") (PVar "only") (PVar "path") (PVar "tsrc")) (EBlock (DoLet false false (PVar "outcome") (EMatch (EApp (EVar "parseResult") (EVar "tsrc")) (arm (PCon "Err" (PVar "err")) () (EBlock (DoLet false false (PVar "judge") (EApp (EApp (EVar "judgeText") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "path"))) (DoExpr (EApp (EVar "Err") (EApp (EVar "TestDiagnosticError") (EListLit (ERecordCreate "FileDiags" ((fa "path" (EVar "path")) (fa "source" (EVar "tsrc")) (fa "diags" (EApp (EApp (EApp (EApp (EVar "errorsBeside") (EVar "judge")) (EVar "path")) (EVar "tsrc")) (EVar "err"))))))))))) (arm (PCon "Ok" (PVar "decls")) () (EBlock (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "path"))) (DoLet false false (PVar "moduleId") (EApp (EApp (EVar "singleRootId") (EVar "roots")) (EVar "path"))) (DoExpr (EApp (EApp (EApp (EVar "runTestGradedReport") (ERecordCreate "TestOptions" ((fa "engines" (EVar "engines")) (fa "cases" (ELit (LInt 100))) (fa "filter" (EVar "only")) (fa "phases" (EVar "PropsAndTests"))))) (EVar "prelude")) (ERecordCreate "TestTarget" ((fa "path" (EVar "path")) (fa "source" (EVar "tsrc")) (fa "decls" (EApp (EApp (EApp (EVar "desugarStamped") (EVar "moduleId")) (ELit (LString ""))) (EVar "decls"))) (fa "roots" (EVar "roots")) (fa "moduleId" (EVar "moduleId")))))))))) (DoExpr (EApp (EApp (EApp (EVar "testReportJson") (EVar "path")) (EVar "engines")) (EVar "outcome")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diag_json") ((mem "cjFileDiags" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "messageText" false) (mem "diagIsError" false) (mem "FileDiags" true))))
(DUse false (UseGroup ("driver" "errors_beside") ((mem "errorsBeside" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("driver" "judge_text") ((mem "judgeText" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetSearchRoots" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugarStamped" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseResult" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false) (mem "get" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Example" false) (mem "ExResult" true) (mem "exResultJsonFields" false) (mem "RunResult" true) (mem "Engine" true) (mem "engineName" false) (mem "exampleInput" false) (mem "exampleLine" false) (mem "runPassed" false) (mem "runFailed" false) (mem "runErrors" false) (mem "runDetails" false) (mem "noVerdictText" false))))
(DUse false (UseGroup ("tools" "eval_props") ((mem "propFailureKindJson" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "fieldStr" false))))
(DUse false (UseGroup ("tools" "mcp_reply") ((mem "ReplyBody" true) (mem "ToolReply" false) (mem "succeeded" false) (mem "toolArgError" false) (mem "cannotReadFile" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "propResultName" false) (mem "propResultDetail" false) (mem "propResultEngine" false) (mem "propResultSeed" false) (mem "propResultCases" false) (mem "propResultFailureKind" false))))
(DUse false (UseGroup ("tools" "target_parse") ((mem "TestTarget" true) (mem "singleRootId" false))))
(DUse false (UseGroup ("tools" "test_cmd") ((mem "runTestGradedReport" false))))
(DUse false (UseGroup ("tools" "test_gate") ((mem "TestReportError" true))))
(DUse false (UseGroup ("tools" "test_json") ((mem "cliAllDoctestRunsOk" false) (mem "cliNotRunField" false) (mem "cliPrimaryEngineName" false) (mem "noneNotRun" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "PhaseScope" true) (mem "TestOptions" true))))
(DUse false (UseGroup ("tools" "test_pins_report") ((mem "GradedTest" false) (mem "gradedTestIssue" false) (mem "gradedTestPinDetail" false) (mem "gradedTestRaw" false) (mem "gradedTestStatus" false) (mem "knownRedCountTests" false) (mem "GradedProp" false) (mem "gradedPropRaw" false) (mem "gradedPropPassed" false) (mem "gradedPropStatus" false) (mem "gradedPropRawStatus" false) (mem "gradedPropIssue" false) (mem "gradedPropPinDetail" false) (mem "knownRedCountProps" false))))
(DUse false (UseGroup ("tools" "test_report") ((mem "GradedReport" true) (mem "cliCountFailedGradedTests" false) (mem "cliCountPassedGradedTests" false) (mem "cliCountPassedGradedProps" false) (mem "cliCountFailedGradedProps" false) (mem "gradedRows" false) (mem "propLineField" false))))
(DTypeSig false "mcpTestDefaultEngines" (TyApp (TyCon "List") (TyCon "Engine")))
(DFunDef false "mcpTestDefaultEngines" () (EListLit (EVar "EngNative")))
(DTypeSig false "mcpTestEngineHasNative" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "Bool")))
(DFunDef false "mcpTestEngineHasNative" ((PList)) (EVar "False"))
(DFunDef false "mcpTestEngineHasNative" ((PCons (PCon "EngNative") PWild)) (EVar "True"))
(DFunDef false "mcpTestEngineHasNative" ((PCons PWild (PVar "rest"))) (EApp (EVar "mcpTestEngineHasNative") (EVar "rest")))
(DTypeSig false "mcpTestEnginesArg" (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Engine")))))
(DFunDef false "mcpTestEnginesArg" ((PVar "args")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "engine"))) (EVar "args")) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "mcpTestDefaultEngines"))) (arm (PCon "Some" (PCon "JString" (PLit (LString "native")))) () (EApp (EVar "Ok") (EListLit (EVar "EngNative")))) (arm (PCon "Some" (PCon "JString" (PLit (LString "eval")))) () (EApp (EVar "Ok") (EListLit (EVar "EngInterp")))) (arm (PCon "Some" (PCon "JString" (PVar "other"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_test: unknown engine '")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "' — 'engine' must be \"native\" (default) or \"eval\""))))) (arm (PCon "Some" PWild) () (EApp (EVar "Err") (ELit (LString "medaka_test: 'engine' must be a string, \"native\" (default) or \"eval\""))))))
(DTypeSig false "mcpTestCaveat" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "String")))
(DFunDef false "mcpTestCaveat" ((PVar "engines")) (EIf (EApp (EVar "mcpTestEngineHasNative") (EVar "engines")) (ELit (LString "Results are under the NATIVE backend, the same engine `medaka test` defaults to, for doctests, property tests and `test` blocks. If the native build is unavailable (no clang), engine \"eval\" asks for the interpreter instead.")) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (ELit (LString "⚠️ RESULTS ARE UNDER THE INTERPRETER (")) (EApp (EVar "$core.display") (EApp (EVar "engineName") (EVar "EngInterp")))) (ELit (LString "), NOT the native backend — report as \"passes under eval\", never unqualified (#81)."))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "mcpTestDescription" (TyCon "String"))
(DFunDef false "mcpTestDescription" () (ELit (LString "Run one file's doctests, property tests and `test` blocks, as `medaka test <file>` does; `filter` runs those whose name contains it. Each call is a native build unless `engine` is \"eval\". The tests are held to no policy and may read, write and start what this server may (installed on Linux, it has no network); `medaka manifest --tests <file>` prints what they perform.")))
(DTypeSig true "medakaTestSchema" (TyCon "Json"))
(DFunDef false "medakaTestSchema" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "object")))) (ETuple (ELit (LString "properties")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "The .mdk file."))))))) (ETuple (ELit (LString "engine")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "enum")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (ELit (LString "native"))) (EApp (EVar "JString") (ELit (LString "eval")))))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "\"native\" is the default."))))))) (ETuple (ELit (LString "filter")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Run only the doctests, properties and tests whose name holds this text.")))))))))) (ETuple (ELit (LString "required")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (ELit (LString "file")))))))))
(DTypeSig false "exampleJson" (TyFun (TyTuple (TyCon "Example") (TyCon "ExResult")) (TyCon "Json")))
(DFunDef false "exampleJson" ((PTuple (PVar "ex") (PVar "res"))) (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EBinOp "-" (EApp (EVar "exampleLine") (EVar "ex")) (ELit (LInt 1))))) (ETuple (ELit (LString "input")) (EApp (EVar "JString") (EApp (EVar "exampleInput") (EVar "ex"))))) (EApp (EVar "exResultJsonFields") (EVar "res")))))
(DTypeSig false "doctestsJson" (TyFun (TyCon "RunResult") (TyCon "Json")))
(DFunDef false "doctestsJson" ((PVar "run")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "total")) (EApp (EVar "JInt") (EBinOp "+" (EBinOp "+" (EApp (EVar "runPassed") (EVar "run")) (EApp (EVar "runFailed") (EVar "run"))) (EApp (EVar "runErrors") (EVar "run"))))) (ETuple (ELit (LString "passed")) (EApp (EVar "JInt") (EApp (EVar "runPassed") (EVar "run")))) (ETuple (ELit (LString "failed")) (EApp (EVar "JInt") (EApp (EVar "runFailed") (EVar "run")))) (ETuple (ELit (LString "errors")) (EApp (EVar "JInt") (EApp (EVar "runErrors") (EVar "run")))) (ETuple (ELit (LString "examples")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "exampleJson")) (EApp (EVar "runDetails") (EVar "run"))))))))
(DTypeSig false "propJson" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "GradedProp") (TyCon "Json"))))
(DFunDef false "propJson" ((PVar "lines") (PVar "row")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "gradedPropRaw") (EVar "row"))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "engine")) (EApp (EVar "JString") (EApp (EVar "propResultEngine") (EVar "p")))) (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EApp (EVar "propResultName") (EVar "p"))))) (EApp (EApp (EVar "propLineField") (EVar "lines")) (EVar "row"))) (EListLit (ETuple (ELit (LString "status")) (EApp (EVar "JString") (EApp (EVar "gradedPropStatus") (EVar "row")))) (ETuple (ELit (LString "rawStatus")) (EApp (EVar "JString") (EApp (EVar "gradedPropRawStatus") (EVar "row")))) (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EApp (EVar "propResultDetail") (EVar "p")))) (ETuple (ELit (LString "failureKind")) (EApp (EVar "propFailureKindJson") (EApp (EVar "propResultFailureKind") (EVar "p")))) (ETuple (ELit (LString "seed")) (EApp (EVar "JInt") (EApp (EVar "propResultSeed") (EVar "p")))) (ETuple (ELit (LString "cases")) (EApp (EVar "JInt") (EApp (EVar "propResultCases") (EVar "p")))))) (EApp (EVar "issueField") (EApp (EVar "gradedPropIssue") (EVar "row")))) (EApp (EVar "pinField") (EApp (EVar "gradedPropPinDetail") (EVar "row"))))))))
(DTypeSig false "issueField" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "issueField" ((PCon "None")) (EListLit))
(DFunDef false "issueField" ((PCon "Some" (PVar "issue"))) (EListLit (ETuple (ELit (LString "issue")) (EApp (EVar "JInt") (EVar "issue")))))
(DTypeSig false "pinField" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "pinField" ((PCon "None")) (EListLit))
(DFunDef false "pinField" ((PCon "Some" (PVar "detail"))) (EListLit (ETuple (ELit (LString "pin")) (EApp (EVar "JString") (EVar "detail")))))
(DTypeSig false "primaryDoctestRun" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyCon "RunResult")))
(DFunDef false "primaryDoctestRun" ((PList)) (EApp (EApp (EApp (EApp (EApp (EVar "RunResult") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit)))
(DFunDef false "primaryDoctestRun" ((PCons (PTuple PWild (PVar "run")) PWild)) (EVar "run"))
(DTypeSig false "testReportOk" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")) (TyCon "Bool")))
(DFunDef false "testReportOk" ((PCon "Err" PWild)) (EVar "False"))
(DFunDef false "testReportOk" ((PCon "Ok" (PVar "graded"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "cliAllDoctestRunsOk") (EFieldAccess (EVar "graded") "doctests")) (EApp (EApp (EDictApp "all") (EVar "gradedPropPassed")) (EFieldAccess (EVar "graded") "props"))) (EBinOp "==" (EApp (EVar "cliCountFailedGradedTests") (EFieldAccess (EVar "graded") "tests")) (ELit (LInt 0)))) (EApp (EVar "noneNotRun") (EFieldAccess (EVar "graded") "notRun"))))
(DTypeSig false "typeErrorField" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "typeErrorField" ((PCon "Ok" PWild)) (EListLit))
(DFunDef false "typeErrorField" ((PCon "Err" (PCon "TestSetupError" (PVar "errText")))) (EListLit (ETuple (ELit (LString "typeError")) (EApp (EVar "JString") (EVar "errText")))))
(DFunDef false "typeErrorField" ((PCon "Err" (PCon "TestDiagnosticError" (PVar "files")))) (EListLit (ETuple (ELit (LString "typeError")) (EApp (EVar "JString") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EDictApp "flatMap") (EVar "testDiagnosticMessages")) (EVar "files"))))) (ETuple (ELit (LString "typeDiagnostics")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "cjFileDiags")) (EVar "files"))))))
(DTypeSig false "testDiagnosticMessages" (TyFun (TyCon "FileDiags") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "testDiagnosticMessages" ((PVar "file")) (EApp (EApp (EMethodRef "map") (EVar "messageText")) (EApp (EApp (EMethodRef "filter") (EVar "diagIsError")) (EFieldAccess (EVar "file") "diags"))))
(DTypeSig false "testRowJson" (TyFun (TyCon "GradedTest") (TyCon "Json")))
(DFunDef false "testRowJson" ((PVar "row")) (EBlock (DoLet false false (PTuple PWild (PVar "name") (PVar "line") (PVar "raw")) (EApp (EVar "gradedTestRaw") (EVar "row"))) (DoLet false false (PVar "operands") (EMatch (EVar "raw") (arm (PCon "Pass" PWild PWild) () (EListLit)) (arm (PCon "Fail" (PVar "detail") (PVar "expected") (PVar "actual")) () (EBinOp "++" (EListLit (ETuple (ELit (LString "expected")) (EApp (EVar "JString") (EVar "expected"))) (ETuple (ELit (LString "actual")) (EApp (EVar "JString") (EVar "actual")))) (EIf (EBinOp "==" (EVar "detail") (ELit (LString ""))) (EListLit) (EListLit (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EVar "detail"))))))) (arm PWild () (EListLit (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EApp (EVar "noVerdictText") (EVar "raw")))))))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EVar "line"))) (ETuple (ELit (LString "status")) (EApp (EVar "JString") (EApp (EVar "gradedTestStatus") (EVar "row"))))) (EVar "operands")) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "n")) (EListLit (ETuple (ELit (LString "issue")) (EApp (EVar "JInt") (EVar "n")))))) (EApp (EVar "gradedTestIssue") (EVar "row")))) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "text")) (EListLit (ETuple (ELit (LString "pin")) (EApp (EVar "JString") (EVar "text")))))) (EApp (EVar "gradedTestPinDetail") (EVar "row"))))))))
(DTypeSig false "testReportJson" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")) (TyCon "Json")))))
(DFunDef false "testReportJson" ((PVar "path") (PVar "requested") (PVar "outcome")) (EBlock (DoLet false false (PRec "GradedReport" ((rf "doctests" None) (rf "props" None) (rf "propLines" None) (rf "tests" None) (rf "notRun" None)) false) (EApp (EVar "gradedRows") (EVar "outcome"))) (DoLet false false (PVar "engines") (EIf (EApp (EVar "isOk") (EVar "outcome")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "doctests")) (EVar "requested"))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "path"))) (ETuple (ELit (LString "engine")) (EApp (EVar "JString") (EApp (EVar "cliPrimaryEngineName") (EVar "engines")))) (ETuple (ELit (LString "note")) (EApp (EVar "JString") (EApp (EVar "mcpTestCaveat") (EVar "engines"))))) (EApp (EVar "typeErrorField") (EVar "outcome"))) (EListLit (ETuple (ELit (LString "doctests")) (EApp (EVar "doctestsJson") (EApp (EVar "primaryDoctestRun") (EVar "doctests")))) (ETuple (ELit (LString "properties")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EApp (EVar "propJson") (EVar "propLines"))) (EVar "props")))) (ETuple (ELit (LString "tests")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "testRowJson")) (EVar "tests")))))) (EApp (EVar "cliNotRunField") (EVar "notRun"))) (EListLit (ETuple (ELit (LString "summary")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "passed")) (EApp (EVar "JInt") (EBinOp "+" (EBinOp "+" (EApp (EVar "runPassed") (EApp (EVar "primaryDoctestRun") (EVar "doctests"))) (EApp (EVar "cliCountPassedGradedProps") (EVar "props"))) (EApp (EVar "cliCountPassedGradedTests") (EVar "tests"))))) (ETuple (ELit (LString "failed")) (EApp (EVar "JInt") (EBinOp "+" (EBinOp "+" (EBinOp "+" (EApp (EVar "runFailed") (EApp (EVar "primaryDoctestRun") (EVar "doctests"))) (EApp (EVar "runErrors") (EApp (EVar "primaryDoctestRun") (EVar "doctests")))) (EApp (EVar "cliCountFailedGradedProps") (EVar "props"))) (EApp (EVar "cliCountFailedGradedTests") (EVar "tests"))))) (ETuple (ELit (LString "knownRed")) (EApp (EVar "JInt") (EBinOp "+" (EApp (EVar "knownRedCountProps") (EVar "props")) (EApp (EVar "knownRedCountTests") (EVar "tests"))))) (ETuple (ELit (LString "ok")) (EApp (EVar "JBool") (EApp (EVar "testReportOk") (EVar "outcome")))))))))))))
(DTypeSig true "runTestTool" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))
(DFunDef false "runTestTool" ((PVar "prelude") (PVar "args")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (arm (PCon "None") () (EApp (EVar "toolArgError") (ELit (LString "medaka_test: missing or invalid argument — require 'file' (string)")))) (arm (PCon "Some" (PVar "path")) () (EMatch (EApp (EVar "mcpTestEnginesArg") (EVar "args")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "toolArgError") (EVar "msg"))) (arm (PCon "Ok" (PVar "engines")) () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_test"))) (EVar "path")) (EVar "e"))) (arm (PCon "Ok" (PVar "tsrc")) () (EApp (EVar "testReply") (EApp (EApp (EApp (EApp (EApp (EVar "testFileReport") (EVar "prelude")) (EVar "engines")) (EApp (EApp (EVar "fieldStr") (ELit (LString "filter"))) (EVar "args"))) (EVar "path")) (EVar "tsrc"))))))))))
(DTypeSig false "testReply" (TyFun (TyCon "Json") (TyCon "ToolReply")))
(DFunDef false "testReply" ((PVar "report")) (EApp (EVar "succeeded") (EApp (EVar "TestReport") (EVar "report"))))
(DTypeSig false "testFileReport" (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Json"))))))))
(DFunDef false "testFileReport" ((PVar "prelude") (PVar "engines") (PVar "only") (PVar "path") (PVar "tsrc")) (EBlock (DoLet false false (PVar "outcome") (EMatch (EApp (EVar "parseResult") (EVar "tsrc")) (arm (PCon "Err" (PVar "err")) () (EBlock (DoLet false false (PVar "judge") (EApp (EApp (EVar "judgeText") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "path"))) (DoExpr (EApp (EVar "Err") (EApp (EVar "TestDiagnosticError") (EListLit (ERecordCreate "FileDiags" ((fa "path" (EVar "path")) (fa "source" (EVar "tsrc")) (fa "diags" (EApp (EApp (EApp (EApp (EVar "errorsBeside") (EVar "judge")) (EVar "path")) (EVar "tsrc")) (EVar "err"))))))))))) (arm (PCon "Ok" (PVar "decls")) () (EBlock (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "path"))) (DoLet false false (PVar "moduleId") (EApp (EApp (EVar "singleRootId") (EVar "roots")) (EVar "path"))) (DoExpr (EApp (EApp (EApp (EVar "runTestGradedReport") (ERecordCreate "TestOptions" ((fa "engines" (EVar "engines")) (fa "cases" (ELit (LInt 100))) (fa "filter" (EVar "only")) (fa "phases" (EVar "PropsAndTests"))))) (EVar "prelude")) (ERecordCreate "TestTarget" ((fa "path" (EVar "path")) (fa "source" (EVar "tsrc")) (fa "decls" (EApp (EApp (EApp (EVar "desugarStamped") (EVar "moduleId")) (ELit (LString ""))) (EVar "decls"))) (fa "roots" (EVar "roots")) (fa "moduleId" (EVar "moduleId")))))))))) (DoExpr (EApp (EApp (EApp (EVar "testReportJson") (EVar "path")) (EVar "engines")) (EVar "outcome")))))
