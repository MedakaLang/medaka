# META
source_lines=803
stages=DESUGAR,MARK
# SOURCE
-- tc_carried: the undecided goals of a closing binding boundary, by what becomes of them:
-- the enclosing boundary decides one (`leaveGoalIndices`), the scheme carries it
-- (`carriedIndices`, `quantifyCarriedIndices`), or it is one with another the scheme
-- carries (`joinAlikeGoals`).  `goalRoles` does the three in order, before the boundary's
-- effects are solved.
--
-- Spec: EFFECTS section 6.9; DICT section 4.1 G5.
--
-- Placement: declarations are placed by R1-R6 of the Phase 4 module table,
-- compiler/ARCHITECTURE-PLAYBOOK.md section 6.
-- Closure rule: this module may not import `types.typecheck`, nor any of `tc_effects`,
-- `tc_occurrence`, `tc_mark`, `tc_groups`, `tc_pat`, `tc_infer_records`, `tc_infer`,
-- `tc_elab`, `tc_global`, `tc_stamp`, `tc_module`.

import types.tc_types.{ModuleCtx, OpenEffectScope(..), UObligation, siteFor}
import types.tc_mono.{
  authCellsIn, containsI, effectCells, effvarLevel, monoUnboundIds,
  monoVarCells, oblArgKeyNaming, schemeAuthIds, schemeIds, tyvarId, dedupI
}
import types.tc_solve.{goalsCarried, passAnnotatedGoals, uOblArgs}
import types.tc_solve_check.{connectedIds}
import types.tc_solve_entail.{undecidedGoals}
import types.tc_state.{mctxAt, wLive, wWindow}
import types.tc_unify.{
  bindRow, closeVariables, lowerAuthLevels, lowerRowLevels,
  monoUnboundVarLevels, unify
}
import types.effect_authority.{
  Authority(..), Authvar(..), authVars, authvarId, authvarLevel, isClosedLevel,
  linkAuthvar
}
import types.effect_rows.{EffRow(..), Effvar(..), effvarId}
import types.effect_solver.{ScopeRoles(..), IndexBound(..)}
import types.effect_solver as EffectSolver
import types.repr.{
  AuthResidual(..), IfaceRef(..), Mono(..), Scheme(..), Tyvar(..), normalize
}
import types.route_key.{ifaceWordOf}
import support.ordmap.{omEmpty, omHasKey, omInsert, omLookup}
import support.util.{
  allList, anyList, filterList, isEmptyL, isNonEmptyL, joinWith, lenKey
}
import list.{indexed, reverse, sort, unique, zip}
import map.{Map}
import map as IdMap

-- Effect rows and authorities that goals name, by id.
public export data GoalIndices = GoalIndices {
  giRows : Map Int (Ref Effvar),
  giAuths : Map Int (Ref Authvar),
}

noIndices : GoalIndices
noIndices = GoalIndices { giRows = IdMap.empty, giAuths = IdMap.empty }

namesNone : GoalIndices -> Bool
namesNone indices =
  IdMap.isEmpty indices.giRows && IdMap.isEmpty indices.giAuths

indicesBut : GoalIndices -> GoalIndices -> GoalIndices
indicesBut left indices = GoalIndices {
  giRows = IdMap.difference indices.giRows left.giRows,
  giAuths = IdMap.difference indices.giAuths left.giAuths,
}

-- Every row and authority that is still a variable in [types].
indicesIn : List Mono -> GoalIndices
indicesIn types = GoalIndices {
  giRows = fold (acc t => effectCells t acc) IdMap.empty types,
  giAuths = fold (acc t => authCellsIn t acc) IdMap.empty types,
}

-- The rows and authorities of [args] that a scope inside the level [outer] solves: not
-- one whose own scope has ended, and not one a signature declares, which is no choice of
-- the body's (EFFECTS-SEMANTICS §5.1).
ownIndices : ModuleCtx -> Int -> List Mono -> GoalIndices
ownIndices mctx outer args =
  let all = indicesIn args
  let owned cell =
    ownsLevel outer (effvarLevel cell)
      && not (IdMap.has (effvarId cell) mctx.mcCells.rigidEffvarsRef.value)
  GoalIndices {
    giRows = filter owned all.giRows,
    giAuths = filter (ownsAuthority mctx outer) all.giAuths,
  }

ownsAuthority : ModuleCtx -> Int -> Ref Authvar -> Bool
ownsAuthority mctx outer cell =
  ownsLevel outer (authvarLevel cell)
    && not (IdMap.has (authvarId cell) mctx.mcCells.rigidAuthvarsRef.value)

-- Whether [level] is that of a variable whose open scope is inside the level [outer].
ownsLevel : Int -> Int -> Bool
ownsLevel outer level = level > outer && not (isClosedLevel level)

liveGoals : ModuleCtx -> OpenEffectScope -> List UObligation
liveGoals mctx scope =
  wLive mctx mctx.mcCells.implObls scope.oesImplObls
    ++ wLive mctx mctx.mcCells.obls scope.oesObls

-- The goals of [goals] that name a row or an authority the closing scope owns, with
-- their types.
indexedGoals : ModuleCtx ->
  Int ->
  List UObligation ->
  List (UObligation, List Mono)
indexedGoals mctx outer goals =
  goals
    |> map (o => (o, uOblArgs mctx.mcGraph o))
    |> filterList ((_, args) => not (namesNone (ownIndices mctx outer args)))

-- ── goals the enclosing boundary decides ──────────────────────────────────
-- A goal is the enclosing boundary's to decide when nothing decides it here and no type
-- of [quantifying], those that generalize, carries it: it names no type variable that
-- every one of them does, nor one a goal joins to such a variable
-- (DICT-SEMANTICS §4.1 G5).  Its evidence then fixes its rows and authorities out there, so
-- they are lowered to that boundary and no scheme here quantifies one
-- (EFFECTS-SEMANTICS §6.9).  A goal a scheme carries is posed afresh at each use, with
-- rows and authorities of its own.  It reads the goals once this boundary has settled
-- them: what they are left with is what it does not decide.  [leaves] keeps, of the
-- goals and the level outside, those something outside can still decide.
leaveGoalIndices : ModuleCtx ->
  (ModuleCtx -> Int -> List UObligation -> List UObligation) ->
  List Mono ->
  GoalIndices
leaveGoalIndices mctx leaves quantifying =
  match mctx.mcCells.openEffectScopes.value
    scope :: _ =>
      let outer = mctx.mcCells.currentLevel.value - 1
      let goals = liveGoals mctx scope
      match indexedGoals mctx outer (leaves mctx outer goals)
        [] => noIndices
        indexed =>
          let carried =
            IdMap.union
              (quantifiedByAll outer quantifying)
              (joinedTypeIds mctx outer quantifying goals)
          indexed
            |> filterList ((_, args) =>
              not
                (anyList
                  (id => IdMap.has id carried)
                  (flatMap monoUnboundIds args)))
            |> flatMap ((o, args) =>
              undecidedGoals
                { siteFor mctx | sxSite = o.loc }
                o.uoScope
                o.pred.iface
                (map normalize args))
            |> ownIndices mctx outer
            |> withRelatedAuths mctx outer
            |> withoutDeclared mctx outer
            |> lowerIndices mctx outer
    [] => noIndices

-- The goals of [goals] that reach a type variable of level [outer] or older, and none of
-- [heads], the types an impl's head quantifies, through the variables they share: outside
-- a top-level group or body nothing else is decided later.
export
goalsReachingOut : List Mono ->
  ModuleCtx ->
  Int ->
  List UObligation ->
  List UObligation
goalsReachingOut heads mctx outer goals =
  let typed = map (o => (o, uOblArgs mctx.mcGraph o)) goals
  let quantified = idSet (flatMap monoUnboundIds heads)
  let older =
    filterMap
      ((id, level) =>
        if level <= outer && not (IdMap.has id quantified) then
          Some (id, ())
        else
          None)
      (flatMap (snd >> flatMap monoUnboundVarLevels) typed)
  if isEmptyL older then
    []
  else
    let reached = connectedIds mctx.mcGraph (IdMap.fromList older) goals
    typed
      |> filterList ((_, args) =>
        anyList (id => IdMap.has id reached) (flatMap monoUnboundIds args))
      |> map fst

idSet : List Int -> Map Int Unit
idSet ids = IdMap.fromList (map (id => (id, ())) ids)

-- The type variables deeper than [outer] that [t] names.
ownTypeIds : Int -> Mono -> Map Int Unit
ownTypeIds outer t =
  IdMap.fromList
    (filterMap
      ((id, level) => if level > outer then Some (id, ()) else None)
      (monoUnboundVarLevels t))

-- The type variables deeper than [outer] that every one of [types] names.
quantifiedByAll : Int -> List Mono -> Map Int Unit
quantifiedByAll _ [] = IdMap.empty
quantifiedByAll outer (first :: rest) =
  fold
    (acc t => IdMap.intersection acc (ownTypeIds outer t))
    (ownTypeIds outer first)
    rest

-- The type variables in none of [types] that [goals] join to one every type names, so
-- that a scheme quantifies them with its own (`anchoredComponents`).
joinedTypeIds : ModuleCtx ->
  Int ->
  List Mono ->
  List UObligation ->
  Map Int Unit
joinedTypeIds mctx outer types goals =
  openGoals mctx outer (scopeOfTypes mctx outer types IdMap.empty) goals
    |> anchoredComponents
    |> flatMap (flatMap (g => g.ogOpen))
    |> filterMap (v => match v
      OpenType c => Some (tyvarId c)
      _ => None)
    |> idSet

-- [left] with the closing scope's own authorities a relation joins to one of its.
withRelatedAuths : ModuleCtx -> Int -> GoalIndices -> GoalIndices
withRelatedAuths mctx outer left
  | IdMap.isEmpty left.giAuths = left
  | otherwise = { left |
    giAuths =
      EffectSolver.relatedAuths
        mctx.mcCells.effectSummaries
        left.giAuths
        (ownsAuthority mctx outer),
  }

-- [left] but for what lies above a variable the closing scope declares: that one is no
-- outer variable's to hold, so this scope's close solves it.
withoutDeclared : ModuleCtx -> Int -> GoalIndices -> GoalIndices
withoutDeclared mctx outer left
  | namesNone left = left
  | otherwise =
    let cells = mctx.mcCells
    let rowDeclared cell =
      ownsLevel outer (effvarLevel cell)
        && IdMap.has (effvarId cell) cells.rigidEffvarsRef.value
    let authDeclared cell =
      ownsLevel outer (authvarLevel cell)
        && IdMap.has (authvarId cell) cells.rigidAuthvarsRef.value
    let (rows, auths) =
      EffectSolver.aboveDeclared cells.effectSummaries rowDeclared authDeclared
    GoalIndices {
      giRows = IdMap.difference left.giRows rows,
      giAuths = IdMap.difference left.giAuths auths,
    }

-- [left], each lowered to the level [outer] and the enclosing scope's to solve.
lowerIndices : ModuleCtx -> Int -> GoalIndices -> GoalIndices
lowerIndices mctx outer left =
  each
    (cell => lowerRowLevels mctx outer (EffRow [] (Some cell)))
    (IdMap.values left.giRows)
  each (lowerAuthLevels mctx outer << AVar) (IdMap.values left.giAuths)
  EffectSolver.leaveChoices mctx.mcCells.effectSummaries left.giRows
  left

leavingIndices : GoalIndices -> ScopeRoles -> ScopeRoles
leavingIndices left roles =
  let ids cells = map (_ => ()) cells
  { roles |
    rlOutward = IdMap.union (ids left.giAuths) roles.rlOutward,
    rlOutwardRows = IdMap.union (ids left.giRows) roles.rlOutwardRows,
  }

-- ── goals a scheme carries ────────────────────────────────────────────────
-- The rows and authorities of the goals a scheme of [quantifying] will carry once the open
-- scope has closed.  A scheme's context is part of its type: a use answers the goal at rows
-- and authorities of its own, so the least solution here would be the empty one where the
-- use's instance gives another (EFFECTS-SEMANTICS §6.9).  The close keeps each a variable,
-- with the bound the body gives it from below (`carryingIndices`).
carriedIndices : ModuleCtx -> List Mono -> GoalIndices
carriedIndices mctx quantifying = match mctx.mcCells.openEffectScopes.value
  scope :: _ if isNonEmptyL quantifying =>
    let outer = mctx.mcCells.currentLevel.value - 1
    carriedBy mctx outer quantifying (liveGoals mctx scope)
  _ => noIndices

carriedBy : ModuleCtx -> Int -> List Mono -> List UObligation -> GoalIndices
carriedBy mctx outer quantifying goals =
  let owns args = not (namesNone (ownIndices mctx outer args))
  if not (anyList (o => owns (uOblArgs mctx.mcGraph o)) goals) then
    noIndices
  else
    let declared = mctx.mcCells.declaredSigVarIds.value
    let typed =
      quantifying
        |> flatMap (IdMap.keys << ownTypeIds outer)
        |> filterList (id => not (omHasKey (intToString id) declared))
        |> idSet
    let quantified =
      IdMap.union typed (joinedTypeIds mctx outer quantifying goals)
    ownIndices mctx outer (carriedTypes mctx quantified owns goals)

-- The types of those of [goals] that a scheme quantifying [quantified] carries and that
-- [wanted] holds of: each names one of its variables, and its types leave it undecided.
carriedTypes : ModuleCtx ->
  Map Int Unit ->
  (List Mono -> Bool) ->
  List UObligation ->
  List Mono
carriedTypes mctx quantified wanted goals =
  goals
    |> map (o => (o, uOblArgs mctx.mcGraph o))
    |> filterList ((_, args) =>
      wanted args
        && anyList
          (id => IdMap.has id quantified)
          (flatMap monoUnboundIds args))
    |> flatMap ((o, args) =>
      goalsCarried
        (mctxAt o.loc mctx)
        o.uoScope
        o.pred.iface
        (map normalize args))

-- [roles] with [carried] kept open: a row may include more than its lower bound, and an
-- authority is quantified with its relations by each of [members], the indices of those
-- that generalize.  An obligation's solution links one authority to another, so each is
-- read when asked.
carryingIndices : GoalIndices -> List Int -> ScopeRoles -> ScopeRoles
carryingIndices carried members roles =
  let rows = carried.giRows
  let auths _ =
    idSet
      (flatMap
        (cell => map authvarId (authVars (AVar cell)))
        (IdMap.values carried.giAuths))
  if IdMap.isEmpty carried.giAuths || isEmptyL members then
    { roles | rlCarriedRows = rows }
  else
    { roles |
      rlCarriedRows = rows,
      rlQuantified =
        _ =>
          IdMap.union (map (_ => members) (auths ())) (roles.rlQuantified ()),
      rlTyped = map (IdMap.union (auths ())) roles.rlTyped,
      rlMemberAuths =
        _ =>
          map
            ((index, own) =>
              if containsI index members then
                IdMap.union (auths ()) own
              else
                own)
            (indexed (roles.rlMemberAuths ())),
    }

-- The authorities that the context of a scheme of [types] will name, of [goals].  The use
-- that answers the goal supplies one, as an argument supplies one its type names.
export
suppliedByContext : ModuleCtx -> List Mono -> List UObligation -> Map Int Unit
suppliedByContext mctx types goals =
  if IdMap.isEmpty (fold (acc t => authCellsIn t acc) IdMap.empty types) then
    IdMap.empty
  else
    let outer = mctx.mcCells.currentLevel.value
    map (_ => ()) (carriedBy mctx outer types goals).giAuths

-- [schemes], those of a group just generalized, each quantifying the rows and
-- authorities that the goals they carry name, as it does those of its type: a use poses
-- the goal at a copy of its own (EFFECTS-SEMANTICS §6.9).  One that no member's type has
-- ends its scope here.
export
quantifyCarriedIndices : ModuleCtx ->
  List UObligation ->
  List Scheme ->
  List Scheme
quantifyCarriedIndices mctx goals schemes =
  let outer = mctx.mcCells.currentLevel.value
  let typed = idSet (flatMap schemeIds schemes)
  let rows = map (idSet << schemeRowIds) schemes
  let auths = map (idSet << schemeAuthIds) schemes
  let someLacks id sets =
    anyList (IdMap.has id) sets && not (allList (IdMap.has id) sets)
  let namesNew args =
    not (namesNone (ownIndices mctx outer args))
      || (match schemes
        _ :: _ :: _ =>
          let all = indicesIn args
          anyList (id => someLacks id rows) (IdMap.keys all.giRows)
            || anyList (id => someLacks id auths) (IdMap.keys all.giAuths)
        _ => False)
  match carriedTypes mctx typed namesNew goals
    [] => schemes
    carried =>
      let own = ownIndices mctx outer carried
      let all = indicesIn carried
      let known ids sets id _ = IdMap.has id ids || anyList (IdMap.has id) sets
      let named = GoalIndices {
        giRows = IdMap.filterWithKey (known own.giRows rows) all.giRows,
        giAuths = IdMap.filterWithKey (known own.giAuths auths) all.giAuths,
      }
      endScopes mctx own
      map
        (scheme =>
          if isEmptyL (schemeIds scheme) then
            scheme
          else
            quantifyingIndices named scheme)
        schemes

-- [scheme] with the rows and authorities of [context], the types its signature's context
-- writes, quantified though its type names none of them.
export
quantifyStatedContext : ModuleCtx -> List Mono -> Scheme -> Scheme
quantifyStatedContext mctx context scheme =
  let own = ownIndices mctx mctx.mcCells.currentLevel.value context
  endScopes mctx own
  quantifyingIndices own scheme

endScopes : ModuleCtx -> GoalIndices -> Unit
endScopes mctx indices =
  let ends t = closeVariables mctx (EffRow [] None) t
  each
    (cell => ends (TEff (EffRow [] (Some cell))))
    (IdMap.values indices.giRows)
  each (cell => ends (TAuth (AVar cell))) (IdMap.values indices.giAuths)

-- [scheme] quantifying the rows and authorities [named] too.  An authority that its type
-- does not have is named by a relation to itself: a use copies its domain from the cell
-- there (`freshAuthSubstFor`).
quantifyingIndices : GoalIndices -> Scheme -> Scheme
quantifyingIndices named (Forall ids rows auths kept force body) =
  let newIn own cells = IdMap.keys (IdMap.difference cells (idSet own))
  let typed _ =
    IdMap.union
      (authCellsIn body IdMap.empty)
      (authCellsIn (TEff force) IdMap.empty)
  let sourceless =
    if IdMap.isEmpty named.giAuths then
      named.giAuths
    else
      IdMap.difference named.giAuths (typed ())
  let sources =
    map
      (cell => AuthResidual {
        arLower = AVar cell,
        arUpper = AVar cell,
        arExact = False,
      })
      (IdMap.values sourceless)
  Forall
    ids
    (rows ++ newIn rows named.giRows)
    (auths ++ newIn auths named.giAuths)
    (kept ++ sources)
    force
    body

-- [scheme], built from a signature, with a source for each authority that only [context],
-- the types of the signature's context, names.
export
withContextSources : List Mono -> Scheme -> Scheme
withContextSources context scheme =
  quantifyingIndices (indicesIn context) scheme

schemeRowIds : Scheme -> List Int
schemeRowIds (Forall _ rows _ _ _ _) = rows

-- [roles] of a closing scope once its goals are placed: alike ones made one, those the
-- enclosing scope decides handed out, and the rows and authorities of those a scheme
-- carries kept.  [quantifying] are the types that generalize, and [carrying] those of
-- them whose context is their goals and not one a signature writes; [members] are the
-- indices in [roles] of the members that have such a type.  A goal over
-- the variables of an annotation is the annotation's to state and no scheme's: its rows and
-- authorities take their least solution.
export
goalRoles : ModuleCtx ->
  (ModuleCtx -> Int -> List UObligation -> List UObligation) ->
  List Mono ->
  List Mono ->
  List Int ->
  ScopeRoles ->
  ScopeRoles
goalRoles mctx leaves quantifying carrying members roles =
  joinAlikeGoals mctx carrying
  let left = leaveGoalIndices mctx leaves quantifying
  let stated =
    indicesIn (passAnnotatedGoals mctx (mctx.mcCells.currentLevel.value + 1))
  let carried = indicesBut stated (carriedIndices mctx carrying)
  carryingIndices carried members (leavingIndices left roles)

-- ── goals that are one ────────────────────────────────────────────────────
-- Makes one of the goals a scheme of [quantifying] will carry that differ only in rows,
-- authorities or type variables which nothing else names, before the open scope closes
-- over them.  An instance answers two such goals alike at every use, so one dictionary
-- and one row serve both (EFFECTS-SEMANTICS §6.9).  Something else names a row or an
-- authority that a type of [quantifying] has elsewhere than among the effects it performs,
-- and one that a relation bounds from below by anything but the same terms.
joinAlikeGoals : ModuleCtx -> List Mono -> Unit
joinAlikeGoals mctx quantifying = match mctx.mcCells.openEffectScopes.value
  scope :: _ if isNonEmptyL quantifying =>
    let outer = mctx.mcCells.currentLevel.value - 1
    let goals = liveGoals mctx scope
    match indexedGoals mctx outer goals
      _ :: _ :: _ =>
        EffectSolver.joinInclusionCycles
          mctx.mcCells.effectSummaries
          mctx.mcCells.rigidEffvarsRef.value
        let (bounds, held) =
          EffectSolver.indexBounds mctx.mcCells.effectSummaries
        let named = fold (acc t => indicesBeside t acc) held quantifying
        let namesIndex g =
          anyList
            (v => match v
              OpenType _ => False
              _ => True)
            g.ogOpen
        openGoals mctx outer (scopeOfTypes mctx outer quantifying named) goals
          |> anchoredComponents
          |> filterList (anyList namesIndex)
          |> alikeComponents bounds
          |> each (joinAlike mctx)
      _ => ()
  _ => ()

-- The rows and authorities of [t] but for those its arrows perform on the way to its last
-- result, with [acc].
indicesBeside : Mono -> Map Int Unit -> Map Int Unit
indicesBeside t acc = match normalize t
  TFun a _ b => indicesBeside b (indexIds a acc)
  other => indexIds other acc

indexIds : Mono -> Map Int Unit -> Map Int Unit
indexIds t acc =
  let all = indicesIn [t]
  acc
    |> IdMap.union (map (_ => ()) all.giRows)
    |> IdMap.union (map (_ => ()) all.giAuths)

-- What the types of a closing group name: [stTyped] the type variables of any of them,
-- [stShared] those of all of them, and [stNamed] the rows and authorities that are not a
-- goal's alone.  [stHeld] counts the goals held for a written context before the group
-- opened.
public export data ScopeTypes = ScopeTypes {
  stTyped : Map Int Unit,
  stShared : Map Int Unit,
  stNamed : Map Int Unit,
  stHeld : Int,
}

scopeOfTypes : ModuleCtx -> Int -> List Mono -> Map Int Unit -> ScopeTypes
scopeOfTypes mctx outer types named = ScopeTypes {
  stTyped =
    fold (acc t => IdMap.union acc (ownTypeIds outer t)) IdMap.empty types,
  stShared = quantifiedByAll outer types,
  stNamed = named,
  stHeld = match mctx.mcCells.openEffectScopes.value
    scope :: _ => scope.oesHeld
    [] => 0,
}

-- A variable of a goal: of a type, of a row or of an authority.
public export data OpenVar =
  | OpenType (Ref Tyvar)
  | OpenRow (Ref Effvar)
  | OpenAuth (Ref Authvar)

openMono : OpenVar -> Mono
openMono (OpenType c) = TVar c
openMono (OpenRow c) = TEff (EffRow [] (Some c))
openMono (OpenAuth c) = TAuth (AVar c)

-- One number for each variable: types are numbered apart from rows and authorities.
openVarKey : OpenVar -> Int
openVarKey (OpenType c) = 2 * tyvarId c
openVarKey (OpenRow c) = indexVarKey (effvarId c)
openVarKey (OpenAuth c) = indexVarKey (authvarId c)

indexVarKey : Int -> Int
indexVarKey id = 2 * id + 1

openIndexId : OpenVar -> List Int
openIndexId (OpenType _) = []
openIndexId (OpenRow c) = [effvarId c]
openIndexId (OpenAuth c) = [authvarId c]

-- A goal with variables of its group that no member's type mentions, [ogOpen];
-- whether it also mentions one that every member's type does, and whether one that
-- only some members' types do.
public export data OpenGoal = OpenGoal {
  ogIface : IfaceRef,
  ogArgs : List Mono,
  ogOpen : List OpenVar,
  ogAnchored : Bool,
  ogPartial : Bool,
}

-- Those of [goals] beside [types], what the members' types name, of variables deeper than
-- [level].  A variable quantified by a local under the group is that local's.
export
openGoals : ModuleCtx -> Int -> ScopeTypes -> List UObligation -> List OpenGoal
openGoals mctx level types goals =
  let taken = mctx.mcGraph.graphRun.localAbs.lasQuantified.value
  let isOpen c = match !c
    Unbound id owner =>
      owner > level
        && not (IdMap.has id types.stTyped)
        && not (omHasKey (intToString id) taken)
    Link _ => False
  let openGoal o =
    let args = uOblArgs mctx.mcGraph o
    let cells = flatMap monoVarCells args
    let isPartial c =
      let id = tyvarId c
      IdMap.has id types.stTyped && not (IdMap.has id types.stShared)
    let isAlone id _ = not (IdMap.has id types.stNamed)
    let indices = ownIndices mctx level args
    match (map OpenType (filterList isOpen cells)
      ++ map OpenRow (IdMap.values (IdMap.filterWithKey isAlone indices.giRows))
      ++ map
        OpenAuth
        (IdMap.values (IdMap.filterWithKey isAlone indices.giAuths)))
      [] => []
      open => [
        OpenGoal {
          ogIface = o.pred.iface,
          ogArgs = args,
          ogOpen = open,
          ogAnchored =
            anyList (c => IdMap.has (tyvarId c) types.stShared) cells,
          ogPartial = anyList isPartial cells,
        },
      ]
  match flatMap openGoal goals
    [] => []
    found =>
      let judgedHere =
        idSet
          (flatMap
            (h =>
              uOblArgs mctx.mcGraph h.hwGoal
                |> flatMap monoUnboundIds
                |> map (2 * _))
            (wWindow mctx.mcCells.heldWrittenGoals types.stHeld))
      flatMap
        (g =>
          match (filterList
            (c => not (IdMap.has (openVarKey c) judgedHere))
            g.ogOpen)
            [] => []
            open => [{ g | ogOpen = open }])
        found

-- [goals] by their position, and the positions of the goals each open variable is in.
data OpenGoalGraph = OpenGoalGraph {
  ggGoals : Map Int OpenGoal,
  ggAt : Map Int (List Int),
}

-- [goals] in the groups their shared open variables join them into, each in its order
-- in [goals], less the groups that have no anchored goal or have a partial one.
export
anchoredComponents : List OpenGoal -> List (List OpenGoal)
anchoredComponents goals =
  let placed = indexed goals
  let graph = OpenGoalGraph {
    ggGoals = IdMap.fromList placed,
    ggAt =
      fold
        (at (i, g) =>
          fold
            (m c =>
              let id = openVarKey c
              IdMap.insert id (i :: optionOr [] (IdMap.get id m)) m)
            at
            g.ogOpen)
        IdMap.empty
        placed,
  }
  let componentAt (seen, found) (i, _) =
    if IdMap.has i seen then
      (seen, found)
    else
      let reached = reachedGoals graph IdMap.empty IdMap.empty [i]
      let component =
        filterMap (j => IdMap.get j graph.ggGoals) (IdMap.keys reached)
      (
        IdMap.union reached seen,
        if anyList (g => g.ogAnchored) component
          && not (anyList (g => g.ogPartial) component) then
          component :: found
        else
          found,
      )
  reverse (snd (fold componentAt (IdMap.empty, []) placed))

-- The positions reached from [queue], beside [goals], through open variables other
-- than [vars].
reachedGoals : OpenGoalGraph ->
  Map Int Unit ->
  Map Int Unit ->
  List Int ->
  Map Int Unit
reachedGoals _ goals _ [] = goals
reachedGoals graph goals vars (i :: rest)
  | IdMap.has i goals = reachedGoals graph goals vars rest
  | otherwise =
    let ids =
      optionOr
        []
        (IdMap.get i graph.ggGoals |> map (g => map openVarKey g.ogOpen))
    let fresh = filterList (v => not (IdMap.has v vars)) (dedupI ids)
    let next = flatMap (v => optionOr [] (IdMap.get v graph.ggAt)) fresh
    reachedGoals
      graph
      (IdMap.insert i () goals)
      (IdMap.union (idSet fresh) vars)
      (next ++ rest)

-- The open variables of a component, and those of each other component that differs from
-- it only in which open variables it is written with, place for place.
public export data AlikeComponents = AlikeComponents {
  acFirst : List OpenVar,
  acOthers : List (List OpenVar),
}

-- [components] by which of them are alike.  Nothing outside a component names its open
-- variables but the terms [bounds] bounds one by from below, so an instance answers two
-- alike the same way at every use, and one dictionary serves both.  Were they kept apart,
-- a binding would abstract one dictionary for each use it makes of another such binding.
export
alikeComponents : Map Int (List IndexBound) ->
  List (List OpenGoal) ->
  List AlikeComponents
alikeComponents bounds components =
  let place (firsts, others) component =
    let cells = openCellsOf component
    let key = componentKey bounds component cells
    match omLookup key others
      Some alike => (firsts, omInsert key (cells :: alike) others)
      None => ((key, cells) :: firsts, omInsert key [] others)
  let (firsts, others) = fold place ([], omEmpty) components
  map
    ((key, cells) => AlikeComponents {
      acFirst = cells,
      acOthers = optionOr [] (omLookup key others),
    })
    (reverse firsts)

-- Makes the variables of each of the others those of the first.  A row or an authority is
-- linked to the first's itself, so many alike are one step from it and not a chain.
export
joinAlike : ModuleCtx -> AlikeComponents -> Unit
joinAlike mctx (AlikeComponents { acFirst, acOthers }) =
  let join (first, other) = match (first, other)
    (OpenRow row, OpenRow cell) => bindRow mctx cell (EffRow [] (Some row))
    (OpenAuth q, OpenAuth cell) => linkAuthvar cell (AVar q)
    _ => unify mctx (openMono other) (openMono first)
  each (cells => each join (zip acFirst cells)) acOthers

-- The type variables among [open], as they now stand.
export
openTypeIds : List OpenVar -> List Int
openTypeIds open = flatMap (monoUnboundIds << openMono) open

-- The open variables of [component], in the order its goals mention them.
openCellsOf : List OpenGoal -> List OpenVar
openCellsOf component =
  let add (seen, cells) c =
    if IdMap.has (openVarKey c) seen then
      (seen, cells)
    else
      (IdMap.insert (openVarKey c) () seen, c :: cells)
  reverse (snd (fold add (IdMap.empty, []) (flatMap (g => g.ogOpen) component)))

-- [component]'s goals and the terms [bounds] has for its open variables, each open
-- variable written as its place in [cells].
componentKey : Map Int (List IndexBound) ->
  List OpenGoal ->
  List OpenVar ->
  String
componentKey bounds component cells =
  let places =
    IdMap.fromList (map ((i, c) => (openVarKey c, i)) (indexed cells))
  let nameAt keyOf id = match IdMap.get (keyOf id) places
    Some i => "o\{intToString i}"
    None => intToString id
  let argKey = oblArgKeyNaming (nameAt (2 * _)) (nameAt indexVarKey)
  let boundKey b = match b
    RowBound row => argKey (TEff row)
    AuthBound q => argKey (TAuth q)
  let boundsOf cell =
    openIndexId cell
      |> flatMap (id => optionOr [] (IdMap.get id bounds))
      |> map boundKey
      |> sort
      |> unique
      |> joinWith ","
  let goals =
    joinWith
      ";"
      (map
        (g =>
          "\{lenKey (ifaceWordOf g.ogIface.irOrigin g.ogIface.irName)}\{joinWith "," (map argKey g.ogArgs)}")
        component)
  "\{goals}|\{joinWith ";" (map boundsOf cells)}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" false) (mem "OpenEffectScope" true) (mem "UObligation" false) (mem "siteFor" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "authCellsIn" false) (mem "containsI" false) (mem "effectCells" false) (mem "effvarLevel" false) (mem "monoUnboundIds" false) (mem "monoVarCells" false) (mem "oblArgKeyNaming" false) (mem "schemeAuthIds" false) (mem "schemeIds" false) (mem "tyvarId" false) (mem "dedupI" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "goalsCarried" false) (mem "passAnnotatedGoals" false) (mem "uOblArgs" false))))
(DUse false (UseGroup ("types" "tc_solve_check") ((mem "connectedIds" false))))
(DUse false (UseGroup ("types" "tc_solve_entail") ((mem "undecidedGoals" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "mctxAt" false) (mem "wLive" false) (mem "wWindow" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "bindRow" false) (mem "closeVariables" false) (mem "lowerAuthLevels" false) (mem "lowerRowLevels" false) (mem "monoUnboundVarLevels" false) (mem "unify" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "Authvar" true) (mem "authVars" false) (mem "authvarId" false) (mem "authvarLevel" false) (mem "isClosedLevel" false) (mem "linkAuthvar" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" true) (mem "Effvar" true) (mem "effvarId" false))))
(DUse false (UseGroup ("types" "effect_solver") ((mem "ScopeRoles" true) (mem "IndexBound" true))))
(DUse false (UseAlias ("types" "effect_solver") "EffectSolver"))
(DUse false (UseGroup ("types" "repr") ((mem "AuthResidual" true) (mem "IfaceRef" true) (mem "Mono" true) (mem "Scheme" true) (mem "Tyvar" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "ifaceWordOf" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "joinWith" false) (mem "lenKey" false))))
(DUse false (UseGroup ("list") ((mem "indexed" false) (mem "reverse" false) (mem "sort" false) (mem "unique" false) (mem "zip" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DData Public "GoalIndices" () ((variant "GoalIndices" (ConNamed (field "giRows" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar")))) (field "giAuths" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Authvar"))))))) ())
(DTypeSig false "noIndices" (TyCon "GoalIndices"))
(DFunDef false "noIndices" () (ERecordCreate "GoalIndices" ((fa "giRows" (EVar "IdMap.empty")) (fa "giAuths" (EVar "IdMap.empty")))))
(DTypeSig false "namesNone" (TyFun (TyCon "GoalIndices") (TyCon "Bool")))
(DFunDef false "namesNone" ((PVar "indices")) (EBinOp "&&" (EApp (EVar "IdMap.isEmpty") (EFieldAccess (EVar "indices") "giRows")) (EApp (EVar "IdMap.isEmpty") (EFieldAccess (EVar "indices") "giAuths"))))
(DTypeSig false "indicesBut" (TyFun (TyCon "GoalIndices") (TyFun (TyCon "GoalIndices") (TyCon "GoalIndices"))))
(DFunDef false "indicesBut" ((PVar "left") (PVar "indices")) (ERecordCreate "GoalIndices" ((fa "giRows" (EApp (EApp (EVar "IdMap.difference") (EFieldAccess (EVar "indices") "giRows")) (EFieldAccess (EVar "left") "giRows"))) (fa "giAuths" (EApp (EApp (EVar "IdMap.difference") (EFieldAccess (EVar "indices") "giAuths")) (EFieldAccess (EVar "left") "giAuths"))))))
(DTypeSig false "indicesIn" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "GoalIndices")))
(DFunDef false "indicesIn" ((PVar "types")) (ERecordCreate "GoalIndices" ((fa "giRows" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "effectCells") (EVar "t")) (EVar "acc")))) (EVar "IdMap.empty")) (EVar "types"))) (fa "giAuths" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EVar "acc")))) (EVar "IdMap.empty")) (EVar "types"))))))
(DTypeSig false "ownIndices" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "GoalIndices")))))
(DFunDef false "ownIndices" ((PVar "mctx") (PVar "outer") (PVar "args")) (EBlock (DoLet false false (PVar "all") (EApp (EVar "indicesIn") (EVar "args"))) (DoLet false true (PVar "owned") (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EApp (EVar "ownsLevel") (EVar "outer")) (EApp (EVar "effvarLevel") (EVar "cell"))) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidEffvarsRef") "value")))))) (DoExpr (ERecordCreate "GoalIndices" ((fa "giRows" (EApp (EApp (EVar "filter") (EVar "owned")) (EFieldAccess (EVar "all") "giRows"))) (fa "giAuths" (EApp (EApp (EVar "filter") (EApp (EApp (EVar "ownsAuthority") (EVar "mctx")) (EVar "outer"))) (EFieldAccess (EVar "all") "giAuths"))))))))
(DTypeSig false "ownsAuthority" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")))))
(DFunDef false "ownsAuthority" ((PVar "mctx") (PVar "outer") (PVar "cell")) (EBinOp "&&" (EApp (EApp (EVar "ownsLevel") (EVar "outer")) (EApp (EVar "authvarLevel") (EVar "cell"))) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef") "value")))))
(DTypeSig false "ownsLevel" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "ownsLevel" ((PVar "outer") (PVar "level")) (EBinOp "&&" (EBinOp ">" (EVar "level") (EVar "outer")) (EApp (EVar "not") (EApp (EVar "isClosedLevel") (EVar "level")))))
(DTypeSig false "liveGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "OpenEffectScope") (TyApp (TyCon "List") (TyCon "UObligation")))))
(DFunDef false "liveGoals" ((PVar "mctx") (PVar "scope")) (EBinOp "++" (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EFieldAccess (EVar "scope") "oesImplObls")) (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EFieldAccess (EVar "scope") "oesObls"))))
(DTypeSig false "indexedGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "indexedGoals" ((PVar "mctx") (PVar "outer") (PVar "goals")) (EBinOp "|>" (EBinOp "|>" (EVar "goals") (EApp (EVar "map") (ELam ((PVar "o")) (ETuple (EVar "o") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))))) (EApp (EVar "filterList") (ELam ((PTuple PWild (PVar "args"))) (EApp (EVar "not") (EApp (EVar "namesNone") (EApp (EApp (EApp (EVar "ownIndices") (EVar "mctx")) (EVar "outer")) (EVar "args"))))))))
(DTypeSig false "leaveGoalIndices" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "UObligation"))))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "GoalIndices")))))
(DFunDef false "leaveGoalIndices" ((PVar "mctx") (PVar "leaves") (PVar "quantifying")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes") "value") (arm (PCons (PVar "scope") PWild) () (EBlock (DoLet false false (PVar "outer") (EBinOp "-" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1)))) (DoLet false false (PVar "goals") (EApp (EApp (EVar "liveGoals") (EVar "mctx")) (EVar "scope"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "indexedGoals") (EVar "mctx")) (EVar "outer")) (EApp (EApp (EApp (EVar "leaves") (EVar "mctx")) (EVar "outer")) (EVar "goals"))) (arm (PList) () (EVar "noIndices")) (arm (PVar "indexed") () (EBlock (DoLet false false (PVar "carried") (EApp (EApp (EVar "IdMap.union") (EApp (EApp (EVar "quantifiedByAll") (EVar "outer")) (EVar "quantifying"))) (EApp (EApp (EApp (EApp (EVar "joinedTypeIds") (EVar "mctx")) (EVar "outer")) (EVar "quantifying")) (EVar "goals")))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "indexed") (EApp (EVar "filterList") (ELam ((PTuple PWild (PVar "args"))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "carried")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))))) (EApp (EVar "flatMap") (ELam ((PTuple (PVar "o") (PVar "args"))) (EApp (EApp (EApp (EApp (EVar "undecidedGoals") (ERecordUpdate (EApp (EVar "siteFor") (EVar "mctx")) ((fa "sxSite" (EFieldAccess (EVar "o") "loc"))))) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EApp (EApp (EVar "map") (EVar "normalize")) (EVar "args")))))) (EApp (EApp (EVar "ownIndices") (EVar "mctx")) (EVar "outer"))) (EApp (EApp (EVar "withRelatedAuths") (EVar "mctx")) (EVar "outer"))) (EApp (EApp (EVar "withoutDeclared") (EVar "mctx")) (EVar "outer"))) (EApp (EApp (EVar "lowerIndices") (EVar "mctx")) (EVar "outer")))))))))) (arm (PList) () (EVar "noIndices"))))
(DTypeSig true "goalsReachingOut" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "UObligation")))))))
(DFunDef false "goalsReachingOut" ((PVar "heads") (PVar "mctx") (PVar "outer") (PVar "goals")) (EBlock (DoLet false false (PVar "typed") (EApp (EApp (EVar "map") (ELam ((PVar "o")) (ETuple (EVar "o") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))))) (EVar "goals"))) (DoLet false false (PVar "quantified") (EApp (EVar "idSet") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "heads")))) (DoLet false false (PVar "older") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "id") (PVar "level"))) (EIf (EBinOp "&&" (EBinOp "<=" (EVar "level") (EVar "outer")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "quantified")))) (EApp (EVar "Some") (ETuple (EVar "id") (ELit LUnit))) (EVar "None")))) (EApp (EApp (EVar "flatMap") (EBinOp ">>" (EVar "snd") (EApp (EVar "flatMap") (EVar "monoUnboundVarLevels")))) (EVar "typed")))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "older")) (EListLit) (EBlock (DoLet false false (PVar "reached") (EApp (EApp (EApp (EVar "connectedIds") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EVar "IdMap.fromList") (EVar "older"))) (EVar "goals"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EVar "typed") (EApp (EVar "filterList") (ELam ((PTuple PWild (PVar "args"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "reached")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args")))))) (EApp (EVar "map") (EVar "fst")))))))))
(DTypeSig false "idSet" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "idSet" ((PVar "ids")) (EApp (EVar "IdMap.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "id")) (ETuple (EVar "id") (ELit LUnit)))) (EVar "ids"))))
(DTypeSig false "ownTypeIds" (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "ownTypeIds" ((PVar "outer") (PVar "t")) (EApp (EVar "IdMap.fromList") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "id") (PVar "level"))) (EIf (EBinOp ">" (EVar "level") (EVar "outer")) (EApp (EVar "Some") (ETuple (EVar "id") (ELit LUnit))) (EVar "None")))) (EApp (EVar "monoUnboundVarLevels") (EVar "t")))))
(DTypeSig false "quantifiedByAll" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "quantifiedByAll" (PWild (PList)) (EVar "IdMap.empty"))
(DFunDef false "quantifiedByAll" ((PVar "outer") (PCons (PVar "first") (PVar "rest"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "IdMap.intersection") (EVar "acc")) (EApp (EApp (EVar "ownTypeIds") (EVar "outer")) (EVar "t"))))) (EApp (EApp (EVar "ownTypeIds") (EVar "outer")) (EVar "first"))) (EVar "rest")))
(DTypeSig false "joinedTypeIds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "joinedTypeIds" ((PVar "mctx") (PVar "outer") (PVar "types") (PVar "goals")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EApp (EVar "openGoals") (EVar "mctx")) (EVar "outer")) (EApp (EApp (EApp (EApp (EVar "scopeOfTypes") (EVar "mctx")) (EVar "outer")) (EVar "types")) (EVar "IdMap.empty"))) (EVar "goals")) (EVar "anchoredComponents")) (EApp (EVar "flatMap") (EApp (EVar "flatMap") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "ogOpen"))))) (EApp (EVar "filterMap") (ELam ((PVar "v")) (EMatch (EVar "v") (arm (PCon "OpenType" (PVar "c")) () (EApp (EVar "Some") (EApp (EVar "tyvarId") (EVar "c")))) (arm PWild () (EVar "None")))))) (EVar "idSet")))
(DTypeSig false "withRelatedAuths" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "GoalIndices") (TyCon "GoalIndices")))))
(DFunDef false "withRelatedAuths" ((PVar "mctx") (PVar "outer") (PVar "left")) (EIf (EApp (EVar "IdMap.isEmpty") (EFieldAccess (EVar "left") "giAuths")) (EVar "left") (EIf (EVar "otherwise") (ERecordUpdate (EVar "left") ((fa "giAuths" (EApp (EApp (EApp (EVar "EffectSolver.relatedAuths") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EFieldAccess (EVar "left") "giAuths")) (EApp (EApp (EVar "ownsAuthority") (EVar "mctx")) (EVar "outer")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "withoutDeclared" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "GoalIndices") (TyCon "GoalIndices")))))
(DFunDef false "withoutDeclared" ((PVar "mctx") (PVar "outer") (PVar "left")) (EIf (EApp (EVar "namesNone") (EVar "left")) (EVar "left") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "cells") (EFieldAccess (EVar "mctx") "mcCells")) (DoLet false true (PVar "rowDeclared") (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EApp (EVar "ownsLevel") (EVar "outer")) (EApp (EVar "effvarLevel") (EVar "cell"))) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EVar "cells") "rigidEffvarsRef") "value"))))) (DoLet false true (PVar "authDeclared") (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EApp (EVar "ownsLevel") (EVar "outer")) (EApp (EVar "authvarLevel") (EVar "cell"))) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EVar "cells") "rigidAuthvarsRef") "value"))))) (DoLet false false (PTuple (PVar "rows") (PVar "auths")) (EApp (EApp (EApp (EVar "EffectSolver.aboveDeclared") (EFieldAccess (EVar "cells") "effectSummaries")) (EVar "rowDeclared")) (EVar "authDeclared"))) (DoExpr (ERecordCreate "GoalIndices" ((fa "giRows" (EApp (EApp (EVar "IdMap.difference") (EFieldAccess (EVar "left") "giRows")) (EVar "rows"))) (fa "giAuths" (EApp (EApp (EVar "IdMap.difference") (EFieldAccess (EVar "left") "giAuths")) (EVar "auths"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "lowerIndices" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "GoalIndices") (TyCon "GoalIndices")))))
(DFunDef false "lowerIndices" ((PVar "mctx") (PVar "outer") (PVar "left")) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "cell")) (EApp (EApp (EApp (EVar "lowerRowLevels") (EVar "mctx")) (EVar "outer")) (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "cell")))))) (EApp (EVar "IdMap.values") (EFieldAccess (EVar "left") "giRows")))) (DoExpr (EApp (EApp (EVar "each") (EBinOp "<<" (EApp (EApp (EVar "lowerAuthLevels") (EVar "mctx")) (EVar "outer")) (EVar "AVar"))) (EApp (EVar "IdMap.values") (EFieldAccess (EVar "left") "giAuths")))) (DoExpr (EApp (EApp (EVar "EffectSolver.leaveChoices") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EFieldAccess (EVar "left") "giRows"))) (DoExpr (EVar "left"))))
(DTypeSig false "leavingIndices" (TyFun (TyCon "GoalIndices") (TyFun (TyCon "ScopeRoles") (TyCon "ScopeRoles"))))
(DFunDef false "leavingIndices" ((PVar "left") (PVar "roles")) (EBlock (DoLet false true (PVar "ids") (ELam ((PVar "cells")) (EApp (EApp (EVar "map") (ELam (PWild) (ELit LUnit))) (EVar "cells")))) (DoExpr (ERecordUpdate (EVar "roles") ((fa "rlOutward" (EApp (EApp (EVar "IdMap.union") (EApp (EVar "ids") (EFieldAccess (EVar "left") "giAuths"))) (EFieldAccess (EVar "roles") "rlOutward"))) (fa "rlOutwardRows" (EApp (EApp (EVar "IdMap.union") (EApp (EVar "ids") (EFieldAccess (EVar "left") "giRows"))) (EFieldAccess (EVar "roles") "rlOutwardRows"))))))))
(DTypeSig false "carriedIndices" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "GoalIndices"))))
(DFunDef false "carriedIndices" ((PVar "mctx") (PVar "quantifying")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes") "value") (arm (PCons (PVar "scope") PWild) ((GBool (EApp (EVar "isNonEmptyL") (EVar "quantifying")))) (EBlock (DoLet false false (PVar "outer") (EBinOp "-" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "carriedBy") (EVar "mctx")) (EVar "outer")) (EVar "quantifying")) (EApp (EApp (EVar "liveGoals") (EVar "mctx")) (EVar "scope")))))) (arm PWild () (EVar "noIndices"))))
(DTypeSig false "carriedBy" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "GoalIndices"))))))
(DFunDef false "carriedBy" ((PVar "mctx") (PVar "outer") (PVar "quantifying") (PVar "goals")) (EBlock (DoLet false true (PVar "owns") (ELam ((PVar "args")) (EApp (EVar "not") (EApp (EVar "namesNone") (EApp (EApp (EApp (EVar "ownIndices") (EVar "mctx")) (EVar "outer")) (EVar "args")))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "o")) (EApp (EVar "owns") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))))) (EVar "goals"))) (EVar "noIndices") (EBlock (DoLet false false (PVar "declared") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (DoLet false false (PVar "typed") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "quantifying") (EApp (EVar "flatMap") (EBinOp "<<" (EVar "IdMap.keys") (EApp (EVar "ownTypeIds") (EVar "outer"))))) (EApp (EVar "filterList") (ELam ((PVar "id")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "id"))) (EVar "declared")))))) (EVar "idSet"))) (DoLet false false (PVar "quantified") (EApp (EApp (EVar "IdMap.union") (EVar "typed")) (EApp (EApp (EApp (EApp (EVar "joinedTypeIds") (EVar "mctx")) (EVar "outer")) (EVar "quantifying")) (EVar "goals")))) (DoExpr (EApp (EApp (EApp (EVar "ownIndices") (EVar "mctx")) (EVar "outer")) (EApp (EApp (EApp (EApp (EVar "carriedTypes") (EVar "mctx")) (EVar "quantified")) (EVar "owns")) (EVar "goals")))))))))
(DTypeSig false "carriedTypes" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "carriedTypes" ((PVar "mctx") (PVar "quantified") (PVar "wanted") (PVar "goals")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "goals") (EApp (EVar "map") (ELam ((PVar "o")) (ETuple (EVar "o") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))))) (EApp (EVar "filterList") (ELam ((PTuple PWild (PVar "args"))) (EBinOp "&&" (EApp (EVar "wanted") (EVar "args")) (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "quantified")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))))) (EApp (EVar "flatMap") (ELam ((PTuple (PVar "o") (PVar "args"))) (EApp (EApp (EApp (EApp (EVar "goalsCarried") (EApp (EApp (EVar "mctxAt") (EFieldAccess (EVar "o") "loc")) (EVar "mctx"))) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EApp (EApp (EVar "map") (EVar "normalize")) (EVar "args")))))))
(DTypeSig false "carryingIndices" (TyFun (TyCon "GoalIndices") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "ScopeRoles") (TyCon "ScopeRoles")))))
(DFunDef false "carryingIndices" ((PVar "carried") (PVar "members") (PVar "roles")) (EBlock (DoLet false false (PVar "rows") (EFieldAccess (EVar "carried") "giRows")) (DoLet false true (PVar "auths") (ELam (PWild) (EApp (EVar "idSet") (EApp (EApp (EVar "flatMap") (ELam ((PVar "cell")) (EApp (EApp (EVar "map") (EVar "authvarId")) (EApp (EVar "authVars") (EApp (EVar "AVar") (EVar "cell")))))) (EApp (EVar "IdMap.values") (EFieldAccess (EVar "carried") "giAuths")))))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "IdMap.isEmpty") (EFieldAccess (EVar "carried") "giAuths")) (EApp (EVar "isEmptyL") (EVar "members"))) (ERecordUpdate (EVar "roles") ((fa "rlCarriedRows" (EVar "rows")))) (ERecordUpdate (EVar "roles") ((fa "rlCarriedRows" (EVar "rows")) (fa "rlQuantified" (ELam (PWild) (EApp (EApp (EVar "IdMap.union") (EApp (EApp (EVar "map") (ELam (PWild) (EVar "members"))) (EApp (EVar "auths") (ELit LUnit)))) (EApp (EFieldAccess (EVar "roles") "rlQuantified") (ELit LUnit))))) (fa "rlTyped" (EApp (EApp (EVar "map") (EApp (EVar "IdMap.union") (EApp (EVar "auths") (ELit LUnit)))) (EFieldAccess (EVar "roles") "rlTyped"))) (fa "rlMemberAuths" (ELam (PWild) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "index") (PVar "own"))) (EIf (EApp (EApp (EVar "containsI") (EVar "index")) (EVar "members")) (EApp (EApp (EVar "IdMap.union") (EApp (EVar "auths") (ELit LUnit))) (EVar "own")) (EVar "own")))) (EApp (EVar "indexed") (EApp (EFieldAccess (EVar "roles") "rlMemberAuths") (ELit LUnit))))))))))))
(DTypeSig true "suppliedByContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))
(DFunDef false "suppliedByContext" ((PVar "mctx") (PVar "types") (PVar "goals")) (EIf (EApp (EVar "IdMap.isEmpty") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EVar "acc")))) (EVar "IdMap.empty")) (EVar "types"))) (EVar "IdMap.empty") (EBlock (DoLet false false (PVar "outer") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (DoExpr (EApp (EApp (EVar "map") (ELam (PWild) (ELit LUnit))) (EFieldAccess (EApp (EApp (EApp (EApp (EVar "carriedBy") (EVar "mctx")) (EVar "outer")) (EVar "types")) (EVar "goals")) "giAuths"))))))
(DTypeSig true "quantifyCarriedIndices" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Scheme")) (TyApp (TyCon "List") (TyCon "Scheme"))))))
(DFunDef false "quantifyCarriedIndices" ((PVar "mctx") (PVar "goals") (PVar "schemes")) (EBlock (DoLet false false (PVar "outer") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (DoLet false false (PVar "typed") (EApp (EVar "idSet") (EApp (EApp (EVar "flatMap") (EVar "schemeIds")) (EVar "schemes")))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "map") (EBinOp "<<" (EVar "idSet") (EVar "schemeRowIds"))) (EVar "schemes"))) (DoLet false false (PVar "auths") (EApp (EApp (EVar "map") (EBinOp "<<" (EVar "idSet") (EVar "schemeAuthIds"))) (EVar "schemes"))) (DoLet false true (PVar "someLacks") (ELam ((PVar "id")) (ELam ((PVar "sets")) (EBinOp "&&" (EApp (EApp (EVar "anyList") (EApp (EVar "IdMap.has") (EVar "id"))) (EVar "sets")) (EApp (EVar "not") (EApp (EApp (EVar "allList") (EApp (EVar "IdMap.has") (EVar "id"))) (EVar "sets"))))))) (DoLet false true (PVar "namesNew") (ELam ((PVar "args")) (EBinOp "||" (EApp (EVar "not") (EApp (EVar "namesNone") (EApp (EApp (EApp (EVar "ownIndices") (EVar "mctx")) (EVar "outer")) (EVar "args")))) (EMatch (EVar "schemes") (arm (PCons PWild (PCons PWild PWild)) () (EBlock (DoLet false false (PVar "all") (EApp (EVar "indicesIn") (EVar "args"))) (DoExpr (EBinOp "||" (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EApp (EVar "someLacks") (EVar "id")) (EVar "rows")))) (EApp (EVar "IdMap.keys") (EFieldAccess (EVar "all") "giRows"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EApp (EVar "someLacks") (EVar "id")) (EVar "auths")))) (EApp (EVar "IdMap.keys") (EFieldAccess (EVar "all") "giAuths"))))))) (arm PWild () (EVar "False")))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "carriedTypes") (EVar "mctx")) (EVar "typed")) (EVar "namesNew")) (EVar "goals")) (arm (PList) () (EVar "schemes")) (arm (PVar "carried") () (EBlock (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "ownIndices") (EVar "mctx")) (EVar "outer")) (EVar "carried"))) (DoLet false false (PVar "all") (EApp (EVar "indicesIn") (EVar "carried"))) (DoLet false true (PVar "known") (ELam ((PVar "ids")) (ELam ((PVar "sets")) (ELam ((PVar "id")) (ELam (PWild) (EBinOp "||" (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "ids")) (EApp (EApp (EVar "anyList") (EApp (EVar "IdMap.has") (EVar "id"))) (EVar "sets")))))))) (DoLet false false (PVar "named") (ERecordCreate "GoalIndices" ((fa "giRows" (EApp (EApp (EVar "IdMap.filterWithKey") (EApp (EApp (EVar "known") (EFieldAccess (EVar "own") "giRows")) (EVar "rows"))) (EFieldAccess (EVar "all") "giRows"))) (fa "giAuths" (EApp (EApp (EVar "IdMap.filterWithKey") (EApp (EApp (EVar "known") (EFieldAccess (EVar "own") "giAuths")) (EVar "auths"))) (EFieldAccess (EVar "all") "giAuths")))))) (DoExpr (EApp (EApp (EVar "endScopes") (EVar "mctx")) (EVar "own"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "scheme")) (EIf (EApp (EVar "isEmptyL") (EApp (EVar "schemeIds") (EVar "scheme"))) (EVar "scheme") (EApp (EApp (EVar "quantifyingIndices") (EVar "named")) (EVar "scheme"))))) (EVar "schemes")))))))))
(DTypeSig true "quantifyStatedContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "Scheme") (TyCon "Scheme")))))
(DFunDef false "quantifyStatedContext" ((PVar "mctx") (PVar "context") (PVar "scheme")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "ownIndices") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "context"))) (DoExpr (EApp (EApp (EVar "endScopes") (EVar "mctx")) (EVar "own"))) (DoExpr (EApp (EApp (EVar "quantifyingIndices") (EVar "own")) (EVar "scheme")))))
(DTypeSig false "endScopes" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalIndices") (TyCon "Unit"))))
(DFunDef false "endScopes" ((PVar "mctx") (PVar "indices")) (EBlock (DoLet false true (PVar "ends") (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "closeVariables") (EVar "mctx")) (EApp (EApp (EVar "EffRow") (EListLit)) (EVar "None"))) (EVar "t")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "cell")) (EApp (EVar "ends") (EApp (EVar "TEff") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "cell"))))))) (EApp (EVar "IdMap.values") (EFieldAccess (EVar "indices") "giRows")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "cell")) (EApp (EVar "ends") (EApp (EVar "TAuth") (EApp (EVar "AVar") (EVar "cell")))))) (EApp (EVar "IdMap.values") (EFieldAccess (EVar "indices") "giAuths"))))))
(DTypeSig false "quantifyingIndices" (TyFun (TyCon "GoalIndices") (TyFun (TyCon "Scheme") (TyCon "Scheme"))))
(DFunDef false "quantifyingIndices" ((PVar "named") (PCon "Forall" (PVar "ids") (PVar "rows") (PVar "auths") (PVar "kept") (PVar "force") (PVar "body"))) (EBlock (DoLet false true (PVar "newIn") (ELam ((PVar "own")) (ELam ((PVar "cells")) (EApp (EVar "IdMap.keys") (EApp (EApp (EVar "IdMap.difference") (EVar "cells")) (EApp (EVar "idSet") (EVar "own"))))))) (DoLet false true (PVar "typed") (ELam (PWild) (EApp (EApp (EVar "IdMap.union") (EApp (EApp (EVar "authCellsIn") (EVar "body")) (EVar "IdMap.empty"))) (EApp (EApp (EVar "authCellsIn") (EApp (EVar "TEff") (EVar "force"))) (EVar "IdMap.empty"))))) (DoLet false false (PVar "sourceless") (EIf (EApp (EVar "IdMap.isEmpty") (EFieldAccess (EVar "named") "giAuths")) (EFieldAccess (EVar "named") "giAuths") (EApp (EApp (EVar "IdMap.difference") (EFieldAccess (EVar "named") "giAuths")) (EApp (EVar "typed") (ELit LUnit))))) (DoLet false false (PVar "sources") (EApp (EApp (EVar "map") (ELam ((PVar "cell")) (ERecordCreate "AuthResidual" ((fa "arLower" (EApp (EVar "AVar") (EVar "cell"))) (fa "arUpper" (EApp (EVar "AVar") (EVar "cell"))) (fa "arExact" (EVar "False")))))) (EApp (EVar "IdMap.values") (EVar "sourceless")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EVar "ids")) (EBinOp "++" (EVar "rows") (EApp (EApp (EVar "newIn") (EVar "rows")) (EFieldAccess (EVar "named") "giRows")))) (EBinOp "++" (EVar "auths") (EApp (EApp (EVar "newIn") (EVar "auths")) (EFieldAccess (EVar "named") "giAuths")))) (EBinOp "++" (EVar "kept") (EVar "sources"))) (EVar "force")) (EVar "body")))))
(DTypeSig true "withContextSources" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "Scheme") (TyCon "Scheme"))))
(DFunDef false "withContextSources" ((PVar "context") (PVar "scheme")) (EApp (EApp (EVar "quantifyingIndices") (EApp (EVar "indicesIn") (EVar "context"))) (EVar "scheme")))
(DTypeSig false "schemeRowIds" (TyFun (TyCon "Scheme") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "schemeRowIds" ((PCon "Forall" PWild (PVar "rows") PWild PWild PWild PWild)) (EVar "rows"))
(DTypeSig true "goalRoles" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "UObligation"))))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "ScopeRoles") (TyCon "ScopeRoles"))))))))
(DFunDef false "goalRoles" ((PVar "mctx") (PVar "leaves") (PVar "quantifying") (PVar "carrying") (PVar "members") (PVar "roles")) (EBlock (DoExpr (EApp (EApp (EVar "joinAlikeGoals") (EVar "mctx")) (EVar "carrying"))) (DoLet false false (PVar "left") (EApp (EApp (EApp (EVar "leaveGoalIndices") (EVar "mctx")) (EVar "leaves")) (EVar "quantifying"))) (DoLet false false (PVar "stated") (EApp (EVar "indicesIn") (EApp (EApp (EVar "passAnnotatedGoals") (EVar "mctx")) (EBinOp "+" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1)))))) (DoLet false false (PVar "carried") (EApp (EApp (EVar "indicesBut") (EVar "stated")) (EApp (EApp (EVar "carriedIndices") (EVar "mctx")) (EVar "carrying")))) (DoExpr (EApp (EApp (EApp (EVar "carryingIndices") (EVar "carried")) (EVar "members")) (EApp (EApp (EVar "leavingIndices") (EVar "left")) (EVar "roles"))))))
(DTypeSig false "joinAlikeGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))
(DFunDef false "joinAlikeGoals" ((PVar "mctx") (PVar "quantifying")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes") "value") (arm (PCons (PVar "scope") PWild) ((GBool (EApp (EVar "isNonEmptyL") (EVar "quantifying")))) (EBlock (DoLet false false (PVar "outer") (EBinOp "-" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1)))) (DoLet false false (PVar "goals") (EApp (EApp (EVar "liveGoals") (EVar "mctx")) (EVar "scope"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "indexedGoals") (EVar "mctx")) (EVar "outer")) (EVar "goals")) (arm (PCons PWild (PCons PWild PWild)) () (EBlock (DoExpr (EApp (EApp (EVar "EffectSolver.joinInclusionCycles") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidEffvarsRef") "value"))) (DoLet false false (PTuple (PVar "bounds") (PVar "held")) (EApp (EVar "EffectSolver.indexBounds") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries"))) (DoLet false false (PVar "named") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "indicesBeside") (EVar "t")) (EVar "acc")))) (EVar "held")) (EVar "quantifying"))) (DoLet false true (PVar "namesIndex") (ELam ((PVar "g")) (EApp (EApp (EVar "anyList") (ELam ((PVar "v")) (EMatch (EVar "v") (arm (PCon "OpenType" PWild) () (EVar "False")) (arm PWild () (EVar "True"))))) (EFieldAccess (EVar "g") "ogOpen")))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EApp (EVar "openGoals") (EVar "mctx")) (EVar "outer")) (EApp (EApp (EApp (EApp (EVar "scopeOfTypes") (EVar "mctx")) (EVar "outer")) (EVar "quantifying")) (EVar "named"))) (EVar "goals")) (EVar "anchoredComponents")) (EApp (EVar "filterList") (EApp (EVar "anyList") (EVar "namesIndex")))) (EApp (EVar "alikeComponents") (EVar "bounds"))) (EApp (EVar "each") (EApp (EVar "joinAlike") (EVar "mctx"))))))) (arm PWild () (ELit LUnit)))))) (arm PWild () (ELit LUnit))))
(DTypeSig false "indicesBeside" (TyFun (TyCon "Mono") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "indicesBeside" ((PVar "t") (PVar "acc")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" (PVar "a") PWild (PVar "b")) () (EApp (EApp (EVar "indicesBeside") (EVar "b")) (EApp (EApp (EVar "indexIds") (EVar "a")) (EVar "acc")))) (arm (PVar "other") () (EApp (EApp (EVar "indexIds") (EVar "other")) (EVar "acc")))))
(DTypeSig false "indexIds" (TyFun (TyCon "Mono") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "indexIds" ((PVar "t") (PVar "acc")) (EBlock (DoLet false false (PVar "all") (EApp (EVar "indicesIn") (EListLit (EVar "t")))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EVar "acc") (EApp (EVar "IdMap.union") (EApp (EApp (EVar "map") (ELam (PWild) (ELit LUnit))) (EFieldAccess (EVar "all") "giRows")))) (EApp (EVar "IdMap.union") (EApp (EApp (EVar "map") (ELam (PWild) (ELit LUnit))) (EFieldAccess (EVar "all") "giAuths")))))))
(DData Public "ScopeTypes" () ((variant "ScopeTypes" (ConNamed (field "stTyped" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "stShared" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "stNamed" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "stHeld" (TyCon "Int"))))) ())
(DTypeSig false "scopeOfTypes" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyCon "ScopeTypes"))))))
(DFunDef false "scopeOfTypes" ((PVar "mctx") (PVar "outer") (PVar "types") (PVar "named")) (ERecordCreate "ScopeTypes" ((fa "stTyped" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "IdMap.union") (EVar "acc")) (EApp (EApp (EVar "ownTypeIds") (EVar "outer")) (EVar "t"))))) (EVar "IdMap.empty")) (EVar "types"))) (fa "stShared" (EApp (EApp (EVar "quantifiedByAll") (EVar "outer")) (EVar "types"))) (fa "stNamed" (EVar "named")) (fa "stHeld" (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes") "value") (arm (PCons (PVar "scope") PWild) () (EFieldAccess (EVar "scope") "oesHeld")) (arm (PList) () (ELit (LInt 0))))))))
(DData Public "OpenVar" () ((variant "OpenType" (ConPos (TyApp (TyCon "Ref") (TyCon "Tyvar")))) (variant "OpenRow" (ConPos (TyApp (TyCon "Ref") (TyCon "Effvar")))) (variant "OpenAuth" (ConPos (TyApp (TyCon "Ref") (TyCon "Authvar"))))) ())
(DTypeSig false "openMono" (TyFun (TyCon "OpenVar") (TyCon "Mono")))
(DFunDef false "openMono" ((PCon "OpenType" (PVar "c"))) (EApp (EVar "TVar") (EVar "c")))
(DFunDef false "openMono" ((PCon "OpenRow" (PVar "c"))) (EApp (EVar "TEff") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "c")))))
(DFunDef false "openMono" ((PCon "OpenAuth" (PVar "c"))) (EApp (EVar "TAuth") (EApp (EVar "AVar") (EVar "c"))))
(DTypeSig false "openVarKey" (TyFun (TyCon "OpenVar") (TyCon "Int")))
(DFunDef false "openVarKey" ((PCon "OpenType" (PVar "c"))) (EBinOp "*" (ELit (LInt 2)) (EApp (EVar "tyvarId") (EVar "c"))))
(DFunDef false "openVarKey" ((PCon "OpenRow" (PVar "c"))) (EApp (EVar "indexVarKey") (EApp (EVar "effvarId") (EVar "c"))))
(DFunDef false "openVarKey" ((PCon "OpenAuth" (PVar "c"))) (EApp (EVar "indexVarKey") (EApp (EVar "authvarId") (EVar "c"))))
(DTypeSig false "indexVarKey" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "indexVarKey" ((PVar "id")) (EBinOp "+" (EBinOp "*" (ELit (LInt 2)) (EVar "id")) (ELit (LInt 1))))
(DTypeSig false "openIndexId" (TyFun (TyCon "OpenVar") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "openIndexId" ((PCon "OpenType" PWild)) (EListLit))
(DFunDef false "openIndexId" ((PCon "OpenRow" (PVar "c"))) (EListLit (EApp (EVar "effvarId") (EVar "c"))))
(DFunDef false "openIndexId" ((PCon "OpenAuth" (PVar "c"))) (EListLit (EApp (EVar "authvarId") (EVar "c"))))
(DData Public "OpenGoal" () ((variant "OpenGoal" (ConNamed (field "ogIface" (TyCon "IfaceRef")) (field "ogArgs" (TyApp (TyCon "List") (TyCon "Mono"))) (field "ogOpen" (TyApp (TyCon "List") (TyCon "OpenVar"))) (field "ogAnchored" (TyCon "Bool")) (field "ogPartial" (TyCon "Bool"))))) ())
(DTypeSig true "openGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "ScopeTypes") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "OpenGoal")))))))
(DFunDef false "openGoals" ((PVar "mctx") (PVar "level") (PVar "types") (PVar "goals")) (EBlock (DoLet false false (PVar "taken") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "localAbs") "lasQuantified") "value")) (DoLet false true (PVar "isOpen") (ELam ((PVar "c")) (EMatch (EUnOp "!" (EVar "c")) (arm (PCon "Unbound" (PVar "id") (PVar "owner")) () (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "owner") (EVar "level")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EVar "types") "stTyped")))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "id"))) (EVar "taken"))))) (arm (PCon "Link" PWild) () (EVar "False"))))) (DoLet false true (PVar "openGoal") (ELam ((PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))) (DoLet false false (PVar "cells") (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args"))) (DoLet false true (PVar "isPartial") (ELam ((PVar "c")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "tyvarId") (EVar "c"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EVar "types") "stTyped")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EVar "types") "stShared")))))))) (DoLet false true (PVar "isAlone") (ELam ((PVar "id")) (ELam (PWild) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EVar "types") "stNamed")))))) (DoLet false false (PVar "indices") (EApp (EApp (EApp (EVar "ownIndices") (EVar "mctx")) (EVar "level")) (EVar "args"))) (DoExpr (EMatch (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (EVar "OpenType")) (EApp (EApp (EVar "filterList") (EVar "isOpen")) (EVar "cells"))) (EApp (EApp (EVar "map") (EVar "OpenRow")) (EApp (EVar "IdMap.values") (EApp (EApp (EVar "IdMap.filterWithKey") (EVar "isAlone")) (EFieldAccess (EVar "indices") "giRows"))))) (EApp (EApp (EVar "map") (EVar "OpenAuth")) (EApp (EVar "IdMap.values") (EApp (EApp (EVar "IdMap.filterWithKey") (EVar "isAlone")) (EFieldAccess (EVar "indices") "giAuths"))))) (arm (PList) () (EListLit)) (arm (PVar "open") () (EListLit (ERecordCreate "OpenGoal" ((fa "ogIface" (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (fa "ogArgs" (EVar "args")) (fa "ogOpen" (EVar "open")) (fa "ogAnchored" (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "tyvarId") (EVar "c"))) (EFieldAccess (EVar "types") "stShared")))) (EVar "cells"))) (fa "ogPartial" (EApp (EApp (EVar "anyList") (EVar "isPartial")) (EVar "cells")))))))))))) (DoExpr (EMatch (EApp (EApp (EVar "flatMap") (EVar "openGoal")) (EVar "goals")) (arm (PList) () (EListLit)) (arm (PVar "found") () (EBlock (DoLet false false (PVar "judgedHere") (EApp (EVar "idSet") (EApp (EApp (EVar "flatMap") (ELam ((PVar "h")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EVar "h") "hwGoal")) (EApp (EVar "flatMap") (EVar "monoUnboundIds"))) (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "*" (ELit (LInt 2)) (EVar "$sec$s"))))))) (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "heldWrittenGoals")) (EFieldAccess (EVar "types") "stHeld"))))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "g")) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "openVarKey") (EVar "c"))) (EVar "judgedHere"))))) (EFieldAccess (EVar "g") "ogOpen")) (arm (PList) () (EListLit)) (arm (PVar "open") () (EListLit (ERecordUpdate (EVar "g") ((fa "ogOpen" (EVar "open"))))))))) (EVar "found")))))))))
(DData Private "OpenGoalGraph" () ((variant "OpenGoalGraph" (ConNamed (field "ggGoals" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "OpenGoal"))) (field "ggAt" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))) ())
(DTypeSig true "anchoredComponents" (TyFun (TyApp (TyCon "List") (TyCon "OpenGoal")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "OpenGoal")))))
(DFunDef false "anchoredComponents" ((PVar "goals")) (EBlock (DoLet false false (PVar "placed") (EApp (EVar "indexed") (EVar "goals"))) (DoLet false false (PVar "graph") (ERecordCreate "OpenGoalGraph" ((fa "ggGoals" (EApp (EVar "IdMap.fromList") (EVar "placed"))) (fa "ggAt" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "at") (PTuple (PVar "i") (PVar "g"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "c")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "openVarKey") (EVar "c"))) (DoExpr (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (EBinOp "::" (EVar "i") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "m"))))) (EVar "m")))))) (EVar "at")) (EFieldAccess (EVar "g") "ogOpen")))) (EVar "IdMap.empty")) (EVar "placed")))))) (DoLet false true (PVar "componentAt") (ELam ((PTuple (PVar "seen") (PVar "found"))) (ELam ((PTuple (PVar "i") PWild)) (EIf (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "seen")) (ETuple (EVar "seen") (EVar "found")) (EBlock (DoLet false false (PVar "reached") (EApp (EApp (EApp (EApp (EVar "reachedGoals") (EVar "graph")) (EVar "IdMap.empty")) (EVar "IdMap.empty")) (EListLit (EVar "i")))) (DoLet false false (PVar "component") (EApp (EApp (EVar "filterMap") (ELam ((PVar "j")) (EApp (EApp (EVar "IdMap.get") (EVar "j")) (EFieldAccess (EVar "graph") "ggGoals")))) (EApp (EVar "IdMap.keys") (EVar "reached")))) (DoExpr (ETuple (EApp (EApp (EVar "IdMap.union") (EVar "reached")) (EVar "seen")) (EIf (EBinOp "&&" (EApp (EApp (EVar "anyList") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "ogAnchored"))) (EVar "component")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "ogPartial"))) (EVar "component")))) (EBinOp "::" (EVar "component") (EVar "found")) (EVar "found"))))))))) (DoExpr (EApp (EVar "reverse") (EApp (EVar "snd") (EApp (EApp (EApp (EVar "fold") (EVar "componentAt")) (ETuple (EVar "IdMap.empty") (EListLit))) (EVar "placed")))))))
(DTypeSig false "reachedGoals" (TyFun (TyCon "OpenGoalGraph") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "reachedGoals" (PWild (PVar "goals") PWild (PList)) (EVar "goals"))
(DFunDef false "reachedGoals" ((PVar "graph") (PVar "goals") (PVar "vars") (PCons (PVar "i") (PVar "rest"))) (EIf (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "goals")) (EApp (EApp (EApp (EApp (EVar "reachedGoals") (EVar "graph")) (EVar "goals")) (EVar "vars")) (EVar "rest")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EVar "optionOr") (EListLit)) (EBinOp "|>" (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EFieldAccess (EVar "graph") "ggGoals")) (EApp (EVar "map") (ELam ((PVar "g")) (EApp (EApp (EVar "map") (EVar "openVarKey")) (EFieldAccess (EVar "g") "ogOpen"))))))) (DoLet false false (PVar "fresh") (EApp (EApp (EVar "filterList") (ELam ((PVar "v")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "v")) (EVar "vars"))))) (EApp (EVar "dedupI") (EVar "ids")))) (DoLet false false (PVar "next") (EApp (EApp (EVar "flatMap") (ELam ((PVar "v")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "v")) (EFieldAccess (EVar "graph") "ggAt"))))) (EVar "fresh"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "reachedGoals") (EVar "graph")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "i")) (ELit LUnit)) (EVar "goals"))) (EApp (EApp (EVar "IdMap.union") (EApp (EVar "idSet") (EVar "fresh"))) (EVar "vars"))) (EBinOp "++" (EVar "next") (EVar "rest"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DData Public "AlikeComponents" () ((variant "AlikeComponents" (ConNamed (field "acFirst" (TyApp (TyCon "List") (TyCon "OpenVar"))) (field "acOthers" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "OpenVar"))))))) ())
(DTypeSig true "alikeComponents" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "IndexBound"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "OpenGoal"))) (TyApp (TyCon "List") (TyCon "AlikeComponents")))))
(DFunDef false "alikeComponents" ((PVar "bounds") (PVar "components")) (EBlock (DoLet false true (PVar "place") (ELam ((PTuple (PVar "firsts") (PVar "others"))) (ELam ((PVar "component")) (EBlock (DoLet false false (PVar "cells") (EApp (EVar "openCellsOf") (EVar "component"))) (DoLet false false (PVar "key") (EApp (EApp (EApp (EVar "componentKey") (EVar "bounds")) (EVar "component")) (EVar "cells"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "others")) (arm (PCon "Some" (PVar "alike")) () (ETuple (EVar "firsts") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (EVar "cells") (EVar "alike"))) (EVar "others")))) (arm (PCon "None") () (ETuple (EBinOp "::" (ETuple (EVar "key") (EVar "cells")) (EVar "firsts")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EListLit)) (EVar "others")))))))))) (DoLet false false (PTuple (PVar "firsts") (PVar "others")) (EApp (EApp (EApp (EVar "fold") (EVar "place")) (ETuple (EListLit) (EVar "omEmpty"))) (EVar "components"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "key") (PVar "cells"))) (ERecordCreate "AlikeComponents" ((fa "acFirst" (EVar "cells")) (fa "acOthers" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "others")))))))) (EApp (EVar "reverse") (EVar "firsts"))))))
(DTypeSig true "joinAlike" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "AlikeComponents") (TyCon "Unit"))))
(DFunDef false "joinAlike" ((PVar "mctx") (PRec "AlikeComponents" ((rf "acFirst" None) (rf "acOthers" None)) false)) (EBlock (DoLet false true (PVar "join") (ELam ((PTuple (PVar "first") (PVar "other"))) (EMatch (ETuple (EVar "first") (EVar "other")) (arm (PTuple (PCon "OpenRow" (PVar "row")) (PCon "OpenRow" (PVar "cell"))) () (EApp (EApp (EApp (EVar "bindRow") (EVar "mctx")) (EVar "cell")) (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "row"))))) (arm (PTuple (PCon "OpenAuth" (PVar "q")) (PCon "OpenAuth" (PVar "cell"))) () (EApp (EApp (EVar "linkAuthvar") (EVar "cell")) (EApp (EVar "AVar") (EVar "q")))) (arm PWild () (EApp (EApp (EApp (EVar "unify") (EVar "mctx")) (EApp (EVar "openMono") (EVar "other"))) (EApp (EVar "openMono") (EVar "first"))))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "cells")) (EApp (EApp (EVar "each") (EVar "join")) (EApp (EApp (EVar "zip") (EVar "acFirst")) (EVar "cells"))))) (EVar "acOthers")))))
(DTypeSig true "openTypeIds" (TyFun (TyApp (TyCon "List") (TyCon "OpenVar")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "openTypeIds" ((PVar "open")) (EApp (EApp (EVar "flatMap") (EBinOp "<<" (EVar "monoUnboundIds") (EVar "openMono"))) (EVar "open")))
(DTypeSig false "openCellsOf" (TyFun (TyApp (TyCon "List") (TyCon "OpenGoal")) (TyApp (TyCon "List") (TyCon "OpenVar"))))
(DFunDef false "openCellsOf" ((PVar "component")) (EBlock (DoLet false true (PVar "add") (ELam ((PTuple (PVar "seen") (PVar "cells"))) (ELam ((PVar "c")) (EIf (EApp (EApp (EVar "IdMap.has") (EApp (EVar "openVarKey") (EVar "c"))) (EVar "seen")) (ETuple (EVar "seen") (EVar "cells")) (ETuple (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "openVarKey") (EVar "c"))) (ELit LUnit)) (EVar "seen")) (EBinOp "::" (EVar "c") (EVar "cells"))))))) (DoExpr (EApp (EVar "reverse") (EApp (EVar "snd") (EApp (EApp (EApp (EVar "fold") (EVar "add")) (ETuple (EVar "IdMap.empty") (EListLit))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "ogOpen"))) (EVar "component"))))))))
(DTypeSig false "componentKey" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "IndexBound"))) (TyFun (TyApp (TyCon "List") (TyCon "OpenGoal")) (TyFun (TyApp (TyCon "List") (TyCon "OpenVar")) (TyCon "String")))))
(DFunDef false "componentKey" ((PVar "bounds") (PVar "component") (PVar "cells")) (EBlock (DoLet false false (PVar "places") (EApp (EVar "IdMap.fromList") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "i") (PVar "c"))) (ETuple (EApp (EVar "openVarKey") (EVar "c")) (EVar "i")))) (EApp (EVar "indexed") (EVar "cells"))))) (DoLet false true (PVar "nameAt") (ELam ((PVar "keyOf")) (ELam ((PVar "id")) (EMatch (EApp (EApp (EVar "IdMap.get") (EApp (EVar "keyOf") (EVar "id"))) (EVar "places")) (arm (PCon "Some" (PVar "i")) () (EBinOp "++" (EBinOp "++" (ELit (LString "o")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "")))) (arm (PCon "None") () (EApp (EVar "intToString") (EVar "id"))))))) (DoLet false false (PVar "argKey") (EApp (EApp (EVar "oblArgKeyNaming") (EApp (EVar "nameAt") (ELam ((PVar "$sec$s")) (EBinOp "*" (ELit (LInt 2)) (EVar "$sec$s"))))) (EApp (EVar "nameAt") (EVar "indexVarKey")))) (DoLet false true (PVar "boundKey") (ELam ((PVar "b")) (EMatch (EVar "b") (arm (PCon "RowBound" (PVar "row")) () (EApp (EVar "argKey") (EApp (EVar "TEff") (EVar "row")))) (arm (PCon "AuthBound" (PVar "q")) () (EApp (EVar "argKey") (EApp (EVar "TAuth") (EVar "q"))))))) (DoLet false true (PVar "boundsOf") (ELam ((PVar "cell")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "openIndexId") (EVar "cell")) (EApp (EVar "flatMap") (ELam ((PVar "id")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "bounds")))))) (EApp (EVar "map") (EVar "boundKey"))) (EVar "sort")) (EVar "unique")) (EApp (EVar "joinWith") (ELit (LString ",")))))) (DoLet false false (PVar "goals") (EApp (EApp (EVar "joinWith") (ELit (LString ";"))) (EApp (EApp (EVar "map") (ELam ((PVar "g")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EApp (EApp (EVar "ifaceWordOf") (EFieldAccess (EFieldAccess (EVar "g") "ogIface") "irOrigin")) (EFieldAccess (EFieldAccess (EVar "g") "ogIface") "irName"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EApp (EVar "map") (EVar "argKey")) (EFieldAccess (EVar "g") "ogArgs"))))) (ELit (LString ""))))) (EVar "component")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "goals"))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ";"))) (EApp (EApp (EVar "map") (EVar "boundsOf")) (EVar "cells"))))) (ELit (LString ""))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" false) (mem "OpenEffectScope" true) (mem "UObligation" false) (mem "siteFor" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "authCellsIn" false) (mem "containsI" false) (mem "effectCells" false) (mem "effvarLevel" false) (mem "monoUnboundIds" false) (mem "monoVarCells" false) (mem "oblArgKeyNaming" false) (mem "schemeAuthIds" false) (mem "schemeIds" false) (mem "tyvarId" false) (mem "dedupI" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "goalsCarried" false) (mem "passAnnotatedGoals" false) (mem "uOblArgs" false))))
(DUse false (UseGroup ("types" "tc_solve_check") ((mem "connectedIds" false))))
(DUse false (UseGroup ("types" "tc_solve_entail") ((mem "undecidedGoals" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "mctxAt" false) (mem "wLive" false) (mem "wWindow" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "bindRow" false) (mem "closeVariables" false) (mem "lowerAuthLevels" false) (mem "lowerRowLevels" false) (mem "monoUnboundVarLevels" false) (mem "unify" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "Authvar" true) (mem "authVars" false) (mem "authvarId" false) (mem "authvarLevel" false) (mem "isClosedLevel" false) (mem "linkAuthvar" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" true) (mem "Effvar" true) (mem "effvarId" false))))
(DUse false (UseGroup ("types" "effect_solver") ((mem "ScopeRoles" true) (mem "IndexBound" true))))
(DUse false (UseAlias ("types" "effect_solver") "EffectSolver"))
(DUse false (UseGroup ("types" "repr") ((mem "AuthResidual" true) (mem "IfaceRef" true) (mem "Mono" true) (mem "Scheme" true) (mem "Tyvar" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "ifaceWordOf" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "joinWith" false) (mem "lenKey" false))))
(DUse false (UseGroup ("list") ((mem "indexed" false) (mem "reverse" false) (mem "sort" false) (mem "unique" false) (mem "zip" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DData Public "GoalIndices" () ((variant "GoalIndices" (ConNamed (field "giRows" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar")))) (field "giAuths" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Authvar"))))))) ())
(DTypeSig false "noIndices" (TyCon "GoalIndices"))
(DFunDef false "noIndices" () (ERecordCreate "GoalIndices" ((fa "giRows" (EVar "IdMap.empty")) (fa "giAuths" (EVar "IdMap.empty")))))
(DTypeSig false "namesNone" (TyFun (TyCon "GoalIndices") (TyCon "Bool")))
(DFunDef false "namesNone" ((PVar "indices")) (EBinOp "&&" (EApp (EVar "IdMap.isEmpty") (EFieldAccess (EVar "indices") "giRows")) (EApp (EVar "IdMap.isEmpty") (EFieldAccess (EVar "indices") "giAuths"))))
(DTypeSig false "indicesBut" (TyFun (TyCon "GoalIndices") (TyFun (TyCon "GoalIndices") (TyCon "GoalIndices"))))
(DFunDef false "indicesBut" ((PVar "left") (PVar "indices")) (ERecordCreate "GoalIndices" ((fa "giRows" (EApp (EApp (EVar "IdMap.difference") (EFieldAccess (EVar "indices") "giRows")) (EFieldAccess (EVar "left") "giRows"))) (fa "giAuths" (EApp (EApp (EVar "IdMap.difference") (EFieldAccess (EVar "indices") "giAuths")) (EFieldAccess (EVar "left") "giAuths"))))))
(DTypeSig false "indicesIn" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "GoalIndices")))
(DFunDef false "indicesIn" ((PVar "types")) (ERecordCreate "GoalIndices" ((fa "giRows" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "effectCells") (EVar "t")) (EVar "acc")))) (EVar "IdMap.empty")) (EVar "types"))) (fa "giAuths" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EVar "acc")))) (EVar "IdMap.empty")) (EVar "types"))))))
(DTypeSig false "ownIndices" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "GoalIndices")))))
(DFunDef false "ownIndices" ((PVar "mctx") (PVar "outer") (PVar "args")) (EBlock (DoLet false false (PVar "all") (EApp (EVar "indicesIn") (EVar "args"))) (DoLet false true (PVar "owned") (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EApp (EVar "ownsLevel") (EVar "outer")) (EApp (EVar "effvarLevel") (EVar "cell"))) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidEffvarsRef") "value")))))) (DoExpr (ERecordCreate "GoalIndices" ((fa "giRows" (EApp (EApp (EMethodRef "filter") (EVar "owned")) (EFieldAccess (EDictApp "all") "giRows"))) (fa "giAuths" (EApp (EApp (EMethodRef "filter") (EApp (EApp (EVar "ownsAuthority") (EVar "mctx")) (EVar "outer"))) (EFieldAccess (EDictApp "all") "giAuths"))))))))
(DTypeSig false "ownsAuthority" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")))))
(DFunDef false "ownsAuthority" ((PVar "mctx") (PVar "outer") (PVar "cell")) (EBinOp "&&" (EApp (EApp (EVar "ownsLevel") (EVar "outer")) (EApp (EVar "authvarLevel") (EVar "cell"))) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef") "value")))))
(DTypeSig false "ownsLevel" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "ownsLevel" ((PVar "outer") (PVar "level")) (EBinOp "&&" (EBinOp ">" (EVar "level") (EVar "outer")) (EApp (EVar "not") (EApp (EVar "isClosedLevel") (EVar "level")))))
(DTypeSig false "liveGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "OpenEffectScope") (TyApp (TyCon "List") (TyCon "UObligation")))))
(DFunDef false "liveGoals" ((PVar "mctx") (PVar "scope")) (EBinOp "++" (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EFieldAccess (EVar "scope") "oesImplObls")) (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EFieldAccess (EVar "scope") "oesObls"))))
(DTypeSig false "indexedGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "indexedGoals" ((PVar "mctx") (PVar "outer") (PVar "goals")) (EBinOp "|>" (EBinOp "|>" (EVar "goals") (EApp (EMethodRef "map") (ELam ((PVar "o")) (ETuple (EVar "o") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))))) (EApp (EVar "filterList") (ELam ((PTuple PWild (PVar "args"))) (EApp (EVar "not") (EApp (EVar "namesNone") (EApp (EApp (EApp (EVar "ownIndices") (EVar "mctx")) (EVar "outer")) (EVar "args"))))))))
(DTypeSig false "leaveGoalIndices" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "UObligation"))))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "GoalIndices")))))
(DFunDef false "leaveGoalIndices" ((PVar "mctx") (PVar "leaves") (PVar "quantifying")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes") "value") (arm (PCons (PVar "scope") PWild) () (EBlock (DoLet false false (PVar "outer") (EBinOp "-" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1)))) (DoLet false false (PVar "goals") (EApp (EApp (EVar "liveGoals") (EVar "mctx")) (EVar "scope"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "indexedGoals") (EVar "mctx")) (EVar "outer")) (EApp (EApp (EApp (EVar "leaves") (EVar "mctx")) (EVar "outer")) (EVar "goals"))) (arm (PList) () (EVar "noIndices")) (arm (PVar "indexed") () (EBlock (DoLet false false (PVar "carried") (EApp (EApp (EVar "IdMap.union") (EApp (EApp (EVar "quantifiedByAll") (EVar "outer")) (EVar "quantifying"))) (EApp (EApp (EApp (EApp (EVar "joinedTypeIds") (EVar "mctx")) (EVar "outer")) (EVar "quantifying")) (EVar "goals")))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "indexed") (EApp (EVar "filterList") (ELam ((PTuple PWild (PVar "args"))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "carried")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))))) (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "o") (PVar "args"))) (EApp (EApp (EApp (EApp (EVar "undecidedGoals") (ERecordUpdate (EApp (EVar "siteFor") (EVar "mctx")) ((fa "sxSite" (EFieldAccess (EVar "o") "loc"))))) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EVar "args")))))) (EApp (EApp (EVar "ownIndices") (EVar "mctx")) (EVar "outer"))) (EApp (EApp (EVar "withRelatedAuths") (EVar "mctx")) (EVar "outer"))) (EApp (EApp (EVar "withoutDeclared") (EVar "mctx")) (EVar "outer"))) (EApp (EApp (EVar "lowerIndices") (EVar "mctx")) (EVar "outer")))))))))) (arm (PList) () (EVar "noIndices"))))
(DTypeSig true "goalsReachingOut" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "UObligation")))))))
(DFunDef false "goalsReachingOut" ((PVar "heads") (PVar "mctx") (PVar "outer") (PVar "goals")) (EBlock (DoLet false false (PVar "typed") (EApp (EApp (EMethodRef "map") (ELam ((PVar "o")) (ETuple (EVar "o") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))))) (EVar "goals"))) (DoLet false false (PVar "quantified") (EApp (EVar "idSet") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "heads")))) (DoLet false false (PVar "older") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "id") (PVar "level"))) (EIf (EBinOp "&&" (EBinOp "<=" (EVar "level") (EVar "outer")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "quantified")))) (EApp (EVar "Some") (ETuple (EVar "id") (ELit LUnit))) (EVar "None")))) (EApp (EApp (EDictApp "flatMap") (EBinOp ">>" (EVar "snd") (EApp (EDictApp "flatMap") (EVar "monoUnboundVarLevels")))) (EVar "typed")))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "older")) (EListLit) (EBlock (DoLet false false (PVar "reached") (EApp (EApp (EApp (EVar "connectedIds") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EVar "IdMap.fromList") (EVar "older"))) (EVar "goals"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EVar "typed") (EApp (EVar "filterList") (ELam ((PTuple PWild (PVar "args"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "reached")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args")))))) (EApp (EMethodRef "map") (EVar "fst")))))))))
(DTypeSig false "idSet" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "idSet" ((PVar "ids")) (EApp (EVar "IdMap.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "id")) (ETuple (EVar "id") (ELit LUnit)))) (EVar "ids"))))
(DTypeSig false "ownTypeIds" (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "ownTypeIds" ((PVar "outer") (PVar "t")) (EApp (EVar "IdMap.fromList") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "id") (PVar "level"))) (EIf (EBinOp ">" (EVar "level") (EVar "outer")) (EApp (EVar "Some") (ETuple (EVar "id") (ELit LUnit))) (EVar "None")))) (EApp (EVar "monoUnboundVarLevels") (EVar "t")))))
(DTypeSig false "quantifiedByAll" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "quantifiedByAll" (PWild (PList)) (EVar "IdMap.empty"))
(DFunDef false "quantifiedByAll" ((PVar "outer") (PCons (PVar "first") (PVar "rest"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "IdMap.intersection") (EVar "acc")) (EApp (EApp (EVar "ownTypeIds") (EVar "outer")) (EVar "t"))))) (EApp (EApp (EVar "ownTypeIds") (EVar "outer")) (EVar "first"))) (EVar "rest")))
(DTypeSig false "joinedTypeIds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "joinedTypeIds" ((PVar "mctx") (PVar "outer") (PVar "types") (PVar "goals")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EApp (EVar "openGoals") (EVar "mctx")) (EVar "outer")) (EApp (EApp (EApp (EApp (EVar "scopeOfTypes") (EVar "mctx")) (EVar "outer")) (EVar "types")) (EVar "IdMap.empty"))) (EVar "goals")) (EVar "anchoredComponents")) (EApp (EDictApp "flatMap") (EApp (EDictApp "flatMap") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "ogOpen"))))) (EApp (EMethodRef "filterMap") (ELam ((PVar "v")) (EMatch (EVar "v") (arm (PCon "OpenType" (PVar "c")) () (EApp (EVar "Some") (EApp (EVar "tyvarId") (EVar "c")))) (arm PWild () (EVar "None")))))) (EVar "idSet")))
(DTypeSig false "withRelatedAuths" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "GoalIndices") (TyCon "GoalIndices")))))
(DFunDef false "withRelatedAuths" ((PVar "mctx") (PVar "outer") (PVar "left")) (EIf (EApp (EVar "IdMap.isEmpty") (EFieldAccess (EVar "left") "giAuths")) (EVar "left") (EIf (EVar "otherwise") (ERecordUpdate (EVar "left") ((fa "giAuths" (EApp (EApp (EApp (EVar "EffectSolver.relatedAuths") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EFieldAccess (EVar "left") "giAuths")) (EApp (EApp (EVar "ownsAuthority") (EVar "mctx")) (EVar "outer")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "withoutDeclared" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "GoalIndices") (TyCon "GoalIndices")))))
(DFunDef false "withoutDeclared" ((PVar "mctx") (PVar "outer") (PVar "left")) (EIf (EApp (EVar "namesNone") (EVar "left")) (EVar "left") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "cells") (EFieldAccess (EVar "mctx") "mcCells")) (DoLet false true (PVar "rowDeclared") (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EApp (EVar "ownsLevel") (EVar "outer")) (EApp (EVar "effvarLevel") (EVar "cell"))) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EVar "cells") "rigidEffvarsRef") "value"))))) (DoLet false true (PVar "authDeclared") (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EApp (EVar "ownsLevel") (EVar "outer")) (EApp (EVar "authvarLevel") (EVar "cell"))) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EVar "cells") "rigidAuthvarsRef") "value"))))) (DoLet false false (PTuple (PVar "rows") (PVar "auths")) (EApp (EApp (EApp (EVar "EffectSolver.aboveDeclared") (EFieldAccess (EVar "cells") "effectSummaries")) (EVar "rowDeclared")) (EVar "authDeclared"))) (DoExpr (ERecordCreate "GoalIndices" ((fa "giRows" (EApp (EApp (EVar "IdMap.difference") (EFieldAccess (EVar "left") "giRows")) (EVar "rows"))) (fa "giAuths" (EApp (EApp (EVar "IdMap.difference") (EFieldAccess (EVar "left") "giAuths")) (EVar "auths"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "lowerIndices" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "GoalIndices") (TyCon "GoalIndices")))))
(DFunDef false "lowerIndices" ((PVar "mctx") (PVar "outer") (PVar "left")) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "cell")) (EApp (EApp (EApp (EVar "lowerRowLevels") (EVar "mctx")) (EVar "outer")) (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "cell")))))) (EApp (EVar "IdMap.values") (EFieldAccess (EVar "left") "giRows")))) (DoExpr (EApp (EApp (EDictApp "each") (EBinOp "<<" (EApp (EApp (EVar "lowerAuthLevels") (EVar "mctx")) (EVar "outer")) (EVar "AVar"))) (EApp (EVar "IdMap.values") (EFieldAccess (EVar "left") "giAuths")))) (DoExpr (EApp (EApp (EVar "EffectSolver.leaveChoices") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EFieldAccess (EVar "left") "giRows"))) (DoExpr (EVar "left"))))
(DTypeSig false "leavingIndices" (TyFun (TyCon "GoalIndices") (TyFun (TyCon "ScopeRoles") (TyCon "ScopeRoles"))))
(DFunDef false "leavingIndices" ((PVar "left") (PVar "roles")) (EBlock (DoLet false true (PVar "ids") (ELam ((PVar "cells")) (EApp (EApp (EMethodRef "map") (ELam (PWild) (ELit LUnit))) (EVar "cells")))) (DoExpr (ERecordUpdate (EVar "roles") ((fa "rlOutward" (EApp (EApp (EVar "IdMap.union") (EApp (EVar "ids") (EFieldAccess (EVar "left") "giAuths"))) (EFieldAccess (EVar "roles") "rlOutward"))) (fa "rlOutwardRows" (EApp (EApp (EVar "IdMap.union") (EApp (EVar "ids") (EFieldAccess (EVar "left") "giRows"))) (EFieldAccess (EVar "roles") "rlOutwardRows"))))))))
(DTypeSig false "carriedIndices" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "GoalIndices"))))
(DFunDef false "carriedIndices" ((PVar "mctx") (PVar "quantifying")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes") "value") (arm (PCons (PVar "scope") PWild) ((GBool (EApp (EVar "isNonEmptyL") (EVar "quantifying")))) (EBlock (DoLet false false (PVar "outer") (EBinOp "-" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "carriedBy") (EVar "mctx")) (EVar "outer")) (EVar "quantifying")) (EApp (EApp (EVar "liveGoals") (EVar "mctx")) (EVar "scope")))))) (arm PWild () (EVar "noIndices"))))
(DTypeSig false "carriedBy" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "GoalIndices"))))))
(DFunDef false "carriedBy" ((PVar "mctx") (PVar "outer") (PVar "quantifying") (PVar "goals")) (EBlock (DoLet false true (PVar "owns") (ELam ((PVar "args")) (EApp (EVar "not") (EApp (EVar "namesNone") (EApp (EApp (EApp (EVar "ownIndices") (EVar "mctx")) (EVar "outer")) (EVar "args")))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "o")) (EApp (EVar "owns") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))))) (EVar "goals"))) (EVar "noIndices") (EBlock (DoLet false false (PVar "declared") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (DoLet false false (PVar "typed") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "quantifying") (EApp (EDictApp "flatMap") (EBinOp "<<" (EVar "IdMap.keys") (EApp (EVar "ownTypeIds") (EVar "outer"))))) (EApp (EVar "filterList") (ELam ((PVar "id")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "id"))) (EVar "declared")))))) (EVar "idSet"))) (DoLet false false (PVar "quantified") (EApp (EApp (EVar "IdMap.union") (EVar "typed")) (EApp (EApp (EApp (EApp (EVar "joinedTypeIds") (EVar "mctx")) (EVar "outer")) (EVar "quantifying")) (EVar "goals")))) (DoExpr (EApp (EApp (EApp (EVar "ownIndices") (EVar "mctx")) (EVar "outer")) (EApp (EApp (EApp (EApp (EVar "carriedTypes") (EVar "mctx")) (EVar "quantified")) (EVar "owns")) (EVar "goals")))))))))
(DTypeSig false "carriedTypes" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "carriedTypes" ((PVar "mctx") (PVar "quantified") (PVar "wanted") (PVar "goals")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "goals") (EApp (EMethodRef "map") (ELam ((PVar "o")) (ETuple (EVar "o") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))))) (EApp (EVar "filterList") (ELam ((PTuple PWild (PVar "args"))) (EBinOp "&&" (EApp (EVar "wanted") (EVar "args")) (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "quantified")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))))) (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "o") (PVar "args"))) (EApp (EApp (EApp (EApp (EVar "goalsCarried") (EApp (EApp (EVar "mctxAt") (EFieldAccess (EVar "o") "loc")) (EVar "mctx"))) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EVar "args")))))))
(DTypeSig false "carryingIndices" (TyFun (TyCon "GoalIndices") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "ScopeRoles") (TyCon "ScopeRoles")))))
(DFunDef false "carryingIndices" ((PVar "carried") (PVar "members") (PVar "roles")) (EBlock (DoLet false false (PVar "rows") (EFieldAccess (EVar "carried") "giRows")) (DoLet false true (PVar "auths") (ELam (PWild) (EApp (EVar "idSet") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "cell")) (EApp (EApp (EMethodRef "map") (EVar "authvarId")) (EApp (EVar "authVars") (EApp (EVar "AVar") (EVar "cell")))))) (EApp (EVar "IdMap.values") (EFieldAccess (EVar "carried") "giAuths")))))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "IdMap.isEmpty") (EFieldAccess (EVar "carried") "giAuths")) (EApp (EVar "isEmptyL") (EVar "members"))) (ERecordUpdate (EVar "roles") ((fa "rlCarriedRows" (EVar "rows")))) (ERecordUpdate (EVar "roles") ((fa "rlCarriedRows" (EVar "rows")) (fa "rlQuantified" (ELam (PWild) (EApp (EApp (EVar "IdMap.union") (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "members"))) (EApp (EVar "auths") (ELit LUnit)))) (EApp (EFieldAccess (EVar "roles") "rlQuantified") (ELit LUnit))))) (fa "rlTyped" (EApp (EApp (EMethodRef "map") (EApp (EVar "IdMap.union") (EApp (EVar "auths") (ELit LUnit)))) (EFieldAccess (EVar "roles") "rlTyped"))) (fa "rlMemberAuths" (ELam (PWild) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "index") (PVar "own"))) (EIf (EApp (EApp (EVar "containsI") (EMethodRef "index")) (EVar "members")) (EApp (EApp (EVar "IdMap.union") (EApp (EVar "auths") (ELit LUnit))) (EVar "own")) (EVar "own")))) (EApp (EVar "indexed") (EApp (EFieldAccess (EVar "roles") "rlMemberAuths") (ELit LUnit))))))))))))
(DTypeSig true "suppliedByContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))
(DFunDef false "suppliedByContext" ((PVar "mctx") (PVar "types") (PVar "goals")) (EIf (EApp (EVar "IdMap.isEmpty") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EVar "acc")))) (EVar "IdMap.empty")) (EVar "types"))) (EVar "IdMap.empty") (EBlock (DoLet false false (PVar "outer") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (DoExpr (EApp (EApp (EMethodRef "map") (ELam (PWild) (ELit LUnit))) (EFieldAccess (EApp (EApp (EApp (EApp (EVar "carriedBy") (EVar "mctx")) (EVar "outer")) (EVar "types")) (EVar "goals")) "giAuths"))))))
(DTypeSig true "quantifyCarriedIndices" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Scheme")) (TyApp (TyCon "List") (TyCon "Scheme"))))))
(DFunDef false "quantifyCarriedIndices" ((PVar "mctx") (PVar "goals") (PVar "schemes")) (EBlock (DoLet false false (PVar "outer") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (DoLet false false (PVar "typed") (EApp (EVar "idSet") (EApp (EApp (EDictApp "flatMap") (EVar "schemeIds")) (EVar "schemes")))) (DoLet false false (PVar "rows") (EApp (EApp (EMethodRef "map") (EBinOp "<<" (EVar "idSet") (EVar "schemeRowIds"))) (EVar "schemes"))) (DoLet false false (PVar "auths") (EApp (EApp (EMethodRef "map") (EBinOp "<<" (EVar "idSet") (EVar "schemeAuthIds"))) (EVar "schemes"))) (DoLet false true (PVar "someLacks") (ELam ((PVar "id")) (ELam ((PVar "sets")) (EBinOp "&&" (EApp (EApp (EVar "anyList") (EApp (EVar "IdMap.has") (EVar "id"))) (EVar "sets")) (EApp (EVar "not") (EApp (EApp (EVar "allList") (EApp (EVar "IdMap.has") (EVar "id"))) (EVar "sets"))))))) (DoLet false true (PVar "namesNew") (ELam ((PVar "args")) (EBinOp "||" (EApp (EVar "not") (EApp (EVar "namesNone") (EApp (EApp (EApp (EVar "ownIndices") (EVar "mctx")) (EVar "outer")) (EVar "args")))) (EMatch (EVar "schemes") (arm (PCons PWild (PCons PWild PWild)) () (EBlock (DoLet false false (PVar "all") (EApp (EVar "indicesIn") (EVar "args"))) (DoExpr (EBinOp "||" (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EApp (EVar "someLacks") (EVar "id")) (EVar "rows")))) (EApp (EVar "IdMap.keys") (EFieldAccess (EDictApp "all") "giRows"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EApp (EVar "someLacks") (EVar "id")) (EVar "auths")))) (EApp (EVar "IdMap.keys") (EFieldAccess (EDictApp "all") "giAuths"))))))) (arm PWild () (EVar "False")))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "carriedTypes") (EVar "mctx")) (EVar "typed")) (EVar "namesNew")) (EVar "goals")) (arm (PList) () (EVar "schemes")) (arm (PVar "carried") () (EBlock (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "ownIndices") (EVar "mctx")) (EVar "outer")) (EVar "carried"))) (DoLet false false (PVar "all") (EApp (EVar "indicesIn") (EVar "carried"))) (DoLet false true (PVar "known") (ELam ((PVar "ids")) (ELam ((PVar "sets")) (ELam ((PVar "id")) (ELam (PWild) (EBinOp "||" (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "ids")) (EApp (EApp (EVar "anyList") (EApp (EVar "IdMap.has") (EVar "id"))) (EVar "sets")))))))) (DoLet false false (PVar "named") (ERecordCreate "GoalIndices" ((fa "giRows" (EApp (EApp (EVar "IdMap.filterWithKey") (EApp (EApp (EVar "known") (EFieldAccess (EVar "own") "giRows")) (EVar "rows"))) (EFieldAccess (EDictApp "all") "giRows"))) (fa "giAuths" (EApp (EApp (EVar "IdMap.filterWithKey") (EApp (EApp (EVar "known") (EFieldAccess (EVar "own") "giAuths")) (EVar "auths"))) (EFieldAccess (EDictApp "all") "giAuths")))))) (DoExpr (EApp (EApp (EVar "endScopes") (EVar "mctx")) (EVar "own"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "scheme")) (EIf (EApp (EVar "isEmptyL") (EApp (EVar "schemeIds") (EVar "scheme"))) (EVar "scheme") (EApp (EApp (EVar "quantifyingIndices") (EVar "named")) (EVar "scheme"))))) (EVar "schemes")))))))))
(DTypeSig true "quantifyStatedContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "Scheme") (TyCon "Scheme")))))
(DFunDef false "quantifyStatedContext" ((PVar "mctx") (PVar "context") (PVar "scheme")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "ownIndices") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "context"))) (DoExpr (EApp (EApp (EVar "endScopes") (EVar "mctx")) (EVar "own"))) (DoExpr (EApp (EApp (EVar "quantifyingIndices") (EVar "own")) (EVar "scheme")))))
(DTypeSig false "endScopes" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalIndices") (TyCon "Unit"))))
(DFunDef false "endScopes" ((PVar "mctx") (PVar "indices")) (EBlock (DoLet false true (PVar "ends") (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "closeVariables") (EVar "mctx")) (EApp (EApp (EVar "EffRow") (EListLit)) (EVar "None"))) (EVar "t")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "cell")) (EApp (EVar "ends") (EApp (EVar "TEff") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "cell"))))))) (EApp (EVar "IdMap.values") (EFieldAccess (EVar "indices") "giRows")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "cell")) (EApp (EVar "ends") (EApp (EVar "TAuth") (EApp (EVar "AVar") (EVar "cell")))))) (EApp (EVar "IdMap.values") (EFieldAccess (EVar "indices") "giAuths"))))))
(DTypeSig false "quantifyingIndices" (TyFun (TyCon "GoalIndices") (TyFun (TyCon "Scheme") (TyCon "Scheme"))))
(DFunDef false "quantifyingIndices" ((PVar "named") (PCon "Forall" (PVar "ids") (PVar "rows") (PVar "auths") (PVar "kept") (PVar "force") (PVar "body"))) (EBlock (DoLet false true (PVar "newIn") (ELam ((PVar "own")) (ELam ((PVar "cells")) (EApp (EVar "IdMap.keys") (EApp (EApp (EVar "IdMap.difference") (EVar "cells")) (EApp (EVar "idSet") (EVar "own"))))))) (DoLet false true (PVar "typed") (ELam (PWild) (EApp (EApp (EVar "IdMap.union") (EApp (EApp (EVar "authCellsIn") (EVar "body")) (EVar "IdMap.empty"))) (EApp (EApp (EVar "authCellsIn") (EApp (EVar "TEff") (EVar "force"))) (EVar "IdMap.empty"))))) (DoLet false false (PVar "sourceless") (EIf (EApp (EVar "IdMap.isEmpty") (EFieldAccess (EVar "named") "giAuths")) (EFieldAccess (EVar "named") "giAuths") (EApp (EApp (EVar "IdMap.difference") (EFieldAccess (EVar "named") "giAuths")) (EApp (EVar "typed") (ELit LUnit))))) (DoLet false false (PVar "sources") (EApp (EApp (EMethodRef "map") (ELam ((PVar "cell")) (ERecordCreate "AuthResidual" ((fa "arLower" (EApp (EVar "AVar") (EVar "cell"))) (fa "arUpper" (EApp (EVar "AVar") (EVar "cell"))) (fa "arExact" (EVar "False")))))) (EApp (EVar "IdMap.values") (EVar "sourceless")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EVar "ids")) (EBinOp "++" (EVar "rows") (EApp (EApp (EVar "newIn") (EVar "rows")) (EFieldAccess (EVar "named") "giRows")))) (EBinOp "++" (EVar "auths") (EApp (EApp (EVar "newIn") (EVar "auths")) (EFieldAccess (EVar "named") "giAuths")))) (EBinOp "++" (EVar "kept") (EVar "sources"))) (EVar "force")) (EVar "body")))))
(DTypeSig true "withContextSources" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "Scheme") (TyCon "Scheme"))))
(DFunDef false "withContextSources" ((PVar "context") (PVar "scheme")) (EApp (EApp (EVar "quantifyingIndices") (EApp (EVar "indicesIn") (EVar "context"))) (EVar "scheme")))
(DTypeSig false "schemeRowIds" (TyFun (TyCon "Scheme") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "schemeRowIds" ((PCon "Forall" PWild (PVar "rows") PWild PWild PWild PWild)) (EVar "rows"))
(DTypeSig true "goalRoles" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "UObligation"))))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "ScopeRoles") (TyCon "ScopeRoles"))))))))
(DFunDef false "goalRoles" ((PVar "mctx") (PVar "leaves") (PVar "quantifying") (PVar "carrying") (PVar "members") (PVar "roles")) (EBlock (DoExpr (EApp (EApp (EVar "joinAlikeGoals") (EVar "mctx")) (EVar "carrying"))) (DoLet false false (PVar "left") (EApp (EApp (EApp (EVar "leaveGoalIndices") (EVar "mctx")) (EVar "leaves")) (EVar "quantifying"))) (DoLet false false (PVar "stated") (EApp (EVar "indicesIn") (EApp (EApp (EVar "passAnnotatedGoals") (EVar "mctx")) (EBinOp "+" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1)))))) (DoLet false false (PVar "carried") (EApp (EApp (EVar "indicesBut") (EVar "stated")) (EApp (EApp (EVar "carriedIndices") (EVar "mctx")) (EVar "carrying")))) (DoExpr (EApp (EApp (EApp (EVar "carryingIndices") (EVar "carried")) (EVar "members")) (EApp (EApp (EVar "leavingIndices") (EVar "left")) (EVar "roles"))))))
(DTypeSig false "joinAlikeGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))
(DFunDef false "joinAlikeGoals" ((PVar "mctx") (PVar "quantifying")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes") "value") (arm (PCons (PVar "scope") PWild) ((GBool (EApp (EVar "isNonEmptyL") (EVar "quantifying")))) (EBlock (DoLet false false (PVar "outer") (EBinOp "-" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1)))) (DoLet false false (PVar "goals") (EApp (EApp (EVar "liveGoals") (EVar "mctx")) (EVar "scope"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "indexedGoals") (EVar "mctx")) (EVar "outer")) (EVar "goals")) (arm (PCons PWild (PCons PWild PWild)) () (EBlock (DoExpr (EApp (EApp (EVar "EffectSolver.joinInclusionCycles") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidEffvarsRef") "value"))) (DoLet false false (PTuple (PVar "bounds") (PVar "held")) (EApp (EVar "EffectSolver.indexBounds") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries"))) (DoLet false false (PVar "named") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "indicesBeside") (EVar "t")) (EVar "acc")))) (EVar "held")) (EVar "quantifying"))) (DoLet false true (PVar "namesIndex") (ELam ((PVar "g")) (EApp (EApp (EVar "anyList") (ELam ((PVar "v")) (EMatch (EVar "v") (arm (PCon "OpenType" PWild) () (EVar "False")) (arm PWild () (EVar "True"))))) (EFieldAccess (EVar "g") "ogOpen")))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EApp (EVar "openGoals") (EVar "mctx")) (EVar "outer")) (EApp (EApp (EApp (EApp (EVar "scopeOfTypes") (EVar "mctx")) (EVar "outer")) (EVar "quantifying")) (EVar "named"))) (EVar "goals")) (EVar "anchoredComponents")) (EApp (EVar "filterList") (EApp (EVar "anyList") (EVar "namesIndex")))) (EApp (EVar "alikeComponents") (EVar "bounds"))) (EApp (EDictApp "each") (EApp (EVar "joinAlike") (EVar "mctx"))))))) (arm PWild () (ELit LUnit)))))) (arm PWild () (ELit LUnit))))
(DTypeSig false "indicesBeside" (TyFun (TyCon "Mono") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "indicesBeside" ((PVar "t") (PVar "acc")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" (PVar "a") PWild (PVar "b")) () (EApp (EApp (EVar "indicesBeside") (EVar "b")) (EApp (EApp (EVar "indexIds") (EVar "a")) (EVar "acc")))) (arm (PVar "other") () (EApp (EApp (EVar "indexIds") (EVar "other")) (EVar "acc")))))
(DTypeSig false "indexIds" (TyFun (TyCon "Mono") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "indexIds" ((PVar "t") (PVar "acc")) (EBlock (DoLet false false (PVar "all") (EApp (EVar "indicesIn") (EListLit (EVar "t")))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EVar "acc") (EApp (EVar "IdMap.union") (EApp (EApp (EMethodRef "map") (ELam (PWild) (ELit LUnit))) (EFieldAccess (EDictApp "all") "giRows")))) (EApp (EVar "IdMap.union") (EApp (EApp (EMethodRef "map") (ELam (PWild) (ELit LUnit))) (EFieldAccess (EDictApp "all") "giAuths")))))))
(DData Public "ScopeTypes" () ((variant "ScopeTypes" (ConNamed (field "stTyped" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "stShared" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "stNamed" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "stHeld" (TyCon "Int"))))) ())
(DTypeSig false "scopeOfTypes" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyCon "ScopeTypes"))))))
(DFunDef false "scopeOfTypes" ((PVar "mctx") (PVar "outer") (PVar "types") (PVar "named")) (ERecordCreate "ScopeTypes" ((fa "stTyped" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "IdMap.union") (EVar "acc")) (EApp (EApp (EVar "ownTypeIds") (EVar "outer")) (EVar "t"))))) (EVar "IdMap.empty")) (EVar "types"))) (fa "stShared" (EApp (EApp (EVar "quantifiedByAll") (EVar "outer")) (EVar "types"))) (fa "stNamed" (EVar "named")) (fa "stHeld" (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes") "value") (arm (PCons (PVar "scope") PWild) () (EFieldAccess (EVar "scope") "oesHeld")) (arm (PList) () (ELit (LInt 0))))))))
(DData Public "OpenVar" () ((variant "OpenType" (ConPos (TyApp (TyCon "Ref") (TyCon "Tyvar")))) (variant "OpenRow" (ConPos (TyApp (TyCon "Ref") (TyCon "Effvar")))) (variant "OpenAuth" (ConPos (TyApp (TyCon "Ref") (TyCon "Authvar"))))) ())
(DTypeSig false "openMono" (TyFun (TyCon "OpenVar") (TyCon "Mono")))
(DFunDef false "openMono" ((PCon "OpenType" (PVar "c"))) (EApp (EVar "TVar") (EVar "c")))
(DFunDef false "openMono" ((PCon "OpenRow" (PVar "c"))) (EApp (EVar "TEff") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "c")))))
(DFunDef false "openMono" ((PCon "OpenAuth" (PVar "c"))) (EApp (EVar "TAuth") (EApp (EVar "AVar") (EVar "c"))))
(DTypeSig false "openVarKey" (TyFun (TyCon "OpenVar") (TyCon "Int")))
(DFunDef false "openVarKey" ((PCon "OpenType" (PVar "c"))) (EBinOp "*" (ELit (LInt 2)) (EApp (EVar "tyvarId") (EVar "c"))))
(DFunDef false "openVarKey" ((PCon "OpenRow" (PVar "c"))) (EApp (EVar "indexVarKey") (EApp (EVar "effvarId") (EVar "c"))))
(DFunDef false "openVarKey" ((PCon "OpenAuth" (PVar "c"))) (EApp (EVar "indexVarKey") (EApp (EVar "authvarId") (EVar "c"))))
(DTypeSig false "indexVarKey" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "indexVarKey" ((PVar "id")) (EBinOp "+" (EBinOp "*" (ELit (LInt 2)) (EVar "id")) (ELit (LInt 1))))
(DTypeSig false "openIndexId" (TyFun (TyCon "OpenVar") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "openIndexId" ((PCon "OpenType" PWild)) (EListLit))
(DFunDef false "openIndexId" ((PCon "OpenRow" (PVar "c"))) (EListLit (EApp (EVar "effvarId") (EVar "c"))))
(DFunDef false "openIndexId" ((PCon "OpenAuth" (PVar "c"))) (EListLit (EApp (EVar "authvarId") (EVar "c"))))
(DData Public "OpenGoal" () ((variant "OpenGoal" (ConNamed (field "ogIface" (TyCon "IfaceRef")) (field "ogArgs" (TyApp (TyCon "List") (TyCon "Mono"))) (field "ogOpen" (TyApp (TyCon "List") (TyCon "OpenVar"))) (field "ogAnchored" (TyCon "Bool")) (field "ogPartial" (TyCon "Bool"))))) ())
(DTypeSig true "openGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "ScopeTypes") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "OpenGoal")))))))
(DFunDef false "openGoals" ((PVar "mctx") (PVar "level") (PVar "types") (PVar "goals")) (EBlock (DoLet false false (PVar "taken") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "localAbs") "lasQuantified") "value")) (DoLet false true (PVar "isOpen") (ELam ((PVar "c")) (EMatch (EUnOp "!" (EVar "c")) (arm (PCon "Unbound" (PVar "id") (PVar "owner")) () (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "owner") (EVar "level")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EVar "types") "stTyped")))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "id"))) (EVar "taken"))))) (arm (PCon "Link" PWild) () (EVar "False"))))) (DoLet false true (PVar "openGoal") (ELam ((PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))) (DoLet false false (PVar "cells") (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args"))) (DoLet false true (PVar "isPartial") (ELam ((PVar "c")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "tyvarId") (EVar "c"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EVar "types") "stTyped")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EVar "types") "stShared")))))))) (DoLet false true (PVar "isAlone") (ELam ((PVar "id")) (ELam (PWild) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EVar "types") "stNamed")))))) (DoLet false false (PVar "indices") (EApp (EApp (EApp (EVar "ownIndices") (EVar "mctx")) (EVar "level")) (EVar "args"))) (DoExpr (EMatch (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "OpenType")) (EApp (EApp (EVar "filterList") (EVar "isOpen")) (EVar "cells"))) (EApp (EApp (EMethodRef "map") (EVar "OpenRow")) (EApp (EVar "IdMap.values") (EApp (EApp (EVar "IdMap.filterWithKey") (EVar "isAlone")) (EFieldAccess (EVar "indices") "giRows"))))) (EApp (EApp (EMethodRef "map") (EVar "OpenAuth")) (EApp (EVar "IdMap.values") (EApp (EApp (EVar "IdMap.filterWithKey") (EVar "isAlone")) (EFieldAccess (EVar "indices") "giAuths"))))) (arm (PList) () (EListLit)) (arm (PVar "open") () (EListLit (ERecordCreate "OpenGoal" ((fa "ogIface" (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (fa "ogArgs" (EVar "args")) (fa "ogOpen" (EVar "open")) (fa "ogAnchored" (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "tyvarId") (EVar "c"))) (EFieldAccess (EVar "types") "stShared")))) (EVar "cells"))) (fa "ogPartial" (EApp (EApp (EVar "anyList") (EVar "isPartial")) (EVar "cells")))))))))))) (DoExpr (EMatch (EApp (EApp (EDictApp "flatMap") (EVar "openGoal")) (EVar "goals")) (arm (PList) () (EListLit)) (arm (PVar "found") () (EBlock (DoLet false false (PVar "judgedHere") (EApp (EVar "idSet") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "h")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EVar "h") "hwGoal")) (EApp (EDictApp "flatMap") (EVar "monoUnboundIds"))) (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "*" (ELit (LInt 2)) (EVar "$sec$s"))))))) (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "heldWrittenGoals")) (EFieldAccess (EVar "types") "stHeld"))))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "g")) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "openVarKey") (EVar "c"))) (EVar "judgedHere"))))) (EFieldAccess (EVar "g") "ogOpen")) (arm (PList) () (EListLit)) (arm (PVar "open") () (EListLit (ERecordUpdate (EVar "g") ((fa "ogOpen" (EVar "open"))))))))) (EVar "found")))))))))
(DData Private "OpenGoalGraph" () ((variant "OpenGoalGraph" (ConNamed (field "ggGoals" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "OpenGoal"))) (field "ggAt" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))) ())
(DTypeSig true "anchoredComponents" (TyFun (TyApp (TyCon "List") (TyCon "OpenGoal")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "OpenGoal")))))
(DFunDef false "anchoredComponents" ((PVar "goals")) (EBlock (DoLet false false (PVar "placed") (EApp (EVar "indexed") (EVar "goals"))) (DoLet false false (PVar "graph") (ERecordCreate "OpenGoalGraph" ((fa "ggGoals" (EApp (EVar "IdMap.fromList") (EVar "placed"))) (fa "ggAt" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "at") (PTuple (PVar "i") (PVar "g"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "c")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "openVarKey") (EVar "c"))) (DoExpr (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (EBinOp "::" (EVar "i") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "m"))))) (EVar "m")))))) (EVar "at")) (EFieldAccess (EVar "g") "ogOpen")))) (EVar "IdMap.empty")) (EVar "placed")))))) (DoLet false true (PVar "componentAt") (ELam ((PTuple (PVar "seen") (PVar "found"))) (ELam ((PTuple (PVar "i") PWild)) (EIf (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "seen")) (ETuple (EVar "seen") (EVar "found")) (EBlock (DoLet false false (PVar "reached") (EApp (EApp (EApp (EApp (EVar "reachedGoals") (EVar "graph")) (EVar "IdMap.empty")) (EVar "IdMap.empty")) (EListLit (EVar "i")))) (DoLet false false (PVar "component") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "j")) (EApp (EApp (EVar "IdMap.get") (EVar "j")) (EFieldAccess (EVar "graph") "ggGoals")))) (EApp (EVar "IdMap.keys") (EVar "reached")))) (DoExpr (ETuple (EApp (EApp (EVar "IdMap.union") (EVar "reached")) (EVar "seen")) (EIf (EBinOp "&&" (EApp (EApp (EVar "anyList") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "ogAnchored"))) (EVar "component")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "ogPartial"))) (EVar "component")))) (EBinOp "::" (EVar "component") (EVar "found")) (EVar "found"))))))))) (DoExpr (EApp (EVar "reverse") (EApp (EVar "snd") (EApp (EApp (EApp (EMethodRef "fold") (EVar "componentAt")) (ETuple (EVar "IdMap.empty") (EListLit))) (EVar "placed")))))))
(DTypeSig false "reachedGoals" (TyFun (TyCon "OpenGoalGraph") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "reachedGoals" (PWild (PVar "goals") PWild (PList)) (EVar "goals"))
(DFunDef false "reachedGoals" ((PVar "graph") (PVar "goals") (PVar "vars") (PCons (PVar "i") (PVar "rest"))) (EIf (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "goals")) (EApp (EApp (EApp (EApp (EVar "reachedGoals") (EVar "graph")) (EVar "goals")) (EVar "vars")) (EVar "rest")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EVar "optionOr") (EListLit)) (EBinOp "|>" (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EFieldAccess (EVar "graph") "ggGoals")) (EApp (EMethodRef "map") (ELam ((PVar "g")) (EApp (EApp (EMethodRef "map") (EVar "openVarKey")) (EFieldAccess (EVar "g") "ogOpen"))))))) (DoLet false false (PVar "fresh") (EApp (EApp (EVar "filterList") (ELam ((PVar "v")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "v")) (EVar "vars"))))) (EApp (EVar "dedupI") (EVar "ids")))) (DoLet false false (PVar "next") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "v")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "v")) (EFieldAccess (EVar "graph") "ggAt"))))) (EVar "fresh"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "reachedGoals") (EVar "graph")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "i")) (ELit LUnit)) (EVar "goals"))) (EApp (EApp (EVar "IdMap.union") (EApp (EVar "idSet") (EVar "fresh"))) (EVar "vars"))) (EBinOp "++" (EVar "next") (EVar "rest"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DData Public "AlikeComponents" () ((variant "AlikeComponents" (ConNamed (field "acFirst" (TyApp (TyCon "List") (TyCon "OpenVar"))) (field "acOthers" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "OpenVar"))))))) ())
(DTypeSig true "alikeComponents" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "IndexBound"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "OpenGoal"))) (TyApp (TyCon "List") (TyCon "AlikeComponents")))))
(DFunDef false "alikeComponents" ((PVar "bounds") (PVar "components")) (EBlock (DoLet false true (PVar "place") (ELam ((PTuple (PVar "firsts") (PVar "others"))) (ELam ((PVar "component")) (EBlock (DoLet false false (PVar "cells") (EApp (EVar "openCellsOf") (EVar "component"))) (DoLet false false (PVar "key") (EApp (EApp (EApp (EVar "componentKey") (EVar "bounds")) (EVar "component")) (EVar "cells"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "others")) (arm (PCon "Some" (PVar "alike")) () (ETuple (EVar "firsts") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (EVar "cells") (EVar "alike"))) (EVar "others")))) (arm (PCon "None") () (ETuple (EBinOp "::" (ETuple (EVar "key") (EVar "cells")) (EVar "firsts")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EListLit)) (EVar "others")))))))))) (DoLet false false (PTuple (PVar "firsts") (PVar "others")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "place")) (ETuple (EListLit) (EVar "omEmpty"))) (EVar "components"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "key") (PVar "cells"))) (ERecordCreate "AlikeComponents" ((fa "acFirst" (EVar "cells")) (fa "acOthers" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "others")))))))) (EApp (EVar "reverse") (EVar "firsts"))))))
(DTypeSig true "joinAlike" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "AlikeComponents") (TyCon "Unit"))))
(DFunDef false "joinAlike" ((PVar "mctx") (PRec "AlikeComponents" ((rf "acFirst" None) (rf "acOthers" None)) false)) (EBlock (DoLet false true (PVar "join") (ELam ((PTuple (PVar "first") (PVar "other"))) (EMatch (ETuple (EVar "first") (EVar "other")) (arm (PTuple (PCon "OpenRow" (PVar "row")) (PCon "OpenRow" (PVar "cell"))) () (EApp (EApp (EApp (EVar "bindRow") (EVar "mctx")) (EVar "cell")) (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "row"))))) (arm (PTuple (PCon "OpenAuth" (PVar "q")) (PCon "OpenAuth" (PVar "cell"))) () (EApp (EApp (EVar "linkAuthvar") (EVar "cell")) (EApp (EVar "AVar") (EVar "q")))) (arm PWild () (EApp (EApp (EApp (EVar "unify") (EVar "mctx")) (EApp (EVar "openMono") (EVar "other"))) (EApp (EVar "openMono") (EVar "first"))))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "cells")) (EApp (EApp (EDictApp "each") (EVar "join")) (EApp (EApp (EVar "zip") (EVar "acFirst")) (EVar "cells"))))) (EVar "acOthers")))))
(DTypeSig true "openTypeIds" (TyFun (TyApp (TyCon "List") (TyCon "OpenVar")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "openTypeIds" ((PVar "open")) (EApp (EApp (EDictApp "flatMap") (EBinOp "<<" (EVar "monoUnboundIds") (EVar "openMono"))) (EVar "open")))
(DTypeSig false "openCellsOf" (TyFun (TyApp (TyCon "List") (TyCon "OpenGoal")) (TyApp (TyCon "List") (TyCon "OpenVar"))))
(DFunDef false "openCellsOf" ((PVar "component")) (EBlock (DoLet false true (PVar "add") (ELam ((PTuple (PVar "seen") (PVar "cells"))) (ELam ((PVar "c")) (EIf (EApp (EApp (EVar "IdMap.has") (EApp (EVar "openVarKey") (EVar "c"))) (EVar "seen")) (ETuple (EVar "seen") (EVar "cells")) (ETuple (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "openVarKey") (EVar "c"))) (ELit LUnit)) (EVar "seen")) (EBinOp "::" (EVar "c") (EVar "cells"))))))) (DoExpr (EApp (EVar "reverse") (EApp (EVar "snd") (EApp (EApp (EApp (EMethodRef "fold") (EMethodRef "add")) (ETuple (EVar "IdMap.empty") (EListLit))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "ogOpen"))) (EVar "component"))))))))
(DTypeSig false "componentKey" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "IndexBound"))) (TyFun (TyApp (TyCon "List") (TyCon "OpenGoal")) (TyFun (TyApp (TyCon "List") (TyCon "OpenVar")) (TyCon "String")))))
(DFunDef false "componentKey" ((PVar "bounds") (PVar "component") (PVar "cells")) (EBlock (DoLet false false (PVar "places") (EApp (EVar "IdMap.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "i") (PVar "c"))) (ETuple (EApp (EVar "openVarKey") (EVar "c")) (EVar "i")))) (EApp (EVar "indexed") (EVar "cells"))))) (DoLet false true (PVar "nameAt") (ELam ((PVar "keyOf")) (ELam ((PVar "id")) (EMatch (EApp (EApp (EVar "IdMap.get") (EApp (EVar "keyOf") (EVar "id"))) (EVar "places")) (arm (PCon "Some" (PVar "i")) () (EBinOp "++" (EBinOp "++" (ELit (LString "o")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "")))) (arm (PCon "None") () (EApp (EVar "intToString") (EVar "id"))))))) (DoLet false false (PVar "argKey") (EApp (EApp (EVar "oblArgKeyNaming") (EApp (EVar "nameAt") (ELam ((PVar "$sec$s")) (EBinOp "*" (ELit (LInt 2)) (EVar "$sec$s"))))) (EApp (EVar "nameAt") (EVar "indexVarKey")))) (DoLet false true (PVar "boundKey") (ELam ((PVar "b")) (EMatch (EVar "b") (arm (PCon "RowBound" (PVar "row")) () (EApp (EVar "argKey") (EApp (EVar "TEff") (EVar "row")))) (arm (PCon "AuthBound" (PVar "q")) () (EApp (EVar "argKey") (EApp (EVar "TAuth") (EVar "q"))))))) (DoLet false true (PVar "boundsOf") (ELam ((PVar "cell")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "openIndexId") (EVar "cell")) (EApp (EDictApp "flatMap") (ELam ((PVar "id")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "bounds")))))) (EApp (EMethodRef "map") (EVar "boundKey"))) (EVar "sort")) (EVar "unique")) (EApp (EVar "joinWith") (ELit (LString ",")))))) (DoLet false false (PVar "goals") (EApp (EApp (EVar "joinWith") (ELit (LString ";"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "g")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EApp (EApp (EVar "ifaceWordOf") (EFieldAccess (EFieldAccess (EVar "g") "ogIface") "irOrigin")) (EFieldAccess (EFieldAccess (EVar "g") "ogIface") "irName"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EApp (EMethodRef "map") (EVar "argKey")) (EFieldAccess (EVar "g") "ogArgs"))))) (ELit (LString ""))))) (EVar "component")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "goals"))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ";"))) (EApp (EApp (EMethodRef "map") (EVar "boundsOf")) (EVar "cells"))))) (ELit (LString ""))))))
