# META
source_lines=48
stages=DESUGAR,MARK
# SOURCE
-- The plan of a Wasm module: the modes, representations, types, helper blocks and
-- imports it has.  `planWasmDemand` (`wasm_demand.mdk`) makes one.

import backend.wasm_closures.{ClosureUse(..)}
import backend.extern_catalog.{WasmFamily(..)}
import support.ordmap.{OrdMap}
import support.util.{contains}
import backend.wasm_host_imports.{JsImport(..), PlannedImport(..)}
import backend.wasm_source_demand.{WasmDemand(..)}

public export data WasmDemandPlan = WasmDemandPlan {
  sourceDemand : WasmDemand,
  sourceHostKeys : List String,
  jsImports : List JsImport,
  useRef : Bool,
  useClos : Bool,
  stringOps : Bool,
  representation : WasmDemand,
  representationTypes : List String,
  helpers : List String,
  intHelpers : List String,
  censusHelpers : List String,
  censusIntHelpers : List String,
  siteRuntime : Bool,
  nonexhaustiveRuntime : Bool,
  imports : List PlannedImport,
  catalogFamilies : List (String, WasmFamily),
  fnValues : OrdMap Unit,
  -- the slot function types of the program's own method tables
  methodSlotTypes : List String,
  -- What the closure runtime's text covers.  The plan covers every arity; emission
  -- narrows it to what the bodies it wrote make and apply.
  closureUse : ClosureUse,
}

export
wasmFamilyTag : WasmFamily -> String
wasmFamilyTag WasmStr = "str"
wasmFamilyTag WasmLeaf = "leaf"
wasmFamilyTag WasmArray = "array"
wasmFamilyTag WasmByteBlock = "bytes"
wasmFamilyTag WasmRefCell = "ref"
wasmFamilyTag WasmConstant = "constant"
wasmFamilyTag WasmFallthrough = "fallthrough"

export
hasWasmHelper : WasmDemandPlan -> String -> Bool
hasWasmHelper plan name = contains name plan.helpers
# DESUGAR
(DUse false (UseGroup ("backend" "wasm_closures") ((mem "ClosureUse" true))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "WasmFamily" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false))))
(DUse false (UseGroup ("backend" "wasm_host_imports") ((mem "JsImport" true) (mem "PlannedImport" true))))
(DUse false (UseGroup ("backend" "wasm_source_demand") ((mem "WasmDemand" true))))
(DData Public "WasmDemandPlan" () ((variant "WasmDemandPlan" (ConNamed (field "sourceDemand" (TyCon "WasmDemand")) (field "sourceHostKeys" (TyApp (TyCon "List") (TyCon "String"))) (field "jsImports" (TyApp (TyCon "List") (TyCon "JsImport"))) (field "useRef" (TyCon "Bool")) (field "useClos" (TyCon "Bool")) (field "stringOps" (TyCon "Bool")) (field "representation" (TyCon "WasmDemand")) (field "representationTypes" (TyApp (TyCon "List") (TyCon "String"))) (field "helpers" (TyApp (TyCon "List") (TyCon "String"))) (field "intHelpers" (TyApp (TyCon "List") (TyCon "String"))) (field "censusHelpers" (TyApp (TyCon "List") (TyCon "String"))) (field "censusIntHelpers" (TyApp (TyCon "List") (TyCon "String"))) (field "siteRuntime" (TyCon "Bool")) (field "nonexhaustiveRuntime" (TyCon "Bool")) (field "imports" (TyApp (TyCon "List") (TyCon "PlannedImport"))) (field "catalogFamilies" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "WasmFamily")))) (field "fnValues" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "methodSlotTypes" (TyApp (TyCon "List") (TyCon "String"))) (field "closureUse" (TyCon "ClosureUse"))))) ())
(DTypeSig true "wasmFamilyTag" (TyFun (TyCon "WasmFamily") (TyCon "String")))
(DFunDef false "wasmFamilyTag" ((PCon "WasmStr")) (ELit (LString "str")))
(DFunDef false "wasmFamilyTag" ((PCon "WasmLeaf")) (ELit (LString "leaf")))
(DFunDef false "wasmFamilyTag" ((PCon "WasmArray")) (ELit (LString "array")))
(DFunDef false "wasmFamilyTag" ((PCon "WasmByteBlock")) (ELit (LString "bytes")))
(DFunDef false "wasmFamilyTag" ((PCon "WasmRefCell")) (ELit (LString "ref")))
(DFunDef false "wasmFamilyTag" ((PCon "WasmConstant")) (ELit (LString "constant")))
(DFunDef false "wasmFamilyTag" ((PCon "WasmFallthrough")) (ELit (LString "fallthrough")))
(DTypeSig true "hasWasmHelper" (TyFun (TyCon "WasmDemandPlan") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "hasWasmHelper" ((PVar "plan") (PVar "name")) (EApp (EApp (EVar "contains") (EVar "name")) (EFieldAccess (EVar "plan") "helpers")))
# MARK
(DUse false (UseGroup ("backend" "wasm_closures") ((mem "ClosureUse" true))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "WasmFamily" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false))))
(DUse false (UseGroup ("backend" "wasm_host_imports") ((mem "JsImport" true) (mem "PlannedImport" true))))
(DUse false (UseGroup ("backend" "wasm_source_demand") ((mem "WasmDemand" true))))
(DData Public "WasmDemandPlan" () ((variant "WasmDemandPlan" (ConNamed (field "sourceDemand" (TyCon "WasmDemand")) (field "sourceHostKeys" (TyApp (TyCon "List") (TyCon "String"))) (field "jsImports" (TyApp (TyCon "List") (TyCon "JsImport"))) (field "useRef" (TyCon "Bool")) (field "useClos" (TyCon "Bool")) (field "stringOps" (TyCon "Bool")) (field "representation" (TyCon "WasmDemand")) (field "representationTypes" (TyApp (TyCon "List") (TyCon "String"))) (field "helpers" (TyApp (TyCon "List") (TyCon "String"))) (field "intHelpers" (TyApp (TyCon "List") (TyCon "String"))) (field "censusHelpers" (TyApp (TyCon "List") (TyCon "String"))) (field "censusIntHelpers" (TyApp (TyCon "List") (TyCon "String"))) (field "siteRuntime" (TyCon "Bool")) (field "nonexhaustiveRuntime" (TyCon "Bool")) (field "imports" (TyApp (TyCon "List") (TyCon "PlannedImport"))) (field "catalogFamilies" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "WasmFamily")))) (field "fnValues" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "methodSlotTypes" (TyApp (TyCon "List") (TyCon "String"))) (field "closureUse" (TyCon "ClosureUse"))))) ())
(DTypeSig true "wasmFamilyTag" (TyFun (TyCon "WasmFamily") (TyCon "String")))
(DFunDef false "wasmFamilyTag" ((PCon "WasmStr")) (ELit (LString "str")))
(DFunDef false "wasmFamilyTag" ((PCon "WasmLeaf")) (ELit (LString "leaf")))
(DFunDef false "wasmFamilyTag" ((PCon "WasmArray")) (ELit (LString "array")))
(DFunDef false "wasmFamilyTag" ((PCon "WasmByteBlock")) (ELit (LString "bytes")))
(DFunDef false "wasmFamilyTag" ((PCon "WasmRefCell")) (ELit (LString "ref")))
(DFunDef false "wasmFamilyTag" ((PCon "WasmConstant")) (ELit (LString "constant")))
(DFunDef false "wasmFamilyTag" ((PCon "WasmFallthrough")) (ELit (LString "fallthrough")))
(DTypeSig true "hasWasmHelper" (TyFun (TyCon "WasmDemandPlan") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "hasWasmHelper" ((PVar "plan") (PVar "name")) (EApp (EApp (EVar "contains") (EVar "name")) (EFieldAccess (EVar "plan") "helpers")))
