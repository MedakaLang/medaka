# META
source_lines=93
stages=DESUGAR,MARK
# SOURCE
-- The pieces of a destination-passing loop that both its header and its leaves name:
-- parameter slots, block labels, and the spine of a grouped tail call.

import backend.llvm_emit_cells.{allocCellOf}
import backend.llvm_emit_sigs.{definedArity, isKnownFn, canonFnName}
import backend.llvm_emit_state.{Emit}
import backend.llvm_emit_text.{freshReg, emit}
import backend.trmc_analysis.{FnHooks(..), dispSpineParts}
import frontend.ast.{Addr(..), Route}
import ir.core_ir.{CExpr(..)}
import support.symbol_encoding.{encodeComponent}
import support.util.{contains, listLen}

export
gDispIsFn : Emit -> String -> Bool
gDispIsFn e n = isKnownFn e n

-- a top-level function's parameter count, or -1 when [n] names no function: the
-- contract of wasm's `fnParamCountW` for the shared dispatch-group detection.  A
-- 0-when-unknown lookup would let a 0-arg call "saturate".
export
gDispFnArity : Emit -> String -> Int
gDispFnArity e n =
  if isKnownFn e n then
    optionOr (0 - 1) (definedArity e (CVar n AGlobal))
  else
    0 - 1

-- Write one cell of the list or constructor chain a loop builds: allocate it with its
-- header [tag] and the fields before the self-call's, store it where the destination
-- points, and make its own self-call field [selfIdx] the next destination.  That
-- field is 0 until then, a word the collector does not follow.
export
emitDestCell : Emit -> String -> Int -> List String -> Int -> Unit
emitDestCell e destSlot tag leadVals selfIdx =
  let (cell, word) = allocCellOf e tag (listLen leadVals + 1) leadVals
  let d = freshReg e
  emit e "  \{d} = load ptr, ptr \{destSlot}"
  emit e "  store i64 \{word}, ptr \{d}"
  let next = freshReg e
  emit
    e
    "  \{next} = getelementptr i8, ptr \{cell}, i64 \{intToString (8 * (selfIdx + 1))}"
  emit e "  store i64 0, ptr \{next}"
  emit e "  store ptr \{next}, ptr \{destSlot}"

-- store the recomputed arg operands back into the loop's mutable param slots.
export
trmcStoreParamSlots : Emit -> List String -> List String -> Unit
trmcStoreParamSlots _ [] _ = ()
trmcStoreParamSlots _ _ [] = ()
trmcStoreParamSlots e (slot :: slots) (op :: ops) =
  emit e "  store i64 \{op}, ptr \{slot}"
  trmcStoreParamSlots e slots ops

-- A dispatch group is a family of functions that tail-call each other, reached from
-- one root, whose list spines end in calls of members (`trmc_analysis` finds them).
-- LLVM's `musttail` wants equal prototypes, so the whole group is one define for the
-- root, and one more for each entry member that starts at that member's block:
--   * a member is a labelled block, its body emitted by the ordinary clause code
--     under `e.gDispCtx`;
--   * a tail call of a member stores its arguments into the shared parameter slots
--     and branches to its block;
--   * the destination is a local slot, so a nested call of the root has its own;
--   * a spine links its cells into the destination in source order before it
--     branches; a base leaf stores its value and exits.
-- A member that is not an entry has no define of its own.

-- the member's basic-block label inside the group define (member names are
-- unique within a group; LLVM labels are function-scoped, so two groups may
-- reuse the scheme).  The name is encoded: a local member's name carries its
-- module's key, which may be a file path, and `/` is not an LLVM label character.
export
gDispLabel : String -> String
gDispLabel m = "gdisp_" ++ encodeComponent m

-- the shared spine classifier, closed over this emitter's hooks (identical to
-- what the detection ran, so emit and detection agree leaf-by-leaf).
export
gDispSpine : Emit ->
  List String ->
  CExpr ->
  Option (List CExpr, String, List Route, List CExpr)
gDispSpine e members ex =
  dispSpineParts (gDispHooks e) (f => contains f members) ex

export
gDispHooks : Emit -> FnHooks
gDispHooks e = FnHooks {
  canonical = canonFnName e,
  isFn = gDispIsFn e,
  arityOf = gDispFnArity e,
}
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_emit_cells") ((mem "allocCellOf" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sigs") ((mem "definedArity" false) (mem "isKnownFn" false) (mem "canonFnName" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "freshReg" false) (mem "emit" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "FnHooks" true) (mem "dispSpineParts" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "Route" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodeComponent" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "listLen" false))))
(DTypeSig true "gDispIsFn" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "gDispIsFn" ((PVar "e") (PVar "n")) (EApp (EApp (EVar "isKnownFn") (EVar "e")) (EVar "n")))
(DTypeSig true "gDispFnArity" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "gDispFnArity" ((PVar "e") (PVar "n")) (EIf (EApp (EApp (EVar "isKnownFn") (EVar "e")) (EVar "n")) (EApp (EApp (EVar "optionOr") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EApp (EVar "definedArity") (EVar "e")) (EApp (EApp (EVar "CVar") (EVar "n")) (EVar "AGlobal")))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))))
(DTypeSig true "emitDestCell" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "Unit")))))))
(DFunDef false "emitDestCell" ((PVar "e") (PVar "destSlot") (PVar "tag") (PVar "leadVals") (PVar "selfIdx")) (EBlock (DoLet false false (PTuple (PVar "cell") (PVar "word")) (EApp (EApp (EApp (EApp (EVar "allocCellOf") (EVar "e")) (EVar "tag")) (EBinOp "+" (EApp (EVar "listLen") (EVar "leadVals")) (ELit (LInt 1)))) (EVar "leadVals"))) (DoLet false false (PVar "d") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString " = load ptr, ptr "))) (EApp (EVar "$core.display") (EVar "destSlot"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString ""))))) (DoLet false false (PVar "next") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "next"))) (ELit (LString " = getelementptr i8, ptr "))) (EApp (EVar "$core.display") (EVar "cell"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "*" (ELit (LInt 8)) (EBinOp "+" (EVar "selfIdx") (ELit (LInt 1))))))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 0, ptr ")) (EApp (EVar "$core.display") (EVar "next"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store ptr ")) (EApp (EVar "$core.display") (EVar "next"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "destSlot"))) (ELit (LString "")))))))
(DTypeSig true "trmcStoreParamSlots" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "trmcStoreParamSlots" (PWild (PList) PWild) (ELit LUnit))
(DFunDef false "trmcStoreParamSlots" (PWild PWild (PList)) (ELit LUnit))
(DFunDef false "trmcStoreParamSlots" ((PVar "e") (PCons (PVar "slot") (PVar "slots")) (PCons (PVar "op") (PVar "ops"))) (EBlock (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "op"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EVar "trmcStoreParamSlots") (EVar "e")) (EVar "slots")) (EVar "ops")))))
(DTypeSig true "gDispLabel" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "gDispLabel" ((PVar "m")) (EBinOp "++" (ELit (LString "gdisp_")) (EApp (EVar "encodeComponent") (EVar "m"))))
(DTypeSig true "gDispSpine" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "String") (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "CExpr"))))))))
(DFunDef false "gDispSpine" ((PVar "e") (PVar "members") (PVar "ex")) (EApp (EApp (EApp (EVar "dispSpineParts") (EApp (EVar "gDispHooks") (EVar "e"))) (ELam ((PVar "f")) (EApp (EApp (EVar "contains") (EVar "f")) (EVar "members")))) (EVar "ex")))
(DTypeSig true "gDispHooks" (TyFun (TyCon "Emit") (TyCon "FnHooks")))
(DFunDef false "gDispHooks" ((PVar "e")) (ERecordCreate "FnHooks" ((fa "canonical" (EApp (EVar "canonFnName") (EVar "e"))) (fa "isFn" (EApp (EVar "gDispIsFn") (EVar "e"))) (fa "arityOf" (EApp (EVar "gDispFnArity") (EVar "e"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_emit_cells") ((mem "allocCellOf" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sigs") ((mem "definedArity" false) (mem "isKnownFn" false) (mem "canonFnName" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "freshReg" false) (mem "emit" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "FnHooks" true) (mem "dispSpineParts" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "Route" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodeComponent" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "listLen" false))))
(DTypeSig true "gDispIsFn" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "gDispIsFn" ((PVar "e") (PVar "n")) (EApp (EApp (EVar "isKnownFn") (EVar "e")) (EVar "n")))
(DTypeSig true "gDispFnArity" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "gDispFnArity" ((PVar "e") (PVar "n")) (EIf (EApp (EApp (EVar "isKnownFn") (EVar "e")) (EVar "n")) (EApp (EApp (EVar "optionOr") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EApp (EVar "definedArity") (EVar "e")) (EApp (EApp (EVar "CVar") (EVar "n")) (EVar "AGlobal")))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))))
(DTypeSig true "emitDestCell" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "Unit")))))))
(DFunDef false "emitDestCell" ((PVar "e") (PVar "destSlot") (PVar "tag") (PVar "leadVals") (PVar "selfIdx")) (EBlock (DoLet false false (PTuple (PVar "cell") (PVar "word")) (EApp (EApp (EApp (EApp (EVar "allocCellOf") (EVar "e")) (EVar "tag")) (EBinOp "+" (EApp (EVar "listLen") (EVar "leadVals")) (ELit (LInt 1)))) (EVar "leadVals"))) (DoLet false false (PVar "d") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString " = load ptr, ptr "))) (EApp (EVar "$core.display") (EVar "destSlot"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString ""))))) (DoLet false false (PVar "next") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "next"))) (ELit (LString " = getelementptr i8, ptr "))) (EApp (EVar "$core.display") (EVar "cell"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "*" (ELit (LInt 8)) (EBinOp "+" (EVar "selfIdx") (ELit (LInt 1))))))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 0, ptr ")) (EApp (EVar "$core.display") (EVar "next"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store ptr ")) (EApp (EVar "$core.display") (EVar "next"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "destSlot"))) (ELit (LString "")))))))
(DTypeSig true "trmcStoreParamSlots" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "trmcStoreParamSlots" (PWild (PList) PWild) (ELit LUnit))
(DFunDef false "trmcStoreParamSlots" (PWild PWild (PList)) (ELit LUnit))
(DFunDef false "trmcStoreParamSlots" ((PVar "e") (PCons (PVar "slot") (PVar "slots")) (PCons (PVar "op") (PVar "ops"))) (EBlock (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "op"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EVar "trmcStoreParamSlots") (EVar "e")) (EVar "slots")) (EVar "ops")))))
(DTypeSig true "gDispLabel" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "gDispLabel" ((PVar "m")) (EBinOp "++" (ELit (LString "gdisp_")) (EApp (EVar "encodeComponent") (EVar "m"))))
(DTypeSig true "gDispSpine" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "String") (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "CExpr"))))))))
(DFunDef false "gDispSpine" ((PVar "e") (PVar "members") (PVar "ex")) (EApp (EApp (EApp (EVar "dispSpineParts") (EApp (EVar "gDispHooks") (EVar "e"))) (ELam ((PVar "f")) (EApp (EApp (EVar "contains") (EVar "f")) (EVar "members")))) (EVar "ex")))
(DTypeSig true "gDispHooks" (TyFun (TyCon "Emit") (TyCon "FnHooks")))
(DFunDef false "gDispHooks" ((PVar "e")) (ERecordCreate "FnHooks" ((fa "canonical" (EApp (EVar "canonFnName") (EVar "e"))) (fa "isFn" (EApp (EVar "gDispIsFn") (EVar "e"))) (fa "arityOf" (EApp (EVar "gDispFnArity") (EVar "e"))))))
