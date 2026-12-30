# META
source_lines=71
stages=DESUGAR,MARK
# SOURCE
-- Lines of WAT: their indentation, and the names of functions, globals, locals
-- and labels as a line writes them.

import backend.wasm_symbol_names as WN
import list.{replicate}
import support.util.{joinWith, minI, startsWith}

-- a physical name as the registry keys it: without its `$`
export
symNameW : String -> String
symNameW n = if startsWith "$" n then stringSlice 1 (stringLength n) n else n

-- One level of indentation.  A line already `indentCap` wide keeps its width, so the
-- text of a deep nest grows with its lines and not with their depth as well.
export
indent : List String -> List String
indent lines = map (padLine "    ") lines

padLine : String -> String -> String
padLine pad line = if startsWith widestPad line then line else pad ++ line

-- The deepest indentation a line gets, in levels.
indentCap : Int
indentCap = 16

widestPad : String
widestPad = joinWith "" (replicate indentCap "    ")

-- `indent` applied [d] times in one pass.  A chain of tests nests one level an arm:
-- indenting each level's text as it returns would copy every line once a level above it,
-- so a chain (`emitLitSwitchW`) pass their depth down
-- and pad here.
export
indentBy : Int -> List String -> List String
indentBy d lines =
  let pad = joinWith "" (replicate (minI d indentCap) "    ")
  map (padLine pad) lines

export
userFnW : String -> String
userFnW name = WN.wasmName (WN.WUserFunction name)

export
userGlobalW : String -> String
userGlobalW name = WN.wasmName (WN.WUserGlobal name)

export
moduleInitW : String -> String
moduleInitW m = WN.wasmName (WN.WModuleInit m)

export
wrapperW : String -> String
wrapperW name = WN.wasmName (WN.WGenerated WN.WWrapper name 0)

export
gname : String -> String
gname n = WN.wasmName (WN.WUserLocal n)

export
labelName : WN.WasmGeneratedFamily -> Int -> String
labelName family ordinal = "$" ++ WN.wasmName (WN.WLabel family ordinal)

export
labelBranch : WN.WasmGeneratedFamily -> Int -> Int -> String
labelBranch family depth ordinal =
  "$" ++ WN.wasmName (WN.WLabelBranch family depth ordinal)

export
syntheticLocalName : WN.WasmGeneratedFamily -> Int -> String
syntheticLocalName family ordinal =
  "$" ++ WN.wasmName (WN.WSyntheticLocal family ordinal)
# DESUGAR
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("list") ((mem "replicate" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "minI" false) (mem "startsWith" false))))
(DTypeSig true "symNameW" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "symNameW" ((PVar "n")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "$"))) (EVar "n")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "n"))) (EVar "n")) (EVar "n")))
(DTypeSig true "indent" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "indent" ((PVar "lines")) (EApp (EApp (EVar "map") (EApp (EVar "padLine") (ELit (LString "    ")))) (EVar "lines")))
(DTypeSig false "padLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "padLine" ((PVar "pad") (PVar "line")) (EIf (EApp (EApp (EVar "startsWith") (EVar "widestPad")) (EVar "line")) (EVar "line") (EBinOp "++" (EVar "pad") (EVar "line"))))
(DTypeSig false "indentCap" (TyCon "Int"))
(DFunDef false "indentCap" () (ELit (LInt 16)))
(DTypeSig false "widestPad" (TyCon "String"))
(DFunDef false "widestPad" () (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "replicate") (EVar "indentCap")) (ELit (LString "    ")))))
(DTypeSig true "indentBy" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "indentBy" ((PVar "d") (PVar "lines")) (EBlock (DoLet false false (PVar "pad") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "replicate") (EApp (EApp (EVar "minI") (EVar "d")) (EVar "indentCap"))) (ELit (LString "    "))))) (DoExpr (EApp (EApp (EVar "map") (EApp (EVar "padLine") (EVar "pad"))) (EVar "lines")))))
(DTypeSig true "userFnW" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "userFnW" ((PVar "name")) (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WUserFunction") (EVar "name"))))
(DTypeSig true "userGlobalW" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "userGlobalW" ((PVar "name")) (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WUserGlobal") (EVar "name"))))
(DTypeSig true "moduleInitW" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "moduleInitW" ((PVar "m")) (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WModuleInit") (EVar "m"))))
(DTypeSig true "wrapperW" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wrapperW" ((PVar "name")) (EApp (EVar "WN.wasmName") (EApp (EApp (EApp (EVar "WN.WGenerated") (EVar "WN.WWrapper")) (EVar "name")) (ELit (LInt 0)))))
(DTypeSig true "gname" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "gname" ((PVar "n")) (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WUserLocal") (EVar "n"))))
(DTypeSig true "labelName" (TyFun (TyCon "WN.WasmGeneratedFamily") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "labelName" ((PVar "family") (PVar "ordinal")) (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EApp (EVar "WN.WLabel") (EVar "family")) (EVar "ordinal")))))
(DTypeSig true "labelBranch" (TyFun (TyCon "WN.WasmGeneratedFamily") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "labelBranch" ((PVar "family") (PVar "depth") (PVar "ordinal")) (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EApp (EApp (EVar "WN.WLabelBranch") (EVar "family")) (EVar "depth")) (EVar "ordinal")))))
(DTypeSig true "syntheticLocalName" (TyFun (TyCon "WN.WasmGeneratedFamily") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "syntheticLocalName" ((PVar "family") (PVar "ordinal")) (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EApp (EVar "WN.WSyntheticLocal") (EVar "family")) (EVar "ordinal")))))
# MARK
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("list") ((mem "replicate" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "minI" false) (mem "startsWith" false))))
(DTypeSig true "symNameW" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "symNameW" ((PVar "n")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "$"))) (EVar "n")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "n"))) (EVar "n")) (EVar "n")))
(DTypeSig true "indent" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "indent" ((PVar "lines")) (EApp (EApp (EMethodRef "map") (EApp (EVar "padLine") (ELit (LString "    ")))) (EVar "lines")))
(DTypeSig false "padLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "padLine" ((PVar "pad") (PVar "line")) (EIf (EApp (EApp (EVar "startsWith") (EVar "widestPad")) (EVar "line")) (EVar "line") (EBinOp "++" (EVar "pad") (EVar "line"))))
(DTypeSig false "indentCap" (TyCon "Int"))
(DFunDef false "indentCap" () (ELit (LInt 16)))
(DTypeSig false "widestPad" (TyCon "String"))
(DFunDef false "widestPad" () (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "replicate") (EVar "indentCap")) (ELit (LString "    ")))))
(DTypeSig true "indentBy" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "indentBy" ((PVar "d") (PVar "lines")) (EBlock (DoLet false false (PVar "pad") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "replicate") (EApp (EApp (EVar "minI") (EVar "d")) (EVar "indentCap"))) (ELit (LString "    "))))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EVar "padLine") (EVar "pad"))) (EVar "lines")))))
(DTypeSig true "userFnW" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "userFnW" ((PVar "name")) (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WUserFunction") (EVar "name"))))
(DTypeSig true "userGlobalW" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "userGlobalW" ((PVar "name")) (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WUserGlobal") (EVar "name"))))
(DTypeSig true "moduleInitW" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "moduleInitW" ((PVar "m")) (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WModuleInit") (EVar "m"))))
(DTypeSig true "wrapperW" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wrapperW" ((PVar "name")) (EApp (EVar "WN.wasmName") (EApp (EApp (EApp (EVar "WN.WGenerated") (EVar "WN.WWrapper")) (EVar "name")) (ELit (LInt 0)))))
(DTypeSig true "gname" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "gname" ((PVar "n")) (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WUserLocal") (EVar "n"))))
(DTypeSig true "labelName" (TyFun (TyCon "WN.WasmGeneratedFamily") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "labelName" ((PVar "family") (PVar "ordinal")) (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EApp (EVar "WN.WLabel") (EVar "family")) (EVar "ordinal")))))
(DTypeSig true "labelBranch" (TyFun (TyCon "WN.WasmGeneratedFamily") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "labelBranch" ((PVar "family") (PVar "depth") (PVar "ordinal")) (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EApp (EApp (EVar "WN.WLabelBranch") (EVar "family")) (EVar "depth")) (EVar "ordinal")))))
(DTypeSig true "syntheticLocalName" (TyFun (TyCon "WN.WasmGeneratedFamily") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "syntheticLocalName" ((PVar "family") (PVar "ordinal")) (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EApp (EVar "WN.WSyntheticLocal") (EVar "family")) (EVar "ordinal")))))
