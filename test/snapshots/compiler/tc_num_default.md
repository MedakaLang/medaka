# META
source_lines=659
stages=DESUGAR,MARK
# SOURCE
-- tc_num_default: numeric defaulting at a boundary: which variables of a `Num` goal no use can
-- still choose, which are handed to the enclosing boundary, and the grounding of the rest to
-- `Int` where the goals that mention them stay satisfiable; with the settle sequence of a local
-- boundary, which defaulting ends.
--
-- Spec: DICT section 6.3 (defaulting), section 6.2 (scheduling).
--
-- Closure rule: this module may not import `tc_solve_check` or a module above it.

import types.tc_solve.{
  givenReachable, enclosingVarIds, goalsOnVar, goalWindowOf, outerRigidIds,
  posedByLocalUses, settleLocalGoals, uOblArgs
}
import types.tc_unify.{unifyIn}
import types.tc_goals.{OblProjection(..), UObligation(..)}
import types.tc_types.{DynCtx, dynFor, GraphCtx, ModuleCtx}
import types.tc_ambiguity.{
  registerAmbiguousConstraintsOwnedBy, oblDispatchMonos
}
import types.tc_solve_entail.{goalCandidates, goalRows, goalVectorClosed}
import types.tc_boundary_goals.{
  NumBoundaryDisposition(..), ArmedGuard(..), NumGuard(..), NumBoundary(..)
}
import types.tc_state.{dynAtIfSome, isDeeperThanOwner, wLive, wRest}
import types.tc_mono.{
  cohApply, containsI, dedupI, groupArgUnboundIds, monoArgUnboundIds,
  monoArrowUnboundIds, monoUnboundIds, monoVarCells, tconBuiltin, tyvarId,
  idSetInsertAll
}
import types.tc_vars.{lowerOwnedRoot, monoUnboundVarLevels}
import frontend.ast.{Loc(..)}
import types.repr.{Tyvar(..), Mono(..), normalize}
import map.{Map}
import support.ordmap.{omEmpty, omFromNames, omHasKey, OrdMap}
import support.util.{
  allList, anyList, filterList, isEmptyL, isNonEmptyL, listLen
}
import list.{indexed, reverse}
import map as IdMap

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
  defaultAtBoundary dyn guard boundary
  registerAmbiguousConstraintsOwnedBy
    dyn.dcModule
    (boundaryOwner boundary.nbDisposition)
    boundary.nbGuard.ngOuterBelow
    boundary.nbAmbiguityObls
    boundary.nbMembers
  !guard.agWithheld

-- The level whose variables the boundary owns.
boundaryOwner : NumBoundaryDisposition -> Int
boundaryOwner (NumBoundaryOwnedMember owner) = owner
boundaryOwner (NumBoundaryOwnedGroup owner) = owner
boundaryOwner (NumBoundaryOwnedScc owner) = owner
boundaryOwner (NumBoundaryOwnedMethodBody owner) = owner

-- Defaults the numeric variables the boundary settles, and hands the enclosing one those
-- it does not keep.
defaultAtBoundary : DynCtx -> ArmedGuard -> NumBoundary -> Unit
defaultAtBoundary dyn guard boundary =
  let mctx = dyn.dcModule
  let members = boundary.nbMembers
  let goals = boundary.nbGuard.ngGoals
  let kept = boundary.nbSurvivingIds
  let obls = boundary.nbDefaultObls
  match boundary.nbDisposition
    NumBoundaryOwnedMember owner => match members
      [member] =>
        defaultAmbiguousNumWith
          dyn
          (Some owner)
          guard
          (numGoalsByVar obls)
          (unprotectedNumCandidates kept obls)
          member
        handOffNumVars mctx owner (monoUnboundIds member) goals
      _ => panic "NumBoundaryOwnedMember must carry exactly one member"
    NumBoundaryOwnedGroup owner =>
      handOffNumVars mctx owner (flatMap monoArrowUnboundIds members) goals
      handOffPartialVars mctx owner members goals
    NumBoundaryOwnedScc _ =>
      defaultGroupNumWith dyn None guard kept obls members
      defaultEachMemberWith dyn None guard kept obls members
    NumBoundaryOwnedMethodBody owner => match members
      [_] => defaultBodyLocalNumWith dyn (Some owner) guard kept obls
      _ => panic "NumBoundaryOwnedMethodBody must carry exactly one member"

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
        idSetInsertAll
          (flatMap (j => optionOr [] (IdMap.get j holders)) ids)
          IdMap.empty
      let carried =
        not (anyList (g => g.pjUntyped) found)
          && (anyList (g => g.pjShared) found || IdMap.size reached == size)
      (
        idSetInsertAll ids seen,
        if carried then handed else idSetInsertAll ids handed,
      )
  snd (fold step (IdMap.empty, IdMap.empty) (IdMap.keys joins))

-- [queue] and the variables [joinedTo] leads to from it, beside those of [seen].
export
joinedVars : (Int -> List Int) -> Map Int Unit -> List Int -> List Int
joinedVars _ _ [] = []
joinedVars joinedTo seen (i :: rest) =
  let next = filterList (j => not (IdMap.has j seen)) (dedupI (joinedTo i))
  i :: joinedVars joinedTo (idSetInsertAll next seen) (next ++ rest)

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
-- enclosing binder held rigid.
export
settleLocalBoundary : DynCtx ->
  (Int -> NumBoundaryDisposition) ->
  List Mono ->
  Int ->
  Int ->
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
    filterList (o => not (goalVectorClosed (uOblArgs mctx.mcGraph o))) goals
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

-- The variables a goal rests on once no local boundary has anything left to do with it
-- (`wRest`): none for one that is closed, its rows and authorities too, since an instance
-- can still give those a term (`equateGoalIndices`), and its one variable where a closed
-- local quantifies that.  A boundary acts on a goal for a variable of its own or of an
-- enclosing binder, which this one is not while it is free and deeper than the boundary,
-- and a goal joins two such variables only if it mentions both.  So a goal over two
-- variables stays, and so does one whose occurrence lacks the shape its method declares,
-- which has no arguments yet.
goalRestsOn : ModuleCtx -> UObligation -> Option (List (Ref Tyvar))
goalRestsOn mctx o =
  let args = uOblArgs mctx.mcGraph o
  let read = numObligIds o ++ flatMap monoUnboundIds (oblDispatchMonos o)
  match flatMap monoVarCells args
    [] if isNonEmptyL args && goalVectorClosed args && isEmptyL read => Some []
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
      let seeds = idSetInsertAll seedList Map.empty
      let reached = connectedIds gctx seeds obls
      filterList
        (id => IdMap.has id reached && not (IdMap.has id seeds))
        (dedupI (flatMap monoUnboundIds members))

-- [seeds] grown by the variables of every goal of [obls] that meets them.
export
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
    absorbMeeting (idSetInsertAll v reached) vs rest True
  else
    absorbMeeting reached vs (v :: rest) grew

-- Defaults the numeric variables of a body that nothing outside it can determine: those
-- absent from [protectedIds], the variables the boundary says something else still fixes.
--
-- It is not the rule of a let-group, which protects only the variables of a member's
-- argument types (`monoArgUnboundIds`).  A variable in a method's result is chosen by the
-- caller, through a dictionary: with `lift : Num b => a -> Box b`, `q : Box Float` and
-- `q = lift 3` fix `b` as `Float`, and defaulting it to `Int` in the body would
-- contradict them.  The variable to default is the one of `s [1, 2]` in
-- `t _ = s [1, 2]` where `t : Option2 Int -> Int`: it is consumed in the body and appears
-- nowhere in its type.
--
-- An impl method protects the variables of its instance head and of its declared
-- dictionaries.  A default body protects every variable of the method's declared type.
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

-- Each variable of the numeric occurrences of [obls], with the span of the first goal
-- that has it.  Grounding one variable leaves the entry of every other as it was; its
-- own no longer names a free variable.
export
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

-- Quiescence defaulting (DICT-SEMANTICS §6.3 D1, §6.2 T4): each of [roots], the
-- variables with a `Num` goal that the module's closed groups left open, defaults to
-- `Int` unless D3 clause 3 withholds it.  [goals] are the module's goals on them.
export
defaultLiveNumRoots : ModuleCtx -> List Mono -> List UObligation -> Unit
defaultLiveNumRoots mctx roots goals =
  if isNonEmptyL roots then
    let guard = armNumGuard mctx.mcGraph NumGuard {
      ngGoals = goals,
      ngRigidIds = omEmpty,
      ngOuterBelow = None,
    }
    let byVar = numGoalsByVar goals
    each
      (m => match normalize m
        TVar cell =>
          let id = tyvarId cell
          let loc = andThen (IdMap.get id byVar) snd
          groundOrWithhold (dynAtIfSome loc (dynFor mctx)) guard id m
        _ => ())
      roots

hasVectorArgs : GraphCtx -> UObligation -> Bool
hasVectorArgs gctx o = listLen (uOblArgs gctx o) >= 2
# DESUGAR
(DUse false (UseGroup ("types" "tc_solve") ((mem "givenReachable" false) (mem "enclosingVarIds" false) (mem "goalsOnVar" false) (mem "goalWindowOf" false) (mem "outerRigidIds" false) (mem "posedByLocalUses" false) (mem "settleLocalGoals" false) (mem "uOblArgs" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "unifyIn" false))))
(DUse false (UseGroup ("types" "tc_goals") ((mem "OblProjection" true) (mem "UObligation" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DynCtx" false) (mem "dynFor" false) (mem "GraphCtx" false) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_ambiguity") ((mem "registerAmbiguousConstraintsOwnedBy" false) (mem "oblDispatchMonos" false))))
(DUse false (UseGroup ("types" "tc_solve_entail") ((mem "goalCandidates" false) (mem "goalRows" false) (mem "goalVectorClosed" false))))
(DUse false (UseGroup ("types" "tc_boundary_goals") ((mem "NumBoundaryDisposition" true) (mem "ArmedGuard" true) (mem "NumGuard" true) (mem "NumBoundary" true))))
(DUse false (UseGroup ("types" "tc_state") ((mem "dynAtIfSome" false) (mem "isDeeperThanOwner" false) (mem "wLive" false) (mem "wRest" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "cohApply" false) (mem "containsI" false) (mem "dedupI" false) (mem "groupArgUnboundIds" false) (mem "monoArgUnboundIds" false) (mem "monoArrowUnboundIds" false) (mem "monoUnboundIds" false) (mem "monoVarCells" false) (mem "tconBuiltin" false) (mem "tyvarId" false) (mem "idSetInsertAll" false))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "lowerOwnedRoot" false) (mem "monoUnboundVarLevels" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("types" "repr") ((mem "Tyvar" true) (mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false))))
(DUse false (UseGroup ("list") ((mem "indexed" false) (mem "reverse" false))))
(DUse false (UseAlias ("map") "IdMap"))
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
(DFunDef false "finalizeNumBoundary" ((PVar "dyn") (PVar "boundary")) (EBlock (DoLet false false (PVar "guard") (EApp (EApp (EVar "armNumGuard") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EFieldAccess (EVar "boundary") "nbGuard"))) (DoExpr (EApp (EApp (EApp (EVar "defaultAtBoundary") (EVar "dyn")) (EVar "guard")) (EVar "boundary"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "registerAmbiguousConstraintsOwnedBy") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "boundaryOwner") (EFieldAccess (EVar "boundary") "nbDisposition"))) (EFieldAccess (EFieldAccess (EVar "boundary") "nbGuard") "ngOuterBelow")) (EFieldAccess (EVar "boundary") "nbAmbiguityObls")) (EFieldAccess (EVar "boundary") "nbMembers"))) (DoExpr (EUnOp "!" (EFieldAccess (EVar "guard") "agWithheld")))))
(DTypeSig false "boundaryOwner" (TyFun (TyCon "NumBoundaryDisposition") (TyCon "Int")))
(DFunDef false "boundaryOwner" ((PCon "NumBoundaryOwnedMember" (PVar "owner"))) (EVar "owner"))
(DFunDef false "boundaryOwner" ((PCon "NumBoundaryOwnedGroup" (PVar "owner"))) (EVar "owner"))
(DFunDef false "boundaryOwner" ((PCon "NumBoundaryOwnedScc" (PVar "owner"))) (EVar "owner"))
(DFunDef false "boundaryOwner" ((PCon "NumBoundaryOwnedMethodBody" (PVar "owner"))) (EVar "owner"))
(DTypeSig false "defaultAtBoundary" (TyFun (TyCon "DynCtx") (TyFun (TyCon "ArmedGuard") (TyFun (TyCon "NumBoundary") (TyCon "Unit")))))
(DFunDef false "defaultAtBoundary" ((PVar "dyn") (PVar "guard") (PVar "boundary")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "dyn") "dcModule")) (DoLet false false (PVar "members") (EFieldAccess (EVar "boundary") "nbMembers")) (DoLet false false (PVar "goals") (EFieldAccess (EFieldAccess (EVar "boundary") "nbGuard") "ngGoals")) (DoLet false false (PVar "kept") (EFieldAccess (EVar "boundary") "nbSurvivingIds")) (DoLet false false (PVar "obls") (EFieldAccess (EVar "boundary") "nbDefaultObls")) (DoExpr (EMatch (EFieldAccess (EVar "boundary") "nbDisposition") (arm (PCon "NumBoundaryOwnedMember" (PVar "owner")) () (EMatch (EVar "members") (arm (PList (PVar "member")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "defaultAmbiguousNumWith") (EVar "dyn")) (EApp (EVar "Some") (EVar "owner"))) (EVar "guard")) (EApp (EVar "numGoalsByVar") (EVar "obls"))) (EApp (EApp (EVar "unprotectedNumCandidates") (EVar "kept")) (EVar "obls"))) (EVar "member"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "handOffNumVars") (EVar "mctx")) (EVar "owner")) (EApp (EVar "monoUnboundIds") (EVar "member"))) (EVar "goals"))))) (arm PWild () (EApp (EVar "panic") (ELit (LString "NumBoundaryOwnedMember must carry exactly one member")))))) (arm (PCon "NumBoundaryOwnedGroup" (PVar "owner")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "handOffNumVars") (EVar "mctx")) (EVar "owner")) (EApp (EApp (EVar "flatMap") (EVar "monoArrowUnboundIds")) (EVar "members"))) (EVar "goals"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "handOffPartialVars") (EVar "mctx")) (EVar "owner")) (EVar "members")) (EVar "goals"))))) (arm (PCon "NumBoundaryOwnedScc" PWild) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "defaultGroupNumWith") (EVar "dyn")) (EVar "None")) (EVar "guard")) (EVar "kept")) (EVar "obls")) (EVar "members"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "defaultEachMemberWith") (EVar "dyn")) (EVar "None")) (EVar "guard")) (EVar "kept")) (EVar "obls")) (EVar "members"))))) (arm (PCon "NumBoundaryOwnedMethodBody" (PVar "owner")) () (EMatch (EVar "members") (arm (PList PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "defaultBodyLocalNumWith") (EVar "dyn")) (EApp (EVar "Some") (EVar "owner"))) (EVar "guard")) (EVar "kept")) (EVar "obls"))) (arm PWild () (EApp (EVar "panic") (ELit (LString "NumBoundaryOwnedMethodBody must carry exactly one member"))))))))))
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
(DFunDef false "handedOffVars" ((PVar "holders") (PVar "size") (PVar "joins")) (EBlock (DoLet false true (PVar "step") (ELam ((PTuple (PVar "seen") (PVar "handed"))) (ELam ((PVar "i")) (EIf (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "seen")) (ETuple (EVar "seen") (EVar "handed")) (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EApp (EVar "joinedVars") (ELam ((PVar "j")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "pjIds"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "j")) (EVar "joins")))))) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "i")) (ELit LUnit)) (EVar "IdMap.empty"))) (EListLit (EVar "i")))) (DoLet false false (PVar "found") (EApp (EApp (EVar "flatMap") (ELam ((PVar "j")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "j")) (EVar "joins"))))) (EVar "ids"))) (DoLet false false (PVar "reached") (EApp (EApp (EVar "idSetInsertAll") (EApp (EApp (EVar "flatMap") (ELam ((PVar "j")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "j")) (EVar "holders"))))) (EVar "ids"))) (EVar "IdMap.empty"))) (DoLet false false (PVar "carried") (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "pjUntyped"))) (EVar "found"))) (EBinOp "||" (EApp (EApp (EVar "anyList") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "pjShared"))) (EVar "found")) (EBinOp "==" (EApp (EVar "IdMap.size") (EVar "reached")) (EVar "size"))))) (DoExpr (ETuple (EApp (EApp (EVar "idSetInsertAll") (EVar "ids")) (EVar "seen")) (EIf (EVar "carried") (EVar "handed") (EApp (EApp (EVar "idSetInsertAll") (EVar "ids")) (EVar "handed")))))))))) (DoExpr (EApp (EVar "snd") (EApp (EApp (EApp (EVar "fold") (EVar "step")) (ETuple (EVar "IdMap.empty") (EVar "IdMap.empty"))) (EApp (EVar "IdMap.keys") (EVar "joins")))))))
(DTypeSig true "joinedVars" (TyFun (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "joinedVars" (PWild PWild (PList)) (EListLit))
(DFunDef false "joinedVars" ((PVar "joinedTo") (PVar "seen") (PCons (PVar "i") (PVar "rest"))) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "filterList") (ELam ((PVar "j")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "j")) (EVar "seen"))))) (EApp (EVar "dedupI") (EApp (EVar "joinedTo") (EVar "i"))))) (DoExpr (EBinOp "::" (EVar "i") (EApp (EApp (EApp (EVar "joinedVars") (EVar "joinedTo")) (EApp (EApp (EVar "idSetInsertAll") (EVar "next")) (EVar "seen"))) (EBinOp "++" (EVar "next") (EVar "rest")))))))
(DTypeSig false "defaultAmbiguousNumWith" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "ArmedGuard") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Mono") (TyCon "Unit"))))))))
(DFunDef false "defaultAmbiguousNumWith" ((PVar "dyn") (PVar "ownerPolicy") (PVar "guard") (PVar "goals") (PVar "candidates") (PVar "t")) (EBlock (DoLet false false (PVar "inT") (EApp (EVar "monoUnboundIds") (EVar "t"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "inT")) (EBlock (DoLet false false (PVar "argIds") (EApp (EVar "monoArgUnboundIds") (EVar "t"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "groundNumVarsWith") (EVar "dyn")) (EVar "ownerPolicy")) (EVar "guard")) (EVar "goals")) (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EBinOp "&&" (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "inT")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "argIds")))))) (EVar "candidates"))))) (ELit LUnit)))))
(DTypeSig false "defaultGroupNumWith" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "ArmedGuard") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))))))
(DFunDef false "defaultGroupNumWith" ((PVar "dyn") (PVar "ownerPolicy") (PVar "guard") (PVar "protectedIds") (PVar "obls") (PVar "monos")) (EBlock (DoLet false false (PVar "argIds") (EApp (EVar "groupArgUnboundIds") (EVar "monos"))) (DoLet false false (PVar "candidates") (EApp (EApp (EVar "unprotectedNumCandidates") (EVar "protectedIds")) (EVar "obls"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "groundNumVarsWith") (EVar "dyn")) (EVar "ownerPolicy")) (EVar "guard")) (EApp (EVar "numGoalsByVar") (EVar "obls"))) (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "argIds"))))) (EVar "candidates"))))))
(DTypeSig false "unprotectedNumCandidates" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "unprotectedNumCandidates" ((PVar "protectedIds") (PVar "obls")) (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "id"))) (EVar "protectedIds"))))) (EApp (EVar "dedupI") (EApp (EVar "numConstrainedIds") (EVar "obls")))))
(DTypeSig true "tiedSurvivors" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "NumGuard") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "tiedSurvivors" ((PVar "gctx") (PVar "members") (PVar "guard") (PVar "base")) (EBlock (DoLet false false (PVar "enclosing") (EApp (EApp (EVar "enclosingVarIds") (EFieldAccess (EVar "guard") "ngOuterBelow")) (EApp (EApp (EVar "flatMap") (EApp (EVar "uOblArgs") (EVar "gctx"))) (EFieldAccess (EVar "guard") "ngGoals")))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "intToString")) (EApp (EApp (EApp (EApp (EVar "connectedTiedIds") (EVar "gctx")) (EVar "enclosing")) (EVar "members")) (EFieldAccess (EVar "guard") "ngGoals")))) (EVar "base")))))
(DTypeSig true "settleLocalBoundary" (TyFun (TyCon "DynCtx") (TyFun (TyFun (TyCon "Int") (TyCon "NumBoundaryDisposition")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))))
(DFunDef false "settleLocalBoundary" ((PVar "dyn") (PVar "disposition") (PVar "members") (PVar "oblN0") (PVar "callN0")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "dyn") "dcModule")) (DoLet false false (PVar "owner") (EBinOp "+" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "wRest") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "oblN0")) (EApp (EVar "goalRestsOn") (EVar "mctx")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "wRest") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EVar "callN0")) (EApp (EVar "goalRestsOn") (EVar "mctx")))) (DoLet false false (PVar "addedObls") (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "oblN0"))) (DoLet false false (PVar "goals") (EBinOp "++" (EVar "addedObls") (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EVar "callN0")))) (DoLet false false (PVar "guard") (ERecordCreate "NumGuard" ((fa "ngGoals" (EVar "goals")) (fa "ngRigidIds" (EVar "omEmpty")) (fa "ngOuterBelow" (EApp (EVar "Some") (EVar "owner")))))) (DoLet false false (PVar "open") (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EApp (EVar "not") (EApp (EVar "goalVectorClosed") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))))) (EVar "goals"))) (DoLet false true (PVar "settle") (ELam (PWild) (EApp (EApp (EApp (EVar "settleLocalGoals") (EVar "dyn")) (EApp (EApp (EApp (EApp (EApp (EVar "chosenByLocalUses") (EVar "mctx")) (EApp (EVar "disposition") (EVar "owner"))) (EVar "members")) (EVar "guard")) (EVar "addedObls"))) (EVar "open")))) (DoExpr (EApp (EVar "settle") (ELit LUnit))) (DoLet false false PWild (EApp (EApp (EVar "finalizeNumBoundary") (EVar "dyn")) (ERecordCreate "NumBoundary" ((fa "nbDisposition" (EApp (EVar "disposition") (EVar "owner"))) (fa "nbMembers" (EVar "members")) (fa "nbSurvivingIds" (EApp (EApp (EApp (EApp (EVar "tiedSurvivors") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "members")) (EVar "guard")) (EVar "omEmpty"))) (fa "nbDefaultObls" (EVar "addedObls")) (fa "nbAmbiguityObls" (EVar "addedObls")) (fa "nbGuard" (EVar "guard")))))) (DoExpr (EApp (EVar "settle") (ELit LUnit)))))
(DTypeSig false "goalRestsOn" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "UObligation") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Tyvar")))))))
(DFunDef false "goalRestsOn" ((PVar "mctx") (PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))) (DoLet false false (PVar "read") (EBinOp "++" (EApp (EVar "numObligIds") (EVar "o")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EApp (EVar "oblDispatchMonos") (EVar "o"))))) (DoExpr (EMatch (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args")) (arm (PList) ((GBool (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "args")) (EApp (EVar "goalVectorClosed") (EVar "args"))) (EApp (EVar "isEmptyL") (EVar "read"))))) (EApp (EVar "Some") (EListLit))) (arm (PCons (PVar "cell") (PVar "more")) () (EBlock (DoLet false false (PVar "id") (EApp (EVar "tyvarId") (EVar "cell"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "allList") (ELam ((PVar "c")) (EBinOp "==" (EApp (EVar "tyvarId") (EVar "c")) (EVar "id")))) (EVar "more")) (EApp (EApp (EVar "allList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "id")))) (EVar "read"))) (EApp (EApp (EVar "isDeeperThanOwner") (EVar "mctx")) (EVar "cell"))) (EApp (EApp (EVar "posedByLocalUses") (EFieldAccess (EVar "mctx") "mcGraph")) (EListLit (EVar "id")))) (EApp (EVar "Some") (EListLit (EVar "cell"))) (EVar "None"))))) (arm PWild () (EVar "None"))))))
(DTypeSig false "chosenByLocalUses" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "NumBoundaryDisposition") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "NumGuard") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))))
(DFunDef false "chosenByLocalUses" ((PVar "mctx") (PVar "disposition") (PVar "members") (PVar "guard") (PVar "obls")) (EBlock (DoLet false false (PVar "typed") (EApp (EVar "dedupI") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "members")))) (DoLet false false (PVar "defaulted") (EMatch (EVar "disposition") (arm (PCon "NumBoundaryOwnedMember" PWild) ((GBool (EApp (EVar "isNonEmptyL") (EVar "typed")))) (EBlock (DoLet false false (PVar "argIds") (EApp (EVar "groupArgUnboundIds") (EVar "members"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "argIds"))))) (EApp (EApp (EVar "unprotectedNumCandidates") (EApp (EApp (EApp (EApp (EVar "tiedSurvivors") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "members")) (EVar "guard")) (EVar "omEmpty"))) (EVar "obls")))))) (arm PWild () (EListLit)))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "intToString")) (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "defaulted"))))) (EVar "typed")))) (EVar "omEmpty")))))
(DTypeSig false "connectedTiedIds" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "connectedTiedIds" ((PVar "gctx") (PVar "enclosing") (PVar "members") (PVar "obls")) (EMatch (EBinOp "++" (EVar "enclosing") (EApp (EVar "groupArgUnboundIds") (EVar "members"))) (arm (PList) () (EListLit)) (arm (PVar "seedList") () (EBlock (DoLet false false (PVar "seeds") (EApp (EApp (EVar "idSetInsertAll") (EVar "seedList")) (EVar "Map.empty"))) (DoLet false false (PVar "reached") (EApp (EApp (EApp (EVar "connectedIds") (EVar "gctx")) (EVar "seeds")) (EVar "obls"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EBinOp "&&" (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "reached")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "seeds")))))) (EApp (EVar "dedupI") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "members")))))))))
(DTypeSig true "connectedIds" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))
(DFunDef false "connectedIds" ((PVar "gctx") (PVar "seeds") (PVar "obls")) (EApp (EApp (EVar "connectClosure") (EVar "seeds")) (EApp (EApp (EVar "filterList") (ELam ((PVar "ids")) (EBinOp ">" (EApp (EVar "listLen") (EVar "ids")) (ELit (LInt 1))))) (EApp (EApp (EVar "map") (ELam ((PVar "o")) (EApp (EVar "dedupI") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o")))))) (EVar "obls")))))
(DTypeSig false "connectClosure" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "connectClosure" ((PVar "reached") (PVar "vectors")) (EMatch (EApp (EApp (EApp (EApp (EVar "absorbMeeting") (EVar "reached")) (EVar "vectors")) (EListLit)) (EVar "False")) (arm (PTuple (PVar "grown") (PVar "rest") (PCon "True")) () (EApp (EApp (EVar "connectClosure") (EVar "grown")) (EVar "rest"))) (arm (PTuple (PVar "grown") PWild (PCon "False")) () (EVar "grown"))))
(DTypeSig false "absorbMeeting" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Bool") (TyTuple (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "Bool")))))))
(DFunDef false "absorbMeeting" ((PVar "reached") (PList) (PVar "rest") (PVar "grew")) (ETuple (EVar "reached") (EVar "rest") (EVar "grew")))
(DFunDef false "absorbMeeting" ((PVar "reached") (PCons (PVar "v") (PVar "vs")) (PVar "rest") (PVar "grew")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "reached")))) (EVar "v")) (EApp (EApp (EApp (EApp (EVar "absorbMeeting") (EApp (EApp (EVar "idSetInsertAll") (EVar "v")) (EVar "reached"))) (EVar "vs")) (EVar "rest")) (EVar "True")) (EApp (EApp (EApp (EApp (EVar "absorbMeeting") (EVar "reached")) (EVar "vs")) (EBinOp "::" (EVar "v") (EVar "rest"))) (EVar "grew"))))
(DTypeSig false "defaultBodyLocalNumWith" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "ArmedGuard") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))))
(DFunDef false "defaultBodyLocalNumWith" ((PVar "dyn") (PVar "ownerPolicy") (PVar "guard") (PVar "protectedIds") (PVar "obls")) (EBlock (DoLet false false (PVar "candidates") (EApp (EApp (EVar "unprotectedNumCandidates") (EVar "protectedIds")) (EVar "obls"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "groundNumVarsWith") (EVar "dyn")) (EVar "ownerPolicy")) (EVar "guard")) (EApp (EVar "numGoalsByVar") (EVar "obls"))) (EVar "candidates")))))
(DTypeSig false "defaultEachMemberWith" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "ArmedGuard") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))))))
(DFunDef false "defaultEachMemberWith" ((PVar "dyn") (PVar "ownerPolicy") (PVar "guard") (PVar "protectedIds") (PVar "obls") (PVar "members")) (EBlock (DoLet false false (PVar "candidates") (EApp (EApp (EVar "unprotectedNumCandidates") (EVar "protectedIds")) (EVar "obls"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "candidates")) (EBlock (DoLet false false (PVar "goals") (EApp (EVar "numGoalsByVar") (EVar "obls"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EApp (EApp (EApp (EVar "defaultAmbiguousNumWith") (EVar "dyn")) (EVar "ownerPolicy")) (EVar "guard")) (EVar "goals")) (EVar "candidates"))) (EVar "members")))) (ELit LUnit)))))
(DTypeSig false "numDefaultOwnerAllows" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "numDefaultOwnerAllows" ((PCon "None") PWild) (EVar "True"))
(DFunDef false "numDefaultOwnerAllows" ((PCon "Some" (PVar "level")) (PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TVar" (PVar "r")) () (EMatch (EFieldAccess (EVar "r") "value") (arm (PCon "Unbound" PWild (PVar "owner")) () (EBinOp "==" (EVar "owner") (EVar "level"))) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "groundNumVarsWith" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "ArmedGuard") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "groundNumVarsWith" ((PVar "dyn") (PVar "ownerPolicy") (PVar "guard") (PVar "goals") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "id") (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "id"))) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph") "graphRun") "localAbs") "lasQuantified") "value")) (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PCons (PVar "id") (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "goals")) (arm (PCon "Some" (PTuple (PVar "m") (PVar "loc"))) () (EIf (EBinOp "&&" (EApp (EApp (EVar "isUnboundVar") (EVar "id")) (EVar "m")) (EApp (EApp (EVar "numDefaultOwnerAllows") (EVar "ownerPolicy")) (EVar "m"))) (EApp (EApp (EApp (EApp (EVar "groundOrWithhold") (EApp (EApp (EVar "dynAtIfSome") (EVar "loc")) (EVar "dyn"))) (EVar "guard")) (EVar "id")) (EVar "m")) (ELit LUnit))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "groundOrWithhold" (TyFun (TyCon "DynCtx") (TyFun (TyCon "ArmedGuard") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "groundOrWithhold" ((PVar "dyn") (PVar "guard") (PVar "id") (PVar "m")) (EIf (EApp (EApp (EApp (EVar "defaultKeepsGoalsSatisfiable") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "guard")) (EVar "id")) (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "m")) (EApp (EVar "tconBuiltin") (ELit (LString "Int")))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "guard") "agWithheld")) (EBinOp "::" (EVar "m") (EUnOp "!" (EFieldAccess (EVar "guard") "agWithheld"))))))
(DTypeSig true "numGoalsByVar" (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "numGoalsByVar" ((PVar "obls")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "o")) (EMatch (EApp (EVar "numOccurrence") (EVar "o")) (arm (PCon "None") () (EVar "acc")) (arm (PCon "Some" (PVar "occ")) () (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "cell")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "tyvarId") (EVar "cell"))) (ETuple (EApp (EVar "TVar") (EVar "cell")) (EFieldAccess (EVar "o") "loc"))) (EVar "m")))) (EVar "acc")) (EApp (EVar "monoVarCells") (EVar "occ"))))))) (EVar "Map.empty")) (EApp (EVar "reverse") (EVar "obls"))))
(DTypeSig false "isUnboundVar" (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "isUnboundVar" ((PVar "id") (PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TVar" (PVar "cell")) () (EBinOp "==" (EApp (EVar "tyvarId") (EVar "cell")) (EVar "id"))) (arm PWild () (EVar "False"))))
(DTypeSig false "numOccurrence" (TyFun (TyCon "UObligation") (TyApp (TyCon "Option") (TyCon "Mono"))))
(DFunDef false "numOccurrence" ((PVar "o")) (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpMethodOcc" PWild PWild (PVar "occ") PWild) ((GBool (EBinOp "==" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName") (ELit (LString "Num"))))) (EApp (EVar "Some") (EVar "occ"))) (arm (PCon "OpExactReturn" (PVar "request")) ((GBool (EBinOp "==" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName") (ELit (LString "Num"))))) (EApp (EVar "Some") (EFieldAccess (EVar "request") "mrrOccurrence"))) (arm (POr (PCon "OpMethodOcc" PWild PWild PWild PWild) (PCon "OpExactReturn" PWild) (PCon "OpProjected")) () (EVar "None")) (arm (PCon "OpNumLit" (PVar "occ")) () (EApp (EVar "Some") (EVar "occ")))))
(DTypeSig true "defaultLiveNumRoots" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "defaultLiveNumRoots" ((PVar "mctx") (PVar "roots") (PVar "goals")) (EIf (EApp (EVar "isNonEmptyL") (EVar "roots")) (EBlock (DoLet false false (PVar "guard") (EApp (EApp (EVar "armNumGuard") (EFieldAccess (EVar "mctx") "mcGraph")) (ERecordCreate "NumGuard" ((fa "ngGoals" (EVar "goals")) (fa "ngRigidIds" (EVar "omEmpty")) (fa "ngOuterBelow" (EVar "None")))))) (DoLet false false (PVar "byVar") (EApp (EVar "numGoalsByVar") (EVar "goals"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TVar" (PVar "cell")) () (EBlock (DoLet false false (PVar "id") (EApp (EVar "tyvarId") (EVar "cell"))) (DoLet false false (PVar "loc") (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "byVar"))) (EVar "snd"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "groundOrWithhold") (EApp (EApp (EVar "dynAtIfSome") (EVar "loc")) (EApp (EVar "dynFor") (EVar "mctx")))) (EVar "guard")) (EVar "id")) (EVar "m"))))) (arm PWild () (ELit LUnit))))) (EVar "roots")))) (ELit LUnit)))
(DTypeSig false "hasVectorArgs" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyCon "Bool"))))
(DFunDef false "hasVectorArgs" ((PVar "gctx") (PVar "o")) (EBinOp ">=" (EApp (EVar "listLen") (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o"))) (ELit (LInt 2))))
# MARK
(DUse false (UseGroup ("types" "tc_solve") ((mem "givenReachable" false) (mem "enclosingVarIds" false) (mem "goalsOnVar" false) (mem "goalWindowOf" false) (mem "outerRigidIds" false) (mem "posedByLocalUses" false) (mem "settleLocalGoals" false) (mem "uOblArgs" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "unifyIn" false))))
(DUse false (UseGroup ("types" "tc_goals") ((mem "OblProjection" true) (mem "UObligation" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DynCtx" false) (mem "dynFor" false) (mem "GraphCtx" false) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_ambiguity") ((mem "registerAmbiguousConstraintsOwnedBy" false) (mem "oblDispatchMonos" false))))
(DUse false (UseGroup ("types" "tc_solve_entail") ((mem "goalCandidates" false) (mem "goalRows" false) (mem "goalVectorClosed" false))))
(DUse false (UseGroup ("types" "tc_boundary_goals") ((mem "NumBoundaryDisposition" true) (mem "ArmedGuard" true) (mem "NumGuard" true) (mem "NumBoundary" true))))
(DUse false (UseGroup ("types" "tc_state") ((mem "dynAtIfSome" false) (mem "isDeeperThanOwner" false) (mem "wLive" false) (mem "wRest" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "cohApply" false) (mem "containsI" false) (mem "dedupI" false) (mem "groupArgUnboundIds" false) (mem "monoArgUnboundIds" false) (mem "monoArrowUnboundIds" false) (mem "monoUnboundIds" false) (mem "monoVarCells" false) (mem "tconBuiltin" false) (mem "tyvarId" false) (mem "idSetInsertAll" false))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "lowerOwnedRoot" false) (mem "monoUnboundVarLevels" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("types" "repr") ((mem "Tyvar" true) (mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false))))
(DUse false (UseGroup ("list") ((mem "indexed" false) (mem "reverse" false))))
(DUse false (UseAlias ("map") "IdMap"))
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
(DFunDef false "finalizeNumBoundary" ((PVar "dyn") (PVar "boundary")) (EBlock (DoLet false false (PVar "guard") (EApp (EApp (EVar "armNumGuard") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EFieldAccess (EVar "boundary") "nbGuard"))) (DoExpr (EApp (EApp (EApp (EVar "defaultAtBoundary") (EVar "dyn")) (EDictApp "guard")) (EVar "boundary"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "registerAmbiguousConstraintsOwnedBy") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "boundaryOwner") (EFieldAccess (EVar "boundary") "nbDisposition"))) (EFieldAccess (EFieldAccess (EVar "boundary") "nbGuard") "ngOuterBelow")) (EFieldAccess (EVar "boundary") "nbAmbiguityObls")) (EFieldAccess (EVar "boundary") "nbMembers"))) (DoExpr (EUnOp "!" (EFieldAccess (EDictApp "guard") "agWithheld")))))
(DTypeSig false "boundaryOwner" (TyFun (TyCon "NumBoundaryDisposition") (TyCon "Int")))
(DFunDef false "boundaryOwner" ((PCon "NumBoundaryOwnedMember" (PVar "owner"))) (EVar "owner"))
(DFunDef false "boundaryOwner" ((PCon "NumBoundaryOwnedGroup" (PVar "owner"))) (EVar "owner"))
(DFunDef false "boundaryOwner" ((PCon "NumBoundaryOwnedScc" (PVar "owner"))) (EVar "owner"))
(DFunDef false "boundaryOwner" ((PCon "NumBoundaryOwnedMethodBody" (PVar "owner"))) (EVar "owner"))
(DTypeSig false "defaultAtBoundary" (TyFun (TyCon "DynCtx") (TyFun (TyCon "ArmedGuard") (TyFun (TyCon "NumBoundary") (TyCon "Unit")))))
(DFunDef false "defaultAtBoundary" ((PVar "dyn") (PVar "guard") (PVar "boundary")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "dyn") "dcModule")) (DoLet false false (PVar "members") (EFieldAccess (EVar "boundary") "nbMembers")) (DoLet false false (PVar "goals") (EFieldAccess (EFieldAccess (EVar "boundary") "nbGuard") "ngGoals")) (DoLet false false (PVar "kept") (EFieldAccess (EVar "boundary") "nbSurvivingIds")) (DoLet false false (PVar "obls") (EFieldAccess (EVar "boundary") "nbDefaultObls")) (DoExpr (EMatch (EFieldAccess (EVar "boundary") "nbDisposition") (arm (PCon "NumBoundaryOwnedMember" (PVar "owner")) () (EMatch (EVar "members") (arm (PList (PVar "member")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "defaultAmbiguousNumWith") (EVar "dyn")) (EApp (EVar "Some") (EVar "owner"))) (EDictApp "guard")) (EApp (EVar "numGoalsByVar") (EVar "obls"))) (EApp (EApp (EVar "unprotectedNumCandidates") (EVar "kept")) (EVar "obls"))) (EVar "member"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "handOffNumVars") (EVar "mctx")) (EVar "owner")) (EApp (EVar "monoUnboundIds") (EVar "member"))) (EVar "goals"))))) (arm PWild () (EApp (EVar "panic") (ELit (LString "NumBoundaryOwnedMember must carry exactly one member")))))) (arm (PCon "NumBoundaryOwnedGroup" (PVar "owner")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "handOffNumVars") (EVar "mctx")) (EVar "owner")) (EApp (EApp (EDictApp "flatMap") (EVar "monoArrowUnboundIds")) (EVar "members"))) (EVar "goals"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "handOffPartialVars") (EVar "mctx")) (EVar "owner")) (EVar "members")) (EVar "goals"))))) (arm (PCon "NumBoundaryOwnedScc" PWild) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "defaultGroupNumWith") (EVar "dyn")) (EVar "None")) (EDictApp "guard")) (EVar "kept")) (EVar "obls")) (EVar "members"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "defaultEachMemberWith") (EVar "dyn")) (EVar "None")) (EDictApp "guard")) (EVar "kept")) (EVar "obls")) (EVar "members"))))) (arm (PCon "NumBoundaryOwnedMethodBody" (PVar "owner")) () (EMatch (EVar "members") (arm (PList PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "defaultBodyLocalNumWith") (EVar "dyn")) (EApp (EVar "Some") (EVar "owner"))) (EDictApp "guard")) (EVar "kept")) (EVar "obls"))) (arm PWild () (EApp (EVar "panic") (ELit (LString "NumBoundaryOwnedMethodBody must carry exactly one member"))))))))))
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
(DFunDef false "handedOffVars" ((PVar "holders") (PVar "size") (PVar "joins")) (EBlock (DoLet false true (PVar "step") (ELam ((PTuple (PVar "seen") (PVar "handed"))) (ELam ((PVar "i")) (EIf (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "seen")) (ETuple (EVar "seen") (EVar "handed")) (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EApp (EVar "joinedVars") (ELam ((PVar "j")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "pjIds"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "j")) (EVar "joins")))))) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "i")) (ELit LUnit)) (EVar "IdMap.empty"))) (EListLit (EVar "i")))) (DoLet false false (PVar "found") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "j")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "j")) (EVar "joins"))))) (EVar "ids"))) (DoLet false false (PVar "reached") (EApp (EApp (EVar "idSetInsertAll") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "j")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "j")) (EVar "holders"))))) (EVar "ids"))) (EVar "IdMap.empty"))) (DoLet false false (PVar "carried") (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "pjUntyped"))) (EVar "found"))) (EBinOp "||" (EApp (EApp (EVar "anyList") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "pjShared"))) (EVar "found")) (EBinOp "==" (EApp (EVar "IdMap.size") (EVar "reached")) (EVar "size"))))) (DoExpr (ETuple (EApp (EApp (EVar "idSetInsertAll") (EVar "ids")) (EVar "seen")) (EIf (EVar "carried") (EVar "handed") (EApp (EApp (EVar "idSetInsertAll") (EVar "ids")) (EVar "handed")))))))))) (DoExpr (EApp (EVar "snd") (EApp (EApp (EApp (EMethodRef "fold") (EVar "step")) (ETuple (EVar "IdMap.empty") (EVar "IdMap.empty"))) (EApp (EVar "IdMap.keys") (EVar "joins")))))))
(DTypeSig true "joinedVars" (TyFun (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "joinedVars" (PWild PWild (PList)) (EListLit))
(DFunDef false "joinedVars" ((PVar "joinedTo") (PVar "seen") (PCons (PVar "i") (PVar "rest"))) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "filterList") (ELam ((PVar "j")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "j")) (EVar "seen"))))) (EApp (EVar "dedupI") (EApp (EVar "joinedTo") (EVar "i"))))) (DoExpr (EBinOp "::" (EVar "i") (EApp (EApp (EApp (EVar "joinedVars") (EVar "joinedTo")) (EApp (EApp (EVar "idSetInsertAll") (EVar "next")) (EVar "seen"))) (EBinOp "++" (EVar "next") (EVar "rest")))))))
(DTypeSig false "defaultAmbiguousNumWith" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "ArmedGuard") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Mono") (TyCon "Unit"))))))))
(DFunDef false "defaultAmbiguousNumWith" ((PVar "dyn") (PVar "ownerPolicy") (PVar "guard") (PVar "goals") (PVar "candidates") (PVar "t")) (EBlock (DoLet false false (PVar "inT") (EApp (EVar "monoUnboundIds") (EVar "t"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "inT")) (EBlock (DoLet false false (PVar "argIds") (EApp (EVar "monoArgUnboundIds") (EVar "t"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "groundNumVarsWith") (EVar "dyn")) (EVar "ownerPolicy")) (EDictApp "guard")) (EVar "goals")) (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EBinOp "&&" (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "inT")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "argIds")))))) (EVar "candidates"))))) (ELit LUnit)))))
(DTypeSig false "defaultGroupNumWith" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "ArmedGuard") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))))))
(DFunDef false "defaultGroupNumWith" ((PVar "dyn") (PVar "ownerPolicy") (PVar "guard") (PVar "protectedIds") (PVar "obls") (PVar "monos")) (EBlock (DoLet false false (PVar "argIds") (EApp (EVar "groupArgUnboundIds") (EVar "monos"))) (DoLet false false (PVar "candidates") (EApp (EApp (EVar "unprotectedNumCandidates") (EVar "protectedIds")) (EVar "obls"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "groundNumVarsWith") (EVar "dyn")) (EVar "ownerPolicy")) (EDictApp "guard")) (EApp (EVar "numGoalsByVar") (EVar "obls"))) (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "argIds"))))) (EVar "candidates"))))))
(DTypeSig false "unprotectedNumCandidates" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "unprotectedNumCandidates" ((PVar "protectedIds") (PVar "obls")) (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "id"))) (EVar "protectedIds"))))) (EApp (EVar "dedupI") (EApp (EVar "numConstrainedIds") (EVar "obls")))))
(DTypeSig true "tiedSurvivors" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "NumGuard") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "tiedSurvivors" ((PVar "gctx") (PVar "members") (PVar "guard") (PVar "base")) (EBlock (DoLet false false (PVar "enclosing") (EApp (EApp (EVar "enclosingVarIds") (EFieldAccess (EDictApp "guard") "ngOuterBelow")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "uOblArgs") (EVar "gctx"))) (EFieldAccess (EDictApp "guard") "ngGoals")))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EApp (EApp (EApp (EApp (EVar "connectedTiedIds") (EVar "gctx")) (EVar "enclosing")) (EVar "members")) (EFieldAccess (EDictApp "guard") "ngGoals")))) (EVar "base")))))
(DTypeSig true "settleLocalBoundary" (TyFun (TyCon "DynCtx") (TyFun (TyFun (TyCon "Int") (TyCon "NumBoundaryDisposition")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))))
(DFunDef false "settleLocalBoundary" ((PVar "dyn") (PVar "disposition") (PVar "members") (PVar "oblN0") (PVar "callN0")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "dyn") "dcModule")) (DoLet false false (PVar "owner") (EBinOp "+" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "wRest") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "oblN0")) (EApp (EVar "goalRestsOn") (EVar "mctx")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "wRest") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EVar "callN0")) (EApp (EVar "goalRestsOn") (EVar "mctx")))) (DoLet false false (PVar "addedObls") (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "oblN0"))) (DoLet false false (PVar "goals") (EBinOp "++" (EVar "addedObls") (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EVar "callN0")))) (DoLet false false (PVar "guard") (ERecordCreate "NumGuard" ((fa "ngGoals" (EVar "goals")) (fa "ngRigidIds" (EVar "omEmpty")) (fa "ngOuterBelow" (EApp (EVar "Some") (EVar "owner")))))) (DoLet false false (PVar "open") (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EApp (EVar "not") (EApp (EVar "goalVectorClosed") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))))) (EVar "goals"))) (DoLet false true (PVar "settle") (ELam (PWild) (EApp (EApp (EApp (EVar "settleLocalGoals") (EVar "dyn")) (EApp (EApp (EApp (EApp (EApp (EVar "chosenByLocalUses") (EVar "mctx")) (EApp (EVar "disposition") (EVar "owner"))) (EVar "members")) (EDictApp "guard")) (EVar "addedObls"))) (EVar "open")))) (DoExpr (EApp (EVar "settle") (ELit LUnit))) (DoLet false false PWild (EApp (EApp (EVar "finalizeNumBoundary") (EVar "dyn")) (ERecordCreate "NumBoundary" ((fa "nbDisposition" (EApp (EVar "disposition") (EVar "owner"))) (fa "nbMembers" (EVar "members")) (fa "nbSurvivingIds" (EApp (EApp (EApp (EApp (EVar "tiedSurvivors") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "members")) (EDictApp "guard")) (EVar "omEmpty"))) (fa "nbDefaultObls" (EVar "addedObls")) (fa "nbAmbiguityObls" (EVar "addedObls")) (fa "nbGuard" (EDictApp "guard")))))) (DoExpr (EApp (EVar "settle") (ELit LUnit)))))
(DTypeSig false "goalRestsOn" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "UObligation") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Tyvar")))))))
(DFunDef false "goalRestsOn" ((PVar "mctx") (PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))) (DoLet false false (PVar "read") (EBinOp "++" (EApp (EVar "numObligIds") (EVar "o")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EApp (EVar "oblDispatchMonos") (EVar "o"))))) (DoExpr (EMatch (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args")) (arm (PList) ((GBool (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "args")) (EApp (EVar "goalVectorClosed") (EVar "args"))) (EApp (EVar "isEmptyL") (EVar "read"))))) (EApp (EVar "Some") (EListLit))) (arm (PCons (PVar "cell") (PVar "more")) () (EBlock (DoLet false false (PVar "id") (EApp (EVar "tyvarId") (EVar "cell"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "allList") (ELam ((PVar "c")) (EBinOp "==" (EApp (EVar "tyvarId") (EVar "c")) (EVar "id")))) (EVar "more")) (EApp (EApp (EVar "allList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "id")))) (EVar "read"))) (EApp (EApp (EVar "isDeeperThanOwner") (EVar "mctx")) (EVar "cell"))) (EApp (EApp (EVar "posedByLocalUses") (EFieldAccess (EVar "mctx") "mcGraph")) (EListLit (EVar "id")))) (EApp (EVar "Some") (EListLit (EVar "cell"))) (EVar "None"))))) (arm PWild () (EVar "None"))))))
(DTypeSig false "chosenByLocalUses" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "NumBoundaryDisposition") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "NumGuard") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))))
(DFunDef false "chosenByLocalUses" ((PVar "mctx") (PVar "disposition") (PVar "members") (PVar "guard") (PVar "obls")) (EBlock (DoLet false false (PVar "typed") (EApp (EVar "dedupI") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "members")))) (DoLet false false (PVar "defaulted") (EMatch (EVar "disposition") (arm (PCon "NumBoundaryOwnedMember" PWild) ((GBool (EApp (EVar "isNonEmptyL") (EVar "typed")))) (EBlock (DoLet false false (PVar "argIds") (EApp (EVar "groupArgUnboundIds") (EVar "members"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "argIds"))))) (EApp (EApp (EVar "unprotectedNumCandidates") (EApp (EApp (EApp (EApp (EVar "tiedSurvivors") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "members")) (EDictApp "guard")) (EVar "omEmpty"))) (EVar "obls")))))) (arm PWild () (EListLit)))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "defaulted"))))) (EVar "typed")))) (EVar "omEmpty")))))
(DTypeSig false "connectedTiedIds" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "connectedTiedIds" ((PVar "gctx") (PVar "enclosing") (PVar "members") (PVar "obls")) (EMatch (EBinOp "++" (EVar "enclosing") (EApp (EVar "groupArgUnboundIds") (EVar "members"))) (arm (PList) () (EListLit)) (arm (PVar "seedList") () (EBlock (DoLet false false (PVar "seeds") (EApp (EApp (EVar "idSetInsertAll") (EVar "seedList")) (EVar "Map.empty"))) (DoLet false false (PVar "reached") (EApp (EApp (EApp (EVar "connectedIds") (EVar "gctx")) (EVar "seeds")) (EVar "obls"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "id")) (EBinOp "&&" (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "reached")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "seeds")))))) (EApp (EVar "dedupI") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "members")))))))))
(DTypeSig true "connectedIds" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))
(DFunDef false "connectedIds" ((PVar "gctx") (PVar "seeds") (PVar "obls")) (EApp (EApp (EVar "connectClosure") (EVar "seeds")) (EApp (EApp (EVar "filterList") (ELam ((PVar "ids")) (EBinOp ">" (EApp (EVar "listLen") (EVar "ids")) (ELit (LInt 1))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "o")) (EApp (EVar "dedupI") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o")))))) (EVar "obls")))))
(DTypeSig false "connectClosure" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "connectClosure" ((PVar "reached") (PVar "vectors")) (EMatch (EApp (EApp (EApp (EApp (EVar "absorbMeeting") (EVar "reached")) (EVar "vectors")) (EListLit)) (EVar "False")) (arm (PTuple (PVar "grown") (PVar "rest") (PCon "True")) () (EApp (EApp (EVar "connectClosure") (EVar "grown")) (EVar "rest"))) (arm (PTuple (PVar "grown") PWild (PCon "False")) () (EVar "grown"))))
(DTypeSig false "absorbMeeting" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Bool") (TyTuple (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "Bool")))))))
(DFunDef false "absorbMeeting" ((PVar "reached") (PList) (PVar "rest") (PVar "grew")) (ETuple (EVar "reached") (EVar "rest") (EVar "grew")))
(DFunDef false "absorbMeeting" ((PVar "reached") (PCons (PVar "v") (PVar "vs")) (PVar "rest") (PVar "grew")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "reached")))) (EVar "v")) (EApp (EApp (EApp (EApp (EVar "absorbMeeting") (EApp (EApp (EVar "idSetInsertAll") (EVar "v")) (EVar "reached"))) (EVar "vs")) (EVar "rest")) (EVar "True")) (EApp (EApp (EApp (EApp (EVar "absorbMeeting") (EVar "reached")) (EVar "vs")) (EBinOp "::" (EVar "v") (EVar "rest"))) (EVar "grew"))))
(DTypeSig false "defaultBodyLocalNumWith" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "ArmedGuard") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))))
(DFunDef false "defaultBodyLocalNumWith" ((PVar "dyn") (PVar "ownerPolicy") (PVar "guard") (PVar "protectedIds") (PVar "obls")) (EBlock (DoLet false false (PVar "candidates") (EApp (EApp (EVar "unprotectedNumCandidates") (EVar "protectedIds")) (EVar "obls"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "groundNumVarsWith") (EVar "dyn")) (EVar "ownerPolicy")) (EDictApp "guard")) (EApp (EVar "numGoalsByVar") (EVar "obls"))) (EVar "candidates")))))
(DTypeSig false "defaultEachMemberWith" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "ArmedGuard") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))))))
(DFunDef false "defaultEachMemberWith" ((PVar "dyn") (PVar "ownerPolicy") (PVar "guard") (PVar "protectedIds") (PVar "obls") (PVar "members")) (EBlock (DoLet false false (PVar "candidates") (EApp (EApp (EVar "unprotectedNumCandidates") (EVar "protectedIds")) (EVar "obls"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "candidates")) (EBlock (DoLet false false (PVar "goals") (EApp (EVar "numGoalsByVar") (EVar "obls"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EApp (EApp (EVar "defaultAmbiguousNumWith") (EVar "dyn")) (EVar "ownerPolicy")) (EDictApp "guard")) (EVar "goals")) (EVar "candidates"))) (EVar "members")))) (ELit LUnit)))))
(DTypeSig false "numDefaultOwnerAllows" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "numDefaultOwnerAllows" ((PCon "None") PWild) (EVar "True"))
(DFunDef false "numDefaultOwnerAllows" ((PCon "Some" (PVar "level")) (PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TVar" (PVar "r")) () (EMatch (EFieldAccess (EVar "r") "value") (arm (PCon "Unbound" PWild (PVar "owner")) () (EBinOp "==" (EVar "owner") (EVar "level"))) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "groundNumVarsWith" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "ArmedGuard") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "groundNumVarsWith" ((PVar "dyn") (PVar "ownerPolicy") (PVar "guard") (PVar "goals") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "id") (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "id"))) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph") "graphRun") "localAbs") "lasQuantified") "value")) (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PCons (PVar "id") (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "goals")) (arm (PCon "Some" (PTuple (PVar "m") (PVar "loc"))) () (EIf (EBinOp "&&" (EApp (EApp (EVar "isUnboundVar") (EVar "id")) (EVar "m")) (EApp (EApp (EVar "numDefaultOwnerAllows") (EVar "ownerPolicy")) (EVar "m"))) (EApp (EApp (EApp (EApp (EVar "groundOrWithhold") (EApp (EApp (EVar "dynAtIfSome") (EVar "loc")) (EVar "dyn"))) (EDictApp "guard")) (EVar "id")) (EVar "m")) (ELit LUnit))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "groundOrWithhold" (TyFun (TyCon "DynCtx") (TyFun (TyCon "ArmedGuard") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "groundOrWithhold" ((PVar "dyn") (PVar "guard") (PVar "id") (PVar "m")) (EIf (EApp (EApp (EApp (EVar "defaultKeepsGoalsSatisfiable") (EFieldAccess (EVar "dyn") "dcModule")) (EDictApp "guard")) (EVar "id")) (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "m")) (EApp (EVar "tconBuiltin") (ELit (LString "Int")))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EDictApp "guard") "agWithheld")) (EBinOp "::" (EVar "m") (EUnOp "!" (EFieldAccess (EDictApp "guard") "agWithheld"))))))
(DTypeSig true "numGoalsByVar" (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "numGoalsByVar" ((PVar "obls")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "o")) (EMatch (EApp (EVar "numOccurrence") (EVar "o")) (arm (PCon "None") () (EVar "acc")) (arm (PCon "Some" (PVar "occ")) () (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "cell")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "tyvarId") (EVar "cell"))) (ETuple (EApp (EVar "TVar") (EVar "cell")) (EFieldAccess (EVar "o") "loc"))) (EVar "m")))) (EVar "acc")) (EApp (EVar "monoVarCells") (EVar "occ"))))))) (EVar "Map.empty")) (EApp (EVar "reverse") (EVar "obls"))))
(DTypeSig false "isUnboundVar" (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "isUnboundVar" ((PVar "id") (PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TVar" (PVar "cell")) () (EBinOp "==" (EApp (EVar "tyvarId") (EVar "cell")) (EVar "id"))) (arm PWild () (EVar "False"))))
(DTypeSig false "numOccurrence" (TyFun (TyCon "UObligation") (TyApp (TyCon "Option") (TyCon "Mono"))))
(DFunDef false "numOccurrence" ((PVar "o")) (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpMethodOcc" PWild PWild (PVar "occ") PWild) ((GBool (EBinOp "==" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName") (ELit (LString "Num"))))) (EApp (EVar "Some") (EVar "occ"))) (arm (PCon "OpExactReturn" (PVar "request")) ((GBool (EBinOp "==" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName") (ELit (LString "Num"))))) (EApp (EVar "Some") (EFieldAccess (EVar "request") "mrrOccurrence"))) (arm (POr (PCon "OpMethodOcc" PWild PWild PWild PWild) (PCon "OpExactReturn" PWild) (PCon "OpProjected")) () (EVar "None")) (arm (PCon "OpNumLit" (PVar "occ")) () (EApp (EVar "Some") (EVar "occ")))))
(DTypeSig true "defaultLiveNumRoots" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "defaultLiveNumRoots" ((PVar "mctx") (PVar "roots") (PVar "goals")) (EIf (EApp (EVar "isNonEmptyL") (EVar "roots")) (EBlock (DoLet false false (PVar "guard") (EApp (EApp (EVar "armNumGuard") (EFieldAccess (EVar "mctx") "mcGraph")) (ERecordCreate "NumGuard" ((fa "ngGoals" (EVar "goals")) (fa "ngRigidIds" (EVar "omEmpty")) (fa "ngOuterBelow" (EVar "None")))))) (DoLet false false (PVar "byVar") (EApp (EVar "numGoalsByVar") (EVar "goals"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TVar" (PVar "cell")) () (EBlock (DoLet false false (PVar "id") (EApp (EVar "tyvarId") (EVar "cell"))) (DoLet false false (PVar "loc") (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "byVar"))) (EVar "snd"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "groundOrWithhold") (EApp (EApp (EVar "dynAtIfSome") (EVar "loc")) (EApp (EVar "dynFor") (EVar "mctx")))) (EDictApp "guard")) (EVar "id")) (EVar "m"))))) (arm PWild () (ELit LUnit))))) (EVar "roots")))) (ELit LUnit)))
(DTypeSig false "hasVectorArgs" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyCon "Bool"))))
(DFunDef false "hasVectorArgs" ((PVar "gctx") (PVar "o")) (EBinOp ">=" (EApp (EVar "listLen") (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o"))) (ELit (LInt 2))))
