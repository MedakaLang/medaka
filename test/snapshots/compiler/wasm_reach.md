# META
source_lines=65
stages=DESUGAR,MARK
# SOURCE
import ir.dispatch_reach.{reachProgram}
import backend.extern_catalog.{RuntimeExternDomain}
import backend.emit_plan.{EmitPlan, prepareReachedWasmPlan}
import ir.core_ir.{CProgram}
import ir.core_pass.{
  CorePass(..),
  PassConfig(..),
  PassRun(..),
  defaultPassConfig,
  runPasses,
}
import support.ordmap.{OrdMap}
import support.util.{filterList}

-- The Wasm modules route drops what a run of the program cannot reach before its
-- emit plan is built, as a named Core pass whose context is the strict
-- value-initializer roots.  Its identities are planned over the unfiltered program.
-- Native emission filters inside the lowering instead (`PassConfig.closedRoots`).

export
wasmReachPass : CorePass (List String)
wasmReachPass = CorePass {
  passName = "wasm-reach",
  passRun = valueRoots prog => reachProgram ("main" :: valueRoots) prog,
}

-- The passes this route adds to lowering's own, by the names a dump request uses.
export
wasmRoutePassNames : List String
wasmRoutePassNames = [wasmReachPass.passName]

-- The wasm modules entries' builder: reach first, then every plan field over the
-- reached program, which is also the program the emitter must receive. The
-- complete runtime domain is retained separately from the reached selection.
export
buildEmitPlanReached : List String ->
  RuntimeExternDomain ->
  OrdMap (List Int) ->
  CProgram ->
  (EmitPlan, CProgram)
buildEmitPlanReached valueRoots domain ctorFields prog =
  let (plan, run) =
    buildEmitPlanReachedWith defaultPassConfig valueRoots domain ctorFields prog
  (plan, run.program)

-- `buildEmitPlanReached` with the reach pass run under [config]: the run carries
-- the dumps and lint findings that `config` asks for.  `input` is no pass of this
-- one-pass run: it names the program the lowering started from.
export
buildEmitPlanReachedWith : PassConfig ->
  List String ->
  RuntimeExternDomain ->
  OrdMap (List Int) ->
  CProgram ->
  (EmitPlan, PassRun)
buildEmitPlanReachedWith config valueRoots domain ctorFields prog =
  let run =
    runPasses
      { config | dumpAfter = filterList (/= "input") config.dumpAfter }
      valueRoots
      [wasmReachPass]
      prog
  let (plan, prepared) =
    prepareReachedWasmPlan domain ctorFields prog run.program
  (plan, { run | program = prepared })
# DESUGAR
(DUse false (UseGroup ("ir" "dispatch_reach") ((mem "reachProgram" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "RuntimeExternDomain" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" false) (mem "prepareReachedWasmPlan" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" false))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "CorePass" true) (mem "PassConfig" true) (mem "PassRun" true) (mem "defaultPassConfig" false) (mem "runPasses" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false))))
(DTypeSig true "wasmReachPass" (TyApp (TyCon "CorePass") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "wasmReachPass" () (ERecordCreate "CorePass" ((fa "passName" (ELit (LString "wasm-reach"))) (fa "passRun" (ELam ((PVar "valueRoots") (PVar "prog")) (EApp (EApp (EVar "reachProgram") (EBinOp "::" (ELit (LString "main")) (EVar "valueRoots"))) (EVar "prog")))))))
(DTypeSig true "wasmRoutePassNames" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "wasmRoutePassNames" () (EListLit (EFieldAccess (EVar "wasmReachPass") "passName")))
(DTypeSig true "buildEmitPlanReached" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "RuntimeExternDomain") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "CProgram") (TyTuple (TyCon "EmitPlan") (TyCon "CProgram")))))))
(DFunDef false "buildEmitPlanReached" ((PVar "valueRoots") (PVar "domain") (PVar "ctorFields") (PVar "prog")) (EBlock (DoLet false false (PTuple (PVar "plan") (PVar "run")) (EApp (EApp (EApp (EApp (EApp (EVar "buildEmitPlanReachedWith") (EVar "defaultPassConfig")) (EVar "valueRoots")) (EVar "domain")) (EVar "ctorFields")) (EVar "prog"))) (DoExpr (ETuple (EVar "plan") (EFieldAccess (EVar "run") "program")))))
(DTypeSig true "buildEmitPlanReachedWith" (TyFun (TyCon "PassConfig") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "RuntimeExternDomain") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "CProgram") (TyTuple (TyCon "EmitPlan") (TyCon "PassRun"))))))))
(DFunDef false "buildEmitPlanReachedWith" ((PVar "config") (PVar "valueRoots") (PVar "domain") (PVar "ctorFields") (PVar "prog")) (EBlock (DoLet false false (PVar "run") (EApp (EApp (EApp (EApp (EVar "runPasses") (ERecordUpdate (EVar "config") ((fa "dumpAfter" (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString "input"))))) (EFieldAccess (EVar "config") "dumpAfter")))))) (EVar "valueRoots")) (EListLit (EVar "wasmReachPass"))) (EVar "prog"))) (DoLet false false (PTuple (PVar "plan") (PVar "prepared")) (EApp (EApp (EApp (EApp (EVar "prepareReachedWasmPlan") (EVar "domain")) (EVar "ctorFields")) (EVar "prog")) (EFieldAccess (EVar "run") "program"))) (DoExpr (ETuple (EVar "plan") (ERecordUpdate (EVar "run") ((fa "program" (EVar "prepared"))))))))
# MARK
(DUse false (UseGroup ("ir" "dispatch_reach") ((mem "reachProgram" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "RuntimeExternDomain" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" false) (mem "prepareReachedWasmPlan" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" false))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "CorePass" true) (mem "PassConfig" true) (mem "PassRun" true) (mem "defaultPassConfig" false) (mem "runPasses" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false))))
(DTypeSig true "wasmReachPass" (TyApp (TyCon "CorePass") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "wasmReachPass" () (ERecordCreate "CorePass" ((fa "passName" (ELit (LString "wasm-reach"))) (fa "passRun" (ELam ((PVar "valueRoots") (PVar "prog")) (EApp (EApp (EVar "reachProgram") (EBinOp "::" (ELit (LString "main")) (EVar "valueRoots"))) (EVar "prog")))))))
(DTypeSig true "wasmRoutePassNames" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "wasmRoutePassNames" () (EListLit (EFieldAccess (EVar "wasmReachPass") "passName")))
(DTypeSig true "buildEmitPlanReached" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "RuntimeExternDomain") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "CProgram") (TyTuple (TyCon "EmitPlan") (TyCon "CProgram")))))))
(DFunDef false "buildEmitPlanReached" ((PVar "valueRoots") (PVar "domain") (PVar "ctorFields") (PVar "prog")) (EBlock (DoLet false false (PTuple (PVar "plan") (PVar "run")) (EApp (EApp (EApp (EApp (EApp (EVar "buildEmitPlanReachedWith") (EVar "defaultPassConfig")) (EVar "valueRoots")) (EVar "domain")) (EVar "ctorFields")) (EVar "prog"))) (DoExpr (ETuple (EVar "plan") (EFieldAccess (EVar "run") "program")))))
(DTypeSig true "buildEmitPlanReachedWith" (TyFun (TyCon "PassConfig") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "RuntimeExternDomain") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "CProgram") (TyTuple (TyCon "EmitPlan") (TyCon "PassRun"))))))))
(DFunDef false "buildEmitPlanReachedWith" ((PVar "config") (PVar "valueRoots") (PVar "domain") (PVar "ctorFields") (PVar "prog")) (EBlock (DoLet false false (PVar "run") (EApp (EApp (EApp (EApp (EVar "runPasses") (ERecordUpdate (EVar "config") ((fa "dumpAfter" (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString "input"))))) (EFieldAccess (EVar "config") "dumpAfter")))))) (EVar "valueRoots")) (EListLit (EVar "wasmReachPass"))) (EVar "prog"))) (DoLet false false (PTuple (PVar "plan") (PVar "prepared")) (EApp (EApp (EApp (EApp (EVar "prepareReachedWasmPlan") (EVar "domain")) (EVar "ctorFields")) (EVar "prog")) (EFieldAccess (EVar "run") "program"))) (DoExpr (ETuple (EVar "plan") (ERecordUpdate (EVar "run") ((fa "program" (EVar "prepared"))))))))
