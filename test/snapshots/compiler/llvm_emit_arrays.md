# META
source_lines=88
stages=DESUGAR,MARK
# SOURCE
-- Array cells and list chains built from words already computed, and the indexed
-- load and store of a cell.

import backend.llvm_emit_calls.{rtLine, i64Ops}
import backend.llvm_emit_cells.{allocCellOf, emitCtorAlloc, emitStoreBarrier}
import backend.llvm_emit_ctors.{cellTag}
import backend.llvm_emit_literals.{emitConstDataCell}
import backend.llvm_emit_state.{Emit}
import backend.llvm_emit_text.{freshReg, emit}
import backend.llvm_emit_types.{LTy(..)}
import support.util.{reverseL}

-- allocate an array cell with a STATICALLY known element list; header = raw count.
export
emitArrayAlloc : Emit -> Int -> List String -> (String, LTy)
emitArrayAlloc e n fields = (snd (allocCellOf e n n fields), LTCon)

-- allocate an array cell with a DYNAMIC element count (for ranges and slices);
-- returns the raw ptr register (caller fills element fields).
export
emitArrayDynAlloc : Emit -> String -> String
emitArrayDynAlloc e len_raw =
  let p = freshReg e
  emit e (rtLine e p "ptr" "mdk_array_alloc" (i64Ops [len_raw]))
  p

-- load a cell field at a DYNAMIC index (offset = (idxRaw+1)*8).  Used for array index
-- and the array slice copy loop.
export
loadFieldDyn : Emit -> String -> String -> String
loadFieldDyn e ptrWord idxRaw =
  let p = freshReg e
  emit e "  \{p} = inttoptr i64 \{ptrWord} to ptr"
  let off1 = freshReg e
  emit e "  \{off1} = add i64 \{idxRaw}, 1"
  let off = freshReg e
  emit e "  \{off} = mul i64 \{off1}, 8"
  let fp = freshReg e
  emit e "  \{fp} = getelementptr i8, ptr \{p}, i64 \{off}"
  let f = freshReg e
  emit e "  \{f} = load i64, ptr \{fp}"
  f

-- store `val` (an i64 word) to element at dynamic index `idxRaw` of a boxed array.
-- mirrors loadFieldDyn verbatim, but ends with a store instead of a load.
export
storeFieldDyn : Emit -> String -> String -> String -> Unit
storeFieldDyn e ptrWord idxRaw val =
  let p = freshReg e
  emit e "  \{p} = inttoptr i64 \{ptrWord} to ptr"
  let off1 = freshReg e
  emit e "  \{off1} = add i64 \{idxRaw}, 1"
  let off = freshReg e
  emit e "  \{off} = mul i64 \{off1}, 8"
  let fp = freshReg e
  emit e "  \{fp} = getelementptr i8, ptr \{p}, i64 \{off}"
  emit e "  store i64 \{val}, ptr \{fp}"
  emitStoreBarrier e p val
  ()

-- runtime cons chain from already-emitted element words (back-to-front), IR-identical
-- to the original recursive emitList for the non-constant case.
export
emitRtList : Emit -> List String -> (String, LTy)
emitRtList e [] = emitCtorAlloc e "Nil" []
emitRtList e (w :: rest) =
  let (tw, _) = emitRtList e rest
  emitCtorAlloc e "Cons" [w, tw]

-- a list literal whose elements are ALL compile-time constants: build the cons spine
-- as a chain of `internal constant` module globals (one cell per element, tail = the
-- next cell's pointer-constant; the base is the Nil immediate) instead of allocating
-- N cons cells at every evaluation. `==` on lists is structural, so sharing/dedup is
-- value-safe. Deduped via the same constant-cell cache as dict witnesses.
export
emitConstList : Emit -> List String -> (String, LTy)
emitConstList e words =
  let nilImm = intToString (cellTag e "Nil" * 2 + 1)
  let head = emitConstListGo e (cellTag e "Cons") (reverseL words) nilImm
  (head, LTCon)

emitConstListGo : Emit -> Int -> List String -> String -> String
emitConstListGo e consTag xs0 tl0 = go xs0 tl0
  where
    go [] tl = tl
    go (w :: rest) tl =
      let cell = emitConstDataCell e consTag [w, tl]
      go rest cell
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "rtLine" false) (mem "i64Ops" false))))
(DUse false (UseGroup ("backend" "llvm_emit_cells") ((mem "allocCellOf" false) (mem "emitCtorAlloc" false) (mem "emitStoreBarrier" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ctors") ((mem "cellTag" false))))
(DUse false (UseGroup ("backend" "llvm_emit_literals") ((mem "emitConstDataCell" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "freshReg" false) (mem "emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DTypeSig true "emitArrayAlloc" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitArrayAlloc" ((PVar "e") (PVar "n") (PVar "fields")) (ETuple (EApp (EVar "snd") (EApp (EApp (EApp (EApp (EVar "allocCellOf") (EVar "e")) (EVar "n")) (EVar "n")) (EVar "fields"))) (EVar "LTCon")))
(DTypeSig true "emitArrayDynAlloc" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "emitArrayDynAlloc" ((PVar "e") (PVar "len_raw")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "p")) (ELit (LString "ptr"))) (ELit (LString "mdk_array_alloc"))) (EApp (EVar "i64Ops") (EListLit (EVar "len_raw")))))) (DoExpr (EVar "p"))))
(DTypeSig true "loadFieldDyn" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "loadFieldDyn" ((PVar "e") (PVar "ptrWord") (PVar "idxRaw")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " = inttoptr i64 "))) (EApp (EVar "$core.display") (EVar "ptrWord"))) (ELit (LString " to ptr"))))) (DoLet false false (PVar "off1") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "off1"))) (ELit (LString " = add i64 "))) (EApp (EVar "$core.display") (EVar "idxRaw"))) (ELit (LString ", 1"))))) (DoLet false false (PVar "off") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "off"))) (ELit (LString " = mul i64 "))) (EApp (EVar "$core.display") (EVar "off1"))) (ELit (LString ", 8"))))) (DoLet false false (PVar "fp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "fp"))) (ELit (LString " = getelementptr i8, ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EVar "off"))) (ELit (LString ""))))) (DoLet false false (PVar "f") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "fp"))) (ELit (LString ""))))) (DoExpr (EVar "f"))))
(DTypeSig true "storeFieldDyn" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "storeFieldDyn" ((PVar "e") (PVar "ptrWord") (PVar "idxRaw") (PVar "val")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " = inttoptr i64 "))) (EApp (EVar "$core.display") (EVar "ptrWord"))) (ELit (LString " to ptr"))))) (DoLet false false (PVar "off1") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "off1"))) (ELit (LString " = add i64 "))) (EApp (EVar "$core.display") (EVar "idxRaw"))) (ELit (LString ", 1"))))) (DoLet false false (PVar "off") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "off"))) (ELit (LString " = mul i64 "))) (EApp (EVar "$core.display") (EVar "off1"))) (ELit (LString ", 8"))))) (DoLet false false (PVar "fp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "fp"))) (ELit (LString " = getelementptr i8, ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EVar "off"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "val"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "fp"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EVar "emitStoreBarrier") (EVar "e")) (EVar "p")) (EVar "val"))) (DoExpr (ELit LUnit))))
(DTypeSig true "emitRtList" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "LTy")))))
(DFunDef false "emitRtList" ((PVar "e") (PList)) (EApp (EApp (EApp (EVar "emitCtorAlloc") (EVar "e")) (ELit (LString "Nil"))) (EListLit)))
(DFunDef false "emitRtList" ((PVar "e") (PCons (PVar "w") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "tw") PWild) (EApp (EApp (EVar "emitRtList") (EVar "e")) (EVar "rest"))) (DoExpr (EApp (EApp (EApp (EVar "emitCtorAlloc") (EVar "e")) (ELit (LString "Cons"))) (EListLit (EVar "w") (EVar "tw"))))))
(DTypeSig true "emitConstList" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "LTy")))))
(DFunDef false "emitConstList" ((PVar "e") (PVar "words")) (EBlock (DoLet false false (PVar "nilImm") (EApp (EVar "intToString") (EBinOp "+" (EBinOp "*" (EApp (EApp (EVar "cellTag") (EVar "e")) (ELit (LString "Nil"))) (ELit (LInt 2))) (ELit (LInt 1))))) (DoLet false false (PVar "head") (EApp (EApp (EApp (EApp (EVar "emitConstListGo") (EVar "e")) (EApp (EApp (EVar "cellTag") (EVar "e")) (ELit (LString "Cons")))) (EApp (EVar "reverseL") (EVar "words"))) (EVar "nilImm"))) (DoExpr (ETuple (EVar "head") (EVar "LTCon")))))
(DTypeSig false "emitConstListGo" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "emitConstListGo" ((PVar "e") (PVar "consTag") (PVar "xs0") (PVar "tl0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "tl")) (EVar "tl")) (clause ((PCons (PVar "w") (PVar "rest")) (PVar "tl")) (EBlock (DoLet false false (PVar "cell") (EApp (EApp (EApp (EVar "emitConstDataCell") (EVar "e")) (EVar "consTag")) (EListLit (EVar "w") (EVar "tl")))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EVar "cell"))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "tl0"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "rtLine" false) (mem "i64Ops" false))))
(DUse false (UseGroup ("backend" "llvm_emit_cells") ((mem "allocCellOf" false) (mem "emitCtorAlloc" false) (mem "emitStoreBarrier" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ctors") ((mem "cellTag" false))))
(DUse false (UseGroup ("backend" "llvm_emit_literals") ((mem "emitConstDataCell" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "freshReg" false) (mem "emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DTypeSig true "emitArrayAlloc" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitArrayAlloc" ((PVar "e") (PVar "n") (PVar "fields")) (ETuple (EApp (EVar "snd") (EApp (EApp (EApp (EApp (EVar "allocCellOf") (EVar "e")) (EVar "n")) (EVar "n")) (EVar "fields"))) (EVar "LTCon")))
(DTypeSig true "emitArrayDynAlloc" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "emitArrayDynAlloc" ((PVar "e") (PVar "len_raw")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "p")) (ELit (LString "ptr"))) (ELit (LString "mdk_array_alloc"))) (EApp (EVar "i64Ops") (EListLit (EVar "len_raw")))))) (DoExpr (EVar "p"))))
(DTypeSig true "loadFieldDyn" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "loadFieldDyn" ((PVar "e") (PVar "ptrWord") (PVar "idxRaw")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " = inttoptr i64 "))) (EApp (EVar "$core.display") (EVar "ptrWord"))) (ELit (LString " to ptr"))))) (DoLet false false (PVar "off1") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "off1"))) (ELit (LString " = add i64 "))) (EApp (EVar "$core.display") (EVar "idxRaw"))) (ELit (LString ", 1"))))) (DoLet false false (PVar "off") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "off"))) (ELit (LString " = mul i64 "))) (EApp (EVar "$core.display") (EVar "off1"))) (ELit (LString ", 8"))))) (DoLet false false (PVar "fp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "fp"))) (ELit (LString " = getelementptr i8, ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EVar "off"))) (ELit (LString ""))))) (DoLet false false (PVar "f") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "fp"))) (ELit (LString ""))))) (DoExpr (EVar "f"))))
(DTypeSig true "storeFieldDyn" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "storeFieldDyn" ((PVar "e") (PVar "ptrWord") (PVar "idxRaw") (PVar "val")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " = inttoptr i64 "))) (EApp (EVar "$core.display") (EVar "ptrWord"))) (ELit (LString " to ptr"))))) (DoLet false false (PVar "off1") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "off1"))) (ELit (LString " = add i64 "))) (EApp (EVar "$core.display") (EVar "idxRaw"))) (ELit (LString ", 1"))))) (DoLet false false (PVar "off") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "off"))) (ELit (LString " = mul i64 "))) (EApp (EVar "$core.display") (EVar "off1"))) (ELit (LString ", 8"))))) (DoLet false false (PVar "fp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "fp"))) (ELit (LString " = getelementptr i8, ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EVar "off"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "val"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "fp"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EVar "emitStoreBarrier") (EVar "e")) (EVar "p")) (EVar "val"))) (DoExpr (ELit LUnit))))
(DTypeSig true "emitRtList" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "LTy")))))
(DFunDef false "emitRtList" ((PVar "e") (PList)) (EApp (EApp (EApp (EVar "emitCtorAlloc") (EVar "e")) (ELit (LString "Nil"))) (EListLit)))
(DFunDef false "emitRtList" ((PVar "e") (PCons (PVar "w") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "tw") PWild) (EApp (EApp (EVar "emitRtList") (EVar "e")) (EVar "rest"))) (DoExpr (EApp (EApp (EApp (EVar "emitCtorAlloc") (EVar "e")) (ELit (LString "Cons"))) (EListLit (EVar "w") (EVar "tw"))))))
(DTypeSig true "emitConstList" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "LTy")))))
(DFunDef false "emitConstList" ((PVar "e") (PVar "words")) (EBlock (DoLet false false (PVar "nilImm") (EApp (EVar "intToString") (EBinOp "+" (EBinOp "*" (EApp (EApp (EVar "cellTag") (EVar "e")) (ELit (LString "Nil"))) (ELit (LInt 2))) (ELit (LInt 1))))) (DoLet false false (PVar "head") (EApp (EApp (EApp (EApp (EVar "emitConstListGo") (EVar "e")) (EApp (EApp (EVar "cellTag") (EVar "e")) (ELit (LString "Cons")))) (EApp (EVar "reverseL") (EVar "words"))) (EVar "nilImm"))) (DoExpr (ETuple (EVar "head") (EVar "LTCon")))))
(DTypeSig false "emitConstListGo" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "emitConstListGo" ((PVar "e") (PVar "consTag") (PVar "xs0") (PVar "tl0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "tl")) (EVar "tl")) (clause ((PCons (PVar "w") (PVar "rest")) (PVar "tl")) (EBlock (DoLet false false (PVar "cell") (EApp (EApp (EApp (EVar "emitConstDataCell") (EVar "e")) (EVar "consTag")) (EListLit (EVar "w") (EVar "tl")))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EVar "cell"))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "tl0"))))
