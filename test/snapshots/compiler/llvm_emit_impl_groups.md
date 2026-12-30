# META
source_lines=152
stages=DESUGAR,MARK
# SOURCE
-- The define of each impl group: one function for the clauses of a method at one
-- instance.

import backend.llvm_emit_calls.{wordProto}
import backend.llvm_emit_expr.{emitFnBody, emitTailClauseTree}
import backend.llvm_emit_impls.{
  foreignImplGroup, hiddenImplGroup, implGroupScope, implGroupOrigin
}
import backend.llvm_emit_params.{
  selfFnParamNames, implParamDecls, implParamEnvByPos, patPosTys, paramEnvByPos
}
import backend.llvm_emit_shapes.{firstClausePats, allClausesPVar, allPVar}
import backend.llvm_emit_slots.{defaultReceiverOf}
import backend.llvm_emit_state.{
  selfFnParamPositions, setCurImplSelfFns, clearCurImplSelfFns, gapU,
  TailDefine(..), Emit, ImplGroup(..)
}
import backend.llvm_emit_text.{
  setScope, beginDefine, emit, DefineSite(..), defineHeader, closeDefine,
  emitAsDeclares
}
import backend.llvm_emit_trmc.{tmcMarker, emitTrmcHeader, emitTrmcLoopBody}
import backend.llvm_emit_types.{RawKind(..)}
import backend.trmc_analysis.{isTrmcImpl}
import backend.trmc_analysis.{methodSelf}
import frontend.ast.{Lit(..), Pat, noDeclLoc}
import ir.core_ir.{CExpr(..), CImplEntry, ifaceWordOfKey}
import support.ordmap.{omEmpty}
import support.util.{listLen}

export
emitImpls : Emit -> List CImplEntry -> Unit
emitImpls e _ = emitGroups e !e.implGroups

emitGroups : Emit -> List ImplGroup -> Unit
emitGroups _ [] = ()
emitGroups e (g :: rest) =
  -- #2726: an impl group gets its OWN scope, not a module's.  Its module is not
  -- in the emitter's inputs at all — `DImpl.implOrigin` is the identity of the
  -- INTERFACE the impl names, not of the module that wrote the impl — and a
  -- per-group scope is in any case more local than any bucket it could share.
  setScope e (implGroupScope g)
  e.symOrigin := implGroupOrigin g
  -- PROGRAM half (issue #118): same treatment as a prelude fn bind — see emitFns.
  let _ =
    if foreignImplGroup e g then
      ()
    else if hiddenImplGroup e g then
      emitAsDeclares e (_ => emitGroup e g)
    else
      emitGroup e g
  emitGroups e rest

export
emitGroup : Emit -> ImplGroup -> Unit
emitGroup e g =
  e.defaultReceiver := defaultReceiverOf e g
  emitGroupDefine e g
  e.defaultReceiver := None

emitGroupDefine : Emit -> ImplGroup -> Unit
emitGroupDefine e (ImplGroup method tag key _ positions arity clauses fname) =
  let selfFnPos = selfFnParamPositions e (ifaceWordOfKey key) method
  setCurImplSelfFns e tag (selfFnParamNames clauses selfFnPos)
  if trmcImplTry e fname method tag key positions arity clauses then
    clearCurImplSelfFns e
    ()
  else
    let _ = beginDefine e
    defineHeader e TopLevelDefine fname (wordProto (implParamDecls arity 0))
    emit e "entry:"
    emitGroupBody e fname tag positions arity clauses
    clearCurImplSelfFns e
    closeDefine e
    emit e ""

-- Emit an impl group as a destination-passing loop when the plan says it is one
-- (`EmitPlan.trmc`), and say whether it was.  The method calls itself through its own
-- instance's route, so the loop's self is a `methodSelf`.
trmcImplTry : Emit ->
  String ->
  String ->
  String ->
  String ->
  List Int ->
  Int ->
  List (List Pat, CExpr) ->
  Bool
-- [key] is the instance's canonical key, the word its own self-calls route on;
-- [tag] is its head tag, which types the receiver slots.
trmcImplTry e fname method tag key positions arity clauses =
  let self = methodSelf method key (firstClausePats clauses)
  if isTrmcImpl e.trmc method key then
    let slotTys = patPosTys tag positions arity 0
    let (spats, sbody) = match clauses
      (ps, b) :: _ => (ps, b)
      [] => ([], CLit LUnit)
    let single = listLen clauses == 1 && allClausesPVar clauses
    tmcMarker e fname "trmc"
    emitTrmcHeader e fname arity ""
    emitTrmcLoopBody e self arity slotTys clauses single spats sbody noDeclLoc
    closeDefine e
    emit e ""
    True
  else
    False

emitGroupBody : Emit ->
  String ->
  String ->
  List Int ->
  Int ->
  List (List Pat, CExpr) ->
  Unit
emitGroupBody e fname _ _ 0 [([], body)] =
  emitFnBody e omEmpty (TailDefine fname 0 False RawWord) body
emitGroupBody e _fname _ _ 0 _ =
  gapU e "nullary impl group with more than one clause"
-- Fast path: single-clause all-PVar impl (e.g. `append xs ys = xs ++ ys`).
-- Build a typed env directly from param names × receiver type so that `++`/`::`
-- operands inherit the correct LTy (LTStr/LTCon) from the impl head tag.
-- The decision-tree path (emitClauseTree) loses this type info through the
-- tuple-scrutinee indirection, whose `aK` slots are typed LTInt → ++ gaps.
--
-- NOTE: this dispatch is written with `if`-EXPRESSIONS (not a guarded match arm)
-- so the emitter itself is self-compilable — the gap-tolerant bootstrap driver
-- cannot lower a guarded match arm (it inserts a `store 0` placeholder, see the
-- CTGuard arm of emitTree), which would silently blank this body in the native
-- emitter.  The IR produced is byte-identical to the guarded form; only the
-- source shape changes.  (The other compiler stages contain NO guarded matches
-- for the same reason.)
emitGroupBody e fname tag positions arity (clauses@[(pats, body)]) =
  if allPVar pats then
    let tyList = patPosTys tag positions (listLen pats) 0
    let env = paramEnvByPos pats tyList 0
    emitFnBody e env (TailDefine fname arity False RawWord) body
  else
    emitTailClauseTree
      e
      (implParamEnvByPos tag positions arity 0)
      (TailDefine fname arity False RawWord)
      arity
      clauses
      noDeclLoc
emitGroupBody e fname tag positions arity clauses =
  emitTailClauseTree
    e
    (implParamEnvByPos tag positions arity 0)
    (TailDefine fname arity False RawWord)
    arity
    clauses
    noDeclLoc
# DESUGAR
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "wordProto" false))))
(DUse false (UseGroup ("backend" "llvm_emit_expr") ((mem "emitFnBody" false) (mem "emitTailClauseTree" false))))
(DUse false (UseGroup ("backend" "llvm_emit_impls") ((mem "foreignImplGroup" false) (mem "hiddenImplGroup" false) (mem "implGroupScope" false) (mem "implGroupOrigin" false))))
(DUse false (UseGroup ("backend" "llvm_emit_params") ((mem "selfFnParamNames" false) (mem "implParamDecls" false) (mem "implParamEnvByPos" false) (mem "patPosTys" false) (mem "paramEnvByPos" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "firstClausePats" false) (mem "allClausesPVar" false) (mem "allPVar" false))))
(DUse false (UseGroup ("backend" "llvm_emit_slots") ((mem "defaultReceiverOf" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "selfFnParamPositions" false) (mem "setCurImplSelfFns" false) (mem "clearCurImplSelfFns" false) (mem "gapU" false) (mem "TailDefine" true) (mem "Emit" false) (mem "ImplGroup" true))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "setScope" false) (mem "beginDefine" false) (mem "emit" false) (mem "DefineSite" true) (mem "defineHeader" false) (mem "closeDefine" false) (mem "emitAsDeclares" false))))
(DUse false (UseGroup ("backend" "llvm_emit_trmc") ((mem "tmcMarker" false) (mem "emitTrmcHeader" false) (mem "emitTrmcLoopBody" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "RawKind" true))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "isTrmcImpl" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "methodSelf" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Pat" false) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CImplEntry" false) (mem "ifaceWordOfKey" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false))))
(DTypeSig true "emitImpls" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyCon "Unit"))))
(DFunDef false "emitImpls" ((PVar "e") PWild) (EApp (EApp (EVar "emitGroups") (EVar "e")) (EUnOp "!" (EFieldAccess (EVar "e") "implGroups"))))
(DTypeSig false "emitGroups" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "ImplGroup")) (TyCon "Unit"))))
(DFunDef false "emitGroups" (PWild (PList)) (ELit LUnit))
(DFunDef false "emitGroups" ((PVar "e") (PCons (PVar "g") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "setScope") (EVar "e")) (EApp (EVar "implGroupScope") (EVar "g")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "symOrigin")) (EApp (EVar "implGroupOrigin") (EVar "g")))) (DoLet false false PWild (EIf (EApp (EApp (EVar "foreignImplGroup") (EVar "e")) (EVar "g")) (ELit LUnit) (EIf (EApp (EApp (EVar "hiddenImplGroup") (EVar "e")) (EVar "g")) (EApp (EApp (EVar "emitAsDeclares") (EVar "e")) (ELam (PWild) (EApp (EApp (EVar "emitGroup") (EVar "e")) (EVar "g")))) (EApp (EApp (EVar "emitGroup") (EVar "e")) (EVar "g"))))) (DoExpr (EApp (EApp (EVar "emitGroups") (EVar "e")) (EVar "rest")))))
(DTypeSig true "emitGroup" (TyFun (TyCon "Emit") (TyFun (TyCon "ImplGroup") (TyCon "Unit"))))
(DFunDef false "emitGroup" ((PVar "e") (PVar "g")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "defaultReceiver")) (EApp (EApp (EVar "defaultReceiverOf") (EVar "e")) (EVar "g")))) (DoExpr (EApp (EApp (EVar "emitGroupDefine") (EVar "e")) (EVar "g"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "defaultReceiver")) (EVar "None")))))
(DTypeSig false "emitGroupDefine" (TyFun (TyCon "Emit") (TyFun (TyCon "ImplGroup") (TyCon "Unit"))))
(DFunDef false "emitGroupDefine" ((PVar "e") (PCon "ImplGroup" (PVar "method") (PVar "tag") (PVar "key") PWild (PVar "positions") (PVar "arity") (PVar "clauses") (PVar "fname"))) (EBlock (DoLet false false (PVar "selfFnPos") (EApp (EApp (EApp (EVar "selfFnParamPositions") (EVar "e")) (EApp (EVar "ifaceWordOfKey") (EVar "key"))) (EVar "method"))) (DoExpr (EApp (EApp (EApp (EVar "setCurImplSelfFns") (EVar "e")) (EVar "tag")) (EApp (EApp (EVar "selfFnParamNames") (EVar "clauses")) (EVar "selfFnPos")))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "trmcImplTry") (EVar "e")) (EVar "fname")) (EVar "method")) (EVar "tag")) (EVar "key")) (EVar "positions")) (EVar "arity")) (EVar "clauses")) (EBlock (DoExpr (EApp (EVar "clearCurImplSelfFns") (EVar "e"))) (DoExpr (ELit LUnit))) (EBlock (DoLet false false PWild (EApp (EVar "beginDefine") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "TopLevelDefine")) (EVar "fname")) (EApp (EVar "wordProto") (EApp (EApp (EVar "implParamDecls") (EVar "arity")) (ELit (LInt 0)))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitGroupBody") (EVar "e")) (EVar "fname")) (EVar "tag")) (EVar "positions")) (EVar "arity")) (EVar "clauses"))) (DoExpr (EApp (EVar "clearCurImplSelfFns") (EVar "e"))) (DoExpr (EApp (EVar "closeDefine") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "")))))))))
(DTypeSig false "trmcImplTry" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyCon "Bool"))))))))))
(DFunDef false "trmcImplTry" ((PVar "e") (PVar "fname") (PVar "method") (PVar "tag") (PVar "key") (PVar "positions") (PVar "arity") (PVar "clauses")) (EBlock (DoLet false false (PVar "self") (EApp (EApp (EApp (EVar "methodSelf") (EVar "method")) (EVar "key")) (EApp (EVar "firstClausePats") (EVar "clauses")))) (DoExpr (EIf (EApp (EApp (EApp (EVar "isTrmcImpl") (EFieldAccess (EVar "e") "trmc")) (EVar "method")) (EVar "key")) (EBlock (DoLet false false (PVar "slotTys") (EApp (EApp (EApp (EApp (EVar "patPosTys") (EVar "tag")) (EVar "positions")) (EVar "arity")) (ELit (LInt 0)))) (DoLet false false (PTuple (PVar "spats") (PVar "sbody")) (EMatch (EVar "clauses") (arm (PCons (PTuple (PVar "ps") (PVar "b")) PWild) () (ETuple (EVar "ps") (EVar "b"))) (arm (PList) () (ETuple (EListLit) (EApp (EVar "CLit") (EVar "LUnit")))))) (DoLet false false (PVar "single") (EBinOp "&&" (EBinOp "==" (EApp (EVar "listLen") (EVar "clauses")) (ELit (LInt 1))) (EApp (EVar "allClausesPVar") (EVar "clauses")))) (DoExpr (EApp (EApp (EApp (EVar "tmcMarker") (EVar "e")) (EVar "fname")) (ELit (LString "trmc")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitTrmcHeader") (EVar "e")) (EVar "fname")) (EVar "arity")) (ELit (LString "")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTrmcLoopBody") (EVar "e")) (EVar "self")) (EVar "arity")) (EVar "slotTys")) (EVar "clauses")) (EVar "single")) (EVar "spats")) (EVar "sbody")) (EVar "noDeclLoc"))) (DoExpr (EApp (EVar "closeDefine") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "")))) (DoExpr (EVar "True"))) (EVar "False")))))
(DTypeSig false "emitGroupBody" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyCon "Unit"))))))))
(DFunDef false "emitGroupBody" ((PVar "e") (PVar "fname") PWild PWild (PLit (LInt 0)) (PList (PTuple (PList) (PVar "body")))) (EApp (EApp (EApp (EApp (EVar "emitFnBody") (EVar "e")) (EVar "omEmpty")) (EApp (EApp (EApp (EApp (EVar "TailDefine") (EVar "fname")) (ELit (LInt 0))) (EVar "False")) (EVar "RawWord"))) (EVar "body")))
(DFunDef false "emitGroupBody" ((PVar "e") (PVar "_fname") PWild PWild (PLit (LInt 0)) PWild) (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "nullary impl group with more than one clause"))))
(DFunDef false "emitGroupBody" ((PVar "e") (PVar "fname") (PVar "tag") (PVar "positions") (PVar "arity") (PAs "clauses" (PList (PTuple (PVar "pats") (PVar "body"))))) (EIf (EApp (EVar "allPVar") (EVar "pats")) (EBlock (DoLet false false (PVar "tyList") (EApp (EApp (EApp (EApp (EVar "patPosTys") (EVar "tag")) (EVar "positions")) (EApp (EVar "listLen") (EVar "pats"))) (ELit (LInt 0)))) (DoLet false false (PVar "env") (EApp (EApp (EApp (EVar "paramEnvByPos") (EVar "pats")) (EVar "tyList")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitFnBody") (EVar "e")) (EVar "env")) (EApp (EApp (EApp (EApp (EVar "TailDefine") (EVar "fname")) (EVar "arity")) (EVar "False")) (EVar "RawWord"))) (EVar "body")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTailClauseTree") (EVar "e")) (EApp (EApp (EApp (EApp (EVar "implParamEnvByPos") (EVar "tag")) (EVar "positions")) (EVar "arity")) (ELit (LInt 0)))) (EApp (EApp (EApp (EApp (EVar "TailDefine") (EVar "fname")) (EVar "arity")) (EVar "False")) (EVar "RawWord"))) (EVar "arity")) (EVar "clauses")) (EVar "noDeclLoc"))))
(DFunDef false "emitGroupBody" ((PVar "e") (PVar "fname") (PVar "tag") (PVar "positions") (PVar "arity") (PVar "clauses")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTailClauseTree") (EVar "e")) (EApp (EApp (EApp (EApp (EVar "implParamEnvByPos") (EVar "tag")) (EVar "positions")) (EVar "arity")) (ELit (LInt 0)))) (EApp (EApp (EApp (EApp (EVar "TailDefine") (EVar "fname")) (EVar "arity")) (EVar "False")) (EVar "RawWord"))) (EVar "arity")) (EVar "clauses")) (EVar "noDeclLoc")))
# MARK
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "wordProto" false))))
(DUse false (UseGroup ("backend" "llvm_emit_expr") ((mem "emitFnBody" false) (mem "emitTailClauseTree" false))))
(DUse false (UseGroup ("backend" "llvm_emit_impls") ((mem "foreignImplGroup" false) (mem "hiddenImplGroup" false) (mem "implGroupScope" false) (mem "implGroupOrigin" false))))
(DUse false (UseGroup ("backend" "llvm_emit_params") ((mem "selfFnParamNames" false) (mem "implParamDecls" false) (mem "implParamEnvByPos" false) (mem "patPosTys" false) (mem "paramEnvByPos" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "firstClausePats" false) (mem "allClausesPVar" false) (mem "allPVar" false))))
(DUse false (UseGroup ("backend" "llvm_emit_slots") ((mem "defaultReceiverOf" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "selfFnParamPositions" false) (mem "setCurImplSelfFns" false) (mem "clearCurImplSelfFns" false) (mem "gapU" false) (mem "TailDefine" true) (mem "Emit" false) (mem "ImplGroup" true))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "setScope" false) (mem "beginDefine" false) (mem "emit" false) (mem "DefineSite" true) (mem "defineHeader" false) (mem "closeDefine" false) (mem "emitAsDeclares" false))))
(DUse false (UseGroup ("backend" "llvm_emit_trmc") ((mem "tmcMarker" false) (mem "emitTrmcHeader" false) (mem "emitTrmcLoopBody" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "RawKind" true))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "isTrmcImpl" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "methodSelf" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Pat" false) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CImplEntry" false) (mem "ifaceWordOfKey" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false))))
(DTypeSig true "emitImpls" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyCon "Unit"))))
(DFunDef false "emitImpls" ((PVar "e") PWild) (EApp (EApp (EVar "emitGroups") (EVar "e")) (EUnOp "!" (EFieldAccess (EVar "e") "implGroups"))))
(DTypeSig false "emitGroups" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "ImplGroup")) (TyCon "Unit"))))
(DFunDef false "emitGroups" (PWild (PList)) (ELit LUnit))
(DFunDef false "emitGroups" ((PVar "e") (PCons (PVar "g") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "setScope") (EVar "e")) (EApp (EVar "implGroupScope") (EVar "g")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "symOrigin")) (EApp (EVar "implGroupOrigin") (EVar "g")))) (DoLet false false PWild (EIf (EApp (EApp (EVar "foreignImplGroup") (EVar "e")) (EVar "g")) (ELit LUnit) (EIf (EApp (EApp (EVar "hiddenImplGroup") (EVar "e")) (EVar "g")) (EApp (EApp (EVar "emitAsDeclares") (EVar "e")) (ELam (PWild) (EApp (EApp (EVar "emitGroup") (EVar "e")) (EVar "g")))) (EApp (EApp (EVar "emitGroup") (EVar "e")) (EVar "g"))))) (DoExpr (EApp (EApp (EVar "emitGroups") (EVar "e")) (EVar "rest")))))
(DTypeSig true "emitGroup" (TyFun (TyCon "Emit") (TyFun (TyCon "ImplGroup") (TyCon "Unit"))))
(DFunDef false "emitGroup" ((PVar "e") (PVar "g")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "defaultReceiver")) (EApp (EApp (EVar "defaultReceiverOf") (EVar "e")) (EVar "g")))) (DoExpr (EApp (EApp (EVar "emitGroupDefine") (EVar "e")) (EVar "g"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "defaultReceiver")) (EVar "None")))))
(DTypeSig false "emitGroupDefine" (TyFun (TyCon "Emit") (TyFun (TyCon "ImplGroup") (TyCon "Unit"))))
(DFunDef false "emitGroupDefine" ((PVar "e") (PCon "ImplGroup" (PVar "method") (PVar "tag") (PVar "key") PWild (PVar "positions") (PVar "arity") (PVar "clauses") (PVar "fname"))) (EBlock (DoLet false false (PVar "selfFnPos") (EApp (EApp (EApp (EVar "selfFnParamPositions") (EVar "e")) (EApp (EVar "ifaceWordOfKey") (EVar "key"))) (EVar "method"))) (DoExpr (EApp (EApp (EApp (EVar "setCurImplSelfFns") (EVar "e")) (EVar "tag")) (EApp (EApp (EVar "selfFnParamNames") (EVar "clauses")) (EVar "selfFnPos")))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "trmcImplTry") (EVar "e")) (EVar "fname")) (EVar "method")) (EVar "tag")) (EVar "key")) (EVar "positions")) (EVar "arity")) (EVar "clauses")) (EBlock (DoExpr (EApp (EVar "clearCurImplSelfFns") (EVar "e"))) (DoExpr (ELit LUnit))) (EBlock (DoLet false false PWild (EApp (EVar "beginDefine") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "TopLevelDefine")) (EVar "fname")) (EApp (EVar "wordProto") (EApp (EApp (EVar "implParamDecls") (EVar "arity")) (ELit (LInt 0)))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitGroupBody") (EVar "e")) (EVar "fname")) (EVar "tag")) (EVar "positions")) (EVar "arity")) (EVar "clauses"))) (DoExpr (EApp (EVar "clearCurImplSelfFns") (EVar "e"))) (DoExpr (EApp (EVar "closeDefine") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "")))))))))
(DTypeSig false "trmcImplTry" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyCon "Bool"))))))))))
(DFunDef false "trmcImplTry" ((PVar "e") (PVar "fname") (PVar "method") (PVar "tag") (PVar "key") (PVar "positions") (PVar "arity") (PVar "clauses")) (EBlock (DoLet false false (PVar "self") (EApp (EApp (EApp (EVar "methodSelf") (EVar "method")) (EVar "key")) (EApp (EVar "firstClausePats") (EVar "clauses")))) (DoExpr (EIf (EApp (EApp (EApp (EVar "isTrmcImpl") (EFieldAccess (EVar "e") "trmc")) (EVar "method")) (EVar "key")) (EBlock (DoLet false false (PVar "slotTys") (EApp (EApp (EApp (EApp (EVar "patPosTys") (EVar "tag")) (EVar "positions")) (EVar "arity")) (ELit (LInt 0)))) (DoLet false false (PTuple (PVar "spats") (PVar "sbody")) (EMatch (EVar "clauses") (arm (PCons (PTuple (PVar "ps") (PVar "b")) PWild) () (ETuple (EVar "ps") (EVar "b"))) (arm (PList) () (ETuple (EListLit) (EApp (EVar "CLit") (EVar "LUnit")))))) (DoLet false false (PVar "single") (EBinOp "&&" (EBinOp "==" (EApp (EVar "listLen") (EVar "clauses")) (ELit (LInt 1))) (EApp (EVar "allClausesPVar") (EVar "clauses")))) (DoExpr (EApp (EApp (EApp (EVar "tmcMarker") (EVar "e")) (EVar "fname")) (ELit (LString "trmc")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitTrmcHeader") (EVar "e")) (EVar "fname")) (EVar "arity")) (ELit (LString "")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTrmcLoopBody") (EVar "e")) (EVar "self")) (EVar "arity")) (EVar "slotTys")) (EVar "clauses")) (EVar "single")) (EVar "spats")) (EVar "sbody")) (EVar "noDeclLoc"))) (DoExpr (EApp (EVar "closeDefine") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "")))) (DoExpr (EVar "True"))) (EVar "False")))))
(DTypeSig false "emitGroupBody" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyCon "Unit"))))))))
(DFunDef false "emitGroupBody" ((PVar "e") (PVar "fname") PWild PWild (PLit (LInt 0)) (PList (PTuple (PList) (PVar "body")))) (EApp (EApp (EApp (EApp (EVar "emitFnBody") (EVar "e")) (EVar "omEmpty")) (EApp (EApp (EApp (EApp (EVar "TailDefine") (EVar "fname")) (ELit (LInt 0))) (EVar "False")) (EVar "RawWord"))) (EVar "body")))
(DFunDef false "emitGroupBody" ((PVar "e") (PVar "_fname") PWild PWild (PLit (LInt 0)) PWild) (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "nullary impl group with more than one clause"))))
(DFunDef false "emitGroupBody" ((PVar "e") (PVar "fname") (PVar "tag") (PVar "positions") (PVar "arity") (PAs "clauses" (PList (PTuple (PVar "pats") (PVar "body"))))) (EIf (EApp (EVar "allPVar") (EVar "pats")) (EBlock (DoLet false false (PVar "tyList") (EApp (EApp (EApp (EApp (EVar "patPosTys") (EVar "tag")) (EVar "positions")) (EApp (EVar "listLen") (EVar "pats"))) (ELit (LInt 0)))) (DoLet false false (PVar "env") (EApp (EApp (EApp (EVar "paramEnvByPos") (EVar "pats")) (EVar "tyList")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitFnBody") (EVar "e")) (EVar "env")) (EApp (EApp (EApp (EApp (EVar "TailDefine") (EVar "fname")) (EVar "arity")) (EVar "False")) (EVar "RawWord"))) (EVar "body")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTailClauseTree") (EVar "e")) (EApp (EApp (EApp (EApp (EVar "implParamEnvByPos") (EVar "tag")) (EVar "positions")) (EVar "arity")) (ELit (LInt 0)))) (EApp (EApp (EApp (EApp (EVar "TailDefine") (EVar "fname")) (EVar "arity")) (EVar "False")) (EVar "RawWord"))) (EVar "arity")) (EVar "clauses")) (EVar "noDeclLoc"))))
(DFunDef false "emitGroupBody" ((PVar "e") (PVar "fname") (PVar "tag") (PVar "positions") (PVar "arity") (PVar "clauses")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTailClauseTree") (EVar "e")) (EApp (EApp (EApp (EApp (EVar "implParamEnvByPos") (EVar "tag")) (EVar "positions")) (EVar "arity")) (ELit (LInt 0)))) (EApp (EApp (EApp (EApp (EVar "TailDefine") (EVar "fname")) (EVar "arity")) (EVar "False")) (EVar "RawWord"))) (EVar "arity")) (EVar "clauses")) (EVar "noDeclLoc")))
