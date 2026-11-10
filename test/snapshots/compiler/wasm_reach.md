# META
source_lines=8
stages=DESUGAR,MARK
# SOURCE
import backend.dispatch_reach.{reachProgram}
import ir.core_ir.{CProgram}

-- Native LLVM emission relies on clang for dead-code removal. The Wasm modules
-- route performs dispatch-aware reachability before constructing its emit plan.
export
wasmReachFilter : List String -> CProgram -> CProgram
wasmReachFilter = reachProgram
# DESUGAR
(DUse false (UseGroup ("backend" "dispatch_reach") ((mem "reachProgram" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" false))))
(DTypeSig true "wasmReachFilter" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "wasmReachFilter" () (EVar "reachProgram"))
# MARK
(DUse false (UseGroup ("backend" "dispatch_reach") ((mem "reachProgram" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" false))))
(DTypeSig true "wasmReachFilter" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "wasmReachFilter" () (EVar "reachProgram"))
