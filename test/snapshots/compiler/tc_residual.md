# META
source_lines=496
stages=DESUGAR,MARK
# SOURCE
-- tc_residual: the residual walk at a binder: what a goal comes down to once instances have
-- answered what they can (DICT section 3 inst for a residual), which of those predicates the
-- binding's own variables keep, and the report of a `requires` chain with no end.
--
-- Spec: DICT section 3, section 4 `gen`.
--
-- Closure rule: this module may not import `tc_solve_check` or a module above it.

import types.tc_solve.{
  goalAnsweredBy, reqToObligation, residualSelectionStable,
  rigidHeadInstanceContext, solvedOnWalk, superGoalClosure
}
import types.tc_goals.{UObligation(..)}
import types.tc_types.{SiteCtx(..), GraphCtx, ModuleCtx, siteFor}
import types.tc_diag.{typesHere, pushNoImplError, pushTypeErrorOncePerSite}
import types.tc_solve_entail.{
  goalHeadCon, ieSelectRowByIface, requiresNonShrinkingFuel, reqWalkEnter,
  reqWalkStart, findMatchingImplReqsU, implMatchesU
}
import types.tc_decl_envs.{ImplUniverse}
import types.tc_state.{wLive}
import types.tc_goal_preds.{callPredOf, liveCallObls, oblPredOf, PredAt(..)}
import types.tc_mono.{
  anyConcreteHead, boundTyvarIds, containsI, declaredOblArgId, monoUnboundIds,
  monoVarCells, monoVectorClosed, sigCellsOf, sigRigidBindings, substMono,
  unrigidSig
}
import types.tc_impl_env.{ieHeadCandidateExists, ieRowTys}
import types.tc_walks.{HeadUse(..), ReqStep(..), SuperGoalEntry(..), ReqWalk}
import support.diag_codes.{DiagCode(..)}
import frontend.ast.{Loc(..)}
import types.repr.{
  IfaceRef(..), Mono(..), normalize, ppPredArgsShared, ppTyAtom
}
import support.ordmap.{omHasKey, OrdMap}
import support.util.{anyList, filterList, isEmptyL, isNonEmptyL}
import string.{join}

-- A predicate a binder's context keeps: [args] is the whole argument vector, and [ids]
-- are the binder's quantified variables in it, in order.  The first leads it: it is the
-- receiver id its dictionary slot is opened for.
public export data ResidualPred = ResidualPred {
  iface : IfaceRef,
  ids : List Int,
  args : List Mono,
}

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

-- The predicates over [boundIds] that the goals recorded since the two marks leave
-- unsolved: the context an unsigned binder quantifying those variables abstracts, one
-- dictionary parameter each.
export
predsLeftOver : ModuleCtx -> List Int -> Int -> Int -> List ResidualPred
predsLeftOver mctx boundIds oblN0 callN0 =
  let addedObls = wLive mctx mctx.mcCells.implObls oblN0
  let callObls = liveCallObls mctx callN0
  let preds =
    flatMap (oblPredOf mctx.mcGraph) addedObls ++ flatMap callPredOf callObls
  directInferredPreds boundIds preds
    ++ residualInferredPreds mctx boundIds preds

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
-- matches is the impl declaration's error (`checkImplSuperContexts`): the
-- declaration's existence match (`superRowExists`) holds the head variables rigid and
-- binds a repeated impl variable consistently, as `implMatchesU` does here.
export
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
export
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

-- The residual predicates of one goal at a binder's close, each with its argument types,
-- which `VecObl` alone would not keep.  It runs once for each goal of a group:
-- `registerInferredFor`'s vectors and its slots are two projections of the one answer
-- (`maybeInferConstraint`), so the reports the entailment makes are made once.
-- A residual that is not over the variables [boundIds] of this scheme is dropped.
export
residualBoundPreds : SiteCtx -> Bool -> List Int -> PredAt -> List ResidualPred
residualBoundPreds sx generalizing boundIds (PredAt iface ds loc)
  | isSome (boundTyvarIds boundIds ds) = []
  | not (any (i => elem i boundIds) (flatMap monoUnboundIds ds)) = []
  | otherwise =
    -- A signed binder's variables are rigid in its body, so no use chooses them.
    let chosen = if generalizing then boundIds else []
    let preds =
      residualPredsOf
        { sx | sxSite = loc }
        chosen
        (reqWalkStart sx.sxModule.mcGraph)
        iface
        ds
    flatMap (keepBoundResidualPred sx.sxModule boundIds) preds

keepBoundResidualPred : ModuleCtx ->
  List Int ->
  (IfaceRef, List Mono) ->
  List ResidualPred
keepBoundResidualPred mctx boundIds (iface, args) =
  match boundTyvarIds boundIds args
    Some ids => [ResidualPred iface ids args]
    None => residualMixedPred mctx boundIds iface args

-- A residual of an inferred context that is not a vector of bare variables: `Ix t Char` of
-- `useIx x = ix x 'z'`.  A predicate that is not ground is deferred to the binder that
-- quantifies its variables and discharged at each use (DICT-SEMANTICS §4.2 OD2), so it goes
-- into the scheme, as the same predicate does when it is declared (`declaredOblMixed`).
--
-- The ids are read as `declaredOblMixed` reads them (`declaredOblArgId`): one predicate must
-- not be recorded on one channel and refused by another.  An argument may be a variable of
-- this scheme, a ground type, or a type all of whose variables are this scheme's.
--
-- A residual of an inferred context can also mention a variable this scheme does not
-- quantify: one the binder shares with its enclosing scope (`v`'s type in
-- `g v = let f = i => v[i]; f 0`, or a literal's variable handed to the enclosing
-- boundary), or one no type of the binder mentions.  Such a variable is the same
-- variable at every use, and `substOblArg` keeps it as itself, so the residual is
-- admitted: no other channel carries the goal.  A variable another
-- binder declared (`declaredSigVarIds`: an inner local's quantified variable, in the
-- inner local's own goal) is not shared: that goal is the inner binder's, already in
-- its scheme, so it is not admitted here.  At least one bound variable is required: a
-- residual over no quantified variable is not this binder's to defer, and stays where it
-- was recorded.
residualMixedPred : ModuleCtx ->
  List Int ->
  IfaceRef ->
  List Mono ->
  List ResidualPred
residualMixedPred mctx boundIds iface args =
  let ids = flatMap (declaredOblArgId boundIds) args
  let declared = mctx.mcCells.declaredSigVarIds.value
  let foreign =
    i => not (containsI i boundIds) && omHasKey (intToString i) declared
  if isEmptyL ids || anyList foreign (flatMap monoUnboundIds args) then
    []
  else
    [ResidualPred iface ids args]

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

-- A goal that no impl of its interface matches (`reqObligationsFor` states why `None` means
-- that) is refused here or kept as its own residual (DICT-SEMANTICS §4.2):
--   * where no use could make an impl match (`residualRefutableNow`), OD1 has it refused
--     here, as `T-NO-IMPL`;
--   * otherwise OD2 defers it to the binder that quantifies its variables, and each use
--     judges it.  `Ix t Char` of `useIx x = ix x 'z'` still matches `impl Ix Int Char` at
--     `useIx 5`, and `useIx 'q'` is refused where it is written.
unroutedResidual : SiteCtx ->
  IfaceRef ->
  List Mono ->
  List (IfaceRef, List Mono)
unroutedResidual sx iface args
  | residualRefutableNow sx.sxModule iface args =
    pushNoImplError sx.sxModule iface sx.sxSite args
    []
  | otherwise = [(iface, args)]

-- Whether no use can make an impl match the goal: the goal is closed, and no impl of the
-- interface has the receiver's head or a variable for a receiver.
--
-- It asks for a candidate and not for a match, because `Ix Int t` fails a match that a
-- choice of `t` would make.  A goal whose receiver is a variable is never refutable.
--
-- An open goal is not refutable either, candidate or none.  The modules loaded leave out
-- the ones that import this one, so "no impl here" is not "no impl": a module that infers
-- `Conv (Wrap a) b` is legal when the impl that answers it is in its importer.  Such a goal
-- is judged where it is closed, at the use (`checkOneCallObligation`).
-- The fixtures `test/dict_fixtures/s-open-world-*` hold both directions.
--
-- The registry `bodyImplEnvRef` is read rather than `residualUnivRef`: the question is only
-- whether an impl exists, and a doubt there defers the goal.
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
-- predicates. The producer below deduplicates and opens one slot per predicate; the
-- lead is ordering/indexing information, not slot identity.
export
residualInferredPreds : ModuleCtx ->
  List Int ->
  List PredAt ->
  List ResidualPred
residualInferredPreds mctx boundIds preds =
  flatMap (residualInferredPredOf mctx boundIds) preds

residualInferredPredOf : ModuleCtx -> List Int -> PredAt -> List ResidualPred
residualInferredPredOf mctx boundIds p =
  filterList hasLead (residualBoundPreds (siteFor mctx) True boundIds p)

-- the DIRECT arm's twin: a predicate every one of whose arguments is already a bound
-- tyvar IS its own residual (`residualVecObls` returns [] for it by design), so its own
-- monos supply the vector and its lead opens the slot. A recursive sibling can
-- inherit this predicate without an occurrence of its own.
export
directInferredPreds : List Int -> List PredAt -> List ResidualPred
directInferredPreds boundIds preds =
  flatMap (directInferredPredOf boundIds) preds

directInferredPredOf : List Int -> PredAt -> List ResidualPred
directInferredPredOf boundIds p = match boundTyvarIds boundIds p.args
  Some ids => filterList hasLead [ResidualPred p.iface ids p.args]
  None => []

-- Whether a deferred predicate has a receiver id for this scheme to open a dict slot for.
hasLead : ResidualPred -> Bool
hasLead p = isNonEmptyL p.ids
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_solve") ((mem "goalAnsweredBy" false) (mem "reqToObligation" false) (mem "residualSelectionStable" false) (mem "rigidHeadInstanceContext" false) (mem "solvedOnWalk" false) (mem "superGoalClosure" false))))
(DUse false (UseGroup ("types" "tc_goals") ((mem "UObligation" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "SiteCtx" true) (mem "GraphCtx" false) (mem "ModuleCtx" false) (mem "siteFor" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "typesHere" false) (mem "pushNoImplError" false) (mem "pushTypeErrorOncePerSite" false))))
(DUse false (UseGroup ("types" "tc_solve_entail") ((mem "goalHeadCon" false) (mem "ieSelectRowByIface" false) (mem "requiresNonShrinkingFuel" false) (mem "reqWalkEnter" false) (mem "reqWalkStart" false) (mem "findMatchingImplReqsU" false) (mem "implMatchesU" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "ImplUniverse" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "wLive" false))))
(DUse false (UseGroup ("types" "tc_goal_preds") ((mem "callPredOf" false) (mem "liveCallObls" false) (mem "oblPredOf" false) (mem "PredAt" true))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "anyConcreteHead" false) (mem "boundTyvarIds" false) (mem "containsI" false) (mem "declaredOblArgId" false) (mem "monoUnboundIds" false) (mem "monoVarCells" false) (mem "monoVectorClosed" false) (mem "sigCellsOf" false) (mem "sigRigidBindings" false) (mem "substMono" false) (mem "unrigidSig" false))))
(DUse false (UseGroup ("types" "tc_impl_env") ((mem "ieHeadCandidateExists" false) (mem "ieRowTys" false))))
(DUse false (UseGroup ("types" "tc_walks") ((mem "HeadUse" true) (mem "ReqStep" true) (mem "SuperGoalEntry" true) (mem "ReqWalk" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true) (mem "normalize" false) (mem "ppPredArgsShared" false) (mem "ppTyAtom" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omHasKey" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DData Public "ResidualPred" () ((variant "ResidualPred" (ConNamed (field "iface" (TyCon "IfaceRef")) (field "ids" (TyApp (TyCon "List") (TyCon "Int"))) (field "args" (TyApp (TyCon "List") (TyCon "Mono")))))) ())
(DTypeSig true "reqWalkReported" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ReqStep") (TyApp (TyCon "Option") (TyCon "ReqWalk"))))))
(DFunDef false "reqWalkReported" ((PVar "_mctx") PWild (PCon "ReqOn" (PVar "walk"))) (EApp (EVar "Some") (EVar "walk")))
(DFunDef false "reqWalkReported" ((PVar "mctx") (PVar "loc") (PCon "ReqCycle" (PVar "parentIface") (PVar "parentArgs") (PVar "iface") (PVar "args"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TRequiresCycle")) (EVar "loc")) (EApp (EApp (EApp (EApp (EApp (EVar "requiresCycleMsg") (EVar "mctx")) (EVar "parentIface")) (EVar "parentArgs")) (EVar "iface")) (EVar "args")))) (DoExpr (EVar "None"))))
(DFunDef false "reqWalkReported" ((PVar "mctx") (PVar "loc") (PCon "ReqDeep" (PVar "iface") (PVar "args"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TRequiresDepth")) (EVar "loc")) (EApp (EApp (EVar "requiresDepthMsg") (EVar "iface")) (EApp (EApp (EVar "typesHere") (EVar "mctx")) (EVar "args"))))) (DoExpr (EVar "None"))))
(DFunDef false "reqWalkReported" ((PVar "_mctx") PWild (PCon "ReqStopped")) (EVar "None"))
(DTypeSig true "predsLeftOver" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "ResidualPred")))))))
(DFunDef false "predsLeftOver" ((PVar "mctx") (PVar "boundIds") (PVar "oblN0") (PVar "callN0")) (EBlock (DoLet false false (PVar "addedObls") (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "oblN0"))) (DoLet false false (PVar "callObls") (EApp (EApp (EVar "liveCallObls") (EVar "mctx")) (EVar "callN0"))) (DoLet false false (PVar "preds") (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EVar "oblPredOf") (EFieldAccess (EVar "mctx") "mcGraph"))) (EVar "addedObls")) (EApp (EApp (EVar "flatMap") (EVar "callPredOf")) (EVar "callObls")))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "directInferredPreds") (EVar "boundIds")) (EVar "preds")) (EApp (EApp (EApp (EVar "residualInferredPreds") (EVar "mctx")) (EVar "boundIds")) (EVar "preds"))))))
(DTypeSig true "prerequisiteOnWalk" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk")))))))
(DFunDef false "prerequisiteOnWalk" ((PVar "mctx") (PVar "walk") (PVar "g")) (EBlock (DoLet false false (PVar "step") (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EFieldAccess (EFieldAccess (EVar "g") "pred") "iface")) (EApp (EApp (EVar "map") (EVar "normalize")) (EFieldAccess (EFieldAccess (EVar "g") "pred") "args")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EVar "mctx")) (EFieldAccess (EVar "g") "loc")) (EVar "step")) (arm (PCon "Some" (PVar "next")) () (EListLit (ETuple (EVar "g") (EVar "next")))) (arm (PCon "None") () (EListLit))))))
(DTypeSig true "superGoalsEntered" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "SuperGoalEntry"))))))))))
(DFunDef false "superGoalsEntered" ((PVar "mctx") (PVar "univ") (PVar "walk") (PVar "loc") (PVar "answered") (PVar "iface") (PVar "args")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "sg")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "superGoalEntered") (EVar "mctx")) (EVar "univ")) (EVar "walk")) (EVar "loc")) (EVar "answered")) (EApp (EVar "fst") (EVar "sg"))) (EApp (EVar "snd") (EVar "sg"))))) (EApp (EApp (EApp (EVar "superGoalClosure") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args"))))
(DTypeSig false "superGoalEntered" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "SuperGoalEntry"))))))))))
(DFunDef false "superGoalEntered" ((PVar "mctx") (PVar "univ") (PVar "walk") (PVar "loc") (PVar "answered") (PVar "sup") (PVar "supArgs")) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "implMatchesU") (EVar "univ")) (EVar "sup")) (EVar "supArgs"))) (EListLit) (EIf (EApp (EApp (EApp (EApp (EVar "goalAnsweredBy") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "answered")) (EVar "sup")) (EVar "supArgs")) (EListLit) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EVar "mctx")) (EVar "loc")) (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EVar "sup")) (EVar "supArgs"))) (arm (PCon "Some" (PVar "next")) () (EListLit (ERecordCreate "SuperGoalEntry" ((fa "sgWalk" (EVar "next")) (fa "sgIface" (EVar "sup")) (fa "sgArgs" (EVar "supArgs")))))) (arm (PCon "None") () (EListLit))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "superCarriedResiduals" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "superCarriedResiduals" ((PVar "gctx") (PVar "own") (PVar "carried")) (EBinOp "++" (EVar "own") (EApp (EApp (EVar "filterList") (ELam ((PVar "g")) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "goalAnsweredBy") (EVar "gctx")) (EVar "own")) (EApp (EVar "fst") (EVar "g"))) (EApp (EVar "snd") (EVar "g")))))) (EVar "carried"))))
(DTypeSig true "reqObligationsFor" (TyFun (TyCon "HeadUse") (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))))
(DFunDef false "reqObligationsFor" ((PVar "use") (PVar "sx") (PVar "univ") (PVar "iface") (PVar "args")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "findMatchingImplReqsU") (EVar "use")) (EVar "sx")) (EVar "univ")) (EVar "iface")) (EVar "args")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "reqs"))) () (EApp (EApp (EVar "map") (EApp (EApp (EVar "reqToObligation") (EFieldAccess (EVar "sx") "sxModule")) (EVar "subst"))) (EVar "reqs")))))
(DTypeSig true "goalResiduals" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))) (TyFun (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))))))
(DFunDef false "goalResiduals" ((PVar "sx") (PVar "walk0") (PVar "headIds") (PVar "given") (PVar "reported") (PVar "iface0") (PVar "args0")) (ELetGroup ((lgb "go" (clause ((PVar "walk") (PVar "iface") (PVar "args")) (EIf (EApp (EApp (EVar "given") (EVar "iface")) (EVar "args")) (EListLit) (EIf (EApp (EVar "not") (EApp (EVar "anyConcreteHead") (EVar "args"))) (EApp (EApp (EVar "unreported") (EVar "iface")) (EVar "args")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EFieldAccess (EVar "sx") "sxModule")) (EFieldAccess (EVar "sx") "sxSite")) (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EVar "iface")) (EVar "args"))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "next")) () (EApp (EApp (EApp (EApp (EApp (EVar "solvedOnWalk") (EFieldAccess (EVar "sx") "sxModule")) (EVar "next")) (EVar "iface")) (EVar "args")) (ELam (PWild) (EBlock (DoLet false false (PVar "univ") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "residualUnivRef") "value")) (DoLet false false (PVar "cells") (EApp (EApp (EVar "sigCellsOf") (EVar "headIds")) (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args")))) (DoLet false false (PVar "toRigid") (EApp (EApp (EVar "sigRigidBindings") (EVar "headIds")) (EVar "cells"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "findMatchingImplReqsU") (EVar "ReadsHead")) (EVar "sx")) (EVar "univ")) (EVar "iface")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "toRigid")) (EListLit)) (EListLit))) (EVar "args"))) (arm (PCon "None") () (EApp (EApp (EVar "unreported") (EVar "iface")) (EVar "args"))) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "reqs"))) () (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EApp (EApp (EApp (EVar "go") (EVar "next")) (EApp (EVar "fst") (EVar "r"))) (EApp (EApp (EVar "map") (EApp (EVar "unrigidSig") (EVar "cells"))) (EApp (EVar "snd") (EVar "r")))))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "reqToObligation") (EFieldAccess (EVar "sx") "sxModule")) (EVar "subst"))) (EVar "reqs")))) (DoExpr (EApp (EApp (EApp (EVar "superCarriedResiduals") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "own")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "e")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "g")) (EApp (EApp (EApp (EVar "go") (EFieldAccess (EVar "e") "sgWalk")) (EApp (EVar "fst") (EVar "g"))) (EApp (EVar "snd") (EVar "g"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EApp (EVar "rigidHeadInstanceContext") (EVar "sx")) (EVar "headIds")) (EFieldAccess (EVar "e") "sgIface")) (EFieldAccess (EVar "e") "sgArgs")))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EApp (EVar "given") (EFieldAccess (EVar "e") "sgIface")) (EFieldAccess (EVar "e") "sgArgs"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "superGoalsEntered") (EFieldAccess (EVar "sx") "sxModule")) (EVar "univ")) (EVar "walk")) (EFieldAccess (EVar "sx") "sxSite")) (EVar "own")) (EVar "iface")) (EVar "args"))))))))))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (lgb "unreported" (clause ((PVar "iface") (PVar "args")) (EIf (EApp (EApp (EVar "reported") (EVar "iface")) (EVar "args")) (EListLit) (EListLit (ETuple (EVar "iface") (EVar "args"))))))) (EApp (EApp (EApp (EVar "go") (EVar "walk0")) (EVar "iface0")) (EVar "args0"))))
(DTypeSig true "residualBoundPreds" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "PredAt") (TyApp (TyCon "List") (TyCon "ResidualPred")))))))
(DFunDef false "residualBoundPreds" ((PVar "sx") (PVar "generalizing") (PVar "boundIds") (PCon "PredAt" (PVar "iface") (PVar "ds") (PVar "loc"))) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "boundTyvarIds") (EVar "boundIds")) (EVar "ds"))) (EListLit) (EIf (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "i")) (EApp (EApp (EVar "elem") (EVar "i")) (EVar "boundIds")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "ds")))) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "chosen") (EIf (EVar "generalizing") (EVar "boundIds") (EListLit))) (DoLet false false (PVar "preds") (EApp (EApp (EApp (EApp (EApp (EVar "residualPredsOf") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (EVar "chosen")) (EApp (EVar "reqWalkStart") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph"))) (EVar "iface")) (EVar "ds"))) (DoExpr (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "keepBoundResidualPred") (EFieldAccess (EVar "sx") "sxModule")) (EVar "boundIds"))) (EVar "preds")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "keepBoundResidualPred" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "ResidualPred"))))))
(DFunDef false "keepBoundResidualPred" ((PVar "mctx") (PVar "boundIds") (PTuple (PVar "iface") (PVar "args"))) (EMatch (EApp (EApp (EVar "boundTyvarIds") (EVar "boundIds")) (EVar "args")) (arm (PCon "Some" (PVar "ids")) () (EListLit (EApp (EApp (EApp (EVar "ResidualPred") (EVar "iface")) (EVar "ids")) (EVar "args")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "residualMixedPred") (EVar "mctx")) (EVar "boundIds")) (EVar "iface")) (EVar "args")))))
(DTypeSig false "residualMixedPred" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "ResidualPred")))))))
(DFunDef false "residualMixedPred" ((PVar "mctx") (PVar "boundIds") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EVar "flatMap") (EApp (EVar "declaredOblArgId") (EVar "boundIds"))) (EVar "args"))) (DoLet false false (PVar "declared") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (DoLet false false (PVar "foreign") (ELam ((PVar "i")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "boundIds"))) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "declared"))))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "ids")) (EApp (EApp (EVar "anyList") (EVar "foreign")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EListLit) (EListLit (EApp (EApp (EApp (EVar "ResidualPred") (EVar "iface")) (EVar "ids")) (EVar "args")))))))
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
(DTypeSig true "residualInferredPreds" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "PredAt")) (TyApp (TyCon "List") (TyCon "ResidualPred"))))))
(DFunDef false "residualInferredPreds" ((PVar "mctx") (PVar "boundIds") (PVar "preds")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "residualInferredPredOf") (EVar "mctx")) (EVar "boundIds"))) (EVar "preds")))
(DTypeSig false "residualInferredPredOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "PredAt") (TyApp (TyCon "List") (TyCon "ResidualPred"))))))
(DFunDef false "residualInferredPredOf" ((PVar "mctx") (PVar "boundIds") (PVar "p")) (EApp (EApp (EVar "filterList") (EVar "hasLead")) (EApp (EApp (EApp (EApp (EVar "residualBoundPreds") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "True")) (EVar "boundIds")) (EVar "p"))))
(DTypeSig true "directInferredPreds" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "PredAt")) (TyApp (TyCon "List") (TyCon "ResidualPred")))))
(DFunDef false "directInferredPreds" ((PVar "boundIds") (PVar "preds")) (EApp (EApp (EVar "flatMap") (EApp (EVar "directInferredPredOf") (EVar "boundIds"))) (EVar "preds")))
(DTypeSig false "directInferredPredOf" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "PredAt") (TyApp (TyCon "List") (TyCon "ResidualPred")))))
(DFunDef false "directInferredPredOf" ((PVar "boundIds") (PVar "p")) (EMatch (EApp (EApp (EVar "boundTyvarIds") (EVar "boundIds")) (EFieldAccess (EVar "p") "args")) (arm (PCon "Some" (PVar "ids")) () (EApp (EApp (EVar "filterList") (EVar "hasLead")) (EListLit (EApp (EApp (EApp (EVar "ResidualPred") (EFieldAccess (EVar "p") "iface")) (EVar "ids")) (EFieldAccess (EVar "p") "args"))))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "hasLead" (TyFun (TyCon "ResidualPred") (TyCon "Bool")))
(DFunDef false "hasLead" ((PVar "p")) (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "p") "ids")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_solve") ((mem "goalAnsweredBy" false) (mem "reqToObligation" false) (mem "residualSelectionStable" false) (mem "rigidHeadInstanceContext" false) (mem "solvedOnWalk" false) (mem "superGoalClosure" false))))
(DUse false (UseGroup ("types" "tc_goals") ((mem "UObligation" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "SiteCtx" true) (mem "GraphCtx" false) (mem "ModuleCtx" false) (mem "siteFor" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "typesHere" false) (mem "pushNoImplError" false) (mem "pushTypeErrorOncePerSite" false))))
(DUse false (UseGroup ("types" "tc_solve_entail") ((mem "goalHeadCon" false) (mem "ieSelectRowByIface" false) (mem "requiresNonShrinkingFuel" false) (mem "reqWalkEnter" false) (mem "reqWalkStart" false) (mem "findMatchingImplReqsU" false) (mem "implMatchesU" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "ImplUniverse" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "wLive" false))))
(DUse false (UseGroup ("types" "tc_goal_preds") ((mem "callPredOf" false) (mem "liveCallObls" false) (mem "oblPredOf" false) (mem "PredAt" true))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "anyConcreteHead" false) (mem "boundTyvarIds" false) (mem "containsI" false) (mem "declaredOblArgId" false) (mem "monoUnboundIds" false) (mem "monoVarCells" false) (mem "monoVectorClosed" false) (mem "sigCellsOf" false) (mem "sigRigidBindings" false) (mem "substMono" false) (mem "unrigidSig" false))))
(DUse false (UseGroup ("types" "tc_impl_env") ((mem "ieHeadCandidateExists" false) (mem "ieRowTys" false))))
(DUse false (UseGroup ("types" "tc_walks") ((mem "HeadUse" true) (mem "ReqStep" true) (mem "SuperGoalEntry" true) (mem "ReqWalk" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true) (mem "normalize" false) (mem "ppPredArgsShared" false) (mem "ppTyAtom" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omHasKey" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DData Public "ResidualPred" () ((variant "ResidualPred" (ConNamed (field "iface" (TyCon "IfaceRef")) (field "ids" (TyApp (TyCon "List") (TyCon "Int"))) (field "args" (TyApp (TyCon "List") (TyCon "Mono")))))) ())
(DTypeSig true "reqWalkReported" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ReqStep") (TyApp (TyCon "Option") (TyCon "ReqWalk"))))))
(DFunDef false "reqWalkReported" ((PVar "_mctx") PWild (PCon "ReqOn" (PVar "walk"))) (EApp (EVar "Some") (EVar "walk")))
(DFunDef false "reqWalkReported" ((PVar "mctx") (PVar "loc") (PCon "ReqCycle" (PVar "parentIface") (PVar "parentArgs") (PVar "iface") (PVar "args"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TRequiresCycle")) (EVar "loc")) (EApp (EApp (EApp (EApp (EApp (EVar "requiresCycleMsg") (EVar "mctx")) (EVar "parentIface")) (EVar "parentArgs")) (EVar "iface")) (EVar "args")))) (DoExpr (EVar "None"))))
(DFunDef false "reqWalkReported" ((PVar "mctx") (PVar "loc") (PCon "ReqDeep" (PVar "iface") (PVar "args"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TRequiresDepth")) (EVar "loc")) (EApp (EApp (EVar "requiresDepthMsg") (EVar "iface")) (EApp (EApp (EVar "typesHere") (EVar "mctx")) (EVar "args"))))) (DoExpr (EVar "None"))))
(DFunDef false "reqWalkReported" ((PVar "_mctx") PWild (PCon "ReqStopped")) (EVar "None"))
(DTypeSig true "predsLeftOver" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "ResidualPred")))))))
(DFunDef false "predsLeftOver" ((PVar "mctx") (PVar "boundIds") (PVar "oblN0") (PVar "callN0")) (EBlock (DoLet false false (PVar "addedObls") (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "oblN0"))) (DoLet false false (PVar "callObls") (EApp (EApp (EVar "liveCallObls") (EVar "mctx")) (EVar "callN0"))) (DoLet false false (PVar "preds") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "oblPredOf") (EFieldAccess (EVar "mctx") "mcGraph"))) (EVar "addedObls")) (EApp (EApp (EDictApp "flatMap") (EVar "callPredOf")) (EVar "callObls")))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "directInferredPreds") (EVar "boundIds")) (EVar "preds")) (EApp (EApp (EApp (EVar "residualInferredPreds") (EVar "mctx")) (EVar "boundIds")) (EVar "preds"))))))
(DTypeSig true "prerequisiteOnWalk" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk")))))))
(DFunDef false "prerequisiteOnWalk" ((PVar "mctx") (PVar "walk") (PVar "g")) (EBlock (DoLet false false (PVar "step") (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EFieldAccess (EFieldAccess (EVar "g") "pred") "iface")) (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EFieldAccess (EFieldAccess (EVar "g") "pred") "args")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EVar "mctx")) (EFieldAccess (EVar "g") "loc")) (EVar "step")) (arm (PCon "Some" (PVar "next")) () (EListLit (ETuple (EVar "g") (EVar "next")))) (arm (PCon "None") () (EListLit))))))
(DTypeSig true "superGoalsEntered" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "SuperGoalEntry"))))))))))
(DFunDef false "superGoalsEntered" ((PVar "mctx") (PVar "univ") (PVar "walk") (PVar "loc") (PVar "answered") (PVar "iface") (PVar "args")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "sg")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "superGoalEntered") (EVar "mctx")) (EVar "univ")) (EVar "walk")) (EVar "loc")) (EVar "answered")) (EApp (EVar "fst") (EVar "sg"))) (EApp (EVar "snd") (EVar "sg"))))) (EApp (EApp (EApp (EVar "superGoalClosure") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args"))))
(DTypeSig false "superGoalEntered" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "SuperGoalEntry"))))))))))
(DFunDef false "superGoalEntered" ((PVar "mctx") (PVar "univ") (PVar "walk") (PVar "loc") (PVar "answered") (PVar "sup") (PVar "supArgs")) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "implMatchesU") (EVar "univ")) (EVar "sup")) (EVar "supArgs"))) (EListLit) (EIf (EApp (EApp (EApp (EApp (EVar "goalAnsweredBy") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "answered")) (EVar "sup")) (EVar "supArgs")) (EListLit) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EVar "mctx")) (EVar "loc")) (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EVar "sup")) (EVar "supArgs"))) (arm (PCon "Some" (PVar "next")) () (EListLit (ERecordCreate "SuperGoalEntry" ((fa "sgWalk" (EVar "next")) (fa "sgIface" (EVar "sup")) (fa "sgArgs" (EVar "supArgs")))))) (arm (PCon "None") () (EListLit))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "superCarriedResiduals" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "superCarriedResiduals" ((PVar "gctx") (PVar "own") (PVar "carried")) (EBinOp "++" (EVar "own") (EApp (EApp (EVar "filterList") (ELam ((PVar "g")) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "goalAnsweredBy") (EVar "gctx")) (EVar "own")) (EApp (EVar "fst") (EVar "g"))) (EApp (EVar "snd") (EVar "g")))))) (EVar "carried"))))
(DTypeSig true "reqObligationsFor" (TyFun (TyCon "HeadUse") (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))))
(DFunDef false "reqObligationsFor" ((PVar "use") (PVar "sx") (PVar "univ") (PVar "iface") (PVar "args")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "findMatchingImplReqsU") (EVar "use")) (EVar "sx")) (EVar "univ")) (EVar "iface")) (EVar "args")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "reqs"))) () (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "reqToObligation") (EFieldAccess (EVar "sx") "sxModule")) (EVar "subst"))) (EVar "reqs")))))
(DTypeSig true "goalResiduals" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))) (TyFun (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))))))
(DFunDef false "goalResiduals" ((PVar "sx") (PVar "walk0") (PVar "headIds") (PVar "given") (PVar "reported") (PVar "iface0") (PVar "args0")) (ELetGroup ((lgb "go" (clause ((PVar "walk") (PVar "iface") (PVar "args")) (EIf (EApp (EApp (EVar "given") (EVar "iface")) (EVar "args")) (EListLit) (EIf (EApp (EVar "not") (EApp (EVar "anyConcreteHead") (EVar "args"))) (EApp (EApp (EVar "unreported") (EVar "iface")) (EVar "args")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EFieldAccess (EVar "sx") "sxModule")) (EFieldAccess (EVar "sx") "sxSite")) (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EVar "iface")) (EVar "args"))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "next")) () (EApp (EApp (EApp (EApp (EApp (EVar "solvedOnWalk") (EFieldAccess (EVar "sx") "sxModule")) (EVar "next")) (EVar "iface")) (EVar "args")) (ELam (PWild) (EBlock (DoLet false false (PVar "univ") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "residualUnivRef") "value")) (DoLet false false (PVar "cells") (EApp (EApp (EVar "sigCellsOf") (EVar "headIds")) (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args")))) (DoLet false false (PVar "toRigid") (EApp (EApp (EVar "sigRigidBindings") (EVar "headIds")) (EVar "cells"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "findMatchingImplReqsU") (EVar "ReadsHead")) (EVar "sx")) (EVar "univ")) (EVar "iface")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "toRigid")) (EListLit)) (EListLit))) (EVar "args"))) (arm (PCon "None") () (EApp (EApp (EVar "unreported") (EVar "iface")) (EVar "args"))) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "reqs"))) () (EBlock (DoLet false false (PVar "own") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EApp (EApp (EApp (EVar "go") (EVar "next")) (EApp (EVar "fst") (EVar "r"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "unrigidSig") (EVar "cells"))) (EApp (EVar "snd") (EVar "r")))))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "reqToObligation") (EFieldAccess (EVar "sx") "sxModule")) (EVar "subst"))) (EVar "reqs")))) (DoExpr (EApp (EApp (EApp (EVar "superCarriedResiduals") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "own")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "e")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "g")) (EApp (EApp (EApp (EVar "go") (EFieldAccess (EVar "e") "sgWalk")) (EApp (EVar "fst") (EVar "g"))) (EApp (EVar "snd") (EVar "g"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EApp (EVar "rigidHeadInstanceContext") (EVar "sx")) (EVar "headIds")) (EFieldAccess (EVar "e") "sgIface")) (EFieldAccess (EVar "e") "sgArgs")))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EApp (EVar "given") (EFieldAccess (EVar "e") "sgIface")) (EFieldAccess (EVar "e") "sgArgs"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "superGoalsEntered") (EFieldAccess (EVar "sx") "sxModule")) (EVar "univ")) (EVar "walk")) (EFieldAccess (EVar "sx") "sxSite")) (EVar "own")) (EVar "iface")) (EVar "args"))))))))))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (lgb "unreported" (clause ((PVar "iface") (PVar "args")) (EIf (EApp (EApp (EVar "reported") (EVar "iface")) (EVar "args")) (EListLit) (EListLit (ETuple (EVar "iface") (EVar "args"))))))) (EApp (EApp (EApp (EVar "go") (EVar "walk0")) (EVar "iface0")) (EVar "args0"))))
(DTypeSig true "residualBoundPreds" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "PredAt") (TyApp (TyCon "List") (TyCon "ResidualPred")))))))
(DFunDef false "residualBoundPreds" ((PVar "sx") (PVar "generalizing") (PVar "boundIds") (PCon "PredAt" (PVar "iface") (PVar "ds") (PVar "loc"))) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "boundTyvarIds") (EVar "boundIds")) (EVar "ds"))) (EListLit) (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "i")) (EApp (EApp (EDictApp "elem") (EVar "i")) (EVar "boundIds")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "ds")))) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "chosen") (EIf (EVar "generalizing") (EVar "boundIds") (EListLit))) (DoLet false false (PVar "preds") (EApp (EApp (EApp (EApp (EApp (EVar "residualPredsOf") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (EVar "chosen")) (EApp (EVar "reqWalkStart") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph"))) (EVar "iface")) (EVar "ds"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "keepBoundResidualPred") (EFieldAccess (EVar "sx") "sxModule")) (EVar "boundIds"))) (EVar "preds")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "keepBoundResidualPred" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "ResidualPred"))))))
(DFunDef false "keepBoundResidualPred" ((PVar "mctx") (PVar "boundIds") (PTuple (PVar "iface") (PVar "args"))) (EMatch (EApp (EApp (EVar "boundTyvarIds") (EVar "boundIds")) (EVar "args")) (arm (PCon "Some" (PVar "ids")) () (EListLit (EApp (EApp (EApp (EVar "ResidualPred") (EVar "iface")) (EVar "ids")) (EVar "args")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "residualMixedPred") (EVar "mctx")) (EVar "boundIds")) (EVar "iface")) (EVar "args")))))
(DTypeSig false "residualMixedPred" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "ResidualPred")))))))
(DFunDef false "residualMixedPred" ((PVar "mctx") (PVar "boundIds") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "declaredOblArgId") (EVar "boundIds"))) (EVar "args"))) (DoLet false false (PVar "declared") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (DoLet false false (PVar "foreign") (ELam ((PVar "i")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "boundIds"))) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "declared"))))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "ids")) (EApp (EApp (EVar "anyList") (EVar "foreign")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EListLit) (EListLit (EApp (EApp (EApp (EVar "ResidualPred") (EVar "iface")) (EVar "ids")) (EVar "args")))))))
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
(DTypeSig true "residualInferredPreds" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "PredAt")) (TyApp (TyCon "List") (TyCon "ResidualPred"))))))
(DFunDef false "residualInferredPreds" ((PVar "mctx") (PVar "boundIds") (PVar "preds")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "residualInferredPredOf") (EVar "mctx")) (EVar "boundIds"))) (EVar "preds")))
(DTypeSig false "residualInferredPredOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "PredAt") (TyApp (TyCon "List") (TyCon "ResidualPred"))))))
(DFunDef false "residualInferredPredOf" ((PVar "mctx") (PVar "boundIds") (PVar "p")) (EApp (EApp (EVar "filterList") (EVar "hasLead")) (EApp (EApp (EApp (EApp (EVar "residualBoundPreds") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "True")) (EVar "boundIds")) (EVar "p"))))
(DTypeSig true "directInferredPreds" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "PredAt")) (TyApp (TyCon "List") (TyCon "ResidualPred")))))
(DFunDef false "directInferredPreds" ((PVar "boundIds") (PVar "preds")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "directInferredPredOf") (EVar "boundIds"))) (EVar "preds")))
(DTypeSig false "directInferredPredOf" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "PredAt") (TyApp (TyCon "List") (TyCon "ResidualPred")))))
(DFunDef false "directInferredPredOf" ((PVar "boundIds") (PVar "p")) (EMatch (EApp (EApp (EVar "boundTyvarIds") (EVar "boundIds")) (EFieldAccess (EVar "p") "args")) (arm (PCon "Some" (PVar "ids")) () (EApp (EApp (EVar "filterList") (EVar "hasLead")) (EListLit (EApp (EApp (EApp (EVar "ResidualPred") (EFieldAccess (EVar "p") "iface")) (EVar "ids")) (EFieldAccess (EVar "p") "args"))))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "hasLead" (TyFun (TyCon "ResidualPred") (TyCon "Bool")))
(DFunDef false "hasLead" ((PVar "p")) (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "p") "ids")))
