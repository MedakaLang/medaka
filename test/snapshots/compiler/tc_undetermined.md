# META
source_lines=395
stages=DESUGAR,MARK
# SOURCE
-- tc_undetermined: the verdict on a goal its arguments do not determine: how many instances it
-- still reaches, whether another boundary judges it, and its report as an ambiguity, a missing
-- instance or a type the reader must write.
--
-- Spec: DICT section 4.2 (discharge, OD2), section 6.3 (what defaulting withholds).
--
-- Closure rule: this module may not import `tc_solve_check` or a module above it.

import types.tc_solve.{
  determinationCandidates, givenReachable, givenRulesOut, fileDeterminedRow,
  goalWindowOf, uOblArgs
}
import types.tc_diag_text.{ordinalWord}
import types.tc_goals.{UObligation(..)}
import types.tc_types.{GraphCtx, ModuleCtx, siteFor}
import types.tc_diag.{
  pushTypeErrorOncePerExpr, boundaryOwnsOpen, typesHere, ifaceLabelHere,
  malformedImplAnswers, noteMalformedImplAnswer, pushBoundaryAmbiguity,
  pushUndeterminedNoImpl
}
import types.tc_solve_entail.{
  determinedGoalInstance, goalCandidates, goalReach, goalRows, rowCountsFor,
  rowHeadMatches, hasOpenIndex, rowTypesMatch, reportHeadDiffers
}
import types.tc_decl_envs.{ImplRow(..)}
import types.tc_boundary_goals.{GoalBoundary(..), GoalWindow}
import types.tc_goal_preds.{PredAt(..)}
import types.tc_mono.{
  monoClosed, monoUnboundIds, monoVarCells, monoVectorClosed, sigCellsOf,
  substMono, tyvarId, declaredOblArgOk, idSetInsertAll, isUnboundTvar
}
import types.tc_impl_env.{ieRowTys}
import types.tc_vars.{isPoisoned, poisonVars}
import types.tc_walks.{GoalReach(..)}
import types.tc_solve_givens.{goalGivenAt}
import support.diag_codes.{DiagCode(..)}
import types.publish.{Behind(..), Clash(..), TcDiag(..), frozenClash}
import frontend.ast.{orElseLoc}
import types.evidence.{ScopeId(..)}
import types.repr.{
  IfaceRef(..), Mono(..), normalize, ppMonosShared, ppPredArgsShared
}
import map.{Map}
import support.ordmap.{omEmpty, omHasKey, OrdMap}
import support.util.{
  allList, anyList, filterList, isEmptyL, isNonEmptyL, listLen
}
import list.{indexed}
import string.{join}
import map as IdMap

-- The verdict on a goal no scope can still answer.
export
reportRefusedGoal : ModuleCtx -> PredAt -> ScopeId -> Unit
reportRefusedGoal mctx goal scope =
  reportUndeterminedGoal mctx (boundaryAlone mctx) goal scope

-- The boundary of a goal judged by itself: the declared variables, and no other goal.
boundaryAlone : ModuleCtx -> GoalBoundary
boundaryAlone mctx = GoalBoundary {
  gbRigidIds = mctx.mcCells.declaredSigVarIds.value,
  gbWindow = goalWindowOf mctx.mcGraph [],
}

-- Whether an unmatched goal is an undetermined one with two impls or more to choose
-- between (`reportUndeterminedGoal`).  The matchers bind no variable of a goal, so an
-- open goal several impls would accept fails to match just as one no impl accepts does.
-- Asked only of a goal already refused, so a variable some scheme quantifies counts as
-- open here: a member of a recursive group leaves a variable that only another member's
-- type mentions out of its own scheme, and its uses then pose the goal with it.
export
goalIsAmbiguous : ModuleCtx -> PredAt -> ScopeId -> Bool
goalIsAmbiguous mctx (goal@(PredAt iface args _)) scope =
  let rigidIds = mctx.mcCells.declaredSigVarIds.value
  match goalCandidates mctx rigidIds args (goalRows mctx iface args)
    [] => False
    unifying =>
      isEmptyL (sigCellsOf rigidIds (flatMap monoVarCells args))
        && not (goalJudgedElsewhere mctx iface args scope)
        && reachesMany
          (verdictReach mctx (boundaryAlone mctx) goal scope unifying)

reachesMany : GoalReach -> Bool
reachesMany ReachMany = True
reachesMany _ = False

-- The candidates an undetermined goal's verdict counts: `determinationCandidates`,
-- or, when a sibling refutes every one of them, every candidate `rowCountsFor`
-- keeps.  Such a goal has no type that satisfies the boundary's goals together,
-- and its verdict is the one its candidates alone give.
verdictCandidates : ModuleCtx ->
  GoalWindow ->
  List Mono ->
  List (ImplRow, List (Int, Mono)) ->
  List (ImplRow, List (Int, Mono))
verdictCandidates mctx window args unifying =
  match determinationCandidates mctx window args unifying
    [] => filterList (cand => rowCountsFor args (fst cand)) unifying
    counted => counted

-- What those candidates decide, a predicate in scope counted beside them: an instance
-- that rules one out leaves the goal two types.
export
verdictReach : ModuleCtx ->
  GoalBoundary ->
  PredAt ->
  ScopeId ->
  List (ImplRow, List (Int, Mono)) ->
  GoalReach
verdictReach mctx boundary (PredAt iface args _) scope unifying =
  match goalReach args (verdictCandidates mctx boundary.gbWindow args unifying)
    ReachOne row if givenRulesOut
      mctx
      boundary.gbRigidIds
      iface
      args
      scope
      row => ReachMany
    reach => reach

-- An undetermined goal no verdict is owed for: one judged elsewhere, or one
-- generalization abstracts, which is the caller's.  Every free variable in such a goal
-- is quantified by a scheme, the test residual selection admits a predicate into a
-- scheme by (`declaredOblArgOk`).
export
undeterminedGoalExempt : ModuleCtx -> IfaceRef -> List Mono -> ScopeId -> Bool
undeterminedGoalExempt mctx iface args scope =
  goalJudgedElsewhere mctx iface args scope
    || allList
      (declaredOblArgOk (i => IdMap.has i mctx.mcCells.deferrableVarIds.value))
      args

-- A `Num` goal belongs to literal defaulting (a spelling test, see
-- `checkOneCallObligation`).  A closed goal is the obligation gate's.  A goal whose
-- variable a primary mismatch already explained is not reported twice.  A goal a given
-- states is answered.
goalJudgedElsewhere : ModuleCtx -> IfaceRef -> List Mono -> ScopeId -> Bool
goalJudgedElsewhere mctx iface args scope =
  iface.irName == "Num"
    || monoVectorClosed args
    || any (isPoisoned mctx) (flatMap monoUnboundIds args)
    || goalGivenAt mctx.mcGraph iface args scope

-- The verdict on an undetermined goal (DICT-SEMANTICS §3, §4.2 OD3).  No unifying
-- instance is `reportUnreachedGoal`'s.  Two or more counted
-- candidates with no stable minimum is `T-AMBIGUOUS-INSTANCE`: the goal has no
-- type to choose its dictionary by.  One candidate, or a stable minimum,
-- determines the goal, and is its evidence (`noteVerdictRow`).
export
reportUndeterminedGoal : ModuleCtx -> GoalBoundary -> PredAt -> ScopeId -> Unit
reportUndeterminedGoal mctx boundary (goal@(PredAt iface args _)) scope =
  let rigidIds = boundary.gbRigidIds
  match goalCandidates mctx rigidIds args (goalRows mctx iface args)
    [] =>
      reportUnreachedGoal
        mctx
        rigidIds
        (givenReachable mctx rigidIds iface args scope)
        goal
    unifying => reportIfMany mctx boundary goal scope unifying

-- The verdict on a goal that no instance unifies with and that nothing left can determine.
-- It is `T-NO-IMPL`, since no types satisfy it, unless it [couldBeGiven]: a predicate in
-- scope is one it can become, so what it lacks is the types that would choose it.
export
reportUnreachedGoal : ModuleCtx -> OrdMap Unit -> Bool -> PredAt -> Unit
reportUnreachedGoal mctx rigidIds couldBeGiven (goal@(PredAt iface args loc)) =
  if couldBeGiven then
    pushBoundaryAmbiguity mctx rigidIds args loc iface.irName []
  else
    reportUndeterminedNoImpl mctx goal

reportIfMany : ModuleCtx ->
  GoalBoundary ->
  PredAt ->
  ScopeId ->
  List (ImplRow, List (Int, Mono)) ->
  Unit
reportIfMany mctx boundary (goal@(PredAt iface args loc)) scope unifying =
  match verdictReach mctx boundary goal scope unifying
    ReachMany =>
      verdictCandidates mctx boundary.gbWindow args unifying
        |> map (fst >> ieRowTys)
        |> pushBoundaryAmbiguity mctx boundary.gbRigidIds args loc iface.irName
    ReachOne row =>
      -- An instance that matches but for a row or an authority, none of them open to take
      -- the head's, is no evidence for the goal.
      if differsInIndex args row then
        reportHeadDiffers
          { siteFor mctx | sxSite = loc }
          iface
          (ieRowTys row)
          args
      else
        noteVerdictRow mctx iface args row
    ReachNone => ()

differsInIndex : List Mono -> ImplRow -> Bool
differsInIndex args row =
  rowTypesMatch args row
    && not (hasOpenIndex args)
    && not (rowHeadMatches args row)

-- Files the instance [row] a verdict reached for a goal it leaves open, so the goal's
-- route and its hold read the instance the verdict counted, with the goals of its own
-- boundary, rather than count again without them (`determinedGoalInstance`).  One that
-- the goal does not take as it stands is the hold's to judge.
noteVerdictRow : ModuleCtx -> IfaceRef -> List Mono -> ImplRow -> Unit
noteVerdictRow mctx iface args row =
  if rowHeadMatches args row
    && isNone (determinedGoalInstance mctx iface args) then
    fileDeterminedRow mctx row args

-- DIAGNOSTIC-CODES-DESIGN `T-NO-IMPL` for an undetermined goal, each variable rendered
-- as `_`.
export
reportUndeterminedNoImpl : ModuleCtx -> PredAt -> Unit
reportUndeterminedNoImpl mctx goal =
  undeterminedNoImpl mctx goal
  -- The report explains the goal's variables, so a later check of the same goal
  -- does not print it again with letters.
  poisonVars mctx (flatMap monoUnboundIds goal.args)

undeterminedNoImpl : ModuleCtx -> PredAt -> Unit
undeterminedNoImpl mctx (PredAt iface [a] loc) =
  let shown =
    if isUnboundTvar a then [a] else withHoles mctx.mcGraph (_ => True) [a]
  pushUndeterminedNoImpl mctx iface loc [a] shown
undeterminedNoImpl mctx (PredAt iface args loc)
  | malformedImplAnswers mctx iface args = noteMalformedImplAnswer mctx loc
  | otherwise =
    pushTypeErrorOncePerExpr
      mctx
      (TcDiag
        TNoImpl
        1
        (orElseLoc loc mctx.mcLoc)
        (undeterminedNoImplMsg
          mctx.mcGraph
          (ifaceLabelHere mctx iface)
          (typesHere mctx args))
        None
        None
        (TcClash (frozenClash (MissingImpl iface.irName args))))

-- The verdict on a boundary's goals that determination left open, once the
-- group's schemes are registered.  A goal is this boundary's to judge when it has a
-- variable nothing outside the boundary can bind: not held rigid ([rigidIds], the
-- enclosing scope's), not quantified by a scheme (the caller's), and not in the
-- type of a non-generalized member ([liveIds], which a later group can still
-- ground, §6.2 T2).  Such a goal is judged by `reportUndeterminedGoal` in full,
-- whether a constrained call posed it ([callObls]) or an interface method's own
-- occurrence did ([implObls]): nothing left can give it a type (§6.2 T4).
export
rejectUndeterminedVectors : ModuleCtx ->
  OrdMap Unit ->
  OrdMap Unit ->
  List UObligation ->
  List UObligation ->
  Unit
rejectUndeterminedVectors mctx rigidIds liveIds implObls callObls =
  let obls = implObls ++ callObls
  if isNonEmptyL obls then
    let boundary = GoalBoundary {
      gbRigidIds = rigidIds,
      gbWindow = goalWindowOf mctx.mcGraph obls,
    }
    each (undeterminedVectorVerdict mctx boundary liveIds) obls

-- A goal on a live variable waits for quiescence (`judgeQuiescentGoals`) with its
-- [boundary].
-- So does one whose only open variables the boundary holds, when one of them is live
-- (an argument position of a non-generalized member): no group of the module owns it,
-- and only the graph can still ground it (`judgeLiveGoals`).
export
undeterminedVectorVerdict : ModuleCtx ->
  GoalBoundary ->
  OrdMap Unit ->
  UObligation ->
  Unit
undeterminedVectorVerdict mctx boundary liveIds o =
  let rigidIds = boundary.gbRigidIds
  let args = map normalize (uOblArgs mctx.mcGraph o)
  let ids = flatMap monoUnboundIds args
  let isLive = i => omHasKey (intToString i) liveIds
  if undeterminedGoalExempt mctx o.pred.iface args o.uoScope then
    ()
  else if anyList (i => boundaryOwnsOpen mctx rigidIds i) ids then
    if anyList isLive ids then
      mctx.mcCells.quiescentGoalsRef :=
        (boundary, o) :: mctx.mcCells.quiescentGoalsRef.value
    else if isEmptyL (sigCellsOf rigidIds (flatMap monoVarCells args)) then
      reportUndeterminedGoal
        mctx
        boundary
        (PredAt o.pred.iface args o.loc)
        o.uoScope
    else
      reportMixedGoalAmbiguity
        mctx
        boundary
        (PredAt o.pred.iface args o.loc)
        o.uoScope
  else if anyList isLive ids then
    mctx.mcCells.heldLiveGoalsRef :=
      (boundary, o) :: mctx.mcCells.heldLiveGoalsRef.value

-- A goal that mentions both a rigid variable and one only this boundary could have
-- fixed.  Whatever the enclosing scope instantiates the rigid variable to, the
-- other stays open, so two or more instances reachable under some instantiation
-- with no stable minimum is `T-AMBIGUOUS-INSTANCE` (§6.2 T4).  Fewer is left
-- unjudged here: whether the rigid variable can take that instance's type is the
-- impl-body and signature checks' question.
reportMixedGoalAmbiguity : ModuleCtx ->
  GoalBoundary ->
  PredAt ->
  ScopeId ->
  Unit
reportMixedGoalAmbiguity mctx boundary (goal@(PredAt iface args _)) scope =
  goalCandidates mctx omEmpty args (goalRows mctx iface args)
    |> reportIfMany mctx boundary goal scope

-- The verdict on the goals on a variable D3 clause 3 withheld, once the second
-- determination has run.  The boundary owns that variable and, unless a scheme
-- quantifies it, nothing after it can choose it, so a goal on it that two or more candidates still unify with is
-- `T-AMBIGUOUS-INSTANCE`, even when it also mentions a rigid variable: the
-- candidates are counted with [rigidIds] held rigid, and an instantiation of a
-- rigid variable can only add candidates, never remove one.  Zero candidates is
-- left to `rejectUndeterminedVectors`, whose `T-NO-IMPL` keeps the rigid
-- exemption.
export
rejectWithheldAmbiguity : ModuleCtx ->
  OrdMap Unit ->
  List Mono ->
  List UObligation ->
  Unit
rejectWithheldAmbiguity _mctx _ [] _ = ()
rejectWithheldAmbiguity mctx rigidIds withheld obls =
  match withheldGoals mctx.mcGraph withheld obls
    [] => ()
    held =>
      let boundary = GoalBoundary {
        gbRigidIds = rigidIds,
        gbWindow = goalWindowOf mctx.mcGraph obls,
      }
      each (withheldVectorVerdict mctx boundary) held

-- The goals of [obls] that mention a still-open variable of [withheld].
withheldGoals : GraphCtx -> List Mono -> List UObligation -> List UObligation
withheldGoals gctx withheld obls =
  let heldIds = idSetInsertAll (flatMap monoUnboundIds withheld) Map.empty
  filterList
    (o =>
      anyList
        (i => IdMap.has i heldIds)
        (flatMap monoUnboundIds (uOblArgs gctx o)))
    obls

withheldVectorVerdict : ModuleCtx -> GoalBoundary -> UObligation -> Unit
withheldVectorVerdict mctx boundary o =
  let args = map normalize (uOblArgs mctx.mcGraph o)
  let iface = o.pred.iface
  if not (undeterminedGoalExempt mctx iface args o.uoScope) then
    goalCandidates mctx boundary.gbRigidIds args (goalRows mctx iface args)
      |> reportIfMany mctx boundary (PredAt iface args o.loc) o.uoScope

-- [args] with each variable whose id [open] selects rendered as `_`.
export
withHoles : GraphCtx -> (Int -> Bool) -> List Mono -> List Mono
withHoles gctx open args =
  let cells = filterList (c => open (tyvarId c)) (flatMap monoVarCells args)
  map (substMono gctx (map (c => (tyvarId c, TRigid "_")) cells) [] []) args

-- DIAGNOSTIC-CODES-DESIGN `T-NO-IMPL`, undetermined vector: each variable renders
-- as `_`, since a letter would read as a name the program wrote.
undeterminedNoImplMsg : GraphCtx -> String -> List Mono -> String
undeterminedNoImplMsg gctx iface args =
  let shown = withHoles gctx (_ => True) args
  let positions = indexed args
  let fixed = filterList (p => monoClosed (snd p)) positions
  let open = filterList (p => not (monoClosed (snd p))) positions
  let head = "no impl of \{iface} for \{ppPredArgsShared shown}"
  if isNonEmptyL fixed && allList (p => isUnboundTvar (snd p)) open then
    let has =
      join
        " and "
        (map
          (p =>
            "`\{ppMonosShared [snd p]}` in its \{ordinalWord (fst p)} position")
          fixed)
    let free = join " and " (map (p => ordinalWord (fst p)) open)
    let noun = if listLen open == 1 then "position" else "positions"
    "\{head}; no impl of `\{iface}` has \{has}, so no type for the \{free} \{noun} can satisfy it"
  else
    "\{head}; no impl of `\{iface}` has that shape, so no type for `_` can satisfy it"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_solve") ((mem "determinationCandidates" false) (mem "givenReachable" false) (mem "givenRulesOut" false) (mem "fileDeterminedRow" false) (mem "goalWindowOf" false) (mem "uOblArgs" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "ordinalWord" false))))
(DUse false (UseGroup ("types" "tc_goals") ((mem "UObligation" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "GraphCtx" false) (mem "ModuleCtx" false) (mem "siteFor" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeErrorOncePerExpr" false) (mem "boundaryOwnsOpen" false) (mem "typesHere" false) (mem "ifaceLabelHere" false) (mem "malformedImplAnswers" false) (mem "noteMalformedImplAnswer" false) (mem "pushBoundaryAmbiguity" false) (mem "pushUndeterminedNoImpl" false))))
(DUse false (UseGroup ("types" "tc_solve_entail") ((mem "determinedGoalInstance" false) (mem "goalCandidates" false) (mem "goalReach" false) (mem "goalRows" false) (mem "rowCountsFor" false) (mem "rowHeadMatches" false) (mem "hasOpenIndex" false) (mem "rowTypesMatch" false) (mem "reportHeadDiffers" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "ImplRow" true))))
(DUse false (UseGroup ("types" "tc_boundary_goals") ((mem "GoalBoundary" true) (mem "GoalWindow" false))))
(DUse false (UseGroup ("types" "tc_goal_preds") ((mem "PredAt" true))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "monoClosed" false) (mem "monoUnboundIds" false) (mem "monoVarCells" false) (mem "monoVectorClosed" false) (mem "sigCellsOf" false) (mem "substMono" false) (mem "tyvarId" false) (mem "declaredOblArgOk" false) (mem "idSetInsertAll" false) (mem "isUnboundTvar" false))))
(DUse false (UseGroup ("types" "tc_impl_env") ((mem "ieRowTys" false))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "isPoisoned" false) (mem "poisonVars" false))))
(DUse false (UseGroup ("types" "tc_walks") ((mem "GoalReach" true))))
(DUse false (UseGroup ("types" "tc_solve_givens") ((mem "goalGivenAt" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "publish") ((mem "Behind" true) (mem "Clash" true) (mem "TcDiag" true) (mem "frozenClash" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "orElseLoc" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true) (mem "normalize" false) (mem "ppMonosShared" false) (mem "ppPredArgsShared" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omHasKey" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false))))
(DUse false (UseGroup ("list") ((mem "indexed" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "reportRefusedGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "PredAt") (TyFun (TyCon "ScopeId") (TyCon "Unit")))))
(DFunDef false "reportRefusedGoal" ((PVar "mctx") (PVar "goal") (PVar "scope")) (EApp (EApp (EApp (EApp (EVar "reportUndeterminedGoal") (EVar "mctx")) (EApp (EVar "boundaryAlone") (EVar "mctx"))) (EVar "goal")) (EVar "scope")))
(DTypeSig false "boundaryAlone" (TyFun (TyCon "ModuleCtx") (TyCon "GoalBoundary")))
(DFunDef false "boundaryAlone" ((PVar "mctx")) (ERecordCreate "GoalBoundary" ((fa "gbRigidIds" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (fa "gbWindow" (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EListLit))))))
(DTypeSig true "goalIsAmbiguous" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "PredAt") (TyFun (TyCon "ScopeId") (TyCon "Bool")))))
(DFunDef false "goalIsAmbiguous" ((PVar "mctx") (PAs "goal" (PCon "PredAt" (PVar "iface") (PVar "args") PWild)) (PVar "scope")) (EBlock (DoLet false false (PVar "rigidIds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (arm (PList) () (EVar "False")) (arm (PVar "unifying") () (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEmptyL") (EApp (EApp (EVar "sigCellsOf") (EVar "rigidIds")) (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args")))) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "goalJudgedElsewhere") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope")))) (EApp (EVar "reachesMany") (EApp (EApp (EApp (EApp (EApp (EVar "verdictReach") (EVar "mctx")) (EApp (EVar "boundaryAlone") (EVar "mctx"))) (EVar "goal")) (EVar "scope")) (EVar "unifying")))))))))
(DTypeSig false "reachesMany" (TyFun (TyCon "GoalReach") (TyCon "Bool")))
(DFunDef false "reachesMany" ((PCon "ReachMany")) (EVar "True"))
(DFunDef false "reachesMany" (PWild) (EVar "False"))
(DTypeSig false "verdictCandidates" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalWindow") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))) (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))))))))
(DFunDef false "verdictCandidates" ((PVar "mctx") (PVar "window") (PVar "args") (PVar "unifying")) (EMatch (EApp (EApp (EApp (EApp (EVar "determinationCandidates") (EVar "mctx")) (EVar "window")) (EVar "args")) (EVar "unifying")) (arm (PList) () (EApp (EApp (EVar "filterList") (ELam ((PVar "cand")) (EApp (EApp (EVar "rowCountsFor") (EVar "args")) (EApp (EVar "fst") (EVar "cand"))))) (EVar "unifying"))) (arm (PVar "counted") () (EVar "counted"))))
(DTypeSig true "verdictReach" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalBoundary") (TyFun (TyCon "PredAt") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))) (TyCon "GoalReach")))))))
(DFunDef false "verdictReach" ((PVar "mctx") (PVar "boundary") (PCon "PredAt" (PVar "iface") (PVar "args") PWild) (PVar "scope") (PVar "unifying")) (EMatch (EApp (EApp (EVar "goalReach") (EVar "args")) (EApp (EApp (EApp (EApp (EVar "verdictCandidates") (EVar "mctx")) (EFieldAccess (EVar "boundary") "gbWindow")) (EVar "args")) (EVar "unifying"))) (arm (PCon "ReachOne" (PVar "row")) ((GBool (EApp (EApp (EApp (EApp (EApp (EApp (EVar "givenRulesOut") (EVar "mctx")) (EFieldAccess (EVar "boundary") "gbRigidIds")) (EVar "iface")) (EVar "args")) (EVar "scope")) (EVar "row")))) (EVar "ReachMany")) (arm (PVar "reach") () (EVar "reach"))))
(DTypeSig true "undeterminedGoalExempt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyCon "Bool"))))))
(DFunDef false "undeterminedGoalExempt" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "scope")) (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "goalJudgedElsewhere") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope")) (EApp (EApp (EVar "allList") (EApp (EVar "declaredOblArgOk") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "deferrableVarIds") "value"))))) (EVar "args"))))
(DTypeSig false "goalJudgedElsewhere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyCon "Bool"))))))
(DFunDef false "goalJudgedElsewhere" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "scope")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "Num"))) (EApp (EVar "monoVectorClosed") (EVar "args"))) (EApp (EApp (EVar "any") (EApp (EVar "isPoisoned") (EVar "mctx"))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EApp (EApp (EApp (EApp (EVar "goalGivenAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args")) (EVar "scope"))))
(DTypeSig true "reportUndeterminedGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalBoundary") (TyFun (TyCon "PredAt") (TyFun (TyCon "ScopeId") (TyCon "Unit"))))))
(DFunDef false "reportUndeterminedGoal" ((PVar "mctx") (PVar "boundary") (PAs "goal" (PCon "PredAt" (PVar "iface") (PVar "args") PWild)) (PVar "scope")) (EBlock (DoLet false false (PVar "rigidIds") (EFieldAccess (EVar "boundary") "gbRigidIds")) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (arm (PList) () (EApp (EApp (EApp (EApp (EVar "reportUnreachedGoal") (EVar "mctx")) (EVar "rigidIds")) (EApp (EApp (EApp (EApp (EApp (EVar "givenReachable") (EVar "mctx")) (EVar "rigidIds")) (EVar "iface")) (EVar "args")) (EVar "scope"))) (EVar "goal"))) (arm (PVar "unifying") () (EApp (EApp (EApp (EApp (EApp (EVar "reportIfMany") (EVar "mctx")) (EVar "boundary")) (EVar "goal")) (EVar "scope")) (EVar "unifying")))))))
(DTypeSig true "reportUnreachedGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Bool") (TyFun (TyCon "PredAt") (TyCon "Unit"))))))
(DFunDef false "reportUnreachedGoal" ((PVar "mctx") (PVar "rigidIds") (PVar "couldBeGiven") (PAs "goal" (PCon "PredAt" (PVar "iface") (PVar "args") (PVar "loc")))) (EIf (EVar "couldBeGiven") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushBoundaryAmbiguity") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EVar "loc")) (EFieldAccess (EVar "iface") "irName")) (EListLit)) (EApp (EApp (EVar "reportUndeterminedNoImpl") (EVar "mctx")) (EVar "goal"))))
(DTypeSig false "reportIfMany" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalBoundary") (TyFun (TyCon "PredAt") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))) (TyCon "Unit")))))))
(DFunDef false "reportIfMany" ((PVar "mctx") (PVar "boundary") (PAs "goal" (PCon "PredAt" (PVar "iface") (PVar "args") (PVar "loc"))) (PVar "scope") (PVar "unifying")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "verdictReach") (EVar "mctx")) (EVar "boundary")) (EVar "goal")) (EVar "scope")) (EVar "unifying")) (arm (PCon "ReachMany") () (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EApp (EVar "verdictCandidates") (EVar "mctx")) (EFieldAccess (EVar "boundary") "gbWindow")) (EVar "args")) (EVar "unifying")) (EApp (EVar "map") (EBinOp ">>" (EVar "fst") (EVar "ieRowTys")))) (EApp (EApp (EApp (EApp (EApp (EVar "pushBoundaryAmbiguity") (EVar "mctx")) (EFieldAccess (EVar "boundary") "gbRigidIds")) (EVar "args")) (EVar "loc")) (EFieldAccess (EVar "iface") "irName")))) (arm (PCon "ReachOne" (PVar "row")) () (EIf (EApp (EApp (EVar "differsInIndex") (EVar "args")) (EVar "row")) (EApp (EApp (EApp (EApp (EVar "reportHeadDiffers") (ERecordUpdate (EApp (EVar "siteFor") (EVar "mctx")) ((fa "sxSite" (EVar "loc"))))) (EVar "iface")) (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "args")) (EApp (EApp (EApp (EApp (EVar "noteVerdictRow") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "row")))) (arm (PCon "ReachNone") () (ELit LUnit))))
(DTypeSig false "differsInIndex" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyCon "Bool"))))
(DFunDef false "differsInIndex" ((PVar "args") (PVar "row")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "rowTypesMatch") (EVar "args")) (EVar "row")) (EApp (EVar "not") (EApp (EVar "hasOpenIndex") (EVar "args")))) (EApp (EVar "not") (EApp (EApp (EVar "rowHeadMatches") (EVar "args")) (EVar "row")))))
(DTypeSig false "noteVerdictRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyCon "Unit"))))))
(DFunDef false "noteVerdictRow" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "row")) (EIf (EBinOp "&&" (EApp (EApp (EVar "rowHeadMatches") (EVar "args")) (EVar "row")) (EApp (EVar "isNone") (EApp (EApp (EApp (EVar "determinedGoalInstance") (EVar "mctx")) (EVar "iface")) (EVar "args")))) (EApp (EApp (EApp (EVar "fileDeterminedRow") (EVar "mctx")) (EVar "row")) (EVar "args")) (ELit LUnit)))
(DTypeSig true "reportUndeterminedNoImpl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "PredAt") (TyCon "Unit"))))
(DFunDef false "reportUndeterminedNoImpl" ((PVar "mctx") (PVar "goal")) (EBlock (DoExpr (EApp (EApp (EVar "undeterminedNoImpl") (EVar "mctx")) (EVar "goal"))) (DoExpr (EApp (EApp (EVar "poisonVars") (EVar "mctx")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EFieldAccess (EVar "goal") "args"))))))
(DTypeSig false "undeterminedNoImpl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "PredAt") (TyCon "Unit"))))
(DFunDef false "undeterminedNoImpl" ((PVar "mctx") (PCon "PredAt" (PVar "iface") (PList (PVar "a")) (PVar "loc"))) (EBlock (DoLet false false (PVar "shown") (EIf (EApp (EVar "isUnboundTvar") (EVar "a")) (EListLit (EVar "a")) (EApp (EApp (EApp (EVar "withHoles") (EFieldAccess (EVar "mctx") "mcGraph")) (ELam (PWild) (EVar "True"))) (EListLit (EVar "a"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "pushUndeterminedNoImpl") (EVar "mctx")) (EVar "iface")) (EVar "loc")) (EListLit (EVar "a"))) (EVar "shown")))))
(DFunDef false "undeterminedNoImpl" ((PVar "mctx") (PCon "PredAt" (PVar "iface") (PVar "args") (PVar "loc"))) (EIf (EApp (EApp (EApp (EVar "malformedImplAnswers") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EApp (EApp (EVar "noteMalformedImplAnswer") (EVar "mctx")) (EVar "loc")) (EIf (EVar "otherwise") (EApp (EApp (EVar "pushTypeErrorOncePerExpr") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "TNoImpl")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EApp (EApp (EApp (EVar "undeterminedNoImplMsg") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "ifaceLabelHere") (EVar "mctx")) (EVar "iface"))) (EApp (EApp (EVar "typesHere") (EVar "mctx")) (EVar "args")))) (EVar "None")) (EVar "None")) (EApp (EVar "TcClash") (EApp (EVar "frozenClash") (EApp (EApp (EVar "MissingImpl") (EFieldAccess (EVar "iface") "irName")) (EVar "args")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "rejectUndeterminedVectors" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))))
(DFunDef false "rejectUndeterminedVectors" ((PVar "mctx") (PVar "rigidIds") (PVar "liveIds") (PVar "implObls") (PVar "callObls")) (EBlock (DoLet false false (PVar "obls") (EBinOp "++" (EVar "implObls") (EVar "callObls"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "obls")) (EBlock (DoLet false false (PVar "boundary") (ERecordCreate "GoalBoundary" ((fa "gbRigidIds" (EVar "rigidIds")) (fa "gbWindow" (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "obls")))))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EApp (EVar "undeterminedVectorVerdict") (EVar "mctx")) (EVar "boundary")) (EVar "liveIds"))) (EVar "obls")))) (ELit LUnit)))))
(DTypeSig true "undeterminedVectorVerdict" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalBoundary") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "UObligation") (TyCon "Unit"))))))
(DFunDef false "undeterminedVectorVerdict" ((PVar "mctx") (PVar "boundary") (PVar "liveIds") (PVar "o")) (EBlock (DoLet false false (PVar "rigidIds") (EFieldAccess (EVar "boundary") "gbRigidIds")) (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "ids") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (DoLet false false (PVar "isLive") (ELam ((PVar "i")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "liveIds")))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EVar "undeterminedGoalExempt") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")) (ELit LUnit) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "boundaryOwnsOpen") (EVar "mctx")) (EVar "rigidIds")) (EVar "i")))) (EVar "ids")) (EIf (EApp (EApp (EVar "anyList") (EVar "isLive")) (EVar "ids")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "quiescentGoalsRef")) (EBinOp "::" (ETuple (EVar "boundary") (EVar "o")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "quiescentGoalsRef") "value"))) (EIf (EApp (EVar "isEmptyL") (EApp (EApp (EVar "sigCellsOf") (EVar "rigidIds")) (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args")))) (EApp (EApp (EApp (EApp (EVar "reportUndeterminedGoal") (EVar "mctx")) (EVar "boundary")) (EApp (EApp (EApp (EVar "PredAt") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "loc"))) (EFieldAccess (EVar "o") "uoScope")) (EApp (EApp (EApp (EApp (EVar "reportMixedGoalAmbiguity") (EVar "mctx")) (EVar "boundary")) (EApp (EApp (EApp (EVar "PredAt") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "loc"))) (EFieldAccess (EVar "o") "uoScope")))) (EIf (EApp (EApp (EVar "anyList") (EVar "isLive")) (EVar "ids")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "heldLiveGoalsRef")) (EBinOp "::" (ETuple (EVar "boundary") (EVar "o")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "heldLiveGoalsRef") "value"))) (ELit LUnit)))))))
(DTypeSig false "reportMixedGoalAmbiguity" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalBoundary") (TyFun (TyCon "PredAt") (TyFun (TyCon "ScopeId") (TyCon "Unit"))))))
(DFunDef false "reportMixedGoalAmbiguity" ((PVar "mctx") (PVar "boundary") (PAs "goal" (PCon "PredAt" (PVar "iface") (PVar "args") PWild)) (PVar "scope")) (EBinOp "|>" (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "omEmpty")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (EApp (EApp (EApp (EApp (EVar "reportIfMany") (EVar "mctx")) (EVar "boundary")) (EVar "goal")) (EVar "scope"))))
(DTypeSig true "rejectWithheldAmbiguity" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit"))))))
(DFunDef false "rejectWithheldAmbiguity" ((PVar "_mctx") PWild (PList) PWild) (ELit LUnit))
(DFunDef false "rejectWithheldAmbiguity" ((PVar "mctx") (PVar "rigidIds") (PVar "withheld") (PVar "obls")) (EMatch (EApp (EApp (EApp (EVar "withheldGoals") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "withheld")) (EVar "obls")) (arm (PList) () (ELit LUnit)) (arm (PVar "held") () (EBlock (DoLet false false (PVar "boundary") (ERecordCreate "GoalBoundary" ((fa "gbRigidIds" (EVar "rigidIds")) (fa "gbWindow" (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "obls")))))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EVar "withheldVectorVerdict") (EVar "mctx")) (EVar "boundary"))) (EVar "held")))))))
(DTypeSig false "withheldGoals" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "UObligation"))))))
(DFunDef false "withheldGoals" ((PVar "gctx") (PVar "withheld") (PVar "obls")) (EBlock (DoLet false false (PVar "heldIds") (EApp (EApp (EVar "idSetInsertAll") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "withheld"))) (EVar "Map.empty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "heldIds")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o")))))) (EVar "obls")))))
(DTypeSig false "withheldVectorVerdict" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalBoundary") (TyFun (TyCon "UObligation") (TyCon "Unit")))))
(DFunDef false "withheldVectorVerdict" ((PVar "mctx") (PVar "boundary") (PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "undeterminedGoalExempt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope"))) (EBinOp "|>" (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EFieldAccess (EVar "boundary") "gbRigidIds")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (EApp (EApp (EApp (EApp (EVar "reportIfMany") (EVar "mctx")) (EVar "boundary")) (EApp (EApp (EApp (EVar "PredAt") (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "loc"))) (EFieldAccess (EVar "o") "uoScope"))) (ELit LUnit)))))
(DTypeSig true "withHoles" (TyFun (TyCon "GraphCtx") (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "withHoles" ((PVar "gctx") (PVar "open") (PVar "args")) (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "open") (EApp (EVar "tyvarId") (EVar "c"))))) (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args")))) (DoExpr (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EVar "substMono") (EVar "gctx")) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (ETuple (EApp (EVar "tyvarId") (EVar "c")) (EApp (EVar "TRigid") (ELit (LString "_")))))) (EVar "cells"))) (EListLit)) (EListLit))) (EVar "args")))))
(DTypeSig false "undeterminedNoImplMsg" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))
(DFunDef false "undeterminedNoImplMsg" ((PVar "gctx") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EApp (EVar "withHoles") (EVar "gctx")) (ELam (PWild) (EVar "True"))) (EVar "args"))) (DoLet false false (PVar "positions") (EApp (EVar "indexed") (EVar "args"))) (DoLet false false (PVar "fixed") (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EVar "monoClosed") (EApp (EVar "snd") (EVar "p"))))) (EVar "positions"))) (DoLet false false (PVar "open") (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EVar "monoClosed") (EApp (EVar "snd") (EVar "p")))))) (EVar "positions"))) (DoLet false false (PVar "head") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no impl of ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " for "))) (EApp (EVar "$core.display") (EApp (EVar "ppPredArgsShared") (EVar "shown")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "fixed")) (EApp (EApp (EVar "allList") (ELam ((PVar "p")) (EApp (EVar "isUnboundTvar") (EApp (EVar "snd") (EVar "p"))))) (EVar "open"))) (EBlock (DoLet false false (PVar "has") (EApp (EApp (EVar "join") (ELit (LString " and "))) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "ppMonosShared") (EListLit (EApp (EVar "snd") (EVar "p")))))) (ELit (LString "` in its "))) (EApp (EVar "$core.display") (EApp (EVar "ordinalWord") (EApp (EVar "fst") (EVar "p"))))) (ELit (LString " position"))))) (EVar "fixed")))) (DoLet false false (PVar "free") (EApp (EApp (EVar "join") (ELit (LString " and "))) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EVar "ordinalWord") (EApp (EVar "fst") (EVar "p"))))) (EVar "open")))) (DoLet false false (PVar "noun") (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "open")) (ELit (LInt 1))) (ELit (LString "position")) (ELit (LString "positions")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "; no impl of `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` has "))) (EApp (EVar "$core.display") (EVar "has"))) (ELit (LString ", so no type for the "))) (EApp (EVar "$core.display") (EVar "free"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "noun"))) (ELit (LString " can satisfy it"))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "; no impl of `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` has that shape, so no type for `_` can satisfy it")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_solve") ((mem "determinationCandidates" false) (mem "givenReachable" false) (mem "givenRulesOut" false) (mem "fileDeterminedRow" false) (mem "goalWindowOf" false) (mem "uOblArgs" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "ordinalWord" false))))
(DUse false (UseGroup ("types" "tc_goals") ((mem "UObligation" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "GraphCtx" false) (mem "ModuleCtx" false) (mem "siteFor" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeErrorOncePerExpr" false) (mem "boundaryOwnsOpen" false) (mem "typesHere" false) (mem "ifaceLabelHere" false) (mem "malformedImplAnswers" false) (mem "noteMalformedImplAnswer" false) (mem "pushBoundaryAmbiguity" false) (mem "pushUndeterminedNoImpl" false))))
(DUse false (UseGroup ("types" "tc_solve_entail") ((mem "determinedGoalInstance" false) (mem "goalCandidates" false) (mem "goalReach" false) (mem "goalRows" false) (mem "rowCountsFor" false) (mem "rowHeadMatches" false) (mem "hasOpenIndex" false) (mem "rowTypesMatch" false) (mem "reportHeadDiffers" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "ImplRow" true))))
(DUse false (UseGroup ("types" "tc_boundary_goals") ((mem "GoalBoundary" true) (mem "GoalWindow" false))))
(DUse false (UseGroup ("types" "tc_goal_preds") ((mem "PredAt" true))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "monoClosed" false) (mem "monoUnboundIds" false) (mem "monoVarCells" false) (mem "monoVectorClosed" false) (mem "sigCellsOf" false) (mem "substMono" false) (mem "tyvarId" false) (mem "declaredOblArgOk" false) (mem "idSetInsertAll" false) (mem "isUnboundTvar" false))))
(DUse false (UseGroup ("types" "tc_impl_env") ((mem "ieRowTys" false))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "isPoisoned" false) (mem "poisonVars" false))))
(DUse false (UseGroup ("types" "tc_walks") ((mem "GoalReach" true))))
(DUse false (UseGroup ("types" "tc_solve_givens") ((mem "goalGivenAt" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "publish") ((mem "Behind" true) (mem "Clash" true) (mem "TcDiag" true) (mem "frozenClash" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "orElseLoc" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true) (mem "normalize" false) (mem "ppMonosShared" false) (mem "ppPredArgsShared" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omHasKey" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false))))
(DUse false (UseGroup ("list") ((mem "indexed" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "reportRefusedGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "PredAt") (TyFun (TyCon "ScopeId") (TyCon "Unit")))))
(DFunDef false "reportRefusedGoal" ((PVar "mctx") (PVar "goal") (PVar "scope")) (EApp (EApp (EApp (EApp (EVar "reportUndeterminedGoal") (EVar "mctx")) (EApp (EVar "boundaryAlone") (EVar "mctx"))) (EVar "goal")) (EVar "scope")))
(DTypeSig false "boundaryAlone" (TyFun (TyCon "ModuleCtx") (TyCon "GoalBoundary")))
(DFunDef false "boundaryAlone" ((PVar "mctx")) (ERecordCreate "GoalBoundary" ((fa "gbRigidIds" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (fa "gbWindow" (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EListLit))))))
(DTypeSig true "goalIsAmbiguous" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "PredAt") (TyFun (TyCon "ScopeId") (TyCon "Bool")))))
(DFunDef false "goalIsAmbiguous" ((PVar "mctx") (PAs "goal" (PCon "PredAt" (PVar "iface") (PVar "args") PWild)) (PVar "scope")) (EBlock (DoLet false false (PVar "rigidIds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (arm (PList) () (EVar "False")) (arm (PVar "unifying") () (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEmptyL") (EApp (EApp (EVar "sigCellsOf") (EVar "rigidIds")) (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args")))) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "goalJudgedElsewhere") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope")))) (EApp (EVar "reachesMany") (EApp (EApp (EApp (EApp (EApp (EVar "verdictReach") (EVar "mctx")) (EApp (EVar "boundaryAlone") (EVar "mctx"))) (EVar "goal")) (EVar "scope")) (EVar "unifying")))))))))
(DTypeSig false "reachesMany" (TyFun (TyCon "GoalReach") (TyCon "Bool")))
(DFunDef false "reachesMany" ((PCon "ReachMany")) (EVar "True"))
(DFunDef false "reachesMany" (PWild) (EVar "False"))
(DTypeSig false "verdictCandidates" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalWindow") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))) (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))))))))
(DFunDef false "verdictCandidates" ((PVar "mctx") (PVar "window") (PVar "args") (PVar "unifying")) (EMatch (EApp (EApp (EApp (EApp (EVar "determinationCandidates") (EVar "mctx")) (EVar "window")) (EVar "args")) (EVar "unifying")) (arm (PList) () (EApp (EApp (EVar "filterList") (ELam ((PVar "cand")) (EApp (EApp (EVar "rowCountsFor") (EVar "args")) (EApp (EVar "fst") (EVar "cand"))))) (EVar "unifying"))) (arm (PVar "counted") () (EVar "counted"))))
(DTypeSig true "verdictReach" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalBoundary") (TyFun (TyCon "PredAt") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))) (TyCon "GoalReach")))))))
(DFunDef false "verdictReach" ((PVar "mctx") (PVar "boundary") (PCon "PredAt" (PVar "iface") (PVar "args") PWild) (PVar "scope") (PVar "unifying")) (EMatch (EApp (EApp (EVar "goalReach") (EVar "args")) (EApp (EApp (EApp (EApp (EVar "verdictCandidates") (EVar "mctx")) (EFieldAccess (EVar "boundary") "gbWindow")) (EVar "args")) (EVar "unifying"))) (arm (PCon "ReachOne" (PVar "row")) ((GBool (EApp (EApp (EApp (EApp (EApp (EApp (EVar "givenRulesOut") (EVar "mctx")) (EFieldAccess (EVar "boundary") "gbRigidIds")) (EVar "iface")) (EVar "args")) (EVar "scope")) (EVar "row")))) (EVar "ReachMany")) (arm (PVar "reach") () (EVar "reach"))))
(DTypeSig true "undeterminedGoalExempt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyCon "Bool"))))))
(DFunDef false "undeterminedGoalExempt" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "scope")) (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "goalJudgedElsewhere") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope")) (EApp (EApp (EVar "allList") (EApp (EVar "declaredOblArgOk") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "deferrableVarIds") "value"))))) (EVar "args"))))
(DTypeSig false "goalJudgedElsewhere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyCon "Bool"))))))
(DFunDef false "goalJudgedElsewhere" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "scope")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "Num"))) (EApp (EVar "monoVectorClosed") (EVar "args"))) (EApp (EApp (EDictApp "any") (EApp (EVar "isPoisoned") (EVar "mctx"))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EApp (EApp (EApp (EApp (EVar "goalGivenAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args")) (EVar "scope"))))
(DTypeSig true "reportUndeterminedGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalBoundary") (TyFun (TyCon "PredAt") (TyFun (TyCon "ScopeId") (TyCon "Unit"))))))
(DFunDef false "reportUndeterminedGoal" ((PVar "mctx") (PVar "boundary") (PAs "goal" (PCon "PredAt" (PVar "iface") (PVar "args") PWild)) (PVar "scope")) (EBlock (DoLet false false (PVar "rigidIds") (EFieldAccess (EVar "boundary") "gbRigidIds")) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (arm (PList) () (EApp (EApp (EApp (EApp (EVar "reportUnreachedGoal") (EVar "mctx")) (EVar "rigidIds")) (EApp (EApp (EApp (EApp (EApp (EVar "givenReachable") (EVar "mctx")) (EVar "rigidIds")) (EVar "iface")) (EVar "args")) (EVar "scope"))) (EVar "goal"))) (arm (PVar "unifying") () (EApp (EApp (EApp (EApp (EApp (EVar "reportIfMany") (EVar "mctx")) (EVar "boundary")) (EVar "goal")) (EVar "scope")) (EVar "unifying")))))))
(DTypeSig true "reportUnreachedGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Bool") (TyFun (TyCon "PredAt") (TyCon "Unit"))))))
(DFunDef false "reportUnreachedGoal" ((PVar "mctx") (PVar "rigidIds") (PVar "couldBeGiven") (PAs "goal" (PCon "PredAt" (PVar "iface") (PVar "args") (PVar "loc")))) (EIf (EVar "couldBeGiven") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushBoundaryAmbiguity") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EVar "loc")) (EFieldAccess (EVar "iface") "irName")) (EListLit)) (EApp (EApp (EVar "reportUndeterminedNoImpl") (EVar "mctx")) (EVar "goal"))))
(DTypeSig false "reportIfMany" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalBoundary") (TyFun (TyCon "PredAt") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))) (TyCon "Unit")))))))
(DFunDef false "reportIfMany" ((PVar "mctx") (PVar "boundary") (PAs "goal" (PCon "PredAt" (PVar "iface") (PVar "args") (PVar "loc"))) (PVar "scope") (PVar "unifying")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "verdictReach") (EVar "mctx")) (EVar "boundary")) (EVar "goal")) (EVar "scope")) (EVar "unifying")) (arm (PCon "ReachMany") () (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EApp (EVar "verdictCandidates") (EVar "mctx")) (EFieldAccess (EVar "boundary") "gbWindow")) (EVar "args")) (EVar "unifying")) (EApp (EMethodRef "map") (EBinOp ">>" (EVar "fst") (EVar "ieRowTys")))) (EApp (EApp (EApp (EApp (EApp (EVar "pushBoundaryAmbiguity") (EVar "mctx")) (EFieldAccess (EVar "boundary") "gbRigidIds")) (EVar "args")) (EVar "loc")) (EFieldAccess (EVar "iface") "irName")))) (arm (PCon "ReachOne" (PVar "row")) () (EIf (EApp (EApp (EVar "differsInIndex") (EVar "args")) (EVar "row")) (EApp (EApp (EApp (EApp (EVar "reportHeadDiffers") (ERecordUpdate (EApp (EVar "siteFor") (EVar "mctx")) ((fa "sxSite" (EVar "loc"))))) (EVar "iface")) (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "args")) (EApp (EApp (EApp (EApp (EVar "noteVerdictRow") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "row")))) (arm (PCon "ReachNone") () (ELit LUnit))))
(DTypeSig false "differsInIndex" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyCon "Bool"))))
(DFunDef false "differsInIndex" ((PVar "args") (PVar "row")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "rowTypesMatch") (EVar "args")) (EVar "row")) (EApp (EVar "not") (EApp (EVar "hasOpenIndex") (EVar "args")))) (EApp (EVar "not") (EApp (EApp (EVar "rowHeadMatches") (EVar "args")) (EVar "row")))))
(DTypeSig false "noteVerdictRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyCon "Unit"))))))
(DFunDef false "noteVerdictRow" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "row")) (EIf (EBinOp "&&" (EApp (EApp (EVar "rowHeadMatches") (EVar "args")) (EVar "row")) (EApp (EVar "isNone") (EApp (EApp (EApp (EVar "determinedGoalInstance") (EVar "mctx")) (EVar "iface")) (EVar "args")))) (EApp (EApp (EApp (EVar "fileDeterminedRow") (EVar "mctx")) (EVar "row")) (EVar "args")) (ELit LUnit)))
(DTypeSig true "reportUndeterminedNoImpl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "PredAt") (TyCon "Unit"))))
(DFunDef false "reportUndeterminedNoImpl" ((PVar "mctx") (PVar "goal")) (EBlock (DoExpr (EApp (EApp (EVar "undeterminedNoImpl") (EVar "mctx")) (EVar "goal"))) (DoExpr (EApp (EApp (EVar "poisonVars") (EVar "mctx")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EFieldAccess (EVar "goal") "args"))))))
(DTypeSig false "undeterminedNoImpl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "PredAt") (TyCon "Unit"))))
(DFunDef false "undeterminedNoImpl" ((PVar "mctx") (PCon "PredAt" (PVar "iface") (PList (PVar "a")) (PVar "loc"))) (EBlock (DoLet false false (PVar "shown") (EIf (EApp (EVar "isUnboundTvar") (EVar "a")) (EListLit (EVar "a")) (EApp (EApp (EApp (EVar "withHoles") (EFieldAccess (EVar "mctx") "mcGraph")) (ELam (PWild) (EVar "True"))) (EListLit (EVar "a"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "pushUndeterminedNoImpl") (EVar "mctx")) (EVar "iface")) (EVar "loc")) (EListLit (EVar "a"))) (EVar "shown")))))
(DFunDef false "undeterminedNoImpl" ((PVar "mctx") (PCon "PredAt" (PVar "iface") (PVar "args") (PVar "loc"))) (EIf (EApp (EApp (EApp (EVar "malformedImplAnswers") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EApp (EApp (EVar "noteMalformedImplAnswer") (EVar "mctx")) (EVar "loc")) (EIf (EVar "otherwise") (EApp (EApp (EVar "pushTypeErrorOncePerExpr") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "TNoImpl")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EApp (EApp (EApp (EVar "undeterminedNoImplMsg") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "ifaceLabelHere") (EVar "mctx")) (EVar "iface"))) (EApp (EApp (EVar "typesHere") (EVar "mctx")) (EVar "args")))) (EVar "None")) (EVar "None")) (EApp (EVar "TcClash") (EApp (EVar "frozenClash") (EApp (EApp (EVar "MissingImpl") (EFieldAccess (EVar "iface") "irName")) (EVar "args")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "rejectUndeterminedVectors" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))))
(DFunDef false "rejectUndeterminedVectors" ((PVar "mctx") (PVar "rigidIds") (PVar "liveIds") (PVar "implObls") (PVar "callObls")) (EBlock (DoLet false false (PVar "obls") (EBinOp "++" (EVar "implObls") (EVar "callObls"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "obls")) (EBlock (DoLet false false (PVar "boundary") (ERecordCreate "GoalBoundary" ((fa "gbRigidIds" (EVar "rigidIds")) (fa "gbWindow" (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "obls")))))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EVar "undeterminedVectorVerdict") (EVar "mctx")) (EVar "boundary")) (EVar "liveIds"))) (EVar "obls")))) (ELit LUnit)))))
(DTypeSig true "undeterminedVectorVerdict" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalBoundary") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "UObligation") (TyCon "Unit"))))))
(DFunDef false "undeterminedVectorVerdict" ((PVar "mctx") (PVar "boundary") (PVar "liveIds") (PVar "o")) (EBlock (DoLet false false (PVar "rigidIds") (EFieldAccess (EVar "boundary") "gbRigidIds")) (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "ids") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (DoLet false false (PVar "isLive") (ELam ((PVar "i")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "liveIds")))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EVar "undeterminedGoalExempt") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")) (ELit LUnit) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "boundaryOwnsOpen") (EVar "mctx")) (EVar "rigidIds")) (EVar "i")))) (EVar "ids")) (EIf (EApp (EApp (EVar "anyList") (EVar "isLive")) (EVar "ids")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "quiescentGoalsRef")) (EBinOp "::" (ETuple (EVar "boundary") (EVar "o")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "quiescentGoalsRef") "value"))) (EIf (EApp (EVar "isEmptyL") (EApp (EApp (EVar "sigCellsOf") (EVar "rigidIds")) (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args")))) (EApp (EApp (EApp (EApp (EVar "reportUndeterminedGoal") (EVar "mctx")) (EVar "boundary")) (EApp (EApp (EApp (EVar "PredAt") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "loc"))) (EFieldAccess (EVar "o") "uoScope")) (EApp (EApp (EApp (EApp (EVar "reportMixedGoalAmbiguity") (EVar "mctx")) (EVar "boundary")) (EApp (EApp (EApp (EVar "PredAt") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "loc"))) (EFieldAccess (EVar "o") "uoScope")))) (EIf (EApp (EApp (EVar "anyList") (EVar "isLive")) (EVar "ids")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "heldLiveGoalsRef")) (EBinOp "::" (ETuple (EVar "boundary") (EVar "o")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "heldLiveGoalsRef") "value"))) (ELit LUnit)))))))
(DTypeSig false "reportMixedGoalAmbiguity" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalBoundary") (TyFun (TyCon "PredAt") (TyFun (TyCon "ScopeId") (TyCon "Unit"))))))
(DFunDef false "reportMixedGoalAmbiguity" ((PVar "mctx") (PVar "boundary") (PAs "goal" (PCon "PredAt" (PVar "iface") (PVar "args") PWild)) (PVar "scope")) (EBinOp "|>" (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "omEmpty")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (EApp (EApp (EApp (EApp (EVar "reportIfMany") (EVar "mctx")) (EVar "boundary")) (EVar "goal")) (EVar "scope"))))
(DTypeSig true "rejectWithheldAmbiguity" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit"))))))
(DFunDef false "rejectWithheldAmbiguity" ((PVar "_mctx") PWild (PList) PWild) (ELit LUnit))
(DFunDef false "rejectWithheldAmbiguity" ((PVar "mctx") (PVar "rigidIds") (PVar "withheld") (PVar "obls")) (EMatch (EApp (EApp (EApp (EVar "withheldGoals") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "withheld")) (EVar "obls")) (arm (PList) () (ELit LUnit)) (arm (PVar "held") () (EBlock (DoLet false false (PVar "boundary") (ERecordCreate "GoalBoundary" ((fa "gbRigidIds" (EVar "rigidIds")) (fa "gbWindow" (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "obls")))))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "withheldVectorVerdict") (EVar "mctx")) (EVar "boundary"))) (EVar "held")))))))
(DTypeSig false "withheldGoals" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "UObligation"))))))
(DFunDef false "withheldGoals" ((PVar "gctx") (PVar "withheld") (PVar "obls")) (EBlock (DoLet false false (PVar "heldIds") (EApp (EApp (EVar "idSetInsertAll") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "withheld"))) (EVar "Map.empty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "heldIds")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o")))))) (EVar "obls")))))
(DTypeSig false "withheldVectorVerdict" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalBoundary") (TyFun (TyCon "UObligation") (TyCon "Unit")))))
(DFunDef false "withheldVectorVerdict" ((PVar "mctx") (PVar "boundary") (PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "undeterminedGoalExempt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope"))) (EBinOp "|>" (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EFieldAccess (EVar "boundary") "gbRigidIds")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (EApp (EApp (EApp (EApp (EVar "reportIfMany") (EVar "mctx")) (EVar "boundary")) (EApp (EApp (EApp (EVar "PredAt") (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "loc"))) (EFieldAccess (EVar "o") "uoScope"))) (ELit LUnit)))))
(DTypeSig true "withHoles" (TyFun (TyCon "GraphCtx") (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "withHoles" ((PVar "gctx") (PVar "open") (PVar "args")) (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "open") (EApp (EVar "tyvarId") (EVar "c"))))) (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args")))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EVar "substMono") (EVar "gctx")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (ETuple (EApp (EVar "tyvarId") (EVar "c")) (EApp (EVar "TRigid") (ELit (LString "_")))))) (EVar "cells"))) (EListLit)) (EListLit))) (EVar "args")))))
(DTypeSig false "undeterminedNoImplMsg" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))
(DFunDef false "undeterminedNoImplMsg" ((PVar "gctx") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EApp (EVar "withHoles") (EVar "gctx")) (ELam (PWild) (EVar "True"))) (EVar "args"))) (DoLet false false (PVar "positions") (EApp (EVar "indexed") (EVar "args"))) (DoLet false false (PVar "fixed") (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EVar "monoClosed") (EApp (EVar "snd") (EVar "p"))))) (EVar "positions"))) (DoLet false false (PVar "open") (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EVar "monoClosed") (EApp (EVar "snd") (EVar "p")))))) (EVar "positions"))) (DoLet false false (PVar "head") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no impl of ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " for "))) (EApp (EVar "$core.display") (EApp (EVar "ppPredArgsShared") (EVar "shown")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "fixed")) (EApp (EApp (EVar "allList") (ELam ((PVar "p")) (EApp (EVar "isUnboundTvar") (EApp (EVar "snd") (EVar "p"))))) (EVar "open"))) (EBlock (DoLet false false (PVar "has") (EApp (EApp (EVar "join") (ELit (LString " and "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "ppMonosShared") (EListLit (EApp (EVar "snd") (EVar "p")))))) (ELit (LString "` in its "))) (EApp (EVar "$core.display") (EApp (EVar "ordinalWord") (EApp (EVar "fst") (EVar "p"))))) (ELit (LString " position"))))) (EVar "fixed")))) (DoLet false false (PVar "free") (EApp (EApp (EVar "join") (ELit (LString " and "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EVar "ordinalWord") (EApp (EVar "fst") (EVar "p"))))) (EVar "open")))) (DoLet false false (PVar "noun") (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "open")) (ELit (LInt 1))) (ELit (LString "position")) (ELit (LString "positions")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "; no impl of `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` has "))) (EApp (EVar "$core.display") (EVar "has"))) (ELit (LString ", so no type for the "))) (EApp (EVar "$core.display") (EVar "free"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "noun"))) (ELit (LString " can satisfy it"))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "; no impl of `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` has that shape, so no type for `_` can satisfy it")))))))
