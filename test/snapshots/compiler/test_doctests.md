# META
source_lines=188
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/test_doctests.mdk — the doctest phase: the engine each batch of
-- examples runs on, and how the interpreter's child (`tools/test_worker.mdk`)
-- renders an example.
--
-- Extraction, the synthesized bindings and the judging belong to
-- `tools/doctest.mdk` and are shared by every engine.

import frontend.ast.{Decl}
import tools.target_parse.{TestTarget}
import frontend.resolve.{ResolvedProgram}
import types.typecheck.{elaborateModules}
import types.program_facts.{factsOfElab}
import eval.eval.{evalOneRootEnvFacts, evalModulesRootEnvFacts, modulePathMap}
import eval.value.{Value(..), force}
import eval.render.{ppValue}
import eval.env.{lookupBinding}
import eval.expr.{applyValue}
import eval.externs.{testCapableExterns}
import tools.doctest.{
  Example, RunResult(..), Engine, DoctestBatch, buildSynthDecls, exampleLabel,
  exampleLines, exampleNamed, synthBinderName
}
import tools.native_doctest.{runNativeDoctests}
import tools.native_probe.{NativeArmResults(..), armResultsFor}
import tools.probe_backend.{ProbeBackend, ProbeSubject(..), probeBackendOf}
import support.ordmap.{OrdMap, omLookup}
import support.util.{preludeModuleId}
import tools.test_options.{TestOptions}
import tools.test_trees.{
  ProgramTrees, TestPrelude, exampleDiagLines, injectedExampleDiags,
  livePreludeOf, resolveSingle, singleOwnership, testDriveInputs
}

-- What the DOCTEST phase's interpreter arm evaluates.  The two shapes are not
-- interchangeable: the single-file arm elaborates the one `__main__` unit
-- beside the whole of core, and the prelude under test runs
-- with core folded into that unit, so cross-unit constructor mangling sees a
-- different program than the pair form's shape does.
--
-- `DtSingle` carries the INPUTS, not a tree: `exampleEnv` elaborates them.  The
-- program is the examples' resolve of the tree it elaborates, when `singleExamplesResolved`
-- handed it on.
public export data DoctestTrees =
  | DtPair (Result String ProgramTrees)
  | DtSingle TestPrelude TestTarget (Option ResolvedProgram)

-- The one call site that picks a doctest engine.  [interpreted] runs a batch in
-- the interpreter's child process (`test_worker.interpretedDoctests`); a
-- compiled engine runs a probe of the module (`tools.native_doctest`).  All of
-- them judge through `tools/doctest.mdk`, so only the execution differs.
export
runChosenOn : Engine ->
  TestTarget ->
  (DoctestBatch -> <IO> RunResult) ->
  Option NativeArmResults ->
  DoctestBatch ->
  <IO> RunResult
runChosenOn engine target interpreted merged batch = match probeBackendOf engine
  None => interpreted batch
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
      runNativeDoctests (ProbeSubject backend target.path target.source) batch

-- What the interpreter evaluates examples in: the root environment of the
-- elaborated module, and the message of each example the typechecker refused, by
-- its line (`exampleDiagLines`).
public export data ExampleEnv = ExampleEnv {
  bindings : List (String, Value <IO>),
  refused : OrdMap String,
}

-- The environment of [trees], whose examples' synth bindings are those of
-- [batch]; an error when the graph has no trees.
--
-- The prelude-only shape keeps the whole prelude (a user name shadows core only
-- for user code; core resolves against core), appends the synth decls,
-- dict-elaborates and runs core beside the module.  When the file under test IS the prelude
-- (`medaka test stdlib/core.mdk`) it already declares everything the prelude provides, so
-- prepending it would duplicate every top-level decl (two `Bounded Char` impls, etc.) and
-- corrupt return-position dispatch — hence `isCore`.  That case alone is flattened to
-- the shape `evalOneRootEnvFacts` consumes (`elaborateOneFacts`'s), keeping the module's
-- diagnostics for the examples, and its root frame carries the examples' synth
-- bindings the same way the pair arm's does.
export
exampleEnv : DoctestTrees -> DoctestBatch -> <IO> Result String ExampleEnv
exampleEnv (DtPair (Err e)) _ = Err e
-- The root's full env (locals, imports, globals); an example's synth binding
-- is in its local cells, first in this flattened list.
exampleEnv (DtPair (Ok trees)) _ =
  let env =
    evalModulesRootEnvFacts
      trees.facts
      (testCapableExterns ())
      trees.core
      trees.modules
  Ok ExampleEnv { bindings = env, refused = injectedExampleDiags.value }
exampleEnv (DtSingle prelude target examplesProgram) batch =
  let allUser = target.decls ++ buildSynthDecls batch.bindings
  let isCore = target.moduleId == preludeModuleId
  let livePrelude = livePreludeOf prelude.coreDecls target
  let resolved = match examplesProgram
    Some program => program
    None =>
      resolveSingle prelude.runtimeDecls livePrelude target.moduleId allUser
  modulePathMap := [("__main__", target.path)]
  let elab =
    elaborateModules
      (testDriveInputs (singleOwnership prelude target) [] livePrelude)
      resolved
  let coreE = elab.erCore
  let modulesE = elab.erModules
  let perModule = elab.erPerModule
  let facts = factsOfElab elab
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
  Ok ExampleEnv { bindings = env, refused = exampleDiagLines perModule }

-- What example [i] renders as in [env]: its synthesized unit function,
-- `synthBinderName i`, applied to `()`.
--
-- An example whose synth result is `Err` (it did not parse, or resolve rejected
-- it) has no binding of its own, so it is never looked up.  Its verdict is that
-- error.
--
-- No binding for `synthBinderName i` means that example's synth never ran (its
-- own decl was dropped, or the file errored before reaching it) — reported the
-- same way the interpreter always has: "could not evaluate: <expr>".
--
-- An example the typechecker reported an error on is that error, never forced:
-- its binding may carry an unrouted dictionary.
export
renderOneExample : ExampleEnv ->
  Result String (List Decl) ->
  Int ->
  Example ->
  <IO> Result String String
renderOneExample _ (Err synthMsg) _ _ = Err synthMsg
renderOneExample env (Ok _) i ex =
  -- An error is under the line it is on, and an example of several lines has
  -- one under any of them.
  let refusals =
    filterMap
      (line => omLookup (intToString line) env.refused)
      (exampleLines ex)
  match refusals
    msg :: _ =>
      Err
        "could not evaluate: \{exampleLabel ex}: \{exampleNamed (synthBinderName i) msg}"
    [] => match lookupBinding (synthBinderName i) env.bindings
      None => Err ("could not evaluate: " ++ exampleLabel ex)
      Some v => Ok (ppValue (force (applyValue (force v) VUnit)))

-- The doctest phase as data: what each requested engine made of [batch], and
-- nothing printed.  A file with no doctests yields an empty result for every
-- engine.
export
doctestReport : TestOptions ->
  TestTarget ->
  (DoctestBatch -> <IO> RunResult) ->
  Option NativeArmResults ->
  DoctestBatch ->
  <IO> List (Engine, RunResult)
doctestReport options target interpreted merged batch = map resultOf options.engines
  where
    resultOf engine = match batch.examples
      [] => (engine, RunResult 0 0 0 0 [])
      _ => (engine, runChosenOn engine target interpreted merged batch)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("tools" "target_parse") ((mem "TestTarget" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResolvedProgram" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "elaborateModules" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "factsOfElab" false))))
(DUse false (UseGroup ("eval" "eval") ((mem "evalOneRootEnvFacts" false) (mem "evalModulesRootEnvFacts" false) (mem "modulePathMap" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true) (mem "force" false))))
(DUse false (UseGroup ("eval" "render") ((mem "ppValue" false))))
(DUse false (UseGroup ("eval" "env") ((mem "lookupBinding" false))))
(DUse false (UseGroup ("eval" "expr") ((mem "applyValue" false))))
(DUse false (UseGroup ("eval" "externs") ((mem "testCapableExterns" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Example" false) (mem "RunResult" true) (mem "Engine" false) (mem "DoctestBatch" false) (mem "buildSynthDecls" false) (mem "exampleLabel" false) (mem "exampleLines" false) (mem "exampleNamed" false) (mem "synthBinderName" false))))
(DUse false (UseGroup ("tools" "native_doctest") ((mem "runNativeDoctests" false))))
(DUse false (UseGroup ("tools" "native_probe") ((mem "NativeArmResults" true) (mem "armResultsFor" false))))
(DUse false (UseGroup ("tools" "probe_backend") ((mem "ProbeBackend" false) (mem "ProbeSubject" true) (mem "probeBackendOf" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "preludeModuleId" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "TestOptions" false))))
(DUse false (UseGroup ("tools" "test_trees") ((mem "ProgramTrees" false) (mem "TestPrelude" false) (mem "exampleDiagLines" false) (mem "injectedExampleDiags" false) (mem "livePreludeOf" false) (mem "resolveSingle" false) (mem "singleOwnership" false) (mem "testDriveInputs" false))))
(DData Public "DoctestTrees" () ((variant "DtPair" (ConPos (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")))) (variant "DtSingle" (ConPos (TyCon "TestPrelude") (TyCon "TestTarget") (TyApp (TyCon "Option") (TyCon "ResolvedProgram"))))) ())
(DTypeSig true "runChosenOn" (TyFun (TyCon "Engine") (TyFun (TyCon "TestTarget") (TyFun (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyCon "RunResult"))) (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyCon "RunResult"))))))))
(DFunDef false "runChosenOn" ((PVar "engine") (PVar "target") (PVar "interpreted") (PVar "merged") (PVar "batch")) (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "None") () (EApp (EVar "interpreted") (EVar "batch"))) (arm (PCon "Some" (PVar "backend")) () (EApp (EApp (EApp (EApp (EApp (EVar "compiledDoctests") (EVar "engine")) (EVar "backend")) (EVar "target")) (EVar "merged")) (EVar "batch")))))
(DTypeSig false "compiledDoctests" (TyFun (TyCon "Engine") (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyCon "RunResult"))))))))
(DFunDef false "compiledDoctests" ((PVar "engine") (PVar "backend") (PVar "target") (PVar "merged") (PVar "batch")) (EMatch (EApp (EApp (EVar "armResultsFor") (EVar "engine")) (EVar "merged")) (arm (PCon "Some" (PCon "NativeArmResults" PWild (PVar "result") PWild PWild PWild)) () (EVar "result")) (arm (PCon "None") () (EApp (EApp (EVar "runNativeDoctests") (EApp (EApp (EApp (EVar "ProbeSubject") (EVar "backend")) (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "target") "source"))) (EVar "batch")))))
(DData Public "ExampleEnv" () ((variant "ExampleEnv" (ConNamed (field "bindings" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyRow ("IO") None))))) (field "refused" (TyApp (TyCon "OrdMap") (TyCon "String")))))) ())
(DTypeSig true "exampleEnv" (TyFun (TyCon "DoctestTrees") (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ExampleEnv"))))))
(DFunDef false "exampleEnv" ((PCon "DtPair" (PCon "Err" (PVar "e"))) PWild) (EApp (EVar "Err") (EVar "e")))
(DFunDef false "exampleEnv" ((PCon "DtPair" (PCon "Ok" (PVar "trees"))) PWild) (EBlock (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EVar "evalModulesRootEnvFacts") (EFieldAccess (EVar "trees") "facts")) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EFieldAccess (EVar "trees") "core")) (EFieldAccess (EVar "trees") "modules"))) (DoExpr (EApp (EVar "Ok") (ERecordCreate "ExampleEnv" ((fa "bindings" (EVar "env")) (fa "refused" (EFieldAccess (EVar "injectedExampleDiags") "value"))))))))
(DFunDef false "exampleEnv" ((PCon "DtSingle" (PVar "prelude") (PVar "target") (PVar "examplesProgram")) (PVar "batch")) (EBlock (DoLet false false (PVar "allUser") (EBinOp "++" (EFieldAccess (EVar "target") "decls") (EApp (EVar "buildSynthDecls") (EFieldAccess (EVar "batch") "bindings")))) (DoLet false false (PVar "isCore") (EBinOp "==" (EFieldAccess (EVar "target") "moduleId") (EVar "preludeModuleId"))) (DoLet false false (PVar "livePrelude") (EApp (EApp (EVar "livePreludeOf") (EFieldAccess (EVar "prelude") "coreDecls")) (EVar "target"))) (DoLet false false (PVar "resolved") (EMatch (EVar "examplesProgram") (arm (PCon "Some" (PVar "program")) () (EVar "program")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "resolveSingle") (EFieldAccess (EVar "prelude") "runtimeDecls")) (EVar "livePrelude")) (EFieldAccess (EVar "target") "moduleId")) (EVar "allUser"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "modulePathMap")) (EListLit (ETuple (ELit (LString "__main__")) (EFieldAccess (EVar "target") "path"))))) (DoLet false false (PVar "elab") (EApp (EApp (EVar "elaborateModules") (EApp (EApp (EApp (EVar "testDriveInputs") (EApp (EApp (EVar "singleOwnership") (EVar "prelude")) (EVar "target"))) (EListLit)) (EVar "livePrelude"))) (EVar "resolved"))) (DoLet false false (PVar "coreE") (EFieldAccess (EVar "elab") "erCore")) (DoLet false false (PVar "modulesE") (EFieldAccess (EVar "elab") "erModules")) (DoLet false false (PVar "perModule") (EFieldAccess (EVar "elab") "erPerModule")) (DoLet false false (PVar "facts") (EApp (EVar "factsOfElab") (EVar "elab"))) (DoLet false false (PVar "env") (EIf (EVar "isCore") (EApp (EApp (EApp (EApp (EVar "evalOneRootEnvFacts") (EVar "facts")) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EListLit)) (ETuple (ELit (LString "__main__")) (EBinOp "++" (EVar "coreE") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "modulesE"))))) (EApp (EApp (EApp (EApp (EVar "evalOneRootEnvFacts") (EVar "facts")) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EVar "coreE")) (ETuple (ELit (LString "__main__")) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "modulesE")))))) (DoExpr (EApp (EVar "Ok") (ERecordCreate "ExampleEnv" ((fa "bindings" (EVar "env")) (fa "refused" (EApp (EVar "exampleDiagLines") (EVar "perModule")))))))))
(DTypeSig true "renderOneExample" (TyFun (TyCon "ExampleEnv") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyCon "Int") (TyFun (TyCon "Example") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))
(DFunDef false "renderOneExample" (PWild (PCon "Err" (PVar "synthMsg")) PWild PWild) (EApp (EVar "Err") (EVar "synthMsg")))
(DFunDef false "renderOneExample" ((PVar "env") (PCon "Ok" PWild) (PVar "i") (PVar "ex")) (EBlock (DoLet false false (PVar "refusals") (EApp (EApp (EVar "filterMap") (ELam ((PVar "line")) (EApp (EApp (EVar "omLookup") (EApp (EVar "intToString") (EVar "line"))) (EFieldAccess (EVar "env") "refused")))) (EApp (EVar "exampleLines") (EVar "ex")))) (DoExpr (EMatch (EVar "refusals") (arm (PCons (PVar "msg") PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not evaluate: ")) (EApp (EVar "$core.display") (EApp (EVar "exampleLabel") (EVar "ex")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "exampleNamed") (EApp (EVar "synthBinderName") (EVar "i"))) (EVar "msg")))) (ELit (LString ""))))) (arm (PList) () (EMatch (EApp (EApp (EVar "lookupBinding") (EApp (EVar "synthBinderName") (EVar "i"))) (EFieldAccess (EVar "env") "bindings")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (ELit (LString "could not evaluate: ")) (EApp (EVar "exampleLabel") (EVar "ex"))))) (arm (PCon "Some" (PVar "v")) () (EApp (EVar "Ok") (EApp (EVar "ppValue") (EApp (EVar "force") (EApp (EApp (EVar "applyValue") (EApp (EVar "force") (EVar "v"))) (EVar "VUnit"))))))))))))
(DTypeSig true "doctestReport" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyCon "RunResult"))) (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))))))))))
(DFunDef false "doctestReport" ((PVar "options") (PVar "target") (PVar "interpreted") (PVar "merged") (PVar "batch")) (ELetGroup ((lgb "resultOf" (clause ((PVar "engine")) (EMatch (EFieldAccess (EVar "batch") "examples") (arm (PList) () (ETuple (EVar "engine") (EApp (EApp (EApp (EApp (EApp (EVar "RunResult") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit)))) (arm PWild () (ETuple (EVar "engine") (EApp (EApp (EApp (EApp (EApp (EVar "runChosenOn") (EVar "engine")) (EVar "target")) (EVar "interpreted")) (EVar "merged")) (EVar "batch")))))))) (EApp (EApp (EVar "map") (EVar "resultOf")) (EFieldAccess (EVar "options") "engines"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("tools" "target_parse") ((mem "TestTarget" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResolvedProgram" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "elaborateModules" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "factsOfElab" false))))
(DUse false (UseGroup ("eval" "eval") ((mem "evalOneRootEnvFacts" false) (mem "evalModulesRootEnvFacts" false) (mem "modulePathMap" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true) (mem "force" false))))
(DUse false (UseGroup ("eval" "render") ((mem "ppValue" false))))
(DUse false (UseGroup ("eval" "env") ((mem "lookupBinding" false))))
(DUse false (UseGroup ("eval" "expr") ((mem "applyValue" false))))
(DUse false (UseGroup ("eval" "externs") ((mem "testCapableExterns" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Example" false) (mem "RunResult" true) (mem "Engine" false) (mem "DoctestBatch" false) (mem "buildSynthDecls" false) (mem "exampleLabel" false) (mem "exampleLines" false) (mem "exampleNamed" false) (mem "synthBinderName" false))))
(DUse false (UseGroup ("tools" "native_doctest") ((mem "runNativeDoctests" false))))
(DUse false (UseGroup ("tools" "native_probe") ((mem "NativeArmResults" true) (mem "armResultsFor" false))))
(DUse false (UseGroup ("tools" "probe_backend") ((mem "ProbeBackend" false) (mem "ProbeSubject" true) (mem "probeBackendOf" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "preludeModuleId" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "TestOptions" false))))
(DUse false (UseGroup ("tools" "test_trees") ((mem "ProgramTrees" false) (mem "TestPrelude" false) (mem "exampleDiagLines" false) (mem "injectedExampleDiags" false) (mem "livePreludeOf" false) (mem "resolveSingle" false) (mem "singleOwnership" false) (mem "testDriveInputs" false))))
(DData Public "DoctestTrees" () ((variant "DtPair" (ConPos (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")))) (variant "DtSingle" (ConPos (TyCon "TestPrelude") (TyCon "TestTarget") (TyApp (TyCon "Option") (TyCon "ResolvedProgram"))))) ())
(DTypeSig true "runChosenOn" (TyFun (TyCon "Engine") (TyFun (TyCon "TestTarget") (TyFun (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyCon "RunResult"))) (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyCon "RunResult"))))))))
(DFunDef false "runChosenOn" ((PVar "engine") (PVar "target") (PVar "interpreted") (PVar "merged") (PVar "batch")) (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "None") () (EApp (EVar "interpreted") (EVar "batch"))) (arm (PCon "Some" (PVar "backend")) () (EApp (EApp (EApp (EApp (EApp (EVar "compiledDoctests") (EVar "engine")) (EVar "backend")) (EVar "target")) (EVar "merged")) (EVar "batch")))))
(DTypeSig false "compiledDoctests" (TyFun (TyCon "Engine") (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyCon "RunResult"))))))))
(DFunDef false "compiledDoctests" ((PVar "engine") (PVar "backend") (PVar "target") (PVar "merged") (PVar "batch")) (EMatch (EApp (EApp (EVar "armResultsFor") (EVar "engine")) (EVar "merged")) (arm (PCon "Some" (PCon "NativeArmResults" PWild (PVar "result") PWild PWild PWild)) () (EVar "result")) (arm (PCon "None") () (EApp (EApp (EVar "runNativeDoctests") (EApp (EApp (EApp (EVar "ProbeSubject") (EVar "backend")) (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "target") "source"))) (EVar "batch")))))
(DData Public "ExampleEnv" () ((variant "ExampleEnv" (ConNamed (field "bindings" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyRow ("IO") None))))) (field "refused" (TyApp (TyCon "OrdMap") (TyCon "String")))))) ())
(DTypeSig true "exampleEnv" (TyFun (TyCon "DoctestTrees") (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ExampleEnv"))))))
(DFunDef false "exampleEnv" ((PCon "DtPair" (PCon "Err" (PVar "e"))) PWild) (EApp (EVar "Err") (EVar "e")))
(DFunDef false "exampleEnv" ((PCon "DtPair" (PCon "Ok" (PVar "trees"))) PWild) (EBlock (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EVar "evalModulesRootEnvFacts") (EFieldAccess (EVar "trees") "facts")) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EFieldAccess (EVar "trees") "core")) (EFieldAccess (EVar "trees") "modules"))) (DoExpr (EApp (EVar "Ok") (ERecordCreate "ExampleEnv" ((fa "bindings" (EVar "env")) (fa "refused" (EFieldAccess (EVar "injectedExampleDiags") "value"))))))))
(DFunDef false "exampleEnv" ((PCon "DtSingle" (PVar "prelude") (PVar "target") (PVar "examplesProgram")) (PVar "batch")) (EBlock (DoLet false false (PVar "allUser") (EBinOp "++" (EFieldAccess (EVar "target") "decls") (EApp (EVar "buildSynthDecls") (EFieldAccess (EVar "batch") "bindings")))) (DoLet false false (PVar "isCore") (EBinOp "==" (EFieldAccess (EVar "target") "moduleId") (EVar "preludeModuleId"))) (DoLet false false (PVar "livePrelude") (EApp (EApp (EVar "livePreludeOf") (EFieldAccess (EVar "prelude") "coreDecls")) (EVar "target"))) (DoLet false false (PVar "resolved") (EMatch (EVar "examplesProgram") (arm (PCon "Some" (PVar "program")) () (EVar "program")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "resolveSingle") (EFieldAccess (EVar "prelude") "runtimeDecls")) (EVar "livePrelude")) (EFieldAccess (EVar "target") "moduleId")) (EVar "allUser"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "modulePathMap")) (EListLit (ETuple (ELit (LString "__main__")) (EFieldAccess (EVar "target") "path"))))) (DoLet false false (PVar "elab") (EApp (EApp (EVar "elaborateModules") (EApp (EApp (EApp (EVar "testDriveInputs") (EApp (EApp (EVar "singleOwnership") (EVar "prelude")) (EVar "target"))) (EListLit)) (EVar "livePrelude"))) (EVar "resolved"))) (DoLet false false (PVar "coreE") (EFieldAccess (EVar "elab") "erCore")) (DoLet false false (PVar "modulesE") (EFieldAccess (EVar "elab") "erModules")) (DoLet false false (PVar "perModule") (EFieldAccess (EVar "elab") "erPerModule")) (DoLet false false (PVar "facts") (EApp (EVar "factsOfElab") (EVar "elab"))) (DoLet false false (PVar "env") (EIf (EVar "isCore") (EApp (EApp (EApp (EApp (EVar "evalOneRootEnvFacts") (EVar "facts")) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EListLit)) (ETuple (ELit (LString "__main__")) (EBinOp "++" (EVar "coreE") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "modulesE"))))) (EApp (EApp (EApp (EApp (EVar "evalOneRootEnvFacts") (EVar "facts")) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EVar "coreE")) (ETuple (ELit (LString "__main__")) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "modulesE")))))) (DoExpr (EApp (EVar "Ok") (ERecordCreate "ExampleEnv" ((fa "bindings" (EVar "env")) (fa "refused" (EApp (EVar "exampleDiagLines") (EVar "perModule")))))))))
(DTypeSig true "renderOneExample" (TyFun (TyCon "ExampleEnv") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyCon "Int") (TyFun (TyCon "Example") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))
(DFunDef false "renderOneExample" (PWild (PCon "Err" (PVar "synthMsg")) PWild PWild) (EApp (EVar "Err") (EVar "synthMsg")))
(DFunDef false "renderOneExample" ((PVar "env") (PCon "Ok" PWild) (PVar "i") (PVar "ex")) (EBlock (DoLet false false (PVar "refusals") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "line")) (EApp (EApp (EVar "omLookup") (EApp (EVar "intToString") (EVar "line"))) (EFieldAccess (EVar "env") "refused")))) (EApp (EVar "exampleLines") (EVar "ex")))) (DoExpr (EMatch (EVar "refusals") (arm (PCons (PVar "msg") PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not evaluate: ")) (EApp (EVar "$core.display") (EApp (EVar "exampleLabel") (EVar "ex")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "exampleNamed") (EApp (EVar "synthBinderName") (EVar "i"))) (EVar "msg")))) (ELit (LString ""))))) (arm (PList) () (EMatch (EApp (EApp (EVar "lookupBinding") (EApp (EVar "synthBinderName") (EVar "i"))) (EFieldAccess (EVar "env") "bindings")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (ELit (LString "could not evaluate: ")) (EApp (EVar "exampleLabel") (EVar "ex"))))) (arm (PCon "Some" (PVar "v")) () (EApp (EVar "Ok") (EApp (EVar "ppValue") (EApp (EVar "force") (EApp (EApp (EVar "applyValue") (EApp (EVar "force") (EVar "v"))) (EVar "VUnit"))))))))))))
(DTypeSig true "doctestReport" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyCon "RunResult"))) (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))))))))))
(DFunDef false "doctestReport" ((PVar "options") (PVar "target") (PVar "interpreted") (PVar "merged") (PVar "batch")) (ELetGroup ((lgb "resultOf" (clause ((PVar "engine")) (EMatch (EFieldAccess (EVar "batch") "examples") (arm (PList) () (ETuple (EVar "engine") (EApp (EApp (EApp (EApp (EApp (EVar "RunResult") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit)))) (arm PWild () (ETuple (EVar "engine") (EApp (EApp (EApp (EApp (EApp (EVar "runChosenOn") (EVar "engine")) (EVar "target")) (EVar "interpreted")) (EVar "merged")) (EVar "batch")))))))) (EApp (EApp (EMethodRef "map") (EVar "resultOf")) (EFieldAccess (EVar "options") "engines"))))
