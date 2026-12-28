# META
source_lines=4334
stages=DESUGAR,MARK
# SOURCE
-- tc_unify: fresh variables and levels (including level lowering, `lowerToCurrent`,
-- `lowerOwnedRoot`), unification over types, rows, joins, index rows and authority, the occurs
-- check, the mismatch action (`typeMismatch`, `poisonMismatchVars`, the do-block report
-- `recordDoMonadError`), generalization (with the defaulting it performs: sourceless authorities,
-- deferred pattern literals) and instantiation, with the call obligations, effects and value flows
-- that instantiation and directional unification record (`recordObl`, `recordOblAt`,
-- `recordSchemeCallObligations`, `performEffect`, `recordEffectSites`, `recordFileValueFlow`,
-- `captureScope`, `openScope`, `closeScope`, `obligationSiteHere`); and the messages of these
-- failures that need checker context (`authorityFailureMsg`, `effectLeakMsg`,
-- `constrainedApplicationHelp`).
-- Context-free message text is `tc_diag_text`'s.
--
-- Spec: HM-CORE section 3, section 4 (owed, #2555); EFFECTS section 2.4, section 5, section
-- 6.6-6.8.
--
-- Placement: declarations are placed by R1-R6 of the Phase 4 module table,
-- compiler/ARCHITECTURE-PLAYBOOK.md section 6.
-- Closure rule: this module may not import `types.typecheck`, nor any of `tc_decls_variance`,
-- `tc_decls_types`, `tc_decls`, `tc_foreign`, `tc_solve_givens`, `tc_solve_entail`, `tc_solve`,
-- `tc_solve_check`, `tc_shadow`, `tc_grants`, `tc_effects`, `tc_occurrence`, `tc_mark`,
-- `tc_groups`, `tc_pat`, `tc_infer_records`, `tc_infer`, `tc_elab`, `tc_global`, `tc_stamp`,
-- `tc_module`.

import support.diag_codes.{DiagCode(..)}
import types.tc_types.{
  qualRowsAt,
  WholeLabelRead(..),
  QualTable,
  AbsorptionEvent(..),
  CDeclared(..),
  CDeclaredPrefix(..),
  CSlot(..),
  ArgumentRead(..),
  DynCtx(..),
  HeldFieldRead(..),
  JoinContext(..),
  LitLocs(..),
  Kind(..),
  MethodInstantiationSubst(..),
  MethodTrackedInstantiation(..),
  ObligationSite(..),
  OblProjection(..),
  PendingJoin(..),
  Polarity(..),
  Predicate(..),
  PredicateSlotArgs(..),
  Provenance(..),
  UObligation(..),
  Windowed(..),
  DoCtx,
  dynFor,
  GraphCtx,
  PinWatch(..),
  ModuleCtx,
  PredicateSlot,
}
import types.tc_mono.{
  monoClosed,
  matchEqRow,
  locSpanKey,
  authCellsIn,
  effectCells,
  authRowCells,
  cellIdSet,
  containsI,
  dedupI,
  effectRoots,
  effvarLevel,
  hasHeadTycon,
  headTyconMono,
  isBareTyvarMono,
  isUnshaped,
  joinCellOf,
  litLocList,
  minLevelOf,
  monoHasPackedArrow,
  monoHasQualifier,
  monoIsApp,
  monoSpineDepth,
  monoUnboundIds,
  newEffvarId,
  qualifierAuthIds,
  rowOfMembers,
  rootIdOf,
  sameRootId,
  spineHead,
  spineHeadsClash,
  substAuth,
  substMono,
  substMonos,
  substOblArgs,
  substRow,
  tconBuiltin,
  tyAppSpine,
  tyvarId,
  xmodOblArgId,
}
import types.tc_state.{
  dynAtIfSome,
  wAll,
  wPush,
  currentScopeStore,
}
import types.tc_env.{appliedKinds, declTopFnNames, domainHasPatterns, tyTabKey}
import frontend.ast_walk.{firstExprLoc}
import types.tc_diag.{
  firstTupleCallHint, noteTypeErrorDetected, pushTypeError, pushTypeErrorAt,
  pushTypeErrorHelp, pushTypeErrorOnce, pushTypeErrorOncePerExpr,
  recordOncePerBindingAs, recordTypeError, typeScopeHere
}
import types.tc_diag_text.{
  authorityWholeLabelCause, authorityUnheldCause, locKey, authorityCoverMsg,
  authorityIndexMsg, authorityOrderMsg, authorityPathRefusal, orderRefusal,
  orderRefusalMsg, namePatternRefusal, namePatternRefusalMsg, refusalSubject,
  authorityTermTextIn, closedVariableMsg, existentialEscapeMsg,
  closedJoinMismatchMsg, closedRowMismatchMsg, constrainedApplicationText,
  contraRowMsg, deferRequiresMonadMsg, doRequiresMonadMsg, elselessIfHelp,
  appendsNumber, interpolateHelp, indexRowMismatchMsg, joinMismatchMsg,
  paramVarianceMismatchMsg, pathRefusalClause, pathRefusalText, patternIndexMsg,
  renderFlatRow, residualFailureMsg, mismatchSides, sameSpellingHint,
  sharedLabelClause, shapeMismatchHint, functionValueHint, typeMismatchMsg,
  starSpelling
}
import types.effect_domain.{PathRefusal(..), orderKey}
import types.effect_authority.{
  AuthBinder(..),
  Authority(..),
  Authvar(..),
  authConsts,
  authDomainTop,
  authHasVars,
  authIsPattern,
  authIsTop,
  closedLevel,
  isClosedLevel,
  scopeLevel,
  authJoinAll,
  authNorm,
  authOrder,
  authRetag,
  authSplit,
  authSub,
  authHolds,
  authTop,
  authOpenTextVars,
  authUnknownTextVars,
  authUnheldTexts,
  authvarDomain,
  authvarId,
  authvarIsPattern,
  authvarLevel,
  authvarBinder,
  authvarBound,
  renderQualifierWith,
  withoutBound,
  authvarName,
  plainBinder,
  authVars,
  linkAuthvar,
  markAuthvarPattern,
}
import types.effect_rows.{
  atomsAsWritten,
  Atom(..),
  EffLabel(..),
  EffRow(..),
  Effvar(..),
  atomAuth,
  atomKey,
  atomsDiff,
  atomsUnion,
  collectRows,
  effLabelName,
  effrowNorm,
  effvarId,
  findAtom,
  isJoinCell,
  linkRow,
  pureRow,
  renderAtoms,
  renderAtomsListed,
  rowFlat,
  rowHasSummary,
}
import types.repr.{
  noTypeNames,
  AuthResidual(..),
  Mono(..),
  Scheme(..),
  Tyvar(..),
  VecObl(..),
  eachIndexPair,
  normalize,
  ppAuthority,
  ppMono,
  tupleTagArity,
}
import frontend.ast.{
  Decl(..),
  EffAtomTy(..),
  authTermNames,
  binderDomainSurface,
  identOriginFold,
  EffParamTy(..),
  Ident(..),
  Loc(..),
  Ns(..),
  TabKey(..),
  Ty(..),
  TyConOrigin(..),
  UsePath(..),
  sameTyConHead,
  useMemberLocal,
  useMemberOrigin,
}
import types.registry.{HeadKey(..)}
import map.{Map}
import types.effect_domain.{Param(..)}
import types.evidence.{ScopeId(..)}
import types.publish.{
  ArgumentPlace(..), Behind(..), Clash(..), TcDiag(..), frozenClash
}
import types.effect_values.{
  ValueJoinOps(..),
  joinProduced,
  joinProducedEnvelope,
  resolveDeferredJoin,
}
import support.util.{
  allList,
  anyList,
  dedup,
  filterList,
  isEmptyL,
  isNonEmptyL,
  listLen,
  lookupAssoc,
  minI,
  orElseOpt,
  reverseL,
  splitOnChar,
  preludeModuleId,
}
import types.effect_param_decode.{atomOfLabel}
import types.solver_contract.{Instantiation(..), Wanted(..)}
import types.target_profile.{hostLabels}
import types.disposition.{MethodDisposition(..)}
import list.{head, drop, findMap, partition, replicate, somes, take, zip}
import support.ordmap.{omDelete, omHasKey, omInsert, omKeys, omLookup, omSize}
import types.invocation_basis.{paramPolaritiesByName}
import types.effect_infer.{recordEffect, typeAuthority}
import types.effect_solver as EffectSolver
import types.scopes as Scopes
import map as IdMap

-- escape-direction difference: inferred [a] not permitted by bound [b].
export
atomsEscape : GraphCtx -> List Atom -> List Atom -> List Atom
atomsEscape _ a b = atomsDiff a b

newTyvarId : GraphCtx -> Unit -> Int
newTyvarId gctx _ =
  let n = gctx.graphRun.tyvarCounter.value
  gctx.graphRun.tyvarCounter := n + 1
  n

export
freshVar : ModuleCtx -> Unit -> Mono
freshVar mctx _ =
  TVar
    (Ref (Unbound (newTyvarId mctx.mcGraph ()) mctx.mcCells.currentLevel.value))

export
freshEffvar : ModuleCtx -> Unit -> Ref Effvar
freshEffvar mctx _ =
  Ref (EUnbound (newEffvarId mctx.mcGraph ()) mctx.mcCells.currentLevel.value)

export
freshEffvarAt : GraphCtx -> Int -> Ref Effvar
freshEffvarAt gctx lvl = Ref (EUnbound (newEffvarId gctx ()) lvl)

-- An inference-created row is a local existential choice. Publication retains
-- it if it is still reachable from the inferred value; otherwise scope solving
-- may close it. Declaration variables use freshEffvar directly, not this path.
freshInferenceEffvar : ModuleCtx -> Unit -> Ref Effvar
freshInferenceEffvar mctx _ =
  let cell = freshEffvar mctx ()
  EffectSolver.registerExistential mctx.mcCells.effectSummaries cell
  cell

export
openRow : ModuleCtx -> Unit -> EffRow
openRow mctx _ = EffRow [] (Some (freshInferenceEffvar mctx ()))

export
enterLevel : ModuleCtx -> Unit -> Unit
enterLevel mctx _ =
  mctx.mcCells.currentLevel := mctx.mcCells.currentLevel.value + 1

export
exitLevel : ModuleCtx -> Unit -> Unit
exitLevel mctx _ =
  let outer = mctx.mcCells.currentLevel.value - 1
  settleFieldReadsWhere mctx (read =>
    heldReceiverKnown read || refReadClosing outer read)
  mctx.mcCells.currentLevel := mctx.mcCells.currentLevel.value - 1
  keepFieldReadsMonomorphic mctx
  keepIndexDiscardsMonomorphic mctx

-- #821: a rigid method effect variable (its cell id is in the current impl
-- body's rigid set) must never be identified with another tail; two such tails
-- meeting in an ambient row JOIN instead.
isRigidCell : ModuleCtx -> Ref Effvar -> Bool
isRigidCell mctx cell =
  IdMap.has (effvarId cell) mctx.mcCells.rigidEffvarsRef.value

-- Accumulation records what ran. It never solves the performed row's variables:
-- two independently effectful computations contribute their join, not equality.
export
performEffect : ModuleCtx -> Ref (List EffRow) -> EffRow -> Unit
performEffect mctx cur eff =
  recordEffectSites mctx eff
  recordEffect cur eff

-- Most performed rows carry no atom of their own: a pure call costs nothing
-- here, and a row that is one open tail is kept as it is, since the key is built
-- only for an atom that is present.  A row that is only a tail already solved
-- carries the atoms it was solved to, as `async.run`'s row does once its
-- argument has fixed it, and is followed.
recordEffectSites : ModuleCtx -> EffRow -> Unit
recordEffectSites _mctx (EffRow [] None) = ()
recordEffectSites mctx (eff@(EffRow [] (Some cell))) = match cell.value
  EUnbound _ _ => match mctx.mcLoc
    Some loc =>
      mctx.mcCells.openRowSites :=
        (mctx.mcCells.currentFn.value, eff, loc)
          :: mctx.mcCells.openRowSites.value
    None => ()
  _ => recordAtomSites mctx eff
recordEffectSites mctx eff = recordAtomSites mctx eff

recordAtomSites : ModuleCtx -> EffRow -> Unit
recordAtomSites mctx eff =
  fold
    (_ atom =>
      let key = effectSiteKey mctx.mcCells.currentFn.value (atomKey atom)
      let sites = optionOr [] (omLookup key mctx.mcCells.effectSitesRef.value)
      mctx.mcCells.effectSitesRef :=
        omInsert
          key
          ((atomAuth atom, mctx.mcLoc) :: sites)
          mctx.mcCells.effectSitesRef.value)
    ()
    (fst (rowFlat eff))

export
effectSiteKey : String -> String -> String
effectSiteKey fn label = "\{fn}\t\{label}"

obligationSiteHere : ModuleCtx -> Bool -> ObligationSite
obligationSiteHere mctx covering = ObligationSite {
  osLoc = mctx.mcLoc,
  osBody = mctx.mcJudged,
  osFn = mctx.mcCells.currentFn.value,
  osCovering = covering,
}

deferEffectRelation : ModuleCtx -> Bool -> EffRow -> EffRow -> Unit
deferEffectRelation mctx exact lower upper =
  EffectSolver.recordRelation
    mctx.mcCells.effectSummaries
    exact
    (obligationSiteHere mctx False)
    lower
    upper

-- An index slot is invariant.  A flexible variable on either side takes the
-- other side as its solution outright — a substitution, as an alias
-- parameter's or an impl head's variable is — so a match or an improvement
-- loop that unifies indices sees progress rather than a pair of pending
-- obligations; two determined terms (constants, rigids, joins) record the
-- equality as the pair of obligations the scope checks.
-- Two terms of different orders are never one authority, since one pattern
-- admits different strings in each (EFFECTS-SEMANTICS §4.1): the equation is
-- refused before a variable can take a solution its domain cannot read.
unifyIndex : ModuleCtx -> Authority -> Authority -> Unit
unifyIndex mctx qa qb = unifyIndexAt mctx None qa qb

-- [label]: the row label whose atoms the two authorities are, in two index
-- rows.  A row compares in its label's order alone, where an index that is an
-- authority is held as a path too (EFFECTS-SEMANTICS §2.3, §4.1).
unifyIndexAt : ModuleCtx -> Option String -> Authority -> Authority -> Unit
unifyIndexAt mctx label qa qb =
  let a = authNorm qa
  let b = authNorm qb
  match indexOrders a b
    Some orders =>
      pushTypeError mctx TAuthorityDomain (authorityOrderMsg a b orders)
    None => unifyIndexInOrder mctx label a b

unifyIndexInOrder : ModuleCtx -> Option String -> Authority -> Authority -> Unit
unifyIndexInOrder mctx label qa qb = match (qa, qb)
  (AVar a, b) if flexibleIndex mctx a b && not (keptBeside mctx a b) =>
    substituteIndex mctx a b
  (a, AVar b) if flexibleIndex mctx b a => substituteIndex mctx b a
  (a, b) =>
    wantIndexHalf mctx label False a b
    wantIndexHalf mctx label False b a

-- Of two flexible variables made one, the variable whose scope ended is the one kept:
-- the other may still take it, at the level its scope had.
keptBeside : ModuleCtx -> Ref Authvar -> Authority -> Bool
keptBeside mctx cell (AVar other) =
  isClosedLevel (authvarLevel cell)
    && not (isClosedLevel (authvarLevel other))
    && flexibleAuthvar mctx other
keptBeside _ _ _ = False

-- Two qualifiers in an invariant slot are one authority: each lies within the
-- other.  Two written bounds of different orders never are (`unifyIndex`),
-- and that refusal names both, where the half that failed would name one as
-- the bound of the other.  A variable is left to the solver, which gives each
-- side of such an equation its own domain's top (`linkAuthvar`).  A written
-- Product authority and a written pattern are the same case: neither half
-- holds, whatever the two spell.
unifyQualifiers : ModuleCtx -> Authority -> Authority -> Unit
unifyQualifiers mctx qa qb =
  let a = authNorm qa
  let b = authNorm qb
  let written t = not (authHasVars t) && not (authIsTop t)
  match orElseOpt (indexOrders a b) (axesBesidePattern a b)
    Some orders if written a && written b =>
      pushTypeError mctx TAuthorityDomain (authorityOrderMsg a b orders)
    _ =>
      keepWholeLabelCandidate mctx a b
      keepWholeLabelCandidate mctx b a
      wantAuthority mctx qa qb
      wantAuthority mctx qb qa

-- The two orders of [a] and [b] when they differ.
indexOrders : Authority -> Authority -> Option (String, String)
indexOrders a b = match (authOrder a, authOrder b)
  (Some oa, Some ob) if oa /= ob => Some (oa, ob)
  _ => None

-- The same pair when one of [a] and [b] is a Product's authority, compared
-- axis by axis, and the other a pattern of one order.
axesBesidePattern : Authority -> Authority -> Option (String, String)
axesBesidePattern a b = match (
  authDomainTop a,
  authOrder a,
  authDomainTop b,
  authOrder b,
)
  (PProduct _, _, _, Some ob) => Some ("axes", ob)
  (_, Some oa, PProduct _, _) => Some (oa, "axes")
  _ => None

-- A pattern-ranging cell takes only a pattern-ranging term (EFFECTS-SEMANTICS
-- §4.1): the term's flexible variables are narrowed to patterns with it,
-- since the equation makes them one authority, but an exact element or a
-- variable a caller chooses over the whole domain cannot be, and the
-- equation is refused.
substituteIndex : ModuleCtx -> Ref Authvar -> Authority -> Unit
substituteIndex mctx cell term =
  if authvarIsPattern cell && not (authIsPattern term) then
    let fixed = indexOutsidePatterns mctx term
    if isEmptyL fixed then
      fold
        (_ v => if authvarIsPattern v then () else markAuthvarPattern v)
        ()
        (authVars term)
    else
      pushTypeError mctx TAuthorityPattern (patternIndexMsg term)
  substituteIndexLinked mctx cell term

-- The operands of [term] no narrowing brings into the pattern range: a
-- constant that is not a pattern, and a rigid variable that is not
-- pattern-ranging.
indexOutsidePatterns : ModuleCtx -> Authority -> List Authority
indexOutsidePatterns mctx term =
  filterList
    (m => match m
      AVar c =>
        not (authvarIsPattern c)
          && IdMap.has (authvarId c) mctx.mcCells.rigidAuthvarsRef.value
      other => not (authIsPattern other))
    (authElements term)

substituteIndexLinked : ModuleCtx -> Ref Authvar -> Authority -> Unit
substituteIndexLinked mctx cell term =
  let level = authvarLevel cell
  if isClosedLevel level then
    reportClosedVariable mctx (authvarId cell) (authvarName cell)
  lowerAuthLevels mctx level term
  if authHasVars term then
    ()
  else
    mctx.mcCells.indexSubstitutedRef :=
      IdMap.insert (authvarId cell) () mctx.mcCells.indexSubstitutedRef.value
  linkAuthvar cell term

flexibleIndex : ModuleCtx -> Ref Authvar -> Authority -> Bool
flexibleIndex mctx cell other =
  flexibleAuthvar mctx cell
    && not (anyList (c => authvarId c == authvarId cell) (authVars other))

flexibleAuthvar : ModuleCtx -> Ref Authvar -> Bool
flexibleAuthvar mctx cell =
  not (IdMap.has (authvarId cell) mctx.mcCells.rigidAuthvarsRef.value)

-- Ordinary row equality can solve flexible cells, never declaration universals.
-- Binding-owned summaries instead record both directions for scoped solving.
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

-- ── #821: unifying rows whose tails are JOINS ─────────────────────────────
-- Both rows are taken apart into (atoms, unbound member cells).  Members
-- common to both sides cancel; what remains on each side is split into RIGID
-- members (a method effect variable of the impl body being checked — never
-- bound) and FLEXIBLE ones (ordinary metavariables).  The spec's discipline
-- (EFFECTS-SEMANTICS §6, "unification never decomposes a join") is honoured by
-- never binding a rigid member: a join is solved only by binding the flexible
-- members on each side to whatever the OTHER side has left over, which is the
-- ordinary open-absorbs rule generalized from one tail to a set.  A rigid
-- member with nothing on the other side to match it is a genuine mismatch.
--   * flexible on both sides — every flexible member is bound to a fresh
--     shared tail joined with the other side's rigid residue (the plain
--     BOTH-OPEN arm, over sets);
--   * flexible on one side only — those members are bound to the other side's
--     residue; a closed residue also runs the §5 leak check on the open side's
--     atoms (the plain OPEN~CLOSED arm), and in INDEX mode the atoms must be
--     equal (the plain index arm);
--   * no flexible member anywhere — the rigid residues must both be empty and
--     (index mode) the atoms equal; an arrow row with equal member sets and
--     differing prefixes keeps the plain SAME-TAIL arm's leniency.
unifyJoinRows : DynCtx -> Bool -> EffRow -> EffRow -> Unit
unifyJoinRows dyn isIndex r1 r2 =
  let mctx = dyn.dcModule
  let fa = rowFlat r1
  let fb = rowFlat r2
  let ma = snd fa
  let mb = snd fb
  let idsA = cellIdSet ma
  let idsB = cellIdSet mb
  let common = filterList (c => IdMap.has (effvarId c) idsB) ma
  -- a SHARED flexible member can absorb either side's leftovers too:
  -- `x ⊔ R` against `x` is solved by `x := x' ⊔ R` (both sides gain R).
  let cflex = filterList (c => not (isRigidCell mctx c)) common
  let onlyA = filterList (c => not (IdMap.has (effvarId c) idsB)) ma
  let onlyB = filterList (c => not (IdMap.has (effvarId c) idsA)) mb
  let rigidA = filterList (isRigidCell mctx) onlyA
  let flexA = filterList (c => not (isRigidCell mctx c)) onlyA
  let rigidB = filterList (isRigidCell mctx) onlyB
  let flexB = filterList (c => not (isRigidCell mctx c)) onlyB
  -- An index with no flexible member on either side has no room for an
  -- atom the other side lacks, so its shared labels are equal as indices.
  if isIndex && isEmptyL flexA && isEmptyL flexB && isEmptyL cflex then
    unifyIndexAtomAuthorities mctx (fst fa) (fst fb)
  let dA = atomsDiff (fst fa) (fst fb)
  let dB = atomsDiff (fst fb) (fst fa)
  let onlyRigid = isEmptyL flexA && isEmptyL flexB && isEmptyL cflex
  if not (onlyRigid && fixesHeadRow dyn (dA, rigidA) (dB, rigidB)) then
    -- A's leftovers (rigidA, dA) must be absorbed on B's side: by B's own
    -- flexible leftovers if any, else by a shared flexible member.
    let bindC =
      isNonEmptyL cflex
        && (isNonEmptyL rigidA && isEmptyL flexB
          || isNonEmptyL rigidB && isEmptyL flexA
          || isNonEmptyL dA && isEmptyL flexB
          || isNonEmptyL dB && isEmptyL flexA)
    let useV3 = isNonEmptyL flexA && isNonEmptyL flexB || bindC
    let v3s =
      if useV3 then
        [freshEffvarAt mctx.mcGraph (minLevelOf (flexA ++ flexB ++ cflex))]
      else
        []
    if isNonEmptyL rigidA && isEmptyL flexB && not bindC then
      joinMismatch mctx isIndex fa fb
    if isNonEmptyL rigidB && isEmptyL flexA && not bindC then
      joinMismatch mctx isIndex fa fb
    if isNonEmptyL dA && isEmptyL flexB && not bindC then
      joinSideCheck mctx isIndex dA dB (fst fa) (fst fb)
    if isNonEmptyL dB && isEmptyL flexA && not bindC then
      joinSideCheck mctx isIndex dB dA (fst fb) (fst fa)
    bindEach mctx flexA (rowOfMembers mctx.mcGraph dB (v3s ++ rigidB))
    bindEach mctx flexB (rowOfMembers mctx.mcGraph dA (v3s ++ rigidA))
    if bindC then
      bindEach
        mctx
        cflex
        (rowOfMembers mctx.mcGraph (atomsUnion dA dB) (v3s ++ rigidA ++ rigidB))
    match v3s
      v3 :: _ => recordAbsorptions mctx (dA ++ dB) v3
      [] => ()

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
joinSideCheck : ModuleCtx ->
  Bool ->
  List Atom ->
  List Atom ->
  List Atom ->
  List Atom ->
  Unit
joinSideCheck mctx True dOpen _ lOpen lClosed =
  indexRowEqCheck mctx (indexAtomsCovered mctx dOpen lClosed) [] lOpen lClosed
joinSideCheck mctx False _ _ lOpen lClosed =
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

-- #839 STRICTNESS AUDIT.  The four arms below are classified against
-- EFFECTS-SEMANTICS §5 (docs/spec/EFFECTS-SEMANTICS.md:335-371) and §6
-- (:406-451).  Each open-tailed arm can ABSORB or DISCARD a concrete effect
-- atom; whether that loss is load-bearing subtyping-via-reopen or accidental
-- leniency decides whether a downstream soundness check must RACE this unifier
-- (run pre-unify) or may inspect its result.  This records that relevance AT
-- the arm rather than only ~12k lines away in checkImplEffectLaunder's comment.
-- Per-arm verdicts inline.  The eventual fix (#839 increments 2a-2c) is an
-- absorption event trail so a post-unify QUERY can substitute for the pre-unify
-- races; a post-unify cell inspection alone CANNOT recover an absorbed atom
-- (see the both-open note), which is the whole reason the trail is needed.
-- (Intra-file refs below name SYMBOLS, not line numbers — the latter rot; the
-- §N (:lines) spec cites point into EFFECTS-SEMANTICS.md, verified current.)
unifyRowPlain : DynCtx -> EffRow -> EffRow -> Unit
unifyRowPlain dyn (EffRow l1 (Some v1)) (EffRow l2 (Some v2))
  -- L1 ∪ r = L2 ∪ r requires every unmatched atom to belong to r. Preserve
  -- that lower bound by extending the shared tail, just as the join unifier
  -- does for a shared flexible member. Merely recording an absorption loses
  -- the effect when r is a recursive binding's forcing row. Equal prefixes
  -- need no mutation. A caller-chosen tail cannot acquire such a lower bound.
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
  -- BOTH-OPEN arm (v1 /= v2): two distinct open tails.  Merges each side's
  -- missing atoms (atomsDiff l2 l1, atomsDiff l1 l2) into a shared fresh tail v3
  -- and links both old tails to it — after this, effrowLabels on either cell
  -- resolves THROUGH v3 and no longer distinguishes intrinsic vs argument-borne
  -- atoms; the atoms are ABSORBED into the shared tail.  LOAD-BEARING: this is
  -- the standard subtyping-via-row-polymorphism encoding §5 (:361) relies on and
  -- the effect-parametricity of map/andThen/fold/traverse §6 (:388-396) — an
  -- open row "can absorb further atoms".  KEEP.  Note it deliberately runs NO
  -- effectLeakCheck (contrast the two closed-side arms just below, which DO): an
  -- open tail has not committed to a bound, so nothing can escape PAST it yet.
  -- That asymmetry is why #803's intrinsic-atom bound runs POST-unify (#839 2b,
  -- launderEscapeFromLog) rather than PRE-unify: a naive post-unify effrowLabels
  -- inspection CANNOT recover the absorbed atom, so the atoms are recorded HERE
  -- (recordAbsorptions) and the trail carries what effrowLabels no longer can.
  | otherwise =
    let v3 =
      freshEffvarAt
        dyn.dcModule.mcGraph
        (minI (effvarLevel v1) (effvarLevel v2))
    let d21 = atomsDiff l2 l1
    let d12 = atomsDiff l1 l2
    -- #821: rigidity follows the REPRESENTATIVE.  A method effect variable of
    -- the impl body being checked (`rigidEffvarsRef`) linked into the shared
    -- fresh tail makes that tail rigid too, so `performEffect`/`unifyJoinRows`
    -- still see the variable after `inferApp` has unified the callee's row
    -- with a fresh one.  Two rigid tails meeting here still identify (the dup
    -- check downstream reports it), exactly as before.
    if isRigidCell dyn.dcModule v1 || isRigidCell dyn.dcModule v2 then
      dyn.dcModule.mcCells.rigidEffvarsRef :=
        IdMap.insert (effvarId v3) () dyn.dcModule.mcCells.rigidEffvarsRef.value
    bindRow dyn.dcModule v1 (EffRow d21 (Some v3))
    bindRow dyn.dcModule v2 (EffRow d12 (Some v3))
    -- #839 2a: both diffs vanish into the shared fresh tail v3; record them
    -- against v3 (the surviving tail).
    recordAbsorptions dyn.dcModule (d21 ++ d12) v3
-- OPEN~CLOSED / CLOSED~OPEN arms: GUARDED — each runs effectLeakCheck (atomsEscape …),
-- §5's binding-boundary escape check (:339-351), checking the OPEN side's labels against
-- the CLOSED side's bound at the open-meets-closed seam.  (Absorbing into a CLOSED tail is
-- the guarded direction.)
unifyRowPlain dyn (EffRow l1 (Some v1)) (EffRow l2 None) =
  effectLeakCheck dyn.dcModule (atomsEscape dyn.dcModule.mcGraph l1 l2) l2
  bindRow dyn.dcModule v1 (EffRow (atomsDiff l2 l1) None)
unifyRowPlain dyn (EffRow l1 None) (EffRow l2 (Some v2)) =
  effectLeakCheck dyn.dcModule (atomsEscape dyn.dcModule.mcGraph l2 l1) l1
  bindRow dyn.dcModule v2 (EffRow (atomsDiff l1 l2) None)
-- CLOSED~CLOSED arm: EQUALITY, via `closedRowEqCheck` (#2557).  Two written rows
-- have no tail to bind and this unifier has no expected/actual role, so the only
-- sound symmetric verdict is that the atom sets match.  A silent no-op here is wrong:
-- a plain generic reaches this arm with no downstream consumer of the direction
-- (`launderEscapeFromLog` is consulted only by the impl/default-method seam), so
-- `coerce : a -> a -> a` applied to two callbacks whose PARAMETER rows differ (`<IO>`
-- vs `<>`) would equate them, row reopening reopens only covariant rows, and the result
-- would carry one closure's declared type with the other's body.  The
-- purer-than-declared case (an impl `<>` against a declared `<Stdout>`) is real, but it
-- is a DIRECTED flow (a value into a declared slot), and every such seam takes
-- `unifyInto`, which checks a closed~closed pair directionally and never brings one
-- here.  Index rows route to `unifyIndexRow` below, NOT here — an index is invariant by
-- kind (#1094); do not re-point `unifyN`'s `TEff`/`TEff` arm at `unifyRow`.
unifyRowPlain dyn (EffRow l1 None) (EffRow l2 None) = closedRowEqCheck dyn l1 l2

-- ── the INDEX row unifier (#1094) ──────────────────────────────────────────
-- `Mono` carries two different kinds of row and they obey different rules:
--   * `TFun _ EffRow _` — an arrow's LATENT row.  Sub-effecting via row-polymorphic
--     re-open (§5) is load-bearing; `unifyRow` above is written for it.
--   * `TEff EffRow`     — a row in an `Effect`-kinded type-argument (INDEX) slot.
--     EFFECTS-SEMANTICS §9 "Index fidelity": `F φ₁ τ̄` and `F φ₂ τ̄` are interchangeable
--     only when `φ₁ = φ₂`.  INVARIANT — no direction of `≤` is licensed here.  A
--     parameter's polarity is not knowable without a variance analysis, which this
--     compiler does not have, and a CONTRAVARIANT index is writable today
--     (`data Sink e = MkSink ((Unit -> <e> Unit) -> Int)`), so widening in EITHER
--     direction launders an effect.  Only equality is sound.
-- Mono substitution already encodes this distinction (it wraps an arrow row in a reopened row
-- and passes a `TEff` row through UNCHANGED); routing both through one unifier threw
-- that decision away.  This restores the agreement.
--
-- Invariance is not "both sides closed and equal" checked at the top.  Solving an
-- index METAVARIABLE against a written row is instantiation, not interchange, and must
-- keep working — `test/typecheck_error_fixtures/graded_closed_row_grade_ok.mdk:17`
-- (`mkPure : a -> Async <> a`, body `Done x`) unifies a FRESH OPEN effvar against the
-- written closed `<>`.  So the OPEN-tailed cases are not blanket-rejected.
--
-- BUT "every open-tailed arm of `unifyRowN` is already invariance-correct" is FALSE,
-- and an earlier revision of this comment said it.  Exactly TWO of the three open-tailed
-- shapes are:
--   * open~closed / closed~open — binds the tail to the exact difference and
--     `effectLeakCheck`s the residue.  Correct: there is a metavariable to solve.
--   * BOTH-OPEN with DISTINCT tails — ordinary Rémy/Wand unification into a shared fresh
--     tail.  Correct: two metavariable-tailed rows CAN be made equal, and the join is the
--     most general row equal to both.
--   * SAME-TAIL with DIFFERING PREFIXES (`<Stdout | e>` ~ `<e>`, the same physical
--     effvar) — NOT correct.  `unifyRowN`'s own arm DISCARDS the symmetric difference
--     ("the atom evaporates … ACCIDENTAL leniency, NOT load-bearing", ~60 lines above).
--     There is nothing left to solve — the tails are already the same cell — so the
--     differing prefixes are two genuinely different rows, and dropping the difference is
--     precisely the widening invariance forbids.  `launderBox : Box <Stdout | e> a ->
--     Box e a` was accepted, and a value typed `Int` printed.  Hence the same-tail arm
--     below, BEFORE the delegation.
--     The benign self-unify `e ~ e` (equal prefixes, including two empty ones) has an
--     EMPTY diff in both directions, so `relay : Box e a -> Box e a` stays green.
--     Nothing is lost by intercepting here: the arm this pre-empts would have called
--     `recordAbsorptions` on exactly this symmetric difference, and a non-empty
--     difference is now an error instead of a silently-absorbed atom, while an empty one
--     recorded nothing to begin with.
--     Do not copy this arm onto `unifyRowN`'s ARROW same-tail arm.  The same discard
--     launders there too (`launderArrow : (Unit -> <Stdout | e> Unit) -> (Unit -> <e>
--     Unit)` is accepted), but that arm's leniency is NOT the same call: the covering
--     rule for it was deliberately pushed to DECLARATION time (T-EFFECT-ARG-UNCOVERED /
--     `checkArgEffVars`, whose own comment cites that arm), and the recordAbsorptions →
--     `launderEscapeFromLog` trail depends on it.  Tightening the arrow side is a design
--     decision with its own blast radius, tracked separately — not a copy-paste of this.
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

equateAuthorities : ModuleCtx -> Authority -> Authority -> Unit
equateAuthorities mctx p q =
  let solves term other = match authNorm term
    AVar cell =>
      flexibleIndex mctx cell other && not (isClosedLevel (authvarLevel cell))
    _ => False
  if solves p (authNorm q) || solves q (authNorm p) then
    unifyIndex mctx p q
  else
    absorbElements mctx p q
    absorbElements mctx q p

-- Solves `v = (e | v)`, which holds where [v] covers `e`: [v] becomes `(e | w)`, `w` a new
-- variable, so it may still take more.  Two terms that are no such equation stay as they are.
absorbElements : ModuleCtx -> Authority -> Authority -> Unit
absorbElements mctx variable joined = match (authNorm variable, authNorm joined)
  (AVar cell, AJoin members) if flexibleAuthvar mctx cell
    && not (isClosedLevel (authvarLevel cell) || authvarIsPattern cell) =>
    let isCell m = match m
      AVar c => authvarId c == authvarId cell
      _ => False
    let others = filterList (m => not (isCell m)) members
    let rest =
      Ref
        (AUnbound
          (newEffvarId mctx.mcGraph ())
          (authvarLevel cell)
          (authvarDomain cell)
          False
          (map withoutBound (authvarBinder cell)))
    if anyList isCell members && isNone (indexOrders variable joined) then
      substituteIndexLinked mctx cell (authJoinAll (AVar rest :: others))
  _ => ()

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

-- #821: an index row whose tail is a join is solved by the join unifier in
-- INDEX mode (equality, never subsumption).  A row with a summary cell goes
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

-- The members of a joined authority; any other is its own one member.
authElements : Authority -> List Authority
authElements q = match authNorm q
  AJoin members => members
  other => [other]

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
  pushTypeError mctx TEffectIndexMismatch (indexRowMismatchMsg here l1 l2)

-- SOUNDNESS (Phase 146): an open row (an inference-synthesized arrow, i.e. a
-- concrete value's latent effect) meeting a closed bound — its own labels must
-- not exceed the bound, else they escape.  [escaping] = open labels \ bound.
export
effectLeakCheck : ModuleCtx -> List Atom -> List Atom -> Unit
effectLeakCheck mctx escaping bound =
  effectLeakIn mctx mctx.mcCells.currentFn.value escaping bound

-- The same in the binding [fn], for a report made once its body has been
-- walked.
export
effectLeakIn : ModuleCtx -> String -> List Atom -> List Atom -> Unit
effectLeakIn _mctx _fn [] _bound = ()
effectLeakIn mctx fn escaping bound =
  pushTypeErrorHelp
    mctx
    TEffectLeak
    (effectLeakMsg mctx bound escaping)
    (wholeLabelCause mctx fn escaping)

-- [cell] has taken [lower] as a bound.  Where [cell] is a path or a program
-- variable and [lower] names a text variable not known when it was solved
-- (`authUnknownTextVars`), what it took is its domain's top (`authInOrder`),
-- and the bound the text would have given once known is not kept.  The module
-- keeps each such place once, with the binding
-- [fn] it is in: its scope decides whether to warn of it when it closes
-- (`settleWholeLabelReads`, compiler/types/tc_effects.mdk), and a refusal of
-- a whole label of that order points at one (`wholeLabelCause`).
export
keepWholeLabelRead : ModuleCtx ->
  String ->
  Option Loc ->
  Ref Authvar ->
  Authority ->
  Unit
keepWholeLabelRead mctx fn at cell lower =
  if isNonEmptyL (authUnknownTextVars (authvarDomain cell) lower) then
    keepReadAt mctx (readingOf fn at cell)

-- [cell], a pattern-ranging variable whose binder writes [domain], has taken
-- a text of [lower] that no pattern holds where a path is compared, and
-- stands for its domain's top (`patternAbove`,
-- compiler/types/effect_authority.mdk).  The place is kept as a reading is,
-- with the reason and the label.
export
keepUnheldRead : ModuleCtx ->
  String ->
  Option Loc ->
  Ref Authvar ->
  Authority ->
  String ->
  Unit
keepUnheldRead mctx fn at cell lower domain =
  let refusal =
    findMap
      (pair => authorityPathRefusal (fst pair) (snd pair))
      (authUnheldTexts lower)
  let read = readingOf fn at cell
  match refusal
    Some why => keepReadAt mctx { read |
      wrWhy = Some why,
      wrLabel = binderLabelName domain,
    }
    None => ()

-- The label a binder's written domain names (` @Store*` names `Store`), and
-- none where it writes anything else.
binderLabelName : String -> String
binderLabelName domain = match reverseL (splitOnChar '@' domain)
  written :: _ :: _ => match splitOnChar '*' written
    name :: _ if plainWord name => name
    _ => ""
  _ => ""

plainWord : String -> Bool
plainWord s = match (splitOnChar ' ' s, splitOnChar '"' s)
  ([_], [_]) => True
  _ => False

-- Two qualifiers are about to be made one authority, [upper] above [lower]
-- for this half.  Variables of two orders that bound each other each take
-- their own top (`linkCycle`, compiler/types/effect_solver.mdk), which leaves
-- no open text variable for the solve to find afterwards, so the place is
-- kept now and is a reading once the variable has taken its top
-- (`readConfirmed`).
keepWholeLabelCandidate : ModuleCtx -> Authority -> Authority -> Unit
keepWholeLabelCandidate mctx (AVar cell) lower
  | isNonEmptyL (authOpenTextVars (authvarDomain cell) lower) =
    let read = readingOf mctx.mcCells.currentFn.value mctx.mcLoc cell
    keepReadAt mctx { read | wrAwaited = Some cell }
keepWholeLabelCandidate _ _ _ = ()

-- A reading at [at] in the binding [fn] of a variable of [cell]'s domain, as
-- the solve finds one for a text not known.
readingOf : String -> Option Loc -> Ref Authvar -> WholeLabelRead
readingOf fn at cell = WholeLabelRead {
  wrFn = fn,
  wrOrder = orderKey (authvarDomain cell),
  wrLabel = "",
  wrWhy = None,
  wrLoc = at,
  wrDeclared = None,
  wrAwaited = None,
}

-- A place the solve found replaces one still waiting on its variable there.
keepReadAt : ModuleCtx -> WholeLabelRead -> Unit
keepReadAt mctx read =
  let (open, reads) = mctx.mcCells.wholeLabelReads.value
  let key = locKey read.wrLoc
  match (omLookup key reads, read.wrAwaited)
    (None, _) =>
      mctx.mcCells.wholeLabelReads := (key :: open, omInsert key read reads)
    (Some held, None) if isSome held.wrAwaited =>
      mctx.mcCells.wholeLabelReads := (open, omInsert key read reads)
    _ => ()

-- Whether a kept place is a reading: one the solve found is, and one kept
-- where two qualifiers were equated is once its variable has taken its
-- domain's top, and is not if it took anything else.  None while that
-- variable is unsolved.
export
readConfirmed : WholeLabelRead -> Option Bool
readConfirmed read = match read.wrAwaited
  None => Some True
  Some cell => match authNorm (AVar cell)
    AVar _ => None
    solved => Some (authIsTop solved)

-- The help for a refusal, in the binding [fn], of a path or a program label
-- performed whole, when a text authority still open was read as a whole label
-- of that order in the module: a reading in a binding named [fn], else the
-- one on the earliest line among the bindings with no written type, whose
-- warning text output does not show beside an error.  A reading in another
-- binding whose type is written is that type's to answer for.  Empty when
-- there is none.
export
wholeLabelCause : ModuleCtx -> String -> List Atom -> String
wholeLabelCause mctx fn escaping =
  let wholes = filter (atom => authIsTop (atomAuth atom)) escaping
  let names read atom =
    authOrder (atomAuth atom) == Some read.wrOrder
      && (read.wrLabel == "" || labelKeyName (atomKey atom) == read.wrLabel)
  let about read =
    readConfirmed read == Some True && anyList (names read) wholes
  let (_, table) = mctx.mcCells.wholeLabelReads.value
  let reads =
    filter about (filterMap (key => omLookup key table) (omKeys table))
  let chosen = match find (read => read.wrFn == fn) reads
    None =>
      fold
        earlierRead
        None
        (filter (read => read.wrDeclared /= Some True) reads)
    own => own
  match chosen
    Some read => match read.wrWhy
      Some why => authorityUnheldCause read.wrFn why read.wrLoc
      None => authorityWholeLabelCause read.wrFn read.wrOrder read.wrLoc
    None => ""

earlierRead : Option WholeLabelRead -> WholeLabelRead -> Option WholeLabelRead
earlierRead None read = Some read
earlierRead (Some best) read = if lineOf read < lineOf best then Some read else Some best
  where
    lineOf r = match r.wrLoc
      Some (Loc _ line _ _ _) => line
      None => 0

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
closedRowEqCheck : DynCtx -> List Atom -> List Atom -> Unit
closedRowEqCheck dyn l1 l2 = match (
  atomsEscape dyn.dcModule.mcGraph l1 l2,
  atomsEscape dyn.dcModule.mcGraph l2 l1,
)
  ([], []) => ()
  _ =>
    let here = dyn.dcModule.mcCells.currentModuleRef.value
    if dyn.dcNonCovariant then
      pushTypeError
        dyn.dcModule
        TEffectParamVariance
        (paramVarianceMismatchMsg here l1 l2)
    else
      pushTypeError dyn.dcModule TEffectLeak (closedRowMismatchMsg here l1 l2)

export
effectLeakMsg : ModuleCtx -> List Atom -> List Atom -> String
effectLeakMsg mctx bound extras =
  let gctx = mctx.mcGraph
  let here = mctx.mcCells.currentModuleRef.value
  let render = if ioJoinIsNarrowed gctx then renderAtomsListed else renderAtoms
  "performs <\{render (atomsAsWritten extras)}> where only <\{render bound}> is allowed\{ioJoinClause gctx bound extras}\{sharedLabelClause here "performed one" extras "allowed one" bound}\{pathRefusalClause extras bound}"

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

-- lower a row's tail effvar level to <= [level] alongside the tyvar being bound
-- A row's level is its tail's and every authority its atoms name: a row that
-- reaches an older binding carries its atoms' authorities with it, so they
-- are lowered with the tail (an authority left at an arm's level would read
-- as local to the arm after it escaped through the row).
export
lowerRowLevels : ModuleCtx -> Int -> EffRow -> Unit
lowerRowLevels _ _ (EffRow [] None) = ()
lowerRowLevels mctx level r =
  let (atoms, members) = rowFlat r
  lowerMembers mctx level members
  fold (_ a => lowerAuthLevels mctx level (atomAuth a)) () atoms

lowerMembers : ModuleCtx -> Int -> List (Ref Effvar) -> Unit
lowerMembers mctx level members =
  each
    (m => match !m
      EUnbound id lvl =>
        if lvl > level then
          m := EUnbound id (loweredLevel mctx id None lvl level)
      _ => ())
    members

-- free generalizable effect variables: a row tail effvar deeper than the current
-- scope (deduped by the caller, mirroring freeGenVars)
freeEffvars : ModuleCtx -> Mono -> List Int
freeEffvars mctx t = match normalize t
  TVar cell => match !cell
    Link t2 => freeEffvars mctx t2
    Unbound _ _ => []
  TCon _ _ => []
  TRigid _ => []
  TApp a b => freeEffvars mctx a ++ freeEffvars mctx b
  TFun a r b =>
    freeEffvars mctx a ++ rowFreeEffvars mctx r ++ freeEffvars mctx b
  TEff r => rowFreeEffvars mctx r
  TQual a _ => freeEffvars mctx a
  TAuth _ => []

rowFreeEffvars : ModuleCtx -> EffRow -> List Int
rowFreeEffvars mctx r = flatMap (generalizableEffvar mctx) (snd (rowFlat r))

generalizableEffvar : ModuleCtx -> Ref Effvar -> List Int
generalizableEffvar mctx v = match !v
  EUnbound id lvl => if lvl > mctx.mcCells.currentLevel.value then [id] else []
  ELink _ _ => []
  EJoin _ _ _ => []
  ESummary _ _ _ => []

-- The inverse function-slot projections.  A malformed carrier (non-singleton bound ids,
-- or a known vector after an unknown one) deliberately loses that field so the live
-- round-trip comparator below panics instead of silently normalising it.
export
predicateSlotCSlots : List PredicateSlot -> List CSlot
predicateSlotCSlots slots = map predicateSlotCSlot slots

predicateSlotCSlot : PredicateSlot -> CSlot
predicateSlotCSlot slot = CSlot {
  csIface = slot.psIface,
  csId = match slot.psBoundIds
    id :: _ => id
    [] => 0,
}

export
predicateSlotArgs : List PredicateSlot -> List (List Mono)
predicateSlotArgs [] = []
predicateSlotArgs (slot :: rest) = match slot.psArgs
  PSArgsUnknown => []
  PSArgsKnown args => args :: predicateSlotArgs rest

-- The single recorder for the (now-ported) call channel: every producer becomes a
-- thin caller stamping its own provenance.
export
recordObl : ModuleCtx -> Predicate -> Int -> Provenance -> Option Loc -> Unit
recordObl mctx p originId prov loc =
  recordOblAt mctx p originId prov loc (captureScope mctx ())

export
recordOblAt : ModuleCtx ->
  Predicate ->
  Int ->
  Provenance ->
  Option Loc ->
  ScopeId ->
  Unit
recordOblAt mctx p originId prov loc scope = wPush
  mctx.mcCells.obls
  UObligation {
    pred = p,
    originId = originId,
    prov = prov,
    loc = loc,
    uoScope = scope,
    oblProj = OpProjected,
  }

-- #839 increment 2a: append one AbsorptionEvent per absorbed/discarded atom onto
-- the (write-only in 2a) trail, keyed on the surviving/absorbing tail [cell].
-- Recursive + []-short-circuits so the hot self-unify path (empty prefixes ⇒
-- empty diff) pushes NOTHING and allocates nothing.  Records the cell Ref, not
-- effvarId (see AbsorptionEvent), and snapshots the enclosing construct's span.
recordAbsorptions : ModuleCtx -> List Atom -> Ref Effvar -> Unit
recordAbsorptions mctx xs0 cell = go xs0
  where
    go [] = ()
    go (a :: rest) =
      wPush mctx.mcCells.absorptions AbsorptionEvent {
        atom = a,
        cell = cell,
        loc = mctx.mcLoc,
      }
      go rest

export
captureScope : ModuleCtx -> Unit -> ScopeId
captureScope mctx _ = Scopes.captureScopeCursor mctx.mcCells.currentScope.value

export
closeScope : ModuleCtx -> Unit -> Unit
closeScope mctx _ =
  mctx.mcCells.currentScope :=
    Scopes.closeScopeCursor
      (currentScopeStore mctx.mcGraph ())
      mctx.mcCells.currentScope.value

export
openScope : ModuleCtx -> ScopeId -> Unit
openScope mctx sid = mctx.mcCells.currentScope := Scopes.openScopeCursor sid

-- The level the variable [id], at [old], takes in a term bound at the older [level].
loweredLevel : ModuleCtx -> Int -> Option String -> Int -> Int -> Int
loweredLevel mctx id name old level
  | not (isClosedLevel old) = level
  | level >= scopeLevel old = old
  | otherwise =
    reportClosedVariable mctx id name
    level

reportClosedVariable : ModuleCtx -> Int -> Option String -> Unit
reportClosedVariable mctx id name =
  if IdMap.has id mctx.mcCells.openedAuthvarsRef.value then
    mctx.mcCells.escapedExistentialsRef :=
      IdMap.insert id () mctx.mcCells.escapedExistentialsRef.value
    pushTypeErrorOnce mctx TAuthorityEscape (existentialEscapeMsg name)
  else
    pushTypeErrorOnce mctx TTypeTooGeneral (closedVariableMsg name)

-- Ends the scope of every variable of [t] and [force] deeper than the current level.
export
closeVariables : ModuleCtx -> EffRow -> Mono -> Unit
closeVariables mctx force t0 =
  closeRow force
  go t0
  where
    outer = mctx.mcCells.currentLevel.value
    closes level = level > outer && not (isClosedLevel level)
    closeAuth cell = match !cell
      AUnbound id level top pat name if closes level =>
        cell := AUnbound id (closedLevel level) top pat name
      _ => ()
    closeRow row =
      let (atoms, members) = rowFlat row
      each
        (m => match !m
          EUnbound id level if closes level =>
            m := EUnbound id (closedLevel level)
          _ => ())
        members
      each (a => each closeAuth (authVars (atomAuth a))) atoms
    go t = match normalize t
      TVar cell => match !cell
        Unbound id level if closes level =>
          cell := Unbound id (closedLevel level)
        _ => ()
      TCon _ _ | TRigid _ => ()
      TApp a b =>
        go a
        go b
      TFun a r b =>
        go a
        closeRow r
        go b
      TEff r => closeRow r
      TQual a q =>
        each closeAuth (authVars q)
        go a
      TAuth q => each closeAuth (authVars q)

-- Ends the scope of the variables [declared] once the body they were declared for is
-- checked.
export
closeDeclared : ModuleCtx -> List (String, Mono) -> Unit
closeDeclared mctx declared = each (closeVariables mctx pureRow << snd) declared

tyvarLevel : Ref Tyvar -> Int
tyvarLevel cell = match !cell
  Unbound _ lvl => lvl
  Link _ => 0

-- [run] at the level of the deepest variable of [types], a closed one counted at the
-- level its scope had, and no older than the current one.
export
atDepthOf : ModuleCtx -> List Mono -> (Unit -> a) -> a
atDepthOf mctx types run =
  let level = mctx.mcCells.currentLevel.value
  let rows = fold (acc t => effectCells t acc) Map.empty types
  let auths = fold (acc t => authCellsIn t acc) Map.empty types
  let levels =
    map snd (flatMap monoUnboundVarLevels types)
      ++ map effvarLevel (IdMap.values rows)
      ++ map authvarLevel (IdMap.values auths)
  mctx.mcCells.currentLevel :=
    fold (deepest l => max deepest (scopeLevel l)) level levels
  let result = run ()
  mctx.mcCells.currentLevel := level
  result

-- occurs-check + lower the levels of vars in [t] to <= [level] (Phase: Rémy levels)
occursAdjust : ModuleCtx -> Int -> Int -> Mono -> Unit
-- Bound: recurses once per level of a type on a path Wasm runs, where a where-local go can cost a stack frame per level.
-- lint-disable-next-line rule-threaded-invariant
occursAdjust mctx id level t = match normalize t
  TVar cell => occursAdjustVar mctx id level cell
  TCon _ _ => ()
  TRigid _ => ()
  TApp a b =>
    occursAdjust mctx id level a
    occursAdjust mctx id level b
  TFun a r b =>
    occursAdjust mctx id level a
    lowerRowLevels mctx level r
    occursAdjust mctx id level b
  TEff r => lowerRowLevels mctx level r
  TQual a q =>
    lowerAuthLevels mctx level q
    occursAdjust mctx id level a
  TAuth q => lowerAuthLevels mctx level q

occursAdjustVar : ModuleCtx -> Int -> Int -> Ref Tyvar -> Unit
occursAdjustVar mctx id level cell = match !cell
  Unbound id2 lvl2 => occursAdjustUnbound mctx id level cell id2 lvl2
  Link t => occursAdjust mctx id level t

occursAdjustUnbound : ModuleCtx -> Int -> Int -> Ref Tyvar -> Int -> Int -> Unit
occursAdjustUnbound mctx id level cell id2 lvl2
  | id2 == id =
    mctx.mcCells.occursCheckFailed := True
    pushTypeError
      mctx
      TInfiniteType
      ("cannot construct an infinite type involving `"
        ++ ppMono (TVar cell)
        ++ "`")
  | lvl2 > level = cell := Unbound id2 (loweredLevel mctx id2 None lvl2 level)
  | otherwise = ()

-- Two types equated.  A qualifier is part of a type wherever it stands, so an
-- equation never drops one: a variable takes a qualified type verbatim, two
-- qualifiers must cover each other, and a qualified type equals a plain one only
-- where the qualifier admits the domain's top (a `Ref` holding `String @p` is
-- not the same cell as one holding any `String`).  An equation knows no value,
-- so it cannot forget a qualifier: whoever reads the plain side next would be
-- read at the qualified one.  Forgetting belongs to a directed flow, an argument
-- (`argumentInto`), a value bound to a type already met (`bindFrom`) or a join
-- of produced values.
--
-- `unify` is the call from outside every construct that sets a dynamic context;
-- the unification core takes the caller's `DynCtx` (`unifyIn`).
export
unify : ModuleCtx -> Mono -> Mono -> Unit
unify mctx a b = unifyIn (dynFor mctx) a b

export
unifyIn : DynCtx -> Mono -> Mono -> Unit
unifyIn dyn a b = unifyN dyn (normalize a) (normalize b)

unifyN : DynCtx -> Mono -> Mono -> Unit
unifyN dyn (TVar c1) (TVar c2) = unifyVars dyn c1 c2
unifyN dyn (TVar c) t = bindVar dyn c t
unifyN dyn t (TVar c) = bindVar dyn c t
-- The head comparison reads the tycon's identity: two modules' unrelated `T`s do not
-- unify (#1208, #1209), and the origin surviving a link does not depend on link
-- direction, so a key computed from the field is a function of the type.
-- `sameTyConHead` (`frontend/ast.mdk`) owns the absent-origin rule; read its
-- derivation before changing either side of this.
unifyN dyn (ta@(TCon a oa)) (tb@(TCon b ob)) =
  if sameTyConHead a oa b ob then () else typeMismatch dyn ta tb
-- Rigid~rigid.  MANDATORY: without it a rigid variable fails to unify with ITSELF (it
-- would fall to the catch-all `typeMismatch`), because `TRigid` is not a `TCon`.
unifyN dyn (TRigid a) (TRigid b) =
  if a == b then () else typeMismatch dyn (TRigid a) (TRigid b)
-- CROSS-POPULATION (#1110), and it is NOT dead code.  A rigid and a real head can
-- share a name — both spell `__tupleN__` (see `Mono.TRigid`) — so a `TCon a == TCon b`
-- style test can be TRUE across the populations, and dropping these two arms changes an
-- answer: `data Bad = Bad __tuple2__; g : Bad -> (,)` would become `Type mismatch: (,)
-- vs (,)` — an error whose two sides render IDENTICALLY.  For every other name the test
-- is False and the message is byte-identical to the catch-all's, since `ppMono` renders
-- `TRigid` exactly as `TCon`.  Placed ABOVE the `spineHeadsClash` guard, as the
-- `TCon`/`TCon` arm is.
--
-- The preserved answer is a FORGERY (DICT-SEMANTICS §8 I6.2(b), OWED-#1110):
-- a rigid variable is not the builtin tuple head.  Carrier now, semantics later.
unifyN dyn (ta@(TCon a _)) (tb@(TRigid b)) =
  if a == b then () else typeMismatch dyn ta tb
unifyN dyn (ta@(TRigid a)) (tb@(TCon b _)) =
  if a == b then () else typeMismatch dyn ta tb
-- Two spines headed by different constructors mismatch as the two whole types
-- (`Option (List Int)` vs `List Int`, `(a, b)` vs `(a, b, c)`).  The `TApp`
-- arm below would report the bare heads and then pair arguments that do not
-- answer one another, a second mismatch between types the program never
-- related.  A variable-headed spine is no clash: `p a b` against a tuple
-- still flows through that arm.
unifyN dyn t1 t2
  | spineHeadsClash t1 t2 = typeMismatch dyn t1 t2
-- (#1098, #1121): the VARIANCE gate.  When the head's recorded polarity at an
-- argument's index is not `PCo`, an effect row inside
-- the argument must be EQUAL rather than merely compatible — see
-- `paramVarianceGuard`, which unifies the argument.
unifyN dyn (TApp a1 b1) (TApp a2 b2) =
  let slots = unifyHeads dyn a1 a2
  paramVarianceGuard dyn slots b1 b2
unifyN dyn (TFun a1 r1 b1) (TFun a2 r2 b2) =
  unifyIn dyn a1 a2
  unifyRow dyn r1 r2
  unifyIn dyn b1 b2
-- #1094: an `Effect`-kinded type-ARGUMENT row is INVARIANT and gets its own unifier.
-- `unifyRow` is the ARROW-row unifier; its closed~closed leniency is justified for a
-- latent row and is a silent laundering hole for an index.  See `unifyIndexRow`.
unifyN dyn (TEff r1) (TEff r2) = unifyIndexRow dyn r1 r2
-- An `Authority`-kinded type-argument index is INVARIANT (§6.4): the two
-- authorities must cover each other, in both directions, whatever the flow.
unifyN dyn (TAuth qa) (TAuth qb) = unifyIndex dyn.dcModule qa qb
unifyN dyn (TQual a qa) (TQual b qb) =
  unifyQualifiers dyn.dcModule qa qb
  unifyIn dyn a b
unifyN dyn (TQual a qa) b =
  wantAuthority dyn.dcModule (authTop (authDomainTop qa)) qa
  unifyIn dyn a b
unifyN dyn a (TQual b qb) =
  wantAuthority dyn.dcModule (authTop (authDomainTop qb)) qb
  unifyIn dyn a b
unifyN dyn a b = typeMismatch dyn a b

-- [a1] and [a2], the applied parts of two spines whose heads do not clash, equated from
-- the head out.  The answer is the polarities still open above them
-- (`openSlotPolarities`), read once at the head after it is solved.
unifyHeads : DynCtx -> Mono -> Mono -> Option (List Polarity)
unifyHeads dyn a1 a2 = match (normalize a1, normalize a2)
  (TApp c1 d1, TApp c2 d2) =>
    let slots = unifyHeads dyn c1 c2
    paramVarianceGuard dyn slots d1 d2
    map (drop 1) slots
  (h1, h2) =>
    unifyN dyn h1 h2
    openSlotPolarities dyn.dcModule h1

-- A value of type [source] bound at type [target]: a declared parameter, a
-- match scrutinee, a call's result.  A variable takes the source verbatim,
-- qualifier included.  A target already shaped is met by its own qualifier
-- (`flowSides`), and the two types under the qualifiers are equated.
export
bindFrom : DynCtx -> Mono -> Mono -> Unit
bindFrom dyn target source =
  let (t, s) = flowSides dyn target source
  unifyIn dyn t s

-- What is left to equate once [source]'s top-level qualifier has met
-- [target]'s: a qualified source is within a qualified target, and an
-- unqualified target forgets it.  An unqualified source keeps both sides whole,
-- so the equation refuses it at a target that does not admit the domain's top.
flowSides : DynCtx -> Mono -> Mono -> (Mono, Mono)
flowSides dyn target source = match (normalize target, normalize source)
  (TQual t q, TQual s p) =>
    wantAuthority dyn.dcModule p q
    (t, s)
  (TVar _ | TQual _ _, _) => (target, source)
  (_, TQual s _) => (target, s)
  _ => (target, source)

-- `lower ⊑ upper`, as an obligation of the open inference scope, or decided
-- on the spot outside one (an annotation checked at top level).
-- The terms are recorded normalised: a cell already linked when the
-- obligation is recorded (an alias parameter standing for a written index)
-- is the written term it stands for, and only a cell the scope solves
-- afterwards reads as a solved bound in a report (`esfWrittenUpper`).
export
wantAuthority : ModuleCtx -> Authority -> Authority -> Unit
wantAuthority mctx lower upper = wantAuthorityWith mctx False lower upper

-- [exact]: this obligation is one half of an index equality, so its failure
-- is reported as an index mismatch, once for both halves.
export
wantAuthorityWith : ModuleCtx -> Bool -> Authority -> Authority -> Unit
wantAuthorityWith mctx exact lower upper =
  wantAuthorityFrom mctx None exact lower upper

-- [origin]: the binding whose scheme carried this obligation as a residual,
-- when it is one re-emitted at a use of that binding.
-- Against a Product tuple that holds variables the obligation is one per axis
-- (`authSplit`), so a variable on an axis is solved from its own axis.
wantAuthorityFrom : ModuleCtx ->
  Option String ->
  Bool ->
  Authority ->
  Authority ->
  Unit
wantAuthorityFrom mctx origin exact lower upper =
  let want =
    pair => wantAuthorityOne mctx None origin exact False (fst pair) (snd pair)
  fold
    (_ pair =>
      want pair
      if not exact then each want (pathReading pair))
    ()
    (authSplit lower upper)

-- A qualifier written with no label can be read at a label that takes a path,
-- where `..` climbs, as well as at one that takes text, so a value lies within
-- its elements only when it does in both orders.  The path order's half, unless
-- the text order's already says as much.
pathReading : (Authority, Authority) -> List (Authority, Authority)
pathReading (lower, upper) =
  let asPath = authRetag (PPath None) upper
  let textAdmits = authSub lower upper || isNone (authConsts (authNorm lower))
  match authConsts (authNorm upper)
    Some ((PPrefix (Some _)) :: _) =>
      if textAdmits && not (authSub lower asPath) then [(lower, asPath)] else []
    _ => []

-- One half of an index equality, [label] its row label when the two sides
-- are atoms of two index rows.  [covering]: an index row's atom that its
-- other side must cover, having no tail to take it, which is an obligation in
-- one direction only, so a failure reads as the atom not covered rather than
-- as two indices that differ.
wantIndexHalf : ModuleCtx ->
  Option String ->
  Bool ->
  Authority ->
  Authority ->
  Unit
wantIndexHalf mctx label covering lower upper =
  fold
    (_ pair =>
      wantAuthorityOne mctx label None True covering (fst pair) (snd pair))
    ()
    (authSplit lower upper)

-- [label]: the row label the obligation is an atom's, which compares in the
-- label's order alone; a value's or an index authority's is held as a path
-- too.  A value's path half is its own obligation (`pathReading`); an index
-- equality's is decided with it.
wantAuthorityOne : ModuleCtx ->
  Option String ->
  Option String ->
  Bool ->
  Bool ->
  Authority ->
  Authority ->
  Unit
wantAuthorityOne mctx label origin exact covering lower upper
  | EffectSolver.hasSummaryScope mctx.mcCells.effectSummaries =
    EffectSolver.recordAuthorityAt
      mctx.mcCells.effectSummaries
      label
      origin
      exact
      (obligationSiteHere mctx covering)
      (authNorm lower)
      (authNorm upper)
  | isNone label && exact && authHolds lower upper = ()
  | (isSome label || not exact) && authSub lower upper = ()
  | otherwise = match solveFlexibleUpper mctx lower upper
    True => ()
    False =>
      if exact then
        reportIndexFailure mctx covering mctx.mcLoc lower upper
      else
        reportAuthorityFailure mctx mctx.mcLoc origin lower upper

-- A value of type [xt] into a slot qualified by [q]: [lower] is the authority
-- it carries there (`typeAuthority`).  A value qualified in another order
-- carries the slot's whole domain, which a written bound never admits; that
-- refusal names the value's own authority, where "the whole domain" would not
-- say why.
export
wantSlotAuthority : ModuleCtx -> Mono -> Authority -> Authority -> Unit
wantSlotAuthority mctx xt lower q = match slotOrderRefusal xt lower q
  Some (p, bound) =>
    pushTypeErrorAt
      mctx
      TAuthority
      mctx.mcLoc
      (orderRefusalMsg
        mctx.mcCells.currentFn.value
        (ppAuthority (Ref noTypeNames) (Ref 0) q)
        bound
        p)
  None => wantAuthority mctx lower q

-- A value whose type nothing has fixed yet takes the slot's underlying type
-- [d] at an authority of its own, which the slot's judgment then holds under
-- [q]: `p => readFile p` has a parameter of the type `readFile` takes,
-- whatever is passed for it later, and is not text that reaches the whole
-- domain.
export
unknownAtSlot : DynCtx -> Mono -> Mono -> Authority -> Unit
unknownAtSlot dyn xt d q = match normalize xt
  TVar _ =>
    let own = AVar (freshAuthvar dyn.dcModule (authDomainTop q) None)
    unifyIn dyn xt (TQual d own)
  _ => ()

slotOrderRefusal : Mono -> Authority -> Authority -> Option (Param, Param)
slotOrderRefusal xt lower q = match (normalize xt, authConsts (authNorm q))
  (TQual _ own, Some (bound :: _)) if authIsTop lower && not (authIsTop q) =>
    map (p => (p, bound)) (orderRefusal own q)
  _ => None

-- Outside a scope, a flexible upper variable takes the lower bound as its
-- solution, widened as the scoped solver widens a solution
-- (`widenOpenedFor`).  Once solved it is no longer a variable, so a later
-- obligation is checked against that solution; a variable is never linked to
-- a join containing itself, which normalisation would follow forever.  A
-- rigid or concrete upper that does not cover fails.
solveFlexibleUpper : ModuleCtx -> Authority -> Authority -> Bool
solveFlexibleUpper mctx lower upper = match authNorm upper
  AVar cell =>
    if IdMap.has (authvarId cell) mctx.mcCells.rigidAuthvarsRef.value then
      False
    else match withoutVar cell lower
      [] => True
      rest =>
        linkAuthvar
          cell
          (widenOpenedFor mctx (authvarLevel cell) (authJoinAll rest))
        True
  _ => False

-- A term's join members other than [cell] (`κ ⊔ x ⊑ κ` asks only `x ⊑ κ`).
withoutVar : Ref Authvar -> Authority -> List Authority
withoutVar cell q =
  let members = match authNorm q
    AJoin ms => ms
    other => [other]
  filterList
    (m => match m
      AVar c => authvarId c /= authvarId cell
      _ => True)
    members

-- An existential a pattern opened is scoped to its arm or clause, which runs
-- one level deeper than anything older (`openExistentialScope`).  The arm's
-- own close checks what the arm's inference bound to it, but a relation between
-- authorities or rows is solved later, at the binding's close, and its solution can
-- name the opened authority for a variable older than the arm (a clause
-- parameter's index, a binding's row).  Such a solution is widened: the
-- opened authority becomes its domain's top, the §4 over-approximation a
-- sourceless opened authority publishes as.  A variable as young as the arm
-- keeps it, since it cannot leave the arm.
export
widenOpenedFor : ModuleCtx -> Int -> Authority -> Authority
widenOpenedFor mctx level q =
  let asub =
    flatMap
      (c =>
        if IdMap.has (authvarId c) mctx.mcCells.openedAuthvarsRef.value
          && scopeLevel (authvarLevel c) > level then
          [(authvarId c, authTop (authvarDomain c))]
        else
          [])
      (authVars q)
  substAuth asub q

reportAuthorityFailure : ModuleCtx ->
  Option Loc ->
  Option String ->
  Authority ->
  Authority ->
  Unit
reportAuthorityFailure mctx loc origin lower upper =
  pushTypeErrorAt
    mctx
    TAuthority
    loc
    (authorityFailureMsg
      mctx
      mctx.mcCells.currentFn.value
      None
      origin
      lower
      upper
      (Some upper))

-- Both halves of one index equality render the same message (the two terms
-- in one order), so the second is the same (code, span, message) and is
-- recorded once.  [covering]: the obligation is an index row's coverage of
-- an atom, which has one direction.
export
reportIndexFailure : ModuleCtx ->
  Bool ->
  Option Loc ->
  Authority ->
  Authority ->
  Unit
reportIndexFailure mctx covering loc a b = pushTypeErrorAt
  mctx
  TAuthorityIndexMismatch
  loc
  (if covering then
    authorityCoverMsg a b
  else match indexOrders a b
    Some orders => authorityOrderMsg a b orders
    None => authorityIndexMsg a b)

-- Against a named authority the remedy is to derive the value from the
-- argument; against a written bound it is to stay within, or widen, the
-- bound; against a bound the scope SOLVED — an upper term recorded as a
-- flexible variable that this binding's other uses determined — the remedy
-- is to make every use lie within one bound, since nothing was written.
-- [label]: the key of the label the obligation came from, when it came from
-- a row's atom.
export
authorityFailureMsg : ModuleCtx ->
  String ->
  Option String ->
  Option String ->
  Authority ->
  Authority ->
  Option Authority ->
  String
authorityFailureMsg mctx name label origin lower upper written =
  let ctx = Ref noTypeNames
  let cnt = Ref 0
  let lo = authorityTermTextIn ctx cnt lower
  let hi = ppAuthority ctx cnt (boundAsWritten upper written)
  match origin
    Some callee => residualFailureMsg callee lo hi
    None => boundFailureMsg mctx name label lower lo hi upper written

-- The bound a refusal prints.  [upper] may be a written text bound as a path
-- reads it (`unprovenFailure`, compiler/types/effect_solver.mdk), which is not
-- what the program wrote: as a path, `"https://a.com/*"` has one slash.
boundAsWritten : Authority -> Option Authority -> Authority
boundAsWritten upper (Some bound)
  | authOrder upper == Some "path"
    && authOrder bound == Some ""
    && not (authHasVars bound) = bound
boundAsWritten upper _ = upper

-- What keeps a value within the pattern-ranging binder it was read through.
-- A path's may be a directory spelled with no `/` at its end, so only a text
-- that begins with one extends it; a program's pattern may be a name's or a
-- directory's, and no text extends both.
patternExtendAdvice : Authority -> String
patternExtendAdvice upper =
  let order = orderKey (authDomainTop upper)
  if order == "path" then
    "build the value from the named argument and a text that begins with a `/` written at the append and holds no `..`, `root ++ \"/\" ++ name`, since the argument may be a directory spelled with no `/` at its end"
  else if order == "program" then
    "use the named argument as it is, since a text appended to it may leave a program's name or a directory"
  else
    "build the value by appending to the named argument, `root ++ suffix`"

-- A bound over binders the caller chooses says what a body may do with
-- them.  A `*` is offered only where it would help: the body extends a
-- binder on the right, reaching the whole domain, and the binder's domain has
-- patterns.  An interpolation through a `display` other than the prelude's
-- is named as the cause, since the value is built as the advice says.
boundFailureMsg : ModuleCtx ->
  String ->
  Option String ->
  Authority ->
  String ->
  String ->
  Authority ->
  Option Authority ->
  String
boundFailureMsg mctx name label lower lo hi upper written =
  if mentionsOpened mctx upper then
    "\{refusalSubject name} reaches \{lo} where only \{hi} is admitted, the authority of the value this arm or clause opened; derive the operation from the opened value, or widen the declared row to the label bare"
  else if authHasVars upper
    && binderIn mctx.mcCells.displayHiddenBindersRef upper then
    "\{refusalSubject name} reaches \{lo} where only \{hi} is admitted: the `display` call written here is this module's own, not the prelude's, so the string is not known to derive from \{hi}; build it with `++` from the named argument"
  else if authHasVars upper && allList authvarIsPattern (authVars upper) then
    "\{refusalSubject name} reaches \{lo} where only \{hi} is admitted, a pattern-ranging authority the caller chooses; \{patternExtendAdvice upper}, or widen the declared row to the label bare"
  else if authHasVars upper then
    ordinaryBoundFailureMsg mctx name label lower lo hi upper
  else if solvedUpper mctx written then match authorityPathRefusal lower upper
    Some why =>
      let remedy = match why
        ClimbsOut => "write the path without the `..`"
        FinalDots _ => "end the path with a `/`"
        NoSeparator => "begin what is appended to the directory with a `/`"
      "\{refusalSubject name} reaches \{lo} where only \{hi} is admitted; \{pathRefusalText why}, so \{remedy}"
    None =>
      "\{refusalSubject name} reaches \{lo} where only \{hi} is admitted, the bound this binding's other uses of the same authority determined; make every use lie within one bound, or write the bound"
  else match (
    orderRefusal lower upper,
    authConsts upper,
    namePatternRefusal lower upper,
  )
    (Some p, Some (bound :: _), _) => orderRefusalMsg name hi bound p
    (_, _, Some p) => namePatternRefusalMsg name hi p
    _ =>
      let why = match authorityPathRefusal lower upper
        Some refusal => "; \{pathRefusalText refusal}"
        None => ""
      if indexFixedUpper mctx written
        && not (signatureWritesIndex mctx name) then
        "\{refusalSubject name} reaches \{lo} where the value's type has the index \{hi}; an authority in a type argument is invariant, so write an index that holds both where the type is written, or on a signature for the binding it was inferred from\{why}"
      else match boundedBinderIn lower
        Some (binder, bound) =>
          "\{refusalSubject name} reaches \{lo} where only \{hi} is admitted, and its signature bounds `\{binder}` by `@\{bound}`, which is wider; narrow the bound written on `\{binder}`, or widen the bound it is passed to\{why}"
        None =>
          "\{refusalSubject name} reaches \{lo} where its declared bound admits only \{hi}; stay within the bound, or widen it\{why}"

-- The first binder of [lower] that its signature writes a bound on, by name,
-- with the bound as a qualifier spells it.
boundedBinderIn : Authority -> Option (String, String)
boundedBinderIn lower =
  head
    (filterMap
      (cell => match (authvarName cell, authvarBound cell)
        (Some n, Some bound) => Some (n, renderQualifierWith (_ => "_") bound)
        _ => None)
      (authVars lower))

-- An ordinary binder: an extension of it is the whole domain.  The `*` is
-- offered, spelled with the program's own label, only when the body
-- extended one whose domain has patterns.
ordinaryBoundFailureMsg : ModuleCtx ->
  String ->
  Option String ->
  Authority ->
  String ->
  String ->
  Authority ->
  String
ordinaryBoundFailureMsg mctx name label lower lo hi upper =
  let head =
    "\{refusalSubject name} reaches \{lo} where only \{hi} is admitted, an authority the caller chooses"
  let extended =
    filterList
      (c => IdMap.has (authvarId c) mctx.mcCells.extendedBindersRef.value)
      (authVars upper)
  if authIsTop lower && isNonEmptyL extended then
    let tail = "; an extension of it is the whole domain, so "
    match filterList (c => domainHasPatterns (authvarDomain c)) extended
      c :: _ =>
        let n = optionOr hi (authvarName c)
        let star = starSpelling n (binderLabel mctx name n label)
        "\{head}\{tail}declare \{star}"
      [] =>
        "\{head}\{tail}perform the operation on the named argument and extend the value at the call site"
  else
    "\{head}; perform the operation on the named argument, or widen the declared row to the label bare"

-- The label binder [n] of binding [fn] is written under: the binding's
-- signature says, else the label of the atom the failed obligation came from
-- ([key]).
binderLabel : ModuleCtx -> String -> String -> Option String -> Option String
binderLabel mctx fn n key =
  let written = do
    ty <- omLookup fn mctx.mcCells.sigTyMapRef.value
    binderLabelIn mctx n ty
  orElseOpt written (map labelKeyName key)

-- The label a signature writes binder [n] under: its written domain
-- (`(n : String @L)`), else the first atom naming it (`<L n>`), else the
-- first `Authority L` index slot it fills.
binderLabelIn : ModuleCtx -> String -> Ty -> Option String
binderLabelIn mctx n ty = match lookupAssoc n (namedArgDomains ty)
  Some (Some d) => Some d.eatLabel
  _ =>
    match (atomBindersIn (a => atomNaming n a) ty
      ++ authSlotNamesIn mctx [] (slotLabelsNaming n) ty)
      l :: _ => Some l
      [] => None

slotLabelsNaming : String -> List Kind -> List Ty -> List String
slotLabelsNaming n ((KAuth l _) :: ks) ((TyVar m) :: as2) =
  if m == n then
    effLabelName l :: slotLabelsNaming n ks as2
  else
    slotLabelsNaming n ks as2
slotLabelsNaming n (_ :: ks) (_ :: as2) = slotLabelsNaming n ks as2
slotLabelsNaming _ _ _ = []

atomNaming : String -> EffAtomTy -> List String
atomNaming n a = match a.eatParam
  EPName m => if m == n then [a.eatLabel] else []
  _ => []

-- A label's name from its key (`labelKey`), without the defining module.
labelKeyName : String -> String
labelKeyName key = match reverseL (splitOnChar ':' key)
  last :: _ => last
  [] => key

binderIn : Ref (Map Int Unit) -> Authority -> Bool
binderIn table q =
  anyList (c => IdMap.has (authvarId c) table.value) (authVars q)

mentionsOpened : ModuleCtx -> Authority -> Bool
mentionsOpened mctx q =
  anyList
    (cell => IdMap.has (authvarId cell) mctx.mcCells.openedAuthvarsRef.value)
    (authVars q)

-- The upper term was recorded as a variable and has since been solved by
-- the scope — not substituted by an index equality with a written term,
-- which reads as the written bound it is.
solvedUpper : ModuleCtx -> Option Authority -> Bool
solvedUpper mctx (Some (AVar cell)) = match !cell
  ALink _ _ _ _ =>
    not (IdMap.has (authvarId cell) mctx.mcCells.indexSubstitutedRef.value)
  AUnbound _ _ _ _ _ => False
solvedUpper _mctx _ = False

-- The upper term was recorded as a variable and an index equality has since
-- given it a determined term: the bound is the index of the type the value is
-- used at, written there or inferred for another value of that type.
indexFixedUpper : ModuleCtx -> Option Authority -> Bool
indexFixedUpper mctx (Some (AVar cell)) = match !cell
  ALink _ _ _ _ =>
    IdMap.has (authvarId cell) mctx.mcCells.indexSubstitutedRef.value
  AUnbound _ _ _ _ _ => False
indexFixedUpper _mctx _ = False

-- Whether the signature of [fn] writes a constant in an `Authority` index
-- slot: an index that failed under it is then read as the bound [fn] declared.
signatureWritesIndex : ModuleCtx -> String -> Bool
signatureWritesIndex mctx fn = match omLookup fn mctx.mcCells.sigTyMapRef.value
  Some ty => isNonEmptyL (authSlotNamesIn mctx [] writtenIndexSlots ty)
  None => False

writtenIndexSlots : List Kind -> List Ty -> List Unit
writtenIndexSlots ((KAuth _ _) :: ks) ((TyAuth ps _) :: as2) =
  if listLen (authTermNames ps) < listLen ps then
    () :: writtenIndexSlots ks as2
  else
    writtenIndexSlots ks as2
writtenIndexSlots (_ :: ks) (_ :: as2) = writtenIndexSlots ks as2
writtenIndexSlots _ _ = []

-- ── the per-parameter VARIANCE gate (#1098, #1121) ─────────────
-- The arrow-row unifier's closed~closed arm demands equality, and a seam that
-- knows its direction relaxes that to sub-effecting through `unifyInto`.  A
-- type ARGUMENT at a non-covariant slot is where the relaxation must NOT
-- happen, in either direction:
--   * `#1098` — `box : Ref (Unit -> <> Unit)` assigned to `alias : Ref (Unit ->
--     <Stdout> Unit)`, then `alias := shout` writes a `<Stdout>` closure into
--     the cell `box` still reads as pure.  `callBox : Unit -> Unit` performs
--     Stdout and carries no row.
--   * `#1121` — `pureTaker : Taker (Unit -> Unit)` assigned to `wide : Taker
--     (Unit -> <IO> Unit)`, where `data Taker a = MkTaker (a -> Int)` puts `a`
--     in a DOMAIN.  No mutation anywhere; the laundering is pure contravariance.
-- Both are ANNOTATED-BINDING widenings met by `preunifySigsEx`' `unify`;
-- `unifyN`'s `TApp` arm IS the seam.  The guard unifies the argument with
-- `dcNonCovariant` set, so `closedRowEqCheck` reports a mismatch anywhere inside
-- it with the variance wording (`paramVarianceMismatchMsg`) rather than the
-- generic one, and `unifyInto` treats such a slot as equality rather than
-- descending directionally.  An open tail still has a metavariable to solve,
-- and solving one against a written row is instantiation rather than
-- interchange — the same caveat `unifyIndexRowN` documents
-- (its graded closed-row case) — so nothing changes for it.
--
-- This does narrow acceptance in the sound direction too.  A contravariant
-- NARROWING (`Taker (Unit -> <IO> Unit)` assigned where `Taker (Unit -> <>
-- Unit)` is declared) is genuinely safe and is rejected as well: a type
-- argument's polarity is a property of the constructor, not of the flow, and
-- equality is the only symmetric sound rule.
-- A covariant slot nested inside a non-covariant one is unified in the copy the
-- outer slot set, so it stays non-covariant.
paramVarianceGuard : DynCtx -> Option (List Polarity) -> Mono -> Mono -> Unit
paramVarianceGuard dyn slots b1 b2 = match nextSlot slots
  SlotCovariant => unifyIn dyn b1 b2
  SlotFixed | SlotUnseen => unifyIn { dyn | dcNonCovariant = True } b1 b2

-- The ONE read of the polarity table, and the place the WRITE-CHANNEL SEED
-- lives.  `Ref` and `Array` are the two mutable primitives (`stdlib/runtime.mdk`
-- — `Ref`/`setRef`, `arraySetUnsafe`/`arrayFill`); neither has a Medaka-visible
-- `data` declaration, so neither ever reaches `registerVariants` and
-- `inferParamPolarities` has no constructor field to derive their invariance
-- from.  They are therefore seeded, and seeded HERE rather than into the ref
-- itself: the Module path REPLACES that whole list per module
-- (`declEnvSeedDataUniverse`), so a value planted in `freshModuleCtx` would survive
-- on one entry path and be silently wiped on another — the exact
-- single-file-vs-cross-module split a seed must not have.
--
-- Exactly two seeds, not four.  `Vector`/`HashMap` are ordinary Medaka
-- types declared OVER these, so they inherit invariance transitively through
-- `paramOccurrences`' `TyApp` composition and must NOT be listed: a hardcoded
-- entry would be a second, unkeyed source of the same fact.
paramPolaritiesOf : ModuleCtx -> TabKey -> Option (List Polarity)
paramPolaritiesOf mctx key =
  paramPolaritiesByName mctx.mcCells.dataParamPolarityIdxRef.value key

unifyVars : DynCtx -> Ref Tyvar -> Ref Tyvar -> Unit
unifyVars dyn c1 c2 =
  if tyvarId c1 == tyvarId c2 then () else bindVar dyn c1 (TVar c2)

bindVar : DynCtx -> Ref Tyvar -> Mono -> Unit
bindVar dyn cell t =
  let level = tyvarLevel cell
  dyn.dcModule.mcCells.occursCheckFailed := False
  if isClosedLevel level then
    reportClosedVariable dyn.dcModule (tyvarId cell) None
  occursAdjust dyn.dcModule (tyvarId cell) level t
  if dyn.dcModule.mcCells.occursCheckFailed.value then
    ()
  else
    propagatePoison dyn.dcModule cell t
    notePin dyn cell t
    let shaped = takeJoinsShapedBy dyn.dcModule cell t
    let root = tyvarId cell
    cell := Link t
    moveOpenLits dyn.dcModule root t
    settleShapedJoins dyn shaped

-- The literals typed by the variable [root] follow it to the one it was bound to.
-- Bound to a type they are no longer open.
moveOpenLits : ModuleCtx -> Int -> Mono -> Unit
moveOpenLits mctx root t = match IdMap.get root mctx.mcCells.numlitOpen.value
  None => ()
  Some lits =>
    let others = IdMap.delete root mctx.mcCells.numlitOpen.value
    let target = rootIdOf t
    mctx.mcCells.numlitOpen :=
      if target < 0 then others else IdMap.insertWith LitJoin target lits others

-- A recorded join whose result a unification is shaping is decided by that
-- use, as it was before joins were delayed: once the result has its shape,
-- every alternative flows into it, its rows by equality (EFFECTS-SEMANTICS
-- §6.8) and its qualifier within the result's.  Deciding it later would let the
-- use first relate a row the alternatives then share to a closed row, which a
-- caller-supplied row can meet only by equality.
-- Linking the result to another variable shapes nothing.  The common case, a
-- variable that is no recorded result, costs one lookup.  The join is settled in the
-- context of the unification that shaped it, under the construct it was
-- recorded for (`PendingJoin`).
takeJoinsShapedBy : ModuleCtx -> Ref Tyvar -> Mono -> List PendingJoin
takeJoinsShapedBy mctx cell t =
  let id = tyvarId cell
  let roots = mctx.mcCells.pendingJoinRoots.value
  if IdMap.has id roots then
    let others = IdMap.delete id roots
    match normalize t
      TVar other =>
        mctx.mcCells.pendingJoinRoots := IdMap.insert (tyvarId other) () others
        []
      _ =>
        mctx.mcCells.pendingJoinRoots := others
        let (hits, kept) =
          partition (joinResultIs id) mctx.mcCells.pendingJoinsRef.value
        mctx.mcCells.pendingJoinsRef := kept
        hits
  else
    []

joinResultIs : Int -> PendingJoin -> Bool
joinResultIs id pj = match normalize pj.pjResult
  TVar c => tyvarId c == id
  _ => False

settleShapedJoins : DynCtx -> List PendingJoin -> Unit
settleShapedJoins _dyn [] = ()
settleShapedJoins dyn shaped =
  fold
    (_ pj =>
      fold
        (_ (loc, value) => joinValueInto dyn pj.pjContext loc pj.pjResult value)
        ()
        pj.pjValues)
    ()
    shaped

-- A poisoned variable is one an earlier diagnostic already explained; whatever
-- it is bound to inherits that, so an obligation on a variable reached only
-- through the poisoned one (the result of applying it, a field of its shape)
-- is not reported as a second, unexplained error.
propagatePoison : ModuleCtx -> Ref Tyvar -> Mono -> Unit
propagatePoison mctx cell t =
  if isPoisoned mctx (tyvarId cell) then poisonVars mctx (monoUnboundIds t)

-- Whether an error already explains the variable [id]: one this module poisoned, or one
-- that stands for a refused type (`refusedVar`), whichever module refused it.
export
isPoisoned : ModuleCtx -> Int -> Bool
isPoisoned mctx id = id < 0 || IdMap.has id mctx.mcCells.poisonedVars.value

export
poisonVars : ModuleCtx -> List Int -> Unit
poisonVars mctx ids =
  mctx.mcCells.poisonedVars :=
    fold (acc id => IdMap.insert id () acc) mctx.mcCells.poisonedVars.value ids
  dropLiveVars mctx ids

-- Takes [ids], variables an error now explains or a scheme now quantifies, out of the
-- module's live ones (`LiveMembers`).
export
dropLiveVars : ModuleCtx -> List Int -> Unit
dropLiveVars mctx ids =
  let live = mctx.mcCells.liveMembersRef.value
  if omSize live.lmIds > 0 then
    mctx.mcCells.liveMembersRef := { live |
      lmIds = fold (acc id => omDelete (intToString id) acc) live.lmIds ids,
    }

-- Follows a binding of a variable the enclosing method body must leave free
-- (`dcPins`).
notePin : DynCtx -> Ref Tyvar -> Mono -> Unit
notePin dyn cell t = match dyn.dcPins
  None => ()
  Some watch =>
    let namesAt id = map snd (filterList (v => fst v == id) watch.pwVars.value)
    match namesAt (tyvarId cell)
      [] => ()
      names =>
        let fixes =
          map
            (n => (n, dyn.dcModule.mcLoc))
            (match normalize t
              TVar other =>
                watch.pwVars :=
                  map (n => (tyvarId other, n)) names ++ watch.pwVars.value
                match (filterList
                  (n => not (elem n names))
                  (namesAt (tyvarId other)))
                  [] => []
                  met => names ++ met
              _ => names)
        watch.pwPins := watch.pwPins.value ++ fixes

-- Chunk A: record the union-find roots of every free var on either side of a
-- unification failure so a later obligation check can suppress a secondary
-- `ambiguous instance` cascade on the same (already-errored) var.
export
poisonMismatchVars : ModuleCtx -> Mono -> Mono -> Unit
poisonMismatchVars mctx a b =
  poisonVars mctx (monoUnboundIds a ++ monoUnboundIds b)

typeMismatch : DynCtx -> Mono -> Mono -> Unit
typeMismatch dyn a b =
  poisonMismatchVars dyn.dcModule a b
  typeMismatchReport (blamedDyn dyn a b) a b

-- The context a mismatch of [a] and [b] is reported in.  One of a pattern with the
-- type it meets is at that part of the pattern, and is no do-chain's monad.
blamedDyn : DynCtx -> Mono -> Mono -> DynCtx
blamedDyn dyn a b = match dyn.dcBlame
  None => dyn
  Some place => dynAtIfSome (place a b) { dyn | dcDo = None }

-- The do-chain a mismatch is blamed on: none once a report has been made for it.
activeDo : DynCtx -> Option DoCtx
activeDo dyn = do
  doCtx <- dyn.dcDo
  if doCtx.doReported.value then None else Some doCtx

mismatchHere : ModuleCtx -> Mono -> Mono -> String
mismatchHere mctx a b = typeMismatchMsg (typeScopeHere mctx) a b

typeMismatchReport : DynCtx -> Mono -> Mono -> Unit
typeMismatchReport dyn a b = match dyn.dcMethodMismatch
  Some mname =>
    let (declared, written) = mismatchSides (typeScopeHere dyn.dcModule) a b
    pushTypeError
      dyn.dcModule
      TMethodMismatch
      "method `\{mname}` has type \{written} but its interface declares \{declared}"
  None => match dyn.dcTupleCall
    Some (help, fix) => pushMismatchOncePerExpr dyn a b (Some help) fix
    None => typeMismatchReportJoin dyn a b

-- A mismatch inside the join of an `if` with no `else` branch is that `if`'s
-- missing branch: the branch is `()`, so the `then` branch must be Unit too.
-- Outside a do-lowered chain, a variable applied to arguments against a type
-- with no application to fill it names the interface that variable stands for.
typeMismatchReportJoin : DynCtx -> Mono -> Mono -> Unit
typeMismatchReportJoin dyn a b = match dyn.dcJoin
  Some JoinElselessIf =>
    pushMismatchOncePerExpr dyn a b (Some elselessIfHelp) None
  Some JoinAppend if appendsNumber a b =>
    pushMismatchOncePerExpr dyn a b (Some interpolateHelp) None
  _ => match (activeDo dyn, constrainedApplicationHelp dyn.dcModule a b)
    (None, Some help) => pushMismatchOncePerExpr dyn a b (Some help) None
    _ => typeMismatchReportRest dyn a b

-- One side is an unsolved variable applied to arguments (`m Unit`), the other a
-- type with no application for that variable to take (`Unit`, an arrow).  Such
-- a pair can only fail.  When the variable carries interface obligations, the
-- applied side is a value of a type implementing them and the other side is
-- not.  `unify` has no expected/actual role, and the same pair arises with the
-- applied side on either, so the text names neither side as the position.
constrainedApplicationHelp : ModuleCtx -> Mono -> Mono -> Option String
constrainedApplicationHelp mctx a b =
  map
    ((app, plain, ifaces) =>
      let (applied, bare) = mismatchSides (typeScopeHere mctx) app plain
      constrainedApplicationText applied bare ifaces)
    (orElseOpt (appliedVarIfaces mctx a b) (appliedVarIfaces mctx b a))

appliedVarIfaces : ModuleCtx -> Mono -> Mono -> Option (Mono, Mono, List String)
appliedVarIfaces mctx app plain = match (normalize app, normalize plain)
  (TApp _ _, TApp _ _) => None
  (TApp _ _, _) => match normalize (spineHead app)
    TVar cell => match ifacesConstrainingVar mctx (tyvarId cell)
      [] => None
      ifaces => Some (app, plain, ifaces)
    _ => None
  _ => None

-- The interfaces a pending call or impl obligation places on the variable
-- whose union-find root is [id], in first-recorded order, without repeats.
ifacesConstrainingVar : ModuleCtx -> Int -> List String
ifacesConstrainingVar mctx id =
  let pending = wAll mctx.mcCells.obls ++ wAll mctx.mcCells.implObls
  let onVar = filter (o => anyList (sameRootId id) o.pred.args) pending
  dedup (map (o => o.pred.iface.irName) onVar)

-- Each mismatch is reported at its own site, with or without a help line, so two
-- calls that clash the same way are two diagnostics.
typeMismatchReportRest : DynCtx -> Mono -> Mono -> Unit
typeMismatchReportRest dyn a b = match activeDo dyn
  Some doCtx => typeMismatchInDo dyn a b doCtx
  None => match firstTupleCallHint dyn.dcModule [a, b]
    -- P0-16: one side is a tuple-call residual (e.g. `z : Int; z = add(1, 2)`
    -- → `Type mismatch: Int vs (a, b) -> (a, b)`) — append the call-syntax hint.
    Some (help, fix) => pushMismatchOncePerExpr dyn a b (Some help) fix
    None =>
      match sameSpellingHint dyn.dcModule.mcCells.currentModuleRef.value a b
        Some help => pushMismatch dyn a b None (Some help)
        None =>
          let help =
            orElseOpt
              (shapeMismatchHint a b)
              (orElseOpt (importedCalleeHelp dyn) (functionValueHint a b))
          pushMismatch dyn a b (argumentNote dyn a b) help

-- Reports that [a], the type wanted, and [b] are not one, once for each binding, place
-- and pair of types.  A [note] follows the two types in the message.
pushMismatch : DynCtx -> Mono -> Mono -> Option String -> Option String -> Unit
pushMismatch dyn a b note help =
  let clause = option "" (n => "; \{n}") note
  recordOncePerBindingAs
    dyn.dcModule
    (mismatchHere dyn.dcModule a b)
    (mismatchDiag dyn a b clause help None)

-- The same, once for each expression.
pushMismatchOncePerExpr : DynCtx ->
  Mono ->
  Mono ->
  Option String ->
  Option (Loc, String) ->
  Unit
pushMismatchOncePerExpr dyn a b help fix =
  pushTypeErrorOncePerExpr dyn.dcModule (mismatchDiag dyn a b "" help fix)

mismatchDiag : DynCtx ->
  Mono ->
  Mono ->
  String ->
  Option String ->
  Option (Loc, String) ->
  TcDiag
mismatchDiag dyn a b clause help fix =
  let place = match dyn.dcArgument
    Some (WholeArgument call slot arg) if not
      (generatedHead dyn.dcCallee) => Some ArgumentPlace {
      apCall = firstExprLoc call,
      apWanted = slot,
      apGiven = arg,
    }
    _ => None
  TcDiag
    TTypeMismatch
    1
    dyn.dcModule.mcLoc
    "\{mismatchHere dyn.dcModule a b}\{clause}"
    help
    fix
    (TcClash (frozenClash (Mismatched a b place)))

-- The mismatch is inside an argument and the slot it fills: the pair reported is
-- a part of each (`List` and `Array`), which does not say what the argument is.
-- Silent when the pair is the two whole types, which the head already names,
-- and at a head desugar wrote, whose argument is not one the program wrote.
argumentNote : DynCtx -> Mono -> Mono -> Option String
argumentNote dyn a b = match dyn.dcArgument
  Some (WholeArgument _ slot arg) =>
    let whole = (ppMono slot, ppMono arg)
    let part = (ppMono a, ppMono b)
    if generatedHead dyn.dcCallee
      || whole == part
      || whole == (snd part, fst part) then
      None
    else
      let (takes, given) = mismatchSides (typeScopeHere dyn.dcModule) slot arg
      Some (argumentText dyn.dcCallee takes given)
  -- A part of an argument, held to its slot before the argument has a type.
  Some (PartOfArgument slot) =>
    let takes = ppMono slot
    if generatedHead dyn.dcCallee || takes == ppMono a || takes == ppMono b then
      None
    else
      Some (argumentPartText dyn.dcCallee takes)
  None => None

-- Desugar's own references start with `$`, which no surface name can.
generatedHead : Option String -> Bool
generatedHead None = False
generatedHead (Some name) = match splitOnChar '$' name
  "" :: _ :: _ => True
  _ => False

argumentText : Option String -> String -> String -> String
argumentText (Some name) slot arg =
  "the argument is `\{arg}` where `\{name}` takes `\{slot}`"
argumentText None slot arg =
  "the argument is `\{arg}` where `\{slot}` is expected"

argumentPartText : Option String -> String -> String
argumentPartText (Some name) slot =
  "this is in an argument where `\{name}` takes `\{slot}`"
argumentPartText None slot =
  "this is in an argument where `\{slot}` is expected"

-- The mismatch is at an application whose head is a selectively imported stdlib
-- name: the import, not an unqualified `name` from some other module, chose the type.
-- Silent unless the written import is `import m.{name}` itself: not an alias, not a
-- wildcard, not shadowed by the module's own definition of `name`, and not a
-- user module (whose names are the author's own business).
importedCalleeHelp : DynCtx -> Option String
importedCalleeHelp dyn = do
  name <- dyn.dcCallee
  let cells = dyn.dcModule.mcCells
  let decls = match cells.methodScopeCtxRef.value
    Some (ds, _, _) => ds
    None => []
  let plain =
    omLookup name cells.currentImportOriginsRef.value == Some name
      && importsByName name decls
      && not (elem name (declTopFnNames decls))
  let owned = dyn.dcModule.mcGraph.config.value.tcStdlibOwned
  match omLookup name cells.currentImportDefinersRef.value
    Some mid if plain && omHasKey mid owned =>
      Some
        "`\{name}` here is `\{mid}.\{name}` (selectively imported from `\{mid}`); an unqualified `\{name}` from any other module needs its own import"
    _ => None

-- Some `import m.{..}` of [decls] lists [name] with no alias.
importsByName : String -> List Decl -> Bool
importsByName name decls = any (importDeclNames name) decls

importDeclNames : String -> Decl -> Bool
importDeclNames name (DAttrib _ d) = importDeclNames name d
importDeclNames name (DUse _ (UseGroup _ ms) _) =
  any (m => useMemberOrigin m == name && useMemberLocal m == name) ms
importDeclNames _ _ = False

-- a mismatch inside a do-lowered chain: if it is the monad-shape (`m b`) vs
-- non-monad obligation, retarget to the tailored "do requires a monad" error;
-- otherwise fall back to the plain mismatch (the loc stays the do-block's).
typeMismatchInDo : DynCtx -> Mono -> Mono -> DoCtx -> Unit
typeMismatchInDo dyn a b doCtx
  | monoIsApp (normalize a) /= monoIsApp (normalize b) =
    recordDoMonadError dyn.dcModule doCtx
  | otherwise = pushMismatch dyn a b None None

-- This push site routes through `recordTypeError` like every other push, so this
-- path's detection reaches the counter too.  (The counter is not equal to the
-- list-length delta: see `recordTypeError`.)
recordDoMonadError : ModuleCtx -> DoCtx -> Unit
recordDoMonadError mctx doCtx =
  doCtx.doReported := True
  recordTypeError
    mctx
    (TcDiag
      TDoNotMonad
      1
      (Some doCtx.doLoc)
      (if doCtx.doDeferred then deferRequiresMonadMsg else doRequiresMonadMsg)
      None
      None
      TcAlone)

-- ── generalization & instantiation ────────────────────────────────────────
-- Quantify a mono for DISPLAY (the LSP hover fallback, `mapLocalSchemes`):
-- no defaulting, since the cells are shared with schemes already published
-- and a default written here would rewrite them after the fact.
export
generalize : ModuleCtx -> Mono -> Scheme
generalize mctx t = quantifyFree mctx [] pureRow t

-- [declared] are the authority cells a written signature binds, rigid through
-- the body and published as written, and those a goal of the binding's context
-- names (`suppliedByContext`); neither is defaulted.  [residual] are the
-- obligations the binding's scope kept over its own quantified authorities.
export
generalizeBindingDeclared : DynCtx ->
  Map Int Unit ->
  List AuthResidual ->
  EffRow ->
  Mono ->
  Scheme
generalizeBindingDeclared dyn declared residual force t =
  defaultDeferredPatLitsIn dyn dyn.dcModule.mcCells.currentLevel.value t
  defaultSourcelessAuthorities dyn.dcModule declared force t
  let scheme = quantifyFree dyn.dcModule residual force t
  closeVariables dyn.dcModule force t
  scheme

-- Whether generalizing [t] at the current level would quantify nothing: no type,
-- row or authority variable of it is the binding's own.
export
quantifiesNothing : ModuleCtx -> Mono -> Bool
quantifiesNothing mctx t =
  isEmptyL (freeGenVars mctx.mcCells.currentLevel.value t)
    && isEmptyL (freeEffvars mctx t)
    && isEmptyL (freeAuthvars mctx t)

quantifyFree : ModuleCtx -> List AuthResidual -> EffRow -> Mono -> Scheme
quantifyFree mctx residual force t =
  Forall
    (dedupI (freeGenVars mctx.mcCells.currentLevel.value t))
    (dedupI (freeEffvars mctx t ++ rowFreeEffvars mctx force))
    (dedupI (freeAuthvars mctx t ++ rowFreeAuthvars mctx force))
    residual
    force
    t

-- Lower every unbound var in [t] deeper than the current level down to the
-- current level, so a value-restricted (non-generalized) binding's vars can't be
-- picked up by an enclosing let's generalize.  Mirrors the lowering `unify`
-- performs via occursAdjust in the non-PVar pattern path.
export
lowerToCurrent : ModuleCtx -> Mono -> Unit
lowerToCurrent mctx t = match normalize t
  TVar cell => match !cell
    Unbound id lvl =>
      let current = mctx.mcCells.currentLevel.value
      if lvl > current then
        cell := Unbound id (loweredLevel mctx id None lvl current)
    Link t2 => lowerToCurrent mctx t2
  TCon _ _ => ()
  TRigid _ => ()
  TApp a b =>
    lowerToCurrent mctx a
    lowerToCurrent mctx b
  TFun a r b =>
    lowerToCurrent mctx a
    lowerRowLevels mctx mctx.mcCells.currentLevel.value r
    lowerToCurrent mctx b
  TAuth q => lowerAuthLevels mctx mctx.mcCells.currentLevel.value q
  TEff r =>
    lowerRowLevels mctx mctx.mcCells.currentLevel.value r
    ()
  TQual a q =>
    lowerAuthLevels mctx mctx.mcCells.currentLevel.value q
    lowerToCurrent mctx a

-- The declared variables among [vars], a type variable, a row or an authority
-- each, that a binding older than the just-closed scope now holds.  That
-- binding has one type, so such a variable is no longer the caller's to choose
-- (EFFECTS-SEMANTICS §5.1).  One solved to anything but a variable is not
-- listed: the checks of what a body requires report it.
export
escapedVariables : ModuleCtx -> List (String, Mono) -> List String
escapedVariables mctx vars =
  let outer = mctx.mcCells.currentLevel.value
  map fst (filterList (p => variableEscaped outer (snd p)) vars)

variableEscaped : Int -> Mono -> Bool
variableEscaped outer m = match normalize m
  TVar cell => tyvarLevel cell <= outer
  TEff row => match rowFlat row
    ([], [cell]) => effvarLevel cell <= outer
    _ => False
  TAuth q => match authNorm q
    AVar cell => authvarLevel cell <= outer
    _ => False
  _ => False

export
freeGenVars : Int -> Mono -> List Int
freeGenVars lvl t0 = before t0 []
  where
    -- The variables of [t], in order, before [later]: a spine nests to the left.
    before t later = match normalize t
      TVar cell =>
        if tyvarLevel cell > lvl then tyvarId cell :: later else later
      TApp a b => before a (before b later)
      TFun a _ b => before a (before b later)
      TQual a _ => before a later
      TCon _ _ | TRigid _ | TEff _ | TAuth _ => later

export
instantiate : ModuleCtx -> Scheme -> Mono
instantiate mctx (Forall ids evars avars residual _ t) =
  substMono
    mctx.mcGraph
    (freshSubst mctx ids)
    (freshEffSubst mctx evars)
    (freshAuthSubstFor mctx avars residual t pureRow)
    t

-- Like `freshAuthSubstFor`, returning the cells minted for the ids recorded
-- as existential; those are made rigid here.
export
freshAuthSubstOpening : ModuleCtx ->
  List Int ->
  Mono ->
  (List (Int, Authority), List (Ref Authvar))
freshAuthSubstOpening _mctx [] _ = ([], [])
freshAuthSubstOpening mctx ids body =
  freshAuthSubstOpeningIn mctx ids (authCellsIn body Map.empty)

-- The same, given the scheme's cells already collected (a record's binder
-- cells sit in its fields, not in its result).
export
freshAuthSubstOpeningIn : ModuleCtx ->
  List Int ->
  Map Int (Ref Authvar) ->
  (List (Int, Authority), List (Ref Authvar))
freshAuthSubstOpeningIn _mctx [] _ = ([], [])
freshAuthSubstOpeningIn mctx ids cells =
  let pairs =
    map
      (id =>
        let cell = freshInferenceAuthvar mctx id (IdMap.get id cells)
        (
          id,
          cell,
          IdMap.has id mctx.mcGraph.graphRun.ctorExistentialsRef.value,
        ))
      ids
  let opened =
    flatMap ((_, cell, isOpen) => if isOpen then [cell] else []) pairs
  mctx.mcCells.rigidAuthvarsRef :=
    fold
      (m cell => IdMap.insert (authvarId cell) () m)
      mctx.mcCells.rigidAuthvarsRef.value
      opened
  mctx.mcCells.openedAuthvarsRef :=
    fold
      (m cell => IdMap.insert (authvarId cell) () m)
      mctx.mcCells.openedAuthvarsRef.value
      opened
  (map ((id, cell, _) => (id, AVar cell)) pairs, opened)

export
freshSubst : ModuleCtx -> List Int -> List (Int, Mono)
freshSubst _mctx [] = []
freshSubst mctx (id :: rest) =
  let v = if isPoisoned mctx id then refusedVar mctx else freshVar mctx ()
  (id, v) :: freshSubst mctx rest

-- The quantified id of an error-recovery scheme for an ambiguous import.
-- `newTyvarId` counts up from zero, so a negative id stands for what a reported
-- error left unknown: each occurrence instantiates to a variable that is poisoned
-- on arrival, and no secondary obligation diagnostic is raised on it, in the
-- module of the error or in one that imports the scheme.
export
ambiguousImportTyvarId : Int
ambiguousImportTyvarId = 0 - 1

-- [names], each with a variable for a written type the program's error refuses:
-- poisoned here, and through its negative id (`ambiguousImportTyvarId`) in every
-- instance of a scheme that quantifies it.
export
refusedTvMap : ModuleCtx -> List String -> List (String, Mono)
refusedTvMap mctx names = map (n => (n, refusedVar mctx)) names

export
refusedVar : ModuleCtx -> Mono
refusedVar mctx =
  let id = ambiguousImportTyvarId - 1 - newTyvarId mctx.mcGraph ()
  let v = TVar (Ref (Unbound id mctx.mcCells.currentLevel.value))
  poisonMismatchVars mctx v v
  v

export
freshEffSubst : ModuleCtx -> List Int -> List (Int, Ref Effvar)
freshEffSubst _mctx [] = []
freshEffSubst mctx (id :: rest) =
  let cell = freshInferenceEffvar mctx ()
  (id, cell) :: freshEffSubst mctx rest

-- A record's row parameters, freshened for one use.  Each is a slot of the
-- record's own type [result], so they are read off it.
export
freshRecordRows : ModuleCtx -> Mono -> List (Int, Ref Effvar)
freshRecordRows mctx result =
  freshEffSubst mctx (IdMap.keys (effectRoots result Map.empty))

-- A use freshens each quantified authority to a flexible variable of the
-- current scope.  The fresh cell copies the binder's domain and name from the
-- scheme's own cell, found by id in the scheme body, forcing row and relations.
freshAuthSubstFor : ModuleCtx ->
  List Int ->
  List AuthResidual ->
  Mono ->
  EffRow ->
  List (Int, Authority)
freshAuthSubstFor _mctx [] _ _ _ = []
freshAuthSubstFor mctx ids residual body force =
  let related =
    residual
      |> flatMap (r => authVars r.arLower ++ authVars r.arUpper)
      |> map (cell => (authvarId cell, cell))
      |> Map.fromList
  let cells = authCellsIn body (authRowCells force related)
  map
    (id => (id, AVar (freshInferenceAuthvar mctx id (IdMap.get id cells))))
    ids

-- An instantiation's authority choice belongs to the current scope, at the
-- current level, like an instantiated row tail.  The fresh cell keeps the
-- binder's range: a pattern-ranging binder instantiates to a pattern-ranging
-- variable, or an exact element could reach it.  A quantified id with no
-- cell in the scheme is dead (nothing it would substitute remains), except
-- one minted pattern-ranging (`patternAuthIdsRef`): losing its source would
-- lose its range, so that is an internal error rather than a default.  A
-- constructor's existential binder is the one pattern-ranging id that may
-- have no cell: its cells are the fields', so one no field mentions is
-- phantom, and as dead as an ordinary phantom binder.
export
freshInferenceAuthvar : ModuleCtx -> Int -> Option (Ref Authvar) -> Ref Authvar
freshInferenceAuthvar mctx _ (Some source) =
  freshAuthvarRanged
    mctx
    (authvarDomain source)
    (authvarIsPattern source)
    (map withoutBound (authvarBinder source))
freshInferenceAuthvar mctx id None =
  if IdMap.has id mctx.mcGraph.graphRun.patternAuthIdsRef.value
    && not (IdMap.has id mctx.mcGraph.graphRun.ctorExistentialsRef.value) then
    panic
      "internal error: the pattern-ranging authority variable #\{intToString id} has no cell in the scheme that quantifies it, so its range would be lost at instantiation"
  else
    freshAuthvar mctx PUnit None

-- free generalizable authority variables: deeper than the current scope
freeAuthvars : ModuleCtx -> Mono -> List Int
freeAuthvars mctx t =
  generalizableAuthvars mctx (IdMap.values (authCellsIn t Map.empty))

rowFreeAuthvars : ModuleCtx -> EffRow -> List Int
rowFreeAuthvars mctx row =
  generalizableAuthvars mctx (IdMap.values (authRowCells row Map.empty))

generalizableAuthvars : ModuleCtx -> List (Ref Authvar) -> List Int
generalizableAuthvars mctx cells =
  flatMap
    (cell =>
      if authvarLevel cell > mctx.mcCells.currentLevel.value then
        [authvarId cell]
      else
        [])
    cells

-- An authority variable is quantified only where the published type gives a
-- caller a way to supply it: a qualified argument slot, or a goal the scheme
-- carries, whose instance supplies it ([declared]).  A variable that
-- occurs only in rows has no source, so publication takes the domain's top
-- for it rather than claiming an authority nothing determines.
defaultSourcelessAuthorities : ModuleCtx ->
  Map Int Unit ->
  EffRow ->
  Mono ->
  Unit
defaultSourcelessAuthorities mctx declared force t =
  let sources = qualifierAuthIds t declared
  let candidates = IdMap.values (authCellsIn t (authRowCells force Map.empty))
  fold
    (_ cell =>
      if authvarLevel cell > mctx.mcCells.currentLevel.value
        && not (IdMap.has (authvarId cell) sources) then
        linkAuthvar cell (authTop (authvarDomain cell)))
    ()
    candidates

export
lowerAuthLevels : ModuleCtx -> Int -> Authority -> Unit
lowerAuthLevels _ _ (AConst _) = ()
lowerAuthLevels mctx level q =
  fold
    (_ cell => match !cell
      AUnbound id lvl top pat name =>
        if lvl > level then
          let lowered = loweredLevel mctx id (authvarName cell) lvl level
          cell := AUnbound id lowered top pat name
      ALink _ _ _ _ => ())
    ()
    (authVars q)

export
freshTvMap : ModuleCtx -> List String -> List (String, Mono)
freshTvMap _mctx [] = []
freshTvMap mctx (n :: rest) = (n, freshVar mctx ()) :: freshTvMap mctx rest

export
freshEffMap : ModuleCtx -> List String -> List (String, Ref Effvar)
freshEffMap _mctx [] = []
freshEffMap mctx (n :: rest) = (n, freshEffvar mctx ()) :: freshEffMap mctx rest

export
freshAuthBinderRanged : ModuleCtx ->
  Bool ->
  (String, Param) ->
  (String, Ref Authvar)
freshAuthBinderRanged mctx pat (n, top) =
  (n, freshAuthvarRanged mctx top pat (Some (plainBinder n)))

-- [binder] with the domain a named argument of [written] writes for it.
export
withWrittenDomain : List (String, Option EffAtomTy) ->
  (String, Ref Authvar) ->
  (String, Ref Authvar)
withWrittenDomain written (n, cell) =
  let domain = binderDomainSurface (optionOr None (lookupAssoc n written))
  match !cell
    AUnbound id level top pat _ =>
      cell :=
        AUnbound
          id
          level
          top
          pat
          (Some AuthBinder { abName = n, abDomain = domain, abBound = None })
    ALink _ _ _ _ => ()
  (n, cell)

-- Every named argument with its written domain, if any.
export
namedArgDomains : Ty -> List (String, Option EffAtomTy)
namedArgDomains (TyFun (TyNamed n _ d) b) = (n, d) :: namedArgDomains b
namedArgDomains (TyFun _ b) = namedArgDomains b
namedArgDomains (TyConstrained _ t) = namedArgDomains t
namedArgDomains _ = []

export
freshAuthvar : ModuleCtx -> Param -> Option String -> Ref Authvar
freshAuthvar mctx top name =
  freshAuthvarRanged mctx top False (map plainBinder name)

-- [pat]: the variable ranges over the domain's patterns only (a binder
-- written `@L*` or `Authority L*`); its id is recorded so an instantiation
-- that cannot find its cell fails loudly (`freshInferenceAuthvar`).
export
freshAuthvarRanged : ModuleCtx ->
  Param ->
  Bool ->
  Option AuthBinder ->
  Ref Authvar
freshAuthvarRanged mctx top pat binder =
  let id = newEffvarId mctx.mcGraph ()
  if pat then
    mctx.mcGraph.graphRun.patternAuthIdsRef :=
      IdMap.insert id () mctx.mcGraph.graphRun.patternAuthIdsRef.value
  Ref (AUnbound id mctx.mcCells.currentLevel.value top pat binder)

-- What [readSlots] reads off the argument list of every registered head, given its
-- declared kinds, and of every abstract head [scope] gives kinds to.
export
authSlotNamesIn : ModuleCtx ->
  List (String, List Kind) ->
  (List Kind -> List Ty -> List a) ->
  Ty ->
  List a
-- Bound: recurses once per level of a type on a path Wasm runs, where a where-local go can cost a stack frame per level.
-- lint-disable-next-line rule-threaded-invariant
authSlotNamesIn mctx scope readSlots (TyApp a b) = match tyAppSpine (TyApp a b)
  (TyCon { tyConName = n, tyConOrigin = o }, args) =>
    match (appliedKinds
      mctx.mcCells.dataParamNameIndexRef.value
      (tyTabKey o n)
      args)
      Some kinds =>
        readSlots kinds args
          ++ flatMap (authSlotNamesIn mctx scope readSlots) args
      _ =>
        authSlotNamesIn mctx scope readSlots a
          ++ authSlotNamesIn mctx scope readSlots b
  (TyVar h, args) => match lookupAssoc h scope
    Some kinds =>
      readSlots kinds args
        ++ flatMap (authSlotNamesIn mctx scope readSlots) args
    None =>
      authSlotNamesIn mctx scope readSlots a
        ++ authSlotNamesIn mctx scope readSlots b
  _ =>
    authSlotNamesIn mctx scope readSlots a
      ++ authSlotNamesIn mctx scope readSlots b
authSlotNamesIn mctx scope readSlots (TyFun a b) =
  authSlotNamesIn mctx scope readSlots a
    ++ authSlotNamesIn mctx scope readSlots b
authSlotNamesIn mctx scope readSlots (TyTuple ts) =
  flatMap (authSlotNamesIn mctx scope readSlots) ts
authSlotNamesIn mctx scope readSlots (TyEffect _ _ t) =
  authSlotNamesIn mctx scope readSlots t
authSlotNamesIn mctx scope readSlots (TyConstrained _ t) =
  authSlotNamesIn mctx scope readSlots t
authSlotNamesIn mctx scope readSlots (TyNamed _ t _) =
  authSlotNamesIn mctx scope readSlots t
authSlotNamesIn mctx scope readSlots (TyQual t _ _) =
  authSlotNamesIn mctx scope readSlots t
authSlotNamesIn _mctx _ _ (TyCon {} | TyVar _ | TyRow _ _ _ | TyAuth _ _) = []

-- What [readAtom] reads off every effect atom a written type holds.
export
atomBindersIn : (EffAtomTy -> List a) -> Ty -> List a
atomBindersIn _ (TyVar _) = []
atomBindersIn _ (TyCon { tyConName = _ }) = []
atomBindersIn readAtom (TyApp a b) =
  atomBindersIn readAtom a ++ atomBindersIn readAtom b
atomBindersIn readAtom (TyFun a b) =
  atomBindersIn readAtom a ++ atomBindersIn readAtom b
atomBindersIn readAtom (TyTuple ts) = flatMap (atomBindersIn readAtom) ts
atomBindersIn readAtom (TyEffect atoms _ t) =
  flatMap readAtom atoms ++ atomBindersIn readAtom t
atomBindersIn readAtom (TyRow atoms _ _) = flatMap readAtom atoms
atomBindersIn _ (TyAuth _ _) = []
atomBindersIn readAtom (TyConstrained _ t) = atomBindersIn readAtom t
atomBindersIn readAtom (TyNamed _ t _) = atomBindersIn readAtom t
atomBindersIn readAtom (TyQual t _ _) = atomBindersIn readAtom t

-- Called by `generalize` before it quantifies [t]: a deferred literal-pattern var
-- that is about to become a scheme variable is `Int` instead, so a literal pattern
-- never makes a binding polymorphic.
defaultDeferredPatLitsIn : DynCtx -> Int -> Mono -> Unit
defaultDeferredPatLitsIn dyn lvl t = match openPatLits dyn.dcModule
  [] => ()
  lits => defaultPatLitVarsIn dyn (freeGenVars lvl t) lits

-- The types of the deferred literal patterns that are still variables, newest first.
-- PERF: every generalization asks, so a type bound since is dropped for good.
openPatLits : ModuleCtx -> List Mono
openPatLits mctx = match mctx.mcCells.patLitOpen.value
  [] => []
  lits =>
    let open = filterList isBareTyvarMono lits
    mctx.mcCells.patLitOpen := open
    open

-- Called where a body meets its written type, before the check that the body leaves the
-- type's variables to the caller: a deferred literal pattern over one of them is `Int`,
-- as it is when a type is generalized, so the check finds that variable fixed.
-- [declared] are the types that hold the variables.
export
settlePatLitsDeclared : DynCtx -> List Mono -> Unit
settlePatLitsDeclared dyn declared = match openPatLits dyn.dcModule
  [] => ()
  lits => defaultPatLitVarsIn dyn (flatMap monoUnboundIds declared) lits

-- [settlePatLitsDeclared] for an annotated expression: only the patterns deferred since
-- [before] of them were are its own.  One deferred earlier matched a variable of the
-- code around the annotation, which is not the annotation's to leave to a caller.
export
settlePatLitsSince : DynCtx -> Int -> List Mono -> Unit
settlePatLitsSince dyn before declared =
  match dyn.dcModule.mcCells.patLitDeferred.value
    [] => ()
    deferred =>
      defaultPatLitVarsIn
        dyn
        (flatMap monoUnboundIds declared)
        (map ((a, _, _) => a) (take (listLen deferred - before) deferred))

defaultPatLitVarsIn : DynCtx -> List Int -> List Mono -> Unit
defaultPatLitVarsIn dyn quantified xs0 = go xs0
  where
    go [] = ()
    go (a :: rest) =
      match normalize a
        TVar cell =>
          if containsI (tyvarId cell) quantified then
            unifyIn dyn (tconBuiltin "Int") a
        _ => ()
      go rest

-- The held field reads (`HeldFieldRead`) are settled oldest first, so the read
-- of a field's own field follows the read whose result it is.  One whose
-- receiver is still a variable stays held unless [final]: then it is resolved
-- as a read on an unknown receiver always was, by the record types that
-- declare the field, which reports the ambiguity.
--
-- A read is held only where it would have been that ambiguity, so the list is
-- empty throughout a program that has none.
export
settleFieldReads : ModuleCtx -> Bool -> Unit
settleFieldReads mctx final =
  settleFieldReadsWhere mctx (read => heldReceiverKnown read || final)

-- `settleFieldReads`, not final, answering the variables the resolved reads could bind:
-- those of each one's receiver and of the types it unifies through.
export
settleReadyReads : ModuleCtx -> List Int
settleReadyReads mctx =
  let reached = Ref []
  settleFieldReadsWhere mctx (read => match read
    HeldFieldRead receiver through _ _ if heldReceiverKnown read =>
      reached := flatMap monoUnboundIds (receiver :: through) ++ reached.value
      True
    _ => False)
  reached.value

-- [due] says whether a read is resolved now, asked just before it is.
settleFieldReadsWhere : ModuleCtx -> (HeldFieldRead -> Bool) -> Unit
settleFieldReadsWhere mctx due = match mctx.mcCells.fieldReadsHeld.value
  [] => ()
  held =>
    mctx.mcCells.fieldReadsHeld := []
    let kept = settleFieldReadsGo due (reverseL held)
    mctx.mcCells.fieldReadsHeld :=
      mctx.mcCells.fieldReadsHeld.value ++ reverseL kept

-- [reads] oldest first; the ones still held, oldest first.
settleFieldReadsGo : (HeldFieldRead -> Bool) ->
  List HeldFieldRead ->
  List HeldFieldRead
settleFieldReadsGo _ [] = []
settleFieldReadsGo due (read :: rest) =
  if due read then
    settleHeldFieldRead read
    settleFieldReadsGo due rest
  else
    read :: settleFieldReadsGo due rest

heldReceiverKnown : HeldFieldRead -> Bool
heldReceiverKnown (HeldFieldRead receiver _ _ _) = match normalize receiver
  TVar _ => False
  _ => True

settleHeldFieldRead : HeldFieldRead -> Unit
settleHeldFieldRead (HeldFieldRead _ _ _ settle) = settle ()

-- A `.value` read whose receiver is a variable of a level deeper than [level],
-- the one a closing level returns to.  Only the binding that closes could have
-- given that variable a type, so the read is what `.value` is on a receiver of
-- no known type, the `Ref` read; it is resolved before the level closes, and
-- the binding generalizes over the cell's contents as it always did.
refReadClosing : Int -> HeldFieldRead -> Bool
refReadClosing level (HeldFieldRead receiver _ isValue _) =
  isValue && varDeeperThan level receiver

varDeeperThan : Int -> Mono -> Bool
varDeeperThan level t = match normalize t
  TVar cell => match !cell
    Unbound _ lvl => lvl > level
    _ => False
  _ => False

-- Called when a level has closed.  The binding that closed it must not quantify
-- a variable a held read will still be unified through, or the scheme would
-- change under the uses already instantiated from it.  So the receiver of
-- everything still held, and each type its resolution unifies through, are
-- lowered to the level now current: the binding is monomorphic in the record
-- it reads or updates, and its first use fixes which record that is.
--
-- `exitLevel` resolves the reads whose receiver is known, and the `.value`
-- reads of `refReadClosing`, before it closes the level, not here: a read
-- resolved inside its level unifies with variables of that level, which the
-- binding may still generalize.
keepFieldReadsMonomorphic : ModuleCtx -> Unit
keepFieldReadsMonomorphic mctx =
  each (lowerHeldFieldRead mctx) mctx.mcCells.fieldReadsHeld.value

lowerHeldFieldRead : ModuleCtx -> HeldFieldRead -> Unit
lowerHeldFieldRead mctx (HeldFieldRead receiver through _ _) =
  lowerToCurrent mctx receiver
  each (lowerToCurrent mctx) through

-- A local binding does not quantify the container of an index assignment it discards
-- (`settleIndexDiscards`): the type its uses give the container decides whether the
-- update is lost.  At level 0 a top-level binding has closed, whose container is its
-- callers' to choose and so has no type to decide by.
keepIndexDiscardsMonomorphic : ModuleCtx -> Unit
keepIndexDiscardsMonomorphic mctx =
  if mctx.mcCells.currentLevel.value > 0 then
    each
      ((container, _, _) => lowerToCurrent mctx container)
      mctx.mcCells.indexDiscardsHeld.value

export
unifyAll : DynCtx -> Mono -> List Mono -> Unit
unifyAll dyn t xs0 = go xs0
  where
    go [] = ()
    go (x :: xs) =
      unifyIn dyn t x
      go xs

-- THE qual-entry resolution: a cross-module constrained callee's whole recorded
-- constraint fact — slots, declared prefix, and argument vectors — from ONE
-- `(definer module, exported name)` decision.  `None` ⇒ not an explicitly-imported name,
-- or that name owns no qual ids entry.
export
qualConstraintDecl : ModuleCtx -> String -> Option CDeclared
qualConstraintDecl mctx name = do
  (src, origin) <- qualConstraintKey mctx name
  slots <- qualPredicateSlots mctx.mcGraph src origin
  Some (qualDeclOf mctx.mcGraph src origin slots)

-- The predicate slots recorded for the function [origin] of module [src], a key
-- `qualConstraintKey` formed.  `None` means that function is unconstrained, and its
-- callers then pass no dictionary.  A prelude function whose signature has a context
-- must therefore have a row: its absence is a missing record, never an answer.
export
qualPredicateSlots : GraphCtx -> String -> String -> Option (List PredicateSlot)
qualPredicateSlots gctx src origin =
  match (lookupQualPayload
    src
    origin
    gctx.crossRun.crossModuleFunPredicateSlotsQualRef.value)
    Some slots => Some slots
    None =>
      if src == preludeModuleId && isPreludeDictName gctx origin then
        panic
          "internal error: the prelude function '\{origin}' has a constrained signature and no recorded constraint row, so a call to it would lose its dictionary"
      else
        None

isPreludeDictName : GraphCtx -> String -> Bool
isPreludeDictName gctx n = match gctx.markSetsRef.value
  Some ms => omHasKey n ms.msPreludeDictNames
  None => False

qualDeclOf : GraphCtx -> String -> String -> List PredicateSlot -> CDeclared
qualDeclOf gctx src origin stored =
  let slots = predicateSlotCSlots stored
  CDeclared {
    cdSlots = slots,
    cdPrefix =
      clampPrefix
        slots
        (lookupQualPayload
          src
          origin
          gctx.crossRun.crossModuleFunConstraintDeclaredQualRef.value),
    -- S-xmod-vector-supply (#1868/#1867): the vectors of the SAME entry.  An ABSENT row
    -- is `[]`, which `zipSlotVecs` reads as "no vector recoverable" for every slot —
    -- byte-identically the pre-slice cross-module behaviour, so a callee registered with
    -- ids but no args is unaffected.  S-inferred-vector-supply (#1869): an INFERRED callee
    -- is no longer automatically in that class — `registerInferredFor` writes a real row
    -- when it recovers one, and writes none (this arm) when it recovers nothing.
    cdArgs = predicateSlotArgs stored,
  }

-- the (import-source module, ORIGINAL exported name) key a cross-module callee's qual
-- entries live under; `None` ⇒ a name `importDefinersOf` gives no row.
--
-- #739 fix follow-up: an aliased import's surface name is resolved to its ORIGINAL
-- exported name before keying the qual tables (they are attributed under the defining
-- name).  A plain import / non-alias defaults to the name itself.  Without this,
-- `{set as hmSet}` of a constrained `hash_map.set` misses (qual has `(hash_map, set)`,
-- not `(hash_map, hmSet)`), the slot lookup comes back empty and `inferDictAtFound`
-- DROPS the Hash dict → `no matching impl for dispatch` at run/build.
--
-- Factored out by U1b (#1482) so `qualConstraintFor` (slots) and
-- `qualConstraintIds` (ids only) cannot drift on WHICH entry they resolve to.  Two
-- readers of one table that re-derive the key independently is the shape this seam
-- already pays for elsewhere; there is one derivation.
export
qualConstraintKey : ModuleCtx -> String -> Option (String, String)
qualConstraintKey mctx name =
  map
    (src => (
      src,
      optionOr name (omLookup name mctx.mcCells.currentImportOriginsRef.value),
    ))
    (omLookup name mctx.mcCells.currentImportDefinersRef.value)

-- first-match lookup in a `(definer module, exported name)`-keyed qual table.
--
-- B-2.2-f (#1113): ONE polymorphic function where there were two byte-identical
-- monomorphic copies (the arity and interfaces lookups).  The declared-prefix
-- sidecar's payload is a SCALAR, so a third copy could not have shared their `List X`
-- shape anyway — and three identical bodies is where `rule-duplicate-body` starts
-- collecting disables.
export
lookupQualPayload : String -> String -> QualTable a -> Option a
lookupQualPayload src name t = head (qualRowsAt src name t)

-- B-2.2-f (#1113): a recorded prefix, clamped to the slots it indexes into; an ABSENT
-- one stays `CDPUnknown`, which every reader must treat as WITHHOLD (prefix 0).  Do not
-- "simplify" the absent arm to `CDPLen 0` — `CDPLen 0` is a recorded state a real entry
-- can hold, and collapsing the two erases the only signal that a write site is missing.
export
clampPrefix : List CSlot -> Option CDeclaredPrefix -> CDeclaredPrefix
clampPrefix _ None = CDPUnknown
clampPrefix _ (Some CDPUnknown) = CDPUnknown
clampPrefix slots (Some (CDPLen k)) = CDPLen (minI k (listLen slots))

-- instantiate a scheme, returning both the mono and the instantiation's
-- substitution, so a caller can recover specific quantified variables and pose
-- the scheme's context at this instance
export
instantiateTracked : ModuleCtx -> Scheme -> (Mono, MethodInstantiationSubst)
instantiateTracked mctx scheme =
  let inst = instantiateMethodTracked mctx scheme
  (inst.mtiBody, inst.mtiSubstitution)

export
instantiateMethodTracked : ModuleCtx -> Scheme -> MethodTrackedInstantiation
instantiateMethodTracked mctx (Forall ids evars avars residual force body) =
  let typeSubst = freshSubst mctx ids
  let effectSubst = freshEffSubst mctx evars
  let authSubst = freshAuthSubstFor mctx avars residual body force
  MethodTrackedInstantiation {
    mtiBody = substMono mctx.mcGraph typeSubst effectSubst authSubst body,
    mtiForce = substRow mctx.mcGraph effectSubst authSubst force,
    mtiResidual =
      map
        (r => AuthResidual {
          arLower = substAuth authSubst r.arLower,
          arUpper = substAuth authSubst r.arUpper,
          arExact = r.arExact,
        })
        residual,
    mtiSubstitution = MethodInstantiationSubst {
      misTypeSubst = typeSubst,
      misEffectSubst = effectSubst,
      misAuthSubst = authSubst,
    },
  }

-- Only term occurrences incur the forcing row and the scheme's residual
-- obligations, which become obligations of the using scope. Type probes,
-- constructor patterns and dictionary elaboration use effect-neutral
-- instantiation.
export
forceInstantiation : ModuleCtx -> String -> MethodTrackedInstantiation -> Mono
forceInstantiation mctx name inst =
  performEffect mctx mctx.mcCells.curEffect inst.mtiForce
  fold
    (_ r => wantAuthorityFrom mctx (Some name) r.arExact r.arLower r.arUpper)
    ()
    inst.mtiResidual
  inst.mtiBody

export
instantiateValueTracked : ModuleCtx ->
  String ->
  Scheme ->
  MethodTrackedInstantiation
instantiateValueTracked mctx name scheme =
  let inst = instantiateMethodTracked mctx scheme
  let _ = forceInstantiation mctx name inst
  mctx.mcGraph.graphRun.grants.gsLastInst := Some (
    scheme,
    inst.mtiSubstitution.misAuthSubst,
    inst.mtiSubstitution.misEffectSubst,
  )
  inst

-- pair each declared slot with the argument vector its signature recorded.  The vector
-- list is a PREFIX (the kept constraint args), so a slot past its end, or with an empty vector at its position, gets `[]`, which every consumer
-- reads as "no vector recoverable".
export
zipSlotVecs : List CSlot -> List (List Mono) -> List (CSlot, List Mono)
zipSlotVecs [] _ = []
zipSlotVecs (s :: rest) [] = (s, []) :: zipSlotVecs rest []
zipSlotVecs (s :: rest) (v :: vs) = (s, v) :: zipSlotVecs rest vs

-- Chunk D: if one of [a]/[b] is a still-unbound literal var and the other is
-- concrete-headed, tag that literal's loc with [kind] so the reframe can use
-- site-specific wording.  Pure state capture — never alters unification.
export
noteNumlitCtx : ModuleCtx -> Mono -> Mono -> JoinContext -> Unit
noteNumlitCtx mctx a b kind =
  tagNumlitCtxIf mctx a b kind
  tagNumlitCtxIf mctx b a kind

-- Tag EVERY literal whose var shares [v]'s root (not just the first) when [other]
-- has a concrete head — so a heterogeneous list forcing several literals to one
-- type tags them all with the same [kind], letting their reframed messages dedup to
-- a single "list elements have different types" line.
tagNumlitCtxIf : ModuleCtx -> Mono -> Mono -> JoinContext -> Unit
tagNumlitCtxIf mctx v other kind
  | hasHeadTycon other = tagAllLitLocs mctx v kind
  | otherwise = ()

tagAllLitLocs : ModuleCtx -> Mono -> JoinContext -> Unit
tagAllLitLocs mctx v kind =
  match IdMap.get (rootIdOf v) mctx.mcCells.numlitOpen.value
    Some lits =>
      mctx.mcCells.numlitCtxTags :=
        fold
          (tags l => IdMap.insert (locSpanKey l) kind tags)
          mctx.mcCells.numlitCtxTags.value
          (litLocList lits)
    None => ()

-- The arrow a callee presents, introduced when its shape is still unknown.
export
calleeArrow : DynCtx -> Mono -> (Mono, EffRow, Mono)
calleeArrow dyn ft = match normalize ft
  TFun dom row res => (dom, row, res)
  _ =>
    let dom = freshVar dyn.dcModule ()
    let row = openRow dyn.dcModule ()
    let res = freshVar dyn.dcModule ()
    unifyIn dyn ft (TFun dom row res)
    (dom, row, res)

-- The type a `Ref` cell stores, read verbatim: the read is a directed flow out
-- of the cell, so a stored qualifier survives it.  A cell whose shape is still
-- unknown takes the `Ref` shape here.
export
refStored : DynCtx -> Mono -> Mono
refStored dyn t = match normalize t
  TApp (TCon "Ref" _) inner => inner
  _ =>
    let inner = freshVar dyn.dcModule ()
    unifyIn dyn t (TApp (tconBuiltin "Ref") inner)
    inner

export
instantiateLegacyVarTracked : ModuleCtx ->
  String ->
  Int ->
  Scheme ->
  MethodTrackedInstantiation
instantiateLegacyVarTracked mctx x id s =
  match lookupSchemeObls x id mctx.mcCells.schemeObligationsRef.value
    Some obs =>
      let inst = instantiateValueTracked mctx x s
      recordSchemeCallObligations mctx id obs inst.mtiSubstitution
      inst
    -- #673: schemeObligationsRef is a PER-MODULE ref (reset per module), so a CROSS-MODULE
    -- constrained binding used as a plain EVar has NO entry here.  For a PRELUDE binding
    -- (`println : Display a => …`, the #673 repro) the plain-`instantiate` fallback silently
    -- DROPPED its call obligation, so `check` false-greened on `println (Foo 1)` / a 6-tuple
    -- with no Display while `run`/`build` (dict elaboration is a separate net) rejected.
    None => match declaredCrossModuleObls mctx x
      Some obs =>
        let inst = instantiateValueTracked mctx x s
        recordSchemeCallObligations mctx id obs inst.mtiSubstitution
        inst
      None => instantiateValueTracked mctx x s

-- #673: the declared call obligations of a CROSS-MODULE constrained binding [x] used as a
-- plain EVar, in schemeObligations shape (`(iface, quantified-var-id VECTOR)` list) so the
-- caller records them exactly like the same-module `Some obs` branch.  TWO source-EXACT
-- lookups, NEVER a name-only whole-table scan (both correctness- and perf-unsound, #673 rework):
--
--   (1) qualConstraintFor x — a USER import resolves through currentImportDefinersRef to the
--       ACTUAL owning module's (src, name) qual entry, so a same-named import from a DIFFERENT
--       module (foo's constrained `bar` vs baz's unconstrained `bar`, where `x` resolves to
--       baz) can never be misattributed.  It also gates on the cheap currentImportDefinersRef
--       membership, so only a genuine import pays a scan — not every unconstrained/local var.
--   (2) coreSchemeObligationsRef — core's OWN captured schemeObligationsRef (snapshotted right
--       after the core pass, before the first module's `freshModuleCtx`).  It answers a
--       prelude name (1) has no row for: `importDefinersOf` gives a row to each constrained
--       prelude function the module's scope binds, and to none where a graph has no mark sets.
--   (3) #1114/#845 — crossModuleSchemeOblsQualRef, the (module, name)-attributed
--       snapshot of every USER module's own schemeObligationsRef.  Lookups (1) and (2)
--       between them cover only DECLARED contexts (funConstraintsRef, whose inferred
--       half is `dictEligibleSetRef`-gated and empty on the check path) and CORE.  An
--       UNSIGNATURED constrained export of a user module — `export f x = go x where go
--       n = n + 1`, whose `Num a =>` is inferred, not written — is in NEITHER, so its
--       obligation was dropped at every importing call site and `check` false-greened
--       on `f "abc"` (`run` panicked `unknown op '+'`; `build` exited 0 and the binary
--       SEGFAULTED).  Per DICT-SEMANTICS §4.2 D6(a) a declared and an inferred context
--       defer identically — §4 `(gen)`/`(gen-sig)` put both on the SCHEME — so the
--       cross-module use site must read the store that holds the scheme context, which
--       is exactly what the same-module use site reads one branch up.
--
-- ORDER: (1) then (3) then (2).  (1) stays first, so every SIGNED callee resolves exactly
-- as it did.  (3) precedes (2) because (3) is IMPORT-SCOPED and (2) is a program-global
-- bare-NAME table.  The disjointness does not come from `currentImportDefinersRef`
-- (that is (1)'s gate; (3) reads `importedSchemeOblsRef`): (3)'s table is rebuilt per module
-- from THIS module's own `DUse` decls, and no module writes a `DUse` for the implicit
-- prelude, so no arm of `importedSchemeOblEntries` ever emits one.  The populations are therefore
-- disjoint by construction, and the one case where both could answer — a user module exporting a
-- name core also defines — is exactly the case where the import-scoped answer is the right one.
export
declaredCrossModuleObls : ModuleCtx -> String -> Option (List VecObl)
declaredCrossModuleObls mctx x = match qualConstraintDecl mctx x
  -- S-xmod-vector-supply (#1868/#1867): lookup (1) reads the WHOLE qual entry, not just
  -- its slots.  Reading the slots alone is what made this lookup the truncation point:
  -- the slot lifter lifted each slot to a ONE-argument obligation, so an imported
  -- `Ix a Bool =>` was re-checked as the unary goal `Ix Int` — which matched `impl Ix
  -- Int Char` and ACCEPTED an unsatisfiable program (#1868), and matched two impls and
  -- REJECTED a legal one (#1867).  The same-module branch one level up
  -- (`schemeObligationsRef`) has carried the full vector since #1161; this is the
  -- cross-module twin of that fact, and `substVecOblArgs` already knows how to
  -- instantiate it.
  Some d => Some (vecOblsOfSlotVecs (zipSlotVecs d.cdSlots d.cdArgs))
  None => match qualSchemeOblsFor mctx x
    Some obs => Some obs
    None => omLookup x mctx.mcGraph.crossRun.coreSchemeObligationsRef.value

-- #1114 (#845): lookup (3) of declaredCrossModuleObls — the SCHEME context of a
-- cross-module callee, keyed by the LOCAL spelling this module writes.  The table is
-- `importedSchemeOblsRef`, rebuilt per module from THIS module's own `DUse` decls (see
-- `importedSchemeOblEntries`), so a hit is already source-exact: an entry exists only
-- because one of this module's imports names the module that defines it.
--
-- SPELLING-complete on purpose, and that is the whole reason this is a per-module
-- table rather than another `currentImportDefinersRef` gate.  `importDefinersOf` is
-- populated only from `UseGroup` (`importedBindings` answers `None` for `UseWild` and
-- `Some []` for `UseAlias`), so anything gated on it is a rule about ONE of the three
-- import spellings.  Measured on the pre-fix binary, all three cross-module spellings
-- dropped the obligation for an unsignatured constrained callee, and `import m.*` /
-- `import m as A` dropped it for a SIGNATURED one too — so gating this lookup the same
-- way would have drained exactly one cell of a 2x3 matrix and left the rule
-- spelling-matched, which is the shape #674/#1070 warn about.  Keying by the local
-- spelling covers all three arms with one rule and no per-spelling branch at the
-- READ site.
qualSchemeOblsFor : ModuleCtx -> String -> Option (List VecObl)
qualSchemeOblsFor mctx name =
  omLookup name mctx.mcCells.importedSchemeOblsRef.value

-- lift each already-paired dict slot, WITH its recorded predicate argument vector, to a
-- vector obligation, skipping slots with no interface.
--
-- The pairing of interfaces with ids happens once, in the slot pairing, so this function
-- cannot be handed a mispaired input.
--
-- The vector is the point (#1868/#1867): emitting `voArgs = []` unconditionally — the
-- "shattered per-tyvar dict slots" reading of the function-constraints table — would make
-- `substVecOblArgs` instantiate through `substMonos o.voIds`, i.e. ONE argument per
-- slot.  For a binary predicate that is not a weaker obligation, it is a DIFFERENT one:
-- `Ix a Bool` re-checked as `Ix Int`.  An empty vector still means exactly what it meant
-- (`voArgs = []` ⇒ the historical ids-only path), so a slot past the args prefix — a
-- module with no args row — is byte-identically unchanged.
vecOblsOfSlotVecs : List (CSlot, List Mono) -> List VecObl
vecOblsOfSlotVecs [] = []
vecOblsOfSlotVecs ((s, v) :: rest)
  | s.csIface.irName == "" = vecOblsOfSlotVecs rest
  | otherwise = xmodVecObl s v :: vecOblsOfSlotVecs rest

-- ONE cross-module slot's obligation.  The admission rule is `declaredOblMixed`'S,
-- Deliberately and argument-FOR-ARGUMENT — this is the same fact for an IMPORTED callee
-- that that function records for a same-module one, and a channel that admitted a wider
-- argument class on one side of a module boundary than the other would be a new
-- divergence, not a fix.  Exactly two classes carry:
--   * a BARE tyvar — `substOblArgs` maps it through the call's instantiation subst, and
--     an id that subst does not carry skips the whole predicate (fails CLOSED, as the
--     ids-only path always did);
--   * a GROUND argument — no tyvars anywhere, so the signature's mono IS the call's mono.
-- #1937 adds a THIRD class, in lockstep with the same widening on the two same-module
-- channels (`declaredOblMixed`, `residualMixedPred`) — the header's own argument is why
-- it could not land on one side alone:
--   * a STRUCTURED argument mentioning a tyvar (`Ix a (List b)`) — `substOblArgs` now
--     recurses through `TApp`/`TFun` and substitutes at every tyvar LEAF, so the
--     importer's goal is the instantiated `Ix Int (List Bool)` rather than the defining
--     signature's cell carried across the boundary.  A leaf id the subst does not carry
--     still skips the whole predicate, exactly as the bare class does.
-- A slot past the args prefix still falls back to `voArgs = []`, today's per-tyvar goal.
-- [voIds] holds the deferred-on ids IN ORDER, per `VecObl`'s invariant — NOT `[s.csId]`,
-- which is only the LEAD one and would understate a `Ix a b =>` vector.
xmodVecObl : CSlot -> List Mono -> VecObl
xmodVecObl s v
  | s.csId == 0 = VecObl { voIface = s.csIface, voIds = [], voArgs = v }
  | isEmptyL v || isEmptyL (flatMap xmodOblArgId v) =
    VecObl { voIface = s.csIface, voIds = [s.csId], voArgs = [] }
  | otherwise =
    VecObl { voIface = s.csIface, voIds = flatMap xmodOblArgId v, voArgs = v }

-- map each (iface, scheme-var-id VECTOR) through the instantiation subst to this
-- call's monos, pushing ONE joint obligation per predicate onto the call channel
-- (`Windowed UObligation`).  [originId] is the occurrence's own #837 binding
-- id (threaded from instantiateVarTrackedId's [id] — the binding this re-instantiation
-- was deferred by; 0 = anchorless), stored on the record so a later increment (I2) can
-- read it without a second migration.  If ANY id is absent from the subst (shouldn't
-- happen for a quantified var) the whole predicate is skipped — a partial vector would
-- be a different predicate (#607).  [subst] is the whole instantiation: the goal's
-- rows and authorities are this use's, as its types are.
export
recordSchemeCallObligations : ModuleCtx ->
  Int ->
  List VecObl ->
  MethodInstantiationSubst ->
  Unit
recordSchemeCallObligations mctx originId xs0 subst = go xs0
  where
    go [] = ()
    go (o :: rest) = match substVecOblArgs mctx.mcGraph o subst
      Some monos =>
        -- `schemeObligationsRef` and its cross-module mirrors
        -- store `VecObl`, whose interface half is an identity-carrying `IfaceRef`, so this
        -- site never records `OriginUnresolved`.
        recordObl
          mctx
          Predicate {
            iface = o.voIface,
            args = monos,
          }
          originId
          PSchemeReinst
          mctx.mcLoc
        go rest
      None => go rest

-- #1161: this predicate's goal at THIS call's instantiation.  An ids-only entry
-- (`voArgs == []`) takes the historical `substMonos` path unchanged; a vector-carrying
-- entry maps its tyvar LEAVES through [subst] and keeps everything else as written.
-- `None` (an unmapped quantified id) still skips the whole predicate: a partial vector
-- is a different predicate (#607).
substVecOblArgs : GraphCtx ->
  VecObl ->
  MethodInstantiationSubst ->
  Option (List Mono)
substVecOblArgs gctx o subst
  | isEmptyL o.voArgs = substMonos o.voIds subst.misTypeSubst
  | otherwise = substOblArgs gctx o.voIds o.voArgs subst

-- #837: (name, id)-keyed lookup over schemeObligationsRef.  id /= 0 keys the
-- occurrence's binding EXACTLY; id == 0 falls to the bare-name scan (today's path).
export
lookupSchemeObls : String ->
  Int ->
  List ((String, Int), List VecObl) ->
  Option (List VecObl)
lookupSchemeObls x 0 table = lookupSchemeOblsByName x table
lookupSchemeObls x id table0 = go table0
  where
    go [] = None
    go (((n2, i2), v) :: rest)
      | i2 == id && n2 == x = Some v
      | otherwise = go rest

-- name-only scan (first match) — the bare-name fallback.
lookupSchemeOblsByName : String ->
  List ((String, Int), List VecObl) ->
  Option (List VecObl)
lookupSchemeOblsByName _ [] = None
lookupSchemeOblsByName x (((n2, _), v) :: rest)
  | n2 == x = Some v
  | otherwise = lookupSchemeOblsByName x rest

-- [actual] flows INTO a slot of type [expected] — a call argument into the
-- callee's domain, a signed body into its signature, a supplied field, an
-- annotated expression, an impl body into its method type — so the direction is
-- known: at a covariant position the actual's row must be within the expected's,
-- at a contravariant one the reverse, and a non-covariant type-constructor slot
-- demands equality (`paramVarianceGuard`). A closed lower row already covered
-- by the upper row's known labels imposes no constraint on its tail. Closed
-- pairs are checked directionally. Inside an inference scope, open rows become
-- solver constraints. A flexible upper type acquires a positive envelope rather
-- than copying the first value's closed rows. Other shape equations use ordinary
-- `unify`, including the order a plain type mismatch names the two sides in:
-- `unifyInto` names the slot first,
-- as a call argument's `unify` did; `unifyIntoOrd True` names the value first,
-- as an annotation and a supplied field do (through `argumentIntoOrd`).
export
unifyInto : DynCtx -> Bool -> Mono -> Mono -> Unit
unifyInto dyn pos e a = unifyIntoOrd dyn False pos e a

-- [valueFirst] is only the operand order of the fallback `unify`.
export
unifyIntoOrd : DynCtx -> Bool -> Bool -> Mono -> Mono -> Unit
unifyIntoOrd dyn valueFirst pos e a =
  if monoHasPackedArrow e || monoHasPackedArrow a then
    if pos then
      recordFileValueFlow dyn.dcModule dyn.dcModule.mcLoc e a
    else
      recordFileValueFlow dyn.dcModule dyn.dcModule.mcLoc a e
  unifyIntoStep dyn valueFirst pos e a

-- Capture a directed judgment once; recursive descent does not rescan every
-- remaining type subtree for packed arrows.
unifyIntoStep : DynCtx -> Bool -> Bool -> Mono -> Mono -> Unit
unifyIntoStep dyn valueFirst pos e a =
  unifyIntoN dyn valueFirst pos (normalize e) (normalize a)

unifyIntoN : DynCtx -> Bool -> Bool -> Mono -> Mono -> Unit
unifyIntoN dyn _ True (TVar cell) (lower@(TFun _ _ _)) =
  bindValueUpper dyn cell lower
unifyIntoN dyn _ True (TVar cell) (lower@(TApp _ _)) =
  bindValueUpper dyn cell lower
unifyIntoN dyn _ False (lower@(TFun _ _ _)) (TVar cell) =
  bindValueUpper dyn cell lower
unifyIntoN dyn _ False (lower@(TApp _ _)) (TVar cell) =
  bindValueUpper dyn cell lower
-- A qualified value reaching a flexible slot gives it a qualified shape with
-- an allowance above the value's authority, so several values can converge.
unifyIntoN dyn _ True (TVar cell) (lower@(TQual _ _)) =
  bindValueUpper dyn cell lower
unifyIntoN dyn _ False (lower@(TQual _ _)) (TVar cell) =
  bindValueUpper dyn cell lower
-- A flexible slot the qualified value flows OUT OF keeps the qualifier as it
-- is, so a composed or partially applied function still names its authority.
unifyIntoN dyn _ _ (TVar cell) (t@(TQual _ _)) = bindVar dyn cell t
unifyIntoN dyn _ _ (t@(TQual _ _)) (TVar cell) = bindVar dyn cell t
-- Qualified into qualified: the flowing side's authority must be within the
-- receiving side's.  Qualified into plain forgets; plain into qualified can
-- only be admitted when the qualifier admits the domain's top, since nothing
-- bounds the plain value (the application site refines this with α).
unifyIntoN dyn vf pos (TQual e qe) (TQual a qa) =
  if pos then
    wantAuthority dyn.dcModule qa qe
  else
    wantAuthority dyn.dcModule qe qa
  unifyIntoStep dyn vf pos e a
unifyIntoN dyn vf pos (TQual e qe) a =
  if pos then wantAuthority dyn.dcModule (authTop (authDomainTop qe)) qe
  unifyIntoStep dyn vf pos e a
unifyIntoN dyn vf pos e (TQual a qa) =
  if pos then () else wantAuthority dyn.dcModule (authTop (authDomainTop qa)) qa
  unifyIntoStep dyn vf pos e a
unifyIntoN dyn _ _ (TAuth qe) (TAuth qa) = unifyIndex dyn.dcModule qa qe
unifyIntoN dyn vf pos (TFun e1 er e2) (TFun a1 ar a2) =
  unifyIntoStep dyn vf (not pos) e1 a1
  rowInto dyn pos (effrowNorm er) (effrowNorm ar)
  unifyIntoStep dyn vf pos e2 a2
unifyIntoN dyn vf pos (e@(TApp e1 e2)) (a@(TApp a1 a2))
  | spineHeadsClash e a = unifyOrdered dyn vf e a
  | otherwise = match slotVariance dyn.dcModule e1
    SlotCovariant =>
      unifyIntoStep dyn vf pos e1 a1
      unifyIntoStep dyn vf pos e2 a2
    SlotFixed => unifyOrdered dyn vf e a
    SlotUnseen => unifyIntoUnseen dyn vf pos e1 e2 a1 a2
unifyIntoN dyn vf _ e a = unifyOrdered dyn vf e a

-- The receiving application's head is one the checker cannot read a variance
-- from: a variable, or a declaration with none recorded.  The two spines are
-- made equal first, which is all an unread head admits, and the slot is read
-- again: a variable the value's own head has just solved (`?f := List`) now
-- has a variance and the argument flows by it; a head still unread (a rigid
-- `f`, two variables) holds the argument by equality (EFFECTS-SEMANTICS §7).
unifyIntoUnseen : DynCtx -> Bool -> Bool -> Mono -> Mono -> Mono -> Mono -> Unit
unifyIntoUnseen dyn vf pos e1 e2 a1 a2 =
  unifyOrdered dyn vf e1 a1
  match slotVariance dyn.dcModule e1
    SlotCovariant => unifyIntoStep dyn vf pos e2 a2
    SlotFixed | SlotUnseen =>
      unifyOrdered { dyn | dcNonCovariant = True } vf e2 a2

-- A flexible receiving slot acquires the value's shape, not its first closed
-- row. Positive arrows get inference allowances with directed lower bounds;
-- domains and invariant constructor arguments keep ordinary HM equality.
-- This is the same structural envelope as a produced-value join, so a generic
-- choice cannot depend on which callback happens to be supplied first.
bindValueUpper : DynCtx -> Ref Tyvar -> Mono -> Unit
bindValueUpper dyn cell lower =
  dyn.dcModule.mcCells.occursCheckFailed := False
  occursAdjust dyn.dcModule (tyvarId cell) (tyvarLevel cell) lower
  if not dyn.dcModule.mcCells.occursCheckFailed.value then
    let upper =
      optionOrFresh
        dyn.dcModule
        (joinProducedEnvelope (valueJoinOps
          dyn
          JoinArgument
          collectValueAllowance) [
          (dyn.dcModule.mcLoc, lower),
        ])
    recordFileValueFlow dyn.dcModule dyn.dcModule.mcLoc upper lower
    bindVar dyn cell upper

collectValueAllowance : DynCtx -> List EffRow -> EffRow
collectValueAllowance dyn rows =
  let cell = freshInferenceEffvar dyn.dcModule ()
  EffectSolver.registerValueAllowance dyn.dcModule.mcCells.effectSummaries cell
  let upper = EffRow [] (Some cell)
  fold (_ lower => rowInto dyn True upper lower) () rows
  upper

unifyOrdered : DynCtx -> Bool -> Mono -> Mono -> Unit
unifyOrdered dyn True e a = unifyIn dyn a e
unifyOrdered dyn False e a = unifyIn dyn e a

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

export
monoHasNonCovariantSlot : ModuleCtx -> Mono -> Bool
monoHasNonCovariantSlot mctx t = match normalize t
  TApp a b =>
    monoSlotNonCovariant mctx a
      || monoHasNonCovariantSlot mctx a
      || monoHasNonCovariantSlot mctx b
  TFun a _ b => monoHasNonCovariantSlot mctx a || monoHasNonCovariantSlot mctx b
  TVar _ | TCon _ _ | TRigid _ | TEff _ | TQual _ _ | TAuth _ => False

-- Whether the slot applied at the node above [hd] must hold its argument by
-- equality: every slot but one the checker reads as covariant.  The same read
-- `paramVarianceGuard` makes, so the two agree on which slots count.
monoSlotNonCovariant : ModuleCtx -> Mono -> Bool
monoSlotNonCovariant mctx hd = match slotVariance mctx hd
  SlotCovariant => False
  SlotFixed | SlotUnseen => True

-- What the checker can say of the slot applied at the node above [hd].
-- [SlotUnseen] is a slot with no variance to read (`openSlotPolarities`); it
-- is held by equality like a fixed one, and differs only in that solving a
-- variable head can still give it a variance.
data SlotVariance = SlotCovariant | SlotFixed | SlotUnseen

slotVariance : ModuleCtx -> Mono -> SlotVariance
slotVariance mctx hd = nextSlot (openSlotPolarities mctx hd)

nextSlot : Option (List Polarity) -> SlotVariance
nextSlot (Some (PCo :: _)) = SlotCovariant
nextSlot (Some (_ :: _)) = SlotFixed
nextSlot (Some [] | None) = SlotUnseen

-- The polarities of the slots still open above [head], the next one applied
-- first, or None when the head has no variance the checker can read: a type
-- variable, flexible or rigid, stands for any constructor, and a declaration
-- with no recorded row (an `extern data`, which has no constructor fields to
-- derive one from) says nothing about its parameters.  `List` and the tuples
-- are the language's own and covariant.  This is the one reader of a slot's
-- variance: a directed flow, a join and an equality all ask it, so none of them
-- can read an unseen slot as covariant while another holds it fixed.
openSlotPolarities : ModuleCtx -> Mono -> Option (List Polarity)
openSlotPolarities mctx head = match headTyconMono head
  Some (HkDecl key) =>
    let slot = monoSpineDepth head
    match paramPolaritiesOf mctx key
      Some polarities => Some (drop slot polarities)
      None => map (drop slot) (builtinPolarities key)
  _ => None

-- `List` and the tuples have no declaration to record a polarity row for.
export
builtinPolarities : TabKey -> Option (List Polarity)
builtinPolarities (TkIdent (Ident NsType origin name)) =
  if not (identOriginFold True (_ => False) origin) then
    None
  else if name == "List" then
    Some [PCo]
  else
    map (arity => replicate arity PCo) (tupleTagArity name)
builtinPolarities _ = None

-- The same judgment where only the argument's type is at hand (a pipe, a
-- composition, a dispatch spine): the type's own qualifier or the top.
export
applicationRowTyped : DynCtx -> Mono -> Mono -> Mono -> EffRow
applicationRowTyped dyn ft xt result = match normalize ft
  TFun dom row res =>
    argumentIntoTyped dyn dom xt
    bindFrom dyn result res
    row
  _ =>
    let unknown = openRow dyn.dcModule ()
    unifyIn dyn ft (TFun xt unknown result)
    unknown

argumentIntoTyped : DynCtx -> Mono -> Mono -> Unit
argumentIntoTyped dyn dom xt = match normalize dom
  TQual d q =>
    unknownAtSlot dyn xt d q
    unifyInto dyn True d xt
    wantSlotAuthority dyn.dcModule xt (typeAuthority (authDomainTop q) xt) q
  _ => unifyInto dyn True dom xt

-- The type of the slot an operator's operands flow into, the type its
-- interface goal is recorded at and, for an operator that returns its
-- operands' type, its result.  An operand is an argument of the operator's
-- method, so a qualified one flows into the method's parameter as an argument
-- does (`unifyInto`): the slot keeps or forgets a qualifier by its position,
-- and the goal is at the type the method receives, not at an operand's
-- written qualifier.  Operands that carry no qualifier are equated; the flow
-- adds nothing a qualifier does not bring.
export
operandSlot : DynCtx -> Mono -> Mono -> Mono
operandSlot dyn lt rt =
  if monoHasQualifier lt || monoHasQualifier rt then
    let slot = freshVar dyn.dcModule ()
    unifyInto dyn True slot lt
    unifyInto dyn True slot rt
    slot
  else
    unifyIn dyn lt rt
    lt

-- Inference owns source locations and variance metadata; effect_values owns
-- the structural join. Unknown constructor slots remain exact.
export
joinValueTypes : DynCtx -> JoinContext -> List (Option Loc, Mono) -> Mono
joinValueTypes dyn context values =
  let upper =
    optionOrFresh
      dyn.dcModule
      (joinProduced
        (valueJoinOps dyn context (_ =>
          collectRows (joinCellOf dyn.dcModule.mcGraph)))
        values)
  let _ =
    map
      ((loc, lower) => recordFileValueFlow dyn.dcModule loc upper lower)
      values
  upper

export
valueJoinOps : DynCtx ->
  JoinContext ->
  (DynCtx -> List EffRow -> EffRow) ->
  ValueJoinOps (Option Loc)
valueJoinOps dyn context collector =
  let ops = decidingJoinOps dyn context collector
  { ops | vjoDefer = values => deferJoin dyn.dcModule context collector values }

-- The join services that decide on the spot: resolving a recorded join
-- must not record it again.
decidingJoinOps : DynCtx ->
  JoinContext ->
  (DynCtx -> List EffRow -> EffRow) ->
  ValueJoinOps (Option Loc)
decidingJoinOps dyn context collector = ValueJoinOps {
  vjoEqual = joinValueEqual dyn context,
  vjoCovariants = producedSlotCovariants dyn.dcModule,
  vjoFreshType = freshVar dyn.dcModule,
  vjoFreshRow = openRow dyn.dcModule,
  vjoCollectRows = collector dyn,
  vjoFreshAuth = top => AVar (freshAuthvar dyn.dcModule top None),
  vjoCollectAuth = collectAuthAllowance dyn.dcModule,
  vjoDefer = _ => None,
}

-- Alternatives with no shape yet (`if c then f else g` over two parameters)
-- are not equated: equality would give both the same latent row before a
-- later use shapes one of them.  Inside a binding scope the join is recorded
-- and decided when the scope closes (§6.8); outside one it is decided now.
deferJoin : ModuleCtx ->
  JoinContext ->
  (DynCtx -> List EffRow -> EffRow) ->
  List (Option Loc, Mono) ->
  Option Mono
deferJoin mctx context collector values =
  if EffectSolver.hasSummaryScope mctx.mcCells.effectSummaries
    && distinctVariables values then
    let result = freshVar mctx ()
    mctx.mcCells.pendingJoinsRef :=
      PendingJoin {
          pjResult = result,
          pjValues = values,
          pjLevel = mctx.mcCells.currentLevel.value,
          pjContext = context,
          pjCollector = collector,
        }
        :: mctx.mcCells.pendingJoinsRef.value
    mctx.mcCells.pendingJoinRoots :=
      IdMap.insert (rootIdOf result) () mctx.mcCells.pendingJoinRoots.value
    Some result
  else
    None

-- At least two different unshaped alternatives: a single alternative, or one
-- variable met on every branch, has nothing to join.
distinctVariables : List (Option Loc, Mono) -> Bool
distinctVariables values =
  let roots =
    fold
      (acc (_, value) => match normalize value
        TVar cell => IdMap.insert (tyvarId cell) () acc
        _ => acc)
      Map.empty
      values
  listLen (IdMap.keys roots) >= 2

-- Decide every join recorded at this level or deeper: the ones the closing
-- scope owns, which sit at the front of the list.  A top-level group decides
-- all of its joins, since the routes of the methods it uses are fixed when it
-- closes.  Newest first, so an outer join shapes its alternatives before an
-- inner join whose result is one of them is decided from that shape.
export
resolvePendingJoins : DynCtx -> Int -> Unit
resolvePendingJoins dyn level = go ()
  where
    go () = match dyn.dcModule.mcCells.pendingJoinsRef.value
      pj :: rest =>
        if pj.pjLevel >= level then
          dyn.dcModule.mcCells.pendingJoinsRef := rest
          resolvePendingJoin dyn pj
          go ()
      [] => ()

-- Decide the joins of the closing scope that have an alternative with a shape by now,
-- keeping the others.
export
resolveShapedJoins : DynCtx -> Unit
resolveShapedJoins dyn =
  let mctx = dyn.dcModule
  let level = mctx.mcCells.currentLevel.value
  let (shaped, kept) =
    partition
      (pj =>
        pj.pjLevel >= level
          && anyList (value => not (isUnshaped (snd value))) pj.pjValues)
      mctx.mcCells.pendingJoinsRef.value
  mctx.mcCells.pendingJoinsRef := kept
  each (resolvePendingJoin dyn) shaped

-- Decide the joins of the closing scope whose every alternative is closed, answering
-- the variables of their results.  What a closed alternative's rows and qualifiers come
-- to hold is collected by the join whenever it is decided; an open alternative could
-- still become a type with a row or qualifier of its own, so its join waits.
export
resolveClosedJoins : DynCtx -> List Int
resolveClosedJoins dyn =
  let mctx = dyn.dcModule
  let level = mctx.mcCells.currentLevel.value
  let (closed, kept) =
    partition
      (pj =>
        pj.pjLevel >= level
          && allList (value => monoClosed (snd value)) pj.pjValues)
      mctx.mcCells.pendingJoinsRef.value
  let reached = flatMap (pj => monoUnboundIds pj.pjResult) closed
  if isNonEmptyL closed then
    mctx.mcCells.pendingJoinsRef := kept
    each (resolvePendingJoin dyn) closed
  reached

-- Settle the joins a local binding scope recorded before the binding
-- generalizes.  A join whose alternatives are all still unshaped variables of
-- an enclosing level (the enclosing function's parameters) is handed to the
-- enclosing scope, its result lowered to that level so the binding cannot
-- generalize over it, exactly as equating it with those variables would; a
-- later use there may still shape an alternative.  Any other join is decided
-- now, including one whose result is already outer but which has a local
-- alternative: handing it out would let the binding generalize that
-- alternative while the join still constrains it.
export
settlePendingJoins : DynCtx -> Int -> Unit
settlePendingJoins dyn level =
  let postponed = settlePending dyn level []
  dyn.dcModule.mcCells.pendingJoinsRef :=
    reverseL postponed ++ dyn.dcModule.mcCells.pendingJoinsRef.value

settlePending : DynCtx -> Int -> List PendingJoin -> List PendingJoin
settlePending dyn level postponed0 = go postponed0
  where
    go postponed = match dyn.dcModule.mcCells.pendingJoinsRef.value
      pj :: rest =>
        if pj.pjLevel >= level then
          dyn.dcModule.mcCells.pendingJoinsRef := rest
          if joinOfOuterVariables level pj then
            lowerTyvarLevel dyn.dcModule (level - 1) pj.pjResult
            go ({ pj | pjLevel = level - 1 } :: postponed)
          else
            resolvePendingJoin dyn pj
            go postponed
        else
          postponed
      [] => postponed

joinOfOuterVariables : Int -> PendingJoin -> Bool
joinOfOuterVariables level pj =
  isUnshaped pj.pjResult
    && allList (value => isOuterVariable level (snd value)) pj.pjValues

isOuterVariable : Int -> Mono -> Bool
isOuterVariable level t = match normalize t
  TVar cell => tyvarLevel cell < level
  _ => False

lowerTyvarLevel : ModuleCtx -> Int -> Mono -> Unit
lowerTyvarLevel mctx level t = match normalize t
  TVar cell => match !cell
    Unbound id old =>
      if old > level then
        cell := Unbound id (loweredLevel mctx id None old level)
    Link _ => ()
  _ => ()

-- A scope whose bindings do not generalize hands its recorded joins to the
-- enclosing scope.
export
postponePendingJoins : ModuleCtx -> Int -> Unit
postponePendingJoins mctx level =
  mctx.mcCells.pendingJoinsRef :=
    lowerPending level mctx.mcCells.pendingJoinsRef.value

lowerPending : Int -> List PendingJoin -> List PendingJoin
lowerPending level (pj :: rest)
  | pj.pjLevel >= level =
    { pj | pjLevel = level - 1 } :: lowerPending level rest
lowerPending _ pending = pending

-- Decide a join at the close of its scope.  A result a unification shaped
-- was decided then (`takeJoinsShapedBy`); one still shaped here is decided
-- the same way.
resolvePendingJoin : DynCtx -> PendingJoin -> Unit
resolvePendingJoin dyn pj = match normalize pj.pjResult
  TVar _ =>
    unifyIn
      dyn
      pj.pjResult
      (resolveDeferredJoin
        (decidingJoinOps dyn pj.pjContext pj.pjCollector)
        pj.pjValues)
  _ => settleShapedJoins dyn [pj]

-- A receiving qualified slot's allowance: one flexible variable of the
-- current scope, bounded below by every value that reaches the slot.
collectAuthAllowance : ModuleCtx -> List Authority -> Authority
collectAuthAllowance mctx lowers =
  let top = match lowers
    q :: _ => authDomainTop q
    [] => PUnit
  let cell = freshAuthvar mctx top None
  fold (_ q => wantAuthority mctx q (AVar cell)) () lowers
  AVar cell

export
optionOrFresh : ModuleCtx -> Option Mono -> Mono
optionOrFresh mctx None = freshVar mctx ()
optionOrFresh _mctx (Some value) = value

joinValueEqual : DynCtx -> JoinContext -> Option Loc -> Mono -> Mono -> Unit
joinValueEqual outer context loc left right =
  unifyIn (joinDyn outer context loc left right) left right

-- One alternative of a join whose result a use has already shaped.
joinValueInto : DynCtx -> JoinContext -> Option Loc -> Mono -> Mono -> Unit
joinValueInto outer context loc result value =
  bindFrom (joinDyn outer context loc result value) result value

joinDyn : DynCtx -> JoinContext -> Option Loc -> Mono -> Mono -> DynCtx
joinDyn outer context loc left right =
  let dyn = dynAtIfSome loc outer
  noteNumlitCtx dyn.dcModule left right context
  { dyn | dcJoin = Some context }

export
producedSlotCovariants : ModuleCtx -> Mono -> List Bool
producedSlotCovariants mctx head = match openSlotPolarities mctx head
  Some polarities => map isCovariantPolarity polarities
  None => []

isCovariantPolarity : Polarity -> Bool
isCovariantPolarity PCo = True
isCovariantPolarity _ = False

export
raiseAuthvarLevel : Int -> Ref Authvar -> Unit
raiseAuthvarLevel level cell = match !cell
  AUnbound id _ top pat name => cell := AUnbound id level top pat name
  ALink _ _ _ _ => ()

export
polarityAt : List Polarity -> Int -> Polarity
polarityAt [] _ = PCo
polarityAt (q :: rest) i = if i <= 0 then q else polarityAt rest (i - 1)

export
freshVars : ModuleCtx -> Int -> List Mono
freshVars mctx n
  | n <= 0 = []
  | otherwise = freshVar mctx () :: freshVars mctx (n - 1)

export
lowerOwnedRoot : ModuleCtx -> Int -> Mono -> Unit
lowerOwnedRoot mctx owner m = match normalize m
  TVar cell => if tyvarLevel cell == owner then lowerToCurrent mctx m
  _ => ()

-- the (id, level) of every UNBOUND tyvar in [t] (sibling of monoUnboundIds, but
-- carrying the level so registerOneAmbiguous can tell a this-group constraint var
-- from a deeper inner-generalized one that merely leaked into the obligation list).
export
monoUnboundVarLevels : Mono -> List (Int, Int)
monoUnboundVarLevels t = match normalize t
  TVar cell => [(tyvarId cell, tyvarLevel cell)]
  TCon _ _ => []
  TRigid _ => []
  TApp a b => monoUnboundVarLevels a ++ monoUnboundVarLevels b
  TFun a _ b => monoUnboundVarLevels a ++ monoUnboundVarLevels b
  TEff _ => []
  TAuth _ => []
  TQual a _ => monoUnboundVarLevels a

-- Container covariance cannot install a confinement wrapper on a function
-- already packed inside the value. Retain the directed flows until the row
-- solver closes, including the lower rows of produced-value joins.
export
recordFileValueFlow : ModuleCtx -> Option Loc -> Mono -> Mono -> Unit
recordFileValueFlow mctx loc upper lower =
  wPush mctx.mcCells.fileValueFlows (loc, upper, lower)

-- Each domain a binding is called at flows into the parameter a clause takes
-- there, so a parameter the clause's body holds to a qualifier gives it to the
-- binding's callers.  [meeting] gives, parameter by parameter, the context in which
-- it meets a domain; a parameter it has none for meets it in [dyn].
export
unifySourceDomains : DynCtx ->
  List (Mono -> DynCtx) ->
  Int ->
  Mono ->
  Mono ->
  Unit
unifySourceDomains dyn meeting arity owned actual =
  if arity <= 0 then
    ()
  else match (normalize owned, normalize actual)
    (TFun domain _ result, TFun param _ body) =>
      let (here, later) = match meeting
        at :: rest => (at domain, rest)
        [] => (dyn, [])
      let (taken, given) = flowSides here param domain
      unifyIn here given taken
      unifySourceDomains dyn later (arity - 1) result body
    _ => unifyIn dyn owned actual
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "qualRowsAt" false) (mem "WholeLabelRead" true) (mem "QualTable" false) (mem "AbsorptionEvent" true) (mem "CDeclared" true) (mem "CDeclaredPrefix" true) (mem "CSlot" true) (mem "ArgumentRead" true) (mem "DynCtx" true) (mem "HeldFieldRead" true) (mem "JoinContext" true) (mem "LitLocs" true) (mem "Kind" true) (mem "MethodInstantiationSubst" true) (mem "MethodTrackedInstantiation" true) (mem "ObligationSite" true) (mem "OblProjection" true) (mem "PendingJoin" true) (mem "Polarity" true) (mem "Predicate" true) (mem "PredicateSlotArgs" true) (mem "Provenance" true) (mem "UObligation" true) (mem "Windowed" true) (mem "DoCtx" false) (mem "dynFor" false) (mem "GraphCtx" false) (mem "PinWatch" true) (mem "ModuleCtx" false) (mem "PredicateSlot" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "monoClosed" false) (mem "matchEqRow" false) (mem "locSpanKey" false) (mem "authCellsIn" false) (mem "effectCells" false) (mem "authRowCells" false) (mem "cellIdSet" false) (mem "containsI" false) (mem "dedupI" false) (mem "effectRoots" false) (mem "effvarLevel" false) (mem "hasHeadTycon" false) (mem "headTyconMono" false) (mem "isBareTyvarMono" false) (mem "isUnshaped" false) (mem "joinCellOf" false) (mem "litLocList" false) (mem "minLevelOf" false) (mem "monoHasPackedArrow" false) (mem "monoHasQualifier" false) (mem "monoIsApp" false) (mem "monoSpineDepth" false) (mem "monoUnboundIds" false) (mem "newEffvarId" false) (mem "qualifierAuthIds" false) (mem "rowOfMembers" false) (mem "rootIdOf" false) (mem "sameRootId" false) (mem "spineHead" false) (mem "spineHeadsClash" false) (mem "substAuth" false) (mem "substMono" false) (mem "substMonos" false) (mem "substOblArgs" false) (mem "substRow" false) (mem "tconBuiltin" false) (mem "tyAppSpine" false) (mem "tyvarId" false) (mem "xmodOblArgId" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "dynAtIfSome" false) (mem "wAll" false) (mem "wPush" false) (mem "currentScopeStore" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "appliedKinds" false) (mem "declTopFnNames" false) (mem "domainHasPatterns" false) (mem "tyTabKey" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "firstExprLoc" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "firstTupleCallHint" false) (mem "noteTypeErrorDetected" false) (mem "pushTypeError" false) (mem "pushTypeErrorAt" false) (mem "pushTypeErrorHelp" false) (mem "pushTypeErrorOnce" false) (mem "pushTypeErrorOncePerExpr" false) (mem "recordOncePerBindingAs" false) (mem "recordTypeError" false) (mem "typeScopeHere" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "authorityWholeLabelCause" false) (mem "authorityUnheldCause" false) (mem "locKey" false) (mem "authorityCoverMsg" false) (mem "authorityIndexMsg" false) (mem "authorityOrderMsg" false) (mem "authorityPathRefusal" false) (mem "orderRefusal" false) (mem "orderRefusalMsg" false) (mem "namePatternRefusal" false) (mem "namePatternRefusalMsg" false) (mem "refusalSubject" false) (mem "authorityTermTextIn" false) (mem "closedVariableMsg" false) (mem "existentialEscapeMsg" false) (mem "closedJoinMismatchMsg" false) (mem "closedRowMismatchMsg" false) (mem "constrainedApplicationText" false) (mem "contraRowMsg" false) (mem "deferRequiresMonadMsg" false) (mem "doRequiresMonadMsg" false) (mem "elselessIfHelp" false) (mem "appendsNumber" false) (mem "interpolateHelp" false) (mem "indexRowMismatchMsg" false) (mem "joinMismatchMsg" false) (mem "paramVarianceMismatchMsg" false) (mem "pathRefusalClause" false) (mem "pathRefusalText" false) (mem "patternIndexMsg" false) (mem "renderFlatRow" false) (mem "residualFailureMsg" false) (mem "mismatchSides" false) (mem "sameSpellingHint" false) (mem "sharedLabelClause" false) (mem "shapeMismatchHint" false) (mem "functionValueHint" false) (mem "typeMismatchMsg" false) (mem "starSpelling" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "PathRefusal" true) (mem "orderKey" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "AuthBinder" true) (mem "Authority" true) (mem "Authvar" true) (mem "authConsts" false) (mem "authDomainTop" false) (mem "authHasVars" false) (mem "authIsPattern" false) (mem "authIsTop" false) (mem "closedLevel" false) (mem "isClosedLevel" false) (mem "scopeLevel" false) (mem "authJoinAll" false) (mem "authNorm" false) (mem "authOrder" false) (mem "authRetag" false) (mem "authSplit" false) (mem "authSub" false) (mem "authHolds" false) (mem "authTop" false) (mem "authOpenTextVars" false) (mem "authUnknownTextVars" false) (mem "authUnheldTexts" false) (mem "authvarDomain" false) (mem "authvarId" false) (mem "authvarIsPattern" false) (mem "authvarLevel" false) (mem "authvarBinder" false) (mem "authvarBound" false) (mem "renderQualifierWith" false) (mem "withoutBound" false) (mem "authvarName" false) (mem "plainBinder" false) (mem "authVars" false) (mem "linkAuthvar" false) (mem "markAuthvarPattern" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "atomsAsWritten" false) (mem "Atom" true) (mem "EffLabel" true) (mem "EffRow" true) (mem "Effvar" true) (mem "atomAuth" false) (mem "atomKey" false) (mem "atomsDiff" false) (mem "atomsUnion" false) (mem "collectRows" false) (mem "effLabelName" false) (mem "effrowNorm" false) (mem "effvarId" false) (mem "findAtom" false) (mem "isJoinCell" false) (mem "linkRow" false) (mem "pureRow" false) (mem "renderAtoms" false) (mem "renderAtomsListed" false) (mem "rowFlat" false) (mem "rowHasSummary" false))))
(DUse false (UseGroup ("types" "repr") ((mem "noTypeNames" false) (mem "AuthResidual" true) (mem "Mono" true) (mem "Scheme" true) (mem "Tyvar" true) (mem "VecObl" true) (mem "eachIndexPair" false) (mem "normalize" false) (mem "ppAuthority" false) (mem "ppMono" false) (mem "tupleTagArity" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "EffAtomTy" true) (mem "authTermNames" false) (mem "binderDomainSurface" false) (mem "identOriginFold" false) (mem "EffParamTy" true) (mem "Ident" true) (mem "Loc" true) (mem "Ns" true) (mem "TabKey" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "UsePath" true) (mem "sameTyConHead" false) (mem "useMemberLocal" false) (mem "useMemberOrigin" false))))
(DUse false (UseGroup ("types" "registry") ((mem "HeadKey" true))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("types" "publish") ((mem "ArgumentPlace" true) (mem "Behind" true) (mem "Clash" true) (mem "TcDiag" true) (mem "frozenClash" false))))
(DUse false (UseGroup ("types" "effect_values") ((mem "ValueJoinOps" true) (mem "joinProduced" false) (mem "joinProducedEnvelope" false) (mem "resolveDeferredJoin" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "dedup" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "minI" false) (mem "orElseOpt" false) (mem "reverseL" false) (mem "splitOnChar" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("types" "effect_param_decode") ((mem "atomOfLabel" false))))
(DUse false (UseGroup ("types" "solver_contract") ((mem "Instantiation" true) (mem "Wanted" true))))
(DUse false (UseGroup ("types" "target_profile") ((mem "hostLabels" false))))
(DUse false (UseGroup ("types" "disposition") ((mem "MethodDisposition" true))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "drop" false) (mem "findMap" false) (mem "partition" false) (mem "replicate" false) (mem "somes" false) (mem "take" false) (mem "zip" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omDelete" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("types" "invocation_basis") ((mem "paramPolaritiesByName" false))))
(DUse false (UseGroup ("types" "effect_infer") ((mem "recordEffect" false) (mem "typeAuthority" false))))
(DUse false (UseAlias ("types" "effect_solver") "EffectSolver"))
(DUse false (UseAlias ("types" "scopes") "Scopes"))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "atomsEscape" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))))
(DFunDef false "atomsEscape" (PWild (PVar "a") (PVar "b")) (EApp (EApp (EVar "atomsDiff") (EVar "a")) (EVar "b")))
(DTypeSig false "newTyvarId" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Unit") (TyCon "Int"))))
(DFunDef false "newTyvarId" ((PVar "gctx") PWild) (EBlock (DoLet false false (PVar "n") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "tyvarCounter") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "tyvarCounter")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (DoExpr (EVar "n"))))
(DTypeSig true "freshVar" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Mono"))))
(DFunDef false "freshVar" ((PVar "mctx") PWild) (EApp (EVar "TVar") (EApp (EVar "Ref") (EApp (EApp (EVar "Unbound") (EApp (EApp (EVar "newTyvarId") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")))))
(DTypeSig true "freshEffvar" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyApp (TyCon "Ref") (TyCon "Effvar")))))
(DFunDef false "freshEffvar" ((PVar "mctx") PWild) (EApp (EVar "Ref") (EApp (EApp (EVar "EUnbound") (EApp (EApp (EVar "newEffvarId") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value"))))
(DTypeSig true "freshEffvarAt" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar")))))
(DFunDef false "freshEffvarAt" ((PVar "gctx") (PVar "lvl")) (EApp (EVar "Ref") (EApp (EApp (EVar "EUnbound") (EApp (EApp (EVar "newEffvarId") (EVar "gctx")) (ELit LUnit))) (EVar "lvl"))))
(DTypeSig false "freshInferenceEffvar" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyApp (TyCon "Ref") (TyCon "Effvar")))))
(DFunDef false "freshInferenceEffvar" ((PVar "mctx") PWild) (EBlock (DoLet false false (PVar "cell") (EApp (EApp (EVar "freshEffvar") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "EffectSolver.registerExistential") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EVar "cell"))) (DoExpr (EVar "cell"))))
(DTypeSig true "openRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "EffRow"))))
(DFunDef false "openRow" ((PVar "mctx") PWild) (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EApp (EApp (EVar "freshInferenceEffvar") (EVar "mctx")) (ELit LUnit)))))
(DTypeSig true "enterLevel" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "enterLevel" ((PVar "mctx") PWild) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel")) (EBinOp "+" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1)))))
(DTypeSig true "exitLevel" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "exitLevel" ((PVar "mctx") PWild) (EBlock (DoLet false false (PVar "outer") (EBinOp "-" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "settleFieldReadsWhere") (EVar "mctx")) (ELam ((PVar "read")) (EBinOp "||" (EApp (EVar "heldReceiverKnown") (EVar "read")) (EApp (EApp (EVar "refReadClosing") (EVar "outer")) (EVar "read")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel")) (EBinOp "-" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1))))) (DoExpr (EApp (EVar "keepFieldReadsMonomorphic") (EVar "mctx"))) (DoExpr (EApp (EVar "keepIndexDiscardsMonomorphic") (EVar "mctx")))))
(DTypeSig false "isRigidCell" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Bool"))))
(DFunDef false "isRigidCell" ((PVar "mctx") (PVar "cell")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidEffvarsRef") "value")))
(DTypeSig true "performEffect" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "EffRow"))) (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "performEffect" ((PVar "mctx") (PVar "cur") (PVar "eff")) (EBlock (DoExpr (EApp (EApp (EVar "recordEffectSites") (EVar "mctx")) (EVar "eff"))) (DoExpr (EApp (EApp (EVar "recordEffect") (EVar "cur")) (EVar "eff")))))
(DTypeSig false "recordEffectSites" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffRow") (TyCon "Unit"))))
(DFunDef false "recordEffectSites" ((PVar "_mctx") (PCon "EffRow" (PList) (PCon "None"))) (ELit LUnit))
(DFunDef false "recordEffectSites" ((PVar "mctx") (PAs "eff" (PCon "EffRow" (PList) (PCon "Some" (PVar "cell"))))) (EMatch (EFieldAccess (EVar "cell") "value") (arm (PCon "EUnbound" PWild PWild) () (EMatch (EFieldAccess (EVar "mctx") "mcLoc") (arm (PCon "Some" (PVar "loc")) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openRowSites")) (EBinOp "::" (ETuple (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value") (EVar "eff") (EVar "loc")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openRowSites") "value")))) (arm (PCon "None") () (ELit LUnit)))) (arm PWild () (EApp (EApp (EVar "recordAtomSites") (EVar "mctx")) (EVar "eff")))))
(DFunDef false "recordEffectSites" ((PVar "mctx") (PVar "eff")) (EApp (EApp (EVar "recordAtomSites") (EVar "mctx")) (EVar "eff")))
(DTypeSig false "recordAtomSites" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffRow") (TyCon "Unit"))))
(DFunDef false "recordAtomSites" ((PVar "mctx") (PVar "eff")) (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "atom")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "effectSiteKey") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value")) (EApp (EVar "atomKey") (EVar "atom")))) (DoLet false false (PVar "sites") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSitesRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSitesRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (ETuple (EApp (EVar "atomAuth") (EVar "atom")) (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "sites"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSitesRef") "value"))))))) (ELit LUnit)) (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "eff")))))
(DTypeSig true "effectSiteKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "effectSiteKey" ((PVar "fn") (PVar "label")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "fn"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ""))))
(DTypeSig false "obligationSiteHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyCon "ObligationSite"))))
(DFunDef false "obligationSiteHere" ((PVar "mctx") (PVar "covering")) (ERecordCreate "ObligationSite" ((fa "osLoc" (EFieldAccess (EVar "mctx") "mcLoc")) (fa "osBody" (EFieldAccess (EVar "mctx") "mcJudged")) (fa "osFn" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value")) (fa "osCovering" (EVar "covering")))))
(DTypeSig false "deferEffectRelation" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit"))))))
(DFunDef false "deferEffectRelation" ((PVar "mctx") (PVar "exact") (PVar "lower") (PVar "upper")) (EApp (EApp (EApp (EApp (EApp (EVar "EffectSolver.recordRelation") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EVar "exact")) (EApp (EApp (EVar "obligationSiteHere") (EVar "mctx")) (EVar "False"))) (EVar "lower")) (EVar "upper")))
(DTypeSig false "unifyIndex" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "unifyIndex" ((PVar "mctx") (PVar "qa") (PVar "qb")) (EApp (EApp (EApp (EApp (EVar "unifyIndexAt") (EVar "mctx")) (EVar "None")) (EVar "qa")) (EVar "qb")))
(DTypeSig false "unifyIndexAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit"))))))
(DFunDef false "unifyIndexAt" ((PVar "mctx") (PVar "label") (PVar "qa") (PVar "qb")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "authNorm") (EVar "qa"))) (DoLet false false (PVar "b") (EApp (EVar "authNorm") (EVar "qb"))) (DoExpr (EMatch (EApp (EApp (EVar "indexOrders") (EVar "a")) (EVar "b")) (arm (PCon "Some" (PVar "orders")) () (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TAuthorityDomain")) (EApp (EApp (EApp (EVar "authorityOrderMsg") (EVar "a")) (EVar "b")) (EVar "orders")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "unifyIndexInOrder") (EVar "mctx")) (EVar "label")) (EVar "a")) (EVar "b")))))))
(DTypeSig false "unifyIndexInOrder" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit"))))))
(DFunDef false "unifyIndexInOrder" ((PVar "mctx") (PVar "label") (PVar "qa") (PVar "qb")) (EMatch (ETuple (EVar "qa") (EVar "qb")) (arm (PTuple (PCon "AVar" (PVar "a")) (PVar "b")) ((GBool (EBinOp "&&" (EApp (EApp (EApp (EVar "flexibleIndex") (EVar "mctx")) (EVar "a")) (EVar "b")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "keptBeside") (EVar "mctx")) (EVar "a")) (EVar "b")))))) (EApp (EApp (EApp (EVar "substituteIndex") (EVar "mctx")) (EVar "a")) (EVar "b"))) (arm (PTuple (PVar "a") (PCon "AVar" (PVar "b"))) ((GBool (EApp (EApp (EApp (EVar "flexibleIndex") (EVar "mctx")) (EVar "b")) (EVar "a")))) (EApp (EApp (EApp (EVar "substituteIndex") (EVar "mctx")) (EVar "b")) (EVar "a"))) (arm (PTuple (PVar "a") (PVar "b")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "wantIndexHalf") (EVar "mctx")) (EVar "label")) (EVar "False")) (EVar "a")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "wantIndexHalf") (EVar "mctx")) (EVar "label")) (EVar "False")) (EVar "b")) (EVar "a")))))))
(DTypeSig false "keptBeside" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Bool")))))
(DFunDef false "keptBeside" ((PVar "mctx") (PVar "cell") (PCon "AVar" (PVar "other"))) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isClosedLevel") (EApp (EVar "authvarLevel") (EVar "cell"))) (EApp (EVar "not") (EApp (EVar "isClosedLevel") (EApp (EVar "authvarLevel") (EVar "other"))))) (EApp (EApp (EVar "flexibleAuthvar") (EVar "mctx")) (EVar "other"))))
(DFunDef false "keptBeside" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "unifyQualifiers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "unifyQualifiers" ((PVar "mctx") (PVar "qa") (PVar "qb")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "authNorm") (EVar "qa"))) (DoLet false false (PVar "b") (EApp (EVar "authNorm") (EVar "qb"))) (DoLet false true (PVar "written") (ELam ((PVar "t")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "authHasVars") (EVar "t"))) (EApp (EVar "not") (EApp (EVar "authIsTop") (EVar "t")))))) (DoExpr (EMatch (EApp (EApp (EVar "orElseOpt") (EApp (EApp (EVar "indexOrders") (EVar "a")) (EVar "b"))) (EApp (EApp (EVar "axesBesidePattern") (EVar "a")) (EVar "b"))) (arm (PCon "Some" (PVar "orders")) ((GBool (EBinOp "&&" (EApp (EVar "written") (EVar "a")) (EApp (EVar "written") (EVar "b"))))) (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TAuthorityDomain")) (EApp (EApp (EApp (EVar "authorityOrderMsg") (EVar "a")) (EVar "b")) (EVar "orders")))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EApp (EVar "keepWholeLabelCandidate") (EVar "mctx")) (EVar "a")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EVar "keepWholeLabelCandidate") (EVar "mctx")) (EVar "b")) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EVar "wantAuthority") (EVar "mctx")) (EVar "qa")) (EVar "qb"))) (DoExpr (EApp (EApp (EApp (EVar "wantAuthority") (EVar "mctx")) (EVar "qb")) (EVar "qa")))))))))
(DTypeSig false "indexOrders" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "indexOrders" ((PVar "a") (PVar "b")) (EMatch (ETuple (EApp (EVar "authOrder") (EVar "a")) (EApp (EVar "authOrder") (EVar "b"))) (arm (PTuple (PCon "Some" (PVar "oa")) (PCon "Some" (PVar "ob"))) ((GBool (EBinOp "/=" (EVar "oa") (EVar "ob")))) (EApp (EVar "Some") (ETuple (EVar "oa") (EVar "ob")))) (arm PWild () (EVar "None"))))
(DTypeSig false "axesBesidePattern" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "axesBesidePattern" ((PVar "a") (PVar "b")) (EMatch (ETuple (EApp (EVar "authDomainTop") (EVar "a")) (EApp (EVar "authOrder") (EVar "a")) (EApp (EVar "authDomainTop") (EVar "b")) (EApp (EVar "authOrder") (EVar "b"))) (arm (PTuple (PCon "PProduct" PWild) PWild PWild (PCon "Some" (PVar "ob"))) () (EApp (EVar "Some") (ETuple (ELit (LString "axes")) (EVar "ob")))) (arm (PTuple PWild (PCon "Some" (PVar "oa")) (PCon "PProduct" PWild) PWild) () (EApp (EVar "Some") (ETuple (EVar "oa") (ELit (LString "axes"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "substituteIndex" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "substituteIndex" ((PVar "mctx") (PVar "cell") (PVar "term")) (EBlock (DoExpr (EIf (EBinOp "&&" (EApp (EVar "authvarIsPattern") (EVar "cell")) (EApp (EVar "not") (EApp (EVar "authIsPattern") (EVar "term")))) (EBlock (DoLet false false (PVar "fixed") (EApp (EApp (EVar "indexOutsidePatterns") (EVar "mctx")) (EVar "term"))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "fixed")) (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "v")) (EIf (EApp (EVar "authvarIsPattern") (EVar "v")) (ELit LUnit) (EApp (EVar "markAuthvarPattern") (EVar "v"))))) (ELit LUnit)) (EApp (EVar "authVars") (EVar "term"))) (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TAuthorityPattern")) (EApp (EVar "patternIndexMsg") (EVar "term")))))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "substituteIndexLinked") (EVar "mctx")) (EVar "cell")) (EVar "term")))))
(DTypeSig false "indexOutsidePatterns" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "Authority")))))
(DFunDef false "indexOutsidePatterns" ((PVar "mctx") (PVar "term")) (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "AVar" (PVar "c")) () (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "authvarIsPattern") (EVar "c"))) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "c"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef") "value")))) (arm (PVar "other") () (EApp (EVar "not") (EApp (EVar "authIsPattern") (EVar "other"))))))) (EApp (EVar "authElements") (EVar "term"))))
(DTypeSig false "substituteIndexLinked" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "substituteIndexLinked" ((PVar "mctx") (PVar "cell") (PVar "term")) (EBlock (DoLet false false (PVar "level") (EApp (EVar "authvarLevel") (EVar "cell"))) (DoExpr (EIf (EApp (EVar "isClosedLevel") (EVar "level")) (EApp (EApp (EApp (EVar "reportClosedVariable") (EVar "mctx")) (EApp (EVar "authvarId") (EVar "cell"))) (EApp (EVar "authvarName") (EVar "cell"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "lowerAuthLevels") (EVar "mctx")) (EVar "level")) (EVar "term"))) (DoExpr (EIf (EApp (EVar "authHasVars") (EVar "term")) (ELit LUnit) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "indexSubstitutedRef")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "authvarId") (EVar "cell"))) (ELit LUnit)) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "indexSubstitutedRef") "value"))))) (DoExpr (EApp (EApp (EVar "linkAuthvar") (EVar "cell")) (EVar "term")))))
(DTypeSig false "flexibleIndex" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Bool")))))
(DFunDef false "flexibleIndex" ((PVar "mctx") (PVar "cell") (PVar "other")) (EBinOp "&&" (EApp (EApp (EVar "flexibleAuthvar") (EVar "mctx")) (EVar "cell")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EBinOp "==" (EApp (EVar "authvarId") (EVar "c")) (EApp (EVar "authvarId") (EVar "cell"))))) (EApp (EVar "authVars") (EVar "other"))))))
(DTypeSig false "flexibleAuthvar" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool"))))
(DFunDef false "flexibleAuthvar" ((PVar "mctx") (PVar "cell")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef") "value"))))
(DTypeSig false "unifyRow" (TyFun (TyCon "DynCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "unifyRow" ((PVar "dyn") (PVar "r1") (PVar "r2")) (EApp (EApp (EApp (EVar "unifyRowN") (EVar "dyn")) (EApp (EVar "effrowNorm") (EVar "r1"))) (EApp (EVar "effrowNorm") (EVar "r2"))))
(DTypeSig false "unifyRowN" (TyFun (TyCon "DynCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "unifyRowN" ((PVar "dyn") (PVar "r1") (PVar "r2")) (EIf (EBinOp "||" (EApp (EVar "rowHasSummary") (EVar "r1")) (EApp (EVar "rowHasSummary") (EVar "r2"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "deferEffectRelation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "False")) (EVar "r1")) (EVar "r2"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "deferEffectRelation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "False")) (EVar "r2")) (EVar "r1")))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "rowTailIsJoin") (EVar "r1")) (EApp (EVar "rowTailIsJoin") (EVar "r2"))) (EApp (EApp (EVar "rowHasRigid") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "r1"))) (EApp (EApp (EVar "rowHasRigid") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "r2"))) (EApp (EApp (EApp (EApp (EVar "unifyJoinRows") (EVar "dyn")) (EVar "False")) (EVar "r1")) (EVar "r2")) (EApp (EApp (EApp (EVar "unifyRowPlain") (EVar "dyn")) (EVar "r1")) (EVar "r2")))))
(DTypeSig false "rowHasRigid" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffRow") (TyCon "Bool"))))
(DFunDef false "rowHasRigid" ((PVar "mctx") (PVar "row")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "Map.isEmpty") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidEffvarsRef") "value"))) (EApp (EApp (EVar "anyList") (EApp (EVar "isRigidCell") (EVar "mctx"))) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EVar "row"))))))
(DTypeSig false "rowTailIsJoin" (TyFun (TyCon "EffRow") (TyCon "Bool")))
(DFunDef false "rowTailIsJoin" ((PCon "EffRow" PWild (PCon "Some" (PVar "c")))) (EApp (EVar "isJoinCell") (EVar "c")))
(DFunDef false "rowTailIsJoin" ((PCon "EffRow" PWild (PCon "None"))) (EVar "False"))
(DTypeSig false "unifyJoinRows" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit"))))))
(DFunDef false "unifyJoinRows" ((PVar "dyn") (PVar "isIndex") (PVar "r1") (PVar "r2")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "dyn") "dcModule")) (DoLet false false (PVar "fa") (EApp (EVar "rowFlat") (EVar "r1"))) (DoLet false false (PVar "fb") (EApp (EVar "rowFlat") (EVar "r2"))) (DoLet false false (PVar "ma") (EApp (EVar "snd") (EVar "fa"))) (DoLet false false (PVar "mb") (EApp (EVar "snd") (EVar "fb"))) (DoLet false false (PVar "idsA") (EApp (EVar "cellIdSet") (EVar "ma"))) (DoLet false false (PVar "idsB") (EApp (EVar "cellIdSet") (EVar "mb"))) (DoLet false false (PVar "common") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "c"))) (EVar "idsB")))) (EVar "ma"))) (DoLet false false (PVar "cflex") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "isRigidCell") (EVar "mctx")) (EVar "c"))))) (EVar "common"))) (DoLet false false (PVar "onlyA") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "c"))) (EVar "idsB"))))) (EVar "ma"))) (DoLet false false (PVar "onlyB") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "c"))) (EVar "idsA"))))) (EVar "mb"))) (DoLet false false (PVar "rigidA") (EApp (EApp (EVar "filterList") (EApp (EVar "isRigidCell") (EVar "mctx"))) (EVar "onlyA"))) (DoLet false false (PVar "flexA") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "isRigidCell") (EVar "mctx")) (EVar "c"))))) (EVar "onlyA"))) (DoLet false false (PVar "rigidB") (EApp (EApp (EVar "filterList") (EApp (EVar "isRigidCell") (EVar "mctx"))) (EVar "onlyB"))) (DoLet false false (PVar "flexB") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "isRigidCell") (EVar "mctx")) (EVar "c"))))) (EVar "onlyB"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EVar "isIndex") (EApp (EVar "isEmptyL") (EVar "flexA"))) (EApp (EVar "isEmptyL") (EVar "flexB"))) (EApp (EVar "isEmptyL") (EVar "cflex"))) (EApp (EApp (EApp (EVar "unifyIndexAtomAuthorities") (EVar "mctx")) (EApp (EVar "fst") (EVar "fa"))) (EApp (EVar "fst") (EVar "fb"))) (ELit LUnit))) (DoLet false false (PVar "dA") (EApp (EApp (EVar "atomsDiff") (EApp (EVar "fst") (EVar "fa"))) (EApp (EVar "fst") (EVar "fb")))) (DoLet false false (PVar "dB") (EApp (EApp (EVar "atomsDiff") (EApp (EVar "fst") (EVar "fb"))) (EApp (EVar "fst") (EVar "fa")))) (DoLet false false (PVar "onlyRigid") (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "flexA")) (EApp (EVar "isEmptyL") (EVar "flexB"))) (EApp (EVar "isEmptyL") (EVar "cflex")))) (DoExpr (EIf (EApp (EVar "not") (EBinOp "&&" (EVar "onlyRigid") (EApp (EApp (EApp (EVar "fixesHeadRow") (EVar "dyn")) (ETuple (EVar "dA") (EVar "rigidA"))) (ETuple (EVar "dB") (EVar "rigidB"))))) (EBlock (DoLet false false (PVar "bindC") (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "cflex")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "rigidA")) (EApp (EVar "isEmptyL") (EVar "flexB"))) (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "rigidB")) (EApp (EVar "isEmptyL") (EVar "flexA")))) (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "dA")) (EApp (EVar "isEmptyL") (EVar "flexB")))) (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "dB")) (EApp (EVar "isEmptyL") (EVar "flexA")))))) (DoLet false false (PVar "useV3") (EBinOp "||" (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "flexA")) (EApp (EVar "isNonEmptyL") (EVar "flexB"))) (EVar "bindC"))) (DoLet false false (PVar "v3s") (EIf (EVar "useV3") (EListLit (EApp (EApp (EVar "freshEffvarAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EVar "minLevelOf") (EBinOp "++" (EBinOp "++" (EVar "flexA") (EVar "flexB")) (EVar "cflex"))))) (EListLit))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "rigidA")) (EApp (EVar "isEmptyL") (EVar "flexB"))) (EApp (EVar "not") (EVar "bindC"))) (EApp (EApp (EApp (EApp (EVar "joinMismatch") (EVar "mctx")) (EVar "isIndex")) (EVar "fa")) (EVar "fb")) (ELit LUnit))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "rigidB")) (EApp (EVar "isEmptyL") (EVar "flexA"))) (EApp (EVar "not") (EVar "bindC"))) (EApp (EApp (EApp (EApp (EVar "joinMismatch") (EVar "mctx")) (EVar "isIndex")) (EVar "fa")) (EVar "fb")) (ELit LUnit))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "dA")) (EApp (EVar "isEmptyL") (EVar "flexB"))) (EApp (EVar "not") (EVar "bindC"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "joinSideCheck") (EVar "mctx")) (EVar "isIndex")) (EVar "dA")) (EVar "dB")) (EApp (EVar "fst") (EVar "fa"))) (EApp (EVar "fst") (EVar "fb"))) (ELit LUnit))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "dB")) (EApp (EVar "isEmptyL") (EVar "flexA"))) (EApp (EVar "not") (EVar "bindC"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "joinSideCheck") (EVar "mctx")) (EVar "isIndex")) (EVar "dB")) (EVar "dA")) (EApp (EVar "fst") (EVar "fb"))) (EApp (EVar "fst") (EVar "fa"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "bindEach") (EVar "mctx")) (EVar "flexA")) (EApp (EApp (EApp (EVar "rowOfMembers") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "dB")) (EBinOp "++" (EVar "v3s") (EVar "rigidB"))))) (DoExpr (EApp (EApp (EApp (EVar "bindEach") (EVar "mctx")) (EVar "flexB")) (EApp (EApp (EApp (EVar "rowOfMembers") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "dA")) (EBinOp "++" (EVar "v3s") (EVar "rigidA"))))) (DoExpr (EIf (EVar "bindC") (EApp (EApp (EApp (EVar "bindEach") (EVar "mctx")) (EVar "cflex")) (EApp (EApp (EApp (EVar "rowOfMembers") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "atomsUnion") (EVar "dA")) (EVar "dB"))) (EBinOp "++" (EBinOp "++" (EVar "v3s") (EVar "rigidA")) (EVar "rigidB")))) (ELit LUnit))) (DoExpr (EMatch (EVar "v3s") (arm (PCons (PVar "v3") PWild) () (EApp (EApp (EApp (EVar "recordAbsorptions") (EVar "mctx")) (EBinOp "++" (EVar "dA") (EVar "dB"))) (EVar "v3"))) (arm (PList) () (ELit LUnit))))) (ELit LUnit)))))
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
(DTypeSig false "joinSideCheck" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "Unit"))))))))
(DFunDef false "joinSideCheck" ((PVar "mctx") (PCon "True") (PVar "dOpen") PWild (PVar "lOpen") (PVar "lClosed")) (EApp (EApp (EApp (EApp (EApp (EVar "indexRowEqCheck") (EVar "mctx")) (EApp (EApp (EApp (EVar "indexAtomsCovered") (EVar "mctx")) (EVar "dOpen")) (EVar "lClosed"))) (EListLit)) (EVar "lOpen")) (EVar "lClosed")))
(DFunDef false "joinSideCheck" ((PVar "mctx") (PCon "False") PWild PWild (PVar "lOpen") (PVar "lClosed")) (EApp (EApp (EApp (EVar "effectLeakCheck") (EVar "mctx")) (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "lOpen")) (EVar "lClosed"))) (EVar "lClosed")))
(DTypeSig false "joinMismatch" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyCon "Unit"))))))
(DFunDef false "joinMismatch" ((PVar "mctx") (PVar "isIndex") (PVar "fa") (PVar "fb")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "renderFlatRow") (EVar "fa"))) (DoLet false false (PVar "b") (EApp (EVar "renderFlatRow") (EVar "fb"))) (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EIf (EVar "isIndex") (EVar "TEffectIndexMismatch") (EVar "TEffectLeak"))) (EMatch (ETuple (EApp (EVar "snd") (EVar "fa")) (EApp (EVar "snd") (EVar "fb"))) (arm (PTuple PWild (PList)) () (EApp (EApp (EVar "closedJoinMismatchMsg") (EVar "a")) (EVar "b"))) (arm (PTuple (PList) PWild) () (EApp (EApp (EVar "closedJoinMismatchMsg") (EVar "b")) (EVar "a"))) (arm PWild () (EApp (EApp (EVar "joinMismatchMsg") (EVar "a")) (EVar "b"))))))))
(DTypeSig false "unifyRowPlain" (TyFun (TyCon "DynCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "unifyRowPlain" ((PVar "dyn") (PCon "EffRow" (PVar "l1") (PCon "Some" (PVar "v1"))) (PCon "EffRow" (PVar "l2") (PCon "Some" (PVar "v2")))) (EIf (EBinOp "==" (EApp (EVar "effvarId") (EVar "v1")) (EApp (EVar "effvarId") (EVar "v2"))) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EVar "atomsUnion") (EApp (EApp (EVar "atomsDiff") (EVar "l1")) (EVar "l2"))) (EApp (EApp (EVar "atomsDiff") (EVar "l2")) (EVar "l1")))) (DoExpr (EMatch (EVar "missing") (arm (PList) () (ELit LUnit)) (arm PWild () (EIf (EApp (EApp (EVar "isRigidCell") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "v1")) (EApp (EApp (EApp (EVar "pushTypeError") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "TEffectLaunder")) (EBinOp "++" (EBinOp "++" (ELit (LString "a caller-chosen effect row cannot be required to contain <")) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "missing")))) (ELit (LString ">; declare those effects as labels beside the row variable")))) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "freshEffvarAt") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EApp (EVar "effvarLevel") (EVar "v1")))) (DoExpr (EApp (EApp (EApp (EVar "bindRow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "v1")) (EApp (EApp (EVar "EffRow") (EVar "missing")) (EApp (EVar "Some") (EVar "next"))))) (DoExpr (EApp (EApp (EApp (EVar "recordAbsorptions") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "missing")) (EVar "next"))))))))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "v3") (EApp (EApp (EVar "freshEffvarAt") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EApp (EApp (EVar "minI") (EApp (EVar "effvarLevel") (EVar "v1"))) (EApp (EVar "effvarLevel") (EVar "v2"))))) (DoLet false false (PVar "d21") (EApp (EApp (EVar "atomsDiff") (EVar "l2")) (EVar "l1"))) (DoLet false false (PVar "d12") (EApp (EApp (EVar "atomsDiff") (EVar "l1")) (EVar "l2"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "isRigidCell") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "v1")) (EApp (EApp (EVar "isRigidCell") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "v2"))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "rigidEffvarsRef")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "effvarId") (EVar "v3"))) (ELit LUnit)) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "rigidEffvarsRef") "value"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "bindRow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "v1")) (EApp (EApp (EVar "EffRow") (EVar "d21")) (EApp (EVar "Some") (EVar "v3"))))) (DoExpr (EApp (EApp (EApp (EVar "bindRow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "v2")) (EApp (EApp (EVar "EffRow") (EVar "d12")) (EApp (EVar "Some") (EVar "v3"))))) (DoExpr (EApp (EApp (EApp (EVar "recordAbsorptions") (EFieldAccess (EVar "dyn") "dcModule")) (EBinOp "++" (EVar "d21") (EVar "d12"))) (EVar "v3")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "unifyRowPlain" ((PVar "dyn") (PCon "EffRow" (PVar "l1") (PCon "Some" (PVar "v1"))) (PCon "EffRow" (PVar "l2") (PCon "None"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "effectLeakCheck") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EVar "l1")) (EVar "l2"))) (EVar "l2"))) (DoExpr (EApp (EApp (EApp (EVar "bindRow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "v1")) (EApp (EApp (EVar "EffRow") (EApp (EApp (EVar "atomsDiff") (EVar "l2")) (EVar "l1"))) (EVar "None"))))))
(DFunDef false "unifyRowPlain" ((PVar "dyn") (PCon "EffRow" (PVar "l1") (PCon "None")) (PCon "EffRow" (PVar "l2") (PCon "Some" (PVar "v2")))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "effectLeakCheck") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EVar "l2")) (EVar "l1"))) (EVar "l1"))) (DoExpr (EApp (EApp (EApp (EVar "bindRow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "v2")) (EApp (EApp (EVar "EffRow") (EApp (EApp (EVar "atomsDiff") (EVar "l1")) (EVar "l2"))) (EVar "None"))))))
(DFunDef false "unifyRowPlain" ((PVar "dyn") (PCon "EffRow" (PVar "l1") (PCon "None")) (PCon "EffRow" (PVar "l2") (PCon "None"))) (EApp (EApp (EApp (EVar "closedRowEqCheck") (EVar "dyn")) (EVar "l1")) (EVar "l2")))
(DTypeSig false "unifyIndexRow" (TyFun (TyCon "DynCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "unifyIndexRow" ((PVar "dyn") (PVar "r1") (PVar "r2")) (EApp (EApp (EApp (EVar "unifyIndexRowN") (EVar "dyn")) (EApp (EVar "effrowNorm") (EVar "r1"))) (EApp (EVar "effrowNorm") (EVar "r2"))))
(DTypeSig true "equateIndices" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "equateIndices" ((PVar "dyn") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EApp (EVar "eachIndexPair") (EApp (EVar "equateRows") (EVar "dyn"))) (EApp (EVar "equateAuthorities") (EFieldAccess (EVar "dyn") "dcModule"))) (EVar "a")) (EVar "b")))
(DTypeSig false "equateAuthorities" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "equateAuthorities" ((PVar "mctx") (PVar "p") (PVar "q")) (EBlock (DoLet false true (PVar "solves") (ELam ((PVar "term")) (ELam ((PVar "other")) (EMatch (EApp (EVar "authNorm") (EVar "term")) (arm (PCon "AVar" (PVar "cell")) () (EBinOp "&&" (EApp (EApp (EApp (EVar "flexibleIndex") (EVar "mctx")) (EVar "cell")) (EVar "other")) (EApp (EVar "not") (EApp (EVar "isClosedLevel") (EApp (EVar "authvarLevel") (EVar "cell")))))) (arm PWild () (EVar "False")))))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "solves") (EVar "p")) (EApp (EVar "authNorm") (EVar "q"))) (EApp (EApp (EVar "solves") (EVar "q")) (EApp (EVar "authNorm") (EVar "p")))) (EApp (EApp (EApp (EVar "unifyIndex") (EVar "mctx")) (EVar "p")) (EVar "q")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "absorbElements") (EVar "mctx")) (EVar "p")) (EVar "q"))) (DoExpr (EApp (EApp (EApp (EVar "absorbElements") (EVar "mctx")) (EVar "q")) (EVar "p"))))))))
(DTypeSig false "absorbElements" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "absorbElements" ((PVar "mctx") (PVar "variable") (PVar "joined")) (EMatch (ETuple (EApp (EVar "authNorm") (EVar "variable")) (EApp (EVar "authNorm") (EVar "joined"))) (arm (PTuple (PCon "AVar" (PVar "cell")) (PCon "AJoin" (PVar "members"))) ((GBool (EBinOp "&&" (EApp (EApp (EVar "flexibleAuthvar") (EVar "mctx")) (EVar "cell")) (EApp (EVar "not") (EBinOp "||" (EApp (EVar "isClosedLevel") (EApp (EVar "authvarLevel") (EVar "cell"))) (EApp (EVar "authvarIsPattern") (EVar "cell"))))))) (EBlock (DoLet false true (PVar "isCell") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "AVar" (PVar "c")) () (EBinOp "==" (EApp (EVar "authvarId") (EVar "c")) (EApp (EVar "authvarId") (EVar "cell")))) (arm PWild () (EVar "False"))))) (DoLet false false (PVar "others") (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EApp (EVar "not") (EApp (EVar "isCell") (EVar "m"))))) (EVar "members"))) (DoLet false false (PVar "rest") (EApp (EVar "Ref") (EApp (EApp (EApp (EApp (EApp (EVar "AUnbound") (EApp (EApp (EVar "newEffvarId") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EApp (EVar "authvarLevel") (EVar "cell"))) (EApp (EVar "authvarDomain") (EVar "cell"))) (EVar "False")) (EApp (EApp (EVar "map") (EVar "withoutBound")) (EApp (EVar "authvarBinder") (EVar "cell")))))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "anyList") (EVar "isCell")) (EVar "members")) (EApp (EVar "isNone") (EApp (EApp (EVar "indexOrders") (EVar "variable")) (EVar "joined")))) (EApp (EApp (EApp (EVar "substituteIndexLinked") (EVar "mctx")) (EVar "cell")) (EApp (EVar "authJoinAll") (EBinOp "::" (EApp (EVar "AVar") (EVar "rest")) (EVar "others")))) (ELit LUnit))))) (arm PWild () (ELit LUnit))))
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
(DTypeSig false "authElements" (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "Authority"))))
(DFunDef false "authElements" ((PVar "q")) (EMatch (EApp (EVar "authNorm") (EVar "q")) (arm (PCon "AJoin" (PVar "members")) () (EVar "members")) (arm (PVar "other") () (EListLit (EVar "other")))))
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
(DFunDef false "indexRowEqCheck" ((PVar "mctx") PWild PWild (PVar "l1") (PVar "l2")) (EBlock (DoLet false false (PVar "here") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TEffectIndexMismatch")) (EApp (EApp (EApp (EVar "indexRowMismatchMsg") (EVar "here")) (EVar "l1")) (EVar "l2"))))))
(DTypeSig true "effectLeakCheck" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "Unit")))))
(DFunDef false "effectLeakCheck" ((PVar "mctx") (PVar "escaping") (PVar "bound")) (EApp (EApp (EApp (EApp (EVar "effectLeakIn") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value")) (EVar "escaping")) (EVar "bound")))
(DTypeSig true "effectLeakIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "Unit"))))))
(DFunDef false "effectLeakIn" ((PVar "_mctx") (PVar "_fn") (PList) (PVar "_bound")) (ELit LUnit))
(DFunDef false "effectLeakIn" ((PVar "mctx") (PVar "fn") (PVar "escaping") (PVar "bound")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelp") (EVar "mctx")) (EVar "TEffectLeak")) (EApp (EApp (EApp (EVar "effectLeakMsg") (EVar "mctx")) (EVar "bound")) (EVar "escaping"))) (EApp (EApp (EApp (EVar "wholeLabelCause") (EVar "mctx")) (EVar "fn")) (EVar "escaping"))))
(DTypeSig true "keepWholeLabelRead" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Unit")))))))
(DFunDef false "keepWholeLabelRead" ((PVar "mctx") (PVar "fn") (PVar "at") (PVar "cell") (PVar "lower")) (EIf (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "authUnknownTextVars") (EApp (EVar "authvarDomain") (EVar "cell"))) (EVar "lower"))) (EApp (EApp (EVar "keepReadAt") (EVar "mctx")) (EApp (EApp (EApp (EVar "readingOf") (EVar "fn")) (EVar "at")) (EVar "cell"))) (ELit LUnit)))
(DTypeSig true "keepUnheldRead" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyFun (TyCon "String") (TyCon "Unit"))))))))
(DFunDef false "keepUnheldRead" ((PVar "mctx") (PVar "fn") (PVar "at") (PVar "cell") (PVar "lower") (PVar "domain")) (EBlock (DoLet false false (PVar "refusal") (EApp (EApp (EVar "findMap") (ELam ((PVar "pair")) (EApp (EApp (EVar "authorityPathRefusal") (EApp (EVar "fst") (EVar "pair"))) (EApp (EVar "snd") (EVar "pair"))))) (EApp (EVar "authUnheldTexts") (EVar "lower")))) (DoLet false false (PVar "read") (EApp (EApp (EApp (EVar "readingOf") (EVar "fn")) (EVar "at")) (EVar "cell"))) (DoExpr (EMatch (EVar "refusal") (arm (PCon "Some" (PVar "why")) () (EApp (EApp (EVar "keepReadAt") (EVar "mctx")) (ERecordUpdate (EVar "read") ((fa "wrWhy" (EApp (EVar "Some") (EVar "why"))) (fa "wrLabel" (EApp (EVar "binderLabelName") (EVar "domain"))))))) (arm (PCon "None") () (ELit LUnit))))))
(DTypeSig false "binderLabelName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "binderLabelName" ((PVar "domain")) (EMatch (EApp (EVar "reverseL") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "@"))) (EVar "domain"))) (arm (PCons (PVar "written") (PCons PWild PWild)) () (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "*"))) (EVar "written")) (arm (PCons (PVar "name") PWild) ((GBool (EApp (EVar "plainWord") (EVar "name")))) (EVar "name")) (arm PWild () (ELit (LString ""))))) (arm PWild () (ELit (LString "")))))
(DTypeSig false "plainWord" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "plainWord" ((PVar "s")) (EMatch (ETuple (EApp (EApp (EVar "splitOnChar") (ELit (LChar " "))) (EVar "s")) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "\""))) (EVar "s"))) (arm (PTuple (PList PWild) (PList PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "keepWholeLabelCandidate" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "keepWholeLabelCandidate" ((PVar "mctx") (PCon "AVar" (PVar "cell")) (PVar "lower")) (EIf (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "authOpenTextVars") (EApp (EVar "authvarDomain") (EVar "cell"))) (EVar "lower"))) (EBlock (DoLet false false (PVar "read") (EApp (EApp (EApp (EVar "readingOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value")) (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "cell"))) (DoExpr (EApp (EApp (EVar "keepReadAt") (EVar "mctx")) (ERecordUpdate (EVar "read") ((fa "wrAwaited" (EApp (EVar "Some") (EVar "cell")))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "keepWholeLabelCandidate" (PWild PWild PWild) (ELit LUnit))
(DTypeSig false "readingOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "WholeLabelRead")))))
(DFunDef false "readingOf" ((PVar "fn") (PVar "at") (PVar "cell")) (ERecordCreate "WholeLabelRead" ((fa "wrFn" (EVar "fn")) (fa "wrOrder" (EApp (EVar "orderKey") (EApp (EVar "authvarDomain") (EVar "cell")))) (fa "wrLabel" (ELit (LString ""))) (fa "wrWhy" (EVar "None")) (fa "wrLoc" (EVar "at")) (fa "wrDeclared" (EVar "None")) (fa "wrAwaited" (EVar "None")))))
(DTypeSig false "keepReadAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WholeLabelRead") (TyCon "Unit"))))
(DFunDef false "keepReadAt" ((PVar "mctx") (PVar "read")) (EBlock (DoLet false false (PTuple (PVar "open") (PVar "reads")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "wholeLabelReads") "value")) (DoLet false false (PVar "key") (EApp (EVar "locKey") (EFieldAccess (EVar "read") "wrLoc"))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "reads")) (EFieldAccess (EVar "read") "wrAwaited")) (arm (PTuple (PCon "None") PWild) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "wholeLabelReads")) (ETuple (EBinOp "::" (EVar "key") (EVar "open")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "read")) (EVar "reads"))))) (arm (PTuple (PCon "Some" (PVar "held")) (PCon "None")) ((GBool (EApp (EVar "isSome") (EFieldAccess (EVar "held") "wrAwaited")))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "wholeLabelReads")) (ETuple (EVar "open") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "read")) (EVar "reads"))))) (arm PWild () (ELit LUnit))))))
(DTypeSig true "readConfirmed" (TyFun (TyCon "WholeLabelRead") (TyApp (TyCon "Option") (TyCon "Bool"))))
(DFunDef false "readConfirmed" ((PVar "read")) (EMatch (EFieldAccess (EVar "read") "wrAwaited") (arm (PCon "None") () (EApp (EVar "Some") (EVar "True"))) (arm (PCon "Some" (PVar "cell")) () (EMatch (EApp (EVar "authNorm") (EApp (EVar "AVar") (EVar "cell"))) (arm (PCon "AVar" PWild) () (EVar "None")) (arm (PVar "solved") () (EApp (EVar "Some") (EApp (EVar "authIsTop") (EVar "solved"))))))))
(DTypeSig true "wholeLabelCause" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))))
(DFunDef false "wholeLabelCause" ((PVar "mctx") (PVar "fn") (PVar "escaping")) (EBlock (DoLet false false (PVar "wholes") (EApp (EApp (EVar "filter") (ELam ((PVar "atom")) (EApp (EVar "authIsTop") (EApp (EVar "atomAuth") (EVar "atom"))))) (EVar "escaping"))) (DoLet false true (PVar "names") (ELam ((PVar "read")) (ELam ((PVar "atom")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "authOrder") (EApp (EVar "atomAuth") (EVar "atom"))) (EApp (EVar "Some") (EFieldAccess (EVar "read") "wrOrder"))) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "read") "wrLabel") (ELit (LString ""))) (EBinOp "==" (EApp (EVar "labelKeyName") (EApp (EVar "atomKey") (EVar "atom"))) (EFieldAccess (EVar "read") "wrLabel"))))))) (DoLet false true (PVar "about") (ELam ((PVar "read")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "readConfirmed") (EVar "read")) (EApp (EVar "Some") (EVar "True"))) (EApp (EApp (EVar "anyList") (EApp (EVar "names") (EVar "read"))) (EVar "wholes"))))) (DoLet false false (PTuple PWild (PVar "table")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "wholeLabelReads") "value")) (DoLet false false (PVar "reads") (EApp (EApp (EVar "filter") (EVar "about")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "key")) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "table")))) (EApp (EVar "omKeys") (EVar "table"))))) (DoLet false false (PVar "chosen") (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "read")) (EBinOp "==" (EFieldAccess (EVar "read") "wrFn") (EVar "fn")))) (EVar "reads")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "fold") (EVar "earlierRead")) (EVar "None")) (EApp (EApp (EVar "filter") (ELam ((PVar "read")) (EBinOp "/=" (EFieldAccess (EVar "read") "wrDeclared") (EApp (EVar "Some") (EVar "True"))))) (EVar "reads")))) (arm (PVar "own") () (EVar "own")))) (DoExpr (EMatch (EVar "chosen") (arm (PCon "Some" (PVar "read")) () (EMatch (EFieldAccess (EVar "read") "wrWhy") (arm (PCon "Some" (PVar "why")) () (EApp (EApp (EApp (EVar "authorityUnheldCause") (EFieldAccess (EVar "read") "wrFn")) (EVar "why")) (EFieldAccess (EVar "read") "wrLoc"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "authorityWholeLabelCause") (EFieldAccess (EVar "read") "wrFn")) (EFieldAccess (EVar "read") "wrOrder")) (EFieldAccess (EVar "read") "wrLoc"))))) (arm (PCon "None") () (ELit (LString "")))))))
(DTypeSig false "earlierRead" (TyFun (TyApp (TyCon "Option") (TyCon "WholeLabelRead")) (TyFun (TyCon "WholeLabelRead") (TyApp (TyCon "Option") (TyCon "WholeLabelRead")))))
(DFunDef false "earlierRead" ((PCon "None") (PVar "read")) (EApp (EVar "Some") (EVar "read")))
(DFunDef false "earlierRead" ((PCon "Some" (PVar "best")) (PVar "read")) (ELetGroup ((lgb "lineOf" (clause ((PVar "r")) (EMatch (EFieldAccess (EVar "r") "wrLoc") (arm (PCon "Some" (PCon "Loc" PWild (PVar "line") PWild PWild PWild)) () (EVar "line")) (arm (PCon "None") () (ELit (LInt 0))))))) (EIf (EBinOp "<" (EApp (EVar "lineOf") (EVar "read")) (EApp (EVar "lineOf") (EVar "best"))) (EApp (EVar "Some") (EVar "read")) (EApp (EVar "Some") (EVar "best")))))
(DTypeSig false "closedRowEqCheck" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "Unit")))))
(DFunDef false "closedRowEqCheck" ((PVar "dyn") (PVar "l1") (PVar "l2")) (EMatch (ETuple (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EVar "l1")) (EVar "l2")) (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EVar "l2")) (EVar "l1"))) (arm (PTuple (PList) (PList)) () (ELit LUnit)) (arm PWild () (EBlock (DoLet false false (PVar "here") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "currentModuleRef") "value")) (DoExpr (EIf (EFieldAccess (EVar "dyn") "dcNonCovariant") (EApp (EApp (EApp (EVar "pushTypeError") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "TEffectParamVariance")) (EApp (EApp (EApp (EVar "paramVarianceMismatchMsg") (EVar "here")) (EVar "l1")) (EVar "l2"))) (EApp (EApp (EApp (EVar "pushTypeError") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "TEffectLeak")) (EApp (EApp (EApp (EVar "closedRowMismatchMsg") (EVar "here")) (EVar "l1")) (EVar "l2")))))))))
(DTypeSig true "effectLeakMsg" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))))
(DFunDef false "effectLeakMsg" ((PVar "mctx") (PVar "bound") (PVar "extras")) (EBlock (DoLet false false (PVar "gctx") (EFieldAccess (EVar "mctx") "mcGraph")) (DoLet false false (PVar "here") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (DoLet false false (PVar "render") (EIf (EApp (EVar "ioJoinIsNarrowed") (EVar "gctx")) (EVar "renderAtomsListed") (EVar "renderAtoms"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "performs <")) (EApp (EVar "$core.display") (EApp (EVar "render") (EApp (EVar "atomsAsWritten") (EVar "extras"))))) (ELit (LString "> where only <"))) (EApp (EVar "$core.display") (EApp (EVar "render") (EVar "bound")))) (ELit (LString "> is allowed"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "ioJoinClause") (EVar "gctx")) (EVar "bound")) (EVar "extras")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EApp (EVar "sharedLabelClause") (EVar "here")) (ELit (LString "performed one"))) (EVar "extras")) (ELit (LString "allowed one"))) (EVar "bound")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "pathRefusalClause") (EVar "extras")) (EVar "bound")))) (ELit (LString ""))))))
(DTypeSig false "ioJoinClause" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))))
(DFunDef false "ioJoinClause" ((PVar "gctx") (PVar "bound") (PVar "extras")) (EBlock (DoLet false false (PVar "join") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcIoJoin")) (DoLet false false (PVar "holdsJoin") (EIf (EApp (EVar "isEmptyL") (EVar "join")) (EApp (EVar "isEmptyL") (EVar "bound")) (EApp (EVar "isEmptyL") (EApp (EApp (EVar "atomsDiff") (EVar "join")) (EBinOp "++" (EVar "bound") (EVar "extras")))))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "ioJoinIsNarrowed") (EVar "gctx")) (EVar "holdsJoin")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; `IO` on `")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcIoJoinProfile"))) (ELit (LString "` is <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "join")))) (ELit (LString ">"))) (ELit (LString ""))))))
(DTypeSig false "ioJoinIsNarrowed" (TyFun (TyCon "GraphCtx") (TyCon "Bool")))
(DFunDef false "ioJoinIsNarrowed" ((PVar "gctx")) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EVar "map") (EApp (EVar "atomOfLabel") (EFieldAccess (EFieldAccess (EVar "gctx") "effectDomains") "value"))) (EVar "hostLabels"))) (DoExpr (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcIoJoinProfile") (ELit (LString ""))) (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "atomsDiff") (EVar "full")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcIoJoin")))))))
(DTypeSig true "lowerRowLevels" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "lowerRowLevels" (PWild PWild (PCon "EffRow" (PList) (PCon "None"))) (ELit LUnit))
(DFunDef false "lowerRowLevels" ((PVar "mctx") (PVar "level") (PVar "r")) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "members")) (EApp (EVar "rowFlat") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "lowerMembers") (EVar "mctx")) (EVar "level")) (EVar "members"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "a")) (EApp (EApp (EApp (EVar "lowerAuthLevels") (EVar "mctx")) (EVar "level")) (EApp (EVar "atomAuth") (EVar "a"))))) (ELit LUnit)) (EVar "atoms")))))
(DTypeSig false "lowerMembers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyCon "Unit")))))
(DFunDef false "lowerMembers" ((PVar "mctx") (PVar "level") (PVar "members")) (EApp (EApp (EVar "each") (ELam ((PVar "m")) (EMatch (EUnOp "!" (EVar "m")) (arm (PCon "EUnbound" (PVar "id") (PVar "lvl")) () (EIf (EBinOp ">" (EVar "lvl") (EVar "level")) (EApp (EApp (EVar "$setRef") (EVar "m")) (EApp (EApp (EVar "EUnbound") (EVar "id")) (EApp (EApp (EApp (EApp (EApp (EVar "loweredLevel") (EVar "mctx")) (EVar "id")) (EVar "None")) (EVar "lvl")) (EVar "level")))) (ELit LUnit))) (arm PWild () (ELit LUnit))))) (EVar "members")))
(DTypeSig false "freeEffvars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "freeEffvars" ((PVar "mctx") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Link" (PVar "t2")) () (EApp (EApp (EVar "freeEffvars") (EVar "mctx")) (EVar "t2"))) (arm (PCon "Unbound" PWild PWild) () (EListLit)))) (arm (PCon "TCon" PWild PWild) () (EListLit)) (arm (PCon "TRigid" PWild) () (EListLit)) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EBinOp "++" (EApp (EApp (EVar "freeEffvars") (EVar "mctx")) (EVar "a")) (EApp (EApp (EVar "freeEffvars") (EVar "mctx")) (EVar "b")))) (arm (PCon "TFun" (PVar "a") (PVar "r") (PVar "b")) () (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "freeEffvars") (EVar "mctx")) (EVar "a")) (EApp (EApp (EVar "rowFreeEffvars") (EVar "mctx")) (EVar "r"))) (EApp (EApp (EVar "freeEffvars") (EVar "mctx")) (EVar "b")))) (arm (PCon "TEff" (PVar "r")) () (EApp (EApp (EVar "rowFreeEffvars") (EVar "mctx")) (EVar "r"))) (arm (PCon "TQual" (PVar "a") PWild) () (EApp (EApp (EVar "freeEffvars") (EVar "mctx")) (EVar "a"))) (arm (PCon "TAuth" PWild) () (EListLit))))
(DTypeSig false "rowFreeEffvars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffRow") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "rowFreeEffvars" ((PVar "mctx") (PVar "r")) (EApp (EApp (EVar "flatMap") (EApp (EVar "generalizableEffvar") (EVar "mctx"))) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EVar "r")))))
(DTypeSig false "generalizableEffvar" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "generalizableEffvar" ((PVar "mctx") (PVar "v")) (EMatch (EUnOp "!" (EVar "v")) (arm (PCon "EUnbound" (PVar "id") (PVar "lvl")) () (EIf (EBinOp ">" (EVar "lvl") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EListLit (EVar "id")) (EListLit))) (arm (PCon "ELink" PWild PWild) () (EListLit)) (arm (PCon "EJoin" PWild PWild PWild) () (EListLit)) (arm (PCon "ESummary" PWild PWild PWild) () (EListLit))))
(DTypeSig true "predicateSlotCSlots" (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyCon "CSlot"))))
(DFunDef false "predicateSlotCSlots" ((PVar "slots")) (EApp (EApp (EVar "map") (EVar "predicateSlotCSlot")) (EVar "slots")))
(DTypeSig false "predicateSlotCSlot" (TyFun (TyCon "PredicateSlot") (TyCon "CSlot")))
(DFunDef false "predicateSlotCSlot" ((PVar "slot")) (ERecordCreate "CSlot" ((fa "csIface" (EFieldAccess (EVar "slot") "psIface")) (fa "csId" (EMatch (EFieldAccess (EVar "slot") "psBoundIds") (arm (PCons (PVar "id") PWild) () (EVar "id")) (arm (PList) () (ELit (LInt 0))))))))
(DTypeSig true "predicateSlotArgs" (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "predicateSlotArgs" ((PList)) (EListLit))
(DFunDef false "predicateSlotArgs" ((PCons (PVar "slot") (PVar "rest"))) (EMatch (EFieldAccess (EVar "slot") "psArgs") (arm (PCon "PSArgsUnknown") () (EListLit)) (arm (PCon "PSArgsKnown" (PVar "args")) () (EBinOp "::" (EVar "args") (EApp (EVar "predicateSlotArgs") (EVar "rest"))))))
(DTypeSig true "recordObl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Predicate") (TyFun (TyCon "Int") (TyFun (TyCon "Provenance") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))))
(DFunDef false "recordObl" ((PVar "mctx") (PVar "p") (PVar "originId") (PVar "prov") (PVar "loc")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordOblAt") (EVar "mctx")) (EVar "p")) (EVar "originId")) (EVar "prov")) (EVar "loc")) (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))))
(DTypeSig true "recordOblAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Predicate") (TyFun (TyCon "Int") (TyFun (TyCon "Provenance") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit"))))))))
(DFunDef false "recordOblAt" ((PVar "mctx") (PVar "p") (PVar "originId") (PVar "prov") (PVar "loc") (PVar "scope")) (EApp (EApp (EVar "wPush") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (ERecordCreate "UObligation" ((fa "pred" (EVar "p")) (fa "originId" (EVar "originId")) (fa "prov" (EVar "prov")) (fa "loc" (EVar "loc")) (fa "uoScope" (EVar "scope")) (fa "oblProj" (EVar "OpProjected"))))))
(DTypeSig false "recordAbsorptions" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Unit")))))
(DFunDef false "recordAbsorptions" ((PVar "mctx") (PVar "xs0") (PVar "cell")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "a") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "wPush") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "absorptions")) (ERecordCreate "AbsorptionEvent" ((fa "atom" (EVar "a")) (fa "cell" (EVar "cell")) (fa "loc" (EFieldAccess (EVar "mctx") "mcLoc")))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "captureScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "ScopeId"))))
(DFunDef false "captureScope" ((PVar "mctx") PWild) (EApp (EVar "Scopes.captureScopeCursor") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentScope") "value")))
(DTypeSig true "closeScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "closeScope" ((PVar "mctx") PWild) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentScope")) (EApp (EApp (EVar "Scopes.closeScopeCursor") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentScope") "value"))))
(DTypeSig true "openScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyCon "Unit"))))
(DFunDef false "openScope" ((PVar "mctx") (PVar "sid")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentScope")) (EApp (EVar "Scopes.openScopeCursor") (EVar "sid"))))
(DTypeSig false "loweredLevel" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "loweredLevel" ((PVar "mctx") (PVar "id") (PVar "name") (PVar "old") (PVar "level")) (EIf (EApp (EVar "not") (EApp (EVar "isClosedLevel") (EVar "old"))) (EVar "level") (EIf (EBinOp ">=" (EVar "level") (EApp (EVar "scopeLevel") (EVar "old"))) (EVar "old") (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EVar "reportClosedVariable") (EVar "mctx")) (EVar "id")) (EVar "name"))) (DoExpr (EVar "level"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "reportClosedVariable" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "reportClosedVariable" ((PVar "mctx") (PVar "id") (PVar "name")) (EIf (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedAuthvarsRef") "value")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "escapedExistentialsRef")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (ELit LUnit)) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "escapedExistentialsRef") "value")))) (DoExpr (EApp (EApp (EApp (EVar "pushTypeErrorOnce") (EVar "mctx")) (EVar "TAuthorityEscape")) (EApp (EVar "existentialEscapeMsg") (EVar "name"))))) (EApp (EApp (EApp (EVar "pushTypeErrorOnce") (EVar "mctx")) (EVar "TTypeTooGeneral")) (EApp (EVar "closedVariableMsg") (EVar "name")))))
(DTypeSig true "closeVariables" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "closeVariables" ((PVar "mctx") (PVar "force") (PVar "t0")) (ELetGroup ((lgb "outer" (clause () (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value"))) (lgb "closes" (clause ((PVar "level")) (EBinOp "&&" (EBinOp ">" (EVar "level") (EVar "outer")) (EApp (EVar "not") (EApp (EVar "isClosedLevel") (EVar "level")))))) (lgb "closeAuth" (clause ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") (PVar "level") (PVar "top") (PVar "pat") (PVar "name")) ((GBool (EApp (EVar "closes") (EVar "level")))) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EApp (EApp (EApp (EVar "AUnbound") (EVar "id")) (EApp (EVar "closedLevel") (EVar "level"))) (EVar "top")) (EVar "pat")) (EVar "name")))) (arm PWild () (ELit LUnit))))) (lgb "closeRow" (clause ((PVar "row")) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "members")) (EApp (EVar "rowFlat") (EVar "row"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "m")) (EMatch (EUnOp "!" (EVar "m")) (arm (PCon "EUnbound" (PVar "id") (PVar "level")) ((GBool (EApp (EVar "closes") (EVar "level")))) (EApp (EApp (EVar "$setRef") (EVar "m")) (EApp (EApp (EVar "EUnbound") (EVar "id")) (EApp (EVar "closedLevel") (EVar "level"))))) (arm PWild () (ELit LUnit))))) (EVar "members"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "a")) (EApp (EApp (EVar "each") (EVar "closeAuth")) (EApp (EVar "authVars") (EApp (EVar "atomAuth") (EVar "a")))))) (EVar "atoms")))))) (lgb "go" (clause ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Unbound" (PVar "id") (PVar "level")) ((GBool (EApp (EVar "closes") (EVar "level")))) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EVar "Unbound") (EVar "id")) (EApp (EVar "closedLevel") (EVar "level"))))) (arm PWild () (ELit LUnit)))) (arm (POr (PCon "TCon" PWild PWild) (PCon "TRigid" PWild)) () (ELit LUnit)) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EBlock (DoExpr (EApp (EVar "go") (EVar "a"))) (DoExpr (EApp (EVar "go") (EVar "b"))))) (arm (PCon "TFun" (PVar "a") (PVar "r") (PVar "b")) () (EBlock (DoExpr (EApp (EVar "go") (EVar "a"))) (DoExpr (EApp (EVar "closeRow") (EVar "r"))) (DoExpr (EApp (EVar "go") (EVar "b"))))) (arm (PCon "TEff" (PVar "r")) () (EApp (EVar "closeRow") (EVar "r"))) (arm (PCon "TQual" (PVar "a") (PVar "q")) () (EBlock (DoExpr (EApp (EApp (EVar "each") (EVar "closeAuth")) (EApp (EVar "authVars") (EVar "q")))) (DoExpr (EApp (EVar "go") (EVar "a"))))) (arm (PCon "TAuth" (PVar "q")) () (EApp (EApp (EVar "each") (EVar "closeAuth")) (EApp (EVar "authVars") (EVar "q")))))))) (EBlock (DoExpr (EApp (EVar "closeRow") (EVar "force"))) (DoExpr (EApp (EVar "go") (EVar "t0"))))))
(DTypeSig true "closeDeclared" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyCon "Unit"))))
(DFunDef false "closeDeclared" ((PVar "mctx") (PVar "declared")) (EApp (EApp (EVar "each") (EBinOp "<<" (EApp (EApp (EVar "closeVariables") (EVar "mctx")) (EVar "pureRow")) (EVar "snd"))) (EVar "declared")))
(DTypeSig false "tyvarLevel" (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyCon "Int")))
(DFunDef false "tyvarLevel" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Unbound" PWild (PVar "lvl")) () (EVar "lvl")) (arm (PCon "Link" PWild) () (ELit (LInt 0)))))
(DTypeSig true "atDepthOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyFun (TyCon "Unit") (TyVar "a")) (TyVar "a")))))
(DFunDef false "atDepthOf" ((PVar "mctx") (PVar "types") (PVar "run")) (EBlock (DoLet false false (PVar "level") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "effectCells") (EVar "t")) (EVar "acc")))) (EVar "Map.empty")) (EVar "types"))) (DoLet false false (PVar "auths") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EVar "acc")))) (EVar "Map.empty")) (EVar "types"))) (DoLet false false (PVar "levels") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundVarLevels")) (EVar "types"))) (EApp (EApp (EVar "map") (EVar "effvarLevel")) (EApp (EVar "IdMap.values") (EVar "rows")))) (EApp (EApp (EVar "map") (EVar "authvarLevel")) (EApp (EVar "IdMap.values") (EVar "auths"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "deepest") (PVar "l")) (EApp (EApp (EVar "max") (EVar "deepest")) (EApp (EVar "scopeLevel") (EVar "l"))))) (EVar "level")) (EVar "levels")))) (DoLet false false (PVar "result") (EApp (EVar "run") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel")) (EVar "level"))) (DoExpr (EVar "result"))))
(DTypeSig false "occursAdjust" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "occursAdjust" ((PVar "mctx") (PVar "id") (PVar "level") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EApp (EApp (EApp (EApp (EVar "occursAdjustVar") (EVar "mctx")) (EVar "id")) (EVar "level")) (EVar "cell"))) (arm (PCon "TCon" PWild PWild) () (ELit LUnit)) (arm (PCon "TRigid" PWild) () (ELit LUnit)) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "occursAdjust") (EVar "mctx")) (EVar "id")) (EVar "level")) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "occursAdjust") (EVar "mctx")) (EVar "id")) (EVar "level")) (EVar "b"))))) (arm (PCon "TFun" (PVar "a") (PVar "r") (PVar "b")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "occursAdjust") (EVar "mctx")) (EVar "id")) (EVar "level")) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EVar "lowerRowLevels") (EVar "mctx")) (EVar "level")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "occursAdjust") (EVar "mctx")) (EVar "id")) (EVar "level")) (EVar "b"))))) (arm (PCon "TEff" (PVar "r")) () (EApp (EApp (EApp (EVar "lowerRowLevels") (EVar "mctx")) (EVar "level")) (EVar "r"))) (arm (PCon "TQual" (PVar "a") (PVar "q")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "lowerAuthLevels") (EVar "mctx")) (EVar "level")) (EVar "q"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "occursAdjust") (EVar "mctx")) (EVar "id")) (EVar "level")) (EVar "a"))))) (arm (PCon "TAuth" (PVar "q")) () (EApp (EApp (EApp (EVar "lowerAuthLevels") (EVar "mctx")) (EVar "level")) (EVar "q")))))
(DTypeSig false "occursAdjustVar" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyCon "Unit"))))))
(DFunDef false "occursAdjustVar" ((PVar "mctx") (PVar "id") (PVar "level") (PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Unbound" (PVar "id2") (PVar "lvl2")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "occursAdjustUnbound") (EVar "mctx")) (EVar "id")) (EVar "level")) (EVar "cell")) (EVar "id2")) (EVar "lvl2"))) (arm (PCon "Link" (PVar "t")) () (EApp (EApp (EApp (EApp (EVar "occursAdjust") (EVar "mctx")) (EVar "id")) (EVar "level")) (EVar "t")))))
(DTypeSig false "occursAdjustUnbound" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit"))))))))
(DFunDef false "occursAdjustUnbound" ((PVar "mctx") (PVar "id") (PVar "level") (PVar "cell") (PVar "id2") (PVar "lvl2")) (EIf (EBinOp "==" (EVar "id2") (EVar "id")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "occursCheckFailed")) (EVar "True"))) (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TInfiniteType")) (EBinOp "++" (EBinOp "++" (ELit (LString "cannot construct an infinite type involving `")) (EApp (EVar "ppMono") (EApp (EVar "TVar") (EVar "cell")))) (ELit (LString "`")))))) (EIf (EBinOp ">" (EVar "lvl2") (EVar "level")) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EVar "Unbound") (EVar "id2")) (EApp (EApp (EApp (EApp (EApp (EVar "loweredLevel") (EVar "mctx")) (EVar "id2")) (EVar "None")) (EVar "lvl2")) (EVar "level")))) (EIf (EVar "otherwise") (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "unify" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "unify" ((PVar "mctx") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "unifyIn") (EApp (EVar "dynFor") (EVar "mctx"))) (EVar "a")) (EVar "b")))
(DTypeSig true "unifyIn" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "unifyIn" ((PVar "dyn") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "unifyN") (EVar "dyn")) (EApp (EVar "normalize") (EVar "a"))) (EApp (EVar "normalize") (EVar "b"))))
(DTypeSig false "unifyN" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TVar" (PVar "c1")) (PCon "TVar" (PVar "c2"))) (EApp (EApp (EApp (EVar "unifyVars") (EVar "dyn")) (EVar "c1")) (EVar "c2")))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TVar" (PVar "c")) (PVar "t")) (EApp (EApp (EApp (EVar "bindVar") (EVar "dyn")) (EVar "c")) (EVar "t")))
(DFunDef false "unifyN" ((PVar "dyn") (PVar "t") (PCon "TVar" (PVar "c"))) (EApp (EApp (EApp (EVar "bindVar") (EVar "dyn")) (EVar "c")) (EVar "t")))
(DFunDef false "unifyN" ((PVar "dyn") (PAs "ta" (PCon "TCon" (PVar "a") (PVar "oa"))) (PAs "tb" (PCon "TCon" (PVar "b") (PVar "ob")))) (EIf (EApp (EApp (EApp (EApp (EVar "sameTyConHead") (EVar "a")) (EVar "oa")) (EVar "b")) (EVar "ob")) (ELit LUnit) (EApp (EApp (EApp (EVar "typeMismatch") (EVar "dyn")) (EVar "ta")) (EVar "tb"))))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TRigid" (PVar "a")) (PCon "TRigid" (PVar "b"))) (EIf (EBinOp "==" (EVar "a") (EVar "b")) (ELit LUnit) (EApp (EApp (EApp (EVar "typeMismatch") (EVar "dyn")) (EApp (EVar "TRigid") (EVar "a"))) (EApp (EVar "TRigid") (EVar "b")))))
(DFunDef false "unifyN" ((PVar "dyn") (PAs "ta" (PCon "TCon" (PVar "a") PWild)) (PAs "tb" (PCon "TRigid" (PVar "b")))) (EIf (EBinOp "==" (EVar "a") (EVar "b")) (ELit LUnit) (EApp (EApp (EApp (EVar "typeMismatch") (EVar "dyn")) (EVar "ta")) (EVar "tb"))))
(DFunDef false "unifyN" ((PVar "dyn") (PAs "ta" (PCon "TRigid" (PVar "a"))) (PAs "tb" (PCon "TCon" (PVar "b") PWild))) (EIf (EBinOp "==" (EVar "a") (EVar "b")) (ELit LUnit) (EApp (EApp (EApp (EVar "typeMismatch") (EVar "dyn")) (EVar "ta")) (EVar "tb"))))
(DFunDef false "unifyN" ((PVar "dyn") (PVar "t1") (PVar "t2")) (EIf (EApp (EApp (EVar "spineHeadsClash") (EVar "t1")) (EVar "t2")) (EApp (EApp (EApp (EVar "typeMismatch") (EVar "dyn")) (EVar "t1")) (EVar "t2")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TApp" (PVar "a1") (PVar "b1")) (PCon "TApp" (PVar "a2") (PVar "b2"))) (EBlock (DoLet false false (PVar "slots") (EApp (EApp (EApp (EVar "unifyHeads") (EVar "dyn")) (EVar "a1")) (EVar "a2"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "paramVarianceGuard") (EVar "dyn")) (EVar "slots")) (EVar "b1")) (EVar "b2")))))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TFun" (PVar "a1") (PVar "r1") (PVar "b1")) (PCon "TFun" (PVar "a2") (PVar "r2") (PVar "b2"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "a1")) (EVar "a2"))) (DoExpr (EApp (EApp (EApp (EVar "unifyRow") (EVar "dyn")) (EVar "r1")) (EVar "r2"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "b1")) (EVar "b2")))))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TEff" (PVar "r1")) (PCon "TEff" (PVar "r2"))) (EApp (EApp (EApp (EVar "unifyIndexRow") (EVar "dyn")) (EVar "r1")) (EVar "r2")))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TAuth" (PVar "qa")) (PCon "TAuth" (PVar "qb"))) (EApp (EApp (EApp (EVar "unifyIndex") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "qa")) (EVar "qb")))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TQual" (PVar "a") (PVar "qa")) (PCon "TQual" (PVar "b") (PVar "qb"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyQualifiers") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "qa")) (EVar "qb"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "a")) (EVar "b")))))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TQual" (PVar "a") (PVar "qa")) (PVar "b")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "wantAuthority") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "authTop") (EApp (EVar "authDomainTop") (EVar "qa")))) (EVar "qa"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "a")) (EVar "b")))))
(DFunDef false "unifyN" ((PVar "dyn") (PVar "a") (PCon "TQual" (PVar "b") (PVar "qb"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "wantAuthority") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "authTop") (EApp (EVar "authDomainTop") (EVar "qb")))) (EVar "qb"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "a")) (EVar "b")))))
(DFunDef false "unifyN" ((PVar "dyn") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "typeMismatch") (EVar "dyn")) (EVar "a")) (EVar "b")))
(DTypeSig false "unifyHeads" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Polarity")))))))
(DFunDef false "unifyHeads" ((PVar "dyn") (PVar "a1") (PVar "a2")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "a1")) (EApp (EVar "normalize") (EVar "a2"))) (arm (PTuple (PCon "TApp" (PVar "c1") (PVar "d1")) (PCon "TApp" (PVar "c2") (PVar "d2"))) () (EBlock (DoLet false false (PVar "slots") (EApp (EApp (EApp (EVar "unifyHeads") (EVar "dyn")) (EVar "c1")) (EVar "c2"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "paramVarianceGuard") (EVar "dyn")) (EVar "slots")) (EVar "d1")) (EVar "d2"))) (DoExpr (EApp (EApp (EVar "map") (EApp (EVar "drop") (ELit (LInt 1)))) (EVar "slots"))))) (arm (PTuple (PVar "h1") (PVar "h2")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyN") (EVar "dyn")) (EVar "h1")) (EVar "h2"))) (DoExpr (EApp (EApp (EVar "openSlotPolarities") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "h1")))))))
(DTypeSig true "bindFrom" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "bindFrom" ((PVar "dyn") (PVar "target") (PVar "source")) (EBlock (DoLet false false (PTuple (PVar "t") (PVar "s")) (EApp (EApp (EApp (EVar "flowSides") (EVar "dyn")) (EVar "target")) (EVar "source"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "t")) (EVar "s")))))
(DTypeSig false "flowSides" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyTuple (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "flowSides" ((PVar "dyn") (PVar "target") (PVar "source")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "target")) (EApp (EVar "normalize") (EVar "source"))) (arm (PTuple (PCon "TQual" (PVar "t") (PVar "q")) (PCon "TQual" (PVar "s") (PVar "p"))) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "wantAuthority") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "p")) (EVar "q"))) (DoExpr (ETuple (EVar "t") (EVar "s"))))) (arm (PTuple (POr (PCon "TVar" PWild) (PCon "TQual" PWild PWild)) PWild) () (ETuple (EVar "target") (EVar "source"))) (arm (PTuple PWild (PCon "TQual" (PVar "s") PWild)) () (ETuple (EVar "target") (EVar "s"))) (arm PWild () (ETuple (EVar "target") (EVar "source")))))
(DTypeSig true "wantAuthority" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "wantAuthority" ((PVar "mctx") (PVar "lower") (PVar "upper")) (EApp (EApp (EApp (EApp (EVar "wantAuthorityWith") (EVar "mctx")) (EVar "False")) (EVar "lower")) (EVar "upper")))
(DTypeSig true "wantAuthorityWith" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit"))))))
(DFunDef false "wantAuthorityWith" ((PVar "mctx") (PVar "exact") (PVar "lower") (PVar "upper")) (EApp (EApp (EApp (EApp (EApp (EVar "wantAuthorityFrom") (EVar "mctx")) (EVar "None")) (EVar "exact")) (EVar "lower")) (EVar "upper")))
(DTypeSig false "wantAuthorityFrom" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))))
(DFunDef false "wantAuthorityFrom" ((PVar "mctx") (PVar "origin") (PVar "exact") (PVar "lower") (PVar "upper")) (EBlock (DoLet false false (PVar "want") (ELam ((PVar "pair")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "wantAuthorityOne") (EVar "mctx")) (EVar "None")) (EVar "origin")) (EVar "exact")) (EVar "False")) (EApp (EVar "fst") (EVar "pair"))) (EApp (EVar "snd") (EVar "pair"))))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "pair")) (EBlock (DoExpr (EApp (EVar "want") (EVar "pair"))) (DoExpr (EIf (EApp (EVar "not") (EVar "exact")) (EApp (EApp (EVar "each") (EVar "want")) (EApp (EVar "pathReading") (EVar "pair"))) (ELit LUnit)))))) (ELit LUnit)) (EApp (EApp (EVar "authSplit") (EVar "lower")) (EVar "upper"))))))
(DTypeSig false "pathReading" (TyFun (TyTuple (TyCon "Authority") (TyCon "Authority")) (TyApp (TyCon "List") (TyTuple (TyCon "Authority") (TyCon "Authority")))))
(DFunDef false "pathReading" ((PTuple (PVar "lower") (PVar "upper"))) (EBlock (DoLet false false (PVar "asPath") (EApp (EApp (EVar "authRetag") (EApp (EVar "PPath") (EVar "None"))) (EVar "upper"))) (DoLet false false (PVar "textAdmits") (EBinOp "||" (EApp (EApp (EVar "authSub") (EVar "lower")) (EVar "upper")) (EApp (EVar "isNone") (EApp (EVar "authConsts") (EApp (EVar "authNorm") (EVar "lower")))))) (DoExpr (EMatch (EApp (EVar "authConsts") (EApp (EVar "authNorm") (EVar "upper"))) (arm (PCon "Some" (PCons (PCon "PPrefix" (PCon "Some" PWild)) PWild)) () (EIf (EBinOp "&&" (EVar "textAdmits") (EApp (EVar "not") (EApp (EApp (EVar "authSub") (EVar "lower")) (EVar "asPath")))) (EListLit (ETuple (EVar "lower") (EVar "asPath"))) (EListLit))) (arm PWild () (EListLit))))))
(DTypeSig false "wantIndexHalf" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))))
(DFunDef false "wantIndexHalf" ((PVar "mctx") (PVar "label") (PVar "covering") (PVar "lower") (PVar "upper")) (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "pair")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "wantAuthorityOne") (EVar "mctx")) (EVar "label")) (EVar "None")) (EVar "True")) (EVar "covering")) (EApp (EVar "fst") (EVar "pair"))) (EApp (EVar "snd") (EVar "pair"))))) (ELit LUnit)) (EApp (EApp (EVar "authSplit") (EVar "lower")) (EVar "upper"))))
(DTypeSig false "wantAuthorityOne" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))))))
(DFunDef false "wantAuthorityOne" ((PVar "mctx") (PVar "label") (PVar "origin") (PVar "exact") (PVar "covering") (PVar "lower") (PVar "upper")) (EIf (EApp (EVar "EffectSolver.hasSummaryScope") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "EffectSolver.recordAuthorityAt") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EVar "label")) (EVar "origin")) (EVar "exact")) (EApp (EApp (EVar "obligationSiteHere") (EVar "mctx")) (EVar "covering"))) (EApp (EVar "authNorm") (EVar "lower"))) (EApp (EVar "authNorm") (EVar "upper"))) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNone") (EVar "label")) (EVar "exact")) (EApp (EApp (EVar "authHolds") (EVar "lower")) (EVar "upper"))) (ELit LUnit) (EIf (EBinOp "&&" (EBinOp "||" (EApp (EVar "isSome") (EVar "label")) (EApp (EVar "not") (EVar "exact"))) (EApp (EApp (EVar "authSub") (EVar "lower")) (EVar "upper"))) (ELit LUnit) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "solveFlexibleUpper") (EVar "mctx")) (EVar "lower")) (EVar "upper")) (arm (PCon "True") () (ELit LUnit)) (arm (PCon "False") () (EIf (EVar "exact") (EApp (EApp (EApp (EApp (EApp (EVar "reportIndexFailure") (EVar "mctx")) (EVar "covering")) (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "lower")) (EVar "upper")) (EApp (EApp (EApp (EApp (EApp (EVar "reportAuthorityFailure") (EVar "mctx")) (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "origin")) (EVar "lower")) (EVar "upper"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig true "wantSlotAuthority" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit"))))))
(DFunDef false "wantSlotAuthority" ((PVar "mctx") (PVar "xt") (PVar "lower") (PVar "q")) (EMatch (EApp (EApp (EApp (EVar "slotOrderRefusal") (EVar "xt")) (EVar "lower")) (EVar "q")) (arm (PCon "Some" (PTuple (PVar "p") (PVar "bound"))) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TAuthority")) (EFieldAccess (EVar "mctx") "mcLoc")) (EApp (EApp (EApp (EApp (EVar "orderRefusalMsg") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value")) (EApp (EApp (EApp (EVar "ppAuthority") (EApp (EVar "Ref") (EVar "noTypeNames"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EVar "q"))) (EVar "bound")) (EVar "p")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "wantAuthority") (EVar "mctx")) (EVar "lower")) (EVar "q")))))
(DTypeSig true "unknownAtSlot" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "Authority") (TyCon "Unit"))))))
(DFunDef false "unknownAtSlot" ((PVar "dyn") (PVar "xt") (PVar "d") (PVar "q")) (EMatch (EApp (EVar "normalize") (EVar "xt")) (arm (PCon "TVar" PWild) () (EBlock (DoLet false false (PVar "own") (EApp (EVar "AVar") (EApp (EApp (EApp (EVar "freshAuthvar") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "authDomainTop") (EVar "q"))) (EVar "None")))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "xt")) (EApp (EApp (EVar "TQual") (EVar "d")) (EVar "own")))))) (arm PWild () (ELit LUnit))))
(DTypeSig false "slotOrderRefusal" (TyFun (TyCon "Mono") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyTuple (TyCon "Param") (TyCon "Param")))))))
(DFunDef false "slotOrderRefusal" ((PVar "xt") (PVar "lower") (PVar "q")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "xt")) (EApp (EVar "authConsts") (EApp (EVar "authNorm") (EVar "q")))) (arm (PTuple (PCon "TQual" PWild (PVar "own")) (PCon "Some" (PCons (PVar "bound") PWild))) ((GBool (EBinOp "&&" (EApp (EVar "authIsTop") (EVar "lower")) (EApp (EVar "not") (EApp (EVar "authIsTop") (EVar "q")))))) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (ETuple (EVar "p") (EVar "bound")))) (EApp (EApp (EVar "orderRefusal") (EVar "own")) (EVar "q")))) (arm PWild () (EVar "None"))))
(DTypeSig false "solveFlexibleUpper" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Bool")))))
(DFunDef false "solveFlexibleUpper" ((PVar "mctx") (PVar "lower") (PVar "upper")) (EMatch (EApp (EVar "authNorm") (EVar "upper")) (arm (PCon "AVar" (PVar "cell")) () (EIf (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef") "value")) (EVar "False") (EMatch (EApp (EApp (EVar "withoutVar") (EVar "cell")) (EVar "lower")) (arm (PList) () (EVar "True")) (arm (PVar "rest") () (EBlock (DoExpr (EApp (EApp (EVar "linkAuthvar") (EVar "cell")) (EApp (EApp (EApp (EVar "widenOpenedFor") (EVar "mctx")) (EApp (EVar "authvarLevel") (EVar "cell"))) (EApp (EVar "authJoinAll") (EVar "rest"))))) (DoExpr (EVar "True"))))))) (arm PWild () (EVar "False"))))
(DTypeSig false "withoutVar" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "Authority")))))
(DFunDef false "withoutVar" ((PVar "cell") (PVar "q")) (EBlock (DoLet false false (PVar "members") (EMatch (EApp (EVar "authNorm") (EVar "q")) (arm (PCon "AJoin" (PVar "ms")) () (EVar "ms")) (arm (PVar "other") () (EListLit (EVar "other"))))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "AVar" (PVar "c")) () (EBinOp "/=" (EApp (EVar "authvarId") (EVar "c")) (EApp (EVar "authvarId") (EVar "cell")))) (arm PWild () (EVar "True"))))) (EVar "members")))))
(DTypeSig true "widenOpenedFor" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Authority") (TyCon "Authority")))))
(DFunDef false "widenOpenedFor" ((PVar "mctx") (PVar "level") (PVar "q")) (EBlock (DoLet false false (PVar "asub") (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EIf (EBinOp "&&" (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "c"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedAuthvarsRef") "value")) (EBinOp ">" (EApp (EVar "scopeLevel") (EApp (EVar "authvarLevel") (EVar "c"))) (EVar "level"))) (EListLit (ETuple (EApp (EVar "authvarId") (EVar "c")) (EApp (EVar "authTop") (EApp (EVar "authvarDomain") (EVar "c"))))) (EListLit)))) (EApp (EVar "authVars") (EVar "q")))) (DoExpr (EApp (EApp (EVar "substAuth") (EVar "asub")) (EVar "q")))))
(DTypeSig false "reportAuthorityFailure" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))))
(DFunDef false "reportAuthorityFailure" ((PVar "mctx") (PVar "loc") (PVar "origin") (PVar "lower") (PVar "upper")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TAuthority")) (EVar "loc")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "authorityFailureMsg") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value")) (EVar "None")) (EVar "origin")) (EVar "lower")) (EVar "upper")) (EApp (EVar "Some") (EVar "upper")))))
(DTypeSig true "reportIndexFailure" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))))
(DFunDef false "reportIndexFailure" ((PVar "mctx") (PVar "covering") (PVar "loc") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TAuthorityIndexMismatch")) (EVar "loc")) (EIf (EVar "covering") (EApp (EApp (EVar "authorityCoverMsg") (EVar "a")) (EVar "b")) (EMatch (EApp (EApp (EVar "indexOrders") (EVar "a")) (EVar "b")) (arm (PCon "Some" (PVar "orders")) () (EApp (EApp (EApp (EVar "authorityOrderMsg") (EVar "a")) (EVar "b")) (EVar "orders"))) (arm (PCon "None") () (EApp (EApp (EVar "authorityIndexMsg") (EVar "a")) (EVar "b")))))))
(DTypeSig true "authorityFailureMsg" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyCon "String")))))))))
(DFunDef false "authorityFailureMsg" ((PVar "mctx") (PVar "name") (PVar "label") (PVar "origin") (PVar "lower") (PVar "upper") (PVar "written")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "Ref") (EVar "noTypeNames"))) (DoLet false false (PVar "cnt") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "lo") (EApp (EApp (EApp (EVar "authorityTermTextIn") (EVar "ctx")) (EVar "cnt")) (EVar "lower"))) (DoLet false false (PVar "hi") (EApp (EApp (EApp (EVar "ppAuthority") (EVar "ctx")) (EVar "cnt")) (EApp (EApp (EVar "boundAsWritten") (EVar "upper")) (EVar "written")))) (DoExpr (EMatch (EVar "origin") (arm (PCon "Some" (PVar "callee")) () (EApp (EApp (EApp (EVar "residualFailureMsg") (EVar "callee")) (EVar "lo")) (EVar "hi"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "boundFailureMsg") (EVar "mctx")) (EVar "name")) (EVar "label")) (EVar "lower")) (EVar "lo")) (EVar "hi")) (EVar "upper")) (EVar "written")))))))
(DTypeSig false "boundAsWritten" (TyFun (TyCon "Authority") (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyCon "Authority"))))
(DFunDef false "boundAsWritten" ((PVar "upper") (PCon "Some" (PVar "bound"))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "authOrder") (EVar "upper")) (EApp (EVar "Some") (ELit (LString "path")))) (EBinOp "==" (EApp (EVar "authOrder") (EVar "bound")) (EApp (EVar "Some") (ELit (LString ""))))) (EApp (EVar "not") (EApp (EVar "authHasVars") (EVar "bound")))) (EVar "bound") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "boundAsWritten" ((PVar "upper") PWild) (EVar "upper"))
(DTypeSig false "patternExtendAdvice" (TyFun (TyCon "Authority") (TyCon "String")))
(DFunDef false "patternExtendAdvice" ((PVar "upper")) (EBlock (DoLet false false (PVar "order") (EApp (EVar "orderKey") (EApp (EVar "authDomainTop") (EVar "upper")))) (DoExpr (EIf (EBinOp "==" (EVar "order") (ELit (LString "path"))) (ELit (LString "build the value from the named argument and a text that begins with a `/` written at the append and holds no `..`, `root ++ \"/\" ++ name`, since the argument may be a directory spelled with no `/` at its end")) (EIf (EBinOp "==" (EVar "order") (ELit (LString "program"))) (ELit (LString "use the named argument as it is, since a text appended to it may leave a program's name or a directory")) (ELit (LString "build the value by appending to the named argument, `root ++ suffix`")))))))
(DTypeSig false "boundFailureMsg" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Authority") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Authority") (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyCon "String"))))))))))
(DFunDef false "boundFailureMsg" ((PVar "mctx") (PVar "name") (PVar "label") (PVar "lower") (PVar "lo") (PVar "hi") (PVar "upper") (PVar "written")) (EIf (EApp (EApp (EVar "mentionsOpened") (EVar "mctx")) (EVar "upper")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where only "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " is admitted, the authority of the value this arm or clause opened; derive the operation from the opened value, or widen the declared row to the label bare"))) (EIf (EBinOp "&&" (EApp (EVar "authHasVars") (EVar "upper")) (EApp (EApp (EVar "binderIn") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "displayHiddenBindersRef")) (EVar "upper"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where only "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " is admitted: the `display` call written here is this module's own, not the prelude's, so the string is not known to derive from "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString "; build it with `++` from the named argument"))) (EIf (EBinOp "&&" (EApp (EVar "authHasVars") (EVar "upper")) (EApp (EApp (EVar "allList") (EVar "authvarIsPattern")) (EApp (EVar "authVars") (EVar "upper")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where only "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " is admitted, a pattern-ranging authority the caller chooses; "))) (EApp (EVar "$core.display") (EApp (EVar "patternExtendAdvice") (EVar "upper")))) (ELit (LString ", or widen the declared row to the label bare"))) (EIf (EApp (EVar "authHasVars") (EVar "upper")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ordinaryBoundFailureMsg") (EVar "mctx")) (EVar "name")) (EVar "label")) (EVar "lower")) (EVar "lo")) (EVar "hi")) (EVar "upper")) (EIf (EApp (EApp (EVar "solvedUpper") (EVar "mctx")) (EVar "written")) (EMatch (EApp (EApp (EVar "authorityPathRefusal") (EVar "lower")) (EVar "upper")) (arm (PCon "Some" (PVar "why")) () (EBlock (DoLet false false (PVar "remedy") (EMatch (EVar "why") (arm (PCon "ClimbsOut") () (ELit (LString "write the path without the `..`"))) (arm (PCon "FinalDots" PWild) () (ELit (LString "end the path with a `/`"))) (arm (PCon "NoSeparator") () (ELit (LString "begin what is appended to the directory with a `/`"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where only "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " is admitted; "))) (EApp (EVar "$core.display") (EApp (EVar "pathRefusalText") (EVar "why")))) (ELit (LString ", so "))) (EApp (EVar "$core.display") (EVar "remedy"))) (ELit (LString "")))))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where only "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " is admitted, the bound this binding's other uses of the same authority determined; make every use lie within one bound, or write the bound"))))) (EMatch (ETuple (EApp (EApp (EVar "orderRefusal") (EVar "lower")) (EVar "upper")) (EApp (EVar "authConsts") (EVar "upper")) (EApp (EApp (EVar "namePatternRefusal") (EVar "lower")) (EVar "upper"))) (arm (PTuple (PCon "Some" (PVar "p")) (PCon "Some" (PCons (PVar "bound") PWild)) PWild) () (EApp (EApp (EApp (EApp (EVar "orderRefusalMsg") (EVar "name")) (EVar "hi")) (EVar "bound")) (EVar "p"))) (arm (PTuple PWild PWild (PCon "Some" (PVar "p"))) () (EApp (EApp (EApp (EVar "namePatternRefusalMsg") (EVar "name")) (EVar "hi")) (EVar "p"))) (arm PWild () (EBlock (DoLet false false (PVar "why") (EMatch (EApp (EApp (EVar "authorityPathRefusal") (EVar "lower")) (EVar "upper")) (arm (PCon "Some" (PVar "refusal")) () (EBinOp "++" (EBinOp "++" (ELit (LString "; ")) (EApp (EVar "$core.display") (EApp (EVar "pathRefusalText") (EVar "refusal")))) (ELit (LString "")))) (arm (PCon "None") () (ELit (LString ""))))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "indexFixedUpper") (EVar "mctx")) (EVar "written")) (EApp (EVar "not") (EApp (EApp (EVar "signatureWritesIndex") (EVar "mctx")) (EVar "name")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where the value's type has the index "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString "; an authority in a type argument is invariant, so write an index that holds both where the type is written, or on a signature for the binding it was inferred from"))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))) (EMatch (EApp (EVar "boundedBinderIn") (EVar "lower")) (arm (PCon "Some" (PTuple (PVar "binder") (PVar "bound"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where only "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " is admitted, and its signature bounds `"))) (EApp (EVar "$core.display") (EVar "binder"))) (ELit (LString "` by `@"))) (EApp (EVar "$core.display") (EVar "bound"))) (ELit (LString "`, which is wider; narrow the bound written on `"))) (EApp (EVar "$core.display") (EVar "binder"))) (ELit (LString "`, or widen the bound it is passed to"))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where its declared bound admits only "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString "; stay within the bound, or widen it"))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))))))))))))))
(DTypeSig false "boundedBinderIn" (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "boundedBinderIn" ((PVar "lower")) (EApp (EVar "head") (EApp (EApp (EVar "filterMap") (ELam ((PVar "cell")) (EMatch (ETuple (EApp (EVar "authvarName") (EVar "cell")) (EApp (EVar "authvarBound") (EVar "cell"))) (arm (PTuple (PCon "Some" (PVar "n")) (PCon "Some" (PVar "bound"))) () (EApp (EVar "Some") (ETuple (EVar "n") (EApp (EApp (EVar "renderQualifierWith") (ELam (PWild) (ELit (LString "_")))) (EVar "bound"))))) (arm PWild () (EVar "None"))))) (EApp (EVar "authVars") (EVar "lower")))))
(DTypeSig false "ordinaryBoundFailureMsg" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Authority") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Authority") (TyCon "String")))))))))
(DFunDef false "ordinaryBoundFailureMsg" ((PVar "mctx") (PVar "name") (PVar "label") (PVar "lower") (PVar "lo") (PVar "hi") (PVar "upper")) (EBlock (DoLet false false (PVar "head") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where only "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " is admitted, an authority the caller chooses")))) (DoLet false false (PVar "extended") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "c"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "extendedBindersRef") "value")))) (EApp (EVar "authVars") (EVar "upper")))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "authIsTop") (EVar "lower")) (EApp (EVar "isNonEmptyL") (EVar "extended"))) (EBlock (DoLet false false (PVar "tail") (ELit (LString "; an extension of it is the whole domain, so "))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "domainHasPatterns") (EApp (EVar "authvarDomain") (EVar "c"))))) (EVar "extended")) (arm (PCons (PVar "c") PWild) () (EBlock (DoLet false false (PVar "n") (EApp (EApp (EVar "optionOr") (EVar "hi")) (EApp (EVar "authvarName") (EVar "c")))) (DoLet false false (PVar "star") (EApp (EApp (EVar "starSpelling") (EVar "n")) (EApp (EApp (EApp (EApp (EVar "binderLabel") (EVar "mctx")) (EVar "name")) (EVar "n")) (EVar "label")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "tail"))) (ELit (LString "declare "))) (EApp (EVar "$core.display") (EVar "star"))) (ELit (LString "")))))) (arm (PList) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "tail"))) (ELit (LString "perform the operation on the named argument and extend the value at the call site"))))))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "; perform the operation on the named argument, or widen the declared row to the label bare")))))))
(DTypeSig false "binderLabel" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "binderLabel" ((PVar "mctx") (PVar "fn") (PVar "n") (PVar "key")) (EBlock (DoLet false false (PVar "written") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "fn")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigTyMapRef") "value"))) (ELam ((PVar "ty")) (EApp (EApp (EApp (EVar "binderLabelIn") (EVar "mctx")) (EVar "n")) (EVar "ty"))))) (DoExpr (EApp (EApp (EVar "orElseOpt") (EVar "written")) (EApp (EApp (EVar "map") (EVar "labelKeyName")) (EVar "key"))))))
(DTypeSig false "binderLabelIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "binderLabelIn" ((PVar "mctx") (PVar "n") (PVar "ty")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EApp (EVar "namedArgDomains") (EVar "ty"))) (arm (PCon "Some" (PCon "Some" (PVar "d"))) () (EApp (EVar "Some") (EFieldAccess (EVar "d") "eatLabel"))) (arm PWild () (EMatch (EBinOp "++" (EApp (EApp (EVar "atomBindersIn") (ELam ((PVar "a")) (EApp (EApp (EVar "atomNaming") (EVar "n")) (EVar "a")))) (EVar "ty")) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EListLit)) (EApp (EVar "slotLabelsNaming") (EVar "n"))) (EVar "ty"))) (arm (PCons (PVar "l") PWild) () (EApp (EVar "Some") (EVar "l"))) (arm (PList) () (EVar "None"))))))
(DTypeSig false "slotLabelsNaming" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "slotLabelsNaming" ((PVar "n") (PCons (PCon "KAuth" (PVar "l") PWild) (PVar "ks")) (PCons (PCon "TyVar" (PVar "m")) (PVar "as2"))) (EIf (EBinOp "==" (EVar "m") (EVar "n")) (EBinOp "::" (EApp (EVar "effLabelName") (EVar "l")) (EApp (EApp (EApp (EVar "slotLabelsNaming") (EVar "n")) (EVar "ks")) (EVar "as2"))) (EApp (EApp (EApp (EVar "slotLabelsNaming") (EVar "n")) (EVar "ks")) (EVar "as2"))))
(DFunDef false "slotLabelsNaming" ((PVar "n") (PCons PWild (PVar "ks")) (PCons PWild (PVar "as2"))) (EApp (EApp (EApp (EVar "slotLabelsNaming") (EVar "n")) (EVar "ks")) (EVar "as2")))
(DFunDef false "slotLabelsNaming" (PWild PWild PWild) (EListLit))
(DTypeSig false "atomNaming" (TyFun (TyCon "String") (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "atomNaming" ((PVar "n") (PVar "a")) (EMatch (EFieldAccess (EVar "a") "eatParam") (arm (PCon "EPName" (PVar "m")) () (EIf (EBinOp "==" (EVar "m") (EVar "n")) (EListLit (EFieldAccess (EVar "a") "eatLabel")) (EListLit))) (arm PWild () (EListLit))))
(DTypeSig false "labelKeyName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "labelKeyName" ((PVar "key")) (EMatch (EApp (EVar "reverseL") (EApp (EApp (EVar "splitOnChar") (ELit (LChar ":"))) (EVar "key"))) (arm (PCons (PVar "last") PWild) () (EVar "last")) (arm (PList) () (EVar "key"))))
(DTypeSig false "binderIn" (TyFun (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "binderIn" ((PVar "table") (PVar "q")) (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "c"))) (EFieldAccess (EVar "table") "value")))) (EApp (EVar "authVars") (EVar "q"))))
(DTypeSig false "mentionsOpened" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "mentionsOpened" ((PVar "mctx") (PVar "q")) (EApp (EApp (EVar "anyList") (ELam ((PVar "cell")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedAuthvarsRef") "value")))) (EApp (EVar "authVars") (EVar "q"))))
(DTypeSig false "solvedUpper" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyCon "Bool"))))
(DFunDef false "solvedUpper" ((PVar "mctx") (PCon "Some" (PCon "AVar" (PVar "cell")))) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "ALink" PWild PWild PWild PWild) () (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "indexSubstitutedRef") "value")))) (arm (PCon "AUnbound" PWild PWild PWild PWild PWild) () (EVar "False"))))
(DFunDef false "solvedUpper" ((PVar "_mctx") PWild) (EVar "False"))
(DTypeSig false "indexFixedUpper" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyCon "Bool"))))
(DFunDef false "indexFixedUpper" ((PVar "mctx") (PCon "Some" (PCon "AVar" (PVar "cell")))) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "ALink" PWild PWild PWild PWild) () (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "indexSubstitutedRef") "value"))) (arm (PCon "AUnbound" PWild PWild PWild PWild PWild) () (EVar "False"))))
(DFunDef false "indexFixedUpper" ((PVar "_mctx") PWild) (EVar "False"))
(DTypeSig false "signatureWritesIndex" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "signatureWritesIndex" ((PVar "mctx") (PVar "fn")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "fn")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigTyMapRef") "value")) (arm (PCon "Some" (PVar "ty")) () (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EListLit)) (EVar "writtenIndexSlots")) (EVar "ty")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "writtenIndexSlots" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Unit")))))
(DFunDef false "writtenIndexSlots" ((PCons (PCon "KAuth" PWild PWild) (PVar "ks")) (PCons (PCon "TyAuth" (PVar "ps") PWild) (PVar "as2"))) (EIf (EBinOp "<" (EApp (EVar "listLen") (EApp (EVar "authTermNames") (EVar "ps"))) (EApp (EVar "listLen") (EVar "ps"))) (EBinOp "::" (ELit LUnit) (EApp (EApp (EVar "writtenIndexSlots") (EVar "ks")) (EVar "as2"))) (EApp (EApp (EVar "writtenIndexSlots") (EVar "ks")) (EVar "as2"))))
(DFunDef false "writtenIndexSlots" ((PCons PWild (PVar "ks")) (PCons PWild (PVar "as2"))) (EApp (EApp (EVar "writtenIndexSlots") (EVar "ks")) (EVar "as2")))
(DFunDef false "writtenIndexSlots" (PWild PWild) (EListLit))
(DTypeSig false "paramVarianceGuard" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Polarity"))) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "paramVarianceGuard" ((PVar "dyn") (PVar "slots") (PVar "b1") (PVar "b2")) (EMatch (EApp (EVar "nextSlot") (EVar "slots")) (arm (PCon "SlotCovariant") () (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "b1")) (EVar "b2"))) (arm (POr (PCon "SlotFixed") (PCon "SlotUnseen")) () (EApp (EApp (EApp (EVar "unifyIn") (ERecordUpdate (EVar "dyn") ((fa "dcNonCovariant" (EVar "True"))))) (EVar "b1")) (EVar "b2")))))
(DTypeSig false "paramPolaritiesOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TabKey") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Polarity"))))))
(DFunDef false "paramPolaritiesOf" ((PVar "mctx") (PVar "key")) (EApp (EApp (EVar "paramPolaritiesByName") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamPolarityIdxRef") "value")) (EVar "key")))
(DTypeSig false "unifyVars" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyCon "Unit")))))
(DFunDef false "unifyVars" ((PVar "dyn") (PVar "c1") (PVar "c2")) (EIf (EBinOp "==" (EApp (EVar "tyvarId") (EVar "c1")) (EApp (EVar "tyvarId") (EVar "c2"))) (ELit LUnit) (EApp (EApp (EApp (EVar "bindVar") (EVar "dyn")) (EVar "c1")) (EApp (EVar "TVar") (EVar "c2")))))
(DTypeSig false "bindVar" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "bindVar" ((PVar "dyn") (PVar "cell") (PVar "t")) (EBlock (DoLet false false (PVar "level") (EApp (EVar "tyvarLevel") (EVar "cell"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "occursCheckFailed")) (EVar "False"))) (DoExpr (EIf (EApp (EVar "isClosedLevel") (EVar "level")) (EApp (EApp (EApp (EVar "reportClosedVariable") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "None")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "occursAdjust") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "level")) (EVar "t"))) (DoExpr (EIf (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "occursCheckFailed") "value") (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EApp (EVar "propagatePoison") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "cell")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EVar "notePin") (EVar "dyn")) (EVar "cell")) (EVar "t"))) (DoLet false false (PVar "shaped") (EApp (EApp (EApp (EVar "takeJoinsShapedBy") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "cell")) (EVar "t"))) (DoLet false false (PVar "root") (EApp (EVar "tyvarId") (EVar "cell"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EVar "Link") (EVar "t")))) (DoExpr (EApp (EApp (EApp (EVar "moveOpenLits") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "root")) (EVar "t"))) (DoExpr (EApp (EApp (EVar "settleShapedJoins") (EVar "dyn")) (EVar "shaped"))))))))
(DTypeSig false "moveOpenLits" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "moveOpenLits" ((PVar "mctx") (PVar "root") (PVar "t")) (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "root")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitOpen") "value")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "lits")) () (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "IdMap.delete") (EVar "root")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitOpen") "value"))) (DoLet false false (PVar "target") (EApp (EVar "rootIdOf") (EVar "t"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitOpen")) (EIf (EBinOp "<" (EVar "target") (ELit (LInt 0))) (EVar "others") (EApp (EApp (EApp (EApp (EVar "IdMap.insertWith") (EVar "LitJoin")) (EVar "target")) (EVar "lits")) (EVar "others")))))))))
(DTypeSig false "takeJoinsShapedBy" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "PendingJoin"))))))
(DFunDef false "takeJoinsShapedBy" ((PVar "mctx") (PVar "cell") (PVar "t")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "tyvarId") (EVar "cell"))) (DoLet false false (PVar "roots") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinRoots") "value")) (DoExpr (EIf (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "roots")) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "IdMap.delete") (EVar "id")) (EVar "roots"))) (DoExpr (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "other")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinRoots")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "tyvarId") (EVar "other"))) (ELit LUnit)) (EVar "others")))) (DoExpr (EListLit)))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinRoots")) (EVar "others"))) (DoLet false false (PTuple (PVar "hits") (PVar "kept")) (EApp (EApp (EVar "partition") (EApp (EVar "joinResultIs") (EVar "id"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef") "value"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef")) (EVar "kept"))) (DoExpr (EVar "hits"))))))) (EListLit)))))
(DTypeSig false "joinResultIs" (TyFun (TyCon "Int") (TyFun (TyCon "PendingJoin") (TyCon "Bool"))))
(DFunDef false "joinResultIs" ((PVar "id") (PVar "pj")) (EMatch (EApp (EVar "normalize") (EFieldAccess (EVar "pj") "pjResult")) (arm (PCon "TVar" (PVar "c")) () (EBinOp "==" (EApp (EVar "tyvarId") (EVar "c")) (EVar "id"))) (arm PWild () (EVar "False"))))
(DTypeSig false "settleShapedJoins" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "PendingJoin")) (TyCon "Unit"))))
(DFunDef false "settleShapedJoins" ((PVar "_dyn") (PList)) (ELit LUnit))
(DFunDef false "settleShapedJoins" ((PVar "dyn") (PVar "shaped")) (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "pj")) (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PTuple (PVar "loc") (PVar "value"))) (EApp (EApp (EApp (EApp (EApp (EVar "joinValueInto") (EVar "dyn")) (EFieldAccess (EVar "pj") "pjContext")) (EVar "loc")) (EFieldAccess (EVar "pj") "pjResult")) (EVar "value")))) (ELit LUnit)) (EFieldAccess (EVar "pj") "pjValues")))) (ELit LUnit)) (EVar "shaped")))
(DTypeSig false "propagatePoison" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "propagatePoison" ((PVar "mctx") (PVar "cell") (PVar "t")) (EIf (EApp (EApp (EVar "isPoisoned") (EVar "mctx")) (EApp (EVar "tyvarId") (EVar "cell"))) (EApp (EApp (EVar "poisonVars") (EVar "mctx")) (EApp (EVar "monoUnboundIds") (EVar "t"))) (ELit LUnit)))
(DTypeSig true "isPoisoned" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isPoisoned" ((PVar "mctx") (PVar "id")) (EBinOp "||" (EBinOp "<" (EVar "id") (ELit (LInt 0))) (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "poisonedVars") "value"))))
(DTypeSig true "poisonVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "poisonVars" ((PVar "mctx") (PVar "ids")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "poisonedVars")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "id")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (ELit LUnit)) (EVar "acc")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "poisonedVars") "value")) (EVar "ids")))) (DoExpr (EApp (EApp (EVar "dropLiveVars") (EVar "mctx")) (EVar "ids")))))
(DTypeSig true "dropLiveVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "dropLiveVars" ((PVar "mctx") (PVar "ids")) (EBlock (DoLet false false (PVar "live") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "liveMembersRef") "value")) (DoExpr (EIf (EBinOp ">" (EApp (EVar "omSize") (EFieldAccess (EVar "live") "lmIds")) (ELit (LInt 0))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "liveMembersRef")) (ERecordUpdate (EVar "live") ((fa "lmIds" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "id")) (EApp (EApp (EVar "omDelete") (EApp (EVar "intToString") (EVar "id"))) (EVar "acc")))) (EFieldAccess (EVar "live") "lmIds")) (EVar "ids")))))) (ELit LUnit)))))
(DTypeSig false "notePin" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "notePin" ((PVar "dyn") (PVar "cell") (PVar "t")) (EMatch (EFieldAccess (EVar "dyn") "dcPins") (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "watch")) () (EBlock (DoLet false true (PVar "namesAt") (ELam ((PVar "id")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "filterList") (ELam ((PVar "v")) (EBinOp "==" (EApp (EVar "fst") (EVar "v")) (EVar "id")))) (EFieldAccess (EFieldAccess (EVar "watch") "pwVars") "value"))))) (DoExpr (EMatch (EApp (EVar "namesAt") (EApp (EVar "tyvarId") (EVar "cell"))) (arm (PList) () (ELit LUnit)) (arm (PVar "names") () (EBlock (DoLet false false (PVar "fixes") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc")))) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "other")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "watch") "pwVars")) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EApp (EVar "tyvarId") (EVar "other")) (EVar "n")))) (EVar "names")) (EFieldAccess (EFieldAccess (EVar "watch") "pwVars") "value")))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "n")) (EVar "names"))))) (EApp (EVar "namesAt") (EApp (EVar "tyvarId") (EVar "other")))) (arm (PList) () (EListLit)) (arm (PVar "met") () (EBinOp "++" (EVar "names") (EVar "met"))))))) (arm PWild () (EVar "names"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "watch") "pwPins")) (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "watch") "pwPins") "value") (EVar "fixes"))))))))))))
(DTypeSig true "poisonMismatchVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "poisonMismatchVars" ((PVar "mctx") (PVar "a") (PVar "b")) (EApp (EApp (EVar "poisonVars") (EVar "mctx")) (EBinOp "++" (EApp (EVar "monoUnboundIds") (EVar "a")) (EApp (EVar "monoUnboundIds") (EVar "b")))))
(DTypeSig false "typeMismatch" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "typeMismatch" ((PVar "dyn") (PVar "a") (PVar "b")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "a")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EVar "typeMismatchReport") (EApp (EApp (EApp (EVar "blamedDyn") (EVar "dyn")) (EVar "a")) (EVar "b"))) (EVar "a")) (EVar "b")))))
(DTypeSig false "blamedDyn" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "DynCtx")))))
(DFunDef false "blamedDyn" ((PVar "dyn") (PVar "a") (PVar "b")) (EMatch (EFieldAccess (EVar "dyn") "dcBlame") (arm (PCon "None") () (EVar "dyn")) (arm (PCon "Some" (PVar "place")) () (EApp (EApp (EVar "dynAtIfSome") (EApp (EApp (EVar "place") (EVar "a")) (EVar "b"))) (ERecordUpdate (EVar "dyn") ((fa "dcDo" (EVar "None"))))))))
(DTypeSig false "activeDo" (TyFun (TyCon "DynCtx") (TyApp (TyCon "Option") (TyCon "DoCtx"))))
(DFunDef false "activeDo" ((PVar "dyn")) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "dyn") "dcDo")) (ELam ((PVar "doCtx")) (EIf (EFieldAccess (EFieldAccess (EVar "doCtx") "doReported") "value") (EVar "None") (EApp (EVar "Some") (EVar "doCtx"))))))
(DTypeSig false "mismatchHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "String")))))
(DFunDef false "mismatchHere" ((PVar "mctx") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "typeMismatchMsg") (EApp (EVar "typeScopeHere") (EVar "mctx"))) (EVar "a")) (EVar "b")))
(DTypeSig false "typeMismatchReport" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "typeMismatchReport" ((PVar "dyn") (PVar "a") (PVar "b")) (EMatch (EFieldAccess (EVar "dyn") "dcMethodMismatch") (arm (PCon "Some" (PVar "mname")) () (EBlock (DoLet false false (PTuple (PVar "declared") (PVar "written")) (EApp (EApp (EApp (EVar "mismatchSides") (EApp (EVar "typeScopeHere") (EFieldAccess (EVar "dyn") "dcModule"))) (EVar "a")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "TMethodMismatch")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "method `")) (EApp (EVar "$core.display") (EVar "mname"))) (ELit (LString "` has type "))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString " but its interface declares "))) (EApp (EVar "$core.display") (EVar "declared"))) (ELit (LString ""))))))) (arm (PCon "None") () (EMatch (EFieldAccess (EVar "dyn") "dcTupleCall") (arm (PCon "Some" (PTuple (PVar "help") (PVar "fix"))) () (EApp (EApp (EApp (EApp (EApp (EVar "pushMismatchOncePerExpr") (EVar "dyn")) (EVar "a")) (EVar "b")) (EApp (EVar "Some") (EVar "help"))) (EVar "fix"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "typeMismatchReportJoin") (EVar "dyn")) (EVar "a")) (EVar "b")))))))
(DTypeSig false "typeMismatchReportJoin" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "typeMismatchReportJoin" ((PVar "dyn") (PVar "a") (PVar "b")) (EMatch (EFieldAccess (EVar "dyn") "dcJoin") (arm (PCon "Some" (PCon "JoinElselessIf")) () (EApp (EApp (EApp (EApp (EApp (EVar "pushMismatchOncePerExpr") (EVar "dyn")) (EVar "a")) (EVar "b")) (EApp (EVar "Some") (EVar "elselessIfHelp"))) (EVar "None"))) (arm (PCon "Some" (PCon "JoinAppend")) ((GBool (EApp (EApp (EVar "appendsNumber") (EVar "a")) (EVar "b")))) (EApp (EApp (EApp (EApp (EApp (EVar "pushMismatchOncePerExpr") (EVar "dyn")) (EVar "a")) (EVar "b")) (EApp (EVar "Some") (EVar "interpolateHelp"))) (EVar "None"))) (arm PWild () (EMatch (ETuple (EApp (EVar "activeDo") (EVar "dyn")) (EApp (EApp (EApp (EVar "constrainedApplicationHelp") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "a")) (EVar "b"))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "help"))) () (EApp (EApp (EApp (EApp (EApp (EVar "pushMismatchOncePerExpr") (EVar "dyn")) (EVar "a")) (EVar "b")) (EApp (EVar "Some") (EVar "help"))) (EVar "None"))) (arm PWild () (EApp (EApp (EApp (EVar "typeMismatchReportRest") (EVar "dyn")) (EVar "a")) (EVar "b")))))))
(DTypeSig false "constrainedApplicationHelp" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "constrainedApplicationHelp" ((PVar "mctx") (PVar "a") (PVar "b")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "app") (PVar "plain") (PVar "ifaces"))) (EBlock (DoLet false false (PTuple (PVar "applied") (PVar "bare")) (EApp (EApp (EApp (EVar "mismatchSides") (EApp (EVar "typeScopeHere") (EVar "mctx"))) (EVar "app")) (EVar "plain"))) (DoExpr (EApp (EApp (EApp (EVar "constrainedApplicationText") (EVar "applied")) (EVar "bare")) (EVar "ifaces")))))) (EApp (EApp (EVar "orElseOpt") (EApp (EApp (EApp (EVar "appliedVarIfaces") (EVar "mctx")) (EVar "a")) (EVar "b"))) (EApp (EApp (EApp (EVar "appliedVarIfaces") (EVar "mctx")) (EVar "b")) (EVar "a")))))
(DTypeSig false "appliedVarIfaces" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyTuple (TyCon "Mono") (TyCon "Mono") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "appliedVarIfaces" ((PVar "mctx") (PVar "app") (PVar "plain")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "app")) (EApp (EVar "normalize") (EVar "plain"))) (arm (PTuple (PCon "TApp" PWild PWild) (PCon "TApp" PWild PWild)) () (EVar "None")) (arm (PTuple (PCon "TApp" PWild PWild) PWild) () (EMatch (EApp (EVar "normalize") (EApp (EVar "spineHead") (EVar "app"))) (arm (PCon "TVar" (PVar "cell")) () (EMatch (EApp (EApp (EVar "ifacesConstrainingVar") (EVar "mctx")) (EApp (EVar "tyvarId") (EVar "cell"))) (arm (PList) () (EVar "None")) (arm (PVar "ifaces") () (EApp (EVar "Some") (ETuple (EVar "app") (EVar "plain") (EVar "ifaces")))))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))
(DTypeSig false "ifacesConstrainingVar" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ifacesConstrainingVar" ((PVar "mctx") (PVar "id")) (EBlock (DoLet false false (PVar "pending") (EBinOp "++" (EApp (EVar "wAll") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EApp (EVar "wAll") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")))) (DoLet false false (PVar "onVar") (EApp (EApp (EVar "filter") (ELam ((PVar "o")) (EApp (EApp (EVar "anyList") (EApp (EVar "sameRootId") (EVar "id"))) (EFieldAccess (EFieldAccess (EVar "o") "pred") "args")))) (EVar "pending"))) (DoExpr (EApp (EVar "dedup") (EApp (EApp (EVar "map") (ELam ((PVar "o")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName"))) (EVar "onVar"))))))
(DTypeSig false "typeMismatchReportRest" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "typeMismatchReportRest" ((PVar "dyn") (PVar "a") (PVar "b")) (EMatch (EApp (EVar "activeDo") (EVar "dyn")) (arm (PCon "Some" (PVar "doCtx")) () (EApp (EApp (EApp (EApp (EVar "typeMismatchInDo") (EVar "dyn")) (EVar "a")) (EVar "b")) (EVar "doCtx"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "firstTupleCallHint") (EFieldAccess (EVar "dyn") "dcModule")) (EListLit (EVar "a") (EVar "b"))) (arm (PCon "Some" (PTuple (PVar "help") (PVar "fix"))) () (EApp (EApp (EApp (EApp (EApp (EVar "pushMismatchOncePerExpr") (EVar "dyn")) (EVar "a")) (EVar "b")) (EApp (EVar "Some") (EVar "help"))) (EVar "fix"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "sameSpellingHint") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "currentModuleRef") "value")) (EVar "a")) (EVar "b")) (arm (PCon "Some" (PVar "help")) () (EApp (EApp (EApp (EApp (EApp (EVar "pushMismatch") (EVar "dyn")) (EVar "a")) (EVar "b")) (EVar "None")) (EApp (EVar "Some") (EVar "help")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "help") (EApp (EApp (EVar "orElseOpt") (EApp (EApp (EVar "shapeMismatchHint") (EVar "a")) (EVar "b"))) (EApp (EApp (EVar "orElseOpt") (EApp (EVar "importedCalleeHelp") (EVar "dyn"))) (EApp (EApp (EVar "functionValueHint") (EVar "a")) (EVar "b"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "pushMismatch") (EVar "dyn")) (EVar "a")) (EVar "b")) (EApp (EApp (EApp (EVar "argumentNote") (EVar "dyn")) (EVar "a")) (EVar "b"))) (EVar "help")))))))))))
(DTypeSig false "pushMismatch" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "pushMismatch" ((PVar "dyn") (PVar "a") (PVar "b") (PVar "note") (PVar "help")) (EBlock (DoLet false false (PVar "clause") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "; ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))) (EVar "note"))) (DoExpr (EApp (EApp (EApp (EVar "recordOncePerBindingAs") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EApp (EApp (EVar "mismatchHere") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "a")) (EVar "b"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mismatchDiag") (EVar "dyn")) (EVar "a")) (EVar "b")) (EVar "clause")) (EVar "help")) (EVar "None"))))))
(DTypeSig false "pushMismatchOncePerExpr" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String"))) (TyCon "Unit")))))))
(DFunDef false "pushMismatchOncePerExpr" ((PVar "dyn") (PVar "a") (PVar "b") (PVar "help") (PVar "fix")) (EApp (EApp (EVar "pushTypeErrorOncePerExpr") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mismatchDiag") (EVar "dyn")) (EVar "a")) (EVar "b")) (ELit (LString ""))) (EVar "help")) (EVar "fix"))))
(DTypeSig false "mismatchDiag" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String"))) (TyCon "TcDiag"))))))))
(DFunDef false "mismatchDiag" ((PVar "dyn") (PVar "a") (PVar "b") (PVar "clause") (PVar "help") (PVar "fix")) (EBlock (DoLet false false (PVar "place") (EMatch (EFieldAccess (EVar "dyn") "dcArgument") (arm (PCon "Some" (PCon "WholeArgument" (PVar "call") (PVar "slot") (PVar "arg"))) ((GBool (EApp (EVar "not") (EApp (EVar "generatedHead") (EFieldAccess (EVar "dyn") "dcCallee"))))) (EApp (EVar "Some") (ERecordCreate "ArgumentPlace" ((fa "apCall" (EApp (EVar "firstExprLoc") (EVar "call"))) (fa "apWanted" (EVar "slot")) (fa "apGiven" (EVar "arg")))))) (arm PWild () (EVar "None")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "TTypeMismatch")) (ELit (LInt 1))) (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "mismatchHere") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "a")) (EVar "b")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "clause"))) (ELit (LString "")))) (EVar "help")) (EVar "fix")) (EApp (EVar "TcClash") (EApp (EVar "frozenClash") (EApp (EApp (EApp (EVar "Mismatched") (EVar "a")) (EVar "b")) (EVar "place"))))))))
(DTypeSig false "argumentNote" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "argumentNote" ((PVar "dyn") (PVar "a") (PVar "b")) (EMatch (EFieldAccess (EVar "dyn") "dcArgument") (arm (PCon "Some" (PCon "WholeArgument" PWild (PVar "slot") (PVar "arg"))) () (EBlock (DoLet false false (PVar "whole") (ETuple (EApp (EVar "ppMono") (EVar "slot")) (EApp (EVar "ppMono") (EVar "arg")))) (DoLet false false (PVar "part") (ETuple (EApp (EVar "ppMono") (EVar "a")) (EApp (EVar "ppMono") (EVar "b")))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "generatedHead") (EFieldAccess (EVar "dyn") "dcCallee")) (EBinOp "==" (EVar "whole") (EVar "part"))) (EBinOp "==" (EVar "whole") (ETuple (EApp (EVar "snd") (EVar "part")) (EApp (EVar "fst") (EVar "part"))))) (EVar "None") (EBlock (DoLet false false (PTuple (PVar "takes") (PVar "given")) (EApp (EApp (EApp (EVar "mismatchSides") (EApp (EVar "typeScopeHere") (EFieldAccess (EVar "dyn") "dcModule"))) (EVar "slot")) (EVar "arg"))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EVar "argumentText") (EFieldAccess (EVar "dyn") "dcCallee")) (EVar "takes")) (EVar "given"))))))))) (arm (PCon "Some" (PCon "PartOfArgument" (PVar "slot"))) () (EBlock (DoLet false false (PVar "takes") (EApp (EVar "ppMono") (EVar "slot"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "generatedHead") (EFieldAccess (EVar "dyn") "dcCallee")) (EBinOp "==" (EVar "takes") (EApp (EVar "ppMono") (EVar "a")))) (EBinOp "==" (EVar "takes") (EApp (EVar "ppMono") (EVar "b")))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EVar "argumentPartText") (EFieldAccess (EVar "dyn") "dcCallee")) (EVar "takes"))))))) (arm (PCon "None") () (EVar "None"))))
(DTypeSig false "generatedHead" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "generatedHead" ((PCon "None")) (EVar "False"))
(DFunDef false "generatedHead" ((PCon "Some" (PVar "name"))) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "$"))) (EVar "name")) (arm (PCons (PLit (LString "")) (PCons PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "argumentText" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "argumentText" ((PCon "Some" (PVar "name")) (PVar "slot") (PVar "arg")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the argument is `")) (EApp (EVar "$core.display") (EVar "arg"))) (ELit (LString "` where `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` takes `"))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString "`"))))
(DFunDef false "argumentText" ((PCon "None") (PVar "slot") (PVar "arg")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the argument is `")) (EApp (EVar "$core.display") (EVar "arg"))) (ELit (LString "` where `"))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString "` is expected"))))
(DTypeSig false "argumentPartText" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "argumentPartText" ((PCon "Some" (PVar "name")) (PVar "slot")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "this is in an argument where `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` takes `"))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString "`"))))
(DFunDef false "argumentPartText" ((PCon "None") (PVar "slot")) (EBinOp "++" (EBinOp "++" (ELit (LString "this is in an argument where `")) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString "` is expected"))))
(DTypeSig false "importedCalleeHelp" (TyFun (TyCon "DynCtx") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "importedCalleeHelp" ((PVar "dyn")) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "dyn") "dcCallee")) (ELam ((PVar "name")) (ELet false (PVar "cells") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") (ELet false (PVar "decls") (EMatch (EFieldAccess (EFieldAccess (EVar "cells") "methodScopeCtxRef") "value") (arm (PCon "Some" (PTuple (PVar "ds") PWild PWild)) () (EVar "ds")) (arm (PCon "None") () (EListLit))) (ELet false (PVar "plain") (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "cells") "currentImportOriginsRef") "value")) (EApp (EVar "Some") (EVar "name"))) (EApp (EApp (EVar "importsByName") (EVar "name")) (EVar "decls"))) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "name")) (EApp (EVar "declTopFnNames") (EVar "decls"))))) (ELet false (PVar "owned") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph") "config") "value") "tcStdlibOwned") (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "cells") "currentImportDefinersRef") "value")) (arm (PCon "Some" (PVar "mid")) ((GBool (EBinOp "&&" (EVar "plain") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "owned"))))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` here is `"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` (selectively imported from `"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "`); an unqualified `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` from any other module needs its own import"))))) (arm PWild () (EVar "None"))))))))))
(DTypeSig false "importsByName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool"))))
(DFunDef false "importsByName" ((PVar "name") (PVar "decls")) (EApp (EApp (EVar "any") (EApp (EVar "importDeclNames") (EVar "name"))) (EVar "decls")))
(DTypeSig false "importDeclNames" (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "importDeclNames" ((PVar "name") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "importDeclNames") (EVar "name")) (EVar "d")))
(DFunDef false "importDeclNames" ((PVar "name") (PCon "DUse" PWild (PCon "UseGroup" PWild (PVar "ms")) PWild)) (EApp (EApp (EVar "any") (ELam ((PVar "m")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "useMemberOrigin") (EVar "m")) (EVar "name")) (EBinOp "==" (EApp (EVar "useMemberLocal") (EVar "m")) (EVar "name"))))) (EVar "ms")))
(DFunDef false "importDeclNames" (PWild PWild) (EVar "False"))
(DTypeSig false "typeMismatchInDo" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "DoCtx") (TyCon "Unit"))))))
(DFunDef false "typeMismatchInDo" ((PVar "dyn") (PVar "a") (PVar "b") (PVar "doCtx")) (EIf (EBinOp "/=" (EApp (EVar "monoIsApp") (EApp (EVar "normalize") (EVar "a"))) (EApp (EVar "monoIsApp") (EApp (EVar "normalize") (EVar "b")))) (EApp (EApp (EVar "recordDoMonadError") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "doCtx")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "pushMismatch") (EVar "dyn")) (EVar "a")) (EVar "b")) (EVar "None")) (EVar "None")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "recordDoMonadError" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DoCtx") (TyCon "Unit"))))
(DFunDef false "recordDoMonadError" ((PVar "mctx") (PVar "doCtx")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "doCtx") "doReported")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "recordTypeError") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "TDoNotMonad")) (ELit (LInt 1))) (EApp (EVar "Some") (EFieldAccess (EVar "doCtx") "doLoc"))) (EIf (EFieldAccess (EVar "doCtx") "doDeferred") (EVar "deferRequiresMonadMsg") (EVar "doRequiresMonadMsg"))) (EVar "None")) (EVar "None")) (EVar "TcAlone"))))))
(DTypeSig true "generalize" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "Scheme"))))
(DFunDef false "generalize" ((PVar "mctx") (PVar "t")) (EApp (EApp (EApp (EApp (EVar "quantifyFree") (EVar "mctx")) (EListLit)) (EVar "pureRow")) (EVar "t")))
(DTypeSig true "generalizeBindingDeclared" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "AuthResidual")) (TyFun (TyCon "EffRow") (TyFun (TyCon "Mono") (TyCon "Scheme")))))))
(DFunDef false "generalizeBindingDeclared" ((PVar "dyn") (PVar "declared") (PVar "residual") (PVar "force") (PVar "t")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "defaultDeferredPatLitsIn") (EVar "dyn")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "currentLevel") "value")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "defaultSourcelessAuthorities") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "declared")) (EVar "force")) (EVar "t"))) (DoLet false false (PVar "scheme") (EApp (EApp (EApp (EApp (EVar "quantifyFree") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "residual")) (EVar "force")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EVar "closeVariables") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "force")) (EVar "t"))) (DoExpr (EVar "scheme"))))
(DTypeSig true "quantifiesNothing" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "quantifiesNothing" ((PVar "mctx") (PVar "t")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEmptyL") (EApp (EApp (EVar "freeGenVars") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "t"))) (EApp (EVar "isEmptyL") (EApp (EApp (EVar "freeEffvars") (EVar "mctx")) (EVar "t")))) (EApp (EVar "isEmptyL") (EApp (EApp (EVar "freeAuthvars") (EVar "mctx")) (EVar "t")))))
(DTypeSig false "quantifyFree" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "AuthResidual")) (TyFun (TyCon "EffRow") (TyFun (TyCon "Mono") (TyCon "Scheme"))))))
(DFunDef false "quantifyFree" ((PVar "mctx") (PVar "residual") (PVar "force") (PVar "t")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EApp (EVar "dedupI") (EApp (EApp (EVar "freeGenVars") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "t")))) (EApp (EVar "dedupI") (EBinOp "++" (EApp (EApp (EVar "freeEffvars") (EVar "mctx")) (EVar "t")) (EApp (EApp (EVar "rowFreeEffvars") (EVar "mctx")) (EVar "force"))))) (EApp (EVar "dedupI") (EBinOp "++" (EApp (EApp (EVar "freeAuthvars") (EVar "mctx")) (EVar "t")) (EApp (EApp (EVar "rowFreeAuthvars") (EVar "mctx")) (EVar "force"))))) (EVar "residual")) (EVar "force")) (EVar "t")))
(DTypeSig true "lowerToCurrent" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "Unit"))))
(DFunDef false "lowerToCurrent" ((PVar "mctx") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Unbound" (PVar "id") (PVar "lvl")) () (EBlock (DoLet false false (PVar "current") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (DoExpr (EIf (EBinOp ">" (EVar "lvl") (EVar "current")) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EVar "Unbound") (EVar "id")) (EApp (EApp (EApp (EApp (EApp (EVar "loweredLevel") (EVar "mctx")) (EVar "id")) (EVar "None")) (EVar "lvl")) (EVar "current")))) (ELit LUnit))))) (arm (PCon "Link" (PVar "t2")) () (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "t2"))))) (arm (PCon "TCon" PWild PWild) () (ELit LUnit)) (arm (PCon "TRigid" PWild) () (ELit LUnit)) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EBlock (DoExpr (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "b"))))) (arm (PCon "TFun" (PVar "a") (PVar "r") (PVar "b")) () (EBlock (DoExpr (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EVar "lowerRowLevels") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "r"))) (DoExpr (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "b"))))) (arm (PCon "TAuth" (PVar "q")) () (EApp (EApp (EApp (EVar "lowerAuthLevels") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "q"))) (arm (PCon "TEff" (PVar "r")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "lowerRowLevels") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "r"))) (DoExpr (ELit LUnit)))) (arm (PCon "TQual" (PVar "a") (PVar "q")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "lowerAuthLevels") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "q"))) (DoExpr (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "a")))))))
(DTypeSig true "escapedVariables" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "escapedVariables" ((PVar "mctx") (PVar "vars")) (EBlock (DoLet false false (PVar "outer") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (DoExpr (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EApp (EVar "variableEscaped") (EVar "outer")) (EApp (EVar "snd") (EVar "p"))))) (EVar "vars"))))))
(DTypeSig false "variableEscaped" (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "variableEscaped" ((PVar "outer") (PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TVar" (PVar "cell")) () (EBinOp "<=" (EApp (EVar "tyvarLevel") (EVar "cell")) (EVar "outer"))) (arm (PCon "TEff" (PVar "row")) () (EMatch (EApp (EVar "rowFlat") (EVar "row")) (arm (PTuple (PList) (PList (PVar "cell"))) () (EBinOp "<=" (EApp (EVar "effvarLevel") (EVar "cell")) (EVar "outer"))) (arm PWild () (EVar "False")))) (arm (PCon "TAuth" (PVar "q")) () (EMatch (EApp (EVar "authNorm") (EVar "q")) (arm (PCon "AVar" (PVar "cell")) () (EBinOp "<=" (EApp (EVar "authvarLevel") (EVar "cell")) (EVar "outer"))) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig true "freeGenVars" (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "freeGenVars" ((PVar "lvl") (PVar "t0")) (ELetGroup ((lgb "before" (clause ((PVar "t") (PVar "later")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EIf (EBinOp ">" (EApp (EVar "tyvarLevel") (EVar "cell")) (EVar "lvl")) (EBinOp "::" (EApp (EVar "tyvarId") (EVar "cell")) (EVar "later")) (EVar "later"))) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EApp (EApp (EVar "before") (EVar "a")) (EApp (EApp (EVar "before") (EVar "b")) (EVar "later")))) (arm (PCon "TFun" (PVar "a") PWild (PVar "b")) () (EApp (EApp (EVar "before") (EVar "a")) (EApp (EApp (EVar "before") (EVar "b")) (EVar "later")))) (arm (PCon "TQual" (PVar "a") PWild) () (EApp (EApp (EVar "before") (EVar "a")) (EVar "later"))) (arm (POr (PCon "TCon" PWild PWild) (PCon "TRigid" PWild) (PCon "TEff" PWild) (PCon "TAuth" PWild)) () (EVar "later")))))) (EApp (EApp (EVar "before") (EVar "t0")) (EListLit))))
(DTypeSig true "instantiate" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Scheme") (TyCon "Mono"))))
(DFunDef false "instantiate" ((PVar "mctx") (PCon "Forall" (PVar "ids") (PVar "evars") (PVar "avars") (PVar "residual") PWild (PVar "t"))) (EApp (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "freshSubst") (EVar "mctx")) (EVar "ids"))) (EApp (EApp (EVar "freshEffSubst") (EVar "mctx")) (EVar "evars"))) (EApp (EApp (EApp (EApp (EApp (EVar "freshAuthSubstFor") (EVar "mctx")) (EVar "avars")) (EVar "residual")) (EVar "t")) (EVar "pureRow"))) (EVar "t")))
(DTypeSig true "freshAuthSubstOpening" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Mono") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority"))) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))))))))
(DFunDef false "freshAuthSubstOpening" ((PVar "_mctx") (PList) PWild) (ETuple (EListLit) (EListLit)))
(DFunDef false "freshAuthSubstOpening" ((PVar "mctx") (PVar "ids") (PVar "body")) (EApp (EApp (EApp (EVar "freshAuthSubstOpeningIn") (EVar "mctx")) (EVar "ids")) (EApp (EApp (EVar "authCellsIn") (EVar "body")) (EVar "Map.empty"))))
(DTypeSig true "freshAuthSubstOpeningIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority"))) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))))))))
(DFunDef false "freshAuthSubstOpeningIn" ((PVar "_mctx") (PList) PWild) (ETuple (EListLit) (EListLit)))
(DFunDef false "freshAuthSubstOpeningIn" ((PVar "mctx") (PVar "ids") (PVar "cells")) (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EVar "map") (ELam ((PVar "id")) (EBlock (DoLet false false (PVar "cell") (EApp (EApp (EApp (EVar "freshInferenceAuthvar") (EVar "mctx")) (EVar "id")) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "cells")))) (DoExpr (ETuple (EVar "id") (EVar "cell") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "ctorExistentialsRef") "value"))))))) (EVar "ids"))) (DoLet false false (PVar "opened") (EApp (EApp (EVar "flatMap") (ELam ((PTuple PWild (PVar "cell") (PVar "isOpen"))) (EIf (EVar "isOpen") (EListLit (EVar "cell")) (EListLit)))) (EVar "pairs"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "cell")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "authvarId") (EVar "cell"))) (ELit LUnit)) (EVar "m")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef") "value")) (EVar "opened")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedAuthvarsRef")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "cell")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "authvarId") (EVar "cell"))) (ELit LUnit)) (EVar "m")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedAuthvarsRef") "value")) (EVar "opened")))) (DoExpr (ETuple (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "id") (PVar "cell") PWild)) (ETuple (EVar "id") (EApp (EVar "AVar") (EVar "cell"))))) (EVar "pairs")) (EVar "opened")))))
(DTypeSig true "freshSubst" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))))
(DFunDef false "freshSubst" ((PVar "_mctx") (PList)) (EListLit))
(DFunDef false "freshSubst" ((PVar "mctx") (PCons (PVar "id") (PVar "rest"))) (EBlock (DoLet false false (PVar "v") (EIf (EApp (EApp (EVar "isPoisoned") (EVar "mctx")) (EVar "id")) (EApp (EVar "refusedVar") (EVar "mctx")) (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit)))) (DoExpr (EBinOp "::" (ETuple (EVar "id") (EVar "v")) (EApp (EApp (EVar "freshSubst") (EVar "mctx")) (EVar "rest"))))))
(DTypeSig true "ambiguousImportTyvarId" (TyCon "Int"))
(DFunDef false "ambiguousImportTyvarId" () (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))))
(DTypeSig true "refusedTvMap" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))))
(DFunDef false "refusedTvMap" ((PVar "mctx") (PVar "names")) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "refusedVar") (EVar "mctx"))))) (EVar "names")))
(DTypeSig true "refusedVar" (TyFun (TyCon "ModuleCtx") (TyCon "Mono")))
(DFunDef false "refusedVar" ((PVar "mctx")) (EBlock (DoLet false false (PVar "id") (EBinOp "-" (EBinOp "-" (EVar "ambiguousImportTyvarId") (ELit (LInt 1))) (EApp (EApp (EVar "newTyvarId") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit)))) (DoLet false false (PVar "v") (EApp (EVar "TVar") (EApp (EVar "Ref") (EApp (EApp (EVar "Unbound") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value"))))) (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EVar "mctx")) (EVar "v")) (EVar "v"))) (DoExpr (EVar "v"))))
(DTypeSig true "freshEffSubst" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar")))))))
(DFunDef false "freshEffSubst" ((PVar "_mctx") (PList)) (EListLit))
(DFunDef false "freshEffSubst" ((PVar "mctx") (PCons (PVar "id") (PVar "rest"))) (EBlock (DoLet false false (PVar "cell") (EApp (EApp (EVar "freshInferenceEffvar") (EVar "mctx")) (ELit LUnit))) (DoExpr (EBinOp "::" (ETuple (EVar "id") (EVar "cell")) (EApp (EApp (EVar "freshEffSubst") (EVar "mctx")) (EVar "rest"))))))
(DTypeSig true "freshRecordRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar")))))))
(DFunDef false "freshRecordRows" ((PVar "mctx") (PVar "result")) (EApp (EApp (EVar "freshEffSubst") (EVar "mctx")) (EApp (EVar "IdMap.keys") (EApp (EApp (EVar "effectRoots") (EVar "result")) (EVar "Map.empty")))))
(DTypeSig false "freshAuthSubstFor" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "AuthResidual")) (TyFun (TyCon "Mono") (TyFun (TyCon "EffRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority")))))))))
(DFunDef false "freshAuthSubstFor" ((PVar "_mctx") (PList) PWild PWild PWild) (EListLit))
(DFunDef false "freshAuthSubstFor" ((PVar "mctx") (PVar "ids") (PVar "residual") (PVar "body") (PVar "force")) (EBlock (DoLet false false (PVar "related") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "residual") (EApp (EVar "flatMap") (ELam ((PVar "r")) (EBinOp "++" (EApp (EVar "authVars") (EFieldAccess (EVar "r") "arLower")) (EApp (EVar "authVars") (EFieldAccess (EVar "r") "arUpper")))))) (EApp (EVar "map") (ELam ((PVar "cell")) (ETuple (EApp (EVar "authvarId") (EVar "cell")) (EVar "cell"))))) (EVar "Map.fromList"))) (DoLet false false (PVar "cells") (EApp (EApp (EVar "authCellsIn") (EVar "body")) (EApp (EApp (EVar "authRowCells") (EVar "force")) (EVar "related")))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "id")) (ETuple (EVar "id") (EApp (EVar "AVar") (EApp (EApp (EApp (EVar "freshInferenceAuthvar") (EVar "mctx")) (EVar "id")) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "cells"))))))) (EVar "ids")))))
(DTypeSig true "freshInferenceAuthvar" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyApp (TyCon "Ref") (TyCon "Authvar"))))))
(DFunDef false "freshInferenceAuthvar" ((PVar "mctx") PWild (PCon "Some" (PVar "source"))) (EApp (EApp (EApp (EApp (EVar "freshAuthvarRanged") (EVar "mctx")) (EApp (EVar "authvarDomain") (EVar "source"))) (EApp (EVar "authvarIsPattern") (EVar "source"))) (EApp (EApp (EVar "map") (EVar "withoutBound")) (EApp (EVar "authvarBinder") (EVar "source")))))
(DFunDef false "freshInferenceAuthvar" ((PVar "mctx") (PVar "id") (PCon "None")) (EIf (EBinOp "&&" (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "patternAuthIdsRef") "value")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "ctorExistentialsRef") "value")))) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the pattern-ranging authority variable #")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "id")))) (ELit (LString " has no cell in the scheme that quantifies it, so its range would be lost at instantiation")))) (EApp (EApp (EApp (EVar "freshAuthvar") (EVar "mctx")) (EVar "PUnit")) (EVar "None"))))
(DTypeSig false "freeAuthvars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "freeAuthvars" ((PVar "mctx") (PVar "t")) (EApp (EApp (EVar "generalizableAuthvars") (EVar "mctx")) (EApp (EVar "IdMap.values") (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EVar "Map.empty")))))
(DTypeSig false "rowFreeAuthvars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffRow") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "rowFreeAuthvars" ((PVar "mctx") (PVar "row")) (EApp (EApp (EVar "generalizableAuthvars") (EVar "mctx")) (EApp (EVar "IdMap.values") (EApp (EApp (EVar "authRowCells") (EVar "row")) (EVar "Map.empty")))))
(DTypeSig false "generalizableAuthvars" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "generalizableAuthvars" ((PVar "mctx") (PVar "cells")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "cell")) (EIf (EBinOp ">" (EApp (EVar "authvarLevel") (EVar "cell")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EListLit (EApp (EVar "authvarId") (EVar "cell"))) (EListLit)))) (EVar "cells")))
(DTypeSig false "defaultSourcelessAuthorities" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "EffRow") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "defaultSourcelessAuthorities" ((PVar "mctx") (PVar "declared") (PVar "force") (PVar "t")) (EBlock (DoLet false false (PVar "sources") (EApp (EApp (EVar "qualifierAuthIds") (EVar "t")) (EVar "declared"))) (DoLet false false (PVar "candidates") (EApp (EVar "IdMap.values") (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EApp (EApp (EVar "authRowCells") (EVar "force")) (EVar "Map.empty"))))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "cell")) (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "authvarLevel") (EVar "cell")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "sources")))) (EApp (EApp (EVar "linkAuthvar") (EVar "cell")) (EApp (EVar "authTop") (EApp (EVar "authvarDomain") (EVar "cell")))) (ELit LUnit)))) (ELit LUnit)) (EVar "candidates")))))
(DTypeSig true "lowerAuthLevels" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "lowerAuthLevels" (PWild PWild (PCon "AConst" PWild)) (ELit LUnit))
(DFunDef false "lowerAuthLevels" ((PVar "mctx") (PVar "level") (PVar "q")) (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") (PVar "lvl") (PVar "top") (PVar "pat") (PVar "name")) () (EIf (EBinOp ">" (EVar "lvl") (EVar "level")) (EBlock (DoLet false false (PVar "lowered") (EApp (EApp (EApp (EApp (EApp (EVar "loweredLevel") (EVar "mctx")) (EVar "id")) (EApp (EVar "authvarName") (EVar "cell"))) (EVar "lvl")) (EVar "level"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EApp (EApp (EApp (EVar "AUnbound") (EVar "id")) (EVar "lowered")) (EVar "top")) (EVar "pat")) (EVar "name"))))) (ELit LUnit))) (arm (PCon "ALink" PWild PWild PWild PWild) () (ELit LUnit))))) (ELit LUnit)) (EApp (EVar "authVars") (EVar "q"))))
(DTypeSig true "freshTvMap" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))))
(DFunDef false "freshTvMap" ((PVar "_mctx") (PList)) (EListLit))
(DFunDef false "freshTvMap" ((PVar "mctx") (PCons (PVar "n") (PVar "rest"))) (EBinOp "::" (ETuple (EVar "n") (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit))) (EApp (EApp (EVar "freshTvMap") (EVar "mctx")) (EVar "rest"))))
(DTypeSig true "freshEffMap" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Effvar")))))))
(DFunDef false "freshEffMap" ((PVar "_mctx") (PList)) (EListLit))
(DFunDef false "freshEffMap" ((PVar "mctx") (PCons (PVar "n") (PVar "rest"))) (EBinOp "::" (ETuple (EVar "n") (EApp (EApp (EVar "freshEffvar") (EVar "mctx")) (ELit LUnit))) (EApp (EApp (EVar "freshEffMap") (EVar "mctx")) (EVar "rest"))))
(DTypeSig true "freshAuthBinderRanged" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyTuple (TyCon "String") (TyCon "Param")) (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Authvar")))))))
(DFunDef false "freshAuthBinderRanged" ((PVar "mctx") (PVar "pat") (PTuple (PVar "n") (PVar "top"))) (ETuple (EVar "n") (EApp (EApp (EApp (EApp (EVar "freshAuthvarRanged") (EVar "mctx")) (EVar "top")) (EVar "pat")) (EApp (EVar "Some") (EApp (EVar "plainBinder") (EVar "n"))))))
(DTypeSig true "withWrittenDomain" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "EffAtomTy")))) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Authvar"))))))
(DFunDef false "withWrittenDomain" ((PVar "written") (PTuple (PVar "n") (PVar "cell"))) (EBlock (DoLet false false (PVar "domain") (EApp (EVar "binderDomainSurface") (EApp (EApp (EVar "optionOr") (EVar "None")) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "written"))))) (DoExpr (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") (PVar "level") (PVar "top") (PVar "pat") PWild) () (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EApp (EApp (EApp (EVar "AUnbound") (EVar "id")) (EVar "level")) (EVar "top")) (EVar "pat")) (EApp (EVar "Some") (ERecordCreate "AuthBinder" ((fa "abName" (EVar "n")) (fa "abDomain" (EVar "domain")) (fa "abBound" (EVar "None")))))))) (arm (PCon "ALink" PWild PWild PWild PWild) () (ELit LUnit)))) (DoExpr (ETuple (EVar "n") (EVar "cell")))))
(DTypeSig true "namedArgDomains" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "EffAtomTy"))))))
(DFunDef false "namedArgDomains" ((PCon "TyFun" (PCon "TyNamed" (PVar "n") PWild (PVar "d")) (PVar "b"))) (EBinOp "::" (ETuple (EVar "n") (EVar "d")) (EApp (EVar "namedArgDomains") (EVar "b"))))
(DFunDef false "namedArgDomains" ((PCon "TyFun" PWild (PVar "b"))) (EApp (EVar "namedArgDomains") (EVar "b")))
(DFunDef false "namedArgDomains" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "namedArgDomains") (EVar "t")))
(DFunDef false "namedArgDomains" (PWild) (EListLit))
(DTypeSig true "freshAuthvar" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Param") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Ref") (TyCon "Authvar"))))))
(DFunDef false "freshAuthvar" ((PVar "mctx") (PVar "top") (PVar "name")) (EApp (EApp (EApp (EApp (EVar "freshAuthvarRanged") (EVar "mctx")) (EVar "top")) (EVar "False")) (EApp (EApp (EVar "map") (EVar "plainBinder")) (EVar "name"))))
(DTypeSig true "freshAuthvarRanged" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Param") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "AuthBinder")) (TyApp (TyCon "Ref") (TyCon "Authvar")))))))
(DFunDef false "freshAuthvarRanged" ((PVar "mctx") (PVar "top") (PVar "pat") (PVar "binder")) (EBlock (DoLet false false (PVar "id") (EApp (EApp (EVar "newEffvarId") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (DoExpr (EIf (EVar "pat") (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "patternAuthIdsRef")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (ELit LUnit)) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "patternAuthIdsRef") "value"))) (ELit LUnit))) (DoExpr (EApp (EVar "Ref") (EApp (EApp (EApp (EApp (EApp (EVar "AUnbound") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "top")) (EVar "pat")) (EVar "binder"))))))
(DTypeSig true "authSlotNamesIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyVar "a")))) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "authSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "TyApp" (PVar "a") (PVar "b"))) (EMatch (EApp (EVar "tyAppSpine") (EApp (EApp (EVar "TyApp") (EVar "a")) (EVar "b"))) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EMatch (EApp (EApp (EApp (EVar "appliedKinds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (EVar "args")) (arm (PCon "Some" (PVar "kinds")) () (EBinOp "++" (EApp (EApp (EVar "readSlots") (EVar "kinds")) (EVar "args")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots"))) (EVar "args")))) (arm PWild () (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "b")))))) (arm (PTuple (PCon "TyVar" (PVar "h")) (PVar "args")) () (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "h")) (EVar "scope")) (arm (PCon "Some" (PVar "kinds")) () (EBinOp "++" (EApp (EApp (EVar "readSlots") (EVar "kinds")) (EVar "args")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots"))) (EVar "args")))) (arm (PCon "None") () (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "b")))))) (arm PWild () (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "b"))))))
(DFunDef false "authSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "b"))))
(DFunDef false "authSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots"))) (EVar "ts")))
(DFunDef false "authSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "t")))
(DFunDef false "authSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "t")))
(DFunDef false "authSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "t")))
(DFunDef false "authSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "t")))
(DFunDef false "authSlotNamesIn" ((PVar "_mctx") PWild PWild (POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig true "atomBindersIn" (TyFun (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "List") (TyVar "a"))) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "atomBindersIn" (PWild (PCon "TyVar" PWild)) (EListLit))
(DFunDef false "atomBindersIn" (PWild (PRec "TyCon" ((rf "tyConName" PWild)) false)) (EListLit))
(DFunDef false "atomBindersIn" ((PVar "readAtom") (PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "atomBindersIn") (EVar "readAtom")) (EVar "a")) (EApp (EApp (EVar "atomBindersIn") (EVar "readAtom")) (EVar "b"))))
(DFunDef false "atomBindersIn" ((PVar "readAtom") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "atomBindersIn") (EVar "readAtom")) (EVar "a")) (EApp (EApp (EVar "atomBindersIn") (EVar "readAtom")) (EVar "b"))))
(DFunDef false "atomBindersIn" ((PVar "readAtom") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "atomBindersIn") (EVar "readAtom"))) (EVar "ts")))
(DFunDef false "atomBindersIn" ((PVar "readAtom") (PCon "TyEffect" (PVar "atoms") PWild (PVar "t"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "readAtom")) (EVar "atoms")) (EApp (EApp (EVar "atomBindersIn") (EVar "readAtom")) (EVar "t"))))
(DFunDef false "atomBindersIn" ((PVar "readAtom") (PCon "TyRow" (PVar "atoms") PWild PWild)) (EApp (EApp (EVar "flatMap") (EVar "readAtom")) (EVar "atoms")))
(DFunDef false "atomBindersIn" (PWild (PCon "TyAuth" PWild PWild)) (EListLit))
(DFunDef false "atomBindersIn" ((PVar "readAtom") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "atomBindersIn") (EVar "readAtom")) (EVar "t")))
(DFunDef false "atomBindersIn" ((PVar "readAtom") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EVar "atomBindersIn") (EVar "readAtom")) (EVar "t")))
(DFunDef false "atomBindersIn" ((PVar "readAtom") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EVar "atomBindersIn") (EVar "readAtom")) (EVar "t")))
(DTypeSig false "defaultDeferredPatLitsIn" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "defaultDeferredPatLitsIn" ((PVar "dyn") (PVar "lvl") (PVar "t")) (EMatch (EApp (EVar "openPatLits") (EFieldAccess (EVar "dyn") "dcModule")) (arm (PList) () (ELit LUnit)) (arm (PVar "lits") () (EApp (EApp (EApp (EVar "defaultPatLitVarsIn") (EVar "dyn")) (EApp (EApp (EVar "freeGenVars") (EVar "lvl")) (EVar "t"))) (EVar "lits")))))
(DTypeSig false "openPatLits" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "List") (TyCon "Mono"))))
(DFunDef false "openPatLits" ((PVar "mctx")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "patLitOpen") "value") (arm (PList) () (EListLit)) (arm (PVar "lits") () (EBlock (DoLet false false (PVar "open") (EApp (EApp (EVar "filterList") (EVar "isBareTyvarMono")) (EVar "lits"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "patLitOpen")) (EVar "open"))) (DoExpr (EVar "open"))))))
(DTypeSig true "settlePatLitsDeclared" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))
(DFunDef false "settlePatLitsDeclared" ((PVar "dyn") (PVar "declared")) (EMatch (EApp (EVar "openPatLits") (EFieldAccess (EVar "dyn") "dcModule")) (arm (PList) () (ELit LUnit)) (arm (PVar "lits") () (EApp (EApp (EApp (EVar "defaultPatLitVarsIn") (EVar "dyn")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "declared"))) (EVar "lits")))))
(DTypeSig true "settlePatLitsSince" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))
(DFunDef false "settlePatLitsSince" ((PVar "dyn") (PVar "before") (PVar "declared")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "patLitDeferred") "value") (arm (PList) () (ELit LUnit)) (arm (PVar "deferred") () (EApp (EApp (EApp (EVar "defaultPatLitVarsIn") (EVar "dyn")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "declared"))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "a") PWild PWild)) (EVar "a"))) (EApp (EApp (EVar "take") (EBinOp "-" (EApp (EVar "listLen") (EVar "deferred")) (EVar "before"))) (EVar "deferred")))))))
(DTypeSig false "defaultPatLitVarsIn" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))
(DFunDef false "defaultPatLitVarsIn" ((PVar "dyn") (PVar "quantified") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "a") (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EVar "normalize") (EVar "a")) (arm (PCon "TVar" (PVar "cell")) () (EIf (EApp (EApp (EVar "containsI") (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "quantified")) (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EApp (EVar "tconBuiltin") (ELit (LString "Int")))) (EVar "a")) (ELit LUnit))) (arm PWild () (ELit LUnit)))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "settleFieldReads" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyCon "Unit"))))
(DFunDef false "settleFieldReads" ((PVar "mctx") (PVar "final")) (EApp (EApp (EVar "settleFieldReadsWhere") (EVar "mctx")) (ELam ((PVar "read")) (EBinOp "||" (EApp (EVar "heldReceiverKnown") (EVar "read")) (EVar "final")))))
(DTypeSig true "settleReadyReads" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "settleReadyReads" ((PVar "mctx")) (EBlock (DoLet false false (PVar "reached") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EVar "settleFieldReadsWhere") (EVar "mctx")) (ELam ((PVar "read")) (EMatch (EVar "read") (arm (PCon "HeldFieldRead" (PVar "receiver") (PVar "through") PWild PWild) ((GBool (EApp (EVar "heldReceiverKnown") (EVar "read")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "reached")) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EBinOp "::" (EVar "receiver") (EVar "through"))) (EFieldAccess (EVar "reached") "value")))) (DoExpr (EVar "True")))) (arm PWild () (EVar "False")))))) (DoExpr (EFieldAccess (EVar "reached") "value"))))
(DTypeSig false "settleFieldReadsWhere" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "HeldFieldRead") (TyCon "Bool")) (TyCon "Unit"))))
(DFunDef false "settleFieldReadsWhere" ((PVar "mctx") (PVar "due")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldReadsHeld") "value") (arm (PList) () (ELit LUnit)) (arm (PVar "held") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldReadsHeld")) (EListLit))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "settleFieldReadsGo") (EVar "due")) (EApp (EVar "reverseL") (EVar "held")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldReadsHeld")) (EBinOp "++" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldReadsHeld") "value") (EApp (EVar "reverseL") (EVar "kept")))))))))
(DTypeSig false "settleFieldReadsGo" (TyFun (TyFun (TyCon "HeldFieldRead") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "HeldFieldRead")) (TyApp (TyCon "List") (TyCon "HeldFieldRead")))))
(DFunDef false "settleFieldReadsGo" (PWild (PList)) (EListLit))
(DFunDef false "settleFieldReadsGo" ((PVar "due") (PCons (PVar "read") (PVar "rest"))) (EIf (EApp (EVar "due") (EVar "read")) (EBlock (DoExpr (EApp (EVar "settleHeldFieldRead") (EVar "read"))) (DoExpr (EApp (EApp (EVar "settleFieldReadsGo") (EVar "due")) (EVar "rest")))) (EBinOp "::" (EVar "read") (EApp (EApp (EVar "settleFieldReadsGo") (EVar "due")) (EVar "rest")))))
(DTypeSig false "heldReceiverKnown" (TyFun (TyCon "HeldFieldRead") (TyCon "Bool")))
(DFunDef false "heldReceiverKnown" ((PCon "HeldFieldRead" (PVar "receiver") PWild PWild PWild)) (EMatch (EApp (EVar "normalize") (EVar "receiver")) (arm (PCon "TVar" PWild) () (EVar "False")) (arm PWild () (EVar "True"))))
(DTypeSig false "settleHeldFieldRead" (TyFun (TyCon "HeldFieldRead") (TyCon "Unit")))
(DFunDef false "settleHeldFieldRead" ((PCon "HeldFieldRead" PWild PWild PWild (PVar "settle"))) (EApp (EVar "settle") (ELit LUnit)))
(DTypeSig false "refReadClosing" (TyFun (TyCon "Int") (TyFun (TyCon "HeldFieldRead") (TyCon "Bool"))))
(DFunDef false "refReadClosing" ((PVar "level") (PCon "HeldFieldRead" (PVar "receiver") PWild (PVar "isValue") PWild)) (EBinOp "&&" (EVar "isValue") (EApp (EApp (EVar "varDeeperThan") (EVar "level")) (EVar "receiver"))))
(DTypeSig false "varDeeperThan" (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "varDeeperThan" ((PVar "level") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Unbound" PWild (PVar "lvl")) () (EBinOp ">" (EVar "lvl") (EVar "level"))) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "keepFieldReadsMonomorphic" (TyFun (TyCon "ModuleCtx") (TyCon "Unit")))
(DFunDef false "keepFieldReadsMonomorphic" ((PVar "mctx")) (EApp (EApp (EVar "each") (EApp (EVar "lowerHeldFieldRead") (EVar "mctx"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldReadsHeld") "value")))
(DTypeSig false "lowerHeldFieldRead" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeldFieldRead") (TyCon "Unit"))))
(DFunDef false "lowerHeldFieldRead" ((PVar "mctx") (PCon "HeldFieldRead" (PVar "receiver") (PVar "through") PWild PWild)) (EBlock (DoExpr (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "receiver"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "lowerToCurrent") (EVar "mctx"))) (EVar "through")))))
(DTypeSig false "keepIndexDiscardsMonomorphic" (TyFun (TyCon "ModuleCtx") (TyCon "Unit")))
(DFunDef false "keepIndexDiscardsMonomorphic" ((PVar "mctx")) (EIf (EBinOp ">" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 0))) (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "container") PWild PWild)) (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "container")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "indexDiscardsHeld") "value")) (ELit LUnit)))
(DTypeSig true "unifyAll" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))
(DFunDef false "unifyAll" ((PVar "dyn") (PVar "t") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "x") (PVar "xs"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "t")) (EVar "x"))) (DoExpr (EApp (EVar "go") (EVar "xs"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "qualConstraintDecl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "CDeclared")))))
(DFunDef false "qualConstraintDecl" ((PVar "mctx") (PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "qualConstraintKey") (EVar "mctx")) (EVar "name"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "src") (PVar "origin")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "qualPredicateSlots") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "src")) (EVar "origin"))) (ELam ((PVar "slots")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "qualDeclOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "src")) (EVar "origin")) (EVar "slots"))))))))))
(DTypeSig true "qualPredicateSlots" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))))
(DFunDef false "qualPredicateSlots" ((PVar "gctx") (PVar "src") (PVar "origin")) (EMatch (EApp (EApp (EApp (EVar "lookupQualPayload") (EVar "src")) (EVar "origin")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunPredicateSlotsQualRef") "value")) (arm (PCon "Some" (PVar "slots")) () (EApp (EVar "Some") (EVar "slots"))) (arm (PCon "None") () (EIf (EBinOp "&&" (EBinOp "==" (EVar "src") (EVar "preludeModuleId")) (EApp (EApp (EVar "isPreludeDictName") (EVar "gctx")) (EVar "origin"))) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the prelude function '")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString "' has a constrained signature and no recorded constraint row, so a call to it would lose its dictionary")))) (EVar "None")))))
(DTypeSig false "isPreludeDictName" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isPreludeDictName" ((PVar "gctx") (PVar "n")) (EMatch (EFieldAccess (EFieldAccess (EVar "gctx") "markSetsRef") "value") (arm (PCon "Some" (PVar "ms")) () (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "ms") "msPreludeDictNames"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "qualDeclOf" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyCon "CDeclared"))))))
(DFunDef false "qualDeclOf" ((PVar "gctx") (PVar "src") (PVar "origin") (PVar "stored")) (EBlock (DoLet false false (PVar "slots") (EApp (EVar "predicateSlotCSlots") (EVar "stored"))) (DoExpr (ERecordCreate "CDeclared" ((fa "cdSlots" (EVar "slots")) (fa "cdPrefix" (EApp (EApp (EVar "clampPrefix") (EVar "slots")) (EApp (EApp (EApp (EVar "lookupQualPayload") (EVar "src")) (EVar "origin")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunConstraintDeclaredQualRef") "value")))) (fa "cdArgs" (EApp (EVar "predicateSlotArgs") (EVar "stored"))))))))
(DTypeSig true "qualConstraintKey" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "qualConstraintKey" ((PVar "mctx") (PVar "name")) (EApp (EApp (EVar "map") (ELam ((PVar "src")) (ETuple (EVar "src") (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentImportOriginsRef") "value")))))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentImportDefinersRef") "value"))))
(DTypeSig true "lookupQualPayload" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "QualTable") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "lookupQualPayload" ((PVar "src") (PVar "name") (PVar "t")) (EApp (EVar "head") (EApp (EApp (EApp (EVar "qualRowsAt") (EVar "src")) (EVar "name")) (EVar "t"))))
(DTypeSig true "clampPrefix" (TyFun (TyApp (TyCon "List") (TyCon "CSlot")) (TyFun (TyApp (TyCon "Option") (TyCon "CDeclaredPrefix")) (TyCon "CDeclaredPrefix"))))
(DFunDef false "clampPrefix" (PWild (PCon "None")) (EVar "CDPUnknown"))
(DFunDef false "clampPrefix" (PWild (PCon "Some" (PCon "CDPUnknown"))) (EVar "CDPUnknown"))
(DFunDef false "clampPrefix" ((PVar "slots") (PCon "Some" (PCon "CDPLen" (PVar "k")))) (EApp (EVar "CDPLen") (EApp (EApp (EVar "minI") (EVar "k")) (EApp (EVar "listLen") (EVar "slots")))))
(DTypeSig true "instantiateTracked" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Scheme") (TyTuple (TyCon "Mono") (TyCon "MethodInstantiationSubst")))))
(DFunDef false "instantiateTracked" ((PVar "mctx") (PVar "scheme")) (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EVar "instantiateMethodTracked") (EVar "mctx")) (EVar "scheme"))) (DoExpr (ETuple (EFieldAccess (EVar "inst") "mtiBody") (EFieldAccess (EVar "inst") "mtiSubstitution")))))
(DTypeSig true "instantiateMethodTracked" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Scheme") (TyCon "MethodTrackedInstantiation"))))
(DFunDef false "instantiateMethodTracked" ((PVar "mctx") (PCon "Forall" (PVar "ids") (PVar "evars") (PVar "avars") (PVar "residual") (PVar "force") (PVar "body"))) (EBlock (DoLet false false (PVar "typeSubst") (EApp (EApp (EVar "freshSubst") (EVar "mctx")) (EVar "ids"))) (DoLet false false (PVar "effectSubst") (EApp (EApp (EVar "freshEffSubst") (EVar "mctx")) (EVar "evars"))) (DoLet false false (PVar "authSubst") (EApp (EApp (EApp (EApp (EApp (EVar "freshAuthSubstFor") (EVar "mctx")) (EVar "avars")) (EVar "residual")) (EVar "body")) (EVar "force"))) (DoExpr (ERecordCreate "MethodTrackedInstantiation" ((fa "mtiBody" (EApp (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "typeSubst")) (EVar "effectSubst")) (EVar "authSubst")) (EVar "body"))) (fa "mtiForce" (EApp (EApp (EApp (EApp (EVar "substRow") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "effectSubst")) (EVar "authSubst")) (EVar "force"))) (fa "mtiResidual" (EApp (EApp (EVar "map") (ELam ((PVar "r")) (ERecordCreate "AuthResidual" ((fa "arLower" (EApp (EApp (EVar "substAuth") (EVar "authSubst")) (EFieldAccess (EVar "r") "arLower"))) (fa "arUpper" (EApp (EApp (EVar "substAuth") (EVar "authSubst")) (EFieldAccess (EVar "r") "arUpper"))) (fa "arExact" (EFieldAccess (EVar "r") "arExact")))))) (EVar "residual"))) (fa "mtiSubstitution" (ERecordCreate "MethodInstantiationSubst" ((fa "misTypeSubst" (EVar "typeSubst")) (fa "misEffectSubst" (EVar "effectSubst")) (fa "misAuthSubst" (EVar "authSubst"))))))))))
(DTypeSig true "forceInstantiation" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "MethodTrackedInstantiation") (TyCon "Mono")))))
(DFunDef false "forceInstantiation" ((PVar "mctx") (PVar "name") (PVar "inst")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "performEffect") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "curEffect")) (EFieldAccess (EVar "inst") "mtiForce"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "r")) (EApp (EApp (EApp (EApp (EApp (EVar "wantAuthorityFrom") (EVar "mctx")) (EApp (EVar "Some") (EVar "name"))) (EFieldAccess (EVar "r") "arExact")) (EFieldAccess (EVar "r") "arLower")) (EFieldAccess (EVar "r") "arUpper")))) (ELit LUnit)) (EFieldAccess (EVar "inst") "mtiResidual"))) (DoExpr (EFieldAccess (EVar "inst") "mtiBody"))))
(DTypeSig true "instantiateValueTracked" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyCon "MethodTrackedInstantiation")))))
(DFunDef false "instantiateValueTracked" ((PVar "mctx") (PVar "name") (PVar "scheme")) (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EVar "instantiateMethodTracked") (EVar "mctx")) (EVar "scheme"))) (DoLet false false PWild (EApp (EApp (EApp (EVar "forceInstantiation") (EVar "mctx")) (EVar "name")) (EVar "inst"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "grants") "gsLastInst")) (EApp (EVar "Some") (ETuple (EVar "scheme") (EFieldAccess (EFieldAccess (EVar "inst") "mtiSubstitution") "misAuthSubst") (EFieldAccess (EFieldAccess (EVar "inst") "mtiSubstitution") "misEffectSubst"))))) (DoExpr (EVar "inst"))))
(DTypeSig true "zipSlotVecs" (TyFun (TyApp (TyCon "List") (TyCon "CSlot")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "zipSlotVecs" ((PList) PWild) (EListLit))
(DFunDef false "zipSlotVecs" ((PCons (PVar "s") (PVar "rest")) (PList)) (EBinOp "::" (ETuple (EVar "s") (EListLit)) (EApp (EApp (EVar "zipSlotVecs") (EVar "rest")) (EListLit))))
(DFunDef false "zipSlotVecs" ((PCons (PVar "s") (PVar "rest")) (PCons (PVar "v") (PVar "vs"))) (EBinOp "::" (ETuple (EVar "s") (EVar "v")) (EApp (EApp (EVar "zipSlotVecs") (EVar "rest")) (EVar "vs"))))
(DTypeSig true "noteNumlitCtx" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "JoinContext") (TyCon "Unit"))))))
(DFunDef false "noteNumlitCtx" ((PVar "mctx") (PVar "a") (PVar "b") (PVar "kind")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "tagNumlitCtxIf") (EVar "mctx")) (EVar "a")) (EVar "b")) (EVar "kind"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "tagNumlitCtxIf") (EVar "mctx")) (EVar "b")) (EVar "a")) (EVar "kind")))))
(DTypeSig false "tagNumlitCtxIf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "JoinContext") (TyCon "Unit"))))))
(DFunDef false "tagNumlitCtxIf" ((PVar "mctx") (PVar "v") (PVar "other") (PVar "kind")) (EIf (EApp (EVar "hasHeadTycon") (EVar "other")) (EApp (EApp (EApp (EVar "tagAllLitLocs") (EVar "mctx")) (EVar "v")) (EVar "kind")) (EIf (EVar "otherwise") (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "tagAllLitLocs" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "JoinContext") (TyCon "Unit")))))
(DFunDef false "tagAllLitLocs" ((PVar "mctx") (PVar "v") (PVar "kind")) (EMatch (EApp (EApp (EVar "IdMap.get") (EApp (EVar "rootIdOf") (EVar "v"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitOpen") "value")) (arm (PCon "Some" (PVar "lits")) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitCtxTags")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "tags") (PVar "l")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "locSpanKey") (EVar "l"))) (EVar "kind")) (EVar "tags")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitCtxTags") "value")) (EApp (EVar "litLocList") (EVar "lits"))))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig true "calleeArrow" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyTuple (TyCon "Mono") (TyCon "EffRow") (TyCon "Mono")))))
(DFunDef false "calleeArrow" ((PVar "dyn") (PVar "ft")) (EMatch (EApp (EVar "normalize") (EVar "ft")) (arm (PCon "TFun" (PVar "dom") (PVar "row") (PVar "res")) () (ETuple (EVar "dom") (EVar "row") (EVar "res"))) (arm PWild () (EBlock (DoLet false false (PVar "dom") (EApp (EApp (EVar "freshVar") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "row") (EApp (EApp (EVar "openRow") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "res") (EApp (EApp (EVar "freshVar") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "ft")) (EApp (EApp (EApp (EVar "TFun") (EVar "dom")) (EVar "row")) (EVar "res")))) (DoExpr (ETuple (EVar "dom") (EVar "row") (EVar "res")))))))
(DTypeSig true "refStored" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyCon "Mono"))))
(DFunDef false "refStored" ((PVar "dyn") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TApp" (PCon "TCon" (PLit (LString "Ref")) PWild) (PVar "inner")) () (EVar "inner")) (arm PWild () (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "freshVar") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "t")) (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "Ref")))) (EVar "inner")))) (DoExpr (EVar "inner"))))))
(DTypeSig true "instantiateLegacyVarTracked" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Scheme") (TyCon "MethodTrackedInstantiation"))))))
(DFunDef false "instantiateLegacyVarTracked" ((PVar "mctx") (PVar "x") (PVar "id") (PVar "s")) (EMatch (EApp (EApp (EApp (EVar "lookupSchemeObls") (EVar "x")) (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeObligationsRef") "value")) (arm (PCon "Some" (PVar "obs")) () (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EApp (EVar "instantiateValueTracked") (EVar "mctx")) (EVar "x")) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordSchemeCallObligations") (EVar "mctx")) (EVar "id")) (EVar "obs")) (EFieldAccess (EVar "inst") "mtiSubstitution"))) (DoExpr (EVar "inst")))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "declaredCrossModuleObls") (EVar "mctx")) (EVar "x")) (arm (PCon "Some" (PVar "obs")) () (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EApp (EVar "instantiateValueTracked") (EVar "mctx")) (EVar "x")) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordSchemeCallObligations") (EVar "mctx")) (EVar "id")) (EVar "obs")) (EFieldAccess (EVar "inst") "mtiSubstitution"))) (DoExpr (EVar "inst")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "instantiateValueTracked") (EVar "mctx")) (EVar "x")) (EVar "s")))))))
(DTypeSig true "declaredCrossModuleObls" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "VecObl"))))))
(DFunDef false "declaredCrossModuleObls" ((PVar "mctx") (PVar "x")) (EMatch (EApp (EApp (EVar "qualConstraintDecl") (EVar "mctx")) (EVar "x")) (arm (PCon "Some" (PVar "d")) () (EApp (EVar "Some") (EApp (EVar "vecOblsOfSlotVecs") (EApp (EApp (EVar "zipSlotVecs") (EFieldAccess (EVar "d") "cdSlots")) (EFieldAccess (EVar "d") "cdArgs"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "qualSchemeOblsFor") (EVar "mctx")) (EVar "x")) (arm (PCon "Some" (PVar "obs")) () (EApp (EVar "Some") (EVar "obs"))) (arm (PCon "None") () (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "coreSchemeObligationsRef") "value")))))))
(DTypeSig false "qualSchemeOblsFor" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "VecObl"))))))
(DFunDef false "qualSchemeOblsFor" ((PVar "mctx") (PVar "name")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "importedSchemeOblsRef") "value")))
(DTypeSig false "vecOblsOfSlotVecs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono")))) (TyApp (TyCon "List") (TyCon "VecObl"))))
(DFunDef false "vecOblsOfSlotVecs" ((PList)) (EListLit))
(DFunDef false "vecOblsOfSlotVecs" ((PCons (PTuple (PVar "s") (PVar "v")) (PVar "rest"))) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "s") "csIface") "irName") (ELit (LString ""))) (EApp (EVar "vecOblsOfSlotVecs") (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EVar "xmodVecObl") (EVar "s")) (EVar "v")) (EApp (EVar "vecOblsOfSlotVecs") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "xmodVecObl" (TyFun (TyCon "CSlot") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "VecObl"))))
(DFunDef false "xmodVecObl" ((PVar "s") (PVar "v")) (EIf (EBinOp "==" (EFieldAccess (EVar "s") "csId") (ELit (LInt 0))) (ERecordCreate "VecObl" ((fa "voIface" (EFieldAccess (EVar "s") "csIface")) (fa "voIds" (EListLit)) (fa "voArgs" (EVar "v")))) (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "v")) (EApp (EVar "isEmptyL") (EApp (EApp (EVar "flatMap") (EVar "xmodOblArgId")) (EVar "v")))) (ERecordCreate "VecObl" ((fa "voIface" (EFieldAccess (EVar "s") "csIface")) (fa "voIds" (EListLit (EFieldAccess (EVar "s") "csId"))) (fa "voArgs" (EListLit)))) (EIf (EVar "otherwise") (ERecordCreate "VecObl" ((fa "voIface" (EFieldAccess (EVar "s") "csIface")) (fa "voIds" (EApp (EApp (EVar "flatMap") (EVar "xmodOblArgId")) (EVar "v"))) (fa "voArgs" (EVar "v")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "recordSchemeCallObligations" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyFun (TyCon "MethodInstantiationSubst") (TyCon "Unit"))))))
(DFunDef false "recordSchemeCallObligations" ((PVar "mctx") (PVar "originId") (PVar "xs0") (PVar "subst")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "o") (PVar "rest"))) (EMatch (EApp (EApp (EApp (EVar "substVecOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")) (EVar "subst")) (arm (PCon "Some" (PVar "monos")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "recordObl") (EVar "mctx")) (ERecordCreate "Predicate" ((fa "iface" (EFieldAccess (EVar "o") "voIface")) (fa "args" (EVar "monos"))))) (EVar "originId")) (EVar "PSchemeReinst")) (EFieldAccess (EVar "mctx") "mcLoc"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "substVecOblArgs" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "VecObl") (TyFun (TyCon "MethodInstantiationSubst") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "substVecOblArgs" ((PVar "gctx") (PVar "o") (PVar "subst")) (EIf (EApp (EVar "isEmptyL") (EFieldAccess (EVar "o") "voArgs")) (EApp (EApp (EVar "substMonos") (EFieldAccess (EVar "o") "voIds")) (EFieldAccess (EVar "subst") "misTypeSubst")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "substOblArgs") (EVar "gctx")) (EFieldAccess (EVar "o") "voIds")) (EFieldAccess (EVar "o") "voArgs")) (EVar "subst")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "lookupSchemeObls" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "VecObl")))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "lookupSchemeObls" ((PVar "x") (PLit (LInt 0)) (PVar "table")) (EApp (EApp (EVar "lookupSchemeOblsByName") (EVar "x")) (EVar "table")))
(DFunDef false "lookupSchemeObls" ((PVar "x") (PVar "id") (PVar "table0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PTuple (PTuple (PVar "n2") (PVar "i2")) (PVar "v")) (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "i2") (EVar "id")) (EBinOp "==" (EVar "n2") (EVar "x"))) (EApp (EVar "Some") (EVar "v")) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "table0"))))
(DTypeSig false "lookupSchemeOblsByName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "VecObl")))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "VecObl"))))))
(DFunDef false "lookupSchemeOblsByName" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupSchemeOblsByName" ((PVar "x") (PCons (PTuple (PTuple (PVar "n2") PWild) (PVar "v")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "n2") (EVar "x")) (EApp (EVar "Some") (EVar "v")) (EIf (EVar "otherwise") (EApp (EApp (EVar "lookupSchemeOblsByName") (EVar "x")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "unifyInto" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "unifyInto" ((PVar "dyn") (PVar "pos") (PVar "e") (PVar "a")) (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoOrd") (EVar "dyn")) (EVar "False")) (EVar "pos")) (EVar "e")) (EVar "a")))
(DTypeSig true "unifyIntoOrd" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "unifyIntoOrd" ((PVar "dyn") (PVar "valueFirst") (PVar "pos") (PVar "e") (PVar "a")) (EBlock (DoExpr (EIf (EBinOp "||" (EApp (EVar "monoHasPackedArrow") (EVar "e")) (EApp (EVar "monoHasPackedArrow") (EVar "a"))) (EIf (EVar "pos") (EApp (EApp (EApp (EApp (EVar "recordFileValueFlow") (EFieldAccess (EVar "dyn") "dcModule")) (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc")) (EVar "e")) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "recordFileValueFlow") (EFieldAccess (EVar "dyn") "dcModule")) (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc")) (EVar "a")) (EVar "e"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "valueFirst")) (EVar "pos")) (EVar "e")) (EVar "a")))))
(DTypeSig false "unifyIntoStep" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "unifyIntoStep" ((PVar "dyn") (PVar "valueFirst") (PVar "pos") (PVar "e") (PVar "a")) (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoN") (EVar "dyn")) (EVar "valueFirst")) (EVar "pos")) (EApp (EVar "normalize") (EVar "e"))) (EApp (EVar "normalize") (EVar "a"))))
(DTypeSig false "unifyIntoN" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild (PCon "True") (PCon "TVar" (PVar "cell")) (PAs "lower" (PCon "TFun" PWild PWild PWild))) (EApp (EApp (EApp (EVar "bindValueUpper") (EVar "dyn")) (EVar "cell")) (EVar "lower")))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild (PCon "True") (PCon "TVar" (PVar "cell")) (PAs "lower" (PCon "TApp" PWild PWild))) (EApp (EApp (EApp (EVar "bindValueUpper") (EVar "dyn")) (EVar "cell")) (EVar "lower")))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild (PCon "False") (PAs "lower" (PCon "TFun" PWild PWild PWild)) (PCon "TVar" (PVar "cell"))) (EApp (EApp (EApp (EVar "bindValueUpper") (EVar "dyn")) (EVar "cell")) (EVar "lower")))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild (PCon "False") (PAs "lower" (PCon "TApp" PWild PWild)) (PCon "TVar" (PVar "cell"))) (EApp (EApp (EApp (EVar "bindValueUpper") (EVar "dyn")) (EVar "cell")) (EVar "lower")))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild (PCon "True") (PCon "TVar" (PVar "cell")) (PAs "lower" (PCon "TQual" PWild PWild))) (EApp (EApp (EApp (EVar "bindValueUpper") (EVar "dyn")) (EVar "cell")) (EVar "lower")))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild (PCon "False") (PAs "lower" (PCon "TQual" PWild PWild)) (PCon "TVar" (PVar "cell"))) (EApp (EApp (EApp (EVar "bindValueUpper") (EVar "dyn")) (EVar "cell")) (EVar "lower")))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild PWild (PCon "TVar" (PVar "cell")) (PAs "t" (PCon "TQual" PWild PWild))) (EApp (EApp (EApp (EVar "bindVar") (EVar "dyn")) (EVar "cell")) (EVar "t")))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild PWild (PAs "t" (PCon "TQual" PWild PWild)) (PCon "TVar" (PVar "cell"))) (EApp (EApp (EApp (EVar "bindVar") (EVar "dyn")) (EVar "cell")) (EVar "t")))
(DFunDef false "unifyIntoN" ((PVar "dyn") (PVar "vf") (PVar "pos") (PCon "TQual" (PVar "e") (PVar "qe")) (PCon "TQual" (PVar "a") (PVar "qa"))) (EBlock (DoExpr (EIf (EVar "pos") (EApp (EApp (EApp (EVar "wantAuthority") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "qa")) (EVar "qe")) (EApp (EApp (EApp (EVar "wantAuthority") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "qe")) (EVar "qa")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "vf")) (EVar "pos")) (EVar "e")) (EVar "a")))))
(DFunDef false "unifyIntoN" ((PVar "dyn") (PVar "vf") (PVar "pos") (PCon "TQual" (PVar "e") (PVar "qe")) (PVar "a")) (EBlock (DoExpr (EIf (EVar "pos") (EApp (EApp (EApp (EVar "wantAuthority") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "authTop") (EApp (EVar "authDomainTop") (EVar "qe")))) (EVar "qe")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "vf")) (EVar "pos")) (EVar "e")) (EVar "a")))))
(DFunDef false "unifyIntoN" ((PVar "dyn") (PVar "vf") (PVar "pos") (PVar "e") (PCon "TQual" (PVar "a") (PVar "qa"))) (EBlock (DoExpr (EIf (EVar "pos") (ELit LUnit) (EApp (EApp (EApp (EVar "wantAuthority") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "authTop") (EApp (EVar "authDomainTop") (EVar "qa")))) (EVar "qa")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "vf")) (EVar "pos")) (EVar "e")) (EVar "a")))))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild PWild (PCon "TAuth" (PVar "qe")) (PCon "TAuth" (PVar "qa"))) (EApp (EApp (EApp (EVar "unifyIndex") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "qa")) (EVar "qe")))
(DFunDef false "unifyIntoN" ((PVar "dyn") (PVar "vf") (PVar "pos") (PCon "TFun" (PVar "e1") (PVar "er") (PVar "e2")) (PCon "TFun" (PVar "a1") (PVar "ar") (PVar "a2"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "vf")) (EApp (EVar "not") (EVar "pos"))) (EVar "e1")) (EVar "a1"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "rowInto") (EVar "dyn")) (EVar "pos")) (EApp (EVar "effrowNorm") (EVar "er"))) (EApp (EVar "effrowNorm") (EVar "ar")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "vf")) (EVar "pos")) (EVar "e2")) (EVar "a2")))))
(DFunDef false "unifyIntoN" ((PVar "dyn") (PVar "vf") (PVar "pos") (PAs "e" (PCon "TApp" (PVar "e1") (PVar "e2"))) (PAs "a" (PCon "TApp" (PVar "a1") (PVar "a2")))) (EIf (EApp (EApp (EVar "spineHeadsClash") (EVar "e")) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "unifyOrdered") (EVar "dyn")) (EVar "vf")) (EVar "e")) (EVar "a")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "slotVariance") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "e1")) (arm (PCon "SlotCovariant") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "vf")) (EVar "pos")) (EVar "e1")) (EVar "a1"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "vf")) (EVar "pos")) (EVar "e2")) (EVar "a2"))))) (arm (PCon "SlotFixed") () (EApp (EApp (EApp (EApp (EVar "unifyOrdered") (EVar "dyn")) (EVar "vf")) (EVar "e")) (EVar "a"))) (arm (PCon "SlotUnseen") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoUnseen") (EVar "dyn")) (EVar "vf")) (EVar "pos")) (EVar "e1")) (EVar "e2")) (EVar "a1")) (EVar "a2")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "unifyIntoN" ((PVar "dyn") (PVar "vf") PWild (PVar "e") (PVar "a")) (EApp (EApp (EApp (EApp (EVar "unifyOrdered") (EVar "dyn")) (EVar "vf")) (EVar "e")) (EVar "a")))
(DTypeSig false "unifyIntoUnseen" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))))
(DFunDef false "unifyIntoUnseen" ((PVar "dyn") (PVar "vf") (PVar "pos") (PVar "e1") (PVar "e2") (PVar "a1") (PVar "a2")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "unifyOrdered") (EVar "dyn")) (EVar "vf")) (EVar "e1")) (EVar "a1"))) (DoExpr (EMatch (EApp (EApp (EVar "slotVariance") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "e1")) (arm (PCon "SlotCovariant") () (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "vf")) (EVar "pos")) (EVar "e2")) (EVar "a2"))) (arm (POr (PCon "SlotFixed") (PCon "SlotUnseen")) () (EApp (EApp (EApp (EApp (EVar "unifyOrdered") (ERecordUpdate (EVar "dyn") ((fa "dcNonCovariant" (EVar "True"))))) (EVar "vf")) (EVar "e2")) (EVar "a2")))))))
(DTypeSig false "bindValueUpper" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "bindValueUpper" ((PVar "dyn") (PVar "cell") (PVar "lower")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "occursCheckFailed")) (EVar "False"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "occursAdjust") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "tyvarId") (EVar "cell"))) (EApp (EVar "tyvarLevel") (EVar "cell"))) (EVar "lower"))) (DoExpr (EIf (EApp (EVar "not") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "occursCheckFailed") "value")) (EBlock (DoLet false false (PVar "upper") (EApp (EApp (EVar "optionOrFresh") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EApp (EVar "joinProducedEnvelope") (EApp (EApp (EApp (EVar "valueJoinOps") (EVar "dyn")) (EVar "JoinArgument")) (EVar "collectValueAllowance"))) (EListLit (ETuple (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc") (EVar "lower")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordFileValueFlow") (EFieldAccess (EVar "dyn") "dcModule")) (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc")) (EVar "upper")) (EVar "lower"))) (DoExpr (EApp (EApp (EApp (EVar "bindVar") (EVar "dyn")) (EVar "cell")) (EVar "upper")))) (ELit LUnit)))))
(DTypeSig false "collectValueAllowance" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyCon "EffRow"))))
(DFunDef false "collectValueAllowance" ((PVar "dyn") (PVar "rows")) (EBlock (DoLet false false (PVar "cell") (EApp (EApp (EVar "freshInferenceEffvar") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "EffectSolver.registerValueAllowance") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "effectSummaries")) (EVar "cell"))) (DoLet false false (PVar "upper") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "cell")))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "lower")) (EApp (EApp (EApp (EApp (EVar "rowInto") (EVar "dyn")) (EVar "True")) (EVar "upper")) (EVar "lower")))) (ELit LUnit)) (EVar "rows"))) (DoExpr (EVar "upper"))))
(DTypeSig false "unifyOrdered" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "unifyOrdered" ((PVar "dyn") (PCon "True") (PVar "e") (PVar "a")) (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "a")) (EVar "e")))
(DFunDef false "unifyOrdered" ((PVar "dyn") (PCon "False") (PVar "e") (PVar "a")) (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "e")) (EVar "a")))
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
(DTypeSig true "monoHasNonCovariantSlot" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "monoHasNonCovariantSlot" ((PVar "mctx") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "monoSlotNonCovariant") (EVar "mctx")) (EVar "a")) (EApp (EApp (EVar "monoHasNonCovariantSlot") (EVar "mctx")) (EVar "a"))) (EApp (EApp (EVar "monoHasNonCovariantSlot") (EVar "mctx")) (EVar "b")))) (arm (PCon "TFun" (PVar "a") PWild (PVar "b")) () (EBinOp "||" (EApp (EApp (EVar "monoHasNonCovariantSlot") (EVar "mctx")) (EVar "a")) (EApp (EApp (EVar "monoHasNonCovariantSlot") (EVar "mctx")) (EVar "b")))) (arm (POr (PCon "TVar" PWild) (PCon "TCon" PWild PWild) (PCon "TRigid" PWild) (PCon "TEff" PWild) (PCon "TQual" PWild PWild) (PCon "TAuth" PWild)) () (EVar "False"))))
(DTypeSig false "monoSlotNonCovariant" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "monoSlotNonCovariant" ((PVar "mctx") (PVar "hd")) (EMatch (EApp (EApp (EVar "slotVariance") (EVar "mctx")) (EVar "hd")) (arm (PCon "SlotCovariant") () (EVar "False")) (arm (POr (PCon "SlotFixed") (PCon "SlotUnseen")) () (EVar "True"))))
(DData Private "SlotVariance" () ((variant "SlotCovariant" (ConPos)) (variant "SlotFixed" (ConPos)) (variant "SlotUnseen" (ConPos))) ())
(DTypeSig false "slotVariance" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "SlotVariance"))))
(DFunDef false "slotVariance" ((PVar "mctx") (PVar "hd")) (EApp (EVar "nextSlot") (EApp (EApp (EVar "openSlotPolarities") (EVar "mctx")) (EVar "hd"))))
(DTypeSig false "nextSlot" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Polarity"))) (TyCon "SlotVariance")))
(DFunDef false "nextSlot" ((PCon "Some" (PCons (PCon "PCo") PWild))) (EVar "SlotCovariant"))
(DFunDef false "nextSlot" ((PCon "Some" (PCons PWild PWild))) (EVar "SlotFixed"))
(DFunDef false "nextSlot" ((POr (PCon "Some" (PList)) (PCon "None"))) (EVar "SlotUnseen"))
(DTypeSig false "openSlotPolarities" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Polarity"))))))
(DFunDef false "openSlotPolarities" ((PVar "mctx") (PVar "head")) (EMatch (EApp (EVar "headTyconMono") (EVar "head")) (arm (PCon "Some" (PCon "HkDecl" (PVar "key"))) () (EBlock (DoLet false false (PVar "slot") (EApp (EVar "monoSpineDepth") (EVar "head"))) (DoExpr (EMatch (EApp (EApp (EVar "paramPolaritiesOf") (EVar "mctx")) (EVar "key")) (arm (PCon "Some" (PVar "polarities")) () (EApp (EVar "Some") (EApp (EApp (EVar "drop") (EVar "slot")) (EVar "polarities")))) (arm (PCon "None") () (EApp (EApp (EVar "map") (EApp (EVar "drop") (EVar "slot"))) (EApp (EVar "builtinPolarities") (EVar "key")))))))) (arm PWild () (EVar "None"))))
(DTypeSig true "builtinPolarities" (TyFun (TyCon "TabKey") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Polarity")))))
(DFunDef false "builtinPolarities" ((PCon "TkIdent" (PCon "Ident" (PCon "NsType") (PVar "origin") (PVar "name")))) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "identOriginFold") (EVar "True")) (ELam (PWild) (EVar "False"))) (EVar "origin"))) (EVar "None") (EIf (EBinOp "==" (EVar "name") (ELit (LString "List"))) (EApp (EVar "Some") (EListLit (EVar "PCo"))) (EApp (EApp (EVar "map") (ELam ((PVar "arity")) (EApp (EApp (EVar "replicate") (EVar "arity")) (EVar "PCo")))) (EApp (EVar "tupleTagArity") (EVar "name"))))))
(DFunDef false "builtinPolarities" (PWild) (EVar "None"))
(DTypeSig true "applicationRowTyped" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "EffRow"))))))
(DFunDef false "applicationRowTyped" ((PVar "dyn") (PVar "ft") (PVar "xt") (PVar "result")) (EMatch (EApp (EVar "normalize") (EVar "ft")) (arm (PCon "TFun" (PVar "dom") (PVar "row") (PVar "res")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "argumentIntoTyped") (EVar "dyn")) (EVar "dom")) (EVar "xt"))) (DoExpr (EApp (EApp (EApp (EVar "bindFrom") (EVar "dyn")) (EVar "result")) (EVar "res"))) (DoExpr (EVar "row")))) (arm PWild () (EBlock (DoLet false false (PVar "unknown") (EApp (EApp (EVar "openRow") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "ft")) (EApp (EApp (EApp (EVar "TFun") (EVar "xt")) (EVar "unknown")) (EVar "result")))) (DoExpr (EVar "unknown"))))))
(DTypeSig false "argumentIntoTyped" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "argumentIntoTyped" ((PVar "dyn") (PVar "dom") (PVar "xt")) (EMatch (EApp (EVar "normalize") (EVar "dom")) (arm (PCon "TQual" (PVar "d") (PVar "q")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "unknownAtSlot") (EVar "dyn")) (EVar "xt")) (EVar "d")) (EVar "q"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "unifyInto") (EVar "dyn")) (EVar "True")) (EVar "d")) (EVar "xt"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "wantSlotAuthority") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "xt")) (EApp (EApp (EVar "typeAuthority") (EApp (EVar "authDomainTop") (EVar "q"))) (EVar "xt"))) (EVar "q"))))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "unifyInto") (EVar "dyn")) (EVar "True")) (EVar "dom")) (EVar "xt")))))
(DTypeSig true "operandSlot" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "operandSlot" ((PVar "dyn") (PVar "lt") (PVar "rt")) (EIf (EBinOp "||" (EApp (EVar "monoHasQualifier") (EVar "lt")) (EApp (EVar "monoHasQualifier") (EVar "rt"))) (EBlock (DoLet false false (PVar "slot") (EApp (EApp (EVar "freshVar") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "unifyInto") (EVar "dyn")) (EVar "True")) (EVar "slot")) (EVar "lt"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "unifyInto") (EVar "dyn")) (EVar "True")) (EVar "slot")) (EVar "rt"))) (DoExpr (EVar "slot"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "lt")) (EVar "rt"))) (DoExpr (EVar "lt")))))
(DTypeSig true "joinValueTypes" (TyFun (TyCon "DynCtx") (TyFun (TyCon "JoinContext") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono"))) (TyCon "Mono")))))
(DFunDef false "joinValueTypes" ((PVar "dyn") (PVar "context") (PVar "values")) (EBlock (DoLet false false (PVar "upper") (EApp (EApp (EVar "optionOrFresh") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EApp (EVar "joinProduced") (EApp (EApp (EApp (EVar "valueJoinOps") (EVar "dyn")) (EVar "context")) (ELam (PWild) (EApp (EVar "collectRows") (EApp (EVar "joinCellOf") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")))))) (EVar "values")))) (DoLet false false PWild (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "loc") (PVar "lower"))) (EApp (EApp (EApp (EApp (EVar "recordFileValueFlow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "loc")) (EVar "upper")) (EVar "lower")))) (EVar "values"))) (DoExpr (EVar "upper"))))
(DTypeSig true "valueJoinOps" (TyFun (TyCon "DynCtx") (TyFun (TyCon "JoinContext") (TyFun (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyCon "EffRow"))) (TyApp (TyCon "ValueJoinOps") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "valueJoinOps" ((PVar "dyn") (PVar "context") (PVar "collector")) (EBlock (DoLet false false (PVar "ops") (EApp (EApp (EApp (EVar "decidingJoinOps") (EVar "dyn")) (EVar "context")) (EVar "collector"))) (DoExpr (ERecordUpdate (EVar "ops") ((fa "vjoDefer" (ELam ((PVar "values")) (EApp (EApp (EApp (EApp (EVar "deferJoin") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "context")) (EVar "collector")) (EVar "values")))))))))
(DTypeSig false "decidingJoinOps" (TyFun (TyCon "DynCtx") (TyFun (TyCon "JoinContext") (TyFun (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyCon "EffRow"))) (TyApp (TyCon "ValueJoinOps") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "decidingJoinOps" ((PVar "dyn") (PVar "context") (PVar "collector")) (ERecordCreate "ValueJoinOps" ((fa "vjoEqual" (EApp (EApp (EVar "joinValueEqual") (EVar "dyn")) (EVar "context"))) (fa "vjoCovariants" (EApp (EVar "producedSlotCovariants") (EFieldAccess (EVar "dyn") "dcModule"))) (fa "vjoFreshType" (EApp (EVar "freshVar") (EFieldAccess (EVar "dyn") "dcModule"))) (fa "vjoFreshRow" (EApp (EVar "openRow") (EFieldAccess (EVar "dyn") "dcModule"))) (fa "vjoCollectRows" (EApp (EVar "collector") (EVar "dyn"))) (fa "vjoFreshAuth" (ELam ((PVar "top")) (EApp (EVar "AVar") (EApp (EApp (EApp (EVar "freshAuthvar") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "top")) (EVar "None"))))) (fa "vjoCollectAuth" (EApp (EVar "collectAuthAllowance") (EFieldAccess (EVar "dyn") "dcModule"))) (fa "vjoDefer" (ELam (PWild) (EVar "None"))))))
(DTypeSig false "deferJoin" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "JoinContext") (TyFun (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyCon "EffRow"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono"))) (TyApp (TyCon "Option") (TyCon "Mono")))))))
(DFunDef false "deferJoin" ((PVar "mctx") (PVar "context") (PVar "collector") (PVar "values")) (EIf (EBinOp "&&" (EApp (EVar "EffectSolver.hasSummaryScope") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EApp (EVar "distinctVariables") (EVar "values"))) (EBlock (DoLet false false (PVar "result") (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef")) (EBinOp "::" (ERecordCreate "PendingJoin" ((fa "pjResult" (EVar "result")) (fa "pjValues" (EVar "values")) (fa "pjLevel" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (fa "pjContext" (EVar "context")) (fa "pjCollector" (EVar "collector")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinRoots")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "rootIdOf") (EVar "result"))) (ELit LUnit)) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinRoots") "value")))) (DoExpr (EApp (EVar "Some") (EVar "result")))) (EVar "None")))
(DTypeSig false "distinctVariables" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono"))) (TyCon "Bool")))
(DFunDef false "distinctVariables" ((PVar "values")) (EBlock (DoLet false false (PVar "roots") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple PWild (PVar "value"))) (EMatch (EApp (EVar "normalize") (EVar "value")) (arm (PCon "TVar" (PVar "cell")) () (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "tyvarId") (EVar "cell"))) (ELit LUnit)) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EVar "Map.empty")) (EVar "values"))) (DoExpr (EBinOp ">=" (EApp (EVar "listLen") (EApp (EVar "IdMap.keys") (EVar "roots"))) (ELit (LInt 2))))))
(DTypeSig true "resolvePendingJoins" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "resolvePendingJoins" ((PVar "dyn") (PVar "level")) (ELetGroup ((lgb "go" (clause ((PLit LUnit)) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "pendingJoinsRef") "value") (arm (PCons (PVar "pj") (PVar "rest")) () (EIf (EBinOp ">=" (EFieldAccess (EVar "pj") "pjLevel") (EVar "level")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "pendingJoinsRef")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "resolvePendingJoin") (EVar "dyn")) (EVar "pj"))) (DoExpr (EApp (EVar "go") (ELit LUnit)))) (ELit LUnit))) (arm (PList) () (ELit LUnit)))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig true "resolveShapedJoins" (TyFun (TyCon "DynCtx") (TyCon "Unit")))
(DFunDef false "resolveShapedJoins" ((PVar "dyn")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "dyn") "dcModule")) (DoLet false false (PVar "level") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (DoLet false false (PTuple (PVar "shaped") (PVar "kept")) (EApp (EApp (EVar "partition") (ELam ((PVar "pj")) (EBinOp "&&" (EBinOp ">=" (EFieldAccess (EVar "pj") "pjLevel") (EVar "level")) (EApp (EApp (EVar "anyList") (ELam ((PVar "value")) (EApp (EVar "not") (EApp (EVar "isUnshaped") (EApp (EVar "snd") (EVar "value")))))) (EFieldAccess (EVar "pj") "pjValues"))))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef") "value"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef")) (EVar "kept"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "resolvePendingJoin") (EVar "dyn"))) (EVar "shaped")))))
(DTypeSig true "resolveClosedJoins" (TyFun (TyCon "DynCtx") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "resolveClosedJoins" ((PVar "dyn")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "dyn") "dcModule")) (DoLet false false (PVar "level") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (DoLet false false (PTuple (PVar "closed") (PVar "kept")) (EApp (EApp (EVar "partition") (ELam ((PVar "pj")) (EBinOp "&&" (EBinOp ">=" (EFieldAccess (EVar "pj") "pjLevel") (EVar "level")) (EApp (EApp (EVar "allList") (ELam ((PVar "value")) (EApp (EVar "monoClosed") (EApp (EVar "snd") (EVar "value"))))) (EFieldAccess (EVar "pj") "pjValues"))))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef") "value"))) (DoLet false false (PVar "reached") (EApp (EApp (EVar "flatMap") (ELam ((PVar "pj")) (EApp (EVar "monoUnboundIds") (EFieldAccess (EVar "pj") "pjResult")))) (EVar "closed"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "closed")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef")) (EVar "kept"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "resolvePendingJoin") (EVar "dyn"))) (EVar "closed")))) (ELit LUnit))) (DoExpr (EVar "reached"))))
(DTypeSig true "settlePendingJoins" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "settlePendingJoins" ((PVar "dyn") (PVar "level")) (EBlock (DoLet false false (PVar "postponed") (EApp (EApp (EApp (EVar "settlePending") (EVar "dyn")) (EVar "level")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "pendingJoinsRef")) (EBinOp "++" (EApp (EVar "reverseL") (EVar "postponed")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "pendingJoinsRef") "value"))))))
(DTypeSig false "settlePending" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PendingJoin")) (TyApp (TyCon "List") (TyCon "PendingJoin"))))))
(DFunDef false "settlePending" ((PVar "dyn") (PVar "level") (PVar "postponed0")) (ELetGroup ((lgb "go" (clause ((PVar "postponed")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "pendingJoinsRef") "value") (arm (PCons (PVar "pj") (PVar "rest")) () (EIf (EBinOp ">=" (EFieldAccess (EVar "pj") "pjLevel") (EVar "level")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "pendingJoinsRef")) (EVar "rest"))) (DoExpr (EIf (EApp (EApp (EVar "joinOfOuterVariables") (EVar "level")) (EVar "pj")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "lowerTyvarLevel") (EFieldAccess (EVar "dyn") "dcModule")) (EBinOp "-" (EVar "level") (ELit (LInt 1)))) (EFieldAccess (EVar "pj") "pjResult"))) (DoExpr (EApp (EVar "go") (EBinOp "::" (ERecordUpdate (EVar "pj") ((fa "pjLevel" (EBinOp "-" (EVar "level") (ELit (LInt 1)))))) (EVar "postponed"))))) (EBlock (DoExpr (EApp (EApp (EVar "resolvePendingJoin") (EVar "dyn")) (EVar "pj"))) (DoExpr (EApp (EVar "go") (EVar "postponed"))))))) (EVar "postponed"))) (arm (PList) () (EVar "postponed")))))) (EApp (EVar "go") (EVar "postponed0"))))
(DTypeSig false "joinOfOuterVariables" (TyFun (TyCon "Int") (TyFun (TyCon "PendingJoin") (TyCon "Bool"))))
(DFunDef false "joinOfOuterVariables" ((PVar "level") (PVar "pj")) (EBinOp "&&" (EApp (EVar "isUnshaped") (EFieldAccess (EVar "pj") "pjResult")) (EApp (EApp (EVar "allList") (ELam ((PVar "value")) (EApp (EApp (EVar "isOuterVariable") (EVar "level")) (EApp (EVar "snd") (EVar "value"))))) (EFieldAccess (EVar "pj") "pjValues"))))
(DTypeSig false "isOuterVariable" (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "isOuterVariable" ((PVar "level") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EBinOp "<" (EApp (EVar "tyvarLevel") (EVar "cell")) (EVar "level"))) (arm PWild () (EVar "False"))))
(DTypeSig false "lowerTyvarLevel" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "lowerTyvarLevel" ((PVar "mctx") (PVar "level") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Unbound" (PVar "id") (PVar "old")) () (EIf (EBinOp ">" (EVar "old") (EVar "level")) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EVar "Unbound") (EVar "id")) (EApp (EApp (EApp (EApp (EApp (EVar "loweredLevel") (EVar "mctx")) (EVar "id")) (EVar "None")) (EVar "old")) (EVar "level")))) (ELit LUnit))) (arm (PCon "Link" PWild) () (ELit LUnit)))) (arm PWild () (ELit LUnit))))
(DTypeSig true "postponePendingJoins" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "postponePendingJoins" ((PVar "mctx") (PVar "level")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef")) (EApp (EApp (EVar "lowerPending") (EVar "level")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef") "value"))))
(DTypeSig false "lowerPending" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PendingJoin")) (TyApp (TyCon "List") (TyCon "PendingJoin")))))
(DFunDef false "lowerPending" ((PVar "level") (PCons (PVar "pj") (PVar "rest"))) (EIf (EBinOp ">=" (EFieldAccess (EVar "pj") "pjLevel") (EVar "level")) (EBinOp "::" (ERecordUpdate (EVar "pj") ((fa "pjLevel" (EBinOp "-" (EVar "level") (ELit (LInt 1)))))) (EApp (EApp (EVar "lowerPending") (EVar "level")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "lowerPending" (PWild (PVar "pending")) (EVar "pending"))
(DTypeSig false "resolvePendingJoin" (TyFun (TyCon "DynCtx") (TyFun (TyCon "PendingJoin") (TyCon "Unit"))))
(DFunDef false "resolvePendingJoin" ((PVar "dyn") (PVar "pj")) (EMatch (EApp (EVar "normalize") (EFieldAccess (EVar "pj") "pjResult")) (arm (PCon "TVar" PWild) () (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EFieldAccess (EVar "pj") "pjResult")) (EApp (EApp (EVar "resolveDeferredJoin") (EApp (EApp (EApp (EVar "decidingJoinOps") (EVar "dyn")) (EFieldAccess (EVar "pj") "pjContext")) (EFieldAccess (EVar "pj") "pjCollector"))) (EFieldAccess (EVar "pj") "pjValues")))) (arm PWild () (EApp (EApp (EVar "settleShapedJoins") (EVar "dyn")) (EListLit (EVar "pj"))))))
(DTypeSig false "collectAuthAllowance" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Authority")) (TyCon "Authority"))))
(DFunDef false "collectAuthAllowance" ((PVar "mctx") (PVar "lowers")) (EBlock (DoLet false false (PVar "top") (EMatch (EVar "lowers") (arm (PCons (PVar "q") PWild) () (EApp (EVar "authDomainTop") (EVar "q"))) (arm (PList) () (EVar "PUnit")))) (DoLet false false (PVar "cell") (EApp (EApp (EApp (EVar "freshAuthvar") (EVar "mctx")) (EVar "top")) (EVar "None"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "q")) (EApp (EApp (EApp (EVar "wantAuthority") (EVar "mctx")) (EVar "q")) (EApp (EVar "AVar") (EVar "cell"))))) (ELit LUnit)) (EVar "lowers"))) (DoExpr (EApp (EVar "AVar") (EVar "cell")))))
(DTypeSig true "optionOrFresh" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyCon "Mono"))))
(DFunDef false "optionOrFresh" ((PVar "mctx") (PCon "None")) (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit)))
(DFunDef false "optionOrFresh" ((PVar "_mctx") (PCon "Some" (PVar "value"))) (EVar "value"))
(DTypeSig false "joinValueEqual" (TyFun (TyCon "DynCtx") (TyFun (TyCon "JoinContext") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "joinValueEqual" ((PVar "outer") (PVar "context") (PVar "loc") (PVar "left") (PVar "right")) (EApp (EApp (EApp (EVar "unifyIn") (EApp (EApp (EApp (EApp (EApp (EVar "joinDyn") (EVar "outer")) (EVar "context")) (EVar "loc")) (EVar "left")) (EVar "right"))) (EVar "left")) (EVar "right")))
(DTypeSig false "joinValueInto" (TyFun (TyCon "DynCtx") (TyFun (TyCon "JoinContext") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "joinValueInto" ((PVar "outer") (PVar "context") (PVar "loc") (PVar "result") (PVar "value")) (EApp (EApp (EApp (EVar "bindFrom") (EApp (EApp (EApp (EApp (EApp (EVar "joinDyn") (EVar "outer")) (EVar "context")) (EVar "loc")) (EVar "result")) (EVar "value"))) (EVar "result")) (EVar "value")))
(DTypeSig false "joinDyn" (TyFun (TyCon "DynCtx") (TyFun (TyCon "JoinContext") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "DynCtx")))))))
(DFunDef false "joinDyn" ((PVar "outer") (PVar "context") (PVar "loc") (PVar "left") (PVar "right")) (EBlock (DoLet false false (PVar "dyn") (EApp (EApp (EVar "dynAtIfSome") (EVar "loc")) (EVar "outer"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "noteNumlitCtx") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "left")) (EVar "right")) (EVar "context"))) (DoExpr (ERecordUpdate (EVar "dyn") ((fa "dcJoin" (EApp (EVar "Some") (EVar "context"))))))))
(DTypeSig true "producedSlotCovariants" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Bool")))))
(DFunDef false "producedSlotCovariants" ((PVar "mctx") (PVar "head")) (EMatch (EApp (EApp (EVar "openSlotPolarities") (EVar "mctx")) (EVar "head")) (arm (PCon "Some" (PVar "polarities")) () (EApp (EApp (EVar "map") (EVar "isCovariantPolarity")) (EVar "polarities"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "isCovariantPolarity" (TyFun (TyCon "Polarity") (TyCon "Bool")))
(DFunDef false "isCovariantPolarity" ((PCon "PCo")) (EVar "True"))
(DFunDef false "isCovariantPolarity" (PWild) (EVar "False"))
(DTypeSig true "raiseAuthvarLevel" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Unit"))))
(DFunDef false "raiseAuthvarLevel" ((PVar "level") (PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") PWild (PVar "top") (PVar "pat") (PVar "name")) () (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EApp (EApp (EApp (EVar "AUnbound") (EVar "id")) (EVar "level")) (EVar "top")) (EVar "pat")) (EVar "name")))) (arm (PCon "ALink" PWild PWild PWild PWild) () (ELit LUnit))))
(DTypeSig true "polarityAt" (TyFun (TyApp (TyCon "List") (TyCon "Polarity")) (TyFun (TyCon "Int") (TyCon "Polarity"))))
(DFunDef false "polarityAt" ((PList) PWild) (EVar "PCo"))
(DFunDef false "polarityAt" ((PCons (PVar "q") (PVar "rest")) (PVar "i")) (EIf (EBinOp "<=" (EVar "i") (ELit (LInt 0))) (EVar "q") (EApp (EApp (EVar "polarityAt") (EVar "rest")) (EBinOp "-" (EVar "i") (ELit (LInt 1))))))
(DTypeSig true "freshVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "freshVars" ((PVar "mctx") (PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit)) (EApp (EApp (EVar "freshVars") (EVar "mctx")) (EBinOp "-" (EVar "n") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "lowerOwnedRoot" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "lowerOwnedRoot" ((PVar "mctx") (PVar "owner") (PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TVar" (PVar "cell")) () (EIf (EBinOp "==" (EApp (EVar "tyvarLevel") (EVar "cell")) (EVar "owner")) (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "m")) (ELit LUnit))) (arm PWild () (ELit LUnit))))
(DTypeSig true "monoUnboundVarLevels" (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "monoUnboundVarLevels" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EListLit (ETuple (EApp (EVar "tyvarId") (EVar "cell")) (EApp (EVar "tyvarLevel") (EVar "cell"))))) (arm (PCon "TCon" PWild PWild) () (EListLit)) (arm (PCon "TRigid" PWild) () (EListLit)) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EBinOp "++" (EApp (EVar "monoUnboundVarLevels") (EVar "a")) (EApp (EVar "monoUnboundVarLevels") (EVar "b")))) (arm (PCon "TFun" (PVar "a") PWild (PVar "b")) () (EBinOp "++" (EApp (EVar "monoUnboundVarLevels") (EVar "a")) (EApp (EVar "monoUnboundVarLevels") (EVar "b")))) (arm (PCon "TEff" PWild) () (EListLit)) (arm (PCon "TAuth" PWild) () (EListLit)) (arm (PCon "TQual" (PVar "a") PWild) () (EApp (EVar "monoUnboundVarLevels") (EVar "a")))))
(DTypeSig true "recordFileValueFlow" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "recordFileValueFlow" ((PVar "mctx") (PVar "loc") (PVar "upper") (PVar "lower")) (EApp (EApp (EVar "wPush") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fileValueFlows")) (ETuple (EVar "loc") (EVar "upper") (EVar "lower"))))
(DTypeSig true "unifySourceDomains" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyFun (TyCon "Mono") (TyCon "DynCtx"))) (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "unifySourceDomains" ((PVar "dyn") (PVar "meeting") (PVar "arity") (PVar "owned") (PVar "actual")) (EIf (EBinOp "<=" (EVar "arity") (ELit (LInt 0))) (ELit LUnit) (EMatch (ETuple (EApp (EVar "normalize") (EVar "owned")) (EApp (EVar "normalize") (EVar "actual"))) (arm (PTuple (PCon "TFun" (PVar "domain") PWild (PVar "result")) (PCon "TFun" (PVar "param") PWild (PVar "body"))) () (EBlock (DoLet false false (PTuple (PVar "here") (PVar "later")) (EMatch (EVar "meeting") (arm (PCons (PVar "at") (PVar "rest")) () (ETuple (EApp (EVar "at") (EVar "domain")) (EVar "rest"))) (arm (PList) () (ETuple (EVar "dyn") (EListLit))))) (DoLet false false (PTuple (PVar "taken") (PVar "given")) (EApp (EApp (EApp (EVar "flowSides") (EVar "here")) (EVar "param")) (EVar "domain"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "here")) (EVar "given")) (EVar "taken"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifySourceDomains") (EVar "dyn")) (EVar "later")) (EBinOp "-" (EVar "arity") (ELit (LInt 1)))) (EVar "result")) (EVar "body"))))) (arm PWild () (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "owned")) (EVar "actual"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "qualRowsAt" false) (mem "WholeLabelRead" true) (mem "QualTable" false) (mem "AbsorptionEvent" true) (mem "CDeclared" true) (mem "CDeclaredPrefix" true) (mem "CSlot" true) (mem "ArgumentRead" true) (mem "DynCtx" true) (mem "HeldFieldRead" true) (mem "JoinContext" true) (mem "LitLocs" true) (mem "Kind" true) (mem "MethodInstantiationSubst" true) (mem "MethodTrackedInstantiation" true) (mem "ObligationSite" true) (mem "OblProjection" true) (mem "PendingJoin" true) (mem "Polarity" true) (mem "Predicate" true) (mem "PredicateSlotArgs" true) (mem "Provenance" true) (mem "UObligation" true) (mem "Windowed" true) (mem "DoCtx" false) (mem "dynFor" false) (mem "GraphCtx" false) (mem "PinWatch" true) (mem "ModuleCtx" false) (mem "PredicateSlot" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "monoClosed" false) (mem "matchEqRow" false) (mem "locSpanKey" false) (mem "authCellsIn" false) (mem "effectCells" false) (mem "authRowCells" false) (mem "cellIdSet" false) (mem "containsI" false) (mem "dedupI" false) (mem "effectRoots" false) (mem "effvarLevel" false) (mem "hasHeadTycon" false) (mem "headTyconMono" false) (mem "isBareTyvarMono" false) (mem "isUnshaped" false) (mem "joinCellOf" false) (mem "litLocList" false) (mem "minLevelOf" false) (mem "monoHasPackedArrow" false) (mem "monoHasQualifier" false) (mem "monoIsApp" false) (mem "monoSpineDepth" false) (mem "monoUnboundIds" false) (mem "newEffvarId" false) (mem "qualifierAuthIds" false) (mem "rowOfMembers" false) (mem "rootIdOf" false) (mem "sameRootId" false) (mem "spineHead" false) (mem "spineHeadsClash" false) (mem "substAuth" false) (mem "substMono" false) (mem "substMonos" false) (mem "substOblArgs" false) (mem "substRow" false) (mem "tconBuiltin" false) (mem "tyAppSpine" false) (mem "tyvarId" false) (mem "xmodOblArgId" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "dynAtIfSome" false) (mem "wAll" false) (mem "wPush" false) (mem "currentScopeStore" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "appliedKinds" false) (mem "declTopFnNames" false) (mem "domainHasPatterns" false) (mem "tyTabKey" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "firstExprLoc" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "firstTupleCallHint" false) (mem "noteTypeErrorDetected" false) (mem "pushTypeError" false) (mem "pushTypeErrorAt" false) (mem "pushTypeErrorHelp" false) (mem "pushTypeErrorOnce" false) (mem "pushTypeErrorOncePerExpr" false) (mem "recordOncePerBindingAs" false) (mem "recordTypeError" false) (mem "typeScopeHere" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "authorityWholeLabelCause" false) (mem "authorityUnheldCause" false) (mem "locKey" false) (mem "authorityCoverMsg" false) (mem "authorityIndexMsg" false) (mem "authorityOrderMsg" false) (mem "authorityPathRefusal" false) (mem "orderRefusal" false) (mem "orderRefusalMsg" false) (mem "namePatternRefusal" false) (mem "namePatternRefusalMsg" false) (mem "refusalSubject" false) (mem "authorityTermTextIn" false) (mem "closedVariableMsg" false) (mem "existentialEscapeMsg" false) (mem "closedJoinMismatchMsg" false) (mem "closedRowMismatchMsg" false) (mem "constrainedApplicationText" false) (mem "contraRowMsg" false) (mem "deferRequiresMonadMsg" false) (mem "doRequiresMonadMsg" false) (mem "elselessIfHelp" false) (mem "appendsNumber" false) (mem "interpolateHelp" false) (mem "indexRowMismatchMsg" false) (mem "joinMismatchMsg" false) (mem "paramVarianceMismatchMsg" false) (mem "pathRefusalClause" false) (mem "pathRefusalText" false) (mem "patternIndexMsg" false) (mem "renderFlatRow" false) (mem "residualFailureMsg" false) (mem "mismatchSides" false) (mem "sameSpellingHint" false) (mem "sharedLabelClause" false) (mem "shapeMismatchHint" false) (mem "functionValueHint" false) (mem "typeMismatchMsg" false) (mem "starSpelling" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "PathRefusal" true) (mem "orderKey" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "AuthBinder" true) (mem "Authority" true) (mem "Authvar" true) (mem "authConsts" false) (mem "authDomainTop" false) (mem "authHasVars" false) (mem "authIsPattern" false) (mem "authIsTop" false) (mem "closedLevel" false) (mem "isClosedLevel" false) (mem "scopeLevel" false) (mem "authJoinAll" false) (mem "authNorm" false) (mem "authOrder" false) (mem "authRetag" false) (mem "authSplit" false) (mem "authSub" false) (mem "authHolds" false) (mem "authTop" false) (mem "authOpenTextVars" false) (mem "authUnknownTextVars" false) (mem "authUnheldTexts" false) (mem "authvarDomain" false) (mem "authvarId" false) (mem "authvarIsPattern" false) (mem "authvarLevel" false) (mem "authvarBinder" false) (mem "authvarBound" false) (mem "renderQualifierWith" false) (mem "withoutBound" false) (mem "authvarName" false) (mem "plainBinder" false) (mem "authVars" false) (mem "linkAuthvar" false) (mem "markAuthvarPattern" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "atomsAsWritten" false) (mem "Atom" true) (mem "EffLabel" true) (mem "EffRow" true) (mem "Effvar" true) (mem "atomAuth" false) (mem "atomKey" false) (mem "atomsDiff" false) (mem "atomsUnion" false) (mem "collectRows" false) (mem "effLabelName" false) (mem "effrowNorm" false) (mem "effvarId" false) (mem "findAtom" false) (mem "isJoinCell" false) (mem "linkRow" false) (mem "pureRow" false) (mem "renderAtoms" false) (mem "renderAtomsListed" false) (mem "rowFlat" false) (mem "rowHasSummary" false))))
(DUse false (UseGroup ("types" "repr") ((mem "noTypeNames" false) (mem "AuthResidual" true) (mem "Mono" true) (mem "Scheme" true) (mem "Tyvar" true) (mem "VecObl" true) (mem "eachIndexPair" false) (mem "normalize" false) (mem "ppAuthority" false) (mem "ppMono" false) (mem "tupleTagArity" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "EffAtomTy" true) (mem "authTermNames" false) (mem "binderDomainSurface" false) (mem "identOriginFold" false) (mem "EffParamTy" true) (mem "Ident" true) (mem "Loc" true) (mem "Ns" true) (mem "TabKey" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "UsePath" true) (mem "sameTyConHead" false) (mem "useMemberLocal" false) (mem "useMemberOrigin" false))))
(DUse false (UseGroup ("types" "registry") ((mem "HeadKey" true))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("types" "publish") ((mem "ArgumentPlace" true) (mem "Behind" true) (mem "Clash" true) (mem "TcDiag" true) (mem "frozenClash" false))))
(DUse false (UseGroup ("types" "effect_values") ((mem "ValueJoinOps" true) (mem "joinProduced" false) (mem "joinProducedEnvelope" false) (mem "resolveDeferredJoin" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "dedup" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "minI" false) (mem "orElseOpt" false) (mem "reverseL" false) (mem "splitOnChar" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("types" "effect_param_decode") ((mem "atomOfLabel" false))))
(DUse false (UseGroup ("types" "solver_contract") ((mem "Instantiation" true) (mem "Wanted" true))))
(DUse false (UseGroup ("types" "target_profile") ((mem "hostLabels" false))))
(DUse false (UseGroup ("types" "disposition") ((mem "MethodDisposition" true))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "drop" false) (mem "findMap" false) (mem "partition" false) (mem "replicate" false) (mem "somes" false) (mem "take" false) (mem "zip" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omDelete" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("types" "invocation_basis") ((mem "paramPolaritiesByName" false))))
(DUse false (UseGroup ("types" "effect_infer") ((mem "recordEffect" false) (mem "typeAuthority" false))))
(DUse false (UseAlias ("types" "effect_solver") "EffectSolver"))
(DUse false (UseAlias ("types" "scopes") "Scopes"))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "atomsEscape" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))))
(DFunDef false "atomsEscape" (PWild (PVar "a") (PVar "b")) (EApp (EApp (EVar "atomsDiff") (EVar "a")) (EVar "b")))
(DTypeSig false "newTyvarId" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Unit") (TyCon "Int"))))
(DFunDef false "newTyvarId" ((PVar "gctx") PWild) (EBlock (DoLet false false (PVar "n") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "tyvarCounter") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "tyvarCounter")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (DoExpr (EVar "n"))))
(DTypeSig true "freshVar" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Mono"))))
(DFunDef false "freshVar" ((PVar "mctx") PWild) (EApp (EVar "TVar") (EApp (EVar "Ref") (EApp (EApp (EVar "Unbound") (EApp (EApp (EVar "newTyvarId") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")))))
(DTypeSig true "freshEffvar" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyApp (TyCon "Ref") (TyCon "Effvar")))))
(DFunDef false "freshEffvar" ((PVar "mctx") PWild) (EApp (EVar "Ref") (EApp (EApp (EVar "EUnbound") (EApp (EApp (EVar "newEffvarId") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value"))))
(DTypeSig true "freshEffvarAt" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar")))))
(DFunDef false "freshEffvarAt" ((PVar "gctx") (PVar "lvl")) (EApp (EVar "Ref") (EApp (EApp (EVar "EUnbound") (EApp (EApp (EVar "newEffvarId") (EVar "gctx")) (ELit LUnit))) (EVar "lvl"))))
(DTypeSig false "freshInferenceEffvar" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyApp (TyCon "Ref") (TyCon "Effvar")))))
(DFunDef false "freshInferenceEffvar" ((PVar "mctx") PWild) (EBlock (DoLet false false (PVar "cell") (EApp (EApp (EVar "freshEffvar") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "EffectSolver.registerExistential") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EVar "cell"))) (DoExpr (EVar "cell"))))
(DTypeSig true "openRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "EffRow"))))
(DFunDef false "openRow" ((PVar "mctx") PWild) (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EApp (EApp (EVar "freshInferenceEffvar") (EVar "mctx")) (ELit LUnit)))))
(DTypeSig true "enterLevel" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "enterLevel" ((PVar "mctx") PWild) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel")) (EBinOp "+" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1)))))
(DTypeSig true "exitLevel" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "exitLevel" ((PVar "mctx") PWild) (EBlock (DoLet false false (PVar "outer") (EBinOp "-" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "settleFieldReadsWhere") (EVar "mctx")) (ELam ((PVar "read")) (EBinOp "||" (EApp (EVar "heldReceiverKnown") (EVar "read")) (EApp (EApp (EVar "refReadClosing") (EVar "outer")) (EVar "read")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel")) (EBinOp "-" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1))))) (DoExpr (EApp (EVar "keepFieldReadsMonomorphic") (EVar "mctx"))) (DoExpr (EApp (EVar "keepIndexDiscardsMonomorphic") (EVar "mctx")))))
(DTypeSig false "isRigidCell" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Bool"))))
(DFunDef false "isRigidCell" ((PVar "mctx") (PVar "cell")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidEffvarsRef") "value")))
(DTypeSig true "performEffect" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "EffRow"))) (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "performEffect" ((PVar "mctx") (PVar "cur") (PVar "eff")) (EBlock (DoExpr (EApp (EApp (EVar "recordEffectSites") (EVar "mctx")) (EVar "eff"))) (DoExpr (EApp (EApp (EVar "recordEffect") (EVar "cur")) (EVar "eff")))))
(DTypeSig false "recordEffectSites" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffRow") (TyCon "Unit"))))
(DFunDef false "recordEffectSites" ((PVar "_mctx") (PCon "EffRow" (PList) (PCon "None"))) (ELit LUnit))
(DFunDef false "recordEffectSites" ((PVar "mctx") (PAs "eff" (PCon "EffRow" (PList) (PCon "Some" (PVar "cell"))))) (EMatch (EFieldAccess (EVar "cell") "value") (arm (PCon "EUnbound" PWild PWild) () (EMatch (EFieldAccess (EVar "mctx") "mcLoc") (arm (PCon "Some" (PVar "loc")) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openRowSites")) (EBinOp "::" (ETuple (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value") (EVar "eff") (EVar "loc")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openRowSites") "value")))) (arm (PCon "None") () (ELit LUnit)))) (arm PWild () (EApp (EApp (EVar "recordAtomSites") (EVar "mctx")) (EVar "eff")))))
(DFunDef false "recordEffectSites" ((PVar "mctx") (PVar "eff")) (EApp (EApp (EVar "recordAtomSites") (EVar "mctx")) (EVar "eff")))
(DTypeSig false "recordAtomSites" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffRow") (TyCon "Unit"))))
(DFunDef false "recordAtomSites" ((PVar "mctx") (PVar "eff")) (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "atom")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "effectSiteKey") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value")) (EApp (EVar "atomKey") (EVar "atom")))) (DoLet false false (PVar "sites") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSitesRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSitesRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (ETuple (EApp (EVar "atomAuth") (EVar "atom")) (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "sites"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSitesRef") "value"))))))) (ELit LUnit)) (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "eff")))))
(DTypeSig true "effectSiteKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "effectSiteKey" ((PVar "fn") (PVar "label")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "fn"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ""))))
(DTypeSig false "obligationSiteHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyCon "ObligationSite"))))
(DFunDef false "obligationSiteHere" ((PVar "mctx") (PVar "covering")) (ERecordCreate "ObligationSite" ((fa "osLoc" (EFieldAccess (EVar "mctx") "mcLoc")) (fa "osBody" (EFieldAccess (EVar "mctx") "mcJudged")) (fa "osFn" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value")) (fa "osCovering" (EVar "covering")))))
(DTypeSig false "deferEffectRelation" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit"))))))
(DFunDef false "deferEffectRelation" ((PVar "mctx") (PVar "exact") (PVar "lower") (PVar "upper")) (EApp (EApp (EApp (EApp (EApp (EVar "EffectSolver.recordRelation") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EVar "exact")) (EApp (EApp (EVar "obligationSiteHere") (EVar "mctx")) (EVar "False"))) (EVar "lower")) (EVar "upper")))
(DTypeSig false "unifyIndex" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "unifyIndex" ((PVar "mctx") (PVar "qa") (PVar "qb")) (EApp (EApp (EApp (EApp (EVar "unifyIndexAt") (EVar "mctx")) (EVar "None")) (EVar "qa")) (EVar "qb")))
(DTypeSig false "unifyIndexAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit"))))))
(DFunDef false "unifyIndexAt" ((PVar "mctx") (PVar "label") (PVar "qa") (PVar "qb")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "authNorm") (EVar "qa"))) (DoLet false false (PVar "b") (EApp (EVar "authNorm") (EVar "qb"))) (DoExpr (EMatch (EApp (EApp (EVar "indexOrders") (EVar "a")) (EVar "b")) (arm (PCon "Some" (PVar "orders")) () (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TAuthorityDomain")) (EApp (EApp (EApp (EVar "authorityOrderMsg") (EVar "a")) (EVar "b")) (EVar "orders")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "unifyIndexInOrder") (EVar "mctx")) (EVar "label")) (EVar "a")) (EVar "b")))))))
(DTypeSig false "unifyIndexInOrder" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit"))))))
(DFunDef false "unifyIndexInOrder" ((PVar "mctx") (PVar "label") (PVar "qa") (PVar "qb")) (EMatch (ETuple (EVar "qa") (EVar "qb")) (arm (PTuple (PCon "AVar" (PVar "a")) (PVar "b")) ((GBool (EBinOp "&&" (EApp (EApp (EApp (EVar "flexibleIndex") (EVar "mctx")) (EVar "a")) (EVar "b")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "keptBeside") (EVar "mctx")) (EVar "a")) (EVar "b")))))) (EApp (EApp (EApp (EVar "substituteIndex") (EVar "mctx")) (EVar "a")) (EVar "b"))) (arm (PTuple (PVar "a") (PCon "AVar" (PVar "b"))) ((GBool (EApp (EApp (EApp (EVar "flexibleIndex") (EVar "mctx")) (EVar "b")) (EVar "a")))) (EApp (EApp (EApp (EVar "substituteIndex") (EVar "mctx")) (EVar "b")) (EVar "a"))) (arm (PTuple (PVar "a") (PVar "b")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "wantIndexHalf") (EVar "mctx")) (EVar "label")) (EVar "False")) (EVar "a")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "wantIndexHalf") (EVar "mctx")) (EVar "label")) (EVar "False")) (EVar "b")) (EVar "a")))))))
(DTypeSig false "keptBeside" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Bool")))))
(DFunDef false "keptBeside" ((PVar "mctx") (PVar "cell") (PCon "AVar" (PVar "other"))) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isClosedLevel") (EApp (EVar "authvarLevel") (EVar "cell"))) (EApp (EVar "not") (EApp (EVar "isClosedLevel") (EApp (EVar "authvarLevel") (EVar "other"))))) (EApp (EApp (EVar "flexibleAuthvar") (EVar "mctx")) (EVar "other"))))
(DFunDef false "keptBeside" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "unifyQualifiers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "unifyQualifiers" ((PVar "mctx") (PVar "qa") (PVar "qb")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "authNorm") (EVar "qa"))) (DoLet false false (PVar "b") (EApp (EVar "authNorm") (EVar "qb"))) (DoLet false true (PVar "written") (ELam ((PVar "t")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "authHasVars") (EVar "t"))) (EApp (EVar "not") (EApp (EVar "authIsTop") (EVar "t")))))) (DoExpr (EMatch (EApp (EApp (EVar "orElseOpt") (EApp (EApp (EVar "indexOrders") (EVar "a")) (EVar "b"))) (EApp (EApp (EVar "axesBesidePattern") (EVar "a")) (EVar "b"))) (arm (PCon "Some" (PVar "orders")) ((GBool (EBinOp "&&" (EApp (EVar "written") (EVar "a")) (EApp (EVar "written") (EVar "b"))))) (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TAuthorityDomain")) (EApp (EApp (EApp (EVar "authorityOrderMsg") (EVar "a")) (EVar "b")) (EVar "orders")))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EApp (EVar "keepWholeLabelCandidate") (EVar "mctx")) (EVar "a")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EVar "keepWholeLabelCandidate") (EVar "mctx")) (EVar "b")) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EVar "wantAuthority") (EVar "mctx")) (EVar "qa")) (EVar "qb"))) (DoExpr (EApp (EApp (EApp (EVar "wantAuthority") (EVar "mctx")) (EVar "qb")) (EVar "qa")))))))))
(DTypeSig false "indexOrders" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "indexOrders" ((PVar "a") (PVar "b")) (EMatch (ETuple (EApp (EVar "authOrder") (EVar "a")) (EApp (EVar "authOrder") (EVar "b"))) (arm (PTuple (PCon "Some" (PVar "oa")) (PCon "Some" (PVar "ob"))) ((GBool (EBinOp "/=" (EVar "oa") (EVar "ob")))) (EApp (EVar "Some") (ETuple (EVar "oa") (EVar "ob")))) (arm PWild () (EVar "None"))))
(DTypeSig false "axesBesidePattern" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "axesBesidePattern" ((PVar "a") (PVar "b")) (EMatch (ETuple (EApp (EVar "authDomainTop") (EVar "a")) (EApp (EVar "authOrder") (EVar "a")) (EApp (EVar "authDomainTop") (EVar "b")) (EApp (EVar "authOrder") (EVar "b"))) (arm (PTuple (PCon "PProduct" PWild) PWild PWild (PCon "Some" (PVar "ob"))) () (EApp (EVar "Some") (ETuple (ELit (LString "axes")) (EVar "ob")))) (arm (PTuple PWild (PCon "Some" (PVar "oa")) (PCon "PProduct" PWild) PWild) () (EApp (EVar "Some") (ETuple (EVar "oa") (ELit (LString "axes"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "substituteIndex" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "substituteIndex" ((PVar "mctx") (PVar "cell") (PVar "term")) (EBlock (DoExpr (EIf (EBinOp "&&" (EApp (EVar "authvarIsPattern") (EVar "cell")) (EApp (EVar "not") (EApp (EVar "authIsPattern") (EVar "term")))) (EBlock (DoLet false false (PVar "fixed") (EApp (EApp (EVar "indexOutsidePatterns") (EVar "mctx")) (EVar "term"))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "fixed")) (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "v")) (EIf (EApp (EVar "authvarIsPattern") (EVar "v")) (ELit LUnit) (EApp (EVar "markAuthvarPattern") (EVar "v"))))) (ELit LUnit)) (EApp (EVar "authVars") (EVar "term"))) (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TAuthorityPattern")) (EApp (EVar "patternIndexMsg") (EVar "term")))))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "substituteIndexLinked") (EVar "mctx")) (EVar "cell")) (EVar "term")))))
(DTypeSig false "indexOutsidePatterns" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "Authority")))))
(DFunDef false "indexOutsidePatterns" ((PVar "mctx") (PVar "term")) (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "AVar" (PVar "c")) () (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "authvarIsPattern") (EVar "c"))) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "c"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef") "value")))) (arm (PVar "other") () (EApp (EVar "not") (EApp (EVar "authIsPattern") (EVar "other"))))))) (EApp (EVar "authElements") (EVar "term"))))
(DTypeSig false "substituteIndexLinked" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "substituteIndexLinked" ((PVar "mctx") (PVar "cell") (PVar "term")) (EBlock (DoLet false false (PVar "level") (EApp (EVar "authvarLevel") (EVar "cell"))) (DoExpr (EIf (EApp (EVar "isClosedLevel") (EVar "level")) (EApp (EApp (EApp (EVar "reportClosedVariable") (EVar "mctx")) (EApp (EVar "authvarId") (EVar "cell"))) (EApp (EVar "authvarName") (EVar "cell"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "lowerAuthLevels") (EVar "mctx")) (EVar "level")) (EVar "term"))) (DoExpr (EIf (EApp (EVar "authHasVars") (EVar "term")) (ELit LUnit) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "indexSubstitutedRef")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "authvarId") (EVar "cell"))) (ELit LUnit)) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "indexSubstitutedRef") "value"))))) (DoExpr (EApp (EApp (EVar "linkAuthvar") (EVar "cell")) (EVar "term")))))
(DTypeSig false "flexibleIndex" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Bool")))))
(DFunDef false "flexibleIndex" ((PVar "mctx") (PVar "cell") (PVar "other")) (EBinOp "&&" (EApp (EApp (EVar "flexibleAuthvar") (EVar "mctx")) (EVar "cell")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EBinOp "==" (EApp (EVar "authvarId") (EVar "c")) (EApp (EVar "authvarId") (EVar "cell"))))) (EApp (EVar "authVars") (EVar "other"))))))
(DTypeSig false "flexibleAuthvar" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool"))))
(DFunDef false "flexibleAuthvar" ((PVar "mctx") (PVar "cell")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef") "value"))))
(DTypeSig false "unifyRow" (TyFun (TyCon "DynCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "unifyRow" ((PVar "dyn") (PVar "r1") (PVar "r2")) (EApp (EApp (EApp (EVar "unifyRowN") (EVar "dyn")) (EApp (EVar "effrowNorm") (EVar "r1"))) (EApp (EVar "effrowNorm") (EVar "r2"))))
(DTypeSig false "unifyRowN" (TyFun (TyCon "DynCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "unifyRowN" ((PVar "dyn") (PVar "r1") (PVar "r2")) (EIf (EBinOp "||" (EApp (EVar "rowHasSummary") (EVar "r1")) (EApp (EVar "rowHasSummary") (EVar "r2"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "deferEffectRelation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "False")) (EVar "r1")) (EVar "r2"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "deferEffectRelation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "False")) (EVar "r2")) (EVar "r1")))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "rowTailIsJoin") (EVar "r1")) (EApp (EVar "rowTailIsJoin") (EVar "r2"))) (EApp (EApp (EVar "rowHasRigid") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "r1"))) (EApp (EApp (EVar "rowHasRigid") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "r2"))) (EApp (EApp (EApp (EApp (EVar "unifyJoinRows") (EVar "dyn")) (EVar "False")) (EVar "r1")) (EVar "r2")) (EApp (EApp (EApp (EVar "unifyRowPlain") (EVar "dyn")) (EVar "r1")) (EVar "r2")))))
(DTypeSig false "rowHasRigid" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffRow") (TyCon "Bool"))))
(DFunDef false "rowHasRigid" ((PVar "mctx") (PVar "row")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "Map.isEmpty") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidEffvarsRef") "value"))) (EApp (EApp (EVar "anyList") (EApp (EVar "isRigidCell") (EVar "mctx"))) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EVar "row"))))))
(DTypeSig false "rowTailIsJoin" (TyFun (TyCon "EffRow") (TyCon "Bool")))
(DFunDef false "rowTailIsJoin" ((PCon "EffRow" PWild (PCon "Some" (PVar "c")))) (EApp (EVar "isJoinCell") (EVar "c")))
(DFunDef false "rowTailIsJoin" ((PCon "EffRow" PWild (PCon "None"))) (EVar "False"))
(DTypeSig false "unifyJoinRows" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit"))))))
(DFunDef false "unifyJoinRows" ((PVar "dyn") (PVar "isIndex") (PVar "r1") (PVar "r2")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "dyn") "dcModule")) (DoLet false false (PVar "fa") (EApp (EVar "rowFlat") (EVar "r1"))) (DoLet false false (PVar "fb") (EApp (EVar "rowFlat") (EVar "r2"))) (DoLet false false (PVar "ma") (EApp (EVar "snd") (EVar "fa"))) (DoLet false false (PVar "mb") (EApp (EVar "snd") (EVar "fb"))) (DoLet false false (PVar "idsA") (EApp (EVar "cellIdSet") (EVar "ma"))) (DoLet false false (PVar "idsB") (EApp (EVar "cellIdSet") (EVar "mb"))) (DoLet false false (PVar "common") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "c"))) (EVar "idsB")))) (EVar "ma"))) (DoLet false false (PVar "cflex") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "isRigidCell") (EVar "mctx")) (EVar "c"))))) (EVar "common"))) (DoLet false false (PVar "onlyA") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "c"))) (EVar "idsB"))))) (EVar "ma"))) (DoLet false false (PVar "onlyB") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "c"))) (EVar "idsA"))))) (EVar "mb"))) (DoLet false false (PVar "rigidA") (EApp (EApp (EVar "filterList") (EApp (EVar "isRigidCell") (EVar "mctx"))) (EVar "onlyA"))) (DoLet false false (PVar "flexA") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "isRigidCell") (EVar "mctx")) (EVar "c"))))) (EVar "onlyA"))) (DoLet false false (PVar "rigidB") (EApp (EApp (EVar "filterList") (EApp (EVar "isRigidCell") (EVar "mctx"))) (EVar "onlyB"))) (DoLet false false (PVar "flexB") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "isRigidCell") (EVar "mctx")) (EVar "c"))))) (EVar "onlyB"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EVar "isIndex") (EApp (EVar "isEmptyL") (EVar "flexA"))) (EApp (EVar "isEmptyL") (EVar "flexB"))) (EApp (EVar "isEmptyL") (EVar "cflex"))) (EApp (EApp (EApp (EVar "unifyIndexAtomAuthorities") (EVar "mctx")) (EApp (EVar "fst") (EVar "fa"))) (EApp (EVar "fst") (EVar "fb"))) (ELit LUnit))) (DoLet false false (PVar "dA") (EApp (EApp (EVar "atomsDiff") (EApp (EVar "fst") (EVar "fa"))) (EApp (EVar "fst") (EVar "fb")))) (DoLet false false (PVar "dB") (EApp (EApp (EVar "atomsDiff") (EApp (EVar "fst") (EVar "fb"))) (EApp (EVar "fst") (EVar "fa")))) (DoLet false false (PVar "onlyRigid") (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "flexA")) (EApp (EVar "isEmptyL") (EVar "flexB"))) (EApp (EVar "isEmptyL") (EVar "cflex")))) (DoExpr (EIf (EApp (EVar "not") (EBinOp "&&" (EVar "onlyRigid") (EApp (EApp (EApp (EVar "fixesHeadRow") (EVar "dyn")) (ETuple (EVar "dA") (EVar "rigidA"))) (ETuple (EVar "dB") (EVar "rigidB"))))) (EBlock (DoLet false false (PVar "bindC") (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "cflex")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "rigidA")) (EApp (EVar "isEmptyL") (EVar "flexB"))) (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "rigidB")) (EApp (EVar "isEmptyL") (EVar "flexA")))) (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "dA")) (EApp (EVar "isEmptyL") (EVar "flexB")))) (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "dB")) (EApp (EVar "isEmptyL") (EVar "flexA")))))) (DoLet false false (PVar "useV3") (EBinOp "||" (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "flexA")) (EApp (EVar "isNonEmptyL") (EVar "flexB"))) (EVar "bindC"))) (DoLet false false (PVar "v3s") (EIf (EVar "useV3") (EListLit (EApp (EApp (EVar "freshEffvarAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EVar "minLevelOf") (EBinOp "++" (EBinOp "++" (EVar "flexA") (EVar "flexB")) (EVar "cflex"))))) (EListLit))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "rigidA")) (EApp (EVar "isEmptyL") (EVar "flexB"))) (EApp (EVar "not") (EVar "bindC"))) (EApp (EApp (EApp (EApp (EVar "joinMismatch") (EVar "mctx")) (EVar "isIndex")) (EVar "fa")) (EVar "fb")) (ELit LUnit))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "rigidB")) (EApp (EVar "isEmptyL") (EVar "flexA"))) (EApp (EVar "not") (EVar "bindC"))) (EApp (EApp (EApp (EApp (EVar "joinMismatch") (EVar "mctx")) (EVar "isIndex")) (EVar "fa")) (EVar "fb")) (ELit LUnit))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "dA")) (EApp (EVar "isEmptyL") (EVar "flexB"))) (EApp (EVar "not") (EVar "bindC"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "joinSideCheck") (EVar "mctx")) (EVar "isIndex")) (EVar "dA")) (EVar "dB")) (EApp (EVar "fst") (EVar "fa"))) (EApp (EVar "fst") (EVar "fb"))) (ELit LUnit))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "dB")) (EApp (EVar "isEmptyL") (EVar "flexA"))) (EApp (EVar "not") (EVar "bindC"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "joinSideCheck") (EVar "mctx")) (EVar "isIndex")) (EVar "dB")) (EVar "dA")) (EApp (EVar "fst") (EVar "fb"))) (EApp (EVar "fst") (EVar "fa"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "bindEach") (EVar "mctx")) (EVar "flexA")) (EApp (EApp (EApp (EVar "rowOfMembers") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "dB")) (EBinOp "++" (EVar "v3s") (EVar "rigidB"))))) (DoExpr (EApp (EApp (EApp (EVar "bindEach") (EVar "mctx")) (EVar "flexB")) (EApp (EApp (EApp (EVar "rowOfMembers") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "dA")) (EBinOp "++" (EVar "v3s") (EVar "rigidA"))))) (DoExpr (EIf (EVar "bindC") (EApp (EApp (EApp (EVar "bindEach") (EVar "mctx")) (EVar "cflex")) (EApp (EApp (EApp (EVar "rowOfMembers") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "atomsUnion") (EVar "dA")) (EVar "dB"))) (EBinOp "++" (EBinOp "++" (EVar "v3s") (EVar "rigidA")) (EVar "rigidB")))) (ELit LUnit))) (DoExpr (EMatch (EVar "v3s") (arm (PCons (PVar "v3") PWild) () (EApp (EApp (EApp (EVar "recordAbsorptions") (EVar "mctx")) (EBinOp "++" (EVar "dA") (EVar "dB"))) (EVar "v3"))) (arm (PList) () (ELit LUnit))))) (ELit LUnit)))))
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
(DTypeSig false "joinSideCheck" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "Unit"))))))))
(DFunDef false "joinSideCheck" ((PVar "mctx") (PCon "True") (PVar "dOpen") PWild (PVar "lOpen") (PVar "lClosed")) (EApp (EApp (EApp (EApp (EApp (EVar "indexRowEqCheck") (EVar "mctx")) (EApp (EApp (EApp (EVar "indexAtomsCovered") (EVar "mctx")) (EVar "dOpen")) (EVar "lClosed"))) (EListLit)) (EVar "lOpen")) (EVar "lClosed")))
(DFunDef false "joinSideCheck" ((PVar "mctx") (PCon "False") PWild PWild (PVar "lOpen") (PVar "lClosed")) (EApp (EApp (EApp (EVar "effectLeakCheck") (EVar "mctx")) (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "lOpen")) (EVar "lClosed"))) (EVar "lClosed")))
(DTypeSig false "joinMismatch" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyCon "Unit"))))))
(DFunDef false "joinMismatch" ((PVar "mctx") (PVar "isIndex") (PVar "fa") (PVar "fb")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "renderFlatRow") (EVar "fa"))) (DoLet false false (PVar "b") (EApp (EVar "renderFlatRow") (EVar "fb"))) (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EIf (EVar "isIndex") (EVar "TEffectIndexMismatch") (EVar "TEffectLeak"))) (EMatch (ETuple (EApp (EVar "snd") (EVar "fa")) (EApp (EVar "snd") (EVar "fb"))) (arm (PTuple PWild (PList)) () (EApp (EApp (EVar "closedJoinMismatchMsg") (EVar "a")) (EVar "b"))) (arm (PTuple (PList) PWild) () (EApp (EApp (EVar "closedJoinMismatchMsg") (EVar "b")) (EVar "a"))) (arm PWild () (EApp (EApp (EVar "joinMismatchMsg") (EVar "a")) (EVar "b"))))))))
(DTypeSig false "unifyRowPlain" (TyFun (TyCon "DynCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "unifyRowPlain" ((PVar "dyn") (PCon "EffRow" (PVar "l1") (PCon "Some" (PVar "v1"))) (PCon "EffRow" (PVar "l2") (PCon "Some" (PVar "v2")))) (EIf (EBinOp "==" (EApp (EVar "effvarId") (EVar "v1")) (EApp (EVar "effvarId") (EVar "v2"))) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EVar "atomsUnion") (EApp (EApp (EVar "atomsDiff") (EVar "l1")) (EVar "l2"))) (EApp (EApp (EVar "atomsDiff") (EVar "l2")) (EVar "l1")))) (DoExpr (EMatch (EVar "missing") (arm (PList) () (ELit LUnit)) (arm PWild () (EIf (EApp (EApp (EVar "isRigidCell") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "v1")) (EApp (EApp (EApp (EVar "pushTypeError") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "TEffectLaunder")) (EBinOp "++" (EBinOp "++" (ELit (LString "a caller-chosen effect row cannot be required to contain <")) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "missing")))) (ELit (LString ">; declare those effects as labels beside the row variable")))) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "freshEffvarAt") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EApp (EVar "effvarLevel") (EVar "v1")))) (DoExpr (EApp (EApp (EApp (EVar "bindRow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "v1")) (EApp (EApp (EVar "EffRow") (EVar "missing")) (EApp (EVar "Some") (EVar "next"))))) (DoExpr (EApp (EApp (EApp (EVar "recordAbsorptions") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "missing")) (EVar "next"))))))))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "v3") (EApp (EApp (EVar "freshEffvarAt") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EApp (EApp (EVar "minI") (EApp (EVar "effvarLevel") (EVar "v1"))) (EApp (EVar "effvarLevel") (EVar "v2"))))) (DoLet false false (PVar "d21") (EApp (EApp (EVar "atomsDiff") (EVar "l2")) (EVar "l1"))) (DoLet false false (PVar "d12") (EApp (EApp (EVar "atomsDiff") (EVar "l1")) (EVar "l2"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "isRigidCell") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "v1")) (EApp (EApp (EVar "isRigidCell") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "v2"))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "rigidEffvarsRef")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "effvarId") (EVar "v3"))) (ELit LUnit)) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "rigidEffvarsRef") "value"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "bindRow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "v1")) (EApp (EApp (EVar "EffRow") (EVar "d21")) (EApp (EVar "Some") (EVar "v3"))))) (DoExpr (EApp (EApp (EApp (EVar "bindRow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "v2")) (EApp (EApp (EVar "EffRow") (EVar "d12")) (EApp (EVar "Some") (EVar "v3"))))) (DoExpr (EApp (EApp (EApp (EVar "recordAbsorptions") (EFieldAccess (EVar "dyn") "dcModule")) (EBinOp "++" (EVar "d21") (EVar "d12"))) (EVar "v3")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "unifyRowPlain" ((PVar "dyn") (PCon "EffRow" (PVar "l1") (PCon "Some" (PVar "v1"))) (PCon "EffRow" (PVar "l2") (PCon "None"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "effectLeakCheck") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EVar "l1")) (EVar "l2"))) (EVar "l2"))) (DoExpr (EApp (EApp (EApp (EVar "bindRow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "v1")) (EApp (EApp (EVar "EffRow") (EApp (EApp (EVar "atomsDiff") (EVar "l2")) (EVar "l1"))) (EVar "None"))))))
(DFunDef false "unifyRowPlain" ((PVar "dyn") (PCon "EffRow" (PVar "l1") (PCon "None")) (PCon "EffRow" (PVar "l2") (PCon "Some" (PVar "v2")))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "effectLeakCheck") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EVar "l2")) (EVar "l1"))) (EVar "l1"))) (DoExpr (EApp (EApp (EApp (EVar "bindRow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "v2")) (EApp (EApp (EVar "EffRow") (EApp (EApp (EVar "atomsDiff") (EVar "l1")) (EVar "l2"))) (EVar "None"))))))
(DFunDef false "unifyRowPlain" ((PVar "dyn") (PCon "EffRow" (PVar "l1") (PCon "None")) (PCon "EffRow" (PVar "l2") (PCon "None"))) (EApp (EApp (EApp (EVar "closedRowEqCheck") (EVar "dyn")) (EVar "l1")) (EVar "l2")))
(DTypeSig false "unifyIndexRow" (TyFun (TyCon "DynCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "unifyIndexRow" ((PVar "dyn") (PVar "r1") (PVar "r2")) (EApp (EApp (EApp (EVar "unifyIndexRowN") (EVar "dyn")) (EApp (EVar "effrowNorm") (EVar "r1"))) (EApp (EVar "effrowNorm") (EVar "r2"))))
(DTypeSig true "equateIndices" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "equateIndices" ((PVar "dyn") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EApp (EVar "eachIndexPair") (EApp (EVar "equateRows") (EVar "dyn"))) (EApp (EVar "equateAuthorities") (EFieldAccess (EVar "dyn") "dcModule"))) (EVar "a")) (EVar "b")))
(DTypeSig false "equateAuthorities" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "equateAuthorities" ((PVar "mctx") (PVar "p") (PVar "q")) (EBlock (DoLet false true (PVar "solves") (ELam ((PVar "term")) (ELam ((PVar "other")) (EMatch (EApp (EVar "authNorm") (EVar "term")) (arm (PCon "AVar" (PVar "cell")) () (EBinOp "&&" (EApp (EApp (EApp (EVar "flexibleIndex") (EVar "mctx")) (EVar "cell")) (EVar "other")) (EApp (EVar "not") (EApp (EVar "isClosedLevel") (EApp (EVar "authvarLevel") (EVar "cell")))))) (arm PWild () (EVar "False")))))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "solves") (EVar "p")) (EApp (EVar "authNorm") (EVar "q"))) (EApp (EApp (EVar "solves") (EVar "q")) (EApp (EVar "authNorm") (EVar "p")))) (EApp (EApp (EApp (EVar "unifyIndex") (EVar "mctx")) (EVar "p")) (EVar "q")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "absorbElements") (EVar "mctx")) (EVar "p")) (EVar "q"))) (DoExpr (EApp (EApp (EApp (EVar "absorbElements") (EVar "mctx")) (EVar "q")) (EVar "p"))))))))
(DTypeSig false "absorbElements" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "absorbElements" ((PVar "mctx") (PVar "variable") (PVar "joined")) (EMatch (ETuple (EApp (EVar "authNorm") (EVar "variable")) (EApp (EVar "authNorm") (EVar "joined"))) (arm (PTuple (PCon "AVar" (PVar "cell")) (PCon "AJoin" (PVar "members"))) ((GBool (EBinOp "&&" (EApp (EApp (EVar "flexibleAuthvar") (EVar "mctx")) (EVar "cell")) (EApp (EVar "not") (EBinOp "||" (EApp (EVar "isClosedLevel") (EApp (EVar "authvarLevel") (EVar "cell"))) (EApp (EVar "authvarIsPattern") (EVar "cell"))))))) (EBlock (DoLet false true (PVar "isCell") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "AVar" (PVar "c")) () (EBinOp "==" (EApp (EVar "authvarId") (EVar "c")) (EApp (EVar "authvarId") (EVar "cell")))) (arm PWild () (EVar "False"))))) (DoLet false false (PVar "others") (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EApp (EVar "not") (EApp (EVar "isCell") (EVar "m"))))) (EVar "members"))) (DoLet false false (PVar "rest") (EApp (EVar "Ref") (EApp (EApp (EApp (EApp (EApp (EVar "AUnbound") (EApp (EApp (EVar "newEffvarId") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EApp (EVar "authvarLevel") (EVar "cell"))) (EApp (EVar "authvarDomain") (EVar "cell"))) (EVar "False")) (EApp (EApp (EMethodRef "map") (EVar "withoutBound")) (EApp (EVar "authvarBinder") (EVar "cell")))))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "anyList") (EVar "isCell")) (EVar "members")) (EApp (EVar "isNone") (EApp (EApp (EVar "indexOrders") (EVar "variable")) (EVar "joined")))) (EApp (EApp (EApp (EVar "substituteIndexLinked") (EVar "mctx")) (EVar "cell")) (EApp (EVar "authJoinAll") (EBinOp "::" (EApp (EVar "AVar") (EVar "rest")) (EVar "others")))) (ELit LUnit))))) (arm PWild () (ELit LUnit))))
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
(DTypeSig false "authElements" (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "Authority"))))
(DFunDef false "authElements" ((PVar "q")) (EMatch (EApp (EVar "authNorm") (EVar "q")) (arm (PCon "AJoin" (PVar "members")) () (EVar "members")) (arm (PVar "other") () (EListLit (EVar "other")))))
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
(DFunDef false "indexRowEqCheck" ((PVar "mctx") PWild PWild (PVar "l1") (PVar "l2")) (EBlock (DoLet false false (PVar "here") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TEffectIndexMismatch")) (EApp (EApp (EApp (EVar "indexRowMismatchMsg") (EVar "here")) (EVar "l1")) (EVar "l2"))))))
(DTypeSig true "effectLeakCheck" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "Unit")))))
(DFunDef false "effectLeakCheck" ((PVar "mctx") (PVar "escaping") (PVar "bound")) (EApp (EApp (EApp (EApp (EVar "effectLeakIn") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value")) (EVar "escaping")) (EVar "bound")))
(DTypeSig true "effectLeakIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "Unit"))))))
(DFunDef false "effectLeakIn" ((PVar "_mctx") (PVar "_fn") (PList) (PVar "_bound")) (ELit LUnit))
(DFunDef false "effectLeakIn" ((PVar "mctx") (PVar "fn") (PVar "escaping") (PVar "bound")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelp") (EVar "mctx")) (EVar "TEffectLeak")) (EApp (EApp (EApp (EVar "effectLeakMsg") (EVar "mctx")) (EVar "bound")) (EVar "escaping"))) (EApp (EApp (EApp (EVar "wholeLabelCause") (EVar "mctx")) (EVar "fn")) (EVar "escaping"))))
(DTypeSig true "keepWholeLabelRead" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Unit")))))))
(DFunDef false "keepWholeLabelRead" ((PVar "mctx") (PVar "fn") (PVar "at") (PVar "cell") (PVar "lower")) (EIf (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "authUnknownTextVars") (EApp (EVar "authvarDomain") (EVar "cell"))) (EVar "lower"))) (EApp (EApp (EVar "keepReadAt") (EVar "mctx")) (EApp (EApp (EApp (EVar "readingOf") (EVar "fn")) (EVar "at")) (EVar "cell"))) (ELit LUnit)))
(DTypeSig true "keepUnheldRead" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyFun (TyCon "String") (TyCon "Unit"))))))))
(DFunDef false "keepUnheldRead" ((PVar "mctx") (PVar "fn") (PVar "at") (PVar "cell") (PVar "lower") (PVar "domain")) (EBlock (DoLet false false (PVar "refusal") (EApp (EApp (EVar "findMap") (ELam ((PVar "pair")) (EApp (EApp (EVar "authorityPathRefusal") (EApp (EVar "fst") (EVar "pair"))) (EApp (EVar "snd") (EVar "pair"))))) (EApp (EVar "authUnheldTexts") (EVar "lower")))) (DoLet false false (PVar "read") (EApp (EApp (EApp (EVar "readingOf") (EVar "fn")) (EVar "at")) (EVar "cell"))) (DoExpr (EMatch (EVar "refusal") (arm (PCon "Some" (PVar "why")) () (EApp (EApp (EVar "keepReadAt") (EVar "mctx")) (ERecordUpdate (EVar "read") ((fa "wrWhy" (EApp (EVar "Some") (EVar "why"))) (fa "wrLabel" (EApp (EVar "binderLabelName") (EVar "domain"))))))) (arm (PCon "None") () (ELit LUnit))))))
(DTypeSig false "binderLabelName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "binderLabelName" ((PVar "domain")) (EMatch (EApp (EVar "reverseL") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "@"))) (EVar "domain"))) (arm (PCons (PVar "written") (PCons PWild PWild)) () (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "*"))) (EVar "written")) (arm (PCons (PVar "name") PWild) ((GBool (EApp (EVar "plainWord") (EVar "name")))) (EVar "name")) (arm PWild () (ELit (LString ""))))) (arm PWild () (ELit (LString "")))))
(DTypeSig false "plainWord" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "plainWord" ((PVar "s")) (EMatch (ETuple (EApp (EApp (EVar "splitOnChar") (ELit (LChar " "))) (EVar "s")) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "\""))) (EVar "s"))) (arm (PTuple (PList PWild) (PList PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "keepWholeLabelCandidate" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "keepWholeLabelCandidate" ((PVar "mctx") (PCon "AVar" (PVar "cell")) (PVar "lower")) (EIf (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "authOpenTextVars") (EApp (EVar "authvarDomain") (EVar "cell"))) (EVar "lower"))) (EBlock (DoLet false false (PVar "read") (EApp (EApp (EApp (EVar "readingOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value")) (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "cell"))) (DoExpr (EApp (EApp (EVar "keepReadAt") (EVar "mctx")) (ERecordUpdate (EVar "read") ((fa "wrAwaited" (EApp (EVar "Some") (EVar "cell")))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "keepWholeLabelCandidate" (PWild PWild PWild) (ELit LUnit))
(DTypeSig false "readingOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "WholeLabelRead")))))
(DFunDef false "readingOf" ((PVar "fn") (PVar "at") (PVar "cell")) (ERecordCreate "WholeLabelRead" ((fa "wrFn" (EVar "fn")) (fa "wrOrder" (EApp (EVar "orderKey") (EApp (EVar "authvarDomain") (EVar "cell")))) (fa "wrLabel" (ELit (LString ""))) (fa "wrWhy" (EVar "None")) (fa "wrLoc" (EVar "at")) (fa "wrDeclared" (EVar "None")) (fa "wrAwaited" (EVar "None")))))
(DTypeSig false "keepReadAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WholeLabelRead") (TyCon "Unit"))))
(DFunDef false "keepReadAt" ((PVar "mctx") (PVar "read")) (EBlock (DoLet false false (PTuple (PVar "open") (PVar "reads")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "wholeLabelReads") "value")) (DoLet false false (PVar "key") (EApp (EVar "locKey") (EFieldAccess (EVar "read") "wrLoc"))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "reads")) (EFieldAccess (EVar "read") "wrAwaited")) (arm (PTuple (PCon "None") PWild) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "wholeLabelReads")) (ETuple (EBinOp "::" (EVar "key") (EVar "open")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "read")) (EVar "reads"))))) (arm (PTuple (PCon "Some" (PVar "held")) (PCon "None")) ((GBool (EApp (EVar "isSome") (EFieldAccess (EVar "held") "wrAwaited")))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "wholeLabelReads")) (ETuple (EVar "open") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "read")) (EVar "reads"))))) (arm PWild () (ELit LUnit))))))
(DTypeSig true "readConfirmed" (TyFun (TyCon "WholeLabelRead") (TyApp (TyCon "Option") (TyCon "Bool"))))
(DFunDef false "readConfirmed" ((PVar "read")) (EMatch (EFieldAccess (EVar "read") "wrAwaited") (arm (PCon "None") () (EApp (EVar "Some") (EVar "True"))) (arm (PCon "Some" (PVar "cell")) () (EMatch (EApp (EVar "authNorm") (EApp (EVar "AVar") (EVar "cell"))) (arm (PCon "AVar" PWild) () (EVar "None")) (arm (PVar "solved") () (EApp (EVar "Some") (EApp (EVar "authIsTop") (EVar "solved"))))))))
(DTypeSig true "wholeLabelCause" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))))
(DFunDef false "wholeLabelCause" ((PVar "mctx") (PVar "fn") (PVar "escaping")) (EBlock (DoLet false false (PVar "wholes") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "atom")) (EApp (EVar "authIsTop") (EApp (EVar "atomAuth") (EVar "atom"))))) (EVar "escaping"))) (DoLet false true (PVar "names") (ELam ((PVar "read")) (ELam ((PVar "atom")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "authOrder") (EApp (EVar "atomAuth") (EVar "atom"))) (EApp (EVar "Some") (EFieldAccess (EVar "read") "wrOrder"))) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "read") "wrLabel") (ELit (LString ""))) (EBinOp "==" (EApp (EVar "labelKeyName") (EApp (EVar "atomKey") (EVar "atom"))) (EFieldAccess (EVar "read") "wrLabel"))))))) (DoLet false true (PVar "about") (ELam ((PVar "read")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "readConfirmed") (EVar "read")) (EApp (EVar "Some") (EVar "True"))) (EApp (EApp (EVar "anyList") (EApp (EVar "names") (EVar "read"))) (EVar "wholes"))))) (DoLet false false (PTuple PWild (PVar "table")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "wholeLabelReads") "value")) (DoLet false false (PVar "reads") (EApp (EApp (EMethodRef "filter") (EVar "about")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "key")) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "table")))) (EApp (EVar "omKeys") (EVar "table"))))) (DoLet false false (PVar "chosen") (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "read")) (EBinOp "==" (EFieldAccess (EVar "read") "wrFn") (EVar "fn")))) (EVar "reads")) (arm (PCon "None") () (EApp (EApp (EApp (EMethodRef "fold") (EVar "earlierRead")) (EVar "None")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "read")) (EBinOp "/=" (EFieldAccess (EVar "read") "wrDeclared") (EApp (EVar "Some") (EVar "True"))))) (EVar "reads")))) (arm (PVar "own") () (EVar "own")))) (DoExpr (EMatch (EVar "chosen") (arm (PCon "Some" (PVar "read")) () (EMatch (EFieldAccess (EVar "read") "wrWhy") (arm (PCon "Some" (PVar "why")) () (EApp (EApp (EApp (EVar "authorityUnheldCause") (EFieldAccess (EVar "read") "wrFn")) (EVar "why")) (EFieldAccess (EVar "read") "wrLoc"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "authorityWholeLabelCause") (EFieldAccess (EVar "read") "wrFn")) (EFieldAccess (EVar "read") "wrOrder")) (EFieldAccess (EVar "read") "wrLoc"))))) (arm (PCon "None") () (ELit (LString "")))))))
(DTypeSig false "earlierRead" (TyFun (TyApp (TyCon "Option") (TyCon "WholeLabelRead")) (TyFun (TyCon "WholeLabelRead") (TyApp (TyCon "Option") (TyCon "WholeLabelRead")))))
(DFunDef false "earlierRead" ((PCon "None") (PVar "read")) (EApp (EVar "Some") (EVar "read")))
(DFunDef false "earlierRead" ((PCon "Some" (PVar "best")) (PVar "read")) (ELetGroup ((lgb "lineOf" (clause ((PVar "r")) (EMatch (EFieldAccess (EVar "r") "wrLoc") (arm (PCon "Some" (PCon "Loc" PWild (PVar "line") PWild PWild PWild)) () (EVar "line")) (arm (PCon "None") () (ELit (LInt 0))))))) (EIf (EBinOp "<" (EApp (EVar "lineOf") (EVar "read")) (EApp (EVar "lineOf") (EVar "best"))) (EApp (EVar "Some") (EVar "read")) (EApp (EVar "Some") (EVar "best")))))
(DTypeSig false "closedRowEqCheck" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "Unit")))))
(DFunDef false "closedRowEqCheck" ((PVar "dyn") (PVar "l1") (PVar "l2")) (EMatch (ETuple (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EVar "l1")) (EVar "l2")) (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")) (EVar "l2")) (EVar "l1"))) (arm (PTuple (PList) (PList)) () (ELit LUnit)) (arm PWild () (EBlock (DoLet false false (PVar "here") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "currentModuleRef") "value")) (DoExpr (EIf (EFieldAccess (EVar "dyn") "dcNonCovariant") (EApp (EApp (EApp (EVar "pushTypeError") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "TEffectParamVariance")) (EApp (EApp (EApp (EVar "paramVarianceMismatchMsg") (EVar "here")) (EVar "l1")) (EVar "l2"))) (EApp (EApp (EApp (EVar "pushTypeError") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "TEffectLeak")) (EApp (EApp (EApp (EVar "closedRowMismatchMsg") (EVar "here")) (EVar "l1")) (EVar "l2")))))))))
(DTypeSig true "effectLeakMsg" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))))
(DFunDef false "effectLeakMsg" ((PVar "mctx") (PVar "bound") (PVar "extras")) (EBlock (DoLet false false (PVar "gctx") (EFieldAccess (EVar "mctx") "mcGraph")) (DoLet false false (PVar "here") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (DoLet false false (PVar "render") (EIf (EApp (EVar "ioJoinIsNarrowed") (EVar "gctx")) (EVar "renderAtomsListed") (EVar "renderAtoms"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "performs <")) (EApp (EVar "$core.display") (EApp (EVar "render") (EApp (EVar "atomsAsWritten") (EVar "extras"))))) (ELit (LString "> where only <"))) (EApp (EVar "$core.display") (EApp (EVar "render") (EVar "bound")))) (ELit (LString "> is allowed"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "ioJoinClause") (EVar "gctx")) (EVar "bound")) (EVar "extras")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EApp (EVar "sharedLabelClause") (EVar "here")) (ELit (LString "performed one"))) (EVar "extras")) (ELit (LString "allowed one"))) (EVar "bound")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "pathRefusalClause") (EVar "extras")) (EVar "bound")))) (ELit (LString ""))))))
(DTypeSig false "ioJoinClause" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))))
(DFunDef false "ioJoinClause" ((PVar "gctx") (PVar "bound") (PVar "extras")) (EBlock (DoLet false false (PVar "join") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcIoJoin")) (DoLet false false (PVar "holdsJoin") (EIf (EApp (EVar "isEmptyL") (EVar "join")) (EApp (EVar "isEmptyL") (EVar "bound")) (EApp (EVar "isEmptyL") (EApp (EApp (EVar "atomsDiff") (EVar "join")) (EBinOp "++" (EVar "bound") (EVar "extras")))))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "ioJoinIsNarrowed") (EVar "gctx")) (EVar "holdsJoin")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; `IO` on `")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcIoJoinProfile"))) (ELit (LString "` is <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "join")))) (ELit (LString ">"))) (ELit (LString ""))))))
(DTypeSig false "ioJoinIsNarrowed" (TyFun (TyCon "GraphCtx") (TyCon "Bool")))
(DFunDef false "ioJoinIsNarrowed" ((PVar "gctx")) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EMethodRef "map") (EApp (EVar "atomOfLabel") (EFieldAccess (EFieldAccess (EVar "gctx") "effectDomains") "value"))) (EVar "hostLabels"))) (DoExpr (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcIoJoinProfile") (ELit (LString ""))) (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "atomsDiff") (EVar "full")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcIoJoin")))))))
(DTypeSig true "lowerRowLevels" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "lowerRowLevels" (PWild PWild (PCon "EffRow" (PList) (PCon "None"))) (ELit LUnit))
(DFunDef false "lowerRowLevels" ((PVar "mctx") (PVar "level") (PVar "r")) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "members")) (EApp (EVar "rowFlat") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "lowerMembers") (EVar "mctx")) (EVar "level")) (EVar "members"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "a")) (EApp (EApp (EApp (EVar "lowerAuthLevels") (EVar "mctx")) (EVar "level")) (EApp (EVar "atomAuth") (EVar "a"))))) (ELit LUnit)) (EVar "atoms")))))
(DTypeSig false "lowerMembers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyCon "Unit")))))
(DFunDef false "lowerMembers" ((PVar "mctx") (PVar "level") (PVar "members")) (EApp (EApp (EDictApp "each") (ELam ((PVar "m")) (EMatch (EUnOp "!" (EVar "m")) (arm (PCon "EUnbound" (PVar "id") (PVar "lvl")) () (EIf (EBinOp ">" (EVar "lvl") (EVar "level")) (EApp (EApp (EVar "$setRef") (EVar "m")) (EApp (EApp (EVar "EUnbound") (EVar "id")) (EApp (EApp (EApp (EApp (EApp (EVar "loweredLevel") (EVar "mctx")) (EVar "id")) (EVar "None")) (EVar "lvl")) (EVar "level")))) (ELit LUnit))) (arm PWild () (ELit LUnit))))) (EVar "members")))
(DTypeSig false "freeEffvars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "freeEffvars" ((PVar "mctx") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Link" (PVar "t2")) () (EApp (EApp (EVar "freeEffvars") (EVar "mctx")) (EVar "t2"))) (arm (PCon "Unbound" PWild PWild) () (EListLit)))) (arm (PCon "TCon" PWild PWild) () (EListLit)) (arm (PCon "TRigid" PWild) () (EListLit)) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EBinOp "++" (EApp (EApp (EVar "freeEffvars") (EVar "mctx")) (EVar "a")) (EApp (EApp (EVar "freeEffvars") (EVar "mctx")) (EVar "b")))) (arm (PCon "TFun" (PVar "a") (PVar "r") (PVar "b")) () (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "freeEffvars") (EVar "mctx")) (EVar "a")) (EApp (EApp (EVar "rowFreeEffvars") (EVar "mctx")) (EVar "r"))) (EApp (EApp (EVar "freeEffvars") (EVar "mctx")) (EVar "b")))) (arm (PCon "TEff" (PVar "r")) () (EApp (EApp (EVar "rowFreeEffvars") (EVar "mctx")) (EVar "r"))) (arm (PCon "TQual" (PVar "a") PWild) () (EApp (EApp (EVar "freeEffvars") (EVar "mctx")) (EVar "a"))) (arm (PCon "TAuth" PWild) () (EListLit))))
(DTypeSig false "rowFreeEffvars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffRow") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "rowFreeEffvars" ((PVar "mctx") (PVar "r")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "generalizableEffvar") (EVar "mctx"))) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EVar "r")))))
(DTypeSig false "generalizableEffvar" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "generalizableEffvar" ((PVar "mctx") (PVar "v")) (EMatch (EUnOp "!" (EVar "v")) (arm (PCon "EUnbound" (PVar "id") (PVar "lvl")) () (EIf (EBinOp ">" (EVar "lvl") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EListLit (EVar "id")) (EListLit))) (arm (PCon "ELink" PWild PWild) () (EListLit)) (arm (PCon "EJoin" PWild PWild PWild) () (EListLit)) (arm (PCon "ESummary" PWild PWild PWild) () (EListLit))))
(DTypeSig true "predicateSlotCSlots" (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyCon "CSlot"))))
(DFunDef false "predicateSlotCSlots" ((PVar "slots")) (EApp (EApp (EMethodRef "map") (EVar "predicateSlotCSlot")) (EVar "slots")))
(DTypeSig false "predicateSlotCSlot" (TyFun (TyCon "PredicateSlot") (TyCon "CSlot")))
(DFunDef false "predicateSlotCSlot" ((PVar "slot")) (ERecordCreate "CSlot" ((fa "csIface" (EFieldAccess (EVar "slot") "psIface")) (fa "csId" (EMatch (EFieldAccess (EVar "slot") "psBoundIds") (arm (PCons (PVar "id") PWild) () (EVar "id")) (arm (PList) () (ELit (LInt 0))))))))
(DTypeSig true "predicateSlotArgs" (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "predicateSlotArgs" ((PList)) (EListLit))
(DFunDef false "predicateSlotArgs" ((PCons (PVar "slot") (PVar "rest"))) (EMatch (EFieldAccess (EVar "slot") "psArgs") (arm (PCon "PSArgsUnknown") () (EListLit)) (arm (PCon "PSArgsKnown" (PVar "args")) () (EBinOp "::" (EVar "args") (EApp (EVar "predicateSlotArgs") (EVar "rest"))))))
(DTypeSig true "recordObl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Predicate") (TyFun (TyCon "Int") (TyFun (TyCon "Provenance") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))))
(DFunDef false "recordObl" ((PVar "mctx") (PVar "p") (PVar "originId") (PVar "prov") (PVar "loc")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordOblAt") (EVar "mctx")) (EVar "p")) (EVar "originId")) (EVar "prov")) (EVar "loc")) (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))))
(DTypeSig true "recordOblAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Predicate") (TyFun (TyCon "Int") (TyFun (TyCon "Provenance") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit"))))))))
(DFunDef false "recordOblAt" ((PVar "mctx") (PVar "p") (PVar "originId") (PVar "prov") (PVar "loc") (PVar "scope")) (EApp (EApp (EVar "wPush") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (ERecordCreate "UObligation" ((fa "pred" (EVar "p")) (fa "originId" (EVar "originId")) (fa "prov" (EVar "prov")) (fa "loc" (EVar "loc")) (fa "uoScope" (EVar "scope")) (fa "oblProj" (EVar "OpProjected"))))))
(DTypeSig false "recordAbsorptions" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Unit")))))
(DFunDef false "recordAbsorptions" ((PVar "mctx") (PVar "xs0") (PVar "cell")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "a") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "wPush") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "absorptions")) (ERecordCreate "AbsorptionEvent" ((fa "atom" (EVar "a")) (fa "cell" (EVar "cell")) (fa "loc" (EFieldAccess (EVar "mctx") "mcLoc")))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "captureScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "ScopeId"))))
(DFunDef false "captureScope" ((PVar "mctx") PWild) (EApp (EVar "Scopes.captureScopeCursor") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentScope") "value")))
(DTypeSig true "closeScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "closeScope" ((PVar "mctx") PWild) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentScope")) (EApp (EApp (EVar "Scopes.closeScopeCursor") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentScope") "value"))))
(DTypeSig true "openScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyCon "Unit"))))
(DFunDef false "openScope" ((PVar "mctx") (PVar "sid")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentScope")) (EApp (EVar "Scopes.openScopeCursor") (EVar "sid"))))
(DTypeSig false "loweredLevel" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "loweredLevel" ((PVar "mctx") (PVar "id") (PVar "name") (PVar "old") (PVar "level")) (EIf (EApp (EVar "not") (EApp (EVar "isClosedLevel") (EVar "old"))) (EVar "level") (EIf (EBinOp ">=" (EVar "level") (EApp (EVar "scopeLevel") (EVar "old"))) (EVar "old") (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EVar "reportClosedVariable") (EVar "mctx")) (EVar "id")) (EVar "name"))) (DoExpr (EVar "level"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "reportClosedVariable" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "reportClosedVariable" ((PVar "mctx") (PVar "id") (PVar "name")) (EIf (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedAuthvarsRef") "value")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "escapedExistentialsRef")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (ELit LUnit)) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "escapedExistentialsRef") "value")))) (DoExpr (EApp (EApp (EApp (EVar "pushTypeErrorOnce") (EVar "mctx")) (EVar "TAuthorityEscape")) (EApp (EVar "existentialEscapeMsg") (EVar "name"))))) (EApp (EApp (EApp (EVar "pushTypeErrorOnce") (EVar "mctx")) (EVar "TTypeTooGeneral")) (EApp (EVar "closedVariableMsg") (EVar "name")))))
(DTypeSig true "closeVariables" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "closeVariables" ((PVar "mctx") (PVar "force") (PVar "t0")) (ELetGroup ((lgb "outer" (clause () (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value"))) (lgb "closes" (clause ((PVar "level")) (EBinOp "&&" (EBinOp ">" (EVar "level") (EVar "outer")) (EApp (EVar "not") (EApp (EVar "isClosedLevel") (EVar "level")))))) (lgb "closeAuth" (clause ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") (PVar "level") (PVar "top") (PVar "pat") (PVar "name")) ((GBool (EApp (EVar "closes") (EVar "level")))) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EApp (EApp (EApp (EVar "AUnbound") (EVar "id")) (EApp (EVar "closedLevel") (EVar "level"))) (EVar "top")) (EVar "pat")) (EVar "name")))) (arm PWild () (ELit LUnit))))) (lgb "closeRow" (clause ((PVar "row")) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "members")) (EApp (EVar "rowFlat") (EVar "row"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "m")) (EMatch (EUnOp "!" (EVar "m")) (arm (PCon "EUnbound" (PVar "id") (PVar "level")) ((GBool (EApp (EVar "closes") (EVar "level")))) (EApp (EApp (EVar "$setRef") (EVar "m")) (EApp (EApp (EVar "EUnbound") (EVar "id")) (EApp (EVar "closedLevel") (EVar "level"))))) (arm PWild () (ELit LUnit))))) (EVar "members"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "a")) (EApp (EApp (EDictApp "each") (EVar "closeAuth")) (EApp (EVar "authVars") (EApp (EVar "atomAuth") (EVar "a")))))) (EVar "atoms")))))) (lgb "go" (clause ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Unbound" (PVar "id") (PVar "level")) ((GBool (EApp (EVar "closes") (EVar "level")))) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EVar "Unbound") (EVar "id")) (EApp (EVar "closedLevel") (EVar "level"))))) (arm PWild () (ELit LUnit)))) (arm (POr (PCon "TCon" PWild PWild) (PCon "TRigid" PWild)) () (ELit LUnit)) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EBlock (DoExpr (EApp (EVar "go") (EVar "a"))) (DoExpr (EApp (EVar "go") (EVar "b"))))) (arm (PCon "TFun" (PVar "a") (PVar "r") (PVar "b")) () (EBlock (DoExpr (EApp (EVar "go") (EVar "a"))) (DoExpr (EApp (EVar "closeRow") (EVar "r"))) (DoExpr (EApp (EVar "go") (EVar "b"))))) (arm (PCon "TEff" (PVar "r")) () (EApp (EVar "closeRow") (EVar "r"))) (arm (PCon "TQual" (PVar "a") (PVar "q")) () (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EVar "closeAuth")) (EApp (EVar "authVars") (EVar "q")))) (DoExpr (EApp (EVar "go") (EVar "a"))))) (arm (PCon "TAuth" (PVar "q")) () (EApp (EApp (EDictApp "each") (EVar "closeAuth")) (EApp (EVar "authVars") (EVar "q")))))))) (EBlock (DoExpr (EApp (EVar "closeRow") (EVar "force"))) (DoExpr (EApp (EVar "go") (EVar "t0"))))))
(DTypeSig true "closeDeclared" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyCon "Unit"))))
(DFunDef false "closeDeclared" ((PVar "mctx") (PVar "declared")) (EApp (EApp (EDictApp "each") (EBinOp "<<" (EApp (EApp (EVar "closeVariables") (EVar "mctx")) (EVar "pureRow")) (EVar "snd"))) (EVar "declared")))
(DTypeSig false "tyvarLevel" (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyCon "Int")))
(DFunDef false "tyvarLevel" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Unbound" PWild (PVar "lvl")) () (EVar "lvl")) (arm (PCon "Link" PWild) () (ELit (LInt 0)))))
(DTypeSig true "atDepthOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyFun (TyCon "Unit") (TyVar "a")) (TyVar "a")))))
(DFunDef false "atDepthOf" ((PVar "mctx") (PVar "types") (PVar "run")) (EBlock (DoLet false false (PVar "level") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (DoLet false false (PVar "rows") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "effectCells") (EVar "t")) (EVar "acc")))) (EVar "Map.empty")) (EVar "types"))) (DoLet false false (PVar "auths") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EVar "acc")))) (EVar "Map.empty")) (EVar "types"))) (DoLet false false (PVar "levels") (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundVarLevels")) (EVar "types"))) (EApp (EApp (EMethodRef "map") (EVar "effvarLevel")) (EApp (EVar "IdMap.values") (EVar "rows")))) (EApp (EApp (EMethodRef "map") (EVar "authvarLevel")) (EApp (EVar "IdMap.values") (EVar "auths"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "deepest") (PVar "l")) (EApp (EApp (EMethodRef "max") (EVar "deepest")) (EApp (EVar "scopeLevel") (EVar "l"))))) (EVar "level")) (EVar "levels")))) (DoLet false false (PVar "result") (EApp (EVar "run") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel")) (EVar "level"))) (DoExpr (EVar "result"))))
(DTypeSig false "occursAdjust" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "occursAdjust" ((PVar "mctx") (PVar "id") (PVar "level") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EApp (EApp (EApp (EApp (EVar "occursAdjustVar") (EVar "mctx")) (EVar "id")) (EVar "level")) (EVar "cell"))) (arm (PCon "TCon" PWild PWild) () (ELit LUnit)) (arm (PCon "TRigid" PWild) () (ELit LUnit)) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "occursAdjust") (EVar "mctx")) (EVar "id")) (EVar "level")) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "occursAdjust") (EVar "mctx")) (EVar "id")) (EVar "level")) (EVar "b"))))) (arm (PCon "TFun" (PVar "a") (PVar "r") (PVar "b")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "occursAdjust") (EVar "mctx")) (EVar "id")) (EVar "level")) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EVar "lowerRowLevels") (EVar "mctx")) (EVar "level")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "occursAdjust") (EVar "mctx")) (EVar "id")) (EVar "level")) (EVar "b"))))) (arm (PCon "TEff" (PVar "r")) () (EApp (EApp (EApp (EVar "lowerRowLevels") (EVar "mctx")) (EVar "level")) (EVar "r"))) (arm (PCon "TQual" (PVar "a") (PVar "q")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "lowerAuthLevels") (EVar "mctx")) (EVar "level")) (EVar "q"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "occursAdjust") (EVar "mctx")) (EVar "id")) (EVar "level")) (EVar "a"))))) (arm (PCon "TAuth" (PVar "q")) () (EApp (EApp (EApp (EVar "lowerAuthLevels") (EVar "mctx")) (EVar "level")) (EVar "q")))))
(DTypeSig false "occursAdjustVar" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyCon "Unit"))))))
(DFunDef false "occursAdjustVar" ((PVar "mctx") (PVar "id") (PVar "level") (PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Unbound" (PVar "id2") (PVar "lvl2")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "occursAdjustUnbound") (EVar "mctx")) (EVar "id")) (EVar "level")) (EVar "cell")) (EVar "id2")) (EVar "lvl2"))) (arm (PCon "Link" (PVar "t")) () (EApp (EApp (EApp (EApp (EVar "occursAdjust") (EVar "mctx")) (EVar "id")) (EVar "level")) (EVar "t")))))
(DTypeSig false "occursAdjustUnbound" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit"))))))))
(DFunDef false "occursAdjustUnbound" ((PVar "mctx") (PVar "id") (PVar "level") (PVar "cell") (PVar "id2") (PVar "lvl2")) (EIf (EBinOp "==" (EVar "id2") (EVar "id")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "occursCheckFailed")) (EVar "True"))) (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TInfiniteType")) (EBinOp "++" (EBinOp "++" (ELit (LString "cannot construct an infinite type involving `")) (EApp (EVar "ppMono") (EApp (EVar "TVar") (EVar "cell")))) (ELit (LString "`")))))) (EIf (EBinOp ">" (EVar "lvl2") (EVar "level")) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EVar "Unbound") (EVar "id2")) (EApp (EApp (EApp (EApp (EApp (EVar "loweredLevel") (EVar "mctx")) (EVar "id2")) (EVar "None")) (EVar "lvl2")) (EVar "level")))) (EIf (EVar "otherwise") (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "unify" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "unify" ((PVar "mctx") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "unifyIn") (EApp (EVar "dynFor") (EVar "mctx"))) (EVar "a")) (EVar "b")))
(DTypeSig true "unifyIn" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "unifyIn" ((PVar "dyn") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "unifyN") (EVar "dyn")) (EApp (EVar "normalize") (EVar "a"))) (EApp (EVar "normalize") (EVar "b"))))
(DTypeSig false "unifyN" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TVar" (PVar "c1")) (PCon "TVar" (PVar "c2"))) (EApp (EApp (EApp (EVar "unifyVars") (EVar "dyn")) (EVar "c1")) (EVar "c2")))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TVar" (PVar "c")) (PVar "t")) (EApp (EApp (EApp (EVar "bindVar") (EVar "dyn")) (EVar "c")) (EVar "t")))
(DFunDef false "unifyN" ((PVar "dyn") (PVar "t") (PCon "TVar" (PVar "c"))) (EApp (EApp (EApp (EVar "bindVar") (EVar "dyn")) (EVar "c")) (EVar "t")))
(DFunDef false "unifyN" ((PVar "dyn") (PAs "ta" (PCon "TCon" (PVar "a") (PVar "oa"))) (PAs "tb" (PCon "TCon" (PVar "b") (PVar "ob")))) (EIf (EApp (EApp (EApp (EApp (EVar "sameTyConHead") (EVar "a")) (EVar "oa")) (EVar "b")) (EVar "ob")) (ELit LUnit) (EApp (EApp (EApp (EVar "typeMismatch") (EVar "dyn")) (EVar "ta")) (EVar "tb"))))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TRigid" (PVar "a")) (PCon "TRigid" (PVar "b"))) (EIf (EBinOp "==" (EVar "a") (EVar "b")) (ELit LUnit) (EApp (EApp (EApp (EVar "typeMismatch") (EVar "dyn")) (EApp (EVar "TRigid") (EVar "a"))) (EApp (EVar "TRigid") (EVar "b")))))
(DFunDef false "unifyN" ((PVar "dyn") (PAs "ta" (PCon "TCon" (PVar "a") PWild)) (PAs "tb" (PCon "TRigid" (PVar "b")))) (EIf (EBinOp "==" (EVar "a") (EVar "b")) (ELit LUnit) (EApp (EApp (EApp (EVar "typeMismatch") (EVar "dyn")) (EVar "ta")) (EVar "tb"))))
(DFunDef false "unifyN" ((PVar "dyn") (PAs "ta" (PCon "TRigid" (PVar "a"))) (PAs "tb" (PCon "TCon" (PVar "b") PWild))) (EIf (EBinOp "==" (EVar "a") (EVar "b")) (ELit LUnit) (EApp (EApp (EApp (EVar "typeMismatch") (EVar "dyn")) (EVar "ta")) (EVar "tb"))))
(DFunDef false "unifyN" ((PVar "dyn") (PVar "t1") (PVar "t2")) (EIf (EApp (EApp (EVar "spineHeadsClash") (EVar "t1")) (EVar "t2")) (EApp (EApp (EApp (EVar "typeMismatch") (EVar "dyn")) (EVar "t1")) (EVar "t2")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TApp" (PVar "a1") (PVar "b1")) (PCon "TApp" (PVar "a2") (PVar "b2"))) (EBlock (DoLet false false (PVar "slots") (EApp (EApp (EApp (EVar "unifyHeads") (EVar "dyn")) (EVar "a1")) (EVar "a2"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "paramVarianceGuard") (EVar "dyn")) (EVar "slots")) (EVar "b1")) (EVar "b2")))))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TFun" (PVar "a1") (PVar "r1") (PVar "b1")) (PCon "TFun" (PVar "a2") (PVar "r2") (PVar "b2"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "a1")) (EVar "a2"))) (DoExpr (EApp (EApp (EApp (EVar "unifyRow") (EVar "dyn")) (EVar "r1")) (EVar "r2"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "b1")) (EVar "b2")))))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TEff" (PVar "r1")) (PCon "TEff" (PVar "r2"))) (EApp (EApp (EApp (EVar "unifyIndexRow") (EVar "dyn")) (EVar "r1")) (EVar "r2")))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TAuth" (PVar "qa")) (PCon "TAuth" (PVar "qb"))) (EApp (EApp (EApp (EVar "unifyIndex") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "qa")) (EVar "qb")))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TQual" (PVar "a") (PVar "qa")) (PCon "TQual" (PVar "b") (PVar "qb"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyQualifiers") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "qa")) (EVar "qb"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "a")) (EVar "b")))))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TQual" (PVar "a") (PVar "qa")) (PVar "b")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "wantAuthority") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "authTop") (EApp (EVar "authDomainTop") (EVar "qa")))) (EVar "qa"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "a")) (EVar "b")))))
(DFunDef false "unifyN" ((PVar "dyn") (PVar "a") (PCon "TQual" (PVar "b") (PVar "qb"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "wantAuthority") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "authTop") (EApp (EVar "authDomainTop") (EVar "qb")))) (EVar "qb"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "a")) (EVar "b")))))
(DFunDef false "unifyN" ((PVar "dyn") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "typeMismatch") (EVar "dyn")) (EVar "a")) (EVar "b")))
(DTypeSig false "unifyHeads" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Polarity")))))))
(DFunDef false "unifyHeads" ((PVar "dyn") (PVar "a1") (PVar "a2")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "a1")) (EApp (EVar "normalize") (EVar "a2"))) (arm (PTuple (PCon "TApp" (PVar "c1") (PVar "d1")) (PCon "TApp" (PVar "c2") (PVar "d2"))) () (EBlock (DoLet false false (PVar "slots") (EApp (EApp (EApp (EVar "unifyHeads") (EVar "dyn")) (EVar "c1")) (EVar "c2"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "paramVarianceGuard") (EVar "dyn")) (EVar "slots")) (EVar "d1")) (EVar "d2"))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EVar "drop") (ELit (LInt 1)))) (EVar "slots"))))) (arm (PTuple (PVar "h1") (PVar "h2")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyN") (EVar "dyn")) (EVar "h1")) (EVar "h2"))) (DoExpr (EApp (EApp (EVar "openSlotPolarities") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "h1")))))))
(DTypeSig true "bindFrom" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "bindFrom" ((PVar "dyn") (PVar "target") (PVar "source")) (EBlock (DoLet false false (PTuple (PVar "t") (PVar "s")) (EApp (EApp (EApp (EVar "flowSides") (EVar "dyn")) (EVar "target")) (EVar "source"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "t")) (EVar "s")))))
(DTypeSig false "flowSides" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyTuple (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "flowSides" ((PVar "dyn") (PVar "target") (PVar "source")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "target")) (EApp (EVar "normalize") (EVar "source"))) (arm (PTuple (PCon "TQual" (PVar "t") (PVar "q")) (PCon "TQual" (PVar "s") (PVar "p"))) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "wantAuthority") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "p")) (EVar "q"))) (DoExpr (ETuple (EVar "t") (EVar "s"))))) (arm (PTuple (POr (PCon "TVar" PWild) (PCon "TQual" PWild PWild)) PWild) () (ETuple (EVar "target") (EVar "source"))) (arm (PTuple PWild (PCon "TQual" (PVar "s") PWild)) () (ETuple (EVar "target") (EVar "s"))) (arm PWild () (ETuple (EVar "target") (EVar "source")))))
(DTypeSig true "wantAuthority" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "wantAuthority" ((PVar "mctx") (PVar "lower") (PVar "upper")) (EApp (EApp (EApp (EApp (EVar "wantAuthorityWith") (EVar "mctx")) (EVar "False")) (EVar "lower")) (EVar "upper")))
(DTypeSig true "wantAuthorityWith" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit"))))))
(DFunDef false "wantAuthorityWith" ((PVar "mctx") (PVar "exact") (PVar "lower") (PVar "upper")) (EApp (EApp (EApp (EApp (EApp (EVar "wantAuthorityFrom") (EVar "mctx")) (EVar "None")) (EVar "exact")) (EVar "lower")) (EVar "upper")))
(DTypeSig false "wantAuthorityFrom" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))))
(DFunDef false "wantAuthorityFrom" ((PVar "mctx") (PVar "origin") (PVar "exact") (PVar "lower") (PVar "upper")) (EBlock (DoLet false false (PVar "want") (ELam ((PVar "pair")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "wantAuthorityOne") (EVar "mctx")) (EVar "None")) (EVar "origin")) (EVar "exact")) (EVar "False")) (EApp (EVar "fst") (EVar "pair"))) (EApp (EVar "snd") (EVar "pair"))))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "pair")) (EBlock (DoExpr (EApp (EVar "want") (EVar "pair"))) (DoExpr (EIf (EApp (EVar "not") (EVar "exact")) (EApp (EApp (EDictApp "each") (EVar "want")) (EApp (EVar "pathReading") (EVar "pair"))) (ELit LUnit)))))) (ELit LUnit)) (EApp (EApp (EVar "authSplit") (EVar "lower")) (EVar "upper"))))))
(DTypeSig false "pathReading" (TyFun (TyTuple (TyCon "Authority") (TyCon "Authority")) (TyApp (TyCon "List") (TyTuple (TyCon "Authority") (TyCon "Authority")))))
(DFunDef false "pathReading" ((PTuple (PVar "lower") (PVar "upper"))) (EBlock (DoLet false false (PVar "asPath") (EApp (EApp (EVar "authRetag") (EApp (EVar "PPath") (EVar "None"))) (EVar "upper"))) (DoLet false false (PVar "textAdmits") (EBinOp "||" (EApp (EApp (EVar "authSub") (EVar "lower")) (EVar "upper")) (EApp (EVar "isNone") (EApp (EVar "authConsts") (EApp (EVar "authNorm") (EVar "lower")))))) (DoExpr (EMatch (EApp (EVar "authConsts") (EApp (EVar "authNorm") (EVar "upper"))) (arm (PCon "Some" (PCons (PCon "PPrefix" (PCon "Some" PWild)) PWild)) () (EIf (EBinOp "&&" (EVar "textAdmits") (EApp (EVar "not") (EApp (EApp (EVar "authSub") (EVar "lower")) (EVar "asPath")))) (EListLit (ETuple (EVar "lower") (EVar "asPath"))) (EListLit))) (arm PWild () (EListLit))))))
(DTypeSig false "wantIndexHalf" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))))
(DFunDef false "wantIndexHalf" ((PVar "mctx") (PVar "label") (PVar "covering") (PVar "lower") (PVar "upper")) (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "pair")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "wantAuthorityOne") (EVar "mctx")) (EVar "label")) (EVar "None")) (EVar "True")) (EVar "covering")) (EApp (EVar "fst") (EVar "pair"))) (EApp (EVar "snd") (EVar "pair"))))) (ELit LUnit)) (EApp (EApp (EVar "authSplit") (EVar "lower")) (EVar "upper"))))
(DTypeSig false "wantAuthorityOne" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))))))
(DFunDef false "wantAuthorityOne" ((PVar "mctx") (PVar "label") (PVar "origin") (PVar "exact") (PVar "covering") (PVar "lower") (PVar "upper")) (EIf (EApp (EVar "EffectSolver.hasSummaryScope") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "EffectSolver.recordAuthorityAt") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EVar "label")) (EVar "origin")) (EVar "exact")) (EApp (EApp (EVar "obligationSiteHere") (EVar "mctx")) (EVar "covering"))) (EApp (EVar "authNorm") (EVar "lower"))) (EApp (EVar "authNorm") (EVar "upper"))) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNone") (EVar "label")) (EVar "exact")) (EApp (EApp (EVar "authHolds") (EVar "lower")) (EVar "upper"))) (ELit LUnit) (EIf (EBinOp "&&" (EBinOp "||" (EApp (EVar "isSome") (EVar "label")) (EApp (EVar "not") (EVar "exact"))) (EApp (EApp (EVar "authSub") (EVar "lower")) (EVar "upper"))) (ELit LUnit) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "solveFlexibleUpper") (EVar "mctx")) (EVar "lower")) (EVar "upper")) (arm (PCon "True") () (ELit LUnit)) (arm (PCon "False") () (EIf (EVar "exact") (EApp (EApp (EApp (EApp (EApp (EVar "reportIndexFailure") (EVar "mctx")) (EVar "covering")) (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "lower")) (EVar "upper")) (EApp (EApp (EApp (EApp (EApp (EVar "reportAuthorityFailure") (EVar "mctx")) (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "origin")) (EVar "lower")) (EVar "upper"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig true "wantSlotAuthority" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit"))))))
(DFunDef false "wantSlotAuthority" ((PVar "mctx") (PVar "xt") (PVar "lower") (PVar "q")) (EMatch (EApp (EApp (EApp (EVar "slotOrderRefusal") (EVar "xt")) (EVar "lower")) (EVar "q")) (arm (PCon "Some" (PTuple (PVar "p") (PVar "bound"))) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TAuthority")) (EFieldAccess (EVar "mctx") "mcLoc")) (EApp (EApp (EApp (EApp (EVar "orderRefusalMsg") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value")) (EApp (EApp (EApp (EVar "ppAuthority") (EApp (EVar "Ref") (EVar "noTypeNames"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EVar "q"))) (EVar "bound")) (EVar "p")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "wantAuthority") (EVar "mctx")) (EVar "lower")) (EVar "q")))))
(DTypeSig true "unknownAtSlot" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "Authority") (TyCon "Unit"))))))
(DFunDef false "unknownAtSlot" ((PVar "dyn") (PVar "xt") (PVar "d") (PVar "q")) (EMatch (EApp (EVar "normalize") (EVar "xt")) (arm (PCon "TVar" PWild) () (EBlock (DoLet false false (PVar "own") (EApp (EVar "AVar") (EApp (EApp (EApp (EVar "freshAuthvar") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "authDomainTop") (EVar "q"))) (EVar "None")))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "xt")) (EApp (EApp (EVar "TQual") (EVar "d")) (EVar "own")))))) (arm PWild () (ELit LUnit))))
(DTypeSig false "slotOrderRefusal" (TyFun (TyCon "Mono") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyTuple (TyCon "Param") (TyCon "Param")))))))
(DFunDef false "slotOrderRefusal" ((PVar "xt") (PVar "lower") (PVar "q")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "xt")) (EApp (EVar "authConsts") (EApp (EVar "authNorm") (EVar "q")))) (arm (PTuple (PCon "TQual" PWild (PVar "own")) (PCon "Some" (PCons (PVar "bound") PWild))) ((GBool (EBinOp "&&" (EApp (EVar "authIsTop") (EVar "lower")) (EApp (EVar "not") (EApp (EVar "authIsTop") (EVar "q")))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (ETuple (EVar "p") (EVar "bound")))) (EApp (EApp (EVar "orderRefusal") (EVar "own")) (EVar "q")))) (arm PWild () (EVar "None"))))
(DTypeSig false "solveFlexibleUpper" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Bool")))))
(DFunDef false "solveFlexibleUpper" ((PVar "mctx") (PVar "lower") (PVar "upper")) (EMatch (EApp (EVar "authNorm") (EVar "upper")) (arm (PCon "AVar" (PVar "cell")) () (EIf (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef") "value")) (EVar "False") (EMatch (EApp (EApp (EVar "withoutVar") (EVar "cell")) (EVar "lower")) (arm (PList) () (EVar "True")) (arm (PVar "rest") () (EBlock (DoExpr (EApp (EApp (EVar "linkAuthvar") (EVar "cell")) (EApp (EApp (EApp (EVar "widenOpenedFor") (EVar "mctx")) (EApp (EVar "authvarLevel") (EVar "cell"))) (EApp (EVar "authJoinAll") (EVar "rest"))))) (DoExpr (EVar "True"))))))) (arm PWild () (EVar "False"))))
(DTypeSig false "withoutVar" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "Authority")))))
(DFunDef false "withoutVar" ((PVar "cell") (PVar "q")) (EBlock (DoLet false false (PVar "members") (EMatch (EApp (EVar "authNorm") (EVar "q")) (arm (PCon "AJoin" (PVar "ms")) () (EVar "ms")) (arm (PVar "other") () (EListLit (EVar "other"))))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "AVar" (PVar "c")) () (EBinOp "/=" (EApp (EVar "authvarId") (EVar "c")) (EApp (EVar "authvarId") (EVar "cell")))) (arm PWild () (EVar "True"))))) (EVar "members")))))
(DTypeSig true "widenOpenedFor" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Authority") (TyCon "Authority")))))
(DFunDef false "widenOpenedFor" ((PVar "mctx") (PVar "level") (PVar "q")) (EBlock (DoLet false false (PVar "asub") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EIf (EBinOp "&&" (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "c"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedAuthvarsRef") "value")) (EBinOp ">" (EApp (EVar "scopeLevel") (EApp (EVar "authvarLevel") (EVar "c"))) (EVar "level"))) (EListLit (ETuple (EApp (EVar "authvarId") (EVar "c")) (EApp (EVar "authTop") (EApp (EVar "authvarDomain") (EVar "c"))))) (EListLit)))) (EApp (EVar "authVars") (EVar "q")))) (DoExpr (EApp (EApp (EVar "substAuth") (EVar "asub")) (EVar "q")))))
(DTypeSig false "reportAuthorityFailure" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))))
(DFunDef false "reportAuthorityFailure" ((PVar "mctx") (PVar "loc") (PVar "origin") (PVar "lower") (PVar "upper")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TAuthority")) (EVar "loc")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "authorityFailureMsg") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value")) (EVar "None")) (EVar "origin")) (EVar "lower")) (EVar "upper")) (EApp (EVar "Some") (EVar "upper")))))
(DTypeSig true "reportIndexFailure" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))))
(DFunDef false "reportIndexFailure" ((PVar "mctx") (PVar "covering") (PVar "loc") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TAuthorityIndexMismatch")) (EVar "loc")) (EIf (EVar "covering") (EApp (EApp (EVar "authorityCoverMsg") (EVar "a")) (EVar "b")) (EMatch (EApp (EApp (EVar "indexOrders") (EVar "a")) (EVar "b")) (arm (PCon "Some" (PVar "orders")) () (EApp (EApp (EApp (EVar "authorityOrderMsg") (EVar "a")) (EVar "b")) (EVar "orders"))) (arm (PCon "None") () (EApp (EApp (EVar "authorityIndexMsg") (EVar "a")) (EVar "b")))))))
(DTypeSig true "authorityFailureMsg" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyCon "String")))))))))
(DFunDef false "authorityFailureMsg" ((PVar "mctx") (PVar "name") (PVar "label") (PVar "origin") (PVar "lower") (PVar "upper") (PVar "written")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "Ref") (EVar "noTypeNames"))) (DoLet false false (PVar "cnt") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "lo") (EApp (EApp (EApp (EVar "authorityTermTextIn") (EVar "ctx")) (EVar "cnt")) (EVar "lower"))) (DoLet false false (PVar "hi") (EApp (EApp (EApp (EVar "ppAuthority") (EVar "ctx")) (EVar "cnt")) (EApp (EApp (EVar "boundAsWritten") (EVar "upper")) (EVar "written")))) (DoExpr (EMatch (EVar "origin") (arm (PCon "Some" (PVar "callee")) () (EApp (EApp (EApp (EVar "residualFailureMsg") (EVar "callee")) (EVar "lo")) (EVar "hi"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "boundFailureMsg") (EVar "mctx")) (EVar "name")) (EVar "label")) (EVar "lower")) (EVar "lo")) (EVar "hi")) (EVar "upper")) (EVar "written")))))))
(DTypeSig false "boundAsWritten" (TyFun (TyCon "Authority") (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyCon "Authority"))))
(DFunDef false "boundAsWritten" ((PVar "upper") (PCon "Some" (PVar "bound"))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "authOrder") (EVar "upper")) (EApp (EVar "Some") (ELit (LString "path")))) (EBinOp "==" (EApp (EVar "authOrder") (EVar "bound")) (EApp (EVar "Some") (ELit (LString ""))))) (EApp (EVar "not") (EApp (EVar "authHasVars") (EVar "bound")))) (EVar "bound") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "boundAsWritten" ((PVar "upper") PWild) (EVar "upper"))
(DTypeSig false "patternExtendAdvice" (TyFun (TyCon "Authority") (TyCon "String")))
(DFunDef false "patternExtendAdvice" ((PVar "upper")) (EBlock (DoLet false false (PVar "order") (EApp (EVar "orderKey") (EApp (EVar "authDomainTop") (EVar "upper")))) (DoExpr (EIf (EBinOp "==" (EVar "order") (ELit (LString "path"))) (ELit (LString "build the value from the named argument and a text that begins with a `/` written at the append and holds no `..`, `root ++ \"/\" ++ name`, since the argument may be a directory spelled with no `/` at its end")) (EIf (EBinOp "==" (EVar "order") (ELit (LString "program"))) (ELit (LString "use the named argument as it is, since a text appended to it may leave a program's name or a directory")) (ELit (LString "build the value by appending to the named argument, `root ++ suffix`")))))))
(DTypeSig false "boundFailureMsg" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Authority") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Authority") (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyCon "String"))))))))))
(DFunDef false "boundFailureMsg" ((PVar "mctx") (PVar "name") (PVar "label") (PVar "lower") (PVar "lo") (PVar "hi") (PVar "upper") (PVar "written")) (EIf (EApp (EApp (EVar "mentionsOpened") (EVar "mctx")) (EVar "upper")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where only "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " is admitted, the authority of the value this arm or clause opened; derive the operation from the opened value, or widen the declared row to the label bare"))) (EIf (EBinOp "&&" (EApp (EVar "authHasVars") (EVar "upper")) (EApp (EApp (EVar "binderIn") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "displayHiddenBindersRef")) (EVar "upper"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where only "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " is admitted: the `display` call written here is this module's own, not the prelude's, so the string is not known to derive from "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString "; build it with `++` from the named argument"))) (EIf (EBinOp "&&" (EApp (EVar "authHasVars") (EVar "upper")) (EApp (EApp (EVar "allList") (EVar "authvarIsPattern")) (EApp (EVar "authVars") (EVar "upper")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where only "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " is admitted, a pattern-ranging authority the caller chooses; "))) (EApp (EVar "$core.display") (EApp (EVar "patternExtendAdvice") (EVar "upper")))) (ELit (LString ", or widen the declared row to the label bare"))) (EIf (EApp (EVar "authHasVars") (EVar "upper")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ordinaryBoundFailureMsg") (EVar "mctx")) (EVar "name")) (EVar "label")) (EVar "lower")) (EVar "lo")) (EVar "hi")) (EVar "upper")) (EIf (EApp (EApp (EVar "solvedUpper") (EVar "mctx")) (EVar "written")) (EMatch (EApp (EApp (EVar "authorityPathRefusal") (EVar "lower")) (EVar "upper")) (arm (PCon "Some" (PVar "why")) () (EBlock (DoLet false false (PVar "remedy") (EMatch (EVar "why") (arm (PCon "ClimbsOut") () (ELit (LString "write the path without the `..`"))) (arm (PCon "FinalDots" PWild) () (ELit (LString "end the path with a `/`"))) (arm (PCon "NoSeparator") () (ELit (LString "begin what is appended to the directory with a `/`"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where only "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " is admitted; "))) (EApp (EVar "$core.display") (EApp (EVar "pathRefusalText") (EVar "why")))) (ELit (LString ", so "))) (EApp (EVar "$core.display") (EVar "remedy"))) (ELit (LString "")))))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where only "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " is admitted, the bound this binding's other uses of the same authority determined; make every use lie within one bound, or write the bound"))))) (EMatch (ETuple (EApp (EApp (EVar "orderRefusal") (EVar "lower")) (EVar "upper")) (EApp (EVar "authConsts") (EVar "upper")) (EApp (EApp (EVar "namePatternRefusal") (EVar "lower")) (EVar "upper"))) (arm (PTuple (PCon "Some" (PVar "p")) (PCon "Some" (PCons (PVar "bound") PWild)) PWild) () (EApp (EApp (EApp (EApp (EVar "orderRefusalMsg") (EVar "name")) (EVar "hi")) (EVar "bound")) (EVar "p"))) (arm (PTuple PWild PWild (PCon "Some" (PVar "p"))) () (EApp (EApp (EApp (EVar "namePatternRefusalMsg") (EVar "name")) (EVar "hi")) (EVar "p"))) (arm PWild () (EBlock (DoLet false false (PVar "why") (EMatch (EApp (EApp (EVar "authorityPathRefusal") (EVar "lower")) (EVar "upper")) (arm (PCon "Some" (PVar "refusal")) () (EBinOp "++" (EBinOp "++" (ELit (LString "; ")) (EApp (EVar "$core.display") (EApp (EVar "pathRefusalText") (EVar "refusal")))) (ELit (LString "")))) (arm (PCon "None") () (ELit (LString ""))))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "indexFixedUpper") (EVar "mctx")) (EVar "written")) (EApp (EVar "not") (EApp (EApp (EVar "signatureWritesIndex") (EVar "mctx")) (EVar "name")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where the value's type has the index "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString "; an authority in a type argument is invariant, so write an index that holds both where the type is written, or on a signature for the binding it was inferred from"))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))) (EMatch (EApp (EVar "boundedBinderIn") (EVar "lower")) (arm (PCon "Some" (PTuple (PVar "binder") (PVar "bound"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where only "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " is admitted, and its signature bounds `"))) (EApp (EVar "$core.display") (EVar "binder"))) (ELit (LString "` by `@"))) (EApp (EVar "$core.display") (EVar "bound"))) (ELit (LString "`, which is wider; narrow the bound written on `"))) (EApp (EVar "$core.display") (EVar "binder"))) (ELit (LString "`, or widen the bound it is passed to"))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where its declared bound admits only "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString "; stay within the bound, or widen it"))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))))))))))))))
(DTypeSig false "boundedBinderIn" (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "boundedBinderIn" ((PVar "lower")) (EApp (EVar "head") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "cell")) (EMatch (ETuple (EApp (EVar "authvarName") (EVar "cell")) (EApp (EVar "authvarBound") (EVar "cell"))) (arm (PTuple (PCon "Some" (PVar "n")) (PCon "Some" (PVar "bound"))) () (EApp (EVar "Some") (ETuple (EVar "n") (EApp (EApp (EVar "renderQualifierWith") (ELam (PWild) (ELit (LString "_")))) (EVar "bound"))))) (arm PWild () (EVar "None"))))) (EApp (EVar "authVars") (EVar "lower")))))
(DTypeSig false "ordinaryBoundFailureMsg" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Authority") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Authority") (TyCon "String")))))))))
(DFunDef false "ordinaryBoundFailureMsg" ((PVar "mctx") (PVar "name") (PVar "label") (PVar "lower") (PVar "lo") (PVar "hi") (PVar "upper")) (EBlock (DoLet false false (PVar "head") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where only "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " is admitted, an authority the caller chooses")))) (DoLet false false (PVar "extended") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "c"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "extendedBindersRef") "value")))) (EApp (EVar "authVars") (EVar "upper")))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "authIsTop") (EVar "lower")) (EApp (EVar "isNonEmptyL") (EVar "extended"))) (EBlock (DoLet false false (PVar "tail") (ELit (LString "; an extension of it is the whole domain, so "))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "domainHasPatterns") (EApp (EVar "authvarDomain") (EVar "c"))))) (EVar "extended")) (arm (PCons (PVar "c") PWild) () (EBlock (DoLet false false (PVar "n") (EApp (EApp (EVar "optionOr") (EVar "hi")) (EApp (EVar "authvarName") (EVar "c")))) (DoLet false false (PVar "star") (EApp (EApp (EVar "starSpelling") (EVar "n")) (EApp (EApp (EApp (EApp (EVar "binderLabel") (EVar "mctx")) (EVar "name")) (EVar "n")) (EVar "label")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "tail"))) (ELit (LString "declare "))) (EApp (EVar "$core.display") (EVar "star"))) (ELit (LString "")))))) (arm (PList) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "tail"))) (ELit (LString "perform the operation on the named argument and extend the value at the call site"))))))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "; perform the operation on the named argument, or widen the declared row to the label bare")))))))
(DTypeSig false "binderLabel" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "binderLabel" ((PVar "mctx") (PVar "fn") (PVar "n") (PVar "key")) (EBlock (DoLet false false (PVar "written") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "fn")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigTyMapRef") "value"))) (ELam ((PVar "ty")) (EApp (EApp (EApp (EVar "binderLabelIn") (EVar "mctx")) (EVar "n")) (EVar "ty"))))) (DoExpr (EApp (EApp (EVar "orElseOpt") (EVar "written")) (EApp (EApp (EMethodRef "map") (EVar "labelKeyName")) (EVar "key"))))))
(DTypeSig false "binderLabelIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "binderLabelIn" ((PVar "mctx") (PVar "n") (PVar "ty")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EApp (EVar "namedArgDomains") (EVar "ty"))) (arm (PCon "Some" (PCon "Some" (PVar "d"))) () (EApp (EVar "Some") (EFieldAccess (EVar "d") "eatLabel"))) (arm PWild () (EMatch (EBinOp "++" (EApp (EApp (EVar "atomBindersIn") (ELam ((PVar "a")) (EApp (EApp (EVar "atomNaming") (EVar "n")) (EVar "a")))) (EVar "ty")) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EListLit)) (EApp (EVar "slotLabelsNaming") (EVar "n"))) (EVar "ty"))) (arm (PCons (PVar "l") PWild) () (EApp (EVar "Some") (EVar "l"))) (arm (PList) () (EVar "None"))))))
(DTypeSig false "slotLabelsNaming" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "slotLabelsNaming" ((PVar "n") (PCons (PCon "KAuth" (PVar "l") PWild) (PVar "ks")) (PCons (PCon "TyVar" (PVar "m")) (PVar "as2"))) (EIf (EBinOp "==" (EVar "m") (EVar "n")) (EBinOp "::" (EApp (EVar "effLabelName") (EVar "l")) (EApp (EApp (EApp (EVar "slotLabelsNaming") (EVar "n")) (EVar "ks")) (EVar "as2"))) (EApp (EApp (EApp (EVar "slotLabelsNaming") (EVar "n")) (EVar "ks")) (EVar "as2"))))
(DFunDef false "slotLabelsNaming" ((PVar "n") (PCons PWild (PVar "ks")) (PCons PWild (PVar "as2"))) (EApp (EApp (EApp (EVar "slotLabelsNaming") (EVar "n")) (EVar "ks")) (EVar "as2")))
(DFunDef false "slotLabelsNaming" (PWild PWild PWild) (EListLit))
(DTypeSig false "atomNaming" (TyFun (TyCon "String") (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "atomNaming" ((PVar "n") (PVar "a")) (EMatch (EFieldAccess (EVar "a") "eatParam") (arm (PCon "EPName" (PVar "m")) () (EIf (EBinOp "==" (EVar "m") (EVar "n")) (EListLit (EFieldAccess (EVar "a") "eatLabel")) (EListLit))) (arm PWild () (EListLit))))
(DTypeSig false "labelKeyName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "labelKeyName" ((PVar "key")) (EMatch (EApp (EVar "reverseL") (EApp (EApp (EVar "splitOnChar") (ELit (LChar ":"))) (EVar "key"))) (arm (PCons (PVar "last") PWild) () (EVar "last")) (arm (PList) () (EVar "key"))))
(DTypeSig false "binderIn" (TyFun (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "binderIn" ((PVar "table") (PVar "q")) (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "c"))) (EFieldAccess (EVar "table") "value")))) (EApp (EVar "authVars") (EVar "q"))))
(DTypeSig false "mentionsOpened" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "mentionsOpened" ((PVar "mctx") (PVar "q")) (EApp (EApp (EVar "anyList") (ELam ((PVar "cell")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedAuthvarsRef") "value")))) (EApp (EVar "authVars") (EVar "q"))))
(DTypeSig false "solvedUpper" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyCon "Bool"))))
(DFunDef false "solvedUpper" ((PVar "mctx") (PCon "Some" (PCon "AVar" (PVar "cell")))) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "ALink" PWild PWild PWild PWild) () (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "indexSubstitutedRef") "value")))) (arm (PCon "AUnbound" PWild PWild PWild PWild PWild) () (EVar "False"))))
(DFunDef false "solvedUpper" ((PVar "_mctx") PWild) (EVar "False"))
(DTypeSig false "indexFixedUpper" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyCon "Bool"))))
(DFunDef false "indexFixedUpper" ((PVar "mctx") (PCon "Some" (PCon "AVar" (PVar "cell")))) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "ALink" PWild PWild PWild PWild) () (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "indexSubstitutedRef") "value"))) (arm (PCon "AUnbound" PWild PWild PWild PWild PWild) () (EVar "False"))))
(DFunDef false "indexFixedUpper" ((PVar "_mctx") PWild) (EVar "False"))
(DTypeSig false "signatureWritesIndex" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "signatureWritesIndex" ((PVar "mctx") (PVar "fn")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "fn")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigTyMapRef") "value")) (arm (PCon "Some" (PVar "ty")) () (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EListLit)) (EVar "writtenIndexSlots")) (EVar "ty")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "writtenIndexSlots" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Unit")))))
(DFunDef false "writtenIndexSlots" ((PCons (PCon "KAuth" PWild PWild) (PVar "ks")) (PCons (PCon "TyAuth" (PVar "ps") PWild) (PVar "as2"))) (EIf (EBinOp "<" (EApp (EVar "listLen") (EApp (EVar "authTermNames") (EVar "ps"))) (EApp (EVar "listLen") (EVar "ps"))) (EBinOp "::" (ELit LUnit) (EApp (EApp (EVar "writtenIndexSlots") (EVar "ks")) (EVar "as2"))) (EApp (EApp (EVar "writtenIndexSlots") (EVar "ks")) (EVar "as2"))))
(DFunDef false "writtenIndexSlots" ((PCons PWild (PVar "ks")) (PCons PWild (PVar "as2"))) (EApp (EApp (EVar "writtenIndexSlots") (EVar "ks")) (EVar "as2")))
(DFunDef false "writtenIndexSlots" (PWild PWild) (EListLit))
(DTypeSig false "paramVarianceGuard" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Polarity"))) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "paramVarianceGuard" ((PVar "dyn") (PVar "slots") (PVar "b1") (PVar "b2")) (EMatch (EApp (EVar "nextSlot") (EVar "slots")) (arm (PCon "SlotCovariant") () (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "b1")) (EVar "b2"))) (arm (POr (PCon "SlotFixed") (PCon "SlotUnseen")) () (EApp (EApp (EApp (EVar "unifyIn") (ERecordUpdate (EVar "dyn") ((fa "dcNonCovariant" (EVar "True"))))) (EVar "b1")) (EVar "b2")))))
(DTypeSig false "paramPolaritiesOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TabKey") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Polarity"))))))
(DFunDef false "paramPolaritiesOf" ((PVar "mctx") (PVar "key")) (EApp (EApp (EVar "paramPolaritiesByName") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamPolarityIdxRef") "value")) (EVar "key")))
(DTypeSig false "unifyVars" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyCon "Unit")))))
(DFunDef false "unifyVars" ((PVar "dyn") (PVar "c1") (PVar "c2")) (EIf (EBinOp "==" (EApp (EVar "tyvarId") (EVar "c1")) (EApp (EVar "tyvarId") (EVar "c2"))) (ELit LUnit) (EApp (EApp (EApp (EVar "bindVar") (EVar "dyn")) (EVar "c1")) (EApp (EVar "TVar") (EVar "c2")))))
(DTypeSig false "bindVar" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "bindVar" ((PVar "dyn") (PVar "cell") (PVar "t")) (EBlock (DoLet false false (PVar "level") (EApp (EVar "tyvarLevel") (EVar "cell"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "occursCheckFailed")) (EVar "False"))) (DoExpr (EIf (EApp (EVar "isClosedLevel") (EVar "level")) (EApp (EApp (EApp (EVar "reportClosedVariable") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "None")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "occursAdjust") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "level")) (EVar "t"))) (DoExpr (EIf (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "occursCheckFailed") "value") (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EApp (EVar "propagatePoison") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "cell")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EVar "notePin") (EVar "dyn")) (EVar "cell")) (EVar "t"))) (DoLet false false (PVar "shaped") (EApp (EApp (EApp (EVar "takeJoinsShapedBy") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "cell")) (EVar "t"))) (DoLet false false (PVar "root") (EApp (EVar "tyvarId") (EVar "cell"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EVar "Link") (EVar "t")))) (DoExpr (EApp (EApp (EApp (EVar "moveOpenLits") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "root")) (EVar "t"))) (DoExpr (EApp (EApp (EVar "settleShapedJoins") (EVar "dyn")) (EVar "shaped"))))))))
(DTypeSig false "moveOpenLits" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "moveOpenLits" ((PVar "mctx") (PVar "root") (PVar "t")) (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "root")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitOpen") "value")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "lits")) () (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "IdMap.delete") (EVar "root")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitOpen") "value"))) (DoLet false false (PVar "target") (EApp (EVar "rootIdOf") (EVar "t"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitOpen")) (EIf (EBinOp "<" (EVar "target") (ELit (LInt 0))) (EVar "others") (EApp (EApp (EApp (EApp (EVar "IdMap.insertWith") (EVar "LitJoin")) (EVar "target")) (EVar "lits")) (EVar "others")))))))))
(DTypeSig false "takeJoinsShapedBy" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "PendingJoin"))))))
(DFunDef false "takeJoinsShapedBy" ((PVar "mctx") (PVar "cell") (PVar "t")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "tyvarId") (EVar "cell"))) (DoLet false false (PVar "roots") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinRoots") "value")) (DoExpr (EIf (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "roots")) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "IdMap.delete") (EVar "id")) (EVar "roots"))) (DoExpr (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "other")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinRoots")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "tyvarId") (EVar "other"))) (ELit LUnit)) (EVar "others")))) (DoExpr (EListLit)))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinRoots")) (EVar "others"))) (DoLet false false (PTuple (PVar "hits") (PVar "kept")) (EApp (EApp (EVar "partition") (EApp (EVar "joinResultIs") (EVar "id"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef") "value"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef")) (EVar "kept"))) (DoExpr (EVar "hits"))))))) (EListLit)))))
(DTypeSig false "joinResultIs" (TyFun (TyCon "Int") (TyFun (TyCon "PendingJoin") (TyCon "Bool"))))
(DFunDef false "joinResultIs" ((PVar "id") (PVar "pj")) (EMatch (EApp (EVar "normalize") (EFieldAccess (EVar "pj") "pjResult")) (arm (PCon "TVar" (PVar "c")) () (EBinOp "==" (EApp (EVar "tyvarId") (EVar "c")) (EVar "id"))) (arm PWild () (EVar "False"))))
(DTypeSig false "settleShapedJoins" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "PendingJoin")) (TyCon "Unit"))))
(DFunDef false "settleShapedJoins" ((PVar "_dyn") (PList)) (ELit LUnit))
(DFunDef false "settleShapedJoins" ((PVar "dyn") (PVar "shaped")) (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "pj")) (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PTuple (PVar "loc") (PVar "value"))) (EApp (EApp (EApp (EApp (EApp (EVar "joinValueInto") (EVar "dyn")) (EFieldAccess (EVar "pj") "pjContext")) (EVar "loc")) (EFieldAccess (EVar "pj") "pjResult")) (EVar "value")))) (ELit LUnit)) (EFieldAccess (EVar "pj") "pjValues")))) (ELit LUnit)) (EVar "shaped")))
(DTypeSig false "propagatePoison" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "propagatePoison" ((PVar "mctx") (PVar "cell") (PVar "t")) (EIf (EApp (EApp (EVar "isPoisoned") (EVar "mctx")) (EApp (EVar "tyvarId") (EVar "cell"))) (EApp (EApp (EVar "poisonVars") (EVar "mctx")) (EApp (EVar "monoUnboundIds") (EVar "t"))) (ELit LUnit)))
(DTypeSig true "isPoisoned" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isPoisoned" ((PVar "mctx") (PVar "id")) (EBinOp "||" (EBinOp "<" (EVar "id") (ELit (LInt 0))) (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "poisonedVars") "value"))))
(DTypeSig true "poisonVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "poisonVars" ((PVar "mctx") (PVar "ids")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "poisonedVars")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "id")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (ELit LUnit)) (EVar "acc")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "poisonedVars") "value")) (EVar "ids")))) (DoExpr (EApp (EApp (EVar "dropLiveVars") (EVar "mctx")) (EVar "ids")))))
(DTypeSig true "dropLiveVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "dropLiveVars" ((PVar "mctx") (PVar "ids")) (EBlock (DoLet false false (PVar "live") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "liveMembersRef") "value")) (DoExpr (EIf (EBinOp ">" (EApp (EVar "omSize") (EFieldAccess (EVar "live") "lmIds")) (ELit (LInt 0))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "liveMembersRef")) (ERecordUpdate (EVar "live") ((fa "lmIds" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "id")) (EApp (EApp (EVar "omDelete") (EApp (EVar "intToString") (EVar "id"))) (EVar "acc")))) (EFieldAccess (EVar "live") "lmIds")) (EVar "ids")))))) (ELit LUnit)))))
(DTypeSig false "notePin" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "notePin" ((PVar "dyn") (PVar "cell") (PVar "t")) (EMatch (EFieldAccess (EVar "dyn") "dcPins") (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "watch")) () (EBlock (DoLet false true (PVar "namesAt") (ELam ((PVar "id")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "filterList") (ELam ((PVar "v")) (EBinOp "==" (EApp (EVar "fst") (EVar "v")) (EVar "id")))) (EFieldAccess (EFieldAccess (EVar "watch") "pwVars") "value"))))) (DoExpr (EMatch (EApp (EVar "namesAt") (EApp (EVar "tyvarId") (EVar "cell"))) (arm (PList) () (ELit LUnit)) (arm (PVar "names") () (EBlock (DoLet false false (PVar "fixes") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc")))) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "other")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "watch") "pwVars")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EApp (EVar "tyvarId") (EVar "other")) (EVar "n")))) (EVar "names")) (EFieldAccess (EFieldAccess (EVar "watch") "pwVars") "value")))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "n")) (EVar "names"))))) (EApp (EVar "namesAt") (EApp (EVar "tyvarId") (EVar "other")))) (arm (PList) () (EListLit)) (arm (PVar "met") () (EBinOp "++" (EVar "names") (EVar "met"))))))) (arm PWild () (EVar "names"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "watch") "pwPins")) (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "watch") "pwPins") "value") (EVar "fixes"))))))))))))
(DTypeSig true "poisonMismatchVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "poisonMismatchVars" ((PVar "mctx") (PVar "a") (PVar "b")) (EApp (EApp (EVar "poisonVars") (EVar "mctx")) (EBinOp "++" (EApp (EVar "monoUnboundIds") (EVar "a")) (EApp (EVar "monoUnboundIds") (EVar "b")))))
(DTypeSig false "typeMismatch" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "typeMismatch" ((PVar "dyn") (PVar "a") (PVar "b")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "a")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EVar "typeMismatchReport") (EApp (EApp (EApp (EVar "blamedDyn") (EVar "dyn")) (EVar "a")) (EVar "b"))) (EVar "a")) (EVar "b")))))
(DTypeSig false "blamedDyn" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "DynCtx")))))
(DFunDef false "blamedDyn" ((PVar "dyn") (PVar "a") (PVar "b")) (EMatch (EFieldAccess (EVar "dyn") "dcBlame") (arm (PCon "None") () (EVar "dyn")) (arm (PCon "Some" (PVar "place")) () (EApp (EApp (EVar "dynAtIfSome") (EApp (EApp (EVar "place") (EVar "a")) (EVar "b"))) (ERecordUpdate (EVar "dyn") ((fa "dcDo" (EVar "None"))))))))
(DTypeSig false "activeDo" (TyFun (TyCon "DynCtx") (TyApp (TyCon "Option") (TyCon "DoCtx"))))
(DFunDef false "activeDo" ((PVar "dyn")) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "dyn") "dcDo")) (ELam ((PVar "doCtx")) (EIf (EFieldAccess (EFieldAccess (EVar "doCtx") "doReported") "value") (EVar "None") (EApp (EVar "Some") (EVar "doCtx"))))))
(DTypeSig false "mismatchHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "String")))))
(DFunDef false "mismatchHere" ((PVar "mctx") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "typeMismatchMsg") (EApp (EVar "typeScopeHere") (EVar "mctx"))) (EVar "a")) (EVar "b")))
(DTypeSig false "typeMismatchReport" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "typeMismatchReport" ((PVar "dyn") (PVar "a") (PVar "b")) (EMatch (EFieldAccess (EVar "dyn") "dcMethodMismatch") (arm (PCon "Some" (PVar "mname")) () (EBlock (DoLet false false (PTuple (PVar "declared") (PVar "written")) (EApp (EApp (EApp (EVar "mismatchSides") (EApp (EVar "typeScopeHere") (EFieldAccess (EVar "dyn") "dcModule"))) (EVar "a")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "TMethodMismatch")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "method `")) (EApp (EVar "$core.display") (EVar "mname"))) (ELit (LString "` has type "))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString " but its interface declares "))) (EApp (EVar "$core.display") (EVar "declared"))) (ELit (LString ""))))))) (arm (PCon "None") () (EMatch (EFieldAccess (EVar "dyn") "dcTupleCall") (arm (PCon "Some" (PTuple (PVar "help") (PVar "fix"))) () (EApp (EApp (EApp (EApp (EApp (EVar "pushMismatchOncePerExpr") (EVar "dyn")) (EVar "a")) (EVar "b")) (EApp (EVar "Some") (EVar "help"))) (EVar "fix"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "typeMismatchReportJoin") (EVar "dyn")) (EVar "a")) (EVar "b")))))))
(DTypeSig false "typeMismatchReportJoin" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "typeMismatchReportJoin" ((PVar "dyn") (PVar "a") (PVar "b")) (EMatch (EFieldAccess (EVar "dyn") "dcJoin") (arm (PCon "Some" (PCon "JoinElselessIf")) () (EApp (EApp (EApp (EApp (EApp (EVar "pushMismatchOncePerExpr") (EVar "dyn")) (EVar "a")) (EVar "b")) (EApp (EVar "Some") (EVar "elselessIfHelp"))) (EVar "None"))) (arm (PCon "Some" (PCon "JoinAppend")) ((GBool (EApp (EApp (EVar "appendsNumber") (EVar "a")) (EVar "b")))) (EApp (EApp (EApp (EApp (EApp (EVar "pushMismatchOncePerExpr") (EVar "dyn")) (EVar "a")) (EVar "b")) (EApp (EVar "Some") (EVar "interpolateHelp"))) (EVar "None"))) (arm PWild () (EMatch (ETuple (EApp (EVar "activeDo") (EVar "dyn")) (EApp (EApp (EApp (EVar "constrainedApplicationHelp") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "a")) (EVar "b"))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "help"))) () (EApp (EApp (EApp (EApp (EApp (EVar "pushMismatchOncePerExpr") (EVar "dyn")) (EVar "a")) (EVar "b")) (EApp (EVar "Some") (EVar "help"))) (EVar "None"))) (arm PWild () (EApp (EApp (EApp (EVar "typeMismatchReportRest") (EVar "dyn")) (EVar "a")) (EVar "b")))))))
(DTypeSig false "constrainedApplicationHelp" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "constrainedApplicationHelp" ((PVar "mctx") (PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "app") (PVar "plain") (PVar "ifaces"))) (EBlock (DoLet false false (PTuple (PVar "applied") (PVar "bare")) (EApp (EApp (EApp (EVar "mismatchSides") (EApp (EVar "typeScopeHere") (EVar "mctx"))) (EVar "app")) (EVar "plain"))) (DoExpr (EApp (EApp (EApp (EVar "constrainedApplicationText") (EVar "applied")) (EVar "bare")) (EVar "ifaces")))))) (EApp (EApp (EVar "orElseOpt") (EApp (EApp (EApp (EVar "appliedVarIfaces") (EVar "mctx")) (EVar "a")) (EVar "b"))) (EApp (EApp (EApp (EVar "appliedVarIfaces") (EVar "mctx")) (EVar "b")) (EVar "a")))))
(DTypeSig false "appliedVarIfaces" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyTuple (TyCon "Mono") (TyCon "Mono") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "appliedVarIfaces" ((PVar "mctx") (PVar "app") (PVar "plain")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "app")) (EApp (EVar "normalize") (EVar "plain"))) (arm (PTuple (PCon "TApp" PWild PWild) (PCon "TApp" PWild PWild)) () (EVar "None")) (arm (PTuple (PCon "TApp" PWild PWild) PWild) () (EMatch (EApp (EVar "normalize") (EApp (EVar "spineHead") (EVar "app"))) (arm (PCon "TVar" (PVar "cell")) () (EMatch (EApp (EApp (EVar "ifacesConstrainingVar") (EVar "mctx")) (EApp (EVar "tyvarId") (EVar "cell"))) (arm (PList) () (EVar "None")) (arm (PVar "ifaces") () (EApp (EVar "Some") (ETuple (EVar "app") (EVar "plain") (EVar "ifaces")))))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))
(DTypeSig false "ifacesConstrainingVar" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ifacesConstrainingVar" ((PVar "mctx") (PVar "id")) (EBlock (DoLet false false (PVar "pending") (EBinOp "++" (EApp (EVar "wAll") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EApp (EVar "wAll") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")))) (DoLet false false (PVar "onVar") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "o")) (EApp (EApp (EVar "anyList") (EApp (EVar "sameRootId") (EVar "id"))) (EFieldAccess (EFieldAccess (EVar "o") "pred") "args")))) (EVar "pending"))) (DoExpr (EApp (EVar "dedup") (EApp (EApp (EMethodRef "map") (ELam ((PVar "o")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName"))) (EVar "onVar"))))))
(DTypeSig false "typeMismatchReportRest" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "typeMismatchReportRest" ((PVar "dyn") (PVar "a") (PVar "b")) (EMatch (EApp (EVar "activeDo") (EVar "dyn")) (arm (PCon "Some" (PVar "doCtx")) () (EApp (EApp (EApp (EApp (EVar "typeMismatchInDo") (EVar "dyn")) (EVar "a")) (EVar "b")) (EVar "doCtx"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "firstTupleCallHint") (EFieldAccess (EVar "dyn") "dcModule")) (EListLit (EVar "a") (EVar "b"))) (arm (PCon "Some" (PTuple (PVar "help") (PVar "fix"))) () (EApp (EApp (EApp (EApp (EApp (EVar "pushMismatchOncePerExpr") (EVar "dyn")) (EVar "a")) (EVar "b")) (EApp (EVar "Some") (EVar "help"))) (EVar "fix"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "sameSpellingHint") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "currentModuleRef") "value")) (EVar "a")) (EVar "b")) (arm (PCon "Some" (PVar "help")) () (EApp (EApp (EApp (EApp (EApp (EVar "pushMismatch") (EVar "dyn")) (EVar "a")) (EVar "b")) (EVar "None")) (EApp (EVar "Some") (EVar "help")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "help") (EApp (EApp (EVar "orElseOpt") (EApp (EApp (EVar "shapeMismatchHint") (EVar "a")) (EVar "b"))) (EApp (EApp (EVar "orElseOpt") (EApp (EVar "importedCalleeHelp") (EVar "dyn"))) (EApp (EApp (EVar "functionValueHint") (EVar "a")) (EVar "b"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "pushMismatch") (EVar "dyn")) (EVar "a")) (EVar "b")) (EApp (EApp (EApp (EVar "argumentNote") (EVar "dyn")) (EVar "a")) (EVar "b"))) (EVar "help")))))))))))
(DTypeSig false "pushMismatch" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "pushMismatch" ((PVar "dyn") (PVar "a") (PVar "b") (PVar "note") (PVar "help")) (EBlock (DoLet false false (PVar "clause") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "; ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))) (EVar "note"))) (DoExpr (EApp (EApp (EApp (EVar "recordOncePerBindingAs") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EApp (EApp (EVar "mismatchHere") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "a")) (EVar "b"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mismatchDiag") (EVar "dyn")) (EVar "a")) (EVar "b")) (EVar "clause")) (EVar "help")) (EVar "None"))))))
(DTypeSig false "pushMismatchOncePerExpr" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String"))) (TyCon "Unit")))))))
(DFunDef false "pushMismatchOncePerExpr" ((PVar "dyn") (PVar "a") (PVar "b") (PVar "help") (PVar "fix")) (EApp (EApp (EVar "pushTypeErrorOncePerExpr") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mismatchDiag") (EVar "dyn")) (EVar "a")) (EVar "b")) (ELit (LString ""))) (EVar "help")) (EVar "fix"))))
(DTypeSig false "mismatchDiag" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String"))) (TyCon "TcDiag"))))))))
(DFunDef false "mismatchDiag" ((PVar "dyn") (PVar "a") (PVar "b") (PVar "clause") (PVar "help") (PVar "fix")) (EBlock (DoLet false false (PVar "place") (EMatch (EFieldAccess (EVar "dyn") "dcArgument") (arm (PCon "Some" (PCon "WholeArgument" (PVar "call") (PVar "slot") (PVar "arg"))) ((GBool (EApp (EVar "not") (EApp (EVar "generatedHead") (EFieldAccess (EVar "dyn") "dcCallee"))))) (EApp (EVar "Some") (ERecordCreate "ArgumentPlace" ((fa "apCall" (EApp (EVar "firstExprLoc") (EVar "call"))) (fa "apWanted" (EVar "slot")) (fa "apGiven" (EVar "arg")))))) (arm PWild () (EVar "None")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "TTypeMismatch")) (ELit (LInt 1))) (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "mismatchHere") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "a")) (EVar "b")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "clause"))) (ELit (LString "")))) (EVar "help")) (EVar "fix")) (EApp (EVar "TcClash") (EApp (EVar "frozenClash") (EApp (EApp (EApp (EVar "Mismatched") (EVar "a")) (EVar "b")) (EVar "place"))))))))
(DTypeSig false "argumentNote" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "argumentNote" ((PVar "dyn") (PVar "a") (PVar "b")) (EMatch (EFieldAccess (EVar "dyn") "dcArgument") (arm (PCon "Some" (PCon "WholeArgument" PWild (PVar "slot") (PVar "arg"))) () (EBlock (DoLet false false (PVar "whole") (ETuple (EApp (EVar "ppMono") (EVar "slot")) (EApp (EVar "ppMono") (EVar "arg")))) (DoLet false false (PVar "part") (ETuple (EApp (EVar "ppMono") (EVar "a")) (EApp (EVar "ppMono") (EVar "b")))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "generatedHead") (EFieldAccess (EVar "dyn") "dcCallee")) (EBinOp "==" (EVar "whole") (EVar "part"))) (EBinOp "==" (EVar "whole") (ETuple (EApp (EVar "snd") (EVar "part")) (EApp (EVar "fst") (EVar "part"))))) (EVar "None") (EBlock (DoLet false false (PTuple (PVar "takes") (PVar "given")) (EApp (EApp (EApp (EVar "mismatchSides") (EApp (EVar "typeScopeHere") (EFieldAccess (EVar "dyn") "dcModule"))) (EVar "slot")) (EVar "arg"))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EVar "argumentText") (EFieldAccess (EVar "dyn") "dcCallee")) (EVar "takes")) (EVar "given"))))))))) (arm (PCon "Some" (PCon "PartOfArgument" (PVar "slot"))) () (EBlock (DoLet false false (PVar "takes") (EApp (EVar "ppMono") (EVar "slot"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "generatedHead") (EFieldAccess (EVar "dyn") "dcCallee")) (EBinOp "==" (EVar "takes") (EApp (EVar "ppMono") (EVar "a")))) (EBinOp "==" (EVar "takes") (EApp (EVar "ppMono") (EVar "b")))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EVar "argumentPartText") (EFieldAccess (EVar "dyn") "dcCallee")) (EVar "takes"))))))) (arm (PCon "None") () (EVar "None"))))
(DTypeSig false "generatedHead" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "generatedHead" ((PCon "None")) (EVar "False"))
(DFunDef false "generatedHead" ((PCon "Some" (PVar "name"))) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "$"))) (EVar "name")) (arm (PCons (PLit (LString "")) (PCons PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "argumentText" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "argumentText" ((PCon "Some" (PVar "name")) (PVar "slot") (PVar "arg")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the argument is `")) (EApp (EVar "$core.display") (EVar "arg"))) (ELit (LString "` where `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` takes `"))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString "`"))))
(DFunDef false "argumentText" ((PCon "None") (PVar "slot") (PVar "arg")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the argument is `")) (EApp (EVar "$core.display") (EVar "arg"))) (ELit (LString "` where `"))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString "` is expected"))))
(DTypeSig false "argumentPartText" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "argumentPartText" ((PCon "Some" (PVar "name")) (PVar "slot")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "this is in an argument where `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` takes `"))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString "`"))))
(DFunDef false "argumentPartText" ((PCon "None") (PVar "slot")) (EBinOp "++" (EBinOp "++" (ELit (LString "this is in an argument where `")) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString "` is expected"))))
(DTypeSig false "importedCalleeHelp" (TyFun (TyCon "DynCtx") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "importedCalleeHelp" ((PVar "dyn")) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "dyn") "dcCallee")) (ELam ((PVar "name")) (ELet false (PVar "cells") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") (ELet false (PVar "decls") (EMatch (EFieldAccess (EFieldAccess (EVar "cells") "methodScopeCtxRef") "value") (arm (PCon "Some" (PTuple (PVar "ds") PWild PWild)) () (EVar "ds")) (arm (PCon "None") () (EListLit))) (ELet false (PVar "plain") (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "cells") "currentImportOriginsRef") "value")) (EApp (EVar "Some") (EVar "name"))) (EApp (EApp (EVar "importsByName") (EVar "name")) (EVar "decls"))) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "name")) (EApp (EVar "declTopFnNames") (EVar "decls"))))) (ELet false (PVar "owned") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph") "config") "value") "tcStdlibOwned") (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "cells") "currentImportDefinersRef") "value")) (arm (PCon "Some" (PVar "mid")) ((GBool (EBinOp "&&" (EVar "plain") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "owned"))))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` here is `"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` (selectively imported from `"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "`); an unqualified `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` from any other module needs its own import"))))) (arm PWild () (EVar "None"))))))))))
(DTypeSig false "importsByName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool"))))
(DFunDef false "importsByName" ((PVar "name") (PVar "decls")) (EApp (EApp (EDictApp "any") (EApp (EVar "importDeclNames") (EVar "name"))) (EVar "decls")))
(DTypeSig false "importDeclNames" (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "importDeclNames" ((PVar "name") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "importDeclNames") (EVar "name")) (EVar "d")))
(DFunDef false "importDeclNames" ((PVar "name") (PCon "DUse" PWild (PCon "UseGroup" PWild (PVar "ms")) PWild)) (EApp (EApp (EDictApp "any") (ELam ((PVar "m")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "useMemberOrigin") (EVar "m")) (EVar "name")) (EBinOp "==" (EApp (EVar "useMemberLocal") (EVar "m")) (EVar "name"))))) (EVar "ms")))
(DFunDef false "importDeclNames" (PWild PWild) (EVar "False"))
(DTypeSig false "typeMismatchInDo" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "DoCtx") (TyCon "Unit"))))))
(DFunDef false "typeMismatchInDo" ((PVar "dyn") (PVar "a") (PVar "b") (PVar "doCtx")) (EIf (EBinOp "/=" (EApp (EVar "monoIsApp") (EApp (EVar "normalize") (EVar "a"))) (EApp (EVar "monoIsApp") (EApp (EVar "normalize") (EVar "b")))) (EApp (EApp (EVar "recordDoMonadError") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "doCtx")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "pushMismatch") (EVar "dyn")) (EVar "a")) (EVar "b")) (EVar "None")) (EVar "None")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "recordDoMonadError" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DoCtx") (TyCon "Unit"))))
(DFunDef false "recordDoMonadError" ((PVar "mctx") (PVar "doCtx")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "doCtx") "doReported")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "recordTypeError") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "TDoNotMonad")) (ELit (LInt 1))) (EApp (EVar "Some") (EFieldAccess (EVar "doCtx") "doLoc"))) (EIf (EFieldAccess (EVar "doCtx") "doDeferred") (EVar "deferRequiresMonadMsg") (EVar "doRequiresMonadMsg"))) (EVar "None")) (EVar "None")) (EVar "TcAlone"))))))
(DTypeSig true "generalize" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "Scheme"))))
(DFunDef false "generalize" ((PVar "mctx") (PVar "t")) (EApp (EApp (EApp (EApp (EVar "quantifyFree") (EVar "mctx")) (EListLit)) (EVar "pureRow")) (EVar "t")))
(DTypeSig true "generalizeBindingDeclared" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "AuthResidual")) (TyFun (TyCon "EffRow") (TyFun (TyCon "Mono") (TyCon "Scheme")))))))
(DFunDef false "generalizeBindingDeclared" ((PVar "dyn") (PVar "declared") (PVar "residual") (PVar "force") (PVar "t")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "defaultDeferredPatLitsIn") (EVar "dyn")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "currentLevel") "value")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "defaultSourcelessAuthorities") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "declared")) (EVar "force")) (EVar "t"))) (DoLet false false (PVar "scheme") (EApp (EApp (EApp (EApp (EVar "quantifyFree") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "residual")) (EVar "force")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EVar "closeVariables") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "force")) (EVar "t"))) (DoExpr (EVar "scheme"))))
(DTypeSig true "quantifiesNothing" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "quantifiesNothing" ((PVar "mctx") (PVar "t")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEmptyL") (EApp (EApp (EVar "freeGenVars") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "t"))) (EApp (EVar "isEmptyL") (EApp (EApp (EVar "freeEffvars") (EVar "mctx")) (EVar "t")))) (EApp (EVar "isEmptyL") (EApp (EApp (EVar "freeAuthvars") (EVar "mctx")) (EVar "t")))))
(DTypeSig false "quantifyFree" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "AuthResidual")) (TyFun (TyCon "EffRow") (TyFun (TyCon "Mono") (TyCon "Scheme"))))))
(DFunDef false "quantifyFree" ((PVar "mctx") (PVar "residual") (PVar "force") (PVar "t")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EApp (EVar "dedupI") (EApp (EApp (EVar "freeGenVars") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "t")))) (EApp (EVar "dedupI") (EBinOp "++" (EApp (EApp (EVar "freeEffvars") (EVar "mctx")) (EVar "t")) (EApp (EApp (EVar "rowFreeEffvars") (EVar "mctx")) (EVar "force"))))) (EApp (EVar "dedupI") (EBinOp "++" (EApp (EApp (EVar "freeAuthvars") (EVar "mctx")) (EVar "t")) (EApp (EApp (EVar "rowFreeAuthvars") (EVar "mctx")) (EVar "force"))))) (EVar "residual")) (EVar "force")) (EVar "t")))
(DTypeSig true "lowerToCurrent" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "Unit"))))
(DFunDef false "lowerToCurrent" ((PVar "mctx") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Unbound" (PVar "id") (PVar "lvl")) () (EBlock (DoLet false false (PVar "current") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (DoExpr (EIf (EBinOp ">" (EVar "lvl") (EVar "current")) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EVar "Unbound") (EVar "id")) (EApp (EApp (EApp (EApp (EApp (EVar "loweredLevel") (EVar "mctx")) (EVar "id")) (EVar "None")) (EVar "lvl")) (EVar "current")))) (ELit LUnit))))) (arm (PCon "Link" (PVar "t2")) () (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "t2"))))) (arm (PCon "TCon" PWild PWild) () (ELit LUnit)) (arm (PCon "TRigid" PWild) () (ELit LUnit)) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EBlock (DoExpr (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "b"))))) (arm (PCon "TFun" (PVar "a") (PVar "r") (PVar "b")) () (EBlock (DoExpr (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EVar "lowerRowLevels") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "r"))) (DoExpr (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "b"))))) (arm (PCon "TAuth" (PVar "q")) () (EApp (EApp (EApp (EVar "lowerAuthLevels") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "q"))) (arm (PCon "TEff" (PVar "r")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "lowerRowLevels") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "r"))) (DoExpr (ELit LUnit)))) (arm (PCon "TQual" (PVar "a") (PVar "q")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "lowerAuthLevels") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "q"))) (DoExpr (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "a")))))))
(DTypeSig true "escapedVariables" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "escapedVariables" ((PVar "mctx") (PVar "vars")) (EBlock (DoLet false false (PVar "outer") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EApp (EVar "variableEscaped") (EVar "outer")) (EApp (EVar "snd") (EVar "p"))))) (EVar "vars"))))))
(DTypeSig false "variableEscaped" (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "variableEscaped" ((PVar "outer") (PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TVar" (PVar "cell")) () (EBinOp "<=" (EApp (EVar "tyvarLevel") (EVar "cell")) (EVar "outer"))) (arm (PCon "TEff" (PVar "row")) () (EMatch (EApp (EVar "rowFlat") (EVar "row")) (arm (PTuple (PList) (PList (PVar "cell"))) () (EBinOp "<=" (EApp (EVar "effvarLevel") (EVar "cell")) (EVar "outer"))) (arm PWild () (EVar "False")))) (arm (PCon "TAuth" (PVar "q")) () (EMatch (EApp (EVar "authNorm") (EVar "q")) (arm (PCon "AVar" (PVar "cell")) () (EBinOp "<=" (EApp (EVar "authvarLevel") (EVar "cell")) (EVar "outer"))) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig true "freeGenVars" (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "freeGenVars" ((PVar "lvl") (PVar "t0")) (ELetGroup ((lgb "before" (clause ((PVar "t") (PVar "later")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EIf (EBinOp ">" (EApp (EVar "tyvarLevel") (EVar "cell")) (EVar "lvl")) (EBinOp "::" (EApp (EVar "tyvarId") (EVar "cell")) (EVar "later")) (EVar "later"))) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EApp (EApp (EVar "before") (EVar "a")) (EApp (EApp (EVar "before") (EVar "b")) (EVar "later")))) (arm (PCon "TFun" (PVar "a") PWild (PVar "b")) () (EApp (EApp (EVar "before") (EVar "a")) (EApp (EApp (EVar "before") (EVar "b")) (EVar "later")))) (arm (PCon "TQual" (PVar "a") PWild) () (EApp (EApp (EVar "before") (EVar "a")) (EVar "later"))) (arm (POr (PCon "TCon" PWild PWild) (PCon "TRigid" PWild) (PCon "TEff" PWild) (PCon "TAuth" PWild)) () (EVar "later")))))) (EApp (EApp (EVar "before") (EVar "t0")) (EListLit))))
(DTypeSig true "instantiate" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Scheme") (TyCon "Mono"))))
(DFunDef false "instantiate" ((PVar "mctx") (PCon "Forall" (PVar "ids") (PVar "evars") (PVar "avars") (PVar "residual") PWild (PVar "t"))) (EApp (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "freshSubst") (EVar "mctx")) (EVar "ids"))) (EApp (EApp (EVar "freshEffSubst") (EVar "mctx")) (EVar "evars"))) (EApp (EApp (EApp (EApp (EApp (EVar "freshAuthSubstFor") (EVar "mctx")) (EVar "avars")) (EVar "residual")) (EVar "t")) (EVar "pureRow"))) (EVar "t")))
(DTypeSig true "freshAuthSubstOpening" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Mono") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority"))) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))))))))
(DFunDef false "freshAuthSubstOpening" ((PVar "_mctx") (PList) PWild) (ETuple (EListLit) (EListLit)))
(DFunDef false "freshAuthSubstOpening" ((PVar "mctx") (PVar "ids") (PVar "body")) (EApp (EApp (EApp (EVar "freshAuthSubstOpeningIn") (EVar "mctx")) (EVar "ids")) (EApp (EApp (EVar "authCellsIn") (EVar "body")) (EVar "Map.empty"))))
(DTypeSig true "freshAuthSubstOpeningIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority"))) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))))))))
(DFunDef false "freshAuthSubstOpeningIn" ((PVar "_mctx") (PList) PWild) (ETuple (EListLit) (EListLit)))
(DFunDef false "freshAuthSubstOpeningIn" ((PVar "mctx") (PVar "ids") (PVar "cells")) (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "id")) (EBlock (DoLet false false (PVar "cell") (EApp (EApp (EApp (EVar "freshInferenceAuthvar") (EVar "mctx")) (EVar "id")) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "cells")))) (DoExpr (ETuple (EVar "id") (EVar "cell") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "ctorExistentialsRef") "value"))))))) (EVar "ids"))) (DoLet false false (PVar "opened") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple PWild (PVar "cell") (PVar "isOpen"))) (EIf (EVar "isOpen") (EListLit (EVar "cell")) (EListLit)))) (EVar "pairs"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "cell")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "authvarId") (EVar "cell"))) (ELit LUnit)) (EVar "m")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef") "value")) (EVar "opened")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedAuthvarsRef")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "cell")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "authvarId") (EVar "cell"))) (ELit LUnit)) (EVar "m")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedAuthvarsRef") "value")) (EVar "opened")))) (DoExpr (ETuple (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "id") (PVar "cell") PWild)) (ETuple (EVar "id") (EApp (EVar "AVar") (EVar "cell"))))) (EVar "pairs")) (EVar "opened")))))
(DTypeSig true "freshSubst" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))))
(DFunDef false "freshSubst" ((PVar "_mctx") (PList)) (EListLit))
(DFunDef false "freshSubst" ((PVar "mctx") (PCons (PVar "id") (PVar "rest"))) (EBlock (DoLet false false (PVar "v") (EIf (EApp (EApp (EVar "isPoisoned") (EVar "mctx")) (EVar "id")) (EApp (EVar "refusedVar") (EVar "mctx")) (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit)))) (DoExpr (EBinOp "::" (ETuple (EVar "id") (EVar "v")) (EApp (EApp (EVar "freshSubst") (EVar "mctx")) (EVar "rest"))))))
(DTypeSig true "ambiguousImportTyvarId" (TyCon "Int"))
(DFunDef false "ambiguousImportTyvarId" () (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))))
(DTypeSig true "refusedTvMap" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))))
(DFunDef false "refusedTvMap" ((PVar "mctx") (PVar "names")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "refusedVar") (EVar "mctx"))))) (EVar "names")))
(DTypeSig true "refusedVar" (TyFun (TyCon "ModuleCtx") (TyCon "Mono")))
(DFunDef false "refusedVar" ((PVar "mctx")) (EBlock (DoLet false false (PVar "id") (EBinOp "-" (EBinOp "-" (EVar "ambiguousImportTyvarId") (ELit (LInt 1))) (EApp (EApp (EVar "newTyvarId") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit)))) (DoLet false false (PVar "v") (EApp (EVar "TVar") (EApp (EVar "Ref") (EApp (EApp (EVar "Unbound") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value"))))) (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EVar "mctx")) (EVar "v")) (EVar "v"))) (DoExpr (EVar "v"))))
(DTypeSig true "freshEffSubst" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar")))))))
(DFunDef false "freshEffSubst" ((PVar "_mctx") (PList)) (EListLit))
(DFunDef false "freshEffSubst" ((PVar "mctx") (PCons (PVar "id") (PVar "rest"))) (EBlock (DoLet false false (PVar "cell") (EApp (EApp (EVar "freshInferenceEffvar") (EVar "mctx")) (ELit LUnit))) (DoExpr (EBinOp "::" (ETuple (EVar "id") (EVar "cell")) (EApp (EApp (EVar "freshEffSubst") (EVar "mctx")) (EVar "rest"))))))
(DTypeSig true "freshRecordRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar")))))))
(DFunDef false "freshRecordRows" ((PVar "mctx") (PVar "result")) (EApp (EApp (EVar "freshEffSubst") (EVar "mctx")) (EApp (EVar "IdMap.keys") (EApp (EApp (EVar "effectRoots") (EVar "result")) (EVar "Map.empty")))))
(DTypeSig false "freshAuthSubstFor" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "AuthResidual")) (TyFun (TyCon "Mono") (TyFun (TyCon "EffRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority")))))))))
(DFunDef false "freshAuthSubstFor" ((PVar "_mctx") (PList) PWild PWild PWild) (EListLit))
(DFunDef false "freshAuthSubstFor" ((PVar "mctx") (PVar "ids") (PVar "residual") (PVar "body") (PVar "force")) (EBlock (DoLet false false (PVar "related") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "residual") (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EBinOp "++" (EApp (EVar "authVars") (EFieldAccess (EVar "r") "arLower")) (EApp (EVar "authVars") (EFieldAccess (EVar "r") "arUpper")))))) (EApp (EMethodRef "map") (ELam ((PVar "cell")) (ETuple (EApp (EVar "authvarId") (EVar "cell")) (EVar "cell"))))) (EVar "Map.fromList"))) (DoLet false false (PVar "cells") (EApp (EApp (EVar "authCellsIn") (EVar "body")) (EApp (EApp (EVar "authRowCells") (EVar "force")) (EVar "related")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "id")) (ETuple (EVar "id") (EApp (EVar "AVar") (EApp (EApp (EApp (EVar "freshInferenceAuthvar") (EVar "mctx")) (EVar "id")) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "cells"))))))) (EVar "ids")))))
(DTypeSig true "freshInferenceAuthvar" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyApp (TyCon "Ref") (TyCon "Authvar"))))))
(DFunDef false "freshInferenceAuthvar" ((PVar "mctx") PWild (PCon "Some" (PVar "source"))) (EApp (EApp (EApp (EApp (EVar "freshAuthvarRanged") (EVar "mctx")) (EApp (EVar "authvarDomain") (EVar "source"))) (EApp (EVar "authvarIsPattern") (EVar "source"))) (EApp (EApp (EMethodRef "map") (EVar "withoutBound")) (EApp (EVar "authvarBinder") (EVar "source")))))
(DFunDef false "freshInferenceAuthvar" ((PVar "mctx") (PVar "id") (PCon "None")) (EIf (EBinOp "&&" (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "patternAuthIdsRef") "value")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "ctorExistentialsRef") "value")))) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the pattern-ranging authority variable #")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "id")))) (ELit (LString " has no cell in the scheme that quantifies it, so its range would be lost at instantiation")))) (EApp (EApp (EApp (EVar "freshAuthvar") (EVar "mctx")) (EVar "PUnit")) (EVar "None"))))
(DTypeSig false "freeAuthvars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "freeAuthvars" ((PVar "mctx") (PVar "t")) (EApp (EApp (EVar "generalizableAuthvars") (EVar "mctx")) (EApp (EVar "IdMap.values") (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EVar "Map.empty")))))
(DTypeSig false "rowFreeAuthvars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffRow") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "rowFreeAuthvars" ((PVar "mctx") (PVar "row")) (EApp (EApp (EVar "generalizableAuthvars") (EVar "mctx")) (EApp (EVar "IdMap.values") (EApp (EApp (EVar "authRowCells") (EVar "row")) (EVar "Map.empty")))))
(DTypeSig false "generalizableAuthvars" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "generalizableAuthvars" ((PVar "mctx") (PVar "cells")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "cell")) (EIf (EBinOp ">" (EApp (EVar "authvarLevel") (EVar "cell")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EListLit (EApp (EVar "authvarId") (EVar "cell"))) (EListLit)))) (EVar "cells")))
(DTypeSig false "defaultSourcelessAuthorities" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "EffRow") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "defaultSourcelessAuthorities" ((PVar "mctx") (PVar "declared") (PVar "force") (PVar "t")) (EBlock (DoLet false false (PVar "sources") (EApp (EApp (EVar "qualifierAuthIds") (EVar "t")) (EVar "declared"))) (DoLet false false (PVar "candidates") (EApp (EVar "IdMap.values") (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EApp (EApp (EVar "authRowCells") (EVar "force")) (EVar "Map.empty"))))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "cell")) (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "authvarLevel") (EVar "cell")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "sources")))) (EApp (EApp (EVar "linkAuthvar") (EVar "cell")) (EApp (EVar "authTop") (EApp (EVar "authvarDomain") (EVar "cell")))) (ELit LUnit)))) (ELit LUnit)) (EVar "candidates")))))
(DTypeSig true "lowerAuthLevels" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "lowerAuthLevels" (PWild PWild (PCon "AConst" PWild)) (ELit LUnit))
(DFunDef false "lowerAuthLevels" ((PVar "mctx") (PVar "level") (PVar "q")) (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") (PVar "lvl") (PVar "top") (PVar "pat") (PVar "name")) () (EIf (EBinOp ">" (EVar "lvl") (EVar "level")) (EBlock (DoLet false false (PVar "lowered") (EApp (EApp (EApp (EApp (EApp (EVar "loweredLevel") (EVar "mctx")) (EVar "id")) (EApp (EVar "authvarName") (EVar "cell"))) (EVar "lvl")) (EVar "level"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EApp (EApp (EApp (EVar "AUnbound") (EVar "id")) (EVar "lowered")) (EVar "top")) (EVar "pat")) (EVar "name"))))) (ELit LUnit))) (arm (PCon "ALink" PWild PWild PWild PWild) () (ELit LUnit))))) (ELit LUnit)) (EApp (EVar "authVars") (EVar "q"))))
(DTypeSig true "freshTvMap" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))))
(DFunDef false "freshTvMap" ((PVar "_mctx") (PList)) (EListLit))
(DFunDef false "freshTvMap" ((PVar "mctx") (PCons (PVar "n") (PVar "rest"))) (EBinOp "::" (ETuple (EVar "n") (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit))) (EApp (EApp (EVar "freshTvMap") (EVar "mctx")) (EVar "rest"))))
(DTypeSig true "freshEffMap" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Effvar")))))))
(DFunDef false "freshEffMap" ((PVar "_mctx") (PList)) (EListLit))
(DFunDef false "freshEffMap" ((PVar "mctx") (PCons (PVar "n") (PVar "rest"))) (EBinOp "::" (ETuple (EVar "n") (EApp (EApp (EVar "freshEffvar") (EVar "mctx")) (ELit LUnit))) (EApp (EApp (EVar "freshEffMap") (EVar "mctx")) (EVar "rest"))))
(DTypeSig true "freshAuthBinderRanged" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyTuple (TyCon "String") (TyCon "Param")) (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Authvar")))))))
(DFunDef false "freshAuthBinderRanged" ((PVar "mctx") (PVar "pat") (PTuple (PVar "n") (PVar "top"))) (ETuple (EVar "n") (EApp (EApp (EApp (EApp (EVar "freshAuthvarRanged") (EVar "mctx")) (EVar "top")) (EVar "pat")) (EApp (EVar "Some") (EApp (EVar "plainBinder") (EVar "n"))))))
(DTypeSig true "withWrittenDomain" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "EffAtomTy")))) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Authvar"))))))
(DFunDef false "withWrittenDomain" ((PVar "written") (PTuple (PVar "n") (PVar "cell"))) (EBlock (DoLet false false (PVar "domain") (EApp (EVar "binderDomainSurface") (EApp (EApp (EVar "optionOr") (EVar "None")) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "written"))))) (DoExpr (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") (PVar "level") (PVar "top") (PVar "pat") PWild) () (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EApp (EApp (EApp (EVar "AUnbound") (EVar "id")) (EVar "level")) (EVar "top")) (EVar "pat")) (EApp (EVar "Some") (ERecordCreate "AuthBinder" ((fa "abName" (EVar "n")) (fa "abDomain" (EVar "domain")) (fa "abBound" (EVar "None")))))))) (arm (PCon "ALink" PWild PWild PWild PWild) () (ELit LUnit)))) (DoExpr (ETuple (EVar "n") (EVar "cell")))))
(DTypeSig true "namedArgDomains" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "EffAtomTy"))))))
(DFunDef false "namedArgDomains" ((PCon "TyFun" (PCon "TyNamed" (PVar "n") PWild (PVar "d")) (PVar "b"))) (EBinOp "::" (ETuple (EVar "n") (EVar "d")) (EApp (EVar "namedArgDomains") (EVar "b"))))
(DFunDef false "namedArgDomains" ((PCon "TyFun" PWild (PVar "b"))) (EApp (EVar "namedArgDomains") (EVar "b")))
(DFunDef false "namedArgDomains" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "namedArgDomains") (EVar "t")))
(DFunDef false "namedArgDomains" (PWild) (EListLit))
(DTypeSig true "freshAuthvar" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Param") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Ref") (TyCon "Authvar"))))))
(DFunDef false "freshAuthvar" ((PVar "mctx") (PVar "top") (PVar "name")) (EApp (EApp (EApp (EApp (EVar "freshAuthvarRanged") (EVar "mctx")) (EVar "top")) (EVar "False")) (EApp (EApp (EMethodRef "map") (EVar "plainBinder")) (EVar "name"))))
(DTypeSig true "freshAuthvarRanged" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Param") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "AuthBinder")) (TyApp (TyCon "Ref") (TyCon "Authvar")))))))
(DFunDef false "freshAuthvarRanged" ((PVar "mctx") (PVar "top") (PVar "pat") (PVar "binder")) (EBlock (DoLet false false (PVar "id") (EApp (EApp (EVar "newEffvarId") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (DoExpr (EIf (EVar "pat") (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "patternAuthIdsRef")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (ELit LUnit)) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "patternAuthIdsRef") "value"))) (ELit LUnit))) (DoExpr (EApp (EVar "Ref") (EApp (EApp (EApp (EApp (EApp (EVar "AUnbound") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "top")) (EVar "pat")) (EVar "binder"))))))
(DTypeSig true "authSlotNamesIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyVar "a")))) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "authSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "TyApp" (PVar "a") (PVar "b"))) (EMatch (EApp (EVar "tyAppSpine") (EApp (EApp (EVar "TyApp") (EVar "a")) (EVar "b"))) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EMatch (EApp (EApp (EApp (EVar "appliedKinds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (EVar "args")) (arm (PCon "Some" (PVar "kinds")) () (EBinOp "++" (EApp (EApp (EVar "readSlots") (EVar "kinds")) (EVar "args")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots"))) (EVar "args")))) (arm PWild () (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "b")))))) (arm (PTuple (PCon "TyVar" (PVar "h")) (PVar "args")) () (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "h")) (EVar "scope")) (arm (PCon "Some" (PVar "kinds")) () (EBinOp "++" (EApp (EApp (EVar "readSlots") (EVar "kinds")) (EVar "args")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots"))) (EVar "args")))) (arm (PCon "None") () (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "b")))))) (arm PWild () (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "b"))))))
(DFunDef false "authSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "b"))))
(DFunDef false "authSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots"))) (EVar "ts")))
(DFunDef false "authSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "t")))
(DFunDef false "authSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "t")))
(DFunDef false "authSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "t")))
(DFunDef false "authSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "t")))
(DFunDef false "authSlotNamesIn" ((PVar "_mctx") PWild PWild (POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig true "atomBindersIn" (TyFun (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "List") (TyVar "a"))) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "atomBindersIn" (PWild (PCon "TyVar" PWild)) (EListLit))
(DFunDef false "atomBindersIn" (PWild (PRec "TyCon" ((rf "tyConName" PWild)) false)) (EListLit))
(DFunDef false "atomBindersIn" ((PVar "readAtom") (PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "atomBindersIn") (EVar "readAtom")) (EVar "a")) (EApp (EApp (EVar "atomBindersIn") (EVar "readAtom")) (EVar "b"))))
(DFunDef false "atomBindersIn" ((PVar "readAtom") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "atomBindersIn") (EVar "readAtom")) (EVar "a")) (EApp (EApp (EVar "atomBindersIn") (EVar "readAtom")) (EVar "b"))))
(DFunDef false "atomBindersIn" ((PVar "readAtom") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "atomBindersIn") (EVar "readAtom"))) (EVar "ts")))
(DFunDef false "atomBindersIn" ((PVar "readAtom") (PCon "TyEffect" (PVar "atoms") PWild (PVar "t"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "readAtom")) (EVar "atoms")) (EApp (EApp (EVar "atomBindersIn") (EVar "readAtom")) (EVar "t"))))
(DFunDef false "atomBindersIn" ((PVar "readAtom") (PCon "TyRow" (PVar "atoms") PWild PWild)) (EApp (EApp (EDictApp "flatMap") (EVar "readAtom")) (EVar "atoms")))
(DFunDef false "atomBindersIn" (PWild (PCon "TyAuth" PWild PWild)) (EListLit))
(DFunDef false "atomBindersIn" ((PVar "readAtom") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "atomBindersIn") (EVar "readAtom")) (EVar "t")))
(DFunDef false "atomBindersIn" ((PVar "readAtom") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EVar "atomBindersIn") (EVar "readAtom")) (EVar "t")))
(DFunDef false "atomBindersIn" ((PVar "readAtom") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EVar "atomBindersIn") (EVar "readAtom")) (EVar "t")))
(DTypeSig false "defaultDeferredPatLitsIn" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "defaultDeferredPatLitsIn" ((PVar "dyn") (PVar "lvl") (PVar "t")) (EMatch (EApp (EVar "openPatLits") (EFieldAccess (EVar "dyn") "dcModule")) (arm (PList) () (ELit LUnit)) (arm (PVar "lits") () (EApp (EApp (EApp (EVar "defaultPatLitVarsIn") (EVar "dyn")) (EApp (EApp (EVar "freeGenVars") (EVar "lvl")) (EVar "t"))) (EVar "lits")))))
(DTypeSig false "openPatLits" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "List") (TyCon "Mono"))))
(DFunDef false "openPatLits" ((PVar "mctx")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "patLitOpen") "value") (arm (PList) () (EListLit)) (arm (PVar "lits") () (EBlock (DoLet false false (PVar "open") (EApp (EApp (EVar "filterList") (EVar "isBareTyvarMono")) (EVar "lits"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "patLitOpen")) (EVar "open"))) (DoExpr (EVar "open"))))))
(DTypeSig true "settlePatLitsDeclared" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))
(DFunDef false "settlePatLitsDeclared" ((PVar "dyn") (PVar "declared")) (EMatch (EApp (EVar "openPatLits") (EFieldAccess (EVar "dyn") "dcModule")) (arm (PList) () (ELit LUnit)) (arm (PVar "lits") () (EApp (EApp (EApp (EVar "defaultPatLitVarsIn") (EVar "dyn")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "declared"))) (EVar "lits")))))
(DTypeSig true "settlePatLitsSince" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))
(DFunDef false "settlePatLitsSince" ((PVar "dyn") (PVar "before") (PVar "declared")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "patLitDeferred") "value") (arm (PList) () (ELit LUnit)) (arm (PVar "deferred") () (EApp (EApp (EApp (EVar "defaultPatLitVarsIn") (EVar "dyn")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "declared"))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "a") PWild PWild)) (EVar "a"))) (EApp (EApp (EVar "take") (EBinOp "-" (EApp (EVar "listLen") (EVar "deferred")) (EVar "before"))) (EVar "deferred")))))))
(DTypeSig false "defaultPatLitVarsIn" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))
(DFunDef false "defaultPatLitVarsIn" ((PVar "dyn") (PVar "quantified") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "a") (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EVar "normalize") (EVar "a")) (arm (PCon "TVar" (PVar "cell")) () (EIf (EApp (EApp (EVar "containsI") (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "quantified")) (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EApp (EVar "tconBuiltin") (ELit (LString "Int")))) (EVar "a")) (ELit LUnit))) (arm PWild () (ELit LUnit)))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "settleFieldReads" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyCon "Unit"))))
(DFunDef false "settleFieldReads" ((PVar "mctx") (PVar "final")) (EApp (EApp (EVar "settleFieldReadsWhere") (EVar "mctx")) (ELam ((PVar "read")) (EBinOp "||" (EApp (EVar "heldReceiverKnown") (EVar "read")) (EVar "final")))))
(DTypeSig true "settleReadyReads" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "settleReadyReads" ((PVar "mctx")) (EBlock (DoLet false false (PVar "reached") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EVar "settleFieldReadsWhere") (EVar "mctx")) (ELam ((PVar "read")) (EMatch (EVar "read") (arm (PCon "HeldFieldRead" (PVar "receiver") (PVar "through") PWild PWild) ((GBool (EApp (EVar "heldReceiverKnown") (EVar "read")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "reached")) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EBinOp "::" (EVar "receiver") (EVar "through"))) (EFieldAccess (EVar "reached") "value")))) (DoExpr (EVar "True")))) (arm PWild () (EVar "False")))))) (DoExpr (EFieldAccess (EVar "reached") "value"))))
(DTypeSig false "settleFieldReadsWhere" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "HeldFieldRead") (TyCon "Bool")) (TyCon "Unit"))))
(DFunDef false "settleFieldReadsWhere" ((PVar "mctx") (PVar "due")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldReadsHeld") "value") (arm (PList) () (ELit LUnit)) (arm (PVar "held") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldReadsHeld")) (EListLit))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "settleFieldReadsGo") (EVar "due")) (EApp (EVar "reverseL") (EVar "held")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldReadsHeld")) (EBinOp "++" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldReadsHeld") "value") (EApp (EVar "reverseL") (EVar "kept")))))))))
(DTypeSig false "settleFieldReadsGo" (TyFun (TyFun (TyCon "HeldFieldRead") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "HeldFieldRead")) (TyApp (TyCon "List") (TyCon "HeldFieldRead")))))
(DFunDef false "settleFieldReadsGo" (PWild (PList)) (EListLit))
(DFunDef false "settleFieldReadsGo" ((PVar "due") (PCons (PVar "read") (PVar "rest"))) (EIf (EApp (EVar "due") (EVar "read")) (EBlock (DoExpr (EApp (EVar "settleHeldFieldRead") (EVar "read"))) (DoExpr (EApp (EApp (EVar "settleFieldReadsGo") (EVar "due")) (EVar "rest")))) (EBinOp "::" (EVar "read") (EApp (EApp (EVar "settleFieldReadsGo") (EVar "due")) (EVar "rest")))))
(DTypeSig false "heldReceiverKnown" (TyFun (TyCon "HeldFieldRead") (TyCon "Bool")))
(DFunDef false "heldReceiverKnown" ((PCon "HeldFieldRead" (PVar "receiver") PWild PWild PWild)) (EMatch (EApp (EVar "normalize") (EVar "receiver")) (arm (PCon "TVar" PWild) () (EVar "False")) (arm PWild () (EVar "True"))))
(DTypeSig false "settleHeldFieldRead" (TyFun (TyCon "HeldFieldRead") (TyCon "Unit")))
(DFunDef false "settleHeldFieldRead" ((PCon "HeldFieldRead" PWild PWild PWild (PVar "settle"))) (EApp (EVar "settle") (ELit LUnit)))
(DTypeSig false "refReadClosing" (TyFun (TyCon "Int") (TyFun (TyCon "HeldFieldRead") (TyCon "Bool"))))
(DFunDef false "refReadClosing" ((PVar "level") (PCon "HeldFieldRead" (PVar "receiver") PWild (PVar "isValue") PWild)) (EBinOp "&&" (EVar "isValue") (EApp (EApp (EVar "varDeeperThan") (EVar "level")) (EVar "receiver"))))
(DTypeSig false "varDeeperThan" (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "varDeeperThan" ((PVar "level") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Unbound" PWild (PVar "lvl")) () (EBinOp ">" (EVar "lvl") (EVar "level"))) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "keepFieldReadsMonomorphic" (TyFun (TyCon "ModuleCtx") (TyCon "Unit")))
(DFunDef false "keepFieldReadsMonomorphic" ((PVar "mctx")) (EApp (EApp (EDictApp "each") (EApp (EVar "lowerHeldFieldRead") (EVar "mctx"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldReadsHeld") "value")))
(DTypeSig false "lowerHeldFieldRead" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "HeldFieldRead") (TyCon "Unit"))))
(DFunDef false "lowerHeldFieldRead" ((PVar "mctx") (PCon "HeldFieldRead" (PVar "receiver") (PVar "through") PWild PWild)) (EBlock (DoExpr (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "receiver"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "lowerToCurrent") (EVar "mctx"))) (EVar "through")))))
(DTypeSig false "keepIndexDiscardsMonomorphic" (TyFun (TyCon "ModuleCtx") (TyCon "Unit")))
(DFunDef false "keepIndexDiscardsMonomorphic" ((PVar "mctx")) (EIf (EBinOp ">" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 0))) (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "container") PWild PWild)) (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "container")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "indexDiscardsHeld") "value")) (ELit LUnit)))
(DTypeSig true "unifyAll" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))
(DFunDef false "unifyAll" ((PVar "dyn") (PVar "t") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "x") (PVar "xs"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "t")) (EVar "x"))) (DoExpr (EApp (EVar "go") (EVar "xs"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "qualConstraintDecl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "CDeclared")))))
(DFunDef false "qualConstraintDecl" ((PVar "mctx") (PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "qualConstraintKey") (EVar "mctx")) (EVar "name"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "src") (PVar "origin")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "qualPredicateSlots") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "src")) (EVar "origin"))) (ELam ((PVar "slots")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "qualDeclOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "src")) (EVar "origin")) (EVar "slots"))))))))))
(DTypeSig true "qualPredicateSlots" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))))
(DFunDef false "qualPredicateSlots" ((PVar "gctx") (PVar "src") (PVar "origin")) (EMatch (EApp (EApp (EApp (EVar "lookupQualPayload") (EVar "src")) (EVar "origin")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunPredicateSlotsQualRef") "value")) (arm (PCon "Some" (PVar "slots")) () (EApp (EVar "Some") (EVar "slots"))) (arm (PCon "None") () (EIf (EBinOp "&&" (EBinOp "==" (EVar "src") (EVar "preludeModuleId")) (EApp (EApp (EVar "isPreludeDictName") (EVar "gctx")) (EVar "origin"))) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the prelude function '")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString "' has a constrained signature and no recorded constraint row, so a call to it would lose its dictionary")))) (EVar "None")))))
(DTypeSig false "isPreludeDictName" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isPreludeDictName" ((PVar "gctx") (PVar "n")) (EMatch (EFieldAccess (EFieldAccess (EVar "gctx") "markSetsRef") "value") (arm (PCon "Some" (PVar "ms")) () (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "ms") "msPreludeDictNames"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "qualDeclOf" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyCon "CDeclared"))))))
(DFunDef false "qualDeclOf" ((PVar "gctx") (PVar "src") (PVar "origin") (PVar "stored")) (EBlock (DoLet false false (PVar "slots") (EApp (EVar "predicateSlotCSlots") (EVar "stored"))) (DoExpr (ERecordCreate "CDeclared" ((fa "cdSlots" (EVar "slots")) (fa "cdPrefix" (EApp (EApp (EVar "clampPrefix") (EVar "slots")) (EApp (EApp (EApp (EVar "lookupQualPayload") (EVar "src")) (EVar "origin")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunConstraintDeclaredQualRef") "value")))) (fa "cdArgs" (EApp (EVar "predicateSlotArgs") (EVar "stored"))))))))
(DTypeSig true "qualConstraintKey" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "qualConstraintKey" ((PVar "mctx") (PVar "name")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "src")) (ETuple (EVar "src") (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentImportOriginsRef") "value")))))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentImportDefinersRef") "value"))))
(DTypeSig true "lookupQualPayload" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "QualTable") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "lookupQualPayload" ((PVar "src") (PVar "name") (PVar "t")) (EApp (EVar "head") (EApp (EApp (EApp (EVar "qualRowsAt") (EVar "src")) (EVar "name")) (EVar "t"))))
(DTypeSig true "clampPrefix" (TyFun (TyApp (TyCon "List") (TyCon "CSlot")) (TyFun (TyApp (TyCon "Option") (TyCon "CDeclaredPrefix")) (TyCon "CDeclaredPrefix"))))
(DFunDef false "clampPrefix" (PWild (PCon "None")) (EVar "CDPUnknown"))
(DFunDef false "clampPrefix" (PWild (PCon "Some" (PCon "CDPUnknown"))) (EVar "CDPUnknown"))
(DFunDef false "clampPrefix" ((PVar "slots") (PCon "Some" (PCon "CDPLen" (PVar "k")))) (EApp (EVar "CDPLen") (EApp (EApp (EVar "minI") (EVar "k")) (EApp (EVar "listLen") (EVar "slots")))))
(DTypeSig true "instantiateTracked" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Scheme") (TyTuple (TyCon "Mono") (TyCon "MethodInstantiationSubst")))))
(DFunDef false "instantiateTracked" ((PVar "mctx") (PVar "scheme")) (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EVar "instantiateMethodTracked") (EVar "mctx")) (EVar "scheme"))) (DoExpr (ETuple (EFieldAccess (EVar "inst") "mtiBody") (EFieldAccess (EVar "inst") "mtiSubstitution")))))
(DTypeSig true "instantiateMethodTracked" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Scheme") (TyCon "MethodTrackedInstantiation"))))
(DFunDef false "instantiateMethodTracked" ((PVar "mctx") (PCon "Forall" (PVar "ids") (PVar "evars") (PVar "avars") (PVar "residual") (PVar "force") (PVar "body"))) (EBlock (DoLet false false (PVar "typeSubst") (EApp (EApp (EVar "freshSubst") (EVar "mctx")) (EVar "ids"))) (DoLet false false (PVar "effectSubst") (EApp (EApp (EVar "freshEffSubst") (EVar "mctx")) (EVar "evars"))) (DoLet false false (PVar "authSubst") (EApp (EApp (EApp (EApp (EApp (EVar "freshAuthSubstFor") (EVar "mctx")) (EVar "avars")) (EVar "residual")) (EVar "body")) (EVar "force"))) (DoExpr (ERecordCreate "MethodTrackedInstantiation" ((fa "mtiBody" (EApp (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "typeSubst")) (EVar "effectSubst")) (EVar "authSubst")) (EVar "body"))) (fa "mtiForce" (EApp (EApp (EApp (EApp (EVar "substRow") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "effectSubst")) (EVar "authSubst")) (EVar "force"))) (fa "mtiResidual" (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (ERecordCreate "AuthResidual" ((fa "arLower" (EApp (EApp (EVar "substAuth") (EVar "authSubst")) (EFieldAccess (EVar "r") "arLower"))) (fa "arUpper" (EApp (EApp (EVar "substAuth") (EVar "authSubst")) (EFieldAccess (EVar "r") "arUpper"))) (fa "arExact" (EFieldAccess (EVar "r") "arExact")))))) (EVar "residual"))) (fa "mtiSubstitution" (ERecordCreate "MethodInstantiationSubst" ((fa "misTypeSubst" (EVar "typeSubst")) (fa "misEffectSubst" (EVar "effectSubst")) (fa "misAuthSubst" (EVar "authSubst"))))))))))
(DTypeSig true "forceInstantiation" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "MethodTrackedInstantiation") (TyCon "Mono")))))
(DFunDef false "forceInstantiation" ((PVar "mctx") (PVar "name") (PVar "inst")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "performEffect") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "curEffect")) (EFieldAccess (EVar "inst") "mtiForce"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "r")) (EApp (EApp (EApp (EApp (EApp (EVar "wantAuthorityFrom") (EVar "mctx")) (EApp (EVar "Some") (EVar "name"))) (EFieldAccess (EVar "r") "arExact")) (EFieldAccess (EVar "r") "arLower")) (EFieldAccess (EVar "r") "arUpper")))) (ELit LUnit)) (EFieldAccess (EVar "inst") "mtiResidual"))) (DoExpr (EFieldAccess (EVar "inst") "mtiBody"))))
(DTypeSig true "instantiateValueTracked" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyCon "MethodTrackedInstantiation")))))
(DFunDef false "instantiateValueTracked" ((PVar "mctx") (PVar "name") (PVar "scheme")) (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EVar "instantiateMethodTracked") (EVar "mctx")) (EVar "scheme"))) (DoLet false false PWild (EApp (EApp (EApp (EVar "forceInstantiation") (EVar "mctx")) (EVar "name")) (EVar "inst"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "grants") "gsLastInst")) (EApp (EVar "Some") (ETuple (EVar "scheme") (EFieldAccess (EFieldAccess (EVar "inst") "mtiSubstitution") "misAuthSubst") (EFieldAccess (EFieldAccess (EVar "inst") "mtiSubstitution") "misEffectSubst"))))) (DoExpr (EVar "inst"))))
(DTypeSig true "zipSlotVecs" (TyFun (TyApp (TyCon "List") (TyCon "CSlot")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "zipSlotVecs" ((PList) PWild) (EListLit))
(DFunDef false "zipSlotVecs" ((PCons (PVar "s") (PVar "rest")) (PList)) (EBinOp "::" (ETuple (EVar "s") (EListLit)) (EApp (EApp (EVar "zipSlotVecs") (EVar "rest")) (EListLit))))
(DFunDef false "zipSlotVecs" ((PCons (PVar "s") (PVar "rest")) (PCons (PVar "v") (PVar "vs"))) (EBinOp "::" (ETuple (EVar "s") (EVar "v")) (EApp (EApp (EVar "zipSlotVecs") (EVar "rest")) (EVar "vs"))))
(DTypeSig true "noteNumlitCtx" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "JoinContext") (TyCon "Unit"))))))
(DFunDef false "noteNumlitCtx" ((PVar "mctx") (PVar "a") (PVar "b") (PVar "kind")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "tagNumlitCtxIf") (EVar "mctx")) (EVar "a")) (EVar "b")) (EVar "kind"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "tagNumlitCtxIf") (EVar "mctx")) (EVar "b")) (EVar "a")) (EVar "kind")))))
(DTypeSig false "tagNumlitCtxIf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "JoinContext") (TyCon "Unit"))))))
(DFunDef false "tagNumlitCtxIf" ((PVar "mctx") (PVar "v") (PVar "other") (PVar "kind")) (EIf (EApp (EVar "hasHeadTycon") (EVar "other")) (EApp (EApp (EApp (EVar "tagAllLitLocs") (EVar "mctx")) (EVar "v")) (EVar "kind")) (EIf (EVar "otherwise") (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "tagAllLitLocs" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "JoinContext") (TyCon "Unit")))))
(DFunDef false "tagAllLitLocs" ((PVar "mctx") (PVar "v") (PVar "kind")) (EMatch (EApp (EApp (EVar "IdMap.get") (EApp (EVar "rootIdOf") (EVar "v"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitOpen") "value")) (arm (PCon "Some" (PVar "lits")) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitCtxTags")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "tags") (PVar "l")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "locSpanKey") (EVar "l"))) (EVar "kind")) (EVar "tags")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitCtxTags") "value")) (EApp (EVar "litLocList") (EVar "lits"))))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig true "calleeArrow" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyTuple (TyCon "Mono") (TyCon "EffRow") (TyCon "Mono")))))
(DFunDef false "calleeArrow" ((PVar "dyn") (PVar "ft")) (EMatch (EApp (EVar "normalize") (EVar "ft")) (arm (PCon "TFun" (PVar "dom") (PVar "row") (PVar "res")) () (ETuple (EVar "dom") (EVar "row") (EVar "res"))) (arm PWild () (EBlock (DoLet false false (PVar "dom") (EApp (EApp (EVar "freshVar") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "row") (EApp (EApp (EVar "openRow") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "res") (EApp (EApp (EVar "freshVar") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "ft")) (EApp (EApp (EApp (EVar "TFun") (EVar "dom")) (EVar "row")) (EVar "res")))) (DoExpr (ETuple (EVar "dom") (EVar "row") (EVar "res")))))))
(DTypeSig true "refStored" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyCon "Mono"))))
(DFunDef false "refStored" ((PVar "dyn") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TApp" (PCon "TCon" (PLit (LString "Ref")) PWild) (PVar "inner")) () (EVar "inner")) (arm PWild () (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "freshVar") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "t")) (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "Ref")))) (EVar "inner")))) (DoExpr (EVar "inner"))))))
(DTypeSig true "instantiateLegacyVarTracked" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Scheme") (TyCon "MethodTrackedInstantiation"))))))
(DFunDef false "instantiateLegacyVarTracked" ((PVar "mctx") (PVar "x") (PVar "id") (PVar "s")) (EMatch (EApp (EApp (EApp (EVar "lookupSchemeObls") (EVar "x")) (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeObligationsRef") "value")) (arm (PCon "Some" (PVar "obs")) () (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EApp (EVar "instantiateValueTracked") (EVar "mctx")) (EVar "x")) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordSchemeCallObligations") (EVar "mctx")) (EVar "id")) (EVar "obs")) (EFieldAccess (EVar "inst") "mtiSubstitution"))) (DoExpr (EVar "inst")))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "declaredCrossModuleObls") (EVar "mctx")) (EVar "x")) (arm (PCon "Some" (PVar "obs")) () (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EApp (EVar "instantiateValueTracked") (EVar "mctx")) (EVar "x")) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordSchemeCallObligations") (EVar "mctx")) (EVar "id")) (EVar "obs")) (EFieldAccess (EVar "inst") "mtiSubstitution"))) (DoExpr (EVar "inst")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "instantiateValueTracked") (EVar "mctx")) (EVar "x")) (EVar "s")))))))
(DTypeSig true "declaredCrossModuleObls" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "VecObl"))))))
(DFunDef false "declaredCrossModuleObls" ((PVar "mctx") (PVar "x")) (EMatch (EApp (EApp (EVar "qualConstraintDecl") (EVar "mctx")) (EVar "x")) (arm (PCon "Some" (PVar "d")) () (EApp (EVar "Some") (EApp (EVar "vecOblsOfSlotVecs") (EApp (EApp (EVar "zipSlotVecs") (EFieldAccess (EVar "d") "cdSlots")) (EFieldAccess (EVar "d") "cdArgs"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "qualSchemeOblsFor") (EVar "mctx")) (EVar "x")) (arm (PCon "Some" (PVar "obs")) () (EApp (EVar "Some") (EVar "obs"))) (arm (PCon "None") () (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "coreSchemeObligationsRef") "value")))))))
(DTypeSig false "qualSchemeOblsFor" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "VecObl"))))))
(DFunDef false "qualSchemeOblsFor" ((PVar "mctx") (PVar "name")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "importedSchemeOblsRef") "value")))
(DTypeSig false "vecOblsOfSlotVecs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono")))) (TyApp (TyCon "List") (TyCon "VecObl"))))
(DFunDef false "vecOblsOfSlotVecs" ((PList)) (EListLit))
(DFunDef false "vecOblsOfSlotVecs" ((PCons (PTuple (PVar "s") (PVar "v")) (PVar "rest"))) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "s") "csIface") "irName") (ELit (LString ""))) (EApp (EVar "vecOblsOfSlotVecs") (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EVar "xmodVecObl") (EVar "s")) (EVar "v")) (EApp (EVar "vecOblsOfSlotVecs") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "xmodVecObl" (TyFun (TyCon "CSlot") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "VecObl"))))
(DFunDef false "xmodVecObl" ((PVar "s") (PVar "v")) (EIf (EBinOp "==" (EFieldAccess (EVar "s") "csId") (ELit (LInt 0))) (ERecordCreate "VecObl" ((fa "voIface" (EFieldAccess (EVar "s") "csIface")) (fa "voIds" (EListLit)) (fa "voArgs" (EVar "v")))) (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "v")) (EApp (EVar "isEmptyL") (EApp (EApp (EDictApp "flatMap") (EVar "xmodOblArgId")) (EVar "v")))) (ERecordCreate "VecObl" ((fa "voIface" (EFieldAccess (EVar "s") "csIface")) (fa "voIds" (EListLit (EFieldAccess (EVar "s") "csId"))) (fa "voArgs" (EListLit)))) (EIf (EVar "otherwise") (ERecordCreate "VecObl" ((fa "voIface" (EFieldAccess (EVar "s") "csIface")) (fa "voIds" (EApp (EApp (EDictApp "flatMap") (EVar "xmodOblArgId")) (EVar "v"))) (fa "voArgs" (EVar "v")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "recordSchemeCallObligations" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyFun (TyCon "MethodInstantiationSubst") (TyCon "Unit"))))))
(DFunDef false "recordSchemeCallObligations" ((PVar "mctx") (PVar "originId") (PVar "xs0") (PVar "subst")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "o") (PVar "rest"))) (EMatch (EApp (EApp (EApp (EVar "substVecOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")) (EVar "subst")) (arm (PCon "Some" (PVar "monos")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "recordObl") (EVar "mctx")) (ERecordCreate "Predicate" ((fa "iface" (EFieldAccess (EVar "o") "voIface")) (fa "args" (EVar "monos"))))) (EVar "originId")) (EVar "PSchemeReinst")) (EFieldAccess (EVar "mctx") "mcLoc"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "substVecOblArgs" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "VecObl") (TyFun (TyCon "MethodInstantiationSubst") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "substVecOblArgs" ((PVar "gctx") (PVar "o") (PVar "subst")) (EIf (EApp (EVar "isEmptyL") (EFieldAccess (EVar "o") "voArgs")) (EApp (EApp (EVar "substMonos") (EFieldAccess (EVar "o") "voIds")) (EFieldAccess (EVar "subst") "misTypeSubst")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "substOblArgs") (EVar "gctx")) (EFieldAccess (EVar "o") "voIds")) (EFieldAccess (EVar "o") "voArgs")) (EVar "subst")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "lookupSchemeObls" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "VecObl")))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "lookupSchemeObls" ((PVar "x") (PLit (LInt 0)) (PVar "table")) (EApp (EApp (EVar "lookupSchemeOblsByName") (EVar "x")) (EVar "table")))
(DFunDef false "lookupSchemeObls" ((PVar "x") (PVar "id") (PVar "table0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PTuple (PTuple (PVar "n2") (PVar "i2")) (PVar "v")) (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "i2") (EVar "id")) (EBinOp "==" (EVar "n2") (EVar "x"))) (EApp (EVar "Some") (EVar "v")) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "table0"))))
(DTypeSig false "lookupSchemeOblsByName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "VecObl")))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "VecObl"))))))
(DFunDef false "lookupSchemeOblsByName" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupSchemeOblsByName" ((PVar "x") (PCons (PTuple (PTuple (PVar "n2") PWild) (PVar "v")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "n2") (EVar "x")) (EApp (EVar "Some") (EVar "v")) (EIf (EVar "otherwise") (EApp (EApp (EVar "lookupSchemeOblsByName") (EVar "x")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "unifyInto" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "unifyInto" ((PVar "dyn") (PVar "pos") (PVar "e") (PVar "a")) (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoOrd") (EVar "dyn")) (EVar "False")) (EVar "pos")) (EVar "e")) (EVar "a")))
(DTypeSig true "unifyIntoOrd" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "unifyIntoOrd" ((PVar "dyn") (PVar "valueFirst") (PVar "pos") (PVar "e") (PVar "a")) (EBlock (DoExpr (EIf (EBinOp "||" (EApp (EVar "monoHasPackedArrow") (EVar "e")) (EApp (EVar "monoHasPackedArrow") (EVar "a"))) (EIf (EVar "pos") (EApp (EApp (EApp (EApp (EVar "recordFileValueFlow") (EFieldAccess (EVar "dyn") "dcModule")) (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc")) (EVar "e")) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "recordFileValueFlow") (EFieldAccess (EVar "dyn") "dcModule")) (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc")) (EVar "a")) (EVar "e"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "valueFirst")) (EVar "pos")) (EVar "e")) (EVar "a")))))
(DTypeSig false "unifyIntoStep" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "unifyIntoStep" ((PVar "dyn") (PVar "valueFirst") (PVar "pos") (PVar "e") (PVar "a")) (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoN") (EVar "dyn")) (EVar "valueFirst")) (EVar "pos")) (EApp (EVar "normalize") (EVar "e"))) (EApp (EVar "normalize") (EVar "a"))))
(DTypeSig false "unifyIntoN" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild (PCon "True") (PCon "TVar" (PVar "cell")) (PAs "lower" (PCon "TFun" PWild PWild PWild))) (EApp (EApp (EApp (EVar "bindValueUpper") (EVar "dyn")) (EVar "cell")) (EVar "lower")))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild (PCon "True") (PCon "TVar" (PVar "cell")) (PAs "lower" (PCon "TApp" PWild PWild))) (EApp (EApp (EApp (EVar "bindValueUpper") (EVar "dyn")) (EVar "cell")) (EVar "lower")))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild (PCon "False") (PAs "lower" (PCon "TFun" PWild PWild PWild)) (PCon "TVar" (PVar "cell"))) (EApp (EApp (EApp (EVar "bindValueUpper") (EVar "dyn")) (EVar "cell")) (EVar "lower")))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild (PCon "False") (PAs "lower" (PCon "TApp" PWild PWild)) (PCon "TVar" (PVar "cell"))) (EApp (EApp (EApp (EVar "bindValueUpper") (EVar "dyn")) (EVar "cell")) (EVar "lower")))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild (PCon "True") (PCon "TVar" (PVar "cell")) (PAs "lower" (PCon "TQual" PWild PWild))) (EApp (EApp (EApp (EVar "bindValueUpper") (EVar "dyn")) (EVar "cell")) (EVar "lower")))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild (PCon "False") (PAs "lower" (PCon "TQual" PWild PWild)) (PCon "TVar" (PVar "cell"))) (EApp (EApp (EApp (EVar "bindValueUpper") (EVar "dyn")) (EVar "cell")) (EVar "lower")))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild PWild (PCon "TVar" (PVar "cell")) (PAs "t" (PCon "TQual" PWild PWild))) (EApp (EApp (EApp (EVar "bindVar") (EVar "dyn")) (EVar "cell")) (EVar "t")))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild PWild (PAs "t" (PCon "TQual" PWild PWild)) (PCon "TVar" (PVar "cell"))) (EApp (EApp (EApp (EVar "bindVar") (EVar "dyn")) (EVar "cell")) (EVar "t")))
(DFunDef false "unifyIntoN" ((PVar "dyn") (PVar "vf") (PVar "pos") (PCon "TQual" (PVar "e") (PVar "qe")) (PCon "TQual" (PVar "a") (PVar "qa"))) (EBlock (DoExpr (EIf (EVar "pos") (EApp (EApp (EApp (EVar "wantAuthority") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "qa")) (EVar "qe")) (EApp (EApp (EApp (EVar "wantAuthority") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "qe")) (EVar "qa")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "vf")) (EVar "pos")) (EVar "e")) (EVar "a")))))
(DFunDef false "unifyIntoN" ((PVar "dyn") (PVar "vf") (PVar "pos") (PCon "TQual" (PVar "e") (PVar "qe")) (PVar "a")) (EBlock (DoExpr (EIf (EVar "pos") (EApp (EApp (EApp (EVar "wantAuthority") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "authTop") (EApp (EVar "authDomainTop") (EVar "qe")))) (EVar "qe")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "vf")) (EVar "pos")) (EVar "e")) (EVar "a")))))
(DFunDef false "unifyIntoN" ((PVar "dyn") (PVar "vf") (PVar "pos") (PVar "e") (PCon "TQual" (PVar "a") (PVar "qa"))) (EBlock (DoExpr (EIf (EVar "pos") (ELit LUnit) (EApp (EApp (EApp (EVar "wantAuthority") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "authTop") (EApp (EVar "authDomainTop") (EVar "qa")))) (EVar "qa")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "vf")) (EVar "pos")) (EVar "e")) (EVar "a")))))
(DFunDef false "unifyIntoN" ((PVar "dyn") PWild PWild (PCon "TAuth" (PVar "qe")) (PCon "TAuth" (PVar "qa"))) (EApp (EApp (EApp (EVar "unifyIndex") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "qa")) (EVar "qe")))
(DFunDef false "unifyIntoN" ((PVar "dyn") (PVar "vf") (PVar "pos") (PCon "TFun" (PVar "e1") (PVar "er") (PVar "e2")) (PCon "TFun" (PVar "a1") (PVar "ar") (PVar "a2"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "vf")) (EApp (EVar "not") (EVar "pos"))) (EVar "e1")) (EVar "a1"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "rowInto") (EVar "dyn")) (EVar "pos")) (EApp (EVar "effrowNorm") (EVar "er"))) (EApp (EVar "effrowNorm") (EVar "ar")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "vf")) (EVar "pos")) (EVar "e2")) (EVar "a2")))))
(DFunDef false "unifyIntoN" ((PVar "dyn") (PVar "vf") (PVar "pos") (PAs "e" (PCon "TApp" (PVar "e1") (PVar "e2"))) (PAs "a" (PCon "TApp" (PVar "a1") (PVar "a2")))) (EIf (EApp (EApp (EVar "spineHeadsClash") (EVar "e")) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "unifyOrdered") (EVar "dyn")) (EVar "vf")) (EVar "e")) (EVar "a")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "slotVariance") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "e1")) (arm (PCon "SlotCovariant") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "vf")) (EVar "pos")) (EVar "e1")) (EVar "a1"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "vf")) (EVar "pos")) (EVar "e2")) (EVar "a2"))))) (arm (PCon "SlotFixed") () (EApp (EApp (EApp (EApp (EVar "unifyOrdered") (EVar "dyn")) (EVar "vf")) (EVar "e")) (EVar "a"))) (arm (PCon "SlotUnseen") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoUnseen") (EVar "dyn")) (EVar "vf")) (EVar "pos")) (EVar "e1")) (EVar "e2")) (EVar "a1")) (EVar "a2")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "unifyIntoN" ((PVar "dyn") (PVar "vf") PWild (PVar "e") (PVar "a")) (EApp (EApp (EApp (EApp (EVar "unifyOrdered") (EVar "dyn")) (EVar "vf")) (EVar "e")) (EVar "a")))
(DTypeSig false "unifyIntoUnseen" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))))
(DFunDef false "unifyIntoUnseen" ((PVar "dyn") (PVar "vf") (PVar "pos") (PVar "e1") (PVar "e2") (PVar "a1") (PVar "a2")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "unifyOrdered") (EVar "dyn")) (EVar "vf")) (EVar "e1")) (EVar "a1"))) (DoExpr (EMatch (EApp (EApp (EVar "slotVariance") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "e1")) (arm (PCon "SlotCovariant") () (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoStep") (EVar "dyn")) (EVar "vf")) (EVar "pos")) (EVar "e2")) (EVar "a2"))) (arm (POr (PCon "SlotFixed") (PCon "SlotUnseen")) () (EApp (EApp (EApp (EApp (EVar "unifyOrdered") (ERecordUpdate (EVar "dyn") ((fa "dcNonCovariant" (EVar "True"))))) (EVar "vf")) (EVar "e2")) (EVar "a2")))))))
(DTypeSig false "bindValueUpper" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "bindValueUpper" ((PVar "dyn") (PVar "cell") (PVar "lower")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "occursCheckFailed")) (EVar "False"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "occursAdjust") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "tyvarId") (EVar "cell"))) (EApp (EVar "tyvarLevel") (EVar "cell"))) (EVar "lower"))) (DoExpr (EIf (EApp (EVar "not") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "occursCheckFailed") "value")) (EBlock (DoLet false false (PVar "upper") (EApp (EApp (EVar "optionOrFresh") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EApp (EVar "joinProducedEnvelope") (EApp (EApp (EApp (EVar "valueJoinOps") (EVar "dyn")) (EVar "JoinArgument")) (EVar "collectValueAllowance"))) (EListLit (ETuple (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc") (EVar "lower")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordFileValueFlow") (EFieldAccess (EVar "dyn") "dcModule")) (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc")) (EVar "upper")) (EVar "lower"))) (DoExpr (EApp (EApp (EApp (EVar "bindVar") (EVar "dyn")) (EVar "cell")) (EVar "upper")))) (ELit LUnit)))))
(DTypeSig false "collectValueAllowance" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyCon "EffRow"))))
(DFunDef false "collectValueAllowance" ((PVar "dyn") (PVar "rows")) (EBlock (DoLet false false (PVar "cell") (EApp (EApp (EVar "freshInferenceEffvar") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "EffectSolver.registerValueAllowance") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "effectSummaries")) (EVar "cell"))) (DoLet false false (PVar "upper") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "cell")))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "lower")) (EApp (EApp (EApp (EApp (EVar "rowInto") (EVar "dyn")) (EVar "True")) (EVar "upper")) (EVar "lower")))) (ELit LUnit)) (EVar "rows"))) (DoExpr (EVar "upper"))))
(DTypeSig false "unifyOrdered" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "unifyOrdered" ((PVar "dyn") (PCon "True") (PVar "e") (PVar "a")) (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "a")) (EVar "e")))
(DFunDef false "unifyOrdered" ((PVar "dyn") (PCon "False") (PVar "e") (PVar "a")) (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "e")) (EVar "a")))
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
(DTypeSig true "monoHasNonCovariantSlot" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "monoHasNonCovariantSlot" ((PVar "mctx") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "monoSlotNonCovariant") (EVar "mctx")) (EVar "a")) (EApp (EApp (EVar "monoHasNonCovariantSlot") (EVar "mctx")) (EVar "a"))) (EApp (EApp (EVar "monoHasNonCovariantSlot") (EVar "mctx")) (EVar "b")))) (arm (PCon "TFun" (PVar "a") PWild (PVar "b")) () (EBinOp "||" (EApp (EApp (EVar "monoHasNonCovariantSlot") (EVar "mctx")) (EVar "a")) (EApp (EApp (EVar "monoHasNonCovariantSlot") (EVar "mctx")) (EVar "b")))) (arm (POr (PCon "TVar" PWild) (PCon "TCon" PWild PWild) (PCon "TRigid" PWild) (PCon "TEff" PWild) (PCon "TQual" PWild PWild) (PCon "TAuth" PWild)) () (EVar "False"))))
(DTypeSig false "monoSlotNonCovariant" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "monoSlotNonCovariant" ((PVar "mctx") (PVar "hd")) (EMatch (EApp (EApp (EVar "slotVariance") (EVar "mctx")) (EVar "hd")) (arm (PCon "SlotCovariant") () (EVar "False")) (arm (POr (PCon "SlotFixed") (PCon "SlotUnseen")) () (EVar "True"))))
(DData Private "SlotVariance" () ((variant "SlotCovariant" (ConPos)) (variant "SlotFixed" (ConPos)) (variant "SlotUnseen" (ConPos))) ())
(DTypeSig false "slotVariance" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "SlotVariance"))))
(DFunDef false "slotVariance" ((PVar "mctx") (PVar "hd")) (EApp (EVar "nextSlot") (EApp (EApp (EVar "openSlotPolarities") (EVar "mctx")) (EVar "hd"))))
(DTypeSig false "nextSlot" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Polarity"))) (TyCon "SlotVariance")))
(DFunDef false "nextSlot" ((PCon "Some" (PCons (PCon "PCo") PWild))) (EVar "SlotCovariant"))
(DFunDef false "nextSlot" ((PCon "Some" (PCons PWild PWild))) (EVar "SlotFixed"))
(DFunDef false "nextSlot" ((POr (PCon "Some" (PList)) (PCon "None"))) (EVar "SlotUnseen"))
(DTypeSig false "openSlotPolarities" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Polarity"))))))
(DFunDef false "openSlotPolarities" ((PVar "mctx") (PVar "head")) (EMatch (EApp (EVar "headTyconMono") (EVar "head")) (arm (PCon "Some" (PCon "HkDecl" (PVar "key"))) () (EBlock (DoLet false false (PVar "slot") (EApp (EVar "monoSpineDepth") (EVar "head"))) (DoExpr (EMatch (EApp (EApp (EVar "paramPolaritiesOf") (EVar "mctx")) (EVar "key")) (arm (PCon "Some" (PVar "polarities")) () (EApp (EVar "Some") (EApp (EApp (EVar "drop") (EVar "slot")) (EVar "polarities")))) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (EApp (EVar "drop") (EVar "slot"))) (EApp (EVar "builtinPolarities") (EVar "key")))))))) (arm PWild () (EVar "None"))))
(DTypeSig true "builtinPolarities" (TyFun (TyCon "TabKey") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Polarity")))))
(DFunDef false "builtinPolarities" ((PCon "TkIdent" (PCon "Ident" (PCon "NsType") (PVar "origin") (PVar "name")))) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "identOriginFold") (EVar "True")) (ELam (PWild) (EVar "False"))) (EVar "origin"))) (EVar "None") (EIf (EBinOp "==" (EVar "name") (ELit (LString "List"))) (EApp (EVar "Some") (EListLit (EVar "PCo"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "arity")) (EApp (EApp (EVar "replicate") (EVar "arity")) (EVar "PCo")))) (EApp (EVar "tupleTagArity") (EVar "name"))))))
(DFunDef false "builtinPolarities" (PWild) (EVar "None"))
(DTypeSig true "applicationRowTyped" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "EffRow"))))))
(DFunDef false "applicationRowTyped" ((PVar "dyn") (PVar "ft") (PVar "xt") (PVar "result")) (EMatch (EApp (EVar "normalize") (EVar "ft")) (arm (PCon "TFun" (PVar "dom") (PVar "row") (PVar "res")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "argumentIntoTyped") (EVar "dyn")) (EVar "dom")) (EVar "xt"))) (DoExpr (EApp (EApp (EApp (EVar "bindFrom") (EVar "dyn")) (EVar "result")) (EVar "res"))) (DoExpr (EVar "row")))) (arm PWild () (EBlock (DoLet false false (PVar "unknown") (EApp (EApp (EVar "openRow") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "ft")) (EApp (EApp (EApp (EVar "TFun") (EVar "xt")) (EVar "unknown")) (EVar "result")))) (DoExpr (EVar "unknown"))))))
(DTypeSig false "argumentIntoTyped" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "argumentIntoTyped" ((PVar "dyn") (PVar "dom") (PVar "xt")) (EMatch (EApp (EVar "normalize") (EVar "dom")) (arm (PCon "TQual" (PVar "d") (PVar "q")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "unknownAtSlot") (EVar "dyn")) (EVar "xt")) (EVar "d")) (EVar "q"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "unifyInto") (EVar "dyn")) (EVar "True")) (EVar "d")) (EVar "xt"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "wantSlotAuthority") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "xt")) (EApp (EApp (EVar "typeAuthority") (EApp (EVar "authDomainTop") (EVar "q"))) (EVar "xt"))) (EVar "q"))))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "unifyInto") (EVar "dyn")) (EVar "True")) (EVar "dom")) (EVar "xt")))))
(DTypeSig true "operandSlot" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "operandSlot" ((PVar "dyn") (PVar "lt") (PVar "rt")) (EIf (EBinOp "||" (EApp (EVar "monoHasQualifier") (EMethodRef "lt")) (EApp (EVar "monoHasQualifier") (EVar "rt"))) (EBlock (DoLet false false (PVar "slot") (EApp (EApp (EVar "freshVar") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "unifyInto") (EVar "dyn")) (EVar "True")) (EVar "slot")) (EMethodRef "lt"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "unifyInto") (EVar "dyn")) (EVar "True")) (EVar "slot")) (EVar "rt"))) (DoExpr (EVar "slot"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt"))) (DoExpr (EMethodRef "lt")))))
(DTypeSig true "joinValueTypes" (TyFun (TyCon "DynCtx") (TyFun (TyCon "JoinContext") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono"))) (TyCon "Mono")))))
(DFunDef false "joinValueTypes" ((PVar "dyn") (PVar "context") (PVar "values")) (EBlock (DoLet false false (PVar "upper") (EApp (EApp (EVar "optionOrFresh") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EApp (EVar "joinProduced") (EApp (EApp (EApp (EVar "valueJoinOps") (EVar "dyn")) (EVar "context")) (ELam (PWild) (EApp (EVar "collectRows") (EApp (EVar "joinCellOf") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph")))))) (EVar "values")))) (DoLet false false PWild (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "loc") (PVar "lower"))) (EApp (EApp (EApp (EApp (EVar "recordFileValueFlow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "loc")) (EVar "upper")) (EVar "lower")))) (EVar "values"))) (DoExpr (EVar "upper"))))
(DTypeSig true "valueJoinOps" (TyFun (TyCon "DynCtx") (TyFun (TyCon "JoinContext") (TyFun (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyCon "EffRow"))) (TyApp (TyCon "ValueJoinOps") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "valueJoinOps" ((PVar "dyn") (PVar "context") (PVar "collector")) (EBlock (DoLet false false (PVar "ops") (EApp (EApp (EApp (EVar "decidingJoinOps") (EVar "dyn")) (EVar "context")) (EVar "collector"))) (DoExpr (ERecordUpdate (EVar "ops") ((fa "vjoDefer" (ELam ((PVar "values")) (EApp (EApp (EApp (EApp (EVar "deferJoin") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "context")) (EVar "collector")) (EVar "values")))))))))
(DTypeSig false "decidingJoinOps" (TyFun (TyCon "DynCtx") (TyFun (TyCon "JoinContext") (TyFun (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyCon "EffRow"))) (TyApp (TyCon "ValueJoinOps") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "decidingJoinOps" ((PVar "dyn") (PVar "context") (PVar "collector")) (ERecordCreate "ValueJoinOps" ((fa "vjoEqual" (EApp (EApp (EVar "joinValueEqual") (EVar "dyn")) (EVar "context"))) (fa "vjoCovariants" (EApp (EVar "producedSlotCovariants") (EFieldAccess (EVar "dyn") "dcModule"))) (fa "vjoFreshType" (EApp (EVar "freshVar") (EFieldAccess (EVar "dyn") "dcModule"))) (fa "vjoFreshRow" (EApp (EVar "openRow") (EFieldAccess (EVar "dyn") "dcModule"))) (fa "vjoCollectRows" (EApp (EVar "collector") (EVar "dyn"))) (fa "vjoFreshAuth" (ELam ((PVar "top")) (EApp (EVar "AVar") (EApp (EApp (EApp (EVar "freshAuthvar") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "top")) (EVar "None"))))) (fa "vjoCollectAuth" (EApp (EVar "collectAuthAllowance") (EFieldAccess (EVar "dyn") "dcModule"))) (fa "vjoDefer" (ELam (PWild) (EVar "None"))))))
(DTypeSig false "deferJoin" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "JoinContext") (TyFun (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyCon "EffRow"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono"))) (TyApp (TyCon "Option") (TyCon "Mono")))))))
(DFunDef false "deferJoin" ((PVar "mctx") (PVar "context") (PVar "collector") (PVar "values")) (EIf (EBinOp "&&" (EApp (EVar "EffectSolver.hasSummaryScope") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EApp (EVar "distinctVariables") (EVar "values"))) (EBlock (DoLet false false (PVar "result") (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef")) (EBinOp "::" (ERecordCreate "PendingJoin" ((fa "pjResult" (EVar "result")) (fa "pjValues" (EVar "values")) (fa "pjLevel" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (fa "pjContext" (EVar "context")) (fa "pjCollector" (EVar "collector")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinRoots")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "rootIdOf") (EVar "result"))) (ELit LUnit)) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinRoots") "value")))) (DoExpr (EApp (EVar "Some") (EVar "result")))) (EVar "None")))
(DTypeSig false "distinctVariables" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono"))) (TyCon "Bool")))
(DFunDef false "distinctVariables" ((PVar "values")) (EBlock (DoLet false false (PVar "roots") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple PWild (PVar "value"))) (EMatch (EApp (EVar "normalize") (EVar "value")) (arm (PCon "TVar" (PVar "cell")) () (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "tyvarId") (EVar "cell"))) (ELit LUnit)) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EVar "Map.empty")) (EVar "values"))) (DoExpr (EBinOp ">=" (EApp (EVar "listLen") (EApp (EVar "IdMap.keys") (EVar "roots"))) (ELit (LInt 2))))))
(DTypeSig true "resolvePendingJoins" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "resolvePendingJoins" ((PVar "dyn") (PVar "level")) (ELetGroup ((lgb "go" (clause ((PLit LUnit)) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "pendingJoinsRef") "value") (arm (PCons (PVar "pj") (PVar "rest")) () (EIf (EBinOp ">=" (EFieldAccess (EVar "pj") "pjLevel") (EVar "level")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "pendingJoinsRef")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "resolvePendingJoin") (EVar "dyn")) (EVar "pj"))) (DoExpr (EApp (EVar "go") (ELit LUnit)))) (ELit LUnit))) (arm (PList) () (ELit LUnit)))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig true "resolveShapedJoins" (TyFun (TyCon "DynCtx") (TyCon "Unit")))
(DFunDef false "resolveShapedJoins" ((PVar "dyn")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "dyn") "dcModule")) (DoLet false false (PVar "level") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (DoLet false false (PTuple (PVar "shaped") (PVar "kept")) (EApp (EApp (EVar "partition") (ELam ((PVar "pj")) (EBinOp "&&" (EBinOp ">=" (EFieldAccess (EVar "pj") "pjLevel") (EVar "level")) (EApp (EApp (EVar "anyList") (ELam ((PVar "value")) (EApp (EVar "not") (EApp (EVar "isUnshaped") (EApp (EVar "snd") (EVar "value")))))) (EFieldAccess (EVar "pj") "pjValues"))))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef") "value"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef")) (EVar "kept"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "resolvePendingJoin") (EVar "dyn"))) (EVar "shaped")))))
(DTypeSig true "resolveClosedJoins" (TyFun (TyCon "DynCtx") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "resolveClosedJoins" ((PVar "dyn")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "dyn") "dcModule")) (DoLet false false (PVar "level") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (DoLet false false (PTuple (PVar "closed") (PVar "kept")) (EApp (EApp (EVar "partition") (ELam ((PVar "pj")) (EBinOp "&&" (EBinOp ">=" (EFieldAccess (EVar "pj") "pjLevel") (EVar "level")) (EApp (EApp (EVar "allList") (ELam ((PVar "value")) (EApp (EVar "monoClosed") (EApp (EVar "snd") (EVar "value"))))) (EFieldAccess (EVar "pj") "pjValues"))))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef") "value"))) (DoLet false false (PVar "reached") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "pj")) (EApp (EVar "monoUnboundIds") (EFieldAccess (EVar "pj") "pjResult")))) (EVar "closed"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "closed")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef")) (EVar "kept"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "resolvePendingJoin") (EVar "dyn"))) (EVar "closed")))) (ELit LUnit))) (DoExpr (EVar "reached"))))
(DTypeSig true "settlePendingJoins" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "settlePendingJoins" ((PVar "dyn") (PVar "level")) (EBlock (DoLet false false (PVar "postponed") (EApp (EApp (EApp (EVar "settlePending") (EVar "dyn")) (EVar "level")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "pendingJoinsRef")) (EBinOp "++" (EApp (EVar "reverseL") (EVar "postponed")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "pendingJoinsRef") "value"))))))
(DTypeSig false "settlePending" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PendingJoin")) (TyApp (TyCon "List") (TyCon "PendingJoin"))))))
(DFunDef false "settlePending" ((PVar "dyn") (PVar "level") (PVar "postponed0")) (ELetGroup ((lgb "go" (clause ((PVar "postponed")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "pendingJoinsRef") "value") (arm (PCons (PVar "pj") (PVar "rest")) () (EIf (EBinOp ">=" (EFieldAccess (EVar "pj") "pjLevel") (EVar "level")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "pendingJoinsRef")) (EVar "rest"))) (DoExpr (EIf (EApp (EApp (EVar "joinOfOuterVariables") (EVar "level")) (EVar "pj")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "lowerTyvarLevel") (EFieldAccess (EVar "dyn") "dcModule")) (EBinOp "-" (EVar "level") (ELit (LInt 1)))) (EFieldAccess (EVar "pj") "pjResult"))) (DoExpr (EApp (EVar "go") (EBinOp "::" (ERecordUpdate (EVar "pj") ((fa "pjLevel" (EBinOp "-" (EVar "level") (ELit (LInt 1)))))) (EVar "postponed"))))) (EBlock (DoExpr (EApp (EApp (EVar "resolvePendingJoin") (EVar "dyn")) (EVar "pj"))) (DoExpr (EApp (EVar "go") (EVar "postponed"))))))) (EVar "postponed"))) (arm (PList) () (EVar "postponed")))))) (EApp (EVar "go") (EVar "postponed0"))))
(DTypeSig false "joinOfOuterVariables" (TyFun (TyCon "Int") (TyFun (TyCon "PendingJoin") (TyCon "Bool"))))
(DFunDef false "joinOfOuterVariables" ((PVar "level") (PVar "pj")) (EBinOp "&&" (EApp (EVar "isUnshaped") (EFieldAccess (EVar "pj") "pjResult")) (EApp (EApp (EVar "allList") (ELam ((PVar "value")) (EApp (EApp (EVar "isOuterVariable") (EVar "level")) (EApp (EVar "snd") (EVar "value"))))) (EFieldAccess (EVar "pj") "pjValues"))))
(DTypeSig false "isOuterVariable" (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "isOuterVariable" ((PVar "level") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EBinOp "<" (EApp (EVar "tyvarLevel") (EVar "cell")) (EVar "level"))) (arm PWild () (EVar "False"))))
(DTypeSig false "lowerTyvarLevel" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "lowerTyvarLevel" ((PVar "mctx") (PVar "level") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Unbound" (PVar "id") (PVar "old")) () (EIf (EBinOp ">" (EVar "old") (EVar "level")) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EVar "Unbound") (EVar "id")) (EApp (EApp (EApp (EApp (EApp (EVar "loweredLevel") (EVar "mctx")) (EVar "id")) (EVar "None")) (EVar "old")) (EVar "level")))) (ELit LUnit))) (arm (PCon "Link" PWild) () (ELit LUnit)))) (arm PWild () (ELit LUnit))))
(DTypeSig true "postponePendingJoins" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "postponePendingJoins" ((PVar "mctx") (PVar "level")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef")) (EApp (EApp (EVar "lowerPending") (EVar "level")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef") "value"))))
(DTypeSig false "lowerPending" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PendingJoin")) (TyApp (TyCon "List") (TyCon "PendingJoin")))))
(DFunDef false "lowerPending" ((PVar "level") (PCons (PVar "pj") (PVar "rest"))) (EIf (EBinOp ">=" (EFieldAccess (EVar "pj") "pjLevel") (EVar "level")) (EBinOp "::" (ERecordUpdate (EVar "pj") ((fa "pjLevel" (EBinOp "-" (EVar "level") (ELit (LInt 1)))))) (EApp (EApp (EVar "lowerPending") (EVar "level")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "lowerPending" (PWild (PVar "pending")) (EVar "pending"))
(DTypeSig false "resolvePendingJoin" (TyFun (TyCon "DynCtx") (TyFun (TyCon "PendingJoin") (TyCon "Unit"))))
(DFunDef false "resolvePendingJoin" ((PVar "dyn") (PVar "pj")) (EMatch (EApp (EVar "normalize") (EFieldAccess (EVar "pj") "pjResult")) (arm (PCon "TVar" PWild) () (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EFieldAccess (EVar "pj") "pjResult")) (EApp (EApp (EVar "resolveDeferredJoin") (EApp (EApp (EApp (EVar "decidingJoinOps") (EVar "dyn")) (EFieldAccess (EVar "pj") "pjContext")) (EFieldAccess (EVar "pj") "pjCollector"))) (EFieldAccess (EVar "pj") "pjValues")))) (arm PWild () (EApp (EApp (EVar "settleShapedJoins") (EVar "dyn")) (EListLit (EVar "pj"))))))
(DTypeSig false "collectAuthAllowance" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Authority")) (TyCon "Authority"))))
(DFunDef false "collectAuthAllowance" ((PVar "mctx") (PVar "lowers")) (EBlock (DoLet false false (PVar "top") (EMatch (EVar "lowers") (arm (PCons (PVar "q") PWild) () (EApp (EVar "authDomainTop") (EVar "q"))) (arm (PList) () (EVar "PUnit")))) (DoLet false false (PVar "cell") (EApp (EApp (EApp (EVar "freshAuthvar") (EVar "mctx")) (EVar "top")) (EVar "None"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "q")) (EApp (EApp (EApp (EVar "wantAuthority") (EVar "mctx")) (EVar "q")) (EApp (EVar "AVar") (EVar "cell"))))) (ELit LUnit)) (EVar "lowers"))) (DoExpr (EApp (EVar "AVar") (EVar "cell")))))
(DTypeSig true "optionOrFresh" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyCon "Mono"))))
(DFunDef false "optionOrFresh" ((PVar "mctx") (PCon "None")) (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit)))
(DFunDef false "optionOrFresh" ((PVar "_mctx") (PCon "Some" (PVar "value"))) (EVar "value"))
(DTypeSig false "joinValueEqual" (TyFun (TyCon "DynCtx") (TyFun (TyCon "JoinContext") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "joinValueEqual" ((PVar "outer") (PVar "context") (PVar "loc") (PVar "left") (PVar "right")) (EApp (EApp (EApp (EVar "unifyIn") (EApp (EApp (EApp (EApp (EApp (EVar "joinDyn") (EVar "outer")) (EVar "context")) (EVar "loc")) (EVar "left")) (EVar "right"))) (EVar "left")) (EVar "right")))
(DTypeSig false "joinValueInto" (TyFun (TyCon "DynCtx") (TyFun (TyCon "JoinContext") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "joinValueInto" ((PVar "outer") (PVar "context") (PVar "loc") (PVar "result") (PVar "value")) (EApp (EApp (EApp (EVar "bindFrom") (EApp (EApp (EApp (EApp (EApp (EVar "joinDyn") (EVar "outer")) (EVar "context")) (EVar "loc")) (EVar "result")) (EVar "value"))) (EVar "result")) (EVar "value")))
(DTypeSig false "joinDyn" (TyFun (TyCon "DynCtx") (TyFun (TyCon "JoinContext") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "DynCtx")))))))
(DFunDef false "joinDyn" ((PVar "outer") (PVar "context") (PVar "loc") (PVar "left") (PVar "right")) (EBlock (DoLet false false (PVar "dyn") (EApp (EApp (EVar "dynAtIfSome") (EVar "loc")) (EVar "outer"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "noteNumlitCtx") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "left")) (EVar "right")) (EVar "context"))) (DoExpr (ERecordUpdate (EVar "dyn") ((fa "dcJoin" (EApp (EVar "Some") (EVar "context"))))))))
(DTypeSig true "producedSlotCovariants" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Bool")))))
(DFunDef false "producedSlotCovariants" ((PVar "mctx") (PVar "head")) (EMatch (EApp (EApp (EVar "openSlotPolarities") (EVar "mctx")) (EVar "head")) (arm (PCon "Some" (PVar "polarities")) () (EApp (EApp (EMethodRef "map") (EVar "isCovariantPolarity")) (EVar "polarities"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "isCovariantPolarity" (TyFun (TyCon "Polarity") (TyCon "Bool")))
(DFunDef false "isCovariantPolarity" ((PCon "PCo")) (EVar "True"))
(DFunDef false "isCovariantPolarity" (PWild) (EVar "False"))
(DTypeSig true "raiseAuthvarLevel" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Unit"))))
(DFunDef false "raiseAuthvarLevel" ((PVar "level") (PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") PWild (PVar "top") (PVar "pat") (PVar "name")) () (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EApp (EApp (EApp (EVar "AUnbound") (EVar "id")) (EVar "level")) (EVar "top")) (EVar "pat")) (EVar "name")))) (arm (PCon "ALink" PWild PWild PWild PWild) () (ELit LUnit))))
(DTypeSig true "polarityAt" (TyFun (TyApp (TyCon "List") (TyCon "Polarity")) (TyFun (TyCon "Int") (TyCon "Polarity"))))
(DFunDef false "polarityAt" ((PList) PWild) (EVar "PCo"))
(DFunDef false "polarityAt" ((PCons (PVar "q") (PVar "rest")) (PVar "i")) (EIf (EBinOp "<=" (EVar "i") (ELit (LInt 0))) (EVar "q") (EApp (EApp (EVar "polarityAt") (EVar "rest")) (EBinOp "-" (EVar "i") (ELit (LInt 1))))))
(DTypeSig true "freshVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "freshVars" ((PVar "mctx") (PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit)) (EApp (EApp (EVar "freshVars") (EVar "mctx")) (EBinOp "-" (EVar "n") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "lowerOwnedRoot" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "lowerOwnedRoot" ((PVar "mctx") (PVar "owner") (PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TVar" (PVar "cell")) () (EIf (EBinOp "==" (EApp (EVar "tyvarLevel") (EVar "cell")) (EVar "owner")) (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "m")) (ELit LUnit))) (arm PWild () (ELit LUnit))))
(DTypeSig true "monoUnboundVarLevels" (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "monoUnboundVarLevels" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EListLit (ETuple (EApp (EVar "tyvarId") (EVar "cell")) (EApp (EVar "tyvarLevel") (EVar "cell"))))) (arm (PCon "TCon" PWild PWild) () (EListLit)) (arm (PCon "TRigid" PWild) () (EListLit)) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EBinOp "++" (EApp (EVar "monoUnboundVarLevels") (EVar "a")) (EApp (EVar "monoUnboundVarLevels") (EVar "b")))) (arm (PCon "TFun" (PVar "a") PWild (PVar "b")) () (EBinOp "++" (EApp (EVar "monoUnboundVarLevels") (EVar "a")) (EApp (EVar "monoUnboundVarLevels") (EVar "b")))) (arm (PCon "TEff" PWild) () (EListLit)) (arm (PCon "TAuth" PWild) () (EListLit)) (arm (PCon "TQual" (PVar "a") PWild) () (EApp (EVar "monoUnboundVarLevels") (EVar "a")))))
(DTypeSig true "recordFileValueFlow" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "recordFileValueFlow" ((PVar "mctx") (PVar "loc") (PVar "upper") (PVar "lower")) (EApp (EApp (EVar "wPush") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fileValueFlows")) (ETuple (EVar "loc") (EVar "upper") (EVar "lower"))))
(DTypeSig true "unifySourceDomains" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyFun (TyCon "Mono") (TyCon "DynCtx"))) (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "unifySourceDomains" ((PVar "dyn") (PVar "meeting") (PVar "arity") (PVar "owned") (PVar "actual")) (EIf (EBinOp "<=" (EVar "arity") (ELit (LInt 0))) (ELit LUnit) (EMatch (ETuple (EApp (EVar "normalize") (EVar "owned")) (EApp (EVar "normalize") (EVar "actual"))) (arm (PTuple (PCon "TFun" (PVar "domain") PWild (PVar "result")) (PCon "TFun" (PVar "param") PWild (PVar "body"))) () (EBlock (DoLet false false (PTuple (PVar "here") (PVar "later")) (EMatch (EVar "meeting") (arm (PCons (PVar "at") (PVar "rest")) () (ETuple (EApp (EVar "at") (EVar "domain")) (EVar "rest"))) (arm (PList) () (ETuple (EVar "dyn") (EListLit))))) (DoLet false false (PTuple (PVar "taken") (PVar "given")) (EApp (EApp (EApp (EVar "flowSides") (EVar "here")) (EVar "param")) (EVar "domain"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "here")) (EVar "given")) (EVar "taken"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifySourceDomains") (EVar "dyn")) (EVar "later")) (EBinOp "-" (EVar "arity") (ELit (LInt 1)))) (EVar "result")) (EVar "body"))))) (arm PWild () (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "owned")) (EVar "actual"))))))
