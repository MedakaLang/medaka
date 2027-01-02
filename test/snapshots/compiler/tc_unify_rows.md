# META
source_lines=746
stages=DESUGAR,MARK
# SOURCE
-- tc_unify_rows: unification over effect rows: the shared atoms, the tails and the join members
-- of two rows, index rows, the containment of one row in another (`rowInto`), and the leak
-- report of a row that performs more than its bound.
--
-- Spec: EFFECTS section 2.4, section 5, section 6.7, section 6.8.
--
-- Closure rule: this module may not import `tc_unify` or a module above it.

import types.tc_diag_text.{
  closedJoinMismatchMsg, closedRowMismatchMsg, contraRowMsg,
  indexRowMismatchMsg, joinMismatchMsg, paramVarianceMismatchMsg,
  pathRefusalClause, renderFlatRow, rowLeakMsg, sharedLabelClause
}
import types.tc_types.{DynCtx(..), GraphCtx, PinWatch(..), ModuleCtx}
import types.publish.{Behind(..), RowLeak(..)}
import types.tc_diag.{noteTypeErrorDetected, pushTypeError, pushTypeErrorBehind}
import types.tc_recording.{deferEffectRelation, recordAbsorptions}
import types.tc_whole_labels.{wholeLabelCause}
import types.tc_mono.{
  matchEqRow, authCellsIn, effectCells, cellIdSet, effvarLevel, minLevelOf,
  rowOfMembers
}
import types.tc_unify_authority.{
  equateAuthorities, unifyIndexAt, flexibleIndex, substituteIndex,
  flexibleAuthvar, wantIndexHalf
}
import types.tc_vars.{
  isRigidCell, freshEffvarAt, lowerRowLevels, reportClosedVariable
}
import support.diag_codes.{DiagCode(..)}
import types.effect_authority.{
  Authority(..), Authvar(..), isClosedLevel, authJoinAll, authNorm, authSub,
  authvarId, authvarLevel, authVars, linkAuthvar, authElements
}
import types.effect_rows.{
  atomsAsWritten, Atom(..), EffLabel(..), EffRow(..), Effvar(..), atomAuth,
  atomKey, atomsDiff, atomsUnion, effrowNorm, effvarId, findAtom, isJoinCell,
  linkRow, renderAtoms, rowEntries, rowEntriesListed, rowFlat, rowHasSummary
}
import types.repr.{Mono(..), eachIndexPair}
import map.{Map}
import support.util.{
  allList, anyList, filterList, isEmptyL, isNonEmptyL, listLen, minI
}
import types.effect_param_decode.{atomOfLabel}
import types.target_profile.{hostLabels}
import list.{head, partition, somes, zip}
import types.effect_solver as EffectSolver
import map as IdMap

-- escape-direction difference: inferred [a] not permitted by bound [b].
export
atomsEscape : GraphCtx -> List Atom -> List Atom -> List Atom
atomsEscape _ a b = atomsDiff a b

-- Ordinary row equality can solve flexible cells, never declaration universals.
-- Binding-owned summaries instead record both directions for scoped solving.
export
unifyRow : DynCtx -> EffRow -> EffRow -> Unit
unifyRow dyn r1 r2 = unifyRowN dyn (effrowNorm r1) (effrowNorm r2)

-- Joins and universal leaves use the role-aware unifier. Plain flexible rows
-- retain the cheaper single-tail unification path.
unifyRowN : DynCtx -> EffRow -> EffRow -> Unit
unifyRowN dyn r1 r2 =
  if rowHasSummary r1 || rowHasSummary r2 then
    deferEffectRelation dyn.dcModule False r1 r2
    deferEffectRelation dyn.dcModule False r2 r1
  else if rowTailIsJoin r1
    || rowTailIsJoin r2
    || rowHasRigid dyn.dcModule r1
    || rowHasRigid dyn.dcModule r2 then
    unifyJoinRows dyn False r1 r2
  else
    unifyRowPlain dyn r1 r2

-- Equality may solve a flexible variable toward a declared universal, but
-- never the reverse. The join unifier already partitions cells by this role.
rowHasRigid : ModuleCtx -> EffRow -> Bool
rowHasRigid mctx row =
  not (Map.isEmpty mctx.mcCells.rigidEffvarsRef.value)
    && anyList (isRigidCell mctx) (snd (rowFlat row))

rowTailIsJoin : EffRow -> Bool
rowTailIsJoin (EffRow _ (Some c)) = isJoinCell c
rowTailIsJoin (EffRow _ None) = False

-- Unifies rows whose tails are joins.  Each row is taken apart into its atoms and its
-- unbound members.  The members both sides have cancel; what remains is rigid (a method's
-- effect variable in the body being checked, never bound) or flexible.  A join is never
-- decomposed (EFFECTS-SEMANTICS §6): it is solved by binding the flexible members of each
-- side to what the other side has left over, and a rigid member that nothing on the other
-- side can take is a mismatch.
--   * flexible on both sides: every flexible member is bound to a fresh shared tail, joined
--     with the other side's rigid rest;
--   * flexible on one side: its members are bound to the other side's rest.  Where that is
--     closed the open side's atoms must be within it (§5), and in an index be equal;
--   * no flexible member: both rigid rests must be empty and, in an index, the atoms equal.
unifyJoinRows : DynCtx -> Bool -> EffRow -> EffRow -> Unit
unifyJoinRows dyn isIndex r1 r2 =
  let mctx = dyn.dcModule
  let fa = rowFlat r1
  let fb = rowFlat r2
  let a = rowRest mctx fa fb
  let b = rowRest mctx fb fa
  -- A flexible member of both rows can absorb what either has left over too:
  -- `x ⊔ R` against `x` is solved by `x := x' ⊔ R`.
  let idsB = cellIdSet (snd fb)
  let shared =
    filterList
      (c => IdMap.has (effvarId c) idsB && not (isRigidCell mctx c))
      (snd fa)
  let isFixed =
    isEmptyL a.rrFlexible && isEmptyL b.rrFlexible && isEmptyL shared
  -- An index with no flexible member on either side has no room for an
  -- atom the other side lacks, so its shared labels are equal as indices.
  if isIndex && isFixed then unifyIndexAtomAuthorities mctx (fst fa) (fst fb)
  let dA = atomsDiff (fst fa) (fst fb)
  let dB = atomsDiff (fst fb) (fst fa)
  if not (isFixed && fixesHeadRow dyn (dA, a.rrRigid) (dB, b.rrRigid)) then
    let isUnabsorbed rest atoms other =
      isEmptyL other.rrFlexible
        && (isNonEmptyL rest.rrRigid || isNonEmptyL atoms)
    let bindsShared =
      isNonEmptyL shared && (isUnabsorbed a dA b || isUnabsorbed b dB a)
    let tails =
      if bindsShared
        || isNonEmptyL a.rrFlexible && isNonEmptyL b.rrFlexible then
        [
          freshEffvarAt
            mctx.mcGraph
            (minLevelOf (a.rrFlexible ++ b.rrFlexible ++ shared)),
        ]
      else
        []
    if not bindsShared then
      if isNonEmptyL a.rrRigid && isEmptyL b.rrFlexible then
        joinMismatch mctx isIndex fa fb
      if isNonEmptyL b.rrRigid && isEmptyL a.rrFlexible then
        joinMismatch mctx isIndex fa fb
      if isNonEmptyL dA && isEmptyL b.rrFlexible then
        joinSideCheck mctx isIndex dA (fst fa) (fst fb)
      if isNonEmptyL dB && isEmptyL a.rrFlexible then
        joinSideCheck mctx isIndex dB (fst fb) (fst fa)
    let rowOf atoms cells = rowOfMembers mctx.mcGraph atoms (tails ++ cells)
    bindEach mctx a.rrFlexible (rowOf dB b.rrRigid)
    bindEach mctx b.rrFlexible (rowOf dA a.rrRigid)
    if bindsShared then
      bindEach mctx shared (rowOf (atomsUnion dA dB) (a.rrRigid ++ b.rrRigid))
    each (tail => recordAbsorptions mctx (dA ++ dB) tail) tails

-- The members of a row that the other row lacks, by whether unification may bind them.
data RowRest = RowRest {
  rrRigid : List (Ref Effvar),
  rrFlexible : List (Ref Effvar),
}

-- The members of the first row that the second lacks.
rowRest : ModuleCtx ->
  (List Atom, List (Ref Effvar)) ->
  (List Atom, List (Ref Effvar)) ->
  RowRest
rowRest mctx (_, cells) (_, others) =
  let known = cellIdSet others
  let (rigid, flexible) =
    partition
      (isRigidCell mctx)
      (filterList (c => not (IdMap.has (effvarId c) known)) cells)
  RowRest { rrRigid = rigid, rrFlexible = flexible }

-- Gives a row variable of the impl's head the one row the body holds at, as
-- unification gives one of its type variables a type, and answers whether it did.
-- Each side is the atoms and the rigid members the other lacks, where neither has a
-- variable to solve.  The head's variable stands alone on its side, so its row is
-- what is left on the other: atoms, or those and another variable of the head.  The
-- mismatch is an error either way, and `checkImplHeadRigidity` reports this one as
-- the head the body does support.
fixesHeadRow : DynCtx ->
  (List Atom, List (Ref Effvar)) ->
  (List Atom, List (Ref Effvar)) ->
  Bool
fixesHeadRow dyn a b = match dyn.dcPins
  None => False
  Some watch => fixesRowOf dyn watch a b || fixesRowOf dyn watch b a

fixesRowOf : DynCtx ->
  PinWatch ->
  (List Atom, List (Ref Effvar)) ->
  (List Atom, List (Ref Effvar)) ->
  Bool
fixesRowOf dyn watch ([], [cell]) (atoms, rest)
  | listLen rest <= 1
    && all (isSome << headRowName watch) rest = match headRowName watch cell
    None => False
    Some name =>
      noteTypeErrorDetected dyn.dcModule ()
      watch.pwPins := watch.pwPins.value ++ [(name, dyn.dcModule.mcLoc)]
      bindRow dyn.dcModule cell (EffRow atoms (head rest))
      True
fixesRowOf _ _ _ _ = False

-- The name the impl's head gives the row variable at [cell].
headRowName : PinWatch -> Ref Effvar -> Option String
headRowName watch cell =
  let isHere bound = match rowFlat (EffRow [] (Some bound))
    ([], [root]) => effvarId root == effvarId cell
    _ => False
  map fst (find (named => isHere (snd named)) watch.pwRows)

-- Solves a flexible cell.  The solution takes the cell's level, as a type
-- variable's does (`occursAdjust`): a row that reaches an older binding belongs
-- to that binding, so no inner scope quantifies what it holds.
export
bindRow : ModuleCtx -> Ref Effvar -> EffRow -> Unit
bindRow mctx cell row =
  let level = effvarLevel cell
  if isClosedLevel level then reportClosedVariable mctx (effvarId cell) None
  lowerRowLevels mctx level row
  linkRow cell row

bindEach : ModuleCtx -> List (Ref Effvar) -> EffRow -> Unit
bindEach mctx cells row = each (c => bindRow mctx c row) cells

-- the open side's atoms [dOpen] escaping the closed side's bound: the plain
-- OPEN~CLOSED arm's leak check for arrows, coverage for an index.
joinSideCheck : ModuleCtx -> Bool -> List Atom -> List Atom -> List Atom -> Unit
joinSideCheck mctx True dOpen lOpen lClosed =
  indexRowEqCheck mctx (indexAtomsCovered mctx dOpen lClosed) [] lOpen lClosed
joinSideCheck mctx False _ lOpen lClosed =
  effectLeakCheck mctx (atomsEscape mctx.mcGraph lOpen lClosed) lClosed

joinMismatch : ModuleCtx ->
  Bool ->
  (List Atom, List (Ref Effvar)) ->
  (List Atom, List (Ref Effvar)) ->
  Unit
joinMismatch mctx isIndex fa fb =
  let a = renderFlatRow fa
  let b = renderFlatRow fb
  pushTypeError
    mctx
    (if isIndex then TEffectIndexMismatch else TEffectLeak)
    (match (snd fa, snd fb)
      (_, []) => closedJoinMismatchMsg a b
      ([], _) => closedJoinMismatchMsg b a
      _ => joinMismatchMsg a b)

-- Unifies two rows that each have at most one tail.  An open tail can absorb an atom the
-- other row has.  An absorbed atom can no longer be read off either tail, so it is recorded
-- (`recordAbsorptions`) for the checks that run after unification (`launderEscapeFromLog`).
unifyRowPlain : DynCtx -> EffRow -> EffRow -> Unit
unifyRowPlain dyn (EffRow l1 (Some v1)) (EffRow l2 (Some v2))
  -- One tail `r` with two prefixes: each atom one side lacks must be in `r`, so the tail
  -- is extended by them.  Recording an absorption alone would lose the effect where `r` is
  -- the row that forces a recursive binding.  A tail the caller chooses cannot be given
  -- such a lower bound.
  | effvarId v1 == effvarId v2 =
    let missing = atomsUnion (atomsDiff l1 l2) (atomsDiff l2 l1)
    match missing
      [] => ()
      _ =>
        if isRigidCell dyn.dcModule v1 then
          pushTypeError
            dyn.dcModule
            TEffectLaunder
            "a caller-chosen effect row cannot be required to contain <\{renderAtoms missing}>; declare those effects as labels beside the row variable"
        else
          let next = freshEffvarAt dyn.dcModule.mcGraph (effvarLevel v1)
          bindRow dyn.dcModule v1 (EffRow missing (Some next))
          recordAbsorptions dyn.dcModule missing next
  -- Two tails: each takes what the other side has, in one fresh tail.  Nothing is checked
  -- against a bound here, since neither row has committed to one (EFFECTS-SEMANTICS §5).
  | otherwise =
    let v3 =
      freshEffvarAt
        dyn.dcModule.mcGraph
        (minI (effvarLevel v1) (effvarLevel v2))
    let d21 = atomsDiff l2 l1
    let d12 = atomsDiff l1 l2
    -- The fresh tail stands for both, so it is rigid where one of them is.
    if isRigidCell dyn.dcModule v1 || isRigidCell dyn.dcModule v2 then
      dyn.dcModule.mcCells.rigidEffvarsRef :=
        IdMap.insert (effvarId v3) () dyn.dcModule.mcCells.rigidEffvarsRef.value
    bindRow dyn.dcModule v1 (EffRow d21 (Some v3))
    bindRow dyn.dcModule v2 (EffRow d12 (Some v3))
    recordAbsorptions dyn.dcModule (d21 ++ d12) v3
-- An open row against a closed one: what the open side performs must be within the closed
-- side's bound (EFFECTS-SEMANTICS §5).
unifyRowPlain dyn (EffRow l1 (Some v1)) (EffRow l2 None) =
  effectLeakCheck dyn.dcModule (atomsEscape dyn.dcModule.mcGraph l1 l2) l2
  bindRow dyn.dcModule v1 (EffRow (atomsDiff l2 l1) None)
unifyRowPlain dyn (EffRow l1 None) (EffRow l2 (Some v2)) =
  effectLeakCheck dyn.dcModule (atomsEscape dyn.dcModule.mcGraph l2 l1) l1
  bindRow dyn.dcModule v2 (EffRow (atomsDiff l1 l2) None)
-- Two closed rows are equal or mismatch.  Neither side is known to be the expected one, so a
-- difference is never the harmless direction: `coerce : a -> a -> a` applied to callbacks of
-- parameter rows `<IO>` and `<>` would give one closure's type to the other's body.  A flow
-- whose direction is known goes through `unifyInto`, which does allow a purer source.
unifyRowPlain dyn (EffRow l1 None) (EffRow l2 None) = closedRowEqCheck dyn l1 l2

-- ── the INDEX row unifier (#1094) ──────────────────────────────────────────
-- `Mono` carries two different kinds of row and they obey different rules:
--   * `TFun _ EffRow _` — an arrow's LATENT row.  Sub-effecting via row-polymorphic
--     re-open (§5) is load-bearing; `unifyRow` above is written for it.
--   * `TEff EffRow`     — a row in an `Effect`-kinded type-argument (INDEX) slot.
--     EFFECTS-SEMANTICS §9 "Index fidelity": `F φ₁ τ̄` and `F φ₂ τ̄` are interchangeable
--     only when `φ₁ = φ₂`.  No direction of `≤` is licensed here: an index may stand in
--     a contravariant field (`data Sink e = MkSink ((Unit -> <e> Unit) -> Int)`), where
--     widening it launders an effect.
-- The substitution of a `Mono` makes the same distinction: it wraps an arrow's row in a
-- reopened row and passes a `TEff` row through unchanged.
--
-- Invariance is not a test that both sides are closed and equal: solving an index
-- variable against a written row is instantiation, and stays
-- (`test/typecheck_error_fixtures/graded_closed_row_grade_ok.mdk` unifies a fresh open
-- variable against a written `<>`).  `unifyIndexRowPlain` states each case.  One tail with
-- different prefixes (`<Stdout | e>` against `<e>`) is refused there, while `unifyRowN`
-- lets an arrow's row pass: that case is judged at the declaration (`checkArgEffVars`,
-- T-EFFECT-ARG-UNCOVERED), and `launderEscapeFromLog` reads what the arm records.
export
unifyIndexRow : DynCtx -> EffRow -> EffRow -> Unit
unifyIndexRow dyn r1 r2 = unifyIndexRowN dyn (effrowNorm r1) (effrowNorm r2)

-- Two types of one shape made one type in their effect rows and authority indices, each
-- by a variable that inference may still solve: none a declaration quantifies, nor one
-- whose scope has ended.  Two that differ with none are left as they are, for the check of
-- what asked for the equation.
export
equateIndices : DynCtx -> Mono -> Mono -> Unit
equateIndices dyn a b =
  eachIndexPair (equateRows dyn) (equateAuthorities dyn.dcModule) a b

-- The indices of the goal [args] made those of the instance head that answers it, [heads]
-- with every variable of its own fresh.  A row or authority variable that the head writes
-- alone at some place stands for the goal's term there, so the head's other rows and
-- authorities are then in the goal's own terms.  One that the head writes only beside
-- something else (`<Stdout | e>`) is not determined, and the check of the instance holds
-- the goal to it.
export
equateHead : DynCtx -> List Mono -> List Mono -> Unit
equateHead dyn heads args =
  let rows = fold (acc t => effectCells t acc) IdMap.empty heads
  let auths = fold (acc t => authCellsIn t acc) IdMap.empty heads
  let ownsRow c = IdMap.has (effvarId c) rows
  let ownsAuth c = IdMap.has (authvarId c) auths
  let standRow written goal = match rowFlat written
    ([], [cell]) if ownsRow cell => linkRow cell goal
    _ => ()
  let standAuth written goal = match authNorm written
    AVar cell if ownsAuth cell => linkAuthvar cell goal
    _ => ()
  let determined authority = not (anyList ownsAuth (authVars authority))
  let giveRow written goal =
    let (atoms, tails) = rowFlat written
    if not (anyList ownsRow tails)
      && allList (a => determined (atomAuth a)) atoms
      && (isNonEmptyL tails
        || isEmptyL (atomsDiff (fst (rowFlat goal)) atoms)) then
      equateRows dyn goal written
  let giveAuth written goal =
    if determined written then equateAuthorities dyn.dcModule goal written
  let pairs = zip heads args
  each ((written, goal) => eachIndexPair standRow standAuth written goal) pairs
  each ((written, goal) => eachIndexPair giveRow giveAuth written goal) pairs

equateRows : DynCtx -> EffRow -> EffRow -> Unit
equateRows dyn r s =
  let solvable row =
    anyList
      (cell =>
        not (isRigidCell dyn.dcModule cell || isClosedLevel (effvarLevel cell)))
      (snd (rowFlat row))
  if not (matchEqRow r s) && (solvable r || solvable s) then
    unifyIndexRow dyn r s

-- An index row is a set of atoms, and two index rows are equal when each
-- covers the other (EFFECTS-SEMANTICS §6.4, §2.2).  Two atoms of one label at
-- different authorities are two members of that set, not one authority to be
-- equated: `<Net h | e1>` and `<Net "127.0.0.1" | e2>` are made equal by
-- giving each open tail the other side's atom, and `<Net h | e1>` equals
-- `<Net | e>` because the bare label covers `Net h`.  So an atom one side
-- does not cover flows into the other side's flexible tail when there is one;
-- only a side with no room must cover it, as an index obligation
-- (`indexAtomsCovered`).  Where NEITHER side has a flexible tail, a shared
-- label's two authorities are equal as indices (`unifyIndex`): a flexible
-- one is substituted, two fixed ones are compared for equality, and what is
-- left for the row comparison is which labels each side carries.
unifyIndexAtomAuthorities : ModuleCtx -> List Atom -> List Atom -> Unit
unifyIndexAtomAuthorities mctx a1 a2 =
  fold
    (_ x => match findAtom (atomKey x) a2
      Some y => unifyIndexAt mctx (Some (atomKey x)) (atomAuth x) (atomAuth y)
      None => ())
    ()
    a1

-- An index row whose tail is a join is solved by the join unifier in
-- index mode (equality, never subsumption).  A row with a summary cell goes
-- to the scoped solver as two exact relations, whose coverage is already
-- atom by atom.
unifyIndexRowN : DynCtx -> EffRow -> EffRow -> Unit
unifyIndexRowN dyn r1 r2
  | rowHasSummary r1 || rowHasSummary r2 =
    deferEffectRelation dyn.dcModule True r1 r2
    deferEffectRelation dyn.dcModule True r2 r1
  | otherwise =
    let (left, right) = leaveSharedAtomsOpen dyn.dcModule r1 r2
    unifyIndexRowSolved dyn left right

-- The two rows to equate.  Where only one can take an atom in its tail and the rows
-- share one, the equation does not decide that tail: `<FileRead p | ρ>` equals
-- `<FileRead p | e>` for `ρ = e` and for `ρ = <FileRead p | e>` (EFFECTS-SEMANTICS
-- §6.4).  A tail that must also cover another row, as a callback's parameter must cover
-- the callback, may need the larger one, so `ρ` becomes `<ρ₁ | σ>`.  The equation gives
-- `ρ₁` what the first row lacks, and `σ` may still take what the second row holds: its
-- scope solves it as the least row.
--
-- The atoms are compared element by element (§2.2), so `<FileRead q | ρ>` against
-- `<FileRead ("a" | q)>` shares `q` and lacks only `"a"`.
leaveSharedAtomsOpen : ModuleCtx -> EffRow -> EffRow -> (EffRow, EffRow)
leaveSharedAtomsOpen mctx r1 r2 =
  let (atoms1, cells1) = rowFlat r1
  let (atoms2, cells2) = rowFlat r2
  let takesAtoms = filterList (c => not (isRigidCell mctx c))
  match (takesAtoms cells1, takesAtoms cells2)
    (tails@(_ :: _), []) => match sharedAtomRests mctx atoms1 atoms2
      [] => (r1, r2)
      rests => (splitTails mctx tails (somes rests) r1 r2, r2)
    ([], tails@(_ :: _)) => match sharedAtomRests mctx atoms2 atoms1
      [] => (r1, r2)
      rests => (r1, splitTails mctx tails (somes rests) r2 r1)
    _ => (r1, r2)

-- [open] with `ρ₁` in place of each member of [tails] that must cover another row: a
-- join of two indices has a tail for each, and the callback may be under either.
splitTails : ModuleCtx ->
  List (Ref Effvar) ->
  List Atom ->
  EffRow ->
  EffRow ->
  EffRow
splitTails mctx tails lacking open bound =
  fold
    (row tail => splitTail mctx tail lacking row bound)
    open
    (filterList
      (EffectSolver.coversAnotherRow mctx.mcCells.effectSummaries)
      tails)

-- [open] with `<lacking | ρ₁>` in place of its member [tail], where [lacking] is what
-- [bound] holds of a shared atom beyond the elements shared.
splitTail : ModuleCtx -> Ref Effvar -> List Atom -> EffRow -> EffRow -> EffRow
splitTail mctx tail lacking open bound =
  let level = effvarLevel tail
  let rest = freshEffvarAt mctx.mcGraph level
  let slack = freshEffvarAt mctx.mcGraph level
  EffectSolver.registerExistential mctx.mcCells.effectSummaries rest
  EffectSolver.registerExistential mctx.mcCells.effectSummaries slack
  deferEffectRelation mctx False (EffRow [] (Some slack)) bound
  let (atoms, cells) = rowFlat open
  let others = filterList (c => effvarId c /= effvarId tail) cells
  bindRow mctx tail (rowOfMembers mctx.mcGraph lacking [rest, slack])
  rowOfMembers mctx.mcGraph (atomsUnion atoms lacking) (rest :: others)

-- For each atom of [open], a row with an open tail, that shares an element with an atom
-- of [bound], a row with none: what the [bound] atom holds beyond the shared elements.
sharedAtomRests : ModuleCtx -> List Atom -> List Atom -> List (Option Atom)
sharedAtomRests mctx open bound =
  if EffectSolver.hasSummaryScope mctx.mcCells.effectSummaries then
    filterMap (sharedAtomRest mctx bound) open
  else
    []

-- `None` where the two share nothing.  An open authority κ is solved by the elements
-- its recorded lower bounds share with [bound]'s atom, where those cover the bounds.
sharedAtomRest : ModuleCtx -> List Atom -> Atom -> Option (Option Atom)
sharedAtomRest mctx bound x = do
  (Atom label authority) <- findAtom (atomKey x) bound
  let limit = authNorm authority
  let open = match authNorm (atomAuth x)
    AVar cell if flexibleIndex mctx cell limit => Some cell
    _ => None
  let held = match open
    Some cell => reachedAuthority mctx cell
    None => atomAuth x
  let (shared, lacking) =
    partition (element => authSub element held) (authElements limit)
  let solution = authJoinAll shared
  let solved = match open
    Some _ => authSub held solution
    None => True
  if isEmptyL shared || not solved then
    None
  else
    match open
      Some cell => substituteIndex mctx cell solution
      None => ()
    Some (atomHolding label lacking)

-- What the lower bounds recorded of [cell] come to: the bounds of a flexible variable
-- among them stand for it, since two uses of one index bound each other
-- (`Step e -> Step e -> Step e`).
reachedAuthority : ModuleCtx -> Ref Authvar -> Authority
reachedAuthority mctx start = authJoinAll (go IdMap.empty [AVar start])
  where
    go _ [] = []
    go seen (bound :: rest) = match bound
      AVar cell if flexibleAuthvar mctx cell =>
        if IdMap.has (authvarId cell) seen then
          go seen rest
        else
          let lowers =
            EffectSolver.authorityLowers mctx.mcCells.effectSummaries cell
          go
            (IdMap.insert (authvarId cell) () seen)
            (flatMap authElements lowers ++ rest)
      _ => bound :: go seen rest

atomHolding : EffLabel -> List Authority -> Option Atom
atomHolding _ [] = None
atomHolding label elements = Some (Atom label (authJoinAll elements))

unifyIndexRowSolved : DynCtx -> EffRow -> EffRow -> Unit
unifyIndexRowSolved dyn r1 r2 =
  if rowTailIsJoin r1
    || rowTailIsJoin r2
    || rowHasRigid dyn.dcModule r1
    || rowHasRigid dyn.dcModule r2 then
    unifyJoinRows dyn True r1 r2
  else
    unifyIndexRowPlain dyn r1 r2

-- Both closed, or the same tail: nothing can absorb an atom, so the rows are
-- equal label by label.  Open against closed: the closed side's extra atoms
-- are the open tail's solution, and the open side's atoms must be covered by
-- the closed side (the §5 leak check, with a shared label's authority an
-- index obligation).  Two distinct open tails: each takes what the other
-- side has that it does not cover, into one fresh shared tail.
unifyIndexRowPlain : DynCtx -> EffRow -> EffRow -> Unit
unifyIndexRowPlain dyn (EffRow l1 None) (EffRow l2 None) =
  indexRowEquate dyn.dcModule l1 l2
unifyIndexRowPlain dyn (EffRow l1 (Some v1)) (EffRow l2 (Some v2))
  | effvarId v1 == effvarId v2 = indexRowEquate dyn.dcModule l1 l2
unifyIndexRowPlain dyn (EffRow l1 (Some v1)) (EffRow l2 None) =
  indexOpenClosed dyn.dcModule l1 v1 l2
unifyIndexRowPlain dyn (EffRow l1 None) (EffRow l2 (Some v2)) =
  indexOpenClosed dyn.dcModule l2 v2 l1
unifyIndexRowPlain dyn r1 r2 = unifyRowPlain dyn r1 r2

indexRowEquate : ModuleCtx -> List Atom -> List Atom -> Unit
indexRowEquate mctx l1 l2 =
  unifyIndexAtomAuthorities mctx l1 l2
  indexRowEqCheck mctx (labelsMissing l1 l2) (labelsMissing l2 l1) l1 l2

indexOpenClosed : ModuleCtx -> List Atom -> Ref Effvar -> List Atom -> Unit
indexOpenClosed mctx lOpen v lClosed =
  effectLeakCheck
    mctx
    (indexAtomsCovered mctx (atomsEscape mctx.mcGraph lOpen lClosed) lClosed)
    lClosed
  bindRow mctx v (EffRow (atomsDiff lClosed lOpen) None)

-- The atoms of [escaping] whose label [bound] does not carry.  An escaping
-- atom whose label the bound does carry is not missing from it: its
-- authority must lie within the bound's, which is recorded as an index
-- obligation, so a variable is solved and a mismatch reads as an atom the
-- bound does not cover (`wantIndexHalf`).
indexAtomsCovered : ModuleCtx -> List Atom -> List Atom -> List Atom
indexAtomsCovered mctx xs0 bound = go xs0
  where
    go [] = []
    go (x :: rest) = match findAtom (atomKey x) bound
      Some y =>
        wantIndexHalf mctx (Some (atomKey x)) True (atomAuth x) (atomAuth y)
        go rest
      None => x :: go rest

-- The atoms of [l1] whose label [l2] does not carry.  A shared label's two
-- authorities were already equated by `unifyIndexAtomAuthorities`, which
-- reports their mismatch as an authority index, so it is not a second report
-- here.
labelsMissing : List Atom -> List Atom -> List Atom
labelsMissing l1 l2 = filterList (x => isNone (findAtom (atomKey x) l2)) l1

-- Two index rows with nothing left to solve — both closed, or both already ending in the
-- SAME effvar cell — are the same type iff neither side carries an atom the other lacks.
-- Invariance admits no subsumption here, so `<IO>` and `<Stdout>` are different
-- index rows.
indexRowEqCheck : ModuleCtx ->
  List Atom ->
  List Atom ->
  List Atom ->
  List Atom ->
  Unit
indexRowEqCheck _mctx [] [] _ _ = ()
indexRowEqCheck mctx _ _ l1 l2 =
  let here = mctx.mcCells.currentModuleRef.value
  pushTypeErrorBehind
    mctx
    TEffectIndexMismatch
    None
    (indexRowMismatchMsg here l1 l2)
    ""
    (TcRowsDiffer (rowEntries l1) (rowEntries l2))

-- An open row meeting a closed bound: its own labels must not exceed the bound, or they
-- escape.  [escaping] are the labels that do.
effectLeakCheck : ModuleCtx -> List Atom -> List Atom -> Unit
effectLeakCheck mctx escaping bound =
  effectLeakIn mctx mctx.mcCells.currentFn.value escaping bound

-- The same in the binding [fn], for a report made once its body has been
-- walked.
export
effectLeakIn : ModuleCtx -> String -> List Atom -> List Atom -> Unit
effectLeakIn _mctx _fn [] _bound = ()
effectLeakIn mctx fn escaping bound =
  reportRowLeak mctx bound escaping (wholeLabelCause mctx fn escaping)

-- The report that [escaping] is performed beyond the row [bound], with [help].
export
reportRowLeak : ModuleCtx -> List Atom -> List Atom -> String -> Unit
reportRowLeak mctx bound escaping help =
  let leak = rowLeak mctx bound escaping
  pushTypeErrorBehind
    mctx
    TEffectLeak
    None
    (rowLeakMsg leak)
    help
    (TcRowLeak leak)

-- Two CLOSED rows meeting at `unify` must carry the same atoms (#2557).  Neither
-- has a tail to bind, and `unify` has no expected/actual role to read a direction
-- from, so equality is the only sound symmetric rule — the rule `unifyIndexRow`
-- already applies to an index and the non-covariant slot rule applies to a type
-- argument.  A seam that DOES know which side is the declaration (a signed body,
-- a call argument, a supplied field, an annotated expression, an impl method)
-- goes through `unifyInto`, which checks a closed~closed pair directionally and
-- never brings one here.  Each side's atoms must be covered by the other's
-- (`atomsEscape` both ways), so `<IO>` and `<IO, Stderr>`, one row in two
-- spellings, are equal, while `<IO>` and `<Stderr>` are not.  Inside a
-- non-covariant type argument the mismatch takes
-- the variance wording, which names that slot and its eta-expansion recovery.
-- Rows of the same labels that name an authority inference may still solve are equal
-- where it is the other row's: in `mk : (p : String) -> Ref (Unit -> <FileRead p> a)`
-- used at `Ref (Unit -> <FileRead "cfg/a"> a)`, `p` is `"cfg/a"`, and the argument is
-- held to it.
closedRowEqCheck : DynCtx -> List Atom -> List Atom -> Unit
closedRowEqCheck dyn l1 l2 = match (
  atomsEscape dyn.dcModule.mcGraph l1 l2,
  atomsEscape dyn.dcModule.mcGraph l2 l1,
)
  ([], []) => ()
  _ if isEmptyL (labelsMissing l1 l2)
    && isEmptyL (labelsMissing l2 l1)
    && anyList (hasOpenAuthority dyn.dcModule) (l1 ++ l2) =>
    unifyIndexAtomAuthorities dyn.dcModule l1 l2
  _ =>
    let here = dyn.dcModule.mcCells.currentModuleRef.value
    if dyn.dcNonCovariant then
      pushTypeError
        dyn.dcModule
        TEffectParamVariance
        (paramVarianceMismatchMsg here l1 l2)
    else
      pushTypeError dyn.dcModule TEffectLeak (closedRowMismatchMsg here l1 l2)

-- Whether the authority of [atom] holds a variable that inference may still solve.
hasOpenAuthority : ModuleCtx -> Atom -> Bool
hasOpenAuthority mctx atom =
  anyList
    (cell =>
      flexibleAuthvar mctx cell && not (isClosedLevel (authvarLevel cell)))
    (authVars (atomAuth atom))

rowLeak : ModuleCtx -> List Atom -> List Atom -> RowLeak
rowLeak mctx bound extras =
  let gctx = mctx.mcGraph
  let here = mctx.mcCells.currentModuleRef.value
  let entries = if ioJoinIsNarrowed gctx then rowEntriesListed else rowEntries
  RowLeak {
    rlPerformed = entries (atomsAsWritten extras),
    rlAllowed = entries bound,
    rlWhy =
      "\{ioJoinClause gctx bound extras}\{sharedLabelClause here "performed one" extras "allowed one" bound}\{pathRefusalClause extras bound}",
  }

-- What `IO` means on the selected profile, for a message whose rows hold all of
-- it: a reader who wrote `IO` cannot otherwise tell why a host label is missing.
-- Where it stands for no label, a bound written `<IO>` is the empty one.
ioJoinClause : GraphCtx -> List Atom -> List Atom -> String
ioJoinClause gctx bound extras =
  let join = gctx.config.value.tcIoJoin
  let holdsJoin =
    if isEmptyL join then
      isEmptyL bound
    else
      isEmptyL (atomsDiff join (bound ++ extras))
  if ioJoinIsNarrowed gctx && holdsJoin then
    "; `IO` on `\{gctx.config.value.tcIoJoinProfile}` is <\{renderAtoms join}>"
  else
    ""

-- The selected profile grants fewer than all the host labels, so `IO` written
-- under it is a smaller row than the one `renderAtoms` prints as `IO`.
ioJoinIsNarrowed : GraphCtx -> Bool
ioJoinIsNarrowed gctx =
  let full = map (atomOfLabel gctx.effectDomains.value) hostLabels
  gctx.config.value.tcIoJoinProfile /= ""
    && isNonEmptyL (atomsDiff full gctx.config.value.tcIoJoin)

-- Check the known inclusion without equating the allowance with the performed
-- row. In particular, a pure alternative must not close an allowance's tail.
export
rowInto : DynCtx -> Bool -> EffRow -> EffRow -> Unit
rowInto dyn pos er ar
  | EffectSolver.hasSummaryScope dyn.dcModule.mcCells.effectSummaries =
    if pos then
      deferEffectRelation dyn.dcModule False ar er
    else
      deferEffectRelation dyn.dcModule False er ar
rowInto dyn True (EffRow le None) (EffRow la None) =
  effectLeakCheck dyn.dcModule (atomsEscape dyn.dcModule.mcGraph la le) le
rowInto dyn False (EffRow le None) (EffRow la None) =
  contraRowCheck dyn.dcModule (atomsEscape dyn.dcModule.mcGraph le la) le la
rowInto dyn True (er@(EffRow le _)) (ar@(EffRow la None)) =
  if isEmptyL (atomsEscape dyn.dcModule.mcGraph la le) then
    ()
  else
    unifyRowN dyn er ar
rowInto dyn False (er@(EffRow le None)) (ar@(EffRow la _)) =
  if isEmptyL (atomsEscape dyn.dcModule.mcGraph le la) then
    ()
  else
    unifyRowN dyn er ar
rowInto dyn _ er ar = unifyRowN dyn er ar

-- the contravariant half of `rowInto`: the expected PARAMETER row [le] admits
-- atoms the actual's parameter row [la] does not, so a caller could hand the
-- actual an argument it would run under too small a row.
contraRowCheck : ModuleCtx -> List Atom -> List Atom -> List Atom -> Unit
contraRowCheck _mctx [] _ _ = ()
contraRowCheck mctx extras le la =
  let here = mctx.mcCells.currentModuleRef.value
  pushTypeError mctx TEffectLeak (contraRowMsg here le la extras)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "closedJoinMismatchMsg" false) (mem "closedRowMismatchMsg" false) (mem "contraRowMsg" false) (mem "indexRowMismatchMsg" false) (mem "joinMismatchMsg" false) (mem "paramVarianceMismatchMsg" false) (mem "pathRefusalClause" false) (mem "renderFlatRow" false) (mem "rowLeakMsg" false) (mem "sharedLabelClause" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DynCtx" true) (mem "GraphCtx" false) (mem "PinWatch" true) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "publish") ((mem "Behind" true) (mem "RowLeak" true))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "noteTypeErrorDetected" false) (mem "pushTypeError" false) (mem "pushTypeErrorBehind" false))))
(DUse false (UseGroup ("types" "tc_recording") ((mem "deferEffectRelation" false) (mem "recordAbsorptions" false))))
(DUse false (UseGroup ("types" "tc_whole_labels") ((mem "wholeLabelCause" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "matchEqRow" false) (mem "authCellsIn" false) (mem "effectCells" false) (mem "cellIdSet" false) (mem "effvarLevel" false) (mem "minLevelOf" false) (mem "rowOfMembers" false))))
(DUse false (UseGroup ("types" "tc_unify_authority") ((mem "equateAuthorities" false) (mem "unifyIndexAt" false) (mem "flexibleIndex" false) (mem "substituteIndex" false) (mem "flexibleAuthvar" false) (mem "wantIndexHalf" false))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "isRigidCell" false) (mem "freshEffvarAt" false) (mem "lowerRowLevels" false) (mem "reportClosedVariable" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "Authvar" true) (mem "isClosedLevel" false) (mem "authJoinAll" false) (mem "authNorm" false) (mem "authSub" false) (mem "authvarId" false) (mem "authvarLevel" false) (mem "authVars" false) (mem "linkAuthvar" false) (mem "authElements" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "atomsAsWritten" false) (mem "Atom" true) (mem "EffLabel" true) (mem "EffRow" true) (mem "Effvar" true) (mem "atomAuth" false) (mem "atomKey" false) (mem "atomsDiff" false) (mem "atomsUnion" false) (mem "effrowNorm" false) (mem "effvarId" false) (mem "findAtom" false) (mem "isJoinCell" false) (mem "linkRow" false) (mem "renderAtoms" false) (mem "rowEntries" false) (mem "rowEntriesListed" false) (mem "rowFlat" false) (mem "rowHasSummary" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "eachIndexPair" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "minI" false))))
(DUse false (UseGroup ("types" "effect_param_decode") ((mem "atomOfLabel" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "hostLabels" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "partition" false) (mem "somes" false) (mem "zip" false))))
(DUse false (UseAlias ("types" "effect_solver") "EffectSolver"))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "atomsEscape" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))))
(DFunDef false "atomsEscape" (PWild (PVar "a") (PVar "b")) (EApp (EApp (EVar "atomsDiff") (EVar "a")) (EVar "b")))
(DTypeSig true "unifyRow" (TyFun (TyCon "DynCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "unifyRow" ((PVar "dyn") (PVar "r1") (PVar "r2")) (EApp (EApp (EApp (EVar "unifyRowN") (EVar "dyn")) (EApp (EVar "effrowNorm") (EVar "r1"))) (EApp (EVar "effrowNorm") (EVar "r2"))))
(DTypeSig false "unifyRowN" (TyFun (TyCon "DynCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "unifyRowN" ((PVar "dyn") (PVar "r1") (PVar "r2")) (EIf (EBinOp "||" (EApp (EVar "rowHasSummary") (EVar "r1")) (EApp (EVar "rowHasSummary") (EVar "r2"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "deferEffectRelation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "False")) (EVar "r1")) (EVar "r2"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "deferEffectRelation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "False")) (EVar "r2")) (EVar "r1")))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "rowTailIsJoin") (EVar "r1")) (EApp (EVar "rowTailIsJoin") (EVar "r2"))) (EApp (EApp (EVar "rowHasRigid") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "r1"))) (EApp (EApp (EVar "rowHasRigid") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "r2"))) (EApp (EApp (EApp (EApp (EVar "unifyJoinRows") (EVar "dyn")) (EVar "False")) (EVar "r1")) (EVar "r2")) (EApp (EApp (EApp (EVar "unifyRowPlain") (EVar "dyn")) (EVar "r1")) (EVar "r2")))))
(DTypeSig false "rowHasRigid" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffRow") (TyCon "Bool"))))
(DFunDef false "rowHasRigid" ((PVar "mctx") (PVar "row")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "Map.isEmpty") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidEffvarsRef") "value"))) (EApp (EApp (EVar "anyList") (EApp (EVar "isRigidCell") (EVar "mctx"))) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EVar "row"))))))
(DTypeSig false "rowTailIsJoin" (TyFun (TyCon "EffRow") (TyCon "Bool")))
(DFunDef false "rowTailIsJoin" ((PCon "EffRow" PWild (PCon "Some" (PVar "c")))) (EApp (EVar "isJoinCell") (EVar "c")))
(DFunDef false "rowTailIsJoin" ((PCon "EffRow" PWild (PCon "None"))) (EVar "False"))
(DTypeSig false "unifyJoinRows" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit"))))))
(DFunDef false "unifyJoinRows" ((PVar "dyn") (PVar "isIndex") (PVar "r1") (PVar "r2")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "dyn") "dcModule")) (DoLet false false (PVar "fa") (EApp (EVar "rowFlat") (EVar "r1"))) (DoLet false false (PVar "fb") (EApp (EVar "rowFlat") (EVar "r2"))) (DoLet false false (PVar "a") (EApp (EApp (EApp (EVar "rowRest") (EVar "mctx")) (EVar "fa")) (EVar "fb"))) (DoLet false false (PVar "b") (EApp (EApp (EApp (EVar "rowRest") (EVar "mctx")) (EVar "fb")) (EVar "fa"))) (DoLet false false (PVar "idsB") (EApp (EVar "cellIdSet") (EApp (EVar "snd") (EVar "fb")))) (DoLet false false (PVar "shared") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EBinOp "&&" (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "c"))) (EVar "idsB")) (EApp (EVar "not") (EApp (EApp (EVar "isRigidCell") (EVar "mctx")) (EVar "c")))))) (EApp (EVar "snd") (EVar "fa")))) (DoLet false false (PVar "isFixed") (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEmptyL") (EFieldAccess (EVar "a") "rrFlexible")) (EApp (EVar "isEmptyL") (EFieldAccess (EVar "b") "rrFlexible"))) (EApp (EVar "isEmptyL") (EVar "shared")))) (DoExpr (EIf (EBinOp "&&" (EVar "isIndex") (EVar "isFixed")) (EApp (EApp (EApp (EVar "unifyIndexAtomAuthorities") (EVar "mctx")) (EApp (EVar "fst") (EVar "fa"))) (EApp (EVar "fst") (EVar "fb"))) (ELit LUnit))) (DoLet false false (PVar "dA") (EApp (EApp (EVar "atomsDiff") (EApp (EVar "fst") (EVar "fa"))) (EApp (EVar "fst") (EVar "fb")))) (DoLet false false (PVar "dB") (EApp (EApp (EVar "atomsDiff") (EApp (EVar "fst") (EVar "fb"))) (EApp (EVar "fst") (EVar "fa")))) (DoExpr (EIf (EApp (EVar "not") (EBinOp "&&" (EVar "isFixed") (EApp (EApp (EApp (EVar "fixesHeadRow") (EVar "dyn")) (ETuple (EVar "dA") (EFieldAccess (EVar "a") "rrRigid"))) (ETuple (EVar "dB") (EFieldAccess (EVar "b") "rrRigid"))))) (EBlock (DoLet false true (PVar "isUnabsorbed") (ELam ((PVar "rest")) (ELam ((PVar "atoms")) (ELam ((PVar "other")) (EBinOp "&&" (EApp (EVar "isEmptyL") (EFieldAccess (EVar "other") "rrFlexible")) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "rest") "rrRigid")) (EApp (EVar "isNonEmptyL") (EVar "atoms")))))))) (DoLet false false (PVar "bindsShared") (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "shared")) (EBinOp "||" (EApp (EApp (EApp (EVar "isUnabsorbed") (EVar "a")) (EVar "dA")) (EVar "b")) (EApp (EApp (EApp (EVar "isUnabsorbed") (EVar "b")) (EVar "dB")) (EVar "a"))))) (DoLet false false (PVar "tails") (EIf (EBinOp "||" (EVar "bindsShared") (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "a") "rrFlexible")) (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "b") "rrFlexible")))) (EListLit (EApp (EApp (EVar "freshEffvarAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EVar "minLevelOf") (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "a") "rrFlexible") (EFieldAccess (EVar "b") "rrFlexible")) (EVar "shared"))))) (EListLit))) (DoExpr (EIf (EApp (EVar "not") (EVar "bindsShared")) (EBlock (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "a") "rrRigid")) (EApp (EVar "isEmptyL") (EFieldAccess (EVar "b") "rrFlexible"))) (EApp (EApp (EApp (EApp (EVar "joinMismatch") (EVar "mctx")) (EVar "isIndex")) (EVar "fa")) (EVar "fb")) (ELit LUnit))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "b") "rrRigid")) (EApp (EVar "isEmptyL") (EFieldAccess (EVar "a") "rrFlexible"))) (EApp (EApp (EApp (EApp (EVar "joinMismatch") (EVar "mctx")) (EVar "isIndex")) (EVar "fa")) (EVar "fb")) (ELit LUnit))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "dA")) (EApp (EVar "isEmptyL") (EFieldAccess (EVar "b") "rrFlexible"))) (EApp (EApp (EApp (EApp (EApp (EVar "joinSideCheck") (EVar "mctx")) (EVar "isIndex")) (EVar "dA")) (EApp (EVar "fst") (EVar "fa"))) (EApp (EVar "fst") (EVar "fb"))) (ELit LUnit))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "dB")) (EApp (EVar "isEmptyL") (EFieldAccess (EVar "a") "rrFlexible"))) (EApp (EApp (EApp (EApp (EApp (EVar "joinSideCheck") (EVar "mctx")) (EVar "isIndex")) (EVar "dB")) (EApp (EVar "fst") (EVar "fb"))) (EApp (EVar "fst") (EVar "fa"))) (ELit LUnit)))) (ELit LUnit))) (DoLet false true (PVar "rowOf") (ELam ((PVar "atoms")) (ELam ((PVar "cells")) (EApp (EApp (EApp (EVar "rowOfMembers") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "atoms")) (EBinOp "++" (EVar "tails") (EVar "cells")))))) (DoExpr (EApp (EApp (EApp (EVar "bindEach") (EVar "mctx")) (EFieldAccess (EVar "a") "rrFlexible")) (EApp (EApp (EVar "rowOf") (EVar "dB")) (EFieldAccess (EVar "b") "rrRigid")))) (DoExpr (EApp (EApp (EApp (EVar "bindEach") (EVar "mctx")) (EFieldAccess (EVar "b") "rrFlexible")) (EApp (EApp (EVar "rowOf") (EVar "dA")) (EFieldAccess (EVar "a") "rrRigid")))) (DoExpr (EIf (EVar "bindsShared") (EApp (EApp (EApp (EVar "bindEach") (EVar "mctx")) (EVar "shared")) (EApp (EApp (EVar "rowOf") (EApp (EApp (EVar "atomsUnion") (EVar "dA")) (EVar "dB"))) (EBinOp "++" (EFieldAccess (EVar "a") "rrRigid") (EFieldAccess (EVar "b") "rrRigid")))) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "tail")) (EApp (EApp (EApp (EVar "recordAbsorptions") (EVar "mctx")) (EBinOp "++" (EVar "dA") (EVar "dB"))) (EVar "tail")))) (EVar "tails")))) (ELit LUnit)))))
(DData Private "RowRest" () ((variant "RowRest" (ConNamed (field "rrRigid" (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (field "rrFlexible" (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))))))) ())
(DTypeSig false "rowRest" (TyFun (TyCon "ModuleCtx") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyCon "RowRest")))))
(DFunDef false "rowRest" ((PVar "mctx") (PTuple PWild (PVar "cells")) (PTuple PWild (PVar "others"))) (EBlock (DoLet false false (PVar "known") (EApp (EVar "cellIdSet") (EVar "others"))) (DoLet false false (PTuple (PVar "rigid") (PVar "flexible")) (EApp (EApp (EVar "partition") (EApp (EVar "isRigidCell") (EVar "mctx"))) (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "c"))) (EVar "known"))))) (EVar "cells")))) (DoExpr (ERecordCreate "RowRest" ((fa "rrRigid" (EVar "rigid")) (fa "rrFlexible" (EVar "flexible")))))))
(DTypeSig false "fixesHeadRow" (TyFun (TyCon "DynCtx") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyCon "Bool")))))
(DFunDef false "fixesHeadRow" ((PVar "dyn") (PVar "a") (PVar "b")) (EMatch (EFieldAccess (EVar "dyn") "dcPins") (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "watch")) () (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "fixesRowOf") (EVar "dyn")) (EVar "watch")) (EVar "a")) (EVar "b")) (EApp (EApp (EApp (EApp (EVar "fixesRowOf") (EVar "dyn")) (EVar "watch")) (EVar "b")) (EVar "a"))))))
(DTypeSig false "fixesRowOf" (TyFun (TyCon "DynCtx") (TyFun (TyCon "PinWatch") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyCon "Bool"))))))
(DFunDef false "fixesRowOf" ((PVar "dyn") (PVar "watch") (PTuple (PList) (PList (PVar "cell"))) (PTuple (PVar "atoms") (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "<=" (EApp (EVar "listLen") (EVar "rest")) (ELit (LInt 1))) (EApp (EApp (EVar "all") (EBinOp "<<" (EVar "isSome") (EApp (EVar "headRowName") (EVar "watch")))) (EVar "rest"))) (EMatch (EApp (EApp (EVar "headRowName") (EVar "watch")) (EVar "cell")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "name")) () (EBlock (DoExpr (EApp (EApp (EVar "noteTypeErrorDetected") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "watch") "pwPins")) (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "watch") "pwPins") "value") (EListLit (ETuple (EVar "name") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc")))))) (DoExpr (EApp (EApp (EApp (EVar "bindRow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "cell")) (EApp (EApp (EVar "EffRow") (EVar "atoms")) (EApp (EVar "head") (EVar "rest"))))) (DoExpr (EVar "True"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "fixesRowOf" (PWild PWild PWild PWild) (EVar "False"))
(DTypeSig false "headRowName" (TyFun (TyCon "PinWatch") (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "headRowName" ((PVar "watch") (PVar "cell")) (EBlock (DoLet false true (PVar "isHere") (ELam ((PVar "bound")) (EMatch (EApp (EVar "rowFlat") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "bound")))) (arm (PTuple (PList) (PList (PVar "root"))) () (EBinOp "==" (EApp (EVar "effvarId") (EVar "root")) (EApp (EVar "effvarId") (EVar "cell")))) (arm PWild () (EVar "False"))))) (DoExpr (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "find") (ELam ((PVar "named")) (EApp (EVar "isHere") (EApp (EVar "snd") (EVar "named"))))) (EFieldAccess (EVar "watch") "pwRows"))))))
(DTypeSig true "bindRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "bindRow" ((PVar "mctx") (PVar "cell") (PVar "row")) (EBlock (DoLet false false (PVar "level") (EApp (EVar "effvarLevel") (EVar "cell"))) (DoExpr (EIf (EApp (EVar "isClosedLevel") (EVar "level")) (EApp (EApp (EApp (EVar "reportClosedVariable") (EVar "mctx")) (EApp (EVar "effvarId") (EVar "cell"))) (EVar "None")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "lowerRowLevels") (EVar "mctx")) (EVar "level")) (EVar "row"))) (DoExpr (EApp (EApp (EVar "linkRow") (EVar "cell")) (EVar "row")))))
(DTypeSig false "bindEach" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "bindEach" ((PVar "mctx") (PVar "cells") (PVar "row")) (EApp (EApp (EVar "each") (ELam ((PVar "c")) (EApp (EApp (EApp (EVar "bindRow") (EVar "mctx")) (EVar "c")) (EVar "row")))) (EVar "cells")))
(DTypeSig false "joinSideCheck" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "Unit")))))))
(DFunDef false "joinSideCheck" ((PVar "mctx") (PCon "True") (PVar "dOpen") (PVar "lOpen") (PVar "lClosed")) (EApp (EApp (EApp (EApp (EApp (EVar "indexRowEqCheck") (EVar "mctx")) (EApp (EApp (EApp (EVar "indexAtomsCovered") (EVar "mctx")) (EVar "dOpen")) (EVar "lClosed"))) (EListLit)) (EVar "lOpen")) (EVar "lClosed")))
(DFunDef false "joinSideCheck" ((PVar "mctx") (PCon "False") PWild (PVar "lOpen") (PVar "lClosed")) (EApp (EApp (EApp (EVar "effectLeakCheck") (EVar "mctx")) (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "lOpen")) (EVar "lClosed"))) (EVar "lClosed")))
(DTypeSig false "joinMismatch" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyCon "Unit"))))))
(DFunDef false "joinMismatch" ((PVar "mctx") (PVar "isIndex") (PVar "fa") (PVar "fb")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "renderFlatRow") (EVar "fa"))) (DoLet false false (PVar "b") (EApp (EVar "renderFlatRow") (EVar "fb"))) (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EIf (EVar "isIndex") (EVar "TEffectIndexMismatch") (EVar "TEffectLeak"))) (EMatch (ETuple (EApp (EVar "snd") (EVar "fa")) (EApp (EVar "snd") (EVar "fb"))) (arm (PTuple PWild (PList)) () (EApp (EApp (EVar "closedJoinMismatchMsg") (EVar "a")) (EVar "b"))) (arm (PTuple (PList) PWild) () (EApp (EApp (EVar "closedJoinMismatchMsg") (EVar "b")) (EVar "a"))) (arm PWild () (EApp (EApp (EVar "joinMismatchMsg") (EVar "a")) (EVar "b"))))))))
(DTypeSig false "unifyRowPlain" (TyFun (TyCon "DynCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "unifyRowPlain" ((PVar "dyn") (PCon "EffRow" (PVar "l1") (PCon "Some" (PVar "v1"))) (PCon "EffRow" (PVar "l2") (PCon "Some" (PVar "v2")))) (EIf (EBinOp "==" (EApp (EVar "effvarId") (EVar "v1")) (EApp (EVar "effvarId") (EVar "v2"))) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EVar "atomsUnion") (EApp (EApp (EVar "atomsDiff") (EVar "l1")) (EVar "l2"))) (EApp (EApp (EVar "atomsDiff") (EVar "l2")) (EVar "l1")))) (DoExpr (EMatch (EVar "missing") (arm (PList) () (ELit LUnit)) (arm PWild () (EIf (EApp (EApp (EVar "isRigidCell") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "v1")) (EApp (EApp (EApp (EVar "pushTypeError") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "TEffectLaunder")) (EBinOp "++" (EBinOp "++" (ELit (LString "a caller-chosen effect row cannot be required to contain <")) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "missing")))) (ELit (LString ">; declare those effects as labels beside the row variable")))) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "freshEffvarAt") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EApp (EVar "effvarLevel") (EVar "v1")))) (DoExpr (EApp (EApp (EApp (EVar "bindRow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "v1")) (EApp (EApp (EVar "EffRow") (EVar "missing")) (EApp (EVar "Some") (EVar "next"))))) (DoExpr (EApp (EApp (EApp (EVar "recordAbsorptions") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "missing")) (EVar "next"))))))))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "v3") (EApp (EApp (EVar "freshEffvarAt") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EApp (EApp (EVar "minI") (EApp (EVar "effvarLevel") (EVar "v1"))) (EApp (EVar "effvarLevel") (EVar "v2"))))) (DoLet false false (PVar "d21") (EApp (EApp (EVar "atomsDiff") (EVar "l2")) (EVar "l1"))) (DoLet false false (PVar "d12") (EApp (EApp (EVar "atomsDiff") (EVar "l1")) (EVar "l2"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "isRigidCell") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "v1")) (EApp (EApp (EVar "isRigidCell") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "v2"))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "rigidEffvarsRef")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "effvarId") (EVar "v3"))) (ELit LUnit)) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "rigidEffvarsRef") "value"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "bindRow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "v1")) (EApp (EApp (EVar "EffRow") (EVar "d21")) (EApp (EVar "Some") (EVar "v3"))))) (DoExpr (EApp (EApp (EApp (EVar "bindRow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "v2")) (EApp (EApp (EVar "EffRow") (EVar "d12")) (EApp (EVar "Some") (EVar "v3"))))) (DoExpr (EApp (EApp (EApp (EVar "recordAbsorptions") (EFieldAccess (EVar "dyn") "dcModule")) (EBinOp "++" (EVar "d21") (EVar "d12"))) (EVar "v3")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "unifyRowPlain" ((PVar "dyn") (PCon "EffRow" (PVar "l1") (PCon "Some" (PVar "v1"))) (PCon "EffRow" (PVar "l2") (PCon "None"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "effectLeakCheck") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EVar "l1")) (EVar "l2"))) (EVar "l2"))) (DoExpr (EApp (EApp (EApp (EVar "bindRow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "v1")) (EApp (EApp (EVar "EffRow") (EApp (EApp (EVar "atomsDiff") (EVar "l2")) (EVar "l1"))) (EVar "None"))))))
(DFunDef false "unifyRowPlain" ((PVar "dyn") (PCon "EffRow" (PVar "l1") (PCon "None")) (PCon "EffRow" (PVar "l2") (PCon "Some" (PVar "v2")))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "effectLeakCheck") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EVar "l2")) (EVar "l1"))) (EVar "l1"))) (DoExpr (EApp (EApp (EApp (EVar "bindRow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "v2")) (EApp (EApp (EVar "EffRow") (EApp (EApp (EVar "atomsDiff") (EVar "l1")) (EVar "l2"))) (EVar "None"))))))
(DFunDef false "unifyRowPlain" ((PVar "dyn") (PCon "EffRow" (PVar "l1") (PCon "None")) (PCon "EffRow" (PVar "l2") (PCon "None"))) (EApp (EApp (EApp (EVar "closedRowEqCheck") (EVar "dyn")) (EVar "l1")) (EVar "l2")))
(DTypeSig true "unifyIndexRow" (TyFun (TyCon "DynCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "unifyIndexRow" ((PVar "dyn") (PVar "r1") (PVar "r2")) (EApp (EApp (EApp (EVar "unifyIndexRowN") (EVar "dyn")) (EApp (EVar "effrowNorm") (EVar "r1"))) (EApp (EVar "effrowNorm") (EVar "r2"))))
(DTypeSig true "equateIndices" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "equateIndices" ((PVar "dyn") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EApp (EVar "eachIndexPair") (EApp (EVar "equateRows") (EVar "dyn"))) (EApp (EVar "equateAuthorities") (EFieldAccess (EVar "dyn") "dcModule"))) (EVar "a")) (EVar "b")))
(DTypeSig true "equateHead" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))
(DFunDef false "equateHead" ((PVar "dyn") (PVar "heads") (PVar "args")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "effectCells") (EVar "t")) (EVar "acc")))) (EVar "IdMap.empty")) (EVar "heads"))) (DoLet false false (PVar "auths") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EVar "acc")))) (EVar "IdMap.empty")) (EVar "heads"))) (DoLet false true (PVar "ownsRow") (ELam ((PVar "c")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "c"))) (EVar "rows")))) (DoLet false true (PVar "ownsAuth") (ELam ((PVar "c")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "c"))) (EVar "auths")))) (DoLet false true (PVar "standRow") (ELam ((PVar "written")) (ELam ((PVar "goal")) (EMatch (EApp (EVar "rowFlat") (EVar "written")) (arm (PTuple (PList) (PList (PVar "cell"))) ((GBool (EApp (EVar "ownsRow") (EVar "cell")))) (EApp (EApp (EVar "linkRow") (EVar "cell")) (EVar "goal"))) (arm PWild () (ELit LUnit)))))) (DoLet false true (PVar "standAuth") (ELam ((PVar "written")) (ELam ((PVar "goal")) (EMatch (EApp (EVar "authNorm") (EVar "written")) (arm (PCon "AVar" (PVar "cell")) ((GBool (EApp (EVar "ownsAuth") (EVar "cell")))) (EApp (EApp (EVar "linkAuthvar") (EVar "cell")) (EVar "goal"))) (arm PWild () (ELit LUnit)))))) (DoLet false true (PVar "determined") (ELam ((PVar "authority")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "ownsAuth")) (EApp (EVar "authVars") (EVar "authority")))))) (DoLet false true (PVar "giveRow") (ELam ((PVar "written")) (ELam ((PVar "goal")) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "tails")) (EApp (EVar "rowFlat") (EVar "written"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "ownsRow")) (EVar "tails"))) (EApp (EApp (EVar "allList") (ELam ((PVar "a")) (EApp (EVar "determined") (EApp (EVar "atomAuth") (EVar "a"))))) (EVar "atoms"))) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "tails")) (EApp (EVar "isEmptyL") (EApp (EApp (EVar "atomsDiff") (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "goal")))) (EVar "atoms"))))) (EApp (EApp (EApp (EVar "equateRows") (EVar "dyn")) (EVar "goal")) (EVar "written")) (ELit LUnit))))))) (DoLet false true (PVar "giveAuth") (ELam ((PVar "written")) (ELam ((PVar "goal")) (EIf (EApp (EVar "determined") (EVar "written")) (EApp (EApp (EApp (EVar "equateAuthorities") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "goal")) (EVar "written")) (ELit LUnit))))) (DoLet false false (PVar "pairs") (EApp (EApp (EVar "zip") (EVar "heads")) (EVar "args"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "written") (PVar "goal"))) (EApp (EApp (EApp (EApp (EVar "eachIndexPair") (EVar "standRow")) (EVar "standAuth")) (EVar "written")) (EVar "goal")))) (EVar "pairs"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "written") (PVar "goal"))) (EApp (EApp (EApp (EApp (EVar "eachIndexPair") (EVar "giveRow")) (EVar "giveAuth")) (EVar "written")) (EVar "goal")))) (EVar "pairs")))))
(DTypeSig false "equateRows" (TyFun (TyCon "DynCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "equateRows" ((PVar "dyn") (PVar "r") (PVar "s")) (EBlock (DoLet false true (PVar "solvable") (ELam ((PVar "row")) (EApp (EApp (EVar "anyList") (ELam ((PVar "cell")) (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "isRigidCell") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "cell")) (EApp (EVar "isClosedLevel") (EApp (EVar "effvarLevel") (EVar "cell"))))))) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EVar "row")))))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "matchEqRow") (EVar "r")) (EVar "s"))) (EBinOp "||" (EApp (EVar "solvable") (EVar "r")) (EApp (EVar "solvable") (EVar "s")))) (EApp (EApp (EApp (EVar "unifyIndexRow") (EVar "dyn")) (EVar "r")) (EVar "s")) (ELit LUnit)))))
(DTypeSig false "unifyIndexAtomAuthorities" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "Unit")))))
(DFunDef false "unifyIndexAtomAuthorities" ((PVar "mctx") (PVar "a1") (PVar "a2")) (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "x")) (EMatch (EApp (EApp (EVar "findAtom") (EApp (EVar "atomKey") (EVar "x"))) (EVar "a2")) (arm (PCon "Some" (PVar "y")) () (EApp (EApp (EApp (EApp (EVar "unifyIndexAt") (EVar "mctx")) (EApp (EVar "Some") (EApp (EVar "atomKey") (EVar "x")))) (EApp (EVar "atomAuth") (EVar "x"))) (EApp (EVar "atomAuth") (EVar "y")))) (arm (PCon "None") () (ELit LUnit))))) (ELit LUnit)) (EVar "a1")))
(DTypeSig false "unifyIndexRowN" (TyFun (TyCon "DynCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "unifyIndexRowN" ((PVar "dyn") (PVar "r1") (PVar "r2")) (EIf (EBinOp "||" (EApp (EVar "rowHasSummary") (EVar "r1")) (EApp (EVar "rowHasSummary") (EVar "r2"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "deferEffectRelation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "True")) (EVar "r1")) (EVar "r2"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "deferEffectRelation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "True")) (EVar "r2")) (EVar "r1")))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PTuple (PVar "left") (PVar "right")) (EApp (EApp (EApp (EVar "leaveSharedAtomsOpen") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "r1")) (EVar "r2"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIndexRowSolved") (EVar "dyn")) (EVar "left")) (EVar "right")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "leaveSharedAtomsOpen" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyTuple (TyCon "EffRow") (TyCon "EffRow"))))))
(DFunDef false "leaveSharedAtomsOpen" ((PVar "mctx") (PVar "r1") (PVar "r2")) (EBlock (DoLet false false (PTuple (PVar "atoms1") (PVar "cells1")) (EApp (EVar "rowFlat") (EVar "r1"))) (DoLet false false (PTuple (PVar "atoms2") (PVar "cells2")) (EApp (EVar "rowFlat") (EVar "r2"))) (DoLet false false (PVar "takesAtoms") (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "isRigidCell") (EVar "mctx")) (EVar "c")))))) (DoExpr (EMatch (ETuple (EApp (EVar "takesAtoms") (EVar "cells1")) (EApp (EVar "takesAtoms") (EVar "cells2"))) (arm (PTuple (PAs "tails" (PCons PWild PWild)) (PList)) () (EMatch (EApp (EApp (EApp (EVar "sharedAtomRests") (EVar "mctx")) (EVar "atoms1")) (EVar "atoms2")) (arm (PList) () (ETuple (EVar "r1") (EVar "r2"))) (arm (PVar "rests") () (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "splitTails") (EVar "mctx")) (EVar "tails")) (EApp (EVar "somes") (EVar "rests"))) (EVar "r1")) (EVar "r2")) (EVar "r2"))))) (arm (PTuple (PList) (PAs "tails" (PCons PWild PWild))) () (EMatch (EApp (EApp (EApp (EVar "sharedAtomRests") (EVar "mctx")) (EVar "atoms2")) (EVar "atoms1")) (arm (PList) () (ETuple (EVar "r1") (EVar "r2"))) (arm (PVar "rests") () (ETuple (EVar "r1") (EApp (EApp (EApp (EApp (EApp (EVar "splitTails") (EVar "mctx")) (EVar "tails")) (EApp (EVar "somes") (EVar "rests"))) (EVar "r2")) (EVar "r1")))))) (arm PWild () (ETuple (EVar "r1") (EVar "r2")))))))
(DTypeSig false "splitTails" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "EffRow")))))))
(DFunDef false "splitTails" ((PVar "mctx") (PVar "tails") (PVar "lacking") (PVar "open") (PVar "bound")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "row") (PVar "tail")) (EApp (EApp (EApp (EApp (EApp (EVar "splitTail") (EVar "mctx")) (EVar "tail")) (EVar "lacking")) (EVar "row")) (EVar "bound")))) (EVar "open")) (EApp (EApp (EVar "filterList") (EApp (EVar "EffectSolver.coversAnotherRow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries"))) (EVar "tails"))))
(DTypeSig false "splitTail" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "EffRow")))))))
(DFunDef false "splitTail" ((PVar "mctx") (PVar "tail") (PVar "lacking") (PVar "open") (PVar "bound")) (EBlock (DoLet false false (PVar "level") (EApp (EVar "effvarLevel") (EVar "tail"))) (DoLet false false (PVar "rest") (EApp (EApp (EVar "freshEffvarAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "level"))) (DoLet false false (PVar "slack") (EApp (EApp (EVar "freshEffvarAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "level"))) (DoExpr (EApp (EApp (EVar "EffectSolver.registerExistential") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "EffectSolver.registerExistential") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EVar "slack"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "deferEffectRelation") (EVar "mctx")) (EVar "False")) (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "slack")))) (EVar "bound"))) (DoLet false false (PTuple (PVar "atoms") (PVar "cells")) (EApp (EVar "rowFlat") (EVar "open"))) (DoLet false false (PVar "others") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EBinOp "/=" (EApp (EVar "effvarId") (EVar "c")) (EApp (EVar "effvarId") (EVar "tail"))))) (EVar "cells"))) (DoExpr (EApp (EApp (EApp (EVar "bindRow") (EVar "mctx")) (EVar "tail")) (EApp (EApp (EApp (EVar "rowOfMembers") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "lacking")) (EListLit (EVar "rest") (EVar "slack"))))) (DoExpr (EApp (EApp (EApp (EVar "rowOfMembers") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "atomsUnion") (EVar "atoms")) (EVar "lacking"))) (EBinOp "::" (EVar "rest") (EVar "others"))))))
(DTypeSig false "sharedAtomRests" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Atom")))))))
(DFunDef false "sharedAtomRests" ((PVar "mctx") (PVar "open") (PVar "bound")) (EIf (EApp (EVar "EffectSolver.hasSummaryScope") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EApp (EApp (EVar "filterMap") (EApp (EApp (EVar "sharedAtomRest") (EVar "mctx")) (EVar "bound"))) (EVar "open")) (EListLit)))
(DTypeSig false "sharedAtomRest" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "Atom") (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Atom")))))))
(DFunDef false "sharedAtomRest" ((PVar "mctx") (PVar "bound") (PVar "x")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "findAtom") (EApp (EVar "atomKey") (EVar "x"))) (EVar "bound"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "Atom" (PVar "label") (PVar "authority")) () (ELet false (PVar "limit") (EApp (EVar "authNorm") (EVar "authority")) (ELet false (PVar "open") (EMatch (EApp (EVar "authNorm") (EApp (EVar "atomAuth") (EVar "x"))) (arm (PCon "AVar" (PVar "cell")) ((GBool (EApp (EApp (EApp (EVar "flexibleIndex") (EVar "mctx")) (EVar "cell")) (EVar "limit")))) (EApp (EVar "Some") (EVar "cell"))) (arm PWild () (EVar "None"))) (ELet false (PVar "held") (EMatch (EVar "open") (arm (PCon "Some" (PVar "cell")) () (EApp (EApp (EVar "reachedAuthority") (EVar "mctx")) (EVar "cell"))) (arm (PCon "None") () (EApp (EVar "atomAuth") (EVar "x")))) (ELet false (PTuple (PVar "shared") (PVar "lacking")) (EApp (EApp (EVar "partition") (ELam ((PVar "element")) (EApp (EApp (EVar "authSub") (EVar "element")) (EVar "held")))) (EApp (EVar "authElements") (EVar "limit"))) (ELet false (PVar "solution") (EApp (EVar "authJoinAll") (EVar "shared")) (ELet false (PVar "solved") (EMatch (EVar "open") (arm (PCon "Some" PWild) () (EApp (EApp (EVar "authSub") (EVar "held")) (EVar "solution"))) (arm (PCon "None") () (EVar "True"))) (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "shared")) (EApp (EVar "not") (EVar "solved"))) (EVar "None") (EBlock (DoExpr (EMatch (EVar "open") (arm (PCon "Some" (PVar "cell")) () (EApp (EApp (EApp (EVar "substituteIndex") (EVar "mctx")) (EVar "cell")) (EVar "solution"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EVar "atomHolding") (EVar "label")) (EVar "lacking")))))))))))))))))
(DTypeSig false "reachedAuthority" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Authority"))))
(DFunDef false "reachedAuthority" ((PVar "mctx") (PVar "start")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PVar "bound") (PVar "rest"))) (EMatch (EVar "bound") (arm (PCon "AVar" (PVar "cell")) ((GBool (EApp (EApp (EVar "flexibleAuthvar") (EVar "mctx")) (EVar "cell")))) (EIf (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "seen")) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")) (EBlock (DoLet false false (PVar "lowers") (EApp (EApp (EVar "EffectSolver.authorityLowers") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EVar "cell"))) (DoExpr (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "authvarId") (EVar "cell"))) (ELit LUnit)) (EVar "seen"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "authElements")) (EVar "lowers")) (EVar "rest"))))))) (arm PWild () (EBinOp "::" (EVar "bound") (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")))))))) (EApp (EVar "authJoinAll") (EApp (EApp (EVar "go") (EVar "IdMap.empty")) (EListLit (EApp (EVar "AVar") (EVar "start")))))))
(DTypeSig false "atomHolding" (TyFun (TyCon "EffLabel") (TyFun (TyApp (TyCon "List") (TyCon "Authority")) (TyApp (TyCon "Option") (TyCon "Atom")))))
(DFunDef false "atomHolding" (PWild (PList)) (EVar "None"))
(DFunDef false "atomHolding" ((PVar "label") (PVar "elements")) (EApp (EVar "Some") (EApp (EApp (EVar "Atom") (EVar "label")) (EApp (EVar "authJoinAll") (EVar "elements")))))
(DTypeSig false "unifyIndexRowSolved" (TyFun (TyCon "DynCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "unifyIndexRowSolved" ((PVar "dyn") (PVar "r1") (PVar "r2")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "rowTailIsJoin") (EVar "r1")) (EApp (EVar "rowTailIsJoin") (EVar "r2"))) (EApp (EApp (EVar "rowHasRigid") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "r1"))) (EApp (EApp (EVar "rowHasRigid") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "r2"))) (EApp (EApp (EApp (EApp (EVar "unifyJoinRows") (EVar "dyn")) (EVar "True")) (EVar "r1")) (EVar "r2")) (EApp (EApp (EApp (EVar "unifyIndexRowPlain") (EVar "dyn")) (EVar "r1")) (EVar "r2"))))
(DTypeSig false "unifyIndexRowPlain" (TyFun (TyCon "DynCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "unifyIndexRowPlain" ((PVar "dyn") (PCon "EffRow" (PVar "l1") (PCon "None")) (PCon "EffRow" (PVar "l2") (PCon "None"))) (EApp (EApp (EApp (EVar "indexRowEquate") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "l1")) (EVar "l2")))
(DFunDef false "unifyIndexRowPlain" ((PVar "dyn") (PCon "EffRow" (PVar "l1") (PCon "Some" (PVar "v1"))) (PCon "EffRow" (PVar "l2") (PCon "Some" (PVar "v2")))) (EIf (EBinOp "==" (EApp (EVar "effvarId") (EVar "v1")) (EApp (EVar "effvarId") (EVar "v2"))) (EApp (EApp (EApp (EVar "indexRowEquate") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "l1")) (EVar "l2")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "unifyIndexRowPlain" ((PVar "dyn") (PCon "EffRow" (PVar "l1") (PCon "Some" (PVar "v1"))) (PCon "EffRow" (PVar "l2") (PCon "None"))) (EApp (EApp (EApp (EApp (EVar "indexOpenClosed") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "l1")) (EVar "v1")) (EVar "l2")))
(DFunDef false "unifyIndexRowPlain" ((PVar "dyn") (PCon "EffRow" (PVar "l1") (PCon "None")) (PCon "EffRow" (PVar "l2") (PCon "Some" (PVar "v2")))) (EApp (EApp (EApp (EApp (EVar "indexOpenClosed") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "l2")) (EVar "v2")) (EVar "l1")))
(DFunDef false "unifyIndexRowPlain" ((PVar "dyn") (PVar "r1") (PVar "r2")) (EApp (EApp (EApp (EVar "unifyRowPlain") (EVar "dyn")) (EVar "r1")) (EVar "r2")))
(DTypeSig false "indexRowEquate" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "Unit")))))
(DFunDef false "indexRowEquate" ((PVar "mctx") (PVar "l1") (PVar "l2")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIndexAtomAuthorities") (EVar "mctx")) (EVar "l1")) (EVar "l2"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "indexRowEqCheck") (EVar "mctx")) (EApp (EApp (EVar "labelsMissing") (EVar "l1")) (EVar "l2"))) (EApp (EApp (EVar "labelsMissing") (EVar "l2")) (EVar "l1"))) (EVar "l1")) (EVar "l2")))))
(DTypeSig false "indexOpenClosed" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "Unit"))))))
(DFunDef false "indexOpenClosed" ((PVar "mctx") (PVar "lOpen") (PVar "v") (PVar "lClosed")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "effectLeakCheck") (EVar "mctx")) (EApp (EApp (EApp (EVar "indexAtomsCovered") (EVar "mctx")) (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "lOpen")) (EVar "lClosed"))) (EVar "lClosed"))) (EVar "lClosed"))) (DoExpr (EApp (EApp (EApp (EVar "bindRow") (EVar "mctx")) (EVar "v")) (EApp (EApp (EVar "EffRow") (EApp (EApp (EVar "atomsDiff") (EVar "lClosed")) (EVar "lOpen"))) (EVar "None"))))))
(DTypeSig false "indexAtomsCovered" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))))
(DFunDef false "indexAtomsCovered" ((PVar "mctx") (PVar "xs0") (PVar "bound")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "x") (PVar "rest"))) (EMatch (EApp (EApp (EVar "findAtom") (EApp (EVar "atomKey") (EVar "x"))) (EVar "bound")) (arm (PCon "Some" (PVar "y")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "wantIndexHalf") (EVar "mctx")) (EApp (EVar "Some") (EApp (EVar "atomKey") (EVar "x")))) (EVar "True")) (EApp (EVar "atomAuth") (EVar "x"))) (EApp (EVar "atomAuth") (EVar "y")))) (DoExpr (EApp (EVar "go") (EVar "rest"))))) (arm (PCon "None") () (EBinOp "::" (EVar "x") (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "labelsMissing" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom")))))
(DFunDef false "labelsMissing" ((PVar "l1") (PVar "l2")) (EApp (EApp (EVar "filterList") (ELam ((PVar "x")) (EApp (EVar "isNone") (EApp (EApp (EVar "findAtom") (EApp (EVar "atomKey") (EVar "x"))) (EVar "l2"))))) (EVar "l1")))
(DTypeSig false "indexRowEqCheck" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "Unit")))))))
(DFunDef false "indexRowEqCheck" ((PVar "_mctx") (PList) (PList) PWild PWild) (ELit LUnit))
(DFunDef false "indexRowEqCheck" ((PVar "mctx") PWild PWild (PVar "l1") (PVar "l2")) (EBlock (DoLet false false (PVar "here") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorBehind") (EVar "mctx")) (EVar "TEffectIndexMismatch")) (EVar "None")) (EApp (EApp (EApp (EVar "indexRowMismatchMsg") (EVar "here")) (EVar "l1")) (EVar "l2"))) (ELit (LString ""))) (EApp (EApp (EVar "TcRowsDiffer") (EApp (EVar "rowEntries") (EVar "l1"))) (EApp (EVar "rowEntries") (EVar "l2")))))))
(DTypeSig false "effectLeakCheck" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "Unit")))))
(DFunDef false "effectLeakCheck" ((PVar "mctx") (PVar "escaping") (PVar "bound")) (EApp (EApp (EApp (EApp (EVar "effectLeakIn") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value")) (EVar "escaping")) (EVar "bound")))
(DTypeSig true "effectLeakIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "Unit"))))))
(DFunDef false "effectLeakIn" ((PVar "_mctx") (PVar "_fn") (PList) (PVar "_bound")) (ELit LUnit))
(DFunDef false "effectLeakIn" ((PVar "mctx") (PVar "fn") (PVar "escaping") (PVar "bound")) (EApp (EApp (EApp (EApp (EVar "reportRowLeak") (EVar "mctx")) (EVar "bound")) (EVar "escaping")) (EApp (EApp (EApp (EVar "wholeLabelCause") (EVar "mctx")) (EVar "fn")) (EVar "escaping"))))
(DTypeSig true "reportRowLeak" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "reportRowLeak" ((PVar "mctx") (PVar "bound") (PVar "escaping") (PVar "help")) (EBlock (DoLet false false (PVar "leak") (EApp (EApp (EApp (EVar "rowLeak") (EVar "mctx")) (EVar "bound")) (EVar "escaping"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorBehind") (EVar "mctx")) (EVar "TEffectLeak")) (EVar "None")) (EApp (EVar "rowLeakMsg") (EVar "leak"))) (EVar "help")) (EApp (EVar "TcRowLeak") (EVar "leak"))))))
(DTypeSig false "closedRowEqCheck" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "Unit")))))
(DFunDef false "closedRowEqCheck" ((PVar "dyn") (PVar "l1") (PVar "l2")) (EMatch (ETuple (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EVar "l1")) (EVar "l2")) (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EVar "l2")) (EVar "l1"))) (arm (PTuple (PList) (PList)) () (ELit LUnit)) (arm PWild ((GBool (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEmptyL") (EApp (EApp (EVar "labelsMissing") (EVar "l1")) (EVar "l2"))) (EApp (EVar "isEmptyL") (EApp (EApp (EVar "labelsMissing") (EVar "l2")) (EVar "l1")))) (EApp (EApp (EVar "anyList") (EApp (EVar "hasOpenAuthority") (EFieldAccess (EVar "dyn") "dcModule"))) (EBinOp "++" (EVar "l1") (EVar "l2")))))) (EApp (EApp (EApp (EVar "unifyIndexAtomAuthorities") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "l1")) (EVar "l2"))) (arm PWild () (EBlock (DoLet false false (PVar "here") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "currentModuleRef") "value")) (DoExpr (EIf (EFieldAccess (EVar "dyn") "dcNonCovariant") (EApp (EApp (EApp (EVar "pushTypeError") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "TEffectParamVariance")) (EApp (EApp (EApp (EVar "paramVarianceMismatchMsg") (EVar "here")) (EVar "l1")) (EVar "l2"))) (EApp (EApp (EApp (EVar "pushTypeError") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "TEffectLeak")) (EApp (EApp (EApp (EVar "closedRowMismatchMsg") (EVar "here")) (EVar "l1")) (EVar "l2")))))))))
(DTypeSig false "hasOpenAuthority" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Atom") (TyCon "Bool"))))
(DFunDef false "hasOpenAuthority" ((PVar "mctx") (PVar "atom")) (EApp (EApp (EVar "anyList") (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EApp (EVar "flexibleAuthvar") (EVar "mctx")) (EVar "cell")) (EApp (EVar "not") (EApp (EVar "isClosedLevel") (EApp (EVar "authvarLevel") (EVar "cell"))))))) (EApp (EVar "authVars") (EApp (EVar "atomAuth") (EVar "atom")))))
(DTypeSig false "rowLeak" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "RowLeak")))))
(DFunDef false "rowLeak" ((PVar "mctx") (PVar "bound") (PVar "extras")) (EBlock (DoLet false false (PVar "gctx") (EFieldAccess (EVar "mctx") "mcGraph")) (DoLet false false (PVar "here") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (DoLet false false (PVar "entries") (EIf (EApp (EVar "ioJoinIsNarrowed") (EVar "gctx")) (EVar "rowEntriesListed") (EVar "rowEntries"))) (DoExpr (ERecordCreate "RowLeak" ((fa "rlPerformed" (EApp (EVar "entries") (EApp (EVar "atomsAsWritten") (EVar "extras")))) (fa "rlAllowed" (EApp (EVar "entries") (EVar "bound"))) (fa "rlWhy" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "ioJoinClause") (EVar "gctx")) (EVar "bound")) (EVar "extras")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EApp (EVar "sharedLabelClause") (EVar "here")) (ELit (LString "performed one"))) (EVar "extras")) (ELit (LString "allowed one"))) (EVar "bound")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "pathRefusalClause") (EVar "extras")) (EVar "bound")))) (ELit (LString "")))))))))
(DTypeSig false "ioJoinClause" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))))
(DFunDef false "ioJoinClause" ((PVar "gctx") (PVar "bound") (PVar "extras")) (EBlock (DoLet false false (PVar "join") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcIoJoin")) (DoLet false false (PVar "holdsJoin") (EIf (EApp (EVar "isEmptyL") (EVar "join")) (EApp (EVar "isEmptyL") (EVar "bound")) (EApp (EVar "isEmptyL") (EApp (EApp (EVar "atomsDiff") (EVar "join")) (EBinOp "++" (EVar "bound") (EVar "extras")))))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "ioJoinIsNarrowed") (EVar "gctx")) (EVar "holdsJoin")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; `IO` on `")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcIoJoinProfile"))) (ELit (LString "` is <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "join")))) (ELit (LString ">"))) (ELit (LString ""))))))
(DTypeSig false "ioJoinIsNarrowed" (TyFun (TyCon "GraphCtx") (TyCon "Bool")))
(DFunDef false "ioJoinIsNarrowed" ((PVar "gctx")) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EVar "map") (EApp (EVar "atomOfLabel") (EFieldAccess (EFieldAccess (EVar "gctx") "effectDomains") "value"))) (EVar "hostLabels"))) (DoExpr (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcIoJoinProfile") (ELit (LString ""))) (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "atomsDiff") (EVar "full")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcIoJoin")))))))
(DTypeSig true "rowInto" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit"))))))
(DFunDef false "rowInto" ((PVar "dyn") (PVar "pos") (PVar "er") (PVar "ar")) (EIf (EApp (EVar "EffectSolver.hasSummaryScope") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "effectSummaries")) (EIf (EVar "pos") (EApp (EApp (EApp (EApp (EVar "deferEffectRelation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "False")) (EVar "ar")) (EVar "er")) (EApp (EApp (EApp (EApp (EVar "deferEffectRelation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "False")) (EVar "er")) (EVar "ar"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "rowInto" ((PVar "dyn") (PCon "True") (PCon "EffRow" (PVar "le") (PCon "None")) (PCon "EffRow" (PVar "la") (PCon "None"))) (EApp (EApp (EApp (EVar "effectLeakCheck") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EVar "la")) (EVar "le"))) (EVar "le")))
(DFunDef false "rowInto" ((PVar "dyn") (PCon "False") (PCon "EffRow" (PVar "le") (PCon "None")) (PCon "EffRow" (PVar "la") (PCon "None"))) (EApp (EApp (EApp (EApp (EVar "contraRowCheck") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EVar "le")) (EVar "la"))) (EVar "le")) (EVar "la")))
(DFunDef false "rowInto" ((PVar "dyn") (PCon "True") (PAs "er" (PCon "EffRow" (PVar "le") PWild)) (PAs "ar" (PCon "EffRow" (PVar "la") (PCon "None")))) (EIf (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EVar "la")) (EVar "le"))) (ELit LUnit) (EApp (EApp (EApp (EVar "unifyRowN") (EVar "dyn")) (EVar "er")) (EVar "ar"))))
(DFunDef false "rowInto" ((PVar "dyn") (PCon "False") (PAs "er" (PCon "EffRow" (PVar "le") (PCon "None"))) (PAs "ar" (PCon "EffRow" (PVar "la") PWild))) (EIf (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EVar "le")) (EVar "la"))) (ELit LUnit) (EApp (EApp (EApp (EVar "unifyRowN") (EVar "dyn")) (EVar "er")) (EVar "ar"))))
(DFunDef false "rowInto" ((PVar "dyn") PWild (PVar "er") (PVar "ar")) (EApp (EApp (EApp (EVar "unifyRowN") (EVar "dyn")) (EVar "er")) (EVar "ar")))
(DTypeSig false "contraRowCheck" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "Unit"))))))
(DFunDef false "contraRowCheck" ((PVar "_mctx") (PList) PWild PWild) (ELit LUnit))
(DFunDef false "contraRowCheck" ((PVar "mctx") (PVar "extras") (PVar "le") (PVar "la")) (EBlock (DoLet false false (PVar "here") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TEffectLeak")) (EApp (EApp (EApp (EApp (EVar "contraRowMsg") (EVar "here")) (EVar "le")) (EVar "la")) (EVar "extras"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "closedJoinMismatchMsg" false) (mem "closedRowMismatchMsg" false) (mem "contraRowMsg" false) (mem "indexRowMismatchMsg" false) (mem "joinMismatchMsg" false) (mem "paramVarianceMismatchMsg" false) (mem "pathRefusalClause" false) (mem "renderFlatRow" false) (mem "rowLeakMsg" false) (mem "sharedLabelClause" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DynCtx" true) (mem "GraphCtx" false) (mem "PinWatch" true) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "publish") ((mem "Behind" true) (mem "RowLeak" true))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "noteTypeErrorDetected" false) (mem "pushTypeError" false) (mem "pushTypeErrorBehind" false))))
(DUse false (UseGroup ("types" "tc_recording") ((mem "deferEffectRelation" false) (mem "recordAbsorptions" false))))
(DUse false (UseGroup ("types" "tc_whole_labels") ((mem "wholeLabelCause" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "matchEqRow" false) (mem "authCellsIn" false) (mem "effectCells" false) (mem "cellIdSet" false) (mem "effvarLevel" false) (mem "minLevelOf" false) (mem "rowOfMembers" false))))
(DUse false (UseGroup ("types" "tc_unify_authority") ((mem "equateAuthorities" false) (mem "unifyIndexAt" false) (mem "flexibleIndex" false) (mem "substituteIndex" false) (mem "flexibleAuthvar" false) (mem "wantIndexHalf" false))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "isRigidCell" false) (mem "freshEffvarAt" false) (mem "lowerRowLevels" false) (mem "reportClosedVariable" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "Authvar" true) (mem "isClosedLevel" false) (mem "authJoinAll" false) (mem "authNorm" false) (mem "authSub" false) (mem "authvarId" false) (mem "authvarLevel" false) (mem "authVars" false) (mem "linkAuthvar" false) (mem "authElements" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "atomsAsWritten" false) (mem "Atom" true) (mem "EffLabel" true) (mem "EffRow" true) (mem "Effvar" true) (mem "atomAuth" false) (mem "atomKey" false) (mem "atomsDiff" false) (mem "atomsUnion" false) (mem "effrowNorm" false) (mem "effvarId" false) (mem "findAtom" false) (mem "isJoinCell" false) (mem "linkRow" false) (mem "renderAtoms" false) (mem "rowEntries" false) (mem "rowEntriesListed" false) (mem "rowFlat" false) (mem "rowHasSummary" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "eachIndexPair" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "minI" false))))
(DUse false (UseGroup ("types" "effect_param_decode") ((mem "atomOfLabel" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "hostLabels" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "partition" false) (mem "somes" false) (mem "zip" false))))
(DUse false (UseAlias ("types" "effect_solver") "EffectSolver"))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "atomsEscape" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))))
(DFunDef false "atomsEscape" (PWild (PVar "a") (PVar "b")) (EApp (EApp (EVar "atomsDiff") (EVar "a")) (EVar "b")))
(DTypeSig true "unifyRow" (TyFun (TyCon "DynCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "unifyRow" ((PVar "dyn") (PVar "r1") (PVar "r2")) (EApp (EApp (EApp (EVar "unifyRowN") (EVar "dyn")) (EApp (EVar "effrowNorm") (EVar "r1"))) (EApp (EVar "effrowNorm") (EVar "r2"))))
(DTypeSig false "unifyRowN" (TyFun (TyCon "DynCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "unifyRowN" ((PVar "dyn") (PVar "r1") (PVar "r2")) (EIf (EBinOp "||" (EApp (EVar "rowHasSummary") (EVar "r1")) (EApp (EVar "rowHasSummary") (EVar "r2"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "deferEffectRelation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "False")) (EVar "r1")) (EVar "r2"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "deferEffectRelation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "False")) (EVar "r2")) (EVar "r1")))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "rowTailIsJoin") (EVar "r1")) (EApp (EVar "rowTailIsJoin") (EVar "r2"))) (EApp (EApp (EVar "rowHasRigid") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "r1"))) (EApp (EApp (EVar "rowHasRigid") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "r2"))) (EApp (EApp (EApp (EApp (EVar "unifyJoinRows") (EVar "dyn")) (EVar "False")) (EVar "r1")) (EVar "r2")) (EApp (EApp (EApp (EVar "unifyRowPlain") (EVar "dyn")) (EVar "r1")) (EVar "r2")))))
(DTypeSig false "rowHasRigid" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffRow") (TyCon "Bool"))))
(DFunDef false "rowHasRigid" ((PVar "mctx") (PVar "row")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "Map.isEmpty") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidEffvarsRef") "value"))) (EApp (EApp (EVar "anyList") (EApp (EVar "isRigidCell") (EVar "mctx"))) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EVar "row"))))))
(DTypeSig false "rowTailIsJoin" (TyFun (TyCon "EffRow") (TyCon "Bool")))
(DFunDef false "rowTailIsJoin" ((PCon "EffRow" PWild (PCon "Some" (PVar "c")))) (EApp (EVar "isJoinCell") (EVar "c")))
(DFunDef false "rowTailIsJoin" ((PCon "EffRow" PWild (PCon "None"))) (EVar "False"))
(DTypeSig false "unifyJoinRows" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit"))))))
(DFunDef false "unifyJoinRows" ((PVar "dyn") (PVar "isIndex") (PVar "r1") (PVar "r2")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "dyn") "dcModule")) (DoLet false false (PVar "fa") (EApp (EVar "rowFlat") (EVar "r1"))) (DoLet false false (PVar "fb") (EApp (EVar "rowFlat") (EVar "r2"))) (DoLet false false (PVar "a") (EApp (EApp (EApp (EVar "rowRest") (EVar "mctx")) (EVar "fa")) (EVar "fb"))) (DoLet false false (PVar "b") (EApp (EApp (EApp (EVar "rowRest") (EVar "mctx")) (EVar "fb")) (EVar "fa"))) (DoLet false false (PVar "idsB") (EApp (EVar "cellIdSet") (EApp (EVar "snd") (EVar "fb")))) (DoLet false false (PVar "shared") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EBinOp "&&" (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "c"))) (EVar "idsB")) (EApp (EVar "not") (EApp (EApp (EVar "isRigidCell") (EVar "mctx")) (EVar "c")))))) (EApp (EVar "snd") (EVar "fa")))) (DoLet false false (PVar "isFixed") (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEmptyL") (EFieldAccess (EVar "a") "rrFlexible")) (EApp (EVar "isEmptyL") (EFieldAccess (EVar "b") "rrFlexible"))) (EApp (EVar "isEmptyL") (EVar "shared")))) (DoExpr (EIf (EBinOp "&&" (EVar "isIndex") (EVar "isFixed")) (EApp (EApp (EApp (EVar "unifyIndexAtomAuthorities") (EVar "mctx")) (EApp (EVar "fst") (EVar "fa"))) (EApp (EVar "fst") (EVar "fb"))) (ELit LUnit))) (DoLet false false (PVar "dA") (EApp (EApp (EVar "atomsDiff") (EApp (EVar "fst") (EVar "fa"))) (EApp (EVar "fst") (EVar "fb")))) (DoLet false false (PVar "dB") (EApp (EApp (EVar "atomsDiff") (EApp (EVar "fst") (EVar "fb"))) (EApp (EVar "fst") (EVar "fa")))) (DoExpr (EIf (EApp (EVar "not") (EBinOp "&&" (EVar "isFixed") (EApp (EApp (EApp (EVar "fixesHeadRow") (EVar "dyn")) (ETuple (EVar "dA") (EFieldAccess (EVar "a") "rrRigid"))) (ETuple (EVar "dB") (EFieldAccess (EVar "b") "rrRigid"))))) (EBlock (DoLet false true (PVar "isUnabsorbed") (ELam ((PVar "rest")) (ELam ((PVar "atoms")) (ELam ((PVar "other")) (EBinOp "&&" (EApp (EVar "isEmptyL") (EFieldAccess (EVar "other") "rrFlexible")) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "rest") "rrRigid")) (EApp (EVar "isNonEmptyL") (EVar "atoms")))))))) (DoLet false false (PVar "bindsShared") (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "shared")) (EBinOp "||" (EApp (EApp (EApp (EVar "isUnabsorbed") (EVar "a")) (EVar "dA")) (EVar "b")) (EApp (EApp (EApp (EVar "isUnabsorbed") (EVar "b")) (EVar "dB")) (EVar "a"))))) (DoLet false false (PVar "tails") (EIf (EBinOp "||" (EVar "bindsShared") (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "a") "rrFlexible")) (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "b") "rrFlexible")))) (EListLit (EApp (EApp (EVar "freshEffvarAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EVar "minLevelOf") (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "a") "rrFlexible") (EFieldAccess (EVar "b") "rrFlexible")) (EVar "shared"))))) (EListLit))) (DoExpr (EIf (EApp (EVar "not") (EVar "bindsShared")) (EBlock (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "a") "rrRigid")) (EApp (EVar "isEmptyL") (EFieldAccess (EVar "b") "rrFlexible"))) (EApp (EApp (EApp (EApp (EVar "joinMismatch") (EVar "mctx")) (EVar "isIndex")) (EVar "fa")) (EVar "fb")) (ELit LUnit))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "b") "rrRigid")) (EApp (EVar "isEmptyL") (EFieldAccess (EVar "a") "rrFlexible"))) (EApp (EApp (EApp (EApp (EVar "joinMismatch") (EVar "mctx")) (EVar "isIndex")) (EVar "fa")) (EVar "fb")) (ELit LUnit))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "dA")) (EApp (EVar "isEmptyL") (EFieldAccess (EVar "b") "rrFlexible"))) (EApp (EApp (EApp (EApp (EApp (EVar "joinSideCheck") (EVar "mctx")) (EVar "isIndex")) (EVar "dA")) (EApp (EVar "fst") (EVar "fa"))) (EApp (EVar "fst") (EVar "fb"))) (ELit LUnit))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "dB")) (EApp (EVar "isEmptyL") (EFieldAccess (EVar "a") "rrFlexible"))) (EApp (EApp (EApp (EApp (EApp (EVar "joinSideCheck") (EVar "mctx")) (EVar "isIndex")) (EVar "dB")) (EApp (EVar "fst") (EVar "fb"))) (EApp (EVar "fst") (EVar "fa"))) (ELit LUnit)))) (ELit LUnit))) (DoLet false true (PVar "rowOf") (ELam ((PVar "atoms")) (ELam ((PVar "cells")) (EApp (EApp (EApp (EVar "rowOfMembers") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "atoms")) (EBinOp "++" (EVar "tails") (EVar "cells")))))) (DoExpr (EApp (EApp (EApp (EVar "bindEach") (EVar "mctx")) (EFieldAccess (EVar "a") "rrFlexible")) (EApp (EApp (EVar "rowOf") (EVar "dB")) (EFieldAccess (EVar "b") "rrRigid")))) (DoExpr (EApp (EApp (EApp (EVar "bindEach") (EVar "mctx")) (EFieldAccess (EVar "b") "rrFlexible")) (EApp (EApp (EVar "rowOf") (EVar "dA")) (EFieldAccess (EVar "a") "rrRigid")))) (DoExpr (EIf (EVar "bindsShared") (EApp (EApp (EApp (EVar "bindEach") (EVar "mctx")) (EVar "shared")) (EApp (EApp (EVar "rowOf") (EApp (EApp (EVar "atomsUnion") (EVar "dA")) (EVar "dB"))) (EBinOp "++" (EFieldAccess (EVar "a") "rrRigid") (EFieldAccess (EVar "b") "rrRigid")))) (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "tail")) (EApp (EApp (EApp (EVar "recordAbsorptions") (EVar "mctx")) (EBinOp "++" (EVar "dA") (EVar "dB"))) (EVar "tail")))) (EVar "tails")))) (ELit LUnit)))))
(DData Private "RowRest" () ((variant "RowRest" (ConNamed (field "rrRigid" (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (field "rrFlexible" (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))))))) ())
(DTypeSig false "rowRest" (TyFun (TyCon "ModuleCtx") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyCon "RowRest")))))
(DFunDef false "rowRest" ((PVar "mctx") (PTuple PWild (PVar "cells")) (PTuple PWild (PVar "others"))) (EBlock (DoLet false false (PVar "known") (EApp (EVar "cellIdSet") (EVar "others"))) (DoLet false false (PTuple (PVar "rigid") (PVar "flexible")) (EApp (EApp (EVar "partition") (EApp (EVar "isRigidCell") (EVar "mctx"))) (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "c"))) (EVar "known"))))) (EVar "cells")))) (DoExpr (ERecordCreate "RowRest" ((fa "rrRigid" (EVar "rigid")) (fa "rrFlexible" (EVar "flexible")))))))
(DTypeSig false "fixesHeadRow" (TyFun (TyCon "DynCtx") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyCon "Bool")))))
(DFunDef false "fixesHeadRow" ((PVar "dyn") (PVar "a") (PVar "b")) (EMatch (EFieldAccess (EVar "dyn") "dcPins") (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "watch")) () (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "fixesRowOf") (EVar "dyn")) (EVar "watch")) (EVar "a")) (EVar "b")) (EApp (EApp (EApp (EApp (EVar "fixesRowOf") (EVar "dyn")) (EVar "watch")) (EVar "b")) (EVar "a"))))))
(DTypeSig false "fixesRowOf" (TyFun (TyCon "DynCtx") (TyFun (TyCon "PinWatch") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyCon "Bool"))))))
(DFunDef false "fixesRowOf" ((PVar "dyn") (PVar "watch") (PTuple (PList) (PList (PVar "cell"))) (PTuple (PVar "atoms") (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "<=" (EApp (EVar "listLen") (EVar "rest")) (ELit (LInt 1))) (EApp (EApp (EDictApp "all") (EBinOp "<<" (EVar "isSome") (EApp (EVar "headRowName") (EVar "watch")))) (EVar "rest"))) (EMatch (EApp (EApp (EVar "headRowName") (EVar "watch")) (EVar "cell")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "name")) () (EBlock (DoExpr (EApp (EApp (EVar "noteTypeErrorDetected") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "watch") "pwPins")) (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "watch") "pwPins") "value") (EListLit (ETuple (EVar "name") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc")))))) (DoExpr (EApp (EApp (EApp (EVar "bindRow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "cell")) (EApp (EApp (EVar "EffRow") (EVar "atoms")) (EApp (EVar "head") (EVar "rest"))))) (DoExpr (EVar "True"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "fixesRowOf" (PWild PWild PWild PWild) (EVar "False"))
(DTypeSig false "headRowName" (TyFun (TyCon "PinWatch") (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "headRowName" ((PVar "watch") (PVar "cell")) (EBlock (DoLet false true (PVar "isHere") (ELam ((PVar "bound")) (EMatch (EApp (EVar "rowFlat") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "bound")))) (arm (PTuple (PList) (PList (PVar "root"))) () (EBinOp "==" (EApp (EVar "effvarId") (EVar "root")) (EApp (EVar "effvarId") (EVar "cell")))) (arm PWild () (EVar "False"))))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EDictApp "find") (ELam ((PVar "named")) (EApp (EVar "isHere") (EApp (EVar "snd") (EVar "named"))))) (EFieldAccess (EVar "watch") "pwRows"))))))
(DTypeSig true "bindRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "bindRow" ((PVar "mctx") (PVar "cell") (PVar "row")) (EBlock (DoLet false false (PVar "level") (EApp (EVar "effvarLevel") (EVar "cell"))) (DoExpr (EIf (EApp (EVar "isClosedLevel") (EVar "level")) (EApp (EApp (EApp (EVar "reportClosedVariable") (EVar "mctx")) (EApp (EVar "effvarId") (EVar "cell"))) (EVar "None")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "lowerRowLevels") (EVar "mctx")) (EVar "level")) (EVar "row"))) (DoExpr (EApp (EApp (EVar "linkRow") (EVar "cell")) (EVar "row")))))
(DTypeSig false "bindEach" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "bindEach" ((PVar "mctx") (PVar "cells") (PVar "row")) (EApp (EApp (EDictApp "each") (ELam ((PVar "c")) (EApp (EApp (EApp (EVar "bindRow") (EVar "mctx")) (EVar "c")) (EVar "row")))) (EVar "cells")))
(DTypeSig false "joinSideCheck" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "Unit")))))))
(DFunDef false "joinSideCheck" ((PVar "mctx") (PCon "True") (PVar "dOpen") (PVar "lOpen") (PVar "lClosed")) (EApp (EApp (EApp (EApp (EApp (EVar "indexRowEqCheck") (EVar "mctx")) (EApp (EApp (EApp (EVar "indexAtomsCovered") (EVar "mctx")) (EVar "dOpen")) (EVar "lClosed"))) (EListLit)) (EVar "lOpen")) (EVar "lClosed")))
(DFunDef false "joinSideCheck" ((PVar "mctx") (PCon "False") PWild (PVar "lOpen") (PVar "lClosed")) (EApp (EApp (EApp (EVar "effectLeakCheck") (EVar "mctx")) (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "lOpen")) (EVar "lClosed"))) (EVar "lClosed")))
(DTypeSig false "joinMismatch" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyCon "Unit"))))))
(DFunDef false "joinMismatch" ((PVar "mctx") (PVar "isIndex") (PVar "fa") (PVar "fb")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "renderFlatRow") (EVar "fa"))) (DoLet false false (PVar "b") (EApp (EVar "renderFlatRow") (EVar "fb"))) (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EIf (EVar "isIndex") (EVar "TEffectIndexMismatch") (EVar "TEffectLeak"))) (EMatch (ETuple (EApp (EVar "snd") (EVar "fa")) (EApp (EVar "snd") (EVar "fb"))) (arm (PTuple PWild (PList)) () (EApp (EApp (EVar "closedJoinMismatchMsg") (EVar "a")) (EVar "b"))) (arm (PTuple (PList) PWild) () (EApp (EApp (EVar "closedJoinMismatchMsg") (EVar "b")) (EVar "a"))) (arm PWild () (EApp (EApp (EVar "joinMismatchMsg") (EVar "a")) (EVar "b"))))))))
(DTypeSig false "unifyRowPlain" (TyFun (TyCon "DynCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "unifyRowPlain" ((PVar "dyn") (PCon "EffRow" (PVar "l1") (PCon "Some" (PVar "v1"))) (PCon "EffRow" (PVar "l2") (PCon "Some" (PVar "v2")))) (EIf (EBinOp "==" (EApp (EVar "effvarId") (EVar "v1")) (EApp (EVar "effvarId") (EVar "v2"))) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EVar "atomsUnion") (EApp (EApp (EVar "atomsDiff") (EVar "l1")) (EVar "l2"))) (EApp (EApp (EVar "atomsDiff") (EVar "l2")) (EVar "l1")))) (DoExpr (EMatch (EVar "missing") (arm (PList) () (ELit LUnit)) (arm PWild () (EIf (EApp (EApp (EVar "isRigidCell") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "v1")) (EApp (EApp (EApp (EVar "pushTypeError") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "TEffectLaunder")) (EBinOp "++" (EBinOp "++" (ELit (LString "a caller-chosen effect row cannot be required to contain <")) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "missing")))) (ELit (LString ">; declare those effects as labels beside the row variable")))) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "freshEffvarAt") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EApp (EVar "effvarLevel") (EVar "v1")))) (DoExpr (EApp (EApp (EApp (EVar "bindRow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "v1")) (EApp (EApp (EVar "EffRow") (EVar "missing")) (EApp (EVar "Some") (EVar "next"))))) (DoExpr (EApp (EApp (EApp (EVar "recordAbsorptions") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "missing")) (EVar "next"))))))))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "v3") (EApp (EApp (EVar "freshEffvarAt") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EApp (EApp (EVar "minI") (EApp (EVar "effvarLevel") (EVar "v1"))) (EApp (EVar "effvarLevel") (EVar "v2"))))) (DoLet false false (PVar "d21") (EApp (EApp (EVar "atomsDiff") (EVar "l2")) (EVar "l1"))) (DoLet false false (PVar "d12") (EApp (EApp (EVar "atomsDiff") (EVar "l1")) (EVar "l2"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "isRigidCell") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "v1")) (EApp (EApp (EVar "isRigidCell") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "v2"))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "rigidEffvarsRef")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "effvarId") (EVar "v3"))) (ELit LUnit)) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "rigidEffvarsRef") "value"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "bindRow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "v1")) (EApp (EApp (EVar "EffRow") (EVar "d21")) (EApp (EVar "Some") (EVar "v3"))))) (DoExpr (EApp (EApp (EApp (EVar "bindRow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "v2")) (EApp (EApp (EVar "EffRow") (EVar "d12")) (EApp (EVar "Some") (EVar "v3"))))) (DoExpr (EApp (EApp (EApp (EVar "recordAbsorptions") (EFieldAccess (EVar "dyn") "dcModule")) (EBinOp "++" (EVar "d21") (EVar "d12"))) (EVar "v3")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "unifyRowPlain" ((PVar "dyn") (PCon "EffRow" (PVar "l1") (PCon "Some" (PVar "v1"))) (PCon "EffRow" (PVar "l2") (PCon "None"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "effectLeakCheck") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EVar "l1")) (EVar "l2"))) (EVar "l2"))) (DoExpr (EApp (EApp (EApp (EVar "bindRow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "v1")) (EApp (EApp (EVar "EffRow") (EApp (EApp (EVar "atomsDiff") (EVar "l2")) (EVar "l1"))) (EVar "None"))))))
(DFunDef false "unifyRowPlain" ((PVar "dyn") (PCon "EffRow" (PVar "l1") (PCon "None")) (PCon "EffRow" (PVar "l2") (PCon "Some" (PVar "v2")))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "effectLeakCheck") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EVar "l2")) (EVar "l1"))) (EVar "l1"))) (DoExpr (EApp (EApp (EApp (EVar "bindRow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "v2")) (EApp (EApp (EVar "EffRow") (EApp (EApp (EVar "atomsDiff") (EVar "l1")) (EVar "l2"))) (EVar "None"))))))
(DFunDef false "unifyRowPlain" ((PVar "dyn") (PCon "EffRow" (PVar "l1") (PCon "None")) (PCon "EffRow" (PVar "l2") (PCon "None"))) (EApp (EApp (EApp (EVar "closedRowEqCheck") (EVar "dyn")) (EVar "l1")) (EVar "l2")))
(DTypeSig true "unifyIndexRow" (TyFun (TyCon "DynCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "unifyIndexRow" ((PVar "dyn") (PVar "r1") (PVar "r2")) (EApp (EApp (EApp (EVar "unifyIndexRowN") (EVar "dyn")) (EApp (EVar "effrowNorm") (EVar "r1"))) (EApp (EVar "effrowNorm") (EVar "r2"))))
(DTypeSig true "equateIndices" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "equateIndices" ((PVar "dyn") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EApp (EVar "eachIndexPair") (EApp (EVar "equateRows") (EVar "dyn"))) (EApp (EVar "equateAuthorities") (EFieldAccess (EVar "dyn") "dcModule"))) (EVar "a")) (EVar "b")))
(DTypeSig true "equateHead" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))
(DFunDef false "equateHead" ((PVar "dyn") (PVar "heads") (PVar "args")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "effectCells") (EVar "t")) (EVar "acc")))) (EVar "IdMap.empty")) (EVar "heads"))) (DoLet false false (PVar "auths") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EVar "acc")))) (EVar "IdMap.empty")) (EVar "heads"))) (DoLet false true (PVar "ownsRow") (ELam ((PVar "c")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "c"))) (EVar "rows")))) (DoLet false true (PVar "ownsAuth") (ELam ((PVar "c")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "c"))) (EVar "auths")))) (DoLet false true (PVar "standRow") (ELam ((PVar "written")) (ELam ((PVar "goal")) (EMatch (EApp (EVar "rowFlat") (EVar "written")) (arm (PTuple (PList) (PList (PVar "cell"))) ((GBool (EApp (EVar "ownsRow") (EVar "cell")))) (EApp (EApp (EVar "linkRow") (EVar "cell")) (EVar "goal"))) (arm PWild () (ELit LUnit)))))) (DoLet false true (PVar "standAuth") (ELam ((PVar "written")) (ELam ((PVar "goal")) (EMatch (EApp (EVar "authNorm") (EVar "written")) (arm (PCon "AVar" (PVar "cell")) ((GBool (EApp (EVar "ownsAuth") (EVar "cell")))) (EApp (EApp (EVar "linkAuthvar") (EVar "cell")) (EVar "goal"))) (arm PWild () (ELit LUnit)))))) (DoLet false true (PVar "determined") (ELam ((PVar "authority")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "ownsAuth")) (EApp (EVar "authVars") (EVar "authority")))))) (DoLet false true (PVar "giveRow") (ELam ((PVar "written")) (ELam ((PVar "goal")) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "tails")) (EApp (EVar "rowFlat") (EVar "written"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "ownsRow")) (EVar "tails"))) (EApp (EApp (EVar "allList") (ELam ((PVar "a")) (EApp (EVar "determined") (EApp (EVar "atomAuth") (EVar "a"))))) (EVar "atoms"))) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "tails")) (EApp (EVar "isEmptyL") (EApp (EApp (EVar "atomsDiff") (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "goal")))) (EVar "atoms"))))) (EApp (EApp (EApp (EVar "equateRows") (EVar "dyn")) (EVar "goal")) (EVar "written")) (ELit LUnit))))))) (DoLet false true (PVar "giveAuth") (ELam ((PVar "written")) (ELam ((PVar "goal")) (EIf (EApp (EVar "determined") (EVar "written")) (EApp (EApp (EApp (EVar "equateAuthorities") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "goal")) (EVar "written")) (ELit LUnit))))) (DoLet false false (PVar "pairs") (EApp (EApp (EVar "zip") (EVar "heads")) (EVar "args"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "written") (PVar "goal"))) (EApp (EApp (EApp (EApp (EVar "eachIndexPair") (EVar "standRow")) (EVar "standAuth")) (EVar "written")) (EVar "goal")))) (EVar "pairs"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "written") (PVar "goal"))) (EApp (EApp (EApp (EApp (EVar "eachIndexPair") (EVar "giveRow")) (EVar "giveAuth")) (EVar "written")) (EVar "goal")))) (EVar "pairs")))))
(DTypeSig false "equateRows" (TyFun (TyCon "DynCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "equateRows" ((PVar "dyn") (PVar "r") (PVar "s")) (EBlock (DoLet false true (PVar "solvable") (ELam ((PVar "row")) (EApp (EApp (EVar "anyList") (ELam ((PVar "cell")) (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "isRigidCell") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "cell")) (EApp (EVar "isClosedLevel") (EApp (EVar "effvarLevel") (EVar "cell"))))))) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EVar "row")))))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "matchEqRow") (EVar "r")) (EVar "s"))) (EBinOp "||" (EApp (EVar "solvable") (EVar "r")) (EApp (EVar "solvable") (EVar "s")))) (EApp (EApp (EApp (EVar "unifyIndexRow") (EVar "dyn")) (EVar "r")) (EVar "s")) (ELit LUnit)))))
(DTypeSig false "unifyIndexAtomAuthorities" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "Unit")))))
(DFunDef false "unifyIndexAtomAuthorities" ((PVar "mctx") (PVar "a1") (PVar "a2")) (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "x")) (EMatch (EApp (EApp (EVar "findAtom") (EApp (EVar "atomKey") (EVar "x"))) (EVar "a2")) (arm (PCon "Some" (PVar "y")) () (EApp (EApp (EApp (EApp (EVar "unifyIndexAt") (EVar "mctx")) (EApp (EVar "Some") (EApp (EVar "atomKey") (EVar "x")))) (EApp (EVar "atomAuth") (EVar "x"))) (EApp (EVar "atomAuth") (EVar "y")))) (arm (PCon "None") () (ELit LUnit))))) (ELit LUnit)) (EVar "a1")))
(DTypeSig false "unifyIndexRowN" (TyFun (TyCon "DynCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "unifyIndexRowN" ((PVar "dyn") (PVar "r1") (PVar "r2")) (EIf (EBinOp "||" (EApp (EVar "rowHasSummary") (EVar "r1")) (EApp (EVar "rowHasSummary") (EVar "r2"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "deferEffectRelation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "True")) (EVar "r1")) (EVar "r2"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "deferEffectRelation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "True")) (EVar "r2")) (EVar "r1")))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PTuple (PVar "left") (PVar "right")) (EApp (EApp (EApp (EVar "leaveSharedAtomsOpen") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "r1")) (EVar "r2"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIndexRowSolved") (EVar "dyn")) (EVar "left")) (EVar "right")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "leaveSharedAtomsOpen" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyTuple (TyCon "EffRow") (TyCon "EffRow"))))))
(DFunDef false "leaveSharedAtomsOpen" ((PVar "mctx") (PVar "r1") (PVar "r2")) (EBlock (DoLet false false (PTuple (PVar "atoms1") (PVar "cells1")) (EApp (EVar "rowFlat") (EVar "r1"))) (DoLet false false (PTuple (PVar "atoms2") (PVar "cells2")) (EApp (EVar "rowFlat") (EVar "r2"))) (DoLet false false (PVar "takesAtoms") (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "isRigidCell") (EVar "mctx")) (EVar "c")))))) (DoExpr (EMatch (ETuple (EApp (EVar "takesAtoms") (EVar "cells1")) (EApp (EVar "takesAtoms") (EVar "cells2"))) (arm (PTuple (PAs "tails" (PCons PWild PWild)) (PList)) () (EMatch (EApp (EApp (EApp (EVar "sharedAtomRests") (EVar "mctx")) (EVar "atoms1")) (EVar "atoms2")) (arm (PList) () (ETuple (EVar "r1") (EVar "r2"))) (arm (PVar "rests") () (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "splitTails") (EVar "mctx")) (EVar "tails")) (EApp (EVar "somes") (EVar "rests"))) (EVar "r1")) (EVar "r2")) (EVar "r2"))))) (arm (PTuple (PList) (PAs "tails" (PCons PWild PWild))) () (EMatch (EApp (EApp (EApp (EVar "sharedAtomRests") (EVar "mctx")) (EVar "atoms2")) (EVar "atoms1")) (arm (PList) () (ETuple (EVar "r1") (EVar "r2"))) (arm (PVar "rests") () (ETuple (EVar "r1") (EApp (EApp (EApp (EApp (EApp (EVar "splitTails") (EVar "mctx")) (EVar "tails")) (EApp (EVar "somes") (EVar "rests"))) (EVar "r2")) (EVar "r1")))))) (arm PWild () (ETuple (EVar "r1") (EVar "r2")))))))
(DTypeSig false "splitTails" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "EffRow")))))))
(DFunDef false "splitTails" ((PVar "mctx") (PVar "tails") (PVar "lacking") (PVar "open") (PVar "bound")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "row") (PVar "tail")) (EApp (EApp (EApp (EApp (EApp (EVar "splitTail") (EVar "mctx")) (EVar "tail")) (EVar "lacking")) (EVar "row")) (EVar "bound")))) (EVar "open")) (EApp (EApp (EVar "filterList") (EApp (EVar "EffectSolver.coversAnotherRow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries"))) (EVar "tails"))))
(DTypeSig false "splitTail" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "EffRow")))))))
(DFunDef false "splitTail" ((PVar "mctx") (PVar "tail") (PVar "lacking") (PVar "open") (PVar "bound")) (EBlock (DoLet false false (PVar "level") (EApp (EVar "effvarLevel") (EVar "tail"))) (DoLet false false (PVar "rest") (EApp (EApp (EVar "freshEffvarAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "level"))) (DoLet false false (PVar "slack") (EApp (EApp (EVar "freshEffvarAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "level"))) (DoExpr (EApp (EApp (EVar "EffectSolver.registerExistential") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "EffectSolver.registerExistential") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EVar "slack"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "deferEffectRelation") (EVar "mctx")) (EVar "False")) (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "slack")))) (EVar "bound"))) (DoLet false false (PTuple (PVar "atoms") (PVar "cells")) (EApp (EVar "rowFlat") (EVar "open"))) (DoLet false false (PVar "others") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EBinOp "/=" (EApp (EVar "effvarId") (EVar "c")) (EApp (EVar "effvarId") (EVar "tail"))))) (EVar "cells"))) (DoExpr (EApp (EApp (EApp (EVar "bindRow") (EVar "mctx")) (EVar "tail")) (EApp (EApp (EApp (EVar "rowOfMembers") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "lacking")) (EListLit (EVar "rest") (EVar "slack"))))) (DoExpr (EApp (EApp (EApp (EVar "rowOfMembers") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "atomsUnion") (EVar "atoms")) (EVar "lacking"))) (EBinOp "::" (EVar "rest") (EVar "others"))))))
(DTypeSig false "sharedAtomRests" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Atom")))))))
(DFunDef false "sharedAtomRests" ((PVar "mctx") (PVar "open") (PVar "bound")) (EIf (EApp (EVar "EffectSolver.hasSummaryScope") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EApp (EApp (EMethodRef "filterMap") (EApp (EApp (EVar "sharedAtomRest") (EVar "mctx")) (EVar "bound"))) (EVar "open")) (EListLit)))
(DTypeSig false "sharedAtomRest" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "Atom") (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Atom")))))))
(DFunDef false "sharedAtomRest" ((PVar "mctx") (PVar "bound") (PVar "x")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "findAtom") (EApp (EVar "atomKey") (EVar "x"))) (EVar "bound"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "Atom" (PVar "label") (PVar "authority")) () (ELet false (PVar "limit") (EApp (EVar "authNorm") (EVar "authority")) (ELet false (PVar "open") (EMatch (EApp (EVar "authNorm") (EApp (EVar "atomAuth") (EVar "x"))) (arm (PCon "AVar" (PVar "cell")) ((GBool (EApp (EApp (EApp (EVar "flexibleIndex") (EVar "mctx")) (EVar "cell")) (EVar "limit")))) (EApp (EVar "Some") (EVar "cell"))) (arm PWild () (EVar "None"))) (ELet false (PVar "held") (EMatch (EVar "open") (arm (PCon "Some" (PVar "cell")) () (EApp (EApp (EVar "reachedAuthority") (EVar "mctx")) (EVar "cell"))) (arm (PCon "None") () (EApp (EVar "atomAuth") (EVar "x")))) (ELet false (PTuple (PVar "shared") (PVar "lacking")) (EApp (EApp (EVar "partition") (ELam ((PVar "element")) (EApp (EApp (EVar "authSub") (EVar "element")) (EVar "held")))) (EApp (EVar "authElements") (EVar "limit"))) (ELet false (PVar "solution") (EApp (EVar "authJoinAll") (EVar "shared")) (ELet false (PVar "solved") (EMatch (EVar "open") (arm (PCon "Some" PWild) () (EApp (EApp (EVar "authSub") (EVar "held")) (EVar "solution"))) (arm (PCon "None") () (EVar "True"))) (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "shared")) (EApp (EVar "not") (EVar "solved"))) (EVar "None") (EBlock (DoExpr (EMatch (EVar "open") (arm (PCon "Some" (PVar "cell")) () (EApp (EApp (EApp (EVar "substituteIndex") (EVar "mctx")) (EVar "cell")) (EVar "solution"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EVar "atomHolding") (EVar "label")) (EVar "lacking")))))))))))))))))
(DTypeSig false "reachedAuthority" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Authority"))))
(DFunDef false "reachedAuthority" ((PVar "mctx") (PVar "start")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PVar "bound") (PVar "rest"))) (EMatch (EVar "bound") (arm (PCon "AVar" (PVar "cell")) ((GBool (EApp (EApp (EVar "flexibleAuthvar") (EVar "mctx")) (EVar "cell")))) (EIf (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "seen")) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")) (EBlock (DoLet false false (PVar "lowers") (EApp (EApp (EVar "EffectSolver.authorityLowers") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EVar "cell"))) (DoExpr (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "authvarId") (EVar "cell"))) (ELit LUnit)) (EVar "seen"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "authElements")) (EVar "lowers")) (EVar "rest"))))))) (arm PWild () (EBinOp "::" (EVar "bound") (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")))))))) (EApp (EVar "authJoinAll") (EApp (EApp (EVar "go") (EVar "IdMap.empty")) (EListLit (EApp (EVar "AVar") (EVar "start")))))))
(DTypeSig false "atomHolding" (TyFun (TyCon "EffLabel") (TyFun (TyApp (TyCon "List") (TyCon "Authority")) (TyApp (TyCon "Option") (TyCon "Atom")))))
(DFunDef false "atomHolding" (PWild (PList)) (EVar "None"))
(DFunDef false "atomHolding" ((PVar "label") (PVar "elements")) (EApp (EVar "Some") (EApp (EApp (EVar "Atom") (EVar "label")) (EApp (EVar "authJoinAll") (EVar "elements")))))
(DTypeSig false "unifyIndexRowSolved" (TyFun (TyCon "DynCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "unifyIndexRowSolved" ((PVar "dyn") (PVar "r1") (PVar "r2")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "rowTailIsJoin") (EVar "r1")) (EApp (EVar "rowTailIsJoin") (EVar "r2"))) (EApp (EApp (EVar "rowHasRigid") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "r1"))) (EApp (EApp (EVar "rowHasRigid") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "r2"))) (EApp (EApp (EApp (EApp (EVar "unifyJoinRows") (EVar "dyn")) (EVar "True")) (EVar "r1")) (EVar "r2")) (EApp (EApp (EApp (EVar "unifyIndexRowPlain") (EVar "dyn")) (EVar "r1")) (EVar "r2"))))
(DTypeSig false "unifyIndexRowPlain" (TyFun (TyCon "DynCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "unifyIndexRowPlain" ((PVar "dyn") (PCon "EffRow" (PVar "l1") (PCon "None")) (PCon "EffRow" (PVar "l2") (PCon "None"))) (EApp (EApp (EApp (EVar "indexRowEquate") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "l1")) (EVar "l2")))
(DFunDef false "unifyIndexRowPlain" ((PVar "dyn") (PCon "EffRow" (PVar "l1") (PCon "Some" (PVar "v1"))) (PCon "EffRow" (PVar "l2") (PCon "Some" (PVar "v2")))) (EIf (EBinOp "==" (EApp (EVar "effvarId") (EVar "v1")) (EApp (EVar "effvarId") (EVar "v2"))) (EApp (EApp (EApp (EVar "indexRowEquate") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "l1")) (EVar "l2")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "unifyIndexRowPlain" ((PVar "dyn") (PCon "EffRow" (PVar "l1") (PCon "Some" (PVar "v1"))) (PCon "EffRow" (PVar "l2") (PCon "None"))) (EApp (EApp (EApp (EApp (EVar "indexOpenClosed") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "l1")) (EVar "v1")) (EVar "l2")))
(DFunDef false "unifyIndexRowPlain" ((PVar "dyn") (PCon "EffRow" (PVar "l1") (PCon "None")) (PCon "EffRow" (PVar "l2") (PCon "Some" (PVar "v2")))) (EApp (EApp (EApp (EApp (EVar "indexOpenClosed") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "l2")) (EVar "v2")) (EVar "l1")))
(DFunDef false "unifyIndexRowPlain" ((PVar "dyn") (PVar "r1") (PVar "r2")) (EApp (EApp (EApp (EVar "unifyRowPlain") (EVar "dyn")) (EVar "r1")) (EVar "r2")))
(DTypeSig false "indexRowEquate" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "Unit")))))
(DFunDef false "indexRowEquate" ((PVar "mctx") (PVar "l1") (PVar "l2")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIndexAtomAuthorities") (EVar "mctx")) (EVar "l1")) (EVar "l2"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "indexRowEqCheck") (EVar "mctx")) (EApp (EApp (EVar "labelsMissing") (EVar "l1")) (EVar "l2"))) (EApp (EApp (EVar "labelsMissing") (EVar "l2")) (EVar "l1"))) (EVar "l1")) (EVar "l2")))))
(DTypeSig false "indexOpenClosed" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "Unit"))))))
(DFunDef false "indexOpenClosed" ((PVar "mctx") (PVar "lOpen") (PVar "v") (PVar "lClosed")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "effectLeakCheck") (EVar "mctx")) (EApp (EApp (EApp (EVar "indexAtomsCovered") (EVar "mctx")) (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "lOpen")) (EVar "lClosed"))) (EVar "lClosed"))) (EVar "lClosed"))) (DoExpr (EApp (EApp (EApp (EVar "bindRow") (EVar "mctx")) (EVar "v")) (EApp (EApp (EVar "EffRow") (EApp (EApp (EVar "atomsDiff") (EVar "lClosed")) (EVar "lOpen"))) (EVar "None"))))))
(DTypeSig false "indexAtomsCovered" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))))
(DFunDef false "indexAtomsCovered" ((PVar "mctx") (PVar "xs0") (PVar "bound")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "x") (PVar "rest"))) (EMatch (EApp (EApp (EVar "findAtom") (EApp (EVar "atomKey") (EVar "x"))) (EVar "bound")) (arm (PCon "Some" (PVar "y")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "wantIndexHalf") (EVar "mctx")) (EApp (EVar "Some") (EApp (EVar "atomKey") (EVar "x")))) (EVar "True")) (EApp (EVar "atomAuth") (EVar "x"))) (EApp (EVar "atomAuth") (EVar "y")))) (DoExpr (EApp (EVar "go") (EVar "rest"))))) (arm (PCon "None") () (EBinOp "::" (EVar "x") (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "labelsMissing" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom")))))
(DFunDef false "labelsMissing" ((PVar "l1") (PVar "l2")) (EApp (EApp (EVar "filterList") (ELam ((PVar "x")) (EApp (EVar "isNone") (EApp (EApp (EVar "findAtom") (EApp (EVar "atomKey") (EVar "x"))) (EVar "l2"))))) (EVar "l1")))
(DTypeSig false "indexRowEqCheck" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "Unit")))))))
(DFunDef false "indexRowEqCheck" ((PVar "_mctx") (PList) (PList) PWild PWild) (ELit LUnit))
(DFunDef false "indexRowEqCheck" ((PVar "mctx") PWild PWild (PVar "l1") (PVar "l2")) (EBlock (DoLet false false (PVar "here") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorBehind") (EVar "mctx")) (EVar "TEffectIndexMismatch")) (EVar "None")) (EApp (EApp (EApp (EVar "indexRowMismatchMsg") (EVar "here")) (EVar "l1")) (EVar "l2"))) (ELit (LString ""))) (EApp (EApp (EVar "TcRowsDiffer") (EApp (EVar "rowEntries") (EVar "l1"))) (EApp (EVar "rowEntries") (EVar "l2")))))))
(DTypeSig false "effectLeakCheck" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "Unit")))))
(DFunDef false "effectLeakCheck" ((PVar "mctx") (PVar "escaping") (PVar "bound")) (EApp (EApp (EApp (EApp (EVar "effectLeakIn") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value")) (EVar "escaping")) (EVar "bound")))
(DTypeSig true "effectLeakIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "Unit"))))))
(DFunDef false "effectLeakIn" ((PVar "_mctx") (PVar "_fn") (PList) (PVar "_bound")) (ELit LUnit))
(DFunDef false "effectLeakIn" ((PVar "mctx") (PVar "fn") (PVar "escaping") (PVar "bound")) (EApp (EApp (EApp (EApp (EVar "reportRowLeak") (EVar "mctx")) (EVar "bound")) (EVar "escaping")) (EApp (EApp (EApp (EVar "wholeLabelCause") (EVar "mctx")) (EVar "fn")) (EVar "escaping"))))
(DTypeSig true "reportRowLeak" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "reportRowLeak" ((PVar "mctx") (PVar "bound") (PVar "escaping") (PVar "help")) (EBlock (DoLet false false (PVar "leak") (EApp (EApp (EApp (EVar "rowLeak") (EVar "mctx")) (EVar "bound")) (EVar "escaping"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorBehind") (EVar "mctx")) (EVar "TEffectLeak")) (EVar "None")) (EApp (EVar "rowLeakMsg") (EVar "leak"))) (EVar "help")) (EApp (EVar "TcRowLeak") (EVar "leak"))))))
(DTypeSig false "closedRowEqCheck" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "Unit")))))
(DFunDef false "closedRowEqCheck" ((PVar "dyn") (PVar "l1") (PVar "l2")) (EMatch (ETuple (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EVar "l1")) (EVar "l2")) (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EVar "l2")) (EVar "l1"))) (arm (PTuple (PList) (PList)) () (ELit LUnit)) (arm PWild ((GBool (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEmptyL") (EApp (EApp (EVar "labelsMissing") (EVar "l1")) (EVar "l2"))) (EApp (EVar "isEmptyL") (EApp (EApp (EVar "labelsMissing") (EVar "l2")) (EVar "l1")))) (EApp (EApp (EVar "anyList") (EApp (EVar "hasOpenAuthority") (EFieldAccess (EVar "dyn") "dcModule"))) (EBinOp "++" (EVar "l1") (EVar "l2")))))) (EApp (EApp (EApp (EVar "unifyIndexAtomAuthorities") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "l1")) (EVar "l2"))) (arm PWild () (EBlock (DoLet false false (PVar "here") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "currentModuleRef") "value")) (DoExpr (EIf (EFieldAccess (EVar "dyn") "dcNonCovariant") (EApp (EApp (EApp (EVar "pushTypeError") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "TEffectParamVariance")) (EApp (EApp (EApp (EVar "paramVarianceMismatchMsg") (EVar "here")) (EVar "l1")) (EVar "l2"))) (EApp (EApp (EApp (EVar "pushTypeError") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "TEffectLeak")) (EApp (EApp (EApp (EVar "closedRowMismatchMsg") (EVar "here")) (EVar "l1")) (EVar "l2")))))))))
(DTypeSig false "hasOpenAuthority" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Atom") (TyCon "Bool"))))
(DFunDef false "hasOpenAuthority" ((PVar "mctx") (PVar "atom")) (EApp (EApp (EVar "anyList") (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EApp (EVar "flexibleAuthvar") (EVar "mctx")) (EVar "cell")) (EApp (EVar "not") (EApp (EVar "isClosedLevel") (EApp (EVar "authvarLevel") (EVar "cell"))))))) (EApp (EVar "authVars") (EApp (EVar "atomAuth") (EVar "atom")))))
(DTypeSig false "rowLeak" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "RowLeak")))))
(DFunDef false "rowLeak" ((PVar "mctx") (PVar "bound") (PVar "extras")) (EBlock (DoLet false false (PVar "gctx") (EFieldAccess (EVar "mctx") "mcGraph")) (DoLet false false (PVar "here") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (DoLet false false (PVar "entries") (EIf (EApp (EVar "ioJoinIsNarrowed") (EVar "gctx")) (EVar "rowEntriesListed") (EVar "rowEntries"))) (DoExpr (ERecordCreate "RowLeak" ((fa "rlPerformed" (EApp (EVar "entries") (EApp (EVar "atomsAsWritten") (EVar "extras")))) (fa "rlAllowed" (EApp (EVar "entries") (EVar "bound"))) (fa "rlWhy" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "ioJoinClause") (EVar "gctx")) (EVar "bound")) (EVar "extras")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EApp (EVar "sharedLabelClause") (EVar "here")) (ELit (LString "performed one"))) (EVar "extras")) (ELit (LString "allowed one"))) (EVar "bound")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "pathRefusalClause") (EVar "extras")) (EVar "bound")))) (ELit (LString "")))))))))
(DTypeSig false "ioJoinClause" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))))
(DFunDef false "ioJoinClause" ((PVar "gctx") (PVar "bound") (PVar "extras")) (EBlock (DoLet false false (PVar "join") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcIoJoin")) (DoLet false false (PVar "holdsJoin") (EIf (EApp (EVar "isEmptyL") (EVar "join")) (EApp (EVar "isEmptyL") (EVar "bound")) (EApp (EVar "isEmptyL") (EApp (EApp (EVar "atomsDiff") (EVar "join")) (EBinOp "++" (EVar "bound") (EVar "extras")))))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "ioJoinIsNarrowed") (EVar "gctx")) (EVar "holdsJoin")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; `IO` on `")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcIoJoinProfile"))) (ELit (LString "` is <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "join")))) (ELit (LString ">"))) (ELit (LString ""))))))
(DTypeSig false "ioJoinIsNarrowed" (TyFun (TyCon "GraphCtx") (TyCon "Bool")))
(DFunDef false "ioJoinIsNarrowed" ((PVar "gctx")) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EMethodRef "map") (EApp (EVar "atomOfLabel") (EFieldAccess (EFieldAccess (EVar "gctx") "effectDomains") "value"))) (EVar "hostLabels"))) (DoExpr (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcIoJoinProfile") (ELit (LString ""))) (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "atomsDiff") (EVar "full")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcIoJoin")))))))
(DTypeSig true "rowInto" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit"))))))
(DFunDef false "rowInto" ((PVar "dyn") (PVar "pos") (PVar "er") (PVar "ar")) (EIf (EApp (EVar "EffectSolver.hasSummaryScope") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "effectSummaries")) (EIf (EVar "pos") (EApp (EApp (EApp (EApp (EVar "deferEffectRelation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "False")) (EVar "ar")) (EVar "er")) (EApp (EApp (EApp (EApp (EVar "deferEffectRelation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "False")) (EVar "er")) (EVar "ar"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "rowInto" ((PVar "dyn") (PCon "True") (PCon "EffRow" (PVar "le") (PCon "None")) (PCon "EffRow" (PVar "la") (PCon "None"))) (EApp (EApp (EApp (EVar "effectLeakCheck") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EVar "la")) (EVar "le"))) (EVar "le")))
(DFunDef false "rowInto" ((PVar "dyn") (PCon "False") (PCon "EffRow" (PVar "le") (PCon "None")) (PCon "EffRow" (PVar "la") (PCon "None"))) (EApp (EApp (EApp (EApp (EVar "contraRowCheck") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EVar "le")) (EVar "la"))) (EVar "le")) (EVar "la")))
(DFunDef false "rowInto" ((PVar "dyn") (PCon "True") (PAs "er" (PCon "EffRow" (PVar "le") PWild)) (PAs "ar" (PCon "EffRow" (PVar "la") (PCon "None")))) (EIf (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EVar "la")) (EVar "le"))) (ELit LUnit) (EApp (EApp (EApp (EVar "unifyRowN") (EVar "dyn")) (EVar "er")) (EVar "ar"))))
(DFunDef false "rowInto" ((PVar "dyn") (PCon "False") (PAs "er" (PCon "EffRow" (PVar "le") (PCon "None"))) (PAs "ar" (PCon "EffRow" (PVar "la") PWild))) (EIf (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EVar "le")) (EVar "la"))) (ELit LUnit) (EApp (EApp (EApp (EVar "unifyRowN") (EVar "dyn")) (EVar "er")) (EVar "ar"))))
(DFunDef false "rowInto" ((PVar "dyn") PWild (PVar "er") (PVar "ar")) (EApp (EApp (EApp (EVar "unifyRowN") (EVar "dyn")) (EVar "er")) (EVar "ar")))
(DTypeSig false "contraRowCheck" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "Unit"))))))
(DFunDef false "contraRowCheck" ((PVar "_mctx") (PList) PWild PWild) (ELit LUnit))
(DFunDef false "contraRowCheck" ((PVar "mctx") (PVar "extras") (PVar "le") (PVar "la")) (EBlock (DoLet false false (PVar "here") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TEffectLeak")) (EApp (EApp (EApp (EApp (EVar "contraRowMsg") (EVar "here")) (EVar "le")) (EVar "la")) (EVar "extras"))))))
