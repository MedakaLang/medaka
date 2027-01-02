# META
source_lines=410
stages=DESUGAR,MARK
# SOURCE
-- tc_written_context: the judgment of a signature's context: each goal the body leaves must
-- follow from the constraints as written, a goal the annotation freezes waits for the module's
-- end, and one the context does not cover is reported with the constraint to add.
--
-- Spec: DICT section 4 `gen-sig`.
--
-- Closure rule: this module may not import `tc_solve_check` or a module above it.

import types.tc_solve.{
  givenReachable, goalIdsClaimed, improvementPool, uOblArgs, vectorReachable
}
import types.tc_diag_text.{sigVarGoalMsg, uncoveredGoalMsg, undecidedGoalMsg}
import types.tc_goals.{OblProjection(..), Predicate(..), UObligation(..)}
import types.tc_types.{ModuleCtx, siteFor}
import types.tc_diag.{pushNamingIface, writtenIfaceHere}
import types.tc_slots.{PredicateSlotArgs(..), PredicateSlot(..)}
import types.tc_solve_entail.{
  goalCandidates, goalRows, reqWalkStart, rowHeadMatchesByBinding, implMatchesU
}
import types.tc_boundary_goals.{
  AnnotatedGoal(..), HeldWrittenGoal(..), DeclaringBinder(..),
  WrittenContext(..)
}
import types.tc_state.{wAll, wPush, wRestore}
import types.tc_goal_preds.{PredAt(..)}
import types.tc_mono.{
  allConcreteHeads, containsI, monoUnboundIds, monoVarCells, sigCellsOf,
  sigRigidBindings, substMono, tyvarId, isUnboundTvar
}
import types.tc_residual.{goalResiduals}
import types.tc_env.{sameIfaceDecl}
import types.tc_undetermined.{
  reportUndeterminedNoImpl, reportUnreachedGoal, undeterminedGoalExempt,
  withHoles
}
import types.tc_vars.{freshVar, poisonVars}
import types.tc_solve_givens.{
  givenAnswers, goalGivenAt, slotsGivenWithin, contextTypesAt, hasIndexOutside,
  slotHasTypes, slotStates, predicateSlotKnownArgs
}
import support.diag_codes.{DiagCode(..)}
import types.evidence.{ScopeId(..)}
import types.repr.{IfaceRef(..), Mono(..), normalize}
import map.{Map}
import support.ordmap.{omEmpty, omFromNames, omHasKey, omSize, OrdMap}
import support.util.{allList, anyList, filterList, isEmptyL, isNonEmptyL}
import list.{reverse}
import map as IdMap

-- DICT-SEMANTICS §3: a declared variable is rigid in every matcher.  A goal that an
-- instance head accepts only by binding one needs it to be a specific type, which
-- the caller chooses, so the goal is rejected at its site unless the declared
-- context gives it.  The head matcher with [sigIds] free (`rowHeadMatchesByBinding` on
-- [args]) and the same matcher with them rigid disagree on exactly such a goal.
-- A binder runs it at its close over the goals recorded inside it, while its
-- declared variables are still free cells: a top-level group after improvement and
-- defaulting (`sccProtectedSignatureIds`), a method body after its own (the
-- method signature's variables), an expression annotation once the annotated
-- expression has met its written type.  A generalized local declares nothing a
-- programmer wrote, so it runs no check of its own: its goals are improved before
-- it generalizes (`settleLocalGoals`), its quantified variables turn rigid at
-- generalization (`declareRigidVars`), each goal improvement leaves on them stays in
-- its scheme, and each use poses that goal to the binder enclosing the use.
--
-- Every other goal over the declared variables must follow from the context (DICT §4
-- gen-sig): each step of its reduction asks the givens first, exactly, then the
-- instances, and a predicate left over the caller's variables alone is one the caller
-- never supplies.
--
-- A goal with a variable neither declared nor closed can change its answer when that
-- variable is bound: another instance head can then need a declared variable fixed, and
-- its reduction can leave a predicate the context does not give.  Such a goal is held, and
-- judged again once nothing in the module is left to bind the variable
-- (`settleWrittenGoals`).
export
checkWrittenContext : ModuleCtx -> WrittenContext -> List UObligation -> Unit
checkWrittenContext mctx ctx obls
  | omSize ctx.wcRigid == 0 = ()
  | otherwise = each (o => checkWrittenGoal mctx ctx o) obls

checkWrittenGoal : ModuleCtx -> WrittenContext -> UObligation -> Unit
checkWrittenGoal mctx ctx o =
  judgeWrittenGoal mctx ctx o
  let args = uOblArgs mctx.mcGraph o
  if annotationOwes mctx ctx o then
    mctx.mcCells.annotatedGoalsRef :=
      AnnotatedGoal { agContext = ctx, agGoal = o }
        :: mctx.mcCells.annotatedGoalsRef.value
  if goalIsOpen ctx args && mentionsDeclared ctx args then
    wPush mctx.mcCells.heldWrittenGoals HeldWrittenGoal {
      hwContext = ctx,
      hwGoal = o,
      hwFrozen = frozenAnnotationGoal mctx ctx o,
    }

-- Whether [ctx] is an annotation's, and one of its predicates has the types of the goal
-- [iface args], rows and authorities aside.  Those are solved at the boundaries around the
-- annotation, as a signature's body has its solved before its context is checked.
annotationHasTypes : WrittenContext -> IfaceRef -> List Mono -> Bool
annotationHasTypes ctx iface args = match ctx.wcBinder
  DeclaredByAnnotation _ => anyList (slotHasTypes iface args) ctx.wcGivens
  DeclaredBySignature | DeclaredByMethod _ _ => False

-- Whether the goal [o] has such types and no predicate is it at its rows and authorities.
annotationOwes : ModuleCtx -> WrittenContext -> UObligation -> Bool
annotationOwes mctx ctx o =
  let iface = o.pred.iface
  let args = map normalize (uOblArgs mctx.mcGraph o)
  annotationHasTypes ctx iface args
    && not (statedAsWritten mctx ctx o iface args)

-- Whether a predicate given to [ctx]'s body, or one that a binder inside it is given
-- around the goal [o], is the goal [iface args] with its rows and authorities.
statedAsWritten : ModuleCtx ->
  WrittenContext ->
  UObligation ->
  IfaceRef ->
  List Mono ->
  Bool
statedAsWritten mctx ctx o iface args = match ctx.wcBinder
  DeclaredByAnnotation outer =>
    anyList
        (slotStates iface args)
        (slotsGivenWithin mctx.mcGraph outer o.uoScope)
      || anyList (givenAnswers iface args) ctx.wcGivens
  DeclaredBySignature | DeclaredByMethod _ _ =>
    goalGivenAt mctx.mcGraph iface args o.uoScope
      || anyList (givenAnswers iface args) ctx.wcGivens

-- An annotated goal once every boundary has closed.  One that no predicate is at the rows
-- and authorities it was solved at is an instance's to answer, as a signature's is.
judgeAnnotatedGoal : ModuleCtx -> AnnotatedGoal -> Unit
judgeAnnotatedGoal mctx (AnnotatedGoal { agContext = ctx, agGoal = o }) =
  if annotationOwes mctx ctx o then match standingAnnotation ctx
    Some standing =>
      judgeGoalUnder mctx standing (statedAsWritten mctx standing o) o
    None => reportUncovered mctx ctx o (
      o.pred.iface,
      map normalize (uOblArgs mctx.mcGraph o),
    )

mentionsDeclared : WrittenContext -> List Mono -> Bool
mentionsDeclared ctx args =
  anyList
    (i => omHasKey (intToString i) ctx.wcVars)
    (flatMap monoUnboundIds args)

-- Whether some variable of [args] is none the binder's caller chooses.
goalIsOpen : WrittenContext -> List Mono -> Bool
goalIsOpen ctx args =
  anyList
    (i => not (omHasKey (intToString i) ctx.wcRigid))
    (flatMap monoUnboundIds args)

-- The goal and context of an annotation with its declared variables replaced by fresh
-- ones.  A signature's variables and a method's stay rigid past their binder, so their
-- goals need no copy.
frozenAnnotationGoal : ModuleCtx ->
  WrittenContext ->
  UObligation ->
  Option (WrittenContext, UObligation)
frozenAnnotationGoal mctx ctx o = match ctx.wcBinder
  DeclaredBySignature | DeclaredByMethod _ _ => None
  DeclaredByAnnotation _ =>
    let declared =
      flatMap
        ((_, _, vars) =>
          sigCellsOf ctx.wcVars (flatMap (snd >> monoVarCells) vars))
        ctx.wcVarMaps
    let fresh = map (c => (tyvarId c, freshVar mctx ())) declared
    let freeze = substMono mctx.mcGraph fresh [] []
    let ids =
      omFromNames
        (map intToString (flatMap (snd >> monoUnboundIds) fresh))
        omEmpty
    Some (
      { ctx |
        wcVarMaps =
          map
            ((name, ty, vars) => (name, ty, map ((v, m) => (v, freeze m)) vars))
            ctx.wcVarMaps,
        wcVars = ids,
        wcRigid = ids,
        wcGivens = map (slotAt freeze) ctx.wcGivens,
      },
      { o |
        pred = Predicate {
          iface = o.pred.iface,
          args = map freeze (uOblArgs mctx.mcGraph o),
        },
        oblProj = OpProjected,
      },
    )

-- [slot] with each argument it knows put through [f].
slotAt : (Mono -> Mono) -> PredicateSlot -> PredicateSlot
slotAt f slot = match slot.psArgs
  PSArgsKnown args => { slot | psArgs = PSArgsKnown (map f args) }
  PSArgsUnknown => slot

-- The module's held goals, judged again.  Every group has closed, so a variable that is
-- still open is a live root's, one of [liveIds], which only the graph can bind, or is
-- never bound.  A goal over the latter is refused when nothing in scope is one it could
-- become, whether or not a scheme quantifies them.  One that could become something is
-- refused too, unless a scheme leaves it to its uses.  The goals left to the graph are
-- returned, in the order they were held.
export
settleWrittenGoals : ModuleCtx ->
  Map Int Unit ->
  List (WrittenContext, UObligation)
settleWrittenGoals mctx liveIds =
  let annotated = reverse mctx.mcCells.annotatedGoalsRef.value
  mctx.mcCells.annotatedGoalsRef := []
  each (judgeAnnotatedGoal mctx) annotated
  let held = reverse (wAll mctx.mcCells.heldWrittenGoals)
  wRestore mctx.mcCells.heldWrittenGoals ([], 0)
  filterMap (settleWrittenGoal mctx liveIds) held

settleWrittenGoal : ModuleCtx ->
  Map Int Unit ->
  HeldWrittenGoal ->
  Option (WrittenContext, UObligation)
settleWrittenGoal mctx liveIds hw =
  let (ctx, o) = match hw.hwFrozen
    None => (hw.hwContext, hw.hwGoal)
    Some frozen => match standingAnnotation hw.hwContext
      Some ctx => (ctx, hw.hwGoal)
      None => frozen
  let args = map normalize (uOblArgs mctx.mcGraph o)
  let iface = o.pred.iface
  judgeWrittenGoal mctx ctx o
  if anyList (i => IdMap.has i liveIds) (flatMap monoUnboundIds args) then
    Some (ctx, o)
  else
    if goalIsOpen ctx args then
      refuseOpenWrittenGoal mctx ctx (PredAt iface args o.loc) o.uoScope
    None

refuseOpenWrittenGoal : ModuleCtx -> WrittenContext -> PredAt -> ScopeId -> Unit
refuseOpenWrittenGoal mctx ctx (goal@(PredAt iface args _)) scope =
  let rows = goalRows mctx iface args
  let isReached = isNonEmptyL (goalCandidates mctx omEmpty args rows)
  let isStated = statedForSome mctx ctx iface args scope
  if not (isReached || isStated) then
    reportUndeterminedNoImpl mctx goal
  else if undeterminedGoalExempt mctx iface args scope then
    ()
  else if not isReached then
    reportUnreachedGoal mctx ctx.wcRigid isStated goal
  else if mentionsDeclared ctx args
    && isEmptyL (goalCandidates mctx ctx.wcRigid args rows)
    && not isStated then
    reportNeedsSpecificType mctx ctx goal

-- Whether a given states the goal for some value of the variables the caller does not
-- choose, so that the written context does declare it.  [ctx]'s own predicates are asked
-- beside those in scope: an annotation's context has left the scope with its boundary.
statedForSome : ModuleCtx ->
  WrittenContext ->
  IfaceRef ->
  List Mono ->
  ScopeId ->
  Bool
statedForSome mctx ctx iface args scope =
  let states =
    slot =>
      sameIfaceDecl slot.psIface iface
        && vectorReachable
          mctx
          ctx.wcRigid
          args
          (predicateSlotKnownArgs slot.psArgs)
  anyList states ctx.wcGivens
    || givenReachable mctx ctx.wcRigid iface args scope

-- The annotation's context over its declared variables as they are now, while they are
-- still that many distinct variables.  A variable unified with another can have become
-- the other's cell.
standingAnnotation : WrittenContext -> Option WrittenContext
standingAnnotation ctx =
  let declared = flatMap ((_, _, vars) => map snd vars) ctx.wcVarMaps
  let ids =
    omFromNames (map intToString (flatMap monoUnboundIds declared)) omEmpty
  if allList isUnboundTvar (map normalize declared)
    && omSize ids == omSize ctx.wcVars then
    Some ({ ctx | wcVars = ids, wcRigid = ids })
  else
    None

-- Judges the goal as it stands: reports each predicate its reduction leaves over the
-- caller's variables alone that no given states.
export
judgeWrittenGoal : ModuleCtx -> WrittenContext -> UObligation -> Unit
judgeWrittenGoal mctx ctx o =
  let given goal vector =
    statedAsWritten mctx ctx o goal vector || annotationHasTypes ctx goal vector
  judgeGoalUnder mctx ctx given o

-- `judgeWrittenGoal` with [given] saying which predicates the context states.
judgeGoalUnder : ModuleCtx ->
  WrittenContext ->
  (IfaceRef -> List Mono -> Bool) ->
  UObligation ->
  Unit
judgeGoalUnder mctx ctx given o =
  let args = map normalize (uOblArgs mctx.mcGraph o)
  let cells = flatMap monoVarCells args
  let iface = o.pred.iface
  if isEmptyL (sigCellsOf ctx.wcVars cells) || given iface args then
    ()
  else if fixesDeclaredVariable mctx ctx.wcVars iface args then
    reportNeedsSpecificType mctx ctx (PredAt iface args o.loc)
  else
    let uncovered =
      filterList
        (leaf =>
          mentionsDeclared ctx (snd leaf) && not (goalIsOpen ctx (snd leaf)))
        (goalResiduals
          { siteFor mctx | sxSite = o.loc }
          (reqWalkStart mctx.mcGraph)
          ctx.wcRigid
          given
          ctx.wcReported
          iface
          args)
    each (reportUncovered mctx ctx o) uncovered

-- An instance answers the goal only at a specific type for a variable the caller
-- chooses.
reportNeedsSpecificType : ModuleCtx -> WrittenContext -> PredAt -> Unit
reportNeedsSpecificType mctx ctx (PredAt iface args loc) =
  let own = map tyvarId (sigCellsOf ctx.wcVars (flatMap monoVarCells args))
  let isOther = i => not (containsI i own)
  let others = filterList isOther (flatMap monoUnboundIds args)
  let written = writtenIfaceHere mctx iface
  pushNamingIface
    mctx
    TMissingConstraint
    loc
    written
    (sigVarGoalMsg
      ctx.wcBinder
      ctx.wcVarMaps
      own
      written.wiName
      (isNonEmptyL others)
      (withHoles mctx.mcGraph isOther args))
  -- The goal's other variables are explained by this report, so no later
  -- verdict on a goal over them reports it again.
  poisonVars mctx others

-- [gateRefutes] for a goal over the variables of a written type.  The gate leaves such a goal
-- to generalization while no context in scope claims them (`goalDefersOpenWorld`), and a
-- signature that declares none never will.
export
gateRefutesSigned : ModuleCtx -> IfaceRef -> List Mono -> Bool
gateRefutesSigned mctx iface args =
  goalIdsClaimed mctx (flatMap monoUnboundIds args)
    && gateRefutes mctx iface args

-- The obligation gate reports this goal as having no instance.
export
gateRefutes : ModuleCtx -> IfaceRef -> List Mono -> Bool
gateRefutes mctx iface args =
  allConcreteHeads args
    && not (implMatchesU mctx.mcCells.residualUnivRef.value iface args)

-- An instance head accepts the goal while [sigIds] are free and none does while they
-- are rigid.
fixesDeclaredVariable : ModuleCtx ->
  OrdMap Unit ->
  IfaceRef ->
  List Mono ->
  Bool
fixesDeclaredVariable mctx sigIds iface args =
  let rows = improvementPool mctx iface args
  let rigid = sigRigidBindings sigIds (flatMap monoVarCells args)
  anyList (rowHeadMatchesByBinding mctx args) rows
    && not
      (anyList
        (rowHeadMatchesByBinding
          mctx
          (map (substMono mctx.mcGraph rigid [] []) args))
        rows)

reportUncovered : ModuleCtx ->
  WrittenContext ->
  UObligation ->
  (IfaceRef, List Mono) ->
  Unit
reportUncovered mctx ctx o (iface, args) =
  let code = match ctx.wcBinder
    DeclaredByMethod _ _ => TImplTooSpecific
    DeclaredBySignature | DeclaredByAnnotation _ => TMissingConstraint
  let written = writtenIfaceHere mctx iface
  pushNamingIface
    mctx
    code
    o.loc
    written
    (match filterList (slotHasTypes iface args) ctx.wcGivens
      first :: second :: _ if hasIndexOutside
        (contextTypesAt mctx o.uoScope)
        args =>
        undecidedGoalMsg
          ctx.wcBinder
          ctx.wcVarMaps
          written.wiName
          (map (s => predicateSlotKnownArgs s.psArgs) [first, second])
      _ => uncoveredGoalMsg ctx.wcBinder ctx.wcVarMaps written.wiName args)
# DESUGAR
(DUse false (UseGroup ("types" "tc_solve") ((mem "givenReachable" false) (mem "goalIdsClaimed" false) (mem "improvementPool" false) (mem "uOblArgs" false) (mem "vectorReachable" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "sigVarGoalMsg" false) (mem "uncoveredGoalMsg" false) (mem "undecidedGoalMsg" false))))
(DUse false (UseGroup ("types" "tc_goals") ((mem "OblProjection" true) (mem "Predicate" true) (mem "UObligation" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" false) (mem "siteFor" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushNamingIface" false) (mem "writtenIfaceHere" false))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "PredicateSlotArgs" true) (mem "PredicateSlot" true))))
(DUse false (UseGroup ("types" "tc_solve_entail") ((mem "goalCandidates" false) (mem "goalRows" false) (mem "reqWalkStart" false) (mem "rowHeadMatchesByBinding" false) (mem "implMatchesU" false))))
(DUse false (UseGroup ("types" "tc_boundary_goals") ((mem "AnnotatedGoal" true) (mem "HeldWrittenGoal" true) (mem "DeclaringBinder" true) (mem "WrittenContext" true))))
(DUse false (UseGroup ("types" "tc_state") ((mem "wAll" false) (mem "wPush" false) (mem "wRestore" false))))
(DUse false (UseGroup ("types" "tc_goal_preds") ((mem "PredAt" true))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "allConcreteHeads" false) (mem "containsI" false) (mem "monoUnboundIds" false) (mem "monoVarCells" false) (mem "sigCellsOf" false) (mem "sigRigidBindings" false) (mem "substMono" false) (mem "tyvarId" false) (mem "isUnboundTvar" false))))
(DUse false (UseGroup ("types" "tc_residual") ((mem "goalResiduals" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "sameIfaceDecl" false))))
(DUse false (UseGroup ("types" "tc_undetermined") ((mem "reportUndeterminedNoImpl" false) (mem "reportUnreachedGoal" false) (mem "undeterminedGoalExempt" false) (mem "withHoles" false))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "freshVar" false) (mem "poisonVars" false))))
(DUse false (UseGroup ("types" "tc_solve_givens") ((mem "givenAnswers" false) (mem "goalGivenAt" false) (mem "slotsGivenWithin" false) (mem "contextTypesAt" false) (mem "hasIndexOutside" false) (mem "slotHasTypes" false) (mem "slotStates" false) (mem "predicateSlotKnownArgs" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omSize" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "checkWrittenContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "checkWrittenContext" ((PVar "mctx") (PVar "ctx") (PVar "obls")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "ctx") "wcRigid")) (ELit (LInt 0))) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EVar "each") (ELam ((PVar "o")) (EApp (EApp (EApp (EVar "checkWrittenGoal") (EVar "mctx")) (EVar "ctx")) (EVar "o")))) (EVar "obls")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "checkWrittenGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyCon "UObligation") (TyCon "Unit")))))
(DFunDef false "checkWrittenGoal" ((PVar "mctx") (PVar "ctx") (PVar "o")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "judgeWrittenGoal") (EVar "mctx")) (EVar "ctx")) (EVar "o"))) (DoLet false false (PVar "args") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "annotationOwes") (EVar "mctx")) (EVar "ctx")) (EVar "o")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "annotatedGoalsRef")) (EBinOp "::" (ERecordCreate "AnnotatedGoal" ((fa "agContext" (EVar "ctx")) (fa "agGoal" (EVar "o")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "annotatedGoalsRef") "value"))) (ELit LUnit))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "goalIsOpen") (EVar "ctx")) (EVar "args")) (EApp (EApp (EVar "mentionsDeclared") (EVar "ctx")) (EVar "args"))) (EApp (EApp (EVar "wPush") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "heldWrittenGoals")) (ERecordCreate "HeldWrittenGoal" ((fa "hwContext" (EVar "ctx")) (fa "hwGoal" (EVar "o")) (fa "hwFrozen" (EApp (EApp (EApp (EVar "frozenAnnotationGoal") (EVar "mctx")) (EVar "ctx")) (EVar "o")))))) (ELit LUnit)))))
(DTypeSig false "annotationHasTypes" (TyFun (TyCon "WrittenContext") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "annotationHasTypes" ((PVar "ctx") (PVar "iface") (PVar "args")) (EMatch (EFieldAccess (EVar "ctx") "wcBinder") (arm (PCon "DeclaredByAnnotation" PWild) () (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "slotHasTypes") (EVar "iface")) (EVar "args"))) (EFieldAccess (EVar "ctx") "wcGivens"))) (arm (POr (PCon "DeclaredBySignature") (PCon "DeclaredByMethod" PWild PWild)) () (EVar "False"))))
(DTypeSig false "annotationOwes" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyCon "UObligation") (TyCon "Bool")))))
(DFunDef false "annotationOwes" ((PVar "mctx") (PVar "ctx") (PVar "o")) (EBlock (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoExpr (EBinOp "&&" (EApp (EApp (EApp (EVar "annotationHasTypes") (EVar "ctx")) (EVar "iface")) (EVar "args")) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EApp (EVar "statedAsWritten") (EVar "mctx")) (EVar "ctx")) (EVar "o")) (EVar "iface")) (EVar "args")))))))
(DTypeSig false "statedAsWritten" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyCon "UObligation") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))))
(DFunDef false "statedAsWritten" ((PVar "mctx") (PVar "ctx") (PVar "o") (PVar "iface") (PVar "args")) (EMatch (EFieldAccess (EVar "ctx") "wcBinder") (arm (PCon "DeclaredByAnnotation" (PVar "outer")) () (EBinOp "||" (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "slotStates") (EVar "iface")) (EVar "args"))) (EApp (EApp (EApp (EVar "slotsGivenWithin") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "outer")) (EFieldAccess (EVar "o") "uoScope"))) (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "givenAnswers") (EVar "iface")) (EVar "args"))) (EFieldAccess (EVar "ctx") "wcGivens")))) (arm (POr (PCon "DeclaredBySignature") (PCon "DeclaredByMethod" PWild PWild)) () (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "goalGivenAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")) (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "givenAnswers") (EVar "iface")) (EVar "args"))) (EFieldAccess (EVar "ctx") "wcGivens"))))))
(DTypeSig false "judgeAnnotatedGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "AnnotatedGoal") (TyCon "Unit"))))
(DFunDef false "judgeAnnotatedGoal" ((PVar "mctx") (PRec "AnnotatedGoal" ((rf "agContext" (PVar "ctx")) (rf "agGoal" (PVar "o"))) false)) (EIf (EApp (EApp (EApp (EVar "annotationOwes") (EVar "mctx")) (EVar "ctx")) (EVar "o")) (EMatch (EApp (EVar "standingAnnotation") (EVar "ctx")) (arm (PCon "Some" (PVar "standing")) () (EApp (EApp (EApp (EApp (EVar "judgeGoalUnder") (EVar "mctx")) (EVar "standing")) (EApp (EApp (EApp (EVar "statedAsWritten") (EVar "mctx")) (EVar "standing")) (EVar "o"))) (EVar "o"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "reportUncovered") (EVar "mctx")) (EVar "ctx")) (EVar "o")) (ETuple (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))))))) (ELit LUnit)))
(DTypeSig false "mentionsDeclared" (TyFun (TyCon "WrittenContext") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "mentionsDeclared" ((PVar "ctx") (PVar "args")) (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EFieldAccess (EVar "ctx") "wcVars")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))
(DTypeSig false "goalIsOpen" (TyFun (TyCon "WrittenContext") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "goalIsOpen" ((PVar "ctx") (PVar "args")) (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EFieldAccess (EVar "ctx") "wcRigid"))))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))
(DTypeSig false "frozenAnnotationGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyCon "UObligation") (TyApp (TyCon "Option") (TyTuple (TyCon "WrittenContext") (TyCon "UObligation")))))))
(DFunDef false "frozenAnnotationGoal" ((PVar "mctx") (PVar "ctx") (PVar "o")) (EMatch (EFieldAccess (EVar "ctx") "wcBinder") (arm (POr (PCon "DeclaredBySignature") (PCon "DeclaredByMethod" PWild PWild)) () (EVar "None")) (arm (PCon "DeclaredByAnnotation" PWild) () (EBlock (DoLet false false (PVar "declared") (EApp (EApp (EVar "flatMap") (ELam ((PTuple PWild PWild (PVar "vars"))) (EApp (EApp (EVar "sigCellsOf") (EFieldAccess (EVar "ctx") "wcVars")) (EApp (EApp (EVar "flatMap") (EBinOp ">>" (EVar "snd") (EVar "monoVarCells"))) (EVar "vars"))))) (EFieldAccess (EVar "ctx") "wcVarMaps"))) (DoLet false false (PVar "fresh") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (ETuple (EApp (EVar "tyvarId") (EVar "c")) (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit))))) (EVar "declared"))) (DoLet false false (PVar "freeze") (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "fresh")) (EListLit)) (EListLit))) (DoLet false false (PVar "ids") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "intToString")) (EApp (EApp (EVar "flatMap") (EBinOp ">>" (EVar "snd") (EVar "monoUnboundIds"))) (EVar "fresh")))) (EVar "omEmpty"))) (DoExpr (EApp (EVar "Some") (ETuple (ERecordUpdate (EVar "ctx") ((fa "wcVarMaps" (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "name") (PVar "ty") (PVar "vars"))) (ETuple (EVar "name") (EVar "ty") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "v") (PVar "m"))) (ETuple (EVar "v") (EApp (EVar "freeze") (EVar "m"))))) (EVar "vars"))))) (EFieldAccess (EVar "ctx") "wcVarMaps"))) (fa "wcVars" (EVar "ids")) (fa "wcRigid" (EVar "ids")) (fa "wcGivens" (EApp (EApp (EVar "map") (EApp (EVar "slotAt") (EVar "freeze"))) (EFieldAccess (EVar "ctx") "wcGivens"))))) (ERecordUpdate (EVar "o") ((fa "pred" (ERecordCreate "Predicate" ((fa "iface" (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (fa "args" (EApp (EApp (EVar "map") (EVar "freeze")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))))))) (fa "oblProj" (EVar "OpProjected")))))))))))
(DTypeSig false "slotAt" (TyFun (TyFun (TyCon "Mono") (TyCon "Mono")) (TyFun (TyCon "PredicateSlot") (TyCon "PredicateSlot"))))
(DFunDef false "slotAt" ((PVar "f") (PVar "slot")) (EMatch (EFieldAccess (EVar "slot") "psArgs") (arm (PCon "PSArgsKnown" (PVar "args")) () (ERecordUpdate (EVar "slot") ((fa "psArgs" (EApp (EVar "PSArgsKnown") (EApp (EApp (EVar "map") (EVar "f")) (EVar "args"))))))) (arm (PCon "PSArgsUnknown") () (EVar "slot"))))
(DTypeSig true "settleWrittenGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyCon "List") (TyTuple (TyCon "WrittenContext") (TyCon "UObligation"))))))
(DFunDef false "settleWrittenGoals" ((PVar "mctx") (PVar "liveIds")) (EBlock (DoLet false false (PVar "annotated") (EApp (EVar "reverse") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "annotatedGoalsRef") "value"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "annotatedGoalsRef")) (EListLit))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "judgeAnnotatedGoal") (EVar "mctx"))) (EVar "annotated"))) (DoLet false false (PVar "held") (EApp (EVar "reverse") (EApp (EVar "wAll") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "heldWrittenGoals")))) (DoExpr (EApp (EApp (EVar "wRestore") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "heldWrittenGoals")) (ETuple (EListLit) (ELit (LInt 0))))) (DoExpr (EApp (EApp (EVar "filterMap") (EApp (EApp (EVar "settleWrittenGoal") (EVar "mctx")) (EVar "liveIds"))) (EVar "held")))))
(DTypeSig false "settleWrittenGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "HeldWrittenGoal") (TyApp (TyCon "Option") (TyTuple (TyCon "WrittenContext") (TyCon "UObligation")))))))
(DFunDef false "settleWrittenGoal" ((PVar "mctx") (PVar "liveIds") (PVar "hw")) (EBlock (DoLet false false (PTuple (PVar "ctx") (PVar "o")) (EMatch (EFieldAccess (EVar "hw") "hwFrozen") (arm (PCon "None") () (ETuple (EFieldAccess (EVar "hw") "hwContext") (EFieldAccess (EVar "hw") "hwGoal"))) (arm (PCon "Some" (PVar "frozen")) () (EMatch (EApp (EVar "standingAnnotation") (EFieldAccess (EVar "hw") "hwContext")) (arm (PCon "Some" (PVar "ctx")) () (ETuple (EVar "ctx") (EFieldAccess (EVar "hw") "hwGoal"))) (arm (PCon "None") () (EVar "frozen")))))) (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (DoExpr (EApp (EApp (EApp (EVar "judgeWrittenGoal") (EVar "mctx")) (EVar "ctx")) (EVar "o"))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "liveIds")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (EApp (EVar "Some") (ETuple (EVar "ctx") (EVar "o"))) (EBlock (DoExpr (EIf (EApp (EApp (EVar "goalIsOpen") (EVar "ctx")) (EVar "args")) (EApp (EApp (EApp (EApp (EVar "refuseOpenWrittenGoal") (EVar "mctx")) (EVar "ctx")) (EApp (EApp (EApp (EVar "PredAt") (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "loc"))) (EFieldAccess (EVar "o") "uoScope")) (ELit LUnit))) (DoExpr (EVar "None")))))))
(DTypeSig false "refuseOpenWrittenGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyCon "PredAt") (TyFun (TyCon "ScopeId") (TyCon "Unit"))))))
(DFunDef false "refuseOpenWrittenGoal" ((PVar "mctx") (PVar "ctx") (PAs "goal" (PCon "PredAt" (PVar "iface") (PVar "args") PWild)) (PVar "scope")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (DoLet false false (PVar "isReached") (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "omEmpty")) (EVar "args")) (EVar "rows")))) (DoLet false false (PVar "isStated") (EApp (EApp (EApp (EApp (EApp (EVar "statedForSome") (EVar "mctx")) (EVar "ctx")) (EVar "iface")) (EVar "args")) (EVar "scope"))) (DoExpr (EIf (EApp (EVar "not") (EBinOp "||" (EVar "isReached") (EVar "isStated"))) (EApp (EApp (EVar "reportUndeterminedNoImpl") (EVar "mctx")) (EVar "goal")) (EIf (EApp (EApp (EApp (EApp (EVar "undeterminedGoalExempt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope")) (ELit LUnit) (EIf (EApp (EVar "not") (EVar "isReached")) (EApp (EApp (EApp (EApp (EVar "reportUnreachedGoal") (EVar "mctx")) (EFieldAccess (EVar "ctx") "wcRigid")) (EVar "isStated")) (EVar "goal")) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "mentionsDeclared") (EVar "ctx")) (EVar "args")) (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EFieldAccess (EVar "ctx") "wcRigid")) (EVar "args")) (EVar "rows")))) (EApp (EVar "not") (EVar "isStated"))) (EApp (EApp (EApp (EVar "reportNeedsSpecificType") (EVar "mctx")) (EVar "ctx")) (EVar "goal")) (ELit LUnit))))))))
(DTypeSig false "statedForSome" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyCon "Bool")))))))
(DFunDef false "statedForSome" ((PVar "mctx") (PVar "ctx") (PVar "iface") (PVar "args") (PVar "scope")) (EBlock (DoLet false false (PVar "states") (ELam ((PVar "slot")) (EBinOp "&&" (EApp (EApp (EVar "sameIfaceDecl") (EFieldAccess (EVar "slot") "psIface")) (EVar "iface")) (EApp (EApp (EApp (EApp (EVar "vectorReachable") (EVar "mctx")) (EFieldAccess (EVar "ctx") "wcRigid")) (EVar "args")) (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EVar "slot") "psArgs")))))) (DoExpr (EBinOp "||" (EApp (EApp (EVar "anyList") (EVar "states")) (EFieldAccess (EVar "ctx") "wcGivens")) (EApp (EApp (EApp (EApp (EApp (EVar "givenReachable") (EVar "mctx")) (EFieldAccess (EVar "ctx") "wcRigid")) (EVar "iface")) (EVar "args")) (EVar "scope"))))))
(DTypeSig false "standingAnnotation" (TyFun (TyCon "WrittenContext") (TyApp (TyCon "Option") (TyCon "WrittenContext"))))
(DFunDef false "standingAnnotation" ((PVar "ctx")) (EBlock (DoLet false false (PVar "declared") (EApp (EApp (EVar "flatMap") (ELam ((PTuple PWild PWild (PVar "vars"))) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "vars")))) (EFieldAccess (EVar "ctx") "wcVarMaps"))) (DoLet false false (PVar "ids") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "intToString")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "declared")))) (EVar "omEmpty"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "allList") (EVar "isUnboundTvar")) (EApp (EApp (EVar "map") (EVar "normalize")) (EVar "declared"))) (EBinOp "==" (EApp (EVar "omSize") (EVar "ids")) (EApp (EVar "omSize") (EFieldAccess (EVar "ctx") "wcVars")))) (EApp (EVar "Some") (ERecordUpdate (EVar "ctx") ((fa "wcVars" (EVar "ids")) (fa "wcRigid" (EVar "ids"))))) (EVar "None")))))
(DTypeSig true "judgeWrittenGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyCon "UObligation") (TyCon "Unit")))))
(DFunDef false "judgeWrittenGoal" ((PVar "mctx") (PVar "ctx") (PVar "o")) (EBlock (DoLet false true (PVar "given") (ELam ((PVar "goal")) (ELam ((PVar "vector")) (EBinOp "||" (EApp (EApp (EApp (EApp (EApp (EVar "statedAsWritten") (EVar "mctx")) (EVar "ctx")) (EVar "o")) (EVar "goal")) (EVar "vector")) (EApp (EApp (EApp (EVar "annotationHasTypes") (EVar "ctx")) (EVar "goal")) (EVar "vector")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "judgeGoalUnder") (EVar "mctx")) (EVar "ctx")) (EVar "given")) (EVar "o")))))
(DTypeSig false "judgeGoalUnder" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))) (TyFun (TyCon "UObligation") (TyCon "Unit"))))))
(DFunDef false "judgeGoalUnder" ((PVar "mctx") (PVar "ctx") (PVar "given") (PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "cells") (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args"))) (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EApp (EApp (EVar "sigCellsOf") (EFieldAccess (EVar "ctx") "wcVars")) (EVar "cells"))) (EApp (EApp (EVar "given") (EVar "iface")) (EVar "args"))) (ELit LUnit) (EIf (EApp (EApp (EApp (EApp (EVar "fixesDeclaredVariable") (EVar "mctx")) (EFieldAccess (EVar "ctx") "wcVars")) (EVar "iface")) (EVar "args")) (EApp (EApp (EApp (EVar "reportNeedsSpecificType") (EVar "mctx")) (EVar "ctx")) (EApp (EApp (EApp (EVar "PredAt") (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "loc"))) (EBlock (DoLet false false (PVar "uncovered") (EApp (EApp (EVar "filterList") (ELam ((PVar "leaf")) (EBinOp "&&" (EApp (EApp (EVar "mentionsDeclared") (EVar "ctx")) (EApp (EVar "snd") (EVar "leaf"))) (EApp (EVar "not") (EApp (EApp (EVar "goalIsOpen") (EVar "ctx")) (EApp (EVar "snd") (EVar "leaf"))))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "goalResiduals") (ERecordUpdate (EApp (EVar "siteFor") (EVar "mctx")) ((fa "sxSite" (EFieldAccess (EVar "o") "loc"))))) (EApp (EVar "reqWalkStart") (EFieldAccess (EVar "mctx") "mcGraph"))) (EFieldAccess (EVar "ctx") "wcRigid")) (EVar "given")) (EFieldAccess (EVar "ctx") "wcReported")) (EVar "iface")) (EVar "args")))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EApp (EVar "reportUncovered") (EVar "mctx")) (EVar "ctx")) (EVar "o"))) (EVar "uncovered")))))))))
(DTypeSig false "reportNeedsSpecificType" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyCon "PredAt") (TyCon "Unit")))))
(DFunDef false "reportNeedsSpecificType" ((PVar "mctx") (PVar "ctx") (PCon "PredAt" (PVar "iface") (PVar "args") (PVar "loc"))) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "map") (EVar "tyvarId")) (EApp (EApp (EVar "sigCellsOf") (EFieldAccess (EVar "ctx") "wcVars")) (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args"))))) (DoLet false false (PVar "isOther") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "own"))))) (DoLet false false (PVar "others") (EApp (EApp (EVar "filterList") (EVar "isOther")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (DoLet false false (PVar "written") (EApp (EApp (EVar "writtenIfaceHere") (EVar "mctx")) (EVar "iface"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "pushNamingIface") (EVar "mctx")) (EVar "TMissingConstraint")) (EVar "loc")) (EVar "written")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "sigVarGoalMsg") (EFieldAccess (EVar "ctx") "wcBinder")) (EFieldAccess (EVar "ctx") "wcVarMaps")) (EVar "own")) (EFieldAccess (EVar "written") "wiName")) (EApp (EVar "isNonEmptyL") (EVar "others"))) (EApp (EApp (EApp (EVar "withHoles") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "isOther")) (EVar "args"))))) (DoExpr (EApp (EApp (EVar "poisonVars") (EVar "mctx")) (EVar "others")))))
(DTypeSig true "gateRefutesSigned" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "gateRefutesSigned" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBinOp "&&" (EApp (EApp (EVar "goalIdsClaimed") (EVar "mctx")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (EApp (EApp (EApp (EVar "gateRefutes") (EVar "mctx")) (EVar "iface")) (EVar "args"))))
(DTypeSig true "gateRefutes" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "gateRefutes" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBinOp "&&" (EApp (EVar "allConcreteHeads") (EVar "args")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "implMatchesU") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "residualUnivRef") "value")) (EVar "iface")) (EVar "args")))))
(DTypeSig false "fixesDeclaredVariable" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))
(DFunDef false "fixesDeclaredVariable" ((PVar "mctx") (PVar "sigIds") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "improvementPool") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (DoLet false false (PVar "rigid") (EApp (EApp (EVar "sigRigidBindings") (EVar "sigIds")) (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args")))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "rowHeadMatchesByBinding") (EVar "mctx")) (EVar "args"))) (EVar "rows")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "rowHeadMatchesByBinding") (EVar "mctx")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "rigid")) (EListLit)) (EListLit))) (EVar "args")))) (EVar "rows")))))))
(DTypeSig false "reportUncovered" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyCon "UObligation") (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "Unit"))))))
(DFunDef false "reportUncovered" ((PVar "mctx") (PVar "ctx") (PVar "o") (PTuple (PVar "iface") (PVar "args"))) (EBlock (DoLet false false (PVar "code") (EMatch (EFieldAccess (EVar "ctx") "wcBinder") (arm (PCon "DeclaredByMethod" PWild PWild) () (EVar "TImplTooSpecific")) (arm (POr (PCon "DeclaredBySignature") (PCon "DeclaredByAnnotation" PWild)) () (EVar "TMissingConstraint")))) (DoLet false false (PVar "written") (EApp (EApp (EVar "writtenIfaceHere") (EVar "mctx")) (EVar "iface"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "pushNamingIface") (EVar "mctx")) (EVar "code")) (EFieldAccess (EVar "o") "loc")) (EVar "written")) (EMatch (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "slotHasTypes") (EVar "iface")) (EVar "args"))) (EFieldAccess (EVar "ctx") "wcGivens")) (arm (PCons (PVar "first") (PCons (PVar "second") PWild)) ((GBool (EApp (EApp (EVar "hasIndexOutside") (EApp (EApp (EVar "contextTypesAt") (EVar "mctx")) (EFieldAccess (EVar "o") "uoScope"))) (EVar "args")))) (EApp (EApp (EApp (EApp (EVar "undecidedGoalMsg") (EFieldAccess (EVar "ctx") "wcBinder")) (EFieldAccess (EVar "ctx") "wcVarMaps")) (EFieldAccess (EVar "written") "wiName")) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EVar "s") "psArgs")))) (EListLit (EVar "first") (EVar "second"))))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "uncoveredGoalMsg") (EFieldAccess (EVar "ctx") "wcBinder")) (EFieldAccess (EVar "ctx") "wcVarMaps")) (EFieldAccess (EVar "written") "wiName")) (EVar "args"))))))))
# MARK
(DUse false (UseGroup ("types" "tc_solve") ((mem "givenReachable" false) (mem "goalIdsClaimed" false) (mem "improvementPool" false) (mem "uOblArgs" false) (mem "vectorReachable" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "sigVarGoalMsg" false) (mem "uncoveredGoalMsg" false) (mem "undecidedGoalMsg" false))))
(DUse false (UseGroup ("types" "tc_goals") ((mem "OblProjection" true) (mem "Predicate" true) (mem "UObligation" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" false) (mem "siteFor" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushNamingIface" false) (mem "writtenIfaceHere" false))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "PredicateSlotArgs" true) (mem "PredicateSlot" true))))
(DUse false (UseGroup ("types" "tc_solve_entail") ((mem "goalCandidates" false) (mem "goalRows" false) (mem "reqWalkStart" false) (mem "rowHeadMatchesByBinding" false) (mem "implMatchesU" false))))
(DUse false (UseGroup ("types" "tc_boundary_goals") ((mem "AnnotatedGoal" true) (mem "HeldWrittenGoal" true) (mem "DeclaringBinder" true) (mem "WrittenContext" true))))
(DUse false (UseGroup ("types" "tc_state") ((mem "wAll" false) (mem "wPush" false) (mem "wRestore" false))))
(DUse false (UseGroup ("types" "tc_goal_preds") ((mem "PredAt" true))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "allConcreteHeads" false) (mem "containsI" false) (mem "monoUnboundIds" false) (mem "monoVarCells" false) (mem "sigCellsOf" false) (mem "sigRigidBindings" false) (mem "substMono" false) (mem "tyvarId" false) (mem "isUnboundTvar" false))))
(DUse false (UseGroup ("types" "tc_residual") ((mem "goalResiduals" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "sameIfaceDecl" false))))
(DUse false (UseGroup ("types" "tc_undetermined") ((mem "reportUndeterminedNoImpl" false) (mem "reportUnreachedGoal" false) (mem "undeterminedGoalExempt" false) (mem "withHoles" false))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "freshVar" false) (mem "poisonVars" false))))
(DUse false (UseGroup ("types" "tc_solve_givens") ((mem "givenAnswers" false) (mem "goalGivenAt" false) (mem "slotsGivenWithin" false) (mem "contextTypesAt" false) (mem "hasIndexOutside" false) (mem "slotHasTypes" false) (mem "slotStates" false) (mem "predicateSlotKnownArgs" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omSize" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "checkWrittenContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "checkWrittenContext" ((PVar "mctx") (PVar "ctx") (PVar "obls")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "ctx") "wcRigid")) (ELit (LInt 0))) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EDictApp "each") (ELam ((PVar "o")) (EApp (EApp (EApp (EVar "checkWrittenGoal") (EVar "mctx")) (EVar "ctx")) (EVar "o")))) (EVar "obls")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "checkWrittenGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyCon "UObligation") (TyCon "Unit")))))
(DFunDef false "checkWrittenGoal" ((PVar "mctx") (PVar "ctx") (PVar "o")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "judgeWrittenGoal") (EVar "mctx")) (EVar "ctx")) (EVar "o"))) (DoLet false false (PVar "args") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "annotationOwes") (EVar "mctx")) (EVar "ctx")) (EVar "o")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "annotatedGoalsRef")) (EBinOp "::" (ERecordCreate "AnnotatedGoal" ((fa "agContext" (EVar "ctx")) (fa "agGoal" (EVar "o")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "annotatedGoalsRef") "value"))) (ELit LUnit))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "goalIsOpen") (EVar "ctx")) (EVar "args")) (EApp (EApp (EVar "mentionsDeclared") (EVar "ctx")) (EVar "args"))) (EApp (EApp (EVar "wPush") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "heldWrittenGoals")) (ERecordCreate "HeldWrittenGoal" ((fa "hwContext" (EVar "ctx")) (fa "hwGoal" (EVar "o")) (fa "hwFrozen" (EApp (EApp (EApp (EVar "frozenAnnotationGoal") (EVar "mctx")) (EVar "ctx")) (EVar "o")))))) (ELit LUnit)))))
(DTypeSig false "annotationHasTypes" (TyFun (TyCon "WrittenContext") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "annotationHasTypes" ((PVar "ctx") (PVar "iface") (PVar "args")) (EMatch (EFieldAccess (EVar "ctx") "wcBinder") (arm (PCon "DeclaredByAnnotation" PWild) () (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "slotHasTypes") (EVar "iface")) (EVar "args"))) (EFieldAccess (EVar "ctx") "wcGivens"))) (arm (POr (PCon "DeclaredBySignature") (PCon "DeclaredByMethod" PWild PWild)) () (EVar "False"))))
(DTypeSig false "annotationOwes" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyCon "UObligation") (TyCon "Bool")))))
(DFunDef false "annotationOwes" ((PVar "mctx") (PVar "ctx") (PVar "o")) (EBlock (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoExpr (EBinOp "&&" (EApp (EApp (EApp (EVar "annotationHasTypes") (EVar "ctx")) (EVar "iface")) (EVar "args")) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EApp (EVar "statedAsWritten") (EVar "mctx")) (EVar "ctx")) (EVar "o")) (EVar "iface")) (EVar "args")))))))
(DTypeSig false "statedAsWritten" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyCon "UObligation") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))))
(DFunDef false "statedAsWritten" ((PVar "mctx") (PVar "ctx") (PVar "o") (PVar "iface") (PVar "args")) (EMatch (EFieldAccess (EVar "ctx") "wcBinder") (arm (PCon "DeclaredByAnnotation" (PVar "outer")) () (EBinOp "||" (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "slotStates") (EVar "iface")) (EVar "args"))) (EApp (EApp (EApp (EVar "slotsGivenWithin") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "outer")) (EFieldAccess (EVar "o") "uoScope"))) (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "givenAnswers") (EVar "iface")) (EVar "args"))) (EFieldAccess (EVar "ctx") "wcGivens")))) (arm (POr (PCon "DeclaredBySignature") (PCon "DeclaredByMethod" PWild PWild)) () (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "goalGivenAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")) (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "givenAnswers") (EVar "iface")) (EVar "args"))) (EFieldAccess (EVar "ctx") "wcGivens"))))))
(DTypeSig false "judgeAnnotatedGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "AnnotatedGoal") (TyCon "Unit"))))
(DFunDef false "judgeAnnotatedGoal" ((PVar "mctx") (PRec "AnnotatedGoal" ((rf "agContext" (PVar "ctx")) (rf "agGoal" (PVar "o"))) false)) (EIf (EApp (EApp (EApp (EVar "annotationOwes") (EVar "mctx")) (EVar "ctx")) (EVar "o")) (EMatch (EApp (EVar "standingAnnotation") (EVar "ctx")) (arm (PCon "Some" (PVar "standing")) () (EApp (EApp (EApp (EApp (EVar "judgeGoalUnder") (EVar "mctx")) (EVar "standing")) (EApp (EApp (EApp (EVar "statedAsWritten") (EVar "mctx")) (EVar "standing")) (EVar "o"))) (EVar "o"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "reportUncovered") (EVar "mctx")) (EVar "ctx")) (EVar "o")) (ETuple (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))))))) (ELit LUnit)))
(DTypeSig false "mentionsDeclared" (TyFun (TyCon "WrittenContext") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "mentionsDeclared" ((PVar "ctx") (PVar "args")) (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EFieldAccess (EVar "ctx") "wcVars")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))
(DTypeSig false "goalIsOpen" (TyFun (TyCon "WrittenContext") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "goalIsOpen" ((PVar "ctx") (PVar "args")) (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EFieldAccess (EVar "ctx") "wcRigid"))))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))
(DTypeSig false "frozenAnnotationGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyCon "UObligation") (TyApp (TyCon "Option") (TyTuple (TyCon "WrittenContext") (TyCon "UObligation")))))))
(DFunDef false "frozenAnnotationGoal" ((PVar "mctx") (PVar "ctx") (PVar "o")) (EMatch (EFieldAccess (EVar "ctx") "wcBinder") (arm (POr (PCon "DeclaredBySignature") (PCon "DeclaredByMethod" PWild PWild)) () (EVar "None")) (arm (PCon "DeclaredByAnnotation" PWild) () (EBlock (DoLet false false (PVar "declared") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple PWild PWild (PVar "vars"))) (EApp (EApp (EVar "sigCellsOf") (EFieldAccess (EVar "ctx") "wcVars")) (EApp (EApp (EDictApp "flatMap") (EBinOp ">>" (EVar "snd") (EVar "monoVarCells"))) (EVar "vars"))))) (EFieldAccess (EVar "ctx") "wcVarMaps"))) (DoLet false false (PVar "fresh") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (ETuple (EApp (EVar "tyvarId") (EVar "c")) (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit))))) (EVar "declared"))) (DoLet false false (PVar "freeze") (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "fresh")) (EListLit)) (EListLit))) (DoLet false false (PVar "ids") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EApp (EApp (EDictApp "flatMap") (EBinOp ">>" (EVar "snd") (EVar "monoUnboundIds"))) (EVar "fresh")))) (EVar "omEmpty"))) (DoExpr (EApp (EVar "Some") (ETuple (ERecordUpdate (EVar "ctx") ((fa "wcVarMaps" (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "name") (PVar "ty") (PVar "vars"))) (ETuple (EVar "name") (EVar "ty") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "v") (PVar "m"))) (ETuple (EVar "v") (EApp (EVar "freeze") (EVar "m"))))) (EVar "vars"))))) (EFieldAccess (EVar "ctx") "wcVarMaps"))) (fa "wcVars" (EVar "ids")) (fa "wcRigid" (EVar "ids")) (fa "wcGivens" (EApp (EApp (EMethodRef "map") (EApp (EVar "slotAt") (EVar "freeze"))) (EFieldAccess (EVar "ctx") "wcGivens"))))) (ERecordUpdate (EVar "o") ((fa "pred" (ERecordCreate "Predicate" ((fa "iface" (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (fa "args" (EApp (EApp (EMethodRef "map") (EVar "freeze")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))))))) (fa "oblProj" (EVar "OpProjected")))))))))))
(DTypeSig false "slotAt" (TyFun (TyFun (TyCon "Mono") (TyCon "Mono")) (TyFun (TyCon "PredicateSlot") (TyCon "PredicateSlot"))))
(DFunDef false "slotAt" ((PVar "f") (PVar "slot")) (EMatch (EFieldAccess (EVar "slot") "psArgs") (arm (PCon "PSArgsKnown" (PVar "args")) () (ERecordUpdate (EVar "slot") ((fa "psArgs" (EApp (EVar "PSArgsKnown") (EApp (EApp (EMethodRef "map") (EVar "f")) (EVar "args"))))))) (arm (PCon "PSArgsUnknown") () (EVar "slot"))))
(DTypeSig true "settleWrittenGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyCon "List") (TyTuple (TyCon "WrittenContext") (TyCon "UObligation"))))))
(DFunDef false "settleWrittenGoals" ((PVar "mctx") (PVar "liveIds")) (EBlock (DoLet false false (PVar "annotated") (EApp (EVar "reverse") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "annotatedGoalsRef") "value"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "annotatedGoalsRef")) (EListLit))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "judgeAnnotatedGoal") (EVar "mctx"))) (EVar "annotated"))) (DoLet false false (PVar "held") (EApp (EVar "reverse") (EApp (EVar "wAll") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "heldWrittenGoals")))) (DoExpr (EApp (EApp (EVar "wRestore") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "heldWrittenGoals")) (ETuple (EListLit) (ELit (LInt 0))))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (EApp (EApp (EVar "settleWrittenGoal") (EVar "mctx")) (EVar "liveIds"))) (EVar "held")))))
(DTypeSig false "settleWrittenGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "HeldWrittenGoal") (TyApp (TyCon "Option") (TyTuple (TyCon "WrittenContext") (TyCon "UObligation")))))))
(DFunDef false "settleWrittenGoal" ((PVar "mctx") (PVar "liveIds") (PVar "hw")) (EBlock (DoLet false false (PTuple (PVar "ctx") (PVar "o")) (EMatch (EFieldAccess (EVar "hw") "hwFrozen") (arm (PCon "None") () (ETuple (EFieldAccess (EVar "hw") "hwContext") (EFieldAccess (EVar "hw") "hwGoal"))) (arm (PCon "Some" (PVar "frozen")) () (EMatch (EApp (EVar "standingAnnotation") (EFieldAccess (EVar "hw") "hwContext")) (arm (PCon "Some" (PVar "ctx")) () (ETuple (EVar "ctx") (EFieldAccess (EVar "hw") "hwGoal"))) (arm (PCon "None") () (EVar "frozen")))))) (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (DoExpr (EApp (EApp (EApp (EVar "judgeWrittenGoal") (EVar "mctx")) (EVar "ctx")) (EVar "o"))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "liveIds")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (EApp (EVar "Some") (ETuple (EVar "ctx") (EVar "o"))) (EBlock (DoExpr (EIf (EApp (EApp (EVar "goalIsOpen") (EVar "ctx")) (EVar "args")) (EApp (EApp (EApp (EApp (EVar "refuseOpenWrittenGoal") (EVar "mctx")) (EVar "ctx")) (EApp (EApp (EApp (EVar "PredAt") (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "loc"))) (EFieldAccess (EVar "o") "uoScope")) (ELit LUnit))) (DoExpr (EVar "None")))))))
(DTypeSig false "refuseOpenWrittenGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyCon "PredAt") (TyFun (TyCon "ScopeId") (TyCon "Unit"))))))
(DFunDef false "refuseOpenWrittenGoal" ((PVar "mctx") (PVar "ctx") (PAs "goal" (PCon "PredAt" (PVar "iface") (PVar "args") PWild)) (PVar "scope")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (DoLet false false (PVar "isReached") (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "omEmpty")) (EVar "args")) (EVar "rows")))) (DoLet false false (PVar "isStated") (EApp (EApp (EApp (EApp (EApp (EVar "statedForSome") (EVar "mctx")) (EVar "ctx")) (EVar "iface")) (EVar "args")) (EVar "scope"))) (DoExpr (EIf (EApp (EVar "not") (EBinOp "||" (EVar "isReached") (EVar "isStated"))) (EApp (EApp (EVar "reportUndeterminedNoImpl") (EVar "mctx")) (EVar "goal")) (EIf (EApp (EApp (EApp (EApp (EVar "undeterminedGoalExempt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope")) (ELit LUnit) (EIf (EApp (EVar "not") (EVar "isReached")) (EApp (EApp (EApp (EApp (EVar "reportUnreachedGoal") (EVar "mctx")) (EFieldAccess (EVar "ctx") "wcRigid")) (EVar "isStated")) (EVar "goal")) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "mentionsDeclared") (EVar "ctx")) (EVar "args")) (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EFieldAccess (EVar "ctx") "wcRigid")) (EVar "args")) (EVar "rows")))) (EApp (EVar "not") (EVar "isStated"))) (EApp (EApp (EApp (EVar "reportNeedsSpecificType") (EVar "mctx")) (EVar "ctx")) (EVar "goal")) (ELit LUnit))))))))
(DTypeSig false "statedForSome" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyCon "Bool")))))))
(DFunDef false "statedForSome" ((PVar "mctx") (PVar "ctx") (PVar "iface") (PVar "args") (PVar "scope")) (EBlock (DoLet false false (PVar "states") (ELam ((PVar "slot")) (EBinOp "&&" (EApp (EApp (EVar "sameIfaceDecl") (EFieldAccess (EVar "slot") "psIface")) (EVar "iface")) (EApp (EApp (EApp (EApp (EVar "vectorReachable") (EVar "mctx")) (EFieldAccess (EVar "ctx") "wcRigid")) (EVar "args")) (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EVar "slot") "psArgs")))))) (DoExpr (EBinOp "||" (EApp (EApp (EVar "anyList") (EVar "states")) (EFieldAccess (EVar "ctx") "wcGivens")) (EApp (EApp (EApp (EApp (EApp (EVar "givenReachable") (EVar "mctx")) (EFieldAccess (EVar "ctx") "wcRigid")) (EVar "iface")) (EVar "args")) (EVar "scope"))))))
(DTypeSig false "standingAnnotation" (TyFun (TyCon "WrittenContext") (TyApp (TyCon "Option") (TyCon "WrittenContext"))))
(DFunDef false "standingAnnotation" ((PVar "ctx")) (EBlock (DoLet false false (PVar "declared") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple PWild PWild (PVar "vars"))) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "vars")))) (EFieldAccess (EVar "ctx") "wcVarMaps"))) (DoLet false false (PVar "ids") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "declared")))) (EVar "omEmpty"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "allList") (EVar "isUnboundTvar")) (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EVar "declared"))) (EBinOp "==" (EApp (EVar "omSize") (EVar "ids")) (EApp (EVar "omSize") (EFieldAccess (EVar "ctx") "wcVars")))) (EApp (EVar "Some") (ERecordUpdate (EVar "ctx") ((fa "wcVars" (EVar "ids")) (fa "wcRigid" (EVar "ids"))))) (EVar "None")))))
(DTypeSig true "judgeWrittenGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyCon "UObligation") (TyCon "Unit")))))
(DFunDef false "judgeWrittenGoal" ((PVar "mctx") (PVar "ctx") (PVar "o")) (EBlock (DoLet false true (PVar "given") (ELam ((PVar "goal")) (ELam ((PVar "vector")) (EBinOp "||" (EApp (EApp (EApp (EApp (EApp (EVar "statedAsWritten") (EVar "mctx")) (EVar "ctx")) (EVar "o")) (EVar "goal")) (EVar "vector")) (EApp (EApp (EApp (EVar "annotationHasTypes") (EVar "ctx")) (EVar "goal")) (EVar "vector")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "judgeGoalUnder") (EVar "mctx")) (EVar "ctx")) (EVar "given")) (EVar "o")))))
(DTypeSig false "judgeGoalUnder" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))) (TyFun (TyCon "UObligation") (TyCon "Unit"))))))
(DFunDef false "judgeGoalUnder" ((PVar "mctx") (PVar "ctx") (PVar "given") (PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "cells") (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args"))) (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EApp (EApp (EVar "sigCellsOf") (EFieldAccess (EVar "ctx") "wcVars")) (EVar "cells"))) (EApp (EApp (EVar "given") (EVar "iface")) (EVar "args"))) (ELit LUnit) (EIf (EApp (EApp (EApp (EApp (EVar "fixesDeclaredVariable") (EVar "mctx")) (EFieldAccess (EVar "ctx") "wcVars")) (EVar "iface")) (EVar "args")) (EApp (EApp (EApp (EVar "reportNeedsSpecificType") (EVar "mctx")) (EVar "ctx")) (EApp (EApp (EApp (EVar "PredAt") (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "loc"))) (EBlock (DoLet false false (PVar "uncovered") (EApp (EApp (EVar "filterList") (ELam ((PVar "leaf")) (EBinOp "&&" (EApp (EApp (EVar "mentionsDeclared") (EVar "ctx")) (EApp (EVar "snd") (EVar "leaf"))) (EApp (EVar "not") (EApp (EApp (EVar "goalIsOpen") (EVar "ctx")) (EApp (EVar "snd") (EVar "leaf"))))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "goalResiduals") (ERecordUpdate (EApp (EVar "siteFor") (EVar "mctx")) ((fa "sxSite" (EFieldAccess (EVar "o") "loc"))))) (EApp (EVar "reqWalkStart") (EFieldAccess (EVar "mctx") "mcGraph"))) (EFieldAccess (EVar "ctx") "wcRigid")) (EVar "given")) (EFieldAccess (EVar "ctx") "wcReported")) (EVar "iface")) (EVar "args")))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EVar "reportUncovered") (EVar "mctx")) (EVar "ctx")) (EVar "o"))) (EVar "uncovered")))))))))
(DTypeSig false "reportNeedsSpecificType" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyCon "PredAt") (TyCon "Unit")))))
(DFunDef false "reportNeedsSpecificType" ((PVar "mctx") (PVar "ctx") (PCon "PredAt" (PVar "iface") (PVar "args") (PVar "loc"))) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EMethodRef "map") (EVar "tyvarId")) (EApp (EApp (EVar "sigCellsOf") (EFieldAccess (EVar "ctx") "wcVars")) (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args"))))) (DoLet false false (PVar "isOther") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "own"))))) (DoLet false false (PVar "others") (EApp (EApp (EVar "filterList") (EVar "isOther")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (DoLet false false (PVar "written") (EApp (EApp (EVar "writtenIfaceHere") (EVar "mctx")) (EVar "iface"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "pushNamingIface") (EVar "mctx")) (EVar "TMissingConstraint")) (EVar "loc")) (EVar "written")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "sigVarGoalMsg") (EFieldAccess (EVar "ctx") "wcBinder")) (EFieldAccess (EVar "ctx") "wcVarMaps")) (EVar "own")) (EFieldAccess (EVar "written") "wiName")) (EApp (EVar "isNonEmptyL") (EVar "others"))) (EApp (EApp (EApp (EVar "withHoles") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "isOther")) (EVar "args"))))) (DoExpr (EApp (EApp (EVar "poisonVars") (EVar "mctx")) (EVar "others")))))
(DTypeSig true "gateRefutesSigned" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "gateRefutesSigned" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBinOp "&&" (EApp (EApp (EVar "goalIdsClaimed") (EVar "mctx")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (EApp (EApp (EApp (EVar "gateRefutes") (EVar "mctx")) (EVar "iface")) (EVar "args"))))
(DTypeSig true "gateRefutes" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "gateRefutes" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBinOp "&&" (EApp (EVar "allConcreteHeads") (EVar "args")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "implMatchesU") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "residualUnivRef") "value")) (EVar "iface")) (EVar "args")))))
(DTypeSig false "fixesDeclaredVariable" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))
(DFunDef false "fixesDeclaredVariable" ((PVar "mctx") (PVar "sigIds") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "improvementPool") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (DoLet false false (PVar "rigid") (EApp (EApp (EVar "sigRigidBindings") (EVar "sigIds")) (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args")))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "rowHeadMatchesByBinding") (EVar "mctx")) (EVar "args"))) (EVar "rows")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "rowHeadMatchesByBinding") (EVar "mctx")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "rigid")) (EListLit)) (EListLit))) (EVar "args")))) (EVar "rows")))))))
(DTypeSig false "reportUncovered" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyCon "UObligation") (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "Unit"))))))
(DFunDef false "reportUncovered" ((PVar "mctx") (PVar "ctx") (PVar "o") (PTuple (PVar "iface") (PVar "args"))) (EBlock (DoLet false false (PVar "code") (EMatch (EFieldAccess (EVar "ctx") "wcBinder") (arm (PCon "DeclaredByMethod" PWild PWild) () (EVar "TImplTooSpecific")) (arm (POr (PCon "DeclaredBySignature") (PCon "DeclaredByAnnotation" PWild)) () (EVar "TMissingConstraint")))) (DoLet false false (PVar "written") (EApp (EApp (EVar "writtenIfaceHere") (EVar "mctx")) (EVar "iface"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "pushNamingIface") (EVar "mctx")) (EVar "code")) (EFieldAccess (EVar "o") "loc")) (EVar "written")) (EMatch (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "slotHasTypes") (EVar "iface")) (EVar "args"))) (EFieldAccess (EVar "ctx") "wcGivens")) (arm (PCons (PVar "first") (PCons (PVar "second") PWild)) ((GBool (EApp (EApp (EVar "hasIndexOutside") (EApp (EApp (EVar "contextTypesAt") (EVar "mctx")) (EFieldAccess (EVar "o") "uoScope"))) (EVar "args")))) (EApp (EApp (EApp (EApp (EVar "undecidedGoalMsg") (EFieldAccess (EVar "ctx") "wcBinder")) (EFieldAccess (EVar "ctx") "wcVarMaps")) (EFieldAccess (EVar "written") "wiName")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EVar "s") "psArgs")))) (EListLit (EVar "first") (EVar "second"))))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "uncoveredGoalMsg") (EFieldAccess (EVar "ctx") "wcBinder")) (EFieldAccess (EVar "ctx") "wcVarMaps")) (EFieldAccess (EVar "written") "wiName")) (EVar "args"))))))))
