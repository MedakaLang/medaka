# META
source_lines=285
stages=DESUGAR,MARK
# SOURCE
-- tc_unify_into: unification with a direction: a value flowing into a place of another type,
-- where rows and authorities may grow on the way (an application's arguments, a binding's
-- annotation).  Undirected unification is `tc_unify`'s.
--
-- Spec: EFFECTS section 5, section 6.6 to 6.8.
--
-- Closure rule: this module may not import `tc_scheme` or a module above it.

import types.tc_authority_report.{labelHere}
import types.tc_diag_text.{orderRefusal, orderRefusalMsg}
import types.tc_unify.{unifyIn, bindVar, bindFrom, flowSides}
import types.tc_types.{DynCtx(..), ModuleCtx}
import types.tc_diag.{pushTypeErrorAt}
import types.tc_unify_rows.{rowInto}
import types.tc_recording.{recordFileValueFlow}
import types.tc_slot_variance.{SlotVariance(..), slotVariance}
import types.tc_mono.{
  monoHasPackedArrow, monoHasQualifier, spineHeadsClash, tyvarId
}
import types.tc_joins.{valueJoinOps}
import types.tc_unify_authority.{wantAuthority, wantAuthorityFrom, unifyIndex}
import types.tc_held.{JoinContext(..)}
import types.tc_vars.{
  freshAuthvar, occursAdjust, optionOrFresh, tyvarLevel, freshInferenceEffvar,
  openRow, freshVar
}
import support.diag_codes.{DiagCode(..)}
import types.effect_authority.{
  Authority(..), authConsts, authDomainTop, authIsTop, authNorm, authTop
}
import types.effect_rows.{EffRow(..), effrowNorm}
import types.repr.{noTypeNames, Mono(..), Tyvar(..), normalize, ppAuthority}
import types.effect_domain.{Param(..)}
import types.effect_values.{joinProducedEnvelope}
import types.effect_infer.{typeAuthority}
import types.effect_solver as EffectSolver

-- A value of type [xt] into a slot qualified by [q]: [lower] is the authority
-- it carries there (`typeAuthority`).  A value qualified in another order
-- carries the slot's whole domain, which a written bound never admits; that
-- refusal names the value's own authority, where "the whole domain" would not
-- say why.
export
wantSlotAuthority : ModuleCtx -> Mono -> Authority -> Authority -> Unit
wantSlotAuthority mctx xt lower q = match slotOrderRefusal xt lower q
  Some (p, bound) =>
    pushTypeErrorAt
      mctx
      TAuthority
      mctx.mcLoc
      (orderRefusalMsg
        mctx.mcCells.currentFn.value
        (ppAuthority (Ref noTypeNames) (Ref 0) q)
        (labelHere mctx p)
        bound
        p)
  None => match normalize xt
    TQual _ own if authIsTop lower =>
      wantAuthorityFrom mctx None (Some own) False lower q
    _ => wantAuthority mctx lower q

-- A value whose type nothing has fixed yet takes the slot's underlying type
-- [d] at an authority of its own, which the slot's judgment then holds under
-- [q]: `p => readFile p` has a parameter of the type `readFile` takes,
-- whatever is passed for it later, and is not text that reaches the whole
-- domain.
export
unknownAtSlot : DynCtx -> Mono -> Mono -> Authority -> Unit
unknownAtSlot dyn xt d q = match normalize xt
  TVar _ =>
    let own = AVar (freshAuthvar dyn.dcModule (authDomainTop q) None)
    unifyIn dyn xt (TQual d own)
  _ => ()

slotOrderRefusal : Mono -> Authority -> Authority -> Option (Param, Param)
slotOrderRefusal xt lower q = match (normalize xt, authConsts (authNorm q))
  (TQual _ own, Some (bound :: _)) if authIsTop lower && not (authIsTop q) =>
    map (p => (p, bound)) (orderRefusal own q)
  _ => None

-- [actual] flows INTO a slot of type [expected] — a call argument into the
-- callee's domain, a signed body into its signature, a supplied field, an
-- annotated expression, an impl body into its method type — so the direction is
-- known: at a covariant position the actual's row must be within the expected's,
-- at a contravariant one the reverse, and a non-covariant type-constructor slot
-- demands equality (`paramVarianceGuard`). A closed lower row already covered
-- by the upper row's known labels imposes no constraint on its tail. Closed
-- pairs are checked directionally. Inside an inference scope, open rows become
-- solver constraints. A flexible upper type acquires a positive envelope rather
-- than copying the first value's closed rows. Other shape equations use ordinary
-- `unify`, including the order a plain type mismatch names the two sides in:
-- `unifyInto` names the slot first,
-- as a call argument's `unify` did; `unifyIntoOrd ValueFirst` names the value first,
-- as an annotation and a supplied field do (through `argumentIntoOrd`).
export
unifyInto : DynCtx -> Bool -> Mono -> Mono -> Unit
unifyInto dyn pos e a = unifyIntoOrd dyn SlotFirst pos e a

-- Which operand a plain type mismatch names first.
public export data OperandOrder = SlotFirst | ValueFirst

-- [order] is only the operand order of the fallback `unify`.
export
unifyIntoOrd : DynCtx -> OperandOrder -> Bool -> Mono -> Mono -> Unit
unifyIntoOrd dyn valueFirst pos e a =
  if monoHasPackedArrow e || monoHasPackedArrow a then
    if pos then
      recordFileValueFlow dyn.dcModule dyn.dcModule.mcLoc e a
    else
      recordFileValueFlow dyn.dcModule dyn.dcModule.mcLoc a e
  unifyIntoStep dyn valueFirst pos e a

-- Capture a directed judgment once; recursive descent does not rescan every
-- remaining type subtree for packed arrows.
unifyIntoStep : DynCtx -> OperandOrder -> Bool -> Mono -> Mono -> Unit
unifyIntoStep dyn valueFirst pos e a =
  unifyIntoN dyn valueFirst pos (normalize e) (normalize a)

unifyIntoN : DynCtx -> OperandOrder -> Bool -> Mono -> Mono -> Unit
unifyIntoN dyn _ True (TVar cell) (lower@(TFun _ _ _)) =
  bindValueUpper dyn cell lower
unifyIntoN dyn _ True (TVar cell) (lower@(TApp _ _)) =
  bindValueUpper dyn cell lower
unifyIntoN dyn _ False (lower@(TFun _ _ _)) (TVar cell) =
  bindValueUpper dyn cell lower
unifyIntoN dyn _ False (lower@(TApp _ _)) (TVar cell) =
  bindValueUpper dyn cell lower
-- A qualified value reaching a flexible slot gives it a qualified shape with
-- an allowance above the value's authority, so several values can converge.
unifyIntoN dyn _ True (TVar cell) (lower@(TQual _ _)) =
  bindValueUpper dyn cell lower
unifyIntoN dyn _ False (lower@(TQual _ _)) (TVar cell) =
  bindValueUpper dyn cell lower
-- A flexible slot the qualified value flows OUT OF keeps the qualifier as it
-- is, so a composed or partially applied function still names its authority.
unifyIntoN dyn _ _ (TVar cell) (t@(TQual _ _)) = bindVar dyn cell t
unifyIntoN dyn _ _ (t@(TQual _ _)) (TVar cell) = bindVar dyn cell t
-- Qualified into qualified: the flowing side's authority must be within the
-- receiving side's.  Qualified into plain forgets; plain into qualified can
-- only be admitted when the qualifier admits the domain's top, since nothing
-- bounds the plain value (the application site refines this with α).
unifyIntoN dyn vf pos (TQual e qe) (TQual a qa) =
  if pos then
    wantAuthority dyn.dcModule qa qe
  else
    wantAuthority dyn.dcModule qe qa
  unifyIntoStep dyn vf pos e a
unifyIntoN dyn vf pos (TQual e qe) a =
  if pos then wantAuthority dyn.dcModule (authTop (authDomainTop qe)) qe
  unifyIntoStep dyn vf pos e a
unifyIntoN dyn vf pos e (TQual a qa) =
  if pos then () else wantAuthority dyn.dcModule (authTop (authDomainTop qa)) qa
  unifyIntoStep dyn vf pos e a
unifyIntoN dyn _ _ (TAuth qe) (TAuth qa) = unifyIndex dyn.dcModule qa qe
unifyIntoN dyn vf pos (TFun e1 er e2) (TFun a1 ar a2) =
  unifyIntoStep dyn vf (not pos) e1 a1
  rowInto dyn pos (effrowNorm er) (effrowNorm ar)
  unifyIntoStep dyn vf pos e2 a2
unifyIntoN dyn vf pos (e@(TApp e1 e2)) (a@(TApp a1 a2))
  | spineHeadsClash e a = unifyOrdered dyn vf e a
  | otherwise = match slotVariance dyn.dcModule e1
    SlotCovariant =>
      unifyIntoStep dyn vf pos e1 a1
      unifyIntoStep dyn vf pos e2 a2
    SlotFixed => unifyOrdered dyn vf e a
    SlotUnseen => unifyIntoUnseen dyn vf pos e1 e2 a1 a2
unifyIntoN dyn vf _ e a = unifyOrdered dyn vf e a

-- The receiving application's head is one the checker cannot read a variance
-- from: a variable, or a declaration with none recorded.  The two spines are
-- made equal first, which is all an unread head admits, and the slot is read
-- again: a variable the value's own head has just solved (`?f := List`) now
-- has a variance and the argument flows by it; a head still unread (a rigid
-- `f`, two variables) holds the argument by equality (EFFECTS-SEMANTICS §7).
unifyIntoUnseen : DynCtx ->
  OperandOrder ->
  Bool ->
  Mono ->
  Mono ->
  Mono ->
  Mono ->
  Unit
unifyIntoUnseen dyn vf pos e1 e2 a1 a2 =
  unifyOrdered dyn vf e1 a1
  match slotVariance dyn.dcModule e1
    SlotCovariant => unifyIntoStep dyn vf pos e2 a2
    SlotFixed | SlotUnseen =>
      unifyOrdered { dyn | dcNonCovariant = True } vf e2 a2

-- A flexible receiving slot acquires the value's shape, not its first closed
-- row. Positive arrows get inference allowances with directed lower bounds;
-- domains and invariant constructor arguments keep ordinary HM equality.
-- This is the same structural envelope as a produced-value join, so a generic
-- choice cannot depend on which callback happens to be supplied first.
bindValueUpper : DynCtx -> Ref Tyvar -> Mono -> Unit
bindValueUpper dyn cell lower =
  dyn.dcModule.mcCells.occursCheckFailed := False
  occursAdjust dyn.dcModule (tyvarId cell) (tyvarLevel cell) lower
  if not dyn.dcModule.mcCells.occursCheckFailed.value then
    let upper =
      optionOrFresh
        dyn.dcModule
        (joinProducedEnvelope
          (valueJoinOps dyn JoinArgument collectValueAllowance)
          [(dyn.dcModule.mcLoc, lower)])
    recordFileValueFlow dyn.dcModule dyn.dcModule.mcLoc upper lower
    bindVar dyn cell upper

collectValueAllowance : DynCtx -> List EffRow -> EffRow
collectValueAllowance dyn rows =
  let cell = freshInferenceEffvar dyn.dcModule ()
  EffectSolver.registerValueAllowance dyn.dcModule.mcCells.effectSummaries cell
  let upper = EffRow [] (Some cell)
  fold (_ lower => rowInto dyn True upper lower) () rows
  upper

unifyOrdered : DynCtx -> OperandOrder -> Mono -> Mono -> Unit
unifyOrdered dyn ValueFirst e a = unifyIn dyn a e
unifyOrdered dyn SlotFirst e a = unifyIn dyn e a

-- The same judgment where only the argument's type is at hand (a pipe, a
-- composition, a dispatch spine): the type's own qualifier or the top.
export
applicationRowTyped : DynCtx -> Mono -> Mono -> Mono -> EffRow
applicationRowTyped dyn ft xt result = match normalize ft
  TFun dom row res =>
    argumentIntoTyped dyn dom xt
    bindFrom dyn result res
    row
  _ =>
    let unknown = openRow dyn.dcModule ()
    unifyIn dyn ft (TFun xt unknown result)
    unknown

argumentIntoTyped : DynCtx -> Mono -> Mono -> Unit
argumentIntoTyped dyn dom xt = match normalize dom
  TQual d q =>
    unknownAtSlot dyn xt d q
    unifyInto dyn True d xt
    wantSlotAuthority dyn.dcModule xt (typeAuthority (authDomainTop q) xt) q
  _ => unifyInto dyn True dom xt

-- The type of the slot an operator's operands flow into, the type its
-- interface goal is recorded at and, for an operator that returns its
-- operands' type, its result.  An operand is an argument of the operator's
-- method, so a qualified one flows into the method's parameter as an argument
-- does (`unifyInto`): the slot keeps or forgets a qualifier by its position,
-- and the goal is at the type the method receives, not at an operand's
-- written qualifier.  Operands that carry no qualifier are equated; the flow
-- adds nothing a qualifier does not bring.
export
operandSlot : DynCtx -> Mono -> Mono -> Mono
operandSlot dyn lt rt =
  if monoHasQualifier lt || monoHasQualifier rt then
    let slot = freshVar dyn.dcModule ()
    unifyInto dyn True slot lt
    unifyInto dyn True slot rt
    slot
  else
    unifyIn dyn lt rt
    lt

-- Each domain a binding is called at flows into the parameter a clause takes
-- there, so a parameter the clause's body holds to a qualifier gives it to the
-- binding's callers.  [meeting] gives, parameter by parameter, the context in which
-- it meets a domain; a parameter it has none for meets it in [dyn].
export
unifySourceDomains : DynCtx ->
  List (Mono -> DynCtx) ->
  Int ->
  Mono ->
  Mono ->
  Unit
unifySourceDomains dyn meeting arity owned actual =
  if arity <= 0 then
    ()
  else match (normalize owned, normalize actual)
    (TFun domain _ result, TFun param _ body) =>
      let (here, later) = match meeting
        at :: rest => (at domain, rest)
        [] => (dyn, [])
      let (taken, given) = flowSides here param domain
      unifyIn here given taken
      unifySourceDomains dyn later (arity - 1) result body
    _ => unifyIn dyn owned actual
# DESUGAR
(DUse false (UseGroup ("types" "tc_authority_report") ((mem "labelHere" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "orderRefusal" false) (mem "orderRefusalMsg" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "unifyIn" false) (mem "bindVar" false) (mem "bindFrom" false) (mem "flowSides" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DynCtx" true) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeErrorAt" false))))
(DUse false (UseGroup ("types" "tc_unify_rows") ((mem "rowInto" false))))
(DUse false (UseGroup ("types" "tc_recording") ((mem "recordFileValueFlow" false))))
(DUse false (UseGroup ("types" "tc_slot_variance") ((mem "SlotVariance" true) (mem "slotVariance" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "monoHasPackedArrow" false) (mem "monoHasQualifier" false) (mem "spineHeadsClash" false) (mem "tyvarId" false))))
(DUse false (UseGroup ("types" "tc_joins") ((mem "valueJoinOps" false))))
(DUse false (UseGroup ("types" "tc_unify_authority") ((mem "wantAuthority" false) (mem "wantAuthorityFrom" false) (mem "unifyIndex" false))))
(DUse false (UseGroup ("types" "tc_held") ((mem "JoinContext" true))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "freshAuthvar" false) (mem "occursAdjust" false) (mem "optionOrFresh" false) (mem "tyvarLevel" false) (mem "freshInferenceEffvar" false) (mem "openRow" false) (mem "freshVar" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "authConsts" false) (mem "authDomainTop" false) (mem "authIsTop" false) (mem "authNorm" false) (mem "authTop" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" true) (mem "effrowNorm" false))))
(DUse false (UseGroup ("types" "repr") ((mem "noTypeNames" false) (mem "Mono" true) (mem "Tyvar" true) (mem "normalize" false) (mem "ppAuthority" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DUse false (UseGroup ("types" "effect_values") ((mem "joinProducedEnvelope" false))))
(DUse false (UseGroup ("types" "effect_infer") ((mem "typeAuthority" false))))
(DUse false (UseAlias ("types" "effect_solver") "EffectSolver"))
(DTypeSig true "wantSlotAuthority" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit"))))))
(DFunDef false "wantSlotAuthority" ((PVar "mctx") (PVar "xt") (PVar "lower") (PVar "q")) (EMatch (EApp (EApp (EApp (EVar "slotOrderRefusal") (EVar "xt")) (EVar "lower")) (EVar "q")) (arm (PCon "Some" (PTuple (PVar "p") (PVar "bound"))) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TAuthority")) (EFieldAccess (EVar "mctx") "mcLoc")) (EApp (EApp (EApp (EApp (EApp (EVar "orderRefusalMsg") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value")) (EApp (EApp (EApp (EVar "ppAuthority") (EApp (EVar "Ref") (EVar "noTypeNames"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EVar "q"))) (EApp (EApp (EVar "labelHere") (EVar "mctx")) (EVar "p"))) (EVar "bound")) (EVar "p")))) (arm (PCon "None") () (EMatch (EApp (EVar "normalize") (EVar "xt")) (arm (PCon "TQual" PWild (PVar "own")) ((GBool (EApp (EVar "authIsTop") (EVar "lower")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "wantAuthorityFrom") (EVar "mctx")) (EVar "None")) (EApp (EVar "Some") (EVar "own"))) (EVar "False")) (EVar "lower")) (EVar "q"))) (arm PWild () (EApp (EApp (EApp (EVar "wantAuthority") (EVar "mctx")) (EVar "lower")) (EVar "q")))))))
(DTypeSig true "unknownAtSlot" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "Authority") (TyCon "Unit"))))))
(DFunDef false "unknownAtSlot" ((PVar "dyn") (PVar "xt") (PVar "d") (PVar "q")) (EMatch (EApp (EVar "normalize") (EVar "xt")) (arm (PCon "TVar" PWild) () (EBlock (DoLet false false (PVar "own") (EApp (EVar "AVar") (EApp (EApp (EApp (EVar "freshAuthvar") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "authDomainTop") (EVar "q"))) (EVar "None")))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "xt")) (EApp (EApp (EVar "TQual") (EVar "d")) (EVar "own")))))) (arm PWild () (ELit LUnit))))
(DTypeSig false "slotOrderRefusal" (TyFun (TyCon "Mono") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyTuple (TyCon "Param") (TyCon "Param")))))))
(DFunDef false "slotOrderRefusal" ((PVar "xt") (PVar "lower") (PVar "q")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "xt")) (EApp (EVar "authConsts") (EApp (EVar "authNorm") (EVar "q")))) (arm (PTuple (PCon "TQual" PWild (PVar "own")) (PCon "Some" (PCons (PVar "bound") PWild))) ((GBool (EBinOp "&&" (EApp (EVar "authIsTop") (EVar "lower")) (EApp (EVar "not") (EApp (EVar "authIsTop") (EVar "q")))))) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (ETuple (EVar "p") (EVar "bound")))) (EApp (EApp (EVar "orderRefusal") (EVar "own")) (EVar "q")))) (arm PWild () (EVar "None"))))
(DTypeSig true "unifyInto" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "unifyInto" ((PVar "dyn") (PVar "pos") (PVar "e") (PVar "a")) (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoOrd") (EVar "dyn")) (EVar "SlotFirst")) (EVar "pos")) (EVar "e")) (EVar "a")))
(DData Public "OperandOrder" () ((variant "SlotFirst" (ConPos)) (variant "ValueFirst" (ConPos))) ())
(DTypeSig true "unifyIntoOrd" (TyFun (TyCon "DynCtx") (TyFun (TyCon "OperandOrder") (TyFun (TyCon "Bool") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "unifyIntoOrd" ((PVar "dyn") (PVar "valueFirst") (PVar "pos") (PVar "e") (PVar "a")) (EBlock (DoExpr (EIf (EBinOp "||" (EApp (EVar "monoHasPackedArrow") (EVar "e")) (EApp (EVar "monoHasPackedArrow") (EVar "a"))) (EIf (EVar "pos") (EApp (EApp (EApp (EApp (EVar "recordFileValueFlow") (EFieldAccess (EVar "dyn") "dcModule")) (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc")) (EVar "e")) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "recordFileValueFlow") (EFieldAccess (EVar "dyn") "dcModule")) (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc")) (EVar "a")) (EVar "e"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "valueFirst")) (EVar "pos")) (EVar "e")) (EVar "a")))))
(DTypeSig false "unifyIntoStep" (TyFun (TyCon "DynCtx") (TyFun (TyCon "OperandOrder") (TyFun (TyCon "Bool") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "unifyIntoStep" ((PVar "dyn") (PVar "valueFirst") (PVar "pos") (PVar "e") (PVar "a")) (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoN") (EVar "dyn")) (EVar "valueFirst")) (EVar "pos")) (EApp (EVar "normalize") (EVar "e"))) (EApp (EVar "normalize") (EVar "a"))))
(DTypeSig false "unifyIntoN" (TyFun (TyCon "DynCtx") (TyFun (TyCon "OperandOrder") (TyFun (TyCon "Bool") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild (PCon "True") (PCon "TVar" (PVar "cell")) (PAs "lower" (PCon "TFun" PWild PWild PWild))) (EApp (EApp (EApp (EVar "bindValueUpper") (EVar "dyn")) (EVar "cell")) (EVar "lower")))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild (PCon "True") (PCon "TVar" (PVar "cell")) (PAs "lower" (PCon "TApp" PWild PWild))) (EApp (EApp (EApp (EVar "bindValueUpper") (EVar "dyn")) (EVar "cell")) (EVar "lower")))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild (PCon "False") (PAs "lower" (PCon "TFun" PWild PWild PWild)) (PCon "TVar" (PVar "cell"))) (EApp (EApp (EApp (EVar "bindValueUpper") (EVar "dyn")) (EVar "cell")) (EVar "lower")))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild (PCon "False") (PAs "lower" (PCon "TApp" PWild PWild)) (PCon "TVar" (PVar "cell"))) (EApp (EApp (EApp (EVar "bindValueUpper") (EVar "dyn")) (EVar "cell")) (EVar "lower")))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild (PCon "True") (PCon "TVar" (PVar "cell")) (PAs "lower" (PCon "TQual" PWild PWild))) (EApp (EApp (EApp (EVar "bindValueUpper") (EVar "dyn")) (EVar "cell")) (EVar "lower")))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild (PCon "False") (PAs "lower" (PCon "TQual" PWild PWild)) (PCon "TVar" (PVar "cell"))) (EApp (EApp (EApp (EVar "bindValueUpper") (EVar "dyn")) (EVar "cell")) (EVar "lower")))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild PWild (PCon "TVar" (PVar "cell")) (PAs "t" (PCon "TQual" PWild PWild))) (EApp (EApp (EApp (EVar "bindVar") (EVar "dyn")) (EVar "cell")) (EVar "t")))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild PWild (PAs "t" (PCon "TQual" PWild PWild)) (PCon "TVar" (PVar "cell"))) (EApp (EApp (EApp (EVar "bindVar") (EVar "dyn")) (EVar "cell")) (EVar "t")))
(DFunDef false "unifyIntoN" ((PVar "dyn") (PVar "vf") (PVar "pos") (PCon "TQual" (PVar "e") (PVar "qe")) (PCon "TQual" (PVar "a") (PVar "qa"))) (EBlock (DoExpr (EIf (EVar "pos") (EApp (EApp (EApp (EVar "wantAuthority") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "qa")) (EVar "qe")) (EApp (EApp (EApp (EVar "wantAuthority") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "qe")) (EVar "qa")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "vf")) (EVar "pos")) (EVar "e")) (EVar "a")))))
(DFunDef false "unifyIntoN" ((PVar "dyn") (PVar "vf") (PVar "pos") (PCon "TQual" (PVar "e") (PVar "qe")) (PVar "a")) (EBlock (DoExpr (EIf (EVar "pos") (EApp (EApp (EApp (EVar "wantAuthority") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "authTop") (EApp (EVar "authDomainTop") (EVar "qe")))) (EVar "qe")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "vf")) (EVar "pos")) (EVar "e")) (EVar "a")))))
(DFunDef false "unifyIntoN" ((PVar "dyn") (PVar "vf") (PVar "pos") (PVar "e") (PCon "TQual" (PVar "a") (PVar "qa"))) (EBlock (DoExpr (EIf (EVar "pos") (ELit LUnit) (EApp (EApp (EApp (EVar "wantAuthority") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "authTop") (EApp (EVar "authDomainTop") (EVar "qa")))) (EVar "qa")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "vf")) (EVar "pos")) (EVar "e")) (EVar "a")))))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild PWild (PCon "TAuth" (PVar "qe")) (PCon "TAuth" (PVar "qa"))) (EApp (EApp (EApp (EVar "unifyIndex") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "qa")) (EVar "qe")))
(DFunDef false "unifyIntoN" ((PVar "dyn") (PVar "vf") (PVar "pos") (PCon "TFun" (PVar "e1") (PVar "er") (PVar "e2")) (PCon "TFun" (PVar "a1") (PVar "ar") (PVar "a2"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "vf")) (EApp (EVar "not") (EVar "pos"))) (EVar "e1")) (EVar "a1"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "rowInto") (EVar "dyn")) (EVar "pos")) (EApp (EVar "effrowNorm") (EVar "er"))) (EApp (EVar "effrowNorm") (EVar "ar")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "vf")) (EVar "pos")) (EVar "e2")) (EVar "a2")))))
(DFunDef false "unifyIntoN" ((PVar "dyn") (PVar "vf") (PVar "pos") (PAs "e" (PCon "TApp" (PVar "e1") (PVar "e2"))) (PAs "a" (PCon "TApp" (PVar "a1") (PVar "a2")))) (EIf (EApp (EApp (EVar "spineHeadsClash") (EVar "e")) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "unifyOrdered") (EVar "dyn")) (EVar "vf")) (EVar "e")) (EVar "a")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "slotVariance") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "e1")) (arm (PCon "SlotCovariant") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "vf")) (EVar "pos")) (EVar "e1")) (EVar "a1"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "vf")) (EVar "pos")) (EVar "e2")) (EVar "a2"))))) (arm (PCon "SlotFixed") () (EApp (EApp (EApp (EApp (EVar "unifyOrdered") (EVar "dyn")) (EVar "vf")) (EVar "e")) (EVar "a"))) (arm (PCon "SlotUnseen") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoUnseen") (EVar "dyn")) (EVar "vf")) (EVar "pos")) (EVar "e1")) (EVar "e2")) (EVar "a1")) (EVar "a2")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "unifyIntoN" ((PVar "dyn") (PVar "vf") PWild (PVar "e") (PVar "a")) (EApp (EApp (EApp (EApp (EVar "unifyOrdered") (EVar "dyn")) (EVar "vf")) (EVar "e")) (EVar "a")))
(DTypeSig false "unifyIntoUnseen" (TyFun (TyCon "DynCtx") (TyFun (TyCon "OperandOrder") (TyFun (TyCon "Bool") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))))
(DFunDef false "unifyIntoUnseen" ((PVar "dyn") (PVar "vf") (PVar "pos") (PVar "e1") (PVar "e2") (PVar "a1") (PVar "a2")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "unifyOrdered") (EVar "dyn")) (EVar "vf")) (EVar "e1")) (EVar "a1"))) (DoExpr (EMatch (EApp (EApp (EVar "slotVariance") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "e1")) (arm (PCon "SlotCovariant") () (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "vf")) (EVar "pos")) (EVar "e2")) (EVar "a2"))) (arm (POr (PCon "SlotFixed") (PCon "SlotUnseen")) () (EApp (EApp (EApp (EApp (EVar "unifyOrdered") (ERecordUpdate (EVar "dyn") ((fa "dcNonCovariant" (EVar "True"))))) (EVar "vf")) (EVar "e2")) (EVar "a2")))))))
(DTypeSig false "bindValueUpper" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "bindValueUpper" ((PVar "dyn") (PVar "cell") (PVar "lower")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "occursCheckFailed")) (EVar "False"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "occursAdjust") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "tyvarId") (EVar "cell"))) (EApp (EVar "tyvarLevel") (EVar "cell"))) (EVar "lower"))) (DoExpr (EIf (EApp (EVar "not") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "occursCheckFailed") "value")) (EBlock (DoLet false false (PVar "upper") (EApp (EApp (EVar "optionOrFresh") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EApp (EVar "joinProducedEnvelope") (EApp (EApp (EApp (EVar "valueJoinOps") (EVar "dyn")) (EVar "JoinArgument")) (EVar "collectValueAllowance"))) (EListLit (ETuple (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc") (EVar "lower")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordFileValueFlow") (EFieldAccess (EVar "dyn") "dcModule")) (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc")) (EVar "upper")) (EVar "lower"))) (DoExpr (EApp (EApp (EApp (EVar "bindVar") (EVar "dyn")) (EVar "cell")) (EVar "upper")))) (ELit LUnit)))))
(DTypeSig false "collectValueAllowance" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyCon "EffRow"))))
(DFunDef false "collectValueAllowance" ((PVar "dyn") (PVar "rows")) (EBlock (DoLet false false (PVar "cell") (EApp (EApp (EVar "freshInferenceEffvar") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "EffectSolver.registerValueAllowance") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "effectSummaries")) (EVar "cell"))) (DoLet false false (PVar "upper") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "cell")))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "lower")) (EApp (EApp (EApp (EApp (EVar "rowInto") (EVar "dyn")) (EVar "True")) (EVar "upper")) (EVar "lower")))) (ELit LUnit)) (EVar "rows"))) (DoExpr (EVar "upper"))))
(DTypeSig false "unifyOrdered" (TyFun (TyCon "DynCtx") (TyFun (TyCon "OperandOrder") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "unifyOrdered" ((PVar "dyn") (PCon "ValueFirst") (PVar "e") (PVar "a")) (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "a")) (EVar "e")))
(DFunDef false "unifyOrdered" ((PVar "dyn") (PCon "SlotFirst") (PVar "e") (PVar "a")) (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "e")) (EVar "a")))
(DTypeSig true "applicationRowTyped" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "EffRow"))))))
(DFunDef false "applicationRowTyped" ((PVar "dyn") (PVar "ft") (PVar "xt") (PVar "result")) (EMatch (EApp (EVar "normalize") (EVar "ft")) (arm (PCon "TFun" (PVar "dom") (PVar "row") (PVar "res")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "argumentIntoTyped") (EVar "dyn")) (EVar "dom")) (EVar "xt"))) (DoExpr (EApp (EApp (EApp (EVar "bindFrom") (EVar "dyn")) (EVar "result")) (EVar "res"))) (DoExpr (EVar "row")))) (arm PWild () (EBlock (DoLet false false (PVar "unknown") (EApp (EApp (EVar "openRow") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "ft")) (EApp (EApp (EApp (EVar "TFun") (EVar "xt")) (EVar "unknown")) (EVar "result")))) (DoExpr (EVar "unknown"))))))
(DTypeSig false "argumentIntoTyped" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "argumentIntoTyped" ((PVar "dyn") (PVar "dom") (PVar "xt")) (EMatch (EApp (EVar "normalize") (EVar "dom")) (arm (PCon "TQual" (PVar "d") (PVar "q")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "unknownAtSlot") (EVar "dyn")) (EVar "xt")) (EVar "d")) (EVar "q"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "unifyInto") (EVar "dyn")) (EVar "True")) (EVar "d")) (EVar "xt"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "wantSlotAuthority") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "xt")) (EApp (EApp (EVar "typeAuthority") (EApp (EVar "authDomainTop") (EVar "q"))) (EVar "xt"))) (EVar "q"))))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "unifyInto") (EVar "dyn")) (EVar "True")) (EVar "dom")) (EVar "xt")))))
(DTypeSig true "operandSlot" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "operandSlot" ((PVar "dyn") (PVar "lt") (PVar "rt")) (EIf (EBinOp "||" (EApp (EVar "monoHasQualifier") (EVar "lt")) (EApp (EVar "monoHasQualifier") (EVar "rt"))) (EBlock (DoLet false false (PVar "slot") (EApp (EApp (EVar "freshVar") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "unifyInto") (EVar "dyn")) (EVar "True")) (EVar "slot")) (EVar "lt"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "unifyInto") (EVar "dyn")) (EVar "True")) (EVar "slot")) (EVar "rt"))) (DoExpr (EVar "slot"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "lt")) (EVar "rt"))) (DoExpr (EVar "lt")))))
(DTypeSig true "unifySourceDomains" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyFun (TyCon "Mono") (TyCon "DynCtx"))) (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "unifySourceDomains" ((PVar "dyn") (PVar "meeting") (PVar "arity") (PVar "owned") (PVar "actual")) (EIf (EBinOp "<=" (EVar "arity") (ELit (LInt 0))) (ELit LUnit) (EMatch (ETuple (EApp (EVar "normalize") (EVar "owned")) (EApp (EVar "normalize") (EVar "actual"))) (arm (PTuple (PCon "TFun" (PVar "domain") PWild (PVar "result")) (PCon "TFun" (PVar "param") PWild (PVar "body"))) () (EBlock (DoLet false false (PTuple (PVar "here") (PVar "later")) (EMatch (EVar "meeting") (arm (PCons (PVar "at") (PVar "rest")) () (ETuple (EApp (EVar "at") (EVar "domain")) (EVar "rest"))) (arm (PList) () (ETuple (EVar "dyn") (EListLit))))) (DoLet false false (PTuple (PVar "taken") (PVar "given")) (EApp (EApp (EApp (EVar "flowSides") (EVar "here")) (EVar "param")) (EVar "domain"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "here")) (EVar "given")) (EVar "taken"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifySourceDomains") (EVar "dyn")) (EVar "later")) (EBinOp "-" (EVar "arity") (ELit (LInt 1)))) (EVar "result")) (EVar "body"))))) (arm PWild () (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "owned")) (EVar "actual"))))))
# MARK
(DUse false (UseGroup ("types" "tc_authority_report") ((mem "labelHere" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "orderRefusal" false) (mem "orderRefusalMsg" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "unifyIn" false) (mem "bindVar" false) (mem "bindFrom" false) (mem "flowSides" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DynCtx" true) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeErrorAt" false))))
(DUse false (UseGroup ("types" "tc_unify_rows") ((mem "rowInto" false))))
(DUse false (UseGroup ("types" "tc_recording") ((mem "recordFileValueFlow" false))))
(DUse false (UseGroup ("types" "tc_slot_variance") ((mem "SlotVariance" true) (mem "slotVariance" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "monoHasPackedArrow" false) (mem "monoHasQualifier" false) (mem "spineHeadsClash" false) (mem "tyvarId" false))))
(DUse false (UseGroup ("types" "tc_joins") ((mem "valueJoinOps" false))))
(DUse false (UseGroup ("types" "tc_unify_authority") ((mem "wantAuthority" false) (mem "wantAuthorityFrom" false) (mem "unifyIndex" false))))
(DUse false (UseGroup ("types" "tc_held") ((mem "JoinContext" true))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "freshAuthvar" false) (mem "occursAdjust" false) (mem "optionOrFresh" false) (mem "tyvarLevel" false) (mem "freshInferenceEffvar" false) (mem "openRow" false) (mem "freshVar" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "authConsts" false) (mem "authDomainTop" false) (mem "authIsTop" false) (mem "authNorm" false) (mem "authTop" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" true) (mem "effrowNorm" false))))
(DUse false (UseGroup ("types" "repr") ((mem "noTypeNames" false) (mem "Mono" true) (mem "Tyvar" true) (mem "normalize" false) (mem "ppAuthority" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DUse false (UseGroup ("types" "effect_values") ((mem "joinProducedEnvelope" false))))
(DUse false (UseGroup ("types" "effect_infer") ((mem "typeAuthority" false))))
(DUse false (UseAlias ("types" "effect_solver") "EffectSolver"))
(DTypeSig true "wantSlotAuthority" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit"))))))
(DFunDef false "wantSlotAuthority" ((PVar "mctx") (PVar "xt") (PVar "lower") (PVar "q")) (EMatch (EApp (EApp (EApp (EVar "slotOrderRefusal") (EVar "xt")) (EVar "lower")) (EVar "q")) (arm (PCon "Some" (PTuple (PVar "p") (PVar "bound"))) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TAuthority")) (EFieldAccess (EVar "mctx") "mcLoc")) (EApp (EApp (EApp (EApp (EApp (EVar "orderRefusalMsg") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value")) (EApp (EApp (EApp (EVar "ppAuthority") (EApp (EVar "Ref") (EVar "noTypeNames"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EVar "q"))) (EApp (EApp (EVar "labelHere") (EVar "mctx")) (EVar "p"))) (EVar "bound")) (EVar "p")))) (arm (PCon "None") () (EMatch (EApp (EVar "normalize") (EVar "xt")) (arm (PCon "TQual" PWild (PVar "own")) ((GBool (EApp (EVar "authIsTop") (EVar "lower")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "wantAuthorityFrom") (EVar "mctx")) (EVar "None")) (EApp (EVar "Some") (EVar "own"))) (EVar "False")) (EVar "lower")) (EVar "q"))) (arm PWild () (EApp (EApp (EApp (EVar "wantAuthority") (EVar "mctx")) (EVar "lower")) (EVar "q")))))))
(DTypeSig true "unknownAtSlot" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "Authority") (TyCon "Unit"))))))
(DFunDef false "unknownAtSlot" ((PVar "dyn") (PVar "xt") (PVar "d") (PVar "q")) (EMatch (EApp (EVar "normalize") (EVar "xt")) (arm (PCon "TVar" PWild) () (EBlock (DoLet false false (PVar "own") (EApp (EVar "AVar") (EApp (EApp (EApp (EVar "freshAuthvar") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "authDomainTop") (EVar "q"))) (EVar "None")))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "xt")) (EApp (EApp (EVar "TQual") (EVar "d")) (EVar "own")))))) (arm PWild () (ELit LUnit))))
(DTypeSig false "slotOrderRefusal" (TyFun (TyCon "Mono") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyTuple (TyCon "Param") (TyCon "Param")))))))
(DFunDef false "slotOrderRefusal" ((PVar "xt") (PVar "lower") (PVar "q")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "xt")) (EApp (EVar "authConsts") (EApp (EVar "authNorm") (EVar "q")))) (arm (PTuple (PCon "TQual" PWild (PVar "own")) (PCon "Some" (PCons (PVar "bound") PWild))) ((GBool (EBinOp "&&" (EApp (EVar "authIsTop") (EVar "lower")) (EApp (EVar "not") (EApp (EVar "authIsTop") (EVar "q")))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (ETuple (EVar "p") (EVar "bound")))) (EApp (EApp (EVar "orderRefusal") (EVar "own")) (EVar "q")))) (arm PWild () (EVar "None"))))
(DTypeSig true "unifyInto" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "unifyInto" ((PVar "dyn") (PVar "pos") (PVar "e") (PVar "a")) (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoOrd") (EVar "dyn")) (EVar "SlotFirst")) (EVar "pos")) (EVar "e")) (EVar "a")))
(DData Public "OperandOrder" () ((variant "SlotFirst" (ConPos)) (variant "ValueFirst" (ConPos))) ())
(DTypeSig true "unifyIntoOrd" (TyFun (TyCon "DynCtx") (TyFun (TyCon "OperandOrder") (TyFun (TyCon "Bool") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "unifyIntoOrd" ((PVar "dyn") (PVar "valueFirst") (PVar "pos") (PVar "e") (PVar "a")) (EBlock (DoExpr (EIf (EBinOp "||" (EApp (EVar "monoHasPackedArrow") (EVar "e")) (EApp (EVar "monoHasPackedArrow") (EVar "a"))) (EIf (EVar "pos") (EApp (EApp (EApp (EApp (EVar "recordFileValueFlow") (EFieldAccess (EVar "dyn") "dcModule")) (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc")) (EVar "e")) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "recordFileValueFlow") (EFieldAccess (EVar "dyn") "dcModule")) (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc")) (EVar "a")) (EVar "e"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "valueFirst")) (EVar "pos")) (EVar "e")) (EVar "a")))))
(DTypeSig false "unifyIntoStep" (TyFun (TyCon "DynCtx") (TyFun (TyCon "OperandOrder") (TyFun (TyCon "Bool") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "unifyIntoStep" ((PVar "dyn") (PVar "valueFirst") (PVar "pos") (PVar "e") (PVar "a")) (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoN") (EVar "dyn")) (EVar "valueFirst")) (EVar "pos")) (EApp (EVar "normalize") (EVar "e"))) (EApp (EVar "normalize") (EVar "a"))))
(DTypeSig false "unifyIntoN" (TyFun (TyCon "DynCtx") (TyFun (TyCon "OperandOrder") (TyFun (TyCon "Bool") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild (PCon "True") (PCon "TVar" (PVar "cell")) (PAs "lower" (PCon "TFun" PWild PWild PWild))) (EApp (EApp (EApp (EVar "bindValueUpper") (EVar "dyn")) (EVar "cell")) (EVar "lower")))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild (PCon "True") (PCon "TVar" (PVar "cell")) (PAs "lower" (PCon "TApp" PWild PWild))) (EApp (EApp (EApp (EVar "bindValueUpper") (EVar "dyn")) (EVar "cell")) (EVar "lower")))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild (PCon "False") (PAs "lower" (PCon "TFun" PWild PWild PWild)) (PCon "TVar" (PVar "cell"))) (EApp (EApp (EApp (EVar "bindValueUpper") (EVar "dyn")) (EVar "cell")) (EVar "lower")))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild (PCon "False") (PAs "lower" (PCon "TApp" PWild PWild)) (PCon "TVar" (PVar "cell"))) (EApp (EApp (EApp (EVar "bindValueUpper") (EVar "dyn")) (EVar "cell")) (EVar "lower")))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild (PCon "True") (PCon "TVar" (PVar "cell")) (PAs "lower" (PCon "TQual" PWild PWild))) (EApp (EApp (EApp (EVar "bindValueUpper") (EVar "dyn")) (EVar "cell")) (EVar "lower")))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild (PCon "False") (PAs "lower" (PCon "TQual" PWild PWild)) (PCon "TVar" (PVar "cell"))) (EApp (EApp (EApp (EVar "bindValueUpper") (EVar "dyn")) (EVar "cell")) (EVar "lower")))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild PWild (PCon "TVar" (PVar "cell")) (PAs "t" (PCon "TQual" PWild PWild))) (EApp (EApp (EApp (EVar "bindVar") (EVar "dyn")) (EVar "cell")) (EVar "t")))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild PWild (PAs "t" (PCon "TQual" PWild PWild)) (PCon "TVar" (PVar "cell"))) (EApp (EApp (EApp (EVar "bindVar") (EVar "dyn")) (EVar "cell")) (EVar "t")))
(DFunDef false "unifyIntoN" ((PVar "dyn") (PVar "vf") (PVar "pos") (PCon "TQual" (PVar "e") (PVar "qe")) (PCon "TQual" (PVar "a") (PVar "qa"))) (EBlock (DoExpr (EIf (EVar "pos") (EApp (EApp (EApp (EVar "wantAuthority") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "qa")) (EVar "qe")) (EApp (EApp (EApp (EVar "wantAuthority") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "qe")) (EVar "qa")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "vf")) (EVar "pos")) (EVar "e")) (EVar "a")))))
(DFunDef false "unifyIntoN" ((PVar "dyn") (PVar "vf") (PVar "pos") (PCon "TQual" (PVar "e") (PVar "qe")) (PVar "a")) (EBlock (DoExpr (EIf (EVar "pos") (EApp (EApp (EApp (EVar "wantAuthority") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "authTop") (EApp (EVar "authDomainTop") (EVar "qe")))) (EVar "qe")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "vf")) (EVar "pos")) (EVar "e")) (EVar "a")))))
(DFunDef false "unifyIntoN" ((PVar "dyn") (PVar "vf") (PVar "pos") (PVar "e") (PCon "TQual" (PVar "a") (PVar "qa"))) (EBlock (DoExpr (EIf (EVar "pos") (ELit LUnit) (EApp (EApp (EApp (EVar "wantAuthority") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "authTop") (EApp (EVar "authDomainTop") (EVar "qa")))) (EVar "qa")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "vf")) (EVar "pos")) (EVar "e")) (EVar "a")))))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild PWild (PCon "TAuth" (PVar "qe")) (PCon "TAuth" (PVar "qa"))) (EApp (EApp (EApp (EVar "unifyIndex") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "qa")) (EVar "qe")))
(DFunDef false "unifyIntoN" ((PVar "dyn") (PVar "vf") (PVar "pos") (PCon "TFun" (PVar "e1") (PVar "er") (PVar "e2")) (PCon "TFun" (PVar "a1") (PVar "ar") (PVar "a2"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "vf")) (EApp (EVar "not") (EVar "pos"))) (EVar "e1")) (EVar "a1"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "rowInto") (EVar "dyn")) (EVar "pos")) (EApp (EVar "effrowNorm") (EVar "er"))) (EApp (EVar "effrowNorm") (EVar "ar")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "vf")) (EVar "pos")) (EVar "e2")) (EVar "a2")))))
(DFunDef false "unifyIntoN" ((PVar "dyn") (PVar "vf") (PVar "pos") (PAs "e" (PCon "TApp" (PVar "e1") (PVar "e2"))) (PAs "a" (PCon "TApp" (PVar "a1") (PVar "a2")))) (EIf (EApp (EApp (EVar "spineHeadsClash") (EVar "e")) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "unifyOrdered") (EVar "dyn")) (EVar "vf")) (EVar "e")) (EVar "a")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "slotVariance") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "e1")) (arm (PCon "SlotCovariant") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "vf")) (EVar "pos")) (EVar "e1")) (EVar "a1"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "vf")) (EVar "pos")) (EVar "e2")) (EVar "a2"))))) (arm (PCon "SlotFixed") () (EApp (EApp (EApp (EApp (EVar "unifyOrdered") (EVar "dyn")) (EVar "vf")) (EVar "e")) (EVar "a"))) (arm (PCon "SlotUnseen") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoUnseen") (EVar "dyn")) (EVar "vf")) (EVar "pos")) (EVar "e1")) (EVar "e2")) (EVar "a1")) (EVar "a2")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "unifyIntoN" ((PVar "dyn") (PVar "vf") PWild (PVar "e") (PVar "a")) (EApp (EApp (EApp (EApp (EVar "unifyOrdered") (EVar "dyn")) (EVar "vf")) (EVar "e")) (EVar "a")))
(DTypeSig false "unifyIntoUnseen" (TyFun (TyCon "DynCtx") (TyFun (TyCon "OperandOrder") (TyFun (TyCon "Bool") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))))
(DFunDef false "unifyIntoUnseen" ((PVar "dyn") (PVar "vf") (PVar "pos") (PVar "e1") (PVar "e2") (PVar "a1") (PVar "a2")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "unifyOrdered") (EVar "dyn")) (EVar "vf")) (EVar "e1")) (EVar "a1"))) (DoExpr (EMatch (EApp (EApp (EVar "slotVariance") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "e1")) (arm (PCon "SlotCovariant") () (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "vf")) (EVar "pos")) (EVar "e2")) (EVar "a2"))) (arm (POr (PCon "SlotFixed") (PCon "SlotUnseen")) () (EApp (EApp (EApp (EApp (EVar "unifyOrdered") (ERecordUpdate (EVar "dyn") ((fa "dcNonCovariant" (EVar "True"))))) (EVar "vf")) (EVar "e2")) (EVar "a2")))))))
(DTypeSig false "bindValueUpper" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "bindValueUpper" ((PVar "dyn") (PVar "cell") (PVar "lower")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "occursCheckFailed")) (EVar "False"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "occursAdjust") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "tyvarId") (EVar "cell"))) (EApp (EVar "tyvarLevel") (EVar "cell"))) (EVar "lower"))) (DoExpr (EIf (EApp (EVar "not") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "occursCheckFailed") "value")) (EBlock (DoLet false false (PVar "upper") (EApp (EApp (EVar "optionOrFresh") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EApp (EVar "joinProducedEnvelope") (EApp (EApp (EApp (EVar "valueJoinOps") (EVar "dyn")) (EVar "JoinArgument")) (EVar "collectValueAllowance"))) (EListLit (ETuple (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc") (EVar "lower")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordFileValueFlow") (EFieldAccess (EVar "dyn") "dcModule")) (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc")) (EVar "upper")) (EVar "lower"))) (DoExpr (EApp (EApp (EApp (EVar "bindVar") (EVar "dyn")) (EVar "cell")) (EVar "upper")))) (ELit LUnit)))))
(DTypeSig false "collectValueAllowance" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyCon "EffRow"))))
(DFunDef false "collectValueAllowance" ((PVar "dyn") (PVar "rows")) (EBlock (DoLet false false (PVar "cell") (EApp (EApp (EVar "freshInferenceEffvar") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "EffectSolver.registerValueAllowance") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "effectSummaries")) (EVar "cell"))) (DoLet false false (PVar "upper") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "cell")))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "lower")) (EApp (EApp (EApp (EApp (EVar "rowInto") (EVar "dyn")) (EVar "True")) (EVar "upper")) (EVar "lower")))) (ELit LUnit)) (EVar "rows"))) (DoExpr (EVar "upper"))))
(DTypeSig false "unifyOrdered" (TyFun (TyCon "DynCtx") (TyFun (TyCon "OperandOrder") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "unifyOrdered" ((PVar "dyn") (PCon "ValueFirst") (PVar "e") (PVar "a")) (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "a")) (EVar "e")))
(DFunDef false "unifyOrdered" ((PVar "dyn") (PCon "SlotFirst") (PVar "e") (PVar "a")) (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "e")) (EVar "a")))
(DTypeSig true "applicationRowTyped" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "EffRow"))))))
(DFunDef false "applicationRowTyped" ((PVar "dyn") (PVar "ft") (PVar "xt") (PVar "result")) (EMatch (EApp (EVar "normalize") (EVar "ft")) (arm (PCon "TFun" (PVar "dom") (PVar "row") (PVar "res")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "argumentIntoTyped") (EVar "dyn")) (EVar "dom")) (EVar "xt"))) (DoExpr (EApp (EApp (EApp (EVar "bindFrom") (EVar "dyn")) (EVar "result")) (EVar "res"))) (DoExpr (EVar "row")))) (arm PWild () (EBlock (DoLet false false (PVar "unknown") (EApp (EApp (EVar "openRow") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "ft")) (EApp (EApp (EApp (EVar "TFun") (EVar "xt")) (EVar "unknown")) (EVar "result")))) (DoExpr (EVar "unknown"))))))
(DTypeSig false "argumentIntoTyped" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "argumentIntoTyped" ((PVar "dyn") (PVar "dom") (PVar "xt")) (EMatch (EApp (EVar "normalize") (EVar "dom")) (arm (PCon "TQual" (PVar "d") (PVar "q")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "unknownAtSlot") (EVar "dyn")) (EVar "xt")) (EVar "d")) (EVar "q"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "unifyInto") (EVar "dyn")) (EVar "True")) (EVar "d")) (EVar "xt"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "wantSlotAuthority") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "xt")) (EApp (EApp (EVar "typeAuthority") (EApp (EVar "authDomainTop") (EVar "q"))) (EVar "xt"))) (EVar "q"))))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "unifyInto") (EVar "dyn")) (EVar "True")) (EVar "dom")) (EVar "xt")))))
(DTypeSig true "operandSlot" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "operandSlot" ((PVar "dyn") (PVar "lt") (PVar "rt")) (EIf (EBinOp "||" (EApp (EVar "monoHasQualifier") (EMethodRef "lt")) (EApp (EVar "monoHasQualifier") (EVar "rt"))) (EBlock (DoLet false false (PVar "slot") (EApp (EApp (EVar "freshVar") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "unifyInto") (EVar "dyn")) (EVar "True")) (EVar "slot")) (EMethodRef "lt"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "unifyInto") (EVar "dyn")) (EVar "True")) (EVar "slot")) (EVar "rt"))) (DoExpr (EVar "slot"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt"))) (DoExpr (EMethodRef "lt")))))
(DTypeSig true "unifySourceDomains" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyFun (TyCon "Mono") (TyCon "DynCtx"))) (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "unifySourceDomains" ((PVar "dyn") (PVar "meeting") (PVar "arity") (PVar "owned") (PVar "actual")) (EIf (EBinOp "<=" (EVar "arity") (ELit (LInt 0))) (ELit LUnit) (EMatch (ETuple (EApp (EVar "normalize") (EVar "owned")) (EApp (EVar "normalize") (EVar "actual"))) (arm (PTuple (PCon "TFun" (PVar "domain") PWild (PVar "result")) (PCon "TFun" (PVar "param") PWild (PVar "body"))) () (EBlock (DoLet false false (PTuple (PVar "here") (PVar "later")) (EMatch (EVar "meeting") (arm (PCons (PVar "at") (PVar "rest")) () (ETuple (EApp (EVar "at") (EVar "domain")) (EVar "rest"))) (arm (PList) () (ETuple (EVar "dyn") (EListLit))))) (DoLet false false (PTuple (PVar "taken") (PVar "given")) (EApp (EApp (EApp (EVar "flowSides") (EVar "here")) (EVar "param")) (EVar "domain"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "here")) (EVar "given")) (EVar "taken"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifySourceDomains") (EVar "dyn")) (EVar "later")) (EBinOp "-" (EVar "arity") (ELit (LInt 1)))) (EVar "result")) (EVar "body"))))) (arm PWild () (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "owned")) (EVar "actual"))))))
