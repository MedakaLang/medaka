# META
source_lines=253
stages=DESUGAR,MARK
# SOURCE
-- tc_joins: the type of a value that one of several branches gives: deferring the join while
-- the branches leave its shape open, and settling the pending ones as shapes arrive or a level
-- closes.
--
-- Spec: EFFECTS section 6.8 (covariant joins).
--
-- Closure rule: this module may not import `tc_unify_into` or a module above it.

import types.tc_unify.{settleShapedJoins, unifyIn, joinDyn}
import types.tc_types.{DynCtx(..), PendingJoin(..), ModuleCtx}
import types.tc_recording.{recordFileValueFlow}
import types.tc_slot_variance.{producedSlotCovariants}
import types.tc_mono.{
  monoClosed, joinCellOf, monoUnboundIds, rootIdOf, tyvarId, isUnboundTvar
}
import types.tc_unify_authority.{wantAuthority}
import types.tc_held.{JoinContext(..)}
import types.tc_vars.{
  optionOrFresh, freshAuthvar, freshVar, openRow, lowerTyvarLevel, tyvarLevel
}
import types.effect_authority.{Authority(..), authDomainTop}
import types.effect_rows.{EffRow(..), collectRows}
import types.repr.{Mono(..), normalize}
import frontend.ast.{Loc(..)}
import map.{Map}
import types.effect_domain.{Param(..)}
import types.effect_values.{ValueJoinOps(..), joinProduced, resolveDeferredJoin}
import support.util.{allList, anyList, isNonEmptyL, listLen, reverseL}
import list.{partition}
import types.effect_solver as EffectSolver
import map as IdMap

-- Inference owns source locations and variance metadata; effect_values owns
-- the structural join. Unknown constructor slots remain exact.
export
joinValueTypes : DynCtx -> JoinContext -> List (Option Loc, Mono) -> Mono
joinValueTypes dyn context values =
  let upper =
    optionOrFresh
      dyn.dcModule
      (joinProduced
        (valueJoinOps dyn context (_ =>
          collectRows (joinCellOf dyn.dcModule.mcGraph)))
        values)
  each ((loc, lower) => recordFileValueFlow dyn.dcModule loc upper lower) values
  upper

export
valueJoinOps : DynCtx ->
  JoinContext ->
  (DynCtx -> List EffRow -> EffRow) ->
  ValueJoinOps (Option Loc)
valueJoinOps dyn context collector =
  let ops = decidingJoinOps dyn context collector
  { ops | vjoDefer = values => deferJoin dyn.dcModule context collector values }

-- The join services that decide on the spot: resolving a recorded join
-- must not record it again.
decidingJoinOps : DynCtx ->
  JoinContext ->
  (DynCtx -> List EffRow -> EffRow) ->
  ValueJoinOps (Option Loc)
decidingJoinOps dyn context collector = ValueJoinOps {
  vjoEqual = joinValueEqual dyn context,
  vjoCovariants = producedSlotCovariants dyn.dcModule,
  vjoFreshType = freshVar dyn.dcModule,
  vjoFreshRow = openRow dyn.dcModule,
  vjoCollectRows = collector dyn,
  vjoFreshAuth = top => AVar (freshAuthvar dyn.dcModule top None),
  vjoCollectAuth = collectAuthAllowance dyn.dcModule,
  vjoDefer = _ => None,
}

-- Alternatives with no shape yet (`if c then f else g` over two parameters)
-- are not equated: equality would give both the same latent row before a
-- later use shapes one of them.  Inside a binding scope the join is recorded
-- and decided when the scope closes (§6.8); outside one it is decided now.
deferJoin : ModuleCtx ->
  JoinContext ->
  (DynCtx -> List EffRow -> EffRow) ->
  List (Option Loc, Mono) ->
  Option Mono
deferJoin mctx context collector values =
  if EffectSolver.hasSummaryScope mctx.mcCells.effectSummaries
    && distinctVariables values then
    let result = freshVar mctx ()
    mctx.mcCells.pendingJoinsRef :=
      PendingJoin {
          pjResult = result,
          pjValues = values,
          pjLevel = mctx.mcCells.currentLevel.value,
          pjContext = context,
          pjCollector = collector,
        }
        :: mctx.mcCells.pendingJoinsRef.value
    mctx.mcCells.pendingJoinRoots :=
      IdMap.insert (rootIdOf result) () mctx.mcCells.pendingJoinRoots.value
    Some result
  else
    None

-- At least two different unshaped alternatives: a single alternative, or one
-- variable met on every branch, has nothing to join.
distinctVariables : List (Option Loc, Mono) -> Bool
distinctVariables values =
  let roots =
    fold
      (acc (_, value) => match normalize value
        TVar cell => IdMap.insert (tyvarId cell) () acc
        _ => acc)
      Map.empty
      values
  listLen (IdMap.keys roots) >= 2

-- Decide every join recorded at this level or deeper: the ones the closing
-- scope owns, which sit at the front of the list.  A top-level group decides
-- all of its joins, since the routes of the methods it uses are fixed when it
-- closes.  Newest first, so an outer join shapes its alternatives before an
-- inner join whose result is one of them is decided from that shape.
export
resolvePendingJoins : DynCtx -> Int -> Unit
resolvePendingJoins dyn level = go ()
  where
    go () = match dyn.dcModule.mcCells.pendingJoinsRef.value
      pj :: rest =>
        if pj.pjLevel >= level then
          dyn.dcModule.mcCells.pendingJoinsRef := rest
          resolvePendingJoin dyn pj
          go ()
      [] => ()

-- Decide the joins of the closing scope that have an alternative with a shape by now,
-- keeping the others.
export
resolveShapedJoins : DynCtx -> Unit
resolveShapedJoins dyn =
  let mctx = dyn.dcModule
  let level = mctx.mcCells.currentLevel.value
  let (shaped, kept) =
    partition
      (pj =>
        pj.pjLevel >= level
          && anyList (value => not (isUnboundTvar (snd value))) pj.pjValues)
      mctx.mcCells.pendingJoinsRef.value
  mctx.mcCells.pendingJoinsRef := kept
  each (resolvePendingJoin dyn) shaped

-- Decide the joins of the closing scope whose every alternative is closed, answering
-- the variables of their results.  What a closed alternative's rows and qualifiers come
-- to hold is collected by the join whenever it is decided; an open alternative could
-- still become a type with a row or qualifier of its own, so its join waits.
export
resolveClosedJoins : DynCtx -> List Int
resolveClosedJoins dyn =
  let mctx = dyn.dcModule
  let level = mctx.mcCells.currentLevel.value
  let (closed, kept) =
    partition
      (pj =>
        pj.pjLevel >= level
          && allList (value => monoClosed (snd value)) pj.pjValues)
      mctx.mcCells.pendingJoinsRef.value
  let reached = flatMap (pj => monoUnboundIds pj.pjResult) closed
  if isNonEmptyL closed then
    mctx.mcCells.pendingJoinsRef := kept
    each (resolvePendingJoin dyn) closed
  reached

-- Settle the joins a local binding scope recorded before the binding
-- generalizes.  A join whose alternatives are all still unshaped variables of
-- an enclosing level (the enclosing function's parameters) is handed to the
-- enclosing scope, its result lowered to that level so the binding cannot
-- generalize over it, exactly as equating it with those variables would; a
-- later use there may still shape an alternative.  Any other join is decided
-- now, including one whose result is already outer but which has a local
-- alternative: handing it out would let the binding generalize that
-- alternative while the join still constrains it.
export
settlePendingJoins : DynCtx -> Int -> Unit
settlePendingJoins dyn level =
  let postponed = settlePending dyn level []
  dyn.dcModule.mcCells.pendingJoinsRef :=
    reverseL postponed ++ dyn.dcModule.mcCells.pendingJoinsRef.value

settlePending : DynCtx -> Int -> List PendingJoin -> List PendingJoin
settlePending dyn level postponed0 = go postponed0
  where
    go postponed = match dyn.dcModule.mcCells.pendingJoinsRef.value
      pj :: rest =>
        if pj.pjLevel >= level then
          dyn.dcModule.mcCells.pendingJoinsRef := rest
          if joinOfOuterVariables level pj then
            lowerTyvarLevel dyn.dcModule (level - 1) pj.pjResult
            go ({ pj | pjLevel = level - 1 } :: postponed)
          else
            resolvePendingJoin dyn pj
            go postponed
        else
          postponed
      [] => postponed

joinOfOuterVariables : Int -> PendingJoin -> Bool
joinOfOuterVariables level pj =
  isUnboundTvar pj.pjResult
    && allList (value => isOuterVariable level (snd value)) pj.pjValues

isOuterVariable : Int -> Mono -> Bool
isOuterVariable level t = match normalize t
  TVar cell => tyvarLevel cell < level
  _ => False

-- A scope whose bindings do not generalize hands its recorded joins to the
-- enclosing scope.
export
postponePendingJoins : ModuleCtx -> Int -> Unit
postponePendingJoins mctx level =
  mctx.mcCells.pendingJoinsRef :=
    lowerPending level mctx.mcCells.pendingJoinsRef.value

lowerPending : Int -> List PendingJoin -> List PendingJoin
lowerPending level (pj :: rest)
  | pj.pjLevel >= level =
    { pj | pjLevel = level - 1 } :: lowerPending level rest
lowerPending _ pending = pending

-- Decide a join at the close of its scope.  A result a unification shaped
-- was decided then (`takeJoinsShapedBy`); one still shaped here is decided
-- the same way.
resolvePendingJoin : DynCtx -> PendingJoin -> Unit
resolvePendingJoin dyn pj = match normalize pj.pjResult
  TVar _ =>
    unifyIn
      dyn
      pj.pjResult
      (resolveDeferredJoin
        (decidingJoinOps dyn pj.pjContext pj.pjCollector)
        pj.pjValues)
  _ => settleShapedJoins dyn [pj]

-- A receiving qualified slot's allowance: one flexible variable of the
-- current scope, bounded below by every value that reaches the slot.
collectAuthAllowance : ModuleCtx -> List Authority -> Authority
collectAuthAllowance mctx lowers =
  let top = match lowers
    q :: _ => authDomainTop q
    [] => PUnit
  let cell = freshAuthvar mctx top None
  fold (_ q => wantAuthority mctx q (AVar cell)) () lowers
  AVar cell

joinValueEqual : DynCtx -> JoinContext -> Option Loc -> Mono -> Mono -> Unit
joinValueEqual outer context loc left right =
  unifyIn (joinDyn outer context loc left right) left right
# DESUGAR
(DUse false (UseGroup ("types" "tc_unify") ((mem "settleShapedJoins" false) (mem "unifyIn" false) (mem "joinDyn" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DynCtx" true) (mem "PendingJoin" true) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_recording") ((mem "recordFileValueFlow" false))))
(DUse false (UseGroup ("types" "tc_slot_variance") ((mem "producedSlotCovariants" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "monoClosed" false) (mem "joinCellOf" false) (mem "monoUnboundIds" false) (mem "rootIdOf" false) (mem "tyvarId" false) (mem "isUnboundTvar" false))))
(DUse false (UseGroup ("types" "tc_unify_authority") ((mem "wantAuthority" false))))
(DUse false (UseGroup ("types" "tc_held") ((mem "JoinContext" true))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "optionOrFresh" false) (mem "freshAuthvar" false) (mem "freshVar" false) (mem "openRow" false) (mem "lowerTyvarLevel" false) (mem "tyvarLevel" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "authDomainTop" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" true) (mem "collectRows" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DUse false (UseGroup ("types" "effect_values") ((mem "ValueJoinOps" true) (mem "joinProduced" false) (mem "resolveDeferredJoin" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "reverseL" false))))
(DUse false (UseGroup ("list") ((mem "partition" false))))
(DUse false (UseAlias ("types" "effect_solver") "EffectSolver"))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "joinValueTypes" (TyFun (TyCon "DynCtx") (TyFun (TyCon "JoinContext") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono"))) (TyCon "Mono")))))
(DFunDef false "joinValueTypes" ((PVar "dyn") (PVar "context") (PVar "values")) (EBlock (DoLet false false (PVar "upper") (EApp (EApp (EVar "optionOrFresh") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EApp (EVar "joinProduced") (EApp (EApp (EApp (EVar "valueJoinOps") (EVar "dyn")) (EVar "context")) (ELam (PWild) (EApp (EVar "collectRows") (EApp (EVar "joinCellOf") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")))))) (EVar "values")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "loc") (PVar "lower"))) (EApp (EApp (EApp (EApp (EVar "recordFileValueFlow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "loc")) (EVar "upper")) (EVar "lower")))) (EVar "values"))) (DoExpr (EVar "upper"))))
(DTypeSig true "valueJoinOps" (TyFun (TyCon "DynCtx") (TyFun (TyCon "JoinContext") (TyFun (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyCon "EffRow"))) (TyApp (TyCon "ValueJoinOps") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "valueJoinOps" ((PVar "dyn") (PVar "context") (PVar "collector")) (EBlock (DoLet false false (PVar "ops") (EApp (EApp (EApp (EVar "decidingJoinOps") (EVar "dyn")) (EVar "context")) (EVar "collector"))) (DoExpr (ERecordUpdate (EVar "ops") ((fa "vjoDefer" (ELam ((PVar "values")) (EApp (EApp (EApp (EApp (EVar "deferJoin") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "context")) (EVar "collector")) (EVar "values")))))))))
(DTypeSig false "decidingJoinOps" (TyFun (TyCon "DynCtx") (TyFun (TyCon "JoinContext") (TyFun (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyCon "EffRow"))) (TyApp (TyCon "ValueJoinOps") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "decidingJoinOps" ((PVar "dyn") (PVar "context") (PVar "collector")) (ERecordCreate "ValueJoinOps" ((fa "vjoEqual" (EApp (EApp (EVar "joinValueEqual") (EVar "dyn")) (EVar "context"))) (fa "vjoCovariants" (EApp (EVar "producedSlotCovariants") (EFieldAccess (EVar "dyn") "dcModule"))) (fa "vjoFreshType" (EApp (EVar "freshVar") (EFieldAccess (EVar "dyn") "dcModule"))) (fa "vjoFreshRow" (EApp (EVar "openRow") (EFieldAccess (EVar "dyn") "dcModule"))) (fa "vjoCollectRows" (EApp (EVar "collector") (EVar "dyn"))) (fa "vjoFreshAuth" (ELam ((PVar "top")) (EApp (EVar "AVar") (EApp (EApp (EApp (EVar "freshAuthvar") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "top")) (EVar "None"))))) (fa "vjoCollectAuth" (EApp (EVar "collectAuthAllowance") (EFieldAccess (EVar "dyn") "dcModule"))) (fa "vjoDefer" (ELam (PWild) (EVar "None"))))))
(DTypeSig false "deferJoin" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "JoinContext") (TyFun (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyCon "EffRow"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono"))) (TyApp (TyCon "Option") (TyCon "Mono")))))))
(DFunDef false "deferJoin" ((PVar "mctx") (PVar "context") (PVar "collector") (PVar "values")) (EIf (EBinOp "&&" (EApp (EVar "EffectSolver.hasSummaryScope") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EApp (EVar "distinctVariables") (EVar "values"))) (EBlock (DoLet false false (PVar "result") (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef")) (EBinOp "::" (ERecordCreate "PendingJoin" ((fa "pjResult" (EVar "result")) (fa "pjValues" (EVar "values")) (fa "pjLevel" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (fa "pjContext" (EVar "context")) (fa "pjCollector" (EVar "collector")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinRoots")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "rootIdOf") (EVar "result"))) (ELit LUnit)) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinRoots") "value")))) (DoExpr (EApp (EVar "Some") (EVar "result")))) (EVar "None")))
(DTypeSig false "distinctVariables" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono"))) (TyCon "Bool")))
(DFunDef false "distinctVariables" ((PVar "values")) (EBlock (DoLet false false (PVar "roots") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple PWild (PVar "value"))) (EMatch (EApp (EVar "normalize") (EVar "value")) (arm (PCon "TVar" (PVar "cell")) () (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "tyvarId") (EVar "cell"))) (ELit LUnit)) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EVar "Map.empty")) (EVar "values"))) (DoExpr (EBinOp ">=" (EApp (EVar "listLen") (EApp (EVar "IdMap.keys") (EVar "roots"))) (ELit (LInt 2))))))
(DTypeSig true "resolvePendingJoins" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "resolvePendingJoins" ((PVar "dyn") (PVar "level")) (ELetGroup ((lgb "go" (clause ((PLit LUnit)) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "pendingJoinsRef") "value") (arm (PCons (PVar "pj") (PVar "rest")) () (EIf (EBinOp ">=" (EFieldAccess (EVar "pj") "pjLevel") (EVar "level")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "pendingJoinsRef")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "resolvePendingJoin") (EVar "dyn")) (EVar "pj"))) (DoExpr (EApp (EVar "go") (ELit LUnit)))) (ELit LUnit))) (arm (PList) () (ELit LUnit)))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig true "resolveShapedJoins" (TyFun (TyCon "DynCtx") (TyCon "Unit")))
(DFunDef false "resolveShapedJoins" ((PVar "dyn")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "dyn") "dcModule")) (DoLet false false (PVar "level") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (DoLet false false (PTuple (PVar "shaped") (PVar "kept")) (EApp (EApp (EVar "partition") (ELam ((PVar "pj")) (EBinOp "&&" (EBinOp ">=" (EFieldAccess (EVar "pj") "pjLevel") (EVar "level")) (EApp (EApp (EVar "anyList") (ELam ((PVar "value")) (EApp (EVar "not") (EApp (EVar "isUnboundTvar") (EApp (EVar "snd") (EVar "value")))))) (EFieldAccess (EVar "pj") "pjValues"))))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef") "value"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef")) (EVar "kept"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "resolvePendingJoin") (EVar "dyn"))) (EVar "shaped")))))
(DTypeSig true "resolveClosedJoins" (TyFun (TyCon "DynCtx") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "resolveClosedJoins" ((PVar "dyn")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "dyn") "dcModule")) (DoLet false false (PVar "level") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (DoLet false false (PTuple (PVar "closed") (PVar "kept")) (EApp (EApp (EVar "partition") (ELam ((PVar "pj")) (EBinOp "&&" (EBinOp ">=" (EFieldAccess (EVar "pj") "pjLevel") (EVar "level")) (EApp (EApp (EVar "allList") (ELam ((PVar "value")) (EApp (EVar "monoClosed") (EApp (EVar "snd") (EVar "value"))))) (EFieldAccess (EVar "pj") "pjValues"))))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef") "value"))) (DoLet false false (PVar "reached") (EApp (EApp (EVar "flatMap") (ELam ((PVar "pj")) (EApp (EVar "monoUnboundIds") (EFieldAccess (EVar "pj") "pjResult")))) (EVar "closed"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "closed")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef")) (EVar "kept"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "resolvePendingJoin") (EVar "dyn"))) (EVar "closed")))) (ELit LUnit))) (DoExpr (EVar "reached"))))
(DTypeSig true "settlePendingJoins" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "settlePendingJoins" ((PVar "dyn") (PVar "level")) (EBlock (DoLet false false (PVar "postponed") (EApp (EApp (EApp (EVar "settlePending") (EVar "dyn")) (EVar "level")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "pendingJoinsRef")) (EBinOp "++" (EApp (EVar "reverseL") (EVar "postponed")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "pendingJoinsRef") "value"))))))
(DTypeSig false "settlePending" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PendingJoin")) (TyApp (TyCon "List") (TyCon "PendingJoin"))))))
(DFunDef false "settlePending" ((PVar "dyn") (PVar "level") (PVar "postponed0")) (ELetGroup ((lgb "go" (clause ((PVar "postponed")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "pendingJoinsRef") "value") (arm (PCons (PVar "pj") (PVar "rest")) () (EIf (EBinOp ">=" (EFieldAccess (EVar "pj") "pjLevel") (EVar "level")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "pendingJoinsRef")) (EVar "rest"))) (DoExpr (EIf (EApp (EApp (EVar "joinOfOuterVariables") (EVar "level")) (EVar "pj")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "lowerTyvarLevel") (EFieldAccess (EVar "dyn") "dcModule")) (EBinOp "-" (EVar "level") (ELit (LInt 1)))) (EFieldAccess (EVar "pj") "pjResult"))) (DoExpr (EApp (EVar "go") (EBinOp "::" (ERecordUpdate (EVar "pj") ((fa "pjLevel" (EBinOp "-" (EVar "level") (ELit (LInt 1)))))) (EVar "postponed"))))) (EBlock (DoExpr (EApp (EApp (EVar "resolvePendingJoin") (EVar "dyn")) (EVar "pj"))) (DoExpr (EApp (EVar "go") (EVar "postponed"))))))) (EVar "postponed"))) (arm (PList) () (EVar "postponed")))))) (EApp (EVar "go") (EVar "postponed0"))))
(DTypeSig false "joinOfOuterVariables" (TyFun (TyCon "Int") (TyFun (TyCon "PendingJoin") (TyCon "Bool"))))
(DFunDef false "joinOfOuterVariables" ((PVar "level") (PVar "pj")) (EBinOp "&&" (EApp (EVar "isUnboundTvar") (EFieldAccess (EVar "pj") "pjResult")) (EApp (EApp (EVar "allList") (ELam ((PVar "value")) (EApp (EApp (EVar "isOuterVariable") (EVar "level")) (EApp (EVar "snd") (EVar "value"))))) (EFieldAccess (EVar "pj") "pjValues"))))
(DTypeSig false "isOuterVariable" (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "isOuterVariable" ((PVar "level") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EBinOp "<" (EApp (EVar "tyvarLevel") (EVar "cell")) (EVar "level"))) (arm PWild () (EVar "False"))))
(DTypeSig true "postponePendingJoins" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "postponePendingJoins" ((PVar "mctx") (PVar "level")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef")) (EApp (EApp (EVar "lowerPending") (EVar "level")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef") "value"))))
(DTypeSig false "lowerPending" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PendingJoin")) (TyApp (TyCon "List") (TyCon "PendingJoin")))))
(DFunDef false "lowerPending" ((PVar "level") (PCons (PVar "pj") (PVar "rest"))) (EIf (EBinOp ">=" (EFieldAccess (EVar "pj") "pjLevel") (EVar "level")) (EBinOp "::" (ERecordUpdate (EVar "pj") ((fa "pjLevel" (EBinOp "-" (EVar "level") (ELit (LInt 1)))))) (EApp (EApp (EVar "lowerPending") (EVar "level")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "lowerPending" (PWild (PVar "pending")) (EVar "pending"))
(DTypeSig false "resolvePendingJoin" (TyFun (TyCon "DynCtx") (TyFun (TyCon "PendingJoin") (TyCon "Unit"))))
(DFunDef false "resolvePendingJoin" ((PVar "dyn") (PVar "pj")) (EMatch (EApp (EVar "normalize") (EFieldAccess (EVar "pj") "pjResult")) (arm (PCon "TVar" PWild) () (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EFieldAccess (EVar "pj") "pjResult")) (EApp (EApp (EVar "resolveDeferredJoin") (EApp (EApp (EApp (EVar "decidingJoinOps") (EVar "dyn")) (EFieldAccess (EVar "pj") "pjContext")) (EFieldAccess (EVar "pj") "pjCollector"))) (EFieldAccess (EVar "pj") "pjValues")))) (arm PWild () (EApp (EApp (EVar "settleShapedJoins") (EVar "dyn")) (EListLit (EVar "pj"))))))
(DTypeSig false "collectAuthAllowance" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Authority")) (TyCon "Authority"))))
(DFunDef false "collectAuthAllowance" ((PVar "mctx") (PVar "lowers")) (EBlock (DoLet false false (PVar "top") (EMatch (EVar "lowers") (arm (PCons (PVar "q") PWild) () (EApp (EVar "authDomainTop") (EVar "q"))) (arm (PList) () (EVar "PUnit")))) (DoLet false false (PVar "cell") (EApp (EApp (EApp (EVar "freshAuthvar") (EVar "mctx")) (EVar "top")) (EVar "None"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "q")) (EApp (EApp (EApp (EVar "wantAuthority") (EVar "mctx")) (EVar "q")) (EApp (EVar "AVar") (EVar "cell"))))) (ELit LUnit)) (EVar "lowers"))) (DoExpr (EApp (EVar "AVar") (EVar "cell")))))
(DTypeSig false "joinValueEqual" (TyFun (TyCon "DynCtx") (TyFun (TyCon "JoinContext") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "joinValueEqual" ((PVar "outer") (PVar "context") (PVar "loc") (PVar "left") (PVar "right")) (EApp (EApp (EApp (EVar "unifyIn") (EApp (EApp (EApp (EApp (EApp (EVar "joinDyn") (EVar "outer")) (EVar "context")) (EVar "loc")) (EVar "left")) (EVar "right"))) (EVar "left")) (EVar "right")))
# MARK
(DUse false (UseGroup ("types" "tc_unify") ((mem "settleShapedJoins" false) (mem "unifyIn" false) (mem "joinDyn" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DynCtx" true) (mem "PendingJoin" true) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_recording") ((mem "recordFileValueFlow" false))))
(DUse false (UseGroup ("types" "tc_slot_variance") ((mem "producedSlotCovariants" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "monoClosed" false) (mem "joinCellOf" false) (mem "monoUnboundIds" false) (mem "rootIdOf" false) (mem "tyvarId" false) (mem "isUnboundTvar" false))))
(DUse false (UseGroup ("types" "tc_unify_authority") ((mem "wantAuthority" false))))
(DUse false (UseGroup ("types" "tc_held") ((mem "JoinContext" true))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "optionOrFresh" false) (mem "freshAuthvar" false) (mem "freshVar" false) (mem "openRow" false) (mem "lowerTyvarLevel" false) (mem "tyvarLevel" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "authDomainTop" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" true) (mem "collectRows" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DUse false (UseGroup ("types" "effect_values") ((mem "ValueJoinOps" true) (mem "joinProduced" false) (mem "resolveDeferredJoin" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "reverseL" false))))
(DUse false (UseGroup ("list") ((mem "partition" false))))
(DUse false (UseAlias ("types" "effect_solver") "EffectSolver"))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "joinValueTypes" (TyFun (TyCon "DynCtx") (TyFun (TyCon "JoinContext") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono"))) (TyCon "Mono")))))
(DFunDef false "joinValueTypes" ((PVar "dyn") (PVar "context") (PVar "values")) (EBlock (DoLet false false (PVar "upper") (EApp (EApp (EVar "optionOrFresh") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EApp (EVar "joinProduced") (EApp (EApp (EApp (EVar "valueJoinOps") (EVar "dyn")) (EVar "context")) (ELam (PWild) (EApp (EVar "collectRows") (EApp (EVar "joinCellOf") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")))))) (EVar "values")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "loc") (PVar "lower"))) (EApp (EApp (EApp (EApp (EVar "recordFileValueFlow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "loc")) (EVar "upper")) (EVar "lower")))) (EVar "values"))) (DoExpr (EVar "upper"))))
(DTypeSig true "valueJoinOps" (TyFun (TyCon "DynCtx") (TyFun (TyCon "JoinContext") (TyFun (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyCon "EffRow"))) (TyApp (TyCon "ValueJoinOps") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "valueJoinOps" ((PVar "dyn") (PVar "context") (PVar "collector")) (EBlock (DoLet false false (PVar "ops") (EApp (EApp (EApp (EVar "decidingJoinOps") (EVar "dyn")) (EVar "context")) (EVar "collector"))) (DoExpr (ERecordUpdate (EVar "ops") ((fa "vjoDefer" (ELam ((PVar "values")) (EApp (EApp (EApp (EApp (EVar "deferJoin") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "context")) (EVar "collector")) (EVar "values")))))))))
(DTypeSig false "decidingJoinOps" (TyFun (TyCon "DynCtx") (TyFun (TyCon "JoinContext") (TyFun (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyCon "EffRow"))) (TyApp (TyCon "ValueJoinOps") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "decidingJoinOps" ((PVar "dyn") (PVar "context") (PVar "collector")) (ERecordCreate "ValueJoinOps" ((fa "vjoEqual" (EApp (EApp (EVar "joinValueEqual") (EVar "dyn")) (EVar "context"))) (fa "vjoCovariants" (EApp (EVar "producedSlotCovariants") (EFieldAccess (EVar "dyn") "dcModule"))) (fa "vjoFreshType" (EApp (EVar "freshVar") (EFieldAccess (EVar "dyn") "dcModule"))) (fa "vjoFreshRow" (EApp (EVar "openRow") (EFieldAccess (EVar "dyn") "dcModule"))) (fa "vjoCollectRows" (EApp (EVar "collector") (EVar "dyn"))) (fa "vjoFreshAuth" (ELam ((PVar "top")) (EApp (EVar "AVar") (EApp (EApp (EApp (EVar "freshAuthvar") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "top")) (EVar "None"))))) (fa "vjoCollectAuth" (EApp (EVar "collectAuthAllowance") (EFieldAccess (EVar "dyn") "dcModule"))) (fa "vjoDefer" (ELam (PWild) (EVar "None"))))))
(DTypeSig false "deferJoin" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "JoinContext") (TyFun (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyCon "EffRow"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono"))) (TyApp (TyCon "Option") (TyCon "Mono")))))))
(DFunDef false "deferJoin" ((PVar "mctx") (PVar "context") (PVar "collector") (PVar "values")) (EIf (EBinOp "&&" (EApp (EVar "EffectSolver.hasSummaryScope") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EApp (EVar "distinctVariables") (EVar "values"))) (EBlock (DoLet false false (PVar "result") (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef")) (EBinOp "::" (ERecordCreate "PendingJoin" ((fa "pjResult" (EVar "result")) (fa "pjValues" (EVar "values")) (fa "pjLevel" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (fa "pjContext" (EVar "context")) (fa "pjCollector" (EVar "collector")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinRoots")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "rootIdOf") (EVar "result"))) (ELit LUnit)) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinRoots") "value")))) (DoExpr (EApp (EVar "Some") (EVar "result")))) (EVar "None")))
(DTypeSig false "distinctVariables" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono"))) (TyCon "Bool")))
(DFunDef false "distinctVariables" ((PVar "values")) (EBlock (DoLet false false (PVar "roots") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple PWild (PVar "value"))) (EMatch (EApp (EVar "normalize") (EVar "value")) (arm (PCon "TVar" (PVar "cell")) () (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "tyvarId") (EVar "cell"))) (ELit LUnit)) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EVar "Map.empty")) (EVar "values"))) (DoExpr (EBinOp ">=" (EApp (EVar "listLen") (EApp (EVar "IdMap.keys") (EVar "roots"))) (ELit (LInt 2))))))
(DTypeSig true "resolvePendingJoins" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "resolvePendingJoins" ((PVar "dyn") (PVar "level")) (ELetGroup ((lgb "go" (clause ((PLit LUnit)) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "pendingJoinsRef") "value") (arm (PCons (PVar "pj") (PVar "rest")) () (EIf (EBinOp ">=" (EFieldAccess (EVar "pj") "pjLevel") (EVar "level")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "pendingJoinsRef")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "resolvePendingJoin") (EVar "dyn")) (EVar "pj"))) (DoExpr (EApp (EVar "go") (ELit LUnit)))) (ELit LUnit))) (arm (PList) () (ELit LUnit)))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig true "resolveShapedJoins" (TyFun (TyCon "DynCtx") (TyCon "Unit")))
(DFunDef false "resolveShapedJoins" ((PVar "dyn")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "dyn") "dcModule")) (DoLet false false (PVar "level") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (DoLet false false (PTuple (PVar "shaped") (PVar "kept")) (EApp (EApp (EVar "partition") (ELam ((PVar "pj")) (EBinOp "&&" (EBinOp ">=" (EFieldAccess (EVar "pj") "pjLevel") (EVar "level")) (EApp (EApp (EVar "anyList") (ELam ((PVar "value")) (EApp (EVar "not") (EApp (EVar "isUnboundTvar") (EApp (EVar "snd") (EVar "value")))))) (EFieldAccess (EVar "pj") "pjValues"))))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef") "value"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef")) (EVar "kept"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "resolvePendingJoin") (EVar "dyn"))) (EVar "shaped")))))
(DTypeSig true "resolveClosedJoins" (TyFun (TyCon "DynCtx") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "resolveClosedJoins" ((PVar "dyn")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "dyn") "dcModule")) (DoLet false false (PVar "level") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (DoLet false false (PTuple (PVar "closed") (PVar "kept")) (EApp (EApp (EVar "partition") (ELam ((PVar "pj")) (EBinOp "&&" (EBinOp ">=" (EFieldAccess (EVar "pj") "pjLevel") (EVar "level")) (EApp (EApp (EVar "allList") (ELam ((PVar "value")) (EApp (EVar "monoClosed") (EApp (EVar "snd") (EVar "value"))))) (EFieldAccess (EVar "pj") "pjValues"))))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef") "value"))) (DoLet false false (PVar "reached") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "pj")) (EApp (EVar "monoUnboundIds") (EFieldAccess (EVar "pj") "pjResult")))) (EVar "closed"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "closed")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef")) (EVar "kept"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "resolvePendingJoin") (EVar "dyn"))) (EVar "closed")))) (ELit LUnit))) (DoExpr (EVar "reached"))))
(DTypeSig true "settlePendingJoins" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "settlePendingJoins" ((PVar "dyn") (PVar "level")) (EBlock (DoLet false false (PVar "postponed") (EApp (EApp (EApp (EVar "settlePending") (EVar "dyn")) (EVar "level")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "pendingJoinsRef")) (EBinOp "++" (EApp (EVar "reverseL") (EVar "postponed")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "pendingJoinsRef") "value"))))))
(DTypeSig false "settlePending" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PendingJoin")) (TyApp (TyCon "List") (TyCon "PendingJoin"))))))
(DFunDef false "settlePending" ((PVar "dyn") (PVar "level") (PVar "postponed0")) (ELetGroup ((lgb "go" (clause ((PVar "postponed")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "pendingJoinsRef") "value") (arm (PCons (PVar "pj") (PVar "rest")) () (EIf (EBinOp ">=" (EFieldAccess (EVar "pj") "pjLevel") (EVar "level")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "pendingJoinsRef")) (EVar "rest"))) (DoExpr (EIf (EApp (EApp (EVar "joinOfOuterVariables") (EVar "level")) (EVar "pj")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "lowerTyvarLevel") (EFieldAccess (EVar "dyn") "dcModule")) (EBinOp "-" (EVar "level") (ELit (LInt 1)))) (EFieldAccess (EVar "pj") "pjResult"))) (DoExpr (EApp (EVar "go") (EBinOp "::" (ERecordUpdate (EVar "pj") ((fa "pjLevel" (EBinOp "-" (EVar "level") (ELit (LInt 1)))))) (EVar "postponed"))))) (EBlock (DoExpr (EApp (EApp (EVar "resolvePendingJoin") (EVar "dyn")) (EVar "pj"))) (DoExpr (EApp (EVar "go") (EVar "postponed"))))))) (EVar "postponed"))) (arm (PList) () (EVar "postponed")))))) (EApp (EVar "go") (EVar "postponed0"))))
(DTypeSig false "joinOfOuterVariables" (TyFun (TyCon "Int") (TyFun (TyCon "PendingJoin") (TyCon "Bool"))))
(DFunDef false "joinOfOuterVariables" ((PVar "level") (PVar "pj")) (EBinOp "&&" (EApp (EVar "isUnboundTvar") (EFieldAccess (EVar "pj") "pjResult")) (EApp (EApp (EVar "allList") (ELam ((PVar "value")) (EApp (EApp (EVar "isOuterVariable") (EVar "level")) (EApp (EVar "snd") (EVar "value"))))) (EFieldAccess (EVar "pj") "pjValues"))))
(DTypeSig false "isOuterVariable" (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "isOuterVariable" ((PVar "level") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EBinOp "<" (EApp (EVar "tyvarLevel") (EVar "cell")) (EVar "level"))) (arm PWild () (EVar "False"))))
(DTypeSig true "postponePendingJoins" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "postponePendingJoins" ((PVar "mctx") (PVar "level")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef")) (EApp (EApp (EVar "lowerPending") (EVar "level")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef") "value"))))
(DTypeSig false "lowerPending" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PendingJoin")) (TyApp (TyCon "List") (TyCon "PendingJoin")))))
(DFunDef false "lowerPending" ((PVar "level") (PCons (PVar "pj") (PVar "rest"))) (EIf (EBinOp ">=" (EFieldAccess (EVar "pj") "pjLevel") (EVar "level")) (EBinOp "::" (ERecordUpdate (EVar "pj") ((fa "pjLevel" (EBinOp "-" (EVar "level") (ELit (LInt 1)))))) (EApp (EApp (EVar "lowerPending") (EVar "level")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "lowerPending" (PWild (PVar "pending")) (EVar "pending"))
(DTypeSig false "resolvePendingJoin" (TyFun (TyCon "DynCtx") (TyFun (TyCon "PendingJoin") (TyCon "Unit"))))
(DFunDef false "resolvePendingJoin" ((PVar "dyn") (PVar "pj")) (EMatch (EApp (EVar "normalize") (EFieldAccess (EVar "pj") "pjResult")) (arm (PCon "TVar" PWild) () (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EFieldAccess (EVar "pj") "pjResult")) (EApp (EApp (EVar "resolveDeferredJoin") (EApp (EApp (EApp (EVar "decidingJoinOps") (EVar "dyn")) (EFieldAccess (EVar "pj") "pjContext")) (EFieldAccess (EVar "pj") "pjCollector"))) (EFieldAccess (EVar "pj") "pjValues")))) (arm PWild () (EApp (EApp (EVar "settleShapedJoins") (EVar "dyn")) (EListLit (EVar "pj"))))))
(DTypeSig false "collectAuthAllowance" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Authority")) (TyCon "Authority"))))
(DFunDef false "collectAuthAllowance" ((PVar "mctx") (PVar "lowers")) (EBlock (DoLet false false (PVar "top") (EMatch (EVar "lowers") (arm (PCons (PVar "q") PWild) () (EApp (EVar "authDomainTop") (EVar "q"))) (arm (PList) () (EVar "PUnit")))) (DoLet false false (PVar "cell") (EApp (EApp (EApp (EVar "freshAuthvar") (EVar "mctx")) (EVar "top")) (EVar "None"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "q")) (EApp (EApp (EApp (EVar "wantAuthority") (EVar "mctx")) (EVar "q")) (EApp (EVar "AVar") (EVar "cell"))))) (ELit LUnit)) (EVar "lowers"))) (DoExpr (EApp (EVar "AVar") (EVar "cell")))))
(DTypeSig false "joinValueEqual" (TyFun (TyCon "DynCtx") (TyFun (TyCon "JoinContext") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "joinValueEqual" ((PVar "outer") (PVar "context") (PVar "loc") (PVar "left") (PVar "right")) (EApp (EApp (EApp (EVar "unifyIn") (EApp (EApp (EApp (EApp (EApp (EVar "joinDyn") (EVar "outer")) (EVar "context")) (EVar "loc")) (EVar "left")) (EVar "right"))) (EVar "left")) (EVar "right")))
