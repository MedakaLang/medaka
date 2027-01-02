# META
source_lines=1426
stages=DESUGAR,MARK
# SOURCE
-- tc_solve_check: the check of the goals a boundary holds, and the write side of a binder's
-- dictionary parameters.  The check answers each call's goal from an instance or a given, walks
-- the instance's `requires` and superclass goals, and reports what has no instance.  The write
-- side registers what the sites read back: a binder's predicate slots, the constraint tables and
-- the promotion of inferred constraints to the binding's scheme.  The residual walk is
-- `tc_residual`'s, numeric defaulting `tc_num_default`'s, the verdict on an undetermined goal
-- `tc_undetermined`'s, a written context `tc_written_context`'s.
--
-- Spec: DICT section 4 `gen` (the point of evidence abstraction; the inferred P' becomes the
-- scheme's context), section 4.1 G1 (its local reading: one dictionary parameter per predicate,
-- arity and order keyed by binder identity), section 4.2 (discharge, OD2), section 5 (the element
-- dictionary of a return- or argument-position method), section 8 I1 (evidence abstraction keyed
-- by binding identity); HM-CORE section 6 (owed, #2555).
--
-- Placement: declarations are placed by R1-R6 of the Phase 4 module table,
-- compiler/ARCHITECTURE-PLAYBOOK.md section 6.
-- Closure rule: this module may not import `types.typecheck`, nor any of `tc_shadow`, `tc_grants`,
-- `tc_effects`, `tc_occurrence`, `tc_mark`, `tc_groups`, `tc_pat`, `tc_infer_records`, `tc_infer`,
-- `tc_elab`, `tc_global`, `tc_stamp`, `tc_module`.

import types.tc_solve.{
  builtinClassPresent, givenReachable, goalDefersOpenWorld, goalWindowOf,
  methodReturnAmbiguousWithoutGiven, methodReturnResolutionValid,
  methodReturnWanted, noteMethodReturnTrace, noteWalkGoalJudged,
  pushLocalDictApp, reqToObligation, solveExactReturnOnce, uOblArgs,
  walkGoalJudged
}
import types.tc_diag_text.{
  helpText, unqualified, ambiguousImplMsg, constraintElsewhereHelp,
  elselessIfHelp, appendsNumber, interpolateHelp
}
import types.tc_goals.{
  MethodInstantiationSubst(..), Provenance(..), OblProjection(..),
  UObligation(..), MethodReturnRequest, MethodReturnResolution, Predicate(..)
}
import types.tc_types.{
  addFunConstraintDeclared, LocalAbs(..), SiteCtx(..), GraphCtx, ModuleCtx,
  siteFor
}
import types.tc_diag.{
  unimportedImplHint, pushTypeErrorOncePerExpr, recordOncePerHelp,
  recordOncePerSite, typesHere, ifaceLabelHere, pushAmbiguityAt,
  pushNoImplError, pushNoImplErrorHelp
}
import types.tc_slots.{
  PredicateSlotArgs(..), CDeclaredPrefix(..), CSlot(..), PredicateSlot(..),
  GivenProvenance(..)
}
import types.tc_class_env.{ceMethodTyAt}
import types.tc_trace.{
  NumericPredicateTraceStage(..), MethodReturnTraceStage(..)
}
import types.tc_solve_entail.{
  determinedGoalInstance, goalCandidates, goalRows, noteNumericPredicateTrace,
  reqWalkEnter, reqWalkGoals, reqWalkStart, findMatchingImplReqsU,
  selectableHead, goalsClosed, goalIsProjection, heldRowReqs, headScopeAt,
  reportHeadQualifiers, reportHeadRowsDiffer, reportHeadDiffers, rowsCouldAgree,
  settleGoalQualifiers, implMatchesU, univConcreteBucket, univHeadless
}
import types.tc_decl_envs.{
  SigVars, BuiltinClass(..), ClassEnv, ImplRow(..), ImplUniverse,
  MethodEntry(..), MethodTy(..)
}
import types.tc_method_env.{methodSlotKey}
import types.tc_boundary_goals.{
  GoalBoundary(..), GoalWindow, NumBoundaryDisposition(..), AnnotatedGoal(..),
  HeldWrittenGoal(..), ArmedGuard(..), NumGuard(..), DeclaringBinder(..),
  WrittenContext(..), NumBoundary(..), UnusedGoal(..)
}
import types.tc_decls_types.{fromAstTypeE}
import types.tc_state.{currentScopeStore, renderEvidenceBinder, wWindow}
import types.tc_goal_preds.{PredAt(..), goalPredsOver}
import types.tc_mono.{
  headTyconNameMono, idSetInsertAll, locSpanKey, allConcreteHeads, cohApply,
  dedupI, headTyconMono, matchTyMono, monoTyvarIds, monoUnboundIds,
  monoVarCells, monoVectorClosed, oncePerVars, schemeIds, schemeMono,
  sigCellsOf, spineHeadMono, substMono, tconBuiltin, tyvarId, sigTvarIds,
  oblArgKey, unrigidSig, isUnboundTvar
}
import types.tc_residual.{
  predsLeftOver, reqWalkReported, superGoalsEntered, reqObligationsFor,
  directInferredPreds, residualInferredPreds, ResidualPred(..)
}
import types.tc_bodies.{ConstraintReg, ScopedImplMethod}
import types.tc_impl_env.{ieRowTys}
import types.tc_env.{builtinIfaceRef, oblIfaceKey, sameIfaceDecl}
import types.tc_undetermined.{
  goalIsAmbiguous, reportRefusedGoal, undeterminedGoalExempt,
  reportUndeterminedGoal, reportUndeterminedNoImpl, verdictReach
}
import types.tc_held.{JoinContext(..)}
import types.tc_slot_tables.{
  FunSlotTable, funSlotRowsNamed, funSlotTableAfterModule,
  predicateSlotIndexInsert, predicateSlotIndexOf, predicateSlotIndexOwn,
  predicateSlotIndexOwnRows, predicateSlotRowWithoutArgs, predicateSlotSeed,
  PredicateSlotSeed(..)
}
import types.tc_decls.{ImplHeadVars(..), methodDictArityOf}
import types.tc_bindings.{ScopedScheme}
import types.tc_vars.{isPoisoned, poisonVars}
import types.tc_walks.{
  HeadScope(..), HeadUse(..), GoalReach(..), ReqWalk, ReqStep(..),
  SuperGoalEntry(..)
}
import types.tc_solve_givens.{
  annotatedTypesAt, contextVectorsAt, knownPredicateSlot, givenAtOtherIndex,
  goalGivenAt, predicateSlotKnownArgs, predicateSlotKnownSupers,
  registerSlotPredGivens
}
import support.diag_codes.{DiagCode(..)}
import types.publish.{Behind(..), Clash(..), TcDiag(..), frozenClash}
import types.solver_contract.{
  SolverOutcome(..), SolverFailure(..), ClassPredicate(..)
}
import frontend.ast.{
  methodLevelConstraints, Loc(..), Require(..), implMethodName, orElseLoc
}
import types.evidence.{
  SolverEvidence(..), PrerequisiteEvidence(..), ScopeId(..)
}
import types.repr.{
  Tyvar(..), IfaceRef(..), Mono(..), Scheme(..), normalize, ppMonosShared
}
import support.ordmap.{omDelete, omEmpty, omHasKey, omInsert, omLookup, OrdMap}
import support.util.{
  allList, anyList, dedupBy, filterList, isEmptyL, isNonEmptyL, lenKey, listLen
}
import list.{findMap, lookup, reverse}
import string.{join}
import types.registry.{regKeyOfTab, regKeyRender}
import types.scopes as Scopes
import map as IdMap

predicateSlotView : PredicateSlot -> (CSlot, List Mono)
predicateSlotView s = match s.psBoundIds
  [] =>
    (CSlot { csIface = s.psIface, csId = 0 }, predicateSlotKnownArgs s.psArgs)
  id :: _ => (
    CSlot {
      csIface = s.psIface,
      csId = id,
    },
    predicateSlotKnownArgs s.psArgs,
  )

-- Whether this drive traces numeric predicates; reads the sink in place.
numericPredicateTraceOn : GraphCtx -> Unit -> Bool
numericPredicateTraceOn gctx _ = match gctx.trace
  Some sink => sink.tsNumericPredicateEnabled
  None => False

-- After a candidate local generalized: the predicates its scheme quantifies become
-- its dictionary parameters, registered as givens of its own scope so the sites in
-- its body read them; occurrences inferred before generalization (recursive uses)
-- are applied to those same parameters.  [slotsOver] gives the parameters an
-- abstraction over some variables takes (`localAbsSlots`).
export
registerLocalAbs : ModuleCtx ->
  String ->
  ScopeId ->
  Scheme ->
  (List Int -> List PredicateSlot) ->
  Unit
registerLocalAbs mctx name lscope sch slotsOver =
  let boundIds = schemeIds sch
  let slots = if isEmptyL boundIds then [] else slotsOver boundIds
  let st = mctx.mcGraph.graphRun.localAbs
  let recOccs = optionOr [] (omLookup name st.lasRecOccs.value)
  st.lasRecOccs := omDelete name st.lasRecOccs.value
  match slots
    [] => st.lasBinders := omInsert name None st.lasBinders.value
    _ =>
      registerSlotPredGivens mctx.mcGraph lscope 0 slots
      let la = LocalAbs {
        laScope = lscope,
        laSlots = slots,
        laParams = localAbsParams mctx.mcGraph lscope 0 slots,
      }
      st.lasBinders := omInsert name (Some la) st.lasBinders.value
      let bindersOwn = MethodInstantiationSubst {
        misTypeSubst = [],
        misEffectSubst = [],
        misAuthSubst = [],
      }
      each
        ((ev, scope, at) =>
          pushLocalDictApp mctx name ev la bindersOwn scope at (schemeMono sch))
        recOccs

-- One dictionary parameter per predicate over [boundIds] that the goals recorded since
-- the two marks leave unsolved.
export
localAbsSlots : ModuleCtx -> Int -> Int -> List Int -> List PredicateSlot
localAbsSlots mctx oblN0 callN0 boundIds =
  inferredPredicateSlots (predsLeftOver mctx boundIds oblN0 callN0)

localAbsParams : GraphCtx -> ScopeId -> Int -> List PredicateSlot -> List String
localAbsParams gctx lscope i0 xs0 = go i0 xs0
  where
    go _ [] = []
    go i (_ :: rest) =
      renderEvidenceBinder gctx (Scopes.binderAt lscope i) :: go (i + 1) rest

-- The whole-table writer for a `funPredicateSlotsRef` that is not seeded from the
-- cross-module table: it keeps the first-wins index `funPredicateSlotsIdxRef` in step
-- with the list, so every lookup answers what a first-match scan of the list would.
export
setFunPredicateSlots : ModuleCtx -> List (String, List PredicateSlot) -> Unit
setFunPredicateSlots mctx table =
  mctx.mcCells.funPredicateSlotsRef := table
  mctx.mcCells.funPredicateSlotsIdxRef := predicateSlotIndexOf table

-- A module's seed: its own rows [own] in front of the rows of the cross-module table
-- [base] whose names [masked] lacks, with the index layered the same way, so the seed
-- indexes the module's own rows and not the table.
export
setModulePredicateSlots : ModuleCtx ->
  List (String, List PredicateSlot) ->
  OrdMap Unit ->
  FunSlotTable ->
  Unit
setModulePredicateSlots mctx own masked base =
  let seed = predicateSlotSeed own masked base
  mctx.mcCells.funPredicateSlotsRef := seed.pssRows
  mctx.mcCells.funPredicateSlotsIdxRef := seed.pssIndex

-- [base] after the module [mctx] holds was checked over it: the module's rows, then the
-- rows of [base] named in [declared] as they were, stripped of their vectors.  Only the
-- module's own rows carry vectors: every row the list took from [base] is stripped
-- already.
export
funSlotTableAfterPass : ModuleCtx -> OrdMap Unit -> FunSlotTable -> FunSlotTable
funSlotTableAfterPass mctx declared base =
  let idx = mctx.mcCells.funPredicateSlotsIdxRef.value
  let rows =
    stripFront
      (predicateSlotIndexOwnRows idx)
      mctx.mcCells.funPredicateSlotsRef.value
  let restored = funSlotRowsNamed declared base
  funSlotTableAfterModule
    (if isEmptyL restored then rows else rows ++ restored)
    (predicateSlotIndexOwn idx)
    base

-- [rows] with the vectors of its first [n] rows dropped, the rest shared as they are.
stripFront : Int ->
  List (String, List PredicateSlot) ->
  List (String, List PredicateSlot)
stripFront _ [] = []
stripFront n (e :: rest)
  | n > 0 = predicateSlotRowWithoutArgs e :: stripFront (n - 1) rest
  | otherwise = e :: rest

-- One dict slot per distinct predicate (`cslotVecKey`), in order.  A superinterface of a
-- declared predicate takes no slot of its own: the dictionary a slot receives carries
-- its supers, and a superclass method is answered by projecting that dictionary (the
-- `ProjectedGiven` givens `registerSlotPredGivens` registers beside each slot).
--
-- It runs where a binding's slot list is made (`declaredPredicateSlots`,
-- `inferredPredicateSlots`) and nowhere after.  The definition's dictionary parameters
-- (`dictArityOf`), its givens' binder positions and every call read the list as it was
-- made.  Two predicates kept apart there can become one type later, when inference
-- solves a row or an authority they mention; the binding then keeps two slots for it,
-- and a second dedup on one side only would leave the sides counting differently.
dedupPredicateSlots : List PredicateSlot -> List PredicateSlot
dedupPredicateSlots slots =
  dedupBy (s => cslotVecKey (predicateSlotView s)) slots

predicateSlotFromExpanded : OrdMap PredicateSlot ->
  (CSlot, List Mono) ->
  PredicateSlot
predicateSlotFromExpanded idx pair = match omLookup (cslotVecKey pair) idx
  Some s => s
  None =>
    let (slot, args) = pair
    PredicateSlot {
      psIface = slot.csIface,
      psArgs = PSArgsKnown args,
      psBoundIds = dedupI (slot.csId :: flatMap monoTyvarIds args),
    }

-- One pair per predicate (`cslotVecKey`): the slot and its whole argument vector, so
-- `(Ix a Char, Ix a Bool) => …` is two predicates over one lead variable, while
-- `(Shw a, Shw a)` is one written twice.
dedupSlotVecs : List (CSlot, List Mono) -> List (CSlot, List Mono)
dedupSlotVecs xs = dedupBy cslotVecKey xs

-- The key of a slot: its interface's declaration (`oblIfaceKey`, its module and name) and
-- its variable.  Two interfaces of one spelling in `(A.Sh a, B.Sh a) => …` are two
-- predicates and get two slots, and each occurrence of a method reads the slot of the
-- interface its own name resolved to.  An interface of unknown origin is keyed by its name.
--
-- No slots are deduplicated by it alone, since it would merge two that differ only in their
-- vectors (`cslotVecKey`).
cslotKey : CSlot -> String
cslotKey s =
  lenKey (regKeyRender (regKeyOfTab (oblIfaceKey s.csIface)))
    ++ intToString s.csId

-- The identity of a dictionary slot: `cslotKey` with the predicate's argument vector, each
-- position rendered as `vecOblKey` renders it (`oblArgKey`).  `(Ix a b c, Ix a c b)` are two
-- slots over one lead variable.  `|` cannot appear in `cslotKey` (a `lenKey` netstring and
-- decimal digits), so two slots never share a key.  A caller without vectors gives an empty
-- one, and its slots are then keyed as by `cslotKey`.
cslotVecKey : (CSlot, List Mono) -> String
cslotVecKey (s, vec) = "\{cslotKey s}|\{join "," (map oblArgKey vec)}"

-- does some impl in the bucket have a RECEIVER (first head type) matching the single
-- dispatch mono [dm]?  (the call-obligation path carries only the receiver mono.)
bucketRecvMatch : List ImplRow -> Mono -> Bool
bucketRecvMatch [] _ = False
bucketRecvMatch ((ImplRow _ _ _ tys _ _ _) :: rest) dm = match tys
  recv :: _ => match matchTyMono recv dm
    Some _ => True
    None => bucketRecvMatch rest dm
  [] => bucketRecvMatch rest dm

-- Checks each obligation of a channel, whose types inference has settled by now: a goal with
-- concrete heads and no instance is an error, and one whose head is still a variable belongs
-- to a caller further out.
--
-- [deferNonGround] is the one difference between the two channels.  On the call channel
-- (`False`) a goal that is not ground gets the verdict on undetermined goals
-- (`checkUndeterminedObligations`).  On the impl channel (`True`) it is deferred.  Its
-- ambiguous goals are caught by `registerAmbiguousConstraintsOwnedBy`, which records them as
-- calls; the others are occurrences of a method at a receiver no group's close saw, which
-- are in nearly every program and are no ambiguity.  Exempting those by adding their
-- variables to `deferrableVarIds` would be unsound, because the call channel's exemption
-- reads that table and would then defer the ambiguous ones too.
--
-- No obligation is skipped as a repeat of another's interface and head constructors: a
-- tuple's head is the same whatever its elements, so `Debug (1, 2)` would hide the missing
-- impl of `Debug (Color, 3)`.  Reports are folded instead (`pushTypeErrorOnceAt`,
-- DICT-SEMANTICS §4.2 OD5).
export
checkCallObligationsU : ModuleCtx ->
  Bool ->
  ImplUniverse ->
  List UObligation ->
  Unit
checkCallObligationsU mctx deferNonGround univ xs0 = go xs0
  where
    go [] = ()
    go (o :: rest) =
      let iface = o.pred.iface
      -- An impl-channel obligation has no `pred.args`: its vector is projected here
      -- (`OblProjection`).
      let occs = uOblArgs mctx.mcGraph o
      let loc = o.loc
      match o.oblProj
        -- The ambiguity rule reads the present positions before the omitted
        -- variables can complete the goal.
        OpExactReturn request =>
          if methodReturnAmbiguousWithoutGiven mctx request then
            pushAmbiguityAt
              mctx
              None
              loc
              (ambiguousImplMsg request.mrrIface.irName)
          else match methodReturnWanted mctx request
            Some _ =>
              consumeExactReturnOutcome
                mctx
                univ
                request
                (solveExactReturnOnce (siteFor mctx) request)
            None =>
              checkOneCallObligation
                mctx
                deferNonGround
                univ
                (PredAt iface occs loc)
                o.uoScope
          noteMethodReturnTrace mctx MRTChecked request None []
        _ =>
          checkOneCallObligation
            mctx
            deferNonGround
            univ
            (PredAt iface occs loc)
            o.uoScope
      noteNumericObligationChecked mctx.mcGraph o occs
      go rest

consumeExactReturnOutcome : ModuleCtx ->
  ImplUniverse ->
  MethodReturnRequest ->
  MethodReturnResolution ->
  Unit
consumeExactReturnOutcome mctx univ request resolution =
  if not (methodReturnResolutionValid mctx request resolution) then
    panic "ordinary return solver outcome failed validation"
  else match resolution.mrrOutcome
    Solved (GivenEvidence _ | SuperclassEvidence _ _) => ()
    Solved (InstanceEvidence _ _ prerequisites _) =>
      reportSelectedHeadRows
        (siteFor mctx)
        request.mrrLoc
        resolution.mrrWanted.predicate
        resolution.mrrSelectedRow
      checkSelectedReqs
        (siteFor mctx)
        univ
        PredAt {
          iface = resolution.mrrWanted.predicate.predicateInterface,
          args = resolution.mrrWanted.predicate.predicateArguments,
          loc = request.mrrLoc,
        }
        request.mrrScope
        (map prerequisiteObligation prerequisites)
    Deferred _ _ => ()
    Insoluble wanted MissingInstance =>
      let iface = wanted.predicate.predicateInterface
      let args = map normalize wanted.predicate.predicateArguments
      let goal = PredAt iface args request.mrrLoc
      if goalIsAmbiguous mctx goal request.mrrScope then
        reportRefusedGoal mctx goal request.mrrScope
      else match statedElsewhere mctx request.mrrScope [(iface, args)]
        Some help => pushNoImplErrorHelp mctx iface request.mrrLoc args help
        None => pushNoImplError mctx iface request.mrrLoc args
    Insoluble _ (AmbiguousInstances _) =>
      panic "ordinary return solver produced an unrendered ambiguity"
    Insoluble _ (ResolutionCycle _) =>
      panic "ordinary return solver produced an unrendered cycle"

-- A return-position goal's instance is selected by the solver, outside the
-- `requires` walk that holds every other selected head to the goal's rows and
-- qualifiers, so its head is held here (EFFECTS-SEMANTICS §6.9).
reportSelectedHeadRows : SiteCtx ->
  Option Loc ->
  ClassPredicate ->
  Option ImplRow ->
  Unit
reportSelectedHeadRows _sx _ _ None = ()
reportSelectedHeadRows sx loc wanted (Some row) =
  holdRowHead
    sx
    loc
    wanted.predicateInterface
    (map normalize wanted.predicateArguments)
    row

-- The head of [row], the instance selected for the goal [iface args], held to
-- the goal's rows and qualifiers.
holdRowHead : SiteCtx -> Option Loc -> IfaceRef -> List Mono -> ImplRow -> Unit
holdRowHead sx loc iface args row =
  match headScopeAt sx.sxModule (ieRowTys row) args
    HeadRowsDiffer =>
      reportHeadRowsDiffer { sx | sxSite = loc } iface (ieRowTys row) args
    HeadHolds subst =>
      reportHeadQualifiers { sx | sxSite = loc } iface (ieRowTys row) subst args
    HeadShapeDiffers => ()

-- The goals a scope recorded, read from the two obligation channels since the
-- marks taken when it opened, settle their qualifiers against the evidence
-- selected for them (`settleGoalQualifiers`), each at its own site and scope.
export
settleScopeQualifiers : ModuleCtx -> Int -> Int -> Unit
settleScopeQualifiers mctx implMark oblMark =
  each
    (settleObligationQualifiers mctx)
    (wWindow mctx.mcCells.implObls implMark)
  each (settleObligationQualifiers mctx) (wWindow mctx.mcCells.obls oblMark)

settleObligationQualifiers : ModuleCtx -> UObligation -> Unit
settleObligationQualifiers mctx o =
  settleGoalQualifiers
    { siteFor mctx | sxSite = o.loc }
    o.uoScope
    o.pred.iface
    (map normalize (uOblArgs mctx.mcGraph o))

-- What the instance selected for a return-position goal leaves to judge: its
-- own context [reqs], and the context of each instance its supers select, whose
-- dictionaries the goal's carries (`checkSuperGoalReqs`).  The walk is the one
-- `checkNestedReqs` makes of a goal reached by any other route.
checkSelectedReqs : SiteCtx ->
  ImplUniverse ->
  PredAt ->
  ScopeId ->
  List (IfaceRef, List Mono) ->
  Unit
checkSelectedReqs sx univ (goal@(PredAt iface args loc)) scope reqs =
  let start = reqWalkStart sx.sxModule.mcGraph
  match reqWalkReported sx.sxModule loc (reqWalkEnter start iface args)
    Some entered =>
      checkReqObligations (ReqSite sx univ entered scope) loc reqs
      checkSuperGoalReqs (ReqSite sx univ start scope) goal
    None => ()

prerequisiteObligation : PrerequisiteEvidence -> (IfaceRef, List Mono)
prerequisiteObligation prerequisite = (
  prerequisite.prerequisiteInterface,
  prerequisite.prerequisiteArguments,
)

noteNumericObligationChecked : GraphCtx -> UObligation -> List Mono -> Unit
noteNumericObligationChecked gctx o occs =
  if not (numericPredicateTraceOn gctx ()) then
    ()
  else match (o.prov, o.oblProj)
    (_, OpNumLit _) =>
      noteNumericPredicateTrace
        gctx
        NPTChecked
        ClassPredicate {
          predicateInterface = o.pred.iface,
          predicateArguments = o.pred.args,
        }
        o.uoScope
        o.loc
        None
        None
        []
    (POperator, _) =>
      let predicate = ClassPredicate {
        predicateInterface = o.pred.iface,
        predicateArguments = occs,
      }
      if sameIfaceDecl
        predicate.predicateInterface
        (builtinIfaceRef gctx BNum) then
        noteNumericPredicateTrace
          gctx
          NPTChecked
          predicate
          o.uoScope
          o.loc
          None
          None
          []
    _ => ()

-- Checks one goal, given with its whole argument vector.
checkOneCallObligation : ModuleCtx ->
  Bool ->
  ImplUniverse ->
  PredAt ->
  ScopeId ->
  Unit
checkOneCallObligation mctx deferNonGround univ (PredAt iface occs loc) scope =
  let args = map normalize occs
  if isEmptyL args then
    ()
  else if iface.irName == "Num" && anyList numUnimplementableHead args then
    -- The tests for `Num` in this checker and in `undeterminedGoalExempt` compare the
    -- spelling.  They choose a diagnostic and the defaulting policy, and no program can
    -- declare an interface of that name (it is the prelude's).
    pushNoImplError mctx iface loc args
  else if iface.irName == "Num"
    && not (builtinClassPresent mctx.mcGraph BNum) then
    -- A program without the prelude has no `Num`, so a literal's `Num Int` owes nothing.
    ()
  else if goalGivenAt mctx.mcGraph iface args scope then
    -- A given precedes instance selection (DICT-SEMANTICS §3), whatever the goal's shape
    -- and the instances in scope, and only a given is evidence at a row that the binder's
    -- caller chooses.
    ()
  else
    checkUngivenCall mctx deferNonGround univ (PredAt iface args loc) scope

-- [checkOneCallObligation] for a goal no given answers.
checkUngivenCall : ModuleCtx ->
  Bool ->
  ImplUniverse ->
  PredAt ->
  ScopeId ->
  Unit
checkUngivenCall mctx deferNonGround univ (goal@(PredAt iface args _)) scope =
  if not (allConcreteHeads args) then
    -- The one difference between the channels (`checkCallObligationsU`).  A goal of the impl
    -- channel is deferred; the check of a signed body verifies that its predicate is declared.
    if not deferNonGround then checkUndeterminedObligations mctx goal scope
    holdReducedGoal
      (ReqSite (siteFor mctx) univ (reqWalkStart mctx.mcGraph) scope)
      goal
  else match oblCallVerdict univ iface args
    -- A goal cut to its first argument is not decided here.  `recordCallObligations` records
    -- one goal for each dictionary slot, so a call to
    -- `useIx : (Ix a Char, Ix a Bool) => a -> Int` records `Ix Int`, which both `impl Ix Int
    -- Char` and `impl Ix Int Bool` match.  The whole predicates are recorded beside it
    -- (`declaredSchemeOblsFor`) and decided on this channel.
    -- `test/dict_fixtures/s-nary-truncated-goal-not-ambiguous` and
    -- `s-nary-truncated-goal-joint-rejects` hold both directions.
    None => ()
    -- Recurse into a matched CONDITIONAL instance's `requires` (`impl Display (a, b)
    -- requires Display a, Display b`) so an unsatisfied element constraint surfaces
    -- (`main = (Red, 5)` → `No impl of Display for Color`) instead of the head-only
    -- match silently accepting (→ null element dict → SIGSEGV at runtime).
    Some True =>
      checkNestedReqs
        (ReqSite (siteFor mctx) univ (reqWalkStart mctx.mcGraph) scope)
        goal
    Some False => checkOneCallObligationNoImpl mctx goal scope

-- [checkUngivenCall] for a goal that no impl matches and that is not cut to its first
-- argument.
checkOneCallObligationNoImpl : ModuleCtx -> PredAt -> ScopeId -> Unit
checkOneCallObligationNoImpl mctx (goal@(PredAt iface args loc)) scope =
  -- Every argument has a head, which `Wrap a` has too, so the goal can still be open.  An
  -- open one is not refused against the impls loaded here, for the reason
  -- `residualRefutableNow` gives, when `goalDefersOpenWorld` finds a binder that will
  -- judge it.
  if goalDefersOpenWorld mctx scope iface args then
    ()
  else if any (isPoisoned mctx) (flatMap monoUnboundIds args) then
    -- A variable of the goal is one an earlier diagnostic explained.
    ()
  else if goalIsAmbiguous mctx goal scope then
    reportRefusedGoal mctx goal scope
  else
    -- A `Num` goal of a literal is reported as the literal's type mismatch
    -- (`numlitReframeLoc`), any other goal as a missing impl.
    match statedElsewhere mctx scope [(iface, args)]
      Some help if not (iface.irName == "Num" && numlitReframeLoc mctx loc) =>
        pushNoImplErrorHelp mctx iface loc args help
      _ => reportNumOrNoImpl mctx goal

-- The help for a goal with no instance, when a constraint in scope has the types of one
-- of [goals], the goal and those it was posed for, at another row or authority
-- (DICT-SEMANTICS §3, the assumption rule): the constraint is what the program wrote for it.
statedElsewhere : ModuleCtx ->
  ScopeId ->
  List (IfaceRef, List Mono) ->
  Option String
statedElsewhere mctx scope goals =
  findMap
    ((iface, args) =>
      map
        (stated =>
          constraintElsewhereHelp (ifaceLabelHere mctx iface) stated args)
        (givenAtOtherIndex mctx.mcGraph iface args scope))
    goals

-- The verdict on a goal with concrete heads: `None` where the goal is a longer predicate
-- cut to its first argument, else whether some impl matches it.
--
-- Only a goal of one argument can be such a cut (`recordCallObligations`), and it is one
-- when an impl of its interface that it could reach has a longer head.  That is asked of
-- both buckets, the receiver's and the headless one, before any match is.  One pair of
-- lookups answers both questions, because each lookup is a walk of the whole registry and
-- this runs once for every call.
oblCallVerdict : ImplUniverse -> IfaceRef -> List Mono -> Option Bool
oblCallVerdict univ iface [a0] =
  let cb = univConcreteBucket univ iface (headTyconMono a0)
  if bucketAnyLonger cb 1 then
    None
  else
    let hb = univHeadless univ iface
    if bucketAnyLonger hb 1 then
      None
    else
      Some (bucketRecvMatch cb a0 || bucketRecvMatch hb a0)
oblCallVerdict univ iface args = Some (implMatchesU univ iface args)

bucketAnyLonger : List ImplRow -> Int -> Bool
bucketAnyLonger rows n = anyList (row => listLen (ieRowTys row) > n) rows

-- The verdict on a call-channel goal still open when the module's obligations are
-- checked: the same candidates and the same verdict a boundary gives
-- (`rejectUndeterminedVectors`), for every arity, the module's declared signature
-- variables held rigid.  A goal that the boundary judged reaches the same verdict
-- here, and the diagnostic folds on its span; a goal no boundary's window held
-- gets it here.  No impl of the interface that unifies with the goal is
-- `T-NO-IMPL`; one is the instance; two or more with no stable minimum is
-- `T-AMBIGUOUS-INSTANCE`.  That verdict depends on the goal alone, not on whether
-- the callee's body reads the dictionary.
checkUndeterminedObligations : ModuleCtx -> PredAt -> ScopeId -> Unit
checkUndeterminedObligations mctx (goal@(PredAt iface args _)) scope =
  let rigidIds = mctx.mcCells.declaredSigVarIds.value
  if not (undeterminedGoalExempt mctx iface args scope)
    && isEmptyL (sigCellsOf rigidIds (flatMap monoVarCells args)) then
    reportRefusedGoal mctx goal scope

-- The verdict on what a group's own calls owe ([goals], `groupCallGoals`) that the
-- calling member was not given.  Its type lacks a variable the callee's does not, so
-- no caller of it chooses that variable and the callee's scheme does not answer for
-- it.  A goal on a declared variable is the signature's (`checkWrittenContext`).
-- The member answers such a goal from the one instance that reaches it, and
-- that instance is held to the goal as one a call selects is.
export
rejectUnsuppliedCalls : ModuleCtx -> OrdMap Unit -> List UObligation -> Unit
rejectUnsuppliedCalls mctx declaredIds goals =
  let window = goalWindowOf mctx.mcGraph goals
  let boundary = GoalBoundary { gbRigidIds = declaredIds, gbWindow = window }
  each
    (o =>
      let args = map normalize (uOblArgs mctx.mcGraph o)
      if monoVectorClosed args
        || goalGivenAt mctx.mcGraph o.pred.iface args o.uoScope
        || anyList
          (i => omHasKey (intToString i) declaredIds)
          (flatMap monoUnboundIds args) then
        ()
      else
        let goal = PredAt o.pred.iface args o.loc
        reportUndeterminedGoal mctx boundary goal o.uoScope
        holdAnsweredGoal
          window
          (siteFor mctx)
          mctx.mcCells.residualUnivRef.value
          goal
          o.uoScope)
    goals

-- The hold on a goal a member answers itself, with no call that selected an
-- instance for it: the instance its verdict reached (`reportUndeterminedGoal`)
-- is held to the goal, head, context and supers.  Unification, which reached
-- it, compares neither rows nor authority.  The reach is read in the verdict's
-- own [window]: the goals beside this one can rule an instance out, and a goal
-- the verdict found determined must not be found ambiguous here and left.
holdAnsweredGoal : GoalWindow ->
  SiteCtx ->
  ImplUniverse ->
  PredAt ->
  ScopeId ->
  Unit
holdAnsweredGoal window sx univ goal scope =
  holdDeterminedGoal
    window
    AndSupers
    (ReqSite sx univ (reqWalkStart sx.sxModule.mcGraph) scope)
    goal

-- Where a goal of a `requires` walk stands: [walk] is the path that reached it, [univ]
-- the instances it may select and [scope] the scope its givens are read from.
data ReqSite = ReqSite {
  sx : SiteCtx,
  univ : ImplUniverse,
  walk : ReqWalk,
  scope : ScopeId,
}

-- After the impl head for (iface, args) matched, a CONDITIONAL instance's
-- `requires` constraints must ALSO be satisfied (`impl Display (a, b) requires
-- Display a, Display b`).  Recover the impl's typaram bindings from the head match
-- and check each substituted requirement recursively — so `main = (Red, 5)` (Red
-- has no Display) surfaces `No impl of Display for Color` at the deepest failing
-- leaf, exactly like the bare `main = Red`, instead of the head-only match silently
-- accepting the unsatisfiable element constraint (→ null element dict → SIGSEGV).
-- A satisfied requirement (`Display Int`, `Display String`) recurses into ITS own
-- (empty) requires and accepts, so `(5, "hi")` / `[1,2,3]` still build.
-- The recursion is bounded by the shared `requires` measure: [walk] is the path that
-- reached (iface, args), and a repeated or non-shrinking-past-fuel goal is reported at
-- [loc] (#1575, #2120).  The goal's dictionary also carries its supers', so each super
-- instance's `requires` is checked too (`superGoalsEntered`), unless a given in scope
-- answers the super goal.
checkNestedReqs : ReqSite -> PredAt -> Unit
checkNestedReqs (at@(ReqSite sx _ walk _)) (goal@(PredAt iface args loc)) =
  match reqWalkReported sx.sxModule loc (reqWalkEnter walk iface args)
    None => ()
    -- A goal this walk already checked is not checked again (`WalkMemo`): every
    -- diagnostic below it is pushed at the walk's one [loc], so a repeat can only
    -- repeat a push.
    Some next if walkGoalJudged sx.sxModule.mcGraph next iface args => ()
    Some next =>
      checkEnteredReqs { at | walk = next } goal
      checkSuperGoalReqs at goal
      noteWalkGoalJudged next iface args

-- The context of each instance the supers of (iface, args) select, on [walk],
-- the walk that reached the goal.  A given in scope answers a super goal before
-- any instance does.
checkSuperGoalReqs : ReqSite -> PredAt -> Unit
checkSuperGoalReqs (at@(ReqSite sx univ walk scope)) (PredAt iface args loc) =
  each
    (e =>
      if goalGivenAt sx.sxModule.mcGraph e.sgIface e.sgArgs scope then
        ()
      else if allConcreteHeads e.sgArgs then
        checkEnteredReqs
          { at | walk = e.sgWalk }
          (PredAt e.sgIface e.sgArgs loc)
      else
        -- An open super goal is held by the instance dispatch reaches for it,
        -- as an open prerequisite is (`checkReqOne`).  Its own supers are
        -- entries of this closure.
        holdOpenGoal
          ContextOnly
          ({ at | walk = e.sgWalk })
          (PredAt e.sgIface e.sgArgs loc))
    (superGoalsEntered sx.sxModule univ walk loc [] iface args)

-- `checkNestedReqs` below a goal [walk] has just entered.
checkEnteredReqs : ReqSite -> PredAt -> Unit
checkEnteredReqs (at@(ReqSite sx univ _ _)) (PredAt iface args loc) =
  -- #1155: `reqObligationsFor` asks the min⊑ selector WHICH impl matched, so this
  -- is the one goal-posing site that reaches `pickMostSpecificEntry` from OUTSIDE
  -- the five resolver drains — publish the obligation's own snapshotted span so
  -- the ambiguity reject lands on the use site; outside the drains no construct
  -- is live.
  let here = { sx | sxSite = loc }
  let reqs = reqObligationsFor JudgesHead here univ iface args
  checkReqObligations { at | sx = here } loc reqs

-- Check each substituted requirement with the SAME accept/reject logic as a
-- top-level obligation, recursing into a satisfied conditional impl's own reqs.
-- [walk] is the `requires` walk that posed them (`reqWalkEnter`).
checkReqObligations : ReqSite ->
  Option Loc ->
  List (IfaceRef, List Mono) ->
  Unit
checkReqObligations at loc xs0 = go xs0
  where
    go [] = ()
    go ((ifaceR, monoArgs) :: rest) =
      checkReqOne at (PredAt ifaceR monoArgs loc)
      go rest

-- One nested `requires` goal, judged as `checkOneCallObligation` judges a top-level one.
-- An arrow is a constructed head, so a ground `requires Ord k` at k = (Int -> Int) —
-- `Map { f => 1 }` selecting `FromEntries (Map k v) (k, v) requires Ord k` — is decided
-- here and rejected (P0-18), and a ground arrow goal some impl matches has that impl's
-- own `requires` walked by `checkNestedReqs`.
checkReqOne : ReqSite -> PredAt -> Unit
checkReqOne (at@(ReqSite sx _ _ scope)) (goal@(PredAt iface args _))
  | goalGivenAt sx.sxModule.mcGraph iface args scope = ()
  -- Whether an open prerequisite has an instance at all is judged at its
  -- boundary (`nestedRequireGoals`), where the impl-head and signature
  -- variables it may mention are known to be rigid.  An instance that
  -- already reduces it is held here.
  | not (allConcreteHeads args) = holdReducedGoal at goal
  | otherwise = checkUngivenReq at goal

-- An open goal an instance matches is reduced by that instance where its binder
-- closes (`goalResiduals`, `residualPredsOf`), and no use poses it again.  So
-- the instance is held to the goal's rows and qualifiers here, as a ground
-- goal's is (EFFECTS-SEMANTICS §6.9), and its context and its supers' are
-- walked.  A goal over type variables alone is its own residual: no instance
-- reduces it, a blanket one included.
holdReducedGoal : ReqSite -> PredAt -> Unit
holdReducedGoal at goal = holdOpenGoal AndSupers at goal

-- How far the walk of a held goal goes: on to its supers, or no further than
-- its instance's context.  A super goal is one entry of a closure that its
-- caller walks whole (`checkSuperGoalReqs`) and that has entered it already,
-- so its supers are not walked again below it.
data Below = AndSupers | ContextOnly

holdOpenGoal : Below -> ReqSite -> PredAt -> Unit
holdOpenGoal below (at@(ReqSite sx univ _ _)) (goal@(PredAt iface args _)) =
  let alone = goalWindowOf sx.sxModule.mcGraph []
  match selectableHead sx.sxModule args
    Some _ => match findMatchingImplReqsU ReadsHead sx univ iface args
      Some _ => match below
        AndSupers => checkNestedReqs at goal
        ContextOnly => checkEnteredReqs at goal
      -- The instance that unifies with it is held all the same.  A variable can
      -- be quantified by the scheme of another member of a recursive group,
      -- whose use here no binder's caller answers.
      None => holdDeterminedGoal alone below at goal
    None if allList isUnboundTvar args && goalsClosed sx.sxModule args => ()
    None => holdDeterminedGoal alone below at goal

-- A goal with a variable no binder has quantified selects nothing
-- (`selectableHead`), and the first instance that matches it would be an
-- answer by declaration order.  Its verdict reaches one instance all the same
-- when one alone unifies with it, or when those that do have a stable minimum
-- (`verdictReach`), and that is the instance its route is minted for
-- (`routeUndeterminedTop`): so that one is held, at the types the unification
-- gave the goal's variables.  The projection of a wider goal onto its first
-- positions is not held: the wider goal is judged in its own right.
holdDeterminedGoal : GoalWindow -> Below -> ReqSite -> PredAt -> Unit
holdDeterminedGoal window below (at@(ReqSite sx _ _ scope)) (goal@(PredAt iface args loc)) =
  let mctx = sx.sxModule
  let rigidIds = mctx.mcCells.declaredSigVarIds.value
  let rows = goalRows mctx iface args
  if goalIsProjection args rows then
    ()
  else match goalCandidates mctx rigidIds args rows
    [] => ()
    unifying =>
      -- A determination that committed the goal weighed it with its boundary's others,
      -- which are not all in [window]; the row it took is the goal's evidence.
      let reach = match determinedGoalInstance mctx iface args
        Some row => ReachOne row
        None =>
          let boundary =
            GoalBoundary { gbRigidIds = rigidIds, gbWindow = window }
          verdictReach mctx boundary goal scope unifying
      match reach
        ReachOne row =>
          holdReachedRow
            below
            at
            (PredAt iface (argsReaching mctx row unifying args) loc)
            row
        ReachNone | ReachMany => ()

-- The goals of a closing local binding over variables its [schemes] quantify that
-- nothing in the module answers (DICT-SEMANTICS §4.2 OD2): no instance has the goal's shape
-- at any types, or each that has it writes a row the goal cannot take.  A use of the
-- binding poses the goal in the context around the use.  Where that context is written,
-- by a signature or a method, or is that of a test, it takes no other predicate and no
-- other module's instance, so the goal is refused here, where it was posed.  An unsigned
-- top-level binding takes the goal into its own scheme, and the instance can be an
-- importer's; the goal is then refused only if nothing uses the local binding
-- (`refuseUnusedGoals`).
--
-- A given the goal can be instantiated to leaves it to the uses, and so does an annotation
-- around it that writes a predicate of its types: what the annotation states is asked of
-- its uses, and a row it writes otherwise is the written context's to report
-- (`checkWrittenContext`).  This runs before the scheme's variables are declared rigid,
-- since a use may still choose them.  A refused goal's variables are explained, and it
-- leaves the scheme's context with them.
export
refuseUnanswerable : ModuleCtx -> List Scheme -> List UObligation -> Unit
refuseUnanswerable mctx schemes goals =
  let structured = filterList (o => not (isOverVariables o)) goals
  if isNonEmptyL structured then
    let quantified = idSetInsertAll (flatMap schemeIds schemes) IdMap.empty
    each
      (o => match unanswerable mctx quantified o
        Some refuse =>
          if contextIsWritten mctx o.uoScope then
            refuse ()
          else
            mctx.mcCells.unusedLocalGoalsRef :=
              UnusedGoal {
                  ugQuantified = quantified,
                  ugGoal = o,
                  ugRefuse = refuse,
                }
                :: mctx.mcCells.unusedLocalGoalsRef.value
        None => ())
      structured
  where
    isOverVariables o =
      allList isUnboundTvar (map normalize (uOblArgs mctx.mcGraph o))

-- Whether the declaration that holds [scope] fixes what its body may ask of others.
contextIsWritten : ModuleCtx -> ScopeId -> Bool
contextIsWritten mctx scope =
  match Scopes.enclosingBinding (currentScopeStore mctx.mcGraph ()) scope
    Some name => omHasKey name mctx.mcCells.sigTyMapRef.value
    None => True

-- Refuses the goals `refuseUnanswerable` held, at the end of the top-level member their
-- bindings are in: one still held has no use, so the member's scheme does not carry it and
-- nothing discharges it.
export
refuseUnusedGoals : ModuleCtx -> Unit
refuseUnusedGoals mctx =
  let held = reverse mctx.mcCells.unusedLocalGoalsRef.value
  if isNonEmptyL held then
    mctx.mcCells.unusedLocalGoalsRef := []
    each
      (g =>
        if not (anyList (isPoisoned mctx) (goalIds g.ugGoal)) then
          g.ugRefuse ())
      held
  where
    goalIds o = flatMap monoUnboundIds (uOblArgs mctx.mcGraph o)

-- The refusal of the goal [o] when nothing in scope is one it could become.
unanswerable : ModuleCtx ->
  IdMap.Map Int Unit ->
  UObligation ->
  Option (Unit -> Unit)
unanswerable mctx quantified o =
  let iface = o.pred.iface
  let args = map normalize (uOblArgs mctx.mcGraph o)
  let ids = flatMap monoUnboundIds args
  let own = filterList (id => IdMap.has id quantified) ids
  if isNonEmptyL own
    && not (anyList (isPoisoned mctx) ids)
    && isEmptyL (contextVectorsAt mctx iface args o.uoScope)
    && isEmptyL (annotatedTypesAt mctx iface args o.uoScope)
    && not (givenReachable mctx omEmpty iface args o.uoScope) then
    let rows = goalRows mctx iface args
    if goalIsProjection args rows then
      None
    else match map fst (goalCandidates mctx omEmpty args rows)
      [] => Some (_ => reportUndeterminedNoImpl mctx (PredAt iface args o.loc))
      reached if anyList (rowsCouldAgree mctx args) reached => None
      first :: _ => Some (_ =>
        reportHeadRowsDiffer
          { siteFor mctx | sxSite = o.loc }
          iface
          (ieRowTys first)
          args
        poisonVars mctx own)
  else
    None

-- [args] at the types the unification that reached [row] gave their variables.
-- The unification held the declared variables rigid and answers with their
-- stand-ins, which are the variables again here.
argsReaching : ModuleCtx ->
  ImplRow ->
  List (ImplRow, List (Int, Mono)) ->
  List Mono ->
  List Mono
argsReaching mctx (ImplRow id _ _ _ _ _ _) unifying args =
  match filterList (cand => implRowId (fst cand) == id) unifying
    (_, subst) :: _ =>
      let scratch = Ref subst
      let cells = flatMap monoVarCells args
      let declared = sigCellsOf mctx.mcCells.declaredSigVarIds.value cells
      let reached = map (cohApply scratch >> unrigidSig declared) args
      let named = fold (nameHeadVar scratch) [] cells
      map (substMono mctx.mcGraph named [] []) reached
    [] => args

-- [named] with the variable [cell] reaches named by [cell], when no earlier
-- variable of the goal names it.  A variable the unification only renamed is
-- still the goal's own: a goal met again on another path of a walk is then the
-- goal already judged there, where a head freshened at each visit would make it
-- a new one each time.
nameHeadVar : Ref (List (Int, Mono)) ->
  List (Int, Mono) ->
  Ref Tyvar ->
  List (Int, Mono)
nameHeadVar scratch named cell = match cohApply scratch (TVar cell)
  TVar head if isNone (lookup (tyvarId head) named) =>
    (tyvarId head, TVar cell) :: named
  _ => named

implRowId : ImplRow -> Int
implRowId (ImplRow id _ _ _ _ _ _) = id

-- The walk of a goal whose instance its verdict reached: the head's rows and
-- qualifiers, the instance's context, and the supers', as `checkNestedReqs`
-- walks a goal that selects.
holdReachedRow : Below -> ReqSite -> PredAt -> ImplRow -> Unit
holdReachedRow AndSupers (at@(ReqSite sx _ walk _)) (goal@(PredAt iface args loc)) row =
  match reqWalkReported sx.sxModule loc (reqWalkEnter walk iface args)
    None => ()
    Some next if walkGoalJudged sx.sxModule.mcGraph next iface args => ()
    Some next =>
      holdRowContext { at | walk = next } goal row
      checkSuperGoalReqs at goal
      noteWalkGoalJudged next iface args
holdReachedRow ContextOnly at goal row = holdRowContext at goal row

-- The head of [row] at [args], and the instance's context below it, on a walk
-- that has entered the goal.  Unification compares neither rows nor
-- authority, so a head it reached that does not match [args] differs from
-- them in one of those.
holdRowContext : ReqSite -> PredAt -> ImplRow -> Unit
holdRowContext (at@(ReqSite sx _ _ _)) (PredAt iface args loc) (ImplRow _ _ _ tys reqs _ _) =
  let here = { sx | sxSite = loc }
  match heldRowReqs JudgesHead here iface tys reqs args
    Some (subst, held) =>
      checkReqObligations at loc (map (reqToObligation sx.sxModule subst) held)
    None => reportHeadDiffers here iface tys args

-- The goals a parametric impl's bodies leave undecided, which leave the
-- module's obligations with the bodies (`inferUserImplBodies`): each is judged
-- as a deferred goal of the module is, in its own scope, once the impl's head
-- and its methods' variables are declared.  A given of that scope answers it
-- first, an instance that reduces it is held, and a goal neither answers is
-- the impl's to require (`checkImplHeadPrerequisites`).
export
holdDeferredGoals : ModuleCtx -> ImplUniverse -> List UObligation -> Unit
holdDeferredGoals mctx univ obls =
  each
    (o =>
      checkOneCallObligation
        mctx
        True
        univ
        (PredAt o.pred.iface (uOblArgs mctx.mcGraph o) o.loc)
        o.uoScope)
    obls

-- [checkReqOne] for a goal no given answers.
checkUngivenReq : ReqSite -> PredAt -> Unit
checkUngivenReq (at@(ReqSite sx univ walk scope)) (goal@(PredAt iface args loc))
  | implMatchesU univ iface args = checkNestedReqs at goal
  -- #1939 / #1938 (OPEN WORLD): the nested-`requires` twin of
  -- `checkOneCallObligation`'s open-world defer, and it moves WITH it by the same
  -- argument this header already makes about the function-typed reject — the two
  -- checkers share their accept/reject logic, so a rule landing in one and not the
  -- other refutes or defers the same goal according to whether it arrived as a
  -- top-level obligation or as a conditional impl's `requires`.  `residualPredsOf`
  -- reduces through `requires` too, so a deferred sub-goal reaches the enclosing scheme
  -- by the route the top-level one takes and is adjudicated where it grounds.
  | goalDefersOpenWorld sx.sxModule scope iface args = ()
  -- A variable of the goal is one an earlier diagnostic explained.
  | any (isPoisoned sx.sxModule) (flatMap monoUnboundIds args) = ()
  | goalIsAmbiguous sx.sxModule goal scope =
    reportRefusedGoal sx.sxModule goal scope
  | otherwise =
    match statedElsewhere sx.sxModule scope ((iface, args) :: reqWalkGoals walk)
      Some help => pushNoImplErrorHelp sx.sxModule iface loc args help
      None => pushNoImplError sx.sxModule iface loc args

-- A mono no `Num` impl can ever match: an application whose spine head is still an
-- unbound tyvar (a literal forced into `m a` monad position).  An arrow is not one: it is
-- a constructed head that a declared `impl Num (Int -> Int)` matches.
numUnimplementableHead : Mono -> Bool
numUnimplementableHead m = match normalize m
  TApp a b => isUnboundTvar (spineHeadMono (TApp a b))
  _ => False

-- Chunk D (Num mis-framing reframe): at the final no-impl branch, a `Num`
-- obligation forced to a fully-ground concrete non-Num head (`args` already passed
-- allConcreteHeads + failed implMatches) is reframed to a structural type mismatch
-- WHEN it traces to a bare numeric LITERAL (`numlitReframeLoc`: recorded at this
-- loc, and NOT an arithmetic operand).  An operator-sourced `Num` failure
-- (`x + 1`, `1 + x`) keeps `No impl of Num for T` — the `+` is the real culprit.
reportNumOrNoImpl : ModuleCtx -> PredAt -> Unit
reportNumOrNoImpl mctx (PredAt iface args loc)
  | iface.irName == "Num" && numlitReframeLoc mctx loc =
    numlitMismatchPush mctx args loc
  | otherwise = pushNoImplError mctx iface loc args

-- The literals of one join share one cause, and the same text folds to one
-- report; a literal in no join is its own cause, reported at its own site.
numlitMismatchPush : ModuleCtx -> List Mono -> Option Loc -> Unit
numlitMismatchPush mctx args loc =
  let help = helpText (numlitMismatchHint mctx loc args)
  let msg = numlitMismatchMsg mctx loc args
  let report = TcDiag TTypeMismatch 1 (orElseLoc loc mctx.mcLoc) msg help None
  match numlitCtxKind mctx loc
    None => recordOncePerSite mctx (report (numlitClash args))
    Some JoinAppend => pushTypeErrorOncePerExpr mctx (report (numlitClash args))
    -- The parts clash with each other, and no binding is at fault.
    Some JoinIf | Some JoinList | Some JoinCons =>
      recordOncePerHelp mctx (report TcAlone)
    Some _ => recordOncePerHelp mctx (report (numlitClash args))

-- A literal is an `Int` where [args], the type its place gives it, is wanted.
numlitClash : List Mono -> Behind
numlitClash [wanted] =
  TcClash (frozenClash (Mismatched wanted (tconBuiltin "Int") None))
numlitClash _ = TcAlone

-- True iff [loc] is a literal-sourced Num obligation eligible for reframe: some
-- literal was recorded at [loc] and that loc was NOT operator-tainted.
numlitReframeLoc : ModuleCtx -> Option Loc -> Bool
numlitReframeLoc mctx (Some l) =
  let span = locSpanKey l
  IdMap.has span mctx.mcCells.numlitVarLocs.value
    && not (IdMap.has span mctx.mcCells.numlitOpLocs.value)
numlitReframeLoc _mctx None = False

-- site-specific reframe wording (if / list / cons) when the context is known, else
-- a bare literal-vs-type mismatch.  `Int` is the numeric default the literal takes.
numlitMismatchMsg : ModuleCtx -> Option Loc -> List Mono -> String
numlitMismatchMsg mctx loc args0 =
  let args = typesHere mctx (map unqualified args0)
  match numlitCtxKind mctx loc
    Some JoinIf =>
      "`if` branches have different types: Int vs \{ppMonosShared args}"
    Some JoinList =>
      "list elements have different types: Int vs \{ppMonosShared args}"
    Some JoinCons => "`::` head is Int but the list holds \{ppMonosShared args}"
    _ => "type mismatch: Int literal vs \{ppMonosShared args}"

-- Help for `numlitMismatchMsg`.  A literal is any numeric type its place gives
-- it, so one refused at a fixed-width integer lacks only the module that makes
-- the type a `Num`.  Else only the else-less `if` has a remedy the message itself
-- does not already state; the if/list/cons joins name both types, so a "make them
-- the same" hint would only repeat the fault.
numlitMismatchHint : ModuleCtx -> Option Loc -> List Mono -> String
numlitMismatchHint mctx loc args = match numlitCtxKind mctx loc
  Some JoinElselessIf => elselessIfHelp
  Some JoinAppend if any (appendsNumber (tconBuiltin "Int")) args =>
    interpolateHelp
  _ => optionOr "" (literalImportHint mctx args)

-- The import that makes the type a literal is wanted at a `Num`.
literalImportHint : ModuleCtx -> List Mono -> Option String
literalImportHint mctx [wanted] =
  andThen (headTyconNameMono wanted) (unimportedImplHint mctx "Num")
literalImportHint _ _ = None

numlitCtxKind : ModuleCtx -> Option Loc -> Option JoinContext
numlitCtxKind mctx (Some l) =
  IdMap.get (locSpanKey l) mctx.mcCells.numlitCtxTags.value
numlitCtxKind _mctx None = None

-- After body inference: the impl's requires are givens of every one of its method
-- bodies (DICT-SEMANTICS §3 W3-inst), each the body's `$dict_<method>_<slot>` parameter.
-- The method is read through the impl's own interface: a bare method name can be
-- declared by several interfaces this module sees.
export
registerImplRequires : ModuleCtx ->
  ClassEnv ->
  Int ->
  IfaceRef ->
  ImplHeadVars ->
  List Require ->
  List ScopedImplMethod ->
  Unit
registerImplRequires _ _ _ _ _ [] _ = ()
registerImplRequires mctx ce cur iface head reqs l0 = go l0
  where
    go [] = ()
    go (scoped :: rest) =
      let mname = implMethodName scoped.simMethod
      let methodArity = methodDictArityInClassEnv mctx ce cur iface mname
      registerReqSlots mctx scoped.simScope head methodArity reqs
      go rest

methodDictArityInClassEnv : ModuleCtx ->
  ClassEnv ->
  Int ->
  IfaceRef ->
  String ->
  Int
methodDictArityInClassEnv mctx ce cur iface method =
  match ceMethodTyAt iface method cur ce
    Some sig => listLen (methodLevelConstraints sig.mtType)
    None => methodDictArityOf mctx (methodSlotKey iface method)

-- One dict parameter per declared `requires` predicate, starting at [base]: each is given
-- in the body's scope with its supers, exactly as a signature's slots are.
registerReqSlots : ModuleCtx ->
  ScopeId ->
  ImplHeadVars ->
  Int ->
  List Require ->
  Unit
registerReqSlots mctx scope head base reqs =
  registerSlotPredGivens
    mctx.mcGraph
    scope
    base
    (map (requirePredicateSlot mctx head.vars head.tvMap) reqs)

-- A `requires` predicate is written in its impl head's scope, so a row variable
-- or an authority binder the head quantifies is that same variable here.
export
requirePredicateSlot : ModuleCtx ->
  SigVars ->
  List (String, Mono) ->
  Require ->
  PredicateSlot
requirePredicateSlot mctx headSig implTvMap (Require { requireHead = name, requireArgs = rargs, requireOrigin = origin }) =
  knownPredicateSlot
    IfaceRef { irName = name, irOrigin = origin }
    (map (fromAstTypeE mctx headSig implTvMap) rargs)

-- After body inference, register each member's constraint variables by their
-- *surviving* (normalized) tyvar id: as givens of the member's scope (for in-body RDict
-- routing) and per-fn in `funPredicateSlotsRef` (for call-site dict application).  Done per group so a callee's constraints are known before its
-- (later-group) callers infer.
export
registerConstraintRegs : ModuleCtx -> List ConstraintReg -> Unit
registerConstraintRegs mctx regs =
  each
    (reg =>
      registerMember mctx reg.crName reg.crScope reg.crIfaceMonos reg.crArgVecs)
    regs

-- THE per-entry write op for the fn-constraint table: `registerMember` and
-- `registerInferredFor` both write through it, from ONE `PredicateSlot` list, so a
-- slot's ids and its interface are slot-parallel by TYPE, not by a filter each writer
-- re-derives and keeps in step by hand.
--
-- A slot's `psArgs` is `PSArgsUnknown` for a writer that records no vector for it.
-- The vectors are legitimately a PREFIX of the slots (`declaredPredicateSlots` stops
-- when its vector list runs out), and truncating the slot list to the vectors would
-- change the dict ARITY, while inventing a vector would be wrong; so absence is
-- meaningful — an ids-only slot is a distinct state from a slot with empty args.
setFunConstraintEntry : ModuleCtx -> String -> List PredicateSlot -> Unit
setFunConstraintEntry mctx m slots =
  mctx.mcCells.funPredicateSlotsRef :=
    (m, slots) :: mctx.mcCells.funPredicateSlotsRef.value
  mctx.mcCells.funPredicateSlotsIdxRef :=
    predicateSlotIndexInsert m slots mctx.mcCells.funPredicateSlotsIdxRef.value
  -- The DECLARED-prefix sidecar (#1113), written in the SAME op as the ids it
  -- describes so the two can never be written apart.
  --
  -- [slots] is already one slot per predicate (`dedupPredicateSlots`), so its length is
  -- the declared prefix.
  addFunConstraintDeclared mctx.mcCells m (CDPLen (listLen slots))

-- register a member's constraints: its kept/abstract slots into `funPredicateSlotsRef`,
-- and as givens of its scope.
-- declaredPredicateSlots keeps a slot only when its mono is still an abstract TVar (a
-- body-forced-concrete constraint takes no dict slot); it emits each slot's interface and
-- ids in ONE traversal, so the two cannot be filtered differently.
registerMember : ModuleCtx ->
  String ->
  ScopeId ->
  List (IfaceRef, List Mono) ->
  List (List Mono) ->
  Unit
-- An UNCONSTRAINED member (empty constraint list) gets NO `funPredicateSlotsRef`
-- entry.  That table is keyed by BARE NAME and accumulates
-- across the per-module elaboration; an unconstrained top-level fn that shares a
-- name with a constrained one in another module (e.g. array.mdk's `find : (a ->
-- Bool) -> Array a -> Option a` vs core.mdk's `find : Foldable t => …`) would
-- otherwise register a `(find, [])` entry that, prepended later, wins the
-- first-match lookup over core's `(find, [foldableId])`.  inferDictAt then reads 0
-- constraint ids → 0 dict args at the call site → `unbound identifier:
-- $dict_find_0` at eval.  An unconstrained fn is never marked EDictAt, so it needs
-- no entry (mirrors registerInferredFor's empty-ids guard).
registerMember _mctx _ _ [] _ = ()
registerMember mctx m scope ifaceMonos argVecs =
  let slots = declaredPredicateSlots ifaceMonos argVecs
  registerSlotPredGivens mctx.mcGraph scope 0 slots
  setFunConstraintEntry mctx m slots

-- Each kept slot carries the argument vector of its constraint, in the same slot order —
-- the same `normalize`-is-a-TVar filter applied to the parallel vector list.
-- The vectors are a PREFIX, not a full parallel list, when [argVecs] is shorter than the
-- constraint list (`constraintVarArgMonos` drops constraints absent from the tvs map):
-- the second clause stops early and the remaining slots get `PSArgsUnknown`; see
-- `setFunConstraintEntry`.
-- A constraint variable forced concrete by the body takes no dict slot.
--
-- One traversal carries each slot's interface and ids together, so the interface is
-- filtered exactly as the ids are.
-- ONE slot per PREDICATE.  [monos] is NOT the predicate's own
-- argument-type list (that can be structured, e.g. `[Wrap a]` for `Tag (Wrap a)`) — it is
-- the instantiated monos of the bare tyvar NAMES `sigConstraints`/`tyVarArgNames` found
-- inside those argument types, direct or nested, one per name
-- (`constraintNameMonos`/`constraintVarArgMonos`).  Each entry of [monos] is therefore
-- always a `TVar` at the signature instantiation, never a structured mono, even when the
-- predicate's own argument was structured.  The slot survives when at
-- least one of them is still abstract after body inference (a predicate all of whose
-- variables the body forced concrete takes no dict), or when the predicate names no type
-- variable at all, and it is keyed on the first such id, if it has one.
--
-- A predicate the context writes twice is one slot (`dedupPredicateSlots`).
export
withKnownSupers : ModuleCtx -> List PredicateSlot -> List PredicateSlot
withKnownSupers mctx slots =
  slots
    ++ flatMap (s => map fst (predicateSlotKnownSupers mctx.mcGraph s)) slots

export
declaredPredicateSlots : List (IfaceRef, List Mono) ->
  List (List Mono) ->
  List PredicateSlot
declaredPredicateSlots preds argVecs =
  dedupPredicateSlots (writtenPredicateSlots preds argVecs)

writtenPredicateSlots : List (IfaceRef, List Mono) ->
  List (List Mono) ->
  List PredicateSlot
writtenPredicateSlots [] _ = []
writtenPredicateSlots ((iface, monos) :: rest) argVecs =
  let (args, argRest) = match argVecs
    [] => (PSArgsUnknown, [])
    v :: vs => (PSArgsKnown v, vs)
  let ids = sigTvarIds monos
  if isNonEmptyL monos && isEmptyL ids then
    writtenPredicateSlots rest argRest
  else
    PredicateSlot { psIface = iface, psArgs = args, psBoundIds = ids }
      :: writtenPredicateSlots rest argRest

-- ── inferred-constraint promotion (unsignatured `=>` — the two-pass layer) ──
-- After a group is generalized, an UNSIGNATURED eligible member that uses a
-- method, or calls a constrained fn, at one of its OWN quantified tyvars carries an
-- INFERRED constraint.  Register
-- it exactly as a signatured one (`funPredicateSlotsRef` and the givens of its scope) so its body's method routes RDict and dict_pass
-- prepends a dict param; and record it in `promotedRef` so scheduled marking sees its
-- occurrences EDictAt on the next pass.  Signatured members are skipped (their
-- constraints came from preunifySigs); prelude fns are skipped (not eligible).
-- #1549: the deltas are threaded in so an inferred constraint that arrived as a
-- `requires` RESIDUAL (`nest x = tagOf (Wrap x)`) gets its dict parameter too.
-- `residualInferredPreds` reduces the SAME predicates the scheme-obligation
-- channel just deferred.  Without this the scheme carries `Tag a` while the body
-- abstracts no dict — `check` would reject the bad call and an ORDINARY correct
-- program's binary would still read an unpassed dict word (issue 1549's second cell).
export
registerInferredConstraints : ModuleCtx ->
  List PredAt ->
  List UObligation ->
  List ScopedScheme ->
  Unit
registerInferredConstraints mctx callObls addedObls xs0 = go xs0
  where
    -- Predicate vectors determine both slot existence and slot arguments. A recursive
    -- sibling can share a direct predicate without an occurrence of its own.
    predsOver = goalPredsOver mctx callObls addedObls
    slotsOver = oncePerVars (boundIds =>
      let preds = predsOver boundIds
      inferredPredicateSlots
        (directInferredPreds boundIds preds
          ++ residualInferredPreds mctx boundIds preds))
    go [] = ()
    go (scoped :: rest) =
      maybeInferConstraint
        mctx
        slotsOver
        scoped.ssName
        scoped.ssScope
        scoped.ssScheme
      go rest

maybeInferConstraint : ModuleCtx ->
  (List Int -> List PredicateSlot) ->
  String ->
  ScopeId ->
  Scheme ->
  Unit
maybeInferConstraint mctx slotsOver m scope sch
  | not (omHasKey m mctx.mcGraph.dictEligibleSetRef.value) = ()
  | omHasKey m mctx.mcCells.sigNameSetRef.value = ()
  | otherwise = registerInferredFor mctx m scope (slotsOver (schemeIds sch))

-- [slots] carries every complete deferred predicate this binding recovered, each a
-- dictionary parameter of it.  Predicate identity is `cslotVecKey` (interface and lead
-- plus the full argument vector), so two predicates may share a lead.
registerInferredFor : ModuleCtx ->
  String ->
  ScopeId ->
  List PredicateSlot ->
  Unit
registerInferredFor mctx m scope slots =
  if isEmptyL slots then
    ()
  else
    setFunConstraintEntry mctx m slots
    registerSlotPredGivens mctx.mcGraph scope 0 slots
    mctx.mcCells.promotedRef := m :: mctx.mcCells.promotedRef.value

inferredPredicateSlots : List ResidualPred -> List PredicateSlot
inferredPredicateSlots vecs =
  map
    (predicateSlotFromExpanded omEmpty)
    (dedupSlotVecs (flatMap inferredPredicatePair vecs))

inferredPredicatePair : ResidualPred -> List (CSlot, List Mono)
inferredPredicatePair p = match p.ids
  lead :: _ if p.iface.irName /= "" =>
    [(CSlot { csIface = p.iface, csId = lead }, p.args)]
  _ => []
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_solve") ((mem "builtinClassPresent" false) (mem "givenReachable" false) (mem "goalDefersOpenWorld" false) (mem "goalWindowOf" false) (mem "methodReturnAmbiguousWithoutGiven" false) (mem "methodReturnResolutionValid" false) (mem "methodReturnWanted" false) (mem "noteMethodReturnTrace" false) (mem "noteWalkGoalJudged" false) (mem "pushLocalDictApp" false) (mem "reqToObligation" false) (mem "solveExactReturnOnce" false) (mem "uOblArgs" false) (mem "walkGoalJudged" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "helpText" false) (mem "unqualified" false) (mem "ambiguousImplMsg" false) (mem "constraintElsewhereHelp" false) (mem "elselessIfHelp" false) (mem "appendsNumber" false) (mem "interpolateHelp" false))))
(DUse false (UseGroup ("types" "tc_goals") ((mem "MethodInstantiationSubst" true) (mem "Provenance" true) (mem "OblProjection" true) (mem "UObligation" true) (mem "MethodReturnRequest" false) (mem "MethodReturnResolution" false) (mem "Predicate" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "addFunConstraintDeclared" false) (mem "LocalAbs" true) (mem "SiteCtx" true) (mem "GraphCtx" false) (mem "ModuleCtx" false) (mem "siteFor" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "unimportedImplHint" false) (mem "pushTypeErrorOncePerExpr" false) (mem "recordOncePerHelp" false) (mem "recordOncePerSite" false) (mem "typesHere" false) (mem "ifaceLabelHere" false) (mem "pushAmbiguityAt" false) (mem "pushNoImplError" false) (mem "pushNoImplErrorHelp" false))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "PredicateSlotArgs" true) (mem "CDeclaredPrefix" true) (mem "CSlot" true) (mem "PredicateSlot" true) (mem "GivenProvenance" true))))
(DUse false (UseGroup ("types" "tc_class_env") ((mem "ceMethodTyAt" false))))
(DUse false (UseGroup ("types" "tc_trace") ((mem "NumericPredicateTraceStage" true) (mem "MethodReturnTraceStage" true))))
(DUse false (UseGroup ("types" "tc_solve_entail") ((mem "determinedGoalInstance" false) (mem "goalCandidates" false) (mem "goalRows" false) (mem "noteNumericPredicateTrace" false) (mem "reqWalkEnter" false) (mem "reqWalkGoals" false) (mem "reqWalkStart" false) (mem "findMatchingImplReqsU" false) (mem "selectableHead" false) (mem "goalsClosed" false) (mem "goalIsProjection" false) (mem "heldRowReqs" false) (mem "headScopeAt" false) (mem "reportHeadQualifiers" false) (mem "reportHeadRowsDiffer" false) (mem "reportHeadDiffers" false) (mem "rowsCouldAgree" false) (mem "settleGoalQualifiers" false) (mem "implMatchesU" false) (mem "univConcreteBucket" false) (mem "univHeadless" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "SigVars" false) (mem "BuiltinClass" true) (mem "ClassEnv" false) (mem "ImplRow" true) (mem "ImplUniverse" false) (mem "MethodEntry" true) (mem "MethodTy" true))))
(DUse false (UseGroup ("types" "tc_method_env") ((mem "methodSlotKey" false))))
(DUse false (UseGroup ("types" "tc_boundary_goals") ((mem "GoalBoundary" true) (mem "GoalWindow" false) (mem "NumBoundaryDisposition" true) (mem "AnnotatedGoal" true) (mem "HeldWrittenGoal" true) (mem "ArmedGuard" true) (mem "NumGuard" true) (mem "DeclaringBinder" true) (mem "WrittenContext" true) (mem "NumBoundary" true) (mem "UnusedGoal" true))))
(DUse false (UseGroup ("types" "tc_decls_types") ((mem "fromAstTypeE" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "currentScopeStore" false) (mem "renderEvidenceBinder" false) (mem "wWindow" false))))
(DUse false (UseGroup ("types" "tc_goal_preds") ((mem "PredAt" true) (mem "goalPredsOver" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "headTyconNameMono" false) (mem "idSetInsertAll" false) (mem "locSpanKey" false) (mem "allConcreteHeads" false) (mem "cohApply" false) (mem "dedupI" false) (mem "headTyconMono" false) (mem "matchTyMono" false) (mem "monoTyvarIds" false) (mem "monoUnboundIds" false) (mem "monoVarCells" false) (mem "monoVectorClosed" false) (mem "oncePerVars" false) (mem "schemeIds" false) (mem "schemeMono" false) (mem "sigCellsOf" false) (mem "spineHeadMono" false) (mem "substMono" false) (mem "tconBuiltin" false) (mem "tyvarId" false) (mem "sigTvarIds" false) (mem "oblArgKey" false) (mem "unrigidSig" false) (mem "isUnboundTvar" false))))
(DUse false (UseGroup ("types" "tc_residual") ((mem "predsLeftOver" false) (mem "reqWalkReported" false) (mem "superGoalsEntered" false) (mem "reqObligationsFor" false) (mem "directInferredPreds" false) (mem "residualInferredPreds" false) (mem "ResidualPred" true))))
(DUse false (UseGroup ("types" "tc_bodies") ((mem "ConstraintReg" false) (mem "ScopedImplMethod" false))))
(DUse false (UseGroup ("types" "tc_impl_env") ((mem "ieRowTys" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "builtinIfaceRef" false) (mem "oblIfaceKey" false) (mem "sameIfaceDecl" false))))
(DUse false (UseGroup ("types" "tc_undetermined") ((mem "goalIsAmbiguous" false) (mem "reportRefusedGoal" false) (mem "undeterminedGoalExempt" false) (mem "reportUndeterminedGoal" false) (mem "reportUndeterminedNoImpl" false) (mem "verdictReach" false))))
(DUse false (UseGroup ("types" "tc_held") ((mem "JoinContext" true))))
(DUse false (UseGroup ("types" "tc_slot_tables") ((mem "FunSlotTable" false) (mem "funSlotRowsNamed" false) (mem "funSlotTableAfterModule" false) (mem "predicateSlotIndexInsert" false) (mem "predicateSlotIndexOf" false) (mem "predicateSlotIndexOwn" false) (mem "predicateSlotIndexOwnRows" false) (mem "predicateSlotRowWithoutArgs" false) (mem "predicateSlotSeed" false) (mem "PredicateSlotSeed" true))))
(DUse false (UseGroup ("types" "tc_decls") ((mem "ImplHeadVars" true) (mem "methodDictArityOf" false))))
(DUse false (UseGroup ("types" "tc_bindings") ((mem "ScopedScheme" false))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "isPoisoned" false) (mem "poisonVars" false))))
(DUse false (UseGroup ("types" "tc_walks") ((mem "HeadScope" true) (mem "HeadUse" true) (mem "GoalReach" true) (mem "ReqWalk" false) (mem "ReqStep" true) (mem "SuperGoalEntry" true))))
(DUse false (UseGroup ("types" "tc_solve_givens") ((mem "annotatedTypesAt" false) (mem "contextVectorsAt" false) (mem "knownPredicateSlot" false) (mem "givenAtOtherIndex" false) (mem "goalGivenAt" false) (mem "predicateSlotKnownArgs" false) (mem "predicateSlotKnownSupers" false) (mem "registerSlotPredGivens" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "publish") ((mem "Behind" true) (mem "Clash" true) (mem "TcDiag" true) (mem "frozenClash" false))))
(DUse false (UseGroup ("types" "solver_contract") ((mem "SolverOutcome" true) (mem "SolverFailure" true) (mem "ClassPredicate" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "methodLevelConstraints" false) (mem "Loc" true) (mem "Require" true) (mem "implMethodName" false) (mem "orElseLoc" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "SolverEvidence" true) (mem "PrerequisiteEvidence" true) (mem "ScopeId" true))))
(DUse false (UseGroup ("types" "repr") ((mem "Tyvar" true) (mem "IfaceRef" true) (mem "Mono" true) (mem "Scheme" true) (mem "normalize" false) (mem "ppMonosShared" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omDelete" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "dedupBy" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "lenKey" false) (mem "listLen" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "lookup" false) (mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("types" "registry") ((mem "regKeyOfTab" false) (mem "regKeyRender" false))))
(DUse false (UseAlias ("types" "scopes") "Scopes"))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig false "predicateSlotView" (TyFun (TyCon "PredicateSlot") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "predicateSlotView" ((PVar "s")) (EMatch (EFieldAccess (EVar "s") "psBoundIds") (arm (PList) () (ETuple (ERecordCreate "CSlot" ((fa "csIface" (EFieldAccess (EVar "s") "psIface")) (fa "csId" (ELit (LInt 0))))) (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EVar "s") "psArgs")))) (arm (PCons (PVar "id") PWild) () (ETuple (ERecordCreate "CSlot" ((fa "csIface" (EFieldAccess (EVar "s") "psIface")) (fa "csId" (EVar "id")))) (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EVar "s") "psArgs"))))))
(DTypeSig false "numericPredicateTraceOn" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Unit") (TyCon "Bool"))))
(DFunDef false "numericPredicateTraceOn" ((PVar "gctx") PWild) (EMatch (EFieldAccess (EVar "gctx") "trace") (arm (PCon "Some" (PVar "sink")) () (EFieldAccess (EVar "sink") "tsNumericPredicateEnabled")) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "registerLocalAbs" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Scheme") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (TyCon "Unit")))))))
(DFunDef false "registerLocalAbs" ((PVar "mctx") (PVar "name") (PVar "lscope") (PVar "sch") (PVar "slotsOver")) (EBlock (DoLet false false (PVar "boundIds") (EApp (EVar "schemeIds") (EVar "sch"))) (DoLet false false (PVar "slots") (EIf (EApp (EVar "isEmptyL") (EVar "boundIds")) (EListLit) (EApp (EVar "slotsOver") (EVar "boundIds")))) (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "localAbs")) (DoLet false false (PVar "recOccs") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "st") "lasRecOccs") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "lasRecOccs")) (EApp (EApp (EVar "omDelete") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "st") "lasRecOccs") "value")))) (DoExpr (EMatch (EVar "slots") (arm (PList) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "lasBinders")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "None")) (EFieldAccess (EFieldAccess (EVar "st") "lasBinders") "value")))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "registerSlotPredGivens") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "lscope")) (ELit (LInt 0))) (EVar "slots"))) (DoLet false false (PVar "la") (ERecordCreate "LocalAbs" ((fa "laScope" (EVar "lscope")) (fa "laSlots" (EVar "slots")) (fa "laParams" (EApp (EApp (EApp (EApp (EVar "localAbsParams") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "lscope")) (ELit (LInt 0))) (EVar "slots")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "lasBinders")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EVar "Some") (EVar "la"))) (EFieldAccess (EFieldAccess (EVar "st") "lasBinders") "value")))) (DoLet false false (PVar "bindersOwn") (ERecordCreate "MethodInstantiationSubst" ((fa "misTypeSubst" (EListLit)) (fa "misEffectSubst" (EListLit)) (fa "misAuthSubst" (EListLit))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "ev") (PVar "scope") (PVar "at"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushLocalDictApp") (EVar "mctx")) (EVar "name")) (EVar "ev")) (EVar "la")) (EVar "bindersOwn")) (EVar "scope")) (EVar "at")) (EApp (EVar "schemeMono") (EVar "sch"))))) (EVar "recOccs")))))))))
(DTypeSig true "localAbsSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "PredicateSlot")))))))
(DFunDef false "localAbsSlots" ((PVar "mctx") (PVar "oblN0") (PVar "callN0") (PVar "boundIds")) (EApp (EVar "inferredPredicateSlots") (EApp (EApp (EApp (EApp (EVar "predsLeftOver") (EVar "mctx")) (EVar "boundIds")) (EVar "oblN0")) (EVar "callN0"))))
(DTypeSig false "localAbsParams" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "localAbsParams" ((PVar "gctx") (PVar "lscope") (PVar "i0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "i") (PCons PWild (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "renderEvidenceBinder") (EVar "gctx")) (EApp (EApp (EVar "Scopes.binderAt") (EVar "lscope")) (EVar "i"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "xs0"))))
(DTypeSig true "setFunPredicateSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyCon "Unit"))))
(DFunDef false "setFunPredicateSlots" ((PVar "mctx") (PVar "table")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsRef")) (EVar "table"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsIdxRef")) (EApp (EVar "predicateSlotIndexOf") (EVar "table"))))))
(DTypeSig true "setModulePredicateSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "FunSlotTable") (TyCon "Unit"))))))
(DFunDef false "setModulePredicateSlots" ((PVar "mctx") (PVar "own") (PVar "masked") (PVar "base")) (EBlock (DoLet false false (PVar "seed") (EApp (EApp (EApp (EVar "predicateSlotSeed") (EVar "own")) (EVar "masked")) (EVar "base"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsRef")) (EFieldAccess (EVar "seed") "pssRows"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsIdxRef")) (EFieldAccess (EVar "seed") "pssIndex")))))
(DTypeSig true "funSlotTableAfterPass" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "FunSlotTable") (TyCon "FunSlotTable")))))
(DFunDef false "funSlotTableAfterPass" ((PVar "mctx") (PVar "declared") (PVar "base")) (EBlock (DoLet false false (PVar "idx") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsIdxRef") "value")) (DoLet false false (PVar "rows") (EApp (EApp (EVar "stripFront") (EApp (EVar "predicateSlotIndexOwnRows") (EVar "idx"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsRef") "value"))) (DoLet false false (PVar "restored") (EApp (EApp (EVar "funSlotRowsNamed") (EVar "declared")) (EVar "base"))) (DoExpr (EApp (EApp (EApp (EVar "funSlotTableAfterModule") (EIf (EApp (EVar "isEmptyL") (EVar "restored")) (EVar "rows") (EBinOp "++" (EVar "rows") (EVar "restored")))) (EApp (EVar "predicateSlotIndexOwn") (EVar "idx"))) (EVar "base")))))
(DTypeSig false "stripFront" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))))
(DFunDef false "stripFront" (PWild (PList)) (EListLit))
(DFunDef false "stripFront" ((PVar "n") (PCons (PVar "e") (PVar "rest"))) (EIf (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "::" (EApp (EVar "predicateSlotRowWithoutArgs") (EVar "e")) (EApp (EApp (EVar "stripFront") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest"))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "e") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "dedupPredicateSlots" (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyCon "PredicateSlot"))))
(DFunDef false "dedupPredicateSlots" ((PVar "slots")) (EApp (EApp (EVar "dedupBy") (ELam ((PVar "s")) (EApp (EVar "cslotVecKey") (EApp (EVar "predicateSlotView") (EVar "s"))))) (EVar "slots")))
(DTypeSig false "predicateSlotFromExpanded" (TyFun (TyApp (TyCon "OrdMap") (TyCon "PredicateSlot")) (TyFun (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "PredicateSlot"))))
(DFunDef false "predicateSlotFromExpanded" ((PVar "idx") (PVar "pair")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "cslotVecKey") (EVar "pair"))) (EVar "idx")) (arm (PCon "Some" (PVar "s")) () (EVar "s")) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "slot") (PVar "args")) (EVar "pair")) (DoExpr (ERecordCreate "PredicateSlot" ((fa "psIface" (EFieldAccess (EVar "slot") "csIface")) (fa "psArgs" (EApp (EVar "PSArgsKnown") (EVar "args"))) (fa "psBoundIds" (EApp (EVar "dedupI") (EBinOp "::" (EFieldAccess (EVar "slot") "csId") (EApp (EApp (EVar "flatMap") (EVar "monoTyvarIds")) (EVar "args"))))))))))))
(DTypeSig false "dedupSlotVecs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono")))) (TyApp (TyCon "List") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "dedupSlotVecs" ((PVar "xs")) (EApp (EApp (EVar "dedupBy") (EVar "cslotVecKey")) (EVar "xs")))
(DTypeSig false "cslotKey" (TyFun (TyCon "CSlot") (TyCon "String")))
(DFunDef false "cslotKey" ((PVar "s")) (EBinOp "++" (EApp (EVar "lenKey") (EApp (EVar "regKeyRender") (EApp (EVar "regKeyOfTab") (EApp (EVar "oblIfaceKey") (EFieldAccess (EVar "s") "csIface"))))) (EApp (EVar "intToString") (EFieldAccess (EVar "s") "csId"))))
(DTypeSig false "cslotVecKey" (TyFun (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "String")))
(DFunDef false "cslotVecKey" ((PTuple (PVar "s") (PVar "vec"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "cslotKey") (EVar "s")))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EVar "map") (EVar "oblArgKey")) (EVar "vec"))))) (ELit (LString ""))))
(DTypeSig false "bucketRecvMatch" (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "bucketRecvMatch" ((PList) PWild) (EVar "False"))
(DFunDef false "bucketRecvMatch" ((PCons (PCon "ImplRow" PWild PWild PWild (PVar "tys") PWild PWild PWild) (PVar "rest")) (PVar "dm")) (EMatch (EVar "tys") (arm (PCons (PVar "recv") PWild) () (EMatch (EApp (EApp (EVar "matchTyMono") (EVar "recv")) (EVar "dm")) (arm (PCon "Some" PWild) () (EVar "True")) (arm (PCon "None") () (EApp (EApp (EVar "bucketRecvMatch") (EVar "rest")) (EVar "dm"))))) (arm (PList) () (EApp (EApp (EVar "bucketRecvMatch") (EVar "rest")) (EVar "dm")))))
(DTypeSig true "checkCallObligationsU" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "ImplUniverse") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit"))))))
(DFunDef false "checkCallObligationsU" ((PVar "mctx") (PVar "deferNonGround") (PVar "univ") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "o") (PVar "rest"))) (EBlock (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (DoLet false false (PVar "occs") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))) (DoLet false false (PVar "loc") (EFieldAccess (EVar "o") "loc")) (DoExpr (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpExactReturn" (PVar "request")) () (EBlock (DoExpr (EIf (EApp (EApp (EVar "methodReturnAmbiguousWithoutGiven") (EVar "mctx")) (EVar "request")) (EApp (EApp (EApp (EApp (EVar "pushAmbiguityAt") (EVar "mctx")) (EVar "None")) (EVar "loc")) (EApp (EVar "ambiguousImplMsg") (EFieldAccess (EFieldAccess (EVar "request") "mrrIface") "irName"))) (EMatch (EApp (EApp (EVar "methodReturnWanted") (EVar "mctx")) (EVar "request")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EVar "consumeExactReturnOutcome") (EVar "mctx")) (EVar "univ")) (EVar "request")) (EApp (EApp (EVar "solveExactReturnOnce") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "request")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "checkOneCallObligation") (EVar "mctx")) (EVar "deferNonGround")) (EVar "univ")) (EApp (EApp (EApp (EVar "PredAt") (EVar "iface")) (EVar "occs")) (EVar "loc"))) (EFieldAccess (EVar "o") "uoScope")))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "noteMethodReturnTrace") (EVar "mctx")) (EVar "MRTChecked")) (EVar "request")) (EVar "None")) (EListLit))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EVar "checkOneCallObligation") (EVar "mctx")) (EVar "deferNonGround")) (EVar "univ")) (EApp (EApp (EApp (EVar "PredAt") (EVar "iface")) (EVar "occs")) (EVar "loc"))) (EFieldAccess (EVar "o") "uoScope"))))) (DoExpr (EApp (EApp (EApp (EVar "noteNumericObligationChecked") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")) (EVar "occs"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "consumeExactReturnOutcome" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "MethodReturnRequest") (TyFun (TyCon "MethodReturnResolution") (TyCon "Unit"))))))
(DFunDef false "consumeExactReturnOutcome" ((PVar "mctx") (PVar "univ") (PVar "request") (PVar "resolution")) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "methodReturnResolutionValid") (EVar "mctx")) (EVar "request")) (EVar "resolution"))) (EApp (EVar "panic") (ELit (LString "ordinary return solver outcome failed validation"))) (EMatch (EFieldAccess (EVar "resolution") "mrrOutcome") (arm (PCon "Solved" (POr (PCon "GivenEvidence" PWild) (PCon "SuperclassEvidence" PWild PWild))) () (ELit LUnit)) (arm (PCon "Solved" (PCon "InstanceEvidence" PWild PWild (PVar "prerequisites") PWild)) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "reportSelectedHeadRows") (EApp (EVar "siteFor") (EVar "mctx"))) (EFieldAccess (EVar "request") "mrrLoc")) (EFieldAccess (EFieldAccess (EVar "resolution") "mrrWanted") "predicate")) (EFieldAccess (EVar "resolution") "mrrSelectedRow"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "checkSelectedReqs") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "univ")) (ERecordCreate "PredAt" ((fa "iface" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "resolution") "mrrWanted") "predicate") "predicateInterface")) (fa "args" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "resolution") "mrrWanted") "predicate") "predicateArguments")) (fa "loc" (EFieldAccess (EVar "request") "mrrLoc"))))) (EFieldAccess (EVar "request") "mrrScope")) (EApp (EApp (EVar "map") (EVar "prerequisiteObligation")) (EVar "prerequisites")))))) (arm (PCon "Deferred" PWild PWild) () (ELit LUnit)) (arm (PCon "Insoluble" (PVar "wanted") (PCon "MissingInstance")) () (EBlock (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "wanted") "predicate") "predicateInterface")) (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "normalize")) (EFieldAccess (EFieldAccess (EVar "wanted") "predicate") "predicateArguments"))) (DoLet false false (PVar "goal") (EApp (EApp (EApp (EVar "PredAt") (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "request") "mrrLoc"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "goalIsAmbiguous") (EVar "mctx")) (EVar "goal")) (EFieldAccess (EVar "request") "mrrScope")) (EApp (EApp (EApp (EVar "reportRefusedGoal") (EVar "mctx")) (EVar "goal")) (EFieldAccess (EVar "request") "mrrScope")) (EMatch (EApp (EApp (EApp (EVar "statedElsewhere") (EVar "mctx")) (EFieldAccess (EVar "request") "mrrScope")) (EListLit (ETuple (EVar "iface") (EVar "args")))) (arm (PCon "Some" (PVar "help")) () (EApp (EApp (EApp (EApp (EApp (EVar "pushNoImplErrorHelp") (EVar "mctx")) (EVar "iface")) (EFieldAccess (EVar "request") "mrrLoc")) (EVar "args")) (EVar "help"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "pushNoImplError") (EVar "mctx")) (EVar "iface")) (EFieldAccess (EVar "request") "mrrLoc")) (EVar "args")))))))) (arm (PCon "Insoluble" PWild (PCon "AmbiguousInstances" PWild)) () (EApp (EVar "panic") (ELit (LString "ordinary return solver produced an unrendered ambiguity")))) (arm (PCon "Insoluble" PWild (PCon "ResolutionCycle" PWild)) () (EApp (EVar "panic") (ELit (LString "ordinary return solver produced an unrendered cycle")))))))
(DTypeSig false "reportSelectedHeadRows" (TyFun (TyCon "SiteCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ClassPredicate") (TyFun (TyApp (TyCon "Option") (TyCon "ImplRow")) (TyCon "Unit"))))))
(DFunDef false "reportSelectedHeadRows" ((PVar "_sx") PWild PWild (PCon "None")) (ELit LUnit))
(DFunDef false "reportSelectedHeadRows" ((PVar "sx") (PVar "loc") (PVar "wanted") (PCon "Some" (PVar "row"))) (EApp (EApp (EApp (EApp (EApp (EVar "holdRowHead") (EVar "sx")) (EVar "loc")) (EFieldAccess (EVar "wanted") "predicateInterface")) (EApp (EApp (EVar "map") (EVar "normalize")) (EFieldAccess (EVar "wanted") "predicateArguments"))) (EVar "row")))
(DTypeSig false "holdRowHead" (TyFun (TyCon "SiteCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyCon "Unit")))))))
(DFunDef false "holdRowHead" ((PVar "sx") (PVar "loc") (PVar "iface") (PVar "args") (PVar "row")) (EMatch (EApp (EApp (EApp (EVar "headScopeAt") (EFieldAccess (EVar "sx") "sxModule")) (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "args")) (arm (PCon "HeadRowsDiffer") () (EApp (EApp (EApp (EApp (EVar "reportHeadRowsDiffer") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (EVar "iface")) (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "args"))) (arm (PCon "HeadHolds" (PVar "subst")) () (EApp (EApp (EApp (EApp (EApp (EVar "reportHeadQualifiers") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (EVar "iface")) (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "subst")) (EVar "args"))) (arm (PCon "HeadShapeDiffers") () (ELit LUnit))))
(DTypeSig true "settleScopeQualifiers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "settleScopeQualifiers" ((PVar "mctx") (PVar "implMark") (PVar "oblMark")) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "settleObligationQualifiers") (EVar "mctx"))) (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "implMark")))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "settleObligationQualifiers") (EVar "mctx"))) (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EVar "oblMark"))))))
(DTypeSig false "settleObligationQualifiers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "UObligation") (TyCon "Unit"))))
(DFunDef false "settleObligationQualifiers" ((PVar "mctx") (PVar "o")) (EApp (EApp (EApp (EApp (EVar "settleGoalQualifiers") (ERecordUpdate (EApp (EVar "siteFor") (EVar "mctx")) ((fa "sxSite" (EFieldAccess (EVar "o") "loc"))))) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))))
(DTypeSig false "checkSelectedReqs" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "PredAt") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyCon "Unit")))))))
(DFunDef false "checkSelectedReqs" ((PVar "sx") (PVar "univ") (PAs "goal" (PCon "PredAt" (PVar "iface") (PVar "args") (PVar "loc"))) (PVar "scope") (PVar "reqs")) (EBlock (DoLet false false (PVar "start") (EApp (EVar "reqWalkStart") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EFieldAccess (EVar "sx") "sxModule")) (EVar "loc")) (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "start")) (EVar "iface")) (EVar "args"))) (arm (PCon "Some" (PVar "entered")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "checkReqObligations") (EApp (EApp (EApp (EApp (EVar "ReqSite") (EVar "sx")) (EVar "univ")) (EVar "entered")) (EVar "scope"))) (EVar "loc")) (EVar "reqs"))) (DoExpr (EApp (EApp (EVar "checkSuperGoalReqs") (EApp (EApp (EApp (EApp (EVar "ReqSite") (EVar "sx")) (EVar "univ")) (EVar "start")) (EVar "scope"))) (EVar "goal"))))) (arm (PCon "None") () (ELit LUnit))))))
(DTypeSig false "prerequisiteObligation" (TyFun (TyCon "PrerequisiteEvidence") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "prerequisiteObligation" ((PVar "prerequisite")) (ETuple (EFieldAccess (EVar "prerequisite") "prerequisiteInterface") (EFieldAccess (EVar "prerequisite") "prerequisiteArguments")))
(DTypeSig false "noteNumericObligationChecked" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))
(DFunDef false "noteNumericObligationChecked" ((PVar "gctx") (PVar "o") (PVar "occs")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "numericPredicateTraceOn") (EVar "gctx")) (ELit LUnit))) (ELit LUnit) (EMatch (ETuple (EFieldAccess (EVar "o") "prov") (EFieldAccess (EVar "o") "oblProj")) (arm (PTuple PWild (PCon "OpNumLit" PWild)) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteNumericPredicateTrace") (EVar "gctx")) (EVar "NPTChecked")) (ERecordCreate "ClassPredicate" ((fa "predicateInterface" (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (fa "predicateArguments" (EFieldAccess (EFieldAccess (EVar "o") "pred") "args"))))) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EVar "o") "loc")) (EVar "None")) (EVar "None")) (EListLit))) (arm (PTuple (PCon "POperator") PWild) () (EBlock (DoLet false false (PVar "predicate") (ERecordCreate "ClassPredicate" ((fa "predicateInterface" (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (fa "predicateArguments" (EVar "occs"))))) (DoExpr (EIf (EApp (EApp (EVar "sameIfaceDecl") (EFieldAccess (EVar "predicate") "predicateInterface")) (EApp (EApp (EVar "builtinIfaceRef") (EVar "gctx")) (EVar "BNum"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteNumericPredicateTrace") (EVar "gctx")) (EVar "NPTChecked")) (EVar "predicate")) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EVar "o") "loc")) (EVar "None")) (EVar "None")) (EListLit)) (ELit LUnit))))) (arm PWild () (ELit LUnit)))))
(DTypeSig false "checkOneCallObligation" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "PredAt") (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))
(DFunDef false "checkOneCallObligation" ((PVar "mctx") (PVar "deferNonGround") (PVar "univ") (PCon "PredAt" (PVar "iface") (PVar "occs") (PVar "loc")) (PVar "scope")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "normalize")) (EVar "occs"))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "args")) (ELit LUnit) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "Num"))) (EApp (EApp (EVar "anyList") (EVar "numUnimplementableHead")) (EVar "args"))) (EApp (EApp (EApp (EApp (EVar "pushNoImplError") (EVar "mctx")) (EVar "iface")) (EVar "loc")) (EVar "args")) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "Num"))) (EApp (EVar "not") (EApp (EApp (EVar "builtinClassPresent") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "BNum")))) (ELit LUnit) (EIf (EApp (EApp (EApp (EApp (EVar "goalGivenAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args")) (EVar "scope")) (ELit LUnit) (EApp (EApp (EApp (EApp (EApp (EVar "checkUngivenCall") (EVar "mctx")) (EVar "deferNonGround")) (EVar "univ")) (EApp (EApp (EApp (EVar "PredAt") (EVar "iface")) (EVar "args")) (EVar "loc"))) (EVar "scope")))))))))
(DTypeSig false "checkUngivenCall" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "PredAt") (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))
(DFunDef false "checkUngivenCall" ((PVar "mctx") (PVar "deferNonGround") (PVar "univ") (PAs "goal" (PCon "PredAt" (PVar "iface") (PVar "args") PWild)) (PVar "scope")) (EIf (EApp (EVar "not") (EApp (EVar "allConcreteHeads") (EVar "args"))) (EBlock (DoExpr (EIf (EApp (EVar "not") (EVar "deferNonGround")) (EApp (EApp (EApp (EVar "checkUndeterminedObligations") (EVar "mctx")) (EVar "goal")) (EVar "scope")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "holdReducedGoal") (EApp (EApp (EApp (EApp (EVar "ReqSite") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "univ")) (EApp (EVar "reqWalkStart") (EFieldAccess (EVar "mctx") "mcGraph"))) (EVar "scope"))) (EVar "goal")))) (EMatch (EApp (EApp (EApp (EVar "oblCallVerdict") (EVar "univ")) (EVar "iface")) (EVar "args")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PCon "True")) () (EApp (EApp (EVar "checkNestedReqs") (EApp (EApp (EApp (EApp (EVar "ReqSite") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "univ")) (EApp (EVar "reqWalkStart") (EFieldAccess (EVar "mctx") "mcGraph"))) (EVar "scope"))) (EVar "goal"))) (arm (PCon "Some" (PCon "False")) () (EApp (EApp (EApp (EVar "checkOneCallObligationNoImpl") (EVar "mctx")) (EVar "goal")) (EVar "scope"))))))
(DTypeSig false "checkOneCallObligationNoImpl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "PredAt") (TyFun (TyCon "ScopeId") (TyCon "Unit")))))
(DFunDef false "checkOneCallObligationNoImpl" ((PVar "mctx") (PAs "goal" (PCon "PredAt" (PVar "iface") (PVar "args") (PVar "loc"))) (PVar "scope")) (EIf (EApp (EApp (EApp (EApp (EVar "goalDefersOpenWorld") (EVar "mctx")) (EVar "scope")) (EVar "iface")) (EVar "args")) (ELit LUnit) (EIf (EApp (EApp (EVar "any") (EApp (EVar "isPoisoned") (EVar "mctx"))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (ELit LUnit) (EIf (EApp (EApp (EApp (EVar "goalIsAmbiguous") (EVar "mctx")) (EVar "goal")) (EVar "scope")) (EApp (EApp (EApp (EVar "reportRefusedGoal") (EVar "mctx")) (EVar "goal")) (EVar "scope")) (EMatch (EApp (EApp (EApp (EVar "statedElsewhere") (EVar "mctx")) (EVar "scope")) (EListLit (ETuple (EVar "iface") (EVar "args")))) (arm (PCon "Some" (PVar "help")) ((GBool (EApp (EVar "not") (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "Num"))) (EApp (EApp (EVar "numlitReframeLoc") (EVar "mctx")) (EVar "loc")))))) (EApp (EApp (EApp (EApp (EApp (EVar "pushNoImplErrorHelp") (EVar "mctx")) (EVar "iface")) (EVar "loc")) (EVar "args")) (EVar "help"))) (arm PWild () (EApp (EApp (EVar "reportNumOrNoImpl") (EVar "mctx")) (EVar "goal"))))))))
(DTypeSig false "statedElsewhere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "statedElsewhere" ((PVar "mctx") (PVar "scope") (PVar "goals")) (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "iface") (PVar "args"))) (EApp (EApp (EVar "map") (ELam ((PVar "stated")) (EApp (EApp (EApp (EVar "constraintElsewhereHelp") (EApp (EApp (EVar "ifaceLabelHere") (EVar "mctx")) (EVar "iface"))) (EVar "stated")) (EVar "args")))) (EApp (EApp (EApp (EApp (EVar "givenAtOtherIndex") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args")) (EVar "scope"))))) (EVar "goals")))
(DTypeSig false "oblCallVerdict" (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Bool"))))))
(DFunDef false "oblCallVerdict" ((PVar "univ") (PVar "iface") (PList (PVar "a0"))) (EBlock (DoLet false false (PVar "cb") (EApp (EApp (EApp (EVar "univConcreteBucket") (EVar "univ")) (EVar "iface")) (EApp (EVar "headTyconMono") (EVar "a0")))) (DoExpr (EIf (EApp (EApp (EVar "bucketAnyLonger") (EVar "cb")) (ELit (LInt 1))) (EVar "None") (EBlock (DoLet false false (PVar "hb") (EApp (EApp (EVar "univHeadless") (EVar "univ")) (EVar "iface"))) (DoExpr (EIf (EApp (EApp (EVar "bucketAnyLonger") (EVar "hb")) (ELit (LInt 1))) (EVar "None") (EApp (EVar "Some") (EBinOp "||" (EApp (EApp (EVar "bucketRecvMatch") (EVar "cb")) (EVar "a0")) (EApp (EApp (EVar "bucketRecvMatch") (EVar "hb")) (EVar "a0")))))))))))
(DFunDef false "oblCallVerdict" ((PVar "univ") (PVar "iface") (PVar "args")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "implMatchesU") (EVar "univ")) (EVar "iface")) (EVar "args"))))
(DTypeSig false "bucketAnyLonger" (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "bucketAnyLonger" ((PVar "rows") (PVar "n")) (EApp (EApp (EVar "anyList") (ELam ((PVar "row")) (EBinOp ">" (EApp (EVar "listLen") (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "n")))) (EVar "rows")))
(DTypeSig false "checkUndeterminedObligations" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "PredAt") (TyFun (TyCon "ScopeId") (TyCon "Unit")))))
(DFunDef false "checkUndeterminedObligations" ((PVar "mctx") (PAs "goal" (PCon "PredAt" (PVar "iface") (PVar "args") PWild)) (PVar "scope")) (EBlock (DoLet false false (PVar "rigidIds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "undeterminedGoalExempt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope"))) (EApp (EVar "isEmptyL") (EApp (EApp (EVar "sigCellsOf") (EVar "rigidIds")) (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args"))))) (EApp (EApp (EApp (EVar "reportRefusedGoal") (EVar "mctx")) (EVar "goal")) (EVar "scope")) (ELit LUnit)))))
(DTypeSig true "rejectUnsuppliedCalls" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "rejectUnsuppliedCalls" ((PVar "mctx") (PVar "declaredIds") (PVar "goals")) (EBlock (DoLet false false (PVar "window") (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "goals"))) (DoLet false false (PVar "boundary") (ERecordCreate "GoalBoundary" ((fa "gbRigidIds" (EVar "declaredIds")) (fa "gbWindow" (EVar "window"))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "monoVectorClosed") (EVar "args")) (EApp (EApp (EApp (EApp (EVar "goalGivenAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "declaredIds")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (ELit LUnit) (EBlock (DoLet false false (PVar "goal") (EApp (EApp (EApp (EVar "PredAt") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "loc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "reportUndeterminedGoal") (EVar "mctx")) (EVar "boundary")) (EVar "goal")) (EFieldAccess (EVar "o") "uoScope"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "holdAnsweredGoal") (EVar "window")) (EApp (EVar "siteFor") (EVar "mctx"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "residualUnivRef") "value")) (EVar "goal")) (EFieldAccess (EVar "o") "uoScope"))))))))) (EVar "goals")))))
(DTypeSig false "holdAnsweredGoal" (TyFun (TyCon "GoalWindow") (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "PredAt") (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))
(DFunDef false "holdAnsweredGoal" ((PVar "window") (PVar "sx") (PVar "univ") (PVar "goal") (PVar "scope")) (EApp (EApp (EApp (EApp (EVar "holdDeterminedGoal") (EVar "window")) (EVar "AndSupers")) (EApp (EApp (EApp (EApp (EVar "ReqSite") (EVar "sx")) (EVar "univ")) (EApp (EVar "reqWalkStart") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph"))) (EVar "scope"))) (EVar "goal")))
(DData Private "ReqSite" () ((variant "ReqSite" (ConNamed (field "sx" (TyCon "SiteCtx")) (field "univ" (TyCon "ImplUniverse")) (field "walk" (TyCon "ReqWalk")) (field "scope" (TyCon "ScopeId"))))) ())
(DTypeSig false "checkNestedReqs" (TyFun (TyCon "ReqSite") (TyFun (TyCon "PredAt") (TyCon "Unit"))))
(DFunDef false "checkNestedReqs" ((PAs "at" (PCon "ReqSite" (PVar "sx") PWild (PVar "walk") PWild)) (PAs "goal" (PCon "PredAt" (PVar "iface") (PVar "args") (PVar "loc")))) (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EFieldAccess (EVar "sx") "sxModule")) (EVar "loc")) (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EVar "iface")) (EVar "args"))) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "next")) ((GBool (EApp (EApp (EApp (EApp (EVar "walkGoalJudged") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "next")) (EVar "iface")) (EVar "args")))) (ELit LUnit)) (arm (PCon "Some" (PVar "next")) () (EBlock (DoExpr (EApp (EApp (EVar "checkEnteredReqs") (ERecordUpdate (EVar "at") ((fa "walk" (EVar "next"))))) (EVar "goal"))) (DoExpr (EApp (EApp (EVar "checkSuperGoalReqs") (EVar "at")) (EVar "goal"))) (DoExpr (EApp (EApp (EApp (EVar "noteWalkGoalJudged") (EVar "next")) (EVar "iface")) (EVar "args")))))))
(DTypeSig false "checkSuperGoalReqs" (TyFun (TyCon "ReqSite") (TyFun (TyCon "PredAt") (TyCon "Unit"))))
(DFunDef false "checkSuperGoalReqs" ((PAs "at" (PCon "ReqSite" (PVar "sx") (PVar "univ") (PVar "walk") (PVar "scope"))) (PCon "PredAt" (PVar "iface") (PVar "args") (PVar "loc"))) (EApp (EApp (EVar "each") (ELam ((PVar "e")) (EIf (EApp (EApp (EApp (EApp (EVar "goalGivenAt") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EFieldAccess (EVar "e") "sgIface")) (EFieldAccess (EVar "e") "sgArgs")) (EVar "scope")) (ELit LUnit) (EIf (EApp (EVar "allConcreteHeads") (EFieldAccess (EVar "e") "sgArgs")) (EApp (EApp (EVar "checkEnteredReqs") (ERecordUpdate (EVar "at") ((fa "walk" (EFieldAccess (EVar "e") "sgWalk"))))) (EApp (EApp (EApp (EVar "PredAt") (EFieldAccess (EVar "e") "sgIface")) (EFieldAccess (EVar "e") "sgArgs")) (EVar "loc"))) (EApp (EApp (EApp (EVar "holdOpenGoal") (EVar "ContextOnly")) (ERecordUpdate (EVar "at") ((fa "walk" (EFieldAccess (EVar "e") "sgWalk"))))) (EApp (EApp (EApp (EVar "PredAt") (EFieldAccess (EVar "e") "sgIface")) (EFieldAccess (EVar "e") "sgArgs")) (EVar "loc"))))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "superGoalsEntered") (EFieldAccess (EVar "sx") "sxModule")) (EVar "univ")) (EVar "walk")) (EVar "loc")) (EListLit)) (EVar "iface")) (EVar "args"))))
(DTypeSig false "checkEnteredReqs" (TyFun (TyCon "ReqSite") (TyFun (TyCon "PredAt") (TyCon "Unit"))))
(DFunDef false "checkEnteredReqs" ((PAs "at" (PCon "ReqSite" (PVar "sx") (PVar "univ") PWild PWild)) (PCon "PredAt" (PVar "iface") (PVar "args") (PVar "loc"))) (EBlock (DoLet false false (PVar "here") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (DoLet false false (PVar "reqs") (EApp (EApp (EApp (EApp (EApp (EVar "reqObligationsFor") (EVar "JudgesHead")) (EVar "here")) (EVar "univ")) (EVar "iface")) (EVar "args"))) (DoExpr (EApp (EApp (EApp (EVar "checkReqObligations") (ERecordUpdate (EVar "at") ((fa "sx" (EVar "here"))))) (EVar "loc")) (EVar "reqs")))))
(DTypeSig false "checkReqObligations" (TyFun (TyCon "ReqSite") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyCon "Unit")))))
(DFunDef false "checkReqObligations" ((PVar "at") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "ifaceR") (PVar "monoArgs")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "checkReqOne") (EVar "at")) (EApp (EApp (EApp (EVar "PredAt") (EVar "ifaceR")) (EVar "monoArgs")) (EVar "loc")))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "checkReqOne" (TyFun (TyCon "ReqSite") (TyFun (TyCon "PredAt") (TyCon "Unit"))))
(DFunDef false "checkReqOne" ((PAs "at" (PCon "ReqSite" (PVar "sx") PWild PWild (PVar "scope"))) (PAs "goal" (PCon "PredAt" (PVar "iface") (PVar "args") PWild))) (EIf (EApp (EApp (EApp (EApp (EVar "goalGivenAt") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "iface")) (EVar "args")) (EVar "scope")) (ELit LUnit) (EIf (EApp (EVar "not") (EApp (EVar "allConcreteHeads") (EVar "args"))) (EApp (EApp (EVar "holdReducedGoal") (EVar "at")) (EVar "goal")) (EIf (EVar "otherwise") (EApp (EApp (EVar "checkUngivenReq") (EVar "at")) (EVar "goal")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "holdReducedGoal" (TyFun (TyCon "ReqSite") (TyFun (TyCon "PredAt") (TyCon "Unit"))))
(DFunDef false "holdReducedGoal" ((PVar "at") (PVar "goal")) (EApp (EApp (EApp (EVar "holdOpenGoal") (EVar "AndSupers")) (EVar "at")) (EVar "goal")))
(DData Private "Below" () ((variant "AndSupers" (ConPos)) (variant "ContextOnly" (ConPos))) ())
(DTypeSig false "holdOpenGoal" (TyFun (TyCon "Below") (TyFun (TyCon "ReqSite") (TyFun (TyCon "PredAt") (TyCon "Unit")))))
(DFunDef false "holdOpenGoal" ((PVar "below") (PAs "at" (PCon "ReqSite" (PVar "sx") (PVar "univ") PWild PWild)) (PAs "goal" (PCon "PredAt" (PVar "iface") (PVar "args") PWild))) (EBlock (DoLet false false (PVar "alone") (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EListLit))) (DoExpr (EMatch (EApp (EApp (EVar "selectableHead") (EFieldAccess (EVar "sx") "sxModule")) (EVar "args")) (arm (PCon "Some" PWild) () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "findMatchingImplReqsU") (EVar "ReadsHead")) (EVar "sx")) (EVar "univ")) (EVar "iface")) (EVar "args")) (arm (PCon "Some" PWild) () (EMatch (EVar "below") (arm (PCon "AndSupers") () (EApp (EApp (EVar "checkNestedReqs") (EVar "at")) (EVar "goal"))) (arm (PCon "ContextOnly") () (EApp (EApp (EVar "checkEnteredReqs") (EVar "at")) (EVar "goal"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "holdDeterminedGoal") (EVar "alone")) (EVar "below")) (EVar "at")) (EVar "goal"))))) (arm (PCon "None") ((GBool (EBinOp "&&" (EApp (EApp (EVar "allList") (EVar "isUnboundTvar")) (EVar "args")) (EApp (EApp (EVar "goalsClosed") (EFieldAccess (EVar "sx") "sxModule")) (EVar "args"))))) (ELit LUnit)) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "holdDeterminedGoal") (EVar "alone")) (EVar "below")) (EVar "at")) (EVar "goal")))))))
(DTypeSig false "holdDeterminedGoal" (TyFun (TyCon "GoalWindow") (TyFun (TyCon "Below") (TyFun (TyCon "ReqSite") (TyFun (TyCon "PredAt") (TyCon "Unit"))))))
(DFunDef false "holdDeterminedGoal" ((PVar "window") (PVar "below") (PAs "at" (PCon "ReqSite" (PVar "sx") PWild PWild (PVar "scope"))) (PAs "goal" (PCon "PredAt" (PVar "iface") (PVar "args") (PVar "loc")))) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "sx") "sxModule")) (DoLet false false (PVar "rigidIds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (DoExpr (EIf (EApp (EApp (EVar "goalIsProjection") (EVar "args")) (EVar "rows")) (ELit LUnit) (EMatch (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EVar "rows")) (arm (PList) () (ELit LUnit)) (arm (PVar "unifying") () (EBlock (DoLet false false (PVar "reach") (EMatch (EApp (EApp (EApp (EVar "determinedGoalInstance") (EVar "mctx")) (EVar "iface")) (EVar "args")) (arm (PCon "Some" (PVar "row")) () (EApp (EVar "ReachOne") (EVar "row"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "boundary") (ERecordCreate "GoalBoundary" ((fa "gbRigidIds" (EVar "rigidIds")) (fa "gbWindow" (EVar "window"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "verdictReach") (EVar "mctx")) (EVar "boundary")) (EVar "goal")) (EVar "scope")) (EVar "unifying"))))))) (DoExpr (EMatch (EVar "reach") (arm (PCon "ReachOne" (PVar "row")) () (EApp (EApp (EApp (EApp (EVar "holdReachedRow") (EVar "below")) (EVar "at")) (EApp (EApp (EApp (EVar "PredAt") (EVar "iface")) (EApp (EApp (EApp (EApp (EVar "argsReaching") (EVar "mctx")) (EVar "row")) (EVar "unifying")) (EVar "args"))) (EVar "loc"))) (EVar "row"))) (arm (POr (PCon "ReachNone") (PCon "ReachMany")) () (ELit LUnit)))))))))))
(DTypeSig true "refuseUnanswerable" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Scheme")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "refuseUnanswerable" ((PVar "mctx") (PVar "schemes") (PVar "goals")) (ELetGroup ((lgb "isOverVariables" (clause ((PVar "o")) (EApp (EApp (EVar "allList") (EVar "isUnboundTvar")) (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))))))) (EBlock (DoLet false false (PVar "structured") (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EApp (EVar "not") (EApp (EVar "isOverVariables") (EVar "o"))))) (EVar "goals"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "structured")) (EBlock (DoLet false false (PVar "quantified") (EApp (EApp (EVar "idSetInsertAll") (EApp (EApp (EVar "flatMap") (EVar "schemeIds")) (EVar "schemes"))) (EVar "IdMap.empty"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "o")) (EMatch (EApp (EApp (EApp (EVar "unanswerable") (EVar "mctx")) (EVar "quantified")) (EVar "o")) (arm (PCon "Some" (PVar "refuse")) () (EIf (EApp (EApp (EVar "contextIsWritten") (EVar "mctx")) (EFieldAccess (EVar "o") "uoScope")) (EApp (EVar "refuse") (ELit LUnit)) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "unusedLocalGoalsRef")) (EBinOp "::" (ERecordCreate "UnusedGoal" ((fa "ugQuantified" (EVar "quantified")) (fa "ugGoal" (EVar "o")) (fa "ugRefuse" (EVar "refuse")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "unusedLocalGoalsRef") "value"))))) (arm (PCon "None") () (ELit LUnit))))) (EVar "structured")))) (ELit LUnit))))))
(DTypeSig false "contextIsWritten" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyCon "Bool"))))
(DFunDef false "contextIsWritten" ((PVar "mctx") (PVar "scope")) (EMatch (EApp (EApp (EVar "Scopes.enclosingBinding") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EVar "scope")) (arm (PCon "Some" (PVar "name")) () (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigTyMapRef") "value"))) (arm (PCon "None") () (EVar "True"))))
(DTypeSig true "refuseUnusedGoals" (TyFun (TyCon "ModuleCtx") (TyCon "Unit")))
(DFunDef false "refuseUnusedGoals" ((PVar "mctx")) (ELetGroup ((lgb "goalIds" (clause ((PVar "o")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))))) (EBlock (DoLet false false (PVar "held") (EApp (EVar "reverse") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "unusedLocalGoalsRef") "value"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "held")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "unusedLocalGoalsRef")) (EListLit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "g")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EVar "isPoisoned") (EVar "mctx"))) (EApp (EVar "goalIds") (EFieldAccess (EVar "g") "ugGoal")))) (EApp (EFieldAccess (EVar "g") "ugRefuse") (ELit LUnit)) (ELit LUnit)))) (EVar "held")))) (ELit LUnit))))))
(DTypeSig false "unanswerable" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyApp (TyCon "IdMap.Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "UObligation") (TyApp (TyCon "Option") (TyFun (TyCon "Unit") (TyCon "Unit")))))))
(DFunDef false "unanswerable" ((PVar "mctx") (PVar "quantified") (PVar "o")) (EBlock (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "ids") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (DoLet false false (PVar "own") (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "quantified")))) (EVar "ids"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "own")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EVar "isPoisoned") (EVar "mctx"))) (EVar "ids")))) (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EApp (EVar "contextVectorsAt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")))) (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EApp (EVar "annotatedTypesAt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")))) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EApp (EVar "givenReachable") (EVar "mctx")) (EVar "omEmpty")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")))) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (DoExpr (EIf (EApp (EApp (EVar "goalIsProjection") (EVar "args")) (EVar "rows")) (EVar "None") (EMatch (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "omEmpty")) (EVar "args")) (EVar "rows"))) (arm (PList) () (EApp (EVar "Some") (ELam (PWild) (EApp (EApp (EVar "reportUndeterminedNoImpl") (EVar "mctx")) (EApp (EApp (EApp (EVar "PredAt") (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "loc")))))) (arm (PVar "reached") ((GBool (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "rowsCouldAgree") (EVar "mctx")) (EVar "args"))) (EVar "reached")))) (EVar "None")) (arm (PCons (PVar "first") PWild) () (EApp (EVar "Some") (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "reportHeadRowsDiffer") (ERecordUpdate (EApp (EVar "siteFor") (EVar "mctx")) ((fa "sxSite" (EFieldAccess (EVar "o") "loc"))))) (EVar "iface")) (EApp (EVar "ieRowTys") (EVar "first"))) (EVar "args"))) (DoExpr (EApp (EApp (EVar "poisonVars") (EVar "mctx")) (EVar "own"))))))))))) (EVar "None")))))
(DTypeSig false "argsReaching" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplRow") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "argsReaching" ((PVar "mctx") (PCon "ImplRow" (PVar "id") PWild PWild PWild PWild PWild PWild) (PVar "unifying") (PVar "args")) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "cand")) (EBinOp "==" (EApp (EVar "implRowId") (EApp (EVar "fst") (EVar "cand"))) (EVar "id")))) (EVar "unifying")) (arm (PCons (PTuple PWild (PVar "subst")) PWild) () (EBlock (DoLet false false (PVar "scratch") (EApp (EVar "Ref") (EVar "subst"))) (DoLet false false (PVar "cells") (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args"))) (DoLet false false (PVar "declared") (EApp (EApp (EVar "sigCellsOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (EVar "cells"))) (DoLet false false (PVar "reached") (EApp (EApp (EVar "map") (EBinOp ">>" (EApp (EVar "cohApply") (EVar "scratch")) (EApp (EVar "unrigidSig") (EVar "declared")))) (EVar "args"))) (DoLet false false (PVar "named") (EApp (EApp (EApp (EVar "fold") (EApp (EVar "nameHeadVar") (EVar "scratch"))) (EListLit)) (EVar "cells"))) (DoExpr (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "named")) (EListLit)) (EListLit))) (EVar "reached"))))) (arm (PList) () (EVar "args"))))
(DTypeSig false "nameHeadVar" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))) (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono")))))))
(DFunDef false "nameHeadVar" ((PVar "scratch") (PVar "named") (PVar "cell")) (EMatch (EApp (EApp (EVar "cohApply") (EVar "scratch")) (EApp (EVar "TVar") (EVar "cell"))) (arm (PCon "TVar" (PVar "head")) ((GBool (EApp (EVar "isNone") (EApp (EApp (EVar "lookup") (EApp (EVar "tyvarId") (EVar "head"))) (EVar "named"))))) (EBinOp "::" (ETuple (EApp (EVar "tyvarId") (EVar "head")) (EApp (EVar "TVar") (EVar "cell"))) (EVar "named"))) (arm PWild () (EVar "named"))))
(DTypeSig false "implRowId" (TyFun (TyCon "ImplRow") (TyCon "Int")))
(DFunDef false "implRowId" ((PCon "ImplRow" (PVar "id") PWild PWild PWild PWild PWild PWild)) (EVar "id"))
(DTypeSig false "holdReachedRow" (TyFun (TyCon "Below") (TyFun (TyCon "ReqSite") (TyFun (TyCon "PredAt") (TyFun (TyCon "ImplRow") (TyCon "Unit"))))))
(DFunDef false "holdReachedRow" ((PCon "AndSupers") (PAs "at" (PCon "ReqSite" (PVar "sx") PWild (PVar "walk") PWild)) (PAs "goal" (PCon "PredAt" (PVar "iface") (PVar "args") (PVar "loc"))) (PVar "row")) (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EFieldAccess (EVar "sx") "sxModule")) (EVar "loc")) (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EVar "iface")) (EVar "args"))) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "next")) ((GBool (EApp (EApp (EApp (EApp (EVar "walkGoalJudged") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "next")) (EVar "iface")) (EVar "args")))) (ELit LUnit)) (arm (PCon "Some" (PVar "next")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "holdRowContext") (ERecordUpdate (EVar "at") ((fa "walk" (EVar "next"))))) (EVar "goal")) (EVar "row"))) (DoExpr (EApp (EApp (EVar "checkSuperGoalReqs") (EVar "at")) (EVar "goal"))) (DoExpr (EApp (EApp (EApp (EVar "noteWalkGoalJudged") (EVar "next")) (EVar "iface")) (EVar "args")))))))
(DFunDef false "holdReachedRow" ((PCon "ContextOnly") (PVar "at") (PVar "goal") (PVar "row")) (EApp (EApp (EApp (EVar "holdRowContext") (EVar "at")) (EVar "goal")) (EVar "row")))
(DTypeSig false "holdRowContext" (TyFun (TyCon "ReqSite") (TyFun (TyCon "PredAt") (TyFun (TyCon "ImplRow") (TyCon "Unit")))))
(DFunDef false "holdRowContext" ((PAs "at" (PCon "ReqSite" (PVar "sx") PWild PWild PWild)) (PCon "PredAt" (PVar "iface") (PVar "args") (PVar "loc")) (PCon "ImplRow" PWild PWild PWild (PVar "tys") (PVar "reqs") PWild PWild)) (EBlock (DoLet false false (PVar "here") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "heldRowReqs") (EVar "JudgesHead")) (EVar "here")) (EVar "iface")) (EVar "tys")) (EVar "reqs")) (EVar "args")) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "held"))) () (EApp (EApp (EApp (EVar "checkReqObligations") (EVar "at")) (EVar "loc")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "reqToObligation") (EFieldAccess (EVar "sx") "sxModule")) (EVar "subst"))) (EVar "held")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "reportHeadDiffers") (EVar "here")) (EVar "iface")) (EVar "tys")) (EVar "args")))))))
(DTypeSig true "holdDeferredGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "holdDeferredGoals" ((PVar "mctx") (PVar "univ") (PVar "obls")) (EApp (EApp (EVar "each") (ELam ((PVar "o")) (EApp (EApp (EApp (EApp (EApp (EVar "checkOneCallObligation") (EVar "mctx")) (EVar "True")) (EVar "univ")) (EApp (EApp (EApp (EVar "PredAt") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))) (EFieldAccess (EVar "o") "loc"))) (EFieldAccess (EVar "o") "uoScope")))) (EVar "obls")))
(DTypeSig false "checkUngivenReq" (TyFun (TyCon "ReqSite") (TyFun (TyCon "PredAt") (TyCon "Unit"))))
(DFunDef false "checkUngivenReq" ((PAs "at" (PCon "ReqSite" (PVar "sx") (PVar "univ") (PVar "walk") (PVar "scope"))) (PAs "goal" (PCon "PredAt" (PVar "iface") (PVar "args") (PVar "loc")))) (EIf (EApp (EApp (EApp (EVar "implMatchesU") (EVar "univ")) (EVar "iface")) (EVar "args")) (EApp (EApp (EVar "checkNestedReqs") (EVar "at")) (EVar "goal")) (EIf (EApp (EApp (EApp (EApp (EVar "goalDefersOpenWorld") (EFieldAccess (EVar "sx") "sxModule")) (EVar "scope")) (EVar "iface")) (EVar "args")) (ELit LUnit) (EIf (EApp (EApp (EVar "any") (EApp (EVar "isPoisoned") (EFieldAccess (EVar "sx") "sxModule"))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (ELit LUnit) (EIf (EApp (EApp (EApp (EVar "goalIsAmbiguous") (EFieldAccess (EVar "sx") "sxModule")) (EVar "goal")) (EVar "scope")) (EApp (EApp (EApp (EVar "reportRefusedGoal") (EFieldAccess (EVar "sx") "sxModule")) (EVar "goal")) (EVar "scope")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "statedElsewhere") (EFieldAccess (EVar "sx") "sxModule")) (EVar "scope")) (EBinOp "::" (ETuple (EVar "iface") (EVar "args")) (EApp (EVar "reqWalkGoals") (EVar "walk")))) (arm (PCon "Some" (PVar "help")) () (EApp (EApp (EApp (EApp (EApp (EVar "pushNoImplErrorHelp") (EFieldAccess (EVar "sx") "sxModule")) (EVar "iface")) (EVar "loc")) (EVar "args")) (EVar "help"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "pushNoImplError") (EFieldAccess (EVar "sx") "sxModule")) (EVar "iface")) (EVar "loc")) (EVar "args")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "numUnimplementableHead" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "numUnimplementableHead" ((PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EApp (EVar "isUnboundTvar") (EApp (EVar "spineHeadMono") (EApp (EApp (EVar "TApp") (EVar "a")) (EVar "b"))))) (arm PWild () (EVar "False"))))
(DTypeSig false "reportNumOrNoImpl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "PredAt") (TyCon "Unit"))))
(DFunDef false "reportNumOrNoImpl" ((PVar "mctx") (PCon "PredAt" (PVar "iface") (PVar "args") (PVar "loc"))) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "Num"))) (EApp (EApp (EVar "numlitReframeLoc") (EVar "mctx")) (EVar "loc"))) (EApp (EApp (EApp (EVar "numlitMismatchPush") (EVar "mctx")) (EVar "args")) (EVar "loc")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "pushNoImplError") (EVar "mctx")) (EVar "iface")) (EVar "loc")) (EVar "args")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "numlitMismatchPush" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))
(DFunDef false "numlitMismatchPush" ((PVar "mctx") (PVar "args") (PVar "loc")) (EBlock (DoLet false false (PVar "help") (EApp (EVar "helpText") (EApp (EApp (EApp (EVar "numlitMismatchHint") (EVar "mctx")) (EVar "loc")) (EVar "args")))) (DoLet false false (PVar "msg") (EApp (EApp (EApp (EVar "numlitMismatchMsg") (EVar "mctx")) (EVar "loc")) (EVar "args"))) (DoLet false false (PVar "report") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "TTypeMismatch")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EVar "msg")) (EVar "help")) (EVar "None"))) (DoExpr (EMatch (EApp (EApp (EVar "numlitCtxKind") (EVar "mctx")) (EVar "loc")) (arm (PCon "None") () (EApp (EApp (EVar "recordOncePerSite") (EVar "mctx")) (EApp (EVar "report") (EApp (EVar "numlitClash") (EVar "args"))))) (arm (PCon "Some" (PCon "JoinAppend")) () (EApp (EApp (EVar "pushTypeErrorOncePerExpr") (EVar "mctx")) (EApp (EVar "report") (EApp (EVar "numlitClash") (EVar "args"))))) (arm (POr (PCon "Some" (PCon "JoinIf")) (PCon "Some" (PCon "JoinList")) (PCon "Some" (PCon "JoinCons"))) () (EApp (EApp (EVar "recordOncePerHelp") (EVar "mctx")) (EApp (EVar "report") (EVar "TcAlone")))) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "recordOncePerHelp") (EVar "mctx")) (EApp (EVar "report") (EApp (EVar "numlitClash") (EVar "args")))))))))
(DTypeSig false "numlitClash" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Behind")))
(DFunDef false "numlitClash" ((PList (PVar "wanted"))) (EApp (EVar "TcClash") (EApp (EVar "frozenClash") (EApp (EApp (EApp (EVar "Mismatched") (EVar "wanted")) (EApp (EVar "tconBuiltin") (ELit (LString "Int")))) (EVar "None")))))
(DFunDef false "numlitClash" (PWild) (EVar "TcAlone"))
(DTypeSig false "numlitReframeLoc" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Bool"))))
(DFunDef false "numlitReframeLoc" ((PVar "mctx") (PCon "Some" (PVar "l"))) (EBlock (DoLet false false (PVar "span") (EApp (EVar "locSpanKey") (EVar "l"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "IdMap.has") (EVar "span")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitVarLocs") "value")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "span")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitOpLocs") "value")))))))
(DFunDef false "numlitReframeLoc" ((PVar "_mctx") (PCon "None")) (EVar "False"))
(DTypeSig false "numlitMismatchMsg" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))
(DFunDef false "numlitMismatchMsg" ((PVar "mctx") (PVar "loc") (PVar "args0")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "typesHere") (EVar "mctx")) (EApp (EApp (EVar "map") (EVar "unqualified")) (EVar "args0")))) (DoExpr (EMatch (EApp (EApp (EVar "numlitCtxKind") (EVar "mctx")) (EVar "loc")) (arm (PCon "Some" (PCon "JoinIf")) () (EBinOp "++" (EBinOp "++" (ELit (LString "`if` branches have different types: Int vs ")) (EApp (EVar "$core.display") (EApp (EVar "ppMonosShared") (EVar "args")))) (ELit (LString "")))) (arm (PCon "Some" (PCon "JoinList")) () (EBinOp "++" (EBinOp "++" (ELit (LString "list elements have different types: Int vs ")) (EApp (EVar "$core.display") (EApp (EVar "ppMonosShared") (EVar "args")))) (ELit (LString "")))) (arm (PCon "Some" (PCon "JoinCons")) () (EBinOp "++" (EBinOp "++" (ELit (LString "`::` head is Int but the list holds ")) (EApp (EVar "$core.display") (EApp (EVar "ppMonosShared") (EVar "args")))) (ELit (LString "")))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "type mismatch: Int literal vs ")) (EApp (EVar "$core.display") (EApp (EVar "ppMonosShared") (EVar "args")))) (ELit (LString ""))))))))
(DTypeSig false "numlitMismatchHint" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))
(DFunDef false "numlitMismatchHint" ((PVar "mctx") (PVar "loc") (PVar "args")) (EMatch (EApp (EApp (EVar "numlitCtxKind") (EVar "mctx")) (EVar "loc")) (arm (PCon "Some" (PCon "JoinElselessIf")) () (EVar "elselessIfHelp")) (arm (PCon "Some" (PCon "JoinAppend")) ((GBool (EApp (EApp (EVar "any") (EApp (EVar "appendsNumber") (EApp (EVar "tconBuiltin") (ELit (LString "Int"))))) (EVar "args")))) (EVar "interpolateHelp")) (arm PWild () (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "literalImportHint") (EVar "mctx")) (EVar "args"))))))
(DTypeSig false "literalImportHint" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "literalImportHint" ((PVar "mctx") (PList (PVar "wanted"))) (EApp (EApp (EVar "andThen") (EApp (EVar "headTyconNameMono") (EVar "wanted"))) (EApp (EApp (EVar "unimportedImplHint") (EVar "mctx")) (ELit (LString "Num")))))
(DFunDef false "literalImportHint" (PWild PWild) (EVar "None"))
(DTypeSig false "numlitCtxKind" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "JoinContext")))))
(DFunDef false "numlitCtxKind" ((PVar "mctx") (PCon "Some" (PVar "l"))) (EApp (EApp (EVar "IdMap.get") (EApp (EVar "locSpanKey") (EVar "l"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitCtxTags") "value")))
(DFunDef false "numlitCtxKind" ((PVar "_mctx") (PCon "None")) (EVar "None"))
(DTypeSig true "registerImplRequires" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "ImplHeadVars") (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyFun (TyApp (TyCon "List") (TyCon "ScopedImplMethod")) (TyCon "Unit")))))))))
(DFunDef false "registerImplRequires" (PWild PWild PWild PWild PWild (PList) PWild) (ELit LUnit))
(DFunDef false "registerImplRequires" ((PVar "mctx") (PVar "ce") (PVar "cur") (PVar "iface") (PVar "head") (PVar "reqs") (PVar "l0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "scoped") (PVar "rest"))) (EBlock (DoLet false false (PVar "mname") (EApp (EVar "implMethodName") (EFieldAccess (EVar "scoped") "simMethod"))) (DoLet false false (PVar "methodArity") (EApp (EApp (EApp (EApp (EApp (EVar "methodDictArityInClassEnv") (EVar "mctx")) (EVar "ce")) (EVar "cur")) (EVar "iface")) (EVar "mname"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "registerReqSlots") (EVar "mctx")) (EFieldAccess (EVar "scoped") "simScope")) (EVar "head")) (EVar "methodArity")) (EVar "reqs"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "l0"))))
(DTypeSig false "methodDictArityInClassEnv" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyCon "Int")))))))
(DFunDef false "methodDictArityInClassEnv" ((PVar "mctx") (PVar "ce") (PVar "cur") (PVar "iface") (PVar "method")) (EMatch (EApp (EApp (EApp (EApp (EVar "ceMethodTyAt") (EVar "iface")) (EVar "method")) (EVar "cur")) (EVar "ce")) (arm (PCon "Some" (PVar "sig")) () (EApp (EVar "listLen") (EApp (EVar "methodLevelConstraints") (EFieldAccess (EVar "sig") "mtType")))) (arm (PCon "None") () (EApp (EApp (EVar "methodDictArityOf") (EVar "mctx")) (EApp (EApp (EVar "methodSlotKey") (EVar "iface")) (EVar "method"))))))
(DTypeSig false "registerReqSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "ImplHeadVars") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyCon "Unit")))))))
(DFunDef false "registerReqSlots" ((PVar "mctx") (PVar "scope") (PVar "head") (PVar "base") (PVar "reqs")) (EApp (EApp (EApp (EApp (EVar "registerSlotPredGivens") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "scope")) (EVar "base")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "requirePredicateSlot") (EVar "mctx")) (EFieldAccess (EVar "head") "vars")) (EFieldAccess (EVar "head") "tvMap"))) (EVar "reqs"))))
(DTypeSig true "requirePredicateSlot" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Require") (TyCon "PredicateSlot"))))))
(DFunDef false "requirePredicateSlot" ((PVar "mctx") (PVar "headSig") (PVar "implTvMap") (PRec "Require" ((rf "requireHead" (PVar "name")) (rf "requireArgs" (PVar "rargs")) (rf "requireOrigin" (PVar "origin"))) false)) (EApp (EApp (EVar "knownPredicateSlot") (ERecordCreate "IfaceRef" ((fa "irName" (EVar "name")) (fa "irOrigin" (EVar "origin"))))) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "headSig")) (EVar "implTvMap"))) (EVar "rargs"))))
(DTypeSig true "registerConstraintRegs" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyCon "Unit"))))
(DFunDef false "registerConstraintRegs" ((PVar "mctx") (PVar "regs")) (EApp (EApp (EVar "each") (ELam ((PVar "reg")) (EApp (EApp (EApp (EApp (EApp (EVar "registerMember") (EVar "mctx")) (EFieldAccess (EVar "reg") "crName")) (EFieldAccess (EVar "reg") "crScope")) (EFieldAccess (EVar "reg") "crIfaceMonos")) (EFieldAccess (EVar "reg") "crArgVecs")))) (EVar "regs")))
(DTypeSig false "setFunConstraintEntry" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyCon "Unit")))))
(DFunDef false "setFunConstraintEntry" ((PVar "mctx") (PVar "m") (PVar "slots")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsRef")) (EBinOp "::" (ETuple (EVar "m") (EVar "slots")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsIdxRef")) (EApp (EApp (EApp (EVar "predicateSlotIndexInsert") (EVar "m")) (EVar "slots")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsIdxRef") "value")))) (DoExpr (EApp (EApp (EApp (EVar "addFunConstraintDeclared") (EFieldAccess (EVar "mctx") "mcCells")) (EVar "m")) (EApp (EVar "CDPLen") (EApp (EVar "listLen") (EVar "slots")))))))
(DTypeSig false "registerMember" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "Unit")))))))
(DFunDef false "registerMember" ((PVar "_mctx") PWild PWild (PList) PWild) (ELit LUnit))
(DFunDef false "registerMember" ((PVar "mctx") (PVar "m") (PVar "scope") (PVar "ifaceMonos") (PVar "argVecs")) (EBlock (DoLet false false (PVar "slots") (EApp (EApp (EVar "declaredPredicateSlots") (EVar "ifaceMonos")) (EVar "argVecs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerSlotPredGivens") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "scope")) (ELit (LInt 0))) (EVar "slots"))) (DoExpr (EApp (EApp (EApp (EVar "setFunConstraintEntry") (EVar "mctx")) (EVar "m")) (EVar "slots")))))
(DTypeSig true "withKnownSupers" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyCon "PredicateSlot")))))
(DFunDef false "withKnownSupers" ((PVar "mctx") (PVar "slots")) (EBinOp "++" (EVar "slots") (EApp (EApp (EVar "flatMap") (ELam ((PVar "s")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "predicateSlotKnownSupers") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "s"))))) (EVar "slots"))))
(DTypeSig true "declaredPredicateSlots" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "PredicateSlot")))))
(DFunDef false "declaredPredicateSlots" ((PVar "preds") (PVar "argVecs")) (EApp (EVar "dedupPredicateSlots") (EApp (EApp (EVar "writtenPredicateSlots") (EVar "preds")) (EVar "argVecs"))))
(DTypeSig false "writtenPredicateSlots" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "PredicateSlot")))))
(DFunDef false "writtenPredicateSlots" ((PList) PWild) (EListLit))
(DFunDef false "writtenPredicateSlots" ((PCons (PTuple (PVar "iface") (PVar "monos")) (PVar "rest")) (PVar "argVecs")) (EBlock (DoLet false false (PTuple (PVar "args") (PVar "argRest")) (EMatch (EVar "argVecs") (arm (PList) () (ETuple (EVar "PSArgsUnknown") (EListLit))) (arm (PCons (PVar "v") (PVar "vs")) () (ETuple (EApp (EVar "PSArgsKnown") (EVar "v")) (EVar "vs"))))) (DoLet false false (PVar "ids") (EApp (EVar "sigTvarIds") (EVar "monos"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "monos")) (EApp (EVar "isEmptyL") (EVar "ids"))) (EApp (EApp (EVar "writtenPredicateSlots") (EVar "rest")) (EVar "argRest")) (EBinOp "::" (ERecordCreate "PredicateSlot" ((fa "psIface" (EVar "iface")) (fa "psArgs" (EVar "args")) (fa "psBoundIds" (EVar "ids")))) (EApp (EApp (EVar "writtenPredicateSlots") (EVar "rest")) (EVar "argRest")))))))
(DTypeSig true "registerInferredConstraints" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "PredAt")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "ScopedScheme")) (TyCon "Unit"))))))
(DFunDef false "registerInferredConstraints" ((PVar "mctx") (PVar "callObls") (PVar "addedObls") (PVar "xs0")) (ELetGroup ((lgb "predsOver" (clause () (EApp (EApp (EApp (EVar "goalPredsOver") (EVar "mctx")) (EVar "callObls")) (EVar "addedObls")))) (lgb "slotsOver" (clause () (EApp (EVar "oncePerVars") (ELam ((PVar "boundIds")) (EBlock (DoLet false false (PVar "preds") (EApp (EVar "predsOver") (EVar "boundIds"))) (DoExpr (EApp (EVar "inferredPredicateSlots") (EBinOp "++" (EApp (EApp (EVar "directInferredPreds") (EVar "boundIds")) (EVar "preds")) (EApp (EApp (EApp (EVar "residualInferredPreds") (EVar "mctx")) (EVar "boundIds")) (EVar "preds")))))))))) (lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "scoped") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "maybeInferConstraint") (EVar "mctx")) (EVar "slotsOver")) (EFieldAccess (EVar "scoped") "ssName")) (EFieldAccess (EVar "scoped") "ssScope")) (EFieldAccess (EVar "scoped") "ssScheme"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "maybeInferConstraint" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Scheme") (TyCon "Unit")))))))
(DFunDef false "maybeInferConstraint" ((PVar "mctx") (PVar "slotsOver") (PVar "m") (PVar "scope") (PVar "sch")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "m")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "dictEligibleSetRef") "value"))) (ELit LUnit) (EIf (EApp (EApp (EVar "omHasKey") (EVar "m")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigNameSetRef") "value")) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "registerInferredFor") (EVar "mctx")) (EVar "m")) (EVar "scope")) (EApp (EVar "slotsOver") (EApp (EVar "schemeIds") (EVar "sch")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "registerInferredFor" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyCon "Unit"))))))
(DFunDef false "registerInferredFor" ((PVar "mctx") (PVar "m") (PVar "scope") (PVar "slots")) (EIf (EApp (EVar "isEmptyL") (EVar "slots")) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EApp (EVar "setFunConstraintEntry") (EVar "mctx")) (EVar "m")) (EVar "slots"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerSlotPredGivens") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "scope")) (ELit (LInt 0))) (EVar "slots"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "promotedRef")) (EBinOp "::" (EVar "m") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "promotedRef") "value")))))))
(DTypeSig false "inferredPredicateSlots" (TyFun (TyApp (TyCon "List") (TyCon "ResidualPred")) (TyApp (TyCon "List") (TyCon "PredicateSlot"))))
(DFunDef false "inferredPredicateSlots" ((PVar "vecs")) (EApp (EApp (EVar "map") (EApp (EVar "predicateSlotFromExpanded") (EVar "omEmpty"))) (EApp (EVar "dedupSlotVecs") (EApp (EApp (EVar "flatMap") (EVar "inferredPredicatePair")) (EVar "vecs")))))
(DTypeSig false "inferredPredicatePair" (TyFun (TyCon "ResidualPred") (TyApp (TyCon "List") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "inferredPredicatePair" ((PVar "p")) (EMatch (EFieldAccess (EVar "p") "ids") (arm (PCons (PVar "lead") PWild) ((GBool (EBinOp "/=" (EFieldAccess (EFieldAccess (EVar "p") "iface") "irName") (ELit (LString ""))))) (EListLit (ETuple (ERecordCreate "CSlot" ((fa "csIface" (EFieldAccess (EVar "p") "iface")) (fa "csId" (EVar "lead")))) (EFieldAccess (EVar "p") "args")))) (arm PWild () (EListLit))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_solve") ((mem "builtinClassPresent" false) (mem "givenReachable" false) (mem "goalDefersOpenWorld" false) (mem "goalWindowOf" false) (mem "methodReturnAmbiguousWithoutGiven" false) (mem "methodReturnResolutionValid" false) (mem "methodReturnWanted" false) (mem "noteMethodReturnTrace" false) (mem "noteWalkGoalJudged" false) (mem "pushLocalDictApp" false) (mem "reqToObligation" false) (mem "solveExactReturnOnce" false) (mem "uOblArgs" false) (mem "walkGoalJudged" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "helpText" false) (mem "unqualified" false) (mem "ambiguousImplMsg" false) (mem "constraintElsewhereHelp" false) (mem "elselessIfHelp" false) (mem "appendsNumber" false) (mem "interpolateHelp" false))))
(DUse false (UseGroup ("types" "tc_goals") ((mem "MethodInstantiationSubst" true) (mem "Provenance" true) (mem "OblProjection" true) (mem "UObligation" true) (mem "MethodReturnRequest" false) (mem "MethodReturnResolution" false) (mem "Predicate" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "addFunConstraintDeclared" false) (mem "LocalAbs" true) (mem "SiteCtx" true) (mem "GraphCtx" false) (mem "ModuleCtx" false) (mem "siteFor" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "unimportedImplHint" false) (mem "pushTypeErrorOncePerExpr" false) (mem "recordOncePerHelp" false) (mem "recordOncePerSite" false) (mem "typesHere" false) (mem "ifaceLabelHere" false) (mem "pushAmbiguityAt" false) (mem "pushNoImplError" false) (mem "pushNoImplErrorHelp" false))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "PredicateSlotArgs" true) (mem "CDeclaredPrefix" true) (mem "CSlot" true) (mem "PredicateSlot" true) (mem "GivenProvenance" true))))
(DUse false (UseGroup ("types" "tc_class_env") ((mem "ceMethodTyAt" false))))
(DUse false (UseGroup ("types" "tc_trace") ((mem "NumericPredicateTraceStage" true) (mem "MethodReturnTraceStage" true))))
(DUse false (UseGroup ("types" "tc_solve_entail") ((mem "determinedGoalInstance" false) (mem "goalCandidates" false) (mem "goalRows" false) (mem "noteNumericPredicateTrace" false) (mem "reqWalkEnter" false) (mem "reqWalkGoals" false) (mem "reqWalkStart" false) (mem "findMatchingImplReqsU" false) (mem "selectableHead" false) (mem "goalsClosed" false) (mem "goalIsProjection" false) (mem "heldRowReqs" false) (mem "headScopeAt" false) (mem "reportHeadQualifiers" false) (mem "reportHeadRowsDiffer" false) (mem "reportHeadDiffers" false) (mem "rowsCouldAgree" false) (mem "settleGoalQualifiers" false) (mem "implMatchesU" false) (mem "univConcreteBucket" false) (mem "univHeadless" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "SigVars" false) (mem "BuiltinClass" true) (mem "ClassEnv" false) (mem "ImplRow" true) (mem "ImplUniverse" false) (mem "MethodEntry" true) (mem "MethodTy" true))))
(DUse false (UseGroup ("types" "tc_method_env") ((mem "methodSlotKey" false))))
(DUse false (UseGroup ("types" "tc_boundary_goals") ((mem "GoalBoundary" true) (mem "GoalWindow" false) (mem "NumBoundaryDisposition" true) (mem "AnnotatedGoal" true) (mem "HeldWrittenGoal" true) (mem "ArmedGuard" true) (mem "NumGuard" true) (mem "DeclaringBinder" true) (mem "WrittenContext" true) (mem "NumBoundary" true) (mem "UnusedGoal" true))))
(DUse false (UseGroup ("types" "tc_decls_types") ((mem "fromAstTypeE" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "currentScopeStore" false) (mem "renderEvidenceBinder" false) (mem "wWindow" false))))
(DUse false (UseGroup ("types" "tc_goal_preds") ((mem "PredAt" true) (mem "goalPredsOver" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "headTyconNameMono" false) (mem "idSetInsertAll" false) (mem "locSpanKey" false) (mem "allConcreteHeads" false) (mem "cohApply" false) (mem "dedupI" false) (mem "headTyconMono" false) (mem "matchTyMono" false) (mem "monoTyvarIds" false) (mem "monoUnboundIds" false) (mem "monoVarCells" false) (mem "monoVectorClosed" false) (mem "oncePerVars" false) (mem "schemeIds" false) (mem "schemeMono" false) (mem "sigCellsOf" false) (mem "spineHeadMono" false) (mem "substMono" false) (mem "tconBuiltin" false) (mem "tyvarId" false) (mem "sigTvarIds" false) (mem "oblArgKey" false) (mem "unrigidSig" false) (mem "isUnboundTvar" false))))
(DUse false (UseGroup ("types" "tc_residual") ((mem "predsLeftOver" false) (mem "reqWalkReported" false) (mem "superGoalsEntered" false) (mem "reqObligationsFor" false) (mem "directInferredPreds" false) (mem "residualInferredPreds" false) (mem "ResidualPred" true))))
(DUse false (UseGroup ("types" "tc_bodies") ((mem "ConstraintReg" false) (mem "ScopedImplMethod" false))))
(DUse false (UseGroup ("types" "tc_impl_env") ((mem "ieRowTys" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "builtinIfaceRef" false) (mem "oblIfaceKey" false) (mem "sameIfaceDecl" false))))
(DUse false (UseGroup ("types" "tc_undetermined") ((mem "goalIsAmbiguous" false) (mem "reportRefusedGoal" false) (mem "undeterminedGoalExempt" false) (mem "reportUndeterminedGoal" false) (mem "reportUndeterminedNoImpl" false) (mem "verdictReach" false))))
(DUse false (UseGroup ("types" "tc_held") ((mem "JoinContext" true))))
(DUse false (UseGroup ("types" "tc_slot_tables") ((mem "FunSlotTable" false) (mem "funSlotRowsNamed" false) (mem "funSlotTableAfterModule" false) (mem "predicateSlotIndexInsert" false) (mem "predicateSlotIndexOf" false) (mem "predicateSlotIndexOwn" false) (mem "predicateSlotIndexOwnRows" false) (mem "predicateSlotRowWithoutArgs" false) (mem "predicateSlotSeed" false) (mem "PredicateSlotSeed" true))))
(DUse false (UseGroup ("types" "tc_decls") ((mem "ImplHeadVars" true) (mem "methodDictArityOf" false))))
(DUse false (UseGroup ("types" "tc_bindings") ((mem "ScopedScheme" false))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "isPoisoned" false) (mem "poisonVars" false))))
(DUse false (UseGroup ("types" "tc_walks") ((mem "HeadScope" true) (mem "HeadUse" true) (mem "GoalReach" true) (mem "ReqWalk" false) (mem "ReqStep" true) (mem "SuperGoalEntry" true))))
(DUse false (UseGroup ("types" "tc_solve_givens") ((mem "annotatedTypesAt" false) (mem "contextVectorsAt" false) (mem "knownPredicateSlot" false) (mem "givenAtOtherIndex" false) (mem "goalGivenAt" false) (mem "predicateSlotKnownArgs" false) (mem "predicateSlotKnownSupers" false) (mem "registerSlotPredGivens" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "publish") ((mem "Behind" true) (mem "Clash" true) (mem "TcDiag" true) (mem "frozenClash" false))))
(DUse false (UseGroup ("types" "solver_contract") ((mem "SolverOutcome" true) (mem "SolverFailure" true) (mem "ClassPredicate" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "methodLevelConstraints" false) (mem "Loc" true) (mem "Require" true) (mem "implMethodName" false) (mem "orElseLoc" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "SolverEvidence" true) (mem "PrerequisiteEvidence" true) (mem "ScopeId" true))))
(DUse false (UseGroup ("types" "repr") ((mem "Tyvar" true) (mem "IfaceRef" true) (mem "Mono" true) (mem "Scheme" true) (mem "normalize" false) (mem "ppMonosShared" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omDelete" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "dedupBy" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "lenKey" false) (mem "listLen" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "lookup" false) (mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("types" "registry") ((mem "regKeyOfTab" false) (mem "regKeyRender" false))))
(DUse false (UseAlias ("types" "scopes") "Scopes"))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig false "predicateSlotView" (TyFun (TyCon "PredicateSlot") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "predicateSlotView" ((PVar "s")) (EMatch (EFieldAccess (EVar "s") "psBoundIds") (arm (PList) () (ETuple (ERecordCreate "CSlot" ((fa "csIface" (EFieldAccess (EVar "s") "psIface")) (fa "csId" (ELit (LInt 0))))) (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EVar "s") "psArgs")))) (arm (PCons (PVar "id") PWild) () (ETuple (ERecordCreate "CSlot" ((fa "csIface" (EFieldAccess (EVar "s") "psIface")) (fa "csId" (EVar "id")))) (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EVar "s") "psArgs"))))))
(DTypeSig false "numericPredicateTraceOn" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Unit") (TyCon "Bool"))))
(DFunDef false "numericPredicateTraceOn" ((PVar "gctx") PWild) (EMatch (EFieldAccess (EVar "gctx") "trace") (arm (PCon "Some" (PVar "sink")) () (EFieldAccess (EVar "sink") "tsNumericPredicateEnabled")) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "registerLocalAbs" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Scheme") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (TyCon "Unit")))))))
(DFunDef false "registerLocalAbs" ((PVar "mctx") (PVar "name") (PVar "lscope") (PVar "sch") (PVar "slotsOver")) (EBlock (DoLet false false (PVar "boundIds") (EApp (EVar "schemeIds") (EVar "sch"))) (DoLet false false (PVar "slots") (EIf (EApp (EVar "isEmptyL") (EVar "boundIds")) (EListLit) (EApp (EVar "slotsOver") (EVar "boundIds")))) (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "localAbs")) (DoLet false false (PVar "recOccs") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "st") "lasRecOccs") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "lasRecOccs")) (EApp (EApp (EVar "omDelete") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "st") "lasRecOccs") "value")))) (DoExpr (EMatch (EVar "slots") (arm (PList) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "lasBinders")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "None")) (EFieldAccess (EFieldAccess (EVar "st") "lasBinders") "value")))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "registerSlotPredGivens") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "lscope")) (ELit (LInt 0))) (EVar "slots"))) (DoLet false false (PVar "la") (ERecordCreate "LocalAbs" ((fa "laScope" (EVar "lscope")) (fa "laSlots" (EVar "slots")) (fa "laParams" (EApp (EApp (EApp (EApp (EVar "localAbsParams") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "lscope")) (ELit (LInt 0))) (EVar "slots")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "lasBinders")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EVar "Some") (EVar "la"))) (EFieldAccess (EFieldAccess (EVar "st") "lasBinders") "value")))) (DoLet false false (PVar "bindersOwn") (ERecordCreate "MethodInstantiationSubst" ((fa "misTypeSubst" (EListLit)) (fa "misEffectSubst" (EListLit)) (fa "misAuthSubst" (EListLit))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "ev") (PVar "scope") (PVar "at"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushLocalDictApp") (EVar "mctx")) (EVar "name")) (EVar "ev")) (EVar "la")) (EVar "bindersOwn")) (EVar "scope")) (EVar "at")) (EApp (EVar "schemeMono") (EVar "sch"))))) (EVar "recOccs")))))))))
(DTypeSig true "localAbsSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "PredicateSlot")))))))
(DFunDef false "localAbsSlots" ((PVar "mctx") (PVar "oblN0") (PVar "callN0") (PVar "boundIds")) (EApp (EVar "inferredPredicateSlots") (EApp (EApp (EApp (EApp (EVar "predsLeftOver") (EVar "mctx")) (EVar "boundIds")) (EVar "oblN0")) (EVar "callN0"))))
(DTypeSig false "localAbsParams" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "localAbsParams" ((PVar "gctx") (PVar "lscope") (PVar "i0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "i") (PCons PWild (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "renderEvidenceBinder") (EVar "gctx")) (EApp (EApp (EVar "Scopes.binderAt") (EVar "lscope")) (EVar "i"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "xs0"))))
(DTypeSig true "setFunPredicateSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyCon "Unit"))))
(DFunDef false "setFunPredicateSlots" ((PVar "mctx") (PVar "table")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsRef")) (EVar "table"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsIdxRef")) (EApp (EVar "predicateSlotIndexOf") (EVar "table"))))))
(DTypeSig true "setModulePredicateSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "FunSlotTable") (TyCon "Unit"))))))
(DFunDef false "setModulePredicateSlots" ((PVar "mctx") (PVar "own") (PVar "masked") (PVar "base")) (EBlock (DoLet false false (PVar "seed") (EApp (EApp (EApp (EVar "predicateSlotSeed") (EVar "own")) (EVar "masked")) (EVar "base"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsRef")) (EFieldAccess (EVar "seed") "pssRows"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsIdxRef")) (EFieldAccess (EVar "seed") "pssIndex")))))
(DTypeSig true "funSlotTableAfterPass" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "FunSlotTable") (TyCon "FunSlotTable")))))
(DFunDef false "funSlotTableAfterPass" ((PVar "mctx") (PVar "declared") (PVar "base")) (EBlock (DoLet false false (PVar "idx") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsIdxRef") "value")) (DoLet false false (PVar "rows") (EApp (EApp (EVar "stripFront") (EApp (EVar "predicateSlotIndexOwnRows") (EVar "idx"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsRef") "value"))) (DoLet false false (PVar "restored") (EApp (EApp (EVar "funSlotRowsNamed") (EVar "declared")) (EVar "base"))) (DoExpr (EApp (EApp (EApp (EVar "funSlotTableAfterModule") (EIf (EApp (EVar "isEmptyL") (EVar "restored")) (EVar "rows") (EBinOp "++" (EVar "rows") (EVar "restored")))) (EApp (EVar "predicateSlotIndexOwn") (EVar "idx"))) (EVar "base")))))
(DTypeSig false "stripFront" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))))
(DFunDef false "stripFront" (PWild (PList)) (EListLit))
(DFunDef false "stripFront" ((PVar "n") (PCons (PVar "e") (PVar "rest"))) (EIf (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "::" (EApp (EVar "predicateSlotRowWithoutArgs") (EVar "e")) (EApp (EApp (EVar "stripFront") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest"))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "e") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "dedupPredicateSlots" (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyCon "PredicateSlot"))))
(DFunDef false "dedupPredicateSlots" ((PVar "slots")) (EApp (EApp (EVar "dedupBy") (ELam ((PVar "s")) (EApp (EVar "cslotVecKey") (EApp (EVar "predicateSlotView") (EVar "s"))))) (EVar "slots")))
(DTypeSig false "predicateSlotFromExpanded" (TyFun (TyApp (TyCon "OrdMap") (TyCon "PredicateSlot")) (TyFun (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "PredicateSlot"))))
(DFunDef false "predicateSlotFromExpanded" ((PVar "idx") (PVar "pair")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "cslotVecKey") (EVar "pair"))) (EVar "idx")) (arm (PCon "Some" (PVar "s")) () (EVar "s")) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "slot") (PVar "args")) (EVar "pair")) (DoExpr (ERecordCreate "PredicateSlot" ((fa "psIface" (EFieldAccess (EVar "slot") "csIface")) (fa "psArgs" (EApp (EVar "PSArgsKnown") (EVar "args"))) (fa "psBoundIds" (EApp (EVar "dedupI") (EBinOp "::" (EFieldAccess (EVar "slot") "csId") (EApp (EApp (EDictApp "flatMap") (EVar "monoTyvarIds")) (EVar "args"))))))))))))
(DTypeSig false "dedupSlotVecs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono")))) (TyApp (TyCon "List") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "dedupSlotVecs" ((PVar "xs")) (EApp (EApp (EVar "dedupBy") (EVar "cslotVecKey")) (EVar "xs")))
(DTypeSig false "cslotKey" (TyFun (TyCon "CSlot") (TyCon "String")))
(DFunDef false "cslotKey" ((PVar "s")) (EBinOp "++" (EApp (EVar "lenKey") (EApp (EVar "regKeyRender") (EApp (EVar "regKeyOfTab") (EApp (EVar "oblIfaceKey") (EFieldAccess (EVar "s") "csIface"))))) (EApp (EVar "intToString") (EFieldAccess (EVar "s") "csId"))))
(DTypeSig false "cslotVecKey" (TyFun (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "String")))
(DFunDef false "cslotVecKey" ((PTuple (PVar "s") (PVar "vec"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "cslotKey") (EVar "s")))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EMethodRef "map") (EVar "oblArgKey")) (EVar "vec"))))) (ELit (LString ""))))
(DTypeSig false "bucketRecvMatch" (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "bucketRecvMatch" ((PList) PWild) (EVar "False"))
(DFunDef false "bucketRecvMatch" ((PCons (PCon "ImplRow" PWild PWild PWild (PVar "tys") PWild PWild PWild) (PVar "rest")) (PVar "dm")) (EMatch (EVar "tys") (arm (PCons (PVar "recv") PWild) () (EMatch (EApp (EApp (EVar "matchTyMono") (EVar "recv")) (EVar "dm")) (arm (PCon "Some" PWild) () (EVar "True")) (arm (PCon "None") () (EApp (EApp (EVar "bucketRecvMatch") (EVar "rest")) (EVar "dm"))))) (arm (PList) () (EApp (EApp (EVar "bucketRecvMatch") (EVar "rest")) (EVar "dm")))))
(DTypeSig true "checkCallObligationsU" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "ImplUniverse") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit"))))))
(DFunDef false "checkCallObligationsU" ((PVar "mctx") (PVar "deferNonGround") (PVar "univ") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "o") (PVar "rest"))) (EBlock (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (DoLet false false (PVar "occs") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))) (DoLet false false (PVar "loc") (EFieldAccess (EVar "o") "loc")) (DoExpr (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpExactReturn" (PVar "request")) () (EBlock (DoExpr (EIf (EApp (EApp (EVar "methodReturnAmbiguousWithoutGiven") (EVar "mctx")) (EVar "request")) (EApp (EApp (EApp (EApp (EVar "pushAmbiguityAt") (EVar "mctx")) (EVar "None")) (EVar "loc")) (EApp (EVar "ambiguousImplMsg") (EFieldAccess (EFieldAccess (EVar "request") "mrrIface") "irName"))) (EMatch (EApp (EApp (EVar "methodReturnWanted") (EVar "mctx")) (EVar "request")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EVar "consumeExactReturnOutcome") (EVar "mctx")) (EVar "univ")) (EVar "request")) (EApp (EApp (EVar "solveExactReturnOnce") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "request")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "checkOneCallObligation") (EVar "mctx")) (EVar "deferNonGround")) (EVar "univ")) (EApp (EApp (EApp (EVar "PredAt") (EVar "iface")) (EVar "occs")) (EVar "loc"))) (EFieldAccess (EVar "o") "uoScope")))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "noteMethodReturnTrace") (EVar "mctx")) (EVar "MRTChecked")) (EVar "request")) (EVar "None")) (EListLit))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EVar "checkOneCallObligation") (EVar "mctx")) (EVar "deferNonGround")) (EVar "univ")) (EApp (EApp (EApp (EVar "PredAt") (EVar "iface")) (EVar "occs")) (EVar "loc"))) (EFieldAccess (EVar "o") "uoScope"))))) (DoExpr (EApp (EApp (EApp (EVar "noteNumericObligationChecked") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")) (EVar "occs"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "consumeExactReturnOutcome" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "MethodReturnRequest") (TyFun (TyCon "MethodReturnResolution") (TyCon "Unit"))))))
(DFunDef false "consumeExactReturnOutcome" ((PVar "mctx") (PVar "univ") (PVar "request") (PVar "resolution")) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "methodReturnResolutionValid") (EVar "mctx")) (EVar "request")) (EVar "resolution"))) (EApp (EVar "panic") (ELit (LString "ordinary return solver outcome failed validation"))) (EMatch (EFieldAccess (EVar "resolution") "mrrOutcome") (arm (PCon "Solved" (POr (PCon "GivenEvidence" PWild) (PCon "SuperclassEvidence" PWild PWild))) () (ELit LUnit)) (arm (PCon "Solved" (PCon "InstanceEvidence" PWild PWild (PVar "prerequisites") PWild)) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "reportSelectedHeadRows") (EApp (EVar "siteFor") (EVar "mctx"))) (EFieldAccess (EVar "request") "mrrLoc")) (EFieldAccess (EFieldAccess (EVar "resolution") "mrrWanted") "predicate")) (EFieldAccess (EVar "resolution") "mrrSelectedRow"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "checkSelectedReqs") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "univ")) (ERecordCreate "PredAt" ((fa "iface" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "resolution") "mrrWanted") "predicate") "predicateInterface")) (fa "args" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "resolution") "mrrWanted") "predicate") "predicateArguments")) (fa "loc" (EFieldAccess (EVar "request") "mrrLoc"))))) (EFieldAccess (EVar "request") "mrrScope")) (EApp (EApp (EMethodRef "map") (EVar "prerequisiteObligation")) (EVar "prerequisites")))))) (arm (PCon "Deferred" PWild PWild) () (ELit LUnit)) (arm (PCon "Insoluble" (PVar "wanted") (PCon "MissingInstance")) () (EBlock (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "wanted") "predicate") "predicateInterface")) (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EFieldAccess (EFieldAccess (EVar "wanted") "predicate") "predicateArguments"))) (DoLet false false (PVar "goal") (EApp (EApp (EApp (EVar "PredAt") (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "request") "mrrLoc"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "goalIsAmbiguous") (EVar "mctx")) (EVar "goal")) (EFieldAccess (EVar "request") "mrrScope")) (EApp (EApp (EApp (EVar "reportRefusedGoal") (EVar "mctx")) (EVar "goal")) (EFieldAccess (EVar "request") "mrrScope")) (EMatch (EApp (EApp (EApp (EVar "statedElsewhere") (EVar "mctx")) (EFieldAccess (EVar "request") "mrrScope")) (EListLit (ETuple (EVar "iface") (EVar "args")))) (arm (PCon "Some" (PVar "help")) () (EApp (EApp (EApp (EApp (EApp (EVar "pushNoImplErrorHelp") (EVar "mctx")) (EVar "iface")) (EFieldAccess (EVar "request") "mrrLoc")) (EVar "args")) (EVar "help"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "pushNoImplError") (EVar "mctx")) (EVar "iface")) (EFieldAccess (EVar "request") "mrrLoc")) (EVar "args")))))))) (arm (PCon "Insoluble" PWild (PCon "AmbiguousInstances" PWild)) () (EApp (EVar "panic") (ELit (LString "ordinary return solver produced an unrendered ambiguity")))) (arm (PCon "Insoluble" PWild (PCon "ResolutionCycle" PWild)) () (EApp (EVar "panic") (ELit (LString "ordinary return solver produced an unrendered cycle")))))))
(DTypeSig false "reportSelectedHeadRows" (TyFun (TyCon "SiteCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ClassPredicate") (TyFun (TyApp (TyCon "Option") (TyCon "ImplRow")) (TyCon "Unit"))))))
(DFunDef false "reportSelectedHeadRows" ((PVar "_sx") PWild PWild (PCon "None")) (ELit LUnit))
(DFunDef false "reportSelectedHeadRows" ((PVar "sx") (PVar "loc") (PVar "wanted") (PCon "Some" (PVar "row"))) (EApp (EApp (EApp (EApp (EApp (EVar "holdRowHead") (EVar "sx")) (EVar "loc")) (EFieldAccess (EVar "wanted") "predicateInterface")) (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EFieldAccess (EVar "wanted") "predicateArguments"))) (EVar "row")))
(DTypeSig false "holdRowHead" (TyFun (TyCon "SiteCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyCon "Unit")))))))
(DFunDef false "holdRowHead" ((PVar "sx") (PVar "loc") (PVar "iface") (PVar "args") (PVar "row")) (EMatch (EApp (EApp (EApp (EVar "headScopeAt") (EFieldAccess (EVar "sx") "sxModule")) (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "args")) (arm (PCon "HeadRowsDiffer") () (EApp (EApp (EApp (EApp (EVar "reportHeadRowsDiffer") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (EVar "iface")) (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "args"))) (arm (PCon "HeadHolds" (PVar "subst")) () (EApp (EApp (EApp (EApp (EApp (EVar "reportHeadQualifiers") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (EVar "iface")) (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "subst")) (EVar "args"))) (arm (PCon "HeadShapeDiffers") () (ELit LUnit))))
(DTypeSig true "settleScopeQualifiers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "settleScopeQualifiers" ((PVar "mctx") (PVar "implMark") (PVar "oblMark")) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "settleObligationQualifiers") (EVar "mctx"))) (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "implMark")))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "settleObligationQualifiers") (EVar "mctx"))) (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EVar "oblMark"))))))
(DTypeSig false "settleObligationQualifiers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "UObligation") (TyCon "Unit"))))
(DFunDef false "settleObligationQualifiers" ((PVar "mctx") (PVar "o")) (EApp (EApp (EApp (EApp (EVar "settleGoalQualifiers") (ERecordUpdate (EApp (EVar "siteFor") (EVar "mctx")) ((fa "sxSite" (EFieldAccess (EVar "o") "loc"))))) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))))
(DTypeSig false "checkSelectedReqs" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "PredAt") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyCon "Unit")))))))
(DFunDef false "checkSelectedReqs" ((PVar "sx") (PVar "univ") (PAs "goal" (PCon "PredAt" (PVar "iface") (PVar "args") (PVar "loc"))) (PVar "scope") (PVar "reqs")) (EBlock (DoLet false false (PVar "start") (EApp (EVar "reqWalkStart") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EFieldAccess (EVar "sx") "sxModule")) (EVar "loc")) (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "start")) (EVar "iface")) (EVar "args"))) (arm (PCon "Some" (PVar "entered")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "checkReqObligations") (EApp (EApp (EApp (EApp (EVar "ReqSite") (EVar "sx")) (EVar "univ")) (EVar "entered")) (EVar "scope"))) (EVar "loc")) (EVar "reqs"))) (DoExpr (EApp (EApp (EVar "checkSuperGoalReqs") (EApp (EApp (EApp (EApp (EVar "ReqSite") (EVar "sx")) (EVar "univ")) (EVar "start")) (EVar "scope"))) (EVar "goal"))))) (arm (PCon "None") () (ELit LUnit))))))
(DTypeSig false "prerequisiteObligation" (TyFun (TyCon "PrerequisiteEvidence") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "prerequisiteObligation" ((PVar "prerequisite")) (ETuple (EFieldAccess (EVar "prerequisite") "prerequisiteInterface") (EFieldAccess (EVar "prerequisite") "prerequisiteArguments")))
(DTypeSig false "noteNumericObligationChecked" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))
(DFunDef false "noteNumericObligationChecked" ((PVar "gctx") (PVar "o") (PVar "occs")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "numericPredicateTraceOn") (EVar "gctx")) (ELit LUnit))) (ELit LUnit) (EMatch (ETuple (EFieldAccess (EVar "o") "prov") (EFieldAccess (EVar "o") "oblProj")) (arm (PTuple PWild (PCon "OpNumLit" PWild)) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteNumericPredicateTrace") (EVar "gctx")) (EVar "NPTChecked")) (ERecordCreate "ClassPredicate" ((fa "predicateInterface" (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (fa "predicateArguments" (EFieldAccess (EFieldAccess (EVar "o") "pred") "args"))))) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EVar "o") "loc")) (EVar "None")) (EVar "None")) (EListLit))) (arm (PTuple (PCon "POperator") PWild) () (EBlock (DoLet false false (PVar "predicate") (ERecordCreate "ClassPredicate" ((fa "predicateInterface" (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (fa "predicateArguments" (EVar "occs"))))) (DoExpr (EIf (EApp (EApp (EVar "sameIfaceDecl") (EFieldAccess (EVar "predicate") "predicateInterface")) (EApp (EApp (EVar "builtinIfaceRef") (EVar "gctx")) (EVar "BNum"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteNumericPredicateTrace") (EVar "gctx")) (EVar "NPTChecked")) (EVar "predicate")) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EVar "o") "loc")) (EVar "None")) (EVar "None")) (EListLit)) (ELit LUnit))))) (arm PWild () (ELit LUnit)))))
(DTypeSig false "checkOneCallObligation" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "PredAt") (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))
(DFunDef false "checkOneCallObligation" ((PVar "mctx") (PVar "deferNonGround") (PVar "univ") (PCon "PredAt" (PVar "iface") (PVar "occs") (PVar "loc")) (PVar "scope")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EVar "occs"))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "args")) (ELit LUnit) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "Num"))) (EApp (EApp (EVar "anyList") (EVar "numUnimplementableHead")) (EVar "args"))) (EApp (EApp (EApp (EApp (EVar "pushNoImplError") (EVar "mctx")) (EVar "iface")) (EVar "loc")) (EVar "args")) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "Num"))) (EApp (EVar "not") (EApp (EApp (EVar "builtinClassPresent") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "BNum")))) (ELit LUnit) (EIf (EApp (EApp (EApp (EApp (EVar "goalGivenAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args")) (EVar "scope")) (ELit LUnit) (EApp (EApp (EApp (EApp (EApp (EVar "checkUngivenCall") (EVar "mctx")) (EVar "deferNonGround")) (EVar "univ")) (EApp (EApp (EApp (EVar "PredAt") (EVar "iface")) (EVar "args")) (EVar "loc"))) (EVar "scope")))))))))
(DTypeSig false "checkUngivenCall" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "PredAt") (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))
(DFunDef false "checkUngivenCall" ((PVar "mctx") (PVar "deferNonGround") (PVar "univ") (PAs "goal" (PCon "PredAt" (PVar "iface") (PVar "args") PWild)) (PVar "scope")) (EIf (EApp (EVar "not") (EApp (EVar "allConcreteHeads") (EVar "args"))) (EBlock (DoExpr (EIf (EApp (EVar "not") (EVar "deferNonGround")) (EApp (EApp (EApp (EVar "checkUndeterminedObligations") (EVar "mctx")) (EVar "goal")) (EVar "scope")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "holdReducedGoal") (EApp (EApp (EApp (EApp (EVar "ReqSite") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "univ")) (EApp (EVar "reqWalkStart") (EFieldAccess (EVar "mctx") "mcGraph"))) (EVar "scope"))) (EVar "goal")))) (EMatch (EApp (EApp (EApp (EVar "oblCallVerdict") (EVar "univ")) (EVar "iface")) (EVar "args")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PCon "True")) () (EApp (EApp (EVar "checkNestedReqs") (EApp (EApp (EApp (EApp (EVar "ReqSite") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "univ")) (EApp (EVar "reqWalkStart") (EFieldAccess (EVar "mctx") "mcGraph"))) (EVar "scope"))) (EVar "goal"))) (arm (PCon "Some" (PCon "False")) () (EApp (EApp (EApp (EVar "checkOneCallObligationNoImpl") (EVar "mctx")) (EVar "goal")) (EVar "scope"))))))
(DTypeSig false "checkOneCallObligationNoImpl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "PredAt") (TyFun (TyCon "ScopeId") (TyCon "Unit")))))
(DFunDef false "checkOneCallObligationNoImpl" ((PVar "mctx") (PAs "goal" (PCon "PredAt" (PVar "iface") (PVar "args") (PVar "loc"))) (PVar "scope")) (EIf (EApp (EApp (EApp (EApp (EVar "goalDefersOpenWorld") (EVar "mctx")) (EVar "scope")) (EVar "iface")) (EVar "args")) (ELit LUnit) (EIf (EApp (EApp (EDictApp "any") (EApp (EVar "isPoisoned") (EVar "mctx"))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (ELit LUnit) (EIf (EApp (EApp (EApp (EVar "goalIsAmbiguous") (EVar "mctx")) (EVar "goal")) (EVar "scope")) (EApp (EApp (EApp (EVar "reportRefusedGoal") (EVar "mctx")) (EVar "goal")) (EVar "scope")) (EMatch (EApp (EApp (EApp (EVar "statedElsewhere") (EVar "mctx")) (EVar "scope")) (EListLit (ETuple (EVar "iface") (EVar "args")))) (arm (PCon "Some" (PVar "help")) ((GBool (EApp (EVar "not") (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "Num"))) (EApp (EApp (EVar "numlitReframeLoc") (EVar "mctx")) (EVar "loc")))))) (EApp (EApp (EApp (EApp (EApp (EVar "pushNoImplErrorHelp") (EVar "mctx")) (EVar "iface")) (EVar "loc")) (EVar "args")) (EVar "help"))) (arm PWild () (EApp (EApp (EVar "reportNumOrNoImpl") (EVar "mctx")) (EVar "goal"))))))))
(DTypeSig false "statedElsewhere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "statedElsewhere" ((PVar "mctx") (PVar "scope") (PVar "goals")) (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "iface") (PVar "args"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "stated")) (EApp (EApp (EApp (EVar "constraintElsewhereHelp") (EApp (EApp (EVar "ifaceLabelHere") (EVar "mctx")) (EVar "iface"))) (EVar "stated")) (EVar "args")))) (EApp (EApp (EApp (EApp (EVar "givenAtOtherIndex") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args")) (EVar "scope"))))) (EVar "goals")))
(DTypeSig false "oblCallVerdict" (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Bool"))))))
(DFunDef false "oblCallVerdict" ((PVar "univ") (PVar "iface") (PList (PVar "a0"))) (EBlock (DoLet false false (PVar "cb") (EApp (EApp (EApp (EVar "univConcreteBucket") (EVar "univ")) (EVar "iface")) (EApp (EVar "headTyconMono") (EVar "a0")))) (DoExpr (EIf (EApp (EApp (EVar "bucketAnyLonger") (EVar "cb")) (ELit (LInt 1))) (EVar "None") (EBlock (DoLet false false (PVar "hb") (EApp (EApp (EVar "univHeadless") (EVar "univ")) (EVar "iface"))) (DoExpr (EIf (EApp (EApp (EVar "bucketAnyLonger") (EVar "hb")) (ELit (LInt 1))) (EVar "None") (EApp (EVar "Some") (EBinOp "||" (EApp (EApp (EVar "bucketRecvMatch") (EVar "cb")) (EVar "a0")) (EApp (EApp (EVar "bucketRecvMatch") (EVar "hb")) (EVar "a0")))))))))))
(DFunDef false "oblCallVerdict" ((PVar "univ") (PVar "iface") (PVar "args")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "implMatchesU") (EVar "univ")) (EVar "iface")) (EVar "args"))))
(DTypeSig false "bucketAnyLonger" (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "bucketAnyLonger" ((PVar "rows") (PVar "n")) (EApp (EApp (EVar "anyList") (ELam ((PVar "row")) (EBinOp ">" (EApp (EVar "listLen") (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "n")))) (EVar "rows")))
(DTypeSig false "checkUndeterminedObligations" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "PredAt") (TyFun (TyCon "ScopeId") (TyCon "Unit")))))
(DFunDef false "checkUndeterminedObligations" ((PVar "mctx") (PAs "goal" (PCon "PredAt" (PVar "iface") (PVar "args") PWild)) (PVar "scope")) (EBlock (DoLet false false (PVar "rigidIds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "undeterminedGoalExempt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope"))) (EApp (EVar "isEmptyL") (EApp (EApp (EVar "sigCellsOf") (EVar "rigidIds")) (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args"))))) (EApp (EApp (EApp (EVar "reportRefusedGoal") (EVar "mctx")) (EVar "goal")) (EVar "scope")) (ELit LUnit)))))
(DTypeSig true "rejectUnsuppliedCalls" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "rejectUnsuppliedCalls" ((PVar "mctx") (PVar "declaredIds") (PVar "goals")) (EBlock (DoLet false false (PVar "window") (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "goals"))) (DoLet false false (PVar "boundary") (ERecordCreate "GoalBoundary" ((fa "gbRigidIds" (EVar "declaredIds")) (fa "gbWindow" (EVar "window"))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "monoVectorClosed") (EVar "args")) (EApp (EApp (EApp (EApp (EVar "goalGivenAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "declaredIds")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (ELit LUnit) (EBlock (DoLet false false (PVar "goal") (EApp (EApp (EApp (EVar "PredAt") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "loc"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "reportUndeterminedGoal") (EVar "mctx")) (EVar "boundary")) (EVar "goal")) (EFieldAccess (EVar "o") "uoScope"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "holdAnsweredGoal") (EVar "window")) (EApp (EVar "siteFor") (EVar "mctx"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "residualUnivRef") "value")) (EVar "goal")) (EFieldAccess (EVar "o") "uoScope"))))))))) (EVar "goals")))))
(DTypeSig false "holdAnsweredGoal" (TyFun (TyCon "GoalWindow") (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "PredAt") (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))
(DFunDef false "holdAnsweredGoal" ((PVar "window") (PVar "sx") (PVar "univ") (PVar "goal") (PVar "scope")) (EApp (EApp (EApp (EApp (EVar "holdDeterminedGoal") (EVar "window")) (EVar "AndSupers")) (EApp (EApp (EApp (EApp (EVar "ReqSite") (EVar "sx")) (EVar "univ")) (EApp (EVar "reqWalkStart") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph"))) (EVar "scope"))) (EVar "goal")))
(DData Private "ReqSite" () ((variant "ReqSite" (ConNamed (field "sx" (TyCon "SiteCtx")) (field "univ" (TyCon "ImplUniverse")) (field "walk" (TyCon "ReqWalk")) (field "scope" (TyCon "ScopeId"))))) ())
(DTypeSig false "checkNestedReqs" (TyFun (TyCon "ReqSite") (TyFun (TyCon "PredAt") (TyCon "Unit"))))
(DFunDef false "checkNestedReqs" ((PAs "at" (PCon "ReqSite" (PVar "sx") PWild (PVar "walk") PWild)) (PAs "goal" (PCon "PredAt" (PVar "iface") (PVar "args") (PVar "loc")))) (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EFieldAccess (EVar "sx") "sxModule")) (EVar "loc")) (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EVar "iface")) (EVar "args"))) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "next")) ((GBool (EApp (EApp (EApp (EApp (EVar "walkGoalJudged") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "next")) (EVar "iface")) (EVar "args")))) (ELit LUnit)) (arm (PCon "Some" (PVar "next")) () (EBlock (DoExpr (EApp (EApp (EVar "checkEnteredReqs") (ERecordUpdate (EVar "at") ((fa "walk" (EVar "next"))))) (EVar "goal"))) (DoExpr (EApp (EApp (EVar "checkSuperGoalReqs") (EVar "at")) (EVar "goal"))) (DoExpr (EApp (EApp (EApp (EVar "noteWalkGoalJudged") (EVar "next")) (EVar "iface")) (EVar "args")))))))
(DTypeSig false "checkSuperGoalReqs" (TyFun (TyCon "ReqSite") (TyFun (TyCon "PredAt") (TyCon "Unit"))))
(DFunDef false "checkSuperGoalReqs" ((PAs "at" (PCon "ReqSite" (PVar "sx") (PVar "univ") (PVar "walk") (PVar "scope"))) (PCon "PredAt" (PVar "iface") (PVar "args") (PVar "loc"))) (EApp (EApp (EDictApp "each") (ELam ((PVar "e")) (EIf (EApp (EApp (EApp (EApp (EVar "goalGivenAt") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EFieldAccess (EVar "e") "sgIface")) (EFieldAccess (EVar "e") "sgArgs")) (EVar "scope")) (ELit LUnit) (EIf (EApp (EVar "allConcreteHeads") (EFieldAccess (EVar "e") "sgArgs")) (EApp (EApp (EVar "checkEnteredReqs") (ERecordUpdate (EVar "at") ((fa "walk" (EFieldAccess (EVar "e") "sgWalk"))))) (EApp (EApp (EApp (EVar "PredAt") (EFieldAccess (EVar "e") "sgIface")) (EFieldAccess (EVar "e") "sgArgs")) (EVar "loc"))) (EApp (EApp (EApp (EVar "holdOpenGoal") (EVar "ContextOnly")) (ERecordUpdate (EVar "at") ((fa "walk" (EFieldAccess (EVar "e") "sgWalk"))))) (EApp (EApp (EApp (EVar "PredAt") (EFieldAccess (EVar "e") "sgIface")) (EFieldAccess (EVar "e") "sgArgs")) (EVar "loc"))))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "superGoalsEntered") (EFieldAccess (EVar "sx") "sxModule")) (EVar "univ")) (EVar "walk")) (EVar "loc")) (EListLit)) (EVar "iface")) (EVar "args"))))
(DTypeSig false "checkEnteredReqs" (TyFun (TyCon "ReqSite") (TyFun (TyCon "PredAt") (TyCon "Unit"))))
(DFunDef false "checkEnteredReqs" ((PAs "at" (PCon "ReqSite" (PVar "sx") (PVar "univ") PWild PWild)) (PCon "PredAt" (PVar "iface") (PVar "args") (PVar "loc"))) (EBlock (DoLet false false (PVar "here") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (DoLet false false (PVar "reqs") (EApp (EApp (EApp (EApp (EApp (EVar "reqObligationsFor") (EVar "JudgesHead")) (EVar "here")) (EVar "univ")) (EVar "iface")) (EVar "args"))) (DoExpr (EApp (EApp (EApp (EVar "checkReqObligations") (ERecordUpdate (EVar "at") ((fa "sx" (EVar "here"))))) (EVar "loc")) (EVar "reqs")))))
(DTypeSig false "checkReqObligations" (TyFun (TyCon "ReqSite") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyCon "Unit")))))
(DFunDef false "checkReqObligations" ((PVar "at") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "ifaceR") (PVar "monoArgs")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "checkReqOne") (EVar "at")) (EApp (EApp (EApp (EVar "PredAt") (EVar "ifaceR")) (EVar "monoArgs")) (EVar "loc")))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "checkReqOne" (TyFun (TyCon "ReqSite") (TyFun (TyCon "PredAt") (TyCon "Unit"))))
(DFunDef false "checkReqOne" ((PAs "at" (PCon "ReqSite" (PVar "sx") PWild PWild (PVar "scope"))) (PAs "goal" (PCon "PredAt" (PVar "iface") (PVar "args") PWild))) (EIf (EApp (EApp (EApp (EApp (EVar "goalGivenAt") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "iface")) (EVar "args")) (EVar "scope")) (ELit LUnit) (EIf (EApp (EVar "not") (EApp (EVar "allConcreteHeads") (EVar "args"))) (EApp (EApp (EVar "holdReducedGoal") (EVar "at")) (EVar "goal")) (EIf (EVar "otherwise") (EApp (EApp (EVar "checkUngivenReq") (EVar "at")) (EVar "goal")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "holdReducedGoal" (TyFun (TyCon "ReqSite") (TyFun (TyCon "PredAt") (TyCon "Unit"))))
(DFunDef false "holdReducedGoal" ((PVar "at") (PVar "goal")) (EApp (EApp (EApp (EVar "holdOpenGoal") (EVar "AndSupers")) (EVar "at")) (EVar "goal")))
(DData Private "Below" () ((variant "AndSupers" (ConPos)) (variant "ContextOnly" (ConPos))) ())
(DTypeSig false "holdOpenGoal" (TyFun (TyCon "Below") (TyFun (TyCon "ReqSite") (TyFun (TyCon "PredAt") (TyCon "Unit")))))
(DFunDef false "holdOpenGoal" ((PVar "below") (PAs "at" (PCon "ReqSite" (PVar "sx") (PVar "univ") PWild PWild)) (PAs "goal" (PCon "PredAt" (PVar "iface") (PVar "args") PWild))) (EBlock (DoLet false false (PVar "alone") (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EListLit))) (DoExpr (EMatch (EApp (EApp (EVar "selectableHead") (EFieldAccess (EVar "sx") "sxModule")) (EVar "args")) (arm (PCon "Some" PWild) () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "findMatchingImplReqsU") (EVar "ReadsHead")) (EVar "sx")) (EVar "univ")) (EVar "iface")) (EVar "args")) (arm (PCon "Some" PWild) () (EMatch (EVar "below") (arm (PCon "AndSupers") () (EApp (EApp (EVar "checkNestedReqs") (EVar "at")) (EVar "goal"))) (arm (PCon "ContextOnly") () (EApp (EApp (EVar "checkEnteredReqs") (EVar "at")) (EVar "goal"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "holdDeterminedGoal") (EVar "alone")) (EVar "below")) (EVar "at")) (EVar "goal"))))) (arm (PCon "None") ((GBool (EBinOp "&&" (EApp (EApp (EVar "allList") (EVar "isUnboundTvar")) (EVar "args")) (EApp (EApp (EVar "goalsClosed") (EFieldAccess (EVar "sx") "sxModule")) (EVar "args"))))) (ELit LUnit)) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "holdDeterminedGoal") (EVar "alone")) (EVar "below")) (EVar "at")) (EVar "goal")))))))
(DTypeSig false "holdDeterminedGoal" (TyFun (TyCon "GoalWindow") (TyFun (TyCon "Below") (TyFun (TyCon "ReqSite") (TyFun (TyCon "PredAt") (TyCon "Unit"))))))
(DFunDef false "holdDeterminedGoal" ((PVar "window") (PVar "below") (PAs "at" (PCon "ReqSite" (PVar "sx") PWild PWild (PVar "scope"))) (PAs "goal" (PCon "PredAt" (PVar "iface") (PVar "args") (PVar "loc")))) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "sx") "sxModule")) (DoLet false false (PVar "rigidIds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (DoExpr (EIf (EApp (EApp (EVar "goalIsProjection") (EVar "args")) (EVar "rows")) (ELit LUnit) (EMatch (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EVar "rows")) (arm (PList) () (ELit LUnit)) (arm (PVar "unifying") () (EBlock (DoLet false false (PVar "reach") (EMatch (EApp (EApp (EApp (EVar "determinedGoalInstance") (EVar "mctx")) (EVar "iface")) (EVar "args")) (arm (PCon "Some" (PVar "row")) () (EApp (EVar "ReachOne") (EVar "row"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "boundary") (ERecordCreate "GoalBoundary" ((fa "gbRigidIds" (EVar "rigidIds")) (fa "gbWindow" (EVar "window"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "verdictReach") (EVar "mctx")) (EVar "boundary")) (EVar "goal")) (EVar "scope")) (EVar "unifying"))))))) (DoExpr (EMatch (EVar "reach") (arm (PCon "ReachOne" (PVar "row")) () (EApp (EApp (EApp (EApp (EVar "holdReachedRow") (EVar "below")) (EVar "at")) (EApp (EApp (EApp (EVar "PredAt") (EVar "iface")) (EApp (EApp (EApp (EApp (EVar "argsReaching") (EVar "mctx")) (EVar "row")) (EVar "unifying")) (EVar "args"))) (EVar "loc"))) (EVar "row"))) (arm (POr (PCon "ReachNone") (PCon "ReachMany")) () (ELit LUnit)))))))))))
(DTypeSig true "refuseUnanswerable" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Scheme")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "refuseUnanswerable" ((PVar "mctx") (PVar "schemes") (PVar "goals")) (ELetGroup ((lgb "isOverVariables" (clause ((PVar "o")) (EApp (EApp (EVar "allList") (EVar "isUnboundTvar")) (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))))))) (EBlock (DoLet false false (PVar "structured") (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EApp (EVar "not") (EApp (EVar "isOverVariables") (EVar "o"))))) (EVar "goals"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "structured")) (EBlock (DoLet false false (PVar "quantified") (EApp (EApp (EVar "idSetInsertAll") (EApp (EApp (EDictApp "flatMap") (EVar "schemeIds")) (EVar "schemes"))) (EVar "IdMap.empty"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "o")) (EMatch (EApp (EApp (EApp (EVar "unanswerable") (EVar "mctx")) (EVar "quantified")) (EVar "o")) (arm (PCon "Some" (PVar "refuse")) () (EIf (EApp (EApp (EVar "contextIsWritten") (EVar "mctx")) (EFieldAccess (EVar "o") "uoScope")) (EApp (EVar "refuse") (ELit LUnit)) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "unusedLocalGoalsRef")) (EBinOp "::" (ERecordCreate "UnusedGoal" ((fa "ugQuantified" (EVar "quantified")) (fa "ugGoal" (EVar "o")) (fa "ugRefuse" (EVar "refuse")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "unusedLocalGoalsRef") "value"))))) (arm (PCon "None") () (ELit LUnit))))) (EVar "structured")))) (ELit LUnit))))))
(DTypeSig false "contextIsWritten" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyCon "Bool"))))
(DFunDef false "contextIsWritten" ((PVar "mctx") (PVar "scope")) (EMatch (EApp (EApp (EVar "Scopes.enclosingBinding") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EVar "scope")) (arm (PCon "Some" (PVar "name")) () (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigTyMapRef") "value"))) (arm (PCon "None") () (EVar "True"))))
(DTypeSig true "refuseUnusedGoals" (TyFun (TyCon "ModuleCtx") (TyCon "Unit")))
(DFunDef false "refuseUnusedGoals" ((PVar "mctx")) (ELetGroup ((lgb "goalIds" (clause ((PVar "o")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))))) (EBlock (DoLet false false (PVar "held") (EApp (EVar "reverse") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "unusedLocalGoalsRef") "value"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "held")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "unusedLocalGoalsRef")) (EListLit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "g")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EVar "isPoisoned") (EVar "mctx"))) (EApp (EVar "goalIds") (EFieldAccess (EVar "g") "ugGoal")))) (EApp (EFieldAccess (EVar "g") "ugRefuse") (ELit LUnit)) (ELit LUnit)))) (EVar "held")))) (ELit LUnit))))))
(DTypeSig false "unanswerable" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyApp (TyCon "IdMap.Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "UObligation") (TyApp (TyCon "Option") (TyFun (TyCon "Unit") (TyCon "Unit")))))))
(DFunDef false "unanswerable" ((PVar "mctx") (PVar "quantified") (PVar "o")) (EBlock (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "ids") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (DoLet false false (PVar "own") (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "quantified")))) (EVar "ids"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "own")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EVar "isPoisoned") (EVar "mctx"))) (EVar "ids")))) (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EApp (EVar "contextVectorsAt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")))) (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EApp (EVar "annotatedTypesAt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")))) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EApp (EVar "givenReachable") (EVar "mctx")) (EVar "omEmpty")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")))) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (DoExpr (EIf (EApp (EApp (EVar "goalIsProjection") (EVar "args")) (EVar "rows")) (EVar "None") (EMatch (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "omEmpty")) (EVar "args")) (EVar "rows"))) (arm (PList) () (EApp (EVar "Some") (ELam (PWild) (EApp (EApp (EVar "reportUndeterminedNoImpl") (EVar "mctx")) (EApp (EApp (EApp (EVar "PredAt") (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "loc")))))) (arm (PVar "reached") ((GBool (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "rowsCouldAgree") (EVar "mctx")) (EVar "args"))) (EVar "reached")))) (EVar "None")) (arm (PCons (PVar "first") PWild) () (EApp (EVar "Some") (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "reportHeadRowsDiffer") (ERecordUpdate (EApp (EVar "siteFor") (EVar "mctx")) ((fa "sxSite" (EFieldAccess (EVar "o") "loc"))))) (EVar "iface")) (EApp (EVar "ieRowTys") (EVar "first"))) (EVar "args"))) (DoExpr (EApp (EApp (EVar "poisonVars") (EVar "mctx")) (EVar "own"))))))))))) (EVar "None")))))
(DTypeSig false "argsReaching" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplRow") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "argsReaching" ((PVar "mctx") (PCon "ImplRow" (PVar "id") PWild PWild PWild PWild PWild PWild) (PVar "unifying") (PVar "args")) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "cand")) (EBinOp "==" (EApp (EVar "implRowId") (EApp (EVar "fst") (EVar "cand"))) (EVar "id")))) (EVar "unifying")) (arm (PCons (PTuple PWild (PVar "subst")) PWild) () (EBlock (DoLet false false (PVar "scratch") (EApp (EVar "Ref") (EVar "subst"))) (DoLet false false (PVar "cells") (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args"))) (DoLet false false (PVar "declared") (EApp (EApp (EVar "sigCellsOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (EVar "cells"))) (DoLet false false (PVar "reached") (EApp (EApp (EMethodRef "map") (EBinOp ">>" (EApp (EVar "cohApply") (EVar "scratch")) (EApp (EVar "unrigidSig") (EVar "declared")))) (EVar "args"))) (DoLet false false (PVar "named") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "nameHeadVar") (EVar "scratch"))) (EListLit)) (EVar "cells"))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "named")) (EListLit)) (EListLit))) (EVar "reached"))))) (arm (PList) () (EVar "args"))))
(DTypeSig false "nameHeadVar" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))) (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono")))))))
(DFunDef false "nameHeadVar" ((PVar "scratch") (PVar "named") (PVar "cell")) (EMatch (EApp (EApp (EVar "cohApply") (EVar "scratch")) (EApp (EVar "TVar") (EVar "cell"))) (arm (PCon "TVar" (PVar "head")) ((GBool (EApp (EVar "isNone") (EApp (EApp (EVar "lookup") (EApp (EVar "tyvarId") (EVar "head"))) (EVar "named"))))) (EBinOp "::" (ETuple (EApp (EVar "tyvarId") (EVar "head")) (EApp (EVar "TVar") (EVar "cell"))) (EVar "named"))) (arm PWild () (EVar "named"))))
(DTypeSig false "implRowId" (TyFun (TyCon "ImplRow") (TyCon "Int")))
(DFunDef false "implRowId" ((PCon "ImplRow" (PVar "id") PWild PWild PWild PWild PWild PWild)) (EVar "id"))
(DTypeSig false "holdReachedRow" (TyFun (TyCon "Below") (TyFun (TyCon "ReqSite") (TyFun (TyCon "PredAt") (TyFun (TyCon "ImplRow") (TyCon "Unit"))))))
(DFunDef false "holdReachedRow" ((PCon "AndSupers") (PAs "at" (PCon "ReqSite" (PVar "sx") PWild (PVar "walk") PWild)) (PAs "goal" (PCon "PredAt" (PVar "iface") (PVar "args") (PVar "loc"))) (PVar "row")) (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EFieldAccess (EVar "sx") "sxModule")) (EVar "loc")) (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EVar "iface")) (EVar "args"))) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "next")) ((GBool (EApp (EApp (EApp (EApp (EVar "walkGoalJudged") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "next")) (EVar "iface")) (EVar "args")))) (ELit LUnit)) (arm (PCon "Some" (PVar "next")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "holdRowContext") (ERecordUpdate (EVar "at") ((fa "walk" (EVar "next"))))) (EVar "goal")) (EVar "row"))) (DoExpr (EApp (EApp (EVar "checkSuperGoalReqs") (EVar "at")) (EVar "goal"))) (DoExpr (EApp (EApp (EApp (EVar "noteWalkGoalJudged") (EVar "next")) (EVar "iface")) (EVar "args")))))))
(DFunDef false "holdReachedRow" ((PCon "ContextOnly") (PVar "at") (PVar "goal") (PVar "row")) (EApp (EApp (EApp (EVar "holdRowContext") (EVar "at")) (EVar "goal")) (EVar "row")))
(DTypeSig false "holdRowContext" (TyFun (TyCon "ReqSite") (TyFun (TyCon "PredAt") (TyFun (TyCon "ImplRow") (TyCon "Unit")))))
(DFunDef false "holdRowContext" ((PAs "at" (PCon "ReqSite" (PVar "sx") PWild PWild PWild)) (PCon "PredAt" (PVar "iface") (PVar "args") (PVar "loc")) (PCon "ImplRow" PWild PWild PWild (PVar "tys") (PVar "reqs") PWild PWild)) (EBlock (DoLet false false (PVar "here") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "heldRowReqs") (EVar "JudgesHead")) (EVar "here")) (EVar "iface")) (EVar "tys")) (EVar "reqs")) (EVar "args")) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "held"))) () (EApp (EApp (EApp (EVar "checkReqObligations") (EVar "at")) (EVar "loc")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "reqToObligation") (EFieldAccess (EVar "sx") "sxModule")) (EVar "subst"))) (EVar "held")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "reportHeadDiffers") (EVar "here")) (EVar "iface")) (EVar "tys")) (EVar "args")))))))
(DTypeSig true "holdDeferredGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "holdDeferredGoals" ((PVar "mctx") (PVar "univ") (PVar "obls")) (EApp (EApp (EDictApp "each") (ELam ((PVar "o")) (EApp (EApp (EApp (EApp (EApp (EVar "checkOneCallObligation") (EVar "mctx")) (EVar "True")) (EVar "univ")) (EApp (EApp (EApp (EVar "PredAt") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))) (EFieldAccess (EVar "o") "loc"))) (EFieldAccess (EVar "o") "uoScope")))) (EVar "obls")))
(DTypeSig false "checkUngivenReq" (TyFun (TyCon "ReqSite") (TyFun (TyCon "PredAt") (TyCon "Unit"))))
(DFunDef false "checkUngivenReq" ((PAs "at" (PCon "ReqSite" (PVar "sx") (PVar "univ") (PVar "walk") (PVar "scope"))) (PAs "goal" (PCon "PredAt" (PVar "iface") (PVar "args") (PVar "loc")))) (EIf (EApp (EApp (EApp (EVar "implMatchesU") (EVar "univ")) (EVar "iface")) (EVar "args")) (EApp (EApp (EVar "checkNestedReqs") (EVar "at")) (EVar "goal")) (EIf (EApp (EApp (EApp (EApp (EVar "goalDefersOpenWorld") (EFieldAccess (EVar "sx") "sxModule")) (EVar "scope")) (EVar "iface")) (EVar "args")) (ELit LUnit) (EIf (EApp (EApp (EDictApp "any") (EApp (EVar "isPoisoned") (EFieldAccess (EVar "sx") "sxModule"))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (ELit LUnit) (EIf (EApp (EApp (EApp (EVar "goalIsAmbiguous") (EFieldAccess (EVar "sx") "sxModule")) (EVar "goal")) (EVar "scope")) (EApp (EApp (EApp (EVar "reportRefusedGoal") (EFieldAccess (EVar "sx") "sxModule")) (EVar "goal")) (EVar "scope")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "statedElsewhere") (EFieldAccess (EVar "sx") "sxModule")) (EVar "scope")) (EBinOp "::" (ETuple (EVar "iface") (EVar "args")) (EApp (EVar "reqWalkGoals") (EVar "walk")))) (arm (PCon "Some" (PVar "help")) () (EApp (EApp (EApp (EApp (EApp (EVar "pushNoImplErrorHelp") (EFieldAccess (EVar "sx") "sxModule")) (EVar "iface")) (EVar "loc")) (EVar "args")) (EVar "help"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "pushNoImplError") (EFieldAccess (EVar "sx") "sxModule")) (EVar "iface")) (EVar "loc")) (EVar "args")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "numUnimplementableHead" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "numUnimplementableHead" ((PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EApp (EVar "isUnboundTvar") (EApp (EVar "spineHeadMono") (EApp (EApp (EVar "TApp") (EVar "a")) (EVar "b"))))) (arm PWild () (EVar "False"))))
(DTypeSig false "reportNumOrNoImpl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "PredAt") (TyCon "Unit"))))
(DFunDef false "reportNumOrNoImpl" ((PVar "mctx") (PCon "PredAt" (PVar "iface") (PVar "args") (PVar "loc"))) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "Num"))) (EApp (EApp (EVar "numlitReframeLoc") (EVar "mctx")) (EVar "loc"))) (EApp (EApp (EApp (EVar "numlitMismatchPush") (EVar "mctx")) (EVar "args")) (EVar "loc")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "pushNoImplError") (EVar "mctx")) (EVar "iface")) (EVar "loc")) (EVar "args")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "numlitMismatchPush" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))
(DFunDef false "numlitMismatchPush" ((PVar "mctx") (PVar "args") (PVar "loc")) (EBlock (DoLet false false (PVar "help") (EApp (EVar "helpText") (EApp (EApp (EApp (EVar "numlitMismatchHint") (EVar "mctx")) (EVar "loc")) (EVar "args")))) (DoLet false false (PVar "msg") (EApp (EApp (EApp (EVar "numlitMismatchMsg") (EVar "mctx")) (EVar "loc")) (EVar "args"))) (DoLet false false (PVar "report") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "TTypeMismatch")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EVar "msg")) (EVar "help")) (EVar "None"))) (DoExpr (EMatch (EApp (EApp (EVar "numlitCtxKind") (EVar "mctx")) (EVar "loc")) (arm (PCon "None") () (EApp (EApp (EVar "recordOncePerSite") (EVar "mctx")) (EApp (EVar "report") (EApp (EVar "numlitClash") (EVar "args"))))) (arm (PCon "Some" (PCon "JoinAppend")) () (EApp (EApp (EVar "pushTypeErrorOncePerExpr") (EVar "mctx")) (EApp (EVar "report") (EApp (EVar "numlitClash") (EVar "args"))))) (arm (POr (PCon "Some" (PCon "JoinIf")) (PCon "Some" (PCon "JoinList")) (PCon "Some" (PCon "JoinCons"))) () (EApp (EApp (EVar "recordOncePerHelp") (EVar "mctx")) (EApp (EVar "report") (EVar "TcAlone")))) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "recordOncePerHelp") (EVar "mctx")) (EApp (EVar "report") (EApp (EVar "numlitClash") (EVar "args")))))))))
(DTypeSig false "numlitClash" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Behind")))
(DFunDef false "numlitClash" ((PList (PVar "wanted"))) (EApp (EVar "TcClash") (EApp (EVar "frozenClash") (EApp (EApp (EApp (EVar "Mismatched") (EVar "wanted")) (EApp (EVar "tconBuiltin") (ELit (LString "Int")))) (EVar "None")))))
(DFunDef false "numlitClash" (PWild) (EVar "TcAlone"))
(DTypeSig false "numlitReframeLoc" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Bool"))))
(DFunDef false "numlitReframeLoc" ((PVar "mctx") (PCon "Some" (PVar "l"))) (EBlock (DoLet false false (PVar "span") (EApp (EVar "locSpanKey") (EVar "l"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "IdMap.has") (EVar "span")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitVarLocs") "value")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "span")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitOpLocs") "value")))))))
(DFunDef false "numlitReframeLoc" ((PVar "_mctx") (PCon "None")) (EVar "False"))
(DTypeSig false "numlitMismatchMsg" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))
(DFunDef false "numlitMismatchMsg" ((PVar "mctx") (PVar "loc") (PVar "args0")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "typesHere") (EVar "mctx")) (EApp (EApp (EMethodRef "map") (EVar "unqualified")) (EVar "args0")))) (DoExpr (EMatch (EApp (EApp (EVar "numlitCtxKind") (EVar "mctx")) (EVar "loc")) (arm (PCon "Some" (PCon "JoinIf")) () (EBinOp "++" (EBinOp "++" (ELit (LString "`if` branches have different types: Int vs ")) (EApp (EVar "$core.display") (EApp (EVar "ppMonosShared") (EVar "args")))) (ELit (LString "")))) (arm (PCon "Some" (PCon "JoinList")) () (EBinOp "++" (EBinOp "++" (ELit (LString "list elements have different types: Int vs ")) (EApp (EVar "$core.display") (EApp (EVar "ppMonosShared") (EVar "args")))) (ELit (LString "")))) (arm (PCon "Some" (PCon "JoinCons")) () (EBinOp "++" (EBinOp "++" (ELit (LString "`::` head is Int but the list holds ")) (EApp (EVar "$core.display") (EApp (EVar "ppMonosShared") (EVar "args")))) (ELit (LString "")))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "type mismatch: Int literal vs ")) (EApp (EVar "$core.display") (EApp (EVar "ppMonosShared") (EVar "args")))) (ELit (LString ""))))))))
(DTypeSig false "numlitMismatchHint" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))
(DFunDef false "numlitMismatchHint" ((PVar "mctx") (PVar "loc") (PVar "args")) (EMatch (EApp (EApp (EVar "numlitCtxKind") (EVar "mctx")) (EVar "loc")) (arm (PCon "Some" (PCon "JoinElselessIf")) () (EVar "elselessIfHelp")) (arm (PCon "Some" (PCon "JoinAppend")) ((GBool (EApp (EApp (EDictApp "any") (EApp (EVar "appendsNumber") (EApp (EVar "tconBuiltin") (ELit (LString "Int"))))) (EVar "args")))) (EVar "interpolateHelp")) (arm PWild () (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "literalImportHint") (EVar "mctx")) (EVar "args"))))))
(DTypeSig false "literalImportHint" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "literalImportHint" ((PVar "mctx") (PList (PVar "wanted"))) (EApp (EApp (EMethodRef "andThen") (EApp (EVar "headTyconNameMono") (EVar "wanted"))) (EApp (EApp (EVar "unimportedImplHint") (EVar "mctx")) (ELit (LString "Num")))))
(DFunDef false "literalImportHint" (PWild PWild) (EVar "None"))
(DTypeSig false "numlitCtxKind" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "JoinContext")))))
(DFunDef false "numlitCtxKind" ((PVar "mctx") (PCon "Some" (PVar "l"))) (EApp (EApp (EVar "IdMap.get") (EApp (EVar "locSpanKey") (EVar "l"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitCtxTags") "value")))
(DFunDef false "numlitCtxKind" ((PVar "_mctx") (PCon "None")) (EVar "None"))
(DTypeSig true "registerImplRequires" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "ImplHeadVars") (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyFun (TyApp (TyCon "List") (TyCon "ScopedImplMethod")) (TyCon "Unit")))))))))
(DFunDef false "registerImplRequires" (PWild PWild PWild PWild PWild (PList) PWild) (ELit LUnit))
(DFunDef false "registerImplRequires" ((PVar "mctx") (PVar "ce") (PVar "cur") (PVar "iface") (PVar "head") (PVar "reqs") (PVar "l0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "scoped") (PVar "rest"))) (EBlock (DoLet false false (PVar "mname") (EApp (EVar "implMethodName") (EFieldAccess (EVar "scoped") "simMethod"))) (DoLet false false (PVar "methodArity") (EApp (EApp (EApp (EApp (EApp (EVar "methodDictArityInClassEnv") (EVar "mctx")) (EVar "ce")) (EVar "cur")) (EVar "iface")) (EVar "mname"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "registerReqSlots") (EVar "mctx")) (EFieldAccess (EVar "scoped") "simScope")) (EVar "head")) (EVar "methodArity")) (EVar "reqs"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "l0"))))
(DTypeSig false "methodDictArityInClassEnv" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyCon "Int")))))))
(DFunDef false "methodDictArityInClassEnv" ((PVar "mctx") (PVar "ce") (PVar "cur") (PVar "iface") (PVar "method")) (EMatch (EApp (EApp (EApp (EApp (EVar "ceMethodTyAt") (EVar "iface")) (EVar "method")) (EVar "cur")) (EVar "ce")) (arm (PCon "Some" (PVar "sig")) () (EApp (EVar "listLen") (EApp (EVar "methodLevelConstraints") (EFieldAccess (EVar "sig") "mtType")))) (arm (PCon "None") () (EApp (EApp (EVar "methodDictArityOf") (EVar "mctx")) (EApp (EApp (EVar "methodSlotKey") (EVar "iface")) (EVar "method"))))))
(DTypeSig false "registerReqSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "ImplHeadVars") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyCon "Unit")))))))
(DFunDef false "registerReqSlots" ((PVar "mctx") (PVar "scope") (PVar "head") (PVar "base") (PVar "reqs")) (EApp (EApp (EApp (EApp (EVar "registerSlotPredGivens") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "scope")) (EVar "base")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "requirePredicateSlot") (EVar "mctx")) (EFieldAccess (EVar "head") "vars")) (EFieldAccess (EVar "head") "tvMap"))) (EVar "reqs"))))
(DTypeSig true "requirePredicateSlot" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Require") (TyCon "PredicateSlot"))))))
(DFunDef false "requirePredicateSlot" ((PVar "mctx") (PVar "headSig") (PVar "implTvMap") (PRec "Require" ((rf "requireHead" (PVar "name")) (rf "requireArgs" (PVar "rargs")) (rf "requireOrigin" (PVar "origin"))) false)) (EApp (EApp (EVar "knownPredicateSlot") (ERecordCreate "IfaceRef" ((fa "irName" (EVar "name")) (fa "irOrigin" (EVar "origin"))))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "headSig")) (EVar "implTvMap"))) (EVar "rargs"))))
(DTypeSig true "registerConstraintRegs" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyCon "Unit"))))
(DFunDef false "registerConstraintRegs" ((PVar "mctx") (PVar "regs")) (EApp (EApp (EDictApp "each") (ELam ((PVar "reg")) (EApp (EApp (EApp (EApp (EApp (EVar "registerMember") (EVar "mctx")) (EFieldAccess (EVar "reg") "crName")) (EFieldAccess (EVar "reg") "crScope")) (EFieldAccess (EVar "reg") "crIfaceMonos")) (EFieldAccess (EVar "reg") "crArgVecs")))) (EVar "regs")))
(DTypeSig false "setFunConstraintEntry" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyCon "Unit")))))
(DFunDef false "setFunConstraintEntry" ((PVar "mctx") (PVar "m") (PVar "slots")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsRef")) (EBinOp "::" (ETuple (EVar "m") (EVar "slots")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsIdxRef")) (EApp (EApp (EApp (EVar "predicateSlotIndexInsert") (EVar "m")) (EVar "slots")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsIdxRef") "value")))) (DoExpr (EApp (EApp (EApp (EVar "addFunConstraintDeclared") (EFieldAccess (EVar "mctx") "mcCells")) (EVar "m")) (EApp (EVar "CDPLen") (EApp (EVar "listLen") (EVar "slots")))))))
(DTypeSig false "registerMember" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "Unit")))))))
(DFunDef false "registerMember" ((PVar "_mctx") PWild PWild (PList) PWild) (ELit LUnit))
(DFunDef false "registerMember" ((PVar "mctx") (PVar "m") (PVar "scope") (PVar "ifaceMonos") (PVar "argVecs")) (EBlock (DoLet false false (PVar "slots") (EApp (EApp (EVar "declaredPredicateSlots") (EVar "ifaceMonos")) (EVar "argVecs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerSlotPredGivens") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "scope")) (ELit (LInt 0))) (EVar "slots"))) (DoExpr (EApp (EApp (EApp (EVar "setFunConstraintEntry") (EVar "mctx")) (EVar "m")) (EVar "slots")))))
(DTypeSig true "withKnownSupers" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyCon "PredicateSlot")))))
(DFunDef false "withKnownSupers" ((PVar "mctx") (PVar "slots")) (EBinOp "++" (EVar "slots") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "s")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "predicateSlotKnownSupers") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "s"))))) (EVar "slots"))))
(DTypeSig true "declaredPredicateSlots" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "PredicateSlot")))))
(DFunDef false "declaredPredicateSlots" ((PVar "preds") (PVar "argVecs")) (EApp (EVar "dedupPredicateSlots") (EApp (EApp (EVar "writtenPredicateSlots") (EVar "preds")) (EVar "argVecs"))))
(DTypeSig false "writtenPredicateSlots" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "PredicateSlot")))))
(DFunDef false "writtenPredicateSlots" ((PList) PWild) (EListLit))
(DFunDef false "writtenPredicateSlots" ((PCons (PTuple (PVar "iface") (PVar "monos")) (PVar "rest")) (PVar "argVecs")) (EBlock (DoLet false false (PTuple (PVar "args") (PVar "argRest")) (EMatch (EVar "argVecs") (arm (PList) () (ETuple (EVar "PSArgsUnknown") (EListLit))) (arm (PCons (PVar "v") (PVar "vs")) () (ETuple (EApp (EVar "PSArgsKnown") (EVar "v")) (EVar "vs"))))) (DoLet false false (PVar "ids") (EApp (EVar "sigTvarIds") (EVar "monos"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "monos")) (EApp (EVar "isEmptyL") (EVar "ids"))) (EApp (EApp (EVar "writtenPredicateSlots") (EVar "rest")) (EVar "argRest")) (EBinOp "::" (ERecordCreate "PredicateSlot" ((fa "psIface" (EVar "iface")) (fa "psArgs" (EVar "args")) (fa "psBoundIds" (EVar "ids")))) (EApp (EApp (EVar "writtenPredicateSlots") (EVar "rest")) (EVar "argRest")))))))
(DTypeSig true "registerInferredConstraints" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "PredAt")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "ScopedScheme")) (TyCon "Unit"))))))
(DFunDef false "registerInferredConstraints" ((PVar "mctx") (PVar "callObls") (PVar "addedObls") (PVar "xs0")) (ELetGroup ((lgb "predsOver" (clause () (EApp (EApp (EApp (EVar "goalPredsOver") (EVar "mctx")) (EVar "callObls")) (EVar "addedObls")))) (lgb "slotsOver" (clause () (EApp (EVar "oncePerVars") (ELam ((PVar "boundIds")) (EBlock (DoLet false false (PVar "preds") (EApp (EVar "predsOver") (EVar "boundIds"))) (DoExpr (EApp (EVar "inferredPredicateSlots") (EBinOp "++" (EApp (EApp (EVar "directInferredPreds") (EVar "boundIds")) (EVar "preds")) (EApp (EApp (EApp (EVar "residualInferredPreds") (EVar "mctx")) (EVar "boundIds")) (EVar "preds")))))))))) (lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "scoped") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "maybeInferConstraint") (EVar "mctx")) (EVar "slotsOver")) (EFieldAccess (EVar "scoped") "ssName")) (EFieldAccess (EVar "scoped") "ssScope")) (EFieldAccess (EVar "scoped") "ssScheme"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "maybeInferConstraint" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Scheme") (TyCon "Unit")))))))
(DFunDef false "maybeInferConstraint" ((PVar "mctx") (PVar "slotsOver") (PVar "m") (PVar "scope") (PVar "sch")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "m")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "dictEligibleSetRef") "value"))) (ELit LUnit) (EIf (EApp (EApp (EVar "omHasKey") (EVar "m")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigNameSetRef") "value")) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "registerInferredFor") (EVar "mctx")) (EVar "m")) (EVar "scope")) (EApp (EVar "slotsOver") (EApp (EVar "schemeIds") (EVar "sch")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "registerInferredFor" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyCon "Unit"))))))
(DFunDef false "registerInferredFor" ((PVar "mctx") (PVar "m") (PVar "scope") (PVar "slots")) (EIf (EApp (EVar "isEmptyL") (EVar "slots")) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EApp (EVar "setFunConstraintEntry") (EVar "mctx")) (EVar "m")) (EVar "slots"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerSlotPredGivens") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "scope")) (ELit (LInt 0))) (EVar "slots"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "promotedRef")) (EBinOp "::" (EVar "m") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "promotedRef") "value")))))))
(DTypeSig false "inferredPredicateSlots" (TyFun (TyApp (TyCon "List") (TyCon "ResidualPred")) (TyApp (TyCon "List") (TyCon "PredicateSlot"))))
(DFunDef false "inferredPredicateSlots" ((PVar "vecs")) (EApp (EApp (EMethodRef "map") (EApp (EVar "predicateSlotFromExpanded") (EVar "omEmpty"))) (EApp (EVar "dedupSlotVecs") (EApp (EApp (EDictApp "flatMap") (EVar "inferredPredicatePair")) (EVar "vecs")))))
(DTypeSig false "inferredPredicatePair" (TyFun (TyCon "ResidualPred") (TyApp (TyCon "List") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "inferredPredicatePair" ((PVar "p")) (EMatch (EFieldAccess (EVar "p") "ids") (arm (PCons (PVar "lead") PWild) ((GBool (EBinOp "/=" (EFieldAccess (EFieldAccess (EVar "p") "iface") "irName") (ELit (LString ""))))) (EListLit (ETuple (ERecordCreate "CSlot" ((fa "csIface" (EFieldAccess (EVar "p") "iface")) (fa "csId" (EVar "lead")))) (EFieldAccess (EVar "p") "args")))) (arm PWild () (EListLit))))
