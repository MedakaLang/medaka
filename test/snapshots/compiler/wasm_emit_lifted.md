# META
source_lines=107
stages=DESUGAR,MARK
# SOURCE
-- Functions lifted out of the body that makes them, and the closures over them.

import backend.wasm_symbol_names as WN
import backend.wasm_closures as WC
import support.ordmap.{omHasKey, omInsert}
import backend.wasm_symbols.{WasmShape(..)}
import backend.wasm_emit_lines.{userFnW, wrapperW}
import backend.wasm_emit_params.{closWrapperLines, codeShapeW}
import backend.wasm_emit_state.{WasmEmit(..), freshLamId}
import backend.wasm_emit_prog.{
  Prog(..), WasmProgramIndex(..), progEmit, progIndex, progUseClos, rawProgramW
}
import backend.wasm_emit_registry.{
  defineFnW, noteClosureMadeW, noteFuncRef, refFuncW
}
import backend.wasm_emit_calls.{CallEndW(..), callFnW}
import backend.wasm_emit_constants.{wConstClos}

-- Lift the definition [def] of function [name], whose shape is [shape].  The
-- lifted section is written only for a module with closures, so only there does
-- the registry learn of the definition.
export
addLifted : Prog -> String -> WasmShape -> List String -> Unit
addLifted prog name shape def =
  let emit = progEmit prog
  let _ = if progUseClos prog then defineFnW prog name shape
  emit.liftedDefinitions := def :: !emit.liftedDefinitions

-- addLifted, but keyed by a unique define name: a second call
-- with an already-seen name is a no-op, so a point-free ctor/extern used at N sites
-- lifts its (func …) exactly once.
export
addLiftedNamed : Prog -> String -> WasmShape -> List String -> Unit
addLiftedNamed prog name shape def =
  let emit = progEmit prog
  if omHasKey name !emit.liftedDefinitionNames then
    ()
  else
    emit.liftedDefinitionNames := omInsert name () !emit.liftedDefinitionNames
    addLifted prog name shape def

-- the instructions after a closure's arity and captures that make its cell
export
closNewW : Prog -> String -> Int -> Int -> List String
closNewW prog lamName arity captures =
  noteClosureMadeW (progEmit prog) arity
  [
    "array.new_fixed $argarr " ++ intToString captures,
    refFuncW prog lamName,
    "struct.new $" ++ WC.closTypeName arity,
  ]

-- whether a top-level fn needs its closure wrapper. The pre-emission program-index
-- build scans value positions once and stores the immutable membership set in this
-- Prog's invocation-private index; lookup is O(log n) with no ambient authority.
-- Never in raw mode: a raw program declares no closure types, and the demand
-- planner routes every genuine value use of a function to ref mode.  The scan
-- behind the index does not see match-arm binders, so in raw mode a hit can only
-- be such a local shadowing the function's name, whose wrapper would reference
-- the undeclared `$codety`.
export
needsClosWrapper : Prog -> String -> Bool
needsClosWrapper prog name =
  not (rawProgramW prog) && omHasKey name (progIndex prog).fnValues

-- the closure wrapper for a top-level fn: `$mdk_w_<name>` is a $codety that unpacks
-- the args array and calls $name; `$name__clos` is built at each value
-- ref.  Here we emit only the wrapper CODE function; the $clos struct is built inline
-- at the value-reference site (emitVarRef) so partial application threads its arity.
export
emitFnClosWrapper : Prog -> String -> Int -> List String
emitFnClosWrapper prog name arity =
  let wrapper = "$" ++ wrapperW name
  noteFuncRef prog wrapper
  defineFnW prog wrapper (codeShapeW arity)
  closWrapperLines wrapper (callFnW prog CallTailW (userFnW name) arity) arity

-- The define [fnSym] of [arity] parameters as a closure value: a lifted `$codety`
-- wrapper that unpacks its argument array into the define's parameters.
export
defineClosureW : Prog -> String -> Int -> List String
defineClosureW prog fnSym arity =
  let wrapper =
    "$"
      ++ WN.wasmName (WN.WGenerated WN.WLambda "" (freshLamId (progEmit prog)))
  noteFuncRef prog wrapper
  addLifted
    prog
    wrapper
    (codeShapeW arity)
    (closWrapperLines wrapper (callFnW prog CallTailW fnSym arity) arity)
  wConstClos prog wrapper arity

-- Lift the closure code function [name] of [arity] parameters once.
export
liftCodeW : Prog -> String -> Int -> (Unit -> List String) -> Unit
liftCodeW prog name arity lines = liftOnceW prog name (codeShapeW arity) lines

-- Lift the function [name] of [shape] once; [lines] are built only then.
export
liftOnceW : Prog -> String -> WasmShape -> (Unit -> List String) -> Unit
liftOnceW prog name shape lines =
  noteFuncRef prog name
  if omHasKey name !(progEmit prog).liftedDefinitionNames then
    ()
  else
    addLiftedNamed prog name shape (lines ())
# DESUGAR
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseAlias ("backend" "wasm_closures") "WC"))
(DUse false (UseGroup ("support" "ordmap") ((mem "omHasKey" false) (mem "omInsert" false))))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "WasmShape" true))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "userFnW" false) (mem "wrapperW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_params") ((mem "closWrapperLines" false) (mem "codeShapeW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_state") ((mem "WasmEmit" true) (mem "freshLamId" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "Prog" true) (mem "WasmProgramIndex" true) (mem "progEmit" false) (mem "progIndex" false) (mem "progUseClos" false) (mem "rawProgramW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_registry") ((mem "defineFnW" false) (mem "noteClosureMadeW" false) (mem "noteFuncRef" false) (mem "refFuncW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_calls") ((mem "CallEndW" true) (mem "callFnW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_constants") ((mem "wConstClos" false))))
(DTypeSig true "addLifted" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "WasmShape") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "addLifted" ((PVar "prog") (PVar "name") (PVar "shape") (PVar "def")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "progEmit") (EVar "prog"))) (DoLet false false PWild (EIf (EApp (EVar "progUseClos") (EVar "prog")) (EApp (EApp (EApp (EVar "defineFnW") (EVar "prog")) (EVar "name")) (EVar "shape")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "liftedDefinitions")) (EBinOp "::" (EVar "def") (EUnOp "!" (EFieldAccess (EVar "emit") "liftedDefinitions")))))))
(DTypeSig true "addLiftedNamed" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "WasmShape") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "addLiftedNamed" ((PVar "prog") (PVar "name") (PVar "shape") (PVar "def")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "progEmit") (EVar "prog"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "emit") "liftedDefinitionNames"))) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "liftedDefinitionNames")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EUnOp "!" (EFieldAccess (EVar "emit") "liftedDefinitionNames"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "addLifted") (EVar "prog")) (EVar "name")) (EVar "shape")) (EVar "def"))))))))
(DTypeSig true "closNewW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "closNewW" ((PVar "prog") (PVar "lamName") (PVar "arity") (PVar "captures")) (EBlock (DoExpr (EApp (EApp (EVar "noteClosureMadeW") (EApp (EVar "progEmit") (EVar "prog"))) (EVar "arity"))) (DoExpr (EListLit (EBinOp "++" (ELit (LString "array.new_fixed $argarr ")) (EApp (EVar "intToString") (EVar "captures"))) (EApp (EApp (EVar "refFuncW") (EVar "prog")) (EVar "lamName")) (EBinOp "++" (ELit (LString "struct.new $")) (EApp (EVar "WC.closTypeName") (EVar "arity")))))))
(DTypeSig true "needsClosWrapper" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "needsClosWrapper" ((PVar "prog") (PVar "name")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "rawProgramW") (EVar "prog"))) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "fnValues"))))
(DTypeSig true "emitFnClosWrapper" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitFnClosWrapper" ((PVar "prog") (PVar "name") (PVar "arity")) (EBlock (DoLet false false (PVar "wrapper") (EBinOp "++" (ELit (LString "$")) (EApp (EVar "wrapperW") (EVar "name")))) (DoExpr (EApp (EApp (EVar "noteFuncRef") (EVar "prog")) (EVar "wrapper"))) (DoExpr (EApp (EApp (EApp (EVar "defineFnW") (EVar "prog")) (EVar "wrapper")) (EApp (EVar "codeShapeW") (EVar "arity")))) (DoExpr (EApp (EApp (EApp (EVar "closWrapperLines") (EVar "wrapper")) (EApp (EApp (EApp (EApp (EVar "callFnW") (EVar "prog")) (EVar "CallTailW")) (EApp (EVar "userFnW") (EVar "name"))) (EVar "arity"))) (EVar "arity")))))
(DTypeSig true "defineClosureW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "defineClosureW" ((PVar "prog") (PVar "fnSym") (PVar "arity")) (EBlock (DoLet false false (PVar "wrapper") (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EApp (EApp (EVar "WN.WGenerated") (EVar "WN.WLambda")) (ELit (LString ""))) (EApp (EVar "freshLamId") (EApp (EVar "progEmit") (EVar "prog"))))))) (DoExpr (EApp (EApp (EVar "noteFuncRef") (EVar "prog")) (EVar "wrapper"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "addLifted") (EVar "prog")) (EVar "wrapper")) (EApp (EVar "codeShapeW") (EVar "arity"))) (EApp (EApp (EApp (EVar "closWrapperLines") (EVar "wrapper")) (EApp (EApp (EApp (EApp (EVar "callFnW") (EVar "prog")) (EVar "CallTailW")) (EVar "fnSym")) (EVar "arity"))) (EVar "arity")))) (DoExpr (EApp (EApp (EApp (EVar "wConstClos") (EVar "prog")) (EVar "wrapper")) (EVar "arity")))))
(DTypeSig true "liftCodeW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Unit"))))))
(DFunDef false "liftCodeW" ((PVar "prog") (PVar "name") (PVar "arity") (PVar "lines")) (EApp (EApp (EApp (EApp (EVar "liftOnceW") (EVar "prog")) (EVar "name")) (EApp (EVar "codeShapeW") (EVar "arity"))) (EVar "lines")))
(DTypeSig true "liftOnceW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "WasmShape") (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Unit"))))))
(DFunDef false "liftOnceW" ((PVar "prog") (PVar "name") (PVar "shape") (PVar "lines")) (EBlock (DoExpr (EApp (EApp (EVar "noteFuncRef") (EVar "prog")) (EVar "name"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EUnOp "!" (EFieldAccess (EApp (EVar "progEmit") (EVar "prog")) "liftedDefinitionNames"))) (ELit LUnit) (EApp (EApp (EApp (EApp (EVar "addLiftedNamed") (EVar "prog")) (EVar "name")) (EVar "shape")) (EApp (EVar "lines") (ELit LUnit)))))))
# MARK
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseAlias ("backend" "wasm_closures") "WC"))
(DUse false (UseGroup ("support" "ordmap") ((mem "omHasKey" false) (mem "omInsert" false))))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "WasmShape" true))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "userFnW" false) (mem "wrapperW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_params") ((mem "closWrapperLines" false) (mem "codeShapeW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_state") ((mem "WasmEmit" true) (mem "freshLamId" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "Prog" true) (mem "WasmProgramIndex" true) (mem "progEmit" false) (mem "progIndex" false) (mem "progUseClos" false) (mem "rawProgramW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_registry") ((mem "defineFnW" false) (mem "noteClosureMadeW" false) (mem "noteFuncRef" false) (mem "refFuncW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_calls") ((mem "CallEndW" true) (mem "callFnW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_constants") ((mem "wConstClos" false))))
(DTypeSig true "addLifted" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "WasmShape") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "addLifted" ((PVar "prog") (PVar "name") (PVar "shape") (PVar "def")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "progEmit") (EVar "prog"))) (DoLet false false PWild (EIf (EApp (EVar "progUseClos") (EVar "prog")) (EApp (EApp (EApp (EVar "defineFnW") (EVar "prog")) (EVar "name")) (EVar "shape")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "liftedDefinitions")) (EBinOp "::" (EVar "def") (EUnOp "!" (EFieldAccess (EVar "emit") "liftedDefinitions")))))))
(DTypeSig true "addLiftedNamed" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "WasmShape") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "addLiftedNamed" ((PVar "prog") (PVar "name") (PVar "shape") (PVar "def")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "progEmit") (EVar "prog"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "emit") "liftedDefinitionNames"))) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "liftedDefinitionNames")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EUnOp "!" (EFieldAccess (EVar "emit") "liftedDefinitionNames"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "addLifted") (EVar "prog")) (EVar "name")) (EVar "shape")) (EVar "def"))))))))
(DTypeSig true "closNewW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "closNewW" ((PVar "prog") (PVar "lamName") (PVar "arity") (PVar "captures")) (EBlock (DoExpr (EApp (EApp (EVar "noteClosureMadeW") (EApp (EVar "progEmit") (EVar "prog"))) (EVar "arity"))) (DoExpr (EListLit (EBinOp "++" (ELit (LString "array.new_fixed $argarr ")) (EApp (EVar "intToString") (EVar "captures"))) (EApp (EApp (EVar "refFuncW") (EVar "prog")) (EVar "lamName")) (EBinOp "++" (ELit (LString "struct.new $")) (EApp (EVar "WC.closTypeName") (EVar "arity")))))))
(DTypeSig true "needsClosWrapper" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "needsClosWrapper" ((PVar "prog") (PVar "name")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "rawProgramW") (EVar "prog"))) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "fnValues"))))
(DTypeSig true "emitFnClosWrapper" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitFnClosWrapper" ((PVar "prog") (PVar "name") (PVar "arity")) (EBlock (DoLet false false (PVar "wrapper") (EBinOp "++" (ELit (LString "$")) (EApp (EVar "wrapperW") (EVar "name")))) (DoExpr (EApp (EApp (EVar "noteFuncRef") (EVar "prog")) (EVar "wrapper"))) (DoExpr (EApp (EApp (EApp (EVar "defineFnW") (EVar "prog")) (EVar "wrapper")) (EApp (EVar "codeShapeW") (EVar "arity")))) (DoExpr (EApp (EApp (EApp (EVar "closWrapperLines") (EVar "wrapper")) (EApp (EApp (EApp (EApp (EVar "callFnW") (EVar "prog")) (EVar "CallTailW")) (EApp (EVar "userFnW") (EVar "name"))) (EVar "arity"))) (EVar "arity")))))
(DTypeSig true "defineClosureW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "defineClosureW" ((PVar "prog") (PVar "fnSym") (PVar "arity")) (EBlock (DoLet false false (PVar "wrapper") (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EApp (EApp (EVar "WN.WGenerated") (EVar "WN.WLambda")) (ELit (LString ""))) (EApp (EVar "freshLamId") (EApp (EVar "progEmit") (EVar "prog"))))))) (DoExpr (EApp (EApp (EVar "noteFuncRef") (EVar "prog")) (EVar "wrapper"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "addLifted") (EVar "prog")) (EVar "wrapper")) (EApp (EVar "codeShapeW") (EVar "arity"))) (EApp (EApp (EApp (EVar "closWrapperLines") (EVar "wrapper")) (EApp (EApp (EApp (EApp (EVar "callFnW") (EVar "prog")) (EVar "CallTailW")) (EVar "fnSym")) (EVar "arity"))) (EVar "arity")))) (DoExpr (EApp (EApp (EApp (EVar "wConstClos") (EVar "prog")) (EVar "wrapper")) (EVar "arity")))))
(DTypeSig true "liftCodeW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Unit"))))))
(DFunDef false "liftCodeW" ((PVar "prog") (PVar "name") (PVar "arity") (PVar "lines")) (EApp (EApp (EApp (EApp (EVar "liftOnceW") (EVar "prog")) (EVar "name")) (EApp (EVar "codeShapeW") (EVar "arity"))) (EVar "lines")))
(DTypeSig true "liftOnceW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "WasmShape") (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Unit"))))))
(DFunDef false "liftOnceW" ((PVar "prog") (PVar "name") (PVar "shape") (PVar "lines")) (EBlock (DoExpr (EApp (EApp (EVar "noteFuncRef") (EVar "prog")) (EVar "name"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EUnOp "!" (EFieldAccess (EApp (EVar "progEmit") (EVar "prog")) "liftedDefinitionNames"))) (ELit LUnit) (EApp (EApp (EApp (EApp (EVar "addLiftedNamed") (EVar "prog")) (EVar "name")) (EVar "shape")) (EApp (EVar "lines") (ELit LUnit)))))))
