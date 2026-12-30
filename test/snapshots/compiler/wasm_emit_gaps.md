# META
source_lines=110
stages=DESUGAR,MARK
# SOURCE
-- What the emitter does at a node it cannot lower: stop, or in record mode log the
-- reason and go on with a placeholder.

import backend.emit_target.{Backend(..)}
import frontend.ast.{Lit(..), Pat(..)}
import ir.core_ir.{CExpr(..)}
import backend.core_validate.{unrefusedExternMessage}
import backend.wasm_emit_state.{WGapMode(..), WasmEmit(..)}
import backend.wasm_emit_prog.{FnCtx(..), Prog(..), progEmit, progFnCtx}

-- An event of the gap log: what the census binding of [prog] could not be lowered
-- for.
noteGapW : Prog -> String -> Unit
noteGapW prog reason =
  noteGapAtW (progEmit prog) (progFnCtx prog).censusBinding reason

export
noteGapAtW : WasmEmit -> String -> String -> Unit
noteGapAtW emit binding reason =
  emit.gapLog := "\{binding}\t\{reason}" :: !emit.gapLog

-- A construct this emitter has no lowering for: strict mode stops; record mode logs
-- the reason and goes on with [placeholder].
export
gapOr : Prog -> String -> a -> a
gapOr prog reason placeholder = match (progEmit prog).gapMode
  WGapRecord =>
    noteGapW prog reason
    placeholder
  WGapStrict => gap reason

-- What the emitter cannot verify it does not say: `gap` claims the lowering of a
-- construct is unwritten, which holds where a match over node, operator, extern or head
-- shapes has no arm for one.  A name, dictionary, instance, slot, constructor or arm
-- that a table does not hold, and an operand count or value representation the caller
-- should not have passed, have their cause in what built the input as often as here (an
-- interface method is a bare unbound name on a path that skips the typechecker), so
-- `missOr` reports what was observed, without the prefix.
export
missOr : Prog -> String -> a -> a
missOr prog reason placeholder = match (progEmit prog).gapMode
  WGapRecord =>
    noteGapW prog reason
    placeholder
  WGapStrict => panic reason

-- `gapOr` and `missOr` where instructions are wanted: none
export
gapLP : Prog -> String -> List String
gapLP prog reason = gapOr prog reason []

export
missLP : Prog -> String -> List String
missLP prog reason = missOr prog reason []

-- The fallthrough for a runtime extern wasm does not lower.  The extern check
-- (`refuseUnprovidedExternsW`) has already refused it in strict mode and
-- recorded it in record mode, so record mode adds no second event, and strict
-- mode reaching here means the two disagree about which references are free.
export
unprovidedExternW : WasmEmit -> String -> List String
unprovidedExternW emit name = match emit.gapMode
  WGapRecord => []
  WGapStrict => panic (unrefusedExternMessage WasmBackend name)

-- a readable tag for the unsupported-node gap message.
export
ctag : CExpr -> String
ctag (CApp _ _ _) = "CApp (application)"
ctag (CLam _ _) = "CLam (lambda — W4)"
ctag (CMatch _ _) = "CMatch (ordered-arm match — needs the decision-tree form)"
ctag (CDecision _ _ _) = "CDecision (match)"
ctag (CTuple _) = "CTuple (W7)"
ctag (CList _) = "CList (W7)"
ctag (CArray _) = "CArray (W7)"
ctag (CRecord _ _) = "CRecord (W7)"
ctag (CFieldAccess _ _ _ _) = "CFieldAccess (W7)"
ctag (CRecordUpdate _ _ _) = "CRecordUpdate (W7)"
ctag (CVariantUpdate _ _ _) = "CVariantUpdate (W7)"
ctag (CRangeList _ _ _) = "CRangeList (W7)"
ctag (CRangeArray _ _ _) = "CRangeArray (W7)"
ctag (CMethod _ _) = "CMethod (dispatch — W5)"
ctag (CDict _ _) = "CDict (dispatch — W5)"
ctag (CLetGroup _ _) = "CLetGroup (where/let-group — W4)"
ctag (CStatic _) = "CStatic"
ctag _ = "?"

-- a readable tag for an unsupported pattern.
export
ptag : Pat -> String
ptag (PVar _ _ _) = "PVar"
ptag PWild = "PWild"
ptag (PLit (LInt _)) = "PLit-LInt"
ptag (PLit (LFloat _)) = "PLit-LFloat"
ptag (PLit (LString _)) = "PLit-LString"
ptag (PLit (LChar _)) = "PLit-LChar"
ptag (PLit (LBool _)) = "PLit-LBool"
ptag (PLit LUnit) = "PLit-LUnit"
ptag (PCon _ _ _) = "PCon"
ptag (PTuple _) = "PTuple (W7)"
ptag (PCons _ _) = "PCons (list — W7)"
ptag (PList _) = "PList (list — W7)"
ptag (PAs _ _ _ _) = "PAs"
ptag (PRng _ _ _) = "PRng"
ptag _ = "?"

-- a stop at a construct this emitter has no lowering for
export
gap : String -> a
gap msg = panic ("wasm_emit gap — " ++ msg)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Pat" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true))))
(DUse false (UseGroup ("backend" "core_validate") ((mem "unrefusedExternMessage" false))))
(DUse false (UseGroup ("backend" "wasm_emit_state") ((mem "WGapMode" true) (mem "WasmEmit" true))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "FnCtx" true) (mem "Prog" true) (mem "progEmit" false) (mem "progFnCtx" false))))
(DTypeSig false "noteGapW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "noteGapW" ((PVar "prog") (PVar "reason")) (EApp (EApp (EApp (EVar "noteGapAtW") (EApp (EVar "progEmit") (EVar "prog"))) (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "censusBinding")) (EVar "reason")))
(DTypeSig true "noteGapAtW" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "noteGapAtW" ((PVar "emit") (PVar "binding") (PVar "reason")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "gapLog")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "binding"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))) (EUnOp "!" (EFieldAccess (EVar "emit") "gapLog")))))
(DTypeSig true "gapOr" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "gapOr" ((PVar "prog") (PVar "reason") (PVar "placeholder")) (EMatch (EFieldAccess (EApp (EVar "progEmit") (EVar "prog")) "gapMode") (arm (PCon "WGapRecord") () (EBlock (DoExpr (EApp (EApp (EVar "noteGapW") (EVar "prog")) (EVar "reason"))) (DoExpr (EVar "placeholder")))) (arm (PCon "WGapStrict") () (EApp (EVar "gap") (EVar "reason")))))
(DTypeSig true "missOr" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "missOr" ((PVar "prog") (PVar "reason") (PVar "placeholder")) (EMatch (EFieldAccess (EApp (EVar "progEmit") (EVar "prog")) "gapMode") (arm (PCon "WGapRecord") () (EBlock (DoExpr (EApp (EApp (EVar "noteGapW") (EVar "prog")) (EVar "reason"))) (DoExpr (EVar "placeholder")))) (arm (PCon "WGapStrict") () (EApp (EVar "panic") (EVar "reason")))))
(DTypeSig true "gapLP" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "gapLP" ((PVar "prog") (PVar "reason")) (EApp (EApp (EApp (EVar "gapOr") (EVar "prog")) (EVar "reason")) (EListLit)))
(DTypeSig true "missLP" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "missLP" ((PVar "prog") (PVar "reason")) (EApp (EApp (EApp (EVar "missOr") (EVar "prog")) (EVar "reason")) (EListLit)))
(DTypeSig true "unprovidedExternW" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "unprovidedExternW" ((PVar "emit") (PVar "name")) (EMatch (EFieldAccess (EVar "emit") "gapMode") (arm (PCon "WGapRecord") () (EListLit)) (arm (PCon "WGapStrict") () (EApp (EVar "panic") (EApp (EApp (EVar "unrefusedExternMessage") (EVar "WasmBackend")) (EVar "name"))))))
(DTypeSig true "ctag" (TyFun (TyCon "CExpr") (TyCon "String")))
(DFunDef false "ctag" ((PCon "CApp" PWild PWild PWild)) (ELit (LString "CApp (application)")))
(DFunDef false "ctag" ((PCon "CLam" PWild PWild)) (ELit (LString "CLam (lambda — W4)")))
(DFunDef false "ctag" ((PCon "CMatch" PWild PWild)) (ELit (LString "CMatch (ordered-arm match — needs the decision-tree form)")))
(DFunDef false "ctag" ((PCon "CDecision" PWild PWild PWild)) (ELit (LString "CDecision (match)")))
(DFunDef false "ctag" ((PCon "CTuple" PWild)) (ELit (LString "CTuple (W7)")))
(DFunDef false "ctag" ((PCon "CList" PWild)) (ELit (LString "CList (W7)")))
(DFunDef false "ctag" ((PCon "CArray" PWild)) (ELit (LString "CArray (W7)")))
(DFunDef false "ctag" ((PCon "CRecord" PWild PWild)) (ELit (LString "CRecord (W7)")))
(DFunDef false "ctag" ((PCon "CFieldAccess" PWild PWild PWild PWild)) (ELit (LString "CFieldAccess (W7)")))
(DFunDef false "ctag" ((PCon "CRecordUpdate" PWild PWild PWild)) (ELit (LString "CRecordUpdate (W7)")))
(DFunDef false "ctag" ((PCon "CVariantUpdate" PWild PWild PWild)) (ELit (LString "CVariantUpdate (W7)")))
(DFunDef false "ctag" ((PCon "CRangeList" PWild PWild PWild)) (ELit (LString "CRangeList (W7)")))
(DFunDef false "ctag" ((PCon "CRangeArray" PWild PWild PWild)) (ELit (LString "CRangeArray (W7)")))
(DFunDef false "ctag" ((PCon "CMethod" PWild PWild)) (ELit (LString "CMethod (dispatch — W5)")))
(DFunDef false "ctag" ((PCon "CDict" PWild PWild)) (ELit (LString "CDict (dispatch — W5)")))
(DFunDef false "ctag" ((PCon "CLetGroup" PWild PWild)) (ELit (LString "CLetGroup (where/let-group — W4)")))
(DFunDef false "ctag" ((PCon "CStatic" PWild)) (ELit (LString "CStatic")))
(DFunDef false "ctag" (PWild) (ELit (LString "?")))
(DTypeSig true "ptag" (TyFun (TyCon "Pat") (TyCon "String")))
(DFunDef false "ptag" ((PCon "PVar" PWild PWild PWild)) (ELit (LString "PVar")))
(DFunDef false "ptag" ((PCon "PWild")) (ELit (LString "PWild")))
(DFunDef false "ptag" ((PCon "PLit" (PCon "LInt" PWild))) (ELit (LString "PLit-LInt")))
(DFunDef false "ptag" ((PCon "PLit" (PCon "LFloat" PWild))) (ELit (LString "PLit-LFloat")))
(DFunDef false "ptag" ((PCon "PLit" (PCon "LString" PWild))) (ELit (LString "PLit-LString")))
(DFunDef false "ptag" ((PCon "PLit" (PCon "LChar" PWild))) (ELit (LString "PLit-LChar")))
(DFunDef false "ptag" ((PCon "PLit" (PCon "LBool" PWild))) (ELit (LString "PLit-LBool")))
(DFunDef false "ptag" ((PCon "PLit" (PCon "LUnit"))) (ELit (LString "PLit-LUnit")))
(DFunDef false "ptag" ((PCon "PCon" PWild PWild PWild)) (ELit (LString "PCon")))
(DFunDef false "ptag" ((PCon "PTuple" PWild)) (ELit (LString "PTuple (W7)")))
(DFunDef false "ptag" ((PCon "PCons" PWild PWild)) (ELit (LString "PCons (list — W7)")))
(DFunDef false "ptag" ((PCon "PList" PWild)) (ELit (LString "PList (list — W7)")))
(DFunDef false "ptag" ((PCon "PAs" PWild PWild PWild PWild)) (ELit (LString "PAs")))
(DFunDef false "ptag" ((PCon "PRng" PWild PWild PWild)) (ELit (LString "PRng")))
(DFunDef false "ptag" (PWild) (ELit (LString "?")))
(DTypeSig true "gap" (TyFun (TyCon "String") (TyVar "a")))
(DFunDef false "gap" ((PVar "msg")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "wasm_emit gap — ")) (EVar "msg"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Pat" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true))))
(DUse false (UseGroup ("backend" "core_validate") ((mem "unrefusedExternMessage" false))))
(DUse false (UseGroup ("backend" "wasm_emit_state") ((mem "WGapMode" true) (mem "WasmEmit" true))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "FnCtx" true) (mem "Prog" true) (mem "progEmit" false) (mem "progFnCtx" false))))
(DTypeSig false "noteGapW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "noteGapW" ((PVar "prog") (PVar "reason")) (EApp (EApp (EApp (EVar "noteGapAtW") (EApp (EVar "progEmit") (EVar "prog"))) (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "censusBinding")) (EVar "reason")))
(DTypeSig true "noteGapAtW" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "noteGapAtW" ((PVar "emit") (PVar "binding") (PVar "reason")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "gapLog")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "binding"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))) (EUnOp "!" (EFieldAccess (EVar "emit") "gapLog")))))
(DTypeSig true "gapOr" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "gapOr" ((PVar "prog") (PVar "reason") (PVar "placeholder")) (EMatch (EFieldAccess (EApp (EVar "progEmit") (EVar "prog")) "gapMode") (arm (PCon "WGapRecord") () (EBlock (DoExpr (EApp (EApp (EVar "noteGapW") (EVar "prog")) (EVar "reason"))) (DoExpr (EVar "placeholder")))) (arm (PCon "WGapStrict") () (EApp (EVar "gap") (EVar "reason")))))
(DTypeSig true "missOr" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "missOr" ((PVar "prog") (PVar "reason") (PVar "placeholder")) (EMatch (EFieldAccess (EApp (EVar "progEmit") (EVar "prog")) "gapMode") (arm (PCon "WGapRecord") () (EBlock (DoExpr (EApp (EApp (EVar "noteGapW") (EVar "prog")) (EVar "reason"))) (DoExpr (EVar "placeholder")))) (arm (PCon "WGapStrict") () (EApp (EVar "panic") (EVar "reason")))))
(DTypeSig true "gapLP" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "gapLP" ((PVar "prog") (PVar "reason")) (EApp (EApp (EApp (EVar "gapOr") (EVar "prog")) (EVar "reason")) (EListLit)))
(DTypeSig true "missLP" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "missLP" ((PVar "prog") (PVar "reason")) (EApp (EApp (EApp (EVar "missOr") (EVar "prog")) (EVar "reason")) (EListLit)))
(DTypeSig true "unprovidedExternW" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "unprovidedExternW" ((PVar "emit") (PVar "name")) (EMatch (EFieldAccess (EVar "emit") "gapMode") (arm (PCon "WGapRecord") () (EListLit)) (arm (PCon "WGapStrict") () (EApp (EVar "panic") (EApp (EApp (EVar "unrefusedExternMessage") (EVar "WasmBackend")) (EVar "name"))))))
(DTypeSig true "ctag" (TyFun (TyCon "CExpr") (TyCon "String")))
(DFunDef false "ctag" ((PCon "CApp" PWild PWild PWild)) (ELit (LString "CApp (application)")))
(DFunDef false "ctag" ((PCon "CLam" PWild PWild)) (ELit (LString "CLam (lambda — W4)")))
(DFunDef false "ctag" ((PCon "CMatch" PWild PWild)) (ELit (LString "CMatch (ordered-arm match — needs the decision-tree form)")))
(DFunDef false "ctag" ((PCon "CDecision" PWild PWild PWild)) (ELit (LString "CDecision (match)")))
(DFunDef false "ctag" ((PCon "CTuple" PWild)) (ELit (LString "CTuple (W7)")))
(DFunDef false "ctag" ((PCon "CList" PWild)) (ELit (LString "CList (W7)")))
(DFunDef false "ctag" ((PCon "CArray" PWild)) (ELit (LString "CArray (W7)")))
(DFunDef false "ctag" ((PCon "CRecord" PWild PWild)) (ELit (LString "CRecord (W7)")))
(DFunDef false "ctag" ((PCon "CFieldAccess" PWild PWild PWild PWild)) (ELit (LString "CFieldAccess (W7)")))
(DFunDef false "ctag" ((PCon "CRecordUpdate" PWild PWild PWild)) (ELit (LString "CRecordUpdate (W7)")))
(DFunDef false "ctag" ((PCon "CVariantUpdate" PWild PWild PWild)) (ELit (LString "CVariantUpdate (W7)")))
(DFunDef false "ctag" ((PCon "CRangeList" PWild PWild PWild)) (ELit (LString "CRangeList (W7)")))
(DFunDef false "ctag" ((PCon "CRangeArray" PWild PWild PWild)) (ELit (LString "CRangeArray (W7)")))
(DFunDef false "ctag" ((PCon "CMethod" PWild PWild)) (ELit (LString "CMethod (dispatch — W5)")))
(DFunDef false "ctag" ((PCon "CDict" PWild PWild)) (ELit (LString "CDict (dispatch — W5)")))
(DFunDef false "ctag" ((PCon "CLetGroup" PWild PWild)) (ELit (LString "CLetGroup (where/let-group — W4)")))
(DFunDef false "ctag" ((PCon "CStatic" PWild)) (ELit (LString "CStatic")))
(DFunDef false "ctag" (PWild) (ELit (LString "?")))
(DTypeSig true "ptag" (TyFun (TyCon "Pat") (TyCon "String")))
(DFunDef false "ptag" ((PCon "PVar" PWild PWild PWild)) (ELit (LString "PVar")))
(DFunDef false "ptag" ((PCon "PWild")) (ELit (LString "PWild")))
(DFunDef false "ptag" ((PCon "PLit" (PCon "LInt" PWild))) (ELit (LString "PLit-LInt")))
(DFunDef false "ptag" ((PCon "PLit" (PCon "LFloat" PWild))) (ELit (LString "PLit-LFloat")))
(DFunDef false "ptag" ((PCon "PLit" (PCon "LString" PWild))) (ELit (LString "PLit-LString")))
(DFunDef false "ptag" ((PCon "PLit" (PCon "LChar" PWild))) (ELit (LString "PLit-LChar")))
(DFunDef false "ptag" ((PCon "PLit" (PCon "LBool" PWild))) (ELit (LString "PLit-LBool")))
(DFunDef false "ptag" ((PCon "PLit" (PCon "LUnit"))) (ELit (LString "PLit-LUnit")))
(DFunDef false "ptag" ((PCon "PCon" PWild PWild PWild)) (ELit (LString "PCon")))
(DFunDef false "ptag" ((PCon "PTuple" PWild)) (ELit (LString "PTuple (W7)")))
(DFunDef false "ptag" ((PCon "PCons" PWild PWild)) (ELit (LString "PCons (list — W7)")))
(DFunDef false "ptag" ((PCon "PList" PWild)) (ELit (LString "PList (list — W7)")))
(DFunDef false "ptag" ((PCon "PAs" PWild PWild PWild PWild)) (ELit (LString "PAs")))
(DFunDef false "ptag" ((PCon "PRng" PWild PWild PWild)) (ELit (LString "PRng")))
(DFunDef false "ptag" (PWild) (ELit (LString "?")))
(DTypeSig true "gap" (TyFun (TyCon "String") (TyVar "a")))
(DFunDef false "gap" ((PVar "msg")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "wasm_emit gap — ")) (EVar "msg"))))
