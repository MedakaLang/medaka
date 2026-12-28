# META
source_lines=4384
stages=DESUGAR,MARK
# SOURCE
-- tc_module: the per-module check in one order: declarations, top-level groups, test and prop
-- bodies, final checks, the graph-end entry that runs the stamp queue's drain with the sticky
-- type-error cells restored (`checkGraphFinish`; the queue itself is `tc_stamp`), the
-- scope-invariant check of the stamped bodies (`groupRefFaults`, `tailRefFaults`),
-- and the registration of imported declarations (the import-overlay rows: `registerImportOverlay`,
-- `overlay*`, `cached*`, `importOverlayDecls`, `reexported*Decl`, `useDefinerRows`). The mark pass, including the module's begin and finish rows
-- (`beginModuleMarking`, `finishModuleMarking`), is `tc_mark`.
--
-- Spec: TYPECHECK-CONTRACTS section 3 (scoped scheduling); DICT section 4.2, section 7.1; HM-CORE
-- section 5 (owed, #2555).
--
-- Placement: declarations are placed by R1-R6 of the Phase 4 module table,
-- compiler/ARCHITECTURE-PLAYBOOK.md section 6.
-- Closure rule: this module may not import `types.typecheck`.

import types.tc_mark.{
  beginModuleMarking, finishModuleMarking, markGroupClauses,
  markRecursiveOccurrences, preludeDictNamesIn, scopeClassIn
}
import support.diag_codes.{DiagCode(..)}
import support.stage_count.{enterPass}
import support.region.{RegionSite(..), withRegion}
import frontend.resolved_check.{
  GlobalStanding(..),
  RefFault,
  clauseGlobalFaults,
  clauseOneIn,
  clauseRefFaults,
  declOriginFaults,
  localGlobalFaults,
  localRefFaults,
  refFaultLoc,
  refFaultMessage,
}
import frontend.ast.{
  binopDispatchMethod, unopMethod, BinderId(..), ConPayload(..), EvId,
  NameRef(..), Route, Decl(..), Expr(..), FunClause(..), Ident(..), LetBind(..),
  Loc(..), Ns(..), Pat(..), PropParam(..), Super(..), Ty(..), TyConOrigin(..),
  UseMember(..), UsePath(..), Variant(..), identModule, identityName,
  ifaceIdentity, mkIdent, orElseLoc
}
import types.scopes.{ScopeOwner(..)}
import types.tc_types.{
  DeclaredIndices(..), emptyMethodRowUniverse, qualPrepend, QualTable,
  MethodSchemeRow, MethodRowUniverse(..), AliasKeyBinding(..),
  funSlotTableWithout, setFunConstraintDeclared, setMethodPredicateSlots,
  ScopeClass(..), BuiltinClasses(..), CeRow(..), CheckRunSeed(..), ClassEnv(..),
  ConstraintReg(..), DeclaringBinder(..), WrittenContext(..), DeclEnvModule(..),
  DynCtx(..), DeclEnvs(..), OverlayHit(..), DrainFinding(..), EnvBinding(..),
  GoalKind(..), GraphCtx(..), GraphMarks(..), GroupCtx(..), HeldVerdict(..),
  ImplEnv(..), LiveGoal(..), LocalBinder(..), MethodPredicateSlot(..),
  ModuleBindings(..), ModuleCtx(..), ModuleMarking(..), ModuleSeed(..),
  NumBoundary(..), NumBoundaryDisposition(..), NumGuard(..), ObligationSite(..),
  RecordInfo(..), ScopedMember(..), ScopedScheme(..), StampCtx(..), TcEnv(..),
  UObligation(..), dynFor
}
import types.repr.{
  IfaceRef(..), Mono(..), Scheme(..), Tyvar(..), VecObl(..), normalize,
  ppSchemeCon
}
import map.{Map, entries}
import support.name_index.{niFromPairs}
import support.ordmap.{
  omDelete, omEmpty, omFromNames, omFromPairs, omHasKey, omInsert, omKeys,
  omLookup, OrdMap
}
import types.evidence.{ScopeId(..)}
import types.registry.{
  identKey, regKeyOfTab, regKeyRender, SpellingPop, spEmpty, spInsert, spLookup,
  spLookupIdent
}
import types.effect_solver.{SummaryFailure}
import types.publish.{
  EntryTables(..), PubScheme(..), ScopeNames(..), TcDiag(..), Behind(..),
  freezePub, freezeRows, noEntryTables, publishBindings
}
import types.tc_env.{
  aliasTable, ordinaryEnvBinding, addCtor, bindingWithStandalone, ceLookupAt,
  ceRowDoneKey, ceRowIface, ceRowIfaceName, ceRowLoc, ceRowOrd, ceRowSupers,
  ceRowsVisibleAt, aliasOwnAt, aliasUniverseAt, declEnvRowVisible,
  declEnvSiblingSees, declEnvVisibleTo, declEnvsOrdOf, declTopFnNames,
  emptyMethodModulePredicateSlots, extendBindings, extendLocalVar,
  extendMethodRows, extendTermBindings, extendVars, funDefs, ieUniverse,
  ieScopedFor, ifaceMethodNames, ifaceTabKey, importedBindings, importLocFor,
  legacyMethodSchemes, methodRowsByIdentity, methodSlotKey, namesToSet,
  publicDataDecl, publicDataDecls, withCtors
}
import types.tc_decls.{
  addFieldOwners, astTypeFreshTbl, builtinClassesGo, builtinClassesOf,
  declEnvSeedDataUniverse, ifaceMethodSchemeRows, methodContexts,
  importerDefiners, isAliasDecl, withDeclaredKinds, loadDataUniverse,
  recordDeclKinds, registerAllData, registerAllDataScoped, registerData,
  rejectCyclicAliases, numLitRowIn, sigToScheme
}
import types.tc_scope.{
  withoutAliasRows, isAliasRowName, aliasConstraintEntries,
  aliasMethodSpellings, aliasQualifiedMethodEntries, annotateImportedMethodRows,
  declCtorNamed, importedMemberBindingNames, insertCtorPop, insertRecordPop,
  nameableIfaceMethodSet, nameableIfaceRows, reportAmbiguousImportsIn,
  resolveMemberRows, schemeOblEntriesFor
}
import types.tc_mono.{
  dedupI, groupArgUnboundIds, monoScheme, monoUnboundIds, monoVarCells,
  schemeMono, tconBuiltin, testExpectation, tyvarId, unquantifiedAuthIds,
  unquantifiedRowIds, effectCells, substMono, schemeIds, effectRoots, authIdsIn,
  loneAuthIds
}
import support.util.{
  allList,
  anyList,
  contains,
  dedupBy,
  filterList,
  isEmptyL,
  isNonEmptyL,
  listLen,
  lookupAssoc,
  orElseOpt,
  reverseL,
  zipL,
  preludeModuleId,
}
import types.tc_occurrence.{argDispatchIndicesById}
import types.stored_reads.{valueOwner}
import types.tc_init.{
  InitInputs(..), StoredFacts, InitViolation(..), aliasImports, bindsValue,
  initInputsAt, initOrder, initRulesAndOrder, initValueGraphOf,
  narrowSolvedSites, narrowablePart, storeRowsOf, storedDefsOf, storedFactsAt
}
import types.value_main.{
  MainSpelling(..), definesTopMain, mainUseSite, mainUsedMsg
}
import types.tc_solve.{
  equateGoalIndices, returnPosMethodNames, goalsMark, goalsSince, goalWindowOf,
  improveByUniqueImpl, outerRigidIds, refileDeterminedRows,
  settleDeterminedReads, uOblArgs
}
import types.effect_authority.{Authority(..), authvarId, authVars}
import types.effect_domain.{Param(..)}
import types.tc_carried.{
  goalRoles, goalsReachingOut, quantifyStatedContext, suppliedByContext
}
import types.tc_effects.{
  DeclaredBy(..),
  DeclaredContract(..),
  beginEffectContract,
  beginEffectSummaryScope,
  borrowedEffectCells,
  checkEffectEscape,
  checkUndeterminedRetEffVars,
  closeModuleRows,
  finishEffectContract,
  holdDeclared,
  releaseDeclared,
  finishEffectSummaryScopeKeeping,
  flushPendingEscapes,
  freshEffectSummary,
  memberEffectRoots,
  reportEffectSummaryFailures,
}
import types.tc_grants.{
  clausesOf, recordForcedBound, recordForcedFileBound, recordMethodGrants,
  recordTopGrants, settleModuleFileBounds
}
import types.tc_state.{
  mctxAtIfSome, callUOblsWindow, checkRunResidue, currentScopeStore,
  dynAtIfSome, dynJudging, envAtIfSome, freshModuleCtx, mctxAt, plainModuleSeed,
  seedCheckRunOver, wMark, wWindow
}
import frontend.exhaust.{OracleAcc}
import types.tc_solve_check.{
  callOblsWindow, checkCallObligationsU, checkWrittenContext,
  defaultLiveNumRoots, gateRefutesSigned, declaredPredicateSlots,
  withKnownSupers, finalizeNumBoundary, numGoalsByVar, funSlotTableAfterPass,
  idSetOf, numConstrainedIds, registerConstraintRegs,
  registerInferredConstraints, rejectUndeterminedVectors, rejectUnsuppliedCalls,
  rejectWithheldAmbiguity, setModulePredicateSlots, settleWrittenGoals,
  tiedSurvivors, undeterminedVectorVerdict
}
import types.tc_global.{
  calleeNumObls, checkCoherence, checkGradedImplHeads, checkImplCompletenessMap,
  checkPhantomMethods, checkSuperImpls, inferDefaultBodies, inferUserImplBodies,
  numCallObls
}
import types.tc_stamp.{InitStep, drainStampQueueArming, enqueueStampCtx}
import types.tc_error_causes.{importedInt, reportsByCause}
import types.tc_lambda_hint.{lambdaParamHelps}
import types.tc_unify.{
  openScope, captureScope, closeScope, enterLevel, exitLevel, freshVar,
  generalize, isPoisoned, lookupSchemeObls, qualConstraintKey,
  resolvePendingJoins, rowInto, settleFieldReads, settlePatLitsDeclared, unify,
  unifyIn, unifyInto, widenOpenedFor, bindRow, freshEffvar,
  producedSlotCovariants, refusedVar
}
import types.tc_decls_types.{
  checkDeclaredKinds, checkImplOrphans, implHeadStands, kindScopeOf,
  checkDeclAuthorityUses, checkEffectParams, checkExternAliases, refuseBinderRow
}
import types.tc_infer.{
  checkDeferredMatches, checkFixedWidthLiterals, settleIndexDiscards,
  checkWideLiterals, contractBinding, declareRigidVars, inferExpected,
  inferMemberClauses, preunifySigsEx, valueSpanLoc
}
import types.tc_groups.{
  GoalMarks(..), checkLetRecDecls, checkRecursiveValue, checkSigsEscaped,
  checkSigsFixedByExpansive, checkSigsOverExpansive, checkSigsTooGeneral,
  publishContracts, standingSignatures, declRefNames, depGraphMap,
  groupCallGoals, groupClauses, groupNames, isLetrecGroup, isSyntacticLambda,
  memberForce, memberVerdicts, determineGoals, nestedRequireGoals,
  contextualMembers, quantifiableAuthorities, registerSchemeObligations,
  quantifyGoalVars, sccProtectedSignatureIds, sccSchemes
}
import types.tc_diag_text.{
  cyclicSuperIfaceMsg, cyclicValueHelp, cyclicValueMsg, openExportHelp,
  openExportMsg, ordinalSentinelMsg, topLevelEffectMsg
}
import types.effect_rows.{
  Atom(..), EffRow(..), Effvar(..), builtinLabel, effrowNorm, effvarId, pureRow
}
import frontend.desugar.{exprSpanLoc, joinLocs, moduleAliases}
import types.tc_foreign.{
  claimSymbols, directExternSigs, externDecls, foreignSymbolsOf,
  ffiCheckExternsCrossable, ffiCheckExternsLabelled, ffiCheckExternSymbols,
  ffiStampMode, nonGeneratedExternDecls
}
import frontend.ast_walk.{firstExprLoc}
import frontend.resolve.{stampDeclWith, stampTopScope}
import types.iface_spelling.{usePathsOf}
import list.{findMap, head, last, partition, take, updateAt}
import string.{splitOnce, stripPrefix}
import types.effect_bindings.{newBindingSummary}
import types.tc_diag.{
  leavingSaidErrors, pushTypeError, pushTypeErrorAt, pushTypeErrorHelpFixAt,
  pushTypeErrorOnce, typeScopeIn
}
import types.tc_elab.{selfDeclArities, selfDeclMask}
import types.tc_pat.{recordBinderType, recordHoverBinder, settleDeferredPatLits}
import types.tc_infer_records.{recordFieldNames}
import types.invocation_basis.{recordInvocationView}
import types.tc_decls_variance.{seedParamPolarityFixpointScoped}
import support.scc.{tarjanSCCs}
import frontend.visibility.{
  carriedRows, explicitOverWild, exportedValueNames, namesWritten, pubUsePaths,
  useModId, writtenImportsOf
}
import map as IdMap
import types.effect_solver as EffectSolver
import types.scopes as Scopes

-- Each channel's length as this module begins.
graphMarksNow : GraphCtx -> Unit -> GraphMarks
graphMarksNow gctx _ = GraphMarks {
  mGoals = gctx.graphRun.goalsN.value,
  mNumlit = gctx.graphRun.numlitN.value,
}

recordModuleStart : GraphCtx -> String -> Unit
recordModuleStart gctx mid =
  gctx.graphRun.moduleRanges :=
    (mid, graphMarksNow gctx ()) :: gctx.graphRun.moduleRanges.value

-- Generalize each captured local binding's (now-solved) mono into a Scheme for
-- the LSP hover fallback (see localBindRefs).  Runs at the end of inference when
-- currentLevel is back at the top, so a still-free local var quantifies cleanly
-- to `a`; a ground var (e.g. a `let` bound to a String) renders concretely.
mapLocalSchemes : ModuleCtx ->
  List LocalBinder ->
  List (String, PubScheme, Option Loc)
mapLocalSchemes mctx = map (b => (
  b.lbName,
  PubScheme {
    psScheme = generalize mctx b.lbMono,
    psContext = b.lbContext,
  },
  b.lbLoc,
))

-- Seed the table from the declaration list THIS pass treats as the prelude, so that a
-- synthetic occurrence's key and the prelude's own `impl Num Int` key agree.
--
-- The source list is chosen for symmetry with the impl rows' keys, which is what
-- correctness depends on — not for tidiness.  The impl side is keyed off
-- `DImpl.implOrigin`, so this side must read the origin of the interface declaration
-- that lives in the SAME universe:
--   * With a real prelude, the prelude pass installs all four identities from `core`.
--   * Once a non-empty prelude has been seeded, a later module contributes nothing: a
--     program interface spelled `Eq` is not the prelude's, whatever the prelude lacks.
--   * In a prelude-free graph, builtin declarations can be split across modules.
--     Each module contributes only identities not already present, so Eq→Num and
--     Num→Eq module orders retain both identities without allowing a later duplicate
--     declaration to replace an earlier one.
seedBuiltinClasses : GraphCtx -> String -> List Decl -> Unit
-- A prelude pass that did not seed the table would be silent here:
-- an unseeded table yields `OriginUnresolved`, i.e. a `TkBare` goal key against
-- `TkIdent` impls: a false REJECT of the prelude, which is the #1112 prototype's
-- 634-diagnostic signature.
seedBuiltinClasses gctx mid prog =
  if mid == preludeModuleId then
    let seeded = builtinClassesOf prog
    gctx.crossRun.builtinClassesRef :=
      BuiltinClasses { seeded | bcPreludeSeeded = isNonEmptyL prog }
  else if gctx.crossRun.builtinClassesRef.value.bcPreludeSeeded then
    ()
  else
    gctx.crossRun.builtinClassesRef :=
      builtinClassesGo prog gctx.crossRun.builtinClassesRef.value

-- Publish every top-level function clause and top-level let-group member under
-- the scheme its group generalized to, mirroring the decl shapes `funDefs`
-- flattens.  Each clause of a multi-clause function has its own id and records
-- the one scheme, and whether the module declares a signature for its name.
recordTopBinderTypes : GraphCtx -> OrdMap Scheme -> List Decl -> Unit
recordTopBinderTypes gctx schemes decls =
  let signed = signedTopNames decls omEmpty
  each (recordTopDeclBinderTypes gctx schemes signed) decls

-- The names a top-level type signature declares, an annotated one included.
signedTopNames : List Decl -> OrdMap Unit -> OrdMap Unit
signedTopNames [] acc = acc
signedTopNames ((DTypeSig _ n _ _) :: rest) acc =
  signedTopNames rest (omInsert n () acc)
signedTopNames ((DAttrib _ d) :: rest) acc = signedTopNames (d :: rest) acc
signedTopNames (_ :: rest) acc = signedTopNames rest acc

recordTopDeclBinderTypes : GraphCtx ->
  OrdMap Scheme ->
  OrdMap Unit ->
  Decl ->
  Unit
recordTopDeclBinderTypes gctx schemes signed x0 = go x0
  where
    go (DFunDef _ n ps _ _ bid) =
      recordTopFunBinderType gctx schemes signed n bid (listLen ps)
    go (DLetGroup _ binds) =
      fold
        (_ b => match b
          LetBind n clauses _ bid => match clauses
            (FunClause ps _) :: _ =>
              recordTopFunBinderType gctx schemes signed n bid (listLen ps)
            [] => recordTopFunBinderType gctx schemes signed n bid 0)
        ()
        binds
    go (DAttrib _ d) = go d
    go _ = ()

recordTopFunBinderType : GraphCtx ->
  OrdMap Scheme ->
  OrdMap Unit ->
  String ->
  BinderId ->
  Int ->
  Unit
recordTopFunBinderType gctx schemes signed n bid arity =
  match omLookup n schemes
    Some sch =>
      recordBinderType
        gctx
        bid
        n
        (schemeMono sch)
        (Some arity)
        (omHasKey n signed)
    None => ()

-- ── WS-4a: cyclic superinterface detection ────────────────────────────────
-- A cyclic `interface A requires B; interface B requires A` is ill-formed: no
-- impl can ever be constructed (each demands the other) and the transitive
-- evidence resolver would diverge.  DFS over the `requires` graph; if any node
-- is re-encountered on the current DFS stack, report the cycle.
-- Runs over ALL interfaces in scope (prelude + user) — a prelude cycle would
-- be equally ill-formed.  The `done` ref tracks fully-explored nodes to avoid
-- redundant traversal and re-reporting multi-root cycles.
-- Nodes are `CeRow`s of stage K's `CE`, and an edge is followed by IDENTITY:
-- `ceLookupAt (regKeyOfTab (ifaceTabKey superOrigin superHead))`.  A bare-name
-- scan of a decl list would resolve a superinterface edge to whichever
-- same-spelled interface appeared first in the concatenation of every module's
-- decls: two unrelated modules each declaring `Same` would collapse into one
-- node, `mod_a.Same requires mod_b.Same` could be reported as a self-cycle it
-- is not, and a genuine cycle could be masked by the other module's row winning
-- the scan, with import order selecting the symptom.  `Super` carries
-- `superOrigin` and `resolve.mdk` stamps it through the SAME `mapSuperOcc` walk,
-- answered by the module scope, that stamps a `DImpl`'s `implOrigin`, so the
-- occurrence and the `DInterface`'s `ifaceOrigin` declaration layer meet for the
-- same reason `ifaceTabKey`'s header argues for the impl-head key.  The `done`
-- set and the DFS `path` are keyed on `regKeyRender` rather than the bare name
-- for the identical reason.
--
-- The miss arm is an abstention, and it is the one place this could go
-- LOUD→SILENT.  An edge whose target is not in `CE` at this ordinal yields `None` and
-- the walk stops: resolve rejects an interface naming
-- an unknown superinterface before typecheck runs.  A super whose identity fails to
-- resolve MISSES where a bare name would hit.  That is
-- why the abstention arm needs a POSITIVE control -- a shape whose edge MUST still be
-- followed -- rather than only a negative one.
--
-- Cite fixtures that exist, and check what actually consumes them.  The gate
-- for this arm is `test/diff_compiler_fmt_test.mdk`'s typecheck-error fixture test,
-- which walks its fixture directory RECURSIVELY via `fixtureFiles` -- so a
-- directory-nested fixture IS discovered and consumed.  No gate catches a wrong
-- citation here: `make docs-links` and `make agent-doc-symbols` do not scan
-- compiler comments.  It matters more than a typo because this is the one
-- sentence answering "is the abstention arm covered?", and a citation like
-- that gets relayed into the next unit's design as an established fact.  The
-- real controls, both verified to reject on this binary:
--   * MULTI-MODULE: `test/analyze_project_fixtures/1557_a35c_cycle_masked_by_samespelled/`
--     (consumed by `test/diff_compiler_fmt_test.mdk`'s analyze-project fixture sweep)
--     -- its edge must resolve BY IDENTITY for the fixture to pass at all, so
--     an abstention that swallowed a real edge reds it.
--   * FLAT: `test/dict_fixtures/s3-w1-cyclic-superinterface-rejected.mdk` (no imports)
--     and `test/typecheck_error_fixtures/cyclic_superinterface.mdk`.
-- The negative direction -- an edge that must NOT be followed -- is
-- `1557_a35c_samespelled_iface_bystander/`.  The set is the assertion; no member is.
--
-- A module answers for the interfaces its import closure declares, private ones
-- included.  The class rows visible at its ordinal also hold those of modules it
-- does not import, whose cycles their own modules report.
checkInterfaceCycles : ModuleCtx -> List Decl -> ClassEnv -> Int -> Unit
checkInterfaceCycles _ _ ce _
  | ce.ceAcyclic = ()
checkInterfaceCycles mctx prog ce cur =
  -- #973: `done` is an OrdMap-backed SET (omHasKey/omInsert), NOT a growing `List` scanned
  -- by `contains`.  The membership test ran once per interface over the fully-explored
  -- set, which grows to the interface count → O(interfaces^2), the flat-path
  -- `manyifaces:typecheck` op-count quadratic (independent of use sites — it surfaces on a
  -- file of N cycle-free interfaces).  Keyed into a set it is O(log n): `done` only prunes
  -- already-explored nodes (set membership is order-insensitive), and the DFS order +
  -- cycle messages are driven by `path`/the root list.  The key is `regKeyRender`, not a
  -- bare name.
  let done = Ref omEmpty
  let envs = mctx.mcGraph.declEnvsRef.value
  let closure =
    optionOr omEmpty (omLookup mctx.mcCells.currentModuleRef.value envs.deReach)
  each
    (row =>
      if ceRowInClosure closure cur row then
        checkOneIfaceCycle mctx prog ce cur done row)
    (ceRowsVisibleAt cur ce)

-- Whether the module at ordinal [cur], of import closure [closure], sees [row].
-- An interface whose module is not known is seen.
ceRowInClosure : OrdMap Unit -> Int -> CeRow -> Bool
ceRowInClosure closure cur row =
  ceRowOrd row == cur
    || (match (ceRowIface row).irOrigin
      OriginModule owner => omHasKey owner closure
      _ => True)

-- #152: the whole-program final-checks tail, shared by all five entry points
-- (the `checkOne*` projections and `checkModuleFullDiags`). [cohDecls] feeds coherence and
-- checkSuperImpls's impl-iteration argument.
-- trap #5: coherence must see USER decls only, so
-- this helper has NO access to `prog` — the caller decides [cohDecls] explicitly
-- (never a `prog` fallback).  Call ORDER is load-bearing (all push into typeErrors).
--
-- Two of the four members read stage K's `CE` instead of a decl list.  [ownCe]/[cycCe] are
-- the class environments the caller is entitled to read and [cur] is the READING module's
-- ordinal — Module passes the whole-graph `deIfaces` twice with its own ordinal; Flat passes
-- two single-module envs built from the very lists it hands
-- `checkPhantomMethods`/`checkInterfaceCycles`, at ordinal 0 in the standalone-list
-- compatibility helper; reading a graph envelope there would switch both checks silently OFF.
--
-- Call order is load-bearing and deliberate: coherence runs first, then cycles, then
-- phantom, then super-impls, so no diagnostic changes rank against another family.  Pulling
-- a member OUT of this sequence re-orders every accumulated diagnostic after it.
-- The super-impl check reads stage K too, taking [cycCe] and [cycIe] at the same ordinal.
-- Both envs must be built over the same population: `deImpls` scoped to the reading
-- module (`ieScopedFor`) on the Module arm, `buildFlatImplEnv` of the one list the Flat
-- callers hand `cycCe`'s peer.
-- Coherence reads stage K too, so this helper carries TWO `IE`s for the same reason it
-- carries two `CE`s — [cohIe] is the env over the population [cohDecls] names (the USER
-- boundary, trap #5) and [cycIe] is built over the module's scoped population.  They are the
-- same env only on the paths where those two populations are already the same.  [cohIe] must
-- contain the prelude at ordinal 0, since coherence pairs the module's own rows with the
-- prelude's.
--
-- The `-1` sentinel is fail-closed here, and it has to be announced at this reader (and, for
-- the readers inside the body check, at `checkBodyImpl`'s entry, by the same guard).  [cur]
-- is `declEnvsOrdOf mid` on the Module arm, whose miss
-- value is `0 - 1` (see that function: a miss is documented fail-CLOSED, and it says in
-- so many words that the remedy for a stray id is at the READER — "abstain loudly / fail
-- the pass" — never a sentinel that means "everything").  All four members below take
-- [cur], and at `-1` they abstain in OPPOSITE directions: `checkCoherence` takes
-- `cohRowsOwnedBy -1` → no rows → **it checks nothing, silently**;
-- `checkInterfaceCycles`/`checkPhantomMethods` take
-- `ceRowsVisibleAt -1`/`ceRowsOwnedBy -1` → likewise nothing; and `checkSuperImpls`,
-- whose rows come from the module-scoped env, still finds no SUPERS
-- (`ceLookupAt … -1`) and so also reports nothing.  So the whole tail degrades to a
-- SILENT ACCEPT — a loud→silent transition, which this repo ranks as a severity increase
-- even while unreachable.
-- Unreachable today, and the guard is still right.  The three drivers pass either a
-- literal `0` (both Flat entries) or `declEnvsOrdOf mid` over the very list
-- `buildDeclEnvs` indexed, so no live path can arrive at `-1`; a fourth Module-mode
-- driver, or any path stamping a mid `buildDeclEnvs` did not index, makes it live.  It
-- cannot fire spuriously, because `cur < 0` is exactly and only the miss sentinel and no
-- caller can construct a negative ordinal otherwise.
-- 🎯 What this does *not* cover, stated because it is the near miss: a driver that
-- threads a VALID-but-WRONG ordinal (some other module's) is undetectable here — the
-- sentinel is the only self-identifying failure — and `globalCoherenceConflict` takes no
-- ordinal at all (`cohRowsOf`, whole graph), so it is outside this guard entirely.
runFinalChecks : ModuleCtx ->
  String ->
  List Decl ->
  ClassEnv ->
  ClassEnv ->
  ImplEnv ->
  ImplEnv ->
  Int ->
  Unit
runFinalChecks mctx mid cohDecls ownCe cycCe cohIe cycIe cur =
  ordinalSentinelGuard mctx cur
  checkCoherence mctx cohIe cur
  checkImplOrphans mctx mid cohIe cur
  checkInterfaceCycles mctx cohDecls cycCe cur
  checkPhantomMethods mctx ownCe cur
  checkSuperImpls mctx cohDecls cycCe cycIe cur

-- The sentinel guard is split out so the arm is a guard and not a `whenL`.  Medaka is strict:
-- `whenL (cur < 0) (pushTypeError …)` would evaluate the push on EVERY call — the
-- documented not-a-stub trap.  A guarded function does not.  It is called at the head of
-- `checkBodyImpl` and again at the tail (`runFinalChecks`), so a miss is pushed ONCE per
-- module record: the second call is the dedup short-circuit.
ordinalSentinelGuard : ModuleCtx -> Int -> Unit
ordinalSentinelGuard mctx cur
  | ordinalIsSentinel cur =
    pushTypeErrorOnce mctx TInternalOrdinal ordinalSentinelMsg
  | otherwise = ()

-- is [cur] `declEnvsOrdOf`'s miss sentinel?  A real ordinal is an index into the list
-- `buildDeclEnvs` was handed, so it is >= 0 by construction; `0 - 1` is the only negative
-- value any producer in this file yields.
-- > ordinalIsSentinel (0 - 1)
-- True
-- > ordinalIsSentinel 0
-- False
-- > ordinalIsSentinel 3
-- False
ordinalIsSentinel : Int -> Bool
ordinalIsSentinel cur = cur < 0

checkOneIfaceCycle : ModuleCtx ->
  List Decl ->
  ClassEnv ->
  Int ->
  Ref (OrdMap Unit) ->
  CeRow ->
  Unit
checkOneIfaceCycle mctx prog ce cur done row =
  if not (omHasKey (ceRowDoneKey row) !done) then
    each
      (pushTypeError
        (mctxAt
          (cycleReportLoc mctx.mcGraph.declEnvsRef.value.deReach prog cur row)
          mctx)
        TCyclicSuperinterface)
      (ifaceDfsCycle ce cur done (onPath row emptyCyclePath) row)

-- A cycle is reported at the name of the interface its walk started from when
-- the reading module [cur] declares it.  A module that only sees it reports it
-- at its import of the declaring module, or else at its first import of a
-- module that reaches the declaring one ([reach], each module's import
-- closure): the interface's span is in another file.
cycleReportLoc : OrdMap (OrdMap Unit) -> List Decl -> Int -> CeRow -> Option Loc
cycleReportLoc reach prog cur row
  | ceRowOrd row == cur = ceRowLoc row
  | otherwise = match (ceRowIface row).irOrigin
    OriginModule owner => importLocFor reach prog owner
    _ => None

-- The interfaces a walk stands inside, innermost first, and the keys of their rows.
data CyclePath = CyclePath (List CeRow) (OrdMap Unit)

emptyCyclePath : CyclePath
emptyCyclePath = CyclePath [] omEmpty

onPath : CeRow -> CyclePath -> CyclePath
onPath row (CyclePath rows keys) =
  CyclePath (row :: rows) (omInsert (ceRowDoneKey row) () keys)

-- DFS from [current]; [path] is the rows visited so far (including [current], its
-- innermost, from which the cycle message is reconstructed).
-- Marks [current] as done after all its supers are explored.
ifaceDfsCycle : ClassEnv ->
  Int ->
  Ref (OrdMap Unit) ->
  CyclePath ->
  CeRow ->
  List String
ifaceDfsCycle ce cur done path current =
  let msgs = ifaceDfsCycleSupers ce cur done path (ceRowSupers current)
  done := omInsert (ceRowDoneKey current) () !done
  msgs

ifaceDfsCycleSupers : ClassEnv ->
  Int ->
  Ref (OrdMap Unit) ->
  CyclePath ->
  List Super ->
  List String
ifaceDfsCycleSupers ce cur done path xs0 = go xs0
  where
    go [] = []
    go ((Super { superHead = superName, superOrigin = so }) :: rest) =
      let msgs1 = ifaceDfsCycleOneSuper ce cur done path so superName
      msgs1 ++ go rest

-- check one super edge: cycle if the super's IDENTITY is on the DFS path; skip if
-- done; else recurse into the row that identity names.  A super naming no visible
-- interface abstains (see the miss-arm note at `checkInterfaceCycles`).
ifaceDfsCycleOneSuper : ClassEnv ->
  Int ->
  Ref (OrdMap Unit) ->
  CyclePath ->
  TyConOrigin ->
  String ->
  List String
ifaceDfsCycleOneSuper ce cur done path so superName =
  let key = regKeyOfTab (ifaceTabKey so superName)
  let rendered = regKeyRender key
  let (CyclePath rows keys) = path
  if omHasKey rendered keys then
    [cyclicSuperIfaceMsg (map ceRowIfaceName (reverseL rows) ++ [superName])]
  else if omHasKey rendered !done then
    []
  else match ceLookupAt key cur ce
    None => []
    Some r => ifaceDfsCycle ce cur done (onPath r path) r

-- The drive's method rows grown by the interfaces module [mctx] sees and no module
-- before it read: its own, whose rows are [own], and those of [prior], the interfaces
-- of the modules before it, newest first.  An interface's rows are built once in a
-- drive, in its own module's check or, where that module is not checked, in the first
-- that reads it, so a module does no work for the interfaces already built.  A row is
-- found by its interface's identity, never by a name.  A method signature is judged
-- against the kinds its own module's heads declare, and a private head's are in no
-- later module's table, so the rows of [prior] are built with the kinds of the heads
-- [prior] holds beside its interfaces.  What that build finds wrong in an earlier
-- module's signature, that module said (`leavingSaidErrors`).
growMethodRows : ModuleCtx ->
  List Decl ->
  List MethodSchemeRow ->
  List Decl ->
  MethodRowUniverse
growMethodRows mctx prior own prog =
  let read = mctx.mcGraph.crossRun.universeMethodRowsRef.value
  let unread = unreadInterfaces read.mruIfaces prior []
  let withPrior =
    if isEmptyL unread then
      read
    else
      withDeclaredKinds mctx prior (_ => leavingSaidErrors mctx (_ =>
        addMethodRows mctx unread (ifaceMethodSchemeRows mctx unread) read))
  let grown = addMethodRows mctx prog own withPrior
  mctx.mcGraph.crossRun.universeMethodRowsRef := grown
  grown

-- The direct interfaces of [decls], newest first, down to the first one already read;
-- the interfaces before that one were read with it.  Returned oldest first.
unreadInterfaces : OrdMap Unit -> List Decl -> List Decl -> List Decl
unreadInterfaces _ [] acc = acc
unreadInterfaces seen (d :: rest) acc = match ifaceReadKey d
  Some key if omHasKey key seen => acc
  Some _ => unreadInterfaces seen rest (d :: acc)
  None => unreadInterfaces seen rest acc

ifaceReadKey : Decl -> Option String
ifaceReadKey (DInterface { name, ifaceOrigin, ... }) =
  Some (regKeyRender (regKeyOfTab (ifaceTabKey ifaceOrigin name)))
ifaceReadKey _ = None

addMethodRows : ModuleCtx ->
  List Decl ->
  List MethodSchemeRow ->
  MethodRowUniverse ->
  MethodRowUniverse
addMethodRows mctx decls rows known = MethodRowUniverse {
  mruRows = methodRowsByIdentity rows known.mruRows,
  mruIfaces = omFromNames (filterMap ifaceReadKey decls) known.mruIfaces,
  mruSlots =
    fold
      (acc row =>
        let key = methodSlotKey row.msrIface row.msrName
        if isEmptyL row.msrMethodSlots || omHasKey key acc then
          acc
        else
          omInsert key (Some row.msrMethodSlots) acc)
      known.mruSlots
      rows,
  mruNumLit = orElse known.mruNumLit (numLitRowIn mctx rows),
  mruReturnPos = omFromNames (returnPosMethodNames decls) known.mruReturnPos,
}

-- #80: the single per-module typecheck body, reached from the graph driver through
-- `checkModuleFullImpl`. DICT-SEMANTICS §7's single-evaluator law means one
-- elaboration decision serves check, run, and emit. `mid` is the
-- current module's identity and `priorIfaces` the interfaces of the modules before it,
-- newest first, or nothing where the caller reads schemes only; single-file callers
-- use the same function through the one-module graph projections.
--
-- The module's `ModuleCtx` is minted here, before anything else runs, and returned
-- beside the bindings: the driver continues from it.  [gctx] is the drive's graph
-- record, which the driver passes (the previous record's `mcGraph`).  [runSeed] is its
-- match oracle and warnings (`seedCheckRun`); a driver that does not seed
-- (`cmCheckWorker`, the core passes) passes the previous record's (`checkRunResidue`).
export
checkBodyImpl : GraphCtx ->
  CheckRunSeed ->
  ModuleSeed ->
  String ->
  Option (List Decl) ->
  List Decl ->
  (ModuleBindings, List Decl, ModuleCtx)
checkBodyImpl gctx runSeed moduleSeed mid priorIfaces prog0 =
  let body _ = checkBodyInRegion gctx runSeed moduleSeed mid priorIfaces prog0
  withRegion CheckModuleBody body

checkBodyInRegion : GraphCtx ->
  CheckRunSeed ->
  ModuleSeed ->
  String ->
  Option (List Decl) ->
  List Decl ->
  (ModuleBindings, List Decl, ModuleCtx)
checkBodyInRegion gctx runSeed moduleSeed mid priorIfaces prog0 =
  let seed = moduleSeed.msSchemes
  let mctx = freshModuleCtx gctx runSeed mid
  mctx.mcCells.seedOut := moduleSeed
  -- Every ordinal read below keys on [mid] (`declEnvsOrdOf`), and two of them CHECK
  -- (`checkGradedImplHeads`, the written-type kind judge `kindScopeOf`): at the miss
  -- they read no row and accept.  Announce the miss once, here, before any of them.
  ordinalSentinelGuard mctx (declEnvsOrdOf mid gctx.declEnvsRef.value)
  let moduleScope =
    Scopes.freshScope
      (currentScopeStore gctx ())
      None
      mctx.mcCells.currentLevel.value
      mid
      ModuleOwner
  openScope mctx moduleScope
  recordModuleStart gctx mid
  -- #1675: this module's own `import`/`export import` decls, checked for a name the
  -- named dependency exports under two different definitions.  Here rather than in
  -- `importSeed` because the seed is built BEFORE this `freshModuleCtx` — see
  -- `reportAmbiguousImports`.  Reads only `deAmbigValues`, so a driver with no graph
  -- envelope (Flat, single-file) is a no-op.
  reportAmbiguousImports mctx prog0
  let prog = prog0
  let aliasSpellings = aliasMethodSpellings gctx mid prog
  -- P1 (#1446) / DICT §8 I7: the four operator-and-literal classes' identities, read
  -- off the PRELUDE's own `DInterface` decls before any body is inferred (the operator
  -- handlers consult them during inference).  See `seedBuiltinClasses`.
  seedBuiltinClasses gctx mid prog
  -- The module is stamped once, here, before it is marked: every surviving
  -- `EVar` that names a local binder, one of the module's own top-level values or
  -- a declaration its scope binds (`msReference`) becomes `ERef`, and the one
  -- stamped tree is marked, inferred and returned.  The
  -- mark pass reads an `ERef n _` as it reads `EVar n`.  `schemeDefIdsRef` feeds
  -- registerSchemeObligations the top-level members' ids.
  let stampRes =
    let (top, ids) = stampTopScope mid prog
    let (reference, heads) = match gctx.markSetsRef.value
      Some ms => (ms.msReference mid, ms.msNamespace mid NsCtor)
      None => (_ => None, _ => None)
    beginModuleMarking mctx mid prog top moduleSeed
    (map (stampDeclWith reference heads top) prog, ids)
  let progS = fst stampRes
  -- #907: index name→id as an OrdMap (was a List scanned linearly per rendered
  -- scheme in ownContext / per SCC member in registerSchemeObligations → O(decls²)).
  -- Built from the REVERSED pairs so omFromPairs' last-write-wins reproduces the old
  -- `lookupAssoc` first-match-wins on a duplicated binder name (same pattern as sigTyMapRef).
  mctx.mcCells.schemeDefIdsRef := omFromPairs (reverseL (snd stampRes)) omEmpty
  -- the full visible universe (shadows / key table /
  -- completeness / obligations): Flat = whole flattened program; Module = imported
  -- data + impl universe + this module.
  -- Every consumer of the full universe is a `Flat _ =>` arm (definer shadows,
  -- impl obligations, call obligations).  Impl-completeness takes no decl list: it
  -- reads `classEnvHere`, which carries this universe on the Flat arm.  Medaka is STRICT, so
  -- binding the concatenated decl list on the Module arm would allocate an O(|earlier modules|)
  -- list every module and discard it unread.  Bind `[]` on Module.
  -- registerAllData universe (#154 PR-A): the Module path builds no such concatenation
  -- here — prior modules' public data lives in the persistent DATA-universe accumulators
  -- (universeCtorPop/universeRecordPop), loaded+overlaid at the `dataEnv` binding below.
  -- (BREAK #3) effect domains: FLAT populates inline; MODULE relies on the driver
  -- preamble (graphPreamble / elaborateModules) populating ONCE over the whole
  -- import graph — a per-module populate would wipe another module's domains.
  enterPass "checkEffectParams"
  checkEffectParams mctx prog
  -- D2: reject non-function members of a top-level `let rec` group (the LetRecNonFunction
  -- guard, which fires for the is_letrec=true groups that come from DLetGroup) before the
  -- DFunDef groups are typechecked.
  enterPass "checkLetRecDecls"
  checkLetRecDecls mctx prog
  -- On the Module path, grow the persistent universe accumulators by THIS module's decls
  -- BEFORE the shadow/key reads below consult them — so they see the same universe
  -- the whole-program append of prog0 did.  Flat is untouched and rebuilds over its whole
  -- `prog` (already O(N)).  `appendUniverseAccums` grows no impl universe: the impl
  -- population is `IE`, bound below as `moduleImplUniv`.
  appendUniverseAccums gctx prog0
  -- THE `IE` READER: a production read of stage K's `IE`.  `ieRowsAll` and
  -- `ieHeadRows` are further production reads: do NOT describe this one as "the ONE
  -- place".  No `obUniv*` `CrossRun` accumulator exists beside it: two sources of
  -- truth for "what impls exist" is what design law L1 forbids.
  --
  -- The env is scoped to this module (`ieScopedFor`): the impls of the module, the
  -- prelude and its transitive imports, never filtered by the module's ordinal
  -- prefix.  This line is where I5 is cashed: an obligation check on the multi-module
  -- path knows the impls the import closure declares, so a module an entry never
  -- imports contributes none (`docs/spec/DICT-SEMANTICS.md` §8 I5).
  --
  -- Bound once, read twice, and the "once" is load-bearing.  There are TWO Module-arm
  -- consumers — `residualUnivRef` just below, and the end-of-body obligation `obUniv`.  Do
  -- not re-derive the view at the second site: a second call doubles this binding's
  -- per-module cost for a value that cannot have changed (both the scope and `IE` are
  -- immutable for the whole module).  A third consumer should take this binding too, or
  -- say in writing why it needs a different scope.
  let scopedImpls =
    let envs = gctx.declEnvsRef.value
    ieScopedFor mid envs envs.deImpls
  let moduleImplUniv = ieUniverse scopedImpls
  -- Stash the impl universe the RESIDUAL REDUCER entails against (`residualPredsOf`, called
  -- from each generalizing group's close).  This is NOT a third source: it is the SAME two
  -- arm-gated sources the end-of-body obligation checkers consume — `buildImplUniverse prog`
  -- on Flat, and the `IE` view on Module (which carries this module's own impls, its
  -- ordinal being in the env's scope).  Built ONCE per module rather than per
  -- group: rebuilding it inside the reducer would be O(decls) per SCC, i.e. quadratic.
  mctx.mcCells.residualUnivRef := moduleImplUniv
  -- A name the module's scope binds to a value at rungs 2 to 5 is that value
  -- wherever it is written (docs/spec/SHADOW-SEMANTICS.md L5): it is no shadow,
  -- and no method row is attached to its binding.
  let classOf = scopeClassIn gctx mid
  let methodBound n = classOf n /= ScopeValue
  let sigs = sigsOf prog
  -- Impl existence is read from ONE table, `bodyImplEnvRef`, seeded just below from the
  -- module's scoped env (`ieImplExistsForHead`).  Do not add a prefix-keyed existence table
  -- here: a cumulative TOPOLOGICAL PREFIX disagrees with S2's impl universe, which is the
  -- import closure, so an importer shadow whose receiver's impl sat in a topologically later
  -- module would answer "no impl" and call the standalone — a located reject became exit 0
  -- printing a `Box` pointer fed to `n + 1`, discriminated by the order of two `import`
  -- lines.  One substrate, one decision.
  -- `bodyImplEnvRef` holds the impl population seated on `IE`'s shape, on BOTH arms: one ref,
  -- so every reader has one substrate rather than an arm gate (see `buildFlatImplEnv` for the
  -- measured hazard on a path where `IE` is empty).  Its readers are the three selection
  -- legs, the route word and the shadow existence reads.  Derive the set:
  -- `grep -n bodyImplEnvRef compiler/types/*.mdk`.
  -- The Module arm is a pointer copy of the env `buildDeclEnvs` already built; it
  -- deliberately does NOT re-derive, for the reason `moduleImplUniv` gives above.
  mctx.mcCells.bodyImplEnvRef := scopedImpls
  -- Pre-inference ref setup (all pure/independent of the register+globalS block below,
  -- so order-safe): restore the cross-module dict accumulators `freshModuleCtx` just wiped.

  -- #1425 site 2: `mid` is BOUND here now — the three lockstep re-keys at the end of this
  -- arm need this module's identity, and the arm can no longer discard it.

  -- Every name the module's scope binds to a value is a standalone here as well, so
  -- an unmarked occurrence of it records no method obligation.  A prelude value whose
  -- name an interface method shares is found at the read (`standaloneValueHere`).
  let valueBound =
    filterList
      (n => not (methodBound n))
      (declTopFnNames prog0 ++ omKeys moduleSeed.msImportedNames)
  mctx.mcCells.standaloneValuesRef := namesToSet valueBound omEmpty
  -- #1351: the per-module copy of the identity-keyed dispatch-index universe, read by
  -- `methodDispatchIdx` through `dispatchIdxScoped`.  Its bare-name peer was retired at L5.
  mctx.mcCells.methodDispatchIdxByIdRef :=
    gctx.crossRun.universeMethodDispatchIdxByIdRef.value
  -- The declared-prefix sidecar rides the IDS table — every
  -- whole-table replacement of `funPredicateSlotsRef` owes one of these.
  setFunConstraintDeclared
    mctx.mcCells
    gctx.crossRun.crossModuleFunConstraintDeclaredRef.value
  -- A module alias (`import m as A`) has no `currentImportDefinersRef` row for
  -- each dotted member, so its call sites resolve through these alias-local rows.
  -- The source is nevertheless exact: `aliasConstraintEntries` selects only the
  -- `(defining module, exported name)` row admitted by that alias. Preserve the
  -- complete predicate vectors here; stripping them reduces distinct predicates
  -- such as `Tweak a Int` and `Tweak a Bool` to the ambiguous goal `Tweak a`.
  -- The graph-wide bare-name snapshot below remains vector-free because it lacks
  -- this source identity.
  setFunConstraintDeclared
    mctx.mcCells
    (aliasConstraintEntries
        (importerDefiners gctx mid)
        prog
        gctx.crossRun.crossModuleFunConstraintDeclaredQualRef.value
      ++ mctx.mcCells.funConstraintDeclaredRef.value)
  -- #1425 site 2: the three tables above were just seeded WHOLESALE from graph-wide
  -- BARE-NAME accumulators, so every name this module declares is currently answered by
  -- whichever module's same-named binding the topological order happened to put first.
  -- Re-key those names — and only those — onto this module's own `(mid, name)` rows.
  -- Three writes, in lockstep: the declared-prefix sidecar rides the
  -- IDS table, and this is a whole-table replacement of all three.  The IDS table is
  -- the alias rows and the cross-module table re-keyed the same way, with the
  -- cross-module rows taken as they are under the names this module does not declare.
  setModulePredicateSlots
    mctx
    (selfDeclArities
      mid
      prog
      gctx.crossRun.crossModuleFunPredicateSlotsQualRef.value
      (aliasConstraintEntries
        (importerDefiners gctx mid)
        prog
        gctx.crossRun.crossModuleFunPredicateSlotsQualRef.value))
    (selfDeclMask prog)
    gctx.crossRun.crossModuleFunPredicateSlotsRef.value
  setFunConstraintDeclared
    mctx.mcCells
    (selfDeclArities
      mid
      prog
      gctx.crossRun.crossModuleFunConstraintDeclaredQualRef.value
      mctx.mcCells.funConstraintDeclaredRef.value)
  -- ONE derivation, two projections.  The two refs are read together
  -- (`qualConstraintKey` assembles a `(definer, origin)` key out of both), so they
  -- must not be derived by two independent walks that could admit different rows.
  let admitted = importDefinersOf gctx mid prog
  mctx.mcCells.currentImportDefinersRef :=
    omFromPairs (reverseL (definerRowsOf admitted)) omEmpty
  mctx.mcCells.currentImportOriginsRef :=
    omFromPairs (reverseL (originRowsOf admitted)) omEmpty
  -- #1114 (#845): this module's imported SCHEME CONTEXTS, keyed by local spelling.
  -- `reverseL` before `omFromPairs` so the FIRST entry wins a duplicate key, matching
  -- the first-match policy of the sibling tables set just above
  -- (`omFromPairs` is last-write-wins; see its own note in support/ordmap.mdk).
  mctx.mcCells.importedSchemeOblsRef :=
    omFromPairs
      (reverseL
        (importedSchemeOblEntries
          prog
          gctx.crossRun.crossModuleSchemeOblsQualRef.value))
      omEmpty
  -- #2563: install THIS module's method scope — its decls and ordinal, the inputs
  -- `methodScopeHere` answers from on first read of each spelling (stage K's
  -- `deMethods` is the whole graph; nothing is copied per module).

  mctx.mcCells.methodScopeCtxRef :=
    Some (prog, usePathsOf prog, declEnvsOrdOf mid gctx.declEnvsRef.value)
  -- #1386: the alias-qualified spellings (`A.mth`) this module's imports supply.
  -- A key the scope binds to several declarations has no entry and is reported only
  -- where it is written (`reportAmbiguousAliasUse`, L10(b)).
  mctx.mcCells.methodAliasEntriesRef :=
    niFromPairs (entries (aliasQualifiedMethodEntries mctx mid prog omEmpty))
  -- #1386: the ORIGIN name behind each of those alias-qualified keys, from the
  -- same rows, in the same module scope, on the same line as the supply they
  -- accompany — `originMethodName`'s source.
  mctx.mcCells.aliasMethodOriginsRef := niFromPairs aliasSpellings
  -- Module arm: copy the seven persistent DATA-universe accumulators (prior modules'
  -- public data + ctor env, each minted exactly once) into the `freshModuleCtx`-wiped
  -- working refs, then register ONLY this module's `prog0` as a transient FRONT
  -- overlay — O(|prog0|) per module, O(N) total. Ordering must stay [prog0,
  -- pub_{k-1}..pub_1] to preserve lookupAssoc (first-wins) / omInsert (last-write-wins)
  -- semantics.
  let dataEnv =
    -- `mid` is BOUND here: the overlay pool below is read at this module's own ordinal.
    -- `envs`/`cur` are bound BEFORE the reload because the reload's alias half is a
    -- projection of `envs` at `cur`.  Both bindings are pure reads of `GraphCtx`, so
    -- hoisting them above `loadDataUniverse` changes nothing else.
    let envs = gctx.declEnvsRef.value
    let cur = declEnvsOrdOf mid envs
    loadDataUniverse mctx mid
    -- The data env is the published populations, the decls this module's imports bind
    -- that no population holds (`registerImportOverlay`), and its own `prog0`.  Every
    -- table it fills keys a constructor or a type by its declaration, so an occurrence
    -- reads the row its own stamp names whichever of the three was registered last.
    -- The kind and field-owner halves of the seed come from stage K at this module's
    -- ordinal; `declEnvSeedChain` says why the reader's own row is left out of them.
    declEnvSeedDataUniverse mctx mid envs
    let base =
      registerImportOverlay
        (withCtors mctx gctx.crossRun.universeCtorPop.value)
        prog0
        (importedCtorTypeDecls prog0 cur envs)
    registerAllData base prog0
  recordInvocationView dataEnv
  -- #784: reject under-determined return-only effect vars on interface methods.
  -- MUST run AFTER `dataEnv` above populated `dataParamKindsRef` — the kind-aware
  -- predicate (rowArgNames) reads that table to distinguish a row-kinded ctor arg
  -- (`Async e a`, pins the effect) from a type-kinded one (`List e`, does not).
  enterPass "checkUndeterminedRetEffVars"
  checkUndeterminedRetEffVars mctx prog
  -- EFFECTS-SEMANTICS §6.4/§6.5: declared-kind consistency.  Same placement — the
  -- slot-kind reads consult the table `dataEnv` just populated.
  -- One module's kinds, as the written-type checks below read them.
  let kinds = kindScopeOf mctx
  enterPass "checkDeclaredKinds"
  checkDeclaredKinds mctx kinds prog
  -- One authority, one domain, for a declaration's `Authority` parameters.
  -- Same placement: an index slot's domain is read from that table.
  enterPass "checkDeclAuthorityUses"
  checkDeclAuthorityUses mctx prog
  -- #822: instance-head kind check for graded interfaces.  Same placement rationale
  -- as the line above for the HEAD-constructor half, which still reads
  -- `dataParamKindsRef` that `dataEnv` above has just populated.
  -- The INTERFACE-slot half reads stage K's `CE` at this module's ordinal.  This pair is
  -- BOUND ONCE and read by TWO consumers — the graded impl-head check here and
  -- impl-completeness at the end of the body — hence the neutral name: a second construction
  -- at the completeness site could drift from this one.
  let classEnvHere =
    let envs = gctx.declEnvsRef.value
    (envs.deIfaces, declEnvsOrdOf mid envs)
  enterPass "checkGradedImplHeads"
  checkGradedImplHeads mctx kinds (fst classEnvHere) (snd classEnvHere) prog
  enterPass "rejectCyclicAliases"
  rejectCyclicAliases mctx prog
  enterPass "checkExternAliases"
  checkExternAliases mctx prog
  -- `prog`'s externs' heads and labels already carry what the module's scope
  -- answers (the graph stamp); nothing here stamps them again.
  -- #2072: `userExternSchemes`, not `externSchemes` — this is the extern
  -- DECLARATION site (the program under check).  It builds the declared type
  -- verbatim; the two guards below are what hold a user extern to its row.
  let currentMethodRows = ifaceMethodSchemeRows mctx prog
  recordMethodGrants gctx currentMethodRows
  let visibleMethodRows =
    option
      emptyMethodRowUniverse
      (prior => growMethodRows mctx prior currentMethodRows prog)
      priorIfaces
  let externS = userExternSchemes mctx prog
  let globalS = legacyMethodSchemes currentMethodRows ++ externS
  -- #2074 / F1 (epic #2070): the USER-EXTERN DECLARATION guards, all gated on
  -- the same `ffiStampMode` ownership Bool — a stdlib-owned program's externs ARE
  -- the vocabulary and none of these rules owns them.  They run AFTER
  -- `rejectCyclicAliases` (`tc_decls`) so `expandAliasHeadTy` cannot recurse forever on a
  -- cyclic alias.  Order between them is not significant: diagnostics
  -- accumulate ([T-ERRORS-ACCUM]) and a signature can honestly fail more than one.
  enterPass "ffiCheckExterns"
  ffiCheckExternsCrossable mctx (ffiStampMode gctx mid) prog
  ffiCheckExternsLabelled mctx (ffiStampMode gctx mid) prog
  ffiCheckExternSymbols mctx (ffiStampMode gctx mid) prog
  -- (#4 cont) post-globalS mode setup: the method-constraint cross seed (AFTER
  -- globalS's row registration, per installMethodPredicateSlots).
  let envSeed = extendVars dataEnv seed
  -- #259/#2157: seed both halves from the same already-minted row selection.
  mctx.mcCells.numLitFromIntAnchorRef := visibleMethodRows.mruNumLit
  -- A row's slots answer before the cross-module table, which may hold the slots an
  -- interface's own module, replayed from a store, recorded for another build of the
  -- row.
  setMethodPredicateSlots
    mctx.mcCells
    (mctx.mcCells.methodPredicateSlotsRef.value
      ++ gctx.crossRun.crossModuleMethodPredicateSlotsRef.value)
    visibleMethodRows.mruSlots
  let envImported =
    annotateImportedMethodRows
      envSeed
      (filterList
        methodBound
        (importedMethodBindingNames gctx mid prog0 aliasSpellings))
      (nameableIfaceMethodSet gctx mid prog0)
      visibleMethodRows.mruRows
  let envGlobal =
    extendVars (extendMethodRows envImported currentMethodRows) externS
  let defs = funDefs progS
  let exported = namesToSet (exportedValueNames prog) omEmpty
  enterPass "processTopGroups"
  let (topSchemes, groupedOut) =
    processTopGroups envGlobal sigs defs (groupNames defs omEmpty)
  recordTopBinderTypes gctx (omFromPairs topSchemes omEmpty) progS
  -- The tail bodies (impl, default, prop and test bodies) see the top-level
  -- bindings as the binding groups do (`processTopGroups`' result env): each
  -- binding keeps its standalone descriptor, so an occurrence of a top-level value
  -- spelled like a method resolves to the value in a tail body too.  Marking and
  -- inference read this one env.
  let tailEnv = extendTermBindings envGlobal topSchemes
  -- The marked tree this call returns (the groups' marked clauses written back, the
  -- tail bodies marked with the module's final dict-name set); the tail-body
  -- inference below reads it too.
  let progOut = match mctx.mcCells.markingRef.value
    Some mm => finishModuleMarking mm tailEnv groupedOut progS
    None => progS
  reportRefFaults
    mctx
    (tailRefFaults (globalStanding mctx) mctx.mcCells.markingRef.value progOut)
  -- The module path runs a single inference pass; core is checked as its own
  -- invocation, which isolates the prelude's method bodies from a user binding
  -- that shadows an interface method (List Int vs Int).

  -- Unified impl-body inference form (Module arm, both drivers): inferUserImplBodies
  -- infers parametric heads and preserves diagnostics. See
  -- compiler/TYPECHECK-TARGET-ARCHITECTURE.md § "SA-10a. Landing log" (#2546, ARCH Q3a).

  enterPass "inferUserImplBodies"
  inferUserImplBodies
    tailEnv
    (fst classEnvHere)
    (snd classEnvHere)
    (filterList (implHeadStands kinds) progOut)
  enterPass "inferDefaultBodies"
  inferDefaultBodies tailEnv progOut
  enterPass "inferPropBodies"
  inferPropBodies tailEnv progOut
  enterPass "inferTestBodies"
  inferTestBodies tailEnv progOut
  -- A tail body uses the module's variables as a binding does: a bound one
  -- puts on a variable no binding owned (the element of a top-level `Ref []`
  -- it writes and reads) is left to the root.  So the root is decided here,
  -- once, when every binding and every such body is read.
  settleRoot tailEnv exported topSchemes groupedOut
  closeModuleRows mctx seed topSchemes
  let publishedSchemes = closeExports mctx exported groupedOut topSchemes
  settleModuleFileBounds mctx
  -- Nothing after the root's close may leave it an obligation: one left there
  -- is decided by no one, and the program would check without it.
  if not (EffectSolver.authoritiesSettled mctx.mcCells.effectSummaries) then
    pushTypeErrorOnce mctx TInternalRoot rootUnsettledMsg
  -- (#3) cross-module dict-threading SNAPSHOT — MODULE ONLY (flat SKIPS: running it would
  -- pollute the cross-module accumulators with a phantom single-file attribution).

  -- #1425: restore the rows the per-module view masked (see `selfNameRows`) — the view
  -- must not propagate as a graph-wide deletion into the next module's seed.
  gctx.crossRun.crossModuleFunPredicateSlotsRef :=
    funSlotTableWithout
      (isAliasRowName prog)
      (funSlotTableAfterPass
        mctx
        (selfDeclMask prog)
        gctx.crossRun.crossModuleFunPredicateSlotsRef.value)
  gctx.crossRun.crossModuleFunPredicateSlotsQualRef :=
    qualPrepend
      (attributeModuleEntries mid prog mctx.mcCells.funPredicateSlotsRef.value)
      gctx.crossRun.crossModuleFunPredicateSlotsQualRef.value
  -- The sidecar's two snapshots, paired with the ids snapshots above.
  gctx.crossRun.crossModuleFunConstraintDeclaredRef :=
    withoutAliasRows prog mctx.mcCells.funConstraintDeclaredRef.value
      ++ selfNameRows
        prog
        gctx.crossRun.crossModuleFunConstraintDeclaredRef.value
  gctx.crossRun.crossModuleFunConstraintDeclaredQualRef :=
    qualPrepend
      (attributeModuleEntries
        mid
        prog
        mctx.mcCells.funConstraintDeclaredRef.value)
      gctx.crossRun.crossModuleFunConstraintDeclaredQualRef.value
  gctx.crossRun.crossModuleMethodPredicateSlotsRef :=
    ownMethodSlotRows
      prog
      gctx.crossRun.crossModuleMethodPredicateSlotsRef.value
      mctx.mcCells.methodPredicateSlotsRef.value
  gctx.crossRun.crossModuleMethodPredicateSlotsQualRef :=
    qualPrepend
      (emptyMethodModulePredicateSlots mid prog
        ++ attributeMethodModulePredicateSlots
          mid
          prog
          mctx.mcCells.methodPredicateSlotsRef.value)
      gctx.crossRun.crossModuleMethodPredicateSlotsQualRef.value
  -- #1114 (#845, DICT-SEMANTICS §4.2 D6(a)): snapshot THIS module's scheme contexts
  -- alongside the three arity tables above.  The arity tables carry only what
  -- `funPredicateSlotsRef` holds, whose INFERRED half is gated on `dictEligibleSetRef`
  -- and is therefore EMPTY on the check path (see that ref's comment) — so an
  -- UNSIGNATURED constrained export was invisible to every importer at check time
  -- while `run`/`build` threaded its dict anyway.  `schemeObligationsRef` is the
  -- always-on store of the same fact and is what the SAME-module use site already
  -- reads; this makes the cross-module use site read it too, under the same
  -- source-exact (mid, name) key.
  gctx.crossRun.crossModuleSchemeOblsQualRef :=
    qualPrepend
      (attributeModuleSchemeObls
        mid
        prog
        gctx.crossRun.crossModuleSchemeOblsQualRef.value
        mctx.mcCells.schemeObligationsRef.value)
      gctx.crossRun.crossModuleSchemeOblsQualRef.value
  -- Impl missing a required method: reads `classEnvHere` above, stage K's `CE` at this
  -- module's ordinal.  The miss arm of `ceRequiredAt` is `[]`, so an envelope that lacks an
  -- interface's row turns every live rejection here into a silent accept: `declEnvsRef` must
  -- hold the graph envelope of this run before the first module is checked.
  enterPass "checkImplCompletenessMap"
  checkImplCompletenessMap
    mctx
    (fst classEnvHere)
    (snd classEnvHere)
    (filterList (implHeadStands kinds) prog)
  -- (#5 / BREAK #2) obligation channels.  FLAT runs both channels + setNumlitFloatsGo
  -- here so the per-module pass can
  -- stamp the Float-typed int literals, and a Flat consumer that read them unstamped
  -- would get Int cells where the inference said Float.  MODULE runs both channels
  -- here and leaves the Float stamp to the graph-end drain (`SSNumlitFloats`), on
  -- every driver (#2705).

  -- The obligation universe is the `IE` projection bound ONCE as `moduleImplUniv` far above
  -- (see its block for why re-deriving it here would be a second whole-prefix rebuild for a
  -- value that cannot have changed).

  let obUniv = moduleImplUniv
  -- Unified checker, same `obUniv`.  Impl channel = (deferNonGround=True);
  -- call channel = (deferNonGround=False).
  -- #2705: BOTH channels run on EVERY driver.  A driver that infers impl
  -- bodies without checking their obligations lets a program `check` rejects
  -- reach codegen through `build`'s own elaboration.  `setNumlitFloatsGo` is not called
  -- here on any driver any more: the Float literal stamp is `SSNumlitFloats`,
  -- first step of the graph-end drain every Module-arm driver now runs.
  enterPass "settleWrittenGoals"
  let heldWritten = settleWrittenGoals mctx (liveIdSet mctx)
  recordLiveRoots mctx heldWritten
  judgeQuiescentGoals mctx ()
  refileDeterminedRows mctx ()
  enterPass "checkCallObligationsU"
  checkCallObligationsU mctx True obUniv mctx.mcCells.implObls.items.value
  checkCallObligationsU mctx False obUniv mctx.mcCells.obls.items.value
  enterPass "checkDeferredMatches"
  checkDeferredMatches mctx (reverseL mctx.mcCells.matchChecksDeferred.value)
  settleIndexDiscards mctx True
  enterPass "checkFixedWidthLiterals"
  checkFixedWidthLiterals mctx mctx.mcCells.numlitRanges.value
  checkWideLiterals mctx mctx.mcCells.wideLitRanges.value
  mctx.mcCells.localSchemesOut :=
    mapLocalSchemes mctx mctx.mcCells.localBindRefs.value
  mctx.mcCells.ctorsOut := dataEnv.teCtors
  -- #154 PR-A: grow the persistent DATA-universe by THIS module's PUBLIC data, AFTER the
  -- module's inference is complete (so the copy+overlay above saw pub 1..k-1 and NEVER this
  -- module's own pub twice) — the register-time mirror of foldModules' oracle
  -- accumulator, extended by `publicDataDecls prog`.  appendDataUniverse clobbers the working table refs,
  -- which are DEAD here (the next module's `freshModuleCtx` wipes them).  Flat leaves it untouched.
  -- `mid` is BOUND here: `appendDataUniverse`'s reload reads the alias universe at this
  -- module's own ordinal.
  appendDataUniverse mctx mid prog0
  let result = (
    ModuleBindings {
      mbSchemes = globalS ++ publishedSchemes,
      mbStandaloneSchemes = omFromPairs (reverseL publishedSchemes) omEmpty,
      mbMethodContexts = methodContexts mctx currentMethodRows,
    },
    progOut,
    mctx,
  )
  enterPass "graph"
  closeScope mctx ()
  result

-- Phase 4.55: infer each prop body with its declared params in scope, so the
-- prepass-marked EDictAt/EMethodAt route refs inside resolve.
-- Runs unconditionally: the native property runner compiles props as well as
-- the interpreter running them. Infer prop_body; unify t_bool.
-- A scope opened under `parent`, at the module's current level, in `parent`'s module.
childScope : ModuleCtx -> ScopeId -> ScopeOwner -> ScopeId
childScope mctx parent owner =
  let store = currentScopeStore mctx.mcGraph ()
  Scopes.freshScope
    store
    (Some parent)
    mctx.mcCells.currentLevel.value
    (Scopes.scopeFrame store parent).sfModuleId
    owner

-- A `test` body has type `Expectation` and a `prop` body, over its parameters, `Bool`.
-- `Expectation` is the library's, which the module that declares it tells apart from a
-- program's own type of the name (`testExpectation`).
inferTestBodies : TcEnv -> List Decl -> Unit
inferTestBodies env prog = each go prog
  where
    go (DTest _ name _ body) =
      inferClosedBody env (TestOwner name) [] body testExpectation
    go _ = ()

inferPropBodies : TcEnv -> List Decl -> Unit
inferPropBodies env prog = each go prog
  where
    go (DProp _ name params _ body) =
      inferClosedBody env (PropOwner name) params body (tconBuiltin "Bool")
    go _ = ()

-- The body of a declaration nothing calls: a binding group of its own, whose rows and
-- authorities are solved where it ends as a top-level binding's are.
inferClosedBody : TcEnv -> ScopeOwner -> List PropParam -> Expr -> Mono -> Unit
inferClosedBody outer owner params body bodyTy =
  -- The body's checks are located at the body (the declaration's span is its keyword),
  -- and its type at the value it returns.
  let env = withoutCaller (envAtIfSome (exprSpanLoc body) outer)
  let mctx = env.teDyn.dcModule
  let local = extendPropParams env params
  enterLevel mctx ()
  let scope = childScope mctx (captureScope mctx ()) owner
  -- A test or a property writes no context.
  let contract = beginEffectContract mctx DeclaredContract {
    dclBy = ByDeclaration,
    dclScope = scope,
    dclHeads = [],
    dclType = bodyTy,
    dclForce = pureRow,
    dclContext = [],
  }
  openScope mctx scope
  let oblMark = wMark mctx.mcCells.implObls
  let callMark = wMark mctx.mcCells.obls
  let dictMark = goalsMark mctx.mcGraph ()
  unifyIn
    (dynAtIfSome (valueSpanLoc body) env.teDyn)
    (inferExpected local body bodyTy)
    bodyTy
  let bodyGoals =
    _ => wWindow mctx.mcCells.implObls oblMark ++ callUOblsWindow mctx callMark
  let outerIds =
    _ => closedBodyRigidIds mctx mctx.mcCells.currentLevel.value (bodyGoals ())
  settleDeterminedReads env.teDyn outerIds outerIds bodyGoals
  settleFieldReads mctx True
  settleIndexDiscards mctx False
  resolvePendingJoins env.teDyn mctx.mcCells.currentLevel.value
  exitLevel mctx ()
  settleClosedBody mctx bodyTy oblMark callMark dictMark (_ =>
    enterLevel mctx ()
    finishEffectContract env.teDyn contract
    exitLevel mctx ())
  closeScope mctx ()

-- The variables of the goals [obls] that belong to a binder outside a closed body, whose
-- own are of level [level] and deeper.
closedBodyRigidIds : ModuleCtx -> Int -> List UObligation -> OrdMap Unit
closedBodyRigidIds mctx level obls =
  outerRigidIds (Some level) (flatMap (uOblArgs mctx.mcGraph) obls) omEmpty

-- A test or property body is a numeric boundary that publishes no polymorphic
-- result: nothing after it can determine its variables.  A variable below the
-- body's level (a property parameter, a value-restricted outer binding) belongs
-- to its enclosing binder and is held rigid, judged where it lives.  The body runs
-- the method-body settle sequence with an empty surviving set, then the verdict,
-- so a goal the body leaves open is judged here as a top-level binding's is.
-- [bodyTy] is the closed type the body was unified with, and [closeEffects] closes its
-- effect contract, once its goals are settled.
export
settleClosedBody : ModuleCtx ->
  Mono ->
  Int ->
  Int ->
  Int ->
  (Unit -> Unit) ->
  Unit
settleClosedBody mctx bodyTy oblMark callMark dictMark closeEffects =
  let level = mctx.mcCells.currentLevel.value + 1
  let addedObls = wWindow mctx.mcCells.implObls oblMark
  let bodyObls = addedObls ++ callUOblsWindow mctx callMark
  let rigidIds = closedBodyRigidIds mctx level bodyObls
  improveByUniqueImpl (dynFor mctx) rigidIds bodyObls
  determineGoals mctx rigidIds [] bodyObls
  let withheld = finalizeNumBoundary (dynFor mctx) NumBoundary {
    nbDisposition = NumBoundaryOwnedMethodBody level,
    nbMembers = [bodyTy],
    nbSurvivingIds = omEmpty,
    nbDefaultObls = addedObls ++ calleeNumObls mctx callMark dictMark,
    nbAmbiguityObls = addedObls,
    nbGuard = NumGuard {
      ngGoals = bodyObls,
      ngRigidIds = rigidIds,
      ngOuterBelow = Some level,
    },
  }
  improveByUniqueImpl (dynFor mctx) rigidIds bodyObls
  determineGoals mctx rigidIds [] bodyObls
  closeEffects ()
  rejectUndeterminedVectors
    mctx
    rigidIds
    omEmpty
    addedObls
    (callUOblsWindow mctx callMark
      ++ nestedRequireGoals mctx rigidIds omEmpty bodyObls)
  rejectWithheldAmbiguity mctx rigidIds withheld bodyObls

-- Binds each parameter `x : ty` at the type its annotation writes, a fresh variable for
-- each type variable in it.
extendPropParams : TcEnv -> List PropParam -> TcEnv
extendPropParams env [] = env
extendPropParams env ((PropParam x at _ ty) :: rest) =
  let mctx = mctxAtIfSome (Some at) env.teDyn.dcModule
  refuseBinderRow mctx ty
  let (declared, _, _) = astTypeFreshTbl mctx ty
  recordHoverBinder env.teDyn.dcModule x (Some at) declared []
  extendPropParams (extendLocalVar env x (monoScheme declared)) rest

-- The settle sequence at the module's quiescence (DICT-SEMANTICS §3, §6.2 T4), over the
-- goals on a variable a non-generalized member left open.  Such a variable in an
-- argument position belongs to no group, so no group's boundary determined a goal on
-- it; with every group closed the module does.  A variable a scheme quantifies is its
-- callers' and is held rigid.
--
-- The end of a module, in order: the types settle; a literal pattern takes its
-- scrutinee's type; an open numeric variable is defaulted (DICT-SEMANTICS §6.3 D1), and
-- the goals settle at what that fixed; rows and authorities follow the types
-- (EFFECTS-SEMANTICS §6.9); the root closes (`settleRoot`, `closeModuleRows`); what an
-- exported type still leaves open is closed or refused (`closeExports`).
settleLiveGoals : ModuleCtx -> Unit -> Unit
settleLiveGoals mctx _ =
  determineLiveGoals mctx
  settleDeferredPatLits mctx ()
  if defaultModuleNums mctx then determineLiveGoals mctx
  -- A goal a group left to the module can be on no variable by now: a later group gave
  -- it every type, and its instance still fixes the rows and authorities it names.
  equateGoalIndices
    (dynFor mctx)
    omEmpty
    (mctx.mcCells.implObls.items.value ++ mctx.mcCells.obls.items.value)

-- The variables the types of the module's closed members leave open (`liveVarIdsOf`).
liveIdSet : ModuleCtx -> Map Int Unit
liveIdSet mctx =
  idSetOf
    (flatMap (liveVarIdsOf mctx) mctx.mcCells.liveMembersRef.value.lmMonos)
    Map.empty

determineLiveGoals : ModuleCtx -> Unit
determineLiveGoals mctx =
  let liveIds = liveIdSet mctx
  if not (IdMap.isEmpty liveIds) then
    let openIds = o => flatMap monoUnboundIds (uOblArgs mctx.mcGraph o)
    let goals =
      filterList
        (o => anyList (i => IdMap.has i liveIds) (openIds o))
        (mctx.mcCells.implObls.items.value ++ mctx.mcCells.obls.items.value)
    let quantified =
      omFromNames
        (map
          intToString
          (filterList
            (i => IdMap.has i mctx.mcCells.deferrableVarIds.value)
            (flatMap openIds goals)))
        omEmpty
    improveByUniqueImpl (dynFor mctx) quantified goals
    determineGoals mctx quantified [] goals

-- Defaults the live variables a `Num` goal constrains, over every goal of the module on
-- one.  Whether there was one.
defaultModuleNums : ModuleCtx -> Bool
defaultModuleNums mctx =
  let liveIds = liveIdSet mctx
  if IdMap.isEmpty liveIds then
    False
  else
    let nums = liveNumsOf mctx liveIds
    let goals =
      mctx.mcCells.implObls.items.value ++ mctx.mcCells.obls.items.value
    defaultLiveNumRoots
      mctx
      nums.lnRoots
      (filterList (mentionsOpen mctx nums.lnIds) goals)
    isNonEmptyL nums.lnRoots

-- The live variables a `Num` goal of the module constrains, as types and as a set, and
-- the module's `Num` goals.
data LiveNums = LiveNums {
  lnRoots : List Mono,
  lnIds : Map Int Unit,
  lnGoals : List UObligation,
}

liveNumsOf : ModuleCtx -> Map Int Unit -> LiveNums
liveNumsOf mctx liveIds =
  let goals =
    mctx.mcCells.implObls.items.value
      ++ numCallObls mctx.mcGraph mctx.mcCells.obls.items.value
  let ids =
    dedupI (filterList (i => IdMap.has i liveIds) (numConstrainedIds goals))
  let byVar = numGoalsByVar goals
  LiveNums {
    lnRoots = filterMap (i => map fst (IdMap.get i byVar)) ids,
    lnIds = idSetOf ids Map.empty,
    lnGoals = goals,
  }

mentionsOpen : ModuleCtx -> Map Int Unit -> UObligation -> Bool
mentionsOpen mctx ids o =
  anyList
    (i => IdMap.has i ids)
    (flatMap monoUnboundIds (uOblArgs mctx.mcGraph o))

-- Records, at the module's end, the variables its non-generalized members still
-- leave open, for the graph-end drain (`GraphRun.liveRoots`).
recordLiveRoots : ModuleCtx -> List (WrittenContext, UObligation) -> Unit
recordLiveRoots mctx heldWritten =
  let members = mctx.mcCells.liveMembersRef.value.lmMonos
  let liveIds = dedupI (flatMap (liveVarIdsOf mctx) members)
  if isNonEmptyL liveIds then
    let nums = liveNumsOf mctx (idSetOf liveIds Map.empty)
    let memberVars =
      IdMap.fromList
        (map (c => (tyvarId c, TVar c)) (flatMap monoVarCells members))
    let g = mctx.mcGraph.graphRun
    g.liveRoots :=
      filterMap (i => IdMap.get i memberVars) liveIds ++ g.liveRoots.value
    g.liveGoals :=
      reverseL
          (liveGoalsOf
            mctx
            members
            (filterList
              (o =>
                o.pred.iface.irName == "Num" && mentionsOpen mctx nums.lnIds o)
              nums.lnGoals)
            heldWritten)
        ++ g.liveGoals.value

-- The module's held goals that a live root still leaves open, in the order they
-- were held, each under the first of [members] whose type mentions one of its live
-- variables.  A goal a later group grounded is the module's obligation check's.
-- [numGoals] are the `Num` ones defaulting withheld, which no boundary holds.
-- [heldWritten] are the ones a written context has still to give.
liveGoalsOf : ModuleCtx ->
  List Mono ->
  List UObligation ->
  List (WrittenContext, UObligation) ->
  List LiveGoal
liveGoalsOf mctx members numGoals heldWritten =
  let mid = mctx.mcCells.currentModuleRef.value
  let owners = memberOfIds mctx members
  let openIds = o => flatMap monoUnboundIds (uOblArgs mctx.mcGraph o)
  let held =
    verdict o =>
      map
        (k => LiveGoal {
          lgModule = mid,
          lgBinding = k,
          lgVerdict = verdict,
          lgGoal = o,
        })
        (findMap (i => IdMap.get i owners) (openIds o))
  let withoutLive =
    ids rigidIds =>
      fold
        (acc i =>
          if IdMap.has i owners then omDelete (intToString i) acc else acc)
        rigidIds
        ids
  filterMap
      ((rigidIds, window, o) =>
        held (HeldUndetermined (withoutLive (openIds o) rigidIds) window) o)
      (reverseL mctx.mcCells.heldLiveGoalsRef.value)
    ++ filterMap
      (held (HeldUndetermined omEmpty (goalWindowOf mctx.mcGraph [])))
      numGoals
    ++ filterMap ((ctx, o) => held (HeldWritten ctx) o) heldWritten

-- Each live variable of [members] under the index of the first member whose type
-- mentions it.
memberOfIds : ModuleCtx -> List Mono -> Map Int Int
memberOfIds mctx members =
  fst
    (fold
      ((owners, k) m => (
        fold
          (acc i => if IdMap.has i acc then acc else IdMap.insert i k acc)
          owners
          (liveVarIdsOf mctx m),
        k + 1,
      ))
      (Map.empty, 0)
      members)

-- The verdict on the goals boundaries left to quiescence, once every group of the
-- module has closed: no later group is left to ground their variables, so each is
-- judged as its boundary would have judged it, and so are the prerequisites its
-- boundary left to this point (`nestedRequireGoals`).
judgeQuiescentGoals : ModuleCtx -> Unit -> Unit
judgeQuiescentGoals mctx _ =
  let goals = reverseL mctx.mcCells.quiescentGoalsRef.value
  mctx.mcCells.quiescentGoalsRef := []
  each
    ((rigidIds, window, o) =>
      each
        (undeterminedVectorVerdict mctx rigidIds omEmpty window)
        (o :: nestedRequireGoals mctx rigidIds omEmpty [o]))
    goals

-- Keeps the types [monos] of a closed group's members that hold a variable no scheme
-- quantifies, for `liveMemberIds` to read.
noteLiveMembers : ModuleCtx -> List Mono -> Unit
noteLiveMembers mctx monos = match filterList (isLiveMember mctx) monos
  [] => ()
  open =>
    let live = mctx.mcCells.liveMembersRef.value
    mctx.mcCells.liveMembersRef := { live | lmMonos = open ++ live.lmMonos }
    addLiveVars mctx (flatMap monoVarCells open)

-- The variables a later group can still ground (§6.2 T2): those no scheme
-- quantifies in the types of the top-level members closed so far
-- (`noteLiveMembers`).  The answer may also hold a variable bound since, which is in no
-- type a goal is read with.  A variable that an error explains (`isPoisoned`) is no
-- group's to ground: the error explains every goal on it, in this module and in an
-- importer.
-- PERF: every group with a goal to judge asks, so a member's type is not walked again.
-- An open variable stays open until it is bound, and `dropLiveVars` takes out the ones
-- that stop being live, so only what a bound one now stands for is new.
liveMemberIds : ModuleCtx -> OrdMap Unit
liveMemberIds mctx =
  let live = mctx.mcCells.liveMembersRef.value
  if anyList tyvarIsBound live.lmCells then
    let (bound, open) = partition tyvarIsBound live.lmCells
    mctx.mcCells.liveMembersRef := { live | lmCells = open }
    addLiveVars mctx (flatMap (c => monoVarCells (TVar c)) bound)
  mctx.mcCells.liveMembersRef.value.lmIds

tyvarIsBound : Ref Tyvar -> Bool
tyvarIsBound cell = match !cell
  Link _ => True
  Unbound _ _ => False

-- Adds the live ones of [cells], unbound variables, to the module's.
addLiveVars : ModuleCtx -> List (Ref Tyvar) -> Unit
addLiveVars mctx cells =
  let live = mctx.mcCells.liveMembersRef.value
  mctx.mcCells.liveMembersRef :=
    fold
      (acc c =>
        let key = intToString (tyvarId c)
        if omHasKey key acc.lmIds || not (isLiveVar mctx (tyvarId c)) then
          acc
        else
          { acc |
            lmCells = c :: acc.lmCells,
            lmIds = omInsert key () acc.lmIds,
          })
      live
      cells

isLiveMember : ModuleCtx -> Mono -> Bool
isLiveMember mctx m = isNonEmptyL (liveVarIdsOf mctx m)

liveVarIdsOf : ModuleCtx -> Mono -> List Int
liveVarIdsOf mctx m = filterList (isLiveVar mctx) (monoUnboundIds m)

isLiveVar : ModuleCtx -> Int -> Bool
isLiveVar mctx i =
  not (isPoisoned mctx i)
    && not (IdMap.has i mctx.mcCells.deferrableVarIds.value)

-- The DECLARATION-site sibling of `externSchemes` (#2072).
--
-- The `externSchemes … runtimeDecls` call sites (`types/typecheck.mdk`) build the STDLIB EXTERN
-- CATALOG's schemes: `stdlib/runtime.mdk`'s 138 `extern` lines (derived: `grep -c
-- '^extern ' stdlib/runtime.mdk`), whose written rows ARE the effect vocabulary.
-- They must stay byte-identical.
--
-- THIS one is the `checkBodyImpl` call, which processes whichever program is under
-- check — normally a USER file, where an `extern f : Int -> <> Int` would type as
-- a pure `Int -> Int`: a one-line escape hatch through the whole effect system.
--
-- This function does not rewrite a declared row: stamping `FFI` into the terminal row
-- whenever the label was absent would mean the declared row was never checked against
-- what is enforced — `<Net "a.com/*">` silently becoming `<FFI, Net "a.com/*">` exactly
-- as `<>` silently becoming `<FFI>`.  A signature that says one thing and types as another
-- is the defect, not the missing atom.  The honesty requirement is a CHECK
-- (`ffiCheckExternsLabelled`, run beside the crossable guard at the same
-- `checkBodyImpl` seam): a user extern's terminal row must ALREADY name `FFI`,
-- whatever else it names, or the declaration is a located type error.  The scheme
-- built here is the declaration verbatim.
userExternSchemes : ModuleCtx -> List Decl -> List (String, Scheme)
userExternSchemes mctx decls =
  externSchemesGo mctx (nonGeneratedExternDecls (externDecls decls))

-- The pre-#1280 body, unchanged, over the ORIGIN-STAMPED list.  It is split out
-- rather than folded into `externSchemes` so that the recursion cannot re-enter
-- the origin-stamping walk on its own tail — the shape that turns a one-pass `map`
-- into a quadratic, which is the defect class `compiler/AGENTS.md` opens with.
--
-- It took a `stamp : Bool` until F1 (epic #2070), selecting whether to rewrite the
-- declared type with an `FFI` atom.  Both call sites now pass the declaration
-- through verbatim — the stdlib catalog always did, and the user-declaration site
-- checks the row instead of rewriting it (`ffiCheckExternsLabelled`) — so the
-- parameter is gone rather than left as a constant nobody may vary.
export
externSchemesGo : ModuleCtx -> List Decl -> List (String, Scheme)
externSchemesGo mctx decls =
  map ((n, ty) => (n, sigToScheme mctx ty)) (directExternSigs decls)

sigsOf : List Decl -> List (String, Ty)
sigsOf [] = []
sigsOf ((DTypeSig _ n ty _) :: rest) = (n, ty) :: sigsOf rest
sigsOf ((DAttrib _ d) :: rest) = sigsOf (d :: rest)
sigsOf (_ :: rest) = sigsOf rest

-- The Module arm's import overlay, registered over [env] without elaborating a
-- second time what the populations already hold.  A public data declaration is
-- elaborated once, by `appendDataUniverse` at the end of its own module's arm, and
-- an importer reads that payload back by declaration identity.  The overlay's other
-- decls (aliases, newtypes, attributed or private data, a declaration with no
-- identity) are registered exactly as `registerAllData` registers them.
--
-- A served declaration skips `recordDeclKinds` and `registerVariants`' kind, atom
-- and variance rows: it is public data of an earlier module, so stage K's seed
-- (`declEnvSeedDataUniverse`) already holds those rows under the same identity keys.
-- Its field-owner keys are still added, as `registerRecordInfoKeyed` adds them.
-- [prog] is the reading module's own declarations.
registerImportOverlay : TcEnv -> List Decl -> List Decl -> TcEnv
registerImportOverlay env prog overlay =
  seedParamPolarityFixpointScoped env.teDyn.dcModule overlay overlay
  let ctorPop = env.teDyn.dcModule.mcGraph.crossRun.universeCtorPop.value
  let recordPop = env.teDyn.dcModule.mcGraph.crossRun.universeRecordPop.value
  let served = map (d => (d, overlayCachedRows ctorPop recordPop d)) overlay
  recordDeclKinds
    env.teDyn.dcModule
    (filterMap (p => if isNone (snd p) then Some (fst p) else None) served)
  let env1 =
    fold
      (e p => if isAliasDecl (fst p) then registerData e (fst p) else e)
      env
      served
  -- Cycles out before any field elaborates, as in `registerDeclsAliasesFirst`.
  rejectCyclicAliases env.teDyn.dcModule prog
  fold
    (e p => match snd p
      None => if isAliasDecl (fst p) then e else registerData e (fst p)
      Some rows => registerCachedRows e rows)
    env1
    served

-- A data declaration served from the populations: its declaring module, its name
-- and its constructors, in variant order.
data ServedData = ServedData TyConOrigin String (List CachedCtor)

-- The cached constructor schemes and record infos of [d], in variant order, when
-- every one of its constructors has a population row under its own identity; any
-- miss declines for the whole declaration.  Only `DData` has rows to serve, and
-- declining is never wrong: a declined decl is registered by `registerData`,
-- which is where a new `Decl` constructor has to be decided, so the final
-- clause covers every other constructor rather than naming each.
overlayCachedRows : SpellingPop Scheme ->
  SpellingPop RecordInfo ->
  Decl ->
  Option ServedData
overlayCachedRows ctorPop recordPop (DData { dataName, dataCtors, dataOrigin, ... }) =
  map
    (ServedData dataOrigin dataName)
    (cachedVariantRows ctorPop recordPop dataOrigin dataCtors)
overlayCachedRows _ _ _ = None

-- One served constructor: its declared name, its scheme, and its record when its
-- fields are named.
data CachedCtor = CachedCtor String Scheme (Option RecordInfo)

cachedVariantRows : SpellingPop Scheme ->
  SpellingPop RecordInfo ->
  TyConOrigin ->
  List Variant ->
  Option (List CachedCtor)
cachedVariantRows ctorPop recordPop o xs0 = go xs0
  where
    go [] = Some []
    go ((Variant cn payload) :: rest) = do
      ident <- mkIdent NsCtor o cn
      s <- spLookupIdent ident cn ctorPop
      ri <- cachedRecordRow recordPop ident cn payload
      later <- go rest
      Some (CachedCtor cn s ri :: later)

-- A named-field variant's cached `RecordInfo`, `None` when the population lacks
-- it; a positional variant has none to look up.
cachedRecordRow : SpellingPop RecordInfo ->
  Ident ->
  String ->
  ConPayload ->
  Option (Option RecordInfo)
cachedRecordRow recordPop ident cn (ConNamed _ _) =
  map Some (spLookupIdent ident cn recordPop)
cachedRecordRow _ _ _ _ = Some None

registerCachedRows : TcEnv -> ServedData -> TcEnv
registerCachedRows env0 (ServedData o tyName ctors) =
  fold
    (env (CachedCtor cn s ri) =>
      each (registerCachedRecord env.teDyn.dcModule o tyName cn) ri
      addCtor env o tyName cn s)
    env0
    ctors

registerCachedRecord : ModuleCtx ->
  TyConOrigin ->
  String ->
  String ->
  RecordInfo ->
  Unit
registerCachedRecord mctx o tyName key ri =
  mctx.mcCells.recordPopRef :=
    spInsert
      (mkIdent NsCtor o key)
      key
      tyName
      ri
      mctx.mcCells.recordPopRef.value
  mctx.mcCells.fieldOwnersRef :=
    addFieldOwners key (recordFieldNames ri) mctx.mcCells.fieldOwnersRef.value

sigNamesToSet : List (String, Ty) -> OrdMap Unit -> OrdMap Unit
sigNamesToSet [] m = m
sigNamesToSet ((n, _) :: rest) m = sigNamesToSet rest (omInsert n () m)

processTopGroups : TcEnv ->
  List (String, Ty) ->
  List (String, (List Pat, Expr)) ->
  List String ->
  (List (String, Scheme), OrdMap (List (List Pat, Expr)))
processTopGroups env sigs defs names =
  env.teDyn.dcModule.mcCells.sigNameSetRef := sigNamesToSet sigs omEmpty
  env.teDyn.dcModule.mcCells.sigTyMapRef := omFromPairs (reverseL sigs) omEmpty
  let grouped = groupClauses defs
  let deps = depGraphMap names grouped
  processSCCs env sigs deps grouped (tarjanSCCs names deps)

-- What the module's scopes left to its root, decided: first the goals on a variable no
-- group owned, which give rows and authorities their terms, then the variables no scope
-- owned take their least solution over every use in the module, and each
-- obligation over them fails or holds.  A cell an exported monomorphic binding
-- of [schemes] holds is an importer's to use too, so it is never defaulted,
-- and one still unsolved is refused at its binding in place of the
-- obligations over it.
settleRoot : TcEnv ->
  OrdMap Unit ->
  List (String, Scheme) ->
  OrdMap (List (List Pat, Expr)) ->
  Unit
settleRoot env exported schemes grouped =
  let mctx = env.teDyn.dcModule
  resolvePendingJoins env.teDyn 0
  settleFieldReads mctx True
  settleLiveGoals mctx ()
  let contexts = contextsHere mctx
  let failures = EffectSolver.closeRootAuthorities
    mctx.mcCells.effectSummaries
    mctx.mcCells.rigidAuthvarsRef.value
    (IdMap.unions (map snd (rootCellsOf exported contexts schemes)))
    (widenOpenedFor mctx)
    (site => site.osFn)
  -- read again after the close: a cell the root solved no longer appears
  let unsolved = rootCellsOf exported contexts schemes
  let unsolvedIds = IdMap.unions (map snd unsolved)
  reportEffectSummaryFailures
    mctx
    None
    (filterList (f => not (failureMentions unsolvedIds f)) failures)
  let _ =
    fold
      (seen u => reportUnsolvedExport mctx schemes grouped seen u)
      Map.empty
      unsolved
  ()

rootUnsettledMsg : String
rootUnsettledMsg =
  "internal error: an authority obligation was left undecided when the module closed, so this check may have accepted a value outside its bound; please report this program"

-- Each exported binding with the authority cells its published type and context hold
-- unquantified: a binding the value restriction keeps monomorphic leaves its
-- type's cells to the module root.
rootCellsOf : OrdMap Unit ->
  OrdMap (List VecObl) ->
  List (String, Scheme) ->
  List (String, Map Int Unit)
rootCellsOf exported contexts schemes =
  flatMap
    ((name, scheme) =>
      let ids = heldAuthIds scheme (optionOr [] (omLookup name contexts))
      if omHasKey name exported && not (IdMap.isEmpty ids) then
        [(name, ids)]
      else
        [])
    schemes

-- The authorities a scheme and its context hold unquantified.
heldAuthIds : Scheme -> List VecObl -> Map Int Unit
heldAuthIds scheme context =
  let (Forall _ _ auths _ _ _) = scheme
  let below = flatMap (o => o.voArgs) context
  fold
    (acc id => IdMap.delete id acc)
    (fold (acc arg => authIdsIn arg acc) (unquantifiedAuthIds scheme) below)
    auths

failureMentions : Map Int Unit -> SummaryFailure ObligationSite -> Bool
failureMentions ids _
  | Map.isEmpty ids = False
failureMentions ids failure = match failure.esfAuthority
  Some (lo, hi) =>
    anyList (c => IdMap.has (authvarId c) ids) (authVars lo ++ authVars hi)
  None => False

-- An exported binding whose published type (or residual context) still holds
-- a cell after the root solved: nothing in its module bounds it below, and an
-- importer cannot supply it later.  Each cell is reported once, at the first
-- exported binding that holds it; the obligations over it are this failure,
-- not separate ones.  Located at the binding's first located expression.
-- When a module-level value that is no function holds the cell, the remedy
-- names that value: a signature on the exported binding alone leaves the cell
-- to the next binding that reads the value.
reportUnsolvedExport : ModuleCtx ->
  List (String, Scheme) ->
  OrdMap (List (List Pat, Expr)) ->
  Map Int Unit ->
  (String, Map Int Unit) ->
  Map Int Unit
reportUnsolvedExport mctx schemes grouped seen (name, ids) =
  if IdMap.foldWithKey (acc id _ => acc && IdMap.has id seen) True ids then
    seen
  else
    let loc = match clausesOf name grouped
      (_, body) :: _ => firstExprLoc body
      [] => None
    let remedy = match filterList (holdsCellOf name ids) schemes
      (held, _) :: _ =>
        "the authority is that of the module's value `\{held}`, so give `\{held}` a type signature that names it"
      [] =>
        "give `\{name}`, or the value it uses, a type signature that names the authority"
    pushTypeErrorAt
      mctx
      TExportUnsolvedAuthority
      loc
      "exported binding `\{name}` has an authority in its type that nothing in this module determines; \{remedy}"
    IdMap.union seen ids

-- A binding other than [name] that is no function and whose type holds one
-- of the cells [ids] as an authority by itself.  One that holds the cell
-- beside something else (`cell | "cfg/*"`) reads from it, and a signature
-- there determines nothing of the cell.
holdsCellOf : String -> Map Int Unit -> (String, Scheme) -> Bool
holdsCellOf name ids (other, scheme) =
  other /= name
    && not (functionScheme scheme)
    && IdMap.foldWithKey
      (acc id _ => acc || IdMap.has id ids)
      False
      (loneAuthIds (schemeMono scheme) Map.empty)

-- HM-CORE-SEMANTICS §1, clause 6: what a value the value restriction keeps monomorphic
-- leaves open in the type of an exported binding is settled here, or the first importer
-- checked would settle it for the others.  A row that stands only at covariant positions
-- takes its least solution, the pure row, at which each use may read it as any other
-- (`closeCovariantRows`).  Any other row, and
-- any type variable, is refused, once, at the first exported binding that holds it.
--
-- A refused type variable then stands for a refused type, so no goal on it is reported
-- again, and the schemes returned quantify what was refused, so every use is at a type of
-- its own.  A binding that also holds an unsolved authority has its error
-- (`reportUnsolvedExport`), and the signature that asks for settles all of them.  An input of
-- a REPL session is not judged: the session holds the bindings it keeps to a closed type
-- itself (`savedBindings`, compiler/tools/repl_session.mdk).
--
-- `main` is the program body: no binding reads it, so it is not judged, and what its type
-- leaves open (`main = exit 0`) is published settled (`settledBody`).
closeExports : ModuleCtx ->
  OrdMap Unit ->
  OrdMap (List (List Pat, Expr)) ->
  List (String, Scheme) ->
  List (String, Scheme)
closeExports mctx exported grouped schemes
  | omHasKey
    mctx.mcCells.currentModuleRef.value
    mctx.mcGraph.config.value.tcIncrements = schemes
  | otherwise =
    let liveIds = liveIdSet mctx
    let contexts = contextsHere mctx
    let (published, fixedRows) =
      closeCovariantRows mctx exported contexts schemes
    let authorities =
      IdMap.unions (map snd (rootCellsOf exported contexts published))
    if IdMap.isEmpty liveIds
      && IdMap.isEmpty fixedRows
      && IdMap.isEmpty authorities then
      published
    else
      let bindings = map (openBindingOf liveIds fixedRows contexts) published
      let judged = omDelete "main" exported
      let (types, rows) = refuseOpen mctx judged grouped bindings
      let refused = RefusedParts {
        rpTypes = idSetOf types Map.empty,
        rpRows = rows,
        rpAuthorities = authorities,
      }
      let publishedAs b =
        if b.obName == "main" && omHasKey "main" exported then
          settledBody mctx refused b
        else
          quantifyingRefused refused b
      map (b => (b.obName, publishedAs b)) bindings

-- The inferred context of each top-level binding.  A local binding's is kept under the
-- binding id 0, in the same table.
contextsHere : ModuleCtx -> OrdMap (List VecObl)
contextsHere mctx =
  let own ((name, id), obls) = if id == 0 then None else Some (name, obls)
  omFromPairs
    (reverseL (filterMap own mctx.mcCells.schemeObligationsRef.value))
    omEmpty

-- A top-level binding and what its type and context leave open.
data OpenBinding = OpenBinding {
  obName : String,
  obScheme : Scheme,
  obContext : List VecObl,
  obTypes : List (Ref Tyvar),
  obRows : List Int,
}

openBindingOf : Map Int Unit ->
  Map Int Unit ->
  OrdMap (List VecObl) ->
  (String, Scheme) ->
  OpenBinding
openBindingOf liveIds fixedRows contexts (name, scheme) =
  let context = optionOr [] (omLookup name contexts)
  let quantified = idSetOf (schemeIds scheme) Map.empty
  let cells =
    flatMap monoVarCells (schemeMono scheme :: flatMap (o => o.voArgs) context)
  let isOpen cell =
    IdMap.has (tyvarId cell) liveIds
      && not (IdMap.has (tyvarId cell) quantified)
  OpenBinding {
    obName = name,
    obScheme = scheme,
    obContext = context,
    obTypes = filterList isOpen cells,
    obRows =
      if IdMap.isEmpty fixedRows then
        []
      else
        filterList
          (i => IdMap.has i fixedRows)
          (IdMap.keys (heldRowIds scheme context)),
  }

-- The effect rows a scheme and its context hold unquantified.
heldRowIds : Scheme -> List VecObl -> Map Int Unit
heldRowIds scheme context =
  let (Forall _ rows _ _ _ _) = scheme
  let below = flatMap (o => o.voArgs) context
  fold
    (acc id => IdMap.delete id acc)
    (fold (acc arg => effectRoots arg acc) (unquantifiedRowIds scheme) below)
    rows

-- [schemes] with each row the types and contexts of the [exported] ones leave open at covariant
-- positions alone quantified in them, and the ids of the other open rows.  The module holds such
-- a row at the pure one, and a value at the pure row is one at every row, so each use may choose.
-- The scheme's variable is a copy: the module's own is closed, and a test sibling that sees a
-- private `Ref` at it cannot give it another row.
closeCovariantRows : ModuleCtx ->
  OrdMap Unit ->
  OrdMap (List VecObl) ->
  List (String, Scheme) ->
  (List (String, Scheme), Map Int Unit)
closeCovariantRows mctx exported contexts schemes =
  let noteBinding acc (name, scheme) =
    let context = optionOr [] (omLookup name contexts)
    let ids = heldRowIds scheme context
    if not (omHasKey name exported) || IdMap.isEmpty ids then
      acc
    else
      let (Forall _ _ _ _ force mono) = scheme
      let note at t rows = rowPositions mctx (id => IdMap.has id ids) at t rows
      fold
        (rows arg => note Held arg rows)
        (note Produced (TEff force) (note Produced mono acc))
        (flatMap (o => o.voArgs) context)
  let held = fold noteBinding IdMap.empty schemes
  let (free, fixed) = partition (row => row.orCovariant) (IdMap.values held)
  let copies =
    IdMap.fromList
      (map (row => (effvarId row.orCell, freshEffvar mctx ())) free)
  let published =
    if isEmptyL free then
      schemes
    else
      map
        ((name, scheme) =>
          if omHasKey name exported then
            (name, quantifyingCopies mctx copies scheme)
          else
            (name, scheme))
        schemes
  each (row => bindRow mctx row.orCell pureRow) free
  (published, idSetOf (map (row => effvarId row.orCell) fixed) Map.empty)

quantifyingCopies : ModuleCtx -> Map Int (Ref Effvar) -> Scheme -> Scheme
quantifyingCopies mctx copies scheme =
  let (Forall ids rows auths residual force mono) = scheme
  let own =
    filterMap
      (id => map (copy => (id, copy)) (IdMap.get id copies))
      (IdMap.keys (effectRoots mono IdMap.empty))
  if isEmptyL own then
    scheme
  else
    Forall
      ids
      (rows ++ map (snd >> effvarId) own)
      auths
      residual
      force
      (substMono mctx.mcGraph [] own [] mono)

data OpenRow = OpenRow { orCell : Ref Effvar, orCovariant : Bool }

-- Where a position stands in a type: in what a value of it gives, in what it takes, or in
-- a slot that holds the type by equality, which nothing below it leaves.
data Position = Produced | Taken | Held

-- Adds the open rows of [t] that [counts] holds of, with whether every occurrence so far
-- was covariant.
rowPositions : ModuleCtx ->
  (Int -> Bool) ->
  Position ->
  Mono ->
  Map Int OpenRow ->
  Map Int OpenRow
rowPositions mctx counts = go
  where
    go at t acc = match normalize t
      TFun a row b => go at b (go (flipped at) a (noteRow at row acc))
      TApp f a => go (slotOf at f) a (go at f acc)
      TQual a _ => go at a acc
      TEff row => noteRow at row acc
      TVar _ | TCon _ _ | TRigid _ | TAuth _ => acc
    noteRow at row acc =
      IdMap.foldWithKey
        (m id cell =>
          if counts id then
            let before = option True (r => r.orCovariant) (IdMap.get id m)
            IdMap.insert
              id
              OpenRow { orCell = cell, orCovariant = before && isProduced at }
              m
          else
            m)
        acc
        (effectCells (TEff row) IdMap.empty)
    slotOf at f = match producedSlotCovariants mctx f
      True :: _ => at
      _ => Held
    flipped Produced = Taken
    flipped Taken = Produced
    flipped Held = Held
    isProduced Produced = True
    isProduced _ = False

-- Reports what each exported one of [bindings] leaves open and no earlier one does, and
-- answers the ids of the refused types that stand for the variables, and of the rows.
refuseOpen : ModuleCtx ->
  OrdMap Unit ->
  OrdMap (List (List Pat, Expr)) ->
  List OpenBinding ->
  (List Int, Map Int Unit)
refuseOpen mctx exported grouped bindings =
  -- The first value to hold each: a binding comes after those it reads.
  let first idsOf =
    fold
      (acc b =>
        fold
          (m id => IdMap.insertWith (_ earlier => earlier) id b m)
          acc
          (idsOf b))
      IdMap.empty
      (filterList (b => not (isFunctionBinding grouped b.obName)) bindings)
  let typeOwners = first (b => map tyvarId b.obTypes)
  let rowOwners = first (b => b.obRows)
  let judge (types, rows) b =
    let cells = filterList (c => not (isPoisoned mctx (tyvarId c))) b.obTypes
    let ids = filterList (i => not (IdMap.has i rows)) b.obRows
    let owner = match cells
      cell :: _ => IdMap.get (tyvarId cell) typeOwners
      [] => andThen (head ids) (i => IdMap.get i rowOwners)
    if isEmptyL cells && isEmptyL ids || not (omHasKey b.obName exported) then
      (types, rows)
    else
      if IdMap.isEmpty (heldAuthIds b.obScheme b.obContext) then
        reportOpenExport mctx grouped (optionOr b owner) b
      (flatMap (closeRefused mctx) cells ++ types, idSetOf ids rows)
  fold judge ([], IdMap.empty) bindings

isFunctionBinding : OrdMap (List (List Pat, Expr)) -> String -> Bool
isFunctionBinding grouped name =
  anyList
    ((pats, body) => isNonEmptyL pats || isSyntacticLambda body)
    (clausesOf name grouped)

-- Binds the open variable [cell] to a refused type and answers that type's variable.  A
-- variable an earlier cell of the list already closed answers none.
closeRefused : ModuleCtx -> Ref Tyvar -> List Int
closeRefused mctx cell = match normalize (TVar cell)
  TVar root if tyvarId root >= 0 =>
    let refused = refusedVar mctx
    unify mctx (TVar root) refused
    monoUnboundIds refused
  _ => []

-- The ids of the refused types, of the rows and of the authorities a module's exports leave
-- open, each reported.
data RefusedParts = RefusedParts {
  rpTypes : Map Int Unit,
  rpRows : Map Int Unit,
  rpAuthorities : Map Int Unit,
}

quantifyingRefused : RefusedParts -> OpenBinding -> Scheme
quantifyingRefused refused b =
  let (Forall ids rows auths residual force mono) = b.obScheme
  let refusedOf known held = filterList (i => IdMap.has i known) held
  Forall
    (ids ++ dedupI (refusedOf refused.rpTypes (monoUnboundIds mono)))
    (rows
      ++ refusedOf
        refused.rpRows
        (IdMap.keys (heldRowIds b.obScheme b.obContext)))
    (auths
      ++ refusedOf
        refused.rpAuthorities
        (IdMap.keys (heldAuthIds b.obScheme b.obContext)))
    residual
    force
    mono

-- The scheme of the program body [b]: `Unit` for each type variable and the pure row for each
-- row it leaves open, so that it reads the same to every importer.  The module's own variables
-- stay open, and a goal on one still has its own error.
settledBody : ModuleCtx -> RefusedParts -> OpenBinding -> Scheme
settledBody mctx refused b =
  let (Forall ids rows auths residual force mono) = quantifyingRefused refused b
  let types =
    map
      (cell => (tyvarId cell, tconBuiltin "Unit"))
      (filterList (c => not (isPoisoned mctx (tyvarId c))) b.obTypes)
  let effects =
    map
      (i => (i, Ref (ELink 0 pureRow)))
      (filterList (i => not (IdMap.has i refused.rpRows)) b.obRows)
  Forall
    ids
    rows
    auths
    residual
    force
    (substMono mctx.mcGraph types effects [] mono)

-- [owner] is the value the open part is of, which the annotation goes on: one on a
-- function that reads the value would leave it open.
reportOpenExport : ModuleCtx ->
  OrdMap (List (List Pat, Expr)) ->
  OpenBinding ->
  OpenBinding ->
  Unit
reportOpenExport mctx grouped owner b =
  let loc = match clausesOf b.obName grouped
    (_, body) :: _ => firstExprLoc body
    [] => None
  pushTypeErrorHelpFixAt
    mctx
    TExportOpenType
    loc
    (openExportMsg b.obName (withBlanks mctx b.obContext b) owner.obName)
    (openExportHelp
      owner.obName
      (if owner.obName == b.obName then
        None
      else
        Some (withBlanks mctx [] owner))
      (functionScheme owner.obScheme))
    None

-- The binding's type under [context] as they print, each open part a `_`.
withBlanks : ModuleCtx -> List VecObl -> OpenBinding -> String
withBlanks mctx context b =
  let (Forall ids rows auths residual force mono) = b.obScheme
  let types = map (cell => (tyvarId cell, TRigid "_")) b.obTypes
  let blankRow =
    Ref (ELink 0 (EffRow [Atom (builtinLabel "_") (AConst PUnit)] None))
  let effects = map (i => (i, blankRow)) b.obRows
  let blank = substMono mctx.mcGraph types effects []
  ppSchemeCon
    (map (o => { o | voArgs = map blank o.voArgs }) context)
    (Forall ids rows auths residual force (blank mono))

functionScheme : Scheme -> Bool
functionScheme (Forall _ _ _ _ _ mono) = match normalize mono
  TFun _ _ _ => True
  _ => False

-- process each SCC in topological order, as the letrec groups `bindingGroups` splits
-- it into.  The clause map is threaded through and returned: a Module-arm group's
-- clauses come back MARKED (`processSCC`), and `checkBodyImpl` writes them back into
-- the module's tree.
processSCCs : TcEnv ->
  List (String, Ty) ->
  OrdMap (List String) ->
  OrdMap (List (List Pat, Expr)) ->
  List (List String) ->
  (List (String, Scheme), OrdMap (List (List Pat, Expr)))
processSCCs outer sigs deps grouped0 sccs = go outer grouped0 sccs
  where
    go _ grouped [] = ([], grouped)
    go env grouped (scc :: rest) =
      let (contracted, groups) = bindingGroups env deps grouped scc
      let marks = goalMarks env.teDyn.dcModule
      let (env2, schemes, grouped2) = goGroups contracted grouped groups
      settleAwaited env.teDyn marks (awaitedTypes groups schemes)
      let (restSchemes, grouped3) = go env2 grouped2 rest
      (schemes ++ restSchemes, grouped3)

    goGroups env grouped [] = (env, [], grouped)
    goGroups env grouped (group :: rest) =
      let (env2, schemes, grouped2) = processSCC env sigs grouped group
      let (env3, restSchemes, grouped3) = goGroups env2 grouped2 rest
      (env3, schemes ++ restSchemes, grouped3)

-- One letrec group.  [bgAwaited]: signed members of its SCC use it and are inferred
-- after it, so a use can still determine what its members' types leave open.
data BindingGroup = BindingGroup { bgMembers : List String, bgAwaited : Bool }

goalMarks : ModuleCtx -> GoalMarks
goalMarks mctx = GoalMarks {
  gmGoals = goalsMark mctx.mcGraph (),
  gmObls = wMark mctx.mcCells.implObls,
  gmCalls = wMark mctx.mcCells.obls,
}

awaitedTypes : List BindingGroup -> List (String, Scheme) -> List Mono
awaitedTypes groups schemes =
  let awaited =
    omFromNames
      (flatMap (g => g.bgMembers) (filterList (g => g.bgAwaited) groups))
      omEmpty
  filterMap
    ((name, Forall _ _ _ _ _ t) =>
      if omHasKey name awaited then Some t else None)
    schemes

-- The settle sequence at the end of an SCC (DICT-SEMANTICS §6.3 D1, D3), over the
-- variables its awaited members [types] still leave open: a member that does not
-- generalize keeps them live, and with the signed members inferred no use in the SCC is
-- still to fix one.  [marks] are where the SCC's goals begin.
settleAwaited : DynCtx -> GoalMarks -> List Mono -> Unit
settleAwaited dyn marks types =
  let mctx = dyn.dcModule
  let members = filterList (t => isNonEmptyL (liveVarIdsOf mctx t)) types
  if isNonEmptyL members then
    let liveIds = idSetOf (flatMap (liveVarIdsOf mctx) members) Map.empty
    let addedObls = wWindow mctx.mcCells.implObls marks.gmObls
    let goals = addedObls ++ callUOblsWindow mctx marks.gmCalls
    let numObls = addedObls ++ calleeNumObls mctx marks.gmCalls marks.gmGoals
    let othersIds =
      omFromNames
        (map
          intToString
          (filterList
            (i => not (IdMap.has i liveIds))
            (flatMap monoUnboundIds (flatMap (uOblArgs mctx.mcGraph) goals)
              ++ numConstrainedIds numObls)))
        omEmpty
    let unownedIds =
      omFromNames (map intToString (groupArgUnboundIds members)) othersIds
    let guard = NumGuard {
      ngGoals = goals,
      ngRigidIds = othersIds,
      ngOuterBelow = None,
    }
    let determine =
      _ =>
        improveByUniqueImpl dyn othersIds goals
        determineGoals mctx unownedIds [] goals
    determine ()
    let withheld = finalizeNumBoundary dyn NumBoundary {
      nbDisposition = NumBoundaryOwnedScc (mctx.mcCells.currentLevel.value + 1),
      nbMembers = members,
      nbSurvivingIds = tiedSurvivors mctx.mcGraph members guard othersIds,
      nbDefaultObls = numObls,
      nbAmbiguityObls = [],
      nbGuard = guard,
    }
    determine ()
    rejectWithheldAmbiguity mctx unownedIds withheld goals

-- HM-CORE-SEMANTICS §5: the groups an SCC is inferred in, dependencies first, and the
-- environment they are inferred in.  A signed member is in scope at its contract, so
-- a reference to it is no dependency, and an unsigned member generalizes before the
-- signed ones that use it.
bindingGroups : TcEnv ->
  OrdMap (List String) ->
  OrdMap (List (List Pat, Expr)) ->
  List String ->
  (TcEnv, List BindingGroup)
bindingGroups env _ _ [member] =
  (env, [BindingGroup { bgMembers = [member], bgAwaited = False }])
bindingGroups env deps grouped members =
  let contracts = flatMap (memberContract env.teDyn.dcModule grouped) members
  let signed = omFromNames (map fst contracts) omEmpty
  let inferred =
    omFromNames (filterList (m => not (omHasKey m signed)) members) omEmpty
  let edges =
    m => filterList (d => omHasKey d inferred) (optionOr [] (omLookup m deps))
  if isEmptyL contracts then
    (env, [BindingGroup { bgMembers = members, bgAwaited = False }])
  else
    (
      extendBindings env contracts,
      map
        (group => BindingGroup {
          bgMembers = group,
          bgAwaited = anyList (m => omHasKey m inferred) group,
        })
        (tarjanSCCs
          members
          (omFromPairs (map (m => (m, edges m)) members) omEmpty)),
    )

-- The contract of a signed member that is a function where it stands.  A signature
-- does not say what forcing any other member performs, so a reference to one depends
-- on its body.
memberContract : ModuleCtx ->
  OrdMap (List (List Pat, Expr)) ->
  String ->
  List (String, EnvBinding)
memberContract mctx grouped name =
  let isFunction =
    clause => isNonEmptyL (fst clause) || isSyntacticLambda (snd clause)
  match omLookup name mctx.mcCells.sigTyMapRef.value
    Some ty if allList isFunction (clausesOf name grouped) =>
      let binding = contractBinding mctx ty None
      [(name, bindingWithStandalone binding binding.ebValue)]
    _ => []

processSCC : TcEnv ->
  List (String, Ty) ->
  OrdMap (List (List Pat, Expr)) ->
  BindingGroup ->
  (TcEnv, List (String, Scheme), OrdMap (List (List Pat, Expr)))
processSCC outer sigs grouped0 (BindingGroup { bgMembers = members, bgAwaited }) =
  -- The group's own checks (generalization, defaulting, its signatures'
  -- coverage) are located at its members' clause bodies.
  let env = envAtIfSome (membersSpanLoc grouped0 members) outer
  -- Marking on the schedule (ARCH §E): a group is marked HERE, after every group it
  -- depends on has generalized, with the dict-name set as it stands.  The clauses
  -- were stamped with the module, so inference reads the marked clauses.
  let marking = env.teDyn.dcModule.mcCells.markingRef.value
  let grouped = match marking
    Some mm => markGroupClauses mm env members grouped0
    None => grouped0
  reportRefFaults
    env.teDyn.dcModule
    (groupRefFaults (globalStanding env.teDyn.dcModule) marking members grouped)
  enterLevel env.teDyn.dcModule ()
  beginEffectSummaryScope env.teDyn.dcModule ()
  let oblN0 = wMark env.teDyn.dcModule.mcCells.implObls
  let callN0 = wMark env.teDyn.dcModule.mcCells.obls
  let dictN0 = goalsMark env.teDyn.dcModule.mcGraph ()
  let placeholders = map (m => (m, freshVar env.teDyn.dcModule ())) members
  let scopedMembers =
    scopeMembers
      env.teDyn.dcModule
      (captureScope env.teDyn.dcModule ())
      grouped
      placeholders
  let (regs, sigTvMaps) = preunifySigsEx env.teDyn.dcModule scopedMembers
  let savedDeclared =
    holdDeclared
      env.teDyn.dcModule
      (map (member => member.smDeclared.value) scopedMembers)
  let env2 = extendBindings env (map scopedMemberBinding scopedMembers)
  let groupCtx = GroupCtx {
    gcPendingEscapes = Ref [],
    gcDeferredEscapes = Ref [],
    gcBodyRows = Ref [],
    gcDeclared = map (m => (m.smName, m.smDeclaredVars.value)) scopedMembers,
  }
  let groupEnv = { env2 | teDyn = { env2.teDyn | dcGroup = Some groupCtx } }
  -- #837: the schemeObligationsRef snapshot/restore window is RETIRED.  It existed
  -- because registerLocalScheme entries were NAME-KEYED and body-scoped: a prelude
  -- where-helper named `g` (core's `find`) leaked obligations onto an unrelated
  -- top-level `g` in a later body (a phantom `Num a =>` on types/numlit_bidir's
  -- signed fn).  Registration/lookup now key by (name, binding-id), so a top-level
  -- `g`'s use keys (g, its-id) and can never match a where-helper `g`'s (g, 0) entry.
  inferMembers groupEnv sigs grouped scopedMembers
  -- A field read still waiting for its receiver's type is resolved by the end
  -- of the declaration it is written in: a later declaration does not choose
  -- the record an earlier one reads.
  let windowGoals =
    _ =>
      wWindow env.teDyn.dcModule.mcCells.implObls oblN0
        ++ callUOblsWindow env.teDyn.dcModule callN0
  let sigIds = _ => sccProtectedSignatureIds sigTvMaps
  settleDeterminedReads
    env.teDyn
    sigIds
    (_ => groupUnownedIds bgAwaited (map snd placeholders) (sigIds ()))
    windowGoals
  settleFieldReads env.teDyn.dcModule True
  settleIndexDiscards env.teDyn.dcModule False
  each (member => checkRecursiveValue env.teDyn member.smOwned) scopedMembers
  resolvePendingJoins env.teDyn env.teDyn.dcModule.mcCells.currentLevel.value
  settlePatLitsDeclared
    env.teDyn
    (flatMap ((_, _, tvs) => map snd tvs) sigTvMaps)
  registerConstraintRegs env.teDyn.dcModule regs
  -- The group's goals are settled before its effects close: an instance fixes rows and
  -- authorities, which the close solves.
  exitLevel env.teDyn.dcModule ()
  -- PLAN.md #11 (locked §0.2): GROUP-LEVEL + per-binding Num defaulting.  Ground
  -- every ambiguous Num-only var to Int before this group generalizes.  A live var
  -- carried by a declared signature stays caller-determined across both passes;
  -- an argument-reachable var also stays polymorphic.  Body-only vars (`n = tag [1,2,3]`) still ground.  Scoped to
  -- THIS group's newly-added obligations (prepended at the front) so an earlier
  -- group's already-generalized var is never touched.
  let protectedSigIds = sccProtectedSignatureIds sigTvMaps
  let addedObls = wWindow env.teDyn.dcModule.mcCells.implObls oblN0
  let groupObls = addedObls ++ callUOblsWindow env.teDyn.dcModule callN0
  -- Determination holds rigid exactly the variables this group does not own: the
  -- declared ones, those the caller supplies by argument (`groupArgUnboundIds`), and
  -- every variable of an awaited member's type, which the signed members inferred
  -- after it can fix by calling it; no more is it a defaulting candidate
  -- (DICT-SEMANTICS §6.3 D3).  Any other result-position or body-local variable is
  -- the group's.
  let awaitedIds = awaitedVarIds bgAwaited (map snd placeholders)
  let unownedIds =
    groupUnownedIds bgAwaited (map snd placeholders) protectedSigIds
  improveByUniqueImpl env.teDyn protectedSigIds addedObls
  improveByUniqueImpl
    env.teDyn
    protectedSigIds
    (callUOblsWindow env.teDyn.dcModule callN0)
  determineGoals env.teDyn.dcModule unownedIds (map snd placeholders) groupObls
  -- #23: also ground an ambiguous Num var that reaches this group ONLY through a
  -- constrained-callee instantiation (its Num obligation lives on the call/dict deltas,
  -- not the impl obligation channel).  See numCallObls/numDictObls.  The synthetic entries
  -- feed ONLY the Num-defaulting search; addedObls alone still drives the
  -- ambiguous-constraint/scheme-obligation registration below.
  let defaultObls = addedObls ++ calleeNumObls env.teDyn.dcModule callN0 dictN0
  let sccGuard = NumGuard {
    ngGoals = groupObls,
    ngRigidIds = protectedSigIds,
    ngOuterBelow = None,
  }
  let withheld = finalizeNumBoundary
    env.teDyn
    NumBoundary {
      nbDisposition =
        NumBoundaryOwnedScc (env.teDyn.dcModule.mcCells.currentLevel.value + 1),
      nbMembers = map snd placeholders,
      nbSurvivingIds =
        tiedSurvivors
          env.teDyn.dcModule.mcGraph
          (map snd placeholders)
          sccGuard
          (omFromNames awaitedIds protectedSigIds),
      nbDefaultObls = defaultObls,
      nbAmbiguityObls = addedObls,
      nbGuard = sccGuard,
    }  -- RETPOS soundness
  -- Defaulting is a substitution like any other, so the goals it changed are
  -- improved and determined once more.
  improveByUniqueImpl env.teDyn protectedSigIds groupObls
  determineGoals env.teDyn.dcModule unownedIds (map snd placeholders) groupObls
  enterLevel env.teDyn.dcModule ()
  let retained =
    fold (acc member => memberEffectRoots member acc) Map.empty scopedMembers
  let groupRoles = { quantifiableAuthorities env2 grouped scopedMembers |
    rlRigidAfter = Some savedDeclared.dxAuths,
  }
  let isSigned = anyList (member => member.smSigned.value) scopedMembers
  let types = map snd placeholders
  let roles =
    goalRoles
      env.teDyn.dcModule
      (goalsReachingOut [])
      types
      (if isSigned then [] else types)
      (contextualMembers env2 grouped scopedMembers)
      groupRoles
  let residuals =
    finishEffectSummaryScopeKeeping
      env.teDyn.dcModule
      (Some groupCtx)
      roles
      retained
      (fold
        (acc member =>
          borrowedEffectCells env.teDyn.dcModule member.smOwned.bsValue acc)
        Map.empty
        scopedMembers)
  releaseDeclared env.teDyn.dcModule savedDeclared
  let rejected = checkSigsTooGeneral env.teDyn.dcModule sigTvMaps
  flushPendingEscapes env.teDyn.dcModule (Some groupCtx)
  exitLevel env.teDyn.dcModule ()
  -- What a goal determined can give an older binding a declared variable.
  checkSigsEscaped env2 grouped scopedMembers
  -- Signed members' contexts are what callers supply, so a body that needs more would
  -- run with a dictionary nobody passed.
  let standing = standingSignatures sigTvMaps
  let writtenContext = WrittenContext {
    wcBinder = DeclaredBySignature,
    wcVarMaps = standing,
    wcVars = sccProtectedSignatureIds standing,
    wcRigid = protectedSigIds,
    -- An unsigned member poses its goals over a signed one's variables outside
    -- that signature's scope, and it is the signature that must give them.
    wcGivens =
      flatMap
        (reg =>
          withKnownSupers
            env.teDyn.dcModule
            (declaredPredicateSlots reg.crIfaceMonos reg.crArgVecs))
        regs,
    wcReported = gateRefutesSigned env.teDyn.dcModule,
  }
  checkWrittenContext env.teDyn.dcModule writtenContext groupObls
  let marks = GoalMarks { gmGoals = dictN0, gmObls = oblN0, gmCalls = callN0 }
  let verdicts = memberVerdicts env2 marks grouped scopedMembers
  checkSigsFixedByExpansive env2 verdicts sigTvMaps
  let supplied =
    if isSigned then
      IdMap.empty
    else
      suppliedByContext env.teDyn.dcModule types groupObls
  let typeSchemes =
    sccSchemes env2 sigs (isLetrecGroup members) supplied residuals 0 verdicts
      |> publishContracts rejected scopedMembers
  -- A signed member's context is the one it declares.
  let schemes =
    if isSigned then
      map (quantifyWrittenContext env.teDyn.dcModule regs) typeSchemes
    else
      zipL
        (map fst typeSchemes)
        (quantifyGoalVars env.teDyn.dcModule marks (map snd typeSchemes))
  let scopedSchemes = alignScopedSchemes scopedMembers schemes
  checkSigsOverExpansive env2 verdicts
  -- From here on every instance-head matcher holds this group's declared variables
  -- rigid; the group's own generalization above reads them as free variables, so a
  -- goal `checkWrittenContext` rejected is not reported a second time.  The members'
  -- contexts are inferred with them declared: a goal on a signed member's variable
  -- that an unsigned one does not quantify is the signed member's.
  declareRigidVars env.teDyn.dcModule (omKeys protectedSigIds)
  -- #23 two-hop forward: also record constraints FORWARDED from a constrained
  -- callee (living on the call delta, never in addedObls) into schemeObligationsRef,
  -- so a caller of this group re-instantiates them and its own group can ground the
  -- shared ambiguous var.
  -- The CALL delta is passed RAW (it already carries each predicate's joint `List
  -- Mono`); registerSchemeObligations maps it with `inferredContext` so a multi-param
  -- predicate survives whole.  A constrained callee's DICT slot is forwarded
  -- through THIS same call delta — inferDictAtFound records it as a 1-ary PCallSlot
  -- obligation (recordCallObligations, beside pushDictApp), so no separate re-derivation off
  -- the dict delta exists; addedObls carries only the real impl-obligation delta.
  let callOblsDelta = callOblsWindow env.teDyn.dcModule callN0
  registerSchemeObligations
    env.teDyn.dcModule
    env.teDyn.dcModule.mcCells.schemeDefIdsRef.value
    regs
    sigTvMaps
    callOblsDelta
    addedObls
    schemes
  noteLiveMembers env.teDyn.dcModule (map snd placeholders)
  let callUObls = callUOblsWindow env.teDyn.dcModule callN0
  if isNonEmptyL addedObls
    || isNonEmptyL callUObls
    || isNonEmptyL groupObls then
    let liveIds = liveMemberIds env.teDyn.dcModule
    rejectUndeterminedVectors
      env.teDyn.dcModule
      unownedIds
      liveIds
      addedObls
      (callUObls
        ++ nestedRequireGoals env.teDyn.dcModule unownedIds liveIds groupObls)
  rejectWithheldAmbiguity env.teDyn.dcModule unownedIds withheld groupObls
  registerInferredConstraints
    env.teDyn.dcModule
    callOblsDelta
    addedObls
    scopedSchemes
  -- The group's own occurrences of the members it just promoted (see
  -- `markRecursiveOccurrences`); Flat marks nothing here.
  let groupCallsMark = goalsMark env.teDyn.dcModule.mcGraph ()
  let groupedOut = match marking
    Some mm =>
      markRecursiveOccurrences
        env.teDyn.dcModule
        mm
        placeholders
        scopedMembers
        grouped
    None => grouped
  -- The members' givens are registered by now, so each call is held to the context
  -- of the member that makes it.
  let groupCalls =
    flatMap
      (groupCallGoals env.teDyn.dcModule (name => membersSpanLoc grouped [
        name,
      ]))
      (goalsSince env.teDyn.dcModule.mcGraph groupCallsMark)
  checkWrittenContext
    env.teDyn.dcModule
    { writtenContext | wcGivens = [] }
    groupCalls
  rejectUnsuppliedCalls env.teDyn.dcModule protectedSigIds groupCalls
  match marking
    Some _ =>
      recordTopGrants
        env.teDyn.dcModule.mcGraph
        env.teDyn.dcModule.mcCells.currentModuleRef.value
        schemes
        groupedOut
    None => ()
  (extendTermBindings outer schemes, schemes, groupedOut)

-- The variables of an awaited group's member types [monos], by id.
awaitedVarIds : Bool -> List Mono -> List String
awaitedVarIds awaited monos =
  if awaited then map intToString (flatMap monoUnboundIds monos) else []

-- The variables a group whose members have types [monos] does not own, [sigIds] its
-- declared ones (DICT-SEMANTICS §3, "Determination").
groupUnownedIds : Bool -> List Mono -> OrdMap Unit -> OrdMap Unit
groupUnownedIds awaited monos sigIds =
  omFromNames
    (map intToString (groupArgUnboundIds monos) ++ awaitedVarIds awaited monos)
    sigIds

scopedMemberBinding : ScopedMember -> (String, EnvBinding)
scopedMemberBinding member =
  let binding =
    optionOrElse
      (_ =>
        ordinaryEnvBinding
          (Forall
            []
            []
            []
            []
            (memberForce member)
            member.smOwned.bsRecursiveValue))
      member.smRecursive.value
  (
    member.smName,
    bindingWithStandalone binding binding.ebValue,
  )

scopeMembers : ModuleCtx ->
  ScopeId ->
  OrdMap (List (List Pat, Expr)) ->
  List (String, Mono) ->
  List ScopedMember
scopeMembers mctx parent grouped members0 = go members0
  where
    go [] = []
    go ((name, mono) :: rest) =
      let sid = childScope mctx parent (BindingOwner name)
      -- This is the evaluator's topGroupValue distinction: a singleton nullary
      -- clause is a thunk, including a thunk whose result happens to be a function.
      let clauses = clausesOf name grouped
      let arity = match clauses
        (pats, _) :: _ => listLen pats
        [] => 0
      let owned =
        newBindingSummary arity (freshVar mctx) (freshEffectSummary mctx)
      let force = match clauses
        [([], _)] => Some owned.bsForce
        _ => None
      ScopedMember {
          smName = name,
          smMono = mono,
          smOwned = owned,
          smDeclared =
            Ref DeclaredIndices { dxRows = Map.empty, dxAuths = Map.empty },
          smDeclaredVars = Ref [],
          smSigned = Ref False,
          smRecursive = Ref None,
          smForce = force,
          smForceBound = Ref None,
          smScope = sid,
        }
        :: go rest

-- The scheme of a signed member, whose context is the one its signature writes.
quantifyWrittenContext : ModuleCtx ->
  List ConstraintReg ->
  (String, Scheme) ->
  (String, Scheme)
quantifyWrittenContext mctx regs (name, scheme) =
  match find (reg => reg.crName == name) regs
    Some reg =>
      (name, quantifyStatedContext mctx (flatMap identity reg.crArgVecs) scheme)
    None => (name, scheme)

alignScopedSchemes : List ScopedMember ->
  List (String, Scheme) ->
  List ScopedScheme
alignScopedSchemes [] [] = []
alignScopedSchemes (member :: members) ((name, scheme) :: schemes)
  | member.smName == name =
    ScopedScheme {
        ssName = name,
        ssScheme = scheme,
        ssScope = member.smScope,
      }
      :: alignScopedSchemes members schemes
  | otherwise = panic "scope/member scheme alignment mismatch"
alignScopedSchemes _ _ = panic "scope/member scheme arity mismatch"

-- A top-level value's clauses are evaluated when it is forced.
forcedEnv : ScopedMember -> TcEnv -> TcEnv
forcedEnv member env = match member.smForce
  None => env
  Some _ => withoutCaller env

-- The context of a body no function encloses: a top-level value's, a test's or
-- a property's.  Nothing chooses a tail left open in it.
withoutCaller : TcEnv -> TcEnv
withoutCaller env =
  let dyn = env.teDyn
  { env | teDyn = { dyn | dcForcing = True } }

-- Pass B: infer each member's clauses, unifying with its placeholder.
-- Phase 73 (bidirectional, signature-driven parameter typing): a member WITH a
-- signature peels its declared arrow types onto the clause parameter patterns
-- BEFORE inferring the body, so the body sees concrete parameter types (a
-- receiver-directed field access `f p = p.x` or a `String`-indexed `s.[0]`
-- resolves from the signature alone).  [peel] is Some(placeholder) for a signed
-- member, None otherwise; the placeholder already holds the sig instantiation
-- (preunifySigsEx unified it), and its shared tyvars accumulate unifications
-- across clauses exactly as the oracle's sig_t does.  Purely additive: the
-- per-clause `unify v arrow` below imposes the same equalities anyway.
inferMembers : TcEnv ->
  List (String, Ty) ->
  OrdMap (List (List Pat, Expr)) ->
  List ScopedMember ->
  Unit
inferMembers outer sigs grouped xs0 = go xs0
  where
    go [] = ()
    go (member :: rest) =
      let m = member.smName
      -- A member's own checks (its signature against its value, its forcing
      -- bound, its effect escape) are located at its clauses' bodies.
      let env = envAtIfSome (membersSpanLoc grouped [m]) outer
      let v = member.smMono
      openScope env.teDyn.dcModule member.smScope
      env.teDyn.dcModule.mcCells.currentFn := m
      let peel = memberPeelSource env.teDyn.dcModule sigs m v
      let effs =
        inferMemberClauses
          (forcedEnv member env)
          peel
          member.smOwned
          (clausesOf m grouped)
      -- The signature is checked against the value the clauses return.
      if member.smSigned.value then
        unifyInto
          (dynAtIfSome
            (joinLocs (clauseSpans valueSpanLoc grouped [m]))
            (dynJudging env.teDyn))
          True
          member.smMono
          member.smOwned.bsValue
      match member.smForceBound.value
        Some bound =>
          fold
            (_ cl => recordForcedBound env.teDyn.dcModule (snd cl) bound)
            ()
            (clausesOf m grouped)
          rowInto
            (dynJudging env.teDyn)
            True
            (effrowNorm bound)
            (effrowNorm (optionOr pureRow member.smForce))
        None => match member.smForce
          Some force =>
            fold
              (_ cl => recordForcedFileBound env.teDyn.dcModule (snd cl) force)
              ()
              (clausesOf m grouped)
          None => ()
      env.teDyn.dcModule.mcCells.currentFn := ""
      closeScope env.teDyn.dcModule ()
      -- A value signature constrains the returned value, not the cost of forcing
      -- its initializer. That cost travels on the binding and is checked at uses.
      match member.smForce
        None =>
          checkEffectEscape
            env.teDyn
            member.smOwned.bsArity
            m
            effs
            member.smOwned.bsBody
        Some _ => ()
      go rest

-- The span of the named members' clause bodies (`exprSpanLoc`), joined.
membersSpanLoc : OrdMap (List (List Pat, Expr)) -> List String -> Option Loc
membersSpanLoc grouped names = joinLocs (clauseSpans exprSpanLoc grouped names)

-- [span] of each clause body of the named members.
clauseSpans : (Expr -> Option Loc) ->
  OrdMap (List (List Pat, Expr)) ->
  List String ->
  List Loc
clauseSpans span grouped names =
  flatMap
    (m =>
      flatMap
        (cl => option [] (l => [l]) (span (snd cl)))
        (clausesOf m grouped))
    names

-- the peel source for a member: Some placeholder if it has a signature (peel the
-- declared arrow domains onto the clause params), None otherwise
memberPeelSource : ModuleCtx ->
  List (String, Ty) ->
  String ->
  Mono ->
  Option Mono
memberPeelSource mctx _sigs m v =
  map (_ => v) (omLookup m mctx.mcCells.sigNameSetRef.value)

-- typecheck one program with seeded value schemes, as the prelude's core pass.
-- Prior modules' public data comes from the persistent data universe (and the
-- fold's oracle accumulator), so imported constructors AND named-field-variant
-- record info (e.g. ast's DInterface) resolve.  The program's own impls are its impl
-- universe, as the tree arm's core pass (`elabModuleStamp`) has them: an impl
-- body's occurrence then routes through the impl's `requires` given on both arms.
-- Returns the module's own value schemes.  [prev] is the record current before the
-- pass, whose oracle and warnings the unseeded pass carries.
export
checkModuleFull : ModuleCtx ->
  List (String, Scheme) ->
  List Decl ->
  (ModuleBindings, List Decl, ModuleCtx)
checkModuleFull prev seedVars prog =
  elabModuleStamp prev preludeModuleId seedVars [] prog

-- E5: like checkModuleFull but takes [priorIfaces], the interfaces of core and of every
-- earlier module, newest first.  It also infers THIS module's parametric impl
-- bodies, so their
-- ARG-position ELEMENT dispatch (`eq`/`compare`/… on the impl head tyvar) reaches
-- inferMethodAt and lands in pendingArgStamps, which elabModuleStamp's
-- resolveArgStamps then stamps RDict (via the requires dict registered by
-- registerImplRequires).  The stage-K ClassEnv gives body inference the interface
-- declarations.
-- [gctx] and [runSeed] are the drive's graph record and the module's check-run seed,
-- passed to its mint (see `checkBodyImpl`), and the module's record is returned beside
-- its bindings.  [initOf] makes the module's initialisation step from its check
-- (`initStepOf`), which its stamping context carries to the drain.
checkModuleFullImpl : GraphCtx ->
  CheckRunSeed ->
  String ->
  ModuleSeed ->
  List Decl ->
  List Decl ->
  (ModuleBindings -> List Decl -> ModuleCtx -> Option InitStep) ->
  (ModuleBindings, List Decl, ModuleCtx)
checkModuleFullImpl gctx runSeed mid seedVars priorIfaces prog initOf =
  let (schemes, marked, mctx) =
    checkBodyImpl gctx runSeed seedVars mid (Some priorIfaces) prog
  -- #2705 (M2 phase 2): solving is not optional.  Every module a Module-arm driver
  -- checks — `check`, `run`, `build`, the LSP alike — cuts its stamping context
  -- here, for the one graph-end drain
  -- (`drainStampQueue`, DICT §6.2 T4).  A driver that queues and never drains
  -- leaves the queue for the next driver entry, so every Module-arm driver ends
  -- with a drain (`driveGraphK`'s, or `checkGraphFinish` on a memo path).
  enqueueStampCtx mctx mid (initOf schemes marked mctx)
  (schemes, marked, mctx)

-- Impl-completeness is not part of this fold: it reads stage K's `CE`, whose rows carry
-- their declaring module's ordinal, and `declEnvVisibleAt cur o` (`o <= cur`) admits the
-- reader's OWN row.  The ordering guarantee of this fold, which `checkBodyImpl`'s Module
-- arm calls BEFORE the shadow reads so that this module's own decls are visible at the
-- read, is therefore not what impl-completeness depends on.  Do not add a completeness
-- accumulator to restore an ordering property that lives on the ordinal predicate.
appendUniverseAccums : GraphCtx -> List Decl -> Unit
appendUniverseAccums gctx prog =
  -- #154 PR-B: grow the dispatch-index accumulator by THIS module's interface indices.
  -- APPEND (universe first) so the accumulated list stays in core-first order.
  -- (CONTRACT): `dispatchIdxScoped` is identity-keyed only, so a prior-module entry this
  -- module never names cannot be queried by spelling at all.
  gctx.crossRun.universeMethodDispatchIdxByIdRef :=
    gctx.crossRun.universeMethodDispatchIdxByIdRef.value
      ++ argDispatchIndicesById prog
  -- No impl universe is grown here: the Module arm's `obUniv` is a view of the module's
  -- scoped `IE` (`ieUniverse`), so this function does not answer "what impls exist"
  -- at all; every line here is an interface/method accumulator.  Do not add an
  -- impl accumulator — `IE` is the one answer, and a second one is design law L1's
  -- divergence.
  ()

-- Takes this module's whole decl list, not a pre-filtered one.  The polarity
-- fixpoint runs over all of it (#2112), and filtering at the CALL SITE is what once let
-- the opaque-kind half go missing.
--
-- `fieldOwnersRef` arrives holding the K seed PLUS everything this module registered
-- during inference, and `registerAllDataScoped … pubDecls` below registers this module's
-- PUBLIC records a SECOND time.  `addFieldOwners` conses without dedupe, so every own
-- public record is DOUBLE-listed in `fieldOwnersRef` from that line until the next
-- `freshModuleCtx`.  Unobservable today only because nothing reads the multimap in between
-- (the two population walkers read `env2` and `recordPopRef`).  A doubled owner key is
-- the shape `declEnvSeedChain`'s own-row note exists to prevent.  `fieldOwnerNames`
-- `sortUniqS`es on read, so the doubling does not move an answer; a new reader of
-- `fieldOwnersRef` after this point must de-duplicate first or restore a reset.
-- (`dataParamKindsRef` gets the same
-- doubling; it is inert there because `lookupTab` is first-match over identity-bearing
-- keys whose two copies are equal.)
appendDataUniverse : ModuleCtx -> String -> List Decl -> Unit
appendDataUniverse mctx mid prog0 =
  let pubDecls = publicDataDecls prog0
  -- The alias half of the reload is a stage-K projection, the aliases of the modules
  -- before this one: the registration below is what puts this module's own aliases,
  -- public and private, in front.
  loadDataUniverse mctx mid
  -- #2112: the polarity fixpoint sees the WHOLE module (`prog0`), the universe
  -- receives only the public keys — see `registerAllDataScoped`.
  let env2 =
    registerAllDataScoped
      (withCtors mctx mctx.mcGraph.crossRun.universeCtorPop.value)
      (publicDataScopeDecls prog0)
      prog0
  -- Both walkers read the payloads this registration just made back out of `env2` and
  -- `recordPopRef`, so each population row holds the very object its floor holds.
  mctx.mcGraph.crossRun.universeCtorPop :=
    insertCtorPop env2 pubDecls mctx.mcGraph.crossRun.universeCtorPop.value
  mctx.mcGraph.crossRun.universeRecordPop :=
    insertRecordPop mctx pubDecls mctx.mcGraph.crossRun.universeRecordPop.value
  mctx.mcCells.ownPopsRef :=
    (insertCtorPop env2 pubDecls spEmpty, insertRecordPop mctx pubDecls spEmpty)

-- What `appendDataUniverse` registers to elaborate a module's public data: the
-- public declarations plus every alias the module declares, private ones
-- included.  A public field may name a private alias, and the scheme it
-- elaborates to here is the one every importer reads back, so it expands under
-- the declaring module's aliases.  The private aliases reach only the working
-- alias table, which the next module's arm reloads; the populations take
-- `pubDecls` alone.
publicDataScopeDecls : List Decl -> List Decl
publicDataScopeDecls prog0 =
  filterList (d => publicDataDecl d || isAliasDecl d) prog0

-- Candidate spellings come from the same three binding sources the environment sees:
-- nameable bare methods (including the implicit core row), selective-import local
-- names, and module-alias-qualified names.  `lookupBinding` below remains the final
-- no-new-name gate, while this bounded list avoids walking every ordinary seed binding.
importedMethodBindingNames : GraphCtx ->
  String ->
  List Decl ->
  List (String, String) ->
  List String
importedMethodBindingNames gctx mid prog aliases =
  flatMap snd (nameableIfaceRows gctx mid prog)
    ++ importedMemberBindingNames prog
    ++ map fst aliases

-- ── import aliasing: re-key the dict-arity / dict-iface tables ───────────────────
-- Both tables (funConstraintsRef, funConstraintIfacesRef) are keyed by the name a CALL
-- SITE writes.  An alias makes that name differ from the definition's, so without this
-- an aliased constrained callee gets zero dict routes and under-applies.  Generic over
-- the payload so the arity table (List Int) and the iface table (List String) share it.
--
-- [qual] is the (definerMid, name)-keyed table, which is what makes this exact: an
-- entry is copied only when its DEFINER is the very module the alias names.
-- #1114 (#845): THIS module's imported bindings' SCHEME CONTEXTS, keyed by the local
-- spelling the importer writes.  Structurally the sibling of `aliasConstraintEntries`
-- below — same `DUse` walk, same "copy an entry only when its DEFINER is the very module
-- this import names" precision, and the payload is likewise taken from the
-- `(definerMid, name)`-keyed qual table.
--
-- TWO deliberate differences from `aliasConstraintEntries`, both because that function
-- serves the DICT-ARITY tables on the emit path and this one serves the CHECK-time
-- obligation channel:
--   * it has a `UseWild` arm.  `aliasConstraintEntries` needs none — on the emit path a
--     wildcard-imported name keeps its own spelling and `funPredicateSlotsRef` is re-seeded
--     from the bare `crossModuleFunPredicateSlotsRef` accumulator, which already covers it.
--     The check path has no such bare re-seed (that ref is the emit path's), so without
--     this arm `import m.*` would be the one spelling that still dropped the obligation.
--   * it emits the UNALIASED member of a `UseGroup` too (`useMemberLocal`, not
--     `useMemberAlias`), because plain `import m.{f}` is the common spelling and is
--     exactly what #845 pins.
--
-- Kept SEPARATE from `aliasConstraintEntries` rather than generalizing it. Adding a
-- `UseWild` arm there would change what `funPredicateSlotsRef` holds on the emit path, i.e.
-- dict-passing arity — a different judgment, with a different blast radius, reached from
-- here only by the coincidence that both read the same qual-table shape.
--
-- The rows follow `explicitOverWild`, as the seed's schemes do: a name an explicit
-- import binds takes its context from that import, and has none here when that
-- import's binding is unconstrained, whatever a wildcard's same-named export carries.
importedSchemeOblEntries : List Decl ->
  QualTable (List VecObl) ->
  List (String, List VecObl)
importedSchemeOblEntries prog qual =
  flatMap
    ((n, context) => match context
      Some obs => [(n, obs)]
      None => [])
    (explicitOverWild fst (_ => True) (importedContextRows qual) prog)

-- One import's rows: each name it lists, then a row with a context for each
-- constrained binding it supplies.
importedContextRows : QualTable (List VecObl) ->
  Decl ->
  List (String, Option (List VecObl))
importedContextRows qual (DAttrib _ d) = importedContextRows qual d
importedContextRows qual (DUse _ path _) =
  map (b => (snd b, None)) (optionOr [] (importedBindings path))
    ++ map
      ((n, obs) => (n, Some obs))
      (schemeOblEntriesFor (useModId path) path qual)
importedContextRows _ _ = []

-- A module's own schemes, each with its context, taken when the module closes:
-- [mctx] still holds that module's tables, and the next module's check
-- mints its own record.
export
publishOwn : ModuleCtx -> ModuleBindings -> List (String, PubScheme)
publishOwn mctx bindings =
  publishBindings (ownContext mctx) bindings.mbMethodContexts bindings.mbSchemes

-- The prelude's schemes, each with its context in [contexts].
export
publishCore : OrdMap (List VecObl) -> ModuleBindings -> List (String, PubScheme)
publishCore contexts bindings =
  publishBindings
    (name => optionOr [] (omLookup name contexts))
    bindings.mbMethodContexts
    bindings.mbSchemes

-- The same with their variables closed; [Some] holds them from an earlier check.
export
publishedCore : Option (List (String, PubScheme)) ->
  OrdMap (List VecObl) ->
  ModuleBindings ->
  List (String, PubScheme)
publishedCore (Some rows) _ _ = rows
publishedCore None contexts bindings =
  freezeRows (publishCore contexts bindings)

-- The context the module last checked recorded for its binding [n].
ownContext : ModuleCtx -> String -> List VecObl
ownContext mctx n =
  -- #837: key the obligation lookup by (name, binding-id), exactly as the check-path
  -- reader does — recovering the id from schemeDefIdsRef (top-level binders of the
  -- module last checked).  With the leak-guard windows retired this is what stops a
  -- where-helper `g`'s obligation rendering on an unrelated top-level `g`; a binder
  -- absent from schemeDefIdsRef (id 0) falls to the bare-name scan (today's path).
  let id = optionOr 0 (omLookup n mctx.mcCells.schemeDefIdsRef.value)
  optionOr [] (lookupSchemeObls n id mctx.mcCells.schemeObligationsRef.value)

-- The last module of [modules], checked in [mctx]: its locals, its import seed and
-- the names it can write, frozen with their contexts.  [coreContexts] is
-- `graphPreamble`'s snapshot of the prelude's.
export
captureEntryTables : ModuleCtx ->
  OrdMap (List VecObl) ->
  List (String, List Decl) ->
  EntryTables
captureEntryTables mctx coreContexts modules = match last modules
  None => noEntryTables
  Some (mid, _) => EntryTables {
    etModule = mid,
    etLocals =
      map
        ((n, p, loc) => (n, freezePub p.psScheme p.psContext, loc))
        mctx.mcCells.localSchemesOut.value,
    etSeed = freezeRows (seedRows mctx mid coreContexts),
    etImported = mctx.mcCells.seedOut.value.msImportedNames,
    etTypeScope = typeScopeIn mctx.mcGraph mid,
    etNames = scopeNamesOf mctx mid,
    etRejected = not (isEmpty mctx.mcGraph.graphRejected),
  }

-- The names module [mid], checked last in [mctx], can write, read on demand: the answer
-- holds its scope and its constructors, and nothing else of the drive.
scopeNamesOf : ModuleCtx -> String -> Unit -> ScopeNames
scopeNamesOf mctx mid = match mctx.mcGraph.markSetsRef.value
  None => noEntryTables.etNames
  Some marks =>
    let ctors = mctx.mcCells.ctorsOut.value
    let meaning = marks.msNamespace mid
    let spellings = marks.msSpellings mid
    let named ns = filterList (n => isSome (meaning ns n)) (spellings ns)
    let schemeOf n = match meaning NsCtor n
      Some (Global (i@(Ident NsCtor _ declared))) =>
        map (s => (n, freezePub s [])) (spLookup (Some i) declared ctors)
      _ => None
    () => ScopeNames {
      snCtors = filterMap schemeOf (spellings NsCtor),
      snTypes = named NsType,
      snIfaces = named NsIface,
      snLabels = named NsEffect,
    }

-- The import seed of the module last checked in [mctx], one row a name: the binding
-- the name denotes, an import's over the prelude's, and none for a name two
-- declarations supply (`moduleSeedFor` files a bare one under no declaration, and the
-- scope of [mid] calls a dotted one ambiguous).  Each carries the context its
-- declaring module gave it; [coreContexts] is the prelude's, by name.
seedRows : ModuleCtx ->
  String ->
  OrdMap (List VecObl) ->
  List (String, PubScheme)
seedRows mctx mid coreContexts =
  let seed = mctx.mcCells.seedOut.value
  let suppliers = optionOr omEmpty seed.msSuppliers
  let aliasKey = match mctx.mcGraph.markSetsRef.value
    Some marks => marks.msAliasKey mid
    None => _ => AliasKeyUnknown
  let contested n =
    omLookup n suppliers == Some (Some "")
      || (match aliasKey n
        AliasKeyAmbiguous _ _ => True
        _ => False)
  map
    ((n, scheme) => (
      n,
      PubScheme {
        psScheme = scheme,
        psContext = seedContext mctx seed coreContexts n,
      },
    ))
    (filterList
      ((n, _) => not (contested n))
      (reverseL (dedupBy fst (reverseL seed.msSchemes))))

-- A name an import binds takes the context that import supplies, and none when it
-- supplies none, unless what it denotes is a prelude function (a rename, or a hub's
-- re-export).
seedContext : ModuleCtx ->
  ModuleSeed ->
  OrdMap (List VecObl) ->
  String ->
  List VecObl
seedContext mctx seed coreContexts n = match qualConstraintKey mctx n
  Some (definer, origin) if definer == preludeModuleId =>
    contextIn coreContexts origin
  _ =>
    if omHasKey n seed.msImportedNames then
      contextIn mctx.mcCells.importedSchemeOblsRef.value n
    else
      contextIn coreContexts n

contextIn : OrdMap (List VecObl) -> String -> List VecObl
contextIn contexts n = optionOr [] (omLookup n contexts)

-- build THIS module's import-scoped seed: walk its DUse decls, and for each one
-- pick the imported names out of the named dependency's public schemes (held in
-- depEnv, keyed by the dotted module id that useModId yields == the loader's
-- mid).  `core` DUse decls are skipped — core is always seeded via baseSeed.
-- ── #1675: reject an import that admits a name with more than one denotation ──────
-- The hub `export import lib.pa.{g}` + `export import lib.pb.{g}` exports ONE spelling
-- `g` standing for TWO definitions.  Downstream, `resolveMemberRows`' `lookupAssoc`
-- took the first of them and every verb exited 0, so which function ran was decided by
-- the order of two `export import` lines — a semantically null edit moving the printed
-- value from `2` to `10`.  This is the reject.
--
-- The mechanism is the exact-key arm, not the `__<name>` suffix fallback, and the
-- distinction decides where the check can live.  #1675's body cites the suffix `filter`
-- ("cited, not instrumented", per its own pin's claim) — but `types/private_mangle`
-- runs ONLY in the emit drivers, so on `check`/`run` the hub's rows are keyed by the
-- BARE name, `lookupAssoc origin` HITS, and the fallback is never reached.  A guard
-- written on "the filter returned more than one candidate" is green on the whole repro.
-- The ambiguity is a property of the DEPENDENCY'S EXPORT TABLE, which is where
-- `deAmbigValues` records it, on both paths at once.
--
-- Reported at the IMPORT DECL (that is where the location points, and where the fix
-- belongs), but keyed on an OCCURRENCE: a name is rejected only if this module actually
-- WRITES it, in the spelling the form binds it under — bare for `import m.*` and for a
-- selective `{g}`, alias-qualified (`A.g`) for `import m as A`.  A hub may re-export a
-- hundred names under two denotations; an importer that never mentions any of them has
-- no ambiguity to resolve and must not be rejected.  This is the USE-SITE model taken
-- literally (#1070's reject-at-declaration stays superseded; the hub itself is still
-- legal).  It also keeps the verdict from depending on which definer came first: the
-- moment the name IS written, the import is rejected rather than silently resolved.
--
-- The reject is at USE, not at ADMISSION: `import lib.hub.*` / `import lib.hub as H`
-- stay legal when the importer never mentions the colliding name, as the selective form
-- does.  An alias-qualified method follows the same rule (`reportAmbiguousAliasUse`,
-- SHADOW-SEMANTICS L10(b)).
--
-- The chain is not weakened by narrowing to an occurrence.  `reexportDefiners` takes
-- a wildcard `export import`'s rows WHOLESALE, so a module that re-exports an ambiguous
-- hub without mentioning the name carries the ambiguity into its OWN export table, and
-- the first module downstream that does write the name is rejected there.  Nothing is
-- laundered clean by passing through a silent hop.
--
-- Called from `checkBodyImpl`, after its module mint, and not from `importSeed`.
-- `importSeed` is where the member resolution lives and was the first home for this, but
-- the seed is computed in `foldModules` BEFORE the module's worker runs, and
-- `checkBodyImpl` opens with `freshModuleCtx` — which clears `typeErrors`.  MEASURED on
-- that version: `run` exited 1 with the unlocated "detected during elaboration … see
-- issue #1812" fallback (the sticky flag survives the reset, the diagnostic does not)
-- and `check`/`check --json` were both still SILENT at exit 0 on the whole repro.  A
-- diagnostic pushed while a seed is being built cannot be reported.  Everything this
-- needs is on the module's own `DUse` decls plus the graph table, so nothing is lost by
-- moving it inside the window; `checkBodyImpl` is the ONE body all four drivers share
-- (`checkModuleFullImpl` and `elabModuleStamp` both route through it), which is what
-- keeps `check` and the run/build elaboration pass answering alike.
reportAmbiguousImports : ModuleCtx -> List Decl -> Unit
reportAmbiguousImports mctx prog0 =
  reportAmbiguousImportsIn mctx (moduleRefNameSet prog0) prog0

-- every name this module's own decl bodies REFERENCE, as a set.  A name a local binder
-- (parameter, `where`, `let`, lambda, arm, guard or `do` pattern) introduces is not a
-- reference: `declRefNames` walks with `freeEVars`, the same binder-aware collector
-- `groupRefs` uses, one level up at the decl layer: the top-level clause bodies plus
-- the impl/default/prop/test bodies, which is every place a user program can spell
-- an imported value.  Alias-qualified references arrive here already flattened into a
-- single dotted `EVar "A.g"` by desugar's `rewriteAliasQual` (via `qualifiedLocal`), so
-- the alias spelling is a plain string lookup and needs no separate walk.
--
-- The walk has no `EMethodRef` arm and does not need one: no production verb ever
-- constructs that node (it does carry `EMethodAt`/`EDictAt`, the shapes the elaborate
-- driver's dict pre-pass actually mints).  Independently of shape, the rows being filtered
-- come from `ambiguousExportRows` → `modulePubDefiners` → `pubTopFnNames`, i.e.
-- `declTopFnNames` ∩ exports — so an interface method name can never be in `amb` at all.
moduleRefNameSet : List Decl -> OrdMap Unit
moduleRefNameSet decls = namesToSet (flatMap declRefNames decls) omEmpty

-- ── import-scoped constructor overlay ─────────────────────────────────────────
-- The `data`/`newtype` decls (from the surrounding universe pool) whose
-- CONSTRUCTORS this module binds by name, read from its own DUse decls.  They carry
-- into the module's tables what the published populations lack: a type alias, a
-- `newtype`, and the private data a test sibling sees of its subject.
--
-- A `UseGroup` member contributes its owning decl when EITHER
--   (a) it carries the `(..)` flag and names the decl's TYPE (`import m.{T(..)}`); or
--   (b) it names one of the decl's constructors (`import m.{T, C}` — and, because a
--       record's sole variant carries the type's own name, `import m.{Cfg}` for a
--       `data Cfg = { … }`).
--
-- Rule (b) is a CONSTRUCTOR-name test, not a "not a type name" test, and the
-- difference is observable.  A member spelled like a TYPE contributes nothing only when
-- no decl of `mid` happens to have a constructor of that spelling; if one does, the
-- member matches by rule (b) and that SIBLING decl is overlaid.  Measured: pmod with
-- `data Wrap = T Int`, `import pmod.{T, pf}`, and a local `data Loc = T String` —
-- pinned as `test/llvm_fixtures_modules/ctor_scope_type_only_sibling_decl/`.
--
-- That contribution is harmless: its rows are the sibling's own.
--
-- The pool lookup is IDENTITY-scoped, not bare-name.  The pool is the WHOLE
-- universe, so a bare type name could answer with another module's declaration.
-- `declOwnedBy` compares the decl's own identity against
-- `OriginModule <this import's module id>`; `useModId` yields exactly the loader
-- mid that `stampDeclOrigins` stamped with.
--
-- PERF (issue #154) — the real bound, stated for the WORK and not just the RESULT.
-- The RESULT is bounded by import count x per-module public decl count: at most one
-- overlay decl per UseGroup member, and — since `wildOverlayDecls` — the wildcard-named
-- module's whole published row per `UseWild`.  It is still a per-module VIEW (the row is
-- the envelope's own memoized `demPubDecls`, not a copy), never a per-module rebuild of
-- the global universe.  A module importing no constructors AND no wildcard overlays
-- NOTHING and stays byte-identical.  A bare `import mod` (UseName) still contributes no
-- overlay: the bare form binds no ctors at all, so no ctor occurrence in the reader can
-- mean that module's declaration by that import.  A wildcard `import mod.*` does
-- contribute: every decl the module publishes is in scope by construction.
--
-- The WORK is bounded by members x hits, not members x pool: each member is looked up
-- in `deOverlayIdx`, the graph's name → declaring-decls index built once per drive
-- (`declEnvOverlayIndex`), and only the decls spelled like the member are folded
-- (see `findOverlayDecl`).  Scanning the pool per member made this the largest
-- O(modules x universe) term of a multi-module `check`.
--
-- The pool is not a materialised accumulator (which would carry no record of which module
-- contributed what, and no key beyond list position).  It is the whole-graph envelope
-- (`DeclEnvs.deModules`, stage K) read at the READER'S OWN ORDINAL through
-- `declEnvRowVisible`, i.e. through `declEnvVisibleTo`'s two conjuncts.  `cur` is
-- `declEnvsOrdOf mid` for the module being checked — a LOADER-derived identity, not a
-- spelling re-derived from import syntax, which is what makes it survive the emit path
-- (see the call site in `checkBodyImpl`).
--
-- The pool includes one row an accumulator over strictly earlier modules would not: the
-- READER'S OWN module.  `declEnvVisibleTo` admits it, privately, because `entryOrd == cur`
-- short-circuits the publicity conjunct.  That is the ruled predicate and it is
-- deliberately not special-cased away here.  Its reach is bounded: `ownedType`/`ownedCtor`
-- are scoped by `declOwnedBy mid` where `mid` comes from a `DUse` path, and no module
-- imports itself, so an own-module decl can only ever fill the `bareType` fallback — LAST
-- in a FIRST-wins walk, so it can only add a candidate where every earlier row supplied
-- none, never displace one.
-- The order of the result decides nothing: every table that reads it keys a
-- constructor by its declaration.
importedCtorTypeDecls : List Decl -> Int -> DeclEnvs -> List Decl
importedCtorTypeDecls unitDecls cur envs =
  flatMap (importOverlayDecls cur envs) unitDecls

-- One import's overlay rows.  A module alias import adds only the decls of the
-- aliased module the reader at ordinal `cur` sees beyond the `publicDataDecl`s the
-- populations already hold, which is what a test sibling sees of its subject's
-- private and newtype types.  For any other reader the visible row is the public
-- projection and an alias adds nothing.
importOverlayDecls : Int -> DeclEnvs -> Decl -> List Decl
importOverlayDecls cur envs x0 = go x0
  where
    go (DAttrib _ d) = go d
    go (DUse _ (p@(UseGroup _ ms)) _) =
      flatMap (memberOverlayDecl cur envs.deOverlayIdx (useModId p)) ms
    go (DUse _ (p@(UseWild _)) _) =
      wildOverlayDecls cur envs.deModules (useModId p)
    go (DUse _ (p@(UseAlias _ _)) _) =
      filterList
        (d => not (publicDataDecl d))
        (wildOverlayDecls cur envs.deModules (useModId p))
    go _ = []

-- A wildcard import's overlay: EVERY decl the named module publishes, as the reader at
-- ordinal `cur` may see it.  A wildcard names no member, so there is nothing to look up
-- by name — the whole published row IS the answer, and one row is all a module id can
-- have (`deOrdIndex` keys rows by `demId`), hence the stop at the first match.
--
-- `declEnvRowVisible`, NEVER `m.demDecls`.  The visible projection is what confines
-- this to `publicDataDecl`s — public `DData`/`DInterface`/`DImpl`/`DTypeAlias` — and
-- `DNewtype`'s ABSENCE from that predicate is deliberate (see `publicDataDecl`): reading
-- `demDecls` here would leak a wildcard-imported module's PRIVATE and NEWTYPE
-- constructors across the module boundary, draining #1311/#1305 in the loud→silent
-- direction, i.e. a severity INCREASE.  A wildcard-imported `newtype`'s ctors are
-- consequently NOT overlaid; that is the ruled behaviour, not an oversight.
--
-- The private branch of `declEnvRowVisible` (`entryOrd == cur`, the reader's own row) is
-- UNREACHABLE from here for the reason the pool note above already gives: `mid` comes
-- from a `DUse` path, and no module imports itself.
--
-- PERF: this returns the row's OWN memoized `demPubDecls` list — no filtered copy is
-- materialised, per `declEnvRowVisible`'s zero-allocation contract.  It does move the
-- RESULT bound: see the `the real bound` note above.
wildOverlayDecls : Int -> List DeclEnvModule -> String -> List Decl
wildOverlayDecls cur xs0 mid = go xs0
  where
    go [] = []
    go (m :: rest) = if m.demId == mid then declEnvRowVisible cur m else go rest

-- One member's overlay decl.  The bare-name fallback is kept for the `(..)` spelling
-- ALONE, so no overlay that fired on the bare name is lost where the identity cannot
-- match — a RE-EXPORTED type's decl names the ORIGINAL module, not the re-exporter
-- this import path names.  The (b) spellings are new, so they get no fallback: an
-- unscoped guess there would be the load-order coin flip this unit is removing.
-- (The fallback is collected in the same fold as the two identity-scoped
-- candidates; see `findOverlayDecl`.)
memberOverlayDecl : Int ->
  OrdMap (List OverlayHit) ->
  String ->
  UseMember ->
  List Decl
memberOverlayDecl cur idx mid (UseMember n ctors _ _) =
  match findOverlayDecl mid n ctors cur idx
    Some d => [d]
    None => []

-- The pool decl DECLARED BY `mid` that this member names.
--
-- TWO PASSES, not one first-match, and the order between them is the point.  A
-- module may declare BOTH a type `T` and, in an earlier decl, a constructor spelled
-- `T` (`data Wrap = T Int` above `data T = A | B`).  For `import m.{T(..)}` the member
-- means the TYPE — `(..)` is what makes it a type spelling — so the type-name match
-- must be tried over the WHOLE pool before any constructor-name match is considered.
--
-- A single first-match pass that accepted `variantNamed n vs || ctors && tn == n`
-- shipped and was wrong: `import m.{T(..)}` selected `Wrap` (whose ctor is `T`), so
-- `T`'s own `A`/`B` were never overlaid and a universe collision on `A` won instead —
-- `Type mismatch: T vs Other`.  `declOwnedBy` had removed the CROSS-module first-match
-- hazard; this WITHIN-module one is what `variantNamed` newly made reachable.  Pinned
-- by `test/llvm_fixtures_modules/ctor_scope_ctors_prefer_type_name/`.
--
-- The constructor pass is still the fallback for `(..)`, not dead: `import m.{C(..)}`
-- where `C` is a constructor and not a type name of `m` keeps its constructor meaning.
--
-- The three candidates are collected in one fold over the decls spelled `n`
-- (`deOverlayIdx`), in pool order, so first-wins per candidate is what a walk of the
-- whole pool would find: every other decl names neither a type nor a constructor `n`
-- and leaves the accumulator unchanged.
findOverlayDecl : String ->
  String ->
  Bool ->
  Int ->
  OrdMap (List OverlayHit) ->
  Option Decl
findOverlayDecl mid n ctors cur idx =
  match (overlayHits
    mid
    n
    ctors
    cur
    (None, None, None)
    (optionOr [] (omLookup n idx)))
    (ownedType, ownedCtor, bareType) =>
      if ctors then
        orElseOpt (orElseOpt ownedType ownedCtor) bareType
      else
        ownedCtor

-- The three first-wins candidates, in the precedence order `findOverlayDecl`
-- applies:
--
--   ownedType — first decl DECLARED BY `mid` whose TYPE name is `n`   (the `(..)` rule)
--   ownedCtor — first decl DECLARED BY `mid` with a CONSTRUCTOR named `n`  (rule (b))
--   bareType  — first decl of ANY owner whose TYPE name is `n`  (the `(..)` fallback,
--               a by-name lookup: a RE-EXPORTED type's decl names the
--               ORIGINAL module, so no identity-scoped pass can ever match it)
--
-- Each is recorded independently, so a decl can fill two of them at once (a
-- record's sole variant carries the type's own name).  The fold stops once the
-- candidate `findOverlayDecl` reads is filled: `ownedType` with `(..)`, `ownedCtor`
-- without.  A hit counts only where `declEnvRowVisible` would show its decl to the
-- reader at `cur`.
overlayHits : String ->
  String ->
  Bool ->
  Int ->
  (Option Decl, Option Decl, Option Decl) ->
  List OverlayHit ->
  (Option Decl, Option Decl, Option Decl)
overlayHits mid n ctors cur acc0 hits0 = go acc0 hits0
  where
    go acc [] = acc
    go acc (h :: rest) =
      let acc2 =
        if overlayHitVisible cur h then
          overlayScanOne mid n acc h.ohDecl
        else
          acc
      if overlayDecided ctors acc2 then acc2 else go acc2 rest

-- `declEnvRowVisible`'s choice of projection, for one decl of the row: the whole row
-- to the row's own module and its test sibling, the public projection to a later
-- module, nothing to an earlier one.
overlayHitVisible : Int -> OverlayHit -> Bool
overlayHitVisible cur h =
  let m = h.ohRow
  declEnvVisibleTo cur m.demOrd False
    || declEnvSiblingSees cur m
    || declEnvVisibleTo cur m.demOrd True && h.ohPublic

overlayDecided : Bool -> (Option Decl, Option Decl, Option Decl) -> Bool
overlayDecided ctors (ownedType, ownedCtor, _) =
  if ctors then isSome ownedType else isSome ownedCtor

overlayScanOne : String ->
  String ->
  (Option Decl, Option Decl, Option Decl) ->
  Decl ->
  (Option Decl, Option Decl, Option Decl)
overlayScanOne mid n acc decl0 = go decl0
  where
    go (DAttrib _ d) = go d
    go (d@(DData { dataName = tn, dataOrigin = o })) =
      overlayNote mid n tn o d acc
    go (d@(DNewtype { newtypeName = tn, newtypeOrigin = o })) =
      overlayNote mid n tn o d acc
    go _ = acc

-- Name tests first, identity second.  `tn == n` / `declCtorNamed` compare fields
-- already in hand; `declOwnedBy` mints an identity on both sides, so it runs only for
-- a decl that names `n`.  The index hands this only such decls, but a decl listed
-- under its constructor name still fails `tn == n`, and the order keeps the mint
-- off that path.
overlayNote : String ->
  String ->
  String ->
  TyConOrigin ->
  Decl ->
  (Option Decl, Option Decl, Option Decl) ->
  (Option Decl, Option Decl, Option Decl)
overlayNote mid n tn o d acc = match acc
  (ownedType, ownedCtor, bareType) =>
    let hitType = tn == n
    let hitCtor = declCtorNamed n d
    if hitType || hitCtor then
      let owned = declOwnedBy mid tn o
      (
        if hitType && owned then orElseOpt ownedType (Some d) else ownedType,
        if hitCtor && owned then orElseOpt ownedCtor (Some d) else ownedCtor,
        if hitType then orElseOpt bareType (Some d) else bareType,
      )
    else
      acc

-- Does this decl's DECLARATION identity name module `mid`?  Both sides go through
-- `mkIdent`, so an ABSENT identity matches NOTHING — not even another absence.  That
-- polarity is deliberate: this answers a LOOKUP, where a
-- miss is recoverable (the universe fallback stands, i.e. today's behaviour) and a
-- false hit would silently overlay the wrong module's constructors.  It is why `mid`
-- being `""` (the I6.3 "origin not recorded" sentinel, which `identOriginOf` refuses)
-- cannot pair with an `OriginUnresolved` decl.
declOwnedBy : String -> String -> TyConOrigin -> Bool
declOwnedBy mid tyName o = match mkIdent NsType (OriginModule mid) tyName
  Some want => mkIdent NsType o tyName == Some want
  None => False

-- ── the local-spelling → DEFINER map, for EVERY import form ─────────────────────
-- This is the ONE representation the dict-arity identity seam resolves through:
-- `qualConstraintKey` turns a name into a `(definer, origin)` key with it, and
-- `hasImportDefiner` reads the same rows to decide that a qual MISS means "genuinely
-- unconstrained in its source module" rather than "look in the source-blind bare
-- table".  Every reader of that decision — `declaredConstraintFor`,
-- `declaredConstraintIds`, the pinned-var guard — takes its answer from here, and
-- none of them knows which import FORM produced a row.  So the forms are normalized
-- here, once, and a form whose rows are missing is not a gap in one arm: it is a
-- silent fall-through to bare-name first-match for that whole spelling.
--
-- `import m.*` must contribute rows.  `importedBindings` answers `None` for `UseWild`
-- because a wildcard's member list cannot be read off the `DUse` decl alone — it is every
-- public top-level binding the DEPENDENCY declares — so a walk over `DUse` decls alone
-- skips it and every wildcard-imported name falls to the bare table.  The bare table is
-- wrong on both sides of a same-name collision (a foreign constrained row sizes the define
-- AND the call), so the two errors cancel and the spelling looks correct; but once
-- `selfDeclArities` answers the DEFINE side by identity, the call side on the bare table
-- applies a dict its callee no longer abstracts — `E-NOT-A-FUNCTION: applied non-function:
-- <dict:>` on ordinary 3-line stdlib programs, in both import orders, behind a `check` that
-- exits 0.  An arm of this seam with no rows is a defect even when the other arm's rows
-- are right.
--
-- The graph is what supplies the missing member list, and it is already built and
-- already keyed by module id: `declEnvsRef.deModules`.  On the Flat/loader-less paths
-- that envelope is EMPTY, so the wildcard rows are empty and this is byte-identically
-- today's behaviour.
--
-- Order and shadowing.  Named-form rows come FIRST (every reader is first-match), and a
-- wildcard row is dropped when the name is already spoken for: by a named import in
-- this module (`import core.{…}` included), or by this module's OWN top-level
-- declaration, which shadows the wildcard binding and whose arity `selfDeclArities`
-- answers from its own qual row.
--
-- The supply side does not enumerate.  Separate walks for the named and the wildcard form,
-- each deciding for itself what a dependency "makes available", answer with the names a
-- dependency DECLARES, so a name it RE-EXPORTS (`export import u.{pick}` /
-- `export import u.*`, at any depth) would get no row and fall to the source-blind bare
-- table — the same `E-NOT-A-FUNCTION: applied non-function: <dict:>` on a well-typed
-- program, one hop further out.  The rows are DERIVED: `graphPubDefiners` answers "what
-- does module m export, and who DEFINED each of those names" (declared publics, plus
-- re-exports resolved through the same predicate, transitively), and `importFormRows` — the
-- one admission predicate, shared with `importFormSchemes` — answers "which of those does
-- this import form admit, under which local key".  A form or a re-export shape this seam
-- has never seen is covered by construction, not by a case.
--
-- The payload is a PAIR: `(definer module, origin name at the definer)`,
-- because an IMPORTER can rename a re-exported member (`import r1.{pick as pk}` — an
-- ordinary import with an as-alias on a name that happens to be re-exported).  A
-- RE-EXPORT hop itself cannot rename: `export import u.{pick as pk}` is a hard parse
-- error (`parser.mdk:2379`), so that is not the motivating shape.  The qual tables are
-- keyed `(definer, ORIGINAL exported name)`, so carrying only the definer would key them
-- with the local spelling, MISS, and — via `hasImportDefiner` — read that miss as
-- "genuinely unconstrained", silently dropping the callee's dict.  Both halves of the
-- key come out of one derivation; they cannot disagree.
--
-- Of the imports, only those the source wrote give rows (`writtenImportsOf`).  The method import
-- that `deAliasMethodImports` puts beside each `import m as A` names every method `m`
-- declares, and an alias binds no bare name (docs/spec/SHADOW-SEMANTICS.md L2).  A row
-- for it would name `m` as the definer of this module's own function of that name, and
-- `hasImportDefiner` would then read the function's missing entry under `m` as
-- "unconstrained" and pass its call no dictionary.
importDefinersOf : GraphCtx ->
  String ->
  List Decl ->
  List (String, (String, String))
importDefinersOf gctx mid prog0 =
  let prog = writtenImportsOf prog0
  let defs = importerDefiners gctx mid
  let named = useAdmittedRows defs False prog
  let taken = namesToSet (map fst named ++ declTopFnNames prog) omEmpty
  named
    ++ filterList
      (e => not (omHasKey (fst e) taken))
      (useAdmittedRows defs True prog)
    ++ preludeDefinerRows gctx mid

-- The implicit prelude's tier: a row for each constrained prelude function the scope of
-- [mid] binds, so no written import or own declaration of the name competes with it.
-- Without the row, a call reads the source-blind bare table, where any module of the
-- graph that exports a constrained function of that name answers first, imported or not.
-- An unconstrained prelude function needs no row: no call to it takes a dictionary.
preludeDefinerRows : GraphCtx -> String -> List (String, (String, String))
preludeDefinerRows gctx mid = match gctx.markSetsRef.value
  Some ms if mid /= preludeModuleId =>
    map (n => (n, (preludeModuleId, n))) (preludeDictNamesIn ms mid)
  _ => []

-- one precedence TIER of the walk above — [wild] selects the wildcard-form rows or the
-- named-form rows.  This is a precedence split, not a re-enumeration of the forms:
-- WHICH names a form admits is `importFormRows`' answer in both tiers.  [defs] is the
-- importing module's `importerDefiners`.
useAdmittedRows : (String -> List (String, (String, String))) ->
  Bool ->
  List Decl ->
  List (String, (String, String))
useAdmittedRows defs wild xs0 = go xs0
  where
    go [] = []
    go ((DAttrib _ d) :: rest) = go [d] ++ go rest
    go ((DUse _ path _) :: rest) = useDefinerRows defs wild path ++ go rest
    go (_ :: rest) = go rest

-- A written import of `core` is an explicit provenance like any other; the implicit
-- prelude, which no `DUse` names, is `preludeDefinerRows`.
--
-- Rows are keyed by the LOCAL name, because that is the name the call site writes: under
-- a member alias (`import m.{a as b}`) the call site says `b`.  A whole-module alias
-- (`import m as A`) binds no bare local and contributes no row here; its dotted call
-- sites resolve through `aliasConstraintEntries`' alias-local rows instead.
useDefinerRows : (String -> List (String, (String, String))) ->
  Bool ->
  UsePath ->
  List (String, (String, String))
useDefinerRows defs wild path =
  let depId = useModId path
  match importedBindings path
    None => if wild then defs depId else []
    Some bindings =>
      if wild then
        []
      else
        flatMap (memberDefinerRow depId (defs depId)) bindings

-- resolve ONE named member against the dependency's export table.  The fallback is the
-- load-bearing part: on the Flat / loader-less drivers `deModules` is EMPTY, so the
-- table is silent about every dependency, and a named import must keep contributing its
-- row (attributed to the SPELLED module, which is what it contributed before this
-- derivation existed) rather than vanish.  The wildcard form has no such fallback — it
-- cannot enumerate without the graph.
memberDefinerRow : String ->
  List (String, (String, String)) ->
  (String, String) ->
  List (String, (String, String))
memberDefinerRow depId pubs (origin, local) =
  match resolveMemberRows (origin, local) pubs
    [] => [(local, (depId, origin))]
    rows => rows

-- #739 fix follow-up: local-import-name → ORIGINAL exported name.  `importedBindings`
-- yields (origin, local) pairs, so an aliased member `{x as y}` gives (y ↦ x) and a plain
-- `{f}` gives (f ↦ f).  qualConstraintFor keys the (source, name) qual tables by the ORIGIN,
-- not the surface alias — the tables are attributed under the DEFINING name — so a constrained
-- aliased import (`hash_map.{set as hmSet}`) resolves its `Hash`/`Eq` dict instead of being
-- misclassified as unconstrained and short-circuited (which DROPPED the dict → dispatch panic).
--
-- This is a PROJECTION of `importDefinersOf`'s rows rather than its own
-- `DUse` walk.  Two walks over the import forms could disagree about which rows exist —
-- and a `(definer, origin)` key assembled from two disagreeing walks is exactly the
-- silent misroute this seam pays for.  `definerRowsOf` is its sibling projection; both
-- take the SAME rows, computed once at the single write site.
originRowsOf : List (String, (String, String)) -> List (String, String)
originRowsOf rows = map (e => (fst e, snd (snd e))) rows

definerRowsOf : List (String, (String, String)) -> List (String, String)
definerRowsOf rows = map (e => (fst e, fst (snd e))) rows

-- ── per-module ISOLATED diagnostics (the analyzeProject typecheck stage) ────
-- Like checkModuleFull but ALSO harvests THIS module's type diagnostics: it shares the
-- flat paths' seeding via `seedCheckRun` (matchOracle/matchWarnings)
-- and runs coherence over the module's OWN decls, while keeping the
-- module ISOLATED — only
-- PUBLIC schemes/data of earlier modules are seeded (via seedVars/oracleAcc), so a
-- private same-named helper in another module never collides (the bug the old
-- flat prefix-concat diagnostics path had).  checkModuleFull calls `freshModuleCtx`,
-- which clears typeErrors at module start, so the post-call typeErrors snapshot is
-- exactly this module's contribution; matchWarnings starts from the seed's empty list
-- (`seedCheckRun`).  Returns (own value schemes, errs, warns) so the
-- driver can thread accV/oracleAcc exactly as foldModules does.
--
-- Precondition: this is per-module, and the Module path consults the
-- persistent universe accumulators (`universeMethodDispatchIdxByIdRef` / …), which survive the
-- per-module `freshModuleCtx`.  They are grown by `appendUniverseAccums prog0` per module but
-- must be cleared once per run by `mintGraphCtx` (and seeded by the core pass)
-- before the first module.  Every existing caller goes through a driver that does exactly
-- that (`driveGraphK`, via `graphPreamble`'s `mintGraphCtx`); a future standalone
-- caller that skips it would leak the previous run's universe into this one.
--
-- The stage-K envelope (`GraphCtx.declEnvsRef`, which carries the method namespace
-- `deMethods`) runs the other way: it is not a `CrossRun` accumulator and
-- `mintGraphCtx` does not clear it, deliberately — it is derived once from the
-- whole graph with no per-module re-seed, so clearing it mid-run is the defect that put
-- the method index on `GraphCtx` (`check` clean while `run`/`build` reported a
-- type error).  For it the precondition is "overwrite with this run's graph before the
-- first module":
--     gctx.declEnvsRef := declEnvs
-- which `graphPreamble` — the one Module-mode driver entry — does.  The failure modes
-- differ in kind: skipping `mintGraphCtx` leaks the previous run's universe;
-- skipping this write leaves the previous run's envelope in place, and a stale method
-- namespace can pick a wrong interface where an empty one finds nothing.  A standalone
-- caller must do both.
export
checkModuleFullDiags : GraphCtx ->
  String ->
  ModuleSeed ->
  OracleAcc ->
  List Decl ->
  List Decl ->
  (ModuleBindings, List Decl, List TcDiag, List TcDiag, ModuleCtx)
checkModuleFullDiags gctx mid seedVars oracleAcc priorIfaces prog =
  -- The exhaustiveness oracle reads this module's own decls, the decls its
  -- imports bind that no published population holds (`importedCtorTypeDecls`),
  -- and the public data of every module before it (`oracleAcc`).  Its tables are
  -- keyed by declaration, so none of the three can answer for another.
  let declEnvsHere = gctx.declEnvsRef.value
  let runSeed =
    seedCheckRunOver
        oracleAcc
        (prog
          ++ importedCtorTypeDecls
            prog
            (declEnvsOrdOf mid declEnvsHere)
            declEnvsHere)
      |> spelledFor gctx mid (moduleAliases prog)
  -- The interface prefix includes the current module in declaration order.
  -- #749: thread the REAL module id so this module's constrained fns are
  -- attributed into crossModuleFunConstraintsQualRef under their OWN source module —
  -- SOURCE-EXACT, exactly as the emit path (elabModuleStamp mid) does.  Under
  -- any other id qualConstraintFor (which keys by the import's
  -- real source module via currentImportDefinersRef) misses for a user-module
  -- constrained callee → declaredCrossModuleObls dropped its obligation → `check`
  -- false-greened on `p.f Z` (Display Z missing) while run/build rejected (the #673
  -- residual #738 fixed only for the prelude/core coreSchemeObligationsRef flow).  The
  -- source-exact keying makes it MISS for a genuinely-unconstrained same-name import
  -- (#739's `q.f`, attributed nowhere), so no over-rejection is reintroduced.
  -- L1's initialisation graph (`types/tc_init`) is built from the module's check, and
  -- its rules, purity (I2) and cycles (I3), run in the drain with the module's order.
  let (schemes, marked, mctx) = checkModuleFullImpl
    gctx
    runSeed
    mid
    seedVars
    priorIfaces
    prog
    (b m c => Some (initStepOf CheckRules mid seedVars b m c declEnvsHere))
  -- The whole-graph `CE`, read at THIS module's ordinal (`declEnvsOrdOf mid`, the key the
  -- oracle overlays above read at).  ONE env for both members; they differ only in which
  -- population they take from it (`ceRowsOwnedBy` vs `ceRowsVisibleAt`).
  let ceHere = declEnvsHere.deIfaces
  let ordHere = declEnvsOrdOf mid declEnvsHere
  -- The whole-graph `IE`; `cycIe` below is it scoped to this module, as `moduleImplUniv`
  -- (`checkBodyImpl`) is.
  -- Coherence reads the unscoped whole-graph `IE` at `ordHere`, and takes this
  -- module's OWN rows from it (`cohRowsOwnedBy`) — the population `prog` named, derived in
  -- `checkCoherence`'s header.  This env came from `buildDeclEnvs`, which seats the prelude
  -- at ordinal 0, so the module's rows are also paired with the prelude's.
  runFinalChecks
    mctx
    mid
    prog
    ceHere
    ceHere
    declEnvsHere.deImpls
    (ieScopedFor mid declEnvsHere declEnvsHere.deImpls)
    ordHere
  -- I4: a top-level `main` is never initialised, so no declaration may read it.
  match mainUseSite (mainSpellingsOf mctx declEnvsHere marked) marked
    Some (loc, spelling, user) =>
      pushTypeErrorAt mctx TMainUsed loc (mainUsedMsg spelling user)
    None => ()
  (
    schemes,
    marked,
    lambdaParamHelps
      marked
      (reportsByCause
        (importedInt mctx seedVars)
        mctx.mcCells.performingLocals.value
        marked
        (reverseL mctx.mcCells.typeErrors.items.value)),
    reverseL mctx.mcCells.matchWarnings.value,
    mctx,
  )

-- The spellings under which [marked] can name a top-level `main` (I4): the module's own,
-- each name an import binds whose origin is a `main`, and `A.n` for each `import m as A`
-- whose module exports a `main` as `n`.
mainSpellingsOf : ModuleCtx -> DeclEnvs -> List Decl -> List MainSpelling
mainSpellingsOf mctx envs marked =
  let origins = mctx.mcCells.currentImportOriginsRef.value
  let own =
    if definesTopMain marked then
      [MainSpelling { msName = "main", msOwner = None }]
    else
      []
  let imported =
    IdMap.foldWithKey
      (acc local definer =>
        if optionOr local (omLookup local origins) == "main" then
          MainSpelling { msName = local, msOwner = Some definer } :: acc
        else
          acc)
      own
      mctx.mcCells.currentImportDefinersRef.value
  fold
    (acc row => match row
      (alias, source) =>
        fold
          (acc2 d => match d
            (name, (definer, "main")) =>
              MainSpelling {
                  msName = "\{alias}.\{name}",
                  msOwner = Some definer,
                }
                :: acc2
            _ => acc2)
          acc
          (optionOr [] (omLookup source envs.deDefiners)))
    imported
    (aliasImports marked)

-- ── the other half of `selfDeclArities`, and it is NOT optional ──────────────
-- `selfDeclArities` is a per-module VIEW; the ref it is written to is ALSO the ref the
-- cross-module accumulator is snapshotted FROM at the end of the same body
-- (`crossModuleFunPredicateSlotsRef` ← `ModuleCtx.funPredicateSlotsRef`).  Without this restore the
-- view becomes a graph-wide LOSS: the rows masked while checking module `mid` never reach
-- the modules processed after it.
--
-- Masking `count` while checking `vector` (which declares an unconstrained `count`) deleted the
-- PRELUDE's constrained `count` row from the accumulator, so every later module lost it and
-- an ordinary `count (x => x > 1) [1, 2, 3]` in the entry panicked at `run`.  Prelude names
-- are exposed where nothing else answers for them: a name with no `importDefinersOf` row is
-- answered by this bare table alone.
--
-- Restores by NAME from the accumulator's own previous value (still unwritten at the
-- snapshot, which is this ref's only writer), appended AFTER the module's rows so
-- first-match still prefers the identity-resolved answer.  Content-preserving: the view
-- removed exactly these rows, so appending them back is not duplication.  The slot table
-- puts back the same rows through `funSlotTableAfterPass`.
selfNameRows : List Decl -> List (String, a) -> List (String, a)
selfNameRows prog old =
  let own = selfDeclMask prog
  filterList (e => omHasKey (fst e) own) old

-- attribute each fn DEFINED in [prog] that carries a per-fn table entry to [mid] —
-- the source-exact `(mid, name)` key every cross-module fn table is read under.
--
-- Used for all three of the fn-side qual snapshots: the constraint ARITIES
-- (`funPredicateSlotsRef`), the slot-parallel IFACES and the
-- per-entry DECLARED-PREFIX scalar.  The payload is polymorphic (`a`) because the sidecar's
-- SCALAR payload does not fit a `List X` signature.
attributeModuleEntries : String ->
  List Decl ->
  List (String, a) ->
  List ((String, String), a)
attributeModuleEntries mid prog entries =
  let progNames = namesToSet (declTopFnNames prog) omEmpty
  map
    (e => ((mid, fst e), snd e))
    (filterList (e => omHasKey (fst e) progNames) entries)

-- #1114 (#845): attribute each TOP-LEVEL binding of [prog] that carries a
-- `schemeObligationsRef` entry to [mid], source-exactly keyed `(mid, name)` — the same
-- key discipline as `attributeModuleEntries` above, and for the same #739 reason (a
-- bare-name cross-module table misattributes a same-named export of another module).
--
-- Unlike the arity tables, `schemeObligationsRef` is keyed `(name, binding-id)` and
-- holds LOCAL/`where` binders too (registerSchemeObligations is called from the local
-- sites with `omEmpty` member ids, so those key under id 0).  Two filters make the
-- projection to a bare exported name safe:
--   (1) [progNames] keeps only names this module defines at TOP LEVEL, so a `where`
--       helper whose name matches nothing at top level never enters the table at all;
--   (2) FIRST-occurrence-wins within a name, which resolves the one residual case — a
--       `where` helper that happens to SHARE a top-level name.  `schemeObligationsRef`
--       is consed, and a group's top-level members are registered AFTER the locals
--       inferred inside their bodies, so the head-most entry for a name is the
--       top-level one.  That is byte-identically the policy the SAME-module use site
--       already applies (`lookupSchemeOblsByName`'s first match), which is the point:
--       an importer must see what a same-module caller sees.
--
-- A module's contribution is what it declares *plus what it re-exports*, and the second
-- half is not optional — it is the recurrence `.claude/workstreams/TYPECHECK.md` records for
-- #1283 and `renameAliasedMethods` (`types/tc_scope.mdk`) already learned for the METHOD
-- tables: "the decl's origin names the DECLARING module and the import path names the
-- RE-EXPORTER, so the identity test misses."  Attributing only `declTopFnNames prog` means
-- a pure re-exporter (`export import lib.def.{f}`, whose `prog` has no function definitions at
-- all) contributes NOTHING, so `import lib.reexp.{f}` found no entry and #845's whole
-- failure came back one hop out — `check` 0, `build` 0, and the built binary SEGFAULTED.
-- Adversarial review produced exactly that program; this arm is the answer to it.
--
-- [qual] is the ALREADY-ACCUMULATED cross-module table, and dependency-first module order
-- is what makes reading it correct here: every module this one re-exports FROM has been
-- processed already, so its entries are present. That also makes a multi-hop chain resolve
-- without special-casing — each hop re-attributes under its own mid as it is processed,
-- exactly as `reexportedMethodNames` folds the method sets.
--
-- Re-export entries come SECOND so the module's own top-level binding wins the first-match
-- dedup below if a module somehow both defines and re-exports one name.
attributeModuleSchemeObls : String ->
  List Decl ->
  QualTable (List VecObl) ->
  List ((String, Int), List VecObl) ->
  List ((String, String), List VecObl)
attributeModuleSchemeObls mid prog qual entries =
  attributeSchemeOblsGo
      mid
      (namesToSet (exportedValueNames prog) omEmpty)
      omEmpty
      entries
    ++ map (e => ((mid, fst e), snd e)) (reexportSchemeOblEntries prog qual)

-- the scheme contexts a module RE-EXPORTS (`export import src.{…}` / `export import src.*`),
-- each under the name it re-exports it as.  Reuses `schemeOblEntriesFor` — the same
-- spelling table the IMPORT side uses — so re-export and import can never disagree about
-- what a spelling binds; that is one table, not two kept in step by hand.
-- `export import src as A` contributes entries keyed `A.<name>`, which no importer of
-- THIS module can name (an alias is local to the file that writes it).  They are inert
-- rather than wrong, and excluding them would mean a second spelling table.
reexportSchemeOblEntries : List Decl ->
  QualTable (List VecObl) ->
  List (String, List VecObl)
reexportSchemeOblEntries prog qual =
  carriedRows
    fst
    namesWritten
    (path => schemeOblEntriesFor (useModId path) path qual)
    (pubUsePaths prog)

attributeSchemeOblsGo : String ->
  OrdMap Unit ->
  OrdMap Unit ->
  List ((String, Int), List VecObl) ->
  List ((String, String), List VecObl)
attributeSchemeOblsGo mid progNames seen0 entries0 = go seen0 entries0
  where
    go _ [] = []
    go seen (e :: rest)
      | not (omHasKey (fst (fst e)) progNames) = go seen rest
      | omHasKey (fst (fst e)) seen = go seen rest
      | otherwise =
        ((mid, fst (fst e)), snd e) :: go (omInsert (fst (fst e)) () seen) rest

-- The method-slot table a module's check leaves the modules after it: [before],
-- the table it began from, behind the rows [rows] holds in front of it for the
-- interfaces [prog] declares.  A check also builds the rows of interfaces no module
-- before it read (`growMethodRows`), whichever module that falls to in a drive.  The
-- drive's row universe answers for those, so they are left out here: what a module
-- records is then the same whatever was checked before it.
ownMethodSlotRows : List Decl ->
  List (String, List MethodPredicateSlot) ->
  List (String, List MethodPredicateSlot) ->
  List (String, List MethodPredicateSlot)
ownMethodSlotRows prog before rows =
  let own = namesToSet (ifaceMethodSlotKeys prog) omEmpty
  filterList
      (e => omHasKey (fst e) own)
      (take (listLen rows - listLen before) rows)
    ++ before

-- The method analog of `attributeModuleEntries`: attribute each method whose INTERFACE is declared in [prog]
-- (carrying a methodPredicateSlotsRef entry) to [mid].  Keyed by the interface's module —
-- the arity is a property of the method signature, registered during that module's
-- method-row construction pass.  The per-run table also holds the rows imported
-- modules contributed; only keys of [prog]'s own interfaces are attributed here.
attributeMethodModulePredicateSlots : String ->
  List Decl ->
  List (String, List MethodPredicateSlot) ->
  List ((String, String), List MethodPredicateSlot)
attributeMethodModulePredicateSlots mid prog entries =
  let progMethods = namesToSet (ifaceMethodSlotKeys prog) omEmpty
  map
    (e => ((mid, fst e), snd e))
    (filterList (e => omHasKey (fst e) progMethods) entries)

-- The `methodSlotKey` of every method of every interface [prog] declares.
ifaceMethodSlotKeys : List Decl -> List String
ifaceMethodSlotKeys [] = []
ifaceMethodSlotKeys ((DAttrib _ d) :: rest) =
  ifaceMethodSlotKeys [d] ++ ifaceMethodSlotKeys rest
ifaceMethodSlotKeys ((DInterface { name, methods, ifaceOrigin, ... }) :: rest) =
  map
      (methodSlotKey IfaceRef { irName = name, irOrigin = ifaceOrigin })
      (ifaceMethodNames methods)
    ++ ifaceMethodSlotKeys rest
ifaceMethodSlotKeys (_ :: rest) = ifaceMethodSlotKeys rest

-- typecheck one module (seeded like checkModuleFull) AND immediately stamp the
-- EMethodAt route refs it just recorded.  `recordModuleStart` marks the goal channel
-- before inference, so on return the module's window holds exactly THIS module's
-- sites; the tyvar cells are still bound (the next module's `freshModuleCtx` hasn't run
-- yet), so resolveSites reads each site's resolved result type.
-- E4: ALSO stamp this module's ARG-position sites
-- (the `GKArgStamp` goals in the same window) from their now-
-- resolved discriminating-argument monos — the multi-module analogue of
-- the shared `resolveArgStamps`; an unresolvable case stays RNone (arg-tag fallback).  A goal a
-- given of the site's scopes states routes RDict (`givenFor`).
export
elabModuleStamp : ModuleCtx ->
  String ->
  List (String, Scheme) ->
  List Decl ->
  List Decl ->
  (ModuleBindings, List Decl, ModuleCtx)
elabModuleStamp prev mid seedVars priorIfaces prog =
  -- Stampers execute after graph inference via `drainStampQueue`, not here.
  -- See `StampCtx` and `moduleStampOrder` for the replay mechanism.
  let seed = plainModuleSeed seedVars
  checkModuleFullImpl
    prev.mcGraph
    (checkRunResidue prev)
    mid
    seed
    priorIfaces
    prog
    (preludeStepOf mid seed)

-- The core pass's initialisation step: the prelude's order alone, as `initStepOf`
-- makes a module's.  The core pass runs neither rule (I2, I3) on the prelude.  [mid] is the pass's module id; a module that is not the prelude has
-- no step here.
preludeStepOf : String ->
  ModuleSeed ->
  ModuleBindings ->
  List Decl ->
  ModuleCtx ->
  Option InitStep
preludeStepOf mid seed bindings marked mctx =
  if mid == preludeModuleId then
    Some
      (initStepOf
        OrderOnly
        mid
        seed
        bindings
        marked
        mctx
        mctx.mcGraph.declEnvsRef.value)
  else
    None

-- What an initialisation step decides: the rules I2 and I3 with the order, or the order
-- alone.
data InitRules = CheckRules | OrderOnly

-- The initialisation step of the module [key] whose check left [bindings], [marked] and
-- [mctx] (`StampCtx.scInit`): the graph is built now, and the order, with the rules
-- I2 and I3 under `CheckRules`, is decided in the drain over the graph narrowed by the
-- routes the drain solved (`narrowSolvedSites`).  The step holds the part of the graph
-- that narrowing can change the answer through (`narrowablePart`), the schemes the
-- purity rule reads and the slot of the module's order row, not the marked tree; with
-- no such part the answer is decided now and the step holds only it.  Every module's
-- step lives until the graph-end drain, so what it holds is held for the whole drive.
-- The slot is taken now, so the rows stay in the order the drive closed its
-- modules whichever drain fills them.  A violation with no location is reported where
-- the module's check ended.
initStepOf : InitRules ->
  String ->
  ModuleSeed ->
  ModuleBindings ->
  List Decl ->
  ModuleCtx ->
  DeclEnvs ->
  InitStep
initStepOf rules key seed bindings marked mctx envs =
  let cross = mctx.mcGraph.crossRun
  let older = listLen cross.initOrdersRef.value
  cross.initOrdersRef := (key, []) :: cross.initOrdersRef.value
  let inputs =
    initInputsAt
      key
      seed
      bindings
      marked
      mctx
      envs
      binopDispatchMethod
      unopMethod
      (calleeOwnerOf mctx key marked)
  let defs = storedDefsOf inputs
  let declarers = inputs.iiMethodIfaces
  let facts table = storedFactsAt key declarers envs table
  let store solved =
    cross.storedReadsRef :=
      storeRowsOf key solved (facts cross.storedReadsRef.value) defs
  if bindsValue marked then
    let decide = valueInitStep rules key older inputs mctx.mcLoc
    solved =>
      store solved
      decide solved (facts cross.storedReadsRef.value)
  else
    solved =>
      store solved
      ([], identity)

-- The owner the stored row of a constrained callee is under (`stored_reads.valueOwner`),
-- by the name a call in module [mid] writes: an import's declaration, through a rename,
-- a re-export or `import m as A`, or the prelude's own binding.
export
calleeOwnerOf : ModuleCtx -> String -> List Decl -> String -> Option String
calleeOwnerOf mctx mid marked =
  let aliases = aliasImports marked
  let core = mctx.mcGraph.crossRun.coreSchemeObligationsRef.value
  let aliased name = do
    (alias, member) <- splitOnce "." name
    source <- lookupAssoc alias aliases
    if source == preludeModuleId then
      Some (preludeModuleId, member)
    else
      lookupAssoc member (importerDefiners mctx.mcGraph mid source)
  let prelude name =
    let bare = optionOr name (stripPrefix "$core." name)
    if omHasKey bare core then Some (preludeModuleId, bare) else None
  let definition name =
    orElse (orElse (qualConstraintKey mctx name) (aliased name)) (prelude name)
  name => map ((definer, n) => valueOwner definer n) (definition name)

-- `initStepOf` for a module that binds a value, whose order row has [older] rows below it.
valueInitStep : InitRules ->
  String ->
  Int ->
  InitInputs ->
  Option Loc ->
  (EvId -> Option (List Route)) ->
  StoredFacts ->
  (List TcDiag, List (String, List String) -> List (String, List String))
valueInitStep rules key older inputs at =
  let graph = initValueGraphOf inputs
  let purity = { inputs |
    iiDecls = [],
    iiMethodIfaces = omEmpty,
    iiDispatchClosure = omEmpty,
    iiCalleeIfaces = omEmpty,
    iiImportedValues = omEmpty,
    iiConstrained = omEmpty,
    iiCalleeOwner = _ => None,
    iiMethodOrigin = identity,
  }
  let decide g =
    let (violations, order) = match rules
      CheckRules => initRulesAndOrder purity g
      OrderOnly => ([], initOrder g)
    (
      map (initViolationDiag purity.iiSchemes at) violations,
      placeOrderRow older (key, order),
    )
  match narrowablePart graph
    None =>
      let decided = decide graph
      _ _ => decided
    Some part => solved facts => decide (narrowSolvedSites solved facts part)

-- The diagnostic a violation's rule reports, at the value's binding or else at [at].
initViolationDiag : OrdMap Scheme -> Option Loc -> InitViolation -> TcDiag
initViolationDiag _ at (ImpureValue name row loc) =
  TcDiag
    TToplevelEffect
    1
    (orElseLoc loc at)
    (topLevelEffectMsg name row)
    None
    None
    TcAlone
initViolationDiag schemes at (CyclicValue name path others loc) =
  TcDiag
    TCyclicValue
    1
    (orElseLoc loc at)
    (cyclicValueMsg name path others)
    (Some (cyclicValueHelp name (map schemeMono (omLookup name schemes))))
    None
    TcAlone

-- [rows], newest first, with the row [older] rows above the oldest replaced by [row].
placeOrderRow : Int ->
  (String, List String) ->
  List (String, List String) ->
  List (String, List String)
placeOrderRow older row rows =
  let newer = listLen rows - older - 1
  if newer < 0 then
    panic "internal error: an initialisation order row with no slot"
  else
    updateAt newer row rows

-- #2705: the drain at the core pass's freeze (`checkCoreMemoized`), at a recording
-- module's end and at a keyed drive's graph end (`diagsServe`).  Nothing is
-- published: a check driver has no reader of the evidence table.
--
-- The sticky type-error cells are saved before the drain and restored after it, so
-- a recorded interface never carries a drain's diagnostics; the I2 and I3 verdicts
-- are then armed again, as the unkeyed drive's `drainStampQueue` arms them.  The
-- drain's evidence holes are returned, not recorded: a per-module diagnostics list is
-- closed before any drain, so the caller attaches them to it (`attachDrainFindings`).
export
checkGraphFinish : ModuleCtx -> List DrainFinding
checkGraphFinish mctx =
  let savedSticky = mctx.mcGraph.typeErrorsSticky.value
  let savedStickyDiags = mctx.mcGraph.typeErrorsStickyDiags.value
  let (holes, arm) = drainStampQueueArming mctx
  mctx.mcGraph.typeErrorsSticky := savedSticky
  mctx.mcGraph.typeErrorsStickyDiags := savedStickyDiags
  arm ()
  holes

-- Claims the C symbols module [mid] binds for it before its check is run or skipped,
-- read as its check reads them: through the aliases it sees, and none for a module
-- the foreign-declaration rules leave out.  `False` when another module owns one of
-- them at another signature.
export
claimModuleSymbols : GraphCtx -> String -> List Decl -> Bool
claimModuleSymbols gctx mid prog
  | isEmptyL (foreignSymbolsOf (aliasTable []) mid prog)
    || not (ffiStampMode gctx mid) = True
  | otherwise =
    let envs = gctx.declEnvsRef.value
    let cur = declEnvsOrdOf mid envs
    let aliases = envs.deData.deAliases
    let seen =
      aliasTable (aliasOwnAt cur aliases ++ aliasUniverseAt cur aliases)
    claimSymbols gctx (foreignSymbolsOf seen mid prog)

-- The scope invariants of the bodies stamping produced, reported as internal errors.
-- A binding group's clauses and the tail declarations are checked; a `DFunDef` and a
-- `DLetGroup` in the tail list are checked with their group, so the tail check skips them.
groupRefFaults : (String -> Ident -> GlobalStanding) ->
  Option ModuleMarking ->
  List String ->
  OrdMap (List (List Pat, Expr)) ->
  List RefFault
groupRefFaults _ None _ _ = []
groupRefFaults declared (Some _) members grouped =
  flatMap (m => memberRefFaults declared (omLookup m grouped)) members

memberRefFaults : (String -> Ident -> GlobalStanding) ->
  Option (List (List Pat, Expr)) ->
  List RefFault
memberRefFaults _ None = []
memberRefFaults declared (Some clauses) =
  flatMap
    ((ps, body) => clauseRefFaults ps body ++ clauseGlobalFaults declared body)
    clauses

tailRefFaults : (String -> Ident -> GlobalStanding) ->
  Option ModuleMarking ->
  List Decl ->
  List RefFault
tailRefFaults _ None _ = []
tailRefFaults declared (Some _) decls = flatMap (tailDeclFaults declared) decls

tailDeclFaults : (String -> Ident -> GlobalStanding) -> Decl -> List RefFault
tailDeclFaults _ (DFunDef _ _ _ _ _ _) = []
tailDeclFaults _ (DLetGroup _ _) = []
tailDeclFaults declared (DAttrib _ d) = tailDeclFaults declared d
tailDeclFaults declared d =
  localRefFaults d ++ localGlobalFaults declared d ++ declOriginFaults d

-- Whether the graph declares [i], which resolve stamped on an occurrence spelled
-- [n], and whether the module being checked types [n] from that declaration.  A
-- drive with no mark sets declares everything.
export
globalStanding : ModuleCtx -> String -> Ident -> GlobalStanding
globalStanding mctx =
  let declared = match mctx.mcGraph.markSetsRef.value
    Some ms => ms.msDeclared
    None => _ => True
  let supplied = suppliedFrom mctx
  n i =>
    if not (declared i) then
      Undeclared
    else if supplied n i then
      Stands
    else
      Missupplied

-- Whether the environment entry spelled [n] is the declaration [i].  The module's
-- own declarations answer over its imports and the prelude under them, so an
-- import's row has to be [i]'s.  A name with no row, or with one no declaration is
-- recorded for (`import core`'s), is an own or a prelude one.
-- A constructor is looked up by its identity, not through the seed.
suppliedFrom : ModuleCtx -> String -> Ident -> Bool
suppliedFrom mctx =
  let own = mctx.mcCells.currentModuleRef.value
  match mctx.mcCells.seedOut.value.msSuppliers
    None => _ _ => True
    Some rows =>
      n (i@(Ident ns _ _)) =>
        ns == NsCtor
          || identModule i == own
          || (match omLookup n rows
            Some (Some key) => key == identKey i
            _ => contains (identModule i) ["core", "runtime"])

-- Clause 1 is checked for a module resolve accepted only: `graphRejected` lists
-- the modules it rejected, whose trees keep the `EVar` the error names.
reportRefFaults : ModuleCtx -> List RefFault -> Unit
reportRefFaults mctx faults =
  let mid = mctx.mcCells.currentModuleRef.value
  each
    (f =>
      pushTypeErrorAt mctx TInternalStamp (refFaultLoc f) (refFaultMessage f))
    (clauseOneIn mid (not (contains mid mctx.mcGraph.graphRejected)) faults)

-- [seed] whose oracle spells a constructor as module [mid] does, [aliases] being its
-- import aliases.
spelledFor : GraphCtx -> String -> List String -> CheckRunSeed -> CheckRunSeed
spelledFor gctx mid aliases seed = { seed |
  crsOracle = { seed.crsOracle | keySpelling = ctorSpelling gctx mid aliases },
}

-- The spelling module [mid] has for the constructor whose key is [key], the bare name
-- first; [key] itself when it has none.
ctorSpelling : GraphCtx -> String -> List String -> String -> String
ctorSpelling gctx mid aliases key = match gctx.markSetsRef.value
  None => key
  Some ms =>
    let name = identityName key
    let denotesKey =
      spelled => match ms.msNamespace mid NsCtor spelled
        Some (Global i) =>
          ifaceIdentity (OriginModule (identModule i)) name == key
        _ => False
    optionOr key (find denotesKey (name :: map (a => "\{a}.\{name}") aliases))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_mark") ((mem "beginModuleMarking" false) (mem "finishModuleMarking" false) (mem "markGroupClauses" false) (mem "markRecursiveOccurrences" false) (mem "preludeDictNamesIn" false) (mem "scopeClassIn" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "stage_count") ((mem "enterPass" false))))
(DUse false (UseGroup ("support" "region") ((mem "RegionSite" true) (mem "withRegion" false))))
(DUse false (UseGroup ("frontend" "resolved_check") ((mem "GlobalStanding" true) (mem "RefFault" false) (mem "clauseGlobalFaults" false) (mem "clauseOneIn" false) (mem "clauseRefFaults" false) (mem "declOriginFaults" false) (mem "localGlobalFaults" false) (mem "localRefFaults" false) (mem "refFaultLoc" false) (mem "refFaultMessage" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "binopDispatchMethod" false) (mem "unopMethod" false) (mem "BinderId" true) (mem "ConPayload" true) (mem "EvId" false) (mem "NameRef" true) (mem "Route" false) (mem "Decl" true) (mem "Expr" true) (mem "FunClause" true) (mem "Ident" true) (mem "LetBind" true) (mem "Loc" true) (mem "Ns" true) (mem "Pat" true) (mem "PropParam" true) (mem "Super" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "UseMember" true) (mem "UsePath" true) (mem "Variant" true) (mem "identModule" false) (mem "identityName" false) (mem "ifaceIdentity" false) (mem "mkIdent" false) (mem "orElseLoc" false))))
(DUse false (UseGroup ("types" "scopes") ((mem "ScopeOwner" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DeclaredIndices" true) (mem "emptyMethodRowUniverse" false) (mem "qualPrepend" false) (mem "QualTable" false) (mem "MethodSchemeRow" false) (mem "MethodRowUniverse" true) (mem "AliasKeyBinding" true) (mem "funSlotTableWithout" false) (mem "setFunConstraintDeclared" false) (mem "setMethodPredicateSlots" false) (mem "ScopeClass" true) (mem "BuiltinClasses" true) (mem "CeRow" true) (mem "CheckRunSeed" true) (mem "ClassEnv" true) (mem "ConstraintReg" true) (mem "DeclaringBinder" true) (mem "WrittenContext" true) (mem "DeclEnvModule" true) (mem "DynCtx" true) (mem "DeclEnvs" true) (mem "OverlayHit" true) (mem "DrainFinding" true) (mem "EnvBinding" true) (mem "GoalKind" true) (mem "GraphCtx" true) (mem "GraphMarks" true) (mem "GroupCtx" true) (mem "HeldVerdict" true) (mem "ImplEnv" true) (mem "LiveGoal" true) (mem "LocalBinder" true) (mem "MethodPredicateSlot" true) (mem "ModuleBindings" true) (mem "ModuleCtx" true) (mem "ModuleMarking" true) (mem "ModuleSeed" true) (mem "NumBoundary" true) (mem "NumBoundaryDisposition" true) (mem "NumGuard" true) (mem "ObligationSite" true) (mem "RecordInfo" true) (mem "ScopedMember" true) (mem "ScopedScheme" true) (mem "StampCtx" true) (mem "TcEnv" true) (mem "UObligation" true) (mem "dynFor" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true) (mem "Scheme" true) (mem "Tyvar" true) (mem "VecObl" true) (mem "normalize" false) (mem "ppSchemeCon" false))))
(DUse false (UseGroup ("map") ((mem "Map" false) (mem "entries" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("support" "name_index") ((mem "niFromPairs" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omDelete" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("types" "registry") ((mem "identKey" false) (mem "regKeyOfTab" false) (mem "regKeyRender" false) (mem "SpellingPop" false) (mem "spEmpty" false) (mem "spInsert" false) (mem "spLookup" false) (mem "spLookupIdent" false))))
(DUse false (UseGroup ("types" "effect_solver") ((mem "SummaryFailure" false))))
(DUse false (UseGroup ("types" "publish") ((mem "EntryTables" true) (mem "PubScheme" true) (mem "ScopeNames" true) (mem "TcDiag" true) (mem "Behind" true) (mem "freezePub" false) (mem "freezeRows" false) (mem "noEntryTables" false) (mem "publishBindings" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "aliasTable" false) (mem "ordinaryEnvBinding" false) (mem "addCtor" false) (mem "bindingWithStandalone" false) (mem "ceLookupAt" false) (mem "ceRowDoneKey" false) (mem "ceRowIface" false) (mem "ceRowIfaceName" false) (mem "ceRowLoc" false) (mem "ceRowOrd" false) (mem "ceRowSupers" false) (mem "ceRowsVisibleAt" false) (mem "aliasOwnAt" false) (mem "aliasUniverseAt" false) (mem "declEnvRowVisible" false) (mem "declEnvSiblingSees" false) (mem "declEnvVisibleTo" false) (mem "declEnvsOrdOf" false) (mem "declTopFnNames" false) (mem "emptyMethodModulePredicateSlots" false) (mem "extendBindings" false) (mem "extendLocalVar" false) (mem "extendMethodRows" false) (mem "extendTermBindings" false) (mem "extendVars" false) (mem "funDefs" false) (mem "ieUniverse" false) (mem "ieScopedFor" false) (mem "ifaceMethodNames" false) (mem "ifaceTabKey" false) (mem "importedBindings" false) (mem "importLocFor" false) (mem "legacyMethodSchemes" false) (mem "methodRowsByIdentity" false) (mem "methodSlotKey" false) (mem "namesToSet" false) (mem "publicDataDecl" false) (mem "publicDataDecls" false) (mem "withCtors" false))))
(DUse false (UseGroup ("types" "tc_decls") ((mem "addFieldOwners" false) (mem "astTypeFreshTbl" false) (mem "builtinClassesGo" false) (mem "builtinClassesOf" false) (mem "declEnvSeedDataUniverse" false) (mem "ifaceMethodSchemeRows" false) (mem "methodContexts" false) (mem "importerDefiners" false) (mem "isAliasDecl" false) (mem "withDeclaredKinds" false) (mem "loadDataUniverse" false) (mem "recordDeclKinds" false) (mem "registerAllData" false) (mem "registerAllDataScoped" false) (mem "registerData" false) (mem "rejectCyclicAliases" false) (mem "numLitRowIn" false) (mem "sigToScheme" false))))
(DUse false (UseGroup ("types" "tc_scope") ((mem "withoutAliasRows" false) (mem "isAliasRowName" false) (mem "aliasConstraintEntries" false) (mem "aliasMethodSpellings" false) (mem "aliasQualifiedMethodEntries" false) (mem "annotateImportedMethodRows" false) (mem "declCtorNamed" false) (mem "importedMemberBindingNames" false) (mem "insertCtorPop" false) (mem "insertRecordPop" false) (mem "nameableIfaceMethodSet" false) (mem "nameableIfaceRows" false) (mem "reportAmbiguousImportsIn" false) (mem "resolveMemberRows" false) (mem "schemeOblEntriesFor" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "dedupI" false) (mem "groupArgUnboundIds" false) (mem "monoScheme" false) (mem "monoUnboundIds" false) (mem "monoVarCells" false) (mem "schemeMono" false) (mem "tconBuiltin" false) (mem "testExpectation" false) (mem "tyvarId" false) (mem "unquantifiedAuthIds" false) (mem "unquantifiedRowIds" false) (mem "effectCells" false) (mem "substMono" false) (mem "schemeIds" false) (mem "effectRoots" false) (mem "authIdsIn" false) (mem "loneAuthIds" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "contains" false) (mem "dedupBy" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "orElseOpt" false) (mem "reverseL" false) (mem "zipL" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("types" "tc_occurrence") ((mem "argDispatchIndicesById" false))))
(DUse false (UseGroup ("types" "stored_reads") ((mem "valueOwner" false))))
(DUse false (UseGroup ("types" "tc_init") ((mem "InitInputs" true) (mem "StoredFacts" false) (mem "InitViolation" true) (mem "aliasImports" false) (mem "bindsValue" false) (mem "initInputsAt" false) (mem "initOrder" false) (mem "initRulesAndOrder" false) (mem "initValueGraphOf" false) (mem "narrowSolvedSites" false) (mem "narrowablePart" false) (mem "storeRowsOf" false) (mem "storedDefsOf" false) (mem "storedFactsAt" false))))
(DUse false (UseGroup ("types" "value_main") ((mem "MainSpelling" true) (mem "definesTopMain" false) (mem "mainUseSite" false) (mem "mainUsedMsg" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "equateGoalIndices" false) (mem "returnPosMethodNames" false) (mem "goalsMark" false) (mem "goalsSince" false) (mem "goalWindowOf" false) (mem "improveByUniqueImpl" false) (mem "outerRigidIds" false) (mem "refileDeterminedRows" false) (mem "settleDeterminedReads" false) (mem "uOblArgs" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "authvarId" false) (mem "authVars" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DUse false (UseGroup ("types" "tc_carried") ((mem "goalRoles" false) (mem "goalsReachingOut" false) (mem "quantifyStatedContext" false) (mem "suppliedByContext" false))))
(DUse false (UseGroup ("types" "tc_effects") ((mem "DeclaredBy" true) (mem "DeclaredContract" true) (mem "beginEffectContract" false) (mem "beginEffectSummaryScope" false) (mem "borrowedEffectCells" false) (mem "checkEffectEscape" false) (mem "checkUndeterminedRetEffVars" false) (mem "closeModuleRows" false) (mem "finishEffectContract" false) (mem "holdDeclared" false) (mem "releaseDeclared" false) (mem "finishEffectSummaryScopeKeeping" false) (mem "flushPendingEscapes" false) (mem "freshEffectSummary" false) (mem "memberEffectRoots" false) (mem "reportEffectSummaryFailures" false))))
(DUse false (UseGroup ("types" "tc_grants") ((mem "clausesOf" false) (mem "recordForcedBound" false) (mem "recordForcedFileBound" false) (mem "recordMethodGrants" false) (mem "recordTopGrants" false) (mem "settleModuleFileBounds" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "mctxAtIfSome" false) (mem "callUOblsWindow" false) (mem "checkRunResidue" false) (mem "currentScopeStore" false) (mem "dynAtIfSome" false) (mem "dynJudging" false) (mem "envAtIfSome" false) (mem "freshModuleCtx" false) (mem "mctxAt" false) (mem "plainModuleSeed" false) (mem "seedCheckRunOver" false) (mem "wMark" false) (mem "wWindow" false))))
(DUse false (UseGroup ("frontend" "exhaust") ((mem "OracleAcc" false))))
(DUse false (UseGroup ("types" "tc_solve_check") ((mem "callOblsWindow" false) (mem "checkCallObligationsU" false) (mem "checkWrittenContext" false) (mem "defaultLiveNumRoots" false) (mem "gateRefutesSigned" false) (mem "declaredPredicateSlots" false) (mem "withKnownSupers" false) (mem "finalizeNumBoundary" false) (mem "numGoalsByVar" false) (mem "funSlotTableAfterPass" false) (mem "idSetOf" false) (mem "numConstrainedIds" false) (mem "registerConstraintRegs" false) (mem "registerInferredConstraints" false) (mem "rejectUndeterminedVectors" false) (mem "rejectUnsuppliedCalls" false) (mem "rejectWithheldAmbiguity" false) (mem "setModulePredicateSlots" false) (mem "settleWrittenGoals" false) (mem "tiedSurvivors" false) (mem "undeterminedVectorVerdict" false))))
(DUse false (UseGroup ("types" "tc_global") ((mem "calleeNumObls" false) (mem "checkCoherence" false) (mem "checkGradedImplHeads" false) (mem "checkImplCompletenessMap" false) (mem "checkPhantomMethods" false) (mem "checkSuperImpls" false) (mem "inferDefaultBodies" false) (mem "inferUserImplBodies" false) (mem "numCallObls" false))))
(DUse false (UseGroup ("types" "tc_stamp") ((mem "InitStep" false) (mem "drainStampQueueArming" false) (mem "enqueueStampCtx" false))))
(DUse false (UseGroup ("types" "tc_error_causes") ((mem "importedInt" false) (mem "reportsByCause" false))))
(DUse false (UseGroup ("types" "tc_lambda_hint") ((mem "lambdaParamHelps" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "openScope" false) (mem "captureScope" false) (mem "closeScope" false) (mem "enterLevel" false) (mem "exitLevel" false) (mem "freshVar" false) (mem "generalize" false) (mem "isPoisoned" false) (mem "lookupSchemeObls" false) (mem "qualConstraintKey" false) (mem "resolvePendingJoins" false) (mem "rowInto" false) (mem "settleFieldReads" false) (mem "settlePatLitsDeclared" false) (mem "unify" false) (mem "unifyIn" false) (mem "unifyInto" false) (mem "widenOpenedFor" false) (mem "bindRow" false) (mem "freshEffvar" false) (mem "producedSlotCovariants" false) (mem "refusedVar" false))))
(DUse false (UseGroup ("types" "tc_decls_types") ((mem "checkDeclaredKinds" false) (mem "checkImplOrphans" false) (mem "implHeadStands" false) (mem "kindScopeOf" false) (mem "checkDeclAuthorityUses" false) (mem "checkEffectParams" false) (mem "checkExternAliases" false) (mem "refuseBinderRow" false))))
(DUse false (UseGroup ("types" "tc_infer") ((mem "checkDeferredMatches" false) (mem "checkFixedWidthLiterals" false) (mem "settleIndexDiscards" false) (mem "checkWideLiterals" false) (mem "contractBinding" false) (mem "declareRigidVars" false) (mem "inferExpected" false) (mem "inferMemberClauses" false) (mem "preunifySigsEx" false) (mem "valueSpanLoc" false))))
(DUse false (UseGroup ("types" "tc_groups") ((mem "GoalMarks" true) (mem "checkLetRecDecls" false) (mem "checkRecursiveValue" false) (mem "checkSigsEscaped" false) (mem "checkSigsFixedByExpansive" false) (mem "checkSigsOverExpansive" false) (mem "checkSigsTooGeneral" false) (mem "publishContracts" false) (mem "standingSignatures" false) (mem "declRefNames" false) (mem "depGraphMap" false) (mem "groupCallGoals" false) (mem "groupClauses" false) (mem "groupNames" false) (mem "isLetrecGroup" false) (mem "isSyntacticLambda" false) (mem "memberForce" false) (mem "memberVerdicts" false) (mem "determineGoals" false) (mem "nestedRequireGoals" false) (mem "contextualMembers" false) (mem "quantifiableAuthorities" false) (mem "registerSchemeObligations" false) (mem "quantifyGoalVars" false) (mem "sccProtectedSignatureIds" false) (mem "sccSchemes" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "cyclicSuperIfaceMsg" false) (mem "cyclicValueHelp" false) (mem "cyclicValueMsg" false) (mem "openExportHelp" false) (mem "openExportMsg" false) (mem "ordinalSentinelMsg" false) (mem "topLevelEffectMsg" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" true) (mem "EffRow" true) (mem "Effvar" true) (mem "builtinLabel" false) (mem "effrowNorm" false) (mem "effvarId" false) (mem "pureRow" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "exprSpanLoc" false) (mem "joinLocs" false) (mem "moduleAliases" false))))
(DUse false (UseGroup ("types" "tc_foreign") ((mem "claimSymbols" false) (mem "directExternSigs" false) (mem "externDecls" false) (mem "foreignSymbolsOf" false) (mem "ffiCheckExternsCrossable" false) (mem "ffiCheckExternsLabelled" false) (mem "ffiCheckExternSymbols" false) (mem "ffiStampMode" false) (mem "nonGeneratedExternDecls" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "firstExprLoc" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "stampDeclWith" false) (mem "stampTopScope" false))))
(DUse false (UseGroup ("types" "iface_spelling") ((mem "usePathsOf" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "head" false) (mem "last" false) (mem "partition" false) (mem "take" false) (mem "updateAt" false))))
(DUse false (UseGroup ("string") ((mem "splitOnce" false) (mem "stripPrefix" false))))
(DUse false (UseGroup ("types" "effect_bindings") ((mem "newBindingSummary" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "leavingSaidErrors" false) (mem "pushTypeError" false) (mem "pushTypeErrorAt" false) (mem "pushTypeErrorHelpFixAt" false) (mem "pushTypeErrorOnce" false) (mem "typeScopeIn" false))))
(DUse false (UseGroup ("types" "tc_elab") ((mem "selfDeclArities" false) (mem "selfDeclMask" false))))
(DUse false (UseGroup ("types" "tc_pat") ((mem "recordBinderType" false) (mem "recordHoverBinder" false) (mem "settleDeferredPatLits" false))))
(DUse false (UseGroup ("types" "tc_infer_records") ((mem "recordFieldNames" false))))
(DUse false (UseGroup ("types" "invocation_basis") ((mem "recordInvocationView" false))))
(DUse false (UseGroup ("types" "tc_decls_variance") ((mem "seedParamPolarityFixpointScoped" false))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "carriedRows" false) (mem "explicitOverWild" false) (mem "exportedValueNames" false) (mem "namesWritten" false) (mem "pubUsePaths" false) (mem "useModId" false) (mem "writtenImportsOf" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DUse false (UseAlias ("types" "effect_solver") "EffectSolver"))
(DUse false (UseAlias ("types" "scopes") "Scopes"))
(DTypeSig false "graphMarksNow" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Unit") (TyCon "GraphMarks"))))
(DFunDef false "graphMarksNow" ((PVar "gctx") PWild) (ERecordCreate "GraphMarks" ((fa "mGoals" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "goalsN") "value")) (fa "mNumlit" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "numlitN") "value")))))
(DTypeSig false "recordModuleStart" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "recordModuleStart" ((PVar "gctx") (PVar "mid")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "moduleRanges")) (EBinOp "::" (ETuple (EVar "mid") (EApp (EApp (EVar "graphMarksNow") (EVar "gctx")) (ELit LUnit))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "moduleRanges") "value"))))
(DTypeSig false "mapLocalSchemes" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "LocalBinder")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "mapLocalSchemes" ((PVar "mctx")) (EApp (EVar "map") (ELam ((PVar "b")) (ETuple (EFieldAccess (EVar "b") "lbName") (ERecordCreate "PubScheme" ((fa "psScheme" (EApp (EApp (EVar "generalize") (EVar "mctx")) (EFieldAccess (EVar "b") "lbMono"))) (fa "psContext" (EFieldAccess (EVar "b") "lbContext")))) (EFieldAccess (EVar "b") "lbLoc")))))
(DTypeSig false "seedBuiltinClasses" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit")))))
(DFunDef false "seedBuiltinClasses" ((PVar "gctx") (PVar "mid") (PVar "prog")) (EIf (EBinOp "==" (EVar "mid") (EVar "preludeModuleId")) (EBlock (DoLet false false (PVar "seeded") (EApp (EVar "builtinClassesOf") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "builtinClassesRef")) (EVariantUpdate "BuiltinClasses" (EVar "seeded") ((fa "bcPreludeSeeded" (EApp (EVar "isNonEmptyL") (EVar "prog")))))))) (EIf (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "builtinClassesRef") "value") "bcPreludeSeeded") (ELit LUnit) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "builtinClassesRef")) (EApp (EApp (EVar "builtinClassesGo") (EVar "prog")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "builtinClassesRef") "value"))))))
(DTypeSig false "recordTopBinderTypes" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Scheme")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit")))))
(DFunDef false "recordTopBinderTypes" ((PVar "gctx") (PVar "schemes") (PVar "decls")) (EBlock (DoLet false false (PVar "signed") (EApp (EApp (EVar "signedTopNames") (EVar "decls")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EApp (EVar "recordTopDeclBinderTypes") (EVar "gctx")) (EVar "schemes")) (EVar "signed"))) (EVar "decls")))))
(DTypeSig false "signedTopNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "signedTopNames" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "signedTopNames" ((PCons (PCon "DTypeSig" PWild (PVar "n") PWild PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "signedTopNames") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "acc"))))
(DFunDef false "signedTopNames" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "signedTopNames") (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "acc")))
(DFunDef false "signedTopNames" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "signedTopNames") (EVar "rest")) (EVar "acc")))
(DTypeSig false "recordTopDeclBinderTypes" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Scheme")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Decl") (TyCon "Unit"))))))
(DFunDef false "recordTopDeclBinderTypes" ((PVar "gctx") (PVar "schemes") (PVar "signed") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "DFunDef" PWild (PVar "n") (PVar "ps") PWild PWild (PVar "bid"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordTopFunBinderType") (EVar "gctx")) (EVar "schemes")) (EVar "signed")) (EVar "n")) (EVar "bid")) (EApp (EVar "listLen") (EVar "ps")))) (clause ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "b")) (EMatch (EVar "b") (arm (PCon "LetBind" (PVar "n") (PVar "clauses") PWild (PVar "bid")) () (EMatch (EVar "clauses") (arm (PCons (PCon "FunClause" (PVar "ps") PWild) PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordTopFunBinderType") (EVar "gctx")) (EVar "schemes")) (EVar "signed")) (EVar "n")) (EVar "bid")) (EApp (EVar "listLen") (EVar "ps")))) (arm (PList) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordTopFunBinderType") (EVar "gctx")) (EVar "schemes")) (EVar "signed")) (EVar "n")) (EVar "bid")) (ELit (LInt 0))))))))) (ELit LUnit)) (EVar "binds"))) (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause (PWild) (ELit LUnit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "recordTopFunBinderType" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Scheme")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyFun (TyCon "Int") (TyCon "Unit"))))))))
(DFunDef false "recordTopFunBinderType" ((PVar "gctx") (PVar "schemes") (PVar "signed") (PVar "n") (PVar "bid") (PVar "arity")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "schemes")) (arm (PCon "Some" (PVar "sch")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordBinderType") (EVar "gctx")) (EVar "bid")) (EVar "n")) (EApp (EVar "schemeMono") (EVar "sch"))) (EApp (EVar "Some") (EVar "arity"))) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "signed")))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "checkInterfaceCycles" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "checkInterfaceCycles" (PWild PWild (PVar "ce") PWild) (EIf (EFieldAccess (EVar "ce") "ceAcyclic") (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "checkInterfaceCycles" ((PVar "mctx") (PVar "prog") (PVar "ce") (PVar "cur")) (EBlock (DoLet false false (PVar "done") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "envs") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value")) (DoLet false false (PVar "closure") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EFieldAccess (EVar "envs") "deReach")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "row")) (EIf (EApp (EApp (EApp (EVar "ceRowInClosure") (EVar "closure")) (EVar "cur")) (EVar "row")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkOneIfaceCycle") (EVar "mctx")) (EVar "prog")) (EVar "ce")) (EVar "cur")) (EVar "done")) (EVar "row")) (ELit LUnit)))) (EApp (EApp (EVar "ceRowsVisibleAt") (EVar "cur")) (EVar "ce"))))))
(DTypeSig false "ceRowInClosure" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Int") (TyFun (TyCon "CeRow") (TyCon "Bool")))))
(DFunDef false "ceRowInClosure" ((PVar "closure") (PVar "cur") (PVar "row")) (EBinOp "||" (EBinOp "==" (EApp (EVar "ceRowOrd") (EVar "row")) (EVar "cur")) (EMatch (EFieldAccess (EApp (EVar "ceRowIface") (EVar "row")) "irOrigin") (arm (PCon "OriginModule" (PVar "owner")) () (EApp (EApp (EVar "omHasKey") (EVar "owner")) (EVar "closure"))) (arm PWild () (EVar "True")))))
(DTypeSig false "runFinalChecks" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ClassEnv") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "ImplEnv") (TyFun (TyCon "ImplEnv") (TyFun (TyCon "Int") (TyCon "Unit"))))))))))
(DFunDef false "runFinalChecks" ((PVar "mctx") (PVar "mid") (PVar "cohDecls") (PVar "ownCe") (PVar "cycCe") (PVar "cohIe") (PVar "cycIe") (PVar "cur")) (EBlock (DoExpr (EApp (EApp (EVar "ordinalSentinelGuard") (EVar "mctx")) (EVar "cur"))) (DoExpr (EApp (EApp (EApp (EVar "checkCoherence") (EVar "mctx")) (EVar "cohIe")) (EVar "cur"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkImplOrphans") (EVar "mctx")) (EVar "mid")) (EVar "cohIe")) (EVar "cur"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkInterfaceCycles") (EVar "mctx")) (EVar "cohDecls")) (EVar "cycCe")) (EVar "cur"))) (DoExpr (EApp (EApp (EApp (EVar "checkPhantomMethods") (EVar "mctx")) (EVar "ownCe")) (EVar "cur"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "checkSuperImpls") (EVar "mctx")) (EVar "cohDecls")) (EVar "cycCe")) (EVar "cycIe")) (EVar "cur")))))
(DTypeSig false "ordinalSentinelGuard" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "ordinalSentinelGuard" ((PVar "mctx") (PVar "cur")) (EIf (EApp (EVar "ordinalIsSentinel") (EVar "cur")) (EApp (EApp (EApp (EVar "pushTypeErrorOnce") (EVar "mctx")) (EVar "TInternalOrdinal")) (EVar "ordinalSentinelMsg")) (EIf (EVar "otherwise") (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ordinalIsSentinel" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "ordinalIsSentinel" ((PVar "cur")) (EBinOp "<" (EVar "cur") (ELit (LInt 0))))
(DTypeSig false "checkOneIfaceCycle" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyCon "CeRow") (TyCon "Unit"))))))))
(DFunDef false "checkOneIfaceCycle" ((PVar "mctx") (PVar "prog") (PVar "ce") (PVar "cur") (PVar "done") (PVar "row")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "ceRowDoneKey") (EVar "row"))) (EUnOp "!" (EVar "done")))) (EApp (EApp (EVar "each") (EApp (EApp (EVar "pushTypeError") (EApp (EApp (EVar "mctxAt") (EApp (EApp (EApp (EApp (EVar "cycleReportLoc") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deReach")) (EVar "prog")) (EVar "cur")) (EVar "row"))) (EVar "mctx"))) (EVar "TCyclicSuperinterface"))) (EApp (EApp (EApp (EApp (EApp (EVar "ifaceDfsCycle") (EVar "ce")) (EVar "cur")) (EVar "done")) (EApp (EApp (EVar "onPath") (EVar "row")) (EVar "emptyCyclePath"))) (EVar "row"))) (ELit LUnit)))
(DTypeSig false "cycleReportLoc" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyFun (TyCon "CeRow") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "cycleReportLoc" ((PVar "reach") (PVar "prog") (PVar "cur") (PVar "row")) (EIf (EBinOp "==" (EApp (EVar "ceRowOrd") (EVar "row")) (EVar "cur")) (EApp (EVar "ceRowLoc") (EVar "row")) (EIf (EVar "otherwise") (EMatch (EFieldAccess (EApp (EVar "ceRowIface") (EVar "row")) "irOrigin") (arm (PCon "OriginModule" (PVar "owner")) () (EApp (EApp (EApp (EVar "importLocFor") (EVar "reach")) (EVar "prog")) (EVar "owner"))) (arm PWild () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DData Private "CyclePath" () ((variant "CyclePath" (ConPos (TyApp (TyCon "List") (TyCon "CeRow")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))) ())
(DTypeSig false "emptyCyclePath" (TyCon "CyclePath"))
(DFunDef false "emptyCyclePath" () (EApp (EApp (EVar "CyclePath") (EListLit)) (EVar "omEmpty")))
(DTypeSig false "onPath" (TyFun (TyCon "CeRow") (TyFun (TyCon "CyclePath") (TyCon "CyclePath"))))
(DFunDef false "onPath" ((PVar "row") (PCon "CyclePath" (PVar "rows") (PVar "keys"))) (EApp (EApp (EVar "CyclePath") (EBinOp "::" (EVar "row") (EVar "rows"))) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "ceRowDoneKey") (EVar "row"))) (ELit LUnit)) (EVar "keys"))))
(DTypeSig false "ifaceDfsCycle" (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyCon "CyclePath") (TyFun (TyCon "CeRow") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "ifaceDfsCycle" ((PVar "ce") (PVar "cur") (PVar "done") (PVar "path") (PVar "current")) (EBlock (DoLet false false (PVar "msgs") (EApp (EApp (EApp (EApp (EApp (EVar "ifaceDfsCycleSupers") (EVar "ce")) (EVar "cur")) (EVar "done")) (EVar "path")) (EApp (EVar "ceRowSupers") (EVar "current")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "done")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "ceRowDoneKey") (EVar "current"))) (ELit LUnit)) (EUnOp "!" (EVar "done"))))) (DoExpr (EVar "msgs"))))
(DTypeSig false "ifaceDfsCycleSupers" (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyCon "CyclePath") (TyFun (TyApp (TyCon "List") (TyCon "Super")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "ifaceDfsCycleSupers" ((PVar "ce") (PVar "cur") (PVar "done") (PVar "path") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PRec "Super" ((rf "superHead" (PVar "superName")) (rf "superOrigin" (PVar "so"))) false) (PVar "rest"))) (EBlock (DoLet false false (PVar "msgs1") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ifaceDfsCycleOneSuper") (EVar "ce")) (EVar "cur")) (EVar "done")) (EVar "path")) (EVar "so")) (EVar "superName"))) (DoExpr (EBinOp "++" (EVar "msgs1") (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "ifaceDfsCycleOneSuper" (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyCon "CyclePath") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "ifaceDfsCycleOneSuper" ((PVar "ce") (PVar "cur") (PVar "done") (PVar "path") (PVar "so") (PVar "superName")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EVar "so")) (EVar "superName")))) (DoLet false false (PVar "rendered") (EApp (EVar "regKeyRender") (EVar "key"))) (DoLet false false (PCon "CyclePath" (PVar "rows") (PVar "keys")) (EVar "path")) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "rendered")) (EVar "keys")) (EListLit (EApp (EVar "cyclicSuperIfaceMsg") (EBinOp "++" (EApp (EApp (EVar "map") (EVar "ceRowIfaceName")) (EApp (EVar "reverseL") (EVar "rows"))) (EListLit (EVar "superName"))))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "rendered")) (EUnOp "!" (EVar "done"))) (EListLit) (EMatch (EApp (EApp (EApp (EVar "ceLookupAt") (EVar "key")) (EVar "cur")) (EVar "ce")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "r")) () (EApp (EApp (EApp (EApp (EApp (EVar "ifaceDfsCycle") (EVar "ce")) (EVar "cur")) (EVar "done")) (EApp (EApp (EVar "onPath") (EVar "r")) (EVar "path"))) (EVar "r")))))))))
(DTypeSig false "growMethodRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "MethodSchemeRow")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "MethodRowUniverse"))))))
(DFunDef false "growMethodRows" ((PVar "mctx") (PVar "prior") (PVar "own") (PVar "prog")) (EBlock (DoLet false false (PVar "read") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "universeMethodRowsRef") "value")) (DoLet false false (PVar "unread") (EApp (EApp (EApp (EVar "unreadInterfaces") (EFieldAccess (EVar "read") "mruIfaces")) (EVar "prior")) (EListLit))) (DoLet false false (PVar "withPrior") (EIf (EApp (EVar "isEmptyL") (EVar "unread")) (EVar "read") (EApp (EApp (EApp (EVar "withDeclaredKinds") (EVar "mctx")) (EVar "prior")) (ELam (PWild) (EApp (EApp (EVar "leavingSaidErrors") (EVar "mctx")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "addMethodRows") (EVar "mctx")) (EVar "unread")) (EApp (EApp (EVar "ifaceMethodSchemeRows") (EVar "mctx")) (EVar "unread"))) (EVar "read")))))))) (DoLet false false (PVar "grown") (EApp (EApp (EApp (EApp (EVar "addMethodRows") (EVar "mctx")) (EVar "prog")) (EVar "own")) (EVar "withPrior"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "universeMethodRowsRef")) (EVar "grown"))) (DoExpr (EVar "grown"))))
(DTypeSig false "unreadInterfaces" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "unreadInterfaces" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "unreadInterfaces" ((PVar "seen") (PCons (PVar "d") (PVar "rest")) (PVar "acc")) (EMatch (EApp (EVar "ifaceReadKey") (EVar "d")) (arm (PCon "Some" (PVar "key")) ((GBool (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "seen")))) (EVar "acc")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EVar "unreadInterfaces") (EVar "seen")) (EVar "rest")) (EBinOp "::" (EVar "d") (EVar "acc")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "unreadInterfaces") (EVar "seen")) (EVar "rest")) (EVar "acc")))))
(DTypeSig false "ifaceReadKey" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "ifaceReadKey" ((PRec "DInterface" ((rf "name" None) (rf "ifaceOrigin" None)) true)) (EApp (EVar "Some") (EApp (EVar "regKeyRender") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EVar "ifaceOrigin")) (EVar "name"))))))
(DFunDef false "ifaceReadKey" (PWild) (EVar "None"))
(DTypeSig false "addMethodRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "MethodSchemeRow")) (TyFun (TyCon "MethodRowUniverse") (TyCon "MethodRowUniverse"))))))
(DFunDef false "addMethodRows" ((PVar "mctx") (PVar "decls") (PVar "rows") (PVar "known")) (ERecordCreate "MethodRowUniverse" ((fa "mruRows" (EApp (EApp (EVar "methodRowsByIdentity") (EVar "rows")) (EFieldAccess (EVar "known") "mruRows"))) (fa "mruIfaces" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterMap") (EVar "ifaceReadKey")) (EVar "decls"))) (EFieldAccess (EVar "known") "mruIfaces"))) (fa "mruSlots" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "row")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "methodSlotKey") (EFieldAccess (EVar "row") "msrIface")) (EFieldAccess (EVar "row") "msrName"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EFieldAccess (EVar "row") "msrMethodSlots")) (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "acc"))) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EApp (EVar "Some") (EFieldAccess (EVar "row") "msrMethodSlots"))) (EVar "acc"))))))) (EFieldAccess (EVar "known") "mruSlots")) (EVar "rows"))) (fa "mruNumLit" (EApp (EApp (EVar "orElse") (EFieldAccess (EVar "known") "mruNumLit")) (EApp (EApp (EVar "numLitRowIn") (EVar "mctx")) (EVar "rows")))) (fa "mruReturnPos" (EApp (EApp (EVar "omFromNames") (EApp (EVar "returnPosMethodNames") (EVar "decls"))) (EFieldAccess (EVar "known") "mruReturnPos"))))))
(DTypeSig true "checkBodyImpl" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "CheckRunSeed") (TyFun (TyCon "ModuleSeed") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyCon "ModuleBindings") (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ModuleCtx")))))))))
(DFunDef false "checkBodyImpl" ((PVar "gctx") (PVar "runSeed") (PVar "moduleSeed") (PVar "mid") (PVar "priorIfaces") (PVar "prog0")) (EBlock (DoLet false true (PVar "body") (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkBodyInRegion") (EVar "gctx")) (EVar "runSeed")) (EVar "moduleSeed")) (EVar "mid")) (EVar "priorIfaces")) (EVar "prog0")))) (DoExpr (EApp (EApp (EVar "withRegion") (EVar "CheckModuleBody")) (EVar "body")))))
(DTypeSig false "checkBodyInRegion" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "CheckRunSeed") (TyFun (TyCon "ModuleSeed") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyCon "ModuleBindings") (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ModuleCtx")))))))))
(DFunDef false "checkBodyInRegion" ((PVar "gctx") (PVar "runSeed") (PVar "moduleSeed") (PVar "mid") (PVar "priorIfaces") (PVar "prog0")) (EBlock (DoLet false false (PVar "seed") (EFieldAccess (EVar "moduleSeed") "msSchemes")) (DoLet false false (PVar "mctx") (EApp (EApp (EApp (EVar "freshModuleCtx") (EVar "gctx")) (EVar "runSeed")) (EVar "mid"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "seedOut")) (EVar "moduleSeed"))) (DoExpr (EApp (EApp (EVar "ordinalSentinelGuard") (EVar "mctx")) (EApp (EApp (EVar "declEnvsOrdOf") (EVar "mid")) (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value")))) (DoLet false false (PVar "moduleScope") (EApp (EApp (EApp (EApp (EApp (EVar "Scopes.freshScope") (EApp (EApp (EVar "currentScopeStore") (EVar "gctx")) (ELit LUnit))) (EVar "None")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "mid")) (EVar "ModuleOwner"))) (DoExpr (EApp (EApp (EVar "openScope") (EVar "mctx")) (EVar "moduleScope"))) (DoExpr (EApp (EApp (EVar "recordModuleStart") (EVar "gctx")) (EVar "mid"))) (DoExpr (EApp (EApp (EVar "reportAmbiguousImports") (EVar "mctx")) (EVar "prog0"))) (DoLet false false (PVar "prog") (EVar "prog0")) (DoLet false false (PVar "aliasSpellings") (EApp (EApp (EApp (EVar "aliasMethodSpellings") (EVar "gctx")) (EVar "mid")) (EVar "prog"))) (DoExpr (EApp (EApp (EApp (EVar "seedBuiltinClasses") (EVar "gctx")) (EVar "mid")) (EVar "prog"))) (DoLet false false (PVar "stampRes") (EBlock (DoLet false false (PTuple (PVar "top") (PVar "ids")) (EApp (EApp (EVar "stampTopScope") (EVar "mid")) (EVar "prog"))) (DoLet false false (PTuple (PVar "reference") (PVar "heads")) (EMatch (EFieldAccess (EFieldAccess (EVar "gctx") "markSetsRef") "value") (arm (PCon "Some" (PVar "ms")) () (ETuple (EApp (EFieldAccess (EVar "ms") "msReference") (EVar "mid")) (EApp (EApp (EFieldAccess (EVar "ms") "msNamespace") (EVar "mid")) (EVar "NsCtor")))) (arm (PCon "None") () (ETuple (ELam (PWild) (EVar "None")) (ELam (PWild) (EVar "None")))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "beginModuleMarking") (EVar "mctx")) (EVar "mid")) (EVar "prog")) (EVar "top")) (EVar "moduleSeed"))) (DoExpr (ETuple (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "stampDeclWith") (EVar "reference")) (EVar "heads")) (EVar "top"))) (EVar "prog")) (EVar "ids"))))) (DoLet false false (PVar "progS") (EApp (EVar "fst") (EVar "stampRes"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeDefIdsRef")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EVar "snd") (EVar "stampRes")))) (EVar "omEmpty")))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "checkEffectParams")))) (DoExpr (EApp (EApp (EVar "checkEffectParams") (EVar "mctx")) (EVar "prog"))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "checkLetRecDecls")))) (DoExpr (EApp (EApp (EVar "checkLetRecDecls") (EVar "mctx")) (EVar "prog"))) (DoExpr (EApp (EApp (EVar "appendUniverseAccums") (EVar "gctx")) (EVar "prog0"))) (DoLet false false (PVar "scopedImpls") (EBlock (DoLet false false (PVar "envs") (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value")) (DoExpr (EApp (EApp (EApp (EVar "ieScopedFor") (EVar "mid")) (EVar "envs")) (EFieldAccess (EVar "envs") "deImpls"))))) (DoLet false false (PVar "moduleImplUniv") (EApp (EVar "ieUniverse") (EVar "scopedImpls"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "residualUnivRef")) (EVar "moduleImplUniv"))) (DoLet false false (PVar "classOf") (EApp (EApp (EVar "scopeClassIn") (EVar "gctx")) (EVar "mid"))) (DoLet false true (PVar "methodBound") (ELam ((PVar "n")) (EBinOp "/=" (EApp (EVar "classOf") (EVar "n")) (EVar "ScopeValue")))) (DoLet false false (PVar "sigs") (EApp (EVar "sigsOf") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef")) (EVar "scopedImpls"))) (DoLet false false (PVar "valueBound") (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EVar "methodBound") (EVar "n"))))) (EBinOp "++" (EApp (EVar "declTopFnNames") (EVar "prog0")) (EApp (EVar "omKeys") (EFieldAccess (EVar "moduleSeed") "msImportedNames"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "standaloneValuesRef")) (EApp (EApp (EVar "namesToSet") (EVar "valueBound")) (EVar "omEmpty")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodDispatchIdxByIdRef")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "universeMethodDispatchIdxByIdRef") "value"))) (DoExpr (EApp (EApp (EVar "setFunConstraintDeclared") (EFieldAccess (EVar "mctx") "mcCells")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunConstraintDeclaredRef") "value"))) (DoExpr (EApp (EApp (EVar "setFunConstraintDeclared") (EFieldAccess (EVar "mctx") "mcCells")) (EBinOp "++" (EApp (EApp (EApp (EVar "aliasConstraintEntries") (EApp (EApp (EVar "importerDefiners") (EVar "gctx")) (EVar "mid"))) (EVar "prog")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunConstraintDeclaredQualRef") "value")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funConstraintDeclaredRef") "value")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "setModulePredicateSlots") (EVar "mctx")) (EApp (EApp (EApp (EApp (EVar "selfDeclArities") (EVar "mid")) (EVar "prog")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunPredicateSlotsQualRef") "value")) (EApp (EApp (EApp (EVar "aliasConstraintEntries") (EApp (EApp (EVar "importerDefiners") (EVar "gctx")) (EVar "mid"))) (EVar "prog")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunPredicateSlotsQualRef") "value")))) (EApp (EVar "selfDeclMask") (EVar "prog"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunPredicateSlotsRef") "value"))) (DoExpr (EApp (EApp (EVar "setFunConstraintDeclared") (EFieldAccess (EVar "mctx") "mcCells")) (EApp (EApp (EApp (EApp (EVar "selfDeclArities") (EVar "mid")) (EVar "prog")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunConstraintDeclaredQualRef") "value")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funConstraintDeclaredRef") "value")))) (DoLet false false (PVar "admitted") (EApp (EApp (EApp (EVar "importDefinersOf") (EVar "gctx")) (EVar "mid")) (EVar "prog"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentImportDefinersRef")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EVar "definerRowsOf") (EVar "admitted")))) (EVar "omEmpty")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentImportOriginsRef")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EVar "originRowsOf") (EVar "admitted")))) (EVar "omEmpty")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "importedSchemeOblsRef")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EVar "importedSchemeOblEntries") (EVar "prog")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleSchemeOblsQualRef") "value")))) (EVar "omEmpty")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodScopeCtxRef")) (EApp (EVar "Some") (ETuple (EVar "prog") (EApp (EVar "usePathsOf") (EVar "prog")) (EApp (EApp (EVar "declEnvsOrdOf") (EVar "mid")) (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodAliasEntriesRef")) (EApp (EVar "niFromPairs") (EApp (EVar "entries") (EApp (EApp (EApp (EApp (EVar "aliasQualifiedMethodEntries") (EVar "mctx")) (EVar "mid")) (EVar "prog")) (EVar "omEmpty")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasMethodOriginsRef")) (EApp (EVar "niFromPairs") (EVar "aliasSpellings")))) (DoLet false false (PVar "dataEnv") (EBlock (DoLet false false (PVar "envs") (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value")) (DoLet false false (PVar "cur") (EApp (EApp (EVar "declEnvsOrdOf") (EVar "mid")) (EVar "envs"))) (DoExpr (EApp (EApp (EVar "loadDataUniverse") (EVar "mctx")) (EVar "mid"))) (DoExpr (EApp (EApp (EApp (EVar "declEnvSeedDataUniverse") (EVar "mctx")) (EVar "mid")) (EVar "envs"))) (DoLet false false (PVar "base") (EApp (EApp (EApp (EVar "registerImportOverlay") (EApp (EApp (EVar "withCtors") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "universeCtorPop") "value"))) (EVar "prog0")) (EApp (EApp (EApp (EVar "importedCtorTypeDecls") (EVar "prog0")) (EVar "cur")) (EVar "envs")))) (DoExpr (EApp (EApp (EVar "registerAllData") (EVar "base")) (EVar "prog0"))))) (DoExpr (EApp (EVar "recordInvocationView") (EVar "dataEnv"))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "checkUndeterminedRetEffVars")))) (DoExpr (EApp (EApp (EVar "checkUndeterminedRetEffVars") (EVar "mctx")) (EVar "prog"))) (DoLet false false (PVar "kinds") (EApp (EVar "kindScopeOf") (EVar "mctx"))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "checkDeclaredKinds")))) (DoExpr (EApp (EApp (EApp (EVar "checkDeclaredKinds") (EVar "mctx")) (EVar "kinds")) (EVar "prog"))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "checkDeclAuthorityUses")))) (DoExpr (EApp (EApp (EVar "checkDeclAuthorityUses") (EVar "mctx")) (EVar "prog"))) (DoLet false false (PVar "classEnvHere") (EBlock (DoLet false false (PVar "envs") (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value")) (DoExpr (ETuple (EFieldAccess (EVar "envs") "deIfaces") (EApp (EApp (EVar "declEnvsOrdOf") (EVar "mid")) (EVar "envs")))))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "checkGradedImplHeads")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "checkGradedImplHeads") (EVar "mctx")) (EVar "kinds")) (EApp (EVar "fst") (EVar "classEnvHere"))) (EApp (EVar "snd") (EVar "classEnvHere"))) (EVar "prog"))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "rejectCyclicAliases")))) (DoExpr (EApp (EApp (EVar "rejectCyclicAliases") (EVar "mctx")) (EVar "prog"))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "checkExternAliases")))) (DoExpr (EApp (EApp (EVar "checkExternAliases") (EVar "mctx")) (EVar "prog"))) (DoLet false false (PVar "currentMethodRows") (EApp (EApp (EVar "ifaceMethodSchemeRows") (EVar "mctx")) (EVar "prog"))) (DoExpr (EApp (EApp (EVar "recordMethodGrants") (EVar "gctx")) (EVar "currentMethodRows"))) (DoLet false false (PVar "visibleMethodRows") (EApp (EApp (EApp (EVar "option") (EVar "emptyMethodRowUniverse")) (ELam ((PVar "prior")) (EApp (EApp (EApp (EApp (EVar "growMethodRows") (EVar "mctx")) (EVar "prior")) (EVar "currentMethodRows")) (EVar "prog")))) (EVar "priorIfaces"))) (DoLet false false (PVar "externS") (EApp (EApp (EVar "userExternSchemes") (EVar "mctx")) (EVar "prog"))) (DoLet false false (PVar "globalS") (EBinOp "++" (EApp (EVar "legacyMethodSchemes") (EVar "currentMethodRows")) (EVar "externS"))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "ffiCheckExterns")))) (DoExpr (EApp (EApp (EApp (EVar "ffiCheckExternsCrossable") (EVar "mctx")) (EApp (EApp (EVar "ffiStampMode") (EVar "gctx")) (EVar "mid"))) (EVar "prog"))) (DoExpr (EApp (EApp (EApp (EVar "ffiCheckExternsLabelled") (EVar "mctx")) (EApp (EApp (EVar "ffiStampMode") (EVar "gctx")) (EVar "mid"))) (EVar "prog"))) (DoExpr (EApp (EApp (EApp (EVar "ffiCheckExternSymbols") (EVar "mctx")) (EApp (EApp (EVar "ffiStampMode") (EVar "gctx")) (EVar "mid"))) (EVar "prog"))) (DoLet false false (PVar "envSeed") (EApp (EApp (EVar "extendVars") (EVar "dataEnv")) (EVar "seed"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numLitFromIntAnchorRef")) (EFieldAccess (EVar "visibleMethodRows") "mruNumLit"))) (DoExpr (EApp (EApp (EApp (EVar "setMethodPredicateSlots") (EFieldAccess (EVar "mctx") "mcCells")) (EBinOp "++" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodPredicateSlotsRef") "value") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleMethodPredicateSlotsRef") "value"))) (EFieldAccess (EVar "visibleMethodRows") "mruSlots"))) (DoLet false false (PVar "envImported") (EApp (EApp (EApp (EApp (EVar "annotateImportedMethodRows") (EVar "envSeed")) (EApp (EApp (EVar "filterList") (EVar "methodBound")) (EApp (EApp (EApp (EApp (EVar "importedMethodBindingNames") (EVar "gctx")) (EVar "mid")) (EVar "prog0")) (EVar "aliasSpellings")))) (EApp (EApp (EApp (EVar "nameableIfaceMethodSet") (EVar "gctx")) (EVar "mid")) (EVar "prog0"))) (EFieldAccess (EVar "visibleMethodRows") "mruRows"))) (DoLet false false (PVar "envGlobal") (EApp (EApp (EVar "extendVars") (EApp (EApp (EVar "extendMethodRows") (EVar "envImported")) (EVar "currentMethodRows"))) (EVar "externS"))) (DoLet false false (PVar "defs") (EApp (EVar "funDefs") (EVar "progS"))) (DoLet false false (PVar "exported") (EApp (EApp (EVar "namesToSet") (EApp (EVar "exportedValueNames") (EVar "prog"))) (EVar "omEmpty"))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "processTopGroups")))) (DoLet false false (PTuple (PVar "topSchemes") (PVar "groupedOut")) (EApp (EApp (EApp (EApp (EVar "processTopGroups") (EVar "envGlobal")) (EVar "sigs")) (EVar "defs")) (EApp (EApp (EVar "groupNames") (EVar "defs")) (EVar "omEmpty")))) (DoExpr (EApp (EApp (EApp (EVar "recordTopBinderTypes") (EVar "gctx")) (EApp (EApp (EVar "omFromPairs") (EVar "topSchemes")) (EVar "omEmpty"))) (EVar "progS"))) (DoLet false false (PVar "tailEnv") (EApp (EApp (EVar "extendTermBindings") (EVar "envGlobal")) (EVar "topSchemes"))) (DoLet false false (PVar "progOut") (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "markingRef") "value") (arm (PCon "Some" (PVar "mm")) () (EApp (EApp (EApp (EApp (EVar "finishModuleMarking") (EVar "mm")) (EVar "tailEnv")) (EVar "groupedOut")) (EVar "progS"))) (arm (PCon "None") () (EVar "progS")))) (DoExpr (EApp (EApp (EVar "reportRefFaults") (EVar "mctx")) (EApp (EApp (EApp (EVar "tailRefFaults") (EApp (EVar "globalStanding") (EVar "mctx"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "markingRef") "value")) (EVar "progOut")))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "inferUserImplBodies")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "inferUserImplBodies") (EVar "tailEnv")) (EApp (EVar "fst") (EVar "classEnvHere"))) (EApp (EVar "snd") (EVar "classEnvHere"))) (EApp (EApp (EVar "filterList") (EApp (EVar "implHeadStands") (EVar "kinds"))) (EVar "progOut")))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "inferDefaultBodies")))) (DoExpr (EApp (EApp (EVar "inferDefaultBodies") (EVar "tailEnv")) (EVar "progOut"))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "inferPropBodies")))) (DoExpr (EApp (EApp (EVar "inferPropBodies") (EVar "tailEnv")) (EVar "progOut"))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "inferTestBodies")))) (DoExpr (EApp (EApp (EVar "inferTestBodies") (EVar "tailEnv")) (EVar "progOut"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "settleRoot") (EVar "tailEnv")) (EVar "exported")) (EVar "topSchemes")) (EVar "groupedOut"))) (DoExpr (EApp (EApp (EApp (EVar "closeModuleRows") (EVar "mctx")) (EVar "seed")) (EVar "topSchemes"))) (DoLet false false (PVar "publishedSchemes") (EApp (EApp (EApp (EApp (EVar "closeExports") (EVar "mctx")) (EVar "exported")) (EVar "groupedOut")) (EVar "topSchemes"))) (DoExpr (EApp (EVar "settleModuleFileBounds") (EVar "mctx"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "EffectSolver.authoritiesSettled") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries"))) (EApp (EApp (EApp (EVar "pushTypeErrorOnce") (EVar "mctx")) (EVar "TInternalRoot")) (EVar "rootUnsettledMsg")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunPredicateSlotsRef")) (EApp (EApp (EVar "funSlotTableWithout") (EApp (EVar "isAliasRowName") (EVar "prog"))) (EApp (EApp (EApp (EVar "funSlotTableAfterPass") (EVar "mctx")) (EApp (EVar "selfDeclMask") (EVar "prog"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunPredicateSlotsRef") "value"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunPredicateSlotsQualRef")) (EApp (EApp (EVar "qualPrepend") (EApp (EApp (EApp (EVar "attributeModuleEntries") (EVar "mid")) (EVar "prog")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsRef") "value"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunPredicateSlotsQualRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunConstraintDeclaredRef")) (EBinOp "++" (EApp (EApp (EVar "withoutAliasRows") (EVar "prog")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funConstraintDeclaredRef") "value")) (EApp (EApp (EVar "selfNameRows") (EVar "prog")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunConstraintDeclaredRef") "value"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunConstraintDeclaredQualRef")) (EApp (EApp (EVar "qualPrepend") (EApp (EApp (EApp (EVar "attributeModuleEntries") (EVar "mid")) (EVar "prog")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funConstraintDeclaredRef") "value"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunConstraintDeclaredQualRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleMethodPredicateSlotsRef")) (EApp (EApp (EApp (EVar "ownMethodSlotRows") (EVar "prog")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleMethodPredicateSlotsRef") "value")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodPredicateSlotsRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleMethodPredicateSlotsQualRef")) (EApp (EApp (EVar "qualPrepend") (EBinOp "++" (EApp (EApp (EVar "emptyMethodModulePredicateSlots") (EVar "mid")) (EVar "prog")) (EApp (EApp (EApp (EVar "attributeMethodModulePredicateSlots") (EVar "mid")) (EVar "prog")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodPredicateSlotsRef") "value")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleMethodPredicateSlotsQualRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleSchemeOblsQualRef")) (EApp (EApp (EVar "qualPrepend") (EApp (EApp (EApp (EApp (EVar "attributeModuleSchemeObls") (EVar "mid")) (EVar "prog")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleSchemeOblsQualRef") "value")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeObligationsRef") "value"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleSchemeOblsQualRef") "value")))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "checkImplCompletenessMap")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkImplCompletenessMap") (EVar "mctx")) (EApp (EVar "fst") (EVar "classEnvHere"))) (EApp (EVar "snd") (EVar "classEnvHere"))) (EApp (EApp (EVar "filterList") (EApp (EVar "implHeadStands") (EVar "kinds"))) (EVar "prog")))) (DoLet false false (PVar "obUniv") (EVar "moduleImplUniv")) (DoExpr (EApp (EVar "enterPass") (ELit (LString "settleWrittenGoals")))) (DoLet false false (PVar "heldWritten") (EApp (EApp (EVar "settleWrittenGoals") (EVar "mctx")) (EApp (EVar "liveIdSet") (EVar "mctx")))) (DoExpr (EApp (EApp (EVar "recordLiveRoots") (EVar "mctx")) (EVar "heldWritten"))) (DoExpr (EApp (EApp (EVar "judgeQuiescentGoals") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "refileDeterminedRows") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "checkCallObligationsU")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkCallObligationsU") (EVar "mctx")) (EVar "True")) (EVar "obUniv")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls") "items") "value"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkCallObligationsU") (EVar "mctx")) (EVar "False")) (EVar "obUniv")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls") "items") "value"))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "checkDeferredMatches")))) (DoExpr (EApp (EApp (EVar "checkDeferredMatches") (EVar "mctx")) (EApp (EVar "reverseL") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchChecksDeferred") "value")))) (DoExpr (EApp (EApp (EVar "settleIndexDiscards") (EVar "mctx")) (EVar "True"))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "checkFixedWidthLiterals")))) (DoExpr (EApp (EApp (EVar "checkFixedWidthLiterals") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitRanges") "value"))) (DoExpr (EApp (EApp (EVar "checkWideLiterals") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "wideLitRanges") "value"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "localSchemesOut")) (EApp (EApp (EVar "mapLocalSchemes") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "localBindRefs") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "ctorsOut")) (EFieldAccess (EVar "dataEnv") "teCtors"))) (DoExpr (EApp (EApp (EApp (EVar "appendDataUniverse") (EVar "mctx")) (EVar "mid")) (EVar "prog0"))) (DoLet false false (PVar "result") (ETuple (ERecordCreate "ModuleBindings" ((fa "mbSchemes" (EBinOp "++" (EVar "globalS") (EVar "publishedSchemes"))) (fa "mbStandaloneSchemes" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EVar "publishedSchemes"))) (EVar "omEmpty"))) (fa "mbMethodContexts" (EApp (EApp (EVar "methodContexts") (EVar "mctx")) (EVar "currentMethodRows"))))) (EVar "progOut") (EVar "mctx"))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "graph")))) (DoExpr (EApp (EApp (EVar "closeScope") (EVar "mctx")) (ELit LUnit))) (DoExpr (EVar "result"))))
(DTypeSig false "childScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "ScopeOwner") (TyCon "ScopeId")))))
(DFunDef false "childScope" ((PVar "mctx") (PVar "parent") (PVar "owner")) (EBlock (DoLet false false (PVar "store") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "Scopes.freshScope") (EVar "store")) (EApp (EVar "Some") (EVar "parent"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EFieldAccess (EApp (EApp (EVar "Scopes.scopeFrame") (EVar "store")) (EVar "parent")) "sfModuleId")) (EVar "owner")))))
(DTypeSig false "inferTestBodies" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "inferTestBodies" ((PVar "env") (PVar "prog")) (ELetGroup ((lgb "go" (clause ((PCon "DTest" PWild (PVar "name") PWild (PVar "body"))) (EApp (EApp (EApp (EApp (EApp (EVar "inferClosedBody") (EVar "env")) (EApp (EVar "TestOwner") (EVar "name"))) (EListLit)) (EVar "body")) (EVar "testExpectation"))) (clause (PWild) (ELit LUnit)))) (EApp (EApp (EVar "each") (EVar "go")) (EVar "prog"))))
(DTypeSig false "inferPropBodies" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "inferPropBodies" ((PVar "env") (PVar "prog")) (ELetGroup ((lgb "go" (clause ((PCon "DProp" PWild (PVar "name") (PVar "params") PWild (PVar "body"))) (EApp (EApp (EApp (EApp (EApp (EVar "inferClosedBody") (EVar "env")) (EApp (EVar "PropOwner") (EVar "name"))) (EVar "params")) (EVar "body")) (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))) (clause (PWild) (ELit LUnit)))) (EApp (EApp (EVar "each") (EVar "go")) (EVar "prog"))))
(DTypeSig false "inferClosedBody" (TyFun (TyCon "TcEnv") (TyFun (TyCon "ScopeOwner") (TyFun (TyApp (TyCon "List") (TyCon "PropParam")) (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "inferClosedBody" ((PVar "outer") (PVar "owner") (PVar "params") (PVar "body") (PVar "bodyTy")) (EBlock (DoLet false false (PVar "env") (EApp (EVar "withoutCaller") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "body"))) (EVar "outer")))) (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "local") (EApp (EApp (EVar "extendPropParams") (EVar "env")) (EVar "params"))) (DoExpr (EApp (EApp (EVar "enterLevel") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EVar "childScope") (EVar "mctx")) (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (EVar "owner"))) (DoLet false false (PVar "contract") (EApp (EApp (EVar "beginEffectContract") (EVar "mctx")) (ERecordCreate "DeclaredContract" ((fa "dclBy" (EVar "ByDeclaration")) (fa "dclScope" (EVar "scope")) (fa "dclHeads" (EListLit)) (fa "dclType" (EVar "bodyTy")) (fa "dclForce" (EVar "pureRow")) (fa "dclContext" (EListLit)))))) (DoExpr (EApp (EApp (EVar "openScope") (EVar "mctx")) (EVar "scope"))) (DoLet false false (PVar "oblMark") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls"))) (DoLet false false (PVar "callMark") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls"))) (DoLet false false (PVar "dictMark") (EApp (EApp (EVar "goalsMark") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EApp (EApp (EVar "dynAtIfSome") (EApp (EVar "valueSpanLoc") (EVar "body"))) (EFieldAccess (EVar "env") "teDyn"))) (EApp (EApp (EApp (EVar "inferExpected") (EVar "local")) (EVar "body")) (EVar "bodyTy"))) (EVar "bodyTy"))) (DoLet false false (PVar "bodyGoals") (ELam (PWild) (EBinOp "++" (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "oblMark")) (EApp (EApp (EVar "callUOblsWindow") (EVar "mctx")) (EVar "callMark"))))) (DoLet false false (PVar "outerIds") (ELam (PWild) (EApp (EApp (EApp (EVar "closedBodyRigidIds") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EApp (EVar "bodyGoals") (ELit LUnit))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "settleDeterminedReads") (EFieldAccess (EVar "env") "teDyn")) (EVar "outerIds")) (EVar "outerIds")) (EVar "bodyGoals"))) (DoExpr (EApp (EApp (EVar "settleFieldReads") (EVar "mctx")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "settleIndexDiscards") (EVar "mctx")) (EVar "False"))) (DoExpr (EApp (EApp (EVar "resolvePendingJoins") (EFieldAccess (EVar "env") "teDyn")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value"))) (DoExpr (EApp (EApp (EVar "exitLevel") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "settleClosedBody") (EVar "mctx")) (EVar "bodyTy")) (EVar "oblMark")) (EVar "callMark")) (EVar "dictMark")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EVar "enterLevel") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "finishEffectContract") (EFieldAccess (EVar "env") "teDyn")) (EVar "contract"))) (DoExpr (EApp (EApp (EVar "exitLevel") (EVar "mctx")) (ELit LUnit))))))) (DoExpr (EApp (EApp (EVar "closeScope") (EVar "mctx")) (ELit LUnit)))))
(DTypeSig false "closedBodyRigidIds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "closedBodyRigidIds" ((PVar "mctx") (PVar "level") (PVar "obls")) (EApp (EApp (EApp (EVar "outerRigidIds") (EApp (EVar "Some") (EVar "level"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph"))) (EVar "obls"))) (EVar "omEmpty")))
(DTypeSig true "settleClosedBody" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Unit") (TyCon "Unit")) (TyCon "Unit"))))))))
(DFunDef false "settleClosedBody" ((PVar "mctx") (PVar "bodyTy") (PVar "oblMark") (PVar "callMark") (PVar "dictMark") (PVar "closeEffects")) (EBlock (DoLet false false (PVar "level") (EBinOp "+" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1)))) (DoLet false false (PVar "addedObls") (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "oblMark"))) (DoLet false false (PVar "bodyObls") (EBinOp "++" (EVar "addedObls") (EApp (EApp (EVar "callUOblsWindow") (EVar "mctx")) (EVar "callMark")))) (DoLet false false (PVar "rigidIds") (EApp (EApp (EApp (EVar "closedBodyRigidIds") (EVar "mctx")) (EVar "level")) (EVar "bodyObls"))) (DoExpr (EApp (EApp (EApp (EVar "improveByUniqueImpl") (EApp (EVar "dynFor") (EVar "mctx"))) (EVar "rigidIds")) (EVar "bodyObls"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "determineGoals") (EVar "mctx")) (EVar "rigidIds")) (EListLit)) (EVar "bodyObls"))) (DoLet false false (PVar "withheld") (EApp (EApp (EVar "finalizeNumBoundary") (EApp (EVar "dynFor") (EVar "mctx"))) (ERecordCreate "NumBoundary" ((fa "nbDisposition" (EApp (EVar "NumBoundaryOwnedMethodBody") (EVar "level"))) (fa "nbMembers" (EListLit (EVar "bodyTy"))) (fa "nbSurvivingIds" (EVar "omEmpty")) (fa "nbDefaultObls" (EBinOp "++" (EVar "addedObls") (EApp (EApp (EApp (EVar "calleeNumObls") (EVar "mctx")) (EVar "callMark")) (EVar "dictMark")))) (fa "nbAmbiguityObls" (EVar "addedObls")) (fa "nbGuard" (ERecordCreate "NumGuard" ((fa "ngGoals" (EVar "bodyObls")) (fa "ngRigidIds" (EVar "rigidIds")) (fa "ngOuterBelow" (EApp (EVar "Some") (EVar "level")))))))))) (DoExpr (EApp (EApp (EApp (EVar "improveByUniqueImpl") (EApp (EVar "dynFor") (EVar "mctx"))) (EVar "rigidIds")) (EVar "bodyObls"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "determineGoals") (EVar "mctx")) (EVar "rigidIds")) (EListLit)) (EVar "bodyObls"))) (DoExpr (EApp (EVar "closeEffects") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "rejectUndeterminedVectors") (EVar "mctx")) (EVar "rigidIds")) (EVar "omEmpty")) (EVar "addedObls")) (EBinOp "++" (EApp (EApp (EVar "callUOblsWindow") (EVar "mctx")) (EVar "callMark")) (EApp (EApp (EApp (EApp (EVar "nestedRequireGoals") (EVar "mctx")) (EVar "rigidIds")) (EVar "omEmpty")) (EVar "bodyObls"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "rejectWithheldAmbiguity") (EVar "mctx")) (EVar "rigidIds")) (EVar "withheld")) (EVar "bodyObls")))))
(DTypeSig false "extendPropParams" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "PropParam")) (TyCon "TcEnv"))))
(DFunDef false "extendPropParams" ((PVar "env") (PList)) (EVar "env"))
(DFunDef false "extendPropParams" ((PVar "env") (PCons (PCon "PropParam" (PVar "x") (PVar "at") PWild (PVar "ty")) (PVar "rest"))) (EBlock (DoLet false false (PVar "mctx") (EApp (EApp (EVar "mctxAtIfSome") (EApp (EVar "Some") (EVar "at"))) (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule"))) (DoExpr (EApp (EApp (EVar "refuseBinderRow") (EVar "mctx")) (EVar "ty"))) (DoLet false false (PTuple (PVar "declared") PWild PWild) (EApp (EApp (EVar "astTypeFreshTbl") (EVar "mctx")) (EVar "ty"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "recordHoverBinder") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EApp (EVar "Some") (EVar "at"))) (EVar "declared")) (EListLit))) (DoExpr (EApp (EApp (EVar "extendPropParams") (EApp (EApp (EApp (EVar "extendLocalVar") (EVar "env")) (EVar "x")) (EApp (EVar "monoScheme") (EVar "declared")))) (EVar "rest")))))
(DTypeSig false "settleLiveGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "settleLiveGoals" ((PVar "mctx") PWild) (EBlock (DoExpr (EApp (EVar "determineLiveGoals") (EVar "mctx"))) (DoExpr (EApp (EApp (EVar "settleDeferredPatLits") (EVar "mctx")) (ELit LUnit))) (DoExpr (EIf (EApp (EVar "defaultModuleNums") (EVar "mctx")) (EApp (EVar "determineLiveGoals") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "equateGoalIndices") (EApp (EVar "dynFor") (EVar "mctx"))) (EVar "omEmpty")) (EBinOp "++" (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls") "items") "value") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls") "items") "value"))))))
(DTypeSig false "liveIdSet" (TyFun (TyCon "ModuleCtx") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "liveIdSet" ((PVar "mctx")) (EApp (EApp (EVar "idSetOf") (EApp (EApp (EVar "flatMap") (EApp (EVar "liveVarIdsOf") (EVar "mctx"))) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "liveMembersRef") "value") "lmMonos"))) (EVar "Map.empty")))
(DTypeSig false "determineLiveGoals" (TyFun (TyCon "ModuleCtx") (TyCon "Unit")))
(DFunDef false "determineLiveGoals" ((PVar "mctx")) (EBlock (DoLet false false (PVar "liveIds") (EApp (EVar "liveIdSet") (EVar "mctx"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "IdMap.isEmpty") (EVar "liveIds"))) (EBlock (DoLet false false (PVar "openIds") (ELam ((PVar "o")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))))) (DoLet false false (PVar "goals") (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "liveIds")))) (EApp (EVar "openIds") (EVar "o"))))) (EBinOp "++" (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls") "items") "value") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls") "items") "value")))) (DoLet false false (PVar "quantified") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "intToString")) (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "deferrableVarIds") "value")))) (EApp (EApp (EVar "flatMap") (EVar "openIds")) (EVar "goals"))))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "improveByUniqueImpl") (EApp (EVar "dynFor") (EVar "mctx"))) (EVar "quantified")) (EVar "goals"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "determineGoals") (EVar "mctx")) (EVar "quantified")) (EListLit)) (EVar "goals")))) (ELit LUnit)))))
(DTypeSig false "defaultModuleNums" (TyFun (TyCon "ModuleCtx") (TyCon "Bool")))
(DFunDef false "defaultModuleNums" ((PVar "mctx")) (EBlock (DoLet false false (PVar "liveIds") (EApp (EVar "liveIdSet") (EVar "mctx"))) (DoExpr (EIf (EApp (EVar "IdMap.isEmpty") (EVar "liveIds")) (EVar "False") (EBlock (DoLet false false (PVar "nums") (EApp (EApp (EVar "liveNumsOf") (EVar "mctx")) (EVar "liveIds"))) (DoLet false false (PVar "goals") (EBinOp "++" (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls") "items") "value") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls") "items") "value"))) (DoExpr (EApp (EApp (EApp (EVar "defaultLiveNumRoots") (EVar "mctx")) (EFieldAccess (EVar "nums") "lnRoots")) (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "mentionsOpen") (EVar "mctx")) (EFieldAccess (EVar "nums") "lnIds"))) (EVar "goals")))) (DoExpr (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "nums") "lnRoots"))))))))
(DData Private "LiveNums" () ((variant "LiveNums" (ConNamed (field "lnRoots" (TyApp (TyCon "List") (TyCon "Mono"))) (field "lnIds" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "lnGoals" (TyApp (TyCon "List") (TyCon "UObligation")))))) ())
(DTypeSig false "liveNumsOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyCon "LiveNums"))))
(DFunDef false "liveNumsOf" ((PVar "mctx") (PVar "liveIds")) (EBlock (DoLet false false (PVar "goals") (EBinOp "++" (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls") "items") "value") (EApp (EApp (EVar "numCallObls") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls") "items") "value")))) (DoLet false false (PVar "ids") (EApp (EVar "dedupI") (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "liveIds")))) (EApp (EVar "numConstrainedIds") (EVar "goals"))))) (DoLet false false (PVar "byVar") (EApp (EVar "numGoalsByVar") (EVar "goals"))) (DoExpr (ERecordCreate "LiveNums" ((fa "lnRoots" (EApp (EApp (EVar "filterMap") (ELam ((PVar "i")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EVar "byVar"))))) (EVar "ids"))) (fa "lnIds" (EApp (EApp (EVar "idSetOf") (EVar "ids")) (EVar "Map.empty"))) (fa "lnGoals" (EVar "goals")))))))
(DTypeSig false "mentionsOpen" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "UObligation") (TyCon "Bool")))))
(DFunDef false "mentionsOpen" ((PVar "mctx") (PVar "ids") (PVar "o")) (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "ids")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))))
(DTypeSig false "recordLiveRoots" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "WrittenContext") (TyCon "UObligation"))) (TyCon "Unit"))))
(DFunDef false "recordLiveRoots" ((PVar "mctx") (PVar "heldWritten")) (EBlock (DoLet false false (PVar "members") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "liveMembersRef") "value") "lmMonos")) (DoLet false false (PVar "liveIds") (EApp (EVar "dedupI") (EApp (EApp (EVar "flatMap") (EApp (EVar "liveVarIdsOf") (EVar "mctx"))) (EVar "members")))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "liveIds")) (EBlock (DoLet false false (PVar "nums") (EApp (EApp (EVar "liveNumsOf") (EVar "mctx")) (EApp (EApp (EVar "idSetOf") (EVar "liveIds")) (EVar "Map.empty")))) (DoLet false false (PVar "memberVars") (EApp (EVar "IdMap.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (ETuple (EApp (EVar "tyvarId") (EVar "c")) (EApp (EVar "TVar") (EVar "c"))))) (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "members"))))) (DoLet false false (PVar "g") (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "liveRoots")) (EBinOp "++" (EApp (EApp (EVar "filterMap") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EVar "memberVars")))) (EVar "liveIds")) (EFieldAccess (EFieldAccess (EVar "g") "liveRoots") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "liveGoals")) (EBinOp "++" (EApp (EVar "reverseL") (EApp (EApp (EApp (EApp (EVar "liveGoalsOf") (EVar "mctx")) (EVar "members")) (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName") (ELit (LString "Num"))) (EApp (EApp (EApp (EVar "mentionsOpen") (EVar "mctx")) (EFieldAccess (EVar "nums") "lnIds")) (EVar "o"))))) (EFieldAccess (EVar "nums") "lnGoals"))) (EVar "heldWritten"))) (EFieldAccess (EFieldAccess (EVar "g") "liveGoals") "value"))))) (ELit LUnit)))))
(DTypeSig false "liveGoalsOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "WrittenContext") (TyCon "UObligation"))) (TyApp (TyCon "List") (TyCon "LiveGoal")))))))
(DFunDef false "liveGoalsOf" ((PVar "mctx") (PVar "members") (PVar "numGoals") (PVar "heldWritten")) (EBlock (DoLet false false (PVar "mid") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (DoLet false false (PVar "owners") (EApp (EApp (EVar "memberOfIds") (EVar "mctx")) (EVar "members"))) (DoLet false false (PVar "openIds") (ELam ((PVar "o")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))))) (DoLet false false (PVar "held") (ELam ((PVar "verdict") (PVar "o")) (EApp (EApp (EVar "map") (ELam ((PVar "k")) (ERecordCreate "LiveGoal" ((fa "lgModule" (EVar "mid")) (fa "lgBinding" (EVar "k")) (fa "lgVerdict" (EVar "verdict")) (fa "lgGoal" (EVar "o")))))) (EApp (EApp (EVar "findMap") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EVar "owners")))) (EApp (EVar "openIds") (EVar "o")))))) (DoLet false false (PVar "withoutLive") (ELam ((PVar "ids") (PVar "rigidIds")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "i")) (EIf (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "owners")) (EApp (EApp (EVar "omDelete") (EApp (EVar "intToString") (EVar "i"))) (EVar "acc")) (EVar "acc")))) (EVar "rigidIds")) (EVar "ids")))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "rigidIds") (PVar "window") (PVar "o"))) (EApp (EApp (EVar "held") (EApp (EApp (EVar "HeldUndetermined") (EApp (EApp (EVar "withoutLive") (EApp (EVar "openIds") (EVar "o"))) (EVar "rigidIds"))) (EVar "window"))) (EVar "o")))) (EApp (EVar "reverseL") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "heldLiveGoalsRef") "value"))) (EApp (EApp (EVar "filterMap") (EApp (EVar "held") (EApp (EApp (EVar "HeldUndetermined") (EVar "omEmpty")) (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EListLit))))) (EVar "numGoals"))) (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "ctx") (PVar "o"))) (EApp (EApp (EVar "held") (EApp (EVar "HeldWritten") (EVar "ctx"))) (EVar "o")))) (EVar "heldWritten"))))))
(DTypeSig false "memberOfIds" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int")))))
(DFunDef false "memberOfIds" ((PVar "mctx") (PVar "members")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "fold") (ELam ((PTuple (PVar "owners") (PVar "k")) (PVar "m")) (ETuple (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "i")) (EIf (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "acc")) (EVar "acc") (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "i")) (EVar "k")) (EVar "acc"))))) (EVar "owners")) (EApp (EApp (EVar "liveVarIdsOf") (EVar "mctx")) (EVar "m"))) (EBinOp "+" (EVar "k") (ELit (LInt 1)))))) (ETuple (EVar "Map.empty") (ELit (LInt 0)))) (EVar "members"))))
(DTypeSig false "judgeQuiescentGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "judgeQuiescentGoals" ((PVar "mctx") PWild) (EBlock (DoLet false false (PVar "goals") (EApp (EVar "reverseL") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "quiescentGoalsRef") "value"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "quiescentGoalsRef")) (EListLit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "rigidIds") (PVar "window") (PVar "o"))) (EApp (EApp (EVar "each") (EApp (EApp (EApp (EApp (EVar "undeterminedVectorVerdict") (EVar "mctx")) (EVar "rigidIds")) (EVar "omEmpty")) (EVar "window"))) (EBinOp "::" (EVar "o") (EApp (EApp (EApp (EApp (EVar "nestedRequireGoals") (EVar "mctx")) (EVar "rigidIds")) (EVar "omEmpty")) (EListLit (EVar "o"))))))) (EVar "goals")))))
(DTypeSig false "noteLiveMembers" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))
(DFunDef false "noteLiveMembers" ((PVar "mctx") (PVar "monos")) (EMatch (EApp (EApp (EVar "filterList") (EApp (EVar "isLiveMember") (EVar "mctx"))) (EVar "monos")) (arm (PList) () (ELit LUnit)) (arm (PVar "open") () (EBlock (DoLet false false (PVar "live") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "liveMembersRef") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "liveMembersRef")) (ERecordUpdate (EVar "live") ((fa "lmMonos" (EBinOp "++" (EVar "open") (EFieldAccess (EVar "live") "lmMonos"))))))) (DoExpr (EApp (EApp (EVar "addLiveVars") (EVar "mctx")) (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "open"))))))))
(DTypeSig false "liveMemberIds" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "liveMemberIds" ((PVar "mctx")) (EBlock (DoLet false false (PVar "live") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "liveMembersRef") "value")) (DoExpr (EIf (EApp (EApp (EVar "anyList") (EVar "tyvarIsBound")) (EFieldAccess (EVar "live") "lmCells")) (EBlock (DoLet false false (PTuple (PVar "bound") (PVar "open")) (EApp (EApp (EVar "partition") (EVar "tyvarIsBound")) (EFieldAccess (EVar "live") "lmCells"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "liveMembersRef")) (ERecordUpdate (EVar "live") ((fa "lmCells" (EVar "open")))))) (DoExpr (EApp (EApp (EVar "addLiveVars") (EVar "mctx")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EApp (EVar "monoVarCells") (EApp (EVar "TVar") (EVar "c"))))) (EVar "bound"))))) (ELit LUnit))) (DoExpr (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "liveMembersRef") "value") "lmIds"))))
(DTypeSig false "tyvarIsBound" (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyCon "Bool")))
(DFunDef false "tyvarIsBound" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Link" PWild) () (EVar "True")) (arm (PCon "Unbound" PWild PWild) () (EVar "False"))))
(DTypeSig false "addLiveVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Tyvar"))) (TyCon "Unit"))))
(DFunDef false "addLiveVars" ((PVar "mctx") (PVar "cells")) (EBlock (DoLet false false (PVar "live") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "liveMembersRef") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "liveMembersRef")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "c")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "intToString") (EApp (EVar "tyvarId") (EVar "c")))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "key")) (EFieldAccess (EVar "acc") "lmIds")) (EApp (EVar "not") (EApp (EApp (EVar "isLiveVar") (EVar "mctx")) (EApp (EVar "tyvarId") (EVar "c"))))) (EVar "acc") (ERecordUpdate (EVar "acc") ((fa "lmCells" (EBinOp "::" (EVar "c") (EFieldAccess (EVar "acc") "lmCells"))) (fa "lmIds" (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EFieldAccess (EVar "acc") "lmIds")))))))))) (EVar "live")) (EVar "cells"))))))
(DTypeSig false "isLiveMember" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "isLiveMember" ((PVar "mctx") (PVar "m")) (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "liveVarIdsOf") (EVar "mctx")) (EVar "m"))))
(DTypeSig false "liveVarIdsOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "liveVarIdsOf" ((PVar "mctx") (PVar "m")) (EApp (EApp (EVar "filterList") (EApp (EVar "isLiveVar") (EVar "mctx"))) (EApp (EVar "monoUnboundIds") (EVar "m"))))
(DTypeSig false "isLiveVar" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isLiveVar" ((PVar "mctx") (PVar "i")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "isPoisoned") (EVar "mctx")) (EVar "i"))) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "deferrableVarIds") "value")))))
(DTypeSig false "userExternSchemes" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))
(DFunDef false "userExternSchemes" ((PVar "mctx") (PVar "decls")) (EApp (EApp (EVar "externSchemesGo") (EVar "mctx")) (EApp (EVar "nonGeneratedExternDecls") (EApp (EVar "externDecls") (EVar "decls")))))
(DTypeSig true "externSchemesGo" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))
(DFunDef false "externSchemesGo" ((PVar "mctx") (PVar "decls")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PVar "ty"))) (ETuple (EVar "n") (EApp (EApp (EVar "sigToScheme") (EVar "mctx")) (EVar "ty"))))) (EApp (EVar "directExternSigs") (EVar "decls"))))
(DTypeSig false "sigsOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty")))))
(DFunDef false "sigsOf" ((PList)) (EListLit))
(DFunDef false "sigsOf" ((PCons (PCon "DTypeSig" PWild (PVar "n") (PVar "ty") PWild) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "n") (EVar "ty")) (EApp (EVar "sigsOf") (EVar "rest"))))
(DFunDef false "sigsOf" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "sigsOf") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "sigsOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "sigsOf") (EVar "rest")))
(DTypeSig false "registerImportOverlay" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "TcEnv")))))
(DFunDef false "registerImportOverlay" ((PVar "env") (PVar "prog") (PVar "overlay")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "seedParamPolarityFixpointScoped") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "overlay")) (EVar "overlay"))) (DoLet false false (PVar "ctorPop") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph") "crossRun") "universeCtorPop") "value")) (DoLet false false (PVar "recordPop") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph") "crossRun") "universeRecordPop") "value")) (DoLet false false (PVar "served") (EApp (EApp (EVar "map") (ELam ((PVar "d")) (ETuple (EVar "d") (EApp (EApp (EApp (EVar "overlayCachedRows") (EVar "ctorPop")) (EVar "recordPop")) (EVar "d"))))) (EVar "overlay"))) (DoExpr (EApp (EApp (EVar "recordDeclKinds") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "p")) (EIf (EApp (EVar "isNone") (EApp (EVar "snd") (EVar "p"))) (EApp (EVar "Some") (EApp (EVar "fst") (EVar "p"))) (EVar "None")))) (EVar "served")))) (DoLet false false (PVar "env1") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "e") (PVar "p")) (EIf (EApp (EVar "isAliasDecl") (EApp (EVar "fst") (EVar "p"))) (EApp (EApp (EVar "registerData") (EVar "e")) (EApp (EVar "fst") (EVar "p"))) (EVar "e")))) (EVar "env")) (EVar "served"))) (DoExpr (EApp (EApp (EVar "rejectCyclicAliases") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "prog"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "e") (PVar "p")) (EMatch (EApp (EVar "snd") (EVar "p")) (arm (PCon "None") () (EIf (EApp (EVar "isAliasDecl") (EApp (EVar "fst") (EVar "p"))) (EVar "e") (EApp (EApp (EVar "registerData") (EVar "e")) (EApp (EVar "fst") (EVar "p"))))) (arm (PCon "Some" (PVar "rows")) () (EApp (EApp (EVar "registerCachedRows") (EVar "e")) (EVar "rows")))))) (EVar "env1")) (EVar "served")))))
(DData Private "ServedData" () ((variant "ServedData" (ConPos (TyCon "TyConOrigin") (TyCon "String") (TyApp (TyCon "List") (TyCon "CachedCtor"))))) ())
(DTypeSig false "overlayCachedRows" (TyFun (TyApp (TyCon "SpellingPop") (TyCon "Scheme")) (TyFun (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo")) (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "ServedData"))))))
(DFunDef false "overlayCachedRows" ((PVar "ctorPop") (PVar "recordPop") (PRec "DData" ((rf "dataName" None) (rf "dataCtors" None) (rf "dataOrigin" None)) true)) (EApp (EApp (EVar "map") (EApp (EApp (EVar "ServedData") (EVar "dataOrigin")) (EVar "dataName"))) (EApp (EApp (EApp (EApp (EVar "cachedVariantRows") (EVar "ctorPop")) (EVar "recordPop")) (EVar "dataOrigin")) (EVar "dataCtors"))))
(DFunDef false "overlayCachedRows" (PWild PWild PWild) (EVar "None"))
(DData Private "CachedCtor" () ((variant "CachedCtor" (ConPos (TyCon "String") (TyCon "Scheme") (TyApp (TyCon "Option") (TyCon "RecordInfo"))))) ())
(DTypeSig false "cachedVariantRows" (TyFun (TyApp (TyCon "SpellingPop") (TyCon "Scheme")) (TyFun (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo")) (TyFun (TyCon "TyConOrigin") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "CachedCtor"))))))))
(DFunDef false "cachedVariantRows" ((PVar "ctorPop") (PVar "recordPop") (PVar "o") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Some") (EListLit))) (clause ((PCons (PCon "Variant" (PVar "cn") (PVar "payload")) (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "o")) (EVar "cn"))) (ELam ((PVar "ident")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "spLookupIdent") (EVar "ident")) (EVar "cn")) (EVar "ctorPop"))) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "cachedRecordRow") (EVar "recordPop")) (EVar "ident")) (EVar "cn")) (EVar "payload"))) (ELam ((PVar "ri")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "go") (EVar "rest"))) (ELam ((PVar "later")) (EApp (EVar "Some") (EBinOp "::" (EApp (EApp (EApp (EVar "CachedCtor") (EVar "cn")) (EVar "s")) (EVar "ri")) (EVar "later")))))))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "cachedRecordRow" (TyFun (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo")) (TyFun (TyCon "Ident") (TyFun (TyCon "String") (TyFun (TyCon "ConPayload") (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "RecordInfo"))))))))
(DFunDef false "cachedRecordRow" ((PVar "recordPop") (PVar "ident") (PVar "cn") (PCon "ConNamed" PWild PWild)) (EApp (EApp (EVar "map") (EVar "Some")) (EApp (EApp (EApp (EVar "spLookupIdent") (EVar "ident")) (EVar "cn")) (EVar "recordPop"))))
(DFunDef false "cachedRecordRow" (PWild PWild PWild PWild) (EApp (EVar "Some") (EVar "None")))
(DTypeSig false "registerCachedRows" (TyFun (TyCon "TcEnv") (TyFun (TyCon "ServedData") (TyCon "TcEnv"))))
(DFunDef false "registerCachedRows" ((PVar "env0") (PCon "ServedData" (PVar "o") (PVar "tyName") (PVar "ctors"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "env") (PCon "CachedCtor" (PVar "cn") (PVar "s") (PVar "ri"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EApp (EApp (EVar "registerCachedRecord") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "o")) (EVar "tyName")) (EVar "cn"))) (EVar "ri"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "addCtor") (EVar "env")) (EVar "o")) (EVar "tyName")) (EVar "cn")) (EVar "s")))))) (EVar "env0")) (EVar "ctors")))
(DTypeSig false "registerCachedRecord" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyCon "Unit")))))))
(DFunDef false "registerCachedRecord" ((PVar "mctx") (PVar "o") (PVar "tyName") (PVar "key") (PVar "ri")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordPopRef")) (EApp (EApp (EApp (EApp (EApp (EVar "spInsert") (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "o")) (EVar "key"))) (EVar "key")) (EVar "tyName")) (EVar "ri")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordPopRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldOwnersRef")) (EApp (EApp (EApp (EVar "addFieldOwners") (EVar "key")) (EApp (EVar "recordFieldNames") (EVar "ri"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldOwnersRef") "value"))))))
(DTypeSig false "sigNamesToSet" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "sigNamesToSet" ((PList) (PVar "m")) (EVar "m"))
(DFunDef false "sigNamesToSet" ((PCons (PTuple (PVar "n") PWild) (PVar "rest")) (PVar "m")) (EApp (EApp (EVar "sigNamesToSet") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "m"))))
(DTypeSig false "processTopGroups" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))))))
(DFunDef false "processTopGroups" ((PVar "env") (PVar "sigs") (PVar "defs") (PVar "names")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "sigNameSetRef")) (EApp (EApp (EVar "sigNamesToSet") (EVar "sigs")) (EVar "omEmpty")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "sigTyMapRef")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EVar "sigs"))) (EVar "omEmpty")))) (DoLet false false (PVar "grouped") (EApp (EVar "groupClauses") (EVar "defs"))) (DoLet false false (PVar "deps") (EApp (EApp (EVar "depGraphMap") (EVar "names")) (EVar "grouped"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "processSCCs") (EVar "env")) (EVar "sigs")) (EVar "deps")) (EVar "grouped")) (EApp (EApp (EVar "tarjanSCCs") (EVar "names")) (EVar "deps"))))))
(DTypeSig false "settleRoot" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyCon "Unit"))))))
(DFunDef false "settleRoot" ((PVar "env") (PVar "exported") (PVar "schemes") (PVar "grouped")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoExpr (EApp (EApp (EVar "resolvePendingJoins") (EFieldAccess (EVar "env") "teDyn")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "settleFieldReads") (EVar "mctx")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "settleLiveGoals") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "contexts") (EApp (EVar "contextsHere") (EVar "mctx"))) (DoLet false false (PVar "failures") (EApp (EApp (EApp (EApp (EApp (EVar "EffectSolver.closeRootAuthorities") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef") "value")) (EApp (EVar "IdMap.unions") (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EApp (EVar "rootCellsOf") (EVar "exported")) (EVar "contexts")) (EVar "schemes"))))) (EApp (EVar "widenOpenedFor") (EVar "mctx"))) (ELam ((PVar "site")) (EFieldAccess (EVar "site") "osFn")))) (DoLet false false (PVar "unsolved") (EApp (EApp (EApp (EVar "rootCellsOf") (EVar "exported")) (EVar "contexts")) (EVar "schemes"))) (DoLet false false (PVar "unsolvedIds") (EApp (EVar "IdMap.unions") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "unsolved")))) (DoExpr (EApp (EApp (EApp (EVar "reportEffectSummaryFailures") (EVar "mctx")) (EVar "None")) (EApp (EApp (EVar "filterList") (ELam ((PVar "f")) (EApp (EVar "not") (EApp (EApp (EVar "failureMentions") (EVar "unsolvedIds")) (EVar "f"))))) (EVar "failures")))) (DoLet false false PWild (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "seen") (PVar "u")) (EApp (EApp (EApp (EApp (EApp (EVar "reportUnsolvedExport") (EVar "mctx")) (EVar "schemes")) (EVar "grouped")) (EVar "seen")) (EVar "u")))) (EVar "Map.empty")) (EVar "unsolved"))) (DoExpr (ELit LUnit))))
(DTypeSig false "rootUnsettledMsg" (TyCon "String"))
(DFunDef false "rootUnsettledMsg" () (ELit (LString "internal error: an authority obligation was left undecided when the module closed, so this check may have accepted a value outside its bound; please report this program")))
(DTypeSig false "rootCellsOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))))
(DFunDef false "rootCellsOf" ((PVar "exported") (PVar "contexts") (PVar "schemes")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "name") (PVar "scheme"))) (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EVar "heldAuthIds") (EVar "scheme")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "contexts"))))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "exported")) (EApp (EVar "not") (EApp (EVar "IdMap.isEmpty") (EVar "ids")))) (EListLit (ETuple (EVar "name") (EVar "ids"))) (EListLit)))))) (EVar "schemes")))
(DTypeSig false "heldAuthIds" (TyFun (TyCon "Scheme") (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "heldAuthIds" ((PVar "scheme") (PVar "context")) (EBlock (DoLet false false (PCon "Forall" PWild PWild (PVar "auths") PWild PWild PWild) (EVar "scheme")) (DoLet false false (PVar "below") (EApp (EApp (EVar "flatMap") (ELam ((PVar "o")) (EFieldAccess (EVar "o") "voArgs"))) (EVar "context"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "id")) (EApp (EApp (EVar "IdMap.delete") (EVar "id")) (EVar "acc")))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "arg")) (EApp (EApp (EVar "authIdsIn") (EVar "arg")) (EVar "acc")))) (EApp (EVar "unquantifiedAuthIds") (EVar "scheme"))) (EVar "below"))) (EVar "auths")))))
(DTypeSig false "failureMentions" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "SummaryFailure") (TyCon "ObligationSite")) (TyCon "Bool"))))
(DFunDef false "failureMentions" ((PVar "ids") PWild) (EIf (EApp (EVar "Map.isEmpty") (EVar "ids")) (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "failureMentions" ((PVar "ids") (PVar "failure")) (EMatch (EFieldAccess (EVar "failure") "esfAuthority") (arm (PCon "Some" (PTuple (PVar "lo") (PVar "hi"))) () (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "c"))) (EVar "ids")))) (EBinOp "++" (EApp (EVar "authVars") (EVar "lo")) (EApp (EVar "authVars") (EVar "hi"))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "reportUnsolvedExport" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyTuple (TyCon "String") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))))
(DFunDef false "reportUnsolvedExport" ((PVar "mctx") (PVar "schemes") (PVar "grouped") (PVar "seen") (PTuple (PVar "name") (PVar "ids"))) (EIf (EApp (EApp (EApp (EVar "IdMap.foldWithKey") (ELam ((PVar "acc") (PVar "id") PWild) (EBinOp "&&" (EVar "acc") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "seen"))))) (EVar "True")) (EVar "ids")) (EVar "seen") (EBlock (DoLet false false (PVar "loc") (EMatch (EApp (EApp (EVar "clausesOf") (EVar "name")) (EVar "grouped")) (arm (PCons (PTuple PWild (PVar "body")) PWild) () (EApp (EVar "firstExprLoc") (EVar "body"))) (arm (PList) () (EVar "None")))) (DoLet false false (PVar "remedy") (EMatch (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "holdsCellOf") (EVar "name")) (EVar "ids"))) (EVar "schemes")) (arm (PCons (PTuple (PVar "held") PWild) PWild) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the authority is that of the module's value `")) (EApp (EVar "$core.display") (EVar "held"))) (ELit (LString "`, so give `"))) (EApp (EVar "$core.display") (EVar "held"))) (ELit (LString "` a type signature that names it")))) (arm (PList) () (EBinOp "++" (EBinOp "++" (ELit (LString "give `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`, or the value it uses, a type signature that names the authority")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TExportUnsolvedAuthority")) (EVar "loc")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "exported binding `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` has an authority in its type that nothing in this module determines; "))) (EApp (EVar "$core.display") (EVar "remedy"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "IdMap.union") (EVar "seen")) (EVar "ids"))))))
(DTypeSig false "holdsCellOf" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyTuple (TyCon "String") (TyCon "Scheme")) (TyCon "Bool")))))
(DFunDef false "holdsCellOf" ((PVar "name") (PVar "ids") (PTuple (PVar "other") (PVar "scheme"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "other") (EVar "name")) (EApp (EVar "not") (EApp (EVar "functionScheme") (EVar "scheme")))) (EApp (EApp (EApp (EVar "IdMap.foldWithKey") (ELam ((PVar "acc") (PVar "id") PWild) (EBinOp "||" (EVar "acc") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "ids"))))) (EVar "False")) (EApp (EApp (EVar "loneAuthIds") (EApp (EVar "schemeMono") (EVar "scheme"))) (EVar "Map.empty")))))
(DTypeSig false "closeExports" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))))
(DFunDef false "closeExports" ((PVar "mctx") (PVar "exported") (PVar "grouped") (PVar "schemes")) (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "config") "value") "tcIncrements")) (EVar "schemes") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "liveIds") (EApp (EVar "liveIdSet") (EVar "mctx"))) (DoLet false false (PVar "contexts") (EApp (EVar "contextsHere") (EVar "mctx"))) (DoLet false false (PTuple (PVar "published") (PVar "fixedRows")) (EApp (EApp (EApp (EApp (EVar "closeCovariantRows") (EVar "mctx")) (EVar "exported")) (EVar "contexts")) (EVar "schemes"))) (DoLet false false (PVar "authorities") (EApp (EVar "IdMap.unions") (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EApp (EVar "rootCellsOf") (EVar "exported")) (EVar "contexts")) (EVar "published"))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "IdMap.isEmpty") (EVar "liveIds")) (EApp (EVar "IdMap.isEmpty") (EVar "fixedRows"))) (EApp (EVar "IdMap.isEmpty") (EVar "authorities"))) (EVar "published") (EBlock (DoLet false false (PVar "bindings") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "openBindingOf") (EVar "liveIds")) (EVar "fixedRows")) (EVar "contexts"))) (EVar "published"))) (DoLet false false (PVar "judged") (EApp (EApp (EVar "omDelete") (ELit (LString "main"))) (EVar "exported"))) (DoLet false false (PTuple (PVar "types") (PVar "rows")) (EApp (EApp (EApp (EApp (EVar "refuseOpen") (EVar "mctx")) (EVar "judged")) (EVar "grouped")) (EVar "bindings"))) (DoLet false false (PVar "refused") (ERecordCreate "RefusedParts" ((fa "rpTypes" (EApp (EApp (EVar "idSetOf") (EVar "types")) (EVar "Map.empty"))) (fa "rpRows" (EVar "rows")) (fa "rpAuthorities" (EVar "authorities"))))) (DoLet false true (PVar "publishedAs") (ELam ((PVar "b")) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "b") "obName") (ELit (LString "main"))) (EApp (EApp (EVar "omHasKey") (ELit (LString "main"))) (EVar "exported"))) (EApp (EApp (EApp (EVar "settledBody") (EVar "mctx")) (EVar "refused")) (EVar "b")) (EApp (EApp (EVar "quantifyingRefused") (EVar "refused")) (EVar "b"))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ETuple (EFieldAccess (EVar "b") "obName") (EApp (EVar "publishedAs") (EVar "b"))))) (EVar "bindings"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "contextsHere" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl")))))
(DFunDef false "contextsHere" ((PVar "mctx")) (EBlock (DoLet false true (PVar "own") (ELam ((PTuple (PTuple (PVar "name") (PVar "id")) (PVar "obls"))) (EIf (EBinOp "==" (EVar "id") (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (ETuple (EVar "name") (EVar "obls")))))) (DoExpr (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EVar "filterMap") (EVar "own")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeObligationsRef") "value")))) (EVar "omEmpty")))))
(DData Private "OpenBinding" () ((variant "OpenBinding" (ConNamed (field "obName" (TyCon "String")) (field "obScheme" (TyCon "Scheme")) (field "obContext" (TyApp (TyCon "List") (TyCon "VecObl"))) (field "obTypes" (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Tyvar")))) (field "obRows" (TyApp (TyCon "List") (TyCon "Int")))))) ())
(DTypeSig false "openBindingOf" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))) (TyFun (TyTuple (TyCon "String") (TyCon "Scheme")) (TyCon "OpenBinding"))))))
(DFunDef false "openBindingOf" ((PVar "liveIds") (PVar "fixedRows") (PVar "contexts") (PTuple (PVar "name") (PVar "scheme"))) (EBlock (DoLet false false (PVar "context") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "contexts")))) (DoLet false false (PVar "quantified") (EApp (EApp (EVar "idSetOf") (EApp (EVar "schemeIds") (EVar "scheme"))) (EVar "Map.empty"))) (DoLet false false (PVar "cells") (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EBinOp "::" (EApp (EVar "schemeMono") (EVar "scheme")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "o")) (EFieldAccess (EVar "o") "voArgs"))) (EVar "context"))))) (DoLet false true (PVar "isOpen") (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EApp (EVar "IdMap.has") (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "liveIds")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "quantified")))))) (DoExpr (ERecordCreate "OpenBinding" ((fa "obName" (EVar "name")) (fa "obScheme" (EVar "scheme")) (fa "obContext" (EVar "context")) (fa "obTypes" (EApp (EApp (EVar "filterList") (EVar "isOpen")) (EVar "cells"))) (fa "obRows" (EIf (EApp (EVar "IdMap.isEmpty") (EVar "fixedRows")) (EListLit) (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "fixedRows")))) (EApp (EVar "IdMap.keys") (EApp (EApp (EVar "heldRowIds") (EVar "scheme")) (EVar "context")))))))))))
(DTypeSig false "heldRowIds" (TyFun (TyCon "Scheme") (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "heldRowIds" ((PVar "scheme") (PVar "context")) (EBlock (DoLet false false (PCon "Forall" PWild (PVar "rows") PWild PWild PWild PWild) (EVar "scheme")) (DoLet false false (PVar "below") (EApp (EApp (EVar "flatMap") (ELam ((PVar "o")) (EFieldAccess (EVar "o") "voArgs"))) (EVar "context"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "id")) (EApp (EApp (EVar "IdMap.delete") (EVar "id")) (EVar "acc")))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "arg")) (EApp (EApp (EVar "effectRoots") (EVar "arg")) (EVar "acc")))) (EApp (EVar "unquantifiedRowIds") (EVar "scheme"))) (EVar "below"))) (EVar "rows")))))
(DTypeSig false "closeCovariantRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))))
(DFunDef false "closeCovariantRows" ((PVar "mctx") (PVar "exported") (PVar "contexts") (PVar "schemes")) (EBlock (DoLet false true (PVar "noteBinding") (ELam ((PVar "acc")) (ELam ((PTuple (PVar "name") (PVar "scheme"))) (EBlock (DoLet false false (PVar "context") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "contexts")))) (DoLet false false (PVar "ids") (EApp (EApp (EVar "heldRowIds") (EVar "scheme")) (EVar "context"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "exported"))) (EApp (EVar "IdMap.isEmpty") (EVar "ids"))) (EVar "acc") (EBlock (DoLet false false (PCon "Forall" PWild PWild PWild PWild (PVar "force") (PVar "mono")) (EVar "scheme")) (DoLet false true (PVar "note") (ELam ((PVar "at")) (ELam ((PVar "t")) (ELam ((PVar "rows")) (EApp (EApp (EApp (EApp (EApp (EVar "rowPositions") (EVar "mctx")) (ELam ((PVar "id")) (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "ids")))) (EVar "at")) (EVar "t")) (EVar "rows")))))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "rows") (PVar "arg")) (EApp (EApp (EApp (EVar "note") (EVar "Held")) (EVar "arg")) (EVar "rows")))) (EApp (EApp (EApp (EVar "note") (EVar "Produced")) (EApp (EVar "TEff") (EVar "force"))) (EApp (EApp (EApp (EVar "note") (EVar "Produced")) (EVar "mono")) (EVar "acc")))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "o")) (EFieldAccess (EVar "o") "voArgs"))) (EVar "context"))))))))))) (DoLet false false (PVar "held") (EApp (EApp (EApp (EVar "fold") (EVar "noteBinding")) (EVar "IdMap.empty")) (EVar "schemes"))) (DoLet false false (PTuple (PVar "free") (PVar "fixed")) (EApp (EApp (EVar "partition") (ELam ((PVar "row")) (EFieldAccess (EVar "row") "orCovariant"))) (EApp (EVar "IdMap.values") (EVar "held")))) (DoLet false false (PVar "copies") (EApp (EVar "IdMap.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "effvarId") (EFieldAccess (EVar "row") "orCell")) (EApp (EApp (EVar "freshEffvar") (EVar "mctx")) (ELit LUnit))))) (EVar "free")))) (DoLet false false (PVar "published") (EIf (EApp (EVar "isEmptyL") (EVar "free")) (EVar "schemes") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "name") (PVar "scheme"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "exported")) (ETuple (EVar "name") (EApp (EApp (EApp (EVar "quantifyingCopies") (EVar "mctx")) (EVar "copies")) (EVar "scheme"))) (ETuple (EVar "name") (EVar "scheme"))))) (EVar "schemes")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "row")) (EApp (EApp (EApp (EVar "bindRow") (EVar "mctx")) (EFieldAccess (EVar "row") "orCell")) (EVar "pureRow")))) (EVar "free"))) (DoExpr (ETuple (EVar "published") (EApp (EApp (EVar "idSetOf") (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EApp (EVar "effvarId") (EFieldAccess (EVar "row") "orCell")))) (EVar "fixed"))) (EVar "Map.empty"))))))
(DTypeSig false "quantifyingCopies" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyCon "Scheme") (TyCon "Scheme")))))
(DFunDef false "quantifyingCopies" ((PVar "mctx") (PVar "copies") (PVar "scheme")) (EBlock (DoLet false false (PCon "Forall" (PVar "ids") (PVar "rows") (PVar "auths") (PVar "residual") (PVar "force") (PVar "mono")) (EVar "scheme")) (DoLet false false (PVar "own") (EApp (EApp (EVar "filterMap") (ELam ((PVar "id")) (EApp (EApp (EVar "map") (ELam ((PVar "copy")) (ETuple (EVar "id") (EVar "copy")))) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "copies"))))) (EApp (EVar "IdMap.keys") (EApp (EApp (EVar "effectRoots") (EVar "mono")) (EVar "IdMap.empty"))))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "own")) (EVar "scheme") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EVar "ids")) (EBinOp "++" (EVar "rows") (EApp (EApp (EVar "map") (EBinOp ">>" (EVar "snd") (EVar "effvarId"))) (EVar "own")))) (EVar "auths")) (EVar "residual")) (EVar "force")) (EApp (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EListLit)) (EVar "own")) (EListLit)) (EVar "mono")))))))
(DData Private "OpenRow" () ((variant "OpenRow" (ConNamed (field "orCell" (TyApp (TyCon "Ref") (TyCon "Effvar"))) (field "orCovariant" (TyCon "Bool"))))) ())
(DData Private "Position" () ((variant "Produced" (ConPos)) (variant "Taken" (ConPos)) (variant "Held" (ConPos))) ())
(DTypeSig false "rowPositions" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyFun (TyCon "Position") (TyFun (TyCon "Mono") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "OpenRow")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "OpenRow"))))))))
(DFunDef false "rowPositions" ((PVar "mctx") (PVar "counts")) (ELetGroup ((lgb "go" (clause ((PVar "at") (PVar "t") (PVar "acc")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" (PVar "a") (PVar "row") (PVar "b")) () (EApp (EApp (EApp (EVar "go") (EVar "at")) (EVar "b")) (EApp (EApp (EApp (EVar "go") (EApp (EVar "flipped") (EVar "at"))) (EVar "a")) (EApp (EApp (EApp (EVar "noteRow") (EVar "at")) (EVar "row")) (EVar "acc"))))) (arm (PCon "TApp" (PVar "f") (PVar "a")) () (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "slotOf") (EVar "at")) (EVar "f"))) (EVar "a")) (EApp (EApp (EApp (EVar "go") (EVar "at")) (EVar "f")) (EVar "acc")))) (arm (PCon "TQual" (PVar "a") PWild) () (EApp (EApp (EApp (EVar "go") (EVar "at")) (EVar "a")) (EVar "acc"))) (arm (PCon "TEff" (PVar "row")) () (EApp (EApp (EApp (EVar "noteRow") (EVar "at")) (EVar "row")) (EVar "acc"))) (arm (POr (PCon "TVar" PWild) (PCon "TCon" PWild PWild) (PCon "TRigid" PWild) (PCon "TAuth" PWild)) () (EVar "acc"))))) (lgb "noteRow" (clause ((PVar "at") (PVar "row") (PVar "acc")) (EApp (EApp (EApp (EVar "IdMap.foldWithKey") (ELam ((PVar "m") (PVar "id") (PVar "cell")) (EIf (EApp (EVar "counts") (EVar "id")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EApp (EVar "option") (EVar "True")) (ELam ((PVar "r")) (EFieldAccess (EVar "r") "orCovariant"))) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "m")))) (DoExpr (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (ERecordCreate "OpenRow" ((fa "orCell" (EVar "cell")) (fa "orCovariant" (EBinOp "&&" (EVar "before") (EApp (EVar "isProduced") (EVar "at"))))))) (EVar "m")))) (EVar "m")))) (EVar "acc")) (EApp (EApp (EVar "effectCells") (EApp (EVar "TEff") (EVar "row"))) (EVar "IdMap.empty"))))) (lgb "slotOf" (clause ((PVar "at") (PVar "f")) (EMatch (EApp (EApp (EVar "producedSlotCovariants") (EVar "mctx")) (EVar "f")) (arm (PCons (PCon "True") PWild) () (EVar "at")) (arm PWild () (EVar "Held"))))) (lgb "flipped" (clause ((PCon "Produced")) (EVar "Taken")) (clause ((PCon "Taken")) (EVar "Produced")) (clause ((PCon "Held")) (EVar "Held"))) (lgb "isProduced" (clause ((PCon "Produced")) (EVar "True")) (clause (PWild) (EVar "False")))) (EVar "go")))
(DTypeSig false "refuseOpen" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyCon "OpenBinding")) (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))))
(DFunDef false "refuseOpen" ((PVar "mctx") (PVar "exported") (PVar "grouped") (PVar "bindings")) (EBlock (DoLet false true (PVar "first") (ELam ((PVar "idsOf")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "b")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "id")) (EApp (EApp (EApp (EApp (EVar "IdMap.insertWith") (ELam (PWild (PVar "earlier")) (EVar "earlier"))) (EVar "id")) (EVar "b")) (EVar "m")))) (EVar "acc")) (EApp (EVar "idsOf") (EVar "b"))))) (EVar "IdMap.empty")) (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EApp (EVar "not") (EApp (EApp (EVar "isFunctionBinding") (EVar "grouped")) (EFieldAccess (EVar "b") "obName"))))) (EVar "bindings"))))) (DoLet false false (PVar "typeOwners") (EApp (EVar "first") (ELam ((PVar "b")) (EApp (EApp (EVar "map") (EVar "tyvarId")) (EFieldAccess (EVar "b") "obTypes"))))) (DoLet false false (PVar "rowOwners") (EApp (EVar "first") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "obRows")))) (DoLet false true (PVar "judge") (ELam ((PTuple (PVar "types") (PVar "rows"))) (ELam ((PVar "b")) (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "isPoisoned") (EVar "mctx")) (EApp (EVar "tyvarId") (EVar "c")))))) (EFieldAccess (EVar "b") "obTypes"))) (DoLet false false (PVar "ids") (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "rows"))))) (EFieldAccess (EVar "b") "obRows"))) (DoLet false false (PVar "owner") (EMatch (EVar "cells") (arm (PCons (PVar "cell") PWild) () (EApp (EApp (EVar "IdMap.get") (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "typeOwners"))) (arm (PList) () (EApp (EApp (EVar "andThen") (EApp (EVar "head") (EVar "ids"))) (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EVar "rowOwners"))))))) (DoExpr (EIf (EBinOp "||" (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "cells")) (EApp (EVar "isEmptyL") (EVar "ids"))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "b") "obName")) (EVar "exported")))) (ETuple (EVar "types") (EVar "rows")) (EBlock (DoExpr (EIf (EApp (EVar "IdMap.isEmpty") (EApp (EApp (EVar "heldAuthIds") (EFieldAccess (EVar "b") "obScheme")) (EFieldAccess (EVar "b") "obContext"))) (EApp (EApp (EApp (EApp (EVar "reportOpenExport") (EVar "mctx")) (EVar "grouped")) (EApp (EApp (EVar "optionOr") (EVar "b")) (EVar "owner"))) (EVar "b")) (ELit LUnit))) (DoExpr (ETuple (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EVar "closeRefused") (EVar "mctx"))) (EVar "cells")) (EVar "types")) (EApp (EApp (EVar "idSetOf") (EVar "ids")) (EVar "rows"))))))))))) (DoExpr (EApp (EApp (EApp (EVar "fold") (EVar "judge")) (ETuple (EListLit) (EVar "IdMap.empty"))) (EVar "bindings")))))
(DTypeSig false "isFunctionBinding" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isFunctionBinding" ((PVar "grouped") (PVar "name")) (EApp (EApp (EVar "anyList") (ELam ((PTuple (PVar "pats") (PVar "body"))) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "pats")) (EApp (EVar "isSyntacticLambda") (EVar "body"))))) (EApp (EApp (EVar "clausesOf") (EVar "name")) (EVar "grouped"))))
(DTypeSig false "closeRefused" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "closeRefused" ((PVar "mctx") (PVar "cell")) (EMatch (EApp (EVar "normalize") (EApp (EVar "TVar") (EVar "cell"))) (arm (PCon "TVar" (PVar "root")) ((GBool (EBinOp ">=" (EApp (EVar "tyvarId") (EVar "root")) (ELit (LInt 0))))) (EBlock (DoLet false false (PVar "refused") (EApp (EVar "refusedVar") (EVar "mctx"))) (DoExpr (EApp (EApp (EApp (EVar "unify") (EVar "mctx")) (EApp (EVar "TVar") (EVar "root"))) (EVar "refused"))) (DoExpr (EApp (EVar "monoUnboundIds") (EVar "refused"))))) (arm PWild () (EListLit))))
(DData Private "RefusedParts" () ((variant "RefusedParts" (ConNamed (field "rpTypes" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "rpRows" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "rpAuthorities" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))) ())
(DTypeSig false "quantifyingRefused" (TyFun (TyCon "RefusedParts") (TyFun (TyCon "OpenBinding") (TyCon "Scheme"))))
(DFunDef false "quantifyingRefused" ((PVar "refused") (PVar "b")) (EBlock (DoLet false false (PCon "Forall" (PVar "ids") (PVar "rows") (PVar "auths") (PVar "residual") (PVar "force") (PVar "mono")) (EFieldAccess (EVar "b") "obScheme")) (DoLet false true (PVar "refusedOf") (ELam ((PVar "known")) (ELam ((PVar "held")) (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "known")))) (EVar "held"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EBinOp "++" (EVar "ids") (EApp (EVar "dedupI") (EApp (EApp (EVar "refusedOf") (EFieldAccess (EVar "refused") "rpTypes")) (EApp (EVar "monoUnboundIds") (EVar "mono")))))) (EBinOp "++" (EVar "rows") (EApp (EApp (EVar "refusedOf") (EFieldAccess (EVar "refused") "rpRows")) (EApp (EVar "IdMap.keys") (EApp (EApp (EVar "heldRowIds") (EFieldAccess (EVar "b") "obScheme")) (EFieldAccess (EVar "b") "obContext")))))) (EBinOp "++" (EVar "auths") (EApp (EApp (EVar "refusedOf") (EFieldAccess (EVar "refused") "rpAuthorities")) (EApp (EVar "IdMap.keys") (EApp (EApp (EVar "heldAuthIds") (EFieldAccess (EVar "b") "obScheme")) (EFieldAccess (EVar "b") "obContext")))))) (EVar "residual")) (EVar "force")) (EVar "mono")))))
(DTypeSig false "settledBody" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "RefusedParts") (TyFun (TyCon "OpenBinding") (TyCon "Scheme")))))
(DFunDef false "settledBody" ((PVar "mctx") (PVar "refused") (PVar "b")) (EBlock (DoLet false false (PCon "Forall" (PVar "ids") (PVar "rows") (PVar "auths") (PVar "residual") (PVar "force") (PVar "mono")) (EApp (EApp (EVar "quantifyingRefused") (EVar "refused")) (EVar "b"))) (DoLet false false (PVar "types") (EApp (EApp (EVar "map") (ELam ((PVar "cell")) (ETuple (EApp (EVar "tyvarId") (EVar "cell")) (EApp (EVar "tconBuiltin") (ELit (LString "Unit")))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "isPoisoned") (EVar "mctx")) (EApp (EVar "tyvarId") (EVar "c")))))) (EFieldAccess (EVar "b") "obTypes")))) (DoLet false false (PVar "effects") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EApp (EVar "Ref") (EApp (EApp (EVar "ELink") (ELit (LInt 0))) (EVar "pureRow")))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EFieldAccess (EVar "refused") "rpRows"))))) (EFieldAccess (EVar "b") "obRows")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EVar "ids")) (EVar "rows")) (EVar "auths")) (EVar "residual")) (EVar "force")) (EApp (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "types")) (EVar "effects")) (EListLit)) (EVar "mono"))))))
(DTypeSig false "reportOpenExport" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyCon "OpenBinding") (TyFun (TyCon "OpenBinding") (TyCon "Unit"))))))
(DFunDef false "reportOpenExport" ((PVar "mctx") (PVar "grouped") (PVar "owner") (PVar "b")) (EBlock (DoLet false false (PVar "loc") (EMatch (EApp (EApp (EVar "clausesOf") (EFieldAccess (EVar "b") "obName")) (EVar "grouped")) (arm (PCons (PTuple PWild (PVar "body")) PWild) () (EApp (EVar "firstExprLoc") (EVar "body"))) (arm (PList) () (EVar "None")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TExportOpenType")) (EVar "loc")) (EApp (EApp (EApp (EVar "openExportMsg") (EFieldAccess (EVar "b") "obName")) (EApp (EApp (EApp (EVar "withBlanks") (EVar "mctx")) (EFieldAccess (EVar "b") "obContext")) (EVar "b"))) (EFieldAccess (EVar "owner") "obName"))) (EApp (EApp (EApp (EVar "openExportHelp") (EFieldAccess (EVar "owner") "obName")) (EIf (EBinOp "==" (EFieldAccess (EVar "owner") "obName") (EFieldAccess (EVar "b") "obName")) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "withBlanks") (EVar "mctx")) (EListLit)) (EVar "owner"))))) (EApp (EVar "functionScheme") (EFieldAccess (EVar "owner") "obScheme")))) (EVar "None")))))
(DTypeSig false "withBlanks" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyFun (TyCon "OpenBinding") (TyCon "String")))))
(DFunDef false "withBlanks" ((PVar "mctx") (PVar "context") (PVar "b")) (EBlock (DoLet false false (PCon "Forall" (PVar "ids") (PVar "rows") (PVar "auths") (PVar "residual") (PVar "force") (PVar "mono")) (EFieldAccess (EVar "b") "obScheme")) (DoLet false false (PVar "types") (EApp (EApp (EVar "map") (ELam ((PVar "cell")) (ETuple (EApp (EVar "tyvarId") (EVar "cell")) (EApp (EVar "TRigid") (ELit (LString "_")))))) (EFieldAccess (EVar "b") "obTypes"))) (DoLet false false (PVar "blankRow") (EApp (EVar "Ref") (EApp (EApp (EVar "ELink") (ELit (LInt 0))) (EApp (EApp (EVar "EffRow") (EListLit (EApp (EApp (EVar "Atom") (EApp (EVar "builtinLabel") (ELit (LString "_")))) (EApp (EVar "AConst") (EVar "PUnit"))))) (EVar "None"))))) (DoLet false false (PVar "effects") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EVar "blankRow")))) (EFieldAccess (EVar "b") "obRows"))) (DoLet false false (PVar "blank") (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "types")) (EVar "effects")) (EListLit))) (DoExpr (EApp (EApp (EVar "ppSchemeCon") (EApp (EApp (EVar "map") (ELam ((PVar "o")) (ERecordUpdate (EVar "o") ((fa "voArgs" (EApp (EApp (EVar "map") (EVar "blank")) (EFieldAccess (EVar "o") "voArgs"))))))) (EVar "context"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EVar "ids")) (EVar "rows")) (EVar "auths")) (EVar "residual")) (EVar "force")) (EApp (EVar "blank") (EVar "mono")))))))
(DTypeSig false "functionScheme" (TyFun (TyCon "Scheme") (TyCon "Bool")))
(DFunDef false "functionScheme" ((PCon "Forall" PWild PWild PWild PWild PWild (PVar "mono"))) (EMatch (EApp (EVar "normalize") (EVar "mono")) (arm (PCon "TFun" PWild PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "processSCCs" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))))))))
(DFunDef false "processSCCs" ((PVar "outer") (PVar "sigs") (PVar "deps") (PVar "grouped0") (PVar "sccs")) (ELetGroup ((lgb "go" (clause (PWild (PVar "grouped") (PList)) (ETuple (EListLit) (EVar "grouped"))) (clause ((PVar "env") (PVar "grouped") (PCons (PVar "scc") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "contracted") (PVar "groups")) (EApp (EApp (EApp (EApp (EVar "bindingGroups") (EVar "env")) (EVar "deps")) (EVar "grouped")) (EVar "scc"))) (DoLet false false (PVar "marks") (EApp (EVar "goalMarks") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule"))) (DoLet false false (PTuple (PVar "env2") (PVar "schemes") (PVar "grouped2")) (EApp (EApp (EApp (EVar "goGroups") (EVar "contracted")) (EVar "grouped")) (EVar "groups"))) (DoExpr (EApp (EApp (EApp (EVar "settleAwaited") (EFieldAccess (EVar "env") "teDyn")) (EVar "marks")) (EApp (EApp (EVar "awaitedTypes") (EVar "groups")) (EVar "schemes")))) (DoLet false false (PTuple (PVar "restSchemes") (PVar "grouped3")) (EApp (EApp (EApp (EVar "go") (EVar "env2")) (EVar "grouped2")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "++" (EVar "schemes") (EVar "restSchemes")) (EVar "grouped3")))))) (lgb "goGroups" (clause ((PVar "env") (PVar "grouped") (PList)) (ETuple (EVar "env") (EListLit) (EVar "grouped"))) (clause ((PVar "env") (PVar "grouped") (PCons (PVar "group") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "env2") (PVar "schemes") (PVar "grouped2")) (EApp (EApp (EApp (EApp (EVar "processSCC") (EVar "env")) (EVar "sigs")) (EVar "grouped")) (EVar "group"))) (DoLet false false (PTuple (PVar "env3") (PVar "restSchemes") (PVar "grouped3")) (EApp (EApp (EApp (EVar "goGroups") (EVar "env2")) (EVar "grouped2")) (EVar "rest"))) (DoExpr (ETuple (EVar "env3") (EBinOp "++" (EVar "schemes") (EVar "restSchemes")) (EVar "grouped3"))))))) (EApp (EApp (EApp (EVar "go") (EVar "outer")) (EVar "grouped0")) (EVar "sccs"))))
(DData Private "BindingGroup" () ((variant "BindingGroup" (ConNamed (field "bgMembers" (TyApp (TyCon "List") (TyCon "String"))) (field "bgAwaited" (TyCon "Bool"))))) ())
(DTypeSig false "goalMarks" (TyFun (TyCon "ModuleCtx") (TyCon "GoalMarks")))
(DFunDef false "goalMarks" ((PVar "mctx")) (ERecordCreate "GoalMarks" ((fa "gmGoals" (EApp (EApp (EVar "goalsMark") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (fa "gmObls" (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls"))) (fa "gmCalls" (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls"))))))
(DTypeSig false "awaitedTypes" (TyFun (TyApp (TyCon "List") (TyCon "BindingGroup")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "awaitedTypes" ((PVar "groups") (PVar "schemes")) (EBlock (DoLet false false (PVar "awaited") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "bgMembers"))) (EApp (EApp (EVar "filterList") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "bgAwaited"))) (EVar "groups")))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "name") (PCon "Forall" PWild PWild PWild PWild PWild (PVar "t")))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "awaited")) (EApp (EVar "Some") (EVar "t")) (EVar "None")))) (EVar "schemes")))))
(DTypeSig false "settleAwaited" (TyFun (TyCon "DynCtx") (TyFun (TyCon "GoalMarks") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))
(DFunDef false "settleAwaited" ((PVar "dyn") (PVar "marks") (PVar "types")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "dyn") "dcModule")) (DoLet false false (PVar "members") (EApp (EApp (EVar "filterList") (ELam ((PVar "t")) (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "liveVarIdsOf") (EVar "mctx")) (EVar "t"))))) (EVar "types"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "members")) (EBlock (DoLet false false (PVar "liveIds") (EApp (EApp (EVar "idSetOf") (EApp (EApp (EVar "flatMap") (EApp (EVar "liveVarIdsOf") (EVar "mctx"))) (EVar "members"))) (EVar "Map.empty"))) (DoLet false false (PVar "addedObls") (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EFieldAccess (EVar "marks") "gmObls"))) (DoLet false false (PVar "goals") (EBinOp "++" (EVar "addedObls") (EApp (EApp (EVar "callUOblsWindow") (EVar "mctx")) (EFieldAccess (EVar "marks") "gmCalls")))) (DoLet false false (PVar "numObls") (EBinOp "++" (EVar "addedObls") (EApp (EApp (EApp (EVar "calleeNumObls") (EVar "mctx")) (EFieldAccess (EVar "marks") "gmCalls")) (EFieldAccess (EVar "marks") "gmGoals")))) (DoLet false false (PVar "othersIds") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "intToString")) (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "liveIds"))))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EApp (EApp (EVar "flatMap") (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph"))) (EVar "goals"))) (EApp (EVar "numConstrainedIds") (EVar "numObls")))))) (EVar "omEmpty"))) (DoLet false false (PVar "unownedIds") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "intToString")) (EApp (EVar "groupArgUnboundIds") (EVar "members")))) (EVar "othersIds"))) (DoLet false false (PVar "guard") (ERecordCreate "NumGuard" ((fa "ngGoals" (EVar "goals")) (fa "ngRigidIds" (EVar "othersIds")) (fa "ngOuterBelow" (EVar "None"))))) (DoLet false false (PVar "determine") (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EVar "improveByUniqueImpl") (EVar "dyn")) (EVar "othersIds")) (EVar "goals"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "determineGoals") (EVar "mctx")) (EVar "unownedIds")) (EListLit)) (EVar "goals")))))) (DoExpr (EApp (EVar "determine") (ELit LUnit))) (DoLet false false (PVar "withheld") (EApp (EApp (EVar "finalizeNumBoundary") (EVar "dyn")) (ERecordCreate "NumBoundary" ((fa "nbDisposition" (EApp (EVar "NumBoundaryOwnedScc") (EBinOp "+" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1))))) (fa "nbMembers" (EVar "members")) (fa "nbSurvivingIds" (EApp (EApp (EApp (EApp (EVar "tiedSurvivors") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "members")) (EVar "guard")) (EVar "othersIds"))) (fa "nbDefaultObls" (EVar "numObls")) (fa "nbAmbiguityObls" (EListLit)) (fa "nbGuard" (EVar "guard")))))) (DoExpr (EApp (EVar "determine") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "rejectWithheldAmbiguity") (EVar "mctx")) (EVar "unownedIds")) (EVar "withheld")) (EVar "goals")))) (ELit LUnit)))))
(DTypeSig false "bindingGroups" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "TcEnv") (TyApp (TyCon "List") (TyCon "BindingGroup"))))))))
(DFunDef false "bindingGroups" ((PVar "env") PWild PWild (PList (PVar "member"))) (ETuple (EVar "env") (EListLit (ERecordCreate "BindingGroup" ((fa "bgMembers" (EListLit (EVar "member"))) (fa "bgAwaited" (EVar "False")))))))
(DFunDef false "bindingGroups" ((PVar "env") (PVar "deps") (PVar "grouped") (PVar "members")) (EBlock (DoLet false false (PVar "contracts") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "memberContract") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "grouped"))) (EVar "members"))) (DoLet false false (PVar "signed") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "contracts"))) (EVar "omEmpty"))) (DoLet false false (PVar "inferred") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "signed"))))) (EVar "members"))) (EVar "omEmpty"))) (DoLet false false (PVar "edges") (ELam ((PVar "m")) (EApp (EApp (EVar "filterList") (ELam ((PVar "d")) (EApp (EApp (EVar "omHasKey") (EVar "d")) (EVar "inferred")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "deps")))))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "contracts")) (ETuple (EVar "env") (EListLit (ERecordCreate "BindingGroup" ((fa "bgMembers" (EVar "members")) (fa "bgAwaited" (EVar "False")))))) (ETuple (EApp (EApp (EVar "extendBindings") (EVar "env")) (EVar "contracts")) (EApp (EApp (EVar "map") (ELam ((PVar "group")) (ERecordCreate "BindingGroup" ((fa "bgMembers" (EVar "group")) (fa "bgAwaited" (EApp (EApp (EVar "anyList") (ELam ((PVar "m")) (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "inferred")))) (EVar "group"))))))) (EApp (EApp (EVar "tarjanSCCs") (EVar "members")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EVar "m") (EApp (EVar "edges") (EVar "m"))))) (EVar "members"))) (EVar "omEmpty")))))))))
(DTypeSig false "memberContract" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EnvBinding")))))))
(DFunDef false "memberContract" ((PVar "mctx") (PVar "grouped") (PVar "name")) (EBlock (DoLet false false (PVar "isFunction") (ELam ((PVar "clause")) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EApp (EVar "fst") (EVar "clause"))) (EApp (EVar "isSyntacticLambda") (EApp (EVar "snd") (EVar "clause")))))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigTyMapRef") "value")) (arm (PCon "Some" (PVar "ty")) ((GBool (EApp (EApp (EVar "allList") (EVar "isFunction")) (EApp (EApp (EVar "clausesOf") (EVar "name")) (EVar "grouped"))))) (EBlock (DoLet false false (PVar "binding") (EApp (EApp (EApp (EVar "contractBinding") (EVar "mctx")) (EVar "ty")) (EVar "None"))) (DoExpr (EListLit (ETuple (EVar "name") (EApp (EApp (EVar "bindingWithStandalone") (EVar "binding")) (EFieldAccess (EVar "binding") "ebValue"))))))) (arm PWild () (EListLit))))))
(DTypeSig false "processSCC" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyCon "BindingGroup") (TyTuple (TyCon "TcEnv") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))))))
(DFunDef false "processSCC" ((PVar "outer") (PVar "sigs") (PVar "grouped0") (PRec "BindingGroup" ((rf "bgMembers" (PVar "members")) (rf "bgAwaited" None)) false)) (EBlock (DoLet false false (PVar "env") (EApp (EApp (EVar "envAtIfSome") (EApp (EApp (EVar "membersSpanLoc") (EVar "grouped0")) (EVar "members"))) (EVar "outer"))) (DoLet false false (PVar "marking") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "markingRef") "value")) (DoLet false false (PVar "grouped") (EMatch (EVar "marking") (arm (PCon "Some" (PVar "mm")) () (EApp (EApp (EApp (EApp (EVar "markGroupClauses") (EVar "mm")) (EVar "env")) (EVar "members")) (EVar "grouped0"))) (arm (PCon "None") () (EVar "grouped0")))) (DoExpr (EApp (EApp (EVar "reportRefFaults") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EApp (EApp (EApp (EVar "groupRefFaults") (EApp (EVar "globalStanding") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule"))) (EVar "marking")) (EVar "members")) (EVar "grouped")))) (DoExpr (EApp (EApp (EVar "enterLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "beginEffectSummaryScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "oblN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls"))) (DoLet false false (PVar "callN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "obls"))) (DoLet false false (PVar "dictN0") (EApp (EApp (EVar "goalsMark") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (ELit LUnit))) (DoLet false false (PVar "placeholders") (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EVar "m") (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))))) (EVar "members"))) (DoLet false false (PVar "scopedMembers") (EApp (EApp (EApp (EApp (EVar "scopeMembers") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EApp (EVar "captureScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (EVar "grouped")) (EVar "placeholders"))) (DoLet false false (PTuple (PVar "regs") (PVar "sigTvMaps")) (EApp (EApp (EVar "preunifySigsEx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "scopedMembers"))) (DoLet false false (PVar "savedDeclared") (EApp (EApp (EVar "holdDeclared") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EApp (EVar "map") (ELam ((PVar "member")) (EFieldAccess (EFieldAccess (EVar "member") "smDeclared") "value"))) (EVar "scopedMembers")))) (DoLet false false (PVar "env2") (EApp (EApp (EVar "extendBindings") (EVar "env")) (EApp (EApp (EVar "map") (EVar "scopedMemberBinding")) (EVar "scopedMembers")))) (DoLet false false (PVar "groupCtx") (ERecordCreate "GroupCtx" ((fa "gcPendingEscapes" (EApp (EVar "Ref") (EListLit))) (fa "gcDeferredEscapes" (EApp (EVar "Ref") (EListLit))) (fa "gcBodyRows" (EApp (EVar "Ref") (EListLit))) (fa "gcDeclared" (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "smName") (EFieldAccess (EFieldAccess (EVar "m") "smDeclaredVars") "value")))) (EVar "scopedMembers")))))) (DoLet false false (PVar "groupEnv") (ERecordUpdate (EVar "env2") ((fa "teDyn" (ERecordUpdate (EFieldAccess (EVar "env2") "teDyn") ((fa "dcGroup" (EApp (EVar "Some") (EVar "groupCtx"))))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "inferMembers") (EVar "groupEnv")) (EVar "sigs")) (EVar "grouped")) (EVar "scopedMembers"))) (DoLet false false (PVar "windowGoals") (ELam (PWild) (EBinOp "++" (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls")) (EVar "oblN0")) (EApp (EApp (EVar "callUOblsWindow") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "callN0"))))) (DoLet false false (PVar "sigIds") (ELam (PWild) (EApp (EVar "sccProtectedSignatureIds") (EVar "sigTvMaps")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "settleDeterminedReads") (EFieldAccess (EVar "env") "teDyn")) (EVar "sigIds")) (ELam (PWild) (EApp (EApp (EApp (EVar "groupUnownedIds") (EVar "bgAwaited")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "placeholders"))) (EApp (EVar "sigIds") (ELit LUnit))))) (EVar "windowGoals"))) (DoExpr (EApp (EApp (EVar "settleFieldReads") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "settleIndexDiscards") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "False"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "member")) (EApp (EApp (EVar "checkRecursiveValue") (EFieldAccess (EVar "env") "teDyn")) (EFieldAccess (EVar "member") "smOwned")))) (EVar "scopedMembers"))) (DoExpr (EApp (EApp (EVar "resolvePendingJoins") (EFieldAccess (EVar "env") "teDyn")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "currentLevel") "value"))) (DoExpr (EApp (EApp (EVar "settlePatLitsDeclared") (EFieldAccess (EVar "env") "teDyn")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple PWild PWild (PVar "tvs"))) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "tvs")))) (EVar "sigTvMaps")))) (DoExpr (EApp (EApp (EVar "registerConstraintRegs") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "regs"))) (DoExpr (EApp (EApp (EVar "exitLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "protectedSigIds") (EApp (EVar "sccProtectedSignatureIds") (EVar "sigTvMaps"))) (DoLet false false (PVar "addedObls") (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls")) (EVar "oblN0"))) (DoLet false false (PVar "groupObls") (EBinOp "++" (EVar "addedObls") (EApp (EApp (EVar "callUOblsWindow") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "callN0")))) (DoLet false false (PVar "awaitedIds") (EApp (EApp (EVar "awaitedVarIds") (EVar "bgAwaited")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "placeholders")))) (DoLet false false (PVar "unownedIds") (EApp (EApp (EApp (EVar "groupUnownedIds") (EVar "bgAwaited")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "placeholders"))) (EVar "protectedSigIds"))) (DoExpr (EApp (EApp (EApp (EVar "improveByUniqueImpl") (EFieldAccess (EVar "env") "teDyn")) (EVar "protectedSigIds")) (EVar "addedObls"))) (DoExpr (EApp (EApp (EApp (EVar "improveByUniqueImpl") (EFieldAccess (EVar "env") "teDyn")) (EVar "protectedSigIds")) (EApp (EApp (EVar "callUOblsWindow") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "callN0")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "determineGoals") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "unownedIds")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "placeholders"))) (EVar "groupObls"))) (DoLet false false (PVar "defaultObls") (EBinOp "++" (EVar "addedObls") (EApp (EApp (EApp (EVar "calleeNumObls") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "callN0")) (EVar "dictN0")))) (DoLet false false (PVar "sccGuard") (ERecordCreate "NumGuard" ((fa "ngGoals" (EVar "groupObls")) (fa "ngRigidIds" (EVar "protectedSigIds")) (fa "ngOuterBelow" (EVar "None"))))) (DoLet false false (PVar "withheld") (EApp (EApp (EVar "finalizeNumBoundary") (EFieldAccess (EVar "env") "teDyn")) (ERecordCreate "NumBoundary" ((fa "nbDisposition" (EApp (EVar "NumBoundaryOwnedScc") (EBinOp "+" (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "currentLevel") "value") (ELit (LInt 1))))) (fa "nbMembers" (EApp (EApp (EVar "map") (EVar "snd")) (EVar "placeholders"))) (fa "nbSurvivingIds" (EApp (EApp (EApp (EApp (EVar "tiedSurvivors") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "placeholders"))) (EVar "sccGuard")) (EApp (EApp (EVar "omFromNames") (EVar "awaitedIds")) (EVar "protectedSigIds")))) (fa "nbDefaultObls" (EVar "defaultObls")) (fa "nbAmbiguityObls" (EVar "addedObls")) (fa "nbGuard" (EVar "sccGuard")))))) (DoExpr (EApp (EApp (EApp (EVar "improveByUniqueImpl") (EFieldAccess (EVar "env") "teDyn")) (EVar "protectedSigIds")) (EVar "groupObls"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "determineGoals") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "unownedIds")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "placeholders"))) (EVar "groupObls"))) (DoExpr (EApp (EApp (EVar "enterLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "retained") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "member")) (EApp (EApp (EVar "memberEffectRoots") (EVar "member")) (EVar "acc")))) (EVar "Map.empty")) (EVar "scopedMembers"))) (DoLet false false (PVar "groupRoles") (ERecordUpdate (EApp (EApp (EApp (EVar "quantifiableAuthorities") (EVar "env2")) (EVar "grouped")) (EVar "scopedMembers")) ((fa "rlRigidAfter" (EApp (EVar "Some") (EFieldAccess (EVar "savedDeclared") "dxAuths")))))) (DoLet false false (PVar "isSigned") (EApp (EApp (EVar "anyList") (ELam ((PVar "member")) (EFieldAccess (EFieldAccess (EVar "member") "smSigned") "value"))) (EVar "scopedMembers"))) (DoLet false false (PVar "types") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "placeholders"))) (DoLet false false (PVar "roles") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "goalRoles") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EVar "goalsReachingOut") (EListLit))) (EVar "types")) (EIf (EVar "isSigned") (EListLit) (EVar "types"))) (EApp (EApp (EApp (EVar "contextualMembers") (EVar "env2")) (EVar "grouped")) (EVar "scopedMembers"))) (EVar "groupRoles"))) (DoLet false false (PVar "residuals") (EApp (EApp (EApp (EApp (EApp (EVar "finishEffectSummaryScopeKeeping") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EVar "Some") (EVar "groupCtx"))) (EVar "roles")) (EVar "retained")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "member")) (EApp (EApp (EApp (EVar "borrowedEffectCells") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EFieldAccess (EVar "member") "smOwned") "bsValue")) (EVar "acc")))) (EVar "Map.empty")) (EVar "scopedMembers")))) (DoExpr (EApp (EApp (EVar "releaseDeclared") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "savedDeclared"))) (DoLet false false (PVar "rejected") (EApp (EApp (EVar "checkSigsTooGeneral") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "sigTvMaps"))) (DoExpr (EApp (EApp (EVar "flushPendingEscapes") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EVar "Some") (EVar "groupCtx")))) (DoExpr (EApp (EApp (EVar "exitLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "checkSigsEscaped") (EVar "env2")) (EVar "grouped")) (EVar "scopedMembers"))) (DoLet false false (PVar "standing") (EApp (EVar "standingSignatures") (EVar "sigTvMaps"))) (DoLet false false (PVar "writtenContext") (ERecordCreate "WrittenContext" ((fa "wcBinder" (EVar "DeclaredBySignature")) (fa "wcVarMaps" (EVar "standing")) (fa "wcVars" (EApp (EVar "sccProtectedSignatureIds") (EVar "standing"))) (fa "wcRigid" (EVar "protectedSigIds")) (fa "wcGivens" (EApp (EApp (EVar "flatMap") (ELam ((PVar "reg")) (EApp (EApp (EVar "withKnownSupers") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EApp (EVar "declaredPredicateSlots") (EFieldAccess (EVar "reg") "crIfaceMonos")) (EFieldAccess (EVar "reg") "crArgVecs"))))) (EVar "regs"))) (fa "wcReported" (EApp (EVar "gateRefutesSigned") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")))))) (DoExpr (EApp (EApp (EApp (EVar "checkWrittenContext") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "writtenContext")) (EVar "groupObls"))) (DoLet false false (PVar "marks") (ERecordCreate "GoalMarks" ((fa "gmGoals" (EVar "dictN0")) (fa "gmObls" (EVar "oblN0")) (fa "gmCalls" (EVar "callN0"))))) (DoLet false false (PVar "verdicts") (EApp (EApp (EApp (EApp (EVar "memberVerdicts") (EVar "env2")) (EVar "marks")) (EVar "grouped")) (EVar "scopedMembers"))) (DoExpr (EApp (EApp (EApp (EVar "checkSigsFixedByExpansive") (EVar "env2")) (EVar "verdicts")) (EVar "sigTvMaps"))) (DoLet false false (PVar "supplied") (EIf (EVar "isSigned") (EVar "IdMap.empty") (EApp (EApp (EApp (EVar "suppliedByContext") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "types")) (EVar "groupObls")))) (DoLet false false (PVar "typeSchemes") (EBinOp "|>" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "sccSchemes") (EVar "env2")) (EVar "sigs")) (EApp (EVar "isLetrecGroup") (EVar "members"))) (EVar "supplied")) (EVar "residuals")) (ELit (LInt 0))) (EVar "verdicts")) (EApp (EApp (EVar "publishContracts") (EVar "rejected")) (EVar "scopedMembers")))) (DoLet false false (PVar "schemes") (EIf (EVar "isSigned") (EApp (EApp (EVar "map") (EApp (EApp (EVar "quantifyWrittenContext") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "regs"))) (EVar "typeSchemes")) (EApp (EApp (EVar "zipL") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "typeSchemes"))) (EApp (EApp (EApp (EVar "quantifyGoalVars") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "marks")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "typeSchemes")))))) (DoLet false false (PVar "scopedSchemes") (EApp (EApp (EVar "alignScopedSchemes") (EVar "scopedMembers")) (EVar "schemes"))) (DoExpr (EApp (EApp (EVar "checkSigsOverExpansive") (EVar "env2")) (EVar "verdicts"))) (DoExpr (EApp (EApp (EVar "declareRigidVars") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EVar "omKeys") (EVar "protectedSigIds")))) (DoLet false false (PVar "callOblsDelta") (EApp (EApp (EVar "callOblsWindow") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "callN0"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerSchemeObligations") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "schemeDefIdsRef") "value")) (EVar "regs")) (EVar "sigTvMaps")) (EVar "callOblsDelta")) (EVar "addedObls")) (EVar "schemes"))) (DoExpr (EApp (EApp (EVar "noteLiveMembers") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "placeholders")))) (DoLet false false (PVar "callUObls") (EApp (EApp (EVar "callUOblsWindow") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "callN0"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "addedObls")) (EApp (EVar "isNonEmptyL") (EVar "callUObls"))) (EApp (EVar "isNonEmptyL") (EVar "groupObls"))) (EBlock (DoLet false false (PVar "liveIds") (EApp (EVar "liveMemberIds") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "rejectUndeterminedVectors") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "unownedIds")) (EVar "liveIds")) (EVar "addedObls")) (EBinOp "++" (EVar "callUObls") (EApp (EApp (EApp (EApp (EVar "nestedRequireGoals") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "unownedIds")) (EVar "liveIds")) (EVar "groupObls")))))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "rejectWithheldAmbiguity") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "unownedIds")) (EVar "withheld")) (EVar "groupObls"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerInferredConstraints") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "callOblsDelta")) (EVar "addedObls")) (EVar "scopedSchemes"))) (DoLet false false (PVar "groupCallsMark") (EApp (EApp (EVar "goalsMark") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (ELit LUnit))) (DoLet false false (PVar "groupedOut") (EMatch (EVar "marking") (arm (PCon "Some" (PVar "mm")) () (EApp (EApp (EApp (EApp (EApp (EVar "markRecursiveOccurrences") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "mm")) (EVar "placeholders")) (EVar "scopedMembers")) (EVar "grouped"))) (arm (PCon "None") () (EVar "grouped")))) (DoLet false false (PVar "groupCalls") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "groupCallGoals") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELam ((PVar "name")) (EApp (EApp (EVar "membersSpanLoc") (EVar "grouped")) (EListLit (EVar "name")))))) (EApp (EApp (EVar "goalsSince") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "groupCallsMark")))) (DoExpr (EApp (EApp (EApp (EVar "checkWrittenContext") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ERecordUpdate (EVar "writtenContext") ((fa "wcGivens" (EListLit))))) (EVar "groupCalls"))) (DoExpr (EApp (EApp (EApp (EVar "rejectUnsuppliedCalls") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "protectedSigIds")) (EVar "groupCalls"))) (DoExpr (EMatch (EVar "marking") (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EVar "recordTopGrants") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "currentModuleRef") "value")) (EVar "schemes")) (EVar "groupedOut"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (ETuple (EApp (EApp (EVar "extendTermBindings") (EVar "outer")) (EVar "schemes")) (EVar "schemes") (EVar "groupedOut")))))
(DTypeSig false "awaitedVarIds" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "awaitedVarIds" ((PVar "awaited") (PVar "monos")) (EIf (EVar "awaited") (EApp (EApp (EVar "map") (EVar "intToString")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "monos"))) (EListLit)))
(DTypeSig false "groupUnownedIds" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "groupUnownedIds" ((PVar "awaited") (PVar "monos") (PVar "sigIds")) (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EVar "map") (EVar "intToString")) (EApp (EVar "groupArgUnboundIds") (EVar "monos"))) (EApp (EApp (EVar "awaitedVarIds") (EVar "awaited")) (EVar "monos")))) (EVar "sigIds")))
(DTypeSig false "scopedMemberBinding" (TyFun (TyCon "ScopedMember") (TyTuple (TyCon "String") (TyCon "EnvBinding"))))
(DFunDef false "scopedMemberBinding" ((PVar "member")) (EBlock (DoLet false false (PVar "binding") (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "ordinaryEnvBinding") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EListLit)) (EListLit)) (EListLit)) (EListLit)) (EApp (EVar "memberForce") (EVar "member"))) (EFieldAccess (EFieldAccess (EVar "member") "smOwned") "bsRecursiveValue"))))) (EFieldAccess (EFieldAccess (EVar "member") "smRecursive") "value"))) (DoExpr (ETuple (EFieldAccess (EVar "member") "smName") (EApp (EApp (EVar "bindingWithStandalone") (EVar "binding")) (EFieldAccess (EVar "binding") "ebValue"))))))
(DTypeSig false "scopeMembers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "ScopedMember")))))))
(DFunDef false "scopeMembers" ((PVar "mctx") (PVar "parent") (PVar "grouped") (PVar "members0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PTuple (PVar "name") (PVar "mono")) (PVar "rest"))) (EBlock (DoLet false false (PVar "sid") (EApp (EApp (EApp (EVar "childScope") (EVar "mctx")) (EVar "parent")) (EApp (EVar "BindingOwner") (EVar "name")))) (DoLet false false (PVar "clauses") (EApp (EApp (EVar "clausesOf") (EVar "name")) (EVar "grouped"))) (DoLet false false (PVar "arity") (EMatch (EVar "clauses") (arm (PCons (PTuple (PVar "pats") PWild) PWild) () (EApp (EVar "listLen") (EVar "pats"))) (arm (PList) () (ELit (LInt 0))))) (DoLet false false (PVar "owned") (EApp (EApp (EApp (EVar "newBindingSummary") (EVar "arity")) (EApp (EVar "freshVar") (EVar "mctx"))) (EApp (EVar "freshEffectSummary") (EVar "mctx")))) (DoLet false false (PVar "force") (EMatch (EVar "clauses") (arm (PList (PTuple (PList) PWild)) () (EApp (EVar "Some") (EFieldAccess (EVar "owned") "bsForce"))) (arm PWild () (EVar "None")))) (DoExpr (EBinOp "::" (ERecordCreate "ScopedMember" ((fa "smName" (EVar "name")) (fa "smMono" (EVar "mono")) (fa "smOwned" (EVar "owned")) (fa "smDeclared" (EApp (EVar "Ref") (ERecordCreate "DeclaredIndices" ((fa "dxRows" (EVar "Map.empty")) (fa "dxAuths" (EVar "Map.empty")))))) (fa "smDeclaredVars" (EApp (EVar "Ref") (EListLit))) (fa "smSigned" (EApp (EVar "Ref") (EVar "False"))) (fa "smRecursive" (EApp (EVar "Ref") (EVar "None"))) (fa "smForce" (EVar "force")) (fa "smForceBound" (EApp (EVar "Ref") (EVar "None"))) (fa "smScope" (EVar "sid")))) (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "members0"))))
(DTypeSig false "quantifyWrittenContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyFun (TyTuple (TyCon "String") (TyCon "Scheme")) (TyTuple (TyCon "String") (TyCon "Scheme"))))))
(DFunDef false "quantifyWrittenContext" ((PVar "mctx") (PVar "regs") (PTuple (PVar "name") (PVar "scheme"))) (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "reg")) (EBinOp "==" (EFieldAccess (EVar "reg") "crName") (EVar "name")))) (EVar "regs")) (arm (PCon "Some" (PVar "reg")) () (ETuple (EVar "name") (EApp (EApp (EApp (EVar "quantifyStatedContext") (EVar "mctx")) (EApp (EApp (EVar "flatMap") (EVar "identity")) (EFieldAccess (EVar "reg") "crArgVecs"))) (EVar "scheme")))) (arm (PCon "None") () (ETuple (EVar "name") (EVar "scheme")))))
(DTypeSig false "alignScopedSchemes" (TyFun (TyApp (TyCon "List") (TyCon "ScopedMember")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyApp (TyCon "List") (TyCon "ScopedScheme")))))
(DFunDef false "alignScopedSchemes" ((PList) (PList)) (EListLit))
(DFunDef false "alignScopedSchemes" ((PCons (PVar "member") (PVar "members")) (PCons (PTuple (PVar "name") (PVar "scheme")) (PVar "schemes"))) (EIf (EBinOp "==" (EFieldAccess (EVar "member") "smName") (EVar "name")) (EBinOp "::" (ERecordCreate "ScopedScheme" ((fa "ssName" (EVar "name")) (fa "ssScheme" (EVar "scheme")) (fa "ssScope" (EFieldAccess (EVar "member") "smScope")))) (EApp (EApp (EVar "alignScopedSchemes") (EVar "members")) (EVar "schemes"))) (EIf (EVar "otherwise") (EApp (EVar "panic") (ELit (LString "scope/member scheme alignment mismatch"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "alignScopedSchemes" (PWild PWild) (EApp (EVar "panic") (ELit (LString "scope/member scheme arity mismatch"))))
(DTypeSig false "forcedEnv" (TyFun (TyCon "ScopedMember") (TyFun (TyCon "TcEnv") (TyCon "TcEnv"))))
(DFunDef false "forcedEnv" ((PVar "member") (PVar "env")) (EMatch (EFieldAccess (EVar "member") "smForce") (arm (PCon "None") () (EVar "env")) (arm (PCon "Some" PWild) () (EApp (EVar "withoutCaller") (EVar "env")))))
(DTypeSig false "withoutCaller" (TyFun (TyCon "TcEnv") (TyCon "TcEnv")))
(DFunDef false "withoutCaller" ((PVar "env")) (EBlock (DoLet false false (PVar "dyn") (EFieldAccess (EVar "env") "teDyn")) (DoExpr (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EVar "dyn") ((fa "dcForcing" (EVar "True"))))))))))
(DTypeSig false "inferMembers" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyCon "ScopedMember")) (TyCon "Unit"))))))
(DFunDef false "inferMembers" ((PVar "outer") (PVar "sigs") (PVar "grouped") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "member") (PVar "rest"))) (EBlock (DoLet false false (PVar "m") (EFieldAccess (EVar "member") "smName")) (DoLet false false (PVar "env") (EApp (EApp (EVar "envAtIfSome") (EApp (EApp (EVar "membersSpanLoc") (EVar "grouped")) (EListLit (EVar "m")))) (EVar "outer"))) (DoLet false false (PVar "v") (EFieldAccess (EVar "member") "smMono")) (DoExpr (EApp (EApp (EVar "openScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EVar "member") "smScope"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "currentFn")) (EVar "m"))) (DoLet false false (PVar "peel") (EApp (EApp (EApp (EApp (EVar "memberPeelSource") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "sigs")) (EVar "m")) (EVar "v"))) (DoLet false false (PVar "effs") (EApp (EApp (EApp (EApp (EVar "inferMemberClauses") (EApp (EApp (EVar "forcedEnv") (EVar "member")) (EVar "env"))) (EVar "peel")) (EFieldAccess (EVar "member") "smOwned")) (EApp (EApp (EVar "clausesOf") (EVar "m")) (EVar "grouped")))) (DoExpr (EIf (EFieldAccess (EFieldAccess (EVar "member") "smSigned") "value") (EApp (EApp (EApp (EApp (EVar "unifyInto") (EApp (EApp (EVar "dynAtIfSome") (EApp (EVar "joinLocs") (EApp (EApp (EApp (EVar "clauseSpans") (EVar "valueSpanLoc")) (EVar "grouped")) (EListLit (EVar "m"))))) (EApp (EVar "dynJudging") (EFieldAccess (EVar "env") "teDyn")))) (EVar "True")) (EFieldAccess (EVar "member") "smMono")) (EFieldAccess (EFieldAccess (EVar "member") "smOwned") "bsValue")) (ELit LUnit))) (DoExpr (EMatch (EFieldAccess (EFieldAccess (EVar "member") "smForceBound") "value") (arm (PCon "Some" (PVar "bound")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "cl")) (EApp (EApp (EApp (EVar "recordForcedBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EVar "snd") (EVar "cl"))) (EVar "bound")))) (ELit LUnit)) (EApp (EApp (EVar "clausesOf") (EVar "m")) (EVar "grouped")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "rowInto") (EApp (EVar "dynJudging") (EFieldAccess (EVar "env") "teDyn"))) (EVar "True")) (EApp (EVar "effrowNorm") (EVar "bound"))) (EApp (EVar "effrowNorm") (EApp (EApp (EVar "optionOr") (EVar "pureRow")) (EFieldAccess (EVar "member") "smForce"))))))) (arm (PCon "None") () (EMatch (EFieldAccess (EVar "member") "smForce") (arm (PCon "Some" (PVar "force")) () (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "cl")) (EApp (EApp (EApp (EVar "recordForcedFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EVar "snd") (EVar "cl"))) (EVar "force")))) (ELit LUnit)) (EApp (EApp (EVar "clausesOf") (EVar "m")) (EVar "grouped")))) (arm (PCon "None") () (ELit LUnit)))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "currentFn")) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "closeScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EMatch (EFieldAccess (EVar "member") "smForce") (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "checkEffectEscape") (EFieldAccess (EVar "env") "teDyn")) (EFieldAccess (EFieldAccess (EVar "member") "smOwned") "bsArity")) (EVar "m")) (EVar "effs")) (EFieldAccess (EFieldAccess (EVar "member") "smOwned") "bsBody"))) (arm (PCon "Some" PWild) () (ELit LUnit)))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "membersSpanLoc" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "membersSpanLoc" ((PVar "grouped") (PVar "names")) (EApp (EVar "joinLocs") (EApp (EApp (EApp (EVar "clauseSpans") (EVar "exprSpanLoc")) (EVar "grouped")) (EVar "names"))))
(DTypeSig false "clauseSpans" (TyFun (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Loc"))))))
(DFunDef false "clauseSpans" ((PVar "span") (PVar "grouped") (PVar "names")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "cl")) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "l")) (EListLit (EVar "l")))) (EApp (EVar "span") (EApp (EVar "snd") (EVar "cl")))))) (EApp (EApp (EVar "clausesOf") (EVar "m")) (EVar "grouped"))))) (EVar "names")))
(DTypeSig false "memberPeelSource" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Mono")))))))
(DFunDef false "memberPeelSource" ((PVar "mctx") (PVar "_sigs") (PVar "m") (PVar "v")) (EApp (EApp (EVar "map") (ELam (PWild) (EVar "v"))) (EApp (EApp (EVar "omLookup") (EVar "m")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigNameSetRef") "value"))))
(DTypeSig true "checkModuleFull" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyCon "ModuleBindings") (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ModuleCtx"))))))
(DFunDef false "checkModuleFull" ((PVar "prev") (PVar "seedVars") (PVar "prog")) (EApp (EApp (EApp (EApp (EApp (EVar "elabModuleStamp") (EVar "prev")) (EVar "preludeModuleId")) (EVar "seedVars")) (EListLit)) (EVar "prog")))
(DTypeSig false "checkModuleFullImpl" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "CheckRunSeed") (TyFun (TyCon "String") (TyFun (TyCon "ModuleSeed") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyFun (TyCon "ModuleBindings") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "Option") (TyCon "InitStep"))))) (TyTuple (TyCon "ModuleBindings") (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ModuleCtx"))))))))))
(DFunDef false "checkModuleFullImpl" ((PVar "gctx") (PVar "runSeed") (PVar "mid") (PVar "seedVars") (PVar "priorIfaces") (PVar "prog") (PVar "initOf")) (EBlock (DoLet false false (PTuple (PVar "schemes") (PVar "marked") (PVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkBodyImpl") (EVar "gctx")) (EVar "runSeed")) (EVar "seedVars")) (EVar "mid")) (EApp (EVar "Some") (EVar "priorIfaces"))) (EVar "prog"))) (DoExpr (EApp (EApp (EApp (EVar "enqueueStampCtx") (EVar "mctx")) (EVar "mid")) (EApp (EApp (EApp (EVar "initOf") (EVar "schemes")) (EVar "marked")) (EVar "mctx")))) (DoExpr (ETuple (EVar "schemes") (EVar "marked") (EVar "mctx")))))
(DTypeSig false "appendUniverseAccums" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "appendUniverseAccums" ((PVar "gctx") (PVar "prog")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "universeMethodDispatchIdxByIdRef")) (EBinOp "++" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "universeMethodDispatchIdxByIdRef") "value") (EApp (EVar "argDispatchIndicesById") (EVar "prog"))))) (DoExpr (ELit LUnit))))
(DTypeSig false "appendDataUniverse" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit")))))
(DFunDef false "appendDataUniverse" ((PVar "mctx") (PVar "mid") (PVar "prog0")) (EBlock (DoLet false false (PVar "pubDecls") (EApp (EVar "publicDataDecls") (EVar "prog0"))) (DoExpr (EApp (EApp (EVar "loadDataUniverse") (EVar "mctx")) (EVar "mid"))) (DoLet false false (PVar "env2") (EApp (EApp (EApp (EVar "registerAllDataScoped") (EApp (EApp (EVar "withCtors") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "universeCtorPop") "value"))) (EApp (EVar "publicDataScopeDecls") (EVar "prog0"))) (EVar "prog0"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "universeCtorPop")) (EApp (EApp (EApp (EVar "insertCtorPop") (EVar "env2")) (EVar "pubDecls")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "universeCtorPop") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "universeRecordPop")) (EApp (EApp (EApp (EVar "insertRecordPop") (EVar "mctx")) (EVar "pubDecls")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "universeRecordPop") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "ownPopsRef")) (ETuple (EApp (EApp (EApp (EVar "insertCtorPop") (EVar "env2")) (EVar "pubDecls")) (EVar "spEmpty")) (EApp (EApp (EApp (EVar "insertRecordPop") (EVar "mctx")) (EVar "pubDecls")) (EVar "spEmpty")))))))
(DTypeSig false "publicDataScopeDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "publicDataScopeDecls" ((PVar "prog0")) (EApp (EApp (EVar "filterList") (ELam ((PVar "d")) (EBinOp "||" (EApp (EVar "publicDataDecl") (EVar "d")) (EApp (EVar "isAliasDecl") (EVar "d"))))) (EVar "prog0")))
(DTypeSig false "importedMethodBindingNames" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "importedMethodBindingNames" ((PVar "gctx") (PVar "mid") (PVar "prog") (PVar "aliases")) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "snd")) (EApp (EApp (EApp (EVar "nameableIfaceRows") (EVar "gctx")) (EVar "mid")) (EVar "prog"))) (EApp (EVar "importedMemberBindingNames") (EVar "prog"))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "aliases"))))
(DTypeSig false "importedSchemeOblEntries" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "QualTable") (TyApp (TyCon "List") (TyCon "VecObl"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "importedSchemeOblEntries" ((PVar "prog") (PVar "qual")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "n") (PVar "context"))) (EMatch (EVar "context") (arm (PCon "Some" (PVar "obs")) () (EListLit (ETuple (EVar "n") (EVar "obs")))) (arm (PCon "None") () (EListLit))))) (EApp (EApp (EApp (EApp (EVar "explicitOverWild") (EVar "fst")) (ELam (PWild) (EVar "True"))) (EApp (EVar "importedContextRows") (EVar "qual"))) (EVar "prog"))))
(DTypeSig false "importedContextRows" (TyFun (TyApp (TyCon "QualTable") (TyApp (TyCon "List") (TyCon "VecObl"))) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "VecObl"))))))))
(DFunDef false "importedContextRows" ((PVar "qual") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "importedContextRows") (EVar "qual")) (EVar "d")))
(DFunDef false "importedContextRows" ((PVar "qual") (PCon "DUse" PWild (PVar "path") PWild)) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "snd") (EVar "b")) (EVar "None")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "importedBindings") (EVar "path")))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PVar "obs"))) (ETuple (EVar "n") (EApp (EVar "Some") (EVar "obs"))))) (EApp (EApp (EApp (EVar "schemeOblEntriesFor") (EApp (EVar "useModId") (EVar "path"))) (EVar "path")) (EVar "qual")))))
(DFunDef false "importedContextRows" (PWild PWild) (EListLit))
(DTypeSig true "publishOwn" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ModuleBindings") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))))))
(DFunDef false "publishOwn" ((PVar "mctx") (PVar "bindings")) (EApp (EApp (EApp (EVar "publishBindings") (EApp (EVar "ownContext") (EVar "mctx"))) (EFieldAccess (EVar "bindings") "mbMethodContexts")) (EFieldAccess (EVar "bindings") "mbSchemes")))
(DTypeSig true "publishCore" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))) (TyFun (TyCon "ModuleBindings") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))))))
(DFunDef false "publishCore" ((PVar "contexts") (PVar "bindings")) (EApp (EApp (EApp (EVar "publishBindings") (ELam ((PVar "name")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "contexts"))))) (EFieldAccess (EVar "bindings") "mbMethodContexts")) (EFieldAccess (EVar "bindings") "mbSchemes")))
(DTypeSig true "publishedCore" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))) (TyFun (TyCon "ModuleBindings") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))))))
(DFunDef false "publishedCore" ((PCon "Some" (PVar "rows")) PWild PWild) (EVar "rows"))
(DFunDef false "publishedCore" ((PCon "None") (PVar "contexts") (PVar "bindings")) (EApp (EVar "freezeRows") (EApp (EApp (EVar "publishCore") (EVar "contexts")) (EVar "bindings"))))
(DTypeSig false "ownContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "VecObl")))))
(DFunDef false "ownContext" ((PVar "mctx") (PVar "n")) (EBlock (DoLet false false (PVar "id") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeDefIdsRef") "value")))) (DoExpr (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "lookupSchemeObls") (EVar "n")) (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeObligationsRef") "value"))))))
(DTypeSig true "captureEntryTables" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "EntryTables")))))
(DFunDef false "captureEntryTables" ((PVar "mctx") (PVar "coreContexts") (PVar "modules")) (EMatch (EApp (EVar "last") (EVar "modules")) (arm (PCon "None") () (EVar "noEntryTables")) (arm (PCon "Some" (PTuple (PVar "mid") PWild)) () (ERecordCreate "EntryTables" ((fa "etModule" (EVar "mid")) (fa "etLocals" (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PVar "p") (PVar "loc"))) (ETuple (EVar "n") (EApp (EApp (EVar "freezePub") (EFieldAccess (EVar "p") "psScheme")) (EFieldAccess (EVar "p") "psContext")) (EVar "loc")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "localSchemesOut") "value"))) (fa "etSeed" (EApp (EVar "freezeRows") (EApp (EApp (EApp (EVar "seedRows") (EVar "mctx")) (EVar "mid")) (EVar "coreContexts")))) (fa "etImported" (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "seedOut") "value") "msImportedNames")) (fa "etTypeScope" (EApp (EApp (EVar "typeScopeIn") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "mid"))) (fa "etNames" (EApp (EApp (EVar "scopeNamesOf") (EVar "mctx")) (EVar "mid"))) (fa "etRejected" (EApp (EVar "not") (EApp (EVar "isEmpty") (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRejected")))))))))
(DTypeSig false "scopeNamesOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Unit") (TyCon "ScopeNames")))))
(DFunDef false "scopeNamesOf" ((PVar "mctx") (PVar "mid")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "markSetsRef") "value") (arm (PCon "None") () (EFieldAccess (EVar "noEntryTables") "etNames")) (arm (PCon "Some" (PVar "marks")) () (EBlock (DoLet false false (PVar "ctors") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "ctorsOut") "value")) (DoLet false false (PVar "meaning") (EApp (EFieldAccess (EVar "marks") "msNamespace") (EVar "mid"))) (DoLet false false (PVar "spellings") (EApp (EFieldAccess (EVar "marks") "msSpellings") (EVar "mid"))) (DoLet false true (PVar "named") (ELam ((PVar "ns")) (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "isSome") (EApp (EApp (EVar "meaning") (EVar "ns")) (EVar "n"))))) (EApp (EVar "spellings") (EVar "ns"))))) (DoLet false true (PVar "schemeOf") (ELam ((PVar "n")) (EMatch (EApp (EApp (EVar "meaning") (EVar "NsCtor")) (EVar "n")) (arm (PCon "Some" (PCon "Global" (PAs "i" (PCon "Ident" (PCon "NsCtor") PWild (PVar "declared"))))) () (EApp (EApp (EVar "map") (ELam ((PVar "s")) (ETuple (EVar "n") (EApp (EApp (EVar "freezePub") (EVar "s")) (EListLit))))) (EApp (EApp (EApp (EVar "spLookup") (EApp (EVar "Some") (EVar "i"))) (EVar "declared")) (EVar "ctors")))) (arm PWild () (EVar "None"))))) (DoExpr (ELam ((PLit LUnit)) (ERecordCreate "ScopeNames" ((fa "snCtors" (EApp (EApp (EVar "filterMap") (EVar "schemeOf")) (EApp (EVar "spellings") (EVar "NsCtor")))) (fa "snTypes" (EApp (EVar "named") (EVar "NsType"))) (fa "snIfaces" (EApp (EVar "named") (EVar "NsIface"))) (fa "snLabels" (EApp (EVar "named") (EVar "NsEffect")))))))))))
(DTypeSig false "seedRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))))))
(DFunDef false "seedRows" ((PVar "mctx") (PVar "mid") (PVar "coreContexts")) (EBlock (DoLet false false (PVar "seed") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "seedOut") "value")) (DoLet false false (PVar "suppliers") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EFieldAccess (EVar "seed") "msSuppliers"))) (DoLet false false (PVar "aliasKey") (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "markSetsRef") "value") (arm (PCon "Some" (PVar "marks")) () (EApp (EFieldAccess (EVar "marks") "msAliasKey") (EVar "mid"))) (arm (PCon "None") () (ELam (PWild) (EVar "AliasKeyUnknown"))))) (DoLet false true (PVar "contested") (ELam ((PVar "n")) (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "suppliers")) (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LString ""))))) (EMatch (EApp (EVar "aliasKey") (EVar "n")) (arm (PCon "AliasKeyAmbiguous" PWild PWild) () (EVar "True")) (arm PWild () (EVar "False")))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PVar "scheme"))) (ETuple (EVar "n") (ERecordCreate "PubScheme" ((fa "psScheme" (EVar "scheme")) (fa "psContext" (EApp (EApp (EApp (EApp (EVar "seedContext") (EVar "mctx")) (EVar "seed")) (EVar "coreContexts")) (EVar "n")))))))) (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "n") PWild)) (EApp (EVar "not") (EApp (EVar "contested") (EVar "n"))))) (EApp (EVar "reverseL") (EApp (EApp (EVar "dedupBy") (EVar "fst")) (EApp (EVar "reverseL") (EFieldAccess (EVar "seed") "msSchemes")))))))))
(DTypeSig false "seedContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ModuleSeed") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "seedContext" ((PVar "mctx") (PVar "seed") (PVar "coreContexts") (PVar "n")) (EMatch (EApp (EApp (EVar "qualConstraintKey") (EVar "mctx")) (EVar "n")) (arm (PCon "Some" (PTuple (PVar "definer") (PVar "origin"))) ((GBool (EBinOp "==" (EVar "definer") (EVar "preludeModuleId")))) (EApp (EApp (EVar "contextIn") (EVar "coreContexts")) (EVar "origin"))) (arm PWild () (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "seed") "msImportedNames")) (EApp (EApp (EVar "contextIn") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "importedSchemeOblsRef") "value")) (EVar "n")) (EApp (EApp (EVar "contextIn") (EVar "coreContexts")) (EVar "n"))))))
(DTypeSig false "contextIn" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "VecObl")))))
(DFunDef false "contextIn" ((PVar "contexts") (PVar "n")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "contexts"))))
(DTypeSig false "reportAmbiguousImports" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "reportAmbiguousImports" ((PVar "mctx") (PVar "prog0")) (EApp (EApp (EApp (EVar "reportAmbiguousImportsIn") (EVar "mctx")) (EApp (EVar "moduleRefNameSet") (EVar "prog0"))) (EVar "prog0")))
(DTypeSig false "moduleRefNameSet" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "moduleRefNameSet" ((PVar "decls")) (EApp (EApp (EVar "namesToSet") (EApp (EApp (EVar "flatMap") (EVar "declRefNames")) (EVar "decls"))) (EVar "omEmpty")))
(DTypeSig false "importedCtorTypeDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyFun (TyCon "DeclEnvs") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "importedCtorTypeDecls" ((PVar "unitDecls") (PVar "cur") (PVar "envs")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "importOverlayDecls") (EVar "cur")) (EVar "envs"))) (EVar "unitDecls")))
(DTypeSig false "importOverlayDecls" (TyFun (TyCon "Int") (TyFun (TyCon "DeclEnvs") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "importOverlayDecls" ((PVar "cur") (PVar "envs") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PCon "DUse" PWild (PAs "p" (PCon "UseGroup" PWild (PVar "ms"))) PWild)) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "memberOverlayDecl") (EVar "cur")) (EFieldAccess (EVar "envs") "deOverlayIdx")) (EApp (EVar "useModId") (EVar "p")))) (EVar "ms"))) (clause ((PCon "DUse" PWild (PAs "p" (PCon "UseWild" PWild)) PWild)) (EApp (EApp (EApp (EVar "wildOverlayDecls") (EVar "cur")) (EFieldAccess (EVar "envs") "deModules")) (EApp (EVar "useModId") (EVar "p")))) (clause ((PCon "DUse" PWild (PAs "p" (PCon "UseAlias" PWild PWild)) PWild)) (EApp (EApp (EVar "filterList") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EVar "publicDataDecl") (EVar "d"))))) (EApp (EApp (EApp (EVar "wildOverlayDecls") (EVar "cur")) (EFieldAccess (EVar "envs") "deModules")) (EApp (EVar "useModId") (EVar "p"))))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "wildOverlayDecls" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "wildOverlayDecls" ((PVar "cur") (PVar "xs0") (PVar "mid")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "m") (PVar "rest"))) (EIf (EBinOp "==" (EFieldAccess (EVar "m") "demId") (EVar "mid")) (EApp (EApp (EVar "declEnvRowVisible") (EVar "cur")) (EVar "m")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "memberOverlayDecl" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "OverlayHit"))) (TyFun (TyCon "String") (TyFun (TyCon "UseMember") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "memberOverlayDecl" ((PVar "cur") (PVar "idx") (PVar "mid") (PCon "UseMember" (PVar "n") (PVar "ctors") PWild PWild)) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "findOverlayDecl") (EVar "mid")) (EVar "n")) (EVar "ctors")) (EVar "cur")) (EVar "idx")) (arm (PCon "Some" (PVar "d")) () (EListLit (EVar "d"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "findOverlayDecl" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "OverlayHit"))) (TyApp (TyCon "Option") (TyCon "Decl"))))))))
(DFunDef false "findOverlayDecl" ((PVar "mid") (PVar "n") (PVar "ctors") (PVar "cur") (PVar "idx")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "overlayHits") (EVar "mid")) (EVar "n")) (EVar "ctors")) (EVar "cur")) (ETuple (EVar "None") (EVar "None") (EVar "None"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "idx")))) (arm (PTuple (PVar "ownedType") (PVar "ownedCtor") (PVar "bareType")) () (EIf (EVar "ctors") (EApp (EApp (EVar "orElseOpt") (EApp (EApp (EVar "orElseOpt") (EVar "ownedType")) (EVar "ownedCtor"))) (EVar "bareType")) (EVar "ownedCtor")))))
(DTypeSig false "overlayHits" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyFun (TyTuple (TyApp (TyCon "Option") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Decl"))) (TyFun (TyApp (TyCon "List") (TyCon "OverlayHit")) (TyTuple (TyApp (TyCon "Option") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Decl"))))))))))
(DFunDef false "overlayHits" ((PVar "mid") (PVar "n") (PVar "ctors") (PVar "cur") (PVar "acc0") (PVar "hits0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PList)) (EVar "acc")) (clause ((PVar "acc") (PCons (PVar "h") (PVar "rest"))) (EBlock (DoLet false false (PVar "acc2") (EIf (EApp (EApp (EVar "overlayHitVisible") (EVar "cur")) (EVar "h")) (EApp (EApp (EApp (EApp (EVar "overlayScanOne") (EVar "mid")) (EVar "n")) (EVar "acc")) (EFieldAccess (EVar "h") "ohDecl")) (EVar "acc"))) (DoExpr (EIf (EApp (EApp (EVar "overlayDecided") (EVar "ctors")) (EVar "acc2")) (EVar "acc2") (EApp (EApp (EVar "go") (EVar "acc2")) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "hits0"))))
(DTypeSig false "overlayHitVisible" (TyFun (TyCon "Int") (TyFun (TyCon "OverlayHit") (TyCon "Bool"))))
(DFunDef false "overlayHitVisible" ((PVar "cur") (PVar "h")) (EBlock (DoLet false false (PVar "m") (EFieldAccess (EVar "h") "ohRow")) (DoExpr (EBinOp "||" (EBinOp "||" (EApp (EApp (EApp (EVar "declEnvVisibleTo") (EVar "cur")) (EFieldAccess (EVar "m") "demOrd")) (EVar "False")) (EApp (EApp (EVar "declEnvSiblingSees") (EVar "cur")) (EVar "m"))) (EBinOp "&&" (EApp (EApp (EApp (EVar "declEnvVisibleTo") (EVar "cur")) (EFieldAccess (EVar "m") "demOrd")) (EVar "True")) (EFieldAccess (EVar "h") "ohPublic"))))))
(DTypeSig false "overlayDecided" (TyFun (TyCon "Bool") (TyFun (TyTuple (TyApp (TyCon "Option") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Decl"))) (TyCon "Bool"))))
(DFunDef false "overlayDecided" ((PVar "ctors") (PTuple (PVar "ownedType") (PVar "ownedCtor") PWild)) (EIf (EVar "ctors") (EApp (EVar "isSome") (EVar "ownedType")) (EApp (EVar "isSome") (EVar "ownedCtor"))))
(DTypeSig false "overlayScanOne" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyTuple (TyApp (TyCon "Option") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Decl"))) (TyFun (TyCon "Decl") (TyTuple (TyApp (TyCon "Option") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Decl"))))))))
(DFunDef false "overlayScanOne" ((PVar "mid") (PVar "n") (PVar "acc") (PVar "decl0")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PAs "d" (PRec "DData" ((rf "dataName" (PVar "tn")) (rf "dataOrigin" (PVar "o"))) false))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "overlayNote") (EVar "mid")) (EVar "n")) (EVar "tn")) (EVar "o")) (EVar "d")) (EVar "acc"))) (clause ((PAs "d" (PRec "DNewtype" ((rf "newtypeName" (PVar "tn")) (rf "newtypeOrigin" (PVar "o"))) false))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "overlayNote") (EVar "mid")) (EVar "n")) (EVar "tn")) (EVar "o")) (EVar "d")) (EVar "acc"))) (clause (PWild) (EVar "acc")))) (EApp (EVar "go") (EVar "decl0"))))
(DTypeSig false "overlayNote" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "Decl") (TyFun (TyTuple (TyApp (TyCon "Option") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Decl"))) (TyTuple (TyApp (TyCon "Option") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Decl"))))))))))
(DFunDef false "overlayNote" ((PVar "mid") (PVar "n") (PVar "tn") (PVar "o") (PVar "d") (PVar "acc")) (EMatch (EVar "acc") (arm (PTuple (PVar "ownedType") (PVar "ownedCtor") (PVar "bareType")) () (EBlock (DoLet false false (PVar "hitType") (EBinOp "==" (EVar "tn") (EVar "n"))) (DoLet false false (PVar "hitCtor") (EApp (EApp (EVar "declCtorNamed") (EVar "n")) (EVar "d"))) (DoExpr (EIf (EBinOp "||" (EVar "hitType") (EVar "hitCtor")) (EBlock (DoLet false false (PVar "owned") (EApp (EApp (EApp (EVar "declOwnedBy") (EVar "mid")) (EVar "tn")) (EVar "o"))) (DoExpr (ETuple (EIf (EBinOp "&&" (EVar "hitType") (EVar "owned")) (EApp (EApp (EVar "orElseOpt") (EVar "ownedType")) (EApp (EVar "Some") (EVar "d"))) (EVar "ownedType")) (EIf (EBinOp "&&" (EVar "hitCtor") (EVar "owned")) (EApp (EApp (EVar "orElseOpt") (EVar "ownedCtor")) (EApp (EVar "Some") (EVar "d"))) (EVar "ownedCtor")) (EIf (EVar "hitType") (EApp (EApp (EVar "orElseOpt") (EVar "bareType")) (EApp (EVar "Some") (EVar "d"))) (EVar "bareType"))))) (EVar "acc")))))))
(DTypeSig false "declOwnedBy" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "Bool")))))
(DFunDef false "declOwnedBy" ((PVar "mid") (PVar "tyName") (PVar "o")) (EMatch (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsType")) (EApp (EVar "OriginModule") (EVar "mid"))) (EVar "tyName")) (arm (PCon "Some" (PVar "want")) () (EBinOp "==" (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsType")) (EVar "o")) (EVar "tyName")) (EApp (EVar "Some") (EVar "want")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "importDefinersOf" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "importDefinersOf" ((PVar "gctx") (PVar "mid") (PVar "prog0")) (EBlock (DoLet false false (PVar "prog") (EApp (EVar "writtenImportsOf") (EVar "prog0"))) (DoLet false false (PVar "defs") (EApp (EApp (EVar "importerDefiners") (EVar "gctx")) (EVar "mid"))) (DoLet false false (PVar "named") (EApp (EApp (EApp (EVar "useAdmittedRows") (EVar "defs")) (EVar "False")) (EVar "prog"))) (DoLet false false (PVar "taken") (EApp (EApp (EVar "namesToSet") (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "named")) (EApp (EVar "declTopFnNames") (EVar "prog")))) (EVar "omEmpty"))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "named") (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "e"))) (EVar "taken"))))) (EApp (EApp (EApp (EVar "useAdmittedRows") (EVar "defs")) (EVar "True")) (EVar "prog")))) (EApp (EApp (EVar "preludeDefinerRows") (EVar "gctx")) (EVar "mid"))))))
(DTypeSig false "preludeDefinerRows" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "preludeDefinerRows" ((PVar "gctx") (PVar "mid")) (EMatch (EFieldAccess (EFieldAccess (EVar "gctx") "markSetsRef") "value") (arm (PCon "Some" (PVar "ms")) ((GBool (EBinOp "/=" (EVar "mid") (EVar "preludeModuleId")))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (ETuple (EVar "preludeModuleId") (EVar "n"))))) (EApp (EApp (EVar "preludeDictNamesIn") (EVar "ms")) (EVar "mid")))) (arm PWild () (EListLit))))
(DTypeSig false "useAdmittedRows" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "useAdmittedRows" ((PVar "defs") (PVar "wild") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EBinOp "++" (EApp (EVar "go") (EListLit (EVar "d"))) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EApp (EVar "useDefinerRows") (EVar "defs")) (EVar "wild")) (EVar "path")) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "useDefinerRows" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyCon "Bool") (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "useDefinerRows" ((PVar "defs") (PVar "wild") (PVar "path")) (EBlock (DoLet false false (PVar "depId") (EApp (EVar "useModId") (EVar "path"))) (DoExpr (EMatch (EApp (EVar "importedBindings") (EVar "path")) (arm (PCon "None") () (EIf (EVar "wild") (EApp (EVar "defs") (EVar "depId")) (EListLit))) (arm (PCon "Some" (PVar "bindings")) () (EIf (EVar "wild") (EListLit) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "memberDefinerRow") (EVar "depId")) (EApp (EVar "defs") (EVar "depId")))) (EVar "bindings"))))))))
(DTypeSig false "memberDefinerRow" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "memberDefinerRow" ((PVar "depId") (PVar "pubs") (PTuple (PVar "origin") (PVar "local"))) (EMatch (EApp (EApp (EVar "resolveMemberRows") (ETuple (EVar "origin") (EVar "local"))) (EVar "pubs")) (arm (PList) () (EListLit (ETuple (EVar "local") (ETuple (EVar "depId") (EVar "origin"))))) (arm (PVar "rows") () (EVar "rows"))))
(DTypeSig false "originRowsOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "originRowsOf" ((PVar "rows")) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (ETuple (EApp (EVar "fst") (EVar "e")) (EApp (EVar "snd") (EApp (EVar "snd") (EVar "e")))))) (EVar "rows")))
(DTypeSig false "definerRowsOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "definerRowsOf" ((PVar "rows")) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (ETuple (EApp (EVar "fst") (EVar "e")) (EApp (EVar "fst") (EApp (EVar "snd") (EVar "e")))))) (EVar "rows")))
(DTypeSig true "checkModuleFullDiags" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "ModuleSeed") (TyFun (TyCon "OracleAcc") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyCon "ModuleBindings") (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag")) (TyCon "ModuleCtx")))))))))
(DFunDef false "checkModuleFullDiags" ((PVar "gctx") (PVar "mid") (PVar "seedVars") (PVar "oracleAcc") (PVar "priorIfaces") (PVar "prog")) (EBlock (DoLet false false (PVar "declEnvsHere") (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value")) (DoLet false false (PVar "runSeed") (EBinOp "|>" (EApp (EApp (EVar "seedCheckRunOver") (EVar "oracleAcc")) (EBinOp "++" (EVar "prog") (EApp (EApp (EApp (EVar "importedCtorTypeDecls") (EVar "prog")) (EApp (EApp (EVar "declEnvsOrdOf") (EVar "mid")) (EVar "declEnvsHere"))) (EVar "declEnvsHere")))) (EApp (EApp (EApp (EVar "spelledFor") (EVar "gctx")) (EVar "mid")) (EApp (EVar "moduleAliases") (EVar "prog"))))) (DoLet false false (PTuple (PVar "schemes") (PVar "marked") (PVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkModuleFullImpl") (EVar "gctx")) (EVar "runSeed")) (EVar "mid")) (EVar "seedVars")) (EVar "priorIfaces")) (EVar "prog")) (ELam ((PVar "b") (PVar "m") (PVar "c")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "initStepOf") (EVar "CheckRules")) (EVar "mid")) (EVar "seedVars")) (EVar "b")) (EVar "m")) (EVar "c")) (EVar "declEnvsHere")))))) (DoLet false false (PVar "ceHere") (EFieldAccess (EVar "declEnvsHere") "deIfaces")) (DoLet false false (PVar "ordHere") (EApp (EApp (EVar "declEnvsOrdOf") (EVar "mid")) (EVar "declEnvsHere"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runFinalChecks") (EVar "mctx")) (EVar "mid")) (EVar "prog")) (EVar "ceHere")) (EVar "ceHere")) (EFieldAccess (EVar "declEnvsHere") "deImpls")) (EApp (EApp (EApp (EVar "ieScopedFor") (EVar "mid")) (EVar "declEnvsHere")) (EFieldAccess (EVar "declEnvsHere") "deImpls"))) (EVar "ordHere"))) (DoExpr (EMatch (EApp (EApp (EVar "mainUseSite") (EApp (EApp (EApp (EVar "mainSpellingsOf") (EVar "mctx")) (EVar "declEnvsHere")) (EVar "marked"))) (EVar "marked")) (arm (PCon "Some" (PTuple (PVar "loc") (PVar "spelling") (PVar "user"))) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TMainUsed")) (EVar "loc")) (EApp (EApp (EVar "mainUsedMsg") (EVar "spelling")) (EVar "user")))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (ETuple (EVar "schemes") (EVar "marked") (EApp (EApp (EVar "lambdaParamHelps") (EVar "marked")) (EApp (EApp (EApp (EApp (EVar "reportsByCause") (EApp (EApp (EVar "importedInt") (EVar "mctx")) (EVar "seedVars"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "performingLocals") "value")) (EVar "marked")) (EApp (EVar "reverseL") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "typeErrors") "items") "value")))) (EApp (EVar "reverseL") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchWarnings") "value")) (EVar "mctx")))))
(DTypeSig false "mainSpellingsOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DeclEnvs") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "MainSpelling"))))))
(DFunDef false "mainSpellingsOf" ((PVar "mctx") (PVar "envs") (PVar "marked")) (EBlock (DoLet false false (PVar "origins") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentImportOriginsRef") "value")) (DoLet false false (PVar "own") (EIf (EApp (EVar "definesTopMain") (EVar "marked")) (EListLit (ERecordCreate "MainSpelling" ((fa "msName" (ELit (LString "main"))) (fa "msOwner" (EVar "None"))))) (EListLit))) (DoLet false false (PVar "imported") (EApp (EApp (EApp (EVar "IdMap.foldWithKey") (ELam ((PVar "acc") (PVar "local") (PVar "definer")) (EIf (EBinOp "==" (EApp (EApp (EVar "optionOr") (EVar "local")) (EApp (EApp (EVar "omLookup") (EVar "local")) (EVar "origins"))) (ELit (LString "main"))) (EBinOp "::" (ERecordCreate "MainSpelling" ((fa "msName" (EVar "local")) (fa "msOwner" (EApp (EVar "Some") (EVar "definer"))))) (EVar "acc")) (EVar "acc")))) (EVar "own")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentImportDefinersRef") "value"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "row")) (EMatch (EVar "row") (arm (PTuple (PVar "alias") (PVar "source")) () (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "d")) (EMatch (EVar "d") (arm (PTuple (PVar "name") (PTuple (PVar "definer") (PLit (LString "main")))) () (EBinOp "::" (ERecordCreate "MainSpelling" ((fa "msName" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "alias"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (fa "msOwner" (EApp (EVar "Some") (EVar "definer"))))) (EVar "acc2"))) (arm PWild () (EVar "acc2"))))) (EVar "acc")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "source")) (EFieldAccess (EVar "envs") "deDefiners")))))))) (EVar "imported")) (EApp (EVar "aliasImports") (EVar "marked"))))))
(DTypeSig false "selfNameRows" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))
(DFunDef false "selfNameRows" ((PVar "prog") (PVar "old")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "selfDeclMask") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "e"))) (EVar "own")))) (EVar "old")))))
(DTypeSig false "attributeModuleEntries" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyVar "a")))))))
(DFunDef false "attributeModuleEntries" ((PVar "mid") (PVar "prog") (PVar "entries")) (EBlock (DoLet false false (PVar "progNames") (EApp (EApp (EVar "namesToSet") (EApp (EVar "declTopFnNames") (EVar "prog"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "e")) (ETuple (ETuple (EVar "mid") (EApp (EVar "fst") (EVar "e"))) (EApp (EVar "snd") (EVar "e"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "e"))) (EVar "progNames")))) (EVar "entries"))))))
(DTypeSig false "attributeModuleSchemeObls" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "QualTable") (TyApp (TyCon "List") (TyCon "VecObl"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "VecObl")))) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "VecObl")))))))))
(DFunDef false "attributeModuleSchemeObls" ((PVar "mid") (PVar "prog") (PVar "qual") (PVar "entries")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "attributeSchemeOblsGo") (EVar "mid")) (EApp (EApp (EVar "namesToSet") (EApp (EVar "exportedValueNames") (EVar "prog"))) (EVar "omEmpty"))) (EVar "omEmpty")) (EVar "entries")) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (ETuple (ETuple (EVar "mid") (EApp (EVar "fst") (EVar "e"))) (EApp (EVar "snd") (EVar "e"))))) (EApp (EApp (EVar "reexportSchemeOblEntries") (EVar "prog")) (EVar "qual")))))
(DTypeSig false "reexportSchemeOblEntries" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "QualTable") (TyApp (TyCon "List") (TyCon "VecObl"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "reexportSchemeOblEntries" ((PVar "prog") (PVar "qual")) (EApp (EApp (EApp (EApp (EVar "carriedRows") (EVar "fst")) (EVar "namesWritten")) (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "schemeOblEntriesFor") (EApp (EVar "useModId") (EVar "path"))) (EVar "path")) (EVar "qual")))) (EApp (EVar "pubUsePaths") (EVar "prog"))))
(DTypeSig false "attributeSchemeOblsGo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "VecObl")))) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "VecObl")))))))))
(DFunDef false "attributeSchemeOblsGo" ((PVar "mid") (PVar "progNames") (PVar "seen0") (PVar "entries0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PVar "e") (PVar "rest"))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EApp (EVar "fst") (EVar "e")))) (EVar "progNames"))) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EApp (EVar "fst") (EVar "e")))) (EVar "seen")) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (ETuple (EVar "mid") (EApp (EVar "fst") (EApp (EVar "fst") (EVar "e")))) (EApp (EVar "snd") (EVar "e"))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "fst") (EApp (EVar "fst") (EVar "e")))) (ELit LUnit)) (EVar "seen"))) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (EVar "seen0")) (EVar "entries0"))))
(DTypeSig false "ownMethodSlotRows" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot"))))))))
(DFunDef false "ownMethodSlotRows" ((PVar "prog") (PVar "before") (PVar "rows")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "namesToSet") (EApp (EVar "ifaceMethodSlotKeys") (EVar "prog"))) (EVar "omEmpty"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "e"))) (EVar "own")))) (EApp (EApp (EVar "take") (EBinOp "-" (EApp (EVar "listLen") (EVar "rows")) (EApp (EVar "listLen") (EVar "before")))) (EVar "rows"))) (EVar "before")))))
(DTypeSig false "attributeMethodModulePredicateSlots" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")))) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "MethodPredicateSlot"))))))))
(DFunDef false "attributeMethodModulePredicateSlots" ((PVar "mid") (PVar "prog") (PVar "entries")) (EBlock (DoLet false false (PVar "progMethods") (EApp (EApp (EVar "namesToSet") (EApp (EVar "ifaceMethodSlotKeys") (EVar "prog"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "e")) (ETuple (ETuple (EVar "mid") (EApp (EVar "fst") (EVar "e"))) (EApp (EVar "snd") (EVar "e"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "e"))) (EVar "progMethods")))) (EVar "entries"))))))
(DTypeSig false "ifaceMethodSlotKeys" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ifaceMethodSlotKeys" ((PList)) (EListLit))
(DFunDef false "ifaceMethodSlotKeys" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EBinOp "++" (EApp (EVar "ifaceMethodSlotKeys") (EListLit (EVar "d"))) (EApp (EVar "ifaceMethodSlotKeys") (EVar "rest"))))
(DFunDef false "ifaceMethodSlotKeys" ((PCons (PRec "DInterface" ((rf "name" None) (rf "methods" None) (rf "ifaceOrigin" None)) true) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "map") (EApp (EVar "methodSlotKey") (ERecordCreate "IfaceRef" ((fa "irName" (EVar "name")) (fa "irOrigin" (EVar "ifaceOrigin")))))) (EApp (EVar "ifaceMethodNames") (EVar "methods"))) (EApp (EVar "ifaceMethodSlotKeys") (EVar "rest"))))
(DFunDef false "ifaceMethodSlotKeys" ((PCons PWild (PVar "rest"))) (EApp (EVar "ifaceMethodSlotKeys") (EVar "rest")))
(DTypeSig true "elabModuleStamp" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyCon "ModuleBindings") (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ModuleCtx"))))))))
(DFunDef false "elabModuleStamp" ((PVar "prev") (PVar "mid") (PVar "seedVars") (PVar "priorIfaces") (PVar "prog")) (EBlock (DoLet false false (PVar "seed") (EApp (EVar "plainModuleSeed") (EVar "seedVars"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkModuleFullImpl") (EFieldAccess (EVar "prev") "mcGraph")) (EApp (EVar "checkRunResidue") (EVar "prev"))) (EVar "mid")) (EVar "seed")) (EVar "priorIfaces")) (EVar "prog")) (EApp (EApp (EVar "preludeStepOf") (EVar "mid")) (EVar "seed"))))))
(DTypeSig false "preludeStepOf" (TyFun (TyCon "String") (TyFun (TyCon "ModuleSeed") (TyFun (TyCon "ModuleBindings") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "Option") (TyCon "InitStep"))))))))
(DFunDef false "preludeStepOf" ((PVar "mid") (PVar "seed") (PVar "bindings") (PVar "marked") (PVar "mctx")) (EIf (EBinOp "==" (EVar "mid") (EVar "preludeModuleId")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "initStepOf") (EVar "OrderOnly")) (EVar "mid")) (EVar "seed")) (EVar "bindings")) (EVar "marked")) (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value"))) (EVar "None")))
(DData Private "InitRules" () ((variant "CheckRules" (ConPos)) (variant "OrderOnly" (ConPos))) ())
(DTypeSig false "initStepOf" (TyFun (TyCon "InitRules") (TyFun (TyCon "String") (TyFun (TyCon "ModuleSeed") (TyFun (TyCon "ModuleBindings") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DeclEnvs") (TyCon "InitStep")))))))))
(DFunDef false "initStepOf" ((PVar "rules") (PVar "key") (PVar "seed") (PVar "bindings") (PVar "marked") (PVar "mctx") (PVar "envs")) (EBlock (DoLet false false (PVar "cross") (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun")) (DoLet false false (PVar "older") (EApp (EVar "listLen") (EFieldAccess (EFieldAccess (EVar "cross") "initOrdersRef") "value"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cross") "initOrdersRef")) (EBinOp "::" (ETuple (EVar "key") (EListLit)) (EFieldAccess (EFieldAccess (EVar "cross") "initOrdersRef") "value")))) (DoLet false false (PVar "inputs") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "initInputsAt") (EVar "key")) (EVar "seed")) (EVar "bindings")) (EVar "marked")) (EVar "mctx")) (EVar "envs")) (EVar "binopDispatchMethod")) (EVar "unopMethod")) (EApp (EApp (EApp (EVar "calleeOwnerOf") (EVar "mctx")) (EVar "key")) (EVar "marked")))) (DoLet false false (PVar "defs") (EApp (EVar "storedDefsOf") (EVar "inputs"))) (DoLet false false (PVar "declarers") (EFieldAccess (EVar "inputs") "iiMethodIfaces")) (DoLet false true (PVar "facts") (ELam ((PVar "table")) (EApp (EApp (EApp (EApp (EVar "storedFactsAt") (EVar "key")) (EVar "declarers")) (EVar "envs")) (EVar "table")))) (DoLet false true (PVar "store") (ELam ((PVar "solved")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cross") "storedReadsRef")) (EApp (EApp (EApp (EApp (EVar "storeRowsOf") (EVar "key")) (EVar "solved")) (EApp (EVar "facts") (EFieldAccess (EFieldAccess (EVar "cross") "storedReadsRef") "value"))) (EVar "defs"))))) (DoExpr (EIf (EApp (EVar "bindsValue") (EVar "marked")) (EBlock (DoLet false false (PVar "decide") (EApp (EApp (EApp (EApp (EApp (EVar "valueInitStep") (EVar "rules")) (EVar "key")) (EVar "older")) (EVar "inputs")) (EFieldAccess (EVar "mctx") "mcLoc"))) (DoExpr (ELam ((PVar "solved")) (EBlock (DoExpr (EApp (EVar "store") (EVar "solved"))) (DoExpr (EApp (EApp (EVar "decide") (EVar "solved")) (EApp (EVar "facts") (EFieldAccess (EFieldAccess (EVar "cross") "storedReadsRef") "value")))))))) (ELam ((PVar "solved")) (EBlock (DoExpr (EApp (EVar "store") (EVar "solved"))) (DoExpr (ETuple (EListLit) (EVar "identity")))))))))
(DTypeSig true "calleeOwnerOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "calleeOwnerOf" ((PVar "mctx") (PVar "mid") (PVar "marked")) (EBlock (DoLet false false (PVar "aliases") (EApp (EVar "aliasImports") (EVar "marked"))) (DoLet false false (PVar "core") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "coreSchemeObligationsRef") "value")) (DoLet false true (PVar "aliased") (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString "."))) (EVar "name"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "alias") (PVar "member")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupAssoc") (EVar "alias")) (EVar "aliases"))) (ELam ((PVar "source")) (EIf (EBinOp "==" (EVar "source") (EVar "preludeModuleId")) (EApp (EVar "Some") (ETuple (EVar "preludeModuleId") (EVar "member"))) (EApp (EApp (EVar "lookupAssoc") (EVar "member")) (EApp (EApp (EApp (EVar "importerDefiners") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "mid")) (EVar "source")))))))))))) (DoLet false true (PVar "prelude") (ELam ((PVar "name")) (EBlock (DoLet false false (PVar "bare") (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "$core."))) (EVar "name")))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "bare")) (EVar "core")) (EApp (EVar "Some") (ETuple (EVar "preludeModuleId") (EVar "bare"))) (EVar "None")))))) (DoLet false true (PVar "definition") (ELam ((PVar "name")) (EApp (EApp (EVar "orElse") (EApp (EApp (EVar "orElse") (EApp (EApp (EVar "qualConstraintKey") (EVar "mctx")) (EVar "name"))) (EApp (EVar "aliased") (EVar "name")))) (EApp (EVar "prelude") (EVar "name"))))) (DoExpr (ELam ((PVar "name")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "definer") (PVar "n"))) (EApp (EApp (EVar "valueOwner") (EVar "definer")) (EVar "n")))) (EApp (EVar "definition") (EVar "name")))))))
(DTypeSig false "valueInitStep" (TyFun (TyCon "InitRules") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "InitInputs") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyFun (TyCon "EvId") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Route")))) (TyFun (TyCon "StoredFacts") (TyTuple (TyApp (TyCon "List") (TyCon "TcDiag")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))))))))
(DFunDef false "valueInitStep" ((PVar "rules") (PVar "key") (PVar "older") (PVar "inputs") (PVar "at")) (EBlock (DoLet false false (PVar "graph") (EApp (EVar "initValueGraphOf") (EVar "inputs"))) (DoLet false false (PVar "purity") (ERecordUpdate (EVar "inputs") ((fa "iiDecls" (EListLit)) (fa "iiMethodIfaces" (EVar "omEmpty")) (fa "iiDispatchClosure" (EVar "omEmpty")) (fa "iiCalleeIfaces" (EVar "omEmpty")) (fa "iiImportedValues" (EVar "omEmpty")) (fa "iiConstrained" (EVar "omEmpty")) (fa "iiCalleeOwner" (ELam (PWild) (EVar "None"))) (fa "iiMethodOrigin" (EVar "identity"))))) (DoLet false true (PVar "decide") (ELam ((PVar "g")) (EBlock (DoLet false false (PTuple (PVar "violations") (PVar "order")) (EMatch (EVar "rules") (arm (PCon "CheckRules") () (EApp (EApp (EVar "initRulesAndOrder") (EVar "purity")) (EVar "g"))) (arm (PCon "OrderOnly") () (ETuple (EListLit) (EApp (EVar "initOrder") (EVar "g")))))) (DoExpr (ETuple (EApp (EApp (EVar "map") (EApp (EApp (EVar "initViolationDiag") (EFieldAccess (EVar "purity") "iiSchemes")) (EVar "at"))) (EVar "violations")) (EApp (EApp (EVar "placeOrderRow") (EVar "older")) (ETuple (EVar "key") (EVar "order")))))))) (DoExpr (EMatch (EApp (EVar "narrowablePart") (EVar "graph")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "decided") (EApp (EVar "decide") (EVar "graph"))) (DoExpr (ELam (PWild PWild) (EVar "decided"))))) (arm (PCon "Some" (PVar "part")) () (ELam ((PVar "solved") (PVar "facts")) (EApp (EVar "decide") (EApp (EApp (EApp (EVar "narrowSolvedSites") (EVar "solved")) (EVar "facts")) (EVar "part")))))))))
(DTypeSig false "initViolationDiag" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Scheme")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "InitViolation") (TyCon "TcDiag")))))
(DFunDef false "initViolationDiag" (PWild (PVar "at") (PCon "ImpureValue" (PVar "name") (PVar "row") (PVar "loc"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "TToplevelEffect")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EVar "at"))) (EApp (EApp (EVar "topLevelEffectMsg") (EVar "name")) (EVar "row"))) (EVar "None")) (EVar "None")) (EVar "TcAlone")))
(DFunDef false "initViolationDiag" ((PVar "schemes") (PVar "at") (PCon "CyclicValue" (PVar "name") (PVar "path") (PVar "others") (PVar "loc"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "TCyclicValue")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EVar "at"))) (EApp (EApp (EApp (EVar "cyclicValueMsg") (EVar "name")) (EVar "path")) (EVar "others"))) (EApp (EVar "Some") (EApp (EApp (EVar "cyclicValueHelp") (EVar "name")) (EApp (EApp (EVar "map") (EVar "schemeMono")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "schemes")))))) (EVar "None")) (EVar "TcAlone")))
(DTypeSig false "placeOrderRow" (TyFun (TyCon "Int") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "placeOrderRow" ((PVar "older") (PVar "row") (PVar "rows")) (EBlock (DoLet false false (PVar "newer") (EBinOp "-" (EBinOp "-" (EApp (EVar "listLen") (EVar "rows")) (EVar "older")) (ELit (LInt 1)))) (DoExpr (EIf (EBinOp "<" (EVar "newer") (ELit (LInt 0))) (EApp (EVar "panic") (ELit (LString "internal error: an initialisation order row with no slot"))) (EApp (EApp (EApp (EVar "updateAt") (EVar "newer")) (EVar "row")) (EVar "rows"))))))
(DTypeSig true "checkGraphFinish" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "List") (TyCon "DrainFinding"))))
(DFunDef false "checkGraphFinish" ((PVar "mctx")) (EBlock (DoLet false false (PVar "savedSticky") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsSticky") "value")) (DoLet false false (PVar "savedStickyDiags") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsStickyDiags") "value")) (DoLet false false (PTuple (PVar "holes") (PVar "arm")) (EApp (EVar "drainStampQueueArming") (EVar "mctx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsSticky")) (EVar "savedSticky"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsStickyDiags")) (EVar "savedStickyDiags"))) (DoExpr (EApp (EVar "arm") (ELit LUnit))) (DoExpr (EVar "holes"))))
(DTypeSig true "claimModuleSymbols" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool")))))
(DFunDef false "claimModuleSymbols" ((PVar "gctx") (PVar "mid") (PVar "prog")) (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EVar "foreignSymbolsOf") (EApp (EVar "aliasTable") (EListLit))) (EVar "mid")) (EVar "prog"))) (EApp (EVar "not") (EApp (EApp (EVar "ffiStampMode") (EVar "gctx")) (EVar "mid")))) (EVar "True") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "envs") (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value")) (DoLet false false (PVar "cur") (EApp (EApp (EVar "declEnvsOrdOf") (EVar "mid")) (EVar "envs"))) (DoLet false false (PVar "aliases") (EFieldAccess (EFieldAccess (EVar "envs") "deData") "deAliases")) (DoLet false false (PVar "seen") (EApp (EVar "aliasTable") (EBinOp "++" (EApp (EApp (EVar "aliasOwnAt") (EVar "cur")) (EVar "aliases")) (EApp (EApp (EVar "aliasUniverseAt") (EVar "cur")) (EVar "aliases"))))) (DoExpr (EApp (EApp (EVar "claimSymbols") (EVar "gctx")) (EApp (EApp (EApp (EVar "foreignSymbolsOf") (EVar "seen")) (EVar "mid")) (EVar "prog"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "groupRefFaults" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyCon "GlobalStanding"))) (TyFun (TyApp (TyCon "Option") (TyCon "ModuleMarking")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "groupRefFaults" (PWild (PCon "None") PWild PWild) (EListLit))
(DFunDef false "groupRefFaults" ((PVar "declared") (PCon "Some" PWild) (PVar "members") (PVar "grouped")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EApp (EApp (EVar "memberRefFaults") (EVar "declared")) (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "grouped"))))) (EVar "members")))
(DTypeSig false "memberRefFaults" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyCon "GlobalStanding"))) (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "memberRefFaults" (PWild (PCon "None")) (EListLit))
(DFunDef false "memberRefFaults" ((PVar "declared") (PCon "Some" (PVar "clauses"))) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "ps") (PVar "body"))) (EBinOp "++" (EApp (EApp (EVar "clauseRefFaults") (EVar "ps")) (EVar "body")) (EApp (EApp (EVar "clauseGlobalFaults") (EVar "declared")) (EVar "body"))))) (EVar "clauses")))
(DTypeSig false "tailRefFaults" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyCon "GlobalStanding"))) (TyFun (TyApp (TyCon "Option") (TyCon "ModuleMarking")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "tailRefFaults" (PWild (PCon "None") PWild) (EListLit))
(DFunDef false "tailRefFaults" ((PVar "declared") (PCon "Some" PWild) (PVar "decls")) (EApp (EApp (EVar "flatMap") (EApp (EVar "tailDeclFaults") (EVar "declared"))) (EVar "decls")))
(DTypeSig false "tailDeclFaults" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyCon "GlobalStanding"))) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "tailDeclFaults" (PWild (PCon "DFunDef" PWild PWild PWild PWild PWild PWild)) (EListLit))
(DFunDef false "tailDeclFaults" (PWild (PCon "DLetGroup" PWild PWild)) (EListLit))
(DFunDef false "tailDeclFaults" ((PVar "declared") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "tailDeclFaults") (EVar "declared")) (EVar "d")))
(DFunDef false "tailDeclFaults" ((PVar "declared") (PVar "d")) (EBinOp "++" (EBinOp "++" (EApp (EVar "localRefFaults") (EVar "d")) (EApp (EApp (EVar "localGlobalFaults") (EVar "declared")) (EVar "d"))) (EApp (EVar "declOriginFaults") (EVar "d"))))
(DTypeSig true "globalStanding" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyCon "GlobalStanding")))))
(DFunDef false "globalStanding" ((PVar "mctx")) (EBlock (DoLet false false (PVar "declared") (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "markSetsRef") "value") (arm (PCon "Some" (PVar "ms")) () (EFieldAccess (EVar "ms") "msDeclared")) (arm (PCon "None") () (ELam (PWild) (EVar "True"))))) (DoLet false false (PVar "supplied") (EApp (EVar "suppliedFrom") (EVar "mctx"))) (DoExpr (ELam ((PVar "n") (PVar "i")) (EIf (EApp (EVar "not") (EApp (EVar "declared") (EVar "i"))) (EVar "Undeclared") (EIf (EApp (EApp (EVar "supplied") (EVar "n")) (EVar "i")) (EVar "Stands") (EVar "Missupplied")))))))
(DTypeSig false "suppliedFrom" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyCon "Bool")))))
(DFunDef false "suppliedFrom" ((PVar "mctx")) (EBlock (DoLet false false (PVar "own") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (DoExpr (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "seedOut") "value") "msSuppliers") (arm (PCon "None") () (ELam (PWild PWild) (EVar "True"))) (arm (PCon "Some" (PVar "rows")) () (ELam ((PVar "n") (PAs "i" (PCon "Ident" (PVar "ns") PWild PWild))) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "ns") (EVar "NsCtor")) (EBinOp "==" (EApp (EVar "identModule") (EVar "i")) (EVar "own"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "rows")) (arm (PCon "Some" (PCon "Some" (PVar "key"))) () (EBinOp "==" (EVar "key") (EApp (EVar "identKey") (EVar "i")))) (arm PWild () (EApp (EApp (EVar "contains") (EApp (EVar "identModule") (EVar "i"))) (EListLit (ELit (LString "core")) (ELit (LString "runtime")))))))))))))
(DTypeSig false "reportRefFaults" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyCon "Unit"))))
(DFunDef false "reportRefFaults" ((PVar "mctx") (PVar "faults")) (EBlock (DoLet false false (PVar "mid") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "f")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TInternalStamp")) (EApp (EVar "refFaultLoc") (EVar "f"))) (EApp (EVar "refFaultMessage") (EVar "f"))))) (EApp (EApp (EApp (EVar "clauseOneIn") (EVar "mid")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "mid")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRejected")))) (EVar "faults"))))))
(DTypeSig false "spelledFor" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CheckRunSeed") (TyCon "CheckRunSeed"))))))
(DFunDef false "spelledFor" ((PVar "gctx") (PVar "mid") (PVar "aliases") (PVar "seed")) (ERecordUpdate (EVar "seed") ((fa "crsOracle" (ERecordUpdate (EFieldAccess (EVar "seed") "crsOracle") ((fa "keySpelling" (EApp (EApp (EApp (EVar "ctorSpelling") (EVar "gctx")) (EVar "mid")) (EVar "aliases")))))))))
(DTypeSig false "ctorSpelling" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "ctorSpelling" ((PVar "gctx") (PVar "mid") (PVar "aliases") (PVar "key")) (EMatch (EFieldAccess (EFieldAccess (EVar "gctx") "markSetsRef") "value") (arm (PCon "None") () (EVar "key")) (arm (PCon "Some" (PVar "ms")) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "identityName") (EVar "key"))) (DoLet false false (PVar "denotesKey") (ELam ((PVar "spelled")) (EMatch (EApp (EApp (EApp (EFieldAccess (EVar "ms") "msNamespace") (EVar "mid")) (EVar "NsCtor")) (EVar "spelled")) (arm (PCon "Some" (PCon "Global" (PVar "i"))) () (EBinOp "==" (EApp (EApp (EVar "ifaceIdentity") (EApp (EVar "OriginModule") (EApp (EVar "identModule") (EVar "i")))) (EVar "name")) (EVar "key"))) (arm PWild () (EVar "False"))))) (DoExpr (EApp (EApp (EVar "optionOr") (EVar "key")) (EApp (EApp (EVar "find") (EVar "denotesKey")) (EBinOp "::" (EVar "name") (EApp (EApp (EVar "map") (ELam ((PVar "a")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (EVar "aliases"))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_mark") ((mem "beginModuleMarking" false) (mem "finishModuleMarking" false) (mem "markGroupClauses" false) (mem "markRecursiveOccurrences" false) (mem "preludeDictNamesIn" false) (mem "scopeClassIn" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "stage_count") ((mem "enterPass" false))))
(DUse false (UseGroup ("support" "region") ((mem "RegionSite" true) (mem "withRegion" false))))
(DUse false (UseGroup ("frontend" "resolved_check") ((mem "GlobalStanding" true) (mem "RefFault" false) (mem "clauseGlobalFaults" false) (mem "clauseOneIn" false) (mem "clauseRefFaults" false) (mem "declOriginFaults" false) (mem "localGlobalFaults" false) (mem "localRefFaults" false) (mem "refFaultLoc" false) (mem "refFaultMessage" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "binopDispatchMethod" false) (mem "unopMethod" false) (mem "BinderId" true) (mem "ConPayload" true) (mem "EvId" false) (mem "NameRef" true) (mem "Route" false) (mem "Decl" true) (mem "Expr" true) (mem "FunClause" true) (mem "Ident" true) (mem "LetBind" true) (mem "Loc" true) (mem "Ns" true) (mem "Pat" true) (mem "PropParam" true) (mem "Super" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "UseMember" true) (mem "UsePath" true) (mem "Variant" true) (mem "identModule" false) (mem "identityName" false) (mem "ifaceIdentity" false) (mem "mkIdent" false) (mem "orElseLoc" false))))
(DUse false (UseGroup ("types" "scopes") ((mem "ScopeOwner" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DeclaredIndices" true) (mem "emptyMethodRowUniverse" false) (mem "qualPrepend" false) (mem "QualTable" false) (mem "MethodSchemeRow" false) (mem "MethodRowUniverse" true) (mem "AliasKeyBinding" true) (mem "funSlotTableWithout" false) (mem "setFunConstraintDeclared" false) (mem "setMethodPredicateSlots" false) (mem "ScopeClass" true) (mem "BuiltinClasses" true) (mem "CeRow" true) (mem "CheckRunSeed" true) (mem "ClassEnv" true) (mem "ConstraintReg" true) (mem "DeclaringBinder" true) (mem "WrittenContext" true) (mem "DeclEnvModule" true) (mem "DynCtx" true) (mem "DeclEnvs" true) (mem "OverlayHit" true) (mem "DrainFinding" true) (mem "EnvBinding" true) (mem "GoalKind" true) (mem "GraphCtx" true) (mem "GraphMarks" true) (mem "GroupCtx" true) (mem "HeldVerdict" true) (mem "ImplEnv" true) (mem "LiveGoal" true) (mem "LocalBinder" true) (mem "MethodPredicateSlot" true) (mem "ModuleBindings" true) (mem "ModuleCtx" true) (mem "ModuleMarking" true) (mem "ModuleSeed" true) (mem "NumBoundary" true) (mem "NumBoundaryDisposition" true) (mem "NumGuard" true) (mem "ObligationSite" true) (mem "RecordInfo" true) (mem "ScopedMember" true) (mem "ScopedScheme" true) (mem "StampCtx" true) (mem "TcEnv" true) (mem "UObligation" true) (mem "dynFor" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true) (mem "Scheme" true) (mem "Tyvar" true) (mem "VecObl" true) (mem "normalize" false) (mem "ppSchemeCon" false))))
(DUse false (UseGroup ("map") ((mem "Map" false) (mem "entries" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("support" "name_index") ((mem "niFromPairs" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omDelete" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("types" "registry") ((mem "identKey" false) (mem "regKeyOfTab" false) (mem "regKeyRender" false) (mem "SpellingPop" false) (mem "spEmpty" false) (mem "spInsert" false) (mem "spLookup" false) (mem "spLookupIdent" false))))
(DUse false (UseGroup ("types" "effect_solver") ((mem "SummaryFailure" false))))
(DUse false (UseGroup ("types" "publish") ((mem "EntryTables" true) (mem "PubScheme" true) (mem "ScopeNames" true) (mem "TcDiag" true) (mem "Behind" true) (mem "freezePub" false) (mem "freezeRows" false) (mem "noEntryTables" false) (mem "publishBindings" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "aliasTable" false) (mem "ordinaryEnvBinding" false) (mem "addCtor" false) (mem "bindingWithStandalone" false) (mem "ceLookupAt" false) (mem "ceRowDoneKey" false) (mem "ceRowIface" false) (mem "ceRowIfaceName" false) (mem "ceRowLoc" false) (mem "ceRowOrd" false) (mem "ceRowSupers" false) (mem "ceRowsVisibleAt" false) (mem "aliasOwnAt" false) (mem "aliasUniverseAt" false) (mem "declEnvRowVisible" false) (mem "declEnvSiblingSees" false) (mem "declEnvVisibleTo" false) (mem "declEnvsOrdOf" false) (mem "declTopFnNames" false) (mem "emptyMethodModulePredicateSlots" false) (mem "extendBindings" false) (mem "extendLocalVar" false) (mem "extendMethodRows" false) (mem "extendTermBindings" false) (mem "extendVars" false) (mem "funDefs" false) (mem "ieUniverse" false) (mem "ieScopedFor" false) (mem "ifaceMethodNames" false) (mem "ifaceTabKey" false) (mem "importedBindings" false) (mem "importLocFor" false) (mem "legacyMethodSchemes" false) (mem "methodRowsByIdentity" false) (mem "methodSlotKey" false) (mem "namesToSet" false) (mem "publicDataDecl" false) (mem "publicDataDecls" false) (mem "withCtors" false))))
(DUse false (UseGroup ("types" "tc_decls") ((mem "addFieldOwners" false) (mem "astTypeFreshTbl" false) (mem "builtinClassesGo" false) (mem "builtinClassesOf" false) (mem "declEnvSeedDataUniverse" false) (mem "ifaceMethodSchemeRows" false) (mem "methodContexts" false) (mem "importerDefiners" false) (mem "isAliasDecl" false) (mem "withDeclaredKinds" false) (mem "loadDataUniverse" false) (mem "recordDeclKinds" false) (mem "registerAllData" false) (mem "registerAllDataScoped" false) (mem "registerData" false) (mem "rejectCyclicAliases" false) (mem "numLitRowIn" false) (mem "sigToScheme" false))))
(DUse false (UseGroup ("types" "tc_scope") ((mem "withoutAliasRows" false) (mem "isAliasRowName" false) (mem "aliasConstraintEntries" false) (mem "aliasMethodSpellings" false) (mem "aliasQualifiedMethodEntries" false) (mem "annotateImportedMethodRows" false) (mem "declCtorNamed" false) (mem "importedMemberBindingNames" false) (mem "insertCtorPop" false) (mem "insertRecordPop" false) (mem "nameableIfaceMethodSet" false) (mem "nameableIfaceRows" false) (mem "reportAmbiguousImportsIn" false) (mem "resolveMemberRows" false) (mem "schemeOblEntriesFor" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "dedupI" false) (mem "groupArgUnboundIds" false) (mem "monoScheme" false) (mem "monoUnboundIds" false) (mem "monoVarCells" false) (mem "schemeMono" false) (mem "tconBuiltin" false) (mem "testExpectation" false) (mem "tyvarId" false) (mem "unquantifiedAuthIds" false) (mem "unquantifiedRowIds" false) (mem "effectCells" false) (mem "substMono" false) (mem "schemeIds" false) (mem "effectRoots" false) (mem "authIdsIn" false) (mem "loneAuthIds" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "contains" false) (mem "dedupBy" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "orElseOpt" false) (mem "reverseL" false) (mem "zipL" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("types" "tc_occurrence") ((mem "argDispatchIndicesById" false))))
(DUse false (UseGroup ("types" "stored_reads") ((mem "valueOwner" false))))
(DUse false (UseGroup ("types" "tc_init") ((mem "InitInputs" true) (mem "StoredFacts" false) (mem "InitViolation" true) (mem "aliasImports" false) (mem "bindsValue" false) (mem "initInputsAt" false) (mem "initOrder" false) (mem "initRulesAndOrder" false) (mem "initValueGraphOf" false) (mem "narrowSolvedSites" false) (mem "narrowablePart" false) (mem "storeRowsOf" false) (mem "storedDefsOf" false) (mem "storedFactsAt" false))))
(DUse false (UseGroup ("types" "value_main") ((mem "MainSpelling" true) (mem "definesTopMain" false) (mem "mainUseSite" false) (mem "mainUsedMsg" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "equateGoalIndices" false) (mem "returnPosMethodNames" false) (mem "goalsMark" false) (mem "goalsSince" false) (mem "goalWindowOf" false) (mem "improveByUniqueImpl" false) (mem "outerRigidIds" false) (mem "refileDeterminedRows" false) (mem "settleDeterminedReads" false) (mem "uOblArgs" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "authvarId" false) (mem "authVars" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DUse false (UseGroup ("types" "tc_carried") ((mem "goalRoles" false) (mem "goalsReachingOut" false) (mem "quantifyStatedContext" false) (mem "suppliedByContext" false))))
(DUse false (UseGroup ("types" "tc_effects") ((mem "DeclaredBy" true) (mem "DeclaredContract" true) (mem "beginEffectContract" false) (mem "beginEffectSummaryScope" false) (mem "borrowedEffectCells" false) (mem "checkEffectEscape" false) (mem "checkUndeterminedRetEffVars" false) (mem "closeModuleRows" false) (mem "finishEffectContract" false) (mem "holdDeclared" false) (mem "releaseDeclared" false) (mem "finishEffectSummaryScopeKeeping" false) (mem "flushPendingEscapes" false) (mem "freshEffectSummary" false) (mem "memberEffectRoots" false) (mem "reportEffectSummaryFailures" false))))
(DUse false (UseGroup ("types" "tc_grants") ((mem "clausesOf" false) (mem "recordForcedBound" false) (mem "recordForcedFileBound" false) (mem "recordMethodGrants" false) (mem "recordTopGrants" false) (mem "settleModuleFileBounds" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "mctxAtIfSome" false) (mem "callUOblsWindow" false) (mem "checkRunResidue" false) (mem "currentScopeStore" false) (mem "dynAtIfSome" false) (mem "dynJudging" false) (mem "envAtIfSome" false) (mem "freshModuleCtx" false) (mem "mctxAt" false) (mem "plainModuleSeed" false) (mem "seedCheckRunOver" false) (mem "wMark" false) (mem "wWindow" false))))
(DUse false (UseGroup ("frontend" "exhaust") ((mem "OracleAcc" false))))
(DUse false (UseGroup ("types" "tc_solve_check") ((mem "callOblsWindow" false) (mem "checkCallObligationsU" false) (mem "checkWrittenContext" false) (mem "defaultLiveNumRoots" false) (mem "gateRefutesSigned" false) (mem "declaredPredicateSlots" false) (mem "withKnownSupers" false) (mem "finalizeNumBoundary" false) (mem "numGoalsByVar" false) (mem "funSlotTableAfterPass" false) (mem "idSetOf" false) (mem "numConstrainedIds" false) (mem "registerConstraintRegs" false) (mem "registerInferredConstraints" false) (mem "rejectUndeterminedVectors" false) (mem "rejectUnsuppliedCalls" false) (mem "rejectWithheldAmbiguity" false) (mem "setModulePredicateSlots" false) (mem "settleWrittenGoals" false) (mem "tiedSurvivors" false) (mem "undeterminedVectorVerdict" false))))
(DUse false (UseGroup ("types" "tc_global") ((mem "calleeNumObls" false) (mem "checkCoherence" false) (mem "checkGradedImplHeads" false) (mem "checkImplCompletenessMap" false) (mem "checkPhantomMethods" false) (mem "checkSuperImpls" false) (mem "inferDefaultBodies" false) (mem "inferUserImplBodies" false) (mem "numCallObls" false))))
(DUse false (UseGroup ("types" "tc_stamp") ((mem "InitStep" false) (mem "drainStampQueueArming" false) (mem "enqueueStampCtx" false))))
(DUse false (UseGroup ("types" "tc_error_causes") ((mem "importedInt" false) (mem "reportsByCause" false))))
(DUse false (UseGroup ("types" "tc_lambda_hint") ((mem "lambdaParamHelps" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "openScope" false) (mem "captureScope" false) (mem "closeScope" false) (mem "enterLevel" false) (mem "exitLevel" false) (mem "freshVar" false) (mem "generalize" false) (mem "isPoisoned" false) (mem "lookupSchemeObls" false) (mem "qualConstraintKey" false) (mem "resolvePendingJoins" false) (mem "rowInto" false) (mem "settleFieldReads" false) (mem "settlePatLitsDeclared" false) (mem "unify" false) (mem "unifyIn" false) (mem "unifyInto" false) (mem "widenOpenedFor" false) (mem "bindRow" false) (mem "freshEffvar" false) (mem "producedSlotCovariants" false) (mem "refusedVar" false))))
(DUse false (UseGroup ("types" "tc_decls_types") ((mem "checkDeclaredKinds" false) (mem "checkImplOrphans" false) (mem "implHeadStands" false) (mem "kindScopeOf" false) (mem "checkDeclAuthorityUses" false) (mem "checkEffectParams" false) (mem "checkExternAliases" false) (mem "refuseBinderRow" false))))
(DUse false (UseGroup ("types" "tc_infer") ((mem "checkDeferredMatches" false) (mem "checkFixedWidthLiterals" false) (mem "settleIndexDiscards" false) (mem "checkWideLiterals" false) (mem "contractBinding" false) (mem "declareRigidVars" false) (mem "inferExpected" false) (mem "inferMemberClauses" false) (mem "preunifySigsEx" false) (mem "valueSpanLoc" false))))
(DUse false (UseGroup ("types" "tc_groups") ((mem "GoalMarks" true) (mem "checkLetRecDecls" false) (mem "checkRecursiveValue" false) (mem "checkSigsEscaped" false) (mem "checkSigsFixedByExpansive" false) (mem "checkSigsOverExpansive" false) (mem "checkSigsTooGeneral" false) (mem "publishContracts" false) (mem "standingSignatures" false) (mem "declRefNames" false) (mem "depGraphMap" false) (mem "groupCallGoals" false) (mem "groupClauses" false) (mem "groupNames" false) (mem "isLetrecGroup" false) (mem "isSyntacticLambda" false) (mem "memberForce" false) (mem "memberVerdicts" false) (mem "determineGoals" false) (mem "nestedRequireGoals" false) (mem "contextualMembers" false) (mem "quantifiableAuthorities" false) (mem "registerSchemeObligations" false) (mem "quantifyGoalVars" false) (mem "sccProtectedSignatureIds" false) (mem "sccSchemes" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "cyclicSuperIfaceMsg" false) (mem "cyclicValueHelp" false) (mem "cyclicValueMsg" false) (mem "openExportHelp" false) (mem "openExportMsg" false) (mem "ordinalSentinelMsg" false) (mem "topLevelEffectMsg" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" true) (mem "EffRow" true) (mem "Effvar" true) (mem "builtinLabel" false) (mem "effrowNorm" false) (mem "effvarId" false) (mem "pureRow" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "exprSpanLoc" false) (mem "joinLocs" false) (mem "moduleAliases" false))))
(DUse false (UseGroup ("types" "tc_foreign") ((mem "claimSymbols" false) (mem "directExternSigs" false) (mem "externDecls" false) (mem "foreignSymbolsOf" false) (mem "ffiCheckExternsCrossable" false) (mem "ffiCheckExternsLabelled" false) (mem "ffiCheckExternSymbols" false) (mem "ffiStampMode" false) (mem "nonGeneratedExternDecls" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "firstExprLoc" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "stampDeclWith" false) (mem "stampTopScope" false))))
(DUse false (UseGroup ("types" "iface_spelling") ((mem "usePathsOf" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "head" false) (mem "last" false) (mem "partition" false) (mem "take" false) (mem "updateAt" false))))
(DUse false (UseGroup ("string") ((mem "splitOnce" false) (mem "stripPrefix" false))))
(DUse false (UseGroup ("types" "effect_bindings") ((mem "newBindingSummary" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "leavingSaidErrors" false) (mem "pushTypeError" false) (mem "pushTypeErrorAt" false) (mem "pushTypeErrorHelpFixAt" false) (mem "pushTypeErrorOnce" false) (mem "typeScopeIn" false))))
(DUse false (UseGroup ("types" "tc_elab") ((mem "selfDeclArities" false) (mem "selfDeclMask" false))))
(DUse false (UseGroup ("types" "tc_pat") ((mem "recordBinderType" false) (mem "recordHoverBinder" false) (mem "settleDeferredPatLits" false))))
(DUse false (UseGroup ("types" "tc_infer_records") ((mem "recordFieldNames" false))))
(DUse false (UseGroup ("types" "invocation_basis") ((mem "recordInvocationView" false))))
(DUse false (UseGroup ("types" "tc_decls_variance") ((mem "seedParamPolarityFixpointScoped" false))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "carriedRows" false) (mem "explicitOverWild" false) (mem "exportedValueNames" false) (mem "namesWritten" false) (mem "pubUsePaths" false) (mem "useModId" false) (mem "writtenImportsOf" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DUse false (UseAlias ("types" "effect_solver") "EffectSolver"))
(DUse false (UseAlias ("types" "scopes") "Scopes"))
(DTypeSig false "graphMarksNow" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Unit") (TyCon "GraphMarks"))))
(DFunDef false "graphMarksNow" ((PVar "gctx") PWild) (ERecordCreate "GraphMarks" ((fa "mGoals" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "goalsN") "value")) (fa "mNumlit" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "numlitN") "value")))))
(DTypeSig false "recordModuleStart" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "recordModuleStart" ((PVar "gctx") (PVar "mid")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "moduleRanges")) (EBinOp "::" (ETuple (EVar "mid") (EApp (EApp (EVar "graphMarksNow") (EVar "gctx")) (ELit LUnit))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "moduleRanges") "value"))))
(DTypeSig false "mapLocalSchemes" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "LocalBinder")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "mapLocalSchemes" ((PVar "mctx")) (EApp (EMethodRef "map") (ELam ((PVar "b")) (ETuple (EFieldAccess (EVar "b") "lbName") (ERecordCreate "PubScheme" ((fa "psScheme" (EApp (EApp (EVar "generalize") (EVar "mctx")) (EFieldAccess (EVar "b") "lbMono"))) (fa "psContext" (EFieldAccess (EVar "b") "lbContext")))) (EFieldAccess (EVar "b") "lbLoc")))))
(DTypeSig false "seedBuiltinClasses" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit")))))
(DFunDef false "seedBuiltinClasses" ((PVar "gctx") (PVar "mid") (PVar "prog")) (EIf (EBinOp "==" (EVar "mid") (EVar "preludeModuleId")) (EBlock (DoLet false false (PVar "seeded") (EApp (EVar "builtinClassesOf") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "builtinClassesRef")) (EVariantUpdate "BuiltinClasses" (EVar "seeded") ((fa "bcPreludeSeeded" (EApp (EVar "isNonEmptyL") (EVar "prog")))))))) (EIf (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "builtinClassesRef") "value") "bcPreludeSeeded") (ELit LUnit) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "builtinClassesRef")) (EApp (EApp (EVar "builtinClassesGo") (EVar "prog")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "builtinClassesRef") "value"))))))
(DTypeSig false "recordTopBinderTypes" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Scheme")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit")))))
(DFunDef false "recordTopBinderTypes" ((PVar "gctx") (PVar "schemes") (PVar "decls")) (EBlock (DoLet false false (PVar "signed") (EApp (EApp (EVar "signedTopNames") (EVar "decls")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EVar "recordTopDeclBinderTypes") (EVar "gctx")) (EVar "schemes")) (EVar "signed"))) (EVar "decls")))))
(DTypeSig false "signedTopNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "signedTopNames" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "signedTopNames" ((PCons (PCon "DTypeSig" PWild (PVar "n") PWild PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "signedTopNames") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "acc"))))
(DFunDef false "signedTopNames" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "signedTopNames") (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "acc")))
(DFunDef false "signedTopNames" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "signedTopNames") (EVar "rest")) (EVar "acc")))
(DTypeSig false "recordTopDeclBinderTypes" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Scheme")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Decl") (TyCon "Unit"))))))
(DFunDef false "recordTopDeclBinderTypes" ((PVar "gctx") (PVar "schemes") (PVar "signed") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "DFunDef" PWild (PVar "n") (PVar "ps") PWild PWild (PVar "bid"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordTopFunBinderType") (EVar "gctx")) (EVar "schemes")) (EVar "signed")) (EVar "n")) (EVar "bid")) (EApp (EVar "listLen") (EVar "ps")))) (clause ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "b")) (EMatch (EVar "b") (arm (PCon "LetBind" (PVar "n") (PVar "clauses") PWild (PVar "bid")) () (EMatch (EVar "clauses") (arm (PCons (PCon "FunClause" (PVar "ps") PWild) PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordTopFunBinderType") (EVar "gctx")) (EVar "schemes")) (EVar "signed")) (EVar "n")) (EVar "bid")) (EApp (EVar "listLen") (EVar "ps")))) (arm (PList) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordTopFunBinderType") (EVar "gctx")) (EVar "schemes")) (EVar "signed")) (EVar "n")) (EVar "bid")) (ELit (LInt 0))))))))) (ELit LUnit)) (EVar "binds"))) (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause (PWild) (ELit LUnit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "recordTopFunBinderType" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Scheme")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyFun (TyCon "Int") (TyCon "Unit"))))))))
(DFunDef false "recordTopFunBinderType" ((PVar "gctx") (PVar "schemes") (PVar "signed") (PVar "n") (PVar "bid") (PVar "arity")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "schemes")) (arm (PCon "Some" (PVar "sch")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordBinderType") (EVar "gctx")) (EVar "bid")) (EVar "n")) (EApp (EVar "schemeMono") (EVar "sch"))) (EApp (EVar "Some") (EVar "arity"))) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "signed")))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "checkInterfaceCycles" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "checkInterfaceCycles" (PWild PWild (PVar "ce") PWild) (EIf (EFieldAccess (EVar "ce") "ceAcyclic") (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "checkInterfaceCycles" ((PVar "mctx") (PVar "prog") (PVar "ce") (PVar "cur")) (EBlock (DoLet false false (PVar "done") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "envs") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value")) (DoLet false false (PVar "closure") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EFieldAccess (EVar "envs") "deReach")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "row")) (EIf (EApp (EApp (EApp (EVar "ceRowInClosure") (EVar "closure")) (EVar "cur")) (EVar "row")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkOneIfaceCycle") (EVar "mctx")) (EVar "prog")) (EVar "ce")) (EVar "cur")) (EVar "done")) (EVar "row")) (ELit LUnit)))) (EApp (EApp (EVar "ceRowsVisibleAt") (EVar "cur")) (EVar "ce"))))))
(DTypeSig false "ceRowInClosure" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Int") (TyFun (TyCon "CeRow") (TyCon "Bool")))))
(DFunDef false "ceRowInClosure" ((PVar "closure") (PVar "cur") (PVar "row")) (EBinOp "||" (EBinOp "==" (EApp (EVar "ceRowOrd") (EVar "row")) (EVar "cur")) (EMatch (EFieldAccess (EApp (EVar "ceRowIface") (EVar "row")) "irOrigin") (arm (PCon "OriginModule" (PVar "owner")) () (EApp (EApp (EVar "omHasKey") (EVar "owner")) (EVar "closure"))) (arm PWild () (EVar "True")))))
(DTypeSig false "runFinalChecks" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ClassEnv") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "ImplEnv") (TyFun (TyCon "ImplEnv") (TyFun (TyCon "Int") (TyCon "Unit"))))))))))
(DFunDef false "runFinalChecks" ((PVar "mctx") (PVar "mid") (PVar "cohDecls") (PVar "ownCe") (PVar "cycCe") (PVar "cohIe") (PVar "cycIe") (PVar "cur")) (EBlock (DoExpr (EApp (EApp (EVar "ordinalSentinelGuard") (EVar "mctx")) (EVar "cur"))) (DoExpr (EApp (EApp (EApp (EVar "checkCoherence") (EVar "mctx")) (EVar "cohIe")) (EVar "cur"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkImplOrphans") (EVar "mctx")) (EVar "mid")) (EVar "cohIe")) (EVar "cur"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkInterfaceCycles") (EVar "mctx")) (EVar "cohDecls")) (EVar "cycCe")) (EVar "cur"))) (DoExpr (EApp (EApp (EApp (EVar "checkPhantomMethods") (EVar "mctx")) (EVar "ownCe")) (EVar "cur"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "checkSuperImpls") (EVar "mctx")) (EVar "cohDecls")) (EVar "cycCe")) (EVar "cycIe")) (EVar "cur")))))
(DTypeSig false "ordinalSentinelGuard" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "ordinalSentinelGuard" ((PVar "mctx") (PVar "cur")) (EIf (EApp (EVar "ordinalIsSentinel") (EVar "cur")) (EApp (EApp (EApp (EVar "pushTypeErrorOnce") (EVar "mctx")) (EVar "TInternalOrdinal")) (EVar "ordinalSentinelMsg")) (EIf (EVar "otherwise") (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ordinalIsSentinel" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "ordinalIsSentinel" ((PVar "cur")) (EBinOp "<" (EVar "cur") (ELit (LInt 0))))
(DTypeSig false "checkOneIfaceCycle" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyCon "CeRow") (TyCon "Unit"))))))))
(DFunDef false "checkOneIfaceCycle" ((PVar "mctx") (PVar "prog") (PVar "ce") (PVar "cur") (PVar "done") (PVar "row")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "ceRowDoneKey") (EVar "row"))) (EUnOp "!" (EVar "done")))) (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "pushTypeError") (EApp (EApp (EVar "mctxAt") (EApp (EApp (EApp (EApp (EVar "cycleReportLoc") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deReach")) (EVar "prog")) (EVar "cur")) (EVar "row"))) (EVar "mctx"))) (EVar "TCyclicSuperinterface"))) (EApp (EApp (EApp (EApp (EApp (EVar "ifaceDfsCycle") (EVar "ce")) (EVar "cur")) (EVar "done")) (EApp (EApp (EVar "onPath") (EVar "row")) (EVar "emptyCyclePath"))) (EVar "row"))) (ELit LUnit)))
(DTypeSig false "cycleReportLoc" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyFun (TyCon "CeRow") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "cycleReportLoc" ((PVar "reach") (PVar "prog") (PVar "cur") (PVar "row")) (EIf (EBinOp "==" (EApp (EVar "ceRowOrd") (EVar "row")) (EVar "cur")) (EApp (EVar "ceRowLoc") (EVar "row")) (EIf (EVar "otherwise") (EMatch (EFieldAccess (EApp (EVar "ceRowIface") (EVar "row")) "irOrigin") (arm (PCon "OriginModule" (PVar "owner")) () (EApp (EApp (EApp (EVar "importLocFor") (EVar "reach")) (EVar "prog")) (EVar "owner"))) (arm PWild () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DData Private "CyclePath" () ((variant "CyclePath" (ConPos (TyApp (TyCon "List") (TyCon "CeRow")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))) ())
(DTypeSig false "emptyCyclePath" (TyCon "CyclePath"))
(DFunDef false "emptyCyclePath" () (EApp (EApp (EVar "CyclePath") (EListLit)) (EVar "omEmpty")))
(DTypeSig false "onPath" (TyFun (TyCon "CeRow") (TyFun (TyCon "CyclePath") (TyCon "CyclePath"))))
(DFunDef false "onPath" ((PVar "row") (PCon "CyclePath" (PVar "rows") (PVar "keys"))) (EApp (EApp (EVar "CyclePath") (EBinOp "::" (EVar "row") (EVar "rows"))) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "ceRowDoneKey") (EVar "row"))) (ELit LUnit)) (EVar "keys"))))
(DTypeSig false "ifaceDfsCycle" (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyCon "CyclePath") (TyFun (TyCon "CeRow") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "ifaceDfsCycle" ((PVar "ce") (PVar "cur") (PVar "done") (PVar "path") (PVar "current")) (EBlock (DoLet false false (PVar "msgs") (EApp (EApp (EApp (EApp (EApp (EVar "ifaceDfsCycleSupers") (EVar "ce")) (EVar "cur")) (EVar "done")) (EVar "path")) (EApp (EVar "ceRowSupers") (EVar "current")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "done")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "ceRowDoneKey") (EVar "current"))) (ELit LUnit)) (EUnOp "!" (EVar "done"))))) (DoExpr (EVar "msgs"))))
(DTypeSig false "ifaceDfsCycleSupers" (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyCon "CyclePath") (TyFun (TyApp (TyCon "List") (TyCon "Super")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "ifaceDfsCycleSupers" ((PVar "ce") (PVar "cur") (PVar "done") (PVar "path") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PRec "Super" ((rf "superHead" (PVar "superName")) (rf "superOrigin" (PVar "so"))) false) (PVar "rest"))) (EBlock (DoLet false false (PVar "msgs1") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ifaceDfsCycleOneSuper") (EVar "ce")) (EVar "cur")) (EVar "done")) (EVar "path")) (EVar "so")) (EVar "superName"))) (DoExpr (EBinOp "++" (EVar "msgs1") (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "ifaceDfsCycleOneSuper" (TyFun (TyCon "ClassEnv") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyCon "CyclePath") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "ifaceDfsCycleOneSuper" ((PVar "ce") (PVar "cur") (PVar "done") (PVar "path") (PVar "so") (PVar "superName")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EVar "so")) (EVar "superName")))) (DoLet false false (PVar "rendered") (EApp (EVar "regKeyRender") (EVar "key"))) (DoLet false false (PCon "CyclePath" (PVar "rows") (PVar "keys")) (EVar "path")) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "rendered")) (EVar "keys")) (EListLit (EApp (EVar "cyclicSuperIfaceMsg") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "ceRowIfaceName")) (EApp (EVar "reverseL") (EVar "rows"))) (EListLit (EVar "superName"))))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "rendered")) (EUnOp "!" (EVar "done"))) (EListLit) (EMatch (EApp (EApp (EApp (EVar "ceLookupAt") (EVar "key")) (EVar "cur")) (EVar "ce")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "r")) () (EApp (EApp (EApp (EApp (EApp (EVar "ifaceDfsCycle") (EVar "ce")) (EVar "cur")) (EVar "done")) (EApp (EApp (EVar "onPath") (EVar "r")) (EVar "path"))) (EVar "r")))))))))
(DTypeSig false "growMethodRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "MethodSchemeRow")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "MethodRowUniverse"))))))
(DFunDef false "growMethodRows" ((PVar "mctx") (PVar "prior") (PVar "own") (PVar "prog")) (EBlock (DoLet false false (PVar "read") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "universeMethodRowsRef") "value")) (DoLet false false (PVar "unread") (EApp (EApp (EApp (EVar "unreadInterfaces") (EFieldAccess (EVar "read") "mruIfaces")) (EVar "prior")) (EListLit))) (DoLet false false (PVar "withPrior") (EIf (EApp (EVar "isEmptyL") (EVar "unread")) (EVar "read") (EApp (EApp (EApp (EVar "withDeclaredKinds") (EVar "mctx")) (EVar "prior")) (ELam (PWild) (EApp (EApp (EVar "leavingSaidErrors") (EVar "mctx")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "addMethodRows") (EVar "mctx")) (EVar "unread")) (EApp (EApp (EVar "ifaceMethodSchemeRows") (EVar "mctx")) (EVar "unread"))) (EVar "read")))))))) (DoLet false false (PVar "grown") (EApp (EApp (EApp (EApp (EVar "addMethodRows") (EVar "mctx")) (EVar "prog")) (EVar "own")) (EVar "withPrior"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "universeMethodRowsRef")) (EVar "grown"))) (DoExpr (EVar "grown"))))
(DTypeSig false "unreadInterfaces" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "unreadInterfaces" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "unreadInterfaces" ((PVar "seen") (PCons (PVar "d") (PVar "rest")) (PVar "acc")) (EMatch (EApp (EVar "ifaceReadKey") (EVar "d")) (arm (PCon "Some" (PVar "key")) ((GBool (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "seen")))) (EVar "acc")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EVar "unreadInterfaces") (EVar "seen")) (EVar "rest")) (EBinOp "::" (EVar "d") (EVar "acc")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "unreadInterfaces") (EVar "seen")) (EVar "rest")) (EVar "acc")))))
(DTypeSig false "ifaceReadKey" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "ifaceReadKey" ((PRec "DInterface" ((rf "name" None) (rf "ifaceOrigin" None)) true)) (EApp (EVar "Some") (EApp (EVar "regKeyRender") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EVar "ifaceOrigin")) (EVar "name"))))))
(DFunDef false "ifaceReadKey" (PWild) (EVar "None"))
(DTypeSig false "addMethodRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "MethodSchemeRow")) (TyFun (TyCon "MethodRowUniverse") (TyCon "MethodRowUniverse"))))))
(DFunDef false "addMethodRows" ((PVar "mctx") (PVar "decls") (PVar "rows") (PVar "known")) (ERecordCreate "MethodRowUniverse" ((fa "mruRows" (EApp (EApp (EVar "methodRowsByIdentity") (EVar "rows")) (EFieldAccess (EVar "known") "mruRows"))) (fa "mruIfaces" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filterMap") (EVar "ifaceReadKey")) (EVar "decls"))) (EFieldAccess (EVar "known") "mruIfaces"))) (fa "mruSlots" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "row")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "methodSlotKey") (EFieldAccess (EVar "row") "msrIface")) (EFieldAccess (EVar "row") "msrName"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EFieldAccess (EVar "row") "msrMethodSlots")) (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "acc"))) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EApp (EVar "Some") (EFieldAccess (EVar "row") "msrMethodSlots"))) (EVar "acc"))))))) (EFieldAccess (EVar "known") "mruSlots")) (EVar "rows"))) (fa "mruNumLit" (EApp (EApp (EMethodRef "orElse") (EFieldAccess (EVar "known") "mruNumLit")) (EApp (EApp (EVar "numLitRowIn") (EVar "mctx")) (EVar "rows")))) (fa "mruReturnPos" (EApp (EApp (EVar "omFromNames") (EApp (EVar "returnPosMethodNames") (EVar "decls"))) (EFieldAccess (EVar "known") "mruReturnPos"))))))
(DTypeSig true "checkBodyImpl" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "CheckRunSeed") (TyFun (TyCon "ModuleSeed") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyCon "ModuleBindings") (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ModuleCtx")))))))))
(DFunDef false "checkBodyImpl" ((PVar "gctx") (PVar "runSeed") (PVar "moduleSeed") (PVar "mid") (PVar "priorIfaces") (PVar "prog0")) (EBlock (DoLet false true (PVar "body") (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkBodyInRegion") (EVar "gctx")) (EVar "runSeed")) (EVar "moduleSeed")) (EVar "mid")) (EVar "priorIfaces")) (EVar "prog0")))) (DoExpr (EApp (EApp (EVar "withRegion") (EVar "CheckModuleBody")) (EVar "body")))))
(DTypeSig false "checkBodyInRegion" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "CheckRunSeed") (TyFun (TyCon "ModuleSeed") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyCon "ModuleBindings") (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ModuleCtx")))))))))
(DFunDef false "checkBodyInRegion" ((PVar "gctx") (PVar "runSeed") (PVar "moduleSeed") (PVar "mid") (PVar "priorIfaces") (PVar "prog0")) (EBlock (DoLet false false (PVar "seed") (EFieldAccess (EVar "moduleSeed") "msSchemes")) (DoLet false false (PVar "mctx") (EApp (EApp (EApp (EVar "freshModuleCtx") (EVar "gctx")) (EVar "runSeed")) (EVar "mid"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "seedOut")) (EVar "moduleSeed"))) (DoExpr (EApp (EApp (EVar "ordinalSentinelGuard") (EVar "mctx")) (EApp (EApp (EVar "declEnvsOrdOf") (EVar "mid")) (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value")))) (DoLet false false (PVar "moduleScope") (EApp (EApp (EApp (EApp (EApp (EVar "Scopes.freshScope") (EApp (EApp (EVar "currentScopeStore") (EVar "gctx")) (ELit LUnit))) (EVar "None")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "mid")) (EVar "ModuleOwner"))) (DoExpr (EApp (EApp (EVar "openScope") (EVar "mctx")) (EVar "moduleScope"))) (DoExpr (EApp (EApp (EVar "recordModuleStart") (EVar "gctx")) (EVar "mid"))) (DoExpr (EApp (EApp (EVar "reportAmbiguousImports") (EVar "mctx")) (EVar "prog0"))) (DoLet false false (PVar "prog") (EVar "prog0")) (DoLet false false (PVar "aliasSpellings") (EApp (EApp (EApp (EVar "aliasMethodSpellings") (EVar "gctx")) (EVar "mid")) (EVar "prog"))) (DoExpr (EApp (EApp (EApp (EVar "seedBuiltinClasses") (EVar "gctx")) (EVar "mid")) (EVar "prog"))) (DoLet false false (PVar "stampRes") (EBlock (DoLet false false (PTuple (PVar "top") (PVar "ids")) (EApp (EApp (EVar "stampTopScope") (EVar "mid")) (EVar "prog"))) (DoLet false false (PTuple (PVar "reference") (PVar "heads")) (EMatch (EFieldAccess (EFieldAccess (EVar "gctx") "markSetsRef") "value") (arm (PCon "Some" (PVar "ms")) () (ETuple (EApp (EFieldAccess (EVar "ms") "msReference") (EVar "mid")) (EApp (EApp (EFieldAccess (EVar "ms") "msNamespace") (EVar "mid")) (EVar "NsCtor")))) (arm (PCon "None") () (ETuple (ELam (PWild) (EVar "None")) (ELam (PWild) (EVar "None")))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "beginModuleMarking") (EVar "mctx")) (EVar "mid")) (EVar "prog")) (EVar "top")) (EVar "moduleSeed"))) (DoExpr (ETuple (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "stampDeclWith") (EVar "reference")) (EVar "heads")) (EVar "top"))) (EVar "prog")) (EVar "ids"))))) (DoLet false false (PVar "progS") (EApp (EVar "fst") (EVar "stampRes"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeDefIdsRef")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EVar "snd") (EVar "stampRes")))) (EVar "omEmpty")))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "checkEffectParams")))) (DoExpr (EApp (EApp (EVar "checkEffectParams") (EVar "mctx")) (EVar "prog"))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "checkLetRecDecls")))) (DoExpr (EApp (EApp (EVar "checkLetRecDecls") (EVar "mctx")) (EVar "prog"))) (DoExpr (EApp (EApp (EVar "appendUniverseAccums") (EVar "gctx")) (EVar "prog0"))) (DoLet false false (PVar "scopedImpls") (EBlock (DoLet false false (PVar "envs") (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value")) (DoExpr (EApp (EApp (EApp (EVar "ieScopedFor") (EVar "mid")) (EVar "envs")) (EFieldAccess (EVar "envs") "deImpls"))))) (DoLet false false (PVar "moduleImplUniv") (EApp (EVar "ieUniverse") (EVar "scopedImpls"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "residualUnivRef")) (EVar "moduleImplUniv"))) (DoLet false false (PVar "classOf") (EApp (EApp (EVar "scopeClassIn") (EVar "gctx")) (EVar "mid"))) (DoLet false true (PVar "methodBound") (ELam ((PVar "n")) (EBinOp "/=" (EApp (EVar "classOf") (EVar "n")) (EVar "ScopeValue")))) (DoLet false false (PVar "sigs") (EApp (EVar "sigsOf") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef")) (EVar "scopedImpls"))) (DoLet false false (PVar "valueBound") (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EVar "methodBound") (EVar "n"))))) (EBinOp "++" (EApp (EVar "declTopFnNames") (EVar "prog0")) (EApp (EVar "omKeys") (EFieldAccess (EVar "moduleSeed") "msImportedNames"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "standaloneValuesRef")) (EApp (EApp (EVar "namesToSet") (EVar "valueBound")) (EVar "omEmpty")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodDispatchIdxByIdRef")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "universeMethodDispatchIdxByIdRef") "value"))) (DoExpr (EApp (EApp (EVar "setFunConstraintDeclared") (EFieldAccess (EVar "mctx") "mcCells")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunConstraintDeclaredRef") "value"))) (DoExpr (EApp (EApp (EVar "setFunConstraintDeclared") (EFieldAccess (EVar "mctx") "mcCells")) (EBinOp "++" (EApp (EApp (EApp (EVar "aliasConstraintEntries") (EApp (EApp (EVar "importerDefiners") (EVar "gctx")) (EVar "mid"))) (EVar "prog")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunConstraintDeclaredQualRef") "value")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funConstraintDeclaredRef") "value")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "setModulePredicateSlots") (EVar "mctx")) (EApp (EApp (EApp (EApp (EVar "selfDeclArities") (EVar "mid")) (EVar "prog")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunPredicateSlotsQualRef") "value")) (EApp (EApp (EApp (EVar "aliasConstraintEntries") (EApp (EApp (EVar "importerDefiners") (EVar "gctx")) (EVar "mid"))) (EVar "prog")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunPredicateSlotsQualRef") "value")))) (EApp (EVar "selfDeclMask") (EVar "prog"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunPredicateSlotsRef") "value"))) (DoExpr (EApp (EApp (EVar "setFunConstraintDeclared") (EFieldAccess (EVar "mctx") "mcCells")) (EApp (EApp (EApp (EApp (EVar "selfDeclArities") (EVar "mid")) (EVar "prog")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunConstraintDeclaredQualRef") "value")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funConstraintDeclaredRef") "value")))) (DoLet false false (PVar "admitted") (EApp (EApp (EApp (EVar "importDefinersOf") (EVar "gctx")) (EVar "mid")) (EVar "prog"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentImportDefinersRef")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EVar "definerRowsOf") (EVar "admitted")))) (EVar "omEmpty")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentImportOriginsRef")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EVar "originRowsOf") (EVar "admitted")))) (EVar "omEmpty")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "importedSchemeOblsRef")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EVar "importedSchemeOblEntries") (EVar "prog")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleSchemeOblsQualRef") "value")))) (EVar "omEmpty")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodScopeCtxRef")) (EApp (EVar "Some") (ETuple (EVar "prog") (EApp (EVar "usePathsOf") (EVar "prog")) (EApp (EApp (EVar "declEnvsOrdOf") (EVar "mid")) (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodAliasEntriesRef")) (EApp (EVar "niFromPairs") (EApp (EVar "entries") (EApp (EApp (EApp (EApp (EVar "aliasQualifiedMethodEntries") (EVar "mctx")) (EVar "mid")) (EVar "prog")) (EVar "omEmpty")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasMethodOriginsRef")) (EApp (EVar "niFromPairs") (EVar "aliasSpellings")))) (DoLet false false (PVar "dataEnv") (EBlock (DoLet false false (PVar "envs") (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value")) (DoLet false false (PVar "cur") (EApp (EApp (EVar "declEnvsOrdOf") (EVar "mid")) (EVar "envs"))) (DoExpr (EApp (EApp (EVar "loadDataUniverse") (EVar "mctx")) (EVar "mid"))) (DoExpr (EApp (EApp (EApp (EVar "declEnvSeedDataUniverse") (EVar "mctx")) (EVar "mid")) (EVar "envs"))) (DoLet false false (PVar "base") (EApp (EApp (EApp (EVar "registerImportOverlay") (EApp (EApp (EVar "withCtors") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "universeCtorPop") "value"))) (EVar "prog0")) (EApp (EApp (EApp (EVar "importedCtorTypeDecls") (EVar "prog0")) (EVar "cur")) (EVar "envs")))) (DoExpr (EApp (EApp (EVar "registerAllData") (EVar "base")) (EVar "prog0"))))) (DoExpr (EApp (EVar "recordInvocationView") (EVar "dataEnv"))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "checkUndeterminedRetEffVars")))) (DoExpr (EApp (EApp (EVar "checkUndeterminedRetEffVars") (EVar "mctx")) (EVar "prog"))) (DoLet false false (PVar "kinds") (EApp (EVar "kindScopeOf") (EVar "mctx"))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "checkDeclaredKinds")))) (DoExpr (EApp (EApp (EApp (EVar "checkDeclaredKinds") (EVar "mctx")) (EVar "kinds")) (EVar "prog"))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "checkDeclAuthorityUses")))) (DoExpr (EApp (EApp (EVar "checkDeclAuthorityUses") (EVar "mctx")) (EVar "prog"))) (DoLet false false (PVar "classEnvHere") (EBlock (DoLet false false (PVar "envs") (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value")) (DoExpr (ETuple (EFieldAccess (EVar "envs") "deIfaces") (EApp (EApp (EVar "declEnvsOrdOf") (EVar "mid")) (EVar "envs")))))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "checkGradedImplHeads")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "checkGradedImplHeads") (EVar "mctx")) (EVar "kinds")) (EApp (EVar "fst") (EVar "classEnvHere"))) (EApp (EVar "snd") (EVar "classEnvHere"))) (EVar "prog"))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "rejectCyclicAliases")))) (DoExpr (EApp (EApp (EVar "rejectCyclicAliases") (EVar "mctx")) (EVar "prog"))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "checkExternAliases")))) (DoExpr (EApp (EApp (EVar "checkExternAliases") (EVar "mctx")) (EVar "prog"))) (DoLet false false (PVar "currentMethodRows") (EApp (EApp (EVar "ifaceMethodSchemeRows") (EVar "mctx")) (EVar "prog"))) (DoExpr (EApp (EApp (EVar "recordMethodGrants") (EVar "gctx")) (EVar "currentMethodRows"))) (DoLet false false (PVar "visibleMethodRows") (EApp (EApp (EApp (EVar "option") (EVar "emptyMethodRowUniverse")) (ELam ((PVar "prior")) (EApp (EApp (EApp (EApp (EVar "growMethodRows") (EVar "mctx")) (EVar "prior")) (EVar "currentMethodRows")) (EVar "prog")))) (EVar "priorIfaces"))) (DoLet false false (PVar "externS") (EApp (EApp (EVar "userExternSchemes") (EVar "mctx")) (EVar "prog"))) (DoLet false false (PVar "globalS") (EBinOp "++" (EApp (EVar "legacyMethodSchemes") (EVar "currentMethodRows")) (EVar "externS"))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "ffiCheckExterns")))) (DoExpr (EApp (EApp (EApp (EVar "ffiCheckExternsCrossable") (EVar "mctx")) (EApp (EApp (EVar "ffiStampMode") (EVar "gctx")) (EVar "mid"))) (EVar "prog"))) (DoExpr (EApp (EApp (EApp (EVar "ffiCheckExternsLabelled") (EVar "mctx")) (EApp (EApp (EVar "ffiStampMode") (EVar "gctx")) (EVar "mid"))) (EVar "prog"))) (DoExpr (EApp (EApp (EApp (EVar "ffiCheckExternSymbols") (EVar "mctx")) (EApp (EApp (EVar "ffiStampMode") (EVar "gctx")) (EVar "mid"))) (EVar "prog"))) (DoLet false false (PVar "envSeed") (EApp (EApp (EVar "extendVars") (EVar "dataEnv")) (EVar "seed"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numLitFromIntAnchorRef")) (EFieldAccess (EVar "visibleMethodRows") "mruNumLit"))) (DoExpr (EApp (EApp (EApp (EVar "setMethodPredicateSlots") (EFieldAccess (EVar "mctx") "mcCells")) (EBinOp "++" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodPredicateSlotsRef") "value") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleMethodPredicateSlotsRef") "value"))) (EFieldAccess (EVar "visibleMethodRows") "mruSlots"))) (DoLet false false (PVar "envImported") (EApp (EApp (EApp (EApp (EVar "annotateImportedMethodRows") (EVar "envSeed")) (EApp (EApp (EVar "filterList") (EVar "methodBound")) (EApp (EApp (EApp (EApp (EVar "importedMethodBindingNames") (EVar "gctx")) (EVar "mid")) (EVar "prog0")) (EVar "aliasSpellings")))) (EApp (EApp (EApp (EVar "nameableIfaceMethodSet") (EVar "gctx")) (EVar "mid")) (EVar "prog0"))) (EFieldAccess (EVar "visibleMethodRows") "mruRows"))) (DoLet false false (PVar "envGlobal") (EApp (EApp (EVar "extendVars") (EApp (EApp (EVar "extendMethodRows") (EVar "envImported")) (EVar "currentMethodRows"))) (EVar "externS"))) (DoLet false false (PVar "defs") (EApp (EVar "funDefs") (EVar "progS"))) (DoLet false false (PVar "exported") (EApp (EApp (EVar "namesToSet") (EApp (EVar "exportedValueNames") (EVar "prog"))) (EVar "omEmpty"))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "processTopGroups")))) (DoLet false false (PTuple (PVar "topSchemes") (PVar "groupedOut")) (EApp (EApp (EApp (EApp (EVar "processTopGroups") (EVar "envGlobal")) (EVar "sigs")) (EVar "defs")) (EApp (EApp (EVar "groupNames") (EVar "defs")) (EVar "omEmpty")))) (DoExpr (EApp (EApp (EApp (EVar "recordTopBinderTypes") (EVar "gctx")) (EApp (EApp (EVar "omFromPairs") (EVar "topSchemes")) (EVar "omEmpty"))) (EVar "progS"))) (DoLet false false (PVar "tailEnv") (EApp (EApp (EVar "extendTermBindings") (EVar "envGlobal")) (EVar "topSchemes"))) (DoLet false false (PVar "progOut") (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "markingRef") "value") (arm (PCon "Some" (PVar "mm")) () (EApp (EApp (EApp (EApp (EVar "finishModuleMarking") (EVar "mm")) (EVar "tailEnv")) (EVar "groupedOut")) (EVar "progS"))) (arm (PCon "None") () (EVar "progS")))) (DoExpr (EApp (EApp (EVar "reportRefFaults") (EVar "mctx")) (EApp (EApp (EApp (EVar "tailRefFaults") (EApp (EVar "globalStanding") (EVar "mctx"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "markingRef") "value")) (EVar "progOut")))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "inferUserImplBodies")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "inferUserImplBodies") (EVar "tailEnv")) (EApp (EVar "fst") (EVar "classEnvHere"))) (EApp (EVar "snd") (EVar "classEnvHere"))) (EApp (EApp (EVar "filterList") (EApp (EVar "implHeadStands") (EVar "kinds"))) (EVar "progOut")))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "inferDefaultBodies")))) (DoExpr (EApp (EApp (EVar "inferDefaultBodies") (EVar "tailEnv")) (EVar "progOut"))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "inferPropBodies")))) (DoExpr (EApp (EApp (EVar "inferPropBodies") (EVar "tailEnv")) (EVar "progOut"))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "inferTestBodies")))) (DoExpr (EApp (EApp (EVar "inferTestBodies") (EVar "tailEnv")) (EVar "progOut"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "settleRoot") (EVar "tailEnv")) (EVar "exported")) (EVar "topSchemes")) (EVar "groupedOut"))) (DoExpr (EApp (EApp (EApp (EVar "closeModuleRows") (EVar "mctx")) (EVar "seed")) (EVar "topSchemes"))) (DoLet false false (PVar "publishedSchemes") (EApp (EApp (EApp (EApp (EVar "closeExports") (EVar "mctx")) (EVar "exported")) (EVar "groupedOut")) (EVar "topSchemes"))) (DoExpr (EApp (EVar "settleModuleFileBounds") (EVar "mctx"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "EffectSolver.authoritiesSettled") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries"))) (EApp (EApp (EApp (EVar "pushTypeErrorOnce") (EVar "mctx")) (EVar "TInternalRoot")) (EVar "rootUnsettledMsg")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunPredicateSlotsRef")) (EApp (EApp (EVar "funSlotTableWithout") (EApp (EVar "isAliasRowName") (EVar "prog"))) (EApp (EApp (EApp (EVar "funSlotTableAfterPass") (EVar "mctx")) (EApp (EVar "selfDeclMask") (EVar "prog"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunPredicateSlotsRef") "value"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunPredicateSlotsQualRef")) (EApp (EApp (EVar "qualPrepend") (EApp (EApp (EApp (EVar "attributeModuleEntries") (EVar "mid")) (EVar "prog")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsRef") "value"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunPredicateSlotsQualRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunConstraintDeclaredRef")) (EBinOp "++" (EApp (EApp (EVar "withoutAliasRows") (EVar "prog")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funConstraintDeclaredRef") "value")) (EApp (EApp (EVar "selfNameRows") (EVar "prog")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunConstraintDeclaredRef") "value"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunConstraintDeclaredQualRef")) (EApp (EApp (EVar "qualPrepend") (EApp (EApp (EApp (EVar "attributeModuleEntries") (EVar "mid")) (EVar "prog")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funConstraintDeclaredRef") "value"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunConstraintDeclaredQualRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleMethodPredicateSlotsRef")) (EApp (EApp (EApp (EVar "ownMethodSlotRows") (EVar "prog")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleMethodPredicateSlotsRef") "value")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodPredicateSlotsRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleMethodPredicateSlotsQualRef")) (EApp (EApp (EVar "qualPrepend") (EBinOp "++" (EApp (EApp (EVar "emptyMethodModulePredicateSlots") (EVar "mid")) (EVar "prog")) (EApp (EApp (EApp (EVar "attributeMethodModulePredicateSlots") (EVar "mid")) (EVar "prog")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodPredicateSlotsRef") "value")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleMethodPredicateSlotsQualRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleSchemeOblsQualRef")) (EApp (EApp (EVar "qualPrepend") (EApp (EApp (EApp (EApp (EVar "attributeModuleSchemeObls") (EVar "mid")) (EVar "prog")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleSchemeOblsQualRef") "value")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeObligationsRef") "value"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleSchemeOblsQualRef") "value")))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "checkImplCompletenessMap")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkImplCompletenessMap") (EVar "mctx")) (EApp (EVar "fst") (EVar "classEnvHere"))) (EApp (EVar "snd") (EVar "classEnvHere"))) (EApp (EApp (EVar "filterList") (EApp (EVar "implHeadStands") (EVar "kinds"))) (EVar "prog")))) (DoLet false false (PVar "obUniv") (EVar "moduleImplUniv")) (DoExpr (EApp (EVar "enterPass") (ELit (LString "settleWrittenGoals")))) (DoLet false false (PVar "heldWritten") (EApp (EApp (EVar "settleWrittenGoals") (EVar "mctx")) (EApp (EVar "liveIdSet") (EVar "mctx")))) (DoExpr (EApp (EApp (EVar "recordLiveRoots") (EVar "mctx")) (EVar "heldWritten"))) (DoExpr (EApp (EApp (EVar "judgeQuiescentGoals") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "refileDeterminedRows") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "checkCallObligationsU")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkCallObligationsU") (EVar "mctx")) (EVar "True")) (EVar "obUniv")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls") "items") "value"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkCallObligationsU") (EVar "mctx")) (EVar "False")) (EVar "obUniv")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls") "items") "value"))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "checkDeferredMatches")))) (DoExpr (EApp (EApp (EVar "checkDeferredMatches") (EVar "mctx")) (EApp (EVar "reverseL") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchChecksDeferred") "value")))) (DoExpr (EApp (EApp (EVar "settleIndexDiscards") (EVar "mctx")) (EVar "True"))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "checkFixedWidthLiterals")))) (DoExpr (EApp (EApp (EVar "checkFixedWidthLiterals") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitRanges") "value"))) (DoExpr (EApp (EApp (EVar "checkWideLiterals") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "wideLitRanges") "value"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "localSchemesOut")) (EApp (EApp (EVar "mapLocalSchemes") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "localBindRefs") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "ctorsOut")) (EFieldAccess (EVar "dataEnv") "teCtors"))) (DoExpr (EApp (EApp (EApp (EVar "appendDataUniverse") (EVar "mctx")) (EVar "mid")) (EVar "prog0"))) (DoLet false false (PVar "result") (ETuple (ERecordCreate "ModuleBindings" ((fa "mbSchemes" (EBinOp "++" (EVar "globalS") (EVar "publishedSchemes"))) (fa "mbStandaloneSchemes" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EVar "publishedSchemes"))) (EVar "omEmpty"))) (fa "mbMethodContexts" (EApp (EApp (EVar "methodContexts") (EVar "mctx")) (EVar "currentMethodRows"))))) (EVar "progOut") (EVar "mctx"))) (DoExpr (EApp (EVar "enterPass") (ELit (LString "graph")))) (DoExpr (EApp (EApp (EVar "closeScope") (EVar "mctx")) (ELit LUnit))) (DoExpr (EVar "result"))))
(DTypeSig false "childScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "ScopeOwner") (TyCon "ScopeId")))))
(DFunDef false "childScope" ((PVar "mctx") (PVar "parent") (PVar "owner")) (EBlock (DoLet false false (PVar "store") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "Scopes.freshScope") (EVar "store")) (EApp (EVar "Some") (EVar "parent"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EFieldAccess (EApp (EApp (EVar "Scopes.scopeFrame") (EVar "store")) (EVar "parent")) "sfModuleId")) (EVar "owner")))))
(DTypeSig false "inferTestBodies" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "inferTestBodies" ((PVar "env") (PVar "prog")) (ELetGroup ((lgb "go" (clause ((PCon "DTest" PWild (PVar "name") PWild (PVar "body"))) (EApp (EApp (EApp (EApp (EApp (EVar "inferClosedBody") (EVar "env")) (EApp (EVar "TestOwner") (EVar "name"))) (EListLit)) (EVar "body")) (EVar "testExpectation"))) (clause (PWild) (ELit LUnit)))) (EApp (EApp (EDictApp "each") (EVar "go")) (EVar "prog"))))
(DTypeSig false "inferPropBodies" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "inferPropBodies" ((PVar "env") (PVar "prog")) (ELetGroup ((lgb "go" (clause ((PCon "DProp" PWild (PVar "name") (PVar "params") PWild (PVar "body"))) (EApp (EApp (EApp (EApp (EApp (EVar "inferClosedBody") (EVar "env")) (EApp (EVar "PropOwner") (EVar "name"))) (EVar "params")) (EVar "body")) (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))) (clause (PWild) (ELit LUnit)))) (EApp (EApp (EDictApp "each") (EVar "go")) (EVar "prog"))))
(DTypeSig false "inferClosedBody" (TyFun (TyCon "TcEnv") (TyFun (TyCon "ScopeOwner") (TyFun (TyApp (TyCon "List") (TyCon "PropParam")) (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "inferClosedBody" ((PVar "outer") (PVar "owner") (PVar "params") (PVar "body") (PVar "bodyTy")) (EBlock (DoLet false false (PVar "env") (EApp (EVar "withoutCaller") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "body"))) (EVar "outer")))) (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "local") (EApp (EApp (EVar "extendPropParams") (EVar "env")) (EVar "params"))) (DoExpr (EApp (EApp (EVar "enterLevel") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EVar "childScope") (EVar "mctx")) (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (EVar "owner"))) (DoLet false false (PVar "contract") (EApp (EApp (EVar "beginEffectContract") (EVar "mctx")) (ERecordCreate "DeclaredContract" ((fa "dclBy" (EVar "ByDeclaration")) (fa "dclScope" (EVar "scope")) (fa "dclHeads" (EListLit)) (fa "dclType" (EVar "bodyTy")) (fa "dclForce" (EVar "pureRow")) (fa "dclContext" (EListLit)))))) (DoExpr (EApp (EApp (EVar "openScope") (EVar "mctx")) (EVar "scope"))) (DoLet false false (PVar "oblMark") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls"))) (DoLet false false (PVar "callMark") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls"))) (DoLet false false (PVar "dictMark") (EApp (EApp (EVar "goalsMark") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EApp (EApp (EVar "dynAtIfSome") (EApp (EVar "valueSpanLoc") (EVar "body"))) (EFieldAccess (EVar "env") "teDyn"))) (EApp (EApp (EApp (EVar "inferExpected") (EVar "local")) (EVar "body")) (EVar "bodyTy"))) (EVar "bodyTy"))) (DoLet false false (PVar "bodyGoals") (ELam (PWild) (EBinOp "++" (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "oblMark")) (EApp (EApp (EVar "callUOblsWindow") (EVar "mctx")) (EVar "callMark"))))) (DoLet false false (PVar "outerIds") (ELam (PWild) (EApp (EApp (EApp (EVar "closedBodyRigidIds") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EApp (EVar "bodyGoals") (ELit LUnit))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "settleDeterminedReads") (EFieldAccess (EVar "env") "teDyn")) (EVar "outerIds")) (EVar "outerIds")) (EVar "bodyGoals"))) (DoExpr (EApp (EApp (EVar "settleFieldReads") (EVar "mctx")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "settleIndexDiscards") (EVar "mctx")) (EVar "False"))) (DoExpr (EApp (EApp (EVar "resolvePendingJoins") (EFieldAccess (EVar "env") "teDyn")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value"))) (DoExpr (EApp (EApp (EVar "exitLevel") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "settleClosedBody") (EVar "mctx")) (EVar "bodyTy")) (EVar "oblMark")) (EVar "callMark")) (EVar "dictMark")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EVar "enterLevel") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "finishEffectContract") (EFieldAccess (EVar "env") "teDyn")) (EVar "contract"))) (DoExpr (EApp (EApp (EVar "exitLevel") (EVar "mctx")) (ELit LUnit))))))) (DoExpr (EApp (EApp (EVar "closeScope") (EVar "mctx")) (ELit LUnit)))))
(DTypeSig false "closedBodyRigidIds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "closedBodyRigidIds" ((PVar "mctx") (PVar "level") (PVar "obls")) (EApp (EApp (EApp (EVar "outerRigidIds") (EApp (EVar "Some") (EVar "level"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph"))) (EVar "obls"))) (EVar "omEmpty")))
(DTypeSig true "settleClosedBody" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Unit") (TyCon "Unit")) (TyCon "Unit"))))))))
(DFunDef false "settleClosedBody" ((PVar "mctx") (PVar "bodyTy") (PVar "oblMark") (PVar "callMark") (PVar "dictMark") (PVar "closeEffects")) (EBlock (DoLet false false (PVar "level") (EBinOp "+" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1)))) (DoLet false false (PVar "addedObls") (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "oblMark"))) (DoLet false false (PVar "bodyObls") (EBinOp "++" (EVar "addedObls") (EApp (EApp (EVar "callUOblsWindow") (EVar "mctx")) (EVar "callMark")))) (DoLet false false (PVar "rigidIds") (EApp (EApp (EApp (EVar "closedBodyRigidIds") (EVar "mctx")) (EVar "level")) (EVar "bodyObls"))) (DoExpr (EApp (EApp (EApp (EVar "improveByUniqueImpl") (EApp (EVar "dynFor") (EVar "mctx"))) (EVar "rigidIds")) (EVar "bodyObls"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "determineGoals") (EVar "mctx")) (EVar "rigidIds")) (EListLit)) (EVar "bodyObls"))) (DoLet false false (PVar "withheld") (EApp (EApp (EVar "finalizeNumBoundary") (EApp (EVar "dynFor") (EVar "mctx"))) (ERecordCreate "NumBoundary" ((fa "nbDisposition" (EApp (EVar "NumBoundaryOwnedMethodBody") (EVar "level"))) (fa "nbMembers" (EListLit (EVar "bodyTy"))) (fa "nbSurvivingIds" (EVar "omEmpty")) (fa "nbDefaultObls" (EBinOp "++" (EVar "addedObls") (EApp (EApp (EApp (EVar "calleeNumObls") (EVar "mctx")) (EVar "callMark")) (EVar "dictMark")))) (fa "nbAmbiguityObls" (EVar "addedObls")) (fa "nbGuard" (ERecordCreate "NumGuard" ((fa "ngGoals" (EVar "bodyObls")) (fa "ngRigidIds" (EVar "rigidIds")) (fa "ngOuterBelow" (EApp (EVar "Some") (EVar "level")))))))))) (DoExpr (EApp (EApp (EApp (EVar "improveByUniqueImpl") (EApp (EVar "dynFor") (EVar "mctx"))) (EVar "rigidIds")) (EVar "bodyObls"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "determineGoals") (EVar "mctx")) (EVar "rigidIds")) (EListLit)) (EVar "bodyObls"))) (DoExpr (EApp (EVar "closeEffects") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "rejectUndeterminedVectors") (EVar "mctx")) (EVar "rigidIds")) (EVar "omEmpty")) (EVar "addedObls")) (EBinOp "++" (EApp (EApp (EVar "callUOblsWindow") (EVar "mctx")) (EVar "callMark")) (EApp (EApp (EApp (EApp (EVar "nestedRequireGoals") (EVar "mctx")) (EVar "rigidIds")) (EVar "omEmpty")) (EVar "bodyObls"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "rejectWithheldAmbiguity") (EVar "mctx")) (EVar "rigidIds")) (EVar "withheld")) (EVar "bodyObls")))))
(DTypeSig false "extendPropParams" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "PropParam")) (TyCon "TcEnv"))))
(DFunDef false "extendPropParams" ((PVar "env") (PList)) (EVar "env"))
(DFunDef false "extendPropParams" ((PVar "env") (PCons (PCon "PropParam" (PVar "x") (PVar "at") PWild (PVar "ty")) (PVar "rest"))) (EBlock (DoLet false false (PVar "mctx") (EApp (EApp (EVar "mctxAtIfSome") (EApp (EVar "Some") (EVar "at"))) (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule"))) (DoExpr (EApp (EApp (EVar "refuseBinderRow") (EVar "mctx")) (EVar "ty"))) (DoLet false false (PTuple (PVar "declared") PWild PWild) (EApp (EApp (EVar "astTypeFreshTbl") (EVar "mctx")) (EVar "ty"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "recordHoverBinder") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EApp (EVar "Some") (EVar "at"))) (EVar "declared")) (EListLit))) (DoExpr (EApp (EApp (EVar "extendPropParams") (EApp (EApp (EApp (EVar "extendLocalVar") (EVar "env")) (EVar "x")) (EApp (EVar "monoScheme") (EVar "declared")))) (EVar "rest")))))
(DTypeSig false "settleLiveGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "settleLiveGoals" ((PVar "mctx") PWild) (EBlock (DoExpr (EApp (EVar "determineLiveGoals") (EVar "mctx"))) (DoExpr (EApp (EApp (EVar "settleDeferredPatLits") (EVar "mctx")) (ELit LUnit))) (DoExpr (EIf (EApp (EVar "defaultModuleNums") (EVar "mctx")) (EApp (EVar "determineLiveGoals") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "equateGoalIndices") (EApp (EVar "dynFor") (EVar "mctx"))) (EVar "omEmpty")) (EBinOp "++" (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls") "items") "value") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls") "items") "value"))))))
(DTypeSig false "liveIdSet" (TyFun (TyCon "ModuleCtx") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "liveIdSet" ((PVar "mctx")) (EApp (EApp (EVar "idSetOf") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "liveVarIdsOf") (EVar "mctx"))) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "liveMembersRef") "value") "lmMonos"))) (EVar "Map.empty")))
(DTypeSig false "determineLiveGoals" (TyFun (TyCon "ModuleCtx") (TyCon "Unit")))
(DFunDef false "determineLiveGoals" ((PVar "mctx")) (EBlock (DoLet false false (PVar "liveIds") (EApp (EVar "liveIdSet") (EVar "mctx"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "IdMap.isEmpty") (EVar "liveIds"))) (EBlock (DoLet false false (PVar "openIds") (ELam ((PVar "o")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))))) (DoLet false false (PVar "goals") (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "liveIds")))) (EApp (EVar "openIds") (EVar "o"))))) (EBinOp "++" (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls") "items") "value") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls") "items") "value")))) (DoLet false false (PVar "quantified") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "deferrableVarIds") "value")))) (EApp (EApp (EDictApp "flatMap") (EVar "openIds")) (EVar "goals"))))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "improveByUniqueImpl") (EApp (EVar "dynFor") (EVar "mctx"))) (EVar "quantified")) (EVar "goals"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "determineGoals") (EVar "mctx")) (EVar "quantified")) (EListLit)) (EVar "goals")))) (ELit LUnit)))))
(DTypeSig false "defaultModuleNums" (TyFun (TyCon "ModuleCtx") (TyCon "Bool")))
(DFunDef false "defaultModuleNums" ((PVar "mctx")) (EBlock (DoLet false false (PVar "liveIds") (EApp (EVar "liveIdSet") (EVar "mctx"))) (DoExpr (EIf (EApp (EVar "IdMap.isEmpty") (EVar "liveIds")) (EVar "False") (EBlock (DoLet false false (PVar "nums") (EApp (EApp (EVar "liveNumsOf") (EVar "mctx")) (EVar "liveIds"))) (DoLet false false (PVar "goals") (EBinOp "++" (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls") "items") "value") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls") "items") "value"))) (DoExpr (EApp (EApp (EApp (EVar "defaultLiveNumRoots") (EVar "mctx")) (EFieldAccess (EVar "nums") "lnRoots")) (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "mentionsOpen") (EVar "mctx")) (EFieldAccess (EVar "nums") "lnIds"))) (EVar "goals")))) (DoExpr (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "nums") "lnRoots"))))))))
(DData Private "LiveNums" () ((variant "LiveNums" (ConNamed (field "lnRoots" (TyApp (TyCon "List") (TyCon "Mono"))) (field "lnIds" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "lnGoals" (TyApp (TyCon "List") (TyCon "UObligation")))))) ())
(DTypeSig false "liveNumsOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyCon "LiveNums"))))
(DFunDef false "liveNumsOf" ((PVar "mctx") (PVar "liveIds")) (EBlock (DoLet false false (PVar "goals") (EBinOp "++" (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls") "items") "value") (EApp (EApp (EVar "numCallObls") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls") "items") "value")))) (DoLet false false (PVar "ids") (EApp (EVar "dedupI") (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "liveIds")))) (EApp (EVar "numConstrainedIds") (EVar "goals"))))) (DoLet false false (PVar "byVar") (EApp (EVar "numGoalsByVar") (EVar "goals"))) (DoExpr (ERecordCreate "LiveNums" ((fa "lnRoots" (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "i")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EVar "byVar"))))) (EVar "ids"))) (fa "lnIds" (EApp (EApp (EVar "idSetOf") (EVar "ids")) (EVar "Map.empty"))) (fa "lnGoals" (EVar "goals")))))))
(DTypeSig false "mentionsOpen" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "UObligation") (TyCon "Bool")))))
(DFunDef false "mentionsOpen" ((PVar "mctx") (PVar "ids") (PVar "o")) (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "ids")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))))
(DTypeSig false "recordLiveRoots" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "WrittenContext") (TyCon "UObligation"))) (TyCon "Unit"))))
(DFunDef false "recordLiveRoots" ((PVar "mctx") (PVar "heldWritten")) (EBlock (DoLet false false (PVar "members") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "liveMembersRef") "value") "lmMonos")) (DoLet false false (PVar "liveIds") (EApp (EVar "dedupI") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "liveVarIdsOf") (EVar "mctx"))) (EVar "members")))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "liveIds")) (EBlock (DoLet false false (PVar "nums") (EApp (EApp (EVar "liveNumsOf") (EVar "mctx")) (EApp (EApp (EVar "idSetOf") (EVar "liveIds")) (EVar "Map.empty")))) (DoLet false false (PVar "memberVars") (EApp (EVar "IdMap.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (ETuple (EApp (EVar "tyvarId") (EVar "c")) (EApp (EVar "TVar") (EVar "c"))))) (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "members"))))) (DoLet false false (PVar "g") (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "liveRoots")) (EBinOp "++" (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EVar "memberVars")))) (EVar "liveIds")) (EFieldAccess (EFieldAccess (EVar "g") "liveRoots") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "liveGoals")) (EBinOp "++" (EApp (EVar "reverseL") (EApp (EApp (EApp (EApp (EVar "liveGoalsOf") (EVar "mctx")) (EVar "members")) (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName") (ELit (LString "Num"))) (EApp (EApp (EApp (EVar "mentionsOpen") (EVar "mctx")) (EFieldAccess (EVar "nums") "lnIds")) (EVar "o"))))) (EFieldAccess (EVar "nums") "lnGoals"))) (EVar "heldWritten"))) (EFieldAccess (EFieldAccess (EVar "g") "liveGoals") "value"))))) (ELit LUnit)))))
(DTypeSig false "liveGoalsOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "WrittenContext") (TyCon "UObligation"))) (TyApp (TyCon "List") (TyCon "LiveGoal")))))))
(DFunDef false "liveGoalsOf" ((PVar "mctx") (PVar "members") (PVar "numGoals") (PVar "heldWritten")) (EBlock (DoLet false false (PVar "mid") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (DoLet false false (PVar "owners") (EApp (EApp (EVar "memberOfIds") (EVar "mctx")) (EVar "members"))) (DoLet false false (PVar "openIds") (ELam ((PVar "o")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))))) (DoLet false false (PVar "held") (ELam ((PVar "verdict") (PVar "o")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (ERecordCreate "LiveGoal" ((fa "lgModule" (EVar "mid")) (fa "lgBinding" (EVar "k")) (fa "lgVerdict" (EVar "verdict")) (fa "lgGoal" (EVar "o")))))) (EApp (EApp (EVar "findMap") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EVar "owners")))) (EApp (EVar "openIds") (EVar "o")))))) (DoLet false false (PVar "withoutLive") (ELam ((PVar "ids") (PVar "rigidIds")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "i")) (EIf (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "owners")) (EApp (EApp (EVar "omDelete") (EApp (EVar "intToString") (EVar "i"))) (EVar "acc")) (EVar "acc")))) (EVar "rigidIds")) (EVar "ids")))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "rigidIds") (PVar "window") (PVar "o"))) (EApp (EApp (EVar "held") (EApp (EApp (EVar "HeldUndetermined") (EApp (EApp (EVar "withoutLive") (EApp (EVar "openIds") (EVar "o"))) (EVar "rigidIds"))) (EVar "window"))) (EVar "o")))) (EApp (EVar "reverseL") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "heldLiveGoalsRef") "value"))) (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "held") (EApp (EApp (EVar "HeldUndetermined") (EVar "omEmpty")) (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EListLit))))) (EVar "numGoals"))) (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "ctx") (PVar "o"))) (EApp (EApp (EVar "held") (EApp (EVar "HeldWritten") (EVar "ctx"))) (EVar "o")))) (EVar "heldWritten"))))))
(DTypeSig false "memberOfIds" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int")))))
(DFunDef false "memberOfIds" ((PVar "mctx") (PVar "members")) (EApp (EVar "fst") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PTuple (PVar "owners") (PVar "k")) (PVar "m")) (ETuple (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "i")) (EIf (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "acc")) (EVar "acc") (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "i")) (EVar "k")) (EVar "acc"))))) (EVar "owners")) (EApp (EApp (EVar "liveVarIdsOf") (EVar "mctx")) (EVar "m"))) (EBinOp "+" (EVar "k") (ELit (LInt 1)))))) (ETuple (EVar "Map.empty") (ELit (LInt 0)))) (EVar "members"))))
(DTypeSig false "judgeQuiescentGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "judgeQuiescentGoals" ((PVar "mctx") PWild) (EBlock (DoLet false false (PVar "goals") (EApp (EVar "reverseL") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "quiescentGoalsRef") "value"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "quiescentGoalsRef")) (EListLit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "rigidIds") (PVar "window") (PVar "o"))) (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EApp (EVar "undeterminedVectorVerdict") (EVar "mctx")) (EVar "rigidIds")) (EVar "omEmpty")) (EVar "window"))) (EBinOp "::" (EVar "o") (EApp (EApp (EApp (EApp (EVar "nestedRequireGoals") (EVar "mctx")) (EVar "rigidIds")) (EVar "omEmpty")) (EListLit (EVar "o"))))))) (EVar "goals")))))
(DTypeSig false "noteLiveMembers" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))
(DFunDef false "noteLiveMembers" ((PVar "mctx") (PVar "monos")) (EMatch (EApp (EApp (EVar "filterList") (EApp (EVar "isLiveMember") (EVar "mctx"))) (EVar "monos")) (arm (PList) () (ELit LUnit)) (arm (PVar "open") () (EBlock (DoLet false false (PVar "live") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "liveMembersRef") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "liveMembersRef")) (ERecordUpdate (EVar "live") ((fa "lmMonos" (EBinOp "++" (EVar "open") (EFieldAccess (EVar "live") "lmMonos"))))))) (DoExpr (EApp (EApp (EVar "addLiveVars") (EVar "mctx")) (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "open"))))))))
(DTypeSig false "liveMemberIds" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "liveMemberIds" ((PVar "mctx")) (EBlock (DoLet false false (PVar "live") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "liveMembersRef") "value")) (DoExpr (EIf (EApp (EApp (EVar "anyList") (EVar "tyvarIsBound")) (EFieldAccess (EVar "live") "lmCells")) (EBlock (DoLet false false (PTuple (PVar "bound") (PVar "open")) (EApp (EApp (EVar "partition") (EVar "tyvarIsBound")) (EFieldAccess (EVar "live") "lmCells"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "liveMembersRef")) (ERecordUpdate (EVar "live") ((fa "lmCells" (EVar "open")))))) (DoExpr (EApp (EApp (EVar "addLiveVars") (EVar "mctx")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EApp (EVar "monoVarCells") (EApp (EVar "TVar") (EVar "c"))))) (EVar "bound"))))) (ELit LUnit))) (DoExpr (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "liveMembersRef") "value") "lmIds"))))
(DTypeSig false "tyvarIsBound" (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyCon "Bool")))
(DFunDef false "tyvarIsBound" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Link" PWild) () (EVar "True")) (arm (PCon "Unbound" PWild PWild) () (EVar "False"))))
(DTypeSig false "addLiveVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Tyvar"))) (TyCon "Unit"))))
(DFunDef false "addLiveVars" ((PVar "mctx") (PVar "cells")) (EBlock (DoLet false false (PVar "live") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "liveMembersRef") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "liveMembersRef")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "c")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "intToString") (EApp (EVar "tyvarId") (EVar "c")))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "key")) (EFieldAccess (EVar "acc") "lmIds")) (EApp (EVar "not") (EApp (EApp (EVar "isLiveVar") (EVar "mctx")) (EApp (EVar "tyvarId") (EVar "c"))))) (EVar "acc") (ERecordUpdate (EVar "acc") ((fa "lmCells" (EBinOp "::" (EVar "c") (EFieldAccess (EVar "acc") "lmCells"))) (fa "lmIds" (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EFieldAccess (EVar "acc") "lmIds")))))))))) (EVar "live")) (EVar "cells"))))))
(DTypeSig false "isLiveMember" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "isLiveMember" ((PVar "mctx") (PVar "m")) (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "liveVarIdsOf") (EVar "mctx")) (EVar "m"))))
(DTypeSig false "liveVarIdsOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "liveVarIdsOf" ((PVar "mctx") (PVar "m")) (EApp (EApp (EVar "filterList") (EApp (EVar "isLiveVar") (EVar "mctx"))) (EApp (EVar "monoUnboundIds") (EVar "m"))))
(DTypeSig false "isLiveVar" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isLiveVar" ((PVar "mctx") (PVar "i")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "isPoisoned") (EVar "mctx")) (EVar "i"))) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "deferrableVarIds") "value")))))
(DTypeSig false "userExternSchemes" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))
(DFunDef false "userExternSchemes" ((PVar "mctx") (PVar "decls")) (EApp (EApp (EVar "externSchemesGo") (EVar "mctx")) (EApp (EVar "nonGeneratedExternDecls") (EApp (EVar "externDecls") (EVar "decls")))))
(DTypeSig true "externSchemesGo" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))
(DFunDef false "externSchemesGo" ((PVar "mctx") (PVar "decls")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PVar "ty"))) (ETuple (EVar "n") (EApp (EApp (EVar "sigToScheme") (EVar "mctx")) (EVar "ty"))))) (EApp (EVar "directExternSigs") (EVar "decls"))))
(DTypeSig false "sigsOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty")))))
(DFunDef false "sigsOf" ((PList)) (EListLit))
(DFunDef false "sigsOf" ((PCons (PCon "DTypeSig" PWild (PVar "n") (PVar "ty") PWild) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "n") (EVar "ty")) (EApp (EVar "sigsOf") (EVar "rest"))))
(DFunDef false "sigsOf" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "sigsOf") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "sigsOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "sigsOf") (EVar "rest")))
(DTypeSig false "registerImportOverlay" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "TcEnv")))))
(DFunDef false "registerImportOverlay" ((PVar "env") (PVar "prog") (PVar "overlay")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "seedParamPolarityFixpointScoped") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "overlay")) (EVar "overlay"))) (DoLet false false (PVar "ctorPop") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph") "crossRun") "universeCtorPop") "value")) (DoLet false false (PVar "recordPop") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph") "crossRun") "universeRecordPop") "value")) (DoLet false false (PVar "served") (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (ETuple (EVar "d") (EApp (EApp (EApp (EVar "overlayCachedRows") (EVar "ctorPop")) (EVar "recordPop")) (EVar "d"))))) (EVar "overlay"))) (DoExpr (EApp (EApp (EVar "recordDeclKinds") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "p")) (EIf (EApp (EVar "isNone") (EApp (EVar "snd") (EVar "p"))) (EApp (EVar "Some") (EApp (EVar "fst") (EVar "p"))) (EVar "None")))) (EVar "served")))) (DoLet false false (PVar "env1") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "e") (PVar "p")) (EIf (EApp (EVar "isAliasDecl") (EApp (EVar "fst") (EVar "p"))) (EApp (EApp (EVar "registerData") (EVar "e")) (EApp (EVar "fst") (EVar "p"))) (EVar "e")))) (EVar "env")) (EVar "served"))) (DoExpr (EApp (EApp (EVar "rejectCyclicAliases") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "prog"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "e") (PVar "p")) (EMatch (EApp (EVar "snd") (EVar "p")) (arm (PCon "None") () (EIf (EApp (EVar "isAliasDecl") (EApp (EVar "fst") (EVar "p"))) (EVar "e") (EApp (EApp (EVar "registerData") (EVar "e")) (EApp (EVar "fst") (EVar "p"))))) (arm (PCon "Some" (PVar "rows")) () (EApp (EApp (EVar "registerCachedRows") (EVar "e")) (EVar "rows")))))) (EVar "env1")) (EVar "served")))))
(DData Private "ServedData" () ((variant "ServedData" (ConPos (TyCon "TyConOrigin") (TyCon "String") (TyApp (TyCon "List") (TyCon "CachedCtor"))))) ())
(DTypeSig false "overlayCachedRows" (TyFun (TyApp (TyCon "SpellingPop") (TyCon "Scheme")) (TyFun (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo")) (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "ServedData"))))))
(DFunDef false "overlayCachedRows" ((PVar "ctorPop") (PVar "recordPop") (PRec "DData" ((rf "dataName" None) (rf "dataCtors" None) (rf "dataOrigin" None)) true)) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "ServedData") (EVar "dataOrigin")) (EVar "dataName"))) (EApp (EApp (EApp (EApp (EVar "cachedVariantRows") (EVar "ctorPop")) (EVar "recordPop")) (EVar "dataOrigin")) (EVar "dataCtors"))))
(DFunDef false "overlayCachedRows" (PWild PWild PWild) (EVar "None"))
(DData Private "CachedCtor" () ((variant "CachedCtor" (ConPos (TyCon "String") (TyCon "Scheme") (TyApp (TyCon "Option") (TyCon "RecordInfo"))))) ())
(DTypeSig false "cachedVariantRows" (TyFun (TyApp (TyCon "SpellingPop") (TyCon "Scheme")) (TyFun (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo")) (TyFun (TyCon "TyConOrigin") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "CachedCtor"))))))))
(DFunDef false "cachedVariantRows" ((PVar "ctorPop") (PVar "recordPop") (PVar "o") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Some") (EListLit))) (clause ((PCons (PCon "Variant" (PVar "cn") (PVar "payload")) (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "o")) (EVar "cn"))) (ELam ((PVar "ident")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "spLookupIdent") (EVar "ident")) (EVar "cn")) (EVar "ctorPop"))) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "cachedRecordRow") (EVar "recordPop")) (EVar "ident")) (EVar "cn")) (EVar "payload"))) (ELam ((PVar "ri")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "go") (EVar "rest"))) (ELam ((PVar "later")) (EApp (EVar "Some") (EBinOp "::" (EApp (EApp (EApp (EVar "CachedCtor") (EVar "cn")) (EVar "s")) (EVar "ri")) (EVar "later")))))))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "cachedRecordRow" (TyFun (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo")) (TyFun (TyCon "Ident") (TyFun (TyCon "String") (TyFun (TyCon "ConPayload") (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "RecordInfo"))))))))
(DFunDef false "cachedRecordRow" ((PVar "recordPop") (PVar "ident") (PVar "cn") (PCon "ConNamed" PWild PWild)) (EApp (EApp (EMethodRef "map") (EVar "Some")) (EApp (EApp (EApp (EVar "spLookupIdent") (EVar "ident")) (EVar "cn")) (EVar "recordPop"))))
(DFunDef false "cachedRecordRow" (PWild PWild PWild PWild) (EApp (EVar "Some") (EVar "None")))
(DTypeSig false "registerCachedRows" (TyFun (TyCon "TcEnv") (TyFun (TyCon "ServedData") (TyCon "TcEnv"))))
(DFunDef false "registerCachedRows" ((PVar "env0") (PCon "ServedData" (PVar "o") (PVar "tyName") (PVar "ctors"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "env") (PCon "CachedCtor" (PVar "cn") (PVar "s") (PVar "ri"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EApp (EVar "registerCachedRecord") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "o")) (EVar "tyName")) (EVar "cn"))) (EVar "ri"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "addCtor") (EVar "env")) (EVar "o")) (EVar "tyName")) (EVar "cn")) (EVar "s")))))) (EVar "env0")) (EVar "ctors")))
(DTypeSig false "registerCachedRecord" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyCon "Unit")))))))
(DFunDef false "registerCachedRecord" ((PVar "mctx") (PVar "o") (PVar "tyName") (PVar "key") (PVar "ri")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordPopRef")) (EApp (EApp (EApp (EApp (EApp (EVar "spInsert") (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "o")) (EVar "key"))) (EVar "key")) (EVar "tyName")) (EVar "ri")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordPopRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldOwnersRef")) (EApp (EApp (EApp (EVar "addFieldOwners") (EVar "key")) (EApp (EVar "recordFieldNames") (EVar "ri"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldOwnersRef") "value"))))))
(DTypeSig false "sigNamesToSet" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "sigNamesToSet" ((PList) (PVar "m")) (EVar "m"))
(DFunDef false "sigNamesToSet" ((PCons (PTuple (PVar "n") PWild) (PVar "rest")) (PVar "m")) (EApp (EApp (EVar "sigNamesToSet") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "m"))))
(DTypeSig false "processTopGroups" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))))))
(DFunDef false "processTopGroups" ((PVar "env") (PVar "sigs") (PVar "defs") (PVar "names")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "sigNameSetRef")) (EApp (EApp (EVar "sigNamesToSet") (EVar "sigs")) (EVar "omEmpty")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "sigTyMapRef")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EVar "sigs"))) (EVar "omEmpty")))) (DoLet false false (PVar "grouped") (EApp (EVar "groupClauses") (EVar "defs"))) (DoLet false false (PVar "deps") (EApp (EApp (EVar "depGraphMap") (EVar "names")) (EVar "grouped"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "processSCCs") (EVar "env")) (EVar "sigs")) (EVar "deps")) (EVar "grouped")) (EApp (EApp (EVar "tarjanSCCs") (EVar "names")) (EVar "deps"))))))
(DTypeSig false "settleRoot" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyCon "Unit"))))))
(DFunDef false "settleRoot" ((PVar "env") (PVar "exported") (PVar "schemes") (PVar "grouped")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoExpr (EApp (EApp (EVar "resolvePendingJoins") (EFieldAccess (EVar "env") "teDyn")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "settleFieldReads") (EVar "mctx")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "settleLiveGoals") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "contexts") (EApp (EVar "contextsHere") (EVar "mctx"))) (DoLet false false (PVar "failures") (EApp (EApp (EApp (EApp (EApp (EVar "EffectSolver.closeRootAuthorities") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef") "value")) (EApp (EVar "IdMap.unions") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EApp (EVar "rootCellsOf") (EVar "exported")) (EVar "contexts")) (EVar "schemes"))))) (EApp (EVar "widenOpenedFor") (EVar "mctx"))) (ELam ((PVar "site")) (EFieldAccess (EVar "site") "osFn")))) (DoLet false false (PVar "unsolved") (EApp (EApp (EApp (EVar "rootCellsOf") (EVar "exported")) (EVar "contexts")) (EVar "schemes"))) (DoLet false false (PVar "unsolvedIds") (EApp (EVar "IdMap.unions") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "unsolved")))) (DoExpr (EApp (EApp (EApp (EVar "reportEffectSummaryFailures") (EVar "mctx")) (EVar "None")) (EApp (EApp (EVar "filterList") (ELam ((PVar "f")) (EApp (EVar "not") (EApp (EApp (EVar "failureMentions") (EVar "unsolvedIds")) (EVar "f"))))) (EVar "failures")))) (DoLet false false PWild (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "seen") (PVar "u")) (EApp (EApp (EApp (EApp (EApp (EVar "reportUnsolvedExport") (EVar "mctx")) (EVar "schemes")) (EVar "grouped")) (EVar "seen")) (EVar "u")))) (EVar "Map.empty")) (EVar "unsolved"))) (DoExpr (ELit LUnit))))
(DTypeSig false "rootUnsettledMsg" (TyCon "String"))
(DFunDef false "rootUnsettledMsg" () (ELit (LString "internal error: an authority obligation was left undecided when the module closed, so this check may have accepted a value outside its bound; please report this program")))
(DTypeSig false "rootCellsOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))))
(DFunDef false "rootCellsOf" ((PVar "exported") (PVar "contexts") (PVar "schemes")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "name") (PVar "scheme"))) (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EVar "heldAuthIds") (EVar "scheme")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "contexts"))))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "exported")) (EApp (EVar "not") (EApp (EVar "IdMap.isEmpty") (EVar "ids")))) (EListLit (ETuple (EVar "name") (EVar "ids"))) (EListLit)))))) (EVar "schemes")))
(DTypeSig false "heldAuthIds" (TyFun (TyCon "Scheme") (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "heldAuthIds" ((PVar "scheme") (PVar "context")) (EBlock (DoLet false false (PCon "Forall" PWild PWild (PVar "auths") PWild PWild PWild) (EVar "scheme")) (DoLet false false (PVar "below") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "o")) (EFieldAccess (EVar "o") "voArgs"))) (EVar "context"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "id")) (EApp (EApp (EVar "IdMap.delete") (EVar "id")) (EVar "acc")))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "arg")) (EApp (EApp (EVar "authIdsIn") (EVar "arg")) (EVar "acc")))) (EApp (EVar "unquantifiedAuthIds") (EVar "scheme"))) (EVar "below"))) (EVar "auths")))))
(DTypeSig false "failureMentions" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "SummaryFailure") (TyCon "ObligationSite")) (TyCon "Bool"))))
(DFunDef false "failureMentions" ((PVar "ids") PWild) (EIf (EApp (EVar "Map.isEmpty") (EVar "ids")) (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "failureMentions" ((PVar "ids") (PVar "failure")) (EMatch (EFieldAccess (EVar "failure") "esfAuthority") (arm (PCon "Some" (PTuple (PVar "lo") (PVar "hi"))) () (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "c"))) (EVar "ids")))) (EBinOp "++" (EApp (EVar "authVars") (EVar "lo")) (EApp (EVar "authVars") (EVar "hi"))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "reportUnsolvedExport" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyTuple (TyCon "String") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))))
(DFunDef false "reportUnsolvedExport" ((PVar "mctx") (PVar "schemes") (PVar "grouped") (PVar "seen") (PTuple (PVar "name") (PVar "ids"))) (EIf (EApp (EApp (EApp (EVar "IdMap.foldWithKey") (ELam ((PVar "acc") (PVar "id") PWild) (EBinOp "&&" (EVar "acc") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "seen"))))) (EVar "True")) (EVar "ids")) (EVar "seen") (EBlock (DoLet false false (PVar "loc") (EMatch (EApp (EApp (EVar "clausesOf") (EVar "name")) (EVar "grouped")) (arm (PCons (PTuple PWild (PVar "body")) PWild) () (EApp (EVar "firstExprLoc") (EVar "body"))) (arm (PList) () (EVar "None")))) (DoLet false false (PVar "remedy") (EMatch (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "holdsCellOf") (EVar "name")) (EVar "ids"))) (EVar "schemes")) (arm (PCons (PTuple (PVar "held") PWild) PWild) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the authority is that of the module's value `")) (EApp (EVar "$core.display") (EVar "held"))) (ELit (LString "`, so give `"))) (EApp (EVar "$core.display") (EVar "held"))) (ELit (LString "` a type signature that names it")))) (arm (PList) () (EBinOp "++" (EBinOp "++" (ELit (LString "give `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`, or the value it uses, a type signature that names the authority")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TExportUnsolvedAuthority")) (EVar "loc")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "exported binding `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` has an authority in its type that nothing in this module determines; "))) (EApp (EVar "$core.display") (EVar "remedy"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "IdMap.union") (EVar "seen")) (EVar "ids"))))))
(DTypeSig false "holdsCellOf" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyTuple (TyCon "String") (TyCon "Scheme")) (TyCon "Bool")))))
(DFunDef false "holdsCellOf" ((PVar "name") (PVar "ids") (PTuple (PVar "other") (PVar "scheme"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "other") (EVar "name")) (EApp (EVar "not") (EApp (EVar "functionScheme") (EVar "scheme")))) (EApp (EApp (EApp (EVar "IdMap.foldWithKey") (ELam ((PVar "acc") (PVar "id") PWild) (EBinOp "||" (EVar "acc") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "ids"))))) (EVar "False")) (EApp (EApp (EVar "loneAuthIds") (EApp (EVar "schemeMono") (EVar "scheme"))) (EVar "Map.empty")))))
(DTypeSig false "closeExports" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))))
(DFunDef false "closeExports" ((PVar "mctx") (PVar "exported") (PVar "grouped") (PVar "schemes")) (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "config") "value") "tcIncrements")) (EVar "schemes") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "liveIds") (EApp (EVar "liveIdSet") (EVar "mctx"))) (DoLet false false (PVar "contexts") (EApp (EVar "contextsHere") (EVar "mctx"))) (DoLet false false (PTuple (PVar "published") (PVar "fixedRows")) (EApp (EApp (EApp (EApp (EVar "closeCovariantRows") (EVar "mctx")) (EVar "exported")) (EVar "contexts")) (EVar "schemes"))) (DoLet false false (PVar "authorities") (EApp (EVar "IdMap.unions") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EApp (EVar "rootCellsOf") (EVar "exported")) (EVar "contexts")) (EVar "published"))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "IdMap.isEmpty") (EVar "liveIds")) (EApp (EVar "IdMap.isEmpty") (EVar "fixedRows"))) (EApp (EVar "IdMap.isEmpty") (EVar "authorities"))) (EVar "published") (EBlock (DoLet false false (PVar "bindings") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "openBindingOf") (EVar "liveIds")) (EVar "fixedRows")) (EVar "contexts"))) (EVar "published"))) (DoLet false false (PVar "judged") (EApp (EApp (EVar "omDelete") (ELit (LString "main"))) (EVar "exported"))) (DoLet false false (PTuple (PVar "types") (PVar "rows")) (EApp (EApp (EApp (EApp (EVar "refuseOpen") (EVar "mctx")) (EVar "judged")) (EVar "grouped")) (EVar "bindings"))) (DoLet false false (PVar "refused") (ERecordCreate "RefusedParts" ((fa "rpTypes" (EApp (EApp (EVar "idSetOf") (EVar "types")) (EVar "Map.empty"))) (fa "rpRows" (EVar "rows")) (fa "rpAuthorities" (EVar "authorities"))))) (DoLet false true (PVar "publishedAs") (ELam ((PVar "b")) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "b") "obName") (ELit (LString "main"))) (EApp (EApp (EVar "omHasKey") (ELit (LString "main"))) (EVar "exported"))) (EApp (EApp (EApp (EVar "settledBody") (EVar "mctx")) (EVar "refused")) (EVar "b")) (EApp (EApp (EVar "quantifyingRefused") (EVar "refused")) (EVar "b"))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ETuple (EFieldAccess (EVar "b") "obName") (EApp (EVar "publishedAs") (EVar "b"))))) (EVar "bindings"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "contextsHere" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl")))))
(DFunDef false "contextsHere" ((PVar "mctx")) (EBlock (DoLet false true (PVar "own") (ELam ((PTuple (PTuple (PVar "name") (PVar "id")) (PVar "obls"))) (EIf (EBinOp "==" (EVar "id") (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (ETuple (EVar "name") (EVar "obls")))))) (DoExpr (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EMethodRef "filterMap") (EVar "own")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeObligationsRef") "value")))) (EVar "omEmpty")))))
(DData Private "OpenBinding" () ((variant "OpenBinding" (ConNamed (field "obName" (TyCon "String")) (field "obScheme" (TyCon "Scheme")) (field "obContext" (TyApp (TyCon "List") (TyCon "VecObl"))) (field "obTypes" (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Tyvar")))) (field "obRows" (TyApp (TyCon "List") (TyCon "Int")))))) ())
(DTypeSig false "openBindingOf" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))) (TyFun (TyTuple (TyCon "String") (TyCon "Scheme")) (TyCon "OpenBinding"))))))
(DFunDef false "openBindingOf" ((PVar "liveIds") (PVar "fixedRows") (PVar "contexts") (PTuple (PVar "name") (PVar "scheme"))) (EBlock (DoLet false false (PVar "context") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "contexts")))) (DoLet false false (PVar "quantified") (EApp (EApp (EVar "idSetOf") (EApp (EVar "schemeIds") (EVar "scheme"))) (EVar "Map.empty"))) (DoLet false false (PVar "cells") (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EBinOp "::" (EApp (EVar "schemeMono") (EVar "scheme")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "o")) (EFieldAccess (EVar "o") "voArgs"))) (EVar "context"))))) (DoLet false true (PVar "isOpen") (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EApp (EVar "IdMap.has") (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "liveIds")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "quantified")))))) (DoExpr (ERecordCreate "OpenBinding" ((fa "obName" (EVar "name")) (fa "obScheme" (EVar "scheme")) (fa "obContext" (EVar "context")) (fa "obTypes" (EApp (EApp (EVar "filterList") (EVar "isOpen")) (EVar "cells"))) (fa "obRows" (EIf (EApp (EVar "IdMap.isEmpty") (EVar "fixedRows")) (EListLit) (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "fixedRows")))) (EApp (EVar "IdMap.keys") (EApp (EApp (EVar "heldRowIds") (EVar "scheme")) (EVar "context")))))))))))
(DTypeSig false "heldRowIds" (TyFun (TyCon "Scheme") (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "heldRowIds" ((PVar "scheme") (PVar "context")) (EBlock (DoLet false false (PCon "Forall" PWild (PVar "rows") PWild PWild PWild PWild) (EVar "scheme")) (DoLet false false (PVar "below") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "o")) (EFieldAccess (EVar "o") "voArgs"))) (EVar "context"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "id")) (EApp (EApp (EVar "IdMap.delete") (EVar "id")) (EVar "acc")))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "arg")) (EApp (EApp (EVar "effectRoots") (EVar "arg")) (EVar "acc")))) (EApp (EVar "unquantifiedRowIds") (EVar "scheme"))) (EVar "below"))) (EVar "rows")))))
(DTypeSig false "closeCovariantRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))))
(DFunDef false "closeCovariantRows" ((PVar "mctx") (PVar "exported") (PVar "contexts") (PVar "schemes")) (EBlock (DoLet false true (PVar "noteBinding") (ELam ((PVar "acc")) (ELam ((PTuple (PVar "name") (PVar "scheme"))) (EBlock (DoLet false false (PVar "context") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "contexts")))) (DoLet false false (PVar "ids") (EApp (EApp (EVar "heldRowIds") (EVar "scheme")) (EVar "context"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "exported"))) (EApp (EVar "IdMap.isEmpty") (EVar "ids"))) (EVar "acc") (EBlock (DoLet false false (PCon "Forall" PWild PWild PWild PWild (PVar "force") (PVar "mono")) (EVar "scheme")) (DoLet false true (PVar "note") (ELam ((PVar "at")) (ELam ((PVar "t")) (ELam ((PVar "rows")) (EApp (EApp (EApp (EApp (EApp (EVar "rowPositions") (EVar "mctx")) (ELam ((PVar "id")) (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "ids")))) (EVar "at")) (EVar "t")) (EVar "rows")))))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "rows") (PVar "arg")) (EApp (EApp (EApp (EVar "note") (EVar "Held")) (EVar "arg")) (EVar "rows")))) (EApp (EApp (EApp (EVar "note") (EVar "Produced")) (EApp (EVar "TEff") (EVar "force"))) (EApp (EApp (EApp (EVar "note") (EVar "Produced")) (EVar "mono")) (EVar "acc")))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "o")) (EFieldAccess (EVar "o") "voArgs"))) (EVar "context"))))))))))) (DoLet false false (PVar "held") (EApp (EApp (EApp (EMethodRef "fold") (EVar "noteBinding")) (EVar "IdMap.empty")) (EVar "schemes"))) (DoLet false false (PTuple (PVar "free") (PVar "fixed")) (EApp (EApp (EVar "partition") (ELam ((PVar "row")) (EFieldAccess (EVar "row") "orCovariant"))) (EApp (EVar "IdMap.values") (EVar "held")))) (DoLet false false (PVar "copies") (EApp (EVar "IdMap.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "effvarId") (EFieldAccess (EVar "row") "orCell")) (EApp (EApp (EVar "freshEffvar") (EVar "mctx")) (ELit LUnit))))) (EVar "free")))) (DoLet false false (PVar "published") (EIf (EApp (EVar "isEmptyL") (EVar "free")) (EVar "schemes") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "name") (PVar "scheme"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "exported")) (ETuple (EVar "name") (EApp (EApp (EApp (EVar "quantifyingCopies") (EVar "mctx")) (EVar "copies")) (EVar "scheme"))) (ETuple (EVar "name") (EVar "scheme"))))) (EVar "schemes")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "row")) (EApp (EApp (EApp (EVar "bindRow") (EVar "mctx")) (EFieldAccess (EVar "row") "orCell")) (EVar "pureRow")))) (EVar "free"))) (DoExpr (ETuple (EVar "published") (EApp (EApp (EVar "idSetOf") (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EApp (EVar "effvarId") (EFieldAccess (EVar "row") "orCell")))) (EVar "fixed"))) (EVar "Map.empty"))))))
(DTypeSig false "quantifyingCopies" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyCon "Scheme") (TyCon "Scheme")))))
(DFunDef false "quantifyingCopies" ((PVar "mctx") (PVar "copies") (PVar "scheme")) (EBlock (DoLet false false (PCon "Forall" (PVar "ids") (PVar "rows") (PVar "auths") (PVar "residual") (PVar "force") (PVar "mono")) (EVar "scheme")) (DoLet false false (PVar "own") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "id")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "copy")) (ETuple (EVar "id") (EVar "copy")))) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "copies"))))) (EApp (EVar "IdMap.keys") (EApp (EApp (EVar "effectRoots") (EVar "mono")) (EVar "IdMap.empty"))))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "own")) (EVar "scheme") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EVar "ids")) (EBinOp "++" (EVar "rows") (EApp (EApp (EMethodRef "map") (EBinOp ">>" (EVar "snd") (EVar "effvarId"))) (EVar "own")))) (EVar "auths")) (EVar "residual")) (EVar "force")) (EApp (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EListLit)) (EVar "own")) (EListLit)) (EVar "mono")))))))
(DData Private "OpenRow" () ((variant "OpenRow" (ConNamed (field "orCell" (TyApp (TyCon "Ref") (TyCon "Effvar"))) (field "orCovariant" (TyCon "Bool"))))) ())
(DData Private "Position" () ((variant "Produced" (ConPos)) (variant "Taken" (ConPos)) (variant "Held" (ConPos))) ())
(DTypeSig false "rowPositions" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyFun (TyCon "Position") (TyFun (TyCon "Mono") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "OpenRow")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "OpenRow"))))))))
(DFunDef false "rowPositions" ((PVar "mctx") (PVar "counts")) (ELetGroup ((lgb "go" (clause ((PVar "at") (PVar "t") (PVar "acc")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" (PVar "a") (PVar "row") (PVar "b")) () (EApp (EApp (EApp (EVar "go") (EVar "at")) (EVar "b")) (EApp (EApp (EApp (EVar "go") (EApp (EVar "flipped") (EVar "at"))) (EVar "a")) (EApp (EApp (EApp (EVar "noteRow") (EVar "at")) (EVar "row")) (EVar "acc"))))) (arm (PCon "TApp" (PVar "f") (PVar "a")) () (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "slotOf") (EVar "at")) (EVar "f"))) (EVar "a")) (EApp (EApp (EApp (EVar "go") (EVar "at")) (EVar "f")) (EVar "acc")))) (arm (PCon "TQual" (PVar "a") PWild) () (EApp (EApp (EApp (EVar "go") (EVar "at")) (EVar "a")) (EVar "acc"))) (arm (PCon "TEff" (PVar "row")) () (EApp (EApp (EApp (EVar "noteRow") (EVar "at")) (EVar "row")) (EVar "acc"))) (arm (POr (PCon "TVar" PWild) (PCon "TCon" PWild PWild) (PCon "TRigid" PWild) (PCon "TAuth" PWild)) () (EVar "acc"))))) (lgb "noteRow" (clause ((PVar "at") (PVar "row") (PVar "acc")) (EApp (EApp (EApp (EVar "IdMap.foldWithKey") (ELam ((PVar "m") (PVar "id") (PVar "cell")) (EIf (EApp (EVar "counts") (EVar "id")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EApp (EVar "option") (EVar "True")) (ELam ((PVar "r")) (EFieldAccess (EVar "r") "orCovariant"))) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "m")))) (DoExpr (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (ERecordCreate "OpenRow" ((fa "orCell" (EVar "cell")) (fa "orCovariant" (EBinOp "&&" (EVar "before") (EApp (EVar "isProduced") (EVar "at"))))))) (EVar "m")))) (EVar "m")))) (EVar "acc")) (EApp (EApp (EVar "effectCells") (EApp (EVar "TEff") (EVar "row"))) (EVar "IdMap.empty"))))) (lgb "slotOf" (clause ((PVar "at") (PVar "f")) (EMatch (EApp (EApp (EVar "producedSlotCovariants") (EVar "mctx")) (EVar "f")) (arm (PCons (PCon "True") PWild) () (EVar "at")) (arm PWild () (EVar "Held"))))) (lgb "flipped" (clause ((PCon "Produced")) (EVar "Taken")) (clause ((PCon "Taken")) (EVar "Produced")) (clause ((PCon "Held")) (EVar "Held"))) (lgb "isProduced" (clause ((PCon "Produced")) (EVar "True")) (clause (PWild) (EVar "False")))) (EVar "go")))
(DTypeSig false "refuseOpen" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyCon "OpenBinding")) (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))))
(DFunDef false "refuseOpen" ((PVar "mctx") (PVar "exported") (PVar "grouped") (PVar "bindings")) (EBlock (DoLet false true (PVar "first") (ELam ((PVar "idsOf")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "b")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "id")) (EApp (EApp (EApp (EApp (EVar "IdMap.insertWith") (ELam (PWild (PVar "earlier")) (EVar "earlier"))) (EVar "id")) (EVar "b")) (EVar "m")))) (EVar "acc")) (EApp (EVar "idsOf") (EVar "b"))))) (EVar "IdMap.empty")) (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EApp (EVar "not") (EApp (EApp (EVar "isFunctionBinding") (EVar "grouped")) (EFieldAccess (EVar "b") "obName"))))) (EVar "bindings"))))) (DoLet false false (PVar "typeOwners") (EApp (EVar "first") (ELam ((PVar "b")) (EApp (EApp (EMethodRef "map") (EVar "tyvarId")) (EFieldAccess (EVar "b") "obTypes"))))) (DoLet false false (PVar "rowOwners") (EApp (EVar "first") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "obRows")))) (DoLet false true (PVar "judge") (ELam ((PTuple (PVar "types") (PVar "rows"))) (ELam ((PVar "b")) (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "isPoisoned") (EVar "mctx")) (EApp (EVar "tyvarId") (EVar "c")))))) (EFieldAccess (EVar "b") "obTypes"))) (DoLet false false (PVar "ids") (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "rows"))))) (EFieldAccess (EVar "b") "obRows"))) (DoLet false false (PVar "owner") (EMatch (EVar "cells") (arm (PCons (PVar "cell") PWild) () (EApp (EApp (EVar "IdMap.get") (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "typeOwners"))) (arm (PList) () (EApp (EApp (EMethodRef "andThen") (EApp (EVar "head") (EVar "ids"))) (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EVar "rowOwners"))))))) (DoExpr (EIf (EBinOp "||" (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "cells")) (EApp (EVar "isEmptyL") (EVar "ids"))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "b") "obName")) (EVar "exported")))) (ETuple (EVar "types") (EVar "rows")) (EBlock (DoExpr (EIf (EApp (EVar "IdMap.isEmpty") (EApp (EApp (EVar "heldAuthIds") (EFieldAccess (EVar "b") "obScheme")) (EFieldAccess (EVar "b") "obContext"))) (EApp (EApp (EApp (EApp (EVar "reportOpenExport") (EVar "mctx")) (EVar "grouped")) (EApp (EApp (EVar "optionOr") (EVar "b")) (EVar "owner"))) (EVar "b")) (ELit LUnit))) (DoExpr (ETuple (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "closeRefused") (EVar "mctx"))) (EVar "cells")) (EVar "types")) (EApp (EApp (EVar "idSetOf") (EVar "ids")) (EVar "rows"))))))))))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (EVar "judge")) (ETuple (EListLit) (EVar "IdMap.empty"))) (EVar "bindings")))))
(DTypeSig false "isFunctionBinding" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isFunctionBinding" ((PVar "grouped") (PVar "name")) (EApp (EApp (EVar "anyList") (ELam ((PTuple (PVar "pats") (PVar "body"))) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "pats")) (EApp (EVar "isSyntacticLambda") (EVar "body"))))) (EApp (EApp (EVar "clausesOf") (EVar "name")) (EVar "grouped"))))
(DTypeSig false "closeRefused" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "closeRefused" ((PVar "mctx") (PVar "cell")) (EMatch (EApp (EVar "normalize") (EApp (EVar "TVar") (EVar "cell"))) (arm (PCon "TVar" (PVar "root")) ((GBool (EBinOp ">=" (EApp (EVar "tyvarId") (EVar "root")) (ELit (LInt 0))))) (EBlock (DoLet false false (PVar "refused") (EApp (EVar "refusedVar") (EVar "mctx"))) (DoExpr (EApp (EApp (EApp (EVar "unify") (EVar "mctx")) (EApp (EVar "TVar") (EVar "root"))) (EVar "refused"))) (DoExpr (EApp (EVar "monoUnboundIds") (EVar "refused"))))) (arm PWild () (EListLit))))
(DData Private "RefusedParts" () ((variant "RefusedParts" (ConNamed (field "rpTypes" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "rpRows" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "rpAuthorities" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))) ())
(DTypeSig false "quantifyingRefused" (TyFun (TyCon "RefusedParts") (TyFun (TyCon "OpenBinding") (TyCon "Scheme"))))
(DFunDef false "quantifyingRefused" ((PVar "refused") (PVar "b")) (EBlock (DoLet false false (PCon "Forall" (PVar "ids") (PVar "rows") (PVar "auths") (PVar "residual") (PVar "force") (PVar "mono")) (EFieldAccess (EVar "b") "obScheme")) (DoLet false true (PVar "refusedOf") (ELam ((PVar "known")) (ELam ((PVar "held")) (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "known")))) (EVar "held"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EBinOp "++" (EVar "ids") (EApp (EVar "dedupI") (EApp (EApp (EVar "refusedOf") (EFieldAccess (EVar "refused") "rpTypes")) (EApp (EVar "monoUnboundIds") (EVar "mono")))))) (EBinOp "++" (EVar "rows") (EApp (EApp (EVar "refusedOf") (EFieldAccess (EVar "refused") "rpRows")) (EApp (EVar "IdMap.keys") (EApp (EApp (EVar "heldRowIds") (EFieldAccess (EVar "b") "obScheme")) (EFieldAccess (EVar "b") "obContext")))))) (EBinOp "++" (EVar "auths") (EApp (EApp (EVar "refusedOf") (EFieldAccess (EVar "refused") "rpAuthorities")) (EApp (EVar "IdMap.keys") (EApp (EApp (EVar "heldAuthIds") (EFieldAccess (EVar "b") "obScheme")) (EFieldAccess (EVar "b") "obContext")))))) (EVar "residual")) (EVar "force")) (EVar "mono")))))
(DTypeSig false "settledBody" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "RefusedParts") (TyFun (TyCon "OpenBinding") (TyCon "Scheme")))))
(DFunDef false "settledBody" ((PVar "mctx") (PVar "refused") (PVar "b")) (EBlock (DoLet false false (PCon "Forall" (PVar "ids") (PVar "rows") (PVar "auths") (PVar "residual") (PVar "force") (PVar "mono")) (EApp (EApp (EVar "quantifyingRefused") (EVar "refused")) (EVar "b"))) (DoLet false false (PVar "types") (EApp (EApp (EMethodRef "map") (ELam ((PVar "cell")) (ETuple (EApp (EVar "tyvarId") (EVar "cell")) (EApp (EVar "tconBuiltin") (ELit (LString "Unit")))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "isPoisoned") (EVar "mctx")) (EApp (EVar "tyvarId") (EVar "c")))))) (EFieldAccess (EVar "b") "obTypes")))) (DoLet false false (PVar "effects") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EApp (EVar "Ref") (EApp (EApp (EVar "ELink") (ELit (LInt 0))) (EVar "pureRow")))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EFieldAccess (EVar "refused") "rpRows"))))) (EFieldAccess (EVar "b") "obRows")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EVar "ids")) (EVar "rows")) (EVar "auths")) (EVar "residual")) (EVar "force")) (EApp (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "types")) (EVar "effects")) (EListLit)) (EVar "mono"))))))
(DTypeSig false "reportOpenExport" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyCon "OpenBinding") (TyFun (TyCon "OpenBinding") (TyCon "Unit"))))))
(DFunDef false "reportOpenExport" ((PVar "mctx") (PVar "grouped") (PVar "owner") (PVar "b")) (EBlock (DoLet false false (PVar "loc") (EMatch (EApp (EApp (EVar "clausesOf") (EFieldAccess (EVar "b") "obName")) (EVar "grouped")) (arm (PCons (PTuple PWild (PVar "body")) PWild) () (EApp (EVar "firstExprLoc") (EVar "body"))) (arm (PList) () (EVar "None")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TExportOpenType")) (EVar "loc")) (EApp (EApp (EApp (EVar "openExportMsg") (EFieldAccess (EVar "b") "obName")) (EApp (EApp (EApp (EVar "withBlanks") (EVar "mctx")) (EFieldAccess (EVar "b") "obContext")) (EVar "b"))) (EFieldAccess (EVar "owner") "obName"))) (EApp (EApp (EApp (EVar "openExportHelp") (EFieldAccess (EVar "owner") "obName")) (EIf (EBinOp "==" (EFieldAccess (EVar "owner") "obName") (EFieldAccess (EVar "b") "obName")) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "withBlanks") (EVar "mctx")) (EListLit)) (EVar "owner"))))) (EApp (EVar "functionScheme") (EFieldAccess (EVar "owner") "obScheme")))) (EVar "None")))))
(DTypeSig false "withBlanks" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyFun (TyCon "OpenBinding") (TyCon "String")))))
(DFunDef false "withBlanks" ((PVar "mctx") (PVar "context") (PVar "b")) (EBlock (DoLet false false (PCon "Forall" (PVar "ids") (PVar "rows") (PVar "auths") (PVar "residual") (PVar "force") (PVar "mono")) (EFieldAccess (EVar "b") "obScheme")) (DoLet false false (PVar "types") (EApp (EApp (EMethodRef "map") (ELam ((PVar "cell")) (ETuple (EApp (EVar "tyvarId") (EVar "cell")) (EApp (EVar "TRigid") (ELit (LString "_")))))) (EFieldAccess (EVar "b") "obTypes"))) (DoLet false false (PVar "blankRow") (EApp (EVar "Ref") (EApp (EApp (EVar "ELink") (ELit (LInt 0))) (EApp (EApp (EVar "EffRow") (EListLit (EApp (EApp (EVar "Atom") (EApp (EVar "builtinLabel") (ELit (LString "_")))) (EApp (EVar "AConst") (EVar "PUnit"))))) (EVar "None"))))) (DoLet false false (PVar "effects") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EVar "blankRow")))) (EFieldAccess (EVar "b") "obRows"))) (DoLet false false (PVar "blank") (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "types")) (EVar "effects")) (EListLit))) (DoExpr (EApp (EApp (EVar "ppSchemeCon") (EApp (EApp (EMethodRef "map") (ELam ((PVar "o")) (ERecordUpdate (EVar "o") ((fa "voArgs" (EApp (EApp (EMethodRef "map") (EVar "blank")) (EFieldAccess (EVar "o") "voArgs"))))))) (EVar "context"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EVar "ids")) (EVar "rows")) (EVar "auths")) (EVar "residual")) (EVar "force")) (EApp (EVar "blank") (EVar "mono")))))))
(DTypeSig false "functionScheme" (TyFun (TyCon "Scheme") (TyCon "Bool")))
(DFunDef false "functionScheme" ((PCon "Forall" PWild PWild PWild PWild PWild (PVar "mono"))) (EMatch (EApp (EVar "normalize") (EVar "mono")) (arm (PCon "TFun" PWild PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "processSCCs" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))))))))
(DFunDef false "processSCCs" ((PVar "outer") (PVar "sigs") (PVar "deps") (PVar "grouped0") (PVar "sccs")) (ELetGroup ((lgb "go" (clause (PWild (PVar "grouped") (PList)) (ETuple (EListLit) (EVar "grouped"))) (clause ((PVar "env") (PVar "grouped") (PCons (PVar "scc") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "contracted") (PVar "groups")) (EApp (EApp (EApp (EApp (EVar "bindingGroups") (EVar "env")) (EVar "deps")) (EVar "grouped")) (EVar "scc"))) (DoLet false false (PVar "marks") (EApp (EVar "goalMarks") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule"))) (DoLet false false (PTuple (PVar "env2") (PVar "schemes") (PVar "grouped2")) (EApp (EApp (EApp (EVar "goGroups") (EVar "contracted")) (EVar "grouped")) (EVar "groups"))) (DoExpr (EApp (EApp (EApp (EVar "settleAwaited") (EFieldAccess (EVar "env") "teDyn")) (EVar "marks")) (EApp (EApp (EVar "awaitedTypes") (EVar "groups")) (EVar "schemes")))) (DoLet false false (PTuple (PVar "restSchemes") (PVar "grouped3")) (EApp (EApp (EApp (EVar "go") (EVar "env2")) (EVar "grouped2")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "++" (EVar "schemes") (EVar "restSchemes")) (EVar "grouped3")))))) (lgb "goGroups" (clause ((PVar "env") (PVar "grouped") (PList)) (ETuple (EVar "env") (EListLit) (EVar "grouped"))) (clause ((PVar "env") (PVar "grouped") (PCons (PVar "group") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "env2") (PVar "schemes") (PVar "grouped2")) (EApp (EApp (EApp (EApp (EVar "processSCC") (EVar "env")) (EVar "sigs")) (EVar "grouped")) (EVar "group"))) (DoLet false false (PTuple (PVar "env3") (PVar "restSchemes") (PVar "grouped3")) (EApp (EApp (EApp (EVar "goGroups") (EVar "env2")) (EVar "grouped2")) (EVar "rest"))) (DoExpr (ETuple (EVar "env3") (EBinOp "++" (EVar "schemes") (EVar "restSchemes")) (EVar "grouped3"))))))) (EApp (EApp (EApp (EVar "go") (EVar "outer")) (EVar "grouped0")) (EVar "sccs"))))
(DData Private "BindingGroup" () ((variant "BindingGroup" (ConNamed (field "bgMembers" (TyApp (TyCon "List") (TyCon "String"))) (field "bgAwaited" (TyCon "Bool"))))) ())
(DTypeSig false "goalMarks" (TyFun (TyCon "ModuleCtx") (TyCon "GoalMarks")))
(DFunDef false "goalMarks" ((PVar "mctx")) (ERecordCreate "GoalMarks" ((fa "gmGoals" (EApp (EApp (EVar "goalsMark") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (fa "gmObls" (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls"))) (fa "gmCalls" (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls"))))))
(DTypeSig false "awaitedTypes" (TyFun (TyApp (TyCon "List") (TyCon "BindingGroup")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "awaitedTypes" ((PVar "groups") (PVar "schemes")) (EBlock (DoLet false false (PVar "awaited") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "bgMembers"))) (EApp (EApp (EVar "filterList") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "bgAwaited"))) (EVar "groups")))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "name") (PCon "Forall" PWild PWild PWild PWild PWild (PVar "t")))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "awaited")) (EApp (EVar "Some") (EVar "t")) (EVar "None")))) (EVar "schemes")))))
(DTypeSig false "settleAwaited" (TyFun (TyCon "DynCtx") (TyFun (TyCon "GoalMarks") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))
(DFunDef false "settleAwaited" ((PVar "dyn") (PVar "marks") (PVar "types")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "dyn") "dcModule")) (DoLet false false (PVar "members") (EApp (EApp (EVar "filterList") (ELam ((PVar "t")) (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "liveVarIdsOf") (EVar "mctx")) (EVar "t"))))) (EVar "types"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "members")) (EBlock (DoLet false false (PVar "liveIds") (EApp (EApp (EVar "idSetOf") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "liveVarIdsOf") (EVar "mctx"))) (EVar "members"))) (EVar "Map.empty"))) (DoLet false false (PVar "addedObls") (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EFieldAccess (EVar "marks") "gmObls"))) (DoLet false false (PVar "goals") (EBinOp "++" (EVar "addedObls") (EApp (EApp (EVar "callUOblsWindow") (EVar "mctx")) (EFieldAccess (EVar "marks") "gmCalls")))) (DoLet false false (PVar "numObls") (EBinOp "++" (EVar "addedObls") (EApp (EApp (EApp (EVar "calleeNumObls") (EVar "mctx")) (EFieldAccess (EVar "marks") "gmCalls")) (EFieldAccess (EVar "marks") "gmGoals")))) (DoLet false false (PVar "othersIds") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "liveIds"))))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph"))) (EVar "goals"))) (EApp (EVar "numConstrainedIds") (EVar "numObls")))))) (EVar "omEmpty"))) (DoLet false false (PVar "unownedIds") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EApp (EVar "groupArgUnboundIds") (EVar "members")))) (EVar "othersIds"))) (DoLet false false (PVar "guard") (ERecordCreate "NumGuard" ((fa "ngGoals" (EVar "goals")) (fa "ngRigidIds" (EVar "othersIds")) (fa "ngOuterBelow" (EVar "None"))))) (DoLet false false (PVar "determine") (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EVar "improveByUniqueImpl") (EVar "dyn")) (EVar "othersIds")) (EVar "goals"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "determineGoals") (EVar "mctx")) (EVar "unownedIds")) (EListLit)) (EVar "goals")))))) (DoExpr (EApp (EVar "determine") (ELit LUnit))) (DoLet false false (PVar "withheld") (EApp (EApp (EVar "finalizeNumBoundary") (EVar "dyn")) (ERecordCreate "NumBoundary" ((fa "nbDisposition" (EApp (EVar "NumBoundaryOwnedScc") (EBinOp "+" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1))))) (fa "nbMembers" (EVar "members")) (fa "nbSurvivingIds" (EApp (EApp (EApp (EApp (EVar "tiedSurvivors") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "members")) (EDictApp "guard")) (EVar "othersIds"))) (fa "nbDefaultObls" (EVar "numObls")) (fa "nbAmbiguityObls" (EListLit)) (fa "nbGuard" (EDictApp "guard")))))) (DoExpr (EApp (EVar "determine") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "rejectWithheldAmbiguity") (EVar "mctx")) (EVar "unownedIds")) (EVar "withheld")) (EVar "goals")))) (ELit LUnit)))))
(DTypeSig false "bindingGroups" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "TcEnv") (TyApp (TyCon "List") (TyCon "BindingGroup"))))))))
(DFunDef false "bindingGroups" ((PVar "env") PWild PWild (PList (PVar "member"))) (ETuple (EVar "env") (EListLit (ERecordCreate "BindingGroup" ((fa "bgMembers" (EListLit (EVar "member"))) (fa "bgAwaited" (EVar "False")))))))
(DFunDef false "bindingGroups" ((PVar "env") (PVar "deps") (PVar "grouped") (PVar "members")) (EBlock (DoLet false false (PVar "contracts") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "memberContract") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "grouped"))) (EVar "members"))) (DoLet false false (PVar "signed") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "contracts"))) (EVar "omEmpty"))) (DoLet false false (PVar "inferred") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "signed"))))) (EVar "members"))) (EVar "omEmpty"))) (DoLet false false (PVar "edges") (ELam ((PVar "m")) (EApp (EApp (EVar "filterList") (ELam ((PVar "d")) (EApp (EApp (EVar "omHasKey") (EVar "d")) (EVar "inferred")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "deps")))))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "contracts")) (ETuple (EVar "env") (EListLit (ERecordCreate "BindingGroup" ((fa "bgMembers" (EVar "members")) (fa "bgAwaited" (EVar "False")))))) (ETuple (EApp (EApp (EVar "extendBindings") (EVar "env")) (EVar "contracts")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "group")) (ERecordCreate "BindingGroup" ((fa "bgMembers" (EVar "group")) (fa "bgAwaited" (EApp (EApp (EVar "anyList") (ELam ((PVar "m")) (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "inferred")))) (EVar "group"))))))) (EApp (EApp (EVar "tarjanSCCs") (EVar "members")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EVar "m") (EApp (EVar "edges") (EVar "m"))))) (EVar "members"))) (EVar "omEmpty")))))))))
(DTypeSig false "memberContract" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EnvBinding")))))))
(DFunDef false "memberContract" ((PVar "mctx") (PVar "grouped") (PVar "name")) (EBlock (DoLet false false (PVar "isFunction") (ELam ((PVar "clause")) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EApp (EVar "fst") (EVar "clause"))) (EApp (EVar "isSyntacticLambda") (EApp (EVar "snd") (EVar "clause")))))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigTyMapRef") "value")) (arm (PCon "Some" (PVar "ty")) ((GBool (EApp (EApp (EVar "allList") (EVar "isFunction")) (EApp (EApp (EVar "clausesOf") (EVar "name")) (EVar "grouped"))))) (EBlock (DoLet false false (PVar "binding") (EApp (EApp (EApp (EVar "contractBinding") (EVar "mctx")) (EVar "ty")) (EVar "None"))) (DoExpr (EListLit (ETuple (EVar "name") (EApp (EApp (EVar "bindingWithStandalone") (EVar "binding")) (EFieldAccess (EVar "binding") "ebValue"))))))) (arm PWild () (EListLit))))))
(DTypeSig false "processSCC" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyCon "BindingGroup") (TyTuple (TyCon "TcEnv") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))))))
(DFunDef false "processSCC" ((PVar "outer") (PVar "sigs") (PVar "grouped0") (PRec "BindingGroup" ((rf "bgMembers" (PVar "members")) (rf "bgAwaited" None)) false)) (EBlock (DoLet false false (PVar "env") (EApp (EApp (EVar "envAtIfSome") (EApp (EApp (EVar "membersSpanLoc") (EVar "grouped0")) (EVar "members"))) (EVar "outer"))) (DoLet false false (PVar "marking") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "markingRef") "value")) (DoLet false false (PVar "grouped") (EMatch (EVar "marking") (arm (PCon "Some" (PVar "mm")) () (EApp (EApp (EApp (EApp (EVar "markGroupClauses") (EVar "mm")) (EVar "env")) (EVar "members")) (EVar "grouped0"))) (arm (PCon "None") () (EVar "grouped0")))) (DoExpr (EApp (EApp (EVar "reportRefFaults") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EApp (EApp (EApp (EVar "groupRefFaults") (EApp (EVar "globalStanding") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule"))) (EVar "marking")) (EVar "members")) (EVar "grouped")))) (DoExpr (EApp (EApp (EVar "enterLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "beginEffectSummaryScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "oblN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls"))) (DoLet false false (PVar "callN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "obls"))) (DoLet false false (PVar "dictN0") (EApp (EApp (EVar "goalsMark") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (ELit LUnit))) (DoLet false false (PVar "placeholders") (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EVar "m") (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))))) (EVar "members"))) (DoLet false false (PVar "scopedMembers") (EApp (EApp (EApp (EApp (EVar "scopeMembers") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EApp (EVar "captureScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (EVar "grouped")) (EVar "placeholders"))) (DoLet false false (PTuple (PVar "regs") (PVar "sigTvMaps")) (EApp (EApp (EVar "preunifySigsEx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "scopedMembers"))) (DoLet false false (PVar "savedDeclared") (EApp (EApp (EVar "holdDeclared") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "member")) (EFieldAccess (EFieldAccess (EVar "member") "smDeclared") "value"))) (EVar "scopedMembers")))) (DoLet false false (PVar "env2") (EApp (EApp (EVar "extendBindings") (EVar "env")) (EApp (EApp (EMethodRef "map") (EVar "scopedMemberBinding")) (EVar "scopedMembers")))) (DoLet false false (PVar "groupCtx") (ERecordCreate "GroupCtx" ((fa "gcPendingEscapes" (EApp (EVar "Ref") (EListLit))) (fa "gcDeferredEscapes" (EApp (EVar "Ref") (EListLit))) (fa "gcBodyRows" (EApp (EVar "Ref") (EListLit))) (fa "gcDeclared" (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "smName") (EFieldAccess (EFieldAccess (EVar "m") "smDeclaredVars") "value")))) (EVar "scopedMembers")))))) (DoLet false false (PVar "groupEnv") (ERecordUpdate (EVar "env2") ((fa "teDyn" (ERecordUpdate (EFieldAccess (EVar "env2") "teDyn") ((fa "dcGroup" (EApp (EVar "Some") (EVar "groupCtx"))))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "inferMembers") (EVar "groupEnv")) (EVar "sigs")) (EVar "grouped")) (EVar "scopedMembers"))) (DoLet false false (PVar "windowGoals") (ELam (PWild) (EBinOp "++" (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls")) (EVar "oblN0")) (EApp (EApp (EVar "callUOblsWindow") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "callN0"))))) (DoLet false false (PVar "sigIds") (ELam (PWild) (EApp (EVar "sccProtectedSignatureIds") (EVar "sigTvMaps")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "settleDeterminedReads") (EFieldAccess (EVar "env") "teDyn")) (EVar "sigIds")) (ELam (PWild) (EApp (EApp (EApp (EVar "groupUnownedIds") (EVar "bgAwaited")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "placeholders"))) (EApp (EVar "sigIds") (ELit LUnit))))) (EVar "windowGoals"))) (DoExpr (EApp (EApp (EVar "settleFieldReads") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "settleIndexDiscards") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "False"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "member")) (EApp (EApp (EVar "checkRecursiveValue") (EFieldAccess (EVar "env") "teDyn")) (EFieldAccess (EVar "member") "smOwned")))) (EVar "scopedMembers"))) (DoExpr (EApp (EApp (EVar "resolvePendingJoins") (EFieldAccess (EVar "env") "teDyn")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "currentLevel") "value"))) (DoExpr (EApp (EApp (EVar "settlePatLitsDeclared") (EFieldAccess (EVar "env") "teDyn")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple PWild PWild (PVar "tvs"))) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "tvs")))) (EVar "sigTvMaps")))) (DoExpr (EApp (EApp (EVar "registerConstraintRegs") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "regs"))) (DoExpr (EApp (EApp (EVar "exitLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "protectedSigIds") (EApp (EVar "sccProtectedSignatureIds") (EVar "sigTvMaps"))) (DoLet false false (PVar "addedObls") (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls")) (EVar "oblN0"))) (DoLet false false (PVar "groupObls") (EBinOp "++" (EVar "addedObls") (EApp (EApp (EVar "callUOblsWindow") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "callN0")))) (DoLet false false (PVar "awaitedIds") (EApp (EApp (EVar "awaitedVarIds") (EVar "bgAwaited")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "placeholders")))) (DoLet false false (PVar "unownedIds") (EApp (EApp (EApp (EVar "groupUnownedIds") (EVar "bgAwaited")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "placeholders"))) (EVar "protectedSigIds"))) (DoExpr (EApp (EApp (EApp (EVar "improveByUniqueImpl") (EFieldAccess (EVar "env") "teDyn")) (EVar "protectedSigIds")) (EVar "addedObls"))) (DoExpr (EApp (EApp (EApp (EVar "improveByUniqueImpl") (EFieldAccess (EVar "env") "teDyn")) (EVar "protectedSigIds")) (EApp (EApp (EVar "callUOblsWindow") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "callN0")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "determineGoals") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "unownedIds")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "placeholders"))) (EVar "groupObls"))) (DoLet false false (PVar "defaultObls") (EBinOp "++" (EVar "addedObls") (EApp (EApp (EApp (EVar "calleeNumObls") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "callN0")) (EVar "dictN0")))) (DoLet false false (PVar "sccGuard") (ERecordCreate "NumGuard" ((fa "ngGoals" (EVar "groupObls")) (fa "ngRigidIds" (EVar "protectedSigIds")) (fa "ngOuterBelow" (EVar "None"))))) (DoLet false false (PVar "withheld") (EApp (EApp (EVar "finalizeNumBoundary") (EFieldAccess (EVar "env") "teDyn")) (ERecordCreate "NumBoundary" ((fa "nbDisposition" (EApp (EVar "NumBoundaryOwnedScc") (EBinOp "+" (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "currentLevel") "value") (ELit (LInt 1))))) (fa "nbMembers" (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "placeholders"))) (fa "nbSurvivingIds" (EApp (EApp (EApp (EApp (EVar "tiedSurvivors") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "placeholders"))) (EVar "sccGuard")) (EApp (EApp (EVar "omFromNames") (EVar "awaitedIds")) (EVar "protectedSigIds")))) (fa "nbDefaultObls" (EVar "defaultObls")) (fa "nbAmbiguityObls" (EVar "addedObls")) (fa "nbGuard" (EVar "sccGuard")))))) (DoExpr (EApp (EApp (EApp (EVar "improveByUniqueImpl") (EFieldAccess (EVar "env") "teDyn")) (EVar "protectedSigIds")) (EVar "groupObls"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "determineGoals") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "unownedIds")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "placeholders"))) (EVar "groupObls"))) (DoExpr (EApp (EApp (EVar "enterLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "retained") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "member")) (EApp (EApp (EVar "memberEffectRoots") (EVar "member")) (EVar "acc")))) (EVar "Map.empty")) (EVar "scopedMembers"))) (DoLet false false (PVar "groupRoles") (ERecordUpdate (EApp (EApp (EApp (EVar "quantifiableAuthorities") (EVar "env2")) (EVar "grouped")) (EVar "scopedMembers")) ((fa "rlRigidAfter" (EApp (EVar "Some") (EFieldAccess (EVar "savedDeclared") "dxAuths")))))) (DoLet false false (PVar "isSigned") (EApp (EApp (EVar "anyList") (ELam ((PVar "member")) (EFieldAccess (EFieldAccess (EVar "member") "smSigned") "value"))) (EVar "scopedMembers"))) (DoLet false false (PVar "types") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "placeholders"))) (DoLet false false (PVar "roles") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "goalRoles") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EVar "goalsReachingOut") (EListLit))) (EVar "types")) (EIf (EVar "isSigned") (EListLit) (EVar "types"))) (EApp (EApp (EApp (EVar "contextualMembers") (EVar "env2")) (EVar "grouped")) (EVar "scopedMembers"))) (EVar "groupRoles"))) (DoLet false false (PVar "residuals") (EApp (EApp (EApp (EApp (EApp (EVar "finishEffectSummaryScopeKeeping") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EVar "Some") (EVar "groupCtx"))) (EVar "roles")) (EVar "retained")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "member")) (EApp (EApp (EApp (EVar "borrowedEffectCells") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EFieldAccess (EVar "member") "smOwned") "bsValue")) (EVar "acc")))) (EVar "Map.empty")) (EVar "scopedMembers")))) (DoExpr (EApp (EApp (EVar "releaseDeclared") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "savedDeclared"))) (DoLet false false (PVar "rejected") (EApp (EApp (EVar "checkSigsTooGeneral") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "sigTvMaps"))) (DoExpr (EApp (EApp (EVar "flushPendingEscapes") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EVar "Some") (EVar "groupCtx")))) (DoExpr (EApp (EApp (EVar "exitLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "checkSigsEscaped") (EVar "env2")) (EVar "grouped")) (EVar "scopedMembers"))) (DoLet false false (PVar "standing") (EApp (EVar "standingSignatures") (EVar "sigTvMaps"))) (DoLet false false (PVar "writtenContext") (ERecordCreate "WrittenContext" ((fa "wcBinder" (EVar "DeclaredBySignature")) (fa "wcVarMaps" (EVar "standing")) (fa "wcVars" (EApp (EVar "sccProtectedSignatureIds") (EVar "standing"))) (fa "wcRigid" (EVar "protectedSigIds")) (fa "wcGivens" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "reg")) (EApp (EApp (EVar "withKnownSupers") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EApp (EVar "declaredPredicateSlots") (EFieldAccess (EVar "reg") "crIfaceMonos")) (EFieldAccess (EVar "reg") "crArgVecs"))))) (EVar "regs"))) (fa "wcReported" (EApp (EVar "gateRefutesSigned") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")))))) (DoExpr (EApp (EApp (EApp (EVar "checkWrittenContext") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "writtenContext")) (EVar "groupObls"))) (DoLet false false (PVar "marks") (ERecordCreate "GoalMarks" ((fa "gmGoals" (EVar "dictN0")) (fa "gmObls" (EVar "oblN0")) (fa "gmCalls" (EVar "callN0"))))) (DoLet false false (PVar "verdicts") (EApp (EApp (EApp (EApp (EVar "memberVerdicts") (EVar "env2")) (EVar "marks")) (EVar "grouped")) (EVar "scopedMembers"))) (DoExpr (EApp (EApp (EApp (EVar "checkSigsFixedByExpansive") (EVar "env2")) (EVar "verdicts")) (EVar "sigTvMaps"))) (DoLet false false (PVar "supplied") (EIf (EVar "isSigned") (EVar "IdMap.empty") (EApp (EApp (EApp (EVar "suppliedByContext") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "types")) (EVar "groupObls")))) (DoLet false false (PVar "typeSchemes") (EBinOp "|>" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "sccSchemes") (EVar "env2")) (EVar "sigs")) (EApp (EVar "isLetrecGroup") (EVar "members"))) (EVar "supplied")) (EVar "residuals")) (ELit (LInt 0))) (EVar "verdicts")) (EApp (EApp (EVar "publishContracts") (EVar "rejected")) (EVar "scopedMembers")))) (DoLet false false (PVar "schemes") (EIf (EVar "isSigned") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "quantifyWrittenContext") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "regs"))) (EVar "typeSchemes")) (EApp (EApp (EVar "zipL") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "typeSchemes"))) (EApp (EApp (EApp (EVar "quantifyGoalVars") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "marks")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "typeSchemes")))))) (DoLet false false (PVar "scopedSchemes") (EApp (EApp (EVar "alignScopedSchemes") (EVar "scopedMembers")) (EVar "schemes"))) (DoExpr (EApp (EApp (EVar "checkSigsOverExpansive") (EVar "env2")) (EVar "verdicts"))) (DoExpr (EApp (EApp (EVar "declareRigidVars") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EVar "omKeys") (EVar "protectedSigIds")))) (DoLet false false (PVar "callOblsDelta") (EApp (EApp (EVar "callOblsWindow") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "callN0"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerSchemeObligations") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "schemeDefIdsRef") "value")) (EVar "regs")) (EVar "sigTvMaps")) (EVar "callOblsDelta")) (EVar "addedObls")) (EVar "schemes"))) (DoExpr (EApp (EApp (EVar "noteLiveMembers") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "placeholders")))) (DoLet false false (PVar "callUObls") (EApp (EApp (EVar "callUOblsWindow") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "callN0"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "addedObls")) (EApp (EVar "isNonEmptyL") (EVar "callUObls"))) (EApp (EVar "isNonEmptyL") (EVar "groupObls"))) (EBlock (DoLet false false (PVar "liveIds") (EApp (EVar "liveMemberIds") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "rejectUndeterminedVectors") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "unownedIds")) (EVar "liveIds")) (EVar "addedObls")) (EBinOp "++" (EVar "callUObls") (EApp (EApp (EApp (EApp (EVar "nestedRequireGoals") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "unownedIds")) (EVar "liveIds")) (EVar "groupObls")))))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "rejectWithheldAmbiguity") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "unownedIds")) (EVar "withheld")) (EVar "groupObls"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerInferredConstraints") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "callOblsDelta")) (EVar "addedObls")) (EVar "scopedSchemes"))) (DoLet false false (PVar "groupCallsMark") (EApp (EApp (EVar "goalsMark") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (ELit LUnit))) (DoLet false false (PVar "groupedOut") (EMatch (EVar "marking") (arm (PCon "Some" (PVar "mm")) () (EApp (EApp (EApp (EApp (EApp (EVar "markRecursiveOccurrences") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "mm")) (EVar "placeholders")) (EVar "scopedMembers")) (EVar "grouped"))) (arm (PCon "None") () (EVar "grouped")))) (DoLet false false (PVar "groupCalls") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "groupCallGoals") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELam ((PVar "name")) (EApp (EApp (EVar "membersSpanLoc") (EVar "grouped")) (EListLit (EVar "name")))))) (EApp (EApp (EVar "goalsSince") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "groupCallsMark")))) (DoExpr (EApp (EApp (EApp (EVar "checkWrittenContext") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ERecordUpdate (EVar "writtenContext") ((fa "wcGivens" (EListLit))))) (EVar "groupCalls"))) (DoExpr (EApp (EApp (EApp (EVar "rejectUnsuppliedCalls") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "protectedSigIds")) (EVar "groupCalls"))) (DoExpr (EMatch (EVar "marking") (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EVar "recordTopGrants") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "currentModuleRef") "value")) (EVar "schemes")) (EVar "groupedOut"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (ETuple (EApp (EApp (EVar "extendTermBindings") (EVar "outer")) (EVar "schemes")) (EVar "schemes") (EVar "groupedOut")))))
(DTypeSig false "awaitedVarIds" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "awaitedVarIds" ((PVar "awaited") (PVar "monos")) (EIf (EVar "awaited") (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "monos"))) (EListLit)))
(DTypeSig false "groupUnownedIds" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "groupUnownedIds" ((PVar "awaited") (PVar "monos") (PVar "sigIds")) (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EApp (EVar "groupArgUnboundIds") (EVar "monos"))) (EApp (EApp (EVar "awaitedVarIds") (EVar "awaited")) (EVar "monos")))) (EVar "sigIds")))
(DTypeSig false "scopedMemberBinding" (TyFun (TyCon "ScopedMember") (TyTuple (TyCon "String") (TyCon "EnvBinding"))))
(DFunDef false "scopedMemberBinding" ((PVar "member")) (EBlock (DoLet false false (PVar "binding") (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "ordinaryEnvBinding") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EListLit)) (EListLit)) (EListLit)) (EListLit)) (EApp (EVar "memberForce") (EVar "member"))) (EFieldAccess (EFieldAccess (EVar "member") "smOwned") "bsRecursiveValue"))))) (EFieldAccess (EFieldAccess (EVar "member") "smRecursive") "value"))) (DoExpr (ETuple (EFieldAccess (EVar "member") "smName") (EApp (EApp (EVar "bindingWithStandalone") (EVar "binding")) (EFieldAccess (EVar "binding") "ebValue"))))))
(DTypeSig false "scopeMembers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "ScopedMember")))))))
(DFunDef false "scopeMembers" ((PVar "mctx") (PVar "parent") (PVar "grouped") (PVar "members0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PTuple (PVar "name") (PVar "mono")) (PVar "rest"))) (EBlock (DoLet false false (PVar "sid") (EApp (EApp (EApp (EVar "childScope") (EVar "mctx")) (EVar "parent")) (EApp (EVar "BindingOwner") (EVar "name")))) (DoLet false false (PVar "clauses") (EApp (EApp (EVar "clausesOf") (EVar "name")) (EVar "grouped"))) (DoLet false false (PVar "arity") (EMatch (EVar "clauses") (arm (PCons (PTuple (PVar "pats") PWild) PWild) () (EApp (EVar "listLen") (EVar "pats"))) (arm (PList) () (ELit (LInt 0))))) (DoLet false false (PVar "owned") (EApp (EApp (EApp (EVar "newBindingSummary") (EVar "arity")) (EApp (EVar "freshVar") (EVar "mctx"))) (EApp (EVar "freshEffectSummary") (EVar "mctx")))) (DoLet false false (PVar "force") (EMatch (EVar "clauses") (arm (PList (PTuple (PList) PWild)) () (EApp (EVar "Some") (EFieldAccess (EVar "owned") "bsForce"))) (arm PWild () (EVar "None")))) (DoExpr (EBinOp "::" (ERecordCreate "ScopedMember" ((fa "smName" (EVar "name")) (fa "smMono" (EVar "mono")) (fa "smOwned" (EVar "owned")) (fa "smDeclared" (EApp (EVar "Ref") (ERecordCreate "DeclaredIndices" ((fa "dxRows" (EVar "Map.empty")) (fa "dxAuths" (EVar "Map.empty")))))) (fa "smDeclaredVars" (EApp (EVar "Ref") (EListLit))) (fa "smSigned" (EApp (EVar "Ref") (EVar "False"))) (fa "smRecursive" (EApp (EVar "Ref") (EVar "None"))) (fa "smForce" (EVar "force")) (fa "smForceBound" (EApp (EVar "Ref") (EVar "None"))) (fa "smScope" (EVar "sid")))) (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "members0"))))
(DTypeSig false "quantifyWrittenContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyFun (TyTuple (TyCon "String") (TyCon "Scheme")) (TyTuple (TyCon "String") (TyCon "Scheme"))))))
(DFunDef false "quantifyWrittenContext" ((PVar "mctx") (PVar "regs") (PTuple (PVar "name") (PVar "scheme"))) (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "reg")) (EBinOp "==" (EFieldAccess (EVar "reg") "crName") (EVar "name")))) (EVar "regs")) (arm (PCon "Some" (PVar "reg")) () (ETuple (EVar "name") (EApp (EApp (EApp (EVar "quantifyStatedContext") (EVar "mctx")) (EApp (EApp (EDictApp "flatMap") (EVar "identity")) (EFieldAccess (EVar "reg") "crArgVecs"))) (EVar "scheme")))) (arm (PCon "None") () (ETuple (EVar "name") (EVar "scheme")))))
(DTypeSig false "alignScopedSchemes" (TyFun (TyApp (TyCon "List") (TyCon "ScopedMember")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyApp (TyCon "List") (TyCon "ScopedScheme")))))
(DFunDef false "alignScopedSchemes" ((PList) (PList)) (EListLit))
(DFunDef false "alignScopedSchemes" ((PCons (PVar "member") (PVar "members")) (PCons (PTuple (PVar "name") (PVar "scheme")) (PVar "schemes"))) (EIf (EBinOp "==" (EFieldAccess (EVar "member") "smName") (EVar "name")) (EBinOp "::" (ERecordCreate "ScopedScheme" ((fa "ssName" (EVar "name")) (fa "ssScheme" (EVar "scheme")) (fa "ssScope" (EFieldAccess (EVar "member") "smScope")))) (EApp (EApp (EVar "alignScopedSchemes") (EVar "members")) (EVar "schemes"))) (EIf (EVar "otherwise") (EApp (EVar "panic") (ELit (LString "scope/member scheme alignment mismatch"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "alignScopedSchemes" (PWild PWild) (EApp (EVar "panic") (ELit (LString "scope/member scheme arity mismatch"))))
(DTypeSig false "forcedEnv" (TyFun (TyCon "ScopedMember") (TyFun (TyCon "TcEnv") (TyCon "TcEnv"))))
(DFunDef false "forcedEnv" ((PVar "member") (PVar "env")) (EMatch (EFieldAccess (EVar "member") "smForce") (arm (PCon "None") () (EVar "env")) (arm (PCon "Some" PWild) () (EApp (EVar "withoutCaller") (EVar "env")))))
(DTypeSig false "withoutCaller" (TyFun (TyCon "TcEnv") (TyCon "TcEnv")))
(DFunDef false "withoutCaller" ((PVar "env")) (EBlock (DoLet false false (PVar "dyn") (EFieldAccess (EVar "env") "teDyn")) (DoExpr (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EVar "dyn") ((fa "dcForcing" (EVar "True"))))))))))
(DTypeSig false "inferMembers" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyCon "ScopedMember")) (TyCon "Unit"))))))
(DFunDef false "inferMembers" ((PVar "outer") (PVar "sigs") (PVar "grouped") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "member") (PVar "rest"))) (EBlock (DoLet false false (PVar "m") (EFieldAccess (EVar "member") "smName")) (DoLet false false (PVar "env") (EApp (EApp (EVar "envAtIfSome") (EApp (EApp (EVar "membersSpanLoc") (EVar "grouped")) (EListLit (EVar "m")))) (EVar "outer"))) (DoLet false false (PVar "v") (EFieldAccess (EVar "member") "smMono")) (DoExpr (EApp (EApp (EVar "openScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EVar "member") "smScope"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "currentFn")) (EVar "m"))) (DoLet false false (PVar "peel") (EApp (EApp (EApp (EApp (EVar "memberPeelSource") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "sigs")) (EVar "m")) (EVar "v"))) (DoLet false false (PVar "effs") (EApp (EApp (EApp (EApp (EVar "inferMemberClauses") (EApp (EApp (EVar "forcedEnv") (EVar "member")) (EVar "env"))) (EVar "peel")) (EFieldAccess (EVar "member") "smOwned")) (EApp (EApp (EVar "clausesOf") (EVar "m")) (EVar "grouped")))) (DoExpr (EIf (EFieldAccess (EFieldAccess (EVar "member") "smSigned") "value") (EApp (EApp (EApp (EApp (EVar "unifyInto") (EApp (EApp (EVar "dynAtIfSome") (EApp (EVar "joinLocs") (EApp (EApp (EApp (EVar "clauseSpans") (EVar "valueSpanLoc")) (EVar "grouped")) (EListLit (EVar "m"))))) (EApp (EVar "dynJudging") (EFieldAccess (EVar "env") "teDyn")))) (EVar "True")) (EFieldAccess (EVar "member") "smMono")) (EFieldAccess (EFieldAccess (EVar "member") "smOwned") "bsValue")) (ELit LUnit))) (DoExpr (EMatch (EFieldAccess (EFieldAccess (EVar "member") "smForceBound") "value") (arm (PCon "Some" (PVar "bound")) () (EBlock (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "cl")) (EApp (EApp (EApp (EVar "recordForcedBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EVar "snd") (EVar "cl"))) (EVar "bound")))) (ELit LUnit)) (EApp (EApp (EVar "clausesOf") (EVar "m")) (EVar "grouped")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "rowInto") (EApp (EVar "dynJudging") (EFieldAccess (EVar "env") "teDyn"))) (EVar "True")) (EApp (EVar "effrowNorm") (EVar "bound"))) (EApp (EVar "effrowNorm") (EApp (EApp (EVar "optionOr") (EVar "pureRow")) (EFieldAccess (EVar "member") "smForce"))))))) (arm (PCon "None") () (EMatch (EFieldAccess (EVar "member") "smForce") (arm (PCon "Some" (PVar "force")) () (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "cl")) (EApp (EApp (EApp (EVar "recordForcedFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EVar "snd") (EVar "cl"))) (EVar "force")))) (ELit LUnit)) (EApp (EApp (EVar "clausesOf") (EVar "m")) (EVar "grouped")))) (arm (PCon "None") () (ELit LUnit)))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "currentFn")) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "closeScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EMatch (EFieldAccess (EVar "member") "smForce") (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "checkEffectEscape") (EFieldAccess (EVar "env") "teDyn")) (EFieldAccess (EFieldAccess (EVar "member") "smOwned") "bsArity")) (EVar "m")) (EVar "effs")) (EFieldAccess (EFieldAccess (EVar "member") "smOwned") "bsBody"))) (arm (PCon "Some" PWild) () (ELit LUnit)))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "membersSpanLoc" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "membersSpanLoc" ((PVar "grouped") (PVar "names")) (EApp (EVar "joinLocs") (EApp (EApp (EApp (EVar "clauseSpans") (EVar "exprSpanLoc")) (EVar "grouped")) (EVar "names"))))
(DTypeSig false "clauseSpans" (TyFun (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Loc"))))))
(DFunDef false "clauseSpans" ((PVar "span") (PVar "grouped") (PVar "names")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "cl")) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "l")) (EListLit (EVar "l")))) (EApp (EVar "span") (EApp (EVar "snd") (EVar "cl")))))) (EApp (EApp (EVar "clausesOf") (EVar "m")) (EVar "grouped"))))) (EVar "names")))
(DTypeSig false "memberPeelSource" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Mono")))))))
(DFunDef false "memberPeelSource" ((PVar "mctx") (PVar "_sigs") (PVar "m") (PVar "v")) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "v"))) (EApp (EApp (EVar "omLookup") (EVar "m")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigNameSetRef") "value"))))
(DTypeSig true "checkModuleFull" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyCon "ModuleBindings") (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ModuleCtx"))))))
(DFunDef false "checkModuleFull" ((PVar "prev") (PVar "seedVars") (PVar "prog")) (EApp (EApp (EApp (EApp (EApp (EVar "elabModuleStamp") (EVar "prev")) (EVar "preludeModuleId")) (EVar "seedVars")) (EListLit)) (EVar "prog")))
(DTypeSig false "checkModuleFullImpl" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "CheckRunSeed") (TyFun (TyCon "String") (TyFun (TyCon "ModuleSeed") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyFun (TyCon "ModuleBindings") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "Option") (TyCon "InitStep"))))) (TyTuple (TyCon "ModuleBindings") (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ModuleCtx"))))))))))
(DFunDef false "checkModuleFullImpl" ((PVar "gctx") (PVar "runSeed") (PVar "mid") (PVar "seedVars") (PVar "priorIfaces") (PVar "prog") (PVar "initOf")) (EBlock (DoLet false false (PTuple (PVar "schemes") (PVar "marked") (PVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkBodyImpl") (EVar "gctx")) (EVar "runSeed")) (EVar "seedVars")) (EVar "mid")) (EApp (EVar "Some") (EVar "priorIfaces"))) (EVar "prog"))) (DoExpr (EApp (EApp (EApp (EVar "enqueueStampCtx") (EVar "mctx")) (EVar "mid")) (EApp (EApp (EApp (EVar "initOf") (EVar "schemes")) (EVar "marked")) (EVar "mctx")))) (DoExpr (ETuple (EVar "schemes") (EVar "marked") (EVar "mctx")))))
(DTypeSig false "appendUniverseAccums" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "appendUniverseAccums" ((PVar "gctx") (PVar "prog")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "universeMethodDispatchIdxByIdRef")) (EBinOp "++" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "universeMethodDispatchIdxByIdRef") "value") (EApp (EVar "argDispatchIndicesById") (EVar "prog"))))) (DoExpr (ELit LUnit))))
(DTypeSig false "appendDataUniverse" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit")))))
(DFunDef false "appendDataUniverse" ((PVar "mctx") (PVar "mid") (PVar "prog0")) (EBlock (DoLet false false (PVar "pubDecls") (EApp (EVar "publicDataDecls") (EVar "prog0"))) (DoExpr (EApp (EApp (EVar "loadDataUniverse") (EVar "mctx")) (EVar "mid"))) (DoLet false false (PVar "env2") (EApp (EApp (EApp (EVar "registerAllDataScoped") (EApp (EApp (EVar "withCtors") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "universeCtorPop") "value"))) (EApp (EVar "publicDataScopeDecls") (EVar "prog0"))) (EVar "prog0"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "universeCtorPop")) (EApp (EApp (EApp (EVar "insertCtorPop") (EVar "env2")) (EVar "pubDecls")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "universeCtorPop") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "universeRecordPop")) (EApp (EApp (EApp (EVar "insertRecordPop") (EVar "mctx")) (EVar "pubDecls")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "universeRecordPop") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "ownPopsRef")) (ETuple (EApp (EApp (EApp (EVar "insertCtorPop") (EVar "env2")) (EVar "pubDecls")) (EVar "spEmpty")) (EApp (EApp (EApp (EVar "insertRecordPop") (EVar "mctx")) (EVar "pubDecls")) (EVar "spEmpty")))))))
(DTypeSig false "publicDataScopeDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "publicDataScopeDecls" ((PVar "prog0")) (EApp (EApp (EVar "filterList") (ELam ((PVar "d")) (EBinOp "||" (EApp (EVar "publicDataDecl") (EVar "d")) (EApp (EVar "isAliasDecl") (EVar "d"))))) (EVar "prog0")))
(DTypeSig false "importedMethodBindingNames" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "importedMethodBindingNames" ((PVar "gctx") (PVar "mid") (PVar "prog") (PVar "aliases")) (EBinOp "++" (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EApp (EApp (EApp (EVar "nameableIfaceRows") (EVar "gctx")) (EVar "mid")) (EVar "prog"))) (EApp (EVar "importedMemberBindingNames") (EVar "prog"))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "aliases"))))
(DTypeSig false "importedSchemeOblEntries" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "QualTable") (TyApp (TyCon "List") (TyCon "VecObl"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "importedSchemeOblEntries" ((PVar "prog") (PVar "qual")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "n") (PVar "context"))) (EMatch (EVar "context") (arm (PCon "Some" (PVar "obs")) () (EListLit (ETuple (EVar "n") (EVar "obs")))) (arm (PCon "None") () (EListLit))))) (EApp (EApp (EApp (EApp (EVar "explicitOverWild") (EVar "fst")) (ELam (PWild) (EVar "True"))) (EApp (EVar "importedContextRows") (EVar "qual"))) (EVar "prog"))))
(DTypeSig false "importedContextRows" (TyFun (TyApp (TyCon "QualTable") (TyApp (TyCon "List") (TyCon "VecObl"))) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "VecObl"))))))))
(DFunDef false "importedContextRows" ((PVar "qual") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "importedContextRows") (EVar "qual")) (EVar "d")))
(DFunDef false "importedContextRows" ((PVar "qual") (PCon "DUse" PWild (PVar "path") PWild)) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "snd") (EVar "b")) (EVar "None")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "importedBindings") (EVar "path")))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PVar "obs"))) (ETuple (EVar "n") (EApp (EVar "Some") (EVar "obs"))))) (EApp (EApp (EApp (EVar "schemeOblEntriesFor") (EApp (EVar "useModId") (EVar "path"))) (EVar "path")) (EVar "qual")))))
(DFunDef false "importedContextRows" (PWild PWild) (EListLit))
(DTypeSig true "publishOwn" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ModuleBindings") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))))))
(DFunDef false "publishOwn" ((PVar "mctx") (PVar "bindings")) (EApp (EApp (EApp (EVar "publishBindings") (EApp (EVar "ownContext") (EVar "mctx"))) (EFieldAccess (EVar "bindings") "mbMethodContexts")) (EFieldAccess (EVar "bindings") "mbSchemes")))
(DTypeSig true "publishCore" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))) (TyFun (TyCon "ModuleBindings") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))))))
(DFunDef false "publishCore" ((PVar "contexts") (PVar "bindings")) (EApp (EApp (EApp (EVar "publishBindings") (ELam ((PVar "name")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "contexts"))))) (EFieldAccess (EVar "bindings") "mbMethodContexts")) (EFieldAccess (EVar "bindings") "mbSchemes")))
(DTypeSig true "publishedCore" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))) (TyFun (TyCon "ModuleBindings") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))))))
(DFunDef false "publishedCore" ((PCon "Some" (PVar "rows")) PWild PWild) (EVar "rows"))
(DFunDef false "publishedCore" ((PCon "None") (PVar "contexts") (PVar "bindings")) (EApp (EVar "freezeRows") (EApp (EApp (EVar "publishCore") (EVar "contexts")) (EVar "bindings"))))
(DTypeSig false "ownContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "VecObl")))))
(DFunDef false "ownContext" ((PVar "mctx") (PVar "n")) (EBlock (DoLet false false (PVar "id") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeDefIdsRef") "value")))) (DoExpr (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "lookupSchemeObls") (EVar "n")) (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeObligationsRef") "value"))))))
(DTypeSig true "captureEntryTables" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "EntryTables")))))
(DFunDef false "captureEntryTables" ((PVar "mctx") (PVar "coreContexts") (PVar "modules")) (EMatch (EApp (EVar "last") (EVar "modules")) (arm (PCon "None") () (EVar "noEntryTables")) (arm (PCon "Some" (PTuple (PVar "mid") PWild)) () (ERecordCreate "EntryTables" ((fa "etModule" (EVar "mid")) (fa "etLocals" (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PVar "p") (PVar "loc"))) (ETuple (EVar "n") (EApp (EApp (EVar "freezePub") (EFieldAccess (EVar "p") "psScheme")) (EFieldAccess (EVar "p") "psContext")) (EVar "loc")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "localSchemesOut") "value"))) (fa "etSeed" (EApp (EVar "freezeRows") (EApp (EApp (EApp (EVar "seedRows") (EVar "mctx")) (EVar "mid")) (EVar "coreContexts")))) (fa "etImported" (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "seedOut") "value") "msImportedNames")) (fa "etTypeScope" (EApp (EApp (EVar "typeScopeIn") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "mid"))) (fa "etNames" (EApp (EApp (EVar "scopeNamesOf") (EVar "mctx")) (EVar "mid"))) (fa "etRejected" (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRejected")))))))))
(DTypeSig false "scopeNamesOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Unit") (TyCon "ScopeNames")))))
(DFunDef false "scopeNamesOf" ((PVar "mctx") (PVar "mid")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "markSetsRef") "value") (arm (PCon "None") () (EFieldAccess (EVar "noEntryTables") "etNames")) (arm (PCon "Some" (PVar "marks")) () (EBlock (DoLet false false (PVar "ctors") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "ctorsOut") "value")) (DoLet false false (PVar "meaning") (EApp (EFieldAccess (EVar "marks") "msNamespace") (EVar "mid"))) (DoLet false false (PVar "spellings") (EApp (EFieldAccess (EVar "marks") "msSpellings") (EVar "mid"))) (DoLet false true (PVar "named") (ELam ((PVar "ns")) (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "isSome") (EApp (EApp (EVar "meaning") (EVar "ns")) (EVar "n"))))) (EApp (EVar "spellings") (EVar "ns"))))) (DoLet false true (PVar "schemeOf") (ELam ((PVar "n")) (EMatch (EApp (EApp (EVar "meaning") (EVar "NsCtor")) (EVar "n")) (arm (PCon "Some" (PCon "Global" (PAs "i" (PCon "Ident" (PCon "NsCtor") PWild (PVar "declared"))))) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (ETuple (EVar "n") (EApp (EApp (EVar "freezePub") (EVar "s")) (EListLit))))) (EApp (EApp (EApp (EVar "spLookup") (EApp (EVar "Some") (EVar "i"))) (EVar "declared")) (EVar "ctors")))) (arm PWild () (EVar "None"))))) (DoExpr (ELam ((PLit LUnit)) (ERecordCreate "ScopeNames" ((fa "snCtors" (EApp (EApp (EMethodRef "filterMap") (EVar "schemeOf")) (EApp (EVar "spellings") (EVar "NsCtor")))) (fa "snTypes" (EApp (EVar "named") (EVar "NsType"))) (fa "snIfaces" (EApp (EVar "named") (EVar "NsIface"))) (fa "snLabels" (EApp (EVar "named") (EVar "NsEffect")))))))))))
(DTypeSig false "seedRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))))))
(DFunDef false "seedRows" ((PVar "mctx") (PVar "mid") (PVar "coreContexts")) (EBlock (DoLet false false (PVar "seed") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "seedOut") "value")) (DoLet false false (PVar "suppliers") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EFieldAccess (EVar "seed") "msSuppliers"))) (DoLet false false (PVar "aliasKey") (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "markSetsRef") "value") (arm (PCon "Some" (PVar "marks")) () (EApp (EFieldAccess (EVar "marks") "msAliasKey") (EVar "mid"))) (arm (PCon "None") () (ELam (PWild) (EVar "AliasKeyUnknown"))))) (DoLet false true (PVar "contested") (ELam ((PVar "n")) (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "suppliers")) (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LString ""))))) (EMatch (EApp (EVar "aliasKey") (EVar "n")) (arm (PCon "AliasKeyAmbiguous" PWild PWild) () (EVar "True")) (arm PWild () (EVar "False")))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PVar "scheme"))) (ETuple (EVar "n") (ERecordCreate "PubScheme" ((fa "psScheme" (EVar "scheme")) (fa "psContext" (EApp (EApp (EApp (EApp (EVar "seedContext") (EVar "mctx")) (EVar "seed")) (EVar "coreContexts")) (EVar "n")))))))) (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "n") PWild)) (EApp (EVar "not") (EApp (EVar "contested") (EVar "n"))))) (EApp (EVar "reverseL") (EApp (EApp (EVar "dedupBy") (EVar "fst")) (EApp (EVar "reverseL") (EFieldAccess (EVar "seed") "msSchemes")))))))))
(DTypeSig false "seedContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ModuleSeed") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "seedContext" ((PVar "mctx") (PVar "seed") (PVar "coreContexts") (PVar "n")) (EMatch (EApp (EApp (EVar "qualConstraintKey") (EVar "mctx")) (EVar "n")) (arm (PCon "Some" (PTuple (PVar "definer") (PVar "origin"))) ((GBool (EBinOp "==" (EVar "definer") (EVar "preludeModuleId")))) (EApp (EApp (EVar "contextIn") (EVar "coreContexts")) (EVar "origin"))) (arm PWild () (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "seed") "msImportedNames")) (EApp (EApp (EVar "contextIn") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "importedSchemeOblsRef") "value")) (EVar "n")) (EApp (EApp (EVar "contextIn") (EVar "coreContexts")) (EVar "n"))))))
(DTypeSig false "contextIn" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "VecObl")))))
(DFunDef false "contextIn" ((PVar "contexts") (PVar "n")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "contexts"))))
(DTypeSig false "reportAmbiguousImports" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "reportAmbiguousImports" ((PVar "mctx") (PVar "prog0")) (EApp (EApp (EApp (EVar "reportAmbiguousImportsIn") (EVar "mctx")) (EApp (EVar "moduleRefNameSet") (EVar "prog0"))) (EVar "prog0")))
(DTypeSig false "moduleRefNameSet" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "moduleRefNameSet" ((PVar "decls")) (EApp (EApp (EVar "namesToSet") (EApp (EApp (EDictApp "flatMap") (EVar "declRefNames")) (EVar "decls"))) (EVar "omEmpty")))
(DTypeSig false "importedCtorTypeDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyFun (TyCon "DeclEnvs") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "importedCtorTypeDecls" ((PVar "unitDecls") (PVar "cur") (PVar "envs")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "importOverlayDecls") (EVar "cur")) (EVar "envs"))) (EVar "unitDecls")))
(DTypeSig false "importOverlayDecls" (TyFun (TyCon "Int") (TyFun (TyCon "DeclEnvs") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "importOverlayDecls" ((PVar "cur") (PVar "envs") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PCon "DUse" PWild (PAs "p" (PCon "UseGroup" PWild (PVar "ms"))) PWild)) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "memberOverlayDecl") (EVar "cur")) (EFieldAccess (EVar "envs") "deOverlayIdx")) (EApp (EVar "useModId") (EVar "p")))) (EVar "ms"))) (clause ((PCon "DUse" PWild (PAs "p" (PCon "UseWild" PWild)) PWild)) (EApp (EApp (EApp (EVar "wildOverlayDecls") (EVar "cur")) (EFieldAccess (EVar "envs") "deModules")) (EApp (EVar "useModId") (EVar "p")))) (clause ((PCon "DUse" PWild (PAs "p" (PCon "UseAlias" PWild PWild)) PWild)) (EApp (EApp (EVar "filterList") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EVar "publicDataDecl") (EVar "d"))))) (EApp (EApp (EApp (EVar "wildOverlayDecls") (EVar "cur")) (EFieldAccess (EVar "envs") "deModules")) (EApp (EVar "useModId") (EVar "p"))))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "wildOverlayDecls" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "wildOverlayDecls" ((PVar "cur") (PVar "xs0") (PVar "mid")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "m") (PVar "rest"))) (EIf (EBinOp "==" (EFieldAccess (EVar "m") "demId") (EVar "mid")) (EApp (EApp (EVar "declEnvRowVisible") (EVar "cur")) (EVar "m")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "memberOverlayDecl" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "OverlayHit"))) (TyFun (TyCon "String") (TyFun (TyCon "UseMember") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "memberOverlayDecl" ((PVar "cur") (PVar "idx") (PVar "mid") (PCon "UseMember" (PVar "n") (PVar "ctors") PWild PWild)) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "findOverlayDecl") (EVar "mid")) (EVar "n")) (EVar "ctors")) (EVar "cur")) (EVar "idx")) (arm (PCon "Some" (PVar "d")) () (EListLit (EVar "d"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "findOverlayDecl" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "OverlayHit"))) (TyApp (TyCon "Option") (TyCon "Decl"))))))))
(DFunDef false "findOverlayDecl" ((PVar "mid") (PVar "n") (PVar "ctors") (PVar "cur") (PVar "idx")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "overlayHits") (EVar "mid")) (EVar "n")) (EVar "ctors")) (EVar "cur")) (ETuple (EVar "None") (EVar "None") (EVar "None"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "idx")))) (arm (PTuple (PVar "ownedType") (PVar "ownedCtor") (PVar "bareType")) () (EIf (EVar "ctors") (EApp (EApp (EVar "orElseOpt") (EApp (EApp (EVar "orElseOpt") (EVar "ownedType")) (EVar "ownedCtor"))) (EVar "bareType")) (EVar "ownedCtor")))))
(DTypeSig false "overlayHits" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyFun (TyTuple (TyApp (TyCon "Option") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Decl"))) (TyFun (TyApp (TyCon "List") (TyCon "OverlayHit")) (TyTuple (TyApp (TyCon "Option") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Decl"))))))))))
(DFunDef false "overlayHits" ((PVar "mid") (PVar "n") (PVar "ctors") (PVar "cur") (PVar "acc0") (PVar "hits0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PList)) (EVar "acc")) (clause ((PVar "acc") (PCons (PVar "h") (PVar "rest"))) (EBlock (DoLet false false (PVar "acc2") (EIf (EApp (EApp (EVar "overlayHitVisible") (EVar "cur")) (EVar "h")) (EApp (EApp (EApp (EApp (EVar "overlayScanOne") (EVar "mid")) (EVar "n")) (EVar "acc")) (EFieldAccess (EVar "h") "ohDecl")) (EVar "acc"))) (DoExpr (EIf (EApp (EApp (EVar "overlayDecided") (EVar "ctors")) (EVar "acc2")) (EVar "acc2") (EApp (EApp (EVar "go") (EVar "acc2")) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "hits0"))))
(DTypeSig false "overlayHitVisible" (TyFun (TyCon "Int") (TyFun (TyCon "OverlayHit") (TyCon "Bool"))))
(DFunDef false "overlayHitVisible" ((PVar "cur") (PVar "h")) (EBlock (DoLet false false (PVar "m") (EFieldAccess (EVar "h") "ohRow")) (DoExpr (EBinOp "||" (EBinOp "||" (EApp (EApp (EApp (EVar "declEnvVisibleTo") (EVar "cur")) (EFieldAccess (EVar "m") "demOrd")) (EVar "False")) (EApp (EApp (EVar "declEnvSiblingSees") (EVar "cur")) (EVar "m"))) (EBinOp "&&" (EApp (EApp (EApp (EVar "declEnvVisibleTo") (EVar "cur")) (EFieldAccess (EVar "m") "demOrd")) (EVar "True")) (EFieldAccess (EVar "h") "ohPublic"))))))
(DTypeSig false "overlayDecided" (TyFun (TyCon "Bool") (TyFun (TyTuple (TyApp (TyCon "Option") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Decl"))) (TyCon "Bool"))))
(DFunDef false "overlayDecided" ((PVar "ctors") (PTuple (PVar "ownedType") (PVar "ownedCtor") PWild)) (EIf (EVar "ctors") (EApp (EVar "isSome") (EVar "ownedType")) (EApp (EVar "isSome") (EVar "ownedCtor"))))
(DTypeSig false "overlayScanOne" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyTuple (TyApp (TyCon "Option") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Decl"))) (TyFun (TyCon "Decl") (TyTuple (TyApp (TyCon "Option") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Decl"))))))))
(DFunDef false "overlayScanOne" ((PVar "mid") (PVar "n") (PVar "acc") (PVar "decl0")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PAs "d" (PRec "DData" ((rf "dataName" (PVar "tn")) (rf "dataOrigin" (PVar "o"))) false))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "overlayNote") (EVar "mid")) (EVar "n")) (EVar "tn")) (EVar "o")) (EVar "d")) (EVar "acc"))) (clause ((PAs "d" (PRec "DNewtype" ((rf "newtypeName" (PVar "tn")) (rf "newtypeOrigin" (PVar "o"))) false))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "overlayNote") (EVar "mid")) (EVar "n")) (EVar "tn")) (EVar "o")) (EVar "d")) (EVar "acc"))) (clause (PWild) (EVar "acc")))) (EApp (EVar "go") (EVar "decl0"))))
(DTypeSig false "overlayNote" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "Decl") (TyFun (TyTuple (TyApp (TyCon "Option") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Decl"))) (TyTuple (TyApp (TyCon "Option") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Decl"))))))))))
(DFunDef false "overlayNote" ((PVar "mid") (PVar "n") (PVar "tn") (PVar "o") (PVar "d") (PVar "acc")) (EMatch (EVar "acc") (arm (PTuple (PVar "ownedType") (PVar "ownedCtor") (PVar "bareType")) () (EBlock (DoLet false false (PVar "hitType") (EBinOp "==" (EVar "tn") (EVar "n"))) (DoLet false false (PVar "hitCtor") (EApp (EApp (EVar "declCtorNamed") (EVar "n")) (EVar "d"))) (DoExpr (EIf (EBinOp "||" (EVar "hitType") (EVar "hitCtor")) (EBlock (DoLet false false (PVar "owned") (EApp (EApp (EApp (EVar "declOwnedBy") (EVar "mid")) (EVar "tn")) (EVar "o"))) (DoExpr (ETuple (EIf (EBinOp "&&" (EVar "hitType") (EVar "owned")) (EApp (EApp (EVar "orElseOpt") (EVar "ownedType")) (EApp (EVar "Some") (EVar "d"))) (EVar "ownedType")) (EIf (EBinOp "&&" (EVar "hitCtor") (EVar "owned")) (EApp (EApp (EVar "orElseOpt") (EVar "ownedCtor")) (EApp (EVar "Some") (EVar "d"))) (EVar "ownedCtor")) (EIf (EVar "hitType") (EApp (EApp (EVar "orElseOpt") (EVar "bareType")) (EApp (EVar "Some") (EVar "d"))) (EVar "bareType"))))) (EVar "acc")))))))
(DTypeSig false "declOwnedBy" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "Bool")))))
(DFunDef false "declOwnedBy" ((PVar "mid") (PVar "tyName") (PVar "o")) (EMatch (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsType")) (EApp (EVar "OriginModule") (EVar "mid"))) (EVar "tyName")) (arm (PCon "Some" (PVar "want")) () (EBinOp "==" (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsType")) (EVar "o")) (EVar "tyName")) (EApp (EVar "Some") (EVar "want")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "importDefinersOf" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "importDefinersOf" ((PVar "gctx") (PVar "mid") (PVar "prog0")) (EBlock (DoLet false false (PVar "prog") (EApp (EVar "writtenImportsOf") (EVar "prog0"))) (DoLet false false (PVar "defs") (EApp (EApp (EVar "importerDefiners") (EVar "gctx")) (EVar "mid"))) (DoLet false false (PVar "named") (EApp (EApp (EApp (EVar "useAdmittedRows") (EVar "defs")) (EVar "False")) (EVar "prog"))) (DoLet false false (PVar "taken") (EApp (EApp (EVar "namesToSet") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "named")) (EApp (EVar "declTopFnNames") (EVar "prog")))) (EVar "omEmpty"))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "named") (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "e"))) (EVar "taken"))))) (EApp (EApp (EApp (EVar "useAdmittedRows") (EVar "defs")) (EVar "True")) (EVar "prog")))) (EApp (EApp (EVar "preludeDefinerRows") (EVar "gctx")) (EVar "mid"))))))
(DTypeSig false "preludeDefinerRows" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "preludeDefinerRows" ((PVar "gctx") (PVar "mid")) (EMatch (EFieldAccess (EFieldAccess (EVar "gctx") "markSetsRef") "value") (arm (PCon "Some" (PVar "ms")) ((GBool (EBinOp "/=" (EVar "mid") (EVar "preludeModuleId")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (ETuple (EVar "preludeModuleId") (EVar "n"))))) (EApp (EApp (EVar "preludeDictNamesIn") (EVar "ms")) (EVar "mid")))) (arm PWild () (EListLit))))
(DTypeSig false "useAdmittedRows" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "useAdmittedRows" ((PVar "defs") (PVar "wild") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EBinOp "++" (EApp (EVar "go") (EListLit (EVar "d"))) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EApp (EVar "useDefinerRows") (EVar "defs")) (EVar "wild")) (EVar "path")) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "useDefinerRows" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyCon "Bool") (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "useDefinerRows" ((PVar "defs") (PVar "wild") (PVar "path")) (EBlock (DoLet false false (PVar "depId") (EApp (EVar "useModId") (EVar "path"))) (DoExpr (EMatch (EApp (EVar "importedBindings") (EVar "path")) (arm (PCon "None") () (EIf (EVar "wild") (EApp (EVar "defs") (EVar "depId")) (EListLit))) (arm (PCon "Some" (PVar "bindings")) () (EIf (EVar "wild") (EListLit) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "memberDefinerRow") (EVar "depId")) (EApp (EVar "defs") (EVar "depId")))) (EVar "bindings"))))))))
(DTypeSig false "memberDefinerRow" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "memberDefinerRow" ((PVar "depId") (PVar "pubs") (PTuple (PVar "origin") (PVar "local"))) (EMatch (EApp (EApp (EVar "resolveMemberRows") (ETuple (EVar "origin") (EVar "local"))) (EVar "pubs")) (arm (PList) () (EListLit (ETuple (EVar "local") (ETuple (EVar "depId") (EVar "origin"))))) (arm (PVar "rows") () (EVar "rows"))))
(DTypeSig false "originRowsOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "originRowsOf" ((PVar "rows")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (ETuple (EApp (EVar "fst") (EVar "e")) (EApp (EVar "snd") (EApp (EVar "snd") (EVar "e")))))) (EVar "rows")))
(DTypeSig false "definerRowsOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "definerRowsOf" ((PVar "rows")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (ETuple (EApp (EVar "fst") (EVar "e")) (EApp (EVar "fst") (EApp (EVar "snd") (EVar "e")))))) (EVar "rows")))
(DTypeSig true "checkModuleFullDiags" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "ModuleSeed") (TyFun (TyCon "OracleAcc") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyCon "ModuleBindings") (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag")) (TyCon "ModuleCtx")))))))))
(DFunDef false "checkModuleFullDiags" ((PVar "gctx") (PVar "mid") (PVar "seedVars") (PVar "oracleAcc") (PVar "priorIfaces") (PVar "prog")) (EBlock (DoLet false false (PVar "declEnvsHere") (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value")) (DoLet false false (PVar "runSeed") (EBinOp "|>" (EApp (EApp (EVar "seedCheckRunOver") (EVar "oracleAcc")) (EBinOp "++" (EVar "prog") (EApp (EApp (EApp (EVar "importedCtorTypeDecls") (EVar "prog")) (EApp (EApp (EVar "declEnvsOrdOf") (EVar "mid")) (EVar "declEnvsHere"))) (EVar "declEnvsHere")))) (EApp (EApp (EApp (EVar "spelledFor") (EVar "gctx")) (EVar "mid")) (EApp (EVar "moduleAliases") (EVar "prog"))))) (DoLet false false (PTuple (PVar "schemes") (PVar "marked") (PVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkModuleFullImpl") (EVar "gctx")) (EVar "runSeed")) (EVar "mid")) (EVar "seedVars")) (EVar "priorIfaces")) (EVar "prog")) (ELam ((PVar "b") (PVar "m") (PVar "c")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "initStepOf") (EVar "CheckRules")) (EVar "mid")) (EVar "seedVars")) (EVar "b")) (EVar "m")) (EVar "c")) (EVar "declEnvsHere")))))) (DoLet false false (PVar "ceHere") (EFieldAccess (EVar "declEnvsHere") "deIfaces")) (DoLet false false (PVar "ordHere") (EApp (EApp (EVar "declEnvsOrdOf") (EVar "mid")) (EVar "declEnvsHere"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runFinalChecks") (EVar "mctx")) (EVar "mid")) (EVar "prog")) (EVar "ceHere")) (EVar "ceHere")) (EFieldAccess (EVar "declEnvsHere") "deImpls")) (EApp (EApp (EApp (EVar "ieScopedFor") (EVar "mid")) (EVar "declEnvsHere")) (EFieldAccess (EVar "declEnvsHere") "deImpls"))) (EVar "ordHere"))) (DoExpr (EMatch (EApp (EApp (EVar "mainUseSite") (EApp (EApp (EApp (EVar "mainSpellingsOf") (EVar "mctx")) (EVar "declEnvsHere")) (EVar "marked"))) (EVar "marked")) (arm (PCon "Some" (PTuple (PVar "loc") (PVar "spelling") (PVar "user"))) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TMainUsed")) (EVar "loc")) (EApp (EApp (EVar "mainUsedMsg") (EVar "spelling")) (EVar "user")))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (ETuple (EVar "schemes") (EVar "marked") (EApp (EApp (EVar "lambdaParamHelps") (EVar "marked")) (EApp (EApp (EApp (EApp (EVar "reportsByCause") (EApp (EApp (EVar "importedInt") (EVar "mctx")) (EVar "seedVars"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "performingLocals") "value")) (EVar "marked")) (EApp (EVar "reverseL") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "typeErrors") "items") "value")))) (EApp (EVar "reverseL") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchWarnings") "value")) (EVar "mctx")))))
(DTypeSig false "mainSpellingsOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DeclEnvs") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "MainSpelling"))))))
(DFunDef false "mainSpellingsOf" ((PVar "mctx") (PVar "envs") (PVar "marked")) (EBlock (DoLet false false (PVar "origins") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentImportOriginsRef") "value")) (DoLet false false (PVar "own") (EIf (EApp (EVar "definesTopMain") (EVar "marked")) (EListLit (ERecordCreate "MainSpelling" ((fa "msName" (ELit (LString "main"))) (fa "msOwner" (EVar "None"))))) (EListLit))) (DoLet false false (PVar "imported") (EApp (EApp (EApp (EVar "IdMap.foldWithKey") (ELam ((PVar "acc") (PVar "local") (PVar "definer")) (EIf (EBinOp "==" (EApp (EApp (EVar "optionOr") (EVar "local")) (EApp (EApp (EVar "omLookup") (EVar "local")) (EVar "origins"))) (ELit (LString "main"))) (EBinOp "::" (ERecordCreate "MainSpelling" ((fa "msName" (EVar "local")) (fa "msOwner" (EApp (EVar "Some") (EVar "definer"))))) (EVar "acc")) (EVar "acc")))) (EVar "own")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentImportDefinersRef") "value"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "row")) (EMatch (EVar "row") (arm (PTuple (PVar "alias") (PVar "source")) () (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "d")) (EMatch (EVar "d") (arm (PTuple (PVar "name") (PTuple (PVar "definer") (PLit (LString "main")))) () (EBinOp "::" (ERecordCreate "MainSpelling" ((fa "msName" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "alias"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (fa "msOwner" (EApp (EVar "Some") (EVar "definer"))))) (EVar "acc2"))) (arm PWild () (EVar "acc2"))))) (EVar "acc")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "source")) (EFieldAccess (EVar "envs") "deDefiners")))))))) (EVar "imported")) (EApp (EVar "aliasImports") (EVar "marked"))))))
(DTypeSig false "selfNameRows" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))
(DFunDef false "selfNameRows" ((PVar "prog") (PVar "old")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "selfDeclMask") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "e"))) (EVar "own")))) (EVar "old")))))
(DTypeSig false "attributeModuleEntries" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyVar "a")))))))
(DFunDef false "attributeModuleEntries" ((PVar "mid") (PVar "prog") (PVar "entries")) (EBlock (DoLet false false (PVar "progNames") (EApp (EApp (EVar "namesToSet") (EApp (EVar "declTopFnNames") (EVar "prog"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (ETuple (ETuple (EVar "mid") (EApp (EVar "fst") (EVar "e"))) (EApp (EVar "snd") (EVar "e"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "e"))) (EVar "progNames")))) (EVar "entries"))))))
(DTypeSig false "attributeModuleSchemeObls" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "QualTable") (TyApp (TyCon "List") (TyCon "VecObl"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "VecObl")))) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "VecObl")))))))))
(DFunDef false "attributeModuleSchemeObls" ((PVar "mid") (PVar "prog") (PVar "qual") (PVar "entries")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "attributeSchemeOblsGo") (EVar "mid")) (EApp (EApp (EVar "namesToSet") (EApp (EVar "exportedValueNames") (EVar "prog"))) (EVar "omEmpty"))) (EVar "omEmpty")) (EVar "entries")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (ETuple (ETuple (EVar "mid") (EApp (EVar "fst") (EVar "e"))) (EApp (EVar "snd") (EVar "e"))))) (EApp (EApp (EVar "reexportSchemeOblEntries") (EVar "prog")) (EVar "qual")))))
(DTypeSig false "reexportSchemeOblEntries" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "QualTable") (TyApp (TyCon "List") (TyCon "VecObl"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "reexportSchemeOblEntries" ((PVar "prog") (PVar "qual")) (EApp (EApp (EApp (EApp (EVar "carriedRows") (EVar "fst")) (EVar "namesWritten")) (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "schemeOblEntriesFor") (EApp (EVar "useModId") (EVar "path"))) (EVar "path")) (EVar "qual")))) (EApp (EVar "pubUsePaths") (EVar "prog"))))
(DTypeSig false "attributeSchemeOblsGo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "VecObl")))) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "VecObl")))))))))
(DFunDef false "attributeSchemeOblsGo" ((PVar "mid") (PVar "progNames") (PVar "seen0") (PVar "entries0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PVar "e") (PVar "rest"))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EApp (EVar "fst") (EVar "e")))) (EVar "progNames"))) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EApp (EVar "fst") (EVar "e")))) (EVar "seen")) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (ETuple (EVar "mid") (EApp (EVar "fst") (EApp (EVar "fst") (EVar "e")))) (EApp (EVar "snd") (EVar "e"))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "fst") (EApp (EVar "fst") (EVar "e")))) (ELit LUnit)) (EVar "seen"))) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (EVar "seen0")) (EVar "entries0"))))
(DTypeSig false "ownMethodSlotRows" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot"))))))))
(DFunDef false "ownMethodSlotRows" ((PVar "prog") (PVar "before") (PVar "rows")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "namesToSet") (EApp (EVar "ifaceMethodSlotKeys") (EVar "prog"))) (EVar "omEmpty"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "e"))) (EVar "own")))) (EApp (EApp (EVar "take") (EBinOp "-" (EApp (EVar "listLen") (EVar "rows")) (EApp (EVar "listLen") (EVar "before")))) (EVar "rows"))) (EVar "before")))))
(DTypeSig false "attributeMethodModulePredicateSlots" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")))) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "MethodPredicateSlot"))))))))
(DFunDef false "attributeMethodModulePredicateSlots" ((PVar "mid") (PVar "prog") (PVar "entries")) (EBlock (DoLet false false (PVar "progMethods") (EApp (EApp (EVar "namesToSet") (EApp (EVar "ifaceMethodSlotKeys") (EVar "prog"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (ETuple (ETuple (EVar "mid") (EApp (EVar "fst") (EVar "e"))) (EApp (EVar "snd") (EVar "e"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "e"))) (EVar "progMethods")))) (EVar "entries"))))))
(DTypeSig false "ifaceMethodSlotKeys" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ifaceMethodSlotKeys" ((PList)) (EListLit))
(DFunDef false "ifaceMethodSlotKeys" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EBinOp "++" (EApp (EVar "ifaceMethodSlotKeys") (EListLit (EVar "d"))) (EApp (EVar "ifaceMethodSlotKeys") (EVar "rest"))))
(DFunDef false "ifaceMethodSlotKeys" ((PCons (PRec "DInterface" ((rf "name" None) (rf "methods" None) (rf "ifaceOrigin" None)) true) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EApp (EVar "methodSlotKey") (ERecordCreate "IfaceRef" ((fa "irName" (EVar "name")) (fa "irOrigin" (EVar "ifaceOrigin")))))) (EApp (EVar "ifaceMethodNames") (EVar "methods"))) (EApp (EVar "ifaceMethodSlotKeys") (EVar "rest"))))
(DFunDef false "ifaceMethodSlotKeys" ((PCons PWild (PVar "rest"))) (EApp (EVar "ifaceMethodSlotKeys") (EVar "rest")))
(DTypeSig true "elabModuleStamp" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyCon "ModuleBindings") (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ModuleCtx"))))))))
(DFunDef false "elabModuleStamp" ((PVar "prev") (PVar "mid") (PVar "seedVars") (PVar "priorIfaces") (PVar "prog")) (EBlock (DoLet false false (PVar "seed") (EApp (EVar "plainModuleSeed") (EVar "seedVars"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkModuleFullImpl") (EFieldAccess (EVar "prev") "mcGraph")) (EApp (EVar "checkRunResidue") (EVar "prev"))) (EVar "mid")) (EVar "seed")) (EVar "priorIfaces")) (EVar "prog")) (EApp (EApp (EVar "preludeStepOf") (EVar "mid")) (EVar "seed"))))))
(DTypeSig false "preludeStepOf" (TyFun (TyCon "String") (TyFun (TyCon "ModuleSeed") (TyFun (TyCon "ModuleBindings") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "Option") (TyCon "InitStep"))))))))
(DFunDef false "preludeStepOf" ((PVar "mid") (PVar "seed") (PVar "bindings") (PVar "marked") (PVar "mctx")) (EIf (EBinOp "==" (EVar "mid") (EVar "preludeModuleId")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "initStepOf") (EVar "OrderOnly")) (EVar "mid")) (EVar "seed")) (EVar "bindings")) (EVar "marked")) (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value"))) (EVar "None")))
(DData Private "InitRules" () ((variant "CheckRules" (ConPos)) (variant "OrderOnly" (ConPos))) ())
(DTypeSig false "initStepOf" (TyFun (TyCon "InitRules") (TyFun (TyCon "String") (TyFun (TyCon "ModuleSeed") (TyFun (TyCon "ModuleBindings") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DeclEnvs") (TyCon "InitStep")))))))))
(DFunDef false "initStepOf" ((PVar "rules") (PVar "key") (PVar "seed") (PVar "bindings") (PVar "marked") (PVar "mctx") (PVar "envs")) (EBlock (DoLet false false (PVar "cross") (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun")) (DoLet false false (PVar "older") (EApp (EVar "listLen") (EFieldAccess (EFieldAccess (EVar "cross") "initOrdersRef") "value"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cross") "initOrdersRef")) (EBinOp "::" (ETuple (EVar "key") (EListLit)) (EFieldAccess (EFieldAccess (EVar "cross") "initOrdersRef") "value")))) (DoLet false false (PVar "inputs") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "initInputsAt") (EVar "key")) (EVar "seed")) (EVar "bindings")) (EVar "marked")) (EVar "mctx")) (EVar "envs")) (EVar "binopDispatchMethod")) (EVar "unopMethod")) (EApp (EApp (EApp (EVar "calleeOwnerOf") (EVar "mctx")) (EVar "key")) (EVar "marked")))) (DoLet false false (PVar "defs") (EApp (EVar "storedDefsOf") (EVar "inputs"))) (DoLet false false (PVar "declarers") (EFieldAccess (EVar "inputs") "iiMethodIfaces")) (DoLet false true (PVar "facts") (ELam ((PVar "table")) (EApp (EApp (EApp (EApp (EVar "storedFactsAt") (EVar "key")) (EVar "declarers")) (EVar "envs")) (EVar "table")))) (DoLet false true (PVar "store") (ELam ((PVar "solved")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cross") "storedReadsRef")) (EApp (EApp (EApp (EApp (EVar "storeRowsOf") (EVar "key")) (EVar "solved")) (EApp (EVar "facts") (EFieldAccess (EFieldAccess (EVar "cross") "storedReadsRef") "value"))) (EVar "defs"))))) (DoExpr (EIf (EApp (EVar "bindsValue") (EVar "marked")) (EBlock (DoLet false false (PVar "decide") (EApp (EApp (EApp (EApp (EApp (EVar "valueInitStep") (EVar "rules")) (EVar "key")) (EVar "older")) (EVar "inputs")) (EFieldAccess (EVar "mctx") "mcLoc"))) (DoExpr (ELam ((PVar "solved")) (EBlock (DoExpr (EApp (EVar "store") (EVar "solved"))) (DoExpr (EApp (EApp (EVar "decide") (EVar "solved")) (EApp (EVar "facts") (EFieldAccess (EFieldAccess (EVar "cross") "storedReadsRef") "value")))))))) (ELam ((PVar "solved")) (EBlock (DoExpr (EApp (EVar "store") (EVar "solved"))) (DoExpr (ETuple (EListLit) (EVar "identity")))))))))
(DTypeSig true "calleeOwnerOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "calleeOwnerOf" ((PVar "mctx") (PVar "mid") (PVar "marked")) (EBlock (DoLet false false (PVar "aliases") (EApp (EVar "aliasImports") (EVar "marked"))) (DoLet false false (PVar "core") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "coreSchemeObligationsRef") "value")) (DoLet false true (PVar "aliased") (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString "."))) (EVar "name"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "alias") (PVar "member")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupAssoc") (EVar "alias")) (EVar "aliases"))) (ELam ((PVar "source")) (EIf (EBinOp "==" (EVar "source") (EVar "preludeModuleId")) (EApp (EVar "Some") (ETuple (EVar "preludeModuleId") (EVar "member"))) (EApp (EApp (EVar "lookupAssoc") (EVar "member")) (EApp (EApp (EApp (EVar "importerDefiners") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "mid")) (EVar "source")))))))))))) (DoLet false true (PVar "prelude") (ELam ((PVar "name")) (EBlock (DoLet false false (PVar "bare") (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "$core."))) (EVar "name")))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "bare")) (EVar "core")) (EApp (EVar "Some") (ETuple (EVar "preludeModuleId") (EVar "bare"))) (EVar "None")))))) (DoLet false true (PVar "definition") (ELam ((PVar "name")) (EApp (EApp (EMethodRef "orElse") (EApp (EApp (EMethodRef "orElse") (EApp (EApp (EVar "qualConstraintKey") (EVar "mctx")) (EVar "name"))) (EApp (EVar "aliased") (EVar "name")))) (EApp (EVar "prelude") (EVar "name"))))) (DoExpr (ELam ((PVar "name")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "definer") (PVar "n"))) (EApp (EApp (EVar "valueOwner") (EVar "definer")) (EVar "n")))) (EApp (EVar "definition") (EVar "name")))))))
(DTypeSig false "valueInitStep" (TyFun (TyCon "InitRules") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "InitInputs") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyFun (TyCon "EvId") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Route")))) (TyFun (TyCon "StoredFacts") (TyTuple (TyApp (TyCon "List") (TyCon "TcDiag")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))))))))
(DFunDef false "valueInitStep" ((PVar "rules") (PVar "key") (PVar "older") (PVar "inputs") (PVar "at")) (EBlock (DoLet false false (PVar "graph") (EApp (EVar "initValueGraphOf") (EVar "inputs"))) (DoLet false false (PVar "purity") (ERecordUpdate (EVar "inputs") ((fa "iiDecls" (EListLit)) (fa "iiMethodIfaces" (EVar "omEmpty")) (fa "iiDispatchClosure" (EVar "omEmpty")) (fa "iiCalleeIfaces" (EVar "omEmpty")) (fa "iiImportedValues" (EVar "omEmpty")) (fa "iiConstrained" (EVar "omEmpty")) (fa "iiCalleeOwner" (ELam (PWild) (EVar "None"))) (fa "iiMethodOrigin" (EVar "identity"))))) (DoLet false true (PVar "decide") (ELam ((PVar "g")) (EBlock (DoLet false false (PTuple (PVar "violations") (PVar "order")) (EMatch (EVar "rules") (arm (PCon "CheckRules") () (EApp (EApp (EVar "initRulesAndOrder") (EVar "purity")) (EVar "g"))) (arm (PCon "OrderOnly") () (ETuple (EListLit) (EApp (EVar "initOrder") (EVar "g")))))) (DoExpr (ETuple (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "initViolationDiag") (EFieldAccess (EVar "purity") "iiSchemes")) (EVar "at"))) (EVar "violations")) (EApp (EApp (EVar "placeOrderRow") (EVar "older")) (ETuple (EVar "key") (EVar "order")))))))) (DoExpr (EMatch (EApp (EVar "narrowablePart") (EVar "graph")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "decided") (EApp (EVar "decide") (EVar "graph"))) (DoExpr (ELam (PWild PWild) (EVar "decided"))))) (arm (PCon "Some" (PVar "part")) () (ELam ((PVar "solved") (PVar "facts")) (EApp (EVar "decide") (EApp (EApp (EApp (EVar "narrowSolvedSites") (EVar "solved")) (EVar "facts")) (EVar "part")))))))))
(DTypeSig false "initViolationDiag" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Scheme")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "InitViolation") (TyCon "TcDiag")))))
(DFunDef false "initViolationDiag" (PWild (PVar "at") (PCon "ImpureValue" (PVar "name") (PVar "row") (PVar "loc"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "TToplevelEffect")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EVar "at"))) (EApp (EApp (EVar "topLevelEffectMsg") (EVar "name")) (EVar "row"))) (EVar "None")) (EVar "None")) (EVar "TcAlone")))
(DFunDef false "initViolationDiag" ((PVar "schemes") (PVar "at") (PCon "CyclicValue" (PVar "name") (PVar "path") (PVar "others") (PVar "loc"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "TCyclicValue")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EVar "at"))) (EApp (EApp (EApp (EVar "cyclicValueMsg") (EVar "name")) (EVar "path")) (EVar "others"))) (EApp (EVar "Some") (EApp (EApp (EVar "cyclicValueHelp") (EVar "name")) (EApp (EApp (EMethodRef "map") (EVar "schemeMono")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "schemes")))))) (EVar "None")) (EVar "TcAlone")))
(DTypeSig false "placeOrderRow" (TyFun (TyCon "Int") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "placeOrderRow" ((PVar "older") (PVar "row") (PVar "rows")) (EBlock (DoLet false false (PVar "newer") (EBinOp "-" (EBinOp "-" (EApp (EVar "listLen") (EVar "rows")) (EVar "older")) (ELit (LInt 1)))) (DoExpr (EIf (EBinOp "<" (EVar "newer") (ELit (LInt 0))) (EApp (EVar "panic") (ELit (LString "internal error: an initialisation order row with no slot"))) (EApp (EApp (EApp (EVar "updateAt") (EVar "newer")) (EVar "row")) (EVar "rows"))))))
(DTypeSig true "checkGraphFinish" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "List") (TyCon "DrainFinding"))))
(DFunDef false "checkGraphFinish" ((PVar "mctx")) (EBlock (DoLet false false (PVar "savedSticky") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsSticky") "value")) (DoLet false false (PVar "savedStickyDiags") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsStickyDiags") "value")) (DoLet false false (PTuple (PVar "holes") (PVar "arm")) (EApp (EVar "drainStampQueueArming") (EVar "mctx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsSticky")) (EVar "savedSticky"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsStickyDiags")) (EVar "savedStickyDiags"))) (DoExpr (EApp (EVar "arm") (ELit LUnit))) (DoExpr (EVar "holes"))))
(DTypeSig true "claimModuleSymbols" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool")))))
(DFunDef false "claimModuleSymbols" ((PVar "gctx") (PVar "mid") (PVar "prog")) (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EVar "foreignSymbolsOf") (EApp (EVar "aliasTable") (EListLit))) (EVar "mid")) (EVar "prog"))) (EApp (EVar "not") (EApp (EApp (EVar "ffiStampMode") (EVar "gctx")) (EVar "mid")))) (EVar "True") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "envs") (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value")) (DoLet false false (PVar "cur") (EApp (EApp (EVar "declEnvsOrdOf") (EVar "mid")) (EVar "envs"))) (DoLet false false (PVar "aliases") (EFieldAccess (EFieldAccess (EVar "envs") "deData") "deAliases")) (DoLet false false (PVar "seen") (EApp (EVar "aliasTable") (EBinOp "++" (EApp (EApp (EVar "aliasOwnAt") (EVar "cur")) (EVar "aliases")) (EApp (EApp (EVar "aliasUniverseAt") (EVar "cur")) (EVar "aliases"))))) (DoExpr (EApp (EApp (EVar "claimSymbols") (EVar "gctx")) (EApp (EApp (EApp (EVar "foreignSymbolsOf") (EVar "seen")) (EVar "mid")) (EVar "prog"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "groupRefFaults" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyCon "GlobalStanding"))) (TyFun (TyApp (TyCon "Option") (TyCon "ModuleMarking")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyApp (TyCon "List") (TyCon "RefFault")))))))
(DFunDef false "groupRefFaults" (PWild (PCon "None") PWild PWild) (EListLit))
(DFunDef false "groupRefFaults" ((PVar "declared") (PCon "Some" PWild) (PVar "members") (PVar "grouped")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EApp (EApp (EVar "memberRefFaults") (EVar "declared")) (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "grouped"))))) (EVar "members")))
(DTypeSig false "memberRefFaults" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyCon "GlobalStanding"))) (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "memberRefFaults" (PWild (PCon "None")) (EListLit))
(DFunDef false "memberRefFaults" ((PVar "declared") (PCon "Some" (PVar "clauses"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "ps") (PVar "body"))) (EBinOp "++" (EApp (EApp (EVar "clauseRefFaults") (EVar "ps")) (EVar "body")) (EApp (EApp (EVar "clauseGlobalFaults") (EVar "declared")) (EVar "body"))))) (EVar "clauses")))
(DTypeSig false "tailRefFaults" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyCon "GlobalStanding"))) (TyFun (TyApp (TyCon "Option") (TyCon "ModuleMarking")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "RefFault"))))))
(DFunDef false "tailRefFaults" (PWild (PCon "None") PWild) (EListLit))
(DFunDef false "tailRefFaults" ((PVar "declared") (PCon "Some" PWild) (PVar "decls")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "tailDeclFaults") (EVar "declared"))) (EVar "decls")))
(DTypeSig false "tailDeclFaults" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyCon "GlobalStanding"))) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "RefFault")))))
(DFunDef false "tailDeclFaults" (PWild (PCon "DFunDef" PWild PWild PWild PWild PWild PWild)) (EListLit))
(DFunDef false "tailDeclFaults" (PWild (PCon "DLetGroup" PWild PWild)) (EListLit))
(DFunDef false "tailDeclFaults" ((PVar "declared") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "tailDeclFaults") (EVar "declared")) (EVar "d")))
(DFunDef false "tailDeclFaults" ((PVar "declared") (PVar "d")) (EBinOp "++" (EBinOp "++" (EApp (EVar "localRefFaults") (EVar "d")) (EApp (EApp (EVar "localGlobalFaults") (EVar "declared")) (EVar "d"))) (EApp (EVar "declOriginFaults") (EVar "d"))))
(DTypeSig true "globalStanding" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyCon "GlobalStanding")))))
(DFunDef false "globalStanding" ((PVar "mctx")) (EBlock (DoLet false false (PVar "declared") (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "markSetsRef") "value") (arm (PCon "Some" (PVar "ms")) () (EFieldAccess (EVar "ms") "msDeclared")) (arm (PCon "None") () (ELam (PWild) (EVar "True"))))) (DoLet false false (PVar "supplied") (EApp (EVar "suppliedFrom") (EVar "mctx"))) (DoExpr (ELam ((PVar "n") (PVar "i")) (EIf (EApp (EVar "not") (EApp (EVar "declared") (EVar "i"))) (EVar "Undeclared") (EIf (EApp (EApp (EVar "supplied") (EVar "n")) (EVar "i")) (EVar "Stands") (EVar "Missupplied")))))))
(DTypeSig false "suppliedFrom" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyCon "Bool")))))
(DFunDef false "suppliedFrom" ((PVar "mctx")) (EBlock (DoLet false false (PVar "own") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (DoExpr (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "seedOut") "value") "msSuppliers") (arm (PCon "None") () (ELam (PWild PWild) (EVar "True"))) (arm (PCon "Some" (PVar "rows")) () (ELam ((PVar "n") (PAs "i" (PCon "Ident" (PVar "ns") PWild PWild))) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "ns") (EVar "NsCtor")) (EBinOp "==" (EApp (EVar "identModule") (EVar "i")) (EVar "own"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "rows")) (arm (PCon "Some" (PCon "Some" (PVar "key"))) () (EBinOp "==" (EVar "key") (EApp (EVar "identKey") (EVar "i")))) (arm PWild () (EApp (EApp (EVar "contains") (EApp (EVar "identModule") (EVar "i"))) (EListLit (ELit (LString "core")) (ELit (LString "runtime")))))))))))))
(DTypeSig false "reportRefFaults" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "RefFault")) (TyCon "Unit"))))
(DFunDef false "reportRefFaults" ((PVar "mctx") (PVar "faults")) (EBlock (DoLet false false (PVar "mid") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "f")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TInternalStamp")) (EApp (EVar "refFaultLoc") (EVar "f"))) (EApp (EVar "refFaultMessage") (EVar "f"))))) (EApp (EApp (EApp (EVar "clauseOneIn") (EVar "mid")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "mid")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRejected")))) (EVar "faults"))))))
(DTypeSig false "spelledFor" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CheckRunSeed") (TyCon "CheckRunSeed"))))))
(DFunDef false "spelledFor" ((PVar "gctx") (PVar "mid") (PVar "aliases") (PVar "seed")) (ERecordUpdate (EVar "seed") ((fa "crsOracle" (ERecordUpdate (EFieldAccess (EVar "seed") "crsOracle") ((fa "keySpelling" (EApp (EApp (EApp (EVar "ctorSpelling") (EVar "gctx")) (EVar "mid")) (EVar "aliases")))))))))
(DTypeSig false "ctorSpelling" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "ctorSpelling" ((PVar "gctx") (PVar "mid") (PVar "aliases") (PVar "key")) (EMatch (EFieldAccess (EFieldAccess (EVar "gctx") "markSetsRef") "value") (arm (PCon "None") () (EVar "key")) (arm (PCon "Some" (PVar "ms")) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "identityName") (EVar "key"))) (DoLet false false (PVar "denotesKey") (ELam ((PVar "spelled")) (EMatch (EApp (EApp (EApp (EFieldAccess (EVar "ms") "msNamespace") (EVar "mid")) (EVar "NsCtor")) (EVar "spelled")) (arm (PCon "Some" (PCon "Global" (PVar "i"))) () (EBinOp "==" (EApp (EApp (EVar "ifaceIdentity") (EApp (EVar "OriginModule") (EApp (EVar "identModule") (EVar "i")))) (EVar "name")) (EVar "key"))) (arm PWild () (EVar "False"))))) (DoExpr (EApp (EApp (EVar "optionOr") (EVar "key")) (EApp (EApp (EDictApp "find") (EVar "denotesKey")) (EBinOp "::" (EVar "name") (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (EVar "aliases"))))))))))
