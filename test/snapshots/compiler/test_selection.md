# META
source_lines=174
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/test_selection.mdk — which doctests, properties and
-- `test "…"` declarations of a target one run selects: the `--filter` match, the
-- phases asked for, and each property's seed and case count under the target's
-- known-red pins.

import frontend.ast.{Decl(..), Expr}
import tools.target_parse.{TestTarget, targetExamples, targetNotRun, targetRaw}
import tools.doctest.{Example, Engine, NotRun(..), engineName, exampleInput}
import tools.prop_runner.{
  hasProps, PropRequest(..), filterProps, filterPropsByName, propSeedValue
}
import tools.test_pins.{
  TargetPins(..), PinKind(..), TestPin, buildPinIndex, targetPin,
  validatePinNames
}
import tools.test_pins_io.{loadPinContext}
import tools.test_runner.{collectTests, hasTests}
import support.util.{filterList, listLen}
import tools.test_options.{PhaseScope(..), TestOptions}

-- `medaka test --filter <substring>`: does `needle` occur anywhere in
-- `haystack`? Same tiny definition as `prop_runner.mdk`'s copy, kept local to
-- each module rather than added to support/util.mdk.
export
substringMatch : String -> String -> Bool
substringMatch needle haystack = isSome (stringIndexOf needle haystack)

-- `--filter <sub>` that matches nothing in any of the three phases (doctests,
-- props, `test "…"`) would otherwise report `0/0 passed` and exit 0, so a filter
-- typo would look like a clean run.  A module that declares no doctest, prop or
-- test at all stays a vacuous pass: this
-- answers True only when a filter was given and matched nothing anywhere.  A
-- line the filter selects that reads as an example and is not run is a match:
-- the run names it and fails.
export
filterMatchedNothing : Option String -> TestTarget -> Bool
filterMatchedNothing None _ = False
filterMatchedNothing filterOpt target =
  selectedCounts filterOpt target == (0, 0, 0)
    && listLen (notRunLines filterOpt target) == 0

-- How many doctests, properties and `test "…"` declarations a run selects.
export
selectedCounts : Option String -> TestTarget -> (Int, Int, Int)
selectedCounts filterOpt target = (
  listLen (filterExamplesByName filterOpt (targetExamples target.source)),
  listLen (filterPropsByName filterOpt (filterProps target.decls)),
  listLen (filterTestsByName filterOpt (nativeRawTests target.source)),
)

export
filterMatchedNothingText : String -> String
filterMatchedNothingText target =
  "medaka test: \{target}: --filter matched no doctests, props, or `test \"…\"` decls"

export
filterMatchedNothingNotice : String -> <IO> Unit
filterMatchedNothingNotice target = ePutStrLn (filterMatchedNothingText target)

-- `medaka test --filter <substring>` (#2295) keeps only examples whose input
-- expression contains the substring — doctests have no separate "name", the
-- input line IS the identity a reader would filter by.
export
filterExamplesByName : Option String -> List Example -> List Example
filterExamplesByName None examples = examples
filterExamplesByName (Some sub) examples =
  filterList (ex => substringMatch sub (exampleInput ex)) examples

-- The lines of [target] that look like an example and are not run, those `--filter`
-- would select.
export
notRunLines : Option String -> TestTarget -> List NotRun
notRunLines None target = targetNotRun target.source
notRunLines (Some sub) target =
  filterList
    ((NotRun _ text) => substringMatch sub text)
    (targetNotRun target.source)

-- The probe compiles the file's SOURCE, so it needs the RAW (parsed, not
-- desugared, not elaborated) bodies: those are what `printer.declToString` can
-- render back as ordinary bindings for the probe program.  The interpreter arm
-- needs the opposite — the elaborated bodies, whose `expectEqual` call sites
-- already carry their dictionary argument.  Both lists come from the same
-- source through the same `--filter`, so index `i` names the same test in each.
export
nativeRawTests : String -> List (String, Int, Expr)
nativeRawTests tsrc = collectTests (targetRaw tsrc)

-- `medaka test --filter <substring>` (#2295): keep only `test "…"` decls whose
-- name contains the substring.
export
filterTestsByName : Option String ->
  List (String, Int, Expr) ->
  List (String, Int, Expr)
filterTestsByName None tests = tests
filterTestsByName (Some sub) tests =
  filterList ((name, _, _) => substringMatch sub name) tests

-- Whether this run evaluates the target's `test "…"` decls.
export
runsTests : TestOptions -> TestTarget -> Bool
runsTests options target =
  options.phases == PropsAndTests && hasTests target.decls

-- Whether anything runs after the doctests.
export
runsLaterPhases : TestOptions -> TestTarget -> Bool
runsLaterPhases options target =
  hasProps target.decls || runsTests options target

-- The known-red ledger as it applies to [target].  Its rows' names are checked
-- against the target's declarations before any `--filter` applies, so a stale or
-- ambiguous pin cannot disappear behind one.
export
loadTargetPins : TestTarget -> <IO> Result String TargetPins
loadTargetPins target = do
  context <- loadPinContext target.path
  _ <- validatePinNames
    context.contextPins
    context.contextFile
    (propNamesOf target.decls)
    (testNamesOf target.decls)
  index <- buildPinIndex context.contextPins
  Ok TargetPins {
    file = context.contextFile,
    index = index,
    rootSpellings = context.contextSpellings,
  }

propNamesOf : List Decl -> List String
propNamesOf [] = []
propNamesOf ((DProp _ name _ _ _) :: rest) = name :: propNamesOf rest
propNamesOf (_ :: rest) = propNamesOf rest

testNamesOf : List Decl -> List String
testNamesOf [] = []
testNamesOf ((DTest _ name _ _) :: rest) = name :: testNamesOf rest
testNamesOf (_ :: rest) = testNamesOf rest

export
propRequestsFor : TestOptions ->
  TestTarget ->
  TargetPins ->
  Engine ->
  List PropRequest
propRequestsFor options target pins engine =
  propRequestsForGo
    pins
    (engineName engine)
    (propSeedValue ())
    options.cases
    (filterPropsByName options.filter (filterProps target.decls))

propRequestsForGo : TargetPins ->
  String ->
  Int ->
  Int ->
  List Decl ->
  List PropRequest
propRequestsForGo pins engine seed cases xs0 = go xs0
  where
    go [] = []
    go ((DProp _ name _ _ _) :: rest) =
      let request = match targetPin pins PropPin name engine
        Some pin => PropRequest name (pinSeedOr seed pin) (pinCasesOr cases pin)
        None => PropRequest name seed cases
      request :: go rest
    go (_ :: rest) = go rest

pinSeedOr : Int -> TestPin -> Int
pinSeedOr fallback pin = optionOr fallback pin.pinSeed

pinCasesOr : Int -> TestPin -> Int
pinCasesOr fallback pin = optionOr fallback pin.pinCases
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" false))))
(DUse false (UseGroup ("tools" "target_parse") ((mem "TestTarget" false) (mem "targetExamples" false) (mem "targetNotRun" false) (mem "targetRaw" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Example" false) (mem "Engine" false) (mem "NotRun" true) (mem "engineName" false) (mem "exampleInput" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "hasProps" false) (mem "PropRequest" true) (mem "filterProps" false) (mem "filterPropsByName" false) (mem "propSeedValue" false))))
(DUse false (UseGroup ("tools" "test_pins") ((mem "TargetPins" true) (mem "PinKind" true) (mem "TestPin" false) (mem "buildPinIndex" false) (mem "targetPin" false) (mem "validatePinNames" false))))
(DUse false (UseGroup ("tools" "test_pins_io") ((mem "loadPinContext" false))))
(DUse false (UseGroup ("tools" "test_runner") ((mem "collectTests" false) (mem "hasTests" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "listLen" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "PhaseScope" true) (mem "TestOptions" false))))
(DTypeSig true "substringMatch" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "substringMatch" ((PVar "needle") (PVar "haystack")) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (EVar "needle")) (EVar "haystack"))))
(DTypeSig true "filterMatchedNothing" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "TestTarget") (TyCon "Bool"))))
(DFunDef false "filterMatchedNothing" ((PCon "None") PWild) (EVar "False"))
(DFunDef false "filterMatchedNothing" ((PVar "filterOpt") (PVar "target")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "selectedCounts") (EVar "filterOpt")) (EVar "target")) (ETuple (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)))) (EBinOp "==" (EApp (EVar "listLen") (EApp (EApp (EVar "notRunLines") (EVar "filterOpt")) (EVar "target"))) (ELit (LInt 0)))))
(DTypeSig true "selectedCounts" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "TestTarget") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")))))
(DFunDef false "selectedCounts" ((PVar "filterOpt") (PVar "target")) (ETuple (EApp (EVar "listLen") (EApp (EApp (EVar "filterExamplesByName") (EVar "filterOpt")) (EApp (EVar "targetExamples") (EFieldAccess (EVar "target") "source")))) (EApp (EVar "listLen") (EApp (EApp (EVar "filterPropsByName") (EVar "filterOpt")) (EApp (EVar "filterProps") (EFieldAccess (EVar "target") "decls")))) (EApp (EVar "listLen") (EApp (EApp (EVar "filterTestsByName") (EVar "filterOpt")) (EApp (EVar "nativeRawTests") (EFieldAccess (EVar "target") "source"))))))
(DTypeSig true "filterMatchedNothingText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "filterMatchedNothingText" ((PVar "target")) (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": --filter matched no doctests, props, or `test \"…\"` decls"))))
(DTypeSig true "filterMatchedNothingNotice" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "filterMatchedNothingNotice" ((PVar "target")) (EApp (EVar "ePutStrLn") (EApp (EVar "filterMatchedNothingText") (EVar "target"))))
(DTypeSig true "filterExamplesByName" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyApp (TyCon "List") (TyCon "Example")))))
(DFunDef false "filterExamplesByName" ((PCon "None") (PVar "examples")) (EVar "examples"))
(DFunDef false "filterExamplesByName" ((PCon "Some" (PVar "sub")) (PVar "examples")) (EApp (EApp (EVar "filterList") (ELam ((PVar "ex")) (EApp (EApp (EVar "substringMatch") (EVar "sub")) (EApp (EVar "exampleInput") (EVar "ex"))))) (EVar "examples")))
(DTypeSig true "notRunLines" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "TestTarget") (TyApp (TyCon "List") (TyCon "NotRun")))))
(DFunDef false "notRunLines" ((PCon "None") (PVar "target")) (EApp (EVar "targetNotRun") (EFieldAccess (EVar "target") "source")))
(DFunDef false "notRunLines" ((PCon "Some" (PVar "sub")) (PVar "target")) (EApp (EApp (EVar "filterList") (ELam ((PCon "NotRun" PWild (PVar "text"))) (EApp (EApp (EVar "substringMatch") (EVar "sub")) (EVar "text")))) (EApp (EVar "targetNotRun") (EFieldAccess (EVar "target") "source"))))
(DTypeSig true "nativeRawTests" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr")))))
(DFunDef false "nativeRawTests" ((PVar "tsrc")) (EApp (EVar "collectTests") (EApp (EVar "targetRaw") (EVar "tsrc"))))
(DTypeSig true "filterTestsByName" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))))))
(DFunDef false "filterTestsByName" ((PCon "None") (PVar "tests")) (EVar "tests"))
(DFunDef false "filterTestsByName" ((PCon "Some" (PVar "sub")) (PVar "tests")) (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "name") PWild PWild)) (EApp (EApp (EVar "substringMatch") (EVar "sub")) (EVar "name")))) (EVar "tests")))
(DTypeSig true "runsTests" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyCon "Bool"))))
(DFunDef false "runsTests" ((PVar "options") (PVar "target")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "options") "phases") (EVar "PropsAndTests")) (EApp (EVar "hasTests") (EFieldAccess (EVar "target") "decls"))))
(DTypeSig true "runsLaterPhases" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyCon "Bool"))))
(DFunDef false "runsLaterPhases" ((PVar "options") (PVar "target")) (EBinOp "||" (EApp (EVar "hasProps") (EFieldAccess (EVar "target") "decls")) (EApp (EApp (EVar "runsTests") (EVar "options")) (EVar "target"))))
(DTypeSig true "loadTargetPins" (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "TargetPins")))))
(DFunDef false "loadTargetPins" ((PVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "loadPinContext") (EFieldAccess (EVar "target") "path"))) (ELam ((PVar "context")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "validatePinNames") (EFieldAccess (EVar "context") "contextPins")) (EFieldAccess (EVar "context") "contextFile")) (EApp (EVar "propNamesOf") (EFieldAccess (EVar "target") "decls"))) (EApp (EVar "testNamesOf") (EFieldAccess (EVar "target") "decls")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "buildPinIndex") (EFieldAccess (EVar "context") "contextPins"))) (ELam ((PVar "index")) (EApp (EVar "Ok") (ERecordCreate "TargetPins" ((fa "file" (EFieldAccess (EVar "context") "contextFile")) (fa "index" (EVar "index")) (fa "rootSpellings" (EFieldAccess (EVar "context") "contextSpellings"))))))))))))
(DTypeSig false "propNamesOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "propNamesOf" ((PList)) (EListLit))
(DFunDef false "propNamesOf" ((PCons (PCon "DProp" PWild (PVar "name") PWild PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "name") (EApp (EVar "propNamesOf") (EVar "rest"))))
(DFunDef false "propNamesOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "propNamesOf") (EVar "rest")))
(DTypeSig false "testNamesOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "testNamesOf" ((PList)) (EListLit))
(DFunDef false "testNamesOf" ((PCons (PCon "DTest" PWild (PVar "name") PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "name") (EApp (EVar "testNamesOf") (EVar "rest"))))
(DFunDef false "testNamesOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "testNamesOf") (EVar "rest")))
(DTypeSig true "propRequestsFor" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "Engine") (TyApp (TyCon "List") (TyCon "PropRequest")))))))
(DFunDef false "propRequestsFor" ((PVar "options") (PVar "target") (PVar "pins") (PVar "engine")) (EApp (EApp (EApp (EApp (EApp (EVar "propRequestsForGo") (EVar "pins")) (EApp (EVar "engineName") (EVar "engine"))) (EApp (EVar "propSeedValue") (ELit LUnit))) (EFieldAccess (EVar "options") "cases")) (EApp (EApp (EVar "filterPropsByName") (EFieldAccess (EVar "options") "filter")) (EApp (EVar "filterProps") (EFieldAccess (EVar "target") "decls")))))
(DTypeSig false "propRequestsForGo" (TyFun (TyCon "TargetPins") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "PropRequest"))))))))
(DFunDef false "propRequestsForGo" ((PVar "pins") (PVar "engine") (PVar "seed") (PVar "cases") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "DProp" PWild (PVar "name") PWild PWild PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "request") (EMatch (EApp (EApp (EApp (EApp (EVar "targetPin") (EVar "pins")) (EVar "PropPin")) (EVar "name")) (EVar "engine")) (arm (PCon "Some" (PVar "pin")) () (EApp (EApp (EApp (EVar "PropRequest") (EVar "name")) (EApp (EApp (EVar "pinSeedOr") (EVar "seed")) (EVar "pin"))) (EApp (EApp (EVar "pinCasesOr") (EVar "cases")) (EVar "pin")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "PropRequest") (EVar "name")) (EVar "seed")) (EVar "cases"))))) (DoExpr (EBinOp "::" (EVar "request") (EApp (EVar "go") (EVar "rest")))))) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "pinSeedOr" (TyFun (TyCon "Int") (TyFun (TyCon "TestPin") (TyCon "Int"))))
(DFunDef false "pinSeedOr" ((PVar "fallback") (PVar "pin")) (EApp (EApp (EVar "optionOr") (EVar "fallback")) (EFieldAccess (EVar "pin") "pinSeed")))
(DTypeSig false "pinCasesOr" (TyFun (TyCon "Int") (TyFun (TyCon "TestPin") (TyCon "Int"))))
(DFunDef false "pinCasesOr" ((PVar "fallback") (PVar "pin")) (EApp (EApp (EVar "optionOr") (EVar "fallback")) (EFieldAccess (EVar "pin") "pinCases")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" false))))
(DUse false (UseGroup ("tools" "target_parse") ((mem "TestTarget" false) (mem "targetExamples" false) (mem "targetNotRun" false) (mem "targetRaw" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Example" false) (mem "Engine" false) (mem "NotRun" true) (mem "engineName" false) (mem "exampleInput" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "hasProps" false) (mem "PropRequest" true) (mem "filterProps" false) (mem "filterPropsByName" false) (mem "propSeedValue" false))))
(DUse false (UseGroup ("tools" "test_pins") ((mem "TargetPins" true) (mem "PinKind" true) (mem "TestPin" false) (mem "buildPinIndex" false) (mem "targetPin" false) (mem "validatePinNames" false))))
(DUse false (UseGroup ("tools" "test_pins_io") ((mem "loadPinContext" false))))
(DUse false (UseGroup ("tools" "test_runner") ((mem "collectTests" false) (mem "hasTests" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "listLen" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "PhaseScope" true) (mem "TestOptions" false))))
(DTypeSig true "substringMatch" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "substringMatch" ((PVar "needle") (PVar "haystack")) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (EVar "needle")) (EVar "haystack"))))
(DTypeSig true "filterMatchedNothing" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "TestTarget") (TyCon "Bool"))))
(DFunDef false "filterMatchedNothing" ((PCon "None") PWild) (EVar "False"))
(DFunDef false "filterMatchedNothing" ((PVar "filterOpt") (PVar "target")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "selectedCounts") (EVar "filterOpt")) (EVar "target")) (ETuple (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)))) (EBinOp "==" (EApp (EVar "listLen") (EApp (EApp (EVar "notRunLines") (EVar "filterOpt")) (EVar "target"))) (ELit (LInt 0)))))
(DTypeSig true "selectedCounts" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "TestTarget") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")))))
(DFunDef false "selectedCounts" ((PVar "filterOpt") (PVar "target")) (ETuple (EApp (EVar "listLen") (EApp (EApp (EVar "filterExamplesByName") (EVar "filterOpt")) (EApp (EVar "targetExamples") (EFieldAccess (EVar "target") "source")))) (EApp (EVar "listLen") (EApp (EApp (EVar "filterPropsByName") (EVar "filterOpt")) (EApp (EVar "filterProps") (EFieldAccess (EVar "target") "decls")))) (EApp (EVar "listLen") (EApp (EApp (EVar "filterTestsByName") (EVar "filterOpt")) (EApp (EVar "nativeRawTests") (EFieldAccess (EVar "target") "source"))))))
(DTypeSig true "filterMatchedNothingText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "filterMatchedNothingText" ((PVar "target")) (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": --filter matched no doctests, props, or `test \"…\"` decls"))))
(DTypeSig true "filterMatchedNothingNotice" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "filterMatchedNothingNotice" ((PVar "target")) (EApp (EVar "ePutStrLn") (EApp (EVar "filterMatchedNothingText") (EVar "target"))))
(DTypeSig true "filterExamplesByName" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyApp (TyCon "List") (TyCon "Example")))))
(DFunDef false "filterExamplesByName" ((PCon "None") (PVar "examples")) (EVar "examples"))
(DFunDef false "filterExamplesByName" ((PCon "Some" (PVar "sub")) (PVar "examples")) (EApp (EApp (EVar "filterList") (ELam ((PVar "ex")) (EApp (EApp (EVar "substringMatch") (EMethodRef "sub")) (EApp (EVar "exampleInput") (EVar "ex"))))) (EVar "examples")))
(DTypeSig true "notRunLines" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "TestTarget") (TyApp (TyCon "List") (TyCon "NotRun")))))
(DFunDef false "notRunLines" ((PCon "None") (PVar "target")) (EApp (EVar "targetNotRun") (EFieldAccess (EVar "target") "source")))
(DFunDef false "notRunLines" ((PCon "Some" (PVar "sub")) (PVar "target")) (EApp (EApp (EVar "filterList") (ELam ((PCon "NotRun" PWild (PVar "text"))) (EApp (EApp (EVar "substringMatch") (EMethodRef "sub")) (EVar "text")))) (EApp (EVar "targetNotRun") (EFieldAccess (EVar "target") "source"))))
(DTypeSig true "nativeRawTests" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr")))))
(DFunDef false "nativeRawTests" ((PVar "tsrc")) (EApp (EVar "collectTests") (EApp (EVar "targetRaw") (EVar "tsrc"))))
(DTypeSig true "filterTestsByName" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))))))
(DFunDef false "filterTestsByName" ((PCon "None") (PVar "tests")) (EVar "tests"))
(DFunDef false "filterTestsByName" ((PCon "Some" (PVar "sub")) (PVar "tests")) (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "name") PWild PWild)) (EApp (EApp (EVar "substringMatch") (EMethodRef "sub")) (EVar "name")))) (EVar "tests")))
(DTypeSig true "runsTests" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyCon "Bool"))))
(DFunDef false "runsTests" ((PVar "options") (PVar "target")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "options") "phases") (EVar "PropsAndTests")) (EApp (EVar "hasTests") (EFieldAccess (EVar "target") "decls"))))
(DTypeSig true "runsLaterPhases" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyCon "Bool"))))
(DFunDef false "runsLaterPhases" ((PVar "options") (PVar "target")) (EBinOp "||" (EApp (EVar "hasProps") (EFieldAccess (EVar "target") "decls")) (EApp (EApp (EVar "runsTests") (EVar "options")) (EVar "target"))))
(DTypeSig true "loadTargetPins" (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "TargetPins")))))
(DFunDef false "loadTargetPins" ((PVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "loadPinContext") (EFieldAccess (EVar "target") "path"))) (ELam ((PVar "context")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "validatePinNames") (EFieldAccess (EVar "context") "contextPins")) (EFieldAccess (EVar "context") "contextFile")) (EApp (EVar "propNamesOf") (EFieldAccess (EVar "target") "decls"))) (EApp (EVar "testNamesOf") (EFieldAccess (EVar "target") "decls")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "buildPinIndex") (EFieldAccess (EVar "context") "contextPins"))) (ELam ((PVar "index")) (EApp (EVar "Ok") (ERecordCreate "TargetPins" ((fa "file" (EFieldAccess (EVar "context") "contextFile")) (fa "index" (EMethodRef "index")) (fa "rootSpellings" (EFieldAccess (EVar "context") "contextSpellings"))))))))))))
(DTypeSig false "propNamesOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "propNamesOf" ((PList)) (EListLit))
(DFunDef false "propNamesOf" ((PCons (PCon "DProp" PWild (PVar "name") PWild PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "name") (EApp (EVar "propNamesOf") (EVar "rest"))))
(DFunDef false "propNamesOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "propNamesOf") (EVar "rest")))
(DTypeSig false "testNamesOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "testNamesOf" ((PList)) (EListLit))
(DFunDef false "testNamesOf" ((PCons (PCon "DTest" PWild (PVar "name") PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "name") (EApp (EVar "testNamesOf") (EVar "rest"))))
(DFunDef false "testNamesOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "testNamesOf") (EVar "rest")))
(DTypeSig true "propRequestsFor" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "Engine") (TyApp (TyCon "List") (TyCon "PropRequest")))))))
(DFunDef false "propRequestsFor" ((PVar "options") (PVar "target") (PVar "pins") (PVar "engine")) (EApp (EApp (EApp (EApp (EApp (EVar "propRequestsForGo") (EVar "pins")) (EApp (EVar "engineName") (EVar "engine"))) (EApp (EVar "propSeedValue") (ELit LUnit))) (EFieldAccess (EVar "options") "cases")) (EApp (EApp (EVar "filterPropsByName") (EFieldAccess (EVar "options") "filter")) (EApp (EVar "filterProps") (EFieldAccess (EVar "target") "decls")))))
(DTypeSig false "propRequestsForGo" (TyFun (TyCon "TargetPins") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "PropRequest"))))))))
(DFunDef false "propRequestsForGo" ((PVar "pins") (PVar "engine") (PVar "seed") (PVar "cases") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "DProp" PWild (PVar "name") PWild PWild PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "request") (EMatch (EApp (EApp (EApp (EApp (EVar "targetPin") (EVar "pins")) (EVar "PropPin")) (EVar "name")) (EVar "engine")) (arm (PCon "Some" (PVar "pin")) () (EApp (EApp (EApp (EVar "PropRequest") (EVar "name")) (EApp (EApp (EVar "pinSeedOr") (EVar "seed")) (EVar "pin"))) (EApp (EApp (EVar "pinCasesOr") (EVar "cases")) (EVar "pin")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "PropRequest") (EVar "name")) (EVar "seed")) (EVar "cases"))))) (DoExpr (EBinOp "::" (EVar "request") (EApp (EVar "go") (EVar "rest")))))) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "pinSeedOr" (TyFun (TyCon "Int") (TyFun (TyCon "TestPin") (TyCon "Int"))))
(DFunDef false "pinSeedOr" ((PVar "fallback") (PVar "pin")) (EApp (EApp (EVar "optionOr") (EVar "fallback")) (EFieldAccess (EVar "pin") "pinSeed")))
(DTypeSig false "pinCasesOr" (TyFun (TyCon "Int") (TyFun (TyCon "TestPin") (TyCon "Int"))))
(DFunDef false "pinCasesOr" ((PVar "fallback") (PVar "pin")) (EApp (EApp (EVar "optionOr") (EVar "fallback")) (EFieldAccess (EVar "pin") "pinCases")))
