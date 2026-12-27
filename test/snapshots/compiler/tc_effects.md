# META
source_lines=2316
stages=DESUGAR,MARK
# SOURCE
-- tc_effects: the effect checks inference runs at binding boundaries and impl bodies (escape,
-- summary failures, rigidity, index-only variables), the authority an argument carries into its
-- application (`argumentAuthority`), and the local-binding summaries and registrations; wires the
-- `effect_*` leaves into inference.  Grant recording and file-bound values are `tc_grants`.
--
-- Spec: EFFECTS section 5, section 6.2-6.9.
--
-- Placement: declarations are placed by R1-R6 of the Phase 4 module table,
-- compiler/ARCHITECTURE-PLAYBOOK.md section 6.
-- Closure rule: this module may not import `types.typecheck`, nor any of `tc_occurrence`,
-- `tc_mark`, `tc_groups`, `tc_pat`, `tc_infer_records`, `tc_infer`, `tc_elab`, `tc_global`,
-- `tc_stamp`, `tc_module`.

import support.diag_codes.{DiagCode(..)}
import types.tc_types.{
  PredicateSlot,
  WholeLabelRead(..),
  BindingRole(..),
  AbsorptionEvent(..),
  GrantBinder(..),
  GrantCallee(..),
  GrantOcc(..),
  MethodGrant(..),
  DynCtx,
  GraphCtx,
  GroupCtx,
  PendingEscape(..),
  Kind,
  ModuleCtx,
  NumBoundaryDisposition,
  ObligationSite,
  OpenEffectScope(..),
  ScopedMember,
  TcEnv,
  UObligation,
  siteFor,
}
import types.tc_mono.{
  oncePerVars,
  authCellsIn,
  authIdsIn,
  effvarLevel,
  monoUnboundIds,
  qualifierAuthIds,
  allArrowEffs,
  authRoots,
  authRowRoots,
  containsI,
  effectCells,
  effectRoots,
  effectRowRoots,
  joinCellOf,
  monoIndexEffvarIds,
  newEffvarId,
  peelQual,
  rowTailId,
  schemeIds,
  tyAppSpine,
  liveTailId,
  anyContainsI,
  atomAtTop,
  unquantifiedRowIds,
  effVarTailIds,
  hasDupI,
  isPreludeOrigin,
  tconBuiltin,
}
import types.tc_diag_text.{
  aliasesHeadRowMsg,
  authorityUnheldHelp,
  authorityUnheldMsg,
  authorityWholeLabelHelp,
  authorityWholeLabelMsg,
  argAtomsMsgFor,
  argOnlyEffVarMsg,
  collapsesEffvarsMsg,
  effectEscapeMsg,
  effectInclusionMsg,
  storedFunctionHelp,
  signatureRowHelp,
  effectUndeterminedMsg,
  effVarLaunderMsg,
  indexEagerMsg,
  locWithin,
}
import types.tc_solve.{goalsCarried, uOblArgs}
import types.tc_solve_entail.{undecidedGoals}
import types.tc_state.{mctxAt, wMark, wLive, wSnapshot}
import types.tc_env.{
  appliedKinds,
  declGradedScope,
  effTailNames,
  funClausePair,
  lookupVar,
  methodArgs,
  removeAllS,
  tyTabKey,
  envVarType,
  envAlphaLets,
  lookupLocalFlag,
  lookupStandaloneValue,
}
import types.tc_diag.{
  pushTypeError, pushTypeErrorAt, pushTypeErrorHelp, pushTypeErrorOnceAt
}
import types.tc_unify.{
  closeVariables,
  postponePendingJoins,
  settlePendingJoins,
  atomsEscape,
  authorityFailureMsg,
  effectLeakIn,
  keepUnheldRead,
  keepWholeLabelRead,
  readConfirmed,
  wholeLabelCause,
  effectLeakMsg,
  effectSiteKey,
  enterLevel,
  exitLevel,
  freshEffvarAt,
  freshVar,
  lowerAuthLevels,
  lowerRowLevels,
  monoUnboundVarLevels,
  producedSlotCovariants,
  reportIndexFailure,
  resolvePendingJoins,
  widenOpenedFor,
}
import types.tc_decls_types.{
  atomsOfWritten,
  expandAliasHeadTy,
  rowArgNames,
  rowArgNamesIn,
}
import types.tc_decls.{krowArgVarAtoms, paramRowAtomsOf, rowArgAtomsIn}
import types.tc_solve_check.{
  connectedIds, localAbsSlots, registerLocalAbs, settleLocalBoundary,
  settleScopeQualifiers
}
import types.effect_authority.{
  Authority(..),
  Authvar(..),
  authHasVars,
  authSub,
  authvarId,
  authvarLevel,
  isClosedLevel,
  authVars,
}
import types.effect_rows.{
  Atom(..),
  EffLabel(..),
  EffRow(..),
  Effvar(..),
  atomAuth,
  atomKey,
  atomsDiff,
  effrowLabels,
  effvarId,
  findAtom,
  rowFlat,
}
import types.repr.{
  AuthResidual(..), Mono(..), Scheme(..), ppEachShared, IfaceRef(..), TypeNames,
  normalize, typeNamesOf, effvarNameKey
}
import types.effect_bindings.{BindingSummary(..), newBindingSummary}
import frontend.ast.{
  Decl(..),
  EffAtomTy(..),
  EvId(..),
  Expr(..),
  IfaceMethod(..),
  LetBind(..),
  Loc(..),
  Pat(..),
  Ty(..),
  TyConOrigin(..),
  firstTyLoc,
  orElseLoc,
  Lit(..),
}
import map.{Map}
import support.ordmap.{
  OrdMap, omDelete, omEmpty, omFromNames, omHasKey, omInsert, omLookup
}
import types.evidence.{ScopeId(..)}
import types.effect_solver.{
  AuthWanted(..), ScopeRoles(..), SummaryFailure(..), valueScopeRoles
}
import support.util.{
  allList,
  anyList,
  contains,
  dedup,
  filterList,
  isEmptyL,
  isNonEmptyL,
  joinWith,
  listLen,
  lookupAssoc,
  reverseL,
}
import list.{findMap, indexed}
import types.effect_values.{producedInputTypes}
import types.effect_solver as EffectSolver
import map as IdMap
import types.scopes.{ScopeOwner(..)}
import types.effect_infer.{AlphaEnv(..), alphaOf, noOuterLets, typeAuthority}
import types.effect_domain.{Param(..)}
import types.publish.{TcDiag(..), Behind(..)}
import types.tc_scope.{methodEntryHere}
import types.tc_grants.{finishFileValueScope, registerLocalGrants}

-- The site that performed the label [site]'s obligation fails over: the first,
-- in source order, whose authority does not lie within the bound the label was
-- admitted at.  Two reads under `<FileRead "config/*">`, the second of
-- `/etc/passwd`, report the second.  Only a site inside the expression that
-- posed the obligation, or inside the body it judges, can have broken it: the
-- same label performed elsewhere in the binding is another obligation's.
effectSiteOf : ModuleCtx ->
  ObligationSite ->
  Option String ->
  Option Authority ->
  Option Loc
effectSiteOf _mctx _ None _ = None
effectSiteOf mctx site (Some label) bound = do
  span <- orElseLoc site.osBody site.osLoc
  sites <- omLookup
    (effectSiteKey site.osFn label)
    mctx.mcCells.effectSitesRef.value
  findMap
    ((auth, at) => match at
      Some loc if locWithin span loc && not (withinBound auth bound) => at
      _ => None)
    (reverseL sites)

-- The site that performed what escapes [failure]'s upper row, where the row it
-- performed was only an open tail then: the first in source order inside the
-- expression the failure judges.
openSiteOf : ModuleCtx ->
  OrdMap (List (EffRow, Loc)) ->
  SummaryFailure ObligationSite ->
  Option Loc
openSiteOf mctx sites failure = do
  let site = failure.esfContext
  span <- orElseLoc site.osBody site.osLoc
  let upper = fst (rowFlat failure.esfUpper)
  performed <- omLookup site.osFn sites
  findMap
    ((row, at) =>
      if locWithin span at
        && isNonEmptyL (atomsEscape mctx.mcGraph (fst (rowFlat row)) upper) then
        Some at
      else
        None)
    performed

-- The sites of `ModuleCells.openRowSites` by binding, each in source order.
openSitesByBinding : ModuleCtx -> OrdMap (List (EffRow, Loc))
openSitesByBinding mctx =
  fold
    (acc (fn, row, at) =>
      omInsert fn ((row, at) :: optionOr [] (omLookup fn acc)) acc)
    omEmpty
    mctx.mcCells.openRowSites.value

withinBound : Authority -> Option Authority -> Bool
withinBound _ None = False
withinBound auth (Some hi) = authSub auth hi

export
beginEffectSummaryScope : ModuleCtx -> Unit -> Unit
beginEffectSummaryScope mctx _ =
  mctx.mcCells.openEffectScopes :=
    OpenEffectScope {
        oesFlows = wSnapshot mctx.mcCells.fileValueFlows,
        oesImplObls = wMark mctx.mcCells.implObls,
        oesObls = wMark mctx.mcCells.obls,
      }
      :: mctx.mcCells.openEffectScopes.value
  EffectSolver.openSummaryScope
    mctx.mcCells.effectSummaries
    (newEffvarId mctx.mcGraph ())
    mctx.mcCells.currentLevel.value

export
freshEffectSummary : ModuleCtx -> Unit -> EffRow
freshEffectSummary mctx _ =
  EffectSolver.newSummary
    mctx.mcCells.effectSummaries
    (newEffvarId mctx.mcGraph ())

export
recordEffectBody : ModuleCtx -> EffRow -> EffRow -> Unit
recordEffectBody mctx summary lower =
  EffectSolver.recordBodyLower mctx.mcCells.effectSummaries summary lower

summaryEscape : GraphCtx -> Bool -> List Atom -> List Atom -> List Atom
summaryEscape _gctx True lower upper = atomsDiff lower upper
summaryEscape gctx False lower upper = atomsEscape gctx lower upper

-- A goal the closing scope recorded holds its qualifiers to the evidence
-- selected for it before the scope takes the least solution of its
-- authorities (`settleScopeQualifiers`).  A scope that recorded no authority
-- obligation settles its goals too: an index a pattern opened is held by its goal alone.
settleOpenScopeQualifiers : ModuleCtx -> Unit -> Unit
settleOpenScopeQualifiers mctx _ = match mctx.mcCells.openEffectScopes.value
  scope :: _ => settleScopeQualifiers mctx scope.oesImplObls scope.oesObls
  [] => ()

-- The effect rows and the authorities a closing scope leaves to the enclosing one, by id.
public export data LeftIndices = LeftIndices {
  liRows : Map Int (Ref Effvar),
  liAuths : Map Int (Ref Authvar),
}

-- A goal is the enclosing boundary's to decide when nothing decides it here and it names
-- no type variable that every type of [quantifying], those that generalize, does
-- (DICT-SEMANTICS §4.1 G5).  Its evidence then fixes its rows and authorities out there, so
-- they are lowered to that boundary and no scheme here quantifies one
-- (EFFECTS-SEMANTICS §6.9).  A goal a scheme carries is posed afresh at each use, with
-- rows and authorities of its own.  It reads the goals once this boundary has settled
-- them: what they are left with is what it does not decide.  [leaves] keeps, of the
-- goals and the level outside, those something outside can still decide.
export
leaveGoalIndices : ModuleCtx ->
  (ModuleCtx -> Int -> List UObligation -> List UObligation) ->
  List Mono ->
  LeftIndices
leaveGoalIndices mctx leaves quantifying =
  match mctx.mcCells.openEffectScopes.value
    scope :: _ =>
      let outer = mctx.mcCells.currentLevel.value - 1
      let carried = quantifiedByAll outer quantifying
      wLive mctx mctx.mcCells.implObls scope.oesImplObls
          ++ wLive mctx mctx.mcCells.obls scope.oesObls
        |> leaves mctx outer
        |> indexedGoals mctx outer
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
    [] => noneLeft

-- [retained], the rows of the members' types that the closing scope keeps as variables,
-- with those of the goals a scheme of [quantifying] will carry.  A scheme's context is
-- part of its type: a use answers the goal at rows of its own, so the least solution here
-- would be the pure row where the use's instance gives an effect (EFFECTS-SEMANTICS §6.9).
export
retainCarriedRows : ModuleCtx -> List Mono -> Map Int Unit -> Map Int Unit
retainCarriedRows mctx quantifying retained =
  match mctx.mcCells.openEffectScopes.value
    scope :: _ if isNonEmptyL quantifying =>
      let outer = mctx.mcCells.currentLevel.value - 1
      let declared = mctx.mcCells.declaredSigVarIds.value
      let quantified =
        fold
          (acc (id, level) =>
            if level > outer && not (omHasKey (intToString id) declared) then
              IdMap.insert id () acc
            else
              acc)
          IdMap.empty
          (flatMap monoUnboundVarLevels quantifying)
      let namesNew args =
        anyList
          (id => not (IdMap.has id retained))
          (IdMap.keys (ownIndices mctx outer args).liRows)
      wLive mctx mctx.mcCells.implObls scope.oesImplObls
          ++ wLive mctx mctx.mcCells.obls scope.oesObls
        |> carriedTypes mctx quantified namesNew
        |> fold (acc t => effectRoots t acc) retained
    _ => retained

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
  let setOf ids = IdMap.fromList (map (id => (id, ())) ids)
  let typed = setOf (flatMap schemeIds schemes)
  let rows = map (setOf << schemeRowIds) schemes
  let auths = map (setOf << schemeAuthIds) schemes
  let someLacks id sets =
    anyList (IdMap.has id) sets && not (allList (IdMap.has id) sets)
  let namesNew args =
    not (namesNone (ownIndices mctx outer args))
      || (match schemes
        _ :: _ :: _ =>
          anyList
              (id => someLacks id rows)
              (IdMap.keys (fold (acc t => effectCells t acc) Map.empty args))
            || anyList
              (id => someLacks id auths)
              (IdMap.keys (fold (acc t => authCellsIn t acc) Map.empty args))
        _ => False)
  match carriedTypes mctx typed namesNew goals
    [] => schemes
    carried =>
      let own = ownIndices mctx outer carried
      let known ids sets id _ = IdMap.has id ids || anyList (IdMap.has id) sets
      let named = LeftIndices {
        liRows =
          IdMap.filterWithKey
            (known own.liRows rows)
            (fold (acc t => effectCells t acc) Map.empty carried),
        liAuths =
          IdMap.filterWithKey
            (known own.liAuths auths)
            (fold (acc t => authCellsIn t acc) Map.empty carried),
      }
      each
        (cell =>
          closeVariables mctx (EffRow [] None) (TEff (EffRow [] (Some cell))))
        (IdMap.values own.liRows)
      each
        (cell => closeVariables mctx (EffRow [] None) (TAuth (AVar cell)))
        (IdMap.values own.liAuths)
      map (quantifyingIndices named) schemes

quantifyingIndices : LeftIndices -> Scheme -> Scheme
quantifyingIndices _ (sch@(Forall [] _ _ _ _ _)) = sch
quantifyingIndices named (Forall ids rows auths kept force body) =
  let more own cells =
    own ++ filterList (i => not (containsI i own)) (IdMap.keys cells)
  Forall ids (more rows named.liRows) (more auths named.liAuths) kept force body

schemeRowIds : Scheme -> List Int
schemeRowIds (Forall _ rows _ _ _ _) = rows

schemeAuthIds : Scheme -> List Int
schemeAuthIds (Forall _ _ auths _ _ _) = auths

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
  let quantified =
    IdMap.fromList (map (id => (id, ())) (flatMap monoUnboundIds heads))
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

-- The type variables deeper than [outer] that every one of [types] names.
quantifiedByAll : Int -> List Mono -> Map Int Unit
quantifiedByAll _ [] = Map.empty
quantifiedByAll outer (first :: rest) =
  let own t =
    IdMap.fromList
      (filterMap
        ((id, level) => if level > outer then Some (id, ()) else None)
        (monoUnboundVarLevels t))
  fold (acc t => IdMap.intersection acc (own t)) (own first) rest

noneLeft : LeftIndices
noneLeft = LeftIndices { liRows = Map.empty, liAuths = Map.empty }

namesNone : LeftIndices -> Bool
namesNone left = IdMap.isEmpty left.liRows && IdMap.isEmpty left.liAuths

-- The rows and authorities of [args] that a scope inside the level [outer] solves: not
-- one whose own scope has ended, and not one a signature declares, which is no choice of
-- the body's (EFFECTS-SEMANTICS §5.1).
export
ownIndices : ModuleCtx -> Int -> List Mono -> LeftIndices
ownIndices mctx outer args =
  let rows = fold (acc t => effectCells t acc) Map.empty args
  let auths = fold (acc t => authCellsIn t acc) Map.empty args
  let owned cell =
    ownsLevel outer (effvarLevel cell)
      && not (IdMap.has (effvarId cell) mctx.mcCells.rigidEffvarsRef.value)
  LeftIndices {
    liRows = filter owned rows,
    liAuths = filter (ownsAuthority mctx outer) auths,
  }

ownsAuthority : ModuleCtx -> Int -> Ref Authvar -> Bool
ownsAuthority mctx outer cell =
  ownsLevel outer (authvarLevel cell)
    && not (IdMap.has (authvarId cell) mctx.mcCells.rigidAuthvarsRef.value)

-- Whether [level] is that of a variable whose open scope is inside the level [outer].
ownsLevel : Int -> Int -> Bool
ownsLevel outer level = level > outer && not (isClosedLevel level)

-- [left] with the closing scope's own authorities a relation joins to one of its.
withRelatedAuths : ModuleCtx -> Int -> LeftIndices -> LeftIndices
withRelatedAuths mctx outer left
  | IdMap.isEmpty left.liAuths = left
  | otherwise = { left |
    liAuths =
      EffectSolver.relatedAuths
        mctx.mcCells.effectSummaries
        left.liAuths
        (ownsAuthority mctx outer),
  }

-- [left] but for what lies above a variable the closing scope declares: that one is no
-- outer variable's to hold, so this scope's close solves it.
withoutDeclared : ModuleCtx -> Int -> LeftIndices -> LeftIndices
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
    LeftIndices {
      liRows = IdMap.difference left.liRows rows,
      liAuths = IdMap.difference left.liAuths auths,
    }

-- [left], each lowered to the level [outer] and the enclosing scope's to solve.
lowerIndices : ModuleCtx -> Int -> LeftIndices -> LeftIndices
lowerIndices mctx outer left =
  each
    (cell => lowerRowLevels mctx outer (EffRow [] (Some cell)))
    (IdMap.values left.liRows)
  each (lowerAuthLevels mctx outer << AVar) (IdMap.values left.liAuths)
  EffectSolver.leaveChoices mctx.mcCells.effectSummaries left.liRows
  left

export
leavingIndices : LeftIndices -> ScopeRoles -> ScopeRoles
leavingIndices left roles =
  let ids cells = map (_ => ()) cells
  { roles |
    rlOutward = IdMap.union (ids left.liAuths) roles.rlOutward,
    rlOutwardRows = IdMap.union (ids left.liRows) roles.rlOutwardRows,
  }

-- Close the scope, keeping as residuals the unproven obligations over the
-- authorities [roles] quantifies at a member (`rlQuantified`, see
-- `closeSummaryScope`), by the index of the member that keeps them.
export
finishEffectSummaryScopeKeeping : ModuleCtx ->
  Option GroupCtx ->
  ScopeRoles ->
  Map Int Unit ->
  Map Int (Ref Effvar) ->
  Map Int (List AuthResidual)
finishEffectSummaryScopeKeeping mctx group roles retained borrowed =
  settleOpenScopeQualifiers mctx ()
  let outcome =
    EffectSolver.closeSummaryScope
      mctx.mcCells.effectSummaries
      mctx.mcCells.rigidEffvarsRef.value
      mctx.mcCells.rigidAuthvarsRef.value
      roles
      retained
      borrowed
      (summaryEscape mctx.mcGraph)
      (joinCellOf mctx.mcGraph)
      (freshEffvarAt mctx.mcGraph)
      (widenOpenedFor mctx)
  each (noteWholeLabel mctx) outcome.esoWidened
  each (noteUnheld mctx) outcome.esoUnheld
  settleWholeLabelReads mctx (fn =>
    omHasKey fn mctx.mcCells.sigTyMapRef.value || isNone group && fn /= "")
  reportEffectSummaryFailures mctx group outcome.esoFailures
  finishFileValueScope mctx ()
  dropOpenSites mctx
  foldRight
    ((members, w) acc =>
      let residual = AuthResidual {
        arLower = w.awLower,
        arUpper = w.awUpper,
        arExact = w.awExact,
      }
      fold
        (m index =>
          IdMap.insert index (residual :: optionOr [] (IdMap.get index m)) m)
        acc
        members)
    Map.empty
    outcome.esoResiduals

-- An obligation the scope's solve read as a whole label (`orderWidened`), kept
-- as a unification that does the same is (`keepWholeLabelRead`).
noteWholeLabel : ModuleCtx -> AuthWanted ObligationSite -> Unit
noteWholeLabel mctx w = match w.awUpper
  AVar cell =>
    keepWholeLabelRead
      mctx
      w.awContext.osFn
      (orElseLoc w.awContext.osLoc mctx.mcLoc)
      cell
      w.awLower
  _ => ()

-- An obligation whose pattern-ranging variable a text widened to the whole
-- label (`unheldWidened`), with the domain its binder writes.
noteUnheld : ModuleCtx -> (String, AuthWanted ObligationSite) -> Unit
noteUnheld mctx (domain, w) = match w.awUpper
  AVar cell =>
    keepUnheldRead
      mctx
      w.awContext.osFn
      (orElseLoc w.awContext.osLoc mctx.mcLoc)
      cell
      w.awLower
      domain
  _ => ()

-- The warning for a kept place, and its help.
wholeLabelNote : WholeLabelRead -> (String, String)
wholeLabelNote read = match read.wrWhy
  Some why => (authorityUnheldMsg read.wrFn why, authorityUnheldHelp why)
  None => (
    authorityWholeLabelMsg read.wrFn read.wrOrder,
    authorityWholeLabelHelp read.wrOrder,
  )

-- The places kept since a scope last closed are in the body this scope
-- ends, and [declared] says whether a binding's type is a written one.  A
-- binding with no written type is warned at each, since nothing else says its
-- type lost the bound.  A signed binding and a method's body are checked
-- against a written type, which holds the label whole or refuses the body.
settleWholeLabelReads : ModuleCtx -> (String -> Bool) -> Unit
settleWholeLabelReads mctx declared =
  let (open, reads) = mctx.mcCells.wholeLabelReads.value
  let stateOf key = match omLookup key reads
    Some read => readConfirmed read
    None => Some False
  let settle acc key = match (stateOf key, omLookup key acc)
    (Some True, Some read) =>
      omInsert
        key
        { read | wrDeclared = Some (declared read.wrFn), wrAwaited = None }
        acc
    (Some False, _) => omDelete key acc
    _ => acc
  let settled = fold settle reads open
  let warn key = match omLookup key settled
    Some read if read.wrDeclared == Some False =>
      mctx.mcCells.matchWarnings :=
        TcDiag
            WAuthorityWholeLabel
            2
            read.wrLoc
            (fst (wholeLabelNote read))
            (Some (snd (wholeLabelNote read)))
            None
            TcAlone
          :: mctx.mcCells.matchWarnings.value
    _ => ()
  if isNonEmptyL open then
    -- a place whose variable is unsolved waits for the scope that solves it
    mctx.mcCells.wholeLabelReads :=
      (filter (key => isNone (stateOf key)) open, settled)
    each warn (reverseL (filter (key => stateOf key == Some True) open))

-- Once a binding group closes and leaves the module's end no relation to decide, no
-- report reads the open rows performed so far.
dropOpenSites : ModuleCtx -> Unit
dropOpenSites mctx =
  let solver = mctx.mcCells.effectSummaries
  if not
    (EffectSolver.hasSummaryScope solver
      || EffectSolver.owesRootRows solver) then
    mctx.mcCells.openRowSites := []

-- [members] in group order, each with its role and type.  A quantifying
-- member's argument-position authorities are quantified; a monomorphic member
-- hands every authority of its type outward.
export
scopeRolesOf : List (BindingRole, Mono) -> ScopeRoles
scopeRolesOf members = ScopeRoles {
  rlQuantified = _ => quantifyingMembers members,
  rlOutward =
    fold
      (acc (role, mono) => match role
        RoleMonomorphic => authIdsIn mono acc
        _ => acc)
      Map.empty
      members,
  rlOutwardRows =
    fold
      (acc (role, mono) => match role
        RoleMonomorphic => effectRoots mono acc
        _ => acc)
      Map.empty
      members,
  rlTyped = Some (fold (acc (_, mono) => authIdsIn mono acc) Map.empty members),
  rlBindsMembers = True,
  rlMemberAuths = _ => map ((_, mono) => authIdsIn mono Map.empty) members,
  rlRigidAfter = None,
}

-- Each authority with the indices of the members that quantify it, ascending.
quantifyingMembers : List (BindingRole, Mono) -> Map Int (List Int)
quantifyingMembers members =
  let quantified (role, mono) = match role
    RoleQuantifies => IdMap.keys (qualifierAuthIds mono Map.empty)
    _ => []
  foldRight
    ((index, member) acc =>
      fold
        (m id => IdMap.insert id (index :: optionOr [] (IdMap.get id m)) m)
        acc
        (quantified member))
    Map.empty
    (indexed members)

-- Close a local binding scope over [members]: whether each generalizes, and
-- its type.  Joins recorded in the scope are decided first when a member
-- generalizes, since its type must not generalize over an undecided join;
-- otherwise they belong to the enclosing scope, where later uses of the
-- alternatives can still shape them.  The scope's goals are settled next, with
-- [disposition] for its numeric variables: an instance fixes rows and authorities, which
-- the close solves.  Everything the close reads (roots, quantifiable authorities) is
-- taken after that, and after the goals the enclosing boundary decides took their rows
-- and authorities out (`leaveGoalIndices`).
export
finishValueEffectsKeeping : DynCtx ->
  (Int -> NumBoundaryDisposition) ->
  List (Bool, Mono) ->
  Map Int (List AuthResidual)
finishValueEffectsKeeping dyn disposition generalizing =
  let members =
    map ((generalizes, mono) => (localRole generalizes, mono)) generalizing
  let level = dyn.dcModule.mcCells.currentLevel.value
  if anyList fst generalizing then
    settlePendingJoins dyn level
  else
    postponePendingJoins dyn.dcModule level
  let monos = map snd members
  let quantifying = map snd (filterList fst generalizing)
  settleOpenLocal dyn disposition monos
  let left = leaveGoalIndices dyn.dcModule (_ _ goals => goals) quantifying
  finishEffectSummaryScopeKeeping
    dyn.dcModule
    dyn.dcGroup
    (leavingIndices left (scopeRolesOf members))
    (monos
      |> fold (acc mono => effectRoots mono acc) Map.empty
      |> retainCarriedRows dyn.dcModule quantifying)
    (fold
      (acc mono => borrowedEffectCells dyn.dcModule mono acc)
      Map.empty
      monos)

-- `settleLocalBoundary` over the goals of a local binding whose effect scope is still
-- open.
settleOpenLocal : DynCtx -> (Int -> NumBoundaryDisposition) -> List Mono -> Unit
settleOpenLocal dyn disposition members =
  match dyn.dcModule.mcCells.openEffectScopes.value
    scope :: _ =>
      exitLevel dyn.dcModule ()
      settleLocalBoundary
        dyn
        disposition
        members
        scope.oesImplObls
        scope.oesObls
      enterLevel dyn.dcModule ()
    [] => ()

-- A local binding carries no signature of its own.
localRole : Bool -> BindingRole
localRole True = RoleQuantifies
localRole False = RoleMonomorphic

export
reportEffectSummaryFailures : ModuleCtx ->
  Option GroupCtx ->
  List (SummaryFailure ObligationSite) ->
  Unit
reportEffectSummaryFailures outer group failures =
  each (reportSummaryFailure outer group) failures

-- Every body of the module is inferred: the rows its module-level values and its
-- imports hold unquantified take their least solution (`closeRootRows`).
export
closeModuleRows : ModuleCtx ->
  List (String, Scheme) ->
  List (String, Scheme) ->
  Unit
closeModuleRows mctx imported own =
  -- a reading kept after its body's last scope closed is settled by its signature
  settleWholeLabelReads mctx (fn => omHasKey fn mctx.mcCells.sigTyMapRef.value)
  let held _ = IdMap.unions (map (snd >> unquantifiedRowIds) (own ++ imported))
  let failures =
    EffectSolver.closeRootRows
      mctx.mcCells.effectSummaries
      held
      atomAtTop
      (summaryEscape mctx.mcGraph)
      (joinCellOf mctx.mcGraph)
  if isNonEmptyL failures then
    let sites = openSitesByBinding mctx
    reportEffectSummaryFailures mctx None (map (atOpenSite mctx sites) failures)

-- [failure] located at the call that performed the row it is about.
atOpenSite : ModuleCtx ->
  OrdMap (List (EffRow, Loc)) ->
  SummaryFailure ObligationSite ->
  SummaryFailure ObligationSite
atOpenSite mctx sites failure = match openSiteOf mctx sites failure
  None => failure
  at => { failure | esfContext = { failure.esfContext | osLoc = at } }

reportSummaryFailure : ModuleCtx ->
  Option GroupCtx ->
  SummaryFailure ObligationSite ->
  Unit
reportSummaryFailure outer group failure =
  let fn = failure.esfContext.osFn
  let mctx =
    mctxAt
      (orElseLoc
        (effectSiteOf
          outer
          failure.esfContext
          failure.esfLabel
          (failureBound failure))
        failure.esfContext.osLoc)
      outer
  match failure.esfAuthority
    Some (lo, hi) =>
      if mentionsEscaped mctx lo || mentionsEscaped mctx hi then
        ()
      else if failure.esfExact then
        reportIndexFailure mctx failure.esfContext.osCovering mctx.mcLoc lo hi
      else
        pushTypeErrorAt
          mctx
          TAuthority
          mctx.mcLoc
          (authorityFailureMsg
            mctx
            fn
            failure.esfLabel
            failure.esfResidualOf
            lo
            hi
            failure.esfWrittenUpper)
    None =>
      mctx.mcCells.rowFailureReportedRef :=
        omInsert fn () mctx.mcCells.rowFailureReportedRef.value
      reportRowFailure mctx group failure

-- The authority the failing label was admitted at: the obligation's upper
-- term, or the upper row's atom of that label.
failureBound : SummaryFailure ObligationSite -> Option Authority
failureBound failure = match failure.esfAuthority
  Some (_, hi) => Some hi
  None => do
    label <- failure.esfLabel
    map atomAuth (findAtom label (fst (rowFlat failure.esfUpper)))

-- The row [fn]'s signature declares, when [escaping] beyond the bound
-- [upper] is that signature exceeded by [fn]'s own body.  The bound alone
-- does not say so: a callback slot, a constructor field or an index can
-- carry the same row.  The escape walk does, having compared what the body
-- performs with the signature, and its finding is in [group] by the time
-- the group's scope closes.  An atom whose authority the walk could not yet
-- read is not in that finding, and the walk's record that the body performs
-- its label stands for it: the solver has since read the authority and is
-- the one reporting.  A scope that closes inside the body is reported
-- before the walk has run, and names no signature.  Nor does a body that runs
-- at a pure arrow of a signature whose effects are on another: it does declare
-- effects, and the help says how to.  With the row comes the
-- one row variable written on the signature's arguments, when its own row is
-- closed: what an argument the body runs performs passes through that variable.
signatureRow : ModuleCtx ->
  Option GroupCtx ->
  String ->
  List Atom ->
  List Atom ->
  Option (List Atom, Option String)
signatureRow mctx group fn escaping upper = do
  ctx <- group
  written <- omLookup fn mctx.mcCells.sigTyMapRef.value
  (spine, body) <- lookupAssoc fn ctx.gcBodyRows.value
  let declared = declaredEffects mctx.mcGraph spine
  -- The walk's finding, and what the body's row performs beyond the signature
  -- now that the group's solver has run: a label a row variable carried in is
  -- solved only after the walk saw the body.
  let walked =
    match find (entry => entry.peMember == fn) ctx.gcPendingEscapes.value
      Some found => found.peExtras
      None => []
  let solved = atomsEscape mctx.mcGraph (effrowLabels body) declared
  let extras = walked ++ solved
  let unread = lessDeferred (deferredOf ctx fn) escaping
  if isEmptyL (atomsEscape mctx.mcGraph unread extras)
    && isEmptyL (atomsEscape mctx.mcGraph upper declared)
    && isEmptyL (atomsEscape mctx.mcGraph declared upper)
    && (isNonEmptyL declared || not (writesEffects mctx written)) then
    Some (declared, passedRow mctx spine)
  else
    None

-- The one row variable a closed signature's arguments carry, if there is
-- exactly one.
passedRow : ModuleCtx -> Ty -> Option String
passedRow mctx spine = match (
  declaredEffectTail spine,
  dedup (declaredArgEffNames mctx spine),
)
  ([], [name]) => Some name
  _ => None

-- The atoms the walk set aside in [fn]'s body.
deferredOf : GroupCtx -> String -> List Atom
deferredOf ctx fn =
  flatMap
    snd
    (filterList (entry => fst entry == fn) ctx.gcDeferredEscapes.value)

-- [escaping] less each atom whose label is among [deferred].
lessDeferred : List Atom -> List Atom -> List Atom
lessDeferred [] escaping = escaping
lessDeferred deferred escaping =
  filterList
    (atom => not (anyList (seen => atomKey seen == atomKey atom) deferred))
    escaping

-- [escaping] performed in [fn] beyond the closed row [upper].  The report
-- names the signature when that row is the one it declares.
reportRowLeak : ModuleCtx ->
  Option GroupCtx ->
  String ->
  List Atom ->
  List Atom ->
  Unit
reportRowLeak mctx group fn escaping upper =
  match signatureRow mctx group fn escaping upper
    Some (declared, passed) =>
      let here = mctx.mcCells.currentModuleRef.value
      let help = signatureRowHelp here fn declared escaping passed
      let cause = wholeLabelCause mctx fn escaping
      let leak = effectLeakMsg mctx upper escaping
      let both = if cause == "" then help else "\{help}; \{cause}"
      pushTypeErrorHelp mctx TEffectLeak leak both
    None => effectLeakIn mctx fn escaping upper

reportRowFailure : ModuleCtx ->
  Option GroupCtx ->
  SummaryFailure ObligationSite ->
  Unit
reportRowFailure mctx group failure =
  let (upper, upperCells) = rowFlat failure.esfUpper
  let escaping = atomsEscape mctx.mcGraph (fst (rowFlat failure.esfLower)) upper
  let names = declaredRowNames group failure.esfContext.osFn
  if failure.esfExact then
    let rows = ppEachShared (Ref names) (Ref 0) [
      TEff failure.esfLower,
      TEff failure.esfUpper,
    ]
    pushTypeError
      mctx
      TEffectIndexMismatch
      ("effect index mismatch: "
        ++ joinWith " vs " rows
        ++ "; an effect row in a type argument is invariant, so write the same row on both sides")
  else if isNonEmptyL escaping && isEmptyL upperCells then
    reportRowLeak mctx group failure.esfContext.osFn escaping upper
  else
    let fn = failure.esfContext.osFn
    let storesFunction =
      isEmptyL escaping && isEmptyL upper && isEmptyL upperCells
    pushTypeErrorHelp mctx TEffectLaunder (effectInclusionMsg
      fn
      escaping
      (ppEachShared (Ref names) (Ref 0) [
        TEff failure.esfLower,
        TEff failure.esfUpper,
      ])) (if storesFunction then
      storedFunctionHelp fn
    else
      "")
  ()

-- The names the signature of [fn] gives its row variables, each for the cell
-- the variable is while the body is checked.  A variable the check has since
-- solved to a row with atoms, or to several tails, has no one name.
declaredRowNames : Option GroupCtx -> String -> TypeNames
declaredRowNames group fn =
  let declared = do
    ctx <- group
    lookupAssoc fn ctx.gcDeclared
  typeNamesOf (filterMap declaredRowName (optionOr [] declared))

declaredRowName : (String, Mono) -> Option (Int, String)
declaredRowName (name, TEff row) = match rowFlat row
  ([], [cell]) => Some (effvarNameKey (effvarId cell), name)
  _ => None
declaredRowName _ = None

export
borrowedEffectCells : ModuleCtx ->
  Mono ->
  Map Int (Ref Effvar) ->
  Map Int (Ref Effvar)
borrowedEffectCells mctx mono cells =
  fold
    (acc input => effectCells input acc)
    cells
    (producedInputTypes (producedSlotCovariants mctx) mono)

-- A contract's effect variables are universal throughout its body judgment.
-- The same boundary is used for supplied methods and generic default bodies.
export data EffectContract = EffectContract {
  ecRigidRows : Map Int Unit,
  ecRigidAuths : Map Int Unit,
  ecForce : EffRow,
  ecValue : Mono,
}

export
beginEffectContract : ModuleCtx -> EffRow -> Mono -> EffectContract
beginEffectContract mctx force value =
  let saved = mctx.mcCells.rigidEffvarsRef.value
  let savedAuths = mctx.mcCells.rigidAuthvarsRef.value
  beginEffectSummaryScope mctx ()
  mctx.mcCells.rigidEffvarsRef := effectRoots value (effectRowRoots force saved)
  mctx.mcCells.rigidAuthvarsRef :=
    authRoots value (authRowRoots force savedAuths)
  EffectContract {
    ecRigidRows = saved,
    ecRigidAuths = savedAuths,
    ecForce = force,
    ecValue = value,
  }

-- An authority the body made that the contract's type and forced row do not
-- mention is internal to the body, as one outside a signed binding's type is
-- to its group: nothing outside can bound it, so it takes the empty authority
-- when nothing bounds it below (the element of the `[]` beside a bounded list
-- in an `if`).
-- The body's goals are settled by now, and one it leaves undecided is the module's.
-- [heads] are the types of the impl head it is checked under.
export
finishEffectContract : DynCtx -> EffectContract -> List Mono -> Unit
finishEffectContract dyn contract heads =
  resolvePendingJoins dyn dyn.dcModule.mcCells.currentLevel.value
  let left = leaveGoalIndices dyn.dcModule (goalsReachingOut heads) []
  let _ =
    finishEffectSummaryScopeKeeping
      dyn.dcModule
      dyn.dcGroup
      (leavingIndices
        left
        { valueScopeRoles (authIdsIn contract.ecValue (authIdsIn (TEff contract.ecForce) Map.empty)) |
          rlRigidAfter = Some contract.ecRigidAuths,
        })
      Map.empty
      Map.empty
  dyn.dcModule.mcCells.rigidEffvarsRef := contract.ecRigidRows
  dyn.dcModule.mcCells.rigidAuthvarsRef := contract.ecRigidAuths

-- #784 (Option A): reject an interface method whose signature has a free effect
-- tail var in RETURN position but in NO ROW-KINDED argument position — it is
-- under-determined, so a caller can instantiate it to `<>` and LAUNDER the
-- dispatched impl's real effect (a pure-typed wrapper silently performs it).
-- SCOPED to interface methods (the scope of this check); a top-level return-only
-- effect var is #797's separate territory.
--
-- This runs as a SEPARATE pass from checkEffectParams, deliberately AFTER
-- registerAllData has populated `dataParamKindsRef` (see the call site in
-- checkBodyImpl). The predicate's kind-awareness (rowArgNames) consults that
-- table to tell a row-kinded ctor arg (`Async e a`) from a type-kinded one
-- (`List e`); running it in the early checkEffectParams pre-pass — before data
-- registration — would leave the table empty and spuriously reject `Async e a`.
export
checkUndeterminedRetEffVars : ModuleCtx -> List Decl -> Unit
checkUndeterminedRetEffVars _mctx [] = ()
checkUndeterminedRetEffVars mctx (d :: rest) =
  checkUndeterminedRetEffVarsDecl mctx d
  checkUndeterminedRetEffVars mctx rest

checkUndeterminedRetEffVarsDecl : ModuleCtx -> Decl -> Unit
checkUndeterminedRetEffVarsDecl mctx (DInterface { name, typarams, typaramKinds, methods, ... }) =
  checkIfaceMethodEffs
    mctx
    name
    (declGradedScope mctx.mcGraph typarams typaramKinds)
    methods
-- #1103: the ARGUMENT-COVERAGE half of the rule is NOT method-only.  Its own
-- comment (below) says post-unify inspection cannot catch these shapes because
-- `unifyRowN`'s same-tail arm (`<e>` ~ `<Stdout | e>`) succeeds without
-- recording the atom anywhere — and that arm is reached from an ORDINARY
-- top-level arrow just as readily as from a method.  `launderArrow : (Unit ->
-- <Stdout | e> Unit) -> (Unit -> <e> Unit)` was accepted, and applying it to an
-- effectful callback produced a `Unit -> Unit` scheme that prints.  So the
-- coverage check runs over plain `DTypeSig` signatures too, with an EMPTY graded
-- scope (a non-interface signature has no graded typaram table — `scope` is the
-- only channel by which an abstract head can be row-kinded, see `rowArgNamesIn`).
-- Deliberately NOT widened alongside it: `undeterminedRetEffVars` (#784's
-- RETURN-only rule) stays interface-scoped — a top-level return-only effect var
-- is #797's separate territory, and the comment above says so.
checkUndeterminedRetEffVarsDecl mctx (DTypeSig _ n t site) =
  checkArgEffVarCoverage mctx None [] n (orElseLoc (firstTyLoc t) (Some site)) t
checkUndeterminedRetEffVarsDecl mctx (DAttrib _ d) =
  checkUndeterminedRetEffVarsDecl mctx d
checkUndeterminedRetEffVarsDecl _mctx _ = ()

checkIfaceMethodEffs : ModuleCtx ->
  String ->
  List (String, List Kind) ->
  List IfaceMethod ->
  Unit
checkIfaceMethodEffs mctx iface scope xs0 = go xs0
  where
    go [] = ()
    go ((IfaceMethod mname mty _ nameLoc) :: rest) =
      let at = orElseLoc (firstTyLoc mty) nameLoc
      match undeterminedRetEffVars mctx scope mty
        [] => ()
        bad =>
          pushTypeErrorOnceAt
            mctx
            TEffectUndetermined
            at
            (effectUndeterminedMsg iface mname bad)
      checkArgEffVarCoverage mctx (Some iface) scope mname at mty
      go rest

-- The DUAL of the #784 rule, closing the adversarial review's break 4 (and the
-- argument-only variant): an effect var's ARGUMENT-position occurrences are
-- rows an impl can PERFORM by using that argument, so the method's own rows
-- must account for them.  Two ill-formed shapes, both rejected at the
-- interface declaration:
--   * argument-only — `use : a -> (Unit -> <e> Unit) -> Int`: e rides an
--     argument but no non-argument row, so an impl applying the callback
--     performs e with no row charging it (verified launder: a pure-typed
--     wrapper prints);
--   * uncovered atoms — `act1 : a -> (Unit -> <Stdout | e> Unit) -> <e> Unit`:
--     the callback's concrete <Stdout> pours into a row declared bare <e>,
--     which a caller instantiates to <> (verified launder).  Sound iff every
--     non-argument occurrence of e covers the union of its argument-side
--     atoms, IO-expanded (`<Stdout | e>` callback with `<Stdout | e>` return
--     is accepted; so is an `<IO | e>` return).
-- Post-unify inspection CANNOT catch these: the same-tail row-unification arm
-- (`<e>` ~ `<Stdout | e>`) succeeds without recording the atom anywhere, so
-- the declaration is the only seam with the information intact.
-- [iface] is `Some` the enclosing interface for a method signature and `None`
-- for an ordinary top-level `DTypeSig` (#1103); it selects the diagnostic's
-- wording and nothing else — the RULE is identical either way.
checkArgEffVarCoverage : ModuleCtx ->
  Option String ->
  List (String, List Kind) ->
  String ->
  Option Loc ->
  Ty ->
  Unit
checkArgEffVarCoverage mctx iface scope mname at mty =
  checkArgEffVars
    mctx
    iface
    mname
    at
    (methodEffArgOccs mctx scope mty)
    (methodEffRetOccs mctx scope mty)
    (dedup (map fst (methodEffArgOccs mctx scope mty)))

-- The two arms have different scopes, and [iface] is what selects between
-- them.  Both arms apply to an interface method (`Some iface`); only the
-- UNCOVERED-ATOMS arm applies to an ordinary top-level signature (`None`).
--
-- Why the ARGUMENT-ONLY arm is method-only.  Its hazard is "an impl uses the
-- argument and performs <e> with no row charging it", and at an INTERFACE
-- declaration the declaration really is the only seam — the impl arrives later,
-- and #1100's `gtake : f e a -> a` launders for exactly that reason.  A
-- DIRECT call to a top-level function does not get there: the CALL SITE rejects
-- it.  MEASURED, both shapes, on this build — the reason is the call site, NOT
-- the callee's body (a first pass at this comment claimed the body check caught
-- it and that was falsified: `use : (Unit -> <e> Unit) -> Int` with a body that
-- calls `f ()` checks CLEAN, reported as `use : (Unit -> Unit) -> Int`):
--   * callback arg — `use : (Unit -> <e> Unit) -> Int`, body `let _ = f ()`,
--     applied to an effectful shout: "Effectful value used where <> is
--     allowed, but it performs <Stdout>", at `use shout`;
--   * row-kinded ctor arg — `force : Box e a -> a` forcing its `Susp` thunk,
--     applied to `Susp loud`: the same diagnostic, at `force (Susp loud)`.
-- Applying the arm to top-level signatures anyway buys no soundness and rejects
-- every honest INSPECTOR of a row-kinded value — also measured: 34 declarations
-- in this compiler's own sources (`unInt : Value e -> Int`, `isPartial : Value e
-- -> Bool`, … which pattern-match a `Value e` and never invoke the closure
-- inside it) plus `stdlib/async.mdk`'s done and force helpers.  Nothing at a
-- declaration tells an inspector from a forcer; for a method that uncertainty IS
-- the hazard, for a directly-called function the call site settles it.
--
-- Why the UNCOVERED-ATOMS arm is NOT method-only (#1103).  Its hazard survives
-- the body check: `launderArrow : (Unit -> <Stdout | e> Unit) -> (Unit -> <e>
-- Unit)` with body `launderArrow f = f` type-checks, because `unifyRowN`'s
-- same-tail arm accepts `<Stdout | e>` against `<e>` without recording <Stdout>
-- anywhere (see this function's header comment).  Effect inference therefore
-- CANNOT catch it, and the declaration is the only seam here too.
checkArgEffVars : ModuleCtx ->
  Option String ->
  String ->
  Option Loc ->
  List (String, List Atom) ->
  List (String, List Atom) ->
  List String ->
  Unit
checkArgEffVars mctx iface mname at argOccs retOccs xs0 = go xs0
  where
    go [] = ()
    go (v :: rest) =
      let vrets = filterList (o => fst o == v) retOccs
      let vatoms = flatMap snd (filterList (o => fst o == v) argOccs)
      if isEmptyL vrets then match iface
        Some i =>
          pushTypeErrorOnceAt
            mctx
            TEffectArgUncovered
            at
            (argOnlyEffVarMsg i mname v)
        None => ()
      else match retOccsEscape mctx.mcGraph vatoms vrets
        [] => ()
        esc =>
          pushTypeErrorOnceAt
            mctx
            TEffectArgUncovered
            at
            (argAtomsMsgFor iface mname v esc)
      go rest

-- first non-empty escape of the argument-side atoms against a non-argument
-- occurrence's declared atoms
retOccsEscape : GraphCtx -> List Atom -> List (String, List Atom) -> List Atom
retOccsEscape gctx vatoms xs0 = go xs0
  where
    go [] = []
    go ((_, declAtoms) :: rest) =
      if isNonEmptyL (atomsEscape gctx vatoms declAtoms) then
        atomsEscape gctx vatoms declAtoms
      else
        go rest

-- effect-var occurrences (name, written atoms) inside ARGUMENT positions of a
-- method signature that an impl can PERFORM: rows of functions the impl can
-- CALL (odd contravariant depth) and row-kinded values it can RUN.  The
-- arrow's own row is NOT an argument position, and — round-2 adversarial
-- FP 7 — a row at EVEN depth (`((Unit -> <e> Unit) -> Int)` argument: the
-- impl receives a CONSUMER of e-callbacks and can only SUPPLY callbacks) is
-- excluded: the impl cannot perform e there, and a malicious effectful supply
-- pours its atoms into e's own cell where the post-unify atom check reads
-- them.
-- [scope] mirrors `methodEffRetOccs`' parameter of the same name exactly: the
-- graded typaram map of the interface whose method signature this type IS
-- (`declGradedScope`), and `[]` for every non-method signature.  Before #1100 the
-- ARGUMENT half took no scope at all, so an abstract head (`gtake : f e a -> a`)
-- resolved no row-kinded slot and raised no obligation, while the RETURN half —
-- which has had the scope channel since #822 — did.
methodEffArgOccs : ModuleCtx ->
  List (String, List Kind) ->
  Ty ->
  List (String, List Atom)
methodEffArgOccs mctx scope x0 = go x0
  where
    go (TyConstrained _ t) = go t
    go (TyEffect _ _ t) = go t
    go (TyFun a b) = argPerformableOccs mctx scope True a ++ go b
    go _ = []

-- One `(tail var, the row's written atoms)` occurrence per tail variable.  A
-- row is a JOIN when it names several (#821, `<Stdout | e | e2>`), and every
-- collector below reports them all: a caller reads the row at each var
-- independently, so a var left out would be a var nothing constrains.
occsOfTails : GraphCtx ->
  List String ->
  List EffAtomTy ->
  List (String, List Atom)
occsOfTails gctx tails labels =
  let atoms = atomsOfWritten gctx labels
  map (n => (n, atoms)) tails

-- rows in an argument subtree, collected only where [perf] (the impl can call
-- or run the value at this position); each arrow-LHS descent flips it.
argPerformableOccs : ModuleCtx ->
  List (String, List Kind) ->
  Bool ->
  Ty ->
  List (String, List Atom)
argPerformableOccs mctx scope perf0 x0 = go perf0 x0
  where
    go perf (TyEffect labels tails t) =
      (if perf then occsOfTails mctx.mcGraph tails labels else []) ++ go perf t
    -- A bare row atom (#997) carries its own tail var + labels directly (no
    -- wrapped type to recurse into) — same treatment as the `TyEffect` arms
    -- above.  Without this, a KRow ctor-arg written as `Box <Stdout | e> Int`
    -- (as opposed to a bare `Box e Int`) was invisible to this collector, which
    -- made the impl-body T-EFFECT-LAUNDER check over-fire on it (see
    -- `effVarOccAtoms` below, which shares this gap).
    go perf (TyRow labels tails _) =
      if perf then occsOfTails mctx.mcGraph tails labels else []
    go perf (TyFun a b) = go (not perf) a ++ go perf b
    go perf (TyTuple ts) = flatMap (argPerformableOccs mctx scope perf) ts
    go perf (TyApp a b) = match tyAppSpine (TyApp a b)
      -- OCCURRENCE MINT: the head's acquired identity, read off
      -- the same record pattern as its name so the two cannot drift apart.
      (TyCon { tyConName = n, tyConOrigin = o }, args) =>
        krowSlotOccs mctx scope perf o n args
      -- #1100, the abstract-head half — symmetric with `rowArgNamesVarApp` on the
      -- RETURN side.  An interface typaram of graded kind, in scope, is row-kinded
      -- in exactly the same way a registered ctor's KRow slot is; without this arm
      -- `gtake : f e a -> a` collected NOTHING and the coverage rule never fired.
      (TyVar h, args) => krowSlotVarOccs mctx scope perf h args
      _ => go perf a ++ go perf b
    go perf (TyConstrained _ t) = go perf t
    go perf (TyNamed _ t _) = go perf t
    go perf (TyQual t _ _) = go perf t
    go _ (TyCon {} | TyVar _ | TyAuth _ _) = []

-- one ctor node: its bare row-kinded slots (if performable) + recurse the args
--
-- THE SLOT'S atoms come from the head'S DECLARATION, not from the use site.
-- Padding every performable KRow slot to `(e, [])` — "the impl can perform `e` here
-- and nothing else is guaranteed" — is the blind pad `methodEffRetOccs` avoids
-- (#2110).  On this argument side the pad is not an over-rejection but a LAUNDER: for
--   `data Slot e = Slot (Unit -> <Stdout | e> Unit)`
-- a `Slot e` ARGUMENT lets the callee run a field the declaration guarantees
-- performs <Stdout> at EVERY instantiation, `Slot <>` included, so
--   `unslot : Slot e -> (Unit -> <e> Unit)`
-- under-claims: it hands back a function typed `<e>` that really performs
-- <Stdout>, and at `e := <>` the caller gets a pure-typed printer (measured —
-- `check` and `run` both exited 0 and the program printed).  Reading the
-- guarantee out of `dataParamRowAtomsRef` through `krowArgVarAtoms` — the same
-- table and the same walker the RETURN side already consults — makes those
-- <Stdout> atoms argument-side evidence, and the coverage rule ("every
-- non-argument occurrence of `e` covers the union of its argument-side atoms")
-- then rejects unslot while still accepting `widen : Slot e -> Slot e`, whose
-- return occurrence carries the same atoms.  Both halves are pinned:
-- `test/typecheck_error_fixtures/effect_arg_slot_launder.mdk` and its
-- `effect_arg_slot_unrelated_ok.mdk` accept-side twin.
-- A written-row slot (`Slot <Log | e>`) has its WRITTEN labels reported
-- twice — once here by `krowArgVarAtoms`, once by the `flatMap` below through
-- `argPerformableOccs`' `TyRow` arm.  Harmless, and NOT the return side's
-- double-count hazard: `checkArgEffVars` UNIONS the argument-side atoms
-- (`flatMap snd`), where the return side takes a first-non-empty escape and so
-- lets an atom-less copy veto a faithful one.
krowSlotOccs : ModuleCtx ->
  List (String, List Kind) ->
  Bool ->
  TyConOrigin ->
  String ->
  List Ty ->
  List (String, List Atom)
krowSlotOccs mctx scope perf o n args =
  match (appliedKinds
    mctx.mcCells.dataParamNameIndexRef.value
    (tyTabKey o n)
    args)
    Some kinds =>
      (if perf then
          krowArgVarAtoms
            mctx.mcGraph
            kinds
            (optionOr [] (paramRowAtomsOf mctx (tyTabKey o n)))
            args
        else
          [])
        ++ flatMap (argPerformableOccs mctx scope perf) args
    _ => flatMap (argPerformableOccs mctx scope perf) args

-- the ABSTRACT-HEAD sibling of `krowSlotOccs` (#1100): same shape, but the
-- kinds come from the graded typaram [scope] instead of `dataParamKindsRef`.
-- This is `rowArgNamesVarApp`'s counterpart on the argument side; a miss falls
-- through to the args exactly as `krowSlotOccs`' miss does.
-- An abstract head has no declaration to read, so its guarantee list is `[]`
-- and every slot still reports `(e, [])` — `krowArgVarAtoms kinds []` is the
-- old blind pad, occurrence for occurrence.  It is written this way rather than
-- left as the `map`, so the two arms stay ONE walker: the next atom fact an
-- abstract head can offer (a graded typaram's declared row, #820) lands in one
-- place instead of two.
krowSlotVarOccs : ModuleCtx ->
  List (String, List Kind) ->
  Bool ->
  String ->
  List Ty ->
  List (String, List Atom)
krowSlotVarOccs mctx scope perf h args = match lookupAssoc h scope
  Some kinds if listLen args <= listLen kinds =>
    (if perf then krowArgVarAtoms mctx.mcGraph kinds [] args else [])
      ++ flatMap (argPerformableOccs mctx scope perf) args
  _ => flatMap (argPerformableOccs mctx scope perf) args

-- effect-var occurrences in NON-argument positions: each spine arrow's own row,
-- plus every occurrence inside the final return type (nested rows and bare
-- row-kinded ctor-arg slots).
--
-- The two terms of the last arm can describe the same occurrence, and only
-- one of them carries its atoms.  For a return `Box <Stdout | e> Unit`,
-- `effVarOccAtoms` descends into the KRow slot's written row and reports
-- `(e, [Stdout])`; `rowArgAtomsIn` reports the same occurrence again, carrying
-- only what the HEAD'S DECLARATION guarantees at that slot (`(e, [])` for a
-- `Box` declared bare).  `retOccsEscape` takes the FIRST NON-EMPTY escape
-- over this list and does not dedupe, so the atom-less copy vetoes the faithful
-- one and an HONESTLY CHARGED declaration is rejected:
--   `widen : Box <Stdout | e> Unit -> Box <Stdout | e> Unit`
-- covers <Stdout> on both sides and must be ACCEPTED — it is the named
-- over-correction control in `test/typecheck_error_fixtures/
-- effect_index_unrelated_ok.mdk` (its header, "rejecting those instead would be
-- the obvious over-correction").  So a name `effVarOccAtoms` has already
-- reported is DROPPED from the padded term rather than added beside it.
-- This does NOT weaken any real rejection: the dropped entry is a strictly
-- less informative record of an occurrence still in the list, never an
-- occurrence the list would otherwise lose.  The rule stays "every non-argument
-- occurrence of e covers the union of its argument-side atoms"; this only stops
-- one occurrence from being counted twice, once with its labels erased.
-- Latent since the padded term was introduced — it mis-rejected interface
-- methods of this shape too, and #1103's widening to ordinary signatures is
-- merely what made it reachable from `effect_index_unrelated_ok.mdk`.
methodEffRetOccs : ModuleCtx ->
  List (String, List Kind) ->
  Ty ->
  List (String, List Atom)
methodEffRetOccs mctx scope t0 = go t0
  where
    go (TyConstrained _ t) = go t
    go (TyEffect labels tails t) = occsOfTails mctx.mcGraph tails labels ++ go t
    go (TyFun _ b) = go b
    go t =
      let occs = effVarOccAtoms mctx.mcGraph t
      occs
        ++ filterList
          (o2 => not (anyList (o => fst o == fst o2) occs))
          (rowArgAtomsIn mctx scope t)

-- The predicate: return-position effect tail vars minus argument-carried ones.
-- An effect var is argument-carried — hence soundly pinned at every call site —
-- ONLY by a ROW-KINDED occurrence in an argument. The test is kind-aware, NOT
-- name-based: a signature that writes one name at both kinds is refused where it is
-- declared (`reportMixedVariables`), and here a Type-kinded `e` in `List e` /
-- `Box e` pins NOTHING about the return row `<e>` — counting it would relaunder
-- the effect (#784). The two sound argument-carriers:
--   * a callback's latent arrow effect (`(a -> <e> b)`) — a Row-kinded effect
--     row, captured by effTailNames over each arg;
--   * a row-kinded type-CONSTRUCTOR argument (`Async e a`, where Async's first
--     param has kind Row) — captured by rowArgNames, which consults the ctor's
--     recorded param kinds (dataParamKindsRef) and takes ONLY the tyvars sitting
--     in a KRow slot. `List e`/`Box e` (Type-kinded param) contribute nothing.
-- An effect tail var in the RETURN row and in no such Row-kinded argument slot
-- is the laundering hazard (map/fold/traverse/`Async e a` are pinned;
-- `speak : a -> <e> String` and `speak : a -> List e -> <e> String` are not).
-- An abstract row-ctor arg (`r e a`, `r` a type variable) is conservatively
-- rejected — no real interface method has that shape, and matching it soundly
-- would need per-argument kind inference we do not run here.
undeterminedRetEffVars : ModuleCtx ->
  List (String, List Kind) ->
  Ty ->
  List String
undeterminedRetEffVars mctx scope sig =
  let args = methodArgs sig
  let argCarried =
    dedup (flatMap effTailNames args ++ flatMap (rowArgNamesIn mctx scope) args)
  let retTail = dedup (effTailNames (methodRet sig))
  removeAllS argCarried retTail

-- return type of a method: strip leading constraint wrappers and arrows, but
-- KEEP a trailing effect row so its tail var is visible (unlike methodArgs,
-- which peels it).
methodRet : Ty -> Ty
methodRet (TyConstrained _ t) = methodRet t
methodRet (TyFun _ b) = methodRet b
methodRet t = t

-- The signature the declared-row walks below read: every alias on the return
-- spine expanded, so the declared row is the row `fromAstTypeE` elaborates.
-- `d : Tick` with `type Tick = Int -> <Stdout> Unit` declares `<Stdout>`, and
-- so do `v : S` and `f : Int -> S` with `type S = <Stdout> Int`
-- (`writtenBindingForce`, `returnRowE`).  An alias that expands to any other
-- type stays unexpanded, since it carries no row to read.
--
-- A body runs when its last clause parameter is supplied, so the walks read the
-- row on that arrow alone: the row of an earlier arrow is dropped, and the spine
-- ends at the row of the arrow [arity] counts to, or at a type with none.
bodySpine : ModuleCtx -> Int -> Ty -> Ty
bodySpine mctx arity ty = match expandAliasHeadTy mctx ty
  TyConstrained cs t => TyConstrained cs (bodySpine mctx arity t)
  TyFun a ret if arity > 0 => TyFun a (bodySpine mctx (arity - 1) ret)
  TyEffect _ _ t if arity > 0 => bodySpine mctx arity t
  row@(TyEffect _ _ _) => row
  TyFun _ _ | TyCon {} | TyVar _ | TyApp _ _ | TyTuple _ | TyNamed _ _ _ | TyQual _ _ _ | TyRow _ _ _ | TyAuth _ _ =>
    TyTuple []

-- Whether some arrow of a signature declares a label.
writesEffects : ModuleCtx -> Ty -> Bool
writesEffects mctx ty = match expandAliasHeadTy mctx ty
  TyConstrained _ t => writesEffects mctx t
  TyFun _ ret => writesEffects mctx ret
  TyEffect labels _ t => isNonEmptyL labels || writesEffects mctx t
  TyCon {} | TyVar _ | TyApp _ _ | TyTuple _ | TyNamed _ _ _ | TyQual _ _ _ | TyRow _ _ _ | TyAuth _ _ =>
    False

-- the declared concrete effect set of a signature: labels on the first `<…>`
-- reached walking down the return side of a `bodySpine`
declaredEffects : GraphCtx -> Ty -> List Atom
declaredEffects gctx (TyFun _ ret) = declaredEffects gctx ret
declaredEffects gctx (TyEffect effs _ _) = atomsOfWritten gctx effs
declaredEffects gctx (TyConstrained _ t) = declaredEffects gctx t
declaredEffects _gctx _ = []

-- #797: the TAIL of that same first `<…>` — the field `declaredEffects` drops.
-- No names is a genuinely CLOSED row (`<>`, `<Stdout>`); one or more is an OPEN
-- one (`<e>`, `<Stdout | e>`, `<Stdout | e | e2>`).  Arms mirror
-- `declaredEffects` exactly, stopping at the same node, so the two always
-- describe ONE row.
declaredEffectTail : Ty -> List String
declaredEffectTail (TyFun _ ret) = declaredEffectTail ret
declaredEffectTail (TyEffect _ tail _) = tail
declaredEffectTail (TyConstrained _ t) = declaredEffectTail t
declaredEffectTail _ = []

-- #797: effect-tail names occurring in ARGUMENT positions of the signature,
-- walking the same return spine `declaredEffects` walks and stopping at the same
-- node.  A name here is one the CALLER also constrains, so the declared return
-- row is not free even though it is syntactically open.
--
-- Deliberately BROADER than `methodEffArgOccs`: that collector answers "can
-- the BODY perform this row" and so excludes an even-contravariant-depth
-- occurrence (`((Unit -> <e> Unit) -> Int)`).  The question here is the
-- different one "does the caller pin this var", for which ANY argument-side
-- occurrence counts — an even-depth `e` is still unified with the caller's
-- chosen row.  `effTailNames`' documented name-based over-counting (`List <e>`)
-- is likewise conservative in the safe direction here: it can only make a row
-- read as argument-carried, i.e. keep the pre-#797 rejection, never widen.
declaredArgEffNames : ModuleCtx -> Ty -> List String
declaredArgEffNames mctx (TyFun a ret) =
  effTailNames a ++ rowArgNames mctx a ++ declaredArgEffNames mctx ret
declaredArgEffNames mctx (TyConstrained _ t) = declaredArgEffNames mctx t
declaredArgEffNames _mctx _ = []

-- #797: is the declared return row genuinely OPEN — a free tail var that appears
-- NOWHERE on the argument side?  Such a var is chosen by nothing but the callee's
-- own body: `f : Int -> <e> String` means "f performs whatever it performs", so a
-- body performing <Stdout> is not an escape and must not be reported as one.
-- An argument-carried var (`g : (Int -> <e> Int) -> <e> Int`) is NOT open in this
-- sense — the caller instantiates it, so a body adding <Stdout> would launder,
-- and the pre-existing escape rejection stands unchanged.
-- A JOIN is open when SOME member is free of the argument side: that member
-- alone already admits whatever the body performs.
declaredEffectsOpen : ModuleCtx -> Ty -> Bool
declaredEffectsOpen mctx ty =
  let argNames = declaredArgEffNames mctx ty
  anyList (v => not (contains v argNames)) (declaredEffectTail ty)

mentionsEscaped : ModuleCtx -> Authority -> Bool
mentionsEscaped mctx q =
  anyList
    (cell =>
      IdMap.has (authvarId cell) mctx.mcCells.escapedExistentialsRef.value)
    (authVars q)

export
registerLocalAbsIf : ModuleCtx ->
  String ->
  Option ScopeId ->
  Scheme ->
  (List Int -> List PredicateSlot) ->
  Unit
registerLocalAbsIf mctx name lscope sch slotsOver =
  recordLocalQuantified mctx.mcGraph sch
  match lscope
    Some scope =>
      registerLocalGrants mctx.mcGraph name sch
      registerLocalAbs mctx name scope sch slotsOver
    None => ()

-- A generalized local's quantified variables stay in the enclosing binding's
-- obligation window, but they are the scheme's now: each use instantiates them
-- afresh, and the enclosing boundary's defaulting must reach those instances,
-- never the scheme's own variables.  Grounding one would fix the local at one
-- type behind every use and select one dictionary for two predicates (#3516).
recordLocalQuantified : GraphCtx -> Scheme -> Unit
recordLocalQuantified gctx sch = match schemeIds sch
  [] => ()
  ids =>
    let st = gctx.graphRun.localAbs
    st.lasQuantified := omFromNames (map intToString ids) st.lasQuantified.value

-- Inside a body that collects them (`dcPerformSites`), each variable tail of the
-- row a call runs, with the span of the call: [env] is located at the call.
export
notePerformSite : TcEnv -> EffRow -> Unit
notePerformSite env eff = match env.teDyn.dcPerformSites
  None => ()
  Some sites =>
    sites :=
      map (cell => (cell, env.teDyn.dcModule.mcLoc)) (snd (rowFlat eff))
        ++ sites.value

markBinders : Ref (Map Int Unit) -> List (Ref Authvar) -> Unit
markBinders table cells =
  table := fold (m c => IdMap.insert (authvarId c) () m) table.value cells

export
collectProducedSummary : ModuleCtx -> List EffRow -> EffRow
collectProducedSummary mctx rows =
  let summary = freshEffectSummary mctx ()
  each (row => recordEffectBody mctx summary row) rows
  summary

export
registerLocalGroupAbs : TcEnv ->
  Int ->
  Int ->
  List (LetBind, Option ScopeId) ->
  Unit
registerLocalGroupAbs genv oblN0 callN0 xs0 = go xs0
  where
    slotsOver = oncePerVars (localAbsSlots genv.teDyn.dcModule oblN0 callN0)
    go [] = ()
    go ((LetBind name _ _ _, lscope) :: rest) =
      match lookupVar genv name
        Some sch =>
          registerLocalAbsIf genv.teDyn.dcModule name lscope sch slotsOver
        None => ()
      go rest

export
localBindingSummary : ModuleCtx -> LetBind -> (String, BindingSummary)
localBindingSummary mctx (LetBind name clauses _ _) =
  let arity = match map funClausePair clauses
    (pats, _) :: _ => listLen pats
    [] => 0
  (name, newBindingSummary arity (freshVar mctx) (freshEffectSummary mctx))

-- The authority the argument carries into a slot of domain [top]. [fieldType] is
-- the record lookup (`fieldTypeOf`), whose module this one does not import.
export
argumentAuthority : (Mono -> String -> Option Mono) ->
  TcEnv ->
  Param ->
  Option Expr ->
  Mono ->
  Authority
argumentAuthority fieldType env top (Some e) xt =
  let known = alphaEnvOf fieldType env
  let q = alphaOf top known (envAlphaLets env) e xt
  noteArgumentShape env top known q e xt
  q
argumentAuthority _ _env top None xt = typeAuthority top xt

alphaEnvOf : (Mono -> String -> Option Mono) -> TcEnv -> AlphaEnv
alphaEnvOf fieldType env = AlphaEnv {
  aeVarType = envVarType env,
  aeFieldType = fieldType,
  aeDisplayIsPrelude = displayIsPrelude env,
  aeStringsOnly = False,
  aeOuter = noOuterLets,
}

-- Record, for a report of a bound this argument fails (`boundFailureMsg`),
-- the authority variables it extends on the right, and those it would reach
-- through a written `display` call were `display` the prelude's.
noteArgumentShape : TcEnv ->
  Param ->
  AlphaEnv ->
  Authority ->
  Expr ->
  Mono ->
  Unit
noteArgumentShape env top known q e xt =
  let lets = envAlphaLets env
  match extensionBase e
    Some base =>
      markBinders
        env.teDyn.dcModule.mcCells.extendedBindersRef
        (authVars (alphaOf top known lets base (tconBuiltin "String")))
    None => ()
  if known.aeDisplayIsPrelude then
    ()
  else
    let seen =
      fold (m c => IdMap.insert (authvarId c) () m) Map.empty (authVars q)
    markBinders
      env.teDyn.dcModule.mcCells.displayHiddenBindersRef
      (filterList
        (c => not (IdMap.has (authvarId c) seen))
        (flatMap
          (x => authVars (alphaOf top known lets x xt))
          (displayOperands e)))

-- The operand a concatenation extends on the right: its leftmost part, past
-- the empty literal an interpolation begins with.
extensionBase : Expr -> Option Expr
extensionBase (ELoc _ e) = extensionBase e
extensionBase (e@(EBinOp op _ _ _))
  | op == "++" = Some (leftmostPart e)
extensionBase _ = None

leftmostPart : Expr -> Expr
leftmostPart (ELoc _ e) = leftmostPart e
leftmostPart (e@(EBinOp op a b _))
  | op == "++" = if isEmptyStringLit a then leftmostPart b else leftmostPart a
  | otherwise = e
leftmostPart e = e

-- The operands of the written `display` applications a concatenation's parts
-- are.  An interpolated part applies the prelude's through the prelude alias,
-- which no binder hides, so it is not one of them.
displayOperands : Expr -> List Expr
displayOperands (ELoc _ e) = displayOperands e
displayOperands (EBinOp op a b _)
  | op == "++" = displayOperands a ++ displayOperands b
displayOperands (EApp f x) = if isDisplayHead f then [x] else []
displayOperands (EBinOp _ _ _ _ | ELit _ | EVar _ | ELam _ _ | ELet _ _ _ _ _ | EMatch _ _ | EIf _ _ _ | EUnOp _ _ _ | EInfix _ _ _ | EFieldAccess _ _ _ | ETuple _ | EListLit _ | EArrayLit _ | ERangeList _ _ _ | ERangeArray _ _ _ | ESlice _ _ _ _ | ELetGroup _ _ | ESection _ | EIndex _ _ | EAnnot _ _ | EHeadAnnot _ _ | EBlock _ | EDo _ _ | EStringInterp _ | EGuards _ | ERecordCreate _ _ _ | ERecordUpdate _ _ _ | EVariantUpdate _ _ _ _ | EMapLit _ _ | ESetLit _ _ | EAsPat _ _ | EOrPat _ | EMethodRef _ | EDictApp _ | EVarAt _ _ | ERef _ _ | EMethodAt _ _ _ | EDictAt _ _ _ | EDoOrigin _ _ | ENumLit _ _ _ | EWideLit _ _ _ _) =
  []

isDisplayHead : Expr -> Bool
isDisplayHead (ELoc _ f) = isDisplayHead f
isDisplayHead (EVar x) = x == "display"
isDisplayHead (ERef x _) = x == "display"
isDisplayHead (EVarAt x _) = x == "display"
isDisplayHead (EDictAt x _ _) = x == "display"
isDisplayHead (EMethodAt x _ _) = x == "display"
isDisplayHead _ = False

isEmptyStringLit : Expr -> Bool
isEmptyStringLit (ELoc _ e) = isEmptyStringLit e
isEmptyStringLit (ELit (LString s)) = s == ""
isEmptyStringLit _ = False

-- Whether a written `display` in [env] is the prelude `Display` method: no
-- local binder, no standalone this module defines or imports, and the
-- method's interface is the prelude's.
displayIsPrelude : TcEnv -> Bool
displayIsPrelude env =
  not (lookupLocalFlag env "display")
    && isNone (lookupStandaloneValue env "display")
    && (match methodEntryHere env.teDyn.dcModule "display"
      Some (iface, _, _, _) => isPreludeDisplayIface iface
      None => False)

isPreludeDisplayIface : IfaceRef -> Bool
isPreludeDisplayIface iface =
  iface.irName == "Display" && isPreludeOrigin iface.irOrigin

-- #803 (S0, silent wrongness): the impl-body effect-LAUNDER check.  Sound rule, per
-- arrow of the method's DECLARED type down to its final return:
--
--     ∀ arrow i ≤ methodArity.  atoms(body_arrow_effect_i) ⊆ atoms(declared_effect_i)
--
-- i.e. the impl's concrete latent atoms at each arrow must be bounded by the method's
-- declared concrete atoms at that same arrow (the general form of
-- `body_latent ⊆ decl(φ) ∪ argContributable`).  Argument-contributed effects are free
-- and exact: at impl-check every parameter is still a fresh variable, so an effect the
-- body performs by USING an argument (applying a callback, running a row-kinded `Async e`
-- arg) appears as that VARIABLE — never a concrete atom — at every arrow.  Hence the
-- body's *concrete atoms* on any arrow are exactly the INTRINSIC effects, and per-arrow
-- `atomsEscape` against the declared row is precisely the laundered set — a variable is
-- caller-visible and cannot lie, so only a concrete atom can launder.
--
-- #839 2b: sourced from the absorption event trail (increment 2a), POST-unify, rather
-- than arrowLaunderEscape's pre-unify walk over [expected]/[actual] arrow rows.  The
-- pre-unify walk existed only because `unify` then merges an intrinsic atom into the
-- shared open tail (both-open arm, no effectLeakCheck), after which effrowLabels can no
-- longer see it; 2a records that merge, so a post-unify query recovers it.
--
-- [declArrows]/[actualArrows] = the declared method type's and the inferred body's arrow
-- effect rows, BOTH captured PRE-unify and zipped (same spine, bounded at the shorter —
-- the methodArity bound arrowLaunderEscape had).  [evts] = the events `unify expected
-- actual` recorded in this body's trail window.  The per-arrow residual is
-- `atomsEscape (actual atoms) (declared WRITTEN atoms)`, recovered by two DISJOINT routes
-- keyed on whether the ACTUAL arrow is OPEN or CLOSED:
--
--  * OPEN actual arrow (the common inferred case): an intrinsic atom is ABSORBED at unify
--    (both-open / same-tail arm merges it into a shared tail, no effectLeakCheck), so
--    effrowLabels can no longer see it — recover it from the TRAIL.  Resolve the declared
--    arrow's tail LIVE (post-unify the fresh cell has ELinked into a shared v3 — a record-
--    time id names the old cell, not its current representative), gather atoms absorbed into that same
--    live tail (the per-cell key — risk 3, recovering arrowLaunderEscape's which-arrow
--    precision), and `atomsEscape` them against the declared row.  For a CLOSED declared
--    arrow met by an OPEN actual, the guarded closed~open arm already fired effectLeakCheck
--    (T-EFFECT-LEAK) during the SAME unify, so the trail route yields nothing and the leak
--    line stands alone (the pre-unify walk only ever DOUBLE-reported there).
--    WHY the trail equals the walk here: the both-open arm records the SYMMETRIC diff
--    (actual\declared ++ declared\actual) against the shared v3 both tails link to;
--    `atomsEscape absorbed declared` drops the declared\actual side (⊆ declared) and any
--    IO-covered atom, leaving actual \ expandIo(declared) — arrowLaunderEscape's residual.
--
--  * CLOSED actual arrow (a body type ANNOTATION — `(f : Unit -> <Stdout> Unit)` — or
--    a point-free body): nothing to recover here.  The seam's `unifyInto` checks a
--    closed~closed pair directionally as it meets it (T-EFFECT-LEAK when the actual's
--    atoms escape the declared row, nothing when the impl is PURER than declared), so
--    the query yields nothing for it and the one report stands alone.  (An annotated
--    closed actual met by an OPEN declared arrow lands in the open~closed arm and
--    reports the same launder the #816 effect-var rigidity check would — one report, via
--    launderFlagged suppression — matching the pre-unify walk.)
export
launderEscapeFromLog : GraphCtx ->
  List EffRow ->
  List EffRow ->
  List AbsorptionEvent ->
  List Atom
launderEscapeFromLog gctx xs0 xs1 evts = go xs0 xs1
  where
    go [] _ = []
    go _ [] = []
    go (der :: dRest) (aer :: aRest) =
      let here = match aer
        EffRow _ None => []
        EffRow _ (Some _) => launderOpenActualArrow gctx der evts
      here ++ go dRest aRest

-- OPEN actual arrow: recover the absorbed launder atom from the trail, keyed on an OPEN
-- declared arrow's live tail; a CLOSED declared arrow's leak was already reported by the
-- closed~open arm's effectLeakCheck during the unify, so yield nothing.
launderOpenActualArrow : GraphCtx -> EffRow -> List AbsorptionEvent -> List Atom
launderOpenActualArrow gctx (EffRow declAtoms (Some cell)) evts =
  let tid = liveTailId cell
  if tid == 0 - 1 then
    []
  else
    atomsEscape gctx (atomsAbsorbedInto tid evts) declAtoms
launderOpenActualArrow _gctx (EffRow _ None) _ = []

-- the concrete atoms the window recorded as absorbed into the live tail [tid]
-- (resolving each event's stored cell live, per risk 2).
atomsAbsorbedInto : Int -> List AbsorptionEvent -> List Atom
atomsAbsorbedInto _ [] = []
atomsAbsorbedInto tid (ev :: rest) =
  if liveTailId ev.cell == tid then
    ev.atom :: atomsAbsorbedInto tid rest
  else
    atomsAbsorbedInto tid rest

-- The effect axis of W3 rigidity, one call shape for both kinds of method body:
-- every [effVars] effect var's row carries no concrete atom beyond what the
-- declared row at EVERY occurrence of that var in [mty] already covers
-- (IO-expanded, as the §5 escape check) — an atom unification poured into the var
-- from a position whose declared row lacks it is an intrinsic effect the caller
-- erases by instantiating the var to <> — and the vars' tails are pairwise
-- distinct; see checkImplEffVarRigidity.
-- #817 carve-out RETIRED (#823): a method effect variable may no longer alias an
-- INSTANCE-HEAD row parameter (`impl Mappable (Async e)`, whose `Suspend` arm
-- stored the callback and forced method `e'` ~ head `e`, charging the effect at
-- build time and performing it at force time).  With the `Deferred*` family the
-- head is the bare constructor and the callback row rides the index, so the
-- identification is never needed; the type-variable half never had the exception.
-- A default body has no instance head and passes [] for [headMonos].
export
checkMethodEffVarRigidity : ModuleCtx ->
  String ->
  List Mono ->
  List (String, List Kind) ->
  Ty ->
  List (String, Ref Effvar) ->
  Bool ->
  List String ->
  Option Loc ->
  Unit
checkMethodEffVarRigidity mctx subject headMonos gscope mty effVars launderFlagged eager loc =
  if anyContainsI
    (effVarTailIds effVars)
    (flatMap monoIndexEffvarIds headMonos) then
    pushTypeErrorOnceAt
      mctx
      TImplTooSpecific
      loc
      (aliasesHeadRowMsg subject mty)
  checkImplEffVarRigidity
    mctx
    subject
    gscope
    mty
    effVars
    launderFlagged
    eager
    loc

-- the effect half of the rigidity check: atom containment per declared
-- occurrence, then tail distinctness among the METHOD's own effect vars.
-- A method effect var aliasing an INSTANCE-HEAD row parameter is REJECTED, not
-- admitted: `checkMethodRigidityCore` pushes `T-IMPL-TOO-SPECIFIC` when a
-- method effect var's tail is among `monoIndexEffvarIds` of the head monos,
-- before it calls this function.  No legal impl needs that identification: with
-- the `Deferred*` family the head is the bare constructor and the callback row
-- rides the index.  This function's own dup set is therefore the METHOD's
-- own effect vars only — impl-head row tails never enter it.  (The TYPE-var
-- half never had an exception either: a method type var may never alias an
-- impl-head type var.)
checkImplEffVarRigidity : ModuleCtx ->
  String ->
  List (String, List Kind) ->
  Ty ->
  List (String, Ref Effvar) ->
  Bool ->
  List String ->
  Option Loc ->
  Unit
checkImplEffVarRigidity mctx subject scope mty effMap launderFlagged eager loc =
  let occs =
    effVarOccAtoms mctx.mcGraph mty
      ++ map (n => (n, [])) (rowArgNamesIn mctx scope mty)
  if launderFlagged then () else checkEffVarAtoms mctx subject occs effMap loc
  checkIndexOnlyEffVarsOpen mctx subject loc eager
  -- DEFERRED-PERFORMANCE residual (round-2 break 4; tracked, NOT enforced):
  -- a method effect var forced CLOSED post-unify is in truth a PIN — an impl
  -- that applies its <e>-callback inside a value whose declared row is pure
  -- (`act d k = (u => k ())` under `-> <e> (Unit -> Unit)`) closes e := <>,
  -- and a caller's effectful callback then runs inside a pure-typed thunk.
  -- Rejecting it here is CORRECT but outlaws the compiler's own Parser monad
  -- (`impl Mappable Parser` stores the callback under Parser's pure arrows —
  -- the identical shape, latent because the compiler only passes pure
  -- callbacks) and every pure-container deferred-application impl with it.
  -- Like #817, the honest result type needs grading (`Parser e a`, #820), so
  -- the channel is admitted for now and owned by #825 (pinned).
  if hasDupI (effVarTailIds effMap) then
    pushTypeErrorOnceAt
      mctx
      TImplTooSpecific
      loc
      (collapsesEffvarsMsg subject mty)

-- ── D-3 (#1095): a result-INDEX occurrence is a PROMISE, not a CHARGE ──────
-- `checkArgEffVarCoverage` lets a row-kinded occurrence in the method's RESULT
-- (`f e b`) discharge the argument-only obligation the callback's `<e>` raises.
-- That is right for the DECLARATION — `f e b` says "performs <e> when forced"
-- — but it says nothing about the CALL, so an impl that APPLIES its callback
-- (`gmap g (Done a) = Done (g a)`) performs <e> at call time on an arrow the
-- signature declares pure, and nothing charges it: `check` is green and a
-- value typed `Int` prints (both engines).  The declaration cannot see it
-- (the caller sees only the index) and the #803 per-arrow bound cannot see it
-- (applying the callback contributes the VARIABLE `e`, never an atom).  The
-- seam with the information intact is the IMPL BODY: under a signature whose
-- only non-argument occurrences of `e` are indices, the body must leave `e`
-- OPEN.  Performing it — or forcing an `e`-indexed argument — meets the
-- declared-pure arrow and CLOSES `e := <>`, which is exactly the pin
-- `effVarTailIds` documents as "the safe direction" for a var the method's
-- own arrow charges, and is a launder for one it does not.  Storing the
-- callback (`Susp (u => g a)`) unifies `e` with the container's own thunk row
-- and leaves it open, so the deferred arm the spec requires stays legal.
--
-- Scoped to INDEX-ONLY variables on purpose: a var the method's own arrow
-- charges (`map : (a -> <e> b) -> f a -> <e> f b`) may still close — the
-- compiler's own `impl Mappable Parser` stores its callback under a pure
-- arrow and does, which is #825's channel, out of scope here and pinned.
-- Closed alone is not the signal.  An index-only variable can also close
-- through an INDEX unification with no effect performed: `deferAp mf ma =
-- deferThen mf (g => deferMap g ma)` maps a PURE `g` (from `f e (a -> b)`,
-- whose arrow is `<>`), so `deferMap g ma : f <> b` meets the result `f e b`
-- and pins `e := <>` — honest, and sound (the value built carries `mf`'s real
-- row).  What distinguishes the eager arm is that the body PERFORMS `e` on one
-- of the method's own arrows.  So [eager] is computed at the impl seam from the
-- body's arrow rows BEFORE they are unified with the declared (pure) arrows —
-- the same pre-unify snapshot the #803 launder query takes — and only a var in
-- that set is reported here.  (An interface DEFAULT body has no such snapshot
-- available at its rigidity read and passes `[]`: a residual, not a rule.)
checkIndexOnlyEffVarsOpen : ModuleCtx ->
  String ->
  Option Loc ->
  List String ->
  Unit
checkIndexOnlyEffVarsOpen mctx subject loc eager =
  checkIndexOnlyGo mctx subject loc eager

-- the index-only vars of [mty] that some body arrow row (pre-unify) carries as
-- its tail — i.e. the body performs them at call time.
-- THE BODY'S cells are not the signature'S CELLS.  At the impl seam the
-- clause parameters are inferred fresh (`g : a -> <ρ> b`), and `ρ` is only
-- identified with the declared `<e>` by the final `unify expected actual`.
-- So the pre-unify arrow rows carry `ρ` (or whatever it has been linked to
-- meanwhile), never `e` itself.  [expected]/[actual] are walked in parallel
-- to pair each declared row cell with the actual cell at the same position
-- (`pairRowCells`), and the scan asks whether any of a var's actual
-- counterparts is a tail of some body arrow row.
export
eagerIndexOnlyVars : List String ->
  List (String, Ref Effvar) ->
  List EffRow ->
  Mono ->
  Mono ->
  List String
eagerIndexOnlyVars [] _ _ _ _ = []
eagerIndexOnlyVars idx effMap actualArrows expected actual =
  let tails = flatMap rowTailId actualArrows
  let pairs = pairRowCells expected actual
  filterList (v => effVarCellPerformed v effMap pairs tails) idx

-- (declared cell id, actual cell id) for every row found at the same
-- structural position of the two types — arrow latent rows and index rows,
-- under applications and arrows.  Ids are read AFTER normalization, so a cell
-- already linked during body inference reports its live representative.
pairRowCells : Mono -> Mono -> List (Int, Int)
pairRowCells d a = match peelQual d
  TFun d1 dr d2 => match peelQual a
    TFun a1 ar a2 => pairRows dr ar ++ pairRowCells d1 a1 ++ pairRowCells d2 a2
    _ => []
  TApp d1 d2 => match peelQual a
    TApp a1 a2 => pairRowCells d1 a1 ++ pairRowCells d2 a2
    _ => []
  TEff dr => match peelQual a
    TEff ar => pairRows dr ar
    _ => []
  TVar _ | TCon _ _ | TRigid _ | TQual _ _ | TAuth _ => []

pairRows : EffRow -> EffRow -> List (Int, Int)
pairRows dr ar = match rowTailId dr
  [did] => map (aid => (did, aid)) (rowTailId ar)
  _ => []

effVarCellPerformed : String ->
  List (String, Ref Effvar) ->
  List (Int, Int) ->
  List Int ->
  Bool
effVarCellPerformed v effMap pairs tails = match lookupAssoc v effMap
  Some cell =>
    -- Compare live representatives, not the stable identity of an earlier
    -- linked cell: pairs/tails were recorded through normalization.
    let dids = rowTailId (EffRow [] (Some cell))
    anyList
      (did =>
        containsI did tails
          || anyList (p => fst p == did && containsI (snd p) tails) pairs)
      dids
  None => False

checkIndexOnlyGo : ModuleCtx -> String -> Option Loc -> List String -> Unit
checkIndexOnlyGo mctx subject loc xs0 = go xs0
  where
    go [] = ()
    go (v :: rest) =
      -- [eager] already holds only the vars the body performed on a method arrow
      -- (`eagerIndexOnlyVars`); whether the cell then closed (the pre-#821 unify)
      -- or the ambient became a join (#821) is not the signal, the performing is.
      pushTypeErrorOnceAt mctx TEffectIndexEager loc (indexEagerMsg subject v)
      go rest

-- The earliest collected call that ran a variable now on one of [actual]'s arrows.
export
performSiteIn : Option (Ref (List (Ref Effvar, Option Loc))) ->
  Mono ->
  Option Loc
performSiteIn None _ = None
performSiteIn (Some sites) actual =
  let tails = flatMap rowTailId (allArrowEffs actual)
  findMap
    (site =>
      if anyList
        (id => containsI id tails)
        (rowTailId (EffRow [] (Some (fst site)))) then
        snd site
      else
        None)
    (reverseL sites.value)

-- the method effect vars that ride an ARGUMENT (a callback row or a row-kinded
-- argument) and occur on NO row the method's own type charges — every
-- non-argument occurrence is a result index.
export
indexOnlyEffVars : ModuleCtx -> List (String, List Kind) -> Ty -> List String
indexOnlyEffVars mctx scope mty =
  let argNames = dedup (map fst (methodEffArgOccs mctx scope mty))
  let charged = map fst (methodEffChargedOccs mctx.mcGraph mty)
  filterList (v => not (contains v charged)) argNames

-- effect-var occurrences on rows the method's type CHARGES: each spine arrow's
-- own latent row, and every arrow row written inside the final return type.
-- The `effVarOccAtoms` half of `methodEffRetOccs` minus the two INDEX forms —
-- the row-kinded-slot padding (`rowArgAtomsIn`) and a bare row written in a
-- slot (`TyRow`, `Box <Stdout | e> Unit`) — which promise rather than charge.
methodEffChargedOccs : GraphCtx -> Ty -> List (String, List Atom)
methodEffChargedOccs gctx (TyConstrained _ t) = methodEffChargedOccs gctx t
methodEffChargedOccs gctx (TyEffect labels tails t) =
  occsOfTails gctx tails labels ++ methodEffChargedOccs gctx t
methodEffChargedOccs gctx (TyFun _ b) = methodEffChargedOccs gctx b
methodEffChargedOccs gctx t = effVarChargedOccs gctx t

effVarChargedOccs : GraphCtx -> Ty -> List (String, List Atom)
effVarChargedOccs gctx (TyEffect labels tails t) =
  occsOfTails gctx tails labels ++ effVarChargedOccs gctx t
effVarChargedOccs gctx (TyApp a b) =
  effVarChargedOccs gctx a ++ effVarChargedOccs gctx b
effVarChargedOccs gctx (TyFun a b) =
  effVarChargedOccs gctx a ++ effVarChargedOccs gctx b
effVarChargedOccs gctx (TyTuple ts) = flatMap (effVarChargedOccs gctx) ts
effVarChargedOccs gctx (TyConstrained _ t) = effVarChargedOccs gctx t
effVarChargedOccs gctx (TyNamed _ t _) = effVarChargedOccs gctx t
effVarChargedOccs gctx (TyQual t _ _) = effVarChargedOccs gctx t
effVarChargedOccs _gctx (TyCon {} | TyVar _ | TyRow _ _ _ | TyAuth _ _) = []

checkEffVarAtoms : ModuleCtx ->
  String ->
  List (String, List Atom) ->
  List (String, Ref Effvar) ->
  Option Loc ->
  Unit
checkEffVarAtoms mctx subject occs xs0 loc = go xs0
  where
    go [] = ()
    go ((n, cell) :: rest) =
      let esc =
        effVarOccEscape
          mctx.mcGraph
          n
          (effrowLabels (EffRow [] (Some cell)))
          occs
      if isNonEmptyL esc then
        pushTypeErrorOnceAt
          mctx
          TEffectLaunder
          loc
          (effVarLaunderMsg subject n esc)
      go rest

-- the first occurrence of var [n] whose declared atoms fail to cover
-- [instAtoms]: laundering demands EVERY occurrence cover the instantiation,
-- since the caller reads the var's row at each of them independently.
effVarOccEscape : GraphCtx ->
  String ->
  List Atom ->
  List (String, List Atom) ->
  List Atom
effVarOccEscape gctx n instAtoms occs0 = go occs0
  where
    go _
      | isEmptyL instAtoms = []
    go [] = []
    go ((m, declAtoms) :: rest) =
      if m == n && isNonEmptyL (atomsEscape gctx instAtoms declAtoms) then
        atomsEscape gctx instAtoms declAtoms
      else
        go rest

-- (name, written atoms) for each named-tail row occurrence in a method's AST
-- type — every TyEffect node, on the arrow spine or nested (tuples, callback
-- rows, data-arg rows).  Bare row-kinded ctor-arg slots (`Async e a`) carry no
-- written atoms and are contributed by rowArgNames at the call site.
effVarOccAtoms : GraphCtx -> Ty -> List (String, List Atom)
effVarOccAtoms gctx (TyEffect labels tails t) =
  occsOfTails gctx tails labels ++ effVarOccAtoms gctx t
-- A bare row atom (#997) is a named-tail row occurrence exactly like
-- `TyEffect` above, just with no wrapped type. Without this arm, a KRow
-- ctor-arg written as `Box <Stdout | e> Int` was invisible to
-- `checkImplEffVarRigidity`'s coverage set, so the impl-body T-EFFECT-LAUNDER
-- check over-fired ("not sourced from any argument") on an argument that
-- demonstrably DOES declare the atom.
effVarOccAtoms gctx (TyRow labels tails _) = occsOfTails gctx tails labels
effVarOccAtoms gctx (TyApp a b) = effVarOccAtoms gctx a ++ effVarOccAtoms gctx b
effVarOccAtoms gctx (TyFun a b) = effVarOccAtoms gctx a ++ effVarOccAtoms gctx b
effVarOccAtoms gctx (TyTuple ts) = flatMap (effVarOccAtoms gctx) ts
effVarOccAtoms gctx (TyConstrained _ t) = effVarOccAtoms gctx t
effVarOccAtoms gctx (TyNamed _ t _) = effVarOccAtoms gctx t
effVarOccAtoms gctx (TyQual t _ _) = effVarOccAtoms gctx t
effVarOccAtoms _gctx (TyCon {} | TyVar _ | TyAuth _ _) = []

export
memberEffectRoots : ScopedMember -> Map Int Unit -> Map Int Unit
memberEffectRoots member roots =
  let inputs =
    if member.smSigned.value then
      roots
    else
      effectRoots member.smOwned.bsValue roots
  IdMap.foldWithKey
    (acc id _ => IdMap.insert id () acc)
    inputs
    member.smDeclaredRoots.value

-- a signatured binding's body must not perform a concrete effect its signature
-- doesn't declare; effect *variables* (polymorphic `<e>`) carry no labels and so
-- never escape (Phase 79e)
export
checkEffectEscape : DynCtx -> Int -> String -> List Atom -> EffRow -> Unit
checkEffectEscape dyn arity m effs body = match dyn.dcGroup
  None => ()
  Some group => checkEffectEscapeIn dyn.dcModule group arity m effs body

checkEffectEscapeIn : ModuleCtx ->
  GroupCtx ->
  Int ->
  String ->
  List Atom ->
  EffRow ->
  Unit
checkEffectEscapeIn mctx group arity m effs body =
  match omLookup m mctx.mcCells.sigTyMapRef.value
    None => ()
    -- #797: a genuinely open declared row (free return-position tail var, no
    -- argument-side occurrence) has nothing to escape FROM — the row admits
    -- whatever the body performs, which is what a free tail var MEANS.  Skipping
    -- here rather than widening `declaredEffects` keeps the CLOSED-row rejection
    -- (and its wording) byte-identical.
    Some written =>
      let ty = bodySpine mctx arity written
      if declaredEffectsOpen mctx ty then
        ()
      else
        group.gcBodyRows := (m, (ty, body)) :: group.gcBodyRows.value
        deferEscapes group m (filterList (atom => not (concreteAtom atom)) effs)
        match (atomsEscape
          mctx.mcGraph
          (filterList concreteAtom effs)
          (declaredEffects mctx.mcGraph ty))
          -- An atom whose authority is still symbolic is the scoped solver's to
          -- decide once the binding's arguments have bounded it; comparing it
          -- here would report a variable a later solution resolves.

          [] => ()
          extras =>
            group.gcPendingEscapes :=
              PendingEscape {
                  peMember = m,
                  peLoc = mctx.mcLoc,
                  peMessage =
                    effectEscapeMsg
                      mctx.mcCells.currentModuleRef.value
                      m
                      (declaredEffects mctx.mcGraph ty)
                      (declaredEffectTail ty)
                      extras,
                  peExtras = extras,
                }
                :: group.gcPendingEscapes.value

deferEscapes : GroupCtx -> String -> List Atom -> Unit
deferEscapes _ _ [] = ()
deferEscapes group m atoms =
  group.gcDeferredEscapes := (m, atoms) :: group.gcDeferredEscapes.value

-- After a group's solver scope has closed: report the walk's finding for a
-- member the solver said nothing about, and drop it for one it reported.
export
flushPendingEscapes : ModuleCtx -> Option GroupCtx -> Unit
flushPendingEscapes _mctx None = ()
flushPendingEscapes mctx (Some group) =
  let pending = reverseL group.gcPendingEscapes.value
  group.gcPendingEscapes := []
  group.gcDeferredEscapes := []
  group.gcBodyRows := []
  each
    (entry =>
      if omHasKey entry.peMember mctx.mcCells.rowFailureReportedRef.value then
        ()
      else
        pushTypeErrorAt mctx TEffectLeak entry.peLoc entry.peMessage)
    pending

concreteAtom : Atom -> Bool
concreteAtom a = not (authHasVars (atomAuth a))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "PredicateSlot" false) (mem "WholeLabelRead" true) (mem "BindingRole" true) (mem "AbsorptionEvent" true) (mem "GrantBinder" true) (mem "GrantCallee" true) (mem "GrantOcc" true) (mem "MethodGrant" true) (mem "DynCtx" false) (mem "GraphCtx" false) (mem "GroupCtx" false) (mem "PendingEscape" true) (mem "Kind" false) (mem "ModuleCtx" false) (mem "NumBoundaryDisposition" false) (mem "ObligationSite" false) (mem "OpenEffectScope" true) (mem "ScopedMember" false) (mem "TcEnv" false) (mem "UObligation" false) (mem "siteFor" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "oncePerVars" false) (mem "authCellsIn" false) (mem "authIdsIn" false) (mem "effvarLevel" false) (mem "monoUnboundIds" false) (mem "qualifierAuthIds" false) (mem "allArrowEffs" false) (mem "authRoots" false) (mem "authRowRoots" false) (mem "containsI" false) (mem "effectCells" false) (mem "effectRoots" false) (mem "effectRowRoots" false) (mem "joinCellOf" false) (mem "monoIndexEffvarIds" false) (mem "newEffvarId" false) (mem "peelQual" false) (mem "rowTailId" false) (mem "schemeIds" false) (mem "tyAppSpine" false) (mem "liveTailId" false) (mem "anyContainsI" false) (mem "atomAtTop" false) (mem "unquantifiedRowIds" false) (mem "effVarTailIds" false) (mem "hasDupI" false) (mem "isPreludeOrigin" false) (mem "tconBuiltin" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "aliasesHeadRowMsg" false) (mem "authorityUnheldHelp" false) (mem "authorityUnheldMsg" false) (mem "authorityWholeLabelHelp" false) (mem "authorityWholeLabelMsg" false) (mem "argAtomsMsgFor" false) (mem "argOnlyEffVarMsg" false) (mem "collapsesEffvarsMsg" false) (mem "effectEscapeMsg" false) (mem "effectInclusionMsg" false) (mem "storedFunctionHelp" false) (mem "signatureRowHelp" false) (mem "effectUndeterminedMsg" false) (mem "effVarLaunderMsg" false) (mem "indexEagerMsg" false) (mem "locWithin" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "goalsCarried" false) (mem "uOblArgs" false))))
(DUse false (UseGroup ("types" "tc_solve_entail") ((mem "undecidedGoals" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "mctxAt" false) (mem "wMark" false) (mem "wLive" false) (mem "wSnapshot" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "appliedKinds" false) (mem "declGradedScope" false) (mem "effTailNames" false) (mem "funClausePair" false) (mem "lookupVar" false) (mem "methodArgs" false) (mem "removeAllS" false) (mem "tyTabKey" false) (mem "envVarType" false) (mem "envAlphaLets" false) (mem "lookupLocalFlag" false) (mem "lookupStandaloneValue" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeError" false) (mem "pushTypeErrorAt" false) (mem "pushTypeErrorHelp" false) (mem "pushTypeErrorOnceAt" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "closeVariables" false) (mem "postponePendingJoins" false) (mem "settlePendingJoins" false) (mem "atomsEscape" false) (mem "authorityFailureMsg" false) (mem "effectLeakIn" false) (mem "keepUnheldRead" false) (mem "keepWholeLabelRead" false) (mem "readConfirmed" false) (mem "wholeLabelCause" false) (mem "effectLeakMsg" false) (mem "effectSiteKey" false) (mem "enterLevel" false) (mem "exitLevel" false) (mem "freshEffvarAt" false) (mem "freshVar" false) (mem "lowerAuthLevels" false) (mem "lowerRowLevels" false) (mem "monoUnboundVarLevels" false) (mem "producedSlotCovariants" false) (mem "reportIndexFailure" false) (mem "resolvePendingJoins" false) (mem "widenOpenedFor" false))))
(DUse false (UseGroup ("types" "tc_decls_types") ((mem "atomsOfWritten" false) (mem "expandAliasHeadTy" false) (mem "rowArgNames" false) (mem "rowArgNamesIn" false))))
(DUse false (UseGroup ("types" "tc_decls") ((mem "krowArgVarAtoms" false) (mem "paramRowAtomsOf" false) (mem "rowArgAtomsIn" false))))
(DUse false (UseGroup ("types" "tc_solve_check") ((mem "connectedIds" false) (mem "localAbsSlots" false) (mem "registerLocalAbs" false) (mem "settleLocalBoundary" false) (mem "settleScopeQualifiers" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "Authvar" true) (mem "authHasVars" false) (mem "authSub" false) (mem "authvarId" false) (mem "authvarLevel" false) (mem "isClosedLevel" false) (mem "authVars" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" true) (mem "EffLabel" true) (mem "EffRow" true) (mem "Effvar" true) (mem "atomAuth" false) (mem "atomKey" false) (mem "atomsDiff" false) (mem "effrowLabels" false) (mem "effvarId" false) (mem "findAtom" false) (mem "rowFlat" false))))
(DUse false (UseGroup ("types" "repr") ((mem "AuthResidual" true) (mem "Mono" true) (mem "Scheme" true) (mem "ppEachShared" false) (mem "IfaceRef" true) (mem "TypeNames" false) (mem "normalize" false) (mem "typeNamesOf" false) (mem "effvarNameKey" false))))
(DUse false (UseGroup ("types" "effect_bindings") ((mem "BindingSummary" true) (mem "newBindingSummary" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "EffAtomTy" true) (mem "EvId" true) (mem "Expr" true) (mem "IfaceMethod" true) (mem "LetBind" true) (mem "Loc" true) (mem "Pat" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "firstTyLoc" false) (mem "orElseLoc" false) (mem "Lit" true))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omDelete" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("types" "effect_solver") ((mem "AuthWanted" true) (mem "ScopeRoles" true) (mem "SummaryFailure" true) (mem "valueScopeRoles" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "contains" false) (mem "dedup" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "joinWith" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "reverseL" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "indexed" false))))
(DUse false (UseGroup ("types" "effect_values") ((mem "producedInputTypes" false))))
(DUse false (UseAlias ("types" "effect_solver") "EffectSolver"))
(DUse false (UseAlias ("map") "IdMap"))
(DUse false (UseGroup ("types" "scopes") ((mem "ScopeOwner" true))))
(DUse false (UseGroup ("types" "effect_infer") ((mem "AlphaEnv" true) (mem "alphaOf" false) (mem "noOuterLets" false) (mem "typeAuthority" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" true) (mem "Behind" true))))
(DUse false (UseGroup ("types" "tc_scope") ((mem "methodEntryHere" false))))
(DUse false (UseGroup ("types" "tc_grants") ((mem "finishFileValueScope" false) (mem "registerLocalGrants" false))))
(DTypeSig false "effectSiteOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ObligationSite") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "effectSiteOf" ((PVar "_mctx") PWild (PCon "None") PWild) (EVar "None"))
(DFunDef false "effectSiteOf" ((PVar "mctx") (PVar "site") (PCon "Some" (PVar "label")) (PVar "bound")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "orElseLoc") (EFieldAccess (EVar "site") "osBody")) (EFieldAccess (EVar "site") "osLoc"))) (ELam ((PVar "span")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "effectSiteKey") (EFieldAccess (EVar "site") "osFn")) (EVar "label"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSitesRef") "value"))) (ELam ((PVar "sites")) (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "auth") (PVar "at"))) (EMatch (EVar "at") (arm (PCon "Some" (PVar "loc")) ((GBool (EBinOp "&&" (EApp (EApp (EVar "locWithin") (EVar "span")) (EVar "loc")) (EApp (EVar "not") (EApp (EApp (EVar "withinBound") (EVar "auth")) (EVar "bound")))))) (EVar "at")) (arm PWild () (EVar "None"))))) (EApp (EVar "reverseL") (EVar "sites"))))))))
(DTypeSig false "openSiteOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "EffRow") (TyCon "Loc")))) (TyFun (TyApp (TyCon "SummaryFailure") (TyCon "ObligationSite")) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "openSiteOf" ((PVar "mctx") (PVar "sites") (PVar "failure")) (ELet false (PVar "site") (EFieldAccess (EVar "failure") "esfContext") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "orElseLoc") (EFieldAccess (EVar "site") "osBody")) (EFieldAccess (EVar "site") "osLoc"))) (ELam ((PVar "span")) (ELet false (PVar "upper") (EApp (EVar "fst") (EApp (EVar "rowFlat") (EFieldAccess (EVar "failure") "esfUpper"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "site") "osFn")) (EVar "sites"))) (ELam ((PVar "performed")) (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "row") (PVar "at"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "locWithin") (EVar "span")) (EVar "at")) (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "row")))) (EVar "upper")))) (EApp (EVar "Some") (EVar "at")) (EVar "None")))) (EVar "performed")))))))))
(DTypeSig false "openSitesByBinding" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "EffRow") (TyCon "Loc"))))))
(DFunDef false "openSitesByBinding" ((PVar "mctx")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "fn") (PVar "row") (PVar "at"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "fn")) (EBinOp "::" (ETuple (EVar "row") (EVar "at")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "fn")) (EVar "acc"))))) (EVar "acc")))) (EVar "omEmpty")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openRowSites") "value")))
(DTypeSig false "withinBound" (TyFun (TyCon "Authority") (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyCon "Bool"))))
(DFunDef false "withinBound" (PWild (PCon "None")) (EVar "False"))
(DFunDef false "withinBound" ((PVar "auth") (PCon "Some" (PVar "hi"))) (EApp (EApp (EVar "authSub") (EVar "auth")) (EVar "hi")))
(DTypeSig true "beginEffectSummaryScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "beginEffectSummaryScope" ((PVar "mctx") PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes")) (EBinOp "::" (ERecordCreate "OpenEffectScope" ((fa "oesFlows" (EApp (EVar "wSnapshot") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fileValueFlows"))) (fa "oesImplObls" (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls"))) (fa "oesObls" (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls"))))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes") "value")))) (DoExpr (EApp (EApp (EApp (EVar "EffectSolver.openSummaryScope") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EApp (EApp (EVar "newEffvarId") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")))))
(DTypeSig true "freshEffectSummary" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "EffRow"))))
(DFunDef false "freshEffectSummary" ((PVar "mctx") PWild) (EApp (EApp (EVar "EffectSolver.newSummary") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EApp (EApp (EVar "newEffvarId") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))))
(DTypeSig true "recordEffectBody" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "recordEffectBody" ((PVar "mctx") (PVar "summary") (PVar "lower")) (EApp (EApp (EApp (EVar "EffectSolver.recordBodyLower") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EVar "summary")) (EVar "lower")))
(DTypeSig false "summaryEscape" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom")))))))
(DFunDef false "summaryEscape" ((PVar "_gctx") (PCon "True") (PVar "lower") (PVar "upper")) (EApp (EApp (EVar "atomsDiff") (EVar "lower")) (EVar "upper")))
(DFunDef false "summaryEscape" ((PVar "gctx") (PCon "False") (PVar "lower") (PVar "upper")) (EApp (EApp (EApp (EVar "atomsEscape") (EVar "gctx")) (EVar "lower")) (EVar "upper")))
(DTypeSig false "settleOpenScopeQualifiers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "settleOpenScopeQualifiers" ((PVar "mctx") PWild) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes") "value") (arm (PCons (PVar "scope") PWild) () (EApp (EApp (EApp (EVar "settleScopeQualifiers") (EVar "mctx")) (EFieldAccess (EVar "scope") "oesImplObls")) (EFieldAccess (EVar "scope") "oesObls"))) (arm (PList) () (ELit LUnit))))
(DData Public "LeftIndices" () ((variant "LeftIndices" (ConNamed (field "liRows" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar")))) (field "liAuths" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Authvar"))))))) ())
(DTypeSig true "leaveGoalIndices" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "UObligation"))))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "LeftIndices")))))
(DFunDef false "leaveGoalIndices" ((PVar "mctx") (PVar "leaves") (PVar "quantifying")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes") "value") (arm (PCons (PVar "scope") PWild) () (EBlock (DoLet false false (PVar "outer") (EBinOp "-" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1)))) (DoLet false false (PVar "carried") (EApp (EApp (EVar "quantifiedByAll") (EVar "outer")) (EVar "quantifying"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "++" (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EFieldAccess (EVar "scope") "oesImplObls")) (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EFieldAccess (EVar "scope") "oesObls"))) (EApp (EApp (EVar "leaves") (EVar "mctx")) (EVar "outer"))) (EApp (EApp (EVar "indexedGoals") (EVar "mctx")) (EVar "outer"))) (EApp (EVar "filterList") (ELam ((PTuple PWild (PVar "args"))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "carried")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))))) (EApp (EVar "flatMap") (ELam ((PTuple (PVar "o") (PVar "args"))) (EApp (EApp (EApp (EApp (EVar "undecidedGoals") (ERecordUpdate (EApp (EVar "siteFor") (EVar "mctx")) ((fa "sxSite" (EFieldAccess (EVar "o") "loc"))))) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EApp (EApp (EVar "map") (EVar "normalize")) (EVar "args")))))) (EApp (EApp (EVar "ownIndices") (EVar "mctx")) (EVar "outer"))) (EApp (EApp (EVar "withRelatedAuths") (EVar "mctx")) (EVar "outer"))) (EApp (EApp (EVar "withoutDeclared") (EVar "mctx")) (EVar "outer"))) (EApp (EApp (EVar "lowerIndices") (EVar "mctx")) (EVar "outer")))))) (arm (PList) () (EVar "noneLeft"))))
(DTypeSig true "retainCarriedRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))
(DFunDef false "retainCarriedRows" ((PVar "mctx") (PVar "quantifying") (PVar "retained")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes") "value") (arm (PCons (PVar "scope") PWild) ((GBool (EApp (EVar "isNonEmptyL") (EVar "quantifying")))) (EBlock (DoLet false false (PVar "outer") (EBinOp "-" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1)))) (DoLet false false (PVar "declared") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (DoLet false false (PVar "quantified") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "id") (PVar "level"))) (EIf (EBinOp "&&" (EBinOp ">" (EVar "level") (EVar "outer")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "id"))) (EVar "declared")))) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (ELit LUnit)) (EVar "acc")) (EVar "acc")))) (EVar "IdMap.empty")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundVarLevels")) (EVar "quantifying")))) (DoLet false true (PVar "namesNew") (ELam ((PVar "args")) (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "retained"))))) (EApp (EVar "IdMap.keys") (EFieldAccess (EApp (EApp (EApp (EVar "ownIndices") (EVar "mctx")) (EVar "outer")) (EVar "args")) "liRows"))))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "++" (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EFieldAccess (EVar "scope") "oesImplObls")) (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EFieldAccess (EVar "scope") "oesObls"))) (EApp (EApp (EApp (EVar "carriedTypes") (EVar "mctx")) (EVar "quantified")) (EVar "namesNew"))) (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "effectRoots") (EVar "t")) (EVar "acc")))) (EVar "retained")))))) (arm PWild () (EVar "retained"))))
(DTypeSig false "carriedTypes" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "carriedTypes" ((PVar "mctx") (PVar "quantified") (PVar "wanted") (PVar "goals")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "goals") (EApp (EVar "map") (ELam ((PVar "o")) (ETuple (EVar "o") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))))) (EApp (EVar "filterList") (ELam ((PTuple PWild (PVar "args"))) (EBinOp "&&" (EApp (EVar "wanted") (EVar "args")) (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "quantified")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))))) (EApp (EVar "flatMap") (ELam ((PTuple (PVar "o") (PVar "args"))) (EApp (EApp (EApp (EApp (EVar "goalsCarried") (EApp (EApp (EVar "mctxAt") (EFieldAccess (EVar "o") "loc")) (EVar "mctx"))) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EApp (EApp (EVar "map") (EVar "normalize")) (EVar "args")))))))
(DTypeSig true "quantifyCarriedIndices" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Scheme")) (TyApp (TyCon "List") (TyCon "Scheme"))))))
(DFunDef false "quantifyCarriedIndices" ((PVar "mctx") (PVar "goals") (PVar "schemes")) (EBlock (DoLet false false (PVar "outer") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (DoLet false true (PVar "setOf") (ELam ((PVar "ids")) (EApp (EVar "IdMap.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "id")) (ETuple (EVar "id") (ELit LUnit)))) (EVar "ids"))))) (DoLet false false (PVar "typed") (EApp (EVar "setOf") (EApp (EApp (EVar "flatMap") (EVar "schemeIds")) (EVar "schemes")))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "map") (EBinOp "<<" (EVar "setOf") (EVar "schemeRowIds"))) (EVar "schemes"))) (DoLet false false (PVar "auths") (EApp (EApp (EVar "map") (EBinOp "<<" (EVar "setOf") (EVar "schemeAuthIds"))) (EVar "schemes"))) (DoLet false true (PVar "someLacks") (ELam ((PVar "id")) (ELam ((PVar "sets")) (EBinOp "&&" (EApp (EApp (EVar "anyList") (EApp (EVar "IdMap.has") (EVar "id"))) (EVar "sets")) (EApp (EVar "not") (EApp (EApp (EVar "allList") (EApp (EVar "IdMap.has") (EVar "id"))) (EVar "sets"))))))) (DoLet false true (PVar "namesNew") (ELam ((PVar "args")) (EBinOp "||" (EApp (EVar "not") (EApp (EVar "namesNone") (EApp (EApp (EApp (EVar "ownIndices") (EVar "mctx")) (EVar "outer")) (EVar "args")))) (EMatch (EVar "schemes") (arm (PCons PWild (PCons PWild PWild)) () (EBinOp "||" (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EApp (EVar "someLacks") (EVar "id")) (EVar "rows")))) (EApp (EVar "IdMap.keys") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "effectCells") (EVar "t")) (EVar "acc")))) (EVar "Map.empty")) (EVar "args")))) (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EApp (EVar "someLacks") (EVar "id")) (EVar "auths")))) (EApp (EVar "IdMap.keys") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EVar "acc")))) (EVar "Map.empty")) (EVar "args")))))) (arm PWild () (EVar "False")))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "carriedTypes") (EVar "mctx")) (EVar "typed")) (EVar "namesNew")) (EVar "goals")) (arm (PList) () (EVar "schemes")) (arm (PVar "carried") () (EBlock (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "ownIndices") (EVar "mctx")) (EVar "outer")) (EVar "carried"))) (DoLet false true (PVar "known") (ELam ((PVar "ids")) (ELam ((PVar "sets")) (ELam ((PVar "id")) (ELam (PWild) (EBinOp "||" (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "ids")) (EApp (EApp (EVar "anyList") (EApp (EVar "IdMap.has") (EVar "id"))) (EVar "sets")))))))) (DoLet false false (PVar "named") (ERecordCreate "LeftIndices" ((fa "liRows" (EApp (EApp (EVar "IdMap.filterWithKey") (EApp (EApp (EVar "known") (EFieldAccess (EVar "own") "liRows")) (EVar "rows"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "effectCells") (EVar "t")) (EVar "acc")))) (EVar "Map.empty")) (EVar "carried")))) (fa "liAuths" (EApp (EApp (EVar "IdMap.filterWithKey") (EApp (EApp (EVar "known") (EFieldAccess (EVar "own") "liAuths")) (EVar "auths"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EVar "acc")))) (EVar "Map.empty")) (EVar "carried"))))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "cell")) (EApp (EApp (EApp (EVar "closeVariables") (EVar "mctx")) (EApp (EApp (EVar "EffRow") (EListLit)) (EVar "None"))) (EApp (EVar "TEff") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "cell"))))))) (EApp (EVar "IdMap.values") (EFieldAccess (EVar "own") "liRows")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "cell")) (EApp (EApp (EApp (EVar "closeVariables") (EVar "mctx")) (EApp (EApp (EVar "EffRow") (EListLit)) (EVar "None"))) (EApp (EVar "TAuth") (EApp (EVar "AVar") (EVar "cell")))))) (EApp (EVar "IdMap.values") (EFieldAccess (EVar "own") "liAuths")))) (DoExpr (EApp (EApp (EVar "map") (EApp (EVar "quantifyingIndices") (EVar "named"))) (EVar "schemes")))))))))
(DTypeSig false "quantifyingIndices" (TyFun (TyCon "LeftIndices") (TyFun (TyCon "Scheme") (TyCon "Scheme"))))
(DFunDef false "quantifyingIndices" (PWild (PAs "sch" (PCon "Forall" (PList) PWild PWild PWild PWild PWild))) (EVar "sch"))
(DFunDef false "quantifyingIndices" ((PVar "named") (PCon "Forall" (PVar "ids") (PVar "rows") (PVar "auths") (PVar "kept") (PVar "force") (PVar "body"))) (EBlock (DoLet false true (PVar "more") (ELam ((PVar "own")) (ELam ((PVar "cells")) (EBinOp "++" (EVar "own") (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "own"))))) (EApp (EVar "IdMap.keys") (EVar "cells"))))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EVar "ids")) (EApp (EApp (EVar "more") (EVar "rows")) (EFieldAccess (EVar "named") "liRows"))) (EApp (EApp (EVar "more") (EVar "auths")) (EFieldAccess (EVar "named") "liAuths"))) (EVar "kept")) (EVar "force")) (EVar "body")))))
(DTypeSig false "schemeRowIds" (TyFun (TyCon "Scheme") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "schemeRowIds" ((PCon "Forall" PWild (PVar "rows") PWild PWild PWild PWild)) (EVar "rows"))
(DTypeSig false "schemeAuthIds" (TyFun (TyCon "Scheme") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "schemeAuthIds" ((PCon "Forall" PWild PWild (PVar "auths") PWild PWild PWild)) (EVar "auths"))
(DTypeSig false "indexedGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "indexedGoals" ((PVar "mctx") (PVar "outer") (PVar "goals")) (EBinOp "|>" (EBinOp "|>" (EVar "goals") (EApp (EVar "map") (ELam ((PVar "o")) (ETuple (EVar "o") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))))) (EApp (EVar "filterList") (ELam ((PTuple PWild (PVar "args"))) (EApp (EVar "not") (EApp (EVar "namesNone") (EApp (EApp (EApp (EVar "ownIndices") (EVar "mctx")) (EVar "outer")) (EVar "args"))))))))
(DTypeSig true "goalsReachingOut" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "UObligation")))))))
(DFunDef false "goalsReachingOut" ((PVar "heads") (PVar "mctx") (PVar "outer") (PVar "goals")) (EBlock (DoLet false false (PVar "typed") (EApp (EApp (EVar "map") (ELam ((PVar "o")) (ETuple (EVar "o") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))))) (EVar "goals"))) (DoLet false false (PVar "quantified") (EApp (EVar "IdMap.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "id")) (ETuple (EVar "id") (ELit LUnit)))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "heads"))))) (DoLet false false (PVar "older") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "id") (PVar "level"))) (EIf (EBinOp "&&" (EBinOp "<=" (EVar "level") (EVar "outer")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "quantified")))) (EApp (EVar "Some") (ETuple (EVar "id") (ELit LUnit))) (EVar "None")))) (EApp (EApp (EVar "flatMap") (EBinOp ">>" (EVar "snd") (EApp (EVar "flatMap") (EVar "monoUnboundVarLevels")))) (EVar "typed")))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "older")) (EListLit) (EBlock (DoLet false false (PVar "reached") (EApp (EApp (EApp (EVar "connectedIds") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EVar "IdMap.fromList") (EVar "older"))) (EVar "goals"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EVar "typed") (EApp (EVar "filterList") (ELam ((PTuple PWild (PVar "args"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "reached")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args")))))) (EApp (EVar "map") (EVar "fst")))))))))
(DTypeSig false "quantifiedByAll" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "quantifiedByAll" (PWild (PList)) (EVar "Map.empty"))
(DFunDef false "quantifiedByAll" ((PVar "outer") (PCons (PVar "first") (PVar "rest"))) (EBlock (DoLet false true (PVar "own") (ELam ((PVar "t")) (EApp (EVar "IdMap.fromList") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "id") (PVar "level"))) (EIf (EBinOp ">" (EVar "level") (EVar "outer")) (EApp (EVar "Some") (ETuple (EVar "id") (ELit LUnit))) (EVar "None")))) (EApp (EVar "monoUnboundVarLevels") (EVar "t")))))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "IdMap.intersection") (EVar "acc")) (EApp (EVar "own") (EVar "t"))))) (EApp (EVar "own") (EVar "first"))) (EVar "rest")))))
(DTypeSig false "noneLeft" (TyCon "LeftIndices"))
(DFunDef false "noneLeft" () (ERecordCreate "LeftIndices" ((fa "liRows" (EVar "Map.empty")) (fa "liAuths" (EVar "Map.empty")))))
(DTypeSig false "namesNone" (TyFun (TyCon "LeftIndices") (TyCon "Bool")))
(DFunDef false "namesNone" ((PVar "left")) (EBinOp "&&" (EApp (EVar "IdMap.isEmpty") (EFieldAccess (EVar "left") "liRows")) (EApp (EVar "IdMap.isEmpty") (EFieldAccess (EVar "left") "liAuths"))))
(DTypeSig true "ownIndices" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "LeftIndices")))))
(DFunDef false "ownIndices" ((PVar "mctx") (PVar "outer") (PVar "args")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "effectCells") (EVar "t")) (EVar "acc")))) (EVar "Map.empty")) (EVar "args"))) (DoLet false false (PVar "auths") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EVar "acc")))) (EVar "Map.empty")) (EVar "args"))) (DoLet false true (PVar "owned") (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EApp (EVar "ownsLevel") (EVar "outer")) (EApp (EVar "effvarLevel") (EVar "cell"))) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidEffvarsRef") "value")))))) (DoExpr (ERecordCreate "LeftIndices" ((fa "liRows" (EApp (EApp (EVar "filter") (EVar "owned")) (EVar "rows"))) (fa "liAuths" (EApp (EApp (EVar "filter") (EApp (EApp (EVar "ownsAuthority") (EVar "mctx")) (EVar "outer"))) (EVar "auths"))))))))
(DTypeSig false "ownsAuthority" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")))))
(DFunDef false "ownsAuthority" ((PVar "mctx") (PVar "outer") (PVar "cell")) (EBinOp "&&" (EApp (EApp (EVar "ownsLevel") (EVar "outer")) (EApp (EVar "authvarLevel") (EVar "cell"))) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef") "value")))))
(DTypeSig false "ownsLevel" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "ownsLevel" ((PVar "outer") (PVar "level")) (EBinOp "&&" (EBinOp ">" (EVar "level") (EVar "outer")) (EApp (EVar "not") (EApp (EVar "isClosedLevel") (EVar "level")))))
(DTypeSig false "withRelatedAuths" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "LeftIndices") (TyCon "LeftIndices")))))
(DFunDef false "withRelatedAuths" ((PVar "mctx") (PVar "outer") (PVar "left")) (EIf (EApp (EVar "IdMap.isEmpty") (EFieldAccess (EVar "left") "liAuths")) (EVar "left") (EIf (EVar "otherwise") (ERecordUpdate (EVar "left") ((fa "liAuths" (EApp (EApp (EApp (EVar "EffectSolver.relatedAuths") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EFieldAccess (EVar "left") "liAuths")) (EApp (EApp (EVar "ownsAuthority") (EVar "mctx")) (EVar "outer")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "withoutDeclared" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "LeftIndices") (TyCon "LeftIndices")))))
(DFunDef false "withoutDeclared" ((PVar "mctx") (PVar "outer") (PVar "left")) (EIf (EApp (EVar "namesNone") (EVar "left")) (EVar "left") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "cells") (EFieldAccess (EVar "mctx") "mcCells")) (DoLet false true (PVar "rowDeclared") (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EApp (EVar "ownsLevel") (EVar "outer")) (EApp (EVar "effvarLevel") (EVar "cell"))) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EVar "cells") "rigidEffvarsRef") "value"))))) (DoLet false true (PVar "authDeclared") (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EApp (EVar "ownsLevel") (EVar "outer")) (EApp (EVar "authvarLevel") (EVar "cell"))) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EVar "cells") "rigidAuthvarsRef") "value"))))) (DoLet false false (PTuple (PVar "rows") (PVar "auths")) (EApp (EApp (EApp (EVar "EffectSolver.aboveDeclared") (EFieldAccess (EVar "cells") "effectSummaries")) (EVar "rowDeclared")) (EVar "authDeclared"))) (DoExpr (ERecordCreate "LeftIndices" ((fa "liRows" (EApp (EApp (EVar "IdMap.difference") (EFieldAccess (EVar "left") "liRows")) (EVar "rows"))) (fa "liAuths" (EApp (EApp (EVar "IdMap.difference") (EFieldAccess (EVar "left") "liAuths")) (EVar "auths"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "lowerIndices" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "LeftIndices") (TyCon "LeftIndices")))))
(DFunDef false "lowerIndices" ((PVar "mctx") (PVar "outer") (PVar "left")) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "cell")) (EApp (EApp (EApp (EVar "lowerRowLevels") (EVar "mctx")) (EVar "outer")) (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "cell")))))) (EApp (EVar "IdMap.values") (EFieldAccess (EVar "left") "liRows")))) (DoExpr (EApp (EApp (EVar "each") (EBinOp "<<" (EApp (EApp (EVar "lowerAuthLevels") (EVar "mctx")) (EVar "outer")) (EVar "AVar"))) (EApp (EVar "IdMap.values") (EFieldAccess (EVar "left") "liAuths")))) (DoExpr (EApp (EApp (EVar "EffectSolver.leaveChoices") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EFieldAccess (EVar "left") "liRows"))) (DoExpr (EVar "left"))))
(DTypeSig true "leavingIndices" (TyFun (TyCon "LeftIndices") (TyFun (TyCon "ScopeRoles") (TyCon "ScopeRoles"))))
(DFunDef false "leavingIndices" ((PVar "left") (PVar "roles")) (EBlock (DoLet false true (PVar "ids") (ELam ((PVar "cells")) (EApp (EApp (EVar "map") (ELam (PWild) (ELit LUnit))) (EVar "cells")))) (DoExpr (ERecordUpdate (EVar "roles") ((fa "rlOutward" (EApp (EApp (EVar "IdMap.union") (EApp (EVar "ids") (EFieldAccess (EVar "left") "liAuths"))) (EFieldAccess (EVar "roles") "rlOutward"))) (fa "rlOutwardRows" (EApp (EApp (EVar "IdMap.union") (EApp (EVar "ids") (EFieldAccess (EVar "left") "liRows"))) (EFieldAccess (EVar "roles") "rlOutwardRows"))))))))
(DTypeSig true "finishEffectSummaryScopeKeeping" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "GroupCtx")) (TyFun (TyCon "ScopeRoles") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "AuthResidual")))))))))
(DFunDef false "finishEffectSummaryScopeKeeping" ((PVar "mctx") (PVar "group") (PVar "roles") (PVar "retained") (PVar "borrowed")) (EBlock (DoExpr (EApp (EApp (EVar "settleOpenScopeQualifiers") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "outcome") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "EffectSolver.closeSummaryScope") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidEffvarsRef") "value")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef") "value")) (EVar "roles")) (EVar "retained")) (EVar "borrowed")) (EApp (EVar "summaryEscape") (EFieldAccess (EVar "mctx") "mcGraph"))) (EApp (EVar "joinCellOf") (EFieldAccess (EVar "mctx") "mcGraph"))) (EApp (EVar "freshEffvarAt") (EFieldAccess (EVar "mctx") "mcGraph"))) (EApp (EVar "widenOpenedFor") (EVar "mctx")))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "noteWholeLabel") (EVar "mctx"))) (EFieldAccess (EVar "outcome") "esoWidened"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "noteUnheld") (EVar "mctx"))) (EFieldAccess (EVar "outcome") "esoUnheld"))) (DoExpr (EApp (EApp (EVar "settleWholeLabelReads") (EVar "mctx")) (ELam ((PVar "fn")) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "fn")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigTyMapRef") "value")) (EBinOp "&&" (EApp (EVar "isNone") (EVar "group")) (EBinOp "/=" (EVar "fn") (ELit (LString "")))))))) (DoExpr (EApp (EApp (EApp (EVar "reportEffectSummaryFailures") (EVar "mctx")) (EVar "group")) (EFieldAccess (EVar "outcome") "esoFailures"))) (DoExpr (EApp (EApp (EVar "finishFileValueScope") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EVar "dropOpenSites") (EVar "mctx"))) (DoExpr (EApp (EApp (EApp (EVar "foldRight") (ELam ((PTuple (PVar "members") (PVar "w")) (PVar "acc")) (EBlock (DoLet false false (PVar "residual") (ERecordCreate "AuthResidual" ((fa "arLower" (EFieldAccess (EVar "w") "awLower")) (fa "arUpper" (EFieldAccess (EVar "w") "awUpper")) (fa "arExact" (EFieldAccess (EVar "w") "awExact"))))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "index")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "index")) (EBinOp "::" (EVar "residual") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "index")) (EVar "m"))))) (EVar "m")))) (EVar "acc")) (EVar "members")))))) (EVar "Map.empty")) (EFieldAccess (EVar "outcome") "esoResiduals")))))
(DTypeSig false "noteWholeLabel" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "AuthWanted") (TyCon "ObligationSite")) (TyCon "Unit"))))
(DFunDef false "noteWholeLabel" ((PVar "mctx") (PVar "w")) (EMatch (EFieldAccess (EVar "w") "awUpper") (arm (PCon "AVar" (PVar "cell")) () (EApp (EApp (EApp (EApp (EApp (EVar "keepWholeLabelRead") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "w") "awContext") "osFn")) (EApp (EApp (EVar "orElseLoc") (EFieldAccess (EFieldAccess (EVar "w") "awContext") "osLoc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EVar "cell")) (EFieldAccess (EVar "w") "awLower"))) (arm PWild () (ELit LUnit))))
(DTypeSig false "noteUnheld" (TyFun (TyCon "ModuleCtx") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "AuthWanted") (TyCon "ObligationSite"))) (TyCon "Unit"))))
(DFunDef false "noteUnheld" ((PVar "mctx") (PTuple (PVar "domain") (PVar "w"))) (EMatch (EFieldAccess (EVar "w") "awUpper") (arm (PCon "AVar" (PVar "cell")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keepUnheldRead") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "w") "awContext") "osFn")) (EApp (EApp (EVar "orElseLoc") (EFieldAccess (EFieldAccess (EVar "w") "awContext") "osLoc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EVar "cell")) (EFieldAccess (EVar "w") "awLower")) (EVar "domain"))) (arm PWild () (ELit LUnit))))
(DTypeSig false "wholeLabelNote" (TyFun (TyCon "WholeLabelRead") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "wholeLabelNote" ((PVar "read")) (EMatch (EFieldAccess (EVar "read") "wrWhy") (arm (PCon "Some" (PVar "why")) () (ETuple (EApp (EApp (EVar "authorityUnheldMsg") (EFieldAccess (EVar "read") "wrFn")) (EVar "why")) (EApp (EVar "authorityUnheldHelp") (EVar "why")))) (arm (PCon "None") () (ETuple (EApp (EApp (EVar "authorityWholeLabelMsg") (EFieldAccess (EVar "read") "wrFn")) (EFieldAccess (EVar "read") "wrOrder")) (EApp (EVar "authorityWholeLabelHelp") (EFieldAccess (EVar "read") "wrOrder"))))))
(DTypeSig false "settleWholeLabelReads" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyCon "Unit"))))
(DFunDef false "settleWholeLabelReads" ((PVar "mctx") (PVar "declared")) (EBlock (DoLet false false (PTuple (PVar "open") (PVar "reads")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "wholeLabelReads") "value")) (DoLet false true (PVar "stateOf") (ELam ((PVar "key")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "reads")) (arm (PCon "Some" (PVar "read")) () (EApp (EVar "readConfirmed") (EVar "read"))) (arm (PCon "None") () (EApp (EVar "Some") (EVar "False")))))) (DoLet false true (PVar "settle") (ELam ((PVar "acc")) (ELam ((PVar "key")) (EMatch (ETuple (EApp (EVar "stateOf") (EVar "key")) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "acc"))) (arm (PTuple (PCon "Some" (PCon "True")) (PCon "Some" (PVar "read"))) () (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ERecordUpdate (EVar "read") ((fa "wrDeclared" (EApp (EVar "Some") (EApp (EVar "declared") (EFieldAccess (EVar "read") "wrFn")))) (fa "wrAwaited" (EVar "None"))))) (EVar "acc"))) (arm (PTuple (PCon "Some" (PCon "False")) PWild) () (EApp (EApp (EVar "omDelete") (EVar "key")) (EVar "acc"))) (arm PWild () (EVar "acc")))))) (DoLet false false (PVar "settled") (EApp (EApp (EApp (EVar "fold") (EVar "settle")) (EVar "reads")) (EVar "open"))) (DoLet false true (PVar "warn") (ELam ((PVar "key")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "settled")) (arm (PCon "Some" (PVar "read")) ((GBool (EBinOp "==" (EFieldAccess (EVar "read") "wrDeclared") (EApp (EVar "Some") (EVar "False"))))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchWarnings")) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "WAuthorityWholeLabel")) (ELit (LInt 2))) (EFieldAccess (EVar "read") "wrLoc")) (EApp (EVar "fst") (EApp (EVar "wholeLabelNote") (EVar "read")))) (EApp (EVar "Some") (EApp (EVar "snd") (EApp (EVar "wholeLabelNote") (EVar "read"))))) (EVar "None")) (EVar "TcAlone")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchWarnings") "value")))) (arm PWild () (ELit LUnit))))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "open")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "wholeLabelReads")) (ETuple (EApp (EApp (EVar "filter") (ELam ((PVar "key")) (EApp (EVar "isNone") (EApp (EVar "stateOf") (EVar "key"))))) (EVar "open")) (EVar "settled")))) (DoExpr (EApp (EApp (EVar "each") (EVar "warn")) (EApp (EVar "reverseL") (EApp (EApp (EVar "filter") (ELam ((PVar "key")) (EBinOp "==" (EApp (EVar "stateOf") (EVar "key")) (EApp (EVar "Some") (EVar "True"))))) (EVar "open")))))) (ELit LUnit)))))
(DTypeSig false "dropOpenSites" (TyFun (TyCon "ModuleCtx") (TyCon "Unit")))
(DFunDef false "dropOpenSites" ((PVar "mctx")) (EBlock (DoLet false false (PVar "solver") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (DoExpr (EIf (EApp (EVar "not") (EBinOp "||" (EApp (EVar "EffectSolver.hasSummaryScope") (EVar "solver")) (EApp (EVar "EffectSolver.owesRootRows") (EVar "solver")))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openRowSites")) (EListLit)) (ELit LUnit)))))
(DTypeSig true "scopeRolesOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "BindingRole") (TyCon "Mono"))) (TyCon "ScopeRoles")))
(DFunDef false "scopeRolesOf" ((PVar "members")) (ERecordCreate "ScopeRoles" ((fa "rlQuantified" (ELam (PWild) (EApp (EVar "quantifyingMembers") (EVar "members")))) (fa "rlOutward" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "role") (PVar "mono"))) (EMatch (EVar "role") (arm (PCon "RoleMonomorphic") () (EApp (EApp (EVar "authIdsIn") (EVar "mono")) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EVar "Map.empty")) (EVar "members"))) (fa "rlOutwardRows" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "role") (PVar "mono"))) (EMatch (EVar "role") (arm (PCon "RoleMonomorphic") () (EApp (EApp (EVar "effectRoots") (EVar "mono")) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EVar "Map.empty")) (EVar "members"))) (fa "rlTyped" (EApp (EVar "Some") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple PWild (PVar "mono"))) (EApp (EApp (EVar "authIdsIn") (EVar "mono")) (EVar "acc")))) (EVar "Map.empty")) (EVar "members")))) (fa "rlBindsMembers" (EVar "True")) (fa "rlMemberAuths" (ELam (PWild) (EApp (EApp (EVar "map") (ELam ((PTuple PWild (PVar "mono"))) (EApp (EApp (EVar "authIdsIn") (EVar "mono")) (EVar "Map.empty")))) (EVar "members")))) (fa "rlRigidAfter" (EVar "None")))))
(DTypeSig false "quantifyingMembers" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "BindingRole") (TyCon "Mono"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "quantifyingMembers" ((PVar "members")) (EBlock (DoLet false true (PVar "quantified") (ELam ((PTuple (PVar "role") (PVar "mono"))) (EMatch (EVar "role") (arm (PCon "RoleQuantifies") () (EApp (EVar "IdMap.keys") (EApp (EApp (EVar "qualifierAuthIds") (EVar "mono")) (EVar "Map.empty")))) (arm PWild () (EListLit))))) (DoExpr (EApp (EApp (EApp (EVar "foldRight") (ELam ((PTuple (PVar "index") (PVar "member")) (PVar "acc")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "id")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (EBinOp "::" (EVar "index") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "m"))))) (EVar "m")))) (EVar "acc")) (EApp (EVar "quantified") (EVar "member"))))) (EVar "Map.empty")) (EApp (EVar "indexed") (EVar "members"))))))
(DTypeSig true "finishValueEffectsKeeping" (TyFun (TyCon "DynCtx") (TyFun (TyFun (TyCon "Int") (TyCon "NumBoundaryDisposition")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Bool") (TyCon "Mono"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "AuthResidual")))))))
(DFunDef false "finishValueEffectsKeeping" ((PVar "dyn") (PVar "disposition") (PVar "generalizing")) (EBlock (DoLet false false (PVar "members") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "generalizes") (PVar "mono"))) (ETuple (EApp (EVar "localRole") (EVar "generalizes")) (EVar "mono")))) (EVar "generalizing"))) (DoLet false false (PVar "level") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "currentLevel") "value")) (DoExpr (EIf (EApp (EApp (EVar "anyList") (EVar "fst")) (EVar "generalizing")) (EApp (EApp (EVar "settlePendingJoins") (EVar "dyn")) (EVar "level")) (EApp (EApp (EVar "postponePendingJoins") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "level")))) (DoLet false false (PVar "monos") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "members"))) (DoLet false false (PVar "quantifying") (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "filterList") (EVar "fst")) (EVar "generalizing")))) (DoExpr (EApp (EApp (EApp (EVar "settleOpenLocal") (EVar "dyn")) (EVar "disposition")) (EVar "monos"))) (DoLet false false (PVar "left") (EApp (EApp (EApp (EVar "leaveGoalIndices") (EFieldAccess (EVar "dyn") "dcModule")) (ELam (PWild PWild (PVar "goals")) (EVar "goals"))) (EVar "quantifying"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "finishEffectSummaryScopeKeeping") (EFieldAccess (EVar "dyn") "dcModule")) (EFieldAccess (EVar "dyn") "dcGroup")) (EApp (EApp (EVar "leavingIndices") (EVar "left")) (EApp (EVar "scopeRolesOf") (EVar "members")))) (EBinOp "|>" (EBinOp "|>" (EVar "monos") (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "mono")) (EApp (EApp (EVar "effectRoots") (EVar "mono")) (EVar "acc")))) (EVar "Map.empty"))) (EApp (EApp (EVar "retainCarriedRows") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "quantifying")))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "mono")) (EApp (EApp (EApp (EVar "borrowedEffectCells") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "mono")) (EVar "acc")))) (EVar "Map.empty")) (EVar "monos"))))))
(DTypeSig false "settleOpenLocal" (TyFun (TyCon "DynCtx") (TyFun (TyFun (TyCon "Int") (TyCon "NumBoundaryDisposition")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))
(DFunDef false "settleOpenLocal" ((PVar "dyn") (PVar "disposition") (PVar "members")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "openEffectScopes") "value") (arm (PCons (PVar "scope") PWild) () (EBlock (DoExpr (EApp (EApp (EVar "exitLevel") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "settleLocalBoundary") (EVar "dyn")) (EVar "disposition")) (EVar "members")) (EFieldAccess (EVar "scope") "oesImplObls")) (EFieldAccess (EVar "scope") "oesObls"))) (DoExpr (EApp (EApp (EVar "enterLevel") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))))) (arm (PList) () (ELit LUnit))))
(DTypeSig false "localRole" (TyFun (TyCon "Bool") (TyCon "BindingRole")))
(DFunDef false "localRole" ((PCon "True")) (EVar "RoleQuantifies"))
(DFunDef false "localRole" ((PCon "False")) (EVar "RoleMonomorphic"))
(DTypeSig true "reportEffectSummaryFailures" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "GroupCtx")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "SummaryFailure") (TyCon "ObligationSite"))) (TyCon "Unit")))))
(DFunDef false "reportEffectSummaryFailures" ((PVar "outer") (PVar "group") (PVar "failures")) (EApp (EApp (EVar "each") (EApp (EApp (EVar "reportSummaryFailure") (EVar "outer")) (EVar "group"))) (EVar "failures")))
(DTypeSig true "closeModuleRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyCon "Unit")))))
(DFunDef false "closeModuleRows" ((PVar "mctx") (PVar "imported") (PVar "own")) (EBlock (DoExpr (EApp (EApp (EVar "settleWholeLabelReads") (EVar "mctx")) (ELam ((PVar "fn")) (EApp (EApp (EVar "omHasKey") (EVar "fn")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigTyMapRef") "value"))))) (DoLet false true (PVar "held") (ELam (PWild) (EApp (EVar "IdMap.unions") (EApp (EApp (EVar "map") (EBinOp ">>" (EVar "snd") (EVar "unquantifiedRowIds"))) (EBinOp "++" (EVar "own") (EVar "imported")))))) (DoLet false false (PVar "failures") (EApp (EApp (EApp (EApp (EApp (EVar "EffectSolver.closeRootRows") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EVar "held")) (EVar "atomAtTop")) (EApp (EVar "summaryEscape") (EFieldAccess (EVar "mctx") "mcGraph"))) (EApp (EVar "joinCellOf") (EFieldAccess (EVar "mctx") "mcGraph")))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "failures")) (EBlock (DoLet false false (PVar "sites") (EApp (EVar "openSitesByBinding") (EVar "mctx"))) (DoExpr (EApp (EApp (EApp (EVar "reportEffectSummaryFailures") (EVar "mctx")) (EVar "None")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "atOpenSite") (EVar "mctx")) (EVar "sites"))) (EVar "failures"))))) (ELit LUnit)))))
(DTypeSig false "atOpenSite" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "EffRow") (TyCon "Loc")))) (TyFun (TyApp (TyCon "SummaryFailure") (TyCon "ObligationSite")) (TyApp (TyCon "SummaryFailure") (TyCon "ObligationSite"))))))
(DFunDef false "atOpenSite" ((PVar "mctx") (PVar "sites") (PVar "failure")) (EMatch (EApp (EApp (EApp (EVar "openSiteOf") (EVar "mctx")) (EVar "sites")) (EVar "failure")) (arm (PCon "None") () (EVar "failure")) (arm (PVar "at") () (ERecordUpdate (EVar "failure") ((fa "esfContext" (ERecordUpdate (EFieldAccess (EVar "failure") "esfContext") ((fa "osLoc" (EVar "at"))))))))))
(DTypeSig false "reportSummaryFailure" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "GroupCtx")) (TyFun (TyApp (TyCon "SummaryFailure") (TyCon "ObligationSite")) (TyCon "Unit")))))
(DFunDef false "reportSummaryFailure" ((PVar "outer") (PVar "group") (PVar "failure")) (EBlock (DoLet false false (PVar "fn") (EFieldAccess (EFieldAccess (EVar "failure") "esfContext") "osFn")) (DoLet false false (PVar "mctx") (EApp (EApp (EVar "mctxAt") (EApp (EApp (EVar "orElseLoc") (EApp (EApp (EApp (EApp (EVar "effectSiteOf") (EVar "outer")) (EFieldAccess (EVar "failure") "esfContext")) (EFieldAccess (EVar "failure") "esfLabel")) (EApp (EVar "failureBound") (EVar "failure")))) (EFieldAccess (EFieldAccess (EVar "failure") "esfContext") "osLoc"))) (EVar "outer"))) (DoExpr (EMatch (EFieldAccess (EVar "failure") "esfAuthority") (arm (PCon "Some" (PTuple (PVar "lo") (PVar "hi"))) () (EIf (EBinOp "||" (EApp (EApp (EVar "mentionsEscaped") (EVar "mctx")) (EVar "lo")) (EApp (EApp (EVar "mentionsEscaped") (EVar "mctx")) (EVar "hi"))) (ELit LUnit) (EIf (EFieldAccess (EVar "failure") "esfExact") (EApp (EApp (EApp (EApp (EApp (EVar "reportIndexFailure") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "failure") "esfContext") "osCovering")) (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "lo")) (EVar "hi")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TAuthority")) (EFieldAccess (EVar "mctx") "mcLoc")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "authorityFailureMsg") (EVar "mctx")) (EVar "fn")) (EFieldAccess (EVar "failure") "esfLabel")) (EFieldAccess (EVar "failure") "esfResidualOf")) (EVar "lo")) (EVar "hi")) (EFieldAccess (EVar "failure") "esfWrittenUpper")))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rowFailureReportedRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "fn")) (ELit LUnit)) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rowFailureReportedRef") "value")))) (DoExpr (EApp (EApp (EApp (EVar "reportRowFailure") (EVar "mctx")) (EVar "group")) (EVar "failure")))))))))
(DTypeSig false "failureBound" (TyFun (TyApp (TyCon "SummaryFailure") (TyCon "ObligationSite")) (TyApp (TyCon "Option") (TyCon "Authority"))))
(DFunDef false "failureBound" ((PVar "failure")) (EMatch (EFieldAccess (EVar "failure") "esfAuthority") (arm (PCon "Some" (PTuple PWild (PVar "hi"))) () (EApp (EVar "Some") (EVar "hi"))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "failure") "esfLabel")) (ELam ((PVar "label")) (EApp (EApp (EVar "map") (EVar "atomAuth")) (EApp (EApp (EVar "findAtom") (EVar "label")) (EApp (EVar "fst") (EApp (EVar "rowFlat") (EFieldAccess (EVar "failure") "esfUpper"))))))))))
(DTypeSig false "signatureRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "GroupCtx")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "Option") (TyCon "String"))))))))))
(DFunDef false "signatureRow" ((PVar "mctx") (PVar "group") (PVar "fn") (PVar "escaping") (PVar "upper")) (EApp (EApp (EVar "$core.andThen") (EVar "group")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "fn")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigTyMapRef") "value"))) (ELam ((PVar "written")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupAssoc") (EVar "fn")) (EFieldAccess (EFieldAccess (EVar "ctx") "gcBodyRows") "value"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "spine") (PVar "body")) () (ELet false (PVar "declared") (EApp (EApp (EVar "declaredEffects") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "spine")) (ELet false (PVar "walked") (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "entry")) (EBinOp "==" (EFieldAccess (EVar "entry") "peMember") (EVar "fn")))) (EFieldAccess (EFieldAccess (EVar "ctx") "gcPendingEscapes") "value")) (arm (PCon "Some" (PVar "found")) () (EFieldAccess (EVar "found") "peExtras")) (arm (PCon "None") () (EListLit))) (ELet false (PVar "solved") (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EVar "effrowLabels") (EVar "body"))) (EVar "declared")) (ELet false (PVar "extras") (EBinOp "++" (EVar "walked") (EVar "solved")) (ELet false (PVar "unread") (EApp (EApp (EVar "lessDeferred") (EApp (EApp (EVar "deferredOf") (EVar "ctx")) (EVar "fn"))) (EVar "escaping")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "unread")) (EVar "extras"))) (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "upper")) (EVar "declared")))) (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "declared")) (EVar "upper")))) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "declared")) (EApp (EVar "not") (EApp (EApp (EVar "writesEffects") (EVar "mctx")) (EVar "written"))))) (EApp (EVar "Some") (ETuple (EVar "declared") (EApp (EApp (EVar "passedRow") (EVar "mctx")) (EVar "spine")))) (EVar "None"))))))))))))))))
(DTypeSig false "passedRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "passedRow" ((PVar "mctx") (PVar "spine")) (EMatch (ETuple (EApp (EVar "declaredEffectTail") (EVar "spine")) (EApp (EVar "dedup") (EApp (EApp (EVar "declaredArgEffNames") (EVar "mctx")) (EVar "spine")))) (arm (PTuple (PList) (PList (PVar "name"))) () (EApp (EVar "Some") (EVar "name"))) (arm PWild () (EVar "None"))))
(DTypeSig false "deferredOf" (TyFun (TyCon "GroupCtx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))))
(DFunDef false "deferredOf" ((PVar "ctx") (PVar "fn")) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EApp (EApp (EVar "filterList") (ELam ((PVar "entry")) (EBinOp "==" (EApp (EVar "fst") (EVar "entry")) (EVar "fn")))) (EFieldAccess (EFieldAccess (EVar "ctx") "gcDeferredEscapes") "value"))))
(DTypeSig false "lessDeferred" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom")))))
(DFunDef false "lessDeferred" ((PList) (PVar "escaping")) (EVar "escaping"))
(DFunDef false "lessDeferred" ((PVar "deferred") (PVar "escaping")) (EApp (EApp (EVar "filterList") (ELam ((PVar "atom")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "seen")) (EBinOp "==" (EApp (EVar "atomKey") (EVar "seen")) (EApp (EVar "atomKey") (EVar "atom"))))) (EVar "deferred"))))) (EVar "escaping")))
(DTypeSig false "reportRowLeak" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "GroupCtx")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "Unit")))))))
(DFunDef false "reportRowLeak" ((PVar "mctx") (PVar "group") (PVar "fn") (PVar "escaping") (PVar "upper")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "signatureRow") (EVar "mctx")) (EVar "group")) (EVar "fn")) (EVar "escaping")) (EVar "upper")) (arm (PCon "Some" (PTuple (PVar "declared") (PVar "passed"))) () (EBlock (DoLet false false (PVar "here") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (DoLet false false (PVar "help") (EApp (EApp (EApp (EApp (EApp (EVar "signatureRowHelp") (EVar "here")) (EVar "fn")) (EVar "declared")) (EVar "escaping")) (EVar "passed"))) (DoLet false false (PVar "cause") (EApp (EApp (EApp (EVar "wholeLabelCause") (EVar "mctx")) (EVar "fn")) (EVar "escaping"))) (DoLet false false (PVar "leak") (EApp (EApp (EApp (EVar "effectLeakMsg") (EVar "mctx")) (EVar "upper")) (EVar "escaping"))) (DoLet false false (PVar "both") (EIf (EBinOp "==" (EVar "cause") (ELit (LString ""))) (EVar "help") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "help"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "cause"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelp") (EVar "mctx")) (EVar "TEffectLeak")) (EVar "leak")) (EVar "both"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "effectLeakIn") (EVar "mctx")) (EVar "fn")) (EVar "escaping")) (EVar "upper")))))
(DTypeSig false "reportRowFailure" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "GroupCtx")) (TyFun (TyApp (TyCon "SummaryFailure") (TyCon "ObligationSite")) (TyCon "Unit")))))
(DFunDef false "reportRowFailure" ((PVar "mctx") (PVar "group") (PVar "failure")) (EBlock (DoLet false false (PTuple (PVar "upper") (PVar "upperCells")) (EApp (EVar "rowFlat") (EFieldAccess (EVar "failure") "esfUpper"))) (DoLet false false (PVar "escaping") (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EVar "fst") (EApp (EVar "rowFlat") (EFieldAccess (EVar "failure") "esfLower")))) (EVar "upper"))) (DoLet false false (PVar "names") (EApp (EApp (EVar "declaredRowNames") (EVar "group")) (EFieldAccess (EFieldAccess (EVar "failure") "esfContext") "osFn"))) (DoExpr (EIf (EFieldAccess (EVar "failure") "esfExact") (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "ppEachShared") (EApp (EVar "Ref") (EVar "names"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EListLit (EApp (EVar "TEff") (EFieldAccess (EVar "failure") "esfLower")) (EApp (EVar "TEff") (EFieldAccess (EVar "failure") "esfUpper"))))) (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TEffectIndexMismatch")) (EBinOp "++" (EBinOp "++" (ELit (LString "effect index mismatch: ")) (EApp (EApp (EVar "joinWith") (ELit (LString " vs "))) (EVar "rows"))) (ELit (LString "; an effect row in a type argument is invariant, so write the same row on both sides")))))) (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "escaping")) (EApp (EVar "isEmptyL") (EVar "upperCells"))) (EApp (EApp (EApp (EApp (EApp (EVar "reportRowLeak") (EVar "mctx")) (EVar "group")) (EFieldAccess (EFieldAccess (EVar "failure") "esfContext") "osFn")) (EVar "escaping")) (EVar "upper")) (EBlock (DoLet false false (PVar "fn") (EFieldAccess (EFieldAccess (EVar "failure") "esfContext") "osFn")) (DoLet false false (PVar "storesFunction") (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "escaping")) (EApp (EVar "isEmptyL") (EVar "upper"))) (EApp (EVar "isEmptyL") (EVar "upperCells")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelp") (EVar "mctx")) (EVar "TEffectLaunder")) (EApp (EApp (EApp (EVar "effectInclusionMsg") (EVar "fn")) (EVar "escaping")) (EApp (EApp (EApp (EVar "ppEachShared") (EApp (EVar "Ref") (EVar "names"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EListLit (EApp (EVar "TEff") (EFieldAccess (EVar "failure") "esfLower")) (EApp (EVar "TEff") (EFieldAccess (EVar "failure") "esfUpper")))))) (EIf (EVar "storesFunction") (EApp (EVar "storedFunctionHelp") (EVar "fn")) (ELit (LString ""))))))))) (DoExpr (ELit LUnit))))
(DTypeSig false "declaredRowNames" (TyFun (TyApp (TyCon "Option") (TyCon "GroupCtx")) (TyFun (TyCon "String") (TyCon "TypeNames"))))
(DFunDef false "declaredRowNames" ((PVar "group") (PVar "fn")) (EBlock (DoLet false false (PVar "declared") (EApp (EApp (EVar "$core.andThen") (EVar "group")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "lookupAssoc") (EVar "fn")) (EFieldAccess (EVar "ctx") "gcDeclared"))))) (DoExpr (EApp (EVar "typeNamesOf") (EApp (EApp (EVar "filterMap") (EVar "declaredRowName")) (EApp (EApp (EVar "optionOr") (EListLit)) (EVar "declared")))))))
(DTypeSig false "declaredRowName" (TyFun (TyTuple (TyCon "String") (TyCon "Mono")) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String")))))
(DFunDef false "declaredRowName" ((PTuple (PVar "name") (PCon "TEff" (PVar "row")))) (EMatch (EApp (EVar "rowFlat") (EVar "row")) (arm (PTuple (PList) (PList (PVar "cell"))) () (EApp (EVar "Some") (ETuple (EApp (EVar "effvarNameKey") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "name")))) (arm PWild () (EVar "None"))))
(DFunDef false "declaredRowName" (PWild) (EVar "None"))
(DTypeSig true "borrowedEffectCells" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar")))))))
(DFunDef false "borrowedEffectCells" ((PVar "mctx") (PVar "mono") (PVar "cells")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "input")) (EApp (EApp (EVar "effectCells") (EVar "input")) (EVar "acc")))) (EVar "cells")) (EApp (EApp (EVar "producedInputTypes") (EApp (EVar "producedSlotCovariants") (EVar "mctx"))) (EVar "mono"))))
(DData Abstract "EffectContract" () ((variant "EffectContract" (ConNamed (field "ecRigidRows" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "ecRigidAuths" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "ecForce" (TyCon "EffRow")) (field "ecValue" (TyCon "Mono"))))) ())
(DTypeSig true "beginEffectContract" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "Mono") (TyCon "EffectContract")))))
(DFunDef false "beginEffectContract" ((PVar "mctx") (PVar "force") (PVar "value")) (EBlock (DoLet false false (PVar "saved") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidEffvarsRef") "value")) (DoLet false false (PVar "savedAuths") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef") "value")) (DoExpr (EApp (EApp (EVar "beginEffectSummaryScope") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidEffvarsRef")) (EApp (EApp (EVar "effectRoots") (EVar "value")) (EApp (EApp (EVar "effectRowRoots") (EVar "force")) (EVar "saved"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef")) (EApp (EApp (EVar "authRoots") (EVar "value")) (EApp (EApp (EVar "authRowRoots") (EVar "force")) (EVar "savedAuths"))))) (DoExpr (ERecordCreate "EffectContract" ((fa "ecRigidRows" (EVar "saved")) (fa "ecRigidAuths" (EVar "savedAuths")) (fa "ecForce" (EVar "force")) (fa "ecValue" (EVar "value")))))))
(DTypeSig true "finishEffectContract" (TyFun (TyCon "DynCtx") (TyFun (TyCon "EffectContract") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))
(DFunDef false "finishEffectContract" ((PVar "dyn") (PVar "contract") (PVar "heads")) (EBlock (DoExpr (EApp (EApp (EVar "resolvePendingJoins") (EVar "dyn")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "currentLevel") "value"))) (DoLet false false (PVar "left") (EApp (EApp (EApp (EVar "leaveGoalIndices") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "goalsReachingOut") (EVar "heads"))) (EListLit))) (DoLet false false PWild (EApp (EApp (EApp (EApp (EApp (EVar "finishEffectSummaryScopeKeeping") (EFieldAccess (EVar "dyn") "dcModule")) (EFieldAccess (EVar "dyn") "dcGroup")) (EApp (EApp (EVar "leavingIndices") (EVar "left")) (ERecordUpdate (EApp (EVar "valueScopeRoles") (EApp (EApp (EVar "authIdsIn") (EFieldAccess (EVar "contract") "ecValue")) (EApp (EApp (EVar "authIdsIn") (EApp (EVar "TEff") (EFieldAccess (EVar "contract") "ecForce"))) (EVar "Map.empty")))) ((fa "rlRigidAfter" (EApp (EVar "Some") (EFieldAccess (EVar "contract") "ecRigidAuths"))))))) (EVar "Map.empty")) (EVar "Map.empty"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "rigidEffvarsRef")) (EFieldAccess (EVar "contract") "ecRigidRows"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "rigidAuthvarsRef")) (EFieldAccess (EVar "contract") "ecRigidAuths")))))
(DTypeSig true "checkUndeterminedRetEffVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "checkUndeterminedRetEffVars" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "checkUndeterminedRetEffVars" ((PVar "mctx") (PCons (PVar "d") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "checkUndeterminedRetEffVarsDecl") (EVar "mctx")) (EVar "d"))) (DoExpr (EApp (EApp (EVar "checkUndeterminedRetEffVars") (EVar "mctx")) (EVar "rest")))))
(DTypeSig false "checkUndeterminedRetEffVarsDecl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Decl") (TyCon "Unit"))))
(DFunDef false "checkUndeterminedRetEffVarsDecl" ((PVar "mctx") (PRec "DInterface" ((rf "name" None) (rf "typarams" None) (rf "typaramKinds" None) (rf "methods" None)) true)) (EApp (EApp (EApp (EApp (EVar "checkIfaceMethodEffs") (EVar "mctx")) (EVar "name")) (EApp (EApp (EApp (EVar "declGradedScope") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "typarams")) (EVar "typaramKinds"))) (EVar "methods")))
(DFunDef false "checkUndeterminedRetEffVarsDecl" ((PVar "mctx") (PCon "DTypeSig" PWild (PVar "n") (PVar "t") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkArgEffVarCoverage") (EVar "mctx")) (EVar "None")) (EListLit)) (EVar "n")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLoc") (EVar "t"))) (EApp (EVar "Some") (EVar "site")))) (EVar "t")))
(DFunDef false "checkUndeterminedRetEffVarsDecl" ((PVar "mctx") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "checkUndeterminedRetEffVarsDecl") (EVar "mctx")) (EVar "d")))
(DFunDef false "checkUndeterminedRetEffVarsDecl" ((PVar "_mctx") PWild) (ELit LUnit))
(DTypeSig false "checkIfaceMethodEffs" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyCon "Unit"))))))
(DFunDef false "checkIfaceMethodEffs" ((PVar "mctx") (PVar "iface") (PVar "scope") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "IfaceMethod" (PVar "mname") (PVar "mty") PWild (PVar "nameLoc")) (PVar "rest"))) (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLoc") (EVar "mty"))) (EVar "nameLoc"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "undeterminedRetEffVars") (EVar "mctx")) (EVar "scope")) (EVar "mty")) (arm (PList) () (ELit LUnit)) (arm (PVar "bad") () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TEffectUndetermined")) (EVar "at")) (EApp (EApp (EApp (EVar "effectUndeterminedMsg") (EVar "iface")) (EVar "mname")) (EVar "bad")))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkArgEffVarCoverage") (EVar "mctx")) (EApp (EVar "Some") (EVar "iface"))) (EVar "scope")) (EVar "mname")) (EVar "at")) (EVar "mty"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "checkArgEffVarCoverage" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Ty") (TyCon "Unit"))))))))
(DFunDef false "checkArgEffVarCoverage" ((PVar "mctx") (PVar "iface") (PVar "scope") (PVar "mname") (PVar "at") (PVar "mty")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkArgEffVars") (EVar "mctx")) (EVar "iface")) (EVar "mname")) (EVar "at")) (EApp (EApp (EApp (EVar "methodEffArgOccs") (EVar "mctx")) (EVar "scope")) (EVar "mty"))) (EApp (EApp (EApp (EVar "methodEffRetOccs") (EVar "mctx")) (EVar "scope")) (EVar "mty"))) (EApp (EVar "dedup") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EApp (EVar "methodEffArgOccs") (EVar "mctx")) (EVar "scope")) (EVar "mty"))))))
(DTypeSig false "checkArgEffVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))))))))
(DFunDef false "checkArgEffVars" ((PVar "mctx") (PVar "iface") (PVar "mname") (PVar "at") (PVar "argOccs") (PVar "retOccs") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "v") (PVar "rest"))) (EBlock (DoLet false false (PVar "vrets") (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EBinOp "==" (EApp (EVar "fst") (EVar "o")) (EVar "v")))) (EVar "retOccs"))) (DoLet false false (PVar "vatoms") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EBinOp "==" (EApp (EVar "fst") (EVar "o")) (EVar "v")))) (EVar "argOccs")))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "vrets")) (EMatch (EVar "iface") (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TEffectArgUncovered")) (EVar "at")) (EApp (EApp (EApp (EVar "argOnlyEffVarMsg") (EVar "i")) (EVar "mname")) (EVar "v")))) (arm (PCon "None") () (ELit LUnit))) (EMatch (EApp (EApp (EApp (EVar "retOccsEscape") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "vatoms")) (EVar "vrets")) (arm (PList) () (ELit LUnit)) (arm (PVar "esc") () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TEffectArgUncovered")) (EVar "at")) (EApp (EApp (EApp (EApp (EVar "argAtomsMsgFor") (EVar "iface")) (EVar "mname")) (EVar "v")) (EVar "esc"))))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "retOccsEscape" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))) (TyApp (TyCon "List") (TyCon "Atom"))))))
(DFunDef false "retOccsEscape" ((PVar "gctx") (PVar "vatoms") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PTuple PWild (PVar "declAtoms")) (PVar "rest"))) (EIf (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EVar "atomsEscape") (EVar "gctx")) (EVar "vatoms")) (EVar "declAtoms"))) (EApp (EApp (EApp (EVar "atomsEscape") (EVar "gctx")) (EVar "vatoms")) (EVar "declAtoms")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "methodEffArgOccs" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom"))))))))
(DFunDef false "methodEffArgOccs" ((PVar "mctx") (PVar "scope") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "go") (EVar "t"))) (clause ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "go") (EVar "t"))) (clause ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "argPerformableOccs") (EVar "mctx")) (EVar "scope")) (EVar "True")) (EVar "a")) (EApp (EVar "go") (EVar "b")))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "occsOfTails" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom"))))))))
(DFunDef false "occsOfTails" ((PVar "gctx") (PVar "tails") (PVar "labels")) (EBlock (DoLet false false (PVar "atoms") (EApp (EApp (EVar "atomsOfWritten") (EVar "gctx")) (EVar "labels"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EVar "atoms")))) (EVar "tails")))))
(DTypeSig false "argPerformableOccs" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Bool") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))))))))
(DFunDef false "argPerformableOccs" ((PVar "mctx") (PVar "scope") (PVar "perf0") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PVar "perf") (PCon "TyEffect" (PVar "labels") (PVar "tails") (PVar "t"))) (EBinOp "++" (EIf (EVar "perf") (EApp (EApp (EApp (EVar "occsOfTails") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "tails")) (EVar "labels")) (EListLit)) (EApp (EApp (EVar "go") (EVar "perf")) (EVar "t")))) (clause ((PVar "perf") (PCon "TyRow" (PVar "labels") (PVar "tails") PWild)) (EIf (EVar "perf") (EApp (EApp (EApp (EVar "occsOfTails") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "tails")) (EVar "labels")) (EListLit))) (clause ((PVar "perf") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "go") (EApp (EVar "not") (EVar "perf"))) (EVar "a")) (EApp (EApp (EVar "go") (EVar "perf")) (EVar "b")))) (clause ((PVar "perf") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "argPerformableOccs") (EVar "mctx")) (EVar "scope")) (EVar "perf"))) (EVar "ts"))) (clause ((PVar "perf") (PCon "TyApp" (PVar "a") (PVar "b"))) (EMatch (EApp (EVar "tyAppSpine") (EApp (EApp (EVar "TyApp") (EVar "a")) (EVar "b"))) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "krowSlotOccs") (EVar "mctx")) (EVar "scope")) (EVar "perf")) (EVar "o")) (EVar "n")) (EVar "args"))) (arm (PTuple (PCon "TyVar" (PVar "h")) (PVar "args")) () (EApp (EApp (EApp (EApp (EApp (EVar "krowSlotVarOccs") (EVar "mctx")) (EVar "scope")) (EVar "perf")) (EVar "h")) (EVar "args"))) (arm PWild () (EBinOp "++" (EApp (EApp (EVar "go") (EVar "perf")) (EVar "a")) (EApp (EApp (EVar "go") (EVar "perf")) (EVar "b")))))) (clause ((PVar "perf") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "go") (EVar "perf")) (EVar "t"))) (clause ((PVar "perf") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EVar "go") (EVar "perf")) (EVar "t"))) (clause ((PVar "perf") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EVar "go") (EVar "perf")) (EVar "t"))) (clause (PWild (POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyAuth" PWild PWild))) (EListLit)))) (EApp (EApp (EVar "go") (EVar "perf0")) (EVar "x0"))))
(DTypeSig false "krowSlotOccs" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Bool") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))))))))))
(DFunDef false "krowSlotOccs" ((PVar "mctx") (PVar "scope") (PVar "perf") (PVar "o") (PVar "n") (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "appliedKinds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (EVar "args")) (arm (PCon "Some" (PVar "kinds")) () (EBinOp "++" (EIf (EVar "perf") (EApp (EApp (EApp (EApp (EVar "krowArgVarAtoms") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "kinds")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "paramRowAtomsOf") (EVar "mctx")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))))) (EVar "args")) (EListLit)) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "argPerformableOccs") (EVar "mctx")) (EVar "scope")) (EVar "perf"))) (EVar "args")))) (arm PWild () (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "argPerformableOccs") (EVar "mctx")) (EVar "scope")) (EVar "perf"))) (EVar "args")))))
(DTypeSig false "krowSlotVarOccs" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom"))))))))))
(DFunDef false "krowSlotVarOccs" ((PVar "mctx") (PVar "scope") (PVar "perf") (PVar "h") (PVar "args")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "h")) (EVar "scope")) (arm (PCon "Some" (PVar "kinds")) ((GBool (EBinOp "<=" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EVar "kinds"))))) (EBinOp "++" (EIf (EVar "perf") (EApp (EApp (EApp (EApp (EVar "krowArgVarAtoms") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "kinds")) (EListLit)) (EVar "args")) (EListLit)) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "argPerformableOccs") (EVar "mctx")) (EVar "scope")) (EVar "perf"))) (EVar "args")))) (arm PWild () (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "argPerformableOccs") (EVar "mctx")) (EVar "scope")) (EVar "perf"))) (EVar "args")))))
(DTypeSig false "methodEffRetOccs" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom"))))))))
(DFunDef false "methodEffRetOccs" ((PVar "mctx") (PVar "scope") (PVar "t0")) (ELetGroup ((lgb "go" (clause ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "go") (EVar "t"))) (clause ((PCon "TyEffect" (PVar "labels") (PVar "tails") (PVar "t"))) (EBinOp "++" (EApp (EApp (EApp (EVar "occsOfTails") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "tails")) (EVar "labels")) (EApp (EVar "go") (EVar "t")))) (clause ((PCon "TyFun" PWild (PVar "b"))) (EApp (EVar "go") (EVar "b"))) (clause ((PVar "t")) (EBlock (DoLet false false (PVar "occs") (EApp (EApp (EVar "effVarOccAtoms") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "t"))) (DoExpr (EBinOp "++" (EVar "occs") (EApp (EApp (EVar "filterList") (ELam ((PVar "o2")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "o")) (EBinOp "==" (EApp (EVar "fst") (EVar "o")) (EApp (EVar "fst") (EVar "o2"))))) (EVar "occs"))))) (EApp (EApp (EApp (EVar "rowArgAtomsIn") (EVar "mctx")) (EVar "scope")) (EVar "t"))))))))) (EApp (EVar "go") (EVar "t0"))))
(DTypeSig false "undeterminedRetEffVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "undeterminedRetEffVars" ((PVar "mctx") (PVar "scope") (PVar "sig")) (EBlock (DoLet false false (PVar "args") (EApp (EVar "methodArgs") (EVar "sig"))) (DoLet false false (PVar "argCarried") (EApp (EVar "dedup") (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "effTailNames")) (EVar "args")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "rowArgNamesIn") (EVar "mctx")) (EVar "scope"))) (EVar "args"))))) (DoLet false false (PVar "retTail") (EApp (EVar "dedup") (EApp (EVar "effTailNames") (EApp (EVar "methodRet") (EVar "sig"))))) (DoExpr (EApp (EApp (EVar "removeAllS") (EVar "argCarried")) (EVar "retTail")))))
(DTypeSig false "methodRet" (TyFun (TyCon "Ty") (TyCon "Ty")))
(DFunDef false "methodRet" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "methodRet") (EVar "t")))
(DFunDef false "methodRet" ((PCon "TyFun" PWild (PVar "b"))) (EApp (EVar "methodRet") (EVar "b")))
(DFunDef false "methodRet" ((PVar "t")) (EVar "t"))
(DTypeSig false "bodySpine" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Ty") (TyCon "Ty")))))
(DFunDef false "bodySpine" ((PVar "mctx") (PVar "arity") (PVar "ty")) (EMatch (EApp (EApp (EVar "expandAliasHeadTy") (EVar "mctx")) (EVar "ty")) (arm (PCon "TyConstrained" (PVar "cs") (PVar "t")) () (EApp (EApp (EVar "TyConstrained") (EVar "cs")) (EApp (EApp (EApp (EVar "bodySpine") (EVar "mctx")) (EVar "arity")) (EVar "t")))) (arm (PCon "TyFun" (PVar "a") (PVar "ret")) ((GBool (EBinOp ">" (EVar "arity") (ELit (LInt 0))))) (EApp (EApp (EVar "TyFun") (EVar "a")) (EApp (EApp (EApp (EVar "bodySpine") (EVar "mctx")) (EBinOp "-" (EVar "arity") (ELit (LInt 1)))) (EVar "ret")))) (arm (PCon "TyEffect" PWild PWild (PVar "t")) ((GBool (EBinOp ">" (EVar "arity") (ELit (LInt 0))))) (EApp (EApp (EApp (EVar "bodySpine") (EVar "mctx")) (EVar "arity")) (EVar "t"))) (arm (PAs "row" (PCon "TyEffect" PWild PWild PWild)) () (EVar "row")) (arm (POr (PCon "TyFun" PWild PWild) (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyApp" PWild PWild) (PCon "TyTuple" PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyQual" PWild PWild PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild)) () (EApp (EVar "TyTuple") (EListLit)))))
(DTypeSig false "writesEffects" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Bool"))))
(DFunDef false "writesEffects" ((PVar "mctx") (PVar "ty")) (EMatch (EApp (EApp (EVar "expandAliasHeadTy") (EVar "mctx")) (EVar "ty")) (arm (PCon "TyConstrained" PWild (PVar "t")) () (EApp (EApp (EVar "writesEffects") (EVar "mctx")) (EVar "t"))) (arm (PCon "TyFun" PWild (PVar "ret")) () (EApp (EApp (EVar "writesEffects") (EVar "mctx")) (EVar "ret"))) (arm (PCon "TyEffect" (PVar "labels") PWild (PVar "t")) () (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "labels")) (EApp (EApp (EVar "writesEffects") (EVar "mctx")) (EVar "t")))) (arm (POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyApp" PWild PWild) (PCon "TyTuple" PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyQual" PWild PWild PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild)) () (EVar "False"))))
(DTypeSig false "declaredEffects" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Atom")))))
(DFunDef false "declaredEffects" ((PVar "gctx") (PCon "TyFun" PWild (PVar "ret"))) (EApp (EApp (EVar "declaredEffects") (EVar "gctx")) (EVar "ret")))
(DFunDef false "declaredEffects" ((PVar "gctx") (PCon "TyEffect" (PVar "effs") PWild PWild)) (EApp (EApp (EVar "atomsOfWritten") (EVar "gctx")) (EVar "effs")))
(DFunDef false "declaredEffects" ((PVar "gctx") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "declaredEffects") (EVar "gctx")) (EVar "t")))
(DFunDef false "declaredEffects" ((PVar "_gctx") PWild) (EListLit))
(DTypeSig false "declaredEffectTail" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declaredEffectTail" ((PCon "TyFun" PWild (PVar "ret"))) (EApp (EVar "declaredEffectTail") (EVar "ret")))
(DFunDef false "declaredEffectTail" ((PCon "TyEffect" PWild (PVar "tail") PWild)) (EVar "tail"))
(DFunDef false "declaredEffectTail" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "declaredEffectTail") (EVar "t")))
(DFunDef false "declaredEffectTail" (PWild) (EListLit))
(DTypeSig false "declaredArgEffNames" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "declaredArgEffNames" ((PVar "mctx") (PCon "TyFun" (PVar "a") (PVar "ret"))) (EBinOp "++" (EBinOp "++" (EApp (EVar "effTailNames") (EVar "a")) (EApp (EApp (EVar "rowArgNames") (EVar "mctx")) (EVar "a"))) (EApp (EApp (EVar "declaredArgEffNames") (EVar "mctx")) (EVar "ret"))))
(DFunDef false "declaredArgEffNames" ((PVar "mctx") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "declaredArgEffNames") (EVar "mctx")) (EVar "t")))
(DFunDef false "declaredArgEffNames" ((PVar "_mctx") PWild) (EListLit))
(DTypeSig false "declaredEffectsOpen" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Bool"))))
(DFunDef false "declaredEffectsOpen" ((PVar "mctx") (PVar "ty")) (EBlock (DoLet false false (PVar "argNames") (EApp (EApp (EVar "declaredArgEffNames") (EVar "mctx")) (EVar "ty"))) (DoExpr (EApp (EApp (EVar "anyList") (ELam ((PVar "v")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "v")) (EVar "argNames"))))) (EApp (EVar "declaredEffectTail") (EVar "ty"))))))
(DTypeSig false "mentionsEscaped" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "mentionsEscaped" ((PVar "mctx") (PVar "q")) (EApp (EApp (EVar "anyList") (ELam ((PVar "cell")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "escapedExistentialsRef") "value")))) (EApp (EVar "authVars") (EVar "q"))))
(DTypeSig true "registerLocalAbsIf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "ScopeId")) (TyFun (TyCon "Scheme") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (TyCon "Unit")))))))
(DFunDef false "registerLocalAbsIf" ((PVar "mctx") (PVar "name") (PVar "lscope") (PVar "sch") (PVar "slotsOver")) (EBlock (DoExpr (EApp (EApp (EVar "recordLocalQuantified") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "sch"))) (DoExpr (EMatch (EVar "lscope") (arm (PCon "Some" (PVar "scope")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "registerLocalGrants") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "name")) (EVar "sch"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "registerLocalAbs") (EVar "mctx")) (EVar "name")) (EVar "scope")) (EVar "sch")) (EVar "slotsOver"))))) (arm (PCon "None") () (ELit LUnit))))))
(DTypeSig false "recordLocalQuantified" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Scheme") (TyCon "Unit"))))
(DFunDef false "recordLocalQuantified" ((PVar "gctx") (PVar "sch")) (EMatch (EApp (EVar "schemeIds") (EVar "sch")) (arm (PList) () (ELit LUnit)) (arm (PVar "ids") () (EBlock (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "localAbs")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "lasQuantified")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "intToString")) (EVar "ids"))) (EFieldAccess (EFieldAccess (EVar "st") "lasQuantified") "value"))))))))
(DTypeSig true "notePerformSite" (TyFun (TyCon "TcEnv") (TyFun (TyCon "EffRow") (TyCon "Unit"))))
(DFunDef false "notePerformSite" ((PVar "env") (PVar "eff")) (EMatch (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcPerformSites") (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "sites")) () (EApp (EApp (EVar "$setRef") (EVar "sites")) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "cell")) (ETuple (EVar "cell") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcLoc")))) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EVar "eff")))) (EFieldAccess (EVar "sites") "value"))))))
(DTypeSig false "markBinders" (TyFun (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyCon "Unit"))))
(DFunDef false "markBinders" ((PVar "table") (PVar "cells")) (EApp (EApp (EVar "$setRef") (EVar "table")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "c")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "authvarId") (EVar "c"))) (ELit LUnit)) (EVar "m")))) (EFieldAccess (EVar "table") "value")) (EVar "cells"))))
(DTypeSig true "collectProducedSummary" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyCon "EffRow"))))
(DFunDef false "collectProducedSummary" ((PVar "mctx") (PVar "rows")) (EBlock (DoLet false false (PVar "summary") (EApp (EApp (EVar "freshEffectSummary") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "row")) (EApp (EApp (EApp (EVar "recordEffectBody") (EVar "mctx")) (EVar "summary")) (EVar "row")))) (EVar "rows"))) (DoExpr (EVar "summary"))))
(DTypeSig true "registerLocalGroupAbs" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "LetBind") (TyApp (TyCon "Option") (TyCon "ScopeId")))) (TyCon "Unit"))))))
(DFunDef false "registerLocalGroupAbs" ((PVar "genv") (PVar "oblN0") (PVar "callN0") (PVar "xs0")) (ELetGroup ((lgb "slotsOver" (clause () (EApp (EVar "oncePerVars") (EApp (EApp (EApp (EVar "localAbsSlots") (EFieldAccess (EFieldAccess (EVar "genv") "teDyn") "dcModule")) (EVar "oblN0")) (EVar "callN0"))))) (lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PCon "LetBind" (PVar "name") PWild PWild PWild) (PVar "lscope")) (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "lookupVar") (EVar "genv")) (EVar "name")) (arm (PCon "Some" (PVar "sch")) () (EApp (EApp (EApp (EApp (EApp (EVar "registerLocalAbsIf") (EFieldAccess (EFieldAccess (EVar "genv") "teDyn") "dcModule")) (EVar "name")) (EVar "lscope")) (EVar "sch")) (EVar "slotsOver"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "localBindingSummary" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "LetBind") (TyTuple (TyCon "String") (TyCon "BindingSummary")))))
(DFunDef false "localBindingSummary" ((PVar "mctx") (PCon "LetBind" (PVar "name") (PVar "clauses") PWild PWild)) (EBlock (DoLet false false (PVar "arity") (EMatch (EApp (EApp (EVar "map") (EVar "funClausePair")) (EVar "clauses")) (arm (PCons (PTuple (PVar "pats") PWild) PWild) () (EApp (EVar "listLen") (EVar "pats"))) (arm (PList) () (ELit (LInt 0))))) (DoExpr (ETuple (EVar "name") (EApp (EApp (EApp (EVar "newBindingSummary") (EVar "arity")) (EApp (EVar "freshVar") (EVar "mctx"))) (EApp (EVar "freshEffectSummary") (EVar "mctx")))))))
(DTypeSig true "argumentAuthority" (TyFun (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono")))) (TyFun (TyCon "TcEnv") (TyFun (TyCon "Param") (TyFun (TyApp (TyCon "Option") (TyCon "Expr")) (TyFun (TyCon "Mono") (TyCon "Authority")))))))
(DFunDef false "argumentAuthority" ((PVar "fieldType") (PVar "env") (PVar "top") (PCon "Some" (PVar "e")) (PVar "xt")) (EBlock (DoLet false false (PVar "known") (EApp (EApp (EVar "alphaEnvOf") (EVar "fieldType")) (EVar "env"))) (DoLet false false (PVar "q") (EApp (EApp (EApp (EApp (EApp (EVar "alphaOf") (EVar "top")) (EVar "known")) (EApp (EVar "envAlphaLets") (EVar "env"))) (EVar "e")) (EVar "xt"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteArgumentShape") (EVar "env")) (EVar "top")) (EVar "known")) (EVar "q")) (EVar "e")) (EVar "xt"))) (DoExpr (EVar "q"))))
(DFunDef false "argumentAuthority" (PWild (PVar "_env") (PVar "top") (PCon "None") (PVar "xt")) (EApp (EApp (EVar "typeAuthority") (EVar "top")) (EVar "xt")))
(DTypeSig false "alphaEnvOf" (TyFun (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono")))) (TyFun (TyCon "TcEnv") (TyCon "AlphaEnv"))))
(DFunDef false "alphaEnvOf" ((PVar "fieldType") (PVar "env")) (ERecordCreate "AlphaEnv" ((fa "aeVarType" (EApp (EVar "envVarType") (EVar "env"))) (fa "aeFieldType" (EVar "fieldType")) (fa "aeDisplayIsPrelude" (EApp (EVar "displayIsPrelude") (EVar "env"))) (fa "aeStringsOnly" (EVar "False")) (fa "aeOuter" (EVar "noOuterLets")))))
(DTypeSig false "noteArgumentShape" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyCon "Authority") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Unit"))))))))
(DFunDef false "noteArgumentShape" ((PVar "env") (PVar "top") (PVar "known") (PVar "q") (PVar "e") (PVar "xt")) (EBlock (DoLet false false (PVar "lets") (EApp (EVar "envAlphaLets") (EVar "env"))) (DoExpr (EMatch (EApp (EVar "extensionBase") (EVar "e")) (arm (PCon "Some" (PVar "base")) () (EApp (EApp (EVar "markBinders") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "extendedBindersRef")) (EApp (EVar "authVars") (EApp (EApp (EApp (EApp (EApp (EVar "alphaOf") (EVar "top")) (EVar "known")) (EVar "lets")) (EVar "base")) (EApp (EVar "tconBuiltin") (ELit (LString "String"))))))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EIf (EFieldAccess (EVar "known") "aeDisplayIsPrelude") (ELit LUnit) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "c")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "authvarId") (EVar "c"))) (ELit LUnit)) (EVar "m")))) (EVar "Map.empty")) (EApp (EVar "authVars") (EVar "q")))) (DoExpr (EApp (EApp (EVar "markBinders") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "displayHiddenBindersRef")) (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "c"))) (EVar "seen"))))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "x")) (EApp (EVar "authVars") (EApp (EApp (EApp (EApp (EApp (EVar "alphaOf") (EVar "top")) (EVar "known")) (EVar "lets")) (EVar "x")) (EVar "xt"))))) (EApp (EVar "displayOperands") (EVar "e")))))))))))
(DTypeSig false "extensionBase" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))))
(DFunDef false "extensionBase" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "extensionBase") (EVar "e")))
(DFunDef false "extensionBase" ((PAs "e" (PCon "EBinOp" (PVar "op") PWild PWild PWild))) (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EApp (EVar "Some") (EApp (EVar "leftmostPart") (EVar "e"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "extensionBase" (PWild) (EVar "None"))
(DTypeSig false "leftmostPart" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "leftmostPart" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "leftmostPart") (EVar "e")))
(DFunDef false "leftmostPart" ((PAs "e" (PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild))) (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EIf (EApp (EVar "isEmptyStringLit") (EVar "a")) (EApp (EVar "leftmostPart") (EVar "b")) (EApp (EVar "leftmostPart") (EVar "a"))) (EIf (EVar "otherwise") (EVar "e") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "leftmostPart" ((PVar "e")) (EVar "e"))
(DTypeSig false "displayOperands" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "displayOperands" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "displayOperands") (EVar "e")))
(DFunDef false "displayOperands" ((PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild)) (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EBinOp "++" (EApp (EVar "displayOperands") (EVar "a")) (EApp (EVar "displayOperands") (EVar "b"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "displayOperands" ((PCon "EApp" (PVar "f") (PVar "x"))) (EIf (EApp (EVar "isDisplayHead") (EVar "f")) (EListLit (EVar "x")) (EListLit)))
(DFunDef false "displayOperands" ((POr (PCon "EBinOp" PWild PWild PWild PWild) (PCon "ELit" PWild) (PCon "EVar" PWild) (PCon "ELam" PWild PWild) (PCon "ELet" PWild PWild PWild PWild PWild) (PCon "EMatch" PWild PWild) (PCon "EIf" PWild PWild PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "EFieldAccess" PWild PWild PWild) (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ELetGroup" PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EAnnot" PWild PWild) (PCon "EHeadAnnot" PWild PWild) (PCon "EBlock" PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "EDoOrigin" PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild))) (EListLit))
(DTypeSig false "isDisplayHead" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isDisplayHead" ((PCon "ELoc" PWild (PVar "f"))) (EApp (EVar "isDisplayHead") (EVar "f")))
(DFunDef false "isDisplayHead" ((PCon "EVar" (PVar "x"))) (EBinOp "==" (EVar "x") (ELit (LString "display"))))
(DFunDef false "isDisplayHead" ((PCon "ERef" (PVar "x") PWild)) (EBinOp "==" (EVar "x") (ELit (LString "display"))))
(DFunDef false "isDisplayHead" ((PCon "EVarAt" (PVar "x") PWild)) (EBinOp "==" (EVar "x") (ELit (LString "display"))))
(DFunDef false "isDisplayHead" ((PCon "EDictAt" (PVar "x") PWild PWild)) (EBinOp "==" (EVar "x") (ELit (LString "display"))))
(DFunDef false "isDisplayHead" ((PCon "EMethodAt" (PVar "x") PWild PWild)) (EBinOp "==" (EVar "x") (ELit (LString "display"))))
(DFunDef false "isDisplayHead" (PWild) (EVar "False"))
(DTypeSig false "isEmptyStringLit" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isEmptyStringLit" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "isEmptyStringLit") (EVar "e")))
(DFunDef false "isEmptyStringLit" ((PCon "ELit" (PCon "LString" (PVar "s")))) (EBinOp "==" (EVar "s") (ELit (LString ""))))
(DFunDef false "isEmptyStringLit" (PWild) (EVar "False"))
(DTypeSig false "displayIsPrelude" (TyFun (TyCon "TcEnv") (TyCon "Bool")))
(DFunDef false "displayIsPrelude" ((PVar "env")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "lookupLocalFlag") (EVar "env")) (ELit (LString "display")))) (EApp (EVar "isNone") (EApp (EApp (EVar "lookupStandaloneValue") (EVar "env")) (ELit (LString "display"))))) (EMatch (EApp (EApp (EVar "methodEntryHere") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit (LString "display"))) (arm (PCon "Some" (PTuple (PVar "iface") PWild PWild PWild)) () (EApp (EVar "isPreludeDisplayIface") (EVar "iface"))) (arm (PCon "None") () (EVar "False")))))
(DTypeSig false "isPreludeDisplayIface" (TyFun (TyCon "IfaceRef") (TyCon "Bool")))
(DFunDef false "isPreludeDisplayIface" ((PVar "iface")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "Display"))) (EApp (EVar "isPreludeOrigin") (EFieldAccess (EVar "iface") "irOrigin"))))
(DTypeSig true "launderEscapeFromLog" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyFun (TyApp (TyCon "List") (TyCon "AbsorptionEvent")) (TyApp (TyCon "List") (TyCon "Atom")))))))
(DFunDef false "launderEscapeFromLog" ((PVar "gctx") (PVar "xs0") (PVar "xs1") (PVar "evts")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EListLit)) (clause (PWild (PList)) (EListLit)) (clause ((PCons (PVar "der") (PVar "dRest")) (PCons (PVar "aer") (PVar "aRest"))) (EBlock (DoLet false false (PVar "here") (EMatch (EVar "aer") (arm (PCon "EffRow" PWild (PCon "None")) () (EListLit)) (arm (PCon "EffRow" PWild (PCon "Some" PWild)) () (EApp (EApp (EApp (EVar "launderOpenActualArrow") (EVar "gctx")) (EVar "der")) (EVar "evts"))))) (DoExpr (EBinOp "++" (EVar "here") (EApp (EApp (EVar "go") (EVar "dRest")) (EVar "aRest")))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "xs1"))))
(DTypeSig false "launderOpenActualArrow" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "EffRow") (TyFun (TyApp (TyCon "List") (TyCon "AbsorptionEvent")) (TyApp (TyCon "List") (TyCon "Atom"))))))
(DFunDef false "launderOpenActualArrow" ((PVar "gctx") (PCon "EffRow" (PVar "declAtoms") (PCon "Some" (PVar "cell"))) (PVar "evts")) (EBlock (DoLet false false (PVar "tid") (EApp (EVar "liveTailId") (EVar "cell"))) (DoExpr (EIf (EBinOp "==" (EVar "tid") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EListLit) (EApp (EApp (EApp (EVar "atomsEscape") (EVar "gctx")) (EApp (EApp (EVar "atomsAbsorbedInto") (EVar "tid")) (EVar "evts"))) (EVar "declAtoms"))))))
(DFunDef false "launderOpenActualArrow" ((PVar "_gctx") (PCon "EffRow" PWild (PCon "None")) PWild) (EListLit))
(DTypeSig false "atomsAbsorbedInto" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "AbsorptionEvent")) (TyApp (TyCon "List") (TyCon "Atom")))))
(DFunDef false "atomsAbsorbedInto" (PWild (PList)) (EListLit))
(DFunDef false "atomsAbsorbedInto" ((PVar "tid") (PCons (PVar "ev") (PVar "rest"))) (EIf (EBinOp "==" (EApp (EVar "liveTailId") (EFieldAccess (EVar "ev") "cell")) (EVar "tid")) (EBinOp "::" (EFieldAccess (EVar "ev") "atom") (EApp (EApp (EVar "atomsAbsorbedInto") (EVar "tid")) (EVar "rest"))) (EApp (EApp (EVar "atomsAbsorbedInto") (EVar "tid")) (EVar "rest"))))
(DTypeSig true "checkMethodEffVarRigidity" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))))))))
(DFunDef false "checkMethodEffVarRigidity" ((PVar "mctx") (PVar "subject") (PVar "headMonos") (PVar "gscope") (PVar "mty") (PVar "effVars") (PVar "launderFlagged") (PVar "eager") (PVar "loc")) (EBlock (DoExpr (EIf (EApp (EApp (EVar "anyContainsI") (EApp (EVar "effVarTailIds") (EVar "effVars"))) (EApp (EApp (EVar "flatMap") (EVar "monoIndexEffvarIds")) (EVar "headMonos"))) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TImplTooSpecific")) (EVar "loc")) (EApp (EApp (EVar "aliasesHeadRowMsg") (EVar "subject")) (EVar "mty"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkImplEffVarRigidity") (EVar "mctx")) (EVar "subject")) (EVar "gscope")) (EVar "mty")) (EVar "effVars")) (EVar "launderFlagged")) (EVar "eager")) (EVar "loc")))))
(DTypeSig false "checkImplEffVarRigidity" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit"))))))))))
(DFunDef false "checkImplEffVarRigidity" ((PVar "mctx") (PVar "subject") (PVar "scope") (PVar "mty") (PVar "effMap") (PVar "launderFlagged") (PVar "eager") (PVar "loc")) (EBlock (DoLet false false (PVar "occs") (EBinOp "++" (EApp (EApp (EVar "effVarOccAtoms") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "mty")) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EListLit)))) (EApp (EApp (EApp (EVar "rowArgNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "mty"))))) (DoExpr (EIf (EVar "launderFlagged") (ELit LUnit) (EApp (EApp (EApp (EApp (EApp (EVar "checkEffVarAtoms") (EVar "mctx")) (EVar "subject")) (EVar "occs")) (EVar "effMap")) (EVar "loc")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkIndexOnlyEffVarsOpen") (EVar "mctx")) (EVar "subject")) (EVar "loc")) (EVar "eager"))) (DoExpr (EIf (EApp (EVar "hasDupI") (EApp (EVar "effVarTailIds") (EVar "effMap"))) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TImplTooSpecific")) (EVar "loc")) (EApp (EApp (EVar "collapsesEffvarsMsg") (EVar "subject")) (EVar "mty"))) (ELit LUnit)))))
(DTypeSig false "checkIndexOnlyEffVarsOpen" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "checkIndexOnlyEffVarsOpen" ((PVar "mctx") (PVar "subject") (PVar "loc") (PVar "eager")) (EApp (EApp (EApp (EApp (EVar "checkIndexOnlyGo") (EVar "mctx")) (EVar "subject")) (EVar "loc")) (EVar "eager")))
(DTypeSig true "eagerIndexOnlyVars" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "eagerIndexOnlyVars" ((PList) PWild PWild PWild PWild) (EListLit))
(DFunDef false "eagerIndexOnlyVars" ((PVar "idx") (PVar "effMap") (PVar "actualArrows") (PVar "expected") (PVar "actual")) (EBlock (DoLet false false (PVar "tails") (EApp (EApp (EVar "flatMap") (EVar "rowTailId")) (EVar "actualArrows"))) (DoLet false false (PVar "pairs") (EApp (EApp (EVar "pairRowCells") (EVar "expected")) (EVar "actual"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "v")) (EApp (EApp (EApp (EApp (EVar "effVarCellPerformed") (EVar "v")) (EVar "effMap")) (EVar "pairs")) (EVar "tails")))) (EVar "idx")))))
(DTypeSig false "pairRowCells" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "pairRowCells" ((PVar "d") (PVar "a")) (EMatch (EApp (EVar "peelQual") (EVar "d")) (arm (PCon "TFun" (PVar "d1") (PVar "dr") (PVar "d2")) () (EMatch (EApp (EVar "peelQual") (EVar "a")) (arm (PCon "TFun" (PVar "a1") (PVar "ar") (PVar "a2")) () (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "pairRows") (EVar "dr")) (EVar "ar")) (EApp (EApp (EVar "pairRowCells") (EVar "d1")) (EVar "a1"))) (EApp (EApp (EVar "pairRowCells") (EVar "d2")) (EVar "a2")))) (arm PWild () (EListLit)))) (arm (PCon "TApp" (PVar "d1") (PVar "d2")) () (EMatch (EApp (EVar "peelQual") (EVar "a")) (arm (PCon "TApp" (PVar "a1") (PVar "a2")) () (EBinOp "++" (EApp (EApp (EVar "pairRowCells") (EVar "d1")) (EVar "a1")) (EApp (EApp (EVar "pairRowCells") (EVar "d2")) (EVar "a2")))) (arm PWild () (EListLit)))) (arm (PCon "TEff" (PVar "dr")) () (EMatch (EApp (EVar "peelQual") (EVar "a")) (arm (PCon "TEff" (PVar "ar")) () (EApp (EApp (EVar "pairRows") (EVar "dr")) (EVar "ar"))) (arm PWild () (EListLit)))) (arm (POr (PCon "TVar" PWild) (PCon "TCon" PWild PWild) (PCon "TRigid" PWild) (PCon "TQual" PWild PWild) (PCon "TAuth" PWild)) () (EListLit))))
(DTypeSig false "pairRows" (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "pairRows" ((PVar "dr") (PVar "ar")) (EMatch (EApp (EVar "rowTailId") (EVar "dr")) (arm (PList (PVar "did")) () (EApp (EApp (EVar "map") (ELam ((PVar "aid")) (ETuple (EVar "did") (EVar "aid")))) (EApp (EVar "rowTailId") (EVar "ar")))) (arm PWild () (EListLit))))
(DTypeSig false "effVarCellPerformed" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bool"))))))
(DFunDef false "effVarCellPerformed" ((PVar "v") (PVar "effMap") (PVar "pairs") (PVar "tails")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "v")) (EVar "effMap")) (arm (PCon "Some" (PVar "cell")) () (EBlock (DoLet false false (PVar "dids") (EApp (EVar "rowTailId") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "cell"))))) (DoExpr (EApp (EApp (EVar "anyList") (ELam ((PVar "did")) (EBinOp "||" (EApp (EApp (EVar "containsI") (EVar "did")) (EVar "tails")) (EApp (EApp (EVar "anyList") (ELam ((PVar "p")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "fst") (EVar "p")) (EVar "did")) (EApp (EApp (EVar "containsI") (EApp (EVar "snd") (EVar "p"))) (EVar "tails"))))) (EVar "pairs"))))) (EVar "dids"))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "checkIndexOnlyGo" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "checkIndexOnlyGo" ((PVar "mctx") (PVar "subject") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "v") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TEffectIndexEager")) (EVar "loc")) (EApp (EApp (EVar "indexEagerMsg") (EVar "subject")) (EVar "v")))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "performSiteIn" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyApp (TyCon "Option") (TyCon "Loc")))))) (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "performSiteIn" ((PCon "None") PWild) (EVar "None"))
(DFunDef false "performSiteIn" ((PCon "Some" (PVar "sites")) (PVar "actual")) (EBlock (DoLet false false (PVar "tails") (EApp (EApp (EVar "flatMap") (EVar "rowTailId")) (EApp (EVar "allArrowEffs") (EVar "actual")))) (DoExpr (EApp (EApp (EVar "findMap") (ELam ((PVar "site")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "tails")))) (EApp (EVar "rowTailId") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EApp (EVar "fst") (EVar "site")))))) (EApp (EVar "snd") (EVar "site")) (EVar "None")))) (EApp (EVar "reverseL") (EFieldAccess (EVar "sites") "value"))))))
(DTypeSig true "indexOnlyEffVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "indexOnlyEffVars" ((PVar "mctx") (PVar "scope") (PVar "mty")) (EBlock (DoLet false false (PVar "argNames") (EApp (EVar "dedup") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EApp (EVar "methodEffArgOccs") (EVar "mctx")) (EVar "scope")) (EVar "mty"))))) (DoLet false false (PVar "charged") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "methodEffChargedOccs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "mty")))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "v")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "v")) (EVar "charged"))))) (EVar "argNames")))))
(DTypeSig false "methodEffChargedOccs" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))))))
(DFunDef false "methodEffChargedOccs" ((PVar "gctx") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "methodEffChargedOccs") (EVar "gctx")) (EVar "t")))
(DFunDef false "methodEffChargedOccs" ((PVar "gctx") (PCon "TyEffect" (PVar "labels") (PVar "tails") (PVar "t"))) (EBinOp "++" (EApp (EApp (EApp (EVar "occsOfTails") (EVar "gctx")) (EVar "tails")) (EVar "labels")) (EApp (EApp (EVar "methodEffChargedOccs") (EVar "gctx")) (EVar "t"))))
(DFunDef false "methodEffChargedOccs" ((PVar "gctx") (PCon "TyFun" PWild (PVar "b"))) (EApp (EApp (EVar "methodEffChargedOccs") (EVar "gctx")) (EVar "b")))
(DFunDef false "methodEffChargedOccs" ((PVar "gctx") (PVar "t")) (EApp (EApp (EVar "effVarChargedOccs") (EVar "gctx")) (EVar "t")))
(DTypeSig false "effVarChargedOccs" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))))))
(DFunDef false "effVarChargedOccs" ((PVar "gctx") (PCon "TyEffect" (PVar "labels") (PVar "tails") (PVar "t"))) (EBinOp "++" (EApp (EApp (EApp (EVar "occsOfTails") (EVar "gctx")) (EVar "tails")) (EVar "labels")) (EApp (EApp (EVar "effVarChargedOccs") (EVar "gctx")) (EVar "t"))))
(DFunDef false "effVarChargedOccs" ((PVar "gctx") (PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "effVarChargedOccs") (EVar "gctx")) (EVar "a")) (EApp (EApp (EVar "effVarChargedOccs") (EVar "gctx")) (EVar "b"))))
(DFunDef false "effVarChargedOccs" ((PVar "gctx") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "effVarChargedOccs") (EVar "gctx")) (EVar "a")) (EApp (EApp (EVar "effVarChargedOccs") (EVar "gctx")) (EVar "b"))))
(DFunDef false "effVarChargedOccs" ((PVar "gctx") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "effVarChargedOccs") (EVar "gctx"))) (EVar "ts")))
(DFunDef false "effVarChargedOccs" ((PVar "gctx") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "effVarChargedOccs") (EVar "gctx")) (EVar "t")))
(DFunDef false "effVarChargedOccs" ((PVar "gctx") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EVar "effVarChargedOccs") (EVar "gctx")) (EVar "t")))
(DFunDef false "effVarChargedOccs" ((PVar "gctx") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EVar "effVarChargedOccs") (EVar "gctx")) (EVar "t")))
(DFunDef false "effVarChargedOccs" ((PVar "_gctx") (POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig false "checkEffVarAtoms" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))))
(DFunDef false "checkEffVarAtoms" ((PVar "mctx") (PVar "subject") (PVar "occs") (PVar "xs0") (PVar "loc")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "n") (PVar "cell")) (PVar "rest"))) (EBlock (DoLet false false (PVar "esc") (EApp (EApp (EApp (EApp (EVar "effVarOccEscape") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "n")) (EApp (EVar "effrowLabels") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "cell"))))) (EVar "occs"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "esc")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TEffectLaunder")) (EVar "loc")) (EApp (EApp (EApp (EVar "effVarLaunderMsg") (EVar "subject")) (EVar "n")) (EVar "esc"))) (ELit LUnit))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "effVarOccEscape" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))) (TyApp (TyCon "List") (TyCon "Atom")))))))
(DFunDef false "effVarOccEscape" ((PVar "gctx") (PVar "n") (PVar "instAtoms") (PVar "occs0")) (ELetGroup ((lgb "go" (clause (PWild) (EIf (EApp (EVar "isEmptyL") (EVar "instAtoms")) (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PList)) (EListLit)) (clause ((PCons (PTuple (PVar "m") (PVar "declAtoms")) (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "m") (EVar "n")) (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EVar "atomsEscape") (EVar "gctx")) (EVar "instAtoms")) (EVar "declAtoms")))) (EApp (EApp (EApp (EVar "atomsEscape") (EVar "gctx")) (EVar "instAtoms")) (EVar "declAtoms")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "occs0"))))
(DTypeSig false "effVarOccAtoms" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))))))
(DFunDef false "effVarOccAtoms" ((PVar "gctx") (PCon "TyEffect" (PVar "labels") (PVar "tails") (PVar "t"))) (EBinOp "++" (EApp (EApp (EApp (EVar "occsOfTails") (EVar "gctx")) (EVar "tails")) (EVar "labels")) (EApp (EApp (EVar "effVarOccAtoms") (EVar "gctx")) (EVar "t"))))
(DFunDef false "effVarOccAtoms" ((PVar "gctx") (PCon "TyRow" (PVar "labels") (PVar "tails") PWild)) (EApp (EApp (EApp (EVar "occsOfTails") (EVar "gctx")) (EVar "tails")) (EVar "labels")))
(DFunDef false "effVarOccAtoms" ((PVar "gctx") (PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "effVarOccAtoms") (EVar "gctx")) (EVar "a")) (EApp (EApp (EVar "effVarOccAtoms") (EVar "gctx")) (EVar "b"))))
(DFunDef false "effVarOccAtoms" ((PVar "gctx") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "effVarOccAtoms") (EVar "gctx")) (EVar "a")) (EApp (EApp (EVar "effVarOccAtoms") (EVar "gctx")) (EVar "b"))))
(DFunDef false "effVarOccAtoms" ((PVar "gctx") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "effVarOccAtoms") (EVar "gctx"))) (EVar "ts")))
(DFunDef false "effVarOccAtoms" ((PVar "gctx") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "effVarOccAtoms") (EVar "gctx")) (EVar "t")))
(DFunDef false "effVarOccAtoms" ((PVar "gctx") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EVar "effVarOccAtoms") (EVar "gctx")) (EVar "t")))
(DFunDef false "effVarOccAtoms" ((PVar "gctx") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EVar "effVarOccAtoms") (EVar "gctx")) (EVar "t")))
(DFunDef false "effVarOccAtoms" ((PVar "_gctx") (POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig true "memberEffectRoots" (TyFun (TyCon "ScopedMember") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "memberEffectRoots" ((PVar "member") (PVar "roots")) (EBlock (DoLet false false (PVar "inputs") (EIf (EFieldAccess (EFieldAccess (EVar "member") "smSigned") "value") (EVar "roots") (EApp (EApp (EVar "effectRoots") (EFieldAccess (EFieldAccess (EVar "member") "smOwned") "bsValue")) (EVar "roots")))) (DoExpr (EApp (EApp (EApp (EVar "IdMap.foldWithKey") (ELam ((PVar "acc") (PVar "id") PWild) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (ELit LUnit)) (EVar "acc")))) (EVar "inputs")) (EFieldAccess (EFieldAccess (EVar "member") "smDeclaredRoots") "value")))))
(DTypeSig true "checkEffectEscape" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "EffRow") (TyCon "Unit")))))))
(DFunDef false "checkEffectEscape" ((PVar "dyn") (PVar "arity") (PVar "m") (PVar "effs") (PVar "body")) (EMatch (EFieldAccess (EVar "dyn") "dcGroup") (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "group")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkEffectEscapeIn") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "group")) (EVar "arity")) (EVar "m")) (EVar "effs")) (EVar "body")))))
(DTypeSig false "checkEffectEscapeIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GroupCtx") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "EffRow") (TyCon "Unit"))))))))
(DFunDef false "checkEffectEscapeIn" ((PVar "mctx") (PVar "group") (PVar "arity") (PVar "m") (PVar "effs") (PVar "body")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "m")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigTyMapRef") "value")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "written")) () (EBlock (DoLet false false (PVar "ty") (EApp (EApp (EApp (EVar "bodySpine") (EVar "mctx")) (EVar "arity")) (EVar "written"))) (DoExpr (EIf (EApp (EApp (EVar "declaredEffectsOpen") (EVar "mctx")) (EVar "ty")) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "group") "gcBodyRows")) (EBinOp "::" (ETuple (EVar "m") (ETuple (EVar "ty") (EVar "body"))) (EFieldAccess (EFieldAccess (EVar "group") "gcBodyRows") "value")))) (DoExpr (EApp (EApp (EApp (EVar "deferEscapes") (EVar "group")) (EVar "m")) (EApp (EApp (EVar "filterList") (ELam ((PVar "atom")) (EApp (EVar "not") (EApp (EVar "concreteAtom") (EVar "atom"))))) (EVar "effs")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "filterList") (EVar "concreteAtom")) (EVar "effs"))) (EApp (EApp (EVar "declaredEffects") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "ty"))) (arm (PList) () (ELit LUnit)) (arm (PVar "extras") () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "group") "gcPendingEscapes")) (EBinOp "::" (ERecordCreate "PendingEscape" ((fa "peMember" (EVar "m")) (fa "peLoc" (EFieldAccess (EVar "mctx") "mcLoc")) (fa "peMessage" (EApp (EApp (EApp (EApp (EApp (EVar "effectEscapeMsg") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EVar "m")) (EApp (EApp (EVar "declaredEffects") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "ty"))) (EApp (EVar "declaredEffectTail") (EVar "ty"))) (EVar "extras"))) (fa "peExtras" (EVar "extras")))) (EFieldAccess (EFieldAccess (EVar "group") "gcPendingEscapes") "value")))))))))))))
(DTypeSig false "deferEscapes" (TyFun (TyCon "GroupCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "Unit")))))
(DFunDef false "deferEscapes" (PWild PWild (PList)) (ELit LUnit))
(DFunDef false "deferEscapes" ((PVar "group") (PVar "m") (PVar "atoms")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "group") "gcDeferredEscapes")) (EBinOp "::" (ETuple (EVar "m") (EVar "atoms")) (EFieldAccess (EFieldAccess (EVar "group") "gcDeferredEscapes") "value"))))
(DTypeSig true "flushPendingEscapes" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "GroupCtx")) (TyCon "Unit"))))
(DFunDef false "flushPendingEscapes" ((PVar "_mctx") (PCon "None")) (ELit LUnit))
(DFunDef false "flushPendingEscapes" ((PVar "mctx") (PCon "Some" (PVar "group"))) (EBlock (DoLet false false (PVar "pending") (EApp (EVar "reverseL") (EFieldAccess (EFieldAccess (EVar "group") "gcPendingEscapes") "value"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "group") "gcPendingEscapes")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "group") "gcDeferredEscapes")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "group") "gcBodyRows")) (EListLit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "entry")) (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "entry") "peMember")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rowFailureReportedRef") "value")) (ELit LUnit) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TEffectLeak")) (EFieldAccess (EVar "entry") "peLoc")) (EFieldAccess (EVar "entry") "peMessage"))))) (EVar "pending")))))
(DTypeSig false "concreteAtom" (TyFun (TyCon "Atom") (TyCon "Bool")))
(DFunDef false "concreteAtom" ((PVar "a")) (EApp (EVar "not") (EApp (EVar "authHasVars") (EApp (EVar "atomAuth") (EVar "a")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "PredicateSlot" false) (mem "WholeLabelRead" true) (mem "BindingRole" true) (mem "AbsorptionEvent" true) (mem "GrantBinder" true) (mem "GrantCallee" true) (mem "GrantOcc" true) (mem "MethodGrant" true) (mem "DynCtx" false) (mem "GraphCtx" false) (mem "GroupCtx" false) (mem "PendingEscape" true) (mem "Kind" false) (mem "ModuleCtx" false) (mem "NumBoundaryDisposition" false) (mem "ObligationSite" false) (mem "OpenEffectScope" true) (mem "ScopedMember" false) (mem "TcEnv" false) (mem "UObligation" false) (mem "siteFor" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "oncePerVars" false) (mem "authCellsIn" false) (mem "authIdsIn" false) (mem "effvarLevel" false) (mem "monoUnboundIds" false) (mem "qualifierAuthIds" false) (mem "allArrowEffs" false) (mem "authRoots" false) (mem "authRowRoots" false) (mem "containsI" false) (mem "effectCells" false) (mem "effectRoots" false) (mem "effectRowRoots" false) (mem "joinCellOf" false) (mem "monoIndexEffvarIds" false) (mem "newEffvarId" false) (mem "peelQual" false) (mem "rowTailId" false) (mem "schemeIds" false) (mem "tyAppSpine" false) (mem "liveTailId" false) (mem "anyContainsI" false) (mem "atomAtTop" false) (mem "unquantifiedRowIds" false) (mem "effVarTailIds" false) (mem "hasDupI" false) (mem "isPreludeOrigin" false) (mem "tconBuiltin" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "aliasesHeadRowMsg" false) (mem "authorityUnheldHelp" false) (mem "authorityUnheldMsg" false) (mem "authorityWholeLabelHelp" false) (mem "authorityWholeLabelMsg" false) (mem "argAtomsMsgFor" false) (mem "argOnlyEffVarMsg" false) (mem "collapsesEffvarsMsg" false) (mem "effectEscapeMsg" false) (mem "effectInclusionMsg" false) (mem "storedFunctionHelp" false) (mem "signatureRowHelp" false) (mem "effectUndeterminedMsg" false) (mem "effVarLaunderMsg" false) (mem "indexEagerMsg" false) (mem "locWithin" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "goalsCarried" false) (mem "uOblArgs" false))))
(DUse false (UseGroup ("types" "tc_solve_entail") ((mem "undecidedGoals" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "mctxAt" false) (mem "wMark" false) (mem "wLive" false) (mem "wSnapshot" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "appliedKinds" false) (mem "declGradedScope" false) (mem "effTailNames" false) (mem "funClausePair" false) (mem "lookupVar" false) (mem "methodArgs" false) (mem "removeAllS" false) (mem "tyTabKey" false) (mem "envVarType" false) (mem "envAlphaLets" false) (mem "lookupLocalFlag" false) (mem "lookupStandaloneValue" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeError" false) (mem "pushTypeErrorAt" false) (mem "pushTypeErrorHelp" false) (mem "pushTypeErrorOnceAt" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "closeVariables" false) (mem "postponePendingJoins" false) (mem "settlePendingJoins" false) (mem "atomsEscape" false) (mem "authorityFailureMsg" false) (mem "effectLeakIn" false) (mem "keepUnheldRead" false) (mem "keepWholeLabelRead" false) (mem "readConfirmed" false) (mem "wholeLabelCause" false) (mem "effectLeakMsg" false) (mem "effectSiteKey" false) (mem "enterLevel" false) (mem "exitLevel" false) (mem "freshEffvarAt" false) (mem "freshVar" false) (mem "lowerAuthLevels" false) (mem "lowerRowLevels" false) (mem "monoUnboundVarLevels" false) (mem "producedSlotCovariants" false) (mem "reportIndexFailure" false) (mem "resolvePendingJoins" false) (mem "widenOpenedFor" false))))
(DUse false (UseGroup ("types" "tc_decls_types") ((mem "atomsOfWritten" false) (mem "expandAliasHeadTy" false) (mem "rowArgNames" false) (mem "rowArgNamesIn" false))))
(DUse false (UseGroup ("types" "tc_decls") ((mem "krowArgVarAtoms" false) (mem "paramRowAtomsOf" false) (mem "rowArgAtomsIn" false))))
(DUse false (UseGroup ("types" "tc_solve_check") ((mem "connectedIds" false) (mem "localAbsSlots" false) (mem "registerLocalAbs" false) (mem "settleLocalBoundary" false) (mem "settleScopeQualifiers" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "Authvar" true) (mem "authHasVars" false) (mem "authSub" false) (mem "authvarId" false) (mem "authvarLevel" false) (mem "isClosedLevel" false) (mem "authVars" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" true) (mem "EffLabel" true) (mem "EffRow" true) (mem "Effvar" true) (mem "atomAuth" false) (mem "atomKey" false) (mem "atomsDiff" false) (mem "effrowLabels" false) (mem "effvarId" false) (mem "findAtom" false) (mem "rowFlat" false))))
(DUse false (UseGroup ("types" "repr") ((mem "AuthResidual" true) (mem "Mono" true) (mem "Scheme" true) (mem "ppEachShared" false) (mem "IfaceRef" true) (mem "TypeNames" false) (mem "normalize" false) (mem "typeNamesOf" false) (mem "effvarNameKey" false))))
(DUse false (UseGroup ("types" "effect_bindings") ((mem "BindingSummary" true) (mem "newBindingSummary" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "EffAtomTy" true) (mem "EvId" true) (mem "Expr" true) (mem "IfaceMethod" true) (mem "LetBind" true) (mem "Loc" true) (mem "Pat" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "firstTyLoc" false) (mem "orElseLoc" false) (mem "Lit" true))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omDelete" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("types" "effect_solver") ((mem "AuthWanted" true) (mem "ScopeRoles" true) (mem "SummaryFailure" true) (mem "valueScopeRoles" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "contains" false) (mem "dedup" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "joinWith" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "reverseL" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "indexed" false))))
(DUse false (UseGroup ("types" "effect_values") ((mem "producedInputTypes" false))))
(DUse false (UseAlias ("types" "effect_solver") "EffectSolver"))
(DUse false (UseAlias ("map") "IdMap"))
(DUse false (UseGroup ("types" "scopes") ((mem "ScopeOwner" true))))
(DUse false (UseGroup ("types" "effect_infer") ((mem "AlphaEnv" true) (mem "alphaOf" false) (mem "noOuterLets" false) (mem "typeAuthority" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" true) (mem "Behind" true))))
(DUse false (UseGroup ("types" "tc_scope") ((mem "methodEntryHere" false))))
(DUse false (UseGroup ("types" "tc_grants") ((mem "finishFileValueScope" false) (mem "registerLocalGrants" false))))
(DTypeSig false "effectSiteOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ObligationSite") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "effectSiteOf" ((PVar "_mctx") PWild (PCon "None") PWild) (EVar "None"))
(DFunDef false "effectSiteOf" ((PVar "mctx") (PVar "site") (PCon "Some" (PVar "label")) (PVar "bound")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "orElseLoc") (EFieldAccess (EVar "site") "osBody")) (EFieldAccess (EVar "site") "osLoc"))) (ELam ((PVar "span")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "effectSiteKey") (EFieldAccess (EVar "site") "osFn")) (EVar "label"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSitesRef") "value"))) (ELam ((PVar "sites")) (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "auth") (PVar "at"))) (EMatch (EVar "at") (arm (PCon "Some" (PVar "loc")) ((GBool (EBinOp "&&" (EApp (EApp (EVar "locWithin") (EVar "span")) (EVar "loc")) (EApp (EVar "not") (EApp (EApp (EVar "withinBound") (EVar "auth")) (EVar "bound")))))) (EVar "at")) (arm PWild () (EVar "None"))))) (EApp (EVar "reverseL") (EVar "sites"))))))))
(DTypeSig false "openSiteOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "EffRow") (TyCon "Loc")))) (TyFun (TyApp (TyCon "SummaryFailure") (TyCon "ObligationSite")) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "openSiteOf" ((PVar "mctx") (PVar "sites") (PVar "failure")) (ELet false (PVar "site") (EFieldAccess (EVar "failure") "esfContext") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "orElseLoc") (EFieldAccess (EVar "site") "osBody")) (EFieldAccess (EVar "site") "osLoc"))) (ELam ((PVar "span")) (ELet false (PVar "upper") (EApp (EVar "fst") (EApp (EVar "rowFlat") (EFieldAccess (EVar "failure") "esfUpper"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "site") "osFn")) (EVar "sites"))) (ELam ((PVar "performed")) (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "row") (PVar "at"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "locWithin") (EVar "span")) (EVar "at")) (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "row")))) (EVar "upper")))) (EApp (EVar "Some") (EVar "at")) (EVar "None")))) (EVar "performed")))))))))
(DTypeSig false "openSitesByBinding" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "EffRow") (TyCon "Loc"))))))
(DFunDef false "openSitesByBinding" ((PVar "mctx")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "fn") (PVar "row") (PVar "at"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "fn")) (EBinOp "::" (ETuple (EVar "row") (EVar "at")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "fn")) (EVar "acc"))))) (EVar "acc")))) (EVar "omEmpty")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openRowSites") "value")))
(DTypeSig false "withinBound" (TyFun (TyCon "Authority") (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyCon "Bool"))))
(DFunDef false "withinBound" (PWild (PCon "None")) (EVar "False"))
(DFunDef false "withinBound" ((PVar "auth") (PCon "Some" (PVar "hi"))) (EApp (EApp (EVar "authSub") (EVar "auth")) (EVar "hi")))
(DTypeSig true "beginEffectSummaryScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "beginEffectSummaryScope" ((PVar "mctx") PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes")) (EBinOp "::" (ERecordCreate "OpenEffectScope" ((fa "oesFlows" (EApp (EVar "wSnapshot") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fileValueFlows"))) (fa "oesImplObls" (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls"))) (fa "oesObls" (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls"))))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes") "value")))) (DoExpr (EApp (EApp (EApp (EVar "EffectSolver.openSummaryScope") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EApp (EApp (EVar "newEffvarId") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")))))
(DTypeSig true "freshEffectSummary" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "EffRow"))))
(DFunDef false "freshEffectSummary" ((PVar "mctx") PWild) (EApp (EApp (EVar "EffectSolver.newSummary") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EApp (EApp (EVar "newEffvarId") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))))
(DTypeSig true "recordEffectBody" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "recordEffectBody" ((PVar "mctx") (PVar "summary") (PVar "lower")) (EApp (EApp (EApp (EVar "EffectSolver.recordBodyLower") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EVar "summary")) (EVar "lower")))
(DTypeSig false "summaryEscape" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom")))))))
(DFunDef false "summaryEscape" ((PVar "_gctx") (PCon "True") (PVar "lower") (PVar "upper")) (EApp (EApp (EVar "atomsDiff") (EVar "lower")) (EVar "upper")))
(DFunDef false "summaryEscape" ((PVar "gctx") (PCon "False") (PVar "lower") (PVar "upper")) (EApp (EApp (EApp (EVar "atomsEscape") (EVar "gctx")) (EVar "lower")) (EVar "upper")))
(DTypeSig false "settleOpenScopeQualifiers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "settleOpenScopeQualifiers" ((PVar "mctx") PWild) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes") "value") (arm (PCons (PVar "scope") PWild) () (EApp (EApp (EApp (EVar "settleScopeQualifiers") (EVar "mctx")) (EFieldAccess (EVar "scope") "oesImplObls")) (EFieldAccess (EVar "scope") "oesObls"))) (arm (PList) () (ELit LUnit))))
(DData Public "LeftIndices" () ((variant "LeftIndices" (ConNamed (field "liRows" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar")))) (field "liAuths" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Authvar"))))))) ())
(DTypeSig true "leaveGoalIndices" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "UObligation"))))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "LeftIndices")))))
(DFunDef false "leaveGoalIndices" ((PVar "mctx") (PVar "leaves") (PVar "quantifying")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes") "value") (arm (PCons (PVar "scope") PWild) () (EBlock (DoLet false false (PVar "outer") (EBinOp "-" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1)))) (DoLet false false (PVar "carried") (EApp (EApp (EVar "quantifiedByAll") (EVar "outer")) (EVar "quantifying"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "++" (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EFieldAccess (EVar "scope") "oesImplObls")) (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EFieldAccess (EVar "scope") "oesObls"))) (EApp (EApp (EVar "leaves") (EVar "mctx")) (EVar "outer"))) (EApp (EApp (EVar "indexedGoals") (EVar "mctx")) (EVar "outer"))) (EApp (EVar "filterList") (ELam ((PTuple PWild (PVar "args"))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "carried")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))))) (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "o") (PVar "args"))) (EApp (EApp (EApp (EApp (EVar "undecidedGoals") (ERecordUpdate (EApp (EVar "siteFor") (EVar "mctx")) ((fa "sxSite" (EFieldAccess (EVar "o") "loc"))))) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EVar "args")))))) (EApp (EApp (EVar "ownIndices") (EVar "mctx")) (EVar "outer"))) (EApp (EApp (EVar "withRelatedAuths") (EVar "mctx")) (EVar "outer"))) (EApp (EApp (EVar "withoutDeclared") (EVar "mctx")) (EVar "outer"))) (EApp (EApp (EVar "lowerIndices") (EVar "mctx")) (EVar "outer")))))) (arm (PList) () (EVar "noneLeft"))))
(DTypeSig true "retainCarriedRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))
(DFunDef false "retainCarriedRows" ((PVar "mctx") (PVar "quantifying") (PVar "retained")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes") "value") (arm (PCons (PVar "scope") PWild) ((GBool (EApp (EVar "isNonEmptyL") (EVar "quantifying")))) (EBlock (DoLet false false (PVar "outer") (EBinOp "-" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1)))) (DoLet false false (PVar "declared") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (DoLet false false (PVar "quantified") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "id") (PVar "level"))) (EIf (EBinOp "&&" (EBinOp ">" (EVar "level") (EVar "outer")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "id"))) (EVar "declared")))) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (ELit LUnit)) (EVar "acc")) (EVar "acc")))) (EVar "IdMap.empty")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundVarLevels")) (EVar "quantifying")))) (DoLet false true (PVar "namesNew") (ELam ((PVar "args")) (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "retained"))))) (EApp (EVar "IdMap.keys") (EFieldAccess (EApp (EApp (EApp (EVar "ownIndices") (EVar "mctx")) (EVar "outer")) (EVar "args")) "liRows"))))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "++" (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EFieldAccess (EVar "scope") "oesImplObls")) (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EFieldAccess (EVar "scope") "oesObls"))) (EApp (EApp (EApp (EVar "carriedTypes") (EVar "mctx")) (EVar "quantified")) (EVar "namesNew"))) (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "effectRoots") (EVar "t")) (EVar "acc")))) (EVar "retained")))))) (arm PWild () (EVar "retained"))))
(DTypeSig false "carriedTypes" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "carriedTypes" ((PVar "mctx") (PVar "quantified") (PVar "wanted") (PVar "goals")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "goals") (EApp (EMethodRef "map") (ELam ((PVar "o")) (ETuple (EVar "o") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))))) (EApp (EVar "filterList") (ELam ((PTuple PWild (PVar "args"))) (EBinOp "&&" (EApp (EVar "wanted") (EVar "args")) (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "quantified")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))))) (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "o") (PVar "args"))) (EApp (EApp (EApp (EApp (EVar "goalsCarried") (EApp (EApp (EVar "mctxAt") (EFieldAccess (EVar "o") "loc")) (EVar "mctx"))) (EFieldAccess (EVar "o") "uoScope")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EVar "args")))))))
(DTypeSig true "quantifyCarriedIndices" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Scheme")) (TyApp (TyCon "List") (TyCon "Scheme"))))))
(DFunDef false "quantifyCarriedIndices" ((PVar "mctx") (PVar "goals") (PVar "schemes")) (EBlock (DoLet false false (PVar "outer") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (DoLet false true (PVar "setOf") (ELam ((PVar "ids")) (EApp (EVar "IdMap.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "id")) (ETuple (EVar "id") (ELit LUnit)))) (EVar "ids"))))) (DoLet false false (PVar "typed") (EApp (EVar "setOf") (EApp (EApp (EDictApp "flatMap") (EVar "schemeIds")) (EVar "schemes")))) (DoLet false false (PVar "rows") (EApp (EApp (EMethodRef "map") (EBinOp "<<" (EVar "setOf") (EVar "schemeRowIds"))) (EVar "schemes"))) (DoLet false false (PVar "auths") (EApp (EApp (EMethodRef "map") (EBinOp "<<" (EVar "setOf") (EVar "schemeAuthIds"))) (EVar "schemes"))) (DoLet false true (PVar "someLacks") (ELam ((PVar "id")) (ELam ((PVar "sets")) (EBinOp "&&" (EApp (EApp (EVar "anyList") (EApp (EVar "IdMap.has") (EVar "id"))) (EVar "sets")) (EApp (EVar "not") (EApp (EApp (EVar "allList") (EApp (EVar "IdMap.has") (EVar "id"))) (EVar "sets"))))))) (DoLet false true (PVar "namesNew") (ELam ((PVar "args")) (EBinOp "||" (EApp (EVar "not") (EApp (EVar "namesNone") (EApp (EApp (EApp (EVar "ownIndices") (EVar "mctx")) (EVar "outer")) (EVar "args")))) (EMatch (EVar "schemes") (arm (PCons PWild (PCons PWild PWild)) () (EBinOp "||" (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EApp (EVar "someLacks") (EVar "id")) (EVar "rows")))) (EApp (EVar "IdMap.keys") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "effectCells") (EVar "t")) (EVar "acc")))) (EVar "Map.empty")) (EVar "args")))) (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EApp (EVar "someLacks") (EVar "id")) (EVar "auths")))) (EApp (EVar "IdMap.keys") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EVar "acc")))) (EVar "Map.empty")) (EVar "args")))))) (arm PWild () (EVar "False")))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "carriedTypes") (EVar "mctx")) (EVar "typed")) (EVar "namesNew")) (EVar "goals")) (arm (PList) () (EVar "schemes")) (arm (PVar "carried") () (EBlock (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "ownIndices") (EVar "mctx")) (EVar "outer")) (EVar "carried"))) (DoLet false true (PVar "known") (ELam ((PVar "ids")) (ELam ((PVar "sets")) (ELam ((PVar "id")) (ELam (PWild) (EBinOp "||" (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "ids")) (EApp (EApp (EVar "anyList") (EApp (EVar "IdMap.has") (EVar "id"))) (EVar "sets")))))))) (DoLet false false (PVar "named") (ERecordCreate "LeftIndices" ((fa "liRows" (EApp (EApp (EVar "IdMap.filterWithKey") (EApp (EApp (EVar "known") (EFieldAccess (EVar "own") "liRows")) (EVar "rows"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "effectCells") (EVar "t")) (EVar "acc")))) (EVar "Map.empty")) (EVar "carried")))) (fa "liAuths" (EApp (EApp (EVar "IdMap.filterWithKey") (EApp (EApp (EVar "known") (EFieldAccess (EVar "own") "liAuths")) (EVar "auths"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EVar "acc")))) (EVar "Map.empty")) (EVar "carried"))))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "cell")) (EApp (EApp (EApp (EVar "closeVariables") (EVar "mctx")) (EApp (EApp (EVar "EffRow") (EListLit)) (EVar "None"))) (EApp (EVar "TEff") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "cell"))))))) (EApp (EVar "IdMap.values") (EFieldAccess (EVar "own") "liRows")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "cell")) (EApp (EApp (EApp (EVar "closeVariables") (EVar "mctx")) (EApp (EApp (EVar "EffRow") (EListLit)) (EVar "None"))) (EApp (EVar "TAuth") (EApp (EVar "AVar") (EVar "cell")))))) (EApp (EVar "IdMap.values") (EFieldAccess (EVar "own") "liAuths")))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EVar "quantifyingIndices") (EVar "named"))) (EVar "schemes")))))))))
(DTypeSig false "quantifyingIndices" (TyFun (TyCon "LeftIndices") (TyFun (TyCon "Scheme") (TyCon "Scheme"))))
(DFunDef false "quantifyingIndices" (PWild (PAs "sch" (PCon "Forall" (PList) PWild PWild PWild PWild PWild))) (EVar "sch"))
(DFunDef false "quantifyingIndices" ((PVar "named") (PCon "Forall" (PVar "ids") (PVar "rows") (PVar "auths") (PVar "kept") (PVar "force") (PVar "body"))) (EBlock (DoLet false true (PVar "more") (ELam ((PVar "own")) (ELam ((PVar "cells")) (EBinOp "++" (EVar "own") (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "own"))))) (EApp (EVar "IdMap.keys") (EVar "cells"))))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EVar "ids")) (EApp (EApp (EVar "more") (EVar "rows")) (EFieldAccess (EVar "named") "liRows"))) (EApp (EApp (EVar "more") (EVar "auths")) (EFieldAccess (EVar "named") "liAuths"))) (EVar "kept")) (EVar "force")) (EVar "body")))))
(DTypeSig false "schemeRowIds" (TyFun (TyCon "Scheme") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "schemeRowIds" ((PCon "Forall" PWild (PVar "rows") PWild PWild PWild PWild)) (EVar "rows"))
(DTypeSig false "schemeAuthIds" (TyFun (TyCon "Scheme") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "schemeAuthIds" ((PCon "Forall" PWild PWild (PVar "auths") PWild PWild PWild)) (EVar "auths"))
(DTypeSig false "indexedGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "indexedGoals" ((PVar "mctx") (PVar "outer") (PVar "goals")) (EBinOp "|>" (EBinOp "|>" (EVar "goals") (EApp (EMethodRef "map") (ELam ((PVar "o")) (ETuple (EVar "o") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))))) (EApp (EVar "filterList") (ELam ((PTuple PWild (PVar "args"))) (EApp (EVar "not") (EApp (EVar "namesNone") (EApp (EApp (EApp (EVar "ownIndices") (EVar "mctx")) (EVar "outer")) (EVar "args"))))))))
(DTypeSig true "goalsReachingOut" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "UObligation")))))))
(DFunDef false "goalsReachingOut" ((PVar "heads") (PVar "mctx") (PVar "outer") (PVar "goals")) (EBlock (DoLet false false (PVar "typed") (EApp (EApp (EMethodRef "map") (ELam ((PVar "o")) (ETuple (EVar "o") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))))) (EVar "goals"))) (DoLet false false (PVar "quantified") (EApp (EVar "IdMap.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "id")) (ETuple (EVar "id") (ELit LUnit)))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "heads"))))) (DoLet false false (PVar "older") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "id") (PVar "level"))) (EIf (EBinOp "&&" (EBinOp "<=" (EVar "level") (EVar "outer")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "quantified")))) (EApp (EVar "Some") (ETuple (EVar "id") (ELit LUnit))) (EVar "None")))) (EApp (EApp (EDictApp "flatMap") (EBinOp ">>" (EVar "snd") (EApp (EDictApp "flatMap") (EVar "monoUnboundVarLevels")))) (EVar "typed")))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "older")) (EListLit) (EBlock (DoLet false false (PVar "reached") (EApp (EApp (EApp (EVar "connectedIds") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EVar "IdMap.fromList") (EVar "older"))) (EVar "goals"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EVar "typed") (EApp (EVar "filterList") (ELam ((PTuple PWild (PVar "args"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "reached")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args")))))) (EApp (EMethodRef "map") (EVar "fst")))))))))
(DTypeSig false "quantifiedByAll" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "quantifiedByAll" (PWild (PList)) (EVar "Map.empty"))
(DFunDef false "quantifiedByAll" ((PVar "outer") (PCons (PVar "first") (PVar "rest"))) (EBlock (DoLet false true (PVar "own") (ELam ((PVar "t")) (EApp (EVar "IdMap.fromList") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "id") (PVar "level"))) (EIf (EBinOp ">" (EVar "level") (EVar "outer")) (EApp (EVar "Some") (ETuple (EVar "id") (ELit LUnit))) (EVar "None")))) (EApp (EVar "monoUnboundVarLevels") (EVar "t")))))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "IdMap.intersection") (EVar "acc")) (EApp (EVar "own") (EVar "t"))))) (EApp (EVar "own") (EVar "first"))) (EVar "rest")))))
(DTypeSig false "noneLeft" (TyCon "LeftIndices"))
(DFunDef false "noneLeft" () (ERecordCreate "LeftIndices" ((fa "liRows" (EVar "Map.empty")) (fa "liAuths" (EVar "Map.empty")))))
(DTypeSig false "namesNone" (TyFun (TyCon "LeftIndices") (TyCon "Bool")))
(DFunDef false "namesNone" ((PVar "left")) (EBinOp "&&" (EApp (EVar "IdMap.isEmpty") (EFieldAccess (EVar "left") "liRows")) (EApp (EVar "IdMap.isEmpty") (EFieldAccess (EVar "left") "liAuths"))))
(DTypeSig true "ownIndices" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "LeftIndices")))))
(DFunDef false "ownIndices" ((PVar "mctx") (PVar "outer") (PVar "args")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "effectCells") (EVar "t")) (EVar "acc")))) (EVar "Map.empty")) (EVar "args"))) (DoLet false false (PVar "auths") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EVar "acc")))) (EVar "Map.empty")) (EVar "args"))) (DoLet false true (PVar "owned") (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EApp (EVar "ownsLevel") (EVar "outer")) (EApp (EVar "effvarLevel") (EVar "cell"))) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidEffvarsRef") "value")))))) (DoExpr (ERecordCreate "LeftIndices" ((fa "liRows" (EApp (EApp (EMethodRef "filter") (EVar "owned")) (EVar "rows"))) (fa "liAuths" (EApp (EApp (EMethodRef "filter") (EApp (EApp (EVar "ownsAuthority") (EVar "mctx")) (EVar "outer"))) (EVar "auths"))))))))
(DTypeSig false "ownsAuthority" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool")))))
(DFunDef false "ownsAuthority" ((PVar "mctx") (PVar "outer") (PVar "cell")) (EBinOp "&&" (EApp (EApp (EVar "ownsLevel") (EVar "outer")) (EApp (EVar "authvarLevel") (EVar "cell"))) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef") "value")))))
(DTypeSig false "ownsLevel" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "ownsLevel" ((PVar "outer") (PVar "level")) (EBinOp "&&" (EBinOp ">" (EVar "level") (EVar "outer")) (EApp (EVar "not") (EApp (EVar "isClosedLevel") (EVar "level")))))
(DTypeSig false "withRelatedAuths" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "LeftIndices") (TyCon "LeftIndices")))))
(DFunDef false "withRelatedAuths" ((PVar "mctx") (PVar "outer") (PVar "left")) (EIf (EApp (EVar "IdMap.isEmpty") (EFieldAccess (EVar "left") "liAuths")) (EVar "left") (EIf (EVar "otherwise") (ERecordUpdate (EVar "left") ((fa "liAuths" (EApp (EApp (EApp (EVar "EffectSolver.relatedAuths") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EFieldAccess (EVar "left") "liAuths")) (EApp (EApp (EVar "ownsAuthority") (EVar "mctx")) (EVar "outer")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "withoutDeclared" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "LeftIndices") (TyCon "LeftIndices")))))
(DFunDef false "withoutDeclared" ((PVar "mctx") (PVar "outer") (PVar "left")) (EIf (EApp (EVar "namesNone") (EVar "left")) (EVar "left") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "cells") (EFieldAccess (EVar "mctx") "mcCells")) (DoLet false true (PVar "rowDeclared") (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EApp (EVar "ownsLevel") (EVar "outer")) (EApp (EVar "effvarLevel") (EVar "cell"))) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EVar "cells") "rigidEffvarsRef") "value"))))) (DoLet false true (PVar "authDeclared") (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EApp (EVar "ownsLevel") (EVar "outer")) (EApp (EVar "authvarLevel") (EVar "cell"))) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EVar "cells") "rigidAuthvarsRef") "value"))))) (DoLet false false (PTuple (PVar "rows") (PVar "auths")) (EApp (EApp (EApp (EVar "EffectSolver.aboveDeclared") (EFieldAccess (EVar "cells") "effectSummaries")) (EVar "rowDeclared")) (EVar "authDeclared"))) (DoExpr (ERecordCreate "LeftIndices" ((fa "liRows" (EApp (EApp (EVar "IdMap.difference") (EFieldAccess (EVar "left") "liRows")) (EVar "rows"))) (fa "liAuths" (EApp (EApp (EVar "IdMap.difference") (EFieldAccess (EVar "left") "liAuths")) (EVar "auths"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "lowerIndices" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "LeftIndices") (TyCon "LeftIndices")))))
(DFunDef false "lowerIndices" ((PVar "mctx") (PVar "outer") (PVar "left")) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "cell")) (EApp (EApp (EApp (EVar "lowerRowLevels") (EVar "mctx")) (EVar "outer")) (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "cell")))))) (EApp (EVar "IdMap.values") (EFieldAccess (EVar "left") "liRows")))) (DoExpr (EApp (EApp (EDictApp "each") (EBinOp "<<" (EApp (EApp (EVar "lowerAuthLevels") (EVar "mctx")) (EVar "outer")) (EVar "AVar"))) (EApp (EVar "IdMap.values") (EFieldAccess (EVar "left") "liAuths")))) (DoExpr (EApp (EApp (EVar "EffectSolver.leaveChoices") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EFieldAccess (EVar "left") "liRows"))) (DoExpr (EVar "left"))))
(DTypeSig true "leavingIndices" (TyFun (TyCon "LeftIndices") (TyFun (TyCon "ScopeRoles") (TyCon "ScopeRoles"))))
(DFunDef false "leavingIndices" ((PVar "left") (PVar "roles")) (EBlock (DoLet false true (PVar "ids") (ELam ((PVar "cells")) (EApp (EApp (EMethodRef "map") (ELam (PWild) (ELit LUnit))) (EVar "cells")))) (DoExpr (ERecordUpdate (EVar "roles") ((fa "rlOutward" (EApp (EApp (EVar "IdMap.union") (EApp (EVar "ids") (EFieldAccess (EVar "left") "liAuths"))) (EFieldAccess (EVar "roles") "rlOutward"))) (fa "rlOutwardRows" (EApp (EApp (EVar "IdMap.union") (EApp (EVar "ids") (EFieldAccess (EVar "left") "liRows"))) (EFieldAccess (EVar "roles") "rlOutwardRows"))))))))
(DTypeSig true "finishEffectSummaryScopeKeeping" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "GroupCtx")) (TyFun (TyCon "ScopeRoles") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "AuthResidual")))))))))
(DFunDef false "finishEffectSummaryScopeKeeping" ((PVar "mctx") (PVar "group") (PVar "roles") (PVar "retained") (PVar "borrowed")) (EBlock (DoExpr (EApp (EApp (EVar "settleOpenScopeQualifiers") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "outcome") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "EffectSolver.closeSummaryScope") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidEffvarsRef") "value")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef") "value")) (EVar "roles")) (EVar "retained")) (EVar "borrowed")) (EApp (EVar "summaryEscape") (EFieldAccess (EVar "mctx") "mcGraph"))) (EApp (EVar "joinCellOf") (EFieldAccess (EVar "mctx") "mcGraph"))) (EApp (EVar "freshEffvarAt") (EFieldAccess (EVar "mctx") "mcGraph"))) (EApp (EVar "widenOpenedFor") (EVar "mctx")))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "noteWholeLabel") (EVar "mctx"))) (EFieldAccess (EVar "outcome") "esoWidened"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "noteUnheld") (EVar "mctx"))) (EFieldAccess (EVar "outcome") "esoUnheld"))) (DoExpr (EApp (EApp (EVar "settleWholeLabelReads") (EVar "mctx")) (ELam ((PVar "fn")) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "fn")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigTyMapRef") "value")) (EBinOp "&&" (EApp (EVar "isNone") (EVar "group")) (EBinOp "/=" (EVar "fn") (ELit (LString "")))))))) (DoExpr (EApp (EApp (EApp (EVar "reportEffectSummaryFailures") (EVar "mctx")) (EVar "group")) (EFieldAccess (EVar "outcome") "esoFailures"))) (DoExpr (EApp (EApp (EVar "finishFileValueScope") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EVar "dropOpenSites") (EVar "mctx"))) (DoExpr (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PTuple (PVar "members") (PVar "w")) (PVar "acc")) (EBlock (DoLet false false (PVar "residual") (ERecordCreate "AuthResidual" ((fa "arLower" (EFieldAccess (EVar "w") "awLower")) (fa "arUpper" (EFieldAccess (EVar "w") "awUpper")) (fa "arExact" (EFieldAccess (EVar "w") "awExact"))))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "index")) (EApp (EApp (EApp (EVar "IdMap.insert") (EMethodRef "index")) (EBinOp "::" (EVar "residual") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EMethodRef "index")) (EVar "m"))))) (EVar "m")))) (EVar "acc")) (EVar "members")))))) (EVar "Map.empty")) (EFieldAccess (EVar "outcome") "esoResiduals")))))
(DTypeSig false "noteWholeLabel" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "AuthWanted") (TyCon "ObligationSite")) (TyCon "Unit"))))
(DFunDef false "noteWholeLabel" ((PVar "mctx") (PVar "w")) (EMatch (EFieldAccess (EVar "w") "awUpper") (arm (PCon "AVar" (PVar "cell")) () (EApp (EApp (EApp (EApp (EApp (EVar "keepWholeLabelRead") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "w") "awContext") "osFn")) (EApp (EApp (EVar "orElseLoc") (EFieldAccess (EFieldAccess (EVar "w") "awContext") "osLoc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EVar "cell")) (EFieldAccess (EVar "w") "awLower"))) (arm PWild () (ELit LUnit))))
(DTypeSig false "noteUnheld" (TyFun (TyCon "ModuleCtx") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "AuthWanted") (TyCon "ObligationSite"))) (TyCon "Unit"))))
(DFunDef false "noteUnheld" ((PVar "mctx") (PTuple (PVar "domain") (PVar "w"))) (EMatch (EFieldAccess (EVar "w") "awUpper") (arm (PCon "AVar" (PVar "cell")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keepUnheldRead") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "w") "awContext") "osFn")) (EApp (EApp (EVar "orElseLoc") (EFieldAccess (EFieldAccess (EVar "w") "awContext") "osLoc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EVar "cell")) (EFieldAccess (EVar "w") "awLower")) (EVar "domain"))) (arm PWild () (ELit LUnit))))
(DTypeSig false "wholeLabelNote" (TyFun (TyCon "WholeLabelRead") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "wholeLabelNote" ((PVar "read")) (EMatch (EFieldAccess (EVar "read") "wrWhy") (arm (PCon "Some" (PVar "why")) () (ETuple (EApp (EApp (EVar "authorityUnheldMsg") (EFieldAccess (EVar "read") "wrFn")) (EVar "why")) (EApp (EVar "authorityUnheldHelp") (EVar "why")))) (arm (PCon "None") () (ETuple (EApp (EApp (EVar "authorityWholeLabelMsg") (EFieldAccess (EVar "read") "wrFn")) (EFieldAccess (EVar "read") "wrOrder")) (EApp (EVar "authorityWholeLabelHelp") (EFieldAccess (EVar "read") "wrOrder"))))))
(DTypeSig false "settleWholeLabelReads" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyCon "Unit"))))
(DFunDef false "settleWholeLabelReads" ((PVar "mctx") (PVar "declared")) (EBlock (DoLet false false (PTuple (PVar "open") (PVar "reads")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "wholeLabelReads") "value")) (DoLet false true (PVar "stateOf") (ELam ((PVar "key")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "reads")) (arm (PCon "Some" (PVar "read")) () (EApp (EVar "readConfirmed") (EVar "read"))) (arm (PCon "None") () (EApp (EVar "Some") (EVar "False")))))) (DoLet false true (PVar "settle") (ELam ((PVar "acc")) (ELam ((PVar "key")) (EMatch (ETuple (EApp (EVar "stateOf") (EVar "key")) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "acc"))) (arm (PTuple (PCon "Some" (PCon "True")) (PCon "Some" (PVar "read"))) () (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ERecordUpdate (EVar "read") ((fa "wrDeclared" (EApp (EVar "Some") (EApp (EVar "declared") (EFieldAccess (EVar "read") "wrFn")))) (fa "wrAwaited" (EVar "None"))))) (EVar "acc"))) (arm (PTuple (PCon "Some" (PCon "False")) PWild) () (EApp (EApp (EVar "omDelete") (EVar "key")) (EVar "acc"))) (arm PWild () (EVar "acc")))))) (DoLet false false (PVar "settled") (EApp (EApp (EApp (EMethodRef "fold") (EVar "settle")) (EVar "reads")) (EVar "open"))) (DoLet false true (PVar "warn") (ELam ((PVar "key")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "settled")) (arm (PCon "Some" (PVar "read")) ((GBool (EBinOp "==" (EFieldAccess (EVar "read") "wrDeclared") (EApp (EVar "Some") (EVar "False"))))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchWarnings")) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "WAuthorityWholeLabel")) (ELit (LInt 2))) (EFieldAccess (EVar "read") "wrLoc")) (EApp (EVar "fst") (EApp (EVar "wholeLabelNote") (EVar "read")))) (EApp (EVar "Some") (EApp (EVar "snd") (EApp (EVar "wholeLabelNote") (EVar "read"))))) (EVar "None")) (EVar "TcAlone")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchWarnings") "value")))) (arm PWild () (ELit LUnit))))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "open")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "wholeLabelReads")) (ETuple (EApp (EApp (EMethodRef "filter") (ELam ((PVar "key")) (EApp (EVar "isNone") (EApp (EVar "stateOf") (EVar "key"))))) (EVar "open")) (EVar "settled")))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "warn")) (EApp (EVar "reverseL") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "key")) (EBinOp "==" (EApp (EVar "stateOf") (EVar "key")) (EApp (EVar "Some") (EVar "True"))))) (EVar "open")))))) (ELit LUnit)))))
(DTypeSig false "dropOpenSites" (TyFun (TyCon "ModuleCtx") (TyCon "Unit")))
(DFunDef false "dropOpenSites" ((PVar "mctx")) (EBlock (DoLet false false (PVar "solver") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (DoExpr (EIf (EApp (EVar "not") (EBinOp "||" (EApp (EVar "EffectSolver.hasSummaryScope") (EVar "solver")) (EApp (EVar "EffectSolver.owesRootRows") (EVar "solver")))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openRowSites")) (EListLit)) (ELit LUnit)))))
(DTypeSig true "scopeRolesOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "BindingRole") (TyCon "Mono"))) (TyCon "ScopeRoles")))
(DFunDef false "scopeRolesOf" ((PVar "members")) (ERecordCreate "ScopeRoles" ((fa "rlQuantified" (ELam (PWild) (EApp (EVar "quantifyingMembers") (EVar "members")))) (fa "rlOutward" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "role") (PVar "mono"))) (EMatch (EVar "role") (arm (PCon "RoleMonomorphic") () (EApp (EApp (EVar "authIdsIn") (EVar "mono")) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EVar "Map.empty")) (EVar "members"))) (fa "rlOutwardRows" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "role") (PVar "mono"))) (EMatch (EVar "role") (arm (PCon "RoleMonomorphic") () (EApp (EApp (EVar "effectRoots") (EVar "mono")) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EVar "Map.empty")) (EVar "members"))) (fa "rlTyped" (EApp (EVar "Some") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple PWild (PVar "mono"))) (EApp (EApp (EVar "authIdsIn") (EVar "mono")) (EVar "acc")))) (EVar "Map.empty")) (EVar "members")))) (fa "rlBindsMembers" (EVar "True")) (fa "rlMemberAuths" (ELam (PWild) (EApp (EApp (EMethodRef "map") (ELam ((PTuple PWild (PVar "mono"))) (EApp (EApp (EVar "authIdsIn") (EVar "mono")) (EVar "Map.empty")))) (EVar "members")))) (fa "rlRigidAfter" (EVar "None")))))
(DTypeSig false "quantifyingMembers" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "BindingRole") (TyCon "Mono"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "quantifyingMembers" ((PVar "members")) (EBlock (DoLet false true (PVar "quantified") (ELam ((PTuple (PVar "role") (PVar "mono"))) (EMatch (EVar "role") (arm (PCon "RoleQuantifies") () (EApp (EVar "IdMap.keys") (EApp (EApp (EVar "qualifierAuthIds") (EVar "mono")) (EVar "Map.empty")))) (arm PWild () (EListLit))))) (DoExpr (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PTuple (PVar "index") (PVar "member")) (PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "id")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (EBinOp "::" (EMethodRef "index") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "m"))))) (EVar "m")))) (EVar "acc")) (EApp (EVar "quantified") (EVar "member"))))) (EVar "Map.empty")) (EApp (EVar "indexed") (EVar "members"))))))
(DTypeSig true "finishValueEffectsKeeping" (TyFun (TyCon "DynCtx") (TyFun (TyFun (TyCon "Int") (TyCon "NumBoundaryDisposition")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Bool") (TyCon "Mono"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "AuthResidual")))))))
(DFunDef false "finishValueEffectsKeeping" ((PVar "dyn") (PVar "disposition") (PVar "generalizing")) (EBlock (DoLet false false (PVar "members") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "generalizes") (PVar "mono"))) (ETuple (EApp (EVar "localRole") (EVar "generalizes")) (EVar "mono")))) (EVar "generalizing"))) (DoLet false false (PVar "level") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "currentLevel") "value")) (DoExpr (EIf (EApp (EApp (EVar "anyList") (EVar "fst")) (EVar "generalizing")) (EApp (EApp (EVar "settlePendingJoins") (EVar "dyn")) (EVar "level")) (EApp (EApp (EVar "postponePendingJoins") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "level")))) (DoLet false false (PVar "monos") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "members"))) (DoLet false false (PVar "quantifying") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "filterList") (EVar "fst")) (EVar "generalizing")))) (DoExpr (EApp (EApp (EApp (EVar "settleOpenLocal") (EVar "dyn")) (EVar "disposition")) (EVar "monos"))) (DoLet false false (PVar "left") (EApp (EApp (EApp (EVar "leaveGoalIndices") (EFieldAccess (EVar "dyn") "dcModule")) (ELam (PWild PWild (PVar "goals")) (EVar "goals"))) (EVar "quantifying"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "finishEffectSummaryScopeKeeping") (EFieldAccess (EVar "dyn") "dcModule")) (EFieldAccess (EVar "dyn") "dcGroup")) (EApp (EApp (EVar "leavingIndices") (EVar "left")) (EApp (EVar "scopeRolesOf") (EVar "members")))) (EBinOp "|>" (EBinOp "|>" (EVar "monos") (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "mono")) (EApp (EApp (EVar "effectRoots") (EVar "mono")) (EVar "acc")))) (EVar "Map.empty"))) (EApp (EApp (EVar "retainCarriedRows") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "quantifying")))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "mono")) (EApp (EApp (EApp (EVar "borrowedEffectCells") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "mono")) (EVar "acc")))) (EVar "Map.empty")) (EVar "monos"))))))
(DTypeSig false "settleOpenLocal" (TyFun (TyCon "DynCtx") (TyFun (TyFun (TyCon "Int") (TyCon "NumBoundaryDisposition")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))
(DFunDef false "settleOpenLocal" ((PVar "dyn") (PVar "disposition") (PVar "members")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "openEffectScopes") "value") (arm (PCons (PVar "scope") PWild) () (EBlock (DoExpr (EApp (EApp (EVar "exitLevel") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "settleLocalBoundary") (EVar "dyn")) (EVar "disposition")) (EVar "members")) (EFieldAccess (EVar "scope") "oesImplObls")) (EFieldAccess (EVar "scope") "oesObls"))) (DoExpr (EApp (EApp (EVar "enterLevel") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))))) (arm (PList) () (ELit LUnit))))
(DTypeSig false "localRole" (TyFun (TyCon "Bool") (TyCon "BindingRole")))
(DFunDef false "localRole" ((PCon "True")) (EVar "RoleQuantifies"))
(DFunDef false "localRole" ((PCon "False")) (EVar "RoleMonomorphic"))
(DTypeSig true "reportEffectSummaryFailures" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "GroupCtx")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "SummaryFailure") (TyCon "ObligationSite"))) (TyCon "Unit")))))
(DFunDef false "reportEffectSummaryFailures" ((PVar "outer") (PVar "group") (PVar "failures")) (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "reportSummaryFailure") (EVar "outer")) (EVar "group"))) (EVar "failures")))
(DTypeSig true "closeModuleRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyCon "Unit")))))
(DFunDef false "closeModuleRows" ((PVar "mctx") (PVar "imported") (PVar "own")) (EBlock (DoExpr (EApp (EApp (EVar "settleWholeLabelReads") (EVar "mctx")) (ELam ((PVar "fn")) (EApp (EApp (EVar "omHasKey") (EVar "fn")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigTyMapRef") "value"))))) (DoLet false true (PVar "held") (ELam (PWild) (EApp (EVar "IdMap.unions") (EApp (EApp (EMethodRef "map") (EBinOp ">>" (EVar "snd") (EVar "unquantifiedRowIds"))) (EBinOp "++" (EVar "own") (EVar "imported")))))) (DoLet false false (PVar "failures") (EApp (EApp (EApp (EApp (EApp (EVar "EffectSolver.closeRootRows") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EVar "held")) (EVar "atomAtTop")) (EApp (EVar "summaryEscape") (EFieldAccess (EVar "mctx") "mcGraph"))) (EApp (EVar "joinCellOf") (EFieldAccess (EVar "mctx") "mcGraph")))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "failures")) (EBlock (DoLet false false (PVar "sites") (EApp (EVar "openSitesByBinding") (EVar "mctx"))) (DoExpr (EApp (EApp (EApp (EVar "reportEffectSummaryFailures") (EVar "mctx")) (EVar "None")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "atOpenSite") (EVar "mctx")) (EVar "sites"))) (EVar "failures"))))) (ELit LUnit)))))
(DTypeSig false "atOpenSite" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "EffRow") (TyCon "Loc")))) (TyFun (TyApp (TyCon "SummaryFailure") (TyCon "ObligationSite")) (TyApp (TyCon "SummaryFailure") (TyCon "ObligationSite"))))))
(DFunDef false "atOpenSite" ((PVar "mctx") (PVar "sites") (PVar "failure")) (EMatch (EApp (EApp (EApp (EVar "openSiteOf") (EVar "mctx")) (EVar "sites")) (EVar "failure")) (arm (PCon "None") () (EVar "failure")) (arm (PVar "at") () (ERecordUpdate (EVar "failure") ((fa "esfContext" (ERecordUpdate (EFieldAccess (EVar "failure") "esfContext") ((fa "osLoc" (EVar "at"))))))))))
(DTypeSig false "reportSummaryFailure" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "GroupCtx")) (TyFun (TyApp (TyCon "SummaryFailure") (TyCon "ObligationSite")) (TyCon "Unit")))))
(DFunDef false "reportSummaryFailure" ((PVar "outer") (PVar "group") (PVar "failure")) (EBlock (DoLet false false (PVar "fn") (EFieldAccess (EFieldAccess (EVar "failure") "esfContext") "osFn")) (DoLet false false (PVar "mctx") (EApp (EApp (EVar "mctxAt") (EApp (EApp (EVar "orElseLoc") (EApp (EApp (EApp (EApp (EVar "effectSiteOf") (EVar "outer")) (EFieldAccess (EVar "failure") "esfContext")) (EFieldAccess (EVar "failure") "esfLabel")) (EApp (EVar "failureBound") (EVar "failure")))) (EFieldAccess (EFieldAccess (EVar "failure") "esfContext") "osLoc"))) (EVar "outer"))) (DoExpr (EMatch (EFieldAccess (EVar "failure") "esfAuthority") (arm (PCon "Some" (PTuple (PVar "lo") (PVar "hi"))) () (EIf (EBinOp "||" (EApp (EApp (EVar "mentionsEscaped") (EVar "mctx")) (EVar "lo")) (EApp (EApp (EVar "mentionsEscaped") (EVar "mctx")) (EVar "hi"))) (ELit LUnit) (EIf (EFieldAccess (EVar "failure") "esfExact") (EApp (EApp (EApp (EApp (EApp (EVar "reportIndexFailure") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "failure") "esfContext") "osCovering")) (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "lo")) (EVar "hi")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TAuthority")) (EFieldAccess (EVar "mctx") "mcLoc")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "authorityFailureMsg") (EVar "mctx")) (EVar "fn")) (EFieldAccess (EVar "failure") "esfLabel")) (EFieldAccess (EVar "failure") "esfResidualOf")) (EVar "lo")) (EVar "hi")) (EFieldAccess (EVar "failure") "esfWrittenUpper")))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rowFailureReportedRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "fn")) (ELit LUnit)) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rowFailureReportedRef") "value")))) (DoExpr (EApp (EApp (EApp (EVar "reportRowFailure") (EVar "mctx")) (EVar "group")) (EVar "failure")))))))))
(DTypeSig false "failureBound" (TyFun (TyApp (TyCon "SummaryFailure") (TyCon "ObligationSite")) (TyApp (TyCon "Option") (TyCon "Authority"))))
(DFunDef false "failureBound" ((PVar "failure")) (EMatch (EFieldAccess (EVar "failure") "esfAuthority") (arm (PCon "Some" (PTuple PWild (PVar "hi"))) () (EApp (EVar "Some") (EVar "hi"))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "failure") "esfLabel")) (ELam ((PVar "label")) (EApp (EApp (EMethodRef "map") (EVar "atomAuth")) (EApp (EApp (EVar "findAtom") (EVar "label")) (EApp (EVar "fst") (EApp (EVar "rowFlat") (EFieldAccess (EVar "failure") "esfUpper"))))))))))
(DTypeSig false "signatureRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "GroupCtx")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "Option") (TyCon "String"))))))))))
(DFunDef false "signatureRow" ((PVar "mctx") (PVar "group") (PVar "fn") (PVar "escaping") (PVar "upper")) (EApp (EApp (EVar "$core.andThen") (EVar "group")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "fn")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigTyMapRef") "value"))) (ELam ((PVar "written")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupAssoc") (EVar "fn")) (EFieldAccess (EFieldAccess (EVar "ctx") "gcBodyRows") "value"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "spine") (PVar "body")) () (ELet false (PVar "declared") (EApp (EApp (EVar "declaredEffects") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "spine")) (ELet false (PVar "walked") (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "entry")) (EBinOp "==" (EFieldAccess (EVar "entry") "peMember") (EVar "fn")))) (EFieldAccess (EFieldAccess (EVar "ctx") "gcPendingEscapes") "value")) (arm (PCon "Some" (PVar "found")) () (EFieldAccess (EVar "found") "peExtras")) (arm (PCon "None") () (EListLit))) (ELet false (PVar "solved") (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EVar "effrowLabels") (EVar "body"))) (EVar "declared")) (ELet false (PVar "extras") (EBinOp "++" (EVar "walked") (EVar "solved")) (ELet false (PVar "unread") (EApp (EApp (EVar "lessDeferred") (EApp (EApp (EVar "deferredOf") (EVar "ctx")) (EVar "fn"))) (EVar "escaping")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "unread")) (EVar "extras"))) (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "upper")) (EVar "declared")))) (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "declared")) (EVar "upper")))) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "declared")) (EApp (EVar "not") (EApp (EApp (EVar "writesEffects") (EVar "mctx")) (EVar "written"))))) (EApp (EVar "Some") (ETuple (EVar "declared") (EApp (EApp (EVar "passedRow") (EVar "mctx")) (EVar "spine")))) (EVar "None"))))))))))))))))
(DTypeSig false "passedRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "passedRow" ((PVar "mctx") (PVar "spine")) (EMatch (ETuple (EApp (EVar "declaredEffectTail") (EVar "spine")) (EApp (EVar "dedup") (EApp (EApp (EVar "declaredArgEffNames") (EVar "mctx")) (EVar "spine")))) (arm (PTuple (PList) (PList (PVar "name"))) () (EApp (EVar "Some") (EVar "name"))) (arm PWild () (EVar "None"))))
(DTypeSig false "deferredOf" (TyFun (TyCon "GroupCtx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))))
(DFunDef false "deferredOf" ((PVar "ctx") (PVar "fn")) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EApp (EApp (EVar "filterList") (ELam ((PVar "entry")) (EBinOp "==" (EApp (EVar "fst") (EVar "entry")) (EVar "fn")))) (EFieldAccess (EFieldAccess (EVar "ctx") "gcDeferredEscapes") "value"))))
(DTypeSig false "lessDeferred" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom")))))
(DFunDef false "lessDeferred" ((PList) (PVar "escaping")) (EVar "escaping"))
(DFunDef false "lessDeferred" ((PVar "deferred") (PVar "escaping")) (EApp (EApp (EVar "filterList") (ELam ((PVar "atom")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "seen")) (EBinOp "==" (EApp (EVar "atomKey") (EVar "seen")) (EApp (EVar "atomKey") (EVar "atom"))))) (EVar "deferred"))))) (EVar "escaping")))
(DTypeSig false "reportRowLeak" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "GroupCtx")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "Unit")))))))
(DFunDef false "reportRowLeak" ((PVar "mctx") (PVar "group") (PVar "fn") (PVar "escaping") (PVar "upper")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "signatureRow") (EVar "mctx")) (EVar "group")) (EVar "fn")) (EVar "escaping")) (EVar "upper")) (arm (PCon "Some" (PTuple (PVar "declared") (PVar "passed"))) () (EBlock (DoLet false false (PVar "here") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (DoLet false false (PVar "help") (EApp (EApp (EApp (EApp (EApp (EVar "signatureRowHelp") (EVar "here")) (EVar "fn")) (EVar "declared")) (EVar "escaping")) (EVar "passed"))) (DoLet false false (PVar "cause") (EApp (EApp (EApp (EVar "wholeLabelCause") (EVar "mctx")) (EVar "fn")) (EVar "escaping"))) (DoLet false false (PVar "leak") (EApp (EApp (EApp (EVar "effectLeakMsg") (EVar "mctx")) (EVar "upper")) (EVar "escaping"))) (DoLet false false (PVar "both") (EIf (EBinOp "==" (EVar "cause") (ELit (LString ""))) (EVar "help") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "help"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "cause"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelp") (EVar "mctx")) (EVar "TEffectLeak")) (EVar "leak")) (EVar "both"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "effectLeakIn") (EVar "mctx")) (EVar "fn")) (EVar "escaping")) (EVar "upper")))))
(DTypeSig false "reportRowFailure" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "GroupCtx")) (TyFun (TyApp (TyCon "SummaryFailure") (TyCon "ObligationSite")) (TyCon "Unit")))))
(DFunDef false "reportRowFailure" ((PVar "mctx") (PVar "group") (PVar "failure")) (EBlock (DoLet false false (PTuple (PVar "upper") (PVar "upperCells")) (EApp (EVar "rowFlat") (EFieldAccess (EVar "failure") "esfUpper"))) (DoLet false false (PVar "escaping") (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EVar "fst") (EApp (EVar "rowFlat") (EFieldAccess (EVar "failure") "esfLower")))) (EVar "upper"))) (DoLet false false (PVar "names") (EApp (EApp (EVar "declaredRowNames") (EVar "group")) (EFieldAccess (EFieldAccess (EVar "failure") "esfContext") "osFn"))) (DoExpr (EIf (EFieldAccess (EVar "failure") "esfExact") (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "ppEachShared") (EApp (EVar "Ref") (EVar "names"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EListLit (EApp (EVar "TEff") (EFieldAccess (EVar "failure") "esfLower")) (EApp (EVar "TEff") (EFieldAccess (EVar "failure") "esfUpper"))))) (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TEffectIndexMismatch")) (EBinOp "++" (EBinOp "++" (ELit (LString "effect index mismatch: ")) (EApp (EApp (EVar "joinWith") (ELit (LString " vs "))) (EVar "rows"))) (ELit (LString "; an effect row in a type argument is invariant, so write the same row on both sides")))))) (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "escaping")) (EApp (EVar "isEmptyL") (EVar "upperCells"))) (EApp (EApp (EApp (EApp (EApp (EVar "reportRowLeak") (EVar "mctx")) (EVar "group")) (EFieldAccess (EFieldAccess (EVar "failure") "esfContext") "osFn")) (EVar "escaping")) (EVar "upper")) (EBlock (DoLet false false (PVar "fn") (EFieldAccess (EFieldAccess (EVar "failure") "esfContext") "osFn")) (DoLet false false (PVar "storesFunction") (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "escaping")) (EApp (EVar "isEmptyL") (EVar "upper"))) (EApp (EVar "isEmptyL") (EVar "upperCells")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelp") (EVar "mctx")) (EVar "TEffectLaunder")) (EApp (EApp (EApp (EVar "effectInclusionMsg") (EVar "fn")) (EVar "escaping")) (EApp (EApp (EApp (EVar "ppEachShared") (EApp (EVar "Ref") (EVar "names"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EListLit (EApp (EVar "TEff") (EFieldAccess (EVar "failure") "esfLower")) (EApp (EVar "TEff") (EFieldAccess (EVar "failure") "esfUpper")))))) (EIf (EVar "storesFunction") (EApp (EVar "storedFunctionHelp") (EVar "fn")) (ELit (LString ""))))))))) (DoExpr (ELit LUnit))))
(DTypeSig false "declaredRowNames" (TyFun (TyApp (TyCon "Option") (TyCon "GroupCtx")) (TyFun (TyCon "String") (TyCon "TypeNames"))))
(DFunDef false "declaredRowNames" ((PVar "group") (PVar "fn")) (EBlock (DoLet false false (PVar "declared") (EApp (EApp (EVar "$core.andThen") (EVar "group")) (ELam ((PVar "ctx")) (EApp (EApp (EVar "lookupAssoc") (EVar "fn")) (EFieldAccess (EVar "ctx") "gcDeclared"))))) (DoExpr (EApp (EVar "typeNamesOf") (EApp (EApp (EMethodRef "filterMap") (EVar "declaredRowName")) (EApp (EApp (EVar "optionOr") (EListLit)) (EVar "declared")))))))
(DTypeSig false "declaredRowName" (TyFun (TyTuple (TyCon "String") (TyCon "Mono")) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String")))))
(DFunDef false "declaredRowName" ((PTuple (PVar "name") (PCon "TEff" (PVar "row")))) (EMatch (EApp (EVar "rowFlat") (EVar "row")) (arm (PTuple (PList) (PList (PVar "cell"))) () (EApp (EVar "Some") (ETuple (EApp (EVar "effvarNameKey") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "name")))) (arm PWild () (EVar "None"))))
(DFunDef false "declaredRowName" (PWild) (EVar "None"))
(DTypeSig true "borrowedEffectCells" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar")))))))
(DFunDef false "borrowedEffectCells" ((PVar "mctx") (PVar "mono") (PVar "cells")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "input")) (EApp (EApp (EVar "effectCells") (EVar "input")) (EVar "acc")))) (EVar "cells")) (EApp (EApp (EVar "producedInputTypes") (EApp (EVar "producedSlotCovariants") (EVar "mctx"))) (EVar "mono"))))
(DData Abstract "EffectContract" () ((variant "EffectContract" (ConNamed (field "ecRigidRows" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "ecRigidAuths" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "ecForce" (TyCon "EffRow")) (field "ecValue" (TyCon "Mono"))))) ())
(DTypeSig true "beginEffectContract" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "Mono") (TyCon "EffectContract")))))
(DFunDef false "beginEffectContract" ((PVar "mctx") (PVar "force") (PVar "value")) (EBlock (DoLet false false (PVar "saved") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidEffvarsRef") "value")) (DoLet false false (PVar "savedAuths") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef") "value")) (DoExpr (EApp (EApp (EVar "beginEffectSummaryScope") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidEffvarsRef")) (EApp (EApp (EVar "effectRoots") (EVar "value")) (EApp (EApp (EVar "effectRowRoots") (EVar "force")) (EVar "saved"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef")) (EApp (EApp (EVar "authRoots") (EVar "value")) (EApp (EApp (EVar "authRowRoots") (EVar "force")) (EVar "savedAuths"))))) (DoExpr (ERecordCreate "EffectContract" ((fa "ecRigidRows" (EVar "saved")) (fa "ecRigidAuths" (EVar "savedAuths")) (fa "ecForce" (EVar "force")) (fa "ecValue" (EVar "value")))))))
(DTypeSig true "finishEffectContract" (TyFun (TyCon "DynCtx") (TyFun (TyCon "EffectContract") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))
(DFunDef false "finishEffectContract" ((PVar "dyn") (PVar "contract") (PVar "heads")) (EBlock (DoExpr (EApp (EApp (EVar "resolvePendingJoins") (EVar "dyn")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "currentLevel") "value"))) (DoLet false false (PVar "left") (EApp (EApp (EApp (EVar "leaveGoalIndices") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "goalsReachingOut") (EVar "heads"))) (EListLit))) (DoLet false false PWild (EApp (EApp (EApp (EApp (EApp (EVar "finishEffectSummaryScopeKeeping") (EFieldAccess (EVar "dyn") "dcModule")) (EFieldAccess (EVar "dyn") "dcGroup")) (EApp (EApp (EVar "leavingIndices") (EVar "left")) (ERecordUpdate (EApp (EVar "valueScopeRoles") (EApp (EApp (EVar "authIdsIn") (EFieldAccess (EVar "contract") "ecValue")) (EApp (EApp (EVar "authIdsIn") (EApp (EVar "TEff") (EFieldAccess (EVar "contract") "ecForce"))) (EVar "Map.empty")))) ((fa "rlRigidAfter" (EApp (EVar "Some") (EFieldAccess (EVar "contract") "ecRigidAuths"))))))) (EVar "Map.empty")) (EVar "Map.empty"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "rigidEffvarsRef")) (EFieldAccess (EVar "contract") "ecRigidRows"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "rigidAuthvarsRef")) (EFieldAccess (EVar "contract") "ecRigidAuths")))))
(DTypeSig true "checkUndeterminedRetEffVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "checkUndeterminedRetEffVars" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "checkUndeterminedRetEffVars" ((PVar "mctx") (PCons (PVar "d") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "checkUndeterminedRetEffVarsDecl") (EVar "mctx")) (EVar "d"))) (DoExpr (EApp (EApp (EVar "checkUndeterminedRetEffVars") (EVar "mctx")) (EVar "rest")))))
(DTypeSig false "checkUndeterminedRetEffVarsDecl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Decl") (TyCon "Unit"))))
(DFunDef false "checkUndeterminedRetEffVarsDecl" ((PVar "mctx") (PRec "DInterface" ((rf "name" None) (rf "typarams" None) (rf "typaramKinds" None) (rf "methods" None)) true)) (EApp (EApp (EApp (EApp (EVar "checkIfaceMethodEffs") (EVar "mctx")) (EVar "name")) (EApp (EApp (EApp (EVar "declGradedScope") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "typarams")) (EVar "typaramKinds"))) (EVar "methods")))
(DFunDef false "checkUndeterminedRetEffVarsDecl" ((PVar "mctx") (PCon "DTypeSig" PWild (PVar "n") (PVar "t") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkArgEffVarCoverage") (EVar "mctx")) (EVar "None")) (EListLit)) (EVar "n")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLoc") (EVar "t"))) (EApp (EVar "Some") (EVar "site")))) (EVar "t")))
(DFunDef false "checkUndeterminedRetEffVarsDecl" ((PVar "mctx") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "checkUndeterminedRetEffVarsDecl") (EVar "mctx")) (EVar "d")))
(DFunDef false "checkUndeterminedRetEffVarsDecl" ((PVar "_mctx") PWild) (ELit LUnit))
(DTypeSig false "checkIfaceMethodEffs" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyCon "Unit"))))))
(DFunDef false "checkIfaceMethodEffs" ((PVar "mctx") (PVar "iface") (PVar "scope") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "IfaceMethod" (PVar "mname") (PVar "mty") PWild (PVar "nameLoc")) (PVar "rest"))) (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLoc") (EVar "mty"))) (EVar "nameLoc"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "undeterminedRetEffVars") (EVar "mctx")) (EVar "scope")) (EVar "mty")) (arm (PList) () (ELit LUnit)) (arm (PVar "bad") () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TEffectUndetermined")) (EVar "at")) (EApp (EApp (EApp (EVar "effectUndeterminedMsg") (EVar "iface")) (EVar "mname")) (EVar "bad")))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkArgEffVarCoverage") (EVar "mctx")) (EApp (EVar "Some") (EVar "iface"))) (EVar "scope")) (EVar "mname")) (EVar "at")) (EVar "mty"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "checkArgEffVarCoverage" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Ty") (TyCon "Unit"))))))))
(DFunDef false "checkArgEffVarCoverage" ((PVar "mctx") (PVar "iface") (PVar "scope") (PVar "mname") (PVar "at") (PVar "mty")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkArgEffVars") (EVar "mctx")) (EVar "iface")) (EVar "mname")) (EVar "at")) (EApp (EApp (EApp (EVar "methodEffArgOccs") (EVar "mctx")) (EVar "scope")) (EVar "mty"))) (EApp (EApp (EApp (EVar "methodEffRetOccs") (EVar "mctx")) (EVar "scope")) (EVar "mty"))) (EApp (EVar "dedup") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EApp (EVar "methodEffArgOccs") (EVar "mctx")) (EVar "scope")) (EVar "mty"))))))
(DTypeSig false "checkArgEffVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))))))))
(DFunDef false "checkArgEffVars" ((PVar "mctx") (PVar "iface") (PVar "mname") (PVar "at") (PVar "argOccs") (PVar "retOccs") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "v") (PVar "rest"))) (EBlock (DoLet false false (PVar "vrets") (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EBinOp "==" (EApp (EVar "fst") (EVar "o")) (EVar "v")))) (EVar "retOccs"))) (DoLet false false (PVar "vatoms") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EBinOp "==" (EApp (EVar "fst") (EVar "o")) (EVar "v")))) (EVar "argOccs")))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "vrets")) (EMatch (EVar "iface") (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TEffectArgUncovered")) (EVar "at")) (EApp (EApp (EApp (EVar "argOnlyEffVarMsg") (EVar "i")) (EVar "mname")) (EVar "v")))) (arm (PCon "None") () (ELit LUnit))) (EMatch (EApp (EApp (EApp (EVar "retOccsEscape") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "vatoms")) (EVar "vrets")) (arm (PList) () (ELit LUnit)) (arm (PVar "esc") () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TEffectArgUncovered")) (EVar "at")) (EApp (EApp (EApp (EApp (EVar "argAtomsMsgFor") (EVar "iface")) (EVar "mname")) (EVar "v")) (EVar "esc"))))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "retOccsEscape" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))) (TyApp (TyCon "List") (TyCon "Atom"))))))
(DFunDef false "retOccsEscape" ((PVar "gctx") (PVar "vatoms") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PTuple PWild (PVar "declAtoms")) (PVar "rest"))) (EIf (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EVar "atomsEscape") (EVar "gctx")) (EVar "vatoms")) (EVar "declAtoms"))) (EApp (EApp (EApp (EVar "atomsEscape") (EVar "gctx")) (EVar "vatoms")) (EVar "declAtoms")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "methodEffArgOccs" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom"))))))))
(DFunDef false "methodEffArgOccs" ((PVar "mctx") (PVar "scope") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "go") (EVar "t"))) (clause ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "go") (EVar "t"))) (clause ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "argPerformableOccs") (EVar "mctx")) (EVar "scope")) (EVar "True")) (EVar "a")) (EApp (EVar "go") (EVar "b")))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "occsOfTails" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom"))))))))
(DFunDef false "occsOfTails" ((PVar "gctx") (PVar "tails") (PVar "labels")) (EBlock (DoLet false false (PVar "atoms") (EApp (EApp (EVar "atomsOfWritten") (EVar "gctx")) (EVar "labels"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EVar "atoms")))) (EVar "tails")))))
(DTypeSig false "argPerformableOccs" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Bool") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))))))))
(DFunDef false "argPerformableOccs" ((PVar "mctx") (PVar "scope") (PVar "perf0") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PVar "perf") (PCon "TyEffect" (PVar "labels") (PVar "tails") (PVar "t"))) (EBinOp "++" (EIf (EVar "perf") (EApp (EApp (EApp (EVar "occsOfTails") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "tails")) (EVar "labels")) (EListLit)) (EApp (EApp (EVar "go") (EVar "perf")) (EVar "t")))) (clause ((PVar "perf") (PCon "TyRow" (PVar "labels") (PVar "tails") PWild)) (EIf (EVar "perf") (EApp (EApp (EApp (EVar "occsOfTails") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "tails")) (EVar "labels")) (EListLit))) (clause ((PVar "perf") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "go") (EApp (EVar "not") (EVar "perf"))) (EVar "a")) (EApp (EApp (EVar "go") (EVar "perf")) (EVar "b")))) (clause ((PVar "perf") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "argPerformableOccs") (EVar "mctx")) (EVar "scope")) (EVar "perf"))) (EVar "ts"))) (clause ((PVar "perf") (PCon "TyApp" (PVar "a") (PVar "b"))) (EMatch (EApp (EVar "tyAppSpine") (EApp (EApp (EVar "TyApp") (EVar "a")) (EVar "b"))) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "krowSlotOccs") (EVar "mctx")) (EVar "scope")) (EVar "perf")) (EVar "o")) (EVar "n")) (EVar "args"))) (arm (PTuple (PCon "TyVar" (PVar "h")) (PVar "args")) () (EApp (EApp (EApp (EApp (EApp (EVar "krowSlotVarOccs") (EVar "mctx")) (EVar "scope")) (EVar "perf")) (EVar "h")) (EVar "args"))) (arm PWild () (EBinOp "++" (EApp (EApp (EVar "go") (EVar "perf")) (EVar "a")) (EApp (EApp (EVar "go") (EVar "perf")) (EVar "b")))))) (clause ((PVar "perf") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "go") (EVar "perf")) (EVar "t"))) (clause ((PVar "perf") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EVar "go") (EVar "perf")) (EVar "t"))) (clause ((PVar "perf") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EVar "go") (EVar "perf")) (EVar "t"))) (clause (PWild (POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyAuth" PWild PWild))) (EListLit)))) (EApp (EApp (EVar "go") (EVar "perf0")) (EVar "x0"))))
(DTypeSig false "krowSlotOccs" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Bool") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))))))))))
(DFunDef false "krowSlotOccs" ((PVar "mctx") (PVar "scope") (PVar "perf") (PVar "o") (PVar "n") (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "appliedKinds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (EVar "args")) (arm (PCon "Some" (PVar "kinds")) () (EBinOp "++" (EIf (EVar "perf") (EApp (EApp (EApp (EApp (EVar "krowArgVarAtoms") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "kinds")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "paramRowAtomsOf") (EVar "mctx")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))))) (EVar "args")) (EListLit)) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "argPerformableOccs") (EVar "mctx")) (EVar "scope")) (EVar "perf"))) (EVar "args")))) (arm PWild () (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "argPerformableOccs") (EVar "mctx")) (EVar "scope")) (EVar "perf"))) (EVar "args")))))
(DTypeSig false "krowSlotVarOccs" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom"))))))))))
(DFunDef false "krowSlotVarOccs" ((PVar "mctx") (PVar "scope") (PVar "perf") (PVar "h") (PVar "args")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "h")) (EVar "scope")) (arm (PCon "Some" (PVar "kinds")) ((GBool (EBinOp "<=" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EVar "kinds"))))) (EBinOp "++" (EIf (EVar "perf") (EApp (EApp (EApp (EApp (EVar "krowArgVarAtoms") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "kinds")) (EListLit)) (EVar "args")) (EListLit)) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "argPerformableOccs") (EVar "mctx")) (EVar "scope")) (EVar "perf"))) (EVar "args")))) (arm PWild () (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "argPerformableOccs") (EVar "mctx")) (EVar "scope")) (EVar "perf"))) (EVar "args")))))
(DTypeSig false "methodEffRetOccs" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom"))))))))
(DFunDef false "methodEffRetOccs" ((PVar "mctx") (PVar "scope") (PVar "t0")) (ELetGroup ((lgb "go" (clause ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "go") (EVar "t"))) (clause ((PCon "TyEffect" (PVar "labels") (PVar "tails") (PVar "t"))) (EBinOp "++" (EApp (EApp (EApp (EVar "occsOfTails") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "tails")) (EVar "labels")) (EApp (EVar "go") (EVar "t")))) (clause ((PCon "TyFun" PWild (PVar "b"))) (EApp (EVar "go") (EVar "b"))) (clause ((PVar "t")) (EBlock (DoLet false false (PVar "occs") (EApp (EApp (EVar "effVarOccAtoms") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "t"))) (DoExpr (EBinOp "++" (EVar "occs") (EApp (EApp (EVar "filterList") (ELam ((PVar "o2")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "o")) (EBinOp "==" (EApp (EVar "fst") (EVar "o")) (EApp (EVar "fst") (EVar "o2"))))) (EVar "occs"))))) (EApp (EApp (EApp (EVar "rowArgAtomsIn") (EVar "mctx")) (EVar "scope")) (EVar "t"))))))))) (EApp (EVar "go") (EVar "t0"))))
(DTypeSig false "undeterminedRetEffVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "undeterminedRetEffVars" ((PVar "mctx") (PVar "scope") (PVar "sig")) (EBlock (DoLet false false (PVar "args") (EApp (EVar "methodArgs") (EVar "sig"))) (DoLet false false (PVar "argCarried") (EApp (EVar "dedup") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "effTailNames")) (EVar "args")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "rowArgNamesIn") (EVar "mctx")) (EVar "scope"))) (EVar "args"))))) (DoLet false false (PVar "retTail") (EApp (EVar "dedup") (EApp (EVar "effTailNames") (EApp (EVar "methodRet") (EVar "sig"))))) (DoExpr (EApp (EApp (EVar "removeAllS") (EVar "argCarried")) (EVar "retTail")))))
(DTypeSig false "methodRet" (TyFun (TyCon "Ty") (TyCon "Ty")))
(DFunDef false "methodRet" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "methodRet") (EVar "t")))
(DFunDef false "methodRet" ((PCon "TyFun" PWild (PVar "b"))) (EApp (EVar "methodRet") (EVar "b")))
(DFunDef false "methodRet" ((PVar "t")) (EVar "t"))
(DTypeSig false "bodySpine" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Ty") (TyCon "Ty")))))
(DFunDef false "bodySpine" ((PVar "mctx") (PVar "arity") (PVar "ty")) (EMatch (EApp (EApp (EVar "expandAliasHeadTy") (EVar "mctx")) (EVar "ty")) (arm (PCon "TyConstrained" (PVar "cs") (PVar "t")) () (EApp (EApp (EVar "TyConstrained") (EVar "cs")) (EApp (EApp (EApp (EVar "bodySpine") (EVar "mctx")) (EVar "arity")) (EVar "t")))) (arm (PCon "TyFun" (PVar "a") (PVar "ret")) ((GBool (EBinOp ">" (EVar "arity") (ELit (LInt 0))))) (EApp (EApp (EVar "TyFun") (EVar "a")) (EApp (EApp (EApp (EVar "bodySpine") (EVar "mctx")) (EBinOp "-" (EVar "arity") (ELit (LInt 1)))) (EVar "ret")))) (arm (PCon "TyEffect" PWild PWild (PVar "t")) ((GBool (EBinOp ">" (EVar "arity") (ELit (LInt 0))))) (EApp (EApp (EApp (EVar "bodySpine") (EVar "mctx")) (EVar "arity")) (EVar "t"))) (arm (PAs "row" (PCon "TyEffect" PWild PWild PWild)) () (EVar "row")) (arm (POr (PCon "TyFun" PWild PWild) (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyApp" PWild PWild) (PCon "TyTuple" PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyQual" PWild PWild PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild)) () (EApp (EVar "TyTuple") (EListLit)))))
(DTypeSig false "writesEffects" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Bool"))))
(DFunDef false "writesEffects" ((PVar "mctx") (PVar "ty")) (EMatch (EApp (EApp (EVar "expandAliasHeadTy") (EVar "mctx")) (EVar "ty")) (arm (PCon "TyConstrained" PWild (PVar "t")) () (EApp (EApp (EVar "writesEffects") (EVar "mctx")) (EVar "t"))) (arm (PCon "TyFun" PWild (PVar "ret")) () (EApp (EApp (EVar "writesEffects") (EVar "mctx")) (EVar "ret"))) (arm (PCon "TyEffect" (PVar "labels") PWild (PVar "t")) () (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "labels")) (EApp (EApp (EVar "writesEffects") (EVar "mctx")) (EVar "t")))) (arm (POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyApp" PWild PWild) (PCon "TyTuple" PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyQual" PWild PWild PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild)) () (EVar "False"))))
(DTypeSig false "declaredEffects" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Atom")))))
(DFunDef false "declaredEffects" ((PVar "gctx") (PCon "TyFun" PWild (PVar "ret"))) (EApp (EApp (EVar "declaredEffects") (EVar "gctx")) (EVar "ret")))
(DFunDef false "declaredEffects" ((PVar "gctx") (PCon "TyEffect" (PVar "effs") PWild PWild)) (EApp (EApp (EVar "atomsOfWritten") (EVar "gctx")) (EVar "effs")))
(DFunDef false "declaredEffects" ((PVar "gctx") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "declaredEffects") (EVar "gctx")) (EVar "t")))
(DFunDef false "declaredEffects" ((PVar "_gctx") PWild) (EListLit))
(DTypeSig false "declaredEffectTail" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declaredEffectTail" ((PCon "TyFun" PWild (PVar "ret"))) (EApp (EVar "declaredEffectTail") (EVar "ret")))
(DFunDef false "declaredEffectTail" ((PCon "TyEffect" PWild (PVar "tail") PWild)) (EVar "tail"))
(DFunDef false "declaredEffectTail" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "declaredEffectTail") (EVar "t")))
(DFunDef false "declaredEffectTail" (PWild) (EListLit))
(DTypeSig false "declaredArgEffNames" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "declaredArgEffNames" ((PVar "mctx") (PCon "TyFun" (PVar "a") (PVar "ret"))) (EBinOp "++" (EBinOp "++" (EApp (EVar "effTailNames") (EVar "a")) (EApp (EApp (EVar "rowArgNames") (EVar "mctx")) (EVar "a"))) (EApp (EApp (EVar "declaredArgEffNames") (EVar "mctx")) (EVar "ret"))))
(DFunDef false "declaredArgEffNames" ((PVar "mctx") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "declaredArgEffNames") (EVar "mctx")) (EVar "t")))
(DFunDef false "declaredArgEffNames" ((PVar "_mctx") PWild) (EListLit))
(DTypeSig false "declaredEffectsOpen" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Bool"))))
(DFunDef false "declaredEffectsOpen" ((PVar "mctx") (PVar "ty")) (EBlock (DoLet false false (PVar "argNames") (EApp (EApp (EVar "declaredArgEffNames") (EVar "mctx")) (EVar "ty"))) (DoExpr (EApp (EApp (EVar "anyList") (ELam ((PVar "v")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "v")) (EVar "argNames"))))) (EApp (EVar "declaredEffectTail") (EVar "ty"))))))
(DTypeSig false "mentionsEscaped" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "mentionsEscaped" ((PVar "mctx") (PVar "q")) (EApp (EApp (EVar "anyList") (ELam ((PVar "cell")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "escapedExistentialsRef") "value")))) (EApp (EVar "authVars") (EVar "q"))))
(DTypeSig true "registerLocalAbsIf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "ScopeId")) (TyFun (TyCon "Scheme") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (TyCon "Unit")))))))
(DFunDef false "registerLocalAbsIf" ((PVar "mctx") (PVar "name") (PVar "lscope") (PVar "sch") (PVar "slotsOver")) (EBlock (DoExpr (EApp (EApp (EVar "recordLocalQuantified") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "sch"))) (DoExpr (EMatch (EVar "lscope") (arm (PCon "Some" (PVar "scope")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "registerLocalGrants") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "name")) (EVar "sch"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "registerLocalAbs") (EVar "mctx")) (EVar "name")) (EVar "scope")) (EVar "sch")) (EVar "slotsOver"))))) (arm (PCon "None") () (ELit LUnit))))))
(DTypeSig false "recordLocalQuantified" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Scheme") (TyCon "Unit"))))
(DFunDef false "recordLocalQuantified" ((PVar "gctx") (PVar "sch")) (EMatch (EApp (EVar "schemeIds") (EVar "sch")) (arm (PList) () (ELit LUnit)) (arm (PVar "ids") () (EBlock (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "localAbs")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "lasQuantified")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EVar "ids"))) (EFieldAccess (EFieldAccess (EVar "st") "lasQuantified") "value"))))))))
(DTypeSig true "notePerformSite" (TyFun (TyCon "TcEnv") (TyFun (TyCon "EffRow") (TyCon "Unit"))))
(DFunDef false "notePerformSite" ((PVar "env") (PVar "eff")) (EMatch (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcPerformSites") (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "sites")) () (EApp (EApp (EVar "$setRef") (EVar "sites")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "cell")) (ETuple (EVar "cell") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcLoc")))) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EVar "eff")))) (EFieldAccess (EVar "sites") "value"))))))
(DTypeSig false "markBinders" (TyFun (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyCon "Unit"))))
(DFunDef false "markBinders" ((PVar "table") (PVar "cells")) (EApp (EApp (EVar "$setRef") (EVar "table")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "c")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "authvarId") (EVar "c"))) (ELit LUnit)) (EVar "m")))) (EFieldAccess (EVar "table") "value")) (EVar "cells"))))
(DTypeSig true "collectProducedSummary" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyCon "EffRow"))))
(DFunDef false "collectProducedSummary" ((PVar "mctx") (PVar "rows")) (EBlock (DoLet false false (PVar "summary") (EApp (EApp (EVar "freshEffectSummary") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "row")) (EApp (EApp (EApp (EVar "recordEffectBody") (EVar "mctx")) (EVar "summary")) (EVar "row")))) (EVar "rows"))) (DoExpr (EVar "summary"))))
(DTypeSig true "registerLocalGroupAbs" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "LetBind") (TyApp (TyCon "Option") (TyCon "ScopeId")))) (TyCon "Unit"))))))
(DFunDef false "registerLocalGroupAbs" ((PVar "genv") (PVar "oblN0") (PVar "callN0") (PVar "xs0")) (ELetGroup ((lgb "slotsOver" (clause () (EApp (EVar "oncePerVars") (EApp (EApp (EApp (EVar "localAbsSlots") (EFieldAccess (EFieldAccess (EVar "genv") "teDyn") "dcModule")) (EVar "oblN0")) (EVar "callN0"))))) (lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PCon "LetBind" (PVar "name") PWild PWild PWild) (PVar "lscope")) (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "lookupVar") (EVar "genv")) (EVar "name")) (arm (PCon "Some" (PVar "sch")) () (EApp (EApp (EApp (EApp (EApp (EVar "registerLocalAbsIf") (EFieldAccess (EFieldAccess (EVar "genv") "teDyn") "dcModule")) (EVar "name")) (EVar "lscope")) (EVar "sch")) (EVar "slotsOver"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "localBindingSummary" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "LetBind") (TyTuple (TyCon "String") (TyCon "BindingSummary")))))
(DFunDef false "localBindingSummary" ((PVar "mctx") (PCon "LetBind" (PVar "name") (PVar "clauses") PWild PWild)) (EBlock (DoLet false false (PVar "arity") (EMatch (EApp (EApp (EMethodRef "map") (EVar "funClausePair")) (EVar "clauses")) (arm (PCons (PTuple (PVar "pats") PWild) PWild) () (EApp (EVar "listLen") (EVar "pats"))) (arm (PList) () (ELit (LInt 0))))) (DoExpr (ETuple (EVar "name") (EApp (EApp (EApp (EVar "newBindingSummary") (EVar "arity")) (EApp (EVar "freshVar") (EVar "mctx"))) (EApp (EVar "freshEffectSummary") (EVar "mctx")))))))
(DTypeSig true "argumentAuthority" (TyFun (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono")))) (TyFun (TyCon "TcEnv") (TyFun (TyCon "Param") (TyFun (TyApp (TyCon "Option") (TyCon "Expr")) (TyFun (TyCon "Mono") (TyCon "Authority")))))))
(DFunDef false "argumentAuthority" ((PVar "fieldType") (PVar "env") (PVar "top") (PCon "Some" (PVar "e")) (PVar "xt")) (EBlock (DoLet false false (PVar "known") (EApp (EApp (EVar "alphaEnvOf") (EVar "fieldType")) (EVar "env"))) (DoLet false false (PVar "q") (EApp (EApp (EApp (EApp (EApp (EVar "alphaOf") (EVar "top")) (EVar "known")) (EApp (EVar "envAlphaLets") (EVar "env"))) (EVar "e")) (EVar "xt"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteArgumentShape") (EVar "env")) (EVar "top")) (EVar "known")) (EVar "q")) (EVar "e")) (EVar "xt"))) (DoExpr (EVar "q"))))
(DFunDef false "argumentAuthority" (PWild (PVar "_env") (PVar "top") (PCon "None") (PVar "xt")) (EApp (EApp (EVar "typeAuthority") (EVar "top")) (EVar "xt")))
(DTypeSig false "alphaEnvOf" (TyFun (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono")))) (TyFun (TyCon "TcEnv") (TyCon "AlphaEnv"))))
(DFunDef false "alphaEnvOf" ((PVar "fieldType") (PVar "env")) (ERecordCreate "AlphaEnv" ((fa "aeVarType" (EApp (EVar "envVarType") (EVar "env"))) (fa "aeFieldType" (EVar "fieldType")) (fa "aeDisplayIsPrelude" (EApp (EVar "displayIsPrelude") (EVar "env"))) (fa "aeStringsOnly" (EVar "False")) (fa "aeOuter" (EVar "noOuterLets")))))
(DTypeSig false "noteArgumentShape" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Param") (TyFun (TyCon "AlphaEnv") (TyFun (TyCon "Authority") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Unit"))))))))
(DFunDef false "noteArgumentShape" ((PVar "env") (PVar "top") (PVar "known") (PVar "q") (PVar "e") (PVar "xt")) (EBlock (DoLet false false (PVar "lets") (EApp (EVar "envAlphaLets") (EVar "env"))) (DoExpr (EMatch (EApp (EVar "extensionBase") (EVar "e")) (arm (PCon "Some" (PVar "base")) () (EApp (EApp (EVar "markBinders") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "extendedBindersRef")) (EApp (EVar "authVars") (EApp (EApp (EApp (EApp (EApp (EVar "alphaOf") (EVar "top")) (EVar "known")) (EVar "lets")) (EVar "base")) (EApp (EVar "tconBuiltin") (ELit (LString "String"))))))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EIf (EFieldAccess (EVar "known") "aeDisplayIsPrelude") (ELit LUnit) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "c")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "authvarId") (EVar "c"))) (ELit LUnit)) (EVar "m")))) (EVar "Map.empty")) (EApp (EVar "authVars") (EVar "q")))) (DoExpr (EApp (EApp (EVar "markBinders") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "displayHiddenBindersRef")) (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "c"))) (EVar "seen"))))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "x")) (EApp (EVar "authVars") (EApp (EApp (EApp (EApp (EApp (EVar "alphaOf") (EVar "top")) (EVar "known")) (EVar "lets")) (EVar "x")) (EVar "xt"))))) (EApp (EVar "displayOperands") (EVar "e")))))))))))
(DTypeSig false "extensionBase" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))))
(DFunDef false "extensionBase" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "extensionBase") (EVar "e")))
(DFunDef false "extensionBase" ((PAs "e" (PCon "EBinOp" (PVar "op") PWild PWild PWild))) (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EApp (EVar "Some") (EApp (EVar "leftmostPart") (EVar "e"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "extensionBase" (PWild) (EVar "None"))
(DTypeSig false "leftmostPart" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "leftmostPart" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "leftmostPart") (EVar "e")))
(DFunDef false "leftmostPart" ((PAs "e" (PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild))) (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EIf (EApp (EVar "isEmptyStringLit") (EVar "a")) (EApp (EVar "leftmostPart") (EVar "b")) (EApp (EVar "leftmostPart") (EVar "a"))) (EIf (EVar "otherwise") (EVar "e") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "leftmostPart" ((PVar "e")) (EVar "e"))
(DTypeSig false "displayOperands" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "displayOperands" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "displayOperands") (EVar "e")))
(DFunDef false "displayOperands" ((PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild)) (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EBinOp "++" (EApp (EVar "displayOperands") (EVar "a")) (EApp (EVar "displayOperands") (EVar "b"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "displayOperands" ((PCon "EApp" (PVar "f") (PVar "x"))) (EIf (EApp (EVar "isDisplayHead") (EVar "f")) (EListLit (EVar "x")) (EListLit)))
(DFunDef false "displayOperands" ((POr (PCon "EBinOp" PWild PWild PWild PWild) (PCon "ELit" PWild) (PCon "EVar" PWild) (PCon "ELam" PWild PWild) (PCon "ELet" PWild PWild PWild PWild PWild) (PCon "EMatch" PWild PWild) (PCon "EIf" PWild PWild PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "EFieldAccess" PWild PWild PWild) (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ELetGroup" PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EAnnot" PWild PWild) (PCon "EHeadAnnot" PWild PWild) (PCon "EBlock" PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "EDoOrigin" PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild))) (EListLit))
(DTypeSig false "isDisplayHead" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isDisplayHead" ((PCon "ELoc" PWild (PVar "f"))) (EApp (EVar "isDisplayHead") (EVar "f")))
(DFunDef false "isDisplayHead" ((PCon "EVar" (PVar "x"))) (EBinOp "==" (EVar "x") (ELit (LString "display"))))
(DFunDef false "isDisplayHead" ((PCon "ERef" (PVar "x") PWild)) (EBinOp "==" (EVar "x") (ELit (LString "display"))))
(DFunDef false "isDisplayHead" ((PCon "EVarAt" (PVar "x") PWild)) (EBinOp "==" (EVar "x") (ELit (LString "display"))))
(DFunDef false "isDisplayHead" ((PCon "EDictAt" (PVar "x") PWild PWild)) (EBinOp "==" (EVar "x") (ELit (LString "display"))))
(DFunDef false "isDisplayHead" ((PCon "EMethodAt" (PVar "x") PWild PWild)) (EBinOp "==" (EVar "x") (ELit (LString "display"))))
(DFunDef false "isDisplayHead" (PWild) (EVar "False"))
(DTypeSig false "isEmptyStringLit" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isEmptyStringLit" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "isEmptyStringLit") (EVar "e")))
(DFunDef false "isEmptyStringLit" ((PCon "ELit" (PCon "LString" (PVar "s")))) (EBinOp "==" (EVar "s") (ELit (LString ""))))
(DFunDef false "isEmptyStringLit" (PWild) (EVar "False"))
(DTypeSig false "displayIsPrelude" (TyFun (TyCon "TcEnv") (TyCon "Bool")))
(DFunDef false "displayIsPrelude" ((PVar "env")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "lookupLocalFlag") (EVar "env")) (ELit (LString "display")))) (EApp (EVar "isNone") (EApp (EApp (EVar "lookupStandaloneValue") (EVar "env")) (ELit (LString "display"))))) (EMatch (EApp (EApp (EVar "methodEntryHere") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit (LString "display"))) (arm (PCon "Some" (PTuple (PVar "iface") PWild PWild PWild)) () (EApp (EVar "isPreludeDisplayIface") (EVar "iface"))) (arm (PCon "None") () (EVar "False")))))
(DTypeSig false "isPreludeDisplayIface" (TyFun (TyCon "IfaceRef") (TyCon "Bool")))
(DFunDef false "isPreludeDisplayIface" ((PVar "iface")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "Display"))) (EApp (EVar "isPreludeOrigin") (EFieldAccess (EVar "iface") "irOrigin"))))
(DTypeSig true "launderEscapeFromLog" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyFun (TyApp (TyCon "List") (TyCon "AbsorptionEvent")) (TyApp (TyCon "List") (TyCon "Atom")))))))
(DFunDef false "launderEscapeFromLog" ((PVar "gctx") (PVar "xs0") (PVar "xs1") (PVar "evts")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EListLit)) (clause (PWild (PList)) (EListLit)) (clause ((PCons (PVar "der") (PVar "dRest")) (PCons (PVar "aer") (PVar "aRest"))) (EBlock (DoLet false false (PVar "here") (EMatch (EVar "aer") (arm (PCon "EffRow" PWild (PCon "None")) () (EListLit)) (arm (PCon "EffRow" PWild (PCon "Some" PWild)) () (EApp (EApp (EApp (EVar "launderOpenActualArrow") (EVar "gctx")) (EVar "der")) (EVar "evts"))))) (DoExpr (EBinOp "++" (EVar "here") (EApp (EApp (EVar "go") (EVar "dRest")) (EVar "aRest")))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "xs1"))))
(DTypeSig false "launderOpenActualArrow" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "EffRow") (TyFun (TyApp (TyCon "List") (TyCon "AbsorptionEvent")) (TyApp (TyCon "List") (TyCon "Atom"))))))
(DFunDef false "launderOpenActualArrow" ((PVar "gctx") (PCon "EffRow" (PVar "declAtoms") (PCon "Some" (PVar "cell"))) (PVar "evts")) (EBlock (DoLet false false (PVar "tid") (EApp (EVar "liveTailId") (EVar "cell"))) (DoExpr (EIf (EBinOp "==" (EVar "tid") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EListLit) (EApp (EApp (EApp (EVar "atomsEscape") (EVar "gctx")) (EApp (EApp (EVar "atomsAbsorbedInto") (EVar "tid")) (EVar "evts"))) (EVar "declAtoms"))))))
(DFunDef false "launderOpenActualArrow" ((PVar "_gctx") (PCon "EffRow" PWild (PCon "None")) PWild) (EListLit))
(DTypeSig false "atomsAbsorbedInto" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "AbsorptionEvent")) (TyApp (TyCon "List") (TyCon "Atom")))))
(DFunDef false "atomsAbsorbedInto" (PWild (PList)) (EListLit))
(DFunDef false "atomsAbsorbedInto" ((PVar "tid") (PCons (PVar "ev") (PVar "rest"))) (EIf (EBinOp "==" (EApp (EVar "liveTailId") (EFieldAccess (EVar "ev") "cell")) (EVar "tid")) (EBinOp "::" (EFieldAccess (EVar "ev") "atom") (EApp (EApp (EVar "atomsAbsorbedInto") (EVar "tid")) (EVar "rest"))) (EApp (EApp (EVar "atomsAbsorbedInto") (EVar "tid")) (EVar "rest"))))
(DTypeSig true "checkMethodEffVarRigidity" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))))))))
(DFunDef false "checkMethodEffVarRigidity" ((PVar "mctx") (PVar "subject") (PVar "headMonos") (PVar "gscope") (PVar "mty") (PVar "effVars") (PVar "launderFlagged") (PVar "eager") (PVar "loc")) (EBlock (DoExpr (EIf (EApp (EApp (EVar "anyContainsI") (EApp (EVar "effVarTailIds") (EVar "effVars"))) (EApp (EApp (EDictApp "flatMap") (EVar "monoIndexEffvarIds")) (EVar "headMonos"))) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TImplTooSpecific")) (EVar "loc")) (EApp (EApp (EVar "aliasesHeadRowMsg") (EVar "subject")) (EVar "mty"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkImplEffVarRigidity") (EVar "mctx")) (EVar "subject")) (EVar "gscope")) (EVar "mty")) (EVar "effVars")) (EVar "launderFlagged")) (EVar "eager")) (EVar "loc")))))
(DTypeSig false "checkImplEffVarRigidity" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit"))))))))))
(DFunDef false "checkImplEffVarRigidity" ((PVar "mctx") (PVar "subject") (PVar "scope") (PVar "mty") (PVar "effMap") (PVar "launderFlagged") (PVar "eager") (PVar "loc")) (EBlock (DoLet false false (PVar "occs") (EBinOp "++" (EApp (EApp (EVar "effVarOccAtoms") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "mty")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EListLit)))) (EApp (EApp (EApp (EVar "rowArgNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "mty"))))) (DoExpr (EIf (EVar "launderFlagged") (ELit LUnit) (EApp (EApp (EApp (EApp (EApp (EVar "checkEffVarAtoms") (EVar "mctx")) (EVar "subject")) (EVar "occs")) (EVar "effMap")) (EVar "loc")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkIndexOnlyEffVarsOpen") (EVar "mctx")) (EVar "subject")) (EVar "loc")) (EVar "eager"))) (DoExpr (EIf (EApp (EVar "hasDupI") (EApp (EVar "effVarTailIds") (EVar "effMap"))) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TImplTooSpecific")) (EVar "loc")) (EApp (EApp (EVar "collapsesEffvarsMsg") (EVar "subject")) (EVar "mty"))) (ELit LUnit)))))
(DTypeSig false "checkIndexOnlyEffVarsOpen" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "checkIndexOnlyEffVarsOpen" ((PVar "mctx") (PVar "subject") (PVar "loc") (PVar "eager")) (EApp (EApp (EApp (EApp (EVar "checkIndexOnlyGo") (EVar "mctx")) (EVar "subject")) (EVar "loc")) (EVar "eager")))
(DTypeSig true "eagerIndexOnlyVars" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "eagerIndexOnlyVars" ((PList) PWild PWild PWild PWild) (EListLit))
(DFunDef false "eagerIndexOnlyVars" ((PVar "idx") (PVar "effMap") (PVar "actualArrows") (PVar "expected") (PVar "actual")) (EBlock (DoLet false false (PVar "tails") (EApp (EApp (EDictApp "flatMap") (EVar "rowTailId")) (EVar "actualArrows"))) (DoLet false false (PVar "pairs") (EApp (EApp (EVar "pairRowCells") (EVar "expected")) (EVar "actual"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "v")) (EApp (EApp (EApp (EApp (EVar "effVarCellPerformed") (EVar "v")) (EVar "effMap")) (EVar "pairs")) (EVar "tails")))) (EVar "idx")))))
(DTypeSig false "pairRowCells" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "pairRowCells" ((PVar "d") (PVar "a")) (EMatch (EApp (EVar "peelQual") (EVar "d")) (arm (PCon "TFun" (PVar "d1") (PVar "dr") (PVar "d2")) () (EMatch (EApp (EVar "peelQual") (EVar "a")) (arm (PCon "TFun" (PVar "a1") (PVar "ar") (PVar "a2")) () (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "pairRows") (EVar "dr")) (EVar "ar")) (EApp (EApp (EVar "pairRowCells") (EVar "d1")) (EVar "a1"))) (EApp (EApp (EVar "pairRowCells") (EVar "d2")) (EVar "a2")))) (arm PWild () (EListLit)))) (arm (PCon "TApp" (PVar "d1") (PVar "d2")) () (EMatch (EApp (EVar "peelQual") (EVar "a")) (arm (PCon "TApp" (PVar "a1") (PVar "a2")) () (EBinOp "++" (EApp (EApp (EVar "pairRowCells") (EVar "d1")) (EVar "a1")) (EApp (EApp (EVar "pairRowCells") (EVar "d2")) (EVar "a2")))) (arm PWild () (EListLit)))) (arm (PCon "TEff" (PVar "dr")) () (EMatch (EApp (EVar "peelQual") (EVar "a")) (arm (PCon "TEff" (PVar "ar")) () (EApp (EApp (EVar "pairRows") (EVar "dr")) (EVar "ar"))) (arm PWild () (EListLit)))) (arm (POr (PCon "TVar" PWild) (PCon "TCon" PWild PWild) (PCon "TRigid" PWild) (PCon "TQual" PWild PWild) (PCon "TAuth" PWild)) () (EListLit))))
(DTypeSig false "pairRows" (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "pairRows" ((PVar "dr") (PVar "ar")) (EMatch (EApp (EVar "rowTailId") (EVar "dr")) (arm (PList (PVar "did")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "aid")) (ETuple (EVar "did") (EVar "aid")))) (EApp (EVar "rowTailId") (EVar "ar")))) (arm PWild () (EListLit))))
(DTypeSig false "effVarCellPerformed" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bool"))))))
(DFunDef false "effVarCellPerformed" ((PVar "v") (PVar "effMap") (PVar "pairs") (PVar "tails")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "v")) (EVar "effMap")) (arm (PCon "Some" (PVar "cell")) () (EBlock (DoLet false false (PVar "dids") (EApp (EVar "rowTailId") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "cell"))))) (DoExpr (EApp (EApp (EVar "anyList") (ELam ((PVar "did")) (EBinOp "||" (EApp (EApp (EVar "containsI") (EVar "did")) (EVar "tails")) (EApp (EApp (EVar "anyList") (ELam ((PVar "p")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "fst") (EVar "p")) (EVar "did")) (EApp (EApp (EVar "containsI") (EApp (EVar "snd") (EVar "p"))) (EVar "tails"))))) (EVar "pairs"))))) (EVar "dids"))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "checkIndexOnlyGo" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "checkIndexOnlyGo" ((PVar "mctx") (PVar "subject") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "v") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TEffectIndexEager")) (EVar "loc")) (EApp (EApp (EVar "indexEagerMsg") (EVar "subject")) (EVar "v")))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "performSiteIn" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyApp (TyCon "Option") (TyCon "Loc")))))) (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "performSiteIn" ((PCon "None") PWild) (EVar "None"))
(DFunDef false "performSiteIn" ((PCon "Some" (PVar "sites")) (PVar "actual")) (EBlock (DoLet false false (PVar "tails") (EApp (EApp (EDictApp "flatMap") (EVar "rowTailId")) (EApp (EVar "allArrowEffs") (EVar "actual")))) (DoExpr (EApp (EApp (EVar "findMap") (ELam ((PVar "site")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "tails")))) (EApp (EVar "rowTailId") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EApp (EVar "fst") (EVar "site")))))) (EApp (EVar "snd") (EVar "site")) (EVar "None")))) (EApp (EVar "reverseL") (EFieldAccess (EVar "sites") "value"))))))
(DTypeSig true "indexOnlyEffVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "indexOnlyEffVars" ((PVar "mctx") (PVar "scope") (PVar "mty")) (EBlock (DoLet false false (PVar "argNames") (EApp (EVar "dedup") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EApp (EVar "methodEffArgOccs") (EVar "mctx")) (EVar "scope")) (EVar "mty"))))) (DoLet false false (PVar "charged") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "methodEffChargedOccs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "mty")))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "v")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "v")) (EVar "charged"))))) (EVar "argNames")))))
(DTypeSig false "methodEffChargedOccs" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))))))
(DFunDef false "methodEffChargedOccs" ((PVar "gctx") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "methodEffChargedOccs") (EVar "gctx")) (EVar "t")))
(DFunDef false "methodEffChargedOccs" ((PVar "gctx") (PCon "TyEffect" (PVar "labels") (PVar "tails") (PVar "t"))) (EBinOp "++" (EApp (EApp (EApp (EVar "occsOfTails") (EVar "gctx")) (EVar "tails")) (EVar "labels")) (EApp (EApp (EVar "methodEffChargedOccs") (EVar "gctx")) (EVar "t"))))
(DFunDef false "methodEffChargedOccs" ((PVar "gctx") (PCon "TyFun" PWild (PVar "b"))) (EApp (EApp (EVar "methodEffChargedOccs") (EVar "gctx")) (EVar "b")))
(DFunDef false "methodEffChargedOccs" ((PVar "gctx") (PVar "t")) (EApp (EApp (EVar "effVarChargedOccs") (EVar "gctx")) (EVar "t")))
(DTypeSig false "effVarChargedOccs" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))))))
(DFunDef false "effVarChargedOccs" ((PVar "gctx") (PCon "TyEffect" (PVar "labels") (PVar "tails") (PVar "t"))) (EBinOp "++" (EApp (EApp (EApp (EVar "occsOfTails") (EVar "gctx")) (EVar "tails")) (EVar "labels")) (EApp (EApp (EVar "effVarChargedOccs") (EVar "gctx")) (EVar "t"))))
(DFunDef false "effVarChargedOccs" ((PVar "gctx") (PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "effVarChargedOccs") (EVar "gctx")) (EVar "a")) (EApp (EApp (EVar "effVarChargedOccs") (EVar "gctx")) (EVar "b"))))
(DFunDef false "effVarChargedOccs" ((PVar "gctx") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "effVarChargedOccs") (EVar "gctx")) (EVar "a")) (EApp (EApp (EVar "effVarChargedOccs") (EVar "gctx")) (EVar "b"))))
(DFunDef false "effVarChargedOccs" ((PVar "gctx") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "effVarChargedOccs") (EVar "gctx"))) (EVar "ts")))
(DFunDef false "effVarChargedOccs" ((PVar "gctx") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "effVarChargedOccs") (EVar "gctx")) (EVar "t")))
(DFunDef false "effVarChargedOccs" ((PVar "gctx") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EVar "effVarChargedOccs") (EVar "gctx")) (EVar "t")))
(DFunDef false "effVarChargedOccs" ((PVar "gctx") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EVar "effVarChargedOccs") (EVar "gctx")) (EVar "t")))
(DFunDef false "effVarChargedOccs" ((PVar "_gctx") (POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig false "checkEffVarAtoms" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))))
(DFunDef false "checkEffVarAtoms" ((PVar "mctx") (PVar "subject") (PVar "occs") (PVar "xs0") (PVar "loc")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "n") (PVar "cell")) (PVar "rest"))) (EBlock (DoLet false false (PVar "esc") (EApp (EApp (EApp (EApp (EVar "effVarOccEscape") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "n")) (EApp (EVar "effrowLabels") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "cell"))))) (EVar "occs"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "esc")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TEffectLaunder")) (EVar "loc")) (EApp (EApp (EApp (EVar "effVarLaunderMsg") (EVar "subject")) (EVar "n")) (EVar "esc"))) (ELit LUnit))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "effVarOccEscape" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))) (TyApp (TyCon "List") (TyCon "Atom")))))))
(DFunDef false "effVarOccEscape" ((PVar "gctx") (PVar "n") (PVar "instAtoms") (PVar "occs0")) (ELetGroup ((lgb "go" (clause (PWild) (EIf (EApp (EVar "isEmptyL") (EVar "instAtoms")) (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PList)) (EListLit)) (clause ((PCons (PTuple (PVar "m") (PVar "declAtoms")) (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "m") (EVar "n")) (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EVar "atomsEscape") (EVar "gctx")) (EVar "instAtoms")) (EVar "declAtoms")))) (EApp (EApp (EApp (EVar "atomsEscape") (EVar "gctx")) (EVar "instAtoms")) (EVar "declAtoms")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "occs0"))))
(DTypeSig false "effVarOccAtoms" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))))))
(DFunDef false "effVarOccAtoms" ((PVar "gctx") (PCon "TyEffect" (PVar "labels") (PVar "tails") (PVar "t"))) (EBinOp "++" (EApp (EApp (EApp (EVar "occsOfTails") (EVar "gctx")) (EVar "tails")) (EVar "labels")) (EApp (EApp (EVar "effVarOccAtoms") (EVar "gctx")) (EVar "t"))))
(DFunDef false "effVarOccAtoms" ((PVar "gctx") (PCon "TyRow" (PVar "labels") (PVar "tails") PWild)) (EApp (EApp (EApp (EVar "occsOfTails") (EVar "gctx")) (EVar "tails")) (EVar "labels")))
(DFunDef false "effVarOccAtoms" ((PVar "gctx") (PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "effVarOccAtoms") (EVar "gctx")) (EVar "a")) (EApp (EApp (EVar "effVarOccAtoms") (EVar "gctx")) (EVar "b"))))
(DFunDef false "effVarOccAtoms" ((PVar "gctx") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "effVarOccAtoms") (EVar "gctx")) (EVar "a")) (EApp (EApp (EVar "effVarOccAtoms") (EVar "gctx")) (EVar "b"))))
(DFunDef false "effVarOccAtoms" ((PVar "gctx") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "effVarOccAtoms") (EVar "gctx"))) (EVar "ts")))
(DFunDef false "effVarOccAtoms" ((PVar "gctx") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "effVarOccAtoms") (EVar "gctx")) (EVar "t")))
(DFunDef false "effVarOccAtoms" ((PVar "gctx") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EVar "effVarOccAtoms") (EVar "gctx")) (EVar "t")))
(DFunDef false "effVarOccAtoms" ((PVar "gctx") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EVar "effVarOccAtoms") (EVar "gctx")) (EVar "t")))
(DFunDef false "effVarOccAtoms" ((PVar "_gctx") (POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig true "memberEffectRoots" (TyFun (TyCon "ScopedMember") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "memberEffectRoots" ((PVar "member") (PVar "roots")) (EBlock (DoLet false false (PVar "inputs") (EIf (EFieldAccess (EFieldAccess (EVar "member") "smSigned") "value") (EVar "roots") (EApp (EApp (EVar "effectRoots") (EFieldAccess (EFieldAccess (EVar "member") "smOwned") "bsValue")) (EVar "roots")))) (DoExpr (EApp (EApp (EApp (EVar "IdMap.foldWithKey") (ELam ((PVar "acc") (PVar "id") PWild) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (ELit LUnit)) (EVar "acc")))) (EVar "inputs")) (EFieldAccess (EFieldAccess (EVar "member") "smDeclaredRoots") "value")))))
(DTypeSig true "checkEffectEscape" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "EffRow") (TyCon "Unit")))))))
(DFunDef false "checkEffectEscape" ((PVar "dyn") (PVar "arity") (PVar "m") (PVar "effs") (PVar "body")) (EMatch (EFieldAccess (EVar "dyn") "dcGroup") (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "group")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkEffectEscapeIn") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "group")) (EVar "arity")) (EVar "m")) (EVar "effs")) (EVar "body")))))
(DTypeSig false "checkEffectEscapeIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GroupCtx") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "EffRow") (TyCon "Unit"))))))))
(DFunDef false "checkEffectEscapeIn" ((PVar "mctx") (PVar "group") (PVar "arity") (PVar "m") (PVar "effs") (PVar "body")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "m")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigTyMapRef") "value")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "written")) () (EBlock (DoLet false false (PVar "ty") (EApp (EApp (EApp (EVar "bodySpine") (EVar "mctx")) (EVar "arity")) (EVar "written"))) (DoExpr (EIf (EApp (EApp (EVar "declaredEffectsOpen") (EVar "mctx")) (EVar "ty")) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "group") "gcBodyRows")) (EBinOp "::" (ETuple (EVar "m") (ETuple (EVar "ty") (EVar "body"))) (EFieldAccess (EFieldAccess (EVar "group") "gcBodyRows") "value")))) (DoExpr (EApp (EApp (EApp (EVar "deferEscapes") (EVar "group")) (EVar "m")) (EApp (EApp (EVar "filterList") (ELam ((PVar "atom")) (EApp (EVar "not") (EApp (EVar "concreteAtom") (EVar "atom"))))) (EVar "effs")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "filterList") (EVar "concreteAtom")) (EVar "effs"))) (EApp (EApp (EVar "declaredEffects") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "ty"))) (arm (PList) () (ELit LUnit)) (arm (PVar "extras") () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "group") "gcPendingEscapes")) (EBinOp "::" (ERecordCreate "PendingEscape" ((fa "peMember" (EVar "m")) (fa "peLoc" (EFieldAccess (EVar "mctx") "mcLoc")) (fa "peMessage" (EApp (EApp (EApp (EApp (EApp (EVar "effectEscapeMsg") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EVar "m")) (EApp (EApp (EVar "declaredEffects") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "ty"))) (EApp (EVar "declaredEffectTail") (EVar "ty"))) (EVar "extras"))) (fa "peExtras" (EVar "extras")))) (EFieldAccess (EFieldAccess (EVar "group") "gcPendingEscapes") "value")))))))))))))
(DTypeSig false "deferEscapes" (TyFun (TyCon "GroupCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "Unit")))))
(DFunDef false "deferEscapes" (PWild PWild (PList)) (ELit LUnit))
(DFunDef false "deferEscapes" ((PVar "group") (PVar "m") (PVar "atoms")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "group") "gcDeferredEscapes")) (EBinOp "::" (ETuple (EVar "m") (EVar "atoms")) (EFieldAccess (EFieldAccess (EVar "group") "gcDeferredEscapes") "value"))))
(DTypeSig true "flushPendingEscapes" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "GroupCtx")) (TyCon "Unit"))))
(DFunDef false "flushPendingEscapes" ((PVar "_mctx") (PCon "None")) (ELit LUnit))
(DFunDef false "flushPendingEscapes" ((PVar "mctx") (PCon "Some" (PVar "group"))) (EBlock (DoLet false false (PVar "pending") (EApp (EVar "reverseL") (EFieldAccess (EFieldAccess (EVar "group") "gcPendingEscapes") "value"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "group") "gcPendingEscapes")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "group") "gcDeferredEscapes")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "group") "gcBodyRows")) (EListLit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "entry")) (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "entry") "peMember")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rowFailureReportedRef") "value")) (ELit LUnit) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TEffectLeak")) (EFieldAccess (EVar "entry") "peLoc")) (EFieldAccess (EVar "entry") "peMessage"))))) (EVar "pending")))))
(DTypeSig false "concreteAtom" (TyFun (TyCon "Atom") (TyCon "Bool")))
(DFunDef false "concreteAtom" ((PVar "a")) (EApp (EVar "not") (EApp (EVar "authHasVars") (EApp (EVar "atomAuth") (EVar "a")))))
