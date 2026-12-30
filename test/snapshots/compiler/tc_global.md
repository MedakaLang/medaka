# META
source_lines=3384
stages=DESUGAR,MARK
# SOURCE
-- tc_global: the whole-graph and declaration-level checks that need inference: the coherence scan,
-- the orphan rule, impl head, super-context and completeness checks, impl and default method bodies (including the
-- windowed driver over a module's own impls, `inferUserImplBodies`, with `locatedImpls`,
-- `derivingTypeLoc` and `uOblIsDecidableNow`), survivor call obligations.
--
-- Spec: DICT section 5.1 M1, M3, section 6 C1, C2, C4, section 8 I5.1.
--
-- Placement: declarations are placed by R1-R6 of the Phase 4 module table,
-- compiler/ARCHITECTURE-PLAYBOOK.md section 6.
-- Closure rule: this module may not import `types.typecheck`, nor any of `tc_stamp`, `tc_module`.

import types.tc_scheme.{instantiateMethodTracked}
import types.impl_orphan.{ImplOwner(..), ImplPlacement(..), implPlacementAmong}
import types.tc_decls_kinds.{
  kindScopeOf, ifaceTakes, KindScope, reportWrittenKinds, reportIfaceArity,
  recoveredScope
}
import support.diag_codes.{DiagCode(..)}
import types.tc_types.{
  PinWatch(..),
  SigVars(..),
  BuiltinClass(..),
  CohSweep(..),
  DeclaringBinder(..),
  DynCtx(..),
  WrittenContext(..),
  GrantBinder(..),
  HeadVarRoot(..),
  ImplBodySite(..),
  Kind(..),
  MethodBodyCheck(..),
  MethodBodyInstance(..),
  MethodBodyKind(..),
  MStep(..),
  NumBoundary(..),
  NumBoundaryDisposition(..),
  NumGuard(..),
  PredicateSlot(..),
  PredicateSlotArgs(..),
  MethodInstantiationSubst,
  Provenance(..),
  ScopedImplMethod(..),
  SiteCtx(..),
  TcEnv(..),
  UObligation(..),
  CeRow,
  ClassEnv,
  CohImpl(..),
  CohScan(..),
  GraphCtx,
  ImplEnv,
  ImplRow(..),
  ModuleCtx,
  PendingDictApp,
  siteFor,
}
import types.tc_mono.{
  allArrowEffs,
  allConcreteHeads,
  anyConcreteHead,
  anyContainsI,
  anyMember,
  authCellsIn,
  authvarIdOf,
  authOrderIn,
  authOrderRow,
  cohEqMono,
  cohCommonInstance,
  cohOverlap,
  cohPpPair,
  containsI,
  dedupI,
  effvarIdOf,
  hasDupI,
  headVarRootOf,
  instantiateNamedMonos,
  isUnboundTvar,
  matchOneSided,
  monoRootIdSet,
  monoTyvarId,
  monoTyvarIds,
  monoUnboundIds,
  peelQual,
  sigTvarIds,
  tyAppSpine,
  tyvarId,
  tyVarNames,
}
import types.tc_diag_text.{
  backticked, cohCrossModuleMsg, cohIncomparableHelp, cohUnrelatedMsg,
  cohOverlapMsg, cohPreludeOverlapMsg, collapsesTyvarsMsg, derivableIface,
  escapedHeadVarsMsg, escapedMethodVarsMsg, implGoalFixesHeadMsg,
  implHeadIndexMsg, implHeadQualifierMsg, implKindMismatchMsg,
  implTupleHeadKindMsg, methodBodyLaunderMsg, methodBodySubject,
  missingImplMethodMsg, narrowsImplHeadMsg, pinsTyvarMsg, superContextNoImplMsg,
  superContextUndeclaredMsg, undecidedPredicateMsg, undeclaredImplPredicateMsg,
  undeclaredImplPrerequisiteMsg, orphanImplMsg
}
import types.tc_state.{
  callUOblsWindow,
  currentScopeStore,
  defaultReceiverOrdinal,
  dynAtIfSome,
  dynJudging,
  envAtIfSome,
  mctxAtIfSome,
  wMark,
  wPushAll,
  wRestore,
  wSnapshot,
  wWindow,
}
import types.tc_env.{
  aliasRow,
  moduleReaches,
  appliedKinds,
  tabNameLookup,
  builtinIfaceRef,
  ceLookupAt,
  ceMethodTyAt,
  ceRequiredAt,
  ceRowIfaceName,
  ceRowLoc,
  ceRowMethods,
  ceRowsOwnedBy,
  ceRowSupers,
  ceRowTyparams,
  ceSlotKindsAt,
  kindOfParams,
  declGradedScope,
  kindIsIndex,
  extendVars,
  ieRowIface,
  sameIfaceDecl,
  ieRowInst,
  ieRowLoc,
  ieRowOrd,
  ieRowsAll,
  ieRowsOwnedBy,
  ieRowTriple,
  ieScopedFor,
  ifaceTabKey,
  instRefMid,
  methodLevelConstraintVarNames,
  openedHead,
  removeAllS,
  tyTabKey,
}
import types.tc_diag.{
  erredDuring,
  pushNamingIface,
  pushTypeError,
  pushTypeErrorAt,
  pushTypeErrorOnceAt,
  pushTypeErrorOncePerSite,
  writtenIfaceHere,
}
import types.tc_unify.{
  openScope, captureScope, closeScope, enterLevel, closeDeclared,
  escapedVariables, exitLevel, freshTvMap, poisonVars, resolvePendingJoins,
  rowInto, settlePatLitsDeclared, unifyInto
}
import types.tc_decls_types.{
  bindingForceFromAst, fromAstTypeE, kindsEq, refuseImplHeadRows,
  reportMixedVariables, rowArgNamesIn, sigConstraintsOf
}
import types.tc_decls.{
  declaredVarMonos,
  implHeadScope,
  methodSchemesPure,
  sigToSchemeTvsIn,
  signatureNames,
  sigVarsForWith,
  tyConNamesInTy,
}
import types.tc_solve_givens.{
  givenAnswers,
  hasIndexOutside,
  predicateSlotKnownArgs,
  slotHasTypes,
  knownPredicateSlot,
  methodLevelPredicateSlots,
  predicateSlotKnownSupers,
  publishMethodPredGivens,
  registerSlotPredGivens,
}
import types.tc_solve_entail.{
  goalCandidates,
  goalRows,
  reqWalkEnter,
  reqWalkStart,
  superParamsOf,
}
import types.tc_solve.{
  answeredOnlyByBindingHead,
  dictAppsSince,
  goalsMark,
  improveByUniqueImpl,
  settleDeterminedReads,
  declaredHeadInstance,
  declaredRowHolds,
  DeclaredHeadInstance(..),
  solvedOnWalk,
  uOblArgs,
}
import types.tc_solve_check.{
  callOblsWindow,
  callPredOf,
  checkWrittenContext,
  finalizeNumBoundary,
  gateRefutes,
  goalResiduals,
  holdDeferredGoals,
  withKnownSupers,
  numConstrainedIds,
  oblPredOf,
  registerImplRequires,
  rejectUndeterminedVectors,
  rejectWithheldAmbiguity,
  reportUndeterminedNoImpl,
  reqWalkReported,
}
import types.tc_effects.{
  DeclaredBy(..),
  DeclaredContract(..),
  EffectContract,
  beginEffectContract,
  checkMethodEffVarRigidity,
  eagerIndexOnlyVars,
  finishEffectContract,
  indexOnlyEffVars,
  launderEscapeFromLog,
  performSiteIn,
}
import types.tc_grants.{
  markSourceless,
  methodGrantOf,
  ownTailIds,
  recordClauseFileBound,
  recordFileBound,
}
import types.tc_occurrence.{mkMethodOccObl, noteDeclaration}
import types.tc_groups.{
  determineGoals, nestedRequireGoals, sccProtectedSignatureIds
}
import types.tc_infer.{declareRigidVars, inferBindingChecked, valueSpanLoc}
import types.scopes.{DefaultBodyIdentity(..), ScopeOwner(..)}
import frontend.ast.{
  implIfaceLoc,
  ImplSource(..),
  Constraint(..),
  Decl(..),
  Expr(..),
  FunClause(..),
  IfaceMethod(..),
  ImplMethod(..),
  Loc(..),
  MethodDefault(..),
  Pat(..),
  Require(..),
  Super(..),
  TabKey(..),
  Ty(..),
  TyConOrigin(..),
  firstTyLoc,
  firstTyLocList,
  implMethodName,
  orElseLoc,
  sameTyConHead,
}
import types.repr.{
  TypeNames, typeNamesOf, effvarNameKey, IfaceRef(..), Mono(..), binderBound,
  lookupAssocI, normalize, ppEach, ppTy, ppTyAtom, qualifiedIfaceLabel
}
import map.{Map}
import support.ordmap.{
  omEmpty, omFromNames, omFromPairs, omHasKey, omInsert, omKeys, omLookup,
  OrdMap
}
import types.evidence.{ScopeId(..)}
import types.publish.{TcDiag(..), Behind(..)}
import support.util.{
  preludeModuleId,
  allList,
  anyList,
  contains,
  dedup,
  filterList,
  isEmptyL,
  isNonEmptyL,
  listLen,
  lookupAssoc,
  reverseL,
}
import list.{drop, get, indexed, partition, range, reverse, zip, take}
import string.{join}
import types.effect_authority.{Authority(..), boundAuthvar}
import types.effect_rows.{EffRow(..), effrowNorm}
import frontend.desugar.{exprSpanLoc}
import frontend.ast_walk.{firstExprLoc}
import types.route_key.{ifaceWordOf}
import types.superclass.{lookupPos, mapAll, superIfaceRef}
import types.registry.{regKeyOfTab}
import types.scopes as Scopes
import map as IdMap

-- #822 (graded interfaces): an instance head must have the KIND the interface's
-- corresponding type parameter has.  A graded interface binds the whole row-indexed
-- FAMILY — `impl GThenable Async`, never a fixed row like `impl GThenable (Async e)`
-- (EFFECTS-SEMANTICS §6, DICT-SEMANTICS §3) — so the head's REMAINING parameter
-- kinds (its declared kinds minus the ones the head already applied) must equal the
-- interface slot's kinds.
--
-- This is a soundness guard, not polish.  A kind-mismatched head elaborates the
-- method type's KRow slot to a `TEff` row while the constructor's own scheme has a
-- plain tyvar in that position, and `unify` binds a tyvar to a TEff without
-- complaint: the impl would be ACCEPTED and its grade would mean nothing — every
-- index a caller reads off the result would be a fabrication.
--
-- Only interfaces that actually have an index slot are judged: the `kindIsIndex`
-- guard below is what does that, not the table: every slot of every interface is
-- recorded (it always was, and `ceRowParamKinds` keeps doing so), and an all-`KType`
-- row falls into the same `_ => ()` arm an outright miss does.  Runs on BOTH whole-program
-- paths: its one call site is in checkBodyImpl, shared by Flat and Module,
-- immediately after the data env has populated the head-constructor kind table.
--
-- It iterates `prog`, not `IE.ieRows`: the impl heads come from the decl list, and
-- only the interface's declared slot kinds come from stage K's `CE`.  Re-pointing this
-- walk at `IE.ieRows` changes what the check reads, which is a routing decision, not a
-- refactor.
--
-- Every impl head is also judged as a written type (EFFECTS-SEMANTICS §6.2): each
-- head type at its interface slot's kind, and each `requires` argument at its
-- interface's, a graded slot excepted (`reportWrittenKinds`), [sc] the module's, and
-- each variable of the head has one kind (`reportMixedVariables`).  An
-- interface given the wrong number of arguments is that error alone.
export
checkGradedImplHeads : ModuleCtx ->
  KindScope ->
  ClassEnv ->
  Int ->
  List Decl ->
  Unit
checkGradedImplHeads mctx sc ce cur prog =
  each (checkGradedImplHeadDecl mctx sc ce cur) prog

-- `implOrigin` is the identity the interface name in `impl <iface> …` acquired at
-- resolve, read off the same record pattern as the name itself so the two cannot drift
-- apart (as `tyConOrigin` is read beside `tyConName`).
checkGradedImplHeadDecl : ModuleCtx ->
  KindScope ->
  ClassEnv ->
  Int ->
  Decl ->
  Unit
checkGradedImplHeadDecl mctx sc ce cur x0 = go x0
  where
    go (DAttrib _ d) = go d
    go (DImpl { iface, tys, reqs, implOrigin = o, implSource, ... }) =
      let site = implIfaceLoc implSource
      let wellFormed = filterList (r => not (requireArityWrong mctx sc r)) reqs
      if reportIfaceArity mctx sc o iface site (listLen tys) then
        ()
      else
        checkImplHeadKinds
          mctx
          sc
          ce
          cur
          IfaceRef { irName = iface, irOrigin = o }
          site
          tys
          wellFormed
    go _ = ()

-- The kinds of the head [tys] of an impl of [iface], and of the arguments of its `requires`
-- clauses [reqs].
checkImplHeadKinds : ModuleCtx ->
  KindScope ->
  ClassEnv ->
  Int ->
  IfaceRef ->
  Option Loc ->
  List Ty ->
  List Require ->
  Unit
checkImplHeadKinds mctx sc ce cur (IfaceRef { irName = iface, irOrigin = o }) site tys reqs =
  checkGradedImplTys mctx ce cur o iface 0 tys
  reportMixedVariables mctx [] site (tys ++ flatMap (r => r.requireArgs) reqs)
  reportWrittenKinds
    mctx
    sc
    []
    site
    (implSlotKinds ce cur o iface 0 tys ++ flatMap (requireSlotKinds sc) reqs)

requireArityWrong : ModuleCtx -> KindScope -> Require -> Bool
requireArityWrong mctx sc (Require { requireHead = n, requireArgs = args, requireOrigin = o, requireLoc = loc }) =
  reportIfaceArity mctx sc o n loc (listLen args)

-- Each impl head type with its interface slot's kind, `None` for a slot not known.
implSlotKinds : ClassEnv ->
  Int ->
  TyConOrigin ->
  String ->
  Int ->
  List Ty ->
  List (Option Kind, Ty)
implSlotKinds ce cur o iface i0 tys0 = go i0 tys0
  where
    go _ [] = []
    go i (t :: rest) =
      (
          map
            kindOfParams
            (ceSlotKindsAt (regKeyOfTab (ifaceTabKey o iface)) cur i ce),
          t,
        )
        :: go (i + 1) rest

requireSlotKinds : KindScope -> Require -> List (Option Kind, Ty)
requireSlotKinds sc (Require { requireHead = n, requireOrigin = o, requireArgs = args }) =
  slotKindsFor (optionOr [] (sc.ksIfaces o n)) args

-- Argument i at the i-th of [kinds]; an argument past them at no known kind.
slotKindsFor : List Kind -> List Ty -> List (Option Kind, Ty)
slotKindsFor _ [] = []
slotKindsFor (k :: ks) (t :: ts) = (Some k, t) :: slotKindsFor ks ts
slotKindsFor [] (t :: ts) = (None, t) :: slotKindsFor [] ts

-- The `CE` lookup via `ceSlotKindsAt` uses ordinal filtering — the key is a RegKey
-- (`ifaceTabKey o iface` + slot position), identity-based not bare-name, carrying the
-- identity `implOrigin` names. Ordinals are assigned in dependency-first order,
-- matching the order the accumulator is grown in, so ordinal filtering selects the
-- row the population holds.
checkGradedImplTys : ModuleCtx ->
  ClassEnv ->
  Int ->
  TyConOrigin ->
  String ->
  Int ->
  List Ty ->
  Unit
checkGradedImplTys mctx ce cur o iface i0 xs0 = go i0 xs0
  where
    go _ [] = ()
    go i (t :: rest) =
      match ceSlotKindsAt (regKeyOfTab (ifaceTabKey o iface)) cur i ce
        Some want if anyList kindIsIndex want =>
          checkGradedImplHead mctx iface t want
        _ => ()
      go (i + 1) rest

-- [want] is the interface slot's kind list.
--
-- Only a head whose kind is actually KNOWN is judged, and the two ways it can be
-- unknown are BOTH deliberate abstentions, not oversights:
--   * a type ALIAS head lives in aliasTableRef, never in dataParamKindsRef, and its
--     saturation is already policed by T-ALIAS-ARITY — a kind complaint here would be
--     a second, worse-worded report of the same defect;
--   * a head absent from dataParamKindsRef entirely — a builtin like `Int`, whose kinds
--     this compiler records nowhere.  Abstaining costs nothing real: a genuinely wrong
--     head still fails on its method bodies, where the mismatch is concrete and located.
--     An ABSTRACTLY-exported data type (`export data Asy e a`) USED to land here too,
--     cross-module, and the abstention was load-bearing for it: judging it reported a
--     correct program rejected and told the author to add a `Row` parameter the type
--     ALREADY HAD.  #804/#1028 fixed that at the source — an opaque type's kinds are
--     published cross-module (`kindPublicDataDecl`'s `VisAbstract` arm) — so an
--     abstract head is now judged on its REAL kinds like any other, and this arm no
--     longer covers for it.
-- A head that is not a TyCon spine at all is judged where it can be: a saturated
-- TUPLE is kind `Type`, which is never a graded slot's kind, so it is reported; a bare
-- tyvar head carries no kind and is left to the checks that already reject it.
checkGradedImplHead : ModuleCtx -> String -> Ty -> List Kind -> Unit
checkGradedImplHead mctx iface t want = match tyAppSpine t
  (TyCon { tyConName = n, tyConLoc = loc, tyConOrigin = o }, applied) =>
    checkGradedImplHeadCon mctx iface o n loc (listLen applied) want
  -- A saturated tuple is kind `Type`, which is never a graded slot's kind.  It gets its
  -- OWN remedy: the generic "give it a Row parameter" advice is nonsense for a tuple —
  -- you cannot add one.  The span is best-effort: `TyTuple` carries no loc of its own
  -- and `TyVar` carries none either, so `impl I (a, b)` genuinely has no span to point at
  -- and reports unlocated.  Fabricating a nearby one would be worse than saying nothing.
  (TyTuple ts, _) =>
    pushTypeErrorOncePerSite
      mctx
      TImplKindMismatch
      (firstTyLocList ts)
      (implTupleHeadKindMsg iface (listLen ts) want)
  _ => ()

checkGradedImplHeadCon : ModuleCtx ->
  String ->
  TyConOrigin ->
  String ->
  Option Loc ->
  Int ->
  List Kind ->
  Unit
checkGradedImplHeadCon mctx iface o n loc nApplied want =
  match headRemainingKinds mctx o n nApplied
    None => ()
    Some got => checkGradedImplHeadKinds mctx iface n loc nApplied want got

-- The head constructor's declared parameter kinds MINUS the ones the head already
-- applies (`impl I (Async e)` supplies one).  `None` = "this head's kind is not
-- knowable here" (an alias or a builtin), which the caller treats as an abstention.
-- An abstractly-exported type was in that bucket until #804/#1028 and is NOT any
-- more — `kindPublicDataDecl`'s `VisAbstract` arm gives it a real `dataParamKindsRef`
-- entry (via `declEnvSeedChain`), so it returns `Some` and is judged exactly like
-- a `public export` one.
-- `key` is minted once and shared by both guard arms via the `where`: the first
-- guard always evaluates it (Medaka is strict, and
-- a `where` scoping over guard arms lowers to `ELetGroup (..key..) (EGuards
-- arms)`, so the binding runs once before either arm is tested), so hoisting
-- adds nothing on the alias arm and spares the common `otherwise` arm a second
-- mint.  A redundant-allocation saving, not a
-- measured perf win (`test/bench.sh` doesn't run on this box, #1187; the
-- perf-scaling gate grades a growth ratio, blind to a constant factor).
headRemainingKinds : ModuleCtx ->
  TyConOrigin ->
  String ->
  Int ->
  Option (List Kind)
headRemainingKinds mctx o n nApplied
  | isSome (aliasRow mctx.mcCells.aliasTableRef.value key) = None
  | otherwise =
    map
      (drop nApplied)
      (tabNameLookup mctx.mcCells.dataParamNameIndexRef.value key)
  where
    key = tyTabKey o n

checkGradedImplHeadKinds : ModuleCtx ->
  String ->
  String ->
  Option Loc ->
  Int ->
  List Kind ->
  List Kind ->
  Unit
checkGradedImplHeadKinds mctx iface n loc nApplied want got
  | kindsEq got want = ()
  | otherwise =
    pushTypeErrorOncePerSite
      mctx
      TImplKindMismatch
      loc
      (implKindMismatchMsg iface n nApplied want got)

-- A method body's own authority binders, bound by the body's grant parameters.
-- The instance head's cells are no caller's to supply.  Every other authority
-- variable of the instantiated type is the method's own, and they occur in the
-- order `authGrantOrder` reads the method's scheme in, since both are the one written
-- type read left to right: the k-th of them is the k-th grant, whatever it is
-- called.  The method's tail grants follow, bound the same way to the row
-- variables of the instantiated type that are not the head's.
registerMethodBodyGrants : GraphCtx ->
  IfaceRef ->
  String ->
  List Mono ->
  MethodBodyInstance ->
  ScopeId ->
  Unit
registerMethodBodyGrants gctx iface mname heads inst (ScopeId sid) =
  let headIds = IdMap.keys (fold (acc h => authCellsIn h acc) Map.empty heads)
  markSourceless gctx headIds
  match methodGrantOf gctx (ifaceWordOf iface.irOrigin iface.irName) mname
    None => ()
    Some mg =>
      let own =
        filterList
          (i => not (containsI i headIds))
          (reverse
            (authOrderRow
              inst.mbiContractForce
              (authOrderIn inst.mbiExpected [])))
      let ownTails = ownTailIds heads inst.mbiExpected
      let ids =
        map (k => optionOr (0 - 1) (get k own)) (range 0 (listLen mg.mgNames))
          ++ map (k => optionOr (0 - 1) (get k ownTails)) (range 0 mg.mgTails)
      let st = gctx.graphRun.grants
      st.gsBodies :=
        IdMap.insert sid (BodyGrantBinder mname ids) st.gsBodies.value

-- The D3 channel rule is an identity intersection, not whole-type reachability:
-- only roots constrained by this boundary's own Num obligations can survive, and
-- only when the supplied head/dictionary channels carry that exact live root.
numChannelRootSet : List UObligation -> List Mono -> OrdMap Unit
numChannelRootSet obls channels =
  let channelIds = monoRootIdSet channels
  omFromNames
    (filterList
      (name => omHasKey name channelIds)
      (map intToString (dedupI (numConstrainedIds obls))))
    omEmpty

-- The impl's head args → monos under ONE shared fresh-var map (so a var reused
-- across args, e.g. `Conv a a`, is the SAME fresh tyvar — the oracle shares one
-- tbl across the whole impl head; distinct impls get distinct ids).
cohFreshTys : ModuleCtx -> List Ty -> List Mono
cohFreshTys mctx tys = match implHeadMonos mctx tys
  (_, _, heads) => heads

-- An impl head's variables under their declared kinds: a name in an
-- `Authority`-kinded slot (`impl Eq (Handle p)`) is an authority binder, as
-- in a signature; every other bare name is a type variable.  One map is
-- shared across the head's arguments, so a name reused across them is one
-- variable.
implHeadMonos : ModuleCtx ->
  List Ty ->
  (List (String, Mono), SigVars, List Mono)
implHeadMonos mctx tys =
  each (checkImplHeadIndices mctx) tys
  each (checkImplHeadQualifiers mctx) tys
  implHeadScope mctx tys

-- An instance is chosen by its head's type constructors and every index is
-- erased, so an impl covers every index of each type its head writes: an
-- `Authority` slot takes a name, never a written term, at the top of the head
-- and under any type in it (`impl C (List (Dir "a/*" Int))`).
checkImplHeadIndices : ModuleCtx -> Ty -> Unit
checkImplHeadIndices mctx (TyApp a b) = match tyAppSpine (TyApp a b)
  (TyCon { tyConName = n, tyConOrigin = o }, args) =>
    checkHeadIndexSlots mctx o n args
    each (checkImplHeadIndices mctx) args
  (hd, args) =>
    checkImplHeadIndices mctx hd
    each (checkImplHeadIndices mctx) args
checkImplHeadIndices mctx (TyFun a b) =
  checkImplHeadIndices mctx a
  checkImplHeadIndices mctx b
checkImplHeadIndices mctx (TyTuple ts) = each (checkImplHeadIndices mctx) ts
checkImplHeadIndices mctx (TyEffect _ _ t | TyConstrained _ t | TyNamed _ t _ | TyQual t _ _) =
  checkImplHeadIndices mctx t
checkImplHeadIndices _mctx (TyVar _ | TyCon { tyConName = _ } | TyAuth _ _ | TyRow _ _ _) =
  ()

-- The written terms in the `Authority` slots of one application of [n].
checkHeadIndexSlots : ModuleCtx -> TyConOrigin -> String -> List Ty -> Unit
checkHeadIndexSlots mctx o n args =
  match (appliedKinds
    mctx.mcCells.dataParamNameIndexRef.value
    (tyTabKey o n)
    args)
    Some kinds =>
      fold
        (_ ka => match ka
          (KAuth _ _, TyAuth ps loc) =>
            pushTypeErrorOncePerSite
              mctx
              TAuthorityKind
              loc
              (implHeadIndexMsg n (ppTy (TyAuth ps loc)))
          _ => ())
        ()
        (zip kinds args)
    _ => ()

-- An instance head states no authority (EFFECTS-SEMANTICS §6.9): selection
-- reads through a qualifier, and the instance holds at the unqualified type,
-- so a qualifier a head writes could select nothing and bound nothing.
checkImplHeadQualifiers : ModuleCtx -> Ty -> Unit
checkImplHeadQualifiers mctx (TyQual inner terms loc) =
  pushTypeErrorOncePerSite
    mctx
    TAuthorityKind
    loc
    (implHeadQualifierMsg (ppTy (TyQual inner terms loc)))
  checkImplHeadQualifiers mctx inner
checkImplHeadQualifiers mctx (TyApp a b) =
  checkImplHeadQualifiers mctx a
  checkImplHeadQualifiers mctx b
checkImplHeadQualifiers mctx (TyFun a b) =
  checkImplHeadQualifiers mctx a
  checkImplHeadQualifiers mctx b
checkImplHeadQualifiers mctx (TyTuple ts) =
  each (checkImplHeadQualifiers mctx) ts
checkImplHeadQualifiers mctx (TyEffect _ _ t | TyConstrained _ t | TyNamed _ t _) =
  checkImplHeadQualifiers mctx t
checkImplHeadQualifiers _mctx (TyVar _ | TyCon { tyConName = _ } | TyAuth _ _ | TyRow _ _ _) =
  ()

-- The `IE` row to `CohImpl` adapter: coherence's input.  Every one of the four
-- things coherence judges on comes out of the row:
--   * the interface half is `ieRowTriple`'s `IfaceRef`, which `implDeclFact` builds
--     from `iface`+`implOrigin`; `cohSameIface` compares that pair.
--   * the head is `cohFreshTys` of the row's `List Ty`.  Effectful (fresh tyvars).
--     The head is already in alias normal form (`stampGraphDecls`), so
--     coherence compares the head selection reads, and `fromAstTypeE` finds no
--     alias left on it to expand with the checked module's alias table (the
--     wrong table for another module's head).
--   * the owner module id is `instRefMid` of the row's `InstRef`.
--   * the blame span is `firstTyLocList` of that same head.
-- A location field on the row is not owed for this.  `ImplRow`'s "no location field" note argues from
-- `Decl` carrying no `Loc`, which is true and beside the point: the row carries the
-- head's `List Ty`, and the parser stamps every `TyCon` leaf with its span, so the span
-- coherence uses today is recoverable with no new field and no `DImpl` change.
--
-- #414: the span to blame for an impl comes from its head types, via
-- `firstTyLocList` (`frontend/ast.mdk`), which folds `firstTyLoc` — that inner
-- walk is the one shared with resolve (`dupSigOf`); resolve does not call
-- `firstTyLocList` itself (issue 480).
-- A `DImpl` has no `Loc` of its own (`DUse` is the only `Decl` variant
-- carrying one inline) — but the parser stamps every `TyCon` leaf with its span
-- (`parser.mdk`'s parseTyAtom: `tyConUnresolved c (Some (locOfSpan s q))`), so the head's
-- own tycon IS the impl's location.  Pre-order, so `impl C (Pair a Int)` blames
-- `Pair` — the head — not the argument.  An alias head's expansion is located at
-- the alias occurrence (`locateTyAt`), so `impl C LB` still blames `LB`.
--
-- RESIDUAL (#414): only `TyCon` leaves carry spans, so a head with NO tycon —
-- the fully-parametric `impl Foo a` — still yields `None` and falls back to the
-- file-start caret.  That is the degenerate overlap case (`test/
-- typecheck_error_fixtures/overlapping_impls.mdk`).  Closing it needs a span on
-- `TyVar` (an ast.mdk change rippling through every `Ty` consumer) or the parser's
-- `DeclPos` side-table threaded into typecheck; both are out of proportion to an
-- S3 diagnostic-quality fix.  Every head naming a CONCRETE type is covered.
cohImplOfRow : ModuleCtx -> ImplRow -> CohImpl
cohImplOfRow mctx r = match ieRowTriple r
  (ir, tys, _) =>
    CohImpl
      ir
      (cohFreshTys mctx tys)
      (instRefMid (ieRowInst r))
      (orElseLoc (firstTyLocList tys) (ieRowLoc r))

-- The prelude is ordinal 0 on the Module arm, structurally: `buildDeclEnvs` builds
-- `declEnvModulesFrom 0 (("core", coreDecls)::modules)`, so nothing else can be.
-- Coherence compares a program's impls with the prelude's (DICT-SEMANTICS §6.1), but
-- never the prelude's with itself: the prelude is trusted and cannot be edited.
cohPreludeOrd : Int
cohPreludeOrd = 0

-- the prelude's own rows: the second population of the per-module sweep.
cohPreludeRows : ImplEnv -> List ImplRow
cohPreludeRows env = ieRowsOwnedBy cohPreludeOrd env

-- every USER module's rows, for the whole-graph sweep.  The prelude is absent here
-- because a program-vs-prelude pair is owned by the per-module sweep (which sees the
-- prelude and reports with the impl's own span); the whole-graph sweep would report
-- the same pair a second time, span-less.
cohRowsOf : ImplEnv -> List ImplRow
cohRowsOf env = filterList (r => ieRowOrd r /= cohPreludeOrd) (ieRowsAll env)

-- the per-module sweep's own population.  The prelude module itself checks nothing:
-- its rows are the second population, never the first.
cohRowsOwnedBy : Int -> ImplEnv -> List ImplRow
cohRowsOwnedBy cur env
  | cur == cohPreludeOrd = []
  | otherwise = ieRowsOwnedBy cur env

-- subsumes ~general ~specific: is [specific] an instance of [general]?  Only the
-- general side's vars bind (consistently: a var bound twice must see structurally
-- equal types); the specific side's vars are rigid (match only the same id).
cohSubsumes : List Mono -> List Mono -> Bool
cohSubsumes general specific
  | listLen general == listLen specific =
    isSome (matchOneSided cohStep (==) cohEqMono (zip general specific) [])
  | otherwise = False

-- Mono-space step: normalize BOTH sides (chasing links), then classify the general
-- node.  Effect rows are row-blind (TEff/TEff ⇒ MOk; TFun's row slot ignored).
cohStep : Mono -> Mono -> MStep Int Mono Mono
cohStep g0 s0 =
  let g = peelQual (normalize g0)
  let s = peelQual (normalize s0)
  match g
    TVar c => MVar (tyvarId c)
    -- The `TCon`/`TCon` pairing alone uses `sameTyConHead`; the
    -- cross-population arms stay name-only for the reason `cohGoR` gives.
    -- The cross-population ones are not separately probed — armed
    -- because the pre-split arm answered them, and because a rigid and a real
    -- head CAN both spell `__tupleN__` (see `Mono.TRigid`).  Measured instances
    -- of that forgery: `unifyN`, `matchStep` (§8 I6.2(b)).
    TCon a oa => match s
      TCon b ob => if sameTyConHead a oa b ob then MOk else MFail
      TRigid b => if a == b then MOk else MFail
      _ => MFail
    TRigid a => match s
      TRigid b => if a == b then MOk else MFail
      TCon b _ => if a == b then MOk else MFail
      _ => MFail
    TApp f1 a1 => match s
      TApp f2 a2 => MKids [(f1, f2), (a1, a2)]
      _ => MFail
    TFun a1 _ b1 => match s
      TFun a2 _ b2 => MKids [(a1, a2), (b1, b2)]
      _ => MFail
    TEff _ => match s
      TEff _ => MOk
      _ => MFail
    TAuth _ => match s
      TAuth _ => MOk
      _ => MFail
    -- `peelQual` leaves none at the head.
    TQual _ _ => MFail

-- [a] strictly more specific than [b]: b subsumes a but not a subsumes b
cohStrictlyMoreSpecific : List Mono -> List Mono -> Bool
cohStrictlyMoreSpecific a b = cohSubsumes b a && not (cohSubsumes a b)

-- [impls] are paired with each other; each is also paired with every one of [fixed]
-- (the prelude's impls), which are never paired with one another.
-- [ranked] says of two incomparable impls that another impl ranks them (`cohRanked`).
-- An impl with the heads of an earlier one of its module conflicts with that one and
-- with every other impl as that one does, so it is paired with none after it.
cohScan : CohSweep ->
  (CohImpl -> CohImpl -> Bool) ->
  List CohImpl ->
  List CohImpl ->
  CohScan
cohScan sweep ranked impls fixed = go entries (cohIndexOf entries) IdMap.empty (CohScan None None)
  where
    entries = map cohEntryOf (indexed impls)
    fixedIndex = cohIndexOf (map cohEntryOf (indexed fixed))
    go [] _ _ acc = acc
    go (e :: rest) later twins acc
      | cohScanDone acc = acc
      | IdMap.has e.cePlace twins = go rest (cohIndexDrop e later) twins acc
      | otherwise =
        let after = cohIndexDrop e later
        let (moreTwins, own) = cohScanInner sweep ranked e.ceImpl (cohCandidates
          e
          after) (
          twins,
          acc,
        )
        let (_, scanned) = cohScanInner sweep ranked e.ceImpl (cohCandidates
          e
          fixedIndex) (
          IdMap.empty,
          own,
        )
        go rest after moreTwins scanned

-- An impl with what the index files it under: its place in the scan, its interface's
-- spelling, and the head of its first argument, `None` for one that may overlap any
-- head (`cohHeadOf`).
data CohEntry = CohEntry {
  cePlace : Int,
  ceIface : String,
  ceHead : Option String,
  ceImpl : CohImpl,
}

-- One interface's impls in scan order: all of them, those with no head, and those with
-- one by it.
data CohFile = CohFile {
  cfAll : List CohEntry,
  cfHeadless : List CohEntry,
  cfByHead : OrdMap (List CohEntry),
}

cohEntryOf : (Int, CohImpl) -> CohEntry
cohEntryOf (place, e@(CohImpl iface tys _ _)) = CohEntry {
  cePlace = place,
  ceIface = iface.irName,
  ceHead = cohHeadOf tys,
  ceImpl = e,
}

-- The outermost type constructor of an impl's first argument.  `cohOverlap` refuses two
-- impls whose heads here differ, so only the other pairs need asking.
cohHeadOf : List Mono -> Option String
cohHeadOf [] = None
cohHeadOf (t :: _) = go t
  where
    go m = match peelQual (normalize m)
      TVar _ => None
      TCon n _ => Some n
      TRigid n => Some n
      TApp f _ => go f
      TFun _ _ _ => Some "->"
      TEff _ => Some "<>"
      TAuth _ => Some "@"
      TQual a _ => go a

cohIndexOf : List CohEntry -> OrdMap CohFile
cohIndexOf entries =
  fold (acc e => cohRefile (e :: _) e acc) omEmpty (reverseL entries)

-- [index] without [e], the first impl of every list that holds it.
cohIndexDrop : CohEntry -> OrdMap CohFile -> OrdMap CohFile
cohIndexDrop = cohRefile (drop 1)

-- [index] with [f] applied to each list [e] belongs in.
cohRefile : (List CohEntry -> List CohEntry) ->
  CohEntry ->
  OrdMap CohFile ->
  OrdMap CohFile
cohRefile f e index =
  let file = cohFileFor e.ceIface index
  let filed = match e.ceHead
    None =>
      CohFile { file | cfAll = f file.cfAll, cfHeadless = f file.cfHeadless }
    Some h => CohFile { file |
      cfAll = f file.cfAll,
      cfByHead =
        omInsert h (f (optionOr [] (omLookup h file.cfByHead))) file.cfByHead,
    }
  omInsert e.ceIface filed index

cohFileFor : String -> OrdMap CohFile -> CohFile
cohFileFor iface index =
  optionOr
    CohFile { cfAll = [], cfHeadless = [], cfByHead = omEmpty }
    (omLookup iface index)

-- The impls of [index] that [e] may overlap, in scan order.
cohCandidates : CohEntry -> OrdMap CohFile -> List CohEntry
cohCandidates e index =
  let file = cohFileFor e.ceIface index
  match e.ceHead
    None => file.cfAll
    Some h => cohMerge (optionOr [] (omLookup h file.cfByHead)) file.cfHeadless

-- Two lists in scan order as one.
cohMerge : List CohEntry -> List CohEntry -> List CohEntry
cohMerge [] ys = ys
cohMerge xs [] = xs
cohMerge (x :: xs) (y :: ys)
  | x.cePlace <= y.cePlace = x :: cohMerge xs (y :: ys)
  | otherwise = y :: cohMerge (x :: xs) ys

-- both classes already witnessed ⇒ nothing later can change what is reported.
cohScanDone : CohScan -> Bool
cohScanDone (CohScan (Some _) (Some _)) = True
cohScanDone _ = False

-- Do two impl occurrences name the same interface?
--
-- `sameTyConHead`, never `ifaceIdMatches`, and the two are exact inverses:
--   * `sameTyConHead n1 o1 n2 o2 = n1 == n2 && not (tyConIdsConflict o1 o2)`
--     (`frontend/ast.mdk`) — name equality, and an ABSENT origin makes NO CLAIM, so
--     it matches anything.
--   * `ifaceIdMatches a b = a /= "" && a == b` (`frontend/ast.mdk`) — absence NEVER
--     matches, not even itself.
-- `recordCandIsType`'s header states which to use when, and the rule is about the
-- QUESTION being asked, not about the table: `sameTyConHead` belongs where a false
-- REJECT would refuse a valid program (an ACCEPTANCE question); `ifaceIdMatches`
-- belongs where a false HIT is silent wrongness (a LOOKUP).
--
-- Coherence is an ACCEPTANCE question — it decides whether to reject a program — so
-- `sameTyConHead` is correct, and it is also the FAIL-LOUD direction here: an impl
-- whose `implOrigin` is still `OriginUnresolved` compares by name,
-- so no live rejection can silently vanish.  `ifaceIdMatches` in
-- this position would turn every unstamped-origin conflict into a SILENT ACCEPT,
-- which is a severity INCREASE and one no fixture in the tree would catch.
--
-- The head half is not keyed by `ifaceIdMatches` either: coherence's head comparison
-- routes through `sameTyConHead` (`cohGoR`'s `TCon` arm).
cohSameIface : IfaceRef -> IfaceRef -> Bool
cohSameIface a b = sameTyConHead a.irName a.irOrigin b.irName b.irOrigin

-- Also adds to [twins] the place of each of [l0] with the heads and the module of [e1].
cohScanInner : CohSweep ->
  (CohImpl -> CohImpl -> Bool) ->
  CohImpl ->
  List CohEntry ->
  (Map Int Unit, CohScan) ->
  (Map Int Unit, CohScan)
cohScanInner sweep ranked (e1@(CohImpl if1 xs mid1 _)) l0 (twins0, acc0) = go l0 twins0 acc0
  where
    go [] twins acc = (twins, acc)
    go (c :: rest) twins acc =
      let e2 = c.ceImpl
      let (CohImpl if2 ys mid2 _) = e2
      if cohScanDone acc then
        (twins, acc)
      else if not (cohSameIface if1 if2 && cohOverlap xs ys) then
        go rest twins acc
      else if cohMutuallySubsumes xs ys then
        go
          rest
          (if mid1 == mid2 then IdMap.insert c.cePlace () twins else twins)
          (cohKeepHard sweep e1 e2 acc)
      else
        go rest twins (cohClassify sweep ranked e1 e2 acc)

-- Whether an impl at the two heads' common instance is in scope wherever both of
-- [e1] and [e2] are.  It is then more specific than both at every goal that matches
-- both, so no such goal is ambiguous (DICT-SEMANTICS §6 C1).  A module that sees both
-- impls sees all that the later-declared one's module does.
cohRanked : ModuleCtx -> ImplEnv -> CohImpl -> CohImpl -> Bool
cohRanked mctx env (CohImpl iface xs mid1 _) (CohImpl _ ys mid2 _) =
  match cohCommonInstance xs ys
    None => False
    Some common =>
      let envs = mctx.mcGraph.declEnvsRef.value
      let reader =
        if mid1 == mid2 || moduleReaches envs.deReach mid1 mid2 then
          mid1
        else
          mid2
      let ranks row =
        cohSameIface iface (ieRowIface row)
          && (match cohImplOfRow mctx row
            CohImpl _ zs _ _ => cohMutuallySubsumes common zs)
      any ranks (ieRowsAll (ieScopedFor reader envs env))

-- The HARD pair [e1], [e2]: each one's heads are an instance of the other's.
--
-- This is reported where the impls are declared because a goal cannot show it: of two
-- impls with α-equal heads `findMostSpecificEntry` finds each as specific as the other
-- and answers the first, so nothing at the goal says that there were two.
--
-- A program impl α-equal to a PRELUDE impl is this arm's class too: the per-module
-- sweep pairs each program impl with the prelude's impls (DICT-SEMANTICS §6.1), so a
-- user `impl Display String` is rejected at the program's impl.  A strictly more
-- specific program impl is coherent and wins on every engine.
cohKeepHard : CohSweep -> CohImpl -> CohImpl -> CohScan -> CohScan
cohKeepHard sweep (e1@(CohImpl _ xs mid1 _)) (CohImpl _ ys mid2 _) (scan@(CohScan hard soft))
  -- A pair the sweep does not own contributes nothing: it is not incomparable either.
  | isSome hard || not (cohHardInScope sweep mid1 mid2) = scan
  | otherwise =
    CohScan (Some (cohHardMsg e1 xs ys mid1 mid2, cohImplLoc e1)) soft

-- Classify an overlapping pair that is not HARD.  A strict specialization either way is
-- coherent (most-specific-wins ranks it) and contributes nothing.  With neither, the two
-- are incomparable, which is SOFT unless they are [ranked].  The first of a class is
-- the one reported.
cohClassify : CohSweep ->
  (CohImpl -> CohImpl -> Bool) ->
  CohImpl ->
  CohImpl ->
  CohScan ->
  CohScan
cohClassify sweep ranked (e1@(CohImpl _ xs mid1 _)) (e2@(CohImpl _ ys mid2 _)) (CohScan hard soft)
  | cohStrictlyMoreSpecific xs ys = CohScan hard soft
  | cohStrictlyMoreSpecific ys xs = CohScan hard soft
  | not (cohSoftInScope sweep mid1 mid2) = CohScan hard soft
  | cohUnrelated sweep mid1 mid2 =
    CohScan
      (cohKeepFirst
        hard
        (Some (
          cohUnrelatedMsg (cohImplIfaceName e1) xs ys mid1 mid2,
          cohImplLoc e1,
        )))
      soft
  | ranked e1 e2 = CohScan hard soft
  | otherwise =
    CohScan
      hard
      (cohKeepFirst
        soft
        (Some (
          cohIncomparableMsg (cohImplIfaceName e1) xs ys mid1 mid2,
          cohImplLoc e1,
        )))

-- Which sweep OWNS a soft (⊑-incomparable) pair.  Two sweeps run over overlapping
-- inputs: `checkCoherence` over ONE module's own impls and `globalCoherenceConflict`
-- over every user module's impls (real mids).  A pair
-- whose two impls live in the SAME module is seen by BOTH — the per-module one with a
-- real span, the global one span-less (#414) — so recording it in both makes
-- `run`/`build` print it TWICE where `check` prints it once.  The global sweep's
-- unique contribution is the pair that SPANS two modules, which no per-module sweep
-- can see; that is the only soft pair it should claim.
--
-- Only the soft pair is held to one sweep.  A hard pair inside one module is still
-- reported by both.
-- The answer depends on the sweep, not on the shape of the module ids: the
-- per-module sweep's intra-module pair arrives as `(m, m)`, and a test of the ids
-- would drop it.
--
-- The sweep tag says outright what the mid shapes were being read to infer:
--   * `CohSweepOwn` — the per-module sweep.  Its input is ONE module's own rows, so
--     every pair it sees is intra-module BY CONSTRUCTION and it owns all of them.
--     It answers `True` unconditionally.
--   * `CohSweepGlobal` — the whole-graph sweep.  It owns only the pair that SPANS two
--     modules; the intra-module ones already belong to the sweep above.
cohSoftInScope : CohSweep -> String -> String -> Bool
cohSoftInScope CohSweepOwn _ _ = True
cohSoftInScope (CohSweepGlobal _) mid1 mid2 = cohIsCrossModule mid1 mid2

-- Whether an incomparable pair sits in two modules neither of which imports the
-- other (DICT-SEMANTICS §8 I5.4).  Each module then reads only its own impl of the
-- pair, so an open goal commits differently in each and no goal site in either
-- sees the overlap.  A module `deReach` has no row for reaches nothing.
cohUnrelated : CohSweep -> String -> String -> Bool
cohUnrelated CohSweepOwn _ _ = False
cohUnrelated (CohSweepGlobal reach) mid1 mid2 =
  cohIsCrossModule mid1 mid2
    && not (moduleReaches reach mid1 mid2)
    && not (moduleReaches reach mid2 mid1)

-- Which sweep OWNS a HARD (mutually-subsuming) pair.  #1449 / F8: the SAME rule as
-- `cohSoftInScope`, and it is a delegation rather than a copy so the two classes can
-- never drift apart silently.
--
-- This is the narrowing `cohSoftInScope`'s header declined to make, now made
-- deliberately.  That header said, of the hard class: "The HARD class double-reports
-- the same way, and that is PRE-EXISTING … so narrowing it here would be an unrelated
-- behaviour change riding this one, and one that moves error goldens."  It is no
-- longer unrelated: the double report IS #1449's shape, and it is user-visible on the
-- most ordinary program there is.  Measured before this change, on a single file with
-- two `impl Foo Int`, `medaka check --json` emitted the identical
-- `T-CONFLICTING-IMPL` message TWICE — once with the declaration's real span (from the
-- per-module sweep, `checkCoherence` / `CohSweepOwn`) and once span-less (from this
-- whole-graph sweep, prepended by `attachCoherenceConflict`, which `driveGraphK` and
-- the keyed arm of `checkModulesDiagsChain` both call.  An IMPORT-BEARING two-module
-- program whose overlap is entry-module-local double-reports identically, so the
-- double report is not specific to one module.  Per-module sweep and whole-graph
-- sweep each report the pair: one with the declaration span, one without it.
--
-- NOT loud→silent, and here is why that is a claim and not a hope.  The pair this
-- now declines is INTRA-module, and the per-module sweep's population
-- (`cohRowsOwnedBy cur`) contains every one of that module's own rows by
-- construction, with `foldModules` running the worker for EVERY module in the graph.
-- So the union of the per-module sweeps already covers every intra-module pair the
-- whole-graph sweep could see, WITH a span, which is strictly the better diagnostic.
-- The whole-graph sweep's unique contribution -- the pair that SPANS two modules, which
-- no per-module sweep can see -- is exactly what this predicate keeps.  Control
-- measured across the change: two modules each declaring `impl Foo Int` for a third
-- module's interface still reports `Conflicting `impl Foo`. Defined in amod and main`,
-- once.
--
-- The one residual hole is `runFinalChecks`' documented `-1` ordinal sentinel, at which
-- `checkCoherence` sweeps no rows: an intra-module hard pair would then be reported by
-- NEITHER sweep.  That path is unreachable today and `ordinalSentinelGuard` already
-- pushes a loud `T-INTERNAL-ORDINAL` error when it is taken, so the failure announces
-- itself rather than accepting silently.
cohHardInScope : CohSweep -> String -> String -> Bool
cohHardInScope sweep mid1 mid2 = cohSoftInScope sweep mid1 mid2

-- each head matches the other, i.e. they are α-equal up to renaming (`cohSubsumes`
-- is one-sided matching, so mutual matching means each is an instance of the other).
cohMutuallySubsumes : List Mono -> List Mono -> Bool
cohMutuallySubsumes xs ys = cohSubsumes xs ys && cohSubsumes ys xs

cohKeepFirst : Option a -> Option a -> Option a
cohKeepFirst (Some x) _ = Some x
cohKeepFirst None y = y

-- HARD wording.  When the two impls come from DIFFERENT modules (mid1 /= mid2), the message names BOTH owning modules (the cross-module global-
-- coherence case, D3/WS-2 — which is exactly the duplicate-instance class).
cohHardMsg : CohImpl -> List Mono -> List Mono -> String -> String -> String
cohHardMsg e1 xs ys mid1 mid2
  | cohPairsPrelude mid1 mid2 = cohPreludeOverlapMsg (cohImplIfaceName e1) xs ys
  | cohIsCrossModule mid1 mid2 =
    cohCrossModuleMsg (cohImplIfaceName e1) mid1 mid2
  | otherwise = cohOverlapMsg (cohImplIfaceName e1) xs ys

-- Whether one impl of the pair is the prelude's.  The per-module sweep pairs a
-- module's own rows (first) with the prelude's (second), so the prelude's is [mid2].
cohPairsPrelude : String -> String -> Bool
cohPairsPrelude mid1 mid2 = mid1 == preludeModuleId || mid2 == preludeModuleId

cohIsCrossModule : String -> String -> Bool
cohIsCrossModule mid1 mid2 = mid1 /= mid2

-- SOFT wording (`W-INCOMPARABLE-IMPLS`).  Carries the "Warning: " prefix the
-- `matchWarnings` channel's text renderers expect and `stripWarnPrefix` removes for
-- the structured `--json` form.  ERROR-QUALITY: it states the rule that was violated
-- in the user's own vocabulary (these two heads, this interface), says the acceptance
-- consequence rather than asserting the program is wrong — because under (c) it may
-- not be — and puts the SPEC's remedy first.  It does not advise making the heads
-- disjoint or wrapping one type in a newtype: that is the wrong fix here (#614).
-- A pair with the prelude names the prelude's impl as such rather than by module id,
-- as `cohPreludeOverlapMsg` does: the program's own module id differs between verbs.
cohIncomparableMsg : String ->
  List Mono ->
  List Mono ->
  String ->
  String ->
  String
cohIncomparableMsg iface xs ys mid1 mid2 = match cohPpPair xs ys
  (s1, s2) =>
    if cohPairsPrelude mid1 mid2 then
      "Warning: overlapping impls of \{iface}: neither \{s1} nor the prelude's \{s2} is more specific than the other, so a goal matching both has no impl to pick"
    else
      "Warning: overlapping impls of \{iface}\{cohWhereSuffix mid1 mid2}: neither \{s1} nor \{s2} is more specific than the other, so a goal matching both has no impl to pick"

cohWhereSuffix : String -> String -> String
cohWhereSuffix mid1 mid2
  | cohIsCrossModule mid1 mid2 = " (defined in `\{mid2}` and `\{mid1}`)"
  | otherwise = ""

cohImplIface : CohImpl -> IfaceRef
cohImplIface (CohImpl i _ _ _) = i

-- The SPELLING, for the message renderers alone.  Every `coh*Msg`
-- below keeps its `String` parameter deliberately — the rendered wording is pinned
-- byte-for-byte by error goldens.  Reading
-- `.irName` through a named projection rather than at each call site keeps the
-- "identity decides, spelling only prints" split visible.
cohImplIfaceName : CohImpl -> String
cohImplIfaceName e = (cohImplIface e).irName

cohImplLoc : CohImpl -> Option Loc
cohImplLoc (CohImpl _ _ _ l) = l

-- push the SOFT (condition-(a)-only) coherence finding onto the typecheck WARNING
-- channel.  `matchWarnings`, NOT `recordTypeError` with severity 2 — see
-- `matchWarnings`' own note: `recordTypeError` arms `typeErrorsSticky` (aborts
-- build/run) and bumps `errorsDetected` (steers `erredDuring`-gated inference)
-- unconditionally, without reading severity, so a severity-2 push there keeps BOTH of
-- an error's side effects and still renders as severity 1.  A demotion has to change
-- channel, not just the number.
pushCoherenceWarning : ModuleCtx -> Option Loc -> String -> Unit
pushCoherenceWarning mctx loc msg =
  let warning =
    TcDiag
      WIncomparableImpls
      2
      (orElseLoc loc mctx.mcLoc)
      msg
      (Some cohIncomparableHelp)
      None
      TcAlone
  mctx.mcCells.matchWarnings := warning :: mctx.mcCells.matchWarnings.value

-- run coherence over USER decls; push at most one HARD conflict into typeErrors and
-- at most one SOFT one onto the warning channel.  The impls are scanned in REVERSE
-- declaration order to mirror the oracle, whose env.impls is built by prepending each
-- entry (`entry :: !(env.impls)`) — so the conflict message names the later-declared
-- impl as the first head, byte-identical.
-- The input is `IE`'s rows for THIS module, not a decl list.
-- [cur] is the reading module's ordinal.  Its own rows are paired with each other and
-- with the prelude's rows (`cohPreludeRows`), never prelude with prelude.
--
-- The rows are exactly the module's own desugared decls' impls: `ieRowsOwnedBy
-- ordHere` returns the rows `implRowsOf` built from `demDecls` at that ordinal,
-- in decl order, with no transform between the driver's stamp and this scan.
export
checkCoherence : ModuleCtx -> ImplEnv -> Int -> Unit
checkCoherence mctx env cur = match (cohScan
  CohSweepOwn
  (cohRanked mctx env)
  (reverse (map (cohImplOfRow mctx) own))
  (map (cohImplOfRow mctx) (filterList sharesIface (cohPreludeRows env))))
  CohScan hard soft =>
    cohPushHard mctx hard
    cohPushSoft mctx soft
  where
    own = cohRowsOwnedBy cur env
    ifaces = omFromNames (map (r => (ieRowIface r).irName) own) omEmpty
    sharesIface r = omHasKey (ieRowIface r).irName ifaces

cohPushHard : ModuleCtx -> Option (String, Option Loc) -> Unit
cohPushHard _mctx None = ()
cohPushHard mctx (Some (msg, loc)) =
  pushTypeErrorAt mctx TConflictingImpl loc msg

cohPushSoft : ModuleCtx -> Option (String, Option Loc) -> Unit
cohPushSoft _mctx None = ()
cohPushSoft mctx (Some (msg, loc)) = pushCoherenceWarning mctx loc msg

-- ── the superinterface rule for impl declarations (DICT-SEMANTICS §3 W-super) ──
-- Checks each impl in [userDecls] against every direct super of its interface; see
-- `checkImplSuperContexts`.  The supers come from `CE` at the reading ordinal [cur],
-- keyed by the impl's `implOrigin`.  Existence of a super impl is asked of every
-- `IE` row in [ie]'s scope (`ieRowsAll`: the module, the prelude and its transitive
-- imports), as it is for dispatch; a row counts only when its own interface identity
-- is the super's `superOrigin`, never a same-spelled interface.
--
-- The rows are listed only for a super goal no instance answers: listing them costs the
-- whole graph's impls, and nearly every goal has an instance.
export
checkSuperImpls : ModuleCtx -> List Decl -> ClassEnv -> ImplEnv -> Int -> Unit
checkSuperImpls mctx userDecls ce ie cur =
  each
    (checkImplSuperContexts mctx (typeDeclLocs userDecls) ce cur ie)
    userDecls

-- DICT-SEMANTICS §3, the declaration rule for supers: a dictionary for `C ts` carries
-- one for each direct super `D` of `C` at the same arguments, built by the instance
-- `D ts` selects, so that instance's `requires` is part of what `C ts` owes.  The impl
-- must entail it from its own `requires` (with their supers), at its head with the
-- head variables rigid, or every binder that reduces `C ts` drops it.  A goal of the
-- selected instance's context is reduced through the instances as W3-inst's are; a
-- leaf that is no given is reported at the impl.  A super goal no given answers and
-- no impl row covers (`superRowExists`) is a missing super impl, reported at the impl
-- whether its head is concrete or parametric.  Direct supers suffice because every
-- impl is checked, the super's own impl included.  An impl whose head is refused is not
-- checked: a super goal at that head asks for an impl no program may write.
--
-- A finding is at the interface name of a written `impl`; a derived one is reported at the `data`/`newtype` declaration that produced it, and
-- its remedies are a `deriving` clause or a hand-written impl, since a `deriving`
-- clause takes no `requires`.
checkImplSuperContexts : ModuleCtx ->
  OrdMap Loc ->
  ClassEnv ->
  Int ->
  ImplEnv ->
  Decl ->
  Unit
-- Bound: top level, not a local `go`: `test/catch_all_census.ledger` lists top-level
-- functions only, so a local walker would hide the wildcard arm over `Decl` from the
-- audit that visits every catch-all when an AST constructor is added.
-- lint-disable-next-line rule-threaded-invariant
checkImplSuperContexts mctx declLocs ce cur ie (DAttrib _ d) =
  checkImplSuperContexts mctx declLocs ce cur ie d
checkImplSuperContexts mctx declLocs ce cur ie (DImpl { iface, tys, reqs, implOrigin = o, implSource, ... }) =
  let (derived, loc) = match implSource
    WrittenImpl at => (False, at)
    DerivedImpl _ => (True, derivedImplDeclLoc declLocs tys)
  match ceLookupAt (regKeyOfTab (ifaceTabKey o iface)) cur ce
    Some r if listLen (ceRowTyparams r) == listLen tys
      && isNonEmptyL (ceRowSupers r)
      && not
        (implHeadRefused
          mctx
          ce
          cur
          IfaceRef { irName = iface, irOrigin = o }
          implSource
          tys) =>
      let (implTvMap, headSig, headMonos) = implHeadMonos mctx tys
      let roots = implHeadTypeVarRoots implTvMap
      let headIds = omFromNames (map (p => intToString (snd p)) roots) omEmpty
      let declared = map (requirePredicateSlot mctx headSig implTvMap) reqs
      let givens =
        declared
          ++ flatMap
            (s => map fst (predicateSlotKnownSupers mctx.mcGraph s))
            declared
      let subject = "impl \{iface} \{join " " (map ppTyAtom tys)}"
      let check = SuperCheck {
        scSubject = subject,
        scRoots = roots,
        scHeadIds = headIds,
        scGivens = givens,
        scLoc = loc,
        scDerived = derived,
      }
      let argsOf =
        sup =>
          mapAll
            (p => lookupPos p (ceRowTyparams r) headMonos)
            (superParamsOf sup)
      fold
        (_ sup => match argsOf sup
          Some supArgs =>
            let supRef = superIfaceRef sup
            let covered =
              _ =>
                superRowExists
                  (siteFor mctx)
                  headIds
                  (ieRowsAll ie)
                  supRef
                  supArgs
            checkSuperInstanceContext mctx check supRef supArgs covered
          None => ())
        ()
        (ceRowSupers r)
    _ => ()
checkImplSuperContexts _mctx _ _ _ _ _ = ()

-- Whether the declaration checks refuse the head [tys] of an impl of [iface]: the same
-- judgments again, read off the detection counter, which a report already made still moves.
-- Those made for every impl before this one are asked again only in a program that has an
-- error.
implHeadRefused : ModuleCtx ->
  ClassEnv ->
  Int ->
  IfaceRef ->
  ImplSource ->
  List Ty ->
  Bool
implHeadRefused mctx ce cur iface source tys =
  let site = implIfaceLoc source
  let judged _ =
    refuseImplHeadRows mctx site tys
    checkImplHeadKinds mctx (kindScopeOf mctx) ce cur iface site tys []
  fst (erredDuring mctx (_ => implHeadMonos mctx tys))
    || mctx.mcGraph.typeErrorsSticky.value && fst (erredDuring mctx judged)

-- The span of the `data`/`newtype` declaration a derived impl's head names.
derivedImplDeclLoc : OrdMap Loc -> List Ty -> Option Loc
derivedImplDeclLoc declLocs tys = match flatMap tyConNamesInTy tys
  [n] => omLookup n declLocs
  _ => None

-- The name token of each `data` and `newtype` declaration, the first of a name.
typeDeclLocs : List Decl -> OrdMap Loc
typeDeclLocs decls = omFromPairs (reverseL (flatMap declNameLocs decls)) omEmpty

declNameLocs : Decl -> List (String, Loc)
declNameLocs (DAttrib _ d) = declNameLocs d
declNameLocs (DData { dataName, dataNameLoc = (Some l), ... }) = [(dataName, l)]
declNameLocs (DNewtype { newtypeName, newtypeNameLoc = (Some l), ... }) =
  [(newtypeName, l)]
declNameLocs _ = []

-- What one impl's super-context check reads at every goal: how the impl is named,
-- the head variables and their printed names, the `requires` it declares (with their
-- supers), and where a finding is reported.
data SuperCheck = SuperCheck {
  scSubject : String,
  scRoots : List (String, Int),
  scHeadIds : OrdMap Unit,
  scGivens : List PredicateSlot,
  scLoc : Option Loc,
  scDerived : Bool,
}

-- The goals below [iface] [args] that no given answers: a goal over variables alone,
-- or one no instance selects with the head variables rigid, or one whose selected
-- instance writes another effect row or authority (EFFECTS-SEMANTICS §6.9).  Bounded by the shared
-- `requires` measure, a cycle or a runaway chain reported at the impl's span.  Each
-- goal is solved once per walk (`solvedOnWalk`).
checkSuperInstanceContext : ModuleCtx ->
  SuperCheck ->
  IfaceRef ->
  List Mono ->
  (Unit -> Bool) ->
  Unit
checkSuperInstanceContext mctx sc sup supArgs covered
  | anyList (givenAnswers sup supArgs) sc.scGivens = ()
  | otherwise = match declaredHeadInstance site sc.scHeadIds sup supArgs
    DeclaredHeadDiffers => reportMissingSuperImpl mctx sc sup supArgs
    DeclaredNoMatch =>
      if not (covered ()) then reportMissingSuperImpl mctx sc sup supArgs
    DeclaredContext ctx =>
      let walk = reqWalkStart mctx.mcGraph
      let leaves = flatMap (g => superContextLeaves walk (fst g) (snd g)) ctx
      fold (_ leaf => reportSuperContextLeaf mctx sc sup supArgs leaf) () leaves
  where
    site = { siteFor mctx | sxSite = sc.scLoc }

    superContextLeaves walk iface args
      | anyList (givenAnswers iface args) sc.scGivens = []
      | not (anyConcreteHead args) = [(iface, args)]
      | otherwise =
        match reqWalkReported mctx sc.scLoc (reqWalkEnter walk iface args)
          None => []
          Some next => solvedOnWalk
            mctx
            next
            iface
            args
            (_ => match declaredHeadInstance site sc.scHeadIds iface args
              DeclaredHeadDiffers | DeclaredNoMatch => [(iface, args)]
              DeclaredContext ctx =>
                flatMap (g => superContextLeaves next (fst g) (snd g)) ctx)

-- Whether some impl of the super [sup] holds at the super goal [supArgs], the impl's head
-- variables rigid: one substitution for the whole vector, rows and authorities included,
-- so `impl D (Pair a a)` covers neither `D (Pair a b)` nor `D (Pair Int Bool)`, and
-- `impl D a a` does not cover two arrows whose rows differ.  Rows are graph-wide, so a
-- super impl declared downstream counts.  A super goal that several impls hold at is
-- covered, whichever a use selects.
superRowExists : SiteCtx ->
  OrdMap Unit ->
  List ImplRow ->
  IfaceRef ->
  List Mono ->
  Bool
superRowExists site headIds rows sup supArgs =
  anyList
    (row =>
      sameIfaceDecl (ieRowIface row) sup
        && declaredRowHolds site headIds supArgs row)
    rows

-- The printed-name table a super-context finding renders its goals with.
superNamed : SuperCheck -> Ref TypeNames
superNamed sc = Ref (typeNamesOf (map (p => (snd p, fst p)) sc.scRoots))

-- The super is named by its spelling, as the checked impl's own interface is, so
-- the text is the same on every verb and at every head.  A derived impl's remedy is
-- the `deriving` clause when the super is derivable, else the hand-written impl.
reportMissingSuperImpl : ModuleCtx ->
  SuperCheck ->
  IfaceRef ->
  List Mono ->
  Unit
reportMissingSuperImpl mctx sc sup supArgs =
  let subject = sc.scSubject
  let derived = sc.scDerived
  let named = superNamed sc
  let written = writtenIfaceHere mctx sup
  let goal = "\{written.wiName} \{join " " (ppEach named (Ref 0) 3 supArgs)}"
  let missing = "requires the superinterface `\{goal}`, which no impl covers"
  pushNamingIface mctx TMissingSuperImpl sc.scLoc written (if not derived then
    "`\{subject}` \{missing}; add an `impl \{goal}` covering it, or add `requires \{goal}` to the impl"
  else if derivableIface sup.irName then
    "`\{subject}` (derived) \{missing}; add `\{sup.irName}` to the type's `deriving` clause, or add an `impl \{goal}`"
  else
    "`\{subject}` (derived) \{missing}; add an `impl \{goal}`")

-- A leaf over head variables names the `requires` to add; a ground one names the
-- missing instance.  A leaf mentioning a variable the head does not bind has no
-- `requires` to name and is left to the goal's use.
reportSuperContextLeaf : ModuleCtx ->
  SuperCheck ->
  IfaceRef ->
  List Mono ->
  (IfaceRef, List Mono) ->
  Unit
reportSuperContextLeaf mctx sc sup supArgs (iface, args) =
  let subject = sc.scSubject
  let derived = sc.scDerived
  let loc = sc.scLoc
  let ids = flatMap monoUnboundIds args
  let named = superNamed sc
  let argsText = join " " (ppEach named (Ref 0) 3 args)
  let superGoal =
    "\{qualifiedIfaceLabel sup} \{join " " (ppEach named (Ref 0) 3 supArgs)}"
  let pred = "\{qualifiedIfaceLabel iface} \{argsText}"
  let written = writtenIfaceHere mctx iface
  let predBare = "\{written.wiName} \{argsText}"
  if isEmptyL ids then
    pushNamingIface
      mctx
      TNoImpl
      loc
      written
      (superContextNoImplMsg subject derived superGoal pred predBare)
  else if allList (i => containsI i (map snd sc.scRoots)) ids then
    pushNamingIface
      mctx
      TImplMissingRequires
      loc
      written
      (superContextUndeclaredMsg subject derived superGoal pred predBare)

-- ── P0-17: impl-completeness check ─────────────────────────────────────────
-- An `impl Iface Ty…` that defines only SOME of the interface's methods would
-- `check` clean, then PANIC at runtime
-- (`E-PANIC: unbound identifier: <method>`) when a missing method is dispatched —
-- a run≠check hole.  For each impl, verify every REQUIRED interface method (one
-- declared WITHOUT a default body) is defined by the impl body; each missing one
-- is a located `T-INCOMPLETE-IMPL` error, so check/run/build all reject instead of
-- deferring to a runtime panic.
--
-- Runs POST-desugar (from the typecheck cores), which is the ONLY stage where both
-- sets are cleanly visible with defaults distinguishable:
--   • desugar's mergeIfaceDefaults has coalesced each interface method's split
--     signature-entry (`lt : …`, default None) and body-entry (`lt x y = …`,
--     default Some) into ONE `IfaceMethod` carrying the merged Option MethodDefault.
--     PRE-merge the sig-only `None` entry would make every defaulted method (Ord's
--     lt/gt/…) look REQUIRED → hundreds of false positives across core/stdlib.
--   • an impl's defined set is exactly what it writes: a method it leaves to its
--     interface's default is a disposition row, not a clause, so the defined set
--     cannot mask a genuinely-missing required method.
-- The interface decl is resolved out of stage K's `CE` at the reading module's
-- ordinal (`ceRequiredAt`), so an IMPORTED interface resolves exactly as a local one
-- does; [iterDecls] (this module's own decls) are the impls to check.  Unknown
-- interface (not in scope) → skip (a distinct error is reported elsewhere), as
-- `checkImplSuperContexts` skips one.
--
-- One checker serves both driver modes.  It looks the interface up by the impl's own
-- `implOrigin`, never by a bare first-match scan over the decl list, so where a USER
-- interface shadows a prelude one by spelling, a user impl is checked against the
-- user interface's required set.
pushIncompleteImpl : ModuleCtx -> (Option Loc, String) -> Unit
pushIncompleteImpl mctx (loc, msg) =
  pushTypeErrorOnceAt mctx TIncompleteImpl loc msg

-- Required-ness is prePass-INVARIANT: `requiredMethodNames` reads only the presence
-- of `IfaceMethod`'s third position, and the prePass rewrite touches only a
-- `Some (…, e)` arm's body, so building `CE` from raw `demDecls` cannot change the
-- required-ness.
export
checkImplCompletenessMap : ModuleCtx -> ClassEnv -> Int -> List Decl -> Unit
checkImplCompletenessMap mctx ce cur iterDecls =
  each
    (pushIncompleteImpl mctx)
    (flatMap (implCompletenessMsgsOfMap ce cur) iterDecls)

-- `implOrigin` is read beside `iface` in the same
-- record pattern, so the identity and the name it qualifies cannot drift apart.
implCompletenessMsgsOfMap : ClassEnv -> Int -> Decl -> List (Option Loc, String)
implCompletenessMsgsOfMap ce cur x0 = go x0
  where
    go (DAttrib _ d) = go d
    go (DImpl { iface, tys, methods, implOrigin = o, implSource, ... }) =
      match ceRequiredAt (regKeyOfTab (ifaceTabKey o iface)) cur ce
        None => []  -- unknown interface (reported elsewhere) → skip
        Some required =>
          let defined = omFromNames (map implMethodName methods) omEmpty
          match filter (m => not (omHasKey m defined)) required
            [] => []
            missing => [
              (implIfaceLoc implSource, missingImplMethodMsg iface tys missing),
            ]
    go _ = []

-- The row set is `ceRowsOwnedBy` of stage K's `CE`: the reading module's own
-- interfaces, not the visible prefix: an imported
-- interface's phantom method is reported once, at the module that declares it,
-- not once per importer.  See `ceRowsVisibleAt`/`ceRowsOwnedBy` for why the two
-- populations are kept apart.
--
-- `classEnvDeclFact` peels `DAttrib`, so an attributed interface reaches `CE` as a
-- row like any other.
export
checkPhantomMethods : ModuleCtx -> ClassEnv -> Int -> Unit
checkPhantomMethods mctx ce cur =
  each
    ((loc, msg) => pushTypeError (mctxAtIfSome loc mctx) TPhantomMethod msg)
    (flatMap phantomMethodMsgs (ceRowsOwnedBy cur ce))

-- Each message with the span of the method's declared type it is about, or of
-- the interface's name when that type carries none (a default with no signature).
phantomMethodMsgs : CeRow -> List (Option Loc, String)
phantomMethodMsgs r =
  map
    (m => (orElseLoc (fst m) (ceRowLoc r), snd m))
    (flatMap
      (phantomMethodMsg (ceRowIfaceName r) (ceRowTyparams r))
      (ceRowMethods r))

phantomMethodMsg : String ->
  List String ->
  (String, Ty, List (String, List Kind)) ->
  List (Option Loc, String)
phantomMethodMsg ifaceName typarams (mname, mty, _) =
  if isEmptyL typarams then
    []
  else if anyMember (tyVarNames mty) typarams then
    []
  else
    let noun = if listLen typarams == 1 then "parameter" else "parameters"
    [
      (
        firstTyLoc mty,
        "method `\{mname}` of interface `\{ifaceName}` does not mention the interface \{noun} \{join ", " (map backticked typarams)}, so it cannot be dispatched",
      ),
    ]

-- ── D3 / WS-2 part-2: GLOBAL (cross-module) coherence ──────────────────────
-- Per-module coherence accepts two DIFFERENT modules that
-- each define `impl C T` for the SAME instance — each module is locally coherent,
-- but jointly they are incoherent (silent dispatch ambiguity).  This pass scans
-- the joint impl set over ALL USER modules (the prelude is paired by the per-module
-- sweep, which reports with the impl's own span).
-- Each CohImpl carries the id of the module that PHYSICALLY declares it; imports do
-- NOT copy impl decls, so the joint set has exactly one entry per definition and a
-- structural (iface, head-tys) overlap already distinguishes distinct definitions —
-- no occurrence-dedup needed.  A conflict between two distinct modules is reported
-- naming BOTH (cohCrossModuleMsg via cohHardMsg's cross-module branch, or the
-- `(defined in …)` suffix `cohWhereSuffix` adds to the soft warning).
-- The joint impl set is `cohRowsOf` over the whole-graph `IE`, which leaves out the
-- prelude's rows, and the one-entry-per-definition property is `ieRows`' by
-- construction (imports copy no rows either).
--
-- the first cross-module coherence conflict of EACH CLASS (if any) as bare messages
-- — `(hard, soft)`, the same split `checkCoherence` reports, so the cross-module path
-- demotes the ⊑-incomparable class exactly as the per-module one does.
-- Callers that thread errs as a VALUE (`checkModulesEntryFromDiags`) prepend these
-- themselves,
-- rather than relying on the typeErrors ref (cleared per-module by `freshModuleCtx`).
--
-- #414: this deliberately DROPS the blame-span `cohScan` returns.
-- Both consumers attach the diagnostic to the ENTRY module, but the span belongs to
-- whichever module declares the offending impl — and the `--json`/human renderers
-- key a diagnostic's file by the GROUP it is filed under, NOT by the filename
-- inside its own `Loc`.  Attaching a foreign span therefore renders a caret at that
-- line/col in the WRONG file.  Measured, with the impl 40 lines into a dependency:
--     ./main.mdk:42:7: Conflicting `impl C`. Defined in amod and bmod
-- — main.mdk is 5 lines long, so the caret block cannot even render.  That is worse
-- than the file-start default: a confidently wrong location beats an obviously
-- fabricated one only at misleading the reader.  The cross-module wording already
-- names BOTH owning modules, which is the locating information that actually helps
-- here.  Attaching a real span needs the renderers to honour `Loc`'s own filename
-- (a driver/diagnostics.mdk change, well beyond an S3 caret fix).
-- The input is the whole-graph `IE`, prelude carved out.
--
-- Order matters, because `cohScanInner` keeps the first pair per class over a
-- `reverse`-ed list and the wording names `e1` first.  `ieRows` is built by
-- `buildImplEnvGo` over the modules in ordinal order (dependency-first, offset by the
-- prelude at 0) and within a module by `implDeclFacts = flatMap implDeclFact prog`, in
-- decl order.  `cohRowsOf` removes the prelude before the `reverse` below, so the
-- filtered list's head is the first user module.
-- [reach] is `deReach`: an incomparable pair whose modules do not import each other
-- is a hard conflict (`cohUnrelated`).
globalCoherenceConflict : ModuleCtx ->
  OrdMap (OrdMap Unit) ->
  ImplEnv ->
  (Option String, Option String)
globalCoherenceConflict mctx reach env =
  match (cohScan
    (CohSweepGlobal reach)
    (cohRanked mctx env)
    (reverse (map (cohImplOfRow mctx) (cohRowsOf env)))
    [])
    CohScan hard soft => (map fst hard, map fst soft)

-- The same over the graph [mctx] belongs to.
export
graphCoherenceConflict : ModuleCtx -> (Option String, Option String)
graphCoherenceConflict mctx =
  let envs = mctx.mcGraph.declEnvsRef.value
  globalCoherenceConflict mctx envs.deReach envs.deImpls

-- True for a DImpl whose head types carry NO type variable (a monomorphic receiver like
-- `Eq Outer` / `Debug (List Int)`); False for a parametric head (`Eq (List a)`) and every
-- non-impl decl (which contributes no impl body regardless).
implHeadGround : Decl -> Bool
implHeadGround (DAttrib _ d) = implHeadGround d
implHeadGround (DImpl { tys, ... }) = isEmptyL (flatMap tyVarNames tys)
implHeadGround _ = False

-- True for a DImpl whose head types carry at least one type variable (a parametric
-- receiver like `Eq (List a)`); False for a ground head and every non-impl decl.  The
-- exact complement of implHeadGround over DImpl decls, so the two filters partition the
-- impls without double-inferring any (and both skip non-impl decls).
implHeadParametric : Decl -> Bool
implHeadParametric (DAttrib _ d) = implHeadParametric d
implHeadParametric (DImpl { tys, ... }) = isNonEmptyL (flatMap tyVarNames tys)
implHeadParametric _ = False

-- C8b: default-body type-checking runs UNCONDITIONALLY (checks
-- ALL default bodies regardless of whether they carry method-level constraints),
-- on every driver — a driver that skipped the unconstrained defaults
-- (Ord.lt/gt/min/max, Foldable.length/isEmpty, Filterable.filter, …) would
-- silently accept a bad default body.  The constrained branch still registers dict slots (needed
-- for the emit/dict path); the unconstrained branch only type-checks — safe on
-- the plain-check path (the givens registered are harmless; reset by `freshModuleCtx`).
export
inferDefaultBodies : TcEnv -> List Decl -> Unit
inferDefaultBodies _env [] = ()
inferDefaultBodies env (d :: rest) =
  inferOneIfaceDefaults env d
  inferDefaultBodies env rest

inferOneIfaceDefaults : TcEnv -> Decl -> Unit
inferOneIfaceDefaults env (DAttrib _ d) = inferOneIfaceDefaults env d
-- Type each default body against the
-- interface's OWN method scheme (built from [typarams]+[methods]), NOT
-- `lookupVar env mname`.  On the flat single-file check path a user top-level
-- funDef can SHADOW a method name (e.g. map.mdk's `isEmpty : Map k v -> Bool`
-- shadowing Foldable's `isEmpty`); looking the name up in env would instantiate
-- that Map-typed shadow and infer the default `isEmpty t = match toList t`
-- against it, grounding the default body's container var to `Map` — so a default
-- every `Foldable` shares would be typed for ONE container.  The interface scheme is
-- shadow-free.  (Until #2769 gave `Map` a real `impl Foldable`, that grounding also
-- raised a spurious `No impl of Foldable for Map`; the mis-typing is the part that
-- does not depend on which impls happen to exist.)
-- Also extend env with these schemes so PEER-method refs in a default body
-- resolve to the interface methods (oracle's env_with_methods), not user shadows.
inferOneIfaceDefaults env (DInterface { name, typarams, typaramKinds, methods, ifaceOrigin, ... }) =
  -- #822: derived from THIS declaration, not from a name key (declGradedScope), and
  -- threaded down so the default bodies see the same Row slots the schemes were built
  -- with.  Computed ONCE per interface rather than per method.
  let dscope = declGradedScope env.teDyn.dcModule.mcGraph typarams typaramKinds
  let ifaceSchemes = methodSchemesPure env.teDyn.dcModule dscope methods
  let iface = IfaceRef { irName = name, irOrigin = ifaceOrigin }
  inferDefaultMethods
    (extendVars env ifaceSchemes)
    iface
    dscope
    typarams
    methods
inferOneIfaceDefaults _env _ = ()

inferDefaultMethods : TcEnv ->
  IfaceRef ->
  List (String, List Kind) ->
  List String ->
  List IfaceMethod ->
  Unit
inferDefaultMethods env iface dscope typarams xs0 = go xs0
  where
    go [] = ()
    go (m :: rest) =
      inferDefaultMethod env iface dscope typarams m
      go rest

-- C8b: every interface default body is type-checked, constrained or not, by the
-- one method-body driver, against the interface's own signature for the method.
inferDefaultMethod : TcEnv ->
  IfaceRef ->
  List (String, List Kind) ->
  List String ->
  IfaceMethod ->
  Unit
inferDefaultMethod env iface dscope typarams (IfaceMethod mname mty (Some (MethodDefault clauses)) _) =
  inferDefaultClauses env iface (typarams, mty, dscope) mname clauses
inferDefaultMethod _env _ _ _ _ = ()

-- Each clause is checked against the method's one signature, as an impl's clauses are.
inferDefaultClauses : TcEnv ->
  IfaceRef ->
  (List String, Ty, List (String, List Kind)) ->
  String ->
  List FunClause ->
  Unit
inferDefaultClauses env iface sig mname xs0 = go xs0
  where
    go [] = ()
    go ((FunClause pats body) :: rest) =
      inferMethodBody env iface DefaultBody sig mname pats body
      go rest

-- infer each impl-with-`requires`' return-position method bodies; the interface
-- method declarations come from the identity-keyed ClassEnv row at [cur].
-- Each impl is inferred at the span `locatedImpls` paired it with.
inferImplBodies : TcEnv -> ClassEnv -> Int -> List (Option Loc, Decl) -> Unit
inferImplBodies env ce cur xs0 = go xs0
  where
    go [] = ()
    go ((loc, d) :: rest) =
      inferOneImpl (envAtIfSome loc env) ce cur d
      go rest

-- #1114 (DICT-SEMANTICS §4.2 D1): would `checkOneCallObligation` reach a VERDICT on this
-- recorded predicate right now?  That — not groundness — is the question the D1-preserving
-- window in `inferUserImplBodies` has to ask, and getting it wrong is silent by
-- construction (see the warning at the end of this comment).
--
-- The gate decides a goal now exactly when every argument has a constructed head
-- (`allConcreteHeads`), and that verdict cannot change later: grounding is monotone, so
-- a constructed head (a type constructor, a rigid, or an arrow) never becomes a variable.
-- A predicate this filter drops while the gate would decide it vanishes with no verdict
-- from any channel (D4 exempts the impl channel from D3), which is #792's three-verdict
-- signature (`check` 0 / `run` `intToString: not an Int` / `build` `arg-tag dispatch on
-- impl type that owns no constructors`).
-- `numUnimplementableHead`'s `TApp` arm (a spine head that is an unbound tyvar) is NOT
-- kept: that head can still bind, so its verdict is not stable and the predicate belongs
-- to D2's deferred population.  An EMPTY argument vector is inert at the gate
-- (`if isEmptyL args then ()`), so dropping it loses no verdict.
--
-- The set is closed, enumerated from the type rather than sampled.  `Mono` has six
-- constructors and `headMonoNode` peels `TApp`, so a head is one of `TVar`, `TCon`,
-- `TRigid`, `TFun`, `TEff`.  `TCon`/`TRigid`/`TFun` are the constructed heads
-- `headTyconMono` answers, so `allConcreteHeads` keeps them; `TVar` can still bind, so
-- gate and filter agree to defer it; and `TEff` is decided by neither (the gate reaches
-- its own `allConcreteHeads` arm and defers).  A vector mixing a constructed head with a
-- variable defers in both, whatever the constructed head is.
--
-- No gate can catch a regression here.  A predicate this filter drops is one no channel
-- ever reports, so it produces silence, and silence is what every golden in the corpus
-- already records for a program the compiler accepts.  If you narrow this predicate, the
-- suite stays green.  The obligation is on the reader: any arm added to
-- `checkOneCallObligation` ABOVE its `allConcreteHeads` test must be mirrored here, or it
-- becomes unreachable for every parametric impl body in the language.
uOblIsDecidableNow : GraphCtx -> UObligation -> Bool
uOblIsDecidableNow gctx o =
  let args = map normalize (uOblArgs gctx o)
  isNonEmptyL args && allConcreteHeads args

export
inferUserImplBodies : TcEnv -> ClassEnv -> Int -> List Decl -> Unit
inferUserImplBodies env ce cur decls =
  -- GROUND heads (#760/#777): infer their bodies and KEEP the obligations they record
  -- — a ground impl only calls methods on CONCRETE field types, so every obligation is
  -- concrete and checkImplObligations either finds the impl or emits a genuine
  -- `No impl of <iface> for <field>` reject.
  let impls = locatedImpls None decls
  inferImplBodies env ce cur (filterList (i => implHeadGround (snd i)) impls)
  -- PARAMETRIC heads (#781, S0): a parametric impl head (`impl Sig (List a)`) is never
  -- reached by the ground filter, so a genuine non-literal type mismatch inside its
  -- method body (`sig _ = idInt "str"`, `idInt : Int -> Int` in a String-returning
  -- method) went unenforced end-to-end — `check`/`build` exit 0 and the built binary
  -- printed a wrong value.  Infer these bodies too so the `unify`/`typeMismatch` clash
  -- is surfaced (it is pushed to `typeErrors`, and kept because nothing removes it),
  -- mirroring the
  -- ground-head fix.  BUT a parametric impl also records obligations on its ABSTRACT
  -- element tyvar (`impl Eq (List a) requires Eq a` → an `Eq a` obligation over an
  -- unground var); those never ground on the check path and would reach
  -- checkUndeterminedObligations as a SPURIOUS `Ambiguous instance` for any iface with
  -- >= 2 impls (it fired on every program the moment core's own parametric impls were
  -- inferred — the prelude snapshot).  So WINDOW the obligation channel across this
  -- pass and restore it afterward: the body-clash errors go through `typeErrors`, NOT
  -- the obligation channel, so windowing keeps the #781 reject while dropping the
  -- abstract-var false positives.
  --
  -- #1114 (#792): the rollback is ground-preserving.  A bare `wRestore` would throw
  -- away EVERY obligation the parametric pass recorded — including the GROUND ones,
  -- which are exactly the ones the abstract-var argument above does not cover.
  -- `impl Foo (List a)` whose body calls `debug Bar` records a fully-ground
  -- `Debug Bar`; nothing about it is abstract, the gate would reject it on the spot,
  -- and a blanket rollback would delete it — so `check` would exit 0 while `build`
  -- PANICKED (`no impl of method 'debug' for type 'Bar'`), a run_check_agreement
  -- break.
  --
  -- The policy is now written down: DICT-SEMANTICS §4.2 **D1** (a predicate the gate can
  -- decide where it is recorded is discharged there — no window may discard it) and
  -- **D6(b)** (a window that exists to suppress D3 false positives must filter by what is
  -- DECIDABLE, not discard wholesale).  So: window as before, then re-push exactly the
  -- obligations `uOblIsDecidableNow` accepts.  The abstract element tyvar of a parametric
  -- head is decidable by nothing, so every false positive the window was built to stop is
  -- still stopped.
  --
  -- The predicate is "the GATE can decide it now", NOT "it is ground" — those differ,
  -- and this site is where believing otherwise costs a verdict.  `uOblIsDecidableNow`
  -- carries the derivation and the counterexample (`Debug (Int -> Int)`); read it before
  -- touching either side.
  -- Re-pushed in `reverseL` order because `wWindow` yields newest-first (items are
  -- consed): reversing restores the original record order, which the gate reports in.
  let implOblsSnap = wSnapshot env.teDyn.dcModule.mcCells.implObls
  let callSnap = wSnapshot env.teDyn.dcModule.mcCells.obls
  inferImplBodies
    env
    ce
    cur
    (filterList (i => implHeadParametric (snd i)) impls)
  let decidable = uOblIsDecidableNow env.teDyn.dcModule.mcGraph
  let (keptImpl, openImpl) =
    partition
      decidable
      (wWindow env.teDyn.dcModule.mcCells.implObls (snd implOblsSnap))
  let (keptCall, openCall) =
    partition decidable (wWindow env.teDyn.dcModule.mcCells.obls (snd callSnap))
  wRestore env.teDyn.dcModule.mcCells.implObls implOblsSnap
  wRestore env.teDyn.dcModule.mcCells.obls callSnap
  wPushAll env.teDyn.dcModule.mcCells.implObls (reverseL keptImpl)
  wPushAll env.teDyn.dcModule.mcCells.obls (reverseL keptCall)
  -- The undecided goals leave the list, and with it the undetermined-goal
  -- verdict; the instance that reduces one is still held to it, now that
  -- every body is checked and the heads' and methods' variables are declared.
  holdDeferredGoals
    env.teDyn.dcModule
    env.teDyn.dcModule.mcCells.residualUnivRef.value
    (reverseL openImpl ++ reverseL openCall)

-- `implHeadMonos` for the check of an impl's bodies.  A misapplied alias or constructor
-- in the head has its own report, and says nothing of the type its writer meant, so the
-- bodies are checked at any type there: it is an open variable no goal is reported on.
implBodyHead : ModuleCtx ->
  IfaceRef ->
  List Ty ->
  (List (String, Mono), SigVars, List Mono)
implBodyHead mctx iface tys =
  let written = implHeadMonos mctx tys
  match openedHead mctx iface tys
    None => written
    Some opened =>
      let names = flatMap tyVarNames tys
      let (tvMap, headSig, headMonos) = implHeadScope mctx opened
      let (own, unknown) = partition (b => contains (fst b) names) tvMap
      poisonVars mctx (flatMap (b => monoUnboundIds (snd b)) unknown)
      (own, headSig, headMonos)

-- The impls of [decls], each with the span a check in it that names no construct
-- takes: the impl's interface name, or for an impl `deriving` generated (it has
-- none), the name of the type declared before it (`expandDecl` places a type's
-- derived impls right after it).
locatedImpls : Option Loc -> List Decl -> List (Option Loc, Decl)
locatedImpls _ [] = []
locatedImpls derivedFrom (d :: rest) = match implDeclLoc d
  Some here => (orElseLoc here derivedFrom, d) :: locatedImpls derivedFrom rest
  None => locatedImpls (derivingTypeLoc d) rest

derivingTypeLoc : Decl -> Option Loc
derivingTypeLoc (DAttrib _ d) = derivingTypeLoc d
derivingTypeLoc (DData { dataNameLoc, ... }) = dataNameLoc
derivingTypeLoc (DNewtype { newtypeNameLoc, ... }) = newtypeNameLoc
derivingTypeLoc _ = None

-- `Some` for an impl, holding its interface name's span.
implDeclLoc : Decl -> Option (Option Loc)
implDeclLoc (DAttrib _ d) = implDeclLoc d
implDeclLoc (DImpl { implSource, ... }) = Some (implIfaceLoc implSource)
implDeclLoc _ = None

inferOneImpl : TcEnv -> ClassEnv -> Int -> Decl -> Unit
inferOneImpl env ce cur x0 = go x0
  where
    go (DAttrib _ d) = go d
    -- [implOrigin] is bound here, not dropped by the `...`: the impl-body signature
    -- lookup takes the interface's IDENTITY, not its bare spelling, so two modules each
    -- declaring an interface spelled `Speak` cannot attribute one module's impl body
    -- to the other's declared method type.  DICT-SEMANTICS §8 I4: an interface is a
    -- (module, name) pair.  Same construction as `implDeclFact`, from the same two fields.
    go (DImpl { iface, tys, reqs, methods, implOrigin, implSource, ... }) =
      let iref = IfaceRef { irName = iface, irOrigin = implOrigin }
      match reqs
        [] => inferPlainImpl env ce cur iref tys methods implSource
        _ => inferRequiresImpl env ce cur iref tys reqs methods implSource
    go _ = ()

-- D3a: a NON-`requires` impl body, inferred on every path (single elaboration mode)
-- so its ARG-position method occurrences (e.g. `display` of a String field inside a
-- `Display`/`Debug` impl — the 19 `display@String` sites) reach inferMethodAt and
-- get stamped.  Mirrors inferRequiresImpl's head-mono substitution but with no
-- requires to register (an unconstrained impl threads no element dict).
inferPlainImpl : TcEnv ->
  ClassEnv ->
  Int ->
  IfaceRef ->
  List Ty ->
  List ImplMethod ->
  ImplSource ->
  Unit
inferPlainImpl env ce cur iface tys methods source =
  -- The head's variables live at a level of their own, below the module's
  -- bindings and above each body, so one that leaves the impl shows it.
  enterLevel env.teDyn.dcModule ()
  let (implTvMap, headSig, headMonos) =
    implBodyHead env.teDyn.dcModule iface tys
  let scopedMethods =
    scopeImplMethods
      env.teDyn.dcModule
      iface
      (captureScope env.teDyn.dcModule ())
      methods
  noteImplMethods env.teDyn.dcModule implTvMap tys source scopedMethods
  inferImplMethods env ce cur iface implTvMap headSig headMonos [] scopedMethods
  exitLevel env.teDyn.dcModule ()
  checkHeadVarsEscaped env.teDyn.dcModule iface implTvMap headSig
  declareImplHead env.teDyn.dcModule implTvMap

-- Once an impl's bodies are checked, its head's variables are its uses' to choose, and
-- rigid in every instance-head matcher.
declareImplHead : ModuleCtx -> List (String, Mono) -> Unit
declareImplHead mctx implTvMap =
  declareRigidVars
    mctx
    (map (r => intToString (snd r)) (implHeadTypeVarRoots implTvMap))

-- Says of each method's scope what the impl's head calls it (`noteDeclaration`).
noteImplMethods : ModuleCtx ->
  List (String, Mono) ->
  List Ty ->
  ImplSource ->
  List ScopedImplMethod ->
  Unit
noteImplMethods mctx implTvMap tys source methods =
  each
    (scoped =>
      noteDeclaration mctx scoped.simScope implTvMap (Some (tys, source)))
    methods

-- one impl `impl Iface (List a) requires Iface a where …`: build ONE tyvar map
-- shared between the head (`List a`) and the requires (`Iface a`) so the body's
-- inner method ref unifies its discriminating var to the head's `a`; infer each
-- method body against the method type instantiated at the head; THEN register the
-- requires as givens of each body's scope, the parameters `$dict_<method>_<slot>`.
inferRequiresImpl : TcEnv ->
  ClassEnv ->
  Int ->
  IfaceRef ->
  List Ty ->
  List Require ->
  List ImplMethod ->
  ImplSource ->
  Unit
inferRequiresImpl env ce cur iface tys reqs methods source =
  enterLevel env.teDyn.dcModule ()
  let (implTvMap, headSig, headMonos) =
    implBodyHead env.teDyn.dcModule iface tys
  let scopedMethods =
    scopeImplMethods
      env.teDyn.dcModule
      iface
      (captureScope env.teDyn.dcModule ())
      methods
  noteImplMethods env.teDyn.dcModule implTvMap tys source scopedMethods
  inferImplMethods
    env
    ce
    cur
    iface
    implTvMap
    headSig
    headMonos
    reqs
    scopedMethods
  registerImplRequires
    env.teDyn.dcModule
    ce
    cur
    iface
    headSig
    implTvMap
    reqs
    scopedMethods
  exitLevel env.teDyn.dcModule ()
  checkHeadVarsEscaped env.teDyn.dcModule iface implTvMap headSig
  declareImplHead env.teDyn.dcModule implTvMap

scopeImplMethods : ModuleCtx ->
  IfaceRef ->
  ScopeId ->
  List ImplMethod ->
  List ScopedImplMethod
scopeImplMethods mctx iface parent methods = go methods
  where
    go [] = []
    go (method :: rest) =
      let name = implMethodName method
      let scope =
        Scopes.freshScope
          (currentScopeStore mctx.mcGraph ())
          (Some parent)
          mctx.mcCells.currentLevel.value
          (Scopes.scopeFrame
            (currentScopeStore mctx.mcGraph ())
            parent).sfModuleId
          (ImplMethodOwner iface name)
      ScopedImplMethod { simMethod = method, simScope = scope } :: go rest

inferImplMethods : TcEnv ->
  ClassEnv ->
  Int ->
  IfaceRef ->
  List (String, Mono) ->
  SigVars ->
  List Mono ->
  List Require ->
  List ScopedImplMethod ->
  Unit
inferImplMethods env ce cur iface implTvMap headSig headMonos reqs xs0 = go xs0
  where
    go [] = ()
    go (m :: rest) =
      inferImplMethod env ce cur iface implTvMap headSig headMonos reqs m
      go rest

inferImplMethod : TcEnv ->
  ClassEnv ->
  Int ->
  IfaceRef ->
  List (String, Mono) ->
  SigVars ->
  List Mono ->
  List Require ->
  ScopedImplMethod ->
  Unit
inferImplMethod env ce cur iface implTvMap headSig headMonos reqs scoped =
  match scoped.simMethod
    ImplMethod mname pats body => match ceMethodTyAt iface mname cur ce
      None => ()
      Some sig =>
        inferMethodBody
          env
          iface
          (ImplBody ImplBodySite {
            ibImplTvMap = implTvMap,
            ibHeadSig = headSig,
            ibHeadMonos = headMonos,
            ibRequires = reqs,
            ibScope = scoped.simScope,
          })
          sig
          mname
          pats
          body

-- The one method-body judgment: an impl method body, or an interface default
-- body, checked against the method's declared signature [sig] (the interface
-- params, the method type, and the graded scope the method's own scheme was built
-- under).  Both kinds instantiate the signature, infer the body against it under
-- one effect contract, query the launder trail, check W3 rigidity, run the
-- body-local numeric boundary and publish the method-level givens.  Each step at
-- which the kinds differ reads [kind] explicitly, and no flag governs two
-- unrelated steps.  In order:
--   * scope and currentFn: `openMethodBodyScope`; an impl body resets currentFn to ""
--     afterwards, where a default body restores the caller's.
--   * instantiation: `instantiateMethodBody`.  A default body's rigidity reads the
--     same instantiation as its body and forcing row; a second signature would
--     disconnect force-only variables from the body being checked (guard fixture:
--     test/run_check_agreement_fixtures/reject_offspine_closed_row_launder_crossmodule.mdk).
--   * cascade suppression: `gatesBodyCascade`, default bodies only.
--   * where the forcing row is checked: `checkMethodBodyAgainst`.
--   * where the effect contract closes, and the launder message: `closeMethodBody`.
--   * effect-variable rigidity: one call, `checkMethodEffVarRigidity`, after the
--     type-variable half and once the effect contract is closed.  An impl body gives it
--     the launder query's verdict and its index-only variables; a default body gives it
--     False and [], and skips it when the body erred.
--   * the numeric channel: an impl body intersects the head and declared-dictionary
--     roots and checks its head's numeric prerequisites; a default body's surviving
--     roots are its declared type's.
--   * givens: `publishMethodPredGivens`, and a default body's receiver
--     (`registerReceiverGiven`).
inferMethodBody : TcEnv ->
  IfaceRef ->
  MethodBodyKind ->
  (List String, Ty, List (String, List Kind)) ->
  String ->
  List Pat ->
  Expr ->
  Unit
inferMethodBody outer iface kind (params, mty, gscope) mname pats body =
  -- The body's own checks (its rigidity, its effect contract) are located at
  -- the body; its type meets the signature at the value it returns.
  let env = envAtIfSome (exprSpanLoc body) outer
  enterLevel env.teDyn.dcModule ()
  let bodyLevel = env.teDyn.dcModule.mcCells.currentLevel.value
  let bodyScope = openMethodBodyScope env.teDyn.dcModule iface mname kind
  let savedCurrentFn = env.teDyn.dcModule.mcCells.currentFn.value
  -- currentFn = the method name (NOT ""), so the sites in this body record
  -- `encl = mname`.
  env.teDyn.dcModule.mcCells.currentFn := mname
  -- #518: window this body's newly-added obligations, exactly as processLetGroup /
  -- `checkBodyImpl` does for a let-group, so the Num defaulting below is scoped to
  -- THIS method and can never touch an already-generalized outer var.
  let oblN0 = wMark env.teDyn.dcModule.mcCells.implObls
  let callN0 = wMark env.teDyn.dcModule.mcCells.obls
  let dictN0 = goalsMark env.teDyn.dcModule.mcGraph ()
  let inst = instantiateMethodBody env.teDyn.dcModule kind params mty gscope
  let headBefore = match kind
    ImplBody site => implHeadVarRoots (implHeadVars site)
    DefaultBody => []
  registerMethodBodyGrants
    env.teDyn.dcModule.mcGraph
    iface
    mname
    (methodBodyHeadMonos kind)
    inst
    bodyScope
  match pats
    -- A mention of the method runs the body, so what bounds it is the row the
    -- method's type performs there.
    [] => recordFileBound env.teDyn.dcModule body inst.mbiContractForce
    _ =>
      recordClauseFileBound
        env.teDyn.dcModule
        body
        (listLen pats)
        inst.mbiExpected
  let loc = orElseLoc (implBodyLoc body) (firstTyLoc mty)
  let subject = methodBodySubject kind iface.irName mname
  -- #821: the method's effect variables are RIGID for the body — two of them
  -- meeting in an ambient row join rather than being identified.
  let contract = beginEffectContract
    env.teDyn.dcModule
    DeclaredContract {
      dclBy = ByDeclaration,
      dclScope = bodyScope,
      dclHeads = methodBodyHeadMonos kind,
      dclType = inst.mbiExpected,
      dclForce = inst.mbiContractForce,
      dclContext = methodBodyContext env.teDyn.dcModule kind mty inst,
    }
  -- issue 1146: "did the body DETECT an error" is a CONTROL judgment, so it is read
  -- off the occurrence counter, not off `listLen typeErrors`.  The region is the
  -- whole body check, which also pushes T-EFFECT-LAUNDER and contains its own gated
  -- unify, so no unify-level failure signal could answer it.
  let pins = PinWatch {
    pwVars = Ref (namedTypeRoots headBefore ++ typeVarNames inst.mbiSurvivors),
    pwRows = match kind
      ImplBody site => site.ibHeadSig.svRows
      DefaultBody => [],
    pwPins = Ref [],
  }
  let bodyEnv = { env | teDyn = { env.teDyn | dcPins = Some pins } }
  let (bodyErred, check) = erredDuring env.teDyn.dcModule (_ =>
    checkMethodBodyAgainst bodyEnv kind mname mty gscope inst pats body)
  let headMonos = methodBodyHeadMonos kind
  -- #814 (S0): W3 method-scheme fidelity (DICT-SEMANTICS §3).  The method's
  -- non-head quantified variables — type AND effect — belong to the CALLER
  -- (every use site re-instantiates them freshly), so the body must be checked
  -- at full generality.  [mbiSurvivors]/[mbiSigVars] were fresh flexible vars for
  -- the unify; verifying they SURVIVED unification as distinct unbound
  -- variables (types) / atom-free rows with distinct tails (effects) is
  -- equivalent to having checked the body against skolems, at the cost of one
  -- post-unify inspection (the same discipline as checkAnnotTooGeneral's C3).
  -- Without it a body can pin `b` in `mk : a -> b` — to Int (caller
  -- instantiates b := String, evaluation crashes) or to an effect-bearing
  -- arrow, alone or nested in a tuple/data arg (caller pins b to the pure
  -- arrow: a certified-pure value performs IO — the #814 laundering vein the
  -- per-arrow #803 walk is structurally blind to).  Runs BEFORE body-local
  -- defaulting so a Num default can never mask a pin.
  let heldIds =
    _ =>
      monoRootIdSet
        (headMonos ++ [inst.mbiExpected] ++ map snd inst.mbiNamedVars)
  settleDeterminedReads
    env.teDyn
    heldIds
    heldIds
    (_ =>
      wWindow env.teDyn.dcModule.mcCells.implObls oblN0
        ++ callUOblsWindow env.teDyn.dcModule callN0)
  -- [addedObls] (this body's obligation window, also fed to the numeric boundary
  -- below) carries the CONSTRAINT axis: a body whose pin is a *constrained
  -- var* rather than a constructed type (`mk d = 42` pins b to a Num-obligated
  -- var, still a TVar) escapes the distinctness check, but its obligation on a
  -- caller-owned var is the same lie — gen-sig's `Q_sig ⊩ P'` on the impl side.
  let addedObls = wWindow env.teDyn.dcModule.mcCells.implObls oblN0
  -- ALSO the CALL-obligation window: a predicate reaching a scheme var through
  -- a constrained HELPER call (`hh : Num x => x -> x`; body `meth d x = hh x`)
  -- is recorded by recordCallObligations, never by recordImplObligation — the
  -- adversarial review's break 2: without this window the Num rides a channel
  -- the survivor check never read, and `check` stayed green on a program whose
  -- built binary printed garbage.
  let addedCallObls = callOblsWindow env.teDyn.dcModule callN0
  -- The settle sequence at the method-body boundary (DICT-SEMANTICS §3).  The body
  -- owns neither the instance head's variables nor its declared signature's: a
  -- construction site instantiates both, so both are held rigid, and every other
  -- variable of a goal is the body's.  An impl body's head monos and method type
  -- carry them; a default body has no head, and its method type carries the
  -- receiver's variables too.  It runs before the rigidity and head-prerequisite
  -- checks so that a predicate determination moves onto a head variable is read
  -- by them, and before the surviving roots are snapshotted.
  resolvePendingJoins env.teDyn bodyLevel
  let bodyRigidIds = heldIds ()
  let bodyObls = addedObls ++ callUOblsWindow env.teDyn.dcModule callN0
  improveByUniqueImpl env.teDyn bodyRigidIds bodyObls
  determineGoals env.teDyn.dcModule bodyRigidIds [] bodyObls
  let bodyIsGeneral =
    checkMethodRigidityCore
      env.teDyn.dcModule
      subject
      mty
      headMonos
      inst.mbiSurvivors
      pins
      loc
  match kind
    ImplBody site =>
      checkImplHeadRigidity
        env.teDyn.dcModule
        subject
        iface
        site
        headBefore
        pins
        (orElseLoc (firstExprLoc body) loc)
    DefaultBody => ()
  -- The rigidity read above can normalize/alias union-find roots. Snapshot
  -- channels only afterward so this set and every obligation use the same
  -- final root identities.
  let survivingNumIds = match kind
    ImplBody site =>
      numChannelRootSet
        addedObls
        (site.ibHeadMonos
          ++ methodLevelConstraintMonos params mty inst.mbiNamedVars)
    DefaultBody => monoRootIdSet [inst.mbiExpected]
  -- A caller chooses the method's own variables, so a literal at one is never
  -- defaulted: the method must declare its `Num` (`checkWrittenContext`).
  let methodSig = [(mname, mty, inst.mbiSurvivors)]
  let methodVarIds = sccProtectedSignatureIds methodSig
  exitLevel env.teDyn.dcModule ()
  -- #518 (S0, silent wrongness): PLAN.md #11 Num defaulting NEVER RAN over a method
  -- body — this path is not a let-group, so nothing grounded its ambiguous
  -- Num vars.  A literal consumed entirely inside the body (`t _ = s [1, 2]`) left
  -- its element var UNBOUND, so the receiver the route resolver saw was `List _a`,
  -- not `List Int` — and `List _a` matches only the GENERAL `impl S (List a)`, never
  -- the specific `impl S (List Int)`.  The min⊑ selector was never at fault: with one
  -- match there is nothing to select between.  It resolved to the general impl and
  -- routed its `requires S a` to RNone (a null dict) — hence `build` silently printing
  -- the general instance's answer and `run` panicking E-NOT-A-FUNCTION.
  -- The same expression at TOP LEVEL was always correct precisely because
  -- group defaulting grounded the var to Int first.  #873: a default body is inferred
  -- once and every inheriting instance reuses its routes, so it grounds here too, or
  -- module placement would decide which impl a body-local literal dispatches to.
  --
  -- MUST run AFTER the body's unify, when root identities are final. The
  -- surviving set is the intersection of this body's Num roots with head roots and
  -- declared method-dictionary roots. A return-position method variable (`lift :
  -- Num b => a -> Box b`) survives through the latter; `b` in `impl Mk (Acc b)`
  -- survives through the former, and `checkImplHeadPrerequisites` requires its
  -- impl-level prerequisite. An unrelated body-local root remains outside both and grounds.
  -- Group defaulting is still the wrong policy here: its arg-position-only filter
  -- measurably traded #518's S0 for a new one.
  --
  -- The just-exited method-body level owns both body-local defaulting and the
  -- ambiguity registration that follows it. Roots carried by the impl head or
  -- declared method dictionaries survive through [survivingNumIds]/[mbiExpected];
  -- deeper generalized locals remain outside this boundary by level.  A variable a
  -- multi-parameter goal ties to the head (`e` of `Index (Array a) k e`) is not in
  -- that set: D3 clause 3 withholds it when grounding it would leave the goal no
  -- instance, and the second determination below settles it.
  let withheld = finalizeNumBoundary
    env.teDyn
    NumBoundary {
      nbDisposition = NumBoundaryOwnedMethodBody bodyLevel,
      nbMembers = [inst.mbiExpected],
      nbSurvivingIds = omFromNames (omKeys methodVarIds) survivingNumIds,
      nbDefaultObls =
        addedObls ++ calleeNumObls env.teDyn.dcModule callN0 dictN0,
      nbAmbiguityObls = addedObls,
      nbGuard = NumGuard {
        ngGoals = bodyObls,
        ngRigidIds = bodyRigidIds,
        ngOuterBelow = None,
      },
    }
  -- Defaulting is a substitution like any other, so the goals it changed are
  -- improved and determined once more.
  improveByUniqueImpl env.teDyn bodyRigidIds bodyObls
  determineGoals env.teDyn.dcModule bodyRigidIds [] bodyObls
  -- The body's goals are settled, so what they give its rows is there to be judged.
  enterLevel env.teDyn.dcModule ()
  let (closeErred, launderFlagged) = erredDuring
    env.teDyn.dcModule
    (_ => closeMethodBody env.teDyn iface kind mname contract check loc)
  -- Cascade gate S1 (ERROR-QUALITY.md §6): a default body that detected an error
  -- skips its effect-variable check.
  if not (gatesBodyCascade kind && (bodyErred || closeErred)) then
    checkMethodEffVarRigidity
      env.teDyn.dcModule
      subject
      headMonos
      gscope
      mty
      inst.mbiSigVars.svRows
      launderFlagged
      check.mbcEagerIndexed
      (orElseLoc loc check.mbcPerformedAt)
  exitLevel env.teDyn.dcModule ()
  -- What a goal determined can give an older binding a declared variable.
  checkMethodVarsEscaped
    env.teDyn.dcModule
    subject
    mty
    inst
    (orElseLoc (firstExprLoc body) loc)
  match kind
    ImplBody site =>
      checkImplHeadPrerequisites
        env.teDyn.dcModule
        subject
        iface
        site
        inst
        mty
        addedObls
        addedCallObls
    DefaultBody => ()
  -- The method signature's own variables are held at the body's close as a
  -- top-level signature's are at its group's.  A goal that fixes a head variable is
  -- W3-inst's (`checkImplHeadPrerequisites`), so only these are held.  The method's
  -- own `=>` context is given in the body's scope, with its supers, before they are
  -- (`publishMethodPredGivens`), so the check reads it through `goalGivenAt`.
  let headSig = match kind
    ImplBody site => [(mname, mty, site.ibImplTvMap)]
    DefaultBody => []
  publishMethodPredGivens env.teDyn.dcModule mty inst bodyScope
  -- The goals of a body that fixes a declared variable are over what it fixed.
  if bodyIsGeneral then
    checkWrittenContext
      env.teDyn.dcModule
      WrittenContext {
        wcBinder = DeclaredByMethod subject mty,
        wcVarMaps = methodSig ++ headSig,
        wcVars = methodVarIds,
        wcRigid = bodyRigidIds,
        wcGivens =
          methodBodyGivens env.teDyn.dcModule iface kind params mty inst,
        wcReported = gateRefutes env.teDyn.dcModule,
      }
      bodyObls
  rejectUndeterminedVectors
    env.teDyn.dcModule
    bodyRigidIds
    omEmpty
    addedObls
    (callUOblsWindow env.teDyn.dcModule callN0
      ++ nestedRequireGoals env.teDyn.dcModule bodyRigidIds omEmpty bodyObls)
  rejectWithheldAmbiguity env.teDyn.dcModule bodyRigidIds withheld bodyObls
  -- From here on every instance-head matcher holds the method's own variables rigid, as
  -- `declareImplHead` does an impl head's.  A default body's receiver variables are
  -- among them.
  declareRigidVars env.teDyn.dcModule (omKeys methodVarIds)
  match kind
    ImplBody _ => ()
    DefaultBody =>
      registerReceiverGiven
        env.teDyn.dcModule.mcGraph
        iface
        params
        inst
        bodyScope
      noteDeclaration env.teDyn.dcModule bodyScope inst.mbiNamedVars None
  let restoredFn = match kind
    ImplBody _ => ""
    DefaultBody => savedCurrentFn
  env.teDyn.dcModule.mcCells.currentFn := restoredFn
  closeScope env.teDyn.dcModule ()

-- An impl body's scope was minted beside its siblings' before any body ran; a
-- default body mints its own, owned by its (interface, method) identity, at the
-- level just entered.
openMethodBodyScope : ModuleCtx ->
  IfaceRef ->
  String ->
  MethodBodyKind ->
  ScopeId
openMethodBodyScope mctx _ _ (ImplBody site) =
  openScope mctx site.ibScope
  site.ibScope
openMethodBodyScope mctx iface mname DefaultBody =
  let parentScope = captureScope mctx ()
  let owner = DefaultBodyIdentity { dbiIface = iface, dbiMethod = mname }
  let bodyScope =
    Scopes.freshScope
      (currentScopeStore mctx.mcGraph ())
      (Some parentScope)
      mctx.mcCells.currentLevel.value
      (Scopes.scopeFrame
        (currentScopeStore mctx.mcGraph ())
        parentScope).sfModuleId
      (DefaultBodyOwner owner)
  openScope mctx bodyScope
  bodyScope

-- The predicates a method body is given by what is written: the method's own `=>`
-- context, and for an impl body its impl's `requires`.
methodBodyContext : ModuleCtx ->
  MethodBodyKind ->
  Ty ->
  MethodBodyInstance ->
  List PredicateSlot
methodBodyContext mctx kind mty inst =
  let own = methodLevelPredicateSlots mctx mty inst.mbiSigVars inst.mbiNamedVars
  match kind
    ImplBody site =>
      own
        ++ map
          (requirePredicateSlot mctx site.ibHeadSig site.ibImplTvMap)
          site.ibRequires
    DefaultBody => own

-- Instantiate the declared method type for one body.
instantiateMethodBody : ModuleCtx ->
  MethodBodyKind ->
  List String ->
  Ty ->
  List (String, List Kind) ->
  MethodBodyInstance
-- An impl body: the interface params are the head monos, every other signature
-- variable is fresh.  The tv map is built explicitly (instead of
-- expectedMethodType, which hides it) so the method's OWN method-level constraint
-- vars (`Thenable m => …`) can be registered after the body.
instantiateMethodBody mctx (ImplBody site) ifaceParams mty gscope =
  let baseMap = zip ifaceParams site.ibHeadMonos
  let (_, rows, auths) = signatureNames mctx gscope mty
  -- #822: subtract rowArgNames too — the same split sigToSchemeTvs and
  -- astTypeFreshTbl already make.  A name sitting in a KRow type-app slot (`f e a`
  -- under a graded interface) is an EFFECT variable: it belongs to [effMap] below,
  -- and minting a TYPE var for it as well puts an entry in [extraMap] that
  -- [expected] never mentions.  Without the subtraction the graded fixtures still
  -- check, run and build identically, because the stray entry survives unification
  -- as an unbound, distinct var and so passes checkMethodRigidityCore's
  -- pinned/dup/head-disjointness tests vacuously; a survivor set containing a
  -- variable the method type does not mention would still be a false positive for
  -- the first rule that quantifies over all survivors.
  let extraMap =
    freshTvMap
      mctx
      (removeAllS
        ifaceParams
        (removeAllS
          (rowArgNamesIn mctx gscope mty ++ map fst auths)
          (dedup (tyVarNames mty))))
  -- #782/#784: build the method type's effect table the way sigToSchemeTvs does,
  -- so a free return-position effect var (`speak : a -> <e> String`) becomes a
  -- FRESH OPEN effvar that the impl body's actual effect instantiates (effect
  -- polymorphism: `Speak Dog`'s <Stdout> body sets e := <Stdout>), rather than
  -- collapsing to a CLOSED empty `<>` (fromAstType's empty etbl) and firing a
  -- spurious T-EFFECT-LEAK against a bound the method never declared.  A CONCRETE
  -- (`<Stdout>`) or PURE (`<>`) declared row still yields a closed row, so a genuine
  -- impl-body effect leak past a non-var bound is still enforced (#782).
  let effMap = sigVarsForWith mctx gscope mty rows auths
  let mtvs = baseMap ++ extraMap
  let (written, scope) = recoveredScope mctx mtvs mty
  let expected = fromAstTypeE mctx effMap scope written
  let contractForce = bindingForceFromAst mctx effMap mtvs mty
  MethodBodyInstance {
    mbiExpected = expected,
    mbiContractForce = contractForce,
    mbiCheckedForce = _ => bindingForceFromAst mctx effMap mtvs mty,
    mbiSigVars = effMap,
    mbiSurvivors = extraMap,
    mbiDeclared = declaredVarMonos extraMap effMap,
    mbiNamedVars = mtvs,
  }
-- A default body: the interface's own scheme for the method, instantiated once.
-- #822: [dscope] is the declaration-derived graded scope the method's scheme was
-- built under (inferOneIfaceDefaults → methodSchemesPure), so a default body of a
-- graded method sees its Row slots as rows, not as tyvars.
-- The named variables the method's context is read over and the instantiation must come
-- from the same sigToSchemeTvs build of this method's type.
-- The effect variables and authority binders are read off the same substitution.
instantiateMethodBody mctx DefaultBody _ mty dscope =
  let (scheme, tvs, sigVars) = sigToSchemeTvsIn mctx dscope mty
  let descriptor = instantiateMethodTracked mctx scheme
  -- The body is judged over this instance's variables as a declaration's own,
  -- so a binder's written bound is theirs to assume.
  each
    ((cell, bound) => boundAuthvar cell bound)
    (filterMap binderBound descriptor.mtiResidual)
  let subst = descriptor.mtiSubstitution.misTypeSubst
  let survivors = defaultSurvivorMap tvs subst
  let instanceVars = instantiateSigVars sigVars descriptor.mtiSubstitution
  MethodBodyInstance {
    mbiExpected = descriptor.mtiBody,
    mbiContractForce = descriptor.mtiForce,
    mbiCheckedForce = _ => effrowNorm descriptor.mtiForce,
    mbiSigVars = instanceVars,
    mbiSurvivors = survivors,
    mbiDeclared = declaredVarMonos survivors instanceVars,
    mbiNamedVars = instantiateNamedMonos mctx.mcGraph tvs subst,
  }

-- A scheme's table at one instantiation of it.
instantiateSigVars : SigVars -> MethodInstantiationSubst -> SigVars
instantiateSigVars sigVars subst = SigVars {
  svRows =
    filterMap
      (b =>
        map
          (cell => (fst b, cell))
          (lookupAssocI (effvarIdOf b) subst.misEffectSubst))
      sigVars.svRows,
  svAuths =
    filterMap
      (b => match lookupAssocI (authvarIdOf b) subst.misAuthSubst
        Some (AVar cell) => Some (fst b, cell)
        _ => None)
      sigVars.svAuths,
  svKinds = sigVars.svKinds,
  svAlias = None,
}

-- A default body has no instance head: the head-disjointness and head-row alias
-- tests then have nothing to compare against.
methodBodyHeadMonos : MethodBodyKind -> List Mono
methodBodyHeadMonos (ImplBody site) = site.ibHeadMonos
methodBodyHeadMonos DefaultBody = []

-- The cascade gates of ERROR-QUALITY.md §6 (dim R: one root cause, no cascade; dim
-- X: one diagnostic per root cause), which a default body is checked under: S1
-- skips its effect-variable check when the body erred, S2 skips the method-boundary
-- unify and the launder query when inferring the body erred, and S3 drops the
-- body's own obligations when that unify fails.
gatesBodyCascade : MethodBodyKind -> Bool
gatesBodyCascade (ImplBody _) = False
gatesBodyCascade DefaultBody = True

-- Infer a method body against its declared type and query the launder trail.
--
-- The clause parameters are CHECKED against the declared domains (#821/#825,
-- Phase 73's peel) rather than inferred fresh, so a callback's row IS the
-- method's rigid `e` inside the body.  Performing it under a pure stored arrow
-- then meets `<>` as a rigid leftover — the #825 launder becomes a mismatch — and
-- two rigid rows performed together JOIN.
--
-- #803 (S0): the body's latent effect on EVERY arrow down to the method's declared
-- return is bounded by the effect the method declares at that same arrow.  An
-- effect a body legitimately performs by USING an argument (applying a callback
-- `a -> <e> b`, running a row-kinded `Async e` arg) enters the body row as that
-- argument's effect VARIABLE.  An INTRINSIC effect — `putStr`, or a call to a
-- concrete-effect helper, sourced from NO argument — instead lands as a CONCRETE
-- ATOM on whichever arrow evaluates it.  So per arrow, the body's concrete atoms
-- must be a subset of the method's declared concrete atoms; anything more
-- launders to pure at the call site.  Covering ALL declared arrows (not just the
-- `pats` count) is load-bearing: a curried / eta-reduced body (`speak d k = u =>
-- putStr …`) writes FEWER patterns and performs its intrinsic effect on a
-- RETURNED-lambda arrow BEYOND its pattern count — the arrow the declared return
-- still covers.
--
-- #839 2b: this is a POST-unify QUERY over the absorption event trail.  `unify`
-- merges an intrinsic atom into the shared open tail (both-open arm, runs no
-- effectLeakCheck), after which effrowLabels can no longer see it; the trail
-- records that merge.  So: snapshot the declared AND body arrow rows + MARK the
-- trail BEFORE the unify, run the unify (which RECORDS each absorbed atom against
-- the surviving tail), then query the window per arrow.  An OPEN body arrow's
-- absorbed atom is recovered from the trail; a CLOSED body arrow (a type
-- ANNOTATION or a point-free body) is checked directionally by `unifyInto` at the
-- seam itself — see launderEscapeFromLog.
--
-- Where the two kinds differ:
--   * an impl body checks its forcing row before the launder window opens; a default
--     body checks it inside the unify's error region.
--   * D-3 (#1095): an impl body reads its index-only effect variables BEFORE the
--     unify closes the declared-pure arrows.
--   * cascade gates S2/S3 (`gatesBodyCascade`), on a default body: when inferring
--     the body detected an error, the unify and the launder query are skipped, so
--     one root cause is not reported again as the shape mismatch it induces at the
--     method boundary.  The unify runs with `dcMethodMismatch = Some mname`, so
--     a leaf TypeMismatch reports the specialized line `Method '<mname>': expected
--     type <e> but got <a>` (dims C and J).  When that unify detects a mismatch,
--     the body's own added impl obligations are TRUNCATED back to the pre-body
--     snapshot: the method's type is already known wrong, so its body's induced
--     obligations (e.g. `(5 : Bool)` ⇒ `Num Bool`) are cascade victims.  All three
--     read `ModuleCells.mcCells.errorsDetected` via `erredDuring`, never the diagnostic list
--     (issue 1146).  The leaf mismatch the unify region expects is pushed
--     NON-deduped: `dcMethodMismatch` is `Some mname` across the whole region,
--     which selects typeMismatchReport's first arm.
checkMethodBodyAgainst : TcEnv ->
  MethodBodyKind ->
  String ->
  Ty ->
  List (String, List Kind) ->
  MethodBodyInstance ->
  List Pat ->
  Expr ->
  MethodBodyCheck
checkMethodBodyAgainst env kind mname mty gscope inst pats body =
  let oblSnapshot = wSnapshot env.teDyn.dcModule.mcCells.implObls
  let indexOnly = match kind
    ImplBody _ => indexOnlyEffVars env.teDyn.dcModule gscope mty
    DefaultBody => []
  -- A graded impl body collects the calls that run an effect variable, so the
  -- effect checks below can name the call rather than the whole body.
  let sites = if isEmptyL indexOnly then None else Some (Ref [])
  let envSites = { env | teDyn = { env.teDyn | dcPerformSites = sites } }
  let (inferErred, inferred) = erredDuring env.teDyn.dcModule (_ =>
    inferBindingChecked
      False
      envSites
      (Some (normalize inst.mbiExpected))
      pats
      body)
  let actual = fst inferred
  let judging = dynJudging env.teDyn
  let check =
    if inferErred && gatesBodyCascade kind then
      MethodBodyCheck {
        mbcLaundered = _ => [],
        mbcEagerIndexed = [],
        mbcPerformedAt = None,
      }
    else
      match kind
        ImplBody _ =>
          rowInto
            judging
            True
            (inst.mbiCheckedForce ())
            (effrowNorm (snd inferred))
        DefaultBody => ()
      let launderMark = wMark env.teDyn.dcModule.mcCells.absorptions
      let declArrows = allArrowEffs inst.mbiExpected
      let actualArrows = allArrowEffs actual
      let eager =
        eagerIndexOnlyVars
          indexOnly
          inst.mbiSigVars.svRows
          actualArrows
          inst.mbiExpected
          actual
      -- A body that runs, at call time, a variable its signature charges only in
      -- a result index is judged against its signature at the call that ran it.
      let performedAt =
        if isEmptyL eager then None else performSiteIn sites actual
      let bodyDyn = match kind
        DefaultBody => { judging | dcMethodMismatch = Some mname }
        ImplBody _ => judging
      -- The body's type meets the signature at the value the body returns.
      let valueDyn = dynAtIfSome (valueSpanLoc body) bodyDyn
      let unifyDyn = match kind
        DefaultBody => valueDyn
        ImplBody _ => dynAtIfSome performedAt valueDyn
      let unifyErred =
        fst
          (erredDuring env.teDyn.dcModule (_ =>
            match kind
              DefaultBody =>
                rowInto
                  bodyDyn
                  True
                  (inst.mbiCheckedForce ())
                  (effrowNorm (snd inferred))
              ImplBody _ => ()
            unifyInto unifyDyn True inst.mbiExpected actual))
      let laundered _ =
        launderEscapeFromLog
          env.teDyn.dcModule.mcGraph
          declArrows
          actualArrows
          (wWindow env.teDyn.dcModule.mcCells.absorptions launderMark)
      if unifyErred && gatesBodyCascade kind then
        wRestore env.teDyn.dcModule.mcCells.implObls oblSnapshot
      MethodBodyCheck {
        mbcLaundered = laundered,
        mbcEagerIndexed = eager,
        mbcPerformedAt = performedAt,
      }
  settlePatLitsDeclared env.teDyn [inst.mbiExpected]
  check

-- Closes the effect contract of a method body whose goals are settled, and reports the
-- atoms it launders.  The answer silences the atom half of an impl body's
-- effect-variable check (same defect, one report); a default body that launders can be
-- reported by both.  An impl body's contract closes before the launder query and a
-- default body's after it, since a close adds absorption events.
closeMethodBody : DynCtx ->
  IfaceRef ->
  MethodBodyKind ->
  String ->
  EffectContract ->
  MethodBodyCheck ->
  Option Loc ->
  Bool
closeMethodBody dyn iface kind mname contract check loc =
  let report _ = match check.mbcLaundered ()
    [] => False
    escaping =>
      -- `.irName`: a DIAGNOSTIC wants the spelling, not the identity (the
      -- rule — `irName` is kept alongside `irOrigin` for exactly this).
      pushTypeErrorOnceAt
        dyn.dcModule
        TEffectLaunder
        loc
        (methodBodyLaunderMsg kind iface.irName mname escaping)
      True
  match kind
    ImplBody _ =>
      finishEffectContract dyn contract
      report ()
    DefaultBody =>
      let _ = report ()
      finishEffectContract dyn contract
      False

-- A default body answers for whichever instance inherits it, so a sibling or superclass
-- call inside it is discharged by the receiver's evidence (directly, or projected onto a
-- super) instead of being left for an engine to select.  The binder is no parameter of
-- the body (`defaultReceiverDict`).
receiverSlot : IfaceRef -> List String -> MethodBodyInstance -> PredicateSlot
receiverSlot iface params inst =
  knownPredicateSlot
    iface
    (map (tp => optionOr (TRigid tp) (lookupAssoc tp inst.mbiNamedVars)) params)

registerReceiverGiven : GraphCtx ->
  IfaceRef ->
  List String ->
  MethodBodyInstance ->
  ScopeId ->
  Unit
registerReceiverGiven gctx iface params inst scope = registerSlotPredGivens
  gctx
  scope
  defaultReceiverOrdinal
  [receiverSlot iface params inst]

-- the first source span inside an impl-method body, for locating T-EFFECT-LAUNDER
-- at the offending body rather than the shared interface signature.  Peels the
-- let-chain a `let _ = putStr …; body` body desugars to (a partial mirror of
-- `ast_walk.firstExprLoc`); falls back at the call site
-- to the method-signature loc when the body carries no span.
implBodyLoc : Expr -> Option Loc
implBodyLoc (ELoc l _) = Some l
implBodyLoc (ELam _ b) = implBodyLoc b
implBodyLoc (ELet _ _ _ e1 e2) = orElseLoc (implBodyLoc e1) (implBodyLoc e2)
implBodyLoc (ELetGroup _ b) = implBodyLoc b
implBodyLoc (ELit _ | EVar _ | EApp _ _ | EMatch _ _ | EIf _ _ _ | EBinOp _ _ _ _ | EUnOp _ _ _ | EInfix _ _ _ | EFieldAccess _ _ _ | ETuple _ | EListLit _ | EArrayLit _ | ERangeList _ _ _ | ERangeArray _ _ _ | ESlice _ _ _ _ | ESection _ | EIndex _ _ | EAnnot _ _ | EHeadAnnot _ _ | EBlock _ | EDo _ _ | EStringInterp _ | EGuards _ | ERecordCreate _ _ _ | ERecordUpdate _ _ _ | EVariantUpdate _ _ _ _ | EMapLit _ _ | ESetLit _ _ | EAsPat _ _ | EOrPat _ | EMethodRef _ | EDictApp _ | EVarAt _ _ | ERef _ _ | EMethodAt _ _ _ | EDictAt _ _ _ | EDoOrigin _ _ | ENumLit _ _ _ | EWideLit _ _ _ _) =
  None

-- #814 (S0): W3 method-scheme fidelity — the post-unify rigidity check, type-variable
-- and constraint axes (the effect axis is `checkMethodEffVarRigidity`).  The method
-- scheme's non-head quantifiers are re-instantiated freshly by every caller, so the
-- body may not constrain them.  Having unified the body against fresh flexible vars,
-- rigidity holds iff each survived untouched: every [extraMap] type var still
-- normalizes to a TVar (not pinned to a constructed type), and all their ids are
-- pairwise distinct and disjoint from the impl-head vars' ids (not identified with
-- each other or with a head variable).
-- Union-find bindings are monotone, so a var unbound-and-distinct AFTER unify
-- was never constrained DURING it: this is observationally the skolem check.
-- All lists here are the handful of quantified vars of one method signature.
-- One core for both kinds of method body; the per-kind values are parameters:
--   * [subject]      implSubject vs defaultSubject.
--   * [headMonos]    the instance-head monos of an impl body; a default body has no
--                    instance head and passes [], so the head-disjointness disjunct
--                    is vacuous (anyContainsI _ [] = False).
--   * [extraMap]     the survivor set: an impl body's non-head vars, every
--                    signature var of a default body (`defaultSurvivorMap`).
-- The answer is whether rigidity holds.
checkMethodRigidityCore : ModuleCtx ->
  String ->
  Ty ->
  List Mono ->
  List (String, Mono) ->
  PinWatch ->
  Option Loc ->
  Bool
checkMethodRigidityCore mctx subject mty headMonos extraMap pins loc =
  let pinned = map fst (filterList (p => not (isUnboundTvar (snd p))) extraMap)
  let survivors = sigTvarIds (map snd extraMap)
  let refuse =
    names message =>
      pushTypeErrorOnceAt
        mctx
        TImplTooSpecific
        (pinnedAt names pins loc)
        message
      False
  if isNonEmptyL pinned then
    refuse pinned (pinsTyvarMsg subject mty pinned)
  else if hasDupI survivors
    || anyContainsI survivors (flatMap monoTyvarIds headMonos) then
    refuse (map fst extraMap) (collapsesTyvarsMsg subject mty)
  else
    True

-- Where the body first fixed one of [names], else [loc].
pinnedAt : List String -> PinWatch -> Option Loc -> Option Loc
pinnedAt names pins loc =
  match find (p => contains (fst p) names) pins.pwPins.value
    Some (_, at) => orElseLoc at loc
    None => loc

-- A default body's survivor set: [tvs] is sigToSchemeTvs' name→scheme-var map and
-- [subst] instantiateTracked's scheme-var-id→fresh-mono subst; crossing them
-- recovers each declared name's post-unify mono, the shape an impl body's
-- non-head tv map already has.
defaultSurvivorMap : List (String, Mono) ->
  List (Int, Mono) ->
  List (String, Mono)
defaultSurvivorMap [] _ = []
defaultSurvivorMap ((name, m) :: rest) subst =
  match lookupAssocI (monoTyvarId m) subst
    Some fm => (name, fm) :: defaultSurvivorMap rest subst
    None => defaultSurvivorMap rest subst

-- Every variable an impl head quantifies, under its written name: its type
-- variables, and its row variables as the rows they stand for.
implHeadVars : ImplBodySite -> List (String, Mono)
implHeadVars site =
  site.ibImplTvMap
    ++ map (r => (fst r, TEff (EffRow [] (Some (snd r))))) site.ibHeadSig.svRows

implHeadVarRoots : List (String, Mono) -> List (String, HeadVarRoot)
implHeadVarRoots implTvMap =
  flatMap
    (p => match headVarRootOf (snd p)
      Some root => [(fst p, root)]
      None => [])
    implTvMap

-- The head variables that are still type variables, by tyvar root.
implHeadTypeVarRoots : List (String, Mono) -> List (String, Int)
implHeadTypeVarRoots implTvMap =
  flatMap
    (p => match snd p
      TypeVarRoot id => [(fst p, id)]
      RowVarRoot _ => [])
    (implHeadVarRoots implTvMap)

typeVarNames : List (String, Mono) -> List (Int, String)
typeVarNames vars = map ((n, id) => (id, n)) (implHeadTypeVarRoots vars)

namedTypeRoots : List (String, HeadVarRoot) -> List (Int, String)
namedTypeRoots roots =
  flatMap
    ((n, root) => match root
      TypeVarRoot id => [(id, n)]
      RowVarRoot _ => [])
    roots

-- The head variables this body narrowed: each one that was a variable before the
-- body and is now fixed to a constructed type or a row with atoms or a closed
-- tail, or now shares its root with another
-- head variable that was distinct before.  A variable an earlier sibling body
-- narrowed is not in [before], so it is reported once, by that body.
headVarsNarrowedBy : List (String, HeadVarRoot) ->
  List (String, Mono) ->
  List String
headVarsNarrowedBy before implTvMap =
  let after =
    fold
      (acc (name, root) => omInsert name root acc)
      omEmpty
      (reverseL (implHeadVarRoots implTvMap))
  let merged = rootsMergedInto after before
  map fst (filterList (headVarNarrowed merged after) before)

headVarNarrowed : OrdMap Unit ->
  OrdMap HeadVarRoot ->
  (String, HeadVarRoot) ->
  Bool
headVarNarrowed merged after (name, _) = match omLookup name after
  None => True
  Some root => omHasKey (headVarRootKey root) merged

-- The roots of [after] that head variables of two different roots of [before] now have.
rootsMergedInto : OrdMap HeadVarRoot ->
  List (String, HeadVarRoot) ->
  OrdMap Unit
rootsMergedInto after before = snd (fold note (omEmpty, omEmpty) before)
  where
    note (sources, merged) (name, root0) = match omLookup name after
      None => (sources, merged)
      Some root =>
        let key = headVarRootKey root
        match omLookup key sources
          None => (omInsert key root0 sources, merged)
          Some source =>
            if source == root0 then
              (sources, merged)
            else
              (sources, omInsert key () merged)

headVarRootKey : HeadVarRoot -> String
headVarRootKey (TypeVarRoot id) = "type \{intToString id}"
headVarRootKey (RowVarRoot id) = "row \{intToString id}"

-- A body that fixes a head variable holds only for the narrower head it implies,
-- yet the instance is registered for the written one, so a receiver the written
-- head admits and the body does not reaches the body with a value of another type.
checkImplHeadRigidity : ModuleCtx ->
  String ->
  IfaceRef ->
  ImplBodySite ->
  List (String, HeadVarRoot) ->
  PinWatch ->
  Option Loc ->
  Unit
checkImplHeadRigidity mctx subject iface site before pins loc =
  match headVarsNarrowedBy before (implHeadVars site)
    [] => ()
    narrowed =>
      pushTypeErrorOnceAt
        mctx
        TImplTooSpecific
        (pinnedAt narrowed pins loc)
        (narrowsImplHeadMsg
          subject
          (partition
            (name => contains name (map snd (namedTypeRoots before)))
            narrowed)
          (narrowedImplHead (writtenIfaceHere mctx iface).wiName site))

-- A method variable an older binding now holds (`escapedVariables`): each use
-- chooses it afresh, but that binding has one type.
checkMethodVarsEscaped : ModuleCtx ->
  String ->
  Ty ->
  MethodBodyInstance ->
  Option Loc ->
  Unit
checkMethodVarsEscaped mctx subject mty inst loc =
  match escapedVariables mctx inst.mbiDeclared
    [] => closeDeclared mctx inst.mbiDeclared
    escaped =>
      pushTypeErrorOnceAt
        mctx
        TImplTooSpecific
        loc
        (escapedMethodVarsMsg subject mty escaped)

-- The same for the variables of the impl's head, once every body is checked and
-- the head's own level is closed.
checkHeadVarsEscaped : ModuleCtx ->
  IfaceRef ->
  List (String, Mono) ->
  SigVars ->
  Unit
checkHeadVarsEscaped mctx iface implTvMap headSig =
  let declared = declaredVarMonos implTvMap headSig
  match escapedVariables mctx declared
    [] => closeDeclared mctx declared
    escaped =>
      pushTypeErrorOnceAt
        mctx
        TImplTooSpecific
        mctx.mcLoc
        (escapedHeadVarsMsg iface.irName escaped)

-- The head the body actually supports, each still-free head variable under its
-- written name.
narrowedImplHead : String -> ImplBodySite -> String
narrowedImplHead iface site =
  let named =
    map
      ((n, root) => match root
        TypeVarRoot id => (id, n)
        RowVarRoot id => (effvarNameKey id, n))
      (implHeadVarRoots (implHeadVars site))
  join
    " "
    ("impl"
      :: iface
      :: ppEach (Ref (typeNamesOf named)) (Ref 0) 3 site.ibHeadMonos)

-- The constraint axis of W3-inst: every predicate this body leaves on head variables
-- must be given by the impl.  Each goal mentioning a head variable is reduced through
-- the instances (§3 `inst`), a goal the impl gives ending the reduction (§3 given rule
-- before `inst`), and a residual over head variables alone that no given answers is
-- reported at the goal's site.  The givens are the impl's own head, its `requires`
-- with their superinterfaces, and the method signature's own `=>` context.
-- A residual that an instance answers only by binding a head variable is reported
-- too, whatever other variables it mentions.  A goal no instance can answer even
-- with the head variables free is left to the obligation gate's no-impl verdict only
-- when the gate decides it (`allConcreteHeads`, as `uOblIsDecidableNow` asks).  A
-- vector the gate defers is a residual here: the head variable it waits on is rigid
-- for the body and never binds, so no later reader judges it.  A residual that mentions a
-- variable of the method's own signature is the method context's (`checkWrittenContext`).
checkImplHeadPrerequisites : ModuleCtx ->
  String ->
  IfaceRef ->
  ImplBodySite ->
  MethodBodyInstance ->
  Ty ->
  List UObligation ->
  List (IfaceRef, List Mono, Option Loc) ->
  Unit
checkImplHeadPrerequisites mctx subject iface site inst mty addedObls addedCallObls =
  match implHeadTypeVarRoots site.ibImplTvMap
    [] => ()
    roots =>
      let givens = implBodyGivens mctx iface site inst mty
      let methodIds = sccProtectedSignatureIds [("", mty, inst.mbiSurvivors)]
      let goals =
        flatMap (oblPredOf mctx.mcGraph) addedObls
          ++ flatMap callPredOf addedCallObls
      fold
        (_ g =>
          checkImplHeadGoal (siteFor mctx) subject roots methodIds givens g)
        ()
        goals

checkImplHeadGoal : SiteCtx ->
  String ->
  List (String, Int) ->
  OrdMap Unit ->
  List PredicateSlot ->
  (IfaceRef, List Mono, Option Loc) ->
  Unit
checkImplHeadGoal sx subject roots methodIds givens (iface, ds, loc) =
  let args = map normalize ds
  let rootIds = map snd roots
  if any (i => elem i rootIds) (flatMap monoUnboundIds args) then
    let headIds = omFromNames (map (r => intToString (snd r)) roots) omEmpty
    let leaves =
      goalResiduals
        { sx | sxSite = loc }
        (reqWalkStart sx.sxModule.mcGraph)
        headIds
        (goal vector => anyList (givenAnswers goal vector) givens)
        (goal vector =>
          gateRefutes sx.sxModule goal vector
            && not (answeredOnlyByBindingHead sx.sxModule headIds goal vector))
        iface
        args
    let ofMethod =
      leaf =>
        anyList
          (i => omHasKey (intToString i) methodIds)
          (flatMap monoUnboundIds (snd leaf))
    -- A local binding's: its scheme carries the goal, and each use poses it.
    let ofLocal =
      leaf =>
        anyList
          (i =>
            omHasKey
              (intToString i)
              sx.sxModule.mcGraph.graphRun.localAbs.lasQuantified.value)
          (flatMap monoUnboundIds (snd leaf))
    fold
      (_ leaf =>
        reportImplHeadResidual sx.sxModule subject roots givens loc leaf)
      ()
      (filterList (leaf => not (ofMethod leaf || ofLocal leaf)) leaves)

-- What a method body is given: an impl body its head and the contexts written on the
-- impl and the method, a default body its interface at the receiver and the method's.
methodBodyGivens : ModuleCtx ->
  IfaceRef ->
  MethodBodyKind ->
  List String ->
  Ty ->
  MethodBodyInstance ->
  List PredicateSlot
methodBodyGivens mctx iface (ImplBody site) _ mty inst =
  implBodyGivens mctx iface site inst mty
methodBodyGivens mctx iface DefaultBody params mty inst =
  withKnownSupers
    mctx
    (receiverSlot iface params inst
      :: map
        (constraintPredicateSlot mctx inst.mbiSigVars inst.mbiNamedVars)
        (sigConstraintsOf mty))

-- The impl's own head is given as written: its superinterfaces are separate
-- instances whose own contexts must hold, so they are not given with it.
implBodyGivens : ModuleCtx ->
  IfaceRef ->
  ImplBodySite ->
  MethodBodyInstance ->
  Ty ->
  List PredicateSlot
implBodyGivens mctx iface site inst mty =
  let declared =
    map
        (requirePredicateSlot mctx site.ibHeadSig site.ibImplTvMap)
        site.ibRequires
      ++ map
        (constraintPredicateSlot mctx inst.mbiSigVars inst.mbiNamedVars)
        (sigConstraintsOf mty)
  knownPredicateSlot iface site.ibHeadMonos :: withKnownSupers mctx declared

-- A `requires` predicate is written in its impl head's scope, so a row variable
-- or an authority binder the head quantifies is that same variable here.
requirePredicateSlot : ModuleCtx ->
  SigVars ->
  List (String, Mono) ->
  Require ->
  PredicateSlot
requirePredicateSlot mctx headSig implTvMap (Require { requireHead = h, requireArgs = rargs, requireOrigin = o }) =
  knownPredicateSlot
    IfaceRef { irName = h, irOrigin = o }
    (map (fromAstTypeE mctx headSig implTvMap) rargs)

-- A method's `=>` predicate is written in its signature's scope, as a `requires`
-- predicate is in its impl head's.
constraintPredicateSlot : ModuleCtx ->
  SigVars ->
  List (String, Mono) ->
  Constraint ->
  PredicateSlot
constraintPredicateSlot mctx sigVars tvs (Constraint { constraintHead = h, constraintArgs = cargs, constraintOrigin = o }) =
  knownPredicateSlot
    IfaceRef { irName = h, irOrigin = o }
    (map (fromAstTypeE mctx sigVars tvs) cargs)

-- A residual over head variables alone names the `requires` to add.  One that also
-- mentions a variable of the body's own has no `requires` to name, so it is
-- reported when an instance answers it only by fixing a head variable, and as
-- `T-NO-IMPL` when no instance unifies with it at all: the head variable is rigid,
-- so no later binding can give it an instance.
reportImplHeadResidual : ModuleCtx ->
  String ->
  List (String, Int) ->
  List PredicateSlot ->
  Option Loc ->
  (IfaceRef, List Mono) ->
  Unit
reportImplHeadResidual mctx subject roots givens loc (iface, args) =
  let ids = flatMap monoUnboundIds args
  let headIds = map snd roots
  let named = map (p => (snd p, fst p)) roots
  let rendered = ppEach (Ref (typeNamesOf named)) (Ref 0) 3 args
  let written = writtenIfaceHere mctx iface
  let pred = "\{written.wiName} \{join " " rendered}"
  if isEmptyL ids || not (anyList (i => containsI i headIds) ids) then
    ()
  else if allList (i => containsI i headIds) ids then
    let vectorOf s = predicateSlotKnownArgs s.psArgs
    let stating = filterList (slotHasTypes iface args) givens
    let msg = match (map normalize args, rendered)
      _ if listLen stating > 1
        && hasIndexOutside (flatMap vectorOf givens) args =>
        undecidedPredicateMsg
          subject
          named
          written.wiName
          (map vectorOf (take 2 stating))
      ([TVar _], [vname]) =>
        undeclaredImplPrerequisiteMsg subject written.wiName vname
      _ => undeclaredImplPredicateMsg subject pred
    pushNamingIface mctx TImplMissingRequires loc written msg
  else if answeredOnlyByBindingHead
    mctx
    (omFromNames (map (r => intToString (snd r)) roots) omEmpty)
    iface
    args then
    let fixed =
      dedup (flatMap (r => if containsI (snd r) ids then [fst r] else []) roots)
    pushTypeErrorOnceAt
      mctx
      TImplMissingRequires
      loc
      (implGoalFixesHeadMsg subject pred fixed)
  else if isEmptyL
    (goalCandidates mctx omEmpty args (goalRows mctx iface args)) then
    reportUndeterminedNoImpl mctx iface args loc

methodLevelConstraintMonos : List String ->
  Ty ->
  List (String, Mono) ->
  List Mono
methodLevelConstraintMonos ifaceParams mty tvMap =
  flatMap
    (name => match lookupAssoc name tvMap
      Some m => [m]
      None => [])
    (methodLevelConstraintVarNames ifaceParams mty)

-- The Num obligations of variables that reach a boundary only through a
-- constrained callee's instantiation (a where helper generalized as
-- `Num r => a -> r`, used as `debug (two ())`).  They are on the call and
-- dictionary-application windows, not the boundary's own (#23); a top-level
-- group and a method body default them like any other candidate.
export
calleeNumObls : ModuleCtx -> Int -> Int -> List UObligation
calleeNumObls mctx callN0 dictN0 =
  numCallObls mctx.mcGraph (callUOblsWindow mctx callN0)
    ++ numDictObls mctx.mcGraph (dictAppsSince mctx.mcGraph dictN0)

-- #23 support: synthesize impl-obligation-shaped Num entries from a group's
-- pendingCallObligations / pendingDictApps deltas.  The Num constraint of an
-- ambiguous var reaching a group ONLY through a constrained-callee instantiation
-- (`main = println (app2 (==))`) is recorded on those refs, never on
-- pendingImplObligations, so group-level Num defaulting (defaultGroupNumWith /
-- groundNumVarsWith, which both reads candidate ids AND finds the live var to ground
-- from impl-shaped entries) never saw it — leaving an ungrounded var whose Num dict
-- route resolves RNone → a NULL dict word → build-time SIGTRAP (run is correct).
-- Only field 0 (iface) and field 3 (the live operand mono) are read downstream;
-- the rest mirror inferNumLitBare's placeholder shape.
-- Num is 1-param, so its obligation vector is a singleton; a wider predicate can
-- never be "Num" and is filtered out anyway.
export
numCallObls : GraphCtx -> List UObligation -> List UObligation
numCallObls _gctx [] = []
numCallObls gctx (o :: rest) = match (o.pred.iface.irName, uOblArgs gctx o)
  ("Num", [mono]) =>
    mkMethodOccObl
        (builtinIfaceRef gctx BNum)
        ["a"]
        (TyVar "a")
        mono
        []
        PNumLit
        o.loc
        o.uoScope
      :: numCallObls gctx rest
  _ => numCallObls gctx rest

numDictObls : GraphCtx -> List PendingDictApp -> List UObligation
-- #1155: the loc comes from the ENTRY's own snapshot.  This runs at a generalized
-- group close, well after inference left the call site, where the record's `mcLoc`
-- names no construct of the entry.
-- Behaviour-neutral by inspection rather than by hope: these synthetic entries feed
-- ONLY the Num-defaulting search (`NumBoundaryOwnedScc` →
-- `numConstrainedIds`/`groundNumVarsWith` → `numObligIds`/`numGoalsByVar`), and every one
-- of those readers destructures the 5th element as `_`.  Nothing renders it today;
-- the point is that the tuple stops carrying a span it knows to be wrong.
numDictObls _gctx [] = []
-- A spelling consumer of the widened route carrier — the `"Num"` test is a
-- name test against the prelude spelling, unchanged, so `.irName` is projected here.
numDictObls gctx (app :: rest) =
  flatMap
      (p =>
        if fst p == "Num" then
          [
            mkMethodOccObl
              (builtinIfaceRef gctx BNum)
              ["a"]
              (TyVar "a")
              (snd p)
              []
              PNumLit
              app.pdaLoc
              app.pdaScope,
          ]
        else
          [])
      (zip (map (i => i.irName) app.pdaIfaces) app.pdaMonos)
    ++ numDictObls gctx rest

-- ── The orphan rule (DICT §8 I5.1) ──

-- Reject each impl this module declares that it may not declare: it declares neither the
-- interface nor a type constructor written in the head ([mid] is the module, [cur] its
-- ordinal).
export
checkImplOrphans : ModuleCtx -> String -> ImplEnv -> Int -> Unit
checkImplOrphans mctx mid env cur =
  let increments = mctx.mcGraph.config.value.tcIncrements
  let increment other = omHasKey mid increments && omHasKey other increments
  let sc = kindScopeOf mctx
  each
    (orphanRowCheck mctx increment (implOwnerOf mctx.mcGraph mid))
    (filterList
      (row =>
        let (iface, tys, _) = ieRowTriple row
        ifaceTakes sc iface.irOrigin iface.irName (listLen tys))
      (ieRowsOwnedBy cur env))

-- `"__user__"` is the entry of a single-file check, whose ownership is the drive's
-- flat-entry fact, and the prelude is the stdlib's.  Any other id is a loaded
-- module, owned by the stdlib iff the drive lists it (`driveInputsFor`).
implOwnerOf : GraphCtx -> String -> ImplOwner
implOwnerOf gctx mid =
  let config = gctx.config.value
  let owned =
    if mid == "__user__" then
      config.tcFlatEntryIsStdlib
    else
      mid == preludeModuleId || omHasKey mid config.tcStdlibOwned
  if owned then StdlibModule mid else UserModule mid

orphanRowCheck : ModuleCtx -> (String -> Bool) -> ImplOwner -> ImplRow -> Unit
orphanRowCheck mctx increment owner row =
  let (iface, tys, _) = ieRowTriple row
  match implPlacementAmong increment owner iface tys
    -- A misapplied alias in the head has its own report, and the type it was meant
    -- for may be one this module declares.
    Orphan _ if isSome (openedHead mctx iface tys) => ()
    Orphan homes =>
      pushTypeErrorAt
        mctx
        TOrphanImpl
        (ieRowLoc row)
        (orphanImplMsg iface.irName (orphanHeadText tys) homes)
    _ => ()

orphanHeadText : List Ty -> String
orphanHeadText [t] = ppTy t
orphanHeadText tys = join " " (map ppTyAtom tys)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_scheme") ((mem "instantiateMethodTracked" false))))
(DUse false (UseGroup ("types" "impl_orphan") ((mem "ImplOwner" true) (mem "ImplPlacement" true) (mem "implPlacementAmong" false))))
(DUse false (UseGroup ("types" "tc_decls_kinds") ((mem "kindScopeOf" false) (mem "ifaceTakes" false) (mem "KindScope" false) (mem "reportWrittenKinds" false) (mem "reportIfaceArity" false) (mem "recoveredScope" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "PinWatch" true) (mem "SigVars" true) (mem "BuiltinClass" true) (mem "CohSweep" true) (mem "DeclaringBinder" true) (mem "DynCtx" true) (mem "WrittenContext" true) (mem "GrantBinder" true) (mem "HeadVarRoot" true) (mem "ImplBodySite" true) (mem "Kind" true) (mem "MethodBodyCheck" true) (mem "MethodBodyInstance" true) (mem "MethodBodyKind" true) (mem "MStep" true) (mem "NumBoundary" true) (mem "NumBoundaryDisposition" true) (mem "NumGuard" true) (mem "PredicateSlot" true) (mem "PredicateSlotArgs" true) (mem "MethodInstantiationSubst" false) (mem "Provenance" true) (mem "ScopedImplMethod" true) (mem "SiteCtx" true) (mem "TcEnv" true) (mem "UObligation" true) (mem "CeRow" false) (mem "ClassEnv" false) (mem "CohImpl" true) (mem "CohScan" true) (mem "GraphCtx" false) (mem "ImplEnv" false) (mem "ImplRow" true) (mem "ModuleCtx" false) (mem "PendingDictApp" false) (mem "siteFor" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "allArrowEffs" false) (mem "allConcreteHeads" false) (mem "anyConcreteHead" false) (mem "anyContainsI" false) (mem "anyMember" false) (mem "authCellsIn" false) (mem "authvarIdOf" false) (mem "authOrderIn" false) (mem "authOrderRow" false) (mem "cohEqMono" false) (mem "cohCommonInstance" false) (mem "cohOverlap" false) (mem "cohPpPair" false) (mem "containsI" false) (mem "dedupI" false) (mem "effvarIdOf" false) (mem "hasDupI" false) (mem "headVarRootOf" false) (mem "instantiateNamedMonos" false) (mem "isUnboundTvar" false) (mem "matchOneSided" false) (mem "monoRootIdSet" false) (mem "monoTyvarId" false) (mem "monoTyvarIds" false) (mem "monoUnboundIds" false) (mem "peelQual" false) (mem "sigTvarIds" false) (mem "tyAppSpine" false) (mem "tyvarId" false) (mem "tyVarNames" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "backticked" false) (mem "cohCrossModuleMsg" false) (mem "cohIncomparableHelp" false) (mem "cohUnrelatedMsg" false) (mem "cohOverlapMsg" false) (mem "cohPreludeOverlapMsg" false) (mem "collapsesTyvarsMsg" false) (mem "derivableIface" false) (mem "escapedHeadVarsMsg" false) (mem "escapedMethodVarsMsg" false) (mem "implGoalFixesHeadMsg" false) (mem "implHeadIndexMsg" false) (mem "implHeadQualifierMsg" false) (mem "implKindMismatchMsg" false) (mem "implTupleHeadKindMsg" false) (mem "methodBodyLaunderMsg" false) (mem "methodBodySubject" false) (mem "missingImplMethodMsg" false) (mem "narrowsImplHeadMsg" false) (mem "pinsTyvarMsg" false) (mem "superContextNoImplMsg" false) (mem "superContextUndeclaredMsg" false) (mem "undecidedPredicateMsg" false) (mem "undeclaredImplPredicateMsg" false) (mem "undeclaredImplPrerequisiteMsg" false) (mem "orphanImplMsg" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "callUOblsWindow" false) (mem "currentScopeStore" false) (mem "defaultReceiverOrdinal" false) (mem "dynAtIfSome" false) (mem "dynJudging" false) (mem "envAtIfSome" false) (mem "mctxAtIfSome" false) (mem "wMark" false) (mem "wPushAll" false) (mem "wRestore" false) (mem "wSnapshot" false) (mem "wWindow" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "aliasRow" false) (mem "moduleReaches" false) (mem "appliedKinds" false) (mem "tabNameLookup" false) (mem "builtinIfaceRef" false) (mem "ceLookupAt" false) (mem "ceMethodTyAt" false) (mem "ceRequiredAt" false) (mem "ceRowIfaceName" false) (mem "ceRowLoc" false) (mem "ceRowMethods" false) (mem "ceRowsOwnedBy" false) (mem "ceRowSupers" false) (mem "ceRowTyparams" false) (mem "ceSlotKindsAt" false) (mem "kindOfParams" false) (mem "declGradedScope" false) (mem "kindIsIndex" false) (mem "extendVars" false) (mem "ieRowIface" false) (mem "sameIfaceDecl" false) (mem "ieRowInst" false) (mem "ieRowLoc" false) (mem "ieRowOrd" false) (mem "ieRowsAll" false) (mem "ieRowsOwnedBy" false) (mem "ieRowTriple" false) (mem "ieScopedFor" false) (mem "ifaceTabKey" false) (mem "instRefMid" false) (mem "methodLevelConstraintVarNames" false) (mem "openedHead" false) (mem "removeAllS" false) (mem "tyTabKey" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "erredDuring" false) (mem "pushNamingIface" false) (mem "pushTypeError" false) (mem "pushTypeErrorAt" false) (mem "pushTypeErrorOnceAt" false) (mem "pushTypeErrorOncePerSite" false) (mem "writtenIfaceHere" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "openScope" false) (mem "captureScope" false) (mem "closeScope" false) (mem "enterLevel" false) (mem "closeDeclared" false) (mem "escapedVariables" false) (mem "exitLevel" false) (mem "freshTvMap" false) (mem "poisonVars" false) (mem "resolvePendingJoins" false) (mem "rowInto" false) (mem "settlePatLitsDeclared" false) (mem "unifyInto" false))))
(DUse false (UseGroup ("types" "tc_decls_types") ((mem "bindingForceFromAst" false) (mem "fromAstTypeE" false) (mem "kindsEq" false) (mem "refuseImplHeadRows" false) (mem "reportMixedVariables" false) (mem "rowArgNamesIn" false) (mem "sigConstraintsOf" false))))
(DUse false (UseGroup ("types" "tc_decls") ((mem "declaredVarMonos" false) (mem "implHeadScope" false) (mem "methodSchemesPure" false) (mem "sigToSchemeTvsIn" false) (mem "signatureNames" false) (mem "sigVarsForWith" false) (mem "tyConNamesInTy" false))))
(DUse false (UseGroup ("types" "tc_solve_givens") ((mem "givenAnswers" false) (mem "hasIndexOutside" false) (mem "predicateSlotKnownArgs" false) (mem "slotHasTypes" false) (mem "knownPredicateSlot" false) (mem "methodLevelPredicateSlots" false) (mem "predicateSlotKnownSupers" false) (mem "publishMethodPredGivens" false) (mem "registerSlotPredGivens" false))))
(DUse false (UseGroup ("types" "tc_solve_entail") ((mem "goalCandidates" false) (mem "goalRows" false) (mem "reqWalkEnter" false) (mem "reqWalkStart" false) (mem "superParamsOf" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "answeredOnlyByBindingHead" false) (mem "dictAppsSince" false) (mem "goalsMark" false) (mem "improveByUniqueImpl" false) (mem "settleDeterminedReads" false) (mem "declaredHeadInstance" false) (mem "declaredRowHolds" false) (mem "DeclaredHeadInstance" true) (mem "solvedOnWalk" false) (mem "uOblArgs" false))))
(DUse false (UseGroup ("types" "tc_solve_check") ((mem "callOblsWindow" false) (mem "callPredOf" false) (mem "checkWrittenContext" false) (mem "finalizeNumBoundary" false) (mem "gateRefutes" false) (mem "goalResiduals" false) (mem "holdDeferredGoals" false) (mem "withKnownSupers" false) (mem "numConstrainedIds" false) (mem "oblPredOf" false) (mem "registerImplRequires" false) (mem "rejectUndeterminedVectors" false) (mem "rejectWithheldAmbiguity" false) (mem "reportUndeterminedNoImpl" false) (mem "reqWalkReported" false))))
(DUse false (UseGroup ("types" "tc_effects") ((mem "DeclaredBy" true) (mem "DeclaredContract" true) (mem "EffectContract" false) (mem "beginEffectContract" false) (mem "checkMethodEffVarRigidity" false) (mem "eagerIndexOnlyVars" false) (mem "finishEffectContract" false) (mem "indexOnlyEffVars" false) (mem "launderEscapeFromLog" false) (mem "performSiteIn" false))))
(DUse false (UseGroup ("types" "tc_grants") ((mem "markSourceless" false) (mem "methodGrantOf" false) (mem "ownTailIds" false) (mem "recordClauseFileBound" false) (mem "recordFileBound" false))))
(DUse false (UseGroup ("types" "tc_occurrence") ((mem "mkMethodOccObl" false) (mem "noteDeclaration" false))))
(DUse false (UseGroup ("types" "tc_groups") ((mem "determineGoals" false) (mem "nestedRequireGoals" false) (mem "sccProtectedSignatureIds" false))))
(DUse false (UseGroup ("types" "tc_infer") ((mem "declareRigidVars" false) (mem "inferBindingChecked" false) (mem "valueSpanLoc" false))))
(DUse false (UseGroup ("types" "scopes") ((mem "DefaultBodyIdentity" true) (mem "ScopeOwner" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "implIfaceLoc" false) (mem "ImplSource" true) (mem "Constraint" true) (mem "Decl" true) (mem "Expr" true) (mem "FunClause" true) (mem "IfaceMethod" true) (mem "ImplMethod" true) (mem "Loc" true) (mem "MethodDefault" true) (mem "Pat" true) (mem "Require" true) (mem "Super" true) (mem "TabKey" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "firstTyLoc" false) (mem "firstTyLocList" false) (mem "implMethodName" false) (mem "orElseLoc" false) (mem "sameTyConHead" false))))
(DUse false (UseGroup ("types" "repr") ((mem "TypeNames" false) (mem "typeNamesOf" false) (mem "effvarNameKey" false) (mem "IfaceRef" true) (mem "Mono" true) (mem "binderBound" false) (mem "lookupAssocI" false) (mem "normalize" false) (mem "ppEach" false) (mem "ppTy" false) (mem "ppTyAtom" false) (mem "qualifiedIfaceLabel" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" true) (mem "Behind" true))))
(DUse false (UseGroup ("support" "util") ((mem "preludeModuleId" false) (mem "allList" false) (mem "anyList" false) (mem "contains" false) (mem "dedup" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "reverseL" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "get" false) (mem "indexed" false) (mem "partition" false) (mem "range" false) (mem "reverse" false) (mem "zip" false) (mem "take" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "boundAuthvar" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" true) (mem "effrowNorm" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "exprSpanLoc" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "firstExprLoc" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "ifaceWordOf" false))))
(DUse false (UseGroup ("types" "superclass") ((mem "lookupPos" false) (mem "mapAll" false) (mem "superIfaceRef" false))))
(DUse false (UseGroup ("types" "registry") ((mem "regKeyOfTab" false))))
(DUse false (UseAlias ("types" "scopes") "Scopes"))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "checkGradedImplHeads" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindScope") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit")))))))
(DFunDef false "checkGradedImplHeads" ((PVar "mctx") (PVar "sc") (PVar "ce") (PVar "cur") (PVar "prog")) (EApp (EApp (EVar "each") (EApp (EApp (EApp (EApp (EVar "checkGradedImplHeadDecl") (EVar "mctx")) (EVar "sc")) (EVar "ce")) (EVar "cur"))) (EVar "prog")))
(DTypeSig false "checkGradedImplHeadDecl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindScope") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "Decl") (TyCon "Unit")))))))
(DFunDef false "checkGradedImplHeadDecl" ((PVar "mctx") (PVar "sc") (PVar "ce") (PVar "cur") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "reqs" None) (rf "implOrigin" (PVar "o")) (rf "implSource" None)) true)) (EBlock (DoLet false false (PVar "site") (EApp (EVar "implIfaceLoc") (EVar "implSource"))) (DoLet false false (PVar "wellFormed") (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "requireArityWrong") (EVar "mctx")) (EVar "sc")) (EVar "r"))))) (EVar "reqs"))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportIfaceArity") (EVar "mctx")) (EVar "sc")) (EVar "o")) (EVar "iface")) (EVar "site")) (EApp (EVar "listLen") (EVar "tys"))) (ELit LUnit) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkImplHeadKinds") (EVar "mctx")) (EVar "sc")) (EVar "ce")) (EVar "cur")) (ERecordCreate "IfaceRef" ((fa "irName" (EVar "iface")) (fa "irOrigin" (EVar "o"))))) (EVar "site")) (EVar "tys")) (EVar "wellFormed")))))) (clause (PWild) (ELit LUnit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "checkImplHeadKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindScope") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyCon "Unit"))))))))))
(DFunDef false "checkImplHeadKinds" ((PVar "mctx") (PVar "sc") (PVar "ce") (PVar "cur") (PRec "IfaceRef" ((rf "irName" (PVar "iface")) (rf "irOrigin" (PVar "o"))) false) (PVar "site") (PVar "tys") (PVar "reqs")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkGradedImplTys") (EVar "mctx")) (EVar "ce")) (EVar "cur")) (EVar "o")) (EVar "iface")) (ELit (LInt 0))) (EVar "tys"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "reportMixedVariables") (EVar "mctx")) (EListLit)) (EVar "site")) (EBinOp "++" (EVar "tys") (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "requireArgs"))) (EVar "reqs"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "reportWrittenKinds") (EVar "mctx")) (EVar "sc")) (EListLit)) (EVar "site")) (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "implSlotKinds") (EVar "ce")) (EVar "cur")) (EVar "o")) (EVar "iface")) (ELit (LInt 0))) (EVar "tys")) (EApp (EApp (EVar "flatMap") (EApp (EVar "requireSlotKinds") (EVar "sc"))) (EVar "reqs")))))))
(DTypeSig false "requireArityWrong" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindScope") (TyFun (TyCon "Require") (TyCon "Bool")))))
(DFunDef false "requireArityWrong" ((PVar "mctx") (PVar "sc") (PRec "Require" ((rf "requireHead" (PVar "n")) (rf "requireArgs" (PVar "args")) (rf "requireOrigin" (PVar "o")) (rf "requireLoc" (PVar "loc"))) false)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportIfaceArity") (EVar "mctx")) (EVar "sc")) (EVar "o")) (EVar "n")) (EVar "loc")) (EApp (EVar "listLen") (EVar "args"))))
(DTypeSig false "implSlotKinds" (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Kind")) (TyCon "Ty"))))))))))
(DFunDef false "implSlotKinds" ((PVar "ce") (PVar "cur") (PVar "o") (PVar "iface") (PVar "i0") (PVar "tys0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "i") (PCons (PVar "t") (PVar "rest"))) (EBinOp "::" (ETuple (EApp (EApp (EVar "map") (EVar "kindOfParams")) (EApp (EApp (EApp (EApp (EVar "ceSlotKindsAt") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EVar "o")) (EVar "iface")))) (EVar "cur")) (EVar "i")) (EVar "ce"))) (EVar "t")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "tys0"))))
(DTypeSig false "requireSlotKinds" (TyFun (TyCon "KindScope") (TyFun (TyCon "Require") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Kind")) (TyCon "Ty"))))))
(DFunDef false "requireSlotKinds" ((PVar "sc") (PRec "Require" ((rf "requireHead" (PVar "n")) (rf "requireOrigin" (PVar "o")) (rf "requireArgs" (PVar "args"))) false)) (EApp (EApp (EVar "slotKindsFor") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EFieldAccess (EVar "sc") "ksIfaces") (EVar "o")) (EVar "n")))) (EVar "args")))
(DTypeSig false "slotKindsFor" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Kind")) (TyCon "Ty"))))))
(DFunDef false "slotKindsFor" (PWild (PList)) (EListLit))
(DFunDef false "slotKindsFor" ((PCons (PVar "k") (PVar "ks")) (PCons (PVar "t") (PVar "ts"))) (EBinOp "::" (ETuple (EApp (EVar "Some") (EVar "k")) (EVar "t")) (EApp (EApp (EVar "slotKindsFor") (EVar "ks")) (EVar "ts"))))
(DFunDef false "slotKindsFor" ((PList) (PCons (PVar "t") (PVar "ts"))) (EBinOp "::" (ETuple (EVar "None") (EVar "t")) (EApp (EApp (EVar "slotKindsFor") (EListLit)) (EVar "ts"))))
(DTypeSig false "checkGradedImplTys" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Unit")))))))))
(DFunDef false "checkGradedImplTys" ((PVar "mctx") (PVar "ce") (PVar "cur") (PVar "o") (PVar "iface") (PVar "i0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ELit LUnit)) (clause ((PVar "i") (PCons (PVar "t") (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "ceSlotKindsAt") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EVar "o")) (EVar "iface")))) (EVar "cur")) (EVar "i")) (EVar "ce")) (arm (PCon "Some" (PVar "want")) ((GBool (EApp (EApp (EVar "anyList") (EVar "kindIsIndex")) (EVar "want")))) (EApp (EApp (EApp (EApp (EVar "checkGradedImplHead") (EVar "mctx")) (EVar "iface")) (EVar "t")) (EVar "want"))) (arm PWild () (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "xs0"))))
(DTypeSig false "checkGradedImplHead" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "Unit"))))))
(DFunDef false "checkGradedImplHead" ((PVar "mctx") (PVar "iface") (PVar "t") (PVar "want")) (EMatch (EApp (EVar "tyAppSpine") (EVar "t")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConLoc" (PVar "loc")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "applied")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkGradedImplHeadCon") (EVar "mctx")) (EVar "iface")) (EVar "o")) (EVar "n")) (EVar "loc")) (EApp (EVar "listLen") (EVar "applied"))) (EVar "want"))) (arm (PTuple (PCon "TyTuple" (PVar "ts")) PWild) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TImplKindMismatch")) (EApp (EVar "firstTyLocList") (EVar "ts"))) (EApp (EApp (EApp (EVar "implTupleHeadKindMsg") (EVar "iface")) (EApp (EVar "listLen") (EVar "ts"))) (EVar "want")))) (arm PWild () (ELit LUnit))))
(DTypeSig false "checkGradedImplHeadCon" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "Unit")))))))))
(DFunDef false "checkGradedImplHeadCon" ((PVar "mctx") (PVar "iface") (PVar "o") (PVar "n") (PVar "loc") (PVar "nApplied") (PVar "want")) (EMatch (EApp (EApp (EApp (EApp (EVar "headRemainingKinds") (EVar "mctx")) (EVar "o")) (EVar "n")) (EVar "nApplied")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "got")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkGradedImplHeadKinds") (EVar "mctx")) (EVar "iface")) (EVar "n")) (EVar "loc")) (EVar "nApplied")) (EVar "want")) (EVar "got")))))
(DTypeSig false "headRemainingKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "headRemainingKinds" ((PVar "mctx") (PVar "o") (PVar "n") (PVar "nApplied")) (ELetGroup ((lgb "key" (clause () (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))))) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "aliasRow") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value")) (EVar "key"))) (EVar "None") (EIf (EVar "otherwise") (EApp (EApp (EVar "map") (EApp (EVar "drop") (EVar "nApplied"))) (EApp (EApp (EVar "tabNameLookup") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (EVar "key"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "checkGradedImplHeadKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "Unit")))))))))
(DFunDef false "checkGradedImplHeadKinds" ((PVar "mctx") (PVar "iface") (PVar "n") (PVar "loc") (PVar "nApplied") (PVar "want") (PVar "got")) (EIf (EApp (EApp (EVar "kindsEq") (EVar "got")) (EVar "want")) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TImplKindMismatch")) (EVar "loc")) (EApp (EApp (EApp (EApp (EApp (EVar "implKindMismatchMsg") (EVar "iface")) (EVar "n")) (EVar "nApplied")) (EVar "want")) (EVar "got"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "registerMethodBodyGrants" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "MethodBodyInstance") (TyFun (TyCon "ScopeId") (TyCon "Unit"))))))))
(DFunDef false "registerMethodBodyGrants" ((PVar "gctx") (PVar "iface") (PVar "mname") (PVar "heads") (PVar "inst") (PCon "ScopeId" (PVar "sid"))) (EBlock (DoLet false false (PVar "headIds") (EApp (EVar "IdMap.keys") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "h")) (EApp (EApp (EVar "authCellsIn") (EVar "h")) (EVar "acc")))) (EVar "Map.empty")) (EVar "heads")))) (DoExpr (EApp (EApp (EVar "markSourceless") (EVar "gctx")) (EVar "headIds"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "methodGrantOf") (EVar "gctx")) (EApp (EApp (EVar "ifaceWordOf") (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName"))) (EVar "mname")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "mg")) () (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "headIds"))))) (EApp (EVar "reverse") (EApp (EApp (EVar "authOrderRow") (EFieldAccess (EVar "inst") "mbiContractForce")) (EApp (EApp (EVar "authOrderIn") (EFieldAccess (EVar "inst") "mbiExpected")) (EListLit)))))) (DoLet false false (PVar "ownTails") (EApp (EApp (EVar "ownTailIds") (EVar "heads")) (EFieldAccess (EVar "inst") "mbiExpected"))) (DoLet false false (PVar "ids") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EApp (EVar "optionOr") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EApp (EVar "get") (EVar "k")) (EVar "own"))))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EApp (EVar "listLen") (EFieldAccess (EVar "mg") "mgNames")))) (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EApp (EVar "optionOr") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EApp (EVar "get") (EVar "k")) (EVar "ownTails"))))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EFieldAccess (EVar "mg") "mgTails"))))) (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "grants")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "gsBodies")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "sid")) (EApp (EApp (EVar "BodyGrantBinder") (EVar "mname")) (EVar "ids"))) (EFieldAccess (EFieldAccess (EVar "st") "gsBodies") "value"))))))))))
(DTypeSig false "numChannelRootSet" (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "numChannelRootSet" ((PVar "obls") (PVar "channels")) (EBlock (DoLet false false (PVar "channelIds") (EApp (EVar "monoRootIdSet") (EVar "channels"))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterList") (ELam ((PVar "name")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "channelIds")))) (EApp (EApp (EVar "map") (EVar "intToString")) (EApp (EVar "dedupI") (EApp (EVar "numConstrainedIds") (EVar "obls")))))) (EVar "omEmpty")))))
(DTypeSig false "cohFreshTys" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "cohFreshTys" ((PVar "mctx") (PVar "tys")) (EMatch (EApp (EApp (EVar "implHeadMonos") (EVar "mctx")) (EVar "tys")) (arm (PTuple PWild PWild (PVar "heads")) () (EVar "heads"))))
(DTypeSig false "implHeadMonos" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyCon "SigVars") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "implHeadMonos" ((PVar "mctx") (PVar "tys")) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "checkImplHeadIndices") (EVar "mctx"))) (EVar "tys"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "checkImplHeadQualifiers") (EVar "mctx"))) (EVar "tys"))) (DoExpr (EApp (EApp (EVar "implHeadScope") (EVar "mctx")) (EVar "tys")))))
(DTypeSig false "checkImplHeadIndices" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Unit"))))
(DFunDef false "checkImplHeadIndices" ((PVar "mctx") (PCon "TyApp" (PVar "a") (PVar "b"))) (EMatch (EApp (EVar "tyAppSpine") (EApp (EApp (EVar "TyApp") (EVar "a")) (EVar "b"))) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "checkHeadIndexSlots") (EVar "mctx")) (EVar "o")) (EVar "n")) (EVar "args"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "checkImplHeadIndices") (EVar "mctx"))) (EVar "args"))))) (arm (PTuple (PVar "hd") (PVar "args")) () (EBlock (DoExpr (EApp (EApp (EVar "checkImplHeadIndices") (EVar "mctx")) (EVar "hd"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "checkImplHeadIndices") (EVar "mctx"))) (EVar "args")))))))
(DFunDef false "checkImplHeadIndices" ((PVar "mctx") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EVar "checkImplHeadIndices") (EVar "mctx")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "checkImplHeadIndices") (EVar "mctx")) (EVar "b")))))
(DFunDef false "checkImplHeadIndices" ((PVar "mctx") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "each") (EApp (EVar "checkImplHeadIndices") (EVar "mctx"))) (EVar "ts")))
(DFunDef false "checkImplHeadIndices" ((PVar "mctx") (POr (PCon "TyEffect" PWild PWild (PVar "t")) (PCon "TyConstrained" PWild (PVar "t")) (PCon "TyNamed" PWild (PVar "t") PWild) (PCon "TyQual" (PVar "t") PWild PWild))) (EApp (EApp (EVar "checkImplHeadIndices") (EVar "mctx")) (EVar "t")))
(DFunDef false "checkImplHeadIndices" ((PVar "_mctx") (POr (PCon "TyVar" PWild) (PRec "TyCon" ((rf "tyConName" PWild)) false) (PCon "TyAuth" PWild PWild) (PCon "TyRow" PWild PWild PWild))) (ELit LUnit))
(DTypeSig false "checkHeadIndexSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Unit"))))))
(DFunDef false "checkHeadIndexSlots" ((PVar "mctx") (PVar "o") (PVar "n") (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "appliedKinds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (EVar "args")) (arm (PCon "Some" (PVar "kinds")) () (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "ka")) (EMatch (EVar "ka") (arm (PTuple (PCon "KAuth" PWild PWild) (PCon "TyAuth" (PVar "ps") (PVar "loc"))) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TAuthorityKind")) (EVar "loc")) (EApp (EApp (EVar "implHeadIndexMsg") (EVar "n")) (EApp (EVar "ppTy") (EApp (EApp (EVar "TyAuth") (EVar "ps")) (EVar "loc")))))) (arm PWild () (ELit LUnit))))) (ELit LUnit)) (EApp (EApp (EVar "zip") (EVar "kinds")) (EVar "args")))) (arm PWild () (ELit LUnit))))
(DTypeSig false "checkImplHeadQualifiers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Unit"))))
(DFunDef false "checkImplHeadQualifiers" ((PVar "mctx") (PCon "TyQual" (PVar "inner") (PVar "terms") (PVar "loc"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TAuthorityKind")) (EVar "loc")) (EApp (EVar "implHeadQualifierMsg") (EApp (EVar "ppTy") (EApp (EApp (EApp (EVar "TyQual") (EVar "inner")) (EVar "terms")) (EVar "loc")))))) (DoExpr (EApp (EApp (EVar "checkImplHeadQualifiers") (EVar "mctx")) (EVar "inner")))))
(DFunDef false "checkImplHeadQualifiers" ((PVar "mctx") (PCon "TyApp" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EVar "checkImplHeadQualifiers") (EVar "mctx")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "checkImplHeadQualifiers") (EVar "mctx")) (EVar "b")))))
(DFunDef false "checkImplHeadQualifiers" ((PVar "mctx") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EVar "checkImplHeadQualifiers") (EVar "mctx")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "checkImplHeadQualifiers") (EVar "mctx")) (EVar "b")))))
(DFunDef false "checkImplHeadQualifiers" ((PVar "mctx") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "each") (EApp (EVar "checkImplHeadQualifiers") (EVar "mctx"))) (EVar "ts")))
(DFunDef false "checkImplHeadQualifiers" ((PVar "mctx") (POr (PCon "TyEffect" PWild PWild (PVar "t")) (PCon "TyConstrained" PWild (PVar "t")) (PCon "TyNamed" PWild (PVar "t") PWild))) (EApp (EApp (EVar "checkImplHeadQualifiers") (EVar "mctx")) (EVar "t")))
(DFunDef false "checkImplHeadQualifiers" ((PVar "_mctx") (POr (PCon "TyVar" PWild) (PRec "TyCon" ((rf "tyConName" PWild)) false) (PCon "TyAuth" PWild PWild) (PCon "TyRow" PWild PWild PWild))) (ELit LUnit))
(DTypeSig false "cohImplOfRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplRow") (TyCon "CohImpl"))))
(DFunDef false "cohImplOfRow" ((PVar "mctx") (PVar "r")) (EMatch (EApp (EVar "ieRowTriple") (EVar "r")) (arm (PTuple (PVar "ir") (PVar "tys") PWild) () (EApp (EApp (EApp (EApp (EVar "CohImpl") (EVar "ir")) (EApp (EApp (EVar "cohFreshTys") (EVar "mctx")) (EVar "tys"))) (EApp (EVar "instRefMid") (EApp (EVar "ieRowInst") (EVar "r")))) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLocList") (EVar "tys"))) (EApp (EVar "ieRowLoc") (EVar "r")))))))
(DTypeSig false "cohPreludeOrd" (TyCon "Int"))
(DFunDef false "cohPreludeOrd" () (ELit (LInt 0)))
(DTypeSig false "cohPreludeRows" (TyFun (TyCon "ImplEnv") (TyApp (TyCon "List") (TyCon "ImplRow"))))
(DFunDef false "cohPreludeRows" ((PVar "env")) (EApp (EApp (EVar "ieRowsOwnedBy") (EVar "cohPreludeOrd")) (EVar "env")))
(DTypeSig false "cohRowsOf" (TyFun (TyCon "ImplEnv") (TyApp (TyCon "List") (TyCon "ImplRow"))))
(DFunDef false "cohRowsOf" ((PVar "env")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EBinOp "/=" (EApp (EVar "ieRowOrd") (EVar "r")) (EVar "cohPreludeOrd")))) (EApp (EVar "ieRowsAll") (EVar "env"))))
(DTypeSig false "cohRowsOwnedBy" (TyFun (TyCon "Int") (TyFun (TyCon "ImplEnv") (TyApp (TyCon "List") (TyCon "ImplRow")))))
(DFunDef false "cohRowsOwnedBy" ((PVar "cur") (PVar "env")) (EIf (EBinOp "==" (EVar "cur") (EVar "cohPreludeOrd")) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EVar "ieRowsOwnedBy") (EVar "cur")) (EVar "env")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "cohSubsumes" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "cohSubsumes" ((PVar "general") (PVar "specific")) (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "general")) (EApp (EVar "listLen") (EVar "specific"))) (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EApp (EVar "matchOneSided") (EVar "cohStep")) (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "==" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "cohEqMono")) (EApp (EApp (EVar "zip") (EVar "general")) (EVar "specific"))) (EListLit))) (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "cohStep" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyApp (TyApp (TyCon "MStep") (TyCon "Int")) (TyCon "Mono")) (TyCon "Mono")))))
(DFunDef false "cohStep" ((PVar "g0") (PVar "s0")) (EBlock (DoLet false false (PVar "g") (EApp (EVar "peelQual") (EApp (EVar "normalize") (EVar "g0")))) (DoLet false false (PVar "s") (EApp (EVar "peelQual") (EApp (EVar "normalize") (EVar "s0")))) (DoExpr (EMatch (EVar "g") (arm (PCon "TVar" (PVar "c")) () (EApp (EVar "MVar") (EApp (EVar "tyvarId") (EVar "c")))) (arm (PCon "TCon" (PVar "a") (PVar "oa")) () (EMatch (EVar "s") (arm (PCon "TCon" (PVar "b") (PVar "ob")) () (EIf (EApp (EApp (EApp (EApp (EVar "sameTyConHead") (EVar "a")) (EVar "oa")) (EVar "b")) (EVar "ob")) (EVar "MOk") (EVar "MFail"))) (arm (PCon "TRigid" (PVar "b")) () (EIf (EBinOp "==" (EVar "a") (EVar "b")) (EVar "MOk") (EVar "MFail"))) (arm PWild () (EVar "MFail")))) (arm (PCon "TRigid" (PVar "a")) () (EMatch (EVar "s") (arm (PCon "TRigid" (PVar "b")) () (EIf (EBinOp "==" (EVar "a") (EVar "b")) (EVar "MOk") (EVar "MFail"))) (arm (PCon "TCon" (PVar "b") PWild) () (EIf (EBinOp "==" (EVar "a") (EVar "b")) (EVar "MOk") (EVar "MFail"))) (arm PWild () (EVar "MFail")))) (arm (PCon "TApp" (PVar "f1") (PVar "a1")) () (EMatch (EVar "s") (arm (PCon "TApp" (PVar "f2") (PVar "a2")) () (EApp (EVar "MKids") (EListLit (ETuple (EVar "f1") (EVar "f2")) (ETuple (EVar "a1") (EVar "a2"))))) (arm PWild () (EVar "MFail")))) (arm (PCon "TFun" (PVar "a1") PWild (PVar "b1")) () (EMatch (EVar "s") (arm (PCon "TFun" (PVar "a2") PWild (PVar "b2")) () (EApp (EVar "MKids") (EListLit (ETuple (EVar "a1") (EVar "a2")) (ETuple (EVar "b1") (EVar "b2"))))) (arm PWild () (EVar "MFail")))) (arm (PCon "TEff" PWild) () (EMatch (EVar "s") (arm (PCon "TEff" PWild) () (EVar "MOk")) (arm PWild () (EVar "MFail")))) (arm (PCon "TAuth" PWild) () (EMatch (EVar "s") (arm (PCon "TAuth" PWild) () (EVar "MOk")) (arm PWild () (EVar "MFail")))) (arm (PCon "TQual" PWild PWild) () (EVar "MFail"))))))
(DTypeSig false "cohStrictlyMoreSpecific" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "cohStrictlyMoreSpecific" ((PVar "a") (PVar "b")) (EBinOp "&&" (EApp (EApp (EVar "cohSubsumes") (EVar "b")) (EVar "a")) (EApp (EVar "not") (EApp (EApp (EVar "cohSubsumes") (EVar "a")) (EVar "b")))))
(DTypeSig false "cohScan" (TyFun (TyCon "CohSweep") (TyFun (TyFun (TyCon "CohImpl") (TyFun (TyCon "CohImpl") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "CohImpl")) (TyFun (TyApp (TyCon "List") (TyCon "CohImpl")) (TyCon "CohScan"))))))
(DFunDef false "cohScan" ((PVar "sweep") (PVar "ranked") (PVar "impls") (PVar "fixed")) (ELetGroup ((lgb "entries" (clause () (EApp (EApp (EVar "map") (EVar "cohEntryOf")) (EApp (EVar "indexed") (EVar "impls"))))) (lgb "fixedIndex" (clause () (EApp (EVar "cohIndexOf") (EApp (EApp (EVar "map") (EVar "cohEntryOf")) (EApp (EVar "indexed") (EVar "fixed")))))) (lgb "go" (clause ((PList) PWild PWild (PVar "acc")) (EVar "acc")) (clause ((PCons (PVar "e") (PVar "rest")) (PVar "later") (PVar "twins") (PVar "acc")) (EIf (EApp (EVar "cohScanDone") (EVar "acc")) (EVar "acc") (EIf (EApp (EApp (EVar "IdMap.has") (EFieldAccess (EVar "e") "cePlace")) (EVar "twins")) (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "cohIndexDrop") (EVar "e")) (EVar "later"))) (EVar "twins")) (EVar "acc")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "cohIndexDrop") (EVar "e")) (EVar "later"))) (DoLet false false (PTuple (PVar "moreTwins") (PVar "own")) (EApp (EApp (EApp (EApp (EApp (EVar "cohScanInner") (EVar "sweep")) (EVar "ranked")) (EFieldAccess (EVar "e") "ceImpl")) (EApp (EApp (EVar "cohCandidates") (EVar "e")) (EVar "after"))) (ETuple (EVar "twins") (EVar "acc")))) (DoLet false false (PTuple PWild (PVar "scanned")) (EApp (EApp (EApp (EApp (EApp (EVar "cohScanInner") (EVar "sweep")) (EVar "ranked")) (EFieldAccess (EVar "e") "ceImpl")) (EApp (EApp (EVar "cohCandidates") (EVar "e")) (EVar "fixedIndex"))) (ETuple (EVar "IdMap.empty") (EVar "own")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "after")) (EVar "moreTwins")) (EVar "scanned")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "entries")) (EApp (EVar "cohIndexOf") (EVar "entries"))) (EVar "IdMap.empty")) (EApp (EApp (EVar "CohScan") (EVar "None")) (EVar "None")))))
(DData Private "CohEntry" () ((variant "CohEntry" (ConNamed (field "cePlace" (TyCon "Int")) (field "ceIface" (TyCon "String")) (field "ceHead" (TyApp (TyCon "Option") (TyCon "String"))) (field "ceImpl" (TyCon "CohImpl"))))) ())
(DData Private "CohFile" () ((variant "CohFile" (ConNamed (field "cfAll" (TyApp (TyCon "List") (TyCon "CohEntry"))) (field "cfHeadless" (TyApp (TyCon "List") (TyCon "CohEntry"))) (field "cfByHead" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "CohEntry"))))))) ())
(DTypeSig false "cohEntryOf" (TyFun (TyTuple (TyCon "Int") (TyCon "CohImpl")) (TyCon "CohEntry")))
(DFunDef false "cohEntryOf" ((PTuple (PVar "place") (PAs "e" (PCon "CohImpl" (PVar "iface") (PVar "tys") PWild PWild)))) (ERecordCreate "CohEntry" ((fa "cePlace" (EVar "place")) (fa "ceIface" (EFieldAccess (EVar "iface") "irName")) (fa "ceHead" (EApp (EVar "cohHeadOf") (EVar "tys"))) (fa "ceImpl" (EVar "e")))))
(DTypeSig false "cohHeadOf" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "cohHeadOf" ((PList)) (EVar "None"))
(DFunDef false "cohHeadOf" ((PCons (PVar "t") PWild)) (ELetGroup ((lgb "go" (clause ((PVar "m")) (EMatch (EApp (EVar "peelQual") (EApp (EVar "normalize") (EVar "m"))) (arm (PCon "TVar" PWild) () (EVar "None")) (arm (PCon "TCon" (PVar "n") PWild) () (EApp (EVar "Some") (EVar "n"))) (arm (PCon "TRigid" (PVar "n")) () (EApp (EVar "Some") (EVar "n"))) (arm (PCon "TApp" (PVar "f") PWild) () (EApp (EVar "go") (EVar "f"))) (arm (PCon "TFun" PWild PWild PWild) () (EApp (EVar "Some") (ELit (LString "->")))) (arm (PCon "TEff" PWild) () (EApp (EVar "Some") (ELit (LString "<>")))) (arm (PCon "TAuth" PWild) () (EApp (EVar "Some") (ELit (LString "@")))) (arm (PCon "TQual" (PVar "a") PWild) () (EApp (EVar "go") (EVar "a"))))))) (EApp (EVar "go") (EVar "t"))))
(DTypeSig false "cohIndexOf" (TyFun (TyApp (TyCon "List") (TyCon "CohEntry")) (TyApp (TyCon "OrdMap") (TyCon "CohFile"))))
(DFunDef false "cohIndexOf" ((PVar "entries")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "e")) (EApp (EApp (EApp (EVar "cohRefile") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "e") (EVar "$sec$s")))) (EVar "e")) (EVar "acc")))) (EVar "omEmpty")) (EApp (EVar "reverseL") (EVar "entries"))))
(DTypeSig false "cohIndexDrop" (TyFun (TyCon "CohEntry") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CohFile")) (TyApp (TyCon "OrdMap") (TyCon "CohFile")))))
(DFunDef false "cohIndexDrop" () (EApp (EVar "cohRefile") (EApp (EVar "drop") (ELit (LInt 1)))))
(DTypeSig false "cohRefile" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "CohEntry")) (TyApp (TyCon "List") (TyCon "CohEntry"))) (TyFun (TyCon "CohEntry") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CohFile")) (TyApp (TyCon "OrdMap") (TyCon "CohFile"))))))
(DFunDef false "cohRefile" ((PVar "f") (PVar "e") (PVar "index")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "cohFileFor") (EFieldAccess (EVar "e") "ceIface")) (EVar "index"))) (DoLet false false (PVar "filed") (EMatch (EFieldAccess (EVar "e") "ceHead") (arm (PCon "None") () (EVariantUpdate "CohFile" (EVar "file") ((fa "cfAll" (EApp (EVar "f") (EFieldAccess (EVar "file") "cfAll"))) (fa "cfHeadless" (EApp (EVar "f") (EFieldAccess (EVar "file") "cfHeadless")))))) (arm (PCon "Some" (PVar "h")) () (EVariantUpdate "CohFile" (EVar "file") ((fa "cfAll" (EApp (EVar "f") (EFieldAccess (EVar "file") "cfAll"))) (fa "cfByHead" (EApp (EApp (EApp (EVar "omInsert") (EVar "h")) (EApp (EVar "f") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "h")) (EFieldAccess (EVar "file") "cfByHead"))))) (EFieldAccess (EVar "file") "cfByHead")))))))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "e") "ceIface")) (EVar "filed")) (EVar "index")))))
(DTypeSig false "cohFileFor" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CohFile")) (TyCon "CohFile"))))
(DFunDef false "cohFileFor" ((PVar "iface") (PVar "index")) (EApp (EApp (EVar "optionOr") (ERecordCreate "CohFile" ((fa "cfAll" (EListLit)) (fa "cfHeadless" (EListLit)) (fa "cfByHead" (EVar "omEmpty"))))) (EApp (EApp (EVar "omLookup") (EVar "iface")) (EVar "index"))))
(DTypeSig false "cohCandidates" (TyFun (TyCon "CohEntry") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CohFile")) (TyApp (TyCon "List") (TyCon "CohEntry")))))
(DFunDef false "cohCandidates" ((PVar "e") (PVar "index")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "cohFileFor") (EFieldAccess (EVar "e") "ceIface")) (EVar "index"))) (DoExpr (EMatch (EFieldAccess (EVar "e") "ceHead") (arm (PCon "None") () (EFieldAccess (EVar "file") "cfAll")) (arm (PCon "Some" (PVar "h")) () (EApp (EApp (EVar "cohMerge") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "h")) (EFieldAccess (EVar "file") "cfByHead")))) (EFieldAccess (EVar "file") "cfHeadless")))))))
(DTypeSig false "cohMerge" (TyFun (TyApp (TyCon "List") (TyCon "CohEntry")) (TyFun (TyApp (TyCon "List") (TyCon "CohEntry")) (TyApp (TyCon "List") (TyCon "CohEntry")))))
(DFunDef false "cohMerge" ((PList) (PVar "ys")) (EVar "ys"))
(DFunDef false "cohMerge" ((PVar "xs") (PList)) (EVar "xs"))
(DFunDef false "cohMerge" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "<=" (EFieldAccess (EVar "x") "cePlace") (EFieldAccess (EVar "y") "cePlace")) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "cohMerge") (EVar "xs")) (EBinOp "::" (EVar "y") (EVar "ys")))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "y") (EApp (EApp (EVar "cohMerge") (EBinOp "::" (EVar "x") (EVar "xs"))) (EVar "ys"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "cohScanDone" (TyFun (TyCon "CohScan") (TyCon "Bool")))
(DFunDef false "cohScanDone" ((PCon "CohScan" (PCon "Some" PWild) (PCon "Some" PWild))) (EVar "True"))
(DFunDef false "cohScanDone" (PWild) (EVar "False"))
(DTypeSig false "cohSameIface" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "IfaceRef") (TyCon "Bool"))))
(DFunDef false "cohSameIface" ((PVar "a") (PVar "b")) (EApp (EApp (EApp (EApp (EVar "sameTyConHead") (EFieldAccess (EVar "a") "irName")) (EFieldAccess (EVar "a") "irOrigin")) (EFieldAccess (EVar "b") "irName")) (EFieldAccess (EVar "b") "irOrigin")))
(DTypeSig false "cohScanInner" (TyFun (TyCon "CohSweep") (TyFun (TyFun (TyCon "CohImpl") (TyFun (TyCon "CohImpl") (TyCon "Bool"))) (TyFun (TyCon "CohImpl") (TyFun (TyApp (TyCon "List") (TyCon "CohEntry")) (TyFun (TyTuple (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyCon "CohScan")) (TyTuple (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyCon "CohScan"))))))))
(DFunDef false "cohScanInner" ((PVar "sweep") (PVar "ranked") (PAs "e1" (PCon "CohImpl" (PVar "if1") (PVar "xs") (PVar "mid1") PWild)) (PVar "l0") (PTuple (PVar "twins0") (PVar "acc0"))) (ELetGroup ((lgb "go" (clause ((PList) (PVar "twins") (PVar "acc")) (ETuple (EVar "twins") (EVar "acc"))) (clause ((PCons (PVar "c") (PVar "rest")) (PVar "twins") (PVar "acc")) (EBlock (DoLet false false (PVar "e2") (EFieldAccess (EVar "c") "ceImpl")) (DoLet false false (PCon "CohImpl" (PVar "if2") (PVar "ys") (PVar "mid2") PWild) (EVar "e2")) (DoExpr (EIf (EApp (EVar "cohScanDone") (EVar "acc")) (ETuple (EVar "twins") (EVar "acc")) (EIf (EApp (EVar "not") (EBinOp "&&" (EApp (EApp (EVar "cohSameIface") (EVar "if1")) (EVar "if2")) (EApp (EApp (EVar "cohOverlap") (EVar "xs")) (EVar "ys")))) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "twins")) (EVar "acc")) (EIf (EApp (EApp (EVar "cohMutuallySubsumes") (EVar "xs")) (EVar "ys")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EIf (EBinOp "==" (EVar "mid1") (EVar "mid2")) (EApp (EApp (EApp (EVar "IdMap.insert") (EFieldAccess (EVar "c") "cePlace")) (ELit LUnit)) (EVar "twins")) (EVar "twins"))) (EApp (EApp (EApp (EApp (EVar "cohKeepHard") (EVar "sweep")) (EVar "e1")) (EVar "e2")) (EVar "acc"))) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "twins")) (EApp (EApp (EApp (EApp (EApp (EVar "cohClassify") (EVar "sweep")) (EVar "ranked")) (EVar "e1")) (EVar "e2")) (EVar "acc"))))))))))) (EApp (EApp (EApp (EVar "go") (EVar "l0")) (EVar "twins0")) (EVar "acc0"))))
(DTypeSig false "cohRanked" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplEnv") (TyFun (TyCon "CohImpl") (TyFun (TyCon "CohImpl") (TyCon "Bool"))))))
(DFunDef false "cohRanked" ((PVar "mctx") (PVar "env") (PCon "CohImpl" (PVar "iface") (PVar "xs") (PVar "mid1") PWild) (PCon "CohImpl" PWild (PVar "ys") (PVar "mid2") PWild)) (EMatch (EApp (EApp (EVar "cohCommonInstance") (EVar "xs")) (EVar "ys")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "common")) () (EBlock (DoLet false false (PVar "envs") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value")) (DoLet false false (PVar "reader") (EIf (EBinOp "||" (EBinOp "==" (EVar "mid1") (EVar "mid2")) (EApp (EApp (EApp (EVar "moduleReaches") (EFieldAccess (EVar "envs") "deReach")) (EVar "mid1")) (EVar "mid2"))) (EVar "mid1") (EVar "mid2"))) (DoLet false true (PVar "ranks") (ELam ((PVar "row")) (EBinOp "&&" (EApp (EApp (EVar "cohSameIface") (EVar "iface")) (EApp (EVar "ieRowIface") (EVar "row"))) (EMatch (EApp (EApp (EVar "cohImplOfRow") (EVar "mctx")) (EVar "row")) (arm (PCon "CohImpl" PWild (PVar "zs") PWild PWild) () (EApp (EApp (EVar "cohMutuallySubsumes") (EVar "common")) (EVar "zs"))))))) (DoExpr (EApp (EApp (EVar "any") (EVar "ranks")) (EApp (EVar "ieRowsAll") (EApp (EApp (EApp (EVar "ieScopedFor") (EVar "reader")) (EVar "envs")) (EVar "env")))))))))
(DTypeSig false "cohKeepHard" (TyFun (TyCon "CohSweep") (TyFun (TyCon "CohImpl") (TyFun (TyCon "CohImpl") (TyFun (TyCon "CohScan") (TyCon "CohScan"))))))
(DFunDef false "cohKeepHard" ((PVar "sweep") (PAs "e1" (PCon "CohImpl" PWild (PVar "xs") (PVar "mid1") PWild)) (PCon "CohImpl" PWild (PVar "ys") (PVar "mid2") PWild) (PAs "scan" (PCon "CohScan" (PVar "hard") (PVar "soft")))) (EIf (EBinOp "||" (EApp (EVar "isSome") (EVar "hard")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "cohHardInScope") (EVar "sweep")) (EVar "mid1")) (EVar "mid2")))) (EVar "scan") (EIf (EVar "otherwise") (EApp (EApp (EVar "CohScan") (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "cohHardMsg") (EVar "e1")) (EVar "xs")) (EVar "ys")) (EVar "mid1")) (EVar "mid2")) (EApp (EVar "cohImplLoc") (EVar "e1"))))) (EVar "soft")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "cohClassify" (TyFun (TyCon "CohSweep") (TyFun (TyFun (TyCon "CohImpl") (TyFun (TyCon "CohImpl") (TyCon "Bool"))) (TyFun (TyCon "CohImpl") (TyFun (TyCon "CohImpl") (TyFun (TyCon "CohScan") (TyCon "CohScan")))))))
(DFunDef false "cohClassify" ((PVar "sweep") (PVar "ranked") (PAs "e1" (PCon "CohImpl" PWild (PVar "xs") (PVar "mid1") PWild)) (PAs "e2" (PCon "CohImpl" PWild (PVar "ys") (PVar "mid2") PWild)) (PCon "CohScan" (PVar "hard") (PVar "soft"))) (EIf (EApp (EApp (EVar "cohStrictlyMoreSpecific") (EVar "xs")) (EVar "ys")) (EApp (EApp (EVar "CohScan") (EVar "hard")) (EVar "soft")) (EIf (EApp (EApp (EVar "cohStrictlyMoreSpecific") (EVar "ys")) (EVar "xs")) (EApp (EApp (EVar "CohScan") (EVar "hard")) (EVar "soft")) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "cohSoftInScope") (EVar "sweep")) (EVar "mid1")) (EVar "mid2"))) (EApp (EApp (EVar "CohScan") (EVar "hard")) (EVar "soft")) (EIf (EApp (EApp (EApp (EVar "cohUnrelated") (EVar "sweep")) (EVar "mid1")) (EVar "mid2")) (EApp (EApp (EVar "CohScan") (EApp (EApp (EVar "cohKeepFirst") (EVar "hard")) (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "cohUnrelatedMsg") (EApp (EVar "cohImplIfaceName") (EVar "e1"))) (EVar "xs")) (EVar "ys")) (EVar "mid1")) (EVar "mid2")) (EApp (EVar "cohImplLoc") (EVar "e1")))))) (EVar "soft")) (EIf (EApp (EApp (EVar "ranked") (EVar "e1")) (EVar "e2")) (EApp (EApp (EVar "CohScan") (EVar "hard")) (EVar "soft")) (EIf (EVar "otherwise") (EApp (EApp (EVar "CohScan") (EVar "hard")) (EApp (EApp (EVar "cohKeepFirst") (EVar "soft")) (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "cohIncomparableMsg") (EApp (EVar "cohImplIfaceName") (EVar "e1"))) (EVar "xs")) (EVar "ys")) (EVar "mid1")) (EVar "mid2")) (EApp (EVar "cohImplLoc") (EVar "e1")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))
(DTypeSig false "cohSoftInScope" (TyFun (TyCon "CohSweep") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "cohSoftInScope" ((PCon "CohSweepOwn") PWild PWild) (EVar "True"))
(DFunDef false "cohSoftInScope" ((PCon "CohSweepGlobal" PWild) (PVar "mid1") (PVar "mid2")) (EApp (EApp (EVar "cohIsCrossModule") (EVar "mid1")) (EVar "mid2")))
(DTypeSig false "cohUnrelated" (TyFun (TyCon "CohSweep") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "cohUnrelated" ((PCon "CohSweepOwn") PWild PWild) (EVar "False"))
(DFunDef false "cohUnrelated" ((PCon "CohSweepGlobal" (PVar "reach")) (PVar "mid1") (PVar "mid2")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "cohIsCrossModule") (EVar "mid1")) (EVar "mid2")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "moduleReaches") (EVar "reach")) (EVar "mid1")) (EVar "mid2")))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "moduleReaches") (EVar "reach")) (EVar "mid2")) (EVar "mid1")))))
(DTypeSig false "cohHardInScope" (TyFun (TyCon "CohSweep") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "cohHardInScope" ((PVar "sweep") (PVar "mid1") (PVar "mid2")) (EApp (EApp (EApp (EVar "cohSoftInScope") (EVar "sweep")) (EVar "mid1")) (EVar "mid2")))
(DTypeSig false "cohMutuallySubsumes" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "cohMutuallySubsumes" ((PVar "xs") (PVar "ys")) (EBinOp "&&" (EApp (EApp (EVar "cohSubsumes") (EVar "xs")) (EVar "ys")) (EApp (EApp (EVar "cohSubsumes") (EVar "ys")) (EVar "xs"))))
(DTypeSig false "cohKeepFirst" (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "cohKeepFirst" ((PCon "Some" (PVar "x")) PWild) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "cohKeepFirst" ((PCon "None") (PVar "y")) (EVar "y"))
(DTypeSig false "cohHardMsg" (TyFun (TyCon "CohImpl") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))))
(DFunDef false "cohHardMsg" ((PVar "e1") (PVar "xs") (PVar "ys") (PVar "mid1") (PVar "mid2")) (EIf (EApp (EApp (EVar "cohPairsPrelude") (EVar "mid1")) (EVar "mid2")) (EApp (EApp (EApp (EVar "cohPreludeOverlapMsg") (EApp (EVar "cohImplIfaceName") (EVar "e1"))) (EVar "xs")) (EVar "ys")) (EIf (EApp (EApp (EVar "cohIsCrossModule") (EVar "mid1")) (EVar "mid2")) (EApp (EApp (EApp (EVar "cohCrossModuleMsg") (EApp (EVar "cohImplIfaceName") (EVar "e1"))) (EVar "mid1")) (EVar "mid2")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "cohOverlapMsg") (EApp (EVar "cohImplIfaceName") (EVar "e1"))) (EVar "xs")) (EVar "ys")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "cohPairsPrelude" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "cohPairsPrelude" ((PVar "mid1") (PVar "mid2")) (EBinOp "||" (EBinOp "==" (EVar "mid1") (EVar "preludeModuleId")) (EBinOp "==" (EVar "mid2") (EVar "preludeModuleId"))))
(DTypeSig false "cohIsCrossModule" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "cohIsCrossModule" ((PVar "mid1") (PVar "mid2")) (EBinOp "/=" (EVar "mid1") (EVar "mid2")))
(DTypeSig false "cohIncomparableMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))))
(DFunDef false "cohIncomparableMsg" ((PVar "iface") (PVar "xs") (PVar "ys") (PVar "mid1") (PVar "mid2")) (EMatch (EApp (EApp (EVar "cohPpPair") (EVar "xs")) (EVar "ys")) (arm (PTuple (PVar "s1") (PVar "s2")) () (EIf (EApp (EApp (EVar "cohPairsPrelude") (EVar "mid1")) (EVar "mid2")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Warning: overlapping impls of ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString ": neither "))) (EApp (EVar "$core.display") (EVar "s1"))) (ELit (LString " nor the prelude's "))) (EApp (EVar "$core.display") (EVar "s2"))) (ELit (LString " is more specific than the other, so a goal matching both has no impl to pick"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Warning: overlapping impls of ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "cohWhereSuffix") (EVar "mid1")) (EVar "mid2")))) (ELit (LString ": neither "))) (EApp (EVar "$core.display") (EVar "s1"))) (ELit (LString " nor "))) (EApp (EVar "$core.display") (EVar "s2"))) (ELit (LString " is more specific than the other, so a goal matching both has no impl to pick")))))))
(DTypeSig false "cohWhereSuffix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "cohWhereSuffix" ((PVar "mid1") (PVar "mid2")) (EIf (EApp (EApp (EVar "cohIsCrossModule") (EVar "mid1")) (EVar "mid2")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " (defined in `")) (EApp (EVar "$core.display") (EVar "mid2"))) (ELit (LString "` and `"))) (EApp (EVar "$core.display") (EVar "mid1"))) (ELit (LString "`)"))) (EIf (EVar "otherwise") (ELit (LString "")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "cohImplIface" (TyFun (TyCon "CohImpl") (TyCon "IfaceRef")))
(DFunDef false "cohImplIface" ((PCon "CohImpl" (PVar "i") PWild PWild PWild)) (EVar "i"))
(DTypeSig false "cohImplIfaceName" (TyFun (TyCon "CohImpl") (TyCon "String")))
(DFunDef false "cohImplIfaceName" ((PVar "e")) (EFieldAccess (EApp (EVar "cohImplIface") (EVar "e")) "irName"))
(DTypeSig false "cohImplLoc" (TyFun (TyCon "CohImpl") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "cohImplLoc" ((PCon "CohImpl" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DTypeSig false "pushCoherenceWarning" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "pushCoherenceWarning" ((PVar "mctx") (PVar "loc") (PVar "msg")) (EBlock (DoLet false false (PVar "warning") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "WIncomparableImpls")) (ELit (LInt 2))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EVar "msg")) (EApp (EVar "Some") (EVar "cohIncomparableHelp"))) (EVar "None")) (EVar "TcAlone"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchWarnings")) (EBinOp "::" (EVar "warning") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchWarnings") "value"))))))
(DTypeSig true "checkCoherence" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplEnv") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "checkCoherence" ((PVar "mctx") (PVar "env") (PVar "cur")) (ELetGroup ((lgb "own" (clause () (EApp (EApp (EVar "cohRowsOwnedBy") (EVar "cur")) (EVar "env")))) (lgb "ifaces" (clause () (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EFieldAccess (EApp (EVar "ieRowIface") (EVar "r")) "irName"))) (EVar "own"))) (EVar "omEmpty")))) (lgb "sharesIface" (clause ((PVar "r")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EApp (EVar "ieRowIface") (EVar "r")) "irName")) (EVar "ifaces"))))) (EMatch (EApp (EApp (EApp (EApp (EVar "cohScan") (EVar "CohSweepOwn")) (EApp (EApp (EVar "cohRanked") (EVar "mctx")) (EVar "env"))) (EApp (EVar "reverse") (EApp (EApp (EVar "map") (EApp (EVar "cohImplOfRow") (EVar "mctx"))) (EVar "own")))) (EApp (EApp (EVar "map") (EApp (EVar "cohImplOfRow") (EVar "mctx"))) (EApp (EApp (EVar "filterList") (EVar "sharesIface")) (EApp (EVar "cohPreludeRows") (EVar "env"))))) (arm (PCon "CohScan" (PVar "hard") (PVar "soft")) () (EBlock (DoExpr (EApp (EApp (EVar "cohPushHard") (EVar "mctx")) (EVar "hard"))) (DoExpr (EApp (EApp (EVar "cohPushSoft") (EVar "mctx")) (EVar "soft"))))))))
(DTypeSig false "cohPushHard" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyCon "Unit"))))
(DFunDef false "cohPushHard" ((PVar "_mctx") (PCon "None")) (ELit LUnit))
(DFunDef false "cohPushHard" ((PVar "mctx") (PCon "Some" (PTuple (PVar "msg") (PVar "loc")))) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TConflictingImpl")) (EVar "loc")) (EVar "msg")))
(DTypeSig false "cohPushSoft" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyCon "Unit"))))
(DFunDef false "cohPushSoft" ((PVar "_mctx") (PCon "None")) (ELit LUnit))
(DFunDef false "cohPushSoft" ((PVar "mctx") (PCon "Some" (PTuple (PVar "msg") (PVar "loc")))) (EApp (EApp (EApp (EVar "pushCoherenceWarning") (EVar "mctx")) (EVar "loc")) (EVar "msg")))
(DTypeSig true "checkSuperImpls" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ClassEnv") (TyFun (TyCon "ImplEnv") (TyFun (TyCon "Int") (TyCon "Unit")))))))
(DFunDef false "checkSuperImpls" ((PVar "mctx") (PVar "userDecls") (PVar "ce") (PVar "ie") (PVar "cur")) (EApp (EApp (EVar "each") (EApp (EApp (EApp (EApp (EApp (EVar "checkImplSuperContexts") (EVar "mctx")) (EApp (EVar "typeDeclLocs") (EVar "userDecls"))) (EVar "ce")) (EVar "cur")) (EVar "ie"))) (EVar "userDecls")))
(DTypeSig false "checkImplSuperContexts" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Loc")) (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "ImplEnv") (TyFun (TyCon "Decl") (TyCon "Unit"))))))))
(DFunDef false "checkImplSuperContexts" ((PVar "mctx") (PVar "declLocs") (PVar "ce") (PVar "cur") (PVar "ie") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkImplSuperContexts") (EVar "mctx")) (EVar "declLocs")) (EVar "ce")) (EVar "cur")) (EVar "ie")) (EVar "d")))
(DFunDef false "checkImplSuperContexts" ((PVar "mctx") (PVar "declLocs") (PVar "ce") (PVar "cur") (PVar "ie") (PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "reqs" None) (rf "implOrigin" (PVar "o")) (rf "implSource" None)) true)) (EBlock (DoLet false false (PTuple (PVar "derived") (PVar "loc")) (EMatch (EVar "implSource") (arm (PCon "WrittenImpl" (PVar "at")) () (ETuple (EVar "False") (EVar "at"))) (arm (PCon "DerivedImpl" PWild) () (ETuple (EVar "True") (EApp (EApp (EVar "derivedImplDeclLoc") (EVar "declLocs")) (EVar "tys")))))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "ceLookupAt") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EVar "o")) (EVar "iface")))) (EVar "cur")) (EVar "ce")) (arm (PCon "Some" (PVar "r")) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "listLen") (EApp (EVar "ceRowTyparams") (EVar "r"))) (EApp (EVar "listLen") (EVar "tys"))) (EApp (EVar "isNonEmptyL") (EApp (EVar "ceRowSupers") (EVar "r")))) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "implHeadRefused") (EVar "mctx")) (EVar "ce")) (EVar "cur")) (ERecordCreate "IfaceRef" ((fa "irName" (EVar "iface")) (fa "irOrigin" (EVar "o"))))) (EVar "implSource")) (EVar "tys")))))) (EBlock (DoLet false false (PTuple (PVar "implTvMap") (PVar "headSig") (PVar "headMonos")) (EApp (EApp (EVar "implHeadMonos") (EVar "mctx")) (EVar "tys"))) (DoLet false false (PVar "roots") (EApp (EVar "implHeadTypeVarRoots") (EVar "implTvMap"))) (DoLet false false (PVar "headIds") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EVar "intToString") (EApp (EVar "snd") (EVar "p"))))) (EVar "roots"))) (EVar "omEmpty"))) (DoLet false false (PVar "declared") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "requirePredicateSlot") (EVar "mctx")) (EVar "headSig")) (EVar "implTvMap"))) (EVar "reqs"))) (DoLet false false (PVar "givens") (EBinOp "++" (EVar "declared") (EApp (EApp (EVar "flatMap") (ELam ((PVar "s")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "predicateSlotKnownSupers") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "s"))))) (EVar "declared")))) (DoLet false false (PVar "subject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "impl ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString " "))) (EApp (EApp (EVar "map") (EVar "ppTyAtom")) (EVar "tys"))))) (ELit (LString "")))) (DoLet false false (PVar "check") (ERecordCreate "SuperCheck" ((fa "scSubject" (EVar "subject")) (fa "scRoots" (EVar "roots")) (fa "scHeadIds" (EVar "headIds")) (fa "scGivens" (EVar "givens")) (fa "scLoc" (EVar "loc")) (fa "scDerived" (EVar "derived"))))) (DoLet false false (PVar "argsOf") (ELam ((PVar "sup")) (EApp (EApp (EVar "mapAll") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "lookupPos") (EVar "p")) (EApp (EVar "ceRowTyparams") (EVar "r"))) (EVar "headMonos")))) (EApp (EVar "superParamsOf") (EVar "sup"))))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "sup")) (EMatch (EApp (EVar "argsOf") (EVar "sup")) (arm (PCon "Some" (PVar "supArgs")) () (EBlock (DoLet false false (PVar "supRef") (EApp (EVar "superIfaceRef") (EVar "sup"))) (DoLet false false (PVar "covered") (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "superRowExists") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "headIds")) (EApp (EVar "ieRowsAll") (EVar "ie"))) (EVar "supRef")) (EVar "supArgs")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "checkSuperInstanceContext") (EVar "mctx")) (EVar "check")) (EVar "supRef")) (EVar "supArgs")) (EVar "covered"))))) (arm (PCon "None") () (ELit LUnit))))) (ELit LUnit)) (EApp (EVar "ceRowSupers") (EVar "r")))))) (arm PWild () (ELit LUnit))))))
(DFunDef false "checkImplSuperContexts" ((PVar "_mctx") PWild PWild PWild PWild PWild) (ELit LUnit))
(DTypeSig false "implHeadRefused" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "ImplSource") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Bool"))))))))
(DFunDef false "implHeadRefused" ((PVar "mctx") (PVar "ce") (PVar "cur") (PVar "iface") (PVar "source") (PVar "tys")) (EBlock (DoLet false false (PVar "site") (EApp (EVar "implIfaceLoc") (EVar "source"))) (DoLet false true (PVar "judged") (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EVar "refuseImplHeadRows") (EVar "mctx")) (EVar "site")) (EVar "tys"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkImplHeadKinds") (EVar "mctx")) (EApp (EVar "kindScopeOf") (EVar "mctx"))) (EVar "ce")) (EVar "cur")) (EVar "iface")) (EVar "site")) (EVar "tys")) (EListLit)))))) (DoExpr (EBinOp "||" (EApp (EVar "fst") (EApp (EApp (EVar "erredDuring") (EVar "mctx")) (ELam (PWild) (EApp (EApp (EVar "implHeadMonos") (EVar "mctx")) (EVar "tys"))))) (EBinOp "&&" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsSticky") "value") (EApp (EVar "fst") (EApp (EApp (EVar "erredDuring") (EVar "mctx")) (EVar "judged"))))))))
(DTypeSig false "derivedImplDeclLoc" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "derivedImplDeclLoc" ((PVar "declLocs") (PVar "tys")) (EMatch (EApp (EApp (EVar "flatMap") (EVar "tyConNamesInTy")) (EVar "tys")) (arm (PList (PVar "n")) () (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "declLocs"))) (arm PWild () (EVar "None"))))
(DTypeSig false "typeDeclLocs" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "Loc"))))
(DFunDef false "typeDeclLocs" ((PVar "decls")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EVar "flatMap") (EVar "declNameLocs")) (EVar "decls")))) (EVar "omEmpty")))
(DTypeSig false "declNameLocs" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))))
(DFunDef false "declNameLocs" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declNameLocs") (EVar "d")))
(DFunDef false "declNameLocs" ((PRec "DData" ((rf "dataName" None) (rf "dataNameLoc" (PCon "Some" (PVar "l")))) true)) (EListLit (ETuple (EVar "dataName") (EVar "l"))))
(DFunDef false "declNameLocs" ((PRec "DNewtype" ((rf "newtypeName" None) (rf "newtypeNameLoc" (PCon "Some" (PVar "l")))) true)) (EListLit (ETuple (EVar "newtypeName") (EVar "l"))))
(DFunDef false "declNameLocs" (PWild) (EListLit))
(DData Private "SuperCheck" () ((variant "SuperCheck" (ConNamed (field "scSubject" (TyCon "String")) (field "scRoots" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))) (field "scHeadIds" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "scGivens" (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (field "scLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "scDerived" (TyCon "Bool"))))) ())
(DTypeSig false "checkSuperInstanceContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SuperCheck") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyFun (TyCon "Unit") (TyCon "Bool")) (TyCon "Unit")))))))
(DFunDef false "checkSuperInstanceContext" ((PVar "mctx") (PVar "sc") (PVar "sup") (PVar "supArgs") (PVar "covered")) (ELetGroup ((lgb "site" (clause () (ERecordUpdate (EApp (EVar "siteFor") (EVar "mctx")) ((fa "sxSite" (EFieldAccess (EVar "sc") "scLoc")))))) (lgb "superContextLeaves" (clause ((PVar "walk") (PVar "iface") (PVar "args")) (EIf (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "givenAnswers") (EVar "iface")) (EVar "args"))) (EFieldAccess (EVar "sc") "scGivens")) (EListLit) (EIf (EApp (EVar "not") (EApp (EVar "anyConcreteHead") (EVar "args"))) (EListLit (ETuple (EVar "iface") (EVar "args"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EVar "mctx")) (EFieldAccess (EVar "sc") "scLoc")) (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EVar "iface")) (EVar "args"))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "next")) () (EApp (EApp (EApp (EApp (EApp (EVar "solvedOnWalk") (EVar "mctx")) (EVar "next")) (EVar "iface")) (EVar "args")) (ELam (PWild) (EMatch (EApp (EApp (EApp (EApp (EVar "declaredHeadInstance") (EVar "site")) (EFieldAccess (EVar "sc") "scHeadIds")) (EVar "iface")) (EVar "args")) (arm (POr (PCon "DeclaredHeadDiffers") (PCon "DeclaredNoMatch")) () (EListLit (ETuple (EVar "iface") (EVar "args")))) (arm (PCon "DeclaredContext" (PVar "ctx")) () (EApp (EApp (EVar "flatMap") (ELam ((PVar "g")) (EApp (EApp (EApp (EVar "superContextLeaves") (EVar "next")) (EApp (EVar "fst") (EVar "g"))) (EApp (EVar "snd") (EVar "g"))))) (EVar "ctx")))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EIf (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "givenAnswers") (EVar "sup")) (EVar "supArgs"))) (EFieldAccess (EVar "sc") "scGivens")) (ELit LUnit) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EApp (EVar "declaredHeadInstance") (EVar "site")) (EFieldAccess (EVar "sc") "scHeadIds")) (EVar "sup")) (EVar "supArgs")) (arm (PCon "DeclaredHeadDiffers") () (EApp (EApp (EApp (EApp (EVar "reportMissingSuperImpl") (EVar "mctx")) (EVar "sc")) (EVar "sup")) (EVar "supArgs"))) (arm (PCon "DeclaredNoMatch") () (EIf (EApp (EVar "not") (EApp (EVar "covered") (ELit LUnit))) (EApp (EApp (EApp (EApp (EVar "reportMissingSuperImpl") (EVar "mctx")) (EVar "sc")) (EVar "sup")) (EVar "supArgs")) (ELit LUnit))) (arm (PCon "DeclaredContext" (PVar "ctx")) () (EBlock (DoLet false false (PVar "walk") (EApp (EVar "reqWalkStart") (EFieldAccess (EVar "mctx") "mcGraph"))) (DoLet false false (PVar "leaves") (EApp (EApp (EVar "flatMap") (ELam ((PVar "g")) (EApp (EApp (EApp (EVar "superContextLeaves") (EVar "walk")) (EApp (EVar "fst") (EVar "g"))) (EApp (EVar "snd") (EVar "g"))))) (EVar "ctx"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "leaf")) (EApp (EApp (EApp (EApp (EApp (EVar "reportSuperContextLeaf") (EVar "mctx")) (EVar "sc")) (EVar "sup")) (EVar "supArgs")) (EVar "leaf")))) (ELit LUnit)) (EVar "leaves")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "superRowExists" (TyFun (TyCon "SiteCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))))
(DFunDef false "superRowExists" ((PVar "site") (PVar "headIds") (PVar "rows") (PVar "sup") (PVar "supArgs")) (EApp (EApp (EVar "anyList") (ELam ((PVar "row")) (EBinOp "&&" (EApp (EApp (EVar "sameIfaceDecl") (EApp (EVar "ieRowIface") (EVar "row"))) (EVar "sup")) (EApp (EApp (EApp (EApp (EVar "declaredRowHolds") (EVar "site")) (EVar "headIds")) (EVar "supArgs")) (EVar "row"))))) (EVar "rows")))
(DTypeSig false "superNamed" (TyFun (TyCon "SuperCheck") (TyApp (TyCon "Ref") (TyCon "TypeNames"))))
(DFunDef false "superNamed" ((PVar "sc")) (EApp (EVar "Ref") (EApp (EVar "typeNamesOf") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (ETuple (EApp (EVar "snd") (EVar "p")) (EApp (EVar "fst") (EVar "p"))))) (EFieldAccess (EVar "sc") "scRoots")))))
(DTypeSig false "reportMissingSuperImpl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SuperCheck") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))))
(DFunDef false "reportMissingSuperImpl" ((PVar "mctx") (PVar "sc") (PVar "sup") (PVar "supArgs")) (EBlock (DoLet false false (PVar "subject") (EFieldAccess (EVar "sc") "scSubject")) (DoLet false false (PVar "derived") (EFieldAccess (EVar "sc") "scDerived")) (DoLet false false (PVar "named") (EApp (EVar "superNamed") (EVar "sc"))) (DoLet false false (PVar "written") (EApp (EApp (EVar "writtenIfaceHere") (EVar "mctx")) (EVar "sup"))) (DoLet false false (PVar "goal") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "written") "wiName"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString " "))) (EApp (EApp (EApp (EApp (EVar "ppEach") (EVar "named")) (EApp (EVar "Ref") (ELit (LInt 0)))) (ELit (LInt 3))) (EVar "supArgs"))))) (ELit (LString "")))) (DoLet false false (PVar "missing") (EBinOp "++" (EBinOp "++" (ELit (LString "requires the superinterface `")) (EApp (EVar "$core.display") (EVar "goal"))) (ELit (LString "`, which no impl covers")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "pushNamingIface") (EVar "mctx")) (EVar "TMissingSuperImpl")) (EFieldAccess (EVar "sc") "scLoc")) (EVar "written")) (EIf (EApp (EVar "not") (EVar "derived")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString "` "))) (EApp (EVar "$core.display") (EVar "missing"))) (ELit (LString "; add an `impl "))) (EApp (EVar "$core.display") (EVar "goal"))) (ELit (LString "` covering it, or add `requires "))) (EApp (EVar "$core.display") (EVar "goal"))) (ELit (LString "` to the impl"))) (EIf (EApp (EVar "derivableIface") (EFieldAccess (EVar "sup") "irName")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString "` (derived) "))) (EApp (EVar "$core.display") (EVar "missing"))) (ELit (LString "; add `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "sup") "irName"))) (ELit (LString "` to the type's `deriving` clause, or add an `impl "))) (EApp (EVar "$core.display") (EVar "goal"))) (ELit (LString "`"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString "` (derived) "))) (EApp (EVar "$core.display") (EVar "missing"))) (ELit (LString "; add an `impl "))) (EApp (EVar "$core.display") (EVar "goal"))) (ELit (LString "`")))))))))
(DTypeSig false "reportSuperContextLeaf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SuperCheck") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "Unit")))))))
(DFunDef false "reportSuperContextLeaf" ((PVar "mctx") (PVar "sc") (PVar "sup") (PVar "supArgs") (PTuple (PVar "iface") (PVar "args"))) (EBlock (DoLet false false (PVar "subject") (EFieldAccess (EVar "sc") "scSubject")) (DoLet false false (PVar "derived") (EFieldAccess (EVar "sc") "scDerived")) (DoLet false false (PVar "loc") (EFieldAccess (EVar "sc") "scLoc")) (DoLet false false (PVar "ids") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (DoLet false false (PVar "named") (EApp (EVar "superNamed") (EVar "sc"))) (DoLet false false (PVar "argsText") (EApp (EApp (EVar "join") (ELit (LString " "))) (EApp (EApp (EApp (EApp (EVar "ppEach") (EVar "named")) (EApp (EVar "Ref") (ELit (LInt 0)))) (ELit (LInt 3))) (EVar "args")))) (DoLet false false (PVar "superGoal") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "qualifiedIfaceLabel") (EVar "sup")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString " "))) (EApp (EApp (EApp (EApp (EVar "ppEach") (EVar "named")) (EApp (EVar "Ref") (ELit (LInt 0)))) (ELit (LInt 3))) (EVar "supArgs"))))) (ELit (LString "")))) (DoLet false false (PVar "pred") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "qualifiedIfaceLabel") (EVar "iface")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "argsText"))) (ELit (LString "")))) (DoLet false false (PVar "written") (EApp (EApp (EVar "writtenIfaceHere") (EVar "mctx")) (EVar "iface"))) (DoLet false false (PVar "predBare") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "written") "wiName"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "argsText"))) (ELit (LString "")))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "ids")) (EApp (EApp (EApp (EApp (EApp (EVar "pushNamingIface") (EVar "mctx")) (EVar "TNoImpl")) (EVar "loc")) (EVar "written")) (EApp (EApp (EApp (EApp (EApp (EVar "superContextNoImplMsg") (EVar "subject")) (EVar "derived")) (EVar "superGoal")) (EVar "pred")) (EVar "predBare"))) (EIf (EApp (EApp (EVar "allList") (ELam ((PVar "i")) (EApp (EApp (EVar "containsI") (EVar "i")) (EApp (EApp (EVar "map") (EVar "snd")) (EFieldAccess (EVar "sc") "scRoots"))))) (EVar "ids")) (EApp (EApp (EApp (EApp (EApp (EVar "pushNamingIface") (EVar "mctx")) (EVar "TImplMissingRequires")) (EVar "loc")) (EVar "written")) (EApp (EApp (EApp (EApp (EApp (EVar "superContextUndeclaredMsg") (EVar "subject")) (EVar "derived")) (EVar "superGoal")) (EVar "pred")) (EVar "predBare"))) (ELit LUnit))))))
(DTypeSig false "pushIncompleteImpl" (TyFun (TyCon "ModuleCtx") (TyFun (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "pushIncompleteImpl" ((PVar "mctx") (PTuple (PVar "loc") (PVar "msg"))) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TIncompleteImpl")) (EVar "loc")) (EVar "msg")))
(DTypeSig true "checkImplCompletenessMap" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))))
(DFunDef false "checkImplCompletenessMap" ((PVar "mctx") (PVar "ce") (PVar "cur") (PVar "iterDecls")) (EApp (EApp (EVar "each") (EApp (EVar "pushIncompleteImpl") (EVar "mctx"))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "implCompletenessMsgsOfMap") (EVar "ce")) (EVar "cur"))) (EVar "iterDecls"))))
(DTypeSig false "implCompletenessMsgsOfMap" (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String")))))))
(DFunDef false "implCompletenessMsgsOfMap" ((PVar "ce") (PVar "cur") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "methods" None) (rf "implOrigin" (PVar "o")) (rf "implSource" None)) true)) (EMatch (EApp (EApp (EApp (EVar "ceRequiredAt") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EVar "o")) (EVar "iface")))) (EVar "cur")) (EVar "ce")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "required")) () (EBlock (DoLet false false (PVar "defined") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "implMethodName")) (EVar "methods"))) (EVar "omEmpty"))) (DoExpr (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "m")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "defined"))))) (EVar "required")) (arm (PList) () (EListLit)) (arm (PVar "missing") () (EListLit (ETuple (EApp (EVar "implIfaceLoc") (EVar "implSource")) (EApp (EApp (EApp (EVar "missingImplMethodMsg") (EVar "iface")) (EVar "tys")) (EVar "missing"))))))))))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig true "checkPhantomMethods" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "checkPhantomMethods" ((PVar "mctx") (PVar "ce") (PVar "cur")) (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "loc") (PVar "msg"))) (EApp (EApp (EApp (EVar "pushTypeError") (EApp (EApp (EVar "mctxAtIfSome") (EVar "loc")) (EVar "mctx"))) (EVar "TPhantomMethod")) (EVar "msg")))) (EApp (EApp (EVar "flatMap") (EVar "phantomMethodMsgs")) (EApp (EApp (EVar "ceRowsOwnedBy") (EVar "cur")) (EVar "ce")))))
(DTypeSig false "phantomMethodMsgs" (TyFun (TyCon "CeRow") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String")))))
(DFunDef false "phantomMethodMsgs" ((PVar "r")) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EApp (EApp (EVar "orElseLoc") (EApp (EVar "fst") (EVar "m"))) (EApp (EVar "ceRowLoc") (EVar "r"))) (EApp (EVar "snd") (EVar "m"))))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "phantomMethodMsg") (EApp (EVar "ceRowIfaceName") (EVar "r"))) (EApp (EVar "ceRowTyparams") (EVar "r")))) (EApp (EVar "ceRowMethods") (EVar "r")))))
(DTypeSig false "phantomMethodMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String")))))))
(DFunDef false "phantomMethodMsg" ((PVar "ifaceName") (PVar "typarams") (PTuple (PVar "mname") (PVar "mty") PWild)) (EIf (EApp (EVar "isEmptyL") (EVar "typarams")) (EListLit) (EIf (EApp (EApp (EVar "anyMember") (EApp (EVar "tyVarNames") (EVar "mty"))) (EVar "typarams")) (EListLit) (EBlock (DoLet false false (PVar "noun") (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "typarams")) (ELit (LInt 1))) (ELit (LString "parameter")) (ELit (LString "parameters")))) (DoExpr (EListLit (ETuple (EApp (EVar "firstTyLoc") (EVar "mty")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "method `")) (EApp (EVar "$core.display") (EVar "mname"))) (ELit (LString "` of interface `"))) (EApp (EVar "$core.display") (EVar "ifaceName"))) (ELit (LString "` does not mention the interface "))) (EApp (EVar "$core.display") (EVar "noun"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "backticked")) (EVar "typarams"))))) (ELit (LString ", so it cannot be dispatched"))))))))))
(DTypeSig false "globalCoherenceConflict" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyCon "ImplEnv") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "globalCoherenceConflict" ((PVar "mctx") (PVar "reach") (PVar "env")) (EMatch (EApp (EApp (EApp (EApp (EVar "cohScan") (EApp (EVar "CohSweepGlobal") (EVar "reach"))) (EApp (EApp (EVar "cohRanked") (EVar "mctx")) (EVar "env"))) (EApp (EVar "reverse") (EApp (EApp (EVar "map") (EApp (EVar "cohImplOfRow") (EVar "mctx"))) (EApp (EVar "cohRowsOf") (EVar "env"))))) (EListLit)) (arm (PCon "CohScan" (PVar "hard") (PVar "soft")) () (ETuple (EApp (EApp (EVar "map") (EVar "fst")) (EVar "hard")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "soft"))))))
(DTypeSig true "graphCoherenceConflict" (TyFun (TyCon "ModuleCtx") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "graphCoherenceConflict" ((PVar "mctx")) (EBlock (DoLet false false (PVar "envs") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value")) (DoExpr (EApp (EApp (EApp (EVar "globalCoherenceConflict") (EVar "mctx")) (EFieldAccess (EVar "envs") "deReach")) (EFieldAccess (EVar "envs") "deImpls")))))
(DTypeSig false "implHeadGround" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "implHeadGround" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "implHeadGround") (EVar "d")))
(DFunDef false "implHeadGround" ((PRec "DImpl" ((rf "tys" None)) true)) (EApp (EVar "isEmptyL") (EApp (EApp (EVar "flatMap") (EVar "tyVarNames")) (EVar "tys"))))
(DFunDef false "implHeadGround" (PWild) (EVar "False"))
(DTypeSig false "implHeadParametric" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "implHeadParametric" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "implHeadParametric") (EVar "d")))
(DFunDef false "implHeadParametric" ((PRec "DImpl" ((rf "tys" None)) true)) (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "flatMap") (EVar "tyVarNames")) (EVar "tys"))))
(DFunDef false "implHeadParametric" (PWild) (EVar "False"))
(DTypeSig true "inferDefaultBodies" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "inferDefaultBodies" ((PVar "_env") (PList)) (ELit LUnit))
(DFunDef false "inferDefaultBodies" ((PVar "env") (PCons (PVar "d") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "inferOneIfaceDefaults") (EVar "env")) (EVar "d"))) (DoExpr (EApp (EApp (EVar "inferDefaultBodies") (EVar "env")) (EVar "rest")))))
(DTypeSig false "inferOneIfaceDefaults" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Decl") (TyCon "Unit"))))
(DFunDef false "inferOneIfaceDefaults" ((PVar "env") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "inferOneIfaceDefaults") (EVar "env")) (EVar "d")))
(DFunDef false "inferOneIfaceDefaults" ((PVar "env") (PRec "DInterface" ((rf "name" None) (rf "typarams" None) (rf "typaramKinds" None) (rf "methods" None) (rf "ifaceOrigin" None)) true)) (EBlock (DoLet false false (PVar "dscope") (EApp (EApp (EApp (EVar "declGradedScope") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "typarams")) (EVar "typaramKinds"))) (DoLet false false (PVar "ifaceSchemes") (EApp (EApp (EApp (EVar "methodSchemesPure") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "dscope")) (EVar "methods"))) (DoLet false false (PVar "iface") (ERecordCreate "IfaceRef" ((fa "irName" (EVar "name")) (fa "irOrigin" (EVar "ifaceOrigin"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "inferDefaultMethods") (EApp (EApp (EVar "extendVars") (EVar "env")) (EVar "ifaceSchemes"))) (EVar "iface")) (EVar "dscope")) (EVar "typarams")) (EVar "methods")))))
(DFunDef false "inferOneIfaceDefaults" ((PVar "_env") PWild) (ELit LUnit))
(DTypeSig false "inferDefaultMethods" (TyFun (TyCon "TcEnv") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyCon "Unit")))))))
(DFunDef false "inferDefaultMethods" ((PVar "env") (PVar "iface") (PVar "dscope") (PVar "typarams") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "m") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "inferDefaultMethod") (EVar "env")) (EVar "iface")) (EVar "dscope")) (EVar "typarams")) (EVar "m"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "inferDefaultMethod" (TyFun (TyCon "TcEnv") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "IfaceMethod") (TyCon "Unit")))))))
(DFunDef false "inferDefaultMethod" ((PVar "env") (PVar "iface") (PVar "dscope") (PVar "typarams") (PCon "IfaceMethod" (PVar "mname") (PVar "mty") (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "inferDefaultClauses") (EVar "env")) (EVar "iface")) (ETuple (EVar "typarams") (EVar "mty") (EVar "dscope"))) (EVar "mname")) (EVar "clauses")))
(DFunDef false "inferDefaultMethod" ((PVar "_env") PWild PWild PWild PWild) (ELit LUnit))
(DTypeSig false "inferDefaultClauses" (TyFun (TyCon "TcEnv") (TyFun (TyCon "IfaceRef") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyCon "Unit")))))))
(DFunDef false "inferDefaultClauses" ((PVar "env") (PVar "iface") (PVar "sig") (PVar "mname") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "FunClause" (PVar "pats") (PVar "body")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferMethodBody") (EVar "env")) (EVar "iface")) (EVar "DefaultBody")) (EVar "sig")) (EVar "mname")) (EVar "pats")) (EVar "body"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "inferImplBodies" (TyFun (TyCon "TcEnv") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Decl"))) (TyCon "Unit"))))))
(DFunDef false "inferImplBodies" ((PVar "env") (PVar "ce") (PVar "cur") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "loc") (PVar "d")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "inferOneImpl") (EApp (EApp (EVar "envAtIfSome") (EVar "loc")) (EVar "env"))) (EVar "ce")) (EVar "cur")) (EVar "d"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "uOblIsDecidableNow" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyCon "Bool"))))
(DFunDef false "uOblIsDecidableNow" ((PVar "gctx") (PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o")))) (DoExpr (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "args")) (EApp (EVar "allConcreteHeads") (EVar "args"))))))
(DTypeSig true "inferUserImplBodies" (TyFun (TyCon "TcEnv") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))))
(DFunDef false "inferUserImplBodies" ((PVar "env") (PVar "ce") (PVar "cur") (PVar "decls")) (EBlock (DoLet false false (PVar "impls") (EApp (EApp (EVar "locatedImpls") (EVar "None")) (EVar "decls"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "inferImplBodies") (EVar "env")) (EVar "ce")) (EVar "cur")) (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EVar "implHeadGround") (EApp (EVar "snd") (EVar "i"))))) (EVar "impls")))) (DoLet false false (PVar "implOblsSnap") (EApp (EVar "wSnapshot") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls"))) (DoLet false false (PVar "callSnap") (EApp (EVar "wSnapshot") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "obls"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "inferImplBodies") (EVar "env")) (EVar "ce")) (EVar "cur")) (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EVar "implHeadParametric") (EApp (EVar "snd") (EVar "i"))))) (EVar "impls")))) (DoLet false false (PVar "decidable") (EApp (EVar "uOblIsDecidableNow") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph"))) (DoLet false false (PTuple (PVar "keptImpl") (PVar "openImpl")) (EApp (EApp (EVar "partition") (EVar "decidable")) (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls")) (EApp (EVar "snd") (EVar "implOblsSnap"))))) (DoLet false false (PTuple (PVar "keptCall") (PVar "openCall")) (EApp (EApp (EVar "partition") (EVar "decidable")) (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "obls")) (EApp (EVar "snd") (EVar "callSnap"))))) (DoExpr (EApp (EApp (EVar "wRestore") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls")) (EVar "implOblsSnap"))) (DoExpr (EApp (EApp (EVar "wRestore") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "obls")) (EVar "callSnap"))) (DoExpr (EApp (EApp (EVar "wPushAll") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls")) (EApp (EVar "reverseL") (EVar "keptImpl")))) (DoExpr (EApp (EApp (EVar "wPushAll") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "obls")) (EApp (EVar "reverseL") (EVar "keptCall")))) (DoExpr (EApp (EApp (EApp (EVar "holdDeferredGoals") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "residualUnivRef") "value")) (EBinOp "++" (EApp (EVar "reverseL") (EVar "openImpl")) (EApp (EVar "reverseL") (EVar "openCall")))))))
(DTypeSig false "implBodyHead" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyCon "SigVars") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "implBodyHead" ((PVar "mctx") (PVar "iface") (PVar "tys")) (EBlock (DoLet false false (PVar "written") (EApp (EApp (EVar "implHeadMonos") (EVar "mctx")) (EVar "tys"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "openedHead") (EVar "mctx")) (EVar "iface")) (EVar "tys")) (arm (PCon "None") () (EVar "written")) (arm (PCon "Some" (PVar "opened")) () (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "flatMap") (EVar "tyVarNames")) (EVar "tys"))) (DoLet false false (PTuple (PVar "tvMap") (PVar "headSig") (PVar "headMonos")) (EApp (EApp (EVar "implHeadScope") (EVar "mctx")) (EVar "opened"))) (DoLet false false (PTuple (PVar "own") (PVar "unknown")) (EApp (EApp (EVar "partition") (ELam ((PVar "b")) (EApp (EApp (EVar "contains") (EApp (EVar "fst") (EVar "b"))) (EVar "names")))) (EVar "tvMap"))) (DoExpr (EApp (EApp (EVar "poisonVars") (EVar "mctx")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "b")) (EApp (EVar "monoUnboundIds") (EApp (EVar "snd") (EVar "b"))))) (EVar "unknown")))) (DoExpr (ETuple (EVar "own") (EVar "headSig") (EVar "headMonos")))))))))
(DTypeSig false "locatedImpls" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Decl"))))))
(DFunDef false "locatedImpls" (PWild (PList)) (EListLit))
(DFunDef false "locatedImpls" ((PVar "derivedFrom") (PCons (PVar "d") (PVar "rest"))) (EMatch (EApp (EVar "implDeclLoc") (EVar "d")) (arm (PCon "Some" (PVar "here")) () (EBinOp "::" (ETuple (EApp (EApp (EVar "orElseLoc") (EVar "here")) (EVar "derivedFrom")) (EVar "d")) (EApp (EApp (EVar "locatedImpls") (EVar "derivedFrom")) (EVar "rest")))) (arm (PCon "None") () (EApp (EApp (EVar "locatedImpls") (EApp (EVar "derivingTypeLoc") (EVar "d"))) (EVar "rest")))))
(DTypeSig false "derivingTypeLoc" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "derivingTypeLoc" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "derivingTypeLoc") (EVar "d")))
(DFunDef false "derivingTypeLoc" ((PRec "DData" ((rf "dataNameLoc" None)) true)) (EVar "dataNameLoc"))
(DFunDef false "derivingTypeLoc" ((PRec "DNewtype" ((rf "newtypeNameLoc" None)) true)) (EVar "newtypeNameLoc"))
(DFunDef false "derivingTypeLoc" (PWild) (EVar "None"))
(DTypeSig false "implDeclLoc" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "implDeclLoc" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "implDeclLoc") (EVar "d")))
(DFunDef false "implDeclLoc" ((PRec "DImpl" ((rf "implSource" None)) true)) (EApp (EVar "Some") (EApp (EVar "implIfaceLoc") (EVar "implSource"))))
(DFunDef false "implDeclLoc" (PWild) (EVar "None"))
(DTypeSig false "inferOneImpl" (TyFun (TyCon "TcEnv") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "Decl") (TyCon "Unit"))))))
(DFunDef false "inferOneImpl" ((PVar "env") (PVar "ce") (PVar "cur") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "reqs" None) (rf "methods" None) (rf "implOrigin" None) (rf "implSource" None)) true)) (EBlock (DoLet false false (PVar "iref") (ERecordCreate "IfaceRef" ((fa "irName" (EVar "iface")) (fa "irOrigin" (EVar "implOrigin"))))) (DoExpr (EMatch (EVar "reqs") (arm (PList) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferPlainImpl") (EVar "env")) (EVar "ce")) (EVar "cur")) (EVar "iref")) (EVar "tys")) (EVar "methods")) (EVar "implSource"))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferRequiresImpl") (EVar "env")) (EVar "ce")) (EVar "cur")) (EVar "iref")) (EVar "tys")) (EVar "reqs")) (EVar "methods")) (EVar "implSource"))))))) (clause (PWild) (ELit LUnit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "inferPlainImpl" (TyFun (TyCon "TcEnv") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyFun (TyCon "ImplSource") (TyCon "Unit")))))))))
(DFunDef false "inferPlainImpl" ((PVar "env") (PVar "ce") (PVar "cur") (PVar "iface") (PVar "tys") (PVar "methods") (PVar "source")) (EBlock (DoExpr (EApp (EApp (EVar "enterLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PTuple (PVar "implTvMap") (PVar "headSig") (PVar "headMonos")) (EApp (EApp (EApp (EVar "implBodyHead") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "iface")) (EVar "tys"))) (DoLet false false (PVar "scopedMethods") (EApp (EApp (EApp (EApp (EVar "scopeImplMethods") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "iface")) (EApp (EApp (EVar "captureScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (EVar "methods"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "noteImplMethods") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "implTvMap")) (EVar "tys")) (EVar "source")) (EVar "scopedMethods"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferImplMethods") (EVar "env")) (EVar "ce")) (EVar "cur")) (EVar "iface")) (EVar "implTvMap")) (EVar "headSig")) (EVar "headMonos")) (EListLit)) (EVar "scopedMethods"))) (DoExpr (EApp (EApp (EVar "exitLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkHeadVarsEscaped") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "iface")) (EVar "implTvMap")) (EVar "headSig"))) (DoExpr (EApp (EApp (EVar "declareImplHead") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "implTvMap")))))
(DTypeSig false "declareImplHead" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyCon "Unit"))))
(DFunDef false "declareImplHead" ((PVar "mctx") (PVar "implTvMap")) (EApp (EApp (EVar "declareRigidVars") (EVar "mctx")) (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EApp (EVar "intToString") (EApp (EVar "snd") (EVar "r"))))) (EApp (EVar "implHeadTypeVarRoots") (EVar "implTvMap")))))
(DTypeSig false "noteImplMethods" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyCon "ImplSource") (TyFun (TyApp (TyCon "List") (TyCon "ScopedImplMethod")) (TyCon "Unit")))))))
(DFunDef false "noteImplMethods" ((PVar "mctx") (PVar "implTvMap") (PVar "tys") (PVar "source") (PVar "methods")) (EApp (EApp (EVar "each") (ELam ((PVar "scoped")) (EApp (EApp (EApp (EApp (EVar "noteDeclaration") (EVar "mctx")) (EFieldAccess (EVar "scoped") "simScope")) (EVar "implTvMap")) (EApp (EVar "Some") (ETuple (EVar "tys") (EVar "source")))))) (EVar "methods")))
(DTypeSig false "inferRequiresImpl" (TyFun (TyCon "TcEnv") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyFun (TyCon "ImplSource") (TyCon "Unit"))))))))))
(DFunDef false "inferRequiresImpl" ((PVar "env") (PVar "ce") (PVar "cur") (PVar "iface") (PVar "tys") (PVar "reqs") (PVar "methods") (PVar "source")) (EBlock (DoExpr (EApp (EApp (EVar "enterLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PTuple (PVar "implTvMap") (PVar "headSig") (PVar "headMonos")) (EApp (EApp (EApp (EVar "implBodyHead") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "iface")) (EVar "tys"))) (DoLet false false (PVar "scopedMethods") (EApp (EApp (EApp (EApp (EVar "scopeImplMethods") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "iface")) (EApp (EApp (EVar "captureScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (EVar "methods"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "noteImplMethods") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "implTvMap")) (EVar "tys")) (EVar "source")) (EVar "scopedMethods"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferImplMethods") (EVar "env")) (EVar "ce")) (EVar "cur")) (EVar "iface")) (EVar "implTvMap")) (EVar "headSig")) (EVar "headMonos")) (EVar "reqs")) (EVar "scopedMethods"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerImplRequires") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "ce")) (EVar "cur")) (EVar "iface")) (EVar "headSig")) (EVar "implTvMap")) (EVar "reqs")) (EVar "scopedMethods"))) (DoExpr (EApp (EApp (EVar "exitLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkHeadVarsEscaped") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "iface")) (EVar "implTvMap")) (EVar "headSig"))) (DoExpr (EApp (EApp (EVar "declareImplHead") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "implTvMap")))))
(DTypeSig false "scopeImplMethods" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyApp (TyCon "List") (TyCon "ScopedImplMethod")))))))
(DFunDef false "scopeImplMethods" ((PVar "mctx") (PVar "iface") (PVar "parent") (PVar "methods")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "method") (PVar "rest"))) (EBlock (DoLet false false (PVar "name") (EApp (EVar "implMethodName") (EVar "method"))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EApp (EApp (EVar "Scopes.freshScope") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EApp (EVar "Some") (EVar "parent"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EFieldAccess (EApp (EApp (EVar "Scopes.scopeFrame") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EVar "parent")) "sfModuleId")) (EApp (EApp (EVar "ImplMethodOwner") (EVar "iface")) (EVar "name")))) (DoExpr (EBinOp "::" (ERecordCreate "ScopedImplMethod" ((fa "simMethod" (EVar "method")) (fa "simScope" (EVar "scope")))) (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "methods"))))
(DTypeSig false "inferImplMethods" (TyFun (TyCon "TcEnv") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyFun (TyApp (TyCon "List") (TyCon "ScopedImplMethod")) (TyCon "Unit")))))))))))
(DFunDef false "inferImplMethods" ((PVar "env") (PVar "ce") (PVar "cur") (PVar "iface") (PVar "implTvMap") (PVar "headSig") (PVar "headMonos") (PVar "reqs") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "m") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferImplMethod") (EVar "env")) (EVar "ce")) (EVar "cur")) (EVar "iface")) (EVar "implTvMap")) (EVar "headSig")) (EVar "headMonos")) (EVar "reqs")) (EVar "m"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "inferImplMethod" (TyFun (TyCon "TcEnv") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyFun (TyCon "ScopedImplMethod") (TyCon "Unit")))))))))))
(DFunDef false "inferImplMethod" ((PVar "env") (PVar "ce") (PVar "cur") (PVar "iface") (PVar "implTvMap") (PVar "headSig") (PVar "headMonos") (PVar "reqs") (PVar "scoped")) (EMatch (EFieldAccess (EVar "scoped") "simMethod") (arm (PCon "ImplMethod" (PVar "mname") (PVar "pats") (PVar "body")) () (EMatch (EApp (EApp (EApp (EApp (EVar "ceMethodTyAt") (EVar "iface")) (EVar "mname")) (EVar "cur")) (EVar "ce")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "sig")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferMethodBody") (EVar "env")) (EVar "iface")) (EApp (EVar "ImplBody") (ERecordCreate "ImplBodySite" ((fa "ibImplTvMap" (EVar "implTvMap")) (fa "ibHeadSig" (EVar "headSig")) (fa "ibHeadMonos" (EVar "headMonos")) (fa "ibRequires" (EVar "reqs")) (fa "ibScope" (EFieldAccess (EVar "scoped") "simScope")))))) (EVar "sig")) (EVar "mname")) (EVar "pats")) (EVar "body")))))))
(DTypeSig false "inferMethodBody" (TyFun (TyCon "TcEnv") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "MethodBodyKind") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "Unit")))))))))
(DFunDef false "inferMethodBody" ((PVar "outer") (PVar "iface") (PVar "kind") (PTuple (PVar "params") (PVar "mty") (PVar "gscope")) (PVar "mname") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "env") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "body"))) (EVar "outer"))) (DoExpr (EApp (EApp (EVar "enterLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "bodyLevel") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "currentLevel") "value")) (DoLet false false (PVar "bodyScope") (EApp (EApp (EApp (EApp (EVar "openMethodBodyScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "iface")) (EVar "mname")) (EVar "kind"))) (DoLet false false (PVar "savedCurrentFn") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "currentFn") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "currentFn")) (EVar "mname"))) (DoLet false false (PVar "oblN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls"))) (DoLet false false (PVar "callN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "obls"))) (DoLet false false (PVar "dictN0") (EApp (EApp (EVar "goalsMark") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (ELit LUnit))) (DoLet false false (PVar "inst") (EApp (EApp (EApp (EApp (EApp (EVar "instantiateMethodBody") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "kind")) (EVar "params")) (EVar "mty")) (EVar "gscope"))) (DoLet false false (PVar "headBefore") (EMatch (EVar "kind") (arm (PCon "ImplBody" (PVar "site")) () (EApp (EVar "implHeadVarRoots") (EApp (EVar "implHeadVars") (EVar "site")))) (arm (PCon "DefaultBody") () (EListLit)))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerMethodBodyGrants") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "iface")) (EVar "mname")) (EApp (EVar "methodBodyHeadMonos") (EVar "kind"))) (EVar "inst")) (EVar "bodyScope"))) (DoExpr (EMatch (EVar "pats") (arm (PList) () (EApp (EApp (EApp (EVar "recordFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "body")) (EFieldAccess (EVar "inst") "mbiContractForce"))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "recordClauseFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "body")) (EApp (EVar "listLen") (EVar "pats"))) (EFieldAccess (EVar "inst") "mbiExpected"))))) (DoLet false false (PVar "loc") (EApp (EApp (EVar "orElseLoc") (EApp (EVar "implBodyLoc") (EVar "body"))) (EApp (EVar "firstTyLoc") (EVar "mty")))) (DoLet false false (PVar "subject") (EApp (EApp (EApp (EVar "methodBodySubject") (EVar "kind")) (EFieldAccess (EVar "iface") "irName")) (EVar "mname"))) (DoLet false false (PVar "contract") (EApp (EApp (EVar "beginEffectContract") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ERecordCreate "DeclaredContract" ((fa "dclBy" (EVar "ByDeclaration")) (fa "dclScope" (EVar "bodyScope")) (fa "dclHeads" (EApp (EVar "methodBodyHeadMonos") (EVar "kind"))) (fa "dclType" (EFieldAccess (EVar "inst") "mbiExpected")) (fa "dclForce" (EFieldAccess (EVar "inst") "mbiContractForce")) (fa "dclContext" (EApp (EApp (EApp (EApp (EVar "methodBodyContext") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "kind")) (EVar "mty")) (EVar "inst"))))))) (DoLet false false (PVar "pins") (ERecordCreate "PinWatch" ((fa "pwVars" (EApp (EVar "Ref") (EBinOp "++" (EApp (EVar "namedTypeRoots") (EVar "headBefore")) (EApp (EVar "typeVarNames") (EFieldAccess (EVar "inst") "mbiSurvivors"))))) (fa "pwRows" (EMatch (EVar "kind") (arm (PCon "ImplBody" (PVar "site")) () (EFieldAccess (EFieldAccess (EVar "site") "ibHeadSig") "svRows")) (arm (PCon "DefaultBody") () (EListLit)))) (fa "pwPins" (EApp (EVar "Ref") (EListLit)))))) (DoLet false false (PVar "bodyEnv") (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcPins" (EApp (EVar "Some") (EVar "pins"))))))))) (DoLet false false (PTuple (PVar "bodyErred") (PVar "check")) (EApp (EApp (EVar "erredDuring") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkMethodBodyAgainst") (EVar "bodyEnv")) (EVar "kind")) (EVar "mname")) (EVar "mty")) (EVar "gscope")) (EVar "inst")) (EVar "pats")) (EVar "body"))))) (DoLet false false (PVar "headMonos") (EApp (EVar "methodBodyHeadMonos") (EVar "kind"))) (DoLet false false (PVar "heldIds") (ELam (PWild) (EApp (EVar "monoRootIdSet") (EBinOp "++" (EBinOp "++" (EVar "headMonos") (EListLit (EFieldAccess (EVar "inst") "mbiExpected"))) (EApp (EApp (EVar "map") (EVar "snd")) (EFieldAccess (EVar "inst") "mbiNamedVars")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "settleDeterminedReads") (EFieldAccess (EVar "env") "teDyn")) (EVar "heldIds")) (EVar "heldIds")) (ELam (PWild) (EBinOp "++" (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls")) (EVar "oblN0")) (EApp (EApp (EVar "callUOblsWindow") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "callN0")))))) (DoLet false false (PVar "addedObls") (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls")) (EVar "oblN0"))) (DoLet false false (PVar "addedCallObls") (EApp (EApp (EVar "callOblsWindow") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "callN0"))) (DoExpr (EApp (EApp (EVar "resolvePendingJoins") (EFieldAccess (EVar "env") "teDyn")) (EVar "bodyLevel"))) (DoLet false false (PVar "bodyRigidIds") (EApp (EVar "heldIds") (ELit LUnit))) (DoLet false false (PVar "bodyObls") (EBinOp "++" (EVar "addedObls") (EApp (EApp (EVar "callUOblsWindow") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "callN0")))) (DoExpr (EApp (EApp (EApp (EVar "improveByUniqueImpl") (EFieldAccess (EVar "env") "teDyn")) (EVar "bodyRigidIds")) (EVar "bodyObls"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "determineGoals") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "bodyRigidIds")) (EListLit)) (EVar "bodyObls"))) (DoLet false false (PVar "bodyIsGeneral") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkMethodRigidityCore") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "subject")) (EVar "mty")) (EVar "headMonos")) (EFieldAccess (EVar "inst") "mbiSurvivors")) (EVar "pins")) (EVar "loc"))) (DoExpr (EMatch (EVar "kind") (arm (PCon "ImplBody" (PVar "site")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkImplHeadRigidity") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "subject")) (EVar "iface")) (EVar "site")) (EVar "headBefore")) (EVar "pins")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstExprLoc") (EVar "body"))) (EVar "loc")))) (arm (PCon "DefaultBody") () (ELit LUnit)))) (DoLet false false (PVar "survivingNumIds") (EMatch (EVar "kind") (arm (PCon "ImplBody" (PVar "site")) () (EApp (EApp (EVar "numChannelRootSet") (EVar "addedObls")) (EBinOp "++" (EFieldAccess (EVar "site") "ibHeadMonos") (EApp (EApp (EApp (EVar "methodLevelConstraintMonos") (EVar "params")) (EVar "mty")) (EFieldAccess (EVar "inst") "mbiNamedVars"))))) (arm (PCon "DefaultBody") () (EApp (EVar "monoRootIdSet") (EListLit (EFieldAccess (EVar "inst") "mbiExpected")))))) (DoLet false false (PVar "methodSig") (EListLit (ETuple (EVar "mname") (EVar "mty") (EFieldAccess (EVar "inst") "mbiSurvivors")))) (DoLet false false (PVar "methodVarIds") (EApp (EVar "sccProtectedSignatureIds") (EVar "methodSig"))) (DoExpr (EApp (EApp (EVar "exitLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "withheld") (EApp (EApp (EVar "finalizeNumBoundary") (EFieldAccess (EVar "env") "teDyn")) (ERecordCreate "NumBoundary" ((fa "nbDisposition" (EApp (EVar "NumBoundaryOwnedMethodBody") (EVar "bodyLevel"))) (fa "nbMembers" (EListLit (EFieldAccess (EVar "inst") "mbiExpected"))) (fa "nbSurvivingIds" (EApp (EApp (EVar "omFromNames") (EApp (EVar "omKeys") (EVar "methodVarIds"))) (EVar "survivingNumIds"))) (fa "nbDefaultObls" (EBinOp "++" (EVar "addedObls") (EApp (EApp (EApp (EVar "calleeNumObls") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "callN0")) (EVar "dictN0")))) (fa "nbAmbiguityObls" (EVar "addedObls")) (fa "nbGuard" (ERecordCreate "NumGuard" ((fa "ngGoals" (EVar "bodyObls")) (fa "ngRigidIds" (EVar "bodyRigidIds")) (fa "ngOuterBelow" (EVar "None"))))))))) (DoExpr (EApp (EApp (EApp (EVar "improveByUniqueImpl") (EFieldAccess (EVar "env") "teDyn")) (EVar "bodyRigidIds")) (EVar "bodyObls"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "determineGoals") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "bodyRigidIds")) (EListLit)) (EVar "bodyObls"))) (DoExpr (EApp (EApp (EVar "enterLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PTuple (PVar "closeErred") (PVar "launderFlagged")) (EApp (EApp (EVar "erredDuring") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "closeMethodBody") (EFieldAccess (EVar "env") "teDyn")) (EVar "iface")) (EVar "kind")) (EVar "mname")) (EVar "contract")) (EVar "check")) (EVar "loc"))))) (DoExpr (EIf (EApp (EVar "not") (EBinOp "&&" (EApp (EVar "gatesBodyCascade") (EVar "kind")) (EBinOp "||" (EVar "bodyErred") (EVar "closeErred")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkMethodEffVarRigidity") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "subject")) (EVar "headMonos")) (EVar "gscope")) (EVar "mty")) (EFieldAccess (EFieldAccess (EVar "inst") "mbiSigVars") "svRows")) (EVar "launderFlagged")) (EFieldAccess (EVar "check") "mbcEagerIndexed")) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "check") "mbcPerformedAt"))) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "exitLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "checkMethodVarsEscaped") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "subject")) (EVar "mty")) (EVar "inst")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstExprLoc") (EVar "body"))) (EVar "loc")))) (DoExpr (EMatch (EVar "kind") (arm (PCon "ImplBody" (PVar "site")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkImplHeadPrerequisites") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "subject")) (EVar "iface")) (EVar "site")) (EVar "inst")) (EVar "mty")) (EVar "addedObls")) (EVar "addedCallObls"))) (arm (PCon "DefaultBody") () (ELit LUnit)))) (DoLet false false (PVar "headSig") (EMatch (EVar "kind") (arm (PCon "ImplBody" (PVar "site")) () (EListLit (ETuple (EVar "mname") (EVar "mty") (EFieldAccess (EVar "site") "ibImplTvMap")))) (arm (PCon "DefaultBody") () (EListLit)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "publishMethodPredGivens") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "mty")) (EVar "inst")) (EVar "bodyScope"))) (DoExpr (EIf (EVar "bodyIsGeneral") (EApp (EApp (EApp (EVar "checkWrittenContext") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ERecordCreate "WrittenContext" ((fa "wcBinder" (EApp (EApp (EVar "DeclaredByMethod") (EVar "subject")) (EVar "mty"))) (fa "wcVarMaps" (EBinOp "++" (EVar "methodSig") (EVar "headSig"))) (fa "wcVars" (EVar "methodVarIds")) (fa "wcRigid" (EVar "bodyRigidIds")) (fa "wcGivens" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodBodyGivens") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "iface")) (EVar "kind")) (EVar "params")) (EVar "mty")) (EVar "inst"))) (fa "wcReported" (EApp (EVar "gateRefutes") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")))))) (EVar "bodyObls")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "rejectUndeterminedVectors") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "bodyRigidIds")) (EVar "omEmpty")) (EVar "addedObls")) (EBinOp "++" (EApp (EApp (EVar "callUOblsWindow") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "callN0")) (EApp (EApp (EApp (EApp (EVar "nestedRequireGoals") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "bodyRigidIds")) (EVar "omEmpty")) (EVar "bodyObls"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "rejectWithheldAmbiguity") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "bodyRigidIds")) (EVar "withheld")) (EVar "bodyObls"))) (DoExpr (EApp (EApp (EVar "declareRigidVars") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EVar "omKeys") (EVar "methodVarIds")))) (DoExpr (EMatch (EVar "kind") (arm (PCon "ImplBody" PWild) () (ELit LUnit)) (arm (PCon "DefaultBody") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "registerReceiverGiven") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "iface")) (EVar "params")) (EVar "inst")) (EVar "bodyScope"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "noteDeclaration") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "bodyScope")) (EFieldAccess (EVar "inst") "mbiNamedVars")) (EVar "None"))))))) (DoLet false false (PVar "restoredFn") (EMatch (EVar "kind") (arm (PCon "ImplBody" PWild) () (ELit (LString ""))) (arm (PCon "DefaultBody") () (EVar "savedCurrentFn")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "currentFn")) (EVar "restoredFn"))) (DoExpr (EApp (EApp (EVar "closeScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit)))))
(DTypeSig false "openMethodBodyScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyFun (TyCon "MethodBodyKind") (TyCon "ScopeId"))))))
(DFunDef false "openMethodBodyScope" ((PVar "mctx") PWild PWild (PCon "ImplBody" (PVar "site"))) (EBlock (DoExpr (EApp (EApp (EVar "openScope") (EVar "mctx")) (EFieldAccess (EVar "site") "ibScope"))) (DoExpr (EFieldAccess (EVar "site") "ibScope"))))
(DFunDef false "openMethodBodyScope" ((PVar "mctx") (PVar "iface") (PVar "mname") (PCon "DefaultBody")) (EBlock (DoLet false false (PVar "parentScope") (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "owner") (ERecordCreate "DefaultBodyIdentity" ((fa "dbiIface" (EVar "iface")) (fa "dbiMethod" (EVar "mname"))))) (DoLet false false (PVar "bodyScope") (EApp (EApp (EApp (EApp (EApp (EVar "Scopes.freshScope") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EApp (EVar "Some") (EVar "parentScope"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EFieldAccess (EApp (EApp (EVar "Scopes.scopeFrame") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EVar "parentScope")) "sfModuleId")) (EApp (EVar "DefaultBodyOwner") (EVar "owner")))) (DoExpr (EApp (EApp (EVar "openScope") (EVar "mctx")) (EVar "bodyScope"))) (DoExpr (EVar "bodyScope"))))
(DTypeSig false "methodBodyContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "MethodBodyKind") (TyFun (TyCon "Ty") (TyFun (TyCon "MethodBodyInstance") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))))
(DFunDef false "methodBodyContext" ((PVar "mctx") (PVar "kind") (PVar "mty") (PVar "inst")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EApp (EApp (EVar "methodLevelPredicateSlots") (EVar "mctx")) (EVar "mty")) (EFieldAccess (EVar "inst") "mbiSigVars")) (EFieldAccess (EVar "inst") "mbiNamedVars"))) (DoExpr (EMatch (EVar "kind") (arm (PCon "ImplBody" (PVar "site")) () (EBinOp "++" (EVar "own") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "requirePredicateSlot") (EVar "mctx")) (EFieldAccess (EVar "site") "ibHeadSig")) (EFieldAccess (EVar "site") "ibImplTvMap"))) (EFieldAccess (EVar "site") "ibRequires")))) (arm (PCon "DefaultBody") () (EVar "own"))))))
(DTypeSig false "instantiateMethodBody" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "MethodBodyKind") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyCon "MethodBodyInstance")))))))
(DFunDef false "instantiateMethodBody" ((PVar "mctx") (PCon "ImplBody" (PVar "site")) (PVar "ifaceParams") (PVar "mty") (PVar "gscope")) (EBlock (DoLet false false (PVar "baseMap") (EApp (EApp (EVar "zip") (EVar "ifaceParams")) (EFieldAccess (EVar "site") "ibHeadMonos"))) (DoLet false false (PTuple PWild (PVar "rows") (PVar "auths")) (EApp (EApp (EApp (EVar "signatureNames") (EVar "mctx")) (EVar "gscope")) (EVar "mty"))) (DoLet false false (PVar "extraMap") (EApp (EApp (EVar "freshTvMap") (EVar "mctx")) (EApp (EApp (EVar "removeAllS") (EVar "ifaceParams")) (EApp (EApp (EVar "removeAllS") (EBinOp "++" (EApp (EApp (EApp (EVar "rowArgNamesIn") (EVar "mctx")) (EVar "gscope")) (EVar "mty")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "auths")))) (EApp (EVar "dedup") (EApp (EVar "tyVarNames") (EVar "mty"))))))) (DoLet false false (PVar "effMap") (EApp (EApp (EApp (EApp (EApp (EVar "sigVarsForWith") (EVar "mctx")) (EVar "gscope")) (EVar "mty")) (EVar "rows")) (EVar "auths"))) (DoLet false false (PVar "mtvs") (EBinOp "++" (EVar "baseMap") (EVar "extraMap"))) (DoLet false false (PTuple (PVar "written") (PVar "scope")) (EApp (EApp (EApp (EVar "recoveredScope") (EVar "mctx")) (EVar "mtvs")) (EVar "mty"))) (DoLet false false (PVar "expected") (EApp (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "effMap")) (EVar "scope")) (EVar "written"))) (DoLet false false (PVar "contractForce") (EApp (EApp (EApp (EApp (EVar "bindingForceFromAst") (EVar "mctx")) (EVar "effMap")) (EVar "mtvs")) (EVar "mty"))) (DoExpr (ERecordCreate "MethodBodyInstance" ((fa "mbiExpected" (EVar "expected")) (fa "mbiContractForce" (EVar "contractForce")) (fa "mbiCheckedForce" (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "bindingForceFromAst") (EVar "mctx")) (EVar "effMap")) (EVar "mtvs")) (EVar "mty")))) (fa "mbiSigVars" (EVar "effMap")) (fa "mbiSurvivors" (EVar "extraMap")) (fa "mbiDeclared" (EApp (EApp (EVar "declaredVarMonos") (EVar "extraMap")) (EVar "effMap"))) (fa "mbiNamedVars" (EVar "mtvs")))))))
(DFunDef false "instantiateMethodBody" ((PVar "mctx") (PCon "DefaultBody") PWild (PVar "mty") (PVar "dscope")) (EBlock (DoLet false false (PTuple (PVar "scheme") (PVar "tvs") (PVar "sigVars")) (EApp (EApp (EApp (EVar "sigToSchemeTvsIn") (EVar "mctx")) (EVar "dscope")) (EVar "mty"))) (DoLet false false (PVar "descriptor") (EApp (EApp (EVar "instantiateMethodTracked") (EVar "mctx")) (EVar "scheme"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "cell") (PVar "bound"))) (EApp (EApp (EVar "boundAuthvar") (EVar "cell")) (EVar "bound")))) (EApp (EApp (EVar "filterMap") (EVar "binderBound")) (EFieldAccess (EVar "descriptor") "mtiResidual")))) (DoLet false false (PVar "subst") (EFieldAccess (EFieldAccess (EVar "descriptor") "mtiSubstitution") "misTypeSubst")) (DoLet false false (PVar "survivors") (EApp (EApp (EVar "defaultSurvivorMap") (EVar "tvs")) (EVar "subst"))) (DoLet false false (PVar "instanceVars") (EApp (EApp (EVar "instantiateSigVars") (EVar "sigVars")) (EFieldAccess (EVar "descriptor") "mtiSubstitution"))) (DoExpr (ERecordCreate "MethodBodyInstance" ((fa "mbiExpected" (EFieldAccess (EVar "descriptor") "mtiBody")) (fa "mbiContractForce" (EFieldAccess (EVar "descriptor") "mtiForce")) (fa "mbiCheckedForce" (ELam (PWild) (EApp (EVar "effrowNorm") (EFieldAccess (EVar "descriptor") "mtiForce")))) (fa "mbiSigVars" (EVar "instanceVars")) (fa "mbiSurvivors" (EVar "survivors")) (fa "mbiDeclared" (EApp (EApp (EVar "declaredVarMonos") (EVar "survivors")) (EVar "instanceVars"))) (fa "mbiNamedVars" (EApp (EApp (EApp (EVar "instantiateNamedMonos") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "tvs")) (EVar "subst"))))))))
(DTypeSig false "instantiateSigVars" (TyFun (TyCon "SigVars") (TyFun (TyCon "MethodInstantiationSubst") (TyCon "SigVars"))))
(DFunDef false "instantiateSigVars" ((PVar "sigVars") (PVar "subst")) (ERecordCreate "SigVars" ((fa "svRows" (EApp (EApp (EVar "filterMap") (ELam ((PVar "b")) (EApp (EApp (EVar "map") (ELam ((PVar "cell")) (ETuple (EApp (EVar "fst") (EVar "b")) (EVar "cell")))) (EApp (EApp (EVar "lookupAssocI") (EApp (EVar "effvarIdOf") (EVar "b"))) (EFieldAccess (EVar "subst") "misEffectSubst"))))) (EFieldAccess (EVar "sigVars") "svRows"))) (fa "svAuths" (EApp (EApp (EVar "filterMap") (ELam ((PVar "b")) (EMatch (EApp (EApp (EVar "lookupAssocI") (EApp (EVar "authvarIdOf") (EVar "b"))) (EFieldAccess (EVar "subst") "misAuthSubst")) (arm (PCon "Some" (PCon "AVar" (PVar "cell"))) () (EApp (EVar "Some") (ETuple (EApp (EVar "fst") (EVar "b")) (EVar "cell")))) (arm PWild () (EVar "None"))))) (EFieldAccess (EVar "sigVars") "svAuths"))) (fa "svKinds" (EFieldAccess (EVar "sigVars") "svKinds")) (fa "svAlias" (EVar "None")))))
(DTypeSig false "methodBodyHeadMonos" (TyFun (TyCon "MethodBodyKind") (TyApp (TyCon "List") (TyCon "Mono"))))
(DFunDef false "methodBodyHeadMonos" ((PCon "ImplBody" (PVar "site"))) (EFieldAccess (EVar "site") "ibHeadMonos"))
(DFunDef false "methodBodyHeadMonos" ((PCon "DefaultBody")) (EListLit))
(DTypeSig false "gatesBodyCascade" (TyFun (TyCon "MethodBodyKind") (TyCon "Bool")))
(DFunDef false "gatesBodyCascade" ((PCon "ImplBody" PWild)) (EVar "False"))
(DFunDef false "gatesBodyCascade" ((PCon "DefaultBody")) (EVar "True"))
(DTypeSig false "checkMethodBodyAgainst" (TyFun (TyCon "TcEnv") (TyFun (TyCon "MethodBodyKind") (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "MethodBodyInstance") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "MethodBodyCheck"))))))))))
(DFunDef false "checkMethodBodyAgainst" ((PVar "env") (PVar "kind") (PVar "mname") (PVar "mty") (PVar "gscope") (PVar "inst") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "oblSnapshot") (EApp (EVar "wSnapshot") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls"))) (DoLet false false (PVar "indexOnly") (EMatch (EVar "kind") (arm (PCon "ImplBody" PWild) () (EApp (EApp (EApp (EVar "indexOnlyEffVars") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "gscope")) (EVar "mty"))) (arm (PCon "DefaultBody") () (EListLit)))) (DoLet false false (PVar "sites") (EIf (EApp (EVar "isEmptyL") (EVar "indexOnly")) (EVar "None") (EApp (EVar "Some") (EApp (EVar "Ref") (EListLit))))) (DoLet false false (PVar "envSites") (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcPerformSites" (EVar "sites")))))))) (DoLet false false (PTuple (PVar "inferErred") (PVar "inferred")) (EApp (EApp (EVar "erredDuring") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "inferBindingChecked") (EVar "False")) (EVar "envSites")) (EApp (EVar "Some") (EApp (EVar "normalize") (EFieldAccess (EVar "inst") "mbiExpected")))) (EVar "pats")) (EVar "body"))))) (DoLet false false (PVar "actual") (EApp (EVar "fst") (EVar "inferred"))) (DoLet false false (PVar "judging") (EApp (EVar "dynJudging") (EFieldAccess (EVar "env") "teDyn"))) (DoLet false false (PVar "check") (EIf (EBinOp "&&" (EVar "inferErred") (EApp (EVar "gatesBodyCascade") (EVar "kind"))) (ERecordCreate "MethodBodyCheck" ((fa "mbcLaundered" (ELam (PWild) (EListLit))) (fa "mbcEagerIndexed" (EListLit)) (fa "mbcPerformedAt" (EVar "None")))) (EBlock (DoExpr (EMatch (EVar "kind") (arm (PCon "ImplBody" PWild) () (EApp (EApp (EApp (EApp (EVar "rowInto") (EVar "judging")) (EVar "True")) (EApp (EFieldAccess (EVar "inst") "mbiCheckedForce") (ELit LUnit))) (EApp (EVar "effrowNorm") (EApp (EVar "snd") (EVar "inferred"))))) (arm (PCon "DefaultBody") () (ELit LUnit)))) (DoLet false false (PVar "launderMark") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "absorptions"))) (DoLet false false (PVar "declArrows") (EApp (EVar "allArrowEffs") (EFieldAccess (EVar "inst") "mbiExpected"))) (DoLet false false (PVar "actualArrows") (EApp (EVar "allArrowEffs") (EVar "actual"))) (DoLet false false (PVar "eager") (EApp (EApp (EApp (EApp (EApp (EVar "eagerIndexOnlyVars") (EVar "indexOnly")) (EFieldAccess (EFieldAccess (EVar "inst") "mbiSigVars") "svRows")) (EVar "actualArrows")) (EFieldAccess (EVar "inst") "mbiExpected")) (EVar "actual"))) (DoLet false false (PVar "performedAt") (EIf (EApp (EVar "isEmptyL") (EVar "eager")) (EVar "None") (EApp (EApp (EVar "performSiteIn") (EVar "sites")) (EVar "actual")))) (DoLet false false (PVar "bodyDyn") (EMatch (EVar "kind") (arm (PCon "DefaultBody") () (ERecordUpdate (EVar "judging") ((fa "dcMethodMismatch" (EApp (EVar "Some") (EVar "mname")))))) (arm (PCon "ImplBody" PWild) () (EVar "judging")))) (DoLet false false (PVar "valueDyn") (EApp (EApp (EVar "dynAtIfSome") (EApp (EVar "valueSpanLoc") (EVar "body"))) (EVar "bodyDyn"))) (DoLet false false (PVar "unifyDyn") (EMatch (EVar "kind") (arm (PCon "DefaultBody") () (EVar "valueDyn")) (arm (PCon "ImplBody" PWild) () (EApp (EApp (EVar "dynAtIfSome") (EVar "performedAt")) (EVar "valueDyn"))))) (DoLet false false (PVar "unifyErred") (EApp (EVar "fst") (EApp (EApp (EVar "erredDuring") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELam (PWild) (EBlock (DoExpr (EMatch (EVar "kind") (arm (PCon "DefaultBody") () (EApp (EApp (EApp (EApp (EVar "rowInto") (EVar "bodyDyn")) (EVar "True")) (EApp (EFieldAccess (EVar "inst") "mbiCheckedForce") (ELit LUnit))) (EApp (EVar "effrowNorm") (EApp (EVar "snd") (EVar "inferred"))))) (arm (PCon "ImplBody" PWild) () (ELit LUnit)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "unifyInto") (EVar "unifyDyn")) (EVar "True")) (EFieldAccess (EVar "inst") "mbiExpected")) (EVar "actual")))))))) (DoLet false true (PVar "laundered") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "launderEscapeFromLog") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "declArrows")) (EVar "actualArrows")) (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "absorptions")) (EVar "launderMark"))))) (DoExpr (EIf (EBinOp "&&" (EVar "unifyErred") (EApp (EVar "gatesBodyCascade") (EVar "kind"))) (EApp (EApp (EVar "wRestore") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls")) (EVar "oblSnapshot")) (ELit LUnit))) (DoExpr (ERecordCreate "MethodBodyCheck" ((fa "mbcLaundered" (EVar "laundered")) (fa "mbcEagerIndexed" (EVar "eager")) (fa "mbcPerformedAt" (EVar "performedAt")))))))) (DoExpr (EApp (EApp (EVar "settlePatLitsDeclared") (EFieldAccess (EVar "env") "teDyn")) (EListLit (EFieldAccess (EVar "inst") "mbiExpected")))) (DoExpr (EVar "check"))))
(DTypeSig false "closeMethodBody" (TyFun (TyCon "DynCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "MethodBodyKind") (TyFun (TyCon "String") (TyFun (TyCon "EffectContract") (TyFun (TyCon "MethodBodyCheck") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Bool")))))))))
(DFunDef false "closeMethodBody" ((PVar "dyn") (PVar "iface") (PVar "kind") (PVar "mname") (PVar "contract") (PVar "check") (PVar "loc")) (EBlock (DoLet false true (PVar "report") (ELam (PWild) (EMatch (EApp (EFieldAccess (EVar "check") "mbcLaundered") (ELit LUnit)) (arm (PList) () (EVar "False")) (arm (PVar "escaping") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "TEffectLaunder")) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "methodBodyLaunderMsg") (EVar "kind")) (EFieldAccess (EVar "iface") "irName")) (EVar "mname")) (EVar "escaping")))) (DoExpr (EVar "True"))))))) (DoExpr (EMatch (EVar "kind") (arm (PCon "ImplBody" PWild) () (EBlock (DoExpr (EApp (EApp (EVar "finishEffectContract") (EVar "dyn")) (EVar "contract"))) (DoExpr (EApp (EVar "report") (ELit LUnit))))) (arm (PCon "DefaultBody") () (EBlock (DoLet false false PWild (EApp (EVar "report") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "finishEffectContract") (EVar "dyn")) (EVar "contract"))) (DoExpr (EVar "False"))))))))
(DTypeSig false "receiverSlot" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "MethodBodyInstance") (TyCon "PredicateSlot")))))
(DFunDef false "receiverSlot" ((PVar "iface") (PVar "params") (PVar "inst")) (EApp (EApp (EVar "knownPredicateSlot") (EVar "iface")) (EApp (EApp (EVar "map") (ELam ((PVar "tp")) (EApp (EApp (EVar "optionOr") (EApp (EVar "TRigid") (EVar "tp"))) (EApp (EApp (EVar "lookupAssoc") (EVar "tp")) (EFieldAccess (EVar "inst") "mbiNamedVars"))))) (EVar "params"))))
(DTypeSig false "registerReceiverGiven" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "MethodBodyInstance") (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))
(DFunDef false "registerReceiverGiven" ((PVar "gctx") (PVar "iface") (PVar "params") (PVar "inst") (PVar "scope")) (EApp (EApp (EApp (EApp (EVar "registerSlotPredGivens") (EVar "gctx")) (EVar "scope")) (EVar "defaultReceiverOrdinal")) (EListLit (EApp (EApp (EApp (EVar "receiverSlot") (EVar "iface")) (EVar "params")) (EVar "inst")))))
(DTypeSig false "implBodyLoc" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "implBodyLoc" ((PCon "ELoc" (PVar "l") PWild)) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "implBodyLoc" ((PCon "ELam" PWild (PVar "b"))) (EApp (EVar "implBodyLoc") (EVar "b")))
(DFunDef false "implBodyLoc" ((PCon "ELet" PWild PWild PWild (PVar "e1") (PVar "e2"))) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "implBodyLoc") (EVar "e1"))) (EApp (EVar "implBodyLoc") (EVar "e2"))))
(DFunDef false "implBodyLoc" ((PCon "ELetGroup" PWild (PVar "b"))) (EApp (EVar "implBodyLoc") (EVar "b")))
(DFunDef false "implBodyLoc" ((POr (PCon "ELit" PWild) (PCon "EVar" PWild) (PCon "EApp" PWild PWild) (PCon "EMatch" PWild PWild) (PCon "EIf" PWild PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "EFieldAccess" PWild PWild PWild) (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EAnnot" PWild PWild) (PCon "EHeadAnnot" PWild PWild) (PCon "EBlock" PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "EDoOrigin" PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild))) (EVar "None"))
(DTypeSig false "checkMethodRigidityCore" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "PinWatch") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Bool")))))))))
(DFunDef false "checkMethodRigidityCore" ((PVar "mctx") (PVar "subject") (PVar "mty") (PVar "headMonos") (PVar "extraMap") (PVar "pins") (PVar "loc")) (EBlock (DoLet false false (PVar "pinned") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EVar "isUnboundTvar") (EApp (EVar "snd") (EVar "p")))))) (EVar "extraMap")))) (DoLet false false (PVar "survivors") (EApp (EVar "sigTvarIds") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "extraMap")))) (DoLet false false (PVar "refuse") (ELam ((PVar "names") (PVar "message")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TImplTooSpecific")) (EApp (EApp (EApp (EVar "pinnedAt") (EVar "names")) (EVar "pins")) (EVar "loc"))) (EVar "message"))) (DoExpr (EVar "False"))))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "pinned")) (EApp (EApp (EVar "refuse") (EVar "pinned")) (EApp (EApp (EApp (EVar "pinsTyvarMsg") (EVar "subject")) (EVar "mty")) (EVar "pinned"))) (EIf (EBinOp "||" (EApp (EVar "hasDupI") (EVar "survivors")) (EApp (EApp (EVar "anyContainsI") (EVar "survivors")) (EApp (EApp (EVar "flatMap") (EVar "monoTyvarIds")) (EVar "headMonos")))) (EApp (EApp (EVar "refuse") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "extraMap"))) (EApp (EApp (EVar "collapsesTyvarsMsg") (EVar "subject")) (EVar "mty"))) (EVar "True"))))))
(DTypeSig false "pinnedAt" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "PinWatch") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "pinnedAt" ((PVar "names") (PVar "pins") (PVar "loc")) (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "p")) (EApp (EApp (EVar "contains") (EApp (EVar "fst") (EVar "p"))) (EVar "names")))) (EFieldAccess (EFieldAccess (EVar "pins") "pwPins") "value")) (arm (PCon "Some" (PTuple PWild (PVar "at"))) () (EApp (EApp (EVar "orElseLoc") (EVar "at")) (EVar "loc"))) (arm (PCon "None") () (EVar "loc"))))
(DTypeSig false "defaultSurvivorMap" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))))
(DFunDef false "defaultSurvivorMap" ((PList) PWild) (EListLit))
(DFunDef false "defaultSurvivorMap" ((PCons (PTuple (PVar "name") (PVar "m")) (PVar "rest")) (PVar "subst")) (EMatch (EApp (EApp (EVar "lookupAssocI") (EApp (EVar "monoTyvarId") (EVar "m"))) (EVar "subst")) (arm (PCon "Some" (PVar "fm")) () (EBinOp "::" (ETuple (EVar "name") (EVar "fm")) (EApp (EApp (EVar "defaultSurvivorMap") (EVar "rest")) (EVar "subst")))) (arm (PCon "None") () (EApp (EApp (EVar "defaultSurvivorMap") (EVar "rest")) (EVar "subst")))))
(DTypeSig false "implHeadVars" (TyFun (TyCon "ImplBodySite") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))))
(DFunDef false "implHeadVars" ((PVar "site")) (EBinOp "++" (EFieldAccess (EVar "site") "ibImplTvMap") (EApp (EApp (EVar "map") (ELam ((PVar "r")) (ETuple (EApp (EVar "fst") (EVar "r")) (EApp (EVar "TEff") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EApp (EVar "snd") (EVar "r")))))))) (EFieldAccess (EFieldAccess (EVar "site") "ibHeadSig") "svRows"))))
(DTypeSig false "implHeadVarRoots" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "HeadVarRoot")))))
(DFunDef false "implHeadVarRoots" ((PVar "implTvMap")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "p")) (EMatch (EApp (EVar "headVarRootOf") (EApp (EVar "snd") (EVar "p"))) (arm (PCon "Some" (PVar "root")) () (EListLit (ETuple (EApp (EVar "fst") (EVar "p")) (EVar "root")))) (arm (PCon "None") () (EListLit))))) (EVar "implTvMap")))
(DTypeSig false "implHeadTypeVarRoots" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "implHeadTypeVarRoots" ((PVar "implTvMap")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "p")) (EMatch (EApp (EVar "snd") (EVar "p")) (arm (PCon "TypeVarRoot" (PVar "id")) () (EListLit (ETuple (EApp (EVar "fst") (EVar "p")) (EVar "id")))) (arm (PCon "RowVarRoot" PWild) () (EListLit))))) (EApp (EVar "implHeadVarRoots") (EVar "implTvMap"))))
(DTypeSig false "typeVarNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String")))))
(DFunDef false "typeVarNames" ((PVar "vars")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PVar "id"))) (ETuple (EVar "id") (EVar "n")))) (EApp (EVar "implHeadTypeVarRoots") (EVar "vars"))))
(DTypeSig false "namedTypeRoots" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "HeadVarRoot"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String")))))
(DFunDef false "namedTypeRoots" ((PVar "roots")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "n") (PVar "root"))) (EMatch (EVar "root") (arm (PCon "TypeVarRoot" (PVar "id")) () (EListLit (ETuple (EVar "id") (EVar "n")))) (arm (PCon "RowVarRoot" PWild) () (EListLit))))) (EVar "roots")))
(DTypeSig false "headVarsNarrowedBy" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "HeadVarRoot"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "headVarsNarrowedBy" ((PVar "before") (PVar "implTvMap")) (EBlock (DoLet false false (PVar "after") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "name") (PVar "root"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "root")) (EVar "acc")))) (EVar "omEmpty")) (EApp (EVar "reverseL") (EApp (EVar "implHeadVarRoots") (EVar "implTvMap"))))) (DoLet false false (PVar "merged") (EApp (EApp (EVar "rootsMergedInto") (EVar "after")) (EVar "before"))) (DoExpr (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "headVarNarrowed") (EVar "merged")) (EVar "after"))) (EVar "before"))))))
(DTypeSig false "headVarNarrowed" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "HeadVarRoot")) (TyFun (TyTuple (TyCon "String") (TyCon "HeadVarRoot")) (TyCon "Bool")))))
(DFunDef false "headVarNarrowed" ((PVar "merged") (PVar "after") (PTuple (PVar "name") PWild)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "after")) (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PVar "root")) () (EApp (EApp (EVar "omHasKey") (EApp (EVar "headVarRootKey") (EVar "root"))) (EVar "merged")))))
(DTypeSig false "rootsMergedInto" (TyFun (TyApp (TyCon "OrdMap") (TyCon "HeadVarRoot")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "HeadVarRoot"))) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "rootsMergedInto" ((PVar "after") (PVar "before")) (ELetGroup ((lgb "note" (clause ((PTuple (PVar "sources") (PVar "merged")) (PTuple (PVar "name") (PVar "root0"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "after")) (arm (PCon "None") () (ETuple (EVar "sources") (EVar "merged"))) (arm (PCon "Some" (PVar "root")) () (EBlock (DoLet false false (PVar "key") (EApp (EVar "headVarRootKey") (EVar "root"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "sources")) (arm (PCon "None") () (ETuple (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "root0")) (EVar "sources")) (EVar "merged"))) (arm (PCon "Some" (PVar "source")) () (EIf (EBinOp "==" (EVar "source") (EVar "root0")) (ETuple (EVar "sources") (EVar "merged")) (ETuple (EVar "sources") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EVar "merged"))))))))))))) (EApp (EVar "snd") (EApp (EApp (EApp (EVar "fold") (EVar "note")) (ETuple (EVar "omEmpty") (EVar "omEmpty"))) (EVar "before")))))
(DTypeSig false "headVarRootKey" (TyFun (TyCon "HeadVarRoot") (TyCon "String")))
(DFunDef false "headVarRootKey" ((PCon "TypeVarRoot" (PVar "id"))) (EBinOp "++" (EBinOp "++" (ELit (LString "type ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "id")))) (ELit (LString ""))))
(DFunDef false "headVarRootKey" ((PCon "RowVarRoot" (PVar "id"))) (EBinOp "++" (EBinOp "++" (ELit (LString "row ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "id")))) (ELit (LString ""))))
(DTypeSig false "checkImplHeadRigidity" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "ImplBodySite") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "HeadVarRoot"))) (TyFun (TyCon "PinWatch") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))))))
(DFunDef false "checkImplHeadRigidity" ((PVar "mctx") (PVar "subject") (PVar "iface") (PVar "site") (PVar "before") (PVar "pins") (PVar "loc")) (EMatch (EApp (EApp (EVar "headVarsNarrowedBy") (EVar "before")) (EApp (EVar "implHeadVars") (EVar "site"))) (arm (PList) () (ELit LUnit)) (arm (PVar "narrowed") () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TImplTooSpecific")) (EApp (EApp (EApp (EVar "pinnedAt") (EVar "narrowed")) (EVar "pins")) (EVar "loc"))) (EApp (EApp (EApp (EVar "narrowsImplHeadMsg") (EVar "subject")) (EApp (EApp (EVar "partition") (ELam ((PVar "name")) (EApp (EApp (EVar "contains") (EVar "name")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "namedTypeRoots") (EVar "before")))))) (EVar "narrowed"))) (EApp (EApp (EVar "narrowedImplHead") (EFieldAccess (EApp (EApp (EVar "writtenIfaceHere") (EVar "mctx")) (EVar "iface")) "wiName")) (EVar "site")))))))
(DTypeSig false "checkMethodVarsEscaped" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyCon "MethodBodyInstance") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))))
(DFunDef false "checkMethodVarsEscaped" ((PVar "mctx") (PVar "subject") (PVar "mty") (PVar "inst") (PVar "loc")) (EMatch (EApp (EApp (EVar "escapedVariables") (EVar "mctx")) (EFieldAccess (EVar "inst") "mbiDeclared")) (arm (PList) () (EApp (EApp (EVar "closeDeclared") (EVar "mctx")) (EFieldAccess (EVar "inst") "mbiDeclared"))) (arm (PVar "escaped") () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TImplTooSpecific")) (EVar "loc")) (EApp (EApp (EApp (EVar "escapedMethodVarsMsg") (EVar "subject")) (EVar "mty")) (EVar "escaped"))))))
(DTypeSig false "checkHeadVarsEscaped" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "SigVars") (TyCon "Unit"))))))
(DFunDef false "checkHeadVarsEscaped" ((PVar "mctx") (PVar "iface") (PVar "implTvMap") (PVar "headSig")) (EBlock (DoLet false false (PVar "declared") (EApp (EApp (EVar "declaredVarMonos") (EVar "implTvMap")) (EVar "headSig"))) (DoExpr (EMatch (EApp (EApp (EVar "escapedVariables") (EVar "mctx")) (EVar "declared")) (arm (PList) () (EApp (EApp (EVar "closeDeclared") (EVar "mctx")) (EVar "declared"))) (arm (PVar "escaped") () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TImplTooSpecific")) (EFieldAccess (EVar "mctx") "mcLoc")) (EApp (EApp (EVar "escapedHeadVarsMsg") (EFieldAccess (EVar "iface") "irName")) (EVar "escaped"))))))))
(DTypeSig false "narrowedImplHead" (TyFun (TyCon "String") (TyFun (TyCon "ImplBodySite") (TyCon "String"))))
(DFunDef false "narrowedImplHead" ((PVar "iface") (PVar "site")) (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PVar "root"))) (EMatch (EVar "root") (arm (PCon "TypeVarRoot" (PVar "id")) () (ETuple (EVar "id") (EVar "n"))) (arm (PCon "RowVarRoot" (PVar "id")) () (ETuple (EApp (EVar "effvarNameKey") (EVar "id")) (EVar "n")))))) (EApp (EVar "implHeadVarRoots") (EApp (EVar "implHeadVars") (EVar "site"))))) (DoExpr (EApp (EApp (EVar "join") (ELit (LString " "))) (EBinOp "::" (ELit (LString "impl")) (EBinOp "::" (EVar "iface") (EApp (EApp (EApp (EApp (EVar "ppEach") (EApp (EVar "Ref") (EApp (EVar "typeNamesOf") (EVar "named")))) (EApp (EVar "Ref") (ELit (LInt 0)))) (ELit (LInt 3))) (EFieldAccess (EVar "site") "ibHeadMonos"))))))))
(DTypeSig false "checkImplHeadPrerequisites" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "ImplBodySite") (TyFun (TyCon "MethodBodyInstance") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyCon "Unit"))))))))))
(DFunDef false "checkImplHeadPrerequisites" ((PVar "mctx") (PVar "subject") (PVar "iface") (PVar "site") (PVar "inst") (PVar "mty") (PVar "addedObls") (PVar "addedCallObls")) (EMatch (EApp (EVar "implHeadTypeVarRoots") (EFieldAccess (EVar "site") "ibImplTvMap")) (arm (PList) () (ELit LUnit)) (arm (PVar "roots") () (EBlock (DoLet false false (PVar "givens") (EApp (EApp (EApp (EApp (EApp (EVar "implBodyGivens") (EVar "mctx")) (EVar "iface")) (EVar "site")) (EVar "inst")) (EVar "mty"))) (DoLet false false (PVar "methodIds") (EApp (EVar "sccProtectedSignatureIds") (EListLit (ETuple (ELit (LString "")) (EVar "mty") (EFieldAccess (EVar "inst") "mbiSurvivors"))))) (DoLet false false (PVar "goals") (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EVar "oblPredOf") (EFieldAccess (EVar "mctx") "mcGraph"))) (EVar "addedObls")) (EApp (EApp (EVar "flatMap") (EVar "callPredOf")) (EVar "addedCallObls")))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "g")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkImplHeadGoal") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "subject")) (EVar "roots")) (EVar "methodIds")) (EVar "givens")) (EVar "g")))) (ELit LUnit)) (EVar "goals")))))))
(DTypeSig false "checkImplHeadGoal" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc"))) (TyCon "Unit"))))))))
(DFunDef false "checkImplHeadGoal" ((PVar "sx") (PVar "subject") (PVar "roots") (PVar "methodIds") (PVar "givens") (PTuple (PVar "iface") (PVar "ds") (PVar "loc"))) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "normalize")) (EVar "ds"))) (DoLet false false (PVar "rootIds") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "roots"))) (DoExpr (EIf (EApp (EApp (EVar "any") (ELam ((PVar "i")) (EApp (EApp (EVar "elem") (EVar "i")) (EVar "rootIds")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (EBlock (DoLet false false (PVar "headIds") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EApp (EVar "intToString") (EApp (EVar "snd") (EVar "r"))))) (EVar "roots"))) (EVar "omEmpty"))) (DoLet false false (PVar "leaves") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "goalResiduals") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (EApp (EVar "reqWalkStart") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph"))) (EVar "headIds")) (ELam ((PVar "goal") (PVar "vector")) (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "givenAnswers") (EVar "goal")) (EVar "vector"))) (EVar "givens")))) (ELam ((PVar "goal") (PVar "vector")) (EBinOp "&&" (EApp (EApp (EApp (EVar "gateRefutes") (EFieldAccess (EVar "sx") "sxModule")) (EVar "goal")) (EVar "vector")) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "answeredOnlyByBindingHead") (EFieldAccess (EVar "sx") "sxModule")) (EVar "headIds")) (EVar "goal")) (EVar "vector")))))) (EVar "iface")) (EVar "args"))) (DoLet false false (PVar "ofMethod") (ELam ((PVar "leaf")) (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "methodIds")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EApp (EVar "snd") (EVar "leaf")))))) (DoLet false false (PVar "ofLocal") (ELam ((PVar "leaf")) (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph") "graphRun") "localAbs") "lasQuantified") "value")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EApp (EVar "snd") (EVar "leaf")))))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "leaf")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportImplHeadResidual") (EFieldAccess (EVar "sx") "sxModule")) (EVar "subject")) (EVar "roots")) (EVar "givens")) (EVar "loc")) (EVar "leaf")))) (ELit LUnit)) (EApp (EApp (EVar "filterList") (ELam ((PVar "leaf")) (EApp (EVar "not") (EBinOp "||" (EApp (EVar "ofMethod") (EVar "leaf")) (EApp (EVar "ofLocal") (EVar "leaf")))))) (EVar "leaves"))))) (ELit LUnit)))))
(DTypeSig false "methodBodyGivens" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "MethodBodyKind") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyCon "MethodBodyInstance") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))))))
(DFunDef false "methodBodyGivens" ((PVar "mctx") (PVar "iface") (PCon "ImplBody" (PVar "site")) PWild (PVar "mty") (PVar "inst")) (EApp (EApp (EApp (EApp (EApp (EVar "implBodyGivens") (EVar "mctx")) (EVar "iface")) (EVar "site")) (EVar "inst")) (EVar "mty")))
(DFunDef false "methodBodyGivens" ((PVar "mctx") (PVar "iface") (PCon "DefaultBody") (PVar "params") (PVar "mty") (PVar "inst")) (EApp (EApp (EVar "withKnownSupers") (EVar "mctx")) (EBinOp "::" (EApp (EApp (EApp (EVar "receiverSlot") (EVar "iface")) (EVar "params")) (EVar "inst")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "constraintPredicateSlot") (EVar "mctx")) (EFieldAccess (EVar "inst") "mbiSigVars")) (EFieldAccess (EVar "inst") "mbiNamedVars"))) (EApp (EVar "sigConstraintsOf") (EVar "mty"))))))
(DTypeSig false "implBodyGivens" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "ImplBodySite") (TyFun (TyCon "MethodBodyInstance") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))))))
(DFunDef false "implBodyGivens" ((PVar "mctx") (PVar "iface") (PVar "site") (PVar "inst") (PVar "mty")) (EBlock (DoLet false false (PVar "declared") (EBinOp "++" (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "requirePredicateSlot") (EVar "mctx")) (EFieldAccess (EVar "site") "ibHeadSig")) (EFieldAccess (EVar "site") "ibImplTvMap"))) (EFieldAccess (EVar "site") "ibRequires")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "constraintPredicateSlot") (EVar "mctx")) (EFieldAccess (EVar "inst") "mbiSigVars")) (EFieldAccess (EVar "inst") "mbiNamedVars"))) (EApp (EVar "sigConstraintsOf") (EVar "mty"))))) (DoExpr (EBinOp "::" (EApp (EApp (EVar "knownPredicateSlot") (EVar "iface")) (EFieldAccess (EVar "site") "ibHeadMonos")) (EApp (EApp (EVar "withKnownSupers") (EVar "mctx")) (EVar "declared"))))))
(DTypeSig false "requirePredicateSlot" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Require") (TyCon "PredicateSlot"))))))
(DFunDef false "requirePredicateSlot" ((PVar "mctx") (PVar "headSig") (PVar "implTvMap") (PRec "Require" ((rf "requireHead" (PVar "h")) (rf "requireArgs" (PVar "rargs")) (rf "requireOrigin" (PVar "o"))) false)) (EApp (EApp (EVar "knownPredicateSlot") (ERecordCreate "IfaceRef" ((fa "irName" (EVar "h")) (fa "irOrigin" (EVar "o"))))) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "headSig")) (EVar "implTvMap"))) (EVar "rargs"))))
(DTypeSig false "constraintPredicateSlot" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Constraint") (TyCon "PredicateSlot"))))))
(DFunDef false "constraintPredicateSlot" ((PVar "mctx") (PVar "sigVars") (PVar "tvs") (PRec "Constraint" ((rf "constraintHead" (PVar "h")) (rf "constraintArgs" (PVar "cargs")) (rf "constraintOrigin" (PVar "o"))) false)) (EApp (EApp (EVar "knownPredicateSlot") (ERecordCreate "IfaceRef" ((fa "irName" (EVar "h")) (fa "irOrigin" (EVar "o"))))) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "sigVars")) (EVar "tvs"))) (EVar "cargs"))))
(DTypeSig false "reportImplHeadResidual" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "Unit"))))))))
(DFunDef false "reportImplHeadResidual" ((PVar "mctx") (PVar "subject") (PVar "roots") (PVar "givens") (PVar "loc") (PTuple (PVar "iface") (PVar "args"))) (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (DoLet false false (PVar "headIds") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "roots"))) (DoLet false false (PVar "named") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (ETuple (EApp (EVar "snd") (EVar "p")) (EApp (EVar "fst") (EVar "p"))))) (EVar "roots"))) (DoLet false false (PVar "rendered") (EApp (EApp (EApp (EApp (EVar "ppEach") (EApp (EVar "Ref") (EApp (EVar "typeNamesOf") (EVar "named")))) (EApp (EVar "Ref") (ELit (LInt 0)))) (ELit (LInt 3))) (EVar "args"))) (DoLet false false (PVar "written") (EApp (EApp (EVar "writtenIfaceHere") (EVar "mctx")) (EVar "iface"))) (DoLet false false (PVar "pred") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "written") "wiName"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString " "))) (EVar "rendered")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "ids")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "headIds")))) (EVar "ids")))) (ELit LUnit) (EIf (EApp (EApp (EVar "allList") (ELam ((PVar "i")) (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "headIds")))) (EVar "ids")) (EBlock (DoLet false true (PVar "vectorOf") (ELam ((PVar "s")) (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EVar "s") "psArgs")))) (DoLet false false (PVar "stating") (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "slotHasTypes") (EVar "iface")) (EVar "args"))) (EVar "givens"))) (DoLet false false (PVar "msg") (EMatch (ETuple (EApp (EApp (EVar "map") (EVar "normalize")) (EVar "args")) (EVar "rendered")) (arm PWild ((GBool (EBinOp "&&" (EBinOp ">" (EApp (EVar "listLen") (EVar "stating")) (ELit (LInt 1))) (EApp (EApp (EVar "hasIndexOutside") (EApp (EApp (EVar "flatMap") (EVar "vectorOf")) (EVar "givens"))) (EVar "args"))))) (EApp (EApp (EApp (EApp (EVar "undecidedPredicateMsg") (EVar "subject")) (EVar "named")) (EFieldAccess (EVar "written") "wiName")) (EApp (EApp (EVar "map") (EVar "vectorOf")) (EApp (EApp (EVar "take") (ELit (LInt 2))) (EVar "stating"))))) (arm (PTuple (PList (PCon "TVar" PWild)) (PList (PVar "vname"))) () (EApp (EApp (EApp (EVar "undeclaredImplPrerequisiteMsg") (EVar "subject")) (EFieldAccess (EVar "written") "wiName")) (EVar "vname"))) (arm PWild () (EApp (EApp (EVar "undeclaredImplPredicateMsg") (EVar "subject")) (EVar "pred"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "pushNamingIface") (EVar "mctx")) (EVar "TImplMissingRequires")) (EVar "loc")) (EVar "written")) (EVar "msg")))) (EIf (EApp (EApp (EApp (EApp (EVar "answeredOnlyByBindingHead") (EVar "mctx")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EApp (EVar "intToString") (EApp (EVar "snd") (EVar "r"))))) (EVar "roots"))) (EVar "omEmpty"))) (EVar "iface")) (EVar "args")) (EBlock (DoLet false false (PVar "fixed") (EApp (EVar "dedup") (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EIf (EApp (EApp (EVar "containsI") (EApp (EVar "snd") (EVar "r"))) (EVar "ids")) (EListLit (EApp (EVar "fst") (EVar "r"))) (EListLit)))) (EVar "roots")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TImplMissingRequires")) (EVar "loc")) (EApp (EApp (EApp (EVar "implGoalFixesHeadMsg") (EVar "subject")) (EVar "pred")) (EVar "fixed"))))) (EIf (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "omEmpty")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args")))) (EApp (EApp (EApp (EApp (EVar "reportUndeterminedNoImpl") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "loc")) (ELit LUnit))))))))
(DTypeSig false "methodLevelConstraintMonos" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "methodLevelConstraintMonos" ((PVar "ifaceParams") (PVar "mty") (PVar "tvMap")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "name")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "tvMap")) (arm (PCon "Some" (PVar "m")) () (EListLit (EVar "m"))) (arm (PCon "None") () (EListLit))))) (EApp (EApp (EVar "methodLevelConstraintVarNames") (EVar "ifaceParams")) (EVar "mty"))))
(DTypeSig true "calleeNumObls" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "UObligation"))))))
(DFunDef false "calleeNumObls" ((PVar "mctx") (PVar "callN0") (PVar "dictN0")) (EBinOp "++" (EApp (EApp (EVar "numCallObls") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "callUOblsWindow") (EVar "mctx")) (EVar "callN0"))) (EApp (EApp (EVar "numDictObls") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "dictAppsSince") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "dictN0")))))
(DTypeSig true "numCallObls" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "UObligation")))))
(DFunDef false "numCallObls" ((PVar "_gctx") (PList)) (EListLit))
(DFunDef false "numCallObls" ((PVar "gctx") (PCons (PVar "o") (PVar "rest"))) (EMatch (ETuple (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName") (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o"))) (arm (PTuple (PLit (LString "Num")) (PList (PVar "mono"))) () (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkMethodOccObl") (EApp (EApp (EVar "builtinIfaceRef") (EVar "gctx")) (EVar "BNum"))) (EListLit (ELit (LString "a")))) (EApp (EVar "TyVar") (ELit (LString "a")))) (EVar "mono")) (EListLit)) (EVar "PNumLit")) (EFieldAccess (EVar "o") "loc")) (EFieldAccess (EVar "o") "uoScope")) (EApp (EApp (EVar "numCallObls") (EVar "gctx")) (EVar "rest")))) (arm PWild () (EApp (EApp (EVar "numCallObls") (EVar "gctx")) (EVar "rest")))))
(DTypeSig false "numDictObls" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "PendingDictApp")) (TyApp (TyCon "List") (TyCon "UObligation")))))
(DFunDef false "numDictObls" ((PVar "_gctx") (PList)) (EListLit))
(DFunDef false "numDictObls" ((PVar "gctx") (PCons (PVar "app") (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PVar "p")) (EIf (EBinOp "==" (EApp (EVar "fst") (EVar "p")) (ELit (LString "Num"))) (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkMethodOccObl") (EApp (EApp (EVar "builtinIfaceRef") (EVar "gctx")) (EVar "BNum"))) (EListLit (ELit (LString "a")))) (EApp (EVar "TyVar") (ELit (LString "a")))) (EApp (EVar "snd") (EVar "p"))) (EListLit)) (EVar "PNumLit")) (EFieldAccess (EVar "app") "pdaLoc")) (EFieldAccess (EVar "app") "pdaScope"))) (EListLit)))) (EApp (EApp (EVar "zip") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EFieldAccess (EVar "i") "irName"))) (EFieldAccess (EVar "app") "pdaIfaces"))) (EFieldAccess (EVar "app") "pdaMonos"))) (EApp (EApp (EVar "numDictObls") (EVar "gctx")) (EVar "rest"))))
(DTypeSig true "checkImplOrphans" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "ImplEnv") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "checkImplOrphans" ((PVar "mctx") (PVar "mid") (PVar "env") (PVar "cur")) (EBlock (DoLet false false (PVar "increments") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "config") "value") "tcIncrements")) (DoLet false true (PVar "increment") (ELam ((PVar "other")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "increments")) (EApp (EApp (EVar "omHasKey") (EVar "other")) (EVar "increments"))))) (DoLet false false (PVar "sc") (EApp (EVar "kindScopeOf") (EVar "mctx"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EApp (EVar "orphanRowCheck") (EVar "mctx")) (EVar "increment")) (EApp (EApp (EVar "implOwnerOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "mid")))) (EApp (EApp (EVar "filterList") (ELam ((PVar "row")) (EBlock (DoLet false false (PTuple (PVar "iface") (PVar "tys") PWild) (EApp (EVar "ieRowTriple") (EVar "row"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "ifaceTakes") (EVar "sc")) (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName")) (EApp (EVar "listLen") (EVar "tys"))))))) (EApp (EApp (EVar "ieRowsOwnedBy") (EVar "cur")) (EVar "env")))))))
(DTypeSig false "implOwnerOf" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyCon "ImplOwner"))))
(DFunDef false "implOwnerOf" ((PVar "gctx") (PVar "mid")) (EBlock (DoLet false false (PVar "config") (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value")) (DoLet false false (PVar "owned") (EIf (EBinOp "==" (EVar "mid") (ELit (LString "__user__"))) (EFieldAccess (EVar "config") "tcFlatEntryIsStdlib") (EBinOp "||" (EBinOp "==" (EVar "mid") (EVar "preludeModuleId")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "config") "tcStdlibOwned"))))) (DoExpr (EIf (EVar "owned") (EApp (EVar "StdlibModule") (EVar "mid")) (EApp (EVar "UserModule") (EVar "mid"))))))
(DTypeSig false "orphanRowCheck" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "ImplOwner") (TyFun (TyCon "ImplRow") (TyCon "Unit"))))))
(DFunDef false "orphanRowCheck" ((PVar "mctx") (PVar "increment") (PVar "owner") (PVar "row")) (EBlock (DoLet false false (PTuple (PVar "iface") (PVar "tys") PWild) (EApp (EVar "ieRowTriple") (EVar "row"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "implPlacementAmong") (EVar "increment")) (EVar "owner")) (EVar "iface")) (EVar "tys")) (arm (PCon "Orphan" PWild) ((GBool (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "openedHead") (EVar "mctx")) (EVar "iface")) (EVar "tys"))))) (ELit LUnit)) (arm (PCon "Orphan" (PVar "homes")) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TOrphanImpl")) (EApp (EVar "ieRowLoc") (EVar "row"))) (EApp (EApp (EApp (EVar "orphanImplMsg") (EFieldAccess (EVar "iface") "irName")) (EApp (EVar "orphanHeadText") (EVar "tys"))) (EVar "homes")))) (arm PWild () (ELit LUnit))))))
(DTypeSig false "orphanHeadText" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "String")))
(DFunDef false "orphanHeadText" ((PList (PVar "t"))) (EApp (EVar "ppTy") (EVar "t")))
(DFunDef false "orphanHeadText" ((PVar "tys")) (EApp (EApp (EVar "join") (ELit (LString " "))) (EApp (EApp (EVar "map") (EVar "ppTyAtom")) (EVar "tys"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_scheme") ((mem "instantiateMethodTracked" false))))
(DUse false (UseGroup ("types" "impl_orphan") ((mem "ImplOwner" true) (mem "ImplPlacement" true) (mem "implPlacementAmong" false))))
(DUse false (UseGroup ("types" "tc_decls_kinds") ((mem "kindScopeOf" false) (mem "ifaceTakes" false) (mem "KindScope" false) (mem "reportWrittenKinds" false) (mem "reportIfaceArity" false) (mem "recoveredScope" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "PinWatch" true) (mem "SigVars" true) (mem "BuiltinClass" true) (mem "CohSweep" true) (mem "DeclaringBinder" true) (mem "DynCtx" true) (mem "WrittenContext" true) (mem "GrantBinder" true) (mem "HeadVarRoot" true) (mem "ImplBodySite" true) (mem "Kind" true) (mem "MethodBodyCheck" true) (mem "MethodBodyInstance" true) (mem "MethodBodyKind" true) (mem "MStep" true) (mem "NumBoundary" true) (mem "NumBoundaryDisposition" true) (mem "NumGuard" true) (mem "PredicateSlot" true) (mem "PredicateSlotArgs" true) (mem "MethodInstantiationSubst" false) (mem "Provenance" true) (mem "ScopedImplMethod" true) (mem "SiteCtx" true) (mem "TcEnv" true) (mem "UObligation" true) (mem "CeRow" false) (mem "ClassEnv" false) (mem "CohImpl" true) (mem "CohScan" true) (mem "GraphCtx" false) (mem "ImplEnv" false) (mem "ImplRow" true) (mem "ModuleCtx" false) (mem "PendingDictApp" false) (mem "siteFor" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "allArrowEffs" false) (mem "allConcreteHeads" false) (mem "anyConcreteHead" false) (mem "anyContainsI" false) (mem "anyMember" false) (mem "authCellsIn" false) (mem "authvarIdOf" false) (mem "authOrderIn" false) (mem "authOrderRow" false) (mem "cohEqMono" false) (mem "cohCommonInstance" false) (mem "cohOverlap" false) (mem "cohPpPair" false) (mem "containsI" false) (mem "dedupI" false) (mem "effvarIdOf" false) (mem "hasDupI" false) (mem "headVarRootOf" false) (mem "instantiateNamedMonos" false) (mem "isUnboundTvar" false) (mem "matchOneSided" false) (mem "monoRootIdSet" false) (mem "monoTyvarId" false) (mem "monoTyvarIds" false) (mem "monoUnboundIds" false) (mem "peelQual" false) (mem "sigTvarIds" false) (mem "tyAppSpine" false) (mem "tyvarId" false) (mem "tyVarNames" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "backticked" false) (mem "cohCrossModuleMsg" false) (mem "cohIncomparableHelp" false) (mem "cohUnrelatedMsg" false) (mem "cohOverlapMsg" false) (mem "cohPreludeOverlapMsg" false) (mem "collapsesTyvarsMsg" false) (mem "derivableIface" false) (mem "escapedHeadVarsMsg" false) (mem "escapedMethodVarsMsg" false) (mem "implGoalFixesHeadMsg" false) (mem "implHeadIndexMsg" false) (mem "implHeadQualifierMsg" false) (mem "implKindMismatchMsg" false) (mem "implTupleHeadKindMsg" false) (mem "methodBodyLaunderMsg" false) (mem "methodBodySubject" false) (mem "missingImplMethodMsg" false) (mem "narrowsImplHeadMsg" false) (mem "pinsTyvarMsg" false) (mem "superContextNoImplMsg" false) (mem "superContextUndeclaredMsg" false) (mem "undecidedPredicateMsg" false) (mem "undeclaredImplPredicateMsg" false) (mem "undeclaredImplPrerequisiteMsg" false) (mem "orphanImplMsg" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "callUOblsWindow" false) (mem "currentScopeStore" false) (mem "defaultReceiverOrdinal" false) (mem "dynAtIfSome" false) (mem "dynJudging" false) (mem "envAtIfSome" false) (mem "mctxAtIfSome" false) (mem "wMark" false) (mem "wPushAll" false) (mem "wRestore" false) (mem "wSnapshot" false) (mem "wWindow" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "aliasRow" false) (mem "moduleReaches" false) (mem "appliedKinds" false) (mem "tabNameLookup" false) (mem "builtinIfaceRef" false) (mem "ceLookupAt" false) (mem "ceMethodTyAt" false) (mem "ceRequiredAt" false) (mem "ceRowIfaceName" false) (mem "ceRowLoc" false) (mem "ceRowMethods" false) (mem "ceRowsOwnedBy" false) (mem "ceRowSupers" false) (mem "ceRowTyparams" false) (mem "ceSlotKindsAt" false) (mem "kindOfParams" false) (mem "declGradedScope" false) (mem "kindIsIndex" false) (mem "extendVars" false) (mem "ieRowIface" false) (mem "sameIfaceDecl" false) (mem "ieRowInst" false) (mem "ieRowLoc" false) (mem "ieRowOrd" false) (mem "ieRowsAll" false) (mem "ieRowsOwnedBy" false) (mem "ieRowTriple" false) (mem "ieScopedFor" false) (mem "ifaceTabKey" false) (mem "instRefMid" false) (mem "methodLevelConstraintVarNames" false) (mem "openedHead" false) (mem "removeAllS" false) (mem "tyTabKey" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "erredDuring" false) (mem "pushNamingIface" false) (mem "pushTypeError" false) (mem "pushTypeErrorAt" false) (mem "pushTypeErrorOnceAt" false) (mem "pushTypeErrorOncePerSite" false) (mem "writtenIfaceHere" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "openScope" false) (mem "captureScope" false) (mem "closeScope" false) (mem "enterLevel" false) (mem "closeDeclared" false) (mem "escapedVariables" false) (mem "exitLevel" false) (mem "freshTvMap" false) (mem "poisonVars" false) (mem "resolvePendingJoins" false) (mem "rowInto" false) (mem "settlePatLitsDeclared" false) (mem "unifyInto" false))))
(DUse false (UseGroup ("types" "tc_decls_types") ((mem "bindingForceFromAst" false) (mem "fromAstTypeE" false) (mem "kindsEq" false) (mem "refuseImplHeadRows" false) (mem "reportMixedVariables" false) (mem "rowArgNamesIn" false) (mem "sigConstraintsOf" false))))
(DUse false (UseGroup ("types" "tc_decls") ((mem "declaredVarMonos" false) (mem "implHeadScope" false) (mem "methodSchemesPure" false) (mem "sigToSchemeTvsIn" false) (mem "signatureNames" false) (mem "sigVarsForWith" false) (mem "tyConNamesInTy" false))))
(DUse false (UseGroup ("types" "tc_solve_givens") ((mem "givenAnswers" false) (mem "hasIndexOutside" false) (mem "predicateSlotKnownArgs" false) (mem "slotHasTypes" false) (mem "knownPredicateSlot" false) (mem "methodLevelPredicateSlots" false) (mem "predicateSlotKnownSupers" false) (mem "publishMethodPredGivens" false) (mem "registerSlotPredGivens" false))))
(DUse false (UseGroup ("types" "tc_solve_entail") ((mem "goalCandidates" false) (mem "goalRows" false) (mem "reqWalkEnter" false) (mem "reqWalkStart" false) (mem "superParamsOf" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "answeredOnlyByBindingHead" false) (mem "dictAppsSince" false) (mem "goalsMark" false) (mem "improveByUniqueImpl" false) (mem "settleDeterminedReads" false) (mem "declaredHeadInstance" false) (mem "declaredRowHolds" false) (mem "DeclaredHeadInstance" true) (mem "solvedOnWalk" false) (mem "uOblArgs" false))))
(DUse false (UseGroup ("types" "tc_solve_check") ((mem "callOblsWindow" false) (mem "callPredOf" false) (mem "checkWrittenContext" false) (mem "finalizeNumBoundary" false) (mem "gateRefutes" false) (mem "goalResiduals" false) (mem "holdDeferredGoals" false) (mem "withKnownSupers" false) (mem "numConstrainedIds" false) (mem "oblPredOf" false) (mem "registerImplRequires" false) (mem "rejectUndeterminedVectors" false) (mem "rejectWithheldAmbiguity" false) (mem "reportUndeterminedNoImpl" false) (mem "reqWalkReported" false))))
(DUse false (UseGroup ("types" "tc_effects") ((mem "DeclaredBy" true) (mem "DeclaredContract" true) (mem "EffectContract" false) (mem "beginEffectContract" false) (mem "checkMethodEffVarRigidity" false) (mem "eagerIndexOnlyVars" false) (mem "finishEffectContract" false) (mem "indexOnlyEffVars" false) (mem "launderEscapeFromLog" false) (mem "performSiteIn" false))))
(DUse false (UseGroup ("types" "tc_grants") ((mem "markSourceless" false) (mem "methodGrantOf" false) (mem "ownTailIds" false) (mem "recordClauseFileBound" false) (mem "recordFileBound" false))))
(DUse false (UseGroup ("types" "tc_occurrence") ((mem "mkMethodOccObl" false) (mem "noteDeclaration" false))))
(DUse false (UseGroup ("types" "tc_groups") ((mem "determineGoals" false) (mem "nestedRequireGoals" false) (mem "sccProtectedSignatureIds" false))))
(DUse false (UseGroup ("types" "tc_infer") ((mem "declareRigidVars" false) (mem "inferBindingChecked" false) (mem "valueSpanLoc" false))))
(DUse false (UseGroup ("types" "scopes") ((mem "DefaultBodyIdentity" true) (mem "ScopeOwner" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "implIfaceLoc" false) (mem "ImplSource" true) (mem "Constraint" true) (mem "Decl" true) (mem "Expr" true) (mem "FunClause" true) (mem "IfaceMethod" true) (mem "ImplMethod" true) (mem "Loc" true) (mem "MethodDefault" true) (mem "Pat" true) (mem "Require" true) (mem "Super" true) (mem "TabKey" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "firstTyLoc" false) (mem "firstTyLocList" false) (mem "implMethodName" false) (mem "orElseLoc" false) (mem "sameTyConHead" false))))
(DUse false (UseGroup ("types" "repr") ((mem "TypeNames" false) (mem "typeNamesOf" false) (mem "effvarNameKey" false) (mem "IfaceRef" true) (mem "Mono" true) (mem "binderBound" false) (mem "lookupAssocI" false) (mem "normalize" false) (mem "ppEach" false) (mem "ppTy" false) (mem "ppTyAtom" false) (mem "qualifiedIfaceLabel" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" true) (mem "Behind" true))))
(DUse false (UseGroup ("support" "util") ((mem "preludeModuleId" false) (mem "allList" false) (mem "anyList" false) (mem "contains" false) (mem "dedup" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "reverseL" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "get" false) (mem "indexed" false) (mem "partition" false) (mem "range" false) (mem "reverse" false) (mem "zip" false) (mem "take" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "boundAuthvar" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" true) (mem "effrowNorm" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "exprSpanLoc" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "firstExprLoc" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "ifaceWordOf" false))))
(DUse false (UseGroup ("types" "superclass") ((mem "lookupPos" false) (mem "mapAll" false) (mem "superIfaceRef" false))))
(DUse false (UseGroup ("types" "registry") ((mem "regKeyOfTab" false))))
(DUse false (UseAlias ("types" "scopes") "Scopes"))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "checkGradedImplHeads" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindScope") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit")))))))
(DFunDef false "checkGradedImplHeads" ((PVar "mctx") (PVar "sc") (PVar "ce") (PVar "cur") (PVar "prog")) (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EApp (EVar "checkGradedImplHeadDecl") (EVar "mctx")) (EVar "sc")) (EVar "ce")) (EVar "cur"))) (EVar "prog")))
(DTypeSig false "checkGradedImplHeadDecl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindScope") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "Decl") (TyCon "Unit")))))))
(DFunDef false "checkGradedImplHeadDecl" ((PVar "mctx") (PVar "sc") (PVar "ce") (PVar "cur") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "reqs" None) (rf "implOrigin" (PVar "o")) (rf "implSource" None)) true)) (EBlock (DoLet false false (PVar "site") (EApp (EVar "implIfaceLoc") (EVar "implSource"))) (DoLet false false (PVar "wellFormed") (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "requireArityWrong") (EVar "mctx")) (EVar "sc")) (EVar "r"))))) (EVar "reqs"))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportIfaceArity") (EVar "mctx")) (EVar "sc")) (EVar "o")) (EVar "iface")) (EVar "site")) (EApp (EVar "listLen") (EVar "tys"))) (ELit LUnit) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkImplHeadKinds") (EVar "mctx")) (EVar "sc")) (EVar "ce")) (EVar "cur")) (ERecordCreate "IfaceRef" ((fa "irName" (EVar "iface")) (fa "irOrigin" (EVar "o"))))) (EVar "site")) (EVar "tys")) (EVar "wellFormed")))))) (clause (PWild) (ELit LUnit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "checkImplHeadKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindScope") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyCon "Unit"))))))))))
(DFunDef false "checkImplHeadKinds" ((PVar "mctx") (PVar "sc") (PVar "ce") (PVar "cur") (PRec "IfaceRef" ((rf "irName" (PVar "iface")) (rf "irOrigin" (PVar "o"))) false) (PVar "site") (PVar "tys") (PVar "reqs")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkGradedImplTys") (EVar "mctx")) (EVar "ce")) (EVar "cur")) (EVar "o")) (EVar "iface")) (ELit (LInt 0))) (EVar "tys"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "reportMixedVariables") (EVar "mctx")) (EListLit)) (EVar "site")) (EBinOp "++" (EVar "tys") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "requireArgs"))) (EVar "reqs"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "reportWrittenKinds") (EVar "mctx")) (EVar "sc")) (EListLit)) (EVar "site")) (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "implSlotKinds") (EVar "ce")) (EVar "cur")) (EVar "o")) (EVar "iface")) (ELit (LInt 0))) (EVar "tys")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "requireSlotKinds") (EVar "sc"))) (EVar "reqs")))))))
(DTypeSig false "requireArityWrong" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindScope") (TyFun (TyCon "Require") (TyCon "Bool")))))
(DFunDef false "requireArityWrong" ((PVar "mctx") (PVar "sc") (PRec "Require" ((rf "requireHead" (PVar "n")) (rf "requireArgs" (PVar "args")) (rf "requireOrigin" (PVar "o")) (rf "requireLoc" (PVar "loc"))) false)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportIfaceArity") (EVar "mctx")) (EVar "sc")) (EVar "o")) (EVar "n")) (EVar "loc")) (EApp (EVar "listLen") (EVar "args"))))
(DTypeSig false "implSlotKinds" (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Kind")) (TyCon "Ty"))))))))))
(DFunDef false "implSlotKinds" ((PVar "ce") (PVar "cur") (PVar "o") (PVar "iface") (PVar "i0") (PVar "tys0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "i") (PCons (PVar "t") (PVar "rest"))) (EBinOp "::" (ETuple (EApp (EApp (EMethodRef "map") (EVar "kindOfParams")) (EApp (EApp (EApp (EApp (EVar "ceSlotKindsAt") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EVar "o")) (EVar "iface")))) (EVar "cur")) (EVar "i")) (EVar "ce"))) (EVar "t")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "tys0"))))
(DTypeSig false "requireSlotKinds" (TyFun (TyCon "KindScope") (TyFun (TyCon "Require") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Kind")) (TyCon "Ty"))))))
(DFunDef false "requireSlotKinds" ((PVar "sc") (PRec "Require" ((rf "requireHead" (PVar "n")) (rf "requireOrigin" (PVar "o")) (rf "requireArgs" (PVar "args"))) false)) (EApp (EApp (EVar "slotKindsFor") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EFieldAccess (EVar "sc") "ksIfaces") (EVar "o")) (EVar "n")))) (EVar "args")))
(DTypeSig false "slotKindsFor" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Kind")) (TyCon "Ty"))))))
(DFunDef false "slotKindsFor" (PWild (PList)) (EListLit))
(DFunDef false "slotKindsFor" ((PCons (PVar "k") (PVar "ks")) (PCons (PVar "t") (PVar "ts"))) (EBinOp "::" (ETuple (EApp (EVar "Some") (EVar "k")) (EVar "t")) (EApp (EApp (EVar "slotKindsFor") (EVar "ks")) (EVar "ts"))))
(DFunDef false "slotKindsFor" ((PList) (PCons (PVar "t") (PVar "ts"))) (EBinOp "::" (ETuple (EVar "None") (EVar "t")) (EApp (EApp (EVar "slotKindsFor") (EListLit)) (EVar "ts"))))
(DTypeSig false "checkGradedImplTys" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Unit")))))))))
(DFunDef false "checkGradedImplTys" ((PVar "mctx") (PVar "ce") (PVar "cur") (PVar "o") (PVar "iface") (PVar "i0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ELit LUnit)) (clause ((PVar "i") (PCons (PVar "t") (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "ceSlotKindsAt") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EVar "o")) (EVar "iface")))) (EVar "cur")) (EVar "i")) (EVar "ce")) (arm (PCon "Some" (PVar "want")) ((GBool (EApp (EApp (EVar "anyList") (EVar "kindIsIndex")) (EVar "want")))) (EApp (EApp (EApp (EApp (EVar "checkGradedImplHead") (EVar "mctx")) (EVar "iface")) (EVar "t")) (EVar "want"))) (arm PWild () (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "xs0"))))
(DTypeSig false "checkGradedImplHead" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "Unit"))))))
(DFunDef false "checkGradedImplHead" ((PVar "mctx") (PVar "iface") (PVar "t") (PVar "want")) (EMatch (EApp (EVar "tyAppSpine") (EVar "t")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConLoc" (PVar "loc")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "applied")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkGradedImplHeadCon") (EVar "mctx")) (EVar "iface")) (EVar "o")) (EVar "n")) (EVar "loc")) (EApp (EVar "listLen") (EVar "applied"))) (EVar "want"))) (arm (PTuple (PCon "TyTuple" (PVar "ts")) PWild) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TImplKindMismatch")) (EApp (EVar "firstTyLocList") (EVar "ts"))) (EApp (EApp (EApp (EVar "implTupleHeadKindMsg") (EVar "iface")) (EApp (EVar "listLen") (EVar "ts"))) (EVar "want")))) (arm PWild () (ELit LUnit))))
(DTypeSig false "checkGradedImplHeadCon" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "Unit")))))))))
(DFunDef false "checkGradedImplHeadCon" ((PVar "mctx") (PVar "iface") (PVar "o") (PVar "n") (PVar "loc") (PVar "nApplied") (PVar "want")) (EMatch (EApp (EApp (EApp (EApp (EVar "headRemainingKinds") (EVar "mctx")) (EVar "o")) (EVar "n")) (EVar "nApplied")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "got")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkGradedImplHeadKinds") (EVar "mctx")) (EVar "iface")) (EVar "n")) (EVar "loc")) (EVar "nApplied")) (EVar "want")) (EVar "got")))))
(DTypeSig false "headRemainingKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "headRemainingKinds" ((PVar "mctx") (PVar "o") (PVar "n") (PVar "nApplied")) (ELetGroup ((lgb "key" (clause () (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))))) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "aliasRow") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value")) (EVar "key"))) (EVar "None") (EIf (EVar "otherwise") (EApp (EApp (EMethodRef "map") (EApp (EVar "drop") (EVar "nApplied"))) (EApp (EApp (EVar "tabNameLookup") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (EVar "key"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "checkGradedImplHeadKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "Unit")))))))))
(DFunDef false "checkGradedImplHeadKinds" ((PVar "mctx") (PVar "iface") (PVar "n") (PVar "loc") (PVar "nApplied") (PVar "want") (PVar "got")) (EIf (EApp (EApp (EVar "kindsEq") (EVar "got")) (EVar "want")) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TImplKindMismatch")) (EVar "loc")) (EApp (EApp (EApp (EApp (EApp (EVar "implKindMismatchMsg") (EVar "iface")) (EVar "n")) (EVar "nApplied")) (EVar "want")) (EVar "got"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "registerMethodBodyGrants" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "MethodBodyInstance") (TyFun (TyCon "ScopeId") (TyCon "Unit"))))))))
(DFunDef false "registerMethodBodyGrants" ((PVar "gctx") (PVar "iface") (PVar "mname") (PVar "heads") (PVar "inst") (PCon "ScopeId" (PVar "sid"))) (EBlock (DoLet false false (PVar "headIds") (EApp (EVar "IdMap.keys") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "h")) (EApp (EApp (EVar "authCellsIn") (EVar "h")) (EVar "acc")))) (EVar "Map.empty")) (EVar "heads")))) (DoExpr (EApp (EApp (EVar "markSourceless") (EVar "gctx")) (EVar "headIds"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "methodGrantOf") (EVar "gctx")) (EApp (EApp (EVar "ifaceWordOf") (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName"))) (EVar "mname")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "mg")) () (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "headIds"))))) (EApp (EVar "reverse") (EApp (EApp (EVar "authOrderRow") (EFieldAccess (EVar "inst") "mbiContractForce")) (EApp (EApp (EVar "authOrderIn") (EFieldAccess (EVar "inst") "mbiExpected")) (EListLit)))))) (DoLet false false (PVar "ownTails") (EApp (EApp (EVar "ownTailIds") (EVar "heads")) (EFieldAccess (EVar "inst") "mbiExpected"))) (DoLet false false (PVar "ids") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EApp (EVar "optionOr") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EApp (EVar "get") (EVar "k")) (EVar "own"))))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EApp (EVar "listLen") (EFieldAccess (EVar "mg") "mgNames")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EApp (EVar "optionOr") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EApp (EVar "get") (EVar "k")) (EVar "ownTails"))))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EFieldAccess (EVar "mg") "mgTails"))))) (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "grants")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "gsBodies")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "sid")) (EApp (EApp (EVar "BodyGrantBinder") (EVar "mname")) (EVar "ids"))) (EFieldAccess (EFieldAccess (EVar "st") "gsBodies") "value"))))))))))
(DTypeSig false "numChannelRootSet" (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "numChannelRootSet" ((PVar "obls") (PVar "channels")) (EBlock (DoLet false false (PVar "channelIds") (EApp (EVar "monoRootIdSet") (EVar "channels"))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterList") (ELam ((PVar "name")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "channelIds")))) (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EApp (EVar "dedupI") (EApp (EVar "numConstrainedIds") (EVar "obls")))))) (EVar "omEmpty")))))
(DTypeSig false "cohFreshTys" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "cohFreshTys" ((PVar "mctx") (PVar "tys")) (EMatch (EApp (EApp (EVar "implHeadMonos") (EVar "mctx")) (EVar "tys")) (arm (PTuple PWild PWild (PVar "heads")) () (EVar "heads"))))
(DTypeSig false "implHeadMonos" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyCon "SigVars") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "implHeadMonos" ((PVar "mctx") (PVar "tys")) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "checkImplHeadIndices") (EVar "mctx"))) (EVar "tys"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "checkImplHeadQualifiers") (EVar "mctx"))) (EVar "tys"))) (DoExpr (EApp (EApp (EVar "implHeadScope") (EVar "mctx")) (EVar "tys")))))
(DTypeSig false "checkImplHeadIndices" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Unit"))))
(DFunDef false "checkImplHeadIndices" ((PVar "mctx") (PCon "TyApp" (PVar "a") (PVar "b"))) (EMatch (EApp (EVar "tyAppSpine") (EApp (EApp (EVar "TyApp") (EVar "a")) (EVar "b"))) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "checkHeadIndexSlots") (EVar "mctx")) (EVar "o")) (EVar "n")) (EVar "args"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "checkImplHeadIndices") (EVar "mctx"))) (EVar "args"))))) (arm (PTuple (PVar "hd") (PVar "args")) () (EBlock (DoExpr (EApp (EApp (EVar "checkImplHeadIndices") (EVar "mctx")) (EVar "hd"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "checkImplHeadIndices") (EVar "mctx"))) (EVar "args")))))))
(DFunDef false "checkImplHeadIndices" ((PVar "mctx") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EVar "checkImplHeadIndices") (EVar "mctx")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "checkImplHeadIndices") (EVar "mctx")) (EVar "b")))))
(DFunDef false "checkImplHeadIndices" ((PVar "mctx") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "each") (EApp (EVar "checkImplHeadIndices") (EVar "mctx"))) (EVar "ts")))
(DFunDef false "checkImplHeadIndices" ((PVar "mctx") (POr (PCon "TyEffect" PWild PWild (PVar "t")) (PCon "TyConstrained" PWild (PVar "t")) (PCon "TyNamed" PWild (PVar "t") PWild) (PCon "TyQual" (PVar "t") PWild PWild))) (EApp (EApp (EVar "checkImplHeadIndices") (EVar "mctx")) (EVar "t")))
(DFunDef false "checkImplHeadIndices" ((PVar "_mctx") (POr (PCon "TyVar" PWild) (PRec "TyCon" ((rf "tyConName" PWild)) false) (PCon "TyAuth" PWild PWild) (PCon "TyRow" PWild PWild PWild))) (ELit LUnit))
(DTypeSig false "checkHeadIndexSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Unit"))))))
(DFunDef false "checkHeadIndexSlots" ((PVar "mctx") (PVar "o") (PVar "n") (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "appliedKinds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (EVar "args")) (arm (PCon "Some" (PVar "kinds")) () (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "ka")) (EMatch (EVar "ka") (arm (PTuple (PCon "KAuth" PWild PWild) (PCon "TyAuth" (PVar "ps") (PVar "loc"))) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TAuthorityKind")) (EVar "loc")) (EApp (EApp (EVar "implHeadIndexMsg") (EVar "n")) (EApp (EVar "ppTy") (EApp (EApp (EVar "TyAuth") (EVar "ps")) (EVar "loc")))))) (arm PWild () (ELit LUnit))))) (ELit LUnit)) (EApp (EApp (EVar "zip") (EVar "kinds")) (EVar "args")))) (arm PWild () (ELit LUnit))))
(DTypeSig false "checkImplHeadQualifiers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Unit"))))
(DFunDef false "checkImplHeadQualifiers" ((PVar "mctx") (PCon "TyQual" (PVar "inner") (PVar "terms") (PVar "loc"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TAuthorityKind")) (EVar "loc")) (EApp (EVar "implHeadQualifierMsg") (EApp (EVar "ppTy") (EApp (EApp (EApp (EVar "TyQual") (EVar "inner")) (EVar "terms")) (EVar "loc")))))) (DoExpr (EApp (EApp (EVar "checkImplHeadQualifiers") (EVar "mctx")) (EVar "inner")))))
(DFunDef false "checkImplHeadQualifiers" ((PVar "mctx") (PCon "TyApp" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EVar "checkImplHeadQualifiers") (EVar "mctx")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "checkImplHeadQualifiers") (EVar "mctx")) (EVar "b")))))
(DFunDef false "checkImplHeadQualifiers" ((PVar "mctx") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EVar "checkImplHeadQualifiers") (EVar "mctx")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "checkImplHeadQualifiers") (EVar "mctx")) (EVar "b")))))
(DFunDef false "checkImplHeadQualifiers" ((PVar "mctx") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "each") (EApp (EVar "checkImplHeadQualifiers") (EVar "mctx"))) (EVar "ts")))
(DFunDef false "checkImplHeadQualifiers" ((PVar "mctx") (POr (PCon "TyEffect" PWild PWild (PVar "t")) (PCon "TyConstrained" PWild (PVar "t")) (PCon "TyNamed" PWild (PVar "t") PWild))) (EApp (EApp (EVar "checkImplHeadQualifiers") (EVar "mctx")) (EVar "t")))
(DFunDef false "checkImplHeadQualifiers" ((PVar "_mctx") (POr (PCon "TyVar" PWild) (PRec "TyCon" ((rf "tyConName" PWild)) false) (PCon "TyAuth" PWild PWild) (PCon "TyRow" PWild PWild PWild))) (ELit LUnit))
(DTypeSig false "cohImplOfRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplRow") (TyCon "CohImpl"))))
(DFunDef false "cohImplOfRow" ((PVar "mctx") (PVar "r")) (EMatch (EApp (EVar "ieRowTriple") (EVar "r")) (arm (PTuple (PVar "ir") (PVar "tys") PWild) () (EApp (EApp (EApp (EApp (EVar "CohImpl") (EVar "ir")) (EApp (EApp (EVar "cohFreshTys") (EVar "mctx")) (EVar "tys"))) (EApp (EVar "instRefMid") (EApp (EVar "ieRowInst") (EVar "r")))) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLocList") (EVar "tys"))) (EApp (EVar "ieRowLoc") (EVar "r")))))))
(DTypeSig false "cohPreludeOrd" (TyCon "Int"))
(DFunDef false "cohPreludeOrd" () (ELit (LInt 0)))
(DTypeSig false "cohPreludeRows" (TyFun (TyCon "ImplEnv") (TyApp (TyCon "List") (TyCon "ImplRow"))))
(DFunDef false "cohPreludeRows" ((PVar "env")) (EApp (EApp (EVar "ieRowsOwnedBy") (EVar "cohPreludeOrd")) (EVar "env")))
(DTypeSig false "cohRowsOf" (TyFun (TyCon "ImplEnv") (TyApp (TyCon "List") (TyCon "ImplRow"))))
(DFunDef false "cohRowsOf" ((PVar "env")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EBinOp "/=" (EApp (EVar "ieRowOrd") (EVar "r")) (EVar "cohPreludeOrd")))) (EApp (EVar "ieRowsAll") (EVar "env"))))
(DTypeSig false "cohRowsOwnedBy" (TyFun (TyCon "Int") (TyFun (TyCon "ImplEnv") (TyApp (TyCon "List") (TyCon "ImplRow")))))
(DFunDef false "cohRowsOwnedBy" ((PVar "cur") (PVar "env")) (EIf (EBinOp "==" (EVar "cur") (EVar "cohPreludeOrd")) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EVar "ieRowsOwnedBy") (EVar "cur")) (EVar "env")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "cohSubsumes" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "cohSubsumes" ((PVar "general") (PVar "specific")) (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "general")) (EApp (EVar "listLen") (EVar "specific"))) (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EApp (EVar "matchOneSided") (EVar "cohStep")) (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "==" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "cohEqMono")) (EApp (EApp (EVar "zip") (EVar "general")) (EVar "specific"))) (EListLit))) (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "cohStep" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyApp (TyApp (TyCon "MStep") (TyCon "Int")) (TyCon "Mono")) (TyCon "Mono")))))
(DFunDef false "cohStep" ((PVar "g0") (PVar "s0")) (EBlock (DoLet false false (PVar "g") (EApp (EVar "peelQual") (EApp (EVar "normalize") (EVar "g0")))) (DoLet false false (PVar "s") (EApp (EVar "peelQual") (EApp (EVar "normalize") (EVar "s0")))) (DoExpr (EMatch (EVar "g") (arm (PCon "TVar" (PVar "c")) () (EApp (EVar "MVar") (EApp (EVar "tyvarId") (EVar "c")))) (arm (PCon "TCon" (PVar "a") (PVar "oa")) () (EMatch (EVar "s") (arm (PCon "TCon" (PVar "b") (PVar "ob")) () (EIf (EApp (EApp (EApp (EApp (EVar "sameTyConHead") (EVar "a")) (EVar "oa")) (EVar "b")) (EVar "ob")) (EVar "MOk") (EVar "MFail"))) (arm (PCon "TRigid" (PVar "b")) () (EIf (EBinOp "==" (EVar "a") (EVar "b")) (EVar "MOk") (EVar "MFail"))) (arm PWild () (EVar "MFail")))) (arm (PCon "TRigid" (PVar "a")) () (EMatch (EVar "s") (arm (PCon "TRigid" (PVar "b")) () (EIf (EBinOp "==" (EVar "a") (EVar "b")) (EVar "MOk") (EVar "MFail"))) (arm (PCon "TCon" (PVar "b") PWild) () (EIf (EBinOp "==" (EVar "a") (EVar "b")) (EVar "MOk") (EVar "MFail"))) (arm PWild () (EVar "MFail")))) (arm (PCon "TApp" (PVar "f1") (PVar "a1")) () (EMatch (EVar "s") (arm (PCon "TApp" (PVar "f2") (PVar "a2")) () (EApp (EVar "MKids") (EListLit (ETuple (EVar "f1") (EVar "f2")) (ETuple (EVar "a1") (EVar "a2"))))) (arm PWild () (EVar "MFail")))) (arm (PCon "TFun" (PVar "a1") PWild (PVar "b1")) () (EMatch (EVar "s") (arm (PCon "TFun" (PVar "a2") PWild (PVar "b2")) () (EApp (EVar "MKids") (EListLit (ETuple (EVar "a1") (EVar "a2")) (ETuple (EVar "b1") (EVar "b2"))))) (arm PWild () (EVar "MFail")))) (arm (PCon "TEff" PWild) () (EMatch (EVar "s") (arm (PCon "TEff" PWild) () (EVar "MOk")) (arm PWild () (EVar "MFail")))) (arm (PCon "TAuth" PWild) () (EMatch (EVar "s") (arm (PCon "TAuth" PWild) () (EVar "MOk")) (arm PWild () (EVar "MFail")))) (arm (PCon "TQual" PWild PWild) () (EVar "MFail"))))))
(DTypeSig false "cohStrictlyMoreSpecific" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "cohStrictlyMoreSpecific" ((PVar "a") (PVar "b")) (EBinOp "&&" (EApp (EApp (EVar "cohSubsumes") (EVar "b")) (EVar "a")) (EApp (EVar "not") (EApp (EApp (EVar "cohSubsumes") (EVar "a")) (EVar "b")))))
(DTypeSig false "cohScan" (TyFun (TyCon "CohSweep") (TyFun (TyFun (TyCon "CohImpl") (TyFun (TyCon "CohImpl") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "CohImpl")) (TyFun (TyApp (TyCon "List") (TyCon "CohImpl")) (TyCon "CohScan"))))))
(DFunDef false "cohScan" ((PVar "sweep") (PVar "ranked") (PVar "impls") (PVar "fixed")) (ELetGroup ((lgb "entries" (clause () (EApp (EApp (EMethodRef "map") (EVar "cohEntryOf")) (EApp (EVar "indexed") (EVar "impls"))))) (lgb "fixedIndex" (clause () (EApp (EVar "cohIndexOf") (EApp (EApp (EMethodRef "map") (EVar "cohEntryOf")) (EApp (EVar "indexed") (EVar "fixed")))))) (lgb "go" (clause ((PList) PWild PWild (PVar "acc")) (EVar "acc")) (clause ((PCons (PVar "e") (PVar "rest")) (PVar "later") (PVar "twins") (PVar "acc")) (EIf (EApp (EVar "cohScanDone") (EVar "acc")) (EVar "acc") (EIf (EApp (EApp (EVar "IdMap.has") (EFieldAccess (EVar "e") "cePlace")) (EVar "twins")) (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "cohIndexDrop") (EVar "e")) (EVar "later"))) (EVar "twins")) (EVar "acc")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "cohIndexDrop") (EVar "e")) (EVar "later"))) (DoLet false false (PTuple (PVar "moreTwins") (PVar "own")) (EApp (EApp (EApp (EApp (EApp (EVar "cohScanInner") (EVar "sweep")) (EVar "ranked")) (EFieldAccess (EVar "e") "ceImpl")) (EApp (EApp (EVar "cohCandidates") (EVar "e")) (EVar "after"))) (ETuple (EVar "twins") (EVar "acc")))) (DoLet false false (PTuple PWild (PVar "scanned")) (EApp (EApp (EApp (EApp (EApp (EVar "cohScanInner") (EVar "sweep")) (EVar "ranked")) (EFieldAccess (EVar "e") "ceImpl")) (EApp (EApp (EVar "cohCandidates") (EVar "e")) (EVar "fixedIndex"))) (ETuple (EVar "IdMap.empty") (EVar "own")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "after")) (EVar "moreTwins")) (EVar "scanned")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "entries")) (EApp (EVar "cohIndexOf") (EVar "entries"))) (EVar "IdMap.empty")) (EApp (EApp (EVar "CohScan") (EVar "None")) (EVar "None")))))
(DData Private "CohEntry" () ((variant "CohEntry" (ConNamed (field "cePlace" (TyCon "Int")) (field "ceIface" (TyCon "String")) (field "ceHead" (TyApp (TyCon "Option") (TyCon "String"))) (field "ceImpl" (TyCon "CohImpl"))))) ())
(DData Private "CohFile" () ((variant "CohFile" (ConNamed (field "cfAll" (TyApp (TyCon "List") (TyCon "CohEntry"))) (field "cfHeadless" (TyApp (TyCon "List") (TyCon "CohEntry"))) (field "cfByHead" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "CohEntry"))))))) ())
(DTypeSig false "cohEntryOf" (TyFun (TyTuple (TyCon "Int") (TyCon "CohImpl")) (TyCon "CohEntry")))
(DFunDef false "cohEntryOf" ((PTuple (PVar "place") (PAs "e" (PCon "CohImpl" (PVar "iface") (PVar "tys") PWild PWild)))) (ERecordCreate "CohEntry" ((fa "cePlace" (EVar "place")) (fa "ceIface" (EFieldAccess (EVar "iface") "irName")) (fa "ceHead" (EApp (EVar "cohHeadOf") (EVar "tys"))) (fa "ceImpl" (EVar "e")))))
(DTypeSig false "cohHeadOf" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "cohHeadOf" ((PList)) (EVar "None"))
(DFunDef false "cohHeadOf" ((PCons (PVar "t") PWild)) (ELetGroup ((lgb "go" (clause ((PVar "m")) (EMatch (EApp (EVar "peelQual") (EApp (EVar "normalize") (EVar "m"))) (arm (PCon "TVar" PWild) () (EVar "None")) (arm (PCon "TCon" (PVar "n") PWild) () (EApp (EVar "Some") (EVar "n"))) (arm (PCon "TRigid" (PVar "n")) () (EApp (EVar "Some") (EVar "n"))) (arm (PCon "TApp" (PVar "f") PWild) () (EApp (EVar "go") (EVar "f"))) (arm (PCon "TFun" PWild PWild PWild) () (EApp (EVar "Some") (ELit (LString "->")))) (arm (PCon "TEff" PWild) () (EApp (EVar "Some") (ELit (LString "<>")))) (arm (PCon "TAuth" PWild) () (EApp (EVar "Some") (ELit (LString "@")))) (arm (PCon "TQual" (PVar "a") PWild) () (EApp (EVar "go") (EVar "a"))))))) (EApp (EVar "go") (EVar "t"))))
(DTypeSig false "cohIndexOf" (TyFun (TyApp (TyCon "List") (TyCon "CohEntry")) (TyApp (TyCon "OrdMap") (TyCon "CohFile"))))
(DFunDef false "cohIndexOf" ((PVar "entries")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "e")) (EApp (EApp (EApp (EVar "cohRefile") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "e") (EVar "$sec$s")))) (EVar "e")) (EVar "acc")))) (EVar "omEmpty")) (EApp (EVar "reverseL") (EVar "entries"))))
(DTypeSig false "cohIndexDrop" (TyFun (TyCon "CohEntry") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CohFile")) (TyApp (TyCon "OrdMap") (TyCon "CohFile")))))
(DFunDef false "cohIndexDrop" () (EApp (EVar "cohRefile") (EApp (EVar "drop") (ELit (LInt 1)))))
(DTypeSig false "cohRefile" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "CohEntry")) (TyApp (TyCon "List") (TyCon "CohEntry"))) (TyFun (TyCon "CohEntry") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CohFile")) (TyApp (TyCon "OrdMap") (TyCon "CohFile"))))))
(DFunDef false "cohRefile" ((PVar "f") (PVar "e") (PVar "index")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "cohFileFor") (EFieldAccess (EVar "e") "ceIface")) (EMethodRef "index"))) (DoLet false false (PVar "filed") (EMatch (EFieldAccess (EVar "e") "ceHead") (arm (PCon "None") () (EVariantUpdate "CohFile" (EVar "file") ((fa "cfAll" (EApp (EVar "f") (EFieldAccess (EVar "file") "cfAll"))) (fa "cfHeadless" (EApp (EVar "f") (EFieldAccess (EVar "file") "cfHeadless")))))) (arm (PCon "Some" (PVar "h")) () (EVariantUpdate "CohFile" (EVar "file") ((fa "cfAll" (EApp (EVar "f") (EFieldAccess (EVar "file") "cfAll"))) (fa "cfByHead" (EApp (EApp (EApp (EVar "omInsert") (EVar "h")) (EApp (EVar "f") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "h")) (EFieldAccess (EVar "file") "cfByHead"))))) (EFieldAccess (EVar "file") "cfByHead")))))))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "e") "ceIface")) (EVar "filed")) (EMethodRef "index")))))
(DTypeSig false "cohFileFor" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CohFile")) (TyCon "CohFile"))))
(DFunDef false "cohFileFor" ((PVar "iface") (PVar "index")) (EApp (EApp (EVar "optionOr") (ERecordCreate "CohFile" ((fa "cfAll" (EListLit)) (fa "cfHeadless" (EListLit)) (fa "cfByHead" (EVar "omEmpty"))))) (EApp (EApp (EVar "omLookup") (EVar "iface")) (EMethodRef "index"))))
(DTypeSig false "cohCandidates" (TyFun (TyCon "CohEntry") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CohFile")) (TyApp (TyCon "List") (TyCon "CohEntry")))))
(DFunDef false "cohCandidates" ((PVar "e") (PVar "index")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "cohFileFor") (EFieldAccess (EVar "e") "ceIface")) (EMethodRef "index"))) (DoExpr (EMatch (EFieldAccess (EVar "e") "ceHead") (arm (PCon "None") () (EFieldAccess (EVar "file") "cfAll")) (arm (PCon "Some" (PVar "h")) () (EApp (EApp (EVar "cohMerge") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "h")) (EFieldAccess (EVar "file") "cfByHead")))) (EFieldAccess (EVar "file") "cfHeadless")))))))
(DTypeSig false "cohMerge" (TyFun (TyApp (TyCon "List") (TyCon "CohEntry")) (TyFun (TyApp (TyCon "List") (TyCon "CohEntry")) (TyApp (TyCon "List") (TyCon "CohEntry")))))
(DFunDef false "cohMerge" ((PList) (PVar "ys")) (EVar "ys"))
(DFunDef false "cohMerge" ((PVar "xs") (PList)) (EVar "xs"))
(DFunDef false "cohMerge" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "<=" (EFieldAccess (EVar "x") "cePlace") (EFieldAccess (EVar "y") "cePlace")) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "cohMerge") (EVar "xs")) (EBinOp "::" (EVar "y") (EVar "ys")))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "y") (EApp (EApp (EVar "cohMerge") (EBinOp "::" (EVar "x") (EVar "xs"))) (EVar "ys"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "cohScanDone" (TyFun (TyCon "CohScan") (TyCon "Bool")))
(DFunDef false "cohScanDone" ((PCon "CohScan" (PCon "Some" PWild) (PCon "Some" PWild))) (EVar "True"))
(DFunDef false "cohScanDone" (PWild) (EVar "False"))
(DTypeSig false "cohSameIface" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "IfaceRef") (TyCon "Bool"))))
(DFunDef false "cohSameIface" ((PVar "a") (PVar "b")) (EApp (EApp (EApp (EApp (EVar "sameTyConHead") (EFieldAccess (EVar "a") "irName")) (EFieldAccess (EVar "a") "irOrigin")) (EFieldAccess (EVar "b") "irName")) (EFieldAccess (EVar "b") "irOrigin")))
(DTypeSig false "cohScanInner" (TyFun (TyCon "CohSweep") (TyFun (TyFun (TyCon "CohImpl") (TyFun (TyCon "CohImpl") (TyCon "Bool"))) (TyFun (TyCon "CohImpl") (TyFun (TyApp (TyCon "List") (TyCon "CohEntry")) (TyFun (TyTuple (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyCon "CohScan")) (TyTuple (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyCon "CohScan"))))))))
(DFunDef false "cohScanInner" ((PVar "sweep") (PVar "ranked") (PAs "e1" (PCon "CohImpl" (PVar "if1") (PVar "xs") (PVar "mid1") PWild)) (PVar "l0") (PTuple (PVar "twins0") (PVar "acc0"))) (ELetGroup ((lgb "go" (clause ((PList) (PVar "twins") (PVar "acc")) (ETuple (EVar "twins") (EVar "acc"))) (clause ((PCons (PVar "c") (PVar "rest")) (PVar "twins") (PVar "acc")) (EBlock (DoLet false false (PVar "e2") (EFieldAccess (EVar "c") "ceImpl")) (DoLet false false (PCon "CohImpl" (PVar "if2") (PVar "ys") (PVar "mid2") PWild) (EVar "e2")) (DoExpr (EIf (EApp (EVar "cohScanDone") (EVar "acc")) (ETuple (EVar "twins") (EVar "acc")) (EIf (EApp (EVar "not") (EBinOp "&&" (EApp (EApp (EVar "cohSameIface") (EVar "if1")) (EVar "if2")) (EApp (EApp (EVar "cohOverlap") (EVar "xs")) (EVar "ys")))) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "twins")) (EVar "acc")) (EIf (EApp (EApp (EVar "cohMutuallySubsumes") (EVar "xs")) (EVar "ys")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EIf (EBinOp "==" (EVar "mid1") (EVar "mid2")) (EApp (EApp (EApp (EVar "IdMap.insert") (EFieldAccess (EVar "c") "cePlace")) (ELit LUnit)) (EVar "twins")) (EVar "twins"))) (EApp (EApp (EApp (EApp (EVar "cohKeepHard") (EVar "sweep")) (EVar "e1")) (EVar "e2")) (EVar "acc"))) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "twins")) (EApp (EApp (EApp (EApp (EApp (EVar "cohClassify") (EVar "sweep")) (EVar "ranked")) (EVar "e1")) (EVar "e2")) (EVar "acc"))))))))))) (EApp (EApp (EApp (EVar "go") (EVar "l0")) (EVar "twins0")) (EVar "acc0"))))
(DTypeSig false "cohRanked" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplEnv") (TyFun (TyCon "CohImpl") (TyFun (TyCon "CohImpl") (TyCon "Bool"))))))
(DFunDef false "cohRanked" ((PVar "mctx") (PVar "env") (PCon "CohImpl" (PVar "iface") (PVar "xs") (PVar "mid1") PWild) (PCon "CohImpl" PWild (PVar "ys") (PVar "mid2") PWild)) (EMatch (EApp (EApp (EVar "cohCommonInstance") (EVar "xs")) (EVar "ys")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "common")) () (EBlock (DoLet false false (PVar "envs") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value")) (DoLet false false (PVar "reader") (EIf (EBinOp "||" (EBinOp "==" (EVar "mid1") (EVar "mid2")) (EApp (EApp (EApp (EVar "moduleReaches") (EFieldAccess (EVar "envs") "deReach")) (EVar "mid1")) (EVar "mid2"))) (EVar "mid1") (EVar "mid2"))) (DoLet false true (PVar "ranks") (ELam ((PVar "row")) (EBinOp "&&" (EApp (EApp (EVar "cohSameIface") (EVar "iface")) (EApp (EVar "ieRowIface") (EVar "row"))) (EMatch (EApp (EApp (EVar "cohImplOfRow") (EVar "mctx")) (EVar "row")) (arm (PCon "CohImpl" PWild (PVar "zs") PWild PWild) () (EApp (EApp (EVar "cohMutuallySubsumes") (EVar "common")) (EVar "zs"))))))) (DoExpr (EApp (EApp (EDictApp "any") (EVar "ranks")) (EApp (EVar "ieRowsAll") (EApp (EApp (EApp (EVar "ieScopedFor") (EVar "reader")) (EVar "envs")) (EVar "env")))))))))
(DTypeSig false "cohKeepHard" (TyFun (TyCon "CohSweep") (TyFun (TyCon "CohImpl") (TyFun (TyCon "CohImpl") (TyFun (TyCon "CohScan") (TyCon "CohScan"))))))
(DFunDef false "cohKeepHard" ((PVar "sweep") (PAs "e1" (PCon "CohImpl" PWild (PVar "xs") (PVar "mid1") PWild)) (PCon "CohImpl" PWild (PVar "ys") (PVar "mid2") PWild) (PAs "scan" (PCon "CohScan" (PVar "hard") (PVar "soft")))) (EIf (EBinOp "||" (EApp (EVar "isSome") (EVar "hard")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "cohHardInScope") (EVar "sweep")) (EVar "mid1")) (EVar "mid2")))) (EVar "scan") (EIf (EVar "otherwise") (EApp (EApp (EVar "CohScan") (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "cohHardMsg") (EVar "e1")) (EVar "xs")) (EVar "ys")) (EVar "mid1")) (EVar "mid2")) (EApp (EVar "cohImplLoc") (EVar "e1"))))) (EVar "soft")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "cohClassify" (TyFun (TyCon "CohSweep") (TyFun (TyFun (TyCon "CohImpl") (TyFun (TyCon "CohImpl") (TyCon "Bool"))) (TyFun (TyCon "CohImpl") (TyFun (TyCon "CohImpl") (TyFun (TyCon "CohScan") (TyCon "CohScan")))))))
(DFunDef false "cohClassify" ((PVar "sweep") (PVar "ranked") (PAs "e1" (PCon "CohImpl" PWild (PVar "xs") (PVar "mid1") PWild)) (PAs "e2" (PCon "CohImpl" PWild (PVar "ys") (PVar "mid2") PWild)) (PCon "CohScan" (PVar "hard") (PVar "soft"))) (EIf (EApp (EApp (EVar "cohStrictlyMoreSpecific") (EVar "xs")) (EVar "ys")) (EApp (EApp (EVar "CohScan") (EVar "hard")) (EVar "soft")) (EIf (EApp (EApp (EVar "cohStrictlyMoreSpecific") (EVar "ys")) (EVar "xs")) (EApp (EApp (EVar "CohScan") (EVar "hard")) (EVar "soft")) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "cohSoftInScope") (EVar "sweep")) (EVar "mid1")) (EVar "mid2"))) (EApp (EApp (EVar "CohScan") (EVar "hard")) (EVar "soft")) (EIf (EApp (EApp (EApp (EVar "cohUnrelated") (EVar "sweep")) (EVar "mid1")) (EVar "mid2")) (EApp (EApp (EVar "CohScan") (EApp (EApp (EVar "cohKeepFirst") (EVar "hard")) (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "cohUnrelatedMsg") (EApp (EVar "cohImplIfaceName") (EVar "e1"))) (EVar "xs")) (EVar "ys")) (EVar "mid1")) (EVar "mid2")) (EApp (EVar "cohImplLoc") (EVar "e1")))))) (EVar "soft")) (EIf (EApp (EApp (EVar "ranked") (EVar "e1")) (EVar "e2")) (EApp (EApp (EVar "CohScan") (EVar "hard")) (EVar "soft")) (EIf (EVar "otherwise") (EApp (EApp (EVar "CohScan") (EVar "hard")) (EApp (EApp (EVar "cohKeepFirst") (EVar "soft")) (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "cohIncomparableMsg") (EApp (EVar "cohImplIfaceName") (EVar "e1"))) (EVar "xs")) (EVar "ys")) (EVar "mid1")) (EVar "mid2")) (EApp (EVar "cohImplLoc") (EVar "e1")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))
(DTypeSig false "cohSoftInScope" (TyFun (TyCon "CohSweep") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "cohSoftInScope" ((PCon "CohSweepOwn") PWild PWild) (EVar "True"))
(DFunDef false "cohSoftInScope" ((PCon "CohSweepGlobal" PWild) (PVar "mid1") (PVar "mid2")) (EApp (EApp (EVar "cohIsCrossModule") (EVar "mid1")) (EVar "mid2")))
(DTypeSig false "cohUnrelated" (TyFun (TyCon "CohSweep") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "cohUnrelated" ((PCon "CohSweepOwn") PWild PWild) (EVar "False"))
(DFunDef false "cohUnrelated" ((PCon "CohSweepGlobal" (PVar "reach")) (PVar "mid1") (PVar "mid2")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "cohIsCrossModule") (EVar "mid1")) (EVar "mid2")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "moduleReaches") (EVar "reach")) (EVar "mid1")) (EVar "mid2")))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "moduleReaches") (EVar "reach")) (EVar "mid2")) (EVar "mid1")))))
(DTypeSig false "cohHardInScope" (TyFun (TyCon "CohSweep") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "cohHardInScope" ((PVar "sweep") (PVar "mid1") (PVar "mid2")) (EApp (EApp (EApp (EVar "cohSoftInScope") (EVar "sweep")) (EVar "mid1")) (EVar "mid2")))
(DTypeSig false "cohMutuallySubsumes" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "cohMutuallySubsumes" ((PVar "xs") (PVar "ys")) (EBinOp "&&" (EApp (EApp (EVar "cohSubsumes") (EVar "xs")) (EVar "ys")) (EApp (EApp (EVar "cohSubsumes") (EVar "ys")) (EVar "xs"))))
(DTypeSig false "cohKeepFirst" (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "cohKeepFirst" ((PCon "Some" (PVar "x")) PWild) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "cohKeepFirst" ((PCon "None") (PVar "y")) (EVar "y"))
(DTypeSig false "cohHardMsg" (TyFun (TyCon "CohImpl") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))))
(DFunDef false "cohHardMsg" ((PVar "e1") (PVar "xs") (PVar "ys") (PVar "mid1") (PVar "mid2")) (EIf (EApp (EApp (EVar "cohPairsPrelude") (EVar "mid1")) (EVar "mid2")) (EApp (EApp (EApp (EVar "cohPreludeOverlapMsg") (EApp (EVar "cohImplIfaceName") (EVar "e1"))) (EVar "xs")) (EVar "ys")) (EIf (EApp (EApp (EVar "cohIsCrossModule") (EVar "mid1")) (EVar "mid2")) (EApp (EApp (EApp (EVar "cohCrossModuleMsg") (EApp (EVar "cohImplIfaceName") (EVar "e1"))) (EVar "mid1")) (EVar "mid2")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "cohOverlapMsg") (EApp (EVar "cohImplIfaceName") (EVar "e1"))) (EVar "xs")) (EVar "ys")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "cohPairsPrelude" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "cohPairsPrelude" ((PVar "mid1") (PVar "mid2")) (EBinOp "||" (EBinOp "==" (EVar "mid1") (EVar "preludeModuleId")) (EBinOp "==" (EVar "mid2") (EVar "preludeModuleId"))))
(DTypeSig false "cohIsCrossModule" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "cohIsCrossModule" ((PVar "mid1") (PVar "mid2")) (EBinOp "/=" (EVar "mid1") (EVar "mid2")))
(DTypeSig false "cohIncomparableMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))))
(DFunDef false "cohIncomparableMsg" ((PVar "iface") (PVar "xs") (PVar "ys") (PVar "mid1") (PVar "mid2")) (EMatch (EApp (EApp (EVar "cohPpPair") (EVar "xs")) (EVar "ys")) (arm (PTuple (PVar "s1") (PVar "s2")) () (EIf (EApp (EApp (EVar "cohPairsPrelude") (EVar "mid1")) (EVar "mid2")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Warning: overlapping impls of ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString ": neither "))) (EApp (EVar "$core.display") (EVar "s1"))) (ELit (LString " nor the prelude's "))) (EApp (EVar "$core.display") (EVar "s2"))) (ELit (LString " is more specific than the other, so a goal matching both has no impl to pick"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Warning: overlapping impls of ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "cohWhereSuffix") (EVar "mid1")) (EVar "mid2")))) (ELit (LString ": neither "))) (EApp (EVar "$core.display") (EVar "s1"))) (ELit (LString " nor "))) (EApp (EVar "$core.display") (EVar "s2"))) (ELit (LString " is more specific than the other, so a goal matching both has no impl to pick")))))))
(DTypeSig false "cohWhereSuffix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "cohWhereSuffix" ((PVar "mid1") (PVar "mid2")) (EIf (EApp (EApp (EVar "cohIsCrossModule") (EVar "mid1")) (EVar "mid2")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " (defined in `")) (EApp (EVar "$core.display") (EVar "mid2"))) (ELit (LString "` and `"))) (EApp (EVar "$core.display") (EVar "mid1"))) (ELit (LString "`)"))) (EIf (EVar "otherwise") (ELit (LString "")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "cohImplIface" (TyFun (TyCon "CohImpl") (TyCon "IfaceRef")))
(DFunDef false "cohImplIface" ((PCon "CohImpl" (PVar "i") PWild PWild PWild)) (EVar "i"))
(DTypeSig false "cohImplIfaceName" (TyFun (TyCon "CohImpl") (TyCon "String")))
(DFunDef false "cohImplIfaceName" ((PVar "e")) (EFieldAccess (EApp (EVar "cohImplIface") (EVar "e")) "irName"))
(DTypeSig false "cohImplLoc" (TyFun (TyCon "CohImpl") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "cohImplLoc" ((PCon "CohImpl" PWild PWild PWild (PVar "l"))) (EVar "l"))
(DTypeSig false "pushCoherenceWarning" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "pushCoherenceWarning" ((PVar "mctx") (PVar "loc") (PVar "msg")) (EBlock (DoLet false false (PVar "warning") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "WIncomparableImpls")) (ELit (LInt 2))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EVar "msg")) (EApp (EVar "Some") (EVar "cohIncomparableHelp"))) (EVar "None")) (EVar "TcAlone"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchWarnings")) (EBinOp "::" (EVar "warning") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchWarnings") "value"))))))
(DTypeSig true "checkCoherence" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplEnv") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "checkCoherence" ((PVar "mctx") (PVar "env") (PVar "cur")) (ELetGroup ((lgb "own" (clause () (EApp (EApp (EVar "cohRowsOwnedBy") (EVar "cur")) (EVar "env")))) (lgb "ifaces" (clause () (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EFieldAccess (EApp (EVar "ieRowIface") (EVar "r")) "irName"))) (EVar "own"))) (EVar "omEmpty")))) (lgb "sharesIface" (clause ((PVar "r")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EApp (EVar "ieRowIface") (EVar "r")) "irName")) (EVar "ifaces"))))) (EMatch (EApp (EApp (EApp (EApp (EVar "cohScan") (EVar "CohSweepOwn")) (EApp (EApp (EVar "cohRanked") (EVar "mctx")) (EVar "env"))) (EApp (EVar "reverse") (EApp (EApp (EMethodRef "map") (EApp (EVar "cohImplOfRow") (EVar "mctx"))) (EVar "own")))) (EApp (EApp (EMethodRef "map") (EApp (EVar "cohImplOfRow") (EVar "mctx"))) (EApp (EApp (EVar "filterList") (EVar "sharesIface")) (EApp (EVar "cohPreludeRows") (EVar "env"))))) (arm (PCon "CohScan" (PVar "hard") (PVar "soft")) () (EBlock (DoExpr (EApp (EApp (EVar "cohPushHard") (EVar "mctx")) (EVar "hard"))) (DoExpr (EApp (EApp (EVar "cohPushSoft") (EVar "mctx")) (EVar "soft"))))))))
(DTypeSig false "cohPushHard" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyCon "Unit"))))
(DFunDef false "cohPushHard" ((PVar "_mctx") (PCon "None")) (ELit LUnit))
(DFunDef false "cohPushHard" ((PVar "mctx") (PCon "Some" (PTuple (PVar "msg") (PVar "loc")))) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TConflictingImpl")) (EVar "loc")) (EVar "msg")))
(DTypeSig false "cohPushSoft" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyCon "Unit"))))
(DFunDef false "cohPushSoft" ((PVar "_mctx") (PCon "None")) (ELit LUnit))
(DFunDef false "cohPushSoft" ((PVar "mctx") (PCon "Some" (PTuple (PVar "msg") (PVar "loc")))) (EApp (EApp (EApp (EVar "pushCoherenceWarning") (EVar "mctx")) (EVar "loc")) (EVar "msg")))
(DTypeSig true "checkSuperImpls" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ClassEnv") (TyFun (TyCon "ImplEnv") (TyFun (TyCon "Int") (TyCon "Unit")))))))
(DFunDef false "checkSuperImpls" ((PVar "mctx") (PVar "userDecls") (PVar "ce") (PVar "ie") (PVar "cur")) (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EApp (EApp (EVar "checkImplSuperContexts") (EVar "mctx")) (EApp (EVar "typeDeclLocs") (EVar "userDecls"))) (EVar "ce")) (EVar "cur")) (EVar "ie"))) (EVar "userDecls")))
(DTypeSig false "checkImplSuperContexts" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Loc")) (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "ImplEnv") (TyFun (TyCon "Decl") (TyCon "Unit"))))))))
(DFunDef false "checkImplSuperContexts" ((PVar "mctx") (PVar "declLocs") (PVar "ce") (PVar "cur") (PVar "ie") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkImplSuperContexts") (EVar "mctx")) (EVar "declLocs")) (EVar "ce")) (EVar "cur")) (EVar "ie")) (EVar "d")))
(DFunDef false "checkImplSuperContexts" ((PVar "mctx") (PVar "declLocs") (PVar "ce") (PVar "cur") (PVar "ie") (PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "reqs" None) (rf "implOrigin" (PVar "o")) (rf "implSource" None)) true)) (EBlock (DoLet false false (PTuple (PVar "derived") (PVar "loc")) (EMatch (EVar "implSource") (arm (PCon "WrittenImpl" (PVar "at")) () (ETuple (EVar "False") (EVar "at"))) (arm (PCon "DerivedImpl" PWild) () (ETuple (EVar "True") (EApp (EApp (EVar "derivedImplDeclLoc") (EVar "declLocs")) (EVar "tys")))))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "ceLookupAt") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EVar "o")) (EVar "iface")))) (EVar "cur")) (EVar "ce")) (arm (PCon "Some" (PVar "r")) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "listLen") (EApp (EVar "ceRowTyparams") (EVar "r"))) (EApp (EVar "listLen") (EVar "tys"))) (EApp (EVar "isNonEmptyL") (EApp (EVar "ceRowSupers") (EVar "r")))) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "implHeadRefused") (EVar "mctx")) (EVar "ce")) (EVar "cur")) (ERecordCreate "IfaceRef" ((fa "irName" (EVar "iface")) (fa "irOrigin" (EVar "o"))))) (EVar "implSource")) (EVar "tys")))))) (EBlock (DoLet false false (PTuple (PVar "implTvMap") (PVar "headSig") (PVar "headMonos")) (EApp (EApp (EVar "implHeadMonos") (EVar "mctx")) (EVar "tys"))) (DoLet false false (PVar "roots") (EApp (EVar "implHeadTypeVarRoots") (EVar "implTvMap"))) (DoLet false false (PVar "headIds") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EVar "intToString") (EApp (EVar "snd") (EVar "p"))))) (EVar "roots"))) (EVar "omEmpty"))) (DoLet false false (PVar "declared") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "requirePredicateSlot") (EVar "mctx")) (EVar "headSig")) (EVar "implTvMap"))) (EVar "reqs"))) (DoLet false false (PVar "givens") (EBinOp "++" (EVar "declared") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "s")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "predicateSlotKnownSupers") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "s"))))) (EVar "declared")))) (DoLet false false (PVar "subject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "impl ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EVar "ppTyAtom")) (EVar "tys"))))) (ELit (LString "")))) (DoLet false false (PVar "check") (ERecordCreate "SuperCheck" ((fa "scSubject" (EVar "subject")) (fa "scRoots" (EVar "roots")) (fa "scHeadIds" (EVar "headIds")) (fa "scGivens" (EVar "givens")) (fa "scLoc" (EVar "loc")) (fa "scDerived" (EVar "derived"))))) (DoLet false false (PVar "argsOf") (ELam ((PVar "sup")) (EApp (EApp (EVar "mapAll") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "lookupPos") (EVar "p")) (EApp (EVar "ceRowTyparams") (EVar "r"))) (EVar "headMonos")))) (EApp (EVar "superParamsOf") (EVar "sup"))))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "sup")) (EMatch (EApp (EVar "argsOf") (EVar "sup")) (arm (PCon "Some" (PVar "supArgs")) () (EBlock (DoLet false false (PVar "supRef") (EApp (EVar "superIfaceRef") (EVar "sup"))) (DoLet false false (PVar "covered") (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "superRowExists") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "headIds")) (EApp (EVar "ieRowsAll") (EVar "ie"))) (EVar "supRef")) (EVar "supArgs")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "checkSuperInstanceContext") (EVar "mctx")) (EVar "check")) (EVar "supRef")) (EVar "supArgs")) (EVar "covered"))))) (arm (PCon "None") () (ELit LUnit))))) (ELit LUnit)) (EApp (EVar "ceRowSupers") (EVar "r")))))) (arm PWild () (ELit LUnit))))))
(DFunDef false "checkImplSuperContexts" ((PVar "_mctx") PWild PWild PWild PWild PWild) (ELit LUnit))
(DTypeSig false "implHeadRefused" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "ImplSource") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Bool"))))))))
(DFunDef false "implHeadRefused" ((PVar "mctx") (PVar "ce") (PVar "cur") (PVar "iface") (PVar "source") (PVar "tys")) (EBlock (DoLet false false (PVar "site") (EApp (EVar "implIfaceLoc") (EVar "source"))) (DoLet false true (PVar "judged") (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EVar "refuseImplHeadRows") (EVar "mctx")) (EVar "site")) (EVar "tys"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkImplHeadKinds") (EVar "mctx")) (EApp (EVar "kindScopeOf") (EVar "mctx"))) (EVar "ce")) (EVar "cur")) (EVar "iface")) (EVar "site")) (EVar "tys")) (EListLit)))))) (DoExpr (EBinOp "||" (EApp (EVar "fst") (EApp (EApp (EVar "erredDuring") (EVar "mctx")) (ELam (PWild) (EApp (EApp (EVar "implHeadMonos") (EVar "mctx")) (EVar "tys"))))) (EBinOp "&&" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsSticky") "value") (EApp (EVar "fst") (EApp (EApp (EVar "erredDuring") (EVar "mctx")) (EVar "judged"))))))))
(DTypeSig false "derivedImplDeclLoc" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "derivedImplDeclLoc" ((PVar "declLocs") (PVar "tys")) (EMatch (EApp (EApp (EDictApp "flatMap") (EVar "tyConNamesInTy")) (EVar "tys")) (arm (PList (PVar "n")) () (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "declLocs"))) (arm PWild () (EVar "None"))))
(DTypeSig false "typeDeclLocs" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "Loc"))))
(DFunDef false "typeDeclLocs" ((PVar "decls")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EDictApp "flatMap") (EVar "declNameLocs")) (EVar "decls")))) (EVar "omEmpty")))
(DTypeSig false "declNameLocs" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))))
(DFunDef false "declNameLocs" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declNameLocs") (EVar "d")))
(DFunDef false "declNameLocs" ((PRec "DData" ((rf "dataName" None) (rf "dataNameLoc" (PCon "Some" (PVar "l")))) true)) (EListLit (ETuple (EVar "dataName") (EVar "l"))))
(DFunDef false "declNameLocs" ((PRec "DNewtype" ((rf "newtypeName" None) (rf "newtypeNameLoc" (PCon "Some" (PVar "l")))) true)) (EListLit (ETuple (EVar "newtypeName") (EVar "l"))))
(DFunDef false "declNameLocs" (PWild) (EListLit))
(DData Private "SuperCheck" () ((variant "SuperCheck" (ConNamed (field "scSubject" (TyCon "String")) (field "scRoots" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))) (field "scHeadIds" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "scGivens" (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (field "scLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "scDerived" (TyCon "Bool"))))) ())
(DTypeSig false "checkSuperInstanceContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SuperCheck") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyFun (TyCon "Unit") (TyCon "Bool")) (TyCon "Unit")))))))
(DFunDef false "checkSuperInstanceContext" ((PVar "mctx") (PVar "sc") (PVar "sup") (PVar "supArgs") (PVar "covered")) (ELetGroup ((lgb "site" (clause () (ERecordUpdate (EApp (EVar "siteFor") (EVar "mctx")) ((fa "sxSite" (EFieldAccess (EVar "sc") "scLoc")))))) (lgb "superContextLeaves" (clause ((PVar "walk") (PVar "iface") (PVar "args")) (EIf (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "givenAnswers") (EVar "iface")) (EVar "args"))) (EFieldAccess (EVar "sc") "scGivens")) (EListLit) (EIf (EApp (EVar "not") (EApp (EVar "anyConcreteHead") (EVar "args"))) (EListLit (ETuple (EVar "iface") (EVar "args"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "reqWalkReported") (EVar "mctx")) (EFieldAccess (EVar "sc") "scLoc")) (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EVar "iface")) (EVar "args"))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "next")) () (EApp (EApp (EApp (EApp (EApp (EVar "solvedOnWalk") (EVar "mctx")) (EVar "next")) (EVar "iface")) (EVar "args")) (ELam (PWild) (EMatch (EApp (EApp (EApp (EApp (EVar "declaredHeadInstance") (EVar "site")) (EFieldAccess (EVar "sc") "scHeadIds")) (EVar "iface")) (EVar "args")) (arm (POr (PCon "DeclaredHeadDiffers") (PCon "DeclaredNoMatch")) () (EListLit (ETuple (EVar "iface") (EVar "args")))) (arm (PCon "DeclaredContext" (PVar "ctx")) () (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "g")) (EApp (EApp (EApp (EVar "superContextLeaves") (EVar "next")) (EApp (EVar "fst") (EVar "g"))) (EApp (EVar "snd") (EVar "g"))))) (EVar "ctx")))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EIf (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "givenAnswers") (EVar "sup")) (EVar "supArgs"))) (EFieldAccess (EVar "sc") "scGivens")) (ELit LUnit) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EApp (EVar "declaredHeadInstance") (EVar "site")) (EFieldAccess (EVar "sc") "scHeadIds")) (EVar "sup")) (EVar "supArgs")) (arm (PCon "DeclaredHeadDiffers") () (EApp (EApp (EApp (EApp (EVar "reportMissingSuperImpl") (EVar "mctx")) (EVar "sc")) (EVar "sup")) (EVar "supArgs"))) (arm (PCon "DeclaredNoMatch") () (EIf (EApp (EVar "not") (EApp (EVar "covered") (ELit LUnit))) (EApp (EApp (EApp (EApp (EVar "reportMissingSuperImpl") (EVar "mctx")) (EVar "sc")) (EVar "sup")) (EVar "supArgs")) (ELit LUnit))) (arm (PCon "DeclaredContext" (PVar "ctx")) () (EBlock (DoLet false false (PVar "walk") (EApp (EVar "reqWalkStart") (EFieldAccess (EVar "mctx") "mcGraph"))) (DoLet false false (PVar "leaves") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "g")) (EApp (EApp (EApp (EVar "superContextLeaves") (EVar "walk")) (EApp (EVar "fst") (EVar "g"))) (EApp (EVar "snd") (EVar "g"))))) (EVar "ctx"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "leaf")) (EApp (EApp (EApp (EApp (EApp (EVar "reportSuperContextLeaf") (EVar "mctx")) (EVar "sc")) (EVar "sup")) (EVar "supArgs")) (EVar "leaf")))) (ELit LUnit)) (EVar "leaves")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "superRowExists" (TyFun (TyCon "SiteCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))))
(DFunDef false "superRowExists" ((PVar "site") (PVar "headIds") (PVar "rows") (PVar "sup") (PVar "supArgs")) (EApp (EApp (EVar "anyList") (ELam ((PVar "row")) (EBinOp "&&" (EApp (EApp (EVar "sameIfaceDecl") (EApp (EVar "ieRowIface") (EVar "row"))) (EVar "sup")) (EApp (EApp (EApp (EApp (EVar "declaredRowHolds") (EVar "site")) (EVar "headIds")) (EVar "supArgs")) (EVar "row"))))) (EVar "rows")))
(DTypeSig false "superNamed" (TyFun (TyCon "SuperCheck") (TyApp (TyCon "Ref") (TyCon "TypeNames"))))
(DFunDef false "superNamed" ((PVar "sc")) (EApp (EVar "Ref") (EApp (EVar "typeNamesOf") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (ETuple (EApp (EVar "snd") (EVar "p")) (EApp (EVar "fst") (EVar "p"))))) (EFieldAccess (EVar "sc") "scRoots")))))
(DTypeSig false "reportMissingSuperImpl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SuperCheck") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))))
(DFunDef false "reportMissingSuperImpl" ((PVar "mctx") (PVar "sc") (PVar "sup") (PVar "supArgs")) (EBlock (DoLet false false (PVar "subject") (EFieldAccess (EVar "sc") "scSubject")) (DoLet false false (PVar "derived") (EFieldAccess (EVar "sc") "scDerived")) (DoLet false false (PVar "named") (EApp (EVar "superNamed") (EVar "sc"))) (DoLet false false (PVar "written") (EApp (EApp (EVar "writtenIfaceHere") (EVar "mctx")) (EVar "sup"))) (DoLet false false (PVar "goal") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "written") "wiName"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString " "))) (EApp (EApp (EApp (EApp (EVar "ppEach") (EVar "named")) (EApp (EVar "Ref") (ELit (LInt 0)))) (ELit (LInt 3))) (EVar "supArgs"))))) (ELit (LString "")))) (DoLet false false (PVar "missing") (EBinOp "++" (EBinOp "++" (ELit (LString "requires the superinterface `")) (EApp (EVar "$core.display") (EVar "goal"))) (ELit (LString "`, which no impl covers")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "pushNamingIface") (EVar "mctx")) (EVar "TMissingSuperImpl")) (EFieldAccess (EVar "sc") "scLoc")) (EVar "written")) (EIf (EApp (EVar "not") (EVar "derived")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString "` "))) (EApp (EVar "$core.display") (EVar "missing"))) (ELit (LString "; add an `impl "))) (EApp (EVar "$core.display") (EVar "goal"))) (ELit (LString "` covering it, or add `requires "))) (EApp (EVar "$core.display") (EVar "goal"))) (ELit (LString "` to the impl"))) (EIf (EApp (EVar "derivableIface") (EFieldAccess (EVar "sup") "irName")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString "` (derived) "))) (EApp (EVar "$core.display") (EVar "missing"))) (ELit (LString "; add `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "sup") "irName"))) (ELit (LString "` to the type's `deriving` clause, or add an `impl "))) (EApp (EVar "$core.display") (EVar "goal"))) (ELit (LString "`"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString "` (derived) "))) (EApp (EVar "$core.display") (EVar "missing"))) (ELit (LString "; add an `impl "))) (EApp (EVar "$core.display") (EVar "goal"))) (ELit (LString "`")))))))))
(DTypeSig false "reportSuperContextLeaf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SuperCheck") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "Unit")))))))
(DFunDef false "reportSuperContextLeaf" ((PVar "mctx") (PVar "sc") (PVar "sup") (PVar "supArgs") (PTuple (PVar "iface") (PVar "args"))) (EBlock (DoLet false false (PVar "subject") (EFieldAccess (EVar "sc") "scSubject")) (DoLet false false (PVar "derived") (EFieldAccess (EVar "sc") "scDerived")) (DoLet false false (PVar "loc") (EFieldAccess (EVar "sc") "scLoc")) (DoLet false false (PVar "ids") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (DoLet false false (PVar "named") (EApp (EVar "superNamed") (EVar "sc"))) (DoLet false false (PVar "argsText") (EApp (EApp (EVar "join") (ELit (LString " "))) (EApp (EApp (EApp (EApp (EVar "ppEach") (EVar "named")) (EApp (EVar "Ref") (ELit (LInt 0)))) (ELit (LInt 3))) (EVar "args")))) (DoLet false false (PVar "superGoal") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "qualifiedIfaceLabel") (EVar "sup")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString " "))) (EApp (EApp (EApp (EApp (EVar "ppEach") (EVar "named")) (EApp (EVar "Ref") (ELit (LInt 0)))) (ELit (LInt 3))) (EVar "supArgs"))))) (ELit (LString "")))) (DoLet false false (PVar "pred") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "qualifiedIfaceLabel") (EVar "iface")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "argsText"))) (ELit (LString "")))) (DoLet false false (PVar "written") (EApp (EApp (EVar "writtenIfaceHere") (EVar "mctx")) (EVar "iface"))) (DoLet false false (PVar "predBare") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "written") "wiName"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "argsText"))) (ELit (LString "")))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "ids")) (EApp (EApp (EApp (EApp (EApp (EVar "pushNamingIface") (EVar "mctx")) (EVar "TNoImpl")) (EVar "loc")) (EVar "written")) (EApp (EApp (EApp (EApp (EApp (EVar "superContextNoImplMsg") (EVar "subject")) (EVar "derived")) (EVar "superGoal")) (EVar "pred")) (EVar "predBare"))) (EIf (EApp (EApp (EVar "allList") (ELam ((PVar "i")) (EApp (EApp (EVar "containsI") (EVar "i")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EFieldAccess (EVar "sc") "scRoots"))))) (EVar "ids")) (EApp (EApp (EApp (EApp (EApp (EVar "pushNamingIface") (EVar "mctx")) (EVar "TImplMissingRequires")) (EVar "loc")) (EVar "written")) (EApp (EApp (EApp (EApp (EApp (EVar "superContextUndeclaredMsg") (EVar "subject")) (EVar "derived")) (EVar "superGoal")) (EVar "pred")) (EVar "predBare"))) (ELit LUnit))))))
(DTypeSig false "pushIncompleteImpl" (TyFun (TyCon "ModuleCtx") (TyFun (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "pushIncompleteImpl" ((PVar "mctx") (PTuple (PVar "loc") (PVar "msg"))) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TIncompleteImpl")) (EVar "loc")) (EVar "msg")))
(DTypeSig true "checkImplCompletenessMap" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))))
(DFunDef false "checkImplCompletenessMap" ((PVar "mctx") (PVar "ce") (PVar "cur") (PVar "iterDecls")) (EApp (EApp (EDictApp "each") (EApp (EVar "pushIncompleteImpl") (EVar "mctx"))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "implCompletenessMsgsOfMap") (EVar "ce")) (EVar "cur"))) (EVar "iterDecls"))))
(DTypeSig false "implCompletenessMsgsOfMap" (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String")))))))
(DFunDef false "implCompletenessMsgsOfMap" ((PVar "ce") (PVar "cur") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "methods" None) (rf "implOrigin" (PVar "o")) (rf "implSource" None)) true)) (EMatch (EApp (EApp (EApp (EVar "ceRequiredAt") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EVar "o")) (EVar "iface")))) (EVar "cur")) (EVar "ce")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "required")) () (EBlock (DoLet false false (PVar "defined") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "implMethodName")) (EVar "methods"))) (EVar "omEmpty"))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "m")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "defined"))))) (EVar "required")) (arm (PList) () (EListLit)) (arm (PVar "missing") () (EListLit (ETuple (EApp (EVar "implIfaceLoc") (EVar "implSource")) (EApp (EApp (EApp (EVar "missingImplMethodMsg") (EVar "iface")) (EVar "tys")) (EVar "missing"))))))))))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig true "checkPhantomMethods" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "checkPhantomMethods" ((PVar "mctx") (PVar "ce") (PVar "cur")) (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "loc") (PVar "msg"))) (EApp (EApp (EApp (EVar "pushTypeError") (EApp (EApp (EVar "mctxAtIfSome") (EVar "loc")) (EVar "mctx"))) (EVar "TPhantomMethod")) (EVar "msg")))) (EApp (EApp (EDictApp "flatMap") (EVar "phantomMethodMsgs")) (EApp (EApp (EVar "ceRowsOwnedBy") (EVar "cur")) (EVar "ce")))))
(DTypeSig false "phantomMethodMsgs" (TyFun (TyCon "CeRow") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String")))))
(DFunDef false "phantomMethodMsgs" ((PVar "r")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EApp (EApp (EVar "orElseLoc") (EApp (EVar "fst") (EVar "m"))) (EApp (EVar "ceRowLoc") (EVar "r"))) (EApp (EVar "snd") (EVar "m"))))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "phantomMethodMsg") (EApp (EVar "ceRowIfaceName") (EVar "r"))) (EApp (EVar "ceRowTyparams") (EVar "r")))) (EApp (EVar "ceRowMethods") (EVar "r")))))
(DTypeSig false "phantomMethodMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String")))))))
(DFunDef false "phantomMethodMsg" ((PVar "ifaceName") (PVar "typarams") (PTuple (PVar "mname") (PVar "mty") PWild)) (EIf (EApp (EVar "isEmptyL") (EVar "typarams")) (EListLit) (EIf (EApp (EApp (EVar "anyMember") (EApp (EVar "tyVarNames") (EVar "mty"))) (EVar "typarams")) (EListLit) (EBlock (DoLet false false (PVar "noun") (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "typarams")) (ELit (LInt 1))) (ELit (LString "parameter")) (ELit (LString "parameters")))) (DoExpr (EListLit (ETuple (EApp (EVar "firstTyLoc") (EVar "mty")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "method `")) (EApp (EVar "$core.display") (EVar "mname"))) (ELit (LString "` of interface `"))) (EApp (EVar "$core.display") (EVar "ifaceName"))) (ELit (LString "` does not mention the interface "))) (EApp (EVar "$core.display") (EVar "noun"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "backticked")) (EVar "typarams"))))) (ELit (LString ", so it cannot be dispatched"))))))))))
(DTypeSig false "globalCoherenceConflict" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyCon "ImplEnv") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "globalCoherenceConflict" ((PVar "mctx") (PVar "reach") (PVar "env")) (EMatch (EApp (EApp (EApp (EApp (EVar "cohScan") (EApp (EVar "CohSweepGlobal") (EVar "reach"))) (EApp (EApp (EVar "cohRanked") (EVar "mctx")) (EVar "env"))) (EApp (EVar "reverse") (EApp (EApp (EMethodRef "map") (EApp (EVar "cohImplOfRow") (EVar "mctx"))) (EApp (EVar "cohRowsOf") (EVar "env"))))) (EListLit)) (arm (PCon "CohScan" (PVar "hard") (PVar "soft")) () (ETuple (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "hard")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "soft"))))))
(DTypeSig true "graphCoherenceConflict" (TyFun (TyCon "ModuleCtx") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "graphCoherenceConflict" ((PVar "mctx")) (EBlock (DoLet false false (PVar "envs") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value")) (DoExpr (EApp (EApp (EApp (EVar "globalCoherenceConflict") (EVar "mctx")) (EFieldAccess (EVar "envs") "deReach")) (EFieldAccess (EVar "envs") "deImpls")))))
(DTypeSig false "implHeadGround" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "implHeadGround" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "implHeadGround") (EVar "d")))
(DFunDef false "implHeadGround" ((PRec "DImpl" ((rf "tys" None)) true)) (EApp (EVar "isEmptyL") (EApp (EApp (EDictApp "flatMap") (EVar "tyVarNames")) (EVar "tys"))))
(DFunDef false "implHeadGround" (PWild) (EVar "False"))
(DTypeSig false "implHeadParametric" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "implHeadParametric" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "implHeadParametric") (EVar "d")))
(DFunDef false "implHeadParametric" ((PRec "DImpl" ((rf "tys" None)) true)) (EApp (EVar "isNonEmptyL") (EApp (EApp (EDictApp "flatMap") (EVar "tyVarNames")) (EVar "tys"))))
(DFunDef false "implHeadParametric" (PWild) (EVar "False"))
(DTypeSig true "inferDefaultBodies" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "inferDefaultBodies" ((PVar "_env") (PList)) (ELit LUnit))
(DFunDef false "inferDefaultBodies" ((PVar "env") (PCons (PVar "d") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "inferOneIfaceDefaults") (EVar "env")) (EVar "d"))) (DoExpr (EApp (EApp (EVar "inferDefaultBodies") (EVar "env")) (EVar "rest")))))
(DTypeSig false "inferOneIfaceDefaults" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Decl") (TyCon "Unit"))))
(DFunDef false "inferOneIfaceDefaults" ((PVar "env") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "inferOneIfaceDefaults") (EVar "env")) (EVar "d")))
(DFunDef false "inferOneIfaceDefaults" ((PVar "env") (PRec "DInterface" ((rf "name" None) (rf "typarams" None) (rf "typaramKinds" None) (rf "methods" None) (rf "ifaceOrigin" None)) true)) (EBlock (DoLet false false (PVar "dscope") (EApp (EApp (EApp (EVar "declGradedScope") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "typarams")) (EVar "typaramKinds"))) (DoLet false false (PVar "ifaceSchemes") (EApp (EApp (EApp (EVar "methodSchemesPure") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "dscope")) (EVar "methods"))) (DoLet false false (PVar "iface") (ERecordCreate "IfaceRef" ((fa "irName" (EVar "name")) (fa "irOrigin" (EVar "ifaceOrigin"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "inferDefaultMethods") (EApp (EApp (EVar "extendVars") (EVar "env")) (EVar "ifaceSchemes"))) (EVar "iface")) (EVar "dscope")) (EVar "typarams")) (EVar "methods")))))
(DFunDef false "inferOneIfaceDefaults" ((PVar "_env") PWild) (ELit LUnit))
(DTypeSig false "inferDefaultMethods" (TyFun (TyCon "TcEnv") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyCon "Unit")))))))
(DFunDef false "inferDefaultMethods" ((PVar "env") (PVar "iface") (PVar "dscope") (PVar "typarams") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "m") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "inferDefaultMethod") (EVar "env")) (EVar "iface")) (EVar "dscope")) (EVar "typarams")) (EVar "m"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "inferDefaultMethod" (TyFun (TyCon "TcEnv") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "IfaceMethod") (TyCon "Unit")))))))
(DFunDef false "inferDefaultMethod" ((PVar "env") (PVar "iface") (PVar "dscope") (PVar "typarams") (PCon "IfaceMethod" (PVar "mname") (PVar "mty") (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "inferDefaultClauses") (EVar "env")) (EVar "iface")) (ETuple (EVar "typarams") (EVar "mty") (EVar "dscope"))) (EVar "mname")) (EVar "clauses")))
(DFunDef false "inferDefaultMethod" ((PVar "_env") PWild PWild PWild PWild) (ELit LUnit))
(DTypeSig false "inferDefaultClauses" (TyFun (TyCon "TcEnv") (TyFun (TyCon "IfaceRef") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyCon "Unit")))))))
(DFunDef false "inferDefaultClauses" ((PVar "env") (PVar "iface") (PVar "sig") (PVar "mname") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "FunClause" (PVar "pats") (PVar "body")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferMethodBody") (EVar "env")) (EVar "iface")) (EVar "DefaultBody")) (EVar "sig")) (EVar "mname")) (EVar "pats")) (EVar "body"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "inferImplBodies" (TyFun (TyCon "TcEnv") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Decl"))) (TyCon "Unit"))))))
(DFunDef false "inferImplBodies" ((PVar "env") (PVar "ce") (PVar "cur") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "loc") (PVar "d")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "inferOneImpl") (EApp (EApp (EVar "envAtIfSome") (EVar "loc")) (EVar "env"))) (EVar "ce")) (EVar "cur")) (EVar "d"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "uOblIsDecidableNow" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyCon "Bool"))))
(DFunDef false "uOblIsDecidableNow" ((PVar "gctx") (PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o")))) (DoExpr (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "args")) (EApp (EVar "allConcreteHeads") (EVar "args"))))))
(DTypeSig true "inferUserImplBodies" (TyFun (TyCon "TcEnv") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))))
(DFunDef false "inferUserImplBodies" ((PVar "env") (PVar "ce") (PVar "cur") (PVar "decls")) (EBlock (DoLet false false (PVar "impls") (EApp (EApp (EVar "locatedImpls") (EVar "None")) (EVar "decls"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "inferImplBodies") (EVar "env")) (EVar "ce")) (EVar "cur")) (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EVar "implHeadGround") (EApp (EVar "snd") (EVar "i"))))) (EVar "impls")))) (DoLet false false (PVar "implOblsSnap") (EApp (EVar "wSnapshot") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls"))) (DoLet false false (PVar "callSnap") (EApp (EVar "wSnapshot") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "obls"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "inferImplBodies") (EVar "env")) (EVar "ce")) (EVar "cur")) (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EVar "implHeadParametric") (EApp (EVar "snd") (EVar "i"))))) (EVar "impls")))) (DoLet false false (PVar "decidable") (EApp (EVar "uOblIsDecidableNow") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph"))) (DoLet false false (PTuple (PVar "keptImpl") (PVar "openImpl")) (EApp (EApp (EVar "partition") (EVar "decidable")) (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls")) (EApp (EVar "snd") (EVar "implOblsSnap"))))) (DoLet false false (PTuple (PVar "keptCall") (PVar "openCall")) (EApp (EApp (EVar "partition") (EVar "decidable")) (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "obls")) (EApp (EVar "snd") (EVar "callSnap"))))) (DoExpr (EApp (EApp (EVar "wRestore") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls")) (EVar "implOblsSnap"))) (DoExpr (EApp (EApp (EVar "wRestore") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "obls")) (EVar "callSnap"))) (DoExpr (EApp (EApp (EVar "wPushAll") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls")) (EApp (EVar "reverseL") (EVar "keptImpl")))) (DoExpr (EApp (EApp (EVar "wPushAll") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "obls")) (EApp (EVar "reverseL") (EVar "keptCall")))) (DoExpr (EApp (EApp (EApp (EVar "holdDeferredGoals") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "residualUnivRef") "value")) (EBinOp "++" (EApp (EVar "reverseL") (EVar "openImpl")) (EApp (EVar "reverseL") (EVar "openCall")))))))
(DTypeSig false "implBodyHead" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyCon "SigVars") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "implBodyHead" ((PVar "mctx") (PVar "iface") (PVar "tys")) (EBlock (DoLet false false (PVar "written") (EApp (EApp (EVar "implHeadMonos") (EVar "mctx")) (EVar "tys"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "openedHead") (EVar "mctx")) (EVar "iface")) (EVar "tys")) (arm (PCon "None") () (EVar "written")) (arm (PCon "Some" (PVar "opened")) () (EBlock (DoLet false false (PVar "names") (EApp (EApp (EDictApp "flatMap") (EVar "tyVarNames")) (EVar "tys"))) (DoLet false false (PTuple (PVar "tvMap") (PVar "headSig") (PVar "headMonos")) (EApp (EApp (EVar "implHeadScope") (EVar "mctx")) (EVar "opened"))) (DoLet false false (PTuple (PVar "own") (PVar "unknown")) (EApp (EApp (EVar "partition") (ELam ((PVar "b")) (EApp (EApp (EVar "contains") (EApp (EVar "fst") (EVar "b"))) (EVar "names")))) (EVar "tvMap"))) (DoExpr (EApp (EApp (EVar "poisonVars") (EVar "mctx")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "b")) (EApp (EVar "monoUnboundIds") (EApp (EVar "snd") (EVar "b"))))) (EVar "unknown")))) (DoExpr (ETuple (EVar "own") (EVar "headSig") (EVar "headMonos")))))))))
(DTypeSig false "locatedImpls" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Decl"))))))
(DFunDef false "locatedImpls" (PWild (PList)) (EListLit))
(DFunDef false "locatedImpls" ((PVar "derivedFrom") (PCons (PVar "d") (PVar "rest"))) (EMatch (EApp (EVar "implDeclLoc") (EVar "d")) (arm (PCon "Some" (PVar "here")) () (EBinOp "::" (ETuple (EApp (EApp (EVar "orElseLoc") (EVar "here")) (EVar "derivedFrom")) (EVar "d")) (EApp (EApp (EVar "locatedImpls") (EVar "derivedFrom")) (EVar "rest")))) (arm (PCon "None") () (EApp (EApp (EVar "locatedImpls") (EApp (EVar "derivingTypeLoc") (EVar "d"))) (EVar "rest")))))
(DTypeSig false "derivingTypeLoc" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "derivingTypeLoc" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "derivingTypeLoc") (EVar "d")))
(DFunDef false "derivingTypeLoc" ((PRec "DData" ((rf "dataNameLoc" None)) true)) (EVar "dataNameLoc"))
(DFunDef false "derivingTypeLoc" ((PRec "DNewtype" ((rf "newtypeNameLoc" None)) true)) (EVar "newtypeNameLoc"))
(DFunDef false "derivingTypeLoc" (PWild) (EVar "None"))
(DTypeSig false "implDeclLoc" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "implDeclLoc" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "implDeclLoc") (EVar "d")))
(DFunDef false "implDeclLoc" ((PRec "DImpl" ((rf "implSource" None)) true)) (EApp (EVar "Some") (EApp (EVar "implIfaceLoc") (EVar "implSource"))))
(DFunDef false "implDeclLoc" (PWild) (EVar "None"))
(DTypeSig false "inferOneImpl" (TyFun (TyCon "TcEnv") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "Decl") (TyCon "Unit"))))))
(DFunDef false "inferOneImpl" ((PVar "env") (PVar "ce") (PVar "cur") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "reqs" None) (rf "methods" None) (rf "implOrigin" None) (rf "implSource" None)) true)) (EBlock (DoLet false false (PVar "iref") (ERecordCreate "IfaceRef" ((fa "irName" (EVar "iface")) (fa "irOrigin" (EVar "implOrigin"))))) (DoExpr (EMatch (EVar "reqs") (arm (PList) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferPlainImpl") (EVar "env")) (EVar "ce")) (EVar "cur")) (EVar "iref")) (EVar "tys")) (EVar "methods")) (EVar "implSource"))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferRequiresImpl") (EVar "env")) (EVar "ce")) (EVar "cur")) (EVar "iref")) (EVar "tys")) (EVar "reqs")) (EVar "methods")) (EVar "implSource"))))))) (clause (PWild) (ELit LUnit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "inferPlainImpl" (TyFun (TyCon "TcEnv") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyFun (TyCon "ImplSource") (TyCon "Unit")))))))))
(DFunDef false "inferPlainImpl" ((PVar "env") (PVar "ce") (PVar "cur") (PVar "iface") (PVar "tys") (PVar "methods") (PVar "source")) (EBlock (DoExpr (EApp (EApp (EVar "enterLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PTuple (PVar "implTvMap") (PVar "headSig") (PVar "headMonos")) (EApp (EApp (EApp (EVar "implBodyHead") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "iface")) (EVar "tys"))) (DoLet false false (PVar "scopedMethods") (EApp (EApp (EApp (EApp (EVar "scopeImplMethods") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "iface")) (EApp (EApp (EVar "captureScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (EVar "methods"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "noteImplMethods") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "implTvMap")) (EVar "tys")) (EVar "source")) (EVar "scopedMethods"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferImplMethods") (EVar "env")) (EVar "ce")) (EVar "cur")) (EVar "iface")) (EVar "implTvMap")) (EVar "headSig")) (EVar "headMonos")) (EListLit)) (EVar "scopedMethods"))) (DoExpr (EApp (EApp (EVar "exitLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkHeadVarsEscaped") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "iface")) (EVar "implTvMap")) (EVar "headSig"))) (DoExpr (EApp (EApp (EVar "declareImplHead") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "implTvMap")))))
(DTypeSig false "declareImplHead" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyCon "Unit"))))
(DFunDef false "declareImplHead" ((PVar "mctx") (PVar "implTvMap")) (EApp (EApp (EVar "declareRigidVars") (EVar "mctx")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EApp (EVar "intToString") (EApp (EVar "snd") (EVar "r"))))) (EApp (EVar "implHeadTypeVarRoots") (EVar "implTvMap")))))
(DTypeSig false "noteImplMethods" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyCon "ImplSource") (TyFun (TyApp (TyCon "List") (TyCon "ScopedImplMethod")) (TyCon "Unit")))))))
(DFunDef false "noteImplMethods" ((PVar "mctx") (PVar "implTvMap") (PVar "tys") (PVar "source") (PVar "methods")) (EApp (EApp (EDictApp "each") (ELam ((PVar "scoped")) (EApp (EApp (EApp (EApp (EVar "noteDeclaration") (EVar "mctx")) (EFieldAccess (EVar "scoped") "simScope")) (EVar "implTvMap")) (EApp (EVar "Some") (ETuple (EVar "tys") (EVar "source")))))) (EVar "methods")))
(DTypeSig false "inferRequiresImpl" (TyFun (TyCon "TcEnv") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyFun (TyCon "ImplSource") (TyCon "Unit"))))))))))
(DFunDef false "inferRequiresImpl" ((PVar "env") (PVar "ce") (PVar "cur") (PVar "iface") (PVar "tys") (PVar "reqs") (PVar "methods") (PVar "source")) (EBlock (DoExpr (EApp (EApp (EVar "enterLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PTuple (PVar "implTvMap") (PVar "headSig") (PVar "headMonos")) (EApp (EApp (EApp (EVar "implBodyHead") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "iface")) (EVar "tys"))) (DoLet false false (PVar "scopedMethods") (EApp (EApp (EApp (EApp (EVar "scopeImplMethods") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "iface")) (EApp (EApp (EVar "captureScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (EVar "methods"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "noteImplMethods") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "implTvMap")) (EVar "tys")) (EVar "source")) (EVar "scopedMethods"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferImplMethods") (EVar "env")) (EVar "ce")) (EVar "cur")) (EVar "iface")) (EVar "implTvMap")) (EVar "headSig")) (EVar "headMonos")) (EVar "reqs")) (EVar "scopedMethods"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerImplRequires") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "ce")) (EVar "cur")) (EVar "iface")) (EVar "headSig")) (EVar "implTvMap")) (EVar "reqs")) (EVar "scopedMethods"))) (DoExpr (EApp (EApp (EVar "exitLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkHeadVarsEscaped") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "iface")) (EVar "implTvMap")) (EVar "headSig"))) (DoExpr (EApp (EApp (EVar "declareImplHead") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "implTvMap")))))
(DTypeSig false "scopeImplMethods" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyApp (TyCon "List") (TyCon "ScopedImplMethod")))))))
(DFunDef false "scopeImplMethods" ((PVar "mctx") (PVar "iface") (PVar "parent") (PVar "methods")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "method") (PVar "rest"))) (EBlock (DoLet false false (PVar "name") (EApp (EVar "implMethodName") (EVar "method"))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EApp (EApp (EVar "Scopes.freshScope") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EApp (EVar "Some") (EVar "parent"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EFieldAccess (EApp (EApp (EVar "Scopes.scopeFrame") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EVar "parent")) "sfModuleId")) (EApp (EApp (EVar "ImplMethodOwner") (EVar "iface")) (EVar "name")))) (DoExpr (EBinOp "::" (ERecordCreate "ScopedImplMethod" ((fa "simMethod" (EVar "method")) (fa "simScope" (EVar "scope")))) (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "methods"))))
(DTypeSig false "inferImplMethods" (TyFun (TyCon "TcEnv") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyFun (TyApp (TyCon "List") (TyCon "ScopedImplMethod")) (TyCon "Unit")))))))))))
(DFunDef false "inferImplMethods" ((PVar "env") (PVar "ce") (PVar "cur") (PVar "iface") (PVar "implTvMap") (PVar "headSig") (PVar "headMonos") (PVar "reqs") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "m") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferImplMethod") (EVar "env")) (EVar "ce")) (EVar "cur")) (EVar "iface")) (EVar "implTvMap")) (EVar "headSig")) (EVar "headMonos")) (EVar "reqs")) (EVar "m"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "inferImplMethod" (TyFun (TyCon "TcEnv") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyFun (TyCon "ScopedImplMethod") (TyCon "Unit")))))))))))
(DFunDef false "inferImplMethod" ((PVar "env") (PVar "ce") (PVar "cur") (PVar "iface") (PVar "implTvMap") (PVar "headSig") (PVar "headMonos") (PVar "reqs") (PVar "scoped")) (EMatch (EFieldAccess (EVar "scoped") "simMethod") (arm (PCon "ImplMethod" (PVar "mname") (PVar "pats") (PVar "body")) () (EMatch (EApp (EApp (EApp (EApp (EVar "ceMethodTyAt") (EVar "iface")) (EVar "mname")) (EVar "cur")) (EVar "ce")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "sig")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferMethodBody") (EVar "env")) (EVar "iface")) (EApp (EVar "ImplBody") (ERecordCreate "ImplBodySite" ((fa "ibImplTvMap" (EVar "implTvMap")) (fa "ibHeadSig" (EVar "headSig")) (fa "ibHeadMonos" (EVar "headMonos")) (fa "ibRequires" (EVar "reqs")) (fa "ibScope" (EFieldAccess (EVar "scoped") "simScope")))))) (EVar "sig")) (EVar "mname")) (EVar "pats")) (EVar "body")))))))
(DTypeSig false "inferMethodBody" (TyFun (TyCon "TcEnv") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "MethodBodyKind") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "Unit")))))))))
(DFunDef false "inferMethodBody" ((PVar "outer") (PVar "iface") (PVar "kind") (PTuple (PVar "params") (PVar "mty") (PVar "gscope")) (PVar "mname") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "env") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "body"))) (EVar "outer"))) (DoExpr (EApp (EApp (EVar "enterLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "bodyLevel") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "currentLevel") "value")) (DoLet false false (PVar "bodyScope") (EApp (EApp (EApp (EApp (EVar "openMethodBodyScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "iface")) (EVar "mname")) (EVar "kind"))) (DoLet false false (PVar "savedCurrentFn") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "currentFn") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "currentFn")) (EVar "mname"))) (DoLet false false (PVar "oblN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls"))) (DoLet false false (PVar "callN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "obls"))) (DoLet false false (PVar "dictN0") (EApp (EApp (EVar "goalsMark") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (ELit LUnit))) (DoLet false false (PVar "inst") (EApp (EApp (EApp (EApp (EApp (EVar "instantiateMethodBody") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "kind")) (EVar "params")) (EVar "mty")) (EVar "gscope"))) (DoLet false false (PVar "headBefore") (EMatch (EVar "kind") (arm (PCon "ImplBody" (PVar "site")) () (EApp (EVar "implHeadVarRoots") (EApp (EVar "implHeadVars") (EVar "site")))) (arm (PCon "DefaultBody") () (EListLit)))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerMethodBodyGrants") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "iface")) (EVar "mname")) (EApp (EVar "methodBodyHeadMonos") (EVar "kind"))) (EVar "inst")) (EVar "bodyScope"))) (DoExpr (EMatch (EVar "pats") (arm (PList) () (EApp (EApp (EApp (EVar "recordFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "body")) (EFieldAccess (EVar "inst") "mbiContractForce"))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "recordClauseFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "body")) (EApp (EVar "listLen") (EVar "pats"))) (EFieldAccess (EVar "inst") "mbiExpected"))))) (DoLet false false (PVar "loc") (EApp (EApp (EVar "orElseLoc") (EApp (EVar "implBodyLoc") (EVar "body"))) (EApp (EVar "firstTyLoc") (EVar "mty")))) (DoLet false false (PVar "subject") (EApp (EApp (EApp (EVar "methodBodySubject") (EVar "kind")) (EFieldAccess (EVar "iface") "irName")) (EVar "mname"))) (DoLet false false (PVar "contract") (EApp (EApp (EVar "beginEffectContract") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ERecordCreate "DeclaredContract" ((fa "dclBy" (EVar "ByDeclaration")) (fa "dclScope" (EVar "bodyScope")) (fa "dclHeads" (EApp (EVar "methodBodyHeadMonos") (EVar "kind"))) (fa "dclType" (EFieldAccess (EVar "inst") "mbiExpected")) (fa "dclForce" (EFieldAccess (EVar "inst") "mbiContractForce")) (fa "dclContext" (EApp (EApp (EApp (EApp (EVar "methodBodyContext") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "kind")) (EVar "mty")) (EVar "inst"))))))) (DoLet false false (PVar "pins") (ERecordCreate "PinWatch" ((fa "pwVars" (EApp (EVar "Ref") (EBinOp "++" (EApp (EVar "namedTypeRoots") (EVar "headBefore")) (EApp (EVar "typeVarNames") (EFieldAccess (EVar "inst") "mbiSurvivors"))))) (fa "pwRows" (EMatch (EVar "kind") (arm (PCon "ImplBody" (PVar "site")) () (EFieldAccess (EFieldAccess (EVar "site") "ibHeadSig") "svRows")) (arm (PCon "DefaultBody") () (EListLit)))) (fa "pwPins" (EApp (EVar "Ref") (EListLit)))))) (DoLet false false (PVar "bodyEnv") (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcPins" (EApp (EVar "Some") (EVar "pins"))))))))) (DoLet false false (PTuple (PVar "bodyErred") (PVar "check")) (EApp (EApp (EVar "erredDuring") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkMethodBodyAgainst") (EVar "bodyEnv")) (EVar "kind")) (EVar "mname")) (EVar "mty")) (EVar "gscope")) (EVar "inst")) (EVar "pats")) (EVar "body"))))) (DoLet false false (PVar "headMonos") (EApp (EVar "methodBodyHeadMonos") (EVar "kind"))) (DoLet false false (PVar "heldIds") (ELam (PWild) (EApp (EVar "monoRootIdSet") (EBinOp "++" (EBinOp "++" (EVar "headMonos") (EListLit (EFieldAccess (EVar "inst") "mbiExpected"))) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EFieldAccess (EVar "inst") "mbiNamedVars")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "settleDeterminedReads") (EFieldAccess (EVar "env") "teDyn")) (EVar "heldIds")) (EVar "heldIds")) (ELam (PWild) (EBinOp "++" (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls")) (EVar "oblN0")) (EApp (EApp (EVar "callUOblsWindow") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "callN0")))))) (DoLet false false (PVar "addedObls") (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls")) (EVar "oblN0"))) (DoLet false false (PVar "addedCallObls") (EApp (EApp (EVar "callOblsWindow") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "callN0"))) (DoExpr (EApp (EApp (EVar "resolvePendingJoins") (EFieldAccess (EVar "env") "teDyn")) (EVar "bodyLevel"))) (DoLet false false (PVar "bodyRigidIds") (EApp (EVar "heldIds") (ELit LUnit))) (DoLet false false (PVar "bodyObls") (EBinOp "++" (EVar "addedObls") (EApp (EApp (EVar "callUOblsWindow") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "callN0")))) (DoExpr (EApp (EApp (EApp (EVar "improveByUniqueImpl") (EFieldAccess (EVar "env") "teDyn")) (EVar "bodyRigidIds")) (EVar "bodyObls"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "determineGoals") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "bodyRigidIds")) (EListLit)) (EVar "bodyObls"))) (DoLet false false (PVar "bodyIsGeneral") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkMethodRigidityCore") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "subject")) (EVar "mty")) (EVar "headMonos")) (EFieldAccess (EVar "inst") "mbiSurvivors")) (EVar "pins")) (EVar "loc"))) (DoExpr (EMatch (EVar "kind") (arm (PCon "ImplBody" (PVar "site")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkImplHeadRigidity") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "subject")) (EVar "iface")) (EVar "site")) (EVar "headBefore")) (EVar "pins")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstExprLoc") (EVar "body"))) (EVar "loc")))) (arm (PCon "DefaultBody") () (ELit LUnit)))) (DoLet false false (PVar "survivingNumIds") (EMatch (EVar "kind") (arm (PCon "ImplBody" (PVar "site")) () (EApp (EApp (EVar "numChannelRootSet") (EVar "addedObls")) (EBinOp "++" (EFieldAccess (EVar "site") "ibHeadMonos") (EApp (EApp (EApp (EVar "methodLevelConstraintMonos") (EVar "params")) (EVar "mty")) (EFieldAccess (EVar "inst") "mbiNamedVars"))))) (arm (PCon "DefaultBody") () (EApp (EVar "monoRootIdSet") (EListLit (EFieldAccess (EVar "inst") "mbiExpected")))))) (DoLet false false (PVar "methodSig") (EListLit (ETuple (EVar "mname") (EVar "mty") (EFieldAccess (EVar "inst") "mbiSurvivors")))) (DoLet false false (PVar "methodVarIds") (EApp (EVar "sccProtectedSignatureIds") (EVar "methodSig"))) (DoExpr (EApp (EApp (EVar "exitLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "withheld") (EApp (EApp (EVar "finalizeNumBoundary") (EFieldAccess (EVar "env") "teDyn")) (ERecordCreate "NumBoundary" ((fa "nbDisposition" (EApp (EVar "NumBoundaryOwnedMethodBody") (EVar "bodyLevel"))) (fa "nbMembers" (EListLit (EFieldAccess (EVar "inst") "mbiExpected"))) (fa "nbSurvivingIds" (EApp (EApp (EVar "omFromNames") (EApp (EVar "omKeys") (EVar "methodVarIds"))) (EVar "survivingNumIds"))) (fa "nbDefaultObls" (EBinOp "++" (EVar "addedObls") (EApp (EApp (EApp (EVar "calleeNumObls") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "callN0")) (EVar "dictN0")))) (fa "nbAmbiguityObls" (EVar "addedObls")) (fa "nbGuard" (ERecordCreate "NumGuard" ((fa "ngGoals" (EVar "bodyObls")) (fa "ngRigidIds" (EVar "bodyRigidIds")) (fa "ngOuterBelow" (EVar "None"))))))))) (DoExpr (EApp (EApp (EApp (EVar "improveByUniqueImpl") (EFieldAccess (EVar "env") "teDyn")) (EVar "bodyRigidIds")) (EVar "bodyObls"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "determineGoals") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "bodyRigidIds")) (EListLit)) (EVar "bodyObls"))) (DoExpr (EApp (EApp (EVar "enterLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PTuple (PVar "closeErred") (PVar "launderFlagged")) (EApp (EApp (EVar "erredDuring") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "closeMethodBody") (EFieldAccess (EVar "env") "teDyn")) (EVar "iface")) (EVar "kind")) (EVar "mname")) (EVar "contract")) (EVar "check")) (EVar "loc"))))) (DoExpr (EIf (EApp (EVar "not") (EBinOp "&&" (EApp (EVar "gatesBodyCascade") (EVar "kind")) (EBinOp "||" (EVar "bodyErred") (EVar "closeErred")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkMethodEffVarRigidity") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "subject")) (EVar "headMonos")) (EVar "gscope")) (EVar "mty")) (EFieldAccess (EFieldAccess (EVar "inst") "mbiSigVars") "svRows")) (EVar "launderFlagged")) (EFieldAccess (EVar "check") "mbcEagerIndexed")) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "check") "mbcPerformedAt"))) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "exitLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "checkMethodVarsEscaped") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "subject")) (EVar "mty")) (EVar "inst")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstExprLoc") (EVar "body"))) (EVar "loc")))) (DoExpr (EMatch (EVar "kind") (arm (PCon "ImplBody" (PVar "site")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkImplHeadPrerequisites") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "subject")) (EVar "iface")) (EVar "site")) (EVar "inst")) (EVar "mty")) (EVar "addedObls")) (EVar "addedCallObls"))) (arm (PCon "DefaultBody") () (ELit LUnit)))) (DoLet false false (PVar "headSig") (EMatch (EVar "kind") (arm (PCon "ImplBody" (PVar "site")) () (EListLit (ETuple (EVar "mname") (EVar "mty") (EFieldAccess (EVar "site") "ibImplTvMap")))) (arm (PCon "DefaultBody") () (EListLit)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "publishMethodPredGivens") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "mty")) (EVar "inst")) (EVar "bodyScope"))) (DoExpr (EIf (EVar "bodyIsGeneral") (EApp (EApp (EApp (EVar "checkWrittenContext") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ERecordCreate "WrittenContext" ((fa "wcBinder" (EApp (EApp (EVar "DeclaredByMethod") (EVar "subject")) (EVar "mty"))) (fa "wcVarMaps" (EBinOp "++" (EVar "methodSig") (EVar "headSig"))) (fa "wcVars" (EVar "methodVarIds")) (fa "wcRigid" (EVar "bodyRigidIds")) (fa "wcGivens" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodBodyGivens") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "iface")) (EVar "kind")) (EVar "params")) (EVar "mty")) (EVar "inst"))) (fa "wcReported" (EApp (EVar "gateRefutes") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")))))) (EVar "bodyObls")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "rejectUndeterminedVectors") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "bodyRigidIds")) (EVar "omEmpty")) (EVar "addedObls")) (EBinOp "++" (EApp (EApp (EVar "callUOblsWindow") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "callN0")) (EApp (EApp (EApp (EApp (EVar "nestedRequireGoals") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "bodyRigidIds")) (EVar "omEmpty")) (EVar "bodyObls"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "rejectWithheldAmbiguity") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "bodyRigidIds")) (EVar "withheld")) (EVar "bodyObls"))) (DoExpr (EApp (EApp (EVar "declareRigidVars") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EVar "omKeys") (EVar "methodVarIds")))) (DoExpr (EMatch (EVar "kind") (arm (PCon "ImplBody" PWild) () (ELit LUnit)) (arm (PCon "DefaultBody") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "registerReceiverGiven") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "iface")) (EVar "params")) (EVar "inst")) (EVar "bodyScope"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "noteDeclaration") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "bodyScope")) (EFieldAccess (EVar "inst") "mbiNamedVars")) (EVar "None"))))))) (DoLet false false (PVar "restoredFn") (EMatch (EVar "kind") (arm (PCon "ImplBody" PWild) () (ELit (LString ""))) (arm (PCon "DefaultBody") () (EVar "savedCurrentFn")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "currentFn")) (EVar "restoredFn"))) (DoExpr (EApp (EApp (EVar "closeScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit)))))
(DTypeSig false "openMethodBodyScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyFun (TyCon "MethodBodyKind") (TyCon "ScopeId"))))))
(DFunDef false "openMethodBodyScope" ((PVar "mctx") PWild PWild (PCon "ImplBody" (PVar "site"))) (EBlock (DoExpr (EApp (EApp (EVar "openScope") (EVar "mctx")) (EFieldAccess (EVar "site") "ibScope"))) (DoExpr (EFieldAccess (EVar "site") "ibScope"))))
(DFunDef false "openMethodBodyScope" ((PVar "mctx") (PVar "iface") (PVar "mname") (PCon "DefaultBody")) (EBlock (DoLet false false (PVar "parentScope") (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "owner") (ERecordCreate "DefaultBodyIdentity" ((fa "dbiIface" (EVar "iface")) (fa "dbiMethod" (EVar "mname"))))) (DoLet false false (PVar "bodyScope") (EApp (EApp (EApp (EApp (EApp (EVar "Scopes.freshScope") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EApp (EVar "Some") (EVar "parentScope"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EFieldAccess (EApp (EApp (EVar "Scopes.scopeFrame") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EVar "parentScope")) "sfModuleId")) (EApp (EVar "DefaultBodyOwner") (EVar "owner")))) (DoExpr (EApp (EApp (EVar "openScope") (EVar "mctx")) (EVar "bodyScope"))) (DoExpr (EVar "bodyScope"))))
(DTypeSig false "methodBodyContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "MethodBodyKind") (TyFun (TyCon "Ty") (TyFun (TyCon "MethodBodyInstance") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))))
(DFunDef false "methodBodyContext" ((PVar "mctx") (PVar "kind") (PVar "mty") (PVar "inst")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EApp (EApp (EVar "methodLevelPredicateSlots") (EVar "mctx")) (EVar "mty")) (EFieldAccess (EVar "inst") "mbiSigVars")) (EFieldAccess (EVar "inst") "mbiNamedVars"))) (DoExpr (EMatch (EVar "kind") (arm (PCon "ImplBody" (PVar "site")) () (EBinOp "++" (EVar "own") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "requirePredicateSlot") (EVar "mctx")) (EFieldAccess (EVar "site") "ibHeadSig")) (EFieldAccess (EVar "site") "ibImplTvMap"))) (EFieldAccess (EVar "site") "ibRequires")))) (arm (PCon "DefaultBody") () (EVar "own"))))))
(DTypeSig false "instantiateMethodBody" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "MethodBodyKind") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyCon "MethodBodyInstance")))))))
(DFunDef false "instantiateMethodBody" ((PVar "mctx") (PCon "ImplBody" (PVar "site")) (PVar "ifaceParams") (PVar "mty") (PVar "gscope")) (EBlock (DoLet false false (PVar "baseMap") (EApp (EApp (EVar "zip") (EVar "ifaceParams")) (EFieldAccess (EVar "site") "ibHeadMonos"))) (DoLet false false (PTuple PWild (PVar "rows") (PVar "auths")) (EApp (EApp (EApp (EVar "signatureNames") (EVar "mctx")) (EVar "gscope")) (EVar "mty"))) (DoLet false false (PVar "extraMap") (EApp (EApp (EVar "freshTvMap") (EVar "mctx")) (EApp (EApp (EVar "removeAllS") (EVar "ifaceParams")) (EApp (EApp (EVar "removeAllS") (EBinOp "++" (EApp (EApp (EApp (EVar "rowArgNamesIn") (EVar "mctx")) (EVar "gscope")) (EVar "mty")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "auths")))) (EApp (EVar "dedup") (EApp (EVar "tyVarNames") (EVar "mty"))))))) (DoLet false false (PVar "effMap") (EApp (EApp (EApp (EApp (EApp (EVar "sigVarsForWith") (EVar "mctx")) (EVar "gscope")) (EVar "mty")) (EVar "rows")) (EVar "auths"))) (DoLet false false (PVar "mtvs") (EBinOp "++" (EVar "baseMap") (EVar "extraMap"))) (DoLet false false (PTuple (PVar "written") (PVar "scope")) (EApp (EApp (EApp (EVar "recoveredScope") (EVar "mctx")) (EVar "mtvs")) (EVar "mty"))) (DoLet false false (PVar "expected") (EApp (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "effMap")) (EVar "scope")) (EVar "written"))) (DoLet false false (PVar "contractForce") (EApp (EApp (EApp (EApp (EVar "bindingForceFromAst") (EVar "mctx")) (EVar "effMap")) (EVar "mtvs")) (EVar "mty"))) (DoExpr (ERecordCreate "MethodBodyInstance" ((fa "mbiExpected" (EVar "expected")) (fa "mbiContractForce" (EVar "contractForce")) (fa "mbiCheckedForce" (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "bindingForceFromAst") (EVar "mctx")) (EVar "effMap")) (EVar "mtvs")) (EVar "mty")))) (fa "mbiSigVars" (EVar "effMap")) (fa "mbiSurvivors" (EVar "extraMap")) (fa "mbiDeclared" (EApp (EApp (EVar "declaredVarMonos") (EVar "extraMap")) (EVar "effMap"))) (fa "mbiNamedVars" (EVar "mtvs")))))))
(DFunDef false "instantiateMethodBody" ((PVar "mctx") (PCon "DefaultBody") PWild (PVar "mty") (PVar "dscope")) (EBlock (DoLet false false (PTuple (PVar "scheme") (PVar "tvs") (PVar "sigVars")) (EApp (EApp (EApp (EVar "sigToSchemeTvsIn") (EVar "mctx")) (EVar "dscope")) (EVar "mty"))) (DoLet false false (PVar "descriptor") (EApp (EApp (EVar "instantiateMethodTracked") (EVar "mctx")) (EVar "scheme"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "cell") (PVar "bound"))) (EApp (EApp (EVar "boundAuthvar") (EVar "cell")) (EVar "bound")))) (EApp (EApp (EMethodRef "filterMap") (EVar "binderBound")) (EFieldAccess (EVar "descriptor") "mtiResidual")))) (DoLet false false (PVar "subst") (EFieldAccess (EFieldAccess (EVar "descriptor") "mtiSubstitution") "misTypeSubst")) (DoLet false false (PVar "survivors") (EApp (EApp (EVar "defaultSurvivorMap") (EVar "tvs")) (EVar "subst"))) (DoLet false false (PVar "instanceVars") (EApp (EApp (EVar "instantiateSigVars") (EVar "sigVars")) (EFieldAccess (EVar "descriptor") "mtiSubstitution"))) (DoExpr (ERecordCreate "MethodBodyInstance" ((fa "mbiExpected" (EFieldAccess (EVar "descriptor") "mtiBody")) (fa "mbiContractForce" (EFieldAccess (EVar "descriptor") "mtiForce")) (fa "mbiCheckedForce" (ELam (PWild) (EApp (EVar "effrowNorm") (EFieldAccess (EVar "descriptor") "mtiForce")))) (fa "mbiSigVars" (EVar "instanceVars")) (fa "mbiSurvivors" (EVar "survivors")) (fa "mbiDeclared" (EApp (EApp (EVar "declaredVarMonos") (EVar "survivors")) (EVar "instanceVars"))) (fa "mbiNamedVars" (EApp (EApp (EApp (EVar "instantiateNamedMonos") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "tvs")) (EVar "subst"))))))))
(DTypeSig false "instantiateSigVars" (TyFun (TyCon "SigVars") (TyFun (TyCon "MethodInstantiationSubst") (TyCon "SigVars"))))
(DFunDef false "instantiateSigVars" ((PVar "sigVars") (PVar "subst")) (ERecordCreate "SigVars" ((fa "svRows" (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "b")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "cell")) (ETuple (EApp (EVar "fst") (EVar "b")) (EVar "cell")))) (EApp (EApp (EVar "lookupAssocI") (EApp (EVar "effvarIdOf") (EVar "b"))) (EFieldAccess (EVar "subst") "misEffectSubst"))))) (EFieldAccess (EVar "sigVars") "svRows"))) (fa "svAuths" (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "b")) (EMatch (EApp (EApp (EVar "lookupAssocI") (EApp (EVar "authvarIdOf") (EVar "b"))) (EFieldAccess (EVar "subst") "misAuthSubst")) (arm (PCon "Some" (PCon "AVar" (PVar "cell"))) () (EApp (EVar "Some") (ETuple (EApp (EVar "fst") (EVar "b")) (EVar "cell")))) (arm PWild () (EVar "None"))))) (EFieldAccess (EVar "sigVars") "svAuths"))) (fa "svKinds" (EFieldAccess (EVar "sigVars") "svKinds")) (fa "svAlias" (EVar "None")))))
(DTypeSig false "methodBodyHeadMonos" (TyFun (TyCon "MethodBodyKind") (TyApp (TyCon "List") (TyCon "Mono"))))
(DFunDef false "methodBodyHeadMonos" ((PCon "ImplBody" (PVar "site"))) (EFieldAccess (EVar "site") "ibHeadMonos"))
(DFunDef false "methodBodyHeadMonos" ((PCon "DefaultBody")) (EListLit))
(DTypeSig false "gatesBodyCascade" (TyFun (TyCon "MethodBodyKind") (TyCon "Bool")))
(DFunDef false "gatesBodyCascade" ((PCon "ImplBody" PWild)) (EVar "False"))
(DFunDef false "gatesBodyCascade" ((PCon "DefaultBody")) (EVar "True"))
(DTypeSig false "checkMethodBodyAgainst" (TyFun (TyCon "TcEnv") (TyFun (TyCon "MethodBodyKind") (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "MethodBodyInstance") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "MethodBodyCheck"))))))))))
(DFunDef false "checkMethodBodyAgainst" ((PVar "env") (PVar "kind") (PVar "mname") (PVar "mty") (PVar "gscope") (PVar "inst") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "oblSnapshot") (EApp (EVar "wSnapshot") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls"))) (DoLet false false (PVar "indexOnly") (EMatch (EVar "kind") (arm (PCon "ImplBody" PWild) () (EApp (EApp (EApp (EVar "indexOnlyEffVars") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "gscope")) (EVar "mty"))) (arm (PCon "DefaultBody") () (EListLit)))) (DoLet false false (PVar "sites") (EIf (EApp (EVar "isEmptyL") (EVar "indexOnly")) (EVar "None") (EApp (EVar "Some") (EApp (EVar "Ref") (EListLit))))) (DoLet false false (PVar "envSites") (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcPerformSites" (EVar "sites")))))))) (DoLet false false (PTuple (PVar "inferErred") (PVar "inferred")) (EApp (EApp (EVar "erredDuring") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "inferBindingChecked") (EVar "False")) (EVar "envSites")) (EApp (EVar "Some") (EApp (EVar "normalize") (EFieldAccess (EVar "inst") "mbiExpected")))) (EVar "pats")) (EVar "body"))))) (DoLet false false (PVar "actual") (EApp (EVar "fst") (EVar "inferred"))) (DoLet false false (PVar "judging") (EApp (EVar "dynJudging") (EFieldAccess (EVar "env") "teDyn"))) (DoLet false false (PVar "check") (EIf (EBinOp "&&" (EVar "inferErred") (EApp (EVar "gatesBodyCascade") (EVar "kind"))) (ERecordCreate "MethodBodyCheck" ((fa "mbcLaundered" (ELam (PWild) (EListLit))) (fa "mbcEagerIndexed" (EListLit)) (fa "mbcPerformedAt" (EVar "None")))) (EBlock (DoExpr (EMatch (EVar "kind") (arm (PCon "ImplBody" PWild) () (EApp (EApp (EApp (EApp (EVar "rowInto") (EVar "judging")) (EVar "True")) (EApp (EFieldAccess (EVar "inst") "mbiCheckedForce") (ELit LUnit))) (EApp (EVar "effrowNorm") (EApp (EVar "snd") (EVar "inferred"))))) (arm (PCon "DefaultBody") () (ELit LUnit)))) (DoLet false false (PVar "launderMark") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "absorptions"))) (DoLet false false (PVar "declArrows") (EApp (EVar "allArrowEffs") (EFieldAccess (EVar "inst") "mbiExpected"))) (DoLet false false (PVar "actualArrows") (EApp (EVar "allArrowEffs") (EVar "actual"))) (DoLet false false (PVar "eager") (EApp (EApp (EApp (EApp (EApp (EVar "eagerIndexOnlyVars") (EVar "indexOnly")) (EFieldAccess (EFieldAccess (EVar "inst") "mbiSigVars") "svRows")) (EVar "actualArrows")) (EFieldAccess (EVar "inst") "mbiExpected")) (EVar "actual"))) (DoLet false false (PVar "performedAt") (EIf (EApp (EVar "isEmptyL") (EVar "eager")) (EVar "None") (EApp (EApp (EVar "performSiteIn") (EVar "sites")) (EVar "actual")))) (DoLet false false (PVar "bodyDyn") (EMatch (EVar "kind") (arm (PCon "DefaultBody") () (ERecordUpdate (EVar "judging") ((fa "dcMethodMismatch" (EApp (EVar "Some") (EVar "mname")))))) (arm (PCon "ImplBody" PWild) () (EVar "judging")))) (DoLet false false (PVar "valueDyn") (EApp (EApp (EVar "dynAtIfSome") (EApp (EVar "valueSpanLoc") (EVar "body"))) (EVar "bodyDyn"))) (DoLet false false (PVar "unifyDyn") (EMatch (EVar "kind") (arm (PCon "DefaultBody") () (EVar "valueDyn")) (arm (PCon "ImplBody" PWild) () (EApp (EApp (EVar "dynAtIfSome") (EVar "performedAt")) (EVar "valueDyn"))))) (DoLet false false (PVar "unifyErred") (EApp (EVar "fst") (EApp (EApp (EVar "erredDuring") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELam (PWild) (EBlock (DoExpr (EMatch (EVar "kind") (arm (PCon "DefaultBody") () (EApp (EApp (EApp (EApp (EVar "rowInto") (EVar "bodyDyn")) (EVar "True")) (EApp (EFieldAccess (EVar "inst") "mbiCheckedForce") (ELit LUnit))) (EApp (EVar "effrowNorm") (EApp (EVar "snd") (EVar "inferred"))))) (arm (PCon "ImplBody" PWild) () (ELit LUnit)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "unifyInto") (EVar "unifyDyn")) (EVar "True")) (EFieldAccess (EVar "inst") "mbiExpected")) (EVar "actual")))))))) (DoLet false true (PVar "laundered") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "launderEscapeFromLog") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "declArrows")) (EVar "actualArrows")) (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "absorptions")) (EVar "launderMark"))))) (DoExpr (EIf (EBinOp "&&" (EVar "unifyErred") (EApp (EVar "gatesBodyCascade") (EVar "kind"))) (EApp (EApp (EVar "wRestore") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls")) (EVar "oblSnapshot")) (ELit LUnit))) (DoExpr (ERecordCreate "MethodBodyCheck" ((fa "mbcLaundered" (EVar "laundered")) (fa "mbcEagerIndexed" (EVar "eager")) (fa "mbcPerformedAt" (EVar "performedAt")))))))) (DoExpr (EApp (EApp (EVar "settlePatLitsDeclared") (EFieldAccess (EVar "env") "teDyn")) (EListLit (EFieldAccess (EVar "inst") "mbiExpected")))) (DoExpr (EVar "check"))))
(DTypeSig false "closeMethodBody" (TyFun (TyCon "DynCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "MethodBodyKind") (TyFun (TyCon "String") (TyFun (TyCon "EffectContract") (TyFun (TyCon "MethodBodyCheck") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Bool")))))))))
(DFunDef false "closeMethodBody" ((PVar "dyn") (PVar "iface") (PVar "kind") (PVar "mname") (PVar "contract") (PVar "check") (PVar "loc")) (EBlock (DoLet false true (PVar "report") (ELam (PWild) (EMatch (EApp (EFieldAccess (EVar "check") "mbcLaundered") (ELit LUnit)) (arm (PList) () (EVar "False")) (arm (PVar "escaping") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "TEffectLaunder")) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "methodBodyLaunderMsg") (EVar "kind")) (EFieldAccess (EVar "iface") "irName")) (EVar "mname")) (EVar "escaping")))) (DoExpr (EVar "True"))))))) (DoExpr (EMatch (EVar "kind") (arm (PCon "ImplBody" PWild) () (EBlock (DoExpr (EApp (EApp (EVar "finishEffectContract") (EVar "dyn")) (EVar "contract"))) (DoExpr (EApp (EVar "report") (ELit LUnit))))) (arm (PCon "DefaultBody") () (EBlock (DoLet false false PWild (EApp (EVar "report") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "finishEffectContract") (EVar "dyn")) (EVar "contract"))) (DoExpr (EVar "False"))))))))
(DTypeSig false "receiverSlot" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "MethodBodyInstance") (TyCon "PredicateSlot")))))
(DFunDef false "receiverSlot" ((PVar "iface") (PVar "params") (PVar "inst")) (EApp (EApp (EVar "knownPredicateSlot") (EVar "iface")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "tp")) (EApp (EApp (EVar "optionOr") (EApp (EVar "TRigid") (EVar "tp"))) (EApp (EApp (EVar "lookupAssoc") (EVar "tp")) (EFieldAccess (EVar "inst") "mbiNamedVars"))))) (EVar "params"))))
(DTypeSig false "registerReceiverGiven" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "MethodBodyInstance") (TyFun (TyCon "ScopeId") (TyCon "Unit")))))))
(DFunDef false "registerReceiverGiven" ((PVar "gctx") (PVar "iface") (PVar "params") (PVar "inst") (PVar "scope")) (EApp (EApp (EApp (EApp (EVar "registerSlotPredGivens") (EVar "gctx")) (EVar "scope")) (EVar "defaultReceiverOrdinal")) (EListLit (EApp (EApp (EApp (EVar "receiverSlot") (EVar "iface")) (EVar "params")) (EVar "inst")))))
(DTypeSig false "implBodyLoc" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "implBodyLoc" ((PCon "ELoc" (PVar "l") PWild)) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "implBodyLoc" ((PCon "ELam" PWild (PVar "b"))) (EApp (EVar "implBodyLoc") (EVar "b")))
(DFunDef false "implBodyLoc" ((PCon "ELet" PWild PWild PWild (PVar "e1") (PVar "e2"))) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "implBodyLoc") (EVar "e1"))) (EApp (EVar "implBodyLoc") (EVar "e2"))))
(DFunDef false "implBodyLoc" ((PCon "ELetGroup" PWild (PVar "b"))) (EApp (EVar "implBodyLoc") (EVar "b")))
(DFunDef false "implBodyLoc" ((POr (PCon "ELit" PWild) (PCon "EVar" PWild) (PCon "EApp" PWild PWild) (PCon "EMatch" PWild PWild) (PCon "EIf" PWild PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "EFieldAccess" PWild PWild PWild) (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EAnnot" PWild PWild) (PCon "EHeadAnnot" PWild PWild) (PCon "EBlock" PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "EDoOrigin" PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild))) (EVar "None"))
(DTypeSig false "checkMethodRigidityCore" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "PinWatch") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Bool")))))))))
(DFunDef false "checkMethodRigidityCore" ((PVar "mctx") (PVar "subject") (PVar "mty") (PVar "headMonos") (PVar "extraMap") (PVar "pins") (PVar "loc")) (EBlock (DoLet false false (PVar "pinned") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EVar "isUnboundTvar") (EApp (EVar "snd") (EVar "p")))))) (EVar "extraMap")))) (DoLet false false (PVar "survivors") (EApp (EVar "sigTvarIds") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "extraMap")))) (DoLet false false (PVar "refuse") (ELam ((PVar "names") (PVar "message")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TImplTooSpecific")) (EApp (EApp (EApp (EVar "pinnedAt") (EVar "names")) (EVar "pins")) (EVar "loc"))) (EVar "message"))) (DoExpr (EVar "False"))))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "pinned")) (EApp (EApp (EVar "refuse") (EVar "pinned")) (EApp (EApp (EApp (EVar "pinsTyvarMsg") (EVar "subject")) (EVar "mty")) (EVar "pinned"))) (EIf (EBinOp "||" (EApp (EVar "hasDupI") (EVar "survivors")) (EApp (EApp (EVar "anyContainsI") (EVar "survivors")) (EApp (EApp (EDictApp "flatMap") (EVar "monoTyvarIds")) (EVar "headMonos")))) (EApp (EApp (EVar "refuse") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "extraMap"))) (EApp (EApp (EVar "collapsesTyvarsMsg") (EVar "subject")) (EVar "mty"))) (EVar "True"))))))
(DTypeSig false "pinnedAt" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "PinWatch") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "pinnedAt" ((PVar "names") (PVar "pins") (PVar "loc")) (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "p")) (EApp (EApp (EVar "contains") (EApp (EVar "fst") (EVar "p"))) (EVar "names")))) (EFieldAccess (EFieldAccess (EVar "pins") "pwPins") "value")) (arm (PCon "Some" (PTuple PWild (PVar "at"))) () (EApp (EApp (EVar "orElseLoc") (EVar "at")) (EVar "loc"))) (arm (PCon "None") () (EVar "loc"))))
(DTypeSig false "defaultSurvivorMap" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))))
(DFunDef false "defaultSurvivorMap" ((PList) PWild) (EListLit))
(DFunDef false "defaultSurvivorMap" ((PCons (PTuple (PVar "name") (PVar "m")) (PVar "rest")) (PVar "subst")) (EMatch (EApp (EApp (EVar "lookupAssocI") (EApp (EVar "monoTyvarId") (EVar "m"))) (EVar "subst")) (arm (PCon "Some" (PVar "fm")) () (EBinOp "::" (ETuple (EVar "name") (EVar "fm")) (EApp (EApp (EVar "defaultSurvivorMap") (EVar "rest")) (EVar "subst")))) (arm (PCon "None") () (EApp (EApp (EVar "defaultSurvivorMap") (EVar "rest")) (EVar "subst")))))
(DTypeSig false "implHeadVars" (TyFun (TyCon "ImplBodySite") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))))
(DFunDef false "implHeadVars" ((PVar "site")) (EBinOp "++" (EFieldAccess (EVar "site") "ibImplTvMap") (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (ETuple (EApp (EVar "fst") (EVar "r")) (EApp (EVar "TEff") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EApp (EVar "snd") (EVar "r")))))))) (EFieldAccess (EFieldAccess (EVar "site") "ibHeadSig") "svRows"))))
(DTypeSig false "implHeadVarRoots" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "HeadVarRoot")))))
(DFunDef false "implHeadVarRoots" ((PVar "implTvMap")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "p")) (EMatch (EApp (EVar "headVarRootOf") (EApp (EVar "snd") (EVar "p"))) (arm (PCon "Some" (PVar "root")) () (EListLit (ETuple (EApp (EVar "fst") (EVar "p")) (EVar "root")))) (arm (PCon "None") () (EListLit))))) (EVar "implTvMap")))
(DTypeSig false "implHeadTypeVarRoots" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "implHeadTypeVarRoots" ((PVar "implTvMap")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "p")) (EMatch (EApp (EVar "snd") (EVar "p")) (arm (PCon "TypeVarRoot" (PVar "id")) () (EListLit (ETuple (EApp (EVar "fst") (EVar "p")) (EVar "id")))) (arm (PCon "RowVarRoot" PWild) () (EListLit))))) (EApp (EVar "implHeadVarRoots") (EVar "implTvMap"))))
(DTypeSig false "typeVarNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String")))))
(DFunDef false "typeVarNames" ((PVar "vars")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PVar "id"))) (ETuple (EVar "id") (EVar "n")))) (EApp (EVar "implHeadTypeVarRoots") (EVar "vars"))))
(DTypeSig false "namedTypeRoots" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "HeadVarRoot"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String")))))
(DFunDef false "namedTypeRoots" ((PVar "roots")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "n") (PVar "root"))) (EMatch (EVar "root") (arm (PCon "TypeVarRoot" (PVar "id")) () (EListLit (ETuple (EVar "id") (EVar "n")))) (arm (PCon "RowVarRoot" PWild) () (EListLit))))) (EVar "roots")))
(DTypeSig false "headVarsNarrowedBy" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "HeadVarRoot"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "headVarsNarrowedBy" ((PVar "before") (PVar "implTvMap")) (EBlock (DoLet false false (PVar "after") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "name") (PVar "root"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "root")) (EVar "acc")))) (EVar "omEmpty")) (EApp (EVar "reverseL") (EApp (EVar "implHeadVarRoots") (EVar "implTvMap"))))) (DoLet false false (PVar "merged") (EApp (EApp (EVar "rootsMergedInto") (EVar "after")) (EVar "before"))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "headVarNarrowed") (EVar "merged")) (EVar "after"))) (EVar "before"))))))
(DTypeSig false "headVarNarrowed" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "HeadVarRoot")) (TyFun (TyTuple (TyCon "String") (TyCon "HeadVarRoot")) (TyCon "Bool")))))
(DFunDef false "headVarNarrowed" ((PVar "merged") (PVar "after") (PTuple (PVar "name") PWild)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "after")) (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PVar "root")) () (EApp (EApp (EVar "omHasKey") (EApp (EVar "headVarRootKey") (EVar "root"))) (EVar "merged")))))
(DTypeSig false "rootsMergedInto" (TyFun (TyApp (TyCon "OrdMap") (TyCon "HeadVarRoot")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "HeadVarRoot"))) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "rootsMergedInto" ((PVar "after") (PVar "before")) (ELetGroup ((lgb "note" (clause ((PTuple (PVar "sources") (PVar "merged")) (PTuple (PVar "name") (PVar "root0"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "after")) (arm (PCon "None") () (ETuple (EVar "sources") (EVar "merged"))) (arm (PCon "Some" (PVar "root")) () (EBlock (DoLet false false (PVar "key") (EApp (EVar "headVarRootKey") (EVar "root"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "sources")) (arm (PCon "None") () (ETuple (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "root0")) (EVar "sources")) (EVar "merged"))) (arm (PCon "Some" (PVar "source")) () (EIf (EBinOp "==" (EVar "source") (EVar "root0")) (ETuple (EVar "sources") (EVar "merged")) (ETuple (EVar "sources") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EVar "merged"))))))))))))) (EApp (EVar "snd") (EApp (EApp (EApp (EMethodRef "fold") (EVar "note")) (ETuple (EVar "omEmpty") (EVar "omEmpty"))) (EVar "before")))))
(DTypeSig false "headVarRootKey" (TyFun (TyCon "HeadVarRoot") (TyCon "String")))
(DFunDef false "headVarRootKey" ((PCon "TypeVarRoot" (PVar "id"))) (EBinOp "++" (EBinOp "++" (ELit (LString "type ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "id")))) (ELit (LString ""))))
(DFunDef false "headVarRootKey" ((PCon "RowVarRoot" (PVar "id"))) (EBinOp "++" (EBinOp "++" (ELit (LString "row ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "id")))) (ELit (LString ""))))
(DTypeSig false "checkImplHeadRigidity" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "ImplBodySite") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "HeadVarRoot"))) (TyFun (TyCon "PinWatch") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))))))
(DFunDef false "checkImplHeadRigidity" ((PVar "mctx") (PVar "subject") (PVar "iface") (PVar "site") (PVar "before") (PVar "pins") (PVar "loc")) (EMatch (EApp (EApp (EVar "headVarsNarrowedBy") (EVar "before")) (EApp (EVar "implHeadVars") (EVar "site"))) (arm (PList) () (ELit LUnit)) (arm (PVar "narrowed") () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TImplTooSpecific")) (EApp (EApp (EApp (EVar "pinnedAt") (EVar "narrowed")) (EVar "pins")) (EVar "loc"))) (EApp (EApp (EApp (EVar "narrowsImplHeadMsg") (EVar "subject")) (EApp (EApp (EVar "partition") (ELam ((PVar "name")) (EApp (EApp (EVar "contains") (EVar "name")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "namedTypeRoots") (EVar "before")))))) (EVar "narrowed"))) (EApp (EApp (EVar "narrowedImplHead") (EFieldAccess (EApp (EApp (EVar "writtenIfaceHere") (EVar "mctx")) (EVar "iface")) "wiName")) (EVar "site")))))))
(DTypeSig false "checkMethodVarsEscaped" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyCon "MethodBodyInstance") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))))
(DFunDef false "checkMethodVarsEscaped" ((PVar "mctx") (PVar "subject") (PVar "mty") (PVar "inst") (PVar "loc")) (EMatch (EApp (EApp (EVar "escapedVariables") (EVar "mctx")) (EFieldAccess (EVar "inst") "mbiDeclared")) (arm (PList) () (EApp (EApp (EVar "closeDeclared") (EVar "mctx")) (EFieldAccess (EVar "inst") "mbiDeclared"))) (arm (PVar "escaped") () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TImplTooSpecific")) (EVar "loc")) (EApp (EApp (EApp (EVar "escapedMethodVarsMsg") (EVar "subject")) (EVar "mty")) (EVar "escaped"))))))
(DTypeSig false "checkHeadVarsEscaped" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "SigVars") (TyCon "Unit"))))))
(DFunDef false "checkHeadVarsEscaped" ((PVar "mctx") (PVar "iface") (PVar "implTvMap") (PVar "headSig")) (EBlock (DoLet false false (PVar "declared") (EApp (EApp (EVar "declaredVarMonos") (EVar "implTvMap")) (EVar "headSig"))) (DoExpr (EMatch (EApp (EApp (EVar "escapedVariables") (EVar "mctx")) (EVar "declared")) (arm (PList) () (EApp (EApp (EVar "closeDeclared") (EVar "mctx")) (EVar "declared"))) (arm (PVar "escaped") () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TImplTooSpecific")) (EFieldAccess (EVar "mctx") "mcLoc")) (EApp (EApp (EVar "escapedHeadVarsMsg") (EFieldAccess (EVar "iface") "irName")) (EVar "escaped"))))))))
(DTypeSig false "narrowedImplHead" (TyFun (TyCon "String") (TyFun (TyCon "ImplBodySite") (TyCon "String"))))
(DFunDef false "narrowedImplHead" ((PVar "iface") (PVar "site")) (EBlock (DoLet false false (PVar "named") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PVar "root"))) (EMatch (EVar "root") (arm (PCon "TypeVarRoot" (PVar "id")) () (ETuple (EVar "id") (EVar "n"))) (arm (PCon "RowVarRoot" (PVar "id")) () (ETuple (EApp (EVar "effvarNameKey") (EVar "id")) (EVar "n")))))) (EApp (EVar "implHeadVarRoots") (EApp (EVar "implHeadVars") (EVar "site"))))) (DoExpr (EApp (EApp (EVar "join") (ELit (LString " "))) (EBinOp "::" (ELit (LString "impl")) (EBinOp "::" (EVar "iface") (EApp (EApp (EApp (EApp (EVar "ppEach") (EApp (EVar "Ref") (EApp (EVar "typeNamesOf") (EVar "named")))) (EApp (EVar "Ref") (ELit (LInt 0)))) (ELit (LInt 3))) (EFieldAccess (EVar "site") "ibHeadMonos"))))))))
(DTypeSig false "checkImplHeadPrerequisites" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "ImplBodySite") (TyFun (TyCon "MethodBodyInstance") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyCon "Unit"))))))))))
(DFunDef false "checkImplHeadPrerequisites" ((PVar "mctx") (PVar "subject") (PVar "iface") (PVar "site") (PVar "inst") (PVar "mty") (PVar "addedObls") (PVar "addedCallObls")) (EMatch (EApp (EVar "implHeadTypeVarRoots") (EFieldAccess (EVar "site") "ibImplTvMap")) (arm (PList) () (ELit LUnit)) (arm (PVar "roots") () (EBlock (DoLet false false (PVar "givens") (EApp (EApp (EApp (EApp (EApp (EVar "implBodyGivens") (EVar "mctx")) (EVar "iface")) (EVar "site")) (EVar "inst")) (EVar "mty"))) (DoLet false false (PVar "methodIds") (EApp (EVar "sccProtectedSignatureIds") (EListLit (ETuple (ELit (LString "")) (EVar "mty") (EFieldAccess (EVar "inst") "mbiSurvivors"))))) (DoLet false false (PVar "goals") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "oblPredOf") (EFieldAccess (EVar "mctx") "mcGraph"))) (EVar "addedObls")) (EApp (EApp (EDictApp "flatMap") (EVar "callPredOf")) (EVar "addedCallObls")))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "g")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkImplHeadGoal") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "subject")) (EVar "roots")) (EVar "methodIds")) (EVar "givens")) (EVar "g")))) (ELit LUnit)) (EVar "goals")))))))
(DTypeSig false "checkImplHeadGoal" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc"))) (TyCon "Unit"))))))))
(DFunDef false "checkImplHeadGoal" ((PVar "sx") (PVar "subject") (PVar "roots") (PVar "methodIds") (PVar "givens") (PTuple (PVar "iface") (PVar "ds") (PVar "loc"))) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EVar "ds"))) (DoLet false false (PVar "rootIds") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "roots"))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "i")) (EApp (EApp (EDictApp "elem") (EVar "i")) (EVar "rootIds")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (EBlock (DoLet false false (PVar "headIds") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EApp (EVar "intToString") (EApp (EVar "snd") (EVar "r"))))) (EVar "roots"))) (EVar "omEmpty"))) (DoLet false false (PVar "leaves") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "goalResiduals") (ERecordUpdate (EVar "sx") ((fa "sxSite" (EVar "loc"))))) (EApp (EVar "reqWalkStart") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph"))) (EVar "headIds")) (ELam ((PVar "goal") (PVar "vector")) (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "givenAnswers") (EVar "goal")) (EVar "vector"))) (EVar "givens")))) (ELam ((PVar "goal") (PVar "vector")) (EBinOp "&&" (EApp (EApp (EApp (EVar "gateRefutes") (EFieldAccess (EVar "sx") "sxModule")) (EVar "goal")) (EVar "vector")) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "answeredOnlyByBindingHead") (EFieldAccess (EVar "sx") "sxModule")) (EVar "headIds")) (EVar "goal")) (EVar "vector")))))) (EVar "iface")) (EVar "args"))) (DoLet false false (PVar "ofMethod") (ELam ((PVar "leaf")) (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "methodIds")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EApp (EVar "snd") (EVar "leaf")))))) (DoLet false false (PVar "ofLocal") (ELam ((PVar "leaf")) (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph") "graphRun") "localAbs") "lasQuantified") "value")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EApp (EVar "snd") (EVar "leaf")))))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "leaf")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportImplHeadResidual") (EFieldAccess (EVar "sx") "sxModule")) (EVar "subject")) (EVar "roots")) (EVar "givens")) (EVar "loc")) (EVar "leaf")))) (ELit LUnit)) (EApp (EApp (EVar "filterList") (ELam ((PVar "leaf")) (EApp (EVar "not") (EBinOp "||" (EApp (EVar "ofMethod") (EVar "leaf")) (EApp (EVar "ofLocal") (EVar "leaf")))))) (EVar "leaves"))))) (ELit LUnit)))))
(DTypeSig false "methodBodyGivens" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "MethodBodyKind") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyCon "MethodBodyInstance") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))))))
(DFunDef false "methodBodyGivens" ((PVar "mctx") (PVar "iface") (PCon "ImplBody" (PVar "site")) PWild (PVar "mty") (PVar "inst")) (EApp (EApp (EApp (EApp (EApp (EVar "implBodyGivens") (EVar "mctx")) (EVar "iface")) (EVar "site")) (EVar "inst")) (EVar "mty")))
(DFunDef false "methodBodyGivens" ((PVar "mctx") (PVar "iface") (PCon "DefaultBody") (PVar "params") (PVar "mty") (PVar "inst")) (EApp (EApp (EVar "withKnownSupers") (EVar "mctx")) (EBinOp "::" (EApp (EApp (EApp (EVar "receiverSlot") (EVar "iface")) (EVar "params")) (EVar "inst")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "constraintPredicateSlot") (EVar "mctx")) (EFieldAccess (EVar "inst") "mbiSigVars")) (EFieldAccess (EVar "inst") "mbiNamedVars"))) (EApp (EVar "sigConstraintsOf") (EVar "mty"))))))
(DTypeSig false "implBodyGivens" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "ImplBodySite") (TyFun (TyCon "MethodBodyInstance") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))))))
(DFunDef false "implBodyGivens" ((PVar "mctx") (PVar "iface") (PVar "site") (PVar "inst") (PVar "mty")) (EBlock (DoLet false false (PVar "declared") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "requirePredicateSlot") (EVar "mctx")) (EFieldAccess (EVar "site") "ibHeadSig")) (EFieldAccess (EVar "site") "ibImplTvMap"))) (EFieldAccess (EVar "site") "ibRequires")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "constraintPredicateSlot") (EVar "mctx")) (EFieldAccess (EVar "inst") "mbiSigVars")) (EFieldAccess (EVar "inst") "mbiNamedVars"))) (EApp (EVar "sigConstraintsOf") (EVar "mty"))))) (DoExpr (EBinOp "::" (EApp (EApp (EVar "knownPredicateSlot") (EVar "iface")) (EFieldAccess (EVar "site") "ibHeadMonos")) (EApp (EApp (EVar "withKnownSupers") (EVar "mctx")) (EVar "declared"))))))
(DTypeSig false "requirePredicateSlot" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Require") (TyCon "PredicateSlot"))))))
(DFunDef false "requirePredicateSlot" ((PVar "mctx") (PVar "headSig") (PVar "implTvMap") (PRec "Require" ((rf "requireHead" (PVar "h")) (rf "requireArgs" (PVar "rargs")) (rf "requireOrigin" (PVar "o"))) false)) (EApp (EApp (EVar "knownPredicateSlot") (ERecordCreate "IfaceRef" ((fa "irName" (EVar "h")) (fa "irOrigin" (EVar "o"))))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "headSig")) (EVar "implTvMap"))) (EVar "rargs"))))
(DTypeSig false "constraintPredicateSlot" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Constraint") (TyCon "PredicateSlot"))))))
(DFunDef false "constraintPredicateSlot" ((PVar "mctx") (PVar "sigVars") (PVar "tvs") (PRec "Constraint" ((rf "constraintHead" (PVar "h")) (rf "constraintArgs" (PVar "cargs")) (rf "constraintOrigin" (PVar "o"))) false)) (EApp (EApp (EVar "knownPredicateSlot") (ERecordCreate "IfaceRef" ((fa "irName" (EVar "h")) (fa "irOrigin" (EVar "o"))))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "sigVars")) (EVar "tvs"))) (EVar "cargs"))))
(DTypeSig false "reportImplHeadResidual" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "Unit"))))))))
(DFunDef false "reportImplHeadResidual" ((PVar "mctx") (PVar "subject") (PVar "roots") (PVar "givens") (PVar "loc") (PTuple (PVar "iface") (PVar "args"))) (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (DoLet false false (PVar "headIds") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "roots"))) (DoLet false false (PVar "named") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (ETuple (EApp (EVar "snd") (EVar "p")) (EApp (EVar "fst") (EVar "p"))))) (EVar "roots"))) (DoLet false false (PVar "rendered") (EApp (EApp (EApp (EApp (EVar "ppEach") (EApp (EVar "Ref") (EApp (EVar "typeNamesOf") (EVar "named")))) (EApp (EVar "Ref") (ELit (LInt 0)))) (ELit (LInt 3))) (EVar "args"))) (DoLet false false (PVar "written") (EApp (EApp (EVar "writtenIfaceHere") (EVar "mctx")) (EVar "iface"))) (DoLet false false (PVar "pred") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "written") "wiName"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString " "))) (EVar "rendered")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "ids")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "headIds")))) (EVar "ids")))) (ELit LUnit) (EIf (EApp (EApp (EVar "allList") (ELam ((PVar "i")) (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "headIds")))) (EVar "ids")) (EBlock (DoLet false true (PVar "vectorOf") (ELam ((PVar "s")) (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EVar "s") "psArgs")))) (DoLet false false (PVar "stating") (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "slotHasTypes") (EVar "iface")) (EVar "args"))) (EVar "givens"))) (DoLet false false (PVar "msg") (EMatch (ETuple (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EVar "args")) (EVar "rendered")) (arm PWild ((GBool (EBinOp "&&" (EBinOp ">" (EApp (EVar "listLen") (EVar "stating")) (ELit (LInt 1))) (EApp (EApp (EVar "hasIndexOutside") (EApp (EApp (EDictApp "flatMap") (EVar "vectorOf")) (EVar "givens"))) (EVar "args"))))) (EApp (EApp (EApp (EApp (EVar "undecidedPredicateMsg") (EVar "subject")) (EVar "named")) (EFieldAccess (EVar "written") "wiName")) (EApp (EApp (EMethodRef "map") (EVar "vectorOf")) (EApp (EApp (EVar "take") (ELit (LInt 2))) (EVar "stating"))))) (arm (PTuple (PList (PCon "TVar" PWild)) (PList (PVar "vname"))) () (EApp (EApp (EApp (EVar "undeclaredImplPrerequisiteMsg") (EVar "subject")) (EFieldAccess (EVar "written") "wiName")) (EVar "vname"))) (arm PWild () (EApp (EApp (EVar "undeclaredImplPredicateMsg") (EVar "subject")) (EVar "pred"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "pushNamingIface") (EVar "mctx")) (EVar "TImplMissingRequires")) (EVar "loc")) (EVar "written")) (EVar "msg")))) (EIf (EApp (EApp (EApp (EApp (EVar "answeredOnlyByBindingHead") (EVar "mctx")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EApp (EVar "intToString") (EApp (EVar "snd") (EVar "r"))))) (EVar "roots"))) (EVar "omEmpty"))) (EVar "iface")) (EVar "args")) (EBlock (DoLet false false (PVar "fixed") (EApp (EVar "dedup") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EIf (EApp (EApp (EVar "containsI") (EApp (EVar "snd") (EVar "r"))) (EVar "ids")) (EListLit (EApp (EVar "fst") (EVar "r"))) (EListLit)))) (EVar "roots")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TImplMissingRequires")) (EVar "loc")) (EApp (EApp (EApp (EVar "implGoalFixesHeadMsg") (EVar "subject")) (EVar "pred")) (EVar "fixed"))))) (EIf (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "omEmpty")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args")))) (EApp (EApp (EApp (EApp (EVar "reportUndeterminedNoImpl") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "loc")) (ELit LUnit))))))))
(DTypeSig false "methodLevelConstraintMonos" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "methodLevelConstraintMonos" ((PVar "ifaceParams") (PVar "mty") (PVar "tvMap")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "name")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "tvMap")) (arm (PCon "Some" (PVar "m")) () (EListLit (EVar "m"))) (arm (PCon "None") () (EListLit))))) (EApp (EApp (EVar "methodLevelConstraintVarNames") (EVar "ifaceParams")) (EVar "mty"))))
(DTypeSig true "calleeNumObls" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "UObligation"))))))
(DFunDef false "calleeNumObls" ((PVar "mctx") (PVar "callN0") (PVar "dictN0")) (EBinOp "++" (EApp (EApp (EVar "numCallObls") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "callUOblsWindow") (EVar "mctx")) (EVar "callN0"))) (EApp (EApp (EVar "numDictObls") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "dictAppsSince") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "dictN0")))))
(DTypeSig true "numCallObls" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "UObligation")))))
(DFunDef false "numCallObls" ((PVar "_gctx") (PList)) (EListLit))
(DFunDef false "numCallObls" ((PVar "gctx") (PCons (PVar "o") (PVar "rest"))) (EMatch (ETuple (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName") (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o"))) (arm (PTuple (PLit (LString "Num")) (PList (PVar "mono"))) () (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkMethodOccObl") (EApp (EApp (EVar "builtinIfaceRef") (EVar "gctx")) (EVar "BNum"))) (EListLit (ELit (LString "a")))) (EApp (EVar "TyVar") (ELit (LString "a")))) (EVar "mono")) (EListLit)) (EVar "PNumLit")) (EFieldAccess (EVar "o") "loc")) (EFieldAccess (EVar "o") "uoScope")) (EApp (EApp (EVar "numCallObls") (EVar "gctx")) (EVar "rest")))) (arm PWild () (EApp (EApp (EVar "numCallObls") (EVar "gctx")) (EVar "rest")))))
(DTypeSig false "numDictObls" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "PendingDictApp")) (TyApp (TyCon "List") (TyCon "UObligation")))))
(DFunDef false "numDictObls" ((PVar "_gctx") (PList)) (EListLit))
(DFunDef false "numDictObls" ((PVar "gctx") (PCons (PVar "app") (PVar "rest"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "p")) (EIf (EBinOp "==" (EApp (EVar "fst") (EVar "p")) (ELit (LString "Num"))) (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mkMethodOccObl") (EApp (EApp (EVar "builtinIfaceRef") (EVar "gctx")) (EVar "BNum"))) (EListLit (ELit (LString "a")))) (EApp (EVar "TyVar") (ELit (LString "a")))) (EApp (EVar "snd") (EVar "p"))) (EListLit)) (EVar "PNumLit")) (EFieldAccess (EVar "app") "pdaLoc")) (EFieldAccess (EVar "app") "pdaScope"))) (EListLit)))) (EApp (EApp (EVar "zip") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EFieldAccess (EVar "i") "irName"))) (EFieldAccess (EVar "app") "pdaIfaces"))) (EFieldAccess (EVar "app") "pdaMonos"))) (EApp (EApp (EVar "numDictObls") (EVar "gctx")) (EVar "rest"))))
(DTypeSig true "checkImplOrphans" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "ImplEnv") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "checkImplOrphans" ((PVar "mctx") (PVar "mid") (PVar "env") (PVar "cur")) (EBlock (DoLet false false (PVar "increments") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "config") "value") "tcIncrements")) (DoLet false true (PVar "increment") (ELam ((PVar "other")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "increments")) (EApp (EApp (EVar "omHasKey") (EVar "other")) (EVar "increments"))))) (DoLet false false (PVar "sc") (EApp (EVar "kindScopeOf") (EVar "mctx"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EVar "orphanRowCheck") (EVar "mctx")) (EVar "increment")) (EApp (EApp (EVar "implOwnerOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "mid")))) (EApp (EApp (EVar "filterList") (ELam ((PVar "row")) (EBlock (DoLet false false (PTuple (PVar "iface") (PVar "tys") PWild) (EApp (EVar "ieRowTriple") (EVar "row"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "ifaceTakes") (EVar "sc")) (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName")) (EApp (EVar "listLen") (EVar "tys"))))))) (EApp (EApp (EVar "ieRowsOwnedBy") (EVar "cur")) (EVar "env")))))))
(DTypeSig false "implOwnerOf" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyCon "ImplOwner"))))
(DFunDef false "implOwnerOf" ((PVar "gctx") (PVar "mid")) (EBlock (DoLet false false (PVar "config") (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value")) (DoLet false false (PVar "owned") (EIf (EBinOp "==" (EVar "mid") (ELit (LString "__user__"))) (EFieldAccess (EVar "config") "tcFlatEntryIsStdlib") (EBinOp "||" (EBinOp "==" (EVar "mid") (EVar "preludeModuleId")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "config") "tcStdlibOwned"))))) (DoExpr (EIf (EVar "owned") (EApp (EVar "StdlibModule") (EVar "mid")) (EApp (EVar "UserModule") (EVar "mid"))))))
(DTypeSig false "orphanRowCheck" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "ImplOwner") (TyFun (TyCon "ImplRow") (TyCon "Unit"))))))
(DFunDef false "orphanRowCheck" ((PVar "mctx") (PVar "increment") (PVar "owner") (PVar "row")) (EBlock (DoLet false false (PTuple (PVar "iface") (PVar "tys") PWild) (EApp (EVar "ieRowTriple") (EVar "row"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "implPlacementAmong") (EVar "increment")) (EVar "owner")) (EVar "iface")) (EVar "tys")) (arm (PCon "Orphan" PWild) ((GBool (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "openedHead") (EVar "mctx")) (EVar "iface")) (EVar "tys"))))) (ELit LUnit)) (arm (PCon "Orphan" (PVar "homes")) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TOrphanImpl")) (EApp (EVar "ieRowLoc") (EVar "row"))) (EApp (EApp (EApp (EVar "orphanImplMsg") (EFieldAccess (EVar "iface") "irName")) (EApp (EVar "orphanHeadText") (EVar "tys"))) (EVar "homes")))) (arm PWild () (ELit LUnit))))))
(DTypeSig false "orphanHeadText" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "String")))
(DFunDef false "orphanHeadText" ((PList (PVar "t"))) (EApp (EVar "ppTy") (EVar "t")))
(DFunDef false "orphanHeadText" ((PVar "tys")) (EApp (EApp (EVar "join") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EVar "ppTyAtom")) (EVar "tys"))))
