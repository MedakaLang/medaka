# META
source_lines=4089
stages=DESUGAR,MARK
# SOURCE
-- tc_solve_check: the solver boundary judgments and the write side of a binder's dictionary
-- parameters: obligation checks at call and survivor sites, ambiguity registration and reports,
-- numeric defaulting, the residual walk at binders (`residualPredsOf`, `residualBoundPreds`,
-- `residualInferredPreds`, `unroutedResidual`: DICT section 3 inst for a residual), the call-slot
-- obligations of dispatch monos at generalization (`registerDispatchMonos`), the promotion of
-- inferred constraints to the binding's scheme (`registerInferredConstraints`,
-- `maybeInferConstraint`); and the registration of what the sites read back: predicate slots, dict
-- arity and the constraint tables (`registerReqSlots`, `registerImplRequires`, `registerMember`,
-- `registerConstraintRegs`, `registerInferredFor`, `inferredPredicateSlots`,
-- `declaredPredicateSlots`, `setFunConstraintEntry`, the slot keys `cslotKey` and `cslotVecKey`).
--
-- Spec: DICT section 3 (the residual walk), section 4 `gen`/`gen-sig` (the point of evidence
-- abstraction; inferred-constraint promotion: the inferred P' becomes the scheme's context),
-- section 4.1 G1 (its local reading: one dictionary parameter per predicate, arity and order keyed
-- by binder identity), section 4.2 (discharge, OD2), section 5 (the element dictionary of a return-
-- or argument-position method), section 6.2 (scheduling), section 6.3 (defaulting), section 8 I1
-- (evidence abstraction keyed by binding identity); HM-CORE section 6 (owed, #2555).
--
-- Placement: declarations are placed by R1-R6 of the Phase 4 module table,
-- compiler/ARCHITECTURE-PLAYBOOK.md section 6.
-- Closure rule: this module may not import `types.typecheck`, nor any of `tc_shadow`, `tc_grants`,
-- `tc_effects`, `tc_occurrence`, `tc_mark`, `tc_groups`, `tc_pat`, `tc_infer_records`, `tc_infer`,
-- `tc_elab`, `tc_global`, `tc_stamp`, `tc_module`.

import support.diag_codes.{DiagCode(..)}
import types.tc_types.{
  addFunConstraintDeclared,
  HeadScope(..),
  HeadUse(..),
  SigVars,
  Provenance(..),
  PredicateSlotArgs(..),
  OblProjection(..),
  NumericPredicateTraceStage(..),
  NumBoundaryDisposition(..),
  MethodReturnTraceStage(..),
  GoalReach(..),
  GivenProvenance(..),
  HeldWrittenGoal(..),
  CDeclaredPrefix(..),
  BuiltinClass(..),
  ArmedGuard(..),
  CSlot(..),
  JoinContext(..),
  LocalAbs(..),
  NumGuard(..),
  Predicate(..),
  PredicateSlot(..),
  ReqStep(..),
  SiteCtx(..),
  SuperGoalEntry(..),
  UObligation(..),
  ClassEnv,
  FunSlotTable,
  funSlotRowsNamed,
  funSlotTableAfterModule,
  predicateSlotIndexInsert,
  predicateSlotIndexOf,
  predicateSlotIndexOwn,
  predicateSlotIndexOwnRows,
  predicateSlotRowWithoutArgs,
  PredicateSlotSeed(..),
  predicateSlotSeed,
  ConstraintReg,
  DeclaringBinder(..),
  WrittenContext(..),
  DynCtx,
  dynFor,
  GoalWindow,
  GraphCtx,
  ImplRow(..),
  ImplUniverse,
  MethodReturnRequest,
  MethodReturnResolution,
  ModuleCtx,
  NumBoundary(..),
  ReqWalk,
  ScopedImplMethod,
  ScopedScheme,
  siteFor,
}
import types.effect_authority.{Authority(..), authvarId}
import types.effect_rows.{EffRow(..), Effvar, effvarId}
import types.tc_mono.{
  authCellsIn,
  authRoots,
  effectCells,
  effectRoots,
  locSpanKey,
  headsUnifier,
  isUnboundTvar,
  allConcreteHeads,
  anyConcreteHead,
  anyListM,
  boundTyvarIds,
  cohApply,
  concreteHeadVarIds,
  containsI,
  declaredOblArgId,
  dedupI,
  findTvarInMono,
  hasOpenRow,
  headTyconMono,
  isBareTyvarMono,
  locEq,
  matchTyMono,
  groupArgUnboundIds,
  monoArgUnboundIds,
  monoArrowUnboundIds,
  monoClosed,
  monoTyvarIds,
  monoUnboundIds,
  monoVarCells,
  monoVectorClosed,
  oncePerVars,
  schemeIds,
  schemeMono,
  sigCellsOf,
  sigRigidBindings,
  spineHeadMono,
  substMono,
  tconBuiltin,
  tyvarId,
  abstractSlotIds,
  declaredOblArgOk,
  oblArgKey,
  unrigidSig,
}
import types.tc_diag_text.{
  unqualified,
  ambiguousImplMsg,
  elselessIfHelp,
  appendsNumber,
  interpolateHelp,
  ordinalWord,
  sigVarGoalMsg,
  uncoveredGoalMsg,
}
import types.tc_state.{
  dynAtIfSome,
  isDeeperThanOwner,
  renderEvidenceBinder,
  wLive,
  wRest,
  wWindow,
}
import types.tc_env.{
  builtinIfaceRef,
  ceMethodTyAt,
  dispatchTyparams,
  ieHeadCandidateExists,
  ieRowInst,
  ieRowOrd,
  ieRowTys,
  instRefSeq,
  methodSlotKey,
  oblIfaceKey,
  sameIfaceDecl,
  superLookup,
}
import types.tc_diag.{
  boundaryOwnsOpen,
  typesHere,
  ifaceLabelHere,
  malformedImplAnswers,
  noteMalformedImplAnswer,
  pushAmbiguityAt,
  pushBoundaryAmbiguity,
  pushNamingIface,
  pushNoImplError,
  pushTypeErrorHelpFixAt,
  pushTypeErrorHelpOnceAt,
  pushTypeErrorOnceAt,
  pushTypeErrorOncePerSite,
  pushUndeterminedNoImpl,
  writtenIfaceHere,
}
import types.tc_unify.{
  freshVar, isPoisoned, lowerOwnedRoot, monoUnboundVarLevels, poisonVars,
  recordOblAt, unifyIn
}
import types.tc_decls_types.{fromAstTypeE}
import types.tc_decls.{methodDictArityOf}
import types.tc_solve_givens.{
  givensOnChain,
  knownPredicateSlot,
  givenAnswers,
  givenVectorAt,
  goalGivenAt,
  slotsGivenWithin,
  slotStates,
  predicateSlotKnownArgs,
  predicateSlotKnownSupers,
  registerSlotPredGivens,
}
import types.tc_solve_entail.{
  reqWalkMemo,
  determinedGoalInstance,
  goalCandidates,
  goalHeadCon,
  goalReach,
  goalRows,
  ieSelectRowByIface,
  noteNumericPredicateTrace,
  requiresNonShrinkingFuel,
  reqWalkEnter,
  reqWalkStart,
  rowCountsFor,
  rowHeadMatchesShape,
  rowHeadMatchesByBinding,
  findMatchingImplReqsU,
  selectableHead,
  goalsClosed,
  goalIsProjection,
  heldRowReqs,
  headScopeAt,
  reportGivenQualifiers,
  reportHeadQualifiers,
  reportHeadRowsDiffer,
  reportHeadDiffers,
  settleGoalQualifiers,
  implMatchesU,
  univConcreteBucket,
  univHeadless,
}
import types.tc_solve.{
  builtinClassPresent,
  determinationCandidates,
  givenReachable,
  reachableGivens,
  givenRulesOut,
  enclosingVarIds,
  fileDeterminedRow,
  goalAnsweredBy,
  goalDefersOpenWorld,
  goalIdsClaimed,
  goalsOnVar,
  goalWindowOf,
  improvementPool,
  methodReturnAmbiguousWithoutGiven,
  methodReturnArgs,
  methodReturnResolutionValid,
  methodReturnWanted,
  noteMethodReturnTrace,
  noteWalkGoalJudged,
  occurrenceDispatchMonos,
  outerRigidIds,
  pushLocalDictApp,
  reqToObligation,
  residualSelectionStable,
  rigidHeadInstanceContext,
  posedByLocalUses,
  settleLocalGoals,
  solvedOnWalk,
  solveExactReturnOnce,
  superGoalClosure,
  uOblArgs,
  walkGoalJudged,
}
import types.solver_contract.{
  SolverOutcome(..),
  SolverFailure(..),
  ClassPredicate(..),
}
import frontend.ast.{
  tabKeyEq, methodLevelConstraints, Decl(..), Loc(..), Require(..), Super(..),
  Ty(..), implMethodName
}
import types.evidence.{
  SolverEvidence(..),
  PrerequisiteEvidence(..),
  ScopeId(..),
}
import types.repr.{
  Tyvar(..),
  IfaceRef(..),
  Mono(..),
  Scheme(..),
  VecObl(..),
  lookupAssocI,
  normalize,
  ppMonosShared,
  ppPredArgsShared,
  ppTyAtom,
}
import map.{Map}
import support.ordmap.{
  omDelete,
  omEmpty,
  omFromNames,
  omHasKey,
  omInsert,
  omLookup,
  omSize,
  OrdMap,
}
import support.util.{
  allList,
  anyList,
  dedupBy,
  filterList,
  isEmptyL,
  isNonEmptyL,
  lenKey,
  listLen,
}
import list.{findMap, indexed, reverse}
import string.{join}
import types.registry.{regKeyOfTab, regKeyRender}
import types.scopes as Scopes
import map as IdMap

export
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

export
predicateSlotTableWithoutArgs : List (a, List PredicateSlot) ->
  List (a, List PredicateSlot)
predicateSlotTableWithoutArgs entries = map predicateSlotRowWithoutArgs entries

-- Project a `UObligation` to the tuple `(iface, argument vector, loc)` that the many
-- downstream consumers (registerLocalScheme/registerSchemeObligations/
-- checkWrittenContext/numCallObls/…) read (#838 §5.2).
-- The interface keeps its identity: every consumer feeds `schemeObligationsRef` or the
-- slot table, which are identity-keyed, and `inferredContext` — an UNSIGNED
-- constrained forwarder's whole scheme context — reaches `schemeObligationsRef`
-- through exactly this tuple, so a bare projection would mint bare goals inside a
-- channel the rest of which carries identity.  Consumers that ask a SPELLING question
-- (`numCallObls`'s `"Num"` test, the survivor-obligation diagnostics) read `.irName`
-- at their own site.
oblAsTuple : GraphCtx -> UObligation -> (IfaceRef, List Mono, Option Loc)
oblAsTuple gctx o = (o.pred.iface, uOblArgs gctx o, o.loc)

-- the call channel's window, in the `oblAsTuple` shape, less its projections: the
-- receiver position of a method occurrence's goal, or a slot recorded without its
-- vector.  The whole goal is recorded beside each one, and a context that listed the
-- projection too would ask every use for a dictionary no goal needs, one that several
-- instances can answer.
export
callOblsWindow : ModuleCtx -> Int -> List (IfaceRef, List Mono, Option Loc)
callOblsWindow mctx mark = wholeGoals mctx (wWindow mctx.mcCells.obls mark)

-- `callOblsWindow` less the goals that rest (`goalRestsOn`).
export
liveCallObls : ModuleCtx -> Int -> List (IfaceRef, List Mono, Option Loc)
liveCallObls mctx mark = wholeGoals mctx (wLive mctx mctx.mcCells.obls mark)

wholeGoals : ModuleCtx ->
  List UObligation ->
  List (IfaceRef, List Mono, Option Loc)
wholeGoals mctx goals =
  goals
    |> map (oblAsTuple mctx.mcGraph)
    |> filterList ((iface, args, _) => isWholeVector mctx.mcGraph iface args)

isWholeVector : GraphCtx -> IfaceRef -> List Mono -> Bool
isWholeVector gctx iface args = match superLookup gctx iface
  Some (typarams, _) => listLen args >= listLen typarams
  None => True

-- Whether this drive traces numeric predicates; reads the sink in place.
numericPredicateTraceOn : GraphCtx -> Unit -> Bool
numericPredicateTraceOn gctx _ = match gctx.trace
  Some sink => sink.tsNumericPredicateEnabled
  None => False

-- A solving walk's step, reported at the goal's site when the walk cannot continue:
-- `T-REQUIRES-CYCLE` for a repeated goal, `T-REQUIRES-DEPTH` for spent fuel.
export
reqWalkReported : ModuleCtx -> Option Loc -> ReqStep -> Option ReqWalk
reqWalkReported _mctx _ (ReqOn walk) = Some walk
reqWalkReported mctx loc (ReqCycle parentIface parentArgs iface args) =
  pushTypeErrorOncePerSite
    mctx
    TRequiresCycle
    loc
    (requiresCycleMsg mctx parentIface parentArgs iface args)
  None
reqWalkReported mctx loc (ReqDeep iface args) =
  pushTypeErrorOncePerSite
    mctx
    TRequiresDepth
    loc
    (requiresDepthMsg iface (typesHere mctx args))
  None
reqWalkReported _mctx _ ReqStopped = None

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
      each
        ((ev, scope, at) =>
          pushLocalDictApp mctx name ev la [] scope at (schemeMono sch))
        recOccs

-- One dictionary parameter per predicate over [boundIds] that the goals recorded since
-- the two marks leave unsolved.
export
localAbsSlots : ModuleCtx -> Int -> Int -> List Int -> List PredicateSlot
localAbsSlots mctx oblN0 callN0 boundIds =
  inferredPredicateSlots (predsLeftOver mctx boundIds oblN0 callN0)

-- The predicates over [boundIds] that the goals recorded since the two marks leave
-- unsolved: the context an unsigned binder quantifying those variables abstracts, one
-- dictionary parameter each.
export
predsLeftOver : ModuleCtx ->
  List Int ->
  Int ->
  Int ->
  List (IfaceRef, Int, List Mono)
predsLeftOver mctx boundIds oblN0 callN0 =
  let addedObls = wLive mctx mctx.mcCells.implObls oblN0
  let callObls = liveCallObls mctx callN0
  let preds =
    flatMap (oblPredOf mctx.mcGraph) addedObls ++ flatMap callPredOf callObls
  directInferredPreds boundIds preds
    ++ residualInferredPreds mctx boundIds preds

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
export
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
export
dedupSlotVecs : List (CSlot, List Mono) -> List (CSlot, List Mono)
dedupSlotVecs xs = dedupBy cslotVecKey xs

-- U1b (#1482): the `CSlot` analogue's key.  Keyed on the interface's DECLARATION
-- (`oblIfaceKey`: origin module plus name), not its spelling.  This key feeds the dedup
-- that decides how many dict slots a constrained fn has, so two declarations that share a
-- spelling, `(A.Sh a, B.Sh a) => …`, are two predicates and get two slots; each method
-- occurrence then reads the slot of the interface its own name resolved to (#3680,
-- #3679).  The same interface written twice, `(Sh a, Sh a)`, still keys identically and
-- shares one slot.  An interface whose origin is unrecoverable (`OriginUnresolved`) keys
-- on its bare name.
-- It is never a dedup key on its own: every dedup over slots is keyed on
-- `cslotVecKey`.  A slot dedup without the vectors would merge
-- two slots that differ only in their vectors.
cslotKey : CSlot -> String
cslotKey s =
  lenKey (regKeyRender (regKeyOfTab (oblIfaceKey s.csIface)))
    ++ intToString s.csId

-- S-slot-key-vector (#1866): THE dict-slot identity — `cslotKey` plus the predicate's
-- argument vector.  Exactly the widening `vecOblKey` already carries on the obligation
-- channel, for the same reason and with the same per-argument encoding (`oblArgKey`),
-- which since S-nonlead-arg-identity (#1904) renders each position STRUCTURALLY and keys
-- each tyvar on its IDENTITY.  That widening was load-bearing HERE and not on the
-- obligation channel: `cslotKey` carries only `csId`, the LEAD position's id, so before
-- it this key had no per-position id at all and `(Ix a b c, Ix a c b)` — one interface,
-- one lead id, two distinct vectors — collapsed to ONE slot.  `|` cannot appear in the
-- prefix (a `lenKey` netstring followed by decimal digits), so the encoding is injective
-- over the two components.
-- An EMPTY vector contributes a constant empty suffix, so a caller that carries no
-- vectors at all (the pairs expansion, and hence the interface-keyed synthetic-id
-- expansion) keys order-equivalently to the pre-widening `cslotKey` — which is what keeps
-- that path's slot sequence byte-identical.  It is also why widening on a PARTIAL vector
-- supply degrades to today's collapse rather than to a wrong slot count.
cslotVecKey : (CSlot, List Mono) -> String
cslotVecKey (s, vec) = "\{cslotKey s}|\{join "," (map oblArgKey vec)}"

-- the unbound var ids that any pending `Num` obligation in [obls] constrains (the
-- operand monos recorded by recordIfaceObligation / the literal infer arm)
export
numConstrainedIds : List UObligation -> List Int
numConstrainedIds obls = flatMap numObligIds obls

numObligIds : UObligation -> List Int
numObligIds o = match o.oblProj
  OpMethodOcc _ _ occ _ =>
    if o.pred.iface.irName == "Num" then monoUnboundIds occ else []
  OpExactReturn request =>
    if o.pred.iface.irName == "Num" then
      monoUnboundIds request.mrrOccurrence
    else
      []
  OpProjected => []
  OpNumLit occ => monoUnboundIds occ

armNumGuard : GraphCtx -> NumGuard -> ArmedGuard
armNumGuard gctx guard = ArmedGuard {
  agWindow =
    goalWindowOf gctx (filterList (guardsDefaulting gctx) guard.ngGoals),
  agRigidIds = guard.ngRigidIds,
  agOuterBelow = guard.ngOuterBelow,
  agWithheld = Ref [],
}

-- In D3 clause 3's scope: arity two or more, and two or more distinct variables.
guardsDefaulting : GraphCtx -> UObligation -> Bool
guardsDefaulting gctx o =
  hasVectorArgs gctx o
    && listLen (dedupI (flatMap monoUnboundIds (uOblArgs gctx o))) > 1

-- Grounding [id] to Int leaves satisfiable every in-scope goal on it that is
-- satisfiable now.
defaultKeepsGoalsSatisfiable : ModuleCtx -> ArmedGuard -> Int -> Bool
defaultKeepsGoalsSatisfiable mctx guard id =
  allList
    (i => match IdMap.get i guard.agWindow.gwByIndex
      Some o => goalSatisfiableAfterDefault mctx guard id o
      None => True)
    (goalsOnVar guard.agWindow id)

-- A goal unsatisfiable with [id] open is unsatisfiable at every type, so
-- withholding [id] could not help it.
goalSatisfiableAfterDefault : ModuleCtx ->
  ArmedGuard ->
  Int ->
  UObligation ->
  Bool
goalSatisfiableAfterDefault mctx guard id o =
  let args = map normalize (uOblArgs mctx.mcGraph o)
  if not (containsI id (flatMap monoUnboundIds args)) then
    True
  else
    let after = map (cohApply (Ref [(id, tconBuiltin "Int")])) args
    let rigidIds = outerRigidIds guard.agOuterBelow args guard.agRigidIds
    goalSatisfiable mctx rigidIds o after
      || not (goalSatisfiable mctx rigidIds o args)

-- Some instance head unifies with [args], [rigidIds] held rigid and the
-- instance's variables fresh, or a predicate in scope is one the goal can become.
goalSatisfiable : ModuleCtx -> OrdMap Unit -> UObligation -> List Mono -> Bool
goalSatisfiable mctx rigidIds o args =
  isNonEmptyL
      (goalCandidates mctx rigidIds args (goalRows mctx o.pred.iface args))
    || givenReachable mctx rigidIds o.pred.iface args o.uoScope

-- D1: one operation performs defaulting first, then ambiguity registration.  It
-- returns the candidates D3 clause 3 withheld, for the boundary's verdict.
export
finalizeNumBoundary : DynCtx -> NumBoundary -> List Mono
finalizeNumBoundary dyn boundary =
  let guard = armNumGuard dyn.dcModule.mcGraph boundary.nbGuard
  let defaultOwnerPolicy = match boundary.nbDisposition
    NumBoundaryOwnedMember owner => Some owner
    NumBoundaryOwnedGroup owner => Some owner
    NumBoundaryOwnedScc _ => None
    NumBoundaryOwnedMethodBody owner => Some owner
  let ambiguityOwner = match boundary.nbDisposition
    NumBoundaryOwnedMember owner => Some owner
    NumBoundaryOwnedGroup owner => Some owner
    NumBoundaryOwnedScc owner => Some owner
    NumBoundaryOwnedMethodBody owner => Some owner
  match boundary.nbDisposition
    NumBoundaryOwnedMember owner => match boundary.nbMembers
      [member] =>
        defaultAmbiguousNumWith
          dyn
          defaultOwnerPolicy
          guard
          (numGoalsByVar boundary.nbDefaultObls)
          (unprotectedNumCandidates
            boundary.nbSurvivingIds
            boundary.nbDefaultObls)
          member
        handOffNumVars
          dyn.dcModule
          owner
          (monoUnboundIds member)
          boundary.nbGuard.ngGoals
      _ => panic "NumBoundaryOwnedMember must carry exactly one member"
    NumBoundaryOwnedGroup owner =>
      handOffNumVars
        dyn.dcModule
        owner
        (flatMap monoArrowUnboundIds boundary.nbMembers)
        boundary.nbGuard.ngGoals
      handOffPartialVars
        dyn.dcModule
        owner
        boundary.nbMembers
        boundary.nbGuard.ngGoals
    NumBoundaryOwnedScc _ =>
      defaultGroupNumWith
        dyn
        defaultOwnerPolicy
        guard
        boundary.nbSurvivingIds
        boundary.nbDefaultObls
        boundary.nbMembers
      defaultEachMemberWith
        dyn
        defaultOwnerPolicy
        guard
        boundary.nbSurvivingIds
        boundary.nbDefaultObls
        boundary.nbMembers
    NumBoundaryOwnedMethodBody _ => match boundary.nbMembers
      [_] =>
        defaultBodyLocalNumWith
          dyn
          defaultOwnerPolicy
          guard
          boundary.nbSurvivingIds
          boundary.nbDefaultObls
      _ => panic "NumBoundaryOwnedMethodBody must carry exactly one member"
  match ambiguityOwner
    Some owner =>
      registerAmbiguousConstraintsOwnedBy
        dyn.dcModule
        owner
        boundary.nbGuard.ngOuterBelow
        boundary.nbAmbiguityObls
        boundary.nbMembers
    None => ()
  !guard.agWithheld

-- The Num roots a local binding or `where` component does not keep ([keptIds]) are
-- the enclosing boundary's.  A key literal the binding consumes is no scheme's and
-- no caller's, but its goals may still connect it to variables that boundary
-- settles, and it determines before it defaults.  A numeral a `where` value holds
-- (`scale = 100`) has one type, which a sibling or the enclosing body fixes.  They are lowered to the enclosing level, as `lowerToCurrent` lowers
-- a value-restricted type, so that boundary owns them.  A deeper root is an inner
-- binding's and stays where it is.  [goals] are those of both windows: a use of a
-- constrained local poses its `Num` as a call's.
handOffNumVars : ModuleCtx -> Int -> List Int -> List UObligation -> Unit
handOffNumVars mctx owner keptIds goals =
  each
    (o =>
      if o.pred.iface.irName == "Num" then
        each
          (cell =>
            if not (containsI (tyvarId cell) keptIds) then
              lowerOwnedRoot mctx owner (TVar cell))
          (flatMap monoVarCells (uOblArgs mctx.mcGraph o)))
    goals

-- A `where` component's members take one dictionary prefix (DICT-SEMANTICS §4
-- `gen-rec`), so a goal on a variable the type of some member lacks has a use that
-- supplies its dictionary to that member only where the goals join the variable to one
-- the member's type mentions (§4.1 G5).  Any other such variable is the enclosing
-- boundary's to settle, as a numeral outside every arrow is (`handOffNumVars`).  A
-- variable no goal mentions takes no dictionary and generalizes.
--
-- The variables a set of goals joins are kept or handed off together.  A goal that
-- also mentions a variable of the component's own that is in no member's type is no
-- use's to determine, so its set is handed off.
export
handOffPartialVars : ModuleCtx -> Int -> List Mono -> List UObligation -> Unit
handOffPartialVars _mctx _ ([] | [_]) _ = ()
handOffPartialVars mctx owner members goals =
  let handed = uncarriedVars mctx owner members goals
  if not (IdMap.isEmpty handed) then
    each
      (o =>
        each
          (cell =>
            if IdMap.has (tyvarId cell) handed then
              lowerOwnedRoot mctx owner (TVar cell))
          (flatMap monoVarCells (uOblArgs mctx.mcGraph o)))
      goals

-- The variables of [members]' types, those at level [owner] or deeper, that [goals]
-- mention and no use of the members can answer for (`handOffPartialVars`).
export
uncarriedVars : ModuleCtx ->
  Int ->
  List Mono ->
  List UObligation ->
  Map Int Unit
uncarriedVars _mctx _ ([] | [_]) _ = IdMap.empty
uncarriedVars mctx owner members goals =
  let ownIds t =
    monoUnboundVarLevels t |> filterList (v => snd v >= owner) |> map fst
  let holders =
    fold
      (acc (m, t) => fold (fileHolder m) acc (dedupI (ownIds t)))
      IdMap.empty
      (indexed members)
  let size = listLen members
  let partials = IdMap.filterWithKey (_ ms => listLen ms < size) holders
  let filePartials joins o =
    let ids = dedupI (flatMap ownIds (uOblArgs mctx.mcGraph o))
    match filterList (i => IdMap.has i partials) ids
      [] => joins
      partial =>
        let joined = PartialJoin {
          pjIds = partial,
          pjShared = listLen partial < listLen ids,
          pjUntyped = anyList (i => not (IdMap.has i holders)) ids,
        }
        fold
          (m i => IdMap.insert i (joined :: optionOr [] (IdMap.get i m)) m)
          joins
          partial
  handedOffVars holders size (fold filePartials IdMap.empty goals)

fileHolder : Int -> Map Int (List Int) -> Int -> Map Int (List Int)
fileHolder m holders i =
  IdMap.insert i (m :: optionOr [] (IdMap.get i holders)) holders

-- What one goal says of the variables [pjIds] that only some members' types mention:
-- whether it also mentions one that every member's does, and one that none does.
data PartialJoin = PartialJoin {
  pjIds : List Int,
  pjShared : Bool,
  pjUntyped : Bool,
}

-- The variables of [joins], the goals of each variable only some members mention, in
-- the sets that some goal leaves to no use or some member is not joined to.
-- [holders] gives the members, [size] in all, whose types mention each variable.
handedOffVars : Map Int (List Int) ->
  Int ->
  Map Int (List PartialJoin) ->
  Map Int Unit
handedOffVars holders size joins =
  let step (seen, handed) i =
    if IdMap.has i seen then
      (seen, handed)
    else
      let ids =
        joinedVars
          (j => flatMap (g => g.pjIds) (optionOr [] (IdMap.get j joins)))
          (IdMap.insert i () IdMap.empty)
          [i]
      let found = flatMap (j => optionOr [] (IdMap.get j joins)) ids
      let reached =
        idSetOf
          (flatMap (j => optionOr [] (IdMap.get j holders)) ids)
          IdMap.empty
      let carried =
        not (anyList (g => g.pjUntyped) found)
          && (anyList (g => g.pjShared) found || IdMap.size reached == size)
      (idSetOf ids seen, if carried then handed else idSetOf ids handed)
  snd (fold step (IdMap.empty, IdMap.empty) (IdMap.keys joins))

-- [queue] and the variables [joinedTo] leads to from it, beside those of [seen].
export
joinedVars : (Int -> List Int) -> Map Int Unit -> List Int -> List Int
joinedVars _ _ [] = []
joinedVars joinedTo seen (i :: rest) =
  let next = filterList (j => not (IdMap.has j seen)) (dedupI (joinedTo i))
  i :: joinedVars joinedTo (idSetOf next seen) (next ++ rest)

-- The member rule: ground each of [candidates] (`unprotectedNumCandidates` of [obls])
-- that [t] mentions outside its arguments.  [goals] is `numGoalsByVar` of those
-- obligations.  A candidate grounded since they were read
-- is in no type, so members may share one reading.
defaultAmbiguousNumWith : DynCtx ->
  Option Int ->
  ArmedGuard ->
  Map Int (Mono, Option Loc) ->
  List Int ->
  Mono ->
  Unit
defaultAmbiguousNumWith dyn ownerPolicy guard goals candidates t =
  let inT = monoUnboundIds t
  if isNonEmptyL inT then
    let argIds = monoArgUnboundIds t
    groundNumVarsWith
      dyn
      ownerPolicy
      guard
      goals
      (filterList
        (id => containsI id inT && not (containsI id argIds))
        candidates)

-- group-level defaulting: ground every unprotected Num-constrained var NOT reachable
-- from the group's arguments (`groupArgUnboundIds`).  [monos] = the group's member
-- placeholder monos; [obls] = ONLY this group's newly-added obligations (an earlier
-- group's already-generalized var must not be touched).  Unlike the member policy,
-- this does NOT require the var to appear in a member's type (a var consumed inside a
-- body surfaces in no type but must still ground — `let n = tag [1,2,3]`).  Mirrors
-- process_letrec_group's group_arg_ids over added_obligs/added_methods.
defaultGroupNumWith : DynCtx ->
  Option Int ->
  ArmedGuard ->
  OrdMap Unit ->
  List UObligation ->
  List Mono ->
  Unit
defaultGroupNumWith dyn ownerPolicy guard protectedIds obls monos =
  let argIds = groupArgUnboundIds monos
  let candidates = unprotectedNumCandidates protectedIds obls
  groundNumVarsWith
    dyn
    ownerPolicy
    guard
    (numGoalsByVar obls)
    (filterList (id => not (containsI id argIds)) candidates)

unprotectedNumCandidates : OrdMap Unit -> List UObligation -> List Int
unprotectedNumCandidates protectedIds obls =
  filterList
    (id => not (omHasKey (intToString id) protectedIds))
    (dedupI (numConstrainedIds obls))

-- D3 clause 2, the argument channel closed under connection: [base] plus the
-- variables of [members]' types, outside an argument position, that a
-- multi-variable goal of [guard] connects, transitively, to an argument-position
-- variable or to an enclosing binder's variable (one below the guard's
-- [ngOuterBelow]).  A caller fixes them through those goals, or the enclosing
-- binder's boundary does, so they are not defaulting candidates here.  Only
-- defaulting reads this set: improvement and determination keep the
-- declared-signature and unowned sets, since holding a connected variable rigid
-- there would stop the unique instance from fixing it.
export
tiedSurvivors : GraphCtx -> List Mono -> NumGuard -> OrdMap Unit -> OrdMap Unit
tiedSurvivors gctx members guard base =
  let enclosing =
    enclosingVarIds guard.ngOuterBelow (flatMap (uOblArgs gctx) guard.ngGoals)
  omFromNames
    (map intToString (connectedTiedIds gctx enclosing members guard.ngGoals))
    base

-- Closes a local binding's or `where` component's goals, those recorded since the two
-- marks, before its [members] generalize: the settle sequence of a top-level group
-- (DICT-SEMANTICS §6.3 D1), at the level just exited.  [disposition] says what becomes
-- of its `Num` variables.  D3 clause 3 reads the same goals, the variables of an
-- enclosing binder held rigid.  The sequence's one step comes back, to be taken again
-- once the goals' rows are solved.
export
settleLocalBoundary : DynCtx ->
  (Int -> NumBoundaryDisposition) ->
  List Mono ->
  Int ->
  Int ->
  Unit ->
  Unit
settleLocalBoundary dyn disposition members oblN0 callN0 =
  let mctx = dyn.dcModule
  let owner = mctx.mcCells.currentLevel.value + 1
  -- PERF: the window of a local nested N deep holds the goals of every local inside it.
  wRest mctx mctx.mcCells.implObls oblN0 (goalRestsOn mctx)
  wRest mctx mctx.mcCells.obls callN0 (goalRestsOn mctx)
  let addedObls = wLive mctx mctx.mcCells.implObls oblN0
  let goals = addedObls ++ wLive mctx mctx.mcCells.obls callN0
  let guard = NumGuard {
    ngGoals = goals,
    ngRigidIds = omEmpty,
    ngOuterBelow = Some owner,
  }
  let open =
    filterList (o => not (monoVectorClosed (uOblArgs mctx.mcGraph o))) goals
  let settle _ =
    settleLocalGoals
      dyn
      (chosenByLocalUses mctx (disposition owner) members guard addedObls)
      open
  settle ()
  let _ = finalizeNumBoundary dyn NumBoundary {
    nbDisposition = disposition owner,
    nbMembers = members,
    nbSurvivingIds = tiedSurvivors mctx.mcGraph members guard omEmpty,
    nbDefaultObls = addedObls,
    nbAmbiguityObls = addedObls,
    nbGuard = guard,
  }
  settle ()
  settle

-- The variables a goal rests on once no local boundary has anything left to do with it
-- (`wRest`): none for a closed one, and its one variable where a closed local quantifies
-- that.  A boundary acts on a goal for a variable of its own or of an enclosing binder,
-- which this one is not while it is free and deeper than the boundary, and a goal joins
-- two such variables only if it mentions both.  So a goal over two variables stays, and so
-- does one whose occurrence lacks the shape its method declares, which has no arguments
-- yet.
goalRestsOn : ModuleCtx -> UObligation -> Option (List (Ref Tyvar))
goalRestsOn mctx o =
  let args = uOblArgs mctx.mcGraph o
  let read = numObligIds o ++ flatMap monoUnboundIds (oblDispatchMonos o)
  match flatMap monoVarCells args
    [] if isNonEmptyL args
      && monoVectorClosed args
      && not (anyList hasOpenRow args)
      && isEmptyL read => Some []
    cell :: more =>
      let id = tyvarId cell
      if allList (c => tyvarId c == id) more
        && allList (== id) read
        && isDeeperThanOwner mctx cell
        && posedByLocalUses mctx.mcGraph [id] then
        Some [cell]
      else
        None
    _ => None

-- The variables of a local boundary's member types that what follows the boundary
-- chooses: a generalized member's uses, or, for one that keeps a single type, the
-- enclosing boundary.  An instance that happens to be the only one in scope fixes none
-- of them.  The one exception is a variable numeric defaulting would fix here
-- (`defaultAmbiguousNumWith`), which determination may settle first.
chosenByLocalUses : ModuleCtx ->
  NumBoundaryDisposition ->
  List Mono ->
  NumGuard ->
  List UObligation ->
  OrdMap Unit
chosenByLocalUses mctx disposition members guard obls =
  let typed = dedupI (flatMap monoUnboundIds members)
  let defaulted = match disposition
    NumBoundaryOwnedMember _ if isNonEmptyL typed =>
      let argIds = groupArgUnboundIds members
      filterList
        (id => not (containsI id argIds))
        (unprotectedNumCandidates
          (tiedSurvivors mctx.mcGraph members guard omEmpty)
          obls)
    _ => []
  omFromNames
    (map intToString (filterList (id => not (containsI id defaulted)) typed))
    omEmpty

connectedTiedIds : GraphCtx ->
  List Int ->
  List Mono ->
  List UObligation ->
  List Int
connectedTiedIds gctx enclosing members obls =
  match enclosing ++ groupArgUnboundIds members
    [] => []
    seedList =>
      let seeds = idSetOf seedList Map.empty
      let reached = connectedIds gctx seeds obls
      filterList
        (id => IdMap.has id reached && not (IdMap.has id seeds))
        (dedupI (flatMap monoUnboundIds members))

-- [seeds] grown by the variables of every goal of [obls] that meets them.
connectedIds : GraphCtx -> Map Int Unit -> List UObligation -> Map Int Unit
connectedIds gctx seeds obls =
  connectClosure
    seeds
    (filterList
      (ids => listLen ids > 1)
      (map (o => dedupI (flatMap monoUnboundIds (uOblArgs gctx o))) obls))

-- Each pass absorbs every vector that meets [reached] and keeps the rest for the
-- next pass, so a vector is absorbed at most once.
connectClosure : Map Int Unit -> List (List Int) -> Map Int Unit
connectClosure reached vectors = match absorbMeeting reached vectors [] False
  (grown, rest, True) => connectClosure grown rest
  (grown, _, False) => grown

absorbMeeting : Map Int Unit ->
  List (List Int) ->
  List (List Int) ->
  Bool ->
  (Map Int Unit, List (List Int), Bool)
absorbMeeting reached [] rest grew = (reached, rest, grew)
absorbMeeting reached (v :: vs) rest grew =
  if anyList (i => IdMap.has i reached) v then
    absorbMeeting (idSetOf v reached) vs rest True
  else
    absorbMeeting reached vs (v :: rest) grew

-- Not `IdMap.fromList`: it allocates a pair per id and needs a union with [acc].
export
idSetOf : List Int -> Map Int Unit -> Map Int Unit
idSetOf [] acc = acc
idSetOf (i :: more) acc = idSetOf more (IdMap.insert i () acc)

-- #518/#563: BODY-LOCAL defaulting — ground only Num-constrained roots absent from
-- [protectedIds], the boundary's explicit set of still-live determination channels.
-- Strictly narrower than group defaulting, and the distinction is
-- SOUNDNESS-CRITICAL at an impl-method body, which is why this is a separate
-- primitive rather than a reuse.
--
-- Group defaulting's exclusion filter is monoArgUnboundIds, which walks ONLY the
-- domains of the outermost arrow chain.  A var living in RETURN position — including
-- nested inside a return application — is invisible to it and gets ZERO protection.
-- At a let-group that is (mostly) benign: the binding generalizes, so a return-only
-- var is usually ambiguous anyway.  At an impl method body it is NOT, and the reason
-- is dict-passing: an impl method's OWN method-level constraint var
-- (`lift : Num b => a -> Box b`) is supplied by a DICT at the CALL SITE, so the
-- caller genuinely chooses it (`q : Box Float; q = lift 3` ⇒ b↦Float).  Grounding it
-- to Int here would permanently monomorphise a var the caller had already fixed —
-- MEASURED: `MkBox 0.0` before, `E-PANIC: floatToString: not a Float` after, i.e.
-- trading #518's S0 for a new one.  Return-position type params are exactly what
-- typeclass dispatch concentrates, so this site's density of the triggering shape is
-- far higher than a let-group's.
--
-- The impl boundary supplies only roots shared with its instance head or declared
-- method dictionaries. The generic-default boundary still supplies every root in
-- its declared method mono, preserving its existing policy until it gains the same
-- concrete construction context. #518's shape is the complement: the element var
-- of `s [1, 2]` in
-- `t _ = s [1, 2]` is consumed entirely inside the body and surfaces nowhere in
-- `t : Option2 Int -> Int`, so nothing outside the body can ever determine it.  That
-- var, and only that var, is what this grounds.
defaultBodyLocalNumWith : DynCtx ->
  Option Int ->
  ArmedGuard ->
  OrdMap Unit ->
  List UObligation ->
  Unit
defaultBodyLocalNumWith dyn ownerPolicy guard protectedIds obls =
  let candidates = unprotectedNumCandidates protectedIds obls
  groundNumVarsWith dyn ownerPolicy guard (numGoalsByVar obls) candidates

-- per-binding defaulting: run the member rule on each placeholder mono
defaultEachMemberWith : DynCtx ->
  Option Int ->
  ArmedGuard ->
  OrdMap Unit ->
  List UObligation ->
  List Mono ->
  Unit
defaultEachMemberWith dyn ownerPolicy guard protectedIds obls members =
  let candidates = unprotectedNumCandidates protectedIds obls
  if isNonEmptyL candidates then
    let goals = numGoalsByVar obls
    each
      (defaultAmbiguousNumWith dyn ownerPolicy guard goals candidates)
      members

-- RETPOS soundness — ambiguous interface constraint (run≠build hole).
-- A method obligation recorded inside a binding whose discriminating tyvar is
-- UNBOUND, UNANCHORED, and appears NOWHERE in the binding's generalized type is
-- genuinely ambiguous (`make`'s result var in `f x = reveal (make (reveal x))`,
-- `f : Thing a => a -> Int`: `make`'s var is tied to neither `a` nor the result).
-- No annotation determines the instance and, with ≥2 impls, eval vs emit default
-- to DIFFERENT impls — a silent run≠build miscompile (RETPOS-DISPATCH-DESIGN.md).
-- We REJECT it by handing the genuine ambiguous DISPATCH mono to the existing
-- undetermined-obligation path (registering it as a call obligation), which
-- rejects (ambiguousImplMsg) under the SAME exemptions (`undeterminedGoalExempt`)
-- and the SAME candidate count (`goalCandidates`) an undetermined call site already
-- gets (so a goal one instance determines is never over-rejected and `Num` stays on
-- its literal-defaulting path).  Four filters
-- keep this from firing on legitimately-deferred constraints:
--   • member-type membership (`monoUnboundIds`) — a var IN the
--     binding's type is determined by a caller/annotation;
--   • group LEVEL — a DEEPER var belongs to an inner let/where binding that already
--     generalized + checked it (its obligation merely leaks into our addedObls
--     window, e.g. `maximum`'s `where step` comparing at step's own element var);
--   • enclosing vars — at a local boundary, a var below its `ngOuterBelow` belongs to
--     an enclosing binder (`v`'s type in `g v = let s = v[0]`), judged where it lives;
--   • ANCHORED vars — a var that also appears inside a CONCRETE-HEADED dispatch mono
--     of this binding (`Set _a` from a `Set {…}` literal's FromEntries/Display) is
--     ground at emit by head-pinning, so it is sound-but-deferred, NOT ambiguous.
-- The obligation's record-site loc rides along (post-HM there is no construct).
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

-- Ownership is exact at lexical boundaries: an outer or deeper root survives.
-- None preserves the legacy SCC/body-local policy until graph-end defaulting (#2646)
-- can safely own the roots that exact SCC filtering would strand.
numDefaultOwnerAllows : Option Int -> Mono -> Bool
numDefaultOwnerAllows None _ = True
numDefaultOwnerAllows (Some level) m = match normalize m
  TVar r => match r.value
    Unbound _ owner => owner == level
    _ => False
  _ => False

-- Outer variable is not owned by boundary 7.
-- > numDefaultOwnerAllows (Some 7) (TVar (Ref (Unbound 91001 6)))
-- False
--
-- Exact owner is eligible.
-- > numDefaultOwnerAllows (Some 7) (TVar (Ref (Unbound 91002 7)))
-- True
--
-- Deeper variable is not owned by boundary 7.
-- > numDefaultOwnerAllows (Some 7) (TVar (Ref (Unbound 91003 8)))
-- False
--
-- Ownership follows the normalized root.
-- > numDefaultOwnerAllows (Some 7) (TVar (Ref (Link (TVar (Ref (Unbound 91004 7))))))
-- True
--
-- An owned method body defaults only a root minted in its own inference window.
-- > numDefaultOwnerAllows (Some 6) (TVar (Ref (Unbound 91005 6)))
-- True

-- Ground each id to Int by unifying the live var carrying it (found among the Num
-- operand monos of [goals], `numGoalsByVar` — refs alias post-unify, grounding any grounds all), unless
-- D3 clause 3 withholds it.
groundNumVarsWith : DynCtx ->
  Option Int ->
  ArmedGuard ->
  Map Int (Mono, Option Loc) ->
  List Int ->
  Unit
groundNumVarsWith dyn ownerPolicy guard goals xs0 = go xs0
  where
    go [] = ()
    go (id :: rest)
      | omHasKey
        (intToString id)
        dyn.dcModule.mcGraph.graphRun.localAbs.lasQuantified.value = go rest
    go (id :: rest) =
      match IdMap.get id goals
        Some (m, loc) =>
          if isUnboundVar id m && numDefaultOwnerAllows ownerPolicy m then
            groundOrWithhold (dynAtIfSome loc dyn) guard id m
        None => ()
      go rest

-- [dyn] is at the goal that made the variable numeric, so what `Int` contradicts is
-- reported there.
groundOrWithhold : DynCtx -> ArmedGuard -> Int -> Mono -> Unit
groundOrWithhold dyn guard id m =
  if defaultKeepsGoalsSatisfiable dyn.dcModule guard id then
    unifyIn dyn m (tconBuiltin "Int")
  else
    guard.agWithheld := m :: !guard.agWithheld

export
liveNumVarGo : Int -> List UObligation -> Option Mono
liveNumVarGo id obls = map fst (liveNumGoalOn id obls)

-- The numeric occurrence of variable [id] in the first goal that has one, with that
-- goal's span.
liveNumGoalOn : Int -> List UObligation -> Option (Mono, Option Loc)
liveNumGoalOn id = findMap (o => do
  occ <- numOccurrence o
  m <- findTvarInMono occ id
  Some (m, o.loc))

-- What `liveNumGoalOn` answers for each variable of [obls].  Grounding one variable
-- leaves the entry of every other as it was; its own no longer names a free variable.
numGoalsByVar : List UObligation -> Map Int (Mono, Option Loc)
numGoalsByVar obls =
  fold
    (acc o => match numOccurrence o
      None => acc
      Some occ =>
        fold
          (m cell => IdMap.insert (tyvarId cell) (TVar cell, o.loc) m)
          acc
          (monoVarCells occ))
    Map.empty
    (reverse obls)

isUnboundVar : Int -> Mono -> Bool
isUnboundVar id m = match normalize m
  TVar cell => tyvarId cell == id
  _ => False

numOccurrence : UObligation -> Option Mono
numOccurrence o = match o.oblProj
  OpMethodOcc _ _ occ _ if o.pred.iface.irName == "Num" => Some occ
  OpExactReturn request if o.pred.iface.irName == "Num" =>
    Some request.mrrOccurrence
  OpMethodOcc _ _ _ _ | OpExactReturn _ | OpProjected => None
  OpNumLit occ => Some occ

-- does some impl in the bucket have a RECEIVER (first head type) matching the single
-- dispatch mono [dm]?  (the call-obligation path carries only the receiver mono.)
bucketRecvMatch : List ImplRow -> Mono -> Bool
bucketRecvMatch [] _ = False
bucketRecvMatch ((ImplRow _ _ _ tys _ _ _) :: rest) dm = match tys
  recv :: _ => match matchTyMono recv dm
    Some _ => True
    None => bucketRecvMatch rest dm
  [] => bucketRecvMatch rest dm

-- #11 soundness (native obligation hole): check each constrained-fn CALL site's
-- instantiated obligation.  When `f : C a => …` is applied (`g = f "hello"`),
-- inferDictAtFound recorded (iface, the instantiated constraint mono) here.  After
-- inference the mono is ground: a CONCRETE-head mono (`String`) with no matching impl
-- is an ERROR; a still-polymorphic head (`a`, the obligation propagated to a further-
-- out caller — `id x = x; y = id 5`) is DEFERRED.  Exactly the accept/reject decision
-- of checkOneImplObligation's tail: it checks fun_constraints instantiated at the call.
-- Takes `List UObligation` (the call channel); checkOneCallObligation reads
-- (iface, occs, loc) from each record.
-- [deferNonGround] selects the ONE rule that genuinely differs between the two
-- obligation channels this single checker now serves (all GROUND rules — no-prelude-Num,
-- unimplementable-head, function-reject, accept/nested-reqs, reportNumOrNoImpl reframe —
-- are shared, which is the payoff).  False = the CALL channel: a non-ground obligation
-- runs checkUndeterminedObligations (the undetermined-goal verdict).  True = the retired IMPL
-- channel's semantics: a non-ground impl obligation DEFERS unconditionally (old
-- checkOneImplObligation step 7).  This is NOT a mode fork on elaboration — it is the
-- same fact the two checkers always encoded: the impl channel's genuinely-ambiguous
-- subset is caught out-of-band by registerAmbiguousConstraintsOwnedBy (which re-records the
-- escaped-unanchored var as a PCallSlot call obligation → the undetermined-goal verdict), so applying that verdict
-- to the impl channel directly would ALSO reject the benign non-ground impl obligations
-- (prelude interface-method occurrences: a bare receiver var recorded outside any
-- generalized-group-close window, so in neither deferrableVarIds nor the RETPOS pass) —
-- a spurious `Ambiguous instance` on essentially every program.  Adding those vars to
-- deferrableVarIds instead is UNSOUND: it is shared with the call channel's scheme exemption, and
-- the RETPOS-registered ambiguous var must stay OUT of it or the genuine ambiguity would
-- defer too.  So the disposition is per-channel, byte-identical to each retired checker.
-- Neither channel skips a repeat obligation: `checkOneCallObligation` runs on EVERY
-- obligation (#1330).  A skip keyed on (iface, every-arg-head-tycon) is unsound, because a
-- tuple's head tycon is `__tuple2__` regardless of element types: `Debug (Color,3)` and
-- `Debug (1,2)` would share a key, and skipping the second (a different-verdict sibling)
-- would suppress its checkNestedReqs `No impl Debug Color` reject → check-green,
-- run-CRASH.  The ONLY dedup is at EMISSION: `checkOneCallObligation`'s
-- `pushTypeErrorOnceAt` folds one rendered message at one expression to one report —
-- DICT-SEMANTICS §4.2 OD5.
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
      -- `uOblArgs`, NOT `o.pred.args`: an impl-channel obligation carries an EMPTY
      -- `pred.args` and projects its dispatch vector at CHECK time (see `OblProjection`).
      -- Reading the field directly makes every method-occurrence obligation inert here —
      -- `checkOneCallObligation` returns on `isEmptyL args` — which is SILENT.  Measured:
      -- with this line reading the field, `test/dict_fixtures/s6-2-t3-closed-goal-reported`
      -- flipped from its `T-AMBIGUOUS-INSTANCE` reject to an ACCEPT printing an
      -- order-decided 1-or-2, and `diff_compiler_dict_semantics_permute`'s
      -- differential was the only thing in the tree that caught it.
      let occs = uOblArgs mctx.mcGraph o
      let loc = o.loc
      match o.oblProj
        -- The ambiguity rule reads the present positions before the omitted
        -- variables can complete the goal.
        OpExactReturn request =>
          if methodReturnAmbiguousWithoutGiven mctx request then
            pushAmbiguityAt
              mctx
              False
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
                iface
                occs
                loc
                o.uoScope
          noteMethodReturnTrace mctx MRTChecked request None []
        _ =>
          checkOneCallObligation
            mctx
            deferNonGround
            univ
            iface
            occs
            loc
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
    Solved (GivenEvidence _ | SuperclassEvidence _ _) =>
      reportGivenAnswer
        (siteFor mctx)
        resolution.mrrWanted.predicate.predicateInterface
        (map normalize resolution.mrrWanted.predicate.predicateArguments)
        request.mrrLoc
        request.mrrScope
    Solved (InstanceEvidence _ _ prerequisites _) =>
      reportSelectedHeadRows
        (siteFor mctx)
        request.mrrLoc
        resolution.mrrWanted.predicate
        resolution.mrrSelectedRow
      checkSelectedReqs
        (siteFor mctx)
        univ
        resolution.mrrWanted.predicate.predicateInterface
        resolution.mrrWanted.predicate.predicateArguments
        request.mrrLoc
        request.mrrScope
        (map prerequisiteObligation prerequisites)
    Deferred _ _ => ()
    Insoluble wanted MissingInstance =>
      let iface = wanted.predicate.predicateInterface
      let args = map normalize wanted.predicate.predicateArguments
      if goalIsAmbiguous mctx iface args request.mrrScope then
        reportRefusedGoal mctx iface args request.mrrLoc request.mrrScope
      else
        pushNoImplError mctx iface request.mrrLoc args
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

-- A given in scope that answers the goal holds it to the given's own vector
-- (`reportGivenQualifiers`).  Which goals it answers is not a question of how much of
-- the goal is constructed: a goal over the binder's own type variables is answered by a
-- given and by nothing else, so every goal is asked, open or not.
reportGivenAnswer : SiteCtx ->
  IfaceRef ->
  List Mono ->
  Option Loc ->
  ScopeId ->
  Unit
reportGivenAnswer sx iface args loc scope =
  match givenVectorAt sx.sxModule.mcGraph iface args scope
    Some given => reportGivenQualifiers { sx | sxSite = loc } iface given args
    None => ()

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
  IfaceRef ->
  List Mono ->
  Option Loc ->
  ScopeId ->
  List (IfaceRef, List Mono) ->
  Unit
checkSelectedReqs sx univ iface args loc scope reqs =
  let start = reqWalkStart ()
  match reqWalkReported sx.sxModule loc (reqWalkEnter start iface args)
    Some entered =>
      checkReqObligations sx univ entered loc scope reqs
      checkSuperGoalReqs sx univ start iface args loc scope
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

-- [occs] is the predicate's whole argument vector.  At arity 1 the match test stays
-- receiver-only (`oblCallVerdict`, byte-identical to the pre-#607 behaviour: for a 1-param
-- interface the receiver IS the vector).  At arity >= 2 it is implMatchesU, which
-- matches the FULL head vector — the difference between "is there an impl of Ix whose
-- receiver is String" (yes-ish, vacuously) and "is there an impl of Ix for
-- (String, Bool)" (no).
checkOneCallObligation : ModuleCtx ->
  Bool ->
  ImplUniverse ->
  IfaceRef ->
  List Mono ->
  Option Loc ->
  ScopeId ->
  Unit
checkOneCallObligation mctx deferNonGround univ iface occs loc scope =
  let args = map normalize occs
  if isEmptyL args then
    ()
  else if iface.irName == "Num" && anyListM numUnimplementableHead args then
    -- P1 (#1446): the three `Num` tests in this checker and in
    -- `undeterminedGoalExempt` stay SPELLING tests, not identity tests against
    -- `builtinIfaceRef BNum`.  They select a DIAGNOSTIC/defaulting policy for the numeric
    -- class, and an identity test would change which programs take these arms the moment a
    -- second `Num` can exist — a behaviour change §7.1 U1 owns, not this re-key.  Today the
    -- two cannot differ: a user redeclaration of a prelude interface name is rejected
    -- outright (`Duplicate interface: Num`).

    pushNoImplError mctx iface loc args
  else if iface.irName == "Num"
    && not (builtinClassPresent mctx.mcGraph BNum) then
    -- No-prelude Num skip.  A grounded
    -- `Num Int` literal in a prelude-free program (bare-HM oracle, the prelude's `Num`
    -- absent) has no `impl Num Int`; without this guard the ground path below reports a
    -- spurious `No impl of Num for Int`, breaking `typecheck_main`/tc_probe oracle parity.
    -- #1539: the PRESENCE half is now `builtinClassPresent BNum` (was `ifaceRegistered
    -- "Num"`), per DICT §8 I7 qualification 4 — see `recordIfaceObligation`.  The SPELLING
    -- half (`iface.irName == "Num"`) deliberately stays a spelling test, exactly as the
    -- note above requires: the two halves ask different questions, and only the
    -- presence half is what #1539 owns.
    ()
  else match givenVectorAt mctx.mcGraph iface args scope
    -- A given precedes instance selection (DICT-SEMANTICS §3), whatever the goal's shape
    -- and the instances in scope.  A goal that one answers must match the given's own
    -- vector, and only a given is evidence at a row that the binder's caller chooses.
    Some given =>
      reportGivenQualifiers { siteFor mctx | sxSite = loc } iface given args
    None => checkUngivenCall mctx deferNonGround univ iface args loc scope

-- [checkOneCallObligation] for a goal no given answers.
checkUngivenCall : ModuleCtx ->
  Bool ->
  ImplUniverse ->
  IfaceRef ->
  List Mono ->
  Option Loc ->
  ScopeId ->
  Unit
checkUngivenCall mctx deferNonGround univ iface args loc scope =
  if not (allConcreteHeads args) then
    -- The ONE per-channel branch (the call and impl channels differ only here).  IMPL channel
    -- (deferNonGround) defers a non-ground obligation unconditionally; the signed-body
    -- coverage census below verifies that its complete predicate is declared.  CALL
    -- channel gives the goal the undetermined-goal verdict.

    if not deferNonGround then
      checkUndeterminedObligations mctx iface args loc scope
    holdReducedGoal (siteFor mctx) univ (reqWalkStart ()) iface args loc scope
  else match oblCallVerdict univ iface args
    -- #1867 (S1): A truncated goal is under-determined, not decidable here.
    -- `recordCallObligations` records one obligation per SHATTERED per-tyvar dict slot,
    -- so a call to `useIx : (Ix a Char, Ix a Bool) => a -> Int` records the 1-ary goal
    -- `Ix Int` — the SECOND parameter of a two-parameter predicate is simply dropped.
    -- Its own header says this is deliberate ("widening this to a joint vector … moves
    -- emitted arity"), and it is: the JOINT obligation for the same predicate is recorded
    -- separately by `declaredSchemeOblsFor`/`declaredOblMixed` and reaches this checker
    -- with the full vector (`Ix Int Bool`, `Ix Int Char`), where it decides correctly.
    -- What was NOT safe is letting the truncated goal ALSO decide.  Below,
    -- `oblCallVerdict` at arity 1 matches on the receiver alone (`bucketRecvMatch`),
    -- so `Ix Int` matches BOTH `impl Ix Int Char` and `impl Ix Int Bool`;
    -- `checkNestedReqs` then poses that 1-ary goal to the min⊑ selector
    -- (`reqObligationsFor` → `findMatchingImplReqsU` → `pickMostSpecificEntry`), which
    -- finds two ⊑-incomparable candidates and reports `T-AMBIGUOUS-INSTANCE`.  MEASURED:
    -- that reject is the whole of #1867 — trace order at the base was
    -- `RECOBL Ix ×2` → `CHKOBL Ix nargs=1 args=Int` → `AMBIGOVERLAP-FIRE ngoals=1 ncands=2`
    -- → `RECERR T-AMBIGUOUS-INSTANCE`, with the correct 2-ary goals checked separately and
    -- silently accepting.  `medaka check` never surfaced it and `run`/`build` rejected the
    -- program unlocated (the #1812 surface).
    -- The gate is "some impl of this interface declares more head types than the goal
    -- CARRIES", not "arity 1".  A genuine 1-parameter interface has no impl head longer
    -- than 1, so this arm cannot fire for it and every existing 1-ary verdict is
    -- byte-identical.  [W-QUIETER] check: nothing goes silent that was decidable here —
    -- the truncated goal was never decidable (it cannot see the dropped argument), and
    -- the joint goal that CAN decide is checked on the same channel.  Negative controls,
    -- all still rejected with a located diagnostic: an unsatisfiable declared context
    -- (`No impl of Ix for Int Bool`), the same with the constraint INFERRED rather than
    -- declared, and a conditional two-parameter instance whose `requires` fails
    -- (`No impl of Tag for Color`, i.e. `checkNestedReqs` still runs — via the joint goal).
    -- Measured firings across `stdlib/list.mdk` and `compiler/driver/medaka_cli.mdk`: 0.
    -- Regression: test/dict_fixtures/s-nary-truncated-goal-not-ambiguous (accept) and
    -- s-nary-truncated-goal-joint-rejects (reject).
    -- ⚡ PERF (#1974): the truncation gate and the match test below read THE SAME two
    -- buckets, so they are answered from ONE pair of lookups (`oblCallVerdict`) rather
    -- than one pair per question.  Each `mregLookupK` is a full tree walk over the
    -- bucket map, and the doubled lookups cost ~70 MB of extra garbage at N=400 modules and ~22% of the whole
    -- `typecheck` stage on `diff_compiler_perf_scaling.sh`'s modules shape — enough to
    -- push its TIME arm over the gate's 3.0x-per-doubling ceiling (measured 1.63 s -> 1.28 s
    -- at N=400 with the gate stubbed out).  The VERDICTS are byte-identical: same buckets,
    -- same concrete-then-headless order, same two tests, truncation still asked FIRST and
    -- over BOTH buckets.

    -- truncated goal — defer to the joint obligation (see the block above).
    None => ()
    -- Recurse into a matched CONDITIONAL instance's `requires` (`impl Display (a, b)
    -- requires Display a, Display b`) so an unsatisfied element constraint surfaces
    -- (`main = (Red, 5)` → `No impl of Display for Color`) instead of the head-only
    -- match silently accepting (→ null element dict → SIGSEGV at runtime).
    Some True =>
      checkNestedReqs (siteFor mctx) univ (reqWalkStart ()) iface args loc scope
    Some False => checkOneCallObligationNoImpl mctx iface args loc scope

-- the no-impl tail of `checkUngivenCall` — reached when the goal is neither a
-- truncation nor matched by any impl.  Extracted verbatim so `oblCallVerdict`'s three
-- verdicts can be a `match` without duplicating it; the two arms below are unchanged.
checkOneCallObligationNoImpl : ModuleCtx ->
  IfaceRef ->
  List Mono ->
  Option Loc ->
  ScopeId ->
  Unit
checkOneCallObligationNoImpl mctx iface args loc scope =
  -- #1939 / #1938 (OPEN WORLD): `allConcreteHeads` is not groundness, and only
  -- GROUNDNESS LICENSES A REJECT HERE.  It asks whether every argument has a head
  -- TYCON, which `Wrap a` satisfies while still carrying a variable — so a goal like
  -- `Tag (Wrap a)` walks past the defer gate above and is rejected against the impls of
  -- THIS load graph, which never contains the module's dependents.  This is the SAME
  -- closed-world reading `residualRefutableNow` carries, reached by the other channel,
  -- and it owns the SINGLE-PARAMETER half of both issues (a 1-ary goal is discharged
  -- here; the mixed/n-ary vector goes out as a residual).  MEASURED at slice 1's head
  -- `7941e5fe` with `residualRefutableNow` already fixed:
  --   * `f : Tag (Wrap a) => Wrap a -> String ; f x = tag x` — declared, never called,
  --     legal — still rejected at its own definition.
  --   * `medaka check lib.mdk`, where `lib` infers `Tag (Wrap α)` for
  --     `describe x = tag (Wrap x)` and the satisfying `impl Tag (Wrap Int)` lives in a
  --     module that IMPORTS `lib` — still rejected.
  -- The gate is five conjuncts and each one is paid for.  Bare openness is not
  -- enough.  The three below are slice 2's; the LANDING-SITE pair the fix round added
  -- (review S0-1 / S0-2 / S2-5) is derived on `goalDefersOpenWorld`'s own header, where
  -- the three exit-0 type-confused-dict programs they refuse are written out:
  --   * `monoVectorClosed` — a closed goal cannot instantiate further, so its verdict
  --     is the one the use site would reach anyway.  Keep rejecting those.
  --   * `monoHeadIsDecl` — §8 I6.1's rigid-variable forgery.  `headTyconMono` hands a
  --     bare `TRigid n` out as `HkRigid n`, so `allConcreteHeads` reads `Q zzz` (an
  --     UNDECLARED data-field variable, quantified by nothing) as concrete.  Without
  --     this conjunct such a goal becomes a SILENT ACCEPT; resolve refuses the
  --     declaration (`R-UNBOUND-TYPE-VAR`), so a drive over a refused program alone
  --     poses it.  [W-QUIETER]: that is a severity INCREASE, not
  --     a fix, and it is the reason this arm is not the one-line `not
  --     (monoVectorClosed args)`.
  --   * `deferrableVarIds` — the scheme exemption's own test, one arm up in
  --     `undeterminedGoalExempt`: a goal whose variables NO enclosing scheme
  --     quantifies has nowhere to defer TO, and dropping it would green a program the
  --     emitter builds a null dict for.  A DECLARED CONTEXT'S variables are not
  --     `TRigid` at this site — MEASURED: `g : Tag (Wrap a) => …` reaches here carrying
  --     `Tag (Wrap TVar#736)`, an ordinary unbound cell, so this test is a REAL one for
  --     the declared channel and passes because the id genuinely is deferrable.  (The
  --     end-of-sprint review's S0-2 asserted the opposite and called this conjunct
  --     vacuous for a declared context; it is vacuous only for a goal whose openness is
  --     ALL rigid — S2-5's nested-rigid shape, which conjunct 3 now covers.)
  if goalDefersOpenWorld mctx scope iface args then
    ()
  else if any (isPoisoned mctx) (flatMap monoUnboundIds args) then
    -- A variable of the goal is one an earlier diagnostic explained.
    ()
  else if goalIsAmbiguous mctx iface args scope then
    reportRefusedGoal mctx iface args loc scope
  else
    -- reportNumOrNoImpl is a strict superset
    -- of pushNoImplError — it reframes a ground `Num`-obligation tracing to a numeric
    -- LITERAL (loc-keyed `numlitReframeLoc`, not prov-keyed) into `T-TYPE-MISMATCH`, and
    -- degrades to pushNoImplError verbatim for any non-literal (every call obligation) —
    -- so this restores the impl channel's literal-mismatch diagnostic quality byte-for-byte.

    reportNumOrNoImpl mctx iface args loc

-- #1867 + PERF (#1974): the ONE call-obligation verdict, answered from ONE pair of
-- bucket lookups.  It fuses two questions over THE SAME buckets, the truncation test
-- and the match test, which asked separately would each re-mint (and re-RENDER, see
-- `ieInsertRowAt`) its registry key:
--   `None`       — the goal is a TRUNCATION of a k-parameter predicate, k > its own
--                  arity: some impl of [iface] this goal could reach declares more head
--                  types than the goal carries.  Scoped to arity 1 because that is the
--                  only truncation any producer mints — `recordCallObligations` shatters
--                  a predicate into ONE obligation per dict slot, each carrying a single
--                  mono; every other goal on this channel is a whole vector.  See
--                  `checkOneCallObligation`'s block for the verdict this decides and why
--                  deferring is not a [W-QUIETER] regression.
--   `Some True`  — some impl matches (receiver-only at arity 1, full head vector above).
--   `Some False` — no impl matches.
-- Order is semantic and unchanged.  The truncation question is still asked FIRST and
-- over BOTH buckets (concrete receiver-head bucket, then the iface's headless bucket) —
-- a goal that is truncated defers even when the concrete bucket would have matched it.
-- The headless bucket is still read only when the concrete one did not already answer
-- "truncated", exactly as the old `||` short-circuited; it is then REUSED by the match
-- test instead of being looked up again.  No third universe, no new registry read.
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
checkUndeterminedObligations : ModuleCtx ->
  IfaceRef ->
  List Mono ->
  Option Loc ->
  ScopeId ->
  Unit
checkUndeterminedObligations mctx iface args loc scope =
  let rigidIds = mctx.mcCells.declaredSigVarIds.value
  if not (undeterminedGoalExempt mctx iface args scope)
    && isEmptyL (sigCellsOf rigidIds (flatMap monoVarCells args)) then
    reportRefusedGoal mctx iface args loc scope

-- The verdict on a goal no scope can still answer.
reportRefusedGoal : ModuleCtx ->
  IfaceRef ->
  List Mono ->
  Option Loc ->
  ScopeId ->
  Unit
reportRefusedGoal mctx iface args loc scope =
  reportUndeterminedGoal
    mctx
    mctx.mcCells.declaredSigVarIds.value
    (goalWindowOf mctx.mcGraph [])
    iface
    args
    scope
    loc

-- Whether an unmatched goal is an undetermined one with two impls or more to choose
-- between (`reportUndeterminedGoal`).  The matchers bind no variable of a goal, so an
-- open goal several impls would accept fails to match just as one no impl accepts does.
-- Asked only of a goal already refused, so a variable some scheme quantifies counts as
-- open here: a member of a recursive group leaves a variable that only another member's
-- type mentions out of its own scheme, and its uses then pose the goal with it.
goalIsAmbiguous : ModuleCtx -> IfaceRef -> List Mono -> ScopeId -> Bool
goalIsAmbiguous mctx iface args scope =
  let rigidIds = mctx.mcCells.declaredSigVarIds.value
  match goalCandidates mctx rigidIds args (goalRows mctx iface args)
    [] => False
    unifying =>
      isEmptyL (sigCellsOf rigidIds (flatMap monoVarCells args))
        && not (goalJudgedElsewhere mctx iface args scope)
        && reachesMany
          (verdictReach
            mctx
            rigidIds
            (goalWindowOf mctx.mcGraph [])
            iface
            args
            scope
            unifying)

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
verdictReach : ModuleCtx ->
  OrdMap Unit ->
  GoalWindow ->
  IfaceRef ->
  List Mono ->
  ScopeId ->
  List (ImplRow, List (Int, Mono)) ->
  GoalReach
verdictReach mctx rigidIds window iface args scope unifying =
  match goalReach args (verdictCandidates mctx window args unifying)
    ReachOne row if givenRulesOut mctx rigidIds iface args scope row =>
      ReachMany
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
-- instance is `T-NO-IMPL`: no later binding can satisfy it.  Two or more counted
-- candidates with no stable minimum is `T-AMBIGUOUS-INSTANCE`: the goal has no
-- type to choose its dictionary by.  One candidate, or a stable minimum,
-- determines the goal, and is its evidence (`noteVerdictRow`).
reportUndeterminedGoal : ModuleCtx ->
  OrdMap Unit ->
  GoalWindow ->
  IfaceRef ->
  List Mono ->
  ScopeId ->
  Option Loc ->
  Unit
reportUndeterminedGoal mctx rigidIds window iface args scope loc =
  match goalCandidates mctx rigidIds args (goalRows mctx iface args)
    [] =>
      reportUndeterminedNoImpl
        mctx
        (reachableGivens mctx rigidIds iface args scope)
        iface
        args
        loc
    unifying => reportIfMany mctx rigidIds window iface args scope loc unifying

reportIfMany : ModuleCtx ->
  OrdMap Unit ->
  GoalWindow ->
  IfaceRef ->
  List Mono ->
  ScopeId ->
  Option Loc ->
  List (ImplRow, List (Int, Mono)) ->
  Unit
reportIfMany mctx rigidIds window iface args scope loc unifying =
  match verdictReach mctx rigidIds window iface args scope unifying
    ReachMany =>
      verdictCandidates mctx window args unifying
        |> map (fst >> ieRowTys)
        |> pushBoundaryAmbiguity mctx rigidIds args loc iface.irName
    ReachOne row => noteVerdictRow mctx iface args row
    ReachNone => ()

-- Files the instance [row] a verdict reached for a goal it leaves open, so the goal's
-- route and its hold read the instance the verdict counted, with the goals of its own
-- boundary, rather than count again without them (`determinedGoalInstance`).  One whose
-- head the goal differs from in a row or an authority alone is filed for the hold to
-- refuse.
noteVerdictRow : ModuleCtx -> IfaceRef -> List Mono -> ImplRow -> Unit
noteVerdictRow mctx iface args row =
  if rowHeadMatchesShape args row
    && isNone (determinedGoalInstance mctx iface args) then
    fileDeterminedRow mctx row args

-- DIAGNOSTIC-CODES-DESIGN `T-NO-IMPL` for an undetermined goal, each variable rendered
-- as `_`.  [givens] are the predicates in scope the goal could still become.
export
reportUndeterminedNoImpl : ModuleCtx ->
  List (List Mono) ->
  IfaceRef ->
  List Mono ->
  Option Loc ->
  Unit
reportUndeterminedNoImpl mctx givens iface args loc =
  undeterminedNoImpl mctx givens iface args loc
  -- The report explains the goal's variables, so a later check of the same goal
  -- does not print it again with letters.
  poisonVars mctx (flatMap monoUnboundIds args)

undeterminedNoImpl : ModuleCtx ->
  List (List Mono) ->
  IfaceRef ->
  List Mono ->
  Option Loc ->
  Unit
undeterminedNoImpl mctx _ iface [a] loc =
  let shown =
    if isUnboundTvar a then [a] else withHoles mctx.mcGraph (_ => True) [a]
  pushUndeterminedNoImpl mctx iface loc [a] shown
undeterminedNoImpl mctx givens iface args loc
  | malformedImplAnswers mctx iface args = noteMalformedImplAnswer mctx loc
  | otherwise =
    pushTypeErrorOnceAt
      mctx
      TNoImpl
      loc
      (undeterminedNoImplMsg
        mctx.mcGraph
        (ifaceLabelHere mctx iface)
        (map (typesHere mctx) givens)
        (typesHere mctx args))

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
    let window = goalWindowOf mctx.mcGraph obls
    each (o => undeterminedVectorVerdict mctx rigidIds liveIds window o) obls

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
        reportUndeterminedGoal
          mctx
          declaredIds
          window
          o.pred.iface
          args
          o.uoScope
          o.loc
        holdAnsweredGoal
          window
          (siteFor mctx)
          mctx.mcCells.residualUnivRef.value
          o.pred.iface
          args
          o.loc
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
  IfaceRef ->
  List Mono ->
  Option Loc ->
  ScopeId ->
  Unit
holdAnsweredGoal window sx univ iface args loc scope =
  holdDeterminedGoal
    window
    AndSupers
    sx
    univ
    (reqWalkStart ())
    iface
    args
    loc
    scope

-- [window] is the boundary's goal window.  A goal on a live variable waits for
-- quiescence (`judgeQuiescentGoals`) with the boundary's [rigidIds] and [window].
-- So does one whose only open variables the boundary holds, when one of them is live
-- (an argument position of a non-generalized member): no group of the module owns it,
-- and only the graph can still ground it (`judgeLiveGoals`).
export
undeterminedVectorVerdict : ModuleCtx ->
  OrdMap Unit ->
  OrdMap Unit ->
  GoalWindow ->
  UObligation ->
  Unit
undeterminedVectorVerdict mctx rigidIds liveIds window o =
  let args = map normalize (uOblArgs mctx.mcGraph o)
  let ids = flatMap monoUnboundIds args
  let isLive = i => omHasKey (intToString i) liveIds
  if undeterminedGoalExempt mctx o.pred.iface args o.uoScope then
    ()
  else if anyList (i => boundaryOwnsOpen mctx rigidIds i) ids then
    if anyList isLive ids then
      mctx.mcCells.quiescentGoalsRef :=
        (rigidIds, window, o) :: mctx.mcCells.quiescentGoalsRef.value
    else if isEmptyL (sigCellsOf rigidIds (flatMap monoVarCells args)) then
      reportUndeterminedGoal
        mctx
        rigidIds
        window
        o.pred.iface
        args
        o.uoScope
        o.loc
    else
      reportMixedGoalAmbiguity
        mctx
        rigidIds
        window
        o.pred.iface
        args
        o.uoScope
        o.loc
  else if anyList isLive ids then
    mctx.mcCells.heldLiveGoalsRef :=
      (rigidIds, window, o) :: mctx.mcCells.heldLiveGoalsRef.value

-- Quiescence defaulting (DICT-SEMANTICS §6.3 D1, §6.2 T4): a live `Num` root no
-- module of the graph grounded defaults to `Int`, unless D3 clause 3 withholds it.
-- Every group of every module has closed, so no channel is left to determine it.
export
defaultLiveNumRoots : ModuleCtx -> Unit
defaultLiveNumRoots mctx =
  let g = mctx.mcGraph.graphRun
  let roots = g.liveNumRoots.value
  if isNonEmptyL roots then
    let guard = armNumGuard mctx.mcGraph NumGuard {
      ngGoals = g.liveNumGoals.value,
      ngRigidIds = omEmpty,
      ngOuterBelow = None,
    }
    each
      (m => match normalize m
        TVar cell =>
          let id = tyvarId cell
          let loc = andThen (liveNumGoalOn id g.liveNumGoals.value) snd
          groundOrWithhold (dynAtIfSome loc (dynFor mctx)) guard id m
        _ => ())
      roots
  g.liveRoots := []
  g.liveNumRoots := []
  g.liveNumGoals := []

-- A goal that mentions both a rigid variable and one only this boundary could have
-- fixed.  Whatever the enclosing scope instantiates the rigid variable to, the
-- other stays open, so two or more instances reachable under some instantiation
-- with no stable minimum is `T-AMBIGUOUS-INSTANCE` (§6.2 T4).  Fewer is left
-- unjudged here: whether the rigid variable can take that instance's type is the
-- impl-body and signature checks' question.
reportMixedGoalAmbiguity : ModuleCtx ->
  OrdMap Unit ->
  GoalWindow ->
  IfaceRef ->
  List Mono ->
  ScopeId ->
  Option Loc ->
  Unit
reportMixedGoalAmbiguity mctx rigidIds window iface args scope loc =
  goalCandidates mctx omEmpty args (goalRows mctx iface args)
    |> reportIfMany mctx rigidIds window iface args scope loc

-- A prerequisite entered on its parent's walk; a repeated or out-of-fuel one is
-- reported at its site and is not a goal of the boundary.
export
prerequisiteOnWalk : ModuleCtx ->
  ReqWalk ->
  UObligation ->
  List (UObligation, ReqWalk)
prerequisiteOnWalk mctx walk g =
  let step = reqWalkEnter walk g.pred.iface (map normalize g.pred.args)
  match reqWalkReported mctx g.loc step
    Some next => [(g, next)]
    None => []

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
      let window = goalWindowOf mctx.mcGraph obls
      each (o => withheldVectorVerdict mctx rigidIds window o) held

-- The goals of [obls] that mention a still-open variable of [withheld].
withheldGoals : GraphCtx -> List Mono -> List UObligation -> List UObligation
withheldGoals gctx withheld obls =
  let heldIds = idSetOf (flatMap monoUnboundIds withheld) Map.empty
  filterList
    (o =>
      anyList
        (i => IdMap.has i heldIds)
        (flatMap monoUnboundIds (uOblArgs gctx o)))
    obls

withheldVectorVerdict : ModuleCtx ->
  OrdMap Unit ->
  GoalWindow ->
  UObligation ->
  Unit
withheldVectorVerdict mctx rigidIds window o =
  let args = map normalize (uOblArgs mctx.mcGraph o)
  let iface = o.pred.iface
  if not (undeterminedGoalExempt mctx iface args o.uoScope) then
    goalCandidates mctx rigidIds args (goalRows mctx iface args)
      |> reportIfMany mctx rigidIds window iface args o.uoScope o.loc

hasVectorArgs : GraphCtx -> UObligation -> Bool
hasVectorArgs gctx o = listLen (uOblArgs gctx o) >= 2

-- [args] with each variable whose id [open] selects rendered as `_`.
withHoles : GraphCtx -> (Int -> Bool) -> List Mono -> List Mono
withHoles gctx open args =
  let cells = filterList (c => open (tyvarId c)) (flatMap monoVarCells args)
  map (substMono gctx (map (c => (tyvarId c, TRigid "_")) cells) [] []) args

-- DIAGNOSTIC-CODES-DESIGN `T-NO-IMPL`, undetermined vector: each variable renders
-- as `_`, since a letter would read as a name the program wrote.
undeterminedNoImplMsg : GraphCtx ->
  String ->
  List (List Mono) ->
  List Mono ->
  String
undeterminedNoImplMsg gctx iface givens args =
  let shown = withHoles gctx (_ => True) args
  let positions = indexed args
  let fixed = filterList (p => monoClosed (snd p)) positions
  let open = filterList (p => not (monoClosed (snd p))) positions
  let head = "no impl of \{iface} for \{ppPredArgsShared shown}"
  if isNonEmptyL givens then
    let stated =
      join
        " and "
        (map (given => "`\{iface} \{ppPredArgsShared given}`") givens)
    "\{head}; \{stated} is in scope, but nothing here makes `_` the type it has there, so annotate this use with that type"
  else if isNonEmptyL fixed && allList (p => isBareTyvarMono (snd p)) open then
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
  if goalIsOpen ctx args && mentionsDeclared ctx args then
    mctx.mcCells.heldWrittenGoalsRef :=
      HeldWrittenGoal {
          hwContext = ctx,
          hwGoal = o,
          hwFrozen = frozenAnnotationGoal mctx ctx o,
        }
        :: mctx.mcCells.heldWrittenGoalsRef.value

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
-- never bound.  A goal over the latter has no answer: no instance unifies with it, or the
-- dictionary it leaves out is reported as an undetermined goal's is.  The goals left to
-- the graph are returned, in the order they were held.
export
settleWrittenGoals : ModuleCtx ->
  Map Int Unit ->
  List (WrittenContext, UObligation)
settleWrittenGoals mctx liveIds =
  let held = reverse mctx.mcCells.heldWrittenGoalsRef.value
  mctx.mcCells.heldWrittenGoalsRef := []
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
    let rows = goalRows mctx iface args
    if goalIsOpen ctx args then
      if isEmptyL (goalCandidates mctx omEmpty args rows) then
        reportUndeterminedNoImpl
          mctx
          (reachableGivens mctx ctx.wcRigid iface args o.uoScope)
          iface
          args
          o.loc
      else if mentionsDeclared ctx args
        && not (undeterminedGoalExempt mctx iface args o.uoScope)
        && isEmptyL (goalCandidates mctx ctx.wcRigid args rows)
        && not (statedForSome mctx ctx iface args o.uoScope) then
        reportNeedsSpecificType mctx ctx iface args o.loc
    None

-- Whether a given states the goal for some value of the variables the caller does not
-- choose, so that the written context does declare it.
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
        && isSome
          (headsUnifier
            mctx.mcGraph
            ctx.wcRigid
            args
            (predicateSlotKnownArgs slot.psArgs))
  anyList states ctx.wcGivens
    || anyList (g => states g.geSlot) (givensOnChain mctx.mcGraph scope)

-- The annotation's context over its declared variables as they are now, while they are
-- still that many distinct variables.  A variable unified with another can have become
-- the other's cell.
standingAnnotation : WrittenContext -> Option WrittenContext
standingAnnotation ctx =
  let declared = flatMap ((_, _, vars) => map snd vars) ctx.wcVarMaps
  let ids =
    omFromNames (map intToString (flatMap monoUnboundIds declared)) omEmpty
  if allList isBareTyvarMono (map normalize declared)
    && omSize ids == omSize ctx.wcVars then
    Some ({ ctx | wcVars = ids, wcRigid = ids })
  else
    None

-- Judges the goal as it stands: reports each predicate its reduction leaves over the
-- caller's variables alone that no given states.
export
judgeWrittenGoal : ModuleCtx -> WrittenContext -> UObligation -> Unit
judgeWrittenGoal mctx ctx o =
  let args = map normalize (uOblArgs mctx.mcGraph o)
  let cells = flatMap monoVarCells args
  let iface = o.pred.iface
  let given = match ctx.wcBinder
    DeclaredByAnnotation outer =>
      let inner = slotsGivenWithin mctx.mcGraph outer o.uoScope
      goal vector =>
        anyList (slotStates goal vector) inner
          || anyList (givenAnswers goal vector) ctx.wcGivens
    DeclaredBySignature | DeclaredByMethod _ _ =>
      goal vector =>
        goalGivenAt mctx.mcGraph goal vector o.uoScope
          || anyList (givenAnswers goal vector) ctx.wcGivens
  if isEmptyL (sigCellsOf ctx.wcVars cells) || given iface args then
    ()
  else if fixesDeclaredVariable mctx ctx.wcVars iface args then
    reportNeedsSpecificType mctx ctx iface args o.loc
  else
    let uncovered =
      filterList
        (leaf =>
          mentionsDeclared ctx (snd leaf) && not (goalIsOpen ctx (snd leaf)))
        (goalResiduals
          { siteFor mctx | sxSite = o.loc }
          (reqWalkStart ())
          ctx.wcRigid
          given
          ctx.wcReported
          iface
          args)
    each (reportUncovered mctx ctx o.loc) uncovered

-- An instance answers the goal only at a specific type for a variable the caller
-- chooses.
reportNeedsSpecificType : ModuleCtx ->
  WrittenContext ->
  IfaceRef ->
  List Mono ->
  Option Loc ->
  Unit
reportNeedsSpecificType mctx ctx iface args loc =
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
  Option Loc ->
  (IfaceRef, List Mono) ->
  Unit
reportUncovered mctx ctx loc (iface, args) =
  let code = match ctx.wcBinder
    DeclaredByMethod _ _ => TImplTooSpecific
    DeclaredBySignature | DeclaredByAnnotation _ => TMissingConstraint
  let written = writtenIfaceHere mctx iface
  pushNamingIface
    mctx
    code
    loc
    written
    (uncoveredGoalMsg ctx.wcBinder ctx.wcVarMaps written.wiName args)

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
checkNestedReqs : SiteCtx ->
  ImplUniverse ->
  ReqWalk ->
  IfaceRef ->
  List Mono ->
  Option Loc ->
  ScopeId ->
  Unit
checkNestedReqs sx univ walk iface args loc scope =
  match reqWalkReported sx.sxModule loc (reqWalkEnter walk iface args)
    None => ()
    -- A goal this walk already checked is not checked again (`WalkMemo`): every
    -- diagnostic below it is pushed at the walk's one [loc], so a repeat can only
    -- repeat a push.
    Some next if walkGoalJudged next iface args => ()
    Some next =>
      checkEnteredReqs sx univ next iface args loc scope
      checkSuperGoalReqs sx univ walk iface args loc scope
      noteWalkGoalJudged next iface args

-- The context of each instance the supers of (iface, args) select, on [walk],
-- the walk that reached the goal.  A given in scope answers a super goal before
-- any instance does.
checkSuperGoalReqs : SiteCtx ->
  ImplUniverse ->
  ReqWalk ->
  IfaceRef ->
  List Mono ->
  Option Loc ->
  ScopeId ->
  Unit
checkSuperGoalReqs sx univ walk iface args loc scope =
  each
    (e => match givenVectorAt sx.sxModule.mcGraph e.sgIface e.sgArgs scope
      Some given =>
        reportGivenQualifiers { sx | sxSite = loc } e.sgIface given e.sgArgs
      None if allConcreteHeads e.sgArgs =>
        checkEnteredReqs sx univ e.sgWalk e.sgIface e.sgArgs loc scope
      -- An open super goal is held by the instance dispatch reaches for it,
      -- as an open prerequisite is (`checkReqOne`).  Its own supers are
      -- entries of this closure.
      None =>
        holdOpenGoal ContextOnly sx univ e.sgWalk e.sgIface e.sgArgs loc scope)
    (superGoalsEntered sx.sxModule univ walk loc [] iface args)

-- R-SUPER-CARRY (DICT-SEMANTICS §6.1.4 point 4).  A dictionary for a goal carries one
-- for each of its interface's supers at the same arguments, transitively, each built
-- by the instance that super goal selects, so that instance's `requires` is part of
-- the goal's residual at every walk that reduces the goal: the end-of-body checker
-- (`checkNestedReqs`), a generalizing or signed binder (`residualPredsOf`) and an impl
-- body (`goalResiduals`).  The declaration entails the context of the super
-- instance its head selects (`checkImplSuperContexts`), so only a strictly more
-- specific super instance adds a goal.  A super goal is entered beside the goal, on the
-- walk that reached it, as the route walk enters it (`superRoutesAt`), a cycle or
-- spent fuel reported at [loc].  A super goal [answered] gives, itself or through its
-- supers, is not entered: the construction's ladder tries givens before instances.  Any
-- other super goal is a selection, whatever its arguments are (constructed, arrows or
-- variables alone), and is entered when an instance matches it.  One no instance
-- matches is the impl declaration's error (`checkImplSuperContexts`).
superGoalsEntered : ModuleCtx ->
  ImplUniverse ->
  ReqWalk ->
  Option Loc ->
  List (IfaceRef, List Mono) ->
  IfaceRef ->
  List Mono ->
  List SuperGoalEntry
superGoalsEntered mctx univ walk loc answered iface args =
  flatMap
    (sg => superGoalEntered mctx univ walk loc answered (fst sg) (snd sg))
    (superGoalClosure mctx.mcGraph iface args)

superGoalEntered : ModuleCtx ->
  ImplUniverse ->
  ReqWalk ->
  Option Loc ->
  List (IfaceRef, List Mono) ->
  IfaceRef ->
  List Mono ->
  List SuperGoalEntry
superGoalEntered mctx univ walk loc answered sup supArgs
  | not (implMatchesU univ sup supArgs) = []
  | goalAnsweredBy mctx.mcGraph answered sup supArgs = []
  | otherwise = match reqWalkReported mctx loc (reqWalkEnter walk sup supArgs)
    Some next =>
      [SuperGoalEntry { sgWalk = next, sgIface = sup, sgArgs = supArgs }]
    None => []

-- The goals a goal's super instances leave beyond [own], the residuals its own
-- instance's context left: one [own] answers is not new.
superCarriedResiduals : GraphCtx ->
  List (IfaceRef, List Mono) ->
  List (IfaceRef, List Mono) ->
  List (IfaceRef, List Mono)
superCarriedResiduals gctx own carried =
  own ++ filterList (g => not (goalAnsweredBy gctx own (fst g) (snd g))) carried

-- `checkNestedReqs` below a goal [walk] has just entered.
checkEnteredReqs : SiteCtx ->
  ImplUniverse ->
  ReqWalk ->
  IfaceRef ->
  List Mono ->
  Option Loc ->
  ScopeId ->
  Unit
checkEnteredReqs sx univ walk iface args loc scope =
  -- #1155: `reqObligationsFor` asks the min⊑ selector WHICH impl matched, so this
  -- is the one goal-posing site that reaches `pickMostSpecificEntry` from OUTSIDE
  -- the five resolver drains — publish the obligation's own snapshotted span so
  -- the ambiguity reject lands on the use site; outside the drains no construct
  -- is live.
  let sx = { sx | sxSite = loc }
  let reqs = reqObligationsFor JudgesHead sx univ iface args
  checkReqObligations sx univ walk loc scope reqs

-- The substituted requirement obligations of the impl of [iface] whose head
-- matches [args]: bind the impl's typaram vars from the head match, then apply that
-- binding to each `Require`'s type args.  No matching impl / no reqs → [].
-- The impl lookup is the keyed `findMatchingImplReqsU` (bucket by iface|tag,
-- headless fallback), not a flat scan over every impl.
-- `findMatchingImplReqsU` answers for every goal an instance matches: its candidates are
-- a superset of the existence test's (`implMatchesU`), read from the one module-scoped
-- `IE`, and a non-empty candidate set always yields a row.  So `None` is a goal no
-- instance matches, which the obligation's own verdict has judged, or one whose selected
-- row writes the wrong number of types, which the impl's own check has reported.
reqObligationsFor : HeadUse ->
  SiteCtx ->
  ImplUniverse ->
  IfaceRef ->
  List Mono ->
  List (IfaceRef, List Mono)
reqObligationsFor use sx univ iface args =
  match findMatchingImplReqsU use sx univ iface args
    None => []
    Some (subst, reqs) => map (reqToObligation sx.sxModule subst) reqs

-- Check each substituted requirement with the SAME accept/reject logic as a
-- top-level obligation, recursing into a satisfied conditional impl's own reqs.
-- [walk] is the `requires` walk that posed them (`reqWalkEnter`).
checkReqObligations : SiteCtx ->
  ImplUniverse ->
  ReqWalk ->
  Option Loc ->
  ScopeId ->
  List (IfaceRef, List Mono) ->
  Unit
checkReqObligations sx univ walk loc scope xs0 = go xs0
  where
    go [] = ()
    go ((ifaceR, monoArgs) :: rest) =
      checkReqOne sx univ walk ifaceR monoArgs loc scope
      go rest

-- One nested `requires` goal, judged as `checkOneCallObligation` judges a top-level one.
-- An arrow is a constructed head, so a ground `requires Ord k` at k = (Int -> Int) —
-- `Map { f => 1 }` selecting `FromEntries (Map k v) (k, v) requires Ord k` — is decided
-- here and rejected (P0-18), and a ground arrow goal some impl matches has that impl's
-- own `requires` walked by `checkNestedReqs`.
checkReqOne : SiteCtx ->
  ImplUniverse ->
  ReqWalk ->
  IfaceRef ->
  List Mono ->
  Option Loc ->
  ScopeId ->
  Unit
checkReqOne sx univ walk iface args loc scope =
  match givenVectorAt sx.sxModule.mcGraph iface args scope
    Some given => reportGivenQualifiers { sx | sxSite = loc } iface given args
    -- Whether an open prerequisite has an instance at all is judged at its
    -- boundary (`nestedRequireGoals`), where the impl-head and signature
    -- variables it may mention are known to be rigid.  An instance that
    -- already reduces it is held here.
    None if not (allConcreteHeads args) =>
      holdReducedGoal sx univ walk iface args loc scope
    None => checkUngivenReq sx univ walk iface args loc scope

-- An open goal an instance matches is reduced by that instance where its binder
-- closes (`goalResiduals`, `residualPredsOf`), and no use poses it again.  So
-- the instance is held to the goal's rows and qualifiers here, as a ground
-- goal's is (EFFECTS-SEMANTICS §6.9), and its context and its supers' are
-- walked.  A goal over type variables alone is its own residual: no instance
-- reduces it, a blanket one included.
export
holdReducedGoal : SiteCtx ->
  ImplUniverse ->
  ReqWalk ->
  IfaceRef ->
  List Mono ->
  Option Loc ->
  ScopeId ->
  Unit
holdReducedGoal sx univ walk iface args loc scope =
  holdOpenGoal AndSupers sx univ walk iface args loc scope

-- How far the walk of a held goal goes: on to its supers, or no further than
-- its instance's context.  A super goal is one entry of a closure that its
-- caller walks whole (`checkSuperGoalReqs`) and that has entered it already,
-- so its supers are not walked again below it.
data Below = AndSupers | ContextOnly

holdOpenGoal : Below ->
  SiteCtx ->
  ImplUniverse ->
  ReqWalk ->
  IfaceRef ->
  List Mono ->
  Option Loc ->
  ScopeId ->
  Unit
holdOpenGoal below sx univ walk iface args loc scope =
  let alone = goalWindowOf sx.sxModule.mcGraph []
  match selectableHead sx.sxModule args
    Some _ => match findMatchingImplReqsU ReadsHead sx univ iface args
      Some _ => match below
        AndSupers => checkNestedReqs sx univ walk iface args loc scope
        ContextOnly => checkEnteredReqs sx univ walk iface args loc scope
      -- The instance that unifies with it is held all the same.  A variable can
      -- be quantified by the scheme of another member of a recursive group,
      -- whose use here no binder's caller answers.
      None => holdDeterminedGoal alone below sx univ walk iface args loc scope
    None if allList isBareTyvarMono args && goalsClosed sx.sxModule args => ()
    None => holdDeterminedGoal alone below sx univ walk iface args loc scope

-- A goal with a variable no binder has quantified selects nothing
-- (`selectableHead`), and the first instance that matches it would be an
-- answer by declaration order.  Its verdict reaches one instance all the same
-- when one alone unifies with it, or when those that do have a stable minimum
-- (`verdictReach`), and that is the instance its route is minted for
-- (`routeUndeterminedTop`): so that one is held, at the types the unification
-- gave the goal's variables.  The projection of a wider goal onto its first
-- positions is not held: the wider goal is judged in its own right.
holdDeterminedGoal : GoalWindow ->
  Below ->
  SiteCtx ->
  ImplUniverse ->
  ReqWalk ->
  IfaceRef ->
  List Mono ->
  Option Loc ->
  ScopeId ->
  Unit
holdDeterminedGoal window below sx univ walk iface args loc scope =
  let mctx = sx.sxModule
  let rigidIds = mctx.mcCells.declaredSigVarIds.value
  match evidenceRow mctx walk rigidIds window iface args scope
    Some (row, reached) =>
      holdReachedRow below sx univ walk iface reached loc scope row
    None => ()

-- The one instance the goal [iface args] reaches, the variables in [rigidIds] held, and
-- the goal at the types the unification with its head gave its variables, on the walk
-- [walk] that reached it.
export
evidenceRow : ModuleCtx ->
  ReqWalk ->
  OrdMap Unit ->
  GoalWindow ->
  IfaceRef ->
  List Mono ->
  ScopeId ->
  Option (ImplRow, List Mono)
evidenceRow mctx walk rigidIds window iface args scope =
  let rows = goalRows mctx iface args
  if goalIsProjection args rows then
    None
  else match goalCandidates mctx rigidIds args rows
    [] => None
    unifying =>
      -- A determination that committed the goal weighed it with its boundary's others,
      -- which are not all in [window]; the row it took is the goal's evidence.
      let reach = match determinedGoalInstance mctx iface args
        Some row => ReachOne row
        None => verdictReach mctx rigidIds window iface args scope unifying
      match reach
        ReachOne row =>
          Some (row, argsReaching mctx walk rigidIds row unifying args)
        ReachNone | ReachMany => None

-- [args] at the types the unification that reached [row] gave their variables.
-- The unification held the declared variables rigid and answers with their
-- stand-ins, which are the variables again here.
argsReaching : ModuleCtx ->
  ReqWalk ->
  OrdMap Unit ->
  ImplRow ->
  List (ImplRow, List (Int, Mono)) ->
  List Mono ->
  List Mono
argsReaching mctx walk rigidIds row unifying args =
  match filterList (cand => isImplRow row (fst cand)) unifying
    (_, subst) :: _ =>
      let scratch = Ref subst
      let cells = flatMap monoVarCells args
      let declared = sigCellsOf rigidIds cells
      namedOnWalk
        mctx.mcGraph
        walk
        args
        scratch
        (map (cohApply scratch >> unrigidSig declared) args)
    [] => args

-- [monos] with the names [walk] gives the variables that [scratch], the unification of
-- the goal [args] with a freshened head, brought into them (`wmNames`).
export
namedOnWalk : GraphCtx ->
  ReqWalk ->
  List Mono ->
  Ref (List (Int, Mono)) ->
  List Mono ->
  List Mono
namedOnWalk gctx walk args scratch monos =
  let cells = flatMap monoVarCells args
  let bare = fold (nameHeadVar scratch) [] cells
  let names =
    headNames
      walk
      args
      (map (cell => (tyvarId cell, cohApply scratch (TVar cell))) cells)
      bare
  map (substMono gctx names.hnTypes names.hnRows names.hnAuths) monos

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
  TVar head if isNone (lookupAssocI (tyvarId head) named) =>
    (tyvarId head, TVar cell) :: named
  _ => named

-- The names a walk gives the variables of a freshened head, by kind.
data HeadNames = HeadNames {
  hnTypes : List (Int, Mono),
  hnRows : List (Int, Ref Effvar),
  hnAuths : List (Int, Authority),
}

-- The names of the head's variables in the types [reached] gives the variables of the
-- goal [args], each by its variable of the goal and its place there (`wmNames`).  Those
-- in [bare] have the goal's own variables for names.
headNames : ReqWalk ->
  List Mono ->
  List (Int, Mono) ->
  List (Int, Mono) ->
  HeadNames
headNames walk args reached bare =
  let own = idSetOf (flatMap monoTyvarIds args) IdMap.empty
  let ownRows = fold (ids arg => effectRoots arg ids) IdMap.empty args
  let ownAuths = fold (ids arg => authRoots arg ids) IdMap.empty args
  let named names id = isSome (lookupAssocI id names)
  let nameAt at kind place fresh =
    walkName walk "\{intToString at}\{kind}\{intToString place}" fresh
  let typeName at names (place, cell) =
    let id = tyvarId cell
    if IdMap.has id own || named names id then
      names
    else
      (id, nameAt at "t" place (TVar cell)) :: names
  let rowName at names (place, cell) =
    let id = effvarId cell
    if IdMap.has id ownRows || named names id then
      names
    else match nameAt at "r" place (TEff (EffRow [] (Some cell)))
      TEff (EffRow _ (Some name)) => (id, name) :: names
      _ => names
  let authName at names (place, cell) =
    let id = authvarId cell
    if IdMap.has id ownAuths || named names id then
      names
    else match nameAt at "a" place (TAuth (AVar cell))
      TAuth name => (id, name) :: names
      _ => names
  fold
    (names (at, mono) => HeadNames {
      hnTypes = fold (typeName at) names.hnTypes (indexed (monoVarCells mono)),
      hnRows =
        fold
          (rowName at)
          names.hnRows
          (indexed (IdMap.values (effectCells mono IdMap.empty))),
      hnAuths =
        fold
          (authName at)
          names.hnAuths
          (indexed (IdMap.values (authCellsIn mono IdMap.empty))),
    })
    HeadNames { hnTypes = bare, hnRows = [], hnAuths = [] }
    (filterList (r => not (isBareTyvarMono (snd r))) reached)

-- The name [walk] has given at [key], or [fresh], which becomes it.
walkName : ReqWalk -> String -> Mono -> Mono
walkName walk key fresh =
  let names = (reqWalkMemo walk).wmNames
  match omLookup key names.value
    Some name => name
    None =>
      names := omInsert key fresh names.value
      fresh

-- Whether two rows are one impl.  The rows of one module share its ordinal, and the
-- sequence number tells them apart.
isImplRow : ImplRow -> ImplRow -> Bool
isImplRow a b =
  ieRowOrd a == ieRowOrd b
    && instRefSeq (ieRowInst a) == instRefSeq (ieRowInst b)

-- The walk of a goal whose instance its verdict reached: the head's rows and
-- qualifiers, the instance's context, and the supers', as `checkNestedReqs`
-- walks a goal that selects.
holdReachedRow : Below ->
  SiteCtx ->
  ImplUniverse ->
  ReqWalk ->
  IfaceRef ->
  List Mono ->
  Option Loc ->
  ScopeId ->
  ImplRow ->
  Unit
holdReachedRow AndSupers sx univ walk iface args loc scope row =
  match reqWalkReported sx.sxModule loc (reqWalkEnter walk iface args)
    None => ()
    Some next if walkGoalJudged next iface args => ()
    Some next =>
      holdRowContext sx univ next iface args loc scope row
      checkSuperGoalReqs sx univ walk iface args loc scope
      noteWalkGoalJudged next iface args
holdReachedRow ContextOnly sx univ walk iface args loc scope row =
  holdRowContext sx univ walk iface args loc scope row

-- The head of [row] at [args], and the instance's context below it, on a walk
-- that has entered the goal.  Unification compares neither rows nor
-- authority, so a head it reached that does not match [args] differs from
-- them in one of those.
holdRowContext : SiteCtx ->
  ImplUniverse ->
  ReqWalk ->
  IfaceRef ->
  List Mono ->
  Option Loc ->
  ScopeId ->
  ImplRow ->
  Unit
holdRowContext sx univ entered iface args loc scope (ImplRow _ _ _ tys reqs _ _) =
  let at = { sx | sxSite = loc }
  match heldRowReqs JudgesHead at iface tys reqs args
    Some (subst, held) =>
      checkReqObligations
        sx
        univ
        entered
        loc
        scope
        (map (reqToObligation sx.sxModule subst) held)
    None => reportHeadDiffers at iface tys args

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
        o.pred.iface
        (uOblArgs mctx.mcGraph o)
        o.loc
        o.uoScope)
    obls

-- [checkReqOne] for a goal no given answers.
checkUngivenReq : SiteCtx ->
  ImplUniverse ->
  ReqWalk ->
  IfaceRef ->
  List Mono ->
  Option Loc ->
  ScopeId ->
  Unit
checkUngivenReq sx univ walk iface args loc scope
  | implMatchesU univ iface args =
    checkNestedReqs sx univ walk iface args loc scope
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
  | goalIsAmbiguous sx.sxModule iface args scope =
    reportRefusedGoal sx.sxModule iface args loc scope
  | otherwise = pushNoImplError sx.sxModule iface loc args

-- A mono no `Num` impl can ever match: an application whose spine head is still an
-- unbound tyvar (a literal forced into `m a` monad position).  An arrow is not one: it is
-- a constructed head that a declared `impl Num (Int -> Int)` matches.
numUnimplementableHead : Mono -> Bool
numUnimplementableHead m = match normalize m
  TApp a b => isBareTyvarMono (spineHeadMono (TApp a b))
  _ => False

-- Chunk D (Num mis-framing reframe): at the final no-impl branch, a `Num`
-- obligation forced to a fully-ground concrete non-Num head (`args` already passed
-- allConcreteHeads + failed implMatches) is reframed to a structural type mismatch
-- WHEN it traces to a bare numeric LITERAL (`numlitReframeLoc`: recorded at this
-- loc, and NOT an arithmetic operand).  An operator-sourced `Num` failure
-- (`x + 1`, `1 + x`) keeps `No impl of Num for T` — the `+` is the real culprit.
reportNumOrNoImpl : ModuleCtx -> IfaceRef -> List Mono -> Option Loc -> Unit
reportNumOrNoImpl mctx iface args loc
  | iface.irName == "Num" && numlitReframeLoc mctx loc =
    numlitMismatchPush mctx args loc
  | otherwise = pushNoImplError mctx iface loc args

-- The literals of one join share one cause, and the same text folds to one
-- report; a literal in no join is its own cause, reported at its own site.
numlitMismatchPush : ModuleCtx -> List Mono -> Option Loc -> Unit
numlitMismatchPush mctx args loc =
  let hint = numlitMismatchHint mctx loc args
  let msg = numlitMismatchMsg mctx loc args
  match numlitCtxKind mctx loc
    None => pushTypeErrorOncePerSite mctx TTypeMismatch loc msg
    Some JoinAppend =>
      pushTypeErrorHelpFixAt mctx TTypeMismatch loc msg hint None
    Some _ => pushTypeErrorHelpOnceAt mctx TTypeMismatch loc msg hint

-- True iff [loc] is a literal-sourced Num obligation eligible for reframe: some
-- literal was recorded at [loc] and that loc was NOT operator-tainted.
numlitReframeLoc : ModuleCtx -> Option Loc -> Bool
numlitReframeLoc mctx (Some l) =
  anyList (p => locEq (snd p) l) mctx.mcCells.numlitVarLocs.value
    && not (anyList (ol => locEq ol l) mctx.mcCells.numlitOpLocs.value)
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

-- Help for `numlitMismatchMsg`.  Only the else-less `if` has a remedy
-- the message itself does not already state; the if/list/cons joins name both
-- types, so a "make them the same" hint would only repeat the fault.
numlitMismatchHint : ModuleCtx -> Option Loc -> List Mono -> String
numlitMismatchHint mctx loc args = match numlitCtxKind mctx loc
  Some JoinElselessIf => elselessIfHelp
  Some JoinAppend if any (appendsNumber (tconBuiltin "Int")) args =>
    interpolateHelp
  _ => ""

numlitCtxKind : ModuleCtx -> Option Loc -> Option JoinContext
numlitCtxKind mctx (Some l) =
  IdMap.get (locSpanKey l) mctx.mcCells.numlitCtxTags.value
numlitCtxKind _mctx None = None

-- the dispatch (interface-param) monos at one occurrence: parallel-walk the
-- declared method type against the normalized occurrence mono; wherever the
-- declared type is a bare interface-param tyvar, read the corresponding sub-mono.
-- Returns one entry per interface param, in typaram order (deduplicated by name).
-- An empty result means the walk found no iface-param position (shadowed method /
-- shape mismatch) — the caller then skips, so a shadow never produces a false
-- reject.
export
dispatchMonosOf : List String -> Ty -> Mono -> List Mono
dispatchMonosOf typarams mty occ = occurrenceDispatchMonos typarams mty occ []

-- The head variables are matched as constants, the representation a declared
-- signature's variables have in every instance matcher (`sigRigidBindings`): an
-- instance that accepts the goal only by fixing a head variable does not reduce
-- it, and the goal itself is the residual.  A goal whose arguments are all type
-- variables is its own residual, as in a signature's body: no instance reduces it,
-- a blanket one included.  A reduced goal's super instances contribute their context
-- too, as in `residualPredsOf`.  The walk is bounded by the shared `requires` measure
-- and solves each goal once (`solvedOnWalk`), as in `residualPredsOf`.  The reduction
-- ends at a goal [given] accepts, a super goal included, and leaves out a goal
-- [reported] accepts, which has its report already.
export
goalResiduals : SiteCtx ->
  ReqWalk ->
  OrdMap Unit ->
  (IfaceRef -> List Mono -> Bool) ->
  (IfaceRef -> List Mono -> Bool) ->
  IfaceRef ->
  List Mono ->
  List (IfaceRef, List Mono)
goalResiduals sx walk0 headIds given reported iface0 args0 = go walk0 iface0 args0
  where
    go walk iface args
      | given iface args = []
      | not (anyConcreteHead args) = unreported iface args
      | otherwise =
        match (reqWalkReported
          sx.sxModule
          sx.sxSite
          (reqWalkEnter walk iface args))
          None => []
          Some next => solvedOnWalk sx.sxModule next iface args (_ =>
            let univ = sx.sxModule.mcCells.residualUnivRef.value
            let cells = sigCellsOf headIds (flatMap monoVarCells args)
            let toRigid = sigRigidBindings headIds cells
            match (findMatchingImplReqsU
              ReadsHead
              sx
              univ
              iface
              (map (substMono sx.sxModule.mcGraph toRigid [] []) args))
              None => unreported iface args
              Some (subst, reqs) =>
                let own =
                  flatMap
                    (r => go next (fst r) (map (unrigidSig cells) (snd r)))
                    (map (reqToObligation sx.sxModule subst) reqs)
                superCarriedResiduals
                  sx.sxModule.mcGraph
                  own
                  (flatMap
                    (e =>
                      flatMap
                        (g => go e.sgWalk (fst g) (snd g))
                        (optionOr
                          []
                          (rigidHeadInstanceContext
                            sx
                            headIds
                            e.sgIface
                            e.sgArgs)))
                    (filterList
                      (e => not (given e.sgIface e.sgArgs))
                      (superGoalsEntered
                        sx.sxModule
                        univ
                        walk
                        sx.sxSite
                        own
                        iface
                        args))))
    unreported iface args = if reported iface args then [] else [(iface, args)]

-- After body inference: the impl's requires are givens of every one of its method
-- bodies (DICT-SEMANTICS §3 W3-inst), each the body's `$dict_<method>_<slot>` parameter.
-- The method is read through the impl's own interface: a bare method name can be
-- declared by several interfaces this module sees.
export
registerImplRequires : ModuleCtx ->
  ClassEnv ->
  Int ->
  IfaceRef ->
  SigVars ->
  List (String, Mono) ->
  List Require ->
  List ScopedImplMethod ->
  Unit
registerImplRequires mctx ce cur iface headSig implTvMap reqs l0 = go l0
  where
    go [] = ()
    go (scoped :: rest) =
      let mname = implMethodName scoped.simMethod
      let methodArity = methodDictArityInClassEnv mctx ce cur iface mname
      registerReqSlots mctx scoped.simScope headSig implTvMap methodArity reqs
      go rest

methodDictArityInClassEnv : ModuleCtx ->
  ClassEnv ->
  Int ->
  IfaceRef ->
  String ->
  Int
methodDictArityInClassEnv mctx ce cur iface method =
  match ceMethodTyAt iface method cur ce
    Some (_, ty, _) => listLen (methodLevelConstraints ty)
    None => methodDictArityOf mctx (methodSlotKey iface method)

-- One dict parameter per declared `requires` predicate, starting at [base]: each is given
-- in the body's scope with its supers, exactly as a signature's slots are.
registerReqSlots : ModuleCtx ->
  ScopeId ->
  SigVars ->
  List (String, Mono) ->
  Int ->
  List Require ->
  Unit
registerReqSlots mctx scope headSig implTvMap base reqs =
  registerSlotPredGivens
    mctx.mcGraph
    scope
    base
    (map (requireSlot mctx headSig implTvMap) reqs)

requireSlot : ModuleCtx ->
  SigVars ->
  List (String, Mono) ->
  Require ->
  PredicateSlot
requireSlot mctx headSig implTvMap (Require { requireHead = name, requireArgs = rargs, requireOrigin = origin }) =
  knownPredicateSlot
    IfaceRef { irName = name, irOrigin = origin }
    (map (fromAstTypeE mctx headSig implTvMap) rargs)

-- the (interface, argument-vector) predicate a constrained-callee call-delta entry
-- carries.  An entry whose interface name is unrecoverable contributes nothing: the
-- name is what a VecObl is keyed and displayed by.
export
callPredOf : (IfaceRef, List Mono, Option Loc) ->
  List (IfaceRef, List Mono, Option Loc)
callPredOf (iface, monos, loc)
  | iface.irName == "" = []
  | otherwise = [(iface, monos, loc)]

-- After body inference, register each member's constraint variables by their
-- *surviving* (normalized) tyvar id: as givens of the member's scope (for in-body RDict
-- routing) and per-fn in `funPredicateSlotsRef` (for call-site dict application).  Done per group so a callee's constraints are known before its
-- (later-group) callers infer.
export
registerConstraintRegs : ModuleCtx -> List ConstraintReg -> Unit
registerConstraintRegs _mctx [] = ()
registerConstraintRegs mctx (reg :: rest) =
  registerMember mctx reg.crName reg.crScope reg.crIfaceMonos reg.crArgVecs
  registerConstraintRegs mctx rest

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
  let ids = abstractSlotIds monos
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
  List (IfaceRef, List Mono, Option Loc) ->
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

-- The predicates a group poses, for each list of variables asked about: every one, or
-- the ones that mention any of those and the ones over no argument, in the order posed.
-- A predicate over none of a binder's variables is no part of its context
-- (`residualBoundPreds`), so the two answers give one context.  Filing the predicates by
-- variable costs more than reading them for a few askers, so it waits for many.
export
goalPredsOver : ModuleCtx ->
  List (IfaceRef, List Mono, Option Loc) ->
  List UObligation ->
  List Int ->
  List (IfaceRef, List Mono, Option Loc)
goalPredsOver mctx callObls addedObls =
  let preds =
    flatMap (oblPredOf mctx.mcGraph) addedObls ++ flatMap callPredOf callObls
  let asked = Ref 0
  let filed = Ref None
  ids =>
    asked := asked.value + 1
    if asked.value <= wholeReads then
      preds
    else
      let byVar = match filed.value
        Some known => known
        None =>
          let new = predsByVar (distinctVarPreds preds)
          filed := Some new
          new
      predsAbout byVar ids

-- How many askers `goalPredsOver` answers before it files the predicates.
wholeReads : Int
wholeReads = 8

predsAbout : Map Int (Map Int (IfaceRef, List Mono, Option Loc)) ->
  List Int ->
  List (IfaceRef, List Mono, Option Loc)
predsAbout byVar ids =
  IdMap.values
    (fold
      (acc id => match IdMap.get id byVar
        Some mentioning =>
          IdMap.foldWithKey (m place p => IdMap.insert place p m) acc mentioning
        None => acc)
      IdMap.empty
      (noVarKey :: ids))

-- [preds] less each predicate over variables alone that an earlier one repeats.  Such a
-- predicate is its own residual, so its place reports nothing, and a context keeps the
-- first of two alike (`cslotVecKey`, `dedupVecObls`).
-- PERF: every member of a recursive group is asked for the predicates on a variable they
-- all share, on which each of them can pose the same one.
distinctVarPreds : List (IfaceRef, List Mono, Option Loc) ->
  List (IfaceRef, List Mono, Option Loc)
distinctVarPreds preds = go IdMap.empty preds
  where
    go _ [] = []
    go seen ((p@(iface, args, _)) :: rest) = match bareVarIds args
      None => p :: go seen rest
      Some [] => p :: go seen rest
      Some (ids@(lead :: _)) =>
        let key = oblIfaceKey iface
        let known = optionOr IdMap.empty (IdMap.get lead seen)
        let same = optionOr [] (Map.get ids known)
        if anyList (tabKeyEq key) same then
          go seen rest
        else
          p
            :: go
              (IdMap.insert lead (Map.insert ids (key :: same) known) seen)
              rest

-- The ids of [args] where each is a free variable by itself.
bareVarIds : List Mono -> Option (List Int)
bareVarIds [] = Some []
bareVarIds (arg :: rest) = match normalize arg
  TVar cell => map (tyvarId cell :: _) (bareVarIds rest)
  _ => None

-- The key `predsByVar` files a predicate over no argument under; no variable has it.
noVarKey : Int
noVarKey = -1

-- Each variable's predicates, by the place each is posed at.
predsByVar : List (IfaceRef, List Mono, Option Loc) ->
  Map Int (Map Int (IfaceRef, List Mono, Option Loc))
predsByVar preds = fold filed IdMap.empty (indexed preds)
  where
    filed byVar (place, p@(_, args, _)) =
      let ids =
        if isEmptyL args then [noVarKey] else flatMap monoUnboundIds args
      fold
        (m id =>
          let known = optionOr IdMap.empty (IdMap.get id m)
          IdMap.insert id (IdMap.insert place p known) m)
        byVar
        ids

-- #991: the impl-channel arm only — a call-channel obligation is re-instantiated from
-- `schemeObligationsRef` by its own path and contributes nothing here.
-- U1b (#1482): forwards the whole `IfaceRef`, not `.irName` — the obligation already
-- carries its occurrence identity and this is the channel that hands it to every later
-- re-instantiation.  An EMPTY dispatch vector contributes nothing.
-- The obligation's own `loc` travels WITH the predicate — see `residualVecObls`, whose
-- reduction poses a goal to the min⊑ selector and must attribute it to the recording
-- site rather than to the construct around the group's close.
export
oblPredOf : GraphCtx -> UObligation -> List (IfaceRef, List Mono, Option Loc)
oblPredOf gctx o = match o.oblProj
  OpMethodOcc typarams mty occ omitted =>
    match occurrenceDispatchMonos typarams mty occ omitted
      [] => []
      ds => [(o.pred.iface, ds, o.loc)]
  OpExactReturn request => match methodReturnArgs gctx request
    Some ds => match ds
      [] => []
      _ => [(request.mrrIface, ds, request.mrrLoc)]
    None => []
  OpProjected => []
  OpNumLit _ => match o.pred.args
    [] => []
    ds => [(o.pred.iface, ds, o.loc)]

-- S-inferred-vector-supply: the reduction itself, factored out of `residualVecObls` so
-- the DICT-ABSTRACTION channel can read the residual predicate's ARGUMENT MONOS and not
-- only the ids `VecObl` keeps.  ONE run per group: `registerInferredFor`'s vectors and
-- its slot ids are both projections of this one call (see `maybeInferConstraint`), so the
-- §3 entailment — and the `sxSite`-scoped diagnostics it can emit — fire exactly as
-- often as they did before this slice, not twice.
-- Each entry is (interface, the residual's bare-tyvar ids IN ORDER, the residual's whole
-- argument vector); a residual not entirely over this scheme's own quantified vars is
-- dropped, exactly as `keepBoundResidual` always dropped it.
export
residualBoundPreds : SiteCtx ->
  Bool ->
  List Int ->
  IfaceRef ->
  List Mono ->
  Option Loc ->
  List (IfaceRef, List Int, List Mono)
residualBoundPreds sx generalizing boundIds iface ds loc
  | isSome (boundTyvarIds boundIds ds) = []
  | not (any (i => elem i boundIds) (flatMap monoUnboundIds ds)) = []
  | otherwise =
    -- A signed binder's variables are rigid in its body, so no use chooses them.
    let chosen = if generalizing then boundIds else []
    let preds =
      residualPredsOf { sx | sxSite = loc } chosen (reqWalkStart ()) iface ds
    flatMap (keepBoundResidualPred sx.sxModule boundIds) preds

keepBoundResidualPred : ModuleCtx ->
  List Int ->
  (IfaceRef, List Mono) ->
  List (IfaceRef, List Int, List Mono)
keepBoundResidualPred mctx boundIds (iface, args) =
  match boundTyvarIds boundIds args
    Some ids => [(iface, ids, args)]
    None => residualMixedPred mctx boundIds iface args

-- ── #1905: the INFERRED twin of `declaredOblMixed` (#1161 SYMPTOM 2) ─────────────
-- Dropping a residual that is not ALL bare bound tyvars is
-- #1549's exact defect one shape over: `useIx x = ix x 'z'` leaves the residual
-- `Ix t Char`, `boundTyvarIds` answered `None` on the `Char`, and the predicate reached
-- neither useIx's scheme nor its callers' obligation lists — `check` printed
-- `useIx : a -> Int`, and `main = println (useIx 'q')` was accepted on all four verbs,
-- printing `222` out of `impl Ix Int Char`.  §4.2 OD2 says a non-ground predicate defers
-- to the binder that quantifies its variables and is discharged at each USE SITE, and
-- `VecObl` has carried exactly this mixed shape since #1161 — ids for the bare-tyvar
-- positions, the whole vector in `voArgs`, instantiated per call by `substVecOblArgs`.
-- MEASURED that the declared half already does the right thing on the identical body:
-- with `useIx : Ix a Char => a -> Int` written out, `useIx 5` runs and prints `222`
-- while `useIx 'q'` is rejected on check/run/build with
-- `No impl of Ix for Char Char` at the call site.  This makes the INFERRED context
-- reach the same verdict, which is §4 `(gen)`'s whole claim (OD6(a): declared and
-- inferred contexts defer identically).
--
-- The ids are `declaredOblMixed`'s, read by the same `declaredOblArgId`, for the reason
-- `xmodVecObl`'s header states about ITS reuse of them: this is one fact about one
-- predicate recorded on three channels, and a channel admitting a wider argument class
-- than its siblings is a new divergence rather than a fix.  Since #1937 THREE argument
-- classes carry — a BARE tyvar bound by this scheme, a GROUND argument, and a STRUCTURED
-- argument all of whose tyvar leaves are bound by this scheme — and that third class
-- arrived on all three channels in one change, together with the structural
-- `substOblArgs` walk that makes it instantiable.
-- A residual of an inferred context can also mention a variable this scheme does not
-- quantify: one the binder shares with its enclosing scope (`v`'s type in
-- `g v = let f = i => v[i]; f 0`, or a literal's variable handed to the enclosing
-- boundary), or one no type of the binder mentions.  Such a variable is the same
-- variable at every use, and `substOblArg` keeps it as itself, so the residual is
-- admitted: no other channel carries the goal.  A variable another
-- binder declared (`declaredSigVarIds`: an inner local's quantified variable, in the
-- inner local's own goal) is not shared: that goal is the inner binder's, already in
-- its scheme, so it is not admitted here.  Neither other channel reaches this class: a
-- signature and an imported context quantify every variable they name.  At least one
-- bound tyvar is required: a residual over no quantified variable is not this
-- binder's to defer, and stays where it was recorded.
residualMixedPred : ModuleCtx ->
  List Int ->
  IfaceRef ->
  List Mono ->
  List (IfaceRef, List Int, List Mono)
residualMixedPred mctx boundIds iface args =
  let ids = flatMap (declaredOblArgId boundIds) args
  let declared = mctx.mcCells.declaredSigVarIds.value
  let foreign =
    i => not (containsI i boundIds) && omHasKey (intToString i) declared
  if isEmptyL ids || anyList foreign (flatMap monoUnboundIds args) then
    []
  else
    [(iface, ids, args)]

-- §3 inst, run for its residual rather than for a verdict (§4.2 OD2).  A goal with no
-- concrete-headed argument is its own residual and is not entered.  Any other goal,
-- including one that mixes a concrete head with a free variable (`Conv (Wrap t) u`), is
-- matched against the instances (`findMatchingImplReqsU`), whose matcher binds an
-- instance-head variable to whatever stands at its position but never binds a free
-- goal variable: an instance is selected only where it is generic exactly where the
-- goal is still free, so `impl Conv Int Bool` is never selected for `Conv (Wrap t) u`.
-- The selected instance's `requires`, under the match, are solved in turn, and so is
-- the context of each super instance the goal's construction selects, beyond what
-- those leave (`superGoalsEntered`).
-- - No instance matches: `unroutedResidual` decides between a reject at the goal's site
--   and keeping the goal as its own residual.
-- - The match, or the instance a super goal of its construction selects, is not the one
--   every use selects (`residualSelectionStable`, §6.1.3): the goal is kept as
--   written, so each use selects at its own instantiation, its supers included.  [chosen]
--   are the variables the binder's uses choose: the quantified variables of a
--   generalizing binder, and none at a signed binder, whose goal is reduced where it
--   stands.
-- The walk is bounded by the shared `requires` measure (`reqWalkEnter`, DICT §3 W2): a
-- cyclic instance is `T-REQUIRES-CYCLE` and a context that keeps growing its goal is
-- `T-REQUIRES-DEPTH`, both at `sxSite`, so a goal that leaves no residual because
-- the walk stopped is never a silent `[]`.  Each goal is solved once per walk
-- (`solvedOnWalk`) and the residuals come back deduplicated, so a goal the `requires`
-- reach along many paths costs one solve.  [chosen] and `sxSite` are fixed for
-- the walk `residualBoundPreds` starts, which is why they are not part of that key.
residualPredsOf : SiteCtx ->
  List Int ->
  ReqWalk ->
  IfaceRef ->
  List Mono ->
  List (IfaceRef, List Mono)
residualPredsOf sx chosen walk0 iface0 args0 = go walk0 iface0 args0
  where
    go walk iface args
      | not (anyConcreteHead args) = [(iface, args)]
      | otherwise =
        match (reqWalkReported
          sx.sxModule
          sx.sxSite
          (reqWalkEnter walk iface args))
          None => []
          Some next => solvedOnWalk sx.sxModule next iface args (_ =>
            let univ = sx.sxModule.mcCells.residualUnivRef.value
            match findMatchingImplReqsU ReadsHead sx univ iface args
              None => unroutedResidual sx iface args
              Some (subst, reqs) =>
                if not
                  (residualSelectionStable
                    sx.sxModule
                    chosen
                    (map (reqToObligation sx.sxModule subst) reqs)
                    iface
                    args) then
                  [(iface, args)]
                else
                  let own =
                    flatMap
                      (r => go next (fst r) (snd r))
                      (map (reqToObligation sx.sxModule subst) reqs)
                  superCarriedResiduals
                    sx.sxModule.mcGraph
                    own
                    (flatMap
                      (e =>
                        flatMap
                          (r => go e.sgWalk (fst r) (snd r))
                          (reqObligationsFor
                            ReadsHead
                            sx
                            univ
                            e.sgIface
                            e.sgArgs))
                      (superGoalsEntered
                        sx.sxModule
                        univ
                        walk
                        sx.sxSite
                        own
                        iface
                        args)))

-- `residualPredsOf`'s `None` arm: no impl of this interface matches the goal
-- (`reqObligationsFor` states why `None` means that).
-- The predicate must reach a verdict: DICT-SEMANTICS §4.2 gives exactly two
-- dispositions, and this arm picks between them rather than dropping the goal
-- (#1578 `h x y = conv (Wrap x) y`, #1905 `useIx x = ix x 'z'`):
--   * OD1 — the goal is DECIDABLE here, so discharge it here.  `residualRefutableNow`
--     is the test, and it is the *structurally refutable* population OD1 enumerates,
--     not the *ground* one: the RECEIVER's head is a concrete tycon (hence stable —
--     grounding is monotone, no later substitution can move it) and NO impl of this
--     interface heads at that tycon or is headless, so `match(IE, π)` is empty now and
--     stays empty however the goal's remaining free arguments instantiate.  That is
--     #1578: `Conv (Wrap t) u` against a program whose only impl is `Conv Int Bool`.
--   * OD2 — otherwise the goal is its OWN residual and defers outward to the binder
--     that quantifies its variables, discharged at each use site by `(var)`.  That is
--     #1905: `Ix t Char` CAN still match `impl Ix Int Char` (`t := Int`), so rejecting
--     it here would be a false reject — MEASURED as a live accept, `useIx 5` prints
--     `222` and must keep doing so.  The verdict lands where it is decidable, at
--     `main`'s `useIx 'q'`.
-- THE OD1 arm reports through `T-NO-IMPL`, the existing code, and mints nothing new.
-- `DIAGNOSTIC-CODES-DESIGN.md` draws the line at cause, and it already puts this arm on
-- that side: `T-NO-IMPL` is *"no instance matches"*, which `T-REQUIRES-DEPTH`
-- ("instances matched all the way down and the chain did not bottom out") is
-- defined against.  A second code for the same fact reached one channel over would
-- be a taxonomy split, not a distinction — and `pushNoImplError` also carries the
-- derivable-iface / tuple-call hints, which apply here verbatim.
-- THE OD2 arm is why `keepBoundResidualPred` had to widen in the same slice.  Handing
-- `[(iface, args)]` back here is necessary and NOT sufficient: `Ix t Char` is a MIXED
-- vector, and the ids-only `boundTyvarIds` filter one call up dropped every such
-- residual on the floor — the same drop, one shape over.  See `residualMixedPred`.
unroutedResidual : SiteCtx ->
  IfaceRef ->
  List Mono ->
  List (IfaceRef, List Mono)
unroutedResidual sx iface args
  | residualRefutableNow sx.sxModule iface args =
    pushNoImplError sx.sxModule iface sx.sxSite args
    []
  | otherwise = [(iface, args)]

-- OD1's decidability test for this arm, and it is deliberately a CANDIDACY question
-- ("could any impl of this interface ever head-match this goal?") rather than the
-- MATCH question `findMatchingImplReqsU` just answered No to.  The difference is the
-- whole soundness of the reject: `Ix Int t` fails the match (a concrete impl-head
-- pattern against an unbound goal argument is `matchStep`'s `MFail`) while an
-- instantiation of `t` would satisfy it, so a reject keyed on the match would be a
-- false reject on every partially-free vector.  Candidacy keys on the RECEIVER head
-- alone, which is the one position `matchStep` can never recover by substitution once
-- it is a concrete tycon.
-- `goalHeadCon`'s `None` — a bare-tyvar receiver — is NOT refutable and must answer
-- False: that is #1905's own goal, and rejecting it is the false reject above.
-- READ OVER `bodyImplEnvRef`, the registry, not `residualUnivRef`.
-- Deliberate, and NOT a second selector: this is an existence read, the only decision it
-- makes is reject-vs-defer, and it is the twin of `ieCandidatesForIface` — same two
-- bucket reads (the goal head's own bucket plus the headless one), same
-- `ieRowIfaceMatches` comparator, minus the head-vector match candidacy must not apply.
-- Reading the registry fails toward DEFERRAL, and a deferred goal still gets its
-- verdict at the use site.
--
-- #1939 / #1938 (OPEN WORLD): THE HEAD-candidacy test is necessary but not
-- Sufficient, and on its own it refutes by what the compilation unit happens to have
-- LOADED.  The paragraph above argues candidacy is stable under substitution — true,
-- and it is the only thing the goal's OWN shape can make stable.  What it does NOT
-- establish is that `IE` is stable, and `IE` is not: the loaded module graph never
-- contains a module's DEPENDENTS, so `ieHeadCandidateExists` answering False means
-- *"no impl heads there in this graph"*, never *"no impl heads there"*.  For a goal
-- that is still open — any argument carrying a type VARIABLE, unification (`TVar`)
-- or declared-and-skolemized (`TRigid`) — that difference decides acceptance:
--   * #1939 shape (1): `f : Conv (Wrap a) b => Wrap a -> b -> String` with no `Conv`
--     impl in the file.  BASE rejected `f`'s DEFINITION (`No impl of Conv for Wrap a
--     b`) — a declared, never-called, perfectly legal constrained function.
--   * #1939 shape (2) / #1938: `medaka check <library module>`.  `a.mdk` infers `Conv
--     (Wrap α) β` for `h`; the satisfying `impl Conv (Wrap Int) Bool` lives in `b.mdk`,
--     which IMPORTS `a` and so is absent from `a`'s own load graph.  BASE rejected a
--     module that the whole project compiles fine.
-- ⇒ REFUTE ONLY A CLOSED GOAL.  A closed vector cannot instantiate further, so its
-- verdict is the one the use site would reach anyway and OD1 keeps its whole point
-- (`residualPredsOf` reaches here with ground `requires` vectors after a reduction
-- step, so this arm is not thereby dead).  An OPEN vector defers outward as OD2 —
-- `unroutedResidual`'s `otherwise` — and is adjudicated where it grounds, at the use
-- site, by `checkOneCallObligation`.  #1578 is exactly that: `Conv (Wrap α) β` now
-- defers out of `h`, and `main`'s `h 5 True` forces `Conv (Wrap Int) Bool`, which is
-- closed and still rejects.  The reject MOVED; it did not go away.
-- This is an acceptance widening ([W-QUIETER]) and its narrow half is the point:
-- the illegal siblings of both shapes still reject, one site further out.  Guarded in
-- both directions by `test/dict_fixtures/s-open-world-*`, plus the untouched #1578 /
-- #1905 rows whose REJECT verdicts are deliberately location-free.
residualRefutableNow : ModuleCtx -> IfaceRef -> List Mono -> Bool
residualRefutableNow mctx iface args = match goalHeadCon args
  None => False
  Some hk =>
    monoVectorClosed args
      && not (ieHeadCandidateExists mctx.mcCells.bodyImplEnvRef.value iface hk)

-- `T-REQUIRES-DEPTH` (issue 1562), worded in the user's vocabulary: the thing they wrote
-- is a `requires` clause.  It renders the goal reached when the fuel ran out, not the
-- goal originally posed, hence "still needed … after N steps".  Only a chain whose steps
-- do not shrink the goal reaches it (`reqWalkEnter`), so the remedy it offers is a
-- smaller `requires` or a direct impl, never less nesting at the call site.
requiresDepthMsg : IfaceRef -> List Mono -> String
requiresDepthMsg iface args =
  "cannot resolve this constraint: following the `requires` clauses of the matching impls still needed `\{iface.irName} \{ppPredArgsShared args}` after \{intToString requiresNonShrinkingFuel} steps that did not make the goal smaller, the limit; make the `requires` of the impls in this chain smaller than their heads, or add a direct `impl \{iface.irName} ...` for one of the types in the chain"

-- `T-REQUIRES-CYCLE`: following `requires` from a goal reached that same goal again, so
-- no finite chain resolves it.  It names the impl whose `requires` posed the repeat (the
-- one the selector picks for the parent goal), and the repeated goal.
requiresCycleMsg : ModuleCtx ->
  IfaceRef ->
  List Mono ->
  IfaceRef ->
  List Mono ->
  String
requiresCycleMsg mctx parentIface parentArgs iface repeated =
  let args = typesHere mctx repeated
  "cannot resolve this constraint: the `requires` of \{requiringImplLabel mctx parentIface parentArgs} asks for `\{iface.irName} \{ppPredArgsShared args}`, which this chain of `requires` is already resolving, so it never ends; change that `requires` clause so it does not lead back to a goal it resolves"

-- The impl the selector picks for [iface] at [args], as written in its declaration.
requiringImplLabel : ModuleCtx -> IfaceRef -> List Mono -> String
requiringImplLabel mctx iface args =
  match (ieSelectRowByIface
    (siteFor mctx)
    mctx.mcCells.bodyImplEnvRef.value
    iface
    args)
    Some row =>
      "`impl \{iface.irName} \{join " " (map ppTyAtom (ieRowTys row))}`"
    None => "the matching `impl \{iface.irName} ...`"

-- the residual predicates a group's recorded deltas leave over [boundIds], for the
-- DICT-ABSTRACTION channel (`registerInferredFor`). Reads the same two deltas through
-- the same two projections, so the scheme and evidence channels cannot see different
-- predicates. Each triple carries one COMPLETE predicate: its exact interface, its
-- lead id and its full argument vector. The producer below deduplicates and opens one
-- slot per such predicate; the lead is ordering/indexing information, not slot identity.
residualInferredPreds : ModuleCtx ->
  List Int ->
  List (IfaceRef, List Mono, Option Loc) ->
  List (IfaceRef, Int, List Mono)
residualInferredPreds mctx boundIds preds =
  flatMap (residualInferredPredOf mctx boundIds) preds

residualInferredPredOf : ModuleCtx ->
  List Int ->
  (IfaceRef, List Mono, Option Loc) ->
  List (IfaceRef, Int, List Mono)
residualInferredPredOf mctx boundIds (iface, ds, loc) =
  flatMap
    leadInferredPred
    (residualBoundPreds (siteFor mctx) True boundIds iface ds loc)

-- the DIRECT arm's twin: a predicate every one of whose arguments is already a bound
-- tyvar IS its own residual (`residualVecObls` returns [] for it by design), so its own
-- monos supply the vector and its lead opens the slot. A recursive sibling can
-- inherit this predicate without an occurrence of its own.
directInferredPreds : List Int ->
  List (IfaceRef, List Mono, Option Loc) ->
  List (IfaceRef, Int, List Mono)
directInferredPreds boundIds preds =
  flatMap (directInferredPredOf boundIds) preds

directInferredPredOf : List Int ->
  (IfaceRef, List Mono, Option Loc) ->
  List (IfaceRef, Int, List Mono)
directInferredPredOf boundIds (iface, ds, _) = match boundTyvarIds boundIds ds
  Some ids => leadInferredPred (iface, ids, ds)
  None => []

-- the receiver id of a deferred predicate — the one this scheme opens a dict slot for.
leadInferredPred : (IfaceRef, List Int, List Mono) ->
  List (IfaceRef, Int, List Mono)
leadInferredPred (iface, ids, args) = match ids
  id :: _ => [(iface, id, args)]
  [] => []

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

inferredPredicateSlots : List (IfaceRef, Int, List Mono) -> List PredicateSlot
inferredPredicateSlots vecs =
  map
    (predicateSlotFromExpanded omEmpty)
    (dedupSlotVecs (flatMap inferredPredicatePair vecs))

inferredPredicatePair : (IfaceRef, Int, List Mono) -> List (CSlot, List Mono)
inferredPredicatePair (iface, id, args)
  | iface.irName == "" = []
  | otherwise = [(CSlot { csIface = iface, csId = id }, args)]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "addFunConstraintDeclared" false) (mem "HeadScope" true) (mem "HeadUse" true) (mem "SigVars" false) (mem "Provenance" true) (mem "PredicateSlotArgs" true) (mem "OblProjection" true) (mem "NumericPredicateTraceStage" true) (mem "NumBoundaryDisposition" true) (mem "MethodReturnTraceStage" true) (mem "GoalReach" true) (mem "GivenProvenance" true) (mem "HeldWrittenGoal" true) (mem "CDeclaredPrefix" true) (mem "BuiltinClass" true) (mem "ArmedGuard" true) (mem "CSlot" true) (mem "JoinContext" true) (mem "LocalAbs" true) (mem "NumGuard" true) (mem "Predicate" true) (mem "PredicateSlot" true) (mem "ReqStep" true) (mem "SiteCtx" true) (mem "SuperGoalEntry" true) (mem "UObligation" true) (mem "ClassEnv" false) (mem "FunSlotTable" false) (mem "funSlotRowsNamed" false) (mem "funSlotTableAfterModule" false) (mem "predicateSlotIndexInsert" false) (mem "predicateSlotIndexOf" false) (mem "predicateSlotIndexOwn" false) (mem "predicateSlotIndexOwnRows" false) (mem "predicateSlotRowWithoutArgs" false) (mem "PredicateSlotSeed" true) (mem "predicateSlotSeed" false) (mem "ConstraintReg" false) (mem "DeclaringBinder" true) (mem "WrittenContext" true) (mem "DynCtx" false) (mem "dynFor" false) (mem "GoalWindow" false) (mem "GraphCtx" false) (mem "ImplRow" true) (mem "ImplUniverse" false) (mem "MethodReturnRequest" false) (mem "MethodReturnResolution" false) (mem "ModuleCtx" false) (mem "NumBoundary" true) (mem "ReqWalk" false) (mem "ScopedImplMethod" false) (mem "ScopedScheme" false) (mem "siteFor" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "authvarId" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" true) (mem "Effvar" false) (mem "effvarId" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "authCellsIn" false) (mem "authRoots" false) (mem "effectCells" false) (mem "effectRoots" false) (mem "locSpanKey" false) (mem "headsUnifier" false) (mem "isUnboundTvar" false) (mem "allConcreteHeads" false) (mem "anyConcreteHead" false) (mem "anyListM" false) (mem "boundTyvarIds" false) (mem "cohApply" false) (mem "concreteHeadVarIds" false) (mem "containsI" false) (mem "declaredOblArgId" false) (mem "dedupI" false) (mem "findTvarInMono" false) (mem "hasOpenRow" false) (mem "headTyconMono" false) (mem "isBareTyvarMono" false) (mem "locEq" false) (mem "matchTyMono" false) (mem "groupArgUnboundIds" false) (mem "monoArgUnboundIds" false) (mem "monoArrowUnboundIds" false) (mem "monoClosed" false) (mem "monoTyvarIds" false) (mem "monoUnboundIds" false) (mem "monoVarCells" false) (mem "monoVectorClosed" false) (mem "oncePerVars" false) (mem "schemeIds" false) (mem "schemeMono" false) (mem "sigCellsOf" false) (mem "sigRigidBindings" false) (mem "spineHeadMono" false) (mem "substMono" false) (mem "tconBuiltin" false) (mem "tyvarId" false) (mem "abstractSlotIds" false) (mem "declaredOblArgOk" false) (mem "oblArgKey" false) (mem "unrigidSig" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "unqualified" false) (mem "ambiguousImplMsg" false) (mem "elselessIfHelp" false) (mem "appendsNumber" false) (mem "interpolateHelp" false) (mem "ordinalWord" false) (mem "sigVarGoalMsg" false) (mem "uncoveredGoalMsg" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "dynAtIfSome" false) (mem "isDeeperThanOwner" false) (mem "renderEvidenceBinder" false) (mem "wLive" false) (mem "wRest" false) (mem "wWindow" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "builtinIfaceRef" false) (mem "ceMethodTyAt" false) (mem "dispatchTyparams" false) (mem "ieHeadCandidateExists" false) (mem "ieRowInst" false) (mem "ieRowOrd" false) (mem "ieRowTys" false) (mem "instRefSeq" false) (mem "methodSlotKey" false) (mem "oblIfaceKey" false) (mem "sameIfaceDecl" false) (mem "superLookup" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "boundaryOwnsOpen" false) (mem "typesHere" false) (mem "ifaceLabelHere" false) (mem "malformedImplAnswers" false) (mem "noteMalformedImplAnswer" false) (mem "pushAmbiguityAt" false) (mem "pushBoundaryAmbiguity" false) (mem "pushNamingIface" false) (mem "pushNoImplError" false) (mem "pushTypeErrorHelpFixAt" false) (mem "pushTypeErrorHelpOnceAt" false) (mem "pushTypeErrorOnceAt" false) (mem "pushTypeErrorOncePerSite" false) (mem "pushUndeterminedNoImpl" false) (mem "writtenIfaceHere" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "freshVar" false) (mem "isPoisoned" false) (mem "lowerOwnedRoot" false) (mem "monoUnboundVarLevels" false) (mem "poisonVars" false) (mem "recordOblAt" false) (mem "unifyIn" false))))
(DUse false (UseGroup ("types" "tc_decls_types") ((mem "fromAstTypeE" false))))
(DUse false (UseGroup ("types" "tc_decls") ((mem "methodDictArityOf" false))))
(DUse false (UseGroup ("types" "tc_solve_givens") ((mem "givensOnChain" false) (mem "knownPredicateSlot" false) (mem "givenAnswers" false) (mem "givenVectorAt" false) (mem "goalGivenAt" false) (mem "slotsGivenWithin" false) (mem "slotStates" false) (mem "predicateSlotKnownArgs" false) (mem "predicateSlotKnownSupers" false) (mem "registerSlotPredGivens" false))))
(DUse false (UseGroup ("types" "tc_solve_entail") ((mem "reqWalkMemo" false) (mem "determinedGoalInstance" false) (mem "goalCandidates" false) (mem "goalHeadCon" false) (mem "goalReach" false) (mem "goalRows" false) (mem "ieSelectRowByIface" false) (mem "noteNumericPredicateTrace" false) (mem "requiresNonShrinkingFuel" false) (mem "reqWalkEnter" false) (mem "reqWalkStart" false) (mem "rowCountsFor" false) (mem "rowHeadMatchesShape" false) (mem "rowHeadMatchesByBinding" false) (mem "findMatchingImplReqsU" false) (mem "selectableHead" false) (mem "goalsClosed" false) (mem "goalIsProjection" false) (mem "heldRowReqs" false) (mem "headScopeAt" false) (mem "reportGivenQualifiers" false) (mem "reportHeadQualifiers" false) (mem "reportHeadRowsDiffer" false) (mem "reportHeadDiffers" false) (mem "settleGoalQualifiers" false) (mem "implMatchesU" false) (mem "univConcreteBucket" false) (mem "univHeadless" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "builtinClassPresent" false) (mem "determinationCandidates" false) (mem "givenReachable" false) (mem "reachableGivens" false) (mem "givenRulesOut" false) (mem "enclosingVarIds" false) (mem "fileDeterminedRow" false) (mem "goalAnsweredBy" false) (mem "goalDefersOpenWorld" false) (mem "goalIdsClaimed" false) (mem "goalsOnVar" false) (mem "goalWindowOf" false) (mem "improvementPool" false) (mem "methodReturnAmbiguousWithoutGiven" false) (mem "methodReturnArgs" false) (mem "methodReturnResolutionValid" false) (mem "methodReturnWanted" false) (mem "noteMethodReturnTrace" false) (mem "noteWalkGoalJudged" false) (mem "occurrenceDispatchMonos" false) (mem "outerRigidIds" false) (mem "pushLocalDictApp" false) (mem "reqToObligation" false) (mem "residualSelectionStable" false) (mem "rigidHeadInstanceContext" false) (mem "posedByLocalUses" false) (mem "settleLocalGoals" false) (mem "solvedOnWalk" false) (mem "solveExactReturnOnce" false) (mem "superGoalClosure" false) (mem "uOblArgs" false) (mem "walkGoalJudged" false))))
(DUse false (UseGroup ("types" "solver_contract") ((mem "SolverOutcome" true) (mem "SolverFailure" true) (mem "ClassPredicate" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "tabKeyEq" false) (mem "methodLevelConstraints" false) (mem "Decl" true) (mem "Loc" true) (mem "Require" true) (mem "Super" true) (mem "Ty" true) (mem "implMethodName" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "SolverEvidence" true) (mem "PrerequisiteEvidence" true) (mem "ScopeId" true))))
(DUse false (UseGroup ("types" "repr") ((mem "Tyvar" true) (mem "IfaceRef" true) (mem "Mono" true) (mem "Scheme" true) (mem "VecObl" true) (mem "lookupAssocI" false) (mem "normalize" false) (mem "ppMonosShared" false) (mem "ppPredArgsShared" false) (mem "ppTyAtom" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("support" "ordmap") ((mem "omDelete" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omSize" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "dedupBy" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "lenKey" false) (mem "listLen" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "indexed" false) (mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("types" "registry") ((mem "regKeyOfTab" false) (mem "regKeyRender" false))))
(DUse false (UseAlias ("types" "scopes") "Scopes"))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "predicateSlotView" (TyFun (TyCon "PredicateSlot") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "predicateSlotView" ((PVar "s")) (EMatch (EFieldAccess (EVar "s") "psBoundIds") (arm (PList) () (ETuple (ERecordCreate "CSlot" ((fa "csIface" (EFieldAccess (EVar "s") "psIface")) (fa "csId" (ELit (LInt 0))))) (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EVar "s") "psArgs")))) (arm (PCons (PVar "id") PWild) () (ETuple (ERecordCreate "CSlot" ((fa "csIface" (EFieldAccess (EVar "s") "psIface")) (fa "csId" (EVar "id")))) (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EVar "s") "psArgs"))))))
(DTypeSig true "predicateSlotTableWithoutArgs" (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))))
(DFunDef false "predicateSlotTableWithoutArgs" ((PVar "entries")) (EApp (EApp (EVar "map") (EVar "predicateSlotRowWithoutArgs")) (EVar "entries")))
(DTypeSig false "oblAsTuple" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "oblAsTuple" ((PVar "gctx") (PVar "o")) (ETuple (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o")) (EFieldAccess (EVar "o") "loc")))
(DTypeSig true "callOblsWindow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "callOblsWindow" ((PVar "mctx") (PVar "mark")) (EApp (EApp (EVar "wholeGoals") (EVar "mctx")) (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EVar "mark"))))
(DTypeSig true "liveCallObls" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "liveCallObls" ((PVar "mctx") (PVar "mark")) (EApp (EApp (EVar "wholeGoals") (EVar "mctx")) (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EVar "mark"))))
(DTypeSig false "wholeGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "wholeGoals" ((PVar "mctx") (PVar "goals")) (EBinOp "|>" (EBinOp "|>" (EVar "goals") (EApp (EVar "map") (EApp (EVar "oblAsTuple") (EFieldAccess (EVar "mctx") "mcGraph")))) (EApp (EVar "filterList") (ELam ((PTuple (PVar "iface") (PVar "args") PWild)) (EApp (EApp (EApp (EVar "isWholeVector") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args"))))))
(DTypeSig false "isWholeVector" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "isWholeVector" ((PVar "gctx") (PVar "iface") (PVar "args")) (EMatch (EApp (EApp (EVar "superLookup") (EVar "gctx")) (EVar "iface")) (arm (PCon "Some" (PTuple (PVar "typarams") PWild)) () (EBinOp ">=" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EVar "typarams")))) (arm (PCon "None") () (EVar "True"))))
(DTypeSig false "numericPredicateTraceOn" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Unit") (TyCon "Bool"))))
(DFunDef false "numericPredicateTraceOn" ((PVar "gctx") PWild) (EMatch (EFieldAccess (EVar "gctx") "trace") (arm (PCon "Some" (PVar "sink")) () (EFieldAccess (EVar "sink") "tsNumericPredicateEnabled")) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "reqWalkReported" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ReqStep") (TyApp (TyCon "Option") (TyCon "ReqWalk"))))))
(DFunDef false "reqWalkReported" ((PVar "_mctx") PWild (PCon "ReqOn" (PVar "walk"))) (EApp (EVar "Some") (EVar "walk")))
(DFunDef false "reqWalkReported" ((PVar "mctx") (PVar "loc") (PCon "ReqCycle" (PVar "parentIface") (PVar "parentArgs") (PVar "iface") (PVar "args"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TRequiresCycle")) (EVar "loc")) (EApp (EApp (EApp (EApp (EApp (EVar "requiresCycleMsg") (EVar "mctx")) (EVar "parentIface")) (EVar "parentArgs")) (EVar "iface")) (EVar "args")))) (DoExpr (EVar "None"))))
(DFunDef false "reqWalkReported" ((PVar "mctx") (PVar "loc") (PCon "ReqDeep" (PVar "iface") (PVar "args"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TRequiresDepth")) (EVar "loc")) (EApp (EApp (EVar "requiresDepthMsg") (EVar "iface")) (EApp (EApp (EVar "typesHere") (EVar "mctx")) (EVar "args"))))) (DoExpr (EVar "None"))))
(DFunDef false "reqWalkReported" ((PVar "_mctx") PWild (PCon "ReqStopped")) (EVar "None"))
(DTypeSig true "registerLocalAbs" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Scheme") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (TyCon "Unit")))))))
(DFunDef false "registerLocalAbs" ((PVar "mctx") (PVar "name") (PVar "lscope") (PVar "sch") (PVar "slotsOver")) (EBlock (DoLet false false (PVar "boundIds") (EApp (EVar "schemeIds") (EVar "sch"))) (DoLet false false (PVar "slots") (EIf (EApp (EVar "isEmptyL") (EVar "boundIds")) (EListLit) (EApp (EVar "slotsOver") (EVar "boundIds")))) (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "localAbs")) (DoLet false false (PVar "recOccs") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "st") "lasRecOccs") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "lasRecOccs")) (EApp (EApp (EVar "omDelete") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "st") "lasRecOccs") "value")))) (DoExpr (EMatch (EVar "slots") (arm (PList) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "lasBinders")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "None")) (EFieldAccess (EFieldAccess (EVar "st") "lasBinders") "value")))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "registerSlotPredGivens") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "lscope")) (ELit (LInt 0))) (EVar "slots"))) (DoLet false false (PVar "la") (ERecordCreate "LocalAbs" ((fa "laScope" (EVar "lscope")) (fa "laSlots" (EVar "slots")) (fa "laParams" (EApp (EApp (EApp (EApp (EVar "localAbsParams") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "lscope")) (ELit (LInt 0))) (EVar "slots")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "lasBinders")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EVar "Some") (EVar "la"))) (EFieldAccess (EFieldAccess (EVar "st") "lasBinders") "value")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "ev") (PVar "scope") (PVar "at"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushLocalDictApp") (EVar "mctx")) (EVar "name")) (EVar "ev")) (EVar "la")) (EListLit)) (EVar "scope")) (EVar "at")) (EApp (EVar "schemeMono") (EVar "sch"))))) (EVar "recOccs")))))))))
(DTypeSig true "localAbsSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "PredicateSlot")))))))
(DFunDef false "localAbsSlots" ((PVar "mctx") (PVar "oblN0") (PVar "callN0") (PVar "boundIds")) (EApp (EVar "inferredPredicateSlots") (EApp (EApp (EApp (EApp (EVar "predsLeftOver") (EVar "mctx")) (EVar "boundIds")) (EVar "oblN0")) (EVar "callN0"))))
(DTypeSig true "predsLeftOver" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Mono")))))))))
(DFunDef false "predsLeftOver" ((PVar "mctx") (PVar "boundIds") (PVar "oblN0") (PVar "callN0")) (EBlock (DoLet false false (PVar "addedObls") (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "oblN0"))) (DoLet false false (PVar "callObls") (EApp (EApp (EVar "liveCallObls") (EVar "mctx")) (EVar "callN0"))) (DoLet false false (PVar "preds") (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EVar "oblPredOf") (EFieldAccess (EVar "mctx") "mcGraph"))) (EVar "addedObls")) (EApp (EApp (EVar "flatMap") (EVar "callPredOf")) (EVar "callObls")))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "directInferredPreds") (EVar "boundIds")) (EVar "preds")) (EApp (EApp (EApp (EVar "residualInferredPreds") (EVar "mctx")) (EVar "boundIds")) (EVar "preds"))))))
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
(DTypeSig true "dedupPredicateSlots" (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyCon "PredicateSlot"))))
(DFunDef false "dedupPredicateSlots" ((PVar "slots")) (EApp (EApp (EVar "dedupBy") (ELam ((PVar "s")) (EApp (EVar "cslotVecKey") (EApp (EVar "predicateSlotView") (EVar "s"))))) (EVar "slots")))
(DTypeSig false "predicateSlotFromExpanded" (TyFun (TyApp (TyCon "OrdMap") (TyCon "PredicateSlot")) (TyFun (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "PredicateSlot"))))
(DFunDef false "predicateSlotFromExpanded" ((PVar "idx") (PVar "pair")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "cslotVecKey") (EVar "pair"))) (EVar "idx")) (arm (PCon "Some" (PVar "s")) () (EVar "s")) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "slot") (PVar "args")) (EVar "pair")) (DoExpr (ERecordCreate "PredicateSlot" ((fa "psIface" (EFieldAccess (EVar "slot") "csIface")) (fa "psArgs" (EApp (EVar "PSArgsKnown") (EVar "args"))) (fa "psBoundIds" (EApp (EVar "dedupI") (EBinOp "::" (EFieldAccess (EVar "slot") "csId") (EApp (EApp (EVar "flatMap") (EVar "monoTyvarIds")) (EVar "args"))))))))))))
(DTypeSig true "dedupSlotVecs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono")))) (TyApp (TyCon "List") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "dedupSlotVecs" ((PVar "xs")) (EApp (EApp (EVar "dedupBy") (EVar "cslotVecKey")) (EVar "xs")))
(DTypeSig false "cslotKey" (TyFun (TyCon "CSlot") (TyCon "String")))
(DFunDef false "cslotKey" ((PVar "s")) (EBinOp "++" (EApp (EVar "lenKey") (EApp (EVar "regKeyRender") (EApp (EVar "regKeyOfTab") (EApp (EVar "oblIfaceKey") (EFieldAccess (EVar "s") "csIface"))))) (EApp (EVar "intToString") (EFieldAccess (EVar "s") "csId"))))
(DTypeSig false "cslotVecKey" (TyFun (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "String")))
(DFunDef false "cslotVecKey" ((PTuple (PVar "s") (PVar "vec"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "cslotKey") (EVar "s")))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EVar "map") (EVar "oblArgKey")) (EVar "vec"))))) (ELit (LString ""))))
(DTypeSig true "numConstrainedIds" (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "numConstrainedIds" ((PVar "obls")) (EApp (EApp (EVar "flatMap") (EVar "numObligIds")) (EVar "obls")))
(DTypeSig false "numObligIds" (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "numObligIds" ((PVar "o")) (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpMethodOcc" PWild PWild (PVar "occ") PWild) () (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName") (ELit (LString "Num"))) (EApp (EVar "monoUnboundIds") (EVar "occ")) (EListLit))) (arm (PCon "OpExactReturn" (PVar "request")) () (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName") (ELit (LString "Num"))) (EApp (EVar "monoUnboundIds") (EFieldAccess (EVar "request") "mrrOccurrence")) (EListLit))) (arm (PCon "OpProjected") () (EListLit)) (arm (PCon "OpNumLit" (PVar "occ")) () (EApp (EVar "monoUnboundIds") (EVar "occ")))))
(DTypeSig false "armNumGuard" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "NumGuard") (TyCon "ArmedGuard"))))
(DFunDef false "armNumGuard" ((PVar "gctx") (PVar "guard")) (ERecordCreate "ArmedGuard" ((fa "agWindow" (EApp (EApp (EVar "goalWindowOf") (EVar "gctx")) (EApp (EApp (EVar "filterList") (EApp (EVar "guardsDefaulting") (EVar "gctx"))) (EFieldAccess (EVar "guard") "ngGoals")))) (fa "agRigidIds" (EFieldAccess (EVar "guard") "ngRigidIds")) (fa "agOuterBelow" (EFieldAccess (EVar "guard") "ngOuterBelow")) (fa "agWithheld" (EApp (EVar "Ref") (EListLit))))))
(DTypeSig false "guardsDefaulting" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyCon "Bool"))))
(DFunDef false "guardsDefaulting" ((PVar "gctx") (PVar "o")) (EBinOp "&&" (EApp (EApp (EVar "hasVectorArgs") (EVar "gctx")) (EVar "o")) (EBinOp ">" (EApp (EVar "listLen") (EApp (EVar "dedupI") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o"))))) (ELit (LInt 1)))))
(DTypeSig false "defaultKeepsGoalsSatisfiable" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArmedGuard") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "defaultKeepsGoalsSatisfiable" ((PVar "mctx") (PVar "guard") (PVar "id")) (EApp (EApp (EVar "allList") (ELam ((PVar "i")) (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EFieldAccess (EFieldAccess (EVar "guard") "agWindow") "gwByIndex")) (arm (PCon "Some" (PVar "o")) () (EApp (EApp (EApp (EApp (EVar "goalSatisfiableAfterDefault") (EVar "mctx")) (EVar "guard")) (EVar "id")) (EVar "o"))) (arm (PCon "None") () (EVar "True"))))) (EApp (EApp (EVar "goalsOnVar") (EFieldAccess (EVar "guard") "agWindow")) (EVar "id"))))
(DTypeSig false "goalSatisfiableAfterDefault" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArmedGuard") (TyFun (TyCon "Int") (TyFun (TyCon "UObligation") (TyCon "Bool"))))))
(DFunDef false "goalSatisfiableAfterDefault" ((PVar "mctx") (PVar "guard") (PVar "id") (PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "id")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EVar "True") (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "map") (EApp (EVar "cohApply") (EApp (EVar "Ref") (EListLit (ETuple (EVar "id") (EApp (EVar "tconBuiltin") (ELit (LString "Int")))))))) (EVar "args"))) (DoLet false false (PVar "rigidIds") (EApp (EApp (EApp (EVar "outerRigidIds") (EFieldAccess (EVar "guard") "agOuterBelow")) (EVar "args")) (EFieldAccess (EVar "guard") "agRigidIds"))) (DoExpr (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "goalSatisfiable") (EVar "mctx")) (EVar "rigidIds")) (EVar "o")) (EVar "after")) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "goalSatisfiable") (EVar "mctx")) (EVar "rigidIds")) (EVar "o")) (EVar "args"))))))))))
(DTypeSig false "goalSatisfiable" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "UObligation") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))
(DFunDef false "goalSatisfiable" ((PVar "mctx") (PVar "rigidIds") (PVar "o") (PVar "args")) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")))) (EApp (EApp (EApp (EApp (EApp (EVar "givenReachable") (EVar "mctx")) (EVar "rigidIds")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope"))))
(DTypeSig true "finalizeNumBoundary" (TyFun (TyCon "DynCtx") (TyFun (TyCon "NumBoundary") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "finalizeNumBoundary" ((PVar "dyn") (PVar "boundary")) (EBlock (DoLet false false (PVar "guard") (EApp (EApp (EVar "armNumGuard") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EFieldAccess (EVar "boundary") "nbGuard"))) (DoLet false false (PVar "defaultOwnerPolicy") (EMatch (EFieldAccess (EVar "boundary") "nbDisposition") (arm (PCon "NumBoundaryOwnedMember" (PVar "owner")) () (EApp (EVar "Some") (EVar "owner"))) (arm (PCon "NumBoundaryOwnedGroup" (PVar "owner")) () (EApp (EVar "Some") (EVar "owner"))) (arm (PCon "NumBoundaryOwnedScc" PWild) () (EVar "None")) (arm (PCon "NumBoundaryOwnedMethodBody" (PVar "owner")) () (EApp (EVar "Some") (EVar "owner"))))) (DoLet false false (PVar "ambiguityOwner") (EMatch (EFieldAccess (EVar "boundary") "nbDisposition") (arm (PCon "NumBoundaryOwnedMember" (PVar "owner")) () (EApp (EVar "Some") (EVar "owner"))) (arm (PCon "NumBoundaryOwnedGroup" (PVar "owner")) () (EApp (EVar "Some") (EVar "owner"))) (arm (PCon "NumBoundaryOwnedScc" (PVar "owner")) () (EApp (EVar "Some") (EVar "owner"))) (arm (PCon "NumBoundaryOwnedMethodBody" (PVar "owner")) () (EApp (EVar "Some") (EVar "owner"))))) (DoExpr (EMatch (EFieldAccess (EVar "boundary") "nbDisposition") (arm (PCon "NumBoundaryOwnedMember" (PVar "owner")) () (EMatch (EFieldAccess (EVar "boundary") "nbMembers") (arm (PList (PVar "member")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "defaultAmbiguousNumWith") (EVar "dyn")) (EVar "defaultOwnerPolicy")) (EVar "guard")) (EApp (EVar "numGoalsByVar") (EFieldAccess (EVar "boundary") "nbDefaultObls"))) (EApp (EApp (EVar "unprotectedNumCandidates") (EFieldAccess (EVar "boundary") "nbSurvivingIds")) (EFieldAccess (EVar "boundary") "nbDefaultObls"))) (EVar "member"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "handOffNumVars") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "owner")) (EApp (EVar "monoUnboundIds") (EVar "member"))) (EFieldAccess (EFieldAccess (EVar "boundary") "nbGuard") "ngGoals"))))) (arm PWild () (EApp (EVar "panic") (ELit (LString "NumBoundaryOwnedMember must carry exactly one member")))))) (arm (PCon "NumBoundaryOwnedGroup" (PVar "owner")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "handOffNumVars") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "owner")) (EApp (EApp (EVar "flatMap") (EVar "monoArrowUnboundIds")) (EFieldAccess (EVar "boundary") "nbMembers"))) (EFieldAccess (EFieldAccess (EVar "boundary") "nbGuard") "ngGoals"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "handOffPartialVars") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "owner")) (EFieldAccess (EVar "boundary") "nbMembers")) (EFieldAccess (EFieldAccess (EVar "boundary") "nbGuard") "ngGoals"))))) (arm (PCon "NumBoundaryOwnedScc" PWild) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "defaultGroupNumWith") (EVar "dyn")) (EVar "defaultOwnerPolicy")) (EVar "guard")) (EFieldAccess (EVar "boundary") "nbSurvivingIds")) (EFieldAccess (EVar "boundary") "nbDefaultObls")) (EFieldAccess (EVar "boundary") "nbMembers"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "defaultEachMemberWith") (EVar "dyn")) (EVar "defaultOwnerPolicy")) (EVar "guard")) (EFieldAccess (EVar "boundary") "nbSurvivingIds")) (EFieldAccess (EVar "boundary") "nbDefaultObls")) (EFieldAccess (EVar "boundary") "nbMembers"))))) (arm (PCon "NumBoundaryOwnedMethodBody" PWild) () (EMatch (EFieldAccess (EVar "boundary") "nbMembers") (arm (PList PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "defaultBodyLocalNumWith") (EVar "dyn")) (EVar "defaultOwnerPolicy")) (EVar "guard")) (EFieldAccess (EVar "boundary") "nbSurvivingIds")) (EFieldAccess (EVar "boundary") "nbDefaultObls"))) (arm PWild () (EApp (EVar "panic") (ELit (LString "NumBoundaryOwnedMethodBody must carry exactly one member")))))))) (DoExpr (EMatch (EVar "ambiguityOwner") (arm (PCon "Some" (PVar "owner")) () (EApp (EApp (EApp (EApp (EApp (EVar "registerAmbiguousConstraintsOwnedBy") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "owner")) (EFieldAccess (EFieldAccess (EVar "boundary") "nbGuard") "ngOuterBelow")) (EFieldAccess (EVar "boundary") "nbAmbiguityObls")) (EFieldAccess (EVar "boundary") "nbMembers"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EUnOp "!" (EFieldAccess (EVar "guard") "agWithheld")))))
(DTypeSig false "handOffNumVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit"))))))
(DFunDef false "handOffNumVars" ((PVar "mctx") (PVar "owner") (PVar "keptIds") (PVar "goals")) (EApp (EApp (EVar "each") (ELam ((PVar "o")) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName") (ELit (LString "Num"))) (EApp (EApp (EVar "each") (ELam ((PVar "cell")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "keptIds"))) (EApp (EApp (EApp (EVar "lowerOwnedRoot") (EVar "mctx")) (EVar "owner")) (EApp (EVar "TVar") (EVar "cell"))) (ELit LUnit)))) (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (ELit LUnit)))) (EVar "goals")))
(DTypeSig true "handOffPartialVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit"))))))
(DFunDef false "handOffPartialVars" ((PVar "_mctx") PWild (POr (PList) (PList PWild)) PWild) (ELit LUnit))
(DFunDef false "handOffPartialVars" ((PVar "mctx") (PVar "owner") (PVar "members") (PVar "goals")) (EBlock (DoLet false false (PVar "handed") (EApp (EApp (EApp (EApp (EVar "uncarriedVars") (EVar "mctx")) (EVar "owner")) (EVar "members")) (EVar "goals"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "IdMap.isEmpty") (EVar "handed"))) (EApp (EApp (EVar "each") (ELam ((PVar "o")) (EApp (EApp (EVar "each") (ELam ((PVar "cell")) (EIf (EApp (EApp (EVar "IdMap.has") (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "handed")) (EApp (EApp (EApp (EVar "lowerOwnedRoot") (EVar "mctx")) (EVar "owner")) (EApp (EVar "TVar") (EVar "cell"))) (ELit LUnit)))) (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))))) (EVar "goals")) (ELit LUnit)))))
(DTypeSig true "uncarriedVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "uncarriedVars" ((PVar "_mctx") PWild (POr (PList) (PList PWild)) PWild) (EVar "IdMap.empty"))
(DFunDef false "uncarriedVars" ((PVar "mctx") (PVar "owner") (PVar "members") (PVar "goals")) (EBlock (DoLet false true (PVar "ownIds") (ELam ((PVar "t")) (EBinOp "|>" (EBinOp "|>" (EApp (EVar "monoUnboundVarLevels") (EVar "t")) (EApp (EVar "filterList") (ELam ((PVar "v")) (EBinOp ">=" (EApp (EVar "snd") (EVar "v")) (EVar "owner"))))) (EApp (EVar "map") (EVar "fst"))))) (DoLet false false (PVar "holders") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "m") (PVar "t"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "fileHolder") (EVar "m"))) (EVar "acc")) (EApp (EVar "dedupI") (EApp (EVar "ownIds") (EVar "t")))))) (EVar "IdMap.empty")) (EApp (EVar "indexed") (EVar "members")))) (DoLet false false (PVar "size") (EApp (EVar "listLen") (EVar "members"))) (DoLet false false (PVar "partials") (EApp (EApp (EVar "IdMap.filterWithKey") (ELam (PWild (PVar "ms")) (EBinOp "<" (EApp (EVar "listLen") (EVar "ms")) (EVar "size")))) (EVar "holders"))) (DoLet false true (PVar "filePartials") (ELam ((PVar "joins")) (ELam ((PVar "o")) (EBlock (DoLet false false (PVar "ids") (EApp (EVar "dedupI") (EApp (EApp (EVar "flatMap") (EVar "ownIds")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "partials")))) (EVar "ids")) (arm (PList) () (EVar "joins")) (arm (PVar "partial") () (EBlock (DoLet false false (PVar "joined") (ERecordCreate "PartialJoin" ((fa "pjIds" (EVar "partial")) (fa "pjShared" (EBinOp "<" (EApp (EVar "listLen") (EVar "partial")) (EApp (EVar "listLen") (EVar "ids")))) (fa "pjUntyped" (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "holders"))))) (EVar "ids")))))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "i")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "i")) (EBinOp "::" (EVar "joined") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EVar "m"))))) (EVar "m")))) (EVar "joins")) (EVar "partial"))))))))))) (DoExpr (EApp (EApp (EApp (EVar "handedOffVars") (EVar "holders")) (EVar "size")) (EApp (EApp (EApp (EVar "fold") (EVar "filePartials")) (EVar "IdMap.empty")) (EVar "goals"))))))
(DTypeSig false "fileHolder" (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "fileHolder" ((PVar "m") (PVar "holders") (PVar "i")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "i")) (EBinOp "::" (EVar "m") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EVar "holders"))))) (EVar "holders")))
(DData Private "PartialJoin" () ((variant "PartialJoin" (ConNamed (field "pjIds" (TyApp (TyCon "List") (TyCon "Int"))) (field "pjShared" (TyCon "Bool")) (field "pjUntyped" (TyCon "Bool"))))) ())
(DTypeSig false "handedOffVars" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "PartialJoin"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))
(DFunDef false "handedOffVars" ((PVar "holders") (PVar "size") (PVar "joins")) (EBlock (DoLet false true (PVar "step") (ELam ((PTuple (PVar "seen") (PVar "handed"))) (ELam ((PVar "i")) (EIf (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "seen")) (ETuple (EVar "seen") (EVar "handed")) (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EApp (EVar "joinedVars") (ELam ((PVar "j")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "pjIds"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "j")) (EVar "joins")))))) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "i")) (ELit LUnit)) (EVar "IdMap.empty"))) (EListLit (EVar "i")))) (DoLet false false (PVar "found") (EApp (EApp (EVar "flatMap") (ELam ((PVar "j")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "j")) (EVar "joins"))))) (EVar "ids"))) (DoLet false false (PVar "reached") (EApp (EApp (EVar "idSetOf") (EApp (EApp (EVar "flatMap") (ELam ((PVar "j")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "j")) (EVar "holders"))))) (EVar "ids"))) (EVar "IdMap.empty"))) (DoLet false false (PVar "carried") (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "pjUntyped"))) (EVar "found"))) (EBinOp "||" (EApp (EApp (EVar "anyList") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "pjShared"))) (EVar "found")) (EBinOp "==" (EApp (EVar "IdMap.size") (EVar "reached")) (EVar "size"))))) (DoExpr (ETuple (EApp (EApp (EVar "idSetOf") (EVar "ids")) (EVar "seen")) (EIf (EVar "carried") (EVar "handed") (EApp (EApp (EVar "idSetOf") (EVar "ids")) (EVar "handed")))))))))) (DoExpr (EApp (EVar "snd") (EApp (EApp (EApp (EVar "fold") (EVar "step")) (ETuple (EVar "IdMap.empty") (EVar "IdMap.empty"))) (EApp (EVar "IdMap.keys") (EVar "joins")))))))
(DTypeSig true "joinedVars" (TyFun (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "joinedVars" (PWild PWild (PList)) (EListLit))
(DFunDef false "joinedVars" ((PVar "joinedTo") (PVar "seen") (PCons (PVar "i") (PVar "rest"))) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "filterList") (ELam ((PVar "j")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "j")) (EVar "seen"))))) (EApp (EVar "dedupI") (EApp (EVar "joinedTo") (EVar "i"))))) (DoExpr (EBinOp "::" (EVar "i") (EApp (EApp (EApp (EVar "joinedVars") (EVar "joinedTo")) (EApp (EApp (EVar "idSetOf") (EVar "next")) (EVar "seen"))) (EBinOp "++" (EVar "next") (EVar "rest")))))))
(DTypeSig false "defaultAmbiguousNumWith" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "ArmedGuard") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Mono") (TyCon "Unit"))))))))
(DFunDef false "defaultAmbiguousNumWith" ((PVar "dyn") (PVar "ownerPolicy") (PVar "guard") (PVar "goals") (PVar "candidates") (PVar "t")) (EBlock (DoLet false false (PVar "inT") (EApp (EVar "monoUnboundIds") (EVar "t"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "inT")) (EBlock (DoLet false false (PVar "argIds") (EApp (EVar "monoArgUnboundIds") (EVar "t"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "groundNumVarsWith") (EVar "dyn")) (EVar "ownerPolicy")) (EVar "guard")) (EVar "goals")) (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EBinOp "&&" (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "inT")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "argIds")))))) (EVar "candidates"))))) (ELit LUnit)))))
(DTypeSig false "defaultGroupNumWith" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "ArmedGuard") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))))))
(DFunDef false "defaultGroupNumWith" ((PVar "dyn") (PVar "ownerPolicy") (PVar "guard") (PVar "protectedIds") (PVar "obls") (PVar "monos")) (EBlock (DoLet false false (PVar "argIds") (EApp (EVar "groupArgUnboundIds") (EVar "monos"))) (DoLet false false (PVar "candidates") (EApp (EApp (EVar "unprotectedNumCandidates") (EVar "protectedIds")) (EVar "obls"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "groundNumVarsWith") (EVar "dyn")) (EVar "ownerPolicy")) (EVar "guard")) (EApp (EVar "numGoalsByVar") (EVar "obls"))) (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "argIds"))))) (EVar "candidates"))))))
(DTypeSig false "unprotectedNumCandidates" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "unprotectedNumCandidates" ((PVar "protectedIds") (PVar "obls")) (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "id"))) (EVar "protectedIds"))))) (EApp (EVar "dedupI") (EApp (EVar "numConstrainedIds") (EVar "obls")))))
(DTypeSig true "tiedSurvivors" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "NumGuard") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "tiedSurvivors" ((PVar "gctx") (PVar "members") (PVar "guard") (PVar "base")) (EBlock (DoLet false false (PVar "enclosing") (EApp (EApp (EVar "enclosingVarIds") (EFieldAccess (EVar "guard") "ngOuterBelow")) (EApp (EApp (EVar "flatMap") (EApp (EVar "uOblArgs") (EVar "gctx"))) (EFieldAccess (EVar "guard") "ngGoals")))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "intToString")) (EApp (EApp (EApp (EApp (EVar "connectedTiedIds") (EVar "gctx")) (EVar "enclosing")) (EVar "members")) (EFieldAccess (EVar "guard") "ngGoals")))) (EVar "base")))))
(DTypeSig true "settleLocalBoundary" (TyFun (TyCon "DynCtx") (TyFun (TyFun (TyCon "Int") (TyCon "NumBoundaryDisposition")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Unit") (TyCon "Unit"))))))))
(DFunDef false "settleLocalBoundary" ((PVar "dyn") (PVar "disposition") (PVar "members") (PVar "oblN0") (PVar "callN0")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "dyn") "dcModule")) (DoLet false false (PVar "owner") (EBinOp "+" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "wRest") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "oblN0")) (EApp (EVar "goalRestsOn") (EVar "mctx")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "wRest") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EVar "callN0")) (EApp (EVar "goalRestsOn") (EVar "mctx")))) (DoLet false false (PVar "addedObls") (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "oblN0"))) (DoLet false false (PVar "goals") (EBinOp "++" (EVar "addedObls") (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EVar "callN0")))) (DoLet false false (PVar "guard") (ERecordCreate "NumGuard" ((fa "ngGoals" (EVar "goals")) (fa "ngRigidIds" (EVar "omEmpty")) (fa "ngOuterBelow" (EApp (EVar "Some") (EVar "owner")))))) (DoLet false false (PVar "open") (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EApp (EVar "not") (EApp (EVar "monoVectorClosed") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))))) (EVar "goals"))) (DoLet false true (PVar "settle") (ELam (PWild) (EApp (EApp (EApp (EVar "settleLocalGoals") (EVar "dyn")) (EApp (EApp (EApp (EApp (EApp (EVar "chosenByLocalUses") (EVar "mctx")) (EApp (EVar "disposition") (EVar "owner"))) (EVar "members")) (EVar "guard")) (EVar "addedObls"))) (EVar "open")))) (DoExpr (EApp (EVar "settle") (ELit LUnit))) (DoLet false false PWild (EApp (EApp (EVar "finalizeNumBoundary") (EVar "dyn")) (ERecordCreate "NumBoundary" ((fa "nbDisposition" (EApp (EVar "disposition") (EVar "owner"))) (fa "nbMembers" (EVar "members")) (fa "nbSurvivingIds" (EApp (EApp (EApp (EApp (EVar "tiedSurvivors") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "members")) (EVar "guard")) (EVar "omEmpty"))) (fa "nbDefaultObls" (EVar "addedObls")) (fa "nbAmbiguityObls" (EVar "addedObls")) (fa "nbGuard" (EVar "guard")))))) (DoExpr (EApp (EVar "settle") (ELit LUnit))) (DoExpr (EVar "settle"))))
(DTypeSig false "goalRestsOn" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "UObligation") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Tyvar")))))))
(DFunDef false "goalRestsOn" ((PVar "mctx") (PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))) (DoLet false false (PVar "read") (EBinOp "++" (EApp (EVar "numObligIds") (EVar "o")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EApp (EVar "oblDispatchMonos") (EVar "o"))))) (DoExpr (EMatch (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args")) (arm (PList) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "args")) (EApp (EVar "monoVectorClosed") (EVar "args"))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "hasOpenRow")) (EVar "args")))) (EApp (EVar "isEmptyL") (EVar "read"))))) (EApp (EVar "Some") (EListLit))) (arm (PCons (PVar "cell") (PVar "more")) () (EBlock (DoLet false false (PVar "id") (EApp (EVar "tyvarId") (EVar "cell"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "allList") (ELam ((PVar "c")) (EBinOp "==" (EApp (EVar "tyvarId") (EVar "c")) (EVar "id")))) (EVar "more")) (EApp (EApp (EVar "allList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "id")))) (EVar "read"))) (EApp (EApp (EVar "isDeeperThanOwner") (EVar "mctx")) (EVar "cell"))) (EApp (EApp (EVar "posedByLocalUses") (EFieldAccess (EVar "mctx") "mcGraph")) (EListLit (EVar "id")))) (EApp (EVar "Some") (EListLit (EVar "cell"))) (EVar "None"))))) (arm PWild () (EVar "None"))))))
(DTypeSig false "chosenByLocalUses" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "NumBoundaryDisposition") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "NumGuard") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))))
(DFunDef false "chosenByLocalUses" ((PVar "mctx") (PVar "disposition") (PVar "members") (PVar "guard") (PVar "obls")) (EBlock (DoLet false false (PVar "typed") (EApp (EVar "dedupI") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "members")))) (DoLet false false (PVar "defaulted") (EMatch (EVar "disposition") (arm (PCon "NumBoundaryOwnedMember" PWild) ((GBool (EApp (EVar "isNonEmptyL") (EVar "typed")))) (EBlock (DoLet false false (PVar "argIds") (EApp (EVar "groupArgUnboundIds") (EVar "members"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "argIds"))))) (EApp (EApp (EVar "unprotectedNumCandidates") (EApp (EApp (EApp (EApp (EVar "tiedSurvivors") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "members")) (EVar "guard")) (EVar "omEmpty"))) (EVar "obls")))))) (arm PWild () (EListLit)))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "intToString")) (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "defaulted"))))) (EVar "typed")))) (EVar "omEmpty")))))
(DTypeSig false "connectedTiedIds" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "connectedTiedIds" ((PVar "gctx") (PVar "enclosing") (PVar "members") (PVar "obls")) (EMatch (EBinOp "++" (EVar "enclosing") (EApp (EVar "groupArgUnboundIds") (EVar "members"))) (arm (PList) () (EListLit)) (arm (PVar "seedList") () (EBlock (DoLet false false (PVar "seeds") (EApp (EApp (EVar "idSetOf") (EVar "seedList")) (EVar "Map.empty"))) (DoLet false false (PVar "reached") (EApp (EApp (EApp (EVar "connectedIds") (EVar "gctx")) (EVar "seeds")) (EVar "obls"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EBinOp "&&" (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "reached")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "seeds")))))) (EApp (EVar "dedupI") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "members")))))))))
(DTypeSig false "connectedIds" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))
(DFunDef false "connectedIds" ((PVar "gctx") (PVar "seeds") (PVar "obls")) (EApp (EApp (EVar "connectClosure") (EVar "seeds")) (EApp (EApp (EVar "filterList") (ELam ((PVar "ids")) (EBinOp ">" (EApp (EVar "listLen") (EVar "ids")) (ELit (LInt 1))))) (EApp (EApp (EVar "map") (ELam ((PVar "o")) (EApp (EVar "dedupI") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o")))))) (EVar "obls")))))
(DTypeSig false "connectClosure" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "connectClosure" ((PVar "reached") (PVar "vectors")) (EMatch (EApp (EApp (EApp (EApp (EVar "absorbMeeting") (EVar "reached")) (EVar "vectors")) (EListLit)) (EVar "False")) (arm (PTuple (PVar "grown") (PVar "rest") (PCon "True")) () (EApp (EApp (EVar "connectClosure") (EVar "grown")) (EVar "rest"))) (arm (PTuple (PVar "grown") PWild (PCon "False")) () (EVar "grown"))))
(DTypeSig false "absorbMeeting" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Bool") (TyTuple (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "Bool")))))))
(DFunDef false "absorbMeeting" ((PVar "reached") (PList) (PVar "rest") (PVar "grew")) (ETuple (EVar "reached") (EVar "rest") (EVar "grew")))
(DFunDef false "absorbMeeting" ((PVar "reached") (PCons (PVar "v") (PVar "vs")) (PVar "rest") (PVar "grew")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "reached")))) (EVar "v")) (EApp (EApp (EApp (EApp (EVar "absorbMeeting") (EApp (EApp (EVar "idSetOf") (EVar "v")) (EVar "reached"))) (EVar "vs")) (EVar "rest")) (EVar "True")) (EApp (EApp (EApp (EApp (EVar "absorbMeeting") (EVar "reached")) (EVar "vs")) (EBinOp "::" (EVar "v") (EVar "rest"))) (EVar "grew"))))
(DTypeSig true "idSetOf" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "idSetOf" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "idSetOf" ((PCons (PVar "i") (PVar "more")) (PVar "acc")) (EApp (EApp (EVar "idSetOf") (EVar "more")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "i")) (ELit LUnit)) (EVar "acc"))))
(DTypeSig false "defaultBodyLocalNumWith" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "ArmedGuard") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))))
(DFunDef false "defaultBodyLocalNumWith" ((PVar "dyn") (PVar "ownerPolicy") (PVar "guard") (PVar "protectedIds") (PVar "obls")) (EBlock (DoLet false false (PVar "candidates") (EApp (EApp (EVar "unprotectedNumCandidates") (EVar "protectedIds")) (EVar "obls"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "groundNumVarsWith") (EVar "dyn")) (EVar "ownerPolicy")) (EVar "guard")) (EApp (EVar "numGoalsByVar") (EVar "obls"))) (EVar "candidates")))))
(DTypeSig false "defaultEachMemberWith" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "ArmedGuard") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))))))
(DFunDef false "defaultEachMemberWith" ((PVar "dyn") (PVar "ownerPolicy") (PVar "guard") (PVar "protectedIds") (PVar "obls") (PVar "members")) (EBlock (DoLet false false (PVar "candidates") (EApp (EApp (EVar "unprotectedNumCandidates") (EVar "protectedIds")) (EVar "obls"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "candidates")) (EBlock (DoLet false false (PVar "goals") (EApp (EVar "numGoalsByVar") (EVar "obls"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EApp (EApp (EApp (EVar "defaultAmbiguousNumWith") (EVar "dyn")) (EVar "ownerPolicy")) (EVar "guard")) (EVar "goals")) (EVar "candidates"))) (EVar "members")))) (ELit LUnit)))))
(DTypeSig false "registerAmbiguousConstraintsOwnedBy" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))))
(DFunDef false "registerAmbiguousConstraintsOwnedBy" ((PVar "mctx") (PVar "owner") (PVar "outerBelow") (PVar "obls") (PVar "monos")) (EBlock (DoLet false false (PVar "dispatchMonos") (EApp (EApp (EVar "flatMap") (EVar "oblDispatchMonos")) (EVar "obls"))) (DoLet false false (PVar "anchoredIds") (EApp (EApp (EVar "flatMap") (EVar "concreteHeadVarIds")) (EVar "dispatchMonos"))) (DoLet false false (PVar "enclosingIds") (EApp (EApp (EVar "enclosingVarIds") (EVar "outerBelow")) (EVar "dispatchMonos"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "registerAmbiguousGo") (EVar "mctx")) (EVar "obls")) (EVar "owner")) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "monos")) (EVar "enclosingIds"))) (EVar "anchoredIds")))))
(DTypeSig false "oblDispatchMonos" (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyCon "Mono"))))
(DFunDef false "oblDispatchMonos" ((PVar "o")) (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpProjected") () (EListLit)) (arm (PCon "OpMethodOcc" (PVar "typarams") (PVar "mty") (PVar "occ") PWild) () (EApp (EApp (EApp (EApp (EVar "oblDispatchMonosGo") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName")) (EVar "typarams")) (EVar "mty")) (EVar "occ"))) (arm (PCon "OpExactReturn" (PVar "request")) () (EApp (EApp (EApp (EApp (EVar "oblDispatchMonosGo") (EFieldAccess (EFieldAccess (EVar "request") "mrrIface") "irName")) (EFieldAccess (EVar "request") "mrrTyparams")) (EFieldAccess (EVar "request") "mrrType")) (EFieldAccess (EVar "request") "mrrOccurrence"))) (arm (PCon "OpNumLit" PWild) () (EListLit))))
(DTypeSig false "oblDispatchMonosGo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "oblDispatchMonosGo" ((PVar "iface") (PVar "typarams") (PVar "mty") (PVar "occ")) (EIf (EBinOp "==" (EVar "iface") (ELit (LString "Num"))) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "dispatchMonosOf") (EApp (EVar "dispatchTyparams") (EVar "typarams"))) (EVar "mty")) (EVar "occ")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "registerAmbiguousGo" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "registerAmbiguousGo" ((PVar "mctx") (PVar "xs0") (PVar "groupLevel") (PVar "memberIds") (PVar "anchoredIds")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "o") (PVar "rest"))) (EBlock (DoExpr (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpMethodOcc" (PVar "typarams") (PVar "mty") (PVar "occ") PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerOneAmbiguous") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "typarams")) (EVar "mty")) (EVar "occ")) (EFieldAccess (EVar "o") "loc")) (EFieldAccess (EVar "o") "uoScope")) (EVar "groupLevel")) (EVar "memberIds")) (EVar "anchoredIds"))) (arm (PCon "OpExactReturn" (PVar "request")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerOneAmbiguous") (EVar "mctx")) (EFieldAccess (EVar "request") "mrrIface")) (EFieldAccess (EVar "request") "mrrTyparams")) (EFieldAccess (EVar "request") "mrrType")) (EFieldAccess (EVar "request") "mrrOccurrence")) (EFieldAccess (EVar "request") "mrrLoc")) (EFieldAccess (EVar "request") "mrrScope")) (EVar "groupLevel")) (EVar "memberIds")) (EVar "anchoredIds"))) (arm (PCon "OpProjected") () (ELit LUnit)) (arm (PCon "OpNumLit" PWild) () (ELit LUnit)))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "registerOneAmbiguous" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit"))))))))))))
(DFunDef false "registerOneAmbiguous" ((PVar "mctx") (PVar "iface") (PVar "typarams") (PVar "mty") (PVar "occ") (PVar "loc") (PVar "scope") (PVar "groupLevel") (PVar "memberIds") (PVar "anchoredIds")) (EIf (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "Num"))) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerDispatchMonos") (EVar "mctx")) (EVar "iface")) (EApp (EApp (EApp (EVar "dispatchMonosOf") (EApp (EVar "dispatchTyparams") (EVar "typarams"))) (EVar "mty")) (EVar "occ"))) (EVar "loc")) (EVar "scope")) (EVar "groupLevel")) (EVar "memberIds")) (EVar "anchoredIds")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "registerDispatchMonos" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit"))))))))))
(DFunDef false "registerDispatchMonos" ((PVar "mctx") (PVar "iface") (PVar "xs0") (PVar "loc") (PVar "scope") (PVar "lvl") (PVar "members") (PVar "anchors")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "dm") (PVar "rest"))) (EBlock (DoLet false false (PVar "ambig") (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EBinOp "&&" (EBinOp "&&" (EBinOp "<=" (EApp (EVar "snd") (EVar "p")) (EVar "lvl")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EApp (EVar "fst") (EVar "p"))) (EVar "members")))) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EApp (EVar "fst") (EVar "p"))) (EVar "anchors")))))) (EApp (EVar "monoUnboundVarLevels") (EVar "dm")))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "ambig")) (ELit LUnit) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordOblAt") (EVar "mctx")) (ERecordCreate "Predicate" ((fa "iface" (EVar "iface")) (fa "args" (EListLit (EVar "dm")))))) (ELit (LInt 0))) (EVar "PCallSlot")) (EVar "loc")) (EVar "scope")))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "numDefaultOwnerAllows" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "numDefaultOwnerAllows" ((PCon "None") PWild) (EVar "True"))
(DFunDef false "numDefaultOwnerAllows" ((PCon "Some" (PVar "level")) (PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TVar" (PVar "r")) () (EMatch (EFieldAccess (EVar "r") "value") (arm (PCon "Unbound" PWild (PVar "owner")) () (EBinOp "==" (EVar "owner") (EVar "level"))) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "groundNumVarsWith" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "ArmedGuard") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "groundNumVarsWith" ((PVar "dyn") (PVar "ownerPolicy") (PVar "guard") (PVar "goals") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "id") (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "id"))) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph") "graphRun") "localAbs") "lasQuantified") "value")) (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PCons (PVar "id") (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "goals")) (arm (PCon "Some" (PTuple (PVar "m") (PVar "loc"))) () (EIf (EBinOp "&&" (EApp (EApp (EVar "isUnboundVar") (EVar "id")) (EVar "m")) (EApp (EApp (EVar "numDefaultOwnerAllows") (EVar "ownerPolicy")) (EVar "m"))) (EApp (EApp (EApp (EApp (EVar "groundOrWithhold") (EApp (EApp (EVar "dynAtIfSome") (EVar "loc")) (EVar "dyn"))) (EVar "guard")) (EVar "id")) (EVar "m")) (ELit LUnit))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "groundOrWithhold" (TyFun (TyCon "DynCtx") (TyFun (TyCon "ArmedGuard") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "groundOrWithhold" ((PVar "dyn") (PVar "guard") (PVar "id") (PVar "m")) (EIf (EApp (EApp (EApp (EVar "defaultKeepsGoalsSatisfiable") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "guard")) (EVar "id")) (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "m")) (EApp (EVar "tconBuiltin") (ELit (LString "Int")))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "guard") "agWithheld")) (EBinOp "::" (EVar "m") (EUnOp "!" (EFieldAccess (EVar "guard") "agWithheld"))))))
(DTypeSig true "liveNumVarGo" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "Option") (TyCon "Mono")))))
(DFunDef false "liveNumVarGo" ((PVar "id") (PVar "obls")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "liveNumGoalOn") (EVar "id")) (EVar "obls"))))
(DTypeSig false "liveNumGoalOn" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "Option") (TyTuple (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "liveNumGoalOn" ((PVar "id")) (EApp (EVar "findMap") (ELam ((PVar "o")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "numOccurrence") (EVar "o"))) (ELam ((PVar "occ")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "findTvarInMono") (EVar "occ")) (EVar "id"))) (ELam ((PVar "m")) (EApp (EVar "Some") (ETuple (EVar "m") (EFieldAccess (EVar "o") "loc"))))))))))
(DTypeSig false "numGoalsByVar" (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "numGoalsByVar" ((PVar "obls")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "o")) (EMatch (EApp (EVar "numOccurrence") (EVar "o")) (arm (PCon "None") () (EVar "acc")) (arm (PCon "Some" (PVar "occ")) () (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "cell")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "tyvarId") (EVar "cell"))) (ETuple (EApp (EVar "TVar") (EVar "cell")) (EFieldAccess (EVar "o") "loc"))) (EVar "m")))) (EVar "acc")) (EApp (EVar "monoVarCells") (EVar "occ"))))))) (EVar "Map.empty")) (EApp (EVar "reverse") (EVar "obls"))))
(DTypeSig false "isUnboundVar" (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "isUnboundVar" ((PVar "id") (PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TVar" (PVar "cell")) () (EBinOp "==" (EApp (EVar "tyvarId") (EVar "cell")) (EVar "id"))) (arm PWild () (EVar "False"))))
(DTypeSig false "numOccurrence" (TyFun (TyCon "UObligation") (TyApp (TyCon "Option") (TyCon "Mono"))))
(DFunDef false "numOccurrence" ((PVar "o")) (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpMethodOcc" PWild PWild (PVar "occ") PWild) ((GBool (EBinOp "==" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName") (ELit (LString "Num"))))) (EApp (EVar "Some") (EVar "occ"))) (arm (PCon "OpExactReturn" (PVar "request")) ((GBool (EBinOp "==" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName") (ELit (LString "Num"))))) (EApp (EVar "Some") (EFieldAccess (EVar "request") "mrrOccurrence"))) (arm (POr (PCon "OpMethodOcc" PWild PWild PWild PWild) (PCon "OpExactReturn" PWild) (PCon "OpProjected")) () (EVar "None")) (arm (PCon "OpNumLit" (PVar "occ")) () (EApp (EVar "Some") (EVar "occ")))))
(DTypeSig false "bucketRecvMatch" (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "bucketRecvMatch" ((PList) PWild) (EVar "False"))
(DFunDef false "bucketRecvMatch" ((PCons (PCon "ImplRow" PWild PWild PWild (PVar "tys") PWild PWild PWild) (PVar "rest")) (PVar "dm")) (EMatch (EVar "tys") (arm (PCons (PVar "recv") PWild) () (EMatch (EApp (EApp (EVar "matchTyMono") (EVar "recv")) (EVar "dm")) (arm (PCon "Some" PWild) () (EVar "True")) (arm (PCon "None") () (EApp (EApp (EVar "bucketRecvMatch") (EVar "rest")) (EVar "dm"))))) (arm (PList) () (EApp (EApp (EVar "bucketRecvMatch") (EVar "rest")) (EVar "dm")))))
(DTypeSig true "checkCallObligationsU" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "ImplUniverse") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit"))))))
(DFunDef false "checkCallObligationsU" ((PVar "mctx") (PVar "deferNonGround") (PVar "univ") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "o") (PVar "rest"))) (EBlock (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (DoLet false false (PVar "occs") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))) (DoLet false false (PVar "loc") (EFieldAccess (EVar "o") "loc")) (DoExpr (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpExactReturn" (PVar "request")) () (EBlock (DoExpr (EIf (EApp (EApp (EVar "methodReturnAmbiguousWithoutGiven") (EVar "mctx")) (EVar "request")) (EApp (EApp (EApp (EApp (EVar "pushAmbiguityAt") (EVar "mctx")) (EVar "False")) (EVar "loc")) (EApp (EVar "ambiguousImplMsg") (EFieldAccess (EFieldAccess (EVar "request") "mrrIface") "irName"))) (EMatch (EApp (EApp (EVar "methodReturnWanted") (EVar "mctx")) (EVar "request")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EVar "consumeExactReturnOutcome") (EVar "mctx")) (EVar "univ")) (EVar "request")) (EApp (EApp (EVar "solveExactReturnOnce") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "request")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkOneCallObligation") (EVar "mctx")) (EVar "deferNonGround")) (EVar "univ")) (EVar "iface")) (EVar "occs")) (EVar "loc")) (EFieldAccess (EVar "o") "uoScope")))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "noteMethodReturnTrace") (EVar "mctx")) (EVar "MRTChecked")) (EVar "request")) (EVar "None")) (EListLit))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkOneCallObligation") (EVar "mctx")) (EVar "deferNonGround")) (EVar "univ")) (EVar "iface")) (EVar "occs")) (EVar "loc")) (EFieldAccess (EVar "o") "uoScope"))))) (DoExpr (EApp (EApp (EApp (EVar "noteNumericObligationChecked") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")) (EVar "occs"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "consumeExactReturnOutcome" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "MethodReturnRequest") (TyFun (TyCon "MethodReturnResolution") (TyCon "Unit"))))))
(DFunDef false "consumeExactReturnOutcome" ((PVar "mctx") (PVar "univ") (PVar "request") (PVar "resolution")) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "methodReturnResolutionValid") (EVar "mctx")) (EVar "request")) (EVar "resolution"))) (EApp (EVar "panic") (ELit (LString "ordinary return solver outcome failed validation"))) (EMatch (EFieldAccess (EVar "resolution") "mrrOutcome") (arm (PCon "Solved" (POr (PCon "GivenEvidence" PWild) (PCon "SuperclassEvidence" PWild PWild))) () (EApp (EApp (EApp (EApp (EApp (EVar "reportGivenAnswer") (EApp (EVar "siteFor") (EVar "mctx"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "resolution") "mrrWanted") "predicate") "predicateInterface")) (EApp (EApp (EVar "map") (EVar "normalize")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "resolution") "mrrWanted") "predicate") "predicateArguments"))) (EFieldAccess (EVar "request") "mrrLoc")) (EFieldAccess (EVar "request") "mrrScope"))) (arm (PCon "Solved" (PCon "InstanceEvidence" PWild PWild (PVar "prerequisites") PWild)) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "reportSelectedHeadRows") (EApp (EVar "siteFor") (EVar "mctx"))) (EFieldAccess (EVar "request") "mrrLoc")) (EFieldAccess (EFieldAccess (EVar "resolution") "mrrWanted") "predicate")) (EFieldAccess (EVar "resolution") "mrrSelectedRow"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkSelectedReqs") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "univ")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "resolution") "mrrWanted") "predicate") "predicateInterface")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "resolution") "mrrWanted") "predicate") "predicateArguments")) (EFieldAccess (EVar "request") "mrrLoc")) (EFieldAccess (EVar "request") "mrrScope")) (EApp (EApp (EVar "map") (EVar "prerequisiteObligation")) (EVar "prerequisites")))))) (arm (PCon "Deferred" PWild PWild) () (ELit LUnit)) (arm (PCon "Insoluble" (PVar "wanted") (PCon "MissingInstance")) () (EBlock (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "wanted") "predicate") "predicateInterface")) (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "normalize")) (EFieldAccess (EFieldAccess (EVar "wanted") "predicate") "predicateArguments"))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EVar "goalIsAmbiguous") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "request") "mrrScope")) (EApp (EApp (EApp (EApp (EApp (EVar "reportRefusedGoal") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "request") "mrrLoc")) (EFieldAccess (EVar "request") "mrrScope")) (EApp (EApp (EApp (EApp (EVar "pushNoImplError") (EVar "mctx")) (EVar "iface")) (EFieldAccess (EVar "request") "mrrLoc")) (EVar "args")))))) (arm (PCon "Insoluble" PWild (PCon "AmbiguousInstances" PWild)) () (EApp (EVar "panic") (ELit (LString "ordinary return solver produced an unrendered ambiguity")))) (arm (PCon "Insoluble" PWild (PCon "ResolutionCycle" PWild)) () (EApp (EVar "panic") (ELit (LString "ordinary return solver produced an unrendered cycle")))))))
(DTypeSig false "reportSelectedHeadRows" (TyFun (TyCon "SiteCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ClassPredicate") (TyFun (TyApp (TyCon "Option") (TyCon "ImplRow")) (TyCon "Unit"))))))
(DFunDef false "reportSelectedHeadRows" ((PVar "_sx") PWild PWild (PCon "None")) (ELit LUnit))
(DFunDef false "reportSelectedHeadRows" ((PVar "sx") (PVar "loc") (PVar "wanted") (PCon "Some" (PVar "row"))) (EApp (EApp (EApp (EApp (EApp (EVar "holdRowHead") (EVar "sx")) (EVar "loc")) (EFieldAccess (EVar "wanted") "predicateInterface")) (EApp (EApp (EVar "map") (EVar "normalize")) (EFieldAccess (EVar "wanted") "predicateArguments"))) (EVar "row")))
(DTypeSig false "holdRowHead" (TyFun (TyCon "SiteCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyCon "Unit")))))))
(DFunDef false "holdRowHead" ((PVar "sx") (PVar "loc") (PVar "iface") (PVar "args") (PVar "row")) (EMatch (EApp (EApp (EApp (EVar "headScopeAt") (EFieldAccess (EVar "sx") "sxModule")) (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "args")) (arm (PCon "HeadRowsDiffer") () (EApp (EApp (EApp (EApp (EVar "reportHeadRowsDiffer") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (EVar "iface")) (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "args"))) (arm (PCon "HeadHolds" (PVar "subst")) () (EApp (EApp (EApp (EApp (EApp (EVar "reportHeadQualifiers") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (EVar "iface")) (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "subst")) (EVar "args"))) (arm (PCon "HeadShapeDiffers") () (ELit LUnit))))
(DTypeSig false "reportGivenAnswer" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))
(DFunDef false "reportGivenAnswer" ((PVar "sx") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EMatch (EApp (EApp (EApp (EApp (EVar "givenVectorAt") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "iface")) (EVar "args")) (EVar "scope")) (arm (PCon "Some" (PVar "given")) () (EApp (EApp (EApp (EApp (EVar "reportGivenQualifiers") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (EVar "iface")) (EVar "given")) (EVar "args"))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig true "settleScopeQualifiers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "settleScopeQualifiers" ((PVar "mctx") (PVar "implMark") (PVar "oblMark")) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "settleObligationQualifiers") (EVar "mctx"))) (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "implMark")))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "settleObligationQualifiers") (EVar "mctx"))) (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EVar "oblMark"))))))
(DTypeSig false "settleObligationQualifiers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "UObligation") (TyCon "Unit"))))
(DFunDef false "settleObligationQualifiers" ((PVar "mctx") (PVar "o")) (EApp (EApp (EApp (EApp (EVar "settleGoalQualifiers") (ERecordUpdate (EApp (EVar "siteFor") (EVar "mctx")) ((fa "sxSite" (EFieldAccess (EVar "o") "loc"))))) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))))
(DTypeSig false "checkSelectedReqs" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyCon "Unit")))))))))
(DFunDef false "checkSelectedReqs" ((PVar "sx") (PVar "univ") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope") (PVar "reqs")) (EBlock (DoLet false false (PVar "start") (EApp (EVar "reqWalkStart") (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EFieldAccess (EVar "sx") "sxModule")) (EVar "loc")) (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "start")) (EVar "iface")) (EVar "args"))) (arm (PCon "Some" (PVar "entered")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkReqObligations") (EVar "sx")) (EVar "univ")) (EVar "entered")) (EVar "loc")) (EVar "scope")) (EVar "reqs"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkSuperGoalReqs") (EVar "sx")) (EVar "univ")) (EVar "start")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope"))))) (arm (PCon "None") () (ELit LUnit))))))
(DTypeSig false "prerequisiteObligation" (TyFun (TyCon "PrerequisiteEvidence") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "prerequisiteObligation" ((PVar "prerequisite")) (ETuple (EFieldAccess (EVar "prerequisite") "prerequisiteInterface") (EFieldAccess (EVar "prerequisite") "prerequisiteArguments")))
(DTypeSig false "noteNumericObligationChecked" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))
(DFunDef false "noteNumericObligationChecked" ((PVar "gctx") (PVar "o") (PVar "occs")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "numericPredicateTraceOn") (EVar "gctx")) (ELit LUnit))) (ELit LUnit) (EMatch (ETuple (EFieldAccess (EVar "o") "prov") (EFieldAccess (EVar "o") "oblProj")) (arm (PTuple PWild (PCon "OpNumLit" PWild)) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteNumericPredicateTrace") (EVar "gctx")) (EVar "NPTChecked")) (ERecordCreate "ClassPredicate" ((fa "predicateInterface" (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (fa "predicateArguments" (EFieldAccess (EFieldAccess (EVar "o") "pred") "args"))))) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EVar "o") "loc")) (EVar "None")) (EVar "None")) (EListLit))) (arm (PTuple (PCon "POperator") PWild) () (EBlock (DoLet false false (PVar "predicate") (ERecordCreate "ClassPredicate" ((fa "predicateInterface" (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (fa "predicateArguments" (EVar "occs"))))) (DoExpr (EIf (EApp (EApp (EVar "sameIfaceDecl") (EFieldAccess (EVar "predicate") "predicateInterface")) (EApp (EApp (EVar "builtinIfaceRef") (EVar "gctx")) (EVar "BNum"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteNumericPredicateTrace") (EVar "gctx")) (EVar "NPTChecked")) (EVar "predicate")) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EVar "o") "loc")) (EVar "None")) (EVar "None")) (EListLit)) (ELit LUnit))))) (arm PWild () (ELit LUnit)))))
(DTypeSig false "checkOneCallObligation" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))))
(DFunDef false "checkOneCallObligation" ((PVar "mctx") (PVar "deferNonGround") (PVar "univ") (PVar "iface") (PVar "occs") (PVar "loc") (PVar "scope")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "normalize")) (EVar "occs"))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "args")) (ELit LUnit) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "Num"))) (EApp (EApp (EVar "anyListM") (EVar "numUnimplementableHead")) (EVar "args"))) (EApp (EApp (EApp (EApp (EVar "pushNoImplError") (EVar "mctx")) (EVar "iface")) (EVar "loc")) (EVar "args")) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "Num"))) (EApp (EVar "not") (EApp (EApp (EVar "builtinClassPresent") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "BNum")))) (ELit LUnit) (EMatch (EApp (EApp (EApp (EApp (EVar "givenVectorAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args")) (EVar "scope")) (arm (PCon "Some" (PVar "given")) () (EApp (EApp (EApp (EApp (EVar "reportGivenQualifiers") (ERecordUpdate (EApp (EVar "siteFor") (EVar "mctx")) ((fa "sxSite" (EVar "loc"))))) (EVar "iface")) (EVar "given")) (EVar "args"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkUngivenCall") (EVar "mctx")) (EVar "deferNonGround")) (EVar "univ")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope"))))))))))
(DTypeSig false "checkUngivenCall" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))))
(DFunDef false "checkUngivenCall" ((PVar "mctx") (PVar "deferNonGround") (PVar "univ") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EIf (EApp (EVar "not") (EApp (EVar "allConcreteHeads") (EVar "args"))) (EBlock (DoExpr (EIf (EApp (EVar "not") (EVar "deferNonGround")) (EApp (EApp (EApp (EApp (EApp (EVar "checkUndeterminedObligations") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "holdReducedGoal") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "univ")) (EApp (EVar "reqWalkStart") (ELit LUnit))) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope")))) (EMatch (EApp (EApp (EApp (EVar "oblCallVerdict") (EVar "univ")) (EVar "iface")) (EVar "args")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PCon "True")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkNestedReqs") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "univ")) (EApp (EVar "reqWalkStart") (ELit LUnit))) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope"))) (arm (PCon "Some" (PCon "False")) () (EApp (EApp (EApp (EApp (EApp (EVar "checkOneCallObligationNoImpl") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope"))))))
(DTypeSig false "checkOneCallObligationNoImpl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))
(DFunDef false "checkOneCallObligationNoImpl" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EIf (EApp (EApp (EApp (EApp (EVar "goalDefersOpenWorld") (EVar "mctx")) (EVar "scope")) (EVar "iface")) (EVar "args")) (ELit LUnit) (EIf (EApp (EApp (EVar "any") (EApp (EVar "isPoisoned") (EVar "mctx"))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (ELit LUnit) (EIf (EApp (EApp (EApp (EApp (EVar "goalIsAmbiguous") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope")) (EApp (EApp (EApp (EApp (EApp (EVar "reportRefusedGoal") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope")) (EApp (EApp (EApp (EApp (EVar "reportNumOrNoImpl") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "loc"))))))
(DTypeSig false "oblCallVerdict" (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Bool"))))))
(DFunDef false "oblCallVerdict" ((PVar "univ") (PVar "iface") (PList (PVar "a0"))) (EBlock (DoLet false false (PVar "cb") (EApp (EApp (EApp (EVar "univConcreteBucket") (EVar "univ")) (EVar "iface")) (EApp (EVar "headTyconMono") (EVar "a0")))) (DoExpr (EIf (EApp (EApp (EVar "bucketAnyLonger") (EVar "cb")) (ELit (LInt 1))) (EVar "None") (EBlock (DoLet false false (PVar "hb") (EApp (EApp (EVar "univHeadless") (EVar "univ")) (EVar "iface"))) (DoExpr (EIf (EApp (EApp (EVar "bucketAnyLonger") (EVar "hb")) (ELit (LInt 1))) (EVar "None") (EApp (EVar "Some") (EBinOp "||" (EApp (EApp (EVar "bucketRecvMatch") (EVar "cb")) (EVar "a0")) (EApp (EApp (EVar "bucketRecvMatch") (EVar "hb")) (EVar "a0")))))))))))
(DFunDef false "oblCallVerdict" ((PVar "univ") (PVar "iface") (PVar "args")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "implMatchesU") (EVar "univ")) (EVar "iface")) (EVar "args"))))
(DTypeSig false "bucketAnyLonger" (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "bucketAnyLonger" ((PVar "rows") (PVar "n")) (EApp (EApp (EVar "anyList") (ELam ((PVar "row")) (EBinOp ">" (EApp (EVar "listLen") (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "n")))) (EVar "rows")))
(DTypeSig false "checkUndeterminedObligations" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))
(DFunDef false "checkUndeterminedObligations" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EBlock (DoLet false false (PVar "rigidIds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "undeterminedGoalExempt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope"))) (EApp (EVar "isEmptyL") (EApp (EApp (EVar "sigCellsOf") (EVar "rigidIds")) (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args"))))) (EApp (EApp (EApp (EApp (EApp (EVar "reportRefusedGoal") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope")) (ELit LUnit)))))
(DTypeSig false "reportRefusedGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))
(DFunDef false "reportRefusedGoal" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportUndeterminedGoal") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EListLit))) (EVar "iface")) (EVar "args")) (EVar "scope")) (EVar "loc")))
(DTypeSig false "goalIsAmbiguous" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyCon "Bool"))))))
(DFunDef false "goalIsAmbiguous" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "scope")) (EBlock (DoLet false false (PVar "rigidIds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (arm (PList) () (EVar "False")) (arm (PVar "unifying") () (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEmptyL") (EApp (EApp (EVar "sigCellsOf") (EVar "rigidIds")) (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args")))) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "goalJudgedElsewhere") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope")))) (EApp (EVar "reachesMany") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "verdictReach") (EVar "mctx")) (EVar "rigidIds")) (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EListLit))) (EVar "iface")) (EVar "args")) (EVar "scope")) (EVar "unifying")))))))))
(DTypeSig false "reachesMany" (TyFun (TyCon "GoalReach") (TyCon "Bool")))
(DFunDef false "reachesMany" ((PCon "ReachMany")) (EVar "True"))
(DFunDef false "reachesMany" (PWild) (EVar "False"))
(DTypeSig false "verdictCandidates" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalWindow") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))) (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))))))))
(DFunDef false "verdictCandidates" ((PVar "mctx") (PVar "window") (PVar "args") (PVar "unifying")) (EMatch (EApp (EApp (EApp (EApp (EVar "determinationCandidates") (EVar "mctx")) (EVar "window")) (EVar "args")) (EVar "unifying")) (arm (PList) () (EApp (EApp (EVar "filterList") (ELam ((PVar "cand")) (EApp (EApp (EVar "rowCountsFor") (EVar "args")) (EApp (EVar "fst") (EVar "cand"))))) (EVar "unifying"))) (arm (PVar "counted") () (EVar "counted"))))
(DTypeSig false "verdictReach" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "GoalWindow") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))) (TyCon "GoalReach")))))))))
(DFunDef false "verdictReach" ((PVar "mctx") (PVar "rigidIds") (PVar "window") (PVar "iface") (PVar "args") (PVar "scope") (PVar "unifying")) (EMatch (EApp (EApp (EVar "goalReach") (EVar "args")) (EApp (EApp (EApp (EApp (EVar "verdictCandidates") (EVar "mctx")) (EVar "window")) (EVar "args")) (EVar "unifying"))) (arm (PCon "ReachOne" (PVar "row")) ((GBool (EApp (EApp (EApp (EApp (EApp (EApp (EVar "givenRulesOut") (EVar "mctx")) (EVar "rigidIds")) (EVar "iface")) (EVar "args")) (EVar "scope")) (EVar "row")))) (EVar "ReachMany")) (arm (PVar "reach") () (EVar "reach"))))
(DTypeSig true "undeterminedGoalExempt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyCon "Bool"))))))
(DFunDef false "undeterminedGoalExempt" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "scope")) (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "goalJudgedElsewhere") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope")) (EApp (EApp (EVar "allList") (EApp (EVar "declaredOblArgOk") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "deferrableVarIds") "value"))))) (EVar "args"))))
(DTypeSig false "goalJudgedElsewhere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyCon "Bool"))))))
(DFunDef false "goalJudgedElsewhere" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "scope")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "Num"))) (EApp (EVar "monoVectorClosed") (EVar "args"))) (EApp (EApp (EVar "any") (EApp (EVar "isPoisoned") (EVar "mctx"))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EApp (EApp (EApp (EApp (EVar "goalGivenAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args")) (EVar "scope"))))
(DTypeSig false "reportUndeterminedGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "GoalWindow") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))))))
(DFunDef false "reportUndeterminedGoal" ((PVar "mctx") (PVar "rigidIds") (PVar "window") (PVar "iface") (PVar "args") (PVar "scope") (PVar "loc")) (EMatch (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (arm (PList) () (EApp (EApp (EApp (EApp (EApp (EVar "reportUndeterminedNoImpl") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EVar "reachableGivens") (EVar "mctx")) (EVar "rigidIds")) (EVar "iface")) (EVar "args")) (EVar "scope"))) (EVar "iface")) (EVar "args")) (EVar "loc"))) (arm (PVar "unifying") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportIfMany") (EVar "mctx")) (EVar "rigidIds")) (EVar "window")) (EVar "iface")) (EVar "args")) (EVar "scope")) (EVar "loc")) (EVar "unifying")))))
(DTypeSig false "reportIfMany" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "GoalWindow") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))) (TyCon "Unit"))))))))))
(DFunDef false "reportIfMany" ((PVar "mctx") (PVar "rigidIds") (PVar "window") (PVar "iface") (PVar "args") (PVar "scope") (PVar "loc") (PVar "unifying")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "verdictReach") (EVar "mctx")) (EVar "rigidIds")) (EVar "window")) (EVar "iface")) (EVar "args")) (EVar "scope")) (EVar "unifying")) (arm (PCon "ReachMany") () (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EApp (EVar "verdictCandidates") (EVar "mctx")) (EVar "window")) (EVar "args")) (EVar "unifying")) (EApp (EVar "map") (EBinOp ">>" (EVar "fst") (EVar "ieRowTys")))) (EApp (EApp (EApp (EApp (EApp (EVar "pushBoundaryAmbiguity") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EVar "loc")) (EFieldAccess (EVar "iface") "irName")))) (arm (PCon "ReachOne" (PVar "row")) () (EApp (EApp (EApp (EApp (EVar "noteVerdictRow") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "row"))) (arm (PCon "ReachNone") () (ELit LUnit))))
(DTypeSig false "noteVerdictRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyCon "Unit"))))))
(DFunDef false "noteVerdictRow" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "row")) (EIf (EBinOp "&&" (EApp (EApp (EVar "rowHeadMatchesShape") (EVar "args")) (EVar "row")) (EApp (EVar "isNone") (EApp (EApp (EApp (EVar "determinedGoalInstance") (EVar "mctx")) (EVar "iface")) (EVar "args")))) (EApp (EApp (EApp (EVar "fileDeterminedRow") (EVar "mctx")) (EVar "row")) (EVar "args")) (ELit LUnit)))
(DTypeSig true "reportUndeterminedNoImpl" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))))
(DFunDef false "reportUndeterminedNoImpl" ((PVar "mctx") (PVar "givens") (PVar "iface") (PVar "args") (PVar "loc")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "undeterminedNoImpl") (EVar "mctx")) (EVar "givens")) (EVar "iface")) (EVar "args")) (EVar "loc"))) (DoExpr (EApp (EApp (EVar "poisonVars") (EVar "mctx")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))))
(DTypeSig false "undeterminedNoImpl" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))))
(DFunDef false "undeterminedNoImpl" ((PVar "mctx") PWild (PVar "iface") (PList (PVar "a")) (PVar "loc")) (EBlock (DoLet false false (PVar "shown") (EIf (EApp (EVar "isUnboundTvar") (EVar "a")) (EListLit (EVar "a")) (EApp (EApp (EApp (EVar "withHoles") (EFieldAccess (EVar "mctx") "mcGraph")) (ELam (PWild) (EVar "True"))) (EListLit (EVar "a"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "pushUndeterminedNoImpl") (EVar "mctx")) (EVar "iface")) (EVar "loc")) (EListLit (EVar "a"))) (EVar "shown")))))
(DFunDef false "undeterminedNoImpl" ((PVar "mctx") (PVar "givens") (PVar "iface") (PVar "args") (PVar "loc")) (EIf (EApp (EApp (EApp (EVar "malformedImplAnswers") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EApp (EApp (EVar "noteMalformedImplAnswer") (EVar "mctx")) (EVar "loc")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TNoImpl")) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "undeterminedNoImplMsg") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "ifaceLabelHere") (EVar "mctx")) (EVar "iface"))) (EApp (EApp (EVar "map") (EApp (EVar "typesHere") (EVar "mctx"))) (EVar "givens"))) (EApp (EApp (EVar "typesHere") (EVar "mctx")) (EVar "args")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "rejectUndeterminedVectors" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))))
(DFunDef false "rejectUndeterminedVectors" ((PVar "mctx") (PVar "rigidIds") (PVar "liveIds") (PVar "implObls") (PVar "callObls")) (EBlock (DoLet false false (PVar "obls") (EBinOp "++" (EVar "implObls") (EVar "callObls"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "obls")) (EBlock (DoLet false false (PVar "window") (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "obls"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "o")) (EApp (EApp (EApp (EApp (EApp (EVar "undeterminedVectorVerdict") (EVar "mctx")) (EVar "rigidIds")) (EVar "liveIds")) (EVar "window")) (EVar "o")))) (EVar "obls")))) (ELit LUnit)))))
(DTypeSig true "rejectUnsuppliedCalls" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "rejectUnsuppliedCalls" ((PVar "mctx") (PVar "declaredIds") (PVar "goals")) (EBlock (DoLet false false (PVar "window") (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "goals"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "monoVectorClosed") (EVar "args")) (EApp (EApp (EApp (EApp (EVar "goalGivenAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "declaredIds")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportUndeterminedGoal") (EVar "mctx")) (EVar "declaredIds")) (EVar "window")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EVar "o") "loc"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "holdAnsweredGoal") (EVar "window")) (EApp (EVar "siteFor") (EVar "mctx"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "residualUnivRef") "value")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "loc")) (EFieldAccess (EVar "o") "uoScope"))))))))) (EVar "goals")))))
(DTypeSig false "holdAnsweredGoal" (TyFun (TyCon "GoalWindow") (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))))
(DFunDef false "holdAnsweredGoal" ((PVar "window") (PVar "sx") (PVar "univ") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "holdDeterminedGoal") (EVar "window")) (EVar "AndSupers")) (EVar "sx")) (EVar "univ")) (EApp (EVar "reqWalkStart") (ELit LUnit))) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope")))
(DTypeSig true "undeterminedVectorVerdict" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "GoalWindow") (TyFun (TyCon "UObligation") (TyCon "Unit")))))))
(DFunDef false "undeterminedVectorVerdict" ((PVar "mctx") (PVar "rigidIds") (PVar "liveIds") (PVar "window") (PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "ids") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (DoLet false false (PVar "isLive") (ELam ((PVar "i")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "liveIds")))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EVar "undeterminedGoalExempt") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")) (ELit LUnit) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "boundaryOwnsOpen") (EVar "mctx")) (EVar "rigidIds")) (EVar "i")))) (EVar "ids")) (EIf (EApp (EApp (EVar "anyList") (EVar "isLive")) (EVar "ids")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "quiescentGoalsRef")) (EBinOp "::" (ETuple (EVar "rigidIds") (EVar "window") (EVar "o")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "quiescentGoalsRef") "value"))) (EIf (EApp (EVar "isEmptyL") (EApp (EApp (EVar "sigCellsOf") (EVar "rigidIds")) (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportUndeterminedGoal") (EVar "mctx")) (EVar "rigidIds")) (EVar "window")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EVar "o") "loc")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportMixedGoalAmbiguity") (EVar "mctx")) (EVar "rigidIds")) (EVar "window")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EVar "o") "loc")))) (EIf (EApp (EApp (EVar "anyList") (EVar "isLive")) (EVar "ids")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "heldLiveGoalsRef")) (EBinOp "::" (ETuple (EVar "rigidIds") (EVar "window") (EVar "o")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "heldLiveGoalsRef") "value"))) (ELit LUnit)))))))
(DTypeSig true "defaultLiveNumRoots" (TyFun (TyCon "ModuleCtx") (TyCon "Unit")))
(DFunDef false "defaultLiveNumRoots" ((PVar "mctx")) (EBlock (DoLet false false (PVar "g") (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun")) (DoLet false false (PVar "roots") (EFieldAccess (EFieldAccess (EVar "g") "liveNumRoots") "value")) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "roots")) (EBlock (DoLet false false (PVar "guard") (EApp (EApp (EVar "armNumGuard") (EFieldAccess (EVar "mctx") "mcGraph")) (ERecordCreate "NumGuard" ((fa "ngGoals" (EFieldAccess (EFieldAccess (EVar "g") "liveNumGoals") "value")) (fa "ngRigidIds" (EVar "omEmpty")) (fa "ngOuterBelow" (EVar "None")))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TVar" (PVar "cell")) () (EBlock (DoLet false false (PVar "id") (EApp (EVar "tyvarId") (EVar "cell"))) (DoLet false false (PVar "loc") (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "liveNumGoalOn") (EVar "id")) (EFieldAccess (EFieldAccess (EVar "g") "liveNumGoals") "value"))) (EVar "snd"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "groundOrWithhold") (EApp (EApp (EVar "dynAtIfSome") (EVar "loc")) (EApp (EVar "dynFor") (EVar "mctx")))) (EVar "guard")) (EVar "id")) (EVar "m"))))) (arm PWild () (ELit LUnit))))) (EVar "roots")))) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "liveRoots")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "liveNumRoots")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "liveNumGoals")) (EListLit)))))
(DTypeSig false "reportMixedGoalAmbiguity" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "GoalWindow") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))))))
(DFunDef false "reportMixedGoalAmbiguity" ((PVar "mctx") (PVar "rigidIds") (PVar "window") (PVar "iface") (PVar "args") (PVar "scope") (PVar "loc")) (EBinOp "|>" (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "omEmpty")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportIfMany") (EVar "mctx")) (EVar "rigidIds")) (EVar "window")) (EVar "iface")) (EVar "args")) (EVar "scope")) (EVar "loc"))))
(DTypeSig true "prerequisiteOnWalk" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk")))))))
(DFunDef false "prerequisiteOnWalk" ((PVar "mctx") (PVar "walk") (PVar "g")) (EBlock (DoLet false false (PVar "step") (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EFieldAccess (EFieldAccess (EVar "g") "pred") "iface")) (EApp (EApp (EVar "map") (EVar "normalize")) (EFieldAccess (EFieldAccess (EVar "g") "pred") "args")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EVar "mctx")) (EFieldAccess (EVar "g") "loc")) (EVar "step")) (arm (PCon "Some" (PVar "next")) () (EListLit (ETuple (EVar "g") (EVar "next")))) (arm (PCon "None") () (EListLit))))))
(DTypeSig true "rejectWithheldAmbiguity" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit"))))))
(DFunDef false "rejectWithheldAmbiguity" ((PVar "_mctx") PWild (PList) PWild) (ELit LUnit))
(DFunDef false "rejectWithheldAmbiguity" ((PVar "mctx") (PVar "rigidIds") (PVar "withheld") (PVar "obls")) (EMatch (EApp (EApp (EApp (EVar "withheldGoals") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "withheld")) (EVar "obls")) (arm (PList) () (ELit LUnit)) (arm (PVar "held") () (EBlock (DoLet false false (PVar "window") (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "obls"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "o")) (EApp (EApp (EApp (EApp (EVar "withheldVectorVerdict") (EVar "mctx")) (EVar "rigidIds")) (EVar "window")) (EVar "o")))) (EVar "held")))))))
(DTypeSig false "withheldGoals" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "UObligation"))))))
(DFunDef false "withheldGoals" ((PVar "gctx") (PVar "withheld") (PVar "obls")) (EBlock (DoLet false false (PVar "heldIds") (EApp (EApp (EVar "idSetOf") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "withheld"))) (EVar "Map.empty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "heldIds")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o")))))) (EVar "obls")))))
(DTypeSig false "withheldVectorVerdict" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "GoalWindow") (TyFun (TyCon "UObligation") (TyCon "Unit"))))))
(DFunDef false "withheldVectorVerdict" ((PVar "mctx") (PVar "rigidIds") (PVar "window") (PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "undeterminedGoalExempt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope"))) (EBinOp "|>" (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportIfMany") (EVar "mctx")) (EVar "rigidIds")) (EVar "window")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EVar "o") "loc"))) (ELit LUnit)))))
(DTypeSig false "hasVectorArgs" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyCon "Bool"))))
(DFunDef false "hasVectorArgs" ((PVar "gctx") (PVar "o")) (EBinOp ">=" (EApp (EVar "listLen") (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o"))) (ELit (LInt 2))))
(DTypeSig false "withHoles" (TyFun (TyCon "GraphCtx") (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "withHoles" ((PVar "gctx") (PVar "open") (PVar "args")) (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "open") (EApp (EVar "tyvarId") (EVar "c"))))) (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args")))) (DoExpr (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EVar "substMono") (EVar "gctx")) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (ETuple (EApp (EVar "tyvarId") (EVar "c")) (EApp (EVar "TRigid") (ELit (LString "_")))))) (EVar "cells"))) (EListLit)) (EListLit))) (EVar "args")))))
(DTypeSig false "undeterminedNoImplMsg" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String"))))))
(DFunDef false "undeterminedNoImplMsg" ((PVar "gctx") (PVar "iface") (PVar "givens") (PVar "args")) (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EApp (EVar "withHoles") (EVar "gctx")) (ELam (PWild) (EVar "True"))) (EVar "args"))) (DoLet false false (PVar "positions") (EApp (EVar "indexed") (EVar "args"))) (DoLet false false (PVar "fixed") (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EVar "monoClosed") (EApp (EVar "snd") (EVar "p"))))) (EVar "positions"))) (DoLet false false (PVar "open") (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EVar "monoClosed") (EApp (EVar "snd") (EVar "p")))))) (EVar "positions"))) (DoLet false false (PVar "head") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no impl of ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " for "))) (EApp (EVar "$core.display") (EApp (EVar "ppPredArgsShared") (EVar "shown")))) (ELit (LString "")))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "givens")) (EBlock (DoLet false false (PVar "stated") (EApp (EApp (EVar "join") (ELit (LString " and "))) (EApp (EApp (EVar "map") (ELam ((PVar "given")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "ppPredArgsShared") (EVar "given")))) (ELit (LString "`"))))) (EVar "givens")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "stated"))) (ELit (LString " is in scope, but nothing here makes `_` the type it has there, so annotate this use with that type"))))) (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "fixed")) (EApp (EApp (EVar "allList") (ELam ((PVar "p")) (EApp (EVar "isBareTyvarMono") (EApp (EVar "snd") (EVar "p"))))) (EVar "open"))) (EBlock (DoLet false false (PVar "has") (EApp (EApp (EVar "join") (ELit (LString " and "))) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "ppMonosShared") (EListLit (EApp (EVar "snd") (EVar "p")))))) (ELit (LString "` in its "))) (EApp (EVar "$core.display") (EApp (EVar "ordinalWord") (EApp (EVar "fst") (EVar "p"))))) (ELit (LString " position"))))) (EVar "fixed")))) (DoLet false false (PVar "free") (EApp (EApp (EVar "join") (ELit (LString " and "))) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EVar "ordinalWord") (EApp (EVar "fst") (EVar "p"))))) (EVar "open")))) (DoLet false false (PVar "noun") (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "open")) (ELit (LInt 1))) (ELit (LString "position")) (ELit (LString "positions")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "; no impl of `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` has "))) (EApp (EVar "$core.display") (EVar "has"))) (ELit (LString ", so no type for the "))) (EApp (EVar "$core.display") (EVar "free"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "noun"))) (ELit (LString " can satisfy it"))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "; no impl of `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` has that shape, so no type for `_` can satisfy it"))))))))
(DTypeSig true "checkWrittenContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "checkWrittenContext" ((PVar "mctx") (PVar "ctx") (PVar "obls")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "ctx") "wcRigid")) (ELit (LInt 0))) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EVar "each") (ELam ((PVar "o")) (EApp (EApp (EApp (EVar "checkWrittenGoal") (EVar "mctx")) (EVar "ctx")) (EVar "o")))) (EVar "obls")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "checkWrittenGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyCon "UObligation") (TyCon "Unit")))))
(DFunDef false "checkWrittenGoal" ((PVar "mctx") (PVar "ctx") (PVar "o")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "judgeWrittenGoal") (EVar "mctx")) (EVar "ctx")) (EVar "o"))) (DoLet false false (PVar "args") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "goalIsOpen") (EVar "ctx")) (EVar "args")) (EApp (EApp (EVar "mentionsDeclared") (EVar "ctx")) (EVar "args"))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "heldWrittenGoalsRef")) (EBinOp "::" (ERecordCreate "HeldWrittenGoal" ((fa "hwContext" (EVar "ctx")) (fa "hwGoal" (EVar "o")) (fa "hwFrozen" (EApp (EApp (EApp (EVar "frozenAnnotationGoal") (EVar "mctx")) (EVar "ctx")) (EVar "o"))))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "heldWrittenGoalsRef") "value"))) (ELit LUnit)))))
(DTypeSig false "mentionsDeclared" (TyFun (TyCon "WrittenContext") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "mentionsDeclared" ((PVar "ctx") (PVar "args")) (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EFieldAccess (EVar "ctx") "wcVars")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))
(DTypeSig false "goalIsOpen" (TyFun (TyCon "WrittenContext") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "goalIsOpen" ((PVar "ctx") (PVar "args")) (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EFieldAccess (EVar "ctx") "wcRigid"))))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))
(DTypeSig false "frozenAnnotationGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyCon "UObligation") (TyApp (TyCon "Option") (TyTuple (TyCon "WrittenContext") (TyCon "UObligation")))))))
(DFunDef false "frozenAnnotationGoal" ((PVar "mctx") (PVar "ctx") (PVar "o")) (EMatch (EFieldAccess (EVar "ctx") "wcBinder") (arm (POr (PCon "DeclaredBySignature") (PCon "DeclaredByMethod" PWild PWild)) () (EVar "None")) (arm (PCon "DeclaredByAnnotation" PWild) () (EBlock (DoLet false false (PVar "declared") (EApp (EApp (EVar "flatMap") (ELam ((PTuple PWild PWild (PVar "vars"))) (EApp (EApp (EVar "sigCellsOf") (EFieldAccess (EVar "ctx") "wcVars")) (EApp (EApp (EVar "flatMap") (EBinOp ">>" (EVar "snd") (EVar "monoVarCells"))) (EVar "vars"))))) (EFieldAccess (EVar "ctx") "wcVarMaps"))) (DoLet false false (PVar "fresh") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (ETuple (EApp (EVar "tyvarId") (EVar "c")) (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit))))) (EVar "declared"))) (DoLet false false (PVar "freeze") (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "fresh")) (EListLit)) (EListLit))) (DoLet false false (PVar "ids") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "intToString")) (EApp (EApp (EVar "flatMap") (EBinOp ">>" (EVar "snd") (EVar "monoUnboundIds"))) (EVar "fresh")))) (EVar "omEmpty"))) (DoExpr (EApp (EVar "Some") (ETuple (ERecordUpdate (EVar "ctx") ((fa "wcVarMaps" (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "name") (PVar "ty") (PVar "vars"))) (ETuple (EVar "name") (EVar "ty") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "v") (PVar "m"))) (ETuple (EVar "v") (EApp (EVar "freeze") (EVar "m"))))) (EVar "vars"))))) (EFieldAccess (EVar "ctx") "wcVarMaps"))) (fa "wcVars" (EVar "ids")) (fa "wcRigid" (EVar "ids")) (fa "wcGivens" (EApp (EApp (EVar "map") (EApp (EVar "slotAt") (EVar "freeze"))) (EFieldAccess (EVar "ctx") "wcGivens"))))) (ERecordUpdate (EVar "o") ((fa "pred" (ERecordCreate "Predicate" ((fa "iface" (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (fa "args" (EApp (EApp (EVar "map") (EVar "freeze")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))))))) (fa "oblProj" (EVar "OpProjected")))))))))))
(DTypeSig false "slotAt" (TyFun (TyFun (TyCon "Mono") (TyCon "Mono")) (TyFun (TyCon "PredicateSlot") (TyCon "PredicateSlot"))))
(DFunDef false "slotAt" ((PVar "f") (PVar "slot")) (EMatch (EFieldAccess (EVar "slot") "psArgs") (arm (PCon "PSArgsKnown" (PVar "args")) () (ERecordUpdate (EVar "slot") ((fa "psArgs" (EApp (EVar "PSArgsKnown") (EApp (EApp (EVar "map") (EVar "f")) (EVar "args"))))))) (arm (PCon "PSArgsUnknown") () (EVar "slot"))))
(DTypeSig true "settleWrittenGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyCon "List") (TyTuple (TyCon "WrittenContext") (TyCon "UObligation"))))))
(DFunDef false "settleWrittenGoals" ((PVar "mctx") (PVar "liveIds")) (EBlock (DoLet false false (PVar "held") (EApp (EVar "reverse") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "heldWrittenGoalsRef") "value"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "heldWrittenGoalsRef")) (EListLit))) (DoExpr (EApp (EApp (EVar "filterMap") (EApp (EApp (EVar "settleWrittenGoal") (EVar "mctx")) (EVar "liveIds"))) (EVar "held")))))
(DTypeSig false "settleWrittenGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "HeldWrittenGoal") (TyApp (TyCon "Option") (TyTuple (TyCon "WrittenContext") (TyCon "UObligation")))))))
(DFunDef false "settleWrittenGoal" ((PVar "mctx") (PVar "liveIds") (PVar "hw")) (EBlock (DoLet false false (PTuple (PVar "ctx") (PVar "o")) (EMatch (EFieldAccess (EVar "hw") "hwFrozen") (arm (PCon "None") () (ETuple (EFieldAccess (EVar "hw") "hwContext") (EFieldAccess (EVar "hw") "hwGoal"))) (arm (PCon "Some" (PVar "frozen")) () (EMatch (EApp (EVar "standingAnnotation") (EFieldAccess (EVar "hw") "hwContext")) (arm (PCon "Some" (PVar "ctx")) () (ETuple (EVar "ctx") (EFieldAccess (EVar "hw") "hwGoal"))) (arm (PCon "None") () (EVar "frozen")))))) (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (DoExpr (EApp (EApp (EApp (EVar "judgeWrittenGoal") (EVar "mctx")) (EVar "ctx")) (EVar "o"))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "liveIds")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (EApp (EVar "Some") (ETuple (EVar "ctx") (EVar "o"))) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (DoExpr (EIf (EApp (EApp (EVar "goalIsOpen") (EVar "ctx")) (EVar "args")) (EIf (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "omEmpty")) (EVar "args")) (EVar "rows"))) (EApp (EApp (EApp (EApp (EApp (EVar "reportUndeterminedNoImpl") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EVar "reachableGivens") (EVar "mctx")) (EFieldAccess (EVar "ctx") "wcRigid")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope"))) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "loc")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "mentionsDeclared") (EVar "ctx")) (EVar "args")) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "undeterminedGoalExempt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")))) (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EFieldAccess (EVar "ctx") "wcRigid")) (EVar "args")) (EVar "rows")))) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EApp (EVar "statedForSome") (EVar "mctx")) (EVar "ctx")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")))) (EApp (EApp (EApp (EApp (EApp (EVar "reportNeedsSpecificType") (EVar "mctx")) (EVar "ctx")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "loc")) (ELit LUnit))) (ELit LUnit))) (DoExpr (EVar "None")))))))
(DTypeSig false "statedForSome" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyCon "Bool")))))))
(DFunDef false "statedForSome" ((PVar "mctx") (PVar "ctx") (PVar "iface") (PVar "args") (PVar "scope")) (EBlock (DoLet false false (PVar "states") (ELam ((PVar "slot")) (EBinOp "&&" (EApp (EApp (EVar "sameIfaceDecl") (EFieldAccess (EVar "slot") "psIface")) (EVar "iface")) (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EVar "headsUnifier") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EVar "ctx") "wcRigid")) (EVar "args")) (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EVar "slot") "psArgs"))))))) (DoExpr (EBinOp "||" (EApp (EApp (EVar "anyList") (EVar "states")) (EFieldAccess (EVar "ctx") "wcGivens")) (EApp (EApp (EVar "anyList") (ELam ((PVar "g")) (EApp (EVar "states") (EFieldAccess (EVar "g") "geSlot")))) (EApp (EApp (EVar "givensOnChain") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "scope")))))))
(DTypeSig false "standingAnnotation" (TyFun (TyCon "WrittenContext") (TyApp (TyCon "Option") (TyCon "WrittenContext"))))
(DFunDef false "standingAnnotation" ((PVar "ctx")) (EBlock (DoLet false false (PVar "declared") (EApp (EApp (EVar "flatMap") (ELam ((PTuple PWild PWild (PVar "vars"))) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "vars")))) (EFieldAccess (EVar "ctx") "wcVarMaps"))) (DoLet false false (PVar "ids") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "intToString")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "declared")))) (EVar "omEmpty"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "allList") (EVar "isBareTyvarMono")) (EApp (EApp (EVar "map") (EVar "normalize")) (EVar "declared"))) (EBinOp "==" (EApp (EVar "omSize") (EVar "ids")) (EApp (EVar "omSize") (EFieldAccess (EVar "ctx") "wcVars")))) (EApp (EVar "Some") (ERecordUpdate (EVar "ctx") ((fa "wcVars" (EVar "ids")) (fa "wcRigid" (EVar "ids"))))) (EVar "None")))))
(DTypeSig true "judgeWrittenGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyCon "UObligation") (TyCon "Unit")))))
(DFunDef false "judgeWrittenGoal" ((PVar "mctx") (PVar "ctx") (PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "cells") (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args"))) (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (DoLet false false (PVar "given") (EMatch (EFieldAccess (EVar "ctx") "wcBinder") (arm (PCon "DeclaredByAnnotation" (PVar "outer")) () (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EApp (EVar "slotsGivenWithin") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "outer")) (EFieldAccess (EVar "o") "uoScope"))) (DoExpr (ELam ((PVar "goal") (PVar "vector")) (EBinOp "||" (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "slotStates") (EVar "goal")) (EVar "vector"))) (EVar "inner")) (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "givenAnswers") (EVar "goal")) (EVar "vector"))) (EFieldAccess (EVar "ctx") "wcGivens"))))))) (arm (POr (PCon "DeclaredBySignature") (PCon "DeclaredByMethod" PWild PWild)) () (ELam ((PVar "goal") (PVar "vector")) (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "goalGivenAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "goal")) (EVar "vector")) (EFieldAccess (EVar "o") "uoScope")) (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "givenAnswers") (EVar "goal")) (EVar "vector"))) (EFieldAccess (EVar "ctx") "wcGivens"))))))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EApp (EApp (EVar "sigCellsOf") (EFieldAccess (EVar "ctx") "wcVars")) (EVar "cells"))) (EApp (EApp (EVar "given") (EVar "iface")) (EVar "args"))) (ELit LUnit) (EIf (EApp (EApp (EApp (EApp (EVar "fixesDeclaredVariable") (EVar "mctx")) (EFieldAccess (EVar "ctx") "wcVars")) (EVar "iface")) (EVar "args")) (EApp (EApp (EApp (EApp (EApp (EVar "reportNeedsSpecificType") (EVar "mctx")) (EVar "ctx")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "loc")) (EBlock (DoLet false false (PVar "uncovered") (EApp (EApp (EVar "filterList") (ELam ((PVar "leaf")) (EBinOp "&&" (EApp (EApp (EVar "mentionsDeclared") (EVar "ctx")) (EApp (EVar "snd") (EVar "leaf"))) (EApp (EVar "not") (EApp (EApp (EVar "goalIsOpen") (EVar "ctx")) (EApp (EVar "snd") (EVar "leaf"))))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "goalResiduals") (ERecordUpdate (EApp (EVar "siteFor") (EVar "mctx")) ((fa "sxSite" (EFieldAccess (EVar "o") "loc"))))) (EApp (EVar "reqWalkStart") (ELit LUnit))) (EFieldAccess (EVar "ctx") "wcRigid")) (EVar "given")) (EFieldAccess (EVar "ctx") "wcReported")) (EVar "iface")) (EVar "args")))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EApp (EVar "reportUncovered") (EVar "mctx")) (EVar "ctx")) (EFieldAccess (EVar "o") "loc"))) (EVar "uncovered")))))))))
(DTypeSig false "reportNeedsSpecificType" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))))
(DFunDef false "reportNeedsSpecificType" ((PVar "mctx") (PVar "ctx") (PVar "iface") (PVar "args") (PVar "loc")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "map") (EVar "tyvarId")) (EApp (EApp (EVar "sigCellsOf") (EFieldAccess (EVar "ctx") "wcVars")) (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args"))))) (DoLet false false (PVar "isOther") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "own"))))) (DoLet false false (PVar "others") (EApp (EApp (EVar "filterList") (EVar "isOther")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (DoLet false false (PVar "written") (EApp (EApp (EVar "writtenIfaceHere") (EVar "mctx")) (EVar "iface"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "pushNamingIface") (EVar "mctx")) (EVar "TMissingConstraint")) (EVar "loc")) (EVar "written")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "sigVarGoalMsg") (EFieldAccess (EVar "ctx") "wcBinder")) (EFieldAccess (EVar "ctx") "wcVarMaps")) (EVar "own")) (EFieldAccess (EVar "written") "wiName")) (EApp (EVar "isNonEmptyL") (EVar "others"))) (EApp (EApp (EApp (EVar "withHoles") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "isOther")) (EVar "args"))))) (DoExpr (EApp (EApp (EVar "poisonVars") (EVar "mctx")) (EVar "others")))))
(DTypeSig true "gateRefutesSigned" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "gateRefutesSigned" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBinOp "&&" (EApp (EApp (EVar "goalIdsClaimed") (EVar "mctx")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (EApp (EApp (EApp (EVar "gateRefutes") (EVar "mctx")) (EVar "iface")) (EVar "args"))))
(DTypeSig true "gateRefutes" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "gateRefutes" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBinOp "&&" (EApp (EVar "allConcreteHeads") (EVar "args")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "implMatchesU") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "residualUnivRef") "value")) (EVar "iface")) (EVar "args")))))
(DTypeSig false "fixesDeclaredVariable" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))
(DFunDef false "fixesDeclaredVariable" ((PVar "mctx") (PVar "sigIds") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "improvementPool") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (DoLet false false (PVar "rigid") (EApp (EApp (EVar "sigRigidBindings") (EVar "sigIds")) (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args")))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "rowHeadMatchesByBinding") (EVar "mctx")) (EVar "args"))) (EVar "rows")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "rowHeadMatchesByBinding") (EVar "mctx")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "rigid")) (EListLit)) (EListLit))) (EVar "args")))) (EVar "rows")))))))
(DTypeSig false "reportUncovered" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "Unit"))))))
(DFunDef false "reportUncovered" ((PVar "mctx") (PVar "ctx") (PVar "loc") (PTuple (PVar "iface") (PVar "args"))) (EBlock (DoLet false false (PVar "code") (EMatch (EFieldAccess (EVar "ctx") "wcBinder") (arm (PCon "DeclaredByMethod" PWild PWild) () (EVar "TImplTooSpecific")) (arm (POr (PCon "DeclaredBySignature") (PCon "DeclaredByAnnotation" PWild)) () (EVar "TMissingConstraint")))) (DoLet false false (PVar "written") (EApp (EApp (EVar "writtenIfaceHere") (EVar "mctx")) (EVar "iface"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "pushNamingIface") (EVar "mctx")) (EVar "code")) (EVar "loc")) (EVar "written")) (EApp (EApp (EApp (EApp (EVar "uncoveredGoalMsg") (EFieldAccess (EVar "ctx") "wcBinder")) (EFieldAccess (EVar "ctx") "wcVarMaps")) (EFieldAccess (EVar "written") "wiName")) (EVar "args"))))))
(DTypeSig false "checkNestedReqs" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))))
(DFunDef false "checkNestedReqs" ((PVar "sx") (PVar "univ") (PVar "walk") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EFieldAccess (EVar "sx") "sxModule")) (EVar "loc")) (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EVar "iface")) (EVar "args"))) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "next")) ((GBool (EApp (EApp (EApp (EVar "walkGoalJudged") (EVar "next")) (EVar "iface")) (EVar "args")))) (ELit LUnit)) (arm (PCon "Some" (PVar "next")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkEnteredReqs") (EVar "sx")) (EVar "univ")) (EVar "next")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkSuperGoalReqs") (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope"))) (DoExpr (EApp (EApp (EApp (EVar "noteWalkGoalJudged") (EVar "next")) (EVar "iface")) (EVar "args")))))))
(DTypeSig false "checkSuperGoalReqs" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))))
(DFunDef false "checkSuperGoalReqs" ((PVar "sx") (PVar "univ") (PVar "walk") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EApp (EApp (EVar "each") (ELam ((PVar "e")) (EMatch (EApp (EApp (EApp (EApp (EVar "givenVectorAt") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EFieldAccess (EVar "e") "sgIface")) (EFieldAccess (EVar "e") "sgArgs")) (EVar "scope")) (arm (PCon "Some" (PVar "given")) () (EApp (EApp (EApp (EApp (EVar "reportGivenQualifiers") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (EFieldAccess (EVar "e") "sgIface")) (EVar "given")) (EFieldAccess (EVar "e") "sgArgs"))) (arm (PCon "None") ((GBool (EApp (EVar "allConcreteHeads") (EFieldAccess (EVar "e") "sgArgs")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkEnteredReqs") (EVar "sx")) (EVar "univ")) (EFieldAccess (EVar "e") "sgWalk")) (EFieldAccess (EVar "e") "sgIface")) (EFieldAccess (EVar "e") "sgArgs")) (EVar "loc")) (EVar "scope"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "holdOpenGoal") (EVar "ContextOnly")) (EVar "sx")) (EVar "univ")) (EFieldAccess (EVar "e") "sgWalk")) (EFieldAccess (EVar "e") "sgIface")) (EFieldAccess (EVar "e") "sgArgs")) (EVar "loc")) (EVar "scope")))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "superGoalsEntered") (EFieldAccess (EVar "sx") "sxModule")) (EVar "univ")) (EVar "walk")) (EVar "loc")) (EListLit)) (EVar "iface")) (EVar "args"))))
(DTypeSig false "superGoalsEntered" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "SuperGoalEntry"))))))))))
(DFunDef false "superGoalsEntered" ((PVar "mctx") (PVar "univ") (PVar "walk") (PVar "loc") (PVar "answered") (PVar "iface") (PVar "args")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "sg")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "superGoalEntered") (EVar "mctx")) (EVar "univ")) (EVar "walk")) (EVar "loc")) (EVar "answered")) (EApp (EVar "fst") (EVar "sg"))) (EApp (EVar "snd") (EVar "sg"))))) (EApp (EApp (EApp (EVar "superGoalClosure") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args"))))
(DTypeSig false "superGoalEntered" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "SuperGoalEntry"))))))))))
(DFunDef false "superGoalEntered" ((PVar "mctx") (PVar "univ") (PVar "walk") (PVar "loc") (PVar "answered") (PVar "sup") (PVar "supArgs")) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "implMatchesU") (EVar "univ")) (EVar "sup")) (EVar "supArgs"))) (EListLit) (EIf (EApp (EApp (EApp (EApp (EVar "goalAnsweredBy") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "answered")) (EVar "sup")) (EVar "supArgs")) (EListLit) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EVar "mctx")) (EVar "loc")) (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EVar "sup")) (EVar "supArgs"))) (arm (PCon "Some" (PVar "next")) () (EListLit (ERecordCreate "SuperGoalEntry" ((fa "sgWalk" (EVar "next")) (fa "sgIface" (EVar "sup")) (fa "sgArgs" (EVar "supArgs")))))) (arm (PCon "None") () (EListLit))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "superCarriedResiduals" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "superCarriedResiduals" ((PVar "gctx") (PVar "own") (PVar "carried")) (EBinOp "++" (EVar "own") (EApp (EApp (EVar "filterList") (ELam ((PVar "g")) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "goalAnsweredBy") (EVar "gctx")) (EVar "own")) (EApp (EVar "fst") (EVar "g"))) (EApp (EVar "snd") (EVar "g")))))) (EVar "carried"))))
(DTypeSig false "checkEnteredReqs" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))))
(DFunDef false "checkEnteredReqs" ((PVar "sx") (PVar "univ") (PVar "walk") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EBlock (DoLet false false (PVar "sx") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (DoLet false false (PVar "reqs") (EApp (EApp (EApp (EApp (EApp (EVar "reqObligationsFor") (EVar "JudgesHead")) (EVar "sx")) (EVar "univ")) (EVar "iface")) (EVar "args"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkReqObligations") (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "loc")) (EVar "scope")) (EVar "reqs")))))
(DTypeSig false "reqObligationsFor" (TyFun (TyCon "HeadUse") (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))))
(DFunDef false "reqObligationsFor" ((PVar "use") (PVar "sx") (PVar "univ") (PVar "iface") (PVar "args")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "findMatchingImplReqsU") (EVar "use")) (EVar "sx")) (EVar "univ")) (EVar "iface")) (EVar "args")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "reqs"))) () (EApp (EApp (EVar "map") (EApp (EApp (EVar "reqToObligation") (EFieldAccess (EVar "sx") "sxModule")) (EVar "subst"))) (EVar "reqs")))))
(DTypeSig false "checkReqObligations" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyCon "Unit"))))))))
(DFunDef false "checkReqObligations" ((PVar "sx") (PVar "univ") (PVar "walk") (PVar "loc") (PVar "scope") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "ifaceR") (PVar "monoArgs")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkReqOne") (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "ifaceR")) (EVar "monoArgs")) (EVar "loc")) (EVar "scope"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "checkReqOne" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))))
(DFunDef false "checkReqOne" ((PVar "sx") (PVar "univ") (PVar "walk") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EMatch (EApp (EApp (EApp (EApp (EVar "givenVectorAt") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "iface")) (EVar "args")) (EVar "scope")) (arm (PCon "Some" (PVar "given")) () (EApp (EApp (EApp (EApp (EVar "reportGivenQualifiers") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (EVar "iface")) (EVar "given")) (EVar "args"))) (arm (PCon "None") ((GBool (EApp (EVar "not") (EApp (EVar "allConcreteHeads") (EVar "args"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "holdReducedGoal") (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkUngivenReq") (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope")))))
(DTypeSig true "holdReducedGoal" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))))
(DFunDef false "holdReducedGoal" ((PVar "sx") (PVar "univ") (PVar "walk") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "holdOpenGoal") (EVar "AndSupers")) (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope")))
(DData Private "Below" () ((variant "AndSupers" (ConPos)) (variant "ContextOnly" (ConPos))) ())
(DTypeSig false "holdOpenGoal" (TyFun (TyCon "Below") (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit"))))))))))
(DFunDef false "holdOpenGoal" ((PVar "below") (PVar "sx") (PVar "univ") (PVar "walk") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EBlock (DoLet false false (PVar "alone") (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EListLit))) (DoExpr (EMatch (EApp (EApp (EVar "selectableHead") (EFieldAccess (EVar "sx") "sxModule")) (EVar "args")) (arm (PCon "Some" PWild) () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "findMatchingImplReqsU") (EVar "ReadsHead")) (EVar "sx")) (EVar "univ")) (EVar "iface")) (EVar "args")) (arm (PCon "Some" PWild) () (EMatch (EVar "below") (arm (PCon "AndSupers") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkNestedReqs") (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope"))) (arm (PCon "ContextOnly") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkEnteredReqs") (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "holdDeterminedGoal") (EVar "alone")) (EVar "below")) (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope"))))) (arm (PCon "None") ((GBool (EBinOp "&&" (EApp (EApp (EVar "allList") (EVar "isBareTyvarMono")) (EVar "args")) (EApp (EApp (EVar "goalsClosed") (EFieldAccess (EVar "sx") "sxModule")) (EVar "args"))))) (ELit LUnit)) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "holdDeterminedGoal") (EVar "alone")) (EVar "below")) (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope")))))))
(DTypeSig false "holdDeterminedGoal" (TyFun (TyCon "GoalWindow") (TyFun (TyCon "Below") (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))))))
(DFunDef false "holdDeterminedGoal" ((PVar "window") (PVar "below") (PVar "sx") (PVar "univ") (PVar "walk") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "sx") "sxModule")) (DoLet false false (PVar "rigidIds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "evidenceRow") (EVar "mctx")) (EVar "walk")) (EVar "rigidIds")) (EVar "window")) (EVar "iface")) (EVar "args")) (EVar "scope")) (arm (PCon "Some" (PTuple (PVar "row") (PVar "reached"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "holdReachedRow") (EVar "below")) (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "iface")) (EVar "reached")) (EVar "loc")) (EVar "scope")) (EVar "row"))) (arm (PCon "None") () (ELit LUnit))))))
(DTypeSig true "evidenceRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "GoalWindow") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyApp (TyCon "Option") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "Mono"))))))))))))
(DFunDef false "evidenceRow" ((PVar "mctx") (PVar "walk") (PVar "rigidIds") (PVar "window") (PVar "iface") (PVar "args") (PVar "scope")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (DoExpr (EIf (EApp (EApp (EVar "goalIsProjection") (EVar "args")) (EVar "rows")) (EVar "None") (EMatch (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EVar "rows")) (arm (PList) () (EVar "None")) (arm (PVar "unifying") () (EBlock (DoLet false false (PVar "reach") (EMatch (EApp (EApp (EApp (EVar "determinedGoalInstance") (EVar "mctx")) (EVar "iface")) (EVar "args")) (arm (PCon "Some" (PVar "row")) () (EApp (EVar "ReachOne") (EVar "row"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "verdictReach") (EVar "mctx")) (EVar "rigidIds")) (EVar "window")) (EVar "iface")) (EVar "args")) (EVar "scope")) (EVar "unifying"))))) (DoExpr (EMatch (EVar "reach") (arm (PCon "ReachOne" (PVar "row")) () (EApp (EVar "Some") (ETuple (EVar "row") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "argsReaching") (EVar "mctx")) (EVar "walk")) (EVar "rigidIds")) (EVar "row")) (EVar "unifying")) (EVar "args"))))) (arm (POr (PCon "ReachNone") (PCon "ReachMany")) () (EVar "None")))))))))))
(DTypeSig false "argsReaching" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "ImplRow") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Mono")))))))))
(DFunDef false "argsReaching" ((PVar "mctx") (PVar "walk") (PVar "rigidIds") (PVar "row") (PVar "unifying") (PVar "args")) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "cand")) (EApp (EApp (EVar "isImplRow") (EVar "row")) (EApp (EVar "fst") (EVar "cand"))))) (EVar "unifying")) (arm (PCons (PTuple PWild (PVar "subst")) PWild) () (EBlock (DoLet false false (PVar "scratch") (EApp (EVar "Ref") (EVar "subst"))) (DoLet false false (PVar "cells") (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args"))) (DoLet false false (PVar "declared") (EApp (EApp (EVar "sigCellsOf") (EVar "rigidIds")) (EVar "cells"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "namedOnWalk") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "walk")) (EVar "args")) (EVar "scratch")) (EApp (EApp (EVar "map") (EBinOp ">>" (EApp (EVar "cohApply") (EVar "scratch")) (EApp (EVar "unrigidSig") (EVar "declared")))) (EVar "args")))))) (arm (PList) () (EVar "args"))))
(DTypeSig true "namedOnWalk" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono")))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "namedOnWalk" ((PVar "gctx") (PVar "walk") (PVar "args") (PVar "scratch") (PVar "monos")) (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args"))) (DoLet false false (PVar "bare") (EApp (EApp (EApp (EVar "fold") (EApp (EVar "nameHeadVar") (EVar "scratch"))) (EListLit)) (EVar "cells"))) (DoLet false false (PVar "names") (EApp (EApp (EApp (EApp (EVar "headNames") (EVar "walk")) (EVar "args")) (EApp (EApp (EVar "map") (ELam ((PVar "cell")) (ETuple (EApp (EVar "tyvarId") (EVar "cell")) (EApp (EApp (EVar "cohApply") (EVar "scratch")) (EApp (EVar "TVar") (EVar "cell")))))) (EVar "cells"))) (EVar "bare"))) (DoExpr (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EVar "substMono") (EVar "gctx")) (EFieldAccess (EVar "names") "hnTypes")) (EFieldAccess (EVar "names") "hnRows")) (EFieldAccess (EVar "names") "hnAuths"))) (EVar "monos")))))
(DTypeSig false "nameHeadVar" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))) (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono")))))))
(DFunDef false "nameHeadVar" ((PVar "scratch") (PVar "named") (PVar "cell")) (EMatch (EApp (EApp (EVar "cohApply") (EVar "scratch")) (EApp (EVar "TVar") (EVar "cell"))) (arm (PCon "TVar" (PVar "head")) ((GBool (EApp (EVar "isNone") (EApp (EApp (EVar "lookupAssocI") (EApp (EVar "tyvarId") (EVar "head"))) (EVar "named"))))) (EBinOp "::" (ETuple (EApp (EVar "tyvarId") (EVar "head")) (EApp (EVar "TVar") (EVar "cell"))) (EVar "named"))) (arm PWild () (EVar "named"))))
(DData Private "HeadNames" () ((variant "HeadNames" (ConNamed (field "hnTypes" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono")))) (field "hnRows" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar"))))) (field "hnAuths" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority"))))))) ())
(DTypeSig false "headNames" (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))) (TyCon "HeadNames"))))))
(DFunDef false "headNames" ((PVar "walk") (PVar "args") (PVar "reached") (PVar "bare")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "idSetOf") (EApp (EApp (EVar "flatMap") (EVar "monoTyvarIds")) (EVar "args"))) (EVar "IdMap.empty"))) (DoLet false false (PVar "ownRows") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "ids") (PVar "arg")) (EApp (EApp (EVar "effectRoots") (EVar "arg")) (EVar "ids")))) (EVar "IdMap.empty")) (EVar "args"))) (DoLet false false (PVar "ownAuths") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "ids") (PVar "arg")) (EApp (EApp (EVar "authRoots") (EVar "arg")) (EVar "ids")))) (EVar "IdMap.empty")) (EVar "args"))) (DoLet false true (PVar "named") (ELam ((PVar "names")) (ELam ((PVar "id")) (EApp (EVar "isSome") (EApp (EApp (EVar "lookupAssocI") (EVar "id")) (EVar "names")))))) (DoLet false true (PVar "nameAt") (ELam ((PVar "at")) (ELam ((PVar "kind")) (ELam ((PVar "place")) (ELam ((PVar "fresh")) (EApp (EApp (EApp (EVar "walkName") (EVar "walk")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "at")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "place")))) (ELit (LString "")))) (EVar "fresh"))))))) (DoLet false true (PVar "typeName") (ELam ((PVar "at")) (ELam ((PVar "names")) (ELam ((PTuple (PVar "place") (PVar "cell"))) (EBlock (DoLet false false (PVar "id") (EApp (EVar "tyvarId") (EVar "cell"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "own")) (EApp (EApp (EVar "named") (EVar "names")) (EVar "id"))) (EVar "names") (EBinOp "::" (ETuple (EVar "id") (EApp (EApp (EApp (EApp (EVar "nameAt") (EVar "at")) (ELit (LString "t"))) (EVar "place")) (EApp (EVar "TVar") (EVar "cell")))) (EVar "names"))))))))) (DoLet false true (PVar "rowName") (ELam ((PVar "at")) (ELam ((PVar "names")) (ELam ((PTuple (PVar "place") (PVar "cell"))) (EBlock (DoLet false false (PVar "id") (EApp (EVar "effvarId") (EVar "cell"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "ownRows")) (EApp (EApp (EVar "named") (EVar "names")) (EVar "id"))) (EVar "names") (EMatch (EApp (EApp (EApp (EApp (EVar "nameAt") (EVar "at")) (ELit (LString "r"))) (EVar "place")) (EApp (EVar "TEff") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "cell"))))) (arm (PCon "TEff" (PCon "EffRow" PWild (PCon "Some" (PVar "name")))) () (EBinOp "::" (ETuple (EVar "id") (EVar "name")) (EVar "names"))) (arm PWild () (EVar "names")))))))))) (DoLet false true (PVar "authName") (ELam ((PVar "at")) (ELam ((PVar "names")) (ELam ((PTuple (PVar "place") (PVar "cell"))) (EBlock (DoLet false false (PVar "id") (EApp (EVar "authvarId") (EVar "cell"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "ownAuths")) (EApp (EApp (EVar "named") (EVar "names")) (EVar "id"))) (EVar "names") (EMatch (EApp (EApp (EApp (EApp (EVar "nameAt") (EVar "at")) (ELit (LString "a"))) (EVar "place")) (EApp (EVar "TAuth") (EApp (EVar "AVar") (EVar "cell")))) (arm (PCon "TAuth" (PVar "name")) () (EBinOp "::" (ETuple (EVar "id") (EVar "name")) (EVar "names"))) (arm PWild () (EVar "names")))))))))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "names") (PTuple (PVar "at") (PVar "mono"))) (ERecordCreate "HeadNames" ((fa "hnTypes" (EApp (EApp (EApp (EVar "fold") (EApp (EVar "typeName") (EVar "at"))) (EFieldAccess (EVar "names") "hnTypes")) (EApp (EVar "indexed") (EApp (EVar "monoVarCells") (EVar "mono"))))) (fa "hnRows" (EApp (EApp (EApp (EVar "fold") (EApp (EVar "rowName") (EVar "at"))) (EFieldAccess (EVar "names") "hnRows")) (EApp (EVar "indexed") (EApp (EVar "IdMap.values") (EApp (EApp (EVar "effectCells") (EVar "mono")) (EVar "IdMap.empty")))))) (fa "hnAuths" (EApp (EApp (EApp (EVar "fold") (EApp (EVar "authName") (EVar "at"))) (EFieldAccess (EVar "names") "hnAuths")) (EApp (EVar "indexed") (EApp (EVar "IdMap.values") (EApp (EApp (EVar "authCellsIn") (EVar "mono")) (EVar "IdMap.empty")))))))))) (ERecordCreate "HeadNames" ((fa "hnTypes" (EVar "bare")) (fa "hnRows" (EListLit)) (fa "hnAuths" (EListLit))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EVar "isBareTyvarMono") (EApp (EVar "snd") (EVar "r")))))) (EVar "reached"))))))
(DTypeSig false "walkName" (TyFun (TyCon "ReqWalk") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "walkName" ((PVar "walk") (PVar "key") (PVar "fresh")) (EBlock (DoLet false false (PVar "names") (EFieldAccess (EApp (EVar "reqWalkMemo") (EVar "walk")) "wmNames")) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "names") "value")) (arm (PCon "Some" (PVar "name")) () (EVar "name")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "names")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "fresh")) (EFieldAccess (EVar "names") "value")))) (DoExpr (EVar "fresh"))))))))
(DTypeSig false "isImplRow" (TyFun (TyCon "ImplRow") (TyFun (TyCon "ImplRow") (TyCon "Bool"))))
(DFunDef false "isImplRow" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "ieRowOrd") (EVar "a")) (EApp (EVar "ieRowOrd") (EVar "b"))) (EBinOp "==" (EApp (EVar "instRefSeq") (EApp (EVar "ieRowInst") (EVar "a"))) (EApp (EVar "instRefSeq") (EApp (EVar "ieRowInst") (EVar "b"))))))
(DTypeSig false "holdReachedRow" (TyFun (TyCon "Below") (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyFun (TyCon "ImplRow") (TyCon "Unit")))))))))))
(DFunDef false "holdReachedRow" ((PCon "AndSupers") (PVar "sx") (PVar "univ") (PVar "walk") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope") (PVar "row")) (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EFieldAccess (EVar "sx") "sxModule")) (EVar "loc")) (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EVar "iface")) (EVar "args"))) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "next")) ((GBool (EApp (EApp (EApp (EVar "walkGoalJudged") (EVar "next")) (EVar "iface")) (EVar "args")))) (ELit LUnit)) (arm (PCon "Some" (PVar "next")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "holdRowContext") (EVar "sx")) (EVar "univ")) (EVar "next")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope")) (EVar "row"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkSuperGoalReqs") (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope"))) (DoExpr (EApp (EApp (EApp (EVar "noteWalkGoalJudged") (EVar "next")) (EVar "iface")) (EVar "args")))))))
(DFunDef false "holdReachedRow" ((PCon "ContextOnly") (PVar "sx") (PVar "univ") (PVar "walk") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope") (PVar "row")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "holdRowContext") (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope")) (EVar "row")))
(DTypeSig false "holdRowContext" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyFun (TyCon "ImplRow") (TyCon "Unit"))))))))))
(DFunDef false "holdRowContext" ((PVar "sx") (PVar "univ") (PVar "entered") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope") (PCon "ImplRow" PWild PWild PWild (PVar "tys") (PVar "reqs") PWild PWild)) (EBlock (DoLet false false (PVar "at") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "heldRowReqs") (EVar "JudgesHead")) (EVar "at")) (EVar "iface")) (EVar "tys")) (EVar "reqs")) (EVar "args")) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "held"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkReqObligations") (EVar "sx")) (EVar "univ")) (EVar "entered")) (EVar "loc")) (EVar "scope")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "reqToObligation") (EFieldAccess (EVar "sx") "sxModule")) (EVar "subst"))) (EVar "held")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "reportHeadDiffers") (EVar "at")) (EVar "iface")) (EVar "tys")) (EVar "args")))))))
(DTypeSig true "holdDeferredGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "holdDeferredGoals" ((PVar "mctx") (PVar "univ") (PVar "obls")) (EApp (EApp (EVar "each") (ELam ((PVar "o")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkOneCallObligation") (EVar "mctx")) (EVar "True")) (EVar "univ")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))) (EFieldAccess (EVar "o") "loc")) (EFieldAccess (EVar "o") "uoScope")))) (EVar "obls")))
(DTypeSig false "checkUngivenReq" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))))
(DFunDef false "checkUngivenReq" ((PVar "sx") (PVar "univ") (PVar "walk") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EIf (EApp (EApp (EApp (EVar "implMatchesU") (EVar "univ")) (EVar "iface")) (EVar "args")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkNestedReqs") (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope")) (EIf (EApp (EApp (EApp (EApp (EVar "goalDefersOpenWorld") (EFieldAccess (EVar "sx") "sxModule")) (EVar "scope")) (EVar "iface")) (EVar "args")) (ELit LUnit) (EIf (EApp (EApp (EVar "any") (EApp (EVar "isPoisoned") (EFieldAccess (EVar "sx") "sxModule"))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (ELit LUnit) (EIf (EApp (EApp (EApp (EApp (EVar "goalIsAmbiguous") (EFieldAccess (EVar "sx") "sxModule")) (EVar "iface")) (EVar "args")) (EVar "scope")) (EApp (EApp (EApp (EApp (EApp (EVar "reportRefusedGoal") (EFieldAccess (EVar "sx") "sxModule")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "pushNoImplError") (EFieldAccess (EVar "sx") "sxModule")) (EVar "iface")) (EVar "loc")) (EVar "args")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "numUnimplementableHead" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "numUnimplementableHead" ((PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EApp (EVar "isBareTyvarMono") (EApp (EVar "spineHeadMono") (EApp (EApp (EVar "TApp") (EVar "a")) (EVar "b"))))) (arm PWild () (EVar "False"))))
(DTypeSig false "reportNumOrNoImpl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit"))))))
(DFunDef false "reportNumOrNoImpl" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "loc")) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "Num"))) (EApp (EApp (EVar "numlitReframeLoc") (EVar "mctx")) (EVar "loc"))) (EApp (EApp (EApp (EVar "numlitMismatchPush") (EVar "mctx")) (EVar "args")) (EVar "loc")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "pushNoImplError") (EVar "mctx")) (EVar "iface")) (EVar "loc")) (EVar "args")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "numlitMismatchPush" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))
(DFunDef false "numlitMismatchPush" ((PVar "mctx") (PVar "args") (PVar "loc")) (EBlock (DoLet false false (PVar "hint") (EApp (EApp (EApp (EVar "numlitMismatchHint") (EVar "mctx")) (EVar "loc")) (EVar "args"))) (DoLet false false (PVar "msg") (EApp (EApp (EApp (EVar "numlitMismatchMsg") (EVar "mctx")) (EVar "loc")) (EVar "args"))) (DoExpr (EMatch (EApp (EApp (EVar "numlitCtxKind") (EVar "mctx")) (EVar "loc")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TTypeMismatch")) (EVar "loc")) (EVar "msg"))) (arm (PCon "Some" (PCon "JoinAppend")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TTypeMismatch")) (EVar "loc")) (EVar "msg")) (EVar "hint")) (EVar "None"))) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpOnceAt") (EVar "mctx")) (EVar "TTypeMismatch")) (EVar "loc")) (EVar "msg")) (EVar "hint")))))))
(DTypeSig false "numlitReframeLoc" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Bool"))))
(DFunDef false "numlitReframeLoc" ((PVar "mctx") (PCon "Some" (PVar "l"))) (EBinOp "&&" (EApp (EApp (EVar "anyList") (ELam ((PVar "p")) (EApp (EApp (EVar "locEq") (EApp (EVar "snd") (EVar "p"))) (EVar "l")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitVarLocs") "value")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "ol")) (EApp (EApp (EVar "locEq") (EVar "ol")) (EVar "l")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitOpLocs") "value")))))
(DFunDef false "numlitReframeLoc" ((PVar "_mctx") (PCon "None")) (EVar "False"))
(DTypeSig false "numlitMismatchMsg" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))
(DFunDef false "numlitMismatchMsg" ((PVar "mctx") (PVar "loc") (PVar "args0")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "typesHere") (EVar "mctx")) (EApp (EApp (EVar "map") (EVar "unqualified")) (EVar "args0")))) (DoExpr (EMatch (EApp (EApp (EVar "numlitCtxKind") (EVar "mctx")) (EVar "loc")) (arm (PCon "Some" (PCon "JoinIf")) () (EBinOp "++" (EBinOp "++" (ELit (LString "`if` branches have different types: Int vs ")) (EApp (EVar "$core.display") (EApp (EVar "ppMonosShared") (EVar "args")))) (ELit (LString "")))) (arm (PCon "Some" (PCon "JoinList")) () (EBinOp "++" (EBinOp "++" (ELit (LString "list elements have different types: Int vs ")) (EApp (EVar "$core.display") (EApp (EVar "ppMonosShared") (EVar "args")))) (ELit (LString "")))) (arm (PCon "Some" (PCon "JoinCons")) () (EBinOp "++" (EBinOp "++" (ELit (LString "`::` head is Int but the list holds ")) (EApp (EVar "$core.display") (EApp (EVar "ppMonosShared") (EVar "args")))) (ELit (LString "")))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "type mismatch: Int literal vs ")) (EApp (EVar "$core.display") (EApp (EVar "ppMonosShared") (EVar "args")))) (ELit (LString ""))))))))
(DTypeSig false "numlitMismatchHint" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))
(DFunDef false "numlitMismatchHint" ((PVar "mctx") (PVar "loc") (PVar "args")) (EMatch (EApp (EApp (EVar "numlitCtxKind") (EVar "mctx")) (EVar "loc")) (arm (PCon "Some" (PCon "JoinElselessIf")) () (EVar "elselessIfHelp")) (arm (PCon "Some" (PCon "JoinAppend")) ((GBool (EApp (EApp (EVar "any") (EApp (EVar "appendsNumber") (EApp (EVar "tconBuiltin") (ELit (LString "Int"))))) (EVar "args")))) (EVar "interpolateHelp")) (arm PWild () (ELit (LString "")))))
(DTypeSig false "numlitCtxKind" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "JoinContext")))))
(DFunDef false "numlitCtxKind" ((PVar "mctx") (PCon "Some" (PVar "l"))) (EApp (EApp (EVar "IdMap.get") (EApp (EVar "locSpanKey") (EVar "l"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitCtxTags") "value")))
(DFunDef false "numlitCtxKind" ((PVar "_mctx") (PCon "None")) (EVar "None"))
(DTypeSig true "dispatchMonosOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "dispatchMonosOf" ((PVar "typarams") (PVar "mty") (PVar "occ")) (EApp (EApp (EApp (EApp (EVar "occurrenceDispatchMonos") (EVar "typarams")) (EVar "mty")) (EVar "occ")) (EListLit)))
(DTypeSig true "goalResiduals" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))) (TyFun (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))))))
(DFunDef false "goalResiduals" ((PVar "sx") (PVar "walk0") (PVar "headIds") (PVar "given") (PVar "reported") (PVar "iface0") (PVar "args0")) (ELetGroup ((lgb "go" (clause ((PVar "walk") (PVar "iface") (PVar "args")) (EIf (EApp (EApp (EVar "given") (EVar "iface")) (EVar "args")) (EListLit) (EIf (EApp (EVar "not") (EApp (EVar "anyConcreteHead") (EVar "args"))) (EApp (EApp (EVar "unreported") (EVar "iface")) (EVar "args")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EFieldAccess (EVar "sx") "sxModule")) (EFieldAccess (EVar "sx") "sxSite")) (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EVar "iface")) (EVar "args"))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "next")) () (EApp (EApp (EApp (EApp (EApp (EVar "solvedOnWalk") (EFieldAccess (EVar "sx") "sxModule")) (EVar "next")) (EVar "iface")) (EVar "args")) (ELam (PWild) (EBlock (DoLet false false (PVar "univ") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "residualUnivRef") "value")) (DoLet false false (PVar "cells") (EApp (EApp (EVar "sigCellsOf") (EVar "headIds")) (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args")))) (DoLet false false (PVar "toRigid") (EApp (EApp (EVar "sigRigidBindings") (EVar "headIds")) (EVar "cells"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "findMatchingImplReqsU") (EVar "ReadsHead")) (EVar "sx")) (EVar "univ")) (EVar "iface")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "toRigid")) (EListLit)) (EListLit))) (EVar "args"))) (arm (PCon "None") () (EApp (EApp (EVar "unreported") (EVar "iface")) (EVar "args"))) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "reqs"))) () (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EApp (EApp (EApp (EVar "go") (EVar "next")) (EApp (EVar "fst") (EVar "r"))) (EApp (EApp (EVar "map") (EApp (EVar "unrigidSig") (EVar "cells"))) (EApp (EVar "snd") (EVar "r")))))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "reqToObligation") (EFieldAccess (EVar "sx") "sxModule")) (EVar "subst"))) (EVar "reqs")))) (DoExpr (EApp (EApp (EApp (EVar "superCarriedResiduals") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "own")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "e")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "g")) (EApp (EApp (EApp (EVar "go") (EFieldAccess (EVar "e") "sgWalk")) (EApp (EVar "fst") (EVar "g"))) (EApp (EVar "snd") (EVar "g"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EApp (EVar "rigidHeadInstanceContext") (EVar "sx")) (EVar "headIds")) (EFieldAccess (EVar "e") "sgIface")) (EFieldAccess (EVar "e") "sgArgs")))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EApp (EVar "given") (EFieldAccess (EVar "e") "sgIface")) (EFieldAccess (EVar "e") "sgArgs"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "superGoalsEntered") (EFieldAccess (EVar "sx") "sxModule")) (EVar "univ")) (EVar "walk")) (EFieldAccess (EVar "sx") "sxSite")) (EVar "own")) (EVar "iface")) (EVar "args"))))))))))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (lgb "unreported" (clause ((PVar "iface") (PVar "args")) (EIf (EApp (EApp (EVar "reported") (EVar "iface")) (EVar "args")) (EListLit) (EListLit (ETuple (EVar "iface") (EVar "args"))))))) (EApp (EApp (EApp (EVar "go") (EVar "walk0")) (EVar "iface0")) (EVar "args0"))))
(DTypeSig true "registerImplRequires" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyFun (TyApp (TyCon "List") (TyCon "ScopedImplMethod")) (TyCon "Unit"))))))))))
(DFunDef false "registerImplRequires" ((PVar "mctx") (PVar "ce") (PVar "cur") (PVar "iface") (PVar "headSig") (PVar "implTvMap") (PVar "reqs") (PVar "l0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "scoped") (PVar "rest"))) (EBlock (DoLet false false (PVar "mname") (EApp (EVar "implMethodName") (EFieldAccess (EVar "scoped") "simMethod"))) (DoLet false false (PVar "methodArity") (EApp (EApp (EApp (EApp (EApp (EVar "methodDictArityInClassEnv") (EVar "mctx")) (EVar "ce")) (EVar "cur")) (EVar "iface")) (EVar "mname"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerReqSlots") (EVar "mctx")) (EFieldAccess (EVar "scoped") "simScope")) (EVar "headSig")) (EVar "implTvMap")) (EVar "methodArity")) (EVar "reqs"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "l0"))))
(DTypeSig false "methodDictArityInClassEnv" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyCon "Int")))))))
(DFunDef false "methodDictArityInClassEnv" ((PVar "mctx") (PVar "ce") (PVar "cur") (PVar "iface") (PVar "method")) (EMatch (EApp (EApp (EApp (EApp (EVar "ceMethodTyAt") (EVar "iface")) (EVar "method")) (EVar "cur")) (EVar "ce")) (arm (PCon "Some" (PTuple PWild (PVar "ty") PWild)) () (EApp (EVar "listLen") (EApp (EVar "methodLevelConstraints") (EVar "ty")))) (arm (PCon "None") () (EApp (EApp (EVar "methodDictArityOf") (EVar "mctx")) (EApp (EApp (EVar "methodSlotKey") (EVar "iface")) (EVar "method"))))))
(DTypeSig false "registerReqSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyCon "Unit"))))))))
(DFunDef false "registerReqSlots" ((PVar "mctx") (PVar "scope") (PVar "headSig") (PVar "implTvMap") (PVar "base") (PVar "reqs")) (EApp (EApp (EApp (EApp (EVar "registerSlotPredGivens") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "scope")) (EVar "base")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "requireSlot") (EVar "mctx")) (EVar "headSig")) (EVar "implTvMap"))) (EVar "reqs"))))
(DTypeSig false "requireSlot" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Require") (TyCon "PredicateSlot"))))))
(DFunDef false "requireSlot" ((PVar "mctx") (PVar "headSig") (PVar "implTvMap") (PRec "Require" ((rf "requireHead" (PVar "name")) (rf "requireArgs" (PVar "rargs")) (rf "requireOrigin" (PVar "origin"))) false)) (EApp (EApp (EVar "knownPredicateSlot") (ERecordCreate "IfaceRef" ((fa "irName" (EVar "name")) (fa "irOrigin" (EVar "origin"))))) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "headSig")) (EVar "implTvMap"))) (EVar "rargs"))))
(DTypeSig true "callPredOf" (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "callPredOf" ((PTuple (PVar "iface") (PVar "monos") (PVar "loc"))) (EIf (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString ""))) (EListLit) (EIf (EVar "otherwise") (EListLit (ETuple (EVar "iface") (EVar "monos") (EVar "loc"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "registerConstraintRegs" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyCon "Unit"))))
(DFunDef false "registerConstraintRegs" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "registerConstraintRegs" ((PVar "mctx") (PCons (PVar "reg") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "registerMember") (EVar "mctx")) (EFieldAccess (EVar "reg") "crName")) (EFieldAccess (EVar "reg") "crScope")) (EFieldAccess (EVar "reg") "crIfaceMonos")) (EFieldAccess (EVar "reg") "crArgVecs"))) (DoExpr (EApp (EApp (EVar "registerConstraintRegs") (EVar "mctx")) (EVar "rest")))))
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
(DFunDef false "writtenPredicateSlots" ((PCons (PTuple (PVar "iface") (PVar "monos")) (PVar "rest")) (PVar "argVecs")) (EBlock (DoLet false false (PTuple (PVar "args") (PVar "argRest")) (EMatch (EVar "argVecs") (arm (PList) () (ETuple (EVar "PSArgsUnknown") (EListLit))) (arm (PCons (PVar "v") (PVar "vs")) () (ETuple (EApp (EVar "PSArgsKnown") (EVar "v")) (EVar "vs"))))) (DoLet false false (PVar "ids") (EApp (EVar "abstractSlotIds") (EVar "monos"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "monos")) (EApp (EVar "isEmptyL") (EVar "ids"))) (EApp (EApp (EVar "writtenPredicateSlots") (EVar "rest")) (EVar "argRest")) (EBinOp "::" (ERecordCreate "PredicateSlot" ((fa "psIface" (EVar "iface")) (fa "psArgs" (EVar "args")) (fa "psBoundIds" (EVar "ids")))) (EApp (EApp (EVar "writtenPredicateSlots") (EVar "rest")) (EVar "argRest")))))))
(DTypeSig true "registerInferredConstraints" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "ScopedScheme")) (TyCon "Unit"))))))
(DFunDef false "registerInferredConstraints" ((PVar "mctx") (PVar "callObls") (PVar "addedObls") (PVar "xs0")) (ELetGroup ((lgb "predsOver" (clause () (EApp (EApp (EApp (EVar "goalPredsOver") (EVar "mctx")) (EVar "callObls")) (EVar "addedObls")))) (lgb "slotsOver" (clause () (EApp (EVar "oncePerVars") (ELam ((PVar "boundIds")) (EBlock (DoLet false false (PVar "preds") (EApp (EVar "predsOver") (EVar "boundIds"))) (DoExpr (EApp (EVar "inferredPredicateSlots") (EBinOp "++" (EApp (EApp (EVar "directInferredPreds") (EVar "boundIds")) (EVar "preds")) (EApp (EApp (EApp (EVar "residualInferredPreds") (EVar "mctx")) (EVar "boundIds")) (EVar "preds")))))))))) (lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "scoped") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "maybeInferConstraint") (EVar "mctx")) (EVar "slotsOver")) (EFieldAccess (EVar "scoped") "ssName")) (EFieldAccess (EVar "scoped") "ssScope")) (EFieldAccess (EVar "scoped") "ssScheme"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "maybeInferConstraint" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Scheme") (TyCon "Unit")))))))
(DFunDef false "maybeInferConstraint" ((PVar "mctx") (PVar "slotsOver") (PVar "m") (PVar "scope") (PVar "sch")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "m")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "dictEligibleSetRef") "value"))) (ELit LUnit) (EIf (EApp (EApp (EVar "omHasKey") (EVar "m")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigNameSetRef") "value")) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "registerInferredFor") (EVar "mctx")) (EVar "m")) (EVar "scope")) (EApp (EVar "slotsOver") (EApp (EVar "schemeIds") (EVar "sch")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "goalPredsOver" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))))))))
(DFunDef false "goalPredsOver" ((PVar "mctx") (PVar "callObls") (PVar "addedObls")) (EBlock (DoLet false false (PVar "preds") (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EVar "oblPredOf") (EFieldAccess (EVar "mctx") "mcGraph"))) (EVar "addedObls")) (EApp (EApp (EVar "flatMap") (EVar "callPredOf")) (EVar "callObls")))) (DoLet false false (PVar "asked") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "filed") (EApp (EVar "Ref") (EVar "None"))) (DoExpr (ELam ((PVar "ids")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "asked")) (EBinOp "+" (EFieldAccess (EVar "asked") "value") (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "<=" (EFieldAccess (EVar "asked") "value") (EVar "wholeReads")) (EVar "preds") (EBlock (DoLet false false (PVar "byVar") (EMatch (EFieldAccess (EVar "filed") "value") (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "new") (EApp (EVar "predsByVar") (EApp (EVar "distinctVarPreds") (EVar "preds")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "filed")) (EApp (EVar "Some") (EVar "new")))) (DoExpr (EVar "new")))))) (DoExpr (EApp (EApp (EVar "predsAbout") (EVar "byVar")) (EVar "ids")))))))))))
(DTypeSig false "wholeReads" (TyCon "Int"))
(DFunDef false "wholeReads" () (ELit (LInt 8)))
(DTypeSig false "predsAbout" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc"))))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "predsAbout" ((PVar "byVar") (PVar "ids")) (EApp (EVar "IdMap.values") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "id")) (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "byVar")) (arm (PCon "Some" (PVar "mentioning")) () (EApp (EApp (EApp (EVar "IdMap.foldWithKey") (ELam ((PVar "m") (PVar "place") (PVar "p")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "place")) (EVar "p")) (EVar "m")))) (EVar "acc")) (EVar "mentioning"))) (arm (PCon "None") () (EVar "acc"))))) (EVar "IdMap.empty")) (EBinOp "::" (EVar "noVarKey") (EVar "ids")))))
(DTypeSig false "distinctVarPreds" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "distinctVarPreds" ((PVar "preds")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PAs "p" (PTuple (PVar "iface") (PVar "args") PWild)) (PVar "rest"))) (EMatch (EApp (EVar "bareVarIds") (EVar "args")) (arm (PCon "None") () (EBinOp "::" (EVar "p") (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")))) (arm (PCon "Some" (PList)) () (EBinOp "::" (EVar "p") (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")))) (arm (PCon "Some" (PAs "ids" (PCons (PVar "lead") PWild))) () (EBlock (DoLet false false (PVar "key") (EApp (EVar "oblIfaceKey") (EVar "iface"))) (DoLet false false (PVar "known") (EApp (EApp (EVar "optionOr") (EVar "IdMap.empty")) (EApp (EApp (EVar "IdMap.get") (EVar "lead")) (EVar "seen")))) (DoLet false false (PVar "same") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "Map.get") (EVar "ids")) (EVar "known")))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (EApp (EVar "tabKeyEq") (EVar "key"))) (EVar "same")) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")) (EBinOp "::" (EVar "p") (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "lead")) (EApp (EApp (EApp (EVar "Map.insert") (EVar "ids")) (EBinOp "::" (EVar "key") (EVar "same"))) (EVar "known"))) (EVar "seen"))) (EVar "rest"))))))))))) (EApp (EApp (EVar "go") (EVar "IdMap.empty")) (EVar "preds"))))
(DTypeSig false "bareVarIds" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "bareVarIds" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "bareVarIds" ((PCons (PVar "arg") (PVar "rest"))) (EMatch (EApp (EVar "normalize") (EVar "arg")) (arm (PCon "TVar" (PVar "cell")) () (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EApp (EVar "tyvarId") (EVar "cell")) (EVar "$sec$s")))) (EApp (EVar "bareVarIds") (EVar "rest")))) (arm PWild () (EVar "None"))))
(DTypeSig false "noVarKey" (TyCon "Int"))
(DFunDef false "noVarKey" () (EUnOp "-" (ELit (LInt 1))))
(DTypeSig false "predsByVar" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "predsByVar" ((PVar "preds")) (ELetGroup ((lgb "filed" (clause ((PVar "byVar") (PTuple (PVar "place") (PAs "p" (PTuple PWild (PVar "args") PWild)))) (EBlock (DoLet false false (PVar "ids") (EIf (EApp (EVar "isEmptyL") (EVar "args")) (EListLit (EVar "noVarKey")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "id")) (EBlock (DoLet false false (PVar "known") (EApp (EApp (EVar "optionOr") (EVar "IdMap.empty")) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "m")))) (DoExpr (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "place")) (EVar "p")) (EVar "known"))) (EVar "m")))))) (EVar "byVar")) (EVar "ids"))))))) (EApp (EApp (EApp (EVar "fold") (EVar "filed")) (EVar "IdMap.empty")) (EApp (EVar "indexed") (EVar "preds")))))
(DTypeSig true "oblPredOf" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "oblPredOf" ((PVar "gctx") (PVar "o")) (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpMethodOcc" (PVar "typarams") (PVar "mty") (PVar "occ") (PVar "omitted")) () (EMatch (EApp (EApp (EApp (EApp (EVar "occurrenceDispatchMonos") (EVar "typarams")) (EVar "mty")) (EVar "occ")) (EVar "omitted")) (arm (PList) () (EListLit)) (arm (PVar "ds") () (EListLit (ETuple (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") (EVar "ds") (EFieldAccess (EVar "o") "loc")))))) (arm (PCon "OpExactReturn" (PVar "request")) () (EMatch (EApp (EApp (EVar "methodReturnArgs") (EVar "gctx")) (EVar "request")) (arm (PCon "Some" (PVar "ds")) () (EMatch (EVar "ds") (arm (PList) () (EListLit)) (arm PWild () (EListLit (ETuple (EFieldAccess (EVar "request") "mrrIface") (EVar "ds") (EFieldAccess (EVar "request") "mrrLoc")))))) (arm (PCon "None") () (EListLit)))) (arm (PCon "OpProjected") () (EListLit)) (arm (PCon "OpNumLit" PWild) () (EMatch (EFieldAccess (EFieldAccess (EVar "o") "pred") "args") (arm (PList) () (EListLit)) (arm (PVar "ds") () (EListLit (ETuple (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") (EVar "ds") (EFieldAccess (EVar "o") "loc"))))))))
(DTypeSig true "residualBoundPreds" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Mono")))))))))))
(DFunDef false "residualBoundPreds" ((PVar "sx") (PVar "generalizing") (PVar "boundIds") (PVar "iface") (PVar "ds") (PVar "loc")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "boundTyvarIds") (EVar "boundIds")) (EVar "ds"))) (EListLit) (EIf (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "i")) (EApp (EApp (EVar "elem") (EVar "i")) (EVar "boundIds")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "ds")))) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "chosen") (EIf (EVar "generalizing") (EVar "boundIds") (EListLit))) (DoLet false false (PVar "preds") (EApp (EApp (EApp (EApp (EApp (EVar "residualPredsOf") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (EVar "chosen")) (EApp (EVar "reqWalkStart") (ELit LUnit))) (EVar "iface")) (EVar "ds"))) (DoExpr (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "keepBoundResidualPred") (EFieldAccess (EVar "sx") "sxModule")) (EVar "boundIds"))) (EVar "preds")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "keepBoundResidualPred" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "keepBoundResidualPred" ((PVar "mctx") (PVar "boundIds") (PTuple (PVar "iface") (PVar "args"))) (EMatch (EApp (EApp (EVar "boundTyvarIds") (EVar "boundIds")) (EVar "args")) (arm (PCon "Some" (PVar "ids")) () (EListLit (ETuple (EVar "iface") (EVar "ids") (EVar "args")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "residualMixedPred") (EVar "mctx")) (EVar "boundIds")) (EVar "iface")) (EVar "args")))))
(DTypeSig false "residualMixedPred" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Mono")))))))))
(DFunDef false "residualMixedPred" ((PVar "mctx") (PVar "boundIds") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EVar "flatMap") (EApp (EVar "declaredOblArgId") (EVar "boundIds"))) (EVar "args"))) (DoLet false false (PVar "declared") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (DoLet false false (PVar "foreign") (ELam ((PVar "i")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "boundIds"))) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "declared"))))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "ids")) (EApp (EApp (EVar "anyList") (EVar "foreign")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EListLit) (EListLit (ETuple (EVar "iface") (EVar "ids") (EVar "args")))))))
(DTypeSig false "residualPredsOf" (TyFun (TyCon "SiteCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))))
(DFunDef false "residualPredsOf" ((PVar "sx") (PVar "chosen") (PVar "walk0") (PVar "iface0") (PVar "args0")) (ELetGroup ((lgb "go" (clause ((PVar "walk") (PVar "iface") (PVar "args")) (EIf (EApp (EVar "not") (EApp (EVar "anyConcreteHead") (EVar "args"))) (EListLit (ETuple (EVar "iface") (EVar "args"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EFieldAccess (EVar "sx") "sxModule")) (EFieldAccess (EVar "sx") "sxSite")) (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EVar "iface")) (EVar "args"))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "next")) () (EApp (EApp (EApp (EApp (EApp (EVar "solvedOnWalk") (EFieldAccess (EVar "sx") "sxModule")) (EVar "next")) (EVar "iface")) (EVar "args")) (ELam (PWild) (EBlock (DoLet false false (PVar "univ") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "residualUnivRef") "value")) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "findMatchingImplReqsU") (EVar "ReadsHead")) (EVar "sx")) (EVar "univ")) (EVar "iface")) (EVar "args")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "unroutedResidual") (EVar "sx")) (EVar "iface")) (EVar "args"))) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "reqs"))) () (EIf (EApp (EVar "not") (EApp (EApp (EApp (EApp (EApp (EVar "residualSelectionStable") (EFieldAccess (EVar "sx") "sxModule")) (EVar "chosen")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "reqToObligation") (EFieldAccess (EVar "sx") "sxModule")) (EVar "subst"))) (EVar "reqs"))) (EVar "iface")) (EVar "args"))) (EListLit (ETuple (EVar "iface") (EVar "args"))) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EApp (EApp (EApp (EVar "go") (EVar "next")) (EApp (EVar "fst") (EVar "r"))) (EApp (EVar "snd") (EVar "r"))))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "reqToObligation") (EFieldAccess (EVar "sx") "sxModule")) (EVar "subst"))) (EVar "reqs")))) (DoExpr (EApp (EApp (EApp (EVar "superCarriedResiduals") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "own")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "e")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EApp (EApp (EApp (EVar "go") (EFieldAccess (EVar "e") "sgWalk")) (EApp (EVar "fst") (EVar "r"))) (EApp (EVar "snd") (EVar "r"))))) (EApp (EApp (EApp (EApp (EApp (EVar "reqObligationsFor") (EVar "ReadsHead")) (EVar "sx")) (EVar "univ")) (EFieldAccess (EVar "e") "sgIface")) (EFieldAccess (EVar "e") "sgArgs"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "superGoalsEntered") (EFieldAccess (EVar "sx") "sxModule")) (EVar "univ")) (EVar "walk")) (EFieldAccess (EVar "sx") "sxSite")) (EVar "own")) (EVar "iface")) (EVar "args"))))))))))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EApp (EVar "go") (EVar "walk0")) (EVar "iface0")) (EVar "args0"))))
(DTypeSig false "unroutedResidual" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "unroutedResidual" ((PVar "sx") (PVar "iface") (PVar "args")) (EIf (EApp (EApp (EApp (EVar "residualRefutableNow") (EFieldAccess (EVar "sx") "sxModule")) (EVar "iface")) (EVar "args")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushNoImplError") (EFieldAccess (EVar "sx") "sxModule")) (EVar "iface")) (EFieldAccess (EVar "sx") "sxSite")) (EVar "args"))) (DoExpr (EListLit))) (EIf (EVar "otherwise") (EListLit (ETuple (EVar "iface") (EVar "args"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "residualRefutableNow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "residualRefutableNow" ((PVar "mctx") (PVar "iface") (PVar "args")) (EMatch (EApp (EVar "goalHeadCon") (EVar "args")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "hk")) () (EBinOp "&&" (EApp (EVar "monoVectorClosed") (EVar "args")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "ieHeadCandidateExists") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef") "value")) (EVar "iface")) (EVar "hk")))))))
(DTypeSig false "requiresDepthMsg" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String"))))
(DFunDef false "requiresDepthMsg" ((PVar "iface") (PVar "args")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot resolve this constraint: following the `requires` clauses of the matching impls still needed `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "iface") "irName"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "ppPredArgsShared") (EVar "args")))) (ELit (LString "` after "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "requiresNonShrinkingFuel")))) (ELit (LString " steps that did not make the goal smaller, the limit; make the `requires` of the impls in this chain smaller than their heads, or add a direct `impl "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "iface") "irName"))) (ELit (LString " ...` for one of the types in the chain"))))
(DTypeSig false "requiresCycleMsg" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))))
(DFunDef false "requiresCycleMsg" ((PVar "mctx") (PVar "parentIface") (PVar "parentArgs") (PVar "iface") (PVar "repeated")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "typesHere") (EVar "mctx")) (EVar "repeated"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot resolve this constraint: the `requires` of ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "requiringImplLabel") (EVar "mctx")) (EVar "parentIface")) (EVar "parentArgs")))) (ELit (LString " asks for `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "iface") "irName"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "ppPredArgsShared") (EVar "args")))) (ELit (LString "`, which this chain of `requires` is already resolving, so it never ends; change that `requires` clause so it does not lead back to a goal it resolves"))))))
(DTypeSig false "requiringImplLabel" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))
(DFunDef false "requiringImplLabel" ((PVar "mctx") (PVar "iface") (PVar "args")) (EMatch (EApp (EApp (EApp (EApp (EVar "ieSelectRowByIface") (EApp (EVar "siteFor") (EVar "mctx"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef") "value")) (EVar "iface")) (EVar "args")) (arm (PCon "Some" (PVar "row")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`impl ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "iface") "irName"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString " "))) (EApp (EApp (EVar "map") (EVar "ppTyAtom")) (EApp (EVar "ieRowTys") (EVar "row")))))) (ELit (LString "`")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "the matching `impl ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "iface") "irName"))) (ELit (LString " ...`"))))))
(DTypeSig false "residualInferredPreds" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "residualInferredPreds" ((PVar "mctx") (PVar "boundIds") (PVar "preds")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "residualInferredPredOf") (EVar "mctx")) (EVar "boundIds"))) (EVar "preds")))
(DTypeSig false "residualInferredPredOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "residualInferredPredOf" ((PVar "mctx") (PVar "boundIds") (PTuple (PVar "iface") (PVar "ds") (PVar "loc"))) (EApp (EApp (EVar "flatMap") (EVar "leadInferredPred")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "residualBoundPreds") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "True")) (EVar "boundIds")) (EVar "iface")) (EVar "ds")) (EVar "loc"))))
(DTypeSig false "directInferredPreds" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "directInferredPreds" ((PVar "boundIds") (PVar "preds")) (EApp (EApp (EVar "flatMap") (EApp (EVar "directInferredPredOf") (EVar "boundIds"))) (EVar "preds")))
(DTypeSig false "directInferredPredOf" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "directInferredPredOf" ((PVar "boundIds") (PTuple (PVar "iface") (PVar "ds") PWild)) (EMatch (EApp (EApp (EVar "boundTyvarIds") (EVar "boundIds")) (EVar "ds")) (arm (PCon "Some" (PVar "ids")) () (EApp (EVar "leadInferredPred") (ETuple (EVar "iface") (EVar "ids") (EVar "ds")))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "leadInferredPred" (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "leadInferredPred" ((PTuple (PVar "iface") (PVar "ids") (PVar "args"))) (EMatch (EVar "ids") (arm (PCons (PVar "id") PWild) () (EListLit (ETuple (EVar "iface") (EVar "id") (EVar "args")))) (arm (PList) () (EListLit))))
(DTypeSig false "registerInferredFor" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyCon "Unit"))))))
(DFunDef false "registerInferredFor" ((PVar "mctx") (PVar "m") (PVar "scope") (PVar "slots")) (EIf (EApp (EVar "isEmptyL") (EVar "slots")) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EApp (EVar "setFunConstraintEntry") (EVar "mctx")) (EVar "m")) (EVar "slots"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerSlotPredGivens") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "scope")) (ELit (LInt 0))) (EVar "slots"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "promotedRef")) (EBinOp "::" (EVar "m") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "promotedRef") "value")))))))
(DTypeSig false "inferredPredicateSlots" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Mono")))) (TyApp (TyCon "List") (TyCon "PredicateSlot"))))
(DFunDef false "inferredPredicateSlots" ((PVar "vecs")) (EApp (EApp (EVar "map") (EApp (EVar "predicateSlotFromExpanded") (EVar "omEmpty"))) (EApp (EVar "dedupSlotVecs") (EApp (EApp (EVar "flatMap") (EVar "inferredPredicatePair")) (EVar "vecs")))))
(DTypeSig false "inferredPredicatePair" (TyFun (TyTuple (TyCon "IfaceRef") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "inferredPredicatePair" ((PTuple (PVar "iface") (PVar "id") (PVar "args"))) (EIf (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString ""))) (EListLit) (EIf (EVar "otherwise") (EListLit (ETuple (ERecordCreate "CSlot" ((fa "csIface" (EVar "iface")) (fa "csId" (EVar "id")))) (EVar "args"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "addFunConstraintDeclared" false) (mem "HeadScope" true) (mem "HeadUse" true) (mem "SigVars" false) (mem "Provenance" true) (mem "PredicateSlotArgs" true) (mem "OblProjection" true) (mem "NumericPredicateTraceStage" true) (mem "NumBoundaryDisposition" true) (mem "MethodReturnTraceStage" true) (mem "GoalReach" true) (mem "GivenProvenance" true) (mem "HeldWrittenGoal" true) (mem "CDeclaredPrefix" true) (mem "BuiltinClass" true) (mem "ArmedGuard" true) (mem "CSlot" true) (mem "JoinContext" true) (mem "LocalAbs" true) (mem "NumGuard" true) (mem "Predicate" true) (mem "PredicateSlot" true) (mem "ReqStep" true) (mem "SiteCtx" true) (mem "SuperGoalEntry" true) (mem "UObligation" true) (mem "ClassEnv" false) (mem "FunSlotTable" false) (mem "funSlotRowsNamed" false) (mem "funSlotTableAfterModule" false) (mem "predicateSlotIndexInsert" false) (mem "predicateSlotIndexOf" false) (mem "predicateSlotIndexOwn" false) (mem "predicateSlotIndexOwnRows" false) (mem "predicateSlotRowWithoutArgs" false) (mem "PredicateSlotSeed" true) (mem "predicateSlotSeed" false) (mem "ConstraintReg" false) (mem "DeclaringBinder" true) (mem "WrittenContext" true) (mem "DynCtx" false) (mem "dynFor" false) (mem "GoalWindow" false) (mem "GraphCtx" false) (mem "ImplRow" true) (mem "ImplUniverse" false) (mem "MethodReturnRequest" false) (mem "MethodReturnResolution" false) (mem "ModuleCtx" false) (mem "NumBoundary" true) (mem "ReqWalk" false) (mem "ScopedImplMethod" false) (mem "ScopedScheme" false) (mem "siteFor" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "authvarId" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" true) (mem "Effvar" false) (mem "effvarId" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "authCellsIn" false) (mem "authRoots" false) (mem "effectCells" false) (mem "effectRoots" false) (mem "locSpanKey" false) (mem "headsUnifier" false) (mem "isUnboundTvar" false) (mem "allConcreteHeads" false) (mem "anyConcreteHead" false) (mem "anyListM" false) (mem "boundTyvarIds" false) (mem "cohApply" false) (mem "concreteHeadVarIds" false) (mem "containsI" false) (mem "declaredOblArgId" false) (mem "dedupI" false) (mem "findTvarInMono" false) (mem "hasOpenRow" false) (mem "headTyconMono" false) (mem "isBareTyvarMono" false) (mem "locEq" false) (mem "matchTyMono" false) (mem "groupArgUnboundIds" false) (mem "monoArgUnboundIds" false) (mem "monoArrowUnboundIds" false) (mem "monoClosed" false) (mem "monoTyvarIds" false) (mem "monoUnboundIds" false) (mem "monoVarCells" false) (mem "monoVectorClosed" false) (mem "oncePerVars" false) (mem "schemeIds" false) (mem "schemeMono" false) (mem "sigCellsOf" false) (mem "sigRigidBindings" false) (mem "spineHeadMono" false) (mem "substMono" false) (mem "tconBuiltin" false) (mem "tyvarId" false) (mem "abstractSlotIds" false) (mem "declaredOblArgOk" false) (mem "oblArgKey" false) (mem "unrigidSig" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "unqualified" false) (mem "ambiguousImplMsg" false) (mem "elselessIfHelp" false) (mem "appendsNumber" false) (mem "interpolateHelp" false) (mem "ordinalWord" false) (mem "sigVarGoalMsg" false) (mem "uncoveredGoalMsg" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "dynAtIfSome" false) (mem "isDeeperThanOwner" false) (mem "renderEvidenceBinder" false) (mem "wLive" false) (mem "wRest" false) (mem "wWindow" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "builtinIfaceRef" false) (mem "ceMethodTyAt" false) (mem "dispatchTyparams" false) (mem "ieHeadCandidateExists" false) (mem "ieRowInst" false) (mem "ieRowOrd" false) (mem "ieRowTys" false) (mem "instRefSeq" false) (mem "methodSlotKey" false) (mem "oblIfaceKey" false) (mem "sameIfaceDecl" false) (mem "superLookup" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "boundaryOwnsOpen" false) (mem "typesHere" false) (mem "ifaceLabelHere" false) (mem "malformedImplAnswers" false) (mem "noteMalformedImplAnswer" false) (mem "pushAmbiguityAt" false) (mem "pushBoundaryAmbiguity" false) (mem "pushNamingIface" false) (mem "pushNoImplError" false) (mem "pushTypeErrorHelpFixAt" false) (mem "pushTypeErrorHelpOnceAt" false) (mem "pushTypeErrorOnceAt" false) (mem "pushTypeErrorOncePerSite" false) (mem "pushUndeterminedNoImpl" false) (mem "writtenIfaceHere" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "freshVar" false) (mem "isPoisoned" false) (mem "lowerOwnedRoot" false) (mem "monoUnboundVarLevels" false) (mem "poisonVars" false) (mem "recordOblAt" false) (mem "unifyIn" false))))
(DUse false (UseGroup ("types" "tc_decls_types") ((mem "fromAstTypeE" false))))
(DUse false (UseGroup ("types" "tc_decls") ((mem "methodDictArityOf" false))))
(DUse false (UseGroup ("types" "tc_solve_givens") ((mem "givensOnChain" false) (mem "knownPredicateSlot" false) (mem "givenAnswers" false) (mem "givenVectorAt" false) (mem "goalGivenAt" false) (mem "slotsGivenWithin" false) (mem "slotStates" false) (mem "predicateSlotKnownArgs" false) (mem "predicateSlotKnownSupers" false) (mem "registerSlotPredGivens" false))))
(DUse false (UseGroup ("types" "tc_solve_entail") ((mem "reqWalkMemo" false) (mem "determinedGoalInstance" false) (mem "goalCandidates" false) (mem "goalHeadCon" false) (mem "goalReach" false) (mem "goalRows" false) (mem "ieSelectRowByIface" false) (mem "noteNumericPredicateTrace" false) (mem "requiresNonShrinkingFuel" false) (mem "reqWalkEnter" false) (mem "reqWalkStart" false) (mem "rowCountsFor" false) (mem "rowHeadMatchesShape" false) (mem "rowHeadMatchesByBinding" false) (mem "findMatchingImplReqsU" false) (mem "selectableHead" false) (mem "goalsClosed" false) (mem "goalIsProjection" false) (mem "heldRowReqs" false) (mem "headScopeAt" false) (mem "reportGivenQualifiers" false) (mem "reportHeadQualifiers" false) (mem "reportHeadRowsDiffer" false) (mem "reportHeadDiffers" false) (mem "settleGoalQualifiers" false) (mem "implMatchesU" false) (mem "univConcreteBucket" false) (mem "univHeadless" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "builtinClassPresent" false) (mem "determinationCandidates" false) (mem "givenReachable" false) (mem "reachableGivens" false) (mem "givenRulesOut" false) (mem "enclosingVarIds" false) (mem "fileDeterminedRow" false) (mem "goalAnsweredBy" false) (mem "goalDefersOpenWorld" false) (mem "goalIdsClaimed" false) (mem "goalsOnVar" false) (mem "goalWindowOf" false) (mem "improvementPool" false) (mem "methodReturnAmbiguousWithoutGiven" false) (mem "methodReturnArgs" false) (mem "methodReturnResolutionValid" false) (mem "methodReturnWanted" false) (mem "noteMethodReturnTrace" false) (mem "noteWalkGoalJudged" false) (mem "occurrenceDispatchMonos" false) (mem "outerRigidIds" false) (mem "pushLocalDictApp" false) (mem "reqToObligation" false) (mem "residualSelectionStable" false) (mem "rigidHeadInstanceContext" false) (mem "posedByLocalUses" false) (mem "settleLocalGoals" false) (mem "solvedOnWalk" false) (mem "solveExactReturnOnce" false) (mem "superGoalClosure" false) (mem "uOblArgs" false) (mem "walkGoalJudged" false))))
(DUse false (UseGroup ("types" "solver_contract") ((mem "SolverOutcome" true) (mem "SolverFailure" true) (mem "ClassPredicate" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "tabKeyEq" false) (mem "methodLevelConstraints" false) (mem "Decl" true) (mem "Loc" true) (mem "Require" true) (mem "Super" true) (mem "Ty" true) (mem "implMethodName" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "SolverEvidence" true) (mem "PrerequisiteEvidence" true) (mem "ScopeId" true))))
(DUse false (UseGroup ("types" "repr") ((mem "Tyvar" true) (mem "IfaceRef" true) (mem "Mono" true) (mem "Scheme" true) (mem "VecObl" true) (mem "lookupAssocI" false) (mem "normalize" false) (mem "ppMonosShared" false) (mem "ppPredArgsShared" false) (mem "ppTyAtom" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("support" "ordmap") ((mem "omDelete" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omSize" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "dedupBy" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "lenKey" false) (mem "listLen" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "indexed" false) (mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("types" "registry") ((mem "regKeyOfTab" false) (mem "regKeyRender" false))))
(DUse false (UseAlias ("types" "scopes") "Scopes"))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "predicateSlotView" (TyFun (TyCon "PredicateSlot") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "predicateSlotView" ((PVar "s")) (EMatch (EFieldAccess (EVar "s") "psBoundIds") (arm (PList) () (ETuple (ERecordCreate "CSlot" ((fa "csIface" (EFieldAccess (EVar "s") "psIface")) (fa "csId" (ELit (LInt 0))))) (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EVar "s") "psArgs")))) (arm (PCons (PVar "id") PWild) () (ETuple (ERecordCreate "CSlot" ((fa "csIface" (EFieldAccess (EVar "s") "psIface")) (fa "csId" (EVar "id")))) (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EVar "s") "psArgs"))))))
(DTypeSig true "predicateSlotTableWithoutArgs" (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))))
(DFunDef false "predicateSlotTableWithoutArgs" ((PVar "entries")) (EApp (EApp (EMethodRef "map") (EVar "predicateSlotRowWithoutArgs")) (EVar "entries")))
(DTypeSig false "oblAsTuple" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "oblAsTuple" ((PVar "gctx") (PVar "o")) (ETuple (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o")) (EFieldAccess (EVar "o") "loc")))
(DTypeSig true "callOblsWindow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "callOblsWindow" ((PVar "mctx") (PVar "mark")) (EApp (EApp (EVar "wholeGoals") (EVar "mctx")) (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EVar "mark"))))
(DTypeSig true "liveCallObls" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "liveCallObls" ((PVar "mctx") (PVar "mark")) (EApp (EApp (EVar "wholeGoals") (EVar "mctx")) (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EVar "mark"))))
(DTypeSig false "wholeGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "wholeGoals" ((PVar "mctx") (PVar "goals")) (EBinOp "|>" (EBinOp "|>" (EVar "goals") (EApp (EMethodRef "map") (EApp (EVar "oblAsTuple") (EFieldAccess (EVar "mctx") "mcGraph")))) (EApp (EVar "filterList") (ELam ((PTuple (PVar "iface") (PVar "args") PWild)) (EApp (EApp (EApp (EVar "isWholeVector") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args"))))))
(DTypeSig false "isWholeVector" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "isWholeVector" ((PVar "gctx") (PVar "iface") (PVar "args")) (EMatch (EApp (EApp (EVar "superLookup") (EVar "gctx")) (EVar "iface")) (arm (PCon "Some" (PTuple (PVar "typarams") PWild)) () (EBinOp ">=" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EVar "typarams")))) (arm (PCon "None") () (EVar "True"))))
(DTypeSig false "numericPredicateTraceOn" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Unit") (TyCon "Bool"))))
(DFunDef false "numericPredicateTraceOn" ((PVar "gctx") PWild) (EMatch (EFieldAccess (EVar "gctx") "trace") (arm (PCon "Some" (PVar "sink")) () (EFieldAccess (EVar "sink") "tsNumericPredicateEnabled")) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "reqWalkReported" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ReqStep") (TyApp (TyCon "Option") (TyCon "ReqWalk"))))))
(DFunDef false "reqWalkReported" ((PVar "_mctx") PWild (PCon "ReqOn" (PVar "walk"))) (EApp (EVar "Some") (EVar "walk")))
(DFunDef false "reqWalkReported" ((PVar "mctx") (PVar "loc") (PCon "ReqCycle" (PVar "parentIface") (PVar "parentArgs") (PVar "iface") (PVar "args"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TRequiresCycle")) (EVar "loc")) (EApp (EApp (EApp (EApp (EApp (EVar "requiresCycleMsg") (EVar "mctx")) (EVar "parentIface")) (EVar "parentArgs")) (EVar "iface")) (EVar "args")))) (DoExpr (EVar "None"))))
(DFunDef false "reqWalkReported" ((PVar "mctx") (PVar "loc") (PCon "ReqDeep" (PVar "iface") (PVar "args"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TRequiresDepth")) (EVar "loc")) (EApp (EApp (EVar "requiresDepthMsg") (EVar "iface")) (EApp (EApp (EVar "typesHere") (EVar "mctx")) (EVar "args"))))) (DoExpr (EVar "None"))))
(DFunDef false "reqWalkReported" ((PVar "_mctx") PWild (PCon "ReqStopped")) (EVar "None"))
(DTypeSig true "registerLocalAbs" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Scheme") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (TyCon "Unit")))))))
(DFunDef false "registerLocalAbs" ((PVar "mctx") (PVar "name") (PVar "lscope") (PVar "sch") (PVar "slotsOver")) (EBlock (DoLet false false (PVar "boundIds") (EApp (EVar "schemeIds") (EVar "sch"))) (DoLet false false (PVar "slots") (EIf (EApp (EVar "isEmptyL") (EVar "boundIds")) (EListLit) (EApp (EVar "slotsOver") (EVar "boundIds")))) (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "localAbs")) (DoLet false false (PVar "recOccs") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "st") "lasRecOccs") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "lasRecOccs")) (EApp (EApp (EVar "omDelete") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "st") "lasRecOccs") "value")))) (DoExpr (EMatch (EVar "slots") (arm (PList) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "lasBinders")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "None")) (EFieldAccess (EFieldAccess (EVar "st") "lasBinders") "value")))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "registerSlotPredGivens") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "lscope")) (ELit (LInt 0))) (EVar "slots"))) (DoLet false false (PVar "la") (ERecordCreate "LocalAbs" ((fa "laScope" (EVar "lscope")) (fa "laSlots" (EVar "slots")) (fa "laParams" (EApp (EApp (EApp (EApp (EVar "localAbsParams") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "lscope")) (ELit (LInt 0))) (EVar "slots")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "lasBinders")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EVar "Some") (EVar "la"))) (EFieldAccess (EFieldAccess (EVar "st") "lasBinders") "value")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "ev") (PVar "scope") (PVar "at"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushLocalDictApp") (EVar "mctx")) (EVar "name")) (EVar "ev")) (EVar "la")) (EListLit)) (EVar "scope")) (EVar "at")) (EApp (EVar "schemeMono") (EVar "sch"))))) (EVar "recOccs")))))))))
(DTypeSig true "localAbsSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "PredicateSlot")))))))
(DFunDef false "localAbsSlots" ((PVar "mctx") (PVar "oblN0") (PVar "callN0") (PVar "boundIds")) (EApp (EVar "inferredPredicateSlots") (EApp (EApp (EApp (EApp (EVar "predsLeftOver") (EVar "mctx")) (EVar "boundIds")) (EVar "oblN0")) (EVar "callN0"))))
(DTypeSig true "predsLeftOver" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Mono")))))))))
(DFunDef false "predsLeftOver" ((PVar "mctx") (PVar "boundIds") (PVar "oblN0") (PVar "callN0")) (EBlock (DoLet false false (PVar "addedObls") (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "oblN0"))) (DoLet false false (PVar "callObls") (EApp (EApp (EVar "liveCallObls") (EVar "mctx")) (EVar "callN0"))) (DoLet false false (PVar "preds") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "oblPredOf") (EFieldAccess (EVar "mctx") "mcGraph"))) (EVar "addedObls")) (EApp (EApp (EDictApp "flatMap") (EVar "callPredOf")) (EVar "callObls")))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "directInferredPreds") (EVar "boundIds")) (EVar "preds")) (EApp (EApp (EApp (EVar "residualInferredPreds") (EVar "mctx")) (EVar "boundIds")) (EVar "preds"))))))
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
(DTypeSig true "dedupPredicateSlots" (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyCon "PredicateSlot"))))
(DFunDef false "dedupPredicateSlots" ((PVar "slots")) (EApp (EApp (EVar "dedupBy") (ELam ((PVar "s")) (EApp (EVar "cslotVecKey") (EApp (EVar "predicateSlotView") (EVar "s"))))) (EVar "slots")))
(DTypeSig false "predicateSlotFromExpanded" (TyFun (TyApp (TyCon "OrdMap") (TyCon "PredicateSlot")) (TyFun (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "PredicateSlot"))))
(DFunDef false "predicateSlotFromExpanded" ((PVar "idx") (PVar "pair")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "cslotVecKey") (EVar "pair"))) (EVar "idx")) (arm (PCon "Some" (PVar "s")) () (EVar "s")) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "slot") (PVar "args")) (EVar "pair")) (DoExpr (ERecordCreate "PredicateSlot" ((fa "psIface" (EFieldAccess (EVar "slot") "csIface")) (fa "psArgs" (EApp (EVar "PSArgsKnown") (EVar "args"))) (fa "psBoundIds" (EApp (EVar "dedupI") (EBinOp "::" (EFieldAccess (EVar "slot") "csId") (EApp (EApp (EDictApp "flatMap") (EVar "monoTyvarIds")) (EVar "args"))))))))))))
(DTypeSig true "dedupSlotVecs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono")))) (TyApp (TyCon "List") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "dedupSlotVecs" ((PVar "xs")) (EApp (EApp (EVar "dedupBy") (EVar "cslotVecKey")) (EVar "xs")))
(DTypeSig false "cslotKey" (TyFun (TyCon "CSlot") (TyCon "String")))
(DFunDef false "cslotKey" ((PVar "s")) (EBinOp "++" (EApp (EVar "lenKey") (EApp (EVar "regKeyRender") (EApp (EVar "regKeyOfTab") (EApp (EVar "oblIfaceKey") (EFieldAccess (EVar "s") "csIface"))))) (EApp (EVar "intToString") (EFieldAccess (EVar "s") "csId"))))
(DTypeSig false "cslotVecKey" (TyFun (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "String")))
(DFunDef false "cslotVecKey" ((PTuple (PVar "s") (PVar "vec"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "cslotKey") (EVar "s")))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EMethodRef "map") (EVar "oblArgKey")) (EVar "vec"))))) (ELit (LString ""))))
(DTypeSig true "numConstrainedIds" (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "numConstrainedIds" ((PVar "obls")) (EApp (EApp (EDictApp "flatMap") (EVar "numObligIds")) (EVar "obls")))
(DTypeSig false "numObligIds" (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "numObligIds" ((PVar "o")) (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpMethodOcc" PWild PWild (PVar "occ") PWild) () (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName") (ELit (LString "Num"))) (EApp (EVar "monoUnboundIds") (EVar "occ")) (EListLit))) (arm (PCon "OpExactReturn" (PVar "request")) () (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName") (ELit (LString "Num"))) (EApp (EVar "monoUnboundIds") (EFieldAccess (EVar "request") "mrrOccurrence")) (EListLit))) (arm (PCon "OpProjected") () (EListLit)) (arm (PCon "OpNumLit" (PVar "occ")) () (EApp (EVar "monoUnboundIds") (EVar "occ")))))
(DTypeSig false "armNumGuard" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "NumGuard") (TyCon "ArmedGuard"))))
(DFunDef false "armNumGuard" ((PVar "gctx") (PVar "guard")) (ERecordCreate "ArmedGuard" ((fa "agWindow" (EApp (EApp (EVar "goalWindowOf") (EVar "gctx")) (EApp (EApp (EVar "filterList") (EApp (EVar "guardsDefaulting") (EVar "gctx"))) (EFieldAccess (EDictApp "guard") "ngGoals")))) (fa "agRigidIds" (EFieldAccess (EDictApp "guard") "ngRigidIds")) (fa "agOuterBelow" (EFieldAccess (EDictApp "guard") "ngOuterBelow")) (fa "agWithheld" (EApp (EVar "Ref") (EListLit))))))
(DTypeSig false "guardsDefaulting" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyCon "Bool"))))
(DFunDef false "guardsDefaulting" ((PVar "gctx") (PVar "o")) (EBinOp "&&" (EApp (EApp (EVar "hasVectorArgs") (EVar "gctx")) (EVar "o")) (EBinOp ">" (EApp (EVar "listLen") (EApp (EVar "dedupI") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o"))))) (ELit (LInt 1)))))
(DTypeSig false "defaultKeepsGoalsSatisfiable" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArmedGuard") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "defaultKeepsGoalsSatisfiable" ((PVar "mctx") (PVar "guard") (PVar "id")) (EApp (EApp (EVar "allList") (ELam ((PVar "i")) (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EFieldAccess (EFieldAccess (EDictApp "guard") "agWindow") "gwByIndex")) (arm (PCon "Some" (PVar "o")) () (EApp (EApp (EApp (EApp (EVar "goalSatisfiableAfterDefault") (EVar "mctx")) (EDictApp "guard")) (EVar "id")) (EVar "o"))) (arm (PCon "None") () (EVar "True"))))) (EApp (EApp (EVar "goalsOnVar") (EFieldAccess (EDictApp "guard") "agWindow")) (EVar "id"))))
(DTypeSig false "goalSatisfiableAfterDefault" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArmedGuard") (TyFun (TyCon "Int") (TyFun (TyCon "UObligation") (TyCon "Bool"))))))
(DFunDef false "goalSatisfiableAfterDefault" ((PVar "mctx") (PVar "guard") (PVar "id") (PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "id")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EVar "True") (EBlock (DoLet false false (PVar "after") (EApp (EApp (EMethodRef "map") (EApp (EVar "cohApply") (EApp (EVar "Ref") (EListLit (ETuple (EVar "id") (EApp (EVar "tconBuiltin") (ELit (LString "Int")))))))) (EVar "args"))) (DoLet false false (PVar "rigidIds") (EApp (EApp (EApp (EVar "outerRigidIds") (EFieldAccess (EDictApp "guard") "agOuterBelow")) (EVar "args")) (EFieldAccess (EDictApp "guard") "agRigidIds"))) (DoExpr (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "goalSatisfiable") (EVar "mctx")) (EVar "rigidIds")) (EVar "o")) (EVar "after")) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "goalSatisfiable") (EVar "mctx")) (EVar "rigidIds")) (EVar "o")) (EVar "args"))))))))))
(DTypeSig false "goalSatisfiable" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "UObligation") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))
(DFunDef false "goalSatisfiable" ((PVar "mctx") (PVar "rigidIds") (PVar "o") (PVar "args")) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")))) (EApp (EApp (EApp (EApp (EApp (EVar "givenReachable") (EVar "mctx")) (EVar "rigidIds")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope"))))
(DTypeSig true "finalizeNumBoundary" (TyFun (TyCon "DynCtx") (TyFun (TyCon "NumBoundary") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "finalizeNumBoundary" ((PVar "dyn") (PVar "boundary")) (EBlock (DoLet false false (PVar "guard") (EApp (EApp (EVar "armNumGuard") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EFieldAccess (EVar "boundary") "nbGuard"))) (DoLet false false (PVar "defaultOwnerPolicy") (EMatch (EFieldAccess (EVar "boundary") "nbDisposition") (arm (PCon "NumBoundaryOwnedMember" (PVar "owner")) () (EApp (EVar "Some") (EVar "owner"))) (arm (PCon "NumBoundaryOwnedGroup" (PVar "owner")) () (EApp (EVar "Some") (EVar "owner"))) (arm (PCon "NumBoundaryOwnedScc" PWild) () (EVar "None")) (arm (PCon "NumBoundaryOwnedMethodBody" (PVar "owner")) () (EApp (EVar "Some") (EVar "owner"))))) (DoLet false false (PVar "ambiguityOwner") (EMatch (EFieldAccess (EVar "boundary") "nbDisposition") (arm (PCon "NumBoundaryOwnedMember" (PVar "owner")) () (EApp (EVar "Some") (EVar "owner"))) (arm (PCon "NumBoundaryOwnedGroup" (PVar "owner")) () (EApp (EVar "Some") (EVar "owner"))) (arm (PCon "NumBoundaryOwnedScc" (PVar "owner")) () (EApp (EVar "Some") (EVar "owner"))) (arm (PCon "NumBoundaryOwnedMethodBody" (PVar "owner")) () (EApp (EVar "Some") (EVar "owner"))))) (DoExpr (EMatch (EFieldAccess (EVar "boundary") "nbDisposition") (arm (PCon "NumBoundaryOwnedMember" (PVar "owner")) () (EMatch (EFieldAccess (EVar "boundary") "nbMembers") (arm (PList (PVar "member")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "defaultAmbiguousNumWith") (EVar "dyn")) (EVar "defaultOwnerPolicy")) (EDictApp "guard")) (EApp (EVar "numGoalsByVar") (EFieldAccess (EVar "boundary") "nbDefaultObls"))) (EApp (EApp (EVar "unprotectedNumCandidates") (EFieldAccess (EVar "boundary") "nbSurvivingIds")) (EFieldAccess (EVar "boundary") "nbDefaultObls"))) (EVar "member"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "handOffNumVars") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "owner")) (EApp (EVar "monoUnboundIds") (EVar "member"))) (EFieldAccess (EFieldAccess (EVar "boundary") "nbGuard") "ngGoals"))))) (arm PWild () (EApp (EVar "panic") (ELit (LString "NumBoundaryOwnedMember must carry exactly one member")))))) (arm (PCon "NumBoundaryOwnedGroup" (PVar "owner")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "handOffNumVars") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "owner")) (EApp (EApp (EDictApp "flatMap") (EVar "monoArrowUnboundIds")) (EFieldAccess (EVar "boundary") "nbMembers"))) (EFieldAccess (EFieldAccess (EVar "boundary") "nbGuard") "ngGoals"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "handOffPartialVars") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "owner")) (EFieldAccess (EVar "boundary") "nbMembers")) (EFieldAccess (EFieldAccess (EVar "boundary") "nbGuard") "ngGoals"))))) (arm (PCon "NumBoundaryOwnedScc" PWild) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "defaultGroupNumWith") (EVar "dyn")) (EVar "defaultOwnerPolicy")) (EDictApp "guard")) (EFieldAccess (EVar "boundary") "nbSurvivingIds")) (EFieldAccess (EVar "boundary") "nbDefaultObls")) (EFieldAccess (EVar "boundary") "nbMembers"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "defaultEachMemberWith") (EVar "dyn")) (EVar "defaultOwnerPolicy")) (EDictApp "guard")) (EFieldAccess (EVar "boundary") "nbSurvivingIds")) (EFieldAccess (EVar "boundary") "nbDefaultObls")) (EFieldAccess (EVar "boundary") "nbMembers"))))) (arm (PCon "NumBoundaryOwnedMethodBody" PWild) () (EMatch (EFieldAccess (EVar "boundary") "nbMembers") (arm (PList PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "defaultBodyLocalNumWith") (EVar "dyn")) (EVar "defaultOwnerPolicy")) (EDictApp "guard")) (EFieldAccess (EVar "boundary") "nbSurvivingIds")) (EFieldAccess (EVar "boundary") "nbDefaultObls"))) (arm PWild () (EApp (EVar "panic") (ELit (LString "NumBoundaryOwnedMethodBody must carry exactly one member")))))))) (DoExpr (EMatch (EVar "ambiguityOwner") (arm (PCon "Some" (PVar "owner")) () (EApp (EApp (EApp (EApp (EApp (EVar "registerAmbiguousConstraintsOwnedBy") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "owner")) (EFieldAccess (EFieldAccess (EVar "boundary") "nbGuard") "ngOuterBelow")) (EFieldAccess (EVar "boundary") "nbAmbiguityObls")) (EFieldAccess (EVar "boundary") "nbMembers"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EUnOp "!" (EFieldAccess (EDictApp "guard") "agWithheld")))))
(DTypeSig false "handOffNumVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit"))))))
(DFunDef false "handOffNumVars" ((PVar "mctx") (PVar "owner") (PVar "keptIds") (PVar "goals")) (EApp (EApp (EDictApp "each") (ELam ((PVar "o")) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName") (ELit (LString "Num"))) (EApp (EApp (EDictApp "each") (ELam ((PVar "cell")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "keptIds"))) (EApp (EApp (EApp (EVar "lowerOwnedRoot") (EVar "mctx")) (EVar "owner")) (EApp (EVar "TVar") (EVar "cell"))) (ELit LUnit)))) (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (ELit LUnit)))) (EVar "goals")))
(DTypeSig true "handOffPartialVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit"))))))
(DFunDef false "handOffPartialVars" ((PVar "_mctx") PWild (POr (PList) (PList PWild)) PWild) (ELit LUnit))
(DFunDef false "handOffPartialVars" ((PVar "mctx") (PVar "owner") (PVar "members") (PVar "goals")) (EBlock (DoLet false false (PVar "handed") (EApp (EApp (EApp (EApp (EVar "uncarriedVars") (EVar "mctx")) (EVar "owner")) (EVar "members")) (EVar "goals"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "IdMap.isEmpty") (EVar "handed"))) (EApp (EApp (EDictApp "each") (ELam ((PVar "o")) (EApp (EApp (EDictApp "each") (ELam ((PVar "cell")) (EIf (EApp (EApp (EVar "IdMap.has") (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "handed")) (EApp (EApp (EApp (EVar "lowerOwnedRoot") (EVar "mctx")) (EVar "owner")) (EApp (EVar "TVar") (EVar "cell"))) (ELit LUnit)))) (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))))) (EVar "goals")) (ELit LUnit)))))
(DTypeSig true "uncarriedVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "uncarriedVars" ((PVar "_mctx") PWild (POr (PList) (PList PWild)) PWild) (EVar "IdMap.empty"))
(DFunDef false "uncarriedVars" ((PVar "mctx") (PVar "owner") (PVar "members") (PVar "goals")) (EBlock (DoLet false true (PVar "ownIds") (ELam ((PVar "t")) (EBinOp "|>" (EBinOp "|>" (EApp (EVar "monoUnboundVarLevels") (EVar "t")) (EApp (EVar "filterList") (ELam ((PVar "v")) (EBinOp ">=" (EApp (EVar "snd") (EVar "v")) (EVar "owner"))))) (EApp (EMethodRef "map") (EVar "fst"))))) (DoLet false false (PVar "holders") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "m") (PVar "t"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "fileHolder") (EVar "m"))) (EVar "acc")) (EApp (EVar "dedupI") (EApp (EVar "ownIds") (EVar "t")))))) (EVar "IdMap.empty")) (EApp (EVar "indexed") (EVar "members")))) (DoLet false false (PVar "size") (EApp (EVar "listLen") (EVar "members"))) (DoLet false false (PVar "partials") (EApp (EApp (EVar "IdMap.filterWithKey") (ELam (PWild (PVar "ms")) (EBinOp "<" (EApp (EVar "listLen") (EVar "ms")) (EVar "size")))) (EVar "holders"))) (DoLet false true (PVar "filePartials") (ELam ((PVar "joins")) (ELam ((PVar "o")) (EBlock (DoLet false false (PVar "ids") (EApp (EVar "dedupI") (EApp (EApp (EDictApp "flatMap") (EVar "ownIds")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "partials")))) (EVar "ids")) (arm (PList) () (EVar "joins")) (arm (PVar "partial") () (EBlock (DoLet false false (PVar "joined") (ERecordCreate "PartialJoin" ((fa "pjIds" (EVar "partial")) (fa "pjShared" (EBinOp "<" (EApp (EVar "listLen") (EVar "partial")) (EApp (EVar "listLen") (EVar "ids")))) (fa "pjUntyped" (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "holders"))))) (EVar "ids")))))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "i")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "i")) (EBinOp "::" (EVar "joined") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EVar "m"))))) (EVar "m")))) (EVar "joins")) (EVar "partial"))))))))))) (DoExpr (EApp (EApp (EApp (EVar "handedOffVars") (EVar "holders")) (EVar "size")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "filePartials")) (EVar "IdMap.empty")) (EVar "goals"))))))
(DTypeSig false "fileHolder" (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "fileHolder" ((PVar "m") (PVar "holders") (PVar "i")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "i")) (EBinOp "::" (EVar "m") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EVar "holders"))))) (EVar "holders")))
(DData Private "PartialJoin" () ((variant "PartialJoin" (ConNamed (field "pjIds" (TyApp (TyCon "List") (TyCon "Int"))) (field "pjShared" (TyCon "Bool")) (field "pjUntyped" (TyCon "Bool"))))) ())
(DTypeSig false "handedOffVars" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "PartialJoin"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))
(DFunDef false "handedOffVars" ((PVar "holders") (PVar "size") (PVar "joins")) (EBlock (DoLet false true (PVar "step") (ELam ((PTuple (PVar "seen") (PVar "handed"))) (ELam ((PVar "i")) (EIf (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "seen")) (ETuple (EVar "seen") (EVar "handed")) (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EApp (EVar "joinedVars") (ELam ((PVar "j")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "pjIds"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "j")) (EVar "joins")))))) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "i")) (ELit LUnit)) (EVar "IdMap.empty"))) (EListLit (EVar "i")))) (DoLet false false (PVar "found") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "j")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "j")) (EVar "joins"))))) (EVar "ids"))) (DoLet false false (PVar "reached") (EApp (EApp (EVar "idSetOf") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "j")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "j")) (EVar "holders"))))) (EVar "ids"))) (EVar "IdMap.empty"))) (DoLet false false (PVar "carried") (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "pjUntyped"))) (EVar "found"))) (EBinOp "||" (EApp (EApp (EVar "anyList") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "pjShared"))) (EVar "found")) (EBinOp "==" (EApp (EVar "IdMap.size") (EVar "reached")) (EVar "size"))))) (DoExpr (ETuple (EApp (EApp (EVar "idSetOf") (EVar "ids")) (EVar "seen")) (EIf (EVar "carried") (EVar "handed") (EApp (EApp (EVar "idSetOf") (EVar "ids")) (EVar "handed")))))))))) (DoExpr (EApp (EVar "snd") (EApp (EApp (EApp (EMethodRef "fold") (EVar "step")) (ETuple (EVar "IdMap.empty") (EVar "IdMap.empty"))) (EApp (EVar "IdMap.keys") (EVar "joins")))))))
(DTypeSig true "joinedVars" (TyFun (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "joinedVars" (PWild PWild (PList)) (EListLit))
(DFunDef false "joinedVars" ((PVar "joinedTo") (PVar "seen") (PCons (PVar "i") (PVar "rest"))) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "filterList") (ELam ((PVar "j")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "j")) (EVar "seen"))))) (EApp (EVar "dedupI") (EApp (EVar "joinedTo") (EVar "i"))))) (DoExpr (EBinOp "::" (EVar "i") (EApp (EApp (EApp (EVar "joinedVars") (EVar "joinedTo")) (EApp (EApp (EVar "idSetOf") (EVar "next")) (EVar "seen"))) (EBinOp "++" (EVar "next") (EVar "rest")))))))
(DTypeSig false "defaultAmbiguousNumWith" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "ArmedGuard") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Mono") (TyCon "Unit"))))))))
(DFunDef false "defaultAmbiguousNumWith" ((PVar "dyn") (PVar "ownerPolicy") (PVar "guard") (PVar "goals") (PVar "candidates") (PVar "t")) (EBlock (DoLet false false (PVar "inT") (EApp (EVar "monoUnboundIds") (EVar "t"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "inT")) (EBlock (DoLet false false (PVar "argIds") (EApp (EVar "monoArgUnboundIds") (EVar "t"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "groundNumVarsWith") (EVar "dyn")) (EVar "ownerPolicy")) (EDictApp "guard")) (EVar "goals")) (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EBinOp "&&" (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "inT")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "argIds")))))) (EVar "candidates"))))) (ELit LUnit)))))
(DTypeSig false "defaultGroupNumWith" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "ArmedGuard") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))))))
(DFunDef false "defaultGroupNumWith" ((PVar "dyn") (PVar "ownerPolicy") (PVar "guard") (PVar "protectedIds") (PVar "obls") (PVar "monos")) (EBlock (DoLet false false (PVar "argIds") (EApp (EVar "groupArgUnboundIds") (EVar "monos"))) (DoLet false false (PVar "candidates") (EApp (EApp (EVar "unprotectedNumCandidates") (EVar "protectedIds")) (EVar "obls"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "groundNumVarsWith") (EVar "dyn")) (EVar "ownerPolicy")) (EDictApp "guard")) (EApp (EVar "numGoalsByVar") (EVar "obls"))) (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "argIds"))))) (EVar "candidates"))))))
(DTypeSig false "unprotectedNumCandidates" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "unprotectedNumCandidates" ((PVar "protectedIds") (PVar "obls")) (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "id"))) (EVar "protectedIds"))))) (EApp (EVar "dedupI") (EApp (EVar "numConstrainedIds") (EVar "obls")))))
(DTypeSig true "tiedSurvivors" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "NumGuard") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "tiedSurvivors" ((PVar "gctx") (PVar "members") (PVar "guard") (PVar "base")) (EBlock (DoLet false false (PVar "enclosing") (EApp (EApp (EVar "enclosingVarIds") (EFieldAccess (EDictApp "guard") "ngOuterBelow")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "uOblArgs") (EVar "gctx"))) (EFieldAccess (EDictApp "guard") "ngGoals")))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EApp (EApp (EApp (EApp (EVar "connectedTiedIds") (EVar "gctx")) (EVar "enclosing")) (EVar "members")) (EFieldAccess (EDictApp "guard") "ngGoals")))) (EVar "base")))))
(DTypeSig true "settleLocalBoundary" (TyFun (TyCon "DynCtx") (TyFun (TyFun (TyCon "Int") (TyCon "NumBoundaryDisposition")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Unit") (TyCon "Unit"))))))))
(DFunDef false "settleLocalBoundary" ((PVar "dyn") (PVar "disposition") (PVar "members") (PVar "oblN0") (PVar "callN0")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "dyn") "dcModule")) (DoLet false false (PVar "owner") (EBinOp "+" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "wRest") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "oblN0")) (EApp (EVar "goalRestsOn") (EVar "mctx")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "wRest") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EVar "callN0")) (EApp (EVar "goalRestsOn") (EVar "mctx")))) (DoLet false false (PVar "addedObls") (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "oblN0"))) (DoLet false false (PVar "goals") (EBinOp "++" (EVar "addedObls") (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EVar "callN0")))) (DoLet false false (PVar "guard") (ERecordCreate "NumGuard" ((fa "ngGoals" (EVar "goals")) (fa "ngRigidIds" (EVar "omEmpty")) (fa "ngOuterBelow" (EApp (EVar "Some") (EVar "owner")))))) (DoLet false false (PVar "open") (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EApp (EVar "not") (EApp (EVar "monoVectorClosed") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))))) (EVar "goals"))) (DoLet false true (PVar "settle") (ELam (PWild) (EApp (EApp (EApp (EVar "settleLocalGoals") (EVar "dyn")) (EApp (EApp (EApp (EApp (EApp (EVar "chosenByLocalUses") (EVar "mctx")) (EApp (EVar "disposition") (EVar "owner"))) (EVar "members")) (EDictApp "guard")) (EVar "addedObls"))) (EVar "open")))) (DoExpr (EApp (EVar "settle") (ELit LUnit))) (DoLet false false PWild (EApp (EApp (EVar "finalizeNumBoundary") (EVar "dyn")) (ERecordCreate "NumBoundary" ((fa "nbDisposition" (EApp (EVar "disposition") (EVar "owner"))) (fa "nbMembers" (EVar "members")) (fa "nbSurvivingIds" (EApp (EApp (EApp (EApp (EVar "tiedSurvivors") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "members")) (EDictApp "guard")) (EVar "omEmpty"))) (fa "nbDefaultObls" (EVar "addedObls")) (fa "nbAmbiguityObls" (EVar "addedObls")) (fa "nbGuard" (EDictApp "guard")))))) (DoExpr (EApp (EVar "settle") (ELit LUnit))) (DoExpr (EVar "settle"))))
(DTypeSig false "goalRestsOn" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "UObligation") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Tyvar")))))))
(DFunDef false "goalRestsOn" ((PVar "mctx") (PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))) (DoLet false false (PVar "read") (EBinOp "++" (EApp (EVar "numObligIds") (EVar "o")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EApp (EVar "oblDispatchMonos") (EVar "o"))))) (DoExpr (EMatch (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args")) (arm (PList) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "args")) (EApp (EVar "monoVectorClosed") (EVar "args"))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "hasOpenRow")) (EVar "args")))) (EApp (EVar "isEmptyL") (EVar "read"))))) (EApp (EVar "Some") (EListLit))) (arm (PCons (PVar "cell") (PVar "more")) () (EBlock (DoLet false false (PVar "id") (EApp (EVar "tyvarId") (EVar "cell"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "allList") (ELam ((PVar "c")) (EBinOp "==" (EApp (EVar "tyvarId") (EVar "c")) (EVar "id")))) (EVar "more")) (EApp (EApp (EVar "allList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "id")))) (EVar "read"))) (EApp (EApp (EVar "isDeeperThanOwner") (EVar "mctx")) (EVar "cell"))) (EApp (EApp (EVar "posedByLocalUses") (EFieldAccess (EVar "mctx") "mcGraph")) (EListLit (EVar "id")))) (EApp (EVar "Some") (EListLit (EVar "cell"))) (EVar "None"))))) (arm PWild () (EVar "None"))))))
(DTypeSig false "chosenByLocalUses" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "NumBoundaryDisposition") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "NumGuard") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))))
(DFunDef false "chosenByLocalUses" ((PVar "mctx") (PVar "disposition") (PVar "members") (PVar "guard") (PVar "obls")) (EBlock (DoLet false false (PVar "typed") (EApp (EVar "dedupI") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "members")))) (DoLet false false (PVar "defaulted") (EMatch (EVar "disposition") (arm (PCon "NumBoundaryOwnedMember" PWild) ((GBool (EApp (EVar "isNonEmptyL") (EVar "typed")))) (EBlock (DoLet false false (PVar "argIds") (EApp (EVar "groupArgUnboundIds") (EVar "members"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "argIds"))))) (EApp (EApp (EVar "unprotectedNumCandidates") (EApp (EApp (EApp (EApp (EVar "tiedSurvivors") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "members")) (EDictApp "guard")) (EVar "omEmpty"))) (EVar "obls")))))) (arm PWild () (EListLit)))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "defaulted"))))) (EVar "typed")))) (EVar "omEmpty")))))
(DTypeSig false "connectedTiedIds" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "connectedTiedIds" ((PVar "gctx") (PVar "enclosing") (PVar "members") (PVar "obls")) (EMatch (EBinOp "++" (EVar "enclosing") (EApp (EVar "groupArgUnboundIds") (EVar "members"))) (arm (PList) () (EListLit)) (arm (PVar "seedList") () (EBlock (DoLet false false (PVar "seeds") (EApp (EApp (EVar "idSetOf") (EVar "seedList")) (EVar "Map.empty"))) (DoLet false false (PVar "reached") (EApp (EApp (EApp (EVar "connectedIds") (EVar "gctx")) (EVar "seeds")) (EVar "obls"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EBinOp "&&" (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "reached")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "seeds")))))) (EApp (EVar "dedupI") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "members")))))))))
(DTypeSig false "connectedIds" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))
(DFunDef false "connectedIds" ((PVar "gctx") (PVar "seeds") (PVar "obls")) (EApp (EApp (EVar "connectClosure") (EVar "seeds")) (EApp (EApp (EVar "filterList") (ELam ((PVar "ids")) (EBinOp ">" (EApp (EVar "listLen") (EVar "ids")) (ELit (LInt 1))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "o")) (EApp (EVar "dedupI") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o")))))) (EVar "obls")))))
(DTypeSig false "connectClosure" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "connectClosure" ((PVar "reached") (PVar "vectors")) (EMatch (EApp (EApp (EApp (EApp (EVar "absorbMeeting") (EVar "reached")) (EVar "vectors")) (EListLit)) (EVar "False")) (arm (PTuple (PVar "grown") (PVar "rest") (PCon "True")) () (EApp (EApp (EVar "connectClosure") (EVar "grown")) (EVar "rest"))) (arm (PTuple (PVar "grown") PWild (PCon "False")) () (EVar "grown"))))
(DTypeSig false "absorbMeeting" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Bool") (TyTuple (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "Bool")))))))
(DFunDef false "absorbMeeting" ((PVar "reached") (PList) (PVar "rest") (PVar "grew")) (ETuple (EVar "reached") (EVar "rest") (EVar "grew")))
(DFunDef false "absorbMeeting" ((PVar "reached") (PCons (PVar "v") (PVar "vs")) (PVar "rest") (PVar "grew")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "reached")))) (EVar "v")) (EApp (EApp (EApp (EApp (EVar "absorbMeeting") (EApp (EApp (EVar "idSetOf") (EVar "v")) (EVar "reached"))) (EVar "vs")) (EVar "rest")) (EVar "True")) (EApp (EApp (EApp (EApp (EVar "absorbMeeting") (EVar "reached")) (EVar "vs")) (EBinOp "::" (EVar "v") (EVar "rest"))) (EVar "grew"))))
(DTypeSig true "idSetOf" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "idSetOf" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "idSetOf" ((PCons (PVar "i") (PVar "more")) (PVar "acc")) (EApp (EApp (EVar "idSetOf") (EVar "more")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "i")) (ELit LUnit)) (EVar "acc"))))
(DTypeSig false "defaultBodyLocalNumWith" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "ArmedGuard") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))))
(DFunDef false "defaultBodyLocalNumWith" ((PVar "dyn") (PVar "ownerPolicy") (PVar "guard") (PVar "protectedIds") (PVar "obls")) (EBlock (DoLet false false (PVar "candidates") (EApp (EApp (EVar "unprotectedNumCandidates") (EVar "protectedIds")) (EVar "obls"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "groundNumVarsWith") (EVar "dyn")) (EVar "ownerPolicy")) (EDictApp "guard")) (EApp (EVar "numGoalsByVar") (EVar "obls"))) (EVar "candidates")))))
(DTypeSig false "defaultEachMemberWith" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "ArmedGuard") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))))))
(DFunDef false "defaultEachMemberWith" ((PVar "dyn") (PVar "ownerPolicy") (PVar "guard") (PVar "protectedIds") (PVar "obls") (PVar "members")) (EBlock (DoLet false false (PVar "candidates") (EApp (EApp (EVar "unprotectedNumCandidates") (EVar "protectedIds")) (EVar "obls"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "candidates")) (EBlock (DoLet false false (PVar "goals") (EApp (EVar "numGoalsByVar") (EVar "obls"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EApp (EApp (EVar "defaultAmbiguousNumWith") (EVar "dyn")) (EVar "ownerPolicy")) (EDictApp "guard")) (EVar "goals")) (EVar "candidates"))) (EVar "members")))) (ELit LUnit)))))
(DTypeSig false "registerAmbiguousConstraintsOwnedBy" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))))
(DFunDef false "registerAmbiguousConstraintsOwnedBy" ((PVar "mctx") (PVar "owner") (PVar "outerBelow") (PVar "obls") (PVar "monos")) (EBlock (DoLet false false (PVar "dispatchMonos") (EApp (EApp (EDictApp "flatMap") (EVar "oblDispatchMonos")) (EVar "obls"))) (DoLet false false (PVar "anchoredIds") (EApp (EApp (EDictApp "flatMap") (EVar "concreteHeadVarIds")) (EVar "dispatchMonos"))) (DoLet false false (PVar "enclosingIds") (EApp (EApp (EVar "enclosingVarIds") (EVar "outerBelow")) (EVar "dispatchMonos"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "registerAmbiguousGo") (EVar "mctx")) (EVar "obls")) (EVar "owner")) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "monos")) (EVar "enclosingIds"))) (EVar "anchoredIds")))))
(DTypeSig false "oblDispatchMonos" (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyCon "Mono"))))
(DFunDef false "oblDispatchMonos" ((PVar "o")) (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpProjected") () (EListLit)) (arm (PCon "OpMethodOcc" (PVar "typarams") (PVar "mty") (PVar "occ") PWild) () (EApp (EApp (EApp (EApp (EVar "oblDispatchMonosGo") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName")) (EVar "typarams")) (EVar "mty")) (EVar "occ"))) (arm (PCon "OpExactReturn" (PVar "request")) () (EApp (EApp (EApp (EApp (EVar "oblDispatchMonosGo") (EFieldAccess (EFieldAccess (EVar "request") "mrrIface") "irName")) (EFieldAccess (EVar "request") "mrrTyparams")) (EFieldAccess (EVar "request") "mrrType")) (EFieldAccess (EVar "request") "mrrOccurrence"))) (arm (PCon "OpNumLit" PWild) () (EListLit))))
(DTypeSig false "oblDispatchMonosGo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "oblDispatchMonosGo" ((PVar "iface") (PVar "typarams") (PVar "mty") (PVar "occ")) (EIf (EBinOp "==" (EVar "iface") (ELit (LString "Num"))) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "dispatchMonosOf") (EApp (EVar "dispatchTyparams") (EVar "typarams"))) (EVar "mty")) (EVar "occ")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "registerAmbiguousGo" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "registerAmbiguousGo" ((PVar "mctx") (PVar "xs0") (PVar "groupLevel") (PVar "memberIds") (PVar "anchoredIds")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "o") (PVar "rest"))) (EBlock (DoExpr (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpMethodOcc" (PVar "typarams") (PVar "mty") (PVar "occ") PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerOneAmbiguous") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "typarams")) (EVar "mty")) (EVar "occ")) (EFieldAccess (EVar "o") "loc")) (EFieldAccess (EVar "o") "uoScope")) (EVar "groupLevel")) (EVar "memberIds")) (EVar "anchoredIds"))) (arm (PCon "OpExactReturn" (PVar "request")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerOneAmbiguous") (EVar "mctx")) (EFieldAccess (EVar "request") "mrrIface")) (EFieldAccess (EVar "request") "mrrTyparams")) (EFieldAccess (EVar "request") "mrrType")) (EFieldAccess (EVar "request") "mrrOccurrence")) (EFieldAccess (EVar "request") "mrrLoc")) (EFieldAccess (EVar "request") "mrrScope")) (EVar "groupLevel")) (EVar "memberIds")) (EVar "anchoredIds"))) (arm (PCon "OpProjected") () (ELit LUnit)) (arm (PCon "OpNumLit" PWild) () (ELit LUnit)))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "registerOneAmbiguous" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit"))))))))))))
(DFunDef false "registerOneAmbiguous" ((PVar "mctx") (PVar "iface") (PVar "typarams") (PVar "mty") (PVar "occ") (PVar "loc") (PVar "scope") (PVar "groupLevel") (PVar "memberIds") (PVar "anchoredIds")) (EIf (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "Num"))) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerDispatchMonos") (EVar "mctx")) (EVar "iface")) (EApp (EApp (EApp (EVar "dispatchMonosOf") (EApp (EVar "dispatchTyparams") (EVar "typarams"))) (EVar "mty")) (EVar "occ"))) (EVar "loc")) (EVar "scope")) (EVar "groupLevel")) (EVar "memberIds")) (EVar "anchoredIds")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "registerDispatchMonos" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit"))))))))))
(DFunDef false "registerDispatchMonos" ((PVar "mctx") (PVar "iface") (PVar "xs0") (PVar "loc") (PVar "scope") (PVar "lvl") (PVar "members") (PVar "anchors")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "dm") (PVar "rest"))) (EBlock (DoLet false false (PVar "ambig") (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EBinOp "&&" (EBinOp "&&" (EBinOp "<=" (EApp (EVar "snd") (EVar "p")) (EVar "lvl")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EApp (EVar "fst") (EVar "p"))) (EVar "members")))) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EApp (EVar "fst") (EVar "p"))) (EVar "anchors")))))) (EApp (EVar "monoUnboundVarLevels") (EVar "dm")))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "ambig")) (ELit LUnit) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordOblAt") (EVar "mctx")) (ERecordCreate "Predicate" ((fa "iface" (EVar "iface")) (fa "args" (EListLit (EVar "dm")))))) (ELit (LInt 0))) (EVar "PCallSlot")) (EVar "loc")) (EVar "scope")))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "numDefaultOwnerAllows" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "numDefaultOwnerAllows" ((PCon "None") PWild) (EVar "True"))
(DFunDef false "numDefaultOwnerAllows" ((PCon "Some" (PVar "level")) (PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TVar" (PVar "r")) () (EMatch (EFieldAccess (EVar "r") "value") (arm (PCon "Unbound" PWild (PVar "owner")) () (EBinOp "==" (EVar "owner") (EVar "level"))) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "groundNumVarsWith" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "ArmedGuard") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "groundNumVarsWith" ((PVar "dyn") (PVar "ownerPolicy") (PVar "guard") (PVar "goals") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "id") (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "id"))) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph") "graphRun") "localAbs") "lasQuantified") "value")) (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PCons (PVar "id") (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "goals")) (arm (PCon "Some" (PTuple (PVar "m") (PVar "loc"))) () (EIf (EBinOp "&&" (EApp (EApp (EVar "isUnboundVar") (EVar "id")) (EVar "m")) (EApp (EApp (EVar "numDefaultOwnerAllows") (EVar "ownerPolicy")) (EVar "m"))) (EApp (EApp (EApp (EApp (EVar "groundOrWithhold") (EApp (EApp (EVar "dynAtIfSome") (EVar "loc")) (EVar "dyn"))) (EDictApp "guard")) (EVar "id")) (EVar "m")) (ELit LUnit))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "groundOrWithhold" (TyFun (TyCon "DynCtx") (TyFun (TyCon "ArmedGuard") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "groundOrWithhold" ((PVar "dyn") (PVar "guard") (PVar "id") (PVar "m")) (EIf (EApp (EApp (EApp (EVar "defaultKeepsGoalsSatisfiable") (EFieldAccess (EVar "dyn") "dcModule")) (EDictApp "guard")) (EVar "id")) (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "m")) (EApp (EVar "tconBuiltin") (ELit (LString "Int")))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EDictApp "guard") "agWithheld")) (EBinOp "::" (EVar "m") (EUnOp "!" (EFieldAccess (EDictApp "guard") "agWithheld"))))))
(DTypeSig true "liveNumVarGo" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "Option") (TyCon "Mono")))))
(DFunDef false "liveNumVarGo" ((PVar "id") (PVar "obls")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "liveNumGoalOn") (EVar "id")) (EVar "obls"))))
(DTypeSig false "liveNumGoalOn" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "Option") (TyTuple (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "liveNumGoalOn" ((PVar "id")) (EApp (EVar "findMap") (ELam ((PVar "o")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "numOccurrence") (EVar "o"))) (ELam ((PVar "occ")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "findTvarInMono") (EVar "occ")) (EVar "id"))) (ELam ((PVar "m")) (EApp (EVar "Some") (ETuple (EVar "m") (EFieldAccess (EVar "o") "loc"))))))))))
(DTypeSig false "numGoalsByVar" (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "numGoalsByVar" ((PVar "obls")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "o")) (EMatch (EApp (EVar "numOccurrence") (EVar "o")) (arm (PCon "None") () (EVar "acc")) (arm (PCon "Some" (PVar "occ")) () (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "cell")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "tyvarId") (EVar "cell"))) (ETuple (EApp (EVar "TVar") (EVar "cell")) (EFieldAccess (EVar "o") "loc"))) (EVar "m")))) (EVar "acc")) (EApp (EVar "monoVarCells") (EVar "occ"))))))) (EVar "Map.empty")) (EApp (EVar "reverse") (EVar "obls"))))
(DTypeSig false "isUnboundVar" (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "isUnboundVar" ((PVar "id") (PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TVar" (PVar "cell")) () (EBinOp "==" (EApp (EVar "tyvarId") (EVar "cell")) (EVar "id"))) (arm PWild () (EVar "False"))))
(DTypeSig false "numOccurrence" (TyFun (TyCon "UObligation") (TyApp (TyCon "Option") (TyCon "Mono"))))
(DFunDef false "numOccurrence" ((PVar "o")) (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpMethodOcc" PWild PWild (PVar "occ") PWild) ((GBool (EBinOp "==" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName") (ELit (LString "Num"))))) (EApp (EVar "Some") (EVar "occ"))) (arm (PCon "OpExactReturn" (PVar "request")) ((GBool (EBinOp "==" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName") (ELit (LString "Num"))))) (EApp (EVar "Some") (EFieldAccess (EVar "request") "mrrOccurrence"))) (arm (POr (PCon "OpMethodOcc" PWild PWild PWild PWild) (PCon "OpExactReturn" PWild) (PCon "OpProjected")) () (EVar "None")) (arm (PCon "OpNumLit" (PVar "occ")) () (EApp (EVar "Some") (EVar "occ")))))
(DTypeSig false "bucketRecvMatch" (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "bucketRecvMatch" ((PList) PWild) (EVar "False"))
(DFunDef false "bucketRecvMatch" ((PCons (PCon "ImplRow" PWild PWild PWild (PVar "tys") PWild PWild PWild) (PVar "rest")) (PVar "dm")) (EMatch (EVar "tys") (arm (PCons (PVar "recv") PWild) () (EMatch (EApp (EApp (EVar "matchTyMono") (EVar "recv")) (EVar "dm")) (arm (PCon "Some" PWild) () (EVar "True")) (arm (PCon "None") () (EApp (EApp (EVar "bucketRecvMatch") (EVar "rest")) (EVar "dm"))))) (arm (PList) () (EApp (EApp (EVar "bucketRecvMatch") (EVar "rest")) (EVar "dm")))))
(DTypeSig true "checkCallObligationsU" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "ImplUniverse") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit"))))))
(DFunDef false "checkCallObligationsU" ((PVar "mctx") (PVar "deferNonGround") (PVar "univ") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "o") (PVar "rest"))) (EBlock (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (DoLet false false (PVar "occs") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))) (DoLet false false (PVar "loc") (EFieldAccess (EVar "o") "loc")) (DoExpr (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpExactReturn" (PVar "request")) () (EBlock (DoExpr (EIf (EApp (EApp (EVar "methodReturnAmbiguousWithoutGiven") (EVar "mctx")) (EVar "request")) (EApp (EApp (EApp (EApp (EVar "pushAmbiguityAt") (EVar "mctx")) (EVar "False")) (EVar "loc")) (EApp (EVar "ambiguousImplMsg") (EFieldAccess (EFieldAccess (EVar "request") "mrrIface") "irName"))) (EMatch (EApp (EApp (EVar "methodReturnWanted") (EVar "mctx")) (EVar "request")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EVar "consumeExactReturnOutcome") (EVar "mctx")) (EVar "univ")) (EVar "request")) (EApp (EApp (EVar "solveExactReturnOnce") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "request")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkOneCallObligation") (EVar "mctx")) (EVar "deferNonGround")) (EVar "univ")) (EVar "iface")) (EVar "occs")) (EVar "loc")) (EFieldAccess (EVar "o") "uoScope")))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "noteMethodReturnTrace") (EVar "mctx")) (EVar "MRTChecked")) (EVar "request")) (EVar "None")) (EListLit))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkOneCallObligation") (EVar "mctx")) (EVar "deferNonGround")) (EVar "univ")) (EVar "iface")) (EVar "occs")) (EVar "loc")) (EFieldAccess (EVar "o") "uoScope"))))) (DoExpr (EApp (EApp (EApp (EVar "noteNumericObligationChecked") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")) (EVar "occs"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "consumeExactReturnOutcome" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "MethodReturnRequest") (TyFun (TyCon "MethodReturnResolution") (TyCon "Unit"))))))
(DFunDef false "consumeExactReturnOutcome" ((PVar "mctx") (PVar "univ") (PVar "request") (PVar "resolution")) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "methodReturnResolutionValid") (EVar "mctx")) (EVar "request")) (EVar "resolution"))) (EApp (EVar "panic") (ELit (LString "ordinary return solver outcome failed validation"))) (EMatch (EFieldAccess (EVar "resolution") "mrrOutcome") (arm (PCon "Solved" (POr (PCon "GivenEvidence" PWild) (PCon "SuperclassEvidence" PWild PWild))) () (EApp (EApp (EApp (EApp (EApp (EVar "reportGivenAnswer") (EApp (EVar "siteFor") (EVar "mctx"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "resolution") "mrrWanted") "predicate") "predicateInterface")) (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "resolution") "mrrWanted") "predicate") "predicateArguments"))) (EFieldAccess (EVar "request") "mrrLoc")) (EFieldAccess (EVar "request") "mrrScope"))) (arm (PCon "Solved" (PCon "InstanceEvidence" PWild PWild (PVar "prerequisites") PWild)) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "reportSelectedHeadRows") (EApp (EVar "siteFor") (EVar "mctx"))) (EFieldAccess (EVar "request") "mrrLoc")) (EFieldAccess (EFieldAccess (EVar "resolution") "mrrWanted") "predicate")) (EFieldAccess (EVar "resolution") "mrrSelectedRow"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkSelectedReqs") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "univ")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "resolution") "mrrWanted") "predicate") "predicateInterface")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "resolution") "mrrWanted") "predicate") "predicateArguments")) (EFieldAccess (EVar "request") "mrrLoc")) (EFieldAccess (EVar "request") "mrrScope")) (EApp (EApp (EMethodRef "map") (EVar "prerequisiteObligation")) (EVar "prerequisites")))))) (arm (PCon "Deferred" PWild PWild) () (ELit LUnit)) (arm (PCon "Insoluble" (PVar "wanted") (PCon "MissingInstance")) () (EBlock (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "wanted") "predicate") "predicateInterface")) (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EFieldAccess (EFieldAccess (EVar "wanted") "predicate") "predicateArguments"))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EVar "goalIsAmbiguous") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "request") "mrrScope")) (EApp (EApp (EApp (EApp (EApp (EVar "reportRefusedGoal") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "request") "mrrLoc")) (EFieldAccess (EVar "request") "mrrScope")) (EApp (EApp (EApp (EApp (EVar "pushNoImplError") (EVar "mctx")) (EVar "iface")) (EFieldAccess (EVar "request") "mrrLoc")) (EVar "args")))))) (arm (PCon "Insoluble" PWild (PCon "AmbiguousInstances" PWild)) () (EApp (EVar "panic") (ELit (LString "ordinary return solver produced an unrendered ambiguity")))) (arm (PCon "Insoluble" PWild (PCon "ResolutionCycle" PWild)) () (EApp (EVar "panic") (ELit (LString "ordinary return solver produced an unrendered cycle")))))))
(DTypeSig false "reportSelectedHeadRows" (TyFun (TyCon "SiteCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ClassPredicate") (TyFun (TyApp (TyCon "Option") (TyCon "ImplRow")) (TyCon "Unit"))))))
(DFunDef false "reportSelectedHeadRows" ((PVar "_sx") PWild PWild (PCon "None")) (ELit LUnit))
(DFunDef false "reportSelectedHeadRows" ((PVar "sx") (PVar "loc") (PVar "wanted") (PCon "Some" (PVar "row"))) (EApp (EApp (EApp (EApp (EApp (EVar "holdRowHead") (EVar "sx")) (EVar "loc")) (EFieldAccess (EVar "wanted") "predicateInterface")) (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EFieldAccess (EVar "wanted") "predicateArguments"))) (EVar "row")))
(DTypeSig false "holdRowHead" (TyFun (TyCon "SiteCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyCon "Unit")))))))
(DFunDef false "holdRowHead" ((PVar "sx") (PVar "loc") (PVar "iface") (PVar "args") (PVar "row")) (EMatch (EApp (EApp (EApp (EVar "headScopeAt") (EFieldAccess (EVar "sx") "sxModule")) (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "args")) (arm (PCon "HeadRowsDiffer") () (EApp (EApp (EApp (EApp (EVar "reportHeadRowsDiffer") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (EVar "iface")) (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "args"))) (arm (PCon "HeadHolds" (PVar "subst")) () (EApp (EApp (EApp (EApp (EApp (EVar "reportHeadQualifiers") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (EVar "iface")) (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "subst")) (EVar "args"))) (arm (PCon "HeadShapeDiffers") () (ELit LUnit))))
(DTypeSig false "reportGivenAnswer" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))
(DFunDef false "reportGivenAnswer" ((PVar "sx") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EMatch (EApp (EApp (EApp (EApp (EVar "givenVectorAt") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "iface")) (EVar "args")) (EVar "scope")) (arm (PCon "Some" (PVar "given")) () (EApp (EApp (EApp (EApp (EVar "reportGivenQualifiers") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (EVar "iface")) (EVar "given")) (EVar "args"))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig true "settleScopeQualifiers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "settleScopeQualifiers" ((PVar "mctx") (PVar "implMark") (PVar "oblMark")) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "settleObligationQualifiers") (EVar "mctx"))) (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "implMark")))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "settleObligationQualifiers") (EVar "mctx"))) (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EVar "oblMark"))))))
(DTypeSig false "settleObligationQualifiers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "UObligation") (TyCon "Unit"))))
(DFunDef false "settleObligationQualifiers" ((PVar "mctx") (PVar "o")) (EApp (EApp (EApp (EApp (EVar "settleGoalQualifiers") (ERecordUpdate (EApp (EVar "siteFor") (EVar "mctx")) ((fa "sxSite" (EFieldAccess (EVar "o") "loc"))))) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))))
(DTypeSig false "checkSelectedReqs" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyCon "Unit")))))))))
(DFunDef false "checkSelectedReqs" ((PVar "sx") (PVar "univ") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope") (PVar "reqs")) (EBlock (DoLet false false (PVar "start") (EApp (EVar "reqWalkStart") (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EFieldAccess (EVar "sx") "sxModule")) (EVar "loc")) (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "start")) (EVar "iface")) (EVar "args"))) (arm (PCon "Some" (PVar "entered")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkReqObligations") (EVar "sx")) (EVar "univ")) (EVar "entered")) (EVar "loc")) (EVar "scope")) (EVar "reqs"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkSuperGoalReqs") (EVar "sx")) (EVar "univ")) (EVar "start")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope"))))) (arm (PCon "None") () (ELit LUnit))))))
(DTypeSig false "prerequisiteObligation" (TyFun (TyCon "PrerequisiteEvidence") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "prerequisiteObligation" ((PVar "prerequisite")) (ETuple (EFieldAccess (EVar "prerequisite") "prerequisiteInterface") (EFieldAccess (EVar "prerequisite") "prerequisiteArguments")))
(DTypeSig false "noteNumericObligationChecked" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))
(DFunDef false "noteNumericObligationChecked" ((PVar "gctx") (PVar "o") (PVar "occs")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "numericPredicateTraceOn") (EVar "gctx")) (ELit LUnit))) (ELit LUnit) (EMatch (ETuple (EFieldAccess (EVar "o") "prov") (EFieldAccess (EVar "o") "oblProj")) (arm (PTuple PWild (PCon "OpNumLit" PWild)) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteNumericPredicateTrace") (EVar "gctx")) (EVar "NPTChecked")) (ERecordCreate "ClassPredicate" ((fa "predicateInterface" (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (fa "predicateArguments" (EFieldAccess (EFieldAccess (EVar "o") "pred") "args"))))) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EVar "o") "loc")) (EVar "None")) (EVar "None")) (EListLit))) (arm (PTuple (PCon "POperator") PWild) () (EBlock (DoLet false false (PVar "predicate") (ERecordCreate "ClassPredicate" ((fa "predicateInterface" (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (fa "predicateArguments" (EVar "occs"))))) (DoExpr (EIf (EApp (EApp (EVar "sameIfaceDecl") (EFieldAccess (EVar "predicate") "predicateInterface")) (EApp (EApp (EVar "builtinIfaceRef") (EVar "gctx")) (EVar "BNum"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteNumericPredicateTrace") (EVar "gctx")) (EVar "NPTChecked")) (EVar "predicate")) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EVar "o") "loc")) (EVar "None")) (EVar "None")) (EListLit)) (ELit LUnit))))) (arm PWild () (ELit LUnit)))))
(DTypeSig false "checkOneCallObligation" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))))
(DFunDef false "checkOneCallObligation" ((PVar "mctx") (PVar "deferNonGround") (PVar "univ") (PVar "iface") (PVar "occs") (PVar "loc") (PVar "scope")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EVar "occs"))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "args")) (ELit LUnit) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "Num"))) (EApp (EApp (EVar "anyListM") (EVar "numUnimplementableHead")) (EVar "args"))) (EApp (EApp (EApp (EApp (EVar "pushNoImplError") (EVar "mctx")) (EVar "iface")) (EVar "loc")) (EVar "args")) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "Num"))) (EApp (EVar "not") (EApp (EApp (EVar "builtinClassPresent") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "BNum")))) (ELit LUnit) (EMatch (EApp (EApp (EApp (EApp (EVar "givenVectorAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args")) (EVar "scope")) (arm (PCon "Some" (PVar "given")) () (EApp (EApp (EApp (EApp (EVar "reportGivenQualifiers") (ERecordUpdate (EApp (EVar "siteFor") (EVar "mctx")) ((fa "sxSite" (EVar "loc"))))) (EVar "iface")) (EVar "given")) (EVar "args"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkUngivenCall") (EVar "mctx")) (EVar "deferNonGround")) (EVar "univ")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope"))))))))))
(DTypeSig false "checkUngivenCall" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))))
(DFunDef false "checkUngivenCall" ((PVar "mctx") (PVar "deferNonGround") (PVar "univ") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EIf (EApp (EVar "not") (EApp (EVar "allConcreteHeads") (EVar "args"))) (EBlock (DoExpr (EIf (EApp (EVar "not") (EVar "deferNonGround")) (EApp (EApp (EApp (EApp (EApp (EVar "checkUndeterminedObligations") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "holdReducedGoal") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "univ")) (EApp (EVar "reqWalkStart") (ELit LUnit))) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope")))) (EMatch (EApp (EApp (EApp (EVar "oblCallVerdict") (EVar "univ")) (EVar "iface")) (EVar "args")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PCon "True")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkNestedReqs") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "univ")) (EApp (EVar "reqWalkStart") (ELit LUnit))) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope"))) (arm (PCon "Some" (PCon "False")) () (EApp (EApp (EApp (EApp (EApp (EVar "checkOneCallObligationNoImpl") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope"))))))
(DTypeSig false "checkOneCallObligationNoImpl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))
(DFunDef false "checkOneCallObligationNoImpl" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EIf (EApp (EApp (EApp (EApp (EVar "goalDefersOpenWorld") (EVar "mctx")) (EVar "scope")) (EVar "iface")) (EVar "args")) (ELit LUnit) (EIf (EApp (EApp (EDictApp "any") (EApp (EVar "isPoisoned") (EVar "mctx"))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (ELit LUnit) (EIf (EApp (EApp (EApp (EApp (EVar "goalIsAmbiguous") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope")) (EApp (EApp (EApp (EApp (EApp (EVar "reportRefusedGoal") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope")) (EApp (EApp (EApp (EApp (EVar "reportNumOrNoImpl") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "loc"))))))
(DTypeSig false "oblCallVerdict" (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Bool"))))))
(DFunDef false "oblCallVerdict" ((PVar "univ") (PVar "iface") (PList (PVar "a0"))) (EBlock (DoLet false false (PVar "cb") (EApp (EApp (EApp (EVar "univConcreteBucket") (EVar "univ")) (EVar "iface")) (EApp (EVar "headTyconMono") (EVar "a0")))) (DoExpr (EIf (EApp (EApp (EVar "bucketAnyLonger") (EVar "cb")) (ELit (LInt 1))) (EVar "None") (EBlock (DoLet false false (PVar "hb") (EApp (EApp (EVar "univHeadless") (EVar "univ")) (EVar "iface"))) (DoExpr (EIf (EApp (EApp (EVar "bucketAnyLonger") (EVar "hb")) (ELit (LInt 1))) (EVar "None") (EApp (EVar "Some") (EBinOp "||" (EApp (EApp (EVar "bucketRecvMatch") (EVar "cb")) (EVar "a0")) (EApp (EApp (EVar "bucketRecvMatch") (EVar "hb")) (EVar "a0")))))))))))
(DFunDef false "oblCallVerdict" ((PVar "univ") (PVar "iface") (PVar "args")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "implMatchesU") (EVar "univ")) (EVar "iface")) (EVar "args"))))
(DTypeSig false "bucketAnyLonger" (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "bucketAnyLonger" ((PVar "rows") (PVar "n")) (EApp (EApp (EVar "anyList") (ELam ((PVar "row")) (EBinOp ">" (EApp (EVar "listLen") (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "n")))) (EVar "rows")))
(DTypeSig false "checkUndeterminedObligations" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))
(DFunDef false "checkUndeterminedObligations" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EBlock (DoLet false false (PVar "rigidIds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "undeterminedGoalExempt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope"))) (EApp (EVar "isEmptyL") (EApp (EApp (EVar "sigCellsOf") (EVar "rigidIds")) (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args"))))) (EApp (EApp (EApp (EApp (EApp (EVar "reportRefusedGoal") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope")) (ELit LUnit)))))
(DTypeSig false "reportRefusedGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))
(DFunDef false "reportRefusedGoal" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportUndeterminedGoal") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EListLit))) (EVar "iface")) (EVar "args")) (EVar "scope")) (EVar "loc")))
(DTypeSig false "goalIsAmbiguous" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyCon "Bool"))))))
(DFunDef false "goalIsAmbiguous" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "scope")) (EBlock (DoLet false false (PVar "rigidIds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (arm (PList) () (EVar "False")) (arm (PVar "unifying") () (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEmptyL") (EApp (EApp (EVar "sigCellsOf") (EVar "rigidIds")) (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args")))) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "goalJudgedElsewhere") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope")))) (EApp (EVar "reachesMany") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "verdictReach") (EVar "mctx")) (EVar "rigidIds")) (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EListLit))) (EVar "iface")) (EVar "args")) (EVar "scope")) (EVar "unifying")))))))))
(DTypeSig false "reachesMany" (TyFun (TyCon "GoalReach") (TyCon "Bool")))
(DFunDef false "reachesMany" ((PCon "ReachMany")) (EVar "True"))
(DFunDef false "reachesMany" (PWild) (EVar "False"))
(DTypeSig false "verdictCandidates" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalWindow") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))) (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))))))))
(DFunDef false "verdictCandidates" ((PVar "mctx") (PVar "window") (PVar "args") (PVar "unifying")) (EMatch (EApp (EApp (EApp (EApp (EVar "determinationCandidates") (EVar "mctx")) (EVar "window")) (EVar "args")) (EVar "unifying")) (arm (PList) () (EApp (EApp (EVar "filterList") (ELam ((PVar "cand")) (EApp (EApp (EVar "rowCountsFor") (EVar "args")) (EApp (EVar "fst") (EVar "cand"))))) (EVar "unifying"))) (arm (PVar "counted") () (EVar "counted"))))
(DTypeSig false "verdictReach" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "GoalWindow") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))) (TyCon "GoalReach")))))))))
(DFunDef false "verdictReach" ((PVar "mctx") (PVar "rigidIds") (PVar "window") (PVar "iface") (PVar "args") (PVar "scope") (PVar "unifying")) (EMatch (EApp (EApp (EVar "goalReach") (EVar "args")) (EApp (EApp (EApp (EApp (EVar "verdictCandidates") (EVar "mctx")) (EVar "window")) (EVar "args")) (EVar "unifying"))) (arm (PCon "ReachOne" (PVar "row")) ((GBool (EApp (EApp (EApp (EApp (EApp (EApp (EVar "givenRulesOut") (EVar "mctx")) (EVar "rigidIds")) (EVar "iface")) (EVar "args")) (EVar "scope")) (EVar "row")))) (EVar "ReachMany")) (arm (PVar "reach") () (EVar "reach"))))
(DTypeSig true "undeterminedGoalExempt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyCon "Bool"))))))
(DFunDef false "undeterminedGoalExempt" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "scope")) (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "goalJudgedElsewhere") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope")) (EApp (EApp (EVar "allList") (EApp (EVar "declaredOblArgOk") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "deferrableVarIds") "value"))))) (EVar "args"))))
(DTypeSig false "goalJudgedElsewhere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyCon "Bool"))))))
(DFunDef false "goalJudgedElsewhere" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "scope")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "Num"))) (EApp (EVar "monoVectorClosed") (EVar "args"))) (EApp (EApp (EDictApp "any") (EApp (EVar "isPoisoned") (EVar "mctx"))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EApp (EApp (EApp (EApp (EVar "goalGivenAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args")) (EVar "scope"))))
(DTypeSig false "reportUndeterminedGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "GoalWindow") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))))))
(DFunDef false "reportUndeterminedGoal" ((PVar "mctx") (PVar "rigidIds") (PVar "window") (PVar "iface") (PVar "args") (PVar "scope") (PVar "loc")) (EMatch (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (arm (PList) () (EApp (EApp (EApp (EApp (EApp (EVar "reportUndeterminedNoImpl") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EVar "reachableGivens") (EVar "mctx")) (EVar "rigidIds")) (EVar "iface")) (EVar "args")) (EVar "scope"))) (EVar "iface")) (EVar "args")) (EVar "loc"))) (arm (PVar "unifying") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportIfMany") (EVar "mctx")) (EVar "rigidIds")) (EVar "window")) (EVar "iface")) (EVar "args")) (EVar "scope")) (EVar "loc")) (EVar "unifying")))))
(DTypeSig false "reportIfMany" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "GoalWindow") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))) (TyCon "Unit"))))))))))
(DFunDef false "reportIfMany" ((PVar "mctx") (PVar "rigidIds") (PVar "window") (PVar "iface") (PVar "args") (PVar "scope") (PVar "loc") (PVar "unifying")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "verdictReach") (EVar "mctx")) (EVar "rigidIds")) (EVar "window")) (EVar "iface")) (EVar "args")) (EVar "scope")) (EVar "unifying")) (arm (PCon "ReachMany") () (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EApp (EVar "verdictCandidates") (EVar "mctx")) (EVar "window")) (EVar "args")) (EVar "unifying")) (EApp (EMethodRef "map") (EBinOp ">>" (EVar "fst") (EVar "ieRowTys")))) (EApp (EApp (EApp (EApp (EApp (EVar "pushBoundaryAmbiguity") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EVar "loc")) (EFieldAccess (EVar "iface") "irName")))) (arm (PCon "ReachOne" (PVar "row")) () (EApp (EApp (EApp (EApp (EVar "noteVerdictRow") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "row"))) (arm (PCon "ReachNone") () (ELit LUnit))))
(DTypeSig false "noteVerdictRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyCon "Unit"))))))
(DFunDef false "noteVerdictRow" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "row")) (EIf (EBinOp "&&" (EApp (EApp (EVar "rowHeadMatchesShape") (EVar "args")) (EVar "row")) (EApp (EVar "isNone") (EApp (EApp (EApp (EVar "determinedGoalInstance") (EVar "mctx")) (EVar "iface")) (EVar "args")))) (EApp (EApp (EApp (EVar "fileDeterminedRow") (EVar "mctx")) (EVar "row")) (EVar "args")) (ELit LUnit)))
(DTypeSig true "reportUndeterminedNoImpl" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))))
(DFunDef false "reportUndeterminedNoImpl" ((PVar "mctx") (PVar "givens") (PVar "iface") (PVar "args") (PVar "loc")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "undeterminedNoImpl") (EVar "mctx")) (EVar "givens")) (EVar "iface")) (EVar "args")) (EVar "loc"))) (DoExpr (EApp (EApp (EVar "poisonVars") (EVar "mctx")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))))
(DTypeSig false "undeterminedNoImpl" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))))
(DFunDef false "undeterminedNoImpl" ((PVar "mctx") PWild (PVar "iface") (PList (PVar "a")) (PVar "loc")) (EBlock (DoLet false false (PVar "shown") (EIf (EApp (EVar "isUnboundTvar") (EVar "a")) (EListLit (EVar "a")) (EApp (EApp (EApp (EVar "withHoles") (EFieldAccess (EVar "mctx") "mcGraph")) (ELam (PWild) (EVar "True"))) (EListLit (EVar "a"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "pushUndeterminedNoImpl") (EVar "mctx")) (EVar "iface")) (EVar "loc")) (EListLit (EVar "a"))) (EVar "shown")))))
(DFunDef false "undeterminedNoImpl" ((PVar "mctx") (PVar "givens") (PVar "iface") (PVar "args") (PVar "loc")) (EIf (EApp (EApp (EApp (EVar "malformedImplAnswers") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EApp (EApp (EVar "noteMalformedImplAnswer") (EVar "mctx")) (EVar "loc")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TNoImpl")) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "undeterminedNoImplMsg") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "ifaceLabelHere") (EVar "mctx")) (EVar "iface"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "typesHere") (EVar "mctx"))) (EVar "givens"))) (EApp (EApp (EVar "typesHere") (EVar "mctx")) (EVar "args")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "rejectUndeterminedVectors" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))))
(DFunDef false "rejectUndeterminedVectors" ((PVar "mctx") (PVar "rigidIds") (PVar "liveIds") (PVar "implObls") (PVar "callObls")) (EBlock (DoLet false false (PVar "obls") (EBinOp "++" (EVar "implObls") (EVar "callObls"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "obls")) (EBlock (DoLet false false (PVar "window") (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "obls"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "o")) (EApp (EApp (EApp (EApp (EApp (EVar "undeterminedVectorVerdict") (EVar "mctx")) (EVar "rigidIds")) (EVar "liveIds")) (EVar "window")) (EVar "o")))) (EVar "obls")))) (ELit LUnit)))))
(DTypeSig true "rejectUnsuppliedCalls" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "rejectUnsuppliedCalls" ((PVar "mctx") (PVar "declaredIds") (PVar "goals")) (EBlock (DoLet false false (PVar "window") (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "goals"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "monoVectorClosed") (EVar "args")) (EApp (EApp (EApp (EApp (EVar "goalGivenAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "declaredIds")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportUndeterminedGoal") (EVar "mctx")) (EVar "declaredIds")) (EVar "window")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EVar "o") "loc"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "holdAnsweredGoal") (EVar "window")) (EApp (EVar "siteFor") (EVar "mctx"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "residualUnivRef") "value")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "loc")) (EFieldAccess (EVar "o") "uoScope"))))))))) (EVar "goals")))))
(DTypeSig false "holdAnsweredGoal" (TyFun (TyCon "GoalWindow") (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))))
(DFunDef false "holdAnsweredGoal" ((PVar "window") (PVar "sx") (PVar "univ") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "holdDeterminedGoal") (EVar "window")) (EVar "AndSupers")) (EVar "sx")) (EVar "univ")) (EApp (EVar "reqWalkStart") (ELit LUnit))) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope")))
(DTypeSig true "undeterminedVectorVerdict" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "GoalWindow") (TyFun (TyCon "UObligation") (TyCon "Unit")))))))
(DFunDef false "undeterminedVectorVerdict" ((PVar "mctx") (PVar "rigidIds") (PVar "liveIds") (PVar "window") (PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "ids") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (DoLet false false (PVar "isLive") (ELam ((PVar "i")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "liveIds")))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EVar "undeterminedGoalExempt") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")) (ELit LUnit) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "boundaryOwnsOpen") (EVar "mctx")) (EVar "rigidIds")) (EVar "i")))) (EVar "ids")) (EIf (EApp (EApp (EVar "anyList") (EVar "isLive")) (EVar "ids")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "quiescentGoalsRef")) (EBinOp "::" (ETuple (EVar "rigidIds") (EVar "window") (EVar "o")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "quiescentGoalsRef") "value"))) (EIf (EApp (EVar "isEmptyL") (EApp (EApp (EVar "sigCellsOf") (EVar "rigidIds")) (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportUndeterminedGoal") (EVar "mctx")) (EVar "rigidIds")) (EVar "window")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EVar "o") "loc")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportMixedGoalAmbiguity") (EVar "mctx")) (EVar "rigidIds")) (EVar "window")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EVar "o") "loc")))) (EIf (EApp (EApp (EVar "anyList") (EVar "isLive")) (EVar "ids")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "heldLiveGoalsRef")) (EBinOp "::" (ETuple (EVar "rigidIds") (EVar "window") (EVar "o")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "heldLiveGoalsRef") "value"))) (ELit LUnit)))))))
(DTypeSig true "defaultLiveNumRoots" (TyFun (TyCon "ModuleCtx") (TyCon "Unit")))
(DFunDef false "defaultLiveNumRoots" ((PVar "mctx")) (EBlock (DoLet false false (PVar "g") (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun")) (DoLet false false (PVar "roots") (EFieldAccess (EFieldAccess (EVar "g") "liveNumRoots") "value")) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "roots")) (EBlock (DoLet false false (PVar "guard") (EApp (EApp (EVar "armNumGuard") (EFieldAccess (EVar "mctx") "mcGraph")) (ERecordCreate "NumGuard" ((fa "ngGoals" (EFieldAccess (EFieldAccess (EVar "g") "liveNumGoals") "value")) (fa "ngRigidIds" (EVar "omEmpty")) (fa "ngOuterBelow" (EVar "None")))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TVar" (PVar "cell")) () (EBlock (DoLet false false (PVar "id") (EApp (EVar "tyvarId") (EVar "cell"))) (DoLet false false (PVar "loc") (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "liveNumGoalOn") (EVar "id")) (EFieldAccess (EFieldAccess (EVar "g") "liveNumGoals") "value"))) (EVar "snd"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "groundOrWithhold") (EApp (EApp (EVar "dynAtIfSome") (EVar "loc")) (EApp (EVar "dynFor") (EVar "mctx")))) (EDictApp "guard")) (EVar "id")) (EVar "m"))))) (arm PWild () (ELit LUnit))))) (EVar "roots")))) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "liveRoots")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "liveNumRoots")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "liveNumGoals")) (EListLit)))))
(DTypeSig false "reportMixedGoalAmbiguity" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "GoalWindow") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))))))
(DFunDef false "reportMixedGoalAmbiguity" ((PVar "mctx") (PVar "rigidIds") (PVar "window") (PVar "iface") (PVar "args") (PVar "scope") (PVar "loc")) (EBinOp "|>" (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "omEmpty")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportIfMany") (EVar "mctx")) (EVar "rigidIds")) (EVar "window")) (EVar "iface")) (EVar "args")) (EVar "scope")) (EVar "loc"))))
(DTypeSig true "prerequisiteOnWalk" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk")))))))
(DFunDef false "prerequisiteOnWalk" ((PVar "mctx") (PVar "walk") (PVar "g")) (EBlock (DoLet false false (PVar "step") (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EFieldAccess (EFieldAccess (EVar "g") "pred") "iface")) (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EFieldAccess (EFieldAccess (EVar "g") "pred") "args")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EVar "mctx")) (EFieldAccess (EVar "g") "loc")) (EVar "step")) (arm (PCon "Some" (PVar "next")) () (EListLit (ETuple (EVar "g") (EVar "next")))) (arm (PCon "None") () (EListLit))))))
(DTypeSig true "rejectWithheldAmbiguity" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit"))))))
(DFunDef false "rejectWithheldAmbiguity" ((PVar "_mctx") PWild (PList) PWild) (ELit LUnit))
(DFunDef false "rejectWithheldAmbiguity" ((PVar "mctx") (PVar "rigidIds") (PVar "withheld") (PVar "obls")) (EMatch (EApp (EApp (EApp (EVar "withheldGoals") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "withheld")) (EVar "obls")) (arm (PList) () (ELit LUnit)) (arm (PVar "held") () (EBlock (DoLet false false (PVar "window") (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "obls"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "o")) (EApp (EApp (EApp (EApp (EVar "withheldVectorVerdict") (EVar "mctx")) (EVar "rigidIds")) (EVar "window")) (EVar "o")))) (EVar "held")))))))
(DTypeSig false "withheldGoals" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "UObligation"))))))
(DFunDef false "withheldGoals" ((PVar "gctx") (PVar "withheld") (PVar "obls")) (EBlock (DoLet false false (PVar "heldIds") (EApp (EApp (EVar "idSetOf") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "withheld"))) (EVar "Map.empty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "heldIds")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o")))))) (EVar "obls")))))
(DTypeSig false "withheldVectorVerdict" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "GoalWindow") (TyFun (TyCon "UObligation") (TyCon "Unit"))))))
(DFunDef false "withheldVectorVerdict" ((PVar "mctx") (PVar "rigidIds") (PVar "window") (PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "undeterminedGoalExempt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope"))) (EBinOp "|>" (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportIfMany") (EVar "mctx")) (EVar "rigidIds")) (EVar "window")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EVar "o") "loc"))) (ELit LUnit)))))
(DTypeSig false "hasVectorArgs" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyCon "Bool"))))
(DFunDef false "hasVectorArgs" ((PVar "gctx") (PVar "o")) (EBinOp ">=" (EApp (EVar "listLen") (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o"))) (ELit (LInt 2))))
(DTypeSig false "withHoles" (TyFun (TyCon "GraphCtx") (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "withHoles" ((PVar "gctx") (PVar "open") (PVar "args")) (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "open") (EApp (EVar "tyvarId") (EVar "c"))))) (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args")))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EVar "substMono") (EVar "gctx")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (ETuple (EApp (EVar "tyvarId") (EVar "c")) (EApp (EVar "TRigid") (ELit (LString "_")))))) (EVar "cells"))) (EListLit)) (EListLit))) (EVar "args")))))
(DTypeSig false "undeterminedNoImplMsg" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String"))))))
(DFunDef false "undeterminedNoImplMsg" ((PVar "gctx") (PVar "iface") (PVar "givens") (PVar "args")) (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EApp (EVar "withHoles") (EVar "gctx")) (ELam (PWild) (EVar "True"))) (EVar "args"))) (DoLet false false (PVar "positions") (EApp (EVar "indexed") (EVar "args"))) (DoLet false false (PVar "fixed") (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EVar "monoClosed") (EApp (EVar "snd") (EVar "p"))))) (EVar "positions"))) (DoLet false false (PVar "open") (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EVar "monoClosed") (EApp (EVar "snd") (EVar "p")))))) (EVar "positions"))) (DoLet false false (PVar "head") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no impl of ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " for "))) (EApp (EVar "$core.display") (EApp (EVar "ppPredArgsShared") (EVar "shown")))) (ELit (LString "")))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "givens")) (EBlock (DoLet false false (PVar "stated") (EApp (EApp (EVar "join") (ELit (LString " and "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "given")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "ppPredArgsShared") (EVar "given")))) (ELit (LString "`"))))) (EVar "givens")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "stated"))) (ELit (LString " is in scope, but nothing here makes `_` the type it has there, so annotate this use with that type"))))) (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "fixed")) (EApp (EApp (EVar "allList") (ELam ((PVar "p")) (EApp (EVar "isBareTyvarMono") (EApp (EVar "snd") (EVar "p"))))) (EVar "open"))) (EBlock (DoLet false false (PVar "has") (EApp (EApp (EVar "join") (ELit (LString " and "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "ppMonosShared") (EListLit (EApp (EVar "snd") (EVar "p")))))) (ELit (LString "` in its "))) (EApp (EVar "$core.display") (EApp (EVar "ordinalWord") (EApp (EVar "fst") (EVar "p"))))) (ELit (LString " position"))))) (EVar "fixed")))) (DoLet false false (PVar "free") (EApp (EApp (EVar "join") (ELit (LString " and "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EVar "ordinalWord") (EApp (EVar "fst") (EVar "p"))))) (EVar "open")))) (DoLet false false (PVar "noun") (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "open")) (ELit (LInt 1))) (ELit (LString "position")) (ELit (LString "positions")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "; no impl of `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` has "))) (EApp (EVar "$core.display") (EVar "has"))) (ELit (LString ", so no type for the "))) (EApp (EVar "$core.display") (EVar "free"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "noun"))) (ELit (LString " can satisfy it"))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "; no impl of `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` has that shape, so no type for `_` can satisfy it"))))))))
(DTypeSig true "checkWrittenContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "checkWrittenContext" ((PVar "mctx") (PVar "ctx") (PVar "obls")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "ctx") "wcRigid")) (ELit (LInt 0))) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EDictApp "each") (ELam ((PVar "o")) (EApp (EApp (EApp (EVar "checkWrittenGoal") (EVar "mctx")) (EVar "ctx")) (EVar "o")))) (EVar "obls")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "checkWrittenGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyCon "UObligation") (TyCon "Unit")))))
(DFunDef false "checkWrittenGoal" ((PVar "mctx") (PVar "ctx") (PVar "o")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "judgeWrittenGoal") (EVar "mctx")) (EVar "ctx")) (EVar "o"))) (DoLet false false (PVar "args") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "goalIsOpen") (EVar "ctx")) (EVar "args")) (EApp (EApp (EVar "mentionsDeclared") (EVar "ctx")) (EVar "args"))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "heldWrittenGoalsRef")) (EBinOp "::" (ERecordCreate "HeldWrittenGoal" ((fa "hwContext" (EVar "ctx")) (fa "hwGoal" (EVar "o")) (fa "hwFrozen" (EApp (EApp (EApp (EVar "frozenAnnotationGoal") (EVar "mctx")) (EVar "ctx")) (EVar "o"))))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "heldWrittenGoalsRef") "value"))) (ELit LUnit)))))
(DTypeSig false "mentionsDeclared" (TyFun (TyCon "WrittenContext") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "mentionsDeclared" ((PVar "ctx") (PVar "args")) (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EFieldAccess (EVar "ctx") "wcVars")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))
(DTypeSig false "goalIsOpen" (TyFun (TyCon "WrittenContext") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "goalIsOpen" ((PVar "ctx") (PVar "args")) (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EFieldAccess (EVar "ctx") "wcRigid"))))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))
(DTypeSig false "frozenAnnotationGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyCon "UObligation") (TyApp (TyCon "Option") (TyTuple (TyCon "WrittenContext") (TyCon "UObligation")))))))
(DFunDef false "frozenAnnotationGoal" ((PVar "mctx") (PVar "ctx") (PVar "o")) (EMatch (EFieldAccess (EVar "ctx") "wcBinder") (arm (POr (PCon "DeclaredBySignature") (PCon "DeclaredByMethod" PWild PWild)) () (EVar "None")) (arm (PCon "DeclaredByAnnotation" PWild) () (EBlock (DoLet false false (PVar "declared") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple PWild PWild (PVar "vars"))) (EApp (EApp (EVar "sigCellsOf") (EFieldAccess (EVar "ctx") "wcVars")) (EApp (EApp (EDictApp "flatMap") (EBinOp ">>" (EVar "snd") (EVar "monoVarCells"))) (EVar "vars"))))) (EFieldAccess (EVar "ctx") "wcVarMaps"))) (DoLet false false (PVar "fresh") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (ETuple (EApp (EVar "tyvarId") (EVar "c")) (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit))))) (EVar "declared"))) (DoLet false false (PVar "freeze") (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "fresh")) (EListLit)) (EListLit))) (DoLet false false (PVar "ids") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EApp (EApp (EDictApp "flatMap") (EBinOp ">>" (EVar "snd") (EVar "monoUnboundIds"))) (EVar "fresh")))) (EVar "omEmpty"))) (DoExpr (EApp (EVar "Some") (ETuple (ERecordUpdate (EVar "ctx") ((fa "wcVarMaps" (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "name") (PVar "ty") (PVar "vars"))) (ETuple (EVar "name") (EVar "ty") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "v") (PVar "m"))) (ETuple (EVar "v") (EApp (EVar "freeze") (EVar "m"))))) (EVar "vars"))))) (EFieldAccess (EVar "ctx") "wcVarMaps"))) (fa "wcVars" (EVar "ids")) (fa "wcRigid" (EVar "ids")) (fa "wcGivens" (EApp (EApp (EMethodRef "map") (EApp (EVar "slotAt") (EVar "freeze"))) (EFieldAccess (EVar "ctx") "wcGivens"))))) (ERecordUpdate (EVar "o") ((fa "pred" (ERecordCreate "Predicate" ((fa "iface" (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (fa "args" (EApp (EApp (EMethodRef "map") (EVar "freeze")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))))))) (fa "oblProj" (EVar "OpProjected")))))))))))
(DTypeSig false "slotAt" (TyFun (TyFun (TyCon "Mono") (TyCon "Mono")) (TyFun (TyCon "PredicateSlot") (TyCon "PredicateSlot"))))
(DFunDef false "slotAt" ((PVar "f") (PVar "slot")) (EMatch (EFieldAccess (EVar "slot") "psArgs") (arm (PCon "PSArgsKnown" (PVar "args")) () (ERecordUpdate (EVar "slot") ((fa "psArgs" (EApp (EVar "PSArgsKnown") (EApp (EApp (EMethodRef "map") (EVar "f")) (EVar "args"))))))) (arm (PCon "PSArgsUnknown") () (EVar "slot"))))
(DTypeSig true "settleWrittenGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyCon "List") (TyTuple (TyCon "WrittenContext") (TyCon "UObligation"))))))
(DFunDef false "settleWrittenGoals" ((PVar "mctx") (PVar "liveIds")) (EBlock (DoLet false false (PVar "held") (EApp (EVar "reverse") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "heldWrittenGoalsRef") "value"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "heldWrittenGoalsRef")) (EListLit))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (EApp (EApp (EVar "settleWrittenGoal") (EVar "mctx")) (EVar "liveIds"))) (EVar "held")))))
(DTypeSig false "settleWrittenGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "HeldWrittenGoal") (TyApp (TyCon "Option") (TyTuple (TyCon "WrittenContext") (TyCon "UObligation")))))))
(DFunDef false "settleWrittenGoal" ((PVar "mctx") (PVar "liveIds") (PVar "hw")) (EBlock (DoLet false false (PTuple (PVar "ctx") (PVar "o")) (EMatch (EFieldAccess (EVar "hw") "hwFrozen") (arm (PCon "None") () (ETuple (EFieldAccess (EVar "hw") "hwContext") (EFieldAccess (EVar "hw") "hwGoal"))) (arm (PCon "Some" (PVar "frozen")) () (EMatch (EApp (EVar "standingAnnotation") (EFieldAccess (EVar "hw") "hwContext")) (arm (PCon "Some" (PVar "ctx")) () (ETuple (EVar "ctx") (EFieldAccess (EVar "hw") "hwGoal"))) (arm (PCon "None") () (EVar "frozen")))))) (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (DoExpr (EApp (EApp (EApp (EVar "judgeWrittenGoal") (EVar "mctx")) (EVar "ctx")) (EVar "o"))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "liveIds")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (EApp (EVar "Some") (ETuple (EVar "ctx") (EVar "o"))) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (DoExpr (EIf (EApp (EApp (EVar "goalIsOpen") (EVar "ctx")) (EVar "args")) (EIf (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "omEmpty")) (EVar "args")) (EVar "rows"))) (EApp (EApp (EApp (EApp (EApp (EVar "reportUndeterminedNoImpl") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EVar "reachableGivens") (EVar "mctx")) (EFieldAccess (EVar "ctx") "wcRigid")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope"))) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "loc")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "mentionsDeclared") (EVar "ctx")) (EVar "args")) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "undeterminedGoalExempt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")))) (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EFieldAccess (EVar "ctx") "wcRigid")) (EVar "args")) (EVar "rows")))) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EApp (EVar "statedForSome") (EVar "mctx")) (EVar "ctx")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")))) (EApp (EApp (EApp (EApp (EApp (EVar "reportNeedsSpecificType") (EVar "mctx")) (EVar "ctx")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "loc")) (ELit LUnit))) (ELit LUnit))) (DoExpr (EVar "None")))))))
(DTypeSig false "statedForSome" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyCon "Bool")))))))
(DFunDef false "statedForSome" ((PVar "mctx") (PVar "ctx") (PVar "iface") (PVar "args") (PVar "scope")) (EBlock (DoLet false false (PVar "states") (ELam ((PVar "slot")) (EBinOp "&&" (EApp (EApp (EVar "sameIfaceDecl") (EFieldAccess (EVar "slot") "psIface")) (EVar "iface")) (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EVar "headsUnifier") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EVar "ctx") "wcRigid")) (EVar "args")) (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EVar "slot") "psArgs"))))))) (DoExpr (EBinOp "||" (EApp (EApp (EVar "anyList") (EVar "states")) (EFieldAccess (EVar "ctx") "wcGivens")) (EApp (EApp (EVar "anyList") (ELam ((PVar "g")) (EApp (EVar "states") (EFieldAccess (EVar "g") "geSlot")))) (EApp (EApp (EVar "givensOnChain") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "scope")))))))
(DTypeSig false "standingAnnotation" (TyFun (TyCon "WrittenContext") (TyApp (TyCon "Option") (TyCon "WrittenContext"))))
(DFunDef false "standingAnnotation" ((PVar "ctx")) (EBlock (DoLet false false (PVar "declared") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple PWild PWild (PVar "vars"))) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "vars")))) (EFieldAccess (EVar "ctx") "wcVarMaps"))) (DoLet false false (PVar "ids") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "declared")))) (EVar "omEmpty"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "allList") (EVar "isBareTyvarMono")) (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EVar "declared"))) (EBinOp "==" (EApp (EVar "omSize") (EVar "ids")) (EApp (EVar "omSize") (EFieldAccess (EVar "ctx") "wcVars")))) (EApp (EVar "Some") (ERecordUpdate (EVar "ctx") ((fa "wcVars" (EVar "ids")) (fa "wcRigid" (EVar "ids"))))) (EVar "None")))))
(DTypeSig true "judgeWrittenGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyCon "UObligation") (TyCon "Unit")))))
(DFunDef false "judgeWrittenGoal" ((PVar "mctx") (PVar "ctx") (PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "cells") (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args"))) (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (DoLet false false (PVar "given") (EMatch (EFieldAccess (EVar "ctx") "wcBinder") (arm (PCon "DeclaredByAnnotation" (PVar "outer")) () (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EApp (EVar "slotsGivenWithin") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "outer")) (EFieldAccess (EVar "o") "uoScope"))) (DoExpr (ELam ((PVar "goal") (PVar "vector")) (EBinOp "||" (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "slotStates") (EVar "goal")) (EVar "vector"))) (EVar "inner")) (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "givenAnswers") (EVar "goal")) (EVar "vector"))) (EFieldAccess (EVar "ctx") "wcGivens"))))))) (arm (POr (PCon "DeclaredBySignature") (PCon "DeclaredByMethod" PWild PWild)) () (ELam ((PVar "goal") (PVar "vector")) (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "goalGivenAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "goal")) (EVar "vector")) (EFieldAccess (EVar "o") "uoScope")) (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "givenAnswers") (EVar "goal")) (EVar "vector"))) (EFieldAccess (EVar "ctx") "wcGivens"))))))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EApp (EApp (EVar "sigCellsOf") (EFieldAccess (EVar "ctx") "wcVars")) (EVar "cells"))) (EApp (EApp (EVar "given") (EVar "iface")) (EVar "args"))) (ELit LUnit) (EIf (EApp (EApp (EApp (EApp (EVar "fixesDeclaredVariable") (EVar "mctx")) (EFieldAccess (EVar "ctx") "wcVars")) (EVar "iface")) (EVar "args")) (EApp (EApp (EApp (EApp (EApp (EVar "reportNeedsSpecificType") (EVar "mctx")) (EVar "ctx")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "loc")) (EBlock (DoLet false false (PVar "uncovered") (EApp (EApp (EVar "filterList") (ELam ((PVar "leaf")) (EBinOp "&&" (EApp (EApp (EVar "mentionsDeclared") (EVar "ctx")) (EApp (EVar "snd") (EVar "leaf"))) (EApp (EVar "not") (EApp (EApp (EVar "goalIsOpen") (EVar "ctx")) (EApp (EVar "snd") (EVar "leaf"))))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "goalResiduals") (ERecordUpdate (EApp (EVar "siteFor") (EVar "mctx")) ((fa "sxSite" (EFieldAccess (EVar "o") "loc"))))) (EApp (EVar "reqWalkStart") (ELit LUnit))) (EFieldAccess (EVar "ctx") "wcRigid")) (EVar "given")) (EFieldAccess (EVar "ctx") "wcReported")) (EVar "iface")) (EVar "args")))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EVar "reportUncovered") (EVar "mctx")) (EVar "ctx")) (EFieldAccess (EVar "o") "loc"))) (EVar "uncovered")))))))))
(DTypeSig false "reportNeedsSpecificType" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))))
(DFunDef false "reportNeedsSpecificType" ((PVar "mctx") (PVar "ctx") (PVar "iface") (PVar "args") (PVar "loc")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EMethodRef "map") (EVar "tyvarId")) (EApp (EApp (EVar "sigCellsOf") (EFieldAccess (EVar "ctx") "wcVars")) (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args"))))) (DoLet false false (PVar "isOther") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "own"))))) (DoLet false false (PVar "others") (EApp (EApp (EVar "filterList") (EVar "isOther")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (DoLet false false (PVar "written") (EApp (EApp (EVar "writtenIfaceHere") (EVar "mctx")) (EVar "iface"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "pushNamingIface") (EVar "mctx")) (EVar "TMissingConstraint")) (EVar "loc")) (EVar "written")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "sigVarGoalMsg") (EFieldAccess (EVar "ctx") "wcBinder")) (EFieldAccess (EVar "ctx") "wcVarMaps")) (EVar "own")) (EFieldAccess (EVar "written") "wiName")) (EApp (EVar "isNonEmptyL") (EVar "others"))) (EApp (EApp (EApp (EVar "withHoles") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "isOther")) (EVar "args"))))) (DoExpr (EApp (EApp (EVar "poisonVars") (EVar "mctx")) (EVar "others")))))
(DTypeSig true "gateRefutesSigned" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "gateRefutesSigned" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBinOp "&&" (EApp (EApp (EVar "goalIdsClaimed") (EVar "mctx")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (EApp (EApp (EApp (EVar "gateRefutes") (EVar "mctx")) (EVar "iface")) (EVar "args"))))
(DTypeSig true "gateRefutes" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "gateRefutes" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBinOp "&&" (EApp (EVar "allConcreteHeads") (EVar "args")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "implMatchesU") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "residualUnivRef") "value")) (EVar "iface")) (EVar "args")))))
(DTypeSig false "fixesDeclaredVariable" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))
(DFunDef false "fixesDeclaredVariable" ((PVar "mctx") (PVar "sigIds") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "improvementPool") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (DoLet false false (PVar "rigid") (EApp (EApp (EVar "sigRigidBindings") (EVar "sigIds")) (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args")))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "rowHeadMatchesByBinding") (EVar "mctx")) (EVar "args"))) (EVar "rows")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "rowHeadMatchesByBinding") (EVar "mctx")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "rigid")) (EListLit)) (EListLit))) (EVar "args")))) (EVar "rows")))))))
(DTypeSig false "reportUncovered" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WrittenContext") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "Unit"))))))
(DFunDef false "reportUncovered" ((PVar "mctx") (PVar "ctx") (PVar "loc") (PTuple (PVar "iface") (PVar "args"))) (EBlock (DoLet false false (PVar "code") (EMatch (EFieldAccess (EVar "ctx") "wcBinder") (arm (PCon "DeclaredByMethod" PWild PWild) () (EVar "TImplTooSpecific")) (arm (POr (PCon "DeclaredBySignature") (PCon "DeclaredByAnnotation" PWild)) () (EVar "TMissingConstraint")))) (DoLet false false (PVar "written") (EApp (EApp (EVar "writtenIfaceHere") (EVar "mctx")) (EVar "iface"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "pushNamingIface") (EVar "mctx")) (EVar "code")) (EVar "loc")) (EVar "written")) (EApp (EApp (EApp (EApp (EVar "uncoveredGoalMsg") (EFieldAccess (EVar "ctx") "wcBinder")) (EFieldAccess (EVar "ctx") "wcVarMaps")) (EFieldAccess (EVar "written") "wiName")) (EVar "args"))))))
(DTypeSig false "checkNestedReqs" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))))
(DFunDef false "checkNestedReqs" ((PVar "sx") (PVar "univ") (PVar "walk") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EFieldAccess (EVar "sx") "sxModule")) (EVar "loc")) (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EVar "iface")) (EVar "args"))) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "next")) ((GBool (EApp (EApp (EApp (EVar "walkGoalJudged") (EVar "next")) (EVar "iface")) (EVar "args")))) (ELit LUnit)) (arm (PCon "Some" (PVar "next")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkEnteredReqs") (EVar "sx")) (EVar "univ")) (EVar "next")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkSuperGoalReqs") (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope"))) (DoExpr (EApp (EApp (EApp (EVar "noteWalkGoalJudged") (EVar "next")) (EVar "iface")) (EVar "args")))))))
(DTypeSig false "checkSuperGoalReqs" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))))
(DFunDef false "checkSuperGoalReqs" ((PVar "sx") (PVar "univ") (PVar "walk") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EApp (EApp (EDictApp "each") (ELam ((PVar "e")) (EMatch (EApp (EApp (EApp (EApp (EVar "givenVectorAt") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EFieldAccess (EVar "e") "sgIface")) (EFieldAccess (EVar "e") "sgArgs")) (EVar "scope")) (arm (PCon "Some" (PVar "given")) () (EApp (EApp (EApp (EApp (EVar "reportGivenQualifiers") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (EFieldAccess (EVar "e") "sgIface")) (EVar "given")) (EFieldAccess (EVar "e") "sgArgs"))) (arm (PCon "None") ((GBool (EApp (EVar "allConcreteHeads") (EFieldAccess (EVar "e") "sgArgs")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkEnteredReqs") (EVar "sx")) (EVar "univ")) (EFieldAccess (EVar "e") "sgWalk")) (EFieldAccess (EVar "e") "sgIface")) (EFieldAccess (EVar "e") "sgArgs")) (EVar "loc")) (EVar "scope"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "holdOpenGoal") (EVar "ContextOnly")) (EVar "sx")) (EVar "univ")) (EFieldAccess (EVar "e") "sgWalk")) (EFieldAccess (EVar "e") "sgIface")) (EFieldAccess (EVar "e") "sgArgs")) (EVar "loc")) (EVar "scope")))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "superGoalsEntered") (EFieldAccess (EVar "sx") "sxModule")) (EVar "univ")) (EVar "walk")) (EVar "loc")) (EListLit)) (EVar "iface")) (EVar "args"))))
(DTypeSig false "superGoalsEntered" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "SuperGoalEntry"))))))))))
(DFunDef false "superGoalsEntered" ((PVar "mctx") (PVar "univ") (PVar "walk") (PVar "loc") (PVar "answered") (PVar "iface") (PVar "args")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "sg")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "superGoalEntered") (EVar "mctx")) (EVar "univ")) (EVar "walk")) (EVar "loc")) (EVar "answered")) (EApp (EVar "fst") (EVar "sg"))) (EApp (EVar "snd") (EVar "sg"))))) (EApp (EApp (EApp (EVar "superGoalClosure") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args"))))
(DTypeSig false "superGoalEntered" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "SuperGoalEntry"))))))))))
(DFunDef false "superGoalEntered" ((PVar "mctx") (PVar "univ") (PVar "walk") (PVar "loc") (PVar "answered") (PVar "sup") (PVar "supArgs")) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "implMatchesU") (EVar "univ")) (EVar "sup")) (EVar "supArgs"))) (EListLit) (EIf (EApp (EApp (EApp (EApp (EVar "goalAnsweredBy") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "answered")) (EVar "sup")) (EVar "supArgs")) (EListLit) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EVar "mctx")) (EVar "loc")) (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EVar "sup")) (EVar "supArgs"))) (arm (PCon "Some" (PVar "next")) () (EListLit (ERecordCreate "SuperGoalEntry" ((fa "sgWalk" (EVar "next")) (fa "sgIface" (EVar "sup")) (fa "sgArgs" (EVar "supArgs")))))) (arm (PCon "None") () (EListLit))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "superCarriedResiduals" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "superCarriedResiduals" ((PVar "gctx") (PVar "own") (PVar "carried")) (EBinOp "++" (EVar "own") (EApp (EApp (EVar "filterList") (ELam ((PVar "g")) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "goalAnsweredBy") (EVar "gctx")) (EVar "own")) (EApp (EVar "fst") (EVar "g"))) (EApp (EVar "snd") (EVar "g")))))) (EVar "carried"))))
(DTypeSig false "checkEnteredReqs" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))))
(DFunDef false "checkEnteredReqs" ((PVar "sx") (PVar "univ") (PVar "walk") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EBlock (DoLet false false (PVar "sx") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (DoLet false false (PVar "reqs") (EApp (EApp (EApp (EApp (EApp (EVar "reqObligationsFor") (EVar "JudgesHead")) (EVar "sx")) (EVar "univ")) (EVar "iface")) (EVar "args"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkReqObligations") (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "loc")) (EVar "scope")) (EVar "reqs")))))
(DTypeSig false "reqObligationsFor" (TyFun (TyCon "HeadUse") (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))))
(DFunDef false "reqObligationsFor" ((PVar "use") (PVar "sx") (PVar "univ") (PVar "iface") (PVar "args")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "findMatchingImplReqsU") (EVar "use")) (EVar "sx")) (EVar "univ")) (EVar "iface")) (EVar "args")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "reqs"))) () (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "reqToObligation") (EFieldAccess (EVar "sx") "sxModule")) (EVar "subst"))) (EVar "reqs")))))
(DTypeSig false "checkReqObligations" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyCon "Unit"))))))))
(DFunDef false "checkReqObligations" ((PVar "sx") (PVar "univ") (PVar "walk") (PVar "loc") (PVar "scope") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "ifaceR") (PVar "monoArgs")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkReqOne") (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "ifaceR")) (EVar "monoArgs")) (EVar "loc")) (EVar "scope"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "checkReqOne" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))))
(DFunDef false "checkReqOne" ((PVar "sx") (PVar "univ") (PVar "walk") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EMatch (EApp (EApp (EApp (EApp (EVar "givenVectorAt") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "iface")) (EVar "args")) (EVar "scope")) (arm (PCon "Some" (PVar "given")) () (EApp (EApp (EApp (EApp (EVar "reportGivenQualifiers") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (EVar "iface")) (EVar "given")) (EVar "args"))) (arm (PCon "None") ((GBool (EApp (EVar "not") (EApp (EVar "allConcreteHeads") (EVar "args"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "holdReducedGoal") (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkUngivenReq") (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope")))))
(DTypeSig true "holdReducedGoal" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))))
(DFunDef false "holdReducedGoal" ((PVar "sx") (PVar "univ") (PVar "walk") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "holdOpenGoal") (EVar "AndSupers")) (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope")))
(DData Private "Below" () ((variant "AndSupers" (ConPos)) (variant "ContextOnly" (ConPos))) ())
(DTypeSig false "holdOpenGoal" (TyFun (TyCon "Below") (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit"))))))))))
(DFunDef false "holdOpenGoal" ((PVar "below") (PVar "sx") (PVar "univ") (PVar "walk") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EBlock (DoLet false false (PVar "alone") (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EListLit))) (DoExpr (EMatch (EApp (EApp (EVar "selectableHead") (EFieldAccess (EVar "sx") "sxModule")) (EVar "args")) (arm (PCon "Some" PWild) () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "findMatchingImplReqsU") (EVar "ReadsHead")) (EVar "sx")) (EVar "univ")) (EVar "iface")) (EVar "args")) (arm (PCon "Some" PWild) () (EMatch (EVar "below") (arm (PCon "AndSupers") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkNestedReqs") (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope"))) (arm (PCon "ContextOnly") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkEnteredReqs") (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "holdDeterminedGoal") (EVar "alone")) (EVar "below")) (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope"))))) (arm (PCon "None") ((GBool (EBinOp "&&" (EApp (EApp (EVar "allList") (EVar "isBareTyvarMono")) (EVar "args")) (EApp (EApp (EVar "goalsClosed") (EFieldAccess (EVar "sx") "sxModule")) (EVar "args"))))) (ELit LUnit)) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "holdDeterminedGoal") (EVar "alone")) (EVar "below")) (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope")))))))
(DTypeSig false "holdDeterminedGoal" (TyFun (TyCon "GoalWindow") (TyFun (TyCon "Below") (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))))))
(DFunDef false "holdDeterminedGoal" ((PVar "window") (PVar "below") (PVar "sx") (PVar "univ") (PVar "walk") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "sx") "sxModule")) (DoLet false false (PVar "rigidIds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "evidenceRow") (EVar "mctx")) (EVar "walk")) (EVar "rigidIds")) (EVar "window")) (EVar "iface")) (EVar "args")) (EVar "scope")) (arm (PCon "Some" (PTuple (PVar "row") (PVar "reached"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "holdReachedRow") (EVar "below")) (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "iface")) (EVar "reached")) (EVar "loc")) (EVar "scope")) (EVar "row"))) (arm (PCon "None") () (ELit LUnit))))))
(DTypeSig true "evidenceRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "GoalWindow") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyApp (TyCon "Option") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "Mono"))))))))))))
(DFunDef false "evidenceRow" ((PVar "mctx") (PVar "walk") (PVar "rigidIds") (PVar "window") (PVar "iface") (PVar "args") (PVar "scope")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (DoExpr (EIf (EApp (EApp (EVar "goalIsProjection") (EVar "args")) (EVar "rows")) (EVar "None") (EMatch (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EVar "rows")) (arm (PList) () (EVar "None")) (arm (PVar "unifying") () (EBlock (DoLet false false (PVar "reach") (EMatch (EApp (EApp (EApp (EVar "determinedGoalInstance") (EVar "mctx")) (EVar "iface")) (EVar "args")) (arm (PCon "Some" (PVar "row")) () (EApp (EVar "ReachOne") (EVar "row"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "verdictReach") (EVar "mctx")) (EVar "rigidIds")) (EVar "window")) (EVar "iface")) (EVar "args")) (EVar "scope")) (EVar "unifying"))))) (DoExpr (EMatch (EVar "reach") (arm (PCon "ReachOne" (PVar "row")) () (EApp (EVar "Some") (ETuple (EVar "row") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "argsReaching") (EVar "mctx")) (EVar "walk")) (EVar "rigidIds")) (EVar "row")) (EVar "unifying")) (EVar "args"))))) (arm (POr (PCon "ReachNone") (PCon "ReachMany")) () (EVar "None")))))))))))
(DTypeSig false "argsReaching" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "ImplRow") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Mono")))))))))
(DFunDef false "argsReaching" ((PVar "mctx") (PVar "walk") (PVar "rigidIds") (PVar "row") (PVar "unifying") (PVar "args")) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "cand")) (EApp (EApp (EVar "isImplRow") (EVar "row")) (EApp (EVar "fst") (EVar "cand"))))) (EVar "unifying")) (arm (PCons (PTuple PWild (PVar "subst")) PWild) () (EBlock (DoLet false false (PVar "scratch") (EApp (EVar "Ref") (EVar "subst"))) (DoLet false false (PVar "cells") (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args"))) (DoLet false false (PVar "declared") (EApp (EApp (EVar "sigCellsOf") (EVar "rigidIds")) (EVar "cells"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "namedOnWalk") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "walk")) (EVar "args")) (EVar "scratch")) (EApp (EApp (EMethodRef "map") (EBinOp ">>" (EApp (EVar "cohApply") (EVar "scratch")) (EApp (EVar "unrigidSig") (EVar "declared")))) (EVar "args")))))) (arm (PList) () (EVar "args"))))
(DTypeSig true "namedOnWalk" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono")))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "namedOnWalk" ((PVar "gctx") (PVar "walk") (PVar "args") (PVar "scratch") (PVar "monos")) (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args"))) (DoLet false false (PVar "bare") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "nameHeadVar") (EVar "scratch"))) (EListLit)) (EVar "cells"))) (DoLet false false (PVar "names") (EApp (EApp (EApp (EApp (EVar "headNames") (EVar "walk")) (EVar "args")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "cell")) (ETuple (EApp (EVar "tyvarId") (EVar "cell")) (EApp (EApp (EVar "cohApply") (EVar "scratch")) (EApp (EVar "TVar") (EVar "cell")))))) (EVar "cells"))) (EVar "bare"))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EVar "substMono") (EVar "gctx")) (EFieldAccess (EVar "names") "hnTypes")) (EFieldAccess (EVar "names") "hnRows")) (EFieldAccess (EVar "names") "hnAuths"))) (EVar "monos")))))
(DTypeSig false "nameHeadVar" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))) (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono")))))))
(DFunDef false "nameHeadVar" ((PVar "scratch") (PVar "named") (PVar "cell")) (EMatch (EApp (EApp (EVar "cohApply") (EVar "scratch")) (EApp (EVar "TVar") (EVar "cell"))) (arm (PCon "TVar" (PVar "head")) ((GBool (EApp (EVar "isNone") (EApp (EApp (EVar "lookupAssocI") (EApp (EVar "tyvarId") (EVar "head"))) (EVar "named"))))) (EBinOp "::" (ETuple (EApp (EVar "tyvarId") (EVar "head")) (EApp (EVar "TVar") (EVar "cell"))) (EVar "named"))) (arm PWild () (EVar "named"))))
(DData Private "HeadNames" () ((variant "HeadNames" (ConNamed (field "hnTypes" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono")))) (field "hnRows" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar"))))) (field "hnAuths" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority"))))))) ())
(DTypeSig false "headNames" (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))) (TyCon "HeadNames"))))))
(DFunDef false "headNames" ((PVar "walk") (PVar "args") (PVar "reached") (PVar "bare")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "idSetOf") (EApp (EApp (EDictApp "flatMap") (EVar "monoTyvarIds")) (EVar "args"))) (EVar "IdMap.empty"))) (DoLet false false (PVar "ownRows") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "ids") (PVar "arg")) (EApp (EApp (EVar "effectRoots") (EVar "arg")) (EVar "ids")))) (EVar "IdMap.empty")) (EVar "args"))) (DoLet false false (PVar "ownAuths") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "ids") (PVar "arg")) (EApp (EApp (EVar "authRoots") (EVar "arg")) (EVar "ids")))) (EVar "IdMap.empty")) (EVar "args"))) (DoLet false true (PVar "named") (ELam ((PVar "names")) (ELam ((PVar "id")) (EApp (EVar "isSome") (EApp (EApp (EVar "lookupAssocI") (EVar "id")) (EVar "names")))))) (DoLet false true (PVar "nameAt") (ELam ((PVar "at")) (ELam ((PVar "kind")) (ELam ((PVar "place")) (ELam ((PVar "fresh")) (EApp (EApp (EApp (EVar "walkName") (EVar "walk")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "at")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "place")))) (ELit (LString "")))) (EVar "fresh"))))))) (DoLet false true (PVar "typeName") (ELam ((PVar "at")) (ELam ((PVar "names")) (ELam ((PTuple (PVar "place") (PVar "cell"))) (EBlock (DoLet false false (PVar "id") (EApp (EVar "tyvarId") (EVar "cell"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "own")) (EApp (EApp (EVar "named") (EVar "names")) (EVar "id"))) (EVar "names") (EBinOp "::" (ETuple (EVar "id") (EApp (EApp (EApp (EApp (EVar "nameAt") (EVar "at")) (ELit (LString "t"))) (EVar "place")) (EApp (EVar "TVar") (EVar "cell")))) (EVar "names"))))))))) (DoLet false true (PVar "rowName") (ELam ((PVar "at")) (ELam ((PVar "names")) (ELam ((PTuple (PVar "place") (PVar "cell"))) (EBlock (DoLet false false (PVar "id") (EApp (EVar "effvarId") (EVar "cell"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "ownRows")) (EApp (EApp (EVar "named") (EVar "names")) (EVar "id"))) (EVar "names") (EMatch (EApp (EApp (EApp (EApp (EVar "nameAt") (EVar "at")) (ELit (LString "r"))) (EVar "place")) (EApp (EVar "TEff") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "cell"))))) (arm (PCon "TEff" (PCon "EffRow" PWild (PCon "Some" (PVar "name")))) () (EBinOp "::" (ETuple (EVar "id") (EVar "name")) (EVar "names"))) (arm PWild () (EVar "names")))))))))) (DoLet false true (PVar "authName") (ELam ((PVar "at")) (ELam ((PVar "names")) (ELam ((PTuple (PVar "place") (PVar "cell"))) (EBlock (DoLet false false (PVar "id") (EApp (EVar "authvarId") (EVar "cell"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "ownAuths")) (EApp (EApp (EVar "named") (EVar "names")) (EVar "id"))) (EVar "names") (EMatch (EApp (EApp (EApp (EApp (EVar "nameAt") (EVar "at")) (ELit (LString "a"))) (EVar "place")) (EApp (EVar "TAuth") (EApp (EVar "AVar") (EVar "cell")))) (arm (PCon "TAuth" (PVar "name")) () (EBinOp "::" (ETuple (EVar "id") (EVar "name")) (EVar "names"))) (arm PWild () (EVar "names")))))))))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "names") (PTuple (PVar "at") (PVar "mono"))) (ERecordCreate "HeadNames" ((fa "hnTypes" (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "typeName") (EVar "at"))) (EFieldAccess (EVar "names") "hnTypes")) (EApp (EVar "indexed") (EApp (EVar "monoVarCells") (EVar "mono"))))) (fa "hnRows" (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "rowName") (EVar "at"))) (EFieldAccess (EVar "names") "hnRows")) (EApp (EVar "indexed") (EApp (EVar "IdMap.values") (EApp (EApp (EVar "effectCells") (EVar "mono")) (EVar "IdMap.empty")))))) (fa "hnAuths" (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "authName") (EVar "at"))) (EFieldAccess (EVar "names") "hnAuths")) (EApp (EVar "indexed") (EApp (EVar "IdMap.values") (EApp (EApp (EVar "authCellsIn") (EVar "mono")) (EVar "IdMap.empty")))))))))) (ERecordCreate "HeadNames" ((fa "hnTypes" (EVar "bare")) (fa "hnRows" (EListLit)) (fa "hnAuths" (EListLit))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EVar "isBareTyvarMono") (EApp (EVar "snd") (EVar "r")))))) (EVar "reached"))))))
(DTypeSig false "walkName" (TyFun (TyCon "ReqWalk") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "walkName" ((PVar "walk") (PVar "key") (PVar "fresh")) (EBlock (DoLet false false (PVar "names") (EFieldAccess (EApp (EVar "reqWalkMemo") (EVar "walk")) "wmNames")) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "names") "value")) (arm (PCon "Some" (PVar "name")) () (EVar "name")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "names")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "fresh")) (EFieldAccess (EVar "names") "value")))) (DoExpr (EVar "fresh"))))))))
(DTypeSig false "isImplRow" (TyFun (TyCon "ImplRow") (TyFun (TyCon "ImplRow") (TyCon "Bool"))))
(DFunDef false "isImplRow" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "ieRowOrd") (EVar "a")) (EApp (EVar "ieRowOrd") (EVar "b"))) (EBinOp "==" (EApp (EVar "instRefSeq") (EApp (EVar "ieRowInst") (EVar "a"))) (EApp (EVar "instRefSeq") (EApp (EVar "ieRowInst") (EVar "b"))))))
(DTypeSig false "holdReachedRow" (TyFun (TyCon "Below") (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyFun (TyCon "ImplRow") (TyCon "Unit")))))))))))
(DFunDef false "holdReachedRow" ((PCon "AndSupers") (PVar "sx") (PVar "univ") (PVar "walk") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope") (PVar "row")) (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EFieldAccess (EVar "sx") "sxModule")) (EVar "loc")) (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EVar "iface")) (EVar "args"))) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "next")) ((GBool (EApp (EApp (EApp (EVar "walkGoalJudged") (EVar "next")) (EVar "iface")) (EVar "args")))) (ELit LUnit)) (arm (PCon "Some" (PVar "next")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "holdRowContext") (EVar "sx")) (EVar "univ")) (EVar "next")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope")) (EVar "row"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkSuperGoalReqs") (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope"))) (DoExpr (EApp (EApp (EApp (EVar "noteWalkGoalJudged") (EVar "next")) (EVar "iface")) (EVar "args")))))))
(DFunDef false "holdReachedRow" ((PCon "ContextOnly") (PVar "sx") (PVar "univ") (PVar "walk") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope") (PVar "row")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "holdRowContext") (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope")) (EVar "row")))
(DTypeSig false "holdRowContext" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyFun (TyCon "ImplRow") (TyCon "Unit"))))))))))
(DFunDef false "holdRowContext" ((PVar "sx") (PVar "univ") (PVar "entered") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope") (PCon "ImplRow" PWild PWild PWild (PVar "tys") (PVar "reqs") PWild PWild)) (EBlock (DoLet false false (PVar "at") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "heldRowReqs") (EVar "JudgesHead")) (EVar "at")) (EVar "iface")) (EVar "tys")) (EVar "reqs")) (EVar "args")) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "held"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkReqObligations") (EVar "sx")) (EVar "univ")) (EVar "entered")) (EVar "loc")) (EVar "scope")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "reqToObligation") (EFieldAccess (EVar "sx") "sxModule")) (EVar "subst"))) (EVar "held")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "reportHeadDiffers") (EVar "at")) (EVar "iface")) (EVar "tys")) (EVar "args")))))))
(DTypeSig true "holdDeferredGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "holdDeferredGoals" ((PVar "mctx") (PVar "univ") (PVar "obls")) (EApp (EApp (EDictApp "each") (ELam ((PVar "o")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkOneCallObligation") (EVar "mctx")) (EVar "True")) (EVar "univ")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))) (EFieldAccess (EVar "o") "loc")) (EFieldAccess (EVar "o") "uoScope")))) (EVar "obls")))
(DTypeSig false "checkUngivenReq" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))))
(DFunDef false "checkUngivenReq" ((PVar "sx") (PVar "univ") (PVar "walk") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EIf (EApp (EApp (EApp (EVar "implMatchesU") (EVar "univ")) (EVar "iface")) (EVar "args")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkNestedReqs") (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope")) (EIf (EApp (EApp (EApp (EApp (EVar "goalDefersOpenWorld") (EFieldAccess (EVar "sx") "sxModule")) (EVar "scope")) (EVar "iface")) (EVar "args")) (ELit LUnit) (EIf (EApp (EApp (EDictApp "any") (EApp (EVar "isPoisoned") (EFieldAccess (EVar "sx") "sxModule"))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (ELit LUnit) (EIf (EApp (EApp (EApp (EApp (EVar "goalIsAmbiguous") (EFieldAccess (EVar "sx") "sxModule")) (EVar "iface")) (EVar "args")) (EVar "scope")) (EApp (EApp (EApp (EApp (EApp (EVar "reportRefusedGoal") (EFieldAccess (EVar "sx") "sxModule")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "pushNoImplError") (EFieldAccess (EVar "sx") "sxModule")) (EVar "iface")) (EVar "loc")) (EVar "args")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "numUnimplementableHead" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "numUnimplementableHead" ((PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EApp (EVar "isBareTyvarMono") (EApp (EVar "spineHeadMono") (EApp (EApp (EVar "TApp") (EVar "a")) (EVar "b"))))) (arm PWild () (EVar "False"))))
(DTypeSig false "reportNumOrNoImpl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit"))))))
(DFunDef false "reportNumOrNoImpl" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "loc")) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "Num"))) (EApp (EApp (EVar "numlitReframeLoc") (EVar "mctx")) (EVar "loc"))) (EApp (EApp (EApp (EVar "numlitMismatchPush") (EVar "mctx")) (EVar "args")) (EVar "loc")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "pushNoImplError") (EVar "mctx")) (EVar "iface")) (EVar "loc")) (EVar "args")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "numlitMismatchPush" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))
(DFunDef false "numlitMismatchPush" ((PVar "mctx") (PVar "args") (PVar "loc")) (EBlock (DoLet false false (PVar "hint") (EApp (EApp (EApp (EVar "numlitMismatchHint") (EVar "mctx")) (EVar "loc")) (EVar "args"))) (DoLet false false (PVar "msg") (EApp (EApp (EApp (EVar "numlitMismatchMsg") (EVar "mctx")) (EVar "loc")) (EVar "args"))) (DoExpr (EMatch (EApp (EApp (EVar "numlitCtxKind") (EVar "mctx")) (EVar "loc")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TTypeMismatch")) (EVar "loc")) (EVar "msg"))) (arm (PCon "Some" (PCon "JoinAppend")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TTypeMismatch")) (EVar "loc")) (EVar "msg")) (EVar "hint")) (EVar "None"))) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpOnceAt") (EVar "mctx")) (EVar "TTypeMismatch")) (EVar "loc")) (EVar "msg")) (EVar "hint")))))))
(DTypeSig false "numlitReframeLoc" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Bool"))))
(DFunDef false "numlitReframeLoc" ((PVar "mctx") (PCon "Some" (PVar "l"))) (EBinOp "&&" (EApp (EApp (EVar "anyList") (ELam ((PVar "p")) (EApp (EApp (EVar "locEq") (EApp (EVar "snd") (EVar "p"))) (EVar "l")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitVarLocs") "value")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "ol")) (EApp (EApp (EVar "locEq") (EVar "ol")) (EVar "l")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitOpLocs") "value")))))
(DFunDef false "numlitReframeLoc" ((PVar "_mctx") (PCon "None")) (EVar "False"))
(DTypeSig false "numlitMismatchMsg" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))
(DFunDef false "numlitMismatchMsg" ((PVar "mctx") (PVar "loc") (PVar "args0")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "typesHere") (EVar "mctx")) (EApp (EApp (EMethodRef "map") (EVar "unqualified")) (EVar "args0")))) (DoExpr (EMatch (EApp (EApp (EVar "numlitCtxKind") (EVar "mctx")) (EVar "loc")) (arm (PCon "Some" (PCon "JoinIf")) () (EBinOp "++" (EBinOp "++" (ELit (LString "`if` branches have different types: Int vs ")) (EApp (EVar "$core.display") (EApp (EVar "ppMonosShared") (EVar "args")))) (ELit (LString "")))) (arm (PCon "Some" (PCon "JoinList")) () (EBinOp "++" (EBinOp "++" (ELit (LString "list elements have different types: Int vs ")) (EApp (EVar "$core.display") (EApp (EVar "ppMonosShared") (EVar "args")))) (ELit (LString "")))) (arm (PCon "Some" (PCon "JoinCons")) () (EBinOp "++" (EBinOp "++" (ELit (LString "`::` head is Int but the list holds ")) (EApp (EVar "$core.display") (EApp (EVar "ppMonosShared") (EVar "args")))) (ELit (LString "")))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "type mismatch: Int literal vs ")) (EApp (EVar "$core.display") (EApp (EVar "ppMonosShared") (EVar "args")))) (ELit (LString ""))))))))
(DTypeSig false "numlitMismatchHint" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))
(DFunDef false "numlitMismatchHint" ((PVar "mctx") (PVar "loc") (PVar "args")) (EMatch (EApp (EApp (EVar "numlitCtxKind") (EVar "mctx")) (EVar "loc")) (arm (PCon "Some" (PCon "JoinElselessIf")) () (EVar "elselessIfHelp")) (arm (PCon "Some" (PCon "JoinAppend")) ((GBool (EApp (EApp (EDictApp "any") (EApp (EVar "appendsNumber") (EApp (EVar "tconBuiltin") (ELit (LString "Int"))))) (EVar "args")))) (EVar "interpolateHelp")) (arm PWild () (ELit (LString "")))))
(DTypeSig false "numlitCtxKind" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "JoinContext")))))
(DFunDef false "numlitCtxKind" ((PVar "mctx") (PCon "Some" (PVar "l"))) (EApp (EApp (EVar "IdMap.get") (EApp (EVar "locSpanKey") (EVar "l"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitCtxTags") "value")))
(DFunDef false "numlitCtxKind" ((PVar "_mctx") (PCon "None")) (EVar "None"))
(DTypeSig true "dispatchMonosOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "dispatchMonosOf" ((PVar "typarams") (PVar "mty") (PVar "occ")) (EApp (EApp (EApp (EApp (EVar "occurrenceDispatchMonos") (EVar "typarams")) (EVar "mty")) (EVar "occ")) (EListLit)))
(DTypeSig true "goalResiduals" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))) (TyFun (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))))))
(DFunDef false "goalResiduals" ((PVar "sx") (PVar "walk0") (PVar "headIds") (PVar "given") (PVar "reported") (PVar "iface0") (PVar "args0")) (ELetGroup ((lgb "go" (clause ((PVar "walk") (PVar "iface") (PVar "args")) (EIf (EApp (EApp (EVar "given") (EVar "iface")) (EVar "args")) (EListLit) (EIf (EApp (EVar "not") (EApp (EVar "anyConcreteHead") (EVar "args"))) (EApp (EApp (EVar "unreported") (EVar "iface")) (EVar "args")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EFieldAccess (EVar "sx") "sxModule")) (EFieldAccess (EVar "sx") "sxSite")) (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EVar "iface")) (EVar "args"))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "next")) () (EApp (EApp (EApp (EApp (EApp (EVar "solvedOnWalk") (EFieldAccess (EVar "sx") "sxModule")) (EVar "next")) (EVar "iface")) (EVar "args")) (ELam (PWild) (EBlock (DoLet false false (PVar "univ") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "residualUnivRef") "value")) (DoLet false false (PVar "cells") (EApp (EApp (EVar "sigCellsOf") (EVar "headIds")) (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args")))) (DoLet false false (PVar "toRigid") (EApp (EApp (EVar "sigRigidBindings") (EVar "headIds")) (EVar "cells"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "findMatchingImplReqsU") (EVar "ReadsHead")) (EVar "sx")) (EVar "univ")) (EVar "iface")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "toRigid")) (EListLit)) (EListLit))) (EVar "args"))) (arm (PCon "None") () (EApp (EApp (EVar "unreported") (EVar "iface")) (EVar "args"))) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "reqs"))) () (EBlock (DoLet false false (PVar "own") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EApp (EApp (EApp (EVar "go") (EVar "next")) (EApp (EVar "fst") (EVar "r"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "unrigidSig") (EVar "cells"))) (EApp (EVar "snd") (EVar "r")))))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "reqToObligation") (EFieldAccess (EVar "sx") "sxModule")) (EVar "subst"))) (EVar "reqs")))) (DoExpr (EApp (EApp (EApp (EVar "superCarriedResiduals") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "own")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "e")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "g")) (EApp (EApp (EApp (EVar "go") (EFieldAccess (EVar "e") "sgWalk")) (EApp (EVar "fst") (EVar "g"))) (EApp (EVar "snd") (EVar "g"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EApp (EVar "rigidHeadInstanceContext") (EVar "sx")) (EVar "headIds")) (EFieldAccess (EVar "e") "sgIface")) (EFieldAccess (EVar "e") "sgArgs")))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EApp (EVar "given") (EFieldAccess (EVar "e") "sgIface")) (EFieldAccess (EVar "e") "sgArgs"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "superGoalsEntered") (EFieldAccess (EVar "sx") "sxModule")) (EVar "univ")) (EVar "walk")) (EFieldAccess (EVar "sx") "sxSite")) (EVar "own")) (EVar "iface")) (EVar "args"))))))))))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (lgb "unreported" (clause ((PVar "iface") (PVar "args")) (EIf (EApp (EApp (EVar "reported") (EVar "iface")) (EVar "args")) (EListLit) (EListLit (ETuple (EVar "iface") (EVar "args"))))))) (EApp (EApp (EApp (EVar "go") (EVar "walk0")) (EVar "iface0")) (EVar "args0"))))
(DTypeSig true "registerImplRequires" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyFun (TyApp (TyCon "List") (TyCon "ScopedImplMethod")) (TyCon "Unit"))))))))))
(DFunDef false "registerImplRequires" ((PVar "mctx") (PVar "ce") (PVar "cur") (PVar "iface") (PVar "headSig") (PVar "implTvMap") (PVar "reqs") (PVar "l0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "scoped") (PVar "rest"))) (EBlock (DoLet false false (PVar "mname") (EApp (EVar "implMethodName") (EFieldAccess (EVar "scoped") "simMethod"))) (DoLet false false (PVar "methodArity") (EApp (EApp (EApp (EApp (EApp (EVar "methodDictArityInClassEnv") (EVar "mctx")) (EVar "ce")) (EVar "cur")) (EVar "iface")) (EVar "mname"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerReqSlots") (EVar "mctx")) (EFieldAccess (EVar "scoped") "simScope")) (EVar "headSig")) (EVar "implTvMap")) (EVar "methodArity")) (EVar "reqs"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "l0"))))
(DTypeSig false "methodDictArityInClassEnv" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyCon "Int")))))))
(DFunDef false "methodDictArityInClassEnv" ((PVar "mctx") (PVar "ce") (PVar "cur") (PVar "iface") (PVar "method")) (EMatch (EApp (EApp (EApp (EApp (EVar "ceMethodTyAt") (EVar "iface")) (EVar "method")) (EVar "cur")) (EVar "ce")) (arm (PCon "Some" (PTuple PWild (PVar "ty") PWild)) () (EApp (EVar "listLen") (EApp (EVar "methodLevelConstraints") (EVar "ty")))) (arm (PCon "None") () (EApp (EApp (EVar "methodDictArityOf") (EVar "mctx")) (EApp (EApp (EVar "methodSlotKey") (EVar "iface")) (EVar "method"))))))
(DTypeSig false "registerReqSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyCon "Unit"))))))))
(DFunDef false "registerReqSlots" ((PVar "mctx") (PVar "scope") (PVar "headSig") (PVar "implTvMap") (PVar "base") (PVar "reqs")) (EApp (EApp (EApp (EApp (EVar "registerSlotPredGivens") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "scope")) (EVar "base")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "requireSlot") (EVar "mctx")) (EVar "headSig")) (EVar "implTvMap"))) (EVar "reqs"))))
(DTypeSig false "requireSlot" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Require") (TyCon "PredicateSlot"))))))
(DFunDef false "requireSlot" ((PVar "mctx") (PVar "headSig") (PVar "implTvMap") (PRec "Require" ((rf "requireHead" (PVar "name")) (rf "requireArgs" (PVar "rargs")) (rf "requireOrigin" (PVar "origin"))) false)) (EApp (EApp (EVar "knownPredicateSlot") (ERecordCreate "IfaceRef" ((fa "irName" (EVar "name")) (fa "irOrigin" (EVar "origin"))))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "headSig")) (EVar "implTvMap"))) (EVar "rargs"))))
(DTypeSig true "callPredOf" (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "callPredOf" ((PTuple (PVar "iface") (PVar "monos") (PVar "loc"))) (EIf (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString ""))) (EListLit) (EIf (EVar "otherwise") (EListLit (ETuple (EVar "iface") (EVar "monos") (EVar "loc"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "registerConstraintRegs" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyCon "Unit"))))
(DFunDef false "registerConstraintRegs" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "registerConstraintRegs" ((PVar "mctx") (PCons (PVar "reg") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "registerMember") (EVar "mctx")) (EFieldAccess (EVar "reg") "crName")) (EFieldAccess (EVar "reg") "crScope")) (EFieldAccess (EVar "reg") "crIfaceMonos")) (EFieldAccess (EVar "reg") "crArgVecs"))) (DoExpr (EApp (EApp (EVar "registerConstraintRegs") (EVar "mctx")) (EVar "rest")))))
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
(DFunDef false "writtenPredicateSlots" ((PCons (PTuple (PVar "iface") (PVar "monos")) (PVar "rest")) (PVar "argVecs")) (EBlock (DoLet false false (PTuple (PVar "args") (PVar "argRest")) (EMatch (EVar "argVecs") (arm (PList) () (ETuple (EVar "PSArgsUnknown") (EListLit))) (arm (PCons (PVar "v") (PVar "vs")) () (ETuple (EApp (EVar "PSArgsKnown") (EVar "v")) (EVar "vs"))))) (DoLet false false (PVar "ids") (EApp (EVar "abstractSlotIds") (EVar "monos"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "monos")) (EApp (EVar "isEmptyL") (EVar "ids"))) (EApp (EApp (EVar "writtenPredicateSlots") (EVar "rest")) (EVar "argRest")) (EBinOp "::" (ERecordCreate "PredicateSlot" ((fa "psIface" (EVar "iface")) (fa "psArgs" (EVar "args")) (fa "psBoundIds" (EVar "ids")))) (EApp (EApp (EVar "writtenPredicateSlots") (EVar "rest")) (EVar "argRest")))))))
(DTypeSig true "registerInferredConstraints" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "ScopedScheme")) (TyCon "Unit"))))))
(DFunDef false "registerInferredConstraints" ((PVar "mctx") (PVar "callObls") (PVar "addedObls") (PVar "xs0")) (ELetGroup ((lgb "predsOver" (clause () (EApp (EApp (EApp (EVar "goalPredsOver") (EVar "mctx")) (EVar "callObls")) (EVar "addedObls")))) (lgb "slotsOver" (clause () (EApp (EVar "oncePerVars") (ELam ((PVar "boundIds")) (EBlock (DoLet false false (PVar "preds") (EApp (EVar "predsOver") (EVar "boundIds"))) (DoExpr (EApp (EVar "inferredPredicateSlots") (EBinOp "++" (EApp (EApp (EVar "directInferredPreds") (EVar "boundIds")) (EVar "preds")) (EApp (EApp (EApp (EVar "residualInferredPreds") (EVar "mctx")) (EVar "boundIds")) (EVar "preds")))))))))) (lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "scoped") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "maybeInferConstraint") (EVar "mctx")) (EVar "slotsOver")) (EFieldAccess (EVar "scoped") "ssName")) (EFieldAccess (EVar "scoped") "ssScope")) (EFieldAccess (EVar "scoped") "ssScheme"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "maybeInferConstraint" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Scheme") (TyCon "Unit")))))))
(DFunDef false "maybeInferConstraint" ((PVar "mctx") (PVar "slotsOver") (PVar "m") (PVar "scope") (PVar "sch")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "m")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "dictEligibleSetRef") "value"))) (ELit LUnit) (EIf (EApp (EApp (EVar "omHasKey") (EVar "m")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigNameSetRef") "value")) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "registerInferredFor") (EVar "mctx")) (EVar "m")) (EVar "scope")) (EApp (EVar "slotsOver") (EApp (EVar "schemeIds") (EVar "sch")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "goalPredsOver" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))))))))
(DFunDef false "goalPredsOver" ((PVar "mctx") (PVar "callObls") (PVar "addedObls")) (EBlock (DoLet false false (PVar "preds") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "oblPredOf") (EFieldAccess (EVar "mctx") "mcGraph"))) (EVar "addedObls")) (EApp (EApp (EDictApp "flatMap") (EVar "callPredOf")) (EVar "callObls")))) (DoLet false false (PVar "asked") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "filed") (EApp (EVar "Ref") (EVar "None"))) (DoExpr (ELam ((PVar "ids")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "asked")) (EBinOp "+" (EFieldAccess (EVar "asked") "value") (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "<=" (EFieldAccess (EVar "asked") "value") (EVar "wholeReads")) (EVar "preds") (EBlock (DoLet false false (PVar "byVar") (EMatch (EFieldAccess (EVar "filed") "value") (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "new") (EApp (EVar "predsByVar") (EApp (EVar "distinctVarPreds") (EVar "preds")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "filed")) (EApp (EVar "Some") (EVar "new")))) (DoExpr (EVar "new")))))) (DoExpr (EApp (EApp (EVar "predsAbout") (EVar "byVar")) (EVar "ids")))))))))))
(DTypeSig false "wholeReads" (TyCon "Int"))
(DFunDef false "wholeReads" () (ELit (LInt 8)))
(DTypeSig false "predsAbout" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc"))))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "predsAbout" ((PVar "byVar") (PVar "ids")) (EApp (EVar "IdMap.values") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "id")) (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "byVar")) (arm (PCon "Some" (PVar "mentioning")) () (EApp (EApp (EApp (EVar "IdMap.foldWithKey") (ELam ((PVar "m") (PVar "place") (PVar "p")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "place")) (EVar "p")) (EVar "m")))) (EVar "acc")) (EVar "mentioning"))) (arm (PCon "None") () (EVar "acc"))))) (EVar "IdMap.empty")) (EBinOp "::" (EVar "noVarKey") (EVar "ids")))))
(DTypeSig false "distinctVarPreds" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "distinctVarPreds" ((PVar "preds")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PAs "p" (PTuple (PVar "iface") (PVar "args") PWild)) (PVar "rest"))) (EMatch (EApp (EVar "bareVarIds") (EVar "args")) (arm (PCon "None") () (EBinOp "::" (EVar "p") (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")))) (arm (PCon "Some" (PList)) () (EBinOp "::" (EVar "p") (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")))) (arm (PCon "Some" (PAs "ids" (PCons (PVar "lead") PWild))) () (EBlock (DoLet false false (PVar "key") (EApp (EVar "oblIfaceKey") (EVar "iface"))) (DoLet false false (PVar "known") (EApp (EApp (EVar "optionOr") (EVar "IdMap.empty")) (EApp (EApp (EVar "IdMap.get") (EVar "lead")) (EVar "seen")))) (DoLet false false (PVar "same") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "Map.get") (EVar "ids")) (EVar "known")))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (EApp (EVar "tabKeyEq") (EVar "key"))) (EVar "same")) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")) (EBinOp "::" (EVar "p") (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "lead")) (EApp (EApp (EApp (EVar "Map.insert") (EVar "ids")) (EBinOp "::" (EVar "key") (EVar "same"))) (EVar "known"))) (EVar "seen"))) (EVar "rest"))))))))))) (EApp (EApp (EVar "go") (EVar "IdMap.empty")) (EVar "preds"))))
(DTypeSig false "bareVarIds" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "bareVarIds" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "bareVarIds" ((PCons (PVar "arg") (PVar "rest"))) (EMatch (EApp (EVar "normalize") (EVar "arg")) (arm (PCon "TVar" (PVar "cell")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EApp (EVar "tyvarId") (EVar "cell")) (EVar "$sec$s")))) (EApp (EVar "bareVarIds") (EVar "rest")))) (arm PWild () (EVar "None"))))
(DTypeSig false "noVarKey" (TyCon "Int"))
(DFunDef false "noVarKey" () (EUnOp "-" (ELit (LInt 1))))
(DTypeSig false "predsByVar" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "predsByVar" ((PVar "preds")) (ELetGroup ((lgb "filed" (clause ((PVar "byVar") (PTuple (PVar "place") (PAs "p" (PTuple PWild (PVar "args") PWild)))) (EBlock (DoLet false false (PVar "ids") (EIf (EApp (EVar "isEmptyL") (EVar "args")) (EListLit (EVar "noVarKey")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "id")) (EBlock (DoLet false false (PVar "known") (EApp (EApp (EVar "optionOr") (EVar "IdMap.empty")) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "m")))) (DoExpr (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "place")) (EVar "p")) (EVar "known"))) (EVar "m")))))) (EVar "byVar")) (EVar "ids"))))))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "filed")) (EVar "IdMap.empty")) (EApp (EVar "indexed") (EVar "preds")))))
(DTypeSig true "oblPredOf" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "oblPredOf" ((PVar "gctx") (PVar "o")) (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpMethodOcc" (PVar "typarams") (PVar "mty") (PVar "occ") (PVar "omitted")) () (EMatch (EApp (EApp (EApp (EApp (EVar "occurrenceDispatchMonos") (EVar "typarams")) (EVar "mty")) (EVar "occ")) (EVar "omitted")) (arm (PList) () (EListLit)) (arm (PVar "ds") () (EListLit (ETuple (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") (EVar "ds") (EFieldAccess (EVar "o") "loc")))))) (arm (PCon "OpExactReturn" (PVar "request")) () (EMatch (EApp (EApp (EVar "methodReturnArgs") (EVar "gctx")) (EVar "request")) (arm (PCon "Some" (PVar "ds")) () (EMatch (EVar "ds") (arm (PList) () (EListLit)) (arm PWild () (EListLit (ETuple (EFieldAccess (EVar "request") "mrrIface") (EVar "ds") (EFieldAccess (EVar "request") "mrrLoc")))))) (arm (PCon "None") () (EListLit)))) (arm (PCon "OpProjected") () (EListLit)) (arm (PCon "OpNumLit" PWild) () (EMatch (EFieldAccess (EFieldAccess (EVar "o") "pred") "args") (arm (PList) () (EListLit)) (arm (PVar "ds") () (EListLit (ETuple (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") (EVar "ds") (EFieldAccess (EVar "o") "loc"))))))))
(DTypeSig true "residualBoundPreds" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Mono")))))))))))
(DFunDef false "residualBoundPreds" ((PVar "sx") (PVar "generalizing") (PVar "boundIds") (PVar "iface") (PVar "ds") (PVar "loc")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "boundTyvarIds") (EVar "boundIds")) (EVar "ds"))) (EListLit) (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "i")) (EApp (EApp (EDictApp "elem") (EVar "i")) (EVar "boundIds")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "ds")))) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "chosen") (EIf (EVar "generalizing") (EVar "boundIds") (EListLit))) (DoLet false false (PVar "preds") (EApp (EApp (EApp (EApp (EApp (EVar "residualPredsOf") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (EVar "chosen")) (EApp (EVar "reqWalkStart") (ELit LUnit))) (EVar "iface")) (EVar "ds"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "keepBoundResidualPred") (EFieldAccess (EVar "sx") "sxModule")) (EVar "boundIds"))) (EVar "preds")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "keepBoundResidualPred" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "keepBoundResidualPred" ((PVar "mctx") (PVar "boundIds") (PTuple (PVar "iface") (PVar "args"))) (EMatch (EApp (EApp (EVar "boundTyvarIds") (EVar "boundIds")) (EVar "args")) (arm (PCon "Some" (PVar "ids")) () (EListLit (ETuple (EVar "iface") (EVar "ids") (EVar "args")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "residualMixedPred") (EVar "mctx")) (EVar "boundIds")) (EVar "iface")) (EVar "args")))))
(DTypeSig false "residualMixedPred" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Mono")))))))))
(DFunDef false "residualMixedPred" ((PVar "mctx") (PVar "boundIds") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "declaredOblArgId") (EVar "boundIds"))) (EVar "args"))) (DoLet false false (PVar "declared") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (DoLet false false (PVar "foreign") (ELam ((PVar "i")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "boundIds"))) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "declared"))))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "ids")) (EApp (EApp (EVar "anyList") (EVar "foreign")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EListLit) (EListLit (ETuple (EVar "iface") (EVar "ids") (EVar "args")))))))
(DTypeSig false "residualPredsOf" (TyFun (TyCon "SiteCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))))
(DFunDef false "residualPredsOf" ((PVar "sx") (PVar "chosen") (PVar "walk0") (PVar "iface0") (PVar "args0")) (ELetGroup ((lgb "go" (clause ((PVar "walk") (PVar "iface") (PVar "args")) (EIf (EApp (EVar "not") (EApp (EVar "anyConcreteHead") (EVar "args"))) (EListLit (ETuple (EVar "iface") (EVar "args"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EFieldAccess (EVar "sx") "sxModule")) (EFieldAccess (EVar "sx") "sxSite")) (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EVar "iface")) (EVar "args"))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "next")) () (EApp (EApp (EApp (EApp (EApp (EVar "solvedOnWalk") (EFieldAccess (EVar "sx") "sxModule")) (EVar "next")) (EVar "iface")) (EVar "args")) (ELam (PWild) (EBlock (DoLet false false (PVar "univ") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "residualUnivRef") "value")) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "findMatchingImplReqsU") (EVar "ReadsHead")) (EVar "sx")) (EVar "univ")) (EVar "iface")) (EVar "args")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "unroutedResidual") (EVar "sx")) (EVar "iface")) (EVar "args"))) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "reqs"))) () (EIf (EApp (EVar "not") (EApp (EApp (EApp (EApp (EApp (EVar "residualSelectionStable") (EFieldAccess (EVar "sx") "sxModule")) (EVar "chosen")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "reqToObligation") (EFieldAccess (EVar "sx") "sxModule")) (EVar "subst"))) (EVar "reqs"))) (EVar "iface")) (EVar "args"))) (EListLit (ETuple (EVar "iface") (EVar "args"))) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EApp (EApp (EApp (EVar "go") (EVar "next")) (EApp (EVar "fst") (EVar "r"))) (EApp (EVar "snd") (EVar "r"))))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "reqToObligation") (EFieldAccess (EVar "sx") "sxModule")) (EVar "subst"))) (EVar "reqs")))) (DoExpr (EApp (EApp (EApp (EVar "superCarriedResiduals") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "own")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "e")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EApp (EApp (EApp (EVar "go") (EFieldAccess (EVar "e") "sgWalk")) (EApp (EVar "fst") (EVar "r"))) (EApp (EVar "snd") (EVar "r"))))) (EApp (EApp (EApp (EApp (EApp (EVar "reqObligationsFor") (EVar "ReadsHead")) (EVar "sx")) (EVar "univ")) (EFieldAccess (EVar "e") "sgIface")) (EFieldAccess (EVar "e") "sgArgs"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "superGoalsEntered") (EFieldAccess (EVar "sx") "sxModule")) (EVar "univ")) (EVar "walk")) (EFieldAccess (EVar "sx") "sxSite")) (EVar "own")) (EVar "iface")) (EVar "args"))))))))))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EApp (EVar "go") (EVar "walk0")) (EVar "iface0")) (EVar "args0"))))
(DTypeSig false "unroutedResidual" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "unroutedResidual" ((PVar "sx") (PVar "iface") (PVar "args")) (EIf (EApp (EApp (EApp (EVar "residualRefutableNow") (EFieldAccess (EVar "sx") "sxModule")) (EVar "iface")) (EVar "args")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushNoImplError") (EFieldAccess (EVar "sx") "sxModule")) (EVar "iface")) (EFieldAccess (EVar "sx") "sxSite")) (EVar "args"))) (DoExpr (EListLit))) (EIf (EVar "otherwise") (EListLit (ETuple (EVar "iface") (EVar "args"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "residualRefutableNow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "residualRefutableNow" ((PVar "mctx") (PVar "iface") (PVar "args")) (EMatch (EApp (EVar "goalHeadCon") (EVar "args")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "hk")) () (EBinOp "&&" (EApp (EVar "monoVectorClosed") (EVar "args")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "ieHeadCandidateExists") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef") "value")) (EVar "iface")) (EVar "hk")))))))
(DTypeSig false "requiresDepthMsg" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String"))))
(DFunDef false "requiresDepthMsg" ((PVar "iface") (PVar "args")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot resolve this constraint: following the `requires` clauses of the matching impls still needed `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "iface") "irName"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "ppPredArgsShared") (EVar "args")))) (ELit (LString "` after "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "requiresNonShrinkingFuel")))) (ELit (LString " steps that did not make the goal smaller, the limit; make the `requires` of the impls in this chain smaller than their heads, or add a direct `impl "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "iface") "irName"))) (ELit (LString " ...` for one of the types in the chain"))))
(DTypeSig false "requiresCycleMsg" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))))
(DFunDef false "requiresCycleMsg" ((PVar "mctx") (PVar "parentIface") (PVar "parentArgs") (PVar "iface") (PVar "repeated")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "typesHere") (EVar "mctx")) (EVar "repeated"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot resolve this constraint: the `requires` of ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "requiringImplLabel") (EVar "mctx")) (EVar "parentIface")) (EVar "parentArgs")))) (ELit (LString " asks for `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "iface") "irName"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "ppPredArgsShared") (EVar "args")))) (ELit (LString "`, which this chain of `requires` is already resolving, so it never ends; change that `requires` clause so it does not lead back to a goal it resolves"))))))
(DTypeSig false "requiringImplLabel" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))
(DFunDef false "requiringImplLabel" ((PVar "mctx") (PVar "iface") (PVar "args")) (EMatch (EApp (EApp (EApp (EApp (EVar "ieSelectRowByIface") (EApp (EVar "siteFor") (EVar "mctx"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef") "value")) (EVar "iface")) (EVar "args")) (arm (PCon "Some" (PVar "row")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`impl ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "iface") "irName"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EVar "ppTyAtom")) (EApp (EVar "ieRowTys") (EVar "row")))))) (ELit (LString "`")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "the matching `impl ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "iface") "irName"))) (ELit (LString " ...`"))))))
(DTypeSig false "residualInferredPreds" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "residualInferredPreds" ((PVar "mctx") (PVar "boundIds") (PVar "preds")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "residualInferredPredOf") (EVar "mctx")) (EVar "boundIds"))) (EVar "preds")))
(DTypeSig false "residualInferredPredOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "residualInferredPredOf" ((PVar "mctx") (PVar "boundIds") (PTuple (PVar "iface") (PVar "ds") (PVar "loc"))) (EApp (EApp (EDictApp "flatMap") (EVar "leadInferredPred")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "residualBoundPreds") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "True")) (EVar "boundIds")) (EVar "iface")) (EVar "ds")) (EVar "loc"))))
(DTypeSig false "directInferredPreds" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "directInferredPreds" ((PVar "boundIds") (PVar "preds")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "directInferredPredOf") (EVar "boundIds"))) (EVar "preds")))
(DTypeSig false "directInferredPredOf" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "directInferredPredOf" ((PVar "boundIds") (PTuple (PVar "iface") (PVar "ds") PWild)) (EMatch (EApp (EApp (EVar "boundTyvarIds") (EVar "boundIds")) (EVar "ds")) (arm (PCon "Some" (PVar "ids")) () (EApp (EVar "leadInferredPred") (ETuple (EVar "iface") (EVar "ids") (EVar "ds")))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "leadInferredPred" (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "leadInferredPred" ((PTuple (PVar "iface") (PVar "ids") (PVar "args"))) (EMatch (EVar "ids") (arm (PCons (PVar "id") PWild) () (EListLit (ETuple (EVar "iface") (EVar "id") (EVar "args")))) (arm (PList) () (EListLit))))
(DTypeSig false "registerInferredFor" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyCon "Unit"))))))
(DFunDef false "registerInferredFor" ((PVar "mctx") (PVar "m") (PVar "scope") (PVar "slots")) (EIf (EApp (EVar "isEmptyL") (EVar "slots")) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EApp (EVar "setFunConstraintEntry") (EVar "mctx")) (EVar "m")) (EVar "slots"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerSlotPredGivens") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "scope")) (ELit (LInt 0))) (EVar "slots"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "promotedRef")) (EBinOp "::" (EVar "m") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "promotedRef") "value")))))))
(DTypeSig false "inferredPredicateSlots" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Mono")))) (TyApp (TyCon "List") (TyCon "PredicateSlot"))))
(DFunDef false "inferredPredicateSlots" ((PVar "vecs")) (EApp (EApp (EMethodRef "map") (EApp (EVar "predicateSlotFromExpanded") (EVar "omEmpty"))) (EApp (EVar "dedupSlotVecs") (EApp (EApp (EDictApp "flatMap") (EVar "inferredPredicatePair")) (EVar "vecs")))))
(DTypeSig false "inferredPredicatePair" (TyFun (TyTuple (TyCon "IfaceRef") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "inferredPredicatePair" ((PTuple (PVar "iface") (PVar "id") (PVar "args"))) (EIf (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString ""))) (EListLit) (EIf (EVar "otherwise") (EListLit (ETuple (ERecordCreate "CSlot" ((fa "csIface" (EVar "iface")) (fa "csId" (EVar "id")))) (EVar "args"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
