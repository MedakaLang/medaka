# META
source_lines=3617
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
-- `declaredPredicateSlots`, `setFunConstraintEntry`, the slot keys `cslotKey` and `cslotVecKey`),
-- with the lookups of an interface by constraint id they use (`ifaceForConstraintId`,
-- `ifaceForInferredId`).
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
  GivenMatch(..),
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
  ModulePassRows(..),
  predicateSlotIndexDeduped,
  predicateSlotIndexFront,
  predicateSlotIndexInsert,
  predicateSlotIndexKept,
  predicateSlotIndexMap,
  predicateSlotIndexOf,
  predicateSlotIndexOwn,
  predicateSlotIndexOwnRows,
  predicateSlotRowWithoutArgs,
  PredicateSlotSeed(..),
  predicateSlotSeed,
  predicateSlotsWithoutArgs,
  ConstraintReg,
  DeclaringBinder,
  DynCtx,
  dynFor,
  GoalWindow,
  GraphCtx,
  ImplRow,
  ImplUniverse,
  MethodReturnRequest,
  MethodReturnResolution,
  ModuleCtx,
  NumBoundary,
  PendingDictApp,
  ReqWalk,
  ScopedImplMethod,
  ScopedScheme,
  siteFor,
}
import types.tc_mono.{
  allConcreteHeads,
  anyConcreteHead,
  anyListM,
  boundTvarId,
  boundTyvarIds,
  cohApply,
  concreteHeadVarIds,
  containsI,
  declaredOblArgId,
  dedupI,
  findTvarInMono,
  headTyconMono,
  isBareTyvarMono,
  locEq,
  matchTyMono,
  monoArgUnboundIds,
  monoClosed,
  monosTvarIds,
  monoTyvarIds,
  monoUnboundIds,
  monoVarCells,
  monoVectorClosed,
  schemeIds,
  sigCellsOf,
  sigRigidBindings,
  spineHeadMono,
  stripTyConstraints,
  substMono,
  tconBuiltin,
  tyvarId,
  abstractSlotIds,
  declaredOblArgOk,
  oblArgKey,
  unrigidSig,
}
import types.tc_diag_text.{
  ambiguousImplMsg,
  elselessIfHelp,
  ordinalWord,
  qualifiedIfaceLabel,
  requiresUnroutedMsg,
  sigVarGoalMsg,
  undeclaredConstraintMsg,
}
import types.tc_state.{
  callUOblsWindow,
  renderEvidenceBinder,
  wWindow,
}
import types.tc_env.{
  builtinIfaceRef,
  ceMethodTyAt,
  dispatchTyparams,
  ieHeadCandidateExists,
  ieRowOfIface,
  ieRowTys,
  methodLevelConstraintVarNames,
  methodSlotKey,
  oblIfaceKey,
  sameIfaceDecl,
}
import types.tc_diag.{
  boundaryOwnsOpen,
  erredDuring,
  pushAmbiguityAt,
  pushBoundaryAmbiguity,
  pushNoImplError,
  pushTypeErrorHelpFixAt,
  pushTypeErrorOnceAt,
  pushTypeErrorOncePerSite,
}
import types.tc_scope.{argDispatchOf}
import types.tc_unify.{
  lowerOwnedRoot, monoUnboundVarLevels, recordOblAt, unifyIn
}
import types.tc_decls_types.{fromAstTypeE}
import types.tc_decls.{constraintIface, constraintVarNames, methodDictArityOf}
import types.tc_solve_givens.{
  activeDictVarOf,
  givenAnswers,
  givenVectorAt,
  goalGivenAt,
  predicateSlotKnownSupers,
  pushGiven,
  registerActiveDictVars,
  registerEachActive,
  registerFunPredGivenSlots,
  registerPredGiven,
  registerSlotPredGivens,
}
import types.tc_solve_entail.{
  goalCandidates,
  goalHeadCon,
  goalReach,
  goalRows,
  ieSelectRowByIface,
  noteNumericPredicateTrace,
  requiresNonShrinkingFuel,
  reqWalkEnter,
  reqWalkSeed,
  reqWalkStart,
  rowCountsFor,
  rowHeadMatches,
  findMatchingImplReqsU,
  headScopeAt,
  reportGivenQualifiers,
  reportHeadQualifiers,
  reportHeadRowsDiffer,
  settleGoalQualifiers,
  implMatchesU,
  implMatchesWithReqsU,
  univConcreteBucket,
  univHeadless,
}
import types.tc_solve.{
  answeredOnlyByBindingHead,
  builtinClassPresent,
  collectByParam,
  currentModuleMarks,
  determinationCandidates,
  dictAppsSince,
  enclosingVarIds,
  goalAnsweredBy,
  goalDefersOpenWorld,
  goalsOnVar,
  goalWindowOf,
  ifaceRefBare,
  ifaceRefNone,
  improvementPool,
  methodReturnAmbiguousWithoutGiven,
  methodReturnArgs,
  methodReturnResolutionValid,
  methodReturnWanted,
  noteMethodReturnTrace,
  noteWalkGoalDischarged,
  occurrenceDispatchMonos,
  outerRigidIds,
  predicateSlotKnownArgs,
  pushLocalDictApp,
  reqToObligation,
  residualSelectionStable,
  rigidHeadInstanceContext,
  sitesFor,
  solvedOnWalk,
  solveExactReturnOnce,
  superGoalClosure,
  uOblArgs,
  walkDispatch,
  walkGoalDischarged,
}
import types.solver_contract.{
  SolverOutcome(..),
  SolverFailure(..),
  ClassPredicate(..),
}
import frontend.ast.{
  Decl(..), Loc(..), Require(..), Super(..), Ty(..), implMethodName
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
  normalize,
  ppMonosShared,
  ppPredArgsShared,
  ppTyAtom,
}
import map.{Map(..)}
import support.ordmap.{
  omDelete,
  omEmpty,
  omFromNames,
  omHasKey,
  omInsert,
  omLookup,
  omMapValues,
  omSize,
  OrdMap,
}
import support.util.{
  allList,
  anyList,
  contains,
  dedupBy,
  filterList,
  isEmptyL,
  isNonEmptyL,
  lenKey,
  listLen,
}
import list.{indexed, reverse}
import string.{join}
import types.registry.{regKeyOfTab, regKeyRender}
import types.superclass.{superClosure}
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
-- checkSigConstraintCoverage/checkMethodRigidityCore/numCallObls/…) read (#838 §5.2).
-- The interface keeps its identity: every consumer feeds `schemeObligationsRef` or the
-- slot table, which are identity-keyed, and `forwardedVecObls` — an UNSIGNED
-- constrained forwarder's whole scheme context — reaches `schemeObligationsRef`
-- through exactly this tuple, so a bare projection would mint bare goals inside a
-- channel the rest of which carries identity.  Consumers that ask a SPELLING question
-- (`numCallObls`'s `"Num"` test, the survivor-obligation diagnostics) read `.irName`
-- at their own site.
oblAsTuple : GraphCtx -> UObligation -> (IfaceRef, List Mono, Option Loc)
oblAsTuple gctx o = (o.pred.iface, uOblArgs gctx o, o.loc)

-- the call channel's window, in the `oblAsTuple` shape.
export
callOblsWindow : ModuleCtx -> Int -> List (IfaceRef, List Mono, Option Loc)
callOblsWindow mctx mark =
  map (oblAsTuple mctx.mcGraph) (wWindow mctx.mcCells.obls mark)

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
  pushTypeErrorOncePerSite mctx TRequiresDepth loc (requiresDepthMsg iface args)
  None

-- After a candidate local generalized: the predicates its scheme quantifies become
-- its dictionary parameters, registered as givens of its own scope so the sites in
-- its body read them; occurrences inferred before generalization (recursive uses)
-- are applied to those same parameters.
export
registerLocalAbs : ModuleCtx ->
  String ->
  ScopeId ->
  Scheme ->
  Int ->
  Int ->
  Unit
registerLocalAbs mctx name lscope sch oblN0 callN0 =
  let boundIds = schemeIds sch
  let slots =
    if isEmptyL boundIds then
      []
    else
      localAbsSlots mctx name boundIds oblN0 callN0
  let st = mctx.mcGraph.graphRun.localAbs
  let recOccs = optionOr [] (omLookup name st.lasRecOccs.value)
  st.lasRecOccs := omDelete name st.lasRecOccs.value
  match slots
    [] => st.lasBinders := omInsert name None st.lasBinders.value
    _ =>
      registerSlotPredGivens mctx.mcGraph lscope 0 slots
      registerActiveDictVars mctx.mcGraph lscope 0 slots
      let la = LocalAbs {
        laScope = lscope,
        laSlots = slots,
        laParams = localAbsParams mctx.mcGraph lscope 0 slots,
      }
      st.lasBinders := omInsert name (Some la) st.lasBinders.value
      each (occ => pushLocalDictApp mctx name (fst occ) la [] (snd occ)) recOccs

localAbsSlots : ModuleCtx ->
  String ->
  List Int ->
  Int ->
  Int ->
  List PredicateSlot
localAbsSlots mctx name boundIds oblN0 callN0 =
  let addedObls = wWindow mctx.mcCells.implObls oblN0
  let callObls = callOblsWindow mctx callN0
  let preds =
    flatMap (oblPredOf mctx.mcGraph) addedObls ++ flatMap callPredOf callObls
  let vecs =
    directInferredPreds boundIds preds
      ++ residualInferredPreds mctx boundIds preds
  inferredPredicateSlots mctx name (dedupI (map inferredPredLead vecs)) vecs

localAbsParams : GraphCtx -> ScopeId -> Int -> List PredicateSlot -> List String
-- Bound: list built in tail position modulo cons: a where-local go loses the constant-stack loop until the lambda-lift pass (#4878); convert then.
-- lint-disable-next-line rule-threaded-invariant
localAbsParams _gctx _ _ [] = []
localAbsParams gctx lscope i (_ :: rest) =
  renderEvidenceBinder gctx (Scopes.binderAt lscope i)
    :: localAbsParams gctx lscope (i + 1) rest

-- One dict slot per distinct declared predicate (`dedupSlotVecs`'s key), in
-- declaration order.  A superinterface of a declared predicate takes no slot of its
-- own: the dictionary a slot receives carries its supers, and a superclass method is
-- answered by projecting that dictionary (the `ProjectedGiven` givens
-- `registerFunPredGiven` registers beside each slot).  Runs at ONE finalization point
-- (after inference, before realizeRecDictApps/dictPass), so the define side
-- (`dictArityOf`) and every call side (`dedupSlotVecs` over the callee's declared
-- slots) see the same slot sequence.  The dedup is per row, and runs only on the rows
-- it may change: the module's own, and those of the names the cross-module table it
-- was seeded from has unsettled.  The index is not rebuilt from the list.
export
dedupPredicateSlotsTable : ModuleCtx -> Unit -> Unit
dedupPredicateSlotsTable mctx _ =
  let idx = mctx.mcCells.funPredicateSlotsIdxRef.value
  mctx.mcCells.funPredicateSlotsRef :=
    dedupRows
      (predicateSlotIndexFront idx)
      (predicateSlotIndexKept idx)
      mctx.mcCells.funPredicateSlotsRef.value
  mctx.mcCells.funPredicateSlotsIdxRef :=
    predicateSlotIndexMap dedupPredicateSlots idx

-- [rows] with the slot dedup run on its first [front] rows and on the later rows named
-- in [kept], the rest shared as they are.
dedupRows : Int ->
  OrdMap Unit ->
  List (String, List PredicateSlot) ->
  List (String, List PredicateSlot)
dedupRows _ _ [] = []
dedupRows front kept (e :: rest)
  | front > 0 = dedupPredicateSlotEntry e :: dedupRows (front - 1) kept rest
  | omSize kept == 0 = e :: rest
  | otherwise =
    map
      (r => if omHasKey (fst r) kept then dedupPredicateSlotEntry r else r)
      (e :: rest)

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

-- [base] after the module [mctx] holds was checked over it and its table deduped
-- (`dedupPredicateSlotsTable`): the module's rows, then the rows of [base] named in
-- [declared] as they were, stripped of their vectors.  Only the module's own rows
-- carry vectors: every row the list took from [base] is stripped already.
export
funSlotTableAfterPass : ModuleCtx -> OrdMap Unit -> FunSlotTable -> FunSlotTable
funSlotTableAfterPass mctx declared base =
  let idx = mctx.mcCells.funPredicateSlotsIdxRef.value
  let own = predicateSlotIndexOwnRows idx
  let rows = stripFront own mctx.mcCells.funPredicateSlotsRef.value
  let restored = funSlotRowsNamed declared base
  funSlotTableAfterModule
    ModulePassRows {
      mprRows = if isEmptyL restored then rows else rows ++ restored,
      mprFresh = own,
      mprWritten =
        omMapValues predicateSlotsWithoutArgs (predicateSlotIndexDeduped idx),
      mprOwnNames = predicateSlotIndexOwn idx,
      mprKept = declared,
    }
    base

-- [rows] with the vectors of its first [n] rows dropped, the rest shared as they are.
stripFront : Int ->
  List (String, List PredicateSlot) ->
  List (String, List PredicateSlot)
stripFront _ [] = []
stripFront n (e :: rest)
  | n > 0 = predicateSlotRowWithoutArgs e :: stripFront (n - 1) rest
  | otherwise = e :: rest

dedupPredicateSlotEntry : (String, List PredicateSlot) ->
  (String, List PredicateSlot)
dedupPredicateSlotEntry entry = match snd entry
  [] => entry
  [_] => entry
  slots => (fst entry, dedupPredicateSlots slots)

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

-- S-slot-key-vector (#1866): keyed on the WHOLE PREDICATE — slot AND argument vector — so
-- the vector DOES participate in the arity decision.  `(Ix a Char, Ix a Bool) => …` is two
-- predicates sharing one interface spelling and one lead tyvar id; keying on `cslotKey`
-- alone merged them into ONE dict slot and both `ix x 'z'` and `ix x True` routed through
-- it (444 where the spec says 333, silently, all three engines agreeing).  `(Shw a, Shw a)`
-- is the case this must still collapse — genuinely the SAME predicate written twice — and
-- it does, because its two vectors key identically.
-- The two id-free expansion entry points stay in step BECAUSE the widening is a SUFFIX:
-- the interface-keyed one carries no vectors at all, so every one of
-- its keys gains the same constant empty suffix and its slot SEQUENCE is byte-unchanged.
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
-- It is never a dedup key on its own: the only `dedupBy` over slots is
-- `dedupSlotVecs`, over `cslotVecKey`.  A slot dedup without the vectors would merge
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

-- [iface] plus its transitive `requires` supers (a `Ord a =>` constraint also supplies
-- the `Eq` dict, which its dictionary carries).  Prelude and user super chains alike.
-- Its callers hold interface SPELLINGS (they carry no origin), so
-- the lookup is by spelling over `superDeclsRef`, first match; every other superclass
-- reader looks interfaces up by identity (`superLookup`).
export
ifaceSelfAndSupers : ModuleCtx -> String -> List String
ifaceSelfAndSupers mctx iface =
  map
    (n => n.superIface.irName)
    (superClosure
      (ir => ifaceSupersOf mctx.mcCells.superDeclsRef.value ir.irName)
      (_ _ _ => Some ())
      (ir _ => ir.irName)
      [(ifaceRefBare iface, ())])

-- the unbound var ids that any pending `Num` obligation in [obls] constrains (the
-- operand monos recorded by recordIfaceObligation / the literal infer arm)
export
numConstrainedIds : List UObligation -> List Int
numConstrainedIds obls = flatMap numObligIds obls

export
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
-- instance's variables fresh, or a given covers them.
goalSatisfiable : ModuleCtx -> OrdMap Unit -> UObligation -> List Mono -> Bool
goalSatisfiable mctx rigidIds o args =
  isNonEmptyL
      (goalCandidates mctx rigidIds args (goalRows mctx o.pred.iface args))
    || goalGivenAt mctx.mcGraph o.pred.iface args o.uoScope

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
          boundary.nbSurvivingIds
          boundary.nbDefaultObls
          member
        handOffAbsentNumVars dyn.dcModule owner member boundary.nbDefaultObls
      _ => panic "NumBoundaryOwnedMember must carry exactly one member"
    NumBoundaryOwnedGroup _ =>
      defaultAbsentNumWith
        dyn
        defaultOwnerPolicy
        guard
        boundary.nbSurvivingIds
        boundary.nbDefaultObls
        boundary.nbMembers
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

-- A local binding's Num roots that its type does not mention (a key literal it
-- consumes) are no scheme's and no caller's, but its goals may still connect them
-- to variables the enclosing boundary settles, and that boundary determines before
-- it defaults.  They are lowered to the enclosing level, as `lowerToCurrent` lowers
-- a value-restricted type, so that boundary owns them.  A deeper root is an inner
-- binding's and stays where it is.
handOffAbsentNumVars : ModuleCtx -> Int -> Mono -> List UObligation -> Unit
handOffAbsentNumVars mctx owner member obls =
  let inT = monoUnboundIds member
  each
    (id =>
      if containsI id inT then
        ()
      else match liveNumVarGo id obls
        Some m => lowerOwnedRoot mctx owner m
        None => ())
    (dedupI (numConstrainedIds obls))

defaultAmbiguousNumWith : DynCtx ->
  Option Int ->
  ArmedGuard ->
  OrdMap Unit ->
  List UObligation ->
  Mono ->
  Unit
defaultAmbiguousNumWith dyn ownerPolicy guard protectedIds obls t =
  let argIds = monoArgUnboundIds t
  let inT = monoUnboundIds t
  let candidates = unprotectedNumCandidates protectedIds obls
  groundNumVarsWith
    dyn
    ownerPolicy
    guard
    obls
    (filterList
      (id => containsI id inT && not (containsI id argIds))
      candidates)

-- group-level defaulting: ground every unprotected Num-constrained var NOT reachable
-- from an ARGUMENT position of ANY member's type.  [monos] = the group's member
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
  let argIds = flatMap monoArgUnboundIds monos
  let candidates = unprotectedNumCandidates protectedIds obls
  groundNumVarsWith
    dyn
    ownerPolicy
    guard
    obls
    (filterList (id => not (containsI id argIds)) candidates)

-- where-component defaulting: ground every unprotected Num-constrained var no
-- member's type mentions (a var consumed inside a body, `n = length [1, 2]`).
-- A var a member's type mentions generalizes with its constraint instead.
defaultAbsentNumWith : DynCtx ->
  Option Int ->
  ArmedGuard ->
  OrdMap Unit ->
  List UObligation ->
  List Mono ->
  Unit
defaultAbsentNumWith dyn ownerPolicy guard protectedIds obls monos =
  let inTypes = flatMap monoUnboundIds monos
  let candidates = unprotectedNumCandidates protectedIds obls
  groundNumVarsWith
    dyn
    ownerPolicy
    guard
    obls
    (filterList (id => not (containsI id inTypes)) candidates)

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

-- A local binding's surviving set: its one member's, over its goals on both
-- windows.
export
memberTiedSurvivors : ModuleCtx ->
  Mono ->
  List UObligation ->
  Int ->
  OrdMap Unit
memberTiedSurvivors mctx member addedObls callN0 =
  tiedSurvivors
    mctx.mcGraph
    [member]
    (localNumGuard mctx addedObls callN0)
    omEmpty

-- A local binding's or `where` component's D3 clause 3 inputs: its goals on both
-- windows, with the variables of an enclosing binder held rigid.  Called right
-- after the boundary's level is exited.
export
localNumGuard : ModuleCtx -> List UObligation -> Int -> NumGuard
localNumGuard mctx addedObls callN0 = NumGuard {
  ngGoals = addedObls ++ callUOblsWindow mctx callN0,
  ngRigidIds = omEmpty,
  ngOuterBelow = Some (mctx.mcCells.currentLevel.value + 1),
}

connectedTiedIds : GraphCtx ->
  List Int ->
  List Mono ->
  List UObligation ->
  List Int
connectedTiedIds gctx enclosing members obls =
  match enclosing ++ flatMap monoArgUnboundIds members
    [] => []
    seedList =>
      let seeds = idSetOf seedList Tip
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
idSetOf : List Int -> Map Int Unit -> Map Int Unit
idSetOf [] acc = acc
idSetOf (i :: more) acc = idSetOf more (IdMap.set i () acc)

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
  groundNumVarsWith dyn ownerPolicy guard obls candidates

-- per-binding defaulting: run the member rule on each placeholder mono
defaultEachMemberWith : DynCtx ->
  Option Int ->
  ArmedGuard ->
  OrdMap Unit ->
  List UObligation ->
  List Mono ->
  Unit
defaultEachMemberWith dyn ownerPolicy guard protectedIds obls xs0 = go xs0
  where
    go [] = ()
    go (m :: rest) =
      defaultAmbiguousNumWith dyn ownerPolicy guard protectedIds obls m
      go rest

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
-- (`headTyconMono`, `activeDictVarOf`, `allConcreteHeads`) inspect a bare dispatch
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

-- Ground each id to Int by unifying the live var carrying it (found among [obls]'
-- Num operand monos — refs alias post-unify, grounding any grounds all), unless
-- D3 clause 3 withholds it.
groundNumVarsWith : DynCtx ->
  Option Int ->
  ArmedGuard ->
  List UObligation ->
  List Int ->
  Unit
groundNumVarsWith dyn ownerPolicy guard obls xs0 = go xs0
  where
    go [] = ()
    go (id :: rest)
      | omHasKey
        (intToString id)
        dyn.dcModule.mcGraph.graphRun.localAbs.lasQuantified.value = go rest
    go (id :: rest) =
      match liveNumVarGo id obls
        Some m =>
          if numDefaultOwnerAllows ownerPolicy m then
            groundOrWithhold dyn guard id m
        None => ()
      go rest

groundOrWithhold : DynCtx -> ArmedGuard -> Int -> Mono -> Unit
groundOrWithhold dyn guard id m =
  if defaultKeepsGoalsSatisfiable dyn.dcModule guard id then
    unifyIn dyn m (tconBuiltin "Int")
  else
    guard.agWithheld := m :: !guard.agWithheld

export
liveNumVarGo : Int -> List UObligation -> Option Mono
liveNumVarGo _ [] = None
liveNumVarGo id (o :: rest) = match o.oblProj
  OpMethodOcc _ _ occ _ =>
    if o.pred.iface.irName == "Num" then match findTvarInMono occ id
      Some m => Some m
      None => liveNumVarGo id rest
    else
      liveNumVarGo id rest
  OpExactReturn request =>
    if o.pred.iface.irName
      == "Num" then match findTvarInMono request.mrrOccurrence id
      Some m => Some m
      None => liveNumVarGo id rest
    else
      liveNumVarGo id rest
  OpProjected => liveNumVarGo id rest
  OpNumLit occ => match findTvarInMono occ id
    Some m => Some m
    None => liveNumVarGo id rest

-- the (typarams, supers) of interface [target], scanning DInterface decls; None if
-- no such interface is in scope.
ifaceSupersOf : List Decl -> String -> Option (List String, List Super)
ifaceSupersOf [] _ = None
ifaceSupersOf ((DAttrib _ d) :: rest) target = match ifaceSupersOf [d] target
  Some r => Some r
  None => ifaceSupersOf rest target
ifaceSupersOf ((DInterface { pub = _, def = _, name, typarams, supers, methods = _ }) :: rest) target
  | name == target = Some (typarams, supers)
  | otherwise = ifaceSupersOf rest target
ifaceSupersOf (_ :: rest) target = ifaceSupersOf rest target

-- does some impl in the bucket have a RECEIVER (first head type) matching the single
-- dispatch mono [dm]?  (the call-obligation path carries only the receiver mono.)
bucketRecvMatch : List (List Ty, List Require) -> Mono -> Bool
bucketRecvMatch [] _ = False
bucketRecvMatch ((tys, _) :: rest) dm = match tys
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
-- `pushTypeErrorOnceAt` collapses two IDENTICAL rendered messages to one report —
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
    Solved (GivenEvidence _) =>
      reportGivenAnswerQualifiers
        (siteFor mctx)
        request.mrrLoc
        request.mrrScope
        resolution.mrrWanted.predicate
    Solved (InstanceEvidence _ _ prerequisites _) =>
      reportSelectedHeadRows
        (siteFor mctx)
        request.mrrLoc
        resolution.mrrWanted.predicate
        resolution.mrrSelectedRow
      checkReqObligations
        (siteFor mctx)
        univ
        (reqWalkSeed
          resolution.mrrWanted.predicate.predicateInterface
          resolution.mrrWanted.predicate.predicateArguments)
        request.mrrLoc
        request.mrrScope
        (map prerequisiteObligation prerequisites)
    Solved (SuperclassEvidence _ _) => ()
    Deferred _ _ => ()
    Insoluble wanted MissingInstance =>
      pushNoImplError
        mctx
        wanted.predicate.predicateInterface.irName
        request.mrrLoc
        wanted.predicate.predicateArguments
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
  let args = map normalize wanted.predicateArguments
  match headScopeAt sx.sxModule (ieRowTys row) args
    HeadRowsDiffer =>
      reportHeadRowsDiffer
        { sx | sxSite = loc }
        wanted.predicateInterface
        (ieRowTys row)
        args
    HeadHolds subst =>
      reportHeadQualifiers
        { sx | sxSite = loc }
        wanted.predicateInterface
        (ieRowTys row)
        subst
        args
    HeadShapeDiffers => ()

-- A return-position goal a given answers holds its qualifiers to the given's
-- vector, as a goal the checker's own given test answers does.
reportGivenAnswerQualifiers : SiteCtx ->
  Option Loc ->
  ScopeId ->
  ClassPredicate ->
  Unit
reportGivenAnswerQualifiers sx loc scope wanted =
  let args = map normalize wanted.predicateArguments
  match givenVectorAt sx.sxModule.mcGraph wanted.predicateInterface args scope
    Some given =>
      reportGivenQualifiers
        { sx | sxSite = loc }
        wanted.predicateInterface
        given
        args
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

    pushNoImplError mctx iface.irName loc args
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
  else if not (allConcreteHeads args) then
    -- The ONE per-channel branch (the call and impl channels differ only here).  IMPL channel
    -- (deferNonGround) defers a non-ground obligation unconditionally; the signed-body
    -- coverage census below verifies that its complete predicate is declared.  CALL
    -- channel gives the goal the undetermined-goal verdict.

    if deferNonGround then
      ()
    else
      checkUndeterminedObligations mctx iface args loc scope
  else match oblCallVerdict mctx univ iface args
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
    -- A goal a given in scope answers is not reduced through an instance: a
    -- given strictly precedes instance selection (DICT-SEMANTICS §3), and it
    -- is the only evidence for a goal at a row the binder's caller chooses.
    Some True => match givenVectorAt mctx.mcGraph iface args scope
      Some given =>
        reportGivenQualifiers { siteFor mctx | sxSite = loc } iface given args
      None =>
        checkNestedReqs
          (siteFor mctx)
          univ
          (reqWalkStart ())
          iface
          args
          loc
          scope
    Some False => checkOneCallObligationNoImpl mctx iface args loc scope

-- the no-impl tail of `checkOneCallObligation` — reached when the goal is neither a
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
  --     this conjunct that program becomes a SILENT ACCEPT — MEASURED: `check` exit 0,
  --     0 errors, on `test/typecheck_error_fixtures/rigid_mono_head_key.mdk`, whose
  --     golden is exactly this reject.  [W-QUIETER]: that is a severity INCREASE, not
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
  else if any
    (i => elem i mctx.mcCells.poisonedVars.value)
    (flatMap monoUnboundIds args) then
    -- A variable of the goal is one an earlier diagnostic explained.
    ()
  else
    -- reportNumOrNoImpl is a strict superset
    -- of pushNoImplError — it reframes a ground `Num`-obligation tracing to a numeric
    -- LITERAL (loc-keyed `numlitReframeLoc`, not prov-keyed) into `T-TYPE-MISMATCH`, and
    -- degrades to pushNoImplError verbatim for any non-literal (every call obligation) —
    -- so this restores the impl channel's literal-mismatch diagnostic quality byte-for-byte.

    reportNumOrNoImpl mctx iface.irName args loc

-- #1867 + PERF (#1974): the ONE call-obligation verdict, answered from ONE pair of
-- bucket lookups.  It fuses two questions over THE SAME buckets, the truncation test
-- and the match test, which asked separately would each re-mint (and re-RENDER, see
-- `insertUnivImplAt`) its registry key:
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
oblCallVerdict : ModuleCtx ->
  ImplUniverse ->
  IfaceRef ->
  List Mono ->
  Option Bool
oblCallVerdict _mctx univ iface [a0] =
  let cb = univConcreteBucket univ iface (headTyconMono a0)
  if bucketAnyLonger cb 1 then
    None
  else
    let hb = univHeadless univ iface
    if bucketAnyLonger hb 1 then
      None
    else
      Some (bucketRecvMatch cb a0 || bucketRecvMatch hb a0)
oblCallVerdict mctx univ iface args = Some (implMatchesU mctx univ iface args)

bucketAnyLonger : List (List Ty, List Require) -> Int -> Bool
bucketAnyLonger [] _ = False
bucketAnyLonger ((tys, _) :: rest) n = listLen tys > n || bucketAnyLonger rest n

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
    reportUndeterminedGoal
      mctx
      rigidIds
      (goalWindowOf mctx.mcGraph [])
      iface
      args
      loc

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

-- An undetermined goal no verdict is owed for.  A `Num` goal belongs to literal
-- defaulting (a spelling test, see `checkOneCallObligation`).  A closed goal is
-- the obligation gate's.  A goal whose variable a primary mismatch already
-- explained is not reported twice.  A goal generalization abstracts is the
-- caller's: every free variable in it is quantified by a scheme, the test residual
-- selection admits a predicate into a scheme by (`declaredOblArgOk`).  A goal each
-- argument of which is a forwarded enclosing dictionary's variable, or that a
-- given answers, is answered.
export
undeterminedGoalExempt : ModuleCtx -> IfaceRef -> List Mono -> ScopeId -> Bool
undeterminedGoalExempt mctx iface args scope =
  iface.irName == "Num"
    || monoVectorClosed args
    || any
      (i => elem i mctx.mcCells.poisonedVars.value)
      (flatMap monoUnboundIds args)
    || allList
      (declaredOblArgOk (i => IdMap.has i mctx.mcCells.deferrableVarIds.value))
      args
    || allList (a => isSome (activeDictVarOf mctx.mcGraph a scope)) args
    || goalGivenAt mctx.mcGraph iface args scope

-- The verdict on an undetermined goal (DICT-SEMANTICS §3, §4.2 OD3).  No unifying
-- instance is `T-NO-IMPL`: no later binding can satisfy it.  Two or more counted
-- candidates with no stable minimum is `T-AMBIGUOUS-INSTANCE`: the goal has no
-- type to choose its dictionary by.  One candidate, or a stable minimum,
-- determines the goal.
reportUndeterminedGoal : ModuleCtx ->
  OrdMap Unit ->
  GoalWindow ->
  IfaceRef ->
  List Mono ->
  Option Loc ->
  Unit
reportUndeterminedGoal mctx rigidIds window iface args loc =
  match goalCandidates mctx rigidIds args (goalRows mctx iface args)
    [] => reportUndeterminedNoImpl mctx iface args loc
    unifying =>
      match goalReach mctx args (verdictCandidates mctx window args unifying)
        ReachMany =>
          pushBoundaryAmbiguity
            mctx
            rigidIds
            args
            loc
            (ambiguousImplMsg iface.irName)
        _ => ()

-- DIAGNOSTIC-CODES-DESIGN `T-NO-IMPL` for an undetermined goal.  A one-position
-- goal names its interface by its declaring module, so the diagnostic says which
-- of two same-spelled declarations lacks an impl; a vector renders each variable
-- as `_`.
export
reportUndeterminedNoImpl : ModuleCtx ->
  IfaceRef ->
  List Mono ->
  Option Loc ->
  Unit
reportUndeterminedNoImpl mctx iface [a] loc =
  pushNoImplError mctx (qualifiedIfaceLabel iface) loc [a]
reportUndeterminedNoImpl mctx iface args loc =
  pushTypeErrorOnceAt
    mctx
    TNoImpl
    loc
    (undeterminedNoImplMsg mctx.mcGraph iface.irName args)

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
      reportUndeterminedGoal mctx rigidIds window o.pred.iface args o.loc
    else
      reportMixedGoalAmbiguity mctx rigidIds window o.pred.iface args o.loc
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
        TVar cell => groundOrWithhold (dynFor mctx) guard (tyvarId cell) m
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
  Option Loc ->
  Unit
reportMixedGoalAmbiguity mctx rigidIds window iface args loc =
  let unifying = goalCandidates mctx omEmpty args (goalRows mctx iface args)
  match goalReach mctx args (verdictCandidates mctx window args unifying)
    ReachMany =>
      pushBoundaryAmbiguity
        mctx
        rigidIds
        args
        loc
        (ambiguousImplMsg iface.irName)
    _ => ()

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
-- determination has run.  The boundary owns that variable and nothing after it
-- can choose it, so a goal on it that two or more candidates still unify with is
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
  let heldIds = idSetOf (flatMap monoUnboundIds withheld) Tip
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
    let unifying = goalCandidates mctx rigidIds args (goalRows mctx iface args)
    match goalReach mctx args (verdictCandidates mctx window args unifying)
      ReachMany =>
        pushBoundaryAmbiguity
          mctx
          rigidIds
          args
          o.loc
          (ambiguousImplMsg iface.irName)
      _ => ()

hasVectorArgs : GraphCtx -> UObligation -> Bool
hasVectorArgs gctx o = listLen (uOblArgs gctx o) >= 2

-- DIAGNOSTIC-CODES-DESIGN `T-NO-IMPL`, undetermined vector: each variable renders
-- as `_`, since a letter would read as a name the program wrote.
undeterminedNoImplMsg : GraphCtx -> String -> List Mono -> String
undeterminedNoImplMsg gctx iface args =
  let holes = map (c => (tyvarId c, TRigid "_")) (flatMap monoVarCells args)
  let shown = map (substMono gctx holes [] []) args
  let positions = indexed args
  let fixed = filterList (p => monoClosed (snd p)) positions
  let open = filterList (p => not (monoClosed (snd p))) positions
  let head = "no impl of \{iface} for \{ppPredArgsShared shown}"
  if isNonEmptyL fixed && allList (p => isBareTyvarMono (snd p)) open then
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
-- context gives it.  The head matcher with [sigIds] free (`rowHeadMatches` on
-- [args]) and the same matcher with them rigid disagree on exactly such a goal.
-- A binder runs it at its close over the goals recorded inside it, while its
-- declared variables are still free cells: a top-level group after improvement and
-- defaulting (`sccProtectedSignatureIds`), a method body after its own (the
-- method signature's variables), an expression annotation once the annotated
-- expression has met its written type.  A generalized local declares nothing a
-- programmer wrote, so it runs no check of its own: its goals are improved before
-- it generalizes (`improveLocalGoals`), its quantified variables turn rigid at
-- generalization (`declareRigidVars`), each goal improvement leaves on them stays in
-- its scheme, and each use poses that goal to the binder enclosing the use.
export
checkSigVarGoals : ModuleCtx ->
  DeclaringBinder ->
  OrdMap Unit ->
  List (String, Ty, List (String, Mono)) ->
  List UObligation ->
  Unit
checkSigVarGoals mctx binder sigIds sigTvMaps obls
  | omSize sigIds == 0 = ()
  | otherwise = each (o => checkSigVarGoal mctx binder sigIds sigTvMaps o) obls

checkSigVarGoal : ModuleCtx ->
  DeclaringBinder ->
  OrdMap Unit ->
  List (String, Ty, List (String, Mono)) ->
  UObligation ->
  Unit
checkSigVarGoal mctx binder sigIds sigTvMaps o =
  let args = map normalize (uOblArgs mctx.mcGraph o)
  let cells = flatMap monoVarCells args
  match sigCellsOf sigIds cells
    [] => ()
    own =>
      let iface = o.pred.iface
      let rows = filterList (ieRowOfIface iface) (improvementPool mctx args)
      let rigidArgs =
        map (substMono mctx.mcGraph (sigRigidBindings sigIds cells) [] []) args
      if anyList (rowHeadMatches mctx args) rows
        && not (anyList (rowHeadMatches mctx rigidArgs) rows)
        && not (goalGivenAt mctx.mcGraph iface args o.uoScope) then
        pushTypeErrorOnceAt
          mctx
          TMissingConstraint
          o.loc
          (sigVarGoalMsg binder sigTvMaps (map tyvarId own) iface args)
        -- The goal's other variables are explained by this report, so no later
        -- verdict on a goal over them reports it again.
        let ownIds = map tyvarId own
        mctx.mcCells.poisonedVars :=
          filterList
              (i => not (containsI i ownIds))
              (flatMap monoUnboundIds args)
            ++ mctx.mcCells.poisonedVars.value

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
-- instance's `requires` is checked too (`superGoalsEntered`).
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
    -- A goal this walk already checked clean is not checked again (`WalkMemo`): every
    -- diagnostic below it is pushed at the walk's one [loc], so a repeat can only
    -- repeat a push.
    Some next if walkGoalDischarged next iface args => ()
    Some next =>
      let (erred, _) = erredDuring sx.sxModule (_ =>
        checkEnteredReqs sx univ next iface args loc scope
        each
          (e => checkEnteredReqs sx univ e.sgWalk e.sgIface e.sgArgs loc scope)
          (superGoalsEntered sx.sxModule univ walk loc [] iface args))
      if erred then () else noteWalkGoalDischarged next iface args

-- R-SUPER-CARRY (DICT-SEMANTICS §6.1.4 point 4).  A dictionary for a goal carries one
-- for each of its interface's supers at the same arguments, transitively, each built
-- by the instance that super goal selects, so that instance's `requires` is part of
-- the goal's residual at every walk that reduces the goal: the end-of-body checker
-- (`checkNestedReqs`), a generalizing or signed binder (`residualPredsOf`) and an impl
-- body (`implGoalResiduals`).  The declaration entails the context of the super
-- instance its head selects (`checkImplSuperContexts`), so only a strictly more
-- specific super instance adds a goal.  A super goal is entered beside the goal, on the
-- walk that reached it, as the route walk enters it (`superRoutesAt`), a cycle or
-- spent fuel reported at [loc].  A super goal [answered] gives, itself or through its
-- supers, is not entered: the construction's ladder tries givens before instances.  Any
-- other super goal is a selection, whatever its arguments are (constructed, arrows or
-- variables alone), and is entered when an instance matches it.  One no instance
-- matches is the impl declaration's error (`checkImplSuperContexts`): the
-- declaration's existence match (`superHeadCovers`) holds the head variables rigid and
-- binds a repeated impl variable consistently, as `implMatchesU` does here.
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
  | not (implMatchesU mctx univ sup supArgs) = []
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
-- THE `None` arm is not "nothing to check" — it is Door 4's `None` arm, one
-- consumer over.  See `unroutedGroundReqs` directly below for why it rejects.
reqObligationsFor : HeadUse ->
  SiteCtx ->
  ImplUniverse ->
  IfaceRef ->
  List Mono ->
  List (IfaceRef, List Mono)
reqObligationsFor use sx univ iface args =
  match findMatchingImplReqsU use sx univ iface args
    None => unroutedGroundReqs sx univ iface args
    Some (subst, reqs) => map (reqToObligation sx.sxModule subst) reqs

-- ── SA-1 / "Door 4b": the GROUND goal's un-plumbed case is a LOUD reject too ──
-- Door 4 (`unroutedResidual`, on `residualPredsOf`'s `None` arm) made the
-- two-registry disagreement loud for a DEFERRED goal.  It has exactly one call site,
-- and a goal that never becomes a residual predicate never reaches it: a GROUND goal
-- (`Tag (Wrap Int)` — from a type signature, or from literal defaulting on a nullary
-- binding) is discharged here instead, by the end-of-body obligation checker
-- (`checkOneCallObligation` -> `checkNestedReqs` -> this function), which has the SAME
-- split.  `oblCallVerdict` accepts over the graph-global `IE` while
-- `findMatchingImplReqsU`'s evidence legs could not recover the requires.  ARCH
-- The only prefix read left is the HEADLESS fallback `firstReqMatch
-- (univHeadless univ iface)` over `residualUnivRef` — see Door 4's block for the full
-- narrowing.  The split is narrower, not closed — so the impl's
-- `requires` are never recovered, no dict is built, and the emitted call is one
-- argument short of the impl it dispatches to.
-- MEASURED at `0b953165` on #1564's own four files with `export nest : Int -> String`
-- added to `nest.mdk` and NOTHING else changed: `check` exit 0 (`main : Unit`),
-- `run` exit 1 `E-PANIC: putStrLn: not a String`, `build` exit 0, and the built binary
-- exit **139** (segmentation fault); the control (the two import lines swapped) is
-- clean on all four arms and prints `wrap(int)`.  Same defect, same mechanism, one
-- signature away from the reproduction Door 4 was verified against.
-- Reject, do not route.  Handing this arm the `requires` from `univ` would be
-- "move only the checker's leg" — `TYPECHECK-TARGET-ARCHITECTURE.md:1814-1815` defers
-- both the re-key and the reader move to B-2 BY NAME, and the tree has already MEASURED
-- that desynchronizing the checker from the router yields an `argReqRoute` of `RNone`
-- and a binary that still faults (#1560).  So this reads
-- `univ` for a yes/no REJECT PREDICATE only: no obligation is discharged from it, no
-- scheme and no route changes, and both arms still return `[]`.
-- Why the test is this one.  It shipped NARROWER than Door 4's, which fired on
-- `implMatchesU` alone and so did not ask whether the matched impl HAS a `requires`.
-- 🪦 that asymmetry is gone: sa-4 (owner ruling RUN-055) moved `unroutedResidual` onto
-- this same predicate, so both guards now read `implMatchesWithReqsU`.  This site could
-- never have afforded the bare twin: EVERY ground obligation in every
-- program reaches here, including a no-`requires` impl whose evidence is a bare route
-- word and needs no dict at all (MEASURED by R5: `define i64 @mdk_nest__nest(i64
-- %arg0)`, arity 1, no dict) — rejecting those would be a false reject on programs that
-- run correctly.  So the predicate is "some impl that MATCHES these args carries a
-- non-empty `requires`", i.e. exactly "a dictionary would have to be passed here".
-- The disjunctive form (ANY matching impl, not the selected one) is the LOUD fail
-- direction: the selector that would name the winner is the registry that just failed.
-- The message is `requiresUnroutedMsg` — DOOR 4'S own, verbatim, and that sharing is
-- LOAD-bearing, not laziness.  A DEFERRED goal reaches BOTH guards (this checker runs on
-- `Tag (Wrap a)` too — `allConcreteHeads` is about head TYCONS, so a partially-free
-- vector still gets here), so a second, differently-worded message would DOUBLE-REPORT
-- the same defect at the same span.  MEASURED: with a bespoke ground-shaped message,
-- `check --json` on #1564's own `main.mdk` emitted TWO `T-REQUIRES-UNROUTED`
-- diagnostics at range 2:16-2:21 and the must-fail pin flipped to DRAINED on a live
-- bug.  `pushTypeErrorOnceAt` dedups on the MESSAGE, so identical text collapses the
-- pair to one report by construction.  Consequence for SA-5 / item 4: the wording
-- now serves two sites, and its *"the module where this binding is generalized"* clause
-- is inaccurate on THIS one (nothing is generalized at a ground use site).  Reword it
-- for both, and do not fix that by re-splitting the text.
unroutedGroundReqs : SiteCtx ->
  ImplUniverse ->
  IfaceRef ->
  List Mono ->
  List (IfaceRef, List Mono)
unroutedGroundReqs sx univ iface args
  | implMatchesWithReqsU sx.sxModule univ iface args =
    pushTypeErrorOnceAt
      sx.sxModule
      TRequiresUnrouted
      sx.sxSite
      (requiresUnroutedMsg iface args)
    []
  | otherwise = []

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
checkReqOne sx univ walk iface args loc scope
  -- An open prerequisite is judged at its boundary (`nestedRequireGoals`), where the
  -- impl-head and signature variables it may mention are known to be rigid.
  | not (allConcreteHeads args) = ()
  | otherwise = match givenVectorAt sx.sxModule.mcGraph iface args scope
    Some given => reportGivenQualifiers { sx | sxSite = loc } iface given args
    None => checkUngivenReq sx univ walk iface args loc scope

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
  | implMatchesU sx.sxModule univ iface args =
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
  | otherwise = pushNoImplError sx.sxModule iface.irName loc args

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
reportNumOrNoImpl : ModuleCtx -> String -> List Mono -> Option Loc -> Unit
reportNumOrNoImpl mctx iface args loc
  | iface == "Num" && numlitReframeLoc mctx loc =
    numlitMismatchPush mctx args loc
  | otherwise = pushNoImplError mctx iface loc args

numlitMismatchPush : ModuleCtx -> List Mono -> Option Loc -> Unit
numlitMismatchPush mctx args loc =
  let hint = numlitMismatchHint mctx loc args
  let msg = numlitMismatchMsg mctx loc args
  pushTypeErrorHelpFixAt
    mctx
    TTypeMismatch
    loc
    (if hint == "" then msg else "\{msg}; \{hint}")
    hint
    None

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
numlitMismatchMsg mctx loc args = match numlitCtxKind mctx loc
  Some JoinIf =>
    "`if` branches have different types: Int vs \{ppMonosShared args}"
  Some JoinList =>
    "list elements have different types: Int vs \{ppMonosShared args}"
  Some JoinCons => "`::` head is Int but the list holds \{ppMonosShared args}"
  _ => "type mismatch: Int literal vs \{ppMonosShared args}"

-- Hint appended to `numlitMismatchMsg`.  Only the else-less `if` has a remedy
-- the message itself does not already state; the if/list/cons joins name both
-- types, so a "make them the same" hint would only repeat the fault.
numlitMismatchHint : ModuleCtx -> Option Loc -> List Mono -> String
numlitMismatchHint mctx loc _ = match numlitCtxKind mctx loc
  Some JoinElselessIf => elselessIfHelp
  _ => ""

numlitCtxKind : ModuleCtx -> Option Loc -> Option JoinContext
numlitCtxKind mctx (Some l) = lookupCtxKind l mctx.mcCells.numlitCtxTags.value
numlitCtxKind _mctx None = None

lookupCtxKind : Loc -> List (Loc, JoinContext) -> Option JoinContext
lookupCtxKind _ [] = None
lookupCtxKind l ((l2, k) :: rest) =
  if locEq l l2 then Some k else lookupCtxKind l rest

-- the dispatch (interface-param) monos at one occurrence: parallel-walk the
-- declared method type against the normalized occurrence mono; wherever the
-- declared type is a bare interface-param tyvar, read the corresponding sub-mono.
-- Returns one entry per interface param, in typaram order (deduplicated by name).
-- An empty result means the walk found no iface-param position (shadowed method /
-- shape mismatch) — the caller then skips, so a shadow never produces a false
-- reject.
export
dispatchMonosOf : List String -> Ty -> Mono -> List Mono
dispatchMonosOf typarams mty occ =
  let pairs = walkDispatch typarams (stripTyConstraints mty) occ
  collectByParam typarams pairs

-- the constraint axis of W3: a predicate the body records on a method-scheme
-- var must be entailed by a DECLARED method-level constraint on that var,
-- closed under `requires` (`foldMap : Monoid m => …` whose body's `++` infers
-- `Semigroup m` is entailed; `mk : a -> b` whose body's `42` infers `Num b` is
-- not — a caller instantiates b to a type with no Num impl and evaluation
-- dispatches into nothing).  Obligations on non-scheme vars (body-local
-- literals, impl-head `requires` vars, ground receivers) are skipped — the
-- existing checkImplObligations/defaulting machinery owns those.  [ownTyparams]
-- is non-empty only on the default path: an obligation on one of those
-- (receiver) vars is entailed by the interface itself + requires-closure.
export
checkSurvivorObligations : ModuleCtx ->
  String ->
  String ->
  List String ->
  Ty ->
  List (String, Mono) ->
  List UObligation ->
  Option Loc ->
  Unit
checkSurvivorObligations mctx subj ownI ownTps mty extra l0 loc = go l0
  where
    go [] = ()
    go (o :: rest) =
      -- the obligation's occurrence mono is the FULL instantiated occurrence type (`Int -> a`
      -- for a literal's `fromInt`); the constrained position is extracted by the
      -- same declared-type walk checkImplObligations uses.  Dispatch (receiver)
      -- typarams only, per the F0 stance: a non-receiver typaram is impl-determined.
      match o.oblProj
        OpProjected => ()
        OpMethodOcc otyparams omty occ _ =>
          checkSurvivorDispatchMonos
            mctx
            subj
            ownI
            ownTps
            mty
            extra
            o.pred.iface.irName
            (dispatchMonosOf (dispatchTyparams otyparams) omty occ)
            loc
        OpExactReturn request =>
          checkSurvivorDispatchMonos
            mctx
            subj
            ownI
            ownTps
            mty
            extra
            request.mrrIface.irName
            (dispatchMonosOf
              (dispatchTyparams request.mrrTyparams)
              request.mrrType
              request.mrrOccurrence)
            loc
        OpNumLit _ =>
          checkSurvivorDispatchMonos
            mctx
            subj
            ownI
            ownTps
            mty
            extra
            o.pred.iface.irName
            o.pred.args
            loc
      go rest

-- The head variables are matched as constants, the representation a declared
-- signature's variables have in every instance matcher (`sigRigidBindings`): an
-- instance that accepts the goal only by fixing a head variable does not reduce
-- it, and the goal itself is the residual.  A goal whose arguments are all type
-- variables is its own residual, as in a signature's body: no instance reduces it,
-- a blanket one included.  A reduced goal's super instances contribute their context
-- too, as in `residualPredsOf`.  The walk is bounded by the shared `requires` measure
-- and solves each goal once (`solvedOnWalk`), as in `residualPredsOf`; [headIds] and
-- [givens] are fixed for the walk `checkImplHeadGoal` starts.
export
implGoalResiduals : SiteCtx ->
  ReqWalk ->
  OrdMap Unit ->
  List PredicateSlot ->
  IfaceRef ->
  List Mono ->
  List (IfaceRef, List Mono)
implGoalResiduals sx walk0 headIds givens iface0 args0 = go walk0 iface0 args0
  where
    go walk iface args
      | anyList (givenAnswers iface args) givens = []
      | not (anyConcreteHead args) = [(iface, args)]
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
              None =>
                if implMatchesU sx.sxModule univ iface args
                  || answeredOnlyByBindingHead sx.sxModule headIds iface args
                  || not (allConcreteHeads args) then
                  [(iface, args)]
                else
                  []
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
                    (superGoalsEntered
                      sx.sxModule
                      univ
                      walk
                      sx.sxSite
                      own
                      iface
                      args)))

export
checkSurvivorDispatchMonos : ModuleCtx ->
  String ->
  String ->
  List String ->
  Ty ->
  List (String, Mono) ->
  String ->
  List Mono ->
  Option Loc ->
  Unit
checkSurvivorDispatchMonos mctx subj ownI ownTps mty extra oi l0 loc = go l0
  where
    go [] = ()
    go (dm :: rest) =
      match survivorNameOf dm extra
        Some vname =>
          if survivorObligationEntailed mctx ownI ownTps oi vname mty then
            ()
          else
            pushTypeErrorOnceAt
              mctx
              TImplTooSpecific
              loc
              (undeclaredConstraintMsg subj mty oi vname)
        None => ()
      go rest

-- entailment base per var kind: a RECEIVER typaram (default path only) is
-- entailed by the owning interface itself + requires-closure, and by the method's
-- declared `=>` constraints on it; a method-level var by its declared `=>`
-- constraints + requires-closure.
survivorObligationEntailed : ModuleCtx ->
  String ->
  List String ->
  String ->
  String ->
  Ty ->
  Bool
survivorObligationEntailed mctx ownIface ownTyparams oiface vname mty
  | contains vname ownTyparams =
    contains oiface (ifaceSelfAndSupers mctx ownIface)
      || entailedByDeclared mctx oiface vname mty
  | otherwise = entailedByDeclared mctx oiface vname mty

-- the method-scheme var name whose post-unify root [omono] resolves to, if any
survivorNameOf : Mono -> List (String, Mono) -> Option String
survivorNameOf omono extraMap = match normalize omono
  TVar cell => survivorNameOfId (tyvarId cell) extraMap
  _ => None

export
survivorNameOfId : Int -> List (String, Mono) -> Option String
survivorNameOfId _ [] = None
survivorNameOfId id ((n, m) :: rest) = match normalize m
  TVar cell => if tyvarId cell == id then Some n else survivorNameOfId id rest
  _ => survivorNameOfId id rest

-- is [oiface] within the `requires`-closure of the method-level constraints
-- declared on var [vname] in [mty]?  ifaceSelfAndSupers — NOT expandSupersPairs,
-- whose WS-1b user-iface guard deliberately skips prelude chains (a dict-SLOT
-- policy), while entailment here must see them (`Monoid m =>` entails the
-- prelude `Semigroup m`).
entailedByDeclared : ModuleCtx -> String -> String -> Ty -> Bool
entailedByDeclared mctx oiface vname mty =
  contains
    oiface
    (flatMap (ifaceSelfAndSupers mctx) (declaredIfacesOn vname mty))

-- the interfaces the method's own signature constrains [vname] with
declaredIfacesOn : String -> Ty -> List String
declaredIfacesOn vname (TyConstrained cs t) =
  map
      constraintIface
      (filterList (c => contains vname (constraintVarNames c)) cs)
    ++ declaredIfacesOn vname t
declaredIfacesOn vname (TyEffect _ _ t) = declaredIfacesOn vname t
declaredIfacesOn _ _ = []

-- AFTER body inference: for each method of the impl that dispatches the element
-- (return-position OR, on the emit path, argument-position), register the requires'
-- surviving (normalized) tyvar ids → its `$dict_<method>_<slot>` param, so the
-- inner ref's pendingSite/pendingArgStamp (also normalizing to that id) routes
-- RDict.  D3b-1: arg-position methods (`eq`/`compare`/`debug`/… on the element)
-- register whenever argDispatchOf finds a dispatch index (single elaboration mode;
-- return-position-only methods are unaffected).  (The element tyvar is shared
-- across an impl's methods, so per-method dict names only disambiguate for
-- single-method interfaces — exactly the D3b-1 targets Eq/Ord/Debug/Display/Hashable.)
export
registerImplRequires : ModuleCtx ->
  ClassEnv ->
  Int ->
  IfaceRef ->
  SigVars ->
  List (String, Mono) ->
  List String ->
  List Require ->
  List ScopedImplMethod ->
  Unit
registerImplRequires mctx ce cur iface headSig implTvMap rpNames reqs l0 = go l0
  where
    go [] = ()
    go (scoped :: rest) =
      let mname = implMethodName scoped.simMethod
      if registersElementDict mctx mname rpNames then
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
    Some (typarams, ty, _) =>
      listLen (methodLevelConstraintVarNames typarams ty)
    None => methodDictArityOf mctx (methodSlotKey iface method)

-- a method registers an element dict if it is return-position (rpNames) or — on
-- the emit path only — an arg-position dispatch method (argDispatchOf is Some).
registersElementDict : ModuleCtx -> String -> List String -> Bool
registersElementDict mctx mname rpNames =
  contains mname rpNames || isSome (argDispatchOf mctx mname)

-- One dict parameter per declared `requires` predicate, starting at [base].  Each is
-- direct evidence; the predicate's transitive supers are projections of that same
-- parameter (the dictionary carries them), registered beside it exactly as a
-- signature slot's are (`registerFunPredGivenSlots`).
registerReqSlots : ModuleCtx ->
  ScopeId ->
  SigVars ->
  List (String, Mono) ->
  Int ->
  List Require ->
  Unit
registerReqSlots mctx scope headSig implTvMap slot0 xs0 = go slot0 xs0
  where
    go _ [] = ()
    go slot ((Require { requireHead = iface, requireArgs = rargs, requireOrigin = ro }) :: rest) =
      let argMonos = map (a => fromAstTypeE mctx headSig implTvMap a) rargs
      let ids = flatMap monoTyvarIds argMonos
      let binder = Scopes.binderAt scope slot
      let reqIface = IfaceRef { irName = iface, irOrigin = ro }
      let slotPred = PredicateSlot {
        psIface = reqIface,
        psArgs = PSArgsKnown argMonos,
        psBoundIds = ids,
      }
      registerEachActive mctx.mcGraph ids binder
      registerPredGiven mctx.mcGraph reqIface argMonos binder
      -- #1154 RESIDUAL: record the WHOLE predicate beside the ids, in the SAME op that
      -- registers them, so the two can never be written apart (`setFunConstraintEntry`'s
      -- rule, one channel over).  `registerPredGiven` above cannot serve this: it is
      -- single-subject and STRUCTURED-only, so `requires Ix a Char` registers nothing there.
      pushGiven mctx.mcGraph GMIdWitnessed DirectGiven slotPred binder
      registerFunPredGivenSlots
        mctx.mcGraph
        (predicateSlotKnownSupers mctx.mcGraph slotPred)
        binder
      go (slot + 1) rest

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
-- *surviving* (normalized) tyvar id: in activeDictVars (id → dict param name, for
-- in-body RDict routing) and per-fn in `funPredicateSlotsRef` (for call-site dict
-- application).  Done per group so a callee's constraints are known before its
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
-- A slot's `psArgs` is `PSArgsUnknown` for a writer that records no vector for it:
-- `registerInferredFor` when it recovered NO vector for any slot (the inferred-args option).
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
  -- The DEDUPED length, not `listLen slots` — MEASURED, not defensive.  The expansion
  -- starts from the deduped declared slots, so a signature whose context names one
  -- interface twice on one tyvar (`twice : (Shw a, Shw a) => a -> Int`) contributes ONE
  -- slot where `slots` holds two.  Recording the unshrunk length would put `index < k` one
  -- slot past the real declared prefix and mark the first APPENDED super slot as declared —
  -- the unsafe direction, silently.
  -- It must be the SAME dedup the expansion runs, and that
  -- is `dedupSlotVecs` over the slots paired with their vectors.  A vector-free dedup
  -- (the vector-free slot dedup; see `cslotKey`) would under-count `(Ix a Char, Ix a Bool) => …` (one
  -- where the expansion yields two) and re-introduce the same off-by-one in the other
  -- direction.  The slots' vectors are the very prefix the definition-side expansion reads back out of
  -- `funPredicateSlotsRef`, so the two dedups see identical input; an unknown vector
  -- yields `[]` for its slot, the scalar count.
  mctx.mcCells.funConstraintDeclaredRef :=
    (m, CDPLen (listLen (dedupSlotVecs (map predicateSlotView slots))))
      :: mctx.mcCells.funConstraintDeclaredRef.value

-- register a member's constraints: its slots into `funPredicateSlotsRef` + activeDictVars
-- (the kept/abstract slots).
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
  registerPredicateSlotIds mctx.mcGraph scope 0 slots
  -- #1909: the PREDICATE-keyed half of the given, alongside the tyvar-id half
  -- `registerPredicateSlotIds` just wrote. Exactly `registerReqSlots`' pairing, one channel
  -- over — see `registerSlotPredGivens`.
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
-- least one of them is still abstract after body inference (a predicate ALL of whose
-- variables the body forced concrete takes no dict, as before), and it is keyed on the
-- FIRST such id — the same "first dispatch variable" rule the method-level channel has
-- used since #818 (`constraintSlotDispatchVar`).
--
-- EVERY abstract id of the predicate is registered in `activeDictVars` against THAT
-- ONE slot, not just the lead: `Ix a b => …` binds one dict param, and a body use whose
-- dispatch variable is `b` must still find it.  `activeDictVarOf`'s id-keyed lookup
-- is what answers those sites (`enclSlotIndex`'s predicate/first-id rungs are keyed on
-- the slot's lead id and legitimately miss).  This mirrors `registerReqSlots`'
-- `registerEachActive`, which has keyed many ids onto one `requires` slot all along.
export
declaredPredicateSlots : List (IfaceRef, List Mono) ->
  List (List Mono) ->
  List PredicateSlot
declaredPredicateSlots [] _ = []
declaredPredicateSlots ((iface, monos) :: rest) [] = match abstractSlotIds monos
  [] => declaredPredicateSlots rest []
  id :: more =>
    PredicateSlot {
        psIface = iface,
        psArgs = PSArgsUnknown,
        psBoundIds = id :: more,
      }
      :: declaredPredicateSlots rest []
declaredPredicateSlots ((iface, monos) :: rest) (args :: argRest) =
  match abstractSlotIds monos
    [] => declaredPredicateSlots rest argRest
    id :: more =>
      PredicateSlot {
          psIface = iface,
          psArgs = PSArgsKnown args,
          psBoundIds = id :: more,
        }
        :: declaredPredicateSlots rest argRest

registerPredicateSlotIds : GraphCtx ->
  ScopeId ->
  Int ->
  List PredicateSlot ->
  Unit
registerPredicateSlotIds gctx scope x20 xs0 = go x20 xs0
  where
    go _ [] = ()
    go kept (slot :: rest) =
      registerEachActive gctx slot.psBoundIds (Scopes.binderAt scope kept)
      go (kept + 1) rest

-- ── inferred-constraint promotion (unsignatured `=>` — the two-pass layer) ──
-- After a group is generalized, an UNSIGNATURED eligible member that uses a
-- return-position method (methodSiteFns) — or calls a constrained fn (dictAppFns)
-- — at one of its OWN quantified tyvars carries an INFERRED constraint.  Register
-- it exactly as a signatured one (`funPredicateSlotsRef` + activeDictVars, keyed by the
-- *surviving* normalized id) so its body's method routes RDict and dict_pass
-- prepends a dict param; and record it in `promotedRef` so scheduled marking sees its
-- occurrences EDictAt on the next pass.  Signatured members are skipped (their
-- constraints came from preunifySigs); prelude fns are skipped (not eligible).
-- #1549: the deltas are threaded in so an inferred constraint that arrived as a
-- `requires` RESIDUAL (`nest x = tagOf (Wrap x)`) gets its dict parameter too.
-- `inferredConstraintIds` reads `methodSiteFns`/`dictAppFns`, which store a bare mono
-- with no interface attached, so a compound receiver (`Wrap t`) cannot be reduced
-- there; `residualInferredPreds` reduces the SAME predicates the scheme-obligation
-- channel just deferred.  Without this the scheme carries `Tag a` while the body
-- abstracts no dict — `check` would reject the bad call and an ORDINARY correct
-- program's binary would still read an unpassed dict word (issue 1549's second cell).
export
registerInferredConstraints : ModuleCtx ->
  List (String, Ty) ->
  List (IfaceRef, List Mono, Option Loc) ->
  List UObligation ->
  List ScopedScheme ->
  Unit
registerInferredConstraints mctx sigs callObls addedObls xs0 = go xs0
  where
    go [] = ()
    go (scoped :: rest) =
      maybeInferConstraint
        mctx
        sigs
        callObls
        addedObls
        scoped.ssName
        scoped.ssScope
        scoped.ssScheme
      go rest

maybeInferConstraint : ModuleCtx ->
  List (String, Ty) ->
  List (IfaceRef, List Mono, Option Loc) ->
  List UObligation ->
  String ->
  ScopeId ->
  Scheme ->
  Unit
maybeInferConstraint mctx _sigs callObls addedObls m scope sch
  | not (omHasKey m mctx.mcGraph.dictEligibleSetRef.value) = ()
  | omHasKey m mctx.mcCells.sigNameSetRef.value = ()
  | otherwise =
    let boundIds = schemeIds sch
    -- Predicate vectors determine both slot existence and slot arguments. A recursive
    -- sibling can share a direct predicate without having its own occurrence trace.
    -- Residual reduction runs once, and both projections consume the same result.
    let preds =
      flatMap (oblPredOf mctx.mcGraph) addedObls ++ flatMap callPredOf callObls
    let residualPreds = residualInferredPreds mctx boundIds preds
    let vecs = directInferredPreds boundIds preds ++ residualPreds
    let ids =
      dedupI
        (inferredConstraintIds mctx m boundIds ++ map inferredPredLead vecs)
    registerInferredFor mctx m scope ids vecs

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

-- ── #1564 / Stage A "Door 4": the un-plumbed case is a LOUD reject ────────────
-- `residualPredsOf`'s `None` arm conflates TWO facts, and since the instance axis went
-- graph-global (issue 1112) they are not the same fact:
--   (a) NO impl of this interface matches these arguments anywhere — the ordinary
--       "nothing to reduce against" terminal, owned by the call/req checkers (and, for
--       the partially-ground shape, still under-reported: issue 1578).  Unchanged: [].
--   (b) an impl DOES match — `implMatchesU` says so over the very same `ImplUniverse`
--       this arm just consulted — but `findMatchingImplReqsU` could not hand back its
--       `requires`.
--       The CONCRETE leg (`concreteReqMatchByIface`) reads the graph-global
--       `bodyImplEnvRef`.  The HEADLESS fallback does not: `findMatchingImplReqsU`'s
--       headless leg is `firstReqMatch (univHeadless univ iface)`, read off
--       `residualUnivRef` — the `ImplUniverse` projected at THIS module's ordinal, i.e.
--       a topological prefix.  So candidacy can span the whole module graph while the
--       evidence registry does not, and a goal whose only matching impl is HEADLESS
--       and declared in a module that sorts LATER than the goal's own is admitted with
--       no requires, no residual, no `λd̄.` slot and no route dict.
--       This arm must reject: the prefix-read fallbacks are a live residual, and no
--       probe has yet reached them in a way that DIVERGES; that is a negative result,
--       not a clearance.
-- (b) is a MISCOMPILE, not a false reject — MEASURED on
-- `test/must_fail_fixtures/1564-import-order-decides-conditional-impl-candidacy`:
-- `check` exit 0 (`main : Unit`), `run` exit 1 `E-PANIC: putStrLn: not a String`,
-- `build` exit 0, and the built binary exit **139**, because `@mdk_impl_Wrap_tagOf` is
-- emitted arity-2 and called arity-1: the value cell lands in the dict slot and the impl
-- loads a function pointer out of it.
-- So this arm must not fall through to `[]`.  Returning "no residual" for (b) is
-- exactly issue 1549's drop and exactly issue 1562's cliff, one cause over — and the
-- precedent for the remedy is `T-REQUIRES-DEPTH` on this same function, whose own note
-- states the principle: only making the cliff LOUD removes the silent wrongness.
-- What this is not.  It does not route the evidence and it does not make
-- DICT-SEMANTICS C4/I2 true — C4 is a conjunction ("consult the same instance set AND
-- produce the same evidence"), and only the first conjunct is delivered.  The
-- CONCRETE reader reads `IE`; the headless evidence leg is prefix-read
-- (`TYPECHECK-TARGET-ARCHITECTURE.md`'s deferral row), so this arm converts a segfault
-- into a located reject and nothing more; it drains when THAT leg moves, not before.
-- Why the test is over the same `univ`, and not a broader one: it is the EXISTENCE
-- twin of the matcher that just failed (same buckets, same
-- `implHeadMatchesArgs`/`implHeadSubst` success condition, same headless fallback), so
-- True-here-with-None-there isolates precisely the two-registry disagreement.  When both
-- registries agree that nothing matches, this is silent and (a)'s behaviour is
-- byte-identical to before.
--
-- ⚖️ RUN-055 (SA-4), owner ruling, 2026-08-12: the test is `implMatchesWithReqsU`, NOT
-- `implMatchesU`.  It shipped on the bare existence twin, which never asks whether the
-- matched impl HAS a `requires` — so it also converted the case where the correct answer
-- is `[]` on BOTH arms into a hard error.  MEASURED (R5-F2, and re-derived on this
-- change's own before/after arms): #1564's fixture with ONE variable changed — `impl Tag
-- (Wrap a)` carrying no `requires` — rejected with `T-REQUIRES-UNROUTED` while the
-- control order compiled to `define i64 @mdk_nest__nest(i64 %arg0)`, arity 1, with no
-- dict parameter anywhere.  For that shape the message's own claim ("accepting it would
-- build a program that reads a dictionary that was never passed") is simply false: no
-- dictionary is passed on either order.
-- This is an acceptance widening and it RESTORES what BASE did — BASE never reached
-- this code at all.  Its could-not-pass-before fixture is leg 24 of
-- `test/diff_compiler_check_cli_modules.sh`.  The narrowing half is what must not move:
-- an impl that DOES carry `requires` still rejects (legs 24b/24c), and the disjunctive
-- form — ANY matching impl carries reqs, not the selected one — is the LOUD direction,
-- because the selector that would name the winner is the registry that just failed.
-- `implMatchesWithReqsU` is SA-1's, added at the sibling ground site
-- (`unroutedGroundReqs`) and reused verbatim here rather than re-derived: same buckets,
-- same concrete-then-headless order, same `implHeadMatchesArgs` success condition, one
-- extra `isNonEmptyL reqs` conjunct.  The two guards are now the SAME predicate, which is
-- also what keeps the shared message honest at both sites.
-- ── #1578 / #1905: case (a) REACHES A VERDICT, it no longer falls through to [] ──
-- The `| otherwise = []` this replaces was the silent half of the conflation the block
-- above names: "no impl matches" and "no residual" were one value, so the predicate
-- reached neither the binding's scheme, nor any channel's check, nor a diagnostic.  Both
-- measured shapes were exit-0 wrong answers (#1578 `h x y = conv (Wrap x) y` ran and
-- printed `int-bool` off `impl Conv Int Bool`; #1905 `useIx x = ix x 'z'` accepted
-- `useIx 'q'` on all four verbs and printed `222`).  DICT-SEMANTICS §4.2 gives exactly
-- two dispositions and this arm now picks between them rather than dropping the goal:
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
-- that side: `T-NO-IMPL` is *"no instance matches"*, which both `T-REQUIRES-DEPTH`
-- ("instances matched all the way down and the chain did not bottom out") and
-- `T-REQUIRES-UNROUTED` ("exactly one instance matches and its evidence is unreachable")
-- are defined against.  A second code for the same fact reached one channel over would
-- be a taxonomy split, not a distinction — and `pushNoImplError` also carries the
-- derivable-iface / tuple-call hints, which apply here verbatim.
-- THE OD2 arm is why `keepBoundResidualPred` had to widen in the same slice.  Handing
-- `[(iface, args)]` back here is necessary and NOT sufficient: `Ix t Char` is a MIXED
-- vector, and the ids-only `boundTyvarIds` filter one call up dropped every such
-- residual on the floor — the same drop, one shape over.  See `residualMixedPred`.
-- GUARD ORDER: the `implMatchesWithReqsU` arm stays FIRST and untouched (RUN-055 /
-- SA-4, above).  It is case (b) — an impl DOES match, its evidence cannot be routed —
-- and `residualRefutableNow` is False for it by construction (a matching impl is in one
-- of the two buckets the existence test reads), so the two arms cannot both fire.
unroutedResidual : SiteCtx ->
  IfaceRef ->
  List Mono ->
  List (IfaceRef, List Mono)
unroutedResidual sx iface args
  | implMatchesWithReqsU
    sx.sxModule
    sx.sxModule.mcCells.residualUnivRef.value
    iface
    args =
    pushTypeErrorOnceAt
      sx.sxModule
      TRequiresUnrouted
      sx.sxSite
      (requiresUnroutedMsg iface args)
    []
  | residualRefutableNow sx.sxModule iface args =
    pushNoImplError sx.sxModule iface.irName sx.sxSite args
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
-- READ OVER `bodyImplEnvRef`, THE GRAPH-global registry, not `residualUnivRef`.
-- Deliberate, and NOT a second selector: this is an existence read, the only decision it
-- makes is reject-vs-defer, and it is the twin of `ieCandidatesForIface` — same two
-- bucket reads (the goal head's own bucket plus the headless one), same
-- `ieRowIfaceMatches` comparator, minus the head-vector match candidacy must not apply.
-- `residualUnivRef` is the universe projected at THIS module's ordinal, i.e. a
-- topological PREFIX (Door 4's block above derives this at length); keying a REJECT on a
-- prefix would reject a program whose only matching impl is declared in a
-- later-sorting module — a false reject decided by module order, which is the exact
-- failure shape #1564 is.  Reading the graph-global registry fails toward DEFERRAL,
-- and a deferred goal still gets its verdict at the use site.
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
requiresCycleMsg mctx parentIface parentArgs iface args =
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
-- inherit this predicate without a methodSiteFns/dictAppFns entry of its own.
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

inferredPredLead : (IfaceRef, Int, List Mono) -> Int
inferredPredLead (_, id, _) = id

-- the member's own quantified tyvar ids that a body method site / propagated
-- constrained-call sits at. This is the legacy trace/fallback supply; complete
-- predicates add their own leads before slot construction.
export
inferredConstraintIds : ModuleCtx -> String -> List Int -> List Int
inferredConstraintIds mctx m boundIds =
  dedupI
    (flatMap
        (boundTvarId boundIds)
        (sitesFor m mctx.mcCells.methodSiteFns.value)
      ++ flatMap
        (monosTvarIds boundIds)
        (sitesFor m mctx.mcCells.dictAppFns.value))

-- [vecs] carries every complete deferred predicate this binding recovered. Predicate
-- identity is the existing `cslotVecKey` (interface/lead plus the full argument vector),
-- so two predicates may share a lead and still open distinct slots. Trace-only ids with
-- no recovered predicate keep the historical scalar/PSArgsUnknown fallback.
registerInferredFor : ModuleCtx ->
  String ->
  ScopeId ->
  List Int ->
  List (IfaceRef, Int, List Mono) ->
  Unit
registerInferredFor mctx m scope ids vecs =
  let slots = inferredPredicateSlots mctx m ids vecs
  if isEmptyL slots then
    ()
  else
    setFunConstraintEntry mctx m slots
    registerActiveDictVars mctx.mcGraph scope 0 slots
    -- #1909, the inferred twin of `registerMember`: complete predicate slots also
    -- register their structured givens. PSArgsUnknown fallbacks register nothing.
    registerSlotPredGivens mctx.mcGraph scope 0 slots
    mctx.mcCells.promotedRef := m :: mctx.mcCells.promotedRef.value

inferredPredicateSlots : ModuleCtx ->
  String ->
  List Int ->
  List (IfaceRef, Int, List Mono) ->
  List PredicateSlot
inferredPredicateSlots mctx m ids vecs =
  let pairs = dedupSlotVecs (flatMap inferredPredicatePair vecs)
  let slots = map (predicateSlotFromExpanded omEmpty) pairs
  let buckets = inferredSlotBuckets (reverse slots) omEmpty
  let covered = inferredSlotCoveredIds slots omEmpty
  inferredPredicateSlotsGo mctx m ids buckets covered []

-- An empty interface has no known vector. Its compatibility representation is the
-- trace-only PSArgsUnknown fallback.
inferredPredicatePair : (IfaceRef, Int, List Mono) -> List (CSlot, List Mono)
inferredPredicatePair (iface, id, args)
  | iface.irName == "" = []
  | otherwise = [(CSlot { csIface = iface, csId = id }, args)]

-- Build by cons over a reversed slot list so every lead bucket retains predicate order.
inferredSlotBuckets : List PredicateSlot ->
  OrdMap (List PredicateSlot) ->
  OrdMap (List PredicateSlot)
inferredSlotBuckets [] acc = acc
inferredSlotBuckets (slot :: rest) acc = match slot.psBoundIds
  [] => inferredSlotBuckets rest acc
  lead :: _ =>
    let key = intToString lead
    let bucket = optionOr [] (omLookup key acc)
    inferredSlotBuckets rest (omInsert key (slot :: bucket) acc)

inferredSlotCoveredIds : List PredicateSlot -> OrdMap Unit -> OrdMap Unit
inferredSlotCoveredIds [] acc = acc
inferredSlotCoveredIds (slot :: rest) acc =
  inferredSlotCoveredIds
    rest
    (omFromNames (map intToString slot.psBoundIds) acc)

-- [acc] is reversed. Each bucket is reversed onto it once, so total work is linear
-- in produced slots rather than repeatedly filtering the remaining id list.
inferredPredicateSlotsGo : ModuleCtx ->
  String ->
  List Int ->
  OrdMap (List PredicateSlot) ->
  OrdMap Unit ->
  List PredicateSlot ->
  List PredicateSlot
inferredPredicateSlotsGo mctx m xs0 buckets covered acc0 = go xs0 acc0
  where
    go [] acc = reverse acc
    go (id :: rest) acc = match omLookup (intToString id) buckets
      Some bucket => go rest (prependPredicateSlots bucket acc)
      None =>
        if omHasKey (intToString id) covered then
          go rest acc
        else
          let slot = PredicateSlot {
            psIface = ifaceForInferredId mctx m id,
            psArgs = PSArgsUnknown,
            psBoundIds = [id],
          }
          go rest (slot :: acc)

prependPredicateSlots : List PredicateSlot ->
  List PredicateSlot ->
  List PredicateSlot
prependPredicateSlots [] acc = acc
prependPredicateSlots (slot :: rest) acc =
  prependPredicateSlots rest (slot :: acc)

-- N5 (inherited, slice 1): entry ABSENCE means "no argument vector was recorded for this
-- callee at all", and every reader turns it into `(slot, [])` — the historical scalar
-- per-tyvar goal, byte for byte.  A row of all-empty vectors reads identically at every
-- reader, same-module and cross-module alike, so writing one would only ADD a
-- vector row (`funPredicateSlotsRef`, `crossModuleFunPredicateSlotsQualRef`) that says nothing.
-- Recover nothing ⇒ write nothing, exactly as before this slice.
-- #23: the iface name for an inferred constraint var.  `ifaceForConstraintId` only
-- recovers it from a pendingImplObligation whose `occ` is a BARE `TVar id`; a
-- constraint induced by a `fromInt`/method site records a COMPOUND occ (the whole
-- method type), so it returns "" — leaving the call site's dict route unkeyed
-- (`routeUndeterminedTop ""` → RNone → a NULL Num dict word → build SIGTRAP, while
-- `medaka run` is correct).  Two FALLBACKS recover the name when ifaceForConstraintId
-- returns "" (so existing non-"" routes stay byte-identical):
--   (1) `schemeObligationsRef` pairs each scheme var with its iface via
--       `dispatchMonosOf` (robust to compound occs); covers a fn whose own body has
--       the literal/method site (`app2 f = f 2 3`).
--   (2) a constraint FORWARDED from a constrained callee (`useApp g = app2 g`) never
--       lands in pendingImplObligations/schemeObligations — its iface lives in the
--       pending dict-app entry the callee's inferDictAtFound recorded (slot-parallel
--       monos/ifaces).  Scan it for the var at a slot whose iface is now known.
-- Both run AFTER the callee's own constraints are registered (topological SCC order),
-- so the forwarded callee's ifaces are populated.
-- Returns an `IfaceRef`, since a `funPredicateSlotsRef` slot stores one.
-- Every source carries the interface's declaration: `implObls` and
-- `schemeObligationsRef` hold the occurrence's, and a forwarded constraint takes the
-- callee slot's `pdaIfaces` entry.  Two same-spelled interfaces therefore stay two
-- slots here (#3679), which a name-only recovery would merge.  The scan is over the
-- CURRENT module's goals only: an earlier module's application of the same scheme var
-- id would be a stale read under the graph-wide counter.  `ifaceRefNone` is the "no
-- interface here" sentinel, which is a different fact from "identity unrecoverable".
export
ifaceForInferredId : ModuleCtx -> String -> Int -> IfaceRef
ifaceForInferredId mctx m id =
  let direct = ifaceForConstraintId mctx id
  if direct.irName /= "" then
    direct
  else match lookupSchemeIface m id mctx.mcCells.schemeObligationsRef.value
    Some ir => ir
    None =>
      ifaceFromDictApps
        id
        (dictAppsSince mctx.mcGraph (currentModuleMarks mctx.mcGraph ()).mGoals)

-- #837: keyed by member NAME only (the id here is a SCHEME-VAR id, not a binding
-- id) — match the name component of the (name, binding-id) key, first match wins.
lookupSchemeIface : String ->
  Int ->
  List ((String, Int), List VecObl) ->
  Option IfaceRef
lookupSchemeIface m id xs0 = go xs0
  where
    go [] = None
    go (((m2, _), obs) :: rest)
      | m == m2 = match lookupIfaceById id obs
        Some iface => Some iface
        None => go rest
      | otherwise = go rest

-- the iface of the first recorded predicate whose ARGUMENT VECTOR mentions [id].
-- (#607: an obligation's ids became a vector; at arity 1 this is the old `id == oid`.)
-- This per-id recovery is inherently 1-ary — it answers "which interface constrains
-- this var", which for a multi-param predicate has no single right answer; it feeds
-- the dict-slot/route tables, whose per-tyvar shattering is punch-list item 3.
lookupIfaceById : Int -> List VecObl -> Option IfaceRef
lookupIfaceById _ [] = None
lookupIfaceById id (o :: rest)
  | containsI id o.voIds = Some o.voIface
  | otherwise = lookupIfaceById id rest

-- Scan pendingDictApps for [id] at a slot (bare-TVar mono) whose iface is non-empty,
-- returning that slot's interface with its declaration; `ifaceRefNone` when none does.
ifaceFromDictApps : Int -> List PendingDictApp -> IfaceRef
ifaceFromDictApps _ [] = ifaceRefNone
ifaceFromDictApps id (app :: rest) =
  match ifaceAtMonoId id app.pdaMonos app.pdaIfaces
    Some ir => ir
    None => ifaceFromDictApps id rest

ifaceAtMonoId : Int -> List Mono -> List IfaceRef -> Option IfaceRef
ifaceAtMonoId _ [] _ = None
ifaceAtMonoId _ _ [] = None
ifaceAtMonoId id (m :: ms) (i :: is) = match normalize m
  TVar cell =>
    if tyvarId cell == id && i.irName /= "" then
      Some i
    else
      ifaceAtMonoId id ms is
  _ => ifaceAtMonoId id ms is

-- recover the interface name of an INFERRED constraint var (unsignatured fn like
-- `f x = x + 1`): the var was recorded in a pendingImplObligation by the method
-- occurrence that induced the constraint (`+` → a `Num <thisvar>` entry).  Slot-
-- aligned with registerInferredFor's id list.  "" if unresolvable — recordCallObligations
-- still pairs it positionally, and checkOneCallObligation with an empty iface finds no
-- matching impl head ⇒ it only fires for a CONCRETE-head mono whose iface genuinely had
-- no impl, which for an inferred Num constraint is exactly the hole we close.  A still-
-- polymorphic head defers regardless of iface, so a blank iface never over-rejects.
ifaceForConstraintId : ModuleCtx -> Int -> IfaceRef
ifaceForConstraintId mctx id =
  ifaceForConstraintIdGo id mctx.mcCells.implObls.items.value

ifaceForConstraintIdGo : Int -> List UObligation -> IfaceRef
ifaceForConstraintIdGo _ [] = ifaceRefNone
ifaceForConstraintIdGo id (o :: rest) = match o.oblProj
  OpMethodOcc _ _ occ _ => match normalize occ
    TVar cell =>
      if tyvarId cell == id then
        o.pred.iface
      else
        ifaceForConstraintIdGo id rest
    _ => ifaceForConstraintIdGo id rest
  OpExactReturn request => match normalize request.mrrOccurrence
    TVar cell =>
      if tyvarId cell == id then
        request.mrrIface
      else
        ifaceForConstraintIdGo id rest
    _ => ifaceForConstraintIdGo id rest
  OpProjected => ifaceForConstraintIdGo id rest
  OpNumLit occ => match normalize occ
    TVar cell =>
      if tyvarId cell == id then
        o.pred.iface
      else
        ifaceForConstraintIdGo id rest
    _ => ifaceForConstraintIdGo id rest
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "HeadScope" true) (mem "HeadUse" true) (mem "SigVars" false) (mem "Provenance" true) (mem "PredicateSlotArgs" true) (mem "OblProjection" true) (mem "NumericPredicateTraceStage" true) (mem "NumBoundaryDisposition" true) (mem "MethodReturnTraceStage" true) (mem "GoalReach" true) (mem "GivenProvenance" true) (mem "GivenMatch" true) (mem "CDeclaredPrefix" true) (mem "BuiltinClass" true) (mem "ArmedGuard" true) (mem "CSlot" true) (mem "JoinContext" true) (mem "LocalAbs" true) (mem "NumGuard" true) (mem "Predicate" true) (mem "PredicateSlot" true) (mem "ReqStep" true) (mem "SiteCtx" true) (mem "SuperGoalEntry" true) (mem "UObligation" true) (mem "ClassEnv" false) (mem "FunSlotTable" false) (mem "funSlotRowsNamed" false) (mem "funSlotTableAfterModule" false) (mem "ModulePassRows" true) (mem "predicateSlotIndexDeduped" false) (mem "predicateSlotIndexFront" false) (mem "predicateSlotIndexInsert" false) (mem "predicateSlotIndexKept" false) (mem "predicateSlotIndexMap" false) (mem "predicateSlotIndexOf" false) (mem "predicateSlotIndexOwn" false) (mem "predicateSlotIndexOwnRows" false) (mem "predicateSlotRowWithoutArgs" false) (mem "PredicateSlotSeed" true) (mem "predicateSlotSeed" false) (mem "predicateSlotsWithoutArgs" false) (mem "ConstraintReg" false) (mem "DeclaringBinder" false) (mem "DynCtx" false) (mem "dynFor" false) (mem "GoalWindow" false) (mem "GraphCtx" false) (mem "ImplRow" false) (mem "ImplUniverse" false) (mem "MethodReturnRequest" false) (mem "MethodReturnResolution" false) (mem "ModuleCtx" false) (mem "NumBoundary" false) (mem "PendingDictApp" false) (mem "ReqWalk" false) (mem "ScopedImplMethod" false) (mem "ScopedScheme" false) (mem "siteFor" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "allConcreteHeads" false) (mem "anyConcreteHead" false) (mem "anyListM" false) (mem "boundTvarId" false) (mem "boundTyvarIds" false) (mem "cohApply" false) (mem "concreteHeadVarIds" false) (mem "containsI" false) (mem "declaredOblArgId" false) (mem "dedupI" false) (mem "findTvarInMono" false) (mem "headTyconMono" false) (mem "isBareTyvarMono" false) (mem "locEq" false) (mem "matchTyMono" false) (mem "monoArgUnboundIds" false) (mem "monoClosed" false) (mem "monosTvarIds" false) (mem "monoTyvarIds" false) (mem "monoUnboundIds" false) (mem "monoVarCells" false) (mem "monoVectorClosed" false) (mem "schemeIds" false) (mem "sigCellsOf" false) (mem "sigRigidBindings" false) (mem "spineHeadMono" false) (mem "stripTyConstraints" false) (mem "substMono" false) (mem "tconBuiltin" false) (mem "tyvarId" false) (mem "abstractSlotIds" false) (mem "declaredOblArgOk" false) (mem "oblArgKey" false) (mem "unrigidSig" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "ambiguousImplMsg" false) (mem "elselessIfHelp" false) (mem "ordinalWord" false) (mem "qualifiedIfaceLabel" false) (mem "requiresUnroutedMsg" false) (mem "sigVarGoalMsg" false) (mem "undeclaredConstraintMsg" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "callUOblsWindow" false) (mem "renderEvidenceBinder" false) (mem "wWindow" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "builtinIfaceRef" false) (mem "ceMethodTyAt" false) (mem "dispatchTyparams" false) (mem "ieHeadCandidateExists" false) (mem "ieRowOfIface" false) (mem "ieRowTys" false) (mem "methodLevelConstraintVarNames" false) (mem "methodSlotKey" false) (mem "oblIfaceKey" false) (mem "sameIfaceDecl" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "boundaryOwnsOpen" false) (mem "erredDuring" false) (mem "pushAmbiguityAt" false) (mem "pushBoundaryAmbiguity" false) (mem "pushNoImplError" false) (mem "pushTypeErrorHelpFixAt" false) (mem "pushTypeErrorOnceAt" false) (mem "pushTypeErrorOncePerSite" false))))
(DUse false (UseGroup ("types" "tc_scope") ((mem "argDispatchOf" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "lowerOwnedRoot" false) (mem "monoUnboundVarLevels" false) (mem "recordOblAt" false) (mem "unifyIn" false))))
(DUse false (UseGroup ("types" "tc_decls_types") ((mem "fromAstTypeE" false))))
(DUse false (UseGroup ("types" "tc_decls") ((mem "constraintIface" false) (mem "constraintVarNames" false) (mem "methodDictArityOf" false))))
(DUse false (UseGroup ("types" "tc_solve_givens") ((mem "activeDictVarOf" false) (mem "givenAnswers" false) (mem "givenVectorAt" false) (mem "goalGivenAt" false) (mem "predicateSlotKnownSupers" false) (mem "pushGiven" false) (mem "registerActiveDictVars" false) (mem "registerEachActive" false) (mem "registerFunPredGivenSlots" false) (mem "registerPredGiven" false) (mem "registerSlotPredGivens" false))))
(DUse false (UseGroup ("types" "tc_solve_entail") ((mem "goalCandidates" false) (mem "goalHeadCon" false) (mem "goalReach" false) (mem "goalRows" false) (mem "ieSelectRowByIface" false) (mem "noteNumericPredicateTrace" false) (mem "requiresNonShrinkingFuel" false) (mem "reqWalkEnter" false) (mem "reqWalkSeed" false) (mem "reqWalkStart" false) (mem "rowCountsFor" false) (mem "rowHeadMatches" false) (mem "findMatchingImplReqsU" false) (mem "headScopeAt" false) (mem "reportGivenQualifiers" false) (mem "reportHeadQualifiers" false) (mem "reportHeadRowsDiffer" false) (mem "settleGoalQualifiers" false) (mem "implMatchesU" false) (mem "implMatchesWithReqsU" false) (mem "univConcreteBucket" false) (mem "univHeadless" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "answeredOnlyByBindingHead" false) (mem "builtinClassPresent" false) (mem "collectByParam" false) (mem "currentModuleMarks" false) (mem "determinationCandidates" false) (mem "dictAppsSince" false) (mem "enclosingVarIds" false) (mem "goalAnsweredBy" false) (mem "goalDefersOpenWorld" false) (mem "goalsOnVar" false) (mem "goalWindowOf" false) (mem "ifaceRefBare" false) (mem "ifaceRefNone" false) (mem "improvementPool" false) (mem "methodReturnAmbiguousWithoutGiven" false) (mem "methodReturnArgs" false) (mem "methodReturnResolutionValid" false) (mem "methodReturnWanted" false) (mem "noteMethodReturnTrace" false) (mem "noteWalkGoalDischarged" false) (mem "occurrenceDispatchMonos" false) (mem "outerRigidIds" false) (mem "predicateSlotKnownArgs" false) (mem "pushLocalDictApp" false) (mem "reqToObligation" false) (mem "residualSelectionStable" false) (mem "rigidHeadInstanceContext" false) (mem "sitesFor" false) (mem "solvedOnWalk" false) (mem "solveExactReturnOnce" false) (mem "superGoalClosure" false) (mem "uOblArgs" false) (mem "walkDispatch" false) (mem "walkGoalDischarged" false))))
(DUse false (UseGroup ("types" "solver_contract") ((mem "SolverOutcome" true) (mem "SolverFailure" true) (mem "ClassPredicate" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true) (mem "Require" true) (mem "Super" true) (mem "Ty" true) (mem "implMethodName" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "SolverEvidence" true) (mem "PrerequisiteEvidence" true) (mem "ScopeId" true))))
(DUse false (UseGroup ("types" "repr") ((mem "Tyvar" true) (mem "IfaceRef" true) (mem "Mono" true) (mem "Scheme" true) (mem "VecObl" true) (mem "normalize" false) (mem "ppMonosShared" false) (mem "ppPredArgsShared" false) (mem "ppTyAtom" false))))
(DUse false (UseGroup ("map") ((mem "Map" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omDelete" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omMapValues" false) (mem "omSize" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "contains" false) (mem "dedupBy" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "lenKey" false) (mem "listLen" false))))
(DUse false (UseGroup ("list") ((mem "indexed" false) (mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("types" "registry") ((mem "regKeyOfTab" false) (mem "regKeyRender" false))))
(DUse false (UseGroup ("types" "superclass") ((mem "superClosure" false))))
(DUse false (UseAlias ("types" "scopes") "Scopes"))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "predicateSlotView" (TyFun (TyCon "PredicateSlot") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "predicateSlotView" ((PVar "s")) (EMatch (EFieldAccess (EVar "s") "psBoundIds") (arm (PList) () (ETuple (ERecordCreate "CSlot" ((fa "csIface" (EFieldAccess (EVar "s") "psIface")) (fa "csId" (ELit (LInt 0))))) (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EVar "s") "psArgs")))) (arm (PCons (PVar "id") PWild) () (ETuple (ERecordCreate "CSlot" ((fa "csIface" (EFieldAccess (EVar "s") "psIface")) (fa "csId" (EVar "id")))) (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EVar "s") "psArgs"))))))
(DTypeSig true "predicateSlotTableWithoutArgs" (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))))
(DFunDef false "predicateSlotTableWithoutArgs" ((PVar "entries")) (EApp (EApp (EVar "map") (EVar "predicateSlotRowWithoutArgs")) (EVar "entries")))
(DTypeSig false "oblAsTuple" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "oblAsTuple" ((PVar "gctx") (PVar "o")) (ETuple (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o")) (EFieldAccess (EVar "o") "loc")))
(DTypeSig true "callOblsWindow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "callOblsWindow" ((PVar "mctx") (PVar "mark")) (EApp (EApp (EVar "map") (EApp (EVar "oblAsTuple") (EFieldAccess (EVar "mctx") "mcGraph"))) (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EVar "mark"))))
(DTypeSig false "numericPredicateTraceOn" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Unit") (TyCon "Bool"))))
(DFunDef false "numericPredicateTraceOn" ((PVar "gctx") PWild) (EMatch (EFieldAccess (EVar "gctx") "trace") (arm (PCon "Some" (PVar "sink")) () (EFieldAccess (EVar "sink") "tsNumericPredicateEnabled")) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "reqWalkReported" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ReqStep") (TyApp (TyCon "Option") (TyCon "ReqWalk"))))))
(DFunDef false "reqWalkReported" ((PVar "_mctx") PWild (PCon "ReqOn" (PVar "walk"))) (EApp (EVar "Some") (EVar "walk")))
(DFunDef false "reqWalkReported" ((PVar "mctx") (PVar "loc") (PCon "ReqCycle" (PVar "parentIface") (PVar "parentArgs") (PVar "iface") (PVar "args"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TRequiresCycle")) (EVar "loc")) (EApp (EApp (EApp (EApp (EApp (EVar "requiresCycleMsg") (EVar "mctx")) (EVar "parentIface")) (EVar "parentArgs")) (EVar "iface")) (EVar "args")))) (DoExpr (EVar "None"))))
(DFunDef false "reqWalkReported" ((PVar "mctx") (PVar "loc") (PCon "ReqDeep" (PVar "iface") (PVar "args"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TRequiresDepth")) (EVar "loc")) (EApp (EApp (EVar "requiresDepthMsg") (EVar "iface")) (EVar "args")))) (DoExpr (EVar "None"))))
(DTypeSig true "registerLocalAbs" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Scheme") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit"))))))))
(DFunDef false "registerLocalAbs" ((PVar "mctx") (PVar "name") (PVar "lscope") (PVar "sch") (PVar "oblN0") (PVar "callN0")) (EBlock (DoLet false false (PVar "boundIds") (EApp (EVar "schemeIds") (EVar "sch"))) (DoLet false false (PVar "slots") (EIf (EApp (EVar "isEmptyL") (EVar "boundIds")) (EListLit) (EApp (EApp (EApp (EApp (EApp (EVar "localAbsSlots") (EVar "mctx")) (EVar "name")) (EVar "boundIds")) (EVar "oblN0")) (EVar "callN0")))) (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "localAbs")) (DoLet false false (PVar "recOccs") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "st") "lasRecOccs") "value")))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "st") "lasRecOccs")) (EApp (EApp (EVar "omDelete") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "st") "lasRecOccs") "value")))) (DoExpr (EMatch (EVar "slots") (arm (PList) () (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "st") "lasBinders")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "None")) (EFieldAccess (EFieldAccess (EVar "st") "lasBinders") "value")))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "registerSlotPredGivens") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "lscope")) (ELit (LInt 0))) (EVar "slots"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerActiveDictVars") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "lscope")) (ELit (LInt 0))) (EVar "slots"))) (DoLet false false (PVar "la") (ERecordCreate "LocalAbs" ((fa "laScope" (EVar "lscope")) (fa "laSlots" (EVar "slots")) (fa "laParams" (EApp (EApp (EApp (EApp (EVar "localAbsParams") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "lscope")) (ELit (LInt 0))) (EVar "slots")))))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "st") "lasBinders")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EVar "Some") (EVar "la"))) (EFieldAccess (EFieldAccess (EVar "st") "lasBinders") "value")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "occ")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushLocalDictApp") (EVar "mctx")) (EVar "name")) (EApp (EVar "fst") (EVar "occ"))) (EVar "la")) (EListLit)) (EApp (EVar "snd") (EVar "occ"))))) (EVar "recOccs")))))))))
(DTypeSig false "localAbsSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))))))
(DFunDef false "localAbsSlots" ((PVar "mctx") (PVar "name") (PVar "boundIds") (PVar "oblN0") (PVar "callN0")) (EBlock (DoLet false false (PVar "addedObls") (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "oblN0"))) (DoLet false false (PVar "callObls") (EApp (EApp (EVar "callOblsWindow") (EVar "mctx")) (EVar "callN0"))) (DoLet false false (PVar "preds") (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EVar "oblPredOf") (EFieldAccess (EVar "mctx") "mcGraph"))) (EVar "addedObls")) (EApp (EApp (EVar "flatMap") (EVar "callPredOf")) (EVar "callObls")))) (DoLet false false (PVar "vecs") (EBinOp "++" (EApp (EApp (EVar "directInferredPreds") (EVar "boundIds")) (EVar "preds")) (EApp (EApp (EApp (EVar "residualInferredPreds") (EVar "mctx")) (EVar "boundIds")) (EVar "preds")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "inferredPredicateSlots") (EVar "mctx")) (EVar "name")) (EApp (EVar "dedupI") (EApp (EApp (EVar "map") (EVar "inferredPredLead")) (EVar "vecs")))) (EVar "vecs")))))
(DTypeSig false "localAbsParams" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "localAbsParams" ((PVar "_gctx") PWild PWild (PList)) (EListLit))
(DFunDef false "localAbsParams" ((PVar "gctx") (PVar "lscope") (PVar "i") (PCons PWild (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "renderEvidenceBinder") (EVar "gctx")) (EApp (EApp (EVar "Scopes.binderAt") (EVar "lscope")) (EVar "i"))) (EApp (EApp (EApp (EApp (EVar "localAbsParams") (EVar "gctx")) (EVar "lscope")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig true "dedupPredicateSlotsTable" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "dedupPredicateSlotsTable" ((PVar "mctx") PWild) (EBlock (DoLet false false (PVar "idx") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsIdxRef") "value")) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsRef")) (EApp (EApp (EApp (EVar "dedupRows") (EApp (EVar "predicateSlotIndexFront") (EVar "idx"))) (EApp (EVar "predicateSlotIndexKept") (EVar "idx"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsRef") "value")))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsIdxRef")) (EApp (EApp (EVar "predicateSlotIndexMap") (EVar "dedupPredicateSlots")) (EVar "idx"))))))
(DTypeSig false "dedupRows" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))))))
(DFunDef false "dedupRows" (PWild PWild (PList)) (EListLit))
(DFunDef false "dedupRows" ((PVar "front") (PVar "kept") (PCons (PVar "e") (PVar "rest"))) (EIf (EBinOp ">" (EVar "front") (ELit (LInt 0))) (EBinOp "::" (EApp (EVar "dedupPredicateSlotEntry") (EVar "e")) (EApp (EApp (EApp (EVar "dedupRows") (EBinOp "-" (EVar "front") (ELit (LInt 1)))) (EVar "kept")) (EVar "rest"))) (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "kept")) (ELit (LInt 0))) (EBinOp "::" (EVar "e") (EVar "rest")) (EIf (EVar "otherwise") (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "r"))) (EVar "kept")) (EApp (EVar "dedupPredicateSlotEntry") (EVar "r")) (EVar "r")))) (EBinOp "::" (EVar "e") (EVar "rest"))) (EApp (EVar "__fallthrough__") (ELit LUnit))))))
(DTypeSig true "setFunPredicateSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyCon "Unit"))))
(DFunDef false "setFunPredicateSlots" ((PVar "mctx") (PVar "table")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsRef")) (EVar "table"))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsIdxRef")) (EApp (EVar "predicateSlotIndexOf") (EVar "table"))))))
(DTypeSig true "setModulePredicateSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "FunSlotTable") (TyCon "Unit"))))))
(DFunDef false "setModulePredicateSlots" ((PVar "mctx") (PVar "own") (PVar "masked") (PVar "base")) (EBlock (DoLet false false (PVar "seed") (EApp (EApp (EApp (EVar "predicateSlotSeed") (EVar "own")) (EVar "masked")) (EVar "base"))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsRef")) (EFieldAccess (EVar "seed") "pssRows"))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsIdxRef")) (EFieldAccess (EVar "seed") "pssIndex")))))
(DTypeSig true "funSlotTableAfterPass" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "FunSlotTable") (TyCon "FunSlotTable")))))
(DFunDef false "funSlotTableAfterPass" ((PVar "mctx") (PVar "declared") (PVar "base")) (EBlock (DoLet false false (PVar "idx") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsIdxRef") "value")) (DoLet false false (PVar "own") (EApp (EVar "predicateSlotIndexOwnRows") (EVar "idx"))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "stripFront") (EVar "own")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsRef") "value"))) (DoLet false false (PVar "restored") (EApp (EApp (EVar "funSlotRowsNamed") (EVar "declared")) (EVar "base"))) (DoExpr (EApp (EApp (EVar "funSlotTableAfterModule") (ERecordCreate "ModulePassRows" ((fa "mprRows" (EIf (EApp (EVar "isEmptyL") (EVar "restored")) (EVar "rows") (EBinOp "++" (EVar "rows") (EVar "restored")))) (fa "mprFresh" (EVar "own")) (fa "mprWritten" (EApp (EApp (EVar "omMapValues") (EVar "predicateSlotsWithoutArgs")) (EApp (EVar "predicateSlotIndexDeduped") (EVar "idx")))) (fa "mprOwnNames" (EApp (EVar "predicateSlotIndexOwn") (EVar "idx"))) (fa "mprKept" (EVar "declared"))))) (EVar "base")))))
(DTypeSig false "stripFront" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))))
(DFunDef false "stripFront" (PWild (PList)) (EListLit))
(DFunDef false "stripFront" ((PVar "n") (PCons (PVar "e") (PVar "rest"))) (EIf (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "::" (EApp (EVar "predicateSlotRowWithoutArgs") (EVar "e")) (EApp (EApp (EVar "stripFront") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest"))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "e") (EVar "rest")) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "dedupPredicateSlotEntry" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))
(DFunDef false "dedupPredicateSlotEntry" ((PVar "entry")) (EMatch (EApp (EVar "snd") (EVar "entry")) (arm (PList) () (EVar "entry")) (arm (PList PWild) () (EVar "entry")) (arm (PVar "slots") () (ETuple (EApp (EVar "fst") (EVar "entry")) (EApp (EVar "dedupPredicateSlots") (EVar "slots"))))))
(DTypeSig false "dedupPredicateSlots" (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyCon "PredicateSlot"))))
(DFunDef false "dedupPredicateSlots" ((PVar "slots")) (EApp (EApp (EVar "dedupBy") (ELam ((PVar "s")) (EApp (EVar "cslotVecKey") (EApp (EVar "predicateSlotView") (EVar "s"))))) (EVar "slots")))
(DTypeSig false "predicateSlotFromExpanded" (TyFun (TyApp (TyCon "OrdMap") (TyCon "PredicateSlot")) (TyFun (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "PredicateSlot"))))
(DFunDef false "predicateSlotFromExpanded" ((PVar "idx") (PVar "pair")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "cslotVecKey") (EVar "pair"))) (EVar "idx")) (arm (PCon "Some" (PVar "s")) () (EVar "s")) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "slot") (PVar "args")) (EVar "pair")) (DoExpr (ERecordCreate "PredicateSlot" ((fa "psIface" (EFieldAccess (EVar "slot") "csIface")) (fa "psArgs" (EApp (EVar "PSArgsKnown") (EVar "args"))) (fa "psBoundIds" (EApp (EVar "dedupI") (EBinOp "::" (EFieldAccess (EVar "slot") "csId") (EApp (EApp (EVar "flatMap") (EVar "monoTyvarIds")) (EVar "args"))))))))))))
(DTypeSig true "dedupSlotVecs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono")))) (TyApp (TyCon "List") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "dedupSlotVecs" ((PVar "xs")) (EApp (EApp (EVar "dedupBy") (EVar "cslotVecKey")) (EVar "xs")))
(DTypeSig false "cslotKey" (TyFun (TyCon "CSlot") (TyCon "String")))
(DFunDef false "cslotKey" ((PVar "s")) (EBinOp "++" (EApp (EVar "lenKey") (EApp (EVar "regKeyRender") (EApp (EVar "regKeyOfTab") (EApp (EVar "oblIfaceKey") (EFieldAccess (EVar "s") "csIface"))))) (EApp (EVar "intToString") (EFieldAccess (EVar "s") "csId"))))
(DTypeSig false "cslotVecKey" (TyFun (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "String")))
(DFunDef false "cslotVecKey" ((PTuple (PVar "s") (PVar "vec"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "cslotKey") (EVar "s")))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EVar "map") (EVar "oblArgKey")) (EVar "vec"))))) (ELit (LString ""))))
(DTypeSig true "ifaceSelfAndSupers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ifaceSelfAndSupers" ((PVar "mctx") (PVar "iface")) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EFieldAccess (EFieldAccess (EVar "n") "superIface") "irName"))) (EApp (EApp (EApp (EApp (EVar "superClosure") (ELam ((PVar "ir")) (EApp (EApp (EVar "ifaceSupersOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "superDeclsRef") "value")) (EFieldAccess (EVar "ir") "irName")))) (ELam (PWild PWild PWild) (EApp (EVar "Some") (ELit LUnit)))) (ELam ((PVar "ir") PWild) (EFieldAccess (EVar "ir") "irName"))) (EListLit (ETuple (EApp (EVar "ifaceRefBare") (EVar "iface")) (ELit LUnit))))))
(DTypeSig true "numConstrainedIds" (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "numConstrainedIds" ((PVar "obls")) (EApp (EApp (EVar "flatMap") (EVar "numObligIds")) (EVar "obls")))
(DTypeSig true "numObligIds" (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyCon "Int"))))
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
(DFunDef false "goalSatisfiable" ((PVar "mctx") (PVar "rigidIds") (PVar "o") (PVar "args")) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")))) (EApp (EApp (EApp (EApp (EVar "goalGivenAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope"))))
(DTypeSig true "finalizeNumBoundary" (TyFun (TyCon "DynCtx") (TyFun (TyCon "NumBoundary") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "finalizeNumBoundary" ((PVar "dyn") (PVar "boundary")) (EBlock (DoLet false false (PVar "guard") (EApp (EApp (EVar "armNumGuard") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EFieldAccess (EVar "boundary") "nbGuard"))) (DoLet false false (PVar "defaultOwnerPolicy") (EMatch (EFieldAccess (EVar "boundary") "nbDisposition") (arm (PCon "NumBoundaryOwnedMember" (PVar "owner")) () (EApp (EVar "Some") (EVar "owner"))) (arm (PCon "NumBoundaryOwnedGroup" (PVar "owner")) () (EApp (EVar "Some") (EVar "owner"))) (arm (PCon "NumBoundaryOwnedScc" PWild) () (EVar "None")) (arm (PCon "NumBoundaryOwnedMethodBody" (PVar "owner")) () (EApp (EVar "Some") (EVar "owner"))))) (DoLet false false (PVar "ambiguityOwner") (EMatch (EFieldAccess (EVar "boundary") "nbDisposition") (arm (PCon "NumBoundaryOwnedMember" (PVar "owner")) () (EApp (EVar "Some") (EVar "owner"))) (arm (PCon "NumBoundaryOwnedGroup" (PVar "owner")) () (EApp (EVar "Some") (EVar "owner"))) (arm (PCon "NumBoundaryOwnedScc" (PVar "owner")) () (EApp (EVar "Some") (EVar "owner"))) (arm (PCon "NumBoundaryOwnedMethodBody" (PVar "owner")) () (EApp (EVar "Some") (EVar "owner"))))) (DoExpr (EMatch (EFieldAccess (EVar "boundary") "nbDisposition") (arm (PCon "NumBoundaryOwnedMember" (PVar "owner")) () (EMatch (EFieldAccess (EVar "boundary") "nbMembers") (arm (PList (PVar "member")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "defaultAmbiguousNumWith") (EVar "dyn")) (EVar "defaultOwnerPolicy")) (EVar "guard")) (EFieldAccess (EVar "boundary") "nbSurvivingIds")) (EFieldAccess (EVar "boundary") "nbDefaultObls")) (EVar "member"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "handOffAbsentNumVars") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "owner")) (EVar "member")) (EFieldAccess (EVar "boundary") "nbDefaultObls"))))) (arm PWild () (EApp (EVar "panic") (ELit (LString "NumBoundaryOwnedMember must carry exactly one member")))))) (arm (PCon "NumBoundaryOwnedGroup" PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "defaultAbsentNumWith") (EVar "dyn")) (EVar "defaultOwnerPolicy")) (EVar "guard")) (EFieldAccess (EVar "boundary") "nbSurvivingIds")) (EFieldAccess (EVar "boundary") "nbDefaultObls")) (EFieldAccess (EVar "boundary") "nbMembers"))) (arm (PCon "NumBoundaryOwnedScc" PWild) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "defaultGroupNumWith") (EVar "dyn")) (EVar "defaultOwnerPolicy")) (EVar "guard")) (EFieldAccess (EVar "boundary") "nbSurvivingIds")) (EFieldAccess (EVar "boundary") "nbDefaultObls")) (EFieldAccess (EVar "boundary") "nbMembers"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "defaultEachMemberWith") (EVar "dyn")) (EVar "defaultOwnerPolicy")) (EVar "guard")) (EFieldAccess (EVar "boundary") "nbSurvivingIds")) (EFieldAccess (EVar "boundary") "nbDefaultObls")) (EFieldAccess (EVar "boundary") "nbMembers"))))) (arm (PCon "NumBoundaryOwnedMethodBody" PWild) () (EMatch (EFieldAccess (EVar "boundary") "nbMembers") (arm (PList PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "defaultBodyLocalNumWith") (EVar "dyn")) (EVar "defaultOwnerPolicy")) (EVar "guard")) (EFieldAccess (EVar "boundary") "nbSurvivingIds")) (EFieldAccess (EVar "boundary") "nbDefaultObls"))) (arm PWild () (EApp (EVar "panic") (ELit (LString "NumBoundaryOwnedMethodBody must carry exactly one member")))))))) (DoExpr (EMatch (EVar "ambiguityOwner") (arm (PCon "Some" (PVar "owner")) () (EApp (EApp (EApp (EApp (EApp (EVar "registerAmbiguousConstraintsOwnedBy") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "owner")) (EFieldAccess (EFieldAccess (EVar "boundary") "nbGuard") "ngOuterBelow")) (EFieldAccess (EVar "boundary") "nbAmbiguityObls")) (EFieldAccess (EVar "boundary") "nbMembers"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EUnOp "!" (EFieldAccess (EVar "guard") "agWithheld")))))
(DTypeSig false "handOffAbsentNumVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit"))))))
(DFunDef false "handOffAbsentNumVars" ((PVar "mctx") (PVar "owner") (PVar "member") (PVar "obls")) (EBlock (DoLet false false (PVar "inT") (EApp (EVar "monoUnboundIds") (EVar "member"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "id")) (EIf (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "inT")) (ELit LUnit) (EMatch (EApp (EApp (EVar "liveNumVarGo") (EVar "id")) (EVar "obls")) (arm (PCon "Some" (PVar "m")) () (EApp (EApp (EApp (EVar "lowerOwnedRoot") (EVar "mctx")) (EVar "owner")) (EVar "m"))) (arm (PCon "None") () (ELit LUnit)))))) (EApp (EVar "dedupI") (EApp (EVar "numConstrainedIds") (EVar "obls")))))))
(DTypeSig false "defaultAmbiguousNumWith" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "ArmedGuard") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyCon "Mono") (TyCon "Unit"))))))))
(DFunDef false "defaultAmbiguousNumWith" ((PVar "dyn") (PVar "ownerPolicy") (PVar "guard") (PVar "protectedIds") (PVar "obls") (PVar "t")) (EBlock (DoLet false false (PVar "argIds") (EApp (EVar "monoArgUnboundIds") (EVar "t"))) (DoLet false false (PVar "inT") (EApp (EVar "monoUnboundIds") (EVar "t"))) (DoLet false false (PVar "candidates") (EApp (EApp (EVar "unprotectedNumCandidates") (EVar "protectedIds")) (EVar "obls"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "groundNumVarsWith") (EVar "dyn")) (EVar "ownerPolicy")) (EVar "guard")) (EVar "obls")) (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EBinOp "&&" (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "inT")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "argIds")))))) (EVar "candidates"))))))
(DTypeSig false "defaultGroupNumWith" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "ArmedGuard") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))))))
(DFunDef false "defaultGroupNumWith" ((PVar "dyn") (PVar "ownerPolicy") (PVar "guard") (PVar "protectedIds") (PVar "obls") (PVar "monos")) (EBlock (DoLet false false (PVar "argIds") (EApp (EApp (EVar "flatMap") (EVar "monoArgUnboundIds")) (EVar "monos"))) (DoLet false false (PVar "candidates") (EApp (EApp (EVar "unprotectedNumCandidates") (EVar "protectedIds")) (EVar "obls"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "groundNumVarsWith") (EVar "dyn")) (EVar "ownerPolicy")) (EVar "guard")) (EVar "obls")) (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "argIds"))))) (EVar "candidates"))))))
(DTypeSig false "defaultAbsentNumWith" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "ArmedGuard") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))))))
(DFunDef false "defaultAbsentNumWith" ((PVar "dyn") (PVar "ownerPolicy") (PVar "guard") (PVar "protectedIds") (PVar "obls") (PVar "monos")) (EBlock (DoLet false false (PVar "inTypes") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "monos"))) (DoLet false false (PVar "candidates") (EApp (EApp (EVar "unprotectedNumCandidates") (EVar "protectedIds")) (EVar "obls"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "groundNumVarsWith") (EVar "dyn")) (EVar "ownerPolicy")) (EVar "guard")) (EVar "obls")) (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "inTypes"))))) (EVar "candidates"))))))
(DTypeSig false "unprotectedNumCandidates" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "unprotectedNumCandidates" ((PVar "protectedIds") (PVar "obls")) (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "id"))) (EVar "protectedIds"))))) (EApp (EVar "dedupI") (EApp (EVar "numConstrainedIds") (EVar "obls")))))
(DTypeSig true "tiedSurvivors" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "NumGuard") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "tiedSurvivors" ((PVar "gctx") (PVar "members") (PVar "guard") (PVar "base")) (EBlock (DoLet false false (PVar "enclosing") (EApp (EApp (EVar "enclosingVarIds") (EFieldAccess (EVar "guard") "ngOuterBelow")) (EApp (EApp (EVar "flatMap") (EApp (EVar "uOblArgs") (EVar "gctx"))) (EFieldAccess (EVar "guard") "ngGoals")))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "intToString")) (EApp (EApp (EApp (EApp (EVar "connectedTiedIds") (EVar "gctx")) (EVar "enclosing")) (EVar "members")) (EFieldAccess (EVar "guard") "ngGoals")))) (EVar "base")))))
(DTypeSig true "memberTiedSurvivors" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyCon "Int") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "memberTiedSurvivors" ((PVar "mctx") (PVar "member") (PVar "addedObls") (PVar "callN0")) (EApp (EApp (EApp (EApp (EVar "tiedSurvivors") (EFieldAccess (EVar "mctx") "mcGraph")) (EListLit (EVar "member"))) (EApp (EApp (EApp (EVar "localNumGuard") (EVar "mctx")) (EVar "addedObls")) (EVar "callN0"))) (EVar "omEmpty")))
(DTypeSig true "localNumGuard" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyCon "Int") (TyCon "NumGuard")))))
(DFunDef false "localNumGuard" ((PVar "mctx") (PVar "addedObls") (PVar "callN0")) (ERecordCreate "NumGuard" ((fa "ngGoals" (EBinOp "++" (EVar "addedObls") (EApp (EApp (EVar "callUOblsWindow") (EVar "mctx")) (EVar "callN0")))) (fa "ngRigidIds" (EVar "omEmpty")) (fa "ngOuterBelow" (EApp (EVar "Some") (EBinOp "+" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1))))))))
(DTypeSig false "connectedTiedIds" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "connectedTiedIds" ((PVar "gctx") (PVar "enclosing") (PVar "members") (PVar "obls")) (EMatch (EBinOp "++" (EVar "enclosing") (EApp (EApp (EVar "flatMap") (EVar "monoArgUnboundIds")) (EVar "members"))) (arm (PList) () (EListLit)) (arm (PVar "seedList") () (EBlock (DoLet false false (PVar "seeds") (EApp (EApp (EVar "idSetOf") (EVar "seedList")) (EVar "Tip"))) (DoLet false false (PVar "reached") (EApp (EApp (EApp (EVar "connectedIds") (EVar "gctx")) (EVar "seeds")) (EVar "obls"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EBinOp "&&" (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "reached")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "seeds")))))) (EApp (EVar "dedupI") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "members")))))))))
(DTypeSig false "connectedIds" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))
(DFunDef false "connectedIds" ((PVar "gctx") (PVar "seeds") (PVar "obls")) (EApp (EApp (EVar "connectClosure") (EVar "seeds")) (EApp (EApp (EVar "filterList") (ELam ((PVar "ids")) (EBinOp ">" (EApp (EVar "listLen") (EVar "ids")) (ELit (LInt 1))))) (EApp (EApp (EVar "map") (ELam ((PVar "o")) (EApp (EVar "dedupI") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o")))))) (EVar "obls")))))
(DTypeSig false "connectClosure" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "connectClosure" ((PVar "reached") (PVar "vectors")) (EMatch (EApp (EApp (EApp (EApp (EVar "absorbMeeting") (EVar "reached")) (EVar "vectors")) (EListLit)) (EVar "False")) (arm (PTuple (PVar "grown") (PVar "rest") (PCon "True")) () (EApp (EApp (EVar "connectClosure") (EVar "grown")) (EVar "rest"))) (arm (PTuple (PVar "grown") PWild (PCon "False")) () (EVar "grown"))))
(DTypeSig false "absorbMeeting" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Bool") (TyTuple (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "Bool")))))))
(DFunDef false "absorbMeeting" ((PVar "reached") (PList) (PVar "rest") (PVar "grew")) (ETuple (EVar "reached") (EVar "rest") (EVar "grew")))
(DFunDef false "absorbMeeting" ((PVar "reached") (PCons (PVar "v") (PVar "vs")) (PVar "rest") (PVar "grew")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "reached")))) (EVar "v")) (EApp (EApp (EApp (EApp (EVar "absorbMeeting") (EApp (EApp (EVar "idSetOf") (EVar "v")) (EVar "reached"))) (EVar "vs")) (EVar "rest")) (EVar "True")) (EApp (EApp (EApp (EApp (EVar "absorbMeeting") (EVar "reached")) (EVar "vs")) (EBinOp "::" (EVar "v") (EVar "rest"))) (EVar "grew"))))
(DTypeSig false "idSetOf" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "idSetOf" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "idSetOf" ((PCons (PVar "i") (PVar "more")) (PVar "acc")) (EApp (EApp (EVar "idSetOf") (EVar "more")) (EApp (EApp (EApp (EVar "IdMap.set") (EVar "i")) (ELit LUnit)) (EVar "acc"))))
(DTypeSig false "defaultBodyLocalNumWith" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "ArmedGuard") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))))
(DFunDef false "defaultBodyLocalNumWith" ((PVar "dyn") (PVar "ownerPolicy") (PVar "guard") (PVar "protectedIds") (PVar "obls")) (EBlock (DoLet false false (PVar "candidates") (EApp (EApp (EVar "unprotectedNumCandidates") (EVar "protectedIds")) (EVar "obls"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "groundNumVarsWith") (EVar "dyn")) (EVar "ownerPolicy")) (EVar "guard")) (EVar "obls")) (EVar "candidates")))))
(DTypeSig false "defaultEachMemberWith" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "ArmedGuard") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))))))
(DFunDef false "defaultEachMemberWith" ((PVar "dyn") (PVar "ownerPolicy") (PVar "guard") (PVar "protectedIds") (PVar "obls") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "m") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "defaultAmbiguousNumWith") (EVar "dyn")) (EVar "ownerPolicy")) (EVar "guard")) (EVar "protectedIds")) (EVar "obls")) (EVar "m"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "registerAmbiguousConstraintsOwnedBy" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))))
(DFunDef false "registerAmbiguousConstraintsOwnedBy" ((PVar "mctx") (PVar "owner") (PVar "outerBelow") (PVar "obls") (PVar "monos")) (EBlock (DoLet false false (PVar "dispatchMonos") (EApp (EApp (EVar "flatMap") (EVar "oblDispatchMonos")) (EVar "obls"))) (DoLet false false (PVar "anchoredIds") (EApp (EApp (EVar "flatMap") (EVar "concreteHeadVarIds")) (EVar "dispatchMonos"))) (DoLet false false (PVar "enclosingIds") (EApp (EApp (EVar "enclosingVarIds") (EVar "outerBelow")) (EVar "dispatchMonos"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "registerAmbiguousGo") (EVar "mctx")) (EVar "obls")) (EVar "owner")) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "monos")) (EVar "enclosingIds"))) (EVar "anchoredIds")))))
(DTypeSig false "oblDispatchMonos" (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyCon "Mono"))))
(DFunDef false "oblDispatchMonos" ((PVar "o")) (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpProjected") () (EListLit)) (arm (PCon "OpMethodOcc" (PVar "typarams") (PVar "mty") (PVar "occ") PWild) () (EApp (EApp (EApp (EApp (EVar "oblDispatchMonosGo") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName")) (EVar "typarams")) (EVar "mty")) (EVar "occ"))) (arm (PCon "OpExactReturn" (PVar "request")) () (EApp (EApp (EApp (EApp (EVar "oblDispatchMonosGo") (EFieldAccess (EFieldAccess (EVar "request") "mrrIface") "irName")) (EFieldAccess (EVar "request") "mrrTyparams")) (EFieldAccess (EVar "request") "mrrType")) (EFieldAccess (EVar "request") "mrrOccurrence"))) (arm (PCon "OpNumLit" PWild) () (EListLit))))
(DTypeSig false "oblDispatchMonosGo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "oblDispatchMonosGo" ((PVar "iface") (PVar "typarams") (PVar "mty") (PVar "occ")) (EIf (EBinOp "==" (EVar "iface") (ELit (LString "Num"))) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "dispatchMonosOf") (EApp (EVar "dispatchTyparams") (EVar "typarams"))) (EVar "mty")) (EVar "occ")) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "registerAmbiguousGo" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "registerAmbiguousGo" ((PVar "mctx") (PVar "xs0") (PVar "groupLevel") (PVar "memberIds") (PVar "anchoredIds")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "o") (PVar "rest"))) (EBlock (DoExpr (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpMethodOcc" (PVar "typarams") (PVar "mty") (PVar "occ") PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerOneAmbiguous") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "typarams")) (EVar "mty")) (EVar "occ")) (EFieldAccess (EVar "o") "loc")) (EFieldAccess (EVar "o") "uoScope")) (EVar "groupLevel")) (EVar "memberIds")) (EVar "anchoredIds"))) (arm (PCon "OpExactReturn" (PVar "request")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerOneAmbiguous") (EVar "mctx")) (EFieldAccess (EVar "request") "mrrIface")) (EFieldAccess (EVar "request") "mrrTyparams")) (EFieldAccess (EVar "request") "mrrType")) (EFieldAccess (EVar "request") "mrrOccurrence")) (EFieldAccess (EVar "request") "mrrLoc")) (EFieldAccess (EVar "request") "mrrScope")) (EVar "groupLevel")) (EVar "memberIds")) (EVar "anchoredIds"))) (arm (PCon "OpProjected") () (ELit LUnit)) (arm (PCon "OpNumLit" PWild) () (ELit LUnit)))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "registerOneAmbiguous" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit"))))))))))))
(DFunDef false "registerOneAmbiguous" ((PVar "mctx") (PVar "iface") (PVar "typarams") (PVar "mty") (PVar "occ") (PVar "loc") (PVar "scope") (PVar "groupLevel") (PVar "memberIds") (PVar "anchoredIds")) (EIf (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "Num"))) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerDispatchMonos") (EVar "mctx")) (EVar "iface")) (EApp (EApp (EApp (EVar "dispatchMonosOf") (EApp (EVar "dispatchTyparams") (EVar "typarams"))) (EVar "mty")) (EVar "occ"))) (EVar "loc")) (EVar "scope")) (EVar "groupLevel")) (EVar "memberIds")) (EVar "anchoredIds")) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "registerDispatchMonos" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit"))))))))))
(DFunDef false "registerDispatchMonos" ((PVar "mctx") (PVar "iface") (PVar "xs0") (PVar "loc") (PVar "scope") (PVar "lvl") (PVar "members") (PVar "anchors")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "dm") (PVar "rest"))) (EBlock (DoLet false false (PVar "ambig") (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EBinOp "&&" (EBinOp "&&" (EBinOp "<=" (EApp (EVar "snd") (EVar "p")) (EVar "lvl")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EApp (EVar "fst") (EVar "p"))) (EVar "members")))) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EApp (EVar "fst") (EVar "p"))) (EVar "anchors")))))) (EApp (EVar "monoUnboundVarLevels") (EVar "dm")))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "ambig")) (ELit LUnit) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordOblAt") (EVar "mctx")) (ERecordCreate "Predicate" ((fa "iface" (EVar "iface")) (fa "args" (EListLit (EVar "dm")))))) (ELit (LInt 0))) (EVar "PCallSlot")) (EVar "loc")) (EVar "scope")))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "numDefaultOwnerAllows" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "numDefaultOwnerAllows" ((PCon "None") PWild) (EVar "True"))
(DFunDef false "numDefaultOwnerAllows" ((PCon "Some" (PVar "level")) (PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TVar" (PVar "r")) () (EMatch (EFieldAccess (EVar "r") "value") (arm (PCon "Unbound" PWild (PVar "owner")) () (EBinOp "==" (EVar "owner") (EVar "level"))) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "groundNumVarsWith" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "ArmedGuard") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "groundNumVarsWith" ((PVar "dyn") (PVar "ownerPolicy") (PVar "guard") (PVar "obls") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "id") (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "id"))) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph") "graphRun") "localAbs") "lasQuantified") "value")) (EApp (EVar "go") (EVar "rest")) (EApp (EVar "__fallthrough__") (ELit LUnit)))) (clause ((PCons (PVar "id") (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "liveNumVarGo") (EVar "id")) (EVar "obls")) (arm (PCon "Some" (PVar "m")) () (EIf (EApp (EApp (EVar "numDefaultOwnerAllows") (EVar "ownerPolicy")) (EVar "m")) (EApp (EApp (EApp (EApp (EVar "groundOrWithhold") (EVar "dyn")) (EVar "guard")) (EVar "id")) (EVar "m")) (ELit LUnit))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "groundOrWithhold" (TyFun (TyCon "DynCtx") (TyFun (TyCon "ArmedGuard") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "groundOrWithhold" ((PVar "dyn") (PVar "guard") (PVar "id") (PVar "m")) (EIf (EApp (EApp (EApp (EVar "defaultKeepsGoalsSatisfiable") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "guard")) (EVar "id")) (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "m")) (EApp (EVar "tconBuiltin") (ELit (LString "Int")))) (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "guard") "agWithheld")) (EBinOp "::" (EVar "m") (EUnOp "!" (EFieldAccess (EVar "guard") "agWithheld"))))))
(DTypeSig true "liveNumVarGo" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "Option") (TyCon "Mono")))))
(DFunDef false "liveNumVarGo" (PWild (PList)) (EVar "None"))
(DFunDef false "liveNumVarGo" ((PVar "id") (PCons (PVar "o") (PVar "rest"))) (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpMethodOcc" PWild PWild (PVar "occ") PWild) () (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName") (ELit (LString "Num"))) (EMatch (EApp (EApp (EVar "findTvarInMono") (EVar "occ")) (EVar "id")) (arm (PCon "Some" (PVar "m")) () (EApp (EVar "Some") (EVar "m"))) (arm (PCon "None") () (EApp (EApp (EVar "liveNumVarGo") (EVar "id")) (EVar "rest")))) (EApp (EApp (EVar "liveNumVarGo") (EVar "id")) (EVar "rest")))) (arm (PCon "OpExactReturn" (PVar "request")) () (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName") (ELit (LString "Num"))) (EMatch (EApp (EApp (EVar "findTvarInMono") (EFieldAccess (EVar "request") "mrrOccurrence")) (EVar "id")) (arm (PCon "Some" (PVar "m")) () (EApp (EVar "Some") (EVar "m"))) (arm (PCon "None") () (EApp (EApp (EVar "liveNumVarGo") (EVar "id")) (EVar "rest")))) (EApp (EApp (EVar "liveNumVarGo") (EVar "id")) (EVar "rest")))) (arm (PCon "OpProjected") () (EApp (EApp (EVar "liveNumVarGo") (EVar "id")) (EVar "rest"))) (arm (PCon "OpNumLit" (PVar "occ")) () (EMatch (EApp (EApp (EVar "findTvarInMono") (EVar "occ")) (EVar "id")) (arm (PCon "Some" (PVar "m")) () (EApp (EVar "Some") (EVar "m"))) (arm (PCon "None") () (EApp (EApp (EVar "liveNumVarGo") (EVar "id")) (EVar "rest")))))))
(DTypeSig false "ifaceSupersOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Super")))))))
(DFunDef false "ifaceSupersOf" ((PList) PWild) (EVar "None"))
(DFunDef false "ifaceSupersOf" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "target")) (EMatch (EApp (EApp (EVar "ifaceSupersOf") (EListLit (EVar "d"))) (EVar "target")) (arm (PCon "Some" (PVar "r")) () (EApp (EVar "Some") (EVar "r"))) (arm (PCon "None") () (EApp (EApp (EVar "ifaceSupersOf") (EVar "rest")) (EVar "target")))))
(DFunDef false "ifaceSupersOf" ((PCons (PRec "DInterface" ((rf "pub" PWild) (rf "def" PWild) (rf "name" None) (rf "typarams" None) (rf "supers" None) (rf "methods" PWild)) false) (PVar "rest")) (PVar "target")) (EIf (EBinOp "==" (EVar "name") (EVar "target")) (EApp (EVar "Some") (ETuple (EVar "typarams") (EVar "supers"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "ifaceSupersOf") (EVar "rest")) (EVar "target")) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DFunDef false "ifaceSupersOf" ((PCons PWild (PVar "rest")) (PVar "target")) (EApp (EApp (EVar "ifaceSupersOf") (EVar "rest")) (EVar "target")))
(DTypeSig false "bucketRecvMatch" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Require")))) (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "bucketRecvMatch" ((PList) PWild) (EVar "False"))
(DFunDef false "bucketRecvMatch" ((PCons (PTuple (PVar "tys") PWild) (PVar "rest")) (PVar "dm")) (EMatch (EVar "tys") (arm (PCons (PVar "recv") PWild) () (EMatch (EApp (EApp (EVar "matchTyMono") (EVar "recv")) (EVar "dm")) (arm (PCon "Some" PWild) () (EVar "True")) (arm (PCon "None") () (EApp (EApp (EVar "bucketRecvMatch") (EVar "rest")) (EVar "dm"))))) (arm (PList) () (EApp (EApp (EVar "bucketRecvMatch") (EVar "rest")) (EVar "dm")))))
(DTypeSig true "checkCallObligationsU" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "ImplUniverse") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit"))))))
(DFunDef false "checkCallObligationsU" ((PVar "mctx") (PVar "deferNonGround") (PVar "univ") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "o") (PVar "rest"))) (EBlock (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (DoLet false false (PVar "occs") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))) (DoLet false false (PVar "loc") (EFieldAccess (EVar "o") "loc")) (DoExpr (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpExactReturn" (PVar "request")) () (EBlock (DoExpr (EIf (EApp (EApp (EVar "methodReturnAmbiguousWithoutGiven") (EVar "mctx")) (EVar "request")) (EApp (EApp (EApp (EApp (EVar "pushAmbiguityAt") (EVar "mctx")) (EVar "False")) (EVar "loc")) (EApp (EVar "ambiguousImplMsg") (EFieldAccess (EFieldAccess (EVar "request") "mrrIface") "irName"))) (EMatch (EApp (EApp (EVar "methodReturnWanted") (EVar "mctx")) (EVar "request")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EVar "consumeExactReturnOutcome") (EVar "mctx")) (EVar "univ")) (EVar "request")) (EApp (EApp (EVar "solveExactReturnOnce") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "request")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkOneCallObligation") (EVar "mctx")) (EVar "deferNonGround")) (EVar "univ")) (EVar "iface")) (EVar "occs")) (EVar "loc")) (EFieldAccess (EVar "o") "uoScope")))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "noteMethodReturnTrace") (EVar "mctx")) (EVar "MRTChecked")) (EVar "request")) (EVar "None")) (EListLit))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkOneCallObligation") (EVar "mctx")) (EVar "deferNonGround")) (EVar "univ")) (EVar "iface")) (EVar "occs")) (EVar "loc")) (EFieldAccess (EVar "o") "uoScope"))))) (DoExpr (EApp (EApp (EApp (EVar "noteNumericObligationChecked") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")) (EVar "occs"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "consumeExactReturnOutcome" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "MethodReturnRequest") (TyFun (TyCon "MethodReturnResolution") (TyCon "Unit"))))))
(DFunDef false "consumeExactReturnOutcome" ((PVar "mctx") (PVar "univ") (PVar "request") (PVar "resolution")) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "methodReturnResolutionValid") (EVar "mctx")) (EVar "request")) (EVar "resolution"))) (EApp (EVar "panic") (ELit (LString "ordinary return solver outcome failed validation"))) (EMatch (EFieldAccess (EVar "resolution") "mrrOutcome") (arm (PCon "Solved" (PCon "GivenEvidence" PWild)) () (EApp (EApp (EApp (EApp (EVar "reportGivenAnswerQualifiers") (EApp (EVar "siteFor") (EVar "mctx"))) (EFieldAccess (EVar "request") "mrrLoc")) (EFieldAccess (EVar "request") "mrrScope")) (EFieldAccess (EFieldAccess (EVar "resolution") "mrrWanted") "predicate"))) (arm (PCon "Solved" (PCon "InstanceEvidence" PWild PWild (PVar "prerequisites") PWild)) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "reportSelectedHeadRows") (EApp (EVar "siteFor") (EVar "mctx"))) (EFieldAccess (EVar "request") "mrrLoc")) (EFieldAccess (EFieldAccess (EVar "resolution") "mrrWanted") "predicate")) (EFieldAccess (EVar "resolution") "mrrSelectedRow"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkReqObligations") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "univ")) (EApp (EApp (EVar "reqWalkSeed") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "resolution") "mrrWanted") "predicate") "predicateInterface")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "resolution") "mrrWanted") "predicate") "predicateArguments"))) (EFieldAccess (EVar "request") "mrrLoc")) (EFieldAccess (EVar "request") "mrrScope")) (EApp (EApp (EVar "map") (EVar "prerequisiteObligation")) (EVar "prerequisites")))))) (arm (PCon "Solved" (PCon "SuperclassEvidence" PWild PWild)) () (ELit LUnit)) (arm (PCon "Deferred" PWild PWild) () (ELit LUnit)) (arm (PCon "Insoluble" (PVar "wanted") (PCon "MissingInstance")) () (EApp (EApp (EApp (EApp (EVar "pushNoImplError") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "wanted") "predicate") "predicateInterface") "irName")) (EFieldAccess (EVar "request") "mrrLoc")) (EFieldAccess (EFieldAccess (EVar "wanted") "predicate") "predicateArguments"))) (arm (PCon "Insoluble" PWild (PCon "AmbiguousInstances" PWild)) () (EApp (EVar "panic") (ELit (LString "ordinary return solver produced an unrendered ambiguity")))) (arm (PCon "Insoluble" PWild (PCon "ResolutionCycle" PWild)) () (EApp (EVar "panic") (ELit (LString "ordinary return solver produced an unrendered cycle")))))))
(DTypeSig false "reportSelectedHeadRows" (TyFun (TyCon "SiteCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ClassPredicate") (TyFun (TyApp (TyCon "Option") (TyCon "ImplRow")) (TyCon "Unit"))))))
(DFunDef false "reportSelectedHeadRows" ((PVar "_sx") PWild PWild (PCon "None")) (ELit LUnit))
(DFunDef false "reportSelectedHeadRows" ((PVar "sx") (PVar "loc") (PVar "wanted") (PCon "Some" (PVar "row"))) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "normalize")) (EFieldAccess (EVar "wanted") "predicateArguments"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "headScopeAt") (EFieldAccess (EVar "sx") "sxModule")) (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "args")) (arm (PCon "HeadRowsDiffer") () (EApp (EApp (EApp (EApp (EVar "reportHeadRowsDiffer") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (EFieldAccess (EVar "wanted") "predicateInterface")) (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "args"))) (arm (PCon "HeadHolds" (PVar "subst")) () (EApp (EApp (EApp (EApp (EApp (EVar "reportHeadQualifiers") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (EFieldAccess (EVar "wanted") "predicateInterface")) (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "subst")) (EVar "args"))) (arm (PCon "HeadShapeDiffers") () (ELit LUnit))))))
(DTypeSig false "reportGivenAnswerQualifiers" (TyFun (TyCon "SiteCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyFun (TyCon "ClassPredicate") (TyCon "Unit"))))))
(DFunDef false "reportGivenAnswerQualifiers" ((PVar "sx") (PVar "loc") (PVar "scope") (PVar "wanted")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "normalize")) (EFieldAccess (EVar "wanted") "predicateArguments"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "givenVectorAt") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EFieldAccess (EVar "wanted") "predicateInterface")) (EVar "args")) (EVar "scope")) (arm (PCon "Some" (PVar "given")) () (EApp (EApp (EApp (EApp (EVar "reportGivenQualifiers") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (EFieldAccess (EVar "wanted") "predicateInterface")) (EVar "given")) (EVar "args"))) (arm (PCon "None") () (ELit LUnit))))))
(DTypeSig true "settleScopeQualifiers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "settleScopeQualifiers" ((PVar "mctx") (PVar "implMark") (PVar "oblMark")) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "settleObligationQualifiers") (EVar "mctx"))) (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "implMark")))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "settleObligationQualifiers") (EVar "mctx"))) (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EVar "oblMark"))))))
(DTypeSig false "settleObligationQualifiers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "UObligation") (TyCon "Unit"))))
(DFunDef false "settleObligationQualifiers" ((PVar "mctx") (PVar "o")) (EApp (EApp (EApp (EApp (EVar "settleGoalQualifiers") (ERecordUpdate (EApp (EVar "siteFor") (EVar "mctx")) ((fa "sxSite" (EFieldAccess (EVar "o") "loc"))))) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))))
(DTypeSig false "prerequisiteObligation" (TyFun (TyCon "PrerequisiteEvidence") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "prerequisiteObligation" ((PVar "prerequisite")) (ETuple (EFieldAccess (EVar "prerequisite") "prerequisiteInterface") (EFieldAccess (EVar "prerequisite") "prerequisiteArguments")))
(DTypeSig false "noteNumericObligationChecked" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))
(DFunDef false "noteNumericObligationChecked" ((PVar "gctx") (PVar "o") (PVar "occs")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "numericPredicateTraceOn") (EVar "gctx")) (ELit LUnit))) (ELit LUnit) (EMatch (ETuple (EFieldAccess (EVar "o") "prov") (EFieldAccess (EVar "o") "oblProj")) (arm (PTuple PWild (PCon "OpNumLit" PWild)) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteNumericPredicateTrace") (EVar "gctx")) (EVar "NPTChecked")) (ERecordCreate "ClassPredicate" ((fa "predicateInterface" (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (fa "predicateArguments" (EFieldAccess (EFieldAccess (EVar "o") "pred") "args"))))) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EVar "o") "loc")) (EVar "None")) (EVar "None")) (EListLit))) (arm (PTuple (PCon "POperator") PWild) () (EBlock (DoLet false false (PVar "predicate") (ERecordCreate "ClassPredicate" ((fa "predicateInterface" (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (fa "predicateArguments" (EVar "occs"))))) (DoExpr (EIf (EApp (EApp (EVar "sameIfaceDecl") (EFieldAccess (EVar "predicate") "predicateInterface")) (EApp (EApp (EVar "builtinIfaceRef") (EVar "gctx")) (EVar "BNum"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteNumericPredicateTrace") (EVar "gctx")) (EVar "NPTChecked")) (EVar "predicate")) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EVar "o") "loc")) (EVar "None")) (EVar "None")) (EListLit)) (ELit LUnit))))) (arm PWild () (ELit LUnit)))))
(DTypeSig false "checkOneCallObligation" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))))
(DFunDef false "checkOneCallObligation" ((PVar "mctx") (PVar "deferNonGround") (PVar "univ") (PVar "iface") (PVar "occs") (PVar "loc") (PVar "scope")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "normalize")) (EVar "occs"))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "args")) (ELit LUnit) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "Num"))) (EApp (EApp (EVar "anyListM") (EVar "numUnimplementableHead")) (EVar "args"))) (EApp (EApp (EApp (EApp (EVar "pushNoImplError") (EVar "mctx")) (EFieldAccess (EVar "iface") "irName")) (EVar "loc")) (EVar "args")) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "Num"))) (EApp (EVar "not") (EApp (EApp (EVar "builtinClassPresent") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "BNum")))) (ELit LUnit) (EIf (EApp (EVar "not") (EApp (EVar "allConcreteHeads") (EVar "args"))) (EIf (EVar "deferNonGround") (ELit LUnit) (EApp (EApp (EApp (EApp (EApp (EVar "checkUndeterminedObligations") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope"))) (EMatch (EApp (EApp (EApp (EApp (EVar "oblCallVerdict") (EVar "mctx")) (EVar "univ")) (EVar "iface")) (EVar "args")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PCon "True")) () (EMatch (EApp (EApp (EApp (EApp (EVar "givenVectorAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args")) (EVar "scope")) (arm (PCon "Some" (PVar "given")) () (EApp (EApp (EApp (EApp (EVar "reportGivenQualifiers") (ERecordUpdate (EApp (EVar "siteFor") (EVar "mctx")) ((fa "sxSite" (EVar "loc"))))) (EVar "iface")) (EVar "given")) (EVar "args"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkNestedReqs") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "univ")) (EApp (EVar "reqWalkStart") (ELit LUnit))) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope"))))) (arm (PCon "Some" (PCon "False")) () (EApp (EApp (EApp (EApp (EApp (EVar "checkOneCallObligationNoImpl") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope")))))))))))
(DTypeSig false "checkOneCallObligationNoImpl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))
(DFunDef false "checkOneCallObligationNoImpl" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EIf (EApp (EApp (EApp (EApp (EVar "goalDefersOpenWorld") (EVar "mctx")) (EVar "scope")) (EVar "iface")) (EVar "args")) (ELit LUnit) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "i")) (EApp (EApp (EVar "elem") (EVar "i")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "poisonedVars") "value")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (ELit LUnit) (EApp (EApp (EApp (EApp (EVar "reportNumOrNoImpl") (EVar "mctx")) (EFieldAccess (EVar "iface") "irName")) (EVar "args")) (EVar "loc")))))
(DTypeSig false "oblCallVerdict" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Bool")))))))
(DFunDef false "oblCallVerdict" ((PVar "_mctx") (PVar "univ") (PVar "iface") (PList (PVar "a0"))) (EBlock (DoLet false false (PVar "cb") (EApp (EApp (EApp (EVar "univConcreteBucket") (EVar "univ")) (EVar "iface")) (EApp (EVar "headTyconMono") (EVar "a0")))) (DoExpr (EIf (EApp (EApp (EVar "bucketAnyLonger") (EVar "cb")) (ELit (LInt 1))) (EVar "None") (EBlock (DoLet false false (PVar "hb") (EApp (EApp (EVar "univHeadless") (EVar "univ")) (EVar "iface"))) (DoExpr (EIf (EApp (EApp (EVar "bucketAnyLonger") (EVar "hb")) (ELit (LInt 1))) (EVar "None") (EApp (EVar "Some") (EBinOp "||" (EApp (EApp (EVar "bucketRecvMatch") (EVar "cb")) (EVar "a0")) (EApp (EApp (EVar "bucketRecvMatch") (EVar "hb")) (EVar "a0")))))))))))
(DFunDef false "oblCallVerdict" ((PVar "mctx") (PVar "univ") (PVar "iface") (PVar "args")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "implMatchesU") (EVar "mctx")) (EVar "univ")) (EVar "iface")) (EVar "args"))))
(DTypeSig false "bucketAnyLonger" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Require")))) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "bucketAnyLonger" ((PList) PWild) (EVar "False"))
(DFunDef false "bucketAnyLonger" ((PCons (PTuple (PVar "tys") PWild) (PVar "rest")) (PVar "n")) (EBinOp "||" (EBinOp ">" (EApp (EVar "listLen") (EVar "tys")) (EVar "n")) (EApp (EApp (EVar "bucketAnyLonger") (EVar "rest")) (EVar "n"))))
(DTypeSig false "checkUndeterminedObligations" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))
(DFunDef false "checkUndeterminedObligations" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EBlock (DoLet false false (PVar "rigidIds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "undeterminedGoalExempt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope"))) (EApp (EVar "isEmptyL") (EApp (EApp (EVar "sigCellsOf") (EVar "rigidIds")) (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportUndeterminedGoal") (EVar "mctx")) (EVar "rigidIds")) (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EListLit))) (EVar "iface")) (EVar "args")) (EVar "loc")) (ELit LUnit)))))
(DTypeSig false "verdictCandidates" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalWindow") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))) (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))))))))
(DFunDef false "verdictCandidates" ((PVar "mctx") (PVar "window") (PVar "args") (PVar "unifying")) (EMatch (EApp (EApp (EApp (EApp (EVar "determinationCandidates") (EVar "mctx")) (EVar "window")) (EVar "args")) (EVar "unifying")) (arm (PList) () (EApp (EApp (EVar "filterList") (ELam ((PVar "cand")) (EApp (EApp (EVar "rowCountsFor") (EVar "args")) (EApp (EVar "fst") (EVar "cand"))))) (EVar "unifying"))) (arm (PVar "counted") () (EVar "counted"))))
(DTypeSig true "undeterminedGoalExempt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyCon "Bool"))))))
(DFunDef false "undeterminedGoalExempt" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "scope")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "Num"))) (EApp (EVar "monoVectorClosed") (EVar "args"))) (EApp (EApp (EVar "any") (ELam ((PVar "i")) (EApp (EApp (EVar "elem") (EVar "i")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "poisonedVars") "value")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EApp (EApp (EVar "allList") (EApp (EVar "declaredOblArgOk") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "deferrableVarIds") "value"))))) (EVar "args"))) (EApp (EApp (EVar "allList") (ELam ((PVar "a")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "activeDictVarOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "a")) (EVar "scope"))))) (EVar "args"))) (EApp (EApp (EApp (EApp (EVar "goalGivenAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args")) (EVar "scope"))))
(DTypeSig false "reportUndeterminedGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "GoalWindow") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit"))))))))
(DFunDef false "reportUndeterminedGoal" ((PVar "mctx") (PVar "rigidIds") (PVar "window") (PVar "iface") (PVar "args") (PVar "loc")) (EMatch (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (arm (PList) () (EApp (EApp (EApp (EApp (EVar "reportUndeterminedNoImpl") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "loc"))) (arm (PVar "unifying") () (EMatch (EApp (EApp (EApp (EVar "goalReach") (EVar "mctx")) (EVar "args")) (EApp (EApp (EApp (EApp (EVar "verdictCandidates") (EVar "mctx")) (EVar "window")) (EVar "args")) (EVar "unifying"))) (arm (PCon "ReachMany") () (EApp (EApp (EApp (EApp (EApp (EVar "pushBoundaryAmbiguity") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EVar "loc")) (EApp (EVar "ambiguousImplMsg") (EFieldAccess (EVar "iface") "irName")))) (arm PWild () (ELit LUnit))))))
(DTypeSig true "reportUndeterminedNoImpl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit"))))))
(DFunDef false "reportUndeterminedNoImpl" ((PVar "mctx") (PVar "iface") (PList (PVar "a")) (PVar "loc")) (EApp (EApp (EApp (EApp (EVar "pushNoImplError") (EVar "mctx")) (EApp (EVar "qualifiedIfaceLabel") (EVar "iface"))) (EVar "loc")) (EListLit (EVar "a"))))
(DFunDef false "reportUndeterminedNoImpl" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "loc")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TNoImpl")) (EVar "loc")) (EApp (EApp (EApp (EVar "undeterminedNoImplMsg") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EVar "iface") "irName")) (EVar "args"))))
(DTypeSig true "rejectUndeterminedVectors" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))))
(DFunDef false "rejectUndeterminedVectors" ((PVar "mctx") (PVar "rigidIds") (PVar "liveIds") (PVar "implObls") (PVar "callObls")) (EBlock (DoLet false false (PVar "obls") (EBinOp "++" (EVar "implObls") (EVar "callObls"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "obls")) (EBlock (DoLet false false (PVar "window") (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "obls"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "o")) (EApp (EApp (EApp (EApp (EApp (EVar "undeterminedVectorVerdict") (EVar "mctx")) (EVar "rigidIds")) (EVar "liveIds")) (EVar "window")) (EVar "o")))) (EVar "obls")))) (ELit LUnit)))))
(DTypeSig true "undeterminedVectorVerdict" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "GoalWindow") (TyFun (TyCon "UObligation") (TyCon "Unit")))))))
(DFunDef false "undeterminedVectorVerdict" ((PVar "mctx") (PVar "rigidIds") (PVar "liveIds") (PVar "window") (PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "ids") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (DoLet false false (PVar "isLive") (ELam ((PVar "i")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "liveIds")))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EVar "undeterminedGoalExempt") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")) (ELit LUnit) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "boundaryOwnsOpen") (EVar "mctx")) (EVar "rigidIds")) (EVar "i")))) (EVar "ids")) (EIf (EApp (EApp (EVar "anyList") (EVar "isLive")) (EVar "ids")) (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "quiescentGoalsRef")) (EBinOp "::" (ETuple (EVar "rigidIds") (EVar "window") (EVar "o")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "quiescentGoalsRef") "value"))) (EIf (EApp (EVar "isEmptyL") (EApp (EApp (EVar "sigCellsOf") (EVar "rigidIds")) (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportUndeterminedGoal") (EVar "mctx")) (EVar "rigidIds")) (EVar "window")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "loc")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportMixedGoalAmbiguity") (EVar "mctx")) (EVar "rigidIds")) (EVar "window")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "loc")))) (EIf (EApp (EApp (EVar "anyList") (EVar "isLive")) (EVar "ids")) (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "heldLiveGoalsRef")) (EBinOp "::" (ETuple (EVar "rigidIds") (EVar "window") (EVar "o")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "heldLiveGoalsRef") "value"))) (ELit LUnit)))))))
(DTypeSig true "defaultLiveNumRoots" (TyFun (TyCon "ModuleCtx") (TyCon "Unit")))
(DFunDef false "defaultLiveNumRoots" ((PVar "mctx")) (EBlock (DoLet false false (PVar "g") (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun")) (DoLet false false (PVar "roots") (EFieldAccess (EFieldAccess (EVar "g") "liveNumRoots") "value")) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "roots")) (EBlock (DoLet false false (PVar "guard") (EApp (EApp (EVar "armNumGuard") (EFieldAccess (EVar "mctx") "mcGraph")) (ERecordCreate "NumGuard" ((fa "ngGoals" (EFieldAccess (EFieldAccess (EVar "g") "liveNumGoals") "value")) (fa "ngRigidIds" (EVar "omEmpty")) (fa "ngOuterBelow" (EVar "None")))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TVar" (PVar "cell")) () (EApp (EApp (EApp (EApp (EVar "groundOrWithhold") (EApp (EVar "dynFor") (EVar "mctx"))) (EVar "guard")) (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "m"))) (arm PWild () (ELit LUnit))))) (EVar "roots")))) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "g") "liveRoots")) (EListLit))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "g") "liveNumRoots")) (EListLit))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "g") "liveNumGoals")) (EListLit)))))
(DTypeSig false "reportMixedGoalAmbiguity" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "GoalWindow") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit"))))))))
(DFunDef false "reportMixedGoalAmbiguity" ((PVar "mctx") (PVar "rigidIds") (PVar "window") (PVar "iface") (PVar "args") (PVar "loc")) (EBlock (DoLet false false (PVar "unifying") (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "omEmpty")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "goalReach") (EVar "mctx")) (EVar "args")) (EApp (EApp (EApp (EApp (EVar "verdictCandidates") (EVar "mctx")) (EVar "window")) (EVar "args")) (EVar "unifying"))) (arm (PCon "ReachMany") () (EApp (EApp (EApp (EApp (EApp (EVar "pushBoundaryAmbiguity") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EVar "loc")) (EApp (EVar "ambiguousImplMsg") (EFieldAccess (EVar "iface") "irName")))) (arm PWild () (ELit LUnit))))))
(DTypeSig true "prerequisiteOnWalk" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk")))))))
(DFunDef false "prerequisiteOnWalk" ((PVar "mctx") (PVar "walk") (PVar "g")) (EBlock (DoLet false false (PVar "step") (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EFieldAccess (EFieldAccess (EVar "g") "pred") "iface")) (EApp (EApp (EVar "map") (EVar "normalize")) (EFieldAccess (EFieldAccess (EVar "g") "pred") "args")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EVar "mctx")) (EFieldAccess (EVar "g") "loc")) (EVar "step")) (arm (PCon "Some" (PVar "next")) () (EListLit (ETuple (EVar "g") (EVar "next")))) (arm (PCon "None") () (EListLit))))))
(DTypeSig true "rejectWithheldAmbiguity" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit"))))))
(DFunDef false "rejectWithheldAmbiguity" ((PVar "_mctx") PWild (PList) PWild) (ELit LUnit))
(DFunDef false "rejectWithheldAmbiguity" ((PVar "mctx") (PVar "rigidIds") (PVar "withheld") (PVar "obls")) (EMatch (EApp (EApp (EApp (EVar "withheldGoals") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "withheld")) (EVar "obls")) (arm (PList) () (ELit LUnit)) (arm (PVar "held") () (EBlock (DoLet false false (PVar "window") (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "obls"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "o")) (EApp (EApp (EApp (EApp (EVar "withheldVectorVerdict") (EVar "mctx")) (EVar "rigidIds")) (EVar "window")) (EVar "o")))) (EVar "held")))))))
(DTypeSig false "withheldGoals" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "UObligation"))))))
(DFunDef false "withheldGoals" ((PVar "gctx") (PVar "withheld") (PVar "obls")) (EBlock (DoLet false false (PVar "heldIds") (EApp (EApp (EVar "idSetOf") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "withheld"))) (EVar "Tip"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "heldIds")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o")))))) (EVar "obls")))))
(DTypeSig false "withheldVectorVerdict" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "GoalWindow") (TyFun (TyCon "UObligation") (TyCon "Unit"))))))
(DFunDef false "withheldVectorVerdict" ((PVar "mctx") (PVar "rigidIds") (PVar "window") (PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "undeterminedGoalExempt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope"))) (EBlock (DoLet false false (PVar "unifying") (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "goalReach") (EVar "mctx")) (EVar "args")) (EApp (EApp (EApp (EApp (EVar "verdictCandidates") (EVar "mctx")) (EVar "window")) (EVar "args")) (EVar "unifying"))) (arm (PCon "ReachMany") () (EApp (EApp (EApp (EApp (EApp (EVar "pushBoundaryAmbiguity") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EFieldAccess (EVar "o") "loc")) (EApp (EVar "ambiguousImplMsg") (EFieldAccess (EVar "iface") "irName")))) (arm PWild () (ELit LUnit))))) (ELit LUnit)))))
(DTypeSig false "hasVectorArgs" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyCon "Bool"))))
(DFunDef false "hasVectorArgs" ((PVar "gctx") (PVar "o")) (EBinOp ">=" (EApp (EVar "listLen") (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o"))) (ELit (LInt 2))))
(DTypeSig false "undeterminedNoImplMsg" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))
(DFunDef false "undeterminedNoImplMsg" ((PVar "gctx") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "holes") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (ETuple (EApp (EVar "tyvarId") (EVar "c")) (EApp (EVar "TRigid") (ELit (LString "_")))))) (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args")))) (DoLet false false (PVar "shown") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EVar "substMono") (EVar "gctx")) (EVar "holes")) (EListLit)) (EListLit))) (EVar "args"))) (DoLet false false (PVar "positions") (EApp (EVar "indexed") (EVar "args"))) (DoLet false false (PVar "fixed") (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EVar "monoClosed") (EApp (EVar "snd") (EVar "p"))))) (EVar "positions"))) (DoLet false false (PVar "open") (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EVar "monoClosed") (EApp (EVar "snd") (EVar "p")))))) (EVar "positions"))) (DoLet false false (PVar "head") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no impl of ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " for "))) (EApp (EVar "$core.display") (EApp (EVar "ppPredArgsShared") (EVar "shown")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "fixed")) (EApp (EApp (EVar "allList") (ELam ((PVar "p")) (EApp (EVar "isBareTyvarMono") (EApp (EVar "snd") (EVar "p"))))) (EVar "open"))) (EBlock (DoLet false false (PVar "has") (EApp (EApp (EVar "join") (ELit (LString " and "))) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "ppMonosShared") (EListLit (EApp (EVar "snd") (EVar "p")))))) (ELit (LString "` in its "))) (EApp (EVar "$core.display") (EApp (EVar "ordinalWord") (EApp (EVar "fst") (EVar "p"))))) (ELit (LString " position"))))) (EVar "fixed")))) (DoLet false false (PVar "free") (EApp (EApp (EVar "join") (ELit (LString " and "))) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EVar "ordinalWord") (EApp (EVar "fst") (EVar "p"))))) (EVar "open")))) (DoLet false false (PVar "noun") (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "open")) (ELit (LInt 1))) (ELit (LString "position")) (ELit (LString "positions")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "; no impl of `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` has "))) (EApp (EVar "$core.display") (EVar "has"))) (ELit (LString ", so no type for the "))) (EApp (EVar "$core.display") (EVar "free"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "noun"))) (ELit (LString " can satisfy it"))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "; no impl of `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` has that shape, so no type for `_` can satisfy it")))))))
(DTypeSig true "checkSigVarGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DeclaringBinder") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))))
(DFunDef false "checkSigVarGoals" ((PVar "mctx") (PVar "binder") (PVar "sigIds") (PVar "sigTvMaps") (PVar "obls")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "sigIds")) (ELit (LInt 0))) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EVar "each") (ELam ((PVar "o")) (EApp (EApp (EApp (EApp (EApp (EVar "checkSigVarGoal") (EVar "mctx")) (EVar "binder")) (EVar "sigIds")) (EVar "sigTvMaps")) (EVar "o")))) (EVar "obls")) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "checkSigVarGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DeclaringBinder") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyFun (TyCon "UObligation") (TyCon "Unit")))))))
(DFunDef false "checkSigVarGoal" ((PVar "mctx") (PVar "binder") (PVar "sigIds") (PVar "sigTvMaps") (PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "cells") (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args"))) (DoExpr (EMatch (EApp (EApp (EVar "sigCellsOf") (EVar "sigIds")) (EVar "cells")) (arm (PList) () (ELit LUnit)) (arm (PVar "own") () (EBlock (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (DoLet false false (PVar "rows") (EApp (EApp (EVar "filterList") (EApp (EVar "ieRowOfIface") (EVar "iface"))) (EApp (EApp (EVar "improvementPool") (EVar "mctx")) (EVar "args")))) (DoLet false false (PVar "rigidArgs") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "sigRigidBindings") (EVar "sigIds")) (EVar "cells"))) (EListLit)) (EListLit))) (EVar "args"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "rowHeadMatches") (EVar "mctx")) (EVar "args"))) (EVar "rows")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "rowHeadMatches") (EVar "mctx")) (EVar "rigidArgs"))) (EVar "rows")))) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "goalGivenAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TMissingConstraint")) (EFieldAccess (EVar "o") "loc")) (EApp (EApp (EApp (EApp (EApp (EVar "sigVarGoalMsg") (EVar "binder")) (EVar "sigTvMaps")) (EApp (EApp (EVar "map") (EVar "tyvarId")) (EVar "own"))) (EVar "iface")) (EVar "args")))) (DoLet false false (PVar "ownIds") (EApp (EApp (EVar "map") (EVar "tyvarId")) (EVar "own"))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "poisonedVars")) (EBinOp "++" (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "ownIds"))))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "poisonedVars") "value"))))) (ELit LUnit)))))))))
(DTypeSig false "checkNestedReqs" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))))
(DFunDef false "checkNestedReqs" ((PVar "sx") (PVar "univ") (PVar "walk") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EFieldAccess (EVar "sx") "sxModule")) (EVar "loc")) (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EVar "iface")) (EVar "args"))) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "next")) ((GBool (EApp (EApp (EApp (EVar "walkGoalDischarged") (EVar "next")) (EVar "iface")) (EVar "args")))) (ELit LUnit)) (arm (PCon "Some" (PVar "next")) () (EBlock (DoLet false false (PTuple (PVar "erred") PWild) (EApp (EApp (EVar "erredDuring") (EFieldAccess (EVar "sx") "sxModule")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkEnteredReqs") (EVar "sx")) (EVar "univ")) (EVar "next")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkEnteredReqs") (EVar "sx")) (EVar "univ")) (EFieldAccess (EVar "e") "sgWalk")) (EFieldAccess (EVar "e") "sgIface")) (EFieldAccess (EVar "e") "sgArgs")) (EVar "loc")) (EVar "scope")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "superGoalsEntered") (EFieldAccess (EVar "sx") "sxModule")) (EVar "univ")) (EVar "walk")) (EVar "loc")) (EListLit)) (EVar "iface")) (EVar "args")))))))) (DoExpr (EIf (EVar "erred") (ELit LUnit) (EApp (EApp (EApp (EVar "noteWalkGoalDischarged") (EVar "next")) (EVar "iface")) (EVar "args"))))))))
(DTypeSig false "superGoalsEntered" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "SuperGoalEntry"))))))))))
(DFunDef false "superGoalsEntered" ((PVar "mctx") (PVar "univ") (PVar "walk") (PVar "loc") (PVar "answered") (PVar "iface") (PVar "args")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "sg")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "superGoalEntered") (EVar "mctx")) (EVar "univ")) (EVar "walk")) (EVar "loc")) (EVar "answered")) (EApp (EVar "fst") (EVar "sg"))) (EApp (EVar "snd") (EVar "sg"))))) (EApp (EApp (EApp (EVar "superGoalClosure") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args"))))
(DTypeSig false "superGoalEntered" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "SuperGoalEntry"))))))))))
(DFunDef false "superGoalEntered" ((PVar "mctx") (PVar "univ") (PVar "walk") (PVar "loc") (PVar "answered") (PVar "sup") (PVar "supArgs")) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "implMatchesU") (EVar "mctx")) (EVar "univ")) (EVar "sup")) (EVar "supArgs"))) (EListLit) (EIf (EApp (EApp (EApp (EApp (EVar "goalAnsweredBy") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "answered")) (EVar "sup")) (EVar "supArgs")) (EListLit) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EVar "mctx")) (EVar "loc")) (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EVar "sup")) (EVar "supArgs"))) (arm (PCon "Some" (PVar "next")) () (EListLit (ERecordCreate "SuperGoalEntry" ((fa "sgWalk" (EVar "next")) (fa "sgIface" (EVar "sup")) (fa "sgArgs" (EVar "supArgs")))))) (arm (PCon "None") () (EListLit))) (EApp (EVar "__fallthrough__") (ELit LUnit))))))
(DTypeSig false "superCarriedResiduals" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "superCarriedResiduals" ((PVar "gctx") (PVar "own") (PVar "carried")) (EBinOp "++" (EVar "own") (EApp (EApp (EVar "filterList") (ELam ((PVar "g")) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "goalAnsweredBy") (EVar "gctx")) (EVar "own")) (EApp (EVar "fst") (EVar "g"))) (EApp (EVar "snd") (EVar "g")))))) (EVar "carried"))))
(DTypeSig false "checkEnteredReqs" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))))
(DFunDef false "checkEnteredReqs" ((PVar "sx") (PVar "univ") (PVar "walk") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EBlock (DoLet false false (PVar "sx") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (DoLet false false (PVar "reqs") (EApp (EApp (EApp (EApp (EApp (EVar "reqObligationsFor") (EVar "JudgesHead")) (EVar "sx")) (EVar "univ")) (EVar "iface")) (EVar "args"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkReqObligations") (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "loc")) (EVar "scope")) (EVar "reqs")))))
(DTypeSig false "reqObligationsFor" (TyFun (TyCon "HeadUse") (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))))
(DFunDef false "reqObligationsFor" ((PVar "use") (PVar "sx") (PVar "univ") (PVar "iface") (PVar "args")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "findMatchingImplReqsU") (EVar "use")) (EVar "sx")) (EVar "univ")) (EVar "iface")) (EVar "args")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "unroutedGroundReqs") (EVar "sx")) (EVar "univ")) (EVar "iface")) (EVar "args"))) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "reqs"))) () (EApp (EApp (EVar "map") (EApp (EApp (EVar "reqToObligation") (EFieldAccess (EVar "sx") "sxModule")) (EVar "subst"))) (EVar "reqs")))))
(DTypeSig false "unroutedGroundReqs" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))))))))
(DFunDef false "unroutedGroundReqs" ((PVar "sx") (PVar "univ") (PVar "iface") (PVar "args")) (EIf (EApp (EApp (EApp (EApp (EVar "implMatchesWithReqsU") (EFieldAccess (EVar "sx") "sxModule")) (EVar "univ")) (EVar "iface")) (EVar "args")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EFieldAccess (EVar "sx") "sxModule")) (EVar "TRequiresUnrouted")) (EFieldAccess (EVar "sx") "sxSite")) (EApp (EApp (EVar "requiresUnroutedMsg") (EVar "iface")) (EVar "args")))) (DoExpr (EListLit))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "checkReqObligations" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyCon "Unit"))))))))
(DFunDef false "checkReqObligations" ((PVar "sx") (PVar "univ") (PVar "walk") (PVar "loc") (PVar "scope") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "ifaceR") (PVar "monoArgs")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkReqOne") (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "ifaceR")) (EVar "monoArgs")) (EVar "loc")) (EVar "scope"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "checkReqOne" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))))
(DFunDef false "checkReqOne" ((PVar "sx") (PVar "univ") (PVar "walk") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EIf (EApp (EVar "not") (EApp (EVar "allConcreteHeads") (EVar "args"))) (ELit LUnit) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EApp (EVar "givenVectorAt") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "iface")) (EVar "args")) (EVar "scope")) (arm (PCon "Some" (PVar "given")) () (EApp (EApp (EApp (EApp (EVar "reportGivenQualifiers") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (EVar "iface")) (EVar "given")) (EVar "args"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkUngivenReq") (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope")))) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "checkUngivenReq" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))))
(DFunDef false "checkUngivenReq" ((PVar "sx") (PVar "univ") (PVar "walk") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EIf (EApp (EApp (EApp (EApp (EVar "implMatchesU") (EFieldAccess (EVar "sx") "sxModule")) (EVar "univ")) (EVar "iface")) (EVar "args")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkNestedReqs") (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope")) (EIf (EApp (EApp (EApp (EApp (EVar "goalDefersOpenWorld") (EFieldAccess (EVar "sx") "sxModule")) (EVar "scope")) (EVar "iface")) (EVar "args")) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "pushNoImplError") (EFieldAccess (EVar "sx") "sxModule")) (EFieldAccess (EVar "iface") "irName")) (EVar "loc")) (EVar "args")) (EApp (EVar "__fallthrough__") (ELit LUnit))))))
(DTypeSig false "numUnimplementableHead" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "numUnimplementableHead" ((PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EApp (EVar "isBareTyvarMono") (EApp (EVar "spineHeadMono") (EApp (EApp (EVar "TApp") (EVar "a")) (EVar "b"))))) (arm PWild () (EVar "False"))))
(DTypeSig false "reportNumOrNoImpl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit"))))))
(DFunDef false "reportNumOrNoImpl" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "loc")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "iface") (ELit (LString "Num"))) (EApp (EApp (EVar "numlitReframeLoc") (EVar "mctx")) (EVar "loc"))) (EApp (EApp (EApp (EVar "numlitMismatchPush") (EVar "mctx")) (EVar "args")) (EVar "loc")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "pushNoImplError") (EVar "mctx")) (EVar "iface")) (EVar "loc")) (EVar "args")) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "numlitMismatchPush" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))
(DFunDef false "numlitMismatchPush" ((PVar "mctx") (PVar "args") (PVar "loc")) (EBlock (DoLet false false (PVar "hint") (EApp (EApp (EApp (EVar "numlitMismatchHint") (EVar "mctx")) (EVar "loc")) (EVar "args"))) (DoLet false false (PVar "msg") (EApp (EApp (EApp (EVar "numlitMismatchMsg") (EVar "mctx")) (EVar "loc")) (EVar "args"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TTypeMismatch")) (EVar "loc")) (EIf (EBinOp "==" (EVar "hint") (ELit (LString ""))) (EVar "msg") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "hint"))) (ELit (LString ""))))) (EVar "hint")) (EVar "None")))))
(DTypeSig false "numlitReframeLoc" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Bool"))))
(DFunDef false "numlitReframeLoc" ((PVar "mctx") (PCon "Some" (PVar "l"))) (EBinOp "&&" (EApp (EApp (EVar "anyList") (ELam ((PVar "p")) (EApp (EApp (EVar "locEq") (EApp (EVar "snd") (EVar "p"))) (EVar "l")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitVarLocs") "value")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "ol")) (EApp (EApp (EVar "locEq") (EVar "ol")) (EVar "l")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitOpLocs") "value")))))
(DFunDef false "numlitReframeLoc" ((PVar "_mctx") (PCon "None")) (EVar "False"))
(DTypeSig false "numlitMismatchMsg" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))
(DFunDef false "numlitMismatchMsg" ((PVar "mctx") (PVar "loc") (PVar "args")) (EMatch (EApp (EApp (EVar "numlitCtxKind") (EVar "mctx")) (EVar "loc")) (arm (PCon "Some" (PCon "JoinIf")) () (EBinOp "++" (EBinOp "++" (ELit (LString "`if` branches have different types: Int vs ")) (EApp (EVar "$core.display") (EApp (EVar "ppMonosShared") (EVar "args")))) (ELit (LString "")))) (arm (PCon "Some" (PCon "JoinList")) () (EBinOp "++" (EBinOp "++" (ELit (LString "list elements have different types: Int vs ")) (EApp (EVar "$core.display") (EApp (EVar "ppMonosShared") (EVar "args")))) (ELit (LString "")))) (arm (PCon "Some" (PCon "JoinCons")) () (EBinOp "++" (EBinOp "++" (ELit (LString "`::` head is Int but the list holds ")) (EApp (EVar "$core.display") (EApp (EVar "ppMonosShared") (EVar "args")))) (ELit (LString "")))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "type mismatch: Int literal vs ")) (EApp (EVar "$core.display") (EApp (EVar "ppMonosShared") (EVar "args")))) (ELit (LString ""))))))
(DTypeSig false "numlitMismatchHint" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))
(DFunDef false "numlitMismatchHint" ((PVar "mctx") (PVar "loc") PWild) (EMatch (EApp (EApp (EVar "numlitCtxKind") (EVar "mctx")) (EVar "loc")) (arm (PCon "Some" (PCon "JoinElselessIf")) () (EVar "elselessIfHelp")) (arm PWild () (ELit (LString "")))))
(DTypeSig false "numlitCtxKind" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "JoinContext")))))
(DFunDef false "numlitCtxKind" ((PVar "mctx") (PCon "Some" (PVar "l"))) (EApp (EApp (EVar "lookupCtxKind") (EVar "l")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitCtxTags") "value")))
(DFunDef false "numlitCtxKind" ((PVar "_mctx") (PCon "None")) (EVar "None"))
(DTypeSig false "lookupCtxKind" (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "JoinContext"))) (TyApp (TyCon "Option") (TyCon "JoinContext")))))
(DFunDef false "lookupCtxKind" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupCtxKind" ((PVar "l") (PCons (PTuple (PVar "l2") (PVar "k")) (PVar "rest"))) (EIf (EApp (EApp (EVar "locEq") (EVar "l")) (EVar "l2")) (EApp (EVar "Some") (EVar "k")) (EApp (EApp (EVar "lookupCtxKind") (EVar "l")) (EVar "rest"))))
(DTypeSig true "dispatchMonosOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "dispatchMonosOf" ((PVar "typarams") (PVar "mty") (PVar "occ")) (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EApp (EVar "walkDispatch") (EVar "typarams")) (EApp (EVar "stripTyConstraints") (EVar "mty"))) (EVar "occ"))) (DoExpr (EApp (EApp (EVar "collectByParam") (EVar "typarams")) (EVar "pairs")))))
(DTypeSig true "checkSurvivorObligations" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit"))))))))))
(DFunDef false "checkSurvivorObligations" ((PVar "mctx") (PVar "subj") (PVar "ownI") (PVar "ownTps") (PVar "mty") (PVar "extra") (PVar "l0") (PVar "loc")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "o") (PVar "rest"))) (EBlock (DoExpr (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpProjected") () (ELit LUnit)) (arm (PCon "OpMethodOcc" (PVar "otyparams") (PVar "omty") (PVar "occ") PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkSurvivorDispatchMonos") (EVar "mctx")) (EVar "subj")) (EVar "ownI")) (EVar "ownTps")) (EVar "mty")) (EVar "extra")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName")) (EApp (EApp (EApp (EVar "dispatchMonosOf") (EApp (EVar "dispatchTyparams") (EVar "otyparams"))) (EVar "omty")) (EVar "occ"))) (EVar "loc"))) (arm (PCon "OpExactReturn" (PVar "request")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkSurvivorDispatchMonos") (EVar "mctx")) (EVar "subj")) (EVar "ownI")) (EVar "ownTps")) (EVar "mty")) (EVar "extra")) (EFieldAccess (EFieldAccess (EVar "request") "mrrIface") "irName")) (EApp (EApp (EApp (EVar "dispatchMonosOf") (EApp (EVar "dispatchTyparams") (EFieldAccess (EVar "request") "mrrTyparams"))) (EFieldAccess (EVar "request") "mrrType")) (EFieldAccess (EVar "request") "mrrOccurrence"))) (EVar "loc"))) (arm (PCon "OpNumLit" PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkSurvivorDispatchMonos") (EVar "mctx")) (EVar "subj")) (EVar "ownI")) (EVar "ownTps")) (EVar "mty")) (EVar "extra")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "args")) (EVar "loc"))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "l0"))))
(DTypeSig true "implGoalResiduals" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))))))))))
(DFunDef false "implGoalResiduals" ((PVar "sx") (PVar "walk0") (PVar "headIds") (PVar "givens") (PVar "iface0") (PVar "args0")) (ELetGroup ((lgb "go" (clause ((PVar "walk") (PVar "iface") (PVar "args")) (EIf (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "givenAnswers") (EVar "iface")) (EVar "args"))) (EVar "givens")) (EListLit) (EIf (EApp (EVar "not") (EApp (EVar "anyConcreteHead") (EVar "args"))) (EListLit (ETuple (EVar "iface") (EVar "args"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EFieldAccess (EVar "sx") "sxModule")) (EFieldAccess (EVar "sx") "sxSite")) (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EVar "iface")) (EVar "args"))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "next")) () (EApp (EApp (EApp (EApp (EApp (EVar "solvedOnWalk") (EFieldAccess (EVar "sx") "sxModule")) (EVar "next")) (EVar "iface")) (EVar "args")) (ELam (PWild) (EBlock (DoLet false false (PVar "univ") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "residualUnivRef") "value")) (DoLet false false (PVar "cells") (EApp (EApp (EVar "sigCellsOf") (EVar "headIds")) (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args")))) (DoLet false false (PVar "toRigid") (EApp (EApp (EVar "sigRigidBindings") (EVar "headIds")) (EVar "cells"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "findMatchingImplReqsU") (EVar "ReadsHead")) (EVar "sx")) (EVar "univ")) (EVar "iface")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "toRigid")) (EListLit)) (EListLit))) (EVar "args"))) (arm (PCon "None") () (EIf (EBinOp "||" (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "implMatchesU") (EFieldAccess (EVar "sx") "sxModule")) (EVar "univ")) (EVar "iface")) (EVar "args")) (EApp (EApp (EApp (EApp (EVar "answeredOnlyByBindingHead") (EFieldAccess (EVar "sx") "sxModule")) (EVar "headIds")) (EVar "iface")) (EVar "args"))) (EApp (EVar "not") (EApp (EVar "allConcreteHeads") (EVar "args")))) (EListLit (ETuple (EVar "iface") (EVar "args"))) (EListLit))) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "reqs"))) () (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EApp (EApp (EApp (EVar "go") (EVar "next")) (EApp (EVar "fst") (EVar "r"))) (EApp (EApp (EVar "map") (EApp (EVar "unrigidSig") (EVar "cells"))) (EApp (EVar "snd") (EVar "r")))))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "reqToObligation") (EFieldAccess (EVar "sx") "sxModule")) (EVar "subst"))) (EVar "reqs")))) (DoExpr (EApp (EApp (EApp (EVar "superCarriedResiduals") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "own")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "e")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "g")) (EApp (EApp (EApp (EVar "go") (EFieldAccess (EVar "e") "sgWalk")) (EApp (EVar "fst") (EVar "g"))) (EApp (EVar "snd") (EVar "g"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EApp (EVar "rigidHeadInstanceContext") (EVar "sx")) (EVar "headIds")) (EFieldAccess (EVar "e") "sgIface")) (EFieldAccess (EVar "e") "sgArgs")))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "superGoalsEntered") (EFieldAccess (EVar "sx") "sxModule")) (EVar "univ")) (EVar "walk")) (EFieldAccess (EVar "sx") "sxSite")) (EVar "own")) (EVar "iface")) (EVar "args")))))))))))))) (EApp (EVar "__fallthrough__") (ELit LUnit)))))))) (EApp (EApp (EApp (EVar "go") (EVar "walk0")) (EVar "iface0")) (EVar "args0"))))
(DTypeSig true "checkSurvivorDispatchMonos" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))))))))
(DFunDef false "checkSurvivorDispatchMonos" ((PVar "mctx") (PVar "subj") (PVar "ownI") (PVar "ownTps") (PVar "mty") (PVar "extra") (PVar "oi") (PVar "l0") (PVar "loc")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "dm") (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "survivorNameOf") (EVar "dm")) (EVar "extra")) (arm (PCon "Some" (PVar "vname")) () (EIf (EApp (EApp (EApp (EApp (EApp (EApp (EVar "survivorObligationEntailed") (EVar "mctx")) (EVar "ownI")) (EVar "ownTps")) (EVar "oi")) (EVar "vname")) (EVar "mty")) (ELit LUnit) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TImplTooSpecific")) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "undeclaredConstraintMsg") (EVar "subj")) (EVar "mty")) (EVar "oi")) (EVar "vname"))))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "l0"))))
(DTypeSig false "survivorObligationEntailed" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyCon "Bool"))))))))
(DFunDef false "survivorObligationEntailed" ((PVar "mctx") (PVar "ownIface") (PVar "ownTyparams") (PVar "oiface") (PVar "vname") (PVar "mty")) (EIf (EApp (EApp (EVar "contains") (EVar "vname")) (EVar "ownTyparams")) (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "oiface")) (EApp (EApp (EVar "ifaceSelfAndSupers") (EVar "mctx")) (EVar "ownIface"))) (EApp (EApp (EApp (EApp (EVar "entailedByDeclared") (EVar "mctx")) (EVar "oiface")) (EVar "vname")) (EVar "mty"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "entailedByDeclared") (EVar "mctx")) (EVar "oiface")) (EVar "vname")) (EVar "mty")) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "survivorNameOf" (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "survivorNameOf" ((PVar "omono") (PVar "extraMap")) (EMatch (EApp (EVar "normalize") (EVar "omono")) (arm (PCon "TVar" (PVar "cell")) () (EApp (EApp (EVar "survivorNameOfId") (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "extraMap"))) (arm PWild () (EVar "None"))))
(DTypeSig true "survivorNameOfId" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "survivorNameOfId" (PWild (PList)) (EVar "None"))
(DFunDef false "survivorNameOfId" ((PVar "id") (PCons (PTuple (PVar "n") (PVar "m")) (PVar "rest"))) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TVar" (PVar "cell")) () (EIf (EBinOp "==" (EApp (EVar "tyvarId") (EVar "cell")) (EVar "id")) (EApp (EVar "Some") (EVar "n")) (EApp (EApp (EVar "survivorNameOfId") (EVar "id")) (EVar "rest")))) (arm PWild () (EApp (EApp (EVar "survivorNameOfId") (EVar "id")) (EVar "rest")))))
(DTypeSig false "entailedByDeclared" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyCon "Bool"))))))
(DFunDef false "entailedByDeclared" ((PVar "mctx") (PVar "oiface") (PVar "vname") (PVar "mty")) (EApp (EApp (EVar "contains") (EVar "oiface")) (EApp (EApp (EVar "flatMap") (EApp (EVar "ifaceSelfAndSupers") (EVar "mctx"))) (EApp (EApp (EVar "declaredIfacesOn") (EVar "vname")) (EVar "mty")))))
(DTypeSig false "declaredIfacesOn" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "declaredIfacesOn" ((PVar "vname") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "constraintIface")) (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EApp (EVar "contains") (EVar "vname")) (EApp (EVar "constraintVarNames") (EVar "c"))))) (EVar "cs"))) (EApp (EApp (EVar "declaredIfacesOn") (EVar "vname")) (EVar "t"))))
(DFunDef false "declaredIfacesOn" ((PVar "vname") (PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EApp (EVar "declaredIfacesOn") (EVar "vname")) (EVar "t")))
(DFunDef false "declaredIfacesOn" (PWild PWild) (EListLit))
(DTypeSig true "registerImplRequires" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyFun (TyApp (TyCon "List") (TyCon "ScopedImplMethod")) (TyCon "Unit")))))))))))
(DFunDef false "registerImplRequires" ((PVar "mctx") (PVar "ce") (PVar "cur") (PVar "iface") (PVar "headSig") (PVar "implTvMap") (PVar "rpNames") (PVar "reqs") (PVar "l0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "scoped") (PVar "rest"))) (EBlock (DoLet false false (PVar "mname") (EApp (EVar "implMethodName") (EFieldAccess (EVar "scoped") "simMethod"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "registersElementDict") (EVar "mctx")) (EVar "mname")) (EVar "rpNames")) (EBlock (DoLet false false (PVar "methodArity") (EApp (EApp (EApp (EApp (EApp (EVar "methodDictArityInClassEnv") (EVar "mctx")) (EVar "ce")) (EVar "cur")) (EVar "iface")) (EVar "mname"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerReqSlots") (EVar "mctx")) (EFieldAccess (EVar "scoped") "simScope")) (EVar "headSig")) (EVar "implTvMap")) (EVar "methodArity")) (EVar "reqs")))) (ELit LUnit))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "l0"))))
(DTypeSig false "methodDictArityInClassEnv" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyCon "Int")))))))
(DFunDef false "methodDictArityInClassEnv" ((PVar "mctx") (PVar "ce") (PVar "cur") (PVar "iface") (PVar "method")) (EMatch (EApp (EApp (EApp (EApp (EVar "ceMethodTyAt") (EVar "iface")) (EVar "method")) (EVar "cur")) (EVar "ce")) (arm (PCon "Some" (PTuple (PVar "typarams") (PVar "ty") PWild)) () (EApp (EVar "listLen") (EApp (EApp (EVar "methodLevelConstraintVarNames") (EVar "typarams")) (EVar "ty")))) (arm (PCon "None") () (EApp (EApp (EVar "methodDictArityOf") (EVar "mctx")) (EApp (EApp (EVar "methodSlotKey") (EVar "iface")) (EVar "method"))))))
(DTypeSig false "registersElementDict" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))))
(DFunDef false "registersElementDict" ((PVar "mctx") (PVar "mname") (PVar "rpNames")) (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "mname")) (EVar "rpNames")) (EApp (EVar "isSome") (EApp (EApp (EVar "argDispatchOf") (EVar "mctx")) (EVar "mname")))))
(DTypeSig false "registerReqSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyCon "Unit"))))))))
(DFunDef false "registerReqSlots" ((PVar "mctx") (PVar "scope") (PVar "headSig") (PVar "implTvMap") (PVar "slot0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ELit LUnit)) (clause ((PVar "slot") (PCons (PRec "Require" ((rf "requireHead" (PVar "iface")) (rf "requireArgs" (PVar "rargs")) (rf "requireOrigin" (PVar "ro"))) false) (PVar "rest"))) (EBlock (DoLet false false (PVar "argMonos") (EApp (EApp (EVar "map") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "headSig")) (EVar "implTvMap")) (EVar "a")))) (EVar "rargs"))) (DoLet false false (PVar "ids") (EApp (EApp (EVar "flatMap") (EVar "monoTyvarIds")) (EVar "argMonos"))) (DoLet false false (PVar "binder") (EApp (EApp (EVar "Scopes.binderAt") (EVar "scope")) (EVar "slot"))) (DoLet false false (PVar "reqIface") (ERecordCreate "IfaceRef" ((fa "irName" (EVar "iface")) (fa "irOrigin" (EVar "ro"))))) (DoLet false false (PVar "slotPred") (ERecordCreate "PredicateSlot" ((fa "psIface" (EVar "reqIface")) (fa "psArgs" (EApp (EVar "PSArgsKnown") (EVar "argMonos"))) (fa "psBoundIds" (EVar "ids"))))) (DoExpr (EApp (EApp (EApp (EVar "registerEachActive") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "ids")) (EVar "binder"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerPredGiven") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "reqIface")) (EVar "argMonos")) (EVar "binder"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "pushGiven") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "GMIdWitnessed")) (EVar "DirectGiven")) (EVar "slotPred")) (EVar "binder"))) (DoExpr (EApp (EApp (EApp (EVar "registerFunPredGivenSlots") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "predicateSlotKnownSupers") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "slotPred"))) (EVar "binder"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "slot") (ELit (LInt 1)))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EVar "slot0")) (EVar "xs0"))))
(DTypeSig true "callPredOf" (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "callPredOf" ((PTuple (PVar "iface") (PVar "monos") (PVar "loc"))) (EIf (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString ""))) (EListLit) (EIf (EVar "otherwise") (EListLit (ETuple (EVar "iface") (EVar "monos") (EVar "loc"))) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig true "registerConstraintRegs" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyCon "Unit"))))
(DFunDef false "registerConstraintRegs" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "registerConstraintRegs" ((PVar "mctx") (PCons (PVar "reg") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "registerMember") (EVar "mctx")) (EFieldAccess (EVar "reg") "crName")) (EFieldAccess (EVar "reg") "crScope")) (EFieldAccess (EVar "reg") "crIfaceMonos")) (EFieldAccess (EVar "reg") "crArgVecs"))) (DoExpr (EApp (EApp (EVar "registerConstraintRegs") (EVar "mctx")) (EVar "rest")))))
(DTypeSig false "setFunConstraintEntry" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyCon "Unit")))))
(DFunDef false "setFunConstraintEntry" ((PVar "mctx") (PVar "m") (PVar "slots")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsRef")) (EBinOp "::" (ETuple (EVar "m") (EVar "slots")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsRef") "value")))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsIdxRef")) (EApp (EApp (EApp (EVar "predicateSlotIndexInsert") (EVar "m")) (EVar "slots")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsIdxRef") "value")))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funConstraintDeclaredRef")) (EBinOp "::" (ETuple (EVar "m") (EApp (EVar "CDPLen") (EApp (EVar "listLen") (EApp (EVar "dedupSlotVecs") (EApp (EApp (EVar "map") (EVar "predicateSlotView")) (EVar "slots")))))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funConstraintDeclaredRef") "value"))))))
(DTypeSig false "registerMember" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "Unit")))))))
(DFunDef false "registerMember" ((PVar "_mctx") PWild PWild (PList) PWild) (ELit LUnit))
(DFunDef false "registerMember" ((PVar "mctx") (PVar "m") (PVar "scope") (PVar "ifaceMonos") (PVar "argVecs")) (EBlock (DoLet false false (PVar "slots") (EApp (EApp (EVar "declaredPredicateSlots") (EVar "ifaceMonos")) (EVar "argVecs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerPredicateSlotIds") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "scope")) (ELit (LInt 0))) (EVar "slots"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerSlotPredGivens") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "scope")) (ELit (LInt 0))) (EVar "slots"))) (DoExpr (EApp (EApp (EApp (EVar "setFunConstraintEntry") (EVar "mctx")) (EVar "m")) (EVar "slots")))))
(DTypeSig true "declaredPredicateSlots" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "PredicateSlot")))))
(DFunDef false "declaredPredicateSlots" ((PList) PWild) (EListLit))
(DFunDef false "declaredPredicateSlots" ((PCons (PTuple (PVar "iface") (PVar "monos")) (PVar "rest")) (PList)) (EMatch (EApp (EVar "abstractSlotIds") (EVar "monos")) (arm (PList) () (EApp (EApp (EVar "declaredPredicateSlots") (EVar "rest")) (EListLit))) (arm (PCons (PVar "id") (PVar "more")) () (EBinOp "::" (ERecordCreate "PredicateSlot" ((fa "psIface" (EVar "iface")) (fa "psArgs" (EVar "PSArgsUnknown")) (fa "psBoundIds" (EBinOp "::" (EVar "id") (EVar "more"))))) (EApp (EApp (EVar "declaredPredicateSlots") (EVar "rest")) (EListLit))))))
(DFunDef false "declaredPredicateSlots" ((PCons (PTuple (PVar "iface") (PVar "monos")) (PVar "rest")) (PCons (PVar "args") (PVar "argRest"))) (EMatch (EApp (EVar "abstractSlotIds") (EVar "monos")) (arm (PList) () (EApp (EApp (EVar "declaredPredicateSlots") (EVar "rest")) (EVar "argRest"))) (arm (PCons (PVar "id") (PVar "more")) () (EBinOp "::" (ERecordCreate "PredicateSlot" ((fa "psIface" (EVar "iface")) (fa "psArgs" (EApp (EVar "PSArgsKnown") (EVar "args"))) (fa "psBoundIds" (EBinOp "::" (EVar "id") (EVar "more"))))) (EApp (EApp (EVar "declaredPredicateSlots") (EVar "rest")) (EVar "argRest"))))))
(DTypeSig false "registerPredicateSlotIds" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyCon "Unit"))))))
(DFunDef false "registerPredicateSlotIds" ((PVar "gctx") (PVar "scope") (PVar "x20") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ELit LUnit)) (clause ((PVar "kept") (PCons (PVar "slot") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "registerEachActive") (EVar "gctx")) (EFieldAccess (EVar "slot") "psBoundIds")) (EApp (EApp (EVar "Scopes.binderAt") (EVar "scope")) (EVar "kept")))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "kept") (ELit (LInt 1)))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EVar "x20")) (EVar "xs0"))))
(DTypeSig true "registerInferredConstraints" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "ScopedScheme")) (TyCon "Unit")))))))
(DFunDef false "registerInferredConstraints" ((PVar "mctx") (PVar "sigs") (PVar "callObls") (PVar "addedObls") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "scoped") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "maybeInferConstraint") (EVar "mctx")) (EVar "sigs")) (EVar "callObls")) (EVar "addedObls")) (EFieldAccess (EVar "scoped") "ssName")) (EFieldAccess (EVar "scoped") "ssScope")) (EFieldAccess (EVar "scoped") "ssScheme"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "maybeInferConstraint" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Scheme") (TyCon "Unit")))))))))
(DFunDef false "maybeInferConstraint" ((PVar "mctx") (PVar "_sigs") (PVar "callObls") (PVar "addedObls") (PVar "m") (PVar "scope") (PVar "sch")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "m")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "dictEligibleSetRef") "value"))) (ELit LUnit) (EIf (EApp (EApp (EVar "omHasKey") (EVar "m")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigNameSetRef") "value")) (ELit LUnit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "boundIds") (EApp (EVar "schemeIds") (EVar "sch"))) (DoLet false false (PVar "preds") (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EVar "oblPredOf") (EFieldAccess (EVar "mctx") "mcGraph"))) (EVar "addedObls")) (EApp (EApp (EVar "flatMap") (EVar "callPredOf")) (EVar "callObls")))) (DoLet false false (PVar "residualPreds") (EApp (EApp (EApp (EVar "residualInferredPreds") (EVar "mctx")) (EVar "boundIds")) (EVar "preds"))) (DoLet false false (PVar "vecs") (EBinOp "++" (EApp (EApp (EVar "directInferredPreds") (EVar "boundIds")) (EVar "preds")) (EVar "residualPreds"))) (DoLet false false (PVar "ids") (EApp (EVar "dedupI") (EBinOp "++" (EApp (EApp (EApp (EVar "inferredConstraintIds") (EVar "mctx")) (EVar "m")) (EVar "boundIds")) (EApp (EApp (EVar "map") (EVar "inferredPredLead")) (EVar "vecs"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "registerInferredFor") (EVar "mctx")) (EVar "m")) (EVar "scope")) (EVar "ids")) (EVar "vecs")))) (EApp (EVar "__fallthrough__") (ELit LUnit))))))
(DTypeSig true "oblPredOf" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "oblPredOf" ((PVar "gctx") (PVar "o")) (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpMethodOcc" (PVar "typarams") (PVar "mty") (PVar "occ") (PVar "omitted")) () (EMatch (EApp (EApp (EApp (EApp (EVar "occurrenceDispatchMonos") (EVar "typarams")) (EVar "mty")) (EVar "occ")) (EVar "omitted")) (arm (PList) () (EListLit)) (arm (PVar "ds") () (EListLit (ETuple (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") (EVar "ds") (EFieldAccess (EVar "o") "loc")))))) (arm (PCon "OpExactReturn" (PVar "request")) () (EMatch (EApp (EApp (EVar "methodReturnArgs") (EVar "gctx")) (EVar "request")) (arm (PCon "Some" (PVar "ds")) () (EMatch (EVar "ds") (arm (PList) () (EListLit)) (arm PWild () (EListLit (ETuple (EFieldAccess (EVar "request") "mrrIface") (EVar "ds") (EFieldAccess (EVar "request") "mrrLoc")))))) (arm (PCon "None") () (EListLit)))) (arm (PCon "OpProjected") () (EListLit)) (arm (PCon "OpNumLit" PWild) () (EMatch (EFieldAccess (EFieldAccess (EVar "o") "pred") "args") (arm (PList) () (EListLit)) (arm (PVar "ds") () (EListLit (ETuple (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") (EVar "ds") (EFieldAccess (EVar "o") "loc"))))))))
(DTypeSig true "residualBoundPreds" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Mono")))))))))))
(DFunDef false "residualBoundPreds" ((PVar "sx") (PVar "generalizing") (PVar "boundIds") (PVar "iface") (PVar "ds") (PVar "loc")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "boundTyvarIds") (EVar "boundIds")) (EVar "ds"))) (EListLit) (EIf (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "i")) (EApp (EApp (EVar "elem") (EVar "i")) (EVar "boundIds")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "ds")))) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "chosen") (EIf (EVar "generalizing") (EVar "boundIds") (EListLit))) (DoLet false false (PVar "preds") (EApp (EApp (EApp (EApp (EApp (EVar "residualPredsOf") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (EVar "chosen")) (EApp (EVar "reqWalkStart") (ELit LUnit))) (EVar "iface")) (EVar "ds"))) (DoExpr (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "keepBoundResidualPred") (EFieldAccess (EVar "sx") "sxModule")) (EVar "boundIds"))) (EVar "preds")))) (EApp (EVar "__fallthrough__") (ELit LUnit))))))
(DTypeSig false "keepBoundResidualPred" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "keepBoundResidualPred" ((PVar "mctx") (PVar "boundIds") (PTuple (PVar "iface") (PVar "args"))) (EMatch (EApp (EApp (EVar "boundTyvarIds") (EVar "boundIds")) (EVar "args")) (arm (PCon "Some" (PVar "ids")) () (EListLit (ETuple (EVar "iface") (EVar "ids") (EVar "args")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "residualMixedPred") (EVar "mctx")) (EVar "boundIds")) (EVar "iface")) (EVar "args")))))
(DTypeSig false "residualMixedPred" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Mono")))))))))
(DFunDef false "residualMixedPred" ((PVar "mctx") (PVar "boundIds") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EVar "flatMap") (EApp (EVar "declaredOblArgId") (EVar "boundIds"))) (EVar "args"))) (DoLet false false (PVar "declared") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (DoLet false false (PVar "foreign") (ELam ((PVar "i")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "boundIds"))) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "declared"))))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "ids")) (EApp (EApp (EVar "anyList") (EVar "foreign")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EListLit) (EListLit (ETuple (EVar "iface") (EVar "ids") (EVar "args")))))))
(DTypeSig false "residualPredsOf" (TyFun (TyCon "SiteCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))))
(DFunDef false "residualPredsOf" ((PVar "sx") (PVar "chosen") (PVar "walk0") (PVar "iface0") (PVar "args0")) (ELetGroup ((lgb "go" (clause ((PVar "walk") (PVar "iface") (PVar "args")) (EIf (EApp (EVar "not") (EApp (EVar "anyConcreteHead") (EVar "args"))) (EListLit (ETuple (EVar "iface") (EVar "args"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EFieldAccess (EVar "sx") "sxModule")) (EFieldAccess (EVar "sx") "sxSite")) (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EVar "iface")) (EVar "args"))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "next")) () (EApp (EApp (EApp (EApp (EApp (EVar "solvedOnWalk") (EFieldAccess (EVar "sx") "sxModule")) (EVar "next")) (EVar "iface")) (EVar "args")) (ELam (PWild) (EBlock (DoLet false false (PVar "univ") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "residualUnivRef") "value")) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "findMatchingImplReqsU") (EVar "ReadsHead")) (EVar "sx")) (EVar "univ")) (EVar "iface")) (EVar "args")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "unroutedResidual") (EVar "sx")) (EVar "iface")) (EVar "args"))) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "reqs"))) () (EIf (EApp (EVar "not") (EApp (EApp (EApp (EApp (EApp (EVar "residualSelectionStable") (EFieldAccess (EVar "sx") "sxModule")) (EVar "chosen")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "reqToObligation") (EFieldAccess (EVar "sx") "sxModule")) (EVar "subst"))) (EVar "reqs"))) (EVar "iface")) (EVar "args"))) (EListLit (ETuple (EVar "iface") (EVar "args"))) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EApp (EApp (EApp (EVar "go") (EVar "next")) (EApp (EVar "fst") (EVar "r"))) (EApp (EVar "snd") (EVar "r"))))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "reqToObligation") (EFieldAccess (EVar "sx") "sxModule")) (EVar "subst"))) (EVar "reqs")))) (DoExpr (EApp (EApp (EApp (EVar "superCarriedResiduals") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "own")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "e")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EApp (EApp (EApp (EVar "go") (EFieldAccess (EVar "e") "sgWalk")) (EApp (EVar "fst") (EVar "r"))) (EApp (EVar "snd") (EVar "r"))))) (EApp (EApp (EApp (EApp (EApp (EVar "reqObligationsFor") (EVar "ReadsHead")) (EVar "sx")) (EVar "univ")) (EFieldAccess (EVar "e") "sgIface")) (EFieldAccess (EVar "e") "sgArgs"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "superGoalsEntered") (EFieldAccess (EVar "sx") "sxModule")) (EVar "univ")) (EVar "walk")) (EFieldAccess (EVar "sx") "sxSite")) (EVar "own")) (EVar "iface")) (EVar "args"))))))))))))))) (EApp (EVar "__fallthrough__") (ELit LUnit))))))) (EApp (EApp (EApp (EVar "go") (EVar "walk0")) (EVar "iface0")) (EVar "args0"))))
(DTypeSig false "unroutedResidual" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "unroutedResidual" ((PVar "sx") (PVar "iface") (PVar "args")) (EIf (EApp (EApp (EApp (EApp (EVar "implMatchesWithReqsU") (EFieldAccess (EVar "sx") "sxModule")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "residualUnivRef") "value")) (EVar "iface")) (EVar "args")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EFieldAccess (EVar "sx") "sxModule")) (EVar "TRequiresUnrouted")) (EFieldAccess (EVar "sx") "sxSite")) (EApp (EApp (EVar "requiresUnroutedMsg") (EVar "iface")) (EVar "args")))) (DoExpr (EListLit))) (EIf (EApp (EApp (EApp (EVar "residualRefutableNow") (EFieldAccess (EVar "sx") "sxModule")) (EVar "iface")) (EVar "args")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushNoImplError") (EFieldAccess (EVar "sx") "sxModule")) (EFieldAccess (EVar "iface") "irName")) (EFieldAccess (EVar "sx") "sxSite")) (EVar "args"))) (DoExpr (EListLit))) (EIf (EVar "otherwise") (EListLit (ETuple (EVar "iface") (EVar "args"))) (EApp (EVar "__fallthrough__") (ELit LUnit))))))
(DTypeSig false "residualRefutableNow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "residualRefutableNow" ((PVar "mctx") (PVar "iface") (PVar "args")) (EMatch (EApp (EVar "goalHeadCon") (EVar "args")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "hk")) () (EBinOp "&&" (EApp (EVar "monoVectorClosed") (EVar "args")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "ieHeadCandidateExists") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef") "value")) (EVar "iface")) (EVar "hk")))))))
(DTypeSig false "requiresDepthMsg" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String"))))
(DFunDef false "requiresDepthMsg" ((PVar "iface") (PVar "args")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot resolve this constraint: following the `requires` clauses of the matching impls still needed `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "iface") "irName"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "ppPredArgsShared") (EVar "args")))) (ELit (LString "` after "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "requiresNonShrinkingFuel")))) (ELit (LString " steps that did not make the goal smaller, the limit; make the `requires` of the impls in this chain smaller than their heads, or add a direct `impl "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "iface") "irName"))) (ELit (LString " ...` for one of the types in the chain"))))
(DTypeSig false "requiresCycleMsg" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))))
(DFunDef false "requiresCycleMsg" ((PVar "mctx") (PVar "parentIface") (PVar "parentArgs") (PVar "iface") (PVar "args")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot resolve this constraint: the `requires` of ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "requiringImplLabel") (EVar "mctx")) (EVar "parentIface")) (EVar "parentArgs")))) (ELit (LString " asks for `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "iface") "irName"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "ppPredArgsShared") (EVar "args")))) (ELit (LString "`, which this chain of `requires` is already resolving, so it never ends; change that `requires` clause so it does not lead back to a goal it resolves"))))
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
(DTypeSig false "inferredPredLead" (TyFun (TyTuple (TyCon "IfaceRef") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "Int")))
(DFunDef false "inferredPredLead" ((PTuple PWild (PVar "id") PWild)) (EVar "id"))
(DTypeSig true "inferredConstraintIds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "inferredConstraintIds" ((PVar "mctx") (PVar "m") (PVar "boundIds")) (EApp (EVar "dedupI") (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EVar "boundTvarId") (EVar "boundIds"))) (EApp (EApp (EVar "sitesFor") (EVar "m")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodSiteFns") "value"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "monosTvarIds") (EVar "boundIds"))) (EApp (EApp (EVar "sitesFor") (EVar "m")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dictAppFns") "value"))))))
(DTypeSig false "registerInferredFor" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Mono")))) (TyCon "Unit")))))))
(DFunDef false "registerInferredFor" ((PVar "mctx") (PVar "m") (PVar "scope") (PVar "ids") (PVar "vecs")) (EBlock (DoLet false false (PVar "slots") (EApp (EApp (EApp (EApp (EVar "inferredPredicateSlots") (EVar "mctx")) (EVar "m")) (EVar "ids")) (EVar "vecs"))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "slots")) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EApp (EVar "setFunConstraintEntry") (EVar "mctx")) (EVar "m")) (EVar "slots"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerActiveDictVars") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "scope")) (ELit (LInt 0))) (EVar "slots"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerSlotPredGivens") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "scope")) (ELit (LInt 0))) (EVar "slots"))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "promotedRef")) (EBinOp "::" (EVar "m") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "promotedRef") "value")))))))))
(DTypeSig false "inferredPredicateSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Mono")))) (TyApp (TyCon "List") (TyCon "PredicateSlot")))))))
(DFunDef false "inferredPredicateSlots" ((PVar "mctx") (PVar "m") (PVar "ids") (PVar "vecs")) (EBlock (DoLet false false (PVar "pairs") (EApp (EVar "dedupSlotVecs") (EApp (EApp (EVar "flatMap") (EVar "inferredPredicatePair")) (EVar "vecs")))) (DoLet false false (PVar "slots") (EApp (EApp (EVar "map") (EApp (EVar "predicateSlotFromExpanded") (EVar "omEmpty"))) (EVar "pairs"))) (DoLet false false (PVar "buckets") (EApp (EApp (EVar "inferredSlotBuckets") (EApp (EVar "reverse") (EVar "slots"))) (EVar "omEmpty"))) (DoLet false false (PVar "covered") (EApp (EApp (EVar "inferredSlotCoveredIds") (EVar "slots")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferredPredicateSlotsGo") (EVar "mctx")) (EVar "m")) (EVar "ids")) (EVar "buckets")) (EVar "covered")) (EListLit)))))
(DTypeSig false "inferredPredicatePair" (TyFun (TyTuple (TyCon "IfaceRef") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "inferredPredicatePair" ((PTuple (PVar "iface") (PVar "id") (PVar "args"))) (EIf (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString ""))) (EListLit) (EIf (EVar "otherwise") (EListLit (ETuple (ERecordCreate "CSlot" ((fa "csIface" (EVar "iface")) (fa "csId" (EVar "id")))) (EVar "args"))) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "inferredSlotBuckets" (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))))
(DFunDef false "inferredSlotBuckets" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "inferredSlotBuckets" ((PCons (PVar "slot") (PVar "rest")) (PVar "acc")) (EMatch (EFieldAccess (EVar "slot") "psBoundIds") (arm (PList) () (EApp (EApp (EVar "inferredSlotBuckets") (EVar "rest")) (EVar "acc"))) (arm (PCons (PVar "lead") PWild) () (EBlock (DoLet false false (PVar "key") (EApp (EVar "intToString") (EVar "lead"))) (DoLet false false (PVar "bucket") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "acc")))) (DoExpr (EApp (EApp (EVar "inferredSlotBuckets") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (EVar "slot") (EVar "bucket"))) (EVar "acc"))))))))
(DTypeSig false "inferredSlotCoveredIds" (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "inferredSlotCoveredIds" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "inferredSlotCoveredIds" ((PCons (PVar "slot") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "inferredSlotCoveredIds") (EVar "rest")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "intToString")) (EFieldAccess (EVar "slot") "psBoundIds"))) (EVar "acc"))))
(DTypeSig false "inferredPredicateSlotsGo" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyCon "PredicateSlot")))))))))
(DFunDef false "inferredPredicateSlotsGo" ((PVar "mctx") (PVar "m") (PVar "xs0") (PVar "buckets") (PVar "covered") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EApp (EVar "reverse") (EVar "acc"))) (clause ((PCons (PVar "id") (PVar "rest")) (PVar "acc")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "intToString") (EVar "id"))) (EVar "buckets")) (arm (PCon "Some" (PVar "bucket")) () (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "prependPredicateSlots") (EVar "bucket")) (EVar "acc")))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "id"))) (EVar "covered")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "acc")) (EBlock (DoLet false false (PVar "slot") (ERecordCreate "PredicateSlot" ((fa "psIface" (EApp (EApp (EApp (EVar "ifaceForInferredId") (EVar "mctx")) (EVar "m")) (EVar "id"))) (fa "psArgs" (EVar "PSArgsUnknown")) (fa "psBoundIds" (EListLit (EVar "id")))))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (EVar "slot") (EVar "acc"))))))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "acc0"))))
(DTypeSig false "prependPredicateSlots" (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyCon "PredicateSlot")))))
(DFunDef false "prependPredicateSlots" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "prependPredicateSlots" ((PCons (PVar "slot") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "prependPredicateSlots") (EVar "rest")) (EBinOp "::" (EVar "slot") (EVar "acc"))))
(DTypeSig true "ifaceForInferredId" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "IfaceRef")))))
(DFunDef false "ifaceForInferredId" ((PVar "mctx") (PVar "m") (PVar "id")) (EBlock (DoLet false false (PVar "direct") (EApp (EApp (EVar "ifaceForConstraintId") (EVar "mctx")) (EVar "id"))) (DoExpr (EIf (EBinOp "/=" (EFieldAccess (EVar "direct") "irName") (ELit (LString ""))) (EVar "direct") (EMatch (EApp (EApp (EApp (EVar "lookupSchemeIface") (EVar "m")) (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeObligationsRef") "value")) (arm (PCon "Some" (PVar "ir")) () (EVar "ir")) (arm (PCon "None") () (EApp (EApp (EVar "ifaceFromDictApps") (EVar "id")) (EApp (EApp (EVar "dictAppsSince") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EApp (EApp (EVar "currentModuleMarks") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit)) "mGoals")))))))))
(DTypeSig false "lookupSchemeIface" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "VecObl")))) (TyApp (TyCon "Option") (TyCon "IfaceRef"))))))
(DFunDef false "lookupSchemeIface" ((PVar "m") (PVar "id") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PTuple (PTuple (PVar "m2") PWild) (PVar "obs")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "m") (EVar "m2")) (EMatch (EApp (EApp (EVar "lookupIfaceById") (EVar "id")) (EVar "obs")) (arm (PCon "Some" (PVar "iface")) () (EApp (EVar "Some") (EVar "iface"))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest")))) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "__fallthrough__") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "lookupIfaceById" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyApp (TyCon "Option") (TyCon "IfaceRef")))))
(DFunDef false "lookupIfaceById" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupIfaceById" ((PVar "id") (PCons (PVar "o") (PVar "rest"))) (EIf (EApp (EApp (EVar "containsI") (EVar "id")) (EFieldAccess (EVar "o") "voIds")) (EApp (EVar "Some") (EFieldAccess (EVar "o") "voIface")) (EIf (EVar "otherwise") (EApp (EApp (EVar "lookupIfaceById") (EVar "id")) (EVar "rest")) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "ifaceFromDictApps" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PendingDictApp")) (TyCon "IfaceRef"))))
(DFunDef false "ifaceFromDictApps" (PWild (PList)) (EVar "ifaceRefNone"))
(DFunDef false "ifaceFromDictApps" ((PVar "id") (PCons (PVar "app") (PVar "rest"))) (EMatch (EApp (EApp (EApp (EVar "ifaceAtMonoId") (EVar "id")) (EFieldAccess (EVar "app") "pdaMonos")) (EFieldAccess (EVar "app") "pdaIfaces")) (arm (PCon "Some" (PVar "ir")) () (EVar "ir")) (arm (PCon "None") () (EApp (EApp (EVar "ifaceFromDictApps") (EVar "id")) (EVar "rest")))))
(DTypeSig false "ifaceAtMonoId" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "IfaceRef")) (TyApp (TyCon "Option") (TyCon "IfaceRef"))))))
(DFunDef false "ifaceAtMonoId" (PWild (PList) PWild) (EVar "None"))
(DFunDef false "ifaceAtMonoId" (PWild PWild (PList)) (EVar "None"))
(DFunDef false "ifaceAtMonoId" ((PVar "id") (PCons (PVar "m") (PVar "ms")) (PCons (PVar "i") (PVar "is"))) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TVar" (PVar "cell")) () (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "tyvarId") (EVar "cell")) (EVar "id")) (EBinOp "/=" (EFieldAccess (EVar "i") "irName") (ELit (LString "")))) (EApp (EVar "Some") (EVar "i")) (EApp (EApp (EApp (EVar "ifaceAtMonoId") (EVar "id")) (EVar "ms")) (EVar "is")))) (arm PWild () (EApp (EApp (EApp (EVar "ifaceAtMonoId") (EVar "id")) (EVar "ms")) (EVar "is")))))
(DTypeSig false "ifaceForConstraintId" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyCon "IfaceRef"))))
(DFunDef false "ifaceForConstraintId" ((PVar "mctx") (PVar "id")) (EApp (EApp (EVar "ifaceForConstraintIdGo") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls") "items") "value")))
(DTypeSig false "ifaceForConstraintIdGo" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "IfaceRef"))))
(DFunDef false "ifaceForConstraintIdGo" (PWild (PList)) (EVar "ifaceRefNone"))
(DFunDef false "ifaceForConstraintIdGo" ((PVar "id") (PCons (PVar "o") (PVar "rest"))) (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpMethodOcc" PWild PWild (PVar "occ") PWild) () (EMatch (EApp (EVar "normalize") (EVar "occ")) (arm (PCon "TVar" (PVar "cell")) () (EIf (EBinOp "==" (EApp (EVar "tyvarId") (EVar "cell")) (EVar "id")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") (EApp (EApp (EVar "ifaceForConstraintIdGo") (EVar "id")) (EVar "rest")))) (arm PWild () (EApp (EApp (EVar "ifaceForConstraintIdGo") (EVar "id")) (EVar "rest"))))) (arm (PCon "OpExactReturn" (PVar "request")) () (EMatch (EApp (EVar "normalize") (EFieldAccess (EVar "request") "mrrOccurrence")) (arm (PCon "TVar" (PVar "cell")) () (EIf (EBinOp "==" (EApp (EVar "tyvarId") (EVar "cell")) (EVar "id")) (EFieldAccess (EVar "request") "mrrIface") (EApp (EApp (EVar "ifaceForConstraintIdGo") (EVar "id")) (EVar "rest")))) (arm PWild () (EApp (EApp (EVar "ifaceForConstraintIdGo") (EVar "id")) (EVar "rest"))))) (arm (PCon "OpProjected") () (EApp (EApp (EVar "ifaceForConstraintIdGo") (EVar "id")) (EVar "rest"))) (arm (PCon "OpNumLit" (PVar "occ")) () (EMatch (EApp (EVar "normalize") (EVar "occ")) (arm (PCon "TVar" (PVar "cell")) () (EIf (EBinOp "==" (EApp (EVar "tyvarId") (EVar "cell")) (EVar "id")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") (EApp (EApp (EVar "ifaceForConstraintIdGo") (EVar "id")) (EVar "rest")))) (arm PWild () (EApp (EApp (EVar "ifaceForConstraintIdGo") (EVar "id")) (EVar "rest")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "HeadScope" true) (mem "HeadUse" true) (mem "SigVars" false) (mem "Provenance" true) (mem "PredicateSlotArgs" true) (mem "OblProjection" true) (mem "NumericPredicateTraceStage" true) (mem "NumBoundaryDisposition" true) (mem "MethodReturnTraceStage" true) (mem "GoalReach" true) (mem "GivenProvenance" true) (mem "GivenMatch" true) (mem "CDeclaredPrefix" true) (mem "BuiltinClass" true) (mem "ArmedGuard" true) (mem "CSlot" true) (mem "JoinContext" true) (mem "LocalAbs" true) (mem "NumGuard" true) (mem "Predicate" true) (mem "PredicateSlot" true) (mem "ReqStep" true) (mem "SiteCtx" true) (mem "SuperGoalEntry" true) (mem "UObligation" true) (mem "ClassEnv" false) (mem "FunSlotTable" false) (mem "funSlotRowsNamed" false) (mem "funSlotTableAfterModule" false) (mem "ModulePassRows" true) (mem "predicateSlotIndexDeduped" false) (mem "predicateSlotIndexFront" false) (mem "predicateSlotIndexInsert" false) (mem "predicateSlotIndexKept" false) (mem "predicateSlotIndexMap" false) (mem "predicateSlotIndexOf" false) (mem "predicateSlotIndexOwn" false) (mem "predicateSlotIndexOwnRows" false) (mem "predicateSlotRowWithoutArgs" false) (mem "PredicateSlotSeed" true) (mem "predicateSlotSeed" false) (mem "predicateSlotsWithoutArgs" false) (mem "ConstraintReg" false) (mem "DeclaringBinder" false) (mem "DynCtx" false) (mem "dynFor" false) (mem "GoalWindow" false) (mem "GraphCtx" false) (mem "ImplRow" false) (mem "ImplUniverse" false) (mem "MethodReturnRequest" false) (mem "MethodReturnResolution" false) (mem "ModuleCtx" false) (mem "NumBoundary" false) (mem "PendingDictApp" false) (mem "ReqWalk" false) (mem "ScopedImplMethod" false) (mem "ScopedScheme" false) (mem "siteFor" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "allConcreteHeads" false) (mem "anyConcreteHead" false) (mem "anyListM" false) (mem "boundTvarId" false) (mem "boundTyvarIds" false) (mem "cohApply" false) (mem "concreteHeadVarIds" false) (mem "containsI" false) (mem "declaredOblArgId" false) (mem "dedupI" false) (mem "findTvarInMono" false) (mem "headTyconMono" false) (mem "isBareTyvarMono" false) (mem "locEq" false) (mem "matchTyMono" false) (mem "monoArgUnboundIds" false) (mem "monoClosed" false) (mem "monosTvarIds" false) (mem "monoTyvarIds" false) (mem "monoUnboundIds" false) (mem "monoVarCells" false) (mem "monoVectorClosed" false) (mem "schemeIds" false) (mem "sigCellsOf" false) (mem "sigRigidBindings" false) (mem "spineHeadMono" false) (mem "stripTyConstraints" false) (mem "substMono" false) (mem "tconBuiltin" false) (mem "tyvarId" false) (mem "abstractSlotIds" false) (mem "declaredOblArgOk" false) (mem "oblArgKey" false) (mem "unrigidSig" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "ambiguousImplMsg" false) (mem "elselessIfHelp" false) (mem "ordinalWord" false) (mem "qualifiedIfaceLabel" false) (mem "requiresUnroutedMsg" false) (mem "sigVarGoalMsg" false) (mem "undeclaredConstraintMsg" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "callUOblsWindow" false) (mem "renderEvidenceBinder" false) (mem "wWindow" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "builtinIfaceRef" false) (mem "ceMethodTyAt" false) (mem "dispatchTyparams" false) (mem "ieHeadCandidateExists" false) (mem "ieRowOfIface" false) (mem "ieRowTys" false) (mem "methodLevelConstraintVarNames" false) (mem "methodSlotKey" false) (mem "oblIfaceKey" false) (mem "sameIfaceDecl" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "boundaryOwnsOpen" false) (mem "erredDuring" false) (mem "pushAmbiguityAt" false) (mem "pushBoundaryAmbiguity" false) (mem "pushNoImplError" false) (mem "pushTypeErrorHelpFixAt" false) (mem "pushTypeErrorOnceAt" false) (mem "pushTypeErrorOncePerSite" false))))
(DUse false (UseGroup ("types" "tc_scope") ((mem "argDispatchOf" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "lowerOwnedRoot" false) (mem "monoUnboundVarLevels" false) (mem "recordOblAt" false) (mem "unifyIn" false))))
(DUse false (UseGroup ("types" "tc_decls_types") ((mem "fromAstTypeE" false))))
(DUse false (UseGroup ("types" "tc_decls") ((mem "constraintIface" false) (mem "constraintVarNames" false) (mem "methodDictArityOf" false))))
(DUse false (UseGroup ("types" "tc_solve_givens") ((mem "activeDictVarOf" false) (mem "givenAnswers" false) (mem "givenVectorAt" false) (mem "goalGivenAt" false) (mem "predicateSlotKnownSupers" false) (mem "pushGiven" false) (mem "registerActiveDictVars" false) (mem "registerEachActive" false) (mem "registerFunPredGivenSlots" false) (mem "registerPredGiven" false) (mem "registerSlotPredGivens" false))))
(DUse false (UseGroup ("types" "tc_solve_entail") ((mem "goalCandidates" false) (mem "goalHeadCon" false) (mem "goalReach" false) (mem "goalRows" false) (mem "ieSelectRowByIface" false) (mem "noteNumericPredicateTrace" false) (mem "requiresNonShrinkingFuel" false) (mem "reqWalkEnter" false) (mem "reqWalkSeed" false) (mem "reqWalkStart" false) (mem "rowCountsFor" false) (mem "rowHeadMatches" false) (mem "findMatchingImplReqsU" false) (mem "headScopeAt" false) (mem "reportGivenQualifiers" false) (mem "reportHeadQualifiers" false) (mem "reportHeadRowsDiffer" false) (mem "settleGoalQualifiers" false) (mem "implMatchesU" false) (mem "implMatchesWithReqsU" false) (mem "univConcreteBucket" false) (mem "univHeadless" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "answeredOnlyByBindingHead" false) (mem "builtinClassPresent" false) (mem "collectByParam" false) (mem "currentModuleMarks" false) (mem "determinationCandidates" false) (mem "dictAppsSince" false) (mem "enclosingVarIds" false) (mem "goalAnsweredBy" false) (mem "goalDefersOpenWorld" false) (mem "goalsOnVar" false) (mem "goalWindowOf" false) (mem "ifaceRefBare" false) (mem "ifaceRefNone" false) (mem "improvementPool" false) (mem "methodReturnAmbiguousWithoutGiven" false) (mem "methodReturnArgs" false) (mem "methodReturnResolutionValid" false) (mem "methodReturnWanted" false) (mem "noteMethodReturnTrace" false) (mem "noteWalkGoalDischarged" false) (mem "occurrenceDispatchMonos" false) (mem "outerRigidIds" false) (mem "predicateSlotKnownArgs" false) (mem "pushLocalDictApp" false) (mem "reqToObligation" false) (mem "residualSelectionStable" false) (mem "rigidHeadInstanceContext" false) (mem "sitesFor" false) (mem "solvedOnWalk" false) (mem "solveExactReturnOnce" false) (mem "superGoalClosure" false) (mem "uOblArgs" false) (mem "walkDispatch" false) (mem "walkGoalDischarged" false))))
(DUse false (UseGroup ("types" "solver_contract") ((mem "SolverOutcome" true) (mem "SolverFailure" true) (mem "ClassPredicate" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true) (mem "Require" true) (mem "Super" true) (mem "Ty" true) (mem "implMethodName" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "SolverEvidence" true) (mem "PrerequisiteEvidence" true) (mem "ScopeId" true))))
(DUse false (UseGroup ("types" "repr") ((mem "Tyvar" true) (mem "IfaceRef" true) (mem "Mono" true) (mem "Scheme" true) (mem "VecObl" true) (mem "normalize" false) (mem "ppMonosShared" false) (mem "ppPredArgsShared" false) (mem "ppTyAtom" false))))
(DUse false (UseGroup ("map") ((mem "Map" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omDelete" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omMapValues" false) (mem "omSize" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "contains" false) (mem "dedupBy" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "lenKey" false) (mem "listLen" false))))
(DUse false (UseGroup ("list") ((mem "indexed" false) (mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("types" "registry") ((mem "regKeyOfTab" false) (mem "regKeyRender" false))))
(DUse false (UseGroup ("types" "superclass") ((mem "superClosure" false))))
(DUse false (UseAlias ("types" "scopes") "Scopes"))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "predicateSlotView" (TyFun (TyCon "PredicateSlot") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "predicateSlotView" ((PVar "s")) (EMatch (EFieldAccess (EVar "s") "psBoundIds") (arm (PList) () (ETuple (ERecordCreate "CSlot" ((fa "csIface" (EFieldAccess (EVar "s") "psIface")) (fa "csId" (ELit (LInt 0))))) (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EVar "s") "psArgs")))) (arm (PCons (PVar "id") PWild) () (ETuple (ERecordCreate "CSlot" ((fa "csIface" (EFieldAccess (EVar "s") "psIface")) (fa "csId" (EVar "id")))) (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EVar "s") "psArgs"))))))
(DTypeSig true "predicateSlotTableWithoutArgs" (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))))
(DFunDef false "predicateSlotTableWithoutArgs" ((PVar "entries")) (EApp (EApp (EMethodRef "map") (EVar "predicateSlotRowWithoutArgs")) (EVar "entries")))
(DTypeSig false "oblAsTuple" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "oblAsTuple" ((PVar "gctx") (PVar "o")) (ETuple (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o")) (EFieldAccess (EVar "o") "loc")))
(DTypeSig true "callOblsWindow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "callOblsWindow" ((PVar "mctx") (PVar "mark")) (EApp (EApp (EMethodRef "map") (EApp (EVar "oblAsTuple") (EFieldAccess (EVar "mctx") "mcGraph"))) (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EVar "mark"))))
(DTypeSig false "numericPredicateTraceOn" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Unit") (TyCon "Bool"))))
(DFunDef false "numericPredicateTraceOn" ((PVar "gctx") PWild) (EMatch (EFieldAccess (EVar "gctx") "trace") (arm (PCon "Some" (PVar "sink")) () (EFieldAccess (EVar "sink") "tsNumericPredicateEnabled")) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "reqWalkReported" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ReqStep") (TyApp (TyCon "Option") (TyCon "ReqWalk"))))))
(DFunDef false "reqWalkReported" ((PVar "_mctx") PWild (PCon "ReqOn" (PVar "walk"))) (EApp (EVar "Some") (EVar "walk")))
(DFunDef false "reqWalkReported" ((PVar "mctx") (PVar "loc") (PCon "ReqCycle" (PVar "parentIface") (PVar "parentArgs") (PVar "iface") (PVar "args"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TRequiresCycle")) (EVar "loc")) (EApp (EApp (EApp (EApp (EApp (EVar "requiresCycleMsg") (EVar "mctx")) (EVar "parentIface")) (EVar "parentArgs")) (EVar "iface")) (EVar "args")))) (DoExpr (EVar "None"))))
(DFunDef false "reqWalkReported" ((PVar "mctx") (PVar "loc") (PCon "ReqDeep" (PVar "iface") (PVar "args"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TRequiresDepth")) (EVar "loc")) (EApp (EApp (EVar "requiresDepthMsg") (EVar "iface")) (EVar "args")))) (DoExpr (EVar "None"))))
(DTypeSig true "registerLocalAbs" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Scheme") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit"))))))))
(DFunDef false "registerLocalAbs" ((PVar "mctx") (PVar "name") (PVar "lscope") (PVar "sch") (PVar "oblN0") (PVar "callN0")) (EBlock (DoLet false false (PVar "boundIds") (EApp (EVar "schemeIds") (EVar "sch"))) (DoLet false false (PVar "slots") (EIf (EApp (EVar "isEmptyL") (EVar "boundIds")) (EListLit) (EApp (EApp (EApp (EApp (EApp (EVar "localAbsSlots") (EVar "mctx")) (EVar "name")) (EVar "boundIds")) (EVar "oblN0")) (EVar "callN0")))) (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "localAbs")) (DoLet false false (PVar "recOccs") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "st") "lasRecOccs") "value")))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "st") "lasRecOccs")) (EApp (EApp (EVar "omDelete") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "st") "lasRecOccs") "value")))) (DoExpr (EMatch (EVar "slots") (arm (PList) () (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "st") "lasBinders")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "None")) (EFieldAccess (EFieldAccess (EVar "st") "lasBinders") "value")))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "registerSlotPredGivens") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "lscope")) (ELit (LInt 0))) (EVar "slots"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerActiveDictVars") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "lscope")) (ELit (LInt 0))) (EVar "slots"))) (DoLet false false (PVar "la") (ERecordCreate "LocalAbs" ((fa "laScope" (EVar "lscope")) (fa "laSlots" (EVar "slots")) (fa "laParams" (EApp (EApp (EApp (EApp (EVar "localAbsParams") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "lscope")) (ELit (LInt 0))) (EVar "slots")))))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "st") "lasBinders")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EVar "Some") (EVar "la"))) (EFieldAccess (EFieldAccess (EVar "st") "lasBinders") "value")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "occ")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushLocalDictApp") (EVar "mctx")) (EVar "name")) (EApp (EVar "fst") (EVar "occ"))) (EVar "la")) (EListLit)) (EApp (EVar "snd") (EVar "occ"))))) (EVar "recOccs")))))))))
(DTypeSig false "localAbsSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))))))
(DFunDef false "localAbsSlots" ((PVar "mctx") (PVar "name") (PVar "boundIds") (PVar "oblN0") (PVar "callN0")) (EBlock (DoLet false false (PVar "addedObls") (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "oblN0"))) (DoLet false false (PVar "callObls") (EApp (EApp (EVar "callOblsWindow") (EVar "mctx")) (EVar "callN0"))) (DoLet false false (PVar "preds") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "oblPredOf") (EFieldAccess (EVar "mctx") "mcGraph"))) (EVar "addedObls")) (EApp (EApp (EDictApp "flatMap") (EVar "callPredOf")) (EVar "callObls")))) (DoLet false false (PVar "vecs") (EBinOp "++" (EApp (EApp (EVar "directInferredPreds") (EVar "boundIds")) (EVar "preds")) (EApp (EApp (EApp (EVar "residualInferredPreds") (EVar "mctx")) (EVar "boundIds")) (EVar "preds")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "inferredPredicateSlots") (EVar "mctx")) (EVar "name")) (EApp (EVar "dedupI") (EApp (EApp (EMethodRef "map") (EVar "inferredPredLead")) (EVar "vecs")))) (EVar "vecs")))))
(DTypeSig false "localAbsParams" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "localAbsParams" ((PVar "_gctx") PWild PWild (PList)) (EListLit))
(DFunDef false "localAbsParams" ((PVar "gctx") (PVar "lscope") (PVar "i") (PCons PWild (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "renderEvidenceBinder") (EVar "gctx")) (EApp (EApp (EVar "Scopes.binderAt") (EVar "lscope")) (EVar "i"))) (EApp (EApp (EApp (EApp (EVar "localAbsParams") (EVar "gctx")) (EVar "lscope")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig true "dedupPredicateSlotsTable" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "dedupPredicateSlotsTable" ((PVar "mctx") PWild) (EBlock (DoLet false false (PVar "idx") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsIdxRef") "value")) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsRef")) (EApp (EApp (EApp (EVar "dedupRows") (EApp (EVar "predicateSlotIndexFront") (EVar "idx"))) (EApp (EVar "predicateSlotIndexKept") (EVar "idx"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsRef") "value")))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsIdxRef")) (EApp (EApp (EVar "predicateSlotIndexMap") (EVar "dedupPredicateSlots")) (EVar "idx"))))))
(DTypeSig false "dedupRows" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))))))
(DFunDef false "dedupRows" (PWild PWild (PList)) (EListLit))
(DFunDef false "dedupRows" ((PVar "front") (PVar "kept") (PCons (PVar "e") (PVar "rest"))) (EIf (EBinOp ">" (EVar "front") (ELit (LInt 0))) (EBinOp "::" (EApp (EVar "dedupPredicateSlotEntry") (EVar "e")) (EApp (EApp (EApp (EVar "dedupRows") (EBinOp "-" (EVar "front") (ELit (LInt 1)))) (EVar "kept")) (EVar "rest"))) (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "kept")) (ELit (LInt 0))) (EBinOp "::" (EVar "e") (EVar "rest")) (EIf (EVar "otherwise") (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "r"))) (EVar "kept")) (EApp (EVar "dedupPredicateSlotEntry") (EVar "r")) (EVar "r")))) (EBinOp "::" (EVar "e") (EVar "rest"))) (EApp (EVar "__fallthrough__") (ELit LUnit))))))
(DTypeSig true "setFunPredicateSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyCon "Unit"))))
(DFunDef false "setFunPredicateSlots" ((PVar "mctx") (PVar "table")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsRef")) (EVar "table"))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsIdxRef")) (EApp (EVar "predicateSlotIndexOf") (EVar "table"))))))
(DTypeSig true "setModulePredicateSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "FunSlotTable") (TyCon "Unit"))))))
(DFunDef false "setModulePredicateSlots" ((PVar "mctx") (PVar "own") (PVar "masked") (PVar "base")) (EBlock (DoLet false false (PVar "seed") (EApp (EApp (EApp (EVar "predicateSlotSeed") (EVar "own")) (EVar "masked")) (EVar "base"))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsRef")) (EFieldAccess (EVar "seed") "pssRows"))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsIdxRef")) (EFieldAccess (EVar "seed") "pssIndex")))))
(DTypeSig true "funSlotTableAfterPass" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "FunSlotTable") (TyCon "FunSlotTable")))))
(DFunDef false "funSlotTableAfterPass" ((PVar "mctx") (PVar "declared") (PVar "base")) (EBlock (DoLet false false (PVar "idx") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsIdxRef") "value")) (DoLet false false (PVar "own") (EApp (EVar "predicateSlotIndexOwnRows") (EVar "idx"))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "stripFront") (EVar "own")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsRef") "value"))) (DoLet false false (PVar "restored") (EApp (EApp (EVar "funSlotRowsNamed") (EVar "declared")) (EVar "base"))) (DoExpr (EApp (EApp (EVar "funSlotTableAfterModule") (ERecordCreate "ModulePassRows" ((fa "mprRows" (EIf (EApp (EVar "isEmptyL") (EVar "restored")) (EVar "rows") (EBinOp "++" (EVar "rows") (EVar "restored")))) (fa "mprFresh" (EVar "own")) (fa "mprWritten" (EApp (EApp (EVar "omMapValues") (EVar "predicateSlotsWithoutArgs")) (EApp (EVar "predicateSlotIndexDeduped") (EVar "idx")))) (fa "mprOwnNames" (EApp (EVar "predicateSlotIndexOwn") (EVar "idx"))) (fa "mprKept" (EVar "declared"))))) (EVar "base")))))
(DTypeSig false "stripFront" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))))
(DFunDef false "stripFront" (PWild (PList)) (EListLit))
(DFunDef false "stripFront" ((PVar "n") (PCons (PVar "e") (PVar "rest"))) (EIf (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "::" (EApp (EVar "predicateSlotRowWithoutArgs") (EVar "e")) (EApp (EApp (EVar "stripFront") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest"))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "e") (EVar "rest")) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "dedupPredicateSlotEntry" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))
(DFunDef false "dedupPredicateSlotEntry" ((PVar "entry")) (EMatch (EApp (EVar "snd") (EVar "entry")) (arm (PList) () (EVar "entry")) (arm (PList PWild) () (EVar "entry")) (arm (PVar "slots") () (ETuple (EApp (EVar "fst") (EVar "entry")) (EApp (EVar "dedupPredicateSlots") (EVar "slots"))))))
(DTypeSig false "dedupPredicateSlots" (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyCon "PredicateSlot"))))
(DFunDef false "dedupPredicateSlots" ((PVar "slots")) (EApp (EApp (EVar "dedupBy") (ELam ((PVar "s")) (EApp (EVar "cslotVecKey") (EApp (EVar "predicateSlotView") (EVar "s"))))) (EVar "slots")))
(DTypeSig false "predicateSlotFromExpanded" (TyFun (TyApp (TyCon "OrdMap") (TyCon "PredicateSlot")) (TyFun (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "PredicateSlot"))))
(DFunDef false "predicateSlotFromExpanded" ((PVar "idx") (PVar "pair")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "cslotVecKey") (EVar "pair"))) (EVar "idx")) (arm (PCon "Some" (PVar "s")) () (EVar "s")) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "slot") (PVar "args")) (EVar "pair")) (DoExpr (ERecordCreate "PredicateSlot" ((fa "psIface" (EFieldAccess (EVar "slot") "csIface")) (fa "psArgs" (EApp (EVar "PSArgsKnown") (EVar "args"))) (fa "psBoundIds" (EApp (EVar "dedupI") (EBinOp "::" (EFieldAccess (EVar "slot") "csId") (EApp (EApp (EDictApp "flatMap") (EVar "monoTyvarIds")) (EVar "args"))))))))))))
(DTypeSig true "dedupSlotVecs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono")))) (TyApp (TyCon "List") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "dedupSlotVecs" ((PVar "xs")) (EApp (EApp (EVar "dedupBy") (EVar "cslotVecKey")) (EVar "xs")))
(DTypeSig false "cslotKey" (TyFun (TyCon "CSlot") (TyCon "String")))
(DFunDef false "cslotKey" ((PVar "s")) (EBinOp "++" (EApp (EVar "lenKey") (EApp (EVar "regKeyRender") (EApp (EVar "regKeyOfTab") (EApp (EVar "oblIfaceKey") (EFieldAccess (EVar "s") "csIface"))))) (EApp (EVar "intToString") (EFieldAccess (EVar "s") "csId"))))
(DTypeSig false "cslotVecKey" (TyFun (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "String")))
(DFunDef false "cslotVecKey" ((PTuple (PVar "s") (PVar "vec"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "cslotKey") (EVar "s")))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EMethodRef "map") (EVar "oblArgKey")) (EVar "vec"))))) (ELit (LString ""))))
(DTypeSig true "ifaceSelfAndSupers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ifaceSelfAndSupers" ((PVar "mctx") (PVar "iface")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EFieldAccess (EFieldAccess (EVar "n") "superIface") "irName"))) (EApp (EApp (EApp (EApp (EVar "superClosure") (ELam ((PVar "ir")) (EApp (EApp (EVar "ifaceSupersOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "superDeclsRef") "value")) (EFieldAccess (EVar "ir") "irName")))) (ELam (PWild PWild PWild) (EApp (EVar "Some") (ELit LUnit)))) (ELam ((PVar "ir") PWild) (EFieldAccess (EVar "ir") "irName"))) (EListLit (ETuple (EApp (EVar "ifaceRefBare") (EVar "iface")) (ELit LUnit))))))
(DTypeSig true "numConstrainedIds" (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "numConstrainedIds" ((PVar "obls")) (EApp (EApp (EDictApp "flatMap") (EVar "numObligIds")) (EVar "obls")))
(DTypeSig true "numObligIds" (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyCon "Int"))))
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
(DFunDef false "goalSatisfiable" ((PVar "mctx") (PVar "rigidIds") (PVar "o") (PVar "args")) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")))) (EApp (EApp (EApp (EApp (EVar "goalGivenAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope"))))
(DTypeSig true "finalizeNumBoundary" (TyFun (TyCon "DynCtx") (TyFun (TyCon "NumBoundary") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "finalizeNumBoundary" ((PVar "dyn") (PVar "boundary")) (EBlock (DoLet false false (PVar "guard") (EApp (EApp (EVar "armNumGuard") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EFieldAccess (EVar "boundary") "nbGuard"))) (DoLet false false (PVar "defaultOwnerPolicy") (EMatch (EFieldAccess (EVar "boundary") "nbDisposition") (arm (PCon "NumBoundaryOwnedMember" (PVar "owner")) () (EApp (EVar "Some") (EVar "owner"))) (arm (PCon "NumBoundaryOwnedGroup" (PVar "owner")) () (EApp (EVar "Some") (EVar "owner"))) (arm (PCon "NumBoundaryOwnedScc" PWild) () (EVar "None")) (arm (PCon "NumBoundaryOwnedMethodBody" (PVar "owner")) () (EApp (EVar "Some") (EVar "owner"))))) (DoLet false false (PVar "ambiguityOwner") (EMatch (EFieldAccess (EVar "boundary") "nbDisposition") (arm (PCon "NumBoundaryOwnedMember" (PVar "owner")) () (EApp (EVar "Some") (EVar "owner"))) (arm (PCon "NumBoundaryOwnedGroup" (PVar "owner")) () (EApp (EVar "Some") (EVar "owner"))) (arm (PCon "NumBoundaryOwnedScc" (PVar "owner")) () (EApp (EVar "Some") (EVar "owner"))) (arm (PCon "NumBoundaryOwnedMethodBody" (PVar "owner")) () (EApp (EVar "Some") (EVar "owner"))))) (DoExpr (EMatch (EFieldAccess (EVar "boundary") "nbDisposition") (arm (PCon "NumBoundaryOwnedMember" (PVar "owner")) () (EMatch (EFieldAccess (EVar "boundary") "nbMembers") (arm (PList (PVar "member")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "defaultAmbiguousNumWith") (EVar "dyn")) (EVar "defaultOwnerPolicy")) (EDictApp "guard")) (EFieldAccess (EVar "boundary") "nbSurvivingIds")) (EFieldAccess (EVar "boundary") "nbDefaultObls")) (EVar "member"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "handOffAbsentNumVars") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "owner")) (EVar "member")) (EFieldAccess (EVar "boundary") "nbDefaultObls"))))) (arm PWild () (EApp (EVar "panic") (ELit (LString "NumBoundaryOwnedMember must carry exactly one member")))))) (arm (PCon "NumBoundaryOwnedGroup" PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "defaultAbsentNumWith") (EVar "dyn")) (EVar "defaultOwnerPolicy")) (EDictApp "guard")) (EFieldAccess (EVar "boundary") "nbSurvivingIds")) (EFieldAccess (EVar "boundary") "nbDefaultObls")) (EFieldAccess (EVar "boundary") "nbMembers"))) (arm (PCon "NumBoundaryOwnedScc" PWild) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "defaultGroupNumWith") (EVar "dyn")) (EVar "defaultOwnerPolicy")) (EDictApp "guard")) (EFieldAccess (EVar "boundary") "nbSurvivingIds")) (EFieldAccess (EVar "boundary") "nbDefaultObls")) (EFieldAccess (EVar "boundary") "nbMembers"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "defaultEachMemberWith") (EVar "dyn")) (EVar "defaultOwnerPolicy")) (EDictApp "guard")) (EFieldAccess (EVar "boundary") "nbSurvivingIds")) (EFieldAccess (EVar "boundary") "nbDefaultObls")) (EFieldAccess (EVar "boundary") "nbMembers"))))) (arm (PCon "NumBoundaryOwnedMethodBody" PWild) () (EMatch (EFieldAccess (EVar "boundary") "nbMembers") (arm (PList PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "defaultBodyLocalNumWith") (EVar "dyn")) (EVar "defaultOwnerPolicy")) (EDictApp "guard")) (EFieldAccess (EVar "boundary") "nbSurvivingIds")) (EFieldAccess (EVar "boundary") "nbDefaultObls"))) (arm PWild () (EApp (EVar "panic") (ELit (LString "NumBoundaryOwnedMethodBody must carry exactly one member")))))))) (DoExpr (EMatch (EVar "ambiguityOwner") (arm (PCon "Some" (PVar "owner")) () (EApp (EApp (EApp (EApp (EApp (EVar "registerAmbiguousConstraintsOwnedBy") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "owner")) (EFieldAccess (EFieldAccess (EVar "boundary") "nbGuard") "ngOuterBelow")) (EFieldAccess (EVar "boundary") "nbAmbiguityObls")) (EFieldAccess (EVar "boundary") "nbMembers"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EUnOp "!" (EFieldAccess (EDictApp "guard") "agWithheld")))))
(DTypeSig false "handOffAbsentNumVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit"))))))
(DFunDef false "handOffAbsentNumVars" ((PVar "mctx") (PVar "owner") (PVar "member") (PVar "obls")) (EBlock (DoLet false false (PVar "inT") (EApp (EVar "monoUnboundIds") (EVar "member"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "id")) (EIf (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "inT")) (ELit LUnit) (EMatch (EApp (EApp (EVar "liveNumVarGo") (EVar "id")) (EVar "obls")) (arm (PCon "Some" (PVar "m")) () (EApp (EApp (EApp (EVar "lowerOwnedRoot") (EVar "mctx")) (EVar "owner")) (EVar "m"))) (arm (PCon "None") () (ELit LUnit)))))) (EApp (EVar "dedupI") (EApp (EVar "numConstrainedIds") (EVar "obls")))))))
(DTypeSig false "defaultAmbiguousNumWith" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "ArmedGuard") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyCon "Mono") (TyCon "Unit"))))))))
(DFunDef false "defaultAmbiguousNumWith" ((PVar "dyn") (PVar "ownerPolicy") (PVar "guard") (PVar "protectedIds") (PVar "obls") (PVar "t")) (EBlock (DoLet false false (PVar "argIds") (EApp (EVar "monoArgUnboundIds") (EVar "t"))) (DoLet false false (PVar "inT") (EApp (EVar "monoUnboundIds") (EVar "t"))) (DoLet false false (PVar "candidates") (EApp (EApp (EVar "unprotectedNumCandidates") (EVar "protectedIds")) (EVar "obls"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "groundNumVarsWith") (EVar "dyn")) (EVar "ownerPolicy")) (EDictApp "guard")) (EVar "obls")) (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EBinOp "&&" (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "inT")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "argIds")))))) (EVar "candidates"))))))
(DTypeSig false "defaultGroupNumWith" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "ArmedGuard") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))))))
(DFunDef false "defaultGroupNumWith" ((PVar "dyn") (PVar "ownerPolicy") (PVar "guard") (PVar "protectedIds") (PVar "obls") (PVar "monos")) (EBlock (DoLet false false (PVar "argIds") (EApp (EApp (EDictApp "flatMap") (EVar "monoArgUnboundIds")) (EVar "monos"))) (DoLet false false (PVar "candidates") (EApp (EApp (EVar "unprotectedNumCandidates") (EVar "protectedIds")) (EVar "obls"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "groundNumVarsWith") (EVar "dyn")) (EVar "ownerPolicy")) (EDictApp "guard")) (EVar "obls")) (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "argIds"))))) (EVar "candidates"))))))
(DTypeSig false "defaultAbsentNumWith" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "ArmedGuard") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))))))
(DFunDef false "defaultAbsentNumWith" ((PVar "dyn") (PVar "ownerPolicy") (PVar "guard") (PVar "protectedIds") (PVar "obls") (PVar "monos")) (EBlock (DoLet false false (PVar "inTypes") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "monos"))) (DoLet false false (PVar "candidates") (EApp (EApp (EVar "unprotectedNumCandidates") (EVar "protectedIds")) (EVar "obls"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "groundNumVarsWith") (EVar "dyn")) (EVar "ownerPolicy")) (EDictApp "guard")) (EVar "obls")) (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "inTypes"))))) (EVar "candidates"))))))
(DTypeSig false "unprotectedNumCandidates" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "unprotectedNumCandidates" ((PVar "protectedIds") (PVar "obls")) (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "id"))) (EVar "protectedIds"))))) (EApp (EVar "dedupI") (EApp (EVar "numConstrainedIds") (EVar "obls")))))
(DTypeSig true "tiedSurvivors" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "NumGuard") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "tiedSurvivors" ((PVar "gctx") (PVar "members") (PVar "guard") (PVar "base")) (EBlock (DoLet false false (PVar "enclosing") (EApp (EApp (EVar "enclosingVarIds") (EFieldAccess (EDictApp "guard") "ngOuterBelow")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "uOblArgs") (EVar "gctx"))) (EFieldAccess (EDictApp "guard") "ngGoals")))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EApp (EApp (EApp (EApp (EVar "connectedTiedIds") (EVar "gctx")) (EVar "enclosing")) (EVar "members")) (EFieldAccess (EDictApp "guard") "ngGoals")))) (EVar "base")))))
(DTypeSig true "memberTiedSurvivors" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyCon "Int") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "memberTiedSurvivors" ((PVar "mctx") (PVar "member") (PVar "addedObls") (PVar "callN0")) (EApp (EApp (EApp (EApp (EVar "tiedSurvivors") (EFieldAccess (EVar "mctx") "mcGraph")) (EListLit (EVar "member"))) (EApp (EApp (EApp (EVar "localNumGuard") (EVar "mctx")) (EVar "addedObls")) (EVar "callN0"))) (EVar "omEmpty")))
(DTypeSig true "localNumGuard" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyCon "Int") (TyCon "NumGuard")))))
(DFunDef false "localNumGuard" ((PVar "mctx") (PVar "addedObls") (PVar "callN0")) (ERecordCreate "NumGuard" ((fa "ngGoals" (EBinOp "++" (EVar "addedObls") (EApp (EApp (EVar "callUOblsWindow") (EVar "mctx")) (EVar "callN0")))) (fa "ngRigidIds" (EVar "omEmpty")) (fa "ngOuterBelow" (EApp (EVar "Some") (EBinOp "+" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1))))))))
(DTypeSig false "connectedTiedIds" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "connectedTiedIds" ((PVar "gctx") (PVar "enclosing") (PVar "members") (PVar "obls")) (EMatch (EBinOp "++" (EVar "enclosing") (EApp (EApp (EDictApp "flatMap") (EVar "monoArgUnboundIds")) (EVar "members"))) (arm (PList) () (EListLit)) (arm (PVar "seedList") () (EBlock (DoLet false false (PVar "seeds") (EApp (EApp (EVar "idSetOf") (EVar "seedList")) (EVar "Tip"))) (DoLet false false (PVar "reached") (EApp (EApp (EApp (EVar "connectedIds") (EVar "gctx")) (EVar "seeds")) (EVar "obls"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EBinOp "&&" (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "reached")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "seeds")))))) (EApp (EVar "dedupI") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "members")))))))))
(DTypeSig false "connectedIds" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))
(DFunDef false "connectedIds" ((PVar "gctx") (PVar "seeds") (PVar "obls")) (EApp (EApp (EVar "connectClosure") (EVar "seeds")) (EApp (EApp (EVar "filterList") (ELam ((PVar "ids")) (EBinOp ">" (EApp (EVar "listLen") (EVar "ids")) (ELit (LInt 1))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "o")) (EApp (EVar "dedupI") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o")))))) (EVar "obls")))))
(DTypeSig false "connectClosure" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "connectClosure" ((PVar "reached") (PVar "vectors")) (EMatch (EApp (EApp (EApp (EApp (EVar "absorbMeeting") (EVar "reached")) (EVar "vectors")) (EListLit)) (EVar "False")) (arm (PTuple (PVar "grown") (PVar "rest") (PCon "True")) () (EApp (EApp (EVar "connectClosure") (EVar "grown")) (EVar "rest"))) (arm (PTuple (PVar "grown") PWild (PCon "False")) () (EVar "grown"))))
(DTypeSig false "absorbMeeting" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Bool") (TyTuple (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "Bool")))))))
(DFunDef false "absorbMeeting" ((PVar "reached") (PList) (PVar "rest") (PVar "grew")) (ETuple (EVar "reached") (EVar "rest") (EVar "grew")))
(DFunDef false "absorbMeeting" ((PVar "reached") (PCons (PVar "v") (PVar "vs")) (PVar "rest") (PVar "grew")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "reached")))) (EVar "v")) (EApp (EApp (EApp (EApp (EVar "absorbMeeting") (EApp (EApp (EVar "idSetOf") (EVar "v")) (EVar "reached"))) (EVar "vs")) (EVar "rest")) (EVar "True")) (EApp (EApp (EApp (EApp (EVar "absorbMeeting") (EVar "reached")) (EVar "vs")) (EBinOp "::" (EVar "v") (EVar "rest"))) (EVar "grew"))))
(DTypeSig false "idSetOf" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "idSetOf" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "idSetOf" ((PCons (PVar "i") (PVar "more")) (PVar "acc")) (EApp (EApp (EVar "idSetOf") (EVar "more")) (EApp (EApp (EApp (EVar "IdMap.set") (EVar "i")) (ELit LUnit)) (EVar "acc"))))
(DTypeSig false "defaultBodyLocalNumWith" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "ArmedGuard") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))))
(DFunDef false "defaultBodyLocalNumWith" ((PVar "dyn") (PVar "ownerPolicy") (PVar "guard") (PVar "protectedIds") (PVar "obls")) (EBlock (DoLet false false (PVar "candidates") (EApp (EApp (EVar "unprotectedNumCandidates") (EVar "protectedIds")) (EVar "obls"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "groundNumVarsWith") (EVar "dyn")) (EVar "ownerPolicy")) (EDictApp "guard")) (EVar "obls")) (EVar "candidates")))))
(DTypeSig false "defaultEachMemberWith" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "ArmedGuard") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))))))
(DFunDef false "defaultEachMemberWith" ((PVar "dyn") (PVar "ownerPolicy") (PVar "guard") (PVar "protectedIds") (PVar "obls") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "m") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "defaultAmbiguousNumWith") (EVar "dyn")) (EVar "ownerPolicy")) (EDictApp "guard")) (EVar "protectedIds")) (EVar "obls")) (EVar "m"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "registerAmbiguousConstraintsOwnedBy" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))))
(DFunDef false "registerAmbiguousConstraintsOwnedBy" ((PVar "mctx") (PVar "owner") (PVar "outerBelow") (PVar "obls") (PVar "monos")) (EBlock (DoLet false false (PVar "dispatchMonos") (EApp (EApp (EDictApp "flatMap") (EVar "oblDispatchMonos")) (EVar "obls"))) (DoLet false false (PVar "anchoredIds") (EApp (EApp (EDictApp "flatMap") (EVar "concreteHeadVarIds")) (EVar "dispatchMonos"))) (DoLet false false (PVar "enclosingIds") (EApp (EApp (EVar "enclosingVarIds") (EVar "outerBelow")) (EVar "dispatchMonos"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "registerAmbiguousGo") (EVar "mctx")) (EVar "obls")) (EVar "owner")) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "monos")) (EVar "enclosingIds"))) (EVar "anchoredIds")))))
(DTypeSig false "oblDispatchMonos" (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyCon "Mono"))))
(DFunDef false "oblDispatchMonos" ((PVar "o")) (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpProjected") () (EListLit)) (arm (PCon "OpMethodOcc" (PVar "typarams") (PVar "mty") (PVar "occ") PWild) () (EApp (EApp (EApp (EApp (EVar "oblDispatchMonosGo") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName")) (EVar "typarams")) (EVar "mty")) (EVar "occ"))) (arm (PCon "OpExactReturn" (PVar "request")) () (EApp (EApp (EApp (EApp (EVar "oblDispatchMonosGo") (EFieldAccess (EFieldAccess (EVar "request") "mrrIface") "irName")) (EFieldAccess (EVar "request") "mrrTyparams")) (EFieldAccess (EVar "request") "mrrType")) (EFieldAccess (EVar "request") "mrrOccurrence"))) (arm (PCon "OpNumLit" PWild) () (EListLit))))
(DTypeSig false "oblDispatchMonosGo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "oblDispatchMonosGo" ((PVar "iface") (PVar "typarams") (PVar "mty") (PVar "occ")) (EIf (EBinOp "==" (EVar "iface") (ELit (LString "Num"))) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "dispatchMonosOf") (EApp (EVar "dispatchTyparams") (EVar "typarams"))) (EVar "mty")) (EVar "occ")) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "registerAmbiguousGo" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "registerAmbiguousGo" ((PVar "mctx") (PVar "xs0") (PVar "groupLevel") (PVar "memberIds") (PVar "anchoredIds")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "o") (PVar "rest"))) (EBlock (DoExpr (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpMethodOcc" (PVar "typarams") (PVar "mty") (PVar "occ") PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerOneAmbiguous") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "typarams")) (EVar "mty")) (EVar "occ")) (EFieldAccess (EVar "o") "loc")) (EFieldAccess (EVar "o") "uoScope")) (EVar "groupLevel")) (EVar "memberIds")) (EVar "anchoredIds"))) (arm (PCon "OpExactReturn" (PVar "request")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerOneAmbiguous") (EVar "mctx")) (EFieldAccess (EVar "request") "mrrIface")) (EFieldAccess (EVar "request") "mrrTyparams")) (EFieldAccess (EVar "request") "mrrType")) (EFieldAccess (EVar "request") "mrrOccurrence")) (EFieldAccess (EVar "request") "mrrLoc")) (EFieldAccess (EVar "request") "mrrScope")) (EVar "groupLevel")) (EVar "memberIds")) (EVar "anchoredIds"))) (arm (PCon "OpProjected") () (ELit LUnit)) (arm (PCon "OpNumLit" PWild) () (ELit LUnit)))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "registerOneAmbiguous" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit"))))))))))))
(DFunDef false "registerOneAmbiguous" ((PVar "mctx") (PVar "iface") (PVar "typarams") (PVar "mty") (PVar "occ") (PVar "loc") (PVar "scope") (PVar "groupLevel") (PVar "memberIds") (PVar "anchoredIds")) (EIf (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "Num"))) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerDispatchMonos") (EVar "mctx")) (EVar "iface")) (EApp (EApp (EApp (EVar "dispatchMonosOf") (EApp (EVar "dispatchTyparams") (EVar "typarams"))) (EVar "mty")) (EVar "occ"))) (EVar "loc")) (EVar "scope")) (EVar "groupLevel")) (EVar "memberIds")) (EVar "anchoredIds")) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "registerDispatchMonos" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit"))))))))))
(DFunDef false "registerDispatchMonos" ((PVar "mctx") (PVar "iface") (PVar "xs0") (PVar "loc") (PVar "scope") (PVar "lvl") (PVar "members") (PVar "anchors")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "dm") (PVar "rest"))) (EBlock (DoLet false false (PVar "ambig") (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EBinOp "&&" (EBinOp "&&" (EBinOp "<=" (EApp (EVar "snd") (EVar "p")) (EVar "lvl")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EApp (EVar "fst") (EVar "p"))) (EVar "members")))) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EApp (EVar "fst") (EVar "p"))) (EVar "anchors")))))) (EApp (EVar "monoUnboundVarLevels") (EVar "dm")))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "ambig")) (ELit LUnit) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordOblAt") (EVar "mctx")) (ERecordCreate "Predicate" ((fa "iface" (EVar "iface")) (fa "args" (EListLit (EVar "dm")))))) (ELit (LInt 0))) (EVar "PCallSlot")) (EVar "loc")) (EVar "scope")))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "numDefaultOwnerAllows" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "numDefaultOwnerAllows" ((PCon "None") PWild) (EVar "True"))
(DFunDef false "numDefaultOwnerAllows" ((PCon "Some" (PVar "level")) (PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TVar" (PVar "r")) () (EMatch (EFieldAccess (EVar "r") "value") (arm (PCon "Unbound" PWild (PVar "owner")) () (EBinOp "==" (EVar "owner") (EVar "level"))) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "groundNumVarsWith" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "ArmedGuard") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "groundNumVarsWith" ((PVar "dyn") (PVar "ownerPolicy") (PVar "guard") (PVar "obls") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "id") (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "id"))) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph") "graphRun") "localAbs") "lasQuantified") "value")) (EApp (EVar "go") (EVar "rest")) (EApp (EVar "__fallthrough__") (ELit LUnit)))) (clause ((PCons (PVar "id") (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "liveNumVarGo") (EVar "id")) (EVar "obls")) (arm (PCon "Some" (PVar "m")) () (EIf (EApp (EApp (EVar "numDefaultOwnerAllows") (EVar "ownerPolicy")) (EVar "m")) (EApp (EApp (EApp (EApp (EVar "groundOrWithhold") (EVar "dyn")) (EDictApp "guard")) (EVar "id")) (EVar "m")) (ELit LUnit))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "groundOrWithhold" (TyFun (TyCon "DynCtx") (TyFun (TyCon "ArmedGuard") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "groundOrWithhold" ((PVar "dyn") (PVar "guard") (PVar "id") (PVar "m")) (EIf (EApp (EApp (EApp (EVar "defaultKeepsGoalsSatisfiable") (EFieldAccess (EVar "dyn") "dcModule")) (EDictApp "guard")) (EVar "id")) (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "m")) (EApp (EVar "tconBuiltin") (ELit (LString "Int")))) (EApp (EApp (EVar "setRef") (EFieldAccess (EDictApp "guard") "agWithheld")) (EBinOp "::" (EVar "m") (EUnOp "!" (EFieldAccess (EDictApp "guard") "agWithheld"))))))
(DTypeSig true "liveNumVarGo" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "Option") (TyCon "Mono")))))
(DFunDef false "liveNumVarGo" (PWild (PList)) (EVar "None"))
(DFunDef false "liveNumVarGo" ((PVar "id") (PCons (PVar "o") (PVar "rest"))) (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpMethodOcc" PWild PWild (PVar "occ") PWild) () (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName") (ELit (LString "Num"))) (EMatch (EApp (EApp (EVar "findTvarInMono") (EVar "occ")) (EVar "id")) (arm (PCon "Some" (PVar "m")) () (EApp (EVar "Some") (EVar "m"))) (arm (PCon "None") () (EApp (EApp (EVar "liveNumVarGo") (EVar "id")) (EVar "rest")))) (EApp (EApp (EVar "liveNumVarGo") (EVar "id")) (EVar "rest")))) (arm (PCon "OpExactReturn" (PVar "request")) () (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName") (ELit (LString "Num"))) (EMatch (EApp (EApp (EVar "findTvarInMono") (EFieldAccess (EVar "request") "mrrOccurrence")) (EVar "id")) (arm (PCon "Some" (PVar "m")) () (EApp (EVar "Some") (EVar "m"))) (arm (PCon "None") () (EApp (EApp (EVar "liveNumVarGo") (EVar "id")) (EVar "rest")))) (EApp (EApp (EVar "liveNumVarGo") (EVar "id")) (EVar "rest")))) (arm (PCon "OpProjected") () (EApp (EApp (EVar "liveNumVarGo") (EVar "id")) (EVar "rest"))) (arm (PCon "OpNumLit" (PVar "occ")) () (EMatch (EApp (EApp (EVar "findTvarInMono") (EVar "occ")) (EVar "id")) (arm (PCon "Some" (PVar "m")) () (EApp (EVar "Some") (EVar "m"))) (arm (PCon "None") () (EApp (EApp (EVar "liveNumVarGo") (EVar "id")) (EVar "rest")))))))
(DTypeSig false "ifaceSupersOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Super")))))))
(DFunDef false "ifaceSupersOf" ((PList) PWild) (EVar "None"))
(DFunDef false "ifaceSupersOf" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "target")) (EMatch (EApp (EApp (EVar "ifaceSupersOf") (EListLit (EVar "d"))) (EVar "target")) (arm (PCon "Some" (PVar "r")) () (EApp (EVar "Some") (EVar "r"))) (arm (PCon "None") () (EApp (EApp (EVar "ifaceSupersOf") (EVar "rest")) (EVar "target")))))
(DFunDef false "ifaceSupersOf" ((PCons (PRec "DInterface" ((rf "pub" PWild) (rf "def" PWild) (rf "name" None) (rf "typarams" None) (rf "supers" None) (rf "methods" PWild)) false) (PVar "rest")) (PVar "target")) (EIf (EBinOp "==" (EVar "name") (EVar "target")) (EApp (EVar "Some") (ETuple (EVar "typarams") (EVar "supers"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "ifaceSupersOf") (EVar "rest")) (EVar "target")) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DFunDef false "ifaceSupersOf" ((PCons PWild (PVar "rest")) (PVar "target")) (EApp (EApp (EVar "ifaceSupersOf") (EVar "rest")) (EVar "target")))
(DTypeSig false "bucketRecvMatch" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Require")))) (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "bucketRecvMatch" ((PList) PWild) (EVar "False"))
(DFunDef false "bucketRecvMatch" ((PCons (PTuple (PVar "tys") PWild) (PVar "rest")) (PVar "dm")) (EMatch (EVar "tys") (arm (PCons (PVar "recv") PWild) () (EMatch (EApp (EApp (EVar "matchTyMono") (EVar "recv")) (EVar "dm")) (arm (PCon "Some" PWild) () (EVar "True")) (arm (PCon "None") () (EApp (EApp (EVar "bucketRecvMatch") (EVar "rest")) (EVar "dm"))))) (arm (PList) () (EApp (EApp (EVar "bucketRecvMatch") (EVar "rest")) (EVar "dm")))))
(DTypeSig true "checkCallObligationsU" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "ImplUniverse") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit"))))))
(DFunDef false "checkCallObligationsU" ((PVar "mctx") (PVar "deferNonGround") (PVar "univ") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "o") (PVar "rest"))) (EBlock (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (DoLet false false (PVar "occs") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))) (DoLet false false (PVar "loc") (EFieldAccess (EVar "o") "loc")) (DoExpr (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpExactReturn" (PVar "request")) () (EBlock (DoExpr (EIf (EApp (EApp (EVar "methodReturnAmbiguousWithoutGiven") (EVar "mctx")) (EVar "request")) (EApp (EApp (EApp (EApp (EVar "pushAmbiguityAt") (EVar "mctx")) (EVar "False")) (EVar "loc")) (EApp (EVar "ambiguousImplMsg") (EFieldAccess (EFieldAccess (EVar "request") "mrrIface") "irName"))) (EMatch (EApp (EApp (EVar "methodReturnWanted") (EVar "mctx")) (EVar "request")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EVar "consumeExactReturnOutcome") (EVar "mctx")) (EVar "univ")) (EVar "request")) (EApp (EApp (EVar "solveExactReturnOnce") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "request")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkOneCallObligation") (EVar "mctx")) (EVar "deferNonGround")) (EVar "univ")) (EVar "iface")) (EVar "occs")) (EVar "loc")) (EFieldAccess (EVar "o") "uoScope")))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "noteMethodReturnTrace") (EVar "mctx")) (EVar "MRTChecked")) (EVar "request")) (EVar "None")) (EListLit))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkOneCallObligation") (EVar "mctx")) (EVar "deferNonGround")) (EVar "univ")) (EVar "iface")) (EVar "occs")) (EVar "loc")) (EFieldAccess (EVar "o") "uoScope"))))) (DoExpr (EApp (EApp (EApp (EVar "noteNumericObligationChecked") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")) (EVar "occs"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "consumeExactReturnOutcome" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "MethodReturnRequest") (TyFun (TyCon "MethodReturnResolution") (TyCon "Unit"))))))
(DFunDef false "consumeExactReturnOutcome" ((PVar "mctx") (PVar "univ") (PVar "request") (PVar "resolution")) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "methodReturnResolutionValid") (EVar "mctx")) (EVar "request")) (EVar "resolution"))) (EApp (EVar "panic") (ELit (LString "ordinary return solver outcome failed validation"))) (EMatch (EFieldAccess (EVar "resolution") "mrrOutcome") (arm (PCon "Solved" (PCon "GivenEvidence" PWild)) () (EApp (EApp (EApp (EApp (EVar "reportGivenAnswerQualifiers") (EApp (EVar "siteFor") (EVar "mctx"))) (EFieldAccess (EVar "request") "mrrLoc")) (EFieldAccess (EVar "request") "mrrScope")) (EFieldAccess (EFieldAccess (EVar "resolution") "mrrWanted") "predicate"))) (arm (PCon "Solved" (PCon "InstanceEvidence" PWild PWild (PVar "prerequisites") PWild)) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "reportSelectedHeadRows") (EApp (EVar "siteFor") (EVar "mctx"))) (EFieldAccess (EVar "request") "mrrLoc")) (EFieldAccess (EFieldAccess (EVar "resolution") "mrrWanted") "predicate")) (EFieldAccess (EVar "resolution") "mrrSelectedRow"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkReqObligations") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "univ")) (EApp (EApp (EVar "reqWalkSeed") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "resolution") "mrrWanted") "predicate") "predicateInterface")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "resolution") "mrrWanted") "predicate") "predicateArguments"))) (EFieldAccess (EVar "request") "mrrLoc")) (EFieldAccess (EVar "request") "mrrScope")) (EApp (EApp (EMethodRef "map") (EVar "prerequisiteObligation")) (EVar "prerequisites")))))) (arm (PCon "Solved" (PCon "SuperclassEvidence" PWild PWild)) () (ELit LUnit)) (arm (PCon "Deferred" PWild PWild) () (ELit LUnit)) (arm (PCon "Insoluble" (PVar "wanted") (PCon "MissingInstance")) () (EApp (EApp (EApp (EApp (EVar "pushNoImplError") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "wanted") "predicate") "predicateInterface") "irName")) (EFieldAccess (EVar "request") "mrrLoc")) (EFieldAccess (EFieldAccess (EVar "wanted") "predicate") "predicateArguments"))) (arm (PCon "Insoluble" PWild (PCon "AmbiguousInstances" PWild)) () (EApp (EVar "panic") (ELit (LString "ordinary return solver produced an unrendered ambiguity")))) (arm (PCon "Insoluble" PWild (PCon "ResolutionCycle" PWild)) () (EApp (EVar "panic") (ELit (LString "ordinary return solver produced an unrendered cycle")))))))
(DTypeSig false "reportSelectedHeadRows" (TyFun (TyCon "SiteCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ClassPredicate") (TyFun (TyApp (TyCon "Option") (TyCon "ImplRow")) (TyCon "Unit"))))))
(DFunDef false "reportSelectedHeadRows" ((PVar "_sx") PWild PWild (PCon "None")) (ELit LUnit))
(DFunDef false "reportSelectedHeadRows" ((PVar "sx") (PVar "loc") (PVar "wanted") (PCon "Some" (PVar "row"))) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EFieldAccess (EVar "wanted") "predicateArguments"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "headScopeAt") (EFieldAccess (EVar "sx") "sxModule")) (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "args")) (arm (PCon "HeadRowsDiffer") () (EApp (EApp (EApp (EApp (EVar "reportHeadRowsDiffer") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (EFieldAccess (EVar "wanted") "predicateInterface")) (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "args"))) (arm (PCon "HeadHolds" (PVar "subst")) () (EApp (EApp (EApp (EApp (EApp (EVar "reportHeadQualifiers") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (EFieldAccess (EVar "wanted") "predicateInterface")) (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "subst")) (EVar "args"))) (arm (PCon "HeadShapeDiffers") () (ELit LUnit))))))
(DTypeSig false "reportGivenAnswerQualifiers" (TyFun (TyCon "SiteCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyFun (TyCon "ClassPredicate") (TyCon "Unit"))))))
(DFunDef false "reportGivenAnswerQualifiers" ((PVar "sx") (PVar "loc") (PVar "scope") (PVar "wanted")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EFieldAccess (EVar "wanted") "predicateArguments"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "givenVectorAt") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EFieldAccess (EVar "wanted") "predicateInterface")) (EVar "args")) (EVar "scope")) (arm (PCon "Some" (PVar "given")) () (EApp (EApp (EApp (EApp (EVar "reportGivenQualifiers") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (EFieldAccess (EVar "wanted") "predicateInterface")) (EVar "given")) (EVar "args"))) (arm (PCon "None") () (ELit LUnit))))))
(DTypeSig true "settleScopeQualifiers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "settleScopeQualifiers" ((PVar "mctx") (PVar "implMark") (PVar "oblMark")) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "settleObligationQualifiers") (EVar "mctx"))) (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "implMark")))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "settleObligationQualifiers") (EVar "mctx"))) (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EVar "oblMark"))))))
(DTypeSig false "settleObligationQualifiers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "UObligation") (TyCon "Unit"))))
(DFunDef false "settleObligationQualifiers" ((PVar "mctx") (PVar "o")) (EApp (EApp (EApp (EApp (EVar "settleGoalQualifiers") (ERecordUpdate (EApp (EVar "siteFor") (EVar "mctx")) ((fa "sxSite" (EFieldAccess (EVar "o") "loc"))))) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))))
(DTypeSig false "prerequisiteObligation" (TyFun (TyCon "PrerequisiteEvidence") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "prerequisiteObligation" ((PVar "prerequisite")) (ETuple (EFieldAccess (EVar "prerequisite") "prerequisiteInterface") (EFieldAccess (EVar "prerequisite") "prerequisiteArguments")))
(DTypeSig false "noteNumericObligationChecked" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))
(DFunDef false "noteNumericObligationChecked" ((PVar "gctx") (PVar "o") (PVar "occs")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "numericPredicateTraceOn") (EVar "gctx")) (ELit LUnit))) (ELit LUnit) (EMatch (ETuple (EFieldAccess (EVar "o") "prov") (EFieldAccess (EVar "o") "oblProj")) (arm (PTuple PWild (PCon "OpNumLit" PWild)) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteNumericPredicateTrace") (EVar "gctx")) (EVar "NPTChecked")) (ERecordCreate "ClassPredicate" ((fa "predicateInterface" (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (fa "predicateArguments" (EFieldAccess (EFieldAccess (EVar "o") "pred") "args"))))) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EVar "o") "loc")) (EVar "None")) (EVar "None")) (EListLit))) (arm (PTuple (PCon "POperator") PWild) () (EBlock (DoLet false false (PVar "predicate") (ERecordCreate "ClassPredicate" ((fa "predicateInterface" (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (fa "predicateArguments" (EVar "occs"))))) (DoExpr (EIf (EApp (EApp (EVar "sameIfaceDecl") (EFieldAccess (EVar "predicate") "predicateInterface")) (EApp (EApp (EVar "builtinIfaceRef") (EVar "gctx")) (EVar "BNum"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteNumericPredicateTrace") (EVar "gctx")) (EVar "NPTChecked")) (EVar "predicate")) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EVar "o") "loc")) (EVar "None")) (EVar "None")) (EListLit)) (ELit LUnit))))) (arm PWild () (ELit LUnit)))))
(DTypeSig false "checkOneCallObligation" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))))
(DFunDef false "checkOneCallObligation" ((PVar "mctx") (PVar "deferNonGround") (PVar "univ") (PVar "iface") (PVar "occs") (PVar "loc") (PVar "scope")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EVar "occs"))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "args")) (ELit LUnit) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "Num"))) (EApp (EApp (EVar "anyListM") (EVar "numUnimplementableHead")) (EVar "args"))) (EApp (EApp (EApp (EApp (EVar "pushNoImplError") (EVar "mctx")) (EFieldAccess (EVar "iface") "irName")) (EVar "loc")) (EVar "args")) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "Num"))) (EApp (EVar "not") (EApp (EApp (EVar "builtinClassPresent") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "BNum")))) (ELit LUnit) (EIf (EApp (EVar "not") (EApp (EVar "allConcreteHeads") (EVar "args"))) (EIf (EVar "deferNonGround") (ELit LUnit) (EApp (EApp (EApp (EApp (EApp (EVar "checkUndeterminedObligations") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope"))) (EMatch (EApp (EApp (EApp (EApp (EVar "oblCallVerdict") (EVar "mctx")) (EVar "univ")) (EVar "iface")) (EVar "args")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PCon "True")) () (EMatch (EApp (EApp (EApp (EApp (EVar "givenVectorAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args")) (EVar "scope")) (arm (PCon "Some" (PVar "given")) () (EApp (EApp (EApp (EApp (EVar "reportGivenQualifiers") (ERecordUpdate (EApp (EVar "siteFor") (EVar "mctx")) ((fa "sxSite" (EVar "loc"))))) (EVar "iface")) (EVar "given")) (EVar "args"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkNestedReqs") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "univ")) (EApp (EVar "reqWalkStart") (ELit LUnit))) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope"))))) (arm (PCon "Some" (PCon "False")) () (EApp (EApp (EApp (EApp (EApp (EVar "checkOneCallObligationNoImpl") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope")))))))))))
(DTypeSig false "checkOneCallObligationNoImpl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))
(DFunDef false "checkOneCallObligationNoImpl" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EIf (EApp (EApp (EApp (EApp (EVar "goalDefersOpenWorld") (EVar "mctx")) (EVar "scope")) (EVar "iface")) (EVar "args")) (ELit LUnit) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "i")) (EApp (EApp (EDictApp "elem") (EVar "i")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "poisonedVars") "value")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (ELit LUnit) (EApp (EApp (EApp (EApp (EVar "reportNumOrNoImpl") (EVar "mctx")) (EFieldAccess (EVar "iface") "irName")) (EVar "args")) (EVar "loc")))))
(DTypeSig false "oblCallVerdict" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Bool")))))))
(DFunDef false "oblCallVerdict" ((PVar "_mctx") (PVar "univ") (PVar "iface") (PList (PVar "a0"))) (EBlock (DoLet false false (PVar "cb") (EApp (EApp (EApp (EVar "univConcreteBucket") (EVar "univ")) (EVar "iface")) (EApp (EVar "headTyconMono") (EVar "a0")))) (DoExpr (EIf (EApp (EApp (EVar "bucketAnyLonger") (EVar "cb")) (ELit (LInt 1))) (EVar "None") (EBlock (DoLet false false (PVar "hb") (EApp (EApp (EVar "univHeadless") (EVar "univ")) (EVar "iface"))) (DoExpr (EIf (EApp (EApp (EVar "bucketAnyLonger") (EVar "hb")) (ELit (LInt 1))) (EVar "None") (EApp (EVar "Some") (EBinOp "||" (EApp (EApp (EVar "bucketRecvMatch") (EVar "cb")) (EVar "a0")) (EApp (EApp (EVar "bucketRecvMatch") (EVar "hb")) (EVar "a0")))))))))))
(DFunDef false "oblCallVerdict" ((PVar "mctx") (PVar "univ") (PVar "iface") (PVar "args")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "implMatchesU") (EVar "mctx")) (EVar "univ")) (EVar "iface")) (EVar "args"))))
(DTypeSig false "bucketAnyLonger" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Require")))) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "bucketAnyLonger" ((PList) PWild) (EVar "False"))
(DFunDef false "bucketAnyLonger" ((PCons (PTuple (PVar "tys") PWild) (PVar "rest")) (PVar "n")) (EBinOp "||" (EBinOp ">" (EApp (EVar "listLen") (EVar "tys")) (EVar "n")) (EApp (EApp (EVar "bucketAnyLonger") (EVar "rest")) (EVar "n"))))
(DTypeSig false "checkUndeterminedObligations" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))
(DFunDef false "checkUndeterminedObligations" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EBlock (DoLet false false (PVar "rigidIds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "undeterminedGoalExempt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope"))) (EApp (EVar "isEmptyL") (EApp (EApp (EVar "sigCellsOf") (EVar "rigidIds")) (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportUndeterminedGoal") (EVar "mctx")) (EVar "rigidIds")) (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EListLit))) (EVar "iface")) (EVar "args")) (EVar "loc")) (ELit LUnit)))))
(DTypeSig false "verdictCandidates" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalWindow") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))) (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))))))))
(DFunDef false "verdictCandidates" ((PVar "mctx") (PVar "window") (PVar "args") (PVar "unifying")) (EMatch (EApp (EApp (EApp (EApp (EVar "determinationCandidates") (EVar "mctx")) (EVar "window")) (EVar "args")) (EVar "unifying")) (arm (PList) () (EApp (EApp (EVar "filterList") (ELam ((PVar "cand")) (EApp (EApp (EVar "rowCountsFor") (EVar "args")) (EApp (EVar "fst") (EVar "cand"))))) (EVar "unifying"))) (arm (PVar "counted") () (EVar "counted"))))
(DTypeSig true "undeterminedGoalExempt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyCon "Bool"))))))
(DFunDef false "undeterminedGoalExempt" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "scope")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "Num"))) (EApp (EVar "monoVectorClosed") (EVar "args"))) (EApp (EApp (EDictApp "any") (ELam ((PVar "i")) (EApp (EApp (EDictApp "elem") (EVar "i")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "poisonedVars") "value")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EApp (EApp (EVar "allList") (EApp (EVar "declaredOblArgOk") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "deferrableVarIds") "value"))))) (EVar "args"))) (EApp (EApp (EVar "allList") (ELam ((PVar "a")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "activeDictVarOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "a")) (EVar "scope"))))) (EVar "args"))) (EApp (EApp (EApp (EApp (EVar "goalGivenAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args")) (EVar "scope"))))
(DTypeSig false "reportUndeterminedGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "GoalWindow") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit"))))))))
(DFunDef false "reportUndeterminedGoal" ((PVar "mctx") (PVar "rigidIds") (PVar "window") (PVar "iface") (PVar "args") (PVar "loc")) (EMatch (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (arm (PList) () (EApp (EApp (EApp (EApp (EVar "reportUndeterminedNoImpl") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "loc"))) (arm (PVar "unifying") () (EMatch (EApp (EApp (EApp (EVar "goalReach") (EVar "mctx")) (EVar "args")) (EApp (EApp (EApp (EApp (EVar "verdictCandidates") (EVar "mctx")) (EVar "window")) (EVar "args")) (EVar "unifying"))) (arm (PCon "ReachMany") () (EApp (EApp (EApp (EApp (EApp (EVar "pushBoundaryAmbiguity") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EVar "loc")) (EApp (EVar "ambiguousImplMsg") (EFieldAccess (EVar "iface") "irName")))) (arm PWild () (ELit LUnit))))))
(DTypeSig true "reportUndeterminedNoImpl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit"))))))
(DFunDef false "reportUndeterminedNoImpl" ((PVar "mctx") (PVar "iface") (PList (PVar "a")) (PVar "loc")) (EApp (EApp (EApp (EApp (EVar "pushNoImplError") (EVar "mctx")) (EApp (EVar "qualifiedIfaceLabel") (EVar "iface"))) (EVar "loc")) (EListLit (EVar "a"))))
(DFunDef false "reportUndeterminedNoImpl" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "loc")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TNoImpl")) (EVar "loc")) (EApp (EApp (EApp (EVar "undeterminedNoImplMsg") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EVar "iface") "irName")) (EVar "args"))))
(DTypeSig true "rejectUndeterminedVectors" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))))
(DFunDef false "rejectUndeterminedVectors" ((PVar "mctx") (PVar "rigidIds") (PVar "liveIds") (PVar "implObls") (PVar "callObls")) (EBlock (DoLet false false (PVar "obls") (EBinOp "++" (EVar "implObls") (EVar "callObls"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "obls")) (EBlock (DoLet false false (PVar "window") (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "obls"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "o")) (EApp (EApp (EApp (EApp (EApp (EVar "undeterminedVectorVerdict") (EVar "mctx")) (EVar "rigidIds")) (EVar "liveIds")) (EVar "window")) (EVar "o")))) (EVar "obls")))) (ELit LUnit)))))
(DTypeSig true "undeterminedVectorVerdict" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "GoalWindow") (TyFun (TyCon "UObligation") (TyCon "Unit")))))))
(DFunDef false "undeterminedVectorVerdict" ((PVar "mctx") (PVar "rigidIds") (PVar "liveIds") (PVar "window") (PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "ids") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (DoLet false false (PVar "isLive") (ELam ((PVar "i")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "liveIds")))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EVar "undeterminedGoalExempt") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")) (ELit LUnit) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "boundaryOwnsOpen") (EVar "mctx")) (EVar "rigidIds")) (EVar "i")))) (EVar "ids")) (EIf (EApp (EApp (EVar "anyList") (EVar "isLive")) (EVar "ids")) (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "quiescentGoalsRef")) (EBinOp "::" (ETuple (EVar "rigidIds") (EVar "window") (EVar "o")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "quiescentGoalsRef") "value"))) (EIf (EApp (EVar "isEmptyL") (EApp (EApp (EVar "sigCellsOf") (EVar "rigidIds")) (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportUndeterminedGoal") (EVar "mctx")) (EVar "rigidIds")) (EVar "window")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "loc")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportMixedGoalAmbiguity") (EVar "mctx")) (EVar "rigidIds")) (EVar "window")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "loc")))) (EIf (EApp (EApp (EVar "anyList") (EVar "isLive")) (EVar "ids")) (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "heldLiveGoalsRef")) (EBinOp "::" (ETuple (EVar "rigidIds") (EVar "window") (EVar "o")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "heldLiveGoalsRef") "value"))) (ELit LUnit)))))))
(DTypeSig true "defaultLiveNumRoots" (TyFun (TyCon "ModuleCtx") (TyCon "Unit")))
(DFunDef false "defaultLiveNumRoots" ((PVar "mctx")) (EBlock (DoLet false false (PVar "g") (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun")) (DoLet false false (PVar "roots") (EFieldAccess (EFieldAccess (EVar "g") "liveNumRoots") "value")) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "roots")) (EBlock (DoLet false false (PVar "guard") (EApp (EApp (EVar "armNumGuard") (EFieldAccess (EVar "mctx") "mcGraph")) (ERecordCreate "NumGuard" ((fa "ngGoals" (EFieldAccess (EFieldAccess (EVar "g") "liveNumGoals") "value")) (fa "ngRigidIds" (EVar "omEmpty")) (fa "ngOuterBelow" (EVar "None")))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TVar" (PVar "cell")) () (EApp (EApp (EApp (EApp (EVar "groundOrWithhold") (EApp (EVar "dynFor") (EVar "mctx"))) (EDictApp "guard")) (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "m"))) (arm PWild () (ELit LUnit))))) (EVar "roots")))) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "g") "liveRoots")) (EListLit))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "g") "liveNumRoots")) (EListLit))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "g") "liveNumGoals")) (EListLit)))))
(DTypeSig false "reportMixedGoalAmbiguity" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "GoalWindow") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit"))))))))
(DFunDef false "reportMixedGoalAmbiguity" ((PVar "mctx") (PVar "rigidIds") (PVar "window") (PVar "iface") (PVar "args") (PVar "loc")) (EBlock (DoLet false false (PVar "unifying") (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "omEmpty")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "goalReach") (EVar "mctx")) (EVar "args")) (EApp (EApp (EApp (EApp (EVar "verdictCandidates") (EVar "mctx")) (EVar "window")) (EVar "args")) (EVar "unifying"))) (arm (PCon "ReachMany") () (EApp (EApp (EApp (EApp (EApp (EVar "pushBoundaryAmbiguity") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EVar "loc")) (EApp (EVar "ambiguousImplMsg") (EFieldAccess (EVar "iface") "irName")))) (arm PWild () (ELit LUnit))))))
(DTypeSig true "prerequisiteOnWalk" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk")))))))
(DFunDef false "prerequisiteOnWalk" ((PVar "mctx") (PVar "walk") (PVar "g")) (EBlock (DoLet false false (PVar "step") (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EFieldAccess (EFieldAccess (EVar "g") "pred") "iface")) (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EFieldAccess (EFieldAccess (EVar "g") "pred") "args")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EVar "mctx")) (EFieldAccess (EVar "g") "loc")) (EVar "step")) (arm (PCon "Some" (PVar "next")) () (EListLit (ETuple (EVar "g") (EVar "next")))) (arm (PCon "None") () (EListLit))))))
(DTypeSig true "rejectWithheldAmbiguity" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit"))))))
(DFunDef false "rejectWithheldAmbiguity" ((PVar "_mctx") PWild (PList) PWild) (ELit LUnit))
(DFunDef false "rejectWithheldAmbiguity" ((PVar "mctx") (PVar "rigidIds") (PVar "withheld") (PVar "obls")) (EMatch (EApp (EApp (EApp (EVar "withheldGoals") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "withheld")) (EVar "obls")) (arm (PList) () (ELit LUnit)) (arm (PVar "held") () (EBlock (DoLet false false (PVar "window") (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "obls"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "o")) (EApp (EApp (EApp (EApp (EVar "withheldVectorVerdict") (EVar "mctx")) (EVar "rigidIds")) (EVar "window")) (EVar "o")))) (EVar "held")))))))
(DTypeSig false "withheldGoals" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "UObligation"))))))
(DFunDef false "withheldGoals" ((PVar "gctx") (PVar "withheld") (PVar "obls")) (EBlock (DoLet false false (PVar "heldIds") (EApp (EApp (EVar "idSetOf") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "withheld"))) (EVar "Tip"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "heldIds")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o")))))) (EVar "obls")))))
(DTypeSig false "withheldVectorVerdict" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "GoalWindow") (TyFun (TyCon "UObligation") (TyCon "Unit"))))))
(DFunDef false "withheldVectorVerdict" ((PVar "mctx") (PVar "rigidIds") (PVar "window") (PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "undeterminedGoalExempt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope"))) (EBlock (DoLet false false (PVar "unifying") (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "goalReach") (EVar "mctx")) (EVar "args")) (EApp (EApp (EApp (EApp (EVar "verdictCandidates") (EVar "mctx")) (EVar "window")) (EVar "args")) (EVar "unifying"))) (arm (PCon "ReachMany") () (EApp (EApp (EApp (EApp (EApp (EVar "pushBoundaryAmbiguity") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EFieldAccess (EVar "o") "loc")) (EApp (EVar "ambiguousImplMsg") (EFieldAccess (EVar "iface") "irName")))) (arm PWild () (ELit LUnit))))) (ELit LUnit)))))
(DTypeSig false "hasVectorArgs" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyCon "Bool"))))
(DFunDef false "hasVectorArgs" ((PVar "gctx") (PVar "o")) (EBinOp ">=" (EApp (EVar "listLen") (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o"))) (ELit (LInt 2))))
(DTypeSig false "undeterminedNoImplMsg" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))
(DFunDef false "undeterminedNoImplMsg" ((PVar "gctx") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "holes") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (ETuple (EApp (EVar "tyvarId") (EVar "c")) (EApp (EVar "TRigid") (ELit (LString "_")))))) (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args")))) (DoLet false false (PVar "shown") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EVar "substMono") (EVar "gctx")) (EVar "holes")) (EListLit)) (EListLit))) (EVar "args"))) (DoLet false false (PVar "positions") (EApp (EVar "indexed") (EVar "args"))) (DoLet false false (PVar "fixed") (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EVar "monoClosed") (EApp (EVar "snd") (EVar "p"))))) (EVar "positions"))) (DoLet false false (PVar "open") (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EVar "monoClosed") (EApp (EVar "snd") (EVar "p")))))) (EVar "positions"))) (DoLet false false (PVar "head") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no impl of ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " for "))) (EApp (EVar "$core.display") (EApp (EVar "ppPredArgsShared") (EVar "shown")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "fixed")) (EApp (EApp (EVar "allList") (ELam ((PVar "p")) (EApp (EVar "isBareTyvarMono") (EApp (EVar "snd") (EVar "p"))))) (EVar "open"))) (EBlock (DoLet false false (PVar "has") (EApp (EApp (EVar "join") (ELit (LString " and "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "ppMonosShared") (EListLit (EApp (EVar "snd") (EVar "p")))))) (ELit (LString "` in its "))) (EApp (EVar "$core.display") (EApp (EVar "ordinalWord") (EApp (EVar "fst") (EVar "p"))))) (ELit (LString " position"))))) (EVar "fixed")))) (DoLet false false (PVar "free") (EApp (EApp (EVar "join") (ELit (LString " and "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EVar "ordinalWord") (EApp (EVar "fst") (EVar "p"))))) (EVar "open")))) (DoLet false false (PVar "noun") (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "open")) (ELit (LInt 1))) (ELit (LString "position")) (ELit (LString "positions")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "; no impl of `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` has "))) (EApp (EVar "$core.display") (EVar "has"))) (ELit (LString ", so no type for the "))) (EApp (EVar "$core.display") (EVar "free"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "noun"))) (ELit (LString " can satisfy it"))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "; no impl of `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` has that shape, so no type for `_` can satisfy it")))))))
(DTypeSig true "checkSigVarGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DeclaringBinder") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))))
(DFunDef false "checkSigVarGoals" ((PVar "mctx") (PVar "binder") (PVar "sigIds") (PVar "sigTvMaps") (PVar "obls")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "sigIds")) (ELit (LInt 0))) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EVar "each") (ELam ((PVar "o")) (EApp (EApp (EApp (EApp (EApp (EVar "checkSigVarGoal") (EVar "mctx")) (EVar "binder")) (EVar "sigIds")) (EVar "sigTvMaps")) (EVar "o")))) (EVar "obls")) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "checkSigVarGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DeclaringBinder") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyFun (TyCon "UObligation") (TyCon "Unit")))))))
(DFunDef false "checkSigVarGoal" ((PVar "mctx") (PVar "binder") (PVar "sigIds") (PVar "sigTvMaps") (PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "cells") (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args"))) (DoExpr (EMatch (EApp (EApp (EVar "sigCellsOf") (EVar "sigIds")) (EVar "cells")) (arm (PList) () (ELit LUnit)) (arm (PVar "own") () (EBlock (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (DoLet false false (PVar "rows") (EApp (EApp (EVar "filterList") (EApp (EVar "ieRowOfIface") (EVar "iface"))) (EApp (EApp (EVar "improvementPool") (EVar "mctx")) (EVar "args")))) (DoLet false false (PVar "rigidArgs") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "sigRigidBindings") (EVar "sigIds")) (EVar "cells"))) (EListLit)) (EListLit))) (EVar "args"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "rowHeadMatches") (EVar "mctx")) (EVar "args"))) (EVar "rows")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "rowHeadMatches") (EVar "mctx")) (EVar "rigidArgs"))) (EVar "rows")))) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "goalGivenAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TMissingConstraint")) (EFieldAccess (EVar "o") "loc")) (EApp (EApp (EApp (EApp (EApp (EVar "sigVarGoalMsg") (EVar "binder")) (EVar "sigTvMaps")) (EApp (EApp (EMethodRef "map") (EVar "tyvarId")) (EVar "own"))) (EVar "iface")) (EVar "args")))) (DoLet false false (PVar "ownIds") (EApp (EApp (EMethodRef "map") (EVar "tyvarId")) (EVar "own"))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "poisonedVars")) (EBinOp "++" (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "ownIds"))))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "poisonedVars") "value"))))) (ELit LUnit)))))))))
(DTypeSig false "checkNestedReqs" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))))
(DFunDef false "checkNestedReqs" ((PVar "sx") (PVar "univ") (PVar "walk") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EFieldAccess (EVar "sx") "sxModule")) (EVar "loc")) (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EVar "iface")) (EVar "args"))) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "next")) ((GBool (EApp (EApp (EApp (EVar "walkGoalDischarged") (EVar "next")) (EVar "iface")) (EVar "args")))) (ELit LUnit)) (arm (PCon "Some" (PVar "next")) () (EBlock (DoLet false false (PTuple (PVar "erred") PWild) (EApp (EApp (EVar "erredDuring") (EFieldAccess (EVar "sx") "sxModule")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkEnteredReqs") (EVar "sx")) (EVar "univ")) (EVar "next")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkEnteredReqs") (EVar "sx")) (EVar "univ")) (EFieldAccess (EVar "e") "sgWalk")) (EFieldAccess (EVar "e") "sgIface")) (EFieldAccess (EVar "e") "sgArgs")) (EVar "loc")) (EVar "scope")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "superGoalsEntered") (EFieldAccess (EVar "sx") "sxModule")) (EVar "univ")) (EVar "walk")) (EVar "loc")) (EListLit)) (EVar "iface")) (EVar "args")))))))) (DoExpr (EIf (EVar "erred") (ELit LUnit) (EApp (EApp (EApp (EVar "noteWalkGoalDischarged") (EVar "next")) (EVar "iface")) (EVar "args"))))))))
(DTypeSig false "superGoalsEntered" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "SuperGoalEntry"))))))))))
(DFunDef false "superGoalsEntered" ((PVar "mctx") (PVar "univ") (PVar "walk") (PVar "loc") (PVar "answered") (PVar "iface") (PVar "args")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "sg")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "superGoalEntered") (EVar "mctx")) (EVar "univ")) (EVar "walk")) (EVar "loc")) (EVar "answered")) (EApp (EVar "fst") (EVar "sg"))) (EApp (EVar "snd") (EVar "sg"))))) (EApp (EApp (EApp (EVar "superGoalClosure") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args"))))
(DTypeSig false "superGoalEntered" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "SuperGoalEntry"))))))))))
(DFunDef false "superGoalEntered" ((PVar "mctx") (PVar "univ") (PVar "walk") (PVar "loc") (PVar "answered") (PVar "sup") (PVar "supArgs")) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "implMatchesU") (EVar "mctx")) (EVar "univ")) (EVar "sup")) (EVar "supArgs"))) (EListLit) (EIf (EApp (EApp (EApp (EApp (EVar "goalAnsweredBy") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "answered")) (EVar "sup")) (EVar "supArgs")) (EListLit) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EVar "mctx")) (EVar "loc")) (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EVar "sup")) (EVar "supArgs"))) (arm (PCon "Some" (PVar "next")) () (EListLit (ERecordCreate "SuperGoalEntry" ((fa "sgWalk" (EVar "next")) (fa "sgIface" (EVar "sup")) (fa "sgArgs" (EVar "supArgs")))))) (arm (PCon "None") () (EListLit))) (EApp (EVar "__fallthrough__") (ELit LUnit))))))
(DTypeSig false "superCarriedResiduals" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "superCarriedResiduals" ((PVar "gctx") (PVar "own") (PVar "carried")) (EBinOp "++" (EVar "own") (EApp (EApp (EVar "filterList") (ELam ((PVar "g")) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "goalAnsweredBy") (EVar "gctx")) (EVar "own")) (EApp (EVar "fst") (EVar "g"))) (EApp (EVar "snd") (EVar "g")))))) (EVar "carried"))))
(DTypeSig false "checkEnteredReqs" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))))
(DFunDef false "checkEnteredReqs" ((PVar "sx") (PVar "univ") (PVar "walk") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EBlock (DoLet false false (PVar "sx") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (DoLet false false (PVar "reqs") (EApp (EApp (EApp (EApp (EApp (EVar "reqObligationsFor") (EVar "JudgesHead")) (EVar "sx")) (EVar "univ")) (EVar "iface")) (EVar "args"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkReqObligations") (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "loc")) (EVar "scope")) (EVar "reqs")))))
(DTypeSig false "reqObligationsFor" (TyFun (TyCon "HeadUse") (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))))
(DFunDef false "reqObligationsFor" ((PVar "use") (PVar "sx") (PVar "univ") (PVar "iface") (PVar "args")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "findMatchingImplReqsU") (EVar "use")) (EVar "sx")) (EVar "univ")) (EVar "iface")) (EVar "args")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "unroutedGroundReqs") (EVar "sx")) (EVar "univ")) (EVar "iface")) (EVar "args"))) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "reqs"))) () (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "reqToObligation") (EFieldAccess (EVar "sx") "sxModule")) (EVar "subst"))) (EVar "reqs")))))
(DTypeSig false "unroutedGroundReqs" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))))))))
(DFunDef false "unroutedGroundReqs" ((PVar "sx") (PVar "univ") (PVar "iface") (PVar "args")) (EIf (EApp (EApp (EApp (EApp (EVar "implMatchesWithReqsU") (EFieldAccess (EVar "sx") "sxModule")) (EVar "univ")) (EVar "iface")) (EVar "args")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EFieldAccess (EVar "sx") "sxModule")) (EVar "TRequiresUnrouted")) (EFieldAccess (EVar "sx") "sxSite")) (EApp (EApp (EVar "requiresUnroutedMsg") (EVar "iface")) (EVar "args")))) (DoExpr (EListLit))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "checkReqObligations" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyCon "Unit"))))))))
(DFunDef false "checkReqObligations" ((PVar "sx") (PVar "univ") (PVar "walk") (PVar "loc") (PVar "scope") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "ifaceR") (PVar "monoArgs")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkReqOne") (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "ifaceR")) (EVar "monoArgs")) (EVar "loc")) (EVar "scope"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "checkReqOne" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))))
(DFunDef false "checkReqOne" ((PVar "sx") (PVar "univ") (PVar "walk") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EIf (EApp (EVar "not") (EApp (EVar "allConcreteHeads") (EVar "args"))) (ELit LUnit) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EApp (EVar "givenVectorAt") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "iface")) (EVar "args")) (EVar "scope")) (arm (PCon "Some" (PVar "given")) () (EApp (EApp (EApp (EApp (EVar "reportGivenQualifiers") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (EVar "iface")) (EVar "given")) (EVar "args"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkUngivenReq") (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope")))) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "checkUngivenReq" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))))
(DFunDef false "checkUngivenReq" ((PVar "sx") (PVar "univ") (PVar "walk") (PVar "iface") (PVar "args") (PVar "loc") (PVar "scope")) (EIf (EApp (EApp (EApp (EApp (EVar "implMatchesU") (EFieldAccess (EVar "sx") "sxModule")) (EVar "univ")) (EVar "iface")) (EVar "args")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkNestedReqs") (EVar "sx")) (EVar "univ")) (EVar "walk")) (EVar "iface")) (EVar "args")) (EVar "loc")) (EVar "scope")) (EIf (EApp (EApp (EApp (EApp (EVar "goalDefersOpenWorld") (EFieldAccess (EVar "sx") "sxModule")) (EVar "scope")) (EVar "iface")) (EVar "args")) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "pushNoImplError") (EFieldAccess (EVar "sx") "sxModule")) (EFieldAccess (EVar "iface") "irName")) (EVar "loc")) (EVar "args")) (EApp (EVar "__fallthrough__") (ELit LUnit))))))
(DTypeSig false "numUnimplementableHead" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "numUnimplementableHead" ((PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EApp (EVar "isBareTyvarMono") (EApp (EVar "spineHeadMono") (EApp (EApp (EVar "TApp") (EVar "a")) (EVar "b"))))) (arm PWild () (EVar "False"))))
(DTypeSig false "reportNumOrNoImpl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit"))))))
(DFunDef false "reportNumOrNoImpl" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "loc")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "iface") (ELit (LString "Num"))) (EApp (EApp (EVar "numlitReframeLoc") (EVar "mctx")) (EVar "loc"))) (EApp (EApp (EApp (EVar "numlitMismatchPush") (EVar "mctx")) (EVar "args")) (EVar "loc")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "pushNoImplError") (EVar "mctx")) (EVar "iface")) (EVar "loc")) (EVar "args")) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "numlitMismatchPush" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))
(DFunDef false "numlitMismatchPush" ((PVar "mctx") (PVar "args") (PVar "loc")) (EBlock (DoLet false false (PVar "hint") (EApp (EApp (EApp (EVar "numlitMismatchHint") (EVar "mctx")) (EVar "loc")) (EVar "args"))) (DoLet false false (PVar "msg") (EApp (EApp (EApp (EVar "numlitMismatchMsg") (EVar "mctx")) (EVar "loc")) (EVar "args"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TTypeMismatch")) (EVar "loc")) (EIf (EBinOp "==" (EVar "hint") (ELit (LString ""))) (EVar "msg") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "hint"))) (ELit (LString ""))))) (EVar "hint")) (EVar "None")))))
(DTypeSig false "numlitReframeLoc" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Bool"))))
(DFunDef false "numlitReframeLoc" ((PVar "mctx") (PCon "Some" (PVar "l"))) (EBinOp "&&" (EApp (EApp (EVar "anyList") (ELam ((PVar "p")) (EApp (EApp (EVar "locEq") (EApp (EVar "snd") (EVar "p"))) (EVar "l")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitVarLocs") "value")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "ol")) (EApp (EApp (EVar "locEq") (EVar "ol")) (EVar "l")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitOpLocs") "value")))))
(DFunDef false "numlitReframeLoc" ((PVar "_mctx") (PCon "None")) (EVar "False"))
(DTypeSig false "numlitMismatchMsg" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))
(DFunDef false "numlitMismatchMsg" ((PVar "mctx") (PVar "loc") (PVar "args")) (EMatch (EApp (EApp (EVar "numlitCtxKind") (EVar "mctx")) (EVar "loc")) (arm (PCon "Some" (PCon "JoinIf")) () (EBinOp "++" (EBinOp "++" (ELit (LString "`if` branches have different types: Int vs ")) (EApp (EVar "$core.display") (EApp (EVar "ppMonosShared") (EVar "args")))) (ELit (LString "")))) (arm (PCon "Some" (PCon "JoinList")) () (EBinOp "++" (EBinOp "++" (ELit (LString "list elements have different types: Int vs ")) (EApp (EVar "$core.display") (EApp (EVar "ppMonosShared") (EVar "args")))) (ELit (LString "")))) (arm (PCon "Some" (PCon "JoinCons")) () (EBinOp "++" (EBinOp "++" (ELit (LString "`::` head is Int but the list holds ")) (EApp (EVar "$core.display") (EApp (EVar "ppMonosShared") (EVar "args")))) (ELit (LString "")))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "type mismatch: Int literal vs ")) (EApp (EVar "$core.display") (EApp (EVar "ppMonosShared") (EVar "args")))) (ELit (LString ""))))))
(DTypeSig false "numlitMismatchHint" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))
(DFunDef false "numlitMismatchHint" ((PVar "mctx") (PVar "loc") PWild) (EMatch (EApp (EApp (EVar "numlitCtxKind") (EVar "mctx")) (EVar "loc")) (arm (PCon "Some" (PCon "JoinElselessIf")) () (EVar "elselessIfHelp")) (arm PWild () (ELit (LString "")))))
(DTypeSig false "numlitCtxKind" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "JoinContext")))))
(DFunDef false "numlitCtxKind" ((PVar "mctx") (PCon "Some" (PVar "l"))) (EApp (EApp (EVar "lookupCtxKind") (EVar "l")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitCtxTags") "value")))
(DFunDef false "numlitCtxKind" ((PVar "_mctx") (PCon "None")) (EVar "None"))
(DTypeSig false "lookupCtxKind" (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "JoinContext"))) (TyApp (TyCon "Option") (TyCon "JoinContext")))))
(DFunDef false "lookupCtxKind" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupCtxKind" ((PVar "l") (PCons (PTuple (PVar "l2") (PVar "k")) (PVar "rest"))) (EIf (EApp (EApp (EVar "locEq") (EVar "l")) (EVar "l2")) (EApp (EVar "Some") (EVar "k")) (EApp (EApp (EVar "lookupCtxKind") (EVar "l")) (EVar "rest"))))
(DTypeSig true "dispatchMonosOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "dispatchMonosOf" ((PVar "typarams") (PVar "mty") (PVar "occ")) (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EApp (EVar "walkDispatch") (EVar "typarams")) (EApp (EVar "stripTyConstraints") (EVar "mty"))) (EVar "occ"))) (DoExpr (EApp (EApp (EVar "collectByParam") (EVar "typarams")) (EVar "pairs")))))
(DTypeSig true "checkSurvivorObligations" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit"))))))))))
(DFunDef false "checkSurvivorObligations" ((PVar "mctx") (PVar "subj") (PVar "ownI") (PVar "ownTps") (PVar "mty") (PVar "extra") (PVar "l0") (PVar "loc")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "o") (PVar "rest"))) (EBlock (DoExpr (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpProjected") () (ELit LUnit)) (arm (PCon "OpMethodOcc" (PVar "otyparams") (PVar "omty") (PVar "occ") PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkSurvivorDispatchMonos") (EVar "mctx")) (EVar "subj")) (EVar "ownI")) (EVar "ownTps")) (EVar "mty")) (EVar "extra")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName")) (EApp (EApp (EApp (EVar "dispatchMonosOf") (EApp (EVar "dispatchTyparams") (EVar "otyparams"))) (EVar "omty")) (EVar "occ"))) (EVar "loc"))) (arm (PCon "OpExactReturn" (PVar "request")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkSurvivorDispatchMonos") (EVar "mctx")) (EVar "subj")) (EVar "ownI")) (EVar "ownTps")) (EVar "mty")) (EVar "extra")) (EFieldAccess (EFieldAccess (EVar "request") "mrrIface") "irName")) (EApp (EApp (EApp (EVar "dispatchMonosOf") (EApp (EVar "dispatchTyparams") (EFieldAccess (EVar "request") "mrrTyparams"))) (EFieldAccess (EVar "request") "mrrType")) (EFieldAccess (EVar "request") "mrrOccurrence"))) (EVar "loc"))) (arm (PCon "OpNumLit" PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkSurvivorDispatchMonos") (EVar "mctx")) (EVar "subj")) (EVar "ownI")) (EVar "ownTps")) (EVar "mty")) (EVar "extra")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "args")) (EVar "loc"))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "l0"))))
(DTypeSig true "implGoalResiduals" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))))))))))
(DFunDef false "implGoalResiduals" ((PVar "sx") (PVar "walk0") (PVar "headIds") (PVar "givens") (PVar "iface0") (PVar "args0")) (ELetGroup ((lgb "go" (clause ((PVar "walk") (PVar "iface") (PVar "args")) (EIf (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "givenAnswers") (EVar "iface")) (EVar "args"))) (EVar "givens")) (EListLit) (EIf (EApp (EVar "not") (EApp (EVar "anyConcreteHead") (EVar "args"))) (EListLit (ETuple (EVar "iface") (EVar "args"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EFieldAccess (EVar "sx") "sxModule")) (EFieldAccess (EVar "sx") "sxSite")) (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EVar "iface")) (EVar "args"))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "next")) () (EApp (EApp (EApp (EApp (EApp (EVar "solvedOnWalk") (EFieldAccess (EVar "sx") "sxModule")) (EVar "next")) (EVar "iface")) (EVar "args")) (ELam (PWild) (EBlock (DoLet false false (PVar "univ") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "residualUnivRef") "value")) (DoLet false false (PVar "cells") (EApp (EApp (EVar "sigCellsOf") (EVar "headIds")) (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args")))) (DoLet false false (PVar "toRigid") (EApp (EApp (EVar "sigRigidBindings") (EVar "headIds")) (EVar "cells"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "findMatchingImplReqsU") (EVar "ReadsHead")) (EVar "sx")) (EVar "univ")) (EVar "iface")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "toRigid")) (EListLit)) (EListLit))) (EVar "args"))) (arm (PCon "None") () (EIf (EBinOp "||" (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "implMatchesU") (EFieldAccess (EVar "sx") "sxModule")) (EVar "univ")) (EVar "iface")) (EVar "args")) (EApp (EApp (EApp (EApp (EVar "answeredOnlyByBindingHead") (EFieldAccess (EVar "sx") "sxModule")) (EVar "headIds")) (EVar "iface")) (EVar "args"))) (EApp (EVar "not") (EApp (EVar "allConcreteHeads") (EVar "args")))) (EListLit (ETuple (EVar "iface") (EVar "args"))) (EListLit))) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "reqs"))) () (EBlock (DoLet false false (PVar "own") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EApp (EApp (EApp (EVar "go") (EVar "next")) (EApp (EVar "fst") (EVar "r"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "unrigidSig") (EVar "cells"))) (EApp (EVar "snd") (EVar "r")))))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "reqToObligation") (EFieldAccess (EVar "sx") "sxModule")) (EVar "subst"))) (EVar "reqs")))) (DoExpr (EApp (EApp (EApp (EVar "superCarriedResiduals") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "own")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "e")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "g")) (EApp (EApp (EApp (EVar "go") (EFieldAccess (EVar "e") "sgWalk")) (EApp (EVar "fst") (EVar "g"))) (EApp (EVar "snd") (EVar "g"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EApp (EVar "rigidHeadInstanceContext") (EVar "sx")) (EVar "headIds")) (EFieldAccess (EVar "e") "sgIface")) (EFieldAccess (EVar "e") "sgArgs")))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "superGoalsEntered") (EFieldAccess (EVar "sx") "sxModule")) (EVar "univ")) (EVar "walk")) (EFieldAccess (EVar "sx") "sxSite")) (EVar "own")) (EVar "iface")) (EVar "args")))))))))))))) (EApp (EVar "__fallthrough__") (ELit LUnit)))))))) (EApp (EApp (EApp (EVar "go") (EVar "walk0")) (EVar "iface0")) (EVar "args0"))))
(DTypeSig true "checkSurvivorDispatchMonos" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))))))))
(DFunDef false "checkSurvivorDispatchMonos" ((PVar "mctx") (PVar "subj") (PVar "ownI") (PVar "ownTps") (PVar "mty") (PVar "extra") (PVar "oi") (PVar "l0") (PVar "loc")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "dm") (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "survivorNameOf") (EVar "dm")) (EVar "extra")) (arm (PCon "Some" (PVar "vname")) () (EIf (EApp (EApp (EApp (EApp (EApp (EApp (EVar "survivorObligationEntailed") (EVar "mctx")) (EVar "ownI")) (EVar "ownTps")) (EVar "oi")) (EVar "vname")) (EVar "mty")) (ELit LUnit) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TImplTooSpecific")) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "undeclaredConstraintMsg") (EVar "subj")) (EVar "mty")) (EVar "oi")) (EVar "vname"))))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "l0"))))
(DTypeSig false "survivorObligationEntailed" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyCon "Bool"))))))))
(DFunDef false "survivorObligationEntailed" ((PVar "mctx") (PVar "ownIface") (PVar "ownTyparams") (PVar "oiface") (PVar "vname") (PVar "mty")) (EIf (EApp (EApp (EVar "contains") (EVar "vname")) (EVar "ownTyparams")) (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "oiface")) (EApp (EApp (EVar "ifaceSelfAndSupers") (EVar "mctx")) (EVar "ownIface"))) (EApp (EApp (EApp (EApp (EVar "entailedByDeclared") (EVar "mctx")) (EVar "oiface")) (EVar "vname")) (EVar "mty"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "entailedByDeclared") (EVar "mctx")) (EVar "oiface")) (EVar "vname")) (EVar "mty")) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "survivorNameOf" (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "survivorNameOf" ((PVar "omono") (PVar "extraMap")) (EMatch (EApp (EVar "normalize") (EVar "omono")) (arm (PCon "TVar" (PVar "cell")) () (EApp (EApp (EVar "survivorNameOfId") (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "extraMap"))) (arm PWild () (EVar "None"))))
(DTypeSig true "survivorNameOfId" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "survivorNameOfId" (PWild (PList)) (EVar "None"))
(DFunDef false "survivorNameOfId" ((PVar "id") (PCons (PTuple (PVar "n") (PVar "m")) (PVar "rest"))) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TVar" (PVar "cell")) () (EIf (EBinOp "==" (EApp (EVar "tyvarId") (EVar "cell")) (EVar "id")) (EApp (EVar "Some") (EVar "n")) (EApp (EApp (EVar "survivorNameOfId") (EVar "id")) (EVar "rest")))) (arm PWild () (EApp (EApp (EVar "survivorNameOfId") (EVar "id")) (EVar "rest")))))
(DTypeSig false "entailedByDeclared" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyCon "Bool"))))))
(DFunDef false "entailedByDeclared" ((PVar "mctx") (PVar "oiface") (PVar "vname") (PVar "mty")) (EApp (EApp (EVar "contains") (EVar "oiface")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "ifaceSelfAndSupers") (EVar "mctx"))) (EApp (EApp (EVar "declaredIfacesOn") (EVar "vname")) (EVar "mty")))))
(DTypeSig false "declaredIfacesOn" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "declaredIfacesOn" ((PVar "vname") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "constraintIface")) (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EApp (EVar "contains") (EVar "vname")) (EApp (EVar "constraintVarNames") (EVar "c"))))) (EVar "cs"))) (EApp (EApp (EVar "declaredIfacesOn") (EVar "vname")) (EVar "t"))))
(DFunDef false "declaredIfacesOn" ((PVar "vname") (PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EApp (EVar "declaredIfacesOn") (EVar "vname")) (EVar "t")))
(DFunDef false "declaredIfacesOn" (PWild PWild) (EListLit))
(DTypeSig true "registerImplRequires" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyFun (TyApp (TyCon "List") (TyCon "ScopedImplMethod")) (TyCon "Unit")))))))))))
(DFunDef false "registerImplRequires" ((PVar "mctx") (PVar "ce") (PVar "cur") (PVar "iface") (PVar "headSig") (PVar "implTvMap") (PVar "rpNames") (PVar "reqs") (PVar "l0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "scoped") (PVar "rest"))) (EBlock (DoLet false false (PVar "mname") (EApp (EVar "implMethodName") (EFieldAccess (EVar "scoped") "simMethod"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "registersElementDict") (EVar "mctx")) (EVar "mname")) (EVar "rpNames")) (EBlock (DoLet false false (PVar "methodArity") (EApp (EApp (EApp (EApp (EApp (EVar "methodDictArityInClassEnv") (EVar "mctx")) (EVar "ce")) (EVar "cur")) (EVar "iface")) (EVar "mname"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerReqSlots") (EVar "mctx")) (EFieldAccess (EVar "scoped") "simScope")) (EVar "headSig")) (EVar "implTvMap")) (EVar "methodArity")) (EVar "reqs")))) (ELit LUnit))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "l0"))))
(DTypeSig false "methodDictArityInClassEnv" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyCon "Int")))))))
(DFunDef false "methodDictArityInClassEnv" ((PVar "mctx") (PVar "ce") (PVar "cur") (PVar "iface") (PVar "method")) (EMatch (EApp (EApp (EApp (EApp (EVar "ceMethodTyAt") (EVar "iface")) (EVar "method")) (EVar "cur")) (EVar "ce")) (arm (PCon "Some" (PTuple (PVar "typarams") (PVar "ty") PWild)) () (EApp (EVar "listLen") (EApp (EApp (EVar "methodLevelConstraintVarNames") (EVar "typarams")) (EVar "ty")))) (arm (PCon "None") () (EApp (EApp (EVar "methodDictArityOf") (EVar "mctx")) (EApp (EApp (EVar "methodSlotKey") (EVar "iface")) (EVar "method"))))))
(DTypeSig false "registersElementDict" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))))
(DFunDef false "registersElementDict" ((PVar "mctx") (PVar "mname") (PVar "rpNames")) (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "mname")) (EVar "rpNames")) (EApp (EVar "isSome") (EApp (EApp (EVar "argDispatchOf") (EVar "mctx")) (EVar "mname")))))
(DTypeSig false "registerReqSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyCon "Unit"))))))))
(DFunDef false "registerReqSlots" ((PVar "mctx") (PVar "scope") (PVar "headSig") (PVar "implTvMap") (PVar "slot0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ELit LUnit)) (clause ((PVar "slot") (PCons (PRec "Require" ((rf "requireHead" (PVar "iface")) (rf "requireArgs" (PVar "rargs")) (rf "requireOrigin" (PVar "ro"))) false) (PVar "rest"))) (EBlock (DoLet false false (PVar "argMonos") (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "headSig")) (EVar "implTvMap")) (EVar "a")))) (EVar "rargs"))) (DoLet false false (PVar "ids") (EApp (EApp (EDictApp "flatMap") (EVar "monoTyvarIds")) (EVar "argMonos"))) (DoLet false false (PVar "binder") (EApp (EApp (EVar "Scopes.binderAt") (EVar "scope")) (EVar "slot"))) (DoLet false false (PVar "reqIface") (ERecordCreate "IfaceRef" ((fa "irName" (EVar "iface")) (fa "irOrigin" (EVar "ro"))))) (DoLet false false (PVar "slotPred") (ERecordCreate "PredicateSlot" ((fa "psIface" (EVar "reqIface")) (fa "psArgs" (EApp (EVar "PSArgsKnown") (EVar "argMonos"))) (fa "psBoundIds" (EVar "ids"))))) (DoExpr (EApp (EApp (EApp (EVar "registerEachActive") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "ids")) (EVar "binder"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerPredGiven") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "reqIface")) (EVar "argMonos")) (EVar "binder"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "pushGiven") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "GMIdWitnessed")) (EVar "DirectGiven")) (EVar "slotPred")) (EVar "binder"))) (DoExpr (EApp (EApp (EApp (EVar "registerFunPredGivenSlots") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "predicateSlotKnownSupers") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "slotPred"))) (EVar "binder"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "slot") (ELit (LInt 1)))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EVar "slot0")) (EVar "xs0"))))
(DTypeSig true "callPredOf" (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "callPredOf" ((PTuple (PVar "iface") (PVar "monos") (PVar "loc"))) (EIf (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString ""))) (EListLit) (EIf (EVar "otherwise") (EListLit (ETuple (EVar "iface") (EVar "monos") (EVar "loc"))) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig true "registerConstraintRegs" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyCon "Unit"))))
(DFunDef false "registerConstraintRegs" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "registerConstraintRegs" ((PVar "mctx") (PCons (PVar "reg") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "registerMember") (EVar "mctx")) (EFieldAccess (EVar "reg") "crName")) (EFieldAccess (EVar "reg") "crScope")) (EFieldAccess (EVar "reg") "crIfaceMonos")) (EFieldAccess (EVar "reg") "crArgVecs"))) (DoExpr (EApp (EApp (EVar "registerConstraintRegs") (EVar "mctx")) (EVar "rest")))))
(DTypeSig false "setFunConstraintEntry" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyCon "Unit")))))
(DFunDef false "setFunConstraintEntry" ((PVar "mctx") (PVar "m") (PVar "slots")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsRef")) (EBinOp "::" (ETuple (EVar "m") (EVar "slots")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsRef") "value")))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsIdxRef")) (EApp (EApp (EApp (EVar "predicateSlotIndexInsert") (EVar "m")) (EVar "slots")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsIdxRef") "value")))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funConstraintDeclaredRef")) (EBinOp "::" (ETuple (EVar "m") (EApp (EVar "CDPLen") (EApp (EVar "listLen") (EApp (EVar "dedupSlotVecs") (EApp (EApp (EMethodRef "map") (EVar "predicateSlotView")) (EVar "slots")))))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funConstraintDeclaredRef") "value"))))))
(DTypeSig false "registerMember" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "Unit")))))))
(DFunDef false "registerMember" ((PVar "_mctx") PWild PWild (PList) PWild) (ELit LUnit))
(DFunDef false "registerMember" ((PVar "mctx") (PVar "m") (PVar "scope") (PVar "ifaceMonos") (PVar "argVecs")) (EBlock (DoLet false false (PVar "slots") (EApp (EApp (EVar "declaredPredicateSlots") (EVar "ifaceMonos")) (EVar "argVecs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerPredicateSlotIds") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "scope")) (ELit (LInt 0))) (EVar "slots"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerSlotPredGivens") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "scope")) (ELit (LInt 0))) (EVar "slots"))) (DoExpr (EApp (EApp (EApp (EVar "setFunConstraintEntry") (EVar "mctx")) (EVar "m")) (EVar "slots")))))
(DTypeSig true "declaredPredicateSlots" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "PredicateSlot")))))
(DFunDef false "declaredPredicateSlots" ((PList) PWild) (EListLit))
(DFunDef false "declaredPredicateSlots" ((PCons (PTuple (PVar "iface") (PVar "monos")) (PVar "rest")) (PList)) (EMatch (EApp (EVar "abstractSlotIds") (EVar "monos")) (arm (PList) () (EApp (EApp (EVar "declaredPredicateSlots") (EVar "rest")) (EListLit))) (arm (PCons (PVar "id") (PVar "more")) () (EBinOp "::" (ERecordCreate "PredicateSlot" ((fa "psIface" (EVar "iface")) (fa "psArgs" (EVar "PSArgsUnknown")) (fa "psBoundIds" (EBinOp "::" (EVar "id") (EVar "more"))))) (EApp (EApp (EVar "declaredPredicateSlots") (EVar "rest")) (EListLit))))))
(DFunDef false "declaredPredicateSlots" ((PCons (PTuple (PVar "iface") (PVar "monos")) (PVar "rest")) (PCons (PVar "args") (PVar "argRest"))) (EMatch (EApp (EVar "abstractSlotIds") (EVar "monos")) (arm (PList) () (EApp (EApp (EVar "declaredPredicateSlots") (EVar "rest")) (EVar "argRest"))) (arm (PCons (PVar "id") (PVar "more")) () (EBinOp "::" (ERecordCreate "PredicateSlot" ((fa "psIface" (EVar "iface")) (fa "psArgs" (EApp (EVar "PSArgsKnown") (EVar "args"))) (fa "psBoundIds" (EBinOp "::" (EVar "id") (EVar "more"))))) (EApp (EApp (EVar "declaredPredicateSlots") (EVar "rest")) (EVar "argRest"))))))
(DTypeSig false "registerPredicateSlotIds" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyCon "Unit"))))))
(DFunDef false "registerPredicateSlotIds" ((PVar "gctx") (PVar "scope") (PVar "x20") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ELit LUnit)) (clause ((PVar "kept") (PCons (PVar "slot") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "registerEachActive") (EVar "gctx")) (EFieldAccess (EVar "slot") "psBoundIds")) (EApp (EApp (EVar "Scopes.binderAt") (EVar "scope")) (EVar "kept")))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "kept") (ELit (LInt 1)))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EVar "x20")) (EVar "xs0"))))
(DTypeSig true "registerInferredConstraints" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "ScopedScheme")) (TyCon "Unit")))))))
(DFunDef false "registerInferredConstraints" ((PVar "mctx") (PVar "sigs") (PVar "callObls") (PVar "addedObls") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "scoped") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "maybeInferConstraint") (EVar "mctx")) (EVar "sigs")) (EVar "callObls")) (EVar "addedObls")) (EFieldAccess (EVar "scoped") "ssName")) (EFieldAccess (EVar "scoped") "ssScope")) (EFieldAccess (EVar "scoped") "ssScheme"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "maybeInferConstraint" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Scheme") (TyCon "Unit")))))))))
(DFunDef false "maybeInferConstraint" ((PVar "mctx") (PVar "_sigs") (PVar "callObls") (PVar "addedObls") (PVar "m") (PVar "scope") (PVar "sch")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "m")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "dictEligibleSetRef") "value"))) (ELit LUnit) (EIf (EApp (EApp (EVar "omHasKey") (EVar "m")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigNameSetRef") "value")) (ELit LUnit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "boundIds") (EApp (EVar "schemeIds") (EVar "sch"))) (DoLet false false (PVar "preds") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "oblPredOf") (EFieldAccess (EVar "mctx") "mcGraph"))) (EVar "addedObls")) (EApp (EApp (EDictApp "flatMap") (EVar "callPredOf")) (EVar "callObls")))) (DoLet false false (PVar "residualPreds") (EApp (EApp (EApp (EVar "residualInferredPreds") (EVar "mctx")) (EVar "boundIds")) (EVar "preds"))) (DoLet false false (PVar "vecs") (EBinOp "++" (EApp (EApp (EVar "directInferredPreds") (EVar "boundIds")) (EVar "preds")) (EVar "residualPreds"))) (DoLet false false (PVar "ids") (EApp (EVar "dedupI") (EBinOp "++" (EApp (EApp (EApp (EVar "inferredConstraintIds") (EVar "mctx")) (EVar "m")) (EVar "boundIds")) (EApp (EApp (EMethodRef "map") (EVar "inferredPredLead")) (EVar "vecs"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "registerInferredFor") (EVar "mctx")) (EVar "m")) (EVar "scope")) (EVar "ids")) (EVar "vecs")))) (EApp (EVar "__fallthrough__") (ELit LUnit))))))
(DTypeSig true "oblPredOf" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "oblPredOf" ((PVar "gctx") (PVar "o")) (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpMethodOcc" (PVar "typarams") (PVar "mty") (PVar "occ") (PVar "omitted")) () (EMatch (EApp (EApp (EApp (EApp (EVar "occurrenceDispatchMonos") (EVar "typarams")) (EVar "mty")) (EVar "occ")) (EVar "omitted")) (arm (PList) () (EListLit)) (arm (PVar "ds") () (EListLit (ETuple (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") (EVar "ds") (EFieldAccess (EVar "o") "loc")))))) (arm (PCon "OpExactReturn" (PVar "request")) () (EMatch (EApp (EApp (EVar "methodReturnArgs") (EVar "gctx")) (EVar "request")) (arm (PCon "Some" (PVar "ds")) () (EMatch (EVar "ds") (arm (PList) () (EListLit)) (arm PWild () (EListLit (ETuple (EFieldAccess (EVar "request") "mrrIface") (EVar "ds") (EFieldAccess (EVar "request") "mrrLoc")))))) (arm (PCon "None") () (EListLit)))) (arm (PCon "OpProjected") () (EListLit)) (arm (PCon "OpNumLit" PWild) () (EMatch (EFieldAccess (EFieldAccess (EVar "o") "pred") "args") (arm (PList) () (EListLit)) (arm (PVar "ds") () (EListLit (ETuple (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") (EVar "ds") (EFieldAccess (EVar "o") "loc"))))))))
(DTypeSig true "residualBoundPreds" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Mono")))))))))))
(DFunDef false "residualBoundPreds" ((PVar "sx") (PVar "generalizing") (PVar "boundIds") (PVar "iface") (PVar "ds") (PVar "loc")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "boundTyvarIds") (EVar "boundIds")) (EVar "ds"))) (EListLit) (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "i")) (EApp (EApp (EDictApp "elem") (EVar "i")) (EVar "boundIds")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "ds")))) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "chosen") (EIf (EVar "generalizing") (EVar "boundIds") (EListLit))) (DoLet false false (PVar "preds") (EApp (EApp (EApp (EApp (EApp (EVar "residualPredsOf") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (EVar "chosen")) (EApp (EVar "reqWalkStart") (ELit LUnit))) (EVar "iface")) (EVar "ds"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "keepBoundResidualPred") (EFieldAccess (EVar "sx") "sxModule")) (EVar "boundIds"))) (EVar "preds")))) (EApp (EVar "__fallthrough__") (ELit LUnit))))))
(DTypeSig false "keepBoundResidualPred" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "keepBoundResidualPred" ((PVar "mctx") (PVar "boundIds") (PTuple (PVar "iface") (PVar "args"))) (EMatch (EApp (EApp (EVar "boundTyvarIds") (EVar "boundIds")) (EVar "args")) (arm (PCon "Some" (PVar "ids")) () (EListLit (ETuple (EVar "iface") (EVar "ids") (EVar "args")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "residualMixedPred") (EVar "mctx")) (EVar "boundIds")) (EVar "iface")) (EVar "args")))))
(DTypeSig false "residualMixedPred" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Mono")))))))))
(DFunDef false "residualMixedPred" ((PVar "mctx") (PVar "boundIds") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "declaredOblArgId") (EVar "boundIds"))) (EVar "args"))) (DoLet false false (PVar "declared") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (DoLet false false (PVar "foreign") (ELam ((PVar "i")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "boundIds"))) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "declared"))))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "ids")) (EApp (EApp (EVar "anyList") (EVar "foreign")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EListLit) (EListLit (ETuple (EVar "iface") (EVar "ids") (EVar "args")))))))
(DTypeSig false "residualPredsOf" (TyFun (TyCon "SiteCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))))
(DFunDef false "residualPredsOf" ((PVar "sx") (PVar "chosen") (PVar "walk0") (PVar "iface0") (PVar "args0")) (ELetGroup ((lgb "go" (clause ((PVar "walk") (PVar "iface") (PVar "args")) (EIf (EApp (EVar "not") (EApp (EVar "anyConcreteHead") (EVar "args"))) (EListLit (ETuple (EVar "iface") (EVar "args"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EFieldAccess (EVar "sx") "sxModule")) (EFieldAccess (EVar "sx") "sxSite")) (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EVar "iface")) (EVar "args"))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "next")) () (EApp (EApp (EApp (EApp (EApp (EVar "solvedOnWalk") (EFieldAccess (EVar "sx") "sxModule")) (EVar "next")) (EVar "iface")) (EVar "args")) (ELam (PWild) (EBlock (DoLet false false (PVar "univ") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "residualUnivRef") "value")) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "findMatchingImplReqsU") (EVar "ReadsHead")) (EVar "sx")) (EVar "univ")) (EVar "iface")) (EVar "args")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "unroutedResidual") (EVar "sx")) (EVar "iface")) (EVar "args"))) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "reqs"))) () (EIf (EApp (EVar "not") (EApp (EApp (EApp (EApp (EApp (EVar "residualSelectionStable") (EFieldAccess (EVar "sx") "sxModule")) (EVar "chosen")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "reqToObligation") (EFieldAccess (EVar "sx") "sxModule")) (EVar "subst"))) (EVar "reqs"))) (EVar "iface")) (EVar "args"))) (EListLit (ETuple (EVar "iface") (EVar "args"))) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EApp (EApp (EApp (EVar "go") (EVar "next")) (EApp (EVar "fst") (EVar "r"))) (EApp (EVar "snd") (EVar "r"))))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "reqToObligation") (EFieldAccess (EVar "sx") "sxModule")) (EVar "subst"))) (EVar "reqs")))) (DoExpr (EApp (EApp (EApp (EVar "superCarriedResiduals") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "own")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "e")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EApp (EApp (EApp (EVar "go") (EFieldAccess (EVar "e") "sgWalk")) (EApp (EVar "fst") (EVar "r"))) (EApp (EVar "snd") (EVar "r"))))) (EApp (EApp (EApp (EApp (EApp (EVar "reqObligationsFor") (EVar "ReadsHead")) (EVar "sx")) (EVar "univ")) (EFieldAccess (EVar "e") "sgIface")) (EFieldAccess (EVar "e") "sgArgs"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "superGoalsEntered") (EFieldAccess (EVar "sx") "sxModule")) (EVar "univ")) (EVar "walk")) (EFieldAccess (EVar "sx") "sxSite")) (EVar "own")) (EVar "iface")) (EVar "args"))))))))))))))) (EApp (EVar "__fallthrough__") (ELit LUnit))))))) (EApp (EApp (EApp (EVar "go") (EVar "walk0")) (EVar "iface0")) (EVar "args0"))))
(DTypeSig false "unroutedResidual" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "unroutedResidual" ((PVar "sx") (PVar "iface") (PVar "args")) (EIf (EApp (EApp (EApp (EApp (EVar "implMatchesWithReqsU") (EFieldAccess (EVar "sx") "sxModule")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "residualUnivRef") "value")) (EVar "iface")) (EVar "args")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EFieldAccess (EVar "sx") "sxModule")) (EVar "TRequiresUnrouted")) (EFieldAccess (EVar "sx") "sxSite")) (EApp (EApp (EVar "requiresUnroutedMsg") (EVar "iface")) (EVar "args")))) (DoExpr (EListLit))) (EIf (EApp (EApp (EApp (EVar "residualRefutableNow") (EFieldAccess (EVar "sx") "sxModule")) (EVar "iface")) (EVar "args")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushNoImplError") (EFieldAccess (EVar "sx") "sxModule")) (EFieldAccess (EVar "iface") "irName")) (EFieldAccess (EVar "sx") "sxSite")) (EVar "args"))) (DoExpr (EListLit))) (EIf (EVar "otherwise") (EListLit (ETuple (EVar "iface") (EVar "args"))) (EApp (EVar "__fallthrough__") (ELit LUnit))))))
(DTypeSig false "residualRefutableNow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "residualRefutableNow" ((PVar "mctx") (PVar "iface") (PVar "args")) (EMatch (EApp (EVar "goalHeadCon") (EVar "args")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "hk")) () (EBinOp "&&" (EApp (EVar "monoVectorClosed") (EVar "args")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "ieHeadCandidateExists") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef") "value")) (EVar "iface")) (EVar "hk")))))))
(DTypeSig false "requiresDepthMsg" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String"))))
(DFunDef false "requiresDepthMsg" ((PVar "iface") (PVar "args")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot resolve this constraint: following the `requires` clauses of the matching impls still needed `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "iface") "irName"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "ppPredArgsShared") (EVar "args")))) (ELit (LString "` after "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "requiresNonShrinkingFuel")))) (ELit (LString " steps that did not make the goal smaller, the limit; make the `requires` of the impls in this chain smaller than their heads, or add a direct `impl "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "iface") "irName"))) (ELit (LString " ...` for one of the types in the chain"))))
(DTypeSig false "requiresCycleMsg" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))))
(DFunDef false "requiresCycleMsg" ((PVar "mctx") (PVar "parentIface") (PVar "parentArgs") (PVar "iface") (PVar "args")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot resolve this constraint: the `requires` of ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "requiringImplLabel") (EVar "mctx")) (EVar "parentIface")) (EVar "parentArgs")))) (ELit (LString " asks for `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "iface") "irName"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "ppPredArgsShared") (EVar "args")))) (ELit (LString "`, which this chain of `requires` is already resolving, so it never ends; change that `requires` clause so it does not lead back to a goal it resolves"))))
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
(DTypeSig false "inferredPredLead" (TyFun (TyTuple (TyCon "IfaceRef") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "Int")))
(DFunDef false "inferredPredLead" ((PTuple PWild (PVar "id") PWild)) (EVar "id"))
(DTypeSig true "inferredConstraintIds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "inferredConstraintIds" ((PVar "mctx") (PVar "m") (PVar "boundIds")) (EApp (EVar "dedupI") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "boundTvarId") (EVar "boundIds"))) (EApp (EApp (EVar "sitesFor") (EVar "m")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodSiteFns") "value"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "monosTvarIds") (EVar "boundIds"))) (EApp (EApp (EVar "sitesFor") (EVar "m")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dictAppFns") "value"))))))
(DTypeSig false "registerInferredFor" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Mono")))) (TyCon "Unit")))))))
(DFunDef false "registerInferredFor" ((PVar "mctx") (PVar "m") (PVar "scope") (PVar "ids") (PVar "vecs")) (EBlock (DoLet false false (PVar "slots") (EApp (EApp (EApp (EApp (EVar "inferredPredicateSlots") (EVar "mctx")) (EVar "m")) (EVar "ids")) (EVar "vecs"))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "slots")) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EApp (EVar "setFunConstraintEntry") (EVar "mctx")) (EVar "m")) (EVar "slots"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerActiveDictVars") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "scope")) (ELit (LInt 0))) (EVar "slots"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerSlotPredGivens") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "scope")) (ELit (LInt 0))) (EVar "slots"))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "promotedRef")) (EBinOp "::" (EVar "m") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "promotedRef") "value")))))))))
(DTypeSig false "inferredPredicateSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Mono")))) (TyApp (TyCon "List") (TyCon "PredicateSlot")))))))
(DFunDef false "inferredPredicateSlots" ((PVar "mctx") (PVar "m") (PVar "ids") (PVar "vecs")) (EBlock (DoLet false false (PVar "pairs") (EApp (EVar "dedupSlotVecs") (EApp (EApp (EDictApp "flatMap") (EVar "inferredPredicatePair")) (EVar "vecs")))) (DoLet false false (PVar "slots") (EApp (EApp (EMethodRef "map") (EApp (EVar "predicateSlotFromExpanded") (EVar "omEmpty"))) (EVar "pairs"))) (DoLet false false (PVar "buckets") (EApp (EApp (EVar "inferredSlotBuckets") (EApp (EVar "reverse") (EVar "slots"))) (EVar "omEmpty"))) (DoLet false false (PVar "covered") (EApp (EApp (EVar "inferredSlotCoveredIds") (EVar "slots")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferredPredicateSlotsGo") (EVar "mctx")) (EVar "m")) (EVar "ids")) (EVar "buckets")) (EVar "covered")) (EListLit)))))
(DTypeSig false "inferredPredicatePair" (TyFun (TyTuple (TyCon "IfaceRef") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "inferredPredicatePair" ((PTuple (PVar "iface") (PVar "id") (PVar "args"))) (EIf (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString ""))) (EListLit) (EIf (EVar "otherwise") (EListLit (ETuple (ERecordCreate "CSlot" ((fa "csIface" (EVar "iface")) (fa "csId" (EVar "id")))) (EVar "args"))) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "inferredSlotBuckets" (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))))
(DFunDef false "inferredSlotBuckets" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "inferredSlotBuckets" ((PCons (PVar "slot") (PVar "rest")) (PVar "acc")) (EMatch (EFieldAccess (EVar "slot") "psBoundIds") (arm (PList) () (EApp (EApp (EVar "inferredSlotBuckets") (EVar "rest")) (EVar "acc"))) (arm (PCons (PVar "lead") PWild) () (EBlock (DoLet false false (PVar "key") (EApp (EVar "intToString") (EVar "lead"))) (DoLet false false (PVar "bucket") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "acc")))) (DoExpr (EApp (EApp (EVar "inferredSlotBuckets") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (EVar "slot") (EVar "bucket"))) (EVar "acc"))))))))
(DTypeSig false "inferredSlotCoveredIds" (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "inferredSlotCoveredIds" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "inferredSlotCoveredIds" ((PCons (PVar "slot") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "inferredSlotCoveredIds") (EVar "rest")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EFieldAccess (EVar "slot") "psBoundIds"))) (EVar "acc"))))
(DTypeSig false "inferredPredicateSlotsGo" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyCon "PredicateSlot")))))))))
(DFunDef false "inferredPredicateSlotsGo" ((PVar "mctx") (PVar "m") (PVar "xs0") (PVar "buckets") (PVar "covered") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EApp (EVar "reverse") (EVar "acc"))) (clause ((PCons (PVar "id") (PVar "rest")) (PVar "acc")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "intToString") (EVar "id"))) (EVar "buckets")) (arm (PCon "Some" (PVar "bucket")) () (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "prependPredicateSlots") (EVar "bucket")) (EVar "acc")))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "id"))) (EVar "covered")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "acc")) (EBlock (DoLet false false (PVar "slot") (ERecordCreate "PredicateSlot" ((fa "psIface" (EApp (EApp (EApp (EVar "ifaceForInferredId") (EVar "mctx")) (EVar "m")) (EVar "id"))) (fa "psArgs" (EVar "PSArgsUnknown")) (fa "psBoundIds" (EListLit (EVar "id")))))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (EVar "slot") (EVar "acc"))))))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "acc0"))))
(DTypeSig false "prependPredicateSlots" (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyCon "PredicateSlot")))))
(DFunDef false "prependPredicateSlots" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "prependPredicateSlots" ((PCons (PVar "slot") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "prependPredicateSlots") (EVar "rest")) (EBinOp "::" (EVar "slot") (EVar "acc"))))
(DTypeSig true "ifaceForInferredId" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "IfaceRef")))))
(DFunDef false "ifaceForInferredId" ((PVar "mctx") (PVar "m") (PVar "id")) (EBlock (DoLet false false (PVar "direct") (EApp (EApp (EVar "ifaceForConstraintId") (EVar "mctx")) (EVar "id"))) (DoExpr (EIf (EBinOp "/=" (EFieldAccess (EVar "direct") "irName") (ELit (LString ""))) (EVar "direct") (EMatch (EApp (EApp (EApp (EVar "lookupSchemeIface") (EVar "m")) (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeObligationsRef") "value")) (arm (PCon "Some" (PVar "ir")) () (EVar "ir")) (arm (PCon "None") () (EApp (EApp (EVar "ifaceFromDictApps") (EVar "id")) (EApp (EApp (EVar "dictAppsSince") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EApp (EApp (EVar "currentModuleMarks") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit)) "mGoals")))))))))
(DTypeSig false "lookupSchemeIface" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "VecObl")))) (TyApp (TyCon "Option") (TyCon "IfaceRef"))))))
(DFunDef false "lookupSchemeIface" ((PVar "m") (PVar "id") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PTuple (PTuple (PVar "m2") PWild) (PVar "obs")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "m") (EVar "m2")) (EMatch (EApp (EApp (EVar "lookupIfaceById") (EVar "id")) (EVar "obs")) (arm (PCon "Some" (PVar "iface")) () (EApp (EVar "Some") (EVar "iface"))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest")))) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "__fallthrough__") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "lookupIfaceById" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyApp (TyCon "Option") (TyCon "IfaceRef")))))
(DFunDef false "lookupIfaceById" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupIfaceById" ((PVar "id") (PCons (PVar "o") (PVar "rest"))) (EIf (EApp (EApp (EVar "containsI") (EVar "id")) (EFieldAccess (EVar "o") "voIds")) (EApp (EVar "Some") (EFieldAccess (EVar "o") "voIface")) (EIf (EVar "otherwise") (EApp (EApp (EVar "lookupIfaceById") (EVar "id")) (EVar "rest")) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "ifaceFromDictApps" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PendingDictApp")) (TyCon "IfaceRef"))))
(DFunDef false "ifaceFromDictApps" (PWild (PList)) (EVar "ifaceRefNone"))
(DFunDef false "ifaceFromDictApps" ((PVar "id") (PCons (PVar "app") (PVar "rest"))) (EMatch (EApp (EApp (EApp (EVar "ifaceAtMonoId") (EVar "id")) (EFieldAccess (EVar "app") "pdaMonos")) (EFieldAccess (EVar "app") "pdaIfaces")) (arm (PCon "Some" (PVar "ir")) () (EVar "ir")) (arm (PCon "None") () (EApp (EApp (EVar "ifaceFromDictApps") (EVar "id")) (EVar "rest")))))
(DTypeSig false "ifaceAtMonoId" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "IfaceRef")) (TyApp (TyCon "Option") (TyCon "IfaceRef"))))))
(DFunDef false "ifaceAtMonoId" (PWild (PList) PWild) (EVar "None"))
(DFunDef false "ifaceAtMonoId" (PWild PWild (PList)) (EVar "None"))
(DFunDef false "ifaceAtMonoId" ((PVar "id") (PCons (PVar "m") (PVar "ms")) (PCons (PVar "i") (PVar "is"))) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TVar" (PVar "cell")) () (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "tyvarId") (EVar "cell")) (EVar "id")) (EBinOp "/=" (EFieldAccess (EVar "i") "irName") (ELit (LString "")))) (EApp (EVar "Some") (EVar "i")) (EApp (EApp (EApp (EVar "ifaceAtMonoId") (EVar "id")) (EVar "ms")) (EVar "is")))) (arm PWild () (EApp (EApp (EApp (EVar "ifaceAtMonoId") (EVar "id")) (EVar "ms")) (EVar "is")))))
(DTypeSig false "ifaceForConstraintId" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyCon "IfaceRef"))))
(DFunDef false "ifaceForConstraintId" ((PVar "mctx") (PVar "id")) (EApp (EApp (EVar "ifaceForConstraintIdGo") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls") "items") "value")))
(DTypeSig false "ifaceForConstraintIdGo" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "IfaceRef"))))
(DFunDef false "ifaceForConstraintIdGo" (PWild (PList)) (EVar "ifaceRefNone"))
(DFunDef false "ifaceForConstraintIdGo" ((PVar "id") (PCons (PVar "o") (PVar "rest"))) (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpMethodOcc" PWild PWild (PVar "occ") PWild) () (EMatch (EApp (EVar "normalize") (EVar "occ")) (arm (PCon "TVar" (PVar "cell")) () (EIf (EBinOp "==" (EApp (EVar "tyvarId") (EVar "cell")) (EVar "id")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") (EApp (EApp (EVar "ifaceForConstraintIdGo") (EVar "id")) (EVar "rest")))) (arm PWild () (EApp (EApp (EVar "ifaceForConstraintIdGo") (EVar "id")) (EVar "rest"))))) (arm (PCon "OpExactReturn" (PVar "request")) () (EMatch (EApp (EVar "normalize") (EFieldAccess (EVar "request") "mrrOccurrence")) (arm (PCon "TVar" (PVar "cell")) () (EIf (EBinOp "==" (EApp (EVar "tyvarId") (EVar "cell")) (EVar "id")) (EFieldAccess (EVar "request") "mrrIface") (EApp (EApp (EVar "ifaceForConstraintIdGo") (EVar "id")) (EVar "rest")))) (arm PWild () (EApp (EApp (EVar "ifaceForConstraintIdGo") (EVar "id")) (EVar "rest"))))) (arm (PCon "OpProjected") () (EApp (EApp (EVar "ifaceForConstraintIdGo") (EVar "id")) (EVar "rest"))) (arm (PCon "OpNumLit" (PVar "occ")) () (EMatch (EApp (EVar "normalize") (EVar "occ")) (arm (PCon "TVar" (PVar "cell")) () (EIf (EBinOp "==" (EApp (EVar "tyvarId") (EVar "cell")) (EVar "id")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") (EApp (EApp (EVar "ifaceForConstraintIdGo") (EVar "id")) (EVar "rest")))) (arm PWild () (EApp (EApp (EVar "ifaceForConstraintIdGo") (EVar "id")) (EVar "rest")))))))
