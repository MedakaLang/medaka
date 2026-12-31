# META
source_lines=597
stages=DESUGAR,MARK
# SOURCE
-- tc_solve_givens: the given and assumption store of the solver: registering, scoping and answering
-- from givens and assumptions.  `givenFor` is the one lookup of a given for a goal.
--
-- Spec: DICT section 3 (assumptions); TYPECHECK-CONTRACTS section 3 (givens).
--
-- Placement: declarations are placed by R1-R6 of the Phase 4 module table,
-- compiler/ARCHITECTURE-PLAYBOOK.md section 6.
-- Closure rule: this module may not import `types.typecheck`, nor any of `tc_solve_entail`,
-- `tc_solve`, `tc_solve_check`, `tc_shadow`, `tc_grants`, `tc_effects`, `tc_occurrence`,
-- `tc_mark`, `tc_groups`, `tc_pat`, `tc_infer_records`, `tc_infer`, `tc_elab`, `tc_global`,
-- `tc_stamp`, `tc_module`.

import types.tc_types.{GraphCtx, ModuleCtx}
import types.tc_slots.{
  GivenEntry(..), GivenProvenance(..), ScopeGivens(..), PredicateSlot(..),
  PredicateSlotArgs(..)
}
import types.tc_class_env.{superLookup}
import types.tc_trace.{AssumptionTraceEntry(..), AssumptionTraceKind(..)}
import types.tc_decl_envs.{SigVars}
import types.tc_boundary_goals.{StatedContext(..)}
import types.tc_decls_types.{fromAstTypeE}
import types.tc_state.{currentScopeStore, renderEvidenceBinder}
import types.tc_mono.{
  dedupI, authIdsIn, effectCells, evidenceHolds, monoTyvarIds, monoUnboundIds,
  monoVecSameGiven, monoVecSameTypes, oblArgKey, typeArgKey
}
import types.tc_bodies.{MethodBodyInstance}
import types.tc_env.{oblIfaceKey, sameIfaceDecl}
import types.tc_slot_tables.{PredicateSlotIndex, predicateSlotIndexLookup}
import types.tc_decls.{constraintIface}
import frontend.ast.{
  methodLevelConstraints,
  Constraint(..),
  Route(..),
  Super(..),
  Ty(..),
}
import types.evidence.{EvidenceBinderId(..), ScopeId(..), SolverEvidence(..)}
import types.effect_authority.{authNorm, isEmptyAuth}
import types.repr.{IfaceRef(..), Mono(..), normalize}
import types.superclass.{SuperNode(..), lookupPos, mapAll, superClosure}
import support.ordmap.{omHasKey}
import support.util.{anyList, dedupBy, filterList, listLen}
import list.{drop, findMap, indexed, takeWhile}
import string.{join}
import types.registry.{regKeyOfTab, regKeyRender}
import types.scopes as Scopes
import map as Map

-- Projections of a slot list.  State holds only `PredicateSlot`s; ids, interfaces and the
-- known vectors are derived on demand, so they cannot disagree.
export
predicateSlotIds : List PredicateSlot -> List Int
predicateSlotIds slots =
  filterMap
    (s => match s.psBoundIds
      [] => None
      id :: _ => Some id)
    slots

-- `idx` is the first-wins index `funPredicateSlotsIdxRef` mirrors from `funPredicateSlotsRef`.
export
lookupPredicateSlots : String ->
  PredicateSlotIndex ->
  Option (List PredicateSlot)
lookupPredicateSlots k idx = predicateSlotIndexLookup k idx

export
predicateSlotIdsAt : String -> PredicateSlotIndex -> List Int
predicateSlotIdsAt name idx =
  predicateSlotIds (optionOr [] (predicateSlotIndexLookup name idx))

-- The evidence a given is: the dictionary parameter it was declared for, or the
-- projection of one onto a superinterface.
export
givenEvidence : GivenEntry -> SolverEvidence
givenEvidence g = match g.geProvenance
  DirectGiven => GivenEvidence g.geBinder
  ProjectedGiven parent path => SuperclassEvidence parent path

givenTraceKind : GivenEntry -> AssumptionTraceKind
givenTraceKind g = match g.geProvenance
  DirectGiven => ATDirectPredicate
  ProjectedGiven _ _ => ATSuperclassProjection

-- The route a given lowers to, reading a binder's parameter as [paramRoute] renders it:
-- a superinterface is a field of its parent's dictionary, so its route projects the
-- parent's parameter and never selects the super again.
export
givenEntryRoute : GraphCtx -> GivenEntry -> (String -> Route) -> Route
givenEntryRoute gctx g paramRoute = match g.geProvenance
  DirectGiven => paramRoute (renderEvidenceBinder gctx g.geBinder)
  ProjectedGiven parent path =>
    RProj (paramRoute (renderEvidenceBinder gctx parent)) path

export
projectedGivenOf : GraphCtx -> EvidenceBinderId -> List Int -> Option GivenEntry
projectedGivenOf gctx parent path =
  find
    (g => g.geProvenance == ProjectedGiven parent path)
    (givensOfScope gctx (Scopes.scopeOrdinal (Scopes.binderScope parent)))

export
noteAssumption : GraphCtx -> ScopeId -> GivenEntry -> Unit
noteAssumption gctx scope g = match gctx.trace
  Some sink =>
    if sink.tsAssumptionEnabled then
      sink.tsAssumptionEntries :=
        AssumptionTraceEntry {
            atGoalScope = scope,
            atBinder = match g.geProvenance
              DirectGiven => g.geBinder
              ProjectedGiven parent _ => parent,
            atKind = givenTraceKind g,
          }
          :: sink.tsAssumptionEntries.value
  None => ()

-- The givens declared in the scope of ordinal [i], newest first.
givensOfScope : GraphCtx -> Int -> List GivenEntry
givensOfScope gctx i = match Map.get i gctx.graphRun.gGiven.value
  Some givens => givens.sgAll
  None => []

-- The givens on [scope]'s chain whose interface is declared as [iface], in the order of
-- `givensOnChain`.
givensOfIface : GraphCtx -> IfaceRef -> ScopeId -> List GivenEntry
givensOfIface gctx iface scope =
  let store = gctx.graphRun.gGiven.value
  flatMap
    (i => match Map.get i store
      -- The key is minted here and not once above: most chains declare no given.
      Some givens => optionOr [] (Map.get (oblIfaceKey iface) givens.sgByIface)
      None => [])
    (Scopes.visibleChain (currentScopeStore gctx ()) scope)

-- The givens a goal posed in [scope] can read: those of [scope] and of each scope around
-- it, innermost first.  A sibling's givens are on no chain but its own.
export
givensOnChain : GraphCtx -> ScopeId -> List GivenEntry
givensOnChain gctx scope =
  flatMap
    (givensOfScope gctx)
    (Scopes.visibleChain (currentScopeStore gctx ()) scope)

-- The predicates given on [scope]'s chain by the scopes inside [outer].
export
slotsGivenWithin : GraphCtx -> ScopeId -> ScopeId -> List PredicateSlot
slotsGivenWithin gctx outer scope =
  let inner =
    takeWhile
      (/= Scopes.scopeOrdinal outer)
      (Scopes.visibleChain (currentScopeStore gctx ()) scope)
  flatMap (i => map (g => g.geSlot) (givensOfScope gctx i)) inner

-- The one write to the given store.
pushGiven : GraphCtx ->
  GivenProvenance ->
  PredicateSlot ->
  EvidenceBinderId ->
  Unit
pushGiven gctx provenance slot binder =
  let i = Scopes.scopeOrdinal (Scopes.binderScope binder)
  let entry = GivenEntry {
    geSlot = slot,
    geBinder = binder,
    geProvenance = provenance,
  }
  let key = oblIfaceKey slot.psIface
  let store = gctx.graphRun.gGiven.value
  let byIface = match Map.get i store
    Some givens => givens.sgByIface
    None => Map.empty
  gctx.graphRun.gGiven :=
    Map.insert
      i
      ScopeGivens {
        sgAll = entry :: givensOfScope gctx i,
        sgByIface =
          Map.insert key (entry :: optionOr [] (Map.get key byIface)) byIface,
      }
      store

export
givenRoute : GraphCtx -> Bool -> EvidenceBinderId -> Route
givenRoute gctx isReturnPosition binder =
  if isReturnPosition then
    RDictFwd (renderEvidenceBinder gctx binder)
  else
    RDict (renderEvidenceBinder gctx binder)

-- Whether [slot] states the predicate [iface args]: the same interface declaration at the
-- same argument vector, position by position.  A slot that records no vector states no
-- predicate, and a prefix, a shared variable or the interface alone is not one.
export
slotStates : IfaceRef -> List Mono -> PredicateSlot -> Bool
slotStates iface args slot = match slot.psArgs
  PSArgsKnown slotArgs =>
    iface.irName /= ""
      && sameIfaceDecl slot.psIface iface
      && monoVecSameGiven slotArgs args
  PSArgsUnknown => False

-- Whether [slot] is of the predicate [iface args] but for rows and authorities.
export
slotHasTypes : IfaceRef -> List Mono -> PredicateSlot -> Bool
slotHasTypes iface args slot = match slot.psArgs
  PSArgsKnown slotArgs =>
    iface.irName /= ""
      && sameIfaceDecl slot.psIface iface
      && map typeArgKey slotArgs == map typeArgKey args
  PSArgsUnknown => False

export
predicateSlotKnownArgs : PredicateSlotArgs -> List Mono
predicateSlotKnownArgs PSArgsUnknown = []
predicateSlotKnownArgs (PSArgsKnown args) = args

export
methodLevelPredicateSlots : ModuleCtx ->
  Ty ->
  SigVars ->
  List (String, Mono) ->
  List PredicateSlot
methodLevelPredicateSlots mctx mty sigVars tvMap =
  map (methodLevelPredicateSlot mctx sigVars tvMap) (methodLevelConstraints mty)

methodLevelPredicateSlot : ModuleCtx ->
  SigVars ->
  List (String, Mono) ->
  Constraint ->
  PredicateSlot
methodLevelPredicateSlot mctx sigVars tvMap c =
  knownPredicateSlot
    IfaceRef { irName = constraintIface c, irOrigin = c.constraintOrigin }
    (map (fromAstTypeE mctx sigVars tvMap) c.constraintArgs)

-- The given that answers the goal [iface args] posed in [scope] (DICT-SEMANTICS §3, the
-- assumption and superinterface rules): one in scope that states the whole predicate,
-- its interface and every argument.  This is the only lookup of a given for a goal.
-- None means that no given answers; a given that shares a variable, an interface or a
-- leading argument with the goal is a different predicate.
--
-- A given at another authority is a different predicate too, as one at another row is
-- (EFFECTS-SEMANTICS §6.9).
export
givenFor : GraphCtx -> IfaceRef -> List Mono -> ScopeId -> Option GivenEntry
givenFor gctx iface args scope =
  find (g => givenAnswers iface args g.geSlot) (givensOfIface gctx iface scope)

-- The context a binder's declaration writes, noted when its body is about to be
-- inferred.  The givens proper are registered once the body is, when the binder's
-- dictionary parameters and the surviving variables they are filed under are known;
-- the predicates themselves are the declaration's, and a scope that closes inside the
-- body already reads its goals' authorities against them (`settleGoalQualifiers`).
-- [context] is an annotation's (`scGives`) or a declaration's.  It is noted with the
-- supers of its predicates: every goal of the body is read against them.
export
stateContext : ModuleCtx -> ScopeId -> StatedContext -> Unit
stateContext mctx scope context =
  if not (isEmpty context.scSlots) then
    mctx.mcCells.statedContextRef :=
      Map.insert
        (Scopes.scopeOrdinal scope)
        { context | scSlots = withSupers mctx context.scSlots }
        mctx.mcCells.statedContextRef.value

-- The vectors a goal [iface args] is held to, one per type: those of the innermost
-- annotation around it that states it, and with none the ones that answer it
-- (`answersAt`).
-- lint-disable-next-line rule-param-clump
export
contextVectorsAt : ModuleCtx ->
  IfaceRef ->
  List Mono ->
  ScopeId ->
  List (List Mono)
contextVectorsAt mctx iface args scope =
  let written =
    statedContextsAt mctx scope
      |> filter (c => not c.scGives)
      |> map (c => vectorsStating (slotStates iface args) c.scSlots)
  optionOrElse
    (_ => answersAt mctx iface args scope)
    (find (vectors => not (isEmpty vectors)) written)

-- The vectors of the goal's types that the innermost annotation around [scope] and inside
-- the open scope writes, where none of them states the goal itself.  The annotation has
-- closed, so the goal is one of them once its rows and authorities are solved.
export
annotatedTypesAt : ModuleCtx ->
  IfaceRef ->
  List Mono ->
  ScopeId ->
  List (List Mono)
annotatedTypesAt mctx iface args scope =
  let stated = mctx.mcCells.statedContextRef.value
  if Map.isEmpty stated then
    []
  else
    let store = currentScopeStore mctx.mcGraph ()
    let open = openScopes mctx
    let written =
      Scopes.visibleChain store scope
        |> takeWhile (i => not (elem i open))
        |> filterMap (i => Map.get i stated)
        |> filter (c => not c.scGives)
        |> map (c => filter (slotHasTypes iface args) c.scSlots)
    match find (slots => not (isEmpty slots)) written
      Some slots if not (any (slotStates iface args) slots) =>
        map (s => predicateSlotKnownArgs s.psArgs) slots
      _ => []

-- The vectors that answer the goal [iface args], one per type: those of the contexts
-- declared on [scope]'s chain and their supers, then those of the givens registered so
-- far.
answersAt : ModuleCtx -> IfaceRef -> List Mono -> ScopeId -> List (List Mono)
answersAt mctx iface args scope =
  vectorsStating
    (slotStates iface args)
    (slotsOfContexts
      mctx
      scope
      (filter (c => c.scGives) (statedContextsAt mctx scope)))

-- Whether one of them answers the goal as it stands: at its types, its rows and its
-- authorities.  One that differs from the goal in an authority the goal can still solve does
-- not answer it yet, as one that differs in a row does not (EFFECTS-SEMANTICS §6.9).
export
answersAsItStands : ModuleCtx -> IfaceRef -> List Mono -> ScopeId -> Bool
answersAsItStands mctx iface args scope =
  anyList
    (vector => evidenceHolds vector args)
    (answersAt mctx iface args scope)

-- The same of the vectors the goal is held to (`contextVectorsAt`).
export
statedAsItStands : ModuleCtx -> IfaceRef -> List Mono -> ScopeId -> Bool
statedAsItStands mctx iface args scope =
  anyList
    (vector => evidenceHolds vector args)
    (contextVectorsAt mctx iface args scope)

-- The type variables that the declarations of the contexts on [scope]'s chain write.  Each
-- is its caller's to choose, so within the body it is no type but itself.
export
contextVarsAt : ModuleCtx -> ScopeId -> List Int
contextVarsAt mctx scope = flatMap monoUnboundIds (contextTypesAt mctx scope)

-- The types that the same declarations write, those of their contexts included.
export
contextTypesAt : ModuleCtx -> ScopeId -> List Mono
contextTypesAt mctx scope =
  flatMap
    (c => c.scTypes ++ flatMap (s => predicateSlotKnownArgs s.psArgs) c.scSlots)
    (statedContextsAt mctx scope)

-- The vector of each predicate of [iface] in the same contexts that the open goal [args]
-- could still become.  One whose every variable is missing from the types its
-- declaration writes (`Sz a => Int -> Int`) is left out: no type in the body can be one
-- of them.  So is one that names a variable only a generalized local's scheme has: its
-- body is inferred, and what it left open is the enclosing scope's, whose types the
-- scheme's variables are not in.
export
ifaceVectorsAt : ModuleCtx ->
  IfaceRef ->
  List Mono ->
  ScopeId ->
  List (List Mono)
ifaceVectorsAt mctx iface args scope =
  let contexts = evidenceContextsAt mctx iface args scope
  let vectors =
    vectorsStating
      (s => iface.irName /= "" && sameIfaceDecl s.psIface iface)
      (slotsOfContexts mctx scope contexts)
  if isEmpty vectors then
    []
  else
    let untyped = untypedVarIds contexts
    let quantified = mctx.mcGraph.graphRun.localAbs.lasQuantified.value
    let goalIds = flatMap monoUnboundIds args
    let isLocals i = omHasKey (intToString i) quantified && not (elem i goalIds)
    filter
      (vector =>
        let ids = flatMap monoUnboundIds vector
        isEmpty ids
          || any (i => not (elem i untyped)) ids && not (any isLocals ids))
      vectors

-- The variables of each context that its declaration's types do not mention.
untypedVarIds : List StatedContext -> List Int
untypedVarIds contexts =
  flatMap
    (c =>
      let typed = flatMap monoUnboundIds c.scTypes
      filter
        (i => not (elem i typed))
        (flatMap
          (s => flatMap monoUnboundIds (predicateSlotKnownArgs s.psArgs))
          c.scSlots))
    contexts

statedContextsAt : ModuleCtx -> ScopeId -> List StatedContext
statedContextsAt mctx scope =
  let stated = mctx.mcCells.statedContextRef.value
  flatMap
    (i => toList (Map.get i stated))
    (Scopes.visibleChain (currentScopeStore mctx.mcGraph ()) scope)

-- Those of them that say what answers the goal [iface args]: an annotation that has closed
-- and states the goal gave it a predicate's rows and authorities, which are chosen like any
-- others at the boundaries around it.
evidenceContextsAt : ModuleCtx ->
  IfaceRef ->
  List Mono ->
  ScopeId ->
  List StatedContext
evidenceContextsAt mctx iface args scope =
  let stated = mctx.mcCells.statedContextRef.value
  if Map.isEmpty stated then
    []
  else
    let open = openScopes mctx
    Scopes.visibleChain (currentScopeStore mctx.mcGraph ()) scope
      |> filterMap (i => match Map.get i stated
        Some c if c.scGives
          || elem i open
          || not (any (givenAnswers iface args) c.scSlots) => Some c
        _ => None)

-- The current scope and those around it.
openScopes : ModuleCtx -> List Int
openScopes mctx = match mctx.mcCells.currentScope.value
  Scopes.ScopeOpen current =>
    Scopes.visibleChain (currentScopeStore mctx.mcGraph ()) current
  Scopes.ScopeClosed => []

-- Whether [args] name a row or an authority that [types], what a declaration writes, do not:
-- one that inference chose and the program's text does not name.  The empty authority, which
-- no declaration can write, is one.
export
hasIndexOutside : List Mono -> List Mono -> Bool
hasIndexOutside types args =
  let indices ts =
    let rows = fold (acc t => effectCells t acc) Map.empty ts
    Map.keys rows ++ Map.keys (fold (acc t => authIdsIn t acc) Map.empty ts)
  let written = indices types
  any (id => not (elem id written)) (indices args) || any hasEmptyAuthority args

hasEmptyAuthority : Mono -> Bool
hasEmptyAuthority t = match normalize t
  TAuth q => isEmptyAuth (authNorm q)
  TApp a b => hasEmptyAuthority a || hasEmptyAuthority b
  TFun a _ b => hasEmptyAuthority a || hasEmptyAuthority b
  TQual a q => hasEmptyAuthority a || isEmptyAuth (authNorm q)
  TVar _ => False
  TCon _ _ => False
  TRigid _ => False
  TEff _ => False

vectorsStating : (PredicateSlot -> Bool) ->
  List PredicateSlot ->
  List (List Mono)
vectorsStating wanted slots =
  dedupBy
    (map oblArgKey >> stringConcat)
    (map (s => predicateSlotKnownArgs s.psArgs) (filter wanted slots))

slotsOfContexts : ModuleCtx ->
  ScopeId ->
  List StatedContext ->
  List PredicateSlot
slotsOfContexts mctx scope contexts =
  flatMap (c => c.scSlots) contexts
    ++ map (g => g.geSlot) (givensOnChain mctx.mcGraph scope)

withSupers : ModuleCtx -> List PredicateSlot -> List PredicateSlot
withSupers mctx slots =
  flatMap (s => s :: map fst (predicateSlotKnownSupers mctx.mcGraph s)) slots

export
goalGivenAt : GraphCtx -> IfaceRef -> List Mono -> ScopeId -> Bool
goalGivenAt gctx iface args scope = isSome (givenFor gctx iface args scope)

-- The method's own `=>` context, given in the body's scope with its supers.
export
publishMethodPredGivens : ModuleCtx ->
  Ty ->
  MethodBodyInstance ->
  ScopeId ->
  Unit
publishMethodPredGivens mctx mty inst scope =
  registerSlotPredGivens
    mctx.mcGraph
    scope
    0
    (methodLevelPredicateSlots mctx mty inst.mbiSigVars inst.mbiNamedVars)

-- The vector of a given on [scope]'s chain that has the types of [iface args] and does
-- not answer it: it states them at another row or authority.  `slotHasTypes` reads a
-- type by its name, so two types of one name are told apart here.
export
givenAtOtherIndex : GraphCtx ->
  IfaceRef ->
  List Mono ->
  ScopeId ->
  Option (List Mono)
givenAtOtherIndex gctx iface args scope =
  findMap
    (g =>
      if slotHasTypes iface args g.geSlot
        && monoVecSameTypes (predicateSlotKnownArgs g.geSlot.psArgs) args
        && not (givenAnswers iface args g.geSlot) then
        Some (predicateSlotKnownArgs g.geSlot.psArgs)
      else
        None)
    (givensOfIface gctx iface scope)

export
givenAnswers : IfaceRef -> List Mono -> PredicateSlot -> Bool
givenAnswers iface args slot =
  slotStates iface args slot
    && evidenceHolds (predicateSlotKnownArgs slot.psArgs) args

-- The predicates [slots] of one binder, given in its scope with their superinterfaces: the
-- nth is the binder's dictionary parameter [base] + n.  A slot's supers share its
-- parameter, since the dictionary it receives carries them (`givenEntryRoute`).  The slots
-- are written last, so a predicate that is a slot itself is read from its own parameter
-- rather than projected from another's.
export
registerSlotPredGivens : GraphCtx ->
  ScopeId ->
  Int ->
  List PredicateSlot ->
  Unit
registerSlotPredGivens gctx scope base slots =
  let named = filterList (p => (snd p).psIface.irName /= "") (indexed slots)
  let binderOf i = Scopes.binderAt scope (base + i)
  each
    ((i, slot) =>
      each
        ((sup, path) =>
          pushGiven gctx (ProjectedGiven (binderOf i) path) sup (binderOf i))
        (predicateSlotKnownSupers gctx slot))
    named
  each ((i, slot) => pushGiven gctx DirectGiven slot (binderOf i)) named

-- The transitive superinterfaces a dictionary for [slot] also supplies, each at its own
-- arguments with its path from the dictionary.  A slot with no vector has none to project.
export
predicateSlotKnownSupers : GraphCtx ->
  PredicateSlot ->
  List (PredicateSlot, List Int)
predicateSlotKnownSupers gctx slot = match slot.psArgs
  PSArgsUnknown => []
  PSArgsKnown args =>
    map
      (n =>
        (knownPredicateSlot n.superIface n.superPayload, drop 1 n.superPath))
      (predicateSupers gctx slot.psIface args)

-- The predicates every dictionary for [iface args] also supplies: its superinterfaces,
-- transitively, each at the arguments its declaration gives it.  One interface reached at
-- two argument vectors is two predicates (`interface C a b requires R a, R b`).
export
predicateSupers : GraphCtx ->
  IfaceRef ->
  List Mono ->
  List (SuperNode (List Mono))
predicateSupers gctx iface args = match superLookup gctx iface
  None | Some (_, []) => []
  _ =>
    filter
      (n => listLen n.superPath > 1)
      (superClosure (superLookup gctx) predicateSuperStep predicateNodeKey [
        (iface, args),
      ])

-- One predicate by interface identity and structural argument vector.
predicateNodeKey : IfaceRef -> List Mono -> String
predicateNodeKey iface monos =
  "\{regKeyRender (regKeyOfTab (oblIfaceKey iface))}|\{join "," (map oblArgKey monos)}"

predicateSuperStep : List String -> List Mono -> Super -> Option (List Mono)
predicateSuperStep typarams args (Super { superParams = params, ... })
  | listLen args /= listLen typarams = None
  | otherwise = mapAll (p => lookupPos p typarams args) params

-- The slot that states the predicate [iface args].
export
knownPredicateSlot : IfaceRef -> List Mono -> PredicateSlot
knownPredicateSlot iface args = PredicateSlot {
  psIface = iface,
  psArgs = PSArgsKnown args,
  psBoundIds = dedupI (flatMap monoTyvarIds args),
}
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_types") ((mem "GraphCtx" false) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "GivenEntry" true) (mem "GivenProvenance" true) (mem "ScopeGivens" true) (mem "PredicateSlot" true) (mem "PredicateSlotArgs" true))))
(DUse false (UseGroup ("types" "tc_class_env") ((mem "superLookup" false))))
(DUse false (UseGroup ("types" "tc_trace") ((mem "AssumptionTraceEntry" true) (mem "AssumptionTraceKind" true))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "SigVars" false))))
(DUse false (UseGroup ("types" "tc_boundary_goals") ((mem "StatedContext" true))))
(DUse false (UseGroup ("types" "tc_decls_types") ((mem "fromAstTypeE" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "currentScopeStore" false) (mem "renderEvidenceBinder" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "dedupI" false) (mem "authIdsIn" false) (mem "effectCells" false) (mem "evidenceHolds" false) (mem "monoTyvarIds" false) (mem "monoUnboundIds" false) (mem "monoVecSameGiven" false) (mem "monoVecSameTypes" false) (mem "oblArgKey" false) (mem "typeArgKey" false))))
(DUse false (UseGroup ("types" "tc_bodies") ((mem "MethodBodyInstance" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "oblIfaceKey" false) (mem "sameIfaceDecl" false))))
(DUse false (UseGroup ("types" "tc_slot_tables") ((mem "PredicateSlotIndex" false) (mem "predicateSlotIndexLookup" false))))
(DUse false (UseGroup ("types" "tc_decls") ((mem "constraintIface" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "methodLevelConstraints" false) (mem "Constraint" true) (mem "Route" true) (mem "Super" true) (mem "Ty" true))))
(DUse false (UseGroup ("types" "evidence") ((mem "EvidenceBinderId" true) (mem "ScopeId" true) (mem "SolverEvidence" true))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "authNorm" false) (mem "isEmptyAuth" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "superclass") ((mem "SuperNode" true) (mem "lookupPos" false) (mem "mapAll" false) (mem "superClosure" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omHasKey" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "dedupBy" false) (mem "filterList" false) (mem "listLen" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "findMap" false) (mem "indexed" false) (mem "takeWhile" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("types" "registry") ((mem "regKeyOfTab" false) (mem "regKeyRender" false))))
(DUse false (UseAlias ("types" "scopes") "Scopes"))
(DUse false (UseAlias ("map") "Map"))
(DTypeSig true "predicateSlotIds" (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "predicateSlotIds" ((PVar "slots")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "s")) (EMatch (EFieldAccess (EVar "s") "psBoundIds") (arm (PList) () (EVar "None")) (arm (PCons (PVar "id") PWild) () (EApp (EVar "Some") (EVar "id")))))) (EVar "slots")))
(DTypeSig true "lookupPredicateSlots" (TyFun (TyCon "String") (TyFun (TyCon "PredicateSlotIndex") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))))
(DFunDef false "lookupPredicateSlots" ((PVar "k") (PVar "idx")) (EApp (EApp (EVar "predicateSlotIndexLookup") (EVar "k")) (EVar "idx")))
(DTypeSig true "predicateSlotIdsAt" (TyFun (TyCon "String") (TyFun (TyCon "PredicateSlotIndex") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "predicateSlotIdsAt" ((PVar "name") (PVar "idx")) (EApp (EVar "predicateSlotIds") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "predicateSlotIndexLookup") (EVar "name")) (EVar "idx")))))
(DTypeSig true "givenEvidence" (TyFun (TyCon "GivenEntry") (TyCon "SolverEvidence")))
(DFunDef false "givenEvidence" ((PVar "g")) (EMatch (EFieldAccess (EVar "g") "geProvenance") (arm (PCon "DirectGiven") () (EApp (EVar "GivenEvidence") (EFieldAccess (EVar "g") "geBinder"))) (arm (PCon "ProjectedGiven" (PVar "parent") (PVar "path")) () (EApp (EApp (EVar "SuperclassEvidence") (EVar "parent")) (EVar "path")))))
(DTypeSig false "givenTraceKind" (TyFun (TyCon "GivenEntry") (TyCon "AssumptionTraceKind")))
(DFunDef false "givenTraceKind" ((PVar "g")) (EMatch (EFieldAccess (EVar "g") "geProvenance") (arm (PCon "DirectGiven") () (EVar "ATDirectPredicate")) (arm (PCon "ProjectedGiven" PWild PWild) () (EVar "ATSuperclassProjection"))))
(DTypeSig true "givenEntryRoute" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "GivenEntry") (TyFun (TyFun (TyCon "String") (TyCon "Route")) (TyCon "Route")))))
(DFunDef false "givenEntryRoute" ((PVar "gctx") (PVar "g") (PVar "paramRoute")) (EMatch (EFieldAccess (EVar "g") "geProvenance") (arm (PCon "DirectGiven") () (EApp (EVar "paramRoute") (EApp (EApp (EVar "renderEvidenceBinder") (EVar "gctx")) (EFieldAccess (EVar "g") "geBinder")))) (arm (PCon "ProjectedGiven" (PVar "parent") (PVar "path")) () (EApp (EApp (EVar "RProj") (EApp (EVar "paramRoute") (EApp (EApp (EVar "renderEvidenceBinder") (EVar "gctx")) (EVar "parent")))) (EVar "path")))))
(DTypeSig true "projectedGivenOf" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "EvidenceBinderId") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "GivenEntry"))))))
(DFunDef false "projectedGivenOf" ((PVar "gctx") (PVar "parent") (PVar "path")) (EApp (EApp (EVar "find") (ELam ((PVar "g")) (EBinOp "==" (EFieldAccess (EVar "g") "geProvenance") (EApp (EApp (EVar "ProjectedGiven") (EVar "parent")) (EVar "path"))))) (EApp (EApp (EVar "givensOfScope") (EVar "gctx")) (EApp (EVar "Scopes.scopeOrdinal") (EApp (EVar "Scopes.binderScope") (EVar "parent"))))))
(DTypeSig true "noteAssumption" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "GivenEntry") (TyCon "Unit")))))
(DFunDef false "noteAssumption" ((PVar "gctx") (PVar "scope") (PVar "g")) (EMatch (EFieldAccess (EVar "gctx") "trace") (arm (PCon "Some" (PVar "sink")) () (EIf (EFieldAccess (EVar "sink") "tsAssumptionEnabled") (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sink") "tsAssumptionEntries")) (EBinOp "::" (ERecordCreate "AssumptionTraceEntry" ((fa "atGoalScope" (EVar "scope")) (fa "atBinder" (EMatch (EFieldAccess (EVar "g") "geProvenance") (arm (PCon "DirectGiven") () (EFieldAccess (EVar "g") "geBinder")) (arm (PCon "ProjectedGiven" (PVar "parent") PWild) () (EVar "parent")))) (fa "atKind" (EApp (EVar "givenTraceKind") (EVar "g"))))) (EFieldAccess (EFieldAccess (EVar "sink") "tsAssumptionEntries") "value"))) (ELit LUnit))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "givensOfScope" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "GivenEntry")))))
(DFunDef false "givensOfScope" ((PVar "gctx") (PVar "i")) (EMatch (EApp (EApp (EVar "Map.get") (EVar "i")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "gGiven") "value")) (arm (PCon "Some" (PVar "givens")) () (EFieldAccess (EVar "givens") "sgAll")) (arm (PCon "None") () (EListLit))))
(DTypeSig false "givensOfIface" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "ScopeId") (TyApp (TyCon "List") (TyCon "GivenEntry"))))))
(DFunDef false "givensOfIface" ((PVar "gctx") (PVar "iface") (PVar "scope")) (EBlock (DoLet false false (PVar "store") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "gGiven") "value")) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "i")) (EMatch (EApp (EApp (EVar "Map.get") (EVar "i")) (EVar "store")) (arm (PCon "Some" (PVar "givens")) () (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "Map.get") (EApp (EVar "oblIfaceKey") (EVar "iface"))) (EFieldAccess (EVar "givens") "sgByIface")))) (arm (PCon "None") () (EListLit))))) (EApp (EApp (EVar "Scopes.visibleChain") (EApp (EApp (EVar "currentScopeStore") (EVar "gctx")) (ELit LUnit))) (EVar "scope"))))))
(DTypeSig true "givensOnChain" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ScopeId") (TyApp (TyCon "List") (TyCon "GivenEntry")))))
(DFunDef false "givensOnChain" ((PVar "gctx") (PVar "scope")) (EApp (EApp (EVar "flatMap") (EApp (EVar "givensOfScope") (EVar "gctx"))) (EApp (EApp (EVar "Scopes.visibleChain") (EApp (EApp (EVar "currentScopeStore") (EVar "gctx")) (ELit LUnit))) (EVar "scope"))))
(DTypeSig true "slotsGivenWithin" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "ScopeId") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))))
(DFunDef false "slotsGivenWithin" ((PVar "gctx") (PVar "outer") (PVar "scope")) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EApp (EVar "Scopes.scopeOrdinal") (EVar "outer"))))) (EApp (EApp (EVar "Scopes.visibleChain") (EApp (EApp (EVar "currentScopeStore") (EVar "gctx")) (ELit LUnit))) (EVar "scope")))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "i")) (EApp (EApp (EVar "map") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "geSlot"))) (EApp (EApp (EVar "givensOfScope") (EVar "gctx")) (EVar "i"))))) (EVar "inner")))))
(DTypeSig false "pushGiven" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "GivenProvenance") (TyFun (TyCon "PredicateSlot") (TyFun (TyCon "EvidenceBinderId") (TyCon "Unit"))))))
(DFunDef false "pushGiven" ((PVar "gctx") (PVar "provenance") (PVar "slot") (PVar "binder")) (EBlock (DoLet false false (PVar "i") (EApp (EVar "Scopes.scopeOrdinal") (EApp (EVar "Scopes.binderScope") (EVar "binder")))) (DoLet false false (PVar "entry") (ERecordCreate "GivenEntry" ((fa "geSlot" (EVar "slot")) (fa "geBinder" (EVar "binder")) (fa "geProvenance" (EVar "provenance"))))) (DoLet false false (PVar "key") (EApp (EVar "oblIfaceKey") (EFieldAccess (EVar "slot") "psIface"))) (DoLet false false (PVar "store") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "gGiven") "value")) (DoLet false false (PVar "byIface") (EMatch (EApp (EApp (EVar "Map.get") (EVar "i")) (EVar "store")) (arm (PCon "Some" (PVar "givens")) () (EFieldAccess (EVar "givens") "sgByIface")) (arm (PCon "None") () (EVar "Map.empty")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "gGiven")) (EApp (EApp (EApp (EVar "Map.insert") (EVar "i")) (ERecordCreate "ScopeGivens" ((fa "sgAll" (EBinOp "::" (EVar "entry") (EApp (EApp (EVar "givensOfScope") (EVar "gctx")) (EVar "i")))) (fa "sgByIface" (EApp (EApp (EApp (EVar "Map.insert") (EVar "key")) (EBinOp "::" (EVar "entry") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "Map.get") (EVar "key")) (EVar "byIface"))))) (EVar "byIface")))))) (EVar "store"))))))
(DTypeSig true "givenRoute" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "EvidenceBinderId") (TyCon "Route")))))
(DFunDef false "givenRoute" ((PVar "gctx") (PVar "isReturnPosition") (PVar "binder")) (EIf (EVar "isReturnPosition") (EApp (EVar "RDictFwd") (EApp (EApp (EVar "renderEvidenceBinder") (EVar "gctx")) (EVar "binder"))) (EApp (EVar "RDict") (EApp (EApp (EVar "renderEvidenceBinder") (EVar "gctx")) (EVar "binder")))))
(DTypeSig true "slotStates" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "PredicateSlot") (TyCon "Bool")))))
(DFunDef false "slotStates" ((PVar "iface") (PVar "args") (PVar "slot")) (EMatch (EFieldAccess (EVar "slot") "psArgs") (arm (PCon "PSArgsKnown" (PVar "slotArgs")) () (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "iface") "irName") (ELit (LString ""))) (EApp (EApp (EVar "sameIfaceDecl") (EFieldAccess (EVar "slot") "psIface")) (EVar "iface"))) (EApp (EApp (EVar "monoVecSameGiven") (EVar "slotArgs")) (EVar "args")))) (arm (PCon "PSArgsUnknown") () (EVar "False"))))
(DTypeSig true "slotHasTypes" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "PredicateSlot") (TyCon "Bool")))))
(DFunDef false "slotHasTypes" ((PVar "iface") (PVar "args") (PVar "slot")) (EMatch (EFieldAccess (EVar "slot") "psArgs") (arm (PCon "PSArgsKnown" (PVar "slotArgs")) () (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "iface") "irName") (ELit (LString ""))) (EApp (EApp (EVar "sameIfaceDecl") (EFieldAccess (EVar "slot") "psIface")) (EVar "iface"))) (EBinOp "==" (EApp (EApp (EVar "map") (EVar "typeArgKey")) (EVar "slotArgs")) (EApp (EApp (EVar "map") (EVar "typeArgKey")) (EVar "args"))))) (arm (PCon "PSArgsUnknown") () (EVar "False"))))
(DTypeSig true "predicateSlotKnownArgs" (TyFun (TyCon "PredicateSlotArgs") (TyApp (TyCon "List") (TyCon "Mono"))))
(DFunDef false "predicateSlotKnownArgs" ((PCon "PSArgsUnknown")) (EListLit))
(DFunDef false "predicateSlotKnownArgs" ((PCon "PSArgsKnown" (PVar "args"))) (EVar "args"))
(DTypeSig true "methodLevelPredicateSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "PredicateSlot")))))))
(DFunDef false "methodLevelPredicateSlots" ((PVar "mctx") (PVar "mty") (PVar "sigVars") (PVar "tvMap")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "methodLevelPredicateSlot") (EVar "mctx")) (EVar "sigVars")) (EVar "tvMap"))) (EApp (EVar "methodLevelConstraints") (EVar "mty"))))
(DTypeSig false "methodLevelPredicateSlot" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Constraint") (TyCon "PredicateSlot"))))))
(DFunDef false "methodLevelPredicateSlot" ((PVar "mctx") (PVar "sigVars") (PVar "tvMap") (PVar "c")) (EApp (EApp (EVar "knownPredicateSlot") (ERecordCreate "IfaceRef" ((fa "irName" (EApp (EVar "constraintIface") (EVar "c"))) (fa "irOrigin" (EFieldAccess (EVar "c") "constraintOrigin"))))) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "sigVars")) (EVar "tvMap"))) (EFieldAccess (EVar "c") "constraintArgs"))))
(DTypeSig true "givenFor" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyApp (TyCon "Option") (TyCon "GivenEntry")))))))
(DFunDef false "givenFor" ((PVar "gctx") (PVar "iface") (PVar "args") (PVar "scope")) (EApp (EApp (EVar "find") (ELam ((PVar "g")) (EApp (EApp (EApp (EVar "givenAnswers") (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "g") "geSlot")))) (EApp (EApp (EApp (EVar "givensOfIface") (EVar "gctx")) (EVar "iface")) (EVar "scope"))))
(DTypeSig true "stateContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "StatedContext") (TyCon "Unit")))))
(DFunDef false "stateContext" ((PVar "mctx") (PVar "scope") (PVar "context")) (EIf (EApp (EVar "not") (EApp (EVar "isEmpty") (EFieldAccess (EVar "context") "scSlots"))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "statedContextRef")) (EApp (EApp (EApp (EVar "Map.insert") (EApp (EVar "Scopes.scopeOrdinal") (EVar "scope"))) (ERecordUpdate (EVar "context") ((fa "scSlots" (EApp (EApp (EVar "withSupers") (EVar "mctx")) (EFieldAccess (EVar "context") "scSlots")))))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "statedContextRef") "value"))) (ELit LUnit)))
(DTypeSig true "contextVectorsAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "contextVectorsAt" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "scope")) (EBlock (DoLet false false (PVar "written") (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "statedContextsAt") (EVar "mctx")) (EVar "scope")) (EApp (EVar "filter") (ELam ((PVar "c")) (EApp (EVar "not") (EFieldAccess (EVar "c") "scGives"))))) (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EApp (EVar "vectorsStating") (EApp (EApp (EVar "slotStates") (EVar "iface")) (EVar "args"))) (EFieldAccess (EVar "c") "scSlots")))))) (DoExpr (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "answersAt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope")))) (EApp (EApp (EVar "find") (ELam ((PVar "vectors")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "vectors"))))) (EVar "written"))))))
(DTypeSig true "annotatedTypesAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "annotatedTypesAt" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "scope")) (EBlock (DoLet false false (PVar "stated") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "statedContextRef") "value")) (DoExpr (EIf (EApp (EVar "Map.isEmpty") (EVar "stated")) (EListLit) (EBlock (DoLet false false (PVar "store") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (DoLet false false (PVar "open") (EApp (EVar "openScopes") (EVar "mctx"))) (DoLet false false (PVar "written") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "Scopes.visibleChain") (EVar "store")) (EVar "scope")) (EApp (EVar "takeWhile") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "i")) (EVar "open")))))) (EApp (EVar "filterMap") (ELam ((PVar "i")) (EApp (EApp (EVar "Map.get") (EVar "i")) (EVar "stated"))))) (EApp (EVar "filter") (ELam ((PVar "c")) (EApp (EVar "not") (EFieldAccess (EVar "c") "scGives"))))) (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EApp (EVar "filter") (EApp (EApp (EVar "slotHasTypes") (EVar "iface")) (EVar "args"))) (EFieldAccess (EVar "c") "scSlots")))))) (DoExpr (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "slots")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "slots"))))) (EVar "written")) (arm (PCon "Some" (PVar "slots")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "any") (EApp (EApp (EVar "slotStates") (EVar "iface")) (EVar "args"))) (EVar "slots"))))) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EVar "s") "psArgs")))) (EVar "slots"))) (arm PWild () (EListLit)))))))))
(DTypeSig false "answersAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "answersAt" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "scope")) (EApp (EApp (EVar "vectorsStating") (EApp (EApp (EVar "slotStates") (EVar "iface")) (EVar "args"))) (EApp (EApp (EApp (EVar "slotsOfContexts") (EVar "mctx")) (EVar "scope")) (EApp (EApp (EVar "filter") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "scGives"))) (EApp (EApp (EVar "statedContextsAt") (EVar "mctx")) (EVar "scope"))))))
(DTypeSig true "answersAsItStands" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyCon "Bool"))))))
(DFunDef false "answersAsItStands" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "scope")) (EApp (EApp (EVar "anyList") (ELam ((PVar "vector")) (EApp (EApp (EVar "evidenceHolds") (EVar "vector")) (EVar "args")))) (EApp (EApp (EApp (EApp (EVar "answersAt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope"))))
(DTypeSig true "statedAsItStands" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyCon "Bool"))))))
(DFunDef false "statedAsItStands" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "scope")) (EApp (EApp (EVar "anyList") (ELam ((PVar "vector")) (EApp (EApp (EVar "evidenceHolds") (EVar "vector")) (EVar "args")))) (EApp (EApp (EApp (EApp (EVar "contextVectorsAt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope"))))
(DTypeSig true "contextVarsAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "contextVarsAt" ((PVar "mctx") (PVar "scope")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EApp (EApp (EVar "contextTypesAt") (EVar "mctx")) (EVar "scope"))))
(DTypeSig true "contextTypesAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "contextTypesAt" ((PVar "mctx") (PVar "scope")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EBinOp "++" (EFieldAccess (EVar "c") "scTypes") (EApp (EApp (EVar "flatMap") (ELam ((PVar "s")) (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EVar "s") "psArgs")))) (EFieldAccess (EVar "c") "scSlots"))))) (EApp (EApp (EVar "statedContextsAt") (EVar "mctx")) (EVar "scope"))))
(DTypeSig true "ifaceVectorsAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "ifaceVectorsAt" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "scope")) (EBlock (DoLet false false (PVar "contexts") (EApp (EApp (EApp (EApp (EVar "evidenceContextsAt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope"))) (DoLet false false (PVar "vectors") (EApp (EApp (EVar "vectorsStating") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "iface") "irName") (ELit (LString ""))) (EApp (EApp (EVar "sameIfaceDecl") (EFieldAccess (EVar "s") "psIface")) (EVar "iface"))))) (EApp (EApp (EApp (EVar "slotsOfContexts") (EVar "mctx")) (EVar "scope")) (EVar "contexts")))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "vectors")) (EListLit) (EBlock (DoLet false false (PVar "untyped") (EApp (EVar "untypedVarIds") (EVar "contexts"))) (DoLet false false (PVar "quantified") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "localAbs") "lasQuantified") "value")) (DoLet false false (PVar "goalIds") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (DoLet false true (PVar "isLocals") (ELam ((PVar "i")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "quantified")) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "i")) (EVar "goalIds")))))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "vector")) (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "vector"))) (DoExpr (EBinOp "||" (EApp (EVar "isEmpty") (EVar "ids")) (EBinOp "&&" (EApp (EApp (EVar "any") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "i")) (EVar "untyped"))))) (EVar "ids")) (EApp (EVar "not") (EApp (EApp (EVar "any") (EVar "isLocals")) (EVar "ids"))))))))) (EVar "vectors"))))))))
(DTypeSig false "untypedVarIds" (TyFun (TyApp (TyCon "List") (TyCon "StatedContext")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "untypedVarIds" ((PVar "contexts")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EBlock (DoLet false false (PVar "typed") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EFieldAccess (EVar "c") "scTypes"))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "i")) (EVar "typed"))))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "s")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EVar "s") "psArgs"))))) (EFieldAccess (EVar "c") "scSlots"))))))) (EVar "contexts")))
(DTypeSig false "statedContextsAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyApp (TyCon "List") (TyCon "StatedContext")))))
(DFunDef false "statedContextsAt" ((PVar "mctx") (PVar "scope")) (EBlock (DoLet false false (PVar "stated") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "statedContextRef") "value")) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "i")) (EApp (EVar "toList") (EApp (EApp (EVar "Map.get") (EVar "i")) (EVar "stated"))))) (EApp (EApp (EVar "Scopes.visibleChain") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EVar "scope"))))))
(DTypeSig false "evidenceContextsAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyApp (TyCon "List") (TyCon "StatedContext")))))))
(DFunDef false "evidenceContextsAt" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "scope")) (EBlock (DoLet false false (PVar "stated") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "statedContextRef") "value")) (DoExpr (EIf (EApp (EVar "Map.isEmpty") (EVar "stated")) (EListLit) (EBlock (DoLet false false (PVar "open") (EApp (EVar "openScopes") (EVar "mctx"))) (DoExpr (EBinOp "|>" (EApp (EApp (EVar "Scopes.visibleChain") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EVar "scope")) (EApp (EVar "filterMap") (ELam ((PVar "i")) (EMatch (EApp (EApp (EVar "Map.get") (EVar "i")) (EVar "stated")) (arm (PCon "Some" (PVar "c")) ((GBool (EBinOp "||" (EBinOp "||" (EFieldAccess (EVar "c") "scGives") (EApp (EApp (EVar "elem") (EVar "i")) (EVar "open"))) (EApp (EVar "not") (EApp (EApp (EVar "any") (EApp (EApp (EVar "givenAnswers") (EVar "iface")) (EVar "args"))) (EFieldAccess (EVar "c") "scSlots")))))) (EApp (EVar "Some") (EVar "c"))) (arm PWild () (EVar "None"))))))))))))
(DTypeSig false "openScopes" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "openScopes" ((PVar "mctx")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentScope") "value") (arm (PCon "Scopes.ScopeOpen" (PVar "current")) () (EApp (EApp (EVar "Scopes.visibleChain") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EVar "current"))) (arm (PCon "Scopes.ScopeClosed") () (EListLit))))
(DTypeSig true "hasIndexOutside" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "hasIndexOutside" ((PVar "types") (PVar "args")) (EBlock (DoLet false true (PVar "indices") (ELam ((PVar "ts")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "effectCells") (EVar "t")) (EVar "acc")))) (EVar "Map.empty")) (EVar "ts"))) (DoExpr (EBinOp "++" (EApp (EVar "Map.keys") (EVar "rows")) (EApp (EVar "Map.keys") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "authIdsIn") (EVar "t")) (EVar "acc")))) (EVar "Map.empty")) (EVar "ts")))))))) (DoLet false false (PVar "written") (EApp (EVar "indices") (EVar "types"))) (DoExpr (EBinOp "||" (EApp (EApp (EVar "any") (ELam ((PVar "id")) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "id")) (EVar "written"))))) (EApp (EVar "indices") (EVar "args"))) (EApp (EApp (EVar "any") (EVar "hasEmptyAuthority")) (EVar "args"))))))
(DTypeSig false "hasEmptyAuthority" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "hasEmptyAuthority" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TAuth" (PVar "q")) () (EApp (EVar "isEmptyAuth") (EApp (EVar "authNorm") (EVar "q")))) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EBinOp "||" (EApp (EVar "hasEmptyAuthority") (EVar "a")) (EApp (EVar "hasEmptyAuthority") (EVar "b")))) (arm (PCon "TFun" (PVar "a") PWild (PVar "b")) () (EBinOp "||" (EApp (EVar "hasEmptyAuthority") (EVar "a")) (EApp (EVar "hasEmptyAuthority") (EVar "b")))) (arm (PCon "TQual" (PVar "a") (PVar "q")) () (EBinOp "||" (EApp (EVar "hasEmptyAuthority") (EVar "a")) (EApp (EVar "isEmptyAuth") (EApp (EVar "authNorm") (EVar "q"))))) (arm (PCon "TVar" PWild) () (EVar "False")) (arm (PCon "TCon" PWild PWild) () (EVar "False")) (arm (PCon "TRigid" PWild) () (EVar "False")) (arm (PCon "TEff" PWild) () (EVar "False"))))
(DTypeSig false "vectorsStating" (TyFun (TyFun (TyCon "PredicateSlot") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "vectorsStating" ((PVar "wanted") (PVar "slots")) (EApp (EApp (EVar "dedupBy") (EBinOp ">>" (EApp (EVar "map") (EVar "oblArgKey")) (EVar "stringConcat"))) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EVar "s") "psArgs")))) (EApp (EApp (EVar "filter") (EVar "wanted")) (EVar "slots")))))
(DTypeSig false "slotsOfContexts" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyCon "StatedContext")) (TyApp (TyCon "List") (TyCon "PredicateSlot"))))))
(DFunDef false "slotsOfContexts" ((PVar "mctx") (PVar "scope") (PVar "contexts")) (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "scSlots"))) (EVar "contexts")) (EApp (EApp (EVar "map") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "geSlot"))) (EApp (EApp (EVar "givensOnChain") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "scope")))))
(DTypeSig false "withSupers" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyCon "PredicateSlot")))))
(DFunDef false "withSupers" ((PVar "mctx") (PVar "slots")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "s")) (EBinOp "::" (EVar "s") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "predicateSlotKnownSupers") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "s")))))) (EVar "slots")))
(DTypeSig true "goalGivenAt" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyCon "Bool"))))))
(DFunDef false "goalGivenAt" ((PVar "gctx") (PVar "iface") (PVar "args") (PVar "scope")) (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EVar "givenFor") (EVar "gctx")) (EVar "iface")) (EVar "args")) (EVar "scope"))))
(DTypeSig true "publishMethodPredGivens" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyFun (TyCon "MethodBodyInstance") (TyFun (TyCon "ScopeId") (TyCon "Unit"))))))
(DFunDef false "publishMethodPredGivens" ((PVar "mctx") (PVar "mty") (PVar "inst") (PVar "scope")) (EApp (EApp (EApp (EApp (EVar "registerSlotPredGivens") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "scope")) (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EVar "methodLevelPredicateSlots") (EVar "mctx")) (EVar "mty")) (EFieldAccess (EVar "inst") "mbiSigVars")) (EFieldAccess (EVar "inst") "mbiNamedVars"))))
(DTypeSig true "givenAtOtherIndex" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "givenAtOtherIndex" ((PVar "gctx") (PVar "iface") (PVar "args") (PVar "scope")) (EApp (EApp (EVar "findMap") (ELam ((PVar "g")) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EApp (EVar "slotHasTypes") (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "g") "geSlot")) (EApp (EApp (EVar "monoVecSameTypes") (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EFieldAccess (EVar "g") "geSlot") "psArgs"))) (EVar "args"))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "givenAnswers") (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "g") "geSlot")))) (EApp (EVar "Some") (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EFieldAccess (EVar "g") "geSlot") "psArgs"))) (EVar "None")))) (EApp (EApp (EApp (EVar "givensOfIface") (EVar "gctx")) (EVar "iface")) (EVar "scope"))))
(DTypeSig true "givenAnswers" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "PredicateSlot") (TyCon "Bool")))))
(DFunDef false "givenAnswers" ((PVar "iface") (PVar "args") (PVar "slot")) (EBinOp "&&" (EApp (EApp (EApp (EVar "slotStates") (EVar "iface")) (EVar "args")) (EVar "slot")) (EApp (EApp (EVar "evidenceHolds") (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EVar "slot") "psArgs"))) (EVar "args"))))
(DTypeSig true "registerSlotPredGivens" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyCon "Unit"))))))
(DFunDef false "registerSlotPredGivens" ((PVar "gctx") (PVar "scope") (PVar "base") (PVar "slots")) (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EBinOp "/=" (EFieldAccess (EFieldAccess (EApp (EVar "snd") (EVar "p")) "psIface") "irName") (ELit (LString ""))))) (EApp (EVar "indexed") (EVar "slots")))) (DoLet false true (PVar "binderOf") (ELam ((PVar "i")) (EApp (EApp (EVar "Scopes.binderAt") (EVar "scope")) (EBinOp "+" (EVar "base") (EVar "i"))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "i") (PVar "slot"))) (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "sup") (PVar "path"))) (EApp (EApp (EApp (EApp (EVar "pushGiven") (EVar "gctx")) (EApp (EApp (EVar "ProjectedGiven") (EApp (EVar "binderOf") (EVar "i"))) (EVar "path"))) (EVar "sup")) (EApp (EVar "binderOf") (EVar "i"))))) (EApp (EApp (EVar "predicateSlotKnownSupers") (EVar "gctx")) (EVar "slot"))))) (EVar "named"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "i") (PVar "slot"))) (EApp (EApp (EApp (EApp (EVar "pushGiven") (EVar "gctx")) (EVar "DirectGiven")) (EVar "slot")) (EApp (EVar "binderOf") (EVar "i"))))) (EVar "named")))))
(DTypeSig true "predicateSlotKnownSupers" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "PredicateSlot") (TyApp (TyCon "List") (TyTuple (TyCon "PredicateSlot") (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "predicateSlotKnownSupers" ((PVar "gctx") (PVar "slot")) (EMatch (EFieldAccess (EVar "slot") "psArgs") (arm (PCon "PSArgsUnknown") () (EListLit)) (arm (PCon "PSArgsKnown" (PVar "args")) () (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EApp (EApp (EVar "knownPredicateSlot") (EFieldAccess (EVar "n") "superIface")) (EFieldAccess (EVar "n") "superPayload")) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EFieldAccess (EVar "n") "superPath"))))) (EApp (EApp (EApp (EVar "predicateSupers") (EVar "gctx")) (EFieldAccess (EVar "slot") "psIface")) (EVar "args"))))))
(DTypeSig true "predicateSupers" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyApp (TyCon "SuperNode") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "predicateSupers" ((PVar "gctx") (PVar "iface") (PVar "args")) (EMatch (EApp (EApp (EVar "superLookup") (EVar "gctx")) (EVar "iface")) (arm (POr (PCon "None") (PCon "Some" (PTuple PWild (PList)))) () (EListLit)) (arm PWild () (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EBinOp ">" (EApp (EVar "listLen") (EFieldAccess (EVar "n") "superPath")) (ELit (LInt 1))))) (EApp (EApp (EApp (EApp (EVar "superClosure") (EApp (EVar "superLookup") (EVar "gctx"))) (EVar "predicateSuperStep")) (EVar "predicateNodeKey")) (EListLit (ETuple (EVar "iface") (EVar "args"))))))))
(DTypeSig false "predicateNodeKey" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String"))))
(DFunDef false "predicateNodeKey" ((PVar "iface") (PVar "monos")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "regKeyRender") (EApp (EVar "regKeyOfTab") (EApp (EVar "oblIfaceKey") (EVar "iface")))))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EVar "map") (EVar "oblArgKey")) (EVar "monos"))))) (ELit (LString ""))))
(DTypeSig false "predicateSuperStep" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "Super") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "predicateSuperStep" ((PVar "typarams") (PVar "args") (PRec "Super" ((rf "superParams" (PVar "params"))) true)) (EIf (EBinOp "/=" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EVar "typarams"))) (EVar "None") (EIf (EVar "otherwise") (EApp (EApp (EVar "mapAll") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "lookupPos") (EVar "p")) (EVar "typarams")) (EVar "args")))) (EVar "params")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "knownPredicateSlot" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "PredicateSlot"))))
(DFunDef false "knownPredicateSlot" ((PVar "iface") (PVar "args")) (ERecordCreate "PredicateSlot" ((fa "psIface" (EVar "iface")) (fa "psArgs" (EApp (EVar "PSArgsKnown") (EVar "args"))) (fa "psBoundIds" (EApp (EVar "dedupI") (EApp (EApp (EVar "flatMap") (EVar "monoTyvarIds")) (EVar "args")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_types") ((mem "GraphCtx" false) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "GivenEntry" true) (mem "GivenProvenance" true) (mem "ScopeGivens" true) (mem "PredicateSlot" true) (mem "PredicateSlotArgs" true))))
(DUse false (UseGroup ("types" "tc_class_env") ((mem "superLookup" false))))
(DUse false (UseGroup ("types" "tc_trace") ((mem "AssumptionTraceEntry" true) (mem "AssumptionTraceKind" true))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "SigVars" false))))
(DUse false (UseGroup ("types" "tc_boundary_goals") ((mem "StatedContext" true))))
(DUse false (UseGroup ("types" "tc_decls_types") ((mem "fromAstTypeE" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "currentScopeStore" false) (mem "renderEvidenceBinder" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "dedupI" false) (mem "authIdsIn" false) (mem "effectCells" false) (mem "evidenceHolds" false) (mem "monoTyvarIds" false) (mem "monoUnboundIds" false) (mem "monoVecSameGiven" false) (mem "monoVecSameTypes" false) (mem "oblArgKey" false) (mem "typeArgKey" false))))
(DUse false (UseGroup ("types" "tc_bodies") ((mem "MethodBodyInstance" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "oblIfaceKey" false) (mem "sameIfaceDecl" false))))
(DUse false (UseGroup ("types" "tc_slot_tables") ((mem "PredicateSlotIndex" false) (mem "predicateSlotIndexLookup" false))))
(DUse false (UseGroup ("types" "tc_decls") ((mem "constraintIface" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "methodLevelConstraints" false) (mem "Constraint" true) (mem "Route" true) (mem "Super" true) (mem "Ty" true))))
(DUse false (UseGroup ("types" "evidence") ((mem "EvidenceBinderId" true) (mem "ScopeId" true) (mem "SolverEvidence" true))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "authNorm" false) (mem "isEmptyAuth" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "superclass") ((mem "SuperNode" true) (mem "lookupPos" false) (mem "mapAll" false) (mem "superClosure" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omHasKey" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "dedupBy" false) (mem "filterList" false) (mem "listLen" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "findMap" false) (mem "indexed" false) (mem "takeWhile" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("types" "registry") ((mem "regKeyOfTab" false) (mem "regKeyRender" false))))
(DUse false (UseAlias ("types" "scopes") "Scopes"))
(DUse false (UseAlias ("map") "Map"))
(DTypeSig true "predicateSlotIds" (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "predicateSlotIds" ((PVar "slots")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "s")) (EMatch (EFieldAccess (EVar "s") "psBoundIds") (arm (PList) () (EVar "None")) (arm (PCons (PVar "id") PWild) () (EApp (EVar "Some") (EVar "id")))))) (EVar "slots")))
(DTypeSig true "lookupPredicateSlots" (TyFun (TyCon "String") (TyFun (TyCon "PredicateSlotIndex") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))))
(DFunDef false "lookupPredicateSlots" ((PVar "k") (PVar "idx")) (EApp (EApp (EVar "predicateSlotIndexLookup") (EVar "k")) (EVar "idx")))
(DTypeSig true "predicateSlotIdsAt" (TyFun (TyCon "String") (TyFun (TyCon "PredicateSlotIndex") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "predicateSlotIdsAt" ((PVar "name") (PVar "idx")) (EApp (EVar "predicateSlotIds") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "predicateSlotIndexLookup") (EVar "name")) (EVar "idx")))))
(DTypeSig true "givenEvidence" (TyFun (TyCon "GivenEntry") (TyCon "SolverEvidence")))
(DFunDef false "givenEvidence" ((PVar "g")) (EMatch (EFieldAccess (EVar "g") "geProvenance") (arm (PCon "DirectGiven") () (EApp (EVar "GivenEvidence") (EFieldAccess (EVar "g") "geBinder"))) (arm (PCon "ProjectedGiven" (PVar "parent") (PVar "path")) () (EApp (EApp (EVar "SuperclassEvidence") (EVar "parent")) (EVar "path")))))
(DTypeSig false "givenTraceKind" (TyFun (TyCon "GivenEntry") (TyCon "AssumptionTraceKind")))
(DFunDef false "givenTraceKind" ((PVar "g")) (EMatch (EFieldAccess (EVar "g") "geProvenance") (arm (PCon "DirectGiven") () (EVar "ATDirectPredicate")) (arm (PCon "ProjectedGiven" PWild PWild) () (EVar "ATSuperclassProjection"))))
(DTypeSig true "givenEntryRoute" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "GivenEntry") (TyFun (TyFun (TyCon "String") (TyCon "Route")) (TyCon "Route")))))
(DFunDef false "givenEntryRoute" ((PVar "gctx") (PVar "g") (PVar "paramRoute")) (EMatch (EFieldAccess (EVar "g") "geProvenance") (arm (PCon "DirectGiven") () (EApp (EVar "paramRoute") (EApp (EApp (EVar "renderEvidenceBinder") (EVar "gctx")) (EFieldAccess (EVar "g") "geBinder")))) (arm (PCon "ProjectedGiven" (PVar "parent") (PVar "path")) () (EApp (EApp (EVar "RProj") (EApp (EVar "paramRoute") (EApp (EApp (EVar "renderEvidenceBinder") (EVar "gctx")) (EVar "parent")))) (EVar "path")))))
(DTypeSig true "projectedGivenOf" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "EvidenceBinderId") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "GivenEntry"))))))
(DFunDef false "projectedGivenOf" ((PVar "gctx") (PVar "parent") (PVar "path")) (EApp (EApp (EDictApp "find") (ELam ((PVar "g")) (EBinOp "==" (EFieldAccess (EVar "g") "geProvenance") (EApp (EApp (EVar "ProjectedGiven") (EVar "parent")) (EVar "path"))))) (EApp (EApp (EVar "givensOfScope") (EVar "gctx")) (EApp (EVar "Scopes.scopeOrdinal") (EApp (EVar "Scopes.binderScope") (EVar "parent"))))))
(DTypeSig true "noteAssumption" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "GivenEntry") (TyCon "Unit")))))
(DFunDef false "noteAssumption" ((PVar "gctx") (PVar "scope") (PVar "g")) (EMatch (EFieldAccess (EVar "gctx") "trace") (arm (PCon "Some" (PVar "sink")) () (EIf (EFieldAccess (EVar "sink") "tsAssumptionEnabled") (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sink") "tsAssumptionEntries")) (EBinOp "::" (ERecordCreate "AssumptionTraceEntry" ((fa "atGoalScope" (EVar "scope")) (fa "atBinder" (EMatch (EFieldAccess (EVar "g") "geProvenance") (arm (PCon "DirectGiven") () (EFieldAccess (EVar "g") "geBinder")) (arm (PCon "ProjectedGiven" (PVar "parent") PWild) () (EVar "parent")))) (fa "atKind" (EApp (EVar "givenTraceKind") (EVar "g"))))) (EFieldAccess (EFieldAccess (EVar "sink") "tsAssumptionEntries") "value"))) (ELit LUnit))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "givensOfScope" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "GivenEntry")))))
(DFunDef false "givensOfScope" ((PVar "gctx") (PVar "i")) (EMatch (EApp (EApp (EVar "Map.get") (EVar "i")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "gGiven") "value")) (arm (PCon "Some" (PVar "givens")) () (EFieldAccess (EVar "givens") "sgAll")) (arm (PCon "None") () (EListLit))))
(DTypeSig false "givensOfIface" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "ScopeId") (TyApp (TyCon "List") (TyCon "GivenEntry"))))))
(DFunDef false "givensOfIface" ((PVar "gctx") (PVar "iface") (PVar "scope")) (EBlock (DoLet false false (PVar "store") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "gGiven") "value")) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "i")) (EMatch (EApp (EApp (EVar "Map.get") (EVar "i")) (EVar "store")) (arm (PCon "Some" (PVar "givens")) () (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "Map.get") (EApp (EVar "oblIfaceKey") (EVar "iface"))) (EFieldAccess (EVar "givens") "sgByIface")))) (arm (PCon "None") () (EListLit))))) (EApp (EApp (EVar "Scopes.visibleChain") (EApp (EApp (EVar "currentScopeStore") (EVar "gctx")) (ELit LUnit))) (EVar "scope"))))))
(DTypeSig true "givensOnChain" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ScopeId") (TyApp (TyCon "List") (TyCon "GivenEntry")))))
(DFunDef false "givensOnChain" ((PVar "gctx") (PVar "scope")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "givensOfScope") (EVar "gctx"))) (EApp (EApp (EVar "Scopes.visibleChain") (EApp (EApp (EVar "currentScopeStore") (EVar "gctx")) (ELit LUnit))) (EVar "scope"))))
(DTypeSig true "slotsGivenWithin" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "ScopeId") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))))
(DFunDef false "slotsGivenWithin" ((PVar "gctx") (PVar "outer") (PVar "scope")) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EApp (EVar "Scopes.scopeOrdinal") (EVar "outer"))))) (EApp (EApp (EVar "Scopes.visibleChain") (EApp (EApp (EVar "currentScopeStore") (EVar "gctx")) (ELit LUnit))) (EVar "scope")))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "i")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "geSlot"))) (EApp (EApp (EVar "givensOfScope") (EVar "gctx")) (EVar "i"))))) (EVar "inner")))))
(DTypeSig false "pushGiven" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "GivenProvenance") (TyFun (TyCon "PredicateSlot") (TyFun (TyCon "EvidenceBinderId") (TyCon "Unit"))))))
(DFunDef false "pushGiven" ((PVar "gctx") (PVar "provenance") (PVar "slot") (PVar "binder")) (EBlock (DoLet false false (PVar "i") (EApp (EVar "Scopes.scopeOrdinal") (EApp (EVar "Scopes.binderScope") (EVar "binder")))) (DoLet false false (PVar "entry") (ERecordCreate "GivenEntry" ((fa "geSlot" (EVar "slot")) (fa "geBinder" (EVar "binder")) (fa "geProvenance" (EVar "provenance"))))) (DoLet false false (PVar "key") (EApp (EVar "oblIfaceKey") (EFieldAccess (EVar "slot") "psIface"))) (DoLet false false (PVar "store") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "gGiven") "value")) (DoLet false false (PVar "byIface") (EMatch (EApp (EApp (EVar "Map.get") (EVar "i")) (EVar "store")) (arm (PCon "Some" (PVar "givens")) () (EFieldAccess (EVar "givens") "sgByIface")) (arm (PCon "None") () (EVar "Map.empty")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "gGiven")) (EApp (EApp (EApp (EVar "Map.insert") (EVar "i")) (ERecordCreate "ScopeGivens" ((fa "sgAll" (EBinOp "::" (EVar "entry") (EApp (EApp (EVar "givensOfScope") (EVar "gctx")) (EVar "i")))) (fa "sgByIface" (EApp (EApp (EApp (EVar "Map.insert") (EVar "key")) (EBinOp "::" (EVar "entry") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "Map.get") (EVar "key")) (EVar "byIface"))))) (EVar "byIface")))))) (EVar "store"))))))
(DTypeSig true "givenRoute" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "EvidenceBinderId") (TyCon "Route")))))
(DFunDef false "givenRoute" ((PVar "gctx") (PVar "isReturnPosition") (PVar "binder")) (EIf (EVar "isReturnPosition") (EApp (EVar "RDictFwd") (EApp (EApp (EVar "renderEvidenceBinder") (EVar "gctx")) (EVar "binder"))) (EApp (EVar "RDict") (EApp (EApp (EVar "renderEvidenceBinder") (EVar "gctx")) (EVar "binder")))))
(DTypeSig true "slotStates" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "PredicateSlot") (TyCon "Bool")))))
(DFunDef false "slotStates" ((PVar "iface") (PVar "args") (PVar "slot")) (EMatch (EFieldAccess (EVar "slot") "psArgs") (arm (PCon "PSArgsKnown" (PVar "slotArgs")) () (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "iface") "irName") (ELit (LString ""))) (EApp (EApp (EVar "sameIfaceDecl") (EFieldAccess (EVar "slot") "psIface")) (EVar "iface"))) (EApp (EApp (EVar "monoVecSameGiven") (EVar "slotArgs")) (EVar "args")))) (arm (PCon "PSArgsUnknown") () (EVar "False"))))
(DTypeSig true "slotHasTypes" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "PredicateSlot") (TyCon "Bool")))))
(DFunDef false "slotHasTypes" ((PVar "iface") (PVar "args") (PVar "slot")) (EMatch (EFieldAccess (EVar "slot") "psArgs") (arm (PCon "PSArgsKnown" (PVar "slotArgs")) () (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "iface") "irName") (ELit (LString ""))) (EApp (EApp (EVar "sameIfaceDecl") (EFieldAccess (EVar "slot") "psIface")) (EVar "iface"))) (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "typeArgKey")) (EVar "slotArgs")) (EApp (EApp (EMethodRef "map") (EVar "typeArgKey")) (EVar "args"))))) (arm (PCon "PSArgsUnknown") () (EVar "False"))))
(DTypeSig true "predicateSlotKnownArgs" (TyFun (TyCon "PredicateSlotArgs") (TyApp (TyCon "List") (TyCon "Mono"))))
(DFunDef false "predicateSlotKnownArgs" ((PCon "PSArgsUnknown")) (EListLit))
(DFunDef false "predicateSlotKnownArgs" ((PCon "PSArgsKnown" (PVar "args"))) (EVar "args"))
(DTypeSig true "methodLevelPredicateSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "PredicateSlot")))))))
(DFunDef false "methodLevelPredicateSlots" ((PVar "mctx") (PVar "mty") (PVar "sigVars") (PVar "tvMap")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "methodLevelPredicateSlot") (EVar "mctx")) (EVar "sigVars")) (EVar "tvMap"))) (EApp (EVar "methodLevelConstraints") (EVar "mty"))))
(DTypeSig false "methodLevelPredicateSlot" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Constraint") (TyCon "PredicateSlot"))))))
(DFunDef false "methodLevelPredicateSlot" ((PVar "mctx") (PVar "sigVars") (PVar "tvMap") (PVar "c")) (EApp (EApp (EVar "knownPredicateSlot") (ERecordCreate "IfaceRef" ((fa "irName" (EApp (EVar "constraintIface") (EVar "c"))) (fa "irOrigin" (EFieldAccess (EVar "c") "constraintOrigin"))))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "sigVars")) (EVar "tvMap"))) (EFieldAccess (EVar "c") "constraintArgs"))))
(DTypeSig true "givenFor" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyApp (TyCon "Option") (TyCon "GivenEntry")))))))
(DFunDef false "givenFor" ((PVar "gctx") (PVar "iface") (PVar "args") (PVar "scope")) (EApp (EApp (EDictApp "find") (ELam ((PVar "g")) (EApp (EApp (EApp (EVar "givenAnswers") (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "g") "geSlot")))) (EApp (EApp (EApp (EVar "givensOfIface") (EVar "gctx")) (EVar "iface")) (EVar "scope"))))
(DTypeSig true "stateContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "StatedContext") (TyCon "Unit")))))
(DFunDef false "stateContext" ((PVar "mctx") (PVar "scope") (PVar "context")) (EIf (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "context") "scSlots"))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "statedContextRef")) (EApp (EApp (EApp (EVar "Map.insert") (EApp (EVar "Scopes.scopeOrdinal") (EVar "scope"))) (ERecordUpdate (EVar "context") ((fa "scSlots" (EApp (EApp (EVar "withSupers") (EVar "mctx")) (EFieldAccess (EVar "context") "scSlots")))))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "statedContextRef") "value"))) (ELit LUnit)))
(DTypeSig true "contextVectorsAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "contextVectorsAt" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "scope")) (EBlock (DoLet false false (PVar "written") (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "statedContextsAt") (EVar "mctx")) (EVar "scope")) (EApp (EMethodRef "filter") (ELam ((PVar "c")) (EApp (EVar "not") (EFieldAccess (EVar "c") "scGives"))))) (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EApp (EVar "vectorsStating") (EApp (EApp (EVar "slotStates") (EVar "iface")) (EVar "args"))) (EFieldAccess (EVar "c") "scSlots")))))) (DoExpr (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "answersAt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope")))) (EApp (EApp (EDictApp "find") (ELam ((PVar "vectors")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "vectors"))))) (EVar "written"))))))
(DTypeSig true "annotatedTypesAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "annotatedTypesAt" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "scope")) (EBlock (DoLet false false (PVar "stated") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "statedContextRef") "value")) (DoExpr (EIf (EApp (EVar "Map.isEmpty") (EVar "stated")) (EListLit) (EBlock (DoLet false false (PVar "store") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (DoLet false false (PVar "open") (EApp (EVar "openScopes") (EVar "mctx"))) (DoLet false false (PVar "written") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "Scopes.visibleChain") (EVar "store")) (EVar "scope")) (EApp (EVar "takeWhile") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "i")) (EVar "open")))))) (EApp (EMethodRef "filterMap") (ELam ((PVar "i")) (EApp (EApp (EVar "Map.get") (EVar "i")) (EVar "stated"))))) (EApp (EMethodRef "filter") (ELam ((PVar "c")) (EApp (EVar "not") (EFieldAccess (EVar "c") "scGives"))))) (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EApp (EMethodRef "filter") (EApp (EApp (EVar "slotHasTypes") (EVar "iface")) (EVar "args"))) (EFieldAccess (EVar "c") "scSlots")))))) (DoExpr (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "slots")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "slots"))))) (EVar "written")) (arm (PCon "Some" (PVar "slots")) ((GBool (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EApp (EApp (EVar "slotStates") (EVar "iface")) (EVar "args"))) (EVar "slots"))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EVar "s") "psArgs")))) (EVar "slots"))) (arm PWild () (EListLit)))))))))
(DTypeSig false "answersAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "answersAt" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "scope")) (EApp (EApp (EVar "vectorsStating") (EApp (EApp (EVar "slotStates") (EVar "iface")) (EVar "args"))) (EApp (EApp (EApp (EVar "slotsOfContexts") (EVar "mctx")) (EVar "scope")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "scGives"))) (EApp (EApp (EVar "statedContextsAt") (EVar "mctx")) (EVar "scope"))))))
(DTypeSig true "answersAsItStands" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyCon "Bool"))))))
(DFunDef false "answersAsItStands" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "scope")) (EApp (EApp (EVar "anyList") (ELam ((PVar "vector")) (EApp (EApp (EVar "evidenceHolds") (EVar "vector")) (EVar "args")))) (EApp (EApp (EApp (EApp (EVar "answersAt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope"))))
(DTypeSig true "statedAsItStands" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyCon "Bool"))))))
(DFunDef false "statedAsItStands" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "scope")) (EApp (EApp (EVar "anyList") (ELam ((PVar "vector")) (EApp (EApp (EVar "evidenceHolds") (EVar "vector")) (EVar "args")))) (EApp (EApp (EApp (EApp (EVar "contextVectorsAt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope"))))
(DTypeSig true "contextVarsAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "contextVarsAt" ((PVar "mctx") (PVar "scope")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EApp (EApp (EVar "contextTypesAt") (EVar "mctx")) (EVar "scope"))))
(DTypeSig true "contextTypesAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "contextTypesAt" ((PVar "mctx") (PVar "scope")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EBinOp "++" (EFieldAccess (EVar "c") "scTypes") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "s")) (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EVar "s") "psArgs")))) (EFieldAccess (EVar "c") "scSlots"))))) (EApp (EApp (EVar "statedContextsAt") (EVar "mctx")) (EVar "scope"))))
(DTypeSig true "ifaceVectorsAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "ifaceVectorsAt" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "scope")) (EBlock (DoLet false false (PVar "contexts") (EApp (EApp (EApp (EApp (EVar "evidenceContextsAt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope"))) (DoLet false false (PVar "vectors") (EApp (EApp (EVar "vectorsStating") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "iface") "irName") (ELit (LString ""))) (EApp (EApp (EVar "sameIfaceDecl") (EFieldAccess (EVar "s") "psIface")) (EVar "iface"))))) (EApp (EApp (EApp (EVar "slotsOfContexts") (EVar "mctx")) (EVar "scope")) (EVar "contexts")))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "vectors")) (EListLit) (EBlock (DoLet false false (PVar "untyped") (EApp (EVar "untypedVarIds") (EVar "contexts"))) (DoLet false false (PVar "quantified") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "localAbs") "lasQuantified") "value")) (DoLet false false (PVar "goalIds") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (DoLet false true (PVar "isLocals") (ELam ((PVar "i")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "quantified")) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "i")) (EVar "goalIds")))))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "vector")) (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "vector"))) (DoExpr (EBinOp "||" (EApp (EMethodRef "isEmpty") (EVar "ids")) (EBinOp "&&" (EApp (EApp (EDictApp "any") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "i")) (EVar "untyped"))))) (EVar "ids")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EVar "isLocals")) (EVar "ids"))))))))) (EVar "vectors"))))))))
(DTypeSig false "untypedVarIds" (TyFun (TyApp (TyCon "List") (TyCon "StatedContext")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "untypedVarIds" ((PVar "contexts")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EBlock (DoLet false false (PVar "typed") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EFieldAccess (EVar "c") "scTypes"))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "i")) (EVar "typed"))))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "s")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EVar "s") "psArgs"))))) (EFieldAccess (EVar "c") "scSlots"))))))) (EVar "contexts")))
(DTypeSig false "statedContextsAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyApp (TyCon "List") (TyCon "StatedContext")))))
(DFunDef false "statedContextsAt" ((PVar "mctx") (PVar "scope")) (EBlock (DoLet false false (PVar "stated") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "statedContextRef") "value")) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "i")) (EApp (EMethodRef "toList") (EApp (EApp (EVar "Map.get") (EVar "i")) (EVar "stated"))))) (EApp (EApp (EVar "Scopes.visibleChain") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EVar "scope"))))))
(DTypeSig false "evidenceContextsAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyApp (TyCon "List") (TyCon "StatedContext")))))))
(DFunDef false "evidenceContextsAt" ((PVar "mctx") (PVar "iface") (PVar "args") (PVar "scope")) (EBlock (DoLet false false (PVar "stated") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "statedContextRef") "value")) (DoExpr (EIf (EApp (EVar "Map.isEmpty") (EVar "stated")) (EListLit) (EBlock (DoLet false false (PVar "open") (EApp (EVar "openScopes") (EVar "mctx"))) (DoExpr (EBinOp "|>" (EApp (EApp (EVar "Scopes.visibleChain") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EVar "scope")) (EApp (EMethodRef "filterMap") (ELam ((PVar "i")) (EMatch (EApp (EApp (EVar "Map.get") (EVar "i")) (EVar "stated")) (arm (PCon "Some" (PVar "c")) ((GBool (EBinOp "||" (EBinOp "||" (EFieldAccess (EVar "c") "scGives") (EApp (EApp (EDictApp "elem") (EVar "i")) (EVar "open"))) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EApp (EApp (EVar "givenAnswers") (EVar "iface")) (EVar "args"))) (EFieldAccess (EVar "c") "scSlots")))))) (EApp (EVar "Some") (EVar "c"))) (arm PWild () (EVar "None"))))))))))))
(DTypeSig false "openScopes" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "openScopes" ((PVar "mctx")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentScope") "value") (arm (PCon "Scopes.ScopeOpen" (PVar "current")) () (EApp (EApp (EVar "Scopes.visibleChain") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EVar "current"))) (arm (PCon "Scopes.ScopeClosed") () (EListLit))))
(DTypeSig true "hasIndexOutside" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "hasIndexOutside" ((PVar "types") (PVar "args")) (EBlock (DoLet false true (PVar "indices") (ELam ((PVar "ts")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "effectCells") (EVar "t")) (EVar "acc")))) (EVar "Map.empty")) (EVar "ts"))) (DoExpr (EBinOp "++" (EApp (EVar "Map.keys") (EVar "rows")) (EApp (EVar "Map.keys") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "authIdsIn") (EVar "t")) (EVar "acc")))) (EVar "Map.empty")) (EVar "ts")))))))) (DoLet false false (PVar "written") (EApp (EVar "indices") (EVar "types"))) (DoExpr (EBinOp "||" (EApp (EApp (EDictApp "any") (ELam ((PVar "id")) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "id")) (EVar "written"))))) (EApp (EVar "indices") (EVar "args"))) (EApp (EApp (EDictApp "any") (EVar "hasEmptyAuthority")) (EVar "args"))))))
(DTypeSig false "hasEmptyAuthority" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "hasEmptyAuthority" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TAuth" (PVar "q")) () (EApp (EVar "isEmptyAuth") (EApp (EVar "authNorm") (EVar "q")))) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EBinOp "||" (EApp (EVar "hasEmptyAuthority") (EVar "a")) (EApp (EVar "hasEmptyAuthority") (EVar "b")))) (arm (PCon "TFun" (PVar "a") PWild (PVar "b")) () (EBinOp "||" (EApp (EVar "hasEmptyAuthority") (EVar "a")) (EApp (EVar "hasEmptyAuthority") (EVar "b")))) (arm (PCon "TQual" (PVar "a") (PVar "q")) () (EBinOp "||" (EApp (EVar "hasEmptyAuthority") (EVar "a")) (EApp (EVar "isEmptyAuth") (EApp (EVar "authNorm") (EVar "q"))))) (arm (PCon "TVar" PWild) () (EVar "False")) (arm (PCon "TCon" PWild PWild) () (EVar "False")) (arm (PCon "TRigid" PWild) () (EVar "False")) (arm (PCon "TEff" PWild) () (EVar "False"))))
(DTypeSig false "vectorsStating" (TyFun (TyFun (TyCon "PredicateSlot") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "vectorsStating" ((PVar "wanted") (PVar "slots")) (EApp (EApp (EVar "dedupBy") (EBinOp ">>" (EApp (EMethodRef "map") (EVar "oblArgKey")) (EVar "stringConcat"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EVar "s") "psArgs")))) (EApp (EApp (EMethodRef "filter") (EVar "wanted")) (EVar "slots")))))
(DTypeSig false "slotsOfContexts" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyCon "StatedContext")) (TyApp (TyCon "List") (TyCon "PredicateSlot"))))))
(DFunDef false "slotsOfContexts" ((PVar "mctx") (PVar "scope") (PVar "contexts")) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "scSlots"))) (EVar "contexts")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "geSlot"))) (EApp (EApp (EVar "givensOnChain") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "scope")))))
(DTypeSig false "withSupers" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyCon "PredicateSlot")))))
(DFunDef false "withSupers" ((PVar "mctx") (PVar "slots")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "s")) (EBinOp "::" (EVar "s") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "predicateSlotKnownSupers") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "s")))))) (EVar "slots")))
(DTypeSig true "goalGivenAt" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyCon "Bool"))))))
(DFunDef false "goalGivenAt" ((PVar "gctx") (PVar "iface") (PVar "args") (PVar "scope")) (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EVar "givenFor") (EVar "gctx")) (EVar "iface")) (EVar "args")) (EVar "scope"))))
(DTypeSig true "publishMethodPredGivens" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyFun (TyCon "MethodBodyInstance") (TyFun (TyCon "ScopeId") (TyCon "Unit"))))))
(DFunDef false "publishMethodPredGivens" ((PVar "mctx") (PVar "mty") (PVar "inst") (PVar "scope")) (EApp (EApp (EApp (EApp (EVar "registerSlotPredGivens") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "scope")) (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EVar "methodLevelPredicateSlots") (EVar "mctx")) (EVar "mty")) (EFieldAccess (EVar "inst") "mbiSigVars")) (EFieldAccess (EVar "inst") "mbiNamedVars"))))
(DTypeSig true "givenAtOtherIndex" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ScopeId") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "givenAtOtherIndex" ((PVar "gctx") (PVar "iface") (PVar "args") (PVar "scope")) (EApp (EApp (EVar "findMap") (ELam ((PVar "g")) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EApp (EVar "slotHasTypes") (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "g") "geSlot")) (EApp (EApp (EVar "monoVecSameTypes") (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EFieldAccess (EVar "g") "geSlot") "psArgs"))) (EVar "args"))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "givenAnswers") (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "g") "geSlot")))) (EApp (EVar "Some") (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EFieldAccess (EVar "g") "geSlot") "psArgs"))) (EVar "None")))) (EApp (EApp (EApp (EVar "givensOfIface") (EVar "gctx")) (EVar "iface")) (EVar "scope"))))
(DTypeSig true "givenAnswers" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "PredicateSlot") (TyCon "Bool")))))
(DFunDef false "givenAnswers" ((PVar "iface") (PVar "args") (PVar "slot")) (EBinOp "&&" (EApp (EApp (EApp (EVar "slotStates") (EVar "iface")) (EVar "args")) (EVar "slot")) (EApp (EApp (EVar "evidenceHolds") (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EVar "slot") "psArgs"))) (EVar "args"))))
(DTypeSig true "registerSlotPredGivens" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyCon "Unit"))))))
(DFunDef false "registerSlotPredGivens" ((PVar "gctx") (PVar "scope") (PVar "base") (PVar "slots")) (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EBinOp "/=" (EFieldAccess (EFieldAccess (EApp (EVar "snd") (EVar "p")) "psIface") "irName") (ELit (LString ""))))) (EApp (EVar "indexed") (EVar "slots")))) (DoLet false true (PVar "binderOf") (ELam ((PVar "i")) (EApp (EApp (EVar "Scopes.binderAt") (EVar "scope")) (EBinOp "+" (EVar "base") (EVar "i"))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "i") (PVar "slot"))) (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "sup") (PVar "path"))) (EApp (EApp (EApp (EApp (EVar "pushGiven") (EVar "gctx")) (EApp (EApp (EVar "ProjectedGiven") (EApp (EVar "binderOf") (EVar "i"))) (EVar "path"))) (EVar "sup")) (EApp (EVar "binderOf") (EVar "i"))))) (EApp (EApp (EVar "predicateSlotKnownSupers") (EVar "gctx")) (EVar "slot"))))) (EVar "named"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "i") (PVar "slot"))) (EApp (EApp (EApp (EApp (EVar "pushGiven") (EVar "gctx")) (EVar "DirectGiven")) (EVar "slot")) (EApp (EVar "binderOf") (EVar "i"))))) (EVar "named")))))
(DTypeSig true "predicateSlotKnownSupers" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "PredicateSlot") (TyApp (TyCon "List") (TyTuple (TyCon "PredicateSlot") (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "predicateSlotKnownSupers" ((PVar "gctx") (PVar "slot")) (EMatch (EFieldAccess (EVar "slot") "psArgs") (arm (PCon "PSArgsUnknown") () (EListLit)) (arm (PCon "PSArgsKnown" (PVar "args")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EApp (EApp (EVar "knownPredicateSlot") (EFieldAccess (EVar "n") "superIface")) (EFieldAccess (EVar "n") "superPayload")) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EFieldAccess (EVar "n") "superPath"))))) (EApp (EApp (EApp (EVar "predicateSupers") (EVar "gctx")) (EFieldAccess (EVar "slot") "psIface")) (EVar "args"))))))
(DTypeSig true "predicateSupers" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyApp (TyCon "SuperNode") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "predicateSupers" ((PVar "gctx") (PVar "iface") (PVar "args")) (EMatch (EApp (EApp (EVar "superLookup") (EVar "gctx")) (EVar "iface")) (arm (POr (PCon "None") (PCon "Some" (PTuple PWild (PList)))) () (EListLit)) (arm PWild () (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EBinOp ">" (EApp (EVar "listLen") (EFieldAccess (EVar "n") "superPath")) (ELit (LInt 1))))) (EApp (EApp (EApp (EApp (EVar "superClosure") (EApp (EVar "superLookup") (EVar "gctx"))) (EVar "predicateSuperStep")) (EVar "predicateNodeKey")) (EListLit (ETuple (EVar "iface") (EVar "args"))))))))
(DTypeSig false "predicateNodeKey" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String"))))
(DFunDef false "predicateNodeKey" ((PVar "iface") (PVar "monos")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "regKeyRender") (EApp (EVar "regKeyOfTab") (EApp (EVar "oblIfaceKey") (EVar "iface")))))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EMethodRef "map") (EVar "oblArgKey")) (EVar "monos"))))) (ELit (LString ""))))
(DTypeSig false "predicateSuperStep" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "Super") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "predicateSuperStep" ((PVar "typarams") (PVar "args") (PRec "Super" ((rf "superParams" (PVar "params"))) true)) (EIf (EBinOp "/=" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EVar "typarams"))) (EVar "None") (EIf (EVar "otherwise") (EApp (EApp (EVar "mapAll") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "lookupPos") (EVar "p")) (EVar "typarams")) (EVar "args")))) (EVar "params")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "knownPredicateSlot" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "PredicateSlot"))))
(DFunDef false "knownPredicateSlot" ((PVar "iface") (PVar "args")) (ERecordCreate "PredicateSlot" ((fa "psIface" (EVar "iface")) (fa "psArgs" (EApp (EVar "PSArgsKnown") (EVar "args"))) (fa "psBoundIds" (EApp (EVar "dedupI") (EApp (EApp (EDictApp "flatMap") (EVar "monoTyvarIds")) (EVar "args")))))))
