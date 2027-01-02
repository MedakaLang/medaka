# META
source_lines=2672
stages=DESUGAR,MARK
# SOURCE
-- Binding-owned effect equations. Operational lower bounds and compatibility
-- constraints are separate inputs: checking a type never adds a body effect.
-- The worklist solves summaries and their local existential dependencies before
-- any cells are linked, including filtered cycles through higher-order calls.
import map as M
import map.{Map}
import types.effect_authority.{
  renderAuthorityWith, Authority(..), Authvar(..), authvarId, authvarLevel,
  isClosedLevel, authBeyond, authNorm, authNormVars, authSub, authSubN,
  authVars, authJoinAll, linkAuthvar, authIsTop, authSplit, authvarIsPattern,
  markAuthvarPattern, authOrder, authTop, authvarDomain, domainsApart,
  pathReadingUnmet, authPathBeyond, authUnknownTextVars, authUnheldTexts,
  authvarBinder, AuthBinder(..), authElements, authHasVars
}
import types.effect_rows.{
  Atom(..), atomsUnion, atomsDiff, atomKey, atomAuth, findAtom, EffRow(..),
  Effvar(..), effvarId, rowFlat, rowFlatMembers, rowHasSummary, linkRow,
  solveSummaryCell
}
import support.util.{reverseL, isNonEmptyL, isEmptyL, anyList, allList}
import support.scc.{tarjanSCCs}
import list.{indexed}

export data SummarySolver c = SummarySolver {
  essStack : Ref (List (SummaryScope c)),
  -- obligations over a variable no binding owns: a value binding kept
  -- monomorphic by the value restriction has its authority determined by
  -- every use in the module, so these are solved once the module is inferred
  essRoot : Ref (List (AuthWanted c)),
  -- row relations over a variable no binding owns, in the same case: the row of
  -- a callback a module-level `Ref` holds
  essRootRows : Ref (List (RowRelation c)),
  -- the inference choices of closed scopes that those relations can name
  essRootChoices : Ref (Map Int (Ref Effvar)),
}

data SummaryScope c = SummaryScope {
  essOwner : Int,
  essEffvarFloor : Int,
  essLevel : Int,
  essNodes : Ref (Map Int SummaryNode),
  essExistentials : Ref (Map Int (Ref Effvar)),
  essAllowances : Ref (Map Int (Ref Effvar)),
  essRelations : Ref (List (RowRelation c)),
  essAuthorities : Ref (List (AuthWanted c)),
}

-- A directed authority obligation `awLower ⊑ awUpper`, recorded where a value
-- flows into a qualified slot or where a row check meets a symbolic pair.
public export data AuthWanted c = AuthWanted {
  awLower : Authority,
  awUpper : Authority,
  awContext : c,
  -- the atom key when the obligation came from a row check (`authorityEscapes`),
  -- so a report can locate the site that performed the label; `None` for a
  -- value flowing into a qualified slot, whose context is already the argument
  awLabel : Option String,
  -- one half of an index EQUALITY (an `Authority`-kinded argument slot is
  -- invariant, so `F q1 ~ F q2` records `q1 ⊑ q2` and `q2 ⊑ q1`): a failure
  -- is an index mismatch, and the two halves are one defect
  awExact : Bool,
  -- the binding whose inferred scheme carried this obligation as a residual,
  -- re-emitted at one of its uses
  awResidualOf : Option String,
  -- the obligation as its scope recorded it, once a universal of that scope
  -- has been read out of it (`leavingScope`); a failure names these
  awStated : Option (Authority, Authority),
  -- the authority of the value the obligation is about, where the lower side is its
  -- domain's top because the value's is of another order (`typeAuthority`)
  awReadFrom : Option Authority,
}

data SummaryNode = SummaryNode {
  esnCell : Ref Effvar,
  esnLowers : Ref (List EffRow),
}

data RowRelation c = RowRelation {
  esrLower : EffRow,
  esrUpper : EffRow,
  esrExact : Bool,
  esrContext : c,
  esrProtected : Map Int Unit,
}

public export data SummaryFailure c = SummaryFailure {
  esfLower : EffRow,
  esfUpper : EffRow,
  esfExact : Bool,
  esfContext : c,
  -- an authority obligation `lower ⊑ upper` this scope could neither prove
  -- nor hand outward; the rows are then empty
  esfAuthority : Option (Authority, Authority),
  -- the obligation's upper term AS RECORDED, before normalisation: a report
  -- can tell a written bound from a variable the scope solved
  esfWrittenUpper : Option Authority,
  -- the atom key an obligation or escape is about, when it came from a row
  esfLabel : Option String,
  -- the binding whose residual this failed obligation is (`awResidualOf`)
  esfResidualOf : Option String,
  -- what reached the variable on the obligation's lower side in another order than
  -- its own, where that is why the lower side is the whole domain (`authInOrder`)
  esfForeign : Option Authority,
}

-- What the closing binding group says about the authorities in its members'
-- types: which members' schemes quantify each, which belong to a member
-- that stays monomorphic, and every authority any member's type mentions.
-- The monomorphic ones are the enclosing scope's: they are lowered to it
-- once the group closes, and later uses there bound them.  An owned variable
-- in no member's type is internal to the scope; one nothing bounds below
-- takes the empty authority.  [rlTyped] is `None` for a scope that names no
-- types, which defaults nothing.
public export data ScopeRoles = ScopeRoles {
  -- each authority with the members, by index, whose schemes quantify it, read
  -- when asked as [rlMemberAuths] is
  rlQuantified : Unit -> Map Int (List Int),
  rlOutward : Map Int Unit,
  -- the effect rows in the types of the members that stay monomorphic: the
  -- scope's inference choices among them go to the enclosing scope with the
  -- member (`transferOutwardChoices`)
  rlOutwardRows : Map Int Unit,
  rlTyped : Option (Map Int Unit),
  -- whether [rlTyped] is the types of a binding group's members, whose
  -- variables are the group's binders (`binderAuth`); any other scope binds
  -- its universals alone
  rlBindsMembers : Bool,
  -- each member's authorities in group order, read when asked: a solve links
  -- one member's variable to another's, and membership must follow the link
  rlMemberAuths : Unit -> List (Map Int Unit),
  -- the universals that are still rigid once this scope has closed, for a
  -- scope whose close ends some: a declaration's own, and the authorities its
  -- patterns opened, mean nothing to the scope an obligation moves out to
  -- (`leavingScope`)
  rlRigidAfter : Option (Map Int Unit),
  -- the effect rows of the goals the members' schemes carry: the use's
  -- instance fixes each, so it stays a variable, and it may include more than
  -- its lower bound
  rlCarriedRows : Map Int (Ref Effvar),
}

export
noScopeRoles : ScopeRoles
noScopeRoles = ScopeRoles {
  rlQuantified = _ => M.empty,
  rlOutward = M.empty,
  rlOutwardRows = M.empty,
  rlTyped = None,
  rlBindsMembers = False,
  rlMemberAuths = _ => [],
  rlRigidAfter = None,
  rlCarriedRows = M.empty,
}

-- The roles of a scope that closes no binding and whose value has the type
-- mentioning [typed], a contract's body: an owned variable outside that type
-- is internal, and its binders are its universals as in a scope that names no
-- types.
export
valueScopeRoles : Map Int Unit -> ScopeRoles
valueScopeRoles typed = { noScopeRoles | rlTyped = Some typed }

-- Whether an unbound owned variable of this scope may take the empty
-- authority: it is in no member's type.
internalAuth : ScopeRoles -> Ref Authvar -> Bool
internalAuth roles cell = match roles.rlTyped
  Some typed => not (M.has (authvarId cell) typed)
  None => False

-- What closing a scope decides: the obligations it could neither prove nor
-- hand outward, and the obligations it keeps for a scheme — each once, with the
-- indices the caller gave the members whose schemes keep it.
public export data ScopeOutcome c = ScopeOutcome {
  esoFailures : List (SummaryFailure c),
  esoResiduals : List (List Int, AuthWanted c),
  -- the obligations whose upper variable, a path or a program one, took its
  -- domain's top because the lower side names an open text variable
  -- (`orderWidened`)
  esoWidened : List (AuthWanted c),
  -- the obligations whose upper variable, a pattern-ranging one, took its
  -- domain's top from a text no pattern holds where a path is compared, each
  -- with the domain the variable's binder writes (`unheldWidened`)
  esoUnheld : List (String, AuthWanted c),
}

export
newSolver : Unit -> SummarySolver c
newSolver _ = SummarySolver {
  essStack = Ref [],
  essRoot = Ref [],
  essRootRows = Ref [],
  essRootChoices = Ref M.empty,
}

export
hasSummaryScope : SummarySolver c -> Bool
hasSummaryScope solver = isNonEmptyL solver.essStack.value

-- Whether no authority obligation waits for a scope or for the root: every
-- scope has closed and the root holds none (`closeRootAuthorities`).
export
authoritiesSettled : SummarySolver c -> Bool
authoritiesSettled solver =
  isEmptyL solver.essStack.value && isEmptyL solver.essRoot.value

-- Whether some relation waits for the rows no binding owns (`closeRootRows`).
export
owesRootRows : SummarySolver c -> Bool
owesRootRows solver = isNonEmptyL solver.essRootRows.value

export
openSummaryScope : SummarySolver c -> Int -> Int -> Unit
openSummaryScope solver owner level =
  solver.essStack :=
    SummaryScope {
        essOwner = owner,
        essEffvarFloor = owner,
        essLevel = level,
        essNodes = Ref M.empty,
        essExistentials = Ref M.empty,
        essAllowances = Ref M.empty,
        essRelations = Ref [],
        essAuthorities = Ref [],
      }
      :: solver.essStack.value

currentScope : SummarySolver c -> SummaryScope c
currentScope solver = match solver.essStack.value
  scope :: _ => scope
  [] => panic "effect summary outside an inference scope"

export
newSummary : SummarySolver c -> Int -> EffRow
newSummary solver id =
  let scope = currentScope solver
  let cell = Ref (ESummary id scope.essLevel scope.essOwner)
  scope.essNodes :=
    M.insert
      id
      SummaryNode {
        esnCell = cell,
        esnLowers = Ref [],
      }
      scope.essNodes.value
  EffRow [] (Some cell)

-- Instantiating a quantified scheme or inferring an unknown callable introduces
-- existential choices owned by this scope. This differs from observing a row
-- while capturing effects: an environment/callback tail is not ours to close.
export
registerExistential : SummarySolver c -> Ref Effvar -> Unit
registerExistential solver cell = match solver.essStack.value
  scope :: _ =>
    scope.essExistentials :=
      M.insert (effvarId cell) cell scope.essExistentials.value
  [] => ()

-- A positive value envelope is an inference choice whose least solution is
-- observable even inside an invariant result. It is not a body summary and
-- does not confer permission to widen an already-typed value.
export
registerValueAllowance : SummarySolver c -> Ref Effvar -> Unit
registerValueAllowance solver cell = match solver.essStack.value
  scope :: _ =>
    registerExistential solver cell
    scope.essAllowances :=
      M.insert (effvarId cell) cell scope.essAllowances.value
  [] => ()

export
recordBodyLower : SummarySolver c -> EffRow -> EffRow -> Unit
recordBodyLower solver (EffRow [] (Some cell)) lower =
  let scope = currentScope solver
  match M.get (effvarId cell) scope.essNodes.value
    Some node => node.esnLowers := lower :: node.esnLowers.value
    None => panic "body lower bound assigned outside its summary owner"
recordBodyLower _ _ _ = panic "body lower bound requires a summary slot"

-- Exact compares Effect-kind indices; the checker supplies the two concrete
-- orders (ordinary capability inclusion and invariant index inclusion).
export
recordRelation : SummarySolver c -> Bool -> c -> EffRow -> EffRow -> Unit
recordRelation solver exact context lower upper =
  let scope = currentScope solver
  scope.essRelations :=
    RowRelation {
        esrLower = lower,
        esrUpper = upper,
        esrExact = exact,
        esrContext = context,
        esrProtected = M.empty,
      }
      :: scope.essRelations.value

-- [label]: the row label the two authorities are atoms of, when the
-- obligation is between two index rows' atoms and so compares as a row does.
-- [reading]: what [lower] was read from (`awReadFrom`).
export
recordAuthorityAt : SummarySolver c ->
  Option String ->
  Option String ->
  Option Authority ->
  Bool ->
  c ->
  Authority ->
  Authority ->
  Unit
recordAuthorityAt solver label origin reading exact context lower upper =
  let scope = currentScope solver
  scope.essAuthorities :=
    AuthWanted {
        awLower = lower,
        awUpper = upper,
        awContext = context,
        awLabel = label,
        awExact = exact,
        awResidualOf = origin,
        awStated = None,
        awReadFrom = reading,
      }
      :: scope.essAuthorities.value

-- The lower bounds the open scope holds of [cell], in no order.
export
authorityLowers : SummarySolver c -> Ref Authvar -> List Authority
authorityLowers solver cell = match solver.essStack.value
  scope :: _ =>
    map
      (w => w.awLower)
      (filter
        (w => isVar (authvarId cell) (authNorm w.awUpper))
        scope.essAuthorities.value)
  [] => []

-- Must the row [cell] stands for cover another, by a relation the open scope holds?
export
coversAnotherRow : SummarySolver c -> Ref Effvar -> Bool
coversAnotherRow solver cell = match solver.essStack.value
  scope :: _ =>
    anyList
      (rel =>
        not rel.esrExact
          && anyList
            (upper => effvarId upper == effvarId cell)
            (snd (rowFlat rel.esrUpper)))
      scope.essRelations.value
  [] => False

data SolveEdge = SolveEdge {
  eseTarget : Int,
  eseCoverAtoms : List Atom,
  eseCoverLeaves : Map Int Unit,
  eseExact : Bool,
}

data WorkNode = WorkNode {
  ewnCell : Ref Effvar,
  ewnAtoms : Ref (List Atom),
  ewnLeaves : Ref (Map Int (Ref Effvar)),
  ewnPendingAtoms : Ref (List Atom),
  ewnPendingLeaves : Ref (Map Int (Ref Effvar)),
  ewnEdges : Ref (List SolveEdge),
}

data SolveWork = SolveWork {
  eswNodes : Map Int WorkNode,
  eswQueue : Ref (List Int),
  eswQueued : Ref (Map Int Unit),
  eswOrdinaryTargets : Ref (Map Int Unit),
  eswExactTargets : Ref (Map Int Unit),
  eswEscape : Bool -> List Atom -> List Atom -> List Atom,
  -- An atom as a variable of the given level holds it.
  eswHeld : Int -> Atom -> Atom,
}

newWorkNode : Ref Effvar -> WorkNode
newWorkNode cell = WorkNode {
  ewnCell = cell,
  ewnAtoms = Ref [],
  ewnLeaves = Ref M.empty,
  ewnPendingAtoms = Ref [],
  ewnPendingLeaves = Ref M.empty,
  ewnEdges = Ref [],
}

-- Only same-owner inference existentials are candidates. Parameter, signature,
-- environment and rigid roots are supplied explicitly by the checker.
eligibleUpper : SummaryScope c -> Map Int Unit -> Ref Effvar -> Bool
eligibleUpper scope protected cell = match !cell
  EUnbound id level =>
    level >= scope.essLevel
      && not (isClosedLevel level)
      && id > scope.essEffvarFloor
      && not (M.has id protected)
  -- Owned summaries are solved from explicit body lower bounds. They are not
  -- compatibility absorbers: counting one as an upper candidate would make
  -- `{summary, caller-tail}` ambiguous and leave the real inferred tail open.
  ESummary _ _ _ => False
  _ => False

relationNodes : SummaryScope c ->
  Map Int Unit ->
  List (RowRelation c) ->
  Map Int WorkNode ->
  Map Int WorkNode
relationNodes scope protected xs0 nodes0 = go xs0 nodes0
  where
    go [] nodes = nodes
    go (rel :: rest) nodes =
      let candidates =
        filter (eligibleUpper scope protected) (snd (rowFlat rel.esrUpper))
      let nodes2 = match candidates
        [cell] => match !cell
          EUnbound id _ =>
            if M.has id nodes then
              nodes
            else
              M.insert id (newWorkNode cell) nodes
          _ => nodes
        _ => nodes
      go rest nodes2

enqueue : SolveWork -> Int -> Unit
enqueue work id =
  if not (M.has id work.eswQueued.value) then
    work.eswQueued := M.insert id () work.eswQueued.value
    work.eswQueue := id :: work.eswQueue.value

grow : SolveWork -> Int -> List Atom -> Map Int (Ref Effvar) -> Unit
grow work id atoms leaves = match M.get id work.eswNodes
  None => panic "missing effect equation vertex"
  Some node =>
    let held = match !node.ewnCell
      EUnbound _ level => map (work.eswHeld level) atoms
      _ => atoms
    let newAtoms = atomsDiff held node.ewnAtoms.value
    let newLeaves =
      M.foldWithKey
        (acc key cell =>
          if M.has key node.ewnLeaves.value then acc else M.insert key cell acc)
        M.empty
        leaves
    if isNonEmptyL newAtoms then
      node.ewnAtoms := atomsUnion node.ewnAtoms.value newAtoms
      node.ewnPendingAtoms := atomsUnion node.ewnPendingAtoms.value newAtoms
    let changedLeaves = not (M.isEmpty newLeaves)
    if changedLeaves then
      node.ewnLeaves :=
        M.foldWithKey
          (acc key cell => M.insert key cell acc)
          node.ewnLeaves.value
          newLeaves
      node.ewnPendingLeaves :=
        M.foldWithKey
          (acc key cell => M.insert key cell acc)
          node.ewnPendingLeaves.value
          newLeaves
    if isNonEmptyL newAtoms || changedLeaves then enqueue work id

-- RHS leaves become either graph edges or external symbolic payload. No cell is
-- mutated here, so cycles are finite equations rather than cyclic ELink chains.
addEquation : SolveWork ->
  Int ->
  EffRow ->
  List Atom ->
  Map Int Unit ->
  Bool ->
  Unit
addEquation work target rhs coverAtoms coverLeaves exact =
  let (atoms, cells) = rowFlat rhs
  let leaves = addEdges work target cells coverAtoms coverLeaves exact M.empty
  grow work target (work.eswEscape exact atoms coverAtoms) leaves

addEdges : SolveWork ->
  Int ->
  List (Ref Effvar) ->
  List Atom ->
  Map Int Unit ->
  Bool ->
  Map Int (Ref Effvar) ->
  Map Int (Ref Effvar)
addEdges work target xs0 coverAtoms coverLeaves exact leaves0 = go xs0 leaves0
  where
    go [] leaves = leaves
    go (cell :: rest) leaves =
      let id = effvarId cell
      let leaves2 =
        if M.has id coverLeaves then
          leaves
        else match M.get id work.eswNodes
          Some node =>
            node.ewnEdges :=
              SolveEdge {
                  eseTarget = target,
                  eseCoverAtoms = coverAtoms,
                  eseCoverLeaves = coverLeaves,
                  eseExact = exact,
                }
                :: node.ewnEdges.value
            leaves
          None => M.insert id cell leaves
      go rest leaves2

addBodyEquations : SolveWork -> List SummaryNode -> Unit
addBodyEquations work nodes =
  each
    (node => addLowers work (effvarId node.esnCell) node.esnLowers.value)
    nodes

addLowers : SolveWork -> Int -> List EffRow -> Unit
addLowers work id xs0 = go xs0
  where
    go [] = ()
    go (row :: rest) =
      addEquation work id row [] M.empty False
      go rest

leafSet : List (Ref Effvar) -> Map Int Unit
leafSet cells = leafSetGo cells M.empty

leafSetGo : List (Ref Effvar) -> Map Int Unit -> Map Int Unit
leafSetGo cells acc =
  fold (ids cell => M.insert (effvarId cell) () ids) acc cells

addRelationEquations : SolveWork -> List (RowRelation c) -> Unit
addRelationEquations _ [] = ()
addRelationEquations work (rel :: rest) =
  let (upperAtoms, upperCells) = rowFlat rel.esrUpper
  let vertices = filter (cell => M.has (effvarId cell) work.eswNodes) upperCells
  match vertices
    [cell] => match !cell
      EUnbound id _ =>
        let fixed = filter (c => effvarId c /= id) upperCells
        addEquation work id rel.esrLower upperAtoms (leafSet fixed) rel.esrExact
        if rel.esrExact then
          work.eswExactTargets := M.insert id () work.eswExactTargets.value
        else
          work.eswOrdinaryTargets :=
            M.insert id () work.eswOrdinaryTargets.value
      _ => ()
    -- No arbitrary decomposition of a join between two unknown tails. Such a
    -- constraint remains a check after the body equations have been solved.
    _ => ()
  addRelationEquations work rest

drainWork : SolveWork -> Unit
drainWork work = match work.eswQueue.value
  [] => ()
  id :: rest =>
    work.eswQueue := rest
    work.eswQueued := M.delete id work.eswQueued.value
    match M.get id work.eswNodes
      Some node =>
        let atoms = node.ewnPendingAtoms.value
        let leaves = node.ewnPendingLeaves.value
        node.ewnPendingAtoms := []
        node.ewnPendingLeaves := M.empty
        propagate work atoms leaves node.ewnEdges.value
      None => panic "missing queued effect equation"
    drainWork work

-- Every newly discovered atom/leaf crosses each outgoing edge once. Snapshot
-- and clear the delta before propagation so a cycle can enqueue new work.
propagate : SolveWork ->
  List Atom ->
  Map Int (Ref Effvar) ->
  List SolveEdge ->
  Unit
propagate work atoms delta xs0 = go xs0
  where
    go [] = ()
    go (edge :: rest) =
      let leaves =
        M.foldWithKey
          (acc id cell =>
            if M.has id edge.eseCoverLeaves then acc else M.insert id cell acc)
          M.empty
          delta
      grow
        work
        edge.eseTarget
        (work.eswEscape edge.eseExact atoms edge.eseCoverAtoms)
        leaves
      go rest

linkSolutions : Int ->
  (List (Ref Effvar) -> Ref Effvar) ->
  List WorkNode ->
  Unit
linkSolutions owner makeJoin xs0 = go xs0
  where
    go [] = ()
    go (node :: rest) =
      let row =
        rowOfCells makeJoin node.ewnAtoms.value (M.values node.ewnLeaves.value)
      match !node.ewnCell
        ESummary _ _ _ => solveSummaryCell owner node.ewnCell row
        _ => linkRow node.ewnCell row
      go rest

rowOfCells : (List (Ref Effvar) -> Ref Effvar) ->
  List Atom ->
  List (Ref Effvar) ->
  EffRow
rowOfCells _ atoms [] = EffRow atoms None
rowOfCells _ atoms [cell] = EffRow atoms (Some cell)
rowOfCells makeJoin atoms cells = EffRow atoms (Some (makeJoin cells))

missingLeaves : List (Ref Effvar) -> Map Int Unit -> Bool
missingLeaves cells upper =
  anyList (cell => not (M.has (effvarId cell) upper)) cells

-- Whether an enclosing scope can still prove [rel]: it names a flexible leaf of that
-- scope's (`outerLeaf`), which only the solutions of this scope's summaries brought to
-- light, and the leaf covers what the upper row lacks or is all that it lacks.
ownersToProve : SummaryScope c ->
  Map Int Unit ->
  (Bool -> List Atom -> List Atom -> List Atom) ->
  RowRelation c ->
  Bool
ownersToProve scope frozen escape rel =
  let (lowerAtoms, lowerCells) = rowFlat rel.esrLower
  let (upperAtoms, upperCells) = rowFlat rel.esrUpper
  let owners cell = outerLeaf scope cell && not (M.has (effvarId cell) frozen)
  anyList owners upperCells
    || anyList owners lowerCells
      && isEmptyL (escape rel.esrExact lowerAtoms upperAtoms)

validateRelations : SummarySolver c ->
  Map Int Unit ->
  (Int -> RowRelation c -> RowRelation c) ->
  (Bool -> List Atom -> List Atom -> List Atom) ->
  List (RowRelation c) ->
  List (SummaryFailure c)
validateRelations solver frozen publish escape xs0 = go xs0
  where
    go [] = []
    go (rel :: rest) =
      if rowHasSummary rel.esrLower
        || rowHasSummary rel.esrUpper
        || hasParent
          && ownersToProve
            (currentScope solver)
            frozen
            escape
            rel then match solver.essStack.value
        scope :: parent :: _ =>
          handOutward scope parent publish rel
          go rest
        -- An unresolved summary relation at the outermost boundary is a real
        -- unsatisfied effect obligation, not a reason to reach for a nonexistent
        -- parent scope. Keep it observable as a normal failure so laundering
        -- cannot turn into a stack panic or an implicit acceptance.
        _ =>
          SummaryFailure {
              esfLower = rel.esrLower,
              esfUpper = rel.esrUpper,
              esfExact = rel.esrExact,
              esfContext = rel.esrContext,
              esfAuthority = None,
              esfWrittenUpper = None,
              esfLabel = None,
              esfResidualOf = None,
              esfForeign = None,
            }
            :: go rest
      else
        let (lowerAtoms, lowerCells) = rowFlat rel.esrLower
        let (upperAtoms, upperCells) = rowFlat rel.esrUpper
        let failures = go rest
        let escaping =
          authorityEscapes
            (currentScope solver)
            rel.esrContext
            rel.esrExact
            upperAtoms
            (escape rel.esrExact lowerAtoms upperAtoms)
        if isNonEmptyL escaping
          || missingLeaves lowerCells (leafSet upperCells) then
          SummaryFailure {
              esfLower = rel.esrLower,
              esfUpper = rel.esrUpper,
              esfExact = rel.esrExact,
              esfContext = rel.esrContext,
              esfAuthority = None,
              esfWrittenUpper = None,
              esfLabel =
                firstEscapingKey
                  escaping
                  lowerAtoms
                  upperAtoms
                  escape
                  rel.esrExact,
              esfResidualOf = None,
              esfForeign = None,
            }
            :: failures
        else
          failures
    hasParent = match solver.essStack.value
      _ :: _ :: _ => True
      _ => False

-- The key of the first atom left escaping, for the report's location.
firstEscapingKey : List Atom ->
  List Atom ->
  List Atom ->
  (Bool -> List Atom -> List Atom -> List Atom) ->
  Bool ->
  Option String
firstEscapingKey (x :: _) _ _ _ _ = Some (atomKey x)
firstEscapingKey [] lowerAtoms upperAtoms escape exact =
  match escape exact lowerAtoms upperAtoms
    x :: _ => Some (atomKey x)
    [] => None

-- An escaping atom whose label the upper row carries with a symbolic
-- authority is an authority obligation, not a missing label: record
-- `lower ⊑ upper` for the authority pass (one obligation per axis against a
-- Product tuple, `authSplit`) and keep only the genuine escapes.
-- In an exact (index) relation the obligation is one half of an equality.
authorityEscapes : SummaryScope c ->
  c ->
  Bool ->
  List Atom ->
  List Atom ->
  List Atom
authorityEscapes scope context exact upper xs0 = go xs0
  where
    go [] = []
    go (x :: rest) =
      let others = go rest
      match findAtom (atomKey x) upper
        Some y =>
          if authHasVars (atomAuth x) || authHasVars (atomAuth y) then
            scope.essAuthorities :=
              map
                  (pair => AuthWanted {
                    awLower = fst pair,
                    awUpper = snd pair,
                    awContext = context,
                    awLabel = Some (atomKey x),
                    awExact = exact,
                    awResidualOf = None,
                    awStated = None,
                    awReadFrom = None,
                  })
                  (authSplit (atomAuth x) (atomAuth y))
                ++ scope.essAuthorities.value
            others
          else
            x :: others
        None => x :: others

-- A residual proof may move outward, but a local scheme cannot freshen its
-- flexible endpoints away from that proof. Keep exactly those leaves, and the
-- authorities the row's atoms name, at the parent's level; protected leaves and
-- [rigid] authorities retain their identities and protection.
retainRowAt : Map Int Unit -> Int -> EffRow -> Unit
retainRowAt rigid level row =
  let (atoms, cells) = rowFlat row
  retainLeavesAt level cells
  fold
    (_ cell => retainAuthAt rigid level cell)
    ()
    (flatMap (atom => authVars (atomAuth atom)) atoms)

retainAuthAt : Map Int Unit -> Int -> Ref Authvar -> Unit
retainAuthAt rigid level cell = match !cell
  AUnbound id old top pat name if old > level && not (M.has id rigid) =>
    cell := AUnbound id level top pat name
  _ => ()

retainLeavesAt : Int -> List (Ref Effvar) -> Unit
retainLeavesAt level cells =
  each
    (cell => match !cell
      EUnbound id old => if old > level then cell := EUnbound id level
      _ => ())
    cells

-- [roles]: the closing binding group's quantified and outward authorities.
export
closeSummaryScope : SummarySolver c ->
  Map Int Unit ->
  Map Int Unit ->
  ScopeRoles ->
  Map Int Unit ->
  Map Int (Ref Effvar) ->
  (Bool -> List Atom -> List Atom -> List Atom) ->
  (List (Ref Effvar) -> Ref Effvar) ->
  (Int -> Ref Effvar) ->
  (Int -> Authority -> Authority) ->
  ScopeOutcome c
closeSummaryScope solver protected rigidAuths roles retained borrowed escape makeJoin makeResidual widen =
  let scope = currentScope solver
  -- Authorities first: an argument's lower bounds decide a callee's flexible
  -- authority before any row is compared, so a row check sees concrete atoms
  -- wherever the body determined them.
  let patterned = patternUppers scope.essAuthorities.value
  let _ = solveOwnedStaged scope rigidAuths roles widen
  let widened = orderWidened (reverseL scope.essAuthorities.value)
  let unheld = unheldWidened patterned (reverseL scope.essAuthorities.value)
  let summaries = M.values scope.essNodes.value
  let untransferred =
    filter
      (rel => not (relationProven escape rel))
      (reverseL scope.essRelations.value)
  let relationRoots = protectedBy protected untransferred
  let frozen = relationRoots
  let initialAllowances =
    snd (rowFlatMembers [] (M.values scope.essAllowances.value))
  let outward = outerRelationLeaves scope untransferred
  let publish = publishedRelation scope frozen rigidAuths escape makeJoin
  let pending = transferAllowanceRelations solver publish outward untransferred
  transferAllowances solver initialAllowances
  transferOutwardChoices solver roles.rlOutwardRows
  let retained1 = M.union retained (map (_ => ()) roles.rlCarriedRows)
  let retained2 = collapseInclusionCycles scope frozen retained1 pending
  let allowanceCells =
    snd (rowFlatMembers [] (M.values scope.essAllowances.value))
  let allowanceRoots = leafSet allowanceCells
  let inputRoots =
    leafSet
      (snd
        (rowFlatMembers [] (M.values borrowed ++ M.values roles.rlCarriedRows)))
  let relations = filter (rel => not (relationProven escape rel)) pending
  let summaryNodes = map (node => newWorkNode node.esnCell) scope.essNodes.value
  let choices = snd (rowFlatMembers [] (M.values scope.essExistentials.value))
  let initial =
    fold
      (nodes cell =>
        if eligibleUpper scope frozen cell
          && (not (M.has (effvarId cell) retained2)
            || M.has (effvarId cell) allowanceRoots
              && not (M.has (effvarId cell) inputRoots)) then
          M.insert (effvarId cell) (newWorkNode cell) nodes
        else
          nodes)
      summaryNodes
      choices
  -- Published flexible leaves are symbolic inputs to the least equations, not
  -- zero-information vertices. Otherwise S = input, S <= input would erase
  -- the input by solving both vertices from bottom.
  let leastFrozen =
    M.foldWithKey (acc id _ => M.insert id () acc) frozen retained2
  let nodes = relationNodes scope leastFrozen relations initial
  solveEquations
    scope.essOwner
    nodes
    summaries
    relations
    M.empty
    escape
    makeJoin
    makeResidual
    (atomHeld widen)
  -- Only after summaries have solutions can their evidence constrain a
  -- retained upper row. Normalize/drop reflexive obligations first; fresh bare
  -- inclusion cycles exposed by summary substitution again mean equality.
  let residual0 = filter (rel => not (relationProven escape rel)) relations
  let local = filter summaryFreeRelation residual0
  let _ = collapseInclusionCycles scope frozen retained2 local
  let residual = filter (rel => not (relationProven escape rel)) local
  let retainedNodes = relationNodes scope frozen residual M.empty
  let borrowedRoots =
    leafSet
      (snd
        (rowFlatMembers [] (M.values borrowed ++ M.values roles.rlCarriedRows)))
  solveEquations
    scope.essOwner
    retainedNodes
    []
    residual
    borrowedRoots
    escape
    makeJoin
    makeResidual
    (atomHeld widen)
  let bounded = filter (rel => not (relationProven escape rel)) residual0
  solveFromAbove
    scope
    frozen
    (leafSet (snd (rowFlatMembers [] (M.values borrowed))))
    escape
    makeJoin
    widen
    (filter summaryFreeRelation bounded)
  let unproven = filter (rel => not (relationProven escape rel)) bounded
  let decided = withoutRootRows solver scope frozen unproven
  let failures = validateRelations solver frozen publish escape decided
  -- Row validation may have derived new authority obligations; solve the
  -- variables they bound, then decide every obligation this scope owns.
  let eligible = solveOwnedStaged scope rigidAuths roles widen
  let outward = withoutRigid rigidAuths roles.rlOutward
  let (residuals, authFailures) =
    checkAuthorities
      solver
      scope
      rigidAuths
      outward
      (binderAuth scope rigidAuths outward roles)
      (leavingScope rigidAuths roles)
      eligible
  solver.essStack := match solver.essStack.value
    _ :: rest => rest
    [] => panic "effect scope stack underflow"
  ScopeOutcome {
    esoFailures = failures ++ authFailures,
    esoResiduals = residuals,
    esoWidened = widened,
    esoUnheld = unheld,
  }

-- The obligations of a scope just solved whose upper side is a path or a
-- program variable that now stands for its domain's top while the lower side
-- names a text variable not known when it was solved
-- (`authUnknownTextVars`).  A variable never links outside its order, so such
-- a lower bound is read as the top (`authInOrder`), and the bound the text
-- would have given once known is not kept: the checker says so where it
-- happens, since nothing else does.  A text variable that was itself given its
-- top first, by a path one that reached it, is not among these.
orderWidened : List (AuthWanted c) -> List (AuthWanted c)
orderWidened wanteds =
  filter
    (w => match w.awUpper
      AVar cell =>
        not (isUnboundAuth cell)
          && authIsTop (AVar cell)
          && isNonEmptyL (authUnknownTextVars (authvarDomain cell) w.awLower)
      _ => False)
    wanteds

-- The pattern-ranging variables on the upper side of [wanteds], each with
-- the domain its binder writes.  Read before the solve: a link keeps neither
-- the range nor the binder.
patternUppers : List (AuthWanted c) -> Map Int String
patternUppers wanteds =
  fold
    (acc w => match w.awUpper
      AVar cell if isUnboundAuth cell && authvarIsPattern cell =>
        M.insert
          (authvarId cell)
          (optionOr "" (map (b => b.abDomain) (authvarBinder cell)))
          acc
      _ => acc)
    M.empty
    wanteds

-- The obligations of a scope just solved whose upper variable, one of
-- [patterned], stands for its domain's top while the lower side holds a text
-- no pattern holds in both orders (`authUnheldTexts`): a pattern-ranging
-- variable has no other least solution above one (`patternAbove`), and
-- nothing else says which text widened it.  A variable of any other range
-- keeps the exact text, and is the top for some other reason.
unheldWidened : Map Int String ->
  List (AuthWanted c) ->
  List (String, AuthWanted c)
unheldWidened patterned wanteds =
  flatMap
    (w => match w.awUpper
      AVar cell => match M.get (authvarId cell) patterned
        Some domain if authIsTop (AVar cell)
          && isNonEmptyL (authUnheldTexts w.awLower) => [(domain, w)]
        _ => []
      _ => [])
    wanteds

-- What still fails after the least solutions may hold a flexible row this
-- scope owns that is bounded only from above: the row of a callback an
-- unsigned function runs where a declared row must cover it.  Such a row has a
-- solution within its bounds.  An input's is the greatest one, so the function
-- admits every callback its bounds do, and any other row's is the pure one.
-- A relation whose upper row holds a flexible member fixes no bound.
-- Substituting a row leaves a proven relation proven, and the caller checks
-- the others afterwards, so a relation no row satisfies still fails.
solveFromAbove : SummaryScope c ->
  Map Int Unit ->
  Map Int Unit ->
  (Bool -> List Atom -> List Atom -> List Atom) ->
  (List (Ref Effvar) -> Ref Effvar) ->
  (Int -> Authority -> Authority) ->
  List (RowRelation c) ->
  Unit
solveFromAbove scope frozen inputs escape makeJoin widen relations =
  let bounds = fold (boundLeaves scope frozen escape widen) M.empty relations
  M.foldWithKey
    (_ id bound =>
      let row =
        if M.has id inputs then
          rowOfCells makeJoin bound.ubAtoms (M.values bound.ubMembers)
        else
          EffRow [] None
      linkRow bound.ubCell row)
    ()
    bounds

-- The meet of the rows an owned flexible leaf is bounded by.
data UpperBound = UpperBound {
  ubCell : Ref Effvar,
  ubAtoms : List Atom,
  ubMembers : Map Int (Ref Effvar),
}

-- Each owned flexible leaf the relation's lower row has beyond its upper one,
-- with its bound narrowed by that upper row.
boundLeaves : SummaryScope c ->
  Map Int Unit ->
  (Bool -> List Atom -> List Atom -> List Atom) ->
  (Int -> Authority -> Authority) ->
  Map Int UpperBound ->
  RowRelation c ->
  Map Int UpperBound
boundLeaves scope frozen escape widen bounds rel =
  let (atoms, upperCells) = rowFlat rel.esrUpper
  if anyList (eligibleUpper scope frozen) upperCells then
    bounds
  else
    fold
      (acc cell =>
        let id = effvarId cell
        let bound = visibleBound widen cell atoms upperCells
        let met = option bound (meetBounds escape bound) (M.get id acc)
        M.insert id met acc)
      bounds
      (filter (eligibleUpper scope frozen) (snd (rowFlat rel.esrLower)))

-- [atom] as a row variable of [level] holds it: at the authority [widen] gives a
-- variable that old.  So the solution of a row older than an arm names an authority the
-- arm's pattern opened as its domain's top, as an authority's own solution does.
atomHeld : (Int -> Authority -> Authority) -> Int -> Atom -> Atom
atomHeld widen level (Atom label auth) = Atom label (widen level auth)

-- The part of a row a leaf may be solved to.  An atom at an authority a
-- pattern opened after the leaf was made is no part of it ([widen] moves such
-- an authority): the leaf's binding would publish that authority as one its
-- caller chooses.
visibleBound : (Int -> Authority -> Authority) ->
  Ref Effvar ->
  List Atom ->
  List (Ref Effvar) ->
  UpperBound
visibleBound widen cell atoms members =
  let level = inclusionLevel cell
  UpperBound {
    ubCell = cell,
    ubAtoms =
      filter
        (atom => authSub (widen level (atomAuth atom)) (atomAuth atom))
        atoms,
    ubMembers =
      fold (acc member => M.insert (effvarId member) member acc) M.empty members,
  }

-- A row within both.  Two atoms of one label neither of which covers the other
-- leave that label out.
meetBounds : (Bool -> List Atom -> List Atom -> List Atom) ->
  UpperBound ->
  UpperBound ->
  UpperBound
meetBounds escape a b =
  let within = bound atom => isEmptyL (escape False [atom] bound.ubAtoms)
  UpperBound {
    ubCell = a.ubCell,
    ubAtoms =
      atomsUnion (filter (within b) a.ubAtoms) (filter (within a) b.ubAtoms),
    ubMembers = M.intersection a.ubMembers b.ubMembers,
  }

-- ── authorities ────────────────────────────────────────────────────────────

-- A flexible authority this scope may solve: allocated at or below this
-- scope's level and after its floor, and neither a declaration universal nor a variable
-- whose own scope has ended.
ownedFlexibleAuth : SummaryScope c -> Map Int Unit -> Ref Authvar -> Bool
ownedFlexibleAuth scope rigid cell = match !cell
  AUnbound id level _ _ _ =>
    level >= scope.essLevel
      && not (isClosedLevel level)
      && id > scope.essEffvarFloor
      && not (M.has id rigid)
  ALink _ _ _ _ => False

outerFlexibleAuth : SummaryScope c -> Map Int Unit -> Ref Authvar -> Bool
outerFlexibleAuth scope rigid cell = match !cell
  AUnbound id level _ _ _ =>
    (level < scope.essLevel || id <= scope.essEffvarFloor)
      && not (M.has id rigid)
  ALink _ _ _ _ => False

-- A declaration universal is rigid wherever it was minted: a contract's
-- variables are allocated before the body's scope opens, and an obligation
-- over one is decided by the scope that saw it, never handed outward.
localRigidAuth : SummaryScope c -> Map Int Unit -> Ref Authvar -> Bool
localRigidAuth _ rigid cell = match !cell
  AUnbound id _ _ _ _ => M.has id rigid
  ALink _ _ _ _ => False

-- A binder of the closing group: a variable a member's type mentions that no
-- monomorphic member hands outward, and that is either one of the group's
-- own universals (minted at its level, not an enclosing function's) or an
-- owned variable the group's schemes generalize.  Either means nothing
-- outside the group, so an obligation naming one is kept as a residual or
-- decided here.  A scope that closes no binding group treats every universal
-- as its own.
binderAuth : SummaryScope c ->
  Map Int Unit ->
  Map Int Unit ->
  ScopeRoles ->
  Ref Authvar ->
  Bool
binderAuth scope rigid outward roles cell = match roles.rlTyped
  Some typed if roles.rlBindsMembers => match !cell
    AUnbound id level _ _ _ =>
      M.has id typed
        && not (M.has id outward)
        && (M.has id rigid && level >= scope.essLevel
          || ownedFlexibleAuth scope rigid cell)
    ALink _ _ _ _ => False
  _ => localRigidAuth scope rigid cell

-- The solve in which every owned flexible variable takes the join of its lower bounds,
-- its least solution.  Variables bounded by each other collapse to one
-- representative first, so no solution can refer back to itself.  [widen]
-- is the checker's policy for a solution that names something a variable of
-- the given level may not see (an existential opened in a scope younger than
-- the variable); it is applied to every solution written.
ownedSolve : SummaryScope c ->
  Map Int Unit ->
  Map Int Unit ->
  Map Int (List Int) ->
  (Ref Authvar -> Bool) ->
  (Int -> Authority -> Authority) ->
  AuthSolve
ownedSolve scope rigid outward held internal widen =
  let owned =
    cell =>
      ownedFlexibleAuth scope rigid cell
        && not (M.has (authvarId cell) held)
        && not (M.has (authvarId cell) outward)
  AuthSolve {
    asOwned = owned,
    asFixed = cell => M.has (authvarId cell) rigid,
    asHeld = held,
    asDefaultable = cell => owned cell && internal cell,
    asOwed = _ => False,
    asWiden = widen,
  }

-- A universal is never outward: it is rigid in the scope that declared it,
-- which decides every obligation over it.
withoutRigid : Map Int Unit -> Map Int Unit -> Map Int Unit
withoutRigid rigid outward =
  M.foldWithKey
    (acc id _ => if M.has id rigid then acc else M.insert id () acc)
    M.empty
    outward

-- An authority this scope neither owns nor may decide: one from an enclosing
-- scope (created before this one opened, or at an older level, flexible or
-- a universal there), or one the closing group hands outward.  A residual
-- may mention it as it stands, as a scheme mentions its environment.
outsideAuth : SummaryScope c -> Map Int Unit -> Ref Authvar -> Bool
outsideAuth scope outward cell = match !cell
  AUnbound id level _ _ _ =>
    M.has id outward || level < scope.essLevel || id <= scope.essEffvarFloor
  ALink _ _ _ _ => False

-- Solve the scope's owned variables, keeping residual-eligible ones open.
-- Local variables go first, with every quantifiable one held back, so a local
-- choice between two quantified authorities (a callee's instantiated binder)
-- takes its least solution in terms of them; eligibility is then decided on
-- what remains, and a quantifiable variable that is not eligible is solved as
-- any owned variable is.  Solving those no joined bound reaches can leave another
-- eligible, so eligibility is decided again before a joined bound fixes any.  Returns
-- the eligible variables.
solveOwnedStaged : SummaryScope c ->
  Map Int Unit ->
  ScopeRoles ->
  (Int -> Authority -> Authority) ->
  Map Int (List Int)
solveOwnedStaged scope rigid roles widen =
  let quantifiable = roles.rlQuantified ()
  let outward = withoutRigid rigid roles.rlOutward
  let holding held =
    ownedSolve scope rigid outward held (internalAuth roles) widen
  let wanteds = reverseL scope.essAuthorities.value
  solveAuthorities (holding quantifiable) wanteds
  if M.isEmpty quantifiable then
    M.empty
  else
    let eligible = eligibleAuths scope rigid roles outward
    if solveUnjoined (holding eligible) wanteds then
      let stillEligible = eligibleAuths scope rigid roles outward
      solveAuthorities (holding stillEligible) wanteds
      stillEligible
    else
      eligible

-- The variables to keep for residuals (`residualEligible`), once those that bound each
-- other are linked: two members that hold them then hold one variable.
eligibleAuths : SummaryScope c ->
  Map Int Unit ->
  ScopeRoles ->
  Map Int Unit ->
  Map Int (List Int)
eligibleAuths scope rigid roles outward =
  linkCycles
    (cell =>
      ownedFlexibleAuth scope rigid cell
        && not (M.has (authvarId cell) outward))
    scope.essAuthorities.value
  residualEligible
    scope
    (roles.rlQuantified ())
    outward
    rigid
    (roles.rlMemberAuths ())
    scope.essAuthorities.value

-- The quantifiable variables whose obligations become residuals rather than
-- being solved, each with the members that keep them: those whose whole
-- constraint component (local variables linked by a shared obligation) is
-- quantified by each member that mentions any of it.  Every such member keeps the
-- component's residuals whole, so its scheme states each relation its variables
-- are under.  Authorities outside this scope are no part of a component: a
-- residual names them as they stand.  A component that also reaches a local
-- variable the group does not quantify is decided as before, and so is one some
-- member mentions only a part of, or mentions without quantifying (its scheme
-- would hold the variable with no relation), and so is one bounded below by a
-- domain's top, or on both sides by one constant (`pinnedAuths`): its variable has no
-- freedom left, and solving it is exact.
-- [quantifiable] and [mentions], each member's authorities, are read after the
-- first solve, which may have linked one member's variable to another's.
residualEligible : SummaryScope c ->
  Map Int (List Int) ->
  Map Int Unit ->
  Map Int Unit ->
  List (Map Int Unit) ->
  List (AuthWanted c) ->
  Map Int (List Int)
residualEligible _ quantifiable _ _ _ _
  | M.isEmpty quantifiable = M.empty
residualEligible scope quantifiable outward rigid mentions wanteds =
  let mentionedBy = membersMentioning mentions
  let cells =
    fold
      (acc w =>
        fold
          (m c => M.insert (authvarId c) c m)
          acc
          (authVars w.awLower ++ authVars w.awUpper))
      M.empty
      wanteds
  let forced =
    fold
      (acc w =>
        if authIsTop w.awLower then
          fold (m c => M.insert (authvarId c) () m) acc (authVars w.awUpper)
        else
          acc)
      (pinnedAuths wanteds)
      wanteds
  let outside =
    id => match M.get id cells
      Some c => outsideAuth scope outward c
      None => False
  -- an outside authority links nothing: two members may each owe a relation
  -- to one monomorphic cell, and each keeps its own residual over it
  let edges =
    fold
      (acc w => linkIds (filter (id => not (outside id)) (wantedVarIds w)) acc)
      M.empty
      wanteds
  -- every component is walked once, eligible or not
  snd
    (M.foldWithKey
      ((seen, acc) id _ =>
        if M.has id seen then
          (seen, acc)
        else
          let comp = componentOf edges [id] M.empty
          let seen2 = M.foldWithKey (m k _ => M.insert k () m) seen comp
          let ids = M.keys comp
          let members =
            componentKeepers quantifiable rigid outside forced mentionedBy ids
          (
            seen2,
            if isEmptyL members then
              acc
            else
              fold
                (m k => if outside k then m else M.insert k members m)
                acc
                ids,
          ))
      (M.empty, M.empty)
      edges)

-- The variables of [wanteds] that lie between a constant and itself.
pinnedAuths : List (AuthWanted c) -> Map Int Unit
pinnedAuths wanteds =
  let constant q = isEmptyL (authVars q)
  let sides = map (w => (authNorm w.awLower, authNorm w.awUpper)) wanteds
  let lowers =
    fold
      (acc side => match side
        (lower, AVar cell) if constant lower =>
          let known = optionOr [] (M.get (authvarId cell) acc)
          M.insert (authvarId cell) (lower :: known) acc
        _ => acc)
      M.empty
      sides
  let meets id upper = anyList (authSub upper) (optionOr [] (M.get id lowers))
  fold
    (acc side => match side
      (AVar cell, upper) if constant upper && meets (authvarId cell) upper =>
        M.insert (authvarId cell) () acc
      _ => acc)
    M.empty
    sides

wantedVarIds : AuthWanted c -> List Int
wantedVarIds w = map authvarId (authVars w.awLower ++ authVars w.awUpper)

-- Chain an obligation's variables together; a lone variable is its own
-- component.
linkIds : List Int -> Map Int (List Int) -> Map Int (List Int)
linkIds [] edges = edges
linkIds [a] edges = M.insert a (optionOr [] (M.get a edges)) edges
linkIds (a :: b :: rest) edges =
  let e1 = M.insert a (b :: optionOr [] (M.get a edges)) edges
  let e2 = M.insert b (a :: optionOr [] (M.get b e1)) e1
  linkIds (b :: rest) e2

componentOf : Map Int (List Int) -> List Int -> Map Int Unit -> Map Int Unit
componentOf _ [] seen = seen
componentOf edges (id :: rest) seen =
  if M.has id seen then
    componentOf edges rest seen
  else
    componentOf
      edges
      (optionOr [] (M.get id edges) ++ rest)
      (M.insert id () seen)

-- The members that mention a component's local variables, when each of them
-- quantifies every one, the rest lie outside the scope and none is forced to top;
-- otherwise none.
componentKeepers : Map Int (List Int) ->
  Map Int Unit ->
  (Int -> Bool) ->
  Map Int Unit ->
  Map Int (List Int) ->
  List Int ->
  List Int
componentKeepers quantifiable rigid outside forced mentionedBy ids =
  let locals = filter (id => not (outside id)) ids
  let isForced = anyList (id => M.has id forced) ids
  match locals
    _ :: _ if not isForced =>
      let keepers = mentioningMembers mentionedBy locals
      let quantifiedByAll =
        id =>
          not (M.has id rigid) && optionOr [] (M.get id quantifiable) == keepers
      if allList quantifiedByAll locals then keepers else []
    _ => []

-- Each authority with the index of every member that mentions it, ascending.
membersMentioning : List (Map Int Unit) -> Map Int (List Int)
membersMentioning mentions =
  foldRight
    ((index, auths) acc =>
      M.foldWithKey
        (m id _ => M.insert id (index :: optionOr [] (M.get id m)) m)
        acc
        auths)
    M.empty
    (indexed mentions)

-- The index of every member that mentions one of [ids], ascending.
mentioningMembers : Map Int (List Int) -> List Int -> List Int
mentioningMembers mentionedBy ids =
  let members = map (id => optionOr [] (M.get id mentionedBy)) ids
  match members
    [only] => only
    _ =>
      M.keys
        (fold
          (acc indices => fold (m index => M.insert index () m) acc indices)
          M.empty
          members)

-- The lower bounds an obligation states on owned variables: its whole lower side for an
-- upper side that is one owned variable.  Where the upper side is a join of one owned
-- variable and members that no solution changes, the variable's bound is what those
-- members leave uncovered, less any operand that itself mentions an unsolved variable.
-- Any other join has no least solution and states none; every obligation is decided
-- again once the variables are solved.
lowerBoundsOf : (Ref Authvar -> Bool) ->
  (Ref Authvar -> Bool) ->
  AuthWanted c ->
  List LowerBound
lowerBoundsOf owned fixed w = match authNorm w.awUpper
  AVar cell if owned cell => [
    LowerBound {
      lbCell = cell,
      lbLower = w.awLower,
      lbJoined = False,
    },
  ]
  AJoin ms =>
    let settled = m => allList fixed (authVars m)
    match filter (m => not (settled m)) ms
      [AVar cell] if owned cell =>
        map
          (lower => LowerBound {
            lbCell = cell,
            lbLower = lower,
            lbJoined = True,
          })
          (filter settled (beyondFor w (AJoin (filter settled ms))))
      _ => []
  _ => []

-- A lower bound of one variable; [lbJoined] when its upper side was a join.
data LowerBound = LowerBound {
  lbCell : Ref Authvar,
  lbLower : Authority,
  lbJoined : Bool,
}

-- What one solve of a set of obligations may do: solve the [asOwned] variables, give
-- the unbounded [asDefaultable] ones the empty authority, and rely on the [asFixed]
-- ones, which no solve changes.  [asHeld] are the variables a later solve decides.
-- [asOwed] are the variables the caller refuses when the solve leaves them unbound:
-- only a bound that determines something solves their class (`solveClass`).
data AuthSolve = AuthSolve {
  asOwned : Ref Authvar -> Bool,
  asFixed : Ref Authvar -> Bool,
  asHeld : Map Int (List Int),
  asDefaultable : Ref Authvar -> Bool,
  asOwed : Ref Authvar -> Bool,
  asWiden : Int -> Authority -> Authority,
}

-- A variable bounded below by a held one is solved from its unjoined bounds alone: the
-- rest of each joined bound is then an obligation on the held variable, which a scheme
-- can keep.  The variables no joined bound reaches are solved first, so a chain of them
-- reads through to a held one.
solveAuthorities : AuthSolve -> List (AuthWanted c) -> Unit
solveAuthorities solve wanteds =
  if solveUnjoined solve wanteds then
    let bounds = flatMap (lowerBoundsOf solve.asOwned solve.asFixed) wanteds
    let mentionsHeld b =
      not b.lbJoined
        && anyList
          (cell => M.has (authvarId cell) solve.asHeld)
          (authVars b.lbLower)
    let underHeld = boundedIds (filter mentionsHeld bounds)
    solveLowerBounds
      False
      solve
      wanteds
      (filter
        (b => not (b.lbJoined && M.has (authvarId b.lbCell) underHeld))
        bounds)

-- Solve the variables no joined bound reaches.  Whether any variable is left; until none
-- is, a variable without a bound may still be given one, so none takes the empty
-- authority.
solveUnjoined : AuthSolve -> List (AuthWanted c) -> Bool
solveUnjoined solve wanteds =
  let bounds = flatMap (lowerBoundsOf solve.asOwned solve.asFixed) wanteds
  let joined = boundedIds (filter (b => b.lbJoined) bounds)
  let pending = not (M.isEmpty joined)
  let unjoined cell = not (M.has (authvarId cell) joined)
  solveLowerBounds
    pending
    { solve | asOwned = cell => solve.asOwned cell && unjoined cell }
    wanteds
    (filter (b => unjoined b.lbCell) bounds)
  pending

boundedIds : List LowerBound -> Map Int Unit
boundedIds bounds =
  fold (acc b => M.insert (authvarId b.lbCell) () acc) M.empty bounds

-- [pending]: a later solve still gives bounds, so no variable takes the empty
-- authority in this one.  Which variables may take it at all is the same in
-- both (`solveClass` reads it).
solveLowerBounds : Bool ->
  AuthSolve ->
  List (AuthWanted c) ->
  List LowerBound ->
  Unit
solveLowerBounds pending solve wanteds bounds =
  let defaultNow = cell => not pending && solve.asDefaultable cell
  let lowers =
    fold
      (acc b =>
        let id = authvarId b.lbCell
        M.insert id (b.lbCell, b.lbLower :: lowersOf id acc) acc)
      M.empty
      bounds
  match M.keys lowers
    [] => bottomUnbounded defaultNow wanteds
    ids =>
      let names = map intToString ids
      let idOfName =
        fold (acc id => M.insert (intToString id) id acc) M.empty ids
      let edges =
        fold
          (acc id =>
            M.insert
              (intToString id)
              (map
                intToString
                (dependencies solve.asOwned lowers (snd (nodeOf id lowers))))
              acc)
          M.empty
          ids
      fold
        (_ members =>
          solveClass
            lowers
            idOfName
            solve.asOwed
            solve.asDefaultable
            solve.asWiden
            members)
        ()
        (tarjanSCCs names edges)
      bottomUnbounded defaultNow wanteds

-- An owned variable no obligation bounds below (it only ever appears on the
-- lower side, or every lower bound it had was itself unbounded) is still
-- unbound after its class is solved.  Its least solution is the empty
-- authority, which every bound admits; leaving it unbound would fail
-- `a <= "cfg/*"` for a value nothing ever supplies.  [defaultable] keeps
-- a variable a member's type mentions (`internalAuth`): a scheme may
-- quantify it, and each use supplies it.
bottomUnbounded : (Ref Authvar -> Bool) -> List (AuthWanted c) -> Unit
bottomUnbounded owned wanteds =
  fold
    (_ w =>
      fold
        (_ cell =>
          if isUnboundAuth cell && owned cell then linkAuthvar cell (AJoin []))
        ()
        (snd (authNormVars w.awLower) ++ snd (authNormVars w.awUpper)))
    ()
    wanteds

isUnboundAuth : Ref Authvar -> Bool
isUnboundAuth cell = match !cell
  AUnbound _ _ _ _ _ => True
  ALink _ _ _ _ => False

lowersOf : Int -> Map Int (Ref Authvar, List Authority) -> List Authority
lowersOf id m = match M.get id m
  Some (_, ls) => ls
  None => []

nodeOf : Int -> Map Int (Ref Authvar, List a) -> (Ref Authvar, List a)
nodeOf id m = optionOrPanic "missing authority equation vertex" (M.get id m)

dependencies : (Ref Authvar -> Bool) ->
  Map Int (Ref Authvar, List Authority) ->
  List Authority ->
  List Int
dependencies owned nodes ls =
  flatMap
    (q =>
      flatMap
        (cell =>
          if M.has (authvarId cell) nodes && owned cell then
            [authvarId cell]
          else
            [])
        (authVars q))
    ls

-- A class that holds an [owed] variable stands as that variable, and is not
-- solved by lower bounds that are all variables the solve is about to
-- default: their solution is the empty authority, and taking it would
-- default the class through them.  It stays unbound, as a class with no lower
-- bound does, and the caller refuses it.
solveClass : Map Int (Ref Authvar, List Authority) ->
  Map String Int ->
  (Ref Authvar -> Bool) ->
  (Ref Authvar -> Bool) ->
  (Int -> Authority -> Authority) ->
  List String ->
  Unit
solveClass nodes idOfName owed defaultable widen members =
  let ids = map (idOfVertex idOfName) members
  let cells = map (id => fst (nodeOf id nodes)) ids
  let held = filter owed cells
  match held ++ filter (cell => not (owed cell)) cells
    [] => ()
    rep :: rest =>
      if mixedOrders rep rest then
        topEach (rep :: rest)
      else
        linkCycle rep rest
        let all = flatMap (id => snd (nodeOf id nodes)) ids
        let kept =
          filter
            (q => not (isVar (authvarId rep) q))
            (authElements (authJoinAll all))
        let undetermined =
          isNonEmptyL held && allList (defaultedNext defaultable) kept
        if isNonEmptyL kept && not undetermined then
          linkAuthvar rep (widen (authvarLevel rep) (authJoinAll kept))

-- Whether [q] is the empty authority once `bottomUnbounded` has run, in this
-- solve or the one a pending solve leaves it to: a variable it empties, a
-- join of such, or a Product tuple with such an axis, since one empty axis
-- empties the tuple.
defaultedNext : (Ref Authvar -> Bool) -> Authority -> Bool
defaultedNext defaultable (AVar cell) = isUnboundAuth cell && defaultable cell
defaultedNext defaultable (AProduct axes) =
  anyList (axis => defaultedNext defaultable (snd axis)) axes
defaultedNext defaultable (AJoin (m :: ms)) =
  allList (defaultedNext defaultable) (m :: ms)
defaultedNext _ (AConst _ | AJoin []) = False

-- Variables bounded by each other are one variable: the others link to [rep].  Each
-- reads its solution, so it takes the level of the oldest, and it is pattern-ranging
-- when any is, since its solution is then the least pattern above the lower bounds
-- (`linkAuthvar`).
-- Variables of different orders or domains are never one authority
-- (EFFECTS-SEMANTICS §4.1), so a class that holds two has no solution in which
-- each variable stands for the others.  Every member takes its own domain's
-- top, which each lower bound lies within; an upper bound that is narrower
-- then fails where it is checked.
mixedOrders : Ref Authvar -> List (Ref Authvar) -> Bool
mixedOrders rep others =
  anyList
    (cell =>
      authOrder (AVar cell) /= authOrder (AVar rep)
        || domainsApart (authvarDomain rep) (authvarDomain cell))
    others

topEach : List (Ref Authvar) -> Unit
topEach cells =
  each (cell => linkAuthvar cell (authTop (authvarDomain cell))) cells

-- Variables bounded by each other are one variable: the others link to [rep].  Each
-- reads its solution, so it takes the level of the oldest, and it is pattern-ranging
-- when any is, since its solution is then the least pattern above the lower bounds
-- (`linkAuthvar`).
linkCycle : Ref Authvar -> List (Ref Authvar) -> Unit
linkCycle rep others =
  if mixedOrders rep others then
    topEach (rep :: others)
  else
    let oldest =
      fold (acc cell => min acc (authvarLevel cell)) (authvarLevel rep) others
    retainAuthAt M.empty oldest rep
    if anyList authvarIsPattern (rep :: others) then markAuthvarPattern rep
    each (cell => linkAuthvar cell (AVar rep)) others

-- Link the variables of [owned] that the unjoined bounds of [wanteds] make equal, and
-- solve none.
linkCycles : (Ref Authvar -> Bool) -> List (AuthWanted c) -> Unit
linkCycles owned wanteds =
  let cells =
    fold
      (acc w => match authNorm w.awUpper
        AVar cell if owned cell =>
          fold
            (m lower => match lower
              AVar other if owned other => insertBound cell other m
              _ => m)
            acc
            (authElements w.awLower)
        _ => acc)
      M.empty
      wanteds
  let edges =
    M.foldWithKey
      (acc id node =>
        M.insert
          (intToString id)
          (map (lower => intToString (authvarId lower)) (snd node))
          acc)
      M.empty
      cells
  let idOfName =
    M.foldWithKey (acc id _ => M.insert (intToString id) id acc) M.empty cells
  each
    (names => match map (n => fst (nodeOf (idOfVertex idOfName n) cells)) names
      rep :: others if isNonEmptyL others => linkCycle rep others
      _ => ())
    (tarjanSCCs (M.keys edges) edges)

-- [lower] among the lower bounds of [cell], itself a vertex.
insertBound : Ref Authvar ->
  Ref Authvar ->
  Map Int (Ref Authvar, List (Ref Authvar)) ->
  Map Int (Ref Authvar, List (Ref Authvar))
insertBound cell lower cells =
  let lowers = option [] snd (M.get (authvarId cell) cells)
  let bounded = M.insert (authvarId cell) (cell, lower :: lowers) cells
  if M.has (authvarId lower) bounded then
    bounded
  else
    M.insert (authvarId lower) (lower, []) bounded

idOfVertex : Map String Int -> String -> Int
idOfVertex idOfName name =
  optionOrPanic "missing authority vertex name" (M.get name idOfName)

isVar : Int -> Authority -> Bool
isVar id (AVar cell) = authvarId cell == id
isVar _ _ = False

-- Decide each obligation: proved; owed to an enclosing scope, when it
-- mentions a variable that scope owns, without the universals this scope's
-- close ends ([leaving], `withoutLeaving`); else a failure of this scope.
checkAuthorities : SummarySolver c ->
  SummaryScope c ->
  Map Int Unit ->
  Map Int Unit ->
  (Ref Authvar -> Bool) ->
  (Ref Authvar -> Bool) ->
  Map Int (List Int) ->
  (List (List Int, AuthWanted c), List (SummaryFailure c))
checkAuthorities solver scope rigid outward binder leaving eligible =
  let wanteds = reverseL scope.essAuthorities.value
  let keep = keptResidual (outsideAuth scope outward) eligible
  let kept = filterMap keep wanteds
  let decided = filter (w => isNone (keep w)) wanteds
  (
    distinctResiduals kept M.empty,
    decideAuthorities solver scope rigid outward binder leaving decided,
  )

-- [kept] with each relation once: every member of a recursive group can record one,
-- and a use of any of them owes it once.
distinctResiduals : List (List Int, AuthWanted c) ->
  Map String (List (AuthWanted c)) ->
  List (List Int, AuthWanted c)
distinctResiduals [] _ = []
distinctResiduals ((members, w) :: rest) seen =
  let key = "\{relationSideKey w.awLower}\t\{relationSideKey w.awUpper}"
  let alike = optionOr [] (M.get key seen)
  if anyList (sameRelation w) alike then
    distinctResiduals rest seen
  else
    (members, w) :: distinctResiduals rest (M.insert key (w :: alike) seen)

relationSideKey : Authority -> String
relationSideKey q =
  renderAuthorityWith (cell => "k\{intToString (authvarId cell)}") q

-- Whether two normalised obligations state one relation.
sameRelation : AuthWanted c -> AuthWanted c -> Bool
sameRelation a b =
  a.awExact == b.awExact
    && sameAuthority a.awLower b.awLower
    && sameAuthority a.awUpper b.awUpper

sameAuthority : Authority -> Authority -> Bool
sameAuthority p q = authSubN p q && authSubN q p

-- An unproven obligation over eligible variables, constants and authorities
-- outside this scope is kept, normalised, for the members that keep those
-- variables.
keptResidual : (Ref Authvar -> Bool) ->
  Map Int (List Int) ->
  AuthWanted c ->
  Option (List Int, AuthWanted c)
keptResidual outside eligible w =
  let (lo, lowerVars) = authNormVars w.awLower
  let (hi, upperVars) = authNormVars w.awUpper
  let cells = lowerVars ++ upperVars
  let isKept c = M.has (authvarId c) eligible || outside c
  match filterMap (c => M.get (authvarId c) eligible) cells
    members :: _ if not (proven w lo hi) && allList isKept cells =>
      let kept = AuthWanted {
        awLower = lo,
        awUpper = hi,
        awContext = w.awContext,
        awLabel = w.awLabel,
        awExact = w.awExact,
        awResidualOf = w.awResidualOf,
        awStated = w.awStated,
        awReadFrom = w.awReadFrom,
      }
      Some (members, kept)
    _ => None

decideAuthorities : SummarySolver c ->
  SummaryScope c ->
  Map Int Unit ->
  Map Int Unit ->
  (Ref Authvar -> Bool) ->
  (Ref Authvar -> Bool) ->
  List (AuthWanted c) ->
  List (SummaryFailure c)
decideAuthorities solver scope rigid outward binder leaves wanteds =
  distinctFailures
    (_ => "")
    (flatMap
      (w =>
        let (lo, lowerVars) = authNormVars w.awLower
        let (hi, upperVars) = authNormVars w.awUpper
        if proven w lo hi then
          []
        else
          let leaving = filter leaves (lowerVars ++ upperVars)
          let moved =
            if isEmptyL leaving then w else withoutLeaving leaving w lo hi
          let (outLo, outLowerVars) = authNormVars moved.awLower
          let (outHi, outUpperVars) = authNormVars moved.awUpper
          let cells = outLowerVars ++ outUpperVars
          -- an obligation moves out over an outward authority (the
          -- enclosing scope owns it once this group closes) or an outer
          -- variable, and never when it names a binder of this group that
          -- its schemes generalize: the binder means nothing outside the
          -- group, and the enclosing scope would solve it as a flexible
          -- variable
          let transferable =
            (anyList (c => M.has (authvarId c) outward) cells
                || anyList (outerFlexibleAuth scope rigid) cells)
              && not (anyList binder cells)
          if isNonEmptyL leaving && proven moved outLo outHi then
            []
          else if transferable then
            let owed = { moved | awLower = outLo }
            match solver.essStack.value
              _ :: parent :: _ =>
                parent.essAuthorities := owed :: parent.essAuthorities.value
              _ => solver.essRoot := owed :: solver.essRoot.value
            []
          else
            [unprovenFailure wanteds w lo hi])
      wanteds)

-- A universal this scope's close ends: rigid in it and not after it.
leavingScope : Map Int Unit -> ScopeRoles -> Ref Authvar -> Bool
leavingScope rigid roles cell = match (roles.rlRigidAfter, !cell)
  (Some after, AUnbound id _ _ _ _) => M.has id rigid && not (M.has id after)
  _ => False

-- [w] as it holds for every authority the [leaving] universals may stand for,
-- which is how the scope it moves out to must hold it: that scope does not
-- know them, and would solve one as a variable of its own.  The lower side
-- reads each at its domain's top and the upper side at the empty authority.
-- A member of the lower side the upper side already holds is left out first
-- (`p` of `a | p` within `p`), so a universal on both sides is not read twice.
withoutLeaving : List (Ref Authvar) ->
  AuthWanted c ->
  Authority ->
  Authority ->
  AuthWanted c
withoutLeaving leaving w lo hi =
  let ids = fold (acc cell => M.insert (authvarId cell) () acc) M.empty leaving
  let unheld = filter (m => not (proven w m hi)) (authElements lo)
  { w |
    awLower =
      readingAs (cell => authTop (authvarDomain cell)) ids (authJoinAll unheld),
    awUpper = readingAs (_ => AJoin []) ids hi,
    awStated = Some (optionOr (lo, w.awUpper) w.awStated),
  }

-- [q] with each variable of [ids] replaced by what [reading] gives it.
readingAs : (Ref Authvar -> Authority) -> Map Int Unit -> Authority -> Authority
readingAs reading ids q = go q
  where
    go term = match authNorm term
      AVar cell =>
        if M.has (authvarId cell) ids then reading cell else AVar cell
      AJoin ms => authJoinAll (map go ms)
      AProduct axes => authNorm (AProduct (map (a => (fst a, go (snd a))) axes))
      c@(AConst _) => c

-- One obligation, one report: the same `lower ⊑ upper` pair recorded from two
-- sites (an invariant index meeting a declared one, then the result flowing
-- into the same declaration) is one defect, reported where it was first
-- recorded.  The two halves of one index equality are one pair, unordered.
-- Two variables are one by identity, not by spelling: two signatures may each
-- name a `p`.  [site] tells apart the declarations whose obligations meet in
-- one list, as they do at the module root.
distinctFailures : (c -> String) ->
  List (SummaryFailure c) ->
  List (SummaryFailure c)
distinctFailures site failures = go failures M.empty
  where
    go [] _ = []
    go (f :: rest) seen = match f.esfAuthority
      Some (lo, hi) =>
        let a = relationSideKey lo
        let b = relationSideKey hi
        let pair =
          if not f.esfExact then
            "\{a}\t\{b}"
          else if a <= b then
            "=\{a}\t\{b}"
          else
            "=\{b}\t\{a}"
        let key = "\{site f.esfContext}\t\{pair}"
        if M.has key seen then
          go rest seen
        else
          f :: go rest (M.insert key () seen)
      None => f :: go rest seen

-- Once every binding of the module is inferred, the variables no binding
-- owned take their least solution over every use, and each obligation over
-- them is decided.  [exported] are the cells an exported monomorphic
-- binding's type holds: an importer's uses are not this module's, so such a
-- cell is solved from this module's lower bounds but never defaulted to the
-- empty authority; the caller refuses one left unsolved.  [site] names the
-- declaration an obligation was recorded in (`distinctFailures`).
export
closeRootAuthorities : SummarySolver c ->
  Map Int Unit ->
  Map Int Unit ->
  (Int -> Authority -> Authority) ->
  (c -> String) ->
  List (SummaryFailure c)
closeRootAuthorities solver rigid exported widen site =
  let wanteds = reverseL solver.essRoot.value
  let owned =
    cell =>
      not (M.has (authvarId cell) rigid || isClosedLevel (authvarLevel cell))
  solveAuthorities
    AuthSolve {
      asOwned = owned,
      asFixed = cell => M.has (authvarId cell) rigid,
      asHeld = M.empty,
      asDefaultable =
        cell => owned cell && not (M.has (authvarId cell) exported),
      asOwed = cell => M.has (authvarId cell) exported,
      asWiden = widen,
    }
    wanteds
  solver.essRoot := []
  distinctFailures
    site
    (flatMap
      (w =>
        let lo = authNorm w.awLower
        let hi = authNorm w.awUpper
        if proven w lo hi then [] else [unprovenFailure wanteds w lo hi])
      wanteds)

-- Whether [lo] is proven within [hi] for the obligation [w]: in its label's
-- order for a row's atom, and in both orders for a value, which a text bound
-- holds only when it holds it as a path too (`pathReadingUnmet`).  Each half
-- of an index equality is held as a value is: two text sets can cover each
-- other and differ in what they hold as paths.  The bound is read as it
-- stands solved, so one that was a variable when the obligation was recorded
-- is held the same way.
proven : AuthWanted c -> Authority -> Authority -> Bool
proven w lo hi =
  authSubN lo hi && (isSome w.awLabel || isNone (pathReadingUnmet lo hi))

-- What [w]'s lower side has beyond [bound], for a variable beside it to
-- cover: what the bound does not hold in the obligation's order (`proven`).
beyondFor : AuthWanted c -> Authority -> List Authority
beyondFor w bound = match w.awLabel
  Some _ => authBeyond w.awLower bound
  None => authBeyond w.awLower bound ++ authPathBeyond w.awLower bound

-- The failure of an obligation that is not `proven`.  One the text order admits
-- is reported against the bound as a path reads it, which is the reading it
-- fails; an index equality names the two indices as they are written.  [wanteds] are
-- the obligations solved with it.
unprovenFailure : List (AuthWanted c) ->
  AuthWanted c ->
  Authority ->
  Authority ->
  SummaryFailure c
unprovenFailure wanteds w lo hi = match w.awStated
  Some (statedLo, statedHi) =>
    let stated = { w | awUpper = statedHi, awStated = None }
    authorityFailure stated (authNorm statedLo) (authNorm statedHi)
  None => match (w.awLabel, w.awExact, pathReadingUnmet lo hi)
    (None, False, Some asPath) => authorityFailure w lo asPath
    _ =>
      let failure = authorityFailure w lo hi
      { failure | esfForeign = foreignLower wanteds w.awLower lo }

-- The constant of another order that [wanteds] put below the variable [lower], through
-- any variables between, where [lower] is solved as [solved], the whole domain.
foreignLower : List (AuthWanted c) -> Authority -> Authority -> Option Authority
foreignLower wanteds lower solved
  | authIsTop solved = go M.empty [lower]
  | otherwise = None
  where
    isForeign p = isSome (authOrder p) && authOrder p /= authOrder solved
    go _ [] = None
    go seen ((AVar cell) :: rest)
      | M.has (authvarId cell) seen = go seen rest
      | otherwise =
        let below =
          wanteds
            |> filter (w => isVar (authvarId cell) w.awUpper)
            |> flatMap (w => toList w.awReadFrom ++ [w.awLower])
        go (M.insert (authvarId cell) () seen) (below ++ rest)
    -- As recorded: a variable solved since is still walked through.
    go seen ((AJoin ms) :: rest) = go seen (ms ++ rest)
    go seen ((p@(AConst _ | AProduct _)) :: rest) =
      if isForeign p then Some p else go seen rest

-- [relations] less those the outermost scope leaves to the module root: each
-- names a flexible row made before the scope opened, or lowered below it, which
-- a later binding of the module can still bound.
withoutRootRows : SummarySolver c ->
  SummaryScope c ->
  Map Int Unit ->
  List (RowRelation c) ->
  List (RowRelation c)
withoutRootRows solver scope frozen relations = match solver.essStack.value
  _ :: _ :: _ => relations
  _ =>
    let isRoot =
      cell => outerLeaf scope cell && not (M.has (effvarId cell) frozen)
    let owedToRoot rel =
      summaryFreeRelation rel
        && anyList
          isRoot
          (snd (rowFlat rel.esrLower) ++ snd (rowFlat rel.esrUpper))
    match filter owedToRoot relations
      [] => relations
      owed =>
        solver.essRootRows :=
          fold (acc rel => rel :: acc) solver.essRootRows.value owed
        solver.essRootChoices :=
          M.foldWithKey
            (acc id cell => if isRoot cell then M.insert id cell acc else acc)
            solver.essRootChoices.value
            scope.essExistentials.value
        filter (rel => not (owedToRoot rel)) relations

-- [cells] with every authority the obligations of the closing scope join to one of them
-- through authorities [owned] holds of.
export
relatedAuths : SummarySolver c ->
  Map Int (Ref Authvar) ->
  (Ref Authvar -> Bool) ->
  Map Int (Ref Authvar)
relatedAuths solver cells owned =
  let joined =
    map
      (w => filter owned (authVars w.awLower ++ authVars w.awUpper))
      (currentScope solver).essAuthorities.value
  let edges =
    fold (acc group => linkIds (map authvarId group) acc) M.empty joined
  let reached = componentOf edges (M.keys cells) M.empty
  fold
    (acc cell =>
      if M.has (authvarId cell) reached then
        M.insert (authvarId cell) cell acc
      else
        acc)
    cells
    (flatMap identity joined)

-- The rows and the authorities of the closing scope that its relations bound from below
-- by one [declaredRow] or [declaredAuth] holds of, by id.
export
aboveDeclared : SummarySolver c ->
  (Ref Effvar -> Bool) ->
  (Ref Authvar -> Bool) ->
  (Map Int Unit, Map Int Unit)
aboveDeclared solver declaredRow declaredAuth =
  let scope = currentScope solver
  let rows =
    map
        (rel => (snd (rowFlat rel.esrLower), snd (rowFlat rel.esrUpper)))
        scope.essRelations.value
      ++ map
        (node =>
          (flatMap (snd << rowFlat) node.esnLowers.value, [node.esnCell]))
        (M.values scope.essNodes.value)
  let auths =
    map
      (w => (authVars w.awLower, authVars w.awUpper))
      scope.essAuthorities.value
  (idsAbove effvarId declaredRow rows, idsAbove authvarId declaredAuth auths)

-- The ids above a variable [starts] holds of, along [bounds]: each the variables of a
-- lower side and those of its upper side.  A variable on both sides bounds nothing.
idsAbove : (v -> Int) -> (v -> Bool) -> List (List v, List v) -> Map Int Unit
idsAbove idOf starts bounds =
  let flows (lower, upper) =
    let covered = map idOf upper
    filter (v => not (anyList (== idOf v) covered)) lower
  let above acc (bound@(_, upper)) =
    fold
      (m v =>
        M.insert (idOf v) (map idOf upper ++ optionOr [] (M.get (idOf v) m)) m)
      acc
      (flows bound)
  let edges = fold above M.empty bounds
  let first =
    flatMap
      (bound =>
        if anyList starts (flows bound) then map idOf (snd bound) else [])
      bounds
  componentOf edges first M.empty

-- One term that bounds a variable from below, by the kind of the variable: neither kind is
-- a failure.
-- lint-disable-next-line rule-clone-type
public export data IndexBound = RowBound EffRow | AuthBound Authority

-- What the relations of the closing scope say of its rows and authorities, by id: the
-- terms below each that is the whole upper side of an inclusion, and those a relation
-- names above in any other way, or equates.
export
indexBounds : SummarySolver c -> (Map Int (List IndexBound), Map Int Unit)
indexBounds solver =
  let scope = currentScope solver
  let holding ids held = fold (acc id => M.insert id () acc) held ids
  let bounding id bound bounds =
    M.insert id (bound :: optionOr [] (M.get id bounds)) bounds
  let rowIds row =
    let (atoms, cells) = rowFlat row
    map effvarId cells ++ flatMap (map authvarId << authVars << atomAuth) atoms
  let addRow (bounds, held) rel = match rowFlat rel.esrUpper
    ([], [cell]) if not rel.esrExact =>
      (bounding (effvarId cell) (RowBound rel.esrLower) bounds, held)
    _ =>
      let below = if rel.esrExact then rowIds rel.esrLower else []
      (bounds, holding (rowIds rel.esrUpper ++ below) held)
  let addAuth (bounds, held) w = match authNorm w.awUpper
    AVar cell if not w.awExact =>
      (bounding (authvarId cell) (AuthBound w.awLower) bounds, held)
    upper =>
      let below = if w.awExact then authVars w.awLower else []
      (bounds, holding (map authvarId (authVars upper ++ below)) held)
  fold
    addAuth
    (fold addRow (M.empty, M.empty) scope.essRelations.value)
    scope.essAuthorities.value

-- [cells], which goals the closing scope leaves undecided name, become choices of the
-- enclosing scope, or of the root.
export
leaveChoices : SummarySolver c -> Map Int (Ref Effvar) -> Unit
leaveChoices solver cells = match solver.essStack.value
  _ :: parent :: _ =>
    parent.essExistentials := M.union cells parent.essExistentials.value
  _ => solver.essRootChoices := M.union cells solver.essRootChoices.value

-- Once every body of the module is inferred, each row no binding owned takes its
-- least solution over all of them, the pure row when nothing bounds it below, and
-- the relations over such rows are decided.  None is left open, so no importer
-- widens a row a function of this module was judged against.  [owned] are the rows
-- that module-level types hold unquantified.  Any other leaf is a variable some
-- declaration quantifies: it means nothing outside that declaration, so it enters
-- no solution, and the relation that needs it there fails.  [widen] gives an atom
-- whose authority names such a variable the whole domain.
export
closeRootRows : SummarySolver c ->
  (Unit -> Map Int Unit) ->
  (Atom -> Atom) ->
  (Bool -> List Atom -> List Atom -> List Atom) ->
  (List (Ref Effvar) -> Ref Effvar) ->
  List (SummaryFailure c)
closeRootRows solver owned widen escape makeJoin =
  let choices = solver.essRootChoices.value
  match solver.essRootRows.value
    [] if M.isEmpty choices => []
    recorded =>
      let relations = reverseL recorded
      let known = owned ()
      solver.essRootRows := []
      solver.essRootChoices := M.empty
      -- What a goal decided here made of a choice is as much the root's as the choice.
      let chosen = leafSet (snd (rowFlatMembers [] (M.values choices)))
      let isRoot =
        cell => match !cell
          EUnbound id level =>
            M.has id known || M.has id chosen && not (isClosedLevel level)
          _ => False
      let nodes =
        fold
          (acc cell => M.insert (effvarId cell) (newWorkNode cell) acc)
          M.empty
          (filter
            isRoot
            (snd (rowFlatMembers [] (M.values choices))
              ++ flatMap
                (rel =>
                  snd (rowFlat rel.esrLower) ++ snd (rowFlat rel.esrUpper))
                relations))
      solveEquations
        0
        nodes
        []
        (map (rootBound isRoot widen makeJoin) relations)
        M.empty
        escape
        makeJoin
        (_ => panic "a module-level row has no borrowed residual")
        (_ atom => atom)
      map
        relationFailure
        (filter (rel => not (relationProven escape rel)) relations)

-- [rel] as a bound a module-level row can take: its lower row less every leaf
-- [isRoot] does not hold of, its atoms widened (`closeRootRows`).
rootBound : (Ref Effvar -> Bool) ->
  (Atom -> Atom) ->
  (List (Ref Effvar) -> Ref Effvar) ->
  RowRelation c ->
  RowRelation c
rootBound isRoot widen makeJoin rel =
  let (atoms, cells) = rowFlat rel.esrLower
  { rel |
    esrLower = rowOfCells makeJoin (map widen atoms) (filter isRoot cells),
  }

relationFailure : RowRelation c -> SummaryFailure c
relationFailure rel = SummaryFailure {
  esfLower = rel.esrLower,
  esfUpper = rel.esrUpper,
  esfExact = rel.esrExact,
  esfContext = rel.esrContext,
  esfAuthority = None,
  esfWrittenUpper = None,
  esfLabel = None,
  esfResidualOf = None,
  esfForeign = None,
}

authorityFailure : AuthWanted c -> Authority -> Authority -> SummaryFailure c
authorityFailure w lo hi = SummaryFailure {
  esfLower = EffRow [] None,
  esfUpper = EffRow [] None,
  esfExact = w.awExact,
  esfContext = w.awContext,
  esfAuthority = Some (lo, hi),
  esfWrittenUpper = Some w.awUpper,
  esfLabel = w.awLabel,
  esfResidualOf = w.awResidualOf,
  esfForeign = None,
}

-- A flexible leaf created before this scope opened, or at an enclosing level,
-- belongs to an enclosing scope: an outer allowance, an outer instantiation
-- choice or a signature root. This scope can neither solve it nor diagnose a
-- relation over it.
outerLeaf : SummaryScope c -> Ref Effvar -> Bool
outerLeaf scope cell = match !cell
  EUnbound id level => level < scope.essLevel || id <= scope.essEffvarFloor
  _ => False

-- Every outer flexible leaf reachable from a pending relation. A relation over
-- such a leaf is the owner's to prove: it moves outward with its connected
-- component before anything here is solved, whether the leaf is one of this
-- scope's own escaped allowances or a variable the enclosing scope handed in.
-- Validating it here would report an unprovable relation that the owner can
-- still solve (an outer allowance bounded above by a closed slot takes that
-- slot as its least solution), or default a choice that is not ours.
outerRelationLeaves : SummaryScope c -> List (RowRelation c) -> Map Int Unit
outerRelationLeaves scope relations =
  fold
    (acc rel =>
      outerLeavesInto
        scope
        (snd (rowFlat rel.esrUpper))
        (outerLeavesInto scope (snd (rowFlat rel.esrLower)) acc))
    M.empty
    relations

outerLeavesInto : SummaryScope c ->
  List (Ref Effvar) ->
  Map Int Unit ->
  Map Int Unit
outerLeavesInto scope cells acc =
  fold
    (ids cell =>
      if outerLeaf scope cell then M.insert (effvarId cell) () ids else ids)
    acc
    cells

-- Moving one obligation also moves its flexible endpoints. Follow the connected
-- constraint component before solving anything locally, so a sibling bound on
-- a newly-outward endpoint cannot be diagnosed or defaulted in the child.
data TransferWork = TransferWork {
  etwRows : Map Int (Map Int Unit),
  etwUsers : Map Int (List Int),
  etwSelected : Ref (Map Int Unit),
  etwSeen : Ref (Map Int Unit),
}

relationRoots : RowRelation c -> Map Int Unit
relationRoots rel =
  leafSetGo (snd (rowFlat rel.esrUpper)) (leafSet (snd (rowFlat rel.esrLower)))

indexTransferRelations : List (RowRelation c) ->
  Int ->
  Map Int (Map Int Unit) ->
  Map Int (List Int) ->
  TransferWork
indexTransferRelations [] _ rows users = TransferWork {
  etwRows = rows,
  etwUsers = users,
  etwSelected = Ref M.empty,
  etwSeen = Ref M.empty,
}
indexTransferRelations (rel :: rest) id rows users =
  let roots = relationRoots rel
  let users2 =
    M.foldWithKey
      (acc root _ => M.insert root (id :: optionOr [] (M.get root acc)) acc)
      users
      roots
  indexTransferRelations rest (id + 1) (M.insert id roots rows) users2

selectTransferRows : TransferWork -> List Int -> Unit
selectTransferRows _ [] = ()
selectTransferRows work (root :: rest) =
  if M.has root work.etwSeen.value then
    selectTransferRows work rest
  else
    work.etwSeen := M.insert root () work.etwSeen.value
    let next =
      fold
        (pending id =>
          if M.has id work.etwSelected.value then
            pending
          else
            work.etwSelected := M.insert id () work.etwSelected.value
            M.foldWithKey
              (acc key _ => key :: acc)
              pending
              (optionOr M.empty (M.get id work.etwRows)))
        rest
        (optionOr [] (M.get root work.etwUsers))
    selectTransferRows work next

transferAllowanceRelations : SummarySolver c ->
  (Int -> RowRelation c -> RowRelation c) ->
  Map Int Unit ->
  List (RowRelation c) ->
  List (RowRelation c)
transferAllowanceRelations solver publish outward relations =
  match solver.essStack.value
    scope :: parent :: _ =>
      if M.isEmpty outward then
        relations
      else
        let work = indexTransferRelations relations 0 M.empty M.empty
        selectTransferRows work (M.keys outward)
        partitionTransferred
          scope
          parent
          publish
          work.etwSelected.value
          0
          relations
    _ => relations

partitionTransferred : SummaryScope c ->
  SummaryScope c ->
  (Int -> RowRelation c -> RowRelation c) ->
  Map Int Unit ->
  Int ->
  List (RowRelation c) ->
  List (RowRelation c)
partitionTransferred scope parent publish selected id0 xs0 = go id0 xs0
  where
    go _ [] = []
    go id (rel :: rest) =
      if M.has id selected then
        handOutward scope parent publish rel
        go (id + 1) rest
      else
        rel :: go (id + 1) rest

-- A relation leaves [scope] with the inference choices it names: [parent]
-- solves those, since a choice nothing registers there is never solved.  A
-- tail [scope] merely observed stays a leaf.
handOutward : SummaryScope c ->
  SummaryScope c ->
  (Int -> RowRelation c -> RowRelation c) ->
  RowRelation c ->
  Unit
handOutward scope parent publish rel =
  M.foldWithKey
    (_ id _ => match M.get id scope.essExistentials.value
      Some cell =>
        parent.essExistentials := M.insert id cell parent.essExistentials.value
      None => ())
    ()
    (relationRoots rel)
  parent.essRelations :=
    publish parent.essLevel rel :: parent.essRelations.value

-- The relation as the scope at [level] may hold it.  The closing scope's scheme
-- can quantify nothing the relation names, so its flexible rows and authorities
-- are kept at [level].  An authority a pattern opened in the closing scope
-- means nothing outside it, and the binding's row reads it as the whole domain,
-- which would loosen a bound that names it: an upper atom at one is dropped,
-- once the lower atoms the upper row covers are discharged.  So is an upper atom
-- at any authority of the closing scope when the row has a flexible tail of that
-- scope: the tail admits what the atom did, and the scheme may quantify it.
publishedRelation : SummaryScope c ->
  Map Int Unit ->
  Map Int Unit ->
  (Bool -> List Atom -> List Atom -> List Atom) ->
  (List (Ref Effvar) -> Ref Effvar) ->
  Int ->
  RowRelation c ->
  RowRelation c
publishedRelation scope protected rigidAuths escape makeJoin level rel =
  let (lowerAtoms, lowerCells) = rowFlat rel.esrLower
  let (upperAtoms, upperCells) = rowFlat rel.esrUpper
  let hasOwnTail =
    anyList
      (cell =>
        M.has (effvarId cell) scope.essExistentials.value
          && not (M.has (effvarId cell) protected))
      upperCells
  let dropped =
    atom =>
      anyList
        (cell =>
          authvarId cell > scope.essEffvarFloor
            && (hasOwnTail || M.has (authvarId cell) rigidAuths))
        (authVars (atomAuth atom))
  let (lower, upper) =
    if anyList dropped upperAtoms then
      (
        rowOfCells
          makeJoin
          (escape rel.esrExact lowerAtoms upperAtoms)
          lowerCells,
        rowOfCells
          makeJoin
          (filter (atom => not (dropped atom)) upperAtoms)
          upperCells,
      )
    else
      (rel.esrLower, rel.esrUpper)
  retainRowAt rigidAuths level lower
  retainRowAt rigidAuths level upper
  RowRelation {
    esrLower = lower,
    esrUpper = upper,
    esrExact = rel.esrExact,
    esrContext = rel.esrContext,
    esrProtected = protected,
  }

-- Transfer before solving: only original inference choices carry this role,
-- never external leaves introduced by a solution's borrowed residual.
transferAllowances : SummarySolver c -> List (Ref Effvar) -> Unit
transferAllowances solver cells = match solver.essStack.value
  _ :: parent :: _ =>
    fold
      (_ cell => match !cell
        EUnbound id level =>
          if level <= parent.essLevel then
            parent.essExistentials :=
              M.insert id cell parent.essExistentials.value
            parent.essAllowances := M.insert id cell parent.essAllowances.value
        _ => ())
      ()
      cells
  _ => ()

-- A member that stays monomorphic keeps the open rows of its type as it
-- leaves the scope, and no scheme quantifies them.  The inference choices
-- among them (the row of a callee instantiated in `let f = map g`) are then
-- the enclosing scope's, as the choices of its own instantiations are: it
-- solves each from what bounds it there, and one that nothing bounds takes the
-- empty row.  Only a registered choice moves; a tail the scope merely observed
-- stays a leaf.
transferOutwardChoices : SummarySolver c -> Map Int Unit -> Unit
transferOutwardChoices solver outward = match solver.essStack.value
  scope :: parent :: _ =>
    M.foldWithKey
      (_ id cell =>
        if M.has id outward then
          parent.essExistentials :=
            M.insert id cell parent.essExistentials.value)
      ()
      scope.essExistentials.value
  _ => ()

summaryFreeRelation : RowRelation c -> Bool
summaryFreeRelation rel =
  not (rowHasSummary rel.esrLower || rowHasSummary rel.esrUpper)

solveEquations : Int ->
  Map Int WorkNode ->
  List SummaryNode ->
  List (RowRelation c) ->
  Map Int Unit ->
  (Bool -> List Atom -> List Atom -> List Atom) ->
  (List (Ref Effvar) -> Ref Effvar) ->
  (Int -> Ref Effvar) ->
  (Int -> Atom -> Atom) ->
  Unit
solveEquations owner nodes summaries relations borrowed escape makeJoin makeResidual held =
  let work = SolveWork {
    eswNodes = nodes,
    eswQueue = Ref [],
    eswQueued = Ref M.empty,
    eswOrdinaryTargets = Ref M.empty,
    eswExactTargets = Ref M.empty,
    eswEscape = escape,
    eswHeld = held,
  }
  addBodyEquations work summaries
  addRelationEquations work relations
  M.foldWithKey
    (_ id node => seedBorrowedResidual work borrowed makeResidual id node)
    ()
    nodes
  drainWork work
  linkSolutions owner makeJoin (M.values nodes)

-- An input allowance may include more than its demonstrated lower bound.
-- Seed one external residual before propagation, so cyclic/sibling constraints
-- see the same slack. Exact index equations do not admit that extra freedom.
seedBorrowedResidual : SolveWork ->
  Map Int Unit ->
  (Int -> Ref Effvar) ->
  Int ->
  WorkNode ->
  Unit
seedBorrowedResidual work borrowed makeResidual id node =
  if M.has id borrowed
    && M.has id work.eswOrdinaryTargets.value
    && not (M.has id work.eswExactTargets.value) then
    let residual = makeResidual (inclusionLevel node.ewnCell)
    grow work id [] (M.insert (effvarId residual) residual M.empty)

-- [protected] with the rows that one of [relations] protects.
protectedBy : Map Int Unit -> List (RowRelation c) -> Map Int Unit
protectedBy protected relations =
  fold
    (acc rel =>
      M.foldWithKey (roots id _ => M.insert id () roots) acc rel.esrProtected)
    protected
    relations

-- Makes one of the rows that the open scope's inclusions run round a cycle, as its close
-- will, so that a reader before the close sees them as one.
export
joinInclusionCycles : SummarySolver c -> Map Int Unit -> Unit
joinInclusionCycles solver protected =
  let scope = currentScope solver
  let relations = scope.essRelations.value
  let _ =
    collapseInclusionCycles
      scope
      (protectedBy protected relations)
      M.empty
      relations
  ()

-- Mutual reachability of unfiltered singleton inclusions proves equality.
-- Collapse precisely those classes before least solving; an unconstrained
-- retained class must remain a polymorphic variable, not be defaulted to pure.
-- Filtered joins and body summaries are equations, not equality-class edges.
collapseInclusionCycles : SummaryScope c ->
  Map Int Unit ->
  Map Int Unit ->
  List (RowRelation c) ->
  Map Int Unit
collapseInclusionCycles scope rigid retained relations =
  let pairs = flatMap (singletonInclusion scope rigid) relations
  match pairs
    [] => retained
    _ =>
      let cells =
        fold
          (acc (a, b) => M.insert (effvarId a) a (M.insert (effvarId b) b acc))
          M.empty
          pairs
      -- Allocate each string key once for the existing SCC service. Edges
      -- reuse those keys; the hot row/worklist maps remain integer-keyed.
      let names = M.mapWithKey (id _ => intToString id) cells
      let byName =
        M.foldWithKey
          (acc id cell => M.insert (inclusionName names id) cell acc)
          M.empty
          cells
      let edges =
        fold
          (acc (a, b) =>
            let from = inclusionName names (effvarId a)
            let to = inclusionName names (effvarId b)
            M.insert from (to :: optionOr [] (M.get from acc)) acc)
          M.empty
          pairs
      fold
        (collapseInclusionClass byName)
        retained
        (tarjanSCCs (M.values names) edges)

singletonInclusion : SummaryScope c ->
  Map Int Unit ->
  RowRelation c ->
  List (Ref Effvar, Ref Effvar)
singletonInclusion scope rigid rel = match (
  rowFlat rel.esrLower,
  rowFlat rel.esrUpper,
)
  (([], [a]), ([], [b])) =>
    if eligibleUpper scope rigid a && eligibleUpper scope rigid b then
      [(a, b)]
    else
      []
  _ => []

inclusionName : Map Int String -> Int -> String
inclusionName names id =
  optionOrPanic "missing inclusion graph name" (M.get id names)

inclusionCell : Map String (Ref Effvar) -> String -> Ref Effvar
inclusionCell cells name =
  optionOrPanic "missing inclusion graph cell" (M.get name cells)

inclusionLevel : Ref Effvar -> Int
inclusionLevel cell = match !cell
  EUnbound _ level => level
  _ => panic "non-flexible inclusion graph vertex"

collapseInclusionClass : Map String (Ref Effvar) ->
  Map Int Unit ->
  List String ->
  Map Int Unit
collapseInclusionClass _ retained [] = retained
collapseInclusionClass _ retained [_] = retained
collapseInclusionClass cells retained (first :: rest) =
  let members = map (inclusionCell cells) (first :: rest)
  let initial = inclusionCell cells first
  let (representative, level, keep) =
    fold
      ((best, level, keep) cell =>
        let retainedCell = M.has (effvarId cell) retained
        (
          if retainedCell && not keep then cell else best,
          min level (inclusionLevel cell),
          keep || retainedCell,
        ))
      (initial, inclusionLevel initial, M.has (effvarId initial) retained)
      members
  let id = effvarId representative
  representative := EUnbound id level
  fold
    (_ cell =>
      if effvarId cell /= id then
        linkRow cell (EffRow [] (Some representative)))
    ()
    members
  if keep then M.insert id () retained else retained

-- Reflexivity and known widening impose no lower bound on an unknown tail.
-- In particular, pure <= e must not turn an observable e into a pure row.
relationProven : (Bool -> List Atom -> List Atom -> List Atom) ->
  RowRelation c ->
  Bool
relationProven escape rel =
  let (lowerAtoms, lowerCells) = rowFlat rel.esrLower
  let (upperAtoms, upperCells) = rowFlat rel.esrUpper
  isEmptyL (escape rel.esrExact lowerAtoms upperAtoms)
    && not (missingLeaves lowerCells (leafSet upperCells))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "renderAuthorityWith" false) (mem "Authority" true) (mem "Authvar" true) (mem "authvarId" false) (mem "authvarLevel" false) (mem "isClosedLevel" false) (mem "authBeyond" false) (mem "authNorm" false) (mem "authNormVars" false) (mem "authSub" false) (mem "authSubN" false) (mem "authVars" false) (mem "authJoinAll" false) (mem "linkAuthvar" false) (mem "authIsTop" false) (mem "authSplit" false) (mem "authvarIsPattern" false) (mem "markAuthvarPattern" false) (mem "authOrder" false) (mem "authTop" false) (mem "authvarDomain" false) (mem "domainsApart" false) (mem "pathReadingUnmet" false) (mem "authPathBeyond" false) (mem "authUnknownTextVars" false) (mem "authUnheldTexts" false) (mem "authvarBinder" false) (mem "AuthBinder" true) (mem "authElements" false) (mem "authHasVars" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" true) (mem "atomsUnion" false) (mem "atomsDiff" false) (mem "atomKey" false) (mem "atomAuth" false) (mem "findAtom" false) (mem "EffRow" true) (mem "Effvar" true) (mem "effvarId" false) (mem "rowFlat" false) (mem "rowFlatMembers" false) (mem "rowHasSummary" false) (mem "linkRow" false) (mem "solveSummaryCell" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "isNonEmptyL" false) (mem "isEmptyL" false) (mem "anyList" false) (mem "allList" false))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DUse false (UseGroup ("list") ((mem "indexed" false))))
(DData Abstract "SummarySolver" ("c") ((variant "SummarySolver" (ConNamed (field "essStack" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "SummaryScope") (TyVar "c"))))) (field "essRoot" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c"))))) (field "essRootRows" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))))) (field "essRootChoices" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar")))))))) ())
(DData Private "SummaryScope" ("c") ((variant "SummaryScope" (ConNamed (field "essOwner" (TyCon "Int")) (field "essEffvarFloor" (TyCon "Int")) (field "essLevel" (TyCon "Int")) (field "essNodes" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "SummaryNode")))) (field "essExistentials" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar"))))) (field "essAllowances" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar"))))) (field "essRelations" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))))) (field "essAuthorities" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c")))))))) ())
(DData Public "AuthWanted" ("c") ((variant "AuthWanted" (ConNamed (field "awLower" (TyCon "Authority")) (field "awUpper" (TyCon "Authority")) (field "awContext" (TyVar "c")) (field "awLabel" (TyApp (TyCon "Option") (TyCon "String"))) (field "awExact" (TyCon "Bool")) (field "awResidualOf" (TyApp (TyCon "Option") (TyCon "String"))) (field "awStated" (TyApp (TyCon "Option") (TyTuple (TyCon "Authority") (TyCon "Authority")))) (field "awReadFrom" (TyApp (TyCon "Option") (TyCon "Authority")))))) ())
(DData Private "SummaryNode" () ((variant "SummaryNode" (ConNamed (field "esnCell" (TyApp (TyCon "Ref") (TyCon "Effvar"))) (field "esnLowers" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "EffRow"))))))) ())
(DData Private "RowRelation" ("c") ((variant "RowRelation" (ConNamed (field "esrLower" (TyCon "EffRow")) (field "esrUpper" (TyCon "EffRow")) (field "esrExact" (TyCon "Bool")) (field "esrContext" (TyVar "c")) (field "esrProtected" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))) ())
(DData Public "SummaryFailure" ("c") ((variant "SummaryFailure" (ConNamed (field "esfLower" (TyCon "EffRow")) (field "esfUpper" (TyCon "EffRow")) (field "esfExact" (TyCon "Bool")) (field "esfContext" (TyVar "c")) (field "esfAuthority" (TyApp (TyCon "Option") (TyTuple (TyCon "Authority") (TyCon "Authority")))) (field "esfWrittenUpper" (TyApp (TyCon "Option") (TyCon "Authority"))) (field "esfLabel" (TyApp (TyCon "Option") (TyCon "String"))) (field "esfResidualOf" (TyApp (TyCon "Option") (TyCon "String"))) (field "esfForeign" (TyApp (TyCon "Option") (TyCon "Authority")))))) ())
(DData Public "ScopeRoles" () ((variant "ScopeRoles" (ConNamed (field "rlQuantified" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))) (field "rlOutward" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "rlOutwardRows" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "rlTyped" (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "rlBindsMembers" (TyCon "Bool")) (field "rlMemberAuths" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))) (field "rlRigidAfter" (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "rlCarriedRows" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar"))))))) ())
(DTypeSig true "noScopeRoles" (TyCon "ScopeRoles"))
(DFunDef false "noScopeRoles" () (ERecordCreate "ScopeRoles" ((fa "rlQuantified" (ELam (PWild) (EVar "M.empty"))) (fa "rlOutward" (EVar "M.empty")) (fa "rlOutwardRows" (EVar "M.empty")) (fa "rlTyped" (EVar "None")) (fa "rlBindsMembers" (EVar "False")) (fa "rlMemberAuths" (ELam (PWild) (EListLit))) (fa "rlRigidAfter" (EVar "None")) (fa "rlCarriedRows" (EVar "M.empty")))))
(DTypeSig true "valueScopeRoles" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyCon "ScopeRoles")))
(DFunDef false "valueScopeRoles" ((PVar "typed")) (ERecordUpdate (EVar "noScopeRoles") ((fa "rlTyped" (EApp (EVar "Some") (EVar "typed"))))))
(DTypeSig false "internalAuth" (TyFun (TyCon "ScopeRoles") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool"))))
(DFunDef false "internalAuth" ((PVar "roles") (PVar "cell")) (EMatch (EFieldAccess (EVar "roles") "rlTyped") (arm (PCon "Some" (PVar "typed")) () (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "typed")))) (arm (PCon "None") () (EVar "False"))))
(DData Public "ScopeOutcome" ("c") ((variant "ScopeOutcome" (ConNamed (field "esoFailures" (TyApp (TyCon "List") (TyApp (TyCon "SummaryFailure") (TyVar "c")))) (field "esoResiduals" (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "AuthWanted") (TyVar "c"))))) (field "esoWidened" (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c")))) (field "esoUnheld" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "AuthWanted") (TyVar "c")))))))) ())
(DTypeSig true "newSolver" (TyFun (TyCon "Unit") (TyApp (TyCon "SummarySolver") (TyVar "c"))))
(DFunDef false "newSolver" (PWild) (ERecordCreate "SummarySolver" ((fa "essStack" (EApp (EVar "Ref") (EListLit))) (fa "essRoot" (EApp (EVar "Ref") (EListLit))) (fa "essRootRows" (EApp (EVar "Ref") (EListLit))) (fa "essRootChoices" (EApp (EVar "Ref") (EVar "M.empty"))))))
(DTypeSig true "hasSummaryScope" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyCon "Bool")))
(DFunDef false "hasSummaryScope" ((PVar "solver")) (EApp (EVar "isNonEmptyL") (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value")))
(DTypeSig true "authoritiesSettled" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyCon "Bool")))
(DFunDef false "authoritiesSettled" ((PVar "solver")) (EBinOp "&&" (EApp (EVar "isEmptyL") (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value")) (EApp (EVar "isEmptyL") (EFieldAccess (EFieldAccess (EVar "solver") "essRoot") "value"))))
(DTypeSig true "owesRootRows" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyCon "Bool")))
(DFunDef false "owesRootRows" ((PVar "solver")) (EApp (EVar "isNonEmptyL") (EFieldAccess (EFieldAccess (EVar "solver") "essRootRows") "value")))
(DTypeSig true "openSummaryScope" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "openSummaryScope" ((PVar "solver") (PVar "owner") (PVar "level")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "solver") "essStack")) (EBinOp "::" (ERecordCreate "SummaryScope" ((fa "essOwner" (EVar "owner")) (fa "essEffvarFloor" (EVar "owner")) (fa "essLevel" (EVar "level")) (fa "essNodes" (EApp (EVar "Ref") (EVar "M.empty"))) (fa "essExistentials" (EApp (EVar "Ref") (EVar "M.empty"))) (fa "essAllowances" (EApp (EVar "Ref") (EVar "M.empty"))) (fa "essRelations" (EApp (EVar "Ref") (EListLit))) (fa "essAuthorities" (EApp (EVar "Ref") (EListLit))))) (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value"))))
(DTypeSig false "currentScope" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyApp (TyCon "SummaryScope") (TyVar "c"))))
(DFunDef false "currentScope" ((PVar "solver")) (EMatch (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value") (arm (PCons (PVar "scope") PWild) () (EVar "scope")) (arm (PList) () (EApp (EVar "panic") (ELit (LString "effect summary outside an inference scope"))))))
(DTypeSig true "newSummary" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyCon "Int") (TyCon "EffRow"))))
(DFunDef false "newSummary" ((PVar "solver") (PVar "id")) (EBlock (DoLet false false (PVar "scope") (EApp (EVar "currentScope") (EVar "solver"))) (DoLet false false (PVar "cell") (EApp (EVar "Ref") (EApp (EApp (EApp (EVar "ESummary") (EVar "id")) (EFieldAccess (EVar "scope") "essLevel")) (EFieldAccess (EVar "scope") "essOwner")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "scope") "essNodes")) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (ERecordCreate "SummaryNode" ((fa "esnCell" (EVar "cell")) (fa "esnLowers" (EApp (EVar "Ref") (EListLit)))))) (EFieldAccess (EFieldAccess (EVar "scope") "essNodes") "value")))) (DoExpr (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "cell"))))))
(DTypeSig true "registerExistential" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Unit"))))
(DFunDef false "registerExistential" ((PVar "solver") (PVar "cell")) (EMatch (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value") (arm (PCons (PVar "scope") PWild) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "scope") "essExistentials")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "cell")) (EFieldAccess (EFieldAccess (EVar "scope") "essExistentials") "value")))) (arm (PList) () (ELit LUnit))))
(DTypeSig true "registerValueAllowance" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Unit"))))
(DFunDef false "registerValueAllowance" ((PVar "solver") (PVar "cell")) (EMatch (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value") (arm (PCons (PVar "scope") PWild) () (EBlock (DoExpr (EApp (EApp (EVar "registerExistential") (EVar "solver")) (EVar "cell"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "scope") "essAllowances")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "cell")) (EFieldAccess (EFieldAccess (EVar "scope") "essAllowances") "value")))))) (arm (PList) () (ELit LUnit))))
(DTypeSig true "recordBodyLower" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "recordBodyLower" ((PVar "solver") (PCon "EffRow" (PList) (PCon "Some" (PVar "cell"))) (PVar "lower")) (EBlock (DoLet false false (PVar "scope") (EApp (EVar "currentScope") (EVar "solver"))) (DoExpr (EMatch (EApp (EApp (EVar "M.get") (EApp (EVar "effvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EVar "scope") "essNodes") "value")) (arm (PCon "Some" (PVar "node")) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "node") "esnLowers")) (EBinOp "::" (EVar "lower") (EFieldAccess (EFieldAccess (EVar "node") "esnLowers") "value")))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "body lower bound assigned outside its summary owner"))))))))
(DFunDef false "recordBodyLower" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "body lower bound requires a summary slot"))))
(DTypeSig true "recordRelation" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyCon "Bool") (TyFun (TyVar "c") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit")))))))
(DFunDef false "recordRelation" ((PVar "solver") (PVar "exact") (PVar "context") (PVar "lower") (PVar "upper")) (EBlock (DoLet false false (PVar "scope") (EApp (EVar "currentScope") (EVar "solver"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "scope") "essRelations")) (EBinOp "::" (ERecordCreate "RowRelation" ((fa "esrLower" (EVar "lower")) (fa "esrUpper" (EVar "upper")) (fa "esrExact" (EVar "exact")) (fa "esrContext" (EVar "context")) (fa "esrProtected" (EVar "M.empty")))) (EFieldAccess (EFieldAccess (EVar "scope") "essRelations") "value"))))))
(DTypeSig true "recordAuthorityAt" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyFun (TyCon "Bool") (TyFun (TyVar "c") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit"))))))))))
(DFunDef false "recordAuthorityAt" ((PVar "solver") (PVar "label") (PVar "origin") (PVar "reading") (PVar "exact") (PVar "context") (PVar "lower") (PVar "upper")) (EBlock (DoLet false false (PVar "scope") (EApp (EVar "currentScope") (EVar "solver"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "scope") "essAuthorities")) (EBinOp "::" (ERecordCreate "AuthWanted" ((fa "awLower" (EVar "lower")) (fa "awUpper" (EVar "upper")) (fa "awContext" (EVar "context")) (fa "awLabel" (EVar "label")) (fa "awExact" (EVar "exact")) (fa "awResidualOf" (EVar "origin")) (fa "awStated" (EVar "None")) (fa "awReadFrom" (EVar "reading")))) (EFieldAccess (EFieldAccess (EVar "scope") "essAuthorities") "value"))))))
(DTypeSig true "authorityLowers" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyApp (TyCon "List") (TyCon "Authority")))))
(DFunDef false "authorityLowers" ((PVar "solver") (PVar "cell")) (EMatch (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value") (arm (PCons (PVar "scope") PWild) () (EApp (EApp (EVar "map") (ELam ((PVar "w")) (EFieldAccess (EVar "w") "awLower"))) (EApp (EApp (EVar "filter") (ELam ((PVar "w")) (EApp (EApp (EVar "isVar") (EApp (EVar "authvarId") (EVar "cell"))) (EApp (EVar "authNorm") (EFieldAccess (EVar "w") "awUpper"))))) (EFieldAccess (EFieldAccess (EVar "scope") "essAuthorities") "value")))) (arm (PList) () (EListLit))))
(DTypeSig true "coversAnotherRow" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Bool"))))
(DFunDef false "coversAnotherRow" ((PVar "solver") (PVar "cell")) (EMatch (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value") (arm (PCons (PVar "scope") PWild) () (EApp (EApp (EVar "anyList") (ELam ((PVar "rel")) (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "rel") "esrExact")) (EApp (EApp (EVar "anyList") (ELam ((PVar "upper")) (EBinOp "==" (EApp (EVar "effvarId") (EVar "upper")) (EApp (EVar "effvarId") (EVar "cell"))))) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrUpper"))))))) (EFieldAccess (EFieldAccess (EVar "scope") "essRelations") "value"))) (arm (PList) () (EVar "False"))))
(DData Private "SolveEdge" () ((variant "SolveEdge" (ConNamed (field "eseTarget" (TyCon "Int")) (field "eseCoverAtoms" (TyApp (TyCon "List") (TyCon "Atom"))) (field "eseCoverLeaves" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "eseExact" (TyCon "Bool"))))) ())
(DData Private "WorkNode" () ((variant "WorkNode" (ConNamed (field "ewnCell" (TyApp (TyCon "Ref") (TyCon "Effvar"))) (field "ewnAtoms" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Atom")))) (field "ewnLeaves" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar"))))) (field "ewnPendingAtoms" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Atom")))) (field "ewnPendingLeaves" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar"))))) (field "ewnEdges" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "SolveEdge"))))))) ())
(DData Private "SolveWork" () ((variant "SolveWork" (ConNamed (field "eswNodes" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "WorkNode"))) (field "eswQueue" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int")))) (field "eswQueued" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "eswOrdinaryTargets" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "eswExactTargets" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "eswEscape" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom")))))) (field "eswHeld" (TyFun (TyCon "Int") (TyFun (TyCon "Atom") (TyCon "Atom"))))))) ())
(DTypeSig false "newWorkNode" (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "WorkNode")))
(DFunDef false "newWorkNode" ((PVar "cell")) (ERecordCreate "WorkNode" ((fa "ewnCell" (EVar "cell")) (fa "ewnAtoms" (EApp (EVar "Ref") (EListLit))) (fa "ewnLeaves" (EApp (EVar "Ref") (EVar "M.empty"))) (fa "ewnPendingAtoms" (EApp (EVar "Ref") (EListLit))) (fa "ewnPendingLeaves" (EApp (EVar "Ref") (EVar "M.empty"))) (fa "ewnEdges" (EApp (EVar "Ref") (EListLit))))))
(DTypeSig false "eligibleUpper" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Bool")))))
(DFunDef false "eligibleUpper" ((PVar "scope") (PVar "protected") (PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "EUnbound" (PVar "id") (PVar "level")) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "level") (EFieldAccess (EVar "scope") "essLevel")) (EApp (EVar "not") (EApp (EVar "isClosedLevel") (EVar "level")))) (EBinOp ">" (EVar "id") (EFieldAccess (EVar "scope") "essEffvarFloor"))) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "protected"))))) (arm (PCon "ESummary" PWild PWild PWild) () (EVar "False")) (arm PWild () (EVar "False"))))
(DTypeSig false "relationNodes" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "WorkNode")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "WorkNode")))))))
(DFunDef false "relationNodes" ((PVar "scope") (PVar "protected") (PVar "xs0") (PVar "nodes0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "nodes")) (EVar "nodes")) (clause ((PCons (PVar "rel") (PVar "rest")) (PVar "nodes")) (EBlock (DoLet false false (PVar "candidates") (EApp (EApp (EVar "filter") (EApp (EApp (EVar "eligibleUpper") (EVar "scope")) (EVar "protected"))) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrUpper"))))) (DoLet false false (PVar "nodes2") (EMatch (EVar "candidates") (arm (PList (PVar "cell")) () (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "EUnbound" (PVar "id") PWild) () (EIf (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "nodes")) (EVar "nodes") (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (EApp (EVar "newWorkNode") (EVar "cell"))) (EVar "nodes")))) (arm PWild () (EVar "nodes")))) (arm PWild () (EVar "nodes")))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EVar "nodes2"))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "nodes0"))))
(DTypeSig false "enqueue" (TyFun (TyCon "SolveWork") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "enqueue" ((PVar "work") (PVar "id")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "id")) (EFieldAccess (EFieldAccess (EVar "work") "eswQueued") "value"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "work") "eswQueued")) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (ELit LUnit)) (EFieldAccess (EFieldAccess (EVar "work") "eswQueued") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "work") "eswQueue")) (EBinOp "::" (EVar "id") (EFieldAccess (EFieldAccess (EVar "work") "eswQueue") "value"))))) (ELit LUnit)))
(DTypeSig false "grow" (TyFun (TyCon "SolveWork") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyCon "Unit"))))))
(DFunDef false "grow" ((PVar "work") (PVar "id") (PVar "atoms") (PVar "leaves")) (EMatch (EApp (EApp (EVar "M.get") (EVar "id")) (EFieldAccess (EVar "work") "eswNodes")) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "missing effect equation vertex")))) (arm (PCon "Some" (PVar "node")) () (EBlock (DoLet false false (PVar "held") (EMatch (EUnOp "!" (EFieldAccess (EVar "node") "ewnCell")) (arm (PCon "EUnbound" PWild (PVar "level")) () (EApp (EApp (EVar "map") (EApp (EFieldAccess (EVar "work") "eswHeld") (EVar "level"))) (EVar "atoms"))) (arm PWild () (EVar "atoms")))) (DoLet false false (PVar "newAtoms") (EApp (EApp (EVar "atomsDiff") (EVar "held")) (EFieldAccess (EFieldAccess (EVar "node") "ewnAtoms") "value"))) (DoLet false false (PVar "newLeaves") (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "acc") (PVar "key") (PVar "cell")) (EIf (EApp (EApp (EVar "M.has") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "node") "ewnLeaves") "value")) (EVar "acc") (EApp (EApp (EApp (EVar "M.insert") (EVar "key")) (EVar "cell")) (EVar "acc"))))) (EVar "M.empty")) (EVar "leaves"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "newAtoms")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "node") "ewnAtoms")) (EApp (EApp (EVar "atomsUnion") (EFieldAccess (EFieldAccess (EVar "node") "ewnAtoms") "value")) (EVar "newAtoms")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "node") "ewnPendingAtoms")) (EApp (EApp (EVar "atomsUnion") (EFieldAccess (EFieldAccess (EVar "node") "ewnPendingAtoms") "value")) (EVar "newAtoms"))))) (ELit LUnit))) (DoLet false false (PVar "changedLeaves") (EApp (EVar "not") (EApp (EVar "M.isEmpty") (EVar "newLeaves")))) (DoExpr (EIf (EVar "changedLeaves") (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "node") "ewnLeaves")) (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "acc") (PVar "key") (PVar "cell")) (EApp (EApp (EApp (EVar "M.insert") (EVar "key")) (EVar "cell")) (EVar "acc")))) (EFieldAccess (EFieldAccess (EVar "node") "ewnLeaves") "value")) (EVar "newLeaves")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "node") "ewnPendingLeaves")) (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "acc") (PVar "key") (PVar "cell")) (EApp (EApp (EApp (EVar "M.insert") (EVar "key")) (EVar "cell")) (EVar "acc")))) (EFieldAccess (EFieldAccess (EVar "node") "ewnPendingLeaves") "value")) (EVar "newLeaves"))))) (ELit LUnit))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "newAtoms")) (EVar "changedLeaves")) (EApp (EApp (EVar "enqueue") (EVar "work")) (EVar "id")) (ELit LUnit)))))))
(DTypeSig false "addEquation" (TyFun (TyCon "SolveWork") (TyFun (TyCon "Int") (TyFun (TyCon "EffRow") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "Bool") (TyCon "Unit"))))))))
(DFunDef false "addEquation" ((PVar "work") (PVar "target") (PVar "rhs") (PVar "coverAtoms") (PVar "coverLeaves") (PVar "exact")) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "cells")) (EApp (EVar "rowFlat") (EVar "rhs"))) (DoLet false false (PVar "leaves") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "addEdges") (EVar "work")) (EVar "target")) (EVar "cells")) (EVar "coverAtoms")) (EVar "coverLeaves")) (EVar "exact")) (EVar "M.empty"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "grow") (EVar "work")) (EVar "target")) (EApp (EApp (EApp (EFieldAccess (EVar "work") "eswEscape") (EVar "exact")) (EVar "atoms")) (EVar "coverAtoms"))) (EVar "leaves")))))
(DTypeSig false "addEdges" (TyFun (TyCon "SolveWork") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar")))))))))))
(DFunDef false "addEdges" ((PVar "work") (PVar "target") (PVar "xs0") (PVar "coverAtoms") (PVar "coverLeaves") (PVar "exact") (PVar "leaves0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "leaves")) (EVar "leaves")) (clause ((PCons (PVar "cell") (PVar "rest")) (PVar "leaves")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "effvarId") (EVar "cell"))) (DoLet false false (PVar "leaves2") (EIf (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "coverLeaves")) (EVar "leaves") (EMatch (EApp (EApp (EVar "M.get") (EVar "id")) (EFieldAccess (EVar "work") "eswNodes")) (arm (PCon "Some" (PVar "node")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "node") "ewnEdges")) (EBinOp "::" (ERecordCreate "SolveEdge" ((fa "eseTarget" (EVar "target")) (fa "eseCoverAtoms" (EVar "coverAtoms")) (fa "eseCoverLeaves" (EVar "coverLeaves")) (fa "eseExact" (EVar "exact")))) (EFieldAccess (EFieldAccess (EVar "node") "ewnEdges") "value")))) (DoExpr (EVar "leaves")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (EVar "cell")) (EVar "leaves")))))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EVar "leaves2"))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "leaves0"))))
(DTypeSig false "addBodyEquations" (TyFun (TyCon "SolveWork") (TyFun (TyApp (TyCon "List") (TyCon "SummaryNode")) (TyCon "Unit"))))
(DFunDef false "addBodyEquations" ((PVar "work") (PVar "nodes")) (EApp (EApp (EVar "each") (ELam ((PVar "node")) (EApp (EApp (EApp (EVar "addLowers") (EVar "work")) (EApp (EVar "effvarId") (EFieldAccess (EVar "node") "esnCell"))) (EFieldAccess (EFieldAccess (EVar "node") "esnLowers") "value")))) (EVar "nodes")))
(DTypeSig false "addLowers" (TyFun (TyCon "SolveWork") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyCon "Unit")))))
(DFunDef false "addLowers" ((PVar "work") (PVar "id") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "row") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "addEquation") (EVar "work")) (EVar "id")) (EVar "row")) (EListLit)) (EVar "M.empty")) (EVar "False"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "leafSet" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "leafSet" ((PVar "cells")) (EApp (EApp (EVar "leafSetGo") (EVar "cells")) (EVar "M.empty")))
(DTypeSig false "leafSetGo" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "leafSetGo" ((PVar "cells") (PVar "acc")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "ids") (PVar "cell")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "effvarId") (EVar "cell"))) (ELit LUnit)) (EVar "ids")))) (EVar "acc")) (EVar "cells")))
(DTypeSig false "addRelationEquations" (TyFun (TyCon "SolveWork") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))) (TyCon "Unit"))))
(DFunDef false "addRelationEquations" (PWild (PList)) (ELit LUnit))
(DFunDef false "addRelationEquations" ((PVar "work") (PCons (PVar "rel") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "upperAtoms") (PVar "upperCells")) (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrUpper"))) (DoLet false false (PVar "vertices") (EApp (EApp (EVar "filter") (ELam ((PVar "cell")) (EApp (EApp (EVar "M.has") (EApp (EVar "effvarId") (EVar "cell"))) (EFieldAccess (EVar "work") "eswNodes")))) (EVar "upperCells"))) (DoExpr (EMatch (EVar "vertices") (arm (PList (PVar "cell")) () (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "EUnbound" (PVar "id") PWild) () (EBlock (DoLet false false (PVar "fixed") (EApp (EApp (EVar "filter") (ELam ((PVar "c")) (EBinOp "/=" (EApp (EVar "effvarId") (EVar "c")) (EVar "id")))) (EVar "upperCells"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "addEquation") (EVar "work")) (EVar "id")) (EFieldAccess (EVar "rel") "esrLower")) (EVar "upperAtoms")) (EApp (EVar "leafSet") (EVar "fixed"))) (EFieldAccess (EVar "rel") "esrExact"))) (DoExpr (EIf (EFieldAccess (EVar "rel") "esrExact") (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "work") "eswExactTargets")) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (ELit LUnit)) (EFieldAccess (EFieldAccess (EVar "work") "eswExactTargets") "value"))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "work") "eswOrdinaryTargets")) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (ELit LUnit)) (EFieldAccess (EFieldAccess (EVar "work") "eswOrdinaryTargets") "value"))))))) (arm PWild () (ELit LUnit)))) (arm PWild () (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "addRelationEquations") (EVar "work")) (EVar "rest")))))
(DTypeSig false "drainWork" (TyFun (TyCon "SolveWork") (TyCon "Unit")))
(DFunDef false "drainWork" ((PVar "work")) (EMatch (EFieldAccess (EFieldAccess (EVar "work") "eswQueue") "value") (arm (PList) () (ELit LUnit)) (arm (PCons (PVar "id") (PVar "rest")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "work") "eswQueue")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "work") "eswQueued")) (EApp (EApp (EVar "M.delete") (EVar "id")) (EFieldAccess (EFieldAccess (EVar "work") "eswQueued") "value")))) (DoExpr (EMatch (EApp (EApp (EVar "M.get") (EVar "id")) (EFieldAccess (EVar "work") "eswNodes")) (arm (PCon "Some" (PVar "node")) () (EBlock (DoLet false false (PVar "atoms") (EFieldAccess (EFieldAccess (EVar "node") "ewnPendingAtoms") "value")) (DoLet false false (PVar "leaves") (EFieldAccess (EFieldAccess (EVar "node") "ewnPendingLeaves") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "node") "ewnPendingAtoms")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "node") "ewnPendingLeaves")) (EVar "M.empty"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "propagate") (EVar "work")) (EVar "atoms")) (EVar "leaves")) (EFieldAccess (EFieldAccess (EVar "node") "ewnEdges") "value"))))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "missing queued effect equation")))))) (DoExpr (EApp (EVar "drainWork") (EVar "work")))))))
(DTypeSig false "propagate" (TyFun (TyCon "SolveWork") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyApp (TyCon "List") (TyCon "SolveEdge")) (TyCon "Unit"))))))
(DFunDef false "propagate" ((PVar "work") (PVar "atoms") (PVar "delta") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "edge") (PVar "rest"))) (EBlock (DoLet false false (PVar "leaves") (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "acc") (PVar "id") (PVar "cell")) (EIf (EApp (EApp (EVar "M.has") (EVar "id")) (EFieldAccess (EVar "edge") "eseCoverLeaves")) (EVar "acc") (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (EVar "cell")) (EVar "acc"))))) (EVar "M.empty")) (EVar "delta"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "grow") (EVar "work")) (EFieldAccess (EVar "edge") "eseTarget")) (EApp (EApp (EApp (EFieldAccess (EVar "work") "eswEscape") (EFieldAccess (EVar "edge") "eseExact")) (EVar "atoms")) (EFieldAccess (EVar "edge") "eseCoverAtoms"))) (EVar "leaves"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "linkSolutions" (TyFun (TyCon "Int") (TyFun (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyApp (TyCon "List") (TyCon "WorkNode")) (TyCon "Unit")))))
(DFunDef false "linkSolutions" ((PVar "owner") (PVar "makeJoin") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "node") (PVar "rest"))) (EBlock (DoLet false false (PVar "row") (EApp (EApp (EApp (EVar "rowOfCells") (EVar "makeJoin")) (EFieldAccess (EFieldAccess (EVar "node") "ewnAtoms") "value")) (EApp (EVar "M.values") (EFieldAccess (EFieldAccess (EVar "node") "ewnLeaves") "value")))) (DoExpr (EMatch (EUnOp "!" (EFieldAccess (EVar "node") "ewnCell")) (arm (PCon "ESummary" PWild PWild PWild) () (EApp (EApp (EApp (EVar "solveSummaryCell") (EVar "owner")) (EFieldAccess (EVar "node") "ewnCell")) (EVar "row"))) (arm PWild () (EApp (EApp (EVar "linkRow") (EFieldAccess (EVar "node") "ewnCell")) (EVar "row"))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "rowOfCells" (TyFun (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyCon "EffRow")))))
(DFunDef false "rowOfCells" (PWild (PVar "atoms") (PList)) (EApp (EApp (EVar "EffRow") (EVar "atoms")) (EVar "None")))
(DFunDef false "rowOfCells" (PWild (PVar "atoms") (PList (PVar "cell"))) (EApp (EApp (EVar "EffRow") (EVar "atoms")) (EApp (EVar "Some") (EVar "cell"))))
(DFunDef false "rowOfCells" ((PVar "makeJoin") (PVar "atoms") (PVar "cells")) (EApp (EApp (EVar "EffRow") (EVar "atoms")) (EApp (EVar "Some") (EApp (EVar "makeJoin") (EVar "cells")))))
(DTypeSig false "missingLeaves" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyCon "Bool"))))
(DFunDef false "missingLeaves" ((PVar "cells") (PVar "upper")) (EApp (EApp (EVar "anyList") (ELam ((PVar "cell")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "upper"))))) (EVar "cells")))
(DTypeSig false "ownersToProve" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))) (TyFun (TyApp (TyCon "RowRelation") (TyVar "c")) (TyCon "Bool"))))))
(DFunDef false "ownersToProve" ((PVar "scope") (PVar "frozen") (PVar "escape") (PVar "rel")) (EBlock (DoLet false false (PTuple (PVar "lowerAtoms") (PVar "lowerCells")) (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrLower"))) (DoLet false false (PTuple (PVar "upperAtoms") (PVar "upperCells")) (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrUpper"))) (DoLet false true (PVar "owners") (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EApp (EVar "outerLeaf") (EVar "scope")) (EVar "cell")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "frozen")))))) (DoExpr (EBinOp "||" (EApp (EApp (EVar "anyList") (EVar "owners")) (EVar "upperCells")) (EBinOp "&&" (EApp (EApp (EVar "anyList") (EVar "owners")) (EVar "lowerCells")) (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EVar "escape") (EFieldAccess (EVar "rel") "esrExact")) (EVar "lowerAtoms")) (EVar "upperAtoms"))))))))
(DTypeSig false "validateRelations" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "RowRelation") (TyVar "c")) (TyApp (TyCon "RowRelation") (TyVar "c")))) (TyFun (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))) (TyApp (TyCon "List") (TyApp (TyCon "SummaryFailure") (TyVar "c")))))))))
(DFunDef false "validateRelations" ((PVar "solver") (PVar "frozen") (PVar "publish") (PVar "escape") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "rel") (PVar "rest"))) (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "rowHasSummary") (EFieldAccess (EVar "rel") "esrLower")) (EApp (EVar "rowHasSummary") (EFieldAccess (EVar "rel") "esrUpper"))) (EBinOp "&&" (EVar "hasParent") (EApp (EApp (EApp (EApp (EVar "ownersToProve") (EApp (EVar "currentScope") (EVar "solver"))) (EVar "frozen")) (EVar "escape")) (EVar "rel")))) (EMatch (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value") (arm (PCons (PVar "scope") (PCons (PVar "parent") PWild)) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "handOutward") (EVar "scope")) (EVar "parent")) (EVar "publish")) (EVar "rel"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))) (arm PWild () (EBinOp "::" (ERecordCreate "SummaryFailure" ((fa "esfLower" (EFieldAccess (EVar "rel") "esrLower")) (fa "esfUpper" (EFieldAccess (EVar "rel") "esrUpper")) (fa "esfExact" (EFieldAccess (EVar "rel") "esrExact")) (fa "esfContext" (EFieldAccess (EVar "rel") "esrContext")) (fa "esfAuthority" (EVar "None")) (fa "esfWrittenUpper" (EVar "None")) (fa "esfLabel" (EVar "None")) (fa "esfResidualOf" (EVar "None")) (fa "esfForeign" (EVar "None")))) (EApp (EVar "go") (EVar "rest"))))) (EBlock (DoLet false false (PTuple (PVar "lowerAtoms") (PVar "lowerCells")) (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrLower"))) (DoLet false false (PTuple (PVar "upperAtoms") (PVar "upperCells")) (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrUpper"))) (DoLet false false (PVar "failures") (EApp (EVar "go") (EVar "rest"))) (DoLet false false (PVar "escaping") (EApp (EApp (EApp (EApp (EApp (EVar "authorityEscapes") (EApp (EVar "currentScope") (EVar "solver"))) (EFieldAccess (EVar "rel") "esrContext")) (EFieldAccess (EVar "rel") "esrExact")) (EVar "upperAtoms")) (EApp (EApp (EApp (EVar "escape") (EFieldAccess (EVar "rel") "esrExact")) (EVar "lowerAtoms")) (EVar "upperAtoms")))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "escaping")) (EApp (EApp (EVar "missingLeaves") (EVar "lowerCells")) (EApp (EVar "leafSet") (EVar "upperCells")))) (EBinOp "::" (ERecordCreate "SummaryFailure" ((fa "esfLower" (EFieldAccess (EVar "rel") "esrLower")) (fa "esfUpper" (EFieldAccess (EVar "rel") "esrUpper")) (fa "esfExact" (EFieldAccess (EVar "rel") "esrExact")) (fa "esfContext" (EFieldAccess (EVar "rel") "esrContext")) (fa "esfAuthority" (EVar "None")) (fa "esfWrittenUpper" (EVar "None")) (fa "esfLabel" (EApp (EApp (EApp (EApp (EApp (EVar "firstEscapingKey") (EVar "escaping")) (EVar "lowerAtoms")) (EVar "upperAtoms")) (EVar "escape")) (EFieldAccess (EVar "rel") "esrExact"))) (fa "esfResidualOf" (EVar "None")) (fa "esfForeign" (EVar "None")))) (EVar "failures")) (EVar "failures"))))))) (lgb "hasParent" (clause () (EMatch (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value") (arm (PCons PWild (PCons PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "firstEscapingKey" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))) (TyFun (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "firstEscapingKey" ((PCons (PVar "x") PWild) PWild PWild PWild PWild) (EApp (EVar "Some") (EApp (EVar "atomKey") (EVar "x"))))
(DFunDef false "firstEscapingKey" ((PList) (PVar "lowerAtoms") (PVar "upperAtoms") (PVar "escape") (PVar "exact")) (EMatch (EApp (EApp (EApp (EVar "escape") (EVar "exact")) (EVar "lowerAtoms")) (EVar "upperAtoms")) (arm (PCons (PVar "x") PWild) () (EApp (EVar "Some") (EApp (EVar "atomKey") (EVar "x")))) (arm (PList) () (EVar "None"))))
(DTypeSig false "authorityEscapes" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyVar "c") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))))))
(DFunDef false "authorityEscapes" ((PVar "scope") (PVar "context") (PVar "exact") (PVar "upper") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "x") (PVar "rest"))) (EBlock (DoLet false false (PVar "others") (EApp (EVar "go") (EVar "rest"))) (DoExpr (EMatch (EApp (EApp (EVar "findAtom") (EApp (EVar "atomKey") (EVar "x"))) (EVar "upper")) (arm (PCon "Some" (PVar "y")) () (EIf (EBinOp "||" (EApp (EVar "authHasVars") (EApp (EVar "atomAuth") (EVar "x"))) (EApp (EVar "authHasVars") (EApp (EVar "atomAuth") (EVar "y")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "scope") "essAuthorities")) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "pair")) (ERecordCreate "AuthWanted" ((fa "awLower" (EApp (EVar "fst") (EVar "pair"))) (fa "awUpper" (EApp (EVar "snd") (EVar "pair"))) (fa "awContext" (EVar "context")) (fa "awLabel" (EApp (EVar "Some") (EApp (EVar "atomKey") (EVar "x")))) (fa "awExact" (EVar "exact")) (fa "awResidualOf" (EVar "None")) (fa "awStated" (EVar "None")) (fa "awReadFrom" (EVar "None")))))) (EApp (EApp (EVar "authSplit") (EApp (EVar "atomAuth") (EVar "x"))) (EApp (EVar "atomAuth") (EVar "y")))) (EFieldAccess (EFieldAccess (EVar "scope") "essAuthorities") "value")))) (DoExpr (EVar "others"))) (EBinOp "::" (EVar "x") (EVar "others")))) (arm (PCon "None") () (EBinOp "::" (EVar "x") (EVar "others"))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "retainRowAt" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "Int") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "retainRowAt" ((PVar "rigid") (PVar "level") (PVar "row")) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "cells")) (EApp (EVar "rowFlat") (EVar "row"))) (DoExpr (EApp (EApp (EVar "retainLeavesAt") (EVar "level")) (EVar "cells"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "cell")) (EApp (EApp (EApp (EVar "retainAuthAt") (EVar "rigid")) (EVar "level")) (EVar "cell")))) (ELit LUnit)) (EApp (EApp (EVar "flatMap") (ELam ((PVar "atom")) (EApp (EVar "authVars") (EApp (EVar "atomAuth") (EVar "atom"))))) (EVar "atoms"))))))
(DTypeSig false "retainAuthAt" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Unit")))))
(DFunDef false "retainAuthAt" ((PVar "rigid") (PVar "level") (PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") (PVar "old") (PVar "top") (PVar "pat") (PVar "name")) ((GBool (EBinOp "&&" (EBinOp ">" (EVar "old") (EVar "level")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "rigid")))))) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EApp (EApp (EApp (EVar "AUnbound") (EVar "id")) (EVar "level")) (EVar "top")) (EVar "pat")) (EVar "name")))) (arm PWild () (ELit LUnit))))
(DTypeSig false "retainLeavesAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyCon "Unit"))))
(DFunDef false "retainLeavesAt" ((PVar "level") (PVar "cells")) (EApp (EApp (EVar "each") (ELam ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "EUnbound" (PVar "id") (PVar "old")) () (EIf (EBinOp ">" (EVar "old") (EVar "level")) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EVar "EUnbound") (EVar "id")) (EVar "level"))) (ELit LUnit))) (arm PWild () (ELit LUnit))))) (EVar "cells")))
(DTypeSig true "closeSummaryScope" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "ScopeRoles") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))) (TyFun (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyFun (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Authority") (TyCon "Authority"))) (TyApp (TyCon "ScopeOutcome") (TyVar "c")))))))))))))
(DFunDef false "closeSummaryScope" ((PVar "solver") (PVar "protected") (PVar "rigidAuths") (PVar "roles") (PVar "retained") (PVar "borrowed") (PVar "escape") (PVar "makeJoin") (PVar "makeResidual") (PVar "widen")) (EBlock (DoLet false false (PVar "scope") (EApp (EVar "currentScope") (EVar "solver"))) (DoLet false false (PVar "patterned") (EApp (EVar "patternUppers") (EFieldAccess (EFieldAccess (EVar "scope") "essAuthorities") "value"))) (DoLet false false PWild (EApp (EApp (EApp (EApp (EVar "solveOwnedStaged") (EVar "scope")) (EVar "rigidAuths")) (EVar "roles")) (EVar "widen"))) (DoLet false false (PVar "widened") (EApp (EVar "orderWidened") (EApp (EVar "reverseL") (EFieldAccess (EFieldAccess (EVar "scope") "essAuthorities") "value")))) (DoLet false false (PVar "unheld") (EApp (EApp (EVar "unheldWidened") (EVar "patterned")) (EApp (EVar "reverseL") (EFieldAccess (EFieldAccess (EVar "scope") "essAuthorities") "value")))) (DoLet false false (PVar "summaries") (EApp (EVar "M.values") (EFieldAccess (EFieldAccess (EVar "scope") "essNodes") "value"))) (DoLet false false (PVar "untransferred") (EApp (EApp (EVar "filter") (ELam ((PVar "rel")) (EApp (EVar "not") (EApp (EApp (EVar "relationProven") (EVar "escape")) (EVar "rel"))))) (EApp (EVar "reverseL") (EFieldAccess (EFieldAccess (EVar "scope") "essRelations") "value")))) (DoLet false false (PVar "relationRoots") (EApp (EApp (EVar "protectedBy") (EVar "protected")) (EVar "untransferred"))) (DoLet false false (PVar "frozen") (EVar "relationRoots")) (DoLet false false (PVar "initialAllowances") (EApp (EVar "snd") (EApp (EApp (EVar "rowFlatMembers") (EListLit)) (EApp (EVar "M.values") (EFieldAccess (EFieldAccess (EVar "scope") "essAllowances") "value"))))) (DoLet false false (PVar "outward") (EApp (EApp (EVar "outerRelationLeaves") (EVar "scope")) (EVar "untransferred"))) (DoLet false false (PVar "publish") (EApp (EApp (EApp (EApp (EApp (EVar "publishedRelation") (EVar "scope")) (EVar "frozen")) (EVar "rigidAuths")) (EVar "escape")) (EVar "makeJoin"))) (DoLet false false (PVar "pending") (EApp (EApp (EApp (EApp (EVar "transferAllowanceRelations") (EVar "solver")) (EVar "publish")) (EVar "outward")) (EVar "untransferred"))) (DoExpr (EApp (EApp (EVar "transferAllowances") (EVar "solver")) (EVar "initialAllowances"))) (DoExpr (EApp (EApp (EVar "transferOutwardChoices") (EVar "solver")) (EFieldAccess (EVar "roles") "rlOutwardRows"))) (DoLet false false (PVar "retained1") (EApp (EApp (EVar "M.union") (EVar "retained")) (EApp (EApp (EVar "map") (ELam (PWild) (ELit LUnit))) (EFieldAccess (EVar "roles") "rlCarriedRows")))) (DoLet false false (PVar "retained2") (EApp (EApp (EApp (EApp (EVar "collapseInclusionCycles") (EVar "scope")) (EVar "frozen")) (EVar "retained1")) (EVar "pending"))) (DoLet false false (PVar "allowanceCells") (EApp (EVar "snd") (EApp (EApp (EVar "rowFlatMembers") (EListLit)) (EApp (EVar "M.values") (EFieldAccess (EFieldAccess (EVar "scope") "essAllowances") "value"))))) (DoLet false false (PVar "allowanceRoots") (EApp (EVar "leafSet") (EVar "allowanceCells"))) (DoLet false false (PVar "inputRoots") (EApp (EVar "leafSet") (EApp (EVar "snd") (EApp (EApp (EVar "rowFlatMembers") (EListLit)) (EBinOp "++" (EApp (EVar "M.values") (EVar "borrowed")) (EApp (EVar "M.values") (EFieldAccess (EVar "roles") "rlCarriedRows"))))))) (DoLet false false (PVar "relations") (EApp (EApp (EVar "filter") (ELam ((PVar "rel")) (EApp (EVar "not") (EApp (EApp (EVar "relationProven") (EVar "escape")) (EVar "rel"))))) (EVar "pending"))) (DoLet false false (PVar "summaryNodes") (EApp (EApp (EVar "map") (ELam ((PVar "node")) (EApp (EVar "newWorkNode") (EFieldAccess (EVar "node") "esnCell")))) (EFieldAccess (EFieldAccess (EVar "scope") "essNodes") "value"))) (DoLet false false (PVar "choices") (EApp (EVar "snd") (EApp (EApp (EVar "rowFlatMembers") (EListLit)) (EApp (EVar "M.values") (EFieldAccess (EFieldAccess (EVar "scope") "essExistentials") "value"))))) (DoLet false false (PVar "initial") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "nodes") (PVar "cell")) (EIf (EBinOp "&&" (EApp (EApp (EApp (EVar "eligibleUpper") (EVar "scope")) (EVar "frozen")) (EVar "cell")) (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "retained2"))) (EBinOp "&&" (EApp (EApp (EVar "M.has") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "allowanceRoots")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "inputRoots")))))) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "effvarId") (EVar "cell"))) (EApp (EVar "newWorkNode") (EVar "cell"))) (EVar "nodes")) (EVar "nodes")))) (EVar "summaryNodes")) (EVar "choices"))) (DoLet false false (PVar "leastFrozen") (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "acc") (PVar "id") PWild) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (ELit LUnit)) (EVar "acc")))) (EVar "frozen")) (EVar "retained2"))) (DoLet false false (PVar "nodes") (EApp (EApp (EApp (EApp (EVar "relationNodes") (EVar "scope")) (EVar "leastFrozen")) (EVar "relations")) (EVar "initial"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "solveEquations") (EFieldAccess (EVar "scope") "essOwner")) (EVar "nodes")) (EVar "summaries")) (EVar "relations")) (EVar "M.empty")) (EVar "escape")) (EVar "makeJoin")) (EVar "makeResidual")) (EApp (EVar "atomHeld") (EVar "widen")))) (DoLet false false (PVar "residual0") (EApp (EApp (EVar "filter") (ELam ((PVar "rel")) (EApp (EVar "not") (EApp (EApp (EVar "relationProven") (EVar "escape")) (EVar "rel"))))) (EVar "relations"))) (DoLet false false (PVar "local") (EApp (EApp (EVar "filter") (EVar "summaryFreeRelation")) (EVar "residual0"))) (DoLet false false PWild (EApp (EApp (EApp (EApp (EVar "collapseInclusionCycles") (EVar "scope")) (EVar "frozen")) (EVar "retained2")) (EVar "local"))) (DoLet false false (PVar "residual") (EApp (EApp (EVar "filter") (ELam ((PVar "rel")) (EApp (EVar "not") (EApp (EApp (EVar "relationProven") (EVar "escape")) (EVar "rel"))))) (EVar "local"))) (DoLet false false (PVar "retainedNodes") (EApp (EApp (EApp (EApp (EVar "relationNodes") (EVar "scope")) (EVar "frozen")) (EVar "residual")) (EVar "M.empty"))) (DoLet false false (PVar "borrowedRoots") (EApp (EVar "leafSet") (EApp (EVar "snd") (EApp (EApp (EVar "rowFlatMembers") (EListLit)) (EBinOp "++" (EApp (EVar "M.values") (EVar "borrowed")) (EApp (EVar "M.values") (EFieldAccess (EVar "roles") "rlCarriedRows"))))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "solveEquations") (EFieldAccess (EVar "scope") "essOwner")) (EVar "retainedNodes")) (EListLit)) (EVar "residual")) (EVar "borrowedRoots")) (EVar "escape")) (EVar "makeJoin")) (EVar "makeResidual")) (EApp (EVar "atomHeld") (EVar "widen")))) (DoLet false false (PVar "bounded") (EApp (EApp (EVar "filter") (ELam ((PVar "rel")) (EApp (EVar "not") (EApp (EApp (EVar "relationProven") (EVar "escape")) (EVar "rel"))))) (EVar "residual0"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "solveFromAbove") (EVar "scope")) (EVar "frozen")) (EApp (EVar "leafSet") (EApp (EVar "snd") (EApp (EApp (EVar "rowFlatMembers") (EListLit)) (EApp (EVar "M.values") (EVar "borrowed")))))) (EVar "escape")) (EVar "makeJoin")) (EVar "widen")) (EApp (EApp (EVar "filter") (EVar "summaryFreeRelation")) (EVar "bounded")))) (DoLet false false (PVar "unproven") (EApp (EApp (EVar "filter") (ELam ((PVar "rel")) (EApp (EVar "not") (EApp (EApp (EVar "relationProven") (EVar "escape")) (EVar "rel"))))) (EVar "bounded"))) (DoLet false false (PVar "decided") (EApp (EApp (EApp (EApp (EVar "withoutRootRows") (EVar "solver")) (EVar "scope")) (EVar "frozen")) (EVar "unproven"))) (DoLet false false (PVar "failures") (EApp (EApp (EApp (EApp (EApp (EVar "validateRelations") (EVar "solver")) (EVar "frozen")) (EVar "publish")) (EVar "escape")) (EVar "decided"))) (DoLet false false (PVar "eligible") (EApp (EApp (EApp (EApp (EVar "solveOwnedStaged") (EVar "scope")) (EVar "rigidAuths")) (EVar "roles")) (EVar "widen"))) (DoLet false false (PVar "outward") (EApp (EApp (EVar "withoutRigid") (EVar "rigidAuths")) (EFieldAccess (EVar "roles") "rlOutward"))) (DoLet false false (PTuple (PVar "residuals") (PVar "authFailures")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkAuthorities") (EVar "solver")) (EVar "scope")) (EVar "rigidAuths")) (EVar "outward")) (EApp (EApp (EApp (EApp (EVar "binderAuth") (EVar "scope")) (EVar "rigidAuths")) (EVar "outward")) (EVar "roles"))) (EApp (EApp (EVar "leavingScope") (EVar "rigidAuths")) (EVar "roles"))) (EVar "eligible"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "solver") "essStack")) (EMatch (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value") (arm (PCons PWild (PVar "rest")) () (EVar "rest")) (arm (PList) () (EApp (EVar "panic") (ELit (LString "effect scope stack underflow"))))))) (DoExpr (ERecordCreate "ScopeOutcome" ((fa "esoFailures" (EBinOp "++" (EVar "failures") (EVar "authFailures"))) (fa "esoResiduals" (EVar "residuals")) (fa "esoWidened" (EVar "widened")) (fa "esoUnheld" (EVar "unheld")))))))
(DTypeSig false "orderWidened" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c"))) (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c")))))
(DFunDef false "orderWidened" ((PVar "wanteds")) (EApp (EApp (EVar "filter") (ELam ((PVar "w")) (EMatch (EFieldAccess (EVar "w") "awUpper") (arm (PCon "AVar" (PVar "cell")) () (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isUnboundAuth") (EVar "cell"))) (EApp (EVar "authIsTop") (EApp (EVar "AVar") (EVar "cell")))) (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "authUnknownTextVars") (EApp (EVar "authvarDomain") (EVar "cell"))) (EFieldAccess (EVar "w") "awLower"))))) (arm PWild () (EVar "False"))))) (EVar "wanteds")))
(DTypeSig false "patternUppers" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "String"))))
(DFunDef false "patternUppers" ((PVar "wanteds")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "w")) (EMatch (EFieldAccess (EVar "w") "awUpper") (arm (PCon "AVar" (PVar "cell")) ((GBool (EBinOp "&&" (EApp (EVar "isUnboundAuth") (EVar "cell")) (EApp (EVar "authvarIsPattern") (EVar "cell"))))) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "authvarId") (EVar "cell"))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "abDomain"))) (EApp (EVar "authvarBinder") (EVar "cell"))))) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EVar "M.empty")) (EVar "wanteds")))
(DTypeSig false "unheldWidened" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "AuthWanted") (TyVar "c")))))))
(DFunDef false "unheldWidened" ((PVar "patterned") (PVar "wanteds")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "w")) (EMatch (EFieldAccess (EVar "w") "awUpper") (arm (PCon "AVar" (PVar "cell")) () (EMatch (EApp (EApp (EVar "M.get") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "patterned")) (arm (PCon "Some" (PVar "domain")) ((GBool (EBinOp "&&" (EApp (EVar "authIsTop") (EApp (EVar "AVar") (EVar "cell"))) (EApp (EVar "isNonEmptyL") (EApp (EVar "authUnheldTexts") (EFieldAccess (EVar "w") "awLower")))))) (EListLit (ETuple (EVar "domain") (EVar "w")))) (arm PWild () (EListLit)))) (arm PWild () (EListLit))))) (EVar "wanteds")))
(DTypeSig false "solveFromAbove" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))) (TyFun (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Authority") (TyCon "Authority"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))) (TyCon "Unit")))))))))
(DFunDef false "solveFromAbove" ((PVar "scope") (PVar "frozen") (PVar "inputs") (PVar "escape") (PVar "makeJoin") (PVar "widen") (PVar "relations")) (EBlock (DoLet false false (PVar "bounds") (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EApp (EApp (EVar "boundLeaves") (EVar "scope")) (EVar "frozen")) (EVar "escape")) (EVar "widen"))) (EVar "M.empty")) (EVar "relations"))) (DoExpr (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam (PWild (PVar "id") (PVar "bound")) (EBlock (DoLet false false (PVar "row") (EIf (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "inputs")) (EApp (EApp (EApp (EVar "rowOfCells") (EVar "makeJoin")) (EFieldAccess (EVar "bound") "ubAtoms")) (EApp (EVar "M.values") (EFieldAccess (EVar "bound") "ubMembers"))) (EApp (EApp (EVar "EffRow") (EListLit)) (EVar "None")))) (DoExpr (EApp (EApp (EVar "linkRow") (EFieldAccess (EVar "bound") "ubCell")) (EVar "row")))))) (ELit LUnit)) (EVar "bounds")))))
(DData Private "UpperBound" () ((variant "UpperBound" (ConNamed (field "ubCell" (TyApp (TyCon "Ref") (TyCon "Effvar"))) (field "ubAtoms" (TyApp (TyCon "List") (TyCon "Atom"))) (field "ubMembers" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar"))))))) ())
(DTypeSig false "boundLeaves" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))) (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Authority") (TyCon "Authority"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "UpperBound")) (TyFun (TyApp (TyCon "RowRelation") (TyVar "c")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "UpperBound")))))))))
(DFunDef false "boundLeaves" ((PVar "scope") (PVar "frozen") (PVar "escape") (PVar "widen") (PVar "bounds") (PVar "rel")) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "upperCells")) (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrUpper"))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "eligibleUpper") (EVar "scope")) (EVar "frozen"))) (EVar "upperCells")) (EVar "bounds") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "cell")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "effvarId") (EVar "cell"))) (DoLet false false (PVar "bound") (EApp (EApp (EApp (EApp (EVar "visibleBound") (EVar "widen")) (EVar "cell")) (EVar "atoms")) (EVar "upperCells"))) (DoLet false false (PVar "met") (EApp (EApp (EApp (EVar "option") (EVar "bound")) (EApp (EApp (EVar "meetBounds") (EVar "escape")) (EVar "bound"))) (EApp (EApp (EVar "M.get") (EVar "id")) (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (EVar "met")) (EVar "acc")))))) (EVar "bounds")) (EApp (EApp (EVar "filter") (EApp (EApp (EVar "eligibleUpper") (EVar "scope")) (EVar "frozen"))) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrLower")))))))))
(DTypeSig false "atomHeld" (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Authority") (TyCon "Authority"))) (TyFun (TyCon "Int") (TyFun (TyCon "Atom") (TyCon "Atom")))))
(DFunDef false "atomHeld" ((PVar "widen") (PVar "level") (PCon "Atom" (PVar "label") (PVar "auth"))) (EApp (EApp (EVar "Atom") (EVar "label")) (EApp (EApp (EVar "widen") (EVar "level")) (EVar "auth"))))
(DTypeSig false "visibleBound" (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Authority") (TyCon "Authority"))) (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyCon "UpperBound"))))))
(DFunDef false "visibleBound" ((PVar "widen") (PVar "cell") (PVar "atoms") (PVar "members")) (EBlock (DoLet false false (PVar "level") (EApp (EVar "inclusionLevel") (EVar "cell"))) (DoExpr (ERecordCreate "UpperBound" ((fa "ubCell" (EVar "cell")) (fa "ubAtoms" (EApp (EApp (EVar "filter") (ELam ((PVar "atom")) (EApp (EApp (EVar "authSub") (EApp (EApp (EVar "widen") (EVar "level")) (EApp (EVar "atomAuth") (EVar "atom")))) (EApp (EVar "atomAuth") (EVar "atom"))))) (EVar "atoms"))) (fa "ubMembers" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "member")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "effvarId") (EVar "member"))) (EVar "member")) (EVar "acc")))) (EVar "M.empty")) (EVar "members"))))))))
(DTypeSig false "meetBounds" (TyFun (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))) (TyFun (TyCon "UpperBound") (TyFun (TyCon "UpperBound") (TyCon "UpperBound")))))
(DFunDef false "meetBounds" ((PVar "escape") (PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "within") (ELam ((PVar "bound") (PVar "atom")) (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EVar "escape") (EVar "False")) (EListLit (EVar "atom"))) (EFieldAccess (EVar "bound") "ubAtoms"))))) (DoExpr (ERecordCreate "UpperBound" ((fa "ubCell" (EFieldAccess (EVar "a") "ubCell")) (fa "ubAtoms" (EApp (EApp (EVar "atomsUnion") (EApp (EApp (EVar "filter") (EApp (EVar "within") (EVar "b"))) (EFieldAccess (EVar "a") "ubAtoms"))) (EApp (EApp (EVar "filter") (EApp (EVar "within") (EVar "a"))) (EFieldAccess (EVar "b") "ubAtoms")))) (fa "ubMembers" (EApp (EApp (EVar "M.intersection") (EFieldAccess (EVar "a") "ubMembers")) (EFieldAccess (EVar "b") "ubMembers"))))))))
(DTypeSig false "ownedFlexibleAuth" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")))))
(DFunDef false "ownedFlexibleAuth" ((PVar "scope") (PVar "rigid") (PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") (PVar "level") PWild PWild PWild) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "level") (EFieldAccess (EVar "scope") "essLevel")) (EApp (EVar "not") (EApp (EVar "isClosedLevel") (EVar "level")))) (EBinOp ">" (EVar "id") (EFieldAccess (EVar "scope") "essEffvarFloor"))) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "rigid"))))) (arm (PCon "ALink" PWild PWild PWild PWild) () (EVar "False"))))
(DTypeSig false "outerFlexibleAuth" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")))))
(DFunDef false "outerFlexibleAuth" ((PVar "scope") (PVar "rigid") (PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") (PVar "level") PWild PWild PWild) () (EBinOp "&&" (EBinOp "||" (EBinOp "<" (EVar "level") (EFieldAccess (EVar "scope") "essLevel")) (EBinOp "<=" (EVar "id") (EFieldAccess (EVar "scope") "essEffvarFloor"))) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "rigid"))))) (arm (PCon "ALink" PWild PWild PWild PWild) () (EVar "False"))))
(DTypeSig false "localRigidAuth" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")))))
(DFunDef false "localRigidAuth" (PWild (PVar "rigid") (PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") PWild PWild PWild PWild) () (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "rigid"))) (arm (PCon "ALink" PWild PWild PWild PWild) () (EVar "False"))))
(DTypeSig false "binderAuth" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "ScopeRoles") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")))))))
(DFunDef false "binderAuth" ((PVar "scope") (PVar "rigid") (PVar "outward") (PVar "roles") (PVar "cell")) (EMatch (EFieldAccess (EVar "roles") "rlTyped") (arm (PCon "Some" (PVar "typed")) ((GBool (EFieldAccess (EVar "roles") "rlBindsMembers"))) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") (PVar "level") PWild PWild PWild) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "typed")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "outward")))) (EBinOp "||" (EBinOp "&&" (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "rigid")) (EBinOp ">=" (EVar "level") (EFieldAccess (EVar "scope") "essLevel"))) (EApp (EApp (EApp (EVar "ownedFlexibleAuth") (EVar "scope")) (EVar "rigid")) (EVar "cell"))))) (arm (PCon "ALink" PWild PWild PWild PWild) () (EVar "False")))) (arm PWild () (EApp (EApp (EApp (EVar "localRigidAuth") (EVar "scope")) (EVar "rigid")) (EVar "cell")))))
(DTypeSig false "ownedSolve" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Authority") (TyCon "Authority"))) (TyCon "AuthSolve"))))))))
(DFunDef false "ownedSolve" ((PVar "scope") (PVar "rigid") (PVar "outward") (PVar "held") (PVar "internal") (PVar "widen")) (EBlock (DoLet false false (PVar "owned") (ELam ((PVar "cell")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EApp (EVar "ownedFlexibleAuth") (EVar "scope")) (EVar "rigid")) (EVar "cell")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "held")))) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "outward")))))) (DoExpr (ERecordCreate "AuthSolve" ((fa "asOwned" (EVar "owned")) (fa "asFixed" (ELam ((PVar "cell")) (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "rigid")))) (fa "asHeld" (EVar "held")) (fa "asDefaultable" (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EVar "owned") (EVar "cell")) (EApp (EVar "internal") (EVar "cell"))))) (fa "asOwed" (ELam (PWild) (EVar "False"))) (fa "asWiden" (EVar "widen")))))))
(DTypeSig false "withoutRigid" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "withoutRigid" ((PVar "rigid") (PVar "outward")) (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "acc") (PVar "id") PWild) (EIf (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "rigid")) (EVar "acc") (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (ELit LUnit)) (EVar "acc"))))) (EVar "M.empty")) (EVar "outward")))
(DTypeSig false "outsideAuth" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")))))
(DFunDef false "outsideAuth" ((PVar "scope") (PVar "outward") (PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") (PVar "level") PWild PWild PWild) () (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "outward")) (EBinOp "<" (EVar "level") (EFieldAccess (EVar "scope") "essLevel"))) (EBinOp "<=" (EVar "id") (EFieldAccess (EVar "scope") "essEffvarFloor")))) (arm (PCon "ALink" PWild PWild PWild PWild) () (EVar "False"))))
(DTypeSig false "solveOwnedStaged" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "ScopeRoles") (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Authority") (TyCon "Authority"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))))
(DFunDef false "solveOwnedStaged" ((PVar "scope") (PVar "rigid") (PVar "roles") (PVar "widen")) (EBlock (DoLet false false (PVar "quantifiable") (EApp (EFieldAccess (EVar "roles") "rlQuantified") (ELit LUnit))) (DoLet false false (PVar "outward") (EApp (EApp (EVar "withoutRigid") (EVar "rigid")) (EFieldAccess (EVar "roles") "rlOutward"))) (DoLet false true (PVar "holding") (ELam ((PVar "held")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ownedSolve") (EVar "scope")) (EVar "rigid")) (EVar "outward")) (EVar "held")) (EApp (EVar "internalAuth") (EVar "roles"))) (EVar "widen")))) (DoLet false false (PVar "wanteds") (EApp (EVar "reverseL") (EFieldAccess (EFieldAccess (EVar "scope") "essAuthorities") "value"))) (DoExpr (EApp (EApp (EVar "solveAuthorities") (EApp (EVar "holding") (EVar "quantifiable"))) (EVar "wanteds"))) (DoExpr (EIf (EApp (EVar "M.isEmpty") (EVar "quantifiable")) (EVar "M.empty") (EBlock (DoLet false false (PVar "eligible") (EApp (EApp (EApp (EApp (EVar "eligibleAuths") (EVar "scope")) (EVar "rigid")) (EVar "roles")) (EVar "outward"))) (DoExpr (EIf (EApp (EApp (EVar "solveUnjoined") (EApp (EVar "holding") (EVar "eligible"))) (EVar "wanteds")) (EBlock (DoLet false false (PVar "stillEligible") (EApp (EApp (EApp (EApp (EVar "eligibleAuths") (EVar "scope")) (EVar "rigid")) (EVar "roles")) (EVar "outward"))) (DoExpr (EApp (EApp (EVar "solveAuthorities") (EApp (EVar "holding") (EVar "stillEligible"))) (EVar "wanteds"))) (DoExpr (EVar "stillEligible"))) (EVar "eligible"))))))))
(DTypeSig false "eligibleAuths" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "ScopeRoles") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))))
(DFunDef false "eligibleAuths" ((PVar "scope") (PVar "rigid") (PVar "roles") (PVar "outward")) (EBlock (DoExpr (EApp (EApp (EVar "linkCycles") (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EApp (EApp (EVar "ownedFlexibleAuth") (EVar "scope")) (EVar "rigid")) (EVar "cell")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "outward")))))) (EFieldAccess (EFieldAccess (EVar "scope") "essAuthorities") "value"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "residualEligible") (EVar "scope")) (EApp (EFieldAccess (EVar "roles") "rlQuantified") (ELit LUnit))) (EVar "outward")) (EVar "rigid")) (EApp (EFieldAccess (EVar "roles") "rlMemberAuths") (ELit LUnit))) (EFieldAccess (EFieldAccess (EVar "scope") "essAuthorities") "value")))))
(DTypeSig false "residualEligible" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))))))
(DFunDef false "residualEligible" (PWild (PVar "quantifiable") PWild PWild PWild PWild) (EIf (EApp (EVar "M.isEmpty") (EVar "quantifiable")) (EVar "M.empty") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "residualEligible" ((PVar "scope") (PVar "quantifiable") (PVar "outward") (PVar "rigid") (PVar "mentions") (PVar "wanteds")) (EBlock (DoLet false false (PVar "mentionedBy") (EApp (EVar "membersMentioning") (EVar "mentions"))) (DoLet false false (PVar "cells") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "w")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "c")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "authvarId") (EVar "c"))) (EVar "c")) (EVar "m")))) (EVar "acc")) (EBinOp "++" (EApp (EVar "authVars") (EFieldAccess (EVar "w") "awLower")) (EApp (EVar "authVars") (EFieldAccess (EVar "w") "awUpper")))))) (EVar "M.empty")) (EVar "wanteds"))) (DoLet false false (PVar "forced") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "w")) (EIf (EApp (EVar "authIsTop") (EFieldAccess (EVar "w") "awLower")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "c")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "authvarId") (EVar "c"))) (ELit LUnit)) (EVar "m")))) (EVar "acc")) (EApp (EVar "authVars") (EFieldAccess (EVar "w") "awUpper"))) (EVar "acc")))) (EApp (EVar "pinnedAuths") (EVar "wanteds"))) (EVar "wanteds"))) (DoLet false false (PVar "outside") (ELam ((PVar "id")) (EMatch (EApp (EApp (EVar "M.get") (EVar "id")) (EVar "cells")) (arm (PCon "Some" (PVar "c")) () (EApp (EApp (EApp (EVar "outsideAuth") (EVar "scope")) (EVar "outward")) (EVar "c"))) (arm (PCon "None") () (EVar "False"))))) (DoLet false false (PVar "edges") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "w")) (EApp (EApp (EVar "linkIds") (EApp (EApp (EVar "filter") (ELam ((PVar "id")) (EApp (EVar "not") (EApp (EVar "outside") (EVar "id"))))) (EApp (EVar "wantedVarIds") (EVar "w")))) (EVar "acc")))) (EVar "M.empty")) (EVar "wanteds"))) (DoExpr (EApp (EVar "snd") (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PTuple (PVar "seen") (PVar "acc")) (PVar "id") PWild) (EIf (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "seen")) (ETuple (EVar "seen") (EVar "acc")) (EBlock (DoLet false false (PVar "comp") (EApp (EApp (EApp (EVar "componentOf") (EVar "edges")) (EListLit (EVar "id"))) (EVar "M.empty"))) (DoLet false false (PVar "seen2") (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "m") (PVar "k") PWild) (EApp (EApp (EApp (EVar "M.insert") (EVar "k")) (ELit LUnit)) (EVar "m")))) (EVar "seen")) (EVar "comp"))) (DoLet false false (PVar "ids") (EApp (EVar "M.keys") (EVar "comp"))) (DoLet false false (PVar "members") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "componentKeepers") (EVar "quantifiable")) (EVar "rigid")) (EVar "outside")) (EVar "forced")) (EVar "mentionedBy")) (EVar "ids"))) (DoExpr (ETuple (EVar "seen2") (EIf (EApp (EVar "isEmptyL") (EVar "members")) (EVar "acc") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "k")) (EIf (EApp (EVar "outside") (EVar "k")) (EVar "m") (EApp (EApp (EApp (EVar "M.insert") (EVar "k")) (EVar "members")) (EVar "m"))))) (EVar "acc")) (EVar "ids"))))))))) (ETuple (EVar "M.empty") (EVar "M.empty"))) (EVar "edges"))))))
(DTypeSig false "pinnedAuths" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "pinnedAuths" ((PVar "wanteds")) (EBlock (DoLet false true (PVar "constant") (ELam ((PVar "q")) (EApp (EVar "isEmptyL") (EApp (EVar "authVars") (EVar "q"))))) (DoLet false false (PVar "sides") (EApp (EApp (EVar "map") (ELam ((PVar "w")) (ETuple (EApp (EVar "authNorm") (EFieldAccess (EVar "w") "awLower")) (EApp (EVar "authNorm") (EFieldAccess (EVar "w") "awUpper"))))) (EVar "wanteds"))) (DoLet false false (PVar "lowers") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "side")) (EMatch (EVar "side") (arm (PTuple (PVar "lower") (PCon "AVar" (PVar "cell"))) ((GBool (EApp (EVar "constant") (EVar "lower")))) (EBlock (DoLet false false (PVar "known") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "authvarId") (EVar "cell"))) (EBinOp "::" (EVar "lower") (EVar "known"))) (EVar "acc"))))) (arm PWild () (EVar "acc"))))) (EVar "M.empty")) (EVar "sides"))) (DoLet false true (PVar "meets") (ELam ((PVar "id")) (ELam ((PVar "upper")) (EApp (EApp (EVar "anyList") (EApp (EVar "authSub") (EVar "upper"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "id")) (EVar "lowers"))))))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "side")) (EMatch (EVar "side") (arm (PTuple (PCon "AVar" (PVar "cell")) (PVar "upper")) ((GBool (EBinOp "&&" (EApp (EVar "constant") (EVar "upper")) (EApp (EApp (EVar "meets") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "upper"))))) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "authvarId") (EVar "cell"))) (ELit LUnit)) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EVar "M.empty")) (EVar "sides")))))
(DTypeSig false "wantedVarIds" (TyFun (TyApp (TyCon "AuthWanted") (TyVar "c")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "wantedVarIds" ((PVar "w")) (EApp (EApp (EVar "map") (EVar "authvarId")) (EBinOp "++" (EApp (EVar "authVars") (EFieldAccess (EVar "w") "awLower")) (EApp (EVar "authVars") (EFieldAccess (EVar "w") "awUpper")))))
(DTypeSig false "linkIds" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "linkIds" ((PList) (PVar "edges")) (EVar "edges"))
(DFunDef false "linkIds" ((PList (PVar "a")) (PVar "edges")) (EApp (EApp (EApp (EVar "M.insert") (EVar "a")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "a")) (EVar "edges")))) (EVar "edges")))
(DFunDef false "linkIds" ((PCons (PVar "a") (PCons (PVar "b") (PVar "rest"))) (PVar "edges")) (EBlock (DoLet false false (PVar "e1") (EApp (EApp (EApp (EVar "M.insert") (EVar "a")) (EBinOp "::" (EVar "b") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "a")) (EVar "edges"))))) (EVar "edges"))) (DoLet false false (PVar "e2") (EApp (EApp (EApp (EVar "M.insert") (EVar "b")) (EBinOp "::" (EVar "a") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "b")) (EVar "e1"))))) (EVar "e1"))) (DoExpr (EApp (EApp (EVar "linkIds") (EBinOp "::" (EVar "b") (EVar "rest"))) (EVar "e2")))))
(DTypeSig false "componentOf" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))
(DFunDef false "componentOf" (PWild (PList) (PVar "seen")) (EVar "seen"))
(DFunDef false "componentOf" ((PVar "edges") (PCons (PVar "id") (PVar "rest")) (PVar "seen")) (EIf (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "seen")) (EApp (EApp (EApp (EVar "componentOf") (EVar "edges")) (EVar "rest")) (EVar "seen")) (EApp (EApp (EApp (EVar "componentOf") (EVar "edges")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "id")) (EVar "edges"))) (EVar "rest"))) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (ELit LUnit)) (EVar "seen")))))
(DTypeSig false "componentKeepers" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))))))
(DFunDef false "componentKeepers" ((PVar "quantifiable") (PVar "rigid") (PVar "outside") (PVar "forced") (PVar "mentionedBy") (PVar "ids")) (EBlock (DoLet false false (PVar "locals") (EApp (EApp (EVar "filter") (ELam ((PVar "id")) (EApp (EVar "not") (EApp (EVar "outside") (EVar "id"))))) (EVar "ids"))) (DoLet false false (PVar "isForced") (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "forced")))) (EVar "ids"))) (DoExpr (EMatch (EVar "locals") (arm (PCons PWild PWild) ((GBool (EApp (EVar "not") (EVar "isForced")))) (EBlock (DoLet false false (PVar "keepers") (EApp (EApp (EVar "mentioningMembers") (EVar "mentionedBy")) (EVar "locals"))) (DoLet false false (PVar "quantifiedByAll") (ELam ((PVar "id")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "rigid"))) (EBinOp "==" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "id")) (EVar "quantifiable"))) (EVar "keepers"))))) (DoExpr (EIf (EApp (EApp (EVar "allList") (EVar "quantifiedByAll")) (EVar "locals")) (EVar "keepers") (EListLit))))) (arm PWild () (EListLit))))))
(DTypeSig false "membersMentioning" (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "membersMentioning" ((PVar "mentions")) (EApp (EApp (EApp (EVar "foldRight") (ELam ((PTuple (PVar "index") (PVar "auths")) (PVar "acc")) (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "m") (PVar "id") PWild) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (EBinOp "::" (EVar "index") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "id")) (EVar "m"))))) (EVar "m")))) (EVar "acc")) (EVar "auths")))) (EVar "M.empty")) (EApp (EVar "indexed") (EVar "mentions"))))
(DTypeSig false "mentioningMembers" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "mentioningMembers" ((PVar "mentionedBy") (PVar "ids")) (EBlock (DoLet false false (PVar "members") (EApp (EApp (EVar "map") (ELam ((PVar "id")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "id")) (EVar "mentionedBy"))))) (EVar "ids"))) (DoExpr (EMatch (EVar "members") (arm (PList (PVar "only")) () (EVar "only")) (arm PWild () (EApp (EVar "M.keys") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "indices")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "index")) (EApp (EApp (EApp (EVar "M.insert") (EVar "index")) (ELit LUnit)) (EVar "m")))) (EVar "acc")) (EVar "indices")))) (EVar "M.empty")) (EVar "members"))))))))
(DTypeSig false "lowerBoundsOf" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyFun (TyApp (TyCon "AuthWanted") (TyVar "c")) (TyApp (TyCon "List") (TyCon "LowerBound"))))))
(DFunDef false "lowerBoundsOf" ((PVar "owned") (PVar "fixed") (PVar "w")) (EMatch (EApp (EVar "authNorm") (EFieldAccess (EVar "w") "awUpper")) (arm (PCon "AVar" (PVar "cell")) ((GBool (EApp (EVar "owned") (EVar "cell")))) (EListLit (ERecordCreate "LowerBound" ((fa "lbCell" (EVar "cell")) (fa "lbLower" (EFieldAccess (EVar "w") "awLower")) (fa "lbJoined" (EVar "False")))))) (arm (PCon "AJoin" (PVar "ms")) () (EBlock (DoLet false false (PVar "settled") (ELam ((PVar "m")) (EApp (EApp (EVar "allList") (EVar "fixed")) (EApp (EVar "authVars") (EVar "m"))))) (DoExpr (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "m")) (EApp (EVar "not") (EApp (EVar "settled") (EVar "m"))))) (EVar "ms")) (arm (PList (PCon "AVar" (PVar "cell"))) ((GBool (EApp (EVar "owned") (EVar "cell")))) (EApp (EApp (EVar "map") (ELam ((PVar "lower")) (ERecordCreate "LowerBound" ((fa "lbCell" (EVar "cell")) (fa "lbLower" (EVar "lower")) (fa "lbJoined" (EVar "True")))))) (EApp (EApp (EVar "filter") (EVar "settled")) (EApp (EApp (EVar "beyondFor") (EVar "w")) (EApp (EVar "AJoin") (EApp (EApp (EVar "filter") (EVar "settled")) (EVar "ms"))))))) (arm PWild () (EListLit)))))) (arm PWild () (EListLit))))
(DData Private "LowerBound" () ((variant "LowerBound" (ConNamed (field "lbCell" (TyApp (TyCon "Ref") (TyCon "Authvar"))) (field "lbLower" (TyCon "Authority")) (field "lbJoined" (TyCon "Bool"))))) ())
(DData Private "AuthSolve" () ((variant "AuthSolve" (ConNamed (field "asOwned" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool"))) (field "asFixed" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool"))) (field "asHeld" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))) (field "asDefaultable" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool"))) (field "asOwed" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool"))) (field "asWiden" (TyFun (TyCon "Int") (TyFun (TyCon "Authority") (TyCon "Authority"))))))) ())
(DTypeSig false "solveAuthorities" (TyFun (TyCon "AuthSolve") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c"))) (TyCon "Unit"))))
(DFunDef false "solveAuthorities" ((PVar "solve") (PVar "wanteds")) (EIf (EApp (EApp (EVar "solveUnjoined") (EVar "solve")) (EVar "wanteds")) (EBlock (DoLet false false (PVar "bounds") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "lowerBoundsOf") (EFieldAccess (EVar "solve") "asOwned")) (EFieldAccess (EVar "solve") "asFixed"))) (EVar "wanteds"))) (DoLet false true (PVar "mentionsHeld") (ELam ((PVar "b")) (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "b") "lbJoined")) (EApp (EApp (EVar "anyList") (ELam ((PVar "cell")) (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EVar "solve") "asHeld")))) (EApp (EVar "authVars") (EFieldAccess (EVar "b") "lbLower")))))) (DoLet false false (PVar "underHeld") (EApp (EVar "boundedIds") (EApp (EApp (EVar "filter") (EVar "mentionsHeld")) (EVar "bounds")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "solveLowerBounds") (EVar "False")) (EVar "solve")) (EVar "wanteds")) (EApp (EApp (EVar "filter") (ELam ((PVar "b")) (EApp (EVar "not") (EBinOp "&&" (EFieldAccess (EVar "b") "lbJoined") (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EFieldAccess (EVar "b") "lbCell"))) (EVar "underHeld")))))) (EVar "bounds"))))) (ELit LUnit)))
(DTypeSig false "solveUnjoined" (TyFun (TyCon "AuthSolve") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c"))) (TyCon "Bool"))))
(DFunDef false "solveUnjoined" ((PVar "solve") (PVar "wanteds")) (EBlock (DoLet false false (PVar "bounds") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "lowerBoundsOf") (EFieldAccess (EVar "solve") "asOwned")) (EFieldAccess (EVar "solve") "asFixed"))) (EVar "wanteds"))) (DoLet false false (PVar "joined") (EApp (EVar "boundedIds") (EApp (EApp (EVar "filter") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "lbJoined"))) (EVar "bounds")))) (DoLet false false (PVar "pending") (EApp (EVar "not") (EApp (EVar "M.isEmpty") (EVar "joined")))) (DoLet false true (PVar "unjoined") (ELam ((PVar "cell")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "joined"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "solveLowerBounds") (EVar "pending")) (ERecordUpdate (EVar "solve") ((fa "asOwned" (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EFieldAccess (EVar "solve") "asOwned") (EVar "cell")) (EApp (EVar "unjoined") (EVar "cell")))))))) (EVar "wanteds")) (EApp (EApp (EVar "filter") (ELam ((PVar "b")) (EApp (EVar "unjoined") (EFieldAccess (EVar "b") "lbCell")))) (EVar "bounds")))) (DoExpr (EVar "pending"))))
(DTypeSig false "boundedIds" (TyFun (TyApp (TyCon "List") (TyCon "LowerBound")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "boundedIds" ((PVar "bounds")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "b")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "authvarId") (EFieldAccess (EVar "b") "lbCell"))) (ELit LUnit)) (EVar "acc")))) (EVar "M.empty")) (EVar "bounds")))
(DTypeSig false "solveLowerBounds" (TyFun (TyCon "Bool") (TyFun (TyCon "AuthSolve") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c"))) (TyFun (TyApp (TyCon "List") (TyCon "LowerBound")) (TyCon "Unit"))))))
(DFunDef false "solveLowerBounds" ((PVar "pending") (PVar "solve") (PVar "wanteds") (PVar "bounds")) (EBlock (DoLet false false (PVar "defaultNow") (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EVar "not") (EVar "pending")) (EApp (EFieldAccess (EVar "solve") "asDefaultable") (EVar "cell"))))) (DoLet false false (PVar "lowers") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "b")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "authvarId") (EFieldAccess (EVar "b") "lbCell"))) (DoExpr (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (ETuple (EFieldAccess (EVar "b") "lbCell") (EBinOp "::" (EFieldAccess (EVar "b") "lbLower") (EApp (EApp (EVar "lowersOf") (EVar "id")) (EVar "acc"))))) (EVar "acc")))))) (EVar "M.empty")) (EVar "bounds"))) (DoExpr (EMatch (EApp (EVar "M.keys") (EVar "lowers")) (arm (PList) () (EApp (EApp (EVar "bottomUnbounded") (EVar "defaultNow")) (EVar "wanteds"))) (arm (PVar "ids") () (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "map") (EVar "intToString")) (EVar "ids"))) (DoLet false false (PVar "idOfName") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "id")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "intToString") (EVar "id"))) (EVar "id")) (EVar "acc")))) (EVar "M.empty")) (EVar "ids"))) (DoLet false false (PVar "edges") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "id")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "intToString") (EVar "id"))) (EApp (EApp (EVar "map") (EVar "intToString")) (EApp (EApp (EApp (EVar "dependencies") (EFieldAccess (EVar "solve") "asOwned")) (EVar "lowers")) (EApp (EVar "snd") (EApp (EApp (EVar "nodeOf") (EVar "id")) (EVar "lowers")))))) (EVar "acc")))) (EVar "M.empty")) (EVar "ids"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "members")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "solveClass") (EVar "lowers")) (EVar "idOfName")) (EFieldAccess (EVar "solve") "asOwed")) (EFieldAccess (EVar "solve") "asDefaultable")) (EFieldAccess (EVar "solve") "asWiden")) (EVar "members")))) (ELit LUnit)) (EApp (EApp (EVar "tarjanSCCs") (EVar "names")) (EVar "edges")))) (DoExpr (EApp (EApp (EVar "bottomUnbounded") (EVar "defaultNow")) (EVar "wanteds")))))))))
(DTypeSig false "bottomUnbounded" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c"))) (TyCon "Unit"))))
(DFunDef false "bottomUnbounded" ((PVar "owned") (PVar "wanteds")) (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "w")) (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "cell")) (EIf (EBinOp "&&" (EApp (EVar "isUnboundAuth") (EVar "cell")) (EApp (EVar "owned") (EVar "cell"))) (EApp (EApp (EVar "linkAuthvar") (EVar "cell")) (EApp (EVar "AJoin") (EListLit))) (ELit LUnit)))) (ELit LUnit)) (EBinOp "++" (EApp (EVar "snd") (EApp (EVar "authNormVars") (EFieldAccess (EVar "w") "awLower"))) (EApp (EVar "snd") (EApp (EVar "authNormVars") (EFieldAccess (EVar "w") "awUpper"))))))) (ELit LUnit)) (EVar "wanteds")))
(DTypeSig false "isUnboundAuth" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")))
(DFunDef false "isUnboundAuth" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" PWild PWild PWild PWild PWild) () (EVar "True")) (arm (PCon "ALink" PWild PWild PWild PWild) () (EVar "False"))))
(DTypeSig false "lowersOf" (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyApp (TyCon "List") (TyCon "Authority")))) (TyApp (TyCon "List") (TyCon "Authority")))))
(DFunDef false "lowersOf" ((PVar "id") (PVar "m")) (EMatch (EApp (EApp (EVar "M.get") (EVar "id")) (EVar "m")) (arm (PCon "Some" (PTuple PWild (PVar "ls"))) () (EVar "ls")) (arm (PCon "None") () (EListLit))))
(DTypeSig false "nodeOf" (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyApp (TyCon "List") (TyVar "a")))) (TyTuple (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "nodeOf" ((PVar "id") (PVar "m")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "missing authority equation vertex"))) (EApp (EApp (EVar "M.get") (EVar "id")) (EVar "m"))))
(DTypeSig false "dependencies" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyApp (TyCon "List") (TyCon "Authority")))) (TyFun (TyApp (TyCon "List") (TyCon "Authority")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "dependencies" ((PVar "owned") (PVar "nodes") (PVar "ls")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "q")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "cell")) (EIf (EBinOp "&&" (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "nodes")) (EApp (EVar "owned") (EVar "cell"))) (EListLit (EApp (EVar "authvarId") (EVar "cell"))) (EListLit)))) (EApp (EVar "authVars") (EVar "q"))))) (EVar "ls")))
(DTypeSig false "solveClass" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyApp (TyCon "List") (TyCon "Authority")))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Authority") (TyCon "Authority"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))))))
(DFunDef false "solveClass" ((PVar "nodes") (PVar "idOfName") (PVar "owed") (PVar "defaultable") (PVar "widen") (PVar "members")) (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EVar "map") (EApp (EVar "idOfVertex") (EVar "idOfName"))) (EVar "members"))) (DoLet false false (PVar "cells") (EApp (EApp (EVar "map") (ELam ((PVar "id")) (EApp (EVar "fst") (EApp (EApp (EVar "nodeOf") (EVar "id")) (EVar "nodes"))))) (EVar "ids"))) (DoLet false false (PVar "held") (EApp (EApp (EVar "filter") (EVar "owed")) (EVar "cells"))) (DoExpr (EMatch (EBinOp "++" (EVar "held") (EApp (EApp (EVar "filter") (ELam ((PVar "cell")) (EApp (EVar "not") (EApp (EVar "owed") (EVar "cell"))))) (EVar "cells"))) (arm (PList) () (ELit LUnit)) (arm (PCons (PVar "rep") (PVar "rest")) () (EIf (EApp (EApp (EVar "mixedOrders") (EVar "rep")) (EVar "rest")) (EApp (EVar "topEach") (EBinOp "::" (EVar "rep") (EVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "linkCycle") (EVar "rep")) (EVar "rest"))) (DoLet false false (PVar "all") (EApp (EApp (EVar "flatMap") (ELam ((PVar "id")) (EApp (EVar "snd") (EApp (EApp (EVar "nodeOf") (EVar "id")) (EVar "nodes"))))) (EVar "ids"))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "filter") (ELam ((PVar "q")) (EApp (EVar "not") (EApp (EApp (EVar "isVar") (EApp (EVar "authvarId") (EVar "rep"))) (EVar "q"))))) (EApp (EVar "authElements") (EApp (EVar "authJoinAll") (EVar "all"))))) (DoLet false false (PVar "undetermined") (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "held")) (EApp (EApp (EVar "allList") (EApp (EVar "defaultedNext") (EVar "defaultable"))) (EVar "kept")))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "kept")) (EApp (EVar "not") (EVar "undetermined"))) (EApp (EApp (EVar "linkAuthvar") (EVar "rep")) (EApp (EApp (EVar "widen") (EApp (EVar "authvarLevel") (EVar "rep"))) (EApp (EVar "authJoinAll") (EVar "kept")))) (ELit LUnit))))))))))
(DTypeSig false "defaultedNext" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "defaultedNext" ((PVar "defaultable") (PCon "AVar" (PVar "cell"))) (EBinOp "&&" (EApp (EVar "isUnboundAuth") (EVar "cell")) (EApp (EVar "defaultable") (EVar "cell"))))
(DFunDef false "defaultedNext" ((PVar "defaultable") (PCon "AProduct" (PVar "axes"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "axis")) (EApp (EApp (EVar "defaultedNext") (EVar "defaultable")) (EApp (EVar "snd") (EVar "axis"))))) (EVar "axes")))
(DFunDef false "defaultedNext" ((PVar "defaultable") (PCon "AJoin" (PCons (PVar "m") (PVar "ms")))) (EApp (EApp (EVar "allList") (EApp (EVar "defaultedNext") (EVar "defaultable"))) (EBinOp "::" (EVar "m") (EVar "ms"))))
(DFunDef false "defaultedNext" (PWild (POr (PCon "AConst" PWild) (PCon "AJoin" (PList)))) (EVar "False"))
(DTypeSig false "mixedOrders" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyCon "Bool"))))
(DFunDef false "mixedOrders" ((PVar "rep") (PVar "others")) (EApp (EApp (EVar "anyList") (ELam ((PVar "cell")) (EBinOp "||" (EBinOp "/=" (EApp (EVar "authOrder") (EApp (EVar "AVar") (EVar "cell"))) (EApp (EVar "authOrder") (EApp (EVar "AVar") (EVar "rep")))) (EApp (EApp (EVar "domainsApart") (EApp (EVar "authvarDomain") (EVar "rep"))) (EApp (EVar "authvarDomain") (EVar "cell")))))) (EVar "others")))
(DTypeSig false "topEach" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyCon "Unit")))
(DFunDef false "topEach" ((PVar "cells")) (EApp (EApp (EVar "each") (ELam ((PVar "cell")) (EApp (EApp (EVar "linkAuthvar") (EVar "cell")) (EApp (EVar "authTop") (EApp (EVar "authvarDomain") (EVar "cell")))))) (EVar "cells")))
(DTypeSig false "linkCycle" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyCon "Unit"))))
(DFunDef false "linkCycle" ((PVar "rep") (PVar "others")) (EIf (EApp (EApp (EVar "mixedOrders") (EVar "rep")) (EVar "others")) (EApp (EVar "topEach") (EBinOp "::" (EVar "rep") (EVar "others"))) (EBlock (DoLet false false (PVar "oldest") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "cell")) (EApp (EApp (EVar "min") (EVar "acc")) (EApp (EVar "authvarLevel") (EVar "cell"))))) (EApp (EVar "authvarLevel") (EVar "rep"))) (EVar "others"))) (DoExpr (EApp (EApp (EApp (EVar "retainAuthAt") (EVar "M.empty")) (EVar "oldest")) (EVar "rep"))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (EVar "authvarIsPattern")) (EBinOp "::" (EVar "rep") (EVar "others"))) (EApp (EVar "markAuthvarPattern") (EVar "rep")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "cell")) (EApp (EApp (EVar "linkAuthvar") (EVar "cell")) (EApp (EVar "AVar") (EVar "rep"))))) (EVar "others"))))))
(DTypeSig false "linkCycles" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c"))) (TyCon "Unit"))))
(DFunDef false "linkCycles" ((PVar "owned") (PVar "wanteds")) (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "w")) (EMatch (EApp (EVar "authNorm") (EFieldAccess (EVar "w") "awUpper")) (arm (PCon "AVar" (PVar "cell")) ((GBool (EApp (EVar "owned") (EVar "cell")))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "lower")) (EMatch (EVar "lower") (arm (PCon "AVar" (PVar "other")) ((GBool (EApp (EVar "owned") (EVar "other")))) (EApp (EApp (EApp (EVar "insertBound") (EVar "cell")) (EVar "other")) (EVar "m"))) (arm PWild () (EVar "m"))))) (EVar "acc")) (EApp (EVar "authElements") (EFieldAccess (EVar "w") "awLower")))) (arm PWild () (EVar "acc"))))) (EVar "M.empty")) (EVar "wanteds"))) (DoLet false false (PVar "edges") (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "acc") (PVar "id") (PVar "node")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "intToString") (EVar "id"))) (EApp (EApp (EVar "map") (ELam ((PVar "lower")) (EApp (EVar "intToString") (EApp (EVar "authvarId") (EVar "lower"))))) (EApp (EVar "snd") (EVar "node")))) (EVar "acc")))) (EVar "M.empty")) (EVar "cells"))) (DoLet false false (PVar "idOfName") (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "acc") (PVar "id") PWild) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "intToString") (EVar "id"))) (EVar "id")) (EVar "acc")))) (EVar "M.empty")) (EVar "cells"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "names")) (EMatch (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EVar "fst") (EApp (EApp (EVar "nodeOf") (EApp (EApp (EVar "idOfVertex") (EVar "idOfName")) (EVar "n"))) (EVar "cells"))))) (EVar "names")) (arm (PCons (PVar "rep") (PVar "others")) ((GBool (EApp (EVar "isNonEmptyL") (EVar "others")))) (EApp (EApp (EVar "linkCycle") (EVar "rep")) (EVar "others"))) (arm PWild () (ELit LUnit))))) (EApp (EApp (EVar "tarjanSCCs") (EApp (EVar "M.keys") (EVar "edges"))) (EVar "edges"))))))
(DTypeSig false "insertBound" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar")))))))))
(DFunDef false "insertBound" ((PVar "cell") (PVar "lower") (PVar "cells")) (EBlock (DoLet false false (PVar "lowers") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "snd")) (EApp (EApp (EVar "M.get") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "cells")))) (DoLet false false (PVar "bounded") (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "authvarId") (EVar "cell"))) (ETuple (EVar "cell") (EBinOp "::" (EVar "lower") (EVar "lowers")))) (EVar "cells"))) (DoExpr (EIf (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "lower"))) (EVar "bounded")) (EVar "bounded") (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "authvarId") (EVar "lower"))) (ETuple (EVar "lower") (EListLit))) (EVar "bounded"))))))
(DTypeSig false "idOfVertex" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "idOfVertex" ((PVar "idOfName") (PVar "name")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "missing authority vertex name"))) (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "idOfName"))))
(DTypeSig false "isVar" (TyFun (TyCon "Int") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "isVar" ((PVar "id") (PCon "AVar" (PVar "cell"))) (EBinOp "==" (EApp (EVar "authvarId") (EVar "cell")) (EVar "id")))
(DFunDef false "isVar" (PWild PWild) (EVar "False"))
(DTypeSig false "checkAuthorities" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "AuthWanted") (TyVar "c")))) (TyApp (TyCon "List") (TyApp (TyCon "SummaryFailure") (TyVar "c"))))))))))))
(DFunDef false "checkAuthorities" ((PVar "solver") (PVar "scope") (PVar "rigid") (PVar "outward") (PVar "binder") (PVar "leaving") (PVar "eligible")) (EBlock (DoLet false false (PVar "wanteds") (EApp (EVar "reverseL") (EFieldAccess (EFieldAccess (EVar "scope") "essAuthorities") "value"))) (DoLet false false (PVar "keep") (EApp (EApp (EVar "keptResidual") (EApp (EApp (EVar "outsideAuth") (EVar "scope")) (EVar "outward"))) (EVar "eligible"))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "filterMap") (EVar "keep")) (EVar "wanteds"))) (DoLet false false (PVar "decided") (EApp (EApp (EVar "filter") (ELam ((PVar "w")) (EApp (EVar "isNone") (EApp (EVar "keep") (EVar "w"))))) (EVar "wanteds"))) (DoExpr (ETuple (EApp (EApp (EVar "distinctResiduals") (EVar "kept")) (EVar "M.empty")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "decideAuthorities") (EVar "solver")) (EVar "scope")) (EVar "rigid")) (EVar "outward")) (EVar "binder")) (EVar "leaving")) (EVar "decided"))))))
(DTypeSig false "distinctResiduals" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "AuthWanted") (TyVar "c")))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c")))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "AuthWanted") (TyVar "c")))))))
(DFunDef false "distinctResiduals" ((PList) PWild) (EListLit))
(DFunDef false "distinctResiduals" ((PCons (PTuple (PVar "members") (PVar "w")) (PVar "rest")) (PVar "seen")) (EBlock (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "relationSideKey") (EFieldAccess (EVar "w") "awLower")))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "relationSideKey") (EFieldAccess (EVar "w") "awUpper")))) (ELit (LString "")))) (DoLet false false (PVar "alike") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "key")) (EVar "seen")))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (EApp (EVar "sameRelation") (EVar "w"))) (EVar "alike")) (EApp (EApp (EVar "distinctResiduals") (EVar "rest")) (EVar "seen")) (EBinOp "::" (ETuple (EVar "members") (EVar "w")) (EApp (EApp (EVar "distinctResiduals") (EVar "rest")) (EApp (EApp (EApp (EVar "M.insert") (EVar "key")) (EBinOp "::" (EVar "w") (EVar "alike"))) (EVar "seen"))))))))
(DTypeSig false "relationSideKey" (TyFun (TyCon "Authority") (TyCon "String")))
(DFunDef false "relationSideKey" ((PVar "q")) (EApp (EApp (EVar "renderAuthorityWith") (ELam ((PVar "cell")) (EBinOp "++" (EBinOp "++" (ELit (LString "k")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "authvarId") (EVar "cell"))))) (ELit (LString ""))))) (EVar "q")))
(DTypeSig false "sameRelation" (TyFun (TyApp (TyCon "AuthWanted") (TyVar "c")) (TyFun (TyApp (TyCon "AuthWanted") (TyVar "c")) (TyCon "Bool"))))
(DFunDef false "sameRelation" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "a") "awExact") (EFieldAccess (EVar "b") "awExact")) (EApp (EApp (EVar "sameAuthority") (EFieldAccess (EVar "a") "awLower")) (EFieldAccess (EVar "b") "awLower"))) (EApp (EApp (EVar "sameAuthority") (EFieldAccess (EVar "a") "awUpper")) (EFieldAccess (EVar "b") "awUpper"))))
(DTypeSig false "sameAuthority" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "sameAuthority" ((PVar "p") (PVar "q")) (EBinOp "&&" (EApp (EApp (EVar "authSubN") (EVar "p")) (EVar "q")) (EApp (EApp (EVar "authSubN") (EVar "q")) (EVar "p"))))
(DTypeSig false "keptResidual" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "AuthWanted") (TyVar "c")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "AuthWanted") (TyVar "c"))))))))
(DFunDef false "keptResidual" ((PVar "outside") (PVar "eligible") (PVar "w")) (EBlock (DoLet false false (PTuple (PVar "lo") (PVar "lowerVars")) (EApp (EVar "authNormVars") (EFieldAccess (EVar "w") "awLower"))) (DoLet false false (PTuple (PVar "hi") (PVar "upperVars")) (EApp (EVar "authNormVars") (EFieldAccess (EVar "w") "awUpper"))) (DoLet false false (PVar "cells") (EBinOp "++" (EVar "lowerVars") (EVar "upperVars"))) (DoLet false true (PVar "isKept") (ELam ((PVar "c")) (EBinOp "||" (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "c"))) (EVar "eligible")) (EApp (EVar "outside") (EVar "c"))))) (DoExpr (EMatch (EApp (EApp (EVar "filterMap") (ELam ((PVar "c")) (EApp (EApp (EVar "M.get") (EApp (EVar "authvarId") (EVar "c"))) (EVar "eligible")))) (EVar "cells")) (arm (PCons (PVar "members") PWild) ((GBool (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EApp (EVar "proven") (EVar "w")) (EVar "lo")) (EVar "hi"))) (EApp (EApp (EVar "allList") (EVar "isKept")) (EVar "cells"))))) (EBlock (DoLet false false (PVar "kept") (ERecordCreate "AuthWanted" ((fa "awLower" (EVar "lo")) (fa "awUpper" (EVar "hi")) (fa "awContext" (EFieldAccess (EVar "w") "awContext")) (fa "awLabel" (EFieldAccess (EVar "w") "awLabel")) (fa "awExact" (EFieldAccess (EVar "w") "awExact")) (fa "awResidualOf" (EFieldAccess (EVar "w") "awResidualOf")) (fa "awStated" (EFieldAccess (EVar "w") "awStated")) (fa "awReadFrom" (EFieldAccess (EVar "w") "awReadFrom"))))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "members") (EVar "kept")))))) (arm PWild () (EVar "None"))))))
(DTypeSig false "decideAuthorities" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c"))) (TyApp (TyCon "List") (TyApp (TyCon "SummaryFailure") (TyVar "c")))))))))))
(DFunDef false "decideAuthorities" ((PVar "solver") (PVar "scope") (PVar "rigid") (PVar "outward") (PVar "binder") (PVar "leaves") (PVar "wanteds")) (EApp (EApp (EVar "distinctFailures") (ELam (PWild) (ELit (LString "")))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "w")) (EBlock (DoLet false false (PTuple (PVar "lo") (PVar "lowerVars")) (EApp (EVar "authNormVars") (EFieldAccess (EVar "w") "awLower"))) (DoLet false false (PTuple (PVar "hi") (PVar "upperVars")) (EApp (EVar "authNormVars") (EFieldAccess (EVar "w") "awUpper"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "proven") (EVar "w")) (EVar "lo")) (EVar "hi")) (EListLit) (EBlock (DoLet false false (PVar "leaving") (EApp (EApp (EVar "filter") (EVar "leaves")) (EBinOp "++" (EVar "lowerVars") (EVar "upperVars")))) (DoLet false false (PVar "moved") (EIf (EApp (EVar "isEmptyL") (EVar "leaving")) (EVar "w") (EApp (EApp (EApp (EApp (EVar "withoutLeaving") (EVar "leaving")) (EVar "w")) (EVar "lo")) (EVar "hi")))) (DoLet false false (PTuple (PVar "outLo") (PVar "outLowerVars")) (EApp (EVar "authNormVars") (EFieldAccess (EVar "moved") "awLower"))) (DoLet false false (PTuple (PVar "outHi") (PVar "outUpperVars")) (EApp (EVar "authNormVars") (EFieldAccess (EVar "moved") "awUpper"))) (DoLet false false (PVar "cells") (EBinOp "++" (EVar "outLowerVars") (EVar "outUpperVars"))) (DoLet false false (PVar "transferable") (EBinOp "&&" (EBinOp "||" (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "c"))) (EVar "outward")))) (EVar "cells")) (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "outerFlexibleAuth") (EVar "scope")) (EVar "rigid"))) (EVar "cells"))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "binder")) (EVar "cells"))))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "leaving")) (EApp (EApp (EApp (EVar "proven") (EVar "moved")) (EVar "outLo")) (EVar "outHi"))) (EListLit) (EIf (EVar "transferable") (EBlock (DoLet false false (PVar "owed") (ERecordUpdate (EVar "moved") ((fa "awLower" (EVar "outLo"))))) (DoExpr (EMatch (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value") (arm (PCons PWild (PCons (PVar "parent") PWild)) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "parent") "essAuthorities")) (EBinOp "::" (EVar "owed") (EFieldAccess (EFieldAccess (EVar "parent") "essAuthorities") "value")))) (arm PWild () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "solver") "essRoot")) (EBinOp "::" (EVar "owed") (EFieldAccess (EFieldAccess (EVar "solver") "essRoot") "value")))))) (DoExpr (EListLit))) (EListLit (EApp (EApp (EApp (EApp (EVar "unprovenFailure") (EVar "wanteds")) (EVar "w")) (EVar "lo")) (EVar "hi")))))))))))) (EVar "wanteds"))))
(DTypeSig false "leavingScope" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "ScopeRoles") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")))))
(DFunDef false "leavingScope" ((PVar "rigid") (PVar "roles") (PVar "cell")) (EMatch (ETuple (EFieldAccess (EVar "roles") "rlRigidAfter") (EUnOp "!" (EVar "cell"))) (arm (PTuple (PCon "Some" (PVar "after")) (PCon "AUnbound" (PVar "id") PWild PWild PWild PWild)) () (EBinOp "&&" (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "rigid")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "after"))))) (arm PWild () (EVar "False"))))
(DTypeSig false "withoutLeaving" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyFun (TyApp (TyCon "AuthWanted") (TyVar "c")) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "AuthWanted") (TyVar "c")))))))
(DFunDef false "withoutLeaving" ((PVar "leaving") (PVar "w") (PVar "lo") (PVar "hi")) (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "cell")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "authvarId") (EVar "cell"))) (ELit LUnit)) (EVar "acc")))) (EVar "M.empty")) (EVar "leaving"))) (DoLet false false (PVar "unheld") (EApp (EApp (EVar "filter") (ELam ((PVar "m")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "proven") (EVar "w")) (EVar "m")) (EVar "hi"))))) (EApp (EVar "authElements") (EVar "lo")))) (DoExpr (ERecordUpdate (EVar "w") ((fa "awLower" (EApp (EApp (EApp (EVar "readingAs") (ELam ((PVar "cell")) (EApp (EVar "authTop") (EApp (EVar "authvarDomain") (EVar "cell"))))) (EVar "ids")) (EApp (EVar "authJoinAll") (EVar "unheld")))) (fa "awUpper" (EApp (EApp (EApp (EVar "readingAs") (ELam (PWild) (EApp (EVar "AJoin") (EListLit)))) (EVar "ids")) (EVar "hi"))) (fa "awStated" (EApp (EVar "Some") (EApp (EApp (EVar "optionOr") (ETuple (EVar "lo") (EFieldAccess (EVar "w") "awUpper"))) (EFieldAccess (EVar "w") "awStated")))))))))
(DTypeSig false "readingAs" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Authority")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "Authority") (TyCon "Authority")))))
(DFunDef false "readingAs" ((PVar "reading") (PVar "ids") (PVar "q")) (ELetGroup ((lgb "go" (clause ((PVar "term")) (EMatch (EApp (EVar "authNorm") (EVar "term")) (arm (PCon "AVar" (PVar "cell")) () (EIf (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "ids")) (EApp (EVar "reading") (EVar "cell")) (EApp (EVar "AVar") (EVar "cell")))) (arm (PCon "AJoin" (PVar "ms")) () (EApp (EVar "authJoinAll") (EApp (EApp (EVar "map") (EVar "go")) (EVar "ms")))) (arm (PCon "AProduct" (PVar "axes")) () (EApp (EVar "authNorm") (EApp (EVar "AProduct") (EApp (EApp (EVar "map") (ELam ((PVar "a")) (ETuple (EApp (EVar "fst") (EVar "a")) (EApp (EVar "go") (EApp (EVar "snd") (EVar "a")))))) (EVar "axes"))))) (arm (PAs "c" (PCon "AConst" PWild)) () (EVar "c")))))) (EApp (EVar "go") (EVar "q"))))
(DTypeSig false "distinctFailures" (TyFun (TyFun (TyVar "c") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "SummaryFailure") (TyVar "c"))) (TyApp (TyCon "List") (TyApp (TyCon "SummaryFailure") (TyVar "c"))))))
(DFunDef false "distinctFailures" ((PVar "site") (PVar "failures")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EListLit)) (clause ((PCons (PVar "f") (PVar "rest")) (PVar "seen")) (EMatch (EFieldAccess (EVar "f") "esfAuthority") (arm (PCon "Some" (PTuple (PVar "lo") (PVar "hi"))) () (EBlock (DoLet false false (PVar "a") (EApp (EVar "relationSideKey") (EVar "lo"))) (DoLet false false (PVar "b") (EApp (EVar "relationSideKey") (EVar "hi"))) (DoLet false false (PVar "pair") (EIf (EApp (EVar "not") (EFieldAccess (EVar "f") "esfExact")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString ""))) (EIf (EBinOp "<=" (EVar "a") (EVar "b")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "=")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "=")) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "")))))) (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "site") (EFieldAccess (EVar "f") "esfContext")))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "pair"))) (ELit (LString "")))) (DoExpr (EIf (EApp (EApp (EVar "M.has") (EVar "key")) (EVar "seen")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen")) (EBinOp "::" (EVar "f") (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "M.insert") (EVar "key")) (ELit LUnit)) (EVar "seen")))))))) (arm (PCon "None") () (EBinOp "::" (EVar "f") (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen")))))))) (EApp (EApp (EVar "go") (EVar "failures")) (EVar "M.empty"))))
(DTypeSig true "closeRootAuthorities" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Authority") (TyCon "Authority"))) (TyFun (TyFun (TyVar "c") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "SummaryFailure") (TyVar "c")))))))))
(DFunDef false "closeRootAuthorities" ((PVar "solver") (PVar "rigid") (PVar "exported") (PVar "widen") (PVar "site")) (EBlock (DoLet false false (PVar "wanteds") (EApp (EVar "reverseL") (EFieldAccess (EFieldAccess (EVar "solver") "essRoot") "value"))) (DoLet false false (PVar "owned") (ELam ((PVar "cell")) (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "rigid")) (EApp (EVar "isClosedLevel") (EApp (EVar "authvarLevel") (EVar "cell"))))))) (DoExpr (EApp (EApp (EVar "solveAuthorities") (ERecordCreate "AuthSolve" ((fa "asOwned" (EVar "owned")) (fa "asFixed" (ELam ((PVar "cell")) (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "rigid")))) (fa "asHeld" (EVar "M.empty")) (fa "asDefaultable" (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EVar "owned") (EVar "cell")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "exported")))))) (fa "asOwed" (ELam ((PVar "cell")) (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "exported")))) (fa "asWiden" (EVar "widen"))))) (EVar "wanteds"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "solver") "essRoot")) (EListLit))) (DoExpr (EApp (EApp (EVar "distinctFailures") (EVar "site")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "w")) (EBlock (DoLet false false (PVar "lo") (EApp (EVar "authNorm") (EFieldAccess (EVar "w") "awLower"))) (DoLet false false (PVar "hi") (EApp (EVar "authNorm") (EFieldAccess (EVar "w") "awUpper"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "proven") (EVar "w")) (EVar "lo")) (EVar "hi")) (EListLit) (EListLit (EApp (EApp (EApp (EApp (EVar "unprovenFailure") (EVar "wanteds")) (EVar "w")) (EVar "lo")) (EVar "hi")))))))) (EVar "wanteds"))))))
(DTypeSig false "proven" (TyFun (TyApp (TyCon "AuthWanted") (TyVar "c")) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Bool")))))
(DFunDef false "proven" ((PVar "w") (PVar "lo") (PVar "hi")) (EBinOp "&&" (EApp (EApp (EVar "authSubN") (EVar "lo")) (EVar "hi")) (EBinOp "||" (EApp (EVar "isSome") (EFieldAccess (EVar "w") "awLabel")) (EApp (EVar "isNone") (EApp (EApp (EVar "pathReadingUnmet") (EVar "lo")) (EVar "hi"))))))
(DTypeSig false "beyondFor" (TyFun (TyApp (TyCon "AuthWanted") (TyVar "c")) (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "Authority")))))
(DFunDef false "beyondFor" ((PVar "w") (PVar "bound")) (EMatch (EFieldAccess (EVar "w") "awLabel") (arm (PCon "Some" PWild) () (EApp (EApp (EVar "authBeyond") (EFieldAccess (EVar "w") "awLower")) (EVar "bound"))) (arm (PCon "None") () (EBinOp "++" (EApp (EApp (EVar "authBeyond") (EFieldAccess (EVar "w") "awLower")) (EVar "bound")) (EApp (EApp (EVar "authPathBeyond") (EFieldAccess (EVar "w") "awLower")) (EVar "bound"))))))
(DTypeSig false "unprovenFailure" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c"))) (TyFun (TyApp (TyCon "AuthWanted") (TyVar "c")) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "SummaryFailure") (TyVar "c")))))))
(DFunDef false "unprovenFailure" ((PVar "wanteds") (PVar "w") (PVar "lo") (PVar "hi")) (EMatch (EFieldAccess (EVar "w") "awStated") (arm (PCon "Some" (PTuple (PVar "statedLo") (PVar "statedHi"))) () (EBlock (DoLet false false (PVar "stated") (ERecordUpdate (EVar "w") ((fa "awUpper" (EVar "statedHi")) (fa "awStated" (EVar "None"))))) (DoExpr (EApp (EApp (EApp (EVar "authorityFailure") (EVar "stated")) (EApp (EVar "authNorm") (EVar "statedLo"))) (EApp (EVar "authNorm") (EVar "statedHi")))))) (arm (PCon "None") () (EMatch (ETuple (EFieldAccess (EVar "w") "awLabel") (EFieldAccess (EVar "w") "awExact") (EApp (EApp (EVar "pathReadingUnmet") (EVar "lo")) (EVar "hi"))) (arm (PTuple (PCon "None") (PCon "False") (PCon "Some" (PVar "asPath"))) () (EApp (EApp (EApp (EVar "authorityFailure") (EVar "w")) (EVar "lo")) (EVar "asPath"))) (arm PWild () (EBlock (DoLet false false (PVar "failure") (EApp (EApp (EApp (EVar "authorityFailure") (EVar "w")) (EVar "lo")) (EVar "hi"))) (DoExpr (ERecordUpdate (EVar "failure") ((fa "esfForeign" (EApp (EApp (EApp (EVar "foreignLower") (EVar "wanteds")) (EFieldAccess (EVar "w") "awLower")) (EVar "lo"))))))))))))
(DTypeSig false "foreignLower" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c"))) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyCon "Authority"))))))
(DFunDef false "foreignLower" ((PVar "wanteds") (PVar "lower") (PVar "solved")) (ELetGroup ((lgb "isForeign" (clause ((PVar "p")) (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "authOrder") (EVar "p"))) (EBinOp "/=" (EApp (EVar "authOrder") (EVar "p")) (EApp (EVar "authOrder") (EVar "solved")))))) (lgb "go" (clause (PWild (PList)) (EVar "None")) (clause ((PVar "seen") (PCons (PCon "AVar" (PVar "cell")) (PVar "rest"))) (EIf (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "seen")) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "below") (EBinOp "|>" (EBinOp "|>" (EVar "wanteds") (EApp (EVar "filter") (ELam ((PVar "w")) (EApp (EApp (EVar "isVar") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EVar "w") "awUpper"))))) (EApp (EVar "flatMap") (ELam ((PVar "w")) (EBinOp "++" (EApp (EVar "toList") (EFieldAccess (EVar "w") "awReadFrom")) (EListLit (EFieldAccess (EVar "w") "awLower"))))))) (DoExpr (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "authvarId") (EVar "cell"))) (ELit LUnit)) (EVar "seen"))) (EBinOp "++" (EVar "below") (EVar "rest"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))) (clause ((PVar "seen") (PCons (PCon "AJoin" (PVar "ms")) (PVar "rest"))) (EApp (EApp (EVar "go") (EVar "seen")) (EBinOp "++" (EVar "ms") (EVar "rest")))) (clause ((PVar "seen") (PCons (PAs "p" (POr (PCon "AConst" PWild) (PCon "AProduct" PWild))) (PVar "rest"))) (EIf (EApp (EVar "isForeign") (EVar "p")) (EApp (EVar "Some") (EVar "p")) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")))))) (EIf (EApp (EVar "authIsTop") (EVar "solved")) (EApp (EApp (EVar "go") (EVar "M.empty")) (EListLit (EVar "lower"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "withoutRootRows" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))) (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))))))))
(DFunDef false "withoutRootRows" ((PVar "solver") (PVar "scope") (PVar "frozen") (PVar "relations")) (EMatch (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value") (arm (PCons PWild (PCons PWild PWild)) () (EVar "relations")) (arm PWild () (EBlock (DoLet false false (PVar "isRoot") (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EApp (EVar "outerLeaf") (EVar "scope")) (EVar "cell")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "frozen")))))) (DoLet false true (PVar "owedToRoot") (ELam ((PVar "rel")) (EBinOp "&&" (EApp (EVar "summaryFreeRelation") (EVar "rel")) (EApp (EApp (EVar "anyList") (EVar "isRoot")) (EBinOp "++" (EApp (EVar "snd") (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrLower"))) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrUpper")))))))) (DoExpr (EMatch (EApp (EApp (EVar "filter") (EVar "owedToRoot")) (EVar "relations")) (arm (PList) () (EVar "relations")) (arm (PVar "owed") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "solver") "essRootRows")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "rel")) (EBinOp "::" (EVar "rel") (EVar "acc")))) (EFieldAccess (EFieldAccess (EVar "solver") "essRootRows") "value")) (EVar "owed")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "solver") "essRootChoices")) (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "acc") (PVar "id") (PVar "cell")) (EIf (EApp (EVar "isRoot") (EVar "cell")) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (EVar "cell")) (EVar "acc")) (EVar "acc")))) (EFieldAccess (EFieldAccess (EVar "solver") "essRootChoices") "value")) (EFieldAccess (EFieldAccess (EVar "scope") "essExistentials") "value")))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "rel")) (EApp (EVar "not") (EApp (EVar "owedToRoot") (EVar "rel"))))) (EVar "relations")))))))))))
(DTypeSig true "relatedAuths" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Authvar")))))))
(DFunDef false "relatedAuths" ((PVar "solver") (PVar "cells") (PVar "owned")) (EBlock (DoLet false false (PVar "joined") (EApp (EApp (EVar "map") (ELam ((PVar "w")) (EApp (EApp (EVar "filter") (EVar "owned")) (EBinOp "++" (EApp (EVar "authVars") (EFieldAccess (EVar "w") "awLower")) (EApp (EVar "authVars") (EFieldAccess (EVar "w") "awUpper")))))) (EFieldAccess (EFieldAccess (EApp (EVar "currentScope") (EVar "solver")) "essAuthorities") "value"))) (DoLet false false (PVar "edges") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "group")) (EApp (EApp (EVar "linkIds") (EApp (EApp (EVar "map") (EVar "authvarId")) (EVar "group"))) (EVar "acc")))) (EVar "M.empty")) (EVar "joined"))) (DoLet false false (PVar "reached") (EApp (EApp (EApp (EVar "componentOf") (EVar "edges")) (EApp (EVar "M.keys") (EVar "cells"))) (EVar "M.empty"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "cell")) (EIf (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "reached")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "cell")) (EVar "acc")) (EVar "acc")))) (EVar "cells")) (EApp (EApp (EVar "flatMap") (EVar "identity")) (EVar "joined"))))))
(DTypeSig true "aboveDeclared" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Bool")) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyTuple (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "aboveDeclared" ((PVar "solver") (PVar "declaredRow") (PVar "declaredAuth")) (EBlock (DoLet false false (PVar "scope") (EApp (EVar "currentScope") (EVar "solver"))) (DoLet false false (PVar "rows") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "rel")) (ETuple (EApp (EVar "snd") (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrLower"))) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrUpper")))))) (EFieldAccess (EFieldAccess (EVar "scope") "essRelations") "value")) (EApp (EApp (EVar "map") (ELam ((PVar "node")) (ETuple (EApp (EApp (EVar "flatMap") (EBinOp "<<" (EVar "snd") (EVar "rowFlat"))) (EFieldAccess (EFieldAccess (EVar "node") "esnLowers") "value")) (EListLit (EFieldAccess (EVar "node") "esnCell"))))) (EApp (EVar "M.values") (EFieldAccess (EFieldAccess (EVar "scope") "essNodes") "value"))))) (DoLet false false (PVar "auths") (EApp (EApp (EVar "map") (ELam ((PVar "w")) (ETuple (EApp (EVar "authVars") (EFieldAccess (EVar "w") "awLower")) (EApp (EVar "authVars") (EFieldAccess (EVar "w") "awUpper"))))) (EFieldAccess (EFieldAccess (EVar "scope") "essAuthorities") "value"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "idsAbove") (EVar "effvarId")) (EVar "declaredRow")) (EVar "rows")) (EApp (EApp (EApp (EVar "idsAbove") (EVar "authvarId")) (EVar "declaredAuth")) (EVar "auths"))))))
(DTypeSig false "idsAbove" (TyFun (TyFun (TyVar "v") (TyCon "Int")) (TyFun (TyFun (TyVar "v") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyVar "v")) (TyApp (TyCon "List") (TyVar "v")))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))
(DFunDef false "idsAbove" ((PVar "idOf") (PVar "starts") (PVar "bounds")) (EBlock (DoLet false true (PVar "flows") (ELam ((PTuple (PVar "lower") (PVar "upper"))) (EBlock (DoLet false false (PVar "covered") (EApp (EApp (EVar "map") (EVar "idOf")) (EVar "upper"))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "v")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "idOf") (EVar "v"))))) (EVar "covered"))))) (EVar "lower")))))) (DoLet false true (PVar "above") (ELam ((PVar "acc")) (ELam ((PAs "bound" (PTuple PWild (PVar "upper")))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "v")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "idOf") (EVar "v"))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "idOf")) (EVar "upper")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EApp (EVar "idOf") (EVar "v"))) (EVar "m"))))) (EVar "m")))) (EVar "acc")) (EApp (EVar "flows") (EVar "bound")))))) (DoLet false false (PVar "edges") (EApp (EApp (EApp (EVar "fold") (EVar "above")) (EVar "M.empty")) (EVar "bounds"))) (DoLet false false (PVar "first") (EApp (EApp (EVar "flatMap") (ELam ((PVar "bound")) (EIf (EApp (EApp (EVar "anyList") (EVar "starts")) (EApp (EVar "flows") (EVar "bound"))) (EApp (EApp (EVar "map") (EVar "idOf")) (EApp (EVar "snd") (EVar "bound"))) (EListLit)))) (EVar "bounds"))) (DoExpr (EApp (EApp (EApp (EVar "componentOf") (EVar "edges")) (EVar "first")) (EVar "M.empty")))))
(DData Public "IndexBound" () ((variant "RowBound" (ConPos (TyCon "EffRow"))) (variant "AuthBound" (ConPos (TyCon "Authority")))) ())
(DTypeSig true "indexBounds" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyTuple (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "IndexBound"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "indexBounds" ((PVar "solver")) (EBlock (DoLet false false (PVar "scope") (EApp (EVar "currentScope") (EVar "solver"))) (DoLet false true (PVar "holding") (ELam ((PVar "ids")) (ELam ((PVar "held")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "id")) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (ELit LUnit)) (EVar "acc")))) (EVar "held")) (EVar "ids"))))) (DoLet false true (PVar "bounding") (ELam ((PVar "id")) (ELam ((PVar "bound")) (ELam ((PVar "bounds")) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (EBinOp "::" (EVar "bound") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "id")) (EVar "bounds"))))) (EVar "bounds")))))) (DoLet false true (PVar "rowIds") (ELam ((PVar "row")) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "cells")) (EApp (EVar "rowFlat") (EVar "row"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "map") (EVar "effvarId")) (EVar "cells")) (EApp (EApp (EVar "flatMap") (EBinOp "<<" (EBinOp "<<" (EApp (EVar "map") (EVar "authvarId")) (EVar "authVars")) (EVar "atomAuth"))) (EVar "atoms"))))))) (DoLet false true (PVar "addRow") (ELam ((PTuple (PVar "bounds") (PVar "held"))) (ELam ((PVar "rel")) (EMatch (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrUpper")) (arm (PTuple (PList) (PList (PVar "cell"))) ((GBool (EApp (EVar "not") (EFieldAccess (EVar "rel") "esrExact")))) (ETuple (EApp (EApp (EApp (EVar "bounding") (EApp (EVar "effvarId") (EVar "cell"))) (EApp (EVar "RowBound") (EFieldAccess (EVar "rel") "esrLower"))) (EVar "bounds")) (EVar "held"))) (arm PWild () (EBlock (DoLet false false (PVar "below") (EIf (EFieldAccess (EVar "rel") "esrExact") (EApp (EVar "rowIds") (EFieldAccess (EVar "rel") "esrLower")) (EListLit))) (DoExpr (ETuple (EVar "bounds") (EApp (EApp (EVar "holding") (EBinOp "++" (EApp (EVar "rowIds") (EFieldAccess (EVar "rel") "esrUpper")) (EVar "below"))) (EVar "held")))))))))) (DoLet false true (PVar "addAuth") (ELam ((PTuple (PVar "bounds") (PVar "held"))) (ELam ((PVar "w")) (EMatch (EApp (EVar "authNorm") (EFieldAccess (EVar "w") "awUpper")) (arm (PCon "AVar" (PVar "cell")) ((GBool (EApp (EVar "not") (EFieldAccess (EVar "w") "awExact")))) (ETuple (EApp (EApp (EApp (EVar "bounding") (EApp (EVar "authvarId") (EVar "cell"))) (EApp (EVar "AuthBound") (EFieldAccess (EVar "w") "awLower"))) (EVar "bounds")) (EVar "held"))) (arm (PVar "upper") () (EBlock (DoLet false false (PVar "below") (EIf (EFieldAccess (EVar "w") "awExact") (EApp (EVar "authVars") (EFieldAccess (EVar "w") "awLower")) (EListLit))) (DoExpr (ETuple (EVar "bounds") (EApp (EApp (EVar "holding") (EApp (EApp (EVar "map") (EVar "authvarId")) (EBinOp "++" (EApp (EVar "authVars") (EVar "upper")) (EVar "below")))) (EVar "held")))))))))) (DoExpr (EApp (EApp (EApp (EVar "fold") (EVar "addAuth")) (EApp (EApp (EApp (EVar "fold") (EVar "addRow")) (ETuple (EVar "M.empty") (EVar "M.empty"))) (EFieldAccess (EFieldAccess (EVar "scope") "essRelations") "value"))) (EFieldAccess (EFieldAccess (EVar "scope") "essAuthorities") "value")))))
(DTypeSig true "leaveChoices" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyCon "Unit"))))
(DFunDef false "leaveChoices" ((PVar "solver") (PVar "cells")) (EMatch (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value") (arm (PCons PWild (PCons (PVar "parent") PWild)) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "parent") "essExistentials")) (EApp (EApp (EVar "M.union") (EVar "cells")) (EFieldAccess (EFieldAccess (EVar "parent") "essExistentials") "value")))) (arm PWild () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "solver") "essRootChoices")) (EApp (EApp (EVar "M.union") (EVar "cells")) (EFieldAccess (EFieldAccess (EVar "solver") "essRootChoices") "value"))))))
(DTypeSig true "closeRootRows" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (TyFun (TyFun (TyCon "Atom") (TyCon "Atom")) (TyFun (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))) (TyFun (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyCon "List") (TyApp (TyCon "SummaryFailure") (TyVar "c")))))))))
(DFunDef false "closeRootRows" ((PVar "solver") (PVar "owned") (PVar "widen") (PVar "escape") (PVar "makeJoin")) (EBlock (DoLet false false (PVar "choices") (EFieldAccess (EFieldAccess (EVar "solver") "essRootChoices") "value")) (DoExpr (EMatch (EFieldAccess (EFieldAccess (EVar "solver") "essRootRows") "value") (arm (PList) ((GBool (EApp (EVar "M.isEmpty") (EVar "choices")))) (EListLit)) (arm (PVar "recorded") () (EBlock (DoLet false false (PVar "relations") (EApp (EVar "reverseL") (EVar "recorded"))) (DoLet false false (PVar "known") (EApp (EVar "owned") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "solver") "essRootRows")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "solver") "essRootChoices")) (EVar "M.empty"))) (DoLet false false (PVar "chosen") (EApp (EVar "leafSet") (EApp (EVar "snd") (EApp (EApp (EVar "rowFlatMembers") (EListLit)) (EApp (EVar "M.values") (EVar "choices")))))) (DoLet false false (PVar "isRoot") (ELam ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "EUnbound" (PVar "id") (PVar "level")) () (EBinOp "||" (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "known")) (EBinOp "&&" (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "chosen")) (EApp (EVar "not") (EApp (EVar "isClosedLevel") (EVar "level")))))) (arm PWild () (EVar "False"))))) (DoLet false false (PVar "nodes") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "cell")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "effvarId") (EVar "cell"))) (EApp (EVar "newWorkNode") (EVar "cell"))) (EVar "acc")))) (EVar "M.empty")) (EApp (EApp (EVar "filter") (EVar "isRoot")) (EBinOp "++" (EApp (EVar "snd") (EApp (EApp (EVar "rowFlatMembers") (EListLit)) (EApp (EVar "M.values") (EVar "choices")))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "rel")) (EBinOp "++" (EApp (EVar "snd") (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrLower"))) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrUpper")))))) (EVar "relations")))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "solveEquations") (ELit (LInt 0))) (EVar "nodes")) (EListLit)) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "rootBound") (EVar "isRoot")) (EVar "widen")) (EVar "makeJoin"))) (EVar "relations"))) (EVar "M.empty")) (EVar "escape")) (EVar "makeJoin")) (ELam (PWild) (EApp (EVar "panic") (ELit (LString "a module-level row has no borrowed residual"))))) (ELam (PWild (PVar "atom")) (EVar "atom")))) (DoExpr (EApp (EApp (EVar "map") (EVar "relationFailure")) (EApp (EApp (EVar "filter") (ELam ((PVar "rel")) (EApp (EVar "not") (EApp (EApp (EVar "relationProven") (EVar "escape")) (EVar "rel"))))) (EVar "relations"))))))))))
(DTypeSig false "rootBound" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Bool")) (TyFun (TyFun (TyCon "Atom") (TyCon "Atom")) (TyFun (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyApp (TyCon "RowRelation") (TyVar "c")) (TyApp (TyCon "RowRelation") (TyVar "c")))))))
(DFunDef false "rootBound" ((PVar "isRoot") (PVar "widen") (PVar "makeJoin") (PVar "rel")) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "cells")) (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrLower"))) (DoExpr (ERecordUpdate (EVar "rel") ((fa "esrLower" (EApp (EApp (EApp (EVar "rowOfCells") (EVar "makeJoin")) (EApp (EApp (EVar "map") (EVar "widen")) (EVar "atoms"))) (EApp (EApp (EVar "filter") (EVar "isRoot")) (EVar "cells")))))))))
(DTypeSig false "relationFailure" (TyFun (TyApp (TyCon "RowRelation") (TyVar "c")) (TyApp (TyCon "SummaryFailure") (TyVar "c"))))
(DFunDef false "relationFailure" ((PVar "rel")) (ERecordCreate "SummaryFailure" ((fa "esfLower" (EFieldAccess (EVar "rel") "esrLower")) (fa "esfUpper" (EFieldAccess (EVar "rel") "esrUpper")) (fa "esfExact" (EFieldAccess (EVar "rel") "esrExact")) (fa "esfContext" (EFieldAccess (EVar "rel") "esrContext")) (fa "esfAuthority" (EVar "None")) (fa "esfWrittenUpper" (EVar "None")) (fa "esfLabel" (EVar "None")) (fa "esfResidualOf" (EVar "None")) (fa "esfForeign" (EVar "None")))))
(DTypeSig false "authorityFailure" (TyFun (TyApp (TyCon "AuthWanted") (TyVar "c")) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "SummaryFailure") (TyVar "c"))))))
(DFunDef false "authorityFailure" ((PVar "w") (PVar "lo") (PVar "hi")) (ERecordCreate "SummaryFailure" ((fa "esfLower" (EApp (EApp (EVar "EffRow") (EListLit)) (EVar "None"))) (fa "esfUpper" (EApp (EApp (EVar "EffRow") (EListLit)) (EVar "None"))) (fa "esfExact" (EFieldAccess (EVar "w") "awExact")) (fa "esfContext" (EFieldAccess (EVar "w") "awContext")) (fa "esfAuthority" (EApp (EVar "Some") (ETuple (EVar "lo") (EVar "hi")))) (fa "esfWrittenUpper" (EApp (EVar "Some") (EFieldAccess (EVar "w") "awUpper"))) (fa "esfLabel" (EFieldAccess (EVar "w") "awLabel")) (fa "esfResidualOf" (EFieldAccess (EVar "w") "awResidualOf")) (fa "esfForeign" (EVar "None")))))
(DTypeSig false "outerLeaf" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Bool"))))
(DFunDef false "outerLeaf" ((PVar "scope") (PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "EUnbound" (PVar "id") (PVar "level")) () (EBinOp "||" (EBinOp "<" (EVar "level") (EFieldAccess (EVar "scope") "essLevel")) (EBinOp "<=" (EVar "id") (EFieldAccess (EVar "scope") "essEffvarFloor")))) (arm PWild () (EVar "False"))))
(DTypeSig false "outerRelationLeaves" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "outerRelationLeaves" ((PVar "scope") (PVar "relations")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "rel")) (EApp (EApp (EApp (EVar "outerLeavesInto") (EVar "scope")) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrUpper")))) (EApp (EApp (EApp (EVar "outerLeavesInto") (EVar "scope")) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrLower")))) (EVar "acc"))))) (EVar "M.empty")) (EVar "relations")))
(DTypeSig false "outerLeavesInto" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))
(DFunDef false "outerLeavesInto" ((PVar "scope") (PVar "cells") (PVar "acc")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "ids") (PVar "cell")) (EIf (EApp (EApp (EVar "outerLeaf") (EVar "scope")) (EVar "cell")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "effvarId") (EVar "cell"))) (ELit LUnit)) (EVar "ids")) (EVar "ids")))) (EVar "acc")) (EVar "cells")))
(DData Private "TransferWork" () ((variant "TransferWork" (ConNamed (field "etwRows" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "etwUsers" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))) (field "etwSelected" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "etwSeen" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))) ())
(DTypeSig false "relationRoots" (TyFun (TyApp (TyCon "RowRelation") (TyVar "c")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "relationRoots" ((PVar "rel")) (EApp (EApp (EVar "leafSetGo") (EApp (EVar "snd") (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrUpper")))) (EApp (EVar "leafSet") (EApp (EVar "snd") (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrLower"))))))
(DTypeSig false "indexTransferRelations" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "TransferWork"))))))
(DFunDef false "indexTransferRelations" ((PList) PWild (PVar "rows") (PVar "users")) (ERecordCreate "TransferWork" ((fa "etwRows" (EVar "rows")) (fa "etwUsers" (EVar "users")) (fa "etwSelected" (EApp (EVar "Ref") (EVar "M.empty"))) (fa "etwSeen" (EApp (EVar "Ref") (EVar "M.empty"))))))
(DFunDef false "indexTransferRelations" ((PCons (PVar "rel") (PVar "rest")) (PVar "id") (PVar "rows") (PVar "users")) (EBlock (DoLet false false (PVar "roots") (EApp (EVar "relationRoots") (EVar "rel"))) (DoLet false false (PVar "users2") (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "acc") (PVar "root") PWild) (EApp (EApp (EApp (EVar "M.insert") (EVar "root")) (EBinOp "::" (EVar "id") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "root")) (EVar "acc"))))) (EVar "acc")))) (EVar "users")) (EVar "roots"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "indexTransferRelations") (EVar "rest")) (EBinOp "+" (EVar "id") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (EVar "roots")) (EVar "rows"))) (EVar "users2")))))
(DTypeSig false "selectTransferRows" (TyFun (TyCon "TransferWork") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "selectTransferRows" (PWild (PList)) (ELit LUnit))
(DFunDef false "selectTransferRows" ((PVar "work") (PCons (PVar "root") (PVar "rest"))) (EIf (EApp (EApp (EVar "M.has") (EVar "root")) (EFieldAccess (EFieldAccess (EVar "work") "etwSeen") "value")) (EApp (EApp (EVar "selectTransferRows") (EVar "work")) (EVar "rest")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "work") "etwSeen")) (EApp (EApp (EApp (EVar "M.insert") (EVar "root")) (ELit LUnit)) (EFieldAccess (EFieldAccess (EVar "work") "etwSeen") "value")))) (DoLet false false (PVar "next") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "pending") (PVar "id")) (EIf (EApp (EApp (EVar "M.has") (EVar "id")) (EFieldAccess (EFieldAccess (EVar "work") "etwSelected") "value")) (EVar "pending") (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "work") "etwSelected")) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (ELit LUnit)) (EFieldAccess (EFieldAccess (EVar "work") "etwSelected") "value")))) (DoExpr (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "acc") (PVar "key") PWild) (EBinOp "::" (EVar "key") (EVar "acc")))) (EVar "pending")) (EApp (EApp (EVar "optionOr") (EVar "M.empty")) (EApp (EApp (EVar "M.get") (EVar "id")) (EFieldAccess (EVar "work") "etwRows"))))))))) (EVar "rest")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "root")) (EFieldAccess (EVar "work") "etwUsers"))))) (DoExpr (EApp (EApp (EVar "selectTransferRows") (EVar "work")) (EVar "next"))))))
(DTypeSig false "transferAllowanceRelations" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "RowRelation") (TyVar "c")) (TyApp (TyCon "RowRelation") (TyVar "c")))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))) (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))))))))
(DFunDef false "transferAllowanceRelations" ((PVar "solver") (PVar "publish") (PVar "outward") (PVar "relations")) (EMatch (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value") (arm (PCons (PVar "scope") (PCons (PVar "parent") PWild)) () (EIf (EApp (EVar "M.isEmpty") (EVar "outward")) (EVar "relations") (EBlock (DoLet false false (PVar "work") (EApp (EApp (EApp (EApp (EVar "indexTransferRelations") (EVar "relations")) (ELit (LInt 0))) (EVar "M.empty")) (EVar "M.empty"))) (DoExpr (EApp (EApp (EVar "selectTransferRows") (EVar "work")) (EApp (EVar "M.keys") (EVar "outward")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "partitionTransferred") (EVar "scope")) (EVar "parent")) (EVar "publish")) (EFieldAccess (EFieldAccess (EVar "work") "etwSelected") "value")) (ELit (LInt 0))) (EVar "relations")))))) (arm PWild () (EVar "relations"))))
(DTypeSig false "partitionTransferred" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "RowRelation") (TyVar "c")) (TyApp (TyCon "RowRelation") (TyVar "c")))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))) (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))))))))))
(DFunDef false "partitionTransferred" ((PVar "scope") (PVar "parent") (PVar "publish") (PVar "selected") (PVar "id0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "id") (PCons (PVar "rel") (PVar "rest"))) (EIf (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "selected")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "handOutward") (EVar "scope")) (EVar "parent")) (EVar "publish")) (EVar "rel"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "id") (ELit (LInt 1)))) (EVar "rest")))) (EBinOp "::" (EVar "rel") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "id") (ELit (LInt 1)))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EVar "id0")) (EVar "xs0"))))
(DTypeSig false "handOutward" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "RowRelation") (TyVar "c")) (TyApp (TyCon "RowRelation") (TyVar "c")))) (TyFun (TyApp (TyCon "RowRelation") (TyVar "c")) (TyCon "Unit"))))))
(DFunDef false "handOutward" ((PVar "scope") (PVar "parent") (PVar "publish") (PVar "rel")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam (PWild (PVar "id") PWild) (EMatch (EApp (EApp (EVar "M.get") (EVar "id")) (EFieldAccess (EFieldAccess (EVar "scope") "essExistentials") "value")) (arm (PCon "Some" (PVar "cell")) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "parent") "essExistentials")) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (EVar "cell")) (EFieldAccess (EFieldAccess (EVar "parent") "essExistentials") "value")))) (arm (PCon "None") () (ELit LUnit))))) (ELit LUnit)) (EApp (EVar "relationRoots") (EVar "rel")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "parent") "essRelations")) (EBinOp "::" (EApp (EApp (EVar "publish") (EFieldAccess (EVar "parent") "essLevel")) (EVar "rel")) (EFieldAccess (EFieldAccess (EVar "parent") "essRelations") "value"))))))
(DTypeSig false "publishedRelation" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))) (TyFun (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "RowRelation") (TyVar "c")) (TyApp (TyCon "RowRelation") (TyVar "c"))))))))))
(DFunDef false "publishedRelation" ((PVar "scope") (PVar "protected") (PVar "rigidAuths") (PVar "escape") (PVar "makeJoin") (PVar "level") (PVar "rel")) (EBlock (DoLet false false (PTuple (PVar "lowerAtoms") (PVar "lowerCells")) (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrLower"))) (DoLet false false (PTuple (PVar "upperAtoms") (PVar "upperCells")) (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrUpper"))) (DoLet false false (PVar "hasOwnTail") (EApp (EApp (EVar "anyList") (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EApp (EVar "M.has") (EApp (EVar "effvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EVar "scope") "essExistentials") "value")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "protected")))))) (EVar "upperCells"))) (DoLet false false (PVar "dropped") (ELam ((PVar "atom")) (EApp (EApp (EVar "anyList") (ELam ((PVar "cell")) (EBinOp "&&" (EBinOp ">" (EApp (EVar "authvarId") (EVar "cell")) (EFieldAccess (EVar "scope") "essEffvarFloor")) (EBinOp "||" (EVar "hasOwnTail") (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "rigidAuths")))))) (EApp (EVar "authVars") (EApp (EVar "atomAuth") (EVar "atom")))))) (DoLet false false (PTuple (PVar "lower") (PVar "upper")) (EIf (EApp (EApp (EVar "anyList") (EVar "dropped")) (EVar "upperAtoms")) (ETuple (EApp (EApp (EApp (EVar "rowOfCells") (EVar "makeJoin")) (EApp (EApp (EApp (EVar "escape") (EFieldAccess (EVar "rel") "esrExact")) (EVar "lowerAtoms")) (EVar "upperAtoms"))) (EVar "lowerCells")) (EApp (EApp (EApp (EVar "rowOfCells") (EVar "makeJoin")) (EApp (EApp (EVar "filter") (ELam ((PVar "atom")) (EApp (EVar "not") (EApp (EVar "dropped") (EVar "atom"))))) (EVar "upperAtoms"))) (EVar "upperCells"))) (ETuple (EFieldAccess (EVar "rel") "esrLower") (EFieldAccess (EVar "rel") "esrUpper")))) (DoExpr (EApp (EApp (EApp (EVar "retainRowAt") (EVar "rigidAuths")) (EVar "level")) (EVar "lower"))) (DoExpr (EApp (EApp (EApp (EVar "retainRowAt") (EVar "rigidAuths")) (EVar "level")) (EVar "upper"))) (DoExpr (ERecordCreate "RowRelation" ((fa "esrLower" (EVar "lower")) (fa "esrUpper" (EVar "upper")) (fa "esrExact" (EFieldAccess (EVar "rel") "esrExact")) (fa "esrContext" (EFieldAccess (EVar "rel") "esrContext")) (fa "esrProtected" (EVar "protected")))))))
(DTypeSig false "transferAllowances" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyCon "Unit"))))
(DFunDef false "transferAllowances" ((PVar "solver") (PVar "cells")) (EMatch (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value") (arm (PCons PWild (PCons (PVar "parent") PWild)) () (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "EUnbound" (PVar "id") (PVar "level")) () (EIf (EBinOp "<=" (EVar "level") (EFieldAccess (EVar "parent") "essLevel")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "parent") "essExistentials")) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (EVar "cell")) (EFieldAccess (EFieldAccess (EVar "parent") "essExistentials") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "parent") "essAllowances")) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (EVar "cell")) (EFieldAccess (EFieldAccess (EVar "parent") "essAllowances") "value"))))) (ELit LUnit))) (arm PWild () (ELit LUnit))))) (ELit LUnit)) (EVar "cells"))) (arm PWild () (ELit LUnit))))
(DTypeSig false "transferOutwardChoices" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyCon "Unit"))))
(DFunDef false "transferOutwardChoices" ((PVar "solver") (PVar "outward")) (EMatch (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value") (arm (PCons (PVar "scope") (PCons (PVar "parent") PWild)) () (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam (PWild (PVar "id") (PVar "cell")) (EIf (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "outward")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "parent") "essExistentials")) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (EVar "cell")) (EFieldAccess (EFieldAccess (EVar "parent") "essExistentials") "value"))) (ELit LUnit)))) (ELit LUnit)) (EFieldAccess (EFieldAccess (EVar "scope") "essExistentials") "value"))) (arm PWild () (ELit LUnit))))
(DTypeSig false "summaryFreeRelation" (TyFun (TyApp (TyCon "RowRelation") (TyVar "c")) (TyCon "Bool")))
(DFunDef false "summaryFreeRelation" ((PVar "rel")) (EApp (EVar "not") (EBinOp "||" (EApp (EVar "rowHasSummary") (EFieldAccess (EVar "rel") "esrLower")) (EApp (EVar "rowHasSummary") (EFieldAccess (EVar "rel") "esrUpper")))))
(DTypeSig false "solveEquations" (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "WorkNode")) (TyFun (TyApp (TyCon "List") (TyCon "SummaryNode")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))) (TyFun (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyFun (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Atom") (TyCon "Atom"))) (TyCon "Unit")))))))))))
(DFunDef false "solveEquations" ((PVar "owner") (PVar "nodes") (PVar "summaries") (PVar "relations") (PVar "borrowed") (PVar "escape") (PVar "makeJoin") (PVar "makeResidual") (PVar "held")) (EBlock (DoLet false false (PVar "work") (ERecordCreate "SolveWork" ((fa "eswNodes" (EVar "nodes")) (fa "eswQueue" (EApp (EVar "Ref") (EListLit))) (fa "eswQueued" (EApp (EVar "Ref") (EVar "M.empty"))) (fa "eswOrdinaryTargets" (EApp (EVar "Ref") (EVar "M.empty"))) (fa "eswExactTargets" (EApp (EVar "Ref") (EVar "M.empty"))) (fa "eswEscape" (EVar "escape")) (fa "eswHeld" (EVar "held"))))) (DoExpr (EApp (EApp (EVar "addBodyEquations") (EVar "work")) (EVar "summaries"))) (DoExpr (EApp (EApp (EVar "addRelationEquations") (EVar "work")) (EVar "relations"))) (DoExpr (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam (PWild (PVar "id") (PVar "node")) (EApp (EApp (EApp (EApp (EApp (EVar "seedBorrowedResidual") (EVar "work")) (EVar "borrowed")) (EVar "makeResidual")) (EVar "id")) (EVar "node")))) (ELit LUnit)) (EVar "nodes"))) (DoExpr (EApp (EVar "drainWork") (EVar "work"))) (DoExpr (EApp (EApp (EApp (EVar "linkSolutions") (EVar "owner")) (EVar "makeJoin")) (EApp (EVar "M.values") (EVar "nodes"))))))
(DTypeSig false "seedBorrowedResidual" (TyFun (TyCon "SolveWork") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyFun (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyCon "Int") (TyFun (TyCon "WorkNode") (TyCon "Unit")))))))
(DFunDef false "seedBorrowedResidual" ((PVar "work") (PVar "borrowed") (PVar "makeResidual") (PVar "id") (PVar "node")) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "borrowed")) (EApp (EApp (EVar "M.has") (EVar "id")) (EFieldAccess (EFieldAccess (EVar "work") "eswOrdinaryTargets") "value"))) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "id")) (EFieldAccess (EFieldAccess (EVar "work") "eswExactTargets") "value")))) (EBlock (DoLet false false (PVar "residual") (EApp (EVar "makeResidual") (EApp (EVar "inclusionLevel") (EFieldAccess (EVar "node") "ewnCell")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "grow") (EVar "work")) (EVar "id")) (EListLit)) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "effvarId") (EVar "residual"))) (EVar "residual")) (EVar "M.empty"))))) (ELit LUnit)))
(DTypeSig false "protectedBy" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "protectedBy" ((PVar "protected") (PVar "relations")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "rel")) (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "roots") (PVar "id") PWild) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (ELit LUnit)) (EVar "roots")))) (EVar "acc")) (EFieldAccess (EVar "rel") "esrProtected")))) (EVar "protected")) (EVar "relations")))
(DTypeSig true "joinInclusionCycles" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyCon "Unit"))))
(DFunDef false "joinInclusionCycles" ((PVar "solver") (PVar "protected")) (EBlock (DoLet false false (PVar "scope") (EApp (EVar "currentScope") (EVar "solver"))) (DoLet false false (PVar "relations") (EFieldAccess (EFieldAccess (EVar "scope") "essRelations") "value")) (DoLet false false PWild (EApp (EApp (EApp (EApp (EVar "collapseInclusionCycles") (EVar "scope")) (EApp (EApp (EVar "protectedBy") (EVar "protected")) (EVar "relations"))) (EVar "M.empty")) (EVar "relations"))) (DoExpr (ELit LUnit))))
(DTypeSig false "collapseInclusionCycles" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "collapseInclusionCycles" ((PVar "scope") (PVar "rigid") (PVar "retained") (PVar "relations")) (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "singletonInclusion") (EVar "scope")) (EVar "rigid"))) (EVar "relations"))) (DoExpr (EMatch (EVar "pairs") (arm (PList) () (EVar "retained")) (arm PWild () (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "a") (PVar "b"))) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "effvarId") (EVar "a"))) (EVar "a")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "effvarId") (EVar "b"))) (EVar "b")) (EVar "acc"))))) (EVar "M.empty")) (EVar "pairs"))) (DoLet false false (PVar "names") (EApp (EApp (EVar "M.mapWithKey") (ELam ((PVar "id") PWild) (EApp (EVar "intToString") (EVar "id")))) (EVar "cells"))) (DoLet false false (PVar "byName") (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "acc") (PVar "id") (PVar "cell")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EApp (EVar "inclusionName") (EVar "names")) (EVar "id"))) (EVar "cell")) (EVar "acc")))) (EVar "M.empty")) (EVar "cells"))) (DoLet false false (PVar "edges") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "from") (EApp (EApp (EVar "inclusionName") (EVar "names")) (EApp (EVar "effvarId") (EVar "a")))) (DoLet false false (PVar "to") (EApp (EApp (EVar "inclusionName") (EVar "names")) (EApp (EVar "effvarId") (EVar "b")))) (DoExpr (EApp (EApp (EApp (EVar "M.insert") (EVar "from")) (EBinOp "::" (EVar "to") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "from")) (EVar "acc"))))) (EVar "acc")))))) (EVar "M.empty")) (EVar "pairs"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (EApp (EVar "collapseInclusionClass") (EVar "byName"))) (EVar "retained")) (EApp (EApp (EVar "tarjanSCCs") (EApp (EVar "M.values") (EVar "names"))) (EVar "edges"))))))))))
(DTypeSig false "singletonInclusion" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "RowRelation") (TyVar "c")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyApp (TyCon "Ref") (TyCon "Effvar"))))))))
(DFunDef false "singletonInclusion" ((PVar "scope") (PVar "rigid") (PVar "rel")) (EMatch (ETuple (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrLower")) (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrUpper"))) (arm (PTuple (PTuple (PList) (PList (PVar "a"))) (PTuple (PList) (PList (PVar "b")))) () (EIf (EBinOp "&&" (EApp (EApp (EApp (EVar "eligibleUpper") (EVar "scope")) (EVar "rigid")) (EVar "a")) (EApp (EApp (EApp (EVar "eligibleUpper") (EVar "scope")) (EVar "rigid")) (EVar "b"))) (EListLit (ETuple (EVar "a") (EVar "b"))) (EListLit))) (arm PWild () (EListLit))))
(DTypeSig false "inclusionName" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "String")) (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "inclusionName" ((PVar "names") (PVar "id")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "missing inclusion graph name"))) (EApp (EApp (EVar "M.get") (EVar "id")) (EVar "names"))))
(DTypeSig false "inclusionCell" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Effvar")))))
(DFunDef false "inclusionCell" ((PVar "cells") (PVar "name")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "missing inclusion graph cell"))) (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "cells"))))
(DTypeSig false "inclusionLevel" (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Int")))
(DFunDef false "inclusionLevel" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "EUnbound" PWild (PVar "level")) () (EVar "level")) (arm PWild () (EApp (EVar "panic") (ELit (LString "non-flexible inclusion graph vertex"))))))
(DTypeSig false "collapseInclusionClass" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))
(DFunDef false "collapseInclusionClass" (PWild (PVar "retained") (PList)) (EVar "retained"))
(DFunDef false "collapseInclusionClass" (PWild (PVar "retained") (PList PWild)) (EVar "retained"))
(DFunDef false "collapseInclusionClass" ((PVar "cells") (PVar "retained") (PCons (PVar "first") (PVar "rest"))) (EBlock (DoLet false false (PVar "members") (EApp (EApp (EVar "map") (EApp (EVar "inclusionCell") (EVar "cells"))) (EBinOp "::" (EVar "first") (EVar "rest")))) (DoLet false false (PVar "initial") (EApp (EApp (EVar "inclusionCell") (EVar "cells")) (EVar "first"))) (DoLet false false (PTuple (PVar "representative") (PVar "level") (PVar "keep")) (EApp (EApp (EApp (EVar "fold") (ELam ((PTuple (PVar "best") (PVar "level") (PVar "keep")) (PVar "cell")) (EBlock (DoLet false false (PVar "retainedCell") (EApp (EApp (EVar "M.has") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "retained"))) (DoExpr (ETuple (EIf (EBinOp "&&" (EVar "retainedCell") (EApp (EVar "not") (EVar "keep"))) (EVar "cell") (EVar "best")) (EApp (EApp (EVar "min") (EVar "level")) (EApp (EVar "inclusionLevel") (EVar "cell"))) (EBinOp "||" (EVar "keep") (EVar "retainedCell"))))))) (ETuple (EVar "initial") (EApp (EVar "inclusionLevel") (EVar "initial")) (EApp (EApp (EVar "M.has") (EApp (EVar "effvarId") (EVar "initial"))) (EVar "retained")))) (EVar "members"))) (DoLet false false (PVar "id") (EApp (EVar "effvarId") (EVar "representative"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "representative")) (EApp (EApp (EVar "EUnbound") (EVar "id")) (EVar "level")))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "cell")) (EIf (EBinOp "/=" (EApp (EVar "effvarId") (EVar "cell")) (EVar "id")) (EApp (EApp (EVar "linkRow") (EVar "cell")) (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "representative")))) (ELit LUnit)))) (ELit LUnit)) (EVar "members"))) (DoExpr (EIf (EVar "keep") (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (ELit LUnit)) (EVar "retained")) (EVar "retained")))))
(DTypeSig false "relationProven" (TyFun (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))) (TyFun (TyApp (TyCon "RowRelation") (TyVar "c")) (TyCon "Bool"))))
(DFunDef false "relationProven" ((PVar "escape") (PVar "rel")) (EBlock (DoLet false false (PTuple (PVar "lowerAtoms") (PVar "lowerCells")) (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrLower"))) (DoLet false false (PTuple (PVar "upperAtoms") (PVar "upperCells")) (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrUpper"))) (DoExpr (EBinOp "&&" (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EVar "escape") (EFieldAccess (EVar "rel") "esrExact")) (EVar "lowerAtoms")) (EVar "upperAtoms"))) (EApp (EVar "not") (EApp (EApp (EVar "missingLeaves") (EVar "lowerCells")) (EApp (EVar "leafSet") (EVar "upperCells"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "renderAuthorityWith" false) (mem "Authority" true) (mem "Authvar" true) (mem "authvarId" false) (mem "authvarLevel" false) (mem "isClosedLevel" false) (mem "authBeyond" false) (mem "authNorm" false) (mem "authNormVars" false) (mem "authSub" false) (mem "authSubN" false) (mem "authVars" false) (mem "authJoinAll" false) (mem "linkAuthvar" false) (mem "authIsTop" false) (mem "authSplit" false) (mem "authvarIsPattern" false) (mem "markAuthvarPattern" false) (mem "authOrder" false) (mem "authTop" false) (mem "authvarDomain" false) (mem "domainsApart" false) (mem "pathReadingUnmet" false) (mem "authPathBeyond" false) (mem "authUnknownTextVars" false) (mem "authUnheldTexts" false) (mem "authvarBinder" false) (mem "AuthBinder" true) (mem "authElements" false) (mem "authHasVars" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" true) (mem "atomsUnion" false) (mem "atomsDiff" false) (mem "atomKey" false) (mem "atomAuth" false) (mem "findAtom" false) (mem "EffRow" true) (mem "Effvar" true) (mem "effvarId" false) (mem "rowFlat" false) (mem "rowFlatMembers" false) (mem "rowHasSummary" false) (mem "linkRow" false) (mem "solveSummaryCell" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "isNonEmptyL" false) (mem "isEmptyL" false) (mem "anyList" false) (mem "allList" false))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DUse false (UseGroup ("list") ((mem "indexed" false))))
(DData Abstract "SummarySolver" ("c") ((variant "SummarySolver" (ConNamed (field "essStack" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "SummaryScope") (TyVar "c"))))) (field "essRoot" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c"))))) (field "essRootRows" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))))) (field "essRootChoices" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar")))))))) ())
(DData Private "SummaryScope" ("c") ((variant "SummaryScope" (ConNamed (field "essOwner" (TyCon "Int")) (field "essEffvarFloor" (TyCon "Int")) (field "essLevel" (TyCon "Int")) (field "essNodes" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "SummaryNode")))) (field "essExistentials" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar"))))) (field "essAllowances" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar"))))) (field "essRelations" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))))) (field "essAuthorities" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c")))))))) ())
(DData Public "AuthWanted" ("c") ((variant "AuthWanted" (ConNamed (field "awLower" (TyCon "Authority")) (field "awUpper" (TyCon "Authority")) (field "awContext" (TyVar "c")) (field "awLabel" (TyApp (TyCon "Option") (TyCon "String"))) (field "awExact" (TyCon "Bool")) (field "awResidualOf" (TyApp (TyCon "Option") (TyCon "String"))) (field "awStated" (TyApp (TyCon "Option") (TyTuple (TyCon "Authority") (TyCon "Authority")))) (field "awReadFrom" (TyApp (TyCon "Option") (TyCon "Authority")))))) ())
(DData Private "SummaryNode" () ((variant "SummaryNode" (ConNamed (field "esnCell" (TyApp (TyCon "Ref") (TyCon "Effvar"))) (field "esnLowers" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "EffRow"))))))) ())
(DData Private "RowRelation" ("c") ((variant "RowRelation" (ConNamed (field "esrLower" (TyCon "EffRow")) (field "esrUpper" (TyCon "EffRow")) (field "esrExact" (TyCon "Bool")) (field "esrContext" (TyVar "c")) (field "esrProtected" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))) ())
(DData Public "SummaryFailure" ("c") ((variant "SummaryFailure" (ConNamed (field "esfLower" (TyCon "EffRow")) (field "esfUpper" (TyCon "EffRow")) (field "esfExact" (TyCon "Bool")) (field "esfContext" (TyVar "c")) (field "esfAuthority" (TyApp (TyCon "Option") (TyTuple (TyCon "Authority") (TyCon "Authority")))) (field "esfWrittenUpper" (TyApp (TyCon "Option") (TyCon "Authority"))) (field "esfLabel" (TyApp (TyCon "Option") (TyCon "String"))) (field "esfResidualOf" (TyApp (TyCon "Option") (TyCon "String"))) (field "esfForeign" (TyApp (TyCon "Option") (TyCon "Authority")))))) ())
(DData Public "ScopeRoles" () ((variant "ScopeRoles" (ConNamed (field "rlQuantified" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))) (field "rlOutward" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "rlOutwardRows" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "rlTyped" (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "rlBindsMembers" (TyCon "Bool")) (field "rlMemberAuths" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))) (field "rlRigidAfter" (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "rlCarriedRows" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar"))))))) ())
(DTypeSig true "noScopeRoles" (TyCon "ScopeRoles"))
(DFunDef false "noScopeRoles" () (ERecordCreate "ScopeRoles" ((fa "rlQuantified" (ELam (PWild) (EVar "M.empty"))) (fa "rlOutward" (EVar "M.empty")) (fa "rlOutwardRows" (EVar "M.empty")) (fa "rlTyped" (EVar "None")) (fa "rlBindsMembers" (EVar "False")) (fa "rlMemberAuths" (ELam (PWild) (EListLit))) (fa "rlRigidAfter" (EVar "None")) (fa "rlCarriedRows" (EVar "M.empty")))))
(DTypeSig true "valueScopeRoles" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyCon "ScopeRoles")))
(DFunDef false "valueScopeRoles" ((PVar "typed")) (ERecordUpdate (EVar "noScopeRoles") ((fa "rlTyped" (EApp (EVar "Some") (EVar "typed"))))))
(DTypeSig false "internalAuth" (TyFun (TyCon "ScopeRoles") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool"))))
(DFunDef false "internalAuth" ((PVar "roles") (PVar "cell")) (EMatch (EFieldAccess (EVar "roles") "rlTyped") (arm (PCon "Some" (PVar "typed")) () (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "typed")))) (arm (PCon "None") () (EVar "False"))))
(DData Public "ScopeOutcome" ("c") ((variant "ScopeOutcome" (ConNamed (field "esoFailures" (TyApp (TyCon "List") (TyApp (TyCon "SummaryFailure") (TyVar "c")))) (field "esoResiduals" (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "AuthWanted") (TyVar "c"))))) (field "esoWidened" (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c")))) (field "esoUnheld" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "AuthWanted") (TyVar "c")))))))) ())
(DTypeSig true "newSolver" (TyFun (TyCon "Unit") (TyApp (TyCon "SummarySolver") (TyVar "c"))))
(DFunDef false "newSolver" (PWild) (ERecordCreate "SummarySolver" ((fa "essStack" (EApp (EVar "Ref") (EListLit))) (fa "essRoot" (EApp (EVar "Ref") (EListLit))) (fa "essRootRows" (EApp (EVar "Ref") (EListLit))) (fa "essRootChoices" (EApp (EVar "Ref") (EVar "M.empty"))))))
(DTypeSig true "hasSummaryScope" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyCon "Bool")))
(DFunDef false "hasSummaryScope" ((PVar "solver")) (EApp (EVar "isNonEmptyL") (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value")))
(DTypeSig true "authoritiesSettled" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyCon "Bool")))
(DFunDef false "authoritiesSettled" ((PVar "solver")) (EBinOp "&&" (EApp (EVar "isEmptyL") (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value")) (EApp (EVar "isEmptyL") (EFieldAccess (EFieldAccess (EVar "solver") "essRoot") "value"))))
(DTypeSig true "owesRootRows" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyCon "Bool")))
(DFunDef false "owesRootRows" ((PVar "solver")) (EApp (EVar "isNonEmptyL") (EFieldAccess (EFieldAccess (EVar "solver") "essRootRows") "value")))
(DTypeSig true "openSummaryScope" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "openSummaryScope" ((PVar "solver") (PVar "owner") (PVar "level")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "solver") "essStack")) (EBinOp "::" (ERecordCreate "SummaryScope" ((fa "essOwner" (EVar "owner")) (fa "essEffvarFloor" (EVar "owner")) (fa "essLevel" (EVar "level")) (fa "essNodes" (EApp (EVar "Ref") (EVar "M.empty"))) (fa "essExistentials" (EApp (EVar "Ref") (EVar "M.empty"))) (fa "essAllowances" (EApp (EVar "Ref") (EVar "M.empty"))) (fa "essRelations" (EApp (EVar "Ref") (EListLit))) (fa "essAuthorities" (EApp (EVar "Ref") (EListLit))))) (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value"))))
(DTypeSig false "currentScope" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyApp (TyCon "SummaryScope") (TyVar "c"))))
(DFunDef false "currentScope" ((PVar "solver")) (EMatch (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value") (arm (PCons (PVar "scope") PWild) () (EVar "scope")) (arm (PList) () (EApp (EVar "panic") (ELit (LString "effect summary outside an inference scope"))))))
(DTypeSig true "newSummary" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyCon "Int") (TyCon "EffRow"))))
(DFunDef false "newSummary" ((PVar "solver") (PVar "id")) (EBlock (DoLet false false (PVar "scope") (EApp (EVar "currentScope") (EVar "solver"))) (DoLet false false (PVar "cell") (EApp (EVar "Ref") (EApp (EApp (EApp (EVar "ESummary") (EVar "id")) (EFieldAccess (EVar "scope") "essLevel")) (EFieldAccess (EVar "scope") "essOwner")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "scope") "essNodes")) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (ERecordCreate "SummaryNode" ((fa "esnCell" (EVar "cell")) (fa "esnLowers" (EApp (EVar "Ref") (EListLit)))))) (EFieldAccess (EFieldAccess (EVar "scope") "essNodes") "value")))) (DoExpr (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "cell"))))))
(DTypeSig true "registerExistential" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Unit"))))
(DFunDef false "registerExistential" ((PVar "solver") (PVar "cell")) (EMatch (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value") (arm (PCons (PVar "scope") PWild) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "scope") "essExistentials")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "cell")) (EFieldAccess (EFieldAccess (EVar "scope") "essExistentials") "value")))) (arm (PList) () (ELit LUnit))))
(DTypeSig true "registerValueAllowance" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Unit"))))
(DFunDef false "registerValueAllowance" ((PVar "solver") (PVar "cell")) (EMatch (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value") (arm (PCons (PVar "scope") PWild) () (EBlock (DoExpr (EApp (EApp (EVar "registerExistential") (EVar "solver")) (EVar "cell"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "scope") "essAllowances")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "cell")) (EFieldAccess (EFieldAccess (EVar "scope") "essAllowances") "value")))))) (arm (PList) () (ELit LUnit))))
(DTypeSig true "recordBodyLower" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "recordBodyLower" ((PVar "solver") (PCon "EffRow" (PList) (PCon "Some" (PVar "cell"))) (PVar "lower")) (EBlock (DoLet false false (PVar "scope") (EApp (EVar "currentScope") (EVar "solver"))) (DoExpr (EMatch (EApp (EApp (EVar "M.get") (EApp (EVar "effvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EVar "scope") "essNodes") "value")) (arm (PCon "Some" (PVar "node")) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "node") "esnLowers")) (EBinOp "::" (EVar "lower") (EFieldAccess (EFieldAccess (EVar "node") "esnLowers") "value")))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "body lower bound assigned outside its summary owner"))))))))
(DFunDef false "recordBodyLower" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "body lower bound requires a summary slot"))))
(DTypeSig true "recordRelation" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyCon "Bool") (TyFun (TyVar "c") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit")))))))
(DFunDef false "recordRelation" ((PVar "solver") (PVar "exact") (PVar "context") (PVar "lower") (PVar "upper")) (EBlock (DoLet false false (PVar "scope") (EApp (EVar "currentScope") (EVar "solver"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "scope") "essRelations")) (EBinOp "::" (ERecordCreate "RowRelation" ((fa "esrLower" (EVar "lower")) (fa "esrUpper" (EVar "upper")) (fa "esrExact" (EVar "exact")) (fa "esrContext" (EVar "context")) (fa "esrProtected" (EVar "M.empty")))) (EFieldAccess (EFieldAccess (EVar "scope") "essRelations") "value"))))))
(DTypeSig true "recordAuthorityAt" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyFun (TyCon "Bool") (TyFun (TyVar "c") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit"))))))))))
(DFunDef false "recordAuthorityAt" ((PVar "solver") (PVar "label") (PVar "origin") (PVar "reading") (PVar "exact") (PVar "context") (PVar "lower") (PVar "upper")) (EBlock (DoLet false false (PVar "scope") (EApp (EVar "currentScope") (EVar "solver"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "scope") "essAuthorities")) (EBinOp "::" (ERecordCreate "AuthWanted" ((fa "awLower" (EVar "lower")) (fa "awUpper" (EVar "upper")) (fa "awContext" (EVar "context")) (fa "awLabel" (EVar "label")) (fa "awExact" (EVar "exact")) (fa "awResidualOf" (EVar "origin")) (fa "awStated" (EVar "None")) (fa "awReadFrom" (EVar "reading")))) (EFieldAccess (EFieldAccess (EVar "scope") "essAuthorities") "value"))))))
(DTypeSig true "authorityLowers" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyApp (TyCon "List") (TyCon "Authority")))))
(DFunDef false "authorityLowers" ((PVar "solver") (PVar "cell")) (EMatch (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value") (arm (PCons (PVar "scope") PWild) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "w")) (EFieldAccess (EVar "w") "awLower"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "w")) (EApp (EApp (EVar "isVar") (EApp (EVar "authvarId") (EVar "cell"))) (EApp (EVar "authNorm") (EFieldAccess (EVar "w") "awUpper"))))) (EFieldAccess (EFieldAccess (EVar "scope") "essAuthorities") "value")))) (arm (PList) () (EListLit))))
(DTypeSig true "coversAnotherRow" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Bool"))))
(DFunDef false "coversAnotherRow" ((PVar "solver") (PVar "cell")) (EMatch (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value") (arm (PCons (PVar "scope") PWild) () (EApp (EApp (EVar "anyList") (ELam ((PVar "rel")) (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "rel") "esrExact")) (EApp (EApp (EVar "anyList") (ELam ((PVar "upper")) (EBinOp "==" (EApp (EVar "effvarId") (EVar "upper")) (EApp (EVar "effvarId") (EVar "cell"))))) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrUpper"))))))) (EFieldAccess (EFieldAccess (EVar "scope") "essRelations") "value"))) (arm (PList) () (EVar "False"))))
(DData Private "SolveEdge" () ((variant "SolveEdge" (ConNamed (field "eseTarget" (TyCon "Int")) (field "eseCoverAtoms" (TyApp (TyCon "List") (TyCon "Atom"))) (field "eseCoverLeaves" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "eseExact" (TyCon "Bool"))))) ())
(DData Private "WorkNode" () ((variant "WorkNode" (ConNamed (field "ewnCell" (TyApp (TyCon "Ref") (TyCon "Effvar"))) (field "ewnAtoms" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Atom")))) (field "ewnLeaves" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar"))))) (field "ewnPendingAtoms" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Atom")))) (field "ewnPendingLeaves" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar"))))) (field "ewnEdges" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "SolveEdge"))))))) ())
(DData Private "SolveWork" () ((variant "SolveWork" (ConNamed (field "eswNodes" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "WorkNode"))) (field "eswQueue" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int")))) (field "eswQueued" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "eswOrdinaryTargets" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "eswExactTargets" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "eswEscape" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom")))))) (field "eswHeld" (TyFun (TyCon "Int") (TyFun (TyCon "Atom") (TyCon "Atom"))))))) ())
(DTypeSig false "newWorkNode" (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "WorkNode")))
(DFunDef false "newWorkNode" ((PVar "cell")) (ERecordCreate "WorkNode" ((fa "ewnCell" (EVar "cell")) (fa "ewnAtoms" (EApp (EVar "Ref") (EListLit))) (fa "ewnLeaves" (EApp (EVar "Ref") (EVar "M.empty"))) (fa "ewnPendingAtoms" (EApp (EVar "Ref") (EListLit))) (fa "ewnPendingLeaves" (EApp (EVar "Ref") (EVar "M.empty"))) (fa "ewnEdges" (EApp (EVar "Ref") (EListLit))))))
(DTypeSig false "eligibleUpper" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Bool")))))
(DFunDef false "eligibleUpper" ((PVar "scope") (PVar "protected") (PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "EUnbound" (PVar "id") (PVar "level")) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "level") (EFieldAccess (EVar "scope") "essLevel")) (EApp (EVar "not") (EApp (EVar "isClosedLevel") (EVar "level")))) (EBinOp ">" (EVar "id") (EFieldAccess (EVar "scope") "essEffvarFloor"))) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "protected"))))) (arm (PCon "ESummary" PWild PWild PWild) () (EVar "False")) (arm PWild () (EVar "False"))))
(DTypeSig false "relationNodes" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "WorkNode")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "WorkNode")))))))
(DFunDef false "relationNodes" ((PVar "scope") (PVar "protected") (PVar "xs0") (PVar "nodes0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "nodes")) (EVar "nodes")) (clause ((PCons (PVar "rel") (PVar "rest")) (PVar "nodes")) (EBlock (DoLet false false (PVar "candidates") (EApp (EApp (EMethodRef "filter") (EApp (EApp (EVar "eligibleUpper") (EVar "scope")) (EVar "protected"))) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrUpper"))))) (DoLet false false (PVar "nodes2") (EMatch (EVar "candidates") (arm (PList (PVar "cell")) () (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "EUnbound" (PVar "id") PWild) () (EIf (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "nodes")) (EVar "nodes") (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (EApp (EVar "newWorkNode") (EVar "cell"))) (EVar "nodes")))) (arm PWild () (EVar "nodes")))) (arm PWild () (EVar "nodes")))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EVar "nodes2"))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "nodes0"))))
(DTypeSig false "enqueue" (TyFun (TyCon "SolveWork") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "enqueue" ((PVar "work") (PVar "id")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "id")) (EFieldAccess (EFieldAccess (EVar "work") "eswQueued") "value"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "work") "eswQueued")) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (ELit LUnit)) (EFieldAccess (EFieldAccess (EVar "work") "eswQueued") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "work") "eswQueue")) (EBinOp "::" (EVar "id") (EFieldAccess (EFieldAccess (EVar "work") "eswQueue") "value"))))) (ELit LUnit)))
(DTypeSig false "grow" (TyFun (TyCon "SolveWork") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyCon "Unit"))))))
(DFunDef false "grow" ((PVar "work") (PVar "id") (PVar "atoms") (PVar "leaves")) (EMatch (EApp (EApp (EVar "M.get") (EVar "id")) (EFieldAccess (EVar "work") "eswNodes")) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "missing effect equation vertex")))) (arm (PCon "Some" (PVar "node")) () (EBlock (DoLet false false (PVar "held") (EMatch (EUnOp "!" (EFieldAccess (EVar "node") "ewnCell")) (arm (PCon "EUnbound" PWild (PVar "level")) () (EApp (EApp (EMethodRef "map") (EApp (EFieldAccess (EVar "work") "eswHeld") (EVar "level"))) (EVar "atoms"))) (arm PWild () (EVar "atoms")))) (DoLet false false (PVar "newAtoms") (EApp (EApp (EVar "atomsDiff") (EVar "held")) (EFieldAccess (EFieldAccess (EVar "node") "ewnAtoms") "value"))) (DoLet false false (PVar "newLeaves") (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "acc") (PVar "key") (PVar "cell")) (EIf (EApp (EApp (EVar "M.has") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "node") "ewnLeaves") "value")) (EVar "acc") (EApp (EApp (EApp (EVar "M.insert") (EVar "key")) (EVar "cell")) (EVar "acc"))))) (EVar "M.empty")) (EVar "leaves"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "newAtoms")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "node") "ewnAtoms")) (EApp (EApp (EVar "atomsUnion") (EFieldAccess (EFieldAccess (EVar "node") "ewnAtoms") "value")) (EVar "newAtoms")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "node") "ewnPendingAtoms")) (EApp (EApp (EVar "atomsUnion") (EFieldAccess (EFieldAccess (EVar "node") "ewnPendingAtoms") "value")) (EVar "newAtoms"))))) (ELit LUnit))) (DoLet false false (PVar "changedLeaves") (EApp (EVar "not") (EApp (EVar "M.isEmpty") (EVar "newLeaves")))) (DoExpr (EIf (EVar "changedLeaves") (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "node") "ewnLeaves")) (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "acc") (PVar "key") (PVar "cell")) (EApp (EApp (EApp (EVar "M.insert") (EVar "key")) (EVar "cell")) (EVar "acc")))) (EFieldAccess (EFieldAccess (EVar "node") "ewnLeaves") "value")) (EVar "newLeaves")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "node") "ewnPendingLeaves")) (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "acc") (PVar "key") (PVar "cell")) (EApp (EApp (EApp (EVar "M.insert") (EVar "key")) (EVar "cell")) (EVar "acc")))) (EFieldAccess (EFieldAccess (EVar "node") "ewnPendingLeaves") "value")) (EVar "newLeaves"))))) (ELit LUnit))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "newAtoms")) (EVar "changedLeaves")) (EApp (EApp (EVar "enqueue") (EVar "work")) (EVar "id")) (ELit LUnit)))))))
(DTypeSig false "addEquation" (TyFun (TyCon "SolveWork") (TyFun (TyCon "Int") (TyFun (TyCon "EffRow") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "Bool") (TyCon "Unit"))))))))
(DFunDef false "addEquation" ((PVar "work") (PVar "target") (PVar "rhs") (PVar "coverAtoms") (PVar "coverLeaves") (PVar "exact")) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "cells")) (EApp (EVar "rowFlat") (EVar "rhs"))) (DoLet false false (PVar "leaves") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "addEdges") (EVar "work")) (EVar "target")) (EVar "cells")) (EVar "coverAtoms")) (EVar "coverLeaves")) (EVar "exact")) (EVar "M.empty"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "grow") (EVar "work")) (EVar "target")) (EApp (EApp (EApp (EFieldAccess (EVar "work") "eswEscape") (EVar "exact")) (EVar "atoms")) (EVar "coverAtoms"))) (EVar "leaves")))))
(DTypeSig false "addEdges" (TyFun (TyCon "SolveWork") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar")))))))))))
(DFunDef false "addEdges" ((PVar "work") (PVar "target") (PVar "xs0") (PVar "coverAtoms") (PVar "coverLeaves") (PVar "exact") (PVar "leaves0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "leaves")) (EVar "leaves")) (clause ((PCons (PVar "cell") (PVar "rest")) (PVar "leaves")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "effvarId") (EVar "cell"))) (DoLet false false (PVar "leaves2") (EIf (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "coverLeaves")) (EVar "leaves") (EMatch (EApp (EApp (EVar "M.get") (EVar "id")) (EFieldAccess (EVar "work") "eswNodes")) (arm (PCon "Some" (PVar "node")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "node") "ewnEdges")) (EBinOp "::" (ERecordCreate "SolveEdge" ((fa "eseTarget" (EVar "target")) (fa "eseCoverAtoms" (EVar "coverAtoms")) (fa "eseCoverLeaves" (EVar "coverLeaves")) (fa "eseExact" (EVar "exact")))) (EFieldAccess (EFieldAccess (EVar "node") "ewnEdges") "value")))) (DoExpr (EVar "leaves")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (EVar "cell")) (EVar "leaves")))))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EVar "leaves2"))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "leaves0"))))
(DTypeSig false "addBodyEquations" (TyFun (TyCon "SolveWork") (TyFun (TyApp (TyCon "List") (TyCon "SummaryNode")) (TyCon "Unit"))))
(DFunDef false "addBodyEquations" ((PVar "work") (PVar "nodes")) (EApp (EApp (EDictApp "each") (ELam ((PVar "node")) (EApp (EApp (EApp (EVar "addLowers") (EVar "work")) (EApp (EVar "effvarId") (EFieldAccess (EVar "node") "esnCell"))) (EFieldAccess (EFieldAccess (EVar "node") "esnLowers") "value")))) (EVar "nodes")))
(DTypeSig false "addLowers" (TyFun (TyCon "SolveWork") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyCon "Unit")))))
(DFunDef false "addLowers" ((PVar "work") (PVar "id") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "row") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "addEquation") (EVar "work")) (EVar "id")) (EVar "row")) (EListLit)) (EVar "M.empty")) (EVar "False"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "leafSet" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "leafSet" ((PVar "cells")) (EApp (EApp (EVar "leafSetGo") (EVar "cells")) (EVar "M.empty")))
(DTypeSig false "leafSetGo" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "leafSetGo" ((PVar "cells") (PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "ids") (PVar "cell")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "effvarId") (EVar "cell"))) (ELit LUnit)) (EVar "ids")))) (EVar "acc")) (EVar "cells")))
(DTypeSig false "addRelationEquations" (TyFun (TyCon "SolveWork") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))) (TyCon "Unit"))))
(DFunDef false "addRelationEquations" (PWild (PList)) (ELit LUnit))
(DFunDef false "addRelationEquations" ((PVar "work") (PCons (PVar "rel") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "upperAtoms") (PVar "upperCells")) (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrUpper"))) (DoLet false false (PVar "vertices") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "cell")) (EApp (EApp (EVar "M.has") (EApp (EVar "effvarId") (EVar "cell"))) (EFieldAccess (EVar "work") "eswNodes")))) (EVar "upperCells"))) (DoExpr (EMatch (EVar "vertices") (arm (PList (PVar "cell")) () (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "EUnbound" (PVar "id") PWild) () (EBlock (DoLet false false (PVar "fixed") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "c")) (EBinOp "/=" (EApp (EVar "effvarId") (EVar "c")) (EVar "id")))) (EVar "upperCells"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "addEquation") (EVar "work")) (EVar "id")) (EFieldAccess (EVar "rel") "esrLower")) (EVar "upperAtoms")) (EApp (EVar "leafSet") (EVar "fixed"))) (EFieldAccess (EVar "rel") "esrExact"))) (DoExpr (EIf (EFieldAccess (EVar "rel") "esrExact") (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "work") "eswExactTargets")) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (ELit LUnit)) (EFieldAccess (EFieldAccess (EVar "work") "eswExactTargets") "value"))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "work") "eswOrdinaryTargets")) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (ELit LUnit)) (EFieldAccess (EFieldAccess (EVar "work") "eswOrdinaryTargets") "value"))))))) (arm PWild () (ELit LUnit)))) (arm PWild () (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "addRelationEquations") (EVar "work")) (EVar "rest")))))
(DTypeSig false "drainWork" (TyFun (TyCon "SolveWork") (TyCon "Unit")))
(DFunDef false "drainWork" ((PVar "work")) (EMatch (EFieldAccess (EFieldAccess (EVar "work") "eswQueue") "value") (arm (PList) () (ELit LUnit)) (arm (PCons (PVar "id") (PVar "rest")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "work") "eswQueue")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "work") "eswQueued")) (EApp (EApp (EVar "M.delete") (EVar "id")) (EFieldAccess (EFieldAccess (EVar "work") "eswQueued") "value")))) (DoExpr (EMatch (EApp (EApp (EVar "M.get") (EVar "id")) (EFieldAccess (EVar "work") "eswNodes")) (arm (PCon "Some" (PVar "node")) () (EBlock (DoLet false false (PVar "atoms") (EFieldAccess (EFieldAccess (EVar "node") "ewnPendingAtoms") "value")) (DoLet false false (PVar "leaves") (EFieldAccess (EFieldAccess (EVar "node") "ewnPendingLeaves") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "node") "ewnPendingAtoms")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "node") "ewnPendingLeaves")) (EVar "M.empty"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "propagate") (EVar "work")) (EVar "atoms")) (EVar "leaves")) (EFieldAccess (EFieldAccess (EVar "node") "ewnEdges") "value"))))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "missing queued effect equation")))))) (DoExpr (EApp (EVar "drainWork") (EVar "work")))))))
(DTypeSig false "propagate" (TyFun (TyCon "SolveWork") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyApp (TyCon "List") (TyCon "SolveEdge")) (TyCon "Unit"))))))
(DFunDef false "propagate" ((PVar "work") (PVar "atoms") (PVar "delta") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "edge") (PVar "rest"))) (EBlock (DoLet false false (PVar "leaves") (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "acc") (PVar "id") (PVar "cell")) (EIf (EApp (EApp (EVar "M.has") (EVar "id")) (EFieldAccess (EVar "edge") "eseCoverLeaves")) (EVar "acc") (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (EVar "cell")) (EVar "acc"))))) (EVar "M.empty")) (EVar "delta"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "grow") (EVar "work")) (EFieldAccess (EVar "edge") "eseTarget")) (EApp (EApp (EApp (EFieldAccess (EVar "work") "eswEscape") (EFieldAccess (EVar "edge") "eseExact")) (EVar "atoms")) (EFieldAccess (EVar "edge") "eseCoverAtoms"))) (EVar "leaves"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "linkSolutions" (TyFun (TyCon "Int") (TyFun (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyApp (TyCon "List") (TyCon "WorkNode")) (TyCon "Unit")))))
(DFunDef false "linkSolutions" ((PVar "owner") (PVar "makeJoin") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "node") (PVar "rest"))) (EBlock (DoLet false false (PVar "row") (EApp (EApp (EApp (EVar "rowOfCells") (EVar "makeJoin")) (EFieldAccess (EFieldAccess (EVar "node") "ewnAtoms") "value")) (EApp (EVar "M.values") (EFieldAccess (EFieldAccess (EVar "node") "ewnLeaves") "value")))) (DoExpr (EMatch (EUnOp "!" (EFieldAccess (EVar "node") "ewnCell")) (arm (PCon "ESummary" PWild PWild PWild) () (EApp (EApp (EApp (EVar "solveSummaryCell") (EVar "owner")) (EFieldAccess (EVar "node") "ewnCell")) (EVar "row"))) (arm PWild () (EApp (EApp (EVar "linkRow") (EFieldAccess (EVar "node") "ewnCell")) (EVar "row"))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "rowOfCells" (TyFun (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyCon "EffRow")))))
(DFunDef false "rowOfCells" (PWild (PVar "atoms") (PList)) (EApp (EApp (EVar "EffRow") (EVar "atoms")) (EVar "None")))
(DFunDef false "rowOfCells" (PWild (PVar "atoms") (PList (PVar "cell"))) (EApp (EApp (EVar "EffRow") (EVar "atoms")) (EApp (EVar "Some") (EVar "cell"))))
(DFunDef false "rowOfCells" ((PVar "makeJoin") (PVar "atoms") (PVar "cells")) (EApp (EApp (EVar "EffRow") (EVar "atoms")) (EApp (EVar "Some") (EApp (EVar "makeJoin") (EVar "cells")))))
(DTypeSig false "missingLeaves" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyCon "Bool"))))
(DFunDef false "missingLeaves" ((PVar "cells") (PVar "upper")) (EApp (EApp (EVar "anyList") (ELam ((PVar "cell")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "upper"))))) (EVar "cells")))
(DTypeSig false "ownersToProve" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))) (TyFun (TyApp (TyCon "RowRelation") (TyVar "c")) (TyCon "Bool"))))))
(DFunDef false "ownersToProve" ((PVar "scope") (PVar "frozen") (PVar "escape") (PVar "rel")) (EBlock (DoLet false false (PTuple (PVar "lowerAtoms") (PVar "lowerCells")) (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrLower"))) (DoLet false false (PTuple (PVar "upperAtoms") (PVar "upperCells")) (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrUpper"))) (DoLet false true (PVar "owners") (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EApp (EVar "outerLeaf") (EVar "scope")) (EVar "cell")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "frozen")))))) (DoExpr (EBinOp "||" (EApp (EApp (EVar "anyList") (EVar "owners")) (EVar "upperCells")) (EBinOp "&&" (EApp (EApp (EVar "anyList") (EVar "owners")) (EVar "lowerCells")) (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EVar "escape") (EFieldAccess (EVar "rel") "esrExact")) (EVar "lowerAtoms")) (EVar "upperAtoms"))))))))
(DTypeSig false "validateRelations" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "RowRelation") (TyVar "c")) (TyApp (TyCon "RowRelation") (TyVar "c")))) (TyFun (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))) (TyApp (TyCon "List") (TyApp (TyCon "SummaryFailure") (TyVar "c")))))))))
(DFunDef false "validateRelations" ((PVar "solver") (PVar "frozen") (PVar "publish") (PVar "escape") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "rel") (PVar "rest"))) (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "rowHasSummary") (EFieldAccess (EVar "rel") "esrLower")) (EApp (EVar "rowHasSummary") (EFieldAccess (EVar "rel") "esrUpper"))) (EBinOp "&&" (EVar "hasParent") (EApp (EApp (EApp (EApp (EVar "ownersToProve") (EApp (EVar "currentScope") (EVar "solver"))) (EVar "frozen")) (EVar "escape")) (EVar "rel")))) (EMatch (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value") (arm (PCons (PVar "scope") (PCons (PVar "parent") PWild)) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "handOutward") (EVar "scope")) (EVar "parent")) (EVar "publish")) (EVar "rel"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))) (arm PWild () (EBinOp "::" (ERecordCreate "SummaryFailure" ((fa "esfLower" (EFieldAccess (EVar "rel") "esrLower")) (fa "esfUpper" (EFieldAccess (EVar "rel") "esrUpper")) (fa "esfExact" (EFieldAccess (EVar "rel") "esrExact")) (fa "esfContext" (EFieldAccess (EVar "rel") "esrContext")) (fa "esfAuthority" (EVar "None")) (fa "esfWrittenUpper" (EVar "None")) (fa "esfLabel" (EVar "None")) (fa "esfResidualOf" (EVar "None")) (fa "esfForeign" (EVar "None")))) (EApp (EVar "go") (EVar "rest"))))) (EBlock (DoLet false false (PTuple (PVar "lowerAtoms") (PVar "lowerCells")) (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrLower"))) (DoLet false false (PTuple (PVar "upperAtoms") (PVar "upperCells")) (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrUpper"))) (DoLet false false (PVar "failures") (EApp (EVar "go") (EVar "rest"))) (DoLet false false (PVar "escaping") (EApp (EApp (EApp (EApp (EApp (EVar "authorityEscapes") (EApp (EVar "currentScope") (EVar "solver"))) (EFieldAccess (EVar "rel") "esrContext")) (EFieldAccess (EVar "rel") "esrExact")) (EVar "upperAtoms")) (EApp (EApp (EApp (EVar "escape") (EFieldAccess (EVar "rel") "esrExact")) (EVar "lowerAtoms")) (EVar "upperAtoms")))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "escaping")) (EApp (EApp (EVar "missingLeaves") (EVar "lowerCells")) (EApp (EVar "leafSet") (EVar "upperCells")))) (EBinOp "::" (ERecordCreate "SummaryFailure" ((fa "esfLower" (EFieldAccess (EVar "rel") "esrLower")) (fa "esfUpper" (EFieldAccess (EVar "rel") "esrUpper")) (fa "esfExact" (EFieldAccess (EVar "rel") "esrExact")) (fa "esfContext" (EFieldAccess (EVar "rel") "esrContext")) (fa "esfAuthority" (EVar "None")) (fa "esfWrittenUpper" (EVar "None")) (fa "esfLabel" (EApp (EApp (EApp (EApp (EApp (EVar "firstEscapingKey") (EVar "escaping")) (EVar "lowerAtoms")) (EVar "upperAtoms")) (EVar "escape")) (EFieldAccess (EVar "rel") "esrExact"))) (fa "esfResidualOf" (EVar "None")) (fa "esfForeign" (EVar "None")))) (EVar "failures")) (EVar "failures"))))))) (lgb "hasParent" (clause () (EMatch (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value") (arm (PCons PWild (PCons PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "firstEscapingKey" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))) (TyFun (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "firstEscapingKey" ((PCons (PVar "x") PWild) PWild PWild PWild PWild) (EApp (EVar "Some") (EApp (EVar "atomKey") (EVar "x"))))
(DFunDef false "firstEscapingKey" ((PList) (PVar "lowerAtoms") (PVar "upperAtoms") (PVar "escape") (PVar "exact")) (EMatch (EApp (EApp (EApp (EVar "escape") (EVar "exact")) (EVar "lowerAtoms")) (EVar "upperAtoms")) (arm (PCons (PVar "x") PWild) () (EApp (EVar "Some") (EApp (EVar "atomKey") (EVar "x")))) (arm (PList) () (EVar "None"))))
(DTypeSig false "authorityEscapes" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyVar "c") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))))))
(DFunDef false "authorityEscapes" ((PVar "scope") (PVar "context") (PVar "exact") (PVar "upper") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "x") (PVar "rest"))) (EBlock (DoLet false false (PVar "others") (EApp (EVar "go") (EVar "rest"))) (DoExpr (EMatch (EApp (EApp (EVar "findAtom") (EApp (EVar "atomKey") (EVar "x"))) (EVar "upper")) (arm (PCon "Some" (PVar "y")) () (EIf (EBinOp "||" (EApp (EVar "authHasVars") (EApp (EVar "atomAuth") (EVar "x"))) (EApp (EVar "authHasVars") (EApp (EVar "atomAuth") (EVar "y")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "scope") "essAuthorities")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "pair")) (ERecordCreate "AuthWanted" ((fa "awLower" (EApp (EVar "fst") (EVar "pair"))) (fa "awUpper" (EApp (EVar "snd") (EVar "pair"))) (fa "awContext" (EVar "context")) (fa "awLabel" (EApp (EVar "Some") (EApp (EVar "atomKey") (EVar "x")))) (fa "awExact" (EVar "exact")) (fa "awResidualOf" (EVar "None")) (fa "awStated" (EVar "None")) (fa "awReadFrom" (EVar "None")))))) (EApp (EApp (EVar "authSplit") (EApp (EVar "atomAuth") (EVar "x"))) (EApp (EVar "atomAuth") (EVar "y")))) (EFieldAccess (EFieldAccess (EVar "scope") "essAuthorities") "value")))) (DoExpr (EVar "others"))) (EBinOp "::" (EVar "x") (EVar "others")))) (arm (PCon "None") () (EBinOp "::" (EVar "x") (EVar "others"))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "retainRowAt" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "Int") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "retainRowAt" ((PVar "rigid") (PVar "level") (PVar "row")) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "cells")) (EApp (EVar "rowFlat") (EVar "row"))) (DoExpr (EApp (EApp (EVar "retainLeavesAt") (EVar "level")) (EVar "cells"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "cell")) (EApp (EApp (EApp (EVar "retainAuthAt") (EVar "rigid")) (EVar "level")) (EVar "cell")))) (ELit LUnit)) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "atom")) (EApp (EVar "authVars") (EApp (EVar "atomAuth") (EVar "atom"))))) (EVar "atoms"))))))
(DTypeSig false "retainAuthAt" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Unit")))))
(DFunDef false "retainAuthAt" ((PVar "rigid") (PVar "level") (PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") (PVar "old") (PVar "top") (PVar "pat") (PVar "name")) ((GBool (EBinOp "&&" (EBinOp ">" (EVar "old") (EVar "level")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "rigid")))))) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EApp (EApp (EApp (EVar "AUnbound") (EVar "id")) (EVar "level")) (EVar "top")) (EVar "pat")) (EVar "name")))) (arm PWild () (ELit LUnit))))
(DTypeSig false "retainLeavesAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyCon "Unit"))))
(DFunDef false "retainLeavesAt" ((PVar "level") (PVar "cells")) (EApp (EApp (EDictApp "each") (ELam ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "EUnbound" (PVar "id") (PVar "old")) () (EIf (EBinOp ">" (EVar "old") (EVar "level")) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EVar "EUnbound") (EVar "id")) (EVar "level"))) (ELit LUnit))) (arm PWild () (ELit LUnit))))) (EVar "cells")))
(DTypeSig true "closeSummaryScope" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "ScopeRoles") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))) (TyFun (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyFun (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Authority") (TyCon "Authority"))) (TyApp (TyCon "ScopeOutcome") (TyVar "c")))))))))))))
(DFunDef false "closeSummaryScope" ((PVar "solver") (PVar "protected") (PVar "rigidAuths") (PVar "roles") (PVar "retained") (PVar "borrowed") (PVar "escape") (PVar "makeJoin") (PVar "makeResidual") (PVar "widen")) (EBlock (DoLet false false (PVar "scope") (EApp (EVar "currentScope") (EVar "solver"))) (DoLet false false (PVar "patterned") (EApp (EVar "patternUppers") (EFieldAccess (EFieldAccess (EVar "scope") "essAuthorities") "value"))) (DoLet false false PWild (EApp (EApp (EApp (EApp (EVar "solveOwnedStaged") (EVar "scope")) (EVar "rigidAuths")) (EVar "roles")) (EVar "widen"))) (DoLet false false (PVar "widened") (EApp (EVar "orderWidened") (EApp (EVar "reverseL") (EFieldAccess (EFieldAccess (EVar "scope") "essAuthorities") "value")))) (DoLet false false (PVar "unheld") (EApp (EApp (EVar "unheldWidened") (EVar "patterned")) (EApp (EVar "reverseL") (EFieldAccess (EFieldAccess (EVar "scope") "essAuthorities") "value")))) (DoLet false false (PVar "summaries") (EApp (EVar "M.values") (EFieldAccess (EFieldAccess (EVar "scope") "essNodes") "value"))) (DoLet false false (PVar "untransferred") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "rel")) (EApp (EVar "not") (EApp (EApp (EVar "relationProven") (EVar "escape")) (EVar "rel"))))) (EApp (EVar "reverseL") (EFieldAccess (EFieldAccess (EVar "scope") "essRelations") "value")))) (DoLet false false (PVar "relationRoots") (EApp (EApp (EVar "protectedBy") (EVar "protected")) (EVar "untransferred"))) (DoLet false false (PVar "frozen") (EVar "relationRoots")) (DoLet false false (PVar "initialAllowances") (EApp (EVar "snd") (EApp (EApp (EVar "rowFlatMembers") (EListLit)) (EApp (EVar "M.values") (EFieldAccess (EFieldAccess (EVar "scope") "essAllowances") "value"))))) (DoLet false false (PVar "outward") (EApp (EApp (EVar "outerRelationLeaves") (EVar "scope")) (EVar "untransferred"))) (DoLet false false (PVar "publish") (EApp (EApp (EApp (EApp (EApp (EVar "publishedRelation") (EVar "scope")) (EVar "frozen")) (EVar "rigidAuths")) (EVar "escape")) (EVar "makeJoin"))) (DoLet false false (PVar "pending") (EApp (EApp (EApp (EApp (EVar "transferAllowanceRelations") (EVar "solver")) (EVar "publish")) (EVar "outward")) (EVar "untransferred"))) (DoExpr (EApp (EApp (EVar "transferAllowances") (EVar "solver")) (EVar "initialAllowances"))) (DoExpr (EApp (EApp (EVar "transferOutwardChoices") (EVar "solver")) (EFieldAccess (EVar "roles") "rlOutwardRows"))) (DoLet false false (PVar "retained1") (EApp (EApp (EVar "M.union") (EVar "retained")) (EApp (EApp (EMethodRef "map") (ELam (PWild) (ELit LUnit))) (EFieldAccess (EVar "roles") "rlCarriedRows")))) (DoLet false false (PVar "retained2") (EApp (EApp (EApp (EApp (EVar "collapseInclusionCycles") (EVar "scope")) (EVar "frozen")) (EVar "retained1")) (EVar "pending"))) (DoLet false false (PVar "allowanceCells") (EApp (EVar "snd") (EApp (EApp (EVar "rowFlatMembers") (EListLit)) (EApp (EVar "M.values") (EFieldAccess (EFieldAccess (EVar "scope") "essAllowances") "value"))))) (DoLet false false (PVar "allowanceRoots") (EApp (EVar "leafSet") (EVar "allowanceCells"))) (DoLet false false (PVar "inputRoots") (EApp (EVar "leafSet") (EApp (EVar "snd") (EApp (EApp (EVar "rowFlatMembers") (EListLit)) (EBinOp "++" (EApp (EVar "M.values") (EVar "borrowed")) (EApp (EVar "M.values") (EFieldAccess (EVar "roles") "rlCarriedRows"))))))) (DoLet false false (PVar "relations") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "rel")) (EApp (EVar "not") (EApp (EApp (EVar "relationProven") (EVar "escape")) (EVar "rel"))))) (EVar "pending"))) (DoLet false false (PVar "summaryNodes") (EApp (EApp (EMethodRef "map") (ELam ((PVar "node")) (EApp (EVar "newWorkNode") (EFieldAccess (EVar "node") "esnCell")))) (EFieldAccess (EFieldAccess (EVar "scope") "essNodes") "value"))) (DoLet false false (PVar "choices") (EApp (EVar "snd") (EApp (EApp (EVar "rowFlatMembers") (EListLit)) (EApp (EVar "M.values") (EFieldAccess (EFieldAccess (EVar "scope") "essExistentials") "value"))))) (DoLet false false (PVar "initial") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "nodes") (PVar "cell")) (EIf (EBinOp "&&" (EApp (EApp (EApp (EVar "eligibleUpper") (EVar "scope")) (EVar "frozen")) (EVar "cell")) (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "retained2"))) (EBinOp "&&" (EApp (EApp (EVar "M.has") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "allowanceRoots")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "inputRoots")))))) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "effvarId") (EVar "cell"))) (EApp (EVar "newWorkNode") (EVar "cell"))) (EVar "nodes")) (EVar "nodes")))) (EVar "summaryNodes")) (EVar "choices"))) (DoLet false false (PVar "leastFrozen") (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "acc") (PVar "id") PWild) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (ELit LUnit)) (EVar "acc")))) (EVar "frozen")) (EVar "retained2"))) (DoLet false false (PVar "nodes") (EApp (EApp (EApp (EApp (EVar "relationNodes") (EVar "scope")) (EVar "leastFrozen")) (EVar "relations")) (EVar "initial"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "solveEquations") (EFieldAccess (EVar "scope") "essOwner")) (EVar "nodes")) (EVar "summaries")) (EVar "relations")) (EVar "M.empty")) (EVar "escape")) (EVar "makeJoin")) (EVar "makeResidual")) (EApp (EVar "atomHeld") (EVar "widen")))) (DoLet false false (PVar "residual0") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "rel")) (EApp (EVar "not") (EApp (EApp (EVar "relationProven") (EVar "escape")) (EVar "rel"))))) (EVar "relations"))) (DoLet false false (PVar "local") (EApp (EApp (EMethodRef "filter") (EVar "summaryFreeRelation")) (EVar "residual0"))) (DoLet false false PWild (EApp (EApp (EApp (EApp (EVar "collapseInclusionCycles") (EVar "scope")) (EVar "frozen")) (EVar "retained2")) (EVar "local"))) (DoLet false false (PVar "residual") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "rel")) (EApp (EVar "not") (EApp (EApp (EVar "relationProven") (EVar "escape")) (EVar "rel"))))) (EVar "local"))) (DoLet false false (PVar "retainedNodes") (EApp (EApp (EApp (EApp (EVar "relationNodes") (EVar "scope")) (EVar "frozen")) (EVar "residual")) (EVar "M.empty"))) (DoLet false false (PVar "borrowedRoots") (EApp (EVar "leafSet") (EApp (EVar "snd") (EApp (EApp (EVar "rowFlatMembers") (EListLit)) (EBinOp "++" (EApp (EVar "M.values") (EVar "borrowed")) (EApp (EVar "M.values") (EFieldAccess (EVar "roles") "rlCarriedRows"))))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "solveEquations") (EFieldAccess (EVar "scope") "essOwner")) (EVar "retainedNodes")) (EListLit)) (EVar "residual")) (EVar "borrowedRoots")) (EVar "escape")) (EVar "makeJoin")) (EVar "makeResidual")) (EApp (EVar "atomHeld") (EVar "widen")))) (DoLet false false (PVar "bounded") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "rel")) (EApp (EVar "not") (EApp (EApp (EVar "relationProven") (EVar "escape")) (EVar "rel"))))) (EVar "residual0"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "solveFromAbove") (EVar "scope")) (EVar "frozen")) (EApp (EVar "leafSet") (EApp (EVar "snd") (EApp (EApp (EVar "rowFlatMembers") (EListLit)) (EApp (EVar "M.values") (EVar "borrowed")))))) (EVar "escape")) (EVar "makeJoin")) (EVar "widen")) (EApp (EApp (EMethodRef "filter") (EVar "summaryFreeRelation")) (EVar "bounded")))) (DoLet false false (PVar "unproven") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "rel")) (EApp (EVar "not") (EApp (EApp (EVar "relationProven") (EVar "escape")) (EVar "rel"))))) (EVar "bounded"))) (DoLet false false (PVar "decided") (EApp (EApp (EApp (EApp (EVar "withoutRootRows") (EVar "solver")) (EVar "scope")) (EVar "frozen")) (EVar "unproven"))) (DoLet false false (PVar "failures") (EApp (EApp (EApp (EApp (EApp (EVar "validateRelations") (EVar "solver")) (EVar "frozen")) (EVar "publish")) (EVar "escape")) (EVar "decided"))) (DoLet false false (PVar "eligible") (EApp (EApp (EApp (EApp (EVar "solveOwnedStaged") (EVar "scope")) (EVar "rigidAuths")) (EVar "roles")) (EVar "widen"))) (DoLet false false (PVar "outward") (EApp (EApp (EVar "withoutRigid") (EVar "rigidAuths")) (EFieldAccess (EVar "roles") "rlOutward"))) (DoLet false false (PTuple (PVar "residuals") (PVar "authFailures")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkAuthorities") (EVar "solver")) (EVar "scope")) (EVar "rigidAuths")) (EVar "outward")) (EApp (EApp (EApp (EApp (EVar "binderAuth") (EVar "scope")) (EVar "rigidAuths")) (EVar "outward")) (EVar "roles"))) (EApp (EApp (EVar "leavingScope") (EVar "rigidAuths")) (EVar "roles"))) (EVar "eligible"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "solver") "essStack")) (EMatch (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value") (arm (PCons PWild (PVar "rest")) () (EVar "rest")) (arm (PList) () (EApp (EVar "panic") (ELit (LString "effect scope stack underflow"))))))) (DoExpr (ERecordCreate "ScopeOutcome" ((fa "esoFailures" (EBinOp "++" (EVar "failures") (EVar "authFailures"))) (fa "esoResiduals" (EVar "residuals")) (fa "esoWidened" (EVar "widened")) (fa "esoUnheld" (EVar "unheld")))))))
(DTypeSig false "orderWidened" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c"))) (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c")))))
(DFunDef false "orderWidened" ((PVar "wanteds")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "w")) (EMatch (EFieldAccess (EVar "w") "awUpper") (arm (PCon "AVar" (PVar "cell")) () (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isUnboundAuth") (EVar "cell"))) (EApp (EVar "authIsTop") (EApp (EVar "AVar") (EVar "cell")))) (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "authUnknownTextVars") (EApp (EVar "authvarDomain") (EVar "cell"))) (EFieldAccess (EVar "w") "awLower"))))) (arm PWild () (EVar "False"))))) (EVar "wanteds")))
(DTypeSig false "patternUppers" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "String"))))
(DFunDef false "patternUppers" ((PVar "wanteds")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "w")) (EMatch (EFieldAccess (EVar "w") "awUpper") (arm (PCon "AVar" (PVar "cell")) ((GBool (EBinOp "&&" (EApp (EVar "isUnboundAuth") (EVar "cell")) (EApp (EVar "authvarIsPattern") (EVar "cell"))))) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "authvarId") (EVar "cell"))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "abDomain"))) (EApp (EVar "authvarBinder") (EVar "cell"))))) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EVar "M.empty")) (EVar "wanteds")))
(DTypeSig false "unheldWidened" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "AuthWanted") (TyVar "c")))))))
(DFunDef false "unheldWidened" ((PVar "patterned") (PVar "wanteds")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "w")) (EMatch (EFieldAccess (EVar "w") "awUpper") (arm (PCon "AVar" (PVar "cell")) () (EMatch (EApp (EApp (EVar "M.get") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "patterned")) (arm (PCon "Some" (PVar "domain")) ((GBool (EBinOp "&&" (EApp (EVar "authIsTop") (EApp (EVar "AVar") (EVar "cell"))) (EApp (EVar "isNonEmptyL") (EApp (EVar "authUnheldTexts") (EFieldAccess (EVar "w") "awLower")))))) (EListLit (ETuple (EVar "domain") (EVar "w")))) (arm PWild () (EListLit)))) (arm PWild () (EListLit))))) (EVar "wanteds")))
(DTypeSig false "solveFromAbove" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))) (TyFun (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Authority") (TyCon "Authority"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))) (TyCon "Unit")))))))))
(DFunDef false "solveFromAbove" ((PVar "scope") (PVar "frozen") (PVar "inputs") (PVar "escape") (PVar "makeJoin") (PVar "widen") (PVar "relations")) (EBlock (DoLet false false (PVar "bounds") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EApp (EApp (EVar "boundLeaves") (EVar "scope")) (EVar "frozen")) (EVar "escape")) (EVar "widen"))) (EVar "M.empty")) (EVar "relations"))) (DoExpr (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam (PWild (PVar "id") (PVar "bound")) (EBlock (DoLet false false (PVar "row") (EIf (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "inputs")) (EApp (EApp (EApp (EVar "rowOfCells") (EVar "makeJoin")) (EFieldAccess (EVar "bound") "ubAtoms")) (EApp (EVar "M.values") (EFieldAccess (EVar "bound") "ubMembers"))) (EApp (EApp (EVar "EffRow") (EListLit)) (EVar "None")))) (DoExpr (EApp (EApp (EVar "linkRow") (EFieldAccess (EVar "bound") "ubCell")) (EVar "row")))))) (ELit LUnit)) (EVar "bounds")))))
(DData Private "UpperBound" () ((variant "UpperBound" (ConNamed (field "ubCell" (TyApp (TyCon "Ref") (TyCon "Effvar"))) (field "ubAtoms" (TyApp (TyCon "List") (TyCon "Atom"))) (field "ubMembers" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar"))))))) ())
(DTypeSig false "boundLeaves" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))) (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Authority") (TyCon "Authority"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "UpperBound")) (TyFun (TyApp (TyCon "RowRelation") (TyVar "c")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "UpperBound")))))))))
(DFunDef false "boundLeaves" ((PVar "scope") (PVar "frozen") (PVar "escape") (PVar "widen") (PVar "bounds") (PVar "rel")) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "upperCells")) (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrUpper"))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "eligibleUpper") (EVar "scope")) (EVar "frozen"))) (EVar "upperCells")) (EVar "bounds") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "cell")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "effvarId") (EVar "cell"))) (DoLet false false (PVar "bound") (EApp (EApp (EApp (EApp (EVar "visibleBound") (EVar "widen")) (EVar "cell")) (EVar "atoms")) (EVar "upperCells"))) (DoLet false false (PVar "met") (EApp (EApp (EApp (EVar "option") (EVar "bound")) (EApp (EApp (EVar "meetBounds") (EVar "escape")) (EVar "bound"))) (EApp (EApp (EVar "M.get") (EVar "id")) (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (EVar "met")) (EVar "acc")))))) (EVar "bounds")) (EApp (EApp (EMethodRef "filter") (EApp (EApp (EVar "eligibleUpper") (EVar "scope")) (EVar "frozen"))) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrLower")))))))))
(DTypeSig false "atomHeld" (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Authority") (TyCon "Authority"))) (TyFun (TyCon "Int") (TyFun (TyCon "Atom") (TyCon "Atom")))))
(DFunDef false "atomHeld" ((PVar "widen") (PVar "level") (PCon "Atom" (PVar "label") (PVar "auth"))) (EApp (EApp (EVar "Atom") (EVar "label")) (EApp (EApp (EVar "widen") (EVar "level")) (EVar "auth"))))
(DTypeSig false "visibleBound" (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Authority") (TyCon "Authority"))) (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyCon "UpperBound"))))))
(DFunDef false "visibleBound" ((PVar "widen") (PVar "cell") (PVar "atoms") (PVar "members")) (EBlock (DoLet false false (PVar "level") (EApp (EVar "inclusionLevel") (EVar "cell"))) (DoExpr (ERecordCreate "UpperBound" ((fa "ubCell" (EVar "cell")) (fa "ubAtoms" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "atom")) (EApp (EApp (EVar "authSub") (EApp (EApp (EVar "widen") (EVar "level")) (EApp (EVar "atomAuth") (EVar "atom")))) (EApp (EVar "atomAuth") (EVar "atom"))))) (EVar "atoms"))) (fa "ubMembers" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "member")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "effvarId") (EVar "member"))) (EVar "member")) (EVar "acc")))) (EVar "M.empty")) (EVar "members"))))))))
(DTypeSig false "meetBounds" (TyFun (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))) (TyFun (TyCon "UpperBound") (TyFun (TyCon "UpperBound") (TyCon "UpperBound")))))
(DFunDef false "meetBounds" ((PVar "escape") (PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "within") (ELam ((PVar "bound") (PVar "atom")) (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EVar "escape") (EVar "False")) (EListLit (EVar "atom"))) (EFieldAccess (EVar "bound") "ubAtoms"))))) (DoExpr (ERecordCreate "UpperBound" ((fa "ubCell" (EFieldAccess (EVar "a") "ubCell")) (fa "ubAtoms" (EApp (EApp (EVar "atomsUnion") (EApp (EApp (EMethodRef "filter") (EApp (EVar "within") (EVar "b"))) (EFieldAccess (EVar "a") "ubAtoms"))) (EApp (EApp (EMethodRef "filter") (EApp (EVar "within") (EVar "a"))) (EFieldAccess (EVar "b") "ubAtoms")))) (fa "ubMembers" (EApp (EApp (EVar "M.intersection") (EFieldAccess (EVar "a") "ubMembers")) (EFieldAccess (EVar "b") "ubMembers"))))))))
(DTypeSig false "ownedFlexibleAuth" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")))))
(DFunDef false "ownedFlexibleAuth" ((PVar "scope") (PVar "rigid") (PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") (PVar "level") PWild PWild PWild) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "level") (EFieldAccess (EVar "scope") "essLevel")) (EApp (EVar "not") (EApp (EVar "isClosedLevel") (EVar "level")))) (EBinOp ">" (EVar "id") (EFieldAccess (EVar "scope") "essEffvarFloor"))) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "rigid"))))) (arm (PCon "ALink" PWild PWild PWild PWild) () (EVar "False"))))
(DTypeSig false "outerFlexibleAuth" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")))))
(DFunDef false "outerFlexibleAuth" ((PVar "scope") (PVar "rigid") (PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") (PVar "level") PWild PWild PWild) () (EBinOp "&&" (EBinOp "||" (EBinOp "<" (EVar "level") (EFieldAccess (EVar "scope") "essLevel")) (EBinOp "<=" (EVar "id") (EFieldAccess (EVar "scope") "essEffvarFloor"))) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "rigid"))))) (arm (PCon "ALink" PWild PWild PWild PWild) () (EVar "False"))))
(DTypeSig false "localRigidAuth" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")))))
(DFunDef false "localRigidAuth" (PWild (PVar "rigid") (PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") PWild PWild PWild PWild) () (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "rigid"))) (arm (PCon "ALink" PWild PWild PWild PWild) () (EVar "False"))))
(DTypeSig false "binderAuth" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "ScopeRoles") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")))))))
(DFunDef false "binderAuth" ((PVar "scope") (PVar "rigid") (PVar "outward") (PVar "roles") (PVar "cell")) (EMatch (EFieldAccess (EVar "roles") "rlTyped") (arm (PCon "Some" (PVar "typed")) ((GBool (EFieldAccess (EVar "roles") "rlBindsMembers"))) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") (PVar "level") PWild PWild PWild) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "typed")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "outward")))) (EBinOp "||" (EBinOp "&&" (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "rigid")) (EBinOp ">=" (EVar "level") (EFieldAccess (EVar "scope") "essLevel"))) (EApp (EApp (EApp (EVar "ownedFlexibleAuth") (EVar "scope")) (EVar "rigid")) (EVar "cell"))))) (arm (PCon "ALink" PWild PWild PWild PWild) () (EVar "False")))) (arm PWild () (EApp (EApp (EApp (EVar "localRigidAuth") (EVar "scope")) (EVar "rigid")) (EVar "cell")))))
(DTypeSig false "ownedSolve" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Authority") (TyCon "Authority"))) (TyCon "AuthSolve"))))))))
(DFunDef false "ownedSolve" ((PVar "scope") (PVar "rigid") (PVar "outward") (PVar "held") (PVar "internal") (PVar "widen")) (EBlock (DoLet false false (PVar "owned") (ELam ((PVar "cell")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EApp (EVar "ownedFlexibleAuth") (EVar "scope")) (EVar "rigid")) (EVar "cell")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "held")))) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "outward")))))) (DoExpr (ERecordCreate "AuthSolve" ((fa "asOwned" (EVar "owned")) (fa "asFixed" (ELam ((PVar "cell")) (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "rigid")))) (fa "asHeld" (EVar "held")) (fa "asDefaultable" (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EVar "owned") (EVar "cell")) (EApp (EVar "internal") (EVar "cell"))))) (fa "asOwed" (ELam (PWild) (EVar "False"))) (fa "asWiden" (EVar "widen")))))))
(DTypeSig false "withoutRigid" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "withoutRigid" ((PVar "rigid") (PVar "outward")) (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "acc") (PVar "id") PWild) (EIf (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "rigid")) (EVar "acc") (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (ELit LUnit)) (EVar "acc"))))) (EVar "M.empty")) (EVar "outward")))
(DTypeSig false "outsideAuth" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")))))
(DFunDef false "outsideAuth" ((PVar "scope") (PVar "outward") (PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") (PVar "level") PWild PWild PWild) () (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "outward")) (EBinOp "<" (EVar "level") (EFieldAccess (EVar "scope") "essLevel"))) (EBinOp "<=" (EVar "id") (EFieldAccess (EVar "scope") "essEffvarFloor")))) (arm (PCon "ALink" PWild PWild PWild PWild) () (EVar "False"))))
(DTypeSig false "solveOwnedStaged" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "ScopeRoles") (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Authority") (TyCon "Authority"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))))
(DFunDef false "solveOwnedStaged" ((PVar "scope") (PVar "rigid") (PVar "roles") (PVar "widen")) (EBlock (DoLet false false (PVar "quantifiable") (EApp (EFieldAccess (EVar "roles") "rlQuantified") (ELit LUnit))) (DoLet false false (PVar "outward") (EApp (EApp (EVar "withoutRigid") (EVar "rigid")) (EFieldAccess (EVar "roles") "rlOutward"))) (DoLet false true (PVar "holding") (ELam ((PVar "held")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ownedSolve") (EVar "scope")) (EVar "rigid")) (EVar "outward")) (EVar "held")) (EApp (EVar "internalAuth") (EVar "roles"))) (EVar "widen")))) (DoLet false false (PVar "wanteds") (EApp (EVar "reverseL") (EFieldAccess (EFieldAccess (EVar "scope") "essAuthorities") "value"))) (DoExpr (EApp (EApp (EVar "solveAuthorities") (EApp (EVar "holding") (EVar "quantifiable"))) (EVar "wanteds"))) (DoExpr (EIf (EApp (EVar "M.isEmpty") (EVar "quantifiable")) (EVar "M.empty") (EBlock (DoLet false false (PVar "eligible") (EApp (EApp (EApp (EApp (EVar "eligibleAuths") (EVar "scope")) (EVar "rigid")) (EVar "roles")) (EVar "outward"))) (DoExpr (EIf (EApp (EApp (EVar "solveUnjoined") (EApp (EVar "holding") (EVar "eligible"))) (EVar "wanteds")) (EBlock (DoLet false false (PVar "stillEligible") (EApp (EApp (EApp (EApp (EVar "eligibleAuths") (EVar "scope")) (EVar "rigid")) (EVar "roles")) (EVar "outward"))) (DoExpr (EApp (EApp (EVar "solveAuthorities") (EApp (EVar "holding") (EVar "stillEligible"))) (EVar "wanteds"))) (DoExpr (EVar "stillEligible"))) (EVar "eligible"))))))))
(DTypeSig false "eligibleAuths" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "ScopeRoles") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))))
(DFunDef false "eligibleAuths" ((PVar "scope") (PVar "rigid") (PVar "roles") (PVar "outward")) (EBlock (DoExpr (EApp (EApp (EVar "linkCycles") (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EApp (EApp (EVar "ownedFlexibleAuth") (EVar "scope")) (EVar "rigid")) (EVar "cell")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "outward")))))) (EFieldAccess (EFieldAccess (EVar "scope") "essAuthorities") "value"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "residualEligible") (EVar "scope")) (EApp (EFieldAccess (EVar "roles") "rlQuantified") (ELit LUnit))) (EVar "outward")) (EVar "rigid")) (EApp (EFieldAccess (EVar "roles") "rlMemberAuths") (ELit LUnit))) (EFieldAccess (EFieldAccess (EVar "scope") "essAuthorities") "value")))))
(DTypeSig false "residualEligible" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))))))
(DFunDef false "residualEligible" (PWild (PVar "quantifiable") PWild PWild PWild PWild) (EIf (EApp (EVar "M.isEmpty") (EVar "quantifiable")) (EVar "M.empty") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "residualEligible" ((PVar "scope") (PVar "quantifiable") (PVar "outward") (PVar "rigid") (PVar "mentions") (PVar "wanteds")) (EBlock (DoLet false false (PVar "mentionedBy") (EApp (EVar "membersMentioning") (EVar "mentions"))) (DoLet false false (PVar "cells") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "w")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "c")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "authvarId") (EVar "c"))) (EVar "c")) (EVar "m")))) (EVar "acc")) (EBinOp "++" (EApp (EVar "authVars") (EFieldAccess (EVar "w") "awLower")) (EApp (EVar "authVars") (EFieldAccess (EVar "w") "awUpper")))))) (EVar "M.empty")) (EVar "wanteds"))) (DoLet false false (PVar "forced") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "w")) (EIf (EApp (EVar "authIsTop") (EFieldAccess (EVar "w") "awLower")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "c")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "authvarId") (EVar "c"))) (ELit LUnit)) (EVar "m")))) (EVar "acc")) (EApp (EVar "authVars") (EFieldAccess (EVar "w") "awUpper"))) (EVar "acc")))) (EApp (EVar "pinnedAuths") (EVar "wanteds"))) (EVar "wanteds"))) (DoLet false false (PVar "outside") (ELam ((PVar "id")) (EMatch (EApp (EApp (EVar "M.get") (EVar "id")) (EVar "cells")) (arm (PCon "Some" (PVar "c")) () (EApp (EApp (EApp (EVar "outsideAuth") (EVar "scope")) (EVar "outward")) (EVar "c"))) (arm (PCon "None") () (EVar "False"))))) (DoLet false false (PVar "edges") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "w")) (EApp (EApp (EVar "linkIds") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "id")) (EApp (EVar "not") (EApp (EVar "outside") (EVar "id"))))) (EApp (EVar "wantedVarIds") (EVar "w")))) (EVar "acc")))) (EVar "M.empty")) (EVar "wanteds"))) (DoExpr (EApp (EVar "snd") (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PTuple (PVar "seen") (PVar "acc")) (PVar "id") PWild) (EIf (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "seen")) (ETuple (EVar "seen") (EVar "acc")) (EBlock (DoLet false false (PVar "comp") (EApp (EApp (EApp (EVar "componentOf") (EVar "edges")) (EListLit (EVar "id"))) (EVar "M.empty"))) (DoLet false false (PVar "seen2") (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "m") (PVar "k") PWild) (EApp (EApp (EApp (EVar "M.insert") (EVar "k")) (ELit LUnit)) (EVar "m")))) (EVar "seen")) (EVar "comp"))) (DoLet false false (PVar "ids") (EApp (EVar "M.keys") (EVar "comp"))) (DoLet false false (PVar "members") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "componentKeepers") (EVar "quantifiable")) (EVar "rigid")) (EVar "outside")) (EVar "forced")) (EVar "mentionedBy")) (EVar "ids"))) (DoExpr (ETuple (EVar "seen2") (EIf (EApp (EVar "isEmptyL") (EVar "members")) (EVar "acc") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "k")) (EIf (EApp (EVar "outside") (EVar "k")) (EVar "m") (EApp (EApp (EApp (EVar "M.insert") (EVar "k")) (EVar "members")) (EVar "m"))))) (EVar "acc")) (EVar "ids"))))))))) (ETuple (EVar "M.empty") (EVar "M.empty"))) (EVar "edges"))))))
(DTypeSig false "pinnedAuths" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "pinnedAuths" ((PVar "wanteds")) (EBlock (DoLet false true (PVar "constant") (ELam ((PVar "q")) (EApp (EVar "isEmptyL") (EApp (EVar "authVars") (EVar "q"))))) (DoLet false false (PVar "sides") (EApp (EApp (EMethodRef "map") (ELam ((PVar "w")) (ETuple (EApp (EVar "authNorm") (EFieldAccess (EVar "w") "awLower")) (EApp (EVar "authNorm") (EFieldAccess (EVar "w") "awUpper"))))) (EVar "wanteds"))) (DoLet false false (PVar "lowers") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "side")) (EMatch (EVar "side") (arm (PTuple (PVar "lower") (PCon "AVar" (PVar "cell"))) ((GBool (EApp (EVar "constant") (EVar "lower")))) (EBlock (DoLet false false (PVar "known") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "authvarId") (EVar "cell"))) (EBinOp "::" (EVar "lower") (EVar "known"))) (EVar "acc"))))) (arm PWild () (EVar "acc"))))) (EVar "M.empty")) (EVar "sides"))) (DoLet false true (PVar "meets") (ELam ((PVar "id")) (ELam ((PVar "upper")) (EApp (EApp (EVar "anyList") (EApp (EVar "authSub") (EVar "upper"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "id")) (EVar "lowers"))))))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "side")) (EMatch (EVar "side") (arm (PTuple (PCon "AVar" (PVar "cell")) (PVar "upper")) ((GBool (EBinOp "&&" (EApp (EVar "constant") (EVar "upper")) (EApp (EApp (EVar "meets") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "upper"))))) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "authvarId") (EVar "cell"))) (ELit LUnit)) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EVar "M.empty")) (EVar "sides")))))
(DTypeSig false "wantedVarIds" (TyFun (TyApp (TyCon "AuthWanted") (TyVar "c")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "wantedVarIds" ((PVar "w")) (EApp (EApp (EMethodRef "map") (EVar "authvarId")) (EBinOp "++" (EApp (EVar "authVars") (EFieldAccess (EVar "w") "awLower")) (EApp (EVar "authVars") (EFieldAccess (EVar "w") "awUpper")))))
(DTypeSig false "linkIds" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "linkIds" ((PList) (PVar "edges")) (EVar "edges"))
(DFunDef false "linkIds" ((PList (PVar "a")) (PVar "edges")) (EApp (EApp (EApp (EVar "M.insert") (EVar "a")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "a")) (EVar "edges")))) (EVar "edges")))
(DFunDef false "linkIds" ((PCons (PVar "a") (PCons (PVar "b") (PVar "rest"))) (PVar "edges")) (EBlock (DoLet false false (PVar "e1") (EApp (EApp (EApp (EVar "M.insert") (EVar "a")) (EBinOp "::" (EVar "b") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "a")) (EVar "edges"))))) (EVar "edges"))) (DoLet false false (PVar "e2") (EApp (EApp (EApp (EVar "M.insert") (EVar "b")) (EBinOp "::" (EVar "a") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "b")) (EVar "e1"))))) (EVar "e1"))) (DoExpr (EApp (EApp (EVar "linkIds") (EBinOp "::" (EVar "b") (EVar "rest"))) (EVar "e2")))))
(DTypeSig false "componentOf" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))
(DFunDef false "componentOf" (PWild (PList) (PVar "seen")) (EVar "seen"))
(DFunDef false "componentOf" ((PVar "edges") (PCons (PVar "id") (PVar "rest")) (PVar "seen")) (EIf (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "seen")) (EApp (EApp (EApp (EVar "componentOf") (EVar "edges")) (EVar "rest")) (EVar "seen")) (EApp (EApp (EApp (EVar "componentOf") (EVar "edges")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "id")) (EVar "edges"))) (EVar "rest"))) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (ELit LUnit)) (EVar "seen")))))
(DTypeSig false "componentKeepers" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))))))
(DFunDef false "componentKeepers" ((PVar "quantifiable") (PVar "rigid") (PVar "outside") (PVar "forced") (PVar "mentionedBy") (PVar "ids")) (EBlock (DoLet false false (PVar "locals") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "id")) (EApp (EVar "not") (EApp (EVar "outside") (EVar "id"))))) (EVar "ids"))) (DoLet false false (PVar "isForced") (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "forced")))) (EVar "ids"))) (DoExpr (EMatch (EVar "locals") (arm (PCons PWild PWild) ((GBool (EApp (EVar "not") (EVar "isForced")))) (EBlock (DoLet false false (PVar "keepers") (EApp (EApp (EVar "mentioningMembers") (EVar "mentionedBy")) (EVar "locals"))) (DoLet false false (PVar "quantifiedByAll") (ELam ((PVar "id")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "rigid"))) (EBinOp "==" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "id")) (EVar "quantifiable"))) (EVar "keepers"))))) (DoExpr (EIf (EApp (EApp (EVar "allList") (EVar "quantifiedByAll")) (EVar "locals")) (EVar "keepers") (EListLit))))) (arm PWild () (EListLit))))))
(DTypeSig false "membersMentioning" (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "membersMentioning" ((PVar "mentions")) (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PTuple (PVar "index") (PVar "auths")) (PVar "acc")) (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "m") (PVar "id") PWild) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (EBinOp "::" (EMethodRef "index") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "id")) (EVar "m"))))) (EVar "m")))) (EVar "acc")) (EVar "auths")))) (EVar "M.empty")) (EApp (EVar "indexed") (EVar "mentions"))))
(DTypeSig false "mentioningMembers" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "mentioningMembers" ((PVar "mentionedBy") (PVar "ids")) (EBlock (DoLet false false (PVar "members") (EApp (EApp (EMethodRef "map") (ELam ((PVar "id")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "id")) (EVar "mentionedBy"))))) (EVar "ids"))) (DoExpr (EMatch (EVar "members") (arm (PList (PVar "only")) () (EVar "only")) (arm PWild () (EApp (EVar "M.keys") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "indices")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "index")) (EApp (EApp (EApp (EVar "M.insert") (EMethodRef "index")) (ELit LUnit)) (EVar "m")))) (EVar "acc")) (EVar "indices")))) (EVar "M.empty")) (EVar "members"))))))))
(DTypeSig false "lowerBoundsOf" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyFun (TyApp (TyCon "AuthWanted") (TyVar "c")) (TyApp (TyCon "List") (TyCon "LowerBound"))))))
(DFunDef false "lowerBoundsOf" ((PVar "owned") (PVar "fixed") (PVar "w")) (EMatch (EApp (EVar "authNorm") (EFieldAccess (EVar "w") "awUpper")) (arm (PCon "AVar" (PVar "cell")) ((GBool (EApp (EVar "owned") (EVar "cell")))) (EListLit (ERecordCreate "LowerBound" ((fa "lbCell" (EVar "cell")) (fa "lbLower" (EFieldAccess (EVar "w") "awLower")) (fa "lbJoined" (EVar "False")))))) (arm (PCon "AJoin" (PVar "ms")) () (EBlock (DoLet false false (PVar "settled") (ELam ((PVar "m")) (EApp (EApp (EVar "allList") (EVar "fixed")) (EApp (EVar "authVars") (EVar "m"))))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "m")) (EApp (EVar "not") (EApp (EVar "settled") (EVar "m"))))) (EVar "ms")) (arm (PList (PCon "AVar" (PVar "cell"))) ((GBool (EApp (EVar "owned") (EVar "cell")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "lower")) (ERecordCreate "LowerBound" ((fa "lbCell" (EVar "cell")) (fa "lbLower" (EVar "lower")) (fa "lbJoined" (EVar "True")))))) (EApp (EApp (EMethodRef "filter") (EVar "settled")) (EApp (EApp (EVar "beyondFor") (EVar "w")) (EApp (EVar "AJoin") (EApp (EApp (EMethodRef "filter") (EVar "settled")) (EVar "ms"))))))) (arm PWild () (EListLit)))))) (arm PWild () (EListLit))))
(DData Private "LowerBound" () ((variant "LowerBound" (ConNamed (field "lbCell" (TyApp (TyCon "Ref") (TyCon "Authvar"))) (field "lbLower" (TyCon "Authority")) (field "lbJoined" (TyCon "Bool"))))) ())
(DData Private "AuthSolve" () ((variant "AuthSolve" (ConNamed (field "asOwned" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool"))) (field "asFixed" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool"))) (field "asHeld" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))) (field "asDefaultable" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool"))) (field "asOwed" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool"))) (field "asWiden" (TyFun (TyCon "Int") (TyFun (TyCon "Authority") (TyCon "Authority"))))))) ())
(DTypeSig false "solveAuthorities" (TyFun (TyCon "AuthSolve") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c"))) (TyCon "Unit"))))
(DFunDef false "solveAuthorities" ((PVar "solve") (PVar "wanteds")) (EIf (EApp (EApp (EVar "solveUnjoined") (EVar "solve")) (EVar "wanteds")) (EBlock (DoLet false false (PVar "bounds") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "lowerBoundsOf") (EFieldAccess (EVar "solve") "asOwned")) (EFieldAccess (EVar "solve") "asFixed"))) (EVar "wanteds"))) (DoLet false true (PVar "mentionsHeld") (ELam ((PVar "b")) (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "b") "lbJoined")) (EApp (EApp (EVar "anyList") (ELam ((PVar "cell")) (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EVar "solve") "asHeld")))) (EApp (EVar "authVars") (EFieldAccess (EVar "b") "lbLower")))))) (DoLet false false (PVar "underHeld") (EApp (EVar "boundedIds") (EApp (EApp (EMethodRef "filter") (EVar "mentionsHeld")) (EVar "bounds")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "solveLowerBounds") (EVar "False")) (EVar "solve")) (EVar "wanteds")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "b")) (EApp (EVar "not") (EBinOp "&&" (EFieldAccess (EVar "b") "lbJoined") (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EFieldAccess (EVar "b") "lbCell"))) (EVar "underHeld")))))) (EVar "bounds"))))) (ELit LUnit)))
(DTypeSig false "solveUnjoined" (TyFun (TyCon "AuthSolve") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c"))) (TyCon "Bool"))))
(DFunDef false "solveUnjoined" ((PVar "solve") (PVar "wanteds")) (EBlock (DoLet false false (PVar "bounds") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "lowerBoundsOf") (EFieldAccess (EVar "solve") "asOwned")) (EFieldAccess (EVar "solve") "asFixed"))) (EVar "wanteds"))) (DoLet false false (PVar "joined") (EApp (EVar "boundedIds") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "lbJoined"))) (EVar "bounds")))) (DoLet false false (PVar "pending") (EApp (EVar "not") (EApp (EVar "M.isEmpty") (EVar "joined")))) (DoLet false true (PVar "unjoined") (ELam ((PVar "cell")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "joined"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "solveLowerBounds") (EVar "pending")) (ERecordUpdate (EVar "solve") ((fa "asOwned" (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EFieldAccess (EVar "solve") "asOwned") (EVar "cell")) (EApp (EVar "unjoined") (EVar "cell")))))))) (EVar "wanteds")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "b")) (EApp (EVar "unjoined") (EFieldAccess (EVar "b") "lbCell")))) (EVar "bounds")))) (DoExpr (EVar "pending"))))
(DTypeSig false "boundedIds" (TyFun (TyApp (TyCon "List") (TyCon "LowerBound")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "boundedIds" ((PVar "bounds")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "b")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "authvarId") (EFieldAccess (EVar "b") "lbCell"))) (ELit LUnit)) (EVar "acc")))) (EVar "M.empty")) (EVar "bounds")))
(DTypeSig false "solveLowerBounds" (TyFun (TyCon "Bool") (TyFun (TyCon "AuthSolve") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c"))) (TyFun (TyApp (TyCon "List") (TyCon "LowerBound")) (TyCon "Unit"))))))
(DFunDef false "solveLowerBounds" ((PVar "pending") (PVar "solve") (PVar "wanteds") (PVar "bounds")) (EBlock (DoLet false false (PVar "defaultNow") (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EVar "not") (EVar "pending")) (EApp (EFieldAccess (EVar "solve") "asDefaultable") (EVar "cell"))))) (DoLet false false (PVar "lowers") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "b")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "authvarId") (EFieldAccess (EVar "b") "lbCell"))) (DoExpr (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (ETuple (EFieldAccess (EVar "b") "lbCell") (EBinOp "::" (EFieldAccess (EVar "b") "lbLower") (EApp (EApp (EVar "lowersOf") (EVar "id")) (EVar "acc"))))) (EVar "acc")))))) (EVar "M.empty")) (EVar "bounds"))) (DoExpr (EMatch (EApp (EVar "M.keys") (EVar "lowers")) (arm (PList) () (EApp (EApp (EVar "bottomUnbounded") (EVar "defaultNow")) (EVar "wanteds"))) (arm (PVar "ids") () (EBlock (DoLet false false (PVar "names") (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EVar "ids"))) (DoLet false false (PVar "idOfName") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "id")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "intToString") (EVar "id"))) (EVar "id")) (EVar "acc")))) (EVar "M.empty")) (EVar "ids"))) (DoLet false false (PVar "edges") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "id")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "intToString") (EVar "id"))) (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EApp (EApp (EApp (EVar "dependencies") (EFieldAccess (EVar "solve") "asOwned")) (EVar "lowers")) (EApp (EVar "snd") (EApp (EApp (EVar "nodeOf") (EVar "id")) (EVar "lowers")))))) (EVar "acc")))) (EVar "M.empty")) (EVar "ids"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "members")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "solveClass") (EVar "lowers")) (EVar "idOfName")) (EFieldAccess (EVar "solve") "asOwed")) (EFieldAccess (EVar "solve") "asDefaultable")) (EFieldAccess (EVar "solve") "asWiden")) (EVar "members")))) (ELit LUnit)) (EApp (EApp (EVar "tarjanSCCs") (EVar "names")) (EVar "edges")))) (DoExpr (EApp (EApp (EVar "bottomUnbounded") (EVar "defaultNow")) (EVar "wanteds")))))))))
(DTypeSig false "bottomUnbounded" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c"))) (TyCon "Unit"))))
(DFunDef false "bottomUnbounded" ((PVar "owned") (PVar "wanteds")) (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "w")) (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "cell")) (EIf (EBinOp "&&" (EApp (EVar "isUnboundAuth") (EVar "cell")) (EApp (EVar "owned") (EVar "cell"))) (EApp (EApp (EVar "linkAuthvar") (EVar "cell")) (EApp (EVar "AJoin") (EListLit))) (ELit LUnit)))) (ELit LUnit)) (EBinOp "++" (EApp (EVar "snd") (EApp (EVar "authNormVars") (EFieldAccess (EVar "w") "awLower"))) (EApp (EVar "snd") (EApp (EVar "authNormVars") (EFieldAccess (EVar "w") "awUpper"))))))) (ELit LUnit)) (EVar "wanteds")))
(DTypeSig false "isUnboundAuth" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")))
(DFunDef false "isUnboundAuth" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" PWild PWild PWild PWild PWild) () (EVar "True")) (arm (PCon "ALink" PWild PWild PWild PWild) () (EVar "False"))))
(DTypeSig false "lowersOf" (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyApp (TyCon "List") (TyCon "Authority")))) (TyApp (TyCon "List") (TyCon "Authority")))))
(DFunDef false "lowersOf" ((PVar "id") (PVar "m")) (EMatch (EApp (EApp (EVar "M.get") (EVar "id")) (EVar "m")) (arm (PCon "Some" (PTuple PWild (PVar "ls"))) () (EVar "ls")) (arm (PCon "None") () (EListLit))))
(DTypeSig false "nodeOf" (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyApp (TyCon "List") (TyVar "a")))) (TyTuple (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "nodeOf" ((PVar "id") (PVar "m")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "missing authority equation vertex"))) (EApp (EApp (EVar "M.get") (EVar "id")) (EVar "m"))))
(DTypeSig false "dependencies" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyApp (TyCon "List") (TyCon "Authority")))) (TyFun (TyApp (TyCon "List") (TyCon "Authority")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "dependencies" ((PVar "owned") (PVar "nodes") (PVar "ls")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "q")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "cell")) (EIf (EBinOp "&&" (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "nodes")) (EApp (EVar "owned") (EVar "cell"))) (EListLit (EApp (EVar "authvarId") (EVar "cell"))) (EListLit)))) (EApp (EVar "authVars") (EVar "q"))))) (EVar "ls")))
(DTypeSig false "solveClass" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyApp (TyCon "List") (TyCon "Authority")))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Authority") (TyCon "Authority"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))))))
(DFunDef false "solveClass" ((PVar "nodes") (PVar "idOfName") (PVar "owed") (PVar "defaultable") (PVar "widen") (PVar "members")) (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EMethodRef "map") (EApp (EVar "idOfVertex") (EVar "idOfName"))) (EVar "members"))) (DoLet false false (PVar "cells") (EApp (EApp (EMethodRef "map") (ELam ((PVar "id")) (EApp (EVar "fst") (EApp (EApp (EVar "nodeOf") (EVar "id")) (EVar "nodes"))))) (EVar "ids"))) (DoLet false false (PVar "held") (EApp (EApp (EMethodRef "filter") (EVar "owed")) (EVar "cells"))) (DoExpr (EMatch (EBinOp "++" (EVar "held") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "cell")) (EApp (EVar "not") (EApp (EVar "owed") (EVar "cell"))))) (EVar "cells"))) (arm (PList) () (ELit LUnit)) (arm (PCons (PVar "rep") (PVar "rest")) () (EIf (EApp (EApp (EVar "mixedOrders") (EVar "rep")) (EVar "rest")) (EApp (EVar "topEach") (EBinOp "::" (EVar "rep") (EVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "linkCycle") (EVar "rep")) (EVar "rest"))) (DoLet false false (PVar "all") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "id")) (EApp (EVar "snd") (EApp (EApp (EVar "nodeOf") (EVar "id")) (EVar "nodes"))))) (EVar "ids"))) (DoLet false false (PVar "kept") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "q")) (EApp (EVar "not") (EApp (EApp (EVar "isVar") (EApp (EVar "authvarId") (EVar "rep"))) (EVar "q"))))) (EApp (EVar "authElements") (EApp (EVar "authJoinAll") (EDictApp "all"))))) (DoLet false false (PVar "undetermined") (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "held")) (EApp (EApp (EVar "allList") (EApp (EVar "defaultedNext") (EVar "defaultable"))) (EVar "kept")))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "kept")) (EApp (EVar "not") (EVar "undetermined"))) (EApp (EApp (EVar "linkAuthvar") (EVar "rep")) (EApp (EApp (EVar "widen") (EApp (EVar "authvarLevel") (EVar "rep"))) (EApp (EVar "authJoinAll") (EVar "kept")))) (ELit LUnit))))))))))
(DTypeSig false "defaultedNext" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "defaultedNext" ((PVar "defaultable") (PCon "AVar" (PVar "cell"))) (EBinOp "&&" (EApp (EVar "isUnboundAuth") (EVar "cell")) (EApp (EVar "defaultable") (EVar "cell"))))
(DFunDef false "defaultedNext" ((PVar "defaultable") (PCon "AProduct" (PVar "axes"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "axis")) (EApp (EApp (EVar "defaultedNext") (EVar "defaultable")) (EApp (EVar "snd") (EVar "axis"))))) (EVar "axes")))
(DFunDef false "defaultedNext" ((PVar "defaultable") (PCon "AJoin" (PCons (PVar "m") (PVar "ms")))) (EApp (EApp (EVar "allList") (EApp (EVar "defaultedNext") (EVar "defaultable"))) (EBinOp "::" (EVar "m") (EVar "ms"))))
(DFunDef false "defaultedNext" (PWild (POr (PCon "AConst" PWild) (PCon "AJoin" (PList)))) (EVar "False"))
(DTypeSig false "mixedOrders" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyCon "Bool"))))
(DFunDef false "mixedOrders" ((PVar "rep") (PVar "others")) (EApp (EApp (EVar "anyList") (ELam ((PVar "cell")) (EBinOp "||" (EBinOp "/=" (EApp (EVar "authOrder") (EApp (EVar "AVar") (EVar "cell"))) (EApp (EVar "authOrder") (EApp (EVar "AVar") (EVar "rep")))) (EApp (EApp (EVar "domainsApart") (EApp (EVar "authvarDomain") (EVar "rep"))) (EApp (EVar "authvarDomain") (EVar "cell")))))) (EVar "others")))
(DTypeSig false "topEach" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyCon "Unit")))
(DFunDef false "topEach" ((PVar "cells")) (EApp (EApp (EDictApp "each") (ELam ((PVar "cell")) (EApp (EApp (EVar "linkAuthvar") (EVar "cell")) (EApp (EVar "authTop") (EApp (EVar "authvarDomain") (EVar "cell")))))) (EVar "cells")))
(DTypeSig false "linkCycle" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyCon "Unit"))))
(DFunDef false "linkCycle" ((PVar "rep") (PVar "others")) (EIf (EApp (EApp (EVar "mixedOrders") (EVar "rep")) (EVar "others")) (EApp (EVar "topEach") (EBinOp "::" (EVar "rep") (EVar "others"))) (EBlock (DoLet false false (PVar "oldest") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "cell")) (EApp (EApp (EMethodRef "min") (EVar "acc")) (EApp (EVar "authvarLevel") (EVar "cell"))))) (EApp (EVar "authvarLevel") (EVar "rep"))) (EVar "others"))) (DoExpr (EApp (EApp (EApp (EVar "retainAuthAt") (EVar "M.empty")) (EVar "oldest")) (EVar "rep"))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (EVar "authvarIsPattern")) (EBinOp "::" (EVar "rep") (EVar "others"))) (EApp (EVar "markAuthvarPattern") (EVar "rep")) (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "cell")) (EApp (EApp (EVar "linkAuthvar") (EVar "cell")) (EApp (EVar "AVar") (EVar "rep"))))) (EVar "others"))))))
(DTypeSig false "linkCycles" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c"))) (TyCon "Unit"))))
(DFunDef false "linkCycles" ((PVar "owned") (PVar "wanteds")) (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "w")) (EMatch (EApp (EVar "authNorm") (EFieldAccess (EVar "w") "awUpper")) (arm (PCon "AVar" (PVar "cell")) ((GBool (EApp (EVar "owned") (EVar "cell")))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "lower")) (EMatch (EVar "lower") (arm (PCon "AVar" (PVar "other")) ((GBool (EApp (EVar "owned") (EVar "other")))) (EApp (EApp (EApp (EVar "insertBound") (EVar "cell")) (EVar "other")) (EVar "m"))) (arm PWild () (EVar "m"))))) (EVar "acc")) (EApp (EVar "authElements") (EFieldAccess (EVar "w") "awLower")))) (arm PWild () (EVar "acc"))))) (EVar "M.empty")) (EVar "wanteds"))) (DoLet false false (PVar "edges") (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "acc") (PVar "id") (PVar "node")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "intToString") (EVar "id"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "lower")) (EApp (EVar "intToString") (EApp (EVar "authvarId") (EVar "lower"))))) (EApp (EVar "snd") (EVar "node")))) (EVar "acc")))) (EVar "M.empty")) (EVar "cells"))) (DoLet false false (PVar "idOfName") (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "acc") (PVar "id") PWild) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "intToString") (EVar "id"))) (EVar "id")) (EVar "acc")))) (EVar "M.empty")) (EVar "cells"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "names")) (EMatch (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EVar "fst") (EApp (EApp (EVar "nodeOf") (EApp (EApp (EVar "idOfVertex") (EVar "idOfName")) (EVar "n"))) (EVar "cells"))))) (EVar "names")) (arm (PCons (PVar "rep") (PVar "others")) ((GBool (EApp (EVar "isNonEmptyL") (EVar "others")))) (EApp (EApp (EVar "linkCycle") (EVar "rep")) (EVar "others"))) (arm PWild () (ELit LUnit))))) (EApp (EApp (EVar "tarjanSCCs") (EApp (EVar "M.keys") (EVar "edges"))) (EVar "edges"))))))
(DTypeSig false "insertBound" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar")))))))))
(DFunDef false "insertBound" ((PVar "cell") (PVar "lower") (PVar "cells")) (EBlock (DoLet false false (PVar "lowers") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "snd")) (EApp (EApp (EVar "M.get") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "cells")))) (DoLet false false (PVar "bounded") (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "authvarId") (EVar "cell"))) (ETuple (EVar "cell") (EBinOp "::" (EVar "lower") (EVar "lowers")))) (EVar "cells"))) (DoExpr (EIf (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "lower"))) (EVar "bounded")) (EVar "bounded") (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "authvarId") (EVar "lower"))) (ETuple (EVar "lower") (EListLit))) (EVar "bounded"))))))
(DTypeSig false "idOfVertex" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "idOfVertex" ((PVar "idOfName") (PVar "name")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "missing authority vertex name"))) (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "idOfName"))))
(DTypeSig false "isVar" (TyFun (TyCon "Int") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "isVar" ((PVar "id") (PCon "AVar" (PVar "cell"))) (EBinOp "==" (EApp (EVar "authvarId") (EVar "cell")) (EVar "id")))
(DFunDef false "isVar" (PWild PWild) (EVar "False"))
(DTypeSig false "checkAuthorities" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "AuthWanted") (TyVar "c")))) (TyApp (TyCon "List") (TyApp (TyCon "SummaryFailure") (TyVar "c"))))))))))))
(DFunDef false "checkAuthorities" ((PVar "solver") (PVar "scope") (PVar "rigid") (PVar "outward") (PVar "binder") (PVar "leaving") (PVar "eligible")) (EBlock (DoLet false false (PVar "wanteds") (EApp (EVar "reverseL") (EFieldAccess (EFieldAccess (EVar "scope") "essAuthorities") "value"))) (DoLet false false (PVar "keep") (EApp (EApp (EVar "keptResidual") (EApp (EApp (EVar "outsideAuth") (EVar "scope")) (EVar "outward"))) (EVar "eligible"))) (DoLet false false (PVar "kept") (EApp (EApp (EMethodRef "filterMap") (EVar "keep")) (EVar "wanteds"))) (DoLet false false (PVar "decided") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "w")) (EApp (EVar "isNone") (EApp (EVar "keep") (EVar "w"))))) (EVar "wanteds"))) (DoExpr (ETuple (EApp (EApp (EVar "distinctResiduals") (EVar "kept")) (EVar "M.empty")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "decideAuthorities") (EVar "solver")) (EVar "scope")) (EVar "rigid")) (EVar "outward")) (EVar "binder")) (EVar "leaving")) (EVar "decided"))))))
(DTypeSig false "distinctResiduals" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "AuthWanted") (TyVar "c")))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c")))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "AuthWanted") (TyVar "c")))))))
(DFunDef false "distinctResiduals" ((PList) PWild) (EListLit))
(DFunDef false "distinctResiduals" ((PCons (PTuple (PVar "members") (PVar "w")) (PVar "rest")) (PVar "seen")) (EBlock (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "relationSideKey") (EFieldAccess (EVar "w") "awLower")))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "relationSideKey") (EFieldAccess (EVar "w") "awUpper")))) (ELit (LString "")))) (DoLet false false (PVar "alike") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "key")) (EVar "seen")))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (EApp (EVar "sameRelation") (EVar "w"))) (EVar "alike")) (EApp (EApp (EVar "distinctResiduals") (EVar "rest")) (EVar "seen")) (EBinOp "::" (ETuple (EVar "members") (EVar "w")) (EApp (EApp (EVar "distinctResiduals") (EVar "rest")) (EApp (EApp (EApp (EVar "M.insert") (EVar "key")) (EBinOp "::" (EVar "w") (EVar "alike"))) (EVar "seen"))))))))
(DTypeSig false "relationSideKey" (TyFun (TyCon "Authority") (TyCon "String")))
(DFunDef false "relationSideKey" ((PVar "q")) (EApp (EApp (EVar "renderAuthorityWith") (ELam ((PVar "cell")) (EBinOp "++" (EBinOp "++" (ELit (LString "k")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "authvarId") (EVar "cell"))))) (ELit (LString ""))))) (EVar "q")))
(DTypeSig false "sameRelation" (TyFun (TyApp (TyCon "AuthWanted") (TyVar "c")) (TyFun (TyApp (TyCon "AuthWanted") (TyVar "c")) (TyCon "Bool"))))
(DFunDef false "sameRelation" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "a") "awExact") (EFieldAccess (EVar "b") "awExact")) (EApp (EApp (EVar "sameAuthority") (EFieldAccess (EVar "a") "awLower")) (EFieldAccess (EVar "b") "awLower"))) (EApp (EApp (EVar "sameAuthority") (EFieldAccess (EVar "a") "awUpper")) (EFieldAccess (EVar "b") "awUpper"))))
(DTypeSig false "sameAuthority" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "sameAuthority" ((PVar "p") (PVar "q")) (EBinOp "&&" (EApp (EApp (EVar "authSubN") (EVar "p")) (EVar "q")) (EApp (EApp (EVar "authSubN") (EVar "q")) (EVar "p"))))
(DTypeSig false "keptResidual" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "AuthWanted") (TyVar "c")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "AuthWanted") (TyVar "c"))))))))
(DFunDef false "keptResidual" ((PVar "outside") (PVar "eligible") (PVar "w")) (EBlock (DoLet false false (PTuple (PVar "lo") (PVar "lowerVars")) (EApp (EVar "authNormVars") (EFieldAccess (EVar "w") "awLower"))) (DoLet false false (PTuple (PVar "hi") (PVar "upperVars")) (EApp (EVar "authNormVars") (EFieldAccess (EVar "w") "awUpper"))) (DoLet false false (PVar "cells") (EBinOp "++" (EVar "lowerVars") (EVar "upperVars"))) (DoLet false true (PVar "isKept") (ELam ((PVar "c")) (EBinOp "||" (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "c"))) (EVar "eligible")) (EApp (EVar "outside") (EVar "c"))))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "c")) (EApp (EApp (EVar "M.get") (EApp (EVar "authvarId") (EVar "c"))) (EVar "eligible")))) (EVar "cells")) (arm (PCons (PVar "members") PWild) ((GBool (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EApp (EVar "proven") (EVar "w")) (EVar "lo")) (EVar "hi"))) (EApp (EApp (EVar "allList") (EVar "isKept")) (EVar "cells"))))) (EBlock (DoLet false false (PVar "kept") (ERecordCreate "AuthWanted" ((fa "awLower" (EVar "lo")) (fa "awUpper" (EVar "hi")) (fa "awContext" (EFieldAccess (EVar "w") "awContext")) (fa "awLabel" (EFieldAccess (EVar "w") "awLabel")) (fa "awExact" (EFieldAccess (EVar "w") "awExact")) (fa "awResidualOf" (EFieldAccess (EVar "w") "awResidualOf")) (fa "awStated" (EFieldAccess (EVar "w") "awStated")) (fa "awReadFrom" (EFieldAccess (EVar "w") "awReadFrom"))))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "members") (EVar "kept")))))) (arm PWild () (EVar "None"))))))
(DTypeSig false "decideAuthorities" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c"))) (TyApp (TyCon "List") (TyApp (TyCon "SummaryFailure") (TyVar "c")))))))))))
(DFunDef false "decideAuthorities" ((PVar "solver") (PVar "scope") (PVar "rigid") (PVar "outward") (PVar "binder") (PVar "leaves") (PVar "wanteds")) (EApp (EApp (EVar "distinctFailures") (ELam (PWild) (ELit (LString "")))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "w")) (EBlock (DoLet false false (PTuple (PVar "lo") (PVar "lowerVars")) (EApp (EVar "authNormVars") (EFieldAccess (EVar "w") "awLower"))) (DoLet false false (PTuple (PVar "hi") (PVar "upperVars")) (EApp (EVar "authNormVars") (EFieldAccess (EVar "w") "awUpper"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "proven") (EVar "w")) (EVar "lo")) (EVar "hi")) (EListLit) (EBlock (DoLet false false (PVar "leaving") (EApp (EApp (EMethodRef "filter") (EVar "leaves")) (EBinOp "++" (EVar "lowerVars") (EVar "upperVars")))) (DoLet false false (PVar "moved") (EIf (EApp (EVar "isEmptyL") (EVar "leaving")) (EVar "w") (EApp (EApp (EApp (EApp (EVar "withoutLeaving") (EVar "leaving")) (EVar "w")) (EVar "lo")) (EVar "hi")))) (DoLet false false (PTuple (PVar "outLo") (PVar "outLowerVars")) (EApp (EVar "authNormVars") (EFieldAccess (EVar "moved") "awLower"))) (DoLet false false (PTuple (PVar "outHi") (PVar "outUpperVars")) (EApp (EVar "authNormVars") (EFieldAccess (EVar "moved") "awUpper"))) (DoLet false false (PVar "cells") (EBinOp "++" (EVar "outLowerVars") (EVar "outUpperVars"))) (DoLet false false (PVar "transferable") (EBinOp "&&" (EBinOp "||" (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "c"))) (EVar "outward")))) (EVar "cells")) (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "outerFlexibleAuth") (EVar "scope")) (EVar "rigid"))) (EVar "cells"))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "binder")) (EVar "cells"))))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "leaving")) (EApp (EApp (EApp (EVar "proven") (EVar "moved")) (EVar "outLo")) (EVar "outHi"))) (EListLit) (EIf (EVar "transferable") (EBlock (DoLet false false (PVar "owed") (ERecordUpdate (EVar "moved") ((fa "awLower" (EVar "outLo"))))) (DoExpr (EMatch (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value") (arm (PCons PWild (PCons (PVar "parent") PWild)) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "parent") "essAuthorities")) (EBinOp "::" (EVar "owed") (EFieldAccess (EFieldAccess (EVar "parent") "essAuthorities") "value")))) (arm PWild () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "solver") "essRoot")) (EBinOp "::" (EVar "owed") (EFieldAccess (EFieldAccess (EVar "solver") "essRoot") "value")))))) (DoExpr (EListLit))) (EListLit (EApp (EApp (EApp (EApp (EVar "unprovenFailure") (EVar "wanteds")) (EVar "w")) (EVar "lo")) (EVar "hi")))))))))))) (EVar "wanteds"))))
(DTypeSig false "leavingScope" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "ScopeRoles") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")))))
(DFunDef false "leavingScope" ((PVar "rigid") (PVar "roles") (PVar "cell")) (EMatch (ETuple (EFieldAccess (EVar "roles") "rlRigidAfter") (EUnOp "!" (EVar "cell"))) (arm (PTuple (PCon "Some" (PVar "after")) (PCon "AUnbound" (PVar "id") PWild PWild PWild PWild)) () (EBinOp "&&" (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "rigid")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "after"))))) (arm PWild () (EVar "False"))))
(DTypeSig false "withoutLeaving" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyFun (TyApp (TyCon "AuthWanted") (TyVar "c")) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "AuthWanted") (TyVar "c")))))))
(DFunDef false "withoutLeaving" ((PVar "leaving") (PVar "w") (PVar "lo") (PVar "hi")) (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "cell")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "authvarId") (EVar "cell"))) (ELit LUnit)) (EVar "acc")))) (EVar "M.empty")) (EVar "leaving"))) (DoLet false false (PVar "unheld") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "m")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "proven") (EVar "w")) (EVar "m")) (EVar "hi"))))) (EApp (EVar "authElements") (EVar "lo")))) (DoExpr (ERecordUpdate (EVar "w") ((fa "awLower" (EApp (EApp (EApp (EVar "readingAs") (ELam ((PVar "cell")) (EApp (EVar "authTop") (EApp (EVar "authvarDomain") (EVar "cell"))))) (EVar "ids")) (EApp (EVar "authJoinAll") (EVar "unheld")))) (fa "awUpper" (EApp (EApp (EApp (EVar "readingAs") (ELam (PWild) (EApp (EVar "AJoin") (EListLit)))) (EVar "ids")) (EVar "hi"))) (fa "awStated" (EApp (EVar "Some") (EApp (EApp (EVar "optionOr") (ETuple (EVar "lo") (EFieldAccess (EVar "w") "awUpper"))) (EFieldAccess (EVar "w") "awStated")))))))))
(DTypeSig false "readingAs" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Authority")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "Authority") (TyCon "Authority")))))
(DFunDef false "readingAs" ((PVar "reading") (PVar "ids") (PVar "q")) (ELetGroup ((lgb "go" (clause ((PVar "term")) (EMatch (EApp (EVar "authNorm") (EVar "term")) (arm (PCon "AVar" (PVar "cell")) () (EIf (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "ids")) (EApp (EVar "reading") (EVar "cell")) (EApp (EVar "AVar") (EVar "cell")))) (arm (PCon "AJoin" (PVar "ms")) () (EApp (EVar "authJoinAll") (EApp (EApp (EMethodRef "map") (EVar "go")) (EVar "ms")))) (arm (PCon "AProduct" (PVar "axes")) () (EApp (EVar "authNorm") (EApp (EVar "AProduct") (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (ETuple (EApp (EVar "fst") (EVar "a")) (EApp (EVar "go") (EApp (EVar "snd") (EVar "a")))))) (EVar "axes"))))) (arm (PAs "c" (PCon "AConst" PWild)) () (EVar "c")))))) (EApp (EVar "go") (EVar "q"))))
(DTypeSig false "distinctFailures" (TyFun (TyFun (TyVar "c") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "SummaryFailure") (TyVar "c"))) (TyApp (TyCon "List") (TyApp (TyCon "SummaryFailure") (TyVar "c"))))))
(DFunDef false "distinctFailures" ((PVar "site") (PVar "failures")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EListLit)) (clause ((PCons (PVar "f") (PVar "rest")) (PVar "seen")) (EMatch (EFieldAccess (EVar "f") "esfAuthority") (arm (PCon "Some" (PTuple (PVar "lo") (PVar "hi"))) () (EBlock (DoLet false false (PVar "a") (EApp (EVar "relationSideKey") (EVar "lo"))) (DoLet false false (PVar "b") (EApp (EVar "relationSideKey") (EVar "hi"))) (DoLet false false (PVar "pair") (EIf (EApp (EVar "not") (EFieldAccess (EVar "f") "esfExact")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString ""))) (EIf (EBinOp "<=" (EVar "a") (EVar "b")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "=")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "=")) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "")))))) (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "site") (EFieldAccess (EVar "f") "esfContext")))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "pair"))) (ELit (LString "")))) (DoExpr (EIf (EApp (EApp (EVar "M.has") (EVar "key")) (EVar "seen")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen")) (EBinOp "::" (EVar "f") (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "M.insert") (EVar "key")) (ELit LUnit)) (EVar "seen")))))))) (arm (PCon "None") () (EBinOp "::" (EVar "f") (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen")))))))) (EApp (EApp (EVar "go") (EVar "failures")) (EVar "M.empty"))))
(DTypeSig true "closeRootAuthorities" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Authority") (TyCon "Authority"))) (TyFun (TyFun (TyVar "c") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "SummaryFailure") (TyVar "c")))))))))
(DFunDef false "closeRootAuthorities" ((PVar "solver") (PVar "rigid") (PVar "exported") (PVar "widen") (PVar "site")) (EBlock (DoLet false false (PVar "wanteds") (EApp (EVar "reverseL") (EFieldAccess (EFieldAccess (EVar "solver") "essRoot") "value"))) (DoLet false false (PVar "owned") (ELam ((PVar "cell")) (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "rigid")) (EApp (EVar "isClosedLevel") (EApp (EVar "authvarLevel") (EVar "cell"))))))) (DoExpr (EApp (EApp (EVar "solveAuthorities") (ERecordCreate "AuthSolve" ((fa "asOwned" (EVar "owned")) (fa "asFixed" (ELam ((PVar "cell")) (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "rigid")))) (fa "asHeld" (EVar "M.empty")) (fa "asDefaultable" (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EVar "owned") (EVar "cell")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "exported")))))) (fa "asOwed" (ELam ((PVar "cell")) (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "exported")))) (fa "asWiden" (EVar "widen"))))) (EVar "wanteds"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "solver") "essRoot")) (EListLit))) (DoExpr (EApp (EApp (EVar "distinctFailures") (EVar "site")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "w")) (EBlock (DoLet false false (PVar "lo") (EApp (EVar "authNorm") (EFieldAccess (EVar "w") "awLower"))) (DoLet false false (PVar "hi") (EApp (EVar "authNorm") (EFieldAccess (EVar "w") "awUpper"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "proven") (EVar "w")) (EVar "lo")) (EVar "hi")) (EListLit) (EListLit (EApp (EApp (EApp (EApp (EVar "unprovenFailure") (EVar "wanteds")) (EVar "w")) (EVar "lo")) (EVar "hi")))))))) (EVar "wanteds"))))))
(DTypeSig false "proven" (TyFun (TyApp (TyCon "AuthWanted") (TyVar "c")) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Bool")))))
(DFunDef false "proven" ((PVar "w") (PVar "lo") (PVar "hi")) (EBinOp "&&" (EApp (EApp (EVar "authSubN") (EVar "lo")) (EVar "hi")) (EBinOp "||" (EApp (EVar "isSome") (EFieldAccess (EVar "w") "awLabel")) (EApp (EVar "isNone") (EApp (EApp (EVar "pathReadingUnmet") (EVar "lo")) (EVar "hi"))))))
(DTypeSig false "beyondFor" (TyFun (TyApp (TyCon "AuthWanted") (TyVar "c")) (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "Authority")))))
(DFunDef false "beyondFor" ((PVar "w") (PVar "bound")) (EMatch (EFieldAccess (EVar "w") "awLabel") (arm (PCon "Some" PWild) () (EApp (EApp (EVar "authBeyond") (EFieldAccess (EVar "w") "awLower")) (EVar "bound"))) (arm (PCon "None") () (EBinOp "++" (EApp (EApp (EVar "authBeyond") (EFieldAccess (EVar "w") "awLower")) (EVar "bound")) (EApp (EApp (EVar "authPathBeyond") (EFieldAccess (EVar "w") "awLower")) (EVar "bound"))))))
(DTypeSig false "unprovenFailure" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c"))) (TyFun (TyApp (TyCon "AuthWanted") (TyVar "c")) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "SummaryFailure") (TyVar "c")))))))
(DFunDef false "unprovenFailure" ((PVar "wanteds") (PVar "w") (PVar "lo") (PVar "hi")) (EMatch (EFieldAccess (EVar "w") "awStated") (arm (PCon "Some" (PTuple (PVar "statedLo") (PVar "statedHi"))) () (EBlock (DoLet false false (PVar "stated") (ERecordUpdate (EVar "w") ((fa "awUpper" (EVar "statedHi")) (fa "awStated" (EVar "None"))))) (DoExpr (EApp (EApp (EApp (EVar "authorityFailure") (EVar "stated")) (EApp (EVar "authNorm") (EVar "statedLo"))) (EApp (EVar "authNorm") (EVar "statedHi")))))) (arm (PCon "None") () (EMatch (ETuple (EFieldAccess (EVar "w") "awLabel") (EFieldAccess (EVar "w") "awExact") (EApp (EApp (EVar "pathReadingUnmet") (EVar "lo")) (EVar "hi"))) (arm (PTuple (PCon "None") (PCon "False") (PCon "Some" (PVar "asPath"))) () (EApp (EApp (EApp (EVar "authorityFailure") (EVar "w")) (EVar "lo")) (EVar "asPath"))) (arm PWild () (EBlock (DoLet false false (PVar "failure") (EApp (EApp (EApp (EVar "authorityFailure") (EVar "w")) (EVar "lo")) (EVar "hi"))) (DoExpr (ERecordUpdate (EVar "failure") ((fa "esfForeign" (EApp (EApp (EApp (EVar "foreignLower") (EVar "wanteds")) (EFieldAccess (EVar "w") "awLower")) (EVar "lo"))))))))))))
(DTypeSig false "foreignLower" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "AuthWanted") (TyVar "c"))) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyCon "Authority"))))))
(DFunDef false "foreignLower" ((PVar "wanteds") (PVar "lower") (PVar "solved")) (ELetGroup ((lgb "isForeign" (clause ((PVar "p")) (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "authOrder") (EVar "p"))) (EBinOp "/=" (EApp (EVar "authOrder") (EVar "p")) (EApp (EVar "authOrder") (EVar "solved")))))) (lgb "go" (clause (PWild (PList)) (EVar "None")) (clause ((PVar "seen") (PCons (PCon "AVar" (PVar "cell")) (PVar "rest"))) (EIf (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "seen")) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "below") (EBinOp "|>" (EBinOp "|>" (EVar "wanteds") (EApp (EMethodRef "filter") (ELam ((PVar "w")) (EApp (EApp (EVar "isVar") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EVar "w") "awUpper"))))) (EApp (EDictApp "flatMap") (ELam ((PVar "w")) (EBinOp "++" (EApp (EMethodRef "toList") (EFieldAccess (EVar "w") "awReadFrom")) (EListLit (EFieldAccess (EVar "w") "awLower"))))))) (DoExpr (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "authvarId") (EVar "cell"))) (ELit LUnit)) (EVar "seen"))) (EBinOp "++" (EVar "below") (EVar "rest"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))) (clause ((PVar "seen") (PCons (PCon "AJoin" (PVar "ms")) (PVar "rest"))) (EApp (EApp (EVar "go") (EVar "seen")) (EBinOp "++" (EVar "ms") (EVar "rest")))) (clause ((PVar "seen") (PCons (PAs "p" (POr (PCon "AConst" PWild) (PCon "AProduct" PWild))) (PVar "rest"))) (EIf (EApp (EVar "isForeign") (EVar "p")) (EApp (EVar "Some") (EVar "p")) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")))))) (EIf (EApp (EVar "authIsTop") (EVar "solved")) (EApp (EApp (EVar "go") (EVar "M.empty")) (EListLit (EVar "lower"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "withoutRootRows" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))) (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))))))))
(DFunDef false "withoutRootRows" ((PVar "solver") (PVar "scope") (PVar "frozen") (PVar "relations")) (EMatch (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value") (arm (PCons PWild (PCons PWild PWild)) () (EVar "relations")) (arm PWild () (EBlock (DoLet false false (PVar "isRoot") (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EApp (EVar "outerLeaf") (EVar "scope")) (EVar "cell")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "frozen")))))) (DoLet false true (PVar "owedToRoot") (ELam ((PVar "rel")) (EBinOp "&&" (EApp (EVar "summaryFreeRelation") (EVar "rel")) (EApp (EApp (EVar "anyList") (EVar "isRoot")) (EBinOp "++" (EApp (EVar "snd") (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrLower"))) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrUpper")))))))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filter") (EVar "owedToRoot")) (EVar "relations")) (arm (PList) () (EVar "relations")) (arm (PVar "owed") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "solver") "essRootRows")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "rel")) (EBinOp "::" (EVar "rel") (EVar "acc")))) (EFieldAccess (EFieldAccess (EVar "solver") "essRootRows") "value")) (EVar "owed")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "solver") "essRootChoices")) (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "acc") (PVar "id") (PVar "cell")) (EIf (EApp (EVar "isRoot") (EVar "cell")) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (EVar "cell")) (EVar "acc")) (EVar "acc")))) (EFieldAccess (EFieldAccess (EVar "solver") "essRootChoices") "value")) (EFieldAccess (EFieldAccess (EVar "scope") "essExistentials") "value")))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "rel")) (EApp (EVar "not") (EApp (EVar "owedToRoot") (EVar "rel"))))) (EVar "relations")))))))))))
(DTypeSig true "relatedAuths" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Authvar")))))))
(DFunDef false "relatedAuths" ((PVar "solver") (PVar "cells") (PVar "owned")) (EBlock (DoLet false false (PVar "joined") (EApp (EApp (EMethodRef "map") (ELam ((PVar "w")) (EApp (EApp (EMethodRef "filter") (EVar "owned")) (EBinOp "++" (EApp (EVar "authVars") (EFieldAccess (EVar "w") "awLower")) (EApp (EVar "authVars") (EFieldAccess (EVar "w") "awUpper")))))) (EFieldAccess (EFieldAccess (EApp (EVar "currentScope") (EVar "solver")) "essAuthorities") "value"))) (DoLet false false (PVar "edges") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "group")) (EApp (EApp (EVar "linkIds") (EApp (EApp (EMethodRef "map") (EVar "authvarId")) (EVar "group"))) (EVar "acc")))) (EVar "M.empty")) (EVar "joined"))) (DoLet false false (PVar "reached") (EApp (EApp (EApp (EVar "componentOf") (EVar "edges")) (EApp (EVar "M.keys") (EVar "cells"))) (EVar "M.empty"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "cell")) (EIf (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "reached")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "cell")) (EVar "acc")) (EVar "acc")))) (EVar "cells")) (EApp (EApp (EDictApp "flatMap") (EVar "identity")) (EVar "joined"))))))
(DTypeSig true "aboveDeclared" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Bool")) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")) (TyTuple (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "aboveDeclared" ((PVar "solver") (PVar "declaredRow") (PVar "declaredAuth")) (EBlock (DoLet false false (PVar "scope") (EApp (EVar "currentScope") (EVar "solver"))) (DoLet false false (PVar "rows") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "rel")) (ETuple (EApp (EVar "snd") (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrLower"))) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrUpper")))))) (EFieldAccess (EFieldAccess (EVar "scope") "essRelations") "value")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "node")) (ETuple (EApp (EApp (EDictApp "flatMap") (EBinOp "<<" (EVar "snd") (EVar "rowFlat"))) (EFieldAccess (EFieldAccess (EVar "node") "esnLowers") "value")) (EListLit (EFieldAccess (EVar "node") "esnCell"))))) (EApp (EVar "M.values") (EFieldAccess (EFieldAccess (EVar "scope") "essNodes") "value"))))) (DoLet false false (PVar "auths") (EApp (EApp (EMethodRef "map") (ELam ((PVar "w")) (ETuple (EApp (EVar "authVars") (EFieldAccess (EVar "w") "awLower")) (EApp (EVar "authVars") (EFieldAccess (EVar "w") "awUpper"))))) (EFieldAccess (EFieldAccess (EVar "scope") "essAuthorities") "value"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "idsAbove") (EVar "effvarId")) (EVar "declaredRow")) (EVar "rows")) (EApp (EApp (EApp (EVar "idsAbove") (EVar "authvarId")) (EVar "declaredAuth")) (EVar "auths"))))))
(DTypeSig false "idsAbove" (TyFun (TyFun (TyVar "v") (TyCon "Int")) (TyFun (TyFun (TyVar "v") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyVar "v")) (TyApp (TyCon "List") (TyVar "v")))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))
(DFunDef false "idsAbove" ((PVar "idOf") (PVar "starts") (PVar "bounds")) (EBlock (DoLet false true (PVar "flows") (ELam ((PTuple (PVar "lower") (PVar "upper"))) (EBlock (DoLet false false (PVar "covered") (EApp (EApp (EMethodRef "map") (EVar "idOf")) (EVar "upper"))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "v")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "idOf") (EVar "v"))))) (EVar "covered"))))) (EVar "lower")))))) (DoLet false true (PVar "above") (ELam ((PVar "acc")) (ELam ((PAs "bound" (PTuple PWild (PVar "upper")))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "v")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "idOf") (EVar "v"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "idOf")) (EVar "upper")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EApp (EVar "idOf") (EVar "v"))) (EVar "m"))))) (EVar "m")))) (EVar "acc")) (EApp (EVar "flows") (EVar "bound")))))) (DoLet false false (PVar "edges") (EApp (EApp (EApp (EMethodRef "fold") (EVar "above")) (EVar "M.empty")) (EVar "bounds"))) (DoLet false false (PVar "first") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "bound")) (EIf (EApp (EApp (EVar "anyList") (EVar "starts")) (EApp (EVar "flows") (EVar "bound"))) (EApp (EApp (EMethodRef "map") (EVar "idOf")) (EApp (EVar "snd") (EVar "bound"))) (EListLit)))) (EVar "bounds"))) (DoExpr (EApp (EApp (EApp (EVar "componentOf") (EVar "edges")) (EVar "first")) (EVar "M.empty")))))
(DData Public "IndexBound" () ((variant "RowBound" (ConPos (TyCon "EffRow"))) (variant "AuthBound" (ConPos (TyCon "Authority")))) ())
(DTypeSig true "indexBounds" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyTuple (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "IndexBound"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "indexBounds" ((PVar "solver")) (EBlock (DoLet false false (PVar "scope") (EApp (EVar "currentScope") (EVar "solver"))) (DoLet false true (PVar "holding") (ELam ((PVar "ids")) (ELam ((PVar "held")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "id")) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (ELit LUnit)) (EVar "acc")))) (EVar "held")) (EVar "ids"))))) (DoLet false true (PVar "bounding") (ELam ((PVar "id")) (ELam ((PVar "bound")) (ELam ((PVar "bounds")) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (EBinOp "::" (EVar "bound") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "id")) (EVar "bounds"))))) (EVar "bounds")))))) (DoLet false true (PVar "rowIds") (ELam ((PVar "row")) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "cells")) (EApp (EVar "rowFlat") (EVar "row"))) (DoExpr (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "effvarId")) (EVar "cells")) (EApp (EApp (EDictApp "flatMap") (EBinOp "<<" (EBinOp "<<" (EApp (EMethodRef "map") (EVar "authvarId")) (EVar "authVars")) (EVar "atomAuth"))) (EVar "atoms"))))))) (DoLet false true (PVar "addRow") (ELam ((PTuple (PVar "bounds") (PVar "held"))) (ELam ((PVar "rel")) (EMatch (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrUpper")) (arm (PTuple (PList) (PList (PVar "cell"))) ((GBool (EApp (EVar "not") (EFieldAccess (EVar "rel") "esrExact")))) (ETuple (EApp (EApp (EApp (EVar "bounding") (EApp (EVar "effvarId") (EVar "cell"))) (EApp (EVar "RowBound") (EFieldAccess (EVar "rel") "esrLower"))) (EVar "bounds")) (EVar "held"))) (arm PWild () (EBlock (DoLet false false (PVar "below") (EIf (EFieldAccess (EVar "rel") "esrExact") (EApp (EVar "rowIds") (EFieldAccess (EVar "rel") "esrLower")) (EListLit))) (DoExpr (ETuple (EVar "bounds") (EApp (EApp (EVar "holding") (EBinOp "++" (EApp (EVar "rowIds") (EFieldAccess (EVar "rel") "esrUpper")) (EVar "below"))) (EVar "held")))))))))) (DoLet false true (PVar "addAuth") (ELam ((PTuple (PVar "bounds") (PVar "held"))) (ELam ((PVar "w")) (EMatch (EApp (EVar "authNorm") (EFieldAccess (EVar "w") "awUpper")) (arm (PCon "AVar" (PVar "cell")) ((GBool (EApp (EVar "not") (EFieldAccess (EVar "w") "awExact")))) (ETuple (EApp (EApp (EApp (EVar "bounding") (EApp (EVar "authvarId") (EVar "cell"))) (EApp (EVar "AuthBound") (EFieldAccess (EVar "w") "awLower"))) (EVar "bounds")) (EVar "held"))) (arm (PVar "upper") () (EBlock (DoLet false false (PVar "below") (EIf (EFieldAccess (EVar "w") "awExact") (EApp (EVar "authVars") (EFieldAccess (EVar "w") "awLower")) (EListLit))) (DoExpr (ETuple (EVar "bounds") (EApp (EApp (EVar "holding") (EApp (EApp (EMethodRef "map") (EVar "authvarId")) (EBinOp "++" (EApp (EVar "authVars") (EVar "upper")) (EVar "below")))) (EVar "held")))))))))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (EVar "addAuth")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "addRow")) (ETuple (EVar "M.empty") (EVar "M.empty"))) (EFieldAccess (EFieldAccess (EVar "scope") "essRelations") "value"))) (EFieldAccess (EFieldAccess (EVar "scope") "essAuthorities") "value")))))
(DTypeSig true "leaveChoices" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyCon "Unit"))))
(DFunDef false "leaveChoices" ((PVar "solver") (PVar "cells")) (EMatch (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value") (arm (PCons PWild (PCons (PVar "parent") PWild)) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "parent") "essExistentials")) (EApp (EApp (EVar "M.union") (EVar "cells")) (EFieldAccess (EFieldAccess (EVar "parent") "essExistentials") "value")))) (arm PWild () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "solver") "essRootChoices")) (EApp (EApp (EVar "M.union") (EVar "cells")) (EFieldAccess (EFieldAccess (EVar "solver") "essRootChoices") "value"))))))
(DTypeSig true "closeRootRows" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (TyFun (TyFun (TyCon "Atom") (TyCon "Atom")) (TyFun (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))) (TyFun (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyCon "List") (TyApp (TyCon "SummaryFailure") (TyVar "c")))))))))
(DFunDef false "closeRootRows" ((PVar "solver") (PVar "owned") (PVar "widen") (PVar "escape") (PVar "makeJoin")) (EBlock (DoLet false false (PVar "choices") (EFieldAccess (EFieldAccess (EVar "solver") "essRootChoices") "value")) (DoExpr (EMatch (EFieldAccess (EFieldAccess (EVar "solver") "essRootRows") "value") (arm (PList) ((GBool (EApp (EVar "M.isEmpty") (EVar "choices")))) (EListLit)) (arm (PVar "recorded") () (EBlock (DoLet false false (PVar "relations") (EApp (EVar "reverseL") (EVar "recorded"))) (DoLet false false (PVar "known") (EApp (EVar "owned") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "solver") "essRootRows")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "solver") "essRootChoices")) (EVar "M.empty"))) (DoLet false false (PVar "chosen") (EApp (EVar "leafSet") (EApp (EVar "snd") (EApp (EApp (EVar "rowFlatMembers") (EListLit)) (EApp (EVar "M.values") (EVar "choices")))))) (DoLet false false (PVar "isRoot") (ELam ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "EUnbound" (PVar "id") (PVar "level")) () (EBinOp "||" (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "known")) (EBinOp "&&" (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "chosen")) (EApp (EVar "not") (EApp (EVar "isClosedLevel") (EVar "level")))))) (arm PWild () (EVar "False"))))) (DoLet false false (PVar "nodes") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "cell")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "effvarId") (EVar "cell"))) (EApp (EVar "newWorkNode") (EVar "cell"))) (EVar "acc")))) (EVar "M.empty")) (EApp (EApp (EMethodRef "filter") (EVar "isRoot")) (EBinOp "++" (EApp (EVar "snd") (EApp (EApp (EVar "rowFlatMembers") (EListLit)) (EApp (EVar "M.values") (EVar "choices")))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "rel")) (EBinOp "++" (EApp (EVar "snd") (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrLower"))) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrUpper")))))) (EVar "relations")))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "solveEquations") (ELit (LInt 0))) (EVar "nodes")) (EListLit)) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "rootBound") (EVar "isRoot")) (EVar "widen")) (EVar "makeJoin"))) (EVar "relations"))) (EVar "M.empty")) (EVar "escape")) (EVar "makeJoin")) (ELam (PWild) (EApp (EVar "panic") (ELit (LString "a module-level row has no borrowed residual"))))) (ELam (PWild (PVar "atom")) (EVar "atom")))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "relationFailure")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "rel")) (EApp (EVar "not") (EApp (EApp (EVar "relationProven") (EVar "escape")) (EVar "rel"))))) (EVar "relations"))))))))))
(DTypeSig false "rootBound" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Bool")) (TyFun (TyFun (TyCon "Atom") (TyCon "Atom")) (TyFun (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyApp (TyCon "RowRelation") (TyVar "c")) (TyApp (TyCon "RowRelation") (TyVar "c")))))))
(DFunDef false "rootBound" ((PVar "isRoot") (PVar "widen") (PVar "makeJoin") (PVar "rel")) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "cells")) (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrLower"))) (DoExpr (ERecordUpdate (EVar "rel") ((fa "esrLower" (EApp (EApp (EApp (EVar "rowOfCells") (EVar "makeJoin")) (EApp (EApp (EMethodRef "map") (EVar "widen")) (EVar "atoms"))) (EApp (EApp (EMethodRef "filter") (EVar "isRoot")) (EVar "cells")))))))))
(DTypeSig false "relationFailure" (TyFun (TyApp (TyCon "RowRelation") (TyVar "c")) (TyApp (TyCon "SummaryFailure") (TyVar "c"))))
(DFunDef false "relationFailure" ((PVar "rel")) (ERecordCreate "SummaryFailure" ((fa "esfLower" (EFieldAccess (EVar "rel") "esrLower")) (fa "esfUpper" (EFieldAccess (EVar "rel") "esrUpper")) (fa "esfExact" (EFieldAccess (EVar "rel") "esrExact")) (fa "esfContext" (EFieldAccess (EVar "rel") "esrContext")) (fa "esfAuthority" (EVar "None")) (fa "esfWrittenUpper" (EVar "None")) (fa "esfLabel" (EVar "None")) (fa "esfResidualOf" (EVar "None")) (fa "esfForeign" (EVar "None")))))
(DTypeSig false "authorityFailure" (TyFun (TyApp (TyCon "AuthWanted") (TyVar "c")) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "SummaryFailure") (TyVar "c"))))))
(DFunDef false "authorityFailure" ((PVar "w") (PVar "lo") (PVar "hi")) (ERecordCreate "SummaryFailure" ((fa "esfLower" (EApp (EApp (EVar "EffRow") (EListLit)) (EVar "None"))) (fa "esfUpper" (EApp (EApp (EVar "EffRow") (EListLit)) (EVar "None"))) (fa "esfExact" (EFieldAccess (EVar "w") "awExact")) (fa "esfContext" (EFieldAccess (EVar "w") "awContext")) (fa "esfAuthority" (EApp (EVar "Some") (ETuple (EVar "lo") (EVar "hi")))) (fa "esfWrittenUpper" (EApp (EVar "Some") (EFieldAccess (EVar "w") "awUpper"))) (fa "esfLabel" (EFieldAccess (EVar "w") "awLabel")) (fa "esfResidualOf" (EFieldAccess (EVar "w") "awResidualOf")) (fa "esfForeign" (EVar "None")))))
(DTypeSig false "outerLeaf" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Bool"))))
(DFunDef false "outerLeaf" ((PVar "scope") (PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "EUnbound" (PVar "id") (PVar "level")) () (EBinOp "||" (EBinOp "<" (EVar "level") (EFieldAccess (EVar "scope") "essLevel")) (EBinOp "<=" (EVar "id") (EFieldAccess (EVar "scope") "essEffvarFloor")))) (arm PWild () (EVar "False"))))
(DTypeSig false "outerRelationLeaves" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "outerRelationLeaves" ((PVar "scope") (PVar "relations")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "rel")) (EApp (EApp (EApp (EVar "outerLeavesInto") (EVar "scope")) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrUpper")))) (EApp (EApp (EApp (EVar "outerLeavesInto") (EVar "scope")) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrLower")))) (EVar "acc"))))) (EVar "M.empty")) (EVar "relations")))
(DTypeSig false "outerLeavesInto" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))
(DFunDef false "outerLeavesInto" ((PVar "scope") (PVar "cells") (PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "ids") (PVar "cell")) (EIf (EApp (EApp (EVar "outerLeaf") (EVar "scope")) (EVar "cell")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "effvarId") (EVar "cell"))) (ELit LUnit)) (EVar "ids")) (EVar "ids")))) (EVar "acc")) (EVar "cells")))
(DData Private "TransferWork" () ((variant "TransferWork" (ConNamed (field "etwRows" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "etwUsers" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))) (field "etwSelected" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "etwSeen" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))) ())
(DTypeSig false "relationRoots" (TyFun (TyApp (TyCon "RowRelation") (TyVar "c")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "relationRoots" ((PVar "rel")) (EApp (EApp (EVar "leafSetGo") (EApp (EVar "snd") (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrUpper")))) (EApp (EVar "leafSet") (EApp (EVar "snd") (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrLower"))))))
(DTypeSig false "indexTransferRelations" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "TransferWork"))))))
(DFunDef false "indexTransferRelations" ((PList) PWild (PVar "rows") (PVar "users")) (ERecordCreate "TransferWork" ((fa "etwRows" (EVar "rows")) (fa "etwUsers" (EVar "users")) (fa "etwSelected" (EApp (EVar "Ref") (EVar "M.empty"))) (fa "etwSeen" (EApp (EVar "Ref") (EVar "M.empty"))))))
(DFunDef false "indexTransferRelations" ((PCons (PVar "rel") (PVar "rest")) (PVar "id") (PVar "rows") (PVar "users")) (EBlock (DoLet false false (PVar "roots") (EApp (EVar "relationRoots") (EVar "rel"))) (DoLet false false (PVar "users2") (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "acc") (PVar "root") PWild) (EApp (EApp (EApp (EVar "M.insert") (EVar "root")) (EBinOp "::" (EVar "id") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "root")) (EVar "acc"))))) (EVar "acc")))) (EVar "users")) (EVar "roots"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "indexTransferRelations") (EVar "rest")) (EBinOp "+" (EVar "id") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (EVar "roots")) (EVar "rows"))) (EVar "users2")))))
(DTypeSig false "selectTransferRows" (TyFun (TyCon "TransferWork") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "selectTransferRows" (PWild (PList)) (ELit LUnit))
(DFunDef false "selectTransferRows" ((PVar "work") (PCons (PVar "root") (PVar "rest"))) (EIf (EApp (EApp (EVar "M.has") (EVar "root")) (EFieldAccess (EFieldAccess (EVar "work") "etwSeen") "value")) (EApp (EApp (EVar "selectTransferRows") (EVar "work")) (EVar "rest")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "work") "etwSeen")) (EApp (EApp (EApp (EVar "M.insert") (EVar "root")) (ELit LUnit)) (EFieldAccess (EFieldAccess (EVar "work") "etwSeen") "value")))) (DoLet false false (PVar "next") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "pending") (PVar "id")) (EIf (EApp (EApp (EVar "M.has") (EVar "id")) (EFieldAccess (EFieldAccess (EVar "work") "etwSelected") "value")) (EVar "pending") (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "work") "etwSelected")) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (ELit LUnit)) (EFieldAccess (EFieldAccess (EVar "work") "etwSelected") "value")))) (DoExpr (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "acc") (PVar "key") PWild) (EBinOp "::" (EVar "key") (EVar "acc")))) (EVar "pending")) (EApp (EApp (EVar "optionOr") (EVar "M.empty")) (EApp (EApp (EVar "M.get") (EVar "id")) (EFieldAccess (EVar "work") "etwRows"))))))))) (EVar "rest")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "root")) (EFieldAccess (EVar "work") "etwUsers"))))) (DoExpr (EApp (EApp (EVar "selectTransferRows") (EVar "work")) (EVar "next"))))))
(DTypeSig false "transferAllowanceRelations" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "RowRelation") (TyVar "c")) (TyApp (TyCon "RowRelation") (TyVar "c")))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))) (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))))))))
(DFunDef false "transferAllowanceRelations" ((PVar "solver") (PVar "publish") (PVar "outward") (PVar "relations")) (EMatch (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value") (arm (PCons (PVar "scope") (PCons (PVar "parent") PWild)) () (EIf (EApp (EVar "M.isEmpty") (EVar "outward")) (EVar "relations") (EBlock (DoLet false false (PVar "work") (EApp (EApp (EApp (EApp (EVar "indexTransferRelations") (EVar "relations")) (ELit (LInt 0))) (EVar "M.empty")) (EVar "M.empty"))) (DoExpr (EApp (EApp (EVar "selectTransferRows") (EVar "work")) (EApp (EVar "M.keys") (EVar "outward")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "partitionTransferred") (EVar "scope")) (EVar "parent")) (EVar "publish")) (EFieldAccess (EFieldAccess (EVar "work") "etwSelected") "value")) (ELit (LInt 0))) (EVar "relations")))))) (arm PWild () (EVar "relations"))))
(DTypeSig false "partitionTransferred" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "RowRelation") (TyVar "c")) (TyApp (TyCon "RowRelation") (TyVar "c")))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))) (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))))))))))
(DFunDef false "partitionTransferred" ((PVar "scope") (PVar "parent") (PVar "publish") (PVar "selected") (PVar "id0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "id") (PCons (PVar "rel") (PVar "rest"))) (EIf (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "selected")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "handOutward") (EVar "scope")) (EVar "parent")) (EVar "publish")) (EVar "rel"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "id") (ELit (LInt 1)))) (EVar "rest")))) (EBinOp "::" (EVar "rel") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "id") (ELit (LInt 1)))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EVar "id0")) (EVar "xs0"))))
(DTypeSig false "handOutward" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "RowRelation") (TyVar "c")) (TyApp (TyCon "RowRelation") (TyVar "c")))) (TyFun (TyApp (TyCon "RowRelation") (TyVar "c")) (TyCon "Unit"))))))
(DFunDef false "handOutward" ((PVar "scope") (PVar "parent") (PVar "publish") (PVar "rel")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam (PWild (PVar "id") PWild) (EMatch (EApp (EApp (EVar "M.get") (EVar "id")) (EFieldAccess (EFieldAccess (EVar "scope") "essExistentials") "value")) (arm (PCon "Some" (PVar "cell")) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "parent") "essExistentials")) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (EVar "cell")) (EFieldAccess (EFieldAccess (EVar "parent") "essExistentials") "value")))) (arm (PCon "None") () (ELit LUnit))))) (ELit LUnit)) (EApp (EVar "relationRoots") (EVar "rel")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "parent") "essRelations")) (EBinOp "::" (EApp (EApp (EVar "publish") (EFieldAccess (EVar "parent") "essLevel")) (EVar "rel")) (EFieldAccess (EFieldAccess (EVar "parent") "essRelations") "value"))))))
(DTypeSig false "publishedRelation" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))) (TyFun (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "RowRelation") (TyVar "c")) (TyApp (TyCon "RowRelation") (TyVar "c"))))))))))
(DFunDef false "publishedRelation" ((PVar "scope") (PVar "protected") (PVar "rigidAuths") (PVar "escape") (PVar "makeJoin") (PVar "level") (PVar "rel")) (EBlock (DoLet false false (PTuple (PVar "lowerAtoms") (PVar "lowerCells")) (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrLower"))) (DoLet false false (PTuple (PVar "upperAtoms") (PVar "upperCells")) (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrUpper"))) (DoLet false false (PVar "hasOwnTail") (EApp (EApp (EVar "anyList") (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EApp (EVar "M.has") (EApp (EVar "effvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EVar "scope") "essExistentials") "value")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "protected")))))) (EVar "upperCells"))) (DoLet false false (PVar "dropped") (ELam ((PVar "atom")) (EApp (EApp (EVar "anyList") (ELam ((PVar "cell")) (EBinOp "&&" (EBinOp ">" (EApp (EVar "authvarId") (EVar "cell")) (EFieldAccess (EVar "scope") "essEffvarFloor")) (EBinOp "||" (EVar "hasOwnTail") (EApp (EApp (EVar "M.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "rigidAuths")))))) (EApp (EVar "authVars") (EApp (EVar "atomAuth") (EVar "atom")))))) (DoLet false false (PTuple (PVar "lower") (PVar "upper")) (EIf (EApp (EApp (EVar "anyList") (EVar "dropped")) (EVar "upperAtoms")) (ETuple (EApp (EApp (EApp (EVar "rowOfCells") (EVar "makeJoin")) (EApp (EApp (EApp (EVar "escape") (EFieldAccess (EVar "rel") "esrExact")) (EVar "lowerAtoms")) (EVar "upperAtoms"))) (EVar "lowerCells")) (EApp (EApp (EApp (EVar "rowOfCells") (EVar "makeJoin")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "atom")) (EApp (EVar "not") (EApp (EVar "dropped") (EVar "atom"))))) (EVar "upperAtoms"))) (EVar "upperCells"))) (ETuple (EFieldAccess (EVar "rel") "esrLower") (EFieldAccess (EVar "rel") "esrUpper")))) (DoExpr (EApp (EApp (EApp (EVar "retainRowAt") (EVar "rigidAuths")) (EVar "level")) (EVar "lower"))) (DoExpr (EApp (EApp (EApp (EVar "retainRowAt") (EVar "rigidAuths")) (EVar "level")) (EVar "upper"))) (DoExpr (ERecordCreate "RowRelation" ((fa "esrLower" (EVar "lower")) (fa "esrUpper" (EVar "upper")) (fa "esrExact" (EFieldAccess (EVar "rel") "esrExact")) (fa "esrContext" (EFieldAccess (EVar "rel") "esrContext")) (fa "esrProtected" (EVar "protected")))))))
(DTypeSig false "transferAllowances" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyCon "Unit"))))
(DFunDef false "transferAllowances" ((PVar "solver") (PVar "cells")) (EMatch (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value") (arm (PCons PWild (PCons (PVar "parent") PWild)) () (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "EUnbound" (PVar "id") (PVar "level")) () (EIf (EBinOp "<=" (EVar "level") (EFieldAccess (EVar "parent") "essLevel")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "parent") "essExistentials")) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (EVar "cell")) (EFieldAccess (EFieldAccess (EVar "parent") "essExistentials") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "parent") "essAllowances")) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (EVar "cell")) (EFieldAccess (EFieldAccess (EVar "parent") "essAllowances") "value"))))) (ELit LUnit))) (arm PWild () (ELit LUnit))))) (ELit LUnit)) (EVar "cells"))) (arm PWild () (ELit LUnit))))
(DTypeSig false "transferOutwardChoices" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyCon "Unit"))))
(DFunDef false "transferOutwardChoices" ((PVar "solver") (PVar "outward")) (EMatch (EFieldAccess (EFieldAccess (EVar "solver") "essStack") "value") (arm (PCons (PVar "scope") (PCons (PVar "parent") PWild)) () (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam (PWild (PVar "id") (PVar "cell")) (EIf (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "outward")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "parent") "essExistentials")) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (EVar "cell")) (EFieldAccess (EFieldAccess (EVar "parent") "essExistentials") "value"))) (ELit LUnit)))) (ELit LUnit)) (EFieldAccess (EFieldAccess (EVar "scope") "essExistentials") "value"))) (arm PWild () (ELit LUnit))))
(DTypeSig false "summaryFreeRelation" (TyFun (TyApp (TyCon "RowRelation") (TyVar "c")) (TyCon "Bool")))
(DFunDef false "summaryFreeRelation" ((PVar "rel")) (EApp (EVar "not") (EBinOp "||" (EApp (EVar "rowHasSummary") (EFieldAccess (EVar "rel") "esrLower")) (EApp (EVar "rowHasSummary") (EFieldAccess (EVar "rel") "esrUpper")))))
(DTypeSig false "solveEquations" (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "WorkNode")) (TyFun (TyApp (TyCon "List") (TyCon "SummaryNode")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))) (TyFun (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyFun (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Atom") (TyCon "Atom"))) (TyCon "Unit")))))))))))
(DFunDef false "solveEquations" ((PVar "owner") (PVar "nodes") (PVar "summaries") (PVar "relations") (PVar "borrowed") (PVar "escape") (PVar "makeJoin") (PVar "makeResidual") (PVar "held")) (EBlock (DoLet false false (PVar "work") (ERecordCreate "SolveWork" ((fa "eswNodes" (EVar "nodes")) (fa "eswQueue" (EApp (EVar "Ref") (EListLit))) (fa "eswQueued" (EApp (EVar "Ref") (EVar "M.empty"))) (fa "eswOrdinaryTargets" (EApp (EVar "Ref") (EVar "M.empty"))) (fa "eswExactTargets" (EApp (EVar "Ref") (EVar "M.empty"))) (fa "eswEscape" (EVar "escape")) (fa "eswHeld" (EVar "held"))))) (DoExpr (EApp (EApp (EVar "addBodyEquations") (EVar "work")) (EVar "summaries"))) (DoExpr (EApp (EApp (EVar "addRelationEquations") (EVar "work")) (EVar "relations"))) (DoExpr (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam (PWild (PVar "id") (PVar "node")) (EApp (EApp (EApp (EApp (EApp (EVar "seedBorrowedResidual") (EVar "work")) (EVar "borrowed")) (EVar "makeResidual")) (EVar "id")) (EVar "node")))) (ELit LUnit)) (EVar "nodes"))) (DoExpr (EApp (EVar "drainWork") (EVar "work"))) (DoExpr (EApp (EApp (EApp (EVar "linkSolutions") (EVar "owner")) (EVar "makeJoin")) (EApp (EVar "M.values") (EVar "nodes"))))))
(DTypeSig false "seedBorrowedResidual" (TyFun (TyCon "SolveWork") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyFun (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyCon "Int") (TyFun (TyCon "WorkNode") (TyCon "Unit")))))))
(DFunDef false "seedBorrowedResidual" ((PVar "work") (PVar "borrowed") (PVar "makeResidual") (PVar "id") (PVar "node")) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "M.has") (EVar "id")) (EVar "borrowed")) (EApp (EApp (EVar "M.has") (EVar "id")) (EFieldAccess (EFieldAccess (EVar "work") "eswOrdinaryTargets") "value"))) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "id")) (EFieldAccess (EFieldAccess (EVar "work") "eswExactTargets") "value")))) (EBlock (DoLet false false (PVar "residual") (EApp (EVar "makeResidual") (EApp (EVar "inclusionLevel") (EFieldAccess (EVar "node") "ewnCell")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "grow") (EVar "work")) (EVar "id")) (EListLit)) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "effvarId") (EVar "residual"))) (EVar "residual")) (EVar "M.empty"))))) (ELit LUnit)))
(DTypeSig false "protectedBy" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "protectedBy" ((PVar "protected") (PVar "relations")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "rel")) (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "roots") (PVar "id") PWild) (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (ELit LUnit)) (EVar "roots")))) (EVar "acc")) (EFieldAccess (EVar "rel") "esrProtected")))) (EVar "protected")) (EVar "relations")))
(DTypeSig true "joinInclusionCycles" (TyFun (TyApp (TyCon "SummarySolver") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyCon "Unit"))))
(DFunDef false "joinInclusionCycles" ((PVar "solver") (PVar "protected")) (EBlock (DoLet false false (PVar "scope") (EApp (EVar "currentScope") (EVar "solver"))) (DoLet false false (PVar "relations") (EFieldAccess (EFieldAccess (EVar "scope") "essRelations") "value")) (DoLet false false PWild (EApp (EApp (EApp (EApp (EVar "collapseInclusionCycles") (EVar "scope")) (EApp (EApp (EVar "protectedBy") (EVar "protected")) (EVar "relations"))) (EVar "M.empty")) (EVar "relations"))) (DoExpr (ELit LUnit))))
(DTypeSig false "collapseInclusionCycles" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "RowRelation") (TyVar "c"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "collapseInclusionCycles" ((PVar "scope") (PVar "rigid") (PVar "retained") (PVar "relations")) (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "singletonInclusion") (EVar "scope")) (EVar "rigid"))) (EVar "relations"))) (DoExpr (EMatch (EVar "pairs") (arm (PList) () (EVar "retained")) (arm PWild () (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "a") (PVar "b"))) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "effvarId") (EVar "a"))) (EVar "a")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "effvarId") (EVar "b"))) (EVar "b")) (EVar "acc"))))) (EVar "M.empty")) (EVar "pairs"))) (DoLet false false (PVar "names") (EApp (EApp (EVar "M.mapWithKey") (ELam ((PVar "id") PWild) (EApp (EVar "intToString") (EVar "id")))) (EVar "cells"))) (DoLet false false (PVar "byName") (EApp (EApp (EApp (EVar "M.foldWithKey") (ELam ((PVar "acc") (PVar "id") (PVar "cell")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EApp (EVar "inclusionName") (EVar "names")) (EVar "id"))) (EVar "cell")) (EVar "acc")))) (EVar "M.empty")) (EVar "cells"))) (DoLet false false (PVar "edges") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "from") (EApp (EApp (EVar "inclusionName") (EVar "names")) (EApp (EVar "effvarId") (EVar "a")))) (DoLet false false (PVar "to") (EApp (EApp (EVar "inclusionName") (EVar "names")) (EApp (EVar "effvarId") (EVar "b")))) (DoExpr (EApp (EApp (EApp (EVar "M.insert") (EVar "from")) (EBinOp "::" (EVar "to") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "from")) (EVar "acc"))))) (EVar "acc")))))) (EVar "M.empty")) (EVar "pairs"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "collapseInclusionClass") (EVar "byName"))) (EVar "retained")) (EApp (EApp (EVar "tarjanSCCs") (EApp (EVar "M.values") (EVar "names"))) (EVar "edges"))))))))))
(DTypeSig false "singletonInclusion" (TyFun (TyApp (TyCon "SummaryScope") (TyVar "c")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "RowRelation") (TyVar "c")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyApp (TyCon "Ref") (TyCon "Effvar"))))))))
(DFunDef false "singletonInclusion" ((PVar "scope") (PVar "rigid") (PVar "rel")) (EMatch (ETuple (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrLower")) (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrUpper"))) (arm (PTuple (PTuple (PList) (PList (PVar "a"))) (PTuple (PList) (PList (PVar "b")))) () (EIf (EBinOp "&&" (EApp (EApp (EApp (EVar "eligibleUpper") (EVar "scope")) (EVar "rigid")) (EVar "a")) (EApp (EApp (EApp (EVar "eligibleUpper") (EVar "scope")) (EVar "rigid")) (EVar "b"))) (EListLit (ETuple (EVar "a") (EVar "b"))) (EListLit))) (arm PWild () (EListLit))))
(DTypeSig false "inclusionName" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "String")) (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "inclusionName" ((PVar "names") (PVar "id")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "missing inclusion graph name"))) (EApp (EApp (EVar "M.get") (EVar "id")) (EVar "names"))))
(DTypeSig false "inclusionCell" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Effvar")))))
(DFunDef false "inclusionCell" ((PVar "cells") (PVar "name")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "missing inclusion graph cell"))) (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "cells"))))
(DTypeSig false "inclusionLevel" (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Int")))
(DFunDef false "inclusionLevel" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "EUnbound" PWild (PVar "level")) () (EVar "level")) (arm PWild () (EApp (EVar "panic") (ELit (LString "non-flexible inclusion graph vertex"))))))
(DTypeSig false "collapseInclusionClass" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))
(DFunDef false "collapseInclusionClass" (PWild (PVar "retained") (PList)) (EVar "retained"))
(DFunDef false "collapseInclusionClass" (PWild (PVar "retained") (PList PWild)) (EVar "retained"))
(DFunDef false "collapseInclusionClass" ((PVar "cells") (PVar "retained") (PCons (PVar "first") (PVar "rest"))) (EBlock (DoLet false false (PVar "members") (EApp (EApp (EMethodRef "map") (EApp (EVar "inclusionCell") (EVar "cells"))) (EBinOp "::" (EVar "first") (EVar "rest")))) (DoLet false false (PVar "initial") (EApp (EApp (EVar "inclusionCell") (EVar "cells")) (EVar "first"))) (DoLet false false (PTuple (PVar "representative") (PVar "level") (PVar "keep")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PTuple (PVar "best") (PVar "level") (PVar "keep")) (PVar "cell")) (EBlock (DoLet false false (PVar "retainedCell") (EApp (EApp (EVar "M.has") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "retained"))) (DoExpr (ETuple (EIf (EBinOp "&&" (EVar "retainedCell") (EApp (EVar "not") (EVar "keep"))) (EVar "cell") (EVar "best")) (EApp (EApp (EMethodRef "min") (EVar "level")) (EApp (EVar "inclusionLevel") (EVar "cell"))) (EBinOp "||" (EVar "keep") (EVar "retainedCell"))))))) (ETuple (EVar "initial") (EApp (EVar "inclusionLevel") (EVar "initial")) (EApp (EApp (EVar "M.has") (EApp (EVar "effvarId") (EVar "initial"))) (EVar "retained")))) (EVar "members"))) (DoLet false false (PVar "id") (EApp (EVar "effvarId") (EVar "representative"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "representative")) (EApp (EApp (EVar "EUnbound") (EVar "id")) (EVar "level")))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "cell")) (EIf (EBinOp "/=" (EApp (EVar "effvarId") (EVar "cell")) (EVar "id")) (EApp (EApp (EVar "linkRow") (EVar "cell")) (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "representative")))) (ELit LUnit)))) (ELit LUnit)) (EVar "members"))) (DoExpr (EIf (EVar "keep") (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (ELit LUnit)) (EVar "retained")) (EVar "retained")))))
(DTypeSig false "relationProven" (TyFun (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))) (TyFun (TyApp (TyCon "RowRelation") (TyVar "c")) (TyCon "Bool"))))
(DFunDef false "relationProven" ((PVar "escape") (PVar "rel")) (EBlock (DoLet false false (PTuple (PVar "lowerAtoms") (PVar "lowerCells")) (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrLower"))) (DoLet false false (PTuple (PVar "upperAtoms") (PVar "upperCells")) (EApp (EVar "rowFlat") (EFieldAccess (EVar "rel") "esrUpper"))) (DoExpr (EBinOp "&&" (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EVar "escape") (EFieldAccess (EVar "rel") "esrExact")) (EVar "lowerAtoms")) (EVar "upperAtoms"))) (EApp (EVar "not") (EApp (EApp (EVar "missingLeaves") (EVar "lowerCells")) (EApp (EVar "leafSet") (EVar "upperCells"))))))))
