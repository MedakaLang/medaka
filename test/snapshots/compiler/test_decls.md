# META
source_lines=244
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/test_decls.mdk — the `test "…"` phase: a file's declarations with
-- their source lines, each engine's result for every one of them, and the refusal
-- of a file whose tests reach an extern the interpreter does not provide.
--
-- A test pinned as an expected error of a compiled engine runs in a probe of its
-- own, so its abort cannot end the batch.

import frontend.ast.{Decl, Expr}
import tools.target_parse.{TestTarget, targetDesugared}
import tools.doctest.{ExResult(..), Engine, engineName}
import tools.native_test_decls.{runNativeTests}
import tools.native_probe.{NativeArmResults(..), armResultsFor}
import tools.probe_backend.{ProbeBackend, probeBackendOf}
import tools.eval_props.{EvalWorkerRows(..)}
import tools.test_pins.{
  TargetPins, PinKind(..), TestExpectedFailure(..), TestPin, targetPin
}
import tools.test_runner.{collectTests}
import support.util.{filterList}
import tools.test_options.{TestOptions}
import tools.test_selection.{filterTestsByName, nativeRawTests, runsTests}
import tools.test_trees.{EngineRows, elaboratedRootProps}

-- The `test "…"` decls to evaluate: the elaborated root module's, with each
-- body's source line recovered from the located parse.
export
rootTestsOf : Option String ->
  TestTarget ->
  List (String, List Decl) ->
  List (String, Int, Expr)
rootTestsOf filterOpt target modsM =
  filterTestsByName
    filterOpt
    (attachRawLines
      (testLineTests target.source)
      (collectTests (elaboratedRootProps modsM target.decls)))

-- Line map keyed by test name, from the located parse of the source held by
-- `targetDesugared` (an unlocated `parse` would leave placeholder line-1 locs).
testLineTests : String -> List (String, Int, Expr)
testLineTests tsrc = collectTests (targetDesugared tsrc)

-- The elaborated (dict-passed) body loses its leading ELoc (the marker rewrites
-- the leftmost method EVar into a dict node), so take each test's line from the
-- RAW parsed decls.
--
-- #2295 (b): matched by POSITION, not by test NAME. A name match
-- collapses two same-named `test "…"` decls onto one line and reports line 0
-- for any name it fails to find (which can also happen silently on a
-- rename mismatch between the two decl lists). `raw` and the elaborated
-- `DTest` list both come from the SAME source (`testLineTests tsrc` and
-- `collectTests rootTests` respectively) via the same desugar pipeline that
-- neither reorders nor drops/duplicates DTest decls, so the Nth raw entry and
-- the Nth elaborated entry are the SAME source `test "…"` decl regardless of
-- what either is named — a position match survives duplicate names, and a raw
-- list at least as long as the elaborated one (the normal case) never falls
-- back to `0`.
attachRawLines : List (String, Int, Expr) ->
  List (String, Int, Expr) ->
  List (String, Int, Expr)
attachRawLines _ [] = []
attachRawLines [] ((name, _, body) :: rest) =
  (name, 0, body) :: attachRawLines [] rest
attachRawLines ((_, l, _) :: rawRest) ((name, _, body) :: rest) =
  (name, l, body) :: attachRawLines rawRest rest

-- `medaka test` evaluates `test "…"` bodies under a capability policy
-- (eval.testCapableExterns) that binds the clock, the GC counter and stderr and
-- nothing else.  A body reaching past it — directly, or through a stdlib
-- wrapper like `runCommandOk` — would otherwise die mid-run with eval's own `unbound
-- identifier runCommand`, a message about the interpreter's internals that
-- names no test and arrives after earlier tests have already reported.
--
-- The gate answers the same question by name, before anything runs, and refuses
-- the WHOLE FILE rather than the individual test: the tests that would still
-- have run are not the point when the file as written cannot be run as asked.
-- `--native` compiles a real binary and so has no such policy, which is what
-- the diagnostic points at.
export
uncapableExternsMsg : String -> List String -> String
uncapableExternsMsg target names =
  "\{target}: `test \"…\"` declarations reach \{externWord names} \{joinCommas names}, which `medaka test` does not provide under the interpreter, so no test was run; run them natively with `medaka test --native \{target}`"

-- The same refusal for one doctest example, [label], of [target]: an example is
-- judged alone, so the others still run.
export
uncapableExampleMsg : String -> String -> List String -> String
uncapableExampleMsg target label names =
  "could not evaluate: \{label}: it reaches \{externWord names} \{joinCommas names}, which `medaka test` does not provide under the interpreter; run it natively with `medaka test --native \{target}`"

externWord : List String -> String
externWord [_] = "the extern"
externWord _ = "the externs"

joinCommas : List String -> String
joinCommas [] = ""
joinCommas [n] = "`\{n}`"
joinCommas (n :: rest) = "`\{n}`, " ++ joinCommas rest

-- One row per `test "…"` decl, which both the printing phase and `medaka test
-- --json` read, so the two report the same counts.
--
-- Each result carries the `Engine` that produced it, so `--json` can tag it.  Under `--engines eval,native` a file's tests appear once per engine —
-- the same test judged twice is two results, not one, because that is exactly
-- the disagreement a second engine exists to expose.
export
testDeclsReportPinned : TestOptions ->
  TestTarget ->
  TargetPins ->
  EngineRows ->
  <IO> List (Engine, String, Int, ExResult)
testDeclsReportPinned options target pins rows
  | not (runsTests options target) = []
  | otherwise = flatMap rowsOf options.engines
  where
    rowsOf engine =
      map
        (tagWithEngine engine)
        (testDeclsReportOn options target pins engine rows)

tagWithEngine : Engine ->
  (String, Int, ExResult) ->
  (Engine, String, Int, ExResult)
tagWithEngine e (name, line, result) = (e, name, line, result)

testDeclsReportOn : TestOptions ->
  TestTarget ->
  TargetPins ->
  Engine ->
  EngineRows ->
  <IO> List (String, Int, ExResult)
testDeclsReportOn options target pins engine rows = match probeBackendOf engine
  None => workerTestRows rows.worker
  Some backend =>
    compiledTestsReport options target pins engine backend rows.merged

-- A compiled engine's `test "…"` results: the merged probe's when that engine
-- built it, else the batch probe and one probe per pinned test.
compiledTestsReport : TestOptions ->
  TestTarget ->
  TargetPins ->
  Engine ->
  ProbeBackend ->
  Option NativeArmResults ->
  <IO> List (String, Int, ExResult)
compiledTestsReport options target pins engine backend merged =
  let tests = filterTestsByName options.filter (nativeRawTests target.source)
  let engineText = engineName engine
  match armResultsFor engine merged
    Some (NativeArmResults _ _ _ ordinary pinned) =>
      nativeTestsWithPinnedErrors engineText pins tests ordinary pinned
    None =>
      let (ordinary, pinned) = nativeTestArms engine pins tests
      let ordinaryResults =
        runNativeTests backend target.path target.source ordinary
      let pinnedResults =
        map (t => runNativeTests backend target.path target.source [t]) pinned
      nativeTestsWithPinnedErrors
        engineText
        pins
        tests
        ordinaryResults
        pinnedResults

notExpectedNativeError : String -> TargetPins -> (String, Int, Expr) -> Bool
notExpectedNativeError engine pins (name, _, _) =
  not (isExpectedNativeError engine pins name)

-- Is [name] pinned as an expected error of the engine named [engine]?
isExpectedNativeError : String -> TargetPins -> String -> Bool
isExpectedNativeError engine pins name =
  match targetPin pins TestPin name engine
    Some pin => match pin.pinExpected
      Some (ExpectError _) => True
      _ => False
    None => False

export
nativeTestArmsOf : TestOptions ->
  TestTarget ->
  TargetPins ->
  Engine ->
  Option (List (String, Int, Expr), List (String, Int, Expr))
nativeTestArmsOf options target pins engine =
  if runsTests options target then
    Some
      (nativeTestArms
        engine
        pins
        (filterTestsByName options.filter (nativeRawTests target.source)))
  else
    None

-- The ordinary tests, which run as one batch, and the tests pinned as an
-- expected error of [engine], each of which runs on its own so that its abort
-- cannot end the batch.
nativeTestArms : Engine ->
  TargetPins ->
  List (String, Int, Expr) ->
  (List (String, Int, Expr), List (String, Int, Expr))
nativeTestArms engine pins tests = (
  filterList (notExpectedNativeError (engineName engine) pins) tests,
  filterList
    ((name, _, _) => isExpectedNativeError (engineName engine) pins name)
    tests,
)

-- Recombine the batch's results and each pinned test's own by source tuple, so
-- later ordinary tests cannot vanish behind the known abort and duplicate
-- unpinned names stay ordered.
nativeTestsWithPinnedErrors : String ->
  TargetPins ->
  List (String, Int, Expr) ->
  List ExResult ->
  List (List ExResult) ->
  List (String, Int, ExResult)
nativeTestsWithPinnedErrors engine pins xs0 ordinary0 pinned0 = go xs0 ordinary0 pinned0
  where
    go [] _ _ = []
    go ((name, line, _) :: rest) ordinary pinned =
      if isExpectedNativeError engine pins name then match pinned
        [result] :: pinnedRest =>
          (name, line, result) :: go rest ordinary pinnedRest
        _ :: pinnedRest =>
          (name, line, noSelectedResult engine) :: go rest ordinary pinnedRest
        [] => (name, line, noSelectedResult engine) :: go rest ordinary []
      else match ordinary
        [] => (name, line, noSelectedResult engine) :: go rest [] pinned
        result :: ordinaryRest =>
          (name, line, result) :: go rest ordinaryRest pinned

noSelectedResult : String -> ExResult
noSelectedResult engine =
  Errored "\{engine} test runner returned no selected result"

workerTestRows : EvalWorkerRows -> List (String, Int, ExResult)
workerTestRows (EvalWorkerRows _ tests) = tests

export
testRowsForPins : List (Engine, String, Int, ExResult) ->
  List (String, String, Int, ExResult)
testRowsForPins [] = []
testRowsForPins ((engine, name, line, result) :: rest) =
  (engineName engine, name, line, result) :: testRowsForPins rest
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "Expr" false))))
(DUse false (UseGroup ("tools" "target_parse") ((mem "TestTarget" false) (mem "targetDesugared" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "ExResult" true) (mem "Engine" false) (mem "engineName" false))))
(DUse false (UseGroup ("tools" "native_test_decls") ((mem "runNativeTests" false))))
(DUse false (UseGroup ("tools" "native_probe") ((mem "NativeArmResults" true) (mem "armResultsFor" false))))
(DUse false (UseGroup ("tools" "probe_backend") ((mem "ProbeBackend" false) (mem "probeBackendOf" false))))
(DUse false (UseGroup ("tools" "eval_props") ((mem "EvalWorkerRows" true))))
(DUse false (UseGroup ("tools" "test_pins") ((mem "TargetPins" false) (mem "PinKind" true) (mem "TestExpectedFailure" true) (mem "TestPin" false) (mem "targetPin" false))))
(DUse false (UseGroup ("tools" "test_runner") ((mem "collectTests" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "TestOptions" false))))
(DUse false (UseGroup ("tools" "test_selection") ((mem "filterTestsByName" false) (mem "nativeRawTests" false) (mem "runsTests" false))))
(DUse false (UseGroup ("tools" "test_trees") ((mem "EngineRows" false) (mem "elaboratedRootProps" false))))
(DTypeSig true "rootTestsOf" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr")))))))
(DFunDef false "rootTestsOf" ((PVar "filterOpt") (PVar "target") (PVar "modsM")) (EApp (EApp (EVar "filterTestsByName") (EVar "filterOpt")) (EApp (EApp (EVar "attachRawLines") (EApp (EVar "testLineTests") (EFieldAccess (EVar "target") "source"))) (EApp (EVar "collectTests") (EApp (EApp (EVar "elaboratedRootProps") (EVar "modsM")) (EFieldAccess (EVar "target") "decls"))))))
(DTypeSig false "testLineTests" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr")))))
(DFunDef false "testLineTests" ((PVar "tsrc")) (EApp (EVar "collectTests") (EApp (EVar "targetDesugared") (EVar "tsrc"))))
(DTypeSig false "attachRawLines" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))))))
(DFunDef false "attachRawLines" (PWild (PList)) (EListLit))
(DFunDef false "attachRawLines" ((PList) (PCons (PTuple (PVar "name") PWild (PVar "body")) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "name") (ELit (LInt 0)) (EVar "body")) (EApp (EApp (EVar "attachRawLines") (EListLit)) (EVar "rest"))))
(DFunDef false "attachRawLines" ((PCons (PTuple PWild (PVar "l") PWild) (PVar "rawRest")) (PCons (PTuple (PVar "name") PWild (PVar "body")) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "name") (EVar "l") (EVar "body")) (EApp (EApp (EVar "attachRawLines") (EVar "rawRest")) (EVar "rest"))))
(DTypeSig true "uncapableExternsMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "uncapableExternsMsg" ((PVar "target") (PVar "names")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": `test \"…\"` declarations reach "))) (EApp (EVar "$core.display") (EApp (EVar "externWord") (EVar "names")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "joinCommas") (EVar "names")))) (ELit (LString ", which `medaka test` does not provide under the interpreter, so no test was run; run them natively with `medaka test --native "))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "`"))))
(DTypeSig true "uncapableExampleMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "uncapableExampleMsg" ((PVar "target") (PVar "label") (PVar "names")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not evaluate: ")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ": it reaches "))) (EApp (EVar "$core.display") (EApp (EVar "externWord") (EVar "names")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "joinCommas") (EVar "names")))) (ELit (LString ", which `medaka test` does not provide under the interpreter; run it natively with `medaka test --native "))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "`"))))
(DTypeSig false "externWord" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "externWord" ((PList PWild)) (ELit (LString "the extern")))
(DFunDef false "externWord" (PWild) (ELit (LString "the externs")))
(DTypeSig false "joinCommas" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinCommas" ((PList)) (ELit (LString "")))
(DFunDef false "joinCommas" ((PList (PVar "n"))) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "joinCommas" ((PCons (PVar "n") (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`, "))) (EApp (EVar "joinCommas") (EVar "rest"))))
(DTypeSig true "testDeclsReportPinned" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "EngineRows") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))))))
(DFunDef false "testDeclsReportPinned" ((PVar "options") (PVar "target") (PVar "pins") (PVar "rows")) (ELetGroup ((lgb "rowsOf" (clause ((PVar "engine")) (EApp (EApp (EVar "map") (EApp (EVar "tagWithEngine") (EVar "engine"))) (EApp (EApp (EApp (EApp (EApp (EVar "testDeclsReportOn") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine")) (EVar "rows")))))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "runsTests") (EVar "options")) (EVar "target"))) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EVar "flatMap") (EVar "rowsOf")) (EFieldAccess (EVar "options") "engines")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "tagWithEngine" (TyFun (TyCon "Engine") (TyFun (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult")) (TyTuple (TyCon "Engine") (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))
(DFunDef false "tagWithEngine" ((PVar "e") (PTuple (PVar "name") (PVar "line") (PVar "result"))) (ETuple (EVar "e") (EVar "name") (EVar "line") (EVar "result")))
(DTypeSig false "testDeclsReportOn" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "Engine") (TyFun (TyCon "EngineRows") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult"))))))))))
(DFunDef false "testDeclsReportOn" ((PVar "options") (PVar "target") (PVar "pins") (PVar "engine") (PVar "rows")) (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "None") () (EApp (EVar "workerTestRows") (EFieldAccess (EVar "rows") "worker"))) (arm (PCon "Some" (PVar "backend")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "compiledTestsReport") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine")) (EVar "backend")) (EFieldAccess (EVar "rows") "merged")))))
(DTypeSig false "compiledTestsReport" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "Engine") (TyFun (TyCon "ProbeBackend") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))))))))
(DFunDef false "compiledTestsReport" ((PVar "options") (PVar "target") (PVar "pins") (PVar "engine") (PVar "backend") (PVar "merged")) (EBlock (DoLet false false (PVar "tests") (EApp (EApp (EVar "filterTestsByName") (EFieldAccess (EVar "options") "filter")) (EApp (EVar "nativeRawTests") (EFieldAccess (EVar "target") "source")))) (DoLet false false (PVar "engineText") (EApp (EVar "engineName") (EVar "engine"))) (DoExpr (EMatch (EApp (EApp (EVar "armResultsFor") (EVar "engine")) (EVar "merged")) (arm (PCon "Some" (PCon "NativeArmResults" PWild PWild PWild (PVar "ordinary") (PVar "pinned"))) () (EApp (EApp (EApp (EApp (EApp (EVar "nativeTestsWithPinnedErrors") (EVar "engineText")) (EVar "pins")) (EVar "tests")) (EVar "ordinary")) (EVar "pinned"))) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "ordinary") (PVar "pinned")) (EApp (EApp (EApp (EVar "nativeTestArms") (EVar "engine")) (EVar "pins")) (EVar "tests"))) (DoLet false false (PVar "ordinaryResults") (EApp (EApp (EApp (EApp (EVar "runNativeTests") (EVar "backend")) (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "target") "source")) (EVar "ordinary"))) (DoLet false false (PVar "pinnedResults") (EApp (EApp (EVar "map") (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EVar "runNativeTests") (EVar "backend")) (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "target") "source")) (EListLit (EVar "t"))))) (EVar "pinned"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "nativeTestsWithPinnedErrors") (EVar "engineText")) (EVar "pins")) (EVar "tests")) (EVar "ordinaryResults")) (EVar "pinnedResults")))))))))
(DTypeSig false "notExpectedNativeError" (TyFun (TyCon "String") (TyFun (TyCon "TargetPins") (TyFun (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr")) (TyCon "Bool")))))
(DFunDef false "notExpectedNativeError" ((PVar "engine") (PVar "pins") (PTuple (PVar "name") PWild PWild)) (EApp (EVar "not") (EApp (EApp (EApp (EVar "isExpectedNativeError") (EVar "engine")) (EVar "pins")) (EVar "name"))))
(DTypeSig false "isExpectedNativeError" (TyFun (TyCon "String") (TyFun (TyCon "TargetPins") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "isExpectedNativeError" ((PVar "engine") (PVar "pins") (PVar "name")) (EMatch (EApp (EApp (EApp (EApp (EVar "targetPin") (EVar "pins")) (EVar "TestPin")) (EVar "name")) (EVar "engine")) (arm (PCon "Some" (PVar "pin")) () (EMatch (EFieldAccess (EVar "pin") "pinExpected") (arm (PCon "Some" (PCon "ExpectError" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "nativeTestArmsOf" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "Engine") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))))))))))
(DFunDef false "nativeTestArmsOf" ((PVar "options") (PVar "target") (PVar "pins") (PVar "engine")) (EIf (EApp (EApp (EVar "runsTests") (EVar "options")) (EVar "target")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "nativeTestArms") (EVar "engine")) (EVar "pins")) (EApp (EApp (EVar "filterTestsByName") (EFieldAccess (EVar "options") "filter")) (EApp (EVar "nativeRawTests") (EFieldAccess (EVar "target") "source"))))) (EVar "None")))
(DTypeSig false "nativeTestArms" (TyFun (TyCon "Engine") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))))))))
(DFunDef false "nativeTestArms" ((PVar "engine") (PVar "pins") (PVar "tests")) (ETuple (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "notExpectedNativeError") (EApp (EVar "engineName") (EVar "engine"))) (EVar "pins"))) (EVar "tests")) (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "name") PWild PWild)) (EApp (EApp (EApp (EVar "isExpectedNativeError") (EApp (EVar "engineName") (EVar "engine"))) (EVar "pins")) (EVar "name")))) (EVar "tests"))))
(DTypeSig false "nativeTestsWithPinnedErrors" (TyFun (TyCon "String") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyFun (TyApp (TyCon "List") (TyCon "ExResult")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "ExResult"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))))))
(DFunDef false "nativeTestsWithPinnedErrors" ((PVar "engine") (PVar "pins") (PVar "xs0") (PVar "ordinary0") (PVar "pinned0")) (ELetGroup ((lgb "go" (clause ((PList) PWild PWild) (EListLit)) (clause ((PCons (PTuple (PVar "name") (PVar "line") PWild) (PVar "rest")) (PVar "ordinary") (PVar "pinned")) (EIf (EApp (EApp (EApp (EVar "isExpectedNativeError") (EVar "engine")) (EVar "pins")) (EVar "name")) (EMatch (EVar "pinned") (arm (PCons (PList (PVar "result")) (PVar "pinnedRest")) () (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EVar "result")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "ordinary")) (EVar "pinnedRest")))) (arm (PCons PWild (PVar "pinnedRest")) () (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EApp (EVar "noSelectedResult") (EVar "engine"))) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "ordinary")) (EVar "pinnedRest")))) (arm (PList) () (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EApp (EVar "noSelectedResult") (EVar "engine"))) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "ordinary")) (EListLit))))) (EMatch (EVar "ordinary") (arm (PList) () (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EApp (EVar "noSelectedResult") (EVar "engine"))) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EListLit)) (EVar "pinned")))) (arm (PCons (PVar "result") (PVar "ordinaryRest")) () (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EVar "result")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "ordinaryRest")) (EVar "pinned"))))))))) (EApp (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "ordinary0")) (EVar "pinned0"))))
(DTypeSig false "noSelectedResult" (TyFun (TyCon "String") (TyCon "ExResult")))
(DFunDef false "noSelectedResult" ((PVar "engine")) (EApp (EVar "Errored") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "engine"))) (ELit (LString " test runner returned no selected result")))))
(DTypeSig false "workerTestRows" (TyFun (TyCon "EvalWorkerRows") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))
(DFunDef false "workerTestRows" ((PCon "EvalWorkerRows" PWild (PVar "tests"))) (EVar "tests"))
(DTypeSig true "testRowsForPins" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "String") (TyCon "Int") (TyCon "ExResult"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))
(DFunDef false "testRowsForPins" ((PList)) (EListLit))
(DFunDef false "testRowsForPins" ((PCons (PTuple (PVar "engine") (PVar "name") (PVar "line") (PVar "result")) (PVar "rest"))) (EBinOp "::" (ETuple (EApp (EVar "engineName") (EVar "engine")) (EVar "name") (EVar "line") (EVar "result")) (EApp (EVar "testRowsForPins") (EVar "rest"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "Expr" false))))
(DUse false (UseGroup ("tools" "target_parse") ((mem "TestTarget" false) (mem "targetDesugared" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "ExResult" true) (mem "Engine" false) (mem "engineName" false))))
(DUse false (UseGroup ("tools" "native_test_decls") ((mem "runNativeTests" false))))
(DUse false (UseGroup ("tools" "native_probe") ((mem "NativeArmResults" true) (mem "armResultsFor" false))))
(DUse false (UseGroup ("tools" "probe_backend") ((mem "ProbeBackend" false) (mem "probeBackendOf" false))))
(DUse false (UseGroup ("tools" "eval_props") ((mem "EvalWorkerRows" true))))
(DUse false (UseGroup ("tools" "test_pins") ((mem "TargetPins" false) (mem "PinKind" true) (mem "TestExpectedFailure" true) (mem "TestPin" false) (mem "targetPin" false))))
(DUse false (UseGroup ("tools" "test_runner") ((mem "collectTests" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "TestOptions" false))))
(DUse false (UseGroup ("tools" "test_selection") ((mem "filterTestsByName" false) (mem "nativeRawTests" false) (mem "runsTests" false))))
(DUse false (UseGroup ("tools" "test_trees") ((mem "EngineRows" false) (mem "elaboratedRootProps" false))))
(DTypeSig true "rootTestsOf" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr")))))))
(DFunDef false "rootTestsOf" ((PVar "filterOpt") (PVar "target") (PVar "modsM")) (EApp (EApp (EVar "filterTestsByName") (EVar "filterOpt")) (EApp (EApp (EVar "attachRawLines") (EApp (EVar "testLineTests") (EFieldAccess (EVar "target") "source"))) (EApp (EVar "collectTests") (EApp (EApp (EVar "elaboratedRootProps") (EVar "modsM")) (EFieldAccess (EVar "target") "decls"))))))
(DTypeSig false "testLineTests" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr")))))
(DFunDef false "testLineTests" ((PVar "tsrc")) (EApp (EVar "collectTests") (EApp (EVar "targetDesugared") (EVar "tsrc"))))
(DTypeSig false "attachRawLines" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))))))
(DFunDef false "attachRawLines" (PWild (PList)) (EListLit))
(DFunDef false "attachRawLines" ((PList) (PCons (PTuple (PVar "name") PWild (PVar "body")) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "name") (ELit (LInt 0)) (EVar "body")) (EApp (EApp (EVar "attachRawLines") (EListLit)) (EVar "rest"))))
(DFunDef false "attachRawLines" ((PCons (PTuple PWild (PVar "l") PWild) (PVar "rawRest")) (PCons (PTuple (PVar "name") PWild (PVar "body")) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "name") (EVar "l") (EVar "body")) (EApp (EApp (EVar "attachRawLines") (EVar "rawRest")) (EVar "rest"))))
(DTypeSig true "uncapableExternsMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "uncapableExternsMsg" ((PVar "target") (PVar "names")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": `test \"…\"` declarations reach "))) (EApp (EVar "$core.display") (EApp (EVar "externWord") (EVar "names")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "joinCommas") (EVar "names")))) (ELit (LString ", which `medaka test` does not provide under the interpreter, so no test was run; run them natively with `medaka test --native "))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "`"))))
(DTypeSig true "uncapableExampleMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "uncapableExampleMsg" ((PVar "target") (PVar "label") (PVar "names")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not evaluate: ")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ": it reaches "))) (EApp (EVar "$core.display") (EApp (EVar "externWord") (EVar "names")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "joinCommas") (EVar "names")))) (ELit (LString ", which `medaka test` does not provide under the interpreter; run it natively with `medaka test --native "))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "`"))))
(DTypeSig false "externWord" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "externWord" ((PList PWild)) (ELit (LString "the extern")))
(DFunDef false "externWord" (PWild) (ELit (LString "the externs")))
(DTypeSig false "joinCommas" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinCommas" ((PList)) (ELit (LString "")))
(DFunDef false "joinCommas" ((PList (PVar "n"))) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "joinCommas" ((PCons (PVar "n") (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`, "))) (EApp (EVar "joinCommas") (EVar "rest"))))
(DTypeSig true "testDeclsReportPinned" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "EngineRows") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))))))
(DFunDef false "testDeclsReportPinned" ((PVar "options") (PVar "target") (PVar "pins") (PVar "rows")) (ELetGroup ((lgb "rowsOf" (clause ((PVar "engine")) (EApp (EApp (EMethodRef "map") (EApp (EVar "tagWithEngine") (EVar "engine"))) (EApp (EApp (EApp (EApp (EApp (EVar "testDeclsReportOn") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine")) (EVar "rows")))))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "runsTests") (EVar "options")) (EVar "target"))) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EDictApp "flatMap") (EVar "rowsOf")) (EFieldAccess (EVar "options") "engines")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "tagWithEngine" (TyFun (TyCon "Engine") (TyFun (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult")) (TyTuple (TyCon "Engine") (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))
(DFunDef false "tagWithEngine" ((PVar "e") (PTuple (PVar "name") (PVar "line") (PVar "result"))) (ETuple (EVar "e") (EVar "name") (EVar "line") (EVar "result")))
(DTypeSig false "testDeclsReportOn" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "Engine") (TyFun (TyCon "EngineRows") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult"))))))))))
(DFunDef false "testDeclsReportOn" ((PVar "options") (PVar "target") (PVar "pins") (PVar "engine") (PVar "rows")) (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "None") () (EApp (EVar "workerTestRows") (EFieldAccess (EVar "rows") "worker"))) (arm (PCon "Some" (PVar "backend")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "compiledTestsReport") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine")) (EVar "backend")) (EFieldAccess (EVar "rows") "merged")))))
(DTypeSig false "compiledTestsReport" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "Engine") (TyFun (TyCon "ProbeBackend") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))))))))
(DFunDef false "compiledTestsReport" ((PVar "options") (PVar "target") (PVar "pins") (PVar "engine") (PVar "backend") (PVar "merged")) (EBlock (DoLet false false (PVar "tests") (EApp (EApp (EVar "filterTestsByName") (EFieldAccess (EVar "options") "filter")) (EApp (EVar "nativeRawTests") (EFieldAccess (EVar "target") "source")))) (DoLet false false (PVar "engineText") (EApp (EVar "engineName") (EVar "engine"))) (DoExpr (EMatch (EApp (EApp (EVar "armResultsFor") (EVar "engine")) (EVar "merged")) (arm (PCon "Some" (PCon "NativeArmResults" PWild PWild PWild (PVar "ordinary") (PVar "pinned"))) () (EApp (EApp (EApp (EApp (EApp (EVar "nativeTestsWithPinnedErrors") (EVar "engineText")) (EVar "pins")) (EVar "tests")) (EVar "ordinary")) (EVar "pinned"))) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "ordinary") (PVar "pinned")) (EApp (EApp (EApp (EVar "nativeTestArms") (EVar "engine")) (EVar "pins")) (EVar "tests"))) (DoLet false false (PVar "ordinaryResults") (EApp (EApp (EApp (EApp (EVar "runNativeTests") (EVar "backend")) (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "target") "source")) (EVar "ordinary"))) (DoLet false false (PVar "pinnedResults") (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EVar "runNativeTests") (EVar "backend")) (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "target") "source")) (EListLit (EVar "t"))))) (EVar "pinned"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "nativeTestsWithPinnedErrors") (EVar "engineText")) (EVar "pins")) (EVar "tests")) (EVar "ordinaryResults")) (EVar "pinnedResults")))))))))
(DTypeSig false "notExpectedNativeError" (TyFun (TyCon "String") (TyFun (TyCon "TargetPins") (TyFun (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr")) (TyCon "Bool")))))
(DFunDef false "notExpectedNativeError" ((PVar "engine") (PVar "pins") (PTuple (PVar "name") PWild PWild)) (EApp (EVar "not") (EApp (EApp (EApp (EVar "isExpectedNativeError") (EVar "engine")) (EVar "pins")) (EVar "name"))))
(DTypeSig false "isExpectedNativeError" (TyFun (TyCon "String") (TyFun (TyCon "TargetPins") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "isExpectedNativeError" ((PVar "engine") (PVar "pins") (PVar "name")) (EMatch (EApp (EApp (EApp (EApp (EVar "targetPin") (EVar "pins")) (EVar "TestPin")) (EVar "name")) (EVar "engine")) (arm (PCon "Some" (PVar "pin")) () (EMatch (EFieldAccess (EVar "pin") "pinExpected") (arm (PCon "Some" (PCon "ExpectError" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "nativeTestArmsOf" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "Engine") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))))))))))
(DFunDef false "nativeTestArmsOf" ((PVar "options") (PVar "target") (PVar "pins") (PVar "engine")) (EIf (EApp (EApp (EVar "runsTests") (EVar "options")) (EVar "target")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "nativeTestArms") (EVar "engine")) (EVar "pins")) (EApp (EApp (EVar "filterTestsByName") (EFieldAccess (EVar "options") "filter")) (EApp (EVar "nativeRawTests") (EFieldAccess (EVar "target") "source"))))) (EVar "None")))
(DTypeSig false "nativeTestArms" (TyFun (TyCon "Engine") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))))))))
(DFunDef false "nativeTestArms" ((PVar "engine") (PVar "pins") (PVar "tests")) (ETuple (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "notExpectedNativeError") (EApp (EVar "engineName") (EVar "engine"))) (EVar "pins"))) (EVar "tests")) (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "name") PWild PWild)) (EApp (EApp (EApp (EVar "isExpectedNativeError") (EApp (EVar "engineName") (EVar "engine"))) (EVar "pins")) (EVar "name")))) (EVar "tests"))))
(DTypeSig false "nativeTestsWithPinnedErrors" (TyFun (TyCon "String") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyFun (TyApp (TyCon "List") (TyCon "ExResult")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "ExResult"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))))))
(DFunDef false "nativeTestsWithPinnedErrors" ((PVar "engine") (PVar "pins") (PVar "xs0") (PVar "ordinary0") (PVar "pinned0")) (ELetGroup ((lgb "go" (clause ((PList) PWild PWild) (EListLit)) (clause ((PCons (PTuple (PVar "name") (PVar "line") PWild) (PVar "rest")) (PVar "ordinary") (PVar "pinned")) (EIf (EApp (EApp (EApp (EVar "isExpectedNativeError") (EVar "engine")) (EVar "pins")) (EVar "name")) (EMatch (EVar "pinned") (arm (PCons (PList (PVar "result")) (PVar "pinnedRest")) () (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EVar "result")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "ordinary")) (EVar "pinnedRest")))) (arm (PCons PWild (PVar "pinnedRest")) () (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EApp (EVar "noSelectedResult") (EVar "engine"))) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "ordinary")) (EVar "pinnedRest")))) (arm (PList) () (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EApp (EVar "noSelectedResult") (EVar "engine"))) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "ordinary")) (EListLit))))) (EMatch (EVar "ordinary") (arm (PList) () (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EApp (EVar "noSelectedResult") (EVar "engine"))) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EListLit)) (EVar "pinned")))) (arm (PCons (PVar "result") (PVar "ordinaryRest")) () (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EVar "result")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "ordinaryRest")) (EVar "pinned"))))))))) (EApp (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "ordinary0")) (EVar "pinned0"))))
(DTypeSig false "noSelectedResult" (TyFun (TyCon "String") (TyCon "ExResult")))
(DFunDef false "noSelectedResult" ((PVar "engine")) (EApp (EVar "Errored") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "engine"))) (ELit (LString " test runner returned no selected result")))))
(DTypeSig false "workerTestRows" (TyFun (TyCon "EvalWorkerRows") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))
(DFunDef false "workerTestRows" ((PCon "EvalWorkerRows" PWild (PVar "tests"))) (EVar "tests"))
(DTypeSig true "testRowsForPins" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "String") (TyCon "Int") (TyCon "ExResult"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))
(DFunDef false "testRowsForPins" ((PList)) (EListLit))
(DFunDef false "testRowsForPins" ((PCons (PTuple (PVar "engine") (PVar "name") (PVar "line") (PVar "result")) (PVar "rest"))) (EBinOp "::" (ETuple (EApp (EVar "engineName") (EVar "engine")) (EVar "name") (EVar "line") (EVar "result")) (EApp (EVar "testRowsForPins") (EVar "rest"))))
