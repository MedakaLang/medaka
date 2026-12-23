# META
source_lines=224
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/test_doctests.mdk — the doctest phase: the engine each batch of
-- examples runs on, and the interpreter's rendering of each example's result.
--
-- Extraction, the synthesized bindings and the judging belong to
-- `tools/doctest.mdk` and are shared by every engine.

import frontend.ast.{Decl, programIsCore}
import tools.target_parse.{TestTarget}
import frontend.resolve.{ResolvedProgram}
import types.typecheck.{elaborateModules}
import types.program_facts.{factsOfElab}
import eval.eval.{
  Value(..), evalOneRootEnvFacts, evalModulesRootEnvFacts, modulePathMap,
  testCapableExterns, lookupBinding, force, applyValue, ppValue
}
import tools.doctest.{
  Example, RunResult(..), Engine, DoctestBatch, buildSynthDecls,
  buildDetailsFrom, exampleLabel, exampleLine, synthBinderName
}
import tools.native_doctest.{runNativeDoctests}
import tools.native_probe.{NativeArmResults(..), armResultsFor}
import tools.probe_backend.{ProbeBackend, probeBackendOf}
import support.ordmap.{OrdMap, omLookup}
import tools.test_decls.{uncapableExampleMsg}
import tools.test_options.{TestOptions}
import tools.test_runner.{uncapableExternsReached}
import tools.test_trees.{
  ProgramTrees, TestPrelude, exampleDiagLines, injectedExampleDiags,
  livePreludeOf, resolveSingle, singleOwnership, singleRootId, testDriveInputs
}

-- What the DOCTEST phase's interpreter arm evaluates.  The two shapes are not
-- interchangeable: the single-file arm elaborates the one `__main__` unit
-- beside the whole of core, and a core file under test (`programIsCore`) runs
-- with core folded into that unit, so cross-unit constructor mangling sees a
-- different program than the pair form's shape does.
--
-- `DtSingle` carries the INPUTS, not a tree: the single-file elaboration must
-- not happen for a module that declares no doctests, and `runChosen` is the
-- first point that knows there are examples to run.  The program is the
-- examples' resolve of the tree it elaborates, when `singleExamplesResolved`
-- handed it on.
public export data DoctestTrees =
  | DtPair (Result String ProgramTrees)
  | DtSingle TestPrelude TestTarget (Option ResolvedProgram)

-- The one call site that picks a doctest engine. `EngInterp` runs
-- `runChosen` (the interpreter); `EngNative` compiles the
-- module to a real native binary via `tools.native_doctest` and runs
-- that, and `EngWasm` builds the same probe for `wasmgc/node`.  All three judge
-- through the same `buildDetailsFrom` seam (one inside `runChosen`, the others
-- inside `runNativeDoctests` itself) — extraction, synth generation, and
-- judging are never duplicated here, only the execution engine differs.
export
runChosenOn : Engine ->
  TestTarget ->
  DoctestTrees ->
  Option NativeArmResults ->
  DoctestBatch ->
  <IO> RunResult
runChosenOn engine target trees merged batch = match probeBackendOf engine
  None => runChosen target.path trees batch
  Some backend => compiledDoctests engine backend target merged batch

-- A compiled engine's doctests: the merged probe's result when that engine
-- built it, else a doctest probe of its own.
compiledDoctests : Engine ->
  ProbeBackend ->
  TestTarget ->
  Option NativeArmResults ->
  DoctestBatch ->
  <IO> RunResult
compiledDoctests engine backend target merged batch =
  match armResultsFor engine merged
    Some (NativeArmResults _ result _ _ _) => result
    None =>
      runNativeDoctests backend target.path target.source target.decls batch

-- The interpreter arm.  `DtPair` is the one elaboration the whole invocation
-- shares; `DtSingle` elaborates HERE — this is the first point that knows the
-- module has examples worth a tree.
--
-- The prelude-only shape keeps the whole prelude (a user name shadows core only
-- for user code; core resolves against core), appends the synth decls,
-- dict-elaborates and runs core beside the module.  When the file under test IS the prelude
-- (`medaka test stdlib/core.mdk`) it already declares everything the prelude provides, so
-- prepending it would duplicate every top-level decl (two `Bounded Char` impls, etc.) and
-- corrupt return-position dispatch — hence `programIsCore`.  That case alone is flattened to
-- the shape `evalOneRootEnvFacts` consumes (`elaborateOne`'s), keeping the module's
-- diagnostics for the examples, and its root frame carries the examples' synth
-- bindings the same way the pair arm's does.
runChosen : String -> DoctestTrees -> DoctestBatch -> <IO> RunResult
runChosen _ (DtPair (Err e)) batch = buildDetailsFrom (Err e) batch
runChosen path (DtPair (Ok trees)) batch =
  -- The root's full env (locals, imports, globals); an example's synth binding
  -- is in its local cells, first in this flattened list.
  let rendered =
    let env =
      evalModulesRootEnvFacts
        trees.facts
        (testCapableExterns ())
        trees.core
        trees.modules
    let corpus =
      trees.written.runtime ++ trees.core ++ flatMap snd trees.modules
    renderExamples
      env
      (uncapableExample path (uncapableExternsReached corpus env))
      injectedExampleDiags.value
      batch
  buildDetailsFrom (Ok rendered) batch
runChosen path (DtSingle prelude target examplesProgram) batch =
  let allUser = target.decls ++ buildSynthDecls batch.bindings
  let isCore = programIsCore target.decls
  let livePrelude = livePreludeOf prelude.coreDecls target.decls
  let resolved = match examplesProgram
    Some program => program
    None =>
      resolveSingle
        prelude.runtimeDecls
        livePrelude
        (singleRootId target.roots target.path)
        allUser
  modulePathMap := [("__main__", target.path)]
  let elab =
    elaborateModules
      (testDriveInputs (singleOwnership prelude target) [] livePrelude)
      resolved
  let coreE = elab.erCore
  let modulesE = elab.erModules
  let perModule = elab.erPerModule
  let facts = factsOfElab elab
  let rendered =
    let env =
      if isCore then
        evalOneRootEnvFacts facts (testCapableExterns ()) [] (
          "__main__",
          coreE ++ flatMap snd modulesE,
        )
      else
        evalOneRootEnvFacts facts (testCapableExterns ()) coreE (
          "__main__",
          flatMap snd modulesE,
        )
    let corpus = prelude.runtimeDecls ++ coreE ++ flatMap snd modulesE
    renderExamples
      env
      (uncapableExample path (uncapableExternsReached corpus env))
      (exampleDiagLines perModule)
      batch
  buildDetailsFrom (Ok rendered) batch

-- The interpreter's adapter onto `buildDetailsFrom` (`tools/doctest.mdk`), which
-- wants one rendered actual per example, or one whole-file error, not a raw
-- interpreter env.  For each example i this looks up its synthesized unit
-- function, `synthBinderName i`, in the post-run env, applies it to `()`, and
-- renders the result.  [refused] is `uncapableExample`'s answer for example i.
renderExamples : List (String, Value e) ->
  (Int -> Example -> Option String) ->
  OrdMap String ->
  DoctestBatch ->
  <e> List (Result String String)
renderExamples env refused diags batch = go batch.bindings 0 batch.examples
  where
    go _ _ [] = []
    go [] _ (_ :: _) = []
    go (sr :: srRest) i (ex :: rest) =
      renderOneExample env refused diags sr i ex :: go srRest (i + 1) rest

-- An example whose synth result is `Err` (it did not parse, or resolve rejected
-- it) has no binding of its own, so it is never looked up.  Its verdict is that
-- error.
--
-- No binding for `synthBinderName i` means that example's synth never ran (its
-- own decl was dropped, or the file errored before reaching it) — reported the
-- same way the interpreter always has: "could not evaluate: <expr>".
--
-- An example the typechecker reported an error on ([diags], `exampleDiagLines`) is
-- that error, never forced: its binding may carry an unrouted dictionary.  Nor is
-- one [refused] names an extern for: the evaluator's failure at an unbound extern
-- is a panic, which would end the run before any example is reported.
renderOneExample : List (String, Value e) ->
  (Int -> Example -> Option String) ->
  OrdMap String ->
  Result String (List Decl) ->
  Int ->
  Example ->
  <e> Result String String
renderOneExample _ _ _ (Err synthMsg) _ _ = Err synthMsg
renderOneExample env refused diags (Ok _) i ex =
  match omLookup (intToString (exampleLine ex)) diags
    Some msg => Err "could not evaluate: \{exampleLabel ex}: \{msg}"
    None => match refused i ex
      Some msg => Err msg
      None => match lookupBinding (synthBinderName i) env
        None => Err ("could not evaluate: " ++ exampleLabel ex)
        Some v => Ok (ppValue (force (applyValue (force v) VUnit)))

-- The refusal of example [i] of [target] when its binding reaches an extern the
-- run's capabilities do not bind; [reached] is `uncapableExternsReached`.
uncapableExample : String ->
  (String -> List String) ->
  Int ->
  Example ->
  Option String
uncapableExample target reached i ex = match reached (synthBinderName i)
  [] => None
  names => Some (uncapableExampleMsg target (exampleLabel ex) names)

-- The doctest phase as data: what each requested engine made of [batch], and
-- nothing printed.  A file with no doctests yields an empty result for every
-- engine.
export
doctestReport : TestOptions ->
  TestTarget ->
  DoctestTrees ->
  Option NativeArmResults ->
  DoctestBatch ->
  <IO> List (Engine, RunResult)
doctestReport options target trees merged batch = map resultOf options.engines
  where
    resultOf engine = match batch.examples
      [] => (engine, RunResult 0 0 0 0 [])
      _ => (engine, runChosenOn engine target trees merged batch)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "programIsCore" false))))
(DUse false (UseGroup ("tools" "target_parse") ((mem "TestTarget" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResolvedProgram" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "elaborateModules" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "factsOfElab" false))))
(DUse false (UseGroup ("eval" "eval") ((mem "Value" true) (mem "evalOneRootEnvFacts" false) (mem "evalModulesRootEnvFacts" false) (mem "modulePathMap" false) (mem "testCapableExterns" false) (mem "lookupBinding" false) (mem "force" false) (mem "applyValue" false) (mem "ppValue" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Example" false) (mem "RunResult" true) (mem "Engine" false) (mem "DoctestBatch" false) (mem "buildSynthDecls" false) (mem "buildDetailsFrom" false) (mem "exampleLabel" false) (mem "exampleLine" false) (mem "synthBinderName" false))))
(DUse false (UseGroup ("tools" "native_doctest") ((mem "runNativeDoctests" false))))
(DUse false (UseGroup ("tools" "native_probe") ((mem "NativeArmResults" true) (mem "armResultsFor" false))))
(DUse false (UseGroup ("tools" "probe_backend") ((mem "ProbeBackend" false) (mem "probeBackendOf" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omLookup" false))))
(DUse false (UseGroup ("tools" "test_decls") ((mem "uncapableExampleMsg" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "TestOptions" false))))
(DUse false (UseGroup ("tools" "test_runner") ((mem "uncapableExternsReached" false))))
(DUse false (UseGroup ("tools" "test_trees") ((mem "ProgramTrees" false) (mem "TestPrelude" false) (mem "exampleDiagLines" false) (mem "injectedExampleDiags" false) (mem "livePreludeOf" false) (mem "resolveSingle" false) (mem "singleOwnership" false) (mem "singleRootId" false) (mem "testDriveInputs" false))))
(DData Public "DoctestTrees" () ((variant "DtPair" (ConPos (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")))) (variant "DtSingle" (ConPos (TyCon "TestPrelude") (TyCon "TestTarget") (TyApp (TyCon "Option") (TyCon "ResolvedProgram"))))) ())
(DTypeSig true "runChosenOn" (TyFun (TyCon "Engine") (TyFun (TyCon "TestTarget") (TyFun (TyCon "DoctestTrees") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyCon "RunResult"))))))))
(DFunDef false "runChosenOn" ((PVar "engine") (PVar "target") (PVar "trees") (PVar "merged") (PVar "batch")) (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "runChosen") (EFieldAccess (EVar "target") "path")) (EVar "trees")) (EVar "batch"))) (arm (PCon "Some" (PVar "backend")) () (EApp (EApp (EApp (EApp (EApp (EVar "compiledDoctests") (EVar "engine")) (EVar "backend")) (EVar "target")) (EVar "merged")) (EVar "batch")))))
(DTypeSig false "compiledDoctests" (TyFun (TyCon "Engine") (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyCon "RunResult"))))))))
(DFunDef false "compiledDoctests" ((PVar "engine") (PVar "backend") (PVar "target") (PVar "merged") (PVar "batch")) (EMatch (EApp (EApp (EVar "armResultsFor") (EVar "engine")) (EVar "merged")) (arm (PCon "Some" (PCon "NativeArmResults" PWild (PVar "result") PWild PWild PWild)) () (EVar "result")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "runNativeDoctests") (EVar "backend")) (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "target") "source")) (EFieldAccess (EVar "target") "decls")) (EVar "batch")))))
(DTypeSig false "runChosen" (TyFun (TyCon "String") (TyFun (TyCon "DoctestTrees") (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyCon "RunResult"))))))
(DFunDef false "runChosen" (PWild (PCon "DtPair" (PCon "Err" (PVar "e"))) (PVar "batch")) (EApp (EApp (EVar "buildDetailsFrom") (EApp (EVar "Err") (EVar "e"))) (EVar "batch")))
(DFunDef false "runChosen" ((PVar "path") (PCon "DtPair" (PCon "Ok" (PVar "trees"))) (PVar "batch")) (EBlock (DoLet false false (PVar "rendered") (EBlock (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EVar "evalModulesRootEnvFacts") (EFieldAccess (EVar "trees") "facts")) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EFieldAccess (EVar "trees") "core")) (EFieldAccess (EVar "trees") "modules"))) (DoLet false false (PVar "corpus") (EBinOp "++" (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "trees") "written") "runtime") (EFieldAccess (EVar "trees") "core")) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EFieldAccess (EVar "trees") "modules")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "renderExamples") (EVar "env")) (EApp (EApp (EVar "uncapableExample") (EVar "path")) (EApp (EApp (EVar "uncapableExternsReached") (EVar "corpus")) (EVar "env")))) (EFieldAccess (EVar "injectedExampleDiags") "value")) (EVar "batch"))))) (DoExpr (EApp (EApp (EVar "buildDetailsFrom") (EApp (EVar "Ok") (EVar "rendered"))) (EVar "batch")))))
(DFunDef false "runChosen" ((PVar "path") (PCon "DtSingle" (PVar "prelude") (PVar "target") (PVar "examplesProgram")) (PVar "batch")) (EBlock (DoLet false false (PVar "allUser") (EBinOp "++" (EFieldAccess (EVar "target") "decls") (EApp (EVar "buildSynthDecls") (EFieldAccess (EVar "batch") "bindings")))) (DoLet false false (PVar "isCore") (EApp (EVar "programIsCore") (EFieldAccess (EVar "target") "decls"))) (DoLet false false (PVar "livePrelude") (EApp (EApp (EVar "livePreludeOf") (EFieldAccess (EVar "prelude") "coreDecls")) (EFieldAccess (EVar "target") "decls"))) (DoLet false false (PVar "resolved") (EMatch (EVar "examplesProgram") (arm (PCon "Some" (PVar "program")) () (EVar "program")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "resolveSingle") (EFieldAccess (EVar "prelude") "runtimeDecls")) (EVar "livePrelude")) (EApp (EApp (EVar "singleRootId") (EFieldAccess (EVar "target") "roots")) (EFieldAccess (EVar "target") "path"))) (EVar "allUser"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "modulePathMap")) (EListLit (ETuple (ELit (LString "__main__")) (EFieldAccess (EVar "target") "path"))))) (DoLet false false (PVar "elab") (EApp (EApp (EVar "elaborateModules") (EApp (EApp (EApp (EVar "testDriveInputs") (EApp (EApp (EVar "singleOwnership") (EVar "prelude")) (EVar "target"))) (EListLit)) (EVar "livePrelude"))) (EVar "resolved"))) (DoLet false false (PVar "coreE") (EFieldAccess (EVar "elab") "erCore")) (DoLet false false (PVar "modulesE") (EFieldAccess (EVar "elab") "erModules")) (DoLet false false (PVar "perModule") (EFieldAccess (EVar "elab") "erPerModule")) (DoLet false false (PVar "facts") (EApp (EVar "factsOfElab") (EVar "elab"))) (DoLet false false (PVar "rendered") (EBlock (DoLet false false (PVar "env") (EIf (EVar "isCore") (EApp (EApp (EApp (EApp (EVar "evalOneRootEnvFacts") (EVar "facts")) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EListLit)) (ETuple (ELit (LString "__main__")) (EBinOp "++" (EVar "coreE") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "modulesE"))))) (EApp (EApp (EApp (EApp (EVar "evalOneRootEnvFacts") (EVar "facts")) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EVar "coreE")) (ETuple (ELit (LString "__main__")) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "modulesE")))))) (DoLet false false (PVar "corpus") (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "prelude") "runtimeDecls") (EVar "coreE")) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "modulesE")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "renderExamples") (EVar "env")) (EApp (EApp (EVar "uncapableExample") (EVar "path")) (EApp (EApp (EVar "uncapableExternsReached") (EVar "corpus")) (EVar "env")))) (EApp (EVar "exampleDiagLines") (EVar "perModule"))) (EVar "batch"))))) (DoExpr (EApp (EApp (EVar "buildDetailsFrom") (EApp (EVar "Ok") (EVar "rendered"))) (EVar "batch")))))
(DTypeSig false "renderExamples" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Example") (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "DoctestBatch") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))))
(DFunDef false "renderExamples" ((PVar "env") (PVar "refused") (PVar "diags") (PVar "batch")) (ELetGroup ((lgb "go" (clause (PWild PWild (PList)) (EListLit)) (clause ((PList) PWild (PCons PWild PWild)) (EListLit)) (clause ((PCons (PVar "sr") (PVar "srRest")) (PVar "i") (PCons (PVar "ex") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "renderOneExample") (EVar "env")) (EVar "refused")) (EVar "diags")) (EVar "sr")) (EVar "i")) (EVar "ex")) (EApp (EApp (EApp (EVar "go") (EVar "srRest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))) (EApp (EApp (EApp (EVar "go") (EFieldAccess (EVar "batch") "bindings")) (ELit (LInt 0))) (EFieldAccess (EVar "batch") "examples"))))
(DTypeSig false "renderOneExample" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Example") (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyCon "Int") (TyFun (TyCon "Example") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))))
(DFunDef false "renderOneExample" (PWild PWild PWild (PCon "Err" (PVar "synthMsg")) PWild PWild) (EApp (EVar "Err") (EVar "synthMsg")))
(DFunDef false "renderOneExample" ((PVar "env") (PVar "refused") (PVar "diags") (PCon "Ok" PWild) (PVar "i") (PVar "ex")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "intToString") (EApp (EVar "exampleLine") (EVar "ex")))) (EVar "diags")) (arm (PCon "Some" (PVar "msg")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not evaluate: ")) (EApp (EVar "$core.display") (EApp (EVar "exampleLabel") (EVar "ex")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "refused") (EVar "i")) (EVar "ex")) (arm (PCon "Some" (PVar "msg")) () (EApp (EVar "Err") (EVar "msg"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "lookupBinding") (EApp (EVar "synthBinderName") (EVar "i"))) (EVar "env")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (ELit (LString "could not evaluate: ")) (EApp (EVar "exampleLabel") (EVar "ex"))))) (arm (PCon "Some" (PVar "v")) () (EApp (EVar "Ok") (EApp (EVar "ppValue") (EApp (EVar "force") (EApp (EApp (EVar "applyValue") (EApp (EVar "force") (EVar "v"))) (EVar "VUnit"))))))))))))
(DTypeSig false "uncapableExample" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Int") (TyFun (TyCon "Example") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "uncapableExample" ((PVar "target") (PVar "reached") (PVar "i") (PVar "ex")) (EMatch (EApp (EVar "reached") (EApp (EVar "synthBinderName") (EVar "i"))) (arm (PList) () (EVar "None")) (arm (PVar "names") () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "uncapableExampleMsg") (EVar "target")) (EApp (EVar "exampleLabel") (EVar "ex"))) (EVar "names"))))))
(DTypeSig true "doctestReport" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "DoctestTrees") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))))))))))
(DFunDef false "doctestReport" ((PVar "options") (PVar "target") (PVar "trees") (PVar "merged") (PVar "batch")) (ELetGroup ((lgb "resultOf" (clause ((PVar "engine")) (EMatch (EFieldAccess (EVar "batch") "examples") (arm (PList) () (ETuple (EVar "engine") (EApp (EApp (EApp (EApp (EApp (EVar "RunResult") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit)))) (arm PWild () (ETuple (EVar "engine") (EApp (EApp (EApp (EApp (EApp (EVar "runChosenOn") (EVar "engine")) (EVar "target")) (EVar "trees")) (EVar "merged")) (EVar "batch")))))))) (EApp (EApp (EVar "map") (EVar "resultOf")) (EFieldAccess (EVar "options") "engines"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "programIsCore" false))))
(DUse false (UseGroup ("tools" "target_parse") ((mem "TestTarget" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResolvedProgram" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "elaborateModules" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "factsOfElab" false))))
(DUse false (UseGroup ("eval" "eval") ((mem "Value" true) (mem "evalOneRootEnvFacts" false) (mem "evalModulesRootEnvFacts" false) (mem "modulePathMap" false) (mem "testCapableExterns" false) (mem "lookupBinding" false) (mem "force" false) (mem "applyValue" false) (mem "ppValue" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Example" false) (mem "RunResult" true) (mem "Engine" false) (mem "DoctestBatch" false) (mem "buildSynthDecls" false) (mem "buildDetailsFrom" false) (mem "exampleLabel" false) (mem "exampleLine" false) (mem "synthBinderName" false))))
(DUse false (UseGroup ("tools" "native_doctest") ((mem "runNativeDoctests" false))))
(DUse false (UseGroup ("tools" "native_probe") ((mem "NativeArmResults" true) (mem "armResultsFor" false))))
(DUse false (UseGroup ("tools" "probe_backend") ((mem "ProbeBackend" false) (mem "probeBackendOf" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omLookup" false))))
(DUse false (UseGroup ("tools" "test_decls") ((mem "uncapableExampleMsg" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "TestOptions" false))))
(DUse false (UseGroup ("tools" "test_runner") ((mem "uncapableExternsReached" false))))
(DUse false (UseGroup ("tools" "test_trees") ((mem "ProgramTrees" false) (mem "TestPrelude" false) (mem "exampleDiagLines" false) (mem "injectedExampleDiags" false) (mem "livePreludeOf" false) (mem "resolveSingle" false) (mem "singleOwnership" false) (mem "singleRootId" false) (mem "testDriveInputs" false))))
(DData Public "DoctestTrees" () ((variant "DtPair" (ConPos (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")))) (variant "DtSingle" (ConPos (TyCon "TestPrelude") (TyCon "TestTarget") (TyApp (TyCon "Option") (TyCon "ResolvedProgram"))))) ())
(DTypeSig true "runChosenOn" (TyFun (TyCon "Engine") (TyFun (TyCon "TestTarget") (TyFun (TyCon "DoctestTrees") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyCon "RunResult"))))))))
(DFunDef false "runChosenOn" ((PVar "engine") (PVar "target") (PVar "trees") (PVar "merged") (PVar "batch")) (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "runChosen") (EFieldAccess (EVar "target") "path")) (EVar "trees")) (EVar "batch"))) (arm (PCon "Some" (PVar "backend")) () (EApp (EApp (EApp (EApp (EApp (EVar "compiledDoctests") (EVar "engine")) (EVar "backend")) (EVar "target")) (EVar "merged")) (EVar "batch")))))
(DTypeSig false "compiledDoctests" (TyFun (TyCon "Engine") (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyCon "RunResult"))))))))
(DFunDef false "compiledDoctests" ((PVar "engine") (PVar "backend") (PVar "target") (PVar "merged") (PVar "batch")) (EMatch (EApp (EApp (EVar "armResultsFor") (EVar "engine")) (EVar "merged")) (arm (PCon "Some" (PCon "NativeArmResults" PWild (PVar "result") PWild PWild PWild)) () (EVar "result")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "runNativeDoctests") (EVar "backend")) (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "target") "source")) (EFieldAccess (EVar "target") "decls")) (EVar "batch")))))
(DTypeSig false "runChosen" (TyFun (TyCon "String") (TyFun (TyCon "DoctestTrees") (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyCon "RunResult"))))))
(DFunDef false "runChosen" (PWild (PCon "DtPair" (PCon "Err" (PVar "e"))) (PVar "batch")) (EApp (EApp (EVar "buildDetailsFrom") (EApp (EVar "Err") (EVar "e"))) (EVar "batch")))
(DFunDef false "runChosen" ((PVar "path") (PCon "DtPair" (PCon "Ok" (PVar "trees"))) (PVar "batch")) (EBlock (DoLet false false (PVar "rendered") (EBlock (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EVar "evalModulesRootEnvFacts") (EFieldAccess (EVar "trees") "facts")) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EFieldAccess (EVar "trees") "core")) (EFieldAccess (EVar "trees") "modules"))) (DoLet false false (PVar "corpus") (EBinOp "++" (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "trees") "written") "runtime") (EFieldAccess (EVar "trees") "core")) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EFieldAccess (EVar "trees") "modules")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "renderExamples") (EVar "env")) (EApp (EApp (EVar "uncapableExample") (EVar "path")) (EApp (EApp (EVar "uncapableExternsReached") (EVar "corpus")) (EVar "env")))) (EFieldAccess (EVar "injectedExampleDiags") "value")) (EVar "batch"))))) (DoExpr (EApp (EApp (EVar "buildDetailsFrom") (EApp (EVar "Ok") (EVar "rendered"))) (EVar "batch")))))
(DFunDef false "runChosen" ((PVar "path") (PCon "DtSingle" (PVar "prelude") (PVar "target") (PVar "examplesProgram")) (PVar "batch")) (EBlock (DoLet false false (PVar "allUser") (EBinOp "++" (EFieldAccess (EVar "target") "decls") (EApp (EVar "buildSynthDecls") (EFieldAccess (EVar "batch") "bindings")))) (DoLet false false (PVar "isCore") (EApp (EVar "programIsCore") (EFieldAccess (EVar "target") "decls"))) (DoLet false false (PVar "livePrelude") (EApp (EApp (EVar "livePreludeOf") (EFieldAccess (EVar "prelude") "coreDecls")) (EFieldAccess (EVar "target") "decls"))) (DoLet false false (PVar "resolved") (EMatch (EVar "examplesProgram") (arm (PCon "Some" (PVar "program")) () (EVar "program")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "resolveSingle") (EFieldAccess (EVar "prelude") "runtimeDecls")) (EVar "livePrelude")) (EApp (EApp (EVar "singleRootId") (EFieldAccess (EVar "target") "roots")) (EFieldAccess (EVar "target") "path"))) (EVar "allUser"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "modulePathMap")) (EListLit (ETuple (ELit (LString "__main__")) (EFieldAccess (EVar "target") "path"))))) (DoLet false false (PVar "elab") (EApp (EApp (EVar "elaborateModules") (EApp (EApp (EApp (EVar "testDriveInputs") (EApp (EApp (EVar "singleOwnership") (EVar "prelude")) (EVar "target"))) (EListLit)) (EVar "livePrelude"))) (EVar "resolved"))) (DoLet false false (PVar "coreE") (EFieldAccess (EVar "elab") "erCore")) (DoLet false false (PVar "modulesE") (EFieldAccess (EVar "elab") "erModules")) (DoLet false false (PVar "perModule") (EFieldAccess (EVar "elab") "erPerModule")) (DoLet false false (PVar "facts") (EApp (EVar "factsOfElab") (EVar "elab"))) (DoLet false false (PVar "rendered") (EBlock (DoLet false false (PVar "env") (EIf (EVar "isCore") (EApp (EApp (EApp (EApp (EVar "evalOneRootEnvFacts") (EVar "facts")) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EListLit)) (ETuple (ELit (LString "__main__")) (EBinOp "++" (EVar "coreE") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "modulesE"))))) (EApp (EApp (EApp (EApp (EVar "evalOneRootEnvFacts") (EVar "facts")) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EVar "coreE")) (ETuple (ELit (LString "__main__")) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "modulesE")))))) (DoLet false false (PVar "corpus") (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "prelude") "runtimeDecls") (EVar "coreE")) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "modulesE")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "renderExamples") (EVar "env")) (EApp (EApp (EVar "uncapableExample") (EVar "path")) (EApp (EApp (EVar "uncapableExternsReached") (EVar "corpus")) (EVar "env")))) (EApp (EVar "exampleDiagLines") (EVar "perModule"))) (EVar "batch"))))) (DoExpr (EApp (EApp (EVar "buildDetailsFrom") (EApp (EVar "Ok") (EVar "rendered"))) (EVar "batch")))))
(DTypeSig false "renderExamples" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Example") (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "DoctestBatch") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))))
(DFunDef false "renderExamples" ((PVar "env") (PVar "refused") (PVar "diags") (PVar "batch")) (ELetGroup ((lgb "go" (clause (PWild PWild (PList)) (EListLit)) (clause ((PList) PWild (PCons PWild PWild)) (EListLit)) (clause ((PCons (PVar "sr") (PVar "srRest")) (PVar "i") (PCons (PVar "ex") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "renderOneExample") (EVar "env")) (EVar "refused")) (EVar "diags")) (EVar "sr")) (EVar "i")) (EVar "ex")) (EApp (EApp (EApp (EVar "go") (EVar "srRest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))) (EApp (EApp (EApp (EVar "go") (EFieldAccess (EVar "batch") "bindings")) (ELit (LInt 0))) (EFieldAccess (EVar "batch") "examples"))))
(DTypeSig false "renderOneExample" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Example") (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyCon "Int") (TyFun (TyCon "Example") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))))
(DFunDef false "renderOneExample" (PWild PWild PWild (PCon "Err" (PVar "synthMsg")) PWild PWild) (EApp (EVar "Err") (EVar "synthMsg")))
(DFunDef false "renderOneExample" ((PVar "env") (PVar "refused") (PVar "diags") (PCon "Ok" PWild) (PVar "i") (PVar "ex")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "intToString") (EApp (EVar "exampleLine") (EVar "ex")))) (EVar "diags")) (arm (PCon "Some" (PVar "msg")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not evaluate: ")) (EApp (EVar "$core.display") (EApp (EVar "exampleLabel") (EVar "ex")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "refused") (EVar "i")) (EVar "ex")) (arm (PCon "Some" (PVar "msg")) () (EApp (EVar "Err") (EVar "msg"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "lookupBinding") (EApp (EVar "synthBinderName") (EVar "i"))) (EVar "env")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (ELit (LString "could not evaluate: ")) (EApp (EVar "exampleLabel") (EVar "ex"))))) (arm (PCon "Some" (PVar "v")) () (EApp (EVar "Ok") (EApp (EVar "ppValue") (EApp (EVar "force") (EApp (EApp (EVar "applyValue") (EApp (EVar "force") (EVar "v"))) (EVar "VUnit"))))))))))))
(DTypeSig false "uncapableExample" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Int") (TyFun (TyCon "Example") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "uncapableExample" ((PVar "target") (PVar "reached") (PVar "i") (PVar "ex")) (EMatch (EApp (EVar "reached") (EApp (EVar "synthBinderName") (EVar "i"))) (arm (PList) () (EVar "None")) (arm (PVar "names") () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "uncapableExampleMsg") (EVar "target")) (EApp (EVar "exampleLabel") (EVar "ex"))) (EVar "names"))))))
(DTypeSig true "doctestReport" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "DoctestTrees") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))))))))))
(DFunDef false "doctestReport" ((PVar "options") (PVar "target") (PVar "trees") (PVar "merged") (PVar "batch")) (ELetGroup ((lgb "resultOf" (clause ((PVar "engine")) (EMatch (EFieldAccess (EVar "batch") "examples") (arm (PList) () (ETuple (EVar "engine") (EApp (EApp (EApp (EApp (EApp (EVar "RunResult") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit)))) (arm PWild () (ETuple (EVar "engine") (EApp (EApp (EApp (EApp (EApp (EVar "runChosenOn") (EVar "engine")) (EVar "target")) (EVar "trees")) (EVar "merged")) (EVar "batch")))))))) (EApp (EApp (EMethodRef "map") (EVar "resultOf")) (EFieldAccess (EVar "options") "engines"))))
