# META
source_lines=194
stages=DESUGAR,MARK
# SOURCE
-- tc_ambiguity: the goals of a closing binding whose instance nothing outside the binding can
-- choose: each is recorded again as a call's goal, which the undetermined-goal verdict judges.
--
-- Spec: DICT section 4.2 (discharge, OD2), section 6.2 (scheduling).
--
-- Closure rule: this module may not import `tc_solve_check` or a module above it.

import types.tc_solve.{enclosingVarIds}
import types.tc_goals.{
  Provenance(..), OblProjection(..), Predicate(..), UObligation(..)
}
import types.tc_types.{ModuleCtx}
import types.tc_recording.{recordOblAt}
import types.tc_method_env.{dispatchTyparams}
import types.tc_goal_preds.{dispatchMonosOf}
import types.tc_mono.{concreteHeadVarIds, containsI, monoUnboundIds}
import types.tc_vars.{monoUnboundVarLevels}
import frontend.ast.{Loc(..), Ty(..)}
import types.evidence.{ScopeId(..)}
import types.repr.{IfaceRef(..), Mono(..)}
import support.util.{filterList, isEmptyL}

-- Rejects an ambiguous method constraint.  A method obligation recorded inside a binding,
-- whose discriminating variable is unbound and appears nowhere in the binding's type, is
-- determined by no use of the binding: in `f x = reveal (make (reveal x))` with
-- `f : Thing a => a -> Int`, the result of `make` is tied neither to `a` nor to the result,
-- and two engines could choose two instances for it.
--
-- The dispatch type is recorded as a call obligation, whose check gives the verdict under
-- its own exemptions (`undeterminedGoalExempt`) and candidate count (`goalCandidates`), so
-- a goal one instance determines is accepted and `Num` is left to defaulting.  A variable is
-- passed over when:
--   * it is in the binding's type (`monoUnboundIds`), so a caller or an annotation fixes it;
--   * it is deeper than the group's level, so an inner binding generalized and checked it;
--   * it is below the boundary's `ngOuterBelow`, so it belongs to an enclosing binder and is
--     judged there (`v`'s type in `g v = let s = v[0]`);
--   * it also appears inside a dispatch type of this binding with a concrete head (`Set _a`
--     from a `Set {…}` literal), which fixes it when the program is emitted.
-- The span of the obligation goes with it, since no construct is around the check.
export
registerAmbiguousConstraintsOwnedBy : ModuleCtx ->
  Int ->
  Option Int ->
  List UObligation ->
  List Mono ->
  Unit
registerAmbiguousConstraintsOwnedBy mctx owner outerBelow obls monos =
  -- anchoredIds = every unbound var that appears inside a concrete-headed dispatch
  -- mono across this group's obligations (head-pinnable).
  let dispatchMonos = flatMap oblDispatchMonos obls
  let anchoredIds = flatMap concreteHeadVarIds dispatchMonos
  -- An enclosing binder's variable is that binder's question: its boundary sees
  -- the same goal with the variable in its own type.
  let enclosingIds = enclosingVarIds outerBelow dispatchMonos
  registerAmbiguousGo
    mctx
    obls
    owner
    (flatMap monoUnboundIds monos ++ enclosingIds)
    anchoredIds

-- the dispatch monos this obligation discriminates on (empty for Num, whose
-- ambiguity is handled by literal defaulting).
export
oblDispatchMonos : UObligation -> List Mono
oblDispatchMonos o = match o.oblProj
  OpProjected => []
  OpMethodOcc typarams mty occ _ =>
    oblDispatchMonosGo o.pred.iface.irName typarams mty occ
  OpExactReturn request =>
    oblDispatchMonosGo
      request.mrrIface.irName
      request.mrrTyparams
      request.mrrType
      request.mrrOccurrence
  OpNumLit _ => []

oblDispatchMonosGo : String -> List String -> Ty -> Mono -> List Mono
oblDispatchMonosGo iface typarams mty occ
  | iface == "Num" = []
  -- F0: dispatch/ambiguity keys off the RECEIVER (dispatch) typaram only, NOT every
  -- interface typaram.  A return-only typaram (`v` in `Get c v where get1 : c -> v`)
  -- is determined by the impl AFTER the receiver picks it, so it must never be
  -- registered as an independent impl-selection obligation — else the still-unbound
  -- `v`, which the selected instance determines later, is re-checked as a single-mono
  -- obligation with no matching impl (`No impl of Get for Int`).  dispatchTyparams
  -- = [first typaram], the same receiver classification argDispatchOfMethod uses.
  | otherwise = dispatchMonosOf (dispatchTyparams typarams) mty occ

registerAmbiguousGo : ModuleCtx ->
  List UObligation ->
  Int ->
  List Int ->
  List Int ->
  Unit
registerAmbiguousGo mctx xs0 groupLevel memberIds anchoredIds = go xs0
  where
    go [] = ()
    go (o :: rest) =
      match o.oblProj
        OpMethodOcc typarams mty occ _ =>
          registerOneAmbiguous
            mctx
            o.pred.iface
            typarams
            mty
            occ
            o.loc
            o.uoScope
            groupLevel
            memberIds
            anchoredIds
        OpExactReturn request =>
          registerOneAmbiguous
            mctx
            request.mrrIface
            request.mrrTyparams
            request.mrrType
            request.mrrOccurrence
            request.mrrLoc
            request.mrrScope
            groupLevel
            memberIds
            anchoredIds
        OpProjected => ()
        OpNumLit _ => ()
      go rest

-- For each of this obligation's DISPATCH monos (the interface-param positions, via
-- dispatchMonosOf — NOT the whole method type), register it as a call obligation
-- when it carries an escaped, unanchored this-group var.  Pushing the dispatch mono
-- (not the method type) is essential: the undetermined-goal verdict's guards
-- (`headTyconMono`, `allConcreteHeads`) inspect a bare dispatch
-- mono and do NOT traverse `TFun`, so a concrete-headed dispatch and a forwarded-
-- dict element var are correctly NOT flagged, while a bare-var dispatch with ≥2
-- impls and no anchor (`Thing t0` from `make`) IS rejected.
registerOneAmbiguous : ModuleCtx ->
  IfaceRef ->
  List String ->
  Ty ->
  Mono ->
  Option Loc ->
  ScopeId ->
  Int ->
  List Int ->
  List Int ->
  Unit
registerOneAmbiguous mctx iface typarams mty occ loc scope groupLevel memberIds anchoredIds
  | iface.irName == "Num" = ()
  -- F0: register call obligations for the RECEIVER (dispatch) typaram only — a
  -- return-only typaram is impl-determined, not an impl-selection key (see
  -- oblDispatchMonos).
  | otherwise =
    registerDispatchMonos
      mctx
      iface
      (dispatchMonosOf (dispatchTyparams typarams) mty occ)
      loc
      scope
      groupLevel
      memberIds
      anchoredIds

registerDispatchMonos : ModuleCtx ->
  IfaceRef ->
  List Mono ->
  Option Loc ->
  ScopeId ->
  Int ->
  List Int ->
  List Int ->
  Unit
registerDispatchMonos mctx iface xs0 loc scope lvl members anchors = go xs0
  where
    go [] = ()
    go (dm :: rest) =
      let ambig =
        filterList
          (p =>
            snd p <= lvl
              && not (containsI (fst p) members)
              && not (containsI (fst p) anchors))
          (monoUnboundVarLevels dm)
      if isEmptyL ambig then
        ()
      else
        recordOblAt
          mctx
          Predicate { iface = iface, args = [dm] }
          0
          PCallSlot
          loc
          scope
      go rest
# DESUGAR
(DUse false (UseGroup ("types" "tc_solve") ((mem "enclosingVarIds" false))))
(DUse false (UseGroup ("types" "tc_goals") ((mem "Provenance" true) (mem "OblProjection" true) (mem "Predicate" true) (mem "UObligation" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_recording") ((mem "recordOblAt" false))))
(DUse false (UseGroup ("types" "tc_method_env") ((mem "dispatchTyparams" false))))
(DUse false (UseGroup ("types" "tc_goal_preds") ((mem "dispatchMonosOf" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "concreteHeadVarIds" false) (mem "containsI" false) (mem "monoUnboundIds" false))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "monoUnboundVarLevels" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Ty" true))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "isEmptyL" false))))
(DTypeSig true "registerAmbiguousConstraintsOwnedBy" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))))
(DFunDef false "registerAmbiguousConstraintsOwnedBy" ((PVar "mctx") (PVar "owner") (PVar "outerBelow") (PVar "obls") (PVar "monos")) (EBlock (DoLet false false (PVar "dispatchMonos") (EApp (EApp (EVar "flatMap") (EVar "oblDispatchMonos")) (EVar "obls"))) (DoLet false false (PVar "anchoredIds") (EApp (EApp (EVar "flatMap") (EVar "concreteHeadVarIds")) (EVar "dispatchMonos"))) (DoLet false false (PVar "enclosingIds") (EApp (EApp (EVar "enclosingVarIds") (EVar "outerBelow")) (EVar "dispatchMonos"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "registerAmbiguousGo") (EVar "mctx")) (EVar "obls")) (EVar "owner")) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "monos")) (EVar "enclosingIds"))) (EVar "anchoredIds")))))
(DTypeSig true "oblDispatchMonos" (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyCon "Mono"))))
(DFunDef false "oblDispatchMonos" ((PVar "o")) (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpProjected") () (EListLit)) (arm (PCon "OpMethodOcc" (PVar "typarams") (PVar "mty") (PVar "occ") PWild) () (EApp (EApp (EApp (EApp (EVar "oblDispatchMonosGo") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName")) (EVar "typarams")) (EVar "mty")) (EVar "occ"))) (arm (PCon "OpExactReturn" (PVar "request")) () (EApp (EApp (EApp (EApp (EVar "oblDispatchMonosGo") (EFieldAccess (EFieldAccess (EVar "request") "mrrIface") "irName")) (EFieldAccess (EVar "request") "mrrTyparams")) (EFieldAccess (EVar "request") "mrrType")) (EFieldAccess (EVar "request") "mrrOccurrence"))) (arm (PCon "OpNumLit" PWild) () (EListLit))))
(DTypeSig false "oblDispatchMonosGo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "oblDispatchMonosGo" ((PVar "iface") (PVar "typarams") (PVar "mty") (PVar "occ")) (EIf (EBinOp "==" (EVar "iface") (ELit (LString "Num"))) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "dispatchMonosOf") (EApp (EVar "dispatchTyparams") (EVar "typarams"))) (EVar "mty")) (EVar "occ")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "registerAmbiguousGo" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "registerAmbiguousGo" ((PVar "mctx") (PVar "xs0") (PVar "groupLevel") (PVar "memberIds") (PVar "anchoredIds")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "o") (PVar "rest"))) (EBlock (DoExpr (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpMethodOcc" (PVar "typarams") (PVar "mty") (PVar "occ") PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerOneAmbiguous") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "typarams")) (EVar "mty")) (EVar "occ")) (EFieldAccess (EVar "o") "loc")) (EFieldAccess (EVar "o") "uoScope")) (EVar "groupLevel")) (EVar "memberIds")) (EVar "anchoredIds"))) (arm (PCon "OpExactReturn" (PVar "request")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerOneAmbiguous") (EVar "mctx")) (EFieldAccess (EVar "request") "mrrIface")) (EFieldAccess (EVar "request") "mrrTyparams")) (EFieldAccess (EVar "request") "mrrType")) (EFieldAccess (EVar "request") "mrrOccurrence")) (EFieldAccess (EVar "request") "mrrLoc")) (EFieldAccess (EVar "request") "mrrScope")) (EVar "groupLevel")) (EVar "memberIds")) (EVar "anchoredIds"))) (arm (PCon "OpProjected") () (ELit LUnit)) (arm (PCon "OpNumLit" PWild) () (ELit LUnit)))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "registerOneAmbiguous" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit"))))))))))))
(DFunDef false "registerOneAmbiguous" ((PVar "mctx") (PVar "iface") (PVar "typarams") (PVar "mty") (PVar "occ") (PVar "loc") (PVar "scope") (PVar "groupLevel") (PVar "memberIds") (PVar "anchoredIds")) (EIf (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "Num"))) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerDispatchMonos") (EVar "mctx")) (EVar "iface")) (EApp (EApp (EApp (EVar "dispatchMonosOf") (EApp (EVar "dispatchTyparams") (EVar "typarams"))) (EVar "mty")) (EVar "occ"))) (EVar "loc")) (EVar "scope")) (EVar "groupLevel")) (EVar "memberIds")) (EVar "anchoredIds")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "registerDispatchMonos" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit"))))))))))
(DFunDef false "registerDispatchMonos" ((PVar "mctx") (PVar "iface") (PVar "xs0") (PVar "loc") (PVar "scope") (PVar "lvl") (PVar "members") (PVar "anchors")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "dm") (PVar "rest"))) (EBlock (DoLet false false (PVar "ambig") (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EBinOp "&&" (EBinOp "&&" (EBinOp "<=" (EApp (EVar "snd") (EVar "p")) (EVar "lvl")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EApp (EVar "fst") (EVar "p"))) (EVar "members")))) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EApp (EVar "fst") (EVar "p"))) (EVar "anchors")))))) (EApp (EVar "monoUnboundVarLevels") (EVar "dm")))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "ambig")) (ELit LUnit) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordOblAt") (EVar "mctx")) (ERecordCreate "Predicate" ((fa "iface" (EVar "iface")) (fa "args" (EListLit (EVar "dm")))))) (ELit (LInt 0))) (EVar "PCallSlot")) (EVar "loc")) (EVar "scope")))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
# MARK
(DUse false (UseGroup ("types" "tc_solve") ((mem "enclosingVarIds" false))))
(DUse false (UseGroup ("types" "tc_goals") ((mem "Provenance" true) (mem "OblProjection" true) (mem "Predicate" true) (mem "UObligation" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_recording") ((mem "recordOblAt" false))))
(DUse false (UseGroup ("types" "tc_method_env") ((mem "dispatchTyparams" false))))
(DUse false (UseGroup ("types" "tc_goal_preds") ((mem "dispatchMonosOf" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "concreteHeadVarIds" false) (mem "containsI" false) (mem "monoUnboundIds" false))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "monoUnboundVarLevels" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Ty" true))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "isEmptyL" false))))
(DTypeSig true "registerAmbiguousConstraintsOwnedBy" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))))
(DFunDef false "registerAmbiguousConstraintsOwnedBy" ((PVar "mctx") (PVar "owner") (PVar "outerBelow") (PVar "obls") (PVar "monos")) (EBlock (DoLet false false (PVar "dispatchMonos") (EApp (EApp (EDictApp "flatMap") (EVar "oblDispatchMonos")) (EVar "obls"))) (DoLet false false (PVar "anchoredIds") (EApp (EApp (EDictApp "flatMap") (EVar "concreteHeadVarIds")) (EVar "dispatchMonos"))) (DoLet false false (PVar "enclosingIds") (EApp (EApp (EVar "enclosingVarIds") (EVar "outerBelow")) (EVar "dispatchMonos"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "registerAmbiguousGo") (EVar "mctx")) (EVar "obls")) (EVar "owner")) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "monos")) (EVar "enclosingIds"))) (EVar "anchoredIds")))))
(DTypeSig true "oblDispatchMonos" (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyCon "Mono"))))
(DFunDef false "oblDispatchMonos" ((PVar "o")) (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpProjected") () (EListLit)) (arm (PCon "OpMethodOcc" (PVar "typarams") (PVar "mty") (PVar "occ") PWild) () (EApp (EApp (EApp (EApp (EVar "oblDispatchMonosGo") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName")) (EVar "typarams")) (EVar "mty")) (EVar "occ"))) (arm (PCon "OpExactReturn" (PVar "request")) () (EApp (EApp (EApp (EApp (EVar "oblDispatchMonosGo") (EFieldAccess (EFieldAccess (EVar "request") "mrrIface") "irName")) (EFieldAccess (EVar "request") "mrrTyparams")) (EFieldAccess (EVar "request") "mrrType")) (EFieldAccess (EVar "request") "mrrOccurrence"))) (arm (PCon "OpNumLit" PWild) () (EListLit))))
(DTypeSig false "oblDispatchMonosGo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "oblDispatchMonosGo" ((PVar "iface") (PVar "typarams") (PVar "mty") (PVar "occ")) (EIf (EBinOp "==" (EVar "iface") (ELit (LString "Num"))) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "dispatchMonosOf") (EApp (EVar "dispatchTyparams") (EVar "typarams"))) (EVar "mty")) (EVar "occ")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "registerAmbiguousGo" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "registerAmbiguousGo" ((PVar "mctx") (PVar "xs0") (PVar "groupLevel") (PVar "memberIds") (PVar "anchoredIds")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "o") (PVar "rest"))) (EBlock (DoExpr (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpMethodOcc" (PVar "typarams") (PVar "mty") (PVar "occ") PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerOneAmbiguous") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "typarams")) (EVar "mty")) (EVar "occ")) (EFieldAccess (EVar "o") "loc")) (EFieldAccess (EVar "o") "uoScope")) (EVar "groupLevel")) (EVar "memberIds")) (EVar "anchoredIds"))) (arm (PCon "OpExactReturn" (PVar "request")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerOneAmbiguous") (EVar "mctx")) (EFieldAccess (EVar "request") "mrrIface")) (EFieldAccess (EVar "request") "mrrTyparams")) (EFieldAccess (EVar "request") "mrrType")) (EFieldAccess (EVar "request") "mrrOccurrence")) (EFieldAccess (EVar "request") "mrrLoc")) (EFieldAccess (EVar "request") "mrrScope")) (EVar "groupLevel")) (EVar "memberIds")) (EVar "anchoredIds"))) (arm (PCon "OpProjected") () (ELit LUnit)) (arm (PCon "OpNumLit" PWild) () (ELit LUnit)))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "registerOneAmbiguous" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit"))))))))))))
(DFunDef false "registerOneAmbiguous" ((PVar "mctx") (PVar "iface") (PVar "typarams") (PVar "mty") (PVar "occ") (PVar "loc") (PVar "scope") (PVar "groupLevel") (PVar "memberIds") (PVar "anchoredIds")) (EIf (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "Num"))) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerDispatchMonos") (EVar "mctx")) (EVar "iface")) (EApp (EApp (EApp (EVar "dispatchMonosOf") (EApp (EVar "dispatchTyparams") (EVar "typarams"))) (EVar "mty")) (EVar "occ"))) (EVar "loc")) (EVar "scope")) (EVar "groupLevel")) (EVar "memberIds")) (EVar "anchoredIds")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "registerDispatchMonos" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit"))))))))))
(DFunDef false "registerDispatchMonos" ((PVar "mctx") (PVar "iface") (PVar "xs0") (PVar "loc") (PVar "scope") (PVar "lvl") (PVar "members") (PVar "anchors")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "dm") (PVar "rest"))) (EBlock (DoLet false false (PVar "ambig") (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EBinOp "&&" (EBinOp "&&" (EBinOp "<=" (EApp (EVar "snd") (EVar "p")) (EVar "lvl")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EApp (EVar "fst") (EVar "p"))) (EVar "members")))) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EApp (EVar "fst") (EVar "p"))) (EVar "anchors")))))) (EApp (EVar "monoUnboundVarLevels") (EVar "dm")))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "ambig")) (ELit LUnit) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordOblAt") (EVar "mctx")) (ERecordCreate "Predicate" ((fa "iface" (EVar "iface")) (fa "args" (EListLit (EVar "dm")))))) (ELit (LInt 0))) (EVar "PCallSlot")) (EVar "loc")) (EVar "scope")))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
