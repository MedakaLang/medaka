# META
source_lines=3042
stages=DESUGAR,MARK
# SOURCE
-- tc_solve: one solving judgment over one goal store, above the entailment core: the exact-return
-- and method-return solver (`solveExactReturn*`, the method-return predicate and its templates);
-- improvement and determination by the unique instance, with the module-end refiling of the
-- determined rows (`refileDeterminedRows`); instance selection for the judgments above entailment
-- (the three rows `rigidHeadInstanceContext`, `answeredOnlyByBindingHead`,
-- `residualSelectionStable`); the goal store, its dict-application reads (`dictAppsSince`) and the
-- solving walks' discharge memo (`pushGoal`, `walkGoalJudged`, `walkGoalFollowed`); and the
-- evidence routes a solved goal answers with (the call-slot route family `routeOf`,
-- `routesOfMonosTop`, `routesOfMonosTopV`, `topRouteV`; the method-predicate, recursive-dictionary,
-- exact-return and numeric-return routes). Entailment and the route walk are `tc_solve_entail`;
-- predicate-slot, dict-arity and constraint registration and the residual walk at binders are
-- `tc_solve_check`.
--
-- Spec: DICT section 3, section 4.2, section 5; TYPECHECK-CONTRACTS section 3.
--
-- Placement: declarations are placed by R1-R6 of the Phase 4 module table,
-- compiler/ARCHITECTURE-PLAYBOOK.md section 6.
-- Closure rule: this module may not import `types.typecheck`, nor any of `tc_solve_check`,
-- `tc_shadow`, `tc_grants`, `tc_effects`, `tc_occurrence`, `tc_mark`, `tc_groups`, `tc_pat`,
-- `tc_infer_records`, `tc_infer`, `tc_elab`, `tc_global`, `tc_stamp`, `tc_module`.

import frontend.route.{instanceRoute}
import types.tc_types.{
  methodPredicateSlotsFor,
  MethodInstantiationSubst(..),
  siteFor,
  Provenance(..),
  OblProjection(..),
  GoalReach(..),
  GoalPayload(..),
  HeadUse(..),
  GivenProvenance(..),
  AdmittedAnswer(..),
  BuiltinClass(..),
  EvDest(..),
  GoalKind(..),
  GoalWindow(..),
  GraphMarks(..),
  MethodReturnMemoView(..),
  MethodReturnResolution(..),
  MethodReturnTraceEntry(..),
  MethodReturnTraceStage(..),
  MethodTemplateGivenResult(..),
  Obligation(..),
  PendingDictApp(..),
  PredicateSlot(..),
  PredicateSlotArgs(..),
  SiteCtx(..),
  SiteKind(..),
  SolvedGoalEntry(..),
  Undetermined(..),
  UObligation(..),
  DynCtx,
  dynFor,
  GivenEntry,
  GraphCtx,
  ImplEnv,
  ImplRow(..),
  LocalAbs,
  MethodPredicateSlot,
  WalkMemo(..),
  MethodPredicateTemplate,
  MethodReturnRequest,
  MethodRow,
  MethodSchemeRow,
  MethodTrackedInstantiation,
  ModuleCtx,
  NumAnchorTestObservation,
  PendingEntry(..),
  PendingMethodDict,
  RecDictApp(..),
  ReqWalk,
}
import types.tc_mono.{
  allConcreteHeads,
  typeArgKey,
  authCellsIn,
  effectCells,
  anyListM,
  cohApply,
  cohCommonInstance,
  cohOverlap,
  cohOverlapGo,
  dedupI,
  headTyconNameMono,
  cohEqMono,
  tySubsumesV,
  headsUnifier,
  matchEqMono,
  matchOneSided,
  matchStep,
  matchTyMono,
  monoHeadIsDecl,
  mintMarks,
  monoMintedBefore,
  monoSameGiven,
  monoSizes,
  monoTyvarIds,
  monoUnboundIds,
  monoVarCells,
  monoVecSameGiven,
  monoVectorClosed,
  peelQual,
  rigidSigPairs,
  sigCellsOf,
  sigRigidBindings,
  stripArrows,
  stripTyConstraints,
  substMono,
  tconBuiltin,
  tyvarId,
  walkMonosRenamed,
  walkMonosSame,
  unrigidSig,
}
import types.tc_state.{
  currentScopeStore,
  distinctCells,
  mctxAt,
  moduleWindow,
  wMark,
}
import types.publish.{GraphFacts(..)}
import types.effect_authority.{authTop, authvarDomain, linkAuthvar}
import types.tc_env.{
  ifaceTabKey,
  tyTabKey,
  ieRowInst,
  ieRowOfIface,
  ieRowsAll,
  instRefMid,
  instRefSeq,
  anyArgMentions,
  dispatchTyparams,
  ieIfaceHeadRows,
  ieRowIfaceMatches,
  ieRowOfIface,
  ieRowsAll,
  ieRowTys,
  instRefSeq,
  methodArgs,
  methodRowIface,
  methodRowTestIface,
  methodSlotKey,
  originMethodName,
  sameIfaceDecl,
}
import types.tc_scope.{methodAdmittedHere, methodVisibleHere}
import types.tc_unify.{
  openScope,
  atDepthOf,
  enterLevel,
  equateIndices,
  equateHead,
  exitLevel,
  freshVar,
  instantiateMethodTracked,
  monoUnboundVarLevels,
  predicateSlotArgs,
  resolveClosedJoins,
  resolveShapedJoins,
  settleFieldReads,
  settleReadyReads,
  unify,
  unifyIn,
}
import types.tc_decls_types.{reqTyToMono}
import types.tc_solve_givens.{
  annotatedTypesAt,
  answersAsItStands,
  contextVarsAt,
  givenEvidence,
  givenFor,
  givenRoute,
  givensOnChain,
  goalGivenAt,
  ifaceVectorsAt,
  noteAssumption,
  predicateSlotKnownArgs,
  predicateSupers,
  projectedGivenOf,
  slotStates,
}
import types.tc_solve_entail.{
  goalVectorClosed,
  hasOpenIndex,
  rowHoldsAt,
  selectedHeadDiffers,
  determinedGoalInstance,
  directSuperGoals,
  enteredGoalKey,
  freshRowHeads,
  goalCandidates,
  goalHeadCon,
  goalIsProjection,
  goalRows,
  ieSelectRowByIface,
  paramMonoOf,
  positionBindings,
  repeatedBindings,
  reqWalkMemo,
  reqWalkStart,
  rowFollowUps,
  firstMeeting,
  noGoalsMet,
  selectionDepth,
  routeOfD,
  rowCountsFor,
  rowHeadMatches,
  rowTakesGoal,
  rowTypesMatch,
  rowHeadMatchesByBinding,
  rowRouteKey,
  selectedCallSupers,
  selectedRowReqMatch,
  stableGoalReach,
  findMatchingImplReqsU,
}
import types.solver_contract.{
  SolverFailure(..),
  ClassPredicate(..),
  GoalOrigin(..),
  Instantiation(..),
  InstantiationArgument(..),
  SolverBlocker(..),
  SolverOutcome(..),
  Wanted(..),
}
import frontend.ast.{
  ImplSource(..),
  TyConOrigin(..),
  Ns(..),
  Lit(..),
  Expr(..),
  Decl(..),
  EvEntry(..),
  EvId(..),
  EvVal(..),
  IfaceMethod(..),
  ImplMethod(..),
  Loc(..),
  Require(..),
  Route(..),
  Ty(..),
  mkIdent,
  tyConBuiltin,
}
import types.effect_rows.{
  EffRow(..), atomKey, atomLabelOf, labelKey, pureRow, rowFlat
}
import types.evidence.{
  SolverEvidence(..),
  PrerequisiteEvidence(..),
  RequestInstanceId(..),
  ScopeId(..),
  SuperEvidence(..),
  goalIdForDestination,
}
import types.registry.{
  HeadKey(..),
  regKeyOfTab,
  regKeyRender,
}
import types.repr.{
  IfaceRef(..),
  Mono(..),
  Tyvar(..),
  lookupAssocI,
  normalize,
  ppGoal,
  tupleSpine,
}
import map.{Map}
import support.name_index.{niFromPairs}
import support.ordmap.{
  omEmpty, omFromNames, omHasKey, omInsert, omLookup, omSize, OrdMap
}
import support.util.{
  allList,
  anyList,
  dedup,
  endsWith,
  eqStr,
  filterList,
  isEmptyL,
  isNonEmptyL,
  zipL,
  listLen,
  lookupAssoc,
  orElseOpt,
  reverseL,
  splitOnChar,
}
import list.{filterMap, get, head, indexed, mapAccum, reverse, sort, zip}
import types.evidence_complete.{innerNone}
import types.scopes as Scopes
import map as IdMap
import types.scopes.{ScopeOwner(..)}

export
goalKindTag : GoalKind -> Int
goalKindTag GKReturnSite = 0
goalKindTag GKArgStamp = 1
goalKindTag GKBinopSite = 3
goalKindTag GKUnopSite = 4
goalKindTag GKArithSite = 5
goalKindTag GKDictApp = 6
goalKindTag GKMethodDict = 7
goalKindTag GKRecDictApp = 8

export
pushGoal : GraphCtx -> Obligation -> Unit
pushGoal gctx o =
  let g = gctx.graphRun
  g.goals := o :: g.goals.value
  g.goalsN := g.goalsN.value + 1

export
pushDictApp : GraphCtx -> PendingDictApp -> Unit
pushDictApp gctx app = pushGoal gctx Obligation {
  oKind = GKDictApp,
  oDest = EvRoutes app.pdaRoutesRef,
  oEv = app.pdaEv,
  oNode = app.pdaEv,
  oEncl = app.pdaEncl,
  oLoc = app.pdaLoc,
  oScope = app.pdaScope,
  oPayload = GPDictApp app,
  oInner = Ref innerNone,
}

-- the goals recorded since `mark` (a length of the channel: a module's start mark
-- from `GraphMarks`, or a `let`/SCC bracket's own), newest first
export
goalsSince : GraphCtx -> Int -> List Obligation
goalsSince gctx mark =
  moduleWindow gctx.graphRun.goalsN.value mark gctx.graphRun.goals.value

export
goalsOfKindIn : GoalKind -> List Obligation -> List Obligation
goalsOfKindIn k gs = filterList (o => goalKindTag o.oKind == goalKindTag k) gs

export
siteEntry : Obligation -> List PendingEntry
siteEntry o = match o.oPayload
  GPSite name m site =>
    [PendingEntry name (evCell o.oDest) m o.oEncl site o.oLoc o.oScope o.oEv]
  _ => []

evCell : EvDest -> Ref Route
evCell (EvRoute r) = r
evCell (EvRoutes _) = Ref RNone

export
arithEntry : Obligation -> List (Ref Route, Mono)
arithEntry o = match o.oPayload
  GPArith m => [(evCell o.oDest, m)]
  _ => []

export
dictAppsSince : GraphCtx -> Int -> List PendingDictApp
dictAppsSince gctx mark = dictAppsIn (goalsSince gctx mark)

dictAppsIn : List Obligation -> List PendingDictApp
dictAppsIn gs = flatMap dictAppEntry gs

export
dictAppEntry : Obligation -> List PendingDictApp
dictAppEntry o = match o.oPayload
  GPDictApp a => [a]
  _ => []

export
methodDictEntry : Obligation -> List PendingMethodDict
methodDictEntry o = match o.oPayload
  GPMethodDict d => [d]
  _ => []

export
recDictAppEntry : Obligation -> List RecDictApp
recDictAppEntry o = match o.oPayload
  GPRecDictApp r => [r]
  _ => []

-- a bracket's mark: the channel's length now (what `wMark` was for the dict-app channel)
export
goalsMark : GraphCtx -> Unit -> Int
goalsMark gctx _ = gctx.graphRun.goalsN.value

methodReturnOrigin : ModuleCtx -> Option Loc -> GoalOrigin
methodReturnOrigin mctx loc =
  let moduleId = mctx.mcCells.currentModuleRef.value
  let binding =
    if mctx.mcCells.currentFn.value == "" then
      None
    else
      mkIdent NsValue (OriginModule moduleId) mctx.mcCells.currentFn.value
  GoalOrigin {
    location = loc,
    moduleId = moduleId,
    binding = binding,
  }

methodReturnInstantiation : ModuleCtx ->
  MethodReturnRequest ->
  Option Instantiation
methodReturnInstantiation mctx request = match (
  methodReturnPredicate mctx.mcGraph request,
  request.mrrGoalEv,
)
  (Some predicate, Some destination) => Some Instantiation {
    body = request.mrrQualifiedBody,
    force = pureRow,
    arguments = [
      InstantiationArgument {
        formal = Scopes.binderAt request.mrrScope 0,
        wanted = Wanted {
          id = goalIdForDestination destination,
          predicate = predicate,
          origin = methodReturnOrigin mctx request.mrrLoc,
          scope = request.mrrScope,
          destination = destination,
        },
      },
    ],
  }
  _ => None

methodReturnPredicate : GraphCtx -> MethodReturnRequest -> Option ClassPredicate
methodReturnPredicate gctx request =
  methodReturnPredicateFromTemplate
    gctx
    request.mrrPredicateTemplate
    request.mrrTyparams
    request.mrrOmitted
    request.mrrScope

-- A complete template is the goal.  An incomplete one is answered first by the
-- unique given matching its present positions; failing that, each absent position
-- is the occurrence's own [omitted] variable (DICT-SEMANTICS §5), for §3 to
-- determine or the boundary to reject.
methodReturnPredicateFromTemplate : GraphCtx ->
  MethodPredicateTemplate ->
  List String ->
  List (String, Mono) ->
  ScopeId ->
  Option ClassPredicate
methodReturnPredicateFromTemplate gctx template typarams omitted scope =
  match methodPredicateTemplateArgs template.mptArguments
    Some arguments => Some ClassPredicate {
      predicateInterface = template.mptInterface,
      predicateArguments = arguments,
    }
    None => match uniqueMethodTemplateGiven template (givensOnChain gctx scope)
      Some given => Some ClassPredicate {
        predicateInterface = template.mptInterface,
        predicateArguments = predicateSlotKnownArgs given.geSlot.psArgs,
      }
      None =>
        map
          (arguments => ClassPredicate {
            predicateInterface = template.mptInterface,
            predicateArguments = arguments,
          })
          (methodPredicateTemplateArgs
            (fillOmittedTemplateArgs typarams template.mptArguments omitted))

-- [arguments] with each absent position read from [omitted] by its typaram name.
fillOmittedTemplateArgs : List String ->
  List (Option Mono) ->
  List (String, Mono) ->
  List (Option Mono)
fillOmittedTemplateArgs (param :: params) (argument :: arguments) omitted =
  orElseOpt argument (lookupAssoc param omitted)
    :: fillOmittedTemplateArgs params arguments omitted
fillOmittedTemplateArgs _ arguments _ = arguments

export
methodReturnArgs : GraphCtx -> MethodReturnRequest -> Option (List Mono)
methodReturnArgs gctx request =
  map
    (predicate => predicate.predicateArguments)
    (methodReturnPredicate gctx request)

export
methodReturnWanted : ModuleCtx -> MethodReturnRequest -> Option Wanted
methodReturnWanted mctx request = match methodReturnInstantiation mctx request
  Some (Instantiation { arguments = [argument], ... }) => Some argument.wanted
  _ => None

-- an interface occurrence whose identity is not (yet) recoverable at the site.
--
-- `recordCallObligations` and `recordSchemeCallObligations` carry an `IfaceRef`
-- end to end (a `funPredicateSlotsRef` slot names its `IfaceRef`,
-- `schemeObligationsRef`'s payload is `List VecObl`), so neither mints a bare goal.
-- What is LEFT — grep this name for the live worklist, do not trust this list:
--   * `recordImplObligation`'s METHOD-OCCURRENCE goal, which is a decl-layer /
--     occurrence-layer reconciliation and not a table widening.  Owned by #1507, and
--     it is the LAST condition on deleting the bare compatibility leg.
export
ifaceRefBare : String -> IfaceRef
ifaceRefBare n = IfaceRef { irName = n, irOrigin = OriginUnresolved }

-- The ABSENT-interface sentinel: the empty name means "this slot has no recoverable
-- interface", and every reader tests it and skips.  It is
-- deliberately NOT spelled `ifaceRefBare ""`: that name is the residual worklist for a
-- goal whose identity is UNRECOVERABLE, and "no interface at all" is a different fact
-- that must not pollute the grep.
export
ifaceRefNone : IfaceRef
ifaceRefNone = IfaceRef { irName = "", irOrigin = OriginUnresolved }

-- THE ONLY legal reader of an obligation's dispatch vector — total over both
-- `OblProjection` arms.  See `OblProjection` for why the impl channel's projection
-- cannot be hoisted to record time.
export
uOblArgs : GraphCtx -> UObligation -> List Mono
uOblArgs gctx o = match o.oblProj
  OpProjected => o.pred.args
  OpMethodOcc typarams mty occ omitted =>
    occurrenceDispatchMonos typarams mty occ omitted
  OpExactReturn request => optionOr [] (methodReturnArgs gctx request)
  OpNumLit _ => o.pred.args

sameTraceEvId : EvId -> EvId -> Bool
sameTraceEvId (EvId moduleA ordinalA) (EvId moduleB ordinalB) =
  moduleA == moduleB && ordinalA == ordinalB

export
noteMethodReturnTrace : ModuleCtx ->
  MethodReturnTraceStage ->
  MethodReturnRequest ->
  Option Route ->
  List Route ->
  Unit
noteMethodReturnTrace mctx stage request route prerequisites =
  match mctx.mcGraph.trace
    Some sink =>
      if sink.tsMethodReturnEnabled then
        let (qualifiedBody, wanted) =
          match methodReturnInstantiation mctx request
            Some (Instantiation { body = body, arguments = [InstantiationArgument { wanted = carried, ... }], ... }) =>
              (Some body, Some carried)
            _ => (None, None)
        sink.tsMethodReturnEntries :=
          MethodReturnTraceEntry {
              mrtStage = stage,
              mrtInterface = request.mrrIface,
              mrtMethod = request.mrrName,
              mrtArguments = methodReturnArgs mctx.mcGraph request,
              mrtScope = request.mrrScope,
              mrtOrigin = request.mrrLoc,
              mrtGoal = request.mrrGoalEv,
              mrtPublished = None,
              mrtQualifiedBody = qualifiedBody,
              mrtWanted = wanted,
              mrtOutcome =
                map
                  (resolution => resolution.mrrOutcome)
                  request.mrrResolution.value,
              mrtRoute = route,
              mrtPrerequisites = prerequisites,
            }
            :: sink.tsMethodReturnEntries.value
    None => ()

export
goalKindName : GoalKind -> String
goalKindName GKReturnSite = "GKReturnSite"
goalKindName GKArgStamp = "GKArgStamp"
goalKindName GKBinopSite = "GKBinopSite"
goalKindName GKUnopSite = "GKUnopSite"
goalKindName GKArithSite = "GKArithSite"
goalKindName GKDictApp = "GKDictApp"
goalKindName GKMethodDict = "GKMethodDict"
goalKindName GKRecDictApp = "GKRecDictApp"

-- The marks of the module being processed (the head of `moduleRanges`); all zeros
-- before any module started, which is the whole graph.
export
currentModuleMarks : GraphCtx -> Unit -> GraphMarks
currentModuleMarks gctx _ = match gctx.graphRun.moduleRanges.value
  (_, m) :: _ => m
  [] => GraphMarks { mGoals = 0, mNumlit = 0 }

-- Has the obligation walk [walk] already checked goal [iface] [args], entered with
-- the fuel [walk] has left?
export
walkGoalJudged : GraphCtx -> ReqWalk -> IfaceRef -> List Mono -> Bool
walkGoalJudged gctx walk iface args =
  let memo = reqWalkMemo walk
  anyListM
    (walkGoalRenamed gctx memo iface args)
    (optionOr [] (omLookup (enteredGoalKey walk) memo.wmJudged.value))

export
noteWalkGoalJudged : ReqWalk -> IfaceRef -> List Mono -> Unit
noteWalkGoalJudged walk iface args =
  let memo = reqWalkMemo walk
  let key = enteredGoalKey walk
  memo.wmJudged :=
    omInsert
      key
      ((iface, args) :: optionOr [] (omLookup key memo.wmJudged.value))
      memo.wmJudged.value

-- The residuals [solve] finds below the goal [iface] [args], which [walk] has just
-- entered: the recorded ones if this walk already solved that goal, otherwise
-- [solve]'s, deduplicated and recorded when they can be reused.  Deduplicating
-- keeps the first occurrence of each goal, so a goal the walk reaches along many
-- paths is one residual and the result stays as large as the distinct goals.
export
solvedOnWalk : ModuleCtx ->
  ReqWalk ->
  IfaceRef ->
  List Mono ->
  (Unit -> List (IfaceRef, List Mono)) ->
  List (IfaceRef, List Mono)
solvedOnWalk mctx walk iface args solve =
  let memo = reqWalkMemo walk
  let key = enteredGoalKey walk
  let entries = optionOr [] (omLookup key memo.wmSolved.value)
  match filterList (e => walkGoalSame e.sgeIface e.sgeGoals iface args) entries
    entry :: _ => entry.sgeResiduals
    [] =>
      let (reusable, found) =
        solvedReusably mctx (goals => flatMap snd goals) solve
      let residuals = dedupWalkGoals found
      if reusable then
        let entry = SolvedGoalEntry {
          sgeIface = iface,
          sgeGoals = args,
          sgeResiduals = residuals,
        }
        memo.wmSolved :=
          omInsert
            key
            (entry :: optionOr [] (omLookup key memo.wmSolved.value))
            memo.wmSolved.value
      residuals

-- Runs [act] and says whether its result can stand for running it again: no type or
-- effect variable it minted is in the types [monosOf] reads off the result.  A second
-- run would mint fresh ones in their place.  Variables minted only to test a unification
-- do not reach the result.
export
solvedReusably : ModuleCtx -> (a -> List Mono) -> (Unit -> a) -> (Bool, a)
solvedReusably mctx monosOf act =
  let marks = mintMarks mctx.mcGraph
  let result = act ()
  (allList (monoMintedBefore marks) (monosOf result), result)

-- [goals] with each goal kept at its first occurrence (`walkGoalSame`).
dedupWalkGoals : List (IfaceRef, List Mono) -> List (IfaceRef, List Mono)
dedupWalkGoals goals = dedupWalkGoalsGo goals omEmpty []

dedupWalkGoalsGo : List (IfaceRef, List Mono) ->
  OrdMap (List (IfaceRef, List Mono)) ->
  List (IfaceRef, List Mono) ->
  List (IfaceRef, List Mono)
dedupWalkGoalsGo [] _ acc = reverse acc
dedupWalkGoalsGo ((iface, args) :: rest) seen acc =
  let key = "\{iface.irName}#\{intToString (monoSizes args)}"
  let bucket = optionOr [] (omLookup key seen)
  if anyListM (g => walkGoalSame (fst g) (snd g) iface args) bucket then
    dedupWalkGoalsGo rest seen acc
  else
    dedupWalkGoalsGo
      rest
      (omInsert key ((iface, args) :: bucket) seen)
      ((iface, args) :: acc)

-- Has the prerequisite walk [walk] already followed the goal [iface] [args] it has
-- just entered?
export
walkGoalFollowed : GraphCtx -> ReqWalk -> IfaceRef -> List Mono -> Bool
walkGoalFollowed gctx walk iface args =
  let memo = reqWalkMemo walk
  anyListM
    (walkGoalRenamed gctx memo iface args)
    (optionOr [] (omLookup (enteredGoalKey walk) memo.wmFollowed.value))

export
noteWalkGoalFollowed : ReqWalk -> IfaceRef -> List Mono -> Unit
noteWalkGoalFollowed walk iface args =
  let memo = reqWalkMemo walk
  let key = enteredGoalKey walk
  memo.wmFollowed :=
    omInsert
      key
      ((iface, args) :: optionOr [] (omLookup key memo.wmFollowed.value))
      memo.wmFollowed.value

-- Two goals are one entry of a solving walk's memo when they are one predicate
-- (`monoVecSameGiven`) with the same authorities as well.  A recorded residual is
-- built from its goal's own types, and `monoSameGiven` equates every authority
-- index, so a goal that differs only in one must not be answered by another's
-- entry.
walkGoalSame : IfaceRef -> List Mono -> IfaceRef -> List Mono -> Bool
walkGoalSame iface args otherIface otherArgs =
  sameIfaceDecl iface otherIface && walkMonosSame args otherArgs

-- Two goals of one walk that are one up to the variables the walk itself minted.
walkGoalRenamed : GraphCtx ->
  WalkMemo ->
  IfaceRef ->
  List Mono ->
  (IfaceRef, List Mono) ->
  Bool
walkGoalRenamed gctx memo iface args (otherIface, otherArgs) =
  sameIfaceDecl iface otherIface
    && walkMonosRenamed gctx memo.wmMarks args otherArgs

export
isLocalAbsName : String -> Bool
isLocalAbsName n = endsWith "$lb" n

-- The name a candidate local was written with (`f` for `f$m$d$3$lb`); `$` never occurs in
-- a source identifier.
export
localSourceName : String -> String
localSourceName name
  | isLocalAbsName name = match splitOnChar '$' name
    first :: _ => first
    [] => name
  | otherwise = name

-- One dictionary application of a local: each slot's predicate at the occurrence's
-- instantiation [subst], its rows and authorities included (empty for a recursive use,
-- whose predicate is the binder's own), solved in the occurrence's scope.  [at] is the occurrence's span and
-- [occurrence] its type.
export
pushLocalDictApp : ModuleCtx ->
  String ->
  EvId ->
  LocalAbs ->
  MethodInstantiationSubst ->
  ScopeId ->
  Option Loc ->
  Mono ->
  Unit
pushLocalDictApp mctx name ev la subst useScope at occurrence =
  let monos = map (localSlotLead mctx subst) la.laSlots
  pushDictApp mctx.mcGraph PendingDictApp {
    pdaRoutesRef = Ref [],
    pdaEv = ev,
    pdaMonos = monos,
    pdaIfaces = map (s => s.psIface) la.laSlots,
    pdaArgVecs = map (localSlotArgs mctx subst) la.laSlots,
    pdaEncl = mctx.mcCells.currentFn.value,
    pdaLoc = mctx.mcLoc,
    pdaAt = at,
    pdaScope = useScope,
    pdaCallee = localSourceName name,
    pdaOccurrence = occurrence,
  }

localSlotArgs : ModuleCtx ->
  MethodInstantiationSubst ->
  PredicateSlot ->
  List Mono
localSlotArgs mctx subst slot = match slot.psArgs
  PSArgsKnown args => map (atInstantiation mctx subst) args
  PSArgsUnknown => [localSlotLead mctx subst slot]

atInstantiation : ModuleCtx -> MethodInstantiationSubst -> Mono -> Mono
atInstantiation mctx subst t =
  substMono
    mctx.mcGraph
    subst.misTypeSubst
    subst.misEffectSubst
    subst.misAuthSubst
    t

localSlotLead : ModuleCtx -> MethodInstantiationSubst -> PredicateSlot -> Mono
localSlotLead mctx subst slot = match slot.psArgs
  PSArgsKnown (a :: _) => atInstantiation mctx subst a
  _ => match slot.psBoundIds
    id :: _ =>
      optionOrElse (_ => freshVar mctx ()) (lookupAssocI id subst.misTypeSubst)
    [] => freshVar mctx ()

-- #1539 / DICT §8 I7 qualification 4: THE GATE.  True iff the declaration list this
-- pass treats as the PRELUDE declares this built-in class (with ≥1 method — see
-- `builtinClassesGo`).  This is the question I7 qualification 4 requires before a
-- synthetic operator/literal predicate may be synthesized at all; the registration test,
-- which the three gate sites asked until #1539, answers the *different* question "is
-- SOME interface spelled `Num` registered anywhere in this program", over a table any
-- user declaration writes to.
--
-- It is a record projection, so it is strictly CHEAPER than the `omHasKey` it
-- replaces — that test's own doc-comment records that it is on the
-- per-operator / per-numeric-literal hot path (#147), and this change moves it from
-- O(log n) to O(1) rather than the other way.
export
builtinClassPresent : GraphCtx -> BuiltinClass -> Bool
builtinClassPresent gctx BNum =
  gctx.crossRun.builtinClassesRef.value.bcNumPresent
builtinClassPresent gctx BEq = gctx.crossRun.builtinClassesRef.value.bcEqPresent
builtinClassPresent gctx BOrd =
  gctx.crossRun.builtinClassesRef.value.bcOrdPresent
builtinClassPresent gctx BSemigroup =
  gctx.crossRun.builtinClassesRef.value.bcSemigroupPresent

-- S2-DECL (d) at the occurrence of [name] whose instantiated method type is [mono]:
-- each admitted declaration asked through its own parameter vector, read off its own
-- declared method type, and its own interface's instances (the (b) pairing).
export
admittedSelection : SiteCtx -> ImplEnv -> String -> Mono -> AdmittedAnswer
admittedSelection sx env name mono =
  let visible = methodVisibleHere sx.sxModule name
  let answers =
    map
      (admittedDeclAnswer sx env visible mono)
      (methodAdmittedHere sx.sxModule name)
  if anyList isUndecided answers then
    Undecided
  else match filterList isSelection answers
    [] => SelectsNothing
    [one] => routableSelection sx.sxModule name one
    _ => Undecided

-- A selected declaration with its own method-level constraints is unroutable: an
-- admitted-set occurrence records no method dictionaries (`recordMethodDicts` reads
-- the one declaration `methodIfaceHere` names, and an admitted spelling names none),
-- so committing to it would leave those constraints unrouted for every engine.
routableSelection : ModuleCtx -> String -> AdmittedAnswer -> AdmittedAnswer
routableSelection mctx name (answer@(Selects iface _ _)) =
  let key = methodSlotKey iface (originMethodName mctx name)
  match methodPredicateSlotsFor mctx.mcCells key
    Some (_ :: _) => Unroutable iface
    _ => answer
routableSelection _mctx _ answer = answer

admittedDeclAnswer : SiteCtx ->
  ImplEnv ->
  List MethodRow ->
  Mono ->
  IfaceRef ->
  AdmittedAnswer
admittedDeclAnswer sx env visible mono ir =
  match admittedDeclGoal visible mono ir
    Some (iface, goals) => match goalHeadCon goals
      None => Undecided
      Some _ => match ieSelectRowByIface sx env iface goals
        Some row => Selects iface row goals
        None => SelectsNothing
    None => Undecided

-- The goal an occurrence of method type [mono] poses to the admitted declaration of
-- [ir] among the [visible] ones: that declaration's own parameter vector, or `None`
-- when the occurrence does not match its declared type.
export
admittedDeclGoal : List MethodRow ->
  Mono ->
  IfaceRef ->
  Option (IfaceRef, List Mono)
admittedDeclGoal visible mono ir = do
  row <- find (r => ieRowIfaceMatches (methodRowIface r) ir) visible
  let (iface, typarams, mty, _) = row.mrEntry
  subst <- matchTyMono mty mono
  Some (iface, map (paramMonoOf subst) typarams)

isUndecided : AdmittedAnswer -> Bool
isUndecided Undecided = True
isUndecided _ = False

isSelection : AdmittedAnswer -> Bool
isSelection (Selects _ _ _) = True
isSelection _ = False

-- [base] plus each variable of [args] whose level is below [level].
export
outerRigidIds : Option Int -> List Mono -> OrdMap Unit -> OrdMap Unit
outerRigidIds outerBelow args base =
  omFromNames (map intToString (enclosingVarIds outerBelow args)) base

-- The variables of [args] an enclosing binder owns: those below [outerBelow].
-- A boundary with no enclosing binder (`None`) has none.
export
enclosingVarIds : Option Int -> List Mono -> List Int
enclosingVarIds None _ = []
enclosingVarIds (Some level) args =
  map fst (filterList (p => snd p < level) (flatMap monoUnboundVarLevels args))

-- A local boundary's goals are improved and determined before it generalizes, as a
-- top-level group's are (DICT-SEMANTICS §3 "When"), so its scheme is built from the
-- settled type.  Determination binds none of [chosenByUses], the variables of the types
-- the boundary binds that what follows it still chooses.  A variable below the
-- just-exited level is an enclosing binder's to settle: it takes part in improvement
-- as a constant, and a goal that mentions one is not determined here, since what it
-- becomes can still tell two instances apart.  Neither kind is rigid: an instance or a
-- predicate in scope that answers a goal at some choice of them is counted.
export
settleLocalGoals : DynCtx -> OrdMap Unit -> List UObligation -> Unit
settleLocalGoals _ _ [] = ()
settleLocalGoals dyn chosenByUses goals =
  let gctx = dyn.dcModule.mcGraph
  let outerBelow = Some (dyn.dcModule.mcCells.currentLevel.value + 1)
  let outer = outerRigidIds outerBelow (flatMap (uOblArgs gctx) goals) omEmpty
  improveHolding dyn outer omEmpty goals
  determineHolding
    dyn.dcModule
    HeldVars { hvConstant = chosenByUses, hvRigid = omEmpty }
    (filterList
      (o => isEmptyL (enclosingVarIds outerBelow (uOblArgs gctx o)))
      goals)
  equateGoalIndices dyn omEmpty goals

-- Gives each goal of [obls] that an instance answers whatever its open variables become
-- the equations that instance makes: where the head writes one variable twice, the
-- goal's two types are one type, effect rows and authority indices included, and so on
-- through the instance's prerequisites and its supers' (EFFECTS-SEMANTICS §6.9).
-- Improvement and determination compare no row, so this runs after them, once the
-- types they settle say which instance it is.  A row or an authority the head writes out
-- is the goal's too, where the goal's is still a variable.  A goal no instance answers so
-- and one predicate in scope has the types of is that predicate, rows and authorities
-- included.  [declared] are the variables of an annotation whose goals these are.
export
equateGoalIndices : DynCtx -> OrdMap Unit -> List UObligation -> Unit
equateGoalIndices dyn declared obls =
  each
    (o =>
      let args = map normalize (uOblArgs dyn.dcModule.mcGraph o)
      if hasOpenIndex args
        && not
          (posedByLocalUses
            dyn.dcModule.mcGraph
            (flatMap monoUnboundIds args)) then
        let at = mctxAt o.loc dyn.dcModule
        equateAnswered
          { dyn | dcModule = at }
          declared
          o.uoScope
          (o.pred.iface, args))
    obls

-- What predicate in scope answers the goal [iface args], or could once the
-- goal's variables have met the types a signature declares, which happens after its body.
data ScopeEvidence =
  | NoEvidence
  | EvidenceMayAnswer
  -- The one predicate in scope that could answer the goal, which has the goal's types
  -- and differs from it in rows or authorities.
  | EvidenceByTypes (List Mono)

-- A variable a declaration writes is no other type while its body is checked (DICT-SEMANTICS
-- §3), so a predicate at one such variable never answers a goal at another; [declared] adds
-- those of the annotation being closed.
scopeEvidence : ModuleCtx ->
  OrdMap Unit ->
  ScopeId ->
  IfaceRef ->
  List Mono ->
  ScopeEvidence
scopeEvidence mctx declared scope iface args =
  match ifaceVectorsAt mctx iface args scope
    [] => NoEvidence
    vectors =>
      let goalKey = map typeArgKey args
      let rigid =
        omFromNames (map intToString (contextVarsAt mctx scope)) declared
      let couldAnswer vector =
        isSome (headsUnifier mctx.mcGraph rigid args vector)
      match filterList couldAnswer vectors
        [] => NoEvidence
        [vector] if map typeArgKey vector == goalKey => EvidenceByTypes vector
        _ => EvidenceMayAnswer

equateAnswered : DynCtx ->
  OrdMap Unit ->
  ScopeId ->
  (IfaceRef, List Mono) ->
  Unit
equateAnswered dyn declared scope goal = go selectionDepth goal
  where
    met = noGoalsMet ()
    go depth (iface, args)
      | depth <= 0
        || not (hasOpenIndex args)
        || not (firstMeeting met depth iface args) = ()
      | otherwise = match scopeEvidence dyn.dcModule declared scope iface args
        EvidenceMayAnswer => ()
        EvidenceByTypes vector =>
          if isNone (answeringRow dyn.dcModule iface args) then
            each
              ((mine, given) => equateIndices dyn mine given)
              (zipL args vector)
        NoEvidence =>
          each (byInstance depth args) (answeringRow dyn.dcModule iface args)
    byInstance depth args row =
      each
        ((first, again) => equateIndices dyn first again)
        (repeatedGoalPairs (ieRowTys row) args)
      equateHead dyn (freshRowHeads dyn.dcModule row) args
      each
        ((below, vec) => go (depth - 1) (below, map normalize vec))
        (rowFollowUps (siteFor dyn.dcModule) row args)

-- The types of the goal [iface args], and of each goal below the instances that answer it
-- by its types, that a scheme carries: no evidence in scope answers one, and no instance
-- does whatever its open variables become.  A goal that a closed annotation states by its
-- types is carried as the annotation writes it.
export
goalsCarried : ModuleCtx -> ScopeId -> IfaceRef -> List Mono -> List Mono
goalsCarried mctx scope iface0 args0 = go selectionDepth (iface0, args0)
  where
    met = noGoalsMet ()
    go depth (iface, args)
      | goalVectorClosed args
        || answersAsItStands mctx iface args scope
        || goalIsProjection args (goalRows mctx iface args)
        || not (firstMeeting met depth iface args) = []
      | depth <= 0 = args
      | otherwise = match answeringRow mctx iface args
        None => match annotatedTypesAt mctx iface args scope
          [] => args
          stated => flatMap (v => v) stated
        Some row =>
          flatMap
            ((below, vec) => go (depth - 1) (below, map normalize vec))
            (rowFollowUps (siteFor mctx) row args)

-- The instance that answers the goal [iface args] at every choice of its open variables:
-- its head has the goal's shape as it stands, and every other head that unifies with the
-- goal is more general.
answeringRow : ModuleCtx -> IfaceRef -> List Mono -> Option ImplRow
answeringRow mctx iface args =
  let rows = goalRows mctx iface args
  if goalIsProjection args rows then
    None
  else
    let reached = filterList (rowHeadUnifies mctx args) rows
    let least row =
      rowTypesMatch args row
        && allList
          (other => tySubsumesV (ieRowTys other) (ieRowTys row))
          reached
    head (filterList least reached)

-- What the summary of a published binding reads of the graph [mctx] closed.
export
publicationFacts : ModuleCtx -> GraphFacts
publicationFacts mctx = GraphFacts {
  gfDomains = mctx.mcGraph.effectDomains.value,
  gfAnswering = answeringTypes mctx,
}

-- The heads of the program's instances that could answer the goal [iface args], and the
-- goals that those pose below them, with what answers these; and each open goal among them
-- that no instance could answer, as a program writes it.  An instance's own authority
-- there is read as the whole domain: the goal determines it.
answeringTypes : ModuleCtx -> IfaceRef -> List Mono -> (List Mono, List String)
answeringTypes mctx iface0 args0 =
  let (_, types) = answer (omEmpty, []) (iface0, args0)
  (types, goalsUnanswered mctx iface0 args0)
  where
    rows = ieRowsAll mctx.mcGraph.declEnvsRef.value.deImpls
    answer found (iface, args) =
      let able row =
        ieRowOfIface iface row && cohOverlap (freshRowHeads mctx row) args
      fold byRow found (filterList able rows)
    byRow (seen, types) row =
      let heads = freshRowHeads mctx row
      let instance = ieRowInst row
      let key = "\{instRefMid instance}#\{intToString (instRefSeq instance)}"
      if omHasKey key seen then
        (seen, types)
      else
        let posed = rowFollowUps (siteFor mctx) row heads
        let own = heads ++ flatMap snd posed
        each
          (cell => linkAuthvar cell (authTop (authvarDomain cell)))
          (IdMap.values (fold (acc t => authCellsIn t acc) IdMap.empty own))
        fold answer (omInsert key () seen, own ++ types) posed

-- An open goal met below an entry's: its text, and for each instance able to answer it the
-- goals that one poses, by key.
data PosedGoal = PosedGoal { pgText : String, pgAnswers : List (List String) }

-- The goal [iface0 args0] and each open goal below the instances able to answer it, less
-- those that an instance answers.  An instance answers a goal when each goal it poses there
-- is answered without it, so one that needs itself answers none: the answered goals are the
-- least set closed under the instances.  A closed goal has no row or authority left for an
-- instance to choose, and its own declaration answers for it.
goalsUnanswered : ModuleCtx -> IfaceRef -> List Mono -> List String
goalsUnanswered mctx iface0 args0 =
  let ((_, goals), _) = visit (omEmpty, []) (iface0, args0)
  let answered = answeredGoals goals omEmpty
  dedup
    (map
      (g => (snd g).pgText)
      (filterList (g => not (omHasKey (fst g) answered)) (reverseL goals)))
  where
    rows = ieRowsAll mctx.mcGraph.declEnvsRef.value.deImpls
    visit (seen, goals) (iface, args) =
      let text = ppGoal iface args
      let key = stringConcat (text :: declaredIn iface args)
      if goalVectorClosed args then
        ((seen, goals), None)
      else if omHasKey key seen then
        ((seen, goals), Some key)
      else
        let known = omInsert key () seen
        let ready =
          if monoSizes args > posedSizeLimit
            || omSize known > posedGoalLimit then
            []
          else
            filterMap (instanceAt iface args) rows
        let (below, answers) =
          mapAccum
            (st (row, common) =>
              mapAccum visit st (rowFollowUps (siteFor mctx) row common))
            (known, [])
            ready
        let (seenBelow, found) = below
        let posed = PosedGoal {
          pgText = text,
          pgAnswers = map (filterMap identity) answers,
        }
        ((seenBelow, found ++ ((key, posed) :: goals)), Some key)
    instanceAt iface args row =
      if ieRowOfIface iface row then
        map
          (common => (row, common))
          (cohCommonInstance (freshRowHeads mctx row) args)
      else
        None

-- How many goals below an entry's are followed, and how large a goal may be: an instance may
-- pose a larger goal than it answers.  One past either limit counts as unanswered.
posedGoalLimit : Int
posedGoalLimit = 1000

posedSizeLimit : Int
posedSizeLimit = 100

-- The declarations that the names of a goal's text stand for, in one order: two modules may
-- each declare a type or a label of one name.
declaredIn : IfaceRef -> List Mono -> List String
declaredIn iface args = declared iface.irOrigin iface.irName ifaceTabKey :: flatMap namesOf args
  where
    declared origin name tabKey =
      regKeyRender (regKeyOfTab (tabKey origin name))
    namesOf t = match normalize t
      TCon name origin => [declared origin name tyTabKey]
      TApp f a => namesOf f ++ namesOf a
      TFun a row b => namesOf a ++ rowNames row ++ namesOf b
      TQual a _ => namesOf a
      TEff row => rowNames row
      TVar _ | TRigid _ | TAuth _ => []
    rowNames row = sort (map atomKey (fst (rowFlat row)))

answeredGoals : List (String, PosedGoal) -> OrdMap Unit -> OrdMap Unit
answeredGoals goals answered =
  let holds known goal =
    anyList (allList (k => omHasKey k known)) goal.pgAnswers
  -- A goal stands after those below it, so a chain is answered in one pass.
  let next =
    fold
      (known (key, goal) =>
        if not (omHasKey key known) && holds known goal then
          omInsert key () known
        else
          known)
      answered
      goals
  if omSize next == omSize answered then answered else answeredGoals goals next

-- An annotated expression's goals are improved before its context is checked, for the
-- same reason: its declared variables, [declared], and an enclosing binder's take part as
-- constants.  Left to the enclosing boundary, the commit could come after a declared
-- variable has met the type the expression is used at.
export
improveAnnotatedGoals : DynCtx -> OrdMap Unit -> List UObligation -> Unit
improveAnnotatedGoals dyn declared goals =
  let outer =
    outerRigidIds
      (Some dyn.dcModule.mcCells.currentLevel.value)
      (flatMap (uOblArgs dyn.dcModule.mcGraph) goals)
      declared
  improveHolding dyn outer declared goals

-- methods whose interface type param appears ONLY in the result (no argument
-- mentions it) — pure/empty/minBound/maxBound/fromInt/… — are return-position
export
returnPosMethodNames : List Decl -> List String
returnPosMethodNames prog = flatMap returnPosOfDecl prog

returnPosOfDecl : Decl -> List String
returnPosOfDecl (DInterface { typarams, methods, ... }) =
  flatMap (returnPosMethod typarams) methods
returnPosOfDecl _ = []

returnPosMethod : List String -> IfaceMethod -> List String
returnPosMethod typarams (IfaceMethod mname mty _ _)
  | not (anyArgMentions (dispatchTyparams typarams) (methodArgs mty)) = [mname]
  | otherwise = []

export
exactReturnRoutes : SiteCtx ->
  String ->
  String ->
  ScopeId ->
  Bool ->
  MethodReturnResolution ->
  (Route, List Route)
exactReturnRoutes sx name encl scope isReturnPosition resolution = match (
  resolution.mrrOutcome,
  resolution.mrrSelectedRow,
)
  (Solved (GivenEvidence binder), None) => (
    givenRoute sx.sxModule.mcGraph isReturnPosition binder,
    [],
  )
  (Solved (SuperclassEvidence parent path), None) => (
    RProj (givenRoute sx.sxModule.mcGraph isReturnPosition parent) path,
    [],
  )
  (Solved (InstanceEvidence _ args prerequisites _), Some row) => (
    instanceRoute
      (rowRouteKey row)
      []
      (selectedCallSupers sx name (Some row) encl scope args),
    methodReturnEvidenceRoutes sx encl scope prerequisites,
  )
  -- No instance was selected: the site keeps no route, never the occurrence's head
  -- tag, which names no instance.
  (Deferred _ _, None) => (RNone, [])
  (Insoluble _ _, None) => (RNone, [])
  _ => panic "ordinary return outcome and selected row disagree"

methodReturnEvidenceRoutes : SiteCtx ->
  String ->
  ScopeId ->
  List PrerequisiteEvidence ->
  List Route
methodReturnEvidenceRoutes sx encl scope prerequisites =
  map (methodReturnEvidenceRoute sx encl scope) prerequisites

methodReturnEvidenceRoute : SiteCtx ->
  String ->
  ScopeId ->
  PrerequisiteEvidence ->
  Route
methodReturnEvidenceRoute sx encl scope prerequisite =
  match prerequisite.prerequisiteArguments
    first :: more =>
      routeOfD
        sx
        prerequisite.prerequisiteInterface
        encl
        scope
        KeepNone
        first
        more
        (reqWalkStart sx.sxModule.mcGraph)
    [] => RNone

export
numericReturnRoute : Route -> List Route -> Route
numericReturnRoute (RKey _ key _ sups) routes = instanceRoute key routes sups
numericReturnRoute route _ = route

methodPredicateTemplateArgs : List (Option Mono) -> Option (List Mono)
methodPredicateTemplateArgs [] = Some []
methodPredicateTemplateArgs ((Some argument) :: rest) =
  map (argument :: _) (methodPredicateTemplateArgs rest)
methodPredicateTemplateArgs (None :: _) = None

uniqueMethodTemplateGiven : MethodPredicateTemplate ->
  List GivenEntry ->
  Option GivenEntry
uniqueMethodTemplateGiven template givens =
  match methodTemplateGivenScan template givens MethodTemplateGivenNone
    MethodTemplateGivenOne given => Some given
    _ => None

methodTemplateGivenScan : MethodPredicateTemplate ->
  List GivenEntry ->
  MethodTemplateGivenResult ->
  MethodTemplateGivenResult
methodTemplateGivenScan template xs0 result0 = go xs0 result0
  where
    go [] result = result
    go (given :: rest) result =
      let result2 =
        if methodPredicateTemplateMatchesSlot
          template
          given.geSlot then match result
          MethodTemplateGivenNone => MethodTemplateGivenOne given
          _ => MethodTemplateGivenMany
        else
          result
      match result2
        MethodTemplateGivenMany => MethodTemplateGivenMany
        _ => go rest result2

methodPredicateTemplateMatchesSlot : MethodPredicateTemplate ->
  PredicateSlot ->
  Bool
methodPredicateTemplateMatchesSlot template slot =
  sameIfaceDecl template.mptInterface slot.psIface
    && (match slot.psArgs
      PSArgsUnknown => False
      PSArgsKnown arguments =>
        methodPredicateTemplateArgumentsMatch template.mptArguments arguments)

methodPredicateTemplateArgumentsMatch : List (Option Mono) -> List Mono -> Bool
methodPredicateTemplateArgumentsMatch [] [] = True
methodPredicateTemplateArgumentsMatch ((Some expected) :: rest) (actual :: arguments) =
  monoSameGiven expected actual
    && methodPredicateTemplateArgumentsMatch rest arguments
methodPredicateTemplateArgumentsMatch (None :: rest) (_ :: arguments) =
  methodPredicateTemplateArgumentsMatch rest arguments
methodPredicateTemplateArgumentsMatch _ _ = False

-- The context of the instance [iface] [args] selects with the head variables
-- [headIds] held rigid (`sigRigidBindings`), as goals over those variables again.
export
rigidHeadInstanceContext : SiteCtx ->
  OrdMap Unit ->
  IfaceRef ->
  List Mono ->
  Option (List (IfaceRef, List Mono))
rigidHeadInstanceContext sx headIds iface args =
  let cells = sigCellsOf headIds (flatMap monoVarCells args)
  map
    (m =>
      map
        (r => match reqToObligation sx.sxModule (fst m) r
          (ri, rargs) => (ri, map (unrigidSig cells) rargs))
        (snd m))
    (findMatchingImplReqsU
      ReadsHead
      sx
      sx.sxModule.mcCells.residualUnivRef.value
      iface
      (rigidArgs sx headIds args))

-- Whether the head of [row] is the goal [args] of an impl declaration, whose variables
-- [headIds] are rigid, rows and authorities included.
export
declaredRowHolds : SiteCtx -> OrdMap Unit -> List Mono -> ImplRow -> Bool
declaredRowHolds sx headIds args row =
  rowHoldsAt sx.sxModule (rigidArgs sx headIds args) row

-- [args] with the head variables [headIds] held rigid.
rigidArgs : SiteCtx -> OrdMap Unit -> List Mono -> List Mono
rigidArgs sx headIds args =
  let cells = sigCellsOf headIds (flatMap monoVarCells args)
  map
    (substMono sx.sxModule.mcGraph (sigRigidBindings headIds cells) [] [])
    args

-- The instance that answers a goal an impl declaration owes: its context at the goal, or
-- why none does.
public export data DeclaredHeadInstance =
  | DeclaredContext (List (IfaceRef, List Mono))
  | DeclaredHeadDiffers
  | DeclaredNoMatch

-- `rigidHeadInstanceContext` for the goals of an impl declaration, whose rows and
-- authorities are all written: an instance whose head writes another one than the goal
-- does not answer it, and neither does any other (`selectedHeadDiffers`).
export
declaredHeadInstance : SiteCtx ->
  OrdMap Unit ->
  IfaceRef ->
  List Mono ->
  DeclaredHeadInstance
declaredHeadInstance sx headIds iface args
  | selectedHeadDiffers sx iface (rigidArgs sx headIds args) =
    DeclaredHeadDiffers
  | otherwise = match rigidHeadInstanceContext sx headIds iface args
    Some context => DeclaredContext context
    None => DeclaredNoMatch

-- ONE constrained-call-arg route resolver — collapses routeOfMono (encl="",
-- KeepNone) / routeOfMonoEncl (KeepNone) / routeOfMonoTop (encl="", CountImpls).
-- Only a non-empty [encl] can supply an active dict, and only from that owner's
-- constraint-var slots.  [policy] decides the undetermined arm (see Undetermined).
routeOf : SiteCtx ->
  IfaceRef ->
  String ->
  ScopeId ->
  Undetermined ->
  Mono ->
  Route
routeOf sx iface encl useScope policy m =
  routeOfD sx iface encl useScope policy m [] (reqWalkStart sx.sxModule.mcGraph)

-- TOP-LEVEL constraint routes (a constrained-fn CALL site, e.g. `roundtrip 10`).
-- Like routesOfMonos but passes the CountImpls policy to routeOf, so the UNDETERMINED
-- case resolves via routeUndeterminedTop instead of the nested-recursion RNone (which
-- yields an empty dict → runtime `intToString: not an Int` / a null build dict): the
-- instances the slot's goal can still reach decide it:
--   • one, or a stable minimum → stamp that instance's RKey (deterministic
--                    dispatch on both run and build);
--   • two or more otherwise → genuinely ambiguous → `T-AMBIGUOUS-INSTANCE`, unless a
--                    scheme quantifies the goal (no route; the boundary verdict reports it);
--   • none         → keep RNone (existing no-impl behaviour/error).
-- #1161 (F-3a-ii): the vector-aware form.  Slot COUNT, slot ORDER and the number of
-- Routes produced are IDENTICAL to routesOfMonosTop's — the ONLY difference is the
-- GOAL each slot is selected with.  That is what keeps the change arity-neutral:
-- dictArityOf, dictPass and the cross-module snapshot all read
-- the same predicate carrier, whose slot count this leaves untouched.
--
-- The invariant (#1909).  There is no length gate; `vectorGoal` declines only an EMPTY
-- vector or an unknown interface.  Byte-identity with routesOfMonosTop is now a property
-- of the VECTOR'S CONTENT, not of its length:
--   • vector `[m]` where the recorded argument IS the slot's own mono (every bare-tyvar
--     `=>` constraint — which is still every `=>` constraint in compiler + stdlib +
--     sqlite): `routeOfD … g0 [] 0 0` with `g0 == m` is `routeOf … m` term for term, so
--     those callers are byte-identical BY CONSTRUCTION exactly as before;
--   • vector `[Wrap a]` against slot mono `a` (a structured single-subject predicate):
--     routes on `Wrap a`, which is the whole point — see `vectorGoal`;
--   • no vector at all: the `[]` arm below, still the untouched scalar router.
-- Slot COUNT, slot ORDER and the number of Routes produced are unchanged either way,
-- which is what still keeps this arity-neutral.  The self-compile fixpoint proves
-- absence-of-regression, never correctness of the new path — as before.
export
routesOfMonosTopV : SiteCtx ->
  String ->
  ScopeId ->
  List Mono ->
  List IfaceRef ->
  List (List Mono) ->
  List Route
-- no vectors at all (a caller with nothing to offer) ⇒ the scalar router, unchanged.
routesOfMonosTopV sx encl useScope monos0 ifaces0 vectors0 = go monos0 ifaces0 vectors0
  where
    go monos ifaces [] = routesOfMonosTop sx encl useScope monos ifaces
    go [] _ _ = []
    go (m :: rest) [] (_ :: vs) =
      routeOf sx ifaceRefNone encl useScope (CountImpls ifaceRefNone) m
        :: go rest [] vs
    go (m :: rest) (iface :: ifacesRest) (v :: vs) =
      topRouteV sx encl useScope iface m v :: go rest ifacesRest vs

-- one slot.  A multi-argument predicate hands `routeOfD` the goal TAIL (arg 0 stays in
-- `routeOfD`'s own `m`, exactly as EKNestedTop documents), so the selector sees
-- `Ix Int Char` instead of the shattered `Ix Int _` and `ieEntriesForGoals`
-- returns a singleton.
-- The vector's arg 0 — NOT this slot's own mono — is the predicate head.  The two
-- differ whenever a predicate shatters into more than one slot (`Ix a b` gives the `b`
-- slot the mono of `b`, while the predicate's arg 0 is `a`'s): both slots are evidence
-- for the SAME predicate, so both must select on the same goal.  That is what
-- `vectorGoal` returning the head separately encodes; the scalar arm keeps [m].
topRouteV : SiteCtx ->
  String ->
  ScopeId ->
  IfaceRef ->
  Mono ->
  List Mono ->
  Route
topRouteV sx encl useScope iface m goals = match vectorGoal iface goals
  Some (g0, gs) =>
    routeOfD
      sx
      iface
      encl
      useScope
      (CountImpls iface)
      g0
      gs
      (reqWalkStart sx.sxModule.mcGraph)
  None => routeOf sx iface encl useScope (CountImpls iface) m

-- `Some (arg0, tail)` exactly when the widening applies: a NON-EMPTY argument vector
-- under a KNOWN interface.  Everything else is None ⇒ the scalar route.
-- #1909: the length-1 declining clause (`vectorGoal _ [_] = None`) is GONE.  It made a
-- 1-ary predicate select on the SLOT's mono instead of on the vector's own argument —
-- byte-identical while the two coincide (`Shw a => …` records `[a]`, so arg 0 IS the
-- slot mono) and WRONG the moment they do not (`Tag (Wrap a) => …` records `[Wrap a]`
-- against slot mono `a`, so the call site keyed its dict on `Bool` where the predicate
-- is `Tag (Wrap Bool)`).  Arity is not what makes a vector meaningful; a recorded
-- argument that differs from the slot's own mono is.
-- `iface == ""` is pinned scalar deliberately: with no interface there is no arity
-- to give a vector meaning (#1168).  Dropping the length-1
-- clause does not touch that pin: it only widens WHICH non-empty vectors get past it.
vectorGoal : IfaceRef -> List Mono -> Option (Mono, List Mono)
vectorGoal _ [] = None
vectorGoal iface (g0 :: gs) = if iface.irName == "" then None else Some (g0, gs)

routesOfMonosTop : SiteCtx ->
  String ->
  ScopeId ->
  List Mono ->
  List IfaceRef ->
  List Route
routesOfMonosTop sx encl useScope monos0 ifaces0 = go monos0 ifaces0
  where
    go [] _ = []
    go (m :: rest) [] =
      routeOf sx ifaceRefNone encl useScope (CountImpls ifaceRefNone) m
        :: go rest []
    go (m :: rest) (iface :: ifacesRest) =
      routeOf sx iface encl useScope (CountImpls iface) m :: go rest ifacesRest

export
slotRoutes : SiteCtx -> String -> ScopeId -> List PredicateSlot -> List Route
slotRoutes sx encl scope slots = map (slotRoute sx encl scope) slots

slotRoute : SiteCtx -> String -> ScopeId -> PredicateSlot -> Route
slotRoute sx encl scope slot = match slot.psArgs
  PSArgsKnown (g0 :: gs) =>
    routeOfD
      sx
      slot.psIface
      encl
      scope
      KeepNone
      g0
      gs
      (reqWalkStart sx.sxModule.mcGraph)
  _ => RNone

-- The sole production decision for a complete ordinary return.  The request keeps
-- the result so checking and route publication cannot observe different selections.
export
solveExactReturnOnce : SiteCtx -> MethodReturnRequest -> MethodReturnResolution
solveExactReturnOnce sx request = match request.mrrResolution.value
  Some resolution => resolution
  None =>
    let resolution = solveExactReturn sx request
    request.mrrResolution := Some resolution
    resolution

export
methodReturnAmbiguousWithoutGiven : ModuleCtx -> MethodReturnRequest -> Bool
methodReturnAmbiguousWithoutGiven mctx request =
  methodPredicateTemplateHasAbsent request.mrrPredicateTemplate
    && isNone
      (uniqueMethodTemplateGiven
        request.mrrPredicateTemplate
        (givensOnChain mctx.mcGraph request.mrrScope))
    && methodPredicateTemplateCandidateCount
        request.mrrPredicateTemplate
        (ieRowsAll mctx.mcCells.bodyImplEnvRef.value)
        0
      >= 2

export
methodPredicateTemplateHasAbsent : MethodPredicateTemplate -> Bool
methodPredicateTemplateHasAbsent template =
  anyListM isNone template.mptArguments

methodPredicateTemplateCandidateCount : MethodPredicateTemplate ->
  List ImplRow ->
  Int ->
  Int
methodPredicateTemplateCandidateCount _ _ count
  | count >= 2 = count
methodPredicateTemplateCandidateCount _ [] count = count
methodPredicateTemplateCandidateCount template (row :: rest) count = methodPredicateTemplateCandidateCount
  template
  rest
  (if methodPredicateTemplateMatchesRow template row then count + 1 else count)

methodPredicateTemplateMatchesRow : MethodPredicateTemplate -> ImplRow -> Bool
methodPredicateTemplateMatchesRow template (ImplRow _ _ iface tys _ _ _) =
  sameIfaceDecl template.mptInterface iface
    && (match methodPredicateTemplateHeadPairs template.mptArguments tys
      Some pairs =>
        let subst = Ref []
        isSome (matchOneSided matchStep eqStr (matchEqMono subst) pairs [])
      None => False)

methodPredicateTemplateHeadPairs : List (Option Mono) ->
  List Ty ->
  Option (List (Ty, Mono))
methodPredicateTemplateHeadPairs [] [] = Some []
methodPredicateTemplateHeadPairs ((Some argument) :: rest) (head :: heads) =
  map ((head, argument) :: _) (methodPredicateTemplateHeadPairs rest heads)
methodPredicateTemplateHeadPairs (None :: rest) (_ :: heads) =
  methodPredicateTemplateHeadPairs rest heads
methodPredicateTemplateHeadPairs _ _ = None

solveExactReturn : SiteCtx -> MethodReturnRequest -> MethodReturnResolution
solveExactReturn sx request = match methodReturnWanted sx.sxModule request
  None => panic "complete return solver received a legacy request"
  Some wanted =>
    let predicate = wanted.predicate
    let args = map normalize predicate.predicateArguments
    let gctx = sx.sxModule.mcGraph
    match givenFor gctx predicate.predicateInterface args wanted.scope
      Some given =>
        noteAssumption gctx wanted.scope given
        MethodReturnResolution {
          mrrWanted = wanted,
          mrrOutcome = Solved (givenEvidence given),
          mrrSelectedRow = None,
        }
      None => solveExactReturnInstance sx request wanted args

solveExactReturnInstance : SiteCtx ->
  MethodReturnRequest ->
  Wanted ->
  List Mono ->
  MethodReturnResolution
solveExactReturnInstance _sx _request wanted [] = MethodReturnResolution {
  mrrWanted = wanted,
  mrrOutcome = Deferred wanted [BlockingFinalization],
  mrrSelectedRow = None,
}
solveExactReturnInstance sx _request wanted args =
  let env = sx.sxModule.mcCells.bodyImplEnvRef.value
  let iface = wanted.predicate.predicateInterface
  let selected =
    orElseOpt
      (ieSelectRowByIface sx env iface args)
      (determinedGoalInstance sx.sxModule iface args)
  match selected
    Some (row@(ImplRow _ inst selectedIface _ _ _ _)) =>
      let prerequisites = methodReturnPrerequisites sx.sxModule args row
      MethodReturnResolution {
        mrrWanted = wanted,
        mrrOutcome =
          Solved
            (InstanceEvidence
              (RequestInstanceId (instRefSeq inst))
              args
              prerequisites
              (instanceSuperEvidence sx.sxModule.mcGraph selectedIface args)),
        mrrSelectedRow = Some row,
      }
    None =>
      let outcome =
        if exactReturnDefers sx.sxModule wanted args then
          Deferred wanted (exactReturnBlockers args)
        else
          Insoluble wanted MissingInstance
      MethodReturnResolution {
        mrrWanted = wanted,
        mrrOutcome = outcome,
        mrrSelectedRow = None,
      }

exactReturnDefers : ModuleCtx -> Wanted -> List Mono -> Bool
exactReturnDefers mctx wanted args =
  wanted.predicate.predicateInterface.irName == "Num"
      && not (builtinClassPresent mctx.mcGraph BNum)
    || not (allConcreteHeads args)
    || goalDefersOpenWorld
      mctx
      wanted.scope
      wanted.predicate.predicateInterface
      args

exactReturnBlockers : List Mono -> List SolverBlocker
exactReturnBlockers args =
  map BlockingTypeVariable (flatMap monoUnboundIds args)

methodReturnPrerequisites : ModuleCtx ->
  List Mono ->
  ImplRow ->
  List PrerequisiteEvidence
methodReturnPrerequisites mctx args row =
  match selectedRowReqMatch mctx args row
    Some (subst, reqs) =>
      map (reqToObligation mctx subst >> prerequisiteEvidence) reqs
    None => []

-- The direct supers of [iface] at [args], as the predicates a dictionary for that
-- goal carries in its super segment (declaration order).
instanceSuperEvidence : GraphCtx -> IfaceRef -> List Mono -> List SuperEvidence
instanceSuperEvidence gctx iface args =
  map
    ((superIface, superArgs) => SuperEvidence {
      superInterface = superIface,
      superArguments = optionOr [] superArgs,
    })
    (directSuperGoals gctx iface args)

prerequisiteEvidence : (IfaceRef, List Mono) -> PrerequisiteEvidence
prerequisiteEvidence (iface, args) = PrerequisiteEvidence {
  prerequisiteInterface = iface,
  prerequisiteArguments = args,
}

export
methodReturnResolutionValid : ModuleCtx ->
  MethodReturnRequest ->
  MethodReturnResolution ->
  Bool
methodReturnResolutionValid mctx request resolution =
  methodReturnWantedMatches mctx request resolution.mrrWanted
    && (match (resolution.mrrOutcome, resolution.mrrSelectedRow)
      (Solved (GivenEvidence _), None) => True
      (Solved (SuperclassEvidence parent path), None) =>
        match projectedGivenOf mctx.mcGraph parent path
          Some g =>
            slotStates
              resolution.mrrWanted.predicate.predicateInterface
              resolution.mrrWanted.predicate.predicateArguments
              g.geSlot
          None => False
      (Solved (InstanceEvidence identity args prerequisites _), Some row) =>
        methodReturnInstanceMatches identity row
          && monoVecSameGiven
            args
            resolution.mrrWanted.predicate.predicateArguments
          && methodReturnPrerequisitesMatch
            prerequisites
            (methodReturnPrerequisites mctx args row)
      (Deferred wanted _, None) => wantedMatches wanted resolution.mrrWanted
      (Insoluble wanted _, None) => wantedMatches wanted resolution.mrrWanted
      _ => False)

methodReturnWantedMatches : ModuleCtx -> MethodReturnRequest -> Wanted -> Bool
methodReturnWantedMatches mctx request wanted =
  match methodReturnWanted mctx request
    Some carried => wantedMatches carried wanted
    None => False

wantedMatches : Wanted -> Wanted -> Bool
wantedMatches left right =
  left.id == right.id
    && sameTraceEvId left.destination right.destination
    && left.scope == right.scope
    && sameIfaceDecl
      left.predicate.predicateInterface
      right.predicate.predicateInterface
    && monoVecSameGiven
      left.predicate.predicateArguments
      right.predicate.predicateArguments

methodReturnInstanceMatches : RequestInstanceId -> ImplRow -> Bool
methodReturnInstanceMatches (RequestInstanceId identity) (ImplRow _ inst _ _ _ _ _) =
  identity == instRefSeq inst

methodReturnPrerequisitesMatch : List PrerequisiteEvidence ->
  List PrerequisiteEvidence ->
  Bool
methodReturnPrerequisitesMatch [] [] = True
methodReturnPrerequisitesMatch (left :: ls) (right :: rs) =
  sameIfaceDecl left.prerequisiteInterface right.prerequisiteInterface
    && monoVecSameGiven left.prerequisiteArguments right.prerequisiteArguments
    && methodReturnPrerequisitesMatch ls rs
methodReturnPrerequisitesMatch _ _ = False

-- Impl-based improvement (DICT-SEMANTICS §3 "Improvement by the one matching
-- instance"): when a head (`rowHeadMatchesByBinding`) accepts a goal by binding
-- the goal's own free variables through a repeated head variable, and that
-- instance is the only one of the interface whose head unifies with the goal,
-- the binding is committed, so selection sees the goal the instance determined.
-- `Pick (List t) (List Int) (List Int)` against the only instance `impl Pick a a a`
-- fixes `t = Int`.  A second instance that unifies with the goal (an overlap,
-- including one a later binding of a goal variable would make match), none, or a
-- predicate in scope that is another type the goal could have (`givenRulesOut`)
-- leaves the goal as it is.
--
-- It runs at a top-level binding group's close (`processSCC`) and at a method
-- body's (`inferMethodBody`), before that boundary's Num defaulting and once more
-- after it, each time ahead of
-- `determineByUniqueInstance`, which commits a goal to its one unifying instance
-- even where no repeated head variable ties the goal to itself.  A local boundary
-- runs both the same way (`settleLocalGoals`).
--
-- [sigIds] are the group's declared-signature variables still free at its close
-- (at a method body, its instance head's and declared signature's variables).
-- The commit never binds one: they take part as constants, and a goal that would
-- need one bound is left as it is: a caller chooses such a variable.
export
improveByUniqueImpl : DynCtx -> OrdMap Unit -> List UObligation -> Unit
improveByUniqueImpl dyn sigIds goals = improveHolding dyn sigIds sigIds goals

-- [constantIds] are the variables a commit binds none of, [rigidIds] those of them that
-- no type will ever replace.  An enclosing binder's variable is the first at a local
-- boundary and not the second: it can still become what a given is stated at.
improveHolding : DynCtx ->
  OrdMap Unit ->
  OrdMap Unit ->
  List UObligation ->
  Unit
improveHolding dyn constantIds rigidIds xs0 = go xs0
  where
    go [] = ()
    go (o :: rest) =
      improveGoal
        dyn
        constantIds
        rigidIds
        o
        (map normalize (uOblArgs dyn.dcModule.mcGraph o))
      go rest

-- Determination by the unique unifying instance (DICT-SEMANTICS §3, the settle
-- sequence's second step).  A goal of any arity that is not closed is unified with
-- a fresh instance of the one instance head that unifies with it, every variable in
-- [rigidIds] held rigid.  [rigidIds] are the variables the boundary does not own:
-- at a group, the declared signatures' variables and the variables in an argument
-- position of a member's type; at a method body, the instance head's and declared
-- signature's.  Any other variable of the goal is the boundary's, and the unique
-- instance is the only type the program can have there.
--
-- The candidates are `goalCandidates`', kept only if a commit leaves every sibling
-- goal on a variable it binds satisfiable: a sibling the commit closes must have an
-- instance in the table.  A projection of a wider goal is not determined: the
-- positions it drops can still tell its candidates apart.
--
-- Sweeps repeat until one commits nothing, so a goal that another goal's commit
-- makes unique is determined in the same pass whatever order the window lists
-- them in.  What stays open gets its verdict from `rejectUndeterminedVectors`.
export
determineByUniqueInstance : ModuleCtx -> OrdMap Unit -> List UObligation -> Unit
determineByUniqueInstance mctx rigidIds obls =
  determineHolding
    mctx
    HeldVars { hvConstant = rigidIds, hvRigid = rigidIds }
    obls

-- Determination of the goals [obls] before their boundary closes, where the rest
-- of the program has yet to be read.  No commit binds one of [keptIds], and none of
-- them is rigid: what is still to be read can give one a type, so an instance that
-- needs it to is a candidate, and a goal with two candidates is left as it is.
export
determineKeeping : ModuleCtx -> OrdMap Unit -> List UObligation -> Unit
determineKeeping mctx keptIds obls =
  determineHolding
    mctx
    HeldVars { hvConstant = keptIds, hvRigid = omEmpty }
    obls

-- The field reads still held where a boundary closes, whose receiver can be a type only
-- the instance of a goal gives: in `rows[0].name` it is the element `Index` determines.
-- Improvement and determination run over the boundary's own [goals], as they will once
-- more after it; a branch they give a type decides the join it is an alternative of, and
-- each read they give a receiver is resolved, which can pose the goals another read waits
-- for.  A read they leave without one stays held.
export
settleDeterminedReads : DynCtx ->
  (Unit -> OrdMap Unit) ->
  (Unit -> OrdMap Unit) ->
  (Unit -> List UObligation) ->
  Unit
settleDeterminedReads dyn sigIds unownedIds goals = go ()
  where
    mctx = dyn.dcModule
    -- What is still held: its count falls in every round but the last.
    held _ =
      listLen mctx.mcCells.fieldReadsHeld.value
        + listLen mctx.mcCells.pendingJoinsRef.value
    go _ =
      settleFieldReads mctx False
      if isNonEmptyL mctx.mcCells.fieldReadsHeld.value then
        let before = held ()
        let window = goals ()
        improveByUniqueImpl dyn (sigIds ()) window
        determineSettlingReads dyn unownedIds window
        if held () == before then
          determineByUniqueInstance mctx (unownedIds ()) window
        resolveShapedJoins dyn
        settleFieldReads mctx False
        if held () < before then go ()

-- One sweep of determination over [newestFirst], the oldest goal first, each read a
-- commit gives a receiver resolved before the next goal, and each join it closes
-- decided.  Both bind variables of other goals: those are taken next, the window is
-- filed again, and the variables the boundary does not own are read again when it could
-- bind one of those.  A goal a read poses is in no window yet, and could refute a later
-- commit, so it ends the sweep.
-- PERF: a chain of N reads (`rows[0].next[0].next`), whose every step poses the goal of
-- the next, or of N joins of such reads, then takes one round of `settleDeterminedReads`
-- in place of N, each over every goal of the boundary.
determineSettlingReads : DynCtx ->
  (Unit -> OrdMap Unit) ->
  List UObligation ->
  Unit
determineSettlingReads dyn unownedIds newestFirst = go (unownedIds ()) (reverseL window.gwGoals)
  where
    mctx = dyn.dcModule
    -- The variables the reads and joins a commit made ready could bind.
    settleReady acc =
      let reads = settleReadyReads mctx
      match resolveClosedJoins dyn
        [] => reads ++ acc
        joins => settleReady (joins ++ reads ++ acc)
    window = goalWindowOf mctx.mcGraph newestFirst
    posed _ = wMark mctx.mcCells.implObls + wMark mctx.mcCells.obls
    posedAtStart = posed ()
    go _ [] = ()
    go unowned ((_, o) :: rest) =
      let args = map normalize (uOblArgs mctx.mcGraph o)
      let held = HeldVars { hvConstant = unowned, hvRigid = unowned }
      if determineGoal mctx held window o args then
        let reached = settleReady []
        let woken =
          filterMap
            (i => map (g => (i, g)) (IdMap.get i window.gwByIndex))
            (dedupI (flatMap (goalsOnVar window) reached))
        refileGoals mctx.mcGraph window reached
        if posed () == posedAtStart then
          go
            (if anyList (i => omHasKey (intToString i) unowned) reached then
              unownedIds ()
            else
              unowned)
            (woken ++ rest)
      else
        go unowned rest

-- The variables a determination binds none of, and those of them it matches as rigid.
-- One that is held and not rigid can still take another type later, so an instance that
-- needs it to is a candidate, and the goal is left as it is when that one is the only
-- one.
data HeldVars = HeldVars { hvConstant : OrdMap Unit, hvRigid : OrdMap Unit }

determineHolding : ModuleCtx -> HeldVars -> List UObligation -> Unit
determineHolding mctx held obls =
  if isNonEmptyL obls then
    determineSweeps
      mctx
      held
      (goalWindowOf mctx.mcGraph obls)
      (listLen obls + 1)

-- The fuel only bounds the loop: every sweep but the last changes some goal's
-- shape.
determineSweeps : ModuleCtx -> HeldVars -> GoalWindow -> Int -> Unit
-- Bound: a where-local go over this signature is let-generalised and dictionary-passes the loop (#4921, MonoLocalBinds).
-- lint-disable-next-line rule-threaded-invariant
determineSweeps mctx held window fuel =
  if fuel > 0
    && determineByUniqueInstanceGo mctx held window False window.gwGoals then
    determineSweeps mctx held window (fuel - 1)

-- One sweep over the window; True when some goal took its instance's shape.
determineByUniqueInstanceGo : ModuleCtx ->
  HeldVars ->
  GoalWindow ->
  Bool ->
  List (Int, UObligation) ->
  Bool
determineByUniqueInstanceGo mctx held window changed0 xs0 = go changed0 xs0
  where
    go changed [] = changed
    go changed ((_, o) :: rest) =
      let args = map normalize (uOblArgs mctx.mcGraph o)
      let now = determineGoal mctx held window o args
      go (now || changed) rest

-- True when the commit changed the goal's shape.  A commit that only renames the
-- goal's variables to the instance's fresh ones leaves the goal's size and its
-- count of distinct variables as they were; the window is re-filed either way,
-- since the goal's variables are no longer the ones it was filed under.
determineGoal : ModuleCtx ->
  HeldVars ->
  GoalWindow ->
  UObligation ->
  List Mono ->
  Bool
determineGoal mctx held window o args =
  not (posedByLocalUses mctx.mcGraph (flatMap monoUnboundIds args))
    && determineHeldGoal
      mctx
      HeldVars {
        hvConstant = withDeclaredVars mctx held.hvConstant args,
        hvRigid = withDeclaredVars mctx held.hvRigid args,
      }
      window
      o
      args

-- [rigidIds] plus each variable of [args] a closed binder declared: determination
-- commits a binding, and a declared variable is rigid in every matcher that does.
withDeclaredVars : ModuleCtx -> OrdMap Unit -> List Mono -> OrdMap Unit
withDeclaredVars mctx rigidIds args =
  let declared = mctx.mcCells.declaredSigVarIds.value
  omFromNames
    (filterList
      (k => omHasKey k declared)
      (map intToString (flatMap monoUnboundIds args)))
    rigidIds

determineHeldGoal : ModuleCtx ->
  HeldVars ->
  GoalWindow ->
  UObligation ->
  List Mono ->
  Bool
determineHeldGoal mctx held window o args =
  commitSoleCandidate
      mctx
      held
      [window]
      o
      args
      (determinationCandidates mctx window args)
    || commitSoleGiven mctx held window o args

-- The same for a goal no instance's head unifies with, of the one predicate in scope that
-- does, when each instance the goal can reach at other types of its rigid variables gives
-- it that predicate's types too.  Two predicates that both could answer it commit nothing.
commitSoleGiven : ModuleCtx ->
  HeldVars ->
  GoalWindow ->
  UObligation ->
  List Mono ->
  Bool
commitSoleGiven mctx (HeldVars { hvConstant, hvRigid }) window o args
  | monoVectorClosed args || goalVarsAllHeld hvConstant args = False
  | otherwise = match ifaceVectorsAt mctx o.pred.iface args o.uoScope
    [] => False
    vectors =>
      let rows = goalRows mctx o.pred.iface args
      let couldAnswer vector =
        vectorUnifies mctx (withVarsOf vector hvRigid) args vector (Ref [])
      let sole = match filterList couldAnswer vectors
        vector :: more if allList (walkMonosSame vector) more => Some vector
        _ => None
      match sole
        Some vector if not (goalIsProjection args rows)
          && isEmptyL (goalCandidates mctx hvRigid args rows)
          && allList
            (cand => givesTypesOf mctx args vector (snd cand))
            (goalCandidates mctx omEmpty args rows) =>
          commitHead
            mctx
            (withVarsOf vector hvConstant)
            [window]
            o
            args
            (_ => vector)
            (_ => ())
        _ => False

-- Whether the goal [args] has the types of [vector] under [subst], which unifies it with an
-- instance's head, at the types [subst] gives the variables the two share.
givesTypesOf : ModuleCtx -> List Mono -> List Mono -> List (Int, Mono) -> Bool
givesTypesOf mctx args vector subst =
  let reached = map (cohApply (Ref subst)) args
  let shared = flatMap monoUnboundIds args
  let own =
    filterList (i => not (elem i shared)) (flatMap monoUnboundIds vector)
  let held =
    omFromNames
      (map intToString (own ++ flatMap monoUnboundIds reached))
      omEmpty
  vectorUnifies mctx held reached vector (Ref [])

-- [counted] keeps the candidates that count, of the instances that unify with the goal,
-- and [windows] hold the goals beside it.
commitSoleCandidate : ModuleCtx ->
  HeldVars ->
  List GoalWindow ->
  UObligation ->
  List Mono ->
  (List (ImplRow, List (Int, Mono)) -> List (ImplRow, List (Int, Mono))) ->
  Bool
commitSoleCandidate mctx (HeldVars { hvConstant, hvRigid }) windows o args counted
  | monoVectorClosed args || goalVarsAllHeld hvConstant args = False
  | otherwise =
    let rows = goalRows mctx o.pred.iface args
    let unifying =
      if goalIsProjection args rows then
        []
      else
        goalCandidates mctx hvRigid args rows
    match counted unifying
      [(row, _)] if rowBindsNone mctx hvConstant args row
        && not (givenRulesOut mctx hvRigid o.pred.iface args o.uoScope row) =>
        commitHead
          mctx
          hvConstant
          windows
          o
          args
          (_ => freshRowHeads mctx row)
          (_ => fileDeterminedRow mctx row args)
      _ => False

-- Unifies the goal [args] with [head]'s types, binding no variable of [constantIds], and
-- files it again under what its variables became; True when that changed its shape.
-- [head]'s variables are minted inside the boundary's level, and as deep as the goal: a
-- goal variable unified with one of these keeps its level and still generalizes, and one
-- whose scope has ended is no news to it.
commitHead : ModuleCtx ->
  OrdMap Unit ->
  List GoalWindow ->
  UObligation ->
  List Mono ->
  (Unit -> List Mono) ->
  (Unit -> Unit) ->
  Bool
commitHead mctx constantIds windows o args head committed =
  let cells = distinctCells (flatMap monoVarCells args)
  let sizeBefore = monoSizes args
  enterLevel mctx ()
  let types = atDepthOf mctx args head
  exitLevel mctx ()
  commitImprovement (dynFor (mctxAt o.loc mctx)) constantIds (zip args types)
  committed ()
  let nowIds = dedupI (flatMap monoUnboundIds args)
  let bound = filterMap variableBecame cells
  each (window => fileUnderBound window bound) windows
  monoSizes args /= sizeBefore || listLen nowIds /= listLen cells

-- Determines the prerequisite [o] of an instance a goal of [windows] selected as it
-- stands (DICT-SEMANTICS §3); True when that changed its shape.  Every instance that
-- unifies counts, and the goals beside it refute none: refuting the right type would
-- leave a structural instance as the only one.  Nor is it taken where it would leave a
-- goal beside it with no instance, or where [ends] finds that the prerequisites below it
-- do not end: no type answers those goals together, and the verdict is on the types the
-- program has.
export
determinePrerequisite : ModuleCtx ->
  OrdMap Unit ->
  List GoalWindow ->
  (Unit -> Bool) ->
  UObligation ->
  Bool
determinePrerequisite mctx rigidIds windows ends o =
  let args = map normalize (uOblArgs mctx.mcGraph o)
  let ids = dedupI (flatMap monoUnboundIds args)
  let held = withDeclaredVars mctx rigidIds args
  -- PERF: [ends] walks the whole context below the goal, and each prerequisite of one
  -- deep type asks.  An instance the goal takes as it stands binds nothing to weigh.
  let settles (_, subst) =
    let bound = filterList (i => isSome (lookupAssocI i subst)) ids
    isEmptyL bound
      || siblingsStayReachable mctx held windows bound subst && ends ()
  not (posedByLocalUses mctx.mcGraph ids)
    && commitSoleCandidate
      mctx
      HeldVars { hvConstant = held, hvRigid = held }
      windows
      o
      args
      (unifying =>
        match filterList (cand => rowCountsFor args (fst cand)) unifying
          [cand] if settles cand => [cand]
          _ => [])

-- Whether every goal of [windows] on a variable of [bound], those [subst] binds, has an
-- instance, or a predicate in scope, it can still become.
siblingsStayReachable : ModuleCtx ->
  OrdMap Unit ->
  List GoalWindow ->
  List Int ->
  List (Int, Mono) ->
  Bool
siblingsStayReachable mctx rigidIds windows bound subst =
  let scratch = Ref subst
  let stillReachable s after =
    isNonEmptyL
        (goalCandidates mctx rigidIds after (goalRows mctx s.pred.iface after))
      || givenReachable mctx rigidIds s.pred.iface after s.uoScope
  -- PERF: a head that matches a goal binds none of the goal's variables, so it matches
  -- whatever they become, and the goal's types are not walked.
  let reachable s =
    let args = uOblArgs mctx.mcGraph s
    anyList (rowHeadMatches args) (goalRows mctx s.pred.iface args)
      || stillReachable s (map (cohApply scratch) args)
  let staysReachable window =
    allList
      (i => option True reachable (IdMap.get i window.gwByIndex))
      (dedupI (flatMap (goalsFiledUnder window.gwPredsByVar.value) bound))
  allList staysReachable windows

-- Whether [args] take [row]'s head with every variable in [constantIds] left as it is.
rowBindsNone : ModuleCtx -> OrdMap Unit -> List Mono -> ImplRow -> Bool
rowBindsNone mctx constantIds args row =
  isSome (headsUnifier mctx.mcGraph constantIds args (freshRowHeads mctx row))

-- Whether a predicate in scope is another type the goal could have beside [row]'s: one
-- of its interface that the goal can be instantiated to, and cannot once it takes
-- [row]'s head.
export
givenRulesOut : ModuleCtx ->
  OrdMap Unit ->
  IfaceRef ->
  List Mono ->
  ScopeId ->
  ImplRow ->
  Bool
givenRulesOut mctx rigidIds iface args scope row =
  let outside vector =
    let held = withVarsOf vector rigidIds
    vectorUnifies mctx held args vector (Ref [])
      && not
        (option
          True
          (vectorUnifies mctx held args vector)
          (headsUnifier mctx.mcGraph held args (freshRowHeads mctx row)))
  anyList outside (ifaceVectorsAt mctx iface args scope)

-- Whether the goal can still be instantiated to a predicate in scope.
export
givenReachable : ModuleCtx ->
  OrdMap Unit ->
  IfaceRef ->
  List Mono ->
  ScopeId ->
  Bool
givenReachable mctx rigidIds iface args scope =
  anyList
    (vector =>
      vectorUnifies mctx (withVarsOf vector rigidIds) args vector (Ref []))
    (ifaceVectorsAt mctx iface args scope)

-- [rigidIds] plus every variable of [vector], a predicate in scope: a given's variables
-- are its binder's, whether or not that binder has closed.
withVarsOf : List Mono -> OrdMap Unit -> OrdMap Unit
withVarsOf vector rigidIds =
  omFromNames (map intToString (flatMap monoUnboundIds vector)) rigidIds

-- Whether [args] and the vector of a predicate in scope unify under [scratch], the
-- variables in [held] rigid.
vectorUnifies : ModuleCtx ->
  OrdMap Unit ->
  List Mono ->
  List Mono ->
  Ref (List (Int, Mono)) ->
  Bool
vectorUnifies mctx held args vector scratch =
  listLen vector == listLen args
    && cohOverlapGo scratch (rigidSigPairs mctx.mcGraph held (zip args vector))

-- Files the instance a commit or a verdict gave a goal under the variable heading the
-- goal, the one `determinedGoalInstance` reads when selection by head finds nothing.
export
fileDeterminedRow : ModuleCtx -> ImplRow -> List Mono -> Unit
fileDeterminedRow _mctx _ [] = ()
fileDeterminedRow mctx row (first :: rest) = match normalize first
  TVar cell =>
    let table = mctx.mcCells.determinedRowsRef.value
    let filed = optionOr [] (IdMap.get (tyvarId cell) table)
    let entry = (row, map normalize (first :: rest))
    mctx.mcCells.determinedRowsRef :=
      IdMap.insert (tyvarId cell) (entry :: filed) table
  _ => ()

-- Files every commit again under the variable now heading its goal.  A later group
-- or module that unified the committed variable moved its representative, and a
-- lookup reads the representative.  Called where the lookups run: the module's end
-- and each module's stamping in the drain.
export
refileDeterminedRows : ModuleCtx -> Unit -> Unit
refileDeterminedRows mctx _ =
  let table = mctx.mcCells.determinedRowsRef.value
  if not (IdMap.isEmpty table) then
    let entries = reverseL (flatMap identity (IdMap.values table))
    mctx.mcCells.determinedRowsRef := Map.empty
    fold (_ entry => fileDeterminedRow mctx (fst entry) (snd entry)) () entries

-- Every variable of the goal is one the boundary holds rigid, so a commit could
-- bind none of them.
export
goalVarsAllHeld : OrdMap Unit -> List Mono -> Bool
goalVarsAllHeld rigidIds args =
  allList
    (c => omHasKey (intToString (tyvarId c)) rigidIds)
    (flatMap monoVarCells args)

-- The candidates that count toward a commitment or an ambiguity: `rowCountsFor`'s,
-- each kept only if its commit leaves every sibling goal on a variable it binds
-- satisfiable.
export
determinationCandidates : ModuleCtx ->
  GoalWindow ->
  List Mono ->
  List (ImplRow, List (Int, Mono)) ->
  List (ImplRow, List (Int, Mono))
determinationCandidates mctx window args unifying =
  filterList
    (cand =>
      rowCountsFor args (fst cand)
        && siblingsStaySatisfiable mctx window (snd cand))
    unifying

-- [obls] as the goals a determination weighs together.  In a program with no `Num`
-- class a literal still records a `Num` goal, by which it defaults, and which no
-- instance can answer: it constrains nothing, so it is no sibling that could refute a
-- candidate.
export
goalWindowOf : GraphCtx -> List UObligation -> GoalWindow
goalWindowOf gctx obls =
  let constraining =
    if builtinClassPresent gctx BNum then
      obls
    else
      filterList (o => o.pred.iface.irName /= "Num") obls
  let posed = indexed (distinctOpenGoals gctx constraining)
  let goals = map ((i, (o, _)) => (i, o)) posed
  let byVar = fold (m (i, o) => fileGoal gctx i o m) Map.empty goals
  GoalWindow {
    gwGoals = goals,
    gwByIndex = fold (m (i, o) => IdMap.insert i o m) Map.empty goals,
    gwByVar = Ref byVar,
    gwPredsByVar = Ref (if allList ((_, (_, isNew)) => isNew) posed then
      byVar
    else
      fold
        (m (i, (o, isNew)) => if isNew then fileGoal gctx i o m else m)
        Map.empty
        posed),
  }

-- [obls] in order, each open predicate once per scope, with whether it is the first
-- goal of the window to pose that predicate: a commit made for one goal answers every
-- other that poses the same predicate, and the sibling test gives them one verdict.  It
-- gives one verdict too to two goals with open rows or authorities whose types are
-- alike but for their indices (`siblingStaysSatisfiable`).  A closed goal has no
-- variable for either to reach.
--
-- PERF: a long chain of one operator, or a long list literal, poses one predicate per
-- element on one variable, and each goal in the window is tested against every
-- sibling on its variables.  A group of N functions poses one in N scopes, or N of one
-- interface at N types over one variable, and the prerequisites of one deep type are a
-- goal at each depth of it, so a goal is compared only with those of its variables, its
-- size and its heads.  A run of calls on one variable poses one type at an authority
-- of each call's own, so the indices are part of what is compared.
distinctOpenGoals : GraphCtx -> List UObligation -> List (UObligation, Bool)
distinctOpenGoals gctx obls = go Map.empty Map.empty obls
  where
    go _ _ [] = []
    go seen shapes (o :: rest) =
      let args = uOblArgs gctx o
      match flatMap monoUnboundIds args
        [] => go seen shapes rest
        ids if posedByLocalUses gctx ids => go seen shapes rest
        ids =>
          let shape = (ids, monoSizes args, predicateHeads o.pred.iface args)
          let indices = openIndexIds args
          let key = (shape, indices)
          match posing o args (optionOr [] (Map.get key seen))
            None => go seen shapes rest
            Some (alike, isNew) =>
              let seen2 = Map.insert key alike seen
              if indices == ([], []) then
                (o, isNew) :: go seen2 shapes rest
              else
                let others = optionOr [] (Map.get shape shapes)
                if anyList (sameButIndices o.pred.iface args) others then
                  (o, False) :: go seen2 shapes rest
                else
                  let shapes2 =
                    Map.insert shape ((o.pred.iface, args) :: others) shapes
                  (o, True) :: go seen2 shapes2 rest

-- The rows and the authorities [args] name that are still variables, by id.
openIndexIds : List Mono -> (List Int, List Int)
openIndexIds args = (
  IdMap.keys (fold (acc t => effectCells t acc) IdMap.empty args),
  IdMap.keys (fold (acc t => authCellsIn t acc) IdMap.empty args),
)

sameButIndices : IfaceRef -> List Mono -> (IfaceRef, List Mono) -> Bool
sameButIndices iface args (otherIface, others) =
  sameIfaceDecl iface otherIface
    && listLen args == listLen others
    && allList ((a, b) => cohEqMono a b) (zip args others)

-- The names one predicate shares with every other `walkGoalSame` calls the same: the
-- interface's and each argument's head constructor's.
predicateHeads : IfaceRef -> List Mono -> List String
predicateHeads iface args =
  iface.irName :: map (a => optionOr "" (headTyconNameMono a)) args

-- A predicate and the scopes that pose it.
data PosedPredicate = PosedPredicate IfaceRef (List Mono) (Map ScopeId Unit)

-- The predicates [posed] with [o] among them, and whether its predicate is a new one;
-- none when its scope poses it already.
posing : UObligation ->
  List Mono ->
  List PosedPredicate ->
  Option (List PosedPredicate, Bool)
posing o args posed = go posed
  where
    go [] = Some (
      [PosedPredicate o.pred.iface args (IdMap.insert o.uoScope () Map.empty)],
      True,
    )
    go ((p@(PosedPredicate iface pArgs scopes)) :: rest)
      | not (walkGoalSame iface pArgs o.pred.iface args) =
        map ((others, isNew) => (p :: others, isNew)) (go rest)
      | IdMap.has o.uoScope scopes = None
      | otherwise = Some (
        PosedPredicate iface pArgs (IdMap.insert o.uoScope () scopes) :: rest,
        False,
      )

fileGoal : GraphCtx ->
  Int ->
  UObligation ->
  Map Int (Map Int Unit) ->
  Map Int (Map Int Unit)
fileGoal gctx i o byVar =
  fold
    (m id =>
      IdMap.insert
        id
        (IdMap.insert i () (optionOr IdMap.empty (IdMap.get id m)))
        m)
    byVar
    (dedupI (flatMap monoUnboundIds (uOblArgs gctx o)))

export
goalsOnVar : GoalWindow -> Int -> List Int
goalsOnVar window id = goalsFiledUnder window.gwByVar.value id

-- The variable [id] and those of the type that [cell], its cell, was bound to; none
-- while it is free.
variableBecame : (Int, Ref Tyvar) -> Option (Int, List Int)
variableBecame (id, cell) = match cell.value
  Unbound _ _ => None
  Link _ => Some (id, dedupI (monoUnboundIds (TVar cell)))

-- Files the goals of [window] after a commit that bound the variables of [bound], each
-- with those of the type it took (`variableBecame`).  A commit binds only variables of
-- the committed goal and of the instance's fresh head, and a goal filed under a variable
-- mentions it, so the goals under a bound one now mention the variables of its type and
-- gain no other.
-- PERF: every goal of a long chain can be on one variable, which each commit renames, so
-- no goal's own variables are read again.
fileUnderBound : GoalWindow -> List (Int, List Int) -> Unit
fileUnderBound _ [] = ()
fileUnderBound window bound =
  let under table (id, ids) = match IdMap.get id table
    None => table
    Some goals => fold (fileGoalsAt goals) table ids
  window.gwByVar := fold under window.gwByVar.value bound
  window.gwPredsByVar := fold under window.gwPredsByVar.value bound

fileGoalsAt : Map Int Unit ->
  Map Int (Map Int Unit) ->
  Int ->
  Map Int (Map Int Unit)
fileGoalsAt goals table id =
  let there = optionOr IdMap.empty (IdMap.get id table)
  IdMap.insert id (IdMap.union there goals) table

-- The goals whose variables the bindings of [boundIds] can have changed are the ones
-- filed under those.
refileGoals : GraphCtx -> GoalWindow -> List Int -> Unit
refileGoals _ _ [] = ()
refileGoals gctx window boundIds =
  refileIn gctx window boundIds window.gwByVar
  refileIn gctx window boundIds window.gwPredsByVar

refileIn : GraphCtx ->
  GoalWindow ->
  List Int ->
  Ref (Map Int (Map Int Unit)) ->
  Unit
refileIn gctx window boundIds table =
  table :=
    fold
      (acc i => match IdMap.get i window.gwByIndex
        Some g => fileGoal gctx i g acc
        None => acc)
      table.value
      (dedupI (flatMap (goalsFiledUnder table.value) boundIds))

goalsFiledUnder : Map Int (Map Int Unit) -> Int -> List Int
goalsFiledUnder byVar id = option [] IdMap.keys (IdMap.get id byVar)

-- [row]'s head, freshened, unified with [args] in a scratch substitution with
-- every variable in [rigidIds] held rigid; the substitution, or None.
rowHeadSubstRigid : ModuleCtx ->
  OrdMap Unit ->
  List Mono ->
  ImplRow ->
  Option (List (Int, Mono))
rowHeadSubstRigid mctx rigidIds args row =
  let heads = freshRowHeads mctx row
  let scratch = Ref []
  if listLen heads == listLen args
    && cohOverlapGo
      scratch
      (rigidSigPairs mctx.mcGraph rigidIds (zip args heads)) then
    Some !scratch
  else
    None

-- Whether every goal of [window] on a variable [subst] binds still has an instance.
siblingsStaySatisfiable : ModuleCtx -> GoalWindow -> List (Int, Mono) -> Bool
siblingsStaySatisfiable mctx window subst =
  let scratch = Ref subst
  -- A sibling the commit closes has each variable bound to a closed type, and one it
  -- leaves open refutes nothing.
  let bound =
    filterMap
      ((id, m) =>
        if monoVectorClosed [cohApply scratch m] then Some id else None)
      subst
  allList
    (i => match IdMap.get i window.gwByIndex
      Some s => siblingStaysSatisfiable mctx scratch bound s
      None => True)
    (dedupI (flatMap (goalsFiledUnder window.gwPredsByVar.value) bound))

-- A sibling the commit leaves open stays satisfiable, and a closed one needs an
-- instance whose head matches it, or can once its open rows and authorities are solved
-- (`equateGoalIndices`), which no head can that writes one type where the sibling has two
-- whose rows no solution makes one (`rowsApart`).  A sibling with fewer arguments than some
-- instance of its interface has heads is a truncation, the projection of a wider
-- goal onto its first positions (a per-slot goal `recordCallObligations` shatters
-- a predicate into), so matching rows cannot refute it and it stays satisfiable.
siblingStaysSatisfiable : ModuleCtx ->
  Ref (List (Int, Mono)) ->
  List Int ->
  UObligation ->
  Bool
siblingStaysSatisfiable mctx scratch bound s =
  let args = map normalize (uOblArgs mctx.mcGraph s)
  if not (any (i => elem i bound) (flatMap monoUnboundIds args)) then
    True
  else
    let after = map (cohApply scratch) args
    let reached row =
      listLen (ieRowTys row) > listLen after
        || rowTakesGoal after row
          && not
            (anyList
              (uncurry rowsApart)
              (repeatedGoalPairs (ieRowTys row) after))
    not (monoVectorClosed after)
      || anyList reached (improvementPool mctx s.pred.iface after)

-- Whether [a] and [b], alike but for their rows and authorities, differ in a row whatever
-- the open ones become: one of the two rows has a label that the other, closed, lacks.
rowsApart : Mono -> Mono -> Bool
rowsApart a b = match (normalize a, normalize b)
  (TFun a1 row1 b1, TFun a2 row2 b2) =>
    lacksLabel row1 row2
      || lacksLabel row2 row1
      || rowsApart a1 a2
      || rowsApart b1 b2
  (TApp a1 b1, TApp a2 b2) => rowsApart a1 a2 || rowsApart b1 b2
  (TEff row1, TEff row2) => lacksLabel row1 row2 || lacksLabel row2 row1
  (TQual a1 _, b1) => rowsApart a1 b1
  (a1, TQual b1 _) => rowsApart a1 b1
  _ => False

lacksLabel : EffRow -> EffRow -> Bool
lacksLabel row other = match rowFlat row
  (atoms, []) =>
    anyList
      (atom =>
        not
          (anyList
            (own => labelKey (atomLabelOf own) == labelKey (atomLabelOf atom))
            atoms))
      (fst (rowFlat other))
  _ => False

-- Whether a goal over the variables [ids] is a closed local binding's: one of them is
-- quantified by its scheme.  The local's dictionary parameter answers it, and each use
-- poses it at the use's own variables, so an enclosing boundary neither binds one of its
-- variables through it nor weighs it against another goal.  Binding an enclosing
-- variable to the quantified one would let that one out of its scheme.
export
posedByLocalUses : GraphCtx -> List Int -> Bool
posedByLocalUses gctx ids =
  let quantified = gctx.graphRun.localAbs.lasQuantified.value
  anyList (i => omHasKey (intToString i) quantified) ids

improveGoal : DynCtx ->
  OrdMap Unit ->
  OrdMap Unit ->
  UObligation ->
  List Mono ->
  Unit
improveGoal dyn constantIds rigidIds o args
  | isEmptyL args || monoVectorClosed args = ()
  | posedByLocalUses dyn.dcModule.mcGraph (flatMap monoUnboundIds args) = ()
  | otherwise =
    let rows = improvementPool dyn.dcModule o.pred.iface args
    match filterList (rowHeadMatchesByBinding dyn.dcModule args) rows
      [row] => match repeatedGoalPairs (ieRowTys row) args
        [] => ()
        pairs =>
          if listLen (filterList (rowHeadUnifies dyn.dcModule args) rows) == 1
            && not
              (givenRulesOut
                dyn.dcModule
                rigidIds
                o.pred.iface
                args
                o.uoScope
                row) then
            commitImprovement
              { dyn | dcModule = mctxAt o.loc dyn.dcModule }
              constantIds
              pairs
      _ => ()

-- Solve [pairs] in a scratch substitution with every signature variable held
-- rigid, then bind each variable that substitution solved, in the direction it
-- solved it: `unify (TVar cell) m` links `cell`, so a fresh variable is linked
-- to a signature variable and never the other way round.
commitImprovement : DynCtx -> OrdMap Unit -> List (Mono, Mono) -> Unit
commitImprovement dyn sigIds pairs =
  let cells = flatMap (p => monoVarCells (fst p) ++ monoVarCells (snd p)) pairs
  let sigCells = sigCellsOf sigIds cells
  let scratch = Ref []
  let rigidPairs = rigidSigPairs dyn.dcModule.mcGraph sigIds pairs
  let cellsById = map (c => (tyvarId c, c)) cells
  if cohOverlapGo scratch rigidPairs then
    each
      (binding => match lookupAssocI (fst binding) cellsById
        Some cell => unifyIn dyn (TVar cell) (unrigidSig sigCells (snd binding))
        None => ())
      (reverse !scratch)

-- Every row of [iface] that can unify with [args]: the module-scoped `IE` rows route selection
-- reads (`ieSelectRowByIface`).  A goal whose first position has a head constructor
-- is unified only by rows filed under that head or under none; a multi-position
-- goal whose first position is a variable, by any row.  A one-position goal that
-- is a bare variable binds no repeated head variable, so it gets no candidates.
export
improvementPool : ModuleCtx -> IfaceRef -> List Mono -> List ImplRow
improvementPool mctx iface args =
  let env = mctx.mcCells.bodyImplEnvRef.value
  match goalHeadCon args
    Some hk =>
      ieIfaceHeadRows env (Some hk) iface ++ ieIfaceHeadRows env None iface
    None =>
      if listLen args > 1 then
        filterList (ieRowOfIface iface) (ieRowsAll env)
      else
        []

-- Coherence's overlap question (`cohOverlap`), asked of the row's head, freshened,
-- and the goal: both sides' variables are wildcards, nothing is committed.
rowHeadUnifies : ModuleCtx -> List Mono -> ImplRow -> Bool
rowHeadUnifies mctx args row = cohOverlap (freshRowHeads mctx row) args

-- The pairs a repeated head variable binds, each of which the matcher found
-- unifiable in its scratch `cohOverlapGo`.
repeatedGoalPairs : List Ty -> List Mono -> List (Mono, Mono)
repeatedGoalPairs tys args = match positionBindings tys args []
  Some binds => repeatedBindings binds []
  None => []

-- Whether one of [answered], or one of its supers at its arguments, is the goal.
export
goalAnsweredBy : GraphCtx ->
  List (IfaceRef, List Mono) ->
  IfaceRef ->
  List Mono ->
  Bool
goalAnsweredBy gctx answered iface args =
  anyList
    (g =>
      walkGoalSame (fst g) (snd g) iface args
        || anyList
          (s => walkGoalSame (fst s) (snd s) iface args)
          (superGoalClosure gctx (fst g) (snd g)))
    answered

-- The goals of [iface]'s supers at [args], transitively, each predicate once
-- (`predicateSupers`).
export
superGoalClosure : GraphCtx ->
  IfaceRef ->
  List Mono ->
  List (IfaceRef, List Mono)
superGoalClosure gctx iface args =
  map (n => (n.superIface, n.superPayload)) (predicateSupers gctx iface args)

export
reqToObligation : ModuleCtx ->
  List (String, Mono) ->
  Require ->
  (IfaceRef, List Mono)
reqToObligation mctx subst (Require { requireHead = ifaceR, requireArgs = tysR, requireOrigin = o }) = (
  IfaceRef { irName = ifaceR, irOrigin = o },
  map (reqTyToMono mctx subst) tysR,
)

-- The dispatch (interface-parameter) monos at one occurrence, one per parameter
-- in declaration order: each is the part of the occurrence's type [occ] that
-- stands where the declared method type [mty] first names the parameter, reading
-- left to right.  A parameter the declared type never mentions reads the
-- occurrence's own variable for it ([omitted]), so the goal keeps every position
-- (DICT-SEMANTICS §5).  Empty when some parameter has neither (a shadowed method,
-- or a declared shape the occurrence lacks): the caller then skips the goal.
export
occurrenceDispatchMonos : List String ->
  Ty ->
  Mono ->
  List (String, Mono) ->
  List Mono
occurrenceDispatchMonos typarams mty occ omitted =
  dispatchMonosEach typarams (stripTyConstraints mty) occ omitted

dispatchMonosEach : List String ->
  Ty ->
  Mono ->
  List (String, Mono) ->
  List Mono
-- Bound: run once per method occurrence; a where-local go is a closure built on each.
-- lint-disable-next-line rule-threaded-invariant
dispatchMonosEach [] _ _ _ = []
dispatchMonosEach (p :: rest) ty occ omitted =
  match dispatchMonoOr p ty occ omitted
    None => []
    Some m => match rest
      [] => [m]
      _ => match dispatchMonosEach rest ty occ omitted
        [] => []
        ms => m :: ms

dispatchMonoOr : String -> Ty -> Mono -> List (String, Mono) -> Option Mono
dispatchMonoOr p ty occ omitted = match dispatchMonoAt p ty occ
  None => lookupAssoc p omitted
  found => found

-- The part of [m] standing where the declared type first names the interface
-- parameter [p]: a parallel walk of the two, left to right.  A position where the
-- declared type has structure the occurrence lacks ends that branch.
dispatchMonoAt : String -> Ty -> Mono -> Option Mono
dispatchMonoAt p (TyVar n) m = if n == p then Some (normalize m) else None
dispatchMonoAt p (TyFun a b) m = match peelQual m
  TFun ma _ mb => match dispatchMonoAt p (stripTyConstraints a) ma
    None => dispatchMonoAt p (stripTyConstraints b) mb
    found => found
  _ => None
dispatchMonoAt p (TyApp a b) m = match peelQual m
  TApp ma mb => match dispatchMonoAt p a ma
    None => dispatchMonoAt p b mb
    found => found
  _ => None
dispatchMonoAt p (TyTuple ts) m =
  dispatchMonoAmong p ts (optionOr [] (tupleSpine m))
dispatchMonoAt p (TyNamed _ t _) m = dispatchMonoAt p t m
dispatchMonoAt p (TyQual t _ _) m = dispatchMonoAt p t m
dispatchMonoAt _ (TyCon {} | TyEffect _ _ _ | TyConstrained _ _ | TyRow _ _ _ | TyAuth _ _) _ =
  None

dispatchMonoAmong : String -> List Ty -> List Mono -> Option Mono
dispatchMonoAmong p (t :: ts) (m :: ms) = match dispatchMonoAt p t m
  None => dispatchMonoAmong p ts ms
  found => found
dispatchMonoAmong _ _ _ = None

-- An instance answers the goal only by fixing a head variable: some instance head
-- unifies with it while the head variables are free, and none does while they are
-- held rigid.  Unification rather than matching, because the instance may need the
-- goal's other variables bound as well (`Conv a String` against
-- `impl Conv Int String`, `Get (Box (List t)) b` against `impl Get (Box a) a`).
export
answeredOnlyByBindingHead : ModuleCtx ->
  OrdMap Unit ->
  IfaceRef ->
  List Mono ->
  Bool
answeredOnlyByBindingHead mctx headIds iface args =
  let rows = improvementPool mctx iface args
  anyList (rowHeadUnifies mctx args) rows
    && not
      (anyList (row => isSome (rowHeadSubstRigid mctx headIds args row)) rows)

-- Whether every use of the binder builds the dictionary the goal's reduction builds
-- now (DICT-SEMANTICS §6.1.3): the goal mentions no variable the uses choose, or the
-- goal is stable (`goalSelectionStable`) and so is each of its super goals
-- (`superGoalClosure`) that selects.  [context] is the matched instance's context
-- at the goal; a super goal it answers (`goalAnsweredBy`) is built from that context,
-- not selected, and the context's goals are reduced under this same test.  Every
-- other super goal is a selection and is tested, whatever its arguments are
-- (constructed, arrows or variables alone): a super goal over variables alone that a
-- blanket instance answers now is unstable when a more specific instance unifies.
export
residualSelectionStable : ModuleCtx ->
  List Int ->
  List (IfaceRef, List Mono) ->
  IfaceRef ->
  List Mono ->
  Bool
residualSelectionStable mctx chosen context iface args
  | not (any (i => elem i chosen) (flatMap monoUnboundIds args)) = True
  | otherwise =
    goalSelectionStable mctx chosen iface args
      && allList
        (sg =>
          goalAnsweredBy mctx.mcGraph context (fst sg) (snd sg)
            || goalSelectionStable mctx chosen (fst sg) (snd sg))
        (superGoalClosure mctx.mcGraph iface args)

-- Whether every use of the binder selects the instance the goal matches now: the goal
-- mentions no variable the uses choose, or among the instance heads that unify with
-- it, one matches it and is ⊑ every other (`goalReach`'s stable minimum).  Only a
-- variable some binder declared (`declaredSigVarIds`) is held rigid in that
-- unification: an enclosing binder's variable that is not generalized yet can still
-- become a type another instance head needs.
goalSelectionStable : ModuleCtx -> List Int -> IfaceRef -> List Mono -> Bool
goalSelectionStable mctx chosen iface args =
  if not (any (i => elem i chosen) (flatMap monoUnboundIds args)) then
    True
  else match stableGoalReach mctx chosen iface args
    ReachMany => False
    ReachOne _ => True
    ReachNone => True

-- The OPEN-WORLD defer test for the two OBLIGATION checkers (`checkOneCallObligation`,
-- `checkReqOne`), as opposed to `residualRefutableNow`'s bare `monoVectorClosed`.  The
-- residual site sits INSIDE a generalizing binding by construction — producing that
-- binding's context is its whole job — so an open goal there always has a scheme to
-- land on, and it never sees a bare-rigid receiver either (`goalHeadCon` is read for
-- candidacy, not for concreteness).  An obligation checker has neither guarantee, so it
-- asks all five questions.  Each conjunct's counterexample is on
-- `checkOneCallObligation`'s arm.
--
-- CONJUNCTS 3 AND 5 are the fix-ROUND ADDITIONS (review S0-2 / S0-1 / S2-5), AND
-- They ask the one question the three-conjunct form never did: *does this goal have a
-- landing site that will actually be given a dict?*  "Defer" means "forward this
-- predicate outward to the binder that quantifies its variables, and let each use site
-- discharge it".  Where no such binder will carry it, "defer" means DROP, and a dropped
-- goal is a type-confused dict at exit 0 — MEASURED, three ways, all against the sprint
-- merge-base `0944ca9d` where every one of them was a located reject:
--   * S0-2 — `g : Tag (Wrap a) => a -> String ; g x = "…\{tagOf (Box x)}"`.  The goal
--     `Tag (Box a)` is NOT the declared context and a declared context cannot grow, so
--     it lands nowhere; HEAD printed `wrapChar|boxInt=123`, `Box Int`'s body applied to
--     a `Char`.  Conjunct 5.
--   * S0-1 — `f : Conv (Wrap a) Int => a -> String`.  The MULTI-PARAMETER goal has a
--     landing site, the declared context, and conjunct 5 asks for it by the lookup that
--     routes the goal (`givenFor`), so the gate admits exactly what the router answers.
--   * S2-5 — `data Bad = Bad zzz ; use (Bad v) = qq (Wrap v)`.  `zzz` is a `TRigid` no
--     scheme quantifies, so `monoUnboundIds` is empty and conjunct 4 passed VACUOUSLY —
--     the rigid-head forgery `monoHeadIsDecl` catches at the top level, leaking through
--     as soon as the rigid is NESTED inside a structure.  Conjunct 3 is the groundness
--     half made non-vacuous: a goal with no unbound variable at all has nothing for any
--     scheme to generalize, hence nowhere to defer TO.
--
-- CONJUNCT 5 fails open on purpose, and that is what keeps #1939 shape (2) accepted.
-- `not (goalIdsClaimed …)` is the INFERRED-binding arm: `describe x = tag (Wrap x)` in a
-- library module reaches this gate BEFORE its own generalization has registered anything
-- (MEASURED on `test/dict_fixtures/s-open-world-library-dependent-impl/lib.mdk`: the
-- second check pass reaches the goal `Tag (Wrap α)` with an EMPTY given registry and no
-- `funPredicateSlotsRef` row for `describe`), so its scheme is still open and the goal
-- is what will populate it.  A binding whose constraint set is already REGISTERED is
-- fixed — declared or inferred — and a goal claiming its variables must be in it.
--
-- Measured correction to the review'S STATED MECHANISM (report S0-2): a declared
-- context's variables are NOT `TRigid` at this site.  They are ordinary unbound `TVar`s
-- (`i2_unsound.mdk`'s `g` carries `Tag (Wrap TVar#736)` and its goal is
-- `Tag (Box TVar#736)` — the SAME cell), so conjunct 4 was never vacuous for S0-2; it
-- passed because the id genuinely IS deferrable.  The review's conclusion stands, its
-- mechanism does not, and conjunct 5 is keyed on the fact that was actually there.
export
goalDefersOpenWorld : ModuleCtx -> ScopeId -> IfaceRef -> List Mono -> Bool
goalDefersOpenWorld mctx scope iface args =
  not (monoVectorClosed args)
    && allList monoHeadIsDecl args
    && isNonEmptyL (flatMap monoUnboundIds args)
    && allList
      (i => IdMap.has i mctx.mcCells.deferrableVarIds.value)
      (flatMap monoUnboundIds args)
    && (goalGivenAt mctx.mcGraph iface args scope
      || goalSlotStillOpen mctx args)

-- COULD a given for this goal still be registered, once the enclosing binding finishes
-- generalizing?
--   * NON-EMPTY.  No given states a predicate with no arguments, so an
--     empty goal can never acquire an answer.  (The registry matches the whole argument
--     vector on all three channels (`requires`, declared, inferred), so a MULTI-PARAMETER
--     structured goal has a consumption-side answer and this arm withholds none.
--     `e1_inf_multi.mdk` (`h x = conv (Wrap x) 0`, no signature) and its signatured twin
--     `a2_twoarg.mdk` pin it.)
--   * UNCLAIMED.  See below; this is the arm that keeps #1939 shape (2) accepted.
--     Asked of the vector's WHOLE unbound-id set, for the same reason the match above is
--     pointwise: a slot is open only if NO binding has already fixed a context claiming
--     any variable this predicate mentions, at any position.
export
goalSlotStillOpen : ModuleCtx -> List Mono -> Bool
goalSlotStillOpen _mctx [] = False
goalSlotStillOpen mctx args =
  not (goalIdsClaimed mctx (flatMap monoUnboundIds args))

-- has some binding's constraint set ALREADY been registered against one of [ids]?  If
-- so that binding's context is fixed and this goal must be part of it; if not, the
-- binding is still generalizing and this goal is what will open its slot.  Reads
-- `funPredicateSlotsRef`, which both channels write (`registerMember` for a declared
-- context, `registerInferredFor` for an inferred one), so the test does not distinguish
-- them — the fixedness, not the channel, is what decides.
export
goalIdsClaimed : ModuleCtx -> List Int -> Bool
goalIdsClaimed _mctx [] = False
goalIdsClaimed mctx ids =
  anyClaimRow ids mctx.mcCells.funPredicateSlotsRef.value

anyClaimRow : List Int -> List (String, List PredicateSlot) -> Bool
anyClaimRow _ [] = False
anyClaimRow ids ((_, slots) :: rest) =
  anyList
      (v => anyList (m => any (i => elem i ids) (monoTyvarIds m)) v)
      (predicateSlotArgs slots)
    || anyClaimRow ids rest

-- The types a goal is posed at.
export
goalMonos : Obligation -> List Mono
goalMonos o = match o.oPayload
  GPSite _ m site => m :: siteKindMonos site
  GPArith m => [m]
  GPDictApp app => app.pdaMonos ++ flatMap identity app.pdaArgVecs
  GPMethodDict _ => []
  GPRecDictApp (RecDictApp _ _ _ m _ _) => [m]

siteKindMonos : SiteKind -> List Mono
siteKindMonos (SKReturn _ m) = [m]
siteKindMonos (SKAdmittedReturn _ _ m) = [m]
siteKindMonos (SKExactReturn _ request) = [request.mrrOccurrence]
siteKindMonos (SKNumReturn _ m) = [m]
siteKindMonos (SKArg _ m omitted) = m :: map snd omitted
siteKindMonos SKOp = []
siteKindMonos (SKPredicateOp _) = []

-- Observation declarations exported for readers outside this module: the method-slot and
-- method-return probes that `tc_occurrence` (its own probe section), `tc_occurrence_test`,
-- `tc_solve_test` and `tc_module_test` read.

export
methodSlotBoundIds : List MethodPredicateSlot -> List (List Int)
methodSlotBoundIds slots = map (slot => slot.mpsPredicate.psBoundIds) slots

export
methodSlotPositions : List MethodPredicateSlot -> List (List Int)
methodSlotPositions slots = map (slot => slot.mpsPositions) slots

export
methodSlotIdsAtPositions : List Int ->
  List MethodPredicateSlot ->
  List (List Int)
methodSlotIdsAtPositions ids slots =
  map
    (slot => map (pos => optionOr (0 - 1) (get pos ids)) slot.mpsPositions)
    slots

export
methodSlotArgumentIds : List MethodPredicateSlot -> List (List Int)
methodSlotArgumentIds slots = map methodSlotArgumentIdsOne slots

methodSlotArgumentIdsOne : MethodPredicateSlot -> List Int
methodSlotArgumentIdsOne slot = match slot.mpsPredicate.psArgs
  PSArgsUnknown => []
  PSArgsKnown args => flatMap monoTyvarIds args

export
methodRowRegistrySlotIds : ModuleCtx -> String -> List (List Int)
methodRowRegistrySlotIds mctx key =
  match methodPredicateSlotsFor mctx.mcCells key
    None => []
    Some slots => methodSlotBoundIds slots

export
numAnchorObservationView : NumAnchorTestObservation ->
  (String, Bool, Bool, String, String)
numAnchorObservationView observation = (
  observation.natoCase,
  observation.natoHasRow,
  observation.natoIface == "Num",
  observation.natoSchemeBody,
  observation.natoDeclaredType,
)

export
methodReturnProbeIface : String -> String -> Ty -> Decl
methodReturnProbeIface moduleId ifaceName methodTy =
  methodRowTestIface
    moduleId
    ifaceName
    ["a"]
    [IfaceMethod "make" methodTy None None]

export
methodReturnProbeImpl : String -> String -> Decl
methodReturnProbeImpl moduleId ifaceName = DImpl {
  pub = False,
  iface = ifaceName,
  tys = [tyConBuiltin "Int" None],
  reqs = [],
  methods = [ImplMethod "make" [] (ELit LUnit)],
  implOrigin = OriginModule moduleId,
  implSource = WrittenImpl None,
}

export
methodReturnProbeScope : ModuleCtx -> String -> ScopeId
methodReturnProbeScope mctx moduleId =
  let scope =
    Scopes.freshScope
      (currentScopeStore mctx.mcGraph ())
      None
      0
      moduleId
      ModuleOwner
  openScope mctx scope
  scope

export
methodReturnProbeOccurrence : ModuleCtx ->
  MethodSchemeRow ->
  MethodTrackedInstantiation
methodReturnProbeOccurrence mctx row =
  let inst = instantiateMethodTracked mctx row.msrScheme
  unify mctx (stripArrows inst.mtiBody) (tconBuiltin "Int")
  inst

export
methodReturnProbeSpelling : ModuleCtx -> MethodSchemeRow -> Unit
methodReturnProbeSpelling mctx row =
  mctx.mcCells.methodAliasEntriesRef :=
    niFromPairs [("make", (row.msrIface, row.msrTyparams, row.msrType, []))]

export
methodReturnProbeRouteKey : Route -> String
methodReturnProbeRouteKey (RKey _ key _ _) = key
methodReturnProbeRouteKey _ = ""

export
methodReturnSelectedIdentity : MethodReturnResolution -> Int
methodReturnSelectedIdentity resolution = match resolution.mrrOutcome
  Solved (InstanceEvidence (RequestInstanceId identity) _ _ _) => identity
  _ => -1

methodReturnProbeSlotIfaces : List PredicateSlot -> List String
methodReturnProbeSlotIfaces slots = map (slot => slot.psIface.irName) slots

export
methodReturnProbeGoalIfaces : List Obligation -> List String
methodReturnProbeGoalIfaces [] = []
methodReturnProbeGoalIfaces (goal :: rest) = match goal.oPayload
  GPMethodDict pending =>
    methodReturnProbeSlotIfaces pending.pmdSlots
      ++ methodReturnProbeGoalIfaces rest
  _ => methodReturnProbeGoalIfaces rest

export
methodReturnProbeOblIfaces : List UObligation -> List String
methodReturnProbeOblIfaces [] = []
methodReturnProbeOblIfaces (obl :: rest) =
  let here = match obl.prov
    PMethodLevel => [obl.pred.iface.irName]
    _ => []
  here ++ methodReturnProbeOblIfaces rest
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "route") ((mem "instanceRoute" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "methodPredicateSlotsFor" false) (mem "MethodInstantiationSubst" true) (mem "siteFor" false) (mem "Provenance" true) (mem "OblProjection" true) (mem "GoalReach" true) (mem "GoalPayload" true) (mem "HeadUse" true) (mem "GivenProvenance" true) (mem "AdmittedAnswer" true) (mem "BuiltinClass" true) (mem "EvDest" true) (mem "GoalKind" true) (mem "GoalWindow" true) (mem "GraphMarks" true) (mem "MethodReturnMemoView" true) (mem "MethodReturnResolution" true) (mem "MethodReturnTraceEntry" true) (mem "MethodReturnTraceStage" true) (mem "MethodTemplateGivenResult" true) (mem "Obligation" true) (mem "PendingDictApp" true) (mem "PredicateSlot" true) (mem "PredicateSlotArgs" true) (mem "SiteCtx" true) (mem "SiteKind" true) (mem "SolvedGoalEntry" true) (mem "Undetermined" true) (mem "UObligation" true) (mem "DynCtx" false) (mem "dynFor" false) (mem "GivenEntry" false) (mem "GraphCtx" false) (mem "ImplEnv" false) (mem "ImplRow" true) (mem "LocalAbs" false) (mem "MethodPredicateSlot" false) (mem "WalkMemo" true) (mem "MethodPredicateTemplate" false) (mem "MethodReturnRequest" false) (mem "MethodRow" false) (mem "MethodSchemeRow" false) (mem "MethodTrackedInstantiation" false) (mem "ModuleCtx" false) (mem "NumAnchorTestObservation" false) (mem "PendingEntry" true) (mem "PendingMethodDict" false) (mem "RecDictApp" true) (mem "ReqWalk" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "allConcreteHeads" false) (mem "typeArgKey" false) (mem "authCellsIn" false) (mem "effectCells" false) (mem "anyListM" false) (mem "cohApply" false) (mem "cohCommonInstance" false) (mem "cohOverlap" false) (mem "cohOverlapGo" false) (mem "dedupI" false) (mem "headTyconNameMono" false) (mem "cohEqMono" false) (mem "tySubsumesV" false) (mem "headsUnifier" false) (mem "matchEqMono" false) (mem "matchOneSided" false) (mem "matchStep" false) (mem "matchTyMono" false) (mem "monoHeadIsDecl" false) (mem "mintMarks" false) (mem "monoMintedBefore" false) (mem "monoSameGiven" false) (mem "monoSizes" false) (mem "monoTyvarIds" false) (mem "monoUnboundIds" false) (mem "monoVarCells" false) (mem "monoVecSameGiven" false) (mem "monoVectorClosed" false) (mem "peelQual" false) (mem "rigidSigPairs" false) (mem "sigCellsOf" false) (mem "sigRigidBindings" false) (mem "stripArrows" false) (mem "stripTyConstraints" false) (mem "substMono" false) (mem "tconBuiltin" false) (mem "tyvarId" false) (mem "walkMonosRenamed" false) (mem "walkMonosSame" false) (mem "unrigidSig" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "currentScopeStore" false) (mem "distinctCells" false) (mem "mctxAt" false) (mem "moduleWindow" false) (mem "wMark" false))))
(DUse false (UseGroup ("types" "publish") ((mem "GraphFacts" true))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "authTop" false) (mem "authvarDomain" false) (mem "linkAuthvar" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "ifaceTabKey" false) (mem "tyTabKey" false) (mem "ieRowInst" false) (mem "ieRowOfIface" false) (mem "ieRowsAll" false) (mem "instRefMid" false) (mem "instRefSeq" false) (mem "anyArgMentions" false) (mem "dispatchTyparams" false) (mem "ieIfaceHeadRows" false) (mem "ieRowIfaceMatches" false) (mem "ieRowOfIface" false) (mem "ieRowsAll" false) (mem "ieRowTys" false) (mem "instRefSeq" false) (mem "methodArgs" false) (mem "methodRowIface" false) (mem "methodRowTestIface" false) (mem "methodSlotKey" false) (mem "originMethodName" false) (mem "sameIfaceDecl" false))))
(DUse false (UseGroup ("types" "tc_scope") ((mem "methodAdmittedHere" false) (mem "methodVisibleHere" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "openScope" false) (mem "atDepthOf" false) (mem "enterLevel" false) (mem "equateIndices" false) (mem "equateHead" false) (mem "exitLevel" false) (mem "freshVar" false) (mem "instantiateMethodTracked" false) (mem "monoUnboundVarLevels" false) (mem "predicateSlotArgs" false) (mem "resolveClosedJoins" false) (mem "resolveShapedJoins" false) (mem "settleFieldReads" false) (mem "settleReadyReads" false) (mem "unify" false) (mem "unifyIn" false))))
(DUse false (UseGroup ("types" "tc_decls_types") ((mem "reqTyToMono" false))))
(DUse false (UseGroup ("types" "tc_solve_givens") ((mem "annotatedTypesAt" false) (mem "answersAsItStands" false) (mem "contextVarsAt" false) (mem "givenEvidence" false) (mem "givenFor" false) (mem "givenRoute" false) (mem "givensOnChain" false) (mem "goalGivenAt" false) (mem "ifaceVectorsAt" false) (mem "noteAssumption" false) (mem "predicateSlotKnownArgs" false) (mem "predicateSupers" false) (mem "projectedGivenOf" false) (mem "slotStates" false))))
(DUse false (UseGroup ("types" "tc_solve_entail") ((mem "goalVectorClosed" false) (mem "hasOpenIndex" false) (mem "rowHoldsAt" false) (mem "selectedHeadDiffers" false) (mem "determinedGoalInstance" false) (mem "directSuperGoals" false) (mem "enteredGoalKey" false) (mem "freshRowHeads" false) (mem "goalCandidates" false) (mem "goalHeadCon" false) (mem "goalIsProjection" false) (mem "goalRows" false) (mem "ieSelectRowByIface" false) (mem "paramMonoOf" false) (mem "positionBindings" false) (mem "repeatedBindings" false) (mem "reqWalkMemo" false) (mem "reqWalkStart" false) (mem "rowFollowUps" false) (mem "firstMeeting" false) (mem "noGoalsMet" false) (mem "selectionDepth" false) (mem "routeOfD" false) (mem "rowCountsFor" false) (mem "rowHeadMatches" false) (mem "rowTakesGoal" false) (mem "rowTypesMatch" false) (mem "rowHeadMatchesByBinding" false) (mem "rowRouteKey" false) (mem "selectedCallSupers" false) (mem "selectedRowReqMatch" false) (mem "stableGoalReach" false) (mem "findMatchingImplReqsU" false))))
(DUse false (UseGroup ("types" "solver_contract") ((mem "SolverFailure" true) (mem "ClassPredicate" true) (mem "GoalOrigin" true) (mem "Instantiation" true) (mem "InstantiationArgument" true) (mem "SolverBlocker" true) (mem "SolverOutcome" true) (mem "Wanted" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "ImplSource" true) (mem "TyConOrigin" true) (mem "Ns" true) (mem "Lit" true) (mem "Expr" true) (mem "Decl" true) (mem "EvEntry" true) (mem "EvId" true) (mem "EvVal" true) (mem "IfaceMethod" true) (mem "ImplMethod" true) (mem "Loc" true) (mem "Require" true) (mem "Route" true) (mem "Ty" true) (mem "mkIdent" false) (mem "tyConBuiltin" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" true) (mem "atomKey" false) (mem "atomLabelOf" false) (mem "labelKey" false) (mem "pureRow" false) (mem "rowFlat" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "SolverEvidence" true) (mem "PrerequisiteEvidence" true) (mem "RequestInstanceId" true) (mem "ScopeId" true) (mem "SuperEvidence" true) (mem "goalIdForDestination" false))))
(DUse false (UseGroup ("types" "registry") ((mem "HeadKey" true) (mem "regKeyOfTab" false) (mem "regKeyRender" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true) (mem "Tyvar" true) (mem "lookupAssocI" false) (mem "normalize" false) (mem "ppGoal" false) (mem "tupleSpine" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("support" "name_index") ((mem "niFromPairs" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omSize" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "dedup" false) (mem "endsWith" false) (mem "eqStr" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "zipL" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "orElseOpt" false) (mem "reverseL" false) (mem "splitOnChar" false))))
(DUse false (UseGroup ("list") ((mem "filterMap" false) (mem "get" false) (mem "head" false) (mem "indexed" false) (mem "mapAccum" false) (mem "reverse" false) (mem "sort" false) (mem "zip" false))))
(DUse false (UseGroup ("types" "evidence_complete") ((mem "innerNone" false))))
(DUse false (UseAlias ("types" "scopes") "Scopes"))
(DUse false (UseAlias ("map") "IdMap"))
(DUse false (UseGroup ("types" "scopes") ((mem "ScopeOwner" true))))
(DTypeSig true "goalKindTag" (TyFun (TyCon "GoalKind") (TyCon "Int")))
(DFunDef false "goalKindTag" ((PCon "GKReturnSite")) (ELit (LInt 0)))
(DFunDef false "goalKindTag" ((PCon "GKArgStamp")) (ELit (LInt 1)))
(DFunDef false "goalKindTag" ((PCon "GKBinopSite")) (ELit (LInt 3)))
(DFunDef false "goalKindTag" ((PCon "GKUnopSite")) (ELit (LInt 4)))
(DFunDef false "goalKindTag" ((PCon "GKArithSite")) (ELit (LInt 5)))
(DFunDef false "goalKindTag" ((PCon "GKDictApp")) (ELit (LInt 6)))
(DFunDef false "goalKindTag" ((PCon "GKMethodDict")) (ELit (LInt 7)))
(DFunDef false "goalKindTag" ((PCon "GKRecDictApp")) (ELit (LInt 8)))
(DTypeSig true "pushGoal" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Obligation") (TyCon "Unit"))))
(DFunDef false "pushGoal" ((PVar "gctx") (PVar "o")) (EBlock (DoLet false false (PVar "g") (EFieldAccess (EVar "gctx") "graphRun")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "goals")) (EBinOp "::" (EVar "o") (EFieldAccess (EFieldAccess (EVar "g") "goals") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "goalsN")) (EBinOp "+" (EFieldAccess (EFieldAccess (EVar "g") "goalsN") "value") (ELit (LInt 1)))))))
(DTypeSig true "pushDictApp" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "PendingDictApp") (TyCon "Unit"))))
(DFunDef false "pushDictApp" ((PVar "gctx") (PVar "app")) (EApp (EApp (EVar "pushGoal") (EVar "gctx")) (ERecordCreate "Obligation" ((fa "oKind" (EVar "GKDictApp")) (fa "oDest" (EApp (EVar "EvRoutes") (EFieldAccess (EVar "app") "pdaRoutesRef"))) (fa "oEv" (EFieldAccess (EVar "app") "pdaEv")) (fa "oNode" (EFieldAccess (EVar "app") "pdaEv")) (fa "oEncl" (EFieldAccess (EVar "app") "pdaEncl")) (fa "oLoc" (EFieldAccess (EVar "app") "pdaLoc")) (fa "oScope" (EFieldAccess (EVar "app") "pdaScope")) (fa "oPayload" (EApp (EVar "GPDictApp") (EVar "app"))) (fa "oInner" (EApp (EVar "Ref") (EVar "innerNone")))))))
(DTypeSig true "goalsSince" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Obligation")))))
(DFunDef false "goalsSince" ((PVar "gctx") (PVar "mark")) (EApp (EApp (EApp (EVar "moduleWindow") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "goalsN") "value")) (EVar "mark")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "goals") "value")))
(DTypeSig true "goalsOfKindIn" (TyFun (TyCon "GoalKind") (TyFun (TyApp (TyCon "List") (TyCon "Obligation")) (TyApp (TyCon "List") (TyCon "Obligation")))))
(DFunDef false "goalsOfKindIn" ((PVar "k") (PVar "gs")) (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EBinOp "==" (EApp (EVar "goalKindTag") (EFieldAccess (EVar "o") "oKind")) (EApp (EVar "goalKindTag") (EVar "k"))))) (EVar "gs")))
(DTypeSig true "siteEntry" (TyFun (TyCon "Obligation") (TyApp (TyCon "List") (TyCon "PendingEntry"))))
(DFunDef false "siteEntry" ((PVar "o")) (EMatch (EFieldAccess (EVar "o") "oPayload") (arm (PCon "GPSite" (PVar "name") (PVar "m") (PVar "site")) () (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PendingEntry") (EVar "name")) (EApp (EVar "evCell") (EFieldAccess (EVar "o") "oDest"))) (EVar "m")) (EFieldAccess (EVar "o") "oEncl")) (EVar "site")) (EFieldAccess (EVar "o") "oLoc")) (EFieldAccess (EVar "o") "oScope")) (EFieldAccess (EVar "o") "oEv")))) (arm PWild () (EListLit))))
(DTypeSig false "evCell" (TyFun (TyCon "EvDest") (TyApp (TyCon "Ref") (TyCon "Route"))))
(DFunDef false "evCell" ((PCon "EvRoute" (PVar "r"))) (EVar "r"))
(DFunDef false "evCell" ((PCon "EvRoutes" PWild)) (EApp (EVar "Ref") (EVar "RNone")))
(DTypeSig true "arithEntry" (TyFun (TyCon "Obligation") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Ref") (TyCon "Route")) (TyCon "Mono")))))
(DFunDef false "arithEntry" ((PVar "o")) (EMatch (EFieldAccess (EVar "o") "oPayload") (arm (PCon "GPArith" (PVar "m")) () (EListLit (ETuple (EApp (EVar "evCell") (EFieldAccess (EVar "o") "oDest")) (EVar "m")))) (arm PWild () (EListLit))))
(DTypeSig true "dictAppsSince" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "PendingDictApp")))))
(DFunDef false "dictAppsSince" ((PVar "gctx") (PVar "mark")) (EApp (EVar "dictAppsIn") (EApp (EApp (EVar "goalsSince") (EVar "gctx")) (EVar "mark"))))
(DTypeSig false "dictAppsIn" (TyFun (TyApp (TyCon "List") (TyCon "Obligation")) (TyApp (TyCon "List") (TyCon "PendingDictApp"))))
(DFunDef false "dictAppsIn" ((PVar "gs")) (EApp (EApp (EVar "flatMap") (EVar "dictAppEntry")) (EVar "gs")))
(DTypeSig true "dictAppEntry" (TyFun (TyCon "Obligation") (TyApp (TyCon "List") (TyCon "PendingDictApp"))))
(DFunDef false "dictAppEntry" ((PVar "o")) (EMatch (EFieldAccess (EVar "o") "oPayload") (arm (PCon "GPDictApp" (PVar "a")) () (EListLit (EVar "a"))) (arm PWild () (EListLit))))
(DTypeSig true "methodDictEntry" (TyFun (TyCon "Obligation") (TyApp (TyCon "List") (TyCon "PendingMethodDict"))))
(DFunDef false "methodDictEntry" ((PVar "o")) (EMatch (EFieldAccess (EVar "o") "oPayload") (arm (PCon "GPMethodDict" (PVar "d")) () (EListLit (EVar "d"))) (arm PWild () (EListLit))))
(DTypeSig true "recDictAppEntry" (TyFun (TyCon "Obligation") (TyApp (TyCon "List") (TyCon "RecDictApp"))))
(DFunDef false "recDictAppEntry" ((PVar "o")) (EMatch (EFieldAccess (EVar "o") "oPayload") (arm (PCon "GPRecDictApp" (PVar "r")) () (EListLit (EVar "r"))) (arm PWild () (EListLit))))
(DTypeSig true "goalsMark" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Unit") (TyCon "Int"))))
(DFunDef false "goalsMark" ((PVar "gctx") PWild) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "goalsN") "value"))
(DTypeSig false "methodReturnOrigin" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "GoalOrigin"))))
(DFunDef false "methodReturnOrigin" ((PVar "mctx") (PVar "loc")) (EBlock (DoLet false false (PVar "moduleId") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (DoLet false false (PVar "binding") (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value") (ELit (LString ""))) (EVar "None") (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsValue")) (EApp (EVar "OriginModule") (EVar "moduleId"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value")))) (DoExpr (ERecordCreate "GoalOrigin" ((fa "location" (EVar "loc")) (fa "moduleId" (EVar "moduleId")) (fa "binding" (EVar "binding")))))))
(DTypeSig false "methodReturnInstantiation" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "MethodReturnRequest") (TyApp (TyCon "Option") (TyCon "Instantiation")))))
(DFunDef false "methodReturnInstantiation" ((PVar "mctx") (PVar "request")) (EMatch (ETuple (EApp (EApp (EVar "methodReturnPredicate") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "request")) (EFieldAccess (EVar "request") "mrrGoalEv")) (arm (PTuple (PCon "Some" (PVar "predicate")) (PCon "Some" (PVar "destination"))) () (EApp (EVar "Some") (ERecordCreate "Instantiation" ((fa "body" (EFieldAccess (EVar "request") "mrrQualifiedBody")) (fa "force" (EVar "pureRow")) (fa "arguments" (EListLit (ERecordCreate "InstantiationArgument" ((fa "formal" (EApp (EApp (EVar "Scopes.binderAt") (EFieldAccess (EVar "request") "mrrScope")) (ELit (LInt 0)))) (fa "wanted" (ERecordCreate "Wanted" ((fa "id" (EApp (EVar "goalIdForDestination") (EVar "destination"))) (fa "predicate" (EVar "predicate")) (fa "origin" (EApp (EApp (EVar "methodReturnOrigin") (EVar "mctx")) (EFieldAccess (EVar "request") "mrrLoc"))) (fa "scope" (EFieldAccess (EVar "request") "mrrScope")) (fa "destination" (EVar "destination"))))))))))))) (arm PWild () (EVar "None"))))
(DTypeSig false "methodReturnPredicate" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "MethodReturnRequest") (TyApp (TyCon "Option") (TyCon "ClassPredicate")))))
(DFunDef false "methodReturnPredicate" ((PVar "gctx") (PVar "request")) (EApp (EApp (EApp (EApp (EApp (EVar "methodReturnPredicateFromTemplate") (EVar "gctx")) (EFieldAccess (EVar "request") "mrrPredicateTemplate")) (EFieldAccess (EVar "request") "mrrTyparams")) (EFieldAccess (EVar "request") "mrrOmitted")) (EFieldAccess (EVar "request") "mrrScope")))
(DTypeSig false "methodReturnPredicateFromTemplate" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "MethodPredicateTemplate") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "ScopeId") (TyApp (TyCon "Option") (TyCon "ClassPredicate"))))))))
(DFunDef false "methodReturnPredicateFromTemplate" ((PVar "gctx") (PVar "template") (PVar "typarams") (PVar "omitted") (PVar "scope")) (EMatch (EApp (EVar "methodPredicateTemplateArgs") (EFieldAccess (EVar "template") "mptArguments")) (arm (PCon "Some" (PVar "arguments")) () (EApp (EVar "Some") (ERecordCreate "ClassPredicate" ((fa "predicateInterface" (EFieldAccess (EVar "template") "mptInterface")) (fa "predicateArguments" (EVar "arguments")))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "uniqueMethodTemplateGiven") (EVar "template")) (EApp (EApp (EVar "givensOnChain") (EVar "gctx")) (EVar "scope"))) (arm (PCon "Some" (PVar "given")) () (EApp (EVar "Some") (ERecordCreate "ClassPredicate" ((fa "predicateInterface" (EFieldAccess (EVar "template") "mptInterface")) (fa "predicateArguments" (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EFieldAccess (EVar "given") "geSlot") "psArgs"))))))) (arm (PCon "None") () (EApp (EApp (EVar "map") (ELam ((PVar "arguments")) (ERecordCreate "ClassPredicate" ((fa "predicateInterface" (EFieldAccess (EVar "template") "mptInterface")) (fa "predicateArguments" (EVar "arguments")))))) (EApp (EVar "methodPredicateTemplateArgs") (EApp (EApp (EApp (EVar "fillOmittedTemplateArgs") (EVar "typarams")) (EFieldAccess (EVar "template") "mptArguments")) (EVar "omitted")))))))))
(DTypeSig false "fillOmittedTemplateArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Mono")))))))
(DFunDef false "fillOmittedTemplateArgs" ((PCons (PVar "param") (PVar "params")) (PCons (PVar "argument") (PVar "arguments")) (PVar "omitted")) (EBinOp "::" (EApp (EApp (EVar "orElseOpt") (EVar "argument")) (EApp (EApp (EVar "lookupAssoc") (EVar "param")) (EVar "omitted"))) (EApp (EApp (EApp (EVar "fillOmittedTemplateArgs") (EVar "params")) (EVar "arguments")) (EVar "omitted"))))
(DFunDef false "fillOmittedTemplateArgs" (PWild (PVar "arguments") PWild) (EVar "arguments"))
(DTypeSig true "methodReturnArgs" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "MethodReturnRequest") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "methodReturnArgs" ((PVar "gctx") (PVar "request")) (EApp (EApp (EVar "map") (ELam ((PVar "predicate")) (EFieldAccess (EVar "predicate") "predicateArguments"))) (EApp (EApp (EVar "methodReturnPredicate") (EVar "gctx")) (EVar "request"))))
(DTypeSig true "methodReturnWanted" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "MethodReturnRequest") (TyApp (TyCon "Option") (TyCon "Wanted")))))
(DFunDef false "methodReturnWanted" ((PVar "mctx") (PVar "request")) (EMatch (EApp (EApp (EVar "methodReturnInstantiation") (EVar "mctx")) (EVar "request")) (arm (PCon "Some" (PRec "Instantiation" ((rf "arguments" (PList (PVar "argument")))) true)) () (EApp (EVar "Some") (EFieldAccess (EVar "argument") "wanted"))) (arm PWild () (EVar "None"))))
(DTypeSig true "ifaceRefBare" (TyFun (TyCon "String") (TyCon "IfaceRef")))
(DFunDef false "ifaceRefBare" ((PVar "n")) (ERecordCreate "IfaceRef" ((fa "irName" (EVar "n")) (fa "irOrigin" (EVar "OriginUnresolved")))))
(DTypeSig true "ifaceRefNone" (TyCon "IfaceRef"))
(DFunDef false "ifaceRefNone" () (ERecordCreate "IfaceRef" ((fa "irName" (ELit (LString ""))) (fa "irOrigin" (EVar "OriginUnresolved")))))
(DTypeSig true "uOblArgs" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "uOblArgs" ((PVar "gctx") (PVar "o")) (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpProjected") () (EFieldAccess (EFieldAccess (EVar "o") "pred") "args")) (arm (PCon "OpMethodOcc" (PVar "typarams") (PVar "mty") (PVar "occ") (PVar "omitted")) () (EApp (EApp (EApp (EApp (EVar "occurrenceDispatchMonos") (EVar "typarams")) (EVar "mty")) (EVar "occ")) (EVar "omitted"))) (arm (PCon "OpExactReturn" (PVar "request")) () (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "methodReturnArgs") (EVar "gctx")) (EVar "request")))) (arm (PCon "OpNumLit" PWild) () (EFieldAccess (EFieldAccess (EVar "o") "pred") "args"))))
(DTypeSig false "sameTraceEvId" (TyFun (TyCon "EvId") (TyFun (TyCon "EvId") (TyCon "Bool"))))
(DFunDef false "sameTraceEvId" ((PCon "EvId" (PVar "moduleA") (PVar "ordinalA")) (PCon "EvId" (PVar "moduleB") (PVar "ordinalB"))) (EBinOp "&&" (EBinOp "==" (EVar "moduleA") (EVar "moduleB")) (EBinOp "==" (EVar "ordinalA") (EVar "ordinalB"))))
(DTypeSig true "noteMethodReturnTrace" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "MethodReturnTraceStage") (TyFun (TyCon "MethodReturnRequest") (TyFun (TyApp (TyCon "Option") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyCon "Unit")))))))
(DFunDef false "noteMethodReturnTrace" ((PVar "mctx") (PVar "stage") (PVar "request") (PVar "route") (PVar "prerequisites")) (EMatch (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "trace") (arm (PCon "Some" (PVar "sink")) () (EIf (EFieldAccess (EVar "sink") "tsMethodReturnEnabled") (EBlock (DoLet false false (PTuple (PVar "qualifiedBody") (PVar "wanted")) (EMatch (EApp (EApp (EVar "methodReturnInstantiation") (EVar "mctx")) (EVar "request")) (arm (PCon "Some" (PRec "Instantiation" ((rf "body" (PVar "body")) (rf "arguments" (PList (PRec "InstantiationArgument" ((rf "wanted" (PVar "carried"))) true)))) true)) () (ETuple (EApp (EVar "Some") (EVar "body")) (EApp (EVar "Some") (EVar "carried")))) (arm PWild () (ETuple (EVar "None") (EVar "None"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sink") "tsMethodReturnEntries")) (EBinOp "::" (ERecordCreate "MethodReturnTraceEntry" ((fa "mrtStage" (EVar "stage")) (fa "mrtInterface" (EFieldAccess (EVar "request") "mrrIface")) (fa "mrtMethod" (EFieldAccess (EVar "request") "mrrName")) (fa "mrtArguments" (EApp (EApp (EVar "methodReturnArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "request"))) (fa "mrtScope" (EFieldAccess (EVar "request") "mrrScope")) (fa "mrtOrigin" (EFieldAccess (EVar "request") "mrrLoc")) (fa "mrtGoal" (EFieldAccess (EVar "request") "mrrGoalEv")) (fa "mrtPublished" (EVar "None")) (fa "mrtQualifiedBody" (EVar "qualifiedBody")) (fa "mrtWanted" (EVar "wanted")) (fa "mrtOutcome" (EApp (EApp (EVar "map") (ELam ((PVar "resolution")) (EFieldAccess (EVar "resolution") "mrrOutcome"))) (EFieldAccess (EFieldAccess (EVar "request") "mrrResolution") "value"))) (fa "mrtRoute" (EVar "route")) (fa "mrtPrerequisites" (EVar "prerequisites")))) (EFieldAccess (EFieldAccess (EVar "sink") "tsMethodReturnEntries") "value"))))) (ELit LUnit))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig true "goalKindName" (TyFun (TyCon "GoalKind") (TyCon "String")))
(DFunDef false "goalKindName" ((PCon "GKReturnSite")) (ELit (LString "GKReturnSite")))
(DFunDef false "goalKindName" ((PCon "GKArgStamp")) (ELit (LString "GKArgStamp")))
(DFunDef false "goalKindName" ((PCon "GKBinopSite")) (ELit (LString "GKBinopSite")))
(DFunDef false "goalKindName" ((PCon "GKUnopSite")) (ELit (LString "GKUnopSite")))
(DFunDef false "goalKindName" ((PCon "GKArithSite")) (ELit (LString "GKArithSite")))
(DFunDef false "goalKindName" ((PCon "GKDictApp")) (ELit (LString "GKDictApp")))
(DFunDef false "goalKindName" ((PCon "GKMethodDict")) (ELit (LString "GKMethodDict")))
(DFunDef false "goalKindName" ((PCon "GKRecDictApp")) (ELit (LString "GKRecDictApp")))
(DTypeSig true "currentModuleMarks" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Unit") (TyCon "GraphMarks"))))
(DFunDef false "currentModuleMarks" ((PVar "gctx") PWild) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "moduleRanges") "value") (arm (PCons (PTuple PWild (PVar "m")) PWild) () (EVar "m")) (arm (PList) () (ERecordCreate "GraphMarks" ((fa "mGoals" (ELit (LInt 0))) (fa "mNumlit" (ELit (LInt 0))))))))
(DTypeSig true "walkGoalJudged" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))
(DFunDef false "walkGoalJudged" ((PVar "gctx") (PVar "walk") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "memo") (EApp (EVar "reqWalkMemo") (EVar "walk"))) (DoExpr (EApp (EApp (EVar "anyListM") (EApp (EApp (EApp (EApp (EVar "walkGoalRenamed") (EVar "gctx")) (EVar "memo")) (EVar "iface")) (EVar "args"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EApp (EVar "enteredGoalKey") (EVar "walk"))) (EFieldAccess (EFieldAccess (EVar "memo") "wmJudged") "value")))))))
(DTypeSig true "noteWalkGoalJudged" (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))
(DFunDef false "noteWalkGoalJudged" ((PVar "walk") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "memo") (EApp (EVar "reqWalkMemo") (EVar "walk"))) (DoLet false false (PVar "key") (EApp (EVar "enteredGoalKey") (EVar "walk"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "memo") "wmJudged")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (ETuple (EVar "iface") (EVar "args")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "memo") "wmJudged") "value"))))) (EFieldAccess (EFieldAccess (EVar "memo") "wmJudged") "value"))))))
(DTypeSig true "solvedOnWalk" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))))
(DFunDef false "solvedOnWalk" ((PVar "mctx") (PVar "walk") (PVar "iface") (PVar "args") (PVar "solve")) (EBlock (DoLet false false (PVar "memo") (EApp (EVar "reqWalkMemo") (EVar "walk"))) (DoLet false false (PVar "key") (EApp (EVar "enteredGoalKey") (EVar "walk"))) (DoLet false false (PVar "entries") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "memo") "wmSolved") "value")))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EApp (EApp (EApp (EVar "walkGoalSame") (EFieldAccess (EVar "e") "sgeIface")) (EFieldAccess (EVar "e") "sgeGoals")) (EVar "iface")) (EVar "args")))) (EVar "entries")) (arm (PCons (PVar "entry") PWild) () (EFieldAccess (EVar "entry") "sgeResiduals")) (arm (PList) () (EBlock (DoLet false false (PTuple (PVar "reusable") (PVar "found")) (EApp (EApp (EApp (EVar "solvedReusably") (EVar "mctx")) (ELam ((PVar "goals")) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "goals")))) (EVar "solve"))) (DoLet false false (PVar "residuals") (EApp (EVar "dedupWalkGoals") (EVar "found"))) (DoExpr (EIf (EVar "reusable") (EBlock (DoLet false false (PVar "entry") (ERecordCreate "SolvedGoalEntry" ((fa "sgeIface" (EVar "iface")) (fa "sgeGoals" (EVar "args")) (fa "sgeResiduals" (EVar "residuals"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "memo") "wmSolved")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (EVar "entry") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "memo") "wmSolved") "value"))))) (EFieldAccess (EFieldAccess (EVar "memo") "wmSolved") "value"))))) (ELit LUnit))) (DoExpr (EVar "residuals"))))))))
(DTypeSig true "solvedReusably" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyVar "a") (TyApp (TyCon "List") (TyCon "Mono"))) (TyFun (TyFun (TyCon "Unit") (TyVar "a")) (TyTuple (TyCon "Bool") (TyVar "a"))))))
(DFunDef false "solvedReusably" ((PVar "mctx") (PVar "monosOf") (PVar "act")) (EBlock (DoLet false false (PVar "marks") (EApp (EVar "mintMarks") (EFieldAccess (EVar "mctx") "mcGraph"))) (DoLet false false (PVar "result") (EApp (EVar "act") (ELit LUnit))) (DoExpr (ETuple (EApp (EApp (EVar "allList") (EApp (EVar "monoMintedBefore") (EVar "marks"))) (EApp (EVar "monosOf") (EVar "result"))) (EVar "result")))))
(DTypeSig false "dedupWalkGoals" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "dedupWalkGoals" ((PVar "goals")) (EApp (EApp (EApp (EVar "dedupWalkGoalsGo") (EVar "goals")) (EVar "omEmpty")) (EListLit)))
(DTypeSig false "dedupWalkGoalsGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "dedupWalkGoalsGo" ((PList) PWild (PVar "acc")) (EApp (EVar "reverse") (EVar "acc")))
(DFunDef false "dedupWalkGoalsGo" ((PCons (PTuple (PVar "iface") (PVar "args")) (PVar "rest")) (PVar "seen") (PVar "acc")) (EBlock (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "iface") "irName"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "monoSizes") (EVar "args"))))) (ELit (LString "")))) (DoLet false false (PVar "bucket") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "seen")))) (DoExpr (EIf (EApp (EApp (EVar "anyListM") (ELam ((PVar "g")) (EApp (EApp (EApp (EApp (EVar "walkGoalSame") (EApp (EVar "fst") (EVar "g"))) (EApp (EVar "snd") (EVar "g"))) (EVar "iface")) (EVar "args")))) (EVar "bucket")) (EApp (EApp (EApp (EVar "dedupWalkGoalsGo") (EVar "rest")) (EVar "seen")) (EVar "acc")) (EApp (EApp (EApp (EVar "dedupWalkGoalsGo") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (ETuple (EVar "iface") (EVar "args")) (EVar "bucket"))) (EVar "seen"))) (EBinOp "::" (ETuple (EVar "iface") (EVar "args")) (EVar "acc")))))))
(DTypeSig true "walkGoalFollowed" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))
(DFunDef false "walkGoalFollowed" ((PVar "gctx") (PVar "walk") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "memo") (EApp (EVar "reqWalkMemo") (EVar "walk"))) (DoExpr (EApp (EApp (EVar "anyListM") (EApp (EApp (EApp (EApp (EVar "walkGoalRenamed") (EVar "gctx")) (EVar "memo")) (EVar "iface")) (EVar "args"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EApp (EVar "enteredGoalKey") (EVar "walk"))) (EFieldAccess (EFieldAccess (EVar "memo") "wmFollowed") "value")))))))
(DTypeSig true "noteWalkGoalFollowed" (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))
(DFunDef false "noteWalkGoalFollowed" ((PVar "walk") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "memo") (EApp (EVar "reqWalkMemo") (EVar "walk"))) (DoLet false false (PVar "key") (EApp (EVar "enteredGoalKey") (EVar "walk"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "memo") "wmFollowed")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (ETuple (EVar "iface") (EVar "args")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "memo") "wmFollowed") "value"))))) (EFieldAccess (EFieldAccess (EVar "memo") "wmFollowed") "value"))))))
(DTypeSig false "walkGoalSame" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))
(DFunDef false "walkGoalSame" ((PVar "iface") (PVar "args") (PVar "otherIface") (PVar "otherArgs")) (EBinOp "&&" (EApp (EApp (EVar "sameIfaceDecl") (EVar "iface")) (EVar "otherIface")) (EApp (EApp (EVar "walkMonosSame") (EVar "args")) (EVar "otherArgs"))))
(DTypeSig false "walkGoalRenamed" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "WalkMemo") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "Bool")))))))
(DFunDef false "walkGoalRenamed" ((PVar "gctx") (PVar "memo") (PVar "iface") (PVar "args") (PTuple (PVar "otherIface") (PVar "otherArgs"))) (EBinOp "&&" (EApp (EApp (EVar "sameIfaceDecl") (EVar "iface")) (EVar "otherIface")) (EApp (EApp (EApp (EApp (EVar "walkMonosRenamed") (EVar "gctx")) (EFieldAccess (EVar "memo") "wmMarks")) (EVar "args")) (EVar "otherArgs"))))
(DTypeSig true "isLocalAbsName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isLocalAbsName" ((PVar "n")) (EApp (EApp (EVar "endsWith") (ELit (LString "$lb"))) (EVar "n")))
(DTypeSig true "localSourceName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "localSourceName" ((PVar "name")) (EIf (EApp (EVar "isLocalAbsName") (EVar "name")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "$"))) (EVar "name")) (arm (PCons (PVar "first") PWild) () (EVar "first")) (arm (PList) () (EVar "name"))) (EIf (EVar "otherwise") (EVar "name") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "pushLocalDictApp" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyFun (TyCon "LocalAbs") (TyFun (TyCon "MethodInstantiationSubst") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Mono") (TyCon "Unit"))))))))))
(DFunDef false "pushLocalDictApp" ((PVar "mctx") (PVar "name") (PVar "ev") (PVar "la") (PVar "subst") (PVar "useScope") (PVar "at") (PVar "occurrence")) (EBlock (DoLet false false (PVar "monos") (EApp (EApp (EVar "map") (EApp (EApp (EVar "localSlotLead") (EVar "mctx")) (EVar "subst"))) (EFieldAccess (EVar "la") "laSlots"))) (DoExpr (EApp (EApp (EVar "pushDictApp") (EFieldAccess (EVar "mctx") "mcGraph")) (ERecordCreate "PendingDictApp" ((fa "pdaRoutesRef" (EApp (EVar "Ref") (EListLit))) (fa "pdaEv" (EVar "ev")) (fa "pdaMonos" (EVar "monos")) (fa "pdaIfaces" (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "psIface"))) (EFieldAccess (EVar "la") "laSlots"))) (fa "pdaArgVecs" (EApp (EApp (EVar "map") (EApp (EApp (EVar "localSlotArgs") (EVar "mctx")) (EVar "subst"))) (EFieldAccess (EVar "la") "laSlots"))) (fa "pdaEncl" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value")) (fa "pdaLoc" (EFieldAccess (EVar "mctx") "mcLoc")) (fa "pdaAt" (EVar "at")) (fa "pdaScope" (EVar "useScope")) (fa "pdaCallee" (EApp (EVar "localSourceName") (EVar "name"))) (fa "pdaOccurrence" (EVar "occurrence"))))))))
(DTypeSig false "localSlotArgs" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "MethodInstantiationSubst") (TyFun (TyCon "PredicateSlot") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "localSlotArgs" ((PVar "mctx") (PVar "subst") (PVar "slot")) (EMatch (EFieldAccess (EVar "slot") "psArgs") (arm (PCon "PSArgsKnown" (PVar "args")) () (EApp (EApp (EVar "map") (EApp (EApp (EVar "atInstantiation") (EVar "mctx")) (EVar "subst"))) (EVar "args"))) (arm (PCon "PSArgsUnknown") () (EListLit (EApp (EApp (EApp (EVar "localSlotLead") (EVar "mctx")) (EVar "subst")) (EVar "slot"))))))
(DTypeSig false "atInstantiation" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "MethodInstantiationSubst") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "atInstantiation" ((PVar "mctx") (PVar "subst") (PVar "t")) (EApp (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EVar "subst") "misTypeSubst")) (EFieldAccess (EVar "subst") "misEffectSubst")) (EFieldAccess (EVar "subst") "misAuthSubst")) (EVar "t")))
(DTypeSig false "localSlotLead" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "MethodInstantiationSubst") (TyFun (TyCon "PredicateSlot") (TyCon "Mono")))))
(DFunDef false "localSlotLead" ((PVar "mctx") (PVar "subst") (PVar "slot")) (EMatch (EFieldAccess (EVar "slot") "psArgs") (arm (PCon "PSArgsKnown" (PCons (PVar "a") PWild)) () (EApp (EApp (EApp (EVar "atInstantiation") (EVar "mctx")) (EVar "subst")) (EVar "a"))) (arm PWild () (EMatch (EFieldAccess (EVar "slot") "psBoundIds") (arm (PCons (PVar "id") PWild) () (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit)))) (EApp (EApp (EVar "lookupAssocI") (EVar "id")) (EFieldAccess (EVar "subst") "misTypeSubst")))) (arm (PList) () (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit)))))))
(DTypeSig true "builtinClassPresent" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "BuiltinClass") (TyCon "Bool"))))
(DFunDef false "builtinClassPresent" ((PVar "gctx") (PCon "BNum")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "builtinClassesRef") "value") "bcNumPresent"))
(DFunDef false "builtinClassPresent" ((PVar "gctx") (PCon "BEq")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "builtinClassesRef") "value") "bcEqPresent"))
(DFunDef false "builtinClassPresent" ((PVar "gctx") (PCon "BOrd")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "builtinClassesRef") "value") "bcOrdPresent"))
(DFunDef false "builtinClassPresent" ((PVar "gctx") (PCon "BSemigroup")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "builtinClassesRef") "value") "bcSemigroupPresent"))
(DTypeSig true "admittedSelection" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplEnv") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyCon "AdmittedAnswer"))))))
(DFunDef false "admittedSelection" ((PVar "sx") (PVar "env") (PVar "name") (PVar "mono")) (EBlock (DoLet false false (PVar "visible") (EApp (EApp (EVar "methodVisibleHere") (EFieldAccess (EVar "sx") "sxModule")) (EVar "name"))) (DoLet false false (PVar "answers") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EVar "admittedDeclAnswer") (EVar "sx")) (EVar "env")) (EVar "visible")) (EVar "mono"))) (EApp (EApp (EVar "methodAdmittedHere") (EFieldAccess (EVar "sx") "sxModule")) (EVar "name")))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (EVar "isUndecided")) (EVar "answers")) (EVar "Undecided") (EMatch (EApp (EApp (EVar "filterList") (EVar "isSelection")) (EVar "answers")) (arm (PList) () (EVar "SelectsNothing")) (arm (PList (PVar "one")) () (EApp (EApp (EApp (EVar "routableSelection") (EFieldAccess (EVar "sx") "sxModule")) (EVar "name")) (EVar "one"))) (arm PWild () (EVar "Undecided")))))))
(DTypeSig false "routableSelection" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "AdmittedAnswer") (TyCon "AdmittedAnswer")))))
(DFunDef false "routableSelection" ((PVar "mctx") (PVar "name") (PAs "answer" (PCon "Selects" (PVar "iface") PWild PWild))) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "methodSlotKey") (EVar "iface")) (EApp (EApp (EVar "originMethodName") (EVar "mctx")) (EVar "name")))) (DoExpr (EMatch (EApp (EApp (EVar "methodPredicateSlotsFor") (EFieldAccess (EVar "mctx") "mcCells")) (EVar "key")) (arm (PCon "Some" (PCons PWild PWild)) () (EApp (EVar "Unroutable") (EVar "iface"))) (arm PWild () (EVar "answer"))))))
(DFunDef false "routableSelection" ((PVar "_mctx") PWild (PVar "answer")) (EVar "answer"))
(DTypeSig false "admittedDeclAnswer" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplEnv") (TyFun (TyApp (TyCon "List") (TyCon "MethodRow")) (TyFun (TyCon "Mono") (TyFun (TyCon "IfaceRef") (TyCon "AdmittedAnswer")))))))
(DFunDef false "admittedDeclAnswer" ((PVar "sx") (PVar "env") (PVar "visible") (PVar "mono") (PVar "ir")) (EMatch (EApp (EApp (EApp (EVar "admittedDeclGoal") (EVar "visible")) (EVar "mono")) (EVar "ir")) (arm (PCon "Some" (PTuple (PVar "iface") (PVar "goals"))) () (EMatch (EApp (EVar "goalHeadCon") (EVar "goals")) (arm (PCon "None") () (EVar "Undecided")) (arm (PCon "Some" PWild) () (EMatch (EApp (EApp (EApp (EApp (EVar "ieSelectRowByIface") (EVar "sx")) (EVar "env")) (EVar "iface")) (EVar "goals")) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EApp (EVar "Selects") (EVar "iface")) (EVar "row")) (EVar "goals"))) (arm (PCon "None") () (EVar "SelectsNothing")))))) (arm (PCon "None") () (EVar "Undecided"))))
(DTypeSig true "admittedDeclGoal" (TyFun (TyApp (TyCon "List") (TyCon "MethodRow")) (TyFun (TyCon "Mono") (TyFun (TyCon "IfaceRef") (TyApp (TyCon "Option") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "admittedDeclGoal" ((PVar "visible") (PVar "mono") (PVar "ir")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "find") (ELam ((PVar "r")) (EApp (EApp (EVar "ieRowIfaceMatches") (EApp (EVar "methodRowIface") (EVar "r"))) (EVar "ir")))) (EVar "visible"))) (ELam ((PVar "row")) (ELet false (PTuple (PVar "iface") (PVar "typarams") (PVar "mty") PWild) (EFieldAccess (EVar "row") "mrEntry") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "matchTyMono") (EVar "mty")) (EVar "mono"))) (ELam ((PVar "subst")) (EApp (EVar "Some") (ETuple (EVar "iface") (EApp (EApp (EVar "map") (EApp (EVar "paramMonoOf") (EVar "subst"))) (EVar "typarams"))))))))))
(DTypeSig false "isUndecided" (TyFun (TyCon "AdmittedAnswer") (TyCon "Bool")))
(DFunDef false "isUndecided" ((PCon "Undecided")) (EVar "True"))
(DFunDef false "isUndecided" (PWild) (EVar "False"))
(DTypeSig false "isSelection" (TyFun (TyCon "AdmittedAnswer") (TyCon "Bool")))
(DFunDef false "isSelection" ((PCon "Selects" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isSelection" (PWild) (EVar "False"))
(DTypeSig true "outerRigidIds" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "outerRigidIds" ((PVar "outerBelow") (PVar "args") (PVar "base")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "intToString")) (EApp (EApp (EVar "enclosingVarIds") (EVar "outerBelow")) (EVar "args")))) (EVar "base")))
(DTypeSig true "enclosingVarIds" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "enclosingVarIds" ((PCon "None") PWild) (EListLit))
(DFunDef false "enclosingVarIds" ((PCon "Some" (PVar "level")) (PVar "args")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EBinOp "<" (EApp (EVar "snd") (EVar "p")) (EVar "level")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundVarLevels")) (EVar "args")))))
(DTypeSig true "settleLocalGoals" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "settleLocalGoals" (PWild PWild (PList)) (ELit LUnit))
(DFunDef false "settleLocalGoals" ((PVar "dyn") (PVar "chosenByUses") (PVar "goals")) (EBlock (DoLet false false (PVar "gctx") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (DoLet false false (PVar "outerBelow") (EApp (EVar "Some") (EBinOp "+" (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "currentLevel") "value") (ELit (LInt 1))))) (DoLet false false (PVar "outer") (EApp (EApp (EApp (EVar "outerRigidIds") (EVar "outerBelow")) (EApp (EApp (EVar "flatMap") (EApp (EVar "uOblArgs") (EVar "gctx"))) (EVar "goals"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "improveHolding") (EVar "dyn")) (EVar "outer")) (EVar "omEmpty")) (EVar "goals"))) (DoExpr (EApp (EApp (EApp (EVar "determineHolding") (EFieldAccess (EVar "dyn") "dcModule")) (ERecordCreate "HeldVars" ((fa "hvConstant" (EVar "chosenByUses")) (fa "hvRigid" (EVar "omEmpty"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EApp (EVar "isEmptyL") (EApp (EApp (EVar "enclosingVarIds") (EVar "outerBelow")) (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o")))))) (EVar "goals")))) (DoExpr (EApp (EApp (EApp (EVar "equateGoalIndices") (EVar "dyn")) (EVar "omEmpty")) (EVar "goals")))))
(DTypeSig true "equateGoalIndices" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "equateGoalIndices" ((PVar "dyn") (PVar "declared") (PVar "obls")) (EApp (EApp (EVar "each") (ELam ((PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EVar "o")))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "hasOpenIndex") (EVar "args")) (EApp (EVar "not") (EApp (EApp (EVar "posedByLocalUses") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))) (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "mctxAt") (EFieldAccess (EVar "o") "loc")) (EFieldAccess (EVar "dyn") "dcModule"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "equateAnswered") (ERecordUpdate (EVar "dyn") ((fa "dcModule" (EVar "at"))))) (EVar "declared")) (EFieldAccess (EVar "o") "uoScope")) (ETuple (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") (EVar "args"))))) (ELit LUnit)))))) (EVar "obls")))
(DData Private "ScopeEvidence" () ((variant "NoEvidence" (ConPos)) (variant "EvidenceMayAnswer" (ConPos)) (variant "EvidenceByTypes" (ConPos (TyApp (TyCon "List") (TyCon "Mono"))))) ())
(DTypeSig false "scopeEvidence" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "ScopeId") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "ScopeEvidence")))))))
(DFunDef false "scopeEvidence" ((PVar "mctx") (PVar "declared") (PVar "scope") (PVar "iface") (PVar "args")) (EMatch (EApp (EApp (EApp (EApp (EVar "ifaceVectorsAt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope")) (arm (PList) () (EVar "NoEvidence")) (arm (PVar "vectors") () (EBlock (DoLet false false (PVar "goalKey") (EApp (EApp (EVar "map") (EVar "typeArgKey")) (EVar "args"))) (DoLet false false (PVar "rigid") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "intToString")) (EApp (EApp (EVar "contextVarsAt") (EVar "mctx")) (EVar "scope")))) (EVar "declared"))) (DoLet false true (PVar "couldAnswer") (ELam ((PVar "vector")) (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EVar "headsUnifier") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "rigid")) (EVar "args")) (EVar "vector"))))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (EVar "couldAnswer")) (EVar "vectors")) (arm (PList) () (EVar "NoEvidence")) (arm (PList (PVar "vector")) ((GBool (EBinOp "==" (EApp (EApp (EVar "map") (EVar "typeArgKey")) (EVar "vector")) (EVar "goalKey")))) (EApp (EVar "EvidenceByTypes") (EVar "vector"))) (arm PWild () (EVar "EvidenceMayAnswer"))))))))
(DTypeSig false "equateAnswered" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "ScopeId") (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "Unit"))))))
(DFunDef false "equateAnswered" ((PVar "dyn") (PVar "declared") (PVar "scope") (PVar "goal")) (ELetGroup ((lgb "met" (clause () (EApp (EVar "noGoalsMet") (ELit LUnit)))) (lgb "go" (clause ((PVar "depth") (PTuple (PVar "iface") (PVar "args"))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "<=" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EVar "hasOpenIndex") (EVar "args")))) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "firstMeeting") (EVar "met")) (EVar "depth")) (EVar "iface")) (EVar "args")))) (ELit LUnit) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "scopeEvidence") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "declared")) (EVar "scope")) (EVar "iface")) (EVar "args")) (arm (PCon "EvidenceMayAnswer") () (ELit LUnit)) (arm (PCon "EvidenceByTypes" (PVar "vector")) () (EIf (EApp (EVar "isNone") (EApp (EApp (EApp (EVar "answeringRow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "iface")) (EVar "args"))) (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "mine") (PVar "given"))) (EApp (EApp (EApp (EVar "equateIndices") (EVar "dyn")) (EVar "mine")) (EVar "given")))) (EApp (EApp (EVar "zipL") (EVar "args")) (EVar "vector"))) (ELit LUnit))) (arm (PCon "NoEvidence") () (EApp (EApp (EVar "each") (EApp (EApp (EVar "byInstance") (EVar "depth")) (EVar "args"))) (EApp (EApp (EApp (EVar "answeringRow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "iface")) (EVar "args"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "byInstance" (clause ((PVar "depth") (PVar "args") (PVar "row")) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "first") (PVar "again"))) (EApp (EApp (EApp (EVar "equateIndices") (EVar "dyn")) (EVar "first")) (EVar "again")))) (EApp (EApp (EVar "repeatedGoalPairs") (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "args")))) (DoExpr (EApp (EApp (EApp (EVar "equateHead") (EVar "dyn")) (EApp (EApp (EVar "freshRowHeads") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "row"))) (EVar "args"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "below") (PVar "vec"))) (EApp (EApp (EVar "go") (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (ETuple (EVar "below") (EApp (EApp (EVar "map") (EVar "normalize")) (EVar "vec")))))) (EApp (EApp (EApp (EVar "rowFollowUps") (EApp (EVar "siteFor") (EFieldAccess (EVar "dyn") "dcModule"))) (EVar "row")) (EVar "args")))))))) (EApp (EApp (EVar "go") (EVar "selectionDepth")) (EVar "goal"))))
(DTypeSig true "goalsCarried" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "goalsCarried" ((PVar "mctx") (PVar "scope") (PVar "iface0") (PVar "args0")) (ELetGroup ((lgb "met" (clause () (EApp (EVar "noGoalsMet") (ELit LUnit)))) (lgb "go" (clause ((PVar "depth") (PTuple (PVar "iface") (PVar "args"))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "goalVectorClosed") (EVar "args")) (EApp (EApp (EApp (EApp (EVar "answersAsItStands") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope"))) (EApp (EApp (EVar "goalIsProjection") (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args")))) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "firstMeeting") (EVar "met")) (EVar "depth")) (EVar "iface")) (EVar "args")))) (EListLit) (EIf (EBinOp "<=" (EVar "depth") (ELit (LInt 0))) (EVar "args") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "answeringRow") (EVar "mctx")) (EVar "iface")) (EVar "args")) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EVar "annotatedTypesAt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope")) (arm (PList) () (EVar "args")) (arm (PVar "stated") () (EApp (EApp (EVar "flatMap") (ELam ((PVar "v")) (EVar "v"))) (EVar "stated"))))) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "below") (PVar "vec"))) (EApp (EApp (EVar "go") (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (ETuple (EVar "below") (EApp (EApp (EVar "map") (EVar "normalize")) (EVar "vec")))))) (EApp (EApp (EApp (EVar "rowFollowUps") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "row")) (EVar "args"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (EVar "selectionDepth")) (ETuple (EVar "iface0") (EVar "args0")))))
(DTypeSig false "answeringRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "ImplRow"))))))
(DFunDef false "answeringRow" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (DoExpr (EIf (EApp (EApp (EVar "goalIsProjection") (EVar "args")) (EVar "rows")) (EVar "None") (EBlock (DoLet false false (PVar "reached") (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "rowHeadUnifies") (EVar "mctx")) (EVar "args"))) (EVar "rows"))) (DoLet false true (PVar "least") (ELam ((PVar "row")) (EBinOp "&&" (EApp (EApp (EVar "rowTypesMatch") (EVar "args")) (EVar "row")) (EApp (EApp (EVar "allList") (ELam ((PVar "other")) (EApp (EApp (EVar "tySubsumesV") (EApp (EVar "ieRowTys") (EVar "other"))) (EApp (EVar "ieRowTys") (EVar "row"))))) (EVar "reached"))))) (DoExpr (EApp (EVar "head") (EApp (EApp (EVar "filterList") (EVar "least")) (EVar "reached")))))))))
(DTypeSig true "publicationFacts" (TyFun (TyCon "ModuleCtx") (TyCon "GraphFacts")))
(DFunDef false "publicationFacts" ((PVar "mctx")) (ERecordCreate "GraphFacts" ((fa "gfDomains" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "effectDomains") "value")) (fa "gfAnswering" (EApp (EVar "answeringTypes") (EVar "mctx"))))))
(DTypeSig false "answeringTypes" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyTuple (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "answeringTypes" ((PVar "mctx") (PVar "iface0") (PVar "args0")) (ELetGroup ((lgb "rows" (clause () (EApp (EVar "ieRowsAll") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deImpls")))) (lgb "answer" (clause ((PVar "found") (PTuple (PVar "iface") (PVar "args"))) (EBlock (DoLet false true (PVar "able") (ELam ((PVar "row")) (EBinOp "&&" (EApp (EApp (EVar "ieRowOfIface") (EVar "iface")) (EVar "row")) (EApp (EApp (EVar "cohOverlap") (EApp (EApp (EVar "freshRowHeads") (EVar "mctx")) (EVar "row"))) (EVar "args"))))) (DoExpr (EApp (EApp (EApp (EVar "fold") (EVar "byRow")) (EVar "found")) (EApp (EApp (EVar "filterList") (EVar "able")) (EVar "rows"))))))) (lgb "byRow" (clause ((PTuple (PVar "seen") (PVar "types")) (PVar "row")) (EBlock (DoLet false false (PVar "heads") (EApp (EApp (EVar "freshRowHeads") (EVar "mctx")) (EVar "row"))) (DoLet false false (PVar "instance") (EApp (EVar "ieRowInst") (EVar "row"))) (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "instRefMid") (EVar "instance")))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "instRefSeq") (EVar "instance"))))) (ELit (LString "")))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "seen")) (ETuple (EVar "seen") (EVar "types")) (EBlock (DoLet false false (PVar "posed") (EApp (EApp (EApp (EVar "rowFollowUps") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "row")) (EVar "heads"))) (DoLet false false (PVar "own") (EBinOp "++" (EVar "heads") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "posed")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "cell")) (EApp (EApp (EVar "linkAuthvar") (EVar "cell")) (EApp (EVar "authTop") (EApp (EVar "authvarDomain") (EVar "cell")))))) (EApp (EVar "IdMap.values") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EVar "acc")))) (EVar "IdMap.empty")) (EVar "own"))))) (DoExpr (EApp (EApp (EApp (EVar "fold") (EVar "answer")) (ETuple (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EVar "seen")) (EBinOp "++" (EVar "own") (EVar "types")))) (EVar "posed")))))))))) (EBlock (DoLet false false (PTuple PWild (PVar "types")) (EApp (EApp (EVar "answer") (ETuple (EVar "omEmpty") (EListLit))) (ETuple (EVar "iface0") (EVar "args0")))) (DoExpr (ETuple (EVar "types") (EApp (EApp (EApp (EVar "goalsUnanswered") (EVar "mctx")) (EVar "iface0")) (EVar "args0")))))))
(DData Private "PosedGoal" () ((variant "PosedGoal" (ConNamed (field "pgText" (TyCon "String")) (field "pgAnswers" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DTypeSig false "goalsUnanswered" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "goalsUnanswered" ((PVar "mctx") (PVar "iface0") (PVar "args0")) (ELetGroup ((lgb "rows" (clause () (EApp (EVar "ieRowsAll") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deImpls")))) (lgb "visit" (clause ((PTuple (PVar "seen") (PVar "goals")) (PTuple (PVar "iface") (PVar "args"))) (EBlock (DoLet false false (PVar "text") (EApp (EApp (EVar "ppGoal") (EVar "iface")) (EVar "args"))) (DoLet false false (PVar "key") (EApp (EVar "stringConcat") (EBinOp "::" (EVar "text") (EApp (EApp (EVar "declaredIn") (EVar "iface")) (EVar "args"))))) (DoExpr (EIf (EApp (EVar "goalVectorClosed") (EVar "args")) (ETuple (ETuple (EVar "seen") (EVar "goals")) (EVar "None")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "seen")) (ETuple (ETuple (EVar "seen") (EVar "goals")) (EApp (EVar "Some") (EVar "key"))) (EBlock (DoLet false false (PVar "known") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EVar "seen"))) (DoLet false false (PVar "ready") (EIf (EBinOp "||" (EBinOp ">" (EApp (EVar "monoSizes") (EVar "args")) (EVar "posedSizeLimit")) (EBinOp ">" (EApp (EVar "omSize") (EVar "known")) (EVar "posedGoalLimit"))) (EListLit) (EApp (EApp (EVar "filterMap") (EApp (EApp (EVar "instanceAt") (EVar "iface")) (EVar "args"))) (EVar "rows")))) (DoLet false false (PTuple (PVar "below") (PVar "answers")) (EApp (EApp (EApp (EVar "mapAccum") (ELam ((PVar "st") (PTuple (PVar "row") (PVar "common"))) (EApp (EApp (EApp (EVar "mapAccum") (EVar "visit")) (EVar "st")) (EApp (EApp (EApp (EVar "rowFollowUps") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "row")) (EVar "common"))))) (ETuple (EVar "known") (EListLit))) (EVar "ready"))) (DoLet false false (PTuple (PVar "seenBelow") (PVar "found")) (EVar "below")) (DoLet false false (PVar "posed") (ERecordCreate "PosedGoal" ((fa "pgText" (EVar "text")) (fa "pgAnswers" (EApp (EApp (EVar "map") (EApp (EVar "filterMap") (EVar "identity"))) (EVar "answers")))))) (DoExpr (ETuple (ETuple (EVar "seenBelow") (EBinOp "++" (EVar "found") (EBinOp "::" (ETuple (EVar "key") (EVar "posed")) (EVar "goals")))) (EApp (EVar "Some") (EVar "key"))))))))))) (lgb "instanceAt" (clause ((PVar "iface") (PVar "args") (PVar "row")) (EIf (EApp (EApp (EVar "ieRowOfIface") (EVar "iface")) (EVar "row")) (EApp (EApp (EVar "map") (ELam ((PVar "common")) (ETuple (EVar "row") (EVar "common")))) (EApp (EApp (EVar "cohCommonInstance") (EApp (EApp (EVar "freshRowHeads") (EVar "mctx")) (EVar "row"))) (EVar "args"))) (EVar "None"))))) (EBlock (DoLet false false (PTuple (PTuple PWild (PVar "goals")) PWild) (EApp (EApp (EVar "visit") (ETuple (EVar "omEmpty") (EListLit))) (ETuple (EVar "iface0") (EVar "args0")))) (DoLet false false (PVar "answered") (EApp (EApp (EVar "answeredGoals") (EVar "goals")) (EVar "omEmpty"))) (DoExpr (EApp (EVar "dedup") (EApp (EApp (EVar "map") (ELam ((PVar "g")) (EFieldAccess (EApp (EVar "snd") (EVar "g")) "pgText"))) (EApp (EApp (EVar "filterList") (ELam ((PVar "g")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "g"))) (EVar "answered"))))) (EApp (EVar "reverseL") (EVar "goals")))))))))
(DTypeSig false "posedGoalLimit" (TyCon "Int"))
(DFunDef false "posedGoalLimit" () (ELit (LInt 1000)))
(DTypeSig false "posedSizeLimit" (TyCon "Int"))
(DFunDef false "posedSizeLimit" () (ELit (LInt 100)))
(DTypeSig false "declaredIn" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "declaredIn" ((PVar "iface") (PVar "args")) (ELetGroup ((lgb "declared" (clause ((PVar "origin") (PVar "name") (PVar "tabKey")) (EApp (EVar "regKeyRender") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "tabKey") (EVar "origin")) (EVar "name")))))) (lgb "namesOf" (clause ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TCon" (PVar "name") (PVar "origin")) () (EListLit (EApp (EApp (EApp (EVar "declared") (EVar "origin")) (EVar "name")) (EVar "tyTabKey")))) (arm (PCon "TApp" (PVar "f") (PVar "a")) () (EBinOp "++" (EApp (EVar "namesOf") (EVar "f")) (EApp (EVar "namesOf") (EVar "a")))) (arm (PCon "TFun" (PVar "a") (PVar "row") (PVar "b")) () (EBinOp "++" (EBinOp "++" (EApp (EVar "namesOf") (EVar "a")) (EApp (EVar "rowNames") (EVar "row"))) (EApp (EVar "namesOf") (EVar "b")))) (arm (PCon "TQual" (PVar "a") PWild) () (EApp (EVar "namesOf") (EVar "a"))) (arm (PCon "TEff" (PVar "row")) () (EApp (EVar "rowNames") (EVar "row"))) (arm (POr (PCon "TVar" PWild) (PCon "TRigid" PWild) (PCon "TAuth" PWild)) () (EListLit))))) (lgb "rowNames" (clause ((PVar "row")) (EApp (EVar "sort") (EApp (EApp (EVar "map") (EVar "atomKey")) (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "row")))))))) (EBinOp "::" (EApp (EApp (EApp (EVar "declared") (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName")) (EVar "ifaceTabKey")) (EApp (EApp (EVar "flatMap") (EVar "namesOf")) (EVar "args")))))
(DTypeSig false "answeredGoals" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PosedGoal"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "answeredGoals" ((PVar "goals") (PVar "answered")) (EBlock (DoLet false true (PVar "holds") (ELam ((PVar "known")) (ELam ((PVar "goal")) (EApp (EApp (EVar "anyList") (EApp (EVar "allList") (ELam ((PVar "k")) (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "known"))))) (EFieldAccess (EVar "goal") "pgAnswers"))))) (DoLet false false (PVar "next") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "known") (PTuple (PVar "key") (PVar "goal"))) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "known"))) (EApp (EApp (EVar "holds") (EVar "known")) (EVar "goal"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EVar "known")) (EVar "known")))) (EVar "answered")) (EVar "goals"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "next")) (EApp (EVar "omSize") (EVar "answered"))) (EVar "answered") (EApp (EApp (EVar "answeredGoals") (EVar "goals")) (EVar "next"))))))
(DTypeSig true "improveAnnotatedGoals" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "improveAnnotatedGoals" ((PVar "dyn") (PVar "declared") (PVar "goals")) (EBlock (DoLet false false (PVar "outer") (EApp (EApp (EApp (EVar "outerRigidIds") (EApp (EVar "Some") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "currentLevel") "value"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "uOblArgs") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph"))) (EVar "goals"))) (EVar "declared"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "improveHolding") (EVar "dyn")) (EVar "outer")) (EVar "declared")) (EVar "goals")))))
(DTypeSig true "returnPosMethodNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "returnPosMethodNames" ((PVar "prog")) (EApp (EApp (EVar "flatMap") (EVar "returnPosOfDecl")) (EVar "prog")))
(DTypeSig false "returnPosOfDecl" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "returnPosOfDecl" ((PRec "DInterface" ((rf "typarams" None) (rf "methods" None)) true)) (EApp (EApp (EVar "flatMap") (EApp (EVar "returnPosMethod") (EVar "typarams"))) (EVar "methods")))
(DFunDef false "returnPosOfDecl" (PWild) (EListLit))
(DTypeSig false "returnPosMethod" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "returnPosMethod" ((PVar "typarams") (PCon "IfaceMethod" (PVar "mname") (PVar "mty") PWild PWild)) (EIf (EApp (EVar "not") (EApp (EApp (EVar "anyArgMentions") (EApp (EVar "dispatchTyparams") (EVar "typarams"))) (EApp (EVar "methodArgs") (EVar "mty")))) (EListLit (EVar "mname")) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "exactReturnRoutes" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Bool") (TyFun (TyCon "MethodReturnResolution") (TyTuple (TyCon "Route") (TyApp (TyCon "List") (TyCon "Route"))))))))))
(DFunDef false "exactReturnRoutes" ((PVar "sx") (PVar "name") (PVar "encl") (PVar "scope") (PVar "isReturnPosition") (PVar "resolution")) (EMatch (ETuple (EFieldAccess (EVar "resolution") "mrrOutcome") (EFieldAccess (EVar "resolution") "mrrSelectedRow")) (arm (PTuple (PCon "Solved" (PCon "GivenEvidence" (PVar "binder"))) (PCon "None")) () (ETuple (EApp (EApp (EApp (EVar "givenRoute") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "isReturnPosition")) (EVar "binder")) (EListLit))) (arm (PTuple (PCon "Solved" (PCon "SuperclassEvidence" (PVar "parent") (PVar "path"))) (PCon "None")) () (ETuple (EApp (EApp (EVar "RProj") (EApp (EApp (EApp (EVar "givenRoute") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "isReturnPosition")) (EVar "parent"))) (EVar "path")) (EListLit))) (arm (PTuple (PCon "Solved" (PCon "InstanceEvidence" PWild (PVar "args") (PVar "prerequisites") PWild)) (PCon "Some" (PVar "row"))) () (ETuple (EApp (EApp (EApp (EVar "instanceRoute") (EApp (EVar "rowRouteKey") (EVar "row"))) (EListLit)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "selectedCallSupers") (EVar "sx")) (EVar "name")) (EApp (EVar "Some") (EVar "row"))) (EVar "encl")) (EVar "scope")) (EVar "args"))) (EApp (EApp (EApp (EApp (EVar "methodReturnEvidenceRoutes") (EVar "sx")) (EVar "encl")) (EVar "scope")) (EVar "prerequisites")))) (arm (PTuple (PCon "Deferred" PWild PWild) (PCon "None")) () (ETuple (EVar "RNone") (EListLit))) (arm (PTuple (PCon "Insoluble" PWild PWild) (PCon "None")) () (ETuple (EVar "RNone") (EListLit))) (arm PWild () (EApp (EVar "panic") (ELit (LString "ordinary return outcome and selected row disagree"))))))
(DTypeSig false "methodReturnEvidenceRoutes" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyCon "PrerequisiteEvidence")) (TyApp (TyCon "List") (TyCon "Route")))))))
(DFunDef false "methodReturnEvidenceRoutes" ((PVar "sx") (PVar "encl") (PVar "scope") (PVar "prerequisites")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "methodReturnEvidenceRoute") (EVar "sx")) (EVar "encl")) (EVar "scope"))) (EVar "prerequisites")))
(DTypeSig false "methodReturnEvidenceRoute" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "PrerequisiteEvidence") (TyCon "Route"))))))
(DFunDef false "methodReturnEvidenceRoute" ((PVar "sx") (PVar "encl") (PVar "scope") (PVar "prerequisite")) (EMatch (EFieldAccess (EVar "prerequisite") "prerequisiteArguments") (arm (PCons (PVar "first") (PVar "more")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "routeOfD") (EVar "sx")) (EFieldAccess (EVar "prerequisite") "prerequisiteInterface")) (EVar "encl")) (EVar "scope")) (EVar "KeepNone")) (EVar "first")) (EVar "more")) (EApp (EVar "reqWalkStart") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")))) (arm (PList) () (EVar "RNone"))))
(DTypeSig true "numericReturnRoute" (TyFun (TyCon "Route") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyCon "Route"))))
(DFunDef false "numericReturnRoute" ((PCon "RKey" PWild (PVar "key") PWild (PVar "sups")) (PVar "routes")) (EApp (EApp (EApp (EVar "instanceRoute") (EVar "key")) (EVar "routes")) (EVar "sups")))
(DFunDef false "numericReturnRoute" ((PVar "route") PWild) (EVar "route"))
(DTypeSig false "methodPredicateTemplateArgs" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Mono"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "methodPredicateTemplateArgs" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "methodPredicateTemplateArgs" ((PCons (PCon "Some" (PVar "argument")) (PVar "rest"))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "argument") (EVar "$sec$s")))) (EApp (EVar "methodPredicateTemplateArgs") (EVar "rest"))))
(DFunDef false "methodPredicateTemplateArgs" ((PCons (PCon "None") PWild)) (EVar "None"))
(DTypeSig false "uniqueMethodTemplateGiven" (TyFun (TyCon "MethodPredicateTemplate") (TyFun (TyApp (TyCon "List") (TyCon "GivenEntry")) (TyApp (TyCon "Option") (TyCon "GivenEntry")))))
(DFunDef false "uniqueMethodTemplateGiven" ((PVar "template") (PVar "givens")) (EMatch (EApp (EApp (EApp (EVar "methodTemplateGivenScan") (EVar "template")) (EVar "givens")) (EVar "MethodTemplateGivenNone")) (arm (PCon "MethodTemplateGivenOne" (PVar "given")) () (EApp (EVar "Some") (EVar "given"))) (arm PWild () (EVar "None"))))
(DTypeSig false "methodTemplateGivenScan" (TyFun (TyCon "MethodPredicateTemplate") (TyFun (TyApp (TyCon "List") (TyCon "GivenEntry")) (TyFun (TyCon "MethodTemplateGivenResult") (TyCon "MethodTemplateGivenResult")))))
(DFunDef false "methodTemplateGivenScan" ((PVar "template") (PVar "xs0") (PVar "result0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "result")) (EVar "result")) (clause ((PCons (PVar "given") (PVar "rest")) (PVar "result")) (EBlock (DoLet false false (PVar "result2") (EIf (EApp (EApp (EVar "methodPredicateTemplateMatchesSlot") (EVar "template")) (EFieldAccess (EVar "given") "geSlot")) (EMatch (EVar "result") (arm (PCon "MethodTemplateGivenNone") () (EApp (EVar "MethodTemplateGivenOne") (EVar "given"))) (arm PWild () (EVar "MethodTemplateGivenMany"))) (EVar "result"))) (DoExpr (EMatch (EVar "result2") (arm (PCon "MethodTemplateGivenMany") () (EVar "MethodTemplateGivenMany")) (arm PWild () (EApp (EApp (EVar "go") (EVar "rest")) (EVar "result2"))))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "result0"))))
(DTypeSig false "methodPredicateTemplateMatchesSlot" (TyFun (TyCon "MethodPredicateTemplate") (TyFun (TyCon "PredicateSlot") (TyCon "Bool"))))
(DFunDef false "methodPredicateTemplateMatchesSlot" ((PVar "template") (PVar "slot")) (EBinOp "&&" (EApp (EApp (EVar "sameIfaceDecl") (EFieldAccess (EVar "template") "mptInterface")) (EFieldAccess (EVar "slot") "psIface")) (EMatch (EFieldAccess (EVar "slot") "psArgs") (arm (PCon "PSArgsUnknown") () (EVar "False")) (arm (PCon "PSArgsKnown" (PVar "arguments")) () (EApp (EApp (EVar "methodPredicateTemplateArgumentsMatch") (EFieldAccess (EVar "template") "mptArguments")) (EVar "arguments"))))))
(DTypeSig false "methodPredicateTemplateArgumentsMatch" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "methodPredicateTemplateArgumentsMatch" ((PList) (PList)) (EVar "True"))
(DFunDef false "methodPredicateTemplateArgumentsMatch" ((PCons (PCon "Some" (PVar "expected")) (PVar "rest")) (PCons (PVar "actual") (PVar "arguments"))) (EBinOp "&&" (EApp (EApp (EVar "monoSameGiven") (EVar "expected")) (EVar "actual")) (EApp (EApp (EVar "methodPredicateTemplateArgumentsMatch") (EVar "rest")) (EVar "arguments"))))
(DFunDef false "methodPredicateTemplateArgumentsMatch" ((PCons (PCon "None") (PVar "rest")) (PCons PWild (PVar "arguments"))) (EApp (EApp (EVar "methodPredicateTemplateArgumentsMatch") (EVar "rest")) (EVar "arguments")))
(DFunDef false "methodPredicateTemplateArgumentsMatch" (PWild PWild) (EVar "False"))
(DTypeSig true "rigidHeadInstanceContext" (TyFun (TyCon "SiteCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))))
(DFunDef false "rigidHeadInstanceContext" ((PVar "sx") (PVar "headIds") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EVar "sigCellsOf") (EVar "headIds")) (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args")))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EMatch (EApp (EApp (EApp (EVar "reqToObligation") (EFieldAccess (EVar "sx") "sxModule")) (EApp (EVar "fst") (EVar "m"))) (EVar "r")) (arm (PTuple (PVar "ri") (PVar "rargs")) () (ETuple (EVar "ri") (EApp (EApp (EVar "map") (EApp (EVar "unrigidSig") (EVar "cells"))) (EVar "rargs"))))))) (EApp (EVar "snd") (EVar "m"))))) (EApp (EApp (EApp (EApp (EApp (EVar "findMatchingImplReqsU") (EVar "ReadsHead")) (EVar "sx")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "residualUnivRef") "value")) (EVar "iface")) (EApp (EApp (EApp (EVar "rigidArgs") (EVar "sx")) (EVar "headIds")) (EVar "args")))))))
(DTypeSig true "declaredRowHolds" (TyFun (TyCon "SiteCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyCon "Bool"))))))
(DFunDef false "declaredRowHolds" ((PVar "sx") (PVar "headIds") (PVar "args") (PVar "row")) (EApp (EApp (EApp (EVar "rowHoldsAt") (EFieldAccess (EVar "sx") "sxModule")) (EApp (EApp (EApp (EVar "rigidArgs") (EVar "sx")) (EVar "headIds")) (EVar "args"))) (EVar "row")))
(DTypeSig false "rigidArgs" (TyFun (TyCon "SiteCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "rigidArgs" ((PVar "sx") (PVar "headIds") (PVar "args")) (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EVar "sigCellsOf") (EVar "headIds")) (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args")))) (DoExpr (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EApp (EApp (EVar "sigRigidBindings") (EVar "headIds")) (EVar "cells"))) (EListLit)) (EListLit))) (EVar "args")))))
(DData Public "DeclaredHeadInstance" () ((variant "DeclaredContext" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))))) (variant "DeclaredHeadDiffers" (ConPos)) (variant "DeclaredNoMatch" (ConPos))) ())
(DTypeSig true "declaredHeadInstance" (TyFun (TyCon "SiteCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "DeclaredHeadInstance"))))))
(DFunDef false "declaredHeadInstance" ((PVar "sx") (PVar "headIds") (PVar "iface") (PVar "args")) (EIf (EApp (EApp (EApp (EVar "selectedHeadDiffers") (EVar "sx")) (EVar "iface")) (EApp (EApp (EApp (EVar "rigidArgs") (EVar "sx")) (EVar "headIds")) (EVar "args"))) (EVar "DeclaredHeadDiffers") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EApp (EVar "rigidHeadInstanceContext") (EVar "sx")) (EVar "headIds")) (EVar "iface")) (EVar "args")) (arm (PCon "Some" (PVar "context")) () (EApp (EVar "DeclaredContext") (EVar "context"))) (arm (PCon "None") () (EVar "DeclaredNoMatch"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "routeOf" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Undetermined") (TyFun (TyCon "Mono") (TyCon "Route"))))))))
(DFunDef false "routeOf" ((PVar "sx") (PVar "iface") (PVar "encl") (PVar "useScope") (PVar "policy") (PVar "m")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "routeOfD") (EVar "sx")) (EVar "iface")) (EVar "encl")) (EVar "useScope")) (EVar "policy")) (EVar "m")) (EListLit)) (EApp (EVar "reqWalkStart") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph"))))
(DTypeSig true "routesOfMonosTopV" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "IfaceRef")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "Route")))))))))
(DFunDef false "routesOfMonosTopV" ((PVar "sx") (PVar "encl") (PVar "useScope") (PVar "monos0") (PVar "ifaces0") (PVar "vectors0")) (ELetGroup ((lgb "go" (clause ((PVar "monos") (PVar "ifaces") (PList)) (EApp (EApp (EApp (EApp (EApp (EVar "routesOfMonosTop") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "monos")) (EVar "ifaces"))) (clause ((PList) PWild PWild) (EListLit)) (clause ((PCons (PVar "m") (PVar "rest")) (PList) (PCons PWild (PVar "vs"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "routeOf") (EVar "sx")) (EVar "ifaceRefNone")) (EVar "encl")) (EVar "useScope")) (EApp (EVar "CountImpls") (EVar "ifaceRefNone"))) (EVar "m")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EListLit)) (EVar "vs")))) (clause ((PCons (PVar "m") (PVar "rest")) (PCons (PVar "iface") (PVar "ifacesRest")) (PCons (PVar "v") (PVar "vs"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "topRouteV") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "iface")) (EVar "m")) (EVar "v")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "ifacesRest")) (EVar "vs")))))) (EApp (EApp (EApp (EVar "go") (EVar "monos0")) (EVar "ifaces0")) (EVar "vectors0"))))
(DTypeSig false "topRouteV" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Route"))))))))
(DFunDef false "topRouteV" ((PVar "sx") (PVar "encl") (PVar "useScope") (PVar "iface") (PVar "m") (PVar "goals")) (EMatch (EApp (EApp (EVar "vectorGoal") (EVar "iface")) (EVar "goals")) (arm (PCon "Some" (PTuple (PVar "g0") (PVar "gs"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "routeOfD") (EVar "sx")) (EVar "iface")) (EVar "encl")) (EVar "useScope")) (EApp (EVar "CountImpls") (EVar "iface"))) (EVar "g0")) (EVar "gs")) (EApp (EVar "reqWalkStart") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "routeOf") (EVar "sx")) (EVar "iface")) (EVar "encl")) (EVar "useScope")) (EApp (EVar "CountImpls") (EVar "iface"))) (EVar "m")))))
(DTypeSig false "vectorGoal" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "vectorGoal" (PWild (PList)) (EVar "None"))
(DFunDef false "vectorGoal" ((PVar "iface") (PCons (PVar "g0") (PVar "gs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString ""))) (EVar "None") (EApp (EVar "Some") (ETuple (EVar "g0") (EVar "gs")))))
(DTypeSig false "routesOfMonosTop" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "IfaceRef")) (TyApp (TyCon "List") (TyCon "Route"))))))))
(DFunDef false "routesOfMonosTop" ((PVar "sx") (PVar "encl") (PVar "useScope") (PVar "monos0") (PVar "ifaces0")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EListLit)) (clause ((PCons (PVar "m") (PVar "rest")) (PList)) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "routeOf") (EVar "sx")) (EVar "ifaceRefNone")) (EVar "encl")) (EVar "useScope")) (EApp (EVar "CountImpls") (EVar "ifaceRefNone"))) (EVar "m")) (EApp (EApp (EVar "go") (EVar "rest")) (EListLit)))) (clause ((PCons (PVar "m") (PVar "rest")) (PCons (PVar "iface") (PVar "ifacesRest"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "routeOf") (EVar "sx")) (EVar "iface")) (EVar "encl")) (EVar "useScope")) (EApp (EVar "CountImpls") (EVar "iface"))) (EVar "m")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "ifacesRest")))))) (EApp (EApp (EVar "go") (EVar "monos0")) (EVar "ifaces0"))))
(DTypeSig true "slotRoutes" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyCon "Route")))))))
(DFunDef false "slotRoutes" ((PVar "sx") (PVar "encl") (PVar "scope") (PVar "slots")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "slotRoute") (EVar "sx")) (EVar "encl")) (EVar "scope"))) (EVar "slots")))
(DTypeSig false "slotRoute" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "PredicateSlot") (TyCon "Route"))))))
(DFunDef false "slotRoute" ((PVar "sx") (PVar "encl") (PVar "scope") (PVar "slot")) (EMatch (EFieldAccess (EVar "slot") "psArgs") (arm (PCon "PSArgsKnown" (PCons (PVar "g0") (PVar "gs"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "routeOfD") (EVar "sx")) (EFieldAccess (EVar "slot") "psIface")) (EVar "encl")) (EVar "scope")) (EVar "KeepNone")) (EVar "g0")) (EVar "gs")) (EApp (EVar "reqWalkStart") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")))) (arm PWild () (EVar "RNone"))))
(DTypeSig true "solveExactReturnOnce" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "MethodReturnRequest") (TyCon "MethodReturnResolution"))))
(DFunDef false "solveExactReturnOnce" ((PVar "sx") (PVar "request")) (EMatch (EFieldAccess (EFieldAccess (EVar "request") "mrrResolution") "value") (arm (PCon "Some" (PVar "resolution")) () (EVar "resolution")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "resolution") (EApp (EApp (EVar "solveExactReturn") (EVar "sx")) (EVar "request"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "request") "mrrResolution")) (EApp (EVar "Some") (EVar "resolution")))) (DoExpr (EVar "resolution"))))))
(DTypeSig true "methodReturnAmbiguousWithoutGiven" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "MethodReturnRequest") (TyCon "Bool"))))
(DFunDef false "methodReturnAmbiguousWithoutGiven" ((PVar "mctx") (PVar "request")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "methodPredicateTemplateHasAbsent") (EFieldAccess (EVar "request") "mrrPredicateTemplate")) (EApp (EVar "isNone") (EApp (EApp (EVar "uniqueMethodTemplateGiven") (EFieldAccess (EVar "request") "mrrPredicateTemplate")) (EApp (EApp (EVar "givensOnChain") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EVar "request") "mrrScope"))))) (EBinOp ">=" (EApp (EApp (EApp (EVar "methodPredicateTemplateCandidateCount") (EFieldAccess (EVar "request") "mrrPredicateTemplate")) (EApp (EVar "ieRowsAll") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef") "value"))) (ELit (LInt 0))) (ELit (LInt 2)))))
(DTypeSig true "methodPredicateTemplateHasAbsent" (TyFun (TyCon "MethodPredicateTemplate") (TyCon "Bool")))
(DFunDef false "methodPredicateTemplateHasAbsent" ((PVar "template")) (EApp (EApp (EVar "anyListM") (EVar "isNone")) (EFieldAccess (EVar "template") "mptArguments")))
(DTypeSig false "methodPredicateTemplateCandidateCount" (TyFun (TyCon "MethodPredicateTemplate") (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "methodPredicateTemplateCandidateCount" (PWild PWild (PVar "count")) (EIf (EBinOp ">=" (EVar "count") (ELit (LInt 2))) (EVar "count") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "methodPredicateTemplateCandidateCount" (PWild (PList) (PVar "count")) (EVar "count"))
(DFunDef false "methodPredicateTemplateCandidateCount" ((PVar "template") (PCons (PVar "row") (PVar "rest")) (PVar "count")) (EApp (EApp (EApp (EVar "methodPredicateTemplateCandidateCount") (EVar "template")) (EVar "rest")) (EIf (EApp (EApp (EVar "methodPredicateTemplateMatchesRow") (EVar "template")) (EVar "row")) (EBinOp "+" (EVar "count") (ELit (LInt 1))) (EVar "count"))))
(DTypeSig false "methodPredicateTemplateMatchesRow" (TyFun (TyCon "MethodPredicateTemplate") (TyFun (TyCon "ImplRow") (TyCon "Bool"))))
(DFunDef false "methodPredicateTemplateMatchesRow" ((PVar "template") (PCon "ImplRow" PWild PWild (PVar "iface") (PVar "tys") PWild PWild PWild)) (EBinOp "&&" (EApp (EApp (EVar "sameIfaceDecl") (EFieldAccess (EVar "template") "mptInterface")) (EVar "iface")) (EMatch (EApp (EApp (EVar "methodPredicateTemplateHeadPairs") (EFieldAccess (EVar "template") "mptArguments")) (EVar "tys")) (arm (PCon "Some" (PVar "pairs")) () (EBlock (DoLet false false (PVar "subst") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EApp (EVar "matchOneSided") (EVar "matchStep")) (EVar "eqStr")) (EApp (EVar "matchEqMono") (EVar "subst"))) (EVar "pairs")) (EListLit)))))) (arm (PCon "None") () (EVar "False")))))
(DTypeSig false "methodPredicateTemplateHeadPairs" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "Ty") (TyCon "Mono")))))))
(DFunDef false "methodPredicateTemplateHeadPairs" ((PList) (PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "methodPredicateTemplateHeadPairs" ((PCons (PCon "Some" (PVar "argument")) (PVar "rest")) (PCons (PVar "head") (PVar "heads"))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (ETuple (EVar "head") (EVar "argument")) (EVar "$sec$s")))) (EApp (EApp (EVar "methodPredicateTemplateHeadPairs") (EVar "rest")) (EVar "heads"))))
(DFunDef false "methodPredicateTemplateHeadPairs" ((PCons (PCon "None") (PVar "rest")) (PCons PWild (PVar "heads"))) (EApp (EApp (EVar "methodPredicateTemplateHeadPairs") (EVar "rest")) (EVar "heads")))
(DFunDef false "methodPredicateTemplateHeadPairs" (PWild PWild) (EVar "None"))
(DTypeSig false "solveExactReturn" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "MethodReturnRequest") (TyCon "MethodReturnResolution"))))
(DFunDef false "solveExactReturn" ((PVar "sx") (PVar "request")) (EMatch (EApp (EApp (EVar "methodReturnWanted") (EFieldAccess (EVar "sx") "sxModule")) (EVar "request")) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "complete return solver received a legacy request")))) (arm (PCon "Some" (PVar "wanted")) () (EBlock (DoLet false false (PVar "predicate") (EFieldAccess (EVar "wanted") "predicate")) (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "normalize")) (EFieldAccess (EVar "predicate") "predicateArguments"))) (DoLet false false (PVar "gctx") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "givenFor") (EVar "gctx")) (EFieldAccess (EVar "predicate") "predicateInterface")) (EVar "args")) (EFieldAccess (EVar "wanted") "scope")) (arm (PCon "Some" (PVar "given")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteAssumption") (EVar "gctx")) (EFieldAccess (EVar "wanted") "scope")) (EVar "given"))) (DoExpr (ERecordCreate "MethodReturnResolution" ((fa "mrrWanted" (EVar "wanted")) (fa "mrrOutcome" (EApp (EVar "Solved") (EApp (EVar "givenEvidence") (EVar "given")))) (fa "mrrSelectedRow" (EVar "None"))))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "solveExactReturnInstance") (EVar "sx")) (EVar "request")) (EVar "wanted")) (EVar "args")))))))))
(DTypeSig false "solveExactReturnInstance" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "MethodReturnRequest") (TyFun (TyCon "Wanted") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "MethodReturnResolution"))))))
(DFunDef false "solveExactReturnInstance" ((PVar "_sx") (PVar "_request") (PVar "wanted") (PList)) (ERecordCreate "MethodReturnResolution" ((fa "mrrWanted" (EVar "wanted")) (fa "mrrOutcome" (EApp (EApp (EVar "Deferred") (EVar "wanted")) (EListLit (EVar "BlockingFinalization")))) (fa "mrrSelectedRow" (EVar "None")))))
(DFunDef false "solveExactReturnInstance" ((PVar "sx") (PVar "_request") (PVar "wanted") (PVar "args")) (EBlock (DoLet false false (PVar "env") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "bodyImplEnvRef") "value")) (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "wanted") "predicate") "predicateInterface")) (DoLet false false (PVar "selected") (EApp (EApp (EVar "orElseOpt") (EApp (EApp (EApp (EApp (EVar "ieSelectRowByIface") (EVar "sx")) (EVar "env")) (EVar "iface")) (EVar "args"))) (EApp (EApp (EApp (EVar "determinedGoalInstance") (EFieldAccess (EVar "sx") "sxModule")) (EVar "iface")) (EVar "args")))) (DoExpr (EMatch (EVar "selected") (arm (PCon "Some" (PAs "row" (PCon "ImplRow" PWild (PVar "inst") (PVar "selectedIface") PWild PWild PWild PWild))) () (EBlock (DoLet false false (PVar "prerequisites") (EApp (EApp (EApp (EVar "methodReturnPrerequisites") (EFieldAccess (EVar "sx") "sxModule")) (EVar "args")) (EVar "row"))) (DoExpr (ERecordCreate "MethodReturnResolution" ((fa "mrrWanted" (EVar "wanted")) (fa "mrrOutcome" (EApp (EVar "Solved") (EApp (EApp (EApp (EApp (EVar "InstanceEvidence") (EApp (EVar "RequestInstanceId") (EApp (EVar "instRefSeq") (EVar "inst")))) (EVar "args")) (EVar "prerequisites")) (EApp (EApp (EApp (EVar "instanceSuperEvidence") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "selectedIface")) (EVar "args"))))) (fa "mrrSelectedRow" (EApp (EVar "Some") (EVar "row")))))))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "outcome") (EIf (EApp (EApp (EApp (EVar "exactReturnDefers") (EFieldAccess (EVar "sx") "sxModule")) (EVar "wanted")) (EVar "args")) (EApp (EApp (EVar "Deferred") (EVar "wanted")) (EApp (EVar "exactReturnBlockers") (EVar "args"))) (EApp (EApp (EVar "Insoluble") (EVar "wanted")) (EVar "MissingInstance")))) (DoExpr (ERecordCreate "MethodReturnResolution" ((fa "mrrWanted" (EVar "wanted")) (fa "mrrOutcome" (EVar "outcome")) (fa "mrrSelectedRow" (EVar "None")))))))))))
(DTypeSig false "exactReturnDefers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Wanted") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "exactReturnDefers" ((PVar "mctx") (PVar "wanted") (PVar "args")) (EBinOp "||" (EBinOp "||" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "wanted") "predicate") "predicateInterface") "irName") (ELit (LString "Num"))) (EApp (EVar "not") (EApp (EApp (EVar "builtinClassPresent") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "BNum")))) (EApp (EVar "not") (EApp (EVar "allConcreteHeads") (EVar "args")))) (EApp (EApp (EApp (EApp (EVar "goalDefersOpenWorld") (EVar "mctx")) (EFieldAccess (EVar "wanted") "scope")) (EFieldAccess (EFieldAccess (EVar "wanted") "predicate") "predicateInterface")) (EVar "args"))))
(DTypeSig false "exactReturnBlockers" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "SolverBlocker"))))
(DFunDef false "exactReturnBlockers" ((PVar "args")) (EApp (EApp (EVar "map") (EVar "BlockingTypeVariable")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))
(DTypeSig false "methodReturnPrerequisites" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "PrerequisiteEvidence"))))))
(DFunDef false "methodReturnPrerequisites" ((PVar "mctx") (PVar "args") (PVar "row")) (EMatch (EApp (EApp (EApp (EVar "selectedRowReqMatch") (EVar "mctx")) (EVar "args")) (EVar "row")) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "reqs"))) () (EApp (EApp (EVar "map") (EBinOp ">>" (EApp (EApp (EVar "reqToObligation") (EVar "mctx")) (EVar "subst")) (EVar "prerequisiteEvidence"))) (EVar "reqs"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "instanceSuperEvidence" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "SuperEvidence"))))))
(DFunDef false "instanceSuperEvidence" ((PVar "gctx") (PVar "iface") (PVar "args")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "superIface") (PVar "superArgs"))) (ERecordCreate "SuperEvidence" ((fa "superInterface" (EVar "superIface")) (fa "superArguments" (EApp (EApp (EVar "optionOr") (EListLit)) (EVar "superArgs"))))))) (EApp (EApp (EApp (EVar "directSuperGoals") (EVar "gctx")) (EVar "iface")) (EVar "args"))))
(DTypeSig false "prerequisiteEvidence" (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "PrerequisiteEvidence")))
(DFunDef false "prerequisiteEvidence" ((PTuple (PVar "iface") (PVar "args"))) (ERecordCreate "PrerequisiteEvidence" ((fa "prerequisiteInterface" (EVar "iface")) (fa "prerequisiteArguments" (EVar "args")))))
(DTypeSig true "methodReturnResolutionValid" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "MethodReturnRequest") (TyFun (TyCon "MethodReturnResolution") (TyCon "Bool")))))
(DFunDef false "methodReturnResolutionValid" ((PVar "mctx") (PVar "request") (PVar "resolution")) (EBinOp "&&" (EApp (EApp (EApp (EVar "methodReturnWantedMatches") (EVar "mctx")) (EVar "request")) (EFieldAccess (EVar "resolution") "mrrWanted")) (EMatch (ETuple (EFieldAccess (EVar "resolution") "mrrOutcome") (EFieldAccess (EVar "resolution") "mrrSelectedRow")) (arm (PTuple (PCon "Solved" (PCon "GivenEvidence" PWild)) (PCon "None")) () (EVar "True")) (arm (PTuple (PCon "Solved" (PCon "SuperclassEvidence" (PVar "parent") (PVar "path"))) (PCon "None")) () (EMatch (EApp (EApp (EApp (EVar "projectedGivenOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "parent")) (EVar "path")) (arm (PCon "Some" (PVar "g")) () (EApp (EApp (EApp (EVar "slotStates") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "resolution") "mrrWanted") "predicate") "predicateInterface")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "resolution") "mrrWanted") "predicate") "predicateArguments")) (EFieldAccess (EVar "g") "geSlot"))) (arm (PCon "None") () (EVar "False")))) (arm (PTuple (PCon "Solved" (PCon "InstanceEvidence" (PVar "identity") (PVar "args") (PVar "prerequisites") PWild)) (PCon "Some" (PVar "row"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "methodReturnInstanceMatches") (EVar "identity")) (EVar "row")) (EApp (EApp (EVar "monoVecSameGiven") (EVar "args")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "resolution") "mrrWanted") "predicate") "predicateArguments"))) (EApp (EApp (EVar "methodReturnPrerequisitesMatch") (EVar "prerequisites")) (EApp (EApp (EApp (EVar "methodReturnPrerequisites") (EVar "mctx")) (EVar "args")) (EVar "row"))))) (arm (PTuple (PCon "Deferred" (PVar "wanted") PWild) (PCon "None")) () (EApp (EApp (EVar "wantedMatches") (EVar "wanted")) (EFieldAccess (EVar "resolution") "mrrWanted"))) (arm (PTuple (PCon "Insoluble" (PVar "wanted") PWild) (PCon "None")) () (EApp (EApp (EVar "wantedMatches") (EVar "wanted")) (EFieldAccess (EVar "resolution") "mrrWanted"))) (arm PWild () (EVar "False")))))
(DTypeSig false "methodReturnWantedMatches" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "MethodReturnRequest") (TyFun (TyCon "Wanted") (TyCon "Bool")))))
(DFunDef false "methodReturnWantedMatches" ((PVar "mctx") (PVar "request") (PVar "wanted")) (EMatch (EApp (EApp (EVar "methodReturnWanted") (EVar "mctx")) (EVar "request")) (arm (PCon "Some" (PVar "carried")) () (EApp (EApp (EVar "wantedMatches") (EVar "carried")) (EVar "wanted"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "wantedMatches" (TyFun (TyCon "Wanted") (TyFun (TyCon "Wanted") (TyCon "Bool"))))
(DFunDef false "wantedMatches" ((PVar "left") (PVar "right")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "left") "id") (EFieldAccess (EVar "right") "id")) (EApp (EApp (EVar "sameTraceEvId") (EFieldAccess (EVar "left") "destination")) (EFieldAccess (EVar "right") "destination"))) (EBinOp "==" (EFieldAccess (EVar "left") "scope") (EFieldAccess (EVar "right") "scope"))) (EApp (EApp (EVar "sameIfaceDecl") (EFieldAccess (EFieldAccess (EVar "left") "predicate") "predicateInterface")) (EFieldAccess (EFieldAccess (EVar "right") "predicate") "predicateInterface"))) (EApp (EApp (EVar "monoVecSameGiven") (EFieldAccess (EFieldAccess (EVar "left") "predicate") "predicateArguments")) (EFieldAccess (EFieldAccess (EVar "right") "predicate") "predicateArguments"))))
(DTypeSig false "methodReturnInstanceMatches" (TyFun (TyCon "RequestInstanceId") (TyFun (TyCon "ImplRow") (TyCon "Bool"))))
(DFunDef false "methodReturnInstanceMatches" ((PCon "RequestInstanceId" (PVar "identity")) (PCon "ImplRow" PWild (PVar "inst") PWild PWild PWild PWild PWild)) (EBinOp "==" (EVar "identity") (EApp (EVar "instRefSeq") (EVar "inst"))))
(DTypeSig false "methodReturnPrerequisitesMatch" (TyFun (TyApp (TyCon "List") (TyCon "PrerequisiteEvidence")) (TyFun (TyApp (TyCon "List") (TyCon "PrerequisiteEvidence")) (TyCon "Bool"))))
(DFunDef false "methodReturnPrerequisitesMatch" ((PList) (PList)) (EVar "True"))
(DFunDef false "methodReturnPrerequisitesMatch" ((PCons (PVar "left") (PVar "ls")) (PCons (PVar "right") (PVar "rs"))) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "sameIfaceDecl") (EFieldAccess (EVar "left") "prerequisiteInterface")) (EFieldAccess (EVar "right") "prerequisiteInterface")) (EApp (EApp (EVar "monoVecSameGiven") (EFieldAccess (EVar "left") "prerequisiteArguments")) (EFieldAccess (EVar "right") "prerequisiteArguments"))) (EApp (EApp (EVar "methodReturnPrerequisitesMatch") (EVar "ls")) (EVar "rs"))))
(DFunDef false "methodReturnPrerequisitesMatch" (PWild PWild) (EVar "False"))
(DTypeSig true "improveByUniqueImpl" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "improveByUniqueImpl" ((PVar "dyn") (PVar "sigIds") (PVar "goals")) (EApp (EApp (EApp (EApp (EVar "improveHolding") (EVar "dyn")) (EVar "sigIds")) (EVar "sigIds")) (EVar "goals")))
(DTypeSig false "improveHolding" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit"))))))
(DFunDef false "improveHolding" ((PVar "dyn") (PVar "constantIds") (PVar "rigidIds") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "o") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "improveGoal") (EVar "dyn")) (EVar "constantIds")) (EVar "rigidIds")) (EVar "o")) (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EVar "o"))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "determineByUniqueInstance" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "determineByUniqueInstance" ((PVar "mctx") (PVar "rigidIds") (PVar "obls")) (EApp (EApp (EApp (EVar "determineHolding") (EVar "mctx")) (ERecordCreate "HeldVars" ((fa "hvConstant" (EVar "rigidIds")) (fa "hvRigid" (EVar "rigidIds"))))) (EVar "obls")))
(DTypeSig true "determineKeeping" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "determineKeeping" ((PVar "mctx") (PVar "keptIds") (PVar "obls")) (EApp (EApp (EApp (EVar "determineHolding") (EVar "mctx")) (ERecordCreate "HeldVars" ((fa "hvConstant" (EVar "keptIds")) (fa "hvRigid" (EVar "omEmpty"))))) (EVar "obls")))
(DTypeSig true "settleDeterminedReads" (TyFun (TyCon "DynCtx") (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "UObligation"))) (TyCon "Unit"))))))
(DFunDef false "settleDeterminedReads" ((PVar "dyn") (PVar "sigIds") (PVar "unownedIds") (PVar "goals")) (ELetGroup ((lgb "mctx" (clause () (EFieldAccess (EVar "dyn") "dcModule"))) (lgb "held" (clause (PWild) (EBinOp "+" (EApp (EVar "listLen") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldReadsHeld") "value")) (EApp (EVar "listLen") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef") "value"))))) (lgb "go" (clause (PWild) (EBlock (DoExpr (EApp (EApp (EVar "settleFieldReads") (EVar "mctx")) (EVar "False"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldReadsHeld") "value")) (EBlock (DoLet false false (PVar "before") (EApp (EVar "held") (ELit LUnit))) (DoLet false false (PVar "window") (EApp (EVar "goals") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "improveByUniqueImpl") (EVar "dyn")) (EApp (EVar "sigIds") (ELit LUnit))) (EVar "window"))) (DoExpr (EApp (EApp (EApp (EVar "determineSettlingReads") (EVar "dyn")) (EVar "unownedIds")) (EVar "window"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "held") (ELit LUnit)) (EVar "before")) (EApp (EApp (EApp (EVar "determineByUniqueInstance") (EVar "mctx")) (EApp (EVar "unownedIds") (ELit LUnit))) (EVar "window")) (ELit LUnit))) (DoExpr (EApp (EVar "resolveShapedJoins") (EVar "dyn"))) (DoExpr (EApp (EApp (EVar "settleFieldReads") (EVar "mctx")) (EVar "False"))) (DoExpr (EIf (EBinOp "<" (EApp (EVar "held") (ELit LUnit)) (EVar "before")) (EApp (EVar "go") (ELit LUnit)) (ELit LUnit)))) (ELit LUnit))))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig false "determineSettlingReads" (TyFun (TyCon "DynCtx") (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "determineSettlingReads" ((PVar "dyn") (PVar "unownedIds") (PVar "newestFirst")) (ELetGroup ((lgb "mctx" (clause () (EFieldAccess (EVar "dyn") "dcModule"))) (lgb "settleReady" (clause ((PVar "acc")) (EBlock (DoLet false false (PVar "reads") (EApp (EVar "settleReadyReads") (EVar "mctx"))) (DoExpr (EMatch (EApp (EVar "resolveClosedJoins") (EVar "dyn")) (arm (PList) () (EBinOp "++" (EVar "reads") (EVar "acc"))) (arm (PVar "joins") () (EApp (EVar "settleReady") (EBinOp "++" (EBinOp "++" (EVar "joins") (EVar "reads")) (EVar "acc"))))))))) (lgb "window" (clause () (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "newestFirst")))) (lgb "posed" (clause (PWild) (EBinOp "+" (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls"))))) (lgb "posedAtStart" (clause () (EApp (EVar "posed") (ELit LUnit)))) (lgb "go" (clause (PWild (PList)) (ELit LUnit)) (clause ((PVar "unowned") (PCons (PTuple PWild (PVar "o")) (PVar "rest"))) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "held") (ERecordCreate "HeldVars" ((fa "hvConstant" (EVar "unowned")) (fa "hvRigid" (EVar "unowned"))))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EApp (EVar "determineGoal") (EVar "mctx")) (EVar "held")) (EVar "window")) (EVar "o")) (EVar "args")) (EBlock (DoLet false false (PVar "reached") (EApp (EVar "settleReady") (EListLit))) (DoLet false false (PVar "woken") (EApp (EApp (EVar "filterMap") (ELam ((PVar "i")) (EApp (EApp (EVar "map") (ELam ((PVar "g")) (ETuple (EVar "i") (EVar "g")))) (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EFieldAccess (EVar "window") "gwByIndex"))))) (EApp (EVar "dedupI") (EApp (EApp (EVar "flatMap") (EApp (EVar "goalsOnVar") (EVar "window"))) (EVar "reached"))))) (DoExpr (EApp (EApp (EApp (EVar "refileGoals") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "window")) (EVar "reached"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "posed") (ELit LUnit)) (EVar "posedAtStart")) (EApp (EApp (EVar "go") (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "unowned")))) (EVar "reached")) (EApp (EVar "unownedIds") (ELit LUnit)) (EVar "unowned"))) (EBinOp "++" (EVar "woken") (EVar "rest"))) (ELit LUnit)))) (EApp (EApp (EVar "go") (EVar "unowned")) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EApp (EVar "unownedIds") (ELit LUnit))) (EApp (EVar "reverseL") (EFieldAccess (EVar "window") "gwGoals")))))
(DData Private "HeldVars" () ((variant "HeldVars" (ConNamed (field "hvConstant" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "hvRigid" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig false "determineHolding" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeldVars") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "determineHolding" ((PVar "mctx") (PVar "held") (PVar "obls")) (EIf (EApp (EVar "isNonEmptyL") (EVar "obls")) (EApp (EApp (EApp (EApp (EVar "determineSweeps") (EVar "mctx")) (EVar "held")) (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "obls"))) (EBinOp "+" (EApp (EVar "listLen") (EVar "obls")) (ELit (LInt 1)))) (ELit LUnit)))
(DTypeSig false "determineSweeps" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeldVars") (TyFun (TyCon "GoalWindow") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "determineSweeps" ((PVar "mctx") (PVar "held") (PVar "window") (PVar "fuel")) (EIf (EBinOp "&&" (EBinOp ">" (EVar "fuel") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EApp (EVar "determineByUniqueInstanceGo") (EVar "mctx")) (EVar "held")) (EVar "window")) (EVar "False")) (EFieldAccess (EVar "window") "gwGoals"))) (EApp (EApp (EApp (EApp (EVar "determineSweeps") (EVar "mctx")) (EVar "held")) (EVar "window")) (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (ELit LUnit)))
(DTypeSig false "determineByUniqueInstanceGo" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeldVars") (TyFun (TyCon "GoalWindow") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "UObligation"))) (TyCon "Bool")))))))
(DFunDef false "determineByUniqueInstanceGo" ((PVar "mctx") (PVar "held") (PVar "window") (PVar "changed0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "changed") (PList)) (EVar "changed")) (clause ((PVar "changed") (PCons (PTuple PWild (PVar "o")) (PVar "rest"))) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "now") (EApp (EApp (EApp (EApp (EApp (EVar "determineGoal") (EVar "mctx")) (EVar "held")) (EVar "window")) (EVar "o")) (EVar "args"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "||" (EVar "now") (EVar "changed"))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EVar "changed0")) (EVar "xs0"))))
(DTypeSig false "determineGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeldVars") (TyFun (TyCon "GoalWindow") (TyFun (TyCon "UObligation") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))))
(DFunDef false "determineGoal" ((PVar "mctx") (PVar "held") (PVar "window") (PVar "o") (PVar "args")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "posedByLocalUses") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EApp (EApp (EApp (EApp (EApp (EVar "determineHeldGoal") (EVar "mctx")) (ERecordCreate "HeldVars" ((fa "hvConstant" (EApp (EApp (EApp (EVar "withDeclaredVars") (EVar "mctx")) (EFieldAccess (EVar "held") "hvConstant")) (EVar "args"))) (fa "hvRigid" (EApp (EApp (EApp (EVar "withDeclaredVars") (EVar "mctx")) (EFieldAccess (EVar "held") "hvRigid")) (EVar "args")))))) (EVar "window")) (EVar "o")) (EVar "args"))))
(DTypeSig false "withDeclaredVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "withDeclaredVars" ((PVar "mctx") (PVar "rigidIds") (PVar "args")) (EBlock (DoLet false false (PVar "declared") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterList") (ELam ((PVar "k")) (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "declared")))) (EApp (EApp (EVar "map") (EVar "intToString")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))) (EVar "rigidIds")))))
(DTypeSig false "determineHeldGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeldVars") (TyFun (TyCon "GoalWindow") (TyFun (TyCon "UObligation") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))))
(DFunDef false "determineHeldGoal" ((PVar "mctx") (PVar "held") (PVar "window") (PVar "o") (PVar "args")) (EBinOp "||" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "commitSoleCandidate") (EVar "mctx")) (EVar "held")) (EListLit (EVar "window"))) (EVar "o")) (EVar "args")) (EApp (EApp (EApp (EVar "determinationCandidates") (EVar "mctx")) (EVar "window")) (EVar "args"))) (EApp (EApp (EApp (EApp (EApp (EVar "commitSoleGiven") (EVar "mctx")) (EVar "held")) (EVar "window")) (EVar "o")) (EVar "args"))))
(DTypeSig false "commitSoleGiven" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeldVars") (TyFun (TyCon "GoalWindow") (TyFun (TyCon "UObligation") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))))
(DFunDef false "commitSoleGiven" ((PVar "mctx") (PRec "HeldVars" ((rf "hvConstant" None) (rf "hvRigid" None)) false) (PVar "window") (PVar "o") (PVar "args")) (EIf (EBinOp "||" (EApp (EVar "monoVectorClosed") (EVar "args")) (EApp (EApp (EVar "goalVarsAllHeld") (EVar "hvConstant")) (EVar "args"))) (EVar "False") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EApp (EVar "ifaceVectorsAt") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")) (arm (PList) () (EVar "False")) (arm (PVar "vectors") () (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args"))) (DoLet false true (PVar "couldAnswer") (ELam ((PVar "vector")) (EApp (EApp (EApp (EApp (EApp (EVar "vectorUnifies") (EVar "mctx")) (EApp (EApp (EVar "withVarsOf") (EVar "vector")) (EVar "hvRigid"))) (EVar "args")) (EVar "vector")) (EApp (EVar "Ref") (EListLit))))) (DoLet false false (PVar "sole") (EMatch (EApp (EApp (EVar "filterList") (EVar "couldAnswer")) (EVar "vectors")) (arm (PCons (PVar "vector") (PVar "more")) ((GBool (EApp (EApp (EVar "allList") (EApp (EVar "walkMonosSame") (EVar "vector"))) (EVar "more")))) (EApp (EVar "Some") (EVar "vector"))) (arm PWild () (EVar "None")))) (DoExpr (EMatch (EVar "sole") (arm (PCon "Some" (PVar "vector")) ((GBool (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "goalIsProjection") (EVar "args")) (EVar "rows"))) (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "hvRigid")) (EVar "args")) (EVar "rows")))) (EApp (EApp (EVar "allList") (ELam ((PVar "cand")) (EApp (EApp (EApp (EApp (EVar "givesTypesOf") (EVar "mctx")) (EVar "args")) (EVar "vector")) (EApp (EVar "snd") (EVar "cand"))))) (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "omEmpty")) (EVar "args")) (EVar "rows")))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "commitHead") (EVar "mctx")) (EApp (EApp (EVar "withVarsOf") (EVar "vector")) (EVar "hvConstant"))) (EListLit (EVar "window"))) (EVar "o")) (EVar "args")) (ELam (PWild) (EVar "vector"))) (ELam (PWild) (ELit LUnit)))) (arm PWild () (EVar "False"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "givesTypesOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))) (TyCon "Bool"))))))
(DFunDef false "givesTypesOf" ((PVar "mctx") (PVar "args") (PVar "vector") (PVar "subst")) (EBlock (DoLet false false (PVar "reached") (EApp (EApp (EVar "map") (EApp (EVar "cohApply") (EApp (EVar "Ref") (EVar "subst")))) (EVar "args"))) (DoLet false false (PVar "shared") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (DoLet false false (PVar "own") (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "i")) (EVar "shared"))))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "vector")))) (DoLet false false (PVar "held") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "intToString")) (EBinOp "++" (EVar "own") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "reached"))))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "vectorUnifies") (EVar "mctx")) (EVar "held")) (EVar "reached")) (EVar "vector")) (EApp (EVar "Ref") (EListLit))))))
(DTypeSig false "commitSoleCandidate" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeldVars") (TyFun (TyApp (TyCon "List") (TyCon "GoalWindow")) (TyFun (TyCon "UObligation") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))) (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono")))))) (TyCon "Bool"))))))))
(DFunDef false "commitSoleCandidate" ((PVar "mctx") (PRec "HeldVars" ((rf "hvConstant" None) (rf "hvRigid" None)) false) (PVar "windows") (PVar "o") (PVar "args") (PVar "counted")) (EIf (EBinOp "||" (EApp (EVar "monoVectorClosed") (EVar "args")) (EApp (EApp (EVar "goalVarsAllHeld") (EVar "hvConstant")) (EVar "args"))) (EVar "False") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args"))) (DoLet false false (PVar "unifying") (EIf (EApp (EApp (EVar "goalIsProjection") (EVar "args")) (EVar "rows")) (EListLit) (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "hvRigid")) (EVar "args")) (EVar "rows")))) (DoExpr (EMatch (EApp (EVar "counted") (EVar "unifying")) (arm (PList (PTuple (PVar "row") PWild)) ((GBool (EBinOp "&&" (EApp (EApp (EApp (EApp (EVar "rowBindsNone") (EVar "mctx")) (EVar "hvConstant")) (EVar "args")) (EVar "row")) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "givenRulesOut") (EVar "mctx")) (EVar "hvRigid")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")) (EVar "row")))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "commitHead") (EVar "mctx")) (EVar "hvConstant")) (EVar "windows")) (EVar "o")) (EVar "args")) (ELam (PWild) (EApp (EApp (EVar "freshRowHeads") (EVar "mctx")) (EVar "row")))) (ELam (PWild) (EApp (EApp (EApp (EVar "fileDeterminedRow") (EVar "mctx")) (EVar "row")) (EVar "args"))))) (arm PWild () (EVar "False"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "commitHead" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "GoalWindow")) (TyFun (TyCon "UObligation") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "Mono"))) (TyFun (TyFun (TyCon "Unit") (TyCon "Unit")) (TyCon "Bool")))))))))
(DFunDef false "commitHead" ((PVar "mctx") (PVar "constantIds") (PVar "windows") (PVar "o") (PVar "args") (PVar "head") (PVar "committed")) (EBlock (DoLet false false (PVar "cells") (EApp (EVar "distinctCells") (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args")))) (DoLet false false (PVar "sizeBefore") (EApp (EVar "monoSizes") (EVar "args"))) (DoExpr (EApp (EApp (EVar "enterLevel") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "types") (EApp (EApp (EApp (EVar "atDepthOf") (EVar "mctx")) (EVar "args")) (EVar "head"))) (DoExpr (EApp (EApp (EVar "exitLevel") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "commitImprovement") (EApp (EVar "dynFor") (EApp (EApp (EVar "mctxAt") (EFieldAccess (EVar "o") "loc")) (EVar "mctx")))) (EVar "constantIds")) (EApp (EApp (EVar "zip") (EVar "args")) (EVar "types")))) (DoExpr (EApp (EVar "committed") (ELit LUnit))) (DoLet false false (PVar "nowIds") (EApp (EVar "dedupI") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (DoLet false false (PVar "bound") (EApp (EApp (EVar "filterMap") (EVar "variableBecame")) (EVar "cells"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "window")) (EApp (EApp (EVar "fileUnderBound") (EVar "window")) (EVar "bound")))) (EVar "windows"))) (DoExpr (EBinOp "||" (EBinOp "/=" (EApp (EVar "monoSizes") (EVar "args")) (EVar "sizeBefore")) (EBinOp "/=" (EApp (EVar "listLen") (EVar "nowIds")) (EApp (EVar "listLen") (EVar "cells")))))))
(DTypeSig true "determinePrerequisite" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "GoalWindow")) (TyFun (TyFun (TyCon "Unit") (TyCon "Bool")) (TyFun (TyCon "UObligation") (TyCon "Bool")))))))
(DFunDef false "determinePrerequisite" ((PVar "mctx") (PVar "rigidIds") (PVar "windows") (PVar "ends") (PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "ids") (EApp (EVar "dedupI") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (DoLet false false (PVar "held") (EApp (EApp (EApp (EVar "withDeclaredVars") (EVar "mctx")) (EVar "rigidIds")) (EVar "args"))) (DoLet false true (PVar "settles") (ELam ((PTuple PWild (PVar "subst"))) (EBlock (DoLet false false (PVar "bound") (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EVar "isSome") (EApp (EApp (EVar "lookupAssocI") (EVar "i")) (EVar "subst"))))) (EVar "ids"))) (DoExpr (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "bound")) (EBinOp "&&" (EApp (EApp (EApp (EApp (EApp (EVar "siblingsStayReachable") (EVar "mctx")) (EVar "held")) (EVar "windows")) (EVar "bound")) (EVar "subst")) (EApp (EVar "ends") (ELit LUnit)))))))) (DoExpr (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "posedByLocalUses") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "ids"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "commitSoleCandidate") (EVar "mctx")) (ERecordCreate "HeldVars" ((fa "hvConstant" (EVar "held")) (fa "hvRigid" (EVar "held"))))) (EVar "windows")) (EVar "o")) (EVar "args")) (ELam ((PVar "unifying")) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "cand")) (EApp (EApp (EVar "rowCountsFor") (EVar "args")) (EApp (EVar "fst") (EVar "cand"))))) (EVar "unifying")) (arm (PList (PVar "cand")) ((GBool (EApp (EVar "settles") (EVar "cand")))) (EListLit (EVar "cand"))) (arm PWild () (EListLit)))))))))
(DTypeSig false "siblingsStayReachable" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "GoalWindow")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))) (TyCon "Bool")))))))
(DFunDef false "siblingsStayReachable" ((PVar "mctx") (PVar "rigidIds") (PVar "windows") (PVar "bound") (PVar "subst")) (EBlock (DoLet false false (PVar "scratch") (EApp (EVar "Ref") (EVar "subst"))) (DoLet false true (PVar "stillReachable") (ELam ((PVar "s")) (ELam ((PVar "after")) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "after")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "s") "pred") "iface")) (EVar "after")))) (EApp (EApp (EApp (EApp (EApp (EVar "givenReachable") (EVar "mctx")) (EVar "rigidIds")) (EFieldAccess (EFieldAccess (EVar "s") "pred") "iface")) (EVar "after")) (EFieldAccess (EVar "s") "uoScope")))))) (DoLet false true (PVar "reachable") (ELam ((PVar "s")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "s"))) (DoExpr (EBinOp "||" (EApp (EApp (EVar "anyList") (EApp (EVar "rowHeadMatches") (EVar "args"))) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "s") "pred") "iface")) (EVar "args"))) (EApp (EApp (EVar "stillReachable") (EVar "s")) (EApp (EApp (EVar "map") (EApp (EVar "cohApply") (EVar "scratch"))) (EVar "args")))))))) (DoLet false true (PVar "staysReachable") (ELam ((PVar "window")) (EApp (EApp (EVar "allList") (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "option") (EVar "True")) (EVar "reachable")) (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EFieldAccess (EVar "window") "gwByIndex"))))) (EApp (EVar "dedupI") (EApp (EApp (EVar "flatMap") (EApp (EVar "goalsFiledUnder") (EFieldAccess (EFieldAccess (EVar "window") "gwPredsByVar") "value"))) (EVar "bound")))))) (DoExpr (EApp (EApp (EVar "allList") (EVar "staysReachable")) (EVar "windows")))))
(DTypeSig false "rowBindsNone" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyCon "Bool"))))))
(DFunDef false "rowBindsNone" ((PVar "mctx") (PVar "constantIds") (PVar "args") (PVar "row")) (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EVar "headsUnifier") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "constantIds")) (EVar "args")) (EApp (EApp (EVar "freshRowHeads") (EVar "mctx")) (EVar "row")))))
(DTypeSig true "givenRulesOut" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyFun (TyCon "ImplRow") (TyCon "Bool"))))))))
(DFunDef false "givenRulesOut" ((PVar "mctx") (PVar "rigidIds") (PVar "iface") (PVar "args") (PVar "scope") (PVar "row")) (EBlock (DoLet false true (PVar "outside") (ELam ((PVar "vector")) (EBlock (DoLet false false (PVar "held") (EApp (EApp (EVar "withVarsOf") (EVar "vector")) (EVar "rigidIds"))) (DoExpr (EBinOp "&&" (EApp (EApp (EApp (EApp (EApp (EVar "vectorUnifies") (EVar "mctx")) (EVar "held")) (EVar "args")) (EVar "vector")) (EApp (EVar "Ref") (EListLit))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "option") (EVar "True")) (EApp (EApp (EApp (EApp (EVar "vectorUnifies") (EVar "mctx")) (EVar "held")) (EVar "args")) (EVar "vector"))) (EApp (EApp (EApp (EApp (EVar "headsUnifier") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "held")) (EVar "args")) (EApp (EApp (EVar "freshRowHeads") (EVar "mctx")) (EVar "row")))))))))) (DoExpr (EApp (EApp (EVar "anyList") (EVar "outside")) (EApp (EApp (EApp (EApp (EVar "ifaceVectorsAt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope"))))))
(DTypeSig true "givenReachable" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyCon "Bool")))))))
(DFunDef false "givenReachable" ((PVar "mctx") (PVar "rigidIds") (PVar "iface") (PVar "args") (PVar "scope")) (EApp (EApp (EVar "anyList") (ELam ((PVar "vector")) (EApp (EApp (EApp (EApp (EApp (EVar "vectorUnifies") (EVar "mctx")) (EApp (EApp (EVar "withVarsOf") (EVar "vector")) (EVar "rigidIds"))) (EVar "args")) (EVar "vector")) (EApp (EVar "Ref") (EListLit))))) (EApp (EApp (EApp (EApp (EVar "ifaceVectorsAt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope"))))
(DTypeSig false "withVarsOf" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "withVarsOf" ((PVar "vector") (PVar "rigidIds")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "intToString")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "vector")))) (EVar "rigidIds")))
(DTypeSig false "vectorUnifies" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono")))) (TyCon "Bool")))))))
(DFunDef false "vectorUnifies" ((PVar "mctx") (PVar "held") (PVar "args") (PVar "vector") (PVar "scratch")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "listLen") (EVar "vector")) (EApp (EVar "listLen") (EVar "args"))) (EApp (EApp (EVar "cohOverlapGo") (EVar "scratch")) (EApp (EApp (EApp (EVar "rigidSigPairs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "held")) (EApp (EApp (EVar "zip") (EVar "args")) (EVar "vector"))))))
(DTypeSig true "fileDeterminedRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplRow") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))
(DFunDef false "fileDeterminedRow" ((PVar "_mctx") PWild (PList)) (ELit LUnit))
(DFunDef false "fileDeterminedRow" ((PVar "mctx") (PVar "row") (PCons (PVar "first") (PVar "rest"))) (EMatch (EApp (EVar "normalize") (EVar "first")) (arm (PCon "TVar" (PVar "cell")) () (EBlock (DoLet false false (PVar "table") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "determinedRowsRef") "value")) (DoLet false false (PVar "filed") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "table")))) (DoLet false false (PVar "entry") (ETuple (EVar "row") (EApp (EApp (EVar "map") (EVar "normalize")) (EBinOp "::" (EVar "first") (EVar "rest"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "determinedRowsRef")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "tyvarId") (EVar "cell"))) (EBinOp "::" (EVar "entry") (EVar "filed"))) (EVar "table")))))) (arm PWild () (ELit LUnit))))
(DTypeSig true "refileDeterminedRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "refileDeterminedRows" ((PVar "mctx") PWild) (EBlock (DoLet false false (PVar "table") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "determinedRowsRef") "value")) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "IdMap.isEmpty") (EVar "table"))) (EBlock (DoLet false false (PVar "entries") (EApp (EVar "reverseL") (EApp (EApp (EVar "flatMap") (EVar "identity")) (EApp (EVar "IdMap.values") (EVar "table"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "determinedRowsRef")) (EVar "Map.empty"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "entry")) (EApp (EApp (EApp (EVar "fileDeterminedRow") (EVar "mctx")) (EApp (EVar "fst") (EVar "entry"))) (EApp (EVar "snd") (EVar "entry"))))) (ELit LUnit)) (EVar "entries")))) (ELit LUnit)))))
(DTypeSig true "goalVarsAllHeld" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "goalVarsAllHeld" ((PVar "rigidIds") (PVar "args")) (EApp (EApp (EVar "allList") (ELam ((PVar "c")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EApp (EVar "tyvarId") (EVar "c")))) (EVar "rigidIds")))) (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args"))))
(DTypeSig true "determinationCandidates" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalWindow") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))) (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))))))))
(DFunDef false "determinationCandidates" ((PVar "mctx") (PVar "window") (PVar "args") (PVar "unifying")) (EApp (EApp (EVar "filterList") (ELam ((PVar "cand")) (EBinOp "&&" (EApp (EApp (EVar "rowCountsFor") (EVar "args")) (EApp (EVar "fst") (EVar "cand"))) (EApp (EApp (EApp (EVar "siblingsStaySatisfiable") (EVar "mctx")) (EVar "window")) (EApp (EVar "snd") (EVar "cand")))))) (EVar "unifying")))
(DTypeSig true "goalWindowOf" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "GoalWindow"))))
(DFunDef false "goalWindowOf" ((PVar "gctx") (PVar "obls")) (EBlock (DoLet false false (PVar "constraining") (EIf (EApp (EApp (EVar "builtinClassPresent") (EVar "gctx")) (EVar "BNum")) (EVar "obls") (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EBinOp "/=" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName") (ELit (LString "Num"))))) (EVar "obls")))) (DoLet false false (PVar "posed") (EApp (EVar "indexed") (EApp (EApp (EVar "distinctOpenGoals") (EVar "gctx")) (EVar "constraining")))) (DoLet false false (PVar "goals") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "i") (PTuple (PVar "o") PWild))) (ETuple (EVar "i") (EVar "o")))) (EVar "posed"))) (DoLet false false (PVar "byVar") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PTuple (PVar "i") (PVar "o"))) (EApp (EApp (EApp (EApp (EVar "fileGoal") (EVar "gctx")) (EVar "i")) (EVar "o")) (EVar "m")))) (EVar "Map.empty")) (EVar "goals"))) (DoExpr (ERecordCreate "GoalWindow" ((fa "gwGoals" (EVar "goals")) (fa "gwByIndex" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PTuple (PVar "i") (PVar "o"))) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "i")) (EVar "o")) (EVar "m")))) (EVar "Map.empty")) (EVar "goals"))) (fa "gwByVar" (EApp (EVar "Ref") (EVar "byVar"))) (fa "gwPredsByVar" (EApp (EVar "Ref") (EIf (EApp (EApp (EVar "allList") (ELam ((PTuple PWild (PTuple PWild (PVar "isNew")))) (EVar "isNew"))) (EVar "posed")) (EVar "byVar") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PTuple (PVar "i") (PTuple (PVar "o") (PVar "isNew")))) (EIf (EVar "isNew") (EApp (EApp (EApp (EApp (EVar "fileGoal") (EVar "gctx")) (EVar "i")) (EVar "o")) (EVar "m")) (EVar "m")))) (EVar "Map.empty")) (EVar "posed"))))))))))
(DTypeSig false "distinctOpenGoals" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "Bool"))))))
(DFunDef false "distinctOpenGoals" ((PVar "gctx") (PVar "obls")) (ELetGroup ((lgb "go" (clause (PWild PWild (PList)) (EListLit)) (clause ((PVar "seen") (PVar "shapes") (PCons (PVar "o") (PVar "rest"))) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o"))) (DoExpr (EMatch (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args")) (arm (PList) () (EApp (EApp (EApp (EVar "go") (EVar "seen")) (EVar "shapes")) (EVar "rest"))) (arm (PVar "ids") ((GBool (EApp (EApp (EVar "posedByLocalUses") (EVar "gctx")) (EVar "ids")))) (EApp (EApp (EApp (EVar "go") (EVar "seen")) (EVar "shapes")) (EVar "rest"))) (arm (PVar "ids") () (EBlock (DoLet false false (PVar "shape") (ETuple (EVar "ids") (EApp (EVar "monoSizes") (EVar "args")) (EApp (EApp (EVar "predicateHeads") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")))) (DoLet false false (PVar "indices") (EApp (EVar "openIndexIds") (EVar "args"))) (DoLet false false (PVar "key") (ETuple (EVar "shape") (EVar "indices"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "posing") (EVar "o")) (EVar "args")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "Map.get") (EVar "key")) (EVar "seen")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "go") (EVar "seen")) (EVar "shapes")) (EVar "rest"))) (arm (PCon "Some" (PTuple (PVar "alike") (PVar "isNew"))) () (EBlock (DoLet false false (PVar "seen2") (EApp (EApp (EApp (EVar "Map.insert") (EVar "key")) (EVar "alike")) (EVar "seen"))) (DoExpr (EIf (EBinOp "==" (EVar "indices") (ETuple (EListLit) (EListLit))) (EBinOp "::" (ETuple (EVar "o") (EVar "isNew")) (EApp (EApp (EApp (EVar "go") (EVar "seen2")) (EVar "shapes")) (EVar "rest"))) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "Map.get") (EVar "shape")) (EVar "shapes")))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "sameButIndices") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args"))) (EVar "others")) (EBinOp "::" (ETuple (EVar "o") (EVar "False")) (EApp (EApp (EApp (EVar "go") (EVar "seen2")) (EVar "shapes")) (EVar "rest"))) (EBlock (DoLet false false (PVar "shapes2") (EApp (EApp (EApp (EVar "Map.insert") (EVar "shape")) (EBinOp "::" (ETuple (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") (EVar "args")) (EVar "others"))) (EVar "shapes"))) (DoExpr (EBinOp "::" (ETuple (EVar "o") (EVar "True")) (EApp (EApp (EApp (EVar "go") (EVar "seen2")) (EVar "shapes2")) (EVar "rest")))))))))))))))))))))) (EApp (EApp (EApp (EVar "go") (EVar "Map.empty")) (EVar "Map.empty")) (EVar "obls"))))
(DTypeSig false "openIndexIds" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "openIndexIds" ((PVar "args")) (ETuple (EApp (EVar "IdMap.keys") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "effectCells") (EVar "t")) (EVar "acc")))) (EVar "IdMap.empty")) (EVar "args"))) (EApp (EVar "IdMap.keys") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EVar "acc")))) (EVar "IdMap.empty")) (EVar "args")))))
(DTypeSig false "sameButIndices" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "Bool")))))
(DFunDef false "sameButIndices" ((PVar "iface") (PVar "args") (PTuple (PVar "otherIface") (PVar "others"))) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "sameIfaceDecl") (EVar "iface")) (EVar "otherIface")) (EBinOp "==" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EVar "others")))) (EApp (EApp (EVar "allList") (ELam ((PTuple (PVar "a") (PVar "b"))) (EApp (EApp (EVar "cohEqMono") (EVar "a")) (EVar "b")))) (EApp (EApp (EVar "zip") (EVar "args")) (EVar "others")))))
(DTypeSig false "predicateHeads" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "predicateHeads" ((PVar "iface") (PVar "args")) (EBinOp "::" (EFieldAccess (EVar "iface") "irName") (EApp (EApp (EVar "map") (ELam ((PVar "a")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "headTyconNameMono") (EVar "a"))))) (EVar "args"))))
(DData Private "PosedPredicate" () ((variant "PosedPredicate" (ConPos (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyApp (TyCon "Map") (TyCon "ScopeId")) (TyCon "Unit"))))) ())
(DTypeSig false "posing" (TyFun (TyCon "UObligation") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "PosedPredicate")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "PosedPredicate")) (TyCon "Bool")))))))
(DFunDef false "posing" ((PVar "o") (PVar "args") (PVar "posed")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Some") (ETuple (EListLit (EApp (EApp (EApp (EVar "PosedPredicate") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EApp (EApp (EApp (EVar "IdMap.insert") (EFieldAccess (EVar "o") "uoScope")) (ELit LUnit)) (EVar "Map.empty")))) (EVar "True")))) (clause ((PCons (PAs "p" (PCon "PosedPredicate" (PVar "iface") (PVar "pArgs") (PVar "scopes"))) (PVar "rest"))) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "walkGoalSame") (EVar "iface")) (EVar "pArgs")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args"))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "others") (PVar "isNew"))) (ETuple (EBinOp "::" (EVar "p") (EVar "others")) (EVar "isNew")))) (EApp (EVar "go") (EVar "rest"))) (EIf (EApp (EApp (EVar "IdMap.has") (EFieldAccess (EVar "o") "uoScope")) (EVar "scopes")) (EVar "None") (EIf (EVar "otherwise") (EApp (EVar "Some") (ETuple (EBinOp "::" (EApp (EApp (EApp (EVar "PosedPredicate") (EVar "iface")) (EVar "pArgs")) (EApp (EApp (EApp (EVar "IdMap.insert") (EFieldAccess (EVar "o") "uoScope")) (ELit LUnit)) (EVar "scopes"))) (EVar "rest")) (EVar "False"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "posed"))))
(DTypeSig false "fileGoal" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Int") (TyFun (TyCon "UObligation") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))))
(DFunDef false "fileGoal" ((PVar "gctx") (PVar "i") (PVar "o") (PVar "byVar")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "id")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "i")) (ELit LUnit)) (EApp (EApp (EVar "optionOr") (EVar "IdMap.empty")) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "m"))))) (EVar "m")))) (EVar "byVar")) (EApp (EVar "dedupI") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o"))))))
(DTypeSig true "goalsOnVar" (TyFun (TyCon "GoalWindow") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "goalsOnVar" ((PVar "window") (PVar "id")) (EApp (EApp (EVar "goalsFiledUnder") (EFieldAccess (EFieldAccess (EVar "window") "gwByVar") "value")) (EVar "id")))
(DTypeSig false "variableBecame" (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Tyvar"))) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "variableBecame" ((PTuple (PVar "id") (PVar "cell"))) (EMatch (EFieldAccess (EVar "cell") "value") (arm (PCon "Unbound" PWild PWild) () (EVar "None")) (arm (PCon "Link" PWild) () (EApp (EVar "Some") (ETuple (EVar "id") (EApp (EVar "dedupI") (EApp (EVar "monoUnboundIds") (EApp (EVar "TVar") (EVar "cell")))))))))
(DTypeSig false "fileUnderBound" (TyFun (TyCon "GoalWindow") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))) (TyCon "Unit"))))
(DFunDef false "fileUnderBound" (PWild (PList)) (ELit LUnit))
(DFunDef false "fileUnderBound" ((PVar "window") (PVar "bound")) (EBlock (DoLet false true (PVar "under") (ELam ((PVar "table")) (ELam ((PTuple (PVar "id") (PVar "ids"))) (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "table")) (arm (PCon "None") () (EVar "table")) (arm (PCon "Some" (PVar "goals")) () (EApp (EApp (EApp (EVar "fold") (EApp (EVar "fileGoalsAt") (EVar "goals"))) (EVar "table")) (EVar "ids"))))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "window") "gwByVar")) (EApp (EApp (EApp (EVar "fold") (EVar "under")) (EFieldAccess (EFieldAccess (EVar "window") "gwByVar") "value")) (EVar "bound")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "window") "gwPredsByVar")) (EApp (EApp (EApp (EVar "fold") (EVar "under")) (EFieldAccess (EFieldAccess (EVar "window") "gwPredsByVar") "value")) (EVar "bound"))))))
(DTypeSig false "fileGoalsAt" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "fileGoalsAt" ((PVar "goals") (PVar "table") (PVar "id")) (EBlock (DoLet false false (PVar "there") (EApp (EApp (EVar "optionOr") (EVar "IdMap.empty")) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "table")))) (DoExpr (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (EApp (EApp (EVar "IdMap.union") (EVar "there")) (EVar "goals"))) (EVar "table")))))
(DTypeSig false "refileGoals" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "GoalWindow") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "refileGoals" (PWild PWild (PList)) (ELit LUnit))
(DFunDef false "refileGoals" ((PVar "gctx") (PVar "window") (PVar "boundIds")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "refileIn") (EVar "gctx")) (EVar "window")) (EVar "boundIds")) (EFieldAccess (EVar "window") "gwByVar"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "refileIn") (EVar "gctx")) (EVar "window")) (EVar "boundIds")) (EFieldAccess (EVar "window") "gwPredsByVar")))))
(DTypeSig false "refileIn" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "GoalWindow") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (TyCon "Unit"))))))
(DFunDef false "refileIn" ((PVar "gctx") (PVar "window") (PVar "boundIds") (PVar "table")) (EApp (EApp (EVar "$setRef") (EVar "table")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "i")) (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EFieldAccess (EVar "window") "gwByIndex")) (arm (PCon "Some" (PVar "g")) () (EApp (EApp (EApp (EApp (EVar "fileGoal") (EVar "gctx")) (EVar "i")) (EVar "g")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))) (EFieldAccess (EVar "table") "value")) (EApp (EVar "dedupI") (EApp (EApp (EVar "flatMap") (EApp (EVar "goalsFiledUnder") (EFieldAccess (EVar "table") "value"))) (EVar "boundIds"))))))
(DTypeSig false "goalsFiledUnder" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "goalsFiledUnder" ((PVar "byVar") (PVar "id")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "IdMap.keys")) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "byVar"))))
(DTypeSig false "rowHeadSubstRigid" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono")))))))))
(DFunDef false "rowHeadSubstRigid" ((PVar "mctx") (PVar "rigidIds") (PVar "args") (PVar "row")) (EBlock (DoLet false false (PVar "heads") (EApp (EApp (EVar "freshRowHeads") (EVar "mctx")) (EVar "row"))) (DoLet false false (PVar "scratch") (EApp (EVar "Ref") (EListLit))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "listLen") (EVar "heads")) (EApp (EVar "listLen") (EVar "args"))) (EApp (EApp (EVar "cohOverlapGo") (EVar "scratch")) (EApp (EApp (EApp (EVar "rigidSigPairs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "rigidIds")) (EApp (EApp (EVar "zip") (EVar "args")) (EVar "heads"))))) (EApp (EVar "Some") (EUnOp "!" (EVar "scratch"))) (EVar "None")))))
(DTypeSig false "siblingsStaySatisfiable" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalWindow") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))) (TyCon "Bool")))))
(DFunDef false "siblingsStaySatisfiable" ((PVar "mctx") (PVar "window") (PVar "subst")) (EBlock (DoLet false false (PVar "scratch") (EApp (EVar "Ref") (EVar "subst"))) (DoLet false false (PVar "bound") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "id") (PVar "m"))) (EIf (EApp (EVar "monoVectorClosed") (EListLit (EApp (EApp (EVar "cohApply") (EVar "scratch")) (EVar "m")))) (EApp (EVar "Some") (EVar "id")) (EVar "None")))) (EVar "subst"))) (DoExpr (EApp (EApp (EVar "allList") (ELam ((PVar "i")) (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EFieldAccess (EVar "window") "gwByIndex")) (arm (PCon "Some" (PVar "s")) () (EApp (EApp (EApp (EApp (EVar "siblingStaysSatisfiable") (EVar "mctx")) (EVar "scratch")) (EVar "bound")) (EVar "s"))) (arm (PCon "None") () (EVar "True"))))) (EApp (EVar "dedupI") (EApp (EApp (EVar "flatMap") (EApp (EVar "goalsFiledUnder") (EFieldAccess (EFieldAccess (EVar "window") "gwPredsByVar") "value"))) (EVar "bound")))))))
(DTypeSig false "siblingStaysSatisfiable" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono")))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "UObligation") (TyCon "Bool"))))))
(DFunDef false "siblingStaysSatisfiable" ((PVar "mctx") (PVar "scratch") (PVar "bound") (PVar "s")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "s")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "i")) (EApp (EApp (EVar "elem") (EVar "i")) (EVar "bound")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EVar "True") (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "map") (EApp (EVar "cohApply") (EVar "scratch"))) (EVar "args"))) (DoLet false true (PVar "reached") (ELam ((PVar "row")) (EBinOp "||" (EBinOp ">" (EApp (EVar "listLen") (EApp (EVar "ieRowTys") (EVar "row"))) (EApp (EVar "listLen") (EVar "after"))) (EBinOp "&&" (EApp (EApp (EVar "rowTakesGoal") (EVar "after")) (EVar "row")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EVar "uncurry") (EVar "rowsApart"))) (EApp (EApp (EVar "repeatedGoalPairs") (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "after")))))))) (DoExpr (EBinOp "||" (EApp (EVar "not") (EApp (EVar "monoVectorClosed") (EVar "after"))) (EApp (EApp (EVar "anyList") (EVar "reached")) (EApp (EApp (EApp (EVar "improvementPool") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "s") "pred") "iface")) (EVar "after"))))))))))
(DTypeSig false "rowsApart" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "rowsApart" ((PVar "a") (PVar "b")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "a")) (EApp (EVar "normalize") (EVar "b"))) (arm (PTuple (PCon "TFun" (PVar "a1") (PVar "row1") (PVar "b1")) (PCon "TFun" (PVar "a2") (PVar "row2") (PVar "b2"))) () (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "lacksLabel") (EVar "row1")) (EVar "row2")) (EApp (EApp (EVar "lacksLabel") (EVar "row2")) (EVar "row1"))) (EApp (EApp (EVar "rowsApart") (EVar "a1")) (EVar "a2"))) (EApp (EApp (EVar "rowsApart") (EVar "b1")) (EVar "b2")))) (arm (PTuple (PCon "TApp" (PVar "a1") (PVar "b1")) (PCon "TApp" (PVar "a2") (PVar "b2"))) () (EBinOp "||" (EApp (EApp (EVar "rowsApart") (EVar "a1")) (EVar "a2")) (EApp (EApp (EVar "rowsApart") (EVar "b1")) (EVar "b2")))) (arm (PTuple (PCon "TEff" (PVar "row1")) (PCon "TEff" (PVar "row2"))) () (EBinOp "||" (EApp (EApp (EVar "lacksLabel") (EVar "row1")) (EVar "row2")) (EApp (EApp (EVar "lacksLabel") (EVar "row2")) (EVar "row1")))) (arm (PTuple (PCon "TQual" (PVar "a1") PWild) (PVar "b1")) () (EApp (EApp (EVar "rowsApart") (EVar "a1")) (EVar "b1"))) (arm (PTuple (PVar "a1") (PCon "TQual" (PVar "b1") PWild)) () (EApp (EApp (EVar "rowsApart") (EVar "a1")) (EVar "b1"))) (arm PWild () (EVar "False"))))
(DTypeSig false "lacksLabel" (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Bool"))))
(DFunDef false "lacksLabel" ((PVar "row") (PVar "other")) (EMatch (EApp (EVar "rowFlat") (EVar "row")) (arm (PTuple (PVar "atoms") (PList)) () (EApp (EApp (EVar "anyList") (ELam ((PVar "atom")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "own")) (EBinOp "==" (EApp (EVar "labelKey") (EApp (EVar "atomLabelOf") (EVar "own"))) (EApp (EVar "labelKey") (EApp (EVar "atomLabelOf") (EVar "atom")))))) (EVar "atoms"))))) (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "other"))))) (arm PWild () (EVar "False"))))
(DTypeSig true "posedByLocalUses" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "posedByLocalUses" ((PVar "gctx") (PVar "ids")) (EBlock (DoLet false false (PVar "quantified") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "localAbs") "lasQuantified") "value")) (DoExpr (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "quantified")))) (EVar "ids")))))
(DTypeSig false "improveGoal" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "UObligation") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))))
(DFunDef false "improveGoal" ((PVar "dyn") (PVar "constantIds") (PVar "rigidIds") (PVar "o") (PVar "args")) (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "args")) (EApp (EVar "monoVectorClosed") (EVar "args"))) (ELit LUnit) (EIf (EApp (EApp (EVar "posedByLocalUses") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (ELit LUnit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "improvementPool") (EFieldAccess (EVar "dyn") "dcModule")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args"))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "rowHeadMatchesByBinding") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "args"))) (EVar "rows")) (arm (PList (PVar "row")) () (EMatch (EApp (EApp (EVar "repeatedGoalPairs") (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "args")) (arm (PList) () (ELit LUnit)) (arm (PVar "pairs") () (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "listLen") (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "rowHeadUnifies") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "args"))) (EVar "rows"))) (ELit (LInt 1))) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "givenRulesOut") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "rigidIds")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")) (EVar "row")))) (EApp (EApp (EApp (EVar "commitImprovement") (ERecordUpdate (EVar "dyn") ((fa "dcModule" (EApp (EApp (EVar "mctxAt") (EFieldAccess (EVar "o") "loc")) (EFieldAccess (EVar "dyn") "dcModule")))))) (EVar "constantIds")) (EVar "pairs")) (ELit LUnit))))) (arm PWild () (ELit LUnit))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "commitImprovement" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "Mono"))) (TyCon "Unit")))))
(DFunDef false "commitImprovement" ((PVar "dyn") (PVar "sigIds") (PVar "pairs")) (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EVar "flatMap") (ELam ((PVar "p")) (EBinOp "++" (EApp (EVar "monoVarCells") (EApp (EVar "fst") (EVar "p"))) (EApp (EVar "monoVarCells") (EApp (EVar "snd") (EVar "p")))))) (EVar "pairs"))) (DoLet false false (PVar "sigCells") (EApp (EApp (EVar "sigCellsOf") (EVar "sigIds")) (EVar "cells"))) (DoLet false false (PVar "scratch") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "rigidPairs") (EApp (EApp (EApp (EVar "rigidSigPairs") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EVar "sigIds")) (EVar "pairs"))) (DoLet false false (PVar "cellsById") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (ETuple (EApp (EVar "tyvarId") (EVar "c")) (EVar "c")))) (EVar "cells"))) (DoExpr (EIf (EApp (EApp (EVar "cohOverlapGo") (EVar "scratch")) (EVar "rigidPairs")) (EApp (EApp (EVar "each") (ELam ((PVar "binding")) (EMatch (EApp (EApp (EVar "lookupAssocI") (EApp (EVar "fst") (EVar "binding"))) (EVar "cellsById")) (arm (PCon "Some" (PVar "cell")) () (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EApp (EVar "TVar") (EVar "cell"))) (EApp (EApp (EVar "unrigidSig") (EVar "sigCells")) (EApp (EVar "snd") (EVar "binding"))))) (arm (PCon "None") () (ELit LUnit))))) (EApp (EVar "reverse") (EUnOp "!" (EVar "scratch")))) (ELit LUnit)))))
(DTypeSig true "improvementPool" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "ImplRow"))))))
(DFunDef false "improvementPool" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "env") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef") "value")) (DoExpr (EMatch (EApp (EVar "goalHeadCon") (EVar "args")) (arm (PCon "Some" (PVar "hk")) () (EBinOp "++" (EApp (EApp (EApp (EVar "ieIfaceHeadRows") (EVar "env")) (EApp (EVar "Some") (EVar "hk"))) (EVar "iface")) (EApp (EApp (EApp (EVar "ieIfaceHeadRows") (EVar "env")) (EVar "None")) (EVar "iface")))) (arm (PCon "None") () (EIf (EBinOp ">" (EApp (EVar "listLen") (EVar "args")) (ELit (LInt 1))) (EApp (EApp (EVar "filterList") (EApp (EVar "ieRowOfIface") (EVar "iface"))) (EApp (EVar "ieRowsAll") (EVar "env"))) (EListLit)))))))
(DTypeSig false "rowHeadUnifies" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyCon "Bool")))))
(DFunDef false "rowHeadUnifies" ((PVar "mctx") (PVar "args") (PVar "row")) (EApp (EApp (EVar "cohOverlap") (EApp (EApp (EVar "freshRowHeads") (EVar "mctx")) (EVar "row"))) (EVar "args")))
(DTypeSig false "repeatedGoalPairs" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "repeatedGoalPairs" ((PVar "tys") (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "positionBindings") (EVar "tys")) (EVar "args")) (EListLit)) (arm (PCon "Some" (PVar "binds")) () (EApp (EApp (EVar "repeatedBindings") (EVar "binds")) (EListLit))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "goalAnsweredBy" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))
(DFunDef false "goalAnsweredBy" ((PVar "gctx") (PVar "answered") (PVar "iface") (PVar "args")) (EApp (EApp (EVar "anyList") (ELam ((PVar "g")) (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "walkGoalSame") (EApp (EVar "fst") (EVar "g"))) (EApp (EVar "snd") (EVar "g"))) (EVar "iface")) (EVar "args")) (EApp (EApp (EVar "anyList") (ELam ((PVar "s")) (EApp (EApp (EApp (EApp (EVar "walkGoalSame") (EApp (EVar "fst") (EVar "s"))) (EApp (EVar "snd") (EVar "s"))) (EVar "iface")) (EVar "args")))) (EApp (EApp (EApp (EVar "superGoalClosure") (EVar "gctx")) (EApp (EVar "fst") (EVar "g"))) (EApp (EVar "snd") (EVar "g"))))))) (EVar "answered")))
(DTypeSig true "superGoalClosure" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "superGoalClosure" ((PVar "gctx") (PVar "iface") (PVar "args")) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EFieldAccess (EVar "n") "superIface") (EFieldAccess (EVar "n") "superPayload")))) (EApp (EApp (EApp (EVar "predicateSupers") (EVar "gctx")) (EVar "iface")) (EVar "args"))))
(DTypeSig true "reqToObligation" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Require") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "reqToObligation" ((PVar "mctx") (PVar "subst") (PRec "Require" ((rf "requireHead" (PVar "ifaceR")) (rf "requireArgs" (PVar "tysR")) (rf "requireOrigin" (PVar "o"))) false)) (ETuple (ERecordCreate "IfaceRef" ((fa "irName" (EVar "ifaceR")) (fa "irOrigin" (EVar "o")))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "reqTyToMono") (EVar "mctx")) (EVar "subst"))) (EVar "tysR"))))
(DTypeSig true "occurrenceDispatchMonos" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "occurrenceDispatchMonos" ((PVar "typarams") (PVar "mty") (PVar "occ") (PVar "omitted")) (EApp (EApp (EApp (EApp (EVar "dispatchMonosEach") (EVar "typarams")) (EApp (EVar "stripTyConstraints") (EVar "mty"))) (EVar "occ")) (EVar "omitted")))
(DTypeSig false "dispatchMonosEach" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "dispatchMonosEach" ((PList) PWild PWild PWild) (EListLit))
(DFunDef false "dispatchMonosEach" ((PCons (PVar "p") (PVar "rest")) (PVar "ty") (PVar "occ") (PVar "omitted")) (EMatch (EApp (EApp (EApp (EApp (EVar "dispatchMonoOr") (EVar "p")) (EVar "ty")) (EVar "occ")) (EVar "omitted")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "m")) () (EMatch (EVar "rest") (arm (PList) () (EListLit (EVar "m"))) (arm PWild () (EMatch (EApp (EApp (EApp (EApp (EVar "dispatchMonosEach") (EVar "rest")) (EVar "ty")) (EVar "occ")) (EVar "omitted")) (arm (PList) () (EListLit)) (arm (PVar "ms") () (EBinOp "::" (EVar "m") (EVar "ms")))))))))
(DTypeSig false "dispatchMonoOr" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "Option") (TyCon "Mono")))))))
(DFunDef false "dispatchMonoOr" ((PVar "p") (PVar "ty") (PVar "occ") (PVar "omitted")) (EMatch (EApp (EApp (EApp (EVar "dispatchMonoAt") (EVar "p")) (EVar "ty")) (EVar "occ")) (arm (PCon "None") () (EApp (EApp (EVar "lookupAssoc") (EVar "p")) (EVar "omitted"))) (arm (PVar "found") () (EVar "found"))))
(DTypeSig false "dispatchMonoAt" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Mono"))))))
(DFunDef false "dispatchMonoAt" ((PVar "p") (PCon "TyVar" (PVar "n")) (PVar "m")) (EIf (EBinOp "==" (EVar "n") (EVar "p")) (EApp (EVar "Some") (EApp (EVar "normalize") (EVar "m"))) (EVar "None")))
(DFunDef false "dispatchMonoAt" ((PVar "p") (PCon "TyFun" (PVar "a") (PVar "b")) (PVar "m")) (EMatch (EApp (EVar "peelQual") (EVar "m")) (arm (PCon "TFun" (PVar "ma") PWild (PVar "mb")) () (EMatch (EApp (EApp (EApp (EVar "dispatchMonoAt") (EVar "p")) (EApp (EVar "stripTyConstraints") (EVar "a"))) (EVar "ma")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "dispatchMonoAt") (EVar "p")) (EApp (EVar "stripTyConstraints") (EVar "b"))) (EVar "mb"))) (arm (PVar "found") () (EVar "found")))) (arm PWild () (EVar "None"))))
(DFunDef false "dispatchMonoAt" ((PVar "p") (PCon "TyApp" (PVar "a") (PVar "b")) (PVar "m")) (EMatch (EApp (EVar "peelQual") (EVar "m")) (arm (PCon "TApp" (PVar "ma") (PVar "mb")) () (EMatch (EApp (EApp (EApp (EVar "dispatchMonoAt") (EVar "p")) (EVar "a")) (EVar "ma")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "dispatchMonoAt") (EVar "p")) (EVar "b")) (EVar "mb"))) (arm (PVar "found") () (EVar "found")))) (arm PWild () (EVar "None"))))
(DFunDef false "dispatchMonoAt" ((PVar "p") (PCon "TyTuple" (PVar "ts")) (PVar "m")) (EApp (EApp (EApp (EVar "dispatchMonoAmong") (EVar "p")) (EVar "ts")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "tupleSpine") (EVar "m")))))
(DFunDef false "dispatchMonoAt" ((PVar "p") (PCon "TyNamed" PWild (PVar "t") PWild) (PVar "m")) (EApp (EApp (EApp (EVar "dispatchMonoAt") (EVar "p")) (EVar "t")) (EVar "m")))
(DFunDef false "dispatchMonoAt" ((PVar "p") (PCon "TyQual" (PVar "t") PWild PWild) (PVar "m")) (EApp (EApp (EApp (EVar "dispatchMonoAt") (EVar "p")) (EVar "t")) (EVar "m")))
(DFunDef false "dispatchMonoAt" (PWild (POr (PRec "TyCon" () false) (PCon "TyEffect" PWild PWild PWild) (PCon "TyConstrained" PWild PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild)) PWild) (EVar "None"))
(DTypeSig false "dispatchMonoAmong" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Mono"))))))
(DFunDef false "dispatchMonoAmong" ((PVar "p") (PCons (PVar "t") (PVar "ts")) (PCons (PVar "m") (PVar "ms"))) (EMatch (EApp (EApp (EApp (EVar "dispatchMonoAt") (EVar "p")) (EVar "t")) (EVar "m")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "dispatchMonoAmong") (EVar "p")) (EVar "ts")) (EVar "ms"))) (arm (PVar "found") () (EVar "found"))))
(DFunDef false "dispatchMonoAmong" (PWild PWild PWild) (EVar "None"))
(DTypeSig true "answeredOnlyByBindingHead" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))
(DFunDef false "answeredOnlyByBindingHead" ((PVar "mctx") (PVar "headIds") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "improvementPool") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "rowHeadUnifies") (EVar "mctx")) (EVar "args"))) (EVar "rows")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "row")) (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EVar "rowHeadSubstRigid") (EVar "mctx")) (EVar "headIds")) (EVar "args")) (EVar "row"))))) (EVar "rows")))))))
(DTypeSig true "residualSelectionStable" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))))
(DFunDef false "residualSelectionStable" ((PVar "mctx") (PVar "chosen") (PVar "context") (PVar "iface") (PVar "args")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "i")) (EApp (EApp (EVar "elem") (EVar "i")) (EVar "chosen")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EVar "True") (EIf (EVar "otherwise") (EBinOp "&&" (EApp (EApp (EApp (EApp (EVar "goalSelectionStable") (EVar "mctx")) (EVar "chosen")) (EVar "iface")) (EVar "args")) (EApp (EApp (EVar "allList") (ELam ((PVar "sg")) (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "goalAnsweredBy") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "context")) (EApp (EVar "fst") (EVar "sg"))) (EApp (EVar "snd") (EVar "sg"))) (EApp (EApp (EApp (EApp (EVar "goalSelectionStable") (EVar "mctx")) (EVar "chosen")) (EApp (EVar "fst") (EVar "sg"))) (EApp (EVar "snd") (EVar "sg")))))) (EApp (EApp (EApp (EVar "superGoalClosure") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "goalSelectionStable" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))
(DFunDef false "goalSelectionStable" ((PVar "mctx") (PVar "chosen") (PVar "iface") (PVar "args")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "i")) (EApp (EApp (EVar "elem") (EVar "i")) (EVar "chosen")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EVar "True") (EMatch (EApp (EApp (EApp (EApp (EVar "stableGoalReach") (EVar "mctx")) (EVar "chosen")) (EVar "iface")) (EVar "args")) (arm (PCon "ReachMany") () (EVar "False")) (arm (PCon "ReachOne" PWild) () (EVar "True")) (arm (PCon "ReachNone") () (EVar "True")))))
(DTypeSig true "goalDefersOpenWorld" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))
(DFunDef false "goalDefersOpenWorld" ((PVar "mctx") (PVar "scope") (PVar "iface") (PVar "args")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "monoVectorClosed") (EVar "args"))) (EApp (EApp (EVar "allList") (EVar "monoHeadIsDecl")) (EVar "args"))) (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EApp (EApp (EVar "allList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "deferrableVarIds") "value")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "goalGivenAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args")) (EVar "scope")) (EApp (EApp (EVar "goalSlotStillOpen") (EVar "mctx")) (EVar "args")))))
(DTypeSig true "goalSlotStillOpen" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "goalSlotStillOpen" ((PVar "_mctx") (PList)) (EVar "False"))
(DFunDef false "goalSlotStillOpen" ((PVar "mctx") (PVar "args")) (EApp (EVar "not") (EApp (EApp (EVar "goalIdsClaimed") (EVar "mctx")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args")))))
(DTypeSig true "goalIdsClaimed" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "goalIdsClaimed" ((PVar "_mctx") (PList)) (EVar "False"))
(DFunDef false "goalIdsClaimed" ((PVar "mctx") (PVar "ids")) (EApp (EApp (EVar "anyClaimRow") (EVar "ids")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsRef") "value")))
(DTypeSig false "anyClaimRow" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyCon "Bool"))))
(DFunDef false "anyClaimRow" (PWild (PList)) (EVar "False"))
(DFunDef false "anyClaimRow" ((PVar "ids") (PCons (PTuple PWild (PVar "slots")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EVar "anyList") (ELam ((PVar "v")) (EApp (EApp (EVar "anyList") (ELam ((PVar "m")) (EApp (EApp (EVar "any") (ELam ((PVar "i")) (EApp (EApp (EVar "elem") (EVar "i")) (EVar "ids")))) (EApp (EVar "monoTyvarIds") (EVar "m"))))) (EVar "v")))) (EApp (EVar "predicateSlotArgs") (EVar "slots"))) (EApp (EApp (EVar "anyClaimRow") (EVar "ids")) (EVar "rest"))))
(DTypeSig true "goalMonos" (TyFun (TyCon "Obligation") (TyApp (TyCon "List") (TyCon "Mono"))))
(DFunDef false "goalMonos" ((PVar "o")) (EMatch (EFieldAccess (EVar "o") "oPayload") (arm (PCon "GPSite" PWild (PVar "m") (PVar "site")) () (EBinOp "::" (EVar "m") (EApp (EVar "siteKindMonos") (EVar "site")))) (arm (PCon "GPArith" (PVar "m")) () (EListLit (EVar "m"))) (arm (PCon "GPDictApp" (PVar "app")) () (EBinOp "++" (EFieldAccess (EVar "app") "pdaMonos") (EApp (EApp (EVar "flatMap") (EVar "identity")) (EFieldAccess (EVar "app") "pdaArgVecs")))) (arm (PCon "GPMethodDict" PWild) () (EListLit)) (arm (PCon "GPRecDictApp" (PCon "RecDictApp" PWild PWild PWild (PVar "m") PWild PWild)) () (EListLit (EVar "m")))))
(DTypeSig false "siteKindMonos" (TyFun (TyCon "SiteKind") (TyApp (TyCon "List") (TyCon "Mono"))))
(DFunDef false "siteKindMonos" ((PCon "SKReturn" PWild (PVar "m"))) (EListLit (EVar "m")))
(DFunDef false "siteKindMonos" ((PCon "SKAdmittedReturn" PWild PWild (PVar "m"))) (EListLit (EVar "m")))
(DFunDef false "siteKindMonos" ((PCon "SKExactReturn" PWild (PVar "request"))) (EListLit (EFieldAccess (EVar "request") "mrrOccurrence")))
(DFunDef false "siteKindMonos" ((PCon "SKNumReturn" PWild (PVar "m"))) (EListLit (EVar "m")))
(DFunDef false "siteKindMonos" ((PCon "SKArg" PWild (PVar "m") (PVar "omitted"))) (EBinOp "::" (EVar "m") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "omitted"))))
(DFunDef false "siteKindMonos" ((PCon "SKOp")) (EListLit))
(DFunDef false "siteKindMonos" ((PCon "SKPredicateOp" PWild)) (EListLit))
(DTypeSig true "methodSlotBoundIds" (TyFun (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "methodSlotBoundIds" ((PVar "slots")) (EApp (EApp (EVar "map") (ELam ((PVar "slot")) (EFieldAccess (EFieldAccess (EVar "slot") "mpsPredicate") "psBoundIds"))) (EVar "slots")))
(DTypeSig true "methodSlotPositions" (TyFun (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "methodSlotPositions" ((PVar "slots")) (EApp (EApp (EVar "map") (ELam ((PVar "slot")) (EFieldAccess (EVar "slot") "mpsPositions"))) (EVar "slots")))
(DTypeSig true "methodSlotIdsAtPositions" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "methodSlotIdsAtPositions" ((PVar "ids") (PVar "slots")) (EApp (EApp (EVar "map") (ELam ((PVar "slot")) (EApp (EApp (EVar "map") (ELam ((PVar "pos")) (EApp (EApp (EVar "optionOr") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EApp (EVar "get") (EVar "pos")) (EVar "ids"))))) (EFieldAccess (EVar "slot") "mpsPositions")))) (EVar "slots")))
(DTypeSig true "methodSlotArgumentIds" (TyFun (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "methodSlotArgumentIds" ((PVar "slots")) (EApp (EApp (EVar "map") (EVar "methodSlotArgumentIdsOne")) (EVar "slots")))
(DTypeSig false "methodSlotArgumentIdsOne" (TyFun (TyCon "MethodPredicateSlot") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "methodSlotArgumentIdsOne" ((PVar "slot")) (EMatch (EFieldAccess (EFieldAccess (EVar "slot") "mpsPredicate") "psArgs") (arm (PCon "PSArgsUnknown") () (EListLit)) (arm (PCon "PSArgsKnown" (PVar "args")) () (EApp (EApp (EVar "flatMap") (EVar "monoTyvarIds")) (EVar "args")))))
(DTypeSig true "methodRowRegistrySlotIds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "methodRowRegistrySlotIds" ((PVar "mctx") (PVar "key")) (EMatch (EApp (EApp (EVar "methodPredicateSlotsFor") (EFieldAccess (EVar "mctx") "mcCells")) (EVar "key")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "slots")) () (EApp (EVar "methodSlotBoundIds") (EVar "slots")))))
(DTypeSig true "numAnchorObservationView" (TyFun (TyCon "NumAnchorTestObservation") (TyTuple (TyCon "String") (TyCon "Bool") (TyCon "Bool") (TyCon "String") (TyCon "String"))))
(DFunDef false "numAnchorObservationView" ((PVar "observation")) (ETuple (EFieldAccess (EVar "observation") "natoCase") (EFieldAccess (EVar "observation") "natoHasRow") (EBinOp "==" (EFieldAccess (EVar "observation") "natoIface") (ELit (LString "Num"))) (EFieldAccess (EVar "observation") "natoSchemeBody") (EFieldAccess (EVar "observation") "natoDeclaredType")))
(DTypeSig true "methodReturnProbeIface" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyCon "Decl")))))
(DFunDef false "methodReturnProbeIface" ((PVar "moduleId") (PVar "ifaceName") (PVar "methodTy")) (EApp (EApp (EApp (EApp (EVar "methodRowTestIface") (EVar "moduleId")) (EVar "ifaceName")) (EListLit (ELit (LString "a")))) (EListLit (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (ELit (LString "make"))) (EVar "methodTy")) (EVar "None")) (EVar "None")))))
(DTypeSig true "methodReturnProbeImpl" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Decl"))))
(DFunDef false "methodReturnProbeImpl" ((PVar "moduleId") (PVar "ifaceName")) (ERecordCreate "DImpl" ((fa "pub" (EVar "False")) (fa "iface" (EVar "ifaceName")) (fa "tys" (EListLit (EApp (EApp (EVar "tyConBuiltin") (ELit (LString "Int"))) (EVar "None")))) (fa "reqs" (EListLit)) (fa "methods" (EListLit (EApp (EApp (EApp (EVar "ImplMethod") (ELit (LString "make"))) (EListLit)) (EApp (EVar "ELit") (EVar "LUnit"))))) (fa "implOrigin" (EApp (EVar "OriginModule") (EVar "moduleId"))) (fa "implSource" (EApp (EVar "WrittenImpl") (EVar "None"))))))
(DTypeSig true "methodReturnProbeScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "ScopeId"))))
(DFunDef false "methodReturnProbeScope" ((PVar "mctx") (PVar "moduleId")) (EBlock (DoLet false false (PVar "scope") (EApp (EApp (EApp (EApp (EApp (EVar "Scopes.freshScope") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EVar "None")) (ELit (LInt 0))) (EVar "moduleId")) (EVar "ModuleOwner"))) (DoExpr (EApp (EApp (EVar "openScope") (EVar "mctx")) (EVar "scope"))) (DoExpr (EVar "scope"))))
(DTypeSig true "methodReturnProbeOccurrence" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "MethodSchemeRow") (TyCon "MethodTrackedInstantiation"))))
(DFunDef false "methodReturnProbeOccurrence" ((PVar "mctx") (PVar "row")) (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EVar "instantiateMethodTracked") (EVar "mctx")) (EFieldAccess (EVar "row") "msrScheme"))) (DoExpr (EApp (EApp (EApp (EVar "unify") (EVar "mctx")) (EApp (EVar "stripArrows") (EFieldAccess (EVar "inst") "mtiBody"))) (EApp (EVar "tconBuiltin") (ELit (LString "Int"))))) (DoExpr (EVar "inst"))))
(DTypeSig true "methodReturnProbeSpelling" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "MethodSchemeRow") (TyCon "Unit"))))
(DFunDef false "methodReturnProbeSpelling" ((PVar "mctx") (PVar "row")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodAliasEntriesRef")) (EApp (EVar "niFromPairs") (EListLit (ETuple (ELit (LString "make")) (ETuple (EFieldAccess (EVar "row") "msrIface") (EFieldAccess (EVar "row") "msrTyparams") (EFieldAccess (EVar "row") "msrType") (EListLit)))))))
(DTypeSig true "methodReturnProbeRouteKey" (TyFun (TyCon "Route") (TyCon "String")))
(DFunDef false "methodReturnProbeRouteKey" ((PCon "RKey" PWild (PVar "key") PWild PWild)) (EVar "key"))
(DFunDef false "methodReturnProbeRouteKey" (PWild) (ELit (LString "")))
(DTypeSig true "methodReturnSelectedIdentity" (TyFun (TyCon "MethodReturnResolution") (TyCon "Int")))
(DFunDef false "methodReturnSelectedIdentity" ((PVar "resolution")) (EMatch (EFieldAccess (EVar "resolution") "mrrOutcome") (arm (PCon "Solved" (PCon "InstanceEvidence" (PCon "RequestInstanceId" (PVar "identity")) PWild PWild PWild)) () (EVar "identity")) (arm PWild () (EUnOp "-" (ELit (LInt 1))))))
(DTypeSig false "methodReturnProbeSlotIfaces" (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "methodReturnProbeSlotIfaces" ((PVar "slots")) (EApp (EApp (EVar "map") (ELam ((PVar "slot")) (EFieldAccess (EFieldAccess (EVar "slot") "psIface") "irName"))) (EVar "slots")))
(DTypeSig true "methodReturnProbeGoalIfaces" (TyFun (TyApp (TyCon "List") (TyCon "Obligation")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "methodReturnProbeGoalIfaces" ((PList)) (EListLit))
(DFunDef false "methodReturnProbeGoalIfaces" ((PCons (PVar "goal") (PVar "rest"))) (EMatch (EFieldAccess (EVar "goal") "oPayload") (arm (PCon "GPMethodDict" (PVar "pending")) () (EBinOp "++" (EApp (EVar "methodReturnProbeSlotIfaces") (EFieldAccess (EVar "pending") "pmdSlots")) (EApp (EVar "methodReturnProbeGoalIfaces") (EVar "rest")))) (arm PWild () (EApp (EVar "methodReturnProbeGoalIfaces") (EVar "rest")))))
(DTypeSig true "methodReturnProbeOblIfaces" (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "methodReturnProbeOblIfaces" ((PList)) (EListLit))
(DFunDef false "methodReturnProbeOblIfaces" ((PCons (PVar "obl") (PVar "rest"))) (EBlock (DoLet false false (PVar "here") (EMatch (EFieldAccess (EVar "obl") "prov") (arm (PCon "PMethodLevel") () (EListLit (EFieldAccess (EFieldAccess (EFieldAccess (EVar "obl") "pred") "iface") "irName"))) (arm PWild () (EListLit)))) (DoExpr (EBinOp "++" (EVar "here") (EApp (EVar "methodReturnProbeOblIfaces") (EVar "rest"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "route") ((mem "instanceRoute" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "methodPredicateSlotsFor" false) (mem "MethodInstantiationSubst" true) (mem "siteFor" false) (mem "Provenance" true) (mem "OblProjection" true) (mem "GoalReach" true) (mem "GoalPayload" true) (mem "HeadUse" true) (mem "GivenProvenance" true) (mem "AdmittedAnswer" true) (mem "BuiltinClass" true) (mem "EvDest" true) (mem "GoalKind" true) (mem "GoalWindow" true) (mem "GraphMarks" true) (mem "MethodReturnMemoView" true) (mem "MethodReturnResolution" true) (mem "MethodReturnTraceEntry" true) (mem "MethodReturnTraceStage" true) (mem "MethodTemplateGivenResult" true) (mem "Obligation" true) (mem "PendingDictApp" true) (mem "PredicateSlot" true) (mem "PredicateSlotArgs" true) (mem "SiteCtx" true) (mem "SiteKind" true) (mem "SolvedGoalEntry" true) (mem "Undetermined" true) (mem "UObligation" true) (mem "DynCtx" false) (mem "dynFor" false) (mem "GivenEntry" false) (mem "GraphCtx" false) (mem "ImplEnv" false) (mem "ImplRow" true) (mem "LocalAbs" false) (mem "MethodPredicateSlot" false) (mem "WalkMemo" true) (mem "MethodPredicateTemplate" false) (mem "MethodReturnRequest" false) (mem "MethodRow" false) (mem "MethodSchemeRow" false) (mem "MethodTrackedInstantiation" false) (mem "ModuleCtx" false) (mem "NumAnchorTestObservation" false) (mem "PendingEntry" true) (mem "PendingMethodDict" false) (mem "RecDictApp" true) (mem "ReqWalk" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "allConcreteHeads" false) (mem "typeArgKey" false) (mem "authCellsIn" false) (mem "effectCells" false) (mem "anyListM" false) (mem "cohApply" false) (mem "cohCommonInstance" false) (mem "cohOverlap" false) (mem "cohOverlapGo" false) (mem "dedupI" false) (mem "headTyconNameMono" false) (mem "cohEqMono" false) (mem "tySubsumesV" false) (mem "headsUnifier" false) (mem "matchEqMono" false) (mem "matchOneSided" false) (mem "matchStep" false) (mem "matchTyMono" false) (mem "monoHeadIsDecl" false) (mem "mintMarks" false) (mem "monoMintedBefore" false) (mem "monoSameGiven" false) (mem "monoSizes" false) (mem "monoTyvarIds" false) (mem "monoUnboundIds" false) (mem "monoVarCells" false) (mem "monoVecSameGiven" false) (mem "monoVectorClosed" false) (mem "peelQual" false) (mem "rigidSigPairs" false) (mem "sigCellsOf" false) (mem "sigRigidBindings" false) (mem "stripArrows" false) (mem "stripTyConstraints" false) (mem "substMono" false) (mem "tconBuiltin" false) (mem "tyvarId" false) (mem "walkMonosRenamed" false) (mem "walkMonosSame" false) (mem "unrigidSig" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "currentScopeStore" false) (mem "distinctCells" false) (mem "mctxAt" false) (mem "moduleWindow" false) (mem "wMark" false))))
(DUse false (UseGroup ("types" "publish") ((mem "GraphFacts" true))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "authTop" false) (mem "authvarDomain" false) (mem "linkAuthvar" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "ifaceTabKey" false) (mem "tyTabKey" false) (mem "ieRowInst" false) (mem "ieRowOfIface" false) (mem "ieRowsAll" false) (mem "instRefMid" false) (mem "instRefSeq" false) (mem "anyArgMentions" false) (mem "dispatchTyparams" false) (mem "ieIfaceHeadRows" false) (mem "ieRowIfaceMatches" false) (mem "ieRowOfIface" false) (mem "ieRowsAll" false) (mem "ieRowTys" false) (mem "instRefSeq" false) (mem "methodArgs" false) (mem "methodRowIface" false) (mem "methodRowTestIface" false) (mem "methodSlotKey" false) (mem "originMethodName" false) (mem "sameIfaceDecl" false))))
(DUse false (UseGroup ("types" "tc_scope") ((mem "methodAdmittedHere" false) (mem "methodVisibleHere" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "openScope" false) (mem "atDepthOf" false) (mem "enterLevel" false) (mem "equateIndices" false) (mem "equateHead" false) (mem "exitLevel" false) (mem "freshVar" false) (mem "instantiateMethodTracked" false) (mem "monoUnboundVarLevels" false) (mem "predicateSlotArgs" false) (mem "resolveClosedJoins" false) (mem "resolveShapedJoins" false) (mem "settleFieldReads" false) (mem "settleReadyReads" false) (mem "unify" false) (mem "unifyIn" false))))
(DUse false (UseGroup ("types" "tc_decls_types") ((mem "reqTyToMono" false))))
(DUse false (UseGroup ("types" "tc_solve_givens") ((mem "annotatedTypesAt" false) (mem "answersAsItStands" false) (mem "contextVarsAt" false) (mem "givenEvidence" false) (mem "givenFor" false) (mem "givenRoute" false) (mem "givensOnChain" false) (mem "goalGivenAt" false) (mem "ifaceVectorsAt" false) (mem "noteAssumption" false) (mem "predicateSlotKnownArgs" false) (mem "predicateSupers" false) (mem "projectedGivenOf" false) (mem "slotStates" false))))
(DUse false (UseGroup ("types" "tc_solve_entail") ((mem "goalVectorClosed" false) (mem "hasOpenIndex" false) (mem "rowHoldsAt" false) (mem "selectedHeadDiffers" false) (mem "determinedGoalInstance" false) (mem "directSuperGoals" false) (mem "enteredGoalKey" false) (mem "freshRowHeads" false) (mem "goalCandidates" false) (mem "goalHeadCon" false) (mem "goalIsProjection" false) (mem "goalRows" false) (mem "ieSelectRowByIface" false) (mem "paramMonoOf" false) (mem "positionBindings" false) (mem "repeatedBindings" false) (mem "reqWalkMemo" false) (mem "reqWalkStart" false) (mem "rowFollowUps" false) (mem "firstMeeting" false) (mem "noGoalsMet" false) (mem "selectionDepth" false) (mem "routeOfD" false) (mem "rowCountsFor" false) (mem "rowHeadMatches" false) (mem "rowTakesGoal" false) (mem "rowTypesMatch" false) (mem "rowHeadMatchesByBinding" false) (mem "rowRouteKey" false) (mem "selectedCallSupers" false) (mem "selectedRowReqMatch" false) (mem "stableGoalReach" false) (mem "findMatchingImplReqsU" false))))
(DUse false (UseGroup ("types" "solver_contract") ((mem "SolverFailure" true) (mem "ClassPredicate" true) (mem "GoalOrigin" true) (mem "Instantiation" true) (mem "InstantiationArgument" true) (mem "SolverBlocker" true) (mem "SolverOutcome" true) (mem "Wanted" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "ImplSource" true) (mem "TyConOrigin" true) (mem "Ns" true) (mem "Lit" true) (mem "Expr" true) (mem "Decl" true) (mem "EvEntry" true) (mem "EvId" true) (mem "EvVal" true) (mem "IfaceMethod" true) (mem "ImplMethod" true) (mem "Loc" true) (mem "Require" true) (mem "Route" true) (mem "Ty" true) (mem "mkIdent" false) (mem "tyConBuiltin" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" true) (mem "atomKey" false) (mem "atomLabelOf" false) (mem "labelKey" false) (mem "pureRow" false) (mem "rowFlat" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "SolverEvidence" true) (mem "PrerequisiteEvidence" true) (mem "RequestInstanceId" true) (mem "ScopeId" true) (mem "SuperEvidence" true) (mem "goalIdForDestination" false))))
(DUse false (UseGroup ("types" "registry") ((mem "HeadKey" true) (mem "regKeyOfTab" false) (mem "regKeyRender" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true) (mem "Tyvar" true) (mem "lookupAssocI" false) (mem "normalize" false) (mem "ppGoal" false) (mem "tupleSpine" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("support" "name_index") ((mem "niFromPairs" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omSize" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "dedup" false) (mem "endsWith" false) (mem "eqStr" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "zipL" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "orElseOpt" false) (mem "reverseL" false) (mem "splitOnChar" false))))
(DUse false (UseGroup ("list") ((mem "filterMap" false) (mem "get" false) (mem "head" false) (mem "indexed" false) (mem "mapAccum" false) (mem "reverse" false) (mem "sort" false) (mem "zip" false))))
(DUse false (UseGroup ("types" "evidence_complete") ((mem "innerNone" false))))
(DUse false (UseAlias ("types" "scopes") "Scopes"))
(DUse false (UseAlias ("map") "IdMap"))
(DUse false (UseGroup ("types" "scopes") ((mem "ScopeOwner" true))))
(DTypeSig true "goalKindTag" (TyFun (TyCon "GoalKind") (TyCon "Int")))
(DFunDef false "goalKindTag" ((PCon "GKReturnSite")) (ELit (LInt 0)))
(DFunDef false "goalKindTag" ((PCon "GKArgStamp")) (ELit (LInt 1)))
(DFunDef false "goalKindTag" ((PCon "GKBinopSite")) (ELit (LInt 3)))
(DFunDef false "goalKindTag" ((PCon "GKUnopSite")) (ELit (LInt 4)))
(DFunDef false "goalKindTag" ((PCon "GKArithSite")) (ELit (LInt 5)))
(DFunDef false "goalKindTag" ((PCon "GKDictApp")) (ELit (LInt 6)))
(DFunDef false "goalKindTag" ((PCon "GKMethodDict")) (ELit (LInt 7)))
(DFunDef false "goalKindTag" ((PCon "GKRecDictApp")) (ELit (LInt 8)))
(DTypeSig true "pushGoal" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Obligation") (TyCon "Unit"))))
(DFunDef false "pushGoal" ((PVar "gctx") (PVar "o")) (EBlock (DoLet false false (PVar "g") (EFieldAccess (EVar "gctx") "graphRun")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "goals")) (EBinOp "::" (EVar "o") (EFieldAccess (EFieldAccess (EVar "g") "goals") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "goalsN")) (EBinOp "+" (EFieldAccess (EFieldAccess (EVar "g") "goalsN") "value") (ELit (LInt 1)))))))
(DTypeSig true "pushDictApp" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "PendingDictApp") (TyCon "Unit"))))
(DFunDef false "pushDictApp" ((PVar "gctx") (PVar "app")) (EApp (EApp (EVar "pushGoal") (EVar "gctx")) (ERecordCreate "Obligation" ((fa "oKind" (EVar "GKDictApp")) (fa "oDest" (EApp (EVar "EvRoutes") (EFieldAccess (EVar "app") "pdaRoutesRef"))) (fa "oEv" (EFieldAccess (EVar "app") "pdaEv")) (fa "oNode" (EFieldAccess (EVar "app") "pdaEv")) (fa "oEncl" (EFieldAccess (EVar "app") "pdaEncl")) (fa "oLoc" (EFieldAccess (EVar "app") "pdaLoc")) (fa "oScope" (EFieldAccess (EVar "app") "pdaScope")) (fa "oPayload" (EApp (EVar "GPDictApp") (EVar "app"))) (fa "oInner" (EApp (EVar "Ref") (EVar "innerNone")))))))
(DTypeSig true "goalsSince" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Obligation")))))
(DFunDef false "goalsSince" ((PVar "gctx") (PVar "mark")) (EApp (EApp (EApp (EVar "moduleWindow") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "goalsN") "value")) (EVar "mark")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "goals") "value")))
(DTypeSig true "goalsOfKindIn" (TyFun (TyCon "GoalKind") (TyFun (TyApp (TyCon "List") (TyCon "Obligation")) (TyApp (TyCon "List") (TyCon "Obligation")))))
(DFunDef false "goalsOfKindIn" ((PVar "k") (PVar "gs")) (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EBinOp "==" (EApp (EVar "goalKindTag") (EFieldAccess (EVar "o") "oKind")) (EApp (EVar "goalKindTag") (EVar "k"))))) (EVar "gs")))
(DTypeSig true "siteEntry" (TyFun (TyCon "Obligation") (TyApp (TyCon "List") (TyCon "PendingEntry"))))
(DFunDef false "siteEntry" ((PVar "o")) (EMatch (EFieldAccess (EVar "o") "oPayload") (arm (PCon "GPSite" (PVar "name") (PVar "m") (PVar "site")) () (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PendingEntry") (EVar "name")) (EApp (EVar "evCell") (EFieldAccess (EVar "o") "oDest"))) (EVar "m")) (EFieldAccess (EVar "o") "oEncl")) (EVar "site")) (EFieldAccess (EVar "o") "oLoc")) (EFieldAccess (EVar "o") "oScope")) (EFieldAccess (EVar "o") "oEv")))) (arm PWild () (EListLit))))
(DTypeSig false "evCell" (TyFun (TyCon "EvDest") (TyApp (TyCon "Ref") (TyCon "Route"))))
(DFunDef false "evCell" ((PCon "EvRoute" (PVar "r"))) (EVar "r"))
(DFunDef false "evCell" ((PCon "EvRoutes" PWild)) (EApp (EVar "Ref") (EVar "RNone")))
(DTypeSig true "arithEntry" (TyFun (TyCon "Obligation") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Ref") (TyCon "Route")) (TyCon "Mono")))))
(DFunDef false "arithEntry" ((PVar "o")) (EMatch (EFieldAccess (EVar "o") "oPayload") (arm (PCon "GPArith" (PVar "m")) () (EListLit (ETuple (EApp (EVar "evCell") (EFieldAccess (EVar "o") "oDest")) (EVar "m")))) (arm PWild () (EListLit))))
(DTypeSig true "dictAppsSince" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "PendingDictApp")))))
(DFunDef false "dictAppsSince" ((PVar "gctx") (PVar "mark")) (EApp (EVar "dictAppsIn") (EApp (EApp (EVar "goalsSince") (EVar "gctx")) (EVar "mark"))))
(DTypeSig false "dictAppsIn" (TyFun (TyApp (TyCon "List") (TyCon "Obligation")) (TyApp (TyCon "List") (TyCon "PendingDictApp"))))
(DFunDef false "dictAppsIn" ((PVar "gs")) (EApp (EApp (EDictApp "flatMap") (EVar "dictAppEntry")) (EVar "gs")))
(DTypeSig true "dictAppEntry" (TyFun (TyCon "Obligation") (TyApp (TyCon "List") (TyCon "PendingDictApp"))))
(DFunDef false "dictAppEntry" ((PVar "o")) (EMatch (EFieldAccess (EVar "o") "oPayload") (arm (PCon "GPDictApp" (PVar "a")) () (EListLit (EVar "a"))) (arm PWild () (EListLit))))
(DTypeSig true "methodDictEntry" (TyFun (TyCon "Obligation") (TyApp (TyCon "List") (TyCon "PendingMethodDict"))))
(DFunDef false "methodDictEntry" ((PVar "o")) (EMatch (EFieldAccess (EVar "o") "oPayload") (arm (PCon "GPMethodDict" (PVar "d")) () (EListLit (EVar "d"))) (arm PWild () (EListLit))))
(DTypeSig true "recDictAppEntry" (TyFun (TyCon "Obligation") (TyApp (TyCon "List") (TyCon "RecDictApp"))))
(DFunDef false "recDictAppEntry" ((PVar "o")) (EMatch (EFieldAccess (EVar "o") "oPayload") (arm (PCon "GPRecDictApp" (PVar "r")) () (EListLit (EVar "r"))) (arm PWild () (EListLit))))
(DTypeSig true "goalsMark" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Unit") (TyCon "Int"))))
(DFunDef false "goalsMark" ((PVar "gctx") PWild) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "goalsN") "value"))
(DTypeSig false "methodReturnOrigin" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "GoalOrigin"))))
(DFunDef false "methodReturnOrigin" ((PVar "mctx") (PVar "loc")) (EBlock (DoLet false false (PVar "moduleId") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (DoLet false false (PVar "binding") (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value") (ELit (LString ""))) (EVar "None") (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsValue")) (EApp (EVar "OriginModule") (EVar "moduleId"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value")))) (DoExpr (ERecordCreate "GoalOrigin" ((fa "location" (EVar "loc")) (fa "moduleId" (EVar "moduleId")) (fa "binding" (EVar "binding")))))))
(DTypeSig false "methodReturnInstantiation" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "MethodReturnRequest") (TyApp (TyCon "Option") (TyCon "Instantiation")))))
(DFunDef false "methodReturnInstantiation" ((PVar "mctx") (PVar "request")) (EMatch (ETuple (EApp (EApp (EVar "methodReturnPredicate") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "request")) (EFieldAccess (EVar "request") "mrrGoalEv")) (arm (PTuple (PCon "Some" (PVar "predicate")) (PCon "Some" (PVar "destination"))) () (EApp (EVar "Some") (ERecordCreate "Instantiation" ((fa "body" (EFieldAccess (EVar "request") "mrrQualifiedBody")) (fa "force" (EVar "pureRow")) (fa "arguments" (EListLit (ERecordCreate "InstantiationArgument" ((fa "formal" (EApp (EApp (EVar "Scopes.binderAt") (EFieldAccess (EVar "request") "mrrScope")) (ELit (LInt 0)))) (fa "wanted" (ERecordCreate "Wanted" ((fa "id" (EApp (EVar "goalIdForDestination") (EVar "destination"))) (fa "predicate" (EVar "predicate")) (fa "origin" (EApp (EApp (EVar "methodReturnOrigin") (EVar "mctx")) (EFieldAccess (EVar "request") "mrrLoc"))) (fa "scope" (EFieldAccess (EVar "request") "mrrScope")) (fa "destination" (EVar "destination"))))))))))))) (arm PWild () (EVar "None"))))
(DTypeSig false "methodReturnPredicate" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "MethodReturnRequest") (TyApp (TyCon "Option") (TyCon "ClassPredicate")))))
(DFunDef false "methodReturnPredicate" ((PVar "gctx") (PVar "request")) (EApp (EApp (EApp (EApp (EApp (EVar "methodReturnPredicateFromTemplate") (EVar "gctx")) (EFieldAccess (EVar "request") "mrrPredicateTemplate")) (EFieldAccess (EVar "request") "mrrTyparams")) (EFieldAccess (EVar "request") "mrrOmitted")) (EFieldAccess (EVar "request") "mrrScope")))
(DTypeSig false "methodReturnPredicateFromTemplate" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "MethodPredicateTemplate") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "ScopeId") (TyApp (TyCon "Option") (TyCon "ClassPredicate"))))))))
(DFunDef false "methodReturnPredicateFromTemplate" ((PVar "gctx") (PVar "template") (PVar "typarams") (PVar "omitted") (PVar "scope")) (EMatch (EApp (EVar "methodPredicateTemplateArgs") (EFieldAccess (EVar "template") "mptArguments")) (arm (PCon "Some" (PVar "arguments")) () (EApp (EVar "Some") (ERecordCreate "ClassPredicate" ((fa "predicateInterface" (EFieldAccess (EVar "template") "mptInterface")) (fa "predicateArguments" (EVar "arguments")))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "uniqueMethodTemplateGiven") (EVar "template")) (EApp (EApp (EVar "givensOnChain") (EVar "gctx")) (EVar "scope"))) (arm (PCon "Some" (PVar "given")) () (EApp (EVar "Some") (ERecordCreate "ClassPredicate" ((fa "predicateInterface" (EFieldAccess (EVar "template") "mptInterface")) (fa "predicateArguments" (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EFieldAccess (EVar "given") "geSlot") "psArgs"))))))) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (ELam ((PVar "arguments")) (ERecordCreate "ClassPredicate" ((fa "predicateInterface" (EFieldAccess (EVar "template") "mptInterface")) (fa "predicateArguments" (EVar "arguments")))))) (EApp (EVar "methodPredicateTemplateArgs") (EApp (EApp (EApp (EVar "fillOmittedTemplateArgs") (EVar "typarams")) (EFieldAccess (EVar "template") "mptArguments")) (EVar "omitted")))))))))
(DTypeSig false "fillOmittedTemplateArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Mono")))))))
(DFunDef false "fillOmittedTemplateArgs" ((PCons (PVar "param") (PVar "params")) (PCons (PVar "argument") (PVar "arguments")) (PVar "omitted")) (EBinOp "::" (EApp (EApp (EVar "orElseOpt") (EVar "argument")) (EApp (EApp (EVar "lookupAssoc") (EVar "param")) (EVar "omitted"))) (EApp (EApp (EApp (EVar "fillOmittedTemplateArgs") (EVar "params")) (EVar "arguments")) (EVar "omitted"))))
(DFunDef false "fillOmittedTemplateArgs" (PWild (PVar "arguments") PWild) (EVar "arguments"))
(DTypeSig true "methodReturnArgs" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "MethodReturnRequest") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "methodReturnArgs" ((PVar "gctx") (PVar "request")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "predicate")) (EFieldAccess (EVar "predicate") "predicateArguments"))) (EApp (EApp (EVar "methodReturnPredicate") (EVar "gctx")) (EVar "request"))))
(DTypeSig true "methodReturnWanted" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "MethodReturnRequest") (TyApp (TyCon "Option") (TyCon "Wanted")))))
(DFunDef false "methodReturnWanted" ((PVar "mctx") (PVar "request")) (EMatch (EApp (EApp (EVar "methodReturnInstantiation") (EVar "mctx")) (EVar "request")) (arm (PCon "Some" (PRec "Instantiation" ((rf "arguments" (PList (PVar "argument")))) true)) () (EApp (EVar "Some") (EFieldAccess (EVar "argument") "wanted"))) (arm PWild () (EVar "None"))))
(DTypeSig true "ifaceRefBare" (TyFun (TyCon "String") (TyCon "IfaceRef")))
(DFunDef false "ifaceRefBare" ((PVar "n")) (ERecordCreate "IfaceRef" ((fa "irName" (EVar "n")) (fa "irOrigin" (EVar "OriginUnresolved")))))
(DTypeSig true "ifaceRefNone" (TyCon "IfaceRef"))
(DFunDef false "ifaceRefNone" () (ERecordCreate "IfaceRef" ((fa "irName" (ELit (LString ""))) (fa "irOrigin" (EVar "OriginUnresolved")))))
(DTypeSig true "uOblArgs" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "uOblArgs" ((PVar "gctx") (PVar "o")) (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpProjected") () (EFieldAccess (EFieldAccess (EVar "o") "pred") "args")) (arm (PCon "OpMethodOcc" (PVar "typarams") (PVar "mty") (PVar "occ") (PVar "omitted")) () (EApp (EApp (EApp (EApp (EVar "occurrenceDispatchMonos") (EVar "typarams")) (EVar "mty")) (EVar "occ")) (EVar "omitted"))) (arm (PCon "OpExactReturn" (PVar "request")) () (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "methodReturnArgs") (EVar "gctx")) (EVar "request")))) (arm (PCon "OpNumLit" PWild) () (EFieldAccess (EFieldAccess (EVar "o") "pred") "args"))))
(DTypeSig false "sameTraceEvId" (TyFun (TyCon "EvId") (TyFun (TyCon "EvId") (TyCon "Bool"))))
(DFunDef false "sameTraceEvId" ((PCon "EvId" (PVar "moduleA") (PVar "ordinalA")) (PCon "EvId" (PVar "moduleB") (PVar "ordinalB"))) (EBinOp "&&" (EBinOp "==" (EVar "moduleA") (EVar "moduleB")) (EBinOp "==" (EVar "ordinalA") (EVar "ordinalB"))))
(DTypeSig true "noteMethodReturnTrace" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "MethodReturnTraceStage") (TyFun (TyCon "MethodReturnRequest") (TyFun (TyApp (TyCon "Option") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyCon "Unit")))))))
(DFunDef false "noteMethodReturnTrace" ((PVar "mctx") (PVar "stage") (PVar "request") (PVar "route") (PVar "prerequisites")) (EMatch (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "trace") (arm (PCon "Some" (PVar "sink")) () (EIf (EFieldAccess (EVar "sink") "tsMethodReturnEnabled") (EBlock (DoLet false false (PTuple (PVar "qualifiedBody") (PVar "wanted")) (EMatch (EApp (EApp (EVar "methodReturnInstantiation") (EVar "mctx")) (EVar "request")) (arm (PCon "Some" (PRec "Instantiation" ((rf "body" (PVar "body")) (rf "arguments" (PList (PRec "InstantiationArgument" ((rf "wanted" (PVar "carried"))) true)))) true)) () (ETuple (EApp (EVar "Some") (EVar "body")) (EApp (EVar "Some") (EVar "carried")))) (arm PWild () (ETuple (EVar "None") (EVar "None"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sink") "tsMethodReturnEntries")) (EBinOp "::" (ERecordCreate "MethodReturnTraceEntry" ((fa "mrtStage" (EVar "stage")) (fa "mrtInterface" (EFieldAccess (EVar "request") "mrrIface")) (fa "mrtMethod" (EFieldAccess (EVar "request") "mrrName")) (fa "mrtArguments" (EApp (EApp (EVar "methodReturnArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "request"))) (fa "mrtScope" (EFieldAccess (EVar "request") "mrrScope")) (fa "mrtOrigin" (EFieldAccess (EVar "request") "mrrLoc")) (fa "mrtGoal" (EFieldAccess (EVar "request") "mrrGoalEv")) (fa "mrtPublished" (EVar "None")) (fa "mrtQualifiedBody" (EVar "qualifiedBody")) (fa "mrtWanted" (EVar "wanted")) (fa "mrtOutcome" (EApp (EApp (EMethodRef "map") (ELam ((PVar "resolution")) (EFieldAccess (EVar "resolution") "mrrOutcome"))) (EFieldAccess (EFieldAccess (EVar "request") "mrrResolution") "value"))) (fa "mrtRoute" (EVar "route")) (fa "mrtPrerequisites" (EVar "prerequisites")))) (EFieldAccess (EFieldAccess (EVar "sink") "tsMethodReturnEntries") "value"))))) (ELit LUnit))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig true "goalKindName" (TyFun (TyCon "GoalKind") (TyCon "String")))
(DFunDef false "goalKindName" ((PCon "GKReturnSite")) (ELit (LString "GKReturnSite")))
(DFunDef false "goalKindName" ((PCon "GKArgStamp")) (ELit (LString "GKArgStamp")))
(DFunDef false "goalKindName" ((PCon "GKBinopSite")) (ELit (LString "GKBinopSite")))
(DFunDef false "goalKindName" ((PCon "GKUnopSite")) (ELit (LString "GKUnopSite")))
(DFunDef false "goalKindName" ((PCon "GKArithSite")) (ELit (LString "GKArithSite")))
(DFunDef false "goalKindName" ((PCon "GKDictApp")) (ELit (LString "GKDictApp")))
(DFunDef false "goalKindName" ((PCon "GKMethodDict")) (ELit (LString "GKMethodDict")))
(DFunDef false "goalKindName" ((PCon "GKRecDictApp")) (ELit (LString "GKRecDictApp")))
(DTypeSig true "currentModuleMarks" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Unit") (TyCon "GraphMarks"))))
(DFunDef false "currentModuleMarks" ((PVar "gctx") PWild) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "moduleRanges") "value") (arm (PCons (PTuple PWild (PVar "m")) PWild) () (EVar "m")) (arm (PList) () (ERecordCreate "GraphMarks" ((fa "mGoals" (ELit (LInt 0))) (fa "mNumlit" (ELit (LInt 0))))))))
(DTypeSig true "walkGoalJudged" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))
(DFunDef false "walkGoalJudged" ((PVar "gctx") (PVar "walk") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "memo") (EApp (EVar "reqWalkMemo") (EVar "walk"))) (DoExpr (EApp (EApp (EVar "anyListM") (EApp (EApp (EApp (EApp (EVar "walkGoalRenamed") (EVar "gctx")) (EVar "memo")) (EVar "iface")) (EVar "args"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EApp (EVar "enteredGoalKey") (EVar "walk"))) (EFieldAccess (EFieldAccess (EVar "memo") "wmJudged") "value")))))))
(DTypeSig true "noteWalkGoalJudged" (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))
(DFunDef false "noteWalkGoalJudged" ((PVar "walk") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "memo") (EApp (EVar "reqWalkMemo") (EVar "walk"))) (DoLet false false (PVar "key") (EApp (EVar "enteredGoalKey") (EVar "walk"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "memo") "wmJudged")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (ETuple (EVar "iface") (EVar "args")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "memo") "wmJudged") "value"))))) (EFieldAccess (EFieldAccess (EVar "memo") "wmJudged") "value"))))))
(DTypeSig true "solvedOnWalk" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))))
(DFunDef false "solvedOnWalk" ((PVar "mctx") (PVar "walk") (PVar "iface") (PVar "args") (PVar "solve")) (EBlock (DoLet false false (PVar "memo") (EApp (EVar "reqWalkMemo") (EVar "walk"))) (DoLet false false (PVar "key") (EApp (EVar "enteredGoalKey") (EVar "walk"))) (DoLet false false (PVar "entries") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "memo") "wmSolved") "value")))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EApp (EApp (EApp (EVar "walkGoalSame") (EFieldAccess (EVar "e") "sgeIface")) (EFieldAccess (EVar "e") "sgeGoals")) (EVar "iface")) (EVar "args")))) (EVar "entries")) (arm (PCons (PVar "entry") PWild) () (EFieldAccess (EVar "entry") "sgeResiduals")) (arm (PList) () (EBlock (DoLet false false (PTuple (PVar "reusable") (PVar "found")) (EApp (EApp (EApp (EVar "solvedReusably") (EVar "mctx")) (ELam ((PVar "goals")) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "goals")))) (EVar "solve"))) (DoLet false false (PVar "residuals") (EApp (EVar "dedupWalkGoals") (EVar "found"))) (DoExpr (EIf (EVar "reusable") (EBlock (DoLet false false (PVar "entry") (ERecordCreate "SolvedGoalEntry" ((fa "sgeIface" (EVar "iface")) (fa "sgeGoals" (EVar "args")) (fa "sgeResiduals" (EVar "residuals"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "memo") "wmSolved")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (EVar "entry") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "memo") "wmSolved") "value"))))) (EFieldAccess (EFieldAccess (EVar "memo") "wmSolved") "value"))))) (ELit LUnit))) (DoExpr (EVar "residuals"))))))))
(DTypeSig true "solvedReusably" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyVar "a") (TyApp (TyCon "List") (TyCon "Mono"))) (TyFun (TyFun (TyCon "Unit") (TyVar "a")) (TyTuple (TyCon "Bool") (TyVar "a"))))))
(DFunDef false "solvedReusably" ((PVar "mctx") (PVar "monosOf") (PVar "act")) (EBlock (DoLet false false (PVar "marks") (EApp (EVar "mintMarks") (EFieldAccess (EVar "mctx") "mcGraph"))) (DoLet false false (PVar "result") (EApp (EVar "act") (ELit LUnit))) (DoExpr (ETuple (EApp (EApp (EVar "allList") (EApp (EVar "monoMintedBefore") (EVar "marks"))) (EApp (EVar "monosOf") (EVar "result"))) (EVar "result")))))
(DTypeSig false "dedupWalkGoals" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "dedupWalkGoals" ((PVar "goals")) (EApp (EApp (EApp (EVar "dedupWalkGoalsGo") (EVar "goals")) (EVar "omEmpty")) (EListLit)))
(DTypeSig false "dedupWalkGoalsGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "dedupWalkGoalsGo" ((PList) PWild (PVar "acc")) (EApp (EVar "reverse") (EVar "acc")))
(DFunDef false "dedupWalkGoalsGo" ((PCons (PTuple (PVar "iface") (PVar "args")) (PVar "rest")) (PVar "seen") (PVar "acc")) (EBlock (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "iface") "irName"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "monoSizes") (EVar "args"))))) (ELit (LString "")))) (DoLet false false (PVar "bucket") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "seen")))) (DoExpr (EIf (EApp (EApp (EVar "anyListM") (ELam ((PVar "g")) (EApp (EApp (EApp (EApp (EVar "walkGoalSame") (EApp (EVar "fst") (EVar "g"))) (EApp (EVar "snd") (EVar "g"))) (EVar "iface")) (EVar "args")))) (EVar "bucket")) (EApp (EApp (EApp (EVar "dedupWalkGoalsGo") (EVar "rest")) (EVar "seen")) (EVar "acc")) (EApp (EApp (EApp (EVar "dedupWalkGoalsGo") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (ETuple (EVar "iface") (EVar "args")) (EVar "bucket"))) (EVar "seen"))) (EBinOp "::" (ETuple (EVar "iface") (EVar "args")) (EVar "acc")))))))
(DTypeSig true "walkGoalFollowed" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))
(DFunDef false "walkGoalFollowed" ((PVar "gctx") (PVar "walk") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "memo") (EApp (EVar "reqWalkMemo") (EVar "walk"))) (DoExpr (EApp (EApp (EVar "anyListM") (EApp (EApp (EApp (EApp (EVar "walkGoalRenamed") (EVar "gctx")) (EVar "memo")) (EVar "iface")) (EVar "args"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EApp (EVar "enteredGoalKey") (EVar "walk"))) (EFieldAccess (EFieldAccess (EVar "memo") "wmFollowed") "value")))))))
(DTypeSig true "noteWalkGoalFollowed" (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))
(DFunDef false "noteWalkGoalFollowed" ((PVar "walk") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "memo") (EApp (EVar "reqWalkMemo") (EVar "walk"))) (DoLet false false (PVar "key") (EApp (EVar "enteredGoalKey") (EVar "walk"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "memo") "wmFollowed")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (ETuple (EVar "iface") (EVar "args")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "memo") "wmFollowed") "value"))))) (EFieldAccess (EFieldAccess (EVar "memo") "wmFollowed") "value"))))))
(DTypeSig false "walkGoalSame" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))
(DFunDef false "walkGoalSame" ((PVar "iface") (PVar "args") (PVar "otherIface") (PVar "otherArgs")) (EBinOp "&&" (EApp (EApp (EVar "sameIfaceDecl") (EVar "iface")) (EVar "otherIface")) (EApp (EApp (EVar "walkMonosSame") (EVar "args")) (EVar "otherArgs"))))
(DTypeSig false "walkGoalRenamed" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "WalkMemo") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "Bool")))))))
(DFunDef false "walkGoalRenamed" ((PVar "gctx") (PVar "memo") (PVar "iface") (PVar "args") (PTuple (PVar "otherIface") (PVar "otherArgs"))) (EBinOp "&&" (EApp (EApp (EVar "sameIfaceDecl") (EVar "iface")) (EVar "otherIface")) (EApp (EApp (EApp (EApp (EVar "walkMonosRenamed") (EVar "gctx")) (EFieldAccess (EVar "memo") "wmMarks")) (EVar "args")) (EVar "otherArgs"))))
(DTypeSig true "isLocalAbsName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isLocalAbsName" ((PVar "n")) (EApp (EApp (EVar "endsWith") (ELit (LString "$lb"))) (EVar "n")))
(DTypeSig true "localSourceName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "localSourceName" ((PVar "name")) (EIf (EApp (EVar "isLocalAbsName") (EVar "name")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "$"))) (EVar "name")) (arm (PCons (PVar "first") PWild) () (EVar "first")) (arm (PList) () (EVar "name"))) (EIf (EVar "otherwise") (EVar "name") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "pushLocalDictApp" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyFun (TyCon "LocalAbs") (TyFun (TyCon "MethodInstantiationSubst") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Mono") (TyCon "Unit"))))))))))
(DFunDef false "pushLocalDictApp" ((PVar "mctx") (PVar "name") (PVar "ev") (PVar "la") (PVar "subst") (PVar "useScope") (PVar "at") (PVar "occurrence")) (EBlock (DoLet false false (PVar "monos") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "localSlotLead") (EVar "mctx")) (EVar "subst"))) (EFieldAccess (EVar "la") "laSlots"))) (DoExpr (EApp (EApp (EVar "pushDictApp") (EFieldAccess (EVar "mctx") "mcGraph")) (ERecordCreate "PendingDictApp" ((fa "pdaRoutesRef" (EApp (EVar "Ref") (EListLit))) (fa "pdaEv" (EVar "ev")) (fa "pdaMonos" (EVar "monos")) (fa "pdaIfaces" (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "psIface"))) (EFieldAccess (EVar "la") "laSlots"))) (fa "pdaArgVecs" (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "localSlotArgs") (EVar "mctx")) (EVar "subst"))) (EFieldAccess (EVar "la") "laSlots"))) (fa "pdaEncl" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value")) (fa "pdaLoc" (EFieldAccess (EVar "mctx") "mcLoc")) (fa "pdaAt" (EVar "at")) (fa "pdaScope" (EVar "useScope")) (fa "pdaCallee" (EApp (EVar "localSourceName") (EVar "name"))) (fa "pdaOccurrence" (EVar "occurrence"))))))))
(DTypeSig false "localSlotArgs" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "MethodInstantiationSubst") (TyFun (TyCon "PredicateSlot") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "localSlotArgs" ((PVar "mctx") (PVar "subst") (PVar "slot")) (EMatch (EFieldAccess (EVar "slot") "psArgs") (arm (PCon "PSArgsKnown" (PVar "args")) () (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "atInstantiation") (EVar "mctx")) (EVar "subst"))) (EVar "args"))) (arm (PCon "PSArgsUnknown") () (EListLit (EApp (EApp (EApp (EVar "localSlotLead") (EVar "mctx")) (EVar "subst")) (EVar "slot"))))))
(DTypeSig false "atInstantiation" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "MethodInstantiationSubst") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "atInstantiation" ((PVar "mctx") (PVar "subst") (PVar "t")) (EApp (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EVar "subst") "misTypeSubst")) (EFieldAccess (EVar "subst") "misEffectSubst")) (EFieldAccess (EVar "subst") "misAuthSubst")) (EVar "t")))
(DTypeSig false "localSlotLead" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "MethodInstantiationSubst") (TyFun (TyCon "PredicateSlot") (TyCon "Mono")))))
(DFunDef false "localSlotLead" ((PVar "mctx") (PVar "subst") (PVar "slot")) (EMatch (EFieldAccess (EVar "slot") "psArgs") (arm (PCon "PSArgsKnown" (PCons (PVar "a") PWild)) () (EApp (EApp (EApp (EVar "atInstantiation") (EVar "mctx")) (EVar "subst")) (EVar "a"))) (arm PWild () (EMatch (EFieldAccess (EVar "slot") "psBoundIds") (arm (PCons (PVar "id") PWild) () (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit)))) (EApp (EApp (EVar "lookupAssocI") (EVar "id")) (EFieldAccess (EVar "subst") "misTypeSubst")))) (arm (PList) () (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit)))))))
(DTypeSig true "builtinClassPresent" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "BuiltinClass") (TyCon "Bool"))))
(DFunDef false "builtinClassPresent" ((PVar "gctx") (PCon "BNum")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "builtinClassesRef") "value") "bcNumPresent"))
(DFunDef false "builtinClassPresent" ((PVar "gctx") (PCon "BEq")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "builtinClassesRef") "value") "bcEqPresent"))
(DFunDef false "builtinClassPresent" ((PVar "gctx") (PCon "BOrd")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "builtinClassesRef") "value") "bcOrdPresent"))
(DFunDef false "builtinClassPresent" ((PVar "gctx") (PCon "BSemigroup")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "builtinClassesRef") "value") "bcSemigroupPresent"))
(DTypeSig true "admittedSelection" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplEnv") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyCon "AdmittedAnswer"))))))
(DFunDef false "admittedSelection" ((PVar "sx") (PVar "env") (PVar "name") (PVar "mono")) (EBlock (DoLet false false (PVar "visible") (EApp (EApp (EVar "methodVisibleHere") (EFieldAccess (EVar "sx") "sxModule")) (EVar "name"))) (DoLet false false (PVar "answers") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EVar "admittedDeclAnswer") (EVar "sx")) (EVar "env")) (EVar "visible")) (EVar "mono"))) (EApp (EApp (EVar "methodAdmittedHere") (EFieldAccess (EVar "sx") "sxModule")) (EVar "name")))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (EVar "isUndecided")) (EVar "answers")) (EVar "Undecided") (EMatch (EApp (EApp (EVar "filterList") (EVar "isSelection")) (EVar "answers")) (arm (PList) () (EVar "SelectsNothing")) (arm (PList (PVar "one")) () (EApp (EApp (EApp (EVar "routableSelection") (EFieldAccess (EVar "sx") "sxModule")) (EVar "name")) (EVar "one"))) (arm PWild () (EVar "Undecided")))))))
(DTypeSig false "routableSelection" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "AdmittedAnswer") (TyCon "AdmittedAnswer")))))
(DFunDef false "routableSelection" ((PVar "mctx") (PVar "name") (PAs "answer" (PCon "Selects" (PVar "iface") PWild PWild))) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "methodSlotKey") (EVar "iface")) (EApp (EApp (EVar "originMethodName") (EVar "mctx")) (EVar "name")))) (DoExpr (EMatch (EApp (EApp (EVar "methodPredicateSlotsFor") (EFieldAccess (EVar "mctx") "mcCells")) (EVar "key")) (arm (PCon "Some" (PCons PWild PWild)) () (EApp (EVar "Unroutable") (EVar "iface"))) (arm PWild () (EVar "answer"))))))
(DFunDef false "routableSelection" ((PVar "_mctx") PWild (PVar "answer")) (EVar "answer"))
(DTypeSig false "admittedDeclAnswer" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplEnv") (TyFun (TyApp (TyCon "List") (TyCon "MethodRow")) (TyFun (TyCon "Mono") (TyFun (TyCon "IfaceRef") (TyCon "AdmittedAnswer")))))))
(DFunDef false "admittedDeclAnswer" ((PVar "sx") (PVar "env") (PVar "visible") (PVar "mono") (PVar "ir")) (EMatch (EApp (EApp (EApp (EVar "admittedDeclGoal") (EVar "visible")) (EVar "mono")) (EVar "ir")) (arm (PCon "Some" (PTuple (PVar "iface") (PVar "goals"))) () (EMatch (EApp (EVar "goalHeadCon") (EVar "goals")) (arm (PCon "None") () (EVar "Undecided")) (arm (PCon "Some" PWild) () (EMatch (EApp (EApp (EApp (EApp (EVar "ieSelectRowByIface") (EVar "sx")) (EVar "env")) (EVar "iface")) (EVar "goals")) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EApp (EVar "Selects") (EVar "iface")) (EVar "row")) (EVar "goals"))) (arm (PCon "None") () (EVar "SelectsNothing")))))) (arm (PCon "None") () (EVar "Undecided"))))
(DTypeSig true "admittedDeclGoal" (TyFun (TyApp (TyCon "List") (TyCon "MethodRow")) (TyFun (TyCon "Mono") (TyFun (TyCon "IfaceRef") (TyApp (TyCon "Option") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "admittedDeclGoal" ((PVar "visible") (PVar "mono") (PVar "ir")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EDictApp "find") (ELam ((PVar "r")) (EApp (EApp (EVar "ieRowIfaceMatches") (EApp (EVar "methodRowIface") (EVar "r"))) (EVar "ir")))) (EVar "visible"))) (ELam ((PVar "row")) (ELet false (PTuple (PVar "iface") (PVar "typarams") (PVar "mty") PWild) (EFieldAccess (EVar "row") "mrEntry") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "matchTyMono") (EVar "mty")) (EVar "mono"))) (ELam ((PVar "subst")) (EApp (EVar "Some") (ETuple (EVar "iface") (EApp (EApp (EMethodRef "map") (EApp (EVar "paramMonoOf") (EVar "subst"))) (EVar "typarams"))))))))))
(DTypeSig false "isUndecided" (TyFun (TyCon "AdmittedAnswer") (TyCon "Bool")))
(DFunDef false "isUndecided" ((PCon "Undecided")) (EVar "True"))
(DFunDef false "isUndecided" (PWild) (EVar "False"))
(DTypeSig false "isSelection" (TyFun (TyCon "AdmittedAnswer") (TyCon "Bool")))
(DFunDef false "isSelection" ((PCon "Selects" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isSelection" (PWild) (EVar "False"))
(DTypeSig true "outerRigidIds" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "outerRigidIds" ((PVar "outerBelow") (PVar "args") (PVar "base")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EApp (EApp (EVar "enclosingVarIds") (EVar "outerBelow")) (EVar "args")))) (EVar "base")))
(DTypeSig true "enclosingVarIds" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "enclosingVarIds" ((PCon "None") PWild) (EListLit))
(DFunDef false "enclosingVarIds" ((PCon "Some" (PVar "level")) (PVar "args")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EBinOp "<" (EApp (EVar "snd") (EVar "p")) (EVar "level")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundVarLevels")) (EVar "args")))))
(DTypeSig true "settleLocalGoals" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "settleLocalGoals" (PWild PWild (PList)) (ELit LUnit))
(DFunDef false "settleLocalGoals" ((PVar "dyn") (PVar "chosenByUses") (PVar "goals")) (EBlock (DoLet false false (PVar "gctx") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (DoLet false false (PVar "outerBelow") (EApp (EVar "Some") (EBinOp "+" (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "currentLevel") "value") (ELit (LInt 1))))) (DoLet false false (PVar "outer") (EApp (EApp (EApp (EVar "outerRigidIds") (EVar "outerBelow")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "uOblArgs") (EVar "gctx"))) (EVar "goals"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "improveHolding") (EVar "dyn")) (EVar "outer")) (EVar "omEmpty")) (EVar "goals"))) (DoExpr (EApp (EApp (EApp (EVar "determineHolding") (EFieldAccess (EVar "dyn") "dcModule")) (ERecordCreate "HeldVars" ((fa "hvConstant" (EVar "chosenByUses")) (fa "hvRigid" (EVar "omEmpty"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EApp (EVar "isEmptyL") (EApp (EApp (EVar "enclosingVarIds") (EVar "outerBelow")) (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o")))))) (EVar "goals")))) (DoExpr (EApp (EApp (EApp (EVar "equateGoalIndices") (EVar "dyn")) (EVar "omEmpty")) (EVar "goals")))))
(DTypeSig true "equateGoalIndices" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "equateGoalIndices" ((PVar "dyn") (PVar "declared") (PVar "obls")) (EApp (EApp (EDictApp "each") (ELam ((PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EVar "o")))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "hasOpenIndex") (EVar "args")) (EApp (EVar "not") (EApp (EApp (EVar "posedByLocalUses") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))) (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "mctxAt") (EFieldAccess (EVar "o") "loc")) (EFieldAccess (EVar "dyn") "dcModule"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "equateAnswered") (ERecordUpdate (EVar "dyn") ((fa "dcModule" (EVar "at"))))) (EVar "declared")) (EFieldAccess (EVar "o") "uoScope")) (ETuple (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") (EVar "args"))))) (ELit LUnit)))))) (EVar "obls")))
(DData Private "ScopeEvidence" () ((variant "NoEvidence" (ConPos)) (variant "EvidenceMayAnswer" (ConPos)) (variant "EvidenceByTypes" (ConPos (TyApp (TyCon "List") (TyCon "Mono"))))) ())
(DTypeSig false "scopeEvidence" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "ScopeId") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "ScopeEvidence")))))))
(DFunDef false "scopeEvidence" ((PVar "mctx") (PVar "declared") (PVar "scope") (PVar "iface") (PVar "args")) (EMatch (EApp (EApp (EApp (EApp (EVar "ifaceVectorsAt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope")) (arm (PList) () (EVar "NoEvidence")) (arm (PVar "vectors") () (EBlock (DoLet false false (PVar "goalKey") (EApp (EApp (EMethodRef "map") (EVar "typeArgKey")) (EVar "args"))) (DoLet false false (PVar "rigid") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EApp (EApp (EVar "contextVarsAt") (EVar "mctx")) (EVar "scope")))) (EVar "declared"))) (DoLet false true (PVar "couldAnswer") (ELam ((PVar "vector")) (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EVar "headsUnifier") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "rigid")) (EVar "args")) (EVar "vector"))))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (EVar "couldAnswer")) (EVar "vectors")) (arm (PList) () (EVar "NoEvidence")) (arm (PList (PVar "vector")) ((GBool (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "typeArgKey")) (EVar "vector")) (EVar "goalKey")))) (EApp (EVar "EvidenceByTypes") (EVar "vector"))) (arm PWild () (EVar "EvidenceMayAnswer"))))))))
(DTypeSig false "equateAnswered" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "ScopeId") (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "Unit"))))))
(DFunDef false "equateAnswered" ((PVar "dyn") (PVar "declared") (PVar "scope") (PVar "goal")) (ELetGroup ((lgb "met" (clause () (EApp (EVar "noGoalsMet") (ELit LUnit)))) (lgb "go" (clause ((PVar "depth") (PTuple (PVar "iface") (PVar "args"))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "<=" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EVar "hasOpenIndex") (EVar "args")))) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "firstMeeting") (EVar "met")) (EVar "depth")) (EVar "iface")) (EVar "args")))) (ELit LUnit) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "scopeEvidence") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "declared")) (EVar "scope")) (EVar "iface")) (EVar "args")) (arm (PCon "EvidenceMayAnswer") () (ELit LUnit)) (arm (PCon "EvidenceByTypes" (PVar "vector")) () (EIf (EApp (EVar "isNone") (EApp (EApp (EApp (EVar "answeringRow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "iface")) (EVar "args"))) (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "mine") (PVar "given"))) (EApp (EApp (EApp (EVar "equateIndices") (EVar "dyn")) (EVar "mine")) (EVar "given")))) (EApp (EApp (EVar "zipL") (EVar "args")) (EVar "vector"))) (ELit LUnit))) (arm (PCon "NoEvidence") () (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "byInstance") (EVar "depth")) (EVar "args"))) (EApp (EApp (EApp (EVar "answeringRow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "iface")) (EVar "args"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "byInstance" (clause ((PVar "depth") (PVar "args") (PVar "row")) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "first") (PVar "again"))) (EApp (EApp (EApp (EVar "equateIndices") (EVar "dyn")) (EVar "first")) (EVar "again")))) (EApp (EApp (EVar "repeatedGoalPairs") (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "args")))) (DoExpr (EApp (EApp (EApp (EVar "equateHead") (EVar "dyn")) (EApp (EApp (EVar "freshRowHeads") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "row"))) (EVar "args"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "below") (PVar "vec"))) (EApp (EApp (EVar "go") (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (ETuple (EVar "below") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EVar "vec")))))) (EApp (EApp (EApp (EVar "rowFollowUps") (EApp (EVar "siteFor") (EFieldAccess (EVar "dyn") "dcModule"))) (EVar "row")) (EVar "args")))))))) (EApp (EApp (EVar "go") (EVar "selectionDepth")) (EVar "goal"))))
(DTypeSig true "goalsCarried" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "goalsCarried" ((PVar "mctx") (PVar "scope") (PVar "iface0") (PVar "args0")) (ELetGroup ((lgb "met" (clause () (EApp (EVar "noGoalsMet") (ELit LUnit)))) (lgb "go" (clause ((PVar "depth") (PTuple (PVar "iface") (PVar "args"))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "goalVectorClosed") (EVar "args")) (EApp (EApp (EApp (EApp (EVar "answersAsItStands") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope"))) (EApp (EApp (EVar "goalIsProjection") (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args")))) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "firstMeeting") (EVar "met")) (EVar "depth")) (EVar "iface")) (EVar "args")))) (EListLit) (EIf (EBinOp "<=" (EVar "depth") (ELit (LInt 0))) (EVar "args") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "answeringRow") (EVar "mctx")) (EVar "iface")) (EVar "args")) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EVar "annotatedTypesAt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope")) (arm (PList) () (EVar "args")) (arm (PVar "stated") () (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "v")) (EVar "v"))) (EVar "stated"))))) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "below") (PVar "vec"))) (EApp (EApp (EVar "go") (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (ETuple (EVar "below") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EVar "vec")))))) (EApp (EApp (EApp (EVar "rowFollowUps") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "row")) (EVar "args"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (EVar "selectionDepth")) (ETuple (EVar "iface0") (EVar "args0")))))
(DTypeSig false "answeringRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "ImplRow"))))))
(DFunDef false "answeringRow" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (DoExpr (EIf (EApp (EApp (EVar "goalIsProjection") (EVar "args")) (EVar "rows")) (EVar "None") (EBlock (DoLet false false (PVar "reached") (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "rowHeadUnifies") (EVar "mctx")) (EVar "args"))) (EVar "rows"))) (DoLet false true (PVar "least") (ELam ((PVar "row")) (EBinOp "&&" (EApp (EApp (EVar "rowTypesMatch") (EVar "args")) (EVar "row")) (EApp (EApp (EVar "allList") (ELam ((PVar "other")) (EApp (EApp (EVar "tySubsumesV") (EApp (EVar "ieRowTys") (EVar "other"))) (EApp (EVar "ieRowTys") (EVar "row"))))) (EVar "reached"))))) (DoExpr (EApp (EVar "head") (EApp (EApp (EVar "filterList") (EVar "least")) (EVar "reached")))))))))
(DTypeSig true "publicationFacts" (TyFun (TyCon "ModuleCtx") (TyCon "GraphFacts")))
(DFunDef false "publicationFacts" ((PVar "mctx")) (ERecordCreate "GraphFacts" ((fa "gfDomains" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "effectDomains") "value")) (fa "gfAnswering" (EApp (EVar "answeringTypes") (EVar "mctx"))))))
(DTypeSig false "answeringTypes" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyTuple (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "answeringTypes" ((PVar "mctx") (PVar "iface0") (PVar "args0")) (ELetGroup ((lgb "rows" (clause () (EApp (EVar "ieRowsAll") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deImpls")))) (lgb "answer" (clause ((PVar "found") (PTuple (PVar "iface") (PVar "args"))) (EBlock (DoLet false true (PVar "able") (ELam ((PVar "row")) (EBinOp "&&" (EApp (EApp (EVar "ieRowOfIface") (EVar "iface")) (EVar "row")) (EApp (EApp (EVar "cohOverlap") (EApp (EApp (EVar "freshRowHeads") (EVar "mctx")) (EVar "row"))) (EVar "args"))))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (EVar "byRow")) (EVar "found")) (EApp (EApp (EVar "filterList") (EVar "able")) (EVar "rows"))))))) (lgb "byRow" (clause ((PTuple (PVar "seen") (PVar "types")) (PVar "row")) (EBlock (DoLet false false (PVar "heads") (EApp (EApp (EVar "freshRowHeads") (EVar "mctx")) (EVar "row"))) (DoLet false false (PVar "instance") (EApp (EVar "ieRowInst") (EVar "row"))) (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "instRefMid") (EVar "instance")))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "instRefSeq") (EVar "instance"))))) (ELit (LString "")))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "seen")) (ETuple (EVar "seen") (EVar "types")) (EBlock (DoLet false false (PVar "posed") (EApp (EApp (EApp (EVar "rowFollowUps") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "row")) (EVar "heads"))) (DoLet false false (PVar "own") (EBinOp "++" (EVar "heads") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "posed")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "cell")) (EApp (EApp (EVar "linkAuthvar") (EVar "cell")) (EApp (EVar "authTop") (EApp (EVar "authvarDomain") (EVar "cell")))))) (EApp (EVar "IdMap.values") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EVar "acc")))) (EVar "IdMap.empty")) (EVar "own"))))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (EVar "answer")) (ETuple (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EVar "seen")) (EBinOp "++" (EVar "own") (EVar "types")))) (EVar "posed")))))))))) (EBlock (DoLet false false (PTuple PWild (PVar "types")) (EApp (EApp (EVar "answer") (ETuple (EVar "omEmpty") (EListLit))) (ETuple (EVar "iface0") (EVar "args0")))) (DoExpr (ETuple (EVar "types") (EApp (EApp (EApp (EVar "goalsUnanswered") (EVar "mctx")) (EVar "iface0")) (EVar "args0")))))))
(DData Private "PosedGoal" () ((variant "PosedGoal" (ConNamed (field "pgText" (TyCon "String")) (field "pgAnswers" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DTypeSig false "goalsUnanswered" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "goalsUnanswered" ((PVar "mctx") (PVar "iface0") (PVar "args0")) (ELetGroup ((lgb "rows" (clause () (EApp (EVar "ieRowsAll") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deImpls")))) (lgb "visit" (clause ((PTuple (PVar "seen") (PVar "goals")) (PTuple (PVar "iface") (PVar "args"))) (EBlock (DoLet false false (PVar "text") (EApp (EApp (EVar "ppGoal") (EVar "iface")) (EVar "args"))) (DoLet false false (PVar "key") (EApp (EVar "stringConcat") (EBinOp "::" (EVar "text") (EApp (EApp (EVar "declaredIn") (EVar "iface")) (EVar "args"))))) (DoExpr (EIf (EApp (EVar "goalVectorClosed") (EVar "args")) (ETuple (ETuple (EVar "seen") (EVar "goals")) (EVar "None")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "seen")) (ETuple (ETuple (EVar "seen") (EVar "goals")) (EApp (EVar "Some") (EVar "key"))) (EBlock (DoLet false false (PVar "known") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EVar "seen"))) (DoLet false false (PVar "ready") (EIf (EBinOp "||" (EBinOp ">" (EApp (EVar "monoSizes") (EVar "args")) (EVar "posedSizeLimit")) (EBinOp ">" (EApp (EVar "omSize") (EVar "known")) (EVar "posedGoalLimit"))) (EListLit) (EApp (EApp (EMethodRef "filterMap") (EApp (EApp (EVar "instanceAt") (EVar "iface")) (EVar "args"))) (EVar "rows")))) (DoLet false false (PTuple (PVar "below") (PVar "answers")) (EApp (EApp (EApp (EVar "mapAccum") (ELam ((PVar "st") (PTuple (PVar "row") (PVar "common"))) (EApp (EApp (EApp (EVar "mapAccum") (EVar "visit")) (EVar "st")) (EApp (EApp (EApp (EVar "rowFollowUps") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "row")) (EVar "common"))))) (ETuple (EVar "known") (EListLit))) (EVar "ready"))) (DoLet false false (PTuple (PVar "seenBelow") (PVar "found")) (EVar "below")) (DoLet false false (PVar "posed") (ERecordCreate "PosedGoal" ((fa "pgText" (EVar "text")) (fa "pgAnswers" (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "filterMap") (EVar "identity"))) (EVar "answers")))))) (DoExpr (ETuple (ETuple (EVar "seenBelow") (EBinOp "++" (EVar "found") (EBinOp "::" (ETuple (EVar "key") (EVar "posed")) (EVar "goals")))) (EApp (EVar "Some") (EVar "key"))))))))))) (lgb "instanceAt" (clause ((PVar "iface") (PVar "args") (PVar "row")) (EIf (EApp (EApp (EVar "ieRowOfIface") (EVar "iface")) (EVar "row")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "common")) (ETuple (EVar "row") (EVar "common")))) (EApp (EApp (EVar "cohCommonInstance") (EApp (EApp (EVar "freshRowHeads") (EVar "mctx")) (EVar "row"))) (EVar "args"))) (EVar "None"))))) (EBlock (DoLet false false (PTuple (PTuple PWild (PVar "goals")) PWild) (EApp (EApp (EVar "visit") (ETuple (EVar "omEmpty") (EListLit))) (ETuple (EVar "iface0") (EVar "args0")))) (DoLet false false (PVar "answered") (EApp (EApp (EVar "answeredGoals") (EVar "goals")) (EVar "omEmpty"))) (DoExpr (EApp (EVar "dedup") (EApp (EApp (EMethodRef "map") (ELam ((PVar "g")) (EFieldAccess (EApp (EVar "snd") (EVar "g")) "pgText"))) (EApp (EApp (EVar "filterList") (ELam ((PVar "g")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "g"))) (EVar "answered"))))) (EApp (EVar "reverseL") (EVar "goals")))))))))
(DTypeSig false "posedGoalLimit" (TyCon "Int"))
(DFunDef false "posedGoalLimit" () (ELit (LInt 1000)))
(DTypeSig false "posedSizeLimit" (TyCon "Int"))
(DFunDef false "posedSizeLimit" () (ELit (LInt 100)))
(DTypeSig false "declaredIn" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "declaredIn" ((PVar "iface") (PVar "args")) (ELetGroup ((lgb "declared" (clause ((PVar "origin") (PVar "name") (PVar "tabKey")) (EApp (EVar "regKeyRender") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "tabKey") (EVar "origin")) (EVar "name")))))) (lgb "namesOf" (clause ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TCon" (PVar "name") (PVar "origin")) () (EListLit (EApp (EApp (EApp (EVar "declared") (EVar "origin")) (EVar "name")) (EVar "tyTabKey")))) (arm (PCon "TApp" (PVar "f") (PVar "a")) () (EBinOp "++" (EApp (EVar "namesOf") (EVar "f")) (EApp (EVar "namesOf") (EVar "a")))) (arm (PCon "TFun" (PVar "a") (PVar "row") (PVar "b")) () (EBinOp "++" (EBinOp "++" (EApp (EVar "namesOf") (EVar "a")) (EApp (EVar "rowNames") (EVar "row"))) (EApp (EVar "namesOf") (EVar "b")))) (arm (PCon "TQual" (PVar "a") PWild) () (EApp (EVar "namesOf") (EVar "a"))) (arm (PCon "TEff" (PVar "row")) () (EApp (EVar "rowNames") (EVar "row"))) (arm (POr (PCon "TVar" PWild) (PCon "TRigid" PWild) (PCon "TAuth" PWild)) () (EListLit))))) (lgb "rowNames" (clause ((PVar "row")) (EApp (EVar "sort") (EApp (EApp (EMethodRef "map") (EVar "atomKey")) (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "row")))))))) (EBinOp "::" (EApp (EApp (EApp (EVar "declared") (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName")) (EVar "ifaceTabKey")) (EApp (EApp (EDictApp "flatMap") (EVar "namesOf")) (EVar "args")))))
(DTypeSig false "answeredGoals" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PosedGoal"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "answeredGoals" ((PVar "goals") (PVar "answered")) (EBlock (DoLet false true (PVar "holds") (ELam ((PVar "known")) (ELam ((PVar "goal")) (EApp (EApp (EVar "anyList") (EApp (EVar "allList") (ELam ((PVar "k")) (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "known"))))) (EFieldAccess (EVar "goal") "pgAnswers"))))) (DoLet false false (PVar "next") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "known") (PTuple (PVar "key") (PVar "goal"))) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "known"))) (EApp (EApp (EVar "holds") (EVar "known")) (EVar "goal"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EVar "known")) (EVar "known")))) (EVar "answered")) (EVar "goals"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "next")) (EApp (EVar "omSize") (EVar "answered"))) (EVar "answered") (EApp (EApp (EVar "answeredGoals") (EVar "goals")) (EVar "next"))))))
(DTypeSig true "improveAnnotatedGoals" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "improveAnnotatedGoals" ((PVar "dyn") (PVar "declared") (PVar "goals")) (EBlock (DoLet false false (PVar "outer") (EApp (EApp (EApp (EVar "outerRigidIds") (EApp (EVar "Some") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "currentLevel") "value"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "uOblArgs") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph"))) (EVar "goals"))) (EVar "declared"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "improveHolding") (EVar "dyn")) (EVar "outer")) (EVar "declared")) (EVar "goals")))))
(DTypeSig true "returnPosMethodNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "returnPosMethodNames" ((PVar "prog")) (EApp (EApp (EDictApp "flatMap") (EVar "returnPosOfDecl")) (EVar "prog")))
(DTypeSig false "returnPosOfDecl" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "returnPosOfDecl" ((PRec "DInterface" ((rf "typarams" None) (rf "methods" None)) true)) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "returnPosMethod") (EVar "typarams"))) (EVar "methods")))
(DFunDef false "returnPosOfDecl" (PWild) (EListLit))
(DTypeSig false "returnPosMethod" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "returnPosMethod" ((PVar "typarams") (PCon "IfaceMethod" (PVar "mname") (PVar "mty") PWild PWild)) (EIf (EApp (EVar "not") (EApp (EApp (EVar "anyArgMentions") (EApp (EVar "dispatchTyparams") (EVar "typarams"))) (EApp (EVar "methodArgs") (EVar "mty")))) (EListLit (EVar "mname")) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "exactReturnRoutes" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Bool") (TyFun (TyCon "MethodReturnResolution") (TyTuple (TyCon "Route") (TyApp (TyCon "List") (TyCon "Route"))))))))))
(DFunDef false "exactReturnRoutes" ((PVar "sx") (PVar "name") (PVar "encl") (PVar "scope") (PVar "isReturnPosition") (PVar "resolution")) (EMatch (ETuple (EFieldAccess (EVar "resolution") "mrrOutcome") (EFieldAccess (EVar "resolution") "mrrSelectedRow")) (arm (PTuple (PCon "Solved" (PCon "GivenEvidence" (PVar "binder"))) (PCon "None")) () (ETuple (EApp (EApp (EApp (EVar "givenRoute") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "isReturnPosition")) (EVar "binder")) (EListLit))) (arm (PTuple (PCon "Solved" (PCon "SuperclassEvidence" (PVar "parent") (PVar "path"))) (PCon "None")) () (ETuple (EApp (EApp (EVar "RProj") (EApp (EApp (EApp (EVar "givenRoute") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "isReturnPosition")) (EVar "parent"))) (EVar "path")) (EListLit))) (arm (PTuple (PCon "Solved" (PCon "InstanceEvidence" PWild (PVar "args") (PVar "prerequisites") PWild)) (PCon "Some" (PVar "row"))) () (ETuple (EApp (EApp (EApp (EVar "instanceRoute") (EApp (EVar "rowRouteKey") (EVar "row"))) (EListLit)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "selectedCallSupers") (EVar "sx")) (EVar "name")) (EApp (EVar "Some") (EVar "row"))) (EVar "encl")) (EVar "scope")) (EVar "args"))) (EApp (EApp (EApp (EApp (EVar "methodReturnEvidenceRoutes") (EVar "sx")) (EVar "encl")) (EVar "scope")) (EVar "prerequisites")))) (arm (PTuple (PCon "Deferred" PWild PWild) (PCon "None")) () (ETuple (EVar "RNone") (EListLit))) (arm (PTuple (PCon "Insoluble" PWild PWild) (PCon "None")) () (ETuple (EVar "RNone") (EListLit))) (arm PWild () (EApp (EVar "panic") (ELit (LString "ordinary return outcome and selected row disagree"))))))
(DTypeSig false "methodReturnEvidenceRoutes" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyCon "PrerequisiteEvidence")) (TyApp (TyCon "List") (TyCon "Route")))))))
(DFunDef false "methodReturnEvidenceRoutes" ((PVar "sx") (PVar "encl") (PVar "scope") (PVar "prerequisites")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "methodReturnEvidenceRoute") (EVar "sx")) (EVar "encl")) (EVar "scope"))) (EVar "prerequisites")))
(DTypeSig false "methodReturnEvidenceRoute" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "PrerequisiteEvidence") (TyCon "Route"))))))
(DFunDef false "methodReturnEvidenceRoute" ((PVar "sx") (PVar "encl") (PVar "scope") (PVar "prerequisite")) (EMatch (EFieldAccess (EVar "prerequisite") "prerequisiteArguments") (arm (PCons (PVar "first") (PVar "more")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "routeOfD") (EVar "sx")) (EFieldAccess (EVar "prerequisite") "prerequisiteInterface")) (EVar "encl")) (EVar "scope")) (EVar "KeepNone")) (EVar "first")) (EVar "more")) (EApp (EVar "reqWalkStart") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")))) (arm (PList) () (EVar "RNone"))))
(DTypeSig true "numericReturnRoute" (TyFun (TyCon "Route") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyCon "Route"))))
(DFunDef false "numericReturnRoute" ((PCon "RKey" PWild (PVar "key") PWild (PVar "sups")) (PVar "routes")) (EApp (EApp (EApp (EVar "instanceRoute") (EVar "key")) (EVar "routes")) (EVar "sups")))
(DFunDef false "numericReturnRoute" ((PVar "route") PWild) (EVar "route"))
(DTypeSig false "methodPredicateTemplateArgs" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Mono"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "methodPredicateTemplateArgs" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "methodPredicateTemplateArgs" ((PCons (PCon "Some" (PVar "argument")) (PVar "rest"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "argument") (EVar "$sec$s")))) (EApp (EVar "methodPredicateTemplateArgs") (EVar "rest"))))
(DFunDef false "methodPredicateTemplateArgs" ((PCons (PCon "None") PWild)) (EVar "None"))
(DTypeSig false "uniqueMethodTemplateGiven" (TyFun (TyCon "MethodPredicateTemplate") (TyFun (TyApp (TyCon "List") (TyCon "GivenEntry")) (TyApp (TyCon "Option") (TyCon "GivenEntry")))))
(DFunDef false "uniqueMethodTemplateGiven" ((PVar "template") (PVar "givens")) (EMatch (EApp (EApp (EApp (EVar "methodTemplateGivenScan") (EVar "template")) (EVar "givens")) (EVar "MethodTemplateGivenNone")) (arm (PCon "MethodTemplateGivenOne" (PVar "given")) () (EApp (EVar "Some") (EVar "given"))) (arm PWild () (EVar "None"))))
(DTypeSig false "methodTemplateGivenScan" (TyFun (TyCon "MethodPredicateTemplate") (TyFun (TyApp (TyCon "List") (TyCon "GivenEntry")) (TyFun (TyCon "MethodTemplateGivenResult") (TyCon "MethodTemplateGivenResult")))))
(DFunDef false "methodTemplateGivenScan" ((PVar "template") (PVar "xs0") (PVar "result0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "result")) (EVar "result")) (clause ((PCons (PVar "given") (PVar "rest")) (PVar "result")) (EBlock (DoLet false false (PVar "result2") (EIf (EApp (EApp (EVar "methodPredicateTemplateMatchesSlot") (EVar "template")) (EFieldAccess (EVar "given") "geSlot")) (EMatch (EVar "result") (arm (PCon "MethodTemplateGivenNone") () (EApp (EVar "MethodTemplateGivenOne") (EVar "given"))) (arm PWild () (EVar "MethodTemplateGivenMany"))) (EVar "result"))) (DoExpr (EMatch (EVar "result2") (arm (PCon "MethodTemplateGivenMany") () (EVar "MethodTemplateGivenMany")) (arm PWild () (EApp (EApp (EVar "go") (EVar "rest")) (EVar "result2"))))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "result0"))))
(DTypeSig false "methodPredicateTemplateMatchesSlot" (TyFun (TyCon "MethodPredicateTemplate") (TyFun (TyCon "PredicateSlot") (TyCon "Bool"))))
(DFunDef false "methodPredicateTemplateMatchesSlot" ((PVar "template") (PVar "slot")) (EBinOp "&&" (EApp (EApp (EVar "sameIfaceDecl") (EFieldAccess (EVar "template") "mptInterface")) (EFieldAccess (EVar "slot") "psIface")) (EMatch (EFieldAccess (EVar "slot") "psArgs") (arm (PCon "PSArgsUnknown") () (EVar "False")) (arm (PCon "PSArgsKnown" (PVar "arguments")) () (EApp (EApp (EVar "methodPredicateTemplateArgumentsMatch") (EFieldAccess (EVar "template") "mptArguments")) (EVar "arguments"))))))
(DTypeSig false "methodPredicateTemplateArgumentsMatch" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "methodPredicateTemplateArgumentsMatch" ((PList) (PList)) (EVar "True"))
(DFunDef false "methodPredicateTemplateArgumentsMatch" ((PCons (PCon "Some" (PVar "expected")) (PVar "rest")) (PCons (PVar "actual") (PVar "arguments"))) (EBinOp "&&" (EApp (EApp (EVar "monoSameGiven") (EVar "expected")) (EVar "actual")) (EApp (EApp (EVar "methodPredicateTemplateArgumentsMatch") (EVar "rest")) (EVar "arguments"))))
(DFunDef false "methodPredicateTemplateArgumentsMatch" ((PCons (PCon "None") (PVar "rest")) (PCons PWild (PVar "arguments"))) (EApp (EApp (EVar "methodPredicateTemplateArgumentsMatch") (EVar "rest")) (EVar "arguments")))
(DFunDef false "methodPredicateTemplateArgumentsMatch" (PWild PWild) (EVar "False"))
(DTypeSig true "rigidHeadInstanceContext" (TyFun (TyCon "SiteCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))))
(DFunDef false "rigidHeadInstanceContext" ((PVar "sx") (PVar "headIds") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EVar "sigCellsOf") (EVar "headIds")) (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EMatch (EApp (EApp (EApp (EVar "reqToObligation") (EFieldAccess (EVar "sx") "sxModule")) (EApp (EVar "fst") (EVar "m"))) (EVar "r")) (arm (PTuple (PVar "ri") (PVar "rargs")) () (ETuple (EVar "ri") (EApp (EApp (EMethodRef "map") (EApp (EVar "unrigidSig") (EVar "cells"))) (EVar "rargs"))))))) (EApp (EVar "snd") (EVar "m"))))) (EApp (EApp (EApp (EApp (EApp (EVar "findMatchingImplReqsU") (EVar "ReadsHead")) (EVar "sx")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "residualUnivRef") "value")) (EVar "iface")) (EApp (EApp (EApp (EVar "rigidArgs") (EVar "sx")) (EVar "headIds")) (EVar "args")))))))
(DTypeSig true "declaredRowHolds" (TyFun (TyCon "SiteCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyCon "Bool"))))))
(DFunDef false "declaredRowHolds" ((PVar "sx") (PVar "headIds") (PVar "args") (PVar "row")) (EApp (EApp (EApp (EVar "rowHoldsAt") (EFieldAccess (EVar "sx") "sxModule")) (EApp (EApp (EApp (EVar "rigidArgs") (EVar "sx")) (EVar "headIds")) (EVar "args"))) (EVar "row")))
(DTypeSig false "rigidArgs" (TyFun (TyCon "SiteCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "rigidArgs" ((PVar "sx") (PVar "headIds") (PVar "args")) (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EVar "sigCellsOf") (EVar "headIds")) (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args")))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EApp (EApp (EVar "sigRigidBindings") (EVar "headIds")) (EVar "cells"))) (EListLit)) (EListLit))) (EVar "args")))))
(DData Public "DeclaredHeadInstance" () ((variant "DeclaredContext" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))))) (variant "DeclaredHeadDiffers" (ConPos)) (variant "DeclaredNoMatch" (ConPos))) ())
(DTypeSig true "declaredHeadInstance" (TyFun (TyCon "SiteCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "DeclaredHeadInstance"))))))
(DFunDef false "declaredHeadInstance" ((PVar "sx") (PVar "headIds") (PVar "iface") (PVar "args")) (EIf (EApp (EApp (EApp (EVar "selectedHeadDiffers") (EVar "sx")) (EVar "iface")) (EApp (EApp (EApp (EVar "rigidArgs") (EVar "sx")) (EVar "headIds")) (EVar "args"))) (EVar "DeclaredHeadDiffers") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EApp (EVar "rigidHeadInstanceContext") (EVar "sx")) (EVar "headIds")) (EVar "iface")) (EVar "args")) (arm (PCon "Some" (PVar "context")) () (EApp (EVar "DeclaredContext") (EVar "context"))) (arm (PCon "None") () (EVar "DeclaredNoMatch"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "routeOf" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Undetermined") (TyFun (TyCon "Mono") (TyCon "Route"))))))))
(DFunDef false "routeOf" ((PVar "sx") (PVar "iface") (PVar "encl") (PVar "useScope") (PVar "policy") (PVar "m")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "routeOfD") (EVar "sx")) (EVar "iface")) (EVar "encl")) (EVar "useScope")) (EVar "policy")) (EVar "m")) (EListLit)) (EApp (EVar "reqWalkStart") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph"))))
(DTypeSig true "routesOfMonosTopV" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "IfaceRef")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "Route")))))))))
(DFunDef false "routesOfMonosTopV" ((PVar "sx") (PVar "encl") (PVar "useScope") (PVar "monos0") (PVar "ifaces0") (PVar "vectors0")) (ELetGroup ((lgb "go" (clause ((PVar "monos") (PVar "ifaces") (PList)) (EApp (EApp (EApp (EApp (EApp (EVar "routesOfMonosTop") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "monos")) (EVar "ifaces"))) (clause ((PList) PWild PWild) (EListLit)) (clause ((PCons (PVar "m") (PVar "rest")) (PList) (PCons PWild (PVar "vs"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "routeOf") (EVar "sx")) (EVar "ifaceRefNone")) (EVar "encl")) (EVar "useScope")) (EApp (EVar "CountImpls") (EVar "ifaceRefNone"))) (EVar "m")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EListLit)) (EVar "vs")))) (clause ((PCons (PVar "m") (PVar "rest")) (PCons (PVar "iface") (PVar "ifacesRest")) (PCons (PVar "v") (PVar "vs"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "topRouteV") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "iface")) (EVar "m")) (EVar "v")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "ifacesRest")) (EVar "vs")))))) (EApp (EApp (EApp (EVar "go") (EVar "monos0")) (EVar "ifaces0")) (EVar "vectors0"))))
(DTypeSig false "topRouteV" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Route"))))))))
(DFunDef false "topRouteV" ((PVar "sx") (PVar "encl") (PVar "useScope") (PVar "iface") (PVar "m") (PVar "goals")) (EMatch (EApp (EApp (EVar "vectorGoal") (EVar "iface")) (EVar "goals")) (arm (PCon "Some" (PTuple (PVar "g0") (PVar "gs"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "routeOfD") (EVar "sx")) (EVar "iface")) (EVar "encl")) (EVar "useScope")) (EApp (EVar "CountImpls") (EVar "iface"))) (EVar "g0")) (EVar "gs")) (EApp (EVar "reqWalkStart") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "routeOf") (EVar "sx")) (EVar "iface")) (EVar "encl")) (EVar "useScope")) (EApp (EVar "CountImpls") (EVar "iface"))) (EVar "m")))))
(DTypeSig false "vectorGoal" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "vectorGoal" (PWild (PList)) (EVar "None"))
(DFunDef false "vectorGoal" ((PVar "iface") (PCons (PVar "g0") (PVar "gs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString ""))) (EVar "None") (EApp (EVar "Some") (ETuple (EVar "g0") (EVar "gs")))))
(DTypeSig false "routesOfMonosTop" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "IfaceRef")) (TyApp (TyCon "List") (TyCon "Route"))))))))
(DFunDef false "routesOfMonosTop" ((PVar "sx") (PVar "encl") (PVar "useScope") (PVar "monos0") (PVar "ifaces0")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EListLit)) (clause ((PCons (PVar "m") (PVar "rest")) (PList)) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "routeOf") (EVar "sx")) (EVar "ifaceRefNone")) (EVar "encl")) (EVar "useScope")) (EApp (EVar "CountImpls") (EVar "ifaceRefNone"))) (EVar "m")) (EApp (EApp (EVar "go") (EVar "rest")) (EListLit)))) (clause ((PCons (PVar "m") (PVar "rest")) (PCons (PVar "iface") (PVar "ifacesRest"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "routeOf") (EVar "sx")) (EVar "iface")) (EVar "encl")) (EVar "useScope")) (EApp (EVar "CountImpls") (EVar "iface"))) (EVar "m")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "ifacesRest")))))) (EApp (EApp (EVar "go") (EVar "monos0")) (EVar "ifaces0"))))
(DTypeSig true "slotRoutes" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyCon "Route")))))))
(DFunDef false "slotRoutes" ((PVar "sx") (PVar "encl") (PVar "scope") (PVar "slots")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "slotRoute") (EVar "sx")) (EVar "encl")) (EVar "scope"))) (EVar "slots")))
(DTypeSig false "slotRoute" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "PredicateSlot") (TyCon "Route"))))))
(DFunDef false "slotRoute" ((PVar "sx") (PVar "encl") (PVar "scope") (PVar "slot")) (EMatch (EFieldAccess (EVar "slot") "psArgs") (arm (PCon "PSArgsKnown" (PCons (PVar "g0") (PVar "gs"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "routeOfD") (EVar "sx")) (EFieldAccess (EVar "slot") "psIface")) (EVar "encl")) (EVar "scope")) (EVar "KeepNone")) (EVar "g0")) (EVar "gs")) (EApp (EVar "reqWalkStart") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")))) (arm PWild () (EVar "RNone"))))
(DTypeSig true "solveExactReturnOnce" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "MethodReturnRequest") (TyCon "MethodReturnResolution"))))
(DFunDef false "solveExactReturnOnce" ((PVar "sx") (PVar "request")) (EMatch (EFieldAccess (EFieldAccess (EVar "request") "mrrResolution") "value") (arm (PCon "Some" (PVar "resolution")) () (EVar "resolution")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "resolution") (EApp (EApp (EVar "solveExactReturn") (EVar "sx")) (EVar "request"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "request") "mrrResolution")) (EApp (EVar "Some") (EVar "resolution")))) (DoExpr (EVar "resolution"))))))
(DTypeSig true "methodReturnAmbiguousWithoutGiven" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "MethodReturnRequest") (TyCon "Bool"))))
(DFunDef false "methodReturnAmbiguousWithoutGiven" ((PVar "mctx") (PVar "request")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "methodPredicateTemplateHasAbsent") (EFieldAccess (EVar "request") "mrrPredicateTemplate")) (EApp (EVar "isNone") (EApp (EApp (EVar "uniqueMethodTemplateGiven") (EFieldAccess (EVar "request") "mrrPredicateTemplate")) (EApp (EApp (EVar "givensOnChain") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EVar "request") "mrrScope"))))) (EBinOp ">=" (EApp (EApp (EApp (EVar "methodPredicateTemplateCandidateCount") (EFieldAccess (EVar "request") "mrrPredicateTemplate")) (EApp (EVar "ieRowsAll") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef") "value"))) (ELit (LInt 0))) (ELit (LInt 2)))))
(DTypeSig true "methodPredicateTemplateHasAbsent" (TyFun (TyCon "MethodPredicateTemplate") (TyCon "Bool")))
(DFunDef false "methodPredicateTemplateHasAbsent" ((PVar "template")) (EApp (EApp (EVar "anyListM") (EVar "isNone")) (EFieldAccess (EVar "template") "mptArguments")))
(DTypeSig false "methodPredicateTemplateCandidateCount" (TyFun (TyCon "MethodPredicateTemplate") (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "methodPredicateTemplateCandidateCount" (PWild PWild (PVar "count")) (EIf (EBinOp ">=" (EDictApp "count") (ELit (LInt 2))) (EDictApp "count") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "methodPredicateTemplateCandidateCount" (PWild (PList) (PVar "count")) (EDictApp "count"))
(DFunDef false "methodPredicateTemplateCandidateCount" ((PVar "template") (PCons (PVar "row") (PVar "rest")) (PVar "count")) (EApp (EApp (EApp (EVar "methodPredicateTemplateCandidateCount") (EVar "template")) (EVar "rest")) (EIf (EApp (EApp (EVar "methodPredicateTemplateMatchesRow") (EVar "template")) (EVar "row")) (EBinOp "+" (EDictApp "count") (ELit (LInt 1))) (EDictApp "count"))))
(DTypeSig false "methodPredicateTemplateMatchesRow" (TyFun (TyCon "MethodPredicateTemplate") (TyFun (TyCon "ImplRow") (TyCon "Bool"))))
(DFunDef false "methodPredicateTemplateMatchesRow" ((PVar "template") (PCon "ImplRow" PWild PWild (PVar "iface") (PVar "tys") PWild PWild PWild)) (EBinOp "&&" (EApp (EApp (EVar "sameIfaceDecl") (EFieldAccess (EVar "template") "mptInterface")) (EVar "iface")) (EMatch (EApp (EApp (EVar "methodPredicateTemplateHeadPairs") (EFieldAccess (EVar "template") "mptArguments")) (EVar "tys")) (arm (PCon "Some" (PVar "pairs")) () (EBlock (DoLet false false (PVar "subst") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EApp (EVar "matchOneSided") (EVar "matchStep")) (EVar "eqStr")) (EApp (EVar "matchEqMono") (EVar "subst"))) (EVar "pairs")) (EListLit)))))) (arm (PCon "None") () (EVar "False")))))
(DTypeSig false "methodPredicateTemplateHeadPairs" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "Ty") (TyCon "Mono")))))))
(DFunDef false "methodPredicateTemplateHeadPairs" ((PList) (PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "methodPredicateTemplateHeadPairs" ((PCons (PCon "Some" (PVar "argument")) (PVar "rest")) (PCons (PVar "head") (PVar "heads"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (ETuple (EVar "head") (EVar "argument")) (EVar "$sec$s")))) (EApp (EApp (EVar "methodPredicateTemplateHeadPairs") (EVar "rest")) (EVar "heads"))))
(DFunDef false "methodPredicateTemplateHeadPairs" ((PCons (PCon "None") (PVar "rest")) (PCons PWild (PVar "heads"))) (EApp (EApp (EVar "methodPredicateTemplateHeadPairs") (EVar "rest")) (EVar "heads")))
(DFunDef false "methodPredicateTemplateHeadPairs" (PWild PWild) (EVar "None"))
(DTypeSig false "solveExactReturn" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "MethodReturnRequest") (TyCon "MethodReturnResolution"))))
(DFunDef false "solveExactReturn" ((PVar "sx") (PVar "request")) (EMatch (EApp (EApp (EVar "methodReturnWanted") (EFieldAccess (EVar "sx") "sxModule")) (EVar "request")) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "complete return solver received a legacy request")))) (arm (PCon "Some" (PVar "wanted")) () (EBlock (DoLet false false (PVar "predicate") (EFieldAccess (EVar "wanted") "predicate")) (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EFieldAccess (EVar "predicate") "predicateArguments"))) (DoLet false false (PVar "gctx") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "givenFor") (EVar "gctx")) (EFieldAccess (EVar "predicate") "predicateInterface")) (EVar "args")) (EFieldAccess (EVar "wanted") "scope")) (arm (PCon "Some" (PVar "given")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteAssumption") (EVar "gctx")) (EFieldAccess (EVar "wanted") "scope")) (EVar "given"))) (DoExpr (ERecordCreate "MethodReturnResolution" ((fa "mrrWanted" (EVar "wanted")) (fa "mrrOutcome" (EApp (EVar "Solved") (EApp (EVar "givenEvidence") (EVar "given")))) (fa "mrrSelectedRow" (EVar "None"))))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "solveExactReturnInstance") (EVar "sx")) (EVar "request")) (EVar "wanted")) (EVar "args")))))))))
(DTypeSig false "solveExactReturnInstance" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "MethodReturnRequest") (TyFun (TyCon "Wanted") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "MethodReturnResolution"))))))
(DFunDef false "solveExactReturnInstance" ((PVar "_sx") (PVar "_request") (PVar "wanted") (PList)) (ERecordCreate "MethodReturnResolution" ((fa "mrrWanted" (EVar "wanted")) (fa "mrrOutcome" (EApp (EApp (EVar "Deferred") (EVar "wanted")) (EListLit (EVar "BlockingFinalization")))) (fa "mrrSelectedRow" (EVar "None")))))
(DFunDef false "solveExactReturnInstance" ((PVar "sx") (PVar "_request") (PVar "wanted") (PVar "args")) (EBlock (DoLet false false (PVar "env") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "bodyImplEnvRef") "value")) (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "wanted") "predicate") "predicateInterface")) (DoLet false false (PVar "selected") (EApp (EApp (EVar "orElseOpt") (EApp (EApp (EApp (EApp (EVar "ieSelectRowByIface") (EVar "sx")) (EVar "env")) (EVar "iface")) (EVar "args"))) (EApp (EApp (EApp (EVar "determinedGoalInstance") (EFieldAccess (EVar "sx") "sxModule")) (EVar "iface")) (EVar "args")))) (DoExpr (EMatch (EVar "selected") (arm (PCon "Some" (PAs "row" (PCon "ImplRow" PWild (PVar "inst") (PVar "selectedIface") PWild PWild PWild PWild))) () (EBlock (DoLet false false (PVar "prerequisites") (EApp (EApp (EApp (EVar "methodReturnPrerequisites") (EFieldAccess (EVar "sx") "sxModule")) (EVar "args")) (EVar "row"))) (DoExpr (ERecordCreate "MethodReturnResolution" ((fa "mrrWanted" (EVar "wanted")) (fa "mrrOutcome" (EApp (EVar "Solved") (EApp (EApp (EApp (EApp (EVar "InstanceEvidence") (EApp (EVar "RequestInstanceId") (EApp (EVar "instRefSeq") (EVar "inst")))) (EVar "args")) (EVar "prerequisites")) (EApp (EApp (EApp (EVar "instanceSuperEvidence") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "selectedIface")) (EVar "args"))))) (fa "mrrSelectedRow" (EApp (EVar "Some") (EVar "row")))))))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "outcome") (EIf (EApp (EApp (EApp (EVar "exactReturnDefers") (EFieldAccess (EVar "sx") "sxModule")) (EVar "wanted")) (EVar "args")) (EApp (EApp (EVar "Deferred") (EVar "wanted")) (EApp (EVar "exactReturnBlockers") (EVar "args"))) (EApp (EApp (EVar "Insoluble") (EVar "wanted")) (EVar "MissingInstance")))) (DoExpr (ERecordCreate "MethodReturnResolution" ((fa "mrrWanted" (EVar "wanted")) (fa "mrrOutcome" (EVar "outcome")) (fa "mrrSelectedRow" (EVar "None")))))))))))
(DTypeSig false "exactReturnDefers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Wanted") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "exactReturnDefers" ((PVar "mctx") (PVar "wanted") (PVar "args")) (EBinOp "||" (EBinOp "||" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "wanted") "predicate") "predicateInterface") "irName") (ELit (LString "Num"))) (EApp (EVar "not") (EApp (EApp (EVar "builtinClassPresent") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "BNum")))) (EApp (EVar "not") (EApp (EVar "allConcreteHeads") (EVar "args")))) (EApp (EApp (EApp (EApp (EVar "goalDefersOpenWorld") (EVar "mctx")) (EFieldAccess (EVar "wanted") "scope")) (EFieldAccess (EFieldAccess (EVar "wanted") "predicate") "predicateInterface")) (EVar "args"))))
(DTypeSig false "exactReturnBlockers" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "SolverBlocker"))))
(DFunDef false "exactReturnBlockers" ((PVar "args")) (EApp (EApp (EMethodRef "map") (EVar "BlockingTypeVariable")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))
(DTypeSig false "methodReturnPrerequisites" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "PrerequisiteEvidence"))))))
(DFunDef false "methodReturnPrerequisites" ((PVar "mctx") (PVar "args") (PVar "row")) (EMatch (EApp (EApp (EApp (EVar "selectedRowReqMatch") (EVar "mctx")) (EVar "args")) (EVar "row")) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "reqs"))) () (EApp (EApp (EMethodRef "map") (EBinOp ">>" (EApp (EApp (EVar "reqToObligation") (EVar "mctx")) (EVar "subst")) (EVar "prerequisiteEvidence"))) (EVar "reqs"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "instanceSuperEvidence" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "SuperEvidence"))))))
(DFunDef false "instanceSuperEvidence" ((PVar "gctx") (PVar "iface") (PVar "args")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "superIface") (PVar "superArgs"))) (ERecordCreate "SuperEvidence" ((fa "superInterface" (EVar "superIface")) (fa "superArguments" (EApp (EApp (EVar "optionOr") (EListLit)) (EVar "superArgs"))))))) (EApp (EApp (EApp (EVar "directSuperGoals") (EVar "gctx")) (EVar "iface")) (EVar "args"))))
(DTypeSig false "prerequisiteEvidence" (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "PrerequisiteEvidence")))
(DFunDef false "prerequisiteEvidence" ((PTuple (PVar "iface") (PVar "args"))) (ERecordCreate "PrerequisiteEvidence" ((fa "prerequisiteInterface" (EVar "iface")) (fa "prerequisiteArguments" (EVar "args")))))
(DTypeSig true "methodReturnResolutionValid" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "MethodReturnRequest") (TyFun (TyCon "MethodReturnResolution") (TyCon "Bool")))))
(DFunDef false "methodReturnResolutionValid" ((PVar "mctx") (PVar "request") (PVar "resolution")) (EBinOp "&&" (EApp (EApp (EApp (EVar "methodReturnWantedMatches") (EVar "mctx")) (EVar "request")) (EFieldAccess (EVar "resolution") "mrrWanted")) (EMatch (ETuple (EFieldAccess (EVar "resolution") "mrrOutcome") (EFieldAccess (EVar "resolution") "mrrSelectedRow")) (arm (PTuple (PCon "Solved" (PCon "GivenEvidence" PWild)) (PCon "None")) () (EVar "True")) (arm (PTuple (PCon "Solved" (PCon "SuperclassEvidence" (PVar "parent") (PVar "path"))) (PCon "None")) () (EMatch (EApp (EApp (EApp (EVar "projectedGivenOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "parent")) (EVar "path")) (arm (PCon "Some" (PVar "g")) () (EApp (EApp (EApp (EVar "slotStates") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "resolution") "mrrWanted") "predicate") "predicateInterface")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "resolution") "mrrWanted") "predicate") "predicateArguments")) (EFieldAccess (EVar "g") "geSlot"))) (arm (PCon "None") () (EVar "False")))) (arm (PTuple (PCon "Solved" (PCon "InstanceEvidence" (PVar "identity") (PVar "args") (PVar "prerequisites") PWild)) (PCon "Some" (PVar "row"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "methodReturnInstanceMatches") (EVar "identity")) (EVar "row")) (EApp (EApp (EVar "monoVecSameGiven") (EVar "args")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "resolution") "mrrWanted") "predicate") "predicateArguments"))) (EApp (EApp (EVar "methodReturnPrerequisitesMatch") (EVar "prerequisites")) (EApp (EApp (EApp (EVar "methodReturnPrerequisites") (EVar "mctx")) (EVar "args")) (EVar "row"))))) (arm (PTuple (PCon "Deferred" (PVar "wanted") PWild) (PCon "None")) () (EApp (EApp (EVar "wantedMatches") (EVar "wanted")) (EFieldAccess (EVar "resolution") "mrrWanted"))) (arm (PTuple (PCon "Insoluble" (PVar "wanted") PWild) (PCon "None")) () (EApp (EApp (EVar "wantedMatches") (EVar "wanted")) (EFieldAccess (EVar "resolution") "mrrWanted"))) (arm PWild () (EVar "False")))))
(DTypeSig false "methodReturnWantedMatches" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "MethodReturnRequest") (TyFun (TyCon "Wanted") (TyCon "Bool")))))
(DFunDef false "methodReturnWantedMatches" ((PVar "mctx") (PVar "request") (PVar "wanted")) (EMatch (EApp (EApp (EVar "methodReturnWanted") (EVar "mctx")) (EVar "request")) (arm (PCon "Some" (PVar "carried")) () (EApp (EApp (EVar "wantedMatches") (EVar "carried")) (EVar "wanted"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "wantedMatches" (TyFun (TyCon "Wanted") (TyFun (TyCon "Wanted") (TyCon "Bool"))))
(DFunDef false "wantedMatches" ((PVar "left") (PVar "right")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "left") "id") (EFieldAccess (EVar "right") "id")) (EApp (EApp (EVar "sameTraceEvId") (EFieldAccess (EVar "left") "destination")) (EFieldAccess (EVar "right") "destination"))) (EBinOp "==" (EFieldAccess (EVar "left") "scope") (EFieldAccess (EVar "right") "scope"))) (EApp (EApp (EVar "sameIfaceDecl") (EFieldAccess (EFieldAccess (EVar "left") "predicate") "predicateInterface")) (EFieldAccess (EFieldAccess (EVar "right") "predicate") "predicateInterface"))) (EApp (EApp (EVar "monoVecSameGiven") (EFieldAccess (EFieldAccess (EVar "left") "predicate") "predicateArguments")) (EFieldAccess (EFieldAccess (EVar "right") "predicate") "predicateArguments"))))
(DTypeSig false "methodReturnInstanceMatches" (TyFun (TyCon "RequestInstanceId") (TyFun (TyCon "ImplRow") (TyCon "Bool"))))
(DFunDef false "methodReturnInstanceMatches" ((PCon "RequestInstanceId" (PVar "identity")) (PCon "ImplRow" PWild (PVar "inst") PWild PWild PWild PWild PWild)) (EBinOp "==" (EVar "identity") (EApp (EVar "instRefSeq") (EVar "inst"))))
(DTypeSig false "methodReturnPrerequisitesMatch" (TyFun (TyApp (TyCon "List") (TyCon "PrerequisiteEvidence")) (TyFun (TyApp (TyCon "List") (TyCon "PrerequisiteEvidence")) (TyCon "Bool"))))
(DFunDef false "methodReturnPrerequisitesMatch" ((PList) (PList)) (EVar "True"))
(DFunDef false "methodReturnPrerequisitesMatch" ((PCons (PVar "left") (PVar "ls")) (PCons (PVar "right") (PVar "rs"))) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "sameIfaceDecl") (EFieldAccess (EVar "left") "prerequisiteInterface")) (EFieldAccess (EVar "right") "prerequisiteInterface")) (EApp (EApp (EVar "monoVecSameGiven") (EFieldAccess (EVar "left") "prerequisiteArguments")) (EFieldAccess (EVar "right") "prerequisiteArguments"))) (EApp (EApp (EVar "methodReturnPrerequisitesMatch") (EVar "ls")) (EVar "rs"))))
(DFunDef false "methodReturnPrerequisitesMatch" (PWild PWild) (EVar "False"))
(DTypeSig true "improveByUniqueImpl" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "improveByUniqueImpl" ((PVar "dyn") (PVar "sigIds") (PVar "goals")) (EApp (EApp (EApp (EApp (EVar "improveHolding") (EVar "dyn")) (EVar "sigIds")) (EVar "sigIds")) (EVar "goals")))
(DTypeSig false "improveHolding" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit"))))))
(DFunDef false "improveHolding" ((PVar "dyn") (PVar "constantIds") (PVar "rigidIds") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "o") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "improveGoal") (EVar "dyn")) (EVar "constantIds")) (EVar "rigidIds")) (EVar "o")) (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EVar "o"))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "determineByUniqueInstance" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "determineByUniqueInstance" ((PVar "mctx") (PVar "rigidIds") (PVar "obls")) (EApp (EApp (EApp (EVar "determineHolding") (EVar "mctx")) (ERecordCreate "HeldVars" ((fa "hvConstant" (EVar "rigidIds")) (fa "hvRigid" (EVar "rigidIds"))))) (EVar "obls")))
(DTypeSig true "determineKeeping" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "determineKeeping" ((PVar "mctx") (PVar "keptIds") (PVar "obls")) (EApp (EApp (EApp (EVar "determineHolding") (EVar "mctx")) (ERecordCreate "HeldVars" ((fa "hvConstant" (EVar "keptIds")) (fa "hvRigid" (EVar "omEmpty"))))) (EVar "obls")))
(DTypeSig true "settleDeterminedReads" (TyFun (TyCon "DynCtx") (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "UObligation"))) (TyCon "Unit"))))))
(DFunDef false "settleDeterminedReads" ((PVar "dyn") (PVar "sigIds") (PVar "unownedIds") (PVar "goals")) (ELetGroup ((lgb "mctx" (clause () (EFieldAccess (EVar "dyn") "dcModule"))) (lgb "held" (clause (PWild) (EBinOp "+" (EApp (EVar "listLen") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldReadsHeld") "value")) (EApp (EVar "listLen") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef") "value"))))) (lgb "go" (clause (PWild) (EBlock (DoExpr (EApp (EApp (EVar "settleFieldReads") (EVar "mctx")) (EVar "False"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldReadsHeld") "value")) (EBlock (DoLet false false (PVar "before") (EApp (EVar "held") (ELit LUnit))) (DoLet false false (PVar "window") (EApp (EVar "goals") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "improveByUniqueImpl") (EVar "dyn")) (EApp (EVar "sigIds") (ELit LUnit))) (EVar "window"))) (DoExpr (EApp (EApp (EApp (EVar "determineSettlingReads") (EVar "dyn")) (EVar "unownedIds")) (EVar "window"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "held") (ELit LUnit)) (EVar "before")) (EApp (EApp (EApp (EVar "determineByUniqueInstance") (EVar "mctx")) (EApp (EVar "unownedIds") (ELit LUnit))) (EVar "window")) (ELit LUnit))) (DoExpr (EApp (EVar "resolveShapedJoins") (EVar "dyn"))) (DoExpr (EApp (EApp (EVar "settleFieldReads") (EVar "mctx")) (EVar "False"))) (DoExpr (EIf (EBinOp "<" (EApp (EVar "held") (ELit LUnit)) (EVar "before")) (EApp (EVar "go") (ELit LUnit)) (ELit LUnit)))) (ELit LUnit))))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig false "determineSettlingReads" (TyFun (TyCon "DynCtx") (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "determineSettlingReads" ((PVar "dyn") (PVar "unownedIds") (PVar "newestFirst")) (ELetGroup ((lgb "mctx" (clause () (EFieldAccess (EVar "dyn") "dcModule"))) (lgb "settleReady" (clause ((PVar "acc")) (EBlock (DoLet false false (PVar "reads") (EApp (EVar "settleReadyReads") (EVar "mctx"))) (DoExpr (EMatch (EApp (EVar "resolveClosedJoins") (EVar "dyn")) (arm (PList) () (EBinOp "++" (EVar "reads") (EVar "acc"))) (arm (PVar "joins") () (EApp (EVar "settleReady") (EBinOp "++" (EBinOp "++" (EVar "joins") (EVar "reads")) (EVar "acc"))))))))) (lgb "window" (clause () (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "newestFirst")))) (lgb "posed" (clause (PWild) (EBinOp "+" (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls"))))) (lgb "posedAtStart" (clause () (EApp (EVar "posed") (ELit LUnit)))) (lgb "go" (clause (PWild (PList)) (ELit LUnit)) (clause ((PVar "unowned") (PCons (PTuple PWild (PVar "o")) (PVar "rest"))) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "held") (ERecordCreate "HeldVars" ((fa "hvConstant" (EVar "unowned")) (fa "hvRigid" (EVar "unowned"))))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EApp (EVar "determineGoal") (EVar "mctx")) (EVar "held")) (EVar "window")) (EVar "o")) (EVar "args")) (EBlock (DoLet false false (PVar "reached") (EApp (EVar "settleReady") (EListLit))) (DoLet false false (PVar "woken") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "i")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "g")) (ETuple (EVar "i") (EVar "g")))) (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EFieldAccess (EVar "window") "gwByIndex"))))) (EApp (EVar "dedupI") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "goalsOnVar") (EVar "window"))) (EVar "reached"))))) (DoExpr (EApp (EApp (EApp (EVar "refileGoals") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "window")) (EVar "reached"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "posed") (ELit LUnit)) (EVar "posedAtStart")) (EApp (EApp (EVar "go") (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "unowned")))) (EVar "reached")) (EApp (EVar "unownedIds") (ELit LUnit)) (EVar "unowned"))) (EBinOp "++" (EVar "woken") (EVar "rest"))) (ELit LUnit)))) (EApp (EApp (EVar "go") (EVar "unowned")) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EApp (EVar "unownedIds") (ELit LUnit))) (EApp (EVar "reverseL") (EFieldAccess (EVar "window") "gwGoals")))))
(DData Private "HeldVars" () ((variant "HeldVars" (ConNamed (field "hvConstant" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "hvRigid" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig false "determineHolding" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeldVars") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "determineHolding" ((PVar "mctx") (PVar "held") (PVar "obls")) (EIf (EApp (EVar "isNonEmptyL") (EVar "obls")) (EApp (EApp (EApp (EApp (EVar "determineSweeps") (EVar "mctx")) (EVar "held")) (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "obls"))) (EBinOp "+" (EApp (EVar "listLen") (EVar "obls")) (ELit (LInt 1)))) (ELit LUnit)))
(DTypeSig false "determineSweeps" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeldVars") (TyFun (TyCon "GoalWindow") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "determineSweeps" ((PVar "mctx") (PVar "held") (PVar "window") (PVar "fuel")) (EIf (EBinOp "&&" (EBinOp ">" (EVar "fuel") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EApp (EVar "determineByUniqueInstanceGo") (EVar "mctx")) (EVar "held")) (EVar "window")) (EVar "False")) (EFieldAccess (EVar "window") "gwGoals"))) (EApp (EApp (EApp (EApp (EVar "determineSweeps") (EVar "mctx")) (EVar "held")) (EVar "window")) (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (ELit LUnit)))
(DTypeSig false "determineByUniqueInstanceGo" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeldVars") (TyFun (TyCon "GoalWindow") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "UObligation"))) (TyCon "Bool")))))))
(DFunDef false "determineByUniqueInstanceGo" ((PVar "mctx") (PVar "held") (PVar "window") (PVar "changed0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "changed") (PList)) (EVar "changed")) (clause ((PVar "changed") (PCons (PTuple PWild (PVar "o")) (PVar "rest"))) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "now") (EApp (EApp (EApp (EApp (EApp (EVar "determineGoal") (EVar "mctx")) (EVar "held")) (EVar "window")) (EVar "o")) (EVar "args"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "||" (EVar "now") (EVar "changed"))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EVar "changed0")) (EVar "xs0"))))
(DTypeSig false "determineGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeldVars") (TyFun (TyCon "GoalWindow") (TyFun (TyCon "UObligation") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))))
(DFunDef false "determineGoal" ((PVar "mctx") (PVar "held") (PVar "window") (PVar "o") (PVar "args")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "posedByLocalUses") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EApp (EApp (EApp (EApp (EApp (EVar "determineHeldGoal") (EVar "mctx")) (ERecordCreate "HeldVars" ((fa "hvConstant" (EApp (EApp (EApp (EVar "withDeclaredVars") (EVar "mctx")) (EFieldAccess (EVar "held") "hvConstant")) (EVar "args"))) (fa "hvRigid" (EApp (EApp (EApp (EVar "withDeclaredVars") (EVar "mctx")) (EFieldAccess (EVar "held") "hvRigid")) (EVar "args")))))) (EVar "window")) (EVar "o")) (EVar "args"))))
(DTypeSig false "withDeclaredVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "withDeclaredVars" ((PVar "mctx") (PVar "rigidIds") (PVar "args")) (EBlock (DoLet false false (PVar "declared") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterList") (ELam ((PVar "k")) (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "declared")))) (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))) (EVar "rigidIds")))))
(DTypeSig false "determineHeldGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeldVars") (TyFun (TyCon "GoalWindow") (TyFun (TyCon "UObligation") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))))
(DFunDef false "determineHeldGoal" ((PVar "mctx") (PVar "held") (PVar "window") (PVar "o") (PVar "args")) (EBinOp "||" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "commitSoleCandidate") (EVar "mctx")) (EVar "held")) (EListLit (EVar "window"))) (EVar "o")) (EVar "args")) (EApp (EApp (EApp (EVar "determinationCandidates") (EVar "mctx")) (EVar "window")) (EVar "args"))) (EApp (EApp (EApp (EApp (EApp (EVar "commitSoleGiven") (EVar "mctx")) (EVar "held")) (EVar "window")) (EVar "o")) (EVar "args"))))
(DTypeSig false "commitSoleGiven" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeldVars") (TyFun (TyCon "GoalWindow") (TyFun (TyCon "UObligation") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))))
(DFunDef false "commitSoleGiven" ((PVar "mctx") (PRec "HeldVars" ((rf "hvConstant" None) (rf "hvRigid" None)) false) (PVar "window") (PVar "o") (PVar "args")) (EIf (EBinOp "||" (EApp (EVar "monoVectorClosed") (EVar "args")) (EApp (EApp (EVar "goalVarsAllHeld") (EVar "hvConstant")) (EVar "args"))) (EVar "False") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EApp (EVar "ifaceVectorsAt") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")) (arm (PList) () (EVar "False")) (arm (PVar "vectors") () (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args"))) (DoLet false true (PVar "couldAnswer") (ELam ((PVar "vector")) (EApp (EApp (EApp (EApp (EApp (EVar "vectorUnifies") (EVar "mctx")) (EApp (EApp (EVar "withVarsOf") (EVar "vector")) (EVar "hvRigid"))) (EVar "args")) (EVar "vector")) (EApp (EVar "Ref") (EListLit))))) (DoLet false false (PVar "sole") (EMatch (EApp (EApp (EVar "filterList") (EVar "couldAnswer")) (EVar "vectors")) (arm (PCons (PVar "vector") (PVar "more")) ((GBool (EApp (EApp (EVar "allList") (EApp (EVar "walkMonosSame") (EVar "vector"))) (EVar "more")))) (EApp (EVar "Some") (EVar "vector"))) (arm PWild () (EVar "None")))) (DoExpr (EMatch (EVar "sole") (arm (PCon "Some" (PVar "vector")) ((GBool (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "goalIsProjection") (EVar "args")) (EVar "rows"))) (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "hvRigid")) (EVar "args")) (EVar "rows")))) (EApp (EApp (EVar "allList") (ELam ((PVar "cand")) (EApp (EApp (EApp (EApp (EVar "givesTypesOf") (EVar "mctx")) (EVar "args")) (EVar "vector")) (EApp (EVar "snd") (EVar "cand"))))) (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "omEmpty")) (EVar "args")) (EVar "rows")))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "commitHead") (EVar "mctx")) (EApp (EApp (EVar "withVarsOf") (EVar "vector")) (EVar "hvConstant"))) (EListLit (EVar "window"))) (EVar "o")) (EVar "args")) (ELam (PWild) (EVar "vector"))) (ELam (PWild) (ELit LUnit)))) (arm PWild () (EVar "False"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "givesTypesOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))) (TyCon "Bool"))))))
(DFunDef false "givesTypesOf" ((PVar "mctx") (PVar "args") (PVar "vector") (PVar "subst")) (EBlock (DoLet false false (PVar "reached") (EApp (EApp (EMethodRef "map") (EApp (EVar "cohApply") (EApp (EVar "Ref") (EVar "subst")))) (EVar "args"))) (DoLet false false (PVar "shared") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (DoLet false false (PVar "own") (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "i")) (EVar "shared"))))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "vector")))) (DoLet false false (PVar "held") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EBinOp "++" (EVar "own") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "reached"))))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "vectorUnifies") (EVar "mctx")) (EVar "held")) (EVar "reached")) (EVar "vector")) (EApp (EVar "Ref") (EListLit))))))
(DTypeSig false "commitSoleCandidate" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeldVars") (TyFun (TyApp (TyCon "List") (TyCon "GoalWindow")) (TyFun (TyCon "UObligation") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))) (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono")))))) (TyCon "Bool"))))))))
(DFunDef false "commitSoleCandidate" ((PVar "mctx") (PRec "HeldVars" ((rf "hvConstant" None) (rf "hvRigid" None)) false) (PVar "windows") (PVar "o") (PVar "args") (PVar "counted")) (EIf (EBinOp "||" (EApp (EVar "monoVectorClosed") (EVar "args")) (EApp (EApp (EVar "goalVarsAllHeld") (EVar "hvConstant")) (EVar "args"))) (EVar "False") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args"))) (DoLet false false (PVar "unifying") (EIf (EApp (EApp (EVar "goalIsProjection") (EVar "args")) (EVar "rows")) (EListLit) (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "hvRigid")) (EVar "args")) (EVar "rows")))) (DoExpr (EMatch (EApp (EVar "counted") (EVar "unifying")) (arm (PList (PTuple (PVar "row") PWild)) ((GBool (EBinOp "&&" (EApp (EApp (EApp (EApp (EVar "rowBindsNone") (EVar "mctx")) (EVar "hvConstant")) (EVar "args")) (EVar "row")) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "givenRulesOut") (EVar "mctx")) (EVar "hvRigid")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")) (EVar "row")))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "commitHead") (EVar "mctx")) (EVar "hvConstant")) (EVar "windows")) (EVar "o")) (EVar "args")) (ELam (PWild) (EApp (EApp (EVar "freshRowHeads") (EVar "mctx")) (EVar "row")))) (ELam (PWild) (EApp (EApp (EApp (EVar "fileDeterminedRow") (EVar "mctx")) (EVar "row")) (EVar "args"))))) (arm PWild () (EVar "False"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "commitHead" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "GoalWindow")) (TyFun (TyCon "UObligation") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "Mono"))) (TyFun (TyFun (TyCon "Unit") (TyCon "Unit")) (TyCon "Bool")))))))))
(DFunDef false "commitHead" ((PVar "mctx") (PVar "constantIds") (PVar "windows") (PVar "o") (PVar "args") (PVar "head") (PVar "committed")) (EBlock (DoLet false false (PVar "cells") (EApp (EVar "distinctCells") (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args")))) (DoLet false false (PVar "sizeBefore") (EApp (EVar "monoSizes") (EVar "args"))) (DoExpr (EApp (EApp (EVar "enterLevel") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "types") (EApp (EApp (EApp (EVar "atDepthOf") (EVar "mctx")) (EVar "args")) (EVar "head"))) (DoExpr (EApp (EApp (EVar "exitLevel") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "commitImprovement") (EApp (EVar "dynFor") (EApp (EApp (EVar "mctxAt") (EFieldAccess (EVar "o") "loc")) (EVar "mctx")))) (EVar "constantIds")) (EApp (EApp (EVar "zip") (EVar "args")) (EVar "types")))) (DoExpr (EApp (EVar "committed") (ELit LUnit))) (DoLet false false (PVar "nowIds") (EApp (EVar "dedupI") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (DoLet false false (PVar "bound") (EApp (EApp (EMethodRef "filterMap") (EVar "variableBecame")) (EVar "cells"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "window")) (EApp (EApp (EVar "fileUnderBound") (EVar "window")) (EVar "bound")))) (EVar "windows"))) (DoExpr (EBinOp "||" (EBinOp "/=" (EApp (EVar "monoSizes") (EVar "args")) (EVar "sizeBefore")) (EBinOp "/=" (EApp (EVar "listLen") (EVar "nowIds")) (EApp (EVar "listLen") (EVar "cells")))))))
(DTypeSig true "determinePrerequisite" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "GoalWindow")) (TyFun (TyFun (TyCon "Unit") (TyCon "Bool")) (TyFun (TyCon "UObligation") (TyCon "Bool")))))))
(DFunDef false "determinePrerequisite" ((PVar "mctx") (PVar "rigidIds") (PVar "windows") (PVar "ends") (PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "ids") (EApp (EVar "dedupI") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (DoLet false false (PVar "held") (EApp (EApp (EApp (EVar "withDeclaredVars") (EVar "mctx")) (EVar "rigidIds")) (EVar "args"))) (DoLet false true (PVar "settles") (ELam ((PTuple PWild (PVar "subst"))) (EBlock (DoLet false false (PVar "bound") (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EVar "isSome") (EApp (EApp (EVar "lookupAssocI") (EVar "i")) (EVar "subst"))))) (EVar "ids"))) (DoExpr (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "bound")) (EBinOp "&&" (EApp (EApp (EApp (EApp (EApp (EVar "siblingsStayReachable") (EVar "mctx")) (EVar "held")) (EVar "windows")) (EVar "bound")) (EVar "subst")) (EApp (EVar "ends") (ELit LUnit)))))))) (DoExpr (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "posedByLocalUses") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "ids"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "commitSoleCandidate") (EVar "mctx")) (ERecordCreate "HeldVars" ((fa "hvConstant" (EVar "held")) (fa "hvRigid" (EVar "held"))))) (EVar "windows")) (EVar "o")) (EVar "args")) (ELam ((PVar "unifying")) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "cand")) (EApp (EApp (EVar "rowCountsFor") (EVar "args")) (EApp (EVar "fst") (EVar "cand"))))) (EVar "unifying")) (arm (PList (PVar "cand")) ((GBool (EApp (EVar "settles") (EVar "cand")))) (EListLit (EVar "cand"))) (arm PWild () (EListLit)))))))))
(DTypeSig false "siblingsStayReachable" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "GoalWindow")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))) (TyCon "Bool")))))))
(DFunDef false "siblingsStayReachable" ((PVar "mctx") (PVar "rigidIds") (PVar "windows") (PVar "bound") (PVar "subst")) (EBlock (DoLet false false (PVar "scratch") (EApp (EVar "Ref") (EVar "subst"))) (DoLet false true (PVar "stillReachable") (ELam ((PVar "s")) (ELam ((PVar "after")) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "after")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "s") "pred") "iface")) (EVar "after")))) (EApp (EApp (EApp (EApp (EApp (EVar "givenReachable") (EVar "mctx")) (EVar "rigidIds")) (EFieldAccess (EFieldAccess (EVar "s") "pred") "iface")) (EVar "after")) (EFieldAccess (EVar "s") "uoScope")))))) (DoLet false true (PVar "reachable") (ELam ((PVar "s")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "s"))) (DoExpr (EBinOp "||" (EApp (EApp (EVar "anyList") (EApp (EVar "rowHeadMatches") (EVar "args"))) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "s") "pred") "iface")) (EVar "args"))) (EApp (EApp (EVar "stillReachable") (EVar "s")) (EApp (EApp (EMethodRef "map") (EApp (EVar "cohApply") (EVar "scratch"))) (EVar "args")))))))) (DoLet false true (PVar "staysReachable") (ELam ((PVar "window")) (EApp (EApp (EVar "allList") (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "option") (EVar "True")) (EVar "reachable")) (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EFieldAccess (EVar "window") "gwByIndex"))))) (EApp (EVar "dedupI") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "goalsFiledUnder") (EFieldAccess (EFieldAccess (EVar "window") "gwPredsByVar") "value"))) (EVar "bound")))))) (DoExpr (EApp (EApp (EVar "allList") (EVar "staysReachable")) (EVar "windows")))))
(DTypeSig false "rowBindsNone" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyCon "Bool"))))))
(DFunDef false "rowBindsNone" ((PVar "mctx") (PVar "constantIds") (PVar "args") (PVar "row")) (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EVar "headsUnifier") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "constantIds")) (EVar "args")) (EApp (EApp (EVar "freshRowHeads") (EVar "mctx")) (EVar "row")))))
(DTypeSig true "givenRulesOut" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyFun (TyCon "ImplRow") (TyCon "Bool"))))))))
(DFunDef false "givenRulesOut" ((PVar "mctx") (PVar "rigidIds") (PVar "iface") (PVar "args") (PVar "scope") (PVar "row")) (EBlock (DoLet false true (PVar "outside") (ELam ((PVar "vector")) (EBlock (DoLet false false (PVar "held") (EApp (EApp (EVar "withVarsOf") (EVar "vector")) (EVar "rigidIds"))) (DoExpr (EBinOp "&&" (EApp (EApp (EApp (EApp (EApp (EVar "vectorUnifies") (EVar "mctx")) (EVar "held")) (EVar "args")) (EVar "vector")) (EApp (EVar "Ref") (EListLit))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "option") (EVar "True")) (EApp (EApp (EApp (EApp (EVar "vectorUnifies") (EVar "mctx")) (EVar "held")) (EVar "args")) (EVar "vector"))) (EApp (EApp (EApp (EApp (EVar "headsUnifier") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "held")) (EVar "args")) (EApp (EApp (EVar "freshRowHeads") (EVar "mctx")) (EVar "row")))))))))) (DoExpr (EApp (EApp (EVar "anyList") (EVar "outside")) (EApp (EApp (EApp (EApp (EVar "ifaceVectorsAt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope"))))))
(DTypeSig true "givenReachable" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyCon "Bool")))))))
(DFunDef false "givenReachable" ((PVar "mctx") (PVar "rigidIds") (PVar "iface") (PVar "args") (PVar "scope")) (EApp (EApp (EVar "anyList") (ELam ((PVar "vector")) (EApp (EApp (EApp (EApp (EApp (EVar "vectorUnifies") (EVar "mctx")) (EApp (EApp (EVar "withVarsOf") (EVar "vector")) (EVar "rigidIds"))) (EVar "args")) (EVar "vector")) (EApp (EVar "Ref") (EListLit))))) (EApp (EApp (EApp (EApp (EVar "ifaceVectorsAt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope"))))
(DTypeSig false "withVarsOf" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "withVarsOf" ((PVar "vector") (PVar "rigidIds")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "vector")))) (EVar "rigidIds")))
(DTypeSig false "vectorUnifies" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono")))) (TyCon "Bool")))))))
(DFunDef false "vectorUnifies" ((PVar "mctx") (PVar "held") (PVar "args") (PVar "vector") (PVar "scratch")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "listLen") (EVar "vector")) (EApp (EVar "listLen") (EVar "args"))) (EApp (EApp (EVar "cohOverlapGo") (EVar "scratch")) (EApp (EApp (EApp (EVar "rigidSigPairs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "held")) (EApp (EApp (EVar "zip") (EVar "args")) (EVar "vector"))))))
(DTypeSig true "fileDeterminedRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplRow") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))
(DFunDef false "fileDeterminedRow" ((PVar "_mctx") PWild (PList)) (ELit LUnit))
(DFunDef false "fileDeterminedRow" ((PVar "mctx") (PVar "row") (PCons (PVar "first") (PVar "rest"))) (EMatch (EApp (EVar "normalize") (EVar "first")) (arm (PCon "TVar" (PVar "cell")) () (EBlock (DoLet false false (PVar "table") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "determinedRowsRef") "value")) (DoLet false false (PVar "filed") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "table")))) (DoLet false false (PVar "entry") (ETuple (EVar "row") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EBinOp "::" (EVar "first") (EVar "rest"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "determinedRowsRef")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "tyvarId") (EVar "cell"))) (EBinOp "::" (EVar "entry") (EVar "filed"))) (EVar "table")))))) (arm PWild () (ELit LUnit))))
(DTypeSig true "refileDeterminedRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "refileDeterminedRows" ((PVar "mctx") PWild) (EBlock (DoLet false false (PVar "table") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "determinedRowsRef") "value")) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "IdMap.isEmpty") (EVar "table"))) (EBlock (DoLet false false (PVar "entries") (EApp (EVar "reverseL") (EApp (EApp (EDictApp "flatMap") (EVar "identity")) (EApp (EVar "IdMap.values") (EVar "table"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "determinedRowsRef")) (EVar "Map.empty"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "entry")) (EApp (EApp (EApp (EVar "fileDeterminedRow") (EVar "mctx")) (EApp (EVar "fst") (EVar "entry"))) (EApp (EVar "snd") (EVar "entry"))))) (ELit LUnit)) (EVar "entries")))) (ELit LUnit)))))
(DTypeSig true "goalVarsAllHeld" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "goalVarsAllHeld" ((PVar "rigidIds") (PVar "args")) (EApp (EApp (EVar "allList") (ELam ((PVar "c")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EApp (EVar "tyvarId") (EVar "c")))) (EVar "rigidIds")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args"))))
(DTypeSig true "determinationCandidates" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalWindow") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))) (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))))))))
(DFunDef false "determinationCandidates" ((PVar "mctx") (PVar "window") (PVar "args") (PVar "unifying")) (EApp (EApp (EVar "filterList") (ELam ((PVar "cand")) (EBinOp "&&" (EApp (EApp (EVar "rowCountsFor") (EVar "args")) (EApp (EVar "fst") (EVar "cand"))) (EApp (EApp (EApp (EVar "siblingsStaySatisfiable") (EVar "mctx")) (EVar "window")) (EApp (EVar "snd") (EVar "cand")))))) (EVar "unifying")))
(DTypeSig true "goalWindowOf" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "GoalWindow"))))
(DFunDef false "goalWindowOf" ((PVar "gctx") (PVar "obls")) (EBlock (DoLet false false (PVar "constraining") (EIf (EApp (EApp (EVar "builtinClassPresent") (EVar "gctx")) (EVar "BNum")) (EVar "obls") (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EBinOp "/=" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName") (ELit (LString "Num"))))) (EVar "obls")))) (DoLet false false (PVar "posed") (EApp (EVar "indexed") (EApp (EApp (EVar "distinctOpenGoals") (EVar "gctx")) (EVar "constraining")))) (DoLet false false (PVar "goals") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "i") (PTuple (PVar "o") PWild))) (ETuple (EVar "i") (EVar "o")))) (EVar "posed"))) (DoLet false false (PVar "byVar") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PTuple (PVar "i") (PVar "o"))) (EApp (EApp (EApp (EApp (EVar "fileGoal") (EVar "gctx")) (EVar "i")) (EVar "o")) (EVar "m")))) (EVar "Map.empty")) (EVar "goals"))) (DoExpr (ERecordCreate "GoalWindow" ((fa "gwGoals" (EVar "goals")) (fa "gwByIndex" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PTuple (PVar "i") (PVar "o"))) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "i")) (EVar "o")) (EVar "m")))) (EVar "Map.empty")) (EVar "goals"))) (fa "gwByVar" (EApp (EVar "Ref") (EVar "byVar"))) (fa "gwPredsByVar" (EApp (EVar "Ref") (EIf (EApp (EApp (EVar "allList") (ELam ((PTuple PWild (PTuple PWild (PVar "isNew")))) (EVar "isNew"))) (EVar "posed")) (EVar "byVar") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PTuple (PVar "i") (PTuple (PVar "o") (PVar "isNew")))) (EIf (EVar "isNew") (EApp (EApp (EApp (EApp (EVar "fileGoal") (EVar "gctx")) (EVar "i")) (EVar "o")) (EVar "m")) (EVar "m")))) (EVar "Map.empty")) (EVar "posed"))))))))))
(DTypeSig false "distinctOpenGoals" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "Bool"))))))
(DFunDef false "distinctOpenGoals" ((PVar "gctx") (PVar "obls")) (ELetGroup ((lgb "go" (clause (PWild PWild (PList)) (EListLit)) (clause ((PVar "seen") (PVar "shapes") (PCons (PVar "o") (PVar "rest"))) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o"))) (DoExpr (EMatch (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args")) (arm (PList) () (EApp (EApp (EApp (EVar "go") (EVar "seen")) (EVar "shapes")) (EVar "rest"))) (arm (PVar "ids") ((GBool (EApp (EApp (EVar "posedByLocalUses") (EVar "gctx")) (EVar "ids")))) (EApp (EApp (EApp (EVar "go") (EVar "seen")) (EVar "shapes")) (EVar "rest"))) (arm (PVar "ids") () (EBlock (DoLet false false (PVar "shape") (ETuple (EVar "ids") (EApp (EVar "monoSizes") (EVar "args")) (EApp (EApp (EVar "predicateHeads") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")))) (DoLet false false (PVar "indices") (EApp (EVar "openIndexIds") (EVar "args"))) (DoLet false false (PVar "key") (ETuple (EVar "shape") (EVar "indices"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "posing") (EVar "o")) (EVar "args")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "Map.get") (EVar "key")) (EVar "seen")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "go") (EVar "seen")) (EVar "shapes")) (EVar "rest"))) (arm (PCon "Some" (PTuple (PVar "alike") (PVar "isNew"))) () (EBlock (DoLet false false (PVar "seen2") (EApp (EApp (EApp (EVar "Map.insert") (EVar "key")) (EVar "alike")) (EVar "seen"))) (DoExpr (EIf (EBinOp "==" (EVar "indices") (ETuple (EListLit) (EListLit))) (EBinOp "::" (ETuple (EVar "o") (EVar "isNew")) (EApp (EApp (EApp (EVar "go") (EVar "seen2")) (EVar "shapes")) (EVar "rest"))) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "Map.get") (EVar "shape")) (EVar "shapes")))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "sameButIndices") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args"))) (EVar "others")) (EBinOp "::" (ETuple (EVar "o") (EVar "False")) (EApp (EApp (EApp (EVar "go") (EVar "seen2")) (EVar "shapes")) (EVar "rest"))) (EBlock (DoLet false false (PVar "shapes2") (EApp (EApp (EApp (EVar "Map.insert") (EVar "shape")) (EBinOp "::" (ETuple (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") (EVar "args")) (EVar "others"))) (EVar "shapes"))) (DoExpr (EBinOp "::" (ETuple (EVar "o") (EVar "True")) (EApp (EApp (EApp (EVar "go") (EVar "seen2")) (EVar "shapes2")) (EVar "rest")))))))))))))))))))))) (EApp (EApp (EApp (EVar "go") (EVar "Map.empty")) (EVar "Map.empty")) (EVar "obls"))))
(DTypeSig false "openIndexIds" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "openIndexIds" ((PVar "args")) (ETuple (EApp (EVar "IdMap.keys") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "effectCells") (EVar "t")) (EVar "acc")))) (EVar "IdMap.empty")) (EVar "args"))) (EApp (EVar "IdMap.keys") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EVar "acc")))) (EVar "IdMap.empty")) (EVar "args")))))
(DTypeSig false "sameButIndices" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "Bool")))))
(DFunDef false "sameButIndices" ((PVar "iface") (PVar "args") (PTuple (PVar "otherIface") (PVar "others"))) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "sameIfaceDecl") (EVar "iface")) (EVar "otherIface")) (EBinOp "==" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EVar "others")))) (EApp (EApp (EVar "allList") (ELam ((PTuple (PVar "a") (PVar "b"))) (EApp (EApp (EVar "cohEqMono") (EVar "a")) (EVar "b")))) (EApp (EApp (EVar "zip") (EVar "args")) (EVar "others")))))
(DTypeSig false "predicateHeads" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "predicateHeads" ((PVar "iface") (PVar "args")) (EBinOp "::" (EFieldAccess (EVar "iface") "irName") (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "headTyconNameMono") (EVar "a"))))) (EVar "args"))))
(DData Private "PosedPredicate" () ((variant "PosedPredicate" (ConPos (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyApp (TyCon "Map") (TyCon "ScopeId")) (TyCon "Unit"))))) ())
(DTypeSig false "posing" (TyFun (TyCon "UObligation") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "PosedPredicate")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "PosedPredicate")) (TyCon "Bool")))))))
(DFunDef false "posing" ((PVar "o") (PVar "args") (PVar "posed")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Some") (ETuple (EListLit (EApp (EApp (EApp (EVar "PosedPredicate") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EApp (EApp (EApp (EVar "IdMap.insert") (EFieldAccess (EVar "o") "uoScope")) (ELit LUnit)) (EVar "Map.empty")))) (EVar "True")))) (clause ((PCons (PAs "p" (PCon "PosedPredicate" (PVar "iface") (PVar "pArgs") (PVar "scopes"))) (PVar "rest"))) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "walkGoalSame") (EVar "iface")) (EVar "pArgs")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args"))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "others") (PVar "isNew"))) (ETuple (EBinOp "::" (EVar "p") (EVar "others")) (EVar "isNew")))) (EApp (EVar "go") (EVar "rest"))) (EIf (EApp (EApp (EVar "IdMap.has") (EFieldAccess (EVar "o") "uoScope")) (EVar "scopes")) (EVar "None") (EIf (EVar "otherwise") (EApp (EVar "Some") (ETuple (EBinOp "::" (EApp (EApp (EApp (EVar "PosedPredicate") (EVar "iface")) (EVar "pArgs")) (EApp (EApp (EApp (EVar "IdMap.insert") (EFieldAccess (EVar "o") "uoScope")) (ELit LUnit)) (EVar "scopes"))) (EVar "rest")) (EVar "False"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "posed"))))
(DTypeSig false "fileGoal" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Int") (TyFun (TyCon "UObligation") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))))
(DFunDef false "fileGoal" ((PVar "gctx") (PVar "i") (PVar "o") (PVar "byVar")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "id")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "i")) (ELit LUnit)) (EApp (EApp (EVar "optionOr") (EVar "IdMap.empty")) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "m"))))) (EVar "m")))) (EVar "byVar")) (EApp (EVar "dedupI") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o"))))))
(DTypeSig true "goalsOnVar" (TyFun (TyCon "GoalWindow") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "goalsOnVar" ((PVar "window") (PVar "id")) (EApp (EApp (EVar "goalsFiledUnder") (EFieldAccess (EFieldAccess (EVar "window") "gwByVar") "value")) (EVar "id")))
(DTypeSig false "variableBecame" (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Tyvar"))) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "variableBecame" ((PTuple (PVar "id") (PVar "cell"))) (EMatch (EFieldAccess (EVar "cell") "value") (arm (PCon "Unbound" PWild PWild) () (EVar "None")) (arm (PCon "Link" PWild) () (EApp (EVar "Some") (ETuple (EVar "id") (EApp (EVar "dedupI") (EApp (EVar "monoUnboundIds") (EApp (EVar "TVar") (EVar "cell")))))))))
(DTypeSig false "fileUnderBound" (TyFun (TyCon "GoalWindow") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))) (TyCon "Unit"))))
(DFunDef false "fileUnderBound" (PWild (PList)) (ELit LUnit))
(DFunDef false "fileUnderBound" ((PVar "window") (PVar "bound")) (EBlock (DoLet false true (PVar "under") (ELam ((PVar "table")) (ELam ((PTuple (PVar "id") (PVar "ids"))) (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "table")) (arm (PCon "None") () (EVar "table")) (arm (PCon "Some" (PVar "goals")) () (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "fileGoalsAt") (EVar "goals"))) (EVar "table")) (EVar "ids"))))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "window") "gwByVar")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "under")) (EFieldAccess (EFieldAccess (EVar "window") "gwByVar") "value")) (EVar "bound")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "window") "gwPredsByVar")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "under")) (EFieldAccess (EFieldAccess (EVar "window") "gwPredsByVar") "value")) (EVar "bound"))))))
(DTypeSig false "fileGoalsAt" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "fileGoalsAt" ((PVar "goals") (PVar "table") (PVar "id")) (EBlock (DoLet false false (PVar "there") (EApp (EApp (EVar "optionOr") (EVar "IdMap.empty")) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "table")))) (DoExpr (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (EApp (EApp (EVar "IdMap.union") (EVar "there")) (EVar "goals"))) (EVar "table")))))
(DTypeSig false "refileGoals" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "GoalWindow") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "refileGoals" (PWild PWild (PList)) (ELit LUnit))
(DFunDef false "refileGoals" ((PVar "gctx") (PVar "window") (PVar "boundIds")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "refileIn") (EVar "gctx")) (EVar "window")) (EVar "boundIds")) (EFieldAccess (EVar "window") "gwByVar"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "refileIn") (EVar "gctx")) (EVar "window")) (EVar "boundIds")) (EFieldAccess (EVar "window") "gwPredsByVar")))))
(DTypeSig false "refileIn" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "GoalWindow") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (TyCon "Unit"))))))
(DFunDef false "refileIn" ((PVar "gctx") (PVar "window") (PVar "boundIds") (PVar "table")) (EApp (EApp (EVar "$setRef") (EVar "table")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "i")) (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EFieldAccess (EVar "window") "gwByIndex")) (arm (PCon "Some" (PVar "g")) () (EApp (EApp (EApp (EApp (EVar "fileGoal") (EVar "gctx")) (EVar "i")) (EVar "g")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))) (EFieldAccess (EVar "table") "value")) (EApp (EVar "dedupI") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "goalsFiledUnder") (EFieldAccess (EVar "table") "value"))) (EVar "boundIds"))))))
(DTypeSig false "goalsFiledUnder" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "goalsFiledUnder" ((PVar "byVar") (PVar "id")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "IdMap.keys")) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "byVar"))))
(DTypeSig false "rowHeadSubstRigid" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono")))))))))
(DFunDef false "rowHeadSubstRigid" ((PVar "mctx") (PVar "rigidIds") (PVar "args") (PVar "row")) (EBlock (DoLet false false (PVar "heads") (EApp (EApp (EVar "freshRowHeads") (EVar "mctx")) (EVar "row"))) (DoLet false false (PVar "scratch") (EApp (EVar "Ref") (EListLit))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "listLen") (EVar "heads")) (EApp (EVar "listLen") (EVar "args"))) (EApp (EApp (EVar "cohOverlapGo") (EVar "scratch")) (EApp (EApp (EApp (EVar "rigidSigPairs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "rigidIds")) (EApp (EApp (EVar "zip") (EVar "args")) (EVar "heads"))))) (EApp (EVar "Some") (EUnOp "!" (EVar "scratch"))) (EVar "None")))))
(DTypeSig false "siblingsStaySatisfiable" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalWindow") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))) (TyCon "Bool")))))
(DFunDef false "siblingsStaySatisfiable" ((PVar "mctx") (PVar "window") (PVar "subst")) (EBlock (DoLet false false (PVar "scratch") (EApp (EVar "Ref") (EVar "subst"))) (DoLet false false (PVar "bound") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "id") (PVar "m"))) (EIf (EApp (EVar "monoVectorClosed") (EListLit (EApp (EApp (EVar "cohApply") (EVar "scratch")) (EVar "m")))) (EApp (EVar "Some") (EVar "id")) (EVar "None")))) (EVar "subst"))) (DoExpr (EApp (EApp (EVar "allList") (ELam ((PVar "i")) (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EFieldAccess (EVar "window") "gwByIndex")) (arm (PCon "Some" (PVar "s")) () (EApp (EApp (EApp (EApp (EVar "siblingStaysSatisfiable") (EVar "mctx")) (EVar "scratch")) (EVar "bound")) (EVar "s"))) (arm (PCon "None") () (EVar "True"))))) (EApp (EVar "dedupI") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "goalsFiledUnder") (EFieldAccess (EFieldAccess (EVar "window") "gwPredsByVar") "value"))) (EVar "bound")))))))
(DTypeSig false "siblingStaysSatisfiable" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono")))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "UObligation") (TyCon "Bool"))))))
(DFunDef false "siblingStaysSatisfiable" ((PVar "mctx") (PVar "scratch") (PVar "bound") (PVar "s")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "s")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "i")) (EApp (EApp (EDictApp "elem") (EVar "i")) (EVar "bound")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EVar "True") (EBlock (DoLet false false (PVar "after") (EApp (EApp (EMethodRef "map") (EApp (EVar "cohApply") (EVar "scratch"))) (EVar "args"))) (DoLet false true (PVar "reached") (ELam ((PVar "row")) (EBinOp "||" (EBinOp ">" (EApp (EVar "listLen") (EApp (EVar "ieRowTys") (EVar "row"))) (EApp (EVar "listLen") (EVar "after"))) (EBinOp "&&" (EApp (EApp (EVar "rowTakesGoal") (EVar "after")) (EVar "row")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EVar "uncurry") (EVar "rowsApart"))) (EApp (EApp (EVar "repeatedGoalPairs") (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "after")))))))) (DoExpr (EBinOp "||" (EApp (EVar "not") (EApp (EVar "monoVectorClosed") (EVar "after"))) (EApp (EApp (EVar "anyList") (EVar "reached")) (EApp (EApp (EApp (EVar "improvementPool") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "s") "pred") "iface")) (EVar "after"))))))))))
(DTypeSig false "rowsApart" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "rowsApart" ((PVar "a") (PVar "b")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "a")) (EApp (EVar "normalize") (EVar "b"))) (arm (PTuple (PCon "TFun" (PVar "a1") (PVar "row1") (PVar "b1")) (PCon "TFun" (PVar "a2") (PVar "row2") (PVar "b2"))) () (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "lacksLabel") (EVar "row1")) (EVar "row2")) (EApp (EApp (EVar "lacksLabel") (EVar "row2")) (EVar "row1"))) (EApp (EApp (EVar "rowsApart") (EVar "a1")) (EVar "a2"))) (EApp (EApp (EVar "rowsApart") (EVar "b1")) (EVar "b2")))) (arm (PTuple (PCon "TApp" (PVar "a1") (PVar "b1")) (PCon "TApp" (PVar "a2") (PVar "b2"))) () (EBinOp "||" (EApp (EApp (EVar "rowsApart") (EVar "a1")) (EVar "a2")) (EApp (EApp (EVar "rowsApart") (EVar "b1")) (EVar "b2")))) (arm (PTuple (PCon "TEff" (PVar "row1")) (PCon "TEff" (PVar "row2"))) () (EBinOp "||" (EApp (EApp (EVar "lacksLabel") (EVar "row1")) (EVar "row2")) (EApp (EApp (EVar "lacksLabel") (EVar "row2")) (EVar "row1")))) (arm (PTuple (PCon "TQual" (PVar "a1") PWild) (PVar "b1")) () (EApp (EApp (EVar "rowsApart") (EVar "a1")) (EVar "b1"))) (arm (PTuple (PVar "a1") (PCon "TQual" (PVar "b1") PWild)) () (EApp (EApp (EVar "rowsApart") (EVar "a1")) (EVar "b1"))) (arm PWild () (EVar "False"))))
(DTypeSig false "lacksLabel" (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Bool"))))
(DFunDef false "lacksLabel" ((PVar "row") (PVar "other")) (EMatch (EApp (EVar "rowFlat") (EVar "row")) (arm (PTuple (PVar "atoms") (PList)) () (EApp (EApp (EVar "anyList") (ELam ((PVar "atom")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "own")) (EBinOp "==" (EApp (EVar "labelKey") (EApp (EVar "atomLabelOf") (EVar "own"))) (EApp (EVar "labelKey") (EApp (EVar "atomLabelOf") (EVar "atom")))))) (EVar "atoms"))))) (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "other"))))) (arm PWild () (EVar "False"))))
(DTypeSig true "posedByLocalUses" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "posedByLocalUses" ((PVar "gctx") (PVar "ids")) (EBlock (DoLet false false (PVar "quantified") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "localAbs") "lasQuantified") "value")) (DoExpr (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "quantified")))) (EVar "ids")))))
(DTypeSig false "improveGoal" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "UObligation") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))))
(DFunDef false "improveGoal" ((PVar "dyn") (PVar "constantIds") (PVar "rigidIds") (PVar "o") (PVar "args")) (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "args")) (EApp (EVar "monoVectorClosed") (EVar "args"))) (ELit LUnit) (EIf (EApp (EApp (EVar "posedByLocalUses") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (ELit LUnit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "improvementPool") (EFieldAccess (EVar "dyn") "dcModule")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args"))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "rowHeadMatchesByBinding") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "args"))) (EVar "rows")) (arm (PList (PVar "row")) () (EMatch (EApp (EApp (EVar "repeatedGoalPairs") (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "args")) (arm (PList) () (ELit LUnit)) (arm (PVar "pairs") () (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "listLen") (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "rowHeadUnifies") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "args"))) (EVar "rows"))) (ELit (LInt 1))) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "givenRulesOut") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "rigidIds")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope")) (EVar "row")))) (EApp (EApp (EApp (EVar "commitImprovement") (ERecordUpdate (EVar "dyn") ((fa "dcModule" (EApp (EApp (EVar "mctxAt") (EFieldAccess (EVar "o") "loc")) (EFieldAccess (EVar "dyn") "dcModule")))))) (EVar "constantIds")) (EVar "pairs")) (ELit LUnit))))) (arm PWild () (ELit LUnit))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "commitImprovement" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "Mono"))) (TyCon "Unit")))))
(DFunDef false "commitImprovement" ((PVar "dyn") (PVar "sigIds") (PVar "pairs")) (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "p")) (EBinOp "++" (EApp (EVar "monoVarCells") (EApp (EVar "fst") (EVar "p"))) (EApp (EVar "monoVarCells") (EApp (EVar "snd") (EVar "p")))))) (EVar "pairs"))) (DoLet false false (PVar "sigCells") (EApp (EApp (EVar "sigCellsOf") (EVar "sigIds")) (EVar "cells"))) (DoLet false false (PVar "scratch") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "rigidPairs") (EApp (EApp (EApp (EVar "rigidSigPairs") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EVar "sigIds")) (EVar "pairs"))) (DoLet false false (PVar "cellsById") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (ETuple (EApp (EVar "tyvarId") (EVar "c")) (EVar "c")))) (EVar "cells"))) (DoExpr (EIf (EApp (EApp (EVar "cohOverlapGo") (EVar "scratch")) (EVar "rigidPairs")) (EApp (EApp (EDictApp "each") (ELam ((PVar "binding")) (EMatch (EApp (EApp (EVar "lookupAssocI") (EApp (EVar "fst") (EVar "binding"))) (EVar "cellsById")) (arm (PCon "Some" (PVar "cell")) () (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EApp (EVar "TVar") (EVar "cell"))) (EApp (EApp (EVar "unrigidSig") (EVar "sigCells")) (EApp (EVar "snd") (EVar "binding"))))) (arm (PCon "None") () (ELit LUnit))))) (EApp (EVar "reverse") (EUnOp "!" (EVar "scratch")))) (ELit LUnit)))))
(DTypeSig true "improvementPool" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "ImplRow"))))))
(DFunDef false "improvementPool" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "env") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef") "value")) (DoExpr (EMatch (EApp (EVar "goalHeadCon") (EVar "args")) (arm (PCon "Some" (PVar "hk")) () (EBinOp "++" (EApp (EApp (EApp (EVar "ieIfaceHeadRows") (EVar "env")) (EApp (EVar "Some") (EVar "hk"))) (EVar "iface")) (EApp (EApp (EApp (EVar "ieIfaceHeadRows") (EVar "env")) (EVar "None")) (EVar "iface")))) (arm (PCon "None") () (EIf (EBinOp ">" (EApp (EVar "listLen") (EVar "args")) (ELit (LInt 1))) (EApp (EApp (EVar "filterList") (EApp (EVar "ieRowOfIface") (EVar "iface"))) (EApp (EVar "ieRowsAll") (EVar "env"))) (EListLit)))))))
(DTypeSig false "rowHeadUnifies" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyCon "Bool")))))
(DFunDef false "rowHeadUnifies" ((PVar "mctx") (PVar "args") (PVar "row")) (EApp (EApp (EVar "cohOverlap") (EApp (EApp (EVar "freshRowHeads") (EVar "mctx")) (EVar "row"))) (EVar "args")))
(DTypeSig false "repeatedGoalPairs" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "repeatedGoalPairs" ((PVar "tys") (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "positionBindings") (EVar "tys")) (EVar "args")) (EListLit)) (arm (PCon "Some" (PVar "binds")) () (EApp (EApp (EVar "repeatedBindings") (EVar "binds")) (EListLit))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "goalAnsweredBy" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))
(DFunDef false "goalAnsweredBy" ((PVar "gctx") (PVar "answered") (PVar "iface") (PVar "args")) (EApp (EApp (EVar "anyList") (ELam ((PVar "g")) (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "walkGoalSame") (EApp (EVar "fst") (EVar "g"))) (EApp (EVar "snd") (EVar "g"))) (EVar "iface")) (EVar "args")) (EApp (EApp (EVar "anyList") (ELam ((PVar "s")) (EApp (EApp (EApp (EApp (EVar "walkGoalSame") (EApp (EVar "fst") (EVar "s"))) (EApp (EVar "snd") (EVar "s"))) (EVar "iface")) (EVar "args")))) (EApp (EApp (EApp (EVar "superGoalClosure") (EVar "gctx")) (EApp (EVar "fst") (EVar "g"))) (EApp (EVar "snd") (EVar "g"))))))) (EVar "answered")))
(DTypeSig true "superGoalClosure" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "superGoalClosure" ((PVar "gctx") (PVar "iface") (PVar "args")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EFieldAccess (EVar "n") "superIface") (EFieldAccess (EVar "n") "superPayload")))) (EApp (EApp (EApp (EVar "predicateSupers") (EVar "gctx")) (EVar "iface")) (EVar "args"))))
(DTypeSig true "reqToObligation" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Require") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "reqToObligation" ((PVar "mctx") (PVar "subst") (PRec "Require" ((rf "requireHead" (PVar "ifaceR")) (rf "requireArgs" (PVar "tysR")) (rf "requireOrigin" (PVar "o"))) false)) (ETuple (ERecordCreate "IfaceRef" ((fa "irName" (EVar "ifaceR")) (fa "irOrigin" (EVar "o")))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "reqTyToMono") (EVar "mctx")) (EVar "subst"))) (EVar "tysR"))))
(DTypeSig true "occurrenceDispatchMonos" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "occurrenceDispatchMonos" ((PVar "typarams") (PVar "mty") (PVar "occ") (PVar "omitted")) (EApp (EApp (EApp (EApp (EVar "dispatchMonosEach") (EVar "typarams")) (EApp (EVar "stripTyConstraints") (EVar "mty"))) (EVar "occ")) (EVar "omitted")))
(DTypeSig false "dispatchMonosEach" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "dispatchMonosEach" ((PList) PWild PWild PWild) (EListLit))
(DFunDef false "dispatchMonosEach" ((PCons (PVar "p") (PVar "rest")) (PVar "ty") (PVar "occ") (PVar "omitted")) (EMatch (EApp (EApp (EApp (EApp (EVar "dispatchMonoOr") (EVar "p")) (EVar "ty")) (EVar "occ")) (EVar "omitted")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "m")) () (EMatch (EVar "rest") (arm (PList) () (EListLit (EVar "m"))) (arm PWild () (EMatch (EApp (EApp (EApp (EApp (EVar "dispatchMonosEach") (EVar "rest")) (EVar "ty")) (EVar "occ")) (EVar "omitted")) (arm (PList) () (EListLit)) (arm (PVar "ms") () (EBinOp "::" (EVar "m") (EVar "ms")))))))))
(DTypeSig false "dispatchMonoOr" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "Option") (TyCon "Mono")))))))
(DFunDef false "dispatchMonoOr" ((PVar "p") (PVar "ty") (PVar "occ") (PVar "omitted")) (EMatch (EApp (EApp (EApp (EVar "dispatchMonoAt") (EVar "p")) (EVar "ty")) (EVar "occ")) (arm (PCon "None") () (EApp (EApp (EVar "lookupAssoc") (EVar "p")) (EVar "omitted"))) (arm (PVar "found") () (EVar "found"))))
(DTypeSig false "dispatchMonoAt" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Mono"))))))
(DFunDef false "dispatchMonoAt" ((PVar "p") (PCon "TyVar" (PVar "n")) (PVar "m")) (EIf (EBinOp "==" (EVar "n") (EVar "p")) (EApp (EVar "Some") (EApp (EVar "normalize") (EVar "m"))) (EVar "None")))
(DFunDef false "dispatchMonoAt" ((PVar "p") (PCon "TyFun" (PVar "a") (PVar "b")) (PVar "m")) (EMatch (EApp (EVar "peelQual") (EVar "m")) (arm (PCon "TFun" (PVar "ma") PWild (PVar "mb")) () (EMatch (EApp (EApp (EApp (EVar "dispatchMonoAt") (EVar "p")) (EApp (EVar "stripTyConstraints") (EVar "a"))) (EVar "ma")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "dispatchMonoAt") (EVar "p")) (EApp (EVar "stripTyConstraints") (EVar "b"))) (EVar "mb"))) (arm (PVar "found") () (EVar "found")))) (arm PWild () (EVar "None"))))
(DFunDef false "dispatchMonoAt" ((PVar "p") (PCon "TyApp" (PVar "a") (PVar "b")) (PVar "m")) (EMatch (EApp (EVar "peelQual") (EVar "m")) (arm (PCon "TApp" (PVar "ma") (PVar "mb")) () (EMatch (EApp (EApp (EApp (EVar "dispatchMonoAt") (EVar "p")) (EVar "a")) (EVar "ma")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "dispatchMonoAt") (EVar "p")) (EVar "b")) (EVar "mb"))) (arm (PVar "found") () (EVar "found")))) (arm PWild () (EVar "None"))))
(DFunDef false "dispatchMonoAt" ((PVar "p") (PCon "TyTuple" (PVar "ts")) (PVar "m")) (EApp (EApp (EApp (EVar "dispatchMonoAmong") (EVar "p")) (EVar "ts")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "tupleSpine") (EVar "m")))))
(DFunDef false "dispatchMonoAt" ((PVar "p") (PCon "TyNamed" PWild (PVar "t") PWild) (PVar "m")) (EApp (EApp (EApp (EVar "dispatchMonoAt") (EVar "p")) (EVar "t")) (EVar "m")))
(DFunDef false "dispatchMonoAt" ((PVar "p") (PCon "TyQual" (PVar "t") PWild PWild) (PVar "m")) (EApp (EApp (EApp (EVar "dispatchMonoAt") (EVar "p")) (EVar "t")) (EVar "m")))
(DFunDef false "dispatchMonoAt" (PWild (POr (PRec "TyCon" () false) (PCon "TyEffect" PWild PWild PWild) (PCon "TyConstrained" PWild PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild)) PWild) (EVar "None"))
(DTypeSig false "dispatchMonoAmong" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Mono"))))))
(DFunDef false "dispatchMonoAmong" ((PVar "p") (PCons (PVar "t") (PVar "ts")) (PCons (PVar "m") (PVar "ms"))) (EMatch (EApp (EApp (EApp (EVar "dispatchMonoAt") (EVar "p")) (EVar "t")) (EVar "m")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "dispatchMonoAmong") (EVar "p")) (EVar "ts")) (EVar "ms"))) (arm (PVar "found") () (EVar "found"))))
(DFunDef false "dispatchMonoAmong" (PWild PWild PWild) (EVar "None"))
(DTypeSig true "answeredOnlyByBindingHead" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))
(DFunDef false "answeredOnlyByBindingHead" ((PVar "mctx") (PVar "headIds") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "improvementPool") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "rowHeadUnifies") (EVar "mctx")) (EVar "args"))) (EVar "rows")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "row")) (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EVar "rowHeadSubstRigid") (EVar "mctx")) (EVar "headIds")) (EVar "args")) (EVar "row"))))) (EVar "rows")))))))
(DTypeSig true "residualSelectionStable" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))))
(DFunDef false "residualSelectionStable" ((PVar "mctx") (PVar "chosen") (PVar "context") (PVar "iface") (PVar "args")) (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "i")) (EApp (EApp (EDictApp "elem") (EVar "i")) (EVar "chosen")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EVar "True") (EIf (EVar "otherwise") (EBinOp "&&" (EApp (EApp (EApp (EApp (EVar "goalSelectionStable") (EVar "mctx")) (EVar "chosen")) (EVar "iface")) (EVar "args")) (EApp (EApp (EVar "allList") (ELam ((PVar "sg")) (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "goalAnsweredBy") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "context")) (EApp (EVar "fst") (EVar "sg"))) (EApp (EVar "snd") (EVar "sg"))) (EApp (EApp (EApp (EApp (EVar "goalSelectionStable") (EVar "mctx")) (EVar "chosen")) (EApp (EVar "fst") (EVar "sg"))) (EApp (EVar "snd") (EVar "sg")))))) (EApp (EApp (EApp (EVar "superGoalClosure") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "goalSelectionStable" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))
(DFunDef false "goalSelectionStable" ((PVar "mctx") (PVar "chosen") (PVar "iface") (PVar "args")) (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "i")) (EApp (EApp (EDictApp "elem") (EVar "i")) (EVar "chosen")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EVar "True") (EMatch (EApp (EApp (EApp (EApp (EVar "stableGoalReach") (EVar "mctx")) (EVar "chosen")) (EVar "iface")) (EVar "args")) (arm (PCon "ReachMany") () (EVar "False")) (arm (PCon "ReachOne" PWild) () (EVar "True")) (arm (PCon "ReachNone") () (EVar "True")))))
(DTypeSig true "goalDefersOpenWorld" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))
(DFunDef false "goalDefersOpenWorld" ((PVar "mctx") (PVar "scope") (PVar "iface") (PVar "args")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "monoVectorClosed") (EVar "args"))) (EApp (EApp (EVar "allList") (EVar "monoHeadIsDecl")) (EVar "args"))) (EApp (EVar "isNonEmptyL") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EApp (EApp (EVar "allList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "deferrableVarIds") "value")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "goalGivenAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args")) (EVar "scope")) (EApp (EApp (EVar "goalSlotStillOpen") (EVar "mctx")) (EVar "args")))))
(DTypeSig true "goalSlotStillOpen" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "goalSlotStillOpen" ((PVar "_mctx") (PList)) (EVar "False"))
(DFunDef false "goalSlotStillOpen" ((PVar "mctx") (PVar "args")) (EApp (EVar "not") (EApp (EApp (EVar "goalIdsClaimed") (EVar "mctx")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args")))))
(DTypeSig true "goalIdsClaimed" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "goalIdsClaimed" ((PVar "_mctx") (PList)) (EVar "False"))
(DFunDef false "goalIdsClaimed" ((PVar "mctx") (PVar "ids")) (EApp (EApp (EVar "anyClaimRow") (EVar "ids")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsRef") "value")))
(DTypeSig false "anyClaimRow" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyCon "Bool"))))
(DFunDef false "anyClaimRow" (PWild (PList)) (EVar "False"))
(DFunDef false "anyClaimRow" ((PVar "ids") (PCons (PTuple PWild (PVar "slots")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EVar "anyList") (ELam ((PVar "v")) (EApp (EApp (EVar "anyList") (ELam ((PVar "m")) (EApp (EApp (EDictApp "any") (ELam ((PVar "i")) (EApp (EApp (EDictApp "elem") (EVar "i")) (EVar "ids")))) (EApp (EVar "monoTyvarIds") (EVar "m"))))) (EVar "v")))) (EApp (EVar "predicateSlotArgs") (EVar "slots"))) (EApp (EApp (EVar "anyClaimRow") (EVar "ids")) (EVar "rest"))))
(DTypeSig true "goalMonos" (TyFun (TyCon "Obligation") (TyApp (TyCon "List") (TyCon "Mono"))))
(DFunDef false "goalMonos" ((PVar "o")) (EMatch (EFieldAccess (EVar "o") "oPayload") (arm (PCon "GPSite" PWild (PVar "m") (PVar "site")) () (EBinOp "::" (EVar "m") (EApp (EVar "siteKindMonos") (EVar "site")))) (arm (PCon "GPArith" (PVar "m")) () (EListLit (EVar "m"))) (arm (PCon "GPDictApp" (PVar "app")) () (EBinOp "++" (EFieldAccess (EVar "app") "pdaMonos") (EApp (EApp (EDictApp "flatMap") (EVar "identity")) (EFieldAccess (EVar "app") "pdaArgVecs")))) (arm (PCon "GPMethodDict" PWild) () (EListLit)) (arm (PCon "GPRecDictApp" (PCon "RecDictApp" PWild PWild PWild (PVar "m") PWild PWild)) () (EListLit (EVar "m")))))
(DTypeSig false "siteKindMonos" (TyFun (TyCon "SiteKind") (TyApp (TyCon "List") (TyCon "Mono"))))
(DFunDef false "siteKindMonos" ((PCon "SKReturn" PWild (PVar "m"))) (EListLit (EVar "m")))
(DFunDef false "siteKindMonos" ((PCon "SKAdmittedReturn" PWild PWild (PVar "m"))) (EListLit (EVar "m")))
(DFunDef false "siteKindMonos" ((PCon "SKExactReturn" PWild (PVar "request"))) (EListLit (EFieldAccess (EVar "request") "mrrOccurrence")))
(DFunDef false "siteKindMonos" ((PCon "SKNumReturn" PWild (PVar "m"))) (EListLit (EVar "m")))
(DFunDef false "siteKindMonos" ((PCon "SKArg" PWild (PVar "m") (PVar "omitted"))) (EBinOp "::" (EVar "m") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "omitted"))))
(DFunDef false "siteKindMonos" ((PCon "SKOp")) (EListLit))
(DFunDef false "siteKindMonos" ((PCon "SKPredicateOp" PWild)) (EListLit))
(DTypeSig true "methodSlotBoundIds" (TyFun (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "methodSlotBoundIds" ((PVar "slots")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "slot")) (EFieldAccess (EFieldAccess (EVar "slot") "mpsPredicate") "psBoundIds"))) (EVar "slots")))
(DTypeSig true "methodSlotPositions" (TyFun (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "methodSlotPositions" ((PVar "slots")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "slot")) (EFieldAccess (EVar "slot") "mpsPositions"))) (EVar "slots")))
(DTypeSig true "methodSlotIdsAtPositions" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "methodSlotIdsAtPositions" ((PVar "ids") (PVar "slots")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "slot")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "pos")) (EApp (EApp (EVar "optionOr") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EApp (EVar "get") (EVar "pos")) (EVar "ids"))))) (EFieldAccess (EVar "slot") "mpsPositions")))) (EVar "slots")))
(DTypeSig true "methodSlotArgumentIds" (TyFun (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "methodSlotArgumentIds" ((PVar "slots")) (EApp (EApp (EMethodRef "map") (EVar "methodSlotArgumentIdsOne")) (EVar "slots")))
(DTypeSig false "methodSlotArgumentIdsOne" (TyFun (TyCon "MethodPredicateSlot") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "methodSlotArgumentIdsOne" ((PVar "slot")) (EMatch (EFieldAccess (EFieldAccess (EVar "slot") "mpsPredicate") "psArgs") (arm (PCon "PSArgsUnknown") () (EListLit)) (arm (PCon "PSArgsKnown" (PVar "args")) () (EApp (EApp (EDictApp "flatMap") (EVar "monoTyvarIds")) (EVar "args")))))
(DTypeSig true "methodRowRegistrySlotIds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "methodRowRegistrySlotIds" ((PVar "mctx") (PVar "key")) (EMatch (EApp (EApp (EVar "methodPredicateSlotsFor") (EFieldAccess (EVar "mctx") "mcCells")) (EVar "key")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "slots")) () (EApp (EVar "methodSlotBoundIds") (EVar "slots")))))
(DTypeSig true "numAnchorObservationView" (TyFun (TyCon "NumAnchorTestObservation") (TyTuple (TyCon "String") (TyCon "Bool") (TyCon "Bool") (TyCon "String") (TyCon "String"))))
(DFunDef false "numAnchorObservationView" ((PVar "observation")) (ETuple (EFieldAccess (EVar "observation") "natoCase") (EFieldAccess (EVar "observation") "natoHasRow") (EBinOp "==" (EFieldAccess (EVar "observation") "natoIface") (ELit (LString "Num"))) (EFieldAccess (EVar "observation") "natoSchemeBody") (EFieldAccess (EVar "observation") "natoDeclaredType")))
(DTypeSig true "methodReturnProbeIface" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyCon "Decl")))))
(DFunDef false "methodReturnProbeIface" ((PVar "moduleId") (PVar "ifaceName") (PVar "methodTy")) (EApp (EApp (EApp (EApp (EVar "methodRowTestIface") (EVar "moduleId")) (EVar "ifaceName")) (EListLit (ELit (LString "a")))) (EListLit (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (ELit (LString "make"))) (EVar "methodTy")) (EVar "None")) (EVar "None")))))
(DTypeSig true "methodReturnProbeImpl" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Decl"))))
(DFunDef false "methodReturnProbeImpl" ((PVar "moduleId") (PVar "ifaceName")) (ERecordCreate "DImpl" ((fa "pub" (EVar "False")) (fa "iface" (EVar "ifaceName")) (fa "tys" (EListLit (EApp (EApp (EVar "tyConBuiltin") (ELit (LString "Int"))) (EVar "None")))) (fa "reqs" (EListLit)) (fa "methods" (EListLit (EApp (EApp (EApp (EVar "ImplMethod") (ELit (LString "make"))) (EListLit)) (EApp (EVar "ELit") (EVar "LUnit"))))) (fa "implOrigin" (EApp (EVar "OriginModule") (EVar "moduleId"))) (fa "implSource" (EApp (EVar "WrittenImpl") (EVar "None"))))))
(DTypeSig true "methodReturnProbeScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "ScopeId"))))
(DFunDef false "methodReturnProbeScope" ((PVar "mctx") (PVar "moduleId")) (EBlock (DoLet false false (PVar "scope") (EApp (EApp (EApp (EApp (EApp (EVar "Scopes.freshScope") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EVar "None")) (ELit (LInt 0))) (EVar "moduleId")) (EVar "ModuleOwner"))) (DoExpr (EApp (EApp (EVar "openScope") (EVar "mctx")) (EVar "scope"))) (DoExpr (EVar "scope"))))
(DTypeSig true "methodReturnProbeOccurrence" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "MethodSchemeRow") (TyCon "MethodTrackedInstantiation"))))
(DFunDef false "methodReturnProbeOccurrence" ((PVar "mctx") (PVar "row")) (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EVar "instantiateMethodTracked") (EVar "mctx")) (EFieldAccess (EVar "row") "msrScheme"))) (DoExpr (EApp (EApp (EApp (EVar "unify") (EVar "mctx")) (EApp (EVar "stripArrows") (EFieldAccess (EVar "inst") "mtiBody"))) (EApp (EVar "tconBuiltin") (ELit (LString "Int"))))) (DoExpr (EVar "inst"))))
(DTypeSig true "methodReturnProbeSpelling" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "MethodSchemeRow") (TyCon "Unit"))))
(DFunDef false "methodReturnProbeSpelling" ((PVar "mctx") (PVar "row")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodAliasEntriesRef")) (EApp (EVar "niFromPairs") (EListLit (ETuple (ELit (LString "make")) (ETuple (EFieldAccess (EVar "row") "msrIface") (EFieldAccess (EVar "row") "msrTyparams") (EFieldAccess (EVar "row") "msrType") (EListLit)))))))
(DTypeSig true "methodReturnProbeRouteKey" (TyFun (TyCon "Route") (TyCon "String")))
(DFunDef false "methodReturnProbeRouteKey" ((PCon "RKey" PWild (PVar "key") PWild PWild)) (EVar "key"))
(DFunDef false "methodReturnProbeRouteKey" (PWild) (ELit (LString "")))
(DTypeSig true "methodReturnSelectedIdentity" (TyFun (TyCon "MethodReturnResolution") (TyCon "Int")))
(DFunDef false "methodReturnSelectedIdentity" ((PVar "resolution")) (EMatch (EFieldAccess (EVar "resolution") "mrrOutcome") (arm (PCon "Solved" (PCon "InstanceEvidence" (PCon "RequestInstanceId" (PVar "identity")) PWild PWild PWild)) () (EVar "identity")) (arm PWild () (EUnOp "-" (ELit (LInt 1))))))
(DTypeSig false "methodReturnProbeSlotIfaces" (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "methodReturnProbeSlotIfaces" ((PVar "slots")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "slot")) (EFieldAccess (EFieldAccess (EVar "slot") "psIface") "irName"))) (EVar "slots")))
(DTypeSig true "methodReturnProbeGoalIfaces" (TyFun (TyApp (TyCon "List") (TyCon "Obligation")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "methodReturnProbeGoalIfaces" ((PList)) (EListLit))
(DFunDef false "methodReturnProbeGoalIfaces" ((PCons (PVar "goal") (PVar "rest"))) (EMatch (EFieldAccess (EVar "goal") "oPayload") (arm (PCon "GPMethodDict" (PVar "pending")) () (EBinOp "++" (EApp (EVar "methodReturnProbeSlotIfaces") (EFieldAccess (EVar "pending") "pmdSlots")) (EApp (EVar "methodReturnProbeGoalIfaces") (EVar "rest")))) (arm PWild () (EApp (EVar "methodReturnProbeGoalIfaces") (EVar "rest")))))
(DTypeSig true "methodReturnProbeOblIfaces" (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "methodReturnProbeOblIfaces" ((PList)) (EListLit))
(DFunDef false "methodReturnProbeOblIfaces" ((PCons (PVar "obl") (PVar "rest"))) (EBlock (DoLet false false (PVar "here") (EMatch (EFieldAccess (EVar "obl") "prov") (arm (PCon "PMethodLevel") () (EListLit (EFieldAccess (EFieldAccess (EFieldAccess (EVar "obl") "pred") "iface") "irName"))) (arm PWild () (EListLit)))) (DoExpr (EBinOp "++" (EVar "here") (EApp (EVar "methodReturnProbeOblIfaces") (EVar "rest"))))))
