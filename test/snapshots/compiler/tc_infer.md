# META
source_lines=4132
stages=DESUGAR,MARK
# SOURCE
-- tc_infer: the expression inference recursion (variables, application, lambda, let and rec-let,
-- match and arms, blocks, the shadow-application arms, the record arms, and the operator arms with
-- their typing rules (`inferBinop`, `inferUnop`)), signature pre-unification, exhaustiveness and
-- wide-literal checks at their sites, with their module-end steps beside them
-- (`checkDeferredMatches`, `checkFixedWidthLiterals`); the record arms' helpers are
-- `tc_infer_records`.
--
-- Spec: DICT section 4 (the elaboration judgment); HM-CORE section 3-section 5 (owed, #2555);
-- SHADOW section 1 (S2, S4-S7), section 1.1; S2-DECL (d); EFFECTS section 3.
--
-- Placement: declarations are placed by R1-R6 of the Phase 4 module table,
-- compiler/ARCHITECTURE-PLAYBOOK.md section 6.
-- Closure rule: this module may not import `types.typecheck`, nor any of `tc_elab`, `tc_global`,
-- `tc_stamp`, `tc_module`.

import types.registry.{HeadKey(..), headKeyOfCon, spLookup}
import support.diag_codes.{DiagCode(..)}
import types.tc_types.{
  refBindingId,
  BuiltinClass(..),
  CDeclared(..),
  CDeclaredPrefix(..),
  ConstraintReg(..),
  DeclaringBinder(..),
  WrittenContext(..),
  DoCtx(..),
  ArgumentRead(..),
  DynCtx(..),
  EnvBinding(..),
  GoalKind(..),
  HeldFieldRead(..),
  JoinContext(..),
  NumBoundaryDisposition(..),
  SiteKind(..),
  TcEnv(..),
  UObligation(..),
  ValueScheme(..),
  dynFor,
  GraphCtx,
  ModuleCtx,
  RecordInfo,
  RecordSubst,
  ScopedMember,
  SigVars,
  PredicateSlot,
}
import types.tc_mono.{
  oncePerVars,
  containerParamScalarArg,
  monoUnboundIds,
  containsI,
  domainIsTupleOfArity,
  expectedParamTypes,
  funArity,
  headMonoNode,
  headTyconMono,
  headTyconNameMono,
  joinCellOf,
  monoHasQualifier,
  spineHeadsClash,
  tyvarId,
  litType,
  matchCol0Type,
  monoHasArrowInSlot,
  monoIsBool,
  monoScheme,
  peelArrows,
  peelQual,
  resultAfterArrows,
  atSlots,
  slotFor,
  schemeIds,
  schemeMono,
  tconBuiltin,
  tupleMono,
  tyVarNames,
}
import types.tc_diag_text.{
  annotationRowMsg,
  appSpineName,
  bangOnBoolHelp,
  bangOnBoolMsg,
  binderNonExhaustiveMsg,
  bindOutsideDoMsg,
  calleeSpelling,
  containerArgHint,
  containerArgMsg,
  discardedValueFix,
  discardedValueMsg,
  doBindArgHint,
  doBindArgMsg,
  thenableArgHint,
  thenableArgMsg,
  i64RangeText,
  locKey,
  nonExhaustiveMatchWarning,
  lambdaCallMeantHelp,
  lambdaWhereValueMsg,
  notAFunctionHint,
  wordOperatorHint,
  notAFunctionMsg,
  notAFunctionMsgFor,
  overAppliedMsg,
  renderCallArgs,
  tyOfMsg,
  u64RangeText,
  unknownFieldMsg,
  unreachableAltWarning,
  unreachableArmWarning,
  wideAnnotateHelp,
  writtenDiag,
}
import types.tc_state.{
  callUOblsWindow,
  currentScopeStore,
  dynAtIfSome,
  envAt,
  envAtIfSome,
  mctxAt,
  wLive,
  wMark,
  wWindow,
}
import types.tc_env.{
  extendLocalLet, extendLocalVar, extendLocalVars, funClausePair, lookupBinding,
  lookupLocalFlag, lookupHeadRecord, lookupMethodRow, lookupVar, seedAlphaLets
}
import types.tc_diag.{
  erredDuring, noteExprPart, noteTypeErrorDetected, pushTypeError,
  pushTypeErrorHelpFixAt, ppTypeHere, recordTypeError, wholeExprOf
}
import types.tc_unify.{
  openScope,
  applicationRowTyped,
  bindFrom,
  calleeArrow,
  captureScope,
  enterLevel,
  exitLevel,
  freshVar,
  instantiateValueTracked,
  joinValueTypes,
  monoHasNonCovariantSlot,
  noteNumlitCtx,
  openRow,
  operandSlot,
  optionOrFresh,
  performEffect,
  poisonMismatchVars,
  unknownAtSlot,
  predicateSlotArgs,
  predicateSlotCSlots,
  recordFileValueFlow,
  refStored,
  settleFieldReads,
  settlePatLitsSince,
  settlePendingJoins,
  unify,
  unifyIn,
  unifyIntoOrd,
  unifySourceDomains,
  valueJoinOps,
  wantSlotAuthority,
  closeScope,
  lowerToCurrent,
  monoUnboundVarLevels,
}
import types.tc_decls_types.{signatureSpine}
import types.tc_decls.{
  astTypeFreshTbl,
  declaredVarMonos,
  sigVarsIn,
  instantiateSigTracked,
  sigToSchemeTvs,
  headAnnotTy,
}
import types.tc_solve.{
  determineKeeping,
  goalsMark,
  equateGoalIndices,
  improveAnnotatedGoals,
  isLocalAbsName,
  localSourceName,
  pushLocalDictApp,
  uOblArgs,
}
import types.tc_solve_check.{
  localAbsSlots,
  checkWrittenContext,
  gateRefutesSigned,
  declaredPredicateSlots,
  liveCallObls,
  numConstrainedIds,
  withKnownSupers,
}
import types.tc_shadow.{methodCellOf, standaloneValueBinding}
import types.tc_effects.{
  DeclaredBy(..),
  DeclaredContract(..),
  declareContract,
  instantiatedIndices,
  finishValueEffectsKeeping,
  beginEffectSummaryScope,
  collectProducedSummary,
  freshEffectSummary,
  localBindingSummary,
  notePerformSite,
  recordEffectBody,
  registerLocalAbsIf,
  registerLocalGroupAbs,
  argumentAuthority,
}
import types.tc_grants.{
  appSpineArgCount,
  grantOnlyBindingId,
  recordCallFileBound,
  recordCompositionFileBound,
  rowMayBoundCall,
  recordClauseFileBound,
  recordGrantOcc,
  recordInstanceFileBound,
  recordValueFileBound,
}
import types.tc_occurrence.{
  bindingDeclaredAt,
  inferDeclaredDictAt,
  inferDictAtFound,
  inferMethodAtCell,
  inferNumLit,
  inferWideLit,
  noteDeclaration,
  instantiateVarTrackedDeclared,
  instantiateVarTrackedWithSubst,
  isGrantOnlyEv,
  markNumlitOpTaint,
  maybeStandaloneValueMono,
  methodOmittedVars,
  recordBinopGoals,
  recordIfaceObligation,
  recordMethodObligationGuarded,
  recordMethodObligationOwned,
  recordNegatedLitRange,
  recordUnopSite,
  siteHeadCell,
  siteRouteCell,
  missedOccurrence,
  unboundVarFresh,
}
import types.tc_groups.{
  GoalMarks(..),
  checkAnnotTooGeneral,
  checkLetGroupCycles,
  checkRecBindNonFunction,
  checkRecursiveValue,
  constraintVarArgMonos,
  constraintVarIfaceMonos,
  exprLoc,
  genLocalBinding,
  generalizeGroup,
  isNonexpansive,
  letBindGeneralizes,
  letGroupComponents,
  localIsValue,
  deferQuantified,
  recordSchemeContext,
  refuseOpenedContext,
  residualsOf,
  inferredContext,
  sccProtectedSignatureIds,
  sigConstraintArgTys,
  sigConstraints,
}
import types.tc_pat.{
  bindParams,
  bindPat,
  closeExistentialScope,
  extendPatVars,
  inferPat,
  inferPats,
  meetingAt,
  openExistentialScope,
  patOpensExistentials,
  recordLetBindType,
  recordHoverBinder,
  recordLocalBind,
  settlePatLits,
  takeOpenedExistentials,
  takePatLits,
}
import types.tc_infer_records.{
  assignedFieldNames,
  checkMissingFields,
  checkRepeatedFields,
  fieldAssignNamePair,
  fieldReadWaits,
  fieldSelectionWellTyped,
  fieldTypeOf,
  firstFieldName,
  inferFieldOfRecord,
  instantiateRecordPacking,
  instantiateRecordUpdate,
  recordFieldMap,
  recordFieldNames,
  receiverDeclaresField,
  recordUpdateWellTyped,
  resolveFieldRecord,
  stampedRecordHead,
  substRecordField,
  unknownRecordFresh,
  valueReadWaits,
  variantUpdateBase,
}
import frontend.ast.{
  isWildPat,
  patHasOr,
  patLoc,
  stripLocP,
  OpPlace(..),
  stripLocE,
  noDeclLoc,
  Arm(..),
  BinderId(..),
  DoStmt(..),
  EvId(..),
  Expr(..),
  FieldAssign(..),
  Guard(..),
  Ident(..),
  LetBind(..),
  Lit(..),
  Loc(..),
  NameRef(..),
  Ns(..),
  Pat(..),
  Route(..),
  TabKey(..),
  Ty(..),
  TyConOrigin(..),
  intMinLiteralHelp,
  intMinLiteralMsg,
  isI64Head,
  isPreludeSpelling,
  preludeQualified,
  isU64Head,
  letBindName,
  orElseLoc,
  taggedFixedRange,
}
import types.effect_rows.{
  Atom(..), EffRow(..), collectRows, effrowLabels, joinRows, pureRow
}
import types.repr.{
  AuthResidual(..),
  Mono(..),
  Scheme(..),
  Tyvar(..),
  VecObl,
  normalize,
  ppMono,
  tupleHeadTagTc,
}
import types.effect_authority.{
  authDomainTop,
}
import types.effect_bindings.{
  BindingSummary(..), bodyArrows, bodyRowAt, newBindingSummary
}
import types.evidence_complete.{Inner(..)}
import types.scopes.{ScopeOwner(..)}
import support.ordmap.{
  omEmpty,
  omFromNames,
  omFromPairs,
  omHasKey,
  omInsert,
  omLookup,
  omSize,
  OrdMap,
}
import types.evidence.{ScopeId(..)}
import types.publish.{TcDiag(..), Behind(..)}
import map.{Map}
import support.util.{
  allList,
  anyList,
  orElseOpt,
  isEmptyL,
  isNonEmptyL,
  joinWith,
  listLen,
  reverseL,
  splitOnChar,
  zipL,
  filterList,
}
import types.effect_infer.{captureEffects}
import frontend.exhaust.{
  HeadRows(..),
  desugarPat,
  Oracle,
  escapesHeads,
  headKey,
  noHeadRows,
  noteHeads,
  oGetCtors,
  oracleForPats,
  patHasRange,
  patUnreachable,
  renderWitness,
  respelledWitness,
  unreachableAlts,
  useful,
  usefulWitness,
}
import frontend.desugar.{exprSpanLoc, joinLocs}
import types.module_interface.{forgetLocalRows}
import list.{findMap, last, partition, somes}
import types.effect_values.{joinProducedEnvelope}
import types.scopes as Scopes
import map as IdMap

-- ── expression inference ──────────────────────────────────────────────────
export
infer : TcEnv -> Expr -> Mono
infer _env (ELit l) = litType l
-- PLAN.md #11: a source integer literal is `Num a` for a fresh `a`.  With the
-- prelude loaded (Num registered + `fromInt` in scope), model the literal exactly
-- as `fromInt n`.  inferMethodAt
-- "fromInt" records the Num impl obligation AND a pendingSite keyed on [dref] (the
-- node's route cell), so resolveSites later stamps [dref]: RKey when the literal's
-- type grounds to a concrete Num head, RDictFwd onto the enclosing `Num a` dict when
-- it stays polymorphic (the soundness case, `1` in `inc x = x + 1` — exactly the
-- route `fromInt 0` in `sum` gets).  Apply the `Int -> a` method type to an Int arg
-- (mirror OCaml's `unify from_int_ty (TFun t_int … a)`) to recover the result var
-- [a], and stash (a, fref, n, dref) in numlitRefs so the post-HM setNumlitFloats can
-- decide concrete-Float / concrete-Int / still-poly.  Recording the obligation here
-- AND (when under `+`) in numArithOp is harmless: both unify the same var, both
-- demand `Num`.  Without the prelude (bare-HM oracle, `builtinClassPresent BNum` False)
-- `fromInt` is unbound: fall back to a plain fresh var, dref stays RNone (⇒ Int).
infer env (ENumLit n ev _) = inferNumLit env n ev
infer env (EWideLit hi lo ev lx) = inferWideLit env hi lo ev lx
infer env (EVar x) = inferVar env x
-- A stamped reference threads its binding id to instantiateVarTrackedId so
-- obligation lookup keys by (name, id).
infer env (ERef x r) = inferRef env x r
infer env (EApp f x) = inferAppExpr env f x
infer env (ELam pats body) = inferLam env pats body
infer env (ELet _ isFun pat e1 e2) = inferLet env None isFun pat e1 e2
infer env (ELetGroup binds body) = inferLetGroup env None binds body
infer env (EIf c t e) = inferIf env None c t e
infer env (EMatch scrut arms) = inferMatch env None scrut arms
infer env (ETuple es) = inferTuple env es
infer env (EListLit es) = inferListLit env es
infer env (EAnnot e ty) = inferAnnot env e ty
infer env (EBinOp op l r (OpPlace _ ev)) = inferBinopE env ev op l r
-- An operator or a field access the parser leaves unwrapped names its own span:
-- from the operator to its operand's end, and the receiver's, as the field name
-- carries none.
infer env (EUnOp op e (OpPlace at ev)) =
  inferUnopE (envAtIfSome (unopSpanLoc at e) env) ev op e
infer env (EInfix op l r) = inferInfix env op l r
infer env (ERecordCreate name org fields) =
  inferRecordCreate env name org fields
infer env (EFieldAccess e fname ev) =
  inferFieldAccess (envAtIfSome (exprSpanLoc e) env) e fname ev
infer env (ERecordUpdate base fields ev) = inferRecordUpdate env base fields ev
infer env (EVariantUpdate cname org base fields) =
  inferVariantUpdate env cname org base fields
infer env (EBlock stmts) = inferBlock env None stmts
infer env (EMethodAt name _ ev) =
  inferMethodAtCell env name (methodCellOf env.teDyn.dcModule.mcGraph ev)
infer env (EDictAt name _ ev) = inferGrantedAt env name ev
infer env (EArrayLit es) = inferArrayLit env es
infer env (ERangeList lo hi _) = inferIntRange env lo hi (tconBuiltin "List")
infer env (ERangeArray lo hi _) = inferIntRange env lo hi (tconBuiltin "Array")
-- EIndex is desugared to an `index` method call before typecheck;
-- the built-in index-inference path is retired, so no `EIndex` arm here.  ESlice
-- is likewise desugared to a `slice` method call before typecheck (#670), so
-- no `ESlice` arm here -- a surviving one is a desugar-ordering bug and hits the
-- loud "unsupported expression" catch-all, and a non-container receiver becomes a
-- "no impl of Slice" constraint error via normal method dispatch.
infer env (EHeadAnnot e ty) = inferHeadAnnot env e ty
-- ELoc is transparent: the wrapped expression and every check inside it are
-- located at this span, until a nested construct names its own.
infer env (ELoc l e) =
  let at = envAt (Some l) env
  let ty = infer at e
  each
    (name => recordOccurrenceFileBound at (ELoc l e) name ty)
    (occurrenceName e)
  ty
-- A do-lowered chain.  Record the do-block loc so a monad-shape
-- mismatch during inference is retargeted to the tailored "do requires a monad"
-- error (see typeMismatch).  The chain's walk gets its own context; an inline
-- nested `do` block (`a <- (do ...)`) mints another, so its first report never
-- un-blames a LATER statement of the outer chain (#894 review finding 2).
infer env (EDoOrigin l e) = infer (inDoChain env l e) e

-- A pattern written as an expression, which resolve refuses.  An editor's drive types a
-- refused module too, and its other names keep their types.
infer env (EAsPat _ _ | EOrPat _) = freshVar env.teDyn.dcModule ()
infer _env _ = panic "typecheck: unsupported expression"

-- [env] for the walk of the do-lowered chain [e], whose block is at [l].
inDoChain : TcEnv -> Loc -> Expr -> TcEnv
inDoChain env l e =
  if isDoLoweredAndThenCalleeExpr (EDoOrigin l e) then noteDoStatement env.teDyn
  -- #824: the lowered chain's synthesized callee names the herald
  -- (`deferThen` for a `defer` block), so the "requires a monad" reframe can
  -- name the right interface.
  let doCtx = DoCtx {
    doLoc = l,
    doDeferred = doChainIsDeferred e,
    doReported = Ref False,
    doUnitReported = Ref False,
  }
  { env | teDyn = { env.teDyn | dcDo = Some doCtx } }

-- is this lowered do-chain a `defer` block?  Its head callee is the tagged
-- `deferThen` (see `callAndThen` in desugar.mdk), seen unmarked or, once the
-- mark pass has run, as the marked method occurrence.
doChainIsDeferred : Expr -> Bool
doChainIsDeferred (EApp f _) = doChainIsDeferred f
doChainIsDeferred (ELoc _ e) = doChainIsDeferred e
doChainIsDeferred (EDoOrigin _ (EVar x)) = isPreludeSpelling "deferThen" x
doChainIsDeferred (EDoOrigin _ (ERef x _)) = isPreludeSpelling "deferThen" x
doChainIsDeferred (EDoOrigin _ (EMethodAt x _ _)) =
  isPreludeSpelling "deferThen" x
doChainIsDeferred (EDoOrigin _ (EDictAt x _ _)) =
  isPreludeSpelling "deferThen" x
doChainIsDeferred _ = False

inferArrayLit : TcEnv -> List Expr -> Mono
inferArrayLit env es =
  let produced = inferProduced env es
  let elem = joinValueTypes env.teDyn JoinArray produced
  storedAt env (zipL es (map snd produced)) elem
  TApp (tconBuiltin "Array") elem

-- [lo..hi] : List Int, [|lo..hi|] : Array Int
inferIntRange : TcEnv -> Expr -> Expr -> Mono -> Mono
inferIntRange env lo hi container =
  unifyIn env.teDyn (infer env lo) (tconBuiltin "Int")
  unifyIn env.teDyn (infer env hi) (tconBuiltin "Int")
  TApp container (tconBuiltin "Int")

-- Forget what a previous inference of the same binder left, before any member of
-- its group is inferred (a group member's body records its siblings' uses): an
-- earlier inference in this drive, or a check of the module id in an earlier one.
forgetLocalAbs : GraphCtx -> String -> Unit
forgetLocalAbs gctx name =
  forgetLocalRows gctx.graphRun.localAbs gctx.graphRun.grants name

-- Enter a candidate local binder's own scope before its right-hand side is
-- inferred.
openLocalScope : ModuleCtx -> String -> ScopeId
openLocalScope mctx name =
  let parent = captureScope mctx ()
  let sid =
    Scopes.freshScope
      (currentScopeStore mctx.mcGraph ())
      (Some parent)
      mctx.mcCells.currentLevel.value
      (Scopes.scopeFrame (currentScopeStore mctx.mcGraph ()) parent).sfModuleId
      (LocalBindingOwner name)
  openScope mctx sid
  sid

-- The candidate local's scope, opened when the binder is a candidate.
openLocalScopeIf : ModuleCtx -> String -> Option ScopeId
openLocalScopeIf mctx name
  | isLocalAbsName name =
    forgetLocalAbs mctx.mcGraph name
    Some (openLocalScope mctx name)
  | otherwise = None

closeLocalScope : ModuleCtx -> Option ScopeId -> Unit
closeLocalScope mctx (Some _) = closeScope mctx ()
closeLocalScope _mctx None = ()

-- An occurrence of a candidate local.  Once its binder has generalized with
-- predicates the occurrence instantiates them; before that (a recursive use) it is
-- recorded for `registerLocalAbs`.
inferLocalDictAt : TcEnv -> String -> EvId -> Mono
inferLocalDictAt env name ev =
  match (omLookup
    name
    env.teDyn.dcModule.mcGraph.graphRun.localAbs.lasBinders.value)
    Some (Some la) => match lookupVar env name
      Some s =>
        let inst = instantiateVarTrackedWithSubst env name 0 s
        pushLocalDictApp
          env.teDyn.dcModule
          name
          ev
          la
          inst.mtiSubstitution
          (captureScope env.teDyn.dcModule ())
          env.teDyn.dcModule.mcLoc
          inst.mtiBody
        inst.mtiBody
      None => unboundVarFresh env.teDyn.dcModule name
    Some None => inferVarId env name 0
    None =>
      recordLocalRecOcc env.teDyn.dcModule name ev
      inferVarId env name 0

recordLocalRecOcc : ModuleCtx -> String -> EvId -> Unit
recordLocalRecOcc mctx name ev =
  let st = mctx.mcGraph.graphRun.localAbs
  let occs =
    (ev, captureScope mctx (), mctx.mcLoc)
      :: optionOr [] (omLookup name st.lasRecOccs.value)
  st.lasRecOccs := omInsert name occs st.lasRecOccs.value

inferDictAt : TcEnv -> String -> EvId -> Mono
inferDictAt env name ev
  | isLocalAbsName name = inferLocalDictAt env name ev
  | otherwise = inferGlobalDictAt env name ev

inferGlobalDictAt : TcEnv -> String -> EvId -> Mono
inferGlobalDictAt env name ev = match lookupVar env name
  None => missedOccurrence env.teDyn.dcModule "unbound constrained fn" name
  Some scheme =>
    let inst = instantiateValueTracked env.teDyn.dcModule name scheme
    let occurrence = (inst.mtiBody, inst.mtiSubstitution.misTypeSubst)
    match bindingDeclaredAt env name inst
      Some dc => inferDeclaredDictAt env.teDyn.dcModule name ev dc occurrence
      None => inferDictAtFound env.teDyn.dcModule name ev inst

-- An `EDictAt` use: a dictionary application, a grant-only use, or both.  The
-- instantiation inference makes for it is recorded for its grants; a grant-only
-- use is inferred exactly as the stamped variable it stands for.
inferGrantedAt : TcEnv -> String -> EvId -> Mono
inferGrantedAt env name ev =
  let st = env.teDyn.dcModule.mcGraph.graphRun.grants
  st.gsLastInst := None
  let t =
    if isGrantOnlyEv env.teDyn.dcModule.mcGraph ev then
      inferVarId env name (grantOnlyBindingId env.teDyn.dcModule name)
    else
      inferDictAt env name ev
  match st.gsLastInst.value
    Some (scheme, subst, rows) =>
      recordGrantOcc env.teDyn.dcModule name ev scheme subst rows
    None => ()
  t

-- bare sequential block: value of the last statement; earlier statements typed
-- for effect; let/assign extend the env
inferBlock : TcEnv -> Option Mono -> List DoStmt -> Mono
inferBlock _env _ [] = tconBuiltin "Unit"
inferBlock env want [s] = inferLastStmt env want s
inferBlock env want (s :: rest) = inferBlock (inferStmt env s) want rest

inferLastStmt : TcEnv -> Option Mono -> DoStmt -> Mono
inferLastStmt env want (DoExpr e) =
  inferTails (envAtIfSome (exprSpanLoc e) env) want e
inferLastStmt env _ s =
  let _ = inferStmt env s
  tconBuiltin "Unit"

-- A statement's own checks are located at its expression; the statements after
-- it are the enclosing construct's again.
inferStmt : TcEnv -> DoStmt -> TcEnv
inferStmt outer s =
  envAt
    outer.teDyn.dcModule.mcLoc
    (inferStmtAt (envAtIfSome (stmtSpanLoc s) outer) s)

stmtSpanLoc : DoStmt -> Option Loc
stmtSpanLoc (DoExpr e) = exprSpanLoc e
stmtSpanLoc (DoLet _ _ _ e _) = exprSpanLoc e
stmtSpanLoc (DoAssign _ e) = exprSpanLoc e
stmtSpanLoc (DoBind _ e) = exprSpanLoc e

inferStmtAt : TcEnv -> DoStmt -> TcEnv
inferStmtAt env (DoExpr e) =
  let oblN0 = wMark env.teDyn.dcModule.mcCells.implObls
  let t = infer env e
  checkStmtNotDiscarded
    env.teDyn
    (wWindow env.teDyn.dcModule.mcCells.implObls oblN0)
    t
    e
  env
-- #866: the binder's own Loc is threaded to blockRecLet for the pin note.  A
-- FUNCTION-FORM block let (`let h a p q = …`) parses with rec=True and lands HERE, not
-- in blockLet — so a pin note built from `exprLoc` of the curried lambda (which carries
-- no ELoc wrapper) had no location and the diagnostic silently never fired for the most
-- ordinary spelling of a local helper.  The binder pattern always has a real Loc.
inferStmtAt env (DoLet _ True (PVar x xloc bid) e _) =
  blockRecLet env x (Some xloc) bid e
inferStmtAt env (DoLet _ _ pat e _) = blockLet env pat e
inferStmtAt env (DoAssign x e) = extendLocalVar env x (monoScheme (infer env e))
-- A `<-` bind (DoBind) reaching a bare block is a user error: `<-` is
-- monadic-`do`-only, and a monadic `do` lowers to EDo (desugared before
-- typecheck), so only a bare-block `<-` arrives here.  Emit a clean LOCATED
-- error (symmetric with doRequiresMonadMsg) instead of panicking; infer the RHS
-- for effect (surfacing its own errors + snapshotting its ELoc span for the
-- caret) and bind the pattern's vars into env so downstream statements don't
-- cascade spurious `Unbound variable` errors (mirrors inferRecPatField).
inferStmtAt env (DoBind pat e) =
  let t = infer env e
  pushTypeError env.teDyn.dcModule TBindOutsideDo bindOutsideDoMsg
  let lits = takePatLits env.teDyn.dcModule ()
  let pr = inferPat env pat
  bindPat env pat (fst pr) t
  settlePatLits env.teDyn (patLoc pat) lits
  extendPatVars env [pat] (snd pr)

-- A bare (non-final, non-`let`) block statement discards its value.  A free
-- result var (nothing downstream constrained it) is pinned to `Unit` via plain
-- `unify` — always succeeds, and is exactly what "this value goes unused"
-- means for an otherwise-unconstrained type.  A CONCRETE non-`Unit` type is a
-- real mismatch, but routing it through bare `unify` would render the generic
-- `Type mismatch: Int vs Unit` (ERROR-QUALITY.md dim 3/5: doesn't name the rule
-- or offer the fix), so it is reported here instead with its own code and a
-- one-token `fix` (`let _ = `) for the intentional-discard case.
checkStmtNotDiscarded : DynCtx -> List UObligation -> Mono -> Expr -> Unit
checkStmtNotDiscarded dyn stmtObls t e
  | isInPlaceIndexAssign t e = ()
  | otherwise = match normalize t
    TCon "Unit" _ => ()
    TVar cell => match !cell
      Unbound id _ =>
        -- A variable a pending `Num` obligation constrains is a number of a
        -- kind a later statement may still fix (`Float`), so the report says
        -- "a number"; pinning it to `Unit` instead fails as `No impl of Num for Unit`.
        if containsI id (numConstrainedIds stmtObls) then
          pushDiscardedValueDesc dyn.dcModule "a number" e
        else if isSetIndexMethod e then
          dyn.dcModule.mcCells.indexDiscardsHeld :=
            (t, dyn.dcModule, e) :: dyn.dcModule.mcCells.indexDiscardsHeld.value
        else
          unifyIn dyn t (tconBuiltin "Unit")
      Link _ => panic "checkStmtNotDiscarded: normalize left a Link"
    nt => pushDiscardedValueError dyn.dcModule nt e

-- Judges each held statement whose container has a type by now, and with [final] every
-- one.  Whether an index assignment may stand alone is a property of the container's
-- type (`isInPlaceIndexAssign`), so an unknown one decides nothing at the statement; one
-- that never becomes known may be a container whose `setIndex` returns the only copy of
-- the update, and is refused.
export
settleIndexDiscards : ModuleCtx -> Bool -> Unit
settleIndexDiscards mctx final = match mctx.mcCells.indexDiscardsHeld.value
  [] => ()
  held =>
    let (due, kept) =
      partition
        ((container, _, _) =>
          final || isSome (headTyconMono (normalize container)))
        held
    mctx.mcCells.indexDiscardsHeld := kept
    each judgeIndexDiscard (reverseL due)

judgeIndexDiscard : (Mono, ModuleCtx, Expr) -> Unit
judgeIndexDiscard (container, at, e) = match normalize container
  TCon "Unit" _ => ()
  nt => if not (isInPlaceIndexAssign nt e) then pushDiscardedValueError at nt e

-- `a[i] := v` desugars to `setIndex a i v` (`rewriteAssignIndex`, desugar.mdk), and
-- `IndexMut.setIndex : c -> k -> v -> c` (core.mdk) returns the container.  The
-- impls for `Array` and for the stdlib's `Vector` update their argument in place and
-- return it, so a statement may drop the result.  Any other impl may return a new
-- container and leave its argument alone, where dropping the result loses the update,
-- so the exemption reads the type's identity, not its spelling: a program's own
-- `Vector` is not the stdlib's.
isInPlaceIndexAssign : Mono -> Expr -> Bool
isInPlaceIndexAssign t e =
  isSetIndexMethod e && anyList (== headTyconMono t) inPlaceIndexMutTypes

inPlaceIndexMutTypes : List (Option HeadKey)
inPlaceIndexMutTypes = [
  Some (headKeyOfCon OriginBuiltin "Array"),
  Some (headKeyOfCon (OriginModule "vector") "Vector"),
]

-- Whether a statement is a call of the `IndexMut` method: what `:=` on an index
-- desugars to, or the method by its bare name.  A function of the program's own
-- that is named `setIndex` is neither.
isSetIndexMethod : Expr -> Bool
isSetIndexMethod (ELoc _ e) = isSetIndexMethod e
isSetIndexMethod (EDoOrigin _ e) = isSetIndexMethod e
isSetIndexMethod (EAnnot e _) = isSetIndexMethod e
isSetIndexMethod (EApp f _) = isSetIndexMethod f
isSetIndexMethod (EMethodRef n) = isPreludeSpelling "setIndex" n
isSetIndexMethod (EMethodAt n _ _) = isPreludeSpelling "setIndex" n
isSetIndexMethod (EVar n) = n == preludeQualified "setIndex"
isSetIndexMethod (ERef n _) = n == preludeQualified "setIndex"
isSetIndexMethod (EVarAt n _) = n == preludeQualified "setIndex"
isSetIndexMethod _ = False

-- A discarded `Result` or `Option` is a positive (R26): the help names the propagation or
-- the `bestEffort` discard, not `let _ =`, which would throw the error away unread.  A
-- discarded `test.Expectation` is a check its test would skip, so its help names
-- `expectAll`.  A discarded index assignment may hold the only copy of the update, so
-- its help names the binding.  None of the four carries the `let _ =` edit as a machine
-- fix, which an editor applies unread.
pushDiscardedValueError : ModuleCtx -> Mono -> Expr -> Unit
pushDiscardedValueError mctx nt e =
  let (help, fix) = match headTyconNameMono nt
    Some "Result" => (
      "propagate the error, or name the discard with `bestEffort \"<reason>\"`",
      None,
    )
    Some "Option" => (
      "handle the `None` case, rather than discarding the value",
      None,
    )
    _ => otherDiscardHelp nt e
  pushTypeErrorHelpFixAt
    mctx
    TDiscardedValue
    (exprSpanLoc e)
    (discardedValueMsg "`\{ppTypeHere mctx nt}`")
    help
    fix

otherDiscardHelp : Mono -> Expr -> (String, Option (Loc, String))
otherDiscardHelp nt e
  | isTestExpectation nt = (
    "a test has one expectation, its value, so this check would be skipped; combine the checks with `expectAll [...]`",
    None,
  )
  | isSetIndexMethod e && isNone (headTyconMono nt) = (
    "the container's type is not known here, and assigning to an index of one that is not changed in place loses the update; annotate it, as in `(c : Array Int)`",
    None,
  )
  | isSetIndexMethod e = (
    "assigning to an index returns the updated `\{ppMono nt}`; bind it, as in `let updated = c[k] := v`",
    None,
  )
  | ppMono nt == "List Unit" = (
    "to run a function on each element for its effect, write `each f xs`, which has type Unit",
    None,
  )
  | otherwise = (
    "bind it with `let _ = ...` if dropping the value is intentional",
    discardedValueFix (exprLoc e),
  )

-- The stdlib's `test.Expectation`, matched by origin so that a program's own type of
-- that name keeps the general help.
isTestExpectation : Mono -> Bool
isTestExpectation t = match headMonoNode t
  TCon "Expectation" (OriginModule "test") => True
  _ => False

pushDiscardedValueDesc : ModuleCtx -> String -> Expr -> Unit
pushDiscardedValueDesc mctx desc e =
  pushTypeErrorHelpFixAt
    mctx
    TDiscardedValue
    (exprSpanLoc e)
    (discardedValueMsg desc)
    "bind it with `let _ = ...` if dropping the value is intentional"
    (discardedValueFix (exprLoc e))

blockRecLet : TcEnv -> String -> Option Loc -> BinderId -> Expr -> TcEnv
blockRecLet env x xloc bid e =
  checkRecBindNonFunction env.teDyn.dcModule x e  -- #799
  enterLevel env.teDyn.dcModule ()
  let oblN0 = wMark env.teDyn.dcModule.mcCells.implObls
  let callN0 = wMark env.teDyn.dcModule.mcCells.obls
  let dictN0 = goalsMark env.teDyn.dcModule.mcGraph ()
  let lscope = openLocalScopeIf env.teDyn.dcModule x
  let (t1, residuals) = inferRecursiveValue env x e
  closeLocalScope env.teDyn.dcModule lscope
  exitLevel env.teDyn.dcModule ()
  let sch =
    genLocalBinding
      env.teDyn
      GoalMarks { gmGoals = dictN0, gmObls = oblN0, gmCalls = callN0 }
      (residualsOf 0 residuals)
      True
      t1  -- #866
  let context = registerLocalScheme env.teDyn.dcModule x sch oblN0 callN0 dictN0
  recordLocalBind env.teDyn.dcModule x xloc bid t1 context
  registerLocalAbsIf
    env.teDyn.dcModule
    x
    lscope
    sch
    (localAbsSlots env.teDyn.dcModule oblN0 callN0)
  seedAlphaLets (extendLocalVar env x sch) x e  -- WS-2: α scope-seed

-- The type of a local binding's right-hand side [e], and the rows evaluating
-- it recorded for the body around it, which they are still charged to.  A
-- binding that would be evaluated again at each use must have recorded none
-- that performs (`localIsValue`).
inferEvaluated : TcEnv -> Expr -> (Mono, List EffRow)
inferEvaluated env e =
  let ambient = env.teDyn.dcModule.mcCells.curEffect
  let before = !ambient
  ambient := []
  let t = infer env e
  let recorded = !ambient
  ambient := prependRows recorded before
  (t, recorded)

prependRows : List EffRow -> List EffRow -> List EffRow
prependRows [] rest = rest
prependRows (row :: rows) rest = row :: prependRows rows rest

blockLet : TcEnv -> Pat -> Expr -> TcEnv
blockLet env (PVar x xloc bid) e =
  enterLevel env.teDyn.dcModule ()
  beginEffectSummaryScope env.teDyn.dcModule ()
  let oblN0 = wMark env.teDyn.dcModule.mcCells.implObls
  let callN0 = wMark env.teDyn.dcModule.mcCells.obls
  let dictN0 = goalsMark env.teDyn.dcModule.mcGraph ()
  let lscope = openLocalScopeIf env.teDyn.dcModule x
  let (t, evaluated) = inferEvaluated env e
  closeLocalScope env.teDyn.dcModule lscope
  let residuals = finishValueEffectsKeeping env.teDyn NumBoundaryOwnedMember [
    (isNonexpansive env e, t),
  ]
  exitLevel env.teDyn.dcModule ()
  let marks = GoalMarks { gmGoals = dictN0, gmObls = oblN0, gmCalls = callN0 }
  let sch =
    genLocalBinding
      env.teDyn
      marks
      (residualsOf 0 residuals)
      (localIsValue env marks x bid t evaluated [e])
      t  -- #866
  let context = registerLocalScheme env.teDyn.dcModule x sch oblN0 callN0 dictN0
  recordLocalBind env.teDyn.dcModule x (Some xloc) bid t context
  registerLocalAbsIf
    env.teDyn.dcModule
    x
    lscope
    sch
    (localAbsSlots env.teDyn.dcModule oblN0 callN0)
  -- WS-2: α scope-seed — bindings are immutable, so the prefix is stable.
  extendLocalLet env x sch e
blockLet env pat e =
  let t = infer env e
  let lits = takePatLits env.teDyn.dcModule ()
  let pr = inferPat env pat
  bindPat env pat (fst pr) t
  settlePatLits env.teDyn (patLoc pat) lits
  checkBinderPat env (fst pr) pat
  extendPatVars env [pat] (snd pr)

inferRecordCreate : TcEnv -> String -> TyConOrigin -> List FieldAssign -> Mono
inferRecordCreate env name org fields =
  match lookupHeadRecord env.teDyn.dcModule name org
    None => unknownRecordFresh env.teDyn.dcModule name
    Some ri => inferRecordCreateWith env name ri fields

-- Record CREATE.  A construction supplies EVERY field, so a single `R { … }` with
-- N fields is itself O(N x N): each supplied field did a `lookupAssoc fn` over the N
-- declared field types.  Same fix as the access/update paths (issue #980): instantiate
-- the result + each supplied field via the O(log N) index, and check missing fields
-- against the declared NAME list.  `checkMissingFields` walks declared order (identical
-- to the old `snd ir` order, which is `map fst fields`), so the missing-field errors are
-- pushed in the same order; the per-supplied-field unify is byte-identical (same subst).
inferRecordCreateWith : TcEnv ->
  String ->
  RecordInfo ->
  List FieldAssign ->
  Mono
inferRecordCreateWith env rname ri fields =
  let sr = instantiateRecordPacking env.teDyn.dcModule ri
  checkRepeatedFields env.teDyn.dcModule rname fields
  checkMissingFields
    env.teDyn.dcModule
    rname
    (recordFieldNames ri)
    (omFromPairs (map fieldAssignNamePair fields) omEmpty)
  unifyFieldAssignsIdx env rname ri (fst sr) fields
  snd sr

-- Index-based field-assignment unify for the record CREATE and UPDATE paths: instead of
-- instantiating all N declared fields and linearly `lookupAssoc`-ing each supplied
-- field, look the supplied field up in the record's O(log N) index and instantiate
-- ONLY it with the shared param substitution (issue #980).  Byte-identical: same field
-- Mono (same `subst`, same `substMono`), same error + order (per supplied field, in
-- supplied order), `infer env val` is still the only fresh-var allocator in each step.
unifyFieldAssignsIdx : TcEnv ->
  String ->
  RecordInfo ->
  RecordSubst ->
  List FieldAssign ->
  Unit
unifyFieldAssignsIdx env rname ri subst xs0 = go xs0
  where
    go [] = ()
    go ((FieldAssign fn val) :: rest) =
      unifyFieldAssignIdx env rname ri subst fn val
      go rest

unifyFieldAssignIdx : TcEnv ->
  String ->
  RecordInfo ->
  RecordSubst ->
  String ->
  Expr ->
  Unit
unifyFieldAssignIdx env rname ri subst fn val =
  flowFieldAssign env rname ri subst fn val None

-- One supplied field into its slot.  The value's type is inferred here unless
-- it was inferred before the record was picked (`holdRecordUpdate`).
flowFieldAssign : TcEnv ->
  String ->
  RecordInfo ->
  RecordSubst ->
  String ->
  Expr ->
  Option Mono ->
  Unit
flowFieldAssign env rname ri subst fn val known =
  match omLookup fn (recordFieldMap ri)
    None =>
      pushTypeError env.teDyn.dcModule TUnknownField (unknownFieldMsg fn rname)
    Some fm =>
      -- A supplied field flows into its slot at the value's span.
      let at = envAtIfSome (exprSpanLoc val) env
      let slot = substRecordField env.teDyn.dcModule.mcGraph subst fm
      let vt = match known
        Some t => t
        None => inferExpected at val slot
      argumentIntoOrd True at (Some val) slot vt

-- Receiver-directed field resolution.  Infer the
-- receiver FIRST, then pick the owning record by its head tycon when known; if
-- the receiver is still an unbound var and the field is owned by several
-- records, the read waits for the receiver's type (`holdFieldRead`).  `value`
-- is also the `Ref` read (`inferValueField`).
inferFieldAccess : TcEnv -> Expr -> String -> EvId -> Mono
inferFieldAccess env e fname ev
  | fname == "value" = inferValueField env e ev
  | otherwise =
    let te = normalize (infer env e)
    if fieldReadWaits env.teDyn.dcModule te fname then
      holdFieldRead env te False (t => readFieldOf env t fname ev)
    else
      readFieldOf env te fname ev

-- The type of `.fname` read off a receiver of type [te], which resolves the
-- record that owns the field and stamps it on the node.
readFieldOf : TcEnv -> Mono -> String -> EvId -> Mono
readFieldOf env te fname ev =
  match resolveFieldRecord env.teDyn.dcModule te fname
    None => reportedRead env.teDyn.dcModule
    Some (rname, ri) =>
      siteHeadCell env.teDyn.dcModule.mcGraph ev := stampedRecordHead rname ri
      let ft = inferFieldOfRecord env.teDyn te rname ri fname
      -- #1468: the WELL-TYPEDNESS half, and it runs AFTER `inferFieldOfRecord`
      -- on purpose — that call is what unifies `te` with the record's result
      -- type, so only here does the receiver's head name the type whose
      -- constructor set has to be asked about.
      fieldSelectionWellTyped env.teDyn.dcModule te rname ri fname ft

-- The type of a read `resolveFieldRecord` could not resolve. Each of its `None`
-- answers has reported the read, so the variable is marked as already
-- explained and a use of it adds no ambiguous-instance error of its own.
reportedRead : ModuleCtx -> Mono
reportedRead mctx =
  let v = freshVar mctx ()
  poisonMismatchVars mctx v v
  v

-- A read whose receiver type is not known yet (`fieldReadWaits`,
-- `valueReadWaits`) answers a fresh variable and is held: `settleFieldReads`
-- resolves it with [read], as the read would have been resolved on the spot,
-- once the receiver has its type or its binding is closed.  [env] keeps the
-- read's own span for whatever the resolution reports.
holdFieldRead : TcEnv -> Mono -> Bool -> (Mono -> Mono) -> Mono
holdFieldRead env te isValue read =
  let result = freshVar env.teDyn.dcModule ()
  let settle = settledInBinding env.teDyn.dcModule (_ =>
    bindFrom env.teDyn result (read (normalize te)))
  env.teDyn.dcModule.mcCells.fieldReadsHeld :=
    HeldFieldRead te [result] isValue settle
      :: env.teDyn.dcModule.mcCells.fieldReadsHeld.value
  result

-- [settle] run later as part of the binding it stands in, which its reports name.
settledInBinding : ModuleCtx -> (Unit -> Unit) -> Unit -> Unit
settledInBinding mctx settle =
  let binding = mctx.mcCells.currentFn.value
  _ =>
    let later = mctx.mcCells.currentFn.value
    mctx.mcCells.currentFn := binding
    settle ()
    mctx.mcCells.currentFn := later

-- `x.value` is two reads.  On a record that declares a field `value` it is
-- that field.  On anything else it projects a `Ref`'s contents, by unifying the
-- receiver with `Ref a`: a receiver that never gets a type is a `Ref`, as it
-- was before a record's own `value` could be read.
--
-- A receiver that has no type yet waits for one only where some record in reach
-- declares `value` (`valueReadWaits`); in every other module the read is the
-- `Ref` read on the spot.
inferValueField : TcEnv -> Expr -> EvId -> Mono
inferValueField env e ev =
  let te = normalize (infer env e)
  if valueReadWaits env.teDyn.dcModule te then
    holdFieldRead env te True (t => readValueOf env t ev)
  else
    readValueOf env te ev

readValueOf : TcEnv -> Mono -> EvId -> Mono
readValueOf env te ev =
  if receiverDeclaresField env.teDyn.dcModule te "value" then
    readFieldOf env te "value" ev
  else
    refStored env.teDyn te

inferRecordUpdate : TcEnv -> Expr -> List FieldAssign -> EvId -> Mono
inferRecordUpdate env base fields ev = match firstFieldName fields
  None => panic "empty record update"
  Some fn => inferRecordUpdateField env base fields fn ev

-- `Con { base | f = v, … }` — a named-field-variant update (e.g. desugar's
-- `DInterface { d | methods = … }`).  Resolve the variant's field layout by the
-- CONSTRUCTOR name (registered via registerNamedFieldVariants); both `base` and
-- the result have the variant's DATA type, only the provided fields are typed.
inferVariantUpdate : TcEnv ->
  String ->
  TyConOrigin ->
  Expr ->
  List FieldAssign ->
  Mono
inferVariantUpdate env cname org base fields =
  match lookupHeadRecord env.teDyn.dcModule cname org
    None => unknownRecordFresh env.teDyn.dcModule cname
    Some ri =>
      let name = baseName (stripLocE base)
      variantUpdateBase env (exprSpanLoc base) name cname org ri base fields
      inferRecordUpdateWith env cname base fields ri

-- The name [base] was written as, where it is one: an occurrence of a `let`
-- carries the name the mark pass gave its binder, and a binder a pass made
-- (the shared base of a dotted update) has a `$` and is no name of the program's.
baseName : Expr -> Option String
baseName (EVar x | ERef x _) = writtenName x
baseName (EDictAt x _ _ | EMethodAt x _ _) = writtenName (localSourceName x)
baseName _ = None

writtenName : String -> Option String
writtenName x = match splitOnChar '$' x
  [written] if written /= "" => Some written
  _ => None

-- receiver-directed, like inferFieldAccess: infer base first, then
-- pick the owning record by the base's head tycon, falling back to the first
-- update field's owners.
inferRecordUpdateField : TcEnv ->
  Expr ->
  List FieldAssign ->
  String ->
  EvId ->
  Mono
inferRecordUpdateField env base fields fn ev =
  let bt = normalize (infer env base)
  if fieldReadWaits env.teDyn.dcModule bt fn then
    holdRecordUpdate env bt fields fn ev
  else match resolveFieldRecord env.teDyn.dcModule bt fn
    None => freshVar env.teDyn.dcModule ()
    Some (rname, ri) =>
      -- stamp the RESOLVED receiver record onto the node (bug #38): both emitters
      -- read it to pick the record by name, instead of guessing from the first
      -- update label (which picks the wrong record — and so the wrong slot — when
      -- two records share a field name at different indices).
      siteHeadCell env.teDyn.dcModule.mcGraph ev := stampedRecordHead rname ri
      inferRecordUpdatePicked rname bt env fields ri

-- An update whose base has no type yet, where several records declare its
-- first field (`fieldReadWaits`), is held as a read is (`holdFieldRead`).  The
-- assigned values are inferred where they stand; `settleRecordUpdate` picks
-- the record once the base has its type and flows each value into its field.
-- The update stands with its base's type until then, so it keeps the base's index
-- even where every field that mentions it is replaced.
holdRecordUpdate : TcEnv -> Mono -> List FieldAssign -> String -> EvId -> Mono
holdRecordUpdate env bt fields fn ev =
  let typed = map (inferFieldAssign env) fields
  let settle = settledInBinding env.teDyn.dcModule (_ =>
    settleRecordUpdate env (normalize bt) typed fn ev)
  env.teDyn.dcModule.mcCells.fieldReadsHeld :=
    HeldFieldRead bt (map snd typed) False settle
      :: env.teDyn.dcModule.mcCells.fieldReadsHeld.value
  bt

inferFieldAssign : TcEnv -> FieldAssign -> (FieldAssign, Mono)
inferFieldAssign env (FieldAssign fn val) =
  (FieldAssign fn val, infer (envAtIfSome (exprSpanLoc val) env) val)

-- `inferRecordUpdateField` for a held update, over values already inferred.
-- A base that still has no type is reported by `resolveFieldRecord`, as the
-- update on the spot would have been.
settleRecordUpdate : TcEnv ->
  Mono ->
  List (FieldAssign, Mono) ->
  String ->
  EvId ->
  Unit
settleRecordUpdate env bt typed fn ev =
  match resolveFieldRecord env.teDyn.dcModule bt fn
    None => ()
    Some (rname, ri) =>
      siteHeadCell env.teDyn.dcModule.mcGraph ev := stampedRecordHead rname ri
      let update =
        instantiateRecordUpdate
          env.teDyn.dcModule
          rname
          ri
          (assignedFieldNames (map fst typed))
      unifyIn env.teDyn bt update.ruBase
      recordUpdateWellTyped env.teDyn.dcModule bt rname ri fn
      -- the update was typed as its base where it stands
      unifyIn env.teDyn bt update.ruResult
      each (flowTypedAssign env rname ri update.ruFields) typed

flowTypedAssign : TcEnv ->
  String ->
  RecordInfo ->
  RecordSubst ->
  (FieldAssign, Mono) ->
  Unit
flowTypedAssign env rname ri subst (FieldAssign fn val, vt) =
  flowFieldAssign env rname ri subst fn val (Some vt)

inferRecordUpdatePicked : String ->
  Mono ->
  TcEnv ->
  List FieldAssign ->
  RecordInfo ->
  Mono
inferRecordUpdatePicked rname bt env fields ri =
  let update =
    instantiateRecordUpdate
      env.teDyn.dcModule
      rname
      ri
      (assignedFieldNames fields)
  unifyIn env.teDyn bt update.ruBase
  -- Before the field values are inferred, so the error sits on the receiver.
  match firstFieldName fields
    Some fn => recordUpdateWellTyped env.teDyn.dcModule bt rname ri fn
    None => ()
  unifyFieldAssignsIdx env rname ri update.ruFields fields
  update.ruResult

inferRecordUpdateWith : TcEnv ->
  String ->
  Expr ->
  List FieldAssign ->
  RecordInfo ->
  Mono
inferRecordUpdateWith env rname base fields ri =
  let update =
    instantiateRecordUpdate
      env.teDyn.dcModule
      rname
      ri
      (assignedFieldNames fields)
  unifyIn env.teDyn (infer env base) update.ruBase
  unifyFieldAssignsIdx env rname ri update.ruFields fields
  update.ruResult

-- Operator predicates use language-fixed prelude interfaces, independent of
-- term-level method lookup. Their residuals can appear in inferred schemes.
inferBinopE : TcEnv -> EvId -> String -> Expr -> Expr -> Mono
inferBinopE env ev op l r =
  let dref = siteRouteCell env.teDyn.dcModule.mcGraph ev
  let lt = infer env l
  let rt = infer env r
  binopOf env ev op l r dref lt rt

-- `l <op> r` with its operands' types [lt] and [rt] already inferred.
binopOf : TcEnv ->
  EvId ->
  String ->
  Expr ->
  Expr ->
  Ref Route ->
  Mono ->
  Mono ->
  Mono
binopOf env ev op l r dref lt rt =
  -- The binop node carries no `ELoc`, so its own checks name the whole
  -- `l <op> r` span (l's start .. r's end): the Num-obligation errors and the
  -- comparison/Eq/Ord `typeMismatch` binop errors squiggle the operator
  -- expression rather than a lone operand.
  let span = binopSpanLoc l r
  noteChainedOp env.teDyn.dcModule span l
  let at = envAtIfSome span env
  recordBinopGoals at.teDyn.dcModule ev op dref lt
  if op == "|>" then
    pipeOp at l r lt rt
  else
    let passed = composedSlot op l r lt rt
    let result = inferBinop at.teDyn op lt rt
    if op == "::" then storedAtHead at l lt result
    match passed
      Some (first, firstType, slot) => resultStoredAt at first firstType slot
      None => ()
    if op == ">>" || op == "<<" then
      composedCallAt at l lt
      composedCallAt at r rt
      recordCompositionFileBound
        at.teDyn.dcModule
        (EBinOp op l r (OpPlace noDeclLoc ev))
        [lt, rt]
        result
    result

-- The composite calls each operand, at the row of that operand's own arrow, from
-- inside the function it is.
composedCallAt : TcEnv -> Expr -> Mono -> Unit
composedCallAt env operand ty = match normalize ty
  TFun _ row _ if rowMayBoundCall row =>
    recordCallFileBound env.teDyn.dcModule False None operand row
  _ => ()

-- The operand of a composition that runs first, its type, and the parameter
-- its result is passed to: `g` and `h`'s parameter in `g >> h` and `h << g`.
-- Read before the operator is typed, as an argument's slot is: a second
-- operand that is not yet an arrow has no parameter to bind by.
composedSlot : String ->
  Expr ->
  Expr ->
  Mono ->
  Mono ->
  Option (Expr, Mono, Mono)
composedSlot ">>" g _ gt ht = map (slot => (g, gt, slot)) (parameterOf ht)
composedSlot "<<" _ g ht gt = map (slot => (g, gt, slot)) (parameterOf ht)
composedSlot _ _ _ _ _ = None

parameterOf : Mono -> Option Mono
parameterOf t = match normalize t
  TFun dom _ _ => Some dom
  _ => None

-- A composition passes its first function's result on with no expression of
-- its own, so the first function is recorded as one whose result is stored at
-- [slot] (EFFECTS-SEMANTICS §2.3).  Its own arrow is not a slot here.
resultStoredAt : TcEnv -> Expr -> Mono -> Mono -> Unit
resultStoredAt env first firstType slot = match normalize firstType
  TFun dom row _ =>
    recordValueFileBound env.teDyn.dcModule first (TFun dom row slot) firstType
  _ => ()

-- The head of a cons is stored at the element type of the list it makes.
storedAtHead : TcEnv -> Expr -> Mono -> Mono -> Unit
storedAtHead env headExpr headType list = match normalize list
  TApp _ elem => storedAt env [(headExpr, headType)] elem
  _ => ()

-- The operators of a chain (`a + b + c`) pose one goal between them, and the span of one
-- after the first leaves out the operands before it (`operandSpan`).  [span] is an
-- operator's, and [left] its left operand.
noteChainedOp : ModuleCtx -> Option Loc -> Expr -> Unit
noteChainedOp mctx (Some at) (EBinOp _ l r _) =
  each
    (before => noteExprPart mctx at (wholeExprOf mctx before))
    (binopSpanLoc l r)
noteChainedOp _ _ _ = ()

-- Synthesize the whole-binop span from its operand Exprs: file + start of the
-- left operand, end of the right operand.  An operand the parser leaves
-- unwrapped, such as an application, spans its located parts.  Falls back to
-- whichever single operand span is available (None only when neither has one).
binopSpanLoc : Expr -> Expr -> Option Loc
binopSpanLoc l r = match (operandSpan l, operandSpan r)
  (Some (Loc f sl sc _ _), Some (Loc _ _ _ el ec)) => Some (Loc f sl sc el ec)
  (Some ll, None) => Some ll
  (None, Some rr) => Some rr
  (None, None) => None

-- An operand's span: its own `ELoc`, or the span of an application's located
-- parts.  An unwrapped operator operand is not walked: in `a + b + c + ...`
-- the left operand is the whole chain so far, so walking it at every operator
-- is quadratic in the chain's length.
operandSpan : Expr -> Option Loc
operandSpan (e@(EApp _ _)) = exprSpanLoc e
operandSpan e = exprLoc e

-- The span of the operator written at [at] with its operand [e], or [e]'s when the
-- source writes no operator.
unopSpanLoc : Loc -> Expr -> Option Loc
unopSpanLoc at e
  | at == noDeclLoc = exprSpanLoc e
  | otherwise = joinLocs (at :: toList (exprSpanLoc e))

-- The EUnOp analogue of inferBinopE: infer the single operand, record its
-- pending unop site (for `-`), then dispatch to inferUnop for the actual
-- obligation/unification work (negateOp for `-`, Bool-unify for `!`).
inferUnopE : TcEnv -> EvId -> String -> Expr -> Mono
inferUnopE env ev op e =
  let dref = siteRouteCell env.teDyn.dcModule.mcGraph ev
  let t = infer env e
  recordUnopSite env.teDyn.dcModule ev op dref t
  if op == "-" then recordNegatedLitRange env.teDyn.dcModule t e
  inferUnop env.teDyn op t

inferBinop : DynCtx -> String -> Mono -> Mono -> Mono
inferBinop dyn "+" lt rt = numArithOp dyn lt rt
inferBinop dyn "-" lt rt = numArithOp dyn lt rt
inferBinop dyn "*" lt rt = numArithOp dyn lt rt
inferBinop dyn "/" lt rt = numArithOp dyn lt rt
inferBinop dyn "%" lt rt = numArithOp dyn lt rt
inferBinop dyn "++" lt rt = appendOp dyn lt rt
inferBinop dyn "==" lt rt = eqCompareOp dyn lt rt
inferBinop dyn "/=" lt rt = eqCompareOp dyn lt rt
inferBinop dyn "<" lt rt = ordCompareOp dyn lt rt
inferBinop dyn ">" lt rt = ordCompareOp dyn lt rt
inferBinop dyn "<=" lt rt = ordCompareOp dyn lt rt
inferBinop dyn ">=" lt rt = ordCompareOp dyn lt rt
inferBinop dyn "&&" lt rt = boolOp dyn lt rt
inferBinop dyn "||" lt rt = boolOp dyn lt rt
inferBinop dyn "::" lt rt = consOp dyn lt rt
inferBinop dyn ">>" lt rt = composeOp dyn lt rt False
inferBinop dyn "<<" lt rt = composeOp dyn lt rt True
inferBinop _dyn op _ _ = panic ("typecheck: unsupported operator " ++ op)

-- `++` (append) carries a `Semigroup` obligation on its (unified)
-- operand type — a verbatim mirror of `eqCompareOp`/`recordIfaceObligation` for `==`,
-- and the reason `"x" ++ Box 1` is a located `No impl of Semigroup for Box`
-- reject at CHECK time rather than an eval-time `E-PANIC`.  Reuses the same
-- pendingImplObligations / checkImplObligations path: a synthetic Semigroup
-- obligation with a bare iface-param declared type (`TyVar "a"`, typaram ["a"]) so
-- dispatchMonosOf recovers exactly the operand mono.  `Monoid a requires Semigroup
-- a`, so a declared `Monoid a =>` constraint superclass-closes to satisfy it (this
-- is what keeps core.mdk's `foldMap` default, which appends via `Monoid`, typing).
-- A still-polymorphic operand defers to the caller, exactly like Num/Eq/Ord.
--
-- Gated on the PRELUDE's `Semigroup` being present, via `builtinClassPresent`: the
-- bare-HM no-prelude oracle (tc_probe / typecheck_main.mdk) has no `Semigroup` class, so
-- recording the obligation only when it exists keeps those drivers byte-identical while
-- `medaka check` rejects.
-- The result is a new value of the operands' value type; what it may reach
-- is the abstraction's business (`alphaOf`), never inherited from an operand.
appendOp : DynCtx -> Mono -> Mono -> Mono
appendOp dyn lt rt =
  noteNumlitCtx dyn.dcModule lt rt JoinAppend
  let operands = { dyn | dcJoin = Some JoinAppend }
  let slot = operandSlot operands (peelQual lt) rt
  recordIfaceObligation dyn.dcModule BSemigroup slot
  slot

-- G2: arithmetic `+ - * / %` carry a `Num` obligation on their (unified) operand
-- type — a `No impl of Num for <T>` reject.
-- `++` (append) is NOT Num — it carries a `Semigroup` obligation instead (appendOp
-- above).  We reuse the
-- existing pendingImplObligations / checkImplObligations path: a synthetic Num
-- obligation with a bare iface-param declared type (`TyVar "a"`, typaram ["a"]) so
-- dispatchMonosOf recovers exactly the operand mono.  When it grounds to a concrete
-- non-Num head (String/Bool) with no `impl Num`, the post-inference check rejects;
-- while still a polymorphic var (a `Num a =>` site) allConcreteHeads defers it to
-- the caller — exactly the oracle's behaviour.
--
-- Gated on the `Num` interface being REGISTERED (prelude loaded): the bare-HM,
-- no-prelude oracle (tc_probe / typecheck_main.mdk) imposes NO class constraint on
-- `+`, so `1 + 2 : Int` and `"a" - "b" : String` both type there.  Recording the
-- obligation only when Num exists keeps the no-prelude drivers byte-identical to
-- that oracle while the full check_main (prelude) path rejects, matching `medaka
-- check`.
numArithOp : DynCtx -> Mono -> Mono -> Mono
numArithOp dyn lt rt =
  -- Taint any literal operand BEFORE the unify grounds it — so a literal
  -- fed to an arithmetic op (`1 + "x"`, `x + 1`, `1 + x`) keeps `No impl of Num for
  -- T` (the `+` is the culprit) rather than being reframed as a bare mismatch.
  markNumlitOpTaint dyn.dcModule lt
  markNumlitOpTaint dyn.dcModule rt
  let slot = operandSlot dyn lt rt
  recordIfaceObligation dyn.dcModule BNum slot
  slot

-- A wide literal's magnitude (its halves) fits `I64`: below 2^63, or exactly 2^63
-- when it is negated.
wideFitsI64 : Int -> Int -> Bool -> Bool
wideFitsI64 hi lo negated =
  hi < 2147483648 || negated && hi == 2147483648 && lo == 0

-- A wide literal is a `U64` literal or an error: at any other ground type, and at a
-- type still polymorphic when the module ends (whose `fromInt` would receive a value
-- no `Int` can carry), it is `L-INT-OVERFLOW`, exactly as the lexer's cap refused it
-- before wide literals existed.  At `I64` it fits up to `2^63 - 1`, and negated
-- (`-9223372036854775808`, which the parser reads as `-` applied to the wide
-- literal) down to `-2^63`: the literal is `I64`'s bit pattern of the magnitude,
-- and the `-` is `I64`'s wrapping negation, so `-2^63` is `minBound`.  Negated,
-- it fits no other type.
export
checkWideLiterals : ModuleCtx ->
  List (Mono, String, Int, Int, Bool, Option Loc) ->
  Unit
checkWideLiterals _mctx [] = ()
checkWideLiterals mctx ((m, lx, hi, lo, negated, loc) :: rest) =
  let at = orElseLoc loc mctx.mcLoc
  let shown = if negated then "-" ++ lx else lx
  let pow62 = hi == 1073741824 && lo == 0
  match normalize m
    -- A positive 2^62 is the one wide literal the lexer admits as an `Int` (for
    -- `-4611686018427387904`'s sake); at `Int` it gets the diagnostic that says so.
    TCon "Int" _ if pow62 && not negated =>
      recordTypeError
        mctx
        (TcDiag
          LIntOverflow
          1
          at
          intMinLiteralMsg
          (Some intMinLiteralHelp)
          None
          TcAlone)
    -- A negated 2^62 is `intMinBound`. The unparenthesised minus is accepted at `Int`,
    -- so only the parenthesised negation reaches this arm, and the message names the
    -- form to write instead.
    TCon "Int" _ if pow62 && negated =>
      recordTypeError
        mctx
        (TcDiag
          LIntOverflow
          1
          at
          "integer literal `-(\{lx})` is not accepted at `Int`; write `\{shown}` instead"
          None
          None
          TcAlone)
    TCon tag _ if isU64Head tag =>
      if negated then
        recordTypeError
          mctx
          (TcDiag
            LIntOverflow
            1
            at
            "integer literal \{shown} does not fit U64 (\{u64RangeText})"
            None
            None
            TcAlone)
    TCon tag _ if isI64Head tag =>
      if not (wideFitsI64 hi lo negated) then
        recordTypeError
          mctx
          (TcDiag
            LIntOverflow
            1
            at
            "integer literal \{shown} does not fit I64 (\{i64RangeText})"
            None
            None
            TcAlone)
    TCon tag _ =>
      recordTypeError
        mctx
        (TcDiag
          LIntOverflow
          1
          at
          "integer literal \{shown} does not fit \{tag}"
          (Some "only a `U64` or an `I64` holds a literal above 2^62")
          None
          TcAlone)
    _ =>
      recordTypeError
        mctx
        (TcDiag
          LIntOverflow
          1
          at
          "integer literal \{shown} fits only `U64` or `I64`, and its type here is undetermined"
          (Some (wideAnnotateHelp shown negated))
          None
          TcAlone)
  checkWideLiterals mctx rest

-- INTEGER-TYPES-DESIGN §3.2 item 2: a literal whose type grounded to a fixed-width
-- head must lie in that head's range, or it is `L-INT-OVERFLOW` naming the type and
-- the range.  Runs once per module after inference, on every driver, so `check`,
-- `run` and `build` all refuse `(300 : U8)`.  `-2 : U8` is caught here too, as the
-- negative value `recordNegatedLitRange` records for it.  Each literal reports at its
-- own location (no message dedup: two `300`s are two errors).
export
checkFixedWidthLiterals : ModuleCtx -> List (Mono, Int, Option Loc) -> Unit
checkFixedWidthLiterals _mctx [] = ()
checkFixedWidthLiterals mctx ((m, n, loc) :: rest) =
  match normalize m
    TCon tag _ => match taggedFixedRange tag
      Some (lo, hi) =>
        if n < lo || n > hi then
          recordTypeError
            mctx
            (TcDiag
              LIntOverflow
              1
              (orElseLoc loc mctx.mcLoc)
              "integer literal \{n} does not fit \{tag} (\{lo}..\{hi})"
              None
              None
              TcAlone)
      None =>
        if isU64Head tag && n < 0 then
          recordTypeError
            mctx
            (TcDiag
              LIntOverflow
              1
              (orElseLoc loc mctx.mcLoc)
              "integer literal \{n} does not fit U64 (\{u64RangeText})"
              None
              None
              TcAlone)
    _ => ()
  checkFixedWidthLiterals mctx rest

-- Stage-1 Eq dispatch (EQ-DISPATCH-DESIGN.md §2.1): `==`/`/=` carry an `Eq`
-- obligation on their (unified) operand type — a verbatim mirror of
-- `recordIfaceObligation` for `+`.  We reuse the existing pendingImplObligations /
-- checkImplObligations path: a synthetic Eq obligation with a bare iface-param
-- declared type (`TyVar "a"`, typaram ["a"]) so dispatchMonosOf recovers exactly
-- the operand mono.  When it grounds to a concrete non-Eq head (a function, an
-- un-derived ADT) with no `impl Eq`, the post-inference check rejects; while still
-- a polymorphic var (an `Eq a =>` site) allConcreteHeads defers it to the caller
-- — exactly the Num behaviour.  `<`/`>`/`<=`/`>=` carry the sibling `Ord`
-- obligation via `ordCompareOp` below.  `/=` shares this seam and lowers to
-- `if eq … then False else True` at the dict layer (binopMethodApp), so it does
-- not double-report.
--
-- Gated on the PRELUDE's `Eq` being present (`builtinClassPresent BEq`, #1539): the
-- bare-HM no-prelude oracle (tc_probe / typecheck_main)
-- has no `Eq` class, so recording the obligation only when Eq exists keeps those
-- drivers byte-identical while full check_main (prelude) rejects.
eqCompareOp : DynCtx -> Mono -> Mono -> Mono
eqCompareOp dyn lt rt =
  recordIfaceObligation dyn.dcModule BEq (operandSlot dyn lt rt)
  tconBuiltin "Bool"

-- Stage-1 Ord dispatch (EQ-DISPATCH-DESIGN.md §"sibling Ord follow-up"): the four
-- ordering comparisons `<`/`>`/`<=`/`>=` carry an `Ord` obligation on their
-- (unified) operand type — a verbatim mirror of `eqCompareOp` for `==`.  Reuses the
-- same pendingImplObligations / checkImplObligations path.  `Ord` supersets `Eq`
-- (`interface Ord a requires Eq a`), so a declared `Ord a =>` constraint already
-- superclass-closes to satisfy BOTH the `<`→Ord and a sibling `==`→Eq obligation;
-- an `Eq a =>` declaration does NOT close upward, so a bare `<` under `Eq a =>` is
-- correctly rejected as needing `Ord a`.  When the operand grounds to a concrete
-- non-Ord head (a function, an un-derived ADT) with no `impl Ord`, the
-- post-inference check rejects; while still a polymorphic var it defers to the
-- caller — exactly the Eq/Num behaviour.  NO change to eval/emit: `<` still lowers
-- to `EMethodAt "lt"` at the dict layer, so runtime/emit dispatch is unchanged.
--
-- Gated on the PRELUDE's `Ord` being present (`builtinClassPresent BOrd`, #1539).
ordCompareOp : DynCtx -> Mono -> Mono -> Mono
ordCompareOp dyn lt rt =
  recordIfaceObligation dyn.dcModule BOrd (operandSlot dyn lt rt)
  tconBuiltin "Bool"

boolOp : DynCtx -> Mono -> Mono -> Mono
boolOp dyn lt rt =
  unifyIn dyn lt (tconBuiltin "Bool")
  unifyIn dyn rt (tconBuiltin "Bool")
  tconBuiltin "Bool"

consOp : DynCtx -> Mono -> Mono -> Mono
consOp dyn lt rt =
  let tailElem = freshVar dyn.dcModule ()
  noteNumlitCtx dyn.dcModule lt rt JoinCons  -- tag cons head-vs-list Num mismatch
  unifyIn dyn rt (TApp (tconBuiltin "List") tailElem)
  TApp
    (tconBuiltin "List")
    (joinValueTypes dyn JoinCons [
      (dyn.dcModule.mcLoc, lt),
      (dyn.dcModule.mcLoc, tailElem),
    ])

-- `x |> f` is `f x` spelled backwards, and the argument's syntax reaches the
-- abstraction the same way.
pipeOp : TcEnv -> Expr -> Expr -> Mono -> Mono -> Mono
pipeOp env l r lt rt =
  let res = freshVar env.teDyn.dcModule ()
  let eff = applicationRow env (EApp r l) rt lt res
  performEffect env.teDyn.dcModule env.teDyn.dcModule.mcCells.curEffect eff
  notePerformSite env eff
  res

-- g >> h : (a->b) -> (b->c) -> (a->c)  [flipped=False]
-- g << h : (a->b) -> (c->a) -> (c->b)  [flipped=True]
-- The composite takes g's own domain, qualifier included: nothing is applied
-- to g here, so there is no argument to abstract.  g's result then flows into
-- h as an ordinary argument.
composeOp : DynCtx -> Mono -> Mono -> Bool -> Mono
composeOp dyn gt ht False =
  let (a, first, b) = calleeArrow dyn gt
  let c = freshVar dyn.dcModule ()
  let second = applicationRowTyped dyn ht b c
  TFun a (joinRows (joinCellOf dyn.dcModule.mcGraph) first second) c
composeOp dyn gt ht True = composeOp dyn ht gt False

inferUnop : DynCtx -> String -> Mono -> Mono
inferUnop dyn "-" t = negateOp dyn t
inferUnop dyn "!" t = derefOp dyn t
inferUnop _dyn op _ = panic ("typecheck: unsupported unary op " ++ op)

-- #1739 half A: `!x` is Ref-DEREFERENCE, not boolean negation — `not` is the sole
-- boolean negation (it is already a prelude fn).  The unify is the same one
-- `inferValueField` does for `x.value` on a `Ref`, and deliberately so: the two
-- spellings of the `Ref` read must infer identically, since desugar-free lowering
-- sends both to an unstamped `CFieldAccess _ "value"`.  `!x` is never a record's
-- field.  Unification rather than a structural match, so it also works when the
-- receiver is still an unsolved tyvar (a param not yet pinned to its signature).
--
-- The `Bool` arm is the REQUIRED diagnostic (user, 2026-07-10).  `!aBool` is the OLD
-- boolean-not use, and left to unification it fails as a bare `Ref a vs Bool`
-- mismatch that says nothing about what changed — so the Bool shape is INTERCEPTED
-- here, before unify, and answered with a message naming `not`.
--
-- The "use `not x`" advice is in the message, not only in `help`.  ERROR-QUALITY
-- §4.5 puts actionable advice on a `help:` line, but `help` is a JSON-ONLY channel
-- here — the CLI renderer never prints it — so advice that lives only there is
-- invisible to the human this diagnostic exists for.  The did-you-mean precedent
-- does the same ("Unbound variable: greetng. Did you mean 'greeting'"), and this is
-- the wording the user specified for this bite (2026-07-10).  `help` still carries
-- the longer WHY for the structured consumers.
--
-- It returns `Bool` on that path rather than a fresh var: the operand was a Bool and
-- the author meant negation, so `Bool` is the type the surrounding expression was
-- written to expect (`if !flag then …`), and handing it back keeps ONE located error
-- instead of a cascade of downstream mismatches — the recovery shape the
-- literal-provenance arms use.
derefOp : DynCtx -> Mono -> Mono
derefOp dyn t =
  if monoIsBool (normalize t) then
    pushTypeErrorHelpFixAt
      dyn.dcModule
      TBangOnBool
      None
      bangOnBoolMsg
      bangOnBoolHelp
      None
    tconBuiltin "Bool"
  else
    refStored dyn t

-- Unary minus `-x` carries a `Num` obligation on its operand type —
-- a verbatim mirror of `numArithOp`/`recordIfaceObligation` for binary `+`/`-`/…,
-- and the reason `-"x"` is a located `No impl of Num for String` reject at
-- CHECK time rather than an eval-time `panic "unary minus on non-number"`.
-- markNumlitOpTaint keeps the same literal-provenance error framing as
-- the binary arithmetic operators (`-"x"` blames the operator, not a bare
-- literal-vs-String mismatch).
negateOp : DynCtx -> Mono -> Mono
negateOp dyn t =
  markNumlitOpTaint dyn.dcModule t
  let slot = operandSlot dyn t t
  recordIfaceObligation dyn.dcModule BNum slot
  slot

-- backtick infix `x `f` y` is just f applied to x then y
inferInfix : TcEnv -> String -> Expr -> Expr -> Mono
inferInfix env op l r =
  let ft = inferVar env op
  let lt = infer env l
  let rt = infer env r
  -- reconstruct the equivalent app spine so a hole-bearing extern fills from
  -- its FIRST arg (l) — mirror of the EApp path (v2 Stage 2b).
  let inner = EApp (EVar op) l
  let res = inferApp env (EApp inner r) (inferApp env inner ft lt) rt
  settleFieldReads env.teDyn.dcModule False
  res

-- The name an occurrence spells, whichever form marking gave it.
occurrenceName : Expr -> Option String
occurrenceName (EVar x | ERef x _ | EMethodAt x _ _ | EDictAt x _ _) = Some x
occurrenceName _ = None

-- [e] is an occurrence of [x] at the type [ty].  A name that is both a method and a
-- value of the module has two schemes, and either may be the one it was typed by.
recordOccurrenceFileBound : TcEnv -> Expr -> String -> Mono -> Unit
recordOccurrenceFileBound env e x ty =
  each
    ((Forall _ _ _ _ _ body) =>
      recordInstanceFileBound env.teDyn.dcModule e body ty)
    (occurrenceSchemes env (stripLocE e) x)

occurrenceSchemes : TcEnv -> Expr -> String -> List Scheme
occurrenceSchemes env (ERef _ (Global (i@(Ident NsCtor _ _)))) x =
  somes [spLookup (Some i) x env.teCtors]
occurrenceSchemes env _ x =
  let own = map (v => v.vsScheme) (standaloneValueBinding env x)
  somes [own, lookupVar env x]

inferVar : TcEnv -> String -> Mono
inferVar env x = inferVarId env x 0

-- #837: the id-carrying entry point.  id 0 (every non-ERef caller, e.g.
-- inferInfix) is the bare-name fallback — byte-identical to the pre-#837 path.
inferVarId : TcEnv -> String -> Int -> Mono
inferVarId env x id = match maybeStandaloneValueMono env x
  -- S4: bare value-position definer shadow → the standalone scheme.
  Some m => m
  None => inferVarPlainId env x id

-- A stamped occurrence.  A reference to a constructor reads the constructor's
-- scheme, not the value `lookupVar` prefers: a capitalised extern of the
-- runtime catalog (`extern Ref`) holds the value row of the same spelling.
inferRef : TcEnv -> String -> NameRef -> Mono
inferRef env x (Global (i@(Ident NsCtor _ _))) =
  match spLookup (Some i) x env.teCtors
    Some s => inferVarSchemeId env x 0 s
    None => unboundVarFresh env.teDyn.dcModule x
inferRef env x r = inferVarId env x (refBindingId env.teDyn.dcModule x r)

inferVarPlainId : TcEnv -> String -> Int -> Mono
inferVarPlainId env x id = match lookupBinding env x
  Some b => inferVarBindingId env x id b
  None => match lookupVar env x
    Some s => inferVarSchemeId env x id s
    None => unboundVarFresh env.teDyn.dcModule x

-- The occurrence [x] of the binding [b]: its scheme, declared row and method row
-- are all fields of the one row the environment holds for the spelling.
inferVarBindingId : TcEnv -> String -> Int -> EnvBinding -> Mono
inferVarBindingId env x id b =
  let s = b.ebValue.vsScheme
  let inst = instantiateVarTrackedDeclared env x id s b.ebValue.vsDeclared
  match b.ebMethodRow
    Some _ =>
      recordMethodObligationOwned env x s inst.mtiBody inst.mtiSubstitution None
    None =>
      recordMethodObligationGuarded
        env
        x
        s
        inst.mtiBody
        inst.mtiSubstitution
        (methodOmittedVars env.teDyn.dcModule x)

inferVarSchemeId : TcEnv -> String -> Int -> Scheme -> Mono
inferVarSchemeId env x id s = match lookupMethodRow env x
  Some _ =>
    let inst = instantiateVarTrackedWithSubst env x id s
    recordMethodObligationOwned env x s inst.mtiBody inst.mtiSubstitution None
  None =>
    let inst = instantiateVarTrackedWithSubst env x id s
    recordMethodObligationGuarded
      env
      x
      s
      inst.mtiBody
      inst.mtiSubstitution
      (methodOmittedVars env.teDyn.dcModule x)

-- The span of an application's outermost argument (Bite 3): peel any ELoc
-- wrapper on the `EApp` head, then read the argument Expr's span (an unwrapped
-- argument included).  Non-EApp shapes (never passed as `appExpr`) return None.
export
appArgLoc : Expr -> Option Loc
appArgLoc (ELoc _ e) = appArgLoc e
appArgLoc (EApp _ x) = exprSpanLoc x
appArgLoc _ = None

-- The span of a check about the application [app] itself: its own span, head
-- through last argument, or the [enclosing] construct's when that construct
-- begins with the application (at its first column, or one before it: an
-- opening bracket), so it does not start on unrelated code.
appSpanLoc : Option Loc -> Expr -> Option Loc
appSpanLoc enclosing app = match exprSpanLoc app
  None => enclosing
  Some own => if beginsWithSpan enclosing own then enclosing else Some own

-- Does [outer] start where [inner] starts, or one column before it, and reach
-- at least as far?
beginsWithSpan : Option Loc -> Loc -> Bool
beginsWithSpan (Some (Loc _ sl sc el ec)) (Loc _ isl isc iel iec) =
  sl == isl
    && isc - sc >= 0
    && isc - sc <= 1
    && (el > iel || el == iel && ec >= iec)
beginsWithSpan None _ = False

-- ── #2109: RESULT-FIRST inference against a known expected type ───────────
-- `paramVarianceGuard` (the D-2 variance gate) fires only when BOTH rows at a
-- non-covariant slot are closed, and abstains while either is still a
-- metavariable.  That is the whole lever here.  Inferring an application
-- ARGUMENT-FIRST (a `Ref` of a no-op closure: the closure's closed `<>` row is pinned into `Ref ?a`
-- before the result ever meets the declaration) presents two closed rows and
-- the safe write-side narrowing is rejected; inferring it RESULT-FIRST
-- (`Ref ?a` meets `Ref (String -> <Stdout> Unit)` while `?a` is fresh) lets
-- the declaration pin the slot, and the argument is then checked against the
-- DECLARED field type by the ordinary arrow-row rule, which accepts a purer
-- function where a more effectful one is allowed.
--
-- Why this is sound for ANY callee, not only a constructor: the guard still
-- fires exactly when the callee's result at the slot is CLOSED independently
-- of the expectation — `idr : Ref a -> Ref a` applied to an already-typed cell
-- (`alias = idr box`, the #1098 launder) unifies its result first, which pins
-- `a := String -> <Stdout> Unit`, and the argument `box : Ref (String -> <>
-- Unit)` then meets that as closed~closed and is rejected.  A callee
-- whose result slot is a metavariable cannot have aliased the cell at any
-- particular row (parametricity), so nothing but a fresh value ever reaches
-- the accepting order.  The value this admits therefore has no other alias
-- yet, which is the one condition under which narrowing at a write is safe.
--
-- Scope, deliberately narrow: the expected type must contain a non-covariant
-- slot at all (`monoHasNonCovariantSlot`), the expression must be a plain
-- application spine (no lambda-argument or shadow-head special case, which
-- keep `inferAppExpr`'s arms), and only then does the order change.  Every
-- other program is inferred in the plain order, so no diagnostic moves.
export
inferExpected : TcEnv -> Expr -> Mono -> Mono
inferExpected env (located@(ELoc l e)) expected
  | isSome (occurrenceName e) = infer env located
  | otherwise = inferExpected (envAt (Some l) env) e expected
-- A lambda meeting a known arrow takes the arrow's domains as its parameters
-- before its body is inferred, so a signed `f = p => …` sees `String @κ` the
-- way a clause `f p = …` does.
inferExpected env (ELam pats body) expected = match normalize expected
  TFun _ _ _ =>
    inferLamChecked
      (envAtIfSome (exprLoc body) env)
      (Some (normalize expected))
      pats
      body
  want => match headTyconNameMono want
    Some _ => inferLamWhereValue env pats body want
    None => infer env (ELam pats body)
inferExpected env (EListLit es) expected =
  let elem = freshVar env.teDyn.dcModule ()
  if isNonEmptyL es
    && builtAt env (TApp (tconBuiltin "List") elem) expected then
    inferListLitAt env es elem
  else
    infer env (EListLit es)
inferExpected env (EArrayLit es) expected =
  let elem = freshVar env.teDyn.dcModule ()
  if isNonEmptyL es
    && builtAt env (TApp (tconBuiltin "Array") elem) expected then
    inferArrayLitAt env es elem
  else
    infer env (EArrayLit es)
inferExpected env (EBinOp "::" h t (OpPlace decl ev)) expected =
  let elem = freshVar env.teDyn.dcModule ()
  let list = TApp (tconBuiltin "List") elem
  if builtAt env list expected then
    let dref = siteRouteCell env.teDyn.dcModule.mcGraph ev
    let ht = inferPart env h elem
    let tt = inferExpected env t list
    binopOf env ev "::" h t dref ht tt
  else
    infer env (EBinOp "::" h t (OpPlace decl ev))
-- `x |> f` is `f x`: the function is read against an arrow to [expected] and
-- the argument against the parameter that leaves, as that application's are.
inferExpected env (EBinOp "|>" x f (OpPlace decl ev)) expected
  | givesSlots expected =
    let mctx = env.teDyn.dcModule
    let arrow = TFun (freshVar mctx ()) (openRow mctx ()) expected
    let ft = inferExpected env f arrow
    let xt = pipedArgument env x ft expected
    binopOf env ev "|>" x f (siteRouteCell mctx.mcGraph ev) xt ft
  | otherwise = infer env (EBinOp "|>" x f (OpPlace decl ev))
-- A `do` block is the chain of binds it lowers to, read against [expected] as
-- that application is.  The marker on a bind's own callee is no chain.
inferExpected env (EDoOrigin l e) expected
  | isDoLoweredAndThenCalleeExpr (EDoOrigin l e) = infer env (EDoOrigin l e)
  | otherwise = inferExpected (inDoChain env l e) e expected
inferExpected env (ETuple es) expected =
  let slots = map (_ => freshVar env.teDyn.dcModule ()) es
  if builtAt env (tupleMono slots) expected then
    inferTupleAt env es slots
  else
    infer env (ETuple es)
inferExpected env (EHeadAnnot e ty) expected = inferPinnedAt env e ty expected
inferExpected env e expected
  | isArrow expected && endsInLambda e = inferTails env (Some expected) e
  | not (buildsValue e) && endsIn buildsValue e && givesSlots expected =
    inferTails env (Some expected) e
  | otherwise = inferResultFirst env e expected

-- ── A new value meets a declared qualifier (EFFECTS-SEMANTICS §4.1) ───────
-- A list, a tuple and an application build a value nothing else holds yet, so
-- the declared type chooses the type each part is stored at
-- before the parts are inferred, and each part then flows into its slot as an
-- argument flows into a parameter: a literal under `List (String @"a/*")` is
-- held to the bound by its own text.  Inferred parts first, the literal is a
-- plain `String` by the time the declared type is met, and a plain `String`
-- reaches the whole domain.
--
-- [built] is the type the new value has with its parts' types still open.  It
-- takes [expected]'s arguments only when [expected] has a slot a part meets
-- as a subtype (`givesSlots`) and the two have one head; any other pair keeps
-- the plain order, and the caller's own check reports a mismatch as it always
-- did.
builtAt : TcEnv -> Mono -> Mono -> Bool
builtAt env built expected =
  if givesSlots expected && meetsBuilt built expected then
    unifyIn env.teDyn built expected
    True
  else
    False

-- Whether a declared type has a slot that a part meets as a subtype and not
-- as the same type: one that writes a bound, or a function, whose row may
-- hold more than the part performs.  Every other declared type is met by
-- parts read first, with one answer either way.
givesSlots : Mono -> Bool
givesSlots expected = monoHasQualifier expected || monoHasArrowInSlot expected

-- The members of a list literal, each checked into [elem], the type the
-- declared list stores them at.
inferListLitAt : TcEnv -> List Expr -> Mono -> Mono
inferListLitAt env es elem =
  let produced = checkedEach env es (map (_ => elem) es)
  let joined = joinValueTypes env.teDyn JoinList produced
  storedAt env (zipL es (map snd produced)) joined
  TApp (tconBuiltin "List") joined

-- The same for an array literal.  An array's element is no covariant slot, so
-- a list's way, the joined type meeting the declared one from outside, would
-- ask the two to be one type.  The members' join flows into [elem] here, as an
-- argument into a parameter, and the array is the declared one's.
inferArrayLitAt : TcEnv -> List Expr -> Mono -> Mono
inferArrayLitAt env es elem =
  let produced = checkedEach env es (map (_ => elem) es)
  let joined = joinValueTypes env.teDyn JoinArray produced
  storedAt env (zipL es (map snd produced)) joined
  argumentInto env None elem joined
  TApp (tconBuiltin "Array") elem

-- The members of a tuple, each checked into its own slot of the declared tuple.
inferTupleAt : TcEnv -> List Expr -> List Mono -> Mono
inferTupleAt env es slots =
  let members = zipL es (map snd (checkedEach env es slots))
  each (member => storedAt env [member] (snd member)) members
  tupleMono (map snd members)

checkedEach : TcEnv -> List Expr -> List Mono -> List (Option Loc, Mono)
checkedEach env (e :: es) (slot :: slots) =
  (exprLoc e, inferPart env e slot) :: checkedEach env es slots
checkedEach _env _ _ = []

-- A part of a new value at its slot.  Only a part that builds a value itself is
-- read against the slot, which gives its own parts theirs; any other part is
-- read as it is anywhere (a lambda's parameters stay its own to infer, so a
-- lambda beside a named function still joins at the function's type).
inferPart : TcEnv -> Expr -> Mono -> Mono
inferPart env e slot =
  let actual =
    if endsIn buildsValue e then inferExpected env e slot else infer env e
  partInto env e slot actual

-- A part that shows text and has no type for it (a literal, an append) is held
-- to its slot as an argument is to a parameter, and is stored at the slot's
-- type.  A part that has a type already, or none yet, keeps it, and the new
-- value's type flows into the declared one as it does when the parts are read
-- first.
partInto : TcEnv -> Expr -> Mono -> Mono -> Mono
partInto env e slot actual = match normalize actual
  TQual _ _ | TVar _ => actual
  _ => checkedInto (inArgumentBuilt env) e slot actual

-- [env] for holding a part to its slot: a mismatch there is inside the
-- argument being built, if one is, and says which parameter that is.
inArgumentBuilt : TcEnv -> TcEnv
inArgumentBuilt env = match env.teDyn.dcBuilding
  Some (callee, domain) => { env |
    teDyn = { env.teDyn |
      dcCallee = callee,
      dcArgument = Some (PartOfArgument domain),
    },
  }
  None => env

-- Whether [e] builds a new value: a list, a cons, a tuple, or an application,
-- whose result nothing else holds yet (a pipe is an application, a `do`
-- block the one it lowers to, and a container literal the one its pin holds).
buildsValue : Expr -> Bool
buildsValue (ELoc _ inner) = buildsValue inner
buildsValue (EListLit _) = True
buildsValue (EArrayLit _) = True
buildsValue (EBinOp "::" _ _ _) = True
buildsValue (ETuple _) = True
buildsValue (EApp _ _) = True
buildsValue (EBinOp "|>" _ _ _) = True
buildsValue (EDoOrigin _ inner) = buildsValue inner
buildsValue (EHeadAnnot inner _) = buildsValue inner
-- Every other form names or computes a value that exists already.
-- lint-disable-next-line rule-walker-wildcard
buildsValue _ = False

-- An argument that builds a new value meets the qualifier its parameter
-- declares as a declared binding's right-hand side meets its own.
inferArgument : TcEnv -> Expr -> Expr -> Mono -> Mono
inferArgument env f x ft = match normalize ft
  TFun domain _ _ => inferArgumentAt env (calleeName env f) x domain
  _ => infer env x

-- The same, for the parameter type [domain] of the head [callee].
inferArgumentAt : TcEnv -> Option String -> Expr -> Mono -> Mono
inferArgumentAt env callee x domain
  | endsIn buildsValue x && givesSlots domain =
    let building = { env.teDyn | dcBuilding = Some (callee, domain) }
    inferExpected { env | teDyn = building } x domain
  | otherwise = infer env x

-- The spelling of an application's head, when it is not a body-local binder.
calleeName : TcEnv -> Expr -> Option String
calleeName env appExpr = match appSpineName appExpr
  Some name if not (lookupLocalFlag env name) => Some name
  _ => None

-- A constructor or a function applied to [args], read against [expected].  An
-- argument stored at one of the parameters of the type the application builds
-- is read against the type [expected] gives that parameter (`slotFor`) and
-- judged as a part is; any other argument is read against the type declared
-- for it, with each parameter in that type at what [expected] gives it
-- (`atSlots`): a field `List a` is read as the list [expected] says it is,
-- whichever argument would have fixed `a` first.
inferBuiltAt : TcEnv -> Expr -> List Expr -> Mono -> Mono
inferBuiltAt env hd args expected =
  let ft = infer env hd
  let built = match resultAfterArrows (listLen args) ft
    Some res if meetsBuilt res expected => Some res
    _ => None
  snd (fold (builtArgument env built expected) (hd, ft) args)

-- One more argument of an application read against [expected]: the
-- application so far and its type, before and after.  Only an argument stored
-- at a type parameter has a slot.  A lambda is read against its parameter's
-- type with the arguments before it applied, which may alone type its
-- parameter, and returns at what [expected] gives (`returningAtSlots`); any
-- other argument without a slot is read as `inferAppExpr` reads one.
builtArgument : TcEnv ->
  Option Mono ->
  Mono ->
  (Expr, Mono) ->
  Expr ->
  (Expr, Mono)
builtArgument env built expected (appSoFar, ft) x =
  let dom = funDomain env.teDyn.dcModule (normalize ft)
  let res = match (lamUnderLoc x, parameterSlot dom built expected)
    (Some (loc, pats, body), _) =>
      let want = returningAtSlots built expected dom
      let xt = inferLamChecked (envAtIfSome loc env) (Some want) pats body
      inferApp env (EApp appSoFar x) ft xt
    (None, Some slot) => inferCall env appSoFar x ft (inferPart env x slot)
    (None, None) =>
      let declared = match built
        Some res => atSlots res expected dom
        None => dom
      inferCall
        env
        appSoFar
        x
        ft
        (inferArgumentAt env (calleeName env appSoFar) x declared)
  settleFieldReads env.teDyn.dcModule False
  (EApp appSoFar x, res)

-- The argument of a pipe into a function of type [ft], read as the one
-- argument of that application is (`builtArgument`).
pipedArgument : TcEnv -> Expr -> Mono -> Mono -> Mono
pipedArgument env x ft expected = match normalize ft
  TFun dom _ res if meetsBuilt
    res
    expected => match parameterSlot dom (Some res) expected
    Some slot => inferPart env x slot
    None => inferArgumentAt env None x (atSlots res expected dom)
  _ => infer env x

-- Whether [res], the type an application builds, can be read against
-- [expected]: the two have one head, [res] is still a parameter, or both are
-- functions whose results can.
meetsBuilt : Mono -> Mono -> Bool
meetsBuilt res expected = match (normalize res, normalize expected)
  (TFun _ _ a, TFun _ _ b) => meetsBuilt a b
  _ =>
    (isSome (headTyconNameMono expected) || isApplied expected)
      && not (spineHeadsClash res expected)

-- A type applied to an argument, whatever its head: `f a` with `f` still open.
isApplied : Mono -> Bool
isApplied t = match normalize t
  TApp _ _ => True
  _ => False

-- [dom], the type of a parameter that is a function, with the type it returns
-- read at what [expected] gives each parameter of the type the application
-- builds (`atSlots`): the lambda passed for it returns a value the application
-- stores there.  A parameter that is itself one of those parameters stays
-- open, so the lambda keeps parameters of its own and joins a named function
-- stored beside it.
returningAtSlots : Option Mono -> Mono -> Mono -> Mono
returningAtSlots None _ dom = dom
returningAtSlots (Some res) expected dom = match normalize dom
  TFun a row b => TFun a row (returning b)
  _ => dom
  where
    returning t = match normalize t
      TFun a row b => TFun a row (returning b)
      other => atSlots res expected other

-- The type [expected] gives a constructor's parameter [dom], when [dom] is
-- still one of the parameters of the type the constructor builds.
parameterSlot : Mono -> Option Mono -> Mono -> Option Mono
parameterSlot dom built expected = match (normalize dom, built)
  (TVar cell, Some res) => slotFor (tyvarId cell) res expected
  _ => None

-- An expression whose value is one of its parts' (EFFECTS-SEMANTICS §4.1): a
-- lambda among them meets [want], the arrow the whole expression is written
-- against.  Any other part has its own type, which the whole expression's check
-- relates to [want].
inferTails : TcEnv -> Option Mono -> Expr -> Mono
inferTails env None e = infer env e
inferTails env want (located@(ELoc l e))
  | isSome (occurrenceName e) = infer env located
  | otherwise = inferTails (envAt (Some l) env) want e
inferTails env (Some want) (ELam pats body) =
  inferExpected env (ELam pats body) want
inferTails env want (EIf c t e) = inferIf env want c t e
inferTails env want (EMatch scrut arms) = inferMatch env want scrut arms
inferTails env want (ELet _ isFun pat e1 e2) = inferLet env want isFun pat e1 e2
inferTails env want (ELetGroup binds body) = inferLetGroup env want binds body
inferTails env want (EBlock stmts) = inferBlock env want stmts
inferTails env (Some want) e
  | buildsValue e && givesSlots want = inferExpected env e want
inferTails env _ e = infer env e

endsInLambda : Expr -> Bool
endsInLambda e = endsIn isLambda e

isLambda : Expr -> Bool
isLambda (ELam _ _) = True
-- Every other form is not one.
-- lint-disable-next-line rule-walker-wildcard
isLambda _ = False

-- Whether one of the parts whose value [e] takes satisfies [leaf].
endsIn : (Expr -> Bool) -> Expr -> Bool
endsIn leaf (ELoc _ e) = endsIn leaf e
endsIn leaf (EIf _ t e) = endsIn leaf t || endsIn leaf e
endsIn leaf (EMatch _ arms) = anyList ((Arm _ _ body) => endsIn leaf body) arms
endsIn leaf (ELet _ _ _ _ body) = endsIn leaf body
endsIn leaf (ELetGroup _ body) = endsIn leaf body
endsIn leaf (EBlock stmts) = match last stmts
  Some (DoExpr e) => endsIn leaf e
  _ => False
-- Every other form is a value of its own, not one of its parts'.
endsIn leaf e = leaf e

isArrow : Mono -> Bool
isArrow t = match normalize t
  TFun _ _ _ => True
  _ => False

inferResultFirst : TcEnv -> Expr -> Mono -> Mono
inferResultFirst env e expected =
  -- The order only matters when an ARROW ROW sits inside a type-constructor
  -- slot (that is the only thing the variance gate compares), so a purely
  -- structural pre-check (`monoHasArrowInSlot`) runs first; the polarity
  -- table (a list, scanned per lookup) is consulted only for the rare
  -- expected types that have such a slot.  Measured: the unconditional table
  -- walk per signed clause cost ~1% Ir on hello-world `check`.
  if monoHasArrowInSlot expected
    && monoHasNonCovariantSlot
      env.teDyn.dcModule
      expected then match appSpineExpr e
    (hd, args) =>
      if isEmptyL args || not (plainAppHead hd) then
        infer env e
      else
        inferAppResultFirst env hd args expected
  else match appSpineExpr e
    (hd, args) =>
      if isNonEmptyL args && givesSlots expected then
        inferBuiltAt env hd args expected
      else
        infer env e

-- The lambda stands where the type expected has a concrete head that is no
-- arrow, so the two cannot meet.  It is reported as what it is, a lambda where
-- no function is expected, and not as the pair of types `unify` would print
-- (`a -> b -> T vs U`), which does not say which side the lambda is.  This is
-- the twin of `inferAppNotFunction`, which reports a non-function that is
-- applied.  The lambda is still inferred, for the errors inside it, and the
-- expected type is the result, so the pair is not reported a second time.
inferLamWhereValue : TcEnv -> List Pat -> Expr -> Mono -> Mono
inferLamWhereValue env pats body want =
  let mctx = env.teDyn.dcModule
  let msg =
    lambdaWhereValueMsg
      (plainParameters pats)
      (listLen pats)
      (ppTypeHere mctx want)
  match callMeantHelp env pats
    Some help =>
      pushTypeErrorHelpFixAt mctx TTypeMismatch mctx.mcLoc msg help None
    None => pushTypeError mctx TTypeMismatch msg
  let _ = inferLam env pats body
  want

-- The names of [pats] when each of them is a plain name.
plainParameters : List Pat -> Option (List String)
plainParameters [] = Some []
plainParameters ((PVar x _ _) :: rest) = map (x :: _) (plainParameters rest)
plainParameters _ = None

-- A lambda whose first parameter is spelled as a function in scope, with more
-- parameters after it, reads as a call of that function written without the
-- parentheses its lambda argument needs.
callMeantHelp : TcEnv -> List Pat -> Option String
callMeantHelp env ((PVar f _ _) :: rest) = match (
  map functionScheme (lookupVar env f),
  plainParameters rest,
)
  (Some True, Some (p :: ps)) => Some (lambdaCallMeantHelp f (p :: ps))
  _ => None
callMeantHelp _ _ = None

functionScheme : Scheme -> Bool
functionScheme s = match normalize (schemeMono s)
  TFun _ _ _ => True
  _ => False

-- the application spine of [e]: its head and its arguments in order, looking
-- through the location wrappers that sit between one application node and
-- the next.  A non-application returns itself with no arguments.
appSpineExpr : Expr -> (Expr, List Expr)
appSpineExpr e = appSpineExprGo e []

-- Outermost node first, so each argument is prepended as it is met and the list
-- is already in application order.
appSpineExprGo : Expr -> List Expr -> (Expr, List Expr)
appSpineExprGo (EApp f x) args = appSpineExprGo f (x :: args)
appSpineExprGo (ELoc _ (EApp f x)) args = appSpineExprGo (EApp f x) args
appSpineExprGo e args = (e, args)

-- a head `inferAppExpr` would take through its plain arm: an ordinary variable
-- or a dictionary reference.  Anything else keeps the argument-first order.
plainAppHead : Expr -> Bool
plainAppHead (ELoc _ inner) = plainAppHead inner
plainAppHead (EVar _) = True
plainAppHead (ERef _ _) = True
plainAppHead (EDictAt _ _ _) = True
plainAppHead _ = False

-- the arrows of [ft] peeled [n] deep, then the result flows into [expected]
-- BEFORE any argument is looked at; each argument is then inferred against
-- the (now pinned) domain and applied through the ordinary `inferApp`, so the
-- effect bookkeeping and every diagnostic of the plain path are unchanged.
-- A callee with fewer than [n] arrows skips the pre-unification (the arity
-- error surfaces from `inferApp`).
--
-- The result flows as the application's value will (`unifyInto`), and is not
-- made equal: a type variable of the result under a non-covariant slot
-- (`Ref a` at `Ref (Int -> <Stdout> Int)`) is pinned either way, and a result
-- that has its type already (`mk ()` for `mk : Unit -> (Int -> Int, Ref Int)`
-- at `(Int -> <Stdout> Int, Ref Int)`) meets a covariant slot as a subtype.
inferAppResultFirst : TcEnv -> Expr -> List Expr -> Mono -> Mono
inferAppResultFirst env hd args expected =
  let ft = infer env hd
  match resultAfterArrows (listLen args) ft
    Some res => unifyIntoOrd env.teDyn False True expected res
    None => ()
  let res = inferAppArgsAgainst env hd ft args
  settleFieldReads env.teDyn.dcModule False
  res

inferAppArgsAgainst : TcEnv -> Expr -> Mono -> List Expr -> Mono
inferAppArgsAgainst _env _ ft [] = ft
inferAppArgsAgainst env appSoFar ft (x :: rest) =
  let xt = argumentAgainst env x (funDomain env.teDyn.dcModule (normalize ft))
  let res = inferCall env appSoFar x ft xt
  inferAppArgsAgainst env (EApp appSoFar x) res rest

-- An argument read against its parameter's type [dom].
argumentAgainst : TcEnv -> Expr -> Mono -> Mono
argumentAgainst env x dom = match lamUnderLoc x
  Some (loc, pats, body) =>
    inferLamChecked (envAtIfSome loc env) (Some dom) pats body
  None => inferExpected env x dom

inferAppExpr : TcEnv -> Expr -> Expr -> Mono
inferAppExpr env f x = match lamUnderLoc x
  Some (loc, pats, body) =>
    let ft = infer env f
    -- ft is `(lamType) -> result`; its FIRST domain is the lambda's expected
    -- type.  Peel that, then peel the lambda type itself for its per-param types.
    let lamExpected = funDomain env.teDyn.dcModule (normalize ft)
    let xt = inferLamChecked (envAtIfSome loc env) (Some lamExpected) pats body
    let res = inferApp env (EApp f x) ft xt
    settleFieldReads env.teDyn.dcModule False
    res
  None =>
    let ft = infer env f
    let xt = inferArgument env f x ft
    let res = inferCall env f x ft xt
    -- An argument fixes what an earlier one left open: the receiver of a field
    -- read inside a lambda takes its type from the list the lambda is mapped over.
    settleFieldReads env.teDyn.dcModule False
    res

-- `f x`, where [x] may be the tuple of a call written `f(a, b)`.  A domain that is no
-- tuple meets it here, and that mismatch carries the hint; the result is then
-- explained.  A domain that takes any type accepts it, and the hint is kept for an
-- error on the residual type.
inferCall : TcEnv -> Expr -> Expr -> Mono -> Mono -> Mono
inferCall env f x ft xt = match tupleCallShapeHint f x ft
  None => inferApp env (EApp f x) ft xt
  Some (help, fix) =>
    let mctx = env.teDyn.dcModule
    let hinted =
      { env | teDyn = { env.teDyn | dcTupleCall = Some (help, fix) } }
    let (erred, res) = erredDuring mctx (_ => inferApp hinted (EApp f x) ft xt)
    if erred then
      let explained = freshVar mctx ()
      poisonMismatchVars mctx explained explained
      explained
    else
      mctx.mcCells.tupleCallCandidates :=
        (res, help, fix) :: mctx.mcCells.tupleCallCandidates.value
      res

-- A lambda under its location wrappers, with the innermost location, its
-- parameters and its body.  A parenthesised lambda is under two: the atom's
-- and the lambda's own.  Any other argument takes the ordinary path.
lamUnderLoc : Expr -> Option (Option Loc, List Pat, Expr)
lamUnderLoc (ELam pats body) = Some (None, pats, body)
lamUnderLoc (ELoc l (ELam pats body)) = Some (Some l, pats, body)
lamUnderLoc (ELoc _ (inner@(ELoc _ _))) = lamUnderLoc inner
lamUnderLoc _ = None

-- the function's first parameter type (the lambda's expected type), or a fresh
-- var when `ft` is not yet a concrete arrow (then nothing is pushed; the trailing
-- `unify ft (TFun xt …)` reconciles).
funDomain : ModuleCtx -> Mono -> Mono
funDomain _mctx (TFun a _ _) = a
funDomain mctx _ = freshVar mctx ()

-- like inferLam, but checked against the arrow [expected] it flows into, when
-- one is known: each lambda param is unified with the corresponding expected
-- param type right after inferPat — so the body and the hover side-channel see
-- the expected type, not a bare fresh var — and the body flows into the
-- expected result (`checkedInto`).
inferLamChecked : TcEnv -> Option Mono -> List Pat -> Expr -> Mono
inferLamChecked env expected pats body =
  fst (inferBindingChecked True env expected pats body)

-- [judge] says the patterns are a lambda's own; a method clause's patterns are
-- one row of its method's clauses, which are judged together.
export
inferBindingChecked : Bool ->
  TcEnv ->
  Option Mono ->
  List Pat ->
  Expr ->
  (Mono, EffRow)
inferBindingChecked judge outer expected pats body =
  let env = inBodyOf pats body outer
  let lits = takePatLits env.teDyn.dcModule ()
  let pr = inferPats env pats
  let arity = listLen pats
  let params = match expected
    Some want => bindParams env pats (fst pr) (expectedParamTypes want arity)
    None => fst pr
  let scope =
    openExistentialScope
      env.teDyn.dcModule
      (takeOpenedExistentials env.teDyn.dcModule ())
  settlePatLits env.teDyn None lits
  if judge then checkBinderPats env params pats
  let (bodyTy, bodyEff) = captureEffects
    env.teDyn.dcModule.mcCells.curEffect
    (joinCellOf env.teDyn.dcModule.mcGraph)
    (_ =>
      let bodyEnv = extendPatVars env pats (snd pr)
      match expected
        Some want => match resultAfterArrows arity want
          Some result => inferChecked bodyEnv body result
          None => infer bodyEnv body
        None => infer bodyEnv body)
  closeExistentialScope env.teDyn.dcModule scope bodyTy (exprLoc body)
  let force = if isEmptyL pats then bodyEff else pureRow
  -- closure construction is pure; only the source body's final application runs it
  let own = bodyArrows params bodyEff bodyTy
  recordClauseFileBound env.teDyn.dcModule body arity (optionOr own expected)
  (own, force)

-- #894: is `appExpr`'s own callee EXACTLY the synthesized `andThen` `lowerDo` builds
-- for a `do`-bind (`callAndThen`, `compiler/frontend/desugar.mdk`)?  A STRUCTURAL
-- check off the one node `inferApp` was called for, with no ambient/dynamic flag: a
-- callee-name + do-origin-context test would also light up on a user's own explicit
-- `andThen` call nested inside a do-bind's scrutinee (`x <- andThen b f`), which is
-- neither `lowerDo`'s callee nor wants the `let`-instead-of-`<-` advice.
-- `callAndThen` tags ONLY the callee it itself constructs, so no user-authored
-- `andThen` occurrence can carry this wrapper.
isDoLoweredAndThenCallee : Expr -> Bool
isDoLoweredAndThenCallee (EApp callee _) = isDoLoweredAndThenCalleeExpr callee
isDoLoweredAndThenCallee _ = False

isDoLoweredAndThenCalleeExpr : Expr -> Bool
isDoLoweredAndThenCalleeExpr (ELoc _ e) = isDoLoweredAndThenCalleeExpr e
-- `lowerDo` spells the callee through the prelude alias, which inference keeps
-- until it is done.  `defer` blocks (#824) lower through the same `callAndThen`
-- with `deferThen` as the bind method, so they get the same tailored reframing.
isDoLoweredAndThenCalleeExpr (EDoOrigin _ (EVar x)) = isDoBindMethod x
-- A stamped callee is an `ERef`; one the stamp does not hold stays the `EVar`
-- `lowerDo` spelled.  Both arms are live.
isDoLoweredAndThenCalleeExpr (EDoOrigin _ (ERef x _)) = isDoBindMethod x
-- #2705: the mark pass runs on every driver before inference, and `andThen` /
-- `deferThen` are interface methods, so `lowerDo`'s callee reaches `inferApp` as
-- the marked occurrence shape; the wrapper is the same.
isDoLoweredAndThenCalleeExpr (EDoOrigin _ (EMethodAt x _ _)) = isDoBindMethod x
isDoLoweredAndThenCalleeExpr (EDoOrigin _ (EDictAt x _ _)) = isDoBindMethod x
isDoLoweredAndThenCalleeExpr _ = False

isDoBindMethod : String -> Bool
isDoBindMethod x =
  isPreludeSpelling "andThen" x || isPreludeSpelling "deferThen" x

-- the elements of a tuple-literal argument (through the transparent ELoc wrapper).
tupleArgElems : Expr -> Option (List Expr)
tupleArgElems (ELoc _ e) = tupleArgElems e
tupleArgElems (ETuple es) = Some es
tupleArgElems _ = None

-- source span covering the whole `name(args)` call: callee start → tuple end.
tupleCallSpanLoc : Expr -> Expr -> Option Loc
tupleCallSpanLoc f x = match (exprLoc f, exprLoc x)
  (Some (Loc file sl sc _ _), Some (Loc _ _ _ el ec)) =>
    Some (Loc file sl sc el ec)
  _ => None

-- build the (help, optional fix) for a detected tuple-call.  The help names the
-- rule (Medaka calls with spaces, `(…)` is a tuple) and gives the exact rewrite;
-- when every element renders, a machine-applicable `fix` rewrites `add(1, 2)` →
-- `add 1 2` verbatim.  ERROR-QUALITY: located (caller sets loc), names the issue,
-- actionable fix, carries a code (T-NO-IMPL / T-TYPE-MISMATCH at the surface site).
buildTupleCallHint : String ->
  List Expr ->
  Expr ->
  Expr ->
  (String, Option (Loc, String))
buildTupleCallHint name es f x = match renderCallArgs es
  Some parts =>
    let argsCsv = joinWith ", " parts
    let argsSpaced = joinWith " " parts
    let spread = "\{name} \{argsSpaced}"
    let help =
      "Medaka calls functions with spaces, not parentheses: `\{name}(\{argsCsv})` passes the single tuple `(\{argsCsv})`; did you mean `\{spread}`?"
    let fix = map (span => (span, spread)) (tupleCallSpanLoc f x)
    (help, fix)
  None =>
    let n = listLen es
    let help =
      "Medaka calls functions with spaces, not parentheses: `\{name}(...)` passes one \{intToString n}-tuple, not \{intToString n} arguments; separate them with spaces, as in `\{name} x y`"
    (help, None)

-- detect the tuple-call shape on the PRISTINE ft (before inferApp) and return the
-- (help, fix) to record against the residual result type, else None.  Fires only
-- when the argument is a tuple literal of arity N ≥ 2, the callee takes N arguments,
-- or more and its first param is of a known type (one that takes any type accepts the
-- tuple), and its first param is not itself an N-tuple (the genuine tuple-arg case),
-- and the callee is a named spine.
tupleCallShapeHint : Expr ->
  Expr ->
  Mono ->
  Option (String, Option (Loc, String))
tupleCallShapeHint f x ft = do
  es <- tupleArgElems x
  let n = listLen es
  let arity = funArity ft
  if n < 2 || arity < n then
    None
  else if arity > n && isNone (domainHeadName ft) then
    None
  else if domainIsTupleOfArity ft n then
    None
  else
    map (name => buildTupleCallHint name es f x) (appSpineName f)

-- The type constructor of [ft]'s first parameter, when it is known.
domainHeadName : Mono -> Option String
domainHeadName ft = match normalize ft
  TFun dom _ _ => headTyconNameMono dom
  _ => None

-- True iff the head variable of [ft]'s next parameter (`m` in `m a`) is
-- constrained by a recorded `Thenable` obligation, read off the module's call
-- obligation channel.  Only the diagnostic path asks, so the whole-channel read
-- is paid once per rejected application.
containerParamIsThenable : TcEnv -> Mono -> Bool
containerParamIsThenable env ft = match normalize ft
  TFun dom _ _ => match normalize dom
    TApp h _ =>
      let ids = monoUnboundIds h
      let thenableIds =
        flatMap
          (o =>
            if o.pred.iface.irName == "Thenable" then
              flatMap monoUnboundIds o.pred.args
            else
              [])
          (callUOblsWindow env.teDyn.dcModule 0)
      anyList (i => containsI i thenableIds) ids
    _ => False
  _ => False

inferApp : TcEnv -> Expr -> Mono -> Mono -> Mono
inferApp env appExpr ft xt =
  let r = freshVar env.teDyn.dcModule ()
  -- If the callee normalizes to a concrete NON-arrow head (a known type
  -- constructor like `Int`/`List Int`, never a tyvar or an arrow), applying it
  -- is genuinely impossible.  Emit a context-aware `T-NOT-A-FUNCTION` instead of
  -- letting `unify ft (TFun …)` render a leaked `Int vs a -> b` mismatch, and
  -- poison the fresh result var so no secondary obligation cascade fires (reuses
  -- the poisoned-var set).  Fires ONLY on a ground non-arrow head: a real
  -- function (`TFun`) or an as-yet-unresolved var (`TVar`) is unaffected.
  match headTyconNameMono ft
    Some _ => inferAppNotFunction env.teDyn.dcModule appExpr ft xt r
    None => match containerParamScalarArg ft xt
      Some scalarTy =>
        -- Batch B #6: container-consuming HOF handed a scalar.  Reframe here
        -- (callee name + arg loc in scope) instead of letting the generic sink
        -- leak `a b vs String`.  Skip the unify (it would push the leaked
        -- mismatch as a SECOND diagnostic) and poison `r` to suppress cascade.
        --
        -- #894: the SAME shape also fires when this application is a `do`-lowered
        -- `andThen` call (`x <- b` / a bare statement line — `lowerDo`,
        -- `compiler/frontend/desugar.mdk`) whose bound value isn't monadic. That
        -- is not "pass a List or Array" — it is "use `let`, not `<-`". Detected
        -- by AST SHAPE off `appExpr`'s own callee (`isDoLoweredAndThenCallee`,
        -- `callAndThen` tags exactly its synthesized callee), NOT by name +
        -- the do-origin context: a name+ambient-state heuristic false-positives on a
        -- user's OWN explicit `andThen` call nested inside a do-bind's scrutinee
        -- (`x <- andThen b f`).  The shape check can't: the wrapper is only ever
        -- placed on the exact node `lowerDo` builds.
        let isDoBind = isDoLoweredAndThenCallee appExpr
        let isUnitDo = isDoBind && scalarTy == "Unit"
        let isDeferred = isDoBind && doChainIsDeferred appExpr
        let isThenable = containerParamIsThenable env ft
        let msg =
          if isDoBind then
            doBindArgMsg isDeferred scalarTy
          else if isThenable then
            thenableArgMsg (appSpineName appExpr) scalarTy
          else
            containerArgMsg (appSpineName appExpr) scalarTy
        let hint =
          if isDoBind then
            doBindArgHint isDeferred scalarTy
          else if isThenable then
            thenableArgHint scalarTy
          else
            containerArgHint (appSpineName appExpr) scalarTy
        if isUnitDo && doUnitAlready env.teDyn then
          noteTypeErrorDetected env.teDyn.dcModule ()
        else
          pushTypeErrorHelpFixAt
            env.teDyn.dcModule
            TTypeMismatch
            (orElseLoc (appArgLoc appExpr) env.teDyn.dcModule.mcLoc)
            msg
            hint
            None
        if isUnitDo then
          each (doCtx => doCtx.doUnitReported := True) env.teDyn.dcDo
        -- Poison the container tyvar + element vars (in ft) exactly as the generic
        -- unify sink would (`monoUnboundIds a ++ b`), so the dangling `Mappable f`
        -- obligation sees a poisoned var and suppresses its own cascade.
        poisonMismatchVars env.teDyn.dcModule ft xt
        poisonMismatchVars env.teDyn.dcModule r r
        r
      None =>
        -- Type-error span (Bite 3, fork 3 = ARGUMENT): a wrong-arg-type
        -- mismatch is located at the argument expression rather than the
        -- callee, so `len 5` (len : String -> Int) squiggles the `5`.
        let at = envAtIfSome (appArgLoc appExpr) env
        -- The argument flows INTO the callee's domain, so a closed~closed row
        -- pair there is checked directionally (`unifyInto`): a purer argument in
        -- an effect-allowing slot is accepted, the reverse is not.  A callee whose
        -- type is still a variable has no domain to direct against yet.
        let eff = applicationRow at appExpr ft xt r
        performEffect at.teDyn.dcModule at.teDyn.dcModule.mcCells.curEffect eff
        notePerformSite env eff
        r

-- [dyn] is at the bind a `do` statement lowers to, whose span its goals are posed at.
noteDoStatement : DynCtx -> Unit
noteDoStatement dyn = match (dyn.dcModule.mcLoc, dyn.dcDo)
  (Some at, Some block) => noteExprPart dyn.dcModule at block.doLoc
  _ => ()

-- A `do` block of `Unit` statements is one mistake, the `do`, however many it holds.
doUnitAlready : DynCtx -> Bool
doUnitAlready dyn = match dyn.dcDo
  Some doCtx => !doCtx.doUnitReported
  None => False

-- The argument flows into the callee's domain.  A qualified domain also
-- receives the argument's abstraction as a lower bound of its authority: this
-- is the one route by which an argument determines an effect's parameter,
-- whatever the callee's name, position or implementation.
argumentInto : TcEnv -> Option Expr -> Mono -> Mono -> Unit
argumentInto env arg dom xt = argumentIntoOrd False env arg dom xt

-- [valueFirst] is only the operand order a plain type mismatch names the two
-- sides in: a call argument names the slot first, a supplied record field the
-- value first, as their `unify`s did.
argumentIntoOrd : Bool -> TcEnv -> Option Expr -> Mono -> Mono -> Unit
argumentIntoOrd valueFirst env arg dom xt =
  match arg
    Some e => recordValueFileBound env.teDyn.dcModule e dom xt
    None => ()
  match normalize dom
    TQual d q =>
      unknownAtSlot env.teDyn xt d q
      -- A value of another type is reported as that, and has no authority to
      -- hold to the slot's.
      let (mistyped, _) = erredDuring env.teDyn.dcModule (_ =>
        unifyIntoOrd env.teDyn valueFirst True d xt)
      if not mistyped then
        wantSlotAuthority
          env.teDyn.dcModule
          xt
          (argumentAuthority
            (fieldTypeOf env.teDyn)
            env
            (authDomainTop q)
            arg
            xt)
          q
    _ => unifyIntoOrd env.teDyn valueFirst True dom xt

-- The same judgment for an expression that flows into a declared type rather
-- than a parameter: a signed body into its result, a lambda or method body into
-- the arrow it is checked against. A qualified declared type bounds the
-- expression's abstraction, and the expression then has the declared type, so
-- every use reads the declared qualifier. Any other declared type is left to
-- the caller's own directed check, and [actual] is returned unchanged.
checkedInto : TcEnv -> Expr -> Mono -> Mono -> Mono
checkedInto env e expected actual =
  recordValueFileBound env.teDyn.dcModule e expected actual
  match normalize expected
    TQual _ _ =>
      argumentInto (envAtIfSome (exprLoc e) env) (Some e) expected actual
      expected
    _ => actual

-- The body [e] of a signed binding, a method or a lambda, inferred against the type
-- [expected] its arrow declares for it and checked into that type.
inferChecked : TcEnv -> Expr -> Mono -> Mono
inferChecked env e expected =
  checkedInto env e expected (inferExpected env e expected)

-- The argument node of an application, when the callee's syntax is an
-- application at all; every other node is not one and has no argument to
-- abstract (the catch-all is the projection's negative answer, not an
-- unhandled constructor).
appArgExpr : Expr -> Option Expr
appArgExpr (ELoc _ e) = appArgExpr e
appArgExpr (EApp _ x) = Some x
appArgExpr _ = None

-- The function node, by the same reading.
appCalleeExpr : Expr -> Option Expr
appCalleeExpr (ELoc _ e) = appCalleeExpr e
appCalleeExpr (EApp f _) = Some f
appCalleeExpr _ = None

-- All callable eliminations recover the selected arrow's row unchanged.
-- Inference introduces a new row only while the callee's shape is unknown.
-- The caller decides whether invocation happens now or in a composed closure.
applicationRow : TcEnv -> Expr -> Mono -> Mono -> Mono -> EffRow
applicationRow env appExpr ft xt result = match normalize ft
  TFun dom row res =>
    let calleeDyn = { env.teDyn | dcCallee = calleeName env appExpr }
    let argEnv = { env |
      teDyn = { calleeDyn | dcArgument = Some (WholeArgument appExpr dom xt) },
    }
    argumentInto argEnv (appArgExpr appExpr) dom xt
    bindFrom calleeDyn result res
    recordCalleeBound env appExpr row
    row
  _ =>
    let unknown = openRow env.teDyn.dcModule ()
    unifyIn env.teDyn ft (TFun xt unknown result)
    recordCalleeBound env appExpr unknown
    unknown

recordCalleeBound : TcEnv -> Expr -> EffRow -> Unit
recordCalleeBound env appExpr row
  | not (rowMayBoundCall row) = ()
  | otherwise =
    each
      (callee =>
        recordCallFileBound
          env.teDyn.dcModule
          env.teDyn.dcForcing
          env.teDyn.dcBody
          callee
          row)
      (appCalleeExpr appExpr)

-- The context of a function's body [body].  A body with no parameters is
-- evaluated where it stands.
inBodyOf : List Pat -> Expr -> TcEnv -> TcEnv
inBodyOf [] _ env = env
inBodyOf _ body env =
  let dyn = env.teDyn
  { env | teDyn = { dyn | dcForcing = False, dcBody = Some body } }

-- The applied head is a ground non-function.  If the spine over-applies
-- a named function (callee name known AND at least one arg was consumed before
-- the type went non-arrow) use the arity-aware wording; otherwise fall back to
-- naming the non-function type.  No parameter will ever say what the argument's open
-- variables are, and no result what `r` is, so the error explains both.
inferAppNotFunction : ModuleCtx -> Expr -> Mono -> Mono -> Mono -> Mono
inferAppNotFunction mctx appExpr ft xt r =
  let applied = appSpineArgCount appExpr
  let takes = applied - 1
  -- Reported at the application, not at a construct around it.
  let loc = appSpanLoc mctx.mcLoc appExpr
  match map calleeSpelling (appSpineName appExpr)
    Some name =>
      if takes >= 1 then
        pushTypeError
          (mctxAt loc mctx)
          TNotAFunction
          (overAppliedMsg name takes applied)
      else
        pushTypeErrorHelpFixAt
          mctx
          TNotAFunction
          loc
          (notAFunctionMsgFor (Some name) (ppTypeHere mctx ft))
          (wordOperatorOf appExpr
            |> optionOrElse (_ => notAFunctionHint (Some name)))
          None
    None =>
      pushTypeErrorHelpFixAt
        mctx
        TNotAFunction
        loc
        (notAFunctionMsg (ppTypeHere mctx ft))
        (wordOperatorOf appExpr |> optionOrElse (_ => notAFunctionHint None))
        None
  poisonMismatchVars mctx r xt
  r

-- The help for `a and b`, which is `a` applied to the function `and`.
wordOperatorOf : Expr -> Option String
wordOperatorOf app = match stripLocE app
  EApp f x => match stripLocE x
    EVar name => orElseOpt (wordOperatorHint name) (wordOperatorOf f)
    _ => wordOperatorOf f
  _ => None

inferLam : TcEnv -> List Pat -> Expr -> Mono
inferLam env pats body =
  -- What a pattern has no place for is located at this lambda's body.
  inferLamChecked (envAtIfSome (exprLoc body) env) None pats body

inferLet : TcEnv -> Option Mono -> Bool -> Pat -> Expr -> Expr -> Mono
inferLet env want isFun pat e1 e2
  | isFun = match pat
    PVar x xloc bid => inferRecLet env want x (Some xloc) bid e1 e2  -- #866: binder loc for the pin note
    _ => inferLetSimple env want pat e1 e2
  | otherwise = inferLetSimple env want pat e1 e2

-- Self-recursive inline `let` binding (mirrors blockRecLet + the oracle is_fun
-- arm): placeholder pre-bind, infer body, unify, generalize through the body.
inferRecLet : TcEnv ->
  Option Mono ->
  String ->
  Option Loc ->
  BinderId ->
  Expr ->
  Expr ->
  Mono
inferRecLet outer want x xloc bid e1 e2 =
  -- Located at the right-hand side, as `inferLetSimple`.
  let env = envAtIfSome (exprSpanLoc e1) outer
  checkRecBindNonFunction env.teDyn.dcModule x e1  -- #799
  enterLevel env.teDyn.dcModule ()
  let oblN0 = wMark env.teDyn.dcModule.mcCells.implObls
  let callN0 = wMark env.teDyn.dcModule.mcCells.obls
  let dictN0 = goalsMark env.teDyn.dcModule.mcGraph ()
  let lscope = openLocalScopeIf env.teDyn.dcModule x
  let (t1, residuals) = inferRecursiveValue env x e1
  closeLocalScope env.teDyn.dcModule lscope
  exitLevel env.teDyn.dcModule ()
  let sch =
    genLocalBinding
      env.teDyn
      GoalMarks { gmGoals = dictN0, gmObls = oblN0, gmCalls = callN0 }
      (residualsOf 0 residuals)
      True
      t1  -- #866
  let context = registerLocalScheme env.teDyn.dcModule x sch oblN0 callN0 dictN0
  recordLocalBind env.teDyn.dcModule x xloc bid t1 context
  registerLocalAbsIf
    env.teDyn.dcModule
    x
    lscope
    sch
    (localAbsSlots env.teDyn.dcModule oblN0 callN0)
  inferTails
    (envAt
      outer.teDyn.dcModule.mcLoc
      (seedAlphaLets (extendLocalVar env x sch) x e1))
    want
    e2  -- WS-2: α scope-seed

-- Recursive local bindings are strict. Their initializer is charged here;
-- recursive occurrences read only the value, never a lazy forcing descriptor.
-- A recursive local is a function, so it generalizes, and its scope keeps
-- residuals over its own quantified authorities.
inferRecursiveValue : TcEnv ->
  String ->
  Expr ->
  (Mono, Map Int (List AuthResidual))
inferRecursiveValue env name expr =
  beginEffectSummaryScope env.teDyn.dcModule ()
  let arity = sourceBindingArity expr
  let owned =
    newBindingSummary
      arity
      (freshVar env.teDyn.dcModule)
      (freshEffectSummary env.teDyn.dcModule)
  let envSelf = extendLocalVar env name (monoScheme owned.bsRecursiveValue)
  let (actual, immediate) = captureEffects
    env.teDyn.dcModule.mcCells.curEffect
    (joinCellOf env.teDyn.dcModule.mcGraph)
    (_ => infer envSelf expr)
  unifySourceDomains env.teDyn [] arity owned.bsValue actual
  publishProducedResults env.teDyn owned [(exprLoc expr, actual)]
  recordEffectBody env.teDyn.dcModule owned.bsBody (if arity == 0 then
    immediate
  else
    bodyRowAt arity actual)
  checkRecursiveValue env.teDyn owned
  let residuals = finishValueEffectsKeeping env.teDyn NumBoundaryOwnedMember [
    (True, owned.bsValue),
  ]
  performEffect
    env.teDyn.dcModule
    env.teDyn.dcModule.mcCells.curEffect
    immediate
  (owned.bsValue, residuals)

-- Source arity is the count of syntactic lambda parameters under the transparent
-- wrappers; every other expression is a computation that yields its value when
-- forced, so it has arity 0 even when that value turns out to be a function
-- (a conditional between two lambdas is a thunk producing a closure). The
-- catch-all is that rule, not a set of unhandled constructors.
sourceBindingArity : Expr -> Int
sourceBindingArity (ELoc _ expr) = sourceBindingArity expr
sourceBindingArity (EDoOrigin _ expr) = sourceBindingArity expr
sourceBindingArity (EAnnot expr _) = sourceBindingArity expr
sourceBindingArity (EHeadAnnot expr _) = sourceBindingArity expr
sourceBindingArity (ELetGroup _ expr) = sourceBindingArity expr
sourceBindingArity (ELam pats _) = listLen pats
sourceBindingArity _ = 0

-- Round-2 adversarial break "let-alias evasion" (#816): register a LOCAL
-- binding's generalized scheme obligations exactly as processSCC does for
-- top-level members, so a later use re-instantiates them into the
-- call-obligation window every checker reads.  Before this, `let f = hh`
-- (re-generalizing `hh : Num x => x -> x`) registered NOTHING: the RHS
-- occurrence's obligation stayed on a var generalization then orphaned, Int
-- defaulting satisfied it quietly, and `f x` at a method-scheme var sailed
-- through check into an eval panic / native SEGFAULT.  Name collisions across
-- bodies are safe: obligations are keyed by the scheme's own quantified ids,
-- and substMonos skips ids a different scheme's instantiation does not map.
--
-- A local binding whose scheme keeps class predicates is dictionary-abstracted
-- (`registerLocalAbs`): each use applies it to dictionaries solved at the use, so its
-- constrained vars generalize and defer exactly as described above.
-- Returns the context the binder generalized under.
registerLocalScheme : ModuleCtx ->
  String ->
  Scheme ->
  Int ->
  Int ->
  Int ->
  List VecObl
registerLocalScheme mctx x sch oblN0 callN0 _dictN0 =
  declareQuantified mctx sch
  -- Obligations registered universally; do not gate to IMPL/DEFAULT
  -- bodies only. See docs/spec/DICT-SEMANTICS.md § "4.1 `gen` at a local binder".
  let addedObls = wLive mctx mctx.mcCells.implObls oblN0
  let callOblsDelta = liveCallObls mctx callN0
  -- The dict-slot's forwarded obligation is ALREADY in callOblsDelta as the
  -- mirroring PCallSlot obligation recorded at inferDictAtFound (recordCallObligations,
  -- beside pushDictApp), reaching `inferredContext` with the other call obligations;
  -- re-deriving it would be a redundant second source.
  let context =
    registerLocalContext
      mctx
      x
      sch
      (inferredContext mctx callOblsDelta addedObls)
  refuseOpenedContext mctx callOblsDelta addedObls context
  context

-- Defer a local binding's quantified variables, and keep and return the context
-- its scheme generalized under, which [contextOver] gives for its variables.
registerLocalContext : ModuleCtx ->
  String ->
  Scheme ->
  (List Int -> List VecObl) ->
  List VecObl
registerLocalContext mctx x sch contextOver =
  deferQuantified mctx sch
  let context = contextOver (schemeIds sch)
  recordSchemeContext mctx omEmpty x context
  context

-- A generalized local's quantified variables are its uses' to choose, as a
-- signature's are its callers' (DICT-SEMANTICS §3), so they are declared before
-- its context is read off its goals: an instance that answers a goal only by
-- binding one does not discharge it, the goal stays in the scheme, and each use
-- poses it at its own instantiation to the binder enclosing that use.
declareQuantified : ModuleCtx -> Scheme -> Unit
declareQuantified mctx sch =
  declareRigidVars mctx (map intToString (schemeIds sch))

inferLetSimple : TcEnv -> Option Mono -> Pat -> Expr -> Expr -> Mono
inferLetSimple outer want pat e1 e2 =
  -- The binding's own checks are located at its right-hand side; the body is
  -- the enclosing construct's.
  let env = envAtIfSome (exprSpanLoc e1) outer
  enterLevel env.teDyn.dcModule ()
  beginEffectSummaryScope env.teDyn.dcModule ()
  let oblN0 = wMark env.teDyn.dcModule.mcCells.implObls
  let callN0 = wMark env.teDyn.dcModule.mcCells.obls
  let dictN0 = goalsMark env.teDyn.dcModule.mcGraph ()
  let lscope = match pat
    PVar x _ _ => openLocalScopeIf env.teDyn.dcModule x
    _ => None
  let (t1, evaluated) = inferEvaluated env e1
  closeLocalScope env.teDyn.dcModule lscope
  let residuals = finishValueEffectsKeeping env.teDyn NumBoundaryOwnedMember [
    (patIsVar pat && isNonexpansive env e1, t1),
  ]
  exitLevel env.teDyn.dcModule ()
  inferLetBody
    env
    want
    outer.teDyn.dcModule.mcLoc
    pat
    t1
    evaluated
    residuals
    e1
    e2
    oblN0
    callN0
    dictN0
    lscope

patIsVar : Pat -> Bool
patIsVar (PVar _ _ _) = True
patIsVar _ = False

-- [env] is located at the binding, [bodyLoc] is the span the body is inferred at.
inferLetBody : TcEnv ->
  Option Mono ->
  Option Loc ->
  Pat ->
  Mono ->
  List EffRow ->
  Map Int (List AuthResidual) ->
  Expr ->
  Expr ->
  Int ->
  Int ->
  Int ->
  Option ScopeId ->
  Mono
inferLetBody env want bodyLoc (PVar x xloc bid) t1 evaluated residuals e1 e2 oblN0 callN0 dictN0 lscope =
  let marks = GoalMarks { gmGoals = dictN0, gmObls = oblN0, gmCalls = callN0 }
  let sch =
    genLocalBinding
      env.teDyn
      marks
      (residualsOf 0 residuals)
      (localIsValue env marks x bid t1 evaluated [e1])
      t1  -- #866
  let context = registerLocalScheme env.teDyn.dcModule x sch oblN0 callN0 dictN0
  recordLocalBind env.teDyn.dcModule x (Some xloc) bid t1 context
  registerLocalAbsIf
    env.teDyn.dcModule
    x
    lscope
    sch
    (localAbsSlots env.teDyn.dcModule oblN0 callN0)
  inferTails (envAt bodyLoc (extendLocalLet env x sch e1)) want e2  -- WS-2: α scope-seed
inferLetBody env want bodyLoc pat t1 _ _ _ e2 _ _ _ _ =
  let lits = takePatLits env.teDyn.dcModule ()
  let pr = inferPat env pat
  bindPat env pat (fst pr) t1
  settlePatLits env.teDyn (patLoc pat) lits
  checkBinderPat env (fst pr) pat
  inferTails (envAt bodyLoc (extendPatVars env [pat] (snd pr))) want e2

inferIf : TcEnv -> Option Mono -> Expr -> Expr -> Expr -> Mono
inferIf env want c t e =
  -- A condition that is not a `Bool` is reported at the condition.
  unifyIn
    (dynAtIfSome (exprSpanLoc c) env.teDyn)
    (infer env c)
    (tconBuiltin "Bool")
  let tt = inferTails env want t
  let ee = inferTails env want e
  let context = if isOmittedElse e then JoinElselessIf else JoinIf
  let joined =
    joinValueTypes env.teDyn context [(exprLoc t, tt), (exprLoc e, ee)]
  storedAt env [(t, tt), (e, ee)] joined
  joined

-- The parser builds an omitted `else` as a bare unit literal (`elseBranch`,
-- `compiler/frontend/parser.mdk`) and wraps every atom it reads in `ELoc`, a
-- written `()` included, so only an omitted branch arrives unwrapped.  The
-- final clause is a deliberate catch-all: the question is whether the branch is
-- exactly that one parser-built shape, and every other constructor, including
-- one added to `Expr` later, is a written branch.
isOmittedElse : Expr -> Bool
isOmittedElse (ELit LUnit) = True
isOmittedElse _ = False

publishProducedResults : DynCtx ->
  BindingSummary ->
  List (Option Loc, Mono) ->
  Unit
publishProducedResults dyn owned values =
  let results = map (clauseResult owned.bsArity) values
  let produced =
    optionOrFresh
      dyn.dcModule
      (joinProducedEnvelope
        (valueJoinOps dyn JoinClause (_ => collectProducedSummary dyn.dcModule))
        results)
  each
    ((loc, lower) => recordFileValueFlow dyn.dcModule loc produced lower)
    results
  match resultAfterArrows owned.bsArity owned.bsValue
    Some expected => bindFrom dyn expected produced
    None => panic "binding source arity differs from its allocated shape"

clauseResult : Int -> (Option Loc, Mono) -> (Option Loc, Mono)
clauseResult arity (loc, value) = match resultAfterArrows arity value
  Some result => (loc, result)
  None => (loc, value)

inferProduced : TcEnv -> List Expr -> List (Option Loc, Mono)
inferProduced _env [] = []
inferProduced env (e :: es) =
  let value = infer env e
  (exprLoc e, value) :: inferProduced env es

inferEach : TcEnv -> List Expr -> List Mono
inferEach _env [] = []
inferEach env (e :: es) =
  let t = infer env e
  t :: inferEach env es

-- A tuple joins nothing: each member is stored at its own type.
inferTuple : TcEnv -> List Expr -> Mono
inferTuple env es =
  let members = zipL es (inferEach env es)
  each (member => storedAt env [member] (snd member)) members
  tupleMono (map snd members)

inferListLit : TcEnv -> List Expr -> Mono
inferListLit env es =
  let produced = inferProduced env es
  let elem = joinValueTypes env.teDyn JoinList produced
  storedAt env (zipL es (map snd produced)) elem
  TApp (tconBuiltin "List") elem

-- Each of [members] is used at [elem], the type a container's members or a branch's
-- values are joined at (EFFECTS-SEMANTICS §2.3).
storedAt : TcEnv -> List (Expr, Mono) -> Mono -> Unit
storedAt env members elem =
  each ((e, ty) => recordValueFileBound env.teDyn.dcModule e elem ty) members

inferAnnot : TcEnv -> Expr -> Ty -> Mono
inferAnnot env e ty
  | isEmptyL (tyVarNames ty) =
    checkAnnotationRow env.teDyn.dcModule ty
    let (annot, _, _) = astTypeFreshTbl env.teDyn.dcModule ty
    inferAscribed env e annot
    annot
  | otherwise = inferAnnotOverVars env e ty

-- [e] at [annot], the type an annotation writes.
inferAscribed : TcEnv -> Expr -> Mono -> Unit
inferAscribed env e annot =
  -- The written type is known before the expression is inferred, so an annotated
  -- lambda takes its parameters' types and its result's from it, as a signed
  -- binding's does.
  let t = inferExpected env e annot
  -- The annotated expression flows into the written type as an argument
  -- into its parameter: a qualified annotation bounds its abstraction.  A value that is
  -- not of the written type is no fault of the monad of a do-chain around it.
  let apart = { env | teDyn = { env.teDyn | dcDo = None } }
  argumentIntoOrd True apart (Some e) annot t

-- An annotation with type variables.  It is inferred one level in, so a variable that met
-- one of the enclosing binder's stands below the annotation's own.  Such a variable is the
-- binder's: its goals are held to the binder's context, not to this one (DICT §3).
inferAnnotOverVars : TcEnv -> Expr -> Ty -> Mono
inferAnnotOverVars env e ty =
  let mctx = env.teDyn.dcModule
  let oblN0 = wMark mctx.mcCells.implObls
  let callN0 = wMark mctx.mcCells.obls
  let lits0 = listLen mctx.mcCells.patLitDeferred.value
  enterLevel mctx ()
  checkAnnotationRow mctx ty
  let (annot, written, sigVars) = astTypeFreshTbl mctx ty
  let given = writtenPredicates mctx ty written sigVars
  let scope = openAnnotationScope mctx annot given
  inferAscribed env e annot
  -- A join recorded in the expression can equate one of the annotation's variables with
  -- another type.
  settlePendingJoins env.teDyn mctx.mcCells.currentLevel.value
  -- The written type can give a held field read its receiver, and the read can then fix
  -- one of the annotation's variables.
  settleFieldReads mctx False
  let own =
    filterList (snd >> standsAtLevel mctx.mcCells.currentLevel.value) written
  settlePatLitsSince env.teDyn lits0 (map snd own)
  checkAnnotTooGeneral mctx ty (map snd written)
  -- The annotation's variables are declared for the annotated expression's goals.
  -- Past it they are not: an annotated local that generalizes declares them as
  -- its quantified variables, and one that does not leaves them to its binder.
  checkAnnotatedGoals env (ty, own, given) scope oblN0 callN0
  if isNonEmptyL given then closeScope mctx ()
  exitLevel mctx ()
  lowerToCurrent mctx annot
  annot

-- The scope of the goals of an expression annotated with [annot] in the context [given]:
-- one of its own when there is a context.
openAnnotationScope : ModuleCtx -> Mono -> List PredicateSlot -> ScopeId
openAnnotationScope mctx _ [] = captureScope mctx ()
openAnnotationScope mctx annot given =
  let parent = captureScope mctx ()
  let store = currentScopeStore mctx.mcGraph ()
  let scope =
    Scopes.freshScope
      store
      (Some parent)
      mctx.mcCells.currentLevel.value
      (Scopes.scopeFrame store parent).sfModuleId
      AnnotationOwner
  let _ = declareContract mctx DeclaredContract {
    dclBy = ByAnnotation,
    dclScope = scope,
    dclHeads = [],
    dclType = annot,
    dclForce = pureRow,
    dclContext = given,
  }
  openScope mctx scope
  scope

-- Holds the goals recorded since the marks to an annotation: its type, its own variables
-- and the predicates its context states, in [scope].
checkAnnotatedGoals : TcEnv ->
  (Ty, List (String, Mono), List PredicateSlot) ->
  ScopeId ->
  Int ->
  Int ->
  Unit
checkAnnotatedGoals env (ty, own, given) scope oblN0 callN0 =
  let mctx = env.teDyn.dcModule
  let annotation = [("", ty, own)]
  let declared = sccProtectedSignatureIds annotation
  if omSize declared == 0 then
    ()
  else
    let goals =
      wWindow mctx.mcCells.implObls oblN0 ++ callUOblsWindow mctx callN0
    let givens = withKnownSupers mctx given
    improveAnnotatedGoals env.teDyn declared goals
    let mentionsOwn args =
      anyList
        (id => omHasKey (intToString id) declared)
        (flatMap monoUnboundIds args)
    equateGoalIndices
      env.teDyn
      declared
      (filterList (uOblArgs mctx.mcGraph >> mentionsOwn) goals)
    checkWrittenContext
      mctx
      WrittenContext {
        wcBinder = DeclaredByAnnotation scope,
        wcVarMaps = annotation,
        wcVars = declared,
        wcRigid = declared,
        wcGivens = givens,
        wcReported = gateRefutesSigned mctx,
      }
      goals

-- The predicates the context of [ty] states.
writtenPredicates : ModuleCtx ->
  Ty ->
  List (String, Mono) ->
  SigVars ->
  List PredicateSlot
writtenPredicates mctx ty tvs sigVars =
  declaredPredicateSlots
    (constraintVarIfaceMonos (sigConstraints ty) tvs)
    (constraintVarArgMonos mctx (sigConstraintArgTys ty) sigVars tvs)

standsAtLevel : Int -> Mono -> Bool
standsAtLevel level t = allList (snd >> (>= level)) (monoUnboundVarLevels t)

-- An annotated expression is evaluated where it stands, by no call, so a row its
-- type leads with would be a bound that holds nothing.
checkAnnotationRow : ModuleCtx -> Ty -> Unit
checkAnnotationRow mctx ty = match signatureSpine mctx ty
  TyEffect _ _ _ | TyConstrained _ (TyEffect _ _ _) =>
    pushTypeError mctx TEffectKindMismatch (annotationRowMsg ty)
  _ => ()

-- Head-pin (`:~`, EHeadAnnot): like inferAnnot but WITHOUT the
-- checkAnnotTooGeneral skolemization guard — the pin's type variables are MEANT
-- to ground (the container literal's element types).  Fixes `e`'s head tycon to
-- the named container so `fromEntries`'s return-position dispatch resolves to
-- that container's impl.
--
-- Ignore the *arity* the lowering happened
-- to supply and apply the head tycon to its *declared* arity of fresh vars.  The
-- parser can't tell empty `Map { }` from `Set { }` — both have no entries, so
-- it reads both as `ESetLit name []` and the desugar pins a UNARY
-- `Map _a`, the wrong arity for `Map k v` (→ `Map vs Map …`).  Looking the arity
-- up by the head tycon makes empty literals work regardless of the lowering's
-- guess; element vars stay free and ground via inference.
inferHeadAnnot : TcEnv -> Expr -> Ty -> Mono
inferHeadAnnot env e ty =
  let t = infer env e
  let annot = headAnnotTy env.teDyn.dcModule ty
  unifyIn env.teDyn t annot
  t

-- A container literal read against a declared type that writes a qualifier:
-- `m : Map Int (String @"cfg/*")` with `m = Map { 1 => "cfg/x" }`.  The pin
-- and [expected] name one container, so its type is known before the entries
-- are read, and the one instance whose head unifies with the goal the builder
-- poses is the only type the entries can have (DICT-SEMANTICS §3,
-- determination).  It is taken here, and each entry then meets its slot as a
-- part of a list does.  Left to the boundary's close, the entries are read
-- first, and a literal among them is a plain `String` by then.
--
-- Nothing of [expected] is bound by the commit: its variables are the
-- context's.  One of them that has no type yet can still take any, so an
-- instance that needs it at some type is a candidate too
-- (`determineKeeping`): the commit is made only where no later reading can
-- bring a second instance.  With no candidate or with two, nothing is
-- committed and the entries are read as they always were.
--
-- A slot that is a function is met the same way (`givesSlots`): an entry's
-- own type is not the slot's when the slot's row holds more than the entry
-- performs (`Map { 1 => quiet }` at `Map Int (String -> <Stdout> Unit)`), and
-- an instance asked for at the entries' own types is not the container's.
inferPinnedAt : TcEnv -> Expr -> Ty -> Mono -> Mono
inferPinnedAt env e ty expected =
  let mctx = env.teDyn.dcModule
  let annot = headAnnotTy mctx ty
  match appSpineExpr e
    (hd, [x]) if builtAt env annot expected =>
      let oblN0 = wMark mctx.mcCells.implObls
      let callN0 = wMark mctx.mcCells.obls
      let ft = infer env hd
      match resultAfterArrows 1 ft
        Some res =>
          unifyIn env.teDyn res annot
          determineKeeping
            mctx
            (omFromNames (map intToString (monoUnboundIds annot)) omEmpty)
            (wWindow mctx.mcCells.implObls oblN0 ++ callUOblsWindow mctx callN0)
        None => ()
      let dom = funDomain mctx (normalize ft)
      let t =
        inferCall env hd x ft (inferArgumentAt env (calleeName env hd) x dom)
      unifyIn env.teDyn t annot
      t
    _ => inferHeadAnnot env e ty

inferMatch : TcEnv -> Option Mono -> Expr -> List Arm -> Mono
inferMatch env want scrut arms =
  let scrutTy = infer env scrut
  let values = inferArms env want scrut scrutTy arms
  let result = joinValueTypes env.teDyn JoinMatch values
  storedAt
    env
    (zipL (map ((Arm _ _ body) => body) arms) (map snd values))
    result
  scheduleMatchChecks
    env
    scrutTy
    arms
    (matchWarningLoc env.teDyn.dcModule.mcLoc arms)
  result

scheduleMatchChecks : TcEnv -> Mono -> List Arm -> Option Loc -> Unit
scheduleMatchChecks env scrutTy arms loc = match normalize scrutTy
  TVar _ =>
    env.teDyn.dcModule.mcCells.matchChecksDeferred :=
      (scrutTy, arms, loc)
        :: env.teDyn.dcModule.mcCells.matchChecksDeferred.value
  _ => checkMatchChecks (mctxAt loc env.teDyn.dcModule) scrutTy arms

-- A `let` pattern or lambda parameter is judged as the single arm of a match
-- on its own type, at the binding.  The parameters of one binding are judged as
-- one tuple pattern, so a binding with several refutable parameters warns once,
-- not once per parameter.
checkBinderPats : TcEnv -> List Mono -> List Pat -> Unit
checkBinderPats env [t] [p] = checkBinderPat env t p
checkBinderPats env ts ps
  | allList patIsVar ps = ()
  | otherwise = checkBinderPat env (tupleMono ts) (PTuple ps)

-- The variable that is the body of a binder's one arm: it marks the check as a binder's, whose
-- warning is worded for a pattern with no match to add an arm to.
binderMarker : String
binderMarker = "<binder>"

isBinderArms : List Arm -> Bool
isBinderArms [Arm _ [] (EVar n)] = n == binderMarker
isBinderArms _ = False

checkBinderPat : TcEnv -> Mono -> Pat -> Unit
checkBinderPat env ty pat =
  if patIsVar pat then
    ()
  else
    scheduleMatchChecks
      env
      ty
      [Arm pat [] (EVar binderMarker)]
      env.teDyn.dcModule.mcLoc

-- Where a binder's pattern is written: a parameter list, which no source writes as
-- one pattern, is at its first parameter that is no variable or wildcard.
binderPlace : List Arm -> Option Loc
binderPlace ((Arm (PTuple ps) _ _) :: _) =
  let tests p = not (patIsVar p || isWildPat (stripLocP p))
  findMap patLoc (filterList tests ps)
binderPlace ((Arm pat _ _) :: _) = patLoc pat
binderPlace [] = None

-- A match's warnings are located at the match through its last arm.  The
-- match's own span runs on over any comment or blank line that follows, on the
-- last arm's line or after it, so it is cut at the end of the last arm.  On
-- that arm's own line the cut takes the body's own span (its `ELoc`): the
-- parts of an unwrapped body do not reach its end (a field access's name has
-- no span).
matchWarningLoc : Option Loc -> List Arm -> Option Loc
matchWarningLoc (Some (Loc f sl sc el ec)) arms = match last arms
  Some (Arm _ _ body) => match exprSpanLoc body
    Some (Loc _ _ _ bel bec) if bel < el => Some (Loc f sl sc bel bec)
    _ => match exprLoc body
      Some (Loc _ _ _ bel bec) if bel == el && bec < ec =>
        Some (Loc f sl sc bel bec)
      _ => Some (Loc f sl sc el ec)
  None => Some (Loc f sl sc el ec)
matchWarningLoc None _ = None

-- A scrutinee whose type is still unknown after its arms (only literal, variable
-- and wildcard patterns, e.g. a lambda's parameter matched against integer
-- literals) is checked at the module's end instead, once `settleDeferredPatLits`
-- has given it its type, so the warning names it (`non-exhaustive match on U8`).
checkMatchChecks : ModuleCtx -> Mono -> List Arm -> Unit
checkMatchChecks mctx scrutTy arms =
  checkMatchExhaustive mctx scrutTy arms
  checkMatchRedundant mctx scrutTy arms

export
checkDeferredMatches : ModuleCtx -> List (Mono, List Arm, Option Loc) -> Unit
checkDeferredMatches _mctx [] = ()
checkDeferredMatches mctx ((scrutTy, arms, loc) :: rest) =
  checkMatchChecks (mctxAt loc mctx) scrutTy arms
  checkDeferredMatches mctx rest

-- Warn if an all-wildcard query is still useful against the matrix of the
-- non-guarded arms — i.e. some scrutinee value escapes every arm.  Guarded arms
-- are excluded (their guard may fail at runtime), matching the reference.
--
-- `matchWarnings` is the channel for a typecheck-stage warning, so a push carries its own
-- `W-*` code: `diagOfTypeWarning` passes the code straight to `--json`, and `codeKind` derives
-- the JSON kind from its prefix.  A demoted error must not be pushed through `recordTypeError`
-- as a severity-2 diagnostic instead: that arms `typeErrorsSticky` and bumps `errorsDetected`
-- whatever the severity, so the warning would still abort `build` and `run`.
checkMatchExhaustive : ModuleCtx -> Mono -> List Arm -> Unit
checkMatchExhaustive mctx scrutTy arms =
  let rows = nonGuardedRows mctx arms
  let oracle = armsOracle mctx arms
  if useful oracle (matchCol0Type scrutTy) rows [PWild] then
    let binder = isBinderArms arms
    let (msg, help) = nonExhaustiveMsg mctx oracle scrutTy rows binder
    -- A let-bound function is nested one-parameter lambdas that share the
    -- binding's location; the first refutable parameter's warning is the one.
    let key = if binder then locKey mctx.mcLoc else ""
    if key /= "" && omHasKey key mctx.mcCells.bindersWarned.value then
      ()
    else
      if key /= "" then
        mctx.mcCells.bindersWarned :=
          omInsert key () mctx.mcCells.bindersWarned.value
      let at = if binder then binderPlace arms else None
      let warning =
        TcDiag WNonexhaustive 2 (orElseLoc at mctx.mcLoc) msg help None TcAlone
      mctx.mcCells.matchWarnings :=
        writtenDiag warning :: mctx.mcCells.matchWarnings.value

checkMatchRedundant : ModuleCtx -> Mono -> List Arm -> Unit
checkMatchRedundant mctx scrutTy arms =
  let oracle = armsOracle mctx arms
  let col0 = matchCol0Type scrutTy
  checkRedundantGo
    mctx
    oracle
    col0
    (map (t => map listLen (oGetCtors oracle t)) col0)
    []
    noHeadRows
    arms

-- The match oracle, told whether these arms hold an or-pattern.
armsOracle : ModuleCtx -> List Arm -> Oracle
armsOracle mctx arms =
  oracleForPats mctx.mcCells.matchOracle.value (map ((Arm pat _ _) => pat) arms)

-- PERF: `prec` accumulates the preceding arms' patterns and is PREPENDED to, so
-- it holds them in REVERSE arm order.  Appending (`prec ++ [[dp]]`) would copy the
-- whole accumulator once per arm: O(N²) allocation on a match with many arms.
--
-- Reversing the rows is sound because `useful` is a predicate over the set of
-- matrix rows ("does some value match the query and no row?"): `specializeCon` /
-- `specializeLit` / `defaultMatrix` are row-wise filters, and the only decision
-- that reads rows in order is `columnCtors`, which just needs SOME column-0
-- constructor to name the column's type — and it is consulted only when `col0`
-- is `None`, i.e. when the scrutinee type has no concrete head, in which case no
-- arm carries a constructor pattern and there is no head constructor to find in
-- either order.
checkRedundantGo : ModuleCtx ->
  Oracle ->
  Option TabKey ->
  Option (Option Int) ->
  List (List Pat) ->
  HeadRows ->
  List Arm ->
  Unit
checkRedundantGo mctx oracle col0 width p0 h0 l0 = go p0 h0 l0
  where
    go _ _ [] = ()
    go prec heads ((Arm pat gs body) :: rest) =
      let dp = desugarPat mctx.mcCells.matchOracle.value pat
      let here = orElseLoc (patLoc pat) (orElseLoc (exprLoc body) mctx.mcLoc)
      let warn loc = pushMatchWarning mctx (orElseLoc loc here)
      let dead = armUnreachable oracle col0 width prec heads dp
      if dead then
        warn None WUnreachableArm unreachableArmWarning
      else if not (patHasRange pat)
        && (heads.hrUnkeyed || not (eachNewHead heads.hrKeys dp)) then
        -- A range is not in the covered matrix, so alternatives beside one cannot be
        -- judged against it.
        each
          ((alt, loc) => warn loc WUnreachableAlt (unreachableAltWarning alt))
          (unreachableAlts oracle col0 prec (armIsUnguarded gs) pat)
      -- Only UNGUARDED, range-free arms contribute to the covered set: a guarded arm
      -- may not fire, and a range covers part of its type that the matrix cannot name
      -- (patHasRange) — either would produce a false "redundant" on a later arm.  An
      -- unreachable arm covers nothing that the ones before it do not.
      let contributes = not dead && armIsUnguarded gs && not (patHasRange pat)
      let prec2 = if contributes then [dp] :: prec else prec
      let heads2 = if contributes then noteHeads dp heads else heads
      go prec2 heads2 rest

pushMatchWarning : ModuleCtx -> Option Loc -> DiagCode -> String -> Unit
pushMatchWarning mctx loc code msg =
  mctx.mcCells.matchWarnings :=
    TcDiag code 2 loc msg None None TcAlone :: mctx.mcCells.matchWarnings.value

-- PERF fast path.  `patUnreachable` runs the full Maranget `useful` recursion, which
-- re-scans EVERY preceding row — so the fold as a whole is O(arms²) on a wide match.
-- But an arm headed by a constructor or a literal can only be unreachable if some
-- preceding row matches a value of that head, and the only rows that can are the ones
-- with the same head and the ones whose head is no single constructor or literal.
-- When neither exists the arm is reachable, and the recursion is skipped; the same holds
-- at an argument of a constructor for the rows that constructor heads (`escapesHeads`).
--
-- [heads] are the head keys of the preceding contributing rows.  Erring towards
-- `patUnreachable` only costs the fast path and falls back to the exact check, never an
-- answer.
--
-- A wildcard arm is reachable while some constructor of the scrutinee's type heads no
-- preceding row.  [width] is the constructor count of that type, `Some None` for a
-- type with no constructor set, whose keyed rows (literals) never cover it, and `None`
-- where the scrutinee's type is unknown.
armUnreachable : Oracle ->
  Option TabKey ->
  Option (Option Int) ->
  List (List Pat) ->
  HeadRows ->
  Pat ->
  Bool
armUnreachable oracle col0 width prec heads dp = not (roomForWild heads dp || escapesHeads heads dp) && patUnreachable oracle col0 prec dp
  where
    roomForWild rows p =
      not rows.hrUnkeyed && isWildPat p && headsLeaveRoom width rows.hrKeys

-- [dp] is an or-pattern whose alternatives have head keys of their own, none in
-- [heads], and hold no or-pattern: a value reaches each of them.
eachNewHead : OrdMap (List HeadRows) -> Pat -> Bool
eachNewHead heads0 (POr alts0) = not (any patHasOr alts0) && go heads0 alts0
  where
    go _ [] = True
    go heads (alt :: alts) = match headKey alt
      Some key if not (omHasKey key heads) => go (omInsert key [] heads) alts
      _ => False
eachNewHead _ _ = False

headsLeaveRoom : Option (Option Int) -> OrdMap (List HeadRows) -> Bool
headsLeaveRoom (Some (Some n)) heads = omSize heads < n
headsLeaveRoom (Some None) _ = True
headsLeaveRoom None _ = False

-- Only UNGUARDED arms contribute to the covered set (a guarded arm may not fire).
armIsUnguarded : List Guard -> Bool
armIsUnguarded [] = True
armIsUnguarded (_ :: _) = False

-- Build the specialised warning: recover a concrete uncovered pattern (the
-- Maranget witness) and name it, plus the scrutinee type when it has a real
-- head name.  Without a witness the search gave up (`exhaust_search`), and the
-- warning says that instead of claiming a missing case.  Actionable-fix hint (F dimension): when a witness IS
-- recoverable, return a concrete-edit suggestion using the witness string
-- VERBATIM (so `Triangle _` reads as `Triangle _`, not `Triangle`) as the
-- `Some` help, which the message does not repeat.  #159: returns
-- `(message, Option help)` so the caller can stash both in the warning's TcDiag —
-- no more message-keyed help side channel.
nonExhaustiveMsg : ModuleCtx ->
  Oracle ->
  Mono ->
  List (List Pat) ->
  Bool ->
  (String, Option String)
nonExhaustiveMsg mctx oracle scrutTy rows binder =
  match usefulWitness oracle (matchCol0Type scrutTy) rows 1
    Some (w :: _) =>
      let witnessStr =
        renderWitness (respelledWitness mctx.mcCells.matchOracle.value w)
      if binder then
        let (msg, hint) =
          binderNonExhaustiveMsg (matchCol0Type scrutTy) witnessStr
        (msg, Some hint)
      else
        let hint =
          if witnessStr == "_" then
            "add a `_ => ...` arm"
          else
            "add a `\{witnessStr} => ...` arm or a `_` wildcard"
        let msg =
          "Warning: non-exhaustive match\{tyOfMsg (matchCol0Type scrutTy)}: missing `\{witnessStr}`"
        (msg, Some hint)
    _ => (nonExhaustiveMatchWarning, Some "add a `_ => ...` arm")

-- one single-column matrix row per non-guarded arm (its desugared pattern)
nonGuardedRows : ModuleCtx -> List Arm -> List (List Pat)
nonGuardedRows _mctx [] = []
nonGuardedRows mctx ((Arm pat [] _) :: rest) =
  [desugarPat mctx.mcCells.matchOracle.value pat] :: nonGuardedRows mctx rest
nonGuardedRows mctx ((Arm _ _ _) :: rest) = nonGuardedRows mctx rest

inferArms : TcEnv ->
  Option Mono ->
  Expr ->
  Mono ->
  List Arm ->
  List (Option Loc, Mono)
inferArms env want scrut scrutTy arms = go arms
  where
    go [] = []
    go ((Arm pat gs body) :: rest) =
      let value = inferArm env want scrut scrutTy pat gs body
      (exprLoc body, value) :: go rest

inferArm : TcEnv ->
  Option Mono ->
  Expr ->
  Mono ->
  Pat ->
  List Guard ->
  Expr ->
  Mono
inferArm env want scrut scrutTy pat gs body
  | env.teDyn.dcModule.mcGraph.graphRun.anyExistentialsRef.value
    && patOpensExistentials env pat =
    inferArmOpening env want scrutTy pat gs body
  | otherwise =
    let lits = takePatLits env.teDyn.dcModule ()
    let pr = inferPat env pat
    bindPat env pat (fst pr) scrutTy
    settlePatLits env.teDyn None lits
    -- An arm that only renames the scrutinee binds it as a `let` does.
    let renamed = match (pat, snd pr)
      (PVar _ _ _, [(x, sch)]) => extendLocalLet env x sch scrut
      (_, bound) => extendPatVars env [pat] bound
    inferTails (inferArmGuards renamed gs) want body

-- An arm whose pattern opened existential authorities (§4.1) is their scope.
-- The body runs one level deeper, so a cell bound into anything the arm did
-- not create is lowered by the ordinary level discipline and found at the
-- end; a cell in the arm's own value type is found there.  Either is an
-- escape (`T-AUTHORITY-ESCAPE`): the arm's value cannot carry an authority
-- nothing outside it can name.  A row the arm performs at the authority is
-- checked against the enclosing declaration as any row is (rigid: only the
-- label bare admits it), and an inferred row publishes it as the domain's
-- top (`defaultSourcelessAuthorities`).
inferArmOpening : TcEnv ->
  Option Mono ->
  Mono ->
  Pat ->
  List Guard ->
  Expr ->
  Mono
inferArmOpening env want scrutTy pat gs body =
  let lits = takePatLits env.teDyn.dcModule ()
  let pr = inferPat env pat
  bindPat env pat (fst pr) scrutTy
  let scope =
    openExistentialScope
      env.teDyn.dcModule
      (takeOpenedExistentials env.teDyn.dcModule ())
  settlePatLits env.teDyn None lits
  let envBody = inferArmGuards (extendPatVars env [pat] (snd pr)) gs
  let t = inferTails envBody want body
  closeExistentialScope env.teDyn.dcModule scope t (exprLoc body)
  t

-- Thread an arm's guard qualifiers left-to-right: a `GBool` must be `Bool` and leaves the env unchanged; a
-- `GBind p e` infers `e`, binds `p` against it, and extends the env so the bound
-- vars are in scope for LATER qualifiers and the arm body.  A qualifier's own
-- check is located at its expression.
inferArmGuards : TcEnv -> List Guard -> TcEnv
inferArmGuards env [] = env
inferArmGuards env ((GBool g) :: rest) =
  unifyIn
    (dynAtIfSome (exprSpanLoc g) env.teDyn)
    (infer env g)
    (tconBuiltin "Bool")
  inferArmGuards env rest
inferArmGuards env ((GBind p e) :: rest) =
  let te = infer env e
  let at = envAtIfSome (exprSpanLoc e) env
  let lits = takePatLits at.teDyn.dcModule ()
  let pr = inferPat at p
  bindPat at p (fst pr) te
  settlePatLits at.teDyn (patLoc p) lits
  inferArmGuards (extendPatVars env [p] (snd pr)) rest

inferLetGroup : TcEnv -> Option Mono -> List LetBind -> Expr -> Mono
inferLetGroup env want binds body =
  checkLetGroupCycles env.teDyn.dcModule binds
  let env2 = fold processLetGroup env (letGroupComponents binds)
  inferTails env2 want body

-- process one dependency component of a where block: bind names, infer,
-- generalize
processLetGroup : TcEnv -> List LetBind -> TcEnv
processLetGroup env binds =
  enterLevel env.teDyn.dcModule ()
  beginEffectSummaryScope env.teDyn.dcModule ()
  let oblN0 = wMark env.teDyn.dcModule.mcCells.implObls
  let callN0 = wMark env.teDyn.dcModule.mcCells.obls
  let dictN0 = goalsMark env.teDyn.dcModule.mcGraph ()
  let summaries = map (localBindingSummary env.teDyn.dcModule) binds
  each
    (entry => recordLetBindType env.teDyn.dcModule.mcGraph entry)
    (zipL binds summaries)
  let placeholders = map (p => (fst p, monoScheme (snd p).bsValue)) summaries
  let recursive =
    map (p => (fst p, monoScheme (snd p).bsRecursiveValue)) summaries
  let env2 = extendLocalVars env recursive
  each
    (bind => forgetLocalAbs env.teDyn.dcModule.mcGraph (letBindName bind))
    binds
  let inferred = inferLetBinds env2 (zipL binds summaries)
  let lscopes = map fst inferred
  each (entry => checkRecursiveValue env.teDyn (snd entry)) summaries
  -- DICT-SEMANTICS 6.3 D3 at a where block: hand the Num vars owned by this
  -- just-exited component that no arrow of a member's type mentions to the
  -- enclosing boundary, which determines before it defaults.  One a member
  -- function takes or answers generalizes with its constraint, so a sibling or
  -- the enclosing body instantiates it (`two _ = 2` beside `go y = y / two ()`);
  -- the enclosing binding's boundary decides what its uses leave ambiguous.  One a
  -- member value holds (`scale = 100`) stays one shared type.
  -- Scoped to this group's newly added obligations.
  let residuals =
    finishValueEffectsKeeping
      env.teDyn
      NumBoundaryOwnedGroup
      (map (letBindGeneralizes env) (zipL binds summaries))
  exitLevel env.teDyn.dcModule ()
  let genv =
    generalizeGroup
      env
      GoalMarks { gmGoals = dictN0, gmObls = oblN0, gmCalls = callN0 }
      residuals
      (map snd inferred)
      (zipL binds placeholders)
  -- Let-alias evasion (#816): a LOCAL constrained binding (`let f = hh`
  -- re-generalizing `hh : Num x => x -> x`) that registered NOTHING in
  -- schemeObligationsRef (only top-level SCCs do) would leave a later use `f x` with
  -- no obligation at all: the one recorded at the RHS occurrence stays on a var the
  -- generalization then orphans, Int defaulting quietly satisfies it, and a
  -- scheme-var instantiation sails through check into an eval panic / native
  -- SEGFAULT.  Register the group
  -- exactly as processSCC does; instantiateVarTrackedId's per-use re-recording
  -- then feeds the same call-obligation window every checker reads.  Name
  -- collisions across bodies are safe: the obligation ids are the scheme's own
  -- quantified ids, and substMonos skips entries whose ids a different scheme's
  -- instantiation does not map.
  let addedObls =
    wLive env.teDyn.dcModule env.teDyn.dcModule.mcCells.implObls oblN0
  let callOblsDelta = liveCallObls env.teDyn.dcModule callN0
  let schemes = groupSchemesOf genv binds
  each (p => declareQuantified env.teDyn.dcModule (snd p)) schemes
  -- Register EVERYWHERE, not only inside a method body.  The
  -- uniform deferral (`undeterminedGoalExempt`'s OD2 test) makes a generalizable
  -- where/let var defer into the enclosing scheme rather than trip an ambiguity
  -- reject, closing the orphaned-local-constraint S0 (#827).  See registerLocalScheme.
  -- Dict-slot forwarding rides callOblsDelta's PCallSlot obligations (see
  -- registerLocalScheme).
  let contextOver =
    oncePerVars (inferredContext env.teDyn.dcModule callOblsDelta addedObls)
  each
    ((LetBind name _ loc _, (_, member)) => match lookupVar genv name
      Some sch =>
        let context =
          registerLocalContext env.teDyn.dcModule name sch contextOver
        refuseOpenedContext env.teDyn.dcModule callOblsDelta addedObls context
        recordHoverBinder
          env.teDyn.dcModule
          name
          (Some loc)
          (schemeMono member)
          context
      None => ())
    (zipL binds placeholders)
  registerLocalGroupAbs genv oblN0 callN0 (zipL binds lscopes)
  genv

-- the generalized (name, scheme) pairs of a just-closed local group
groupSchemesOf : TcEnv -> List LetBind -> List (String, Scheme)
groupSchemesOf _env [] = []
groupSchemesOf genv ((LetBind name _ _ _) :: rest) = match lookupVar genv name
  Some sch => (name, sch) :: groupSchemesOf genv rest
  None => groupSchemesOf genv rest

-- Each member's local scope, and the row evaluating the member performs where
-- the group stands: its body's, for a member with no parameter.
inferLetBinds : TcEnv ->
  List (LetBind, (String, BindingSummary)) ->
  List (Option ScopeId, EffRow)
inferLetBinds _env [] = []
inferLetBinds env ((LetBind name clauses _ _, (_, owned)) :: rest) =
  let pairs = map funClausePair clauses
  let lscope =
    if isLocalAbsName name then
      Some (openLocalScope env.teDyn.dcModule name)
    else
      None
  let body = inferMemberRow env None owned pairs
  closeLocalScope env.teDyn.dcModule lscope
  let evaluated = match pairs
    [([], _)] => body
    _ => pureRow
  match pairs
    [([], _)] =>
      performEffect
        env.teDyn.dcModule
        env.teDyn.dcModule.mcCells.curEffect
        owned.bsForce
    _ => ()
  (lscope, evaluated) :: inferLetBinds env rest

-- A binder's declared variables join the set every instance-head matcher holds
-- rigid (`declaredSigVarIds`), from the binder's close on.
export
declareRigidVars : ModuleCtx -> List String -> Unit
declareRigidVars _mctx [] = ()
declareRigidVars mctx keys =
  mctx.mcCells.declaredSigVarIds :=
    omFromNames keys mctx.mcCells.declaredSigVarIds.value

-- Extended Pass A: same as preunifySigs but also returns the tyvar maps (for
-- the signature-too-general check after body inference).  Returns a pair:
-- (constraintRegs, sigTvMaps) where sigTvMaps is [(name, sig_ast, tvs)] for
-- each signed member.
-- #1161: each reg is a TRIPLE — (name, slot-parallel (iface, mono) pairs,
-- slot-parallel predicate argument VECTORS).  The third is carried alongside the first
-- two, never instead of them, so nothing downstream that sizes or orders dict slots can
-- move.
export
preunifySigsEx : ModuleCtx ->
  List ScopedMember ->
  (List ConstraintReg, List (String, Ty, List (String, Mono)))
preunifySigsEx mctx xs0 = go xs0
  where
    go [] = ([], [])
    go (member :: rest) =
      let m = member.smName
      let v = member.smMono
      let (restRegs, restTvs) = go rest
      match omLookup m mctx.mcCells.sigTyMapRef.value
        Some ty =>
          member.smSigned := True
          let (signedMono, tvs, sigVars, forceBound) =
            instantiateSigTracked mctx ty
          noteDeclaration mctx member.smScope tvs None
          let contextArgs =
            constraintVarArgMonos mctx (sigConstraintArgTys ty) sigVars tvs
          let ifaceMonos = constraintVarIfaceMonos (sigConstraints ty) tvs
          let contract = DeclaredContract {
            dclBy = ByDeclaration,
            dclScope = member.smScope,
            dclHeads = [],
            dclType = signedMono,
            dclForce = optionOr pureRow forceBound,
            dclContext = declaredPredicateSlots ifaceMonos contextArgs,
          }
          let named = instantiatedIndices contract
          member.smDeclaredVars :=
            declaredVarMonos tvs (sigVarsIn named.dxRows named.dxAuths sigVars)
          member.smDeclared := declareContract mctx contract
          member.smForceBound := forceBound
          member.smRecursive :=
            Some
              (contractBinding mctx ty (if isSome forceBound then
                None
              else
                member.smForce))
          bindFrom (dynFor mctx) v signedMono
          let reg = ConstraintReg {
            crName = m,
            crScope = member.smScope,
            crSigVars = sigVars,
            crIfaceMonos = ifaceMonos,
            crArgVecs = contextArgs,
          }
          (reg :: restRegs, (m, ty, tvs) :: restTvs)
        None =>
          unify mctx v member.smOwned.bsValue
          (restRegs, restTvs)

-- The environment entry a signature [ty] alone determines, before its binding's
-- body is inferred: the scheme it declares and the predicates of its context.
-- Forcing the binding performs the row the signature leads with, or
-- [inferredForce] where it writes none.
export
contractBinding : ModuleCtx -> Ty -> Option EffRow -> EnvBinding
contractBinding mctx ty inferredForce =
  let (declared, tvs, sigVars) = sigToSchemeTvs mctx ty
  let slots = writtenPredicates mctx ty tvs sigVars
  let (Forall ids eids aids sources declaredForce declaredValue) = declared
  EnvBinding {
    ebValue = ValueScheme {
      vsScheme =
        Forall
          ids
          eids
          aids
          sources
          (optionOr declaredForce inferredForce)
          declaredValue,
      vsDeclared = Some CDeclared {
        cdSlots = predicateSlotCSlots slots,
        cdPrefix = CDPLen (listLen slots),
        cdArgs = predicateSlotArgs slots,
      },
    },
    ebMethodRow = None,
    ebStandalone = None,
    ebBuiltBy = None,
  }

-- The span of the expression whose value [e] is: a `let … in`, which has no
-- span of its own, returns its body's value, and a block returns its last
-- statement's.
export
valueSpanLoc : Expr -> Option Loc
valueSpanLoc (ELoc l _) = Some l
valueSpanLoc (ELet _ _ _ _ body) = valueSpanLoc body
valueSpanLoc (ELetGroup _ body) = valueSpanLoc body
valueSpanLoc (EBlock stmts) = match last stmts
  Some (DoExpr e) => valueSpanLoc e
  _ => exprSpanLoc (EBlock stmts)
valueSpanLoc e = exprSpanLoc e

-- zip-unify the equal-length prefix of param types and peeled sig domains; a
-- shorter [qs] (partial sig) pushes nothing past its end
-- Domains constrain the recursive placeholder as each clause is inferred.
-- Produced results join once after all alternatives are known: the first
-- clause must not fix a returned callback's row for its siblings.
export
inferMemberClauses : TcEnv ->
  Option Mono ->
  BindingSummary ->
  List (List Pat, Expr) ->
  List Atom
inferMemberClauses env peel owned clauses =
  effrowLabels (inferMemberRow env peel owned clauses)

-- The same, as the row the clauses' bodies perform between them.
inferMemberRow : TcEnv ->
  Option Mono ->
  BindingSummary ->
  List (List Pat, Expr) ->
  EffRow
inferMemberRow _env _ _ [] = pureRow
inferMemberRow env peel owned clauses =
  let (values, effects) = inferClauseValues env peel owned clauses
  publishProducedResults env.teDyn owned values
  each
    (((_, body), (_, value)) =>
      boundClause env owned.bsArity (optionOr owned.bsValue peel) body value)
    (zipL clauses values)
  collectRows (joinCellOf env.teDyn.dcModule.mcGraph) effects

-- A clause runs, and its value is used, at the type of the member it is a clause of.
boundClause : TcEnv -> Int -> Mono -> Expr -> Mono -> Unit
boundClause env arity member body clause =
  recordClauseFileBound env.teDyn.dcModule body arity member
  match (resultAfterArrows arity member, resultAfterArrows arity clause)
    (Some slot, Some value) =>
      recordValueFileBound env.teDyn.dcModule body slot value
    _ => ()

inferClauseValues : TcEnv ->
  Option Mono ->
  BindingSummary ->
  List (List Pat, Expr) ->
  (List (Option Loc, Mono), List EffRow)
inferClauseValues env peel owned xs0 = go xs0
  where
    go [] = ([], [])
    go (cl :: rest) =
      let ce = inferClauseEff env peel cl
      -- A clause that does not fit the member's type is reported at the value it
      -- returns.
      let value = valueSpanLoc (snd cl)
      let dyn = dynAtIfSome value env.teDyn
      -- A signed clause's parameters have met their types (`peelOntoParams`).
      let meeting = if isSome peel then [] else map (meetingAt env dyn) (fst cl)
      unifySourceDomains dyn meeting (listLen (fst cl)) owned.bsValue (fst ce)
      recordEffectBody env.teDyn.dcModule owned.bsBody (snd ce)
      let (values, effects) = go rest
      ((value, fst ce) :: values, snd ce :: effects)

-- infer one clause, returning its arrow type AND the concrete effect labels its
-- body performs (captured in a fresh collection, then the ambient restored —
-- building a closure performs nothing).  Mirrors inferLam but exposes the effect.
-- When [peel] is Some(sig source) and the clause has params, peel the
-- signature's arrow domains and zip-unify them onto the clause param types BEFORE
-- inferring the body (bidirectional checking mode).
inferClauseEff : TcEnv -> Option Mono -> (List Pat, Expr) -> (Mono, EffRow)
inferClauseEff outer peel (written, body) =
  let pats = curriedParams outer peel written
  -- The clause is located at its body, which places what a pattern has no place
  -- for and a body the parser leaves unwrapped (an application, an operator).
  let env = inBodyOf pats body (envAtIfSome (exprSpanLoc body) outer)
  let lits = takePatLits env.teDyn.dcModule ()
  let pr = inferPats env pats
  let params = peelOntoParams env peel (fst pr) pats
  let scope =
    openExistentialScope
      env.teDyn.dcModule
      (takeOpenedExistentials env.teDyn.dcModule ())
  settlePatLits env.teDyn None lits
  -- #2109: a signed clause's body is inferred AGAINST the signature's result
  -- type (result-first), so a fresh construction at a non-covariant slot meets
  -- the declaration while its own slot is still a metavariable.  See
  -- `inferExpected`.  An unsigned clause is byte-identical to before.
  let (bodyTy, bodyEff) = captureEffects
    env.teDyn.dcModule.mcCells.curEffect
    (joinCellOf env.teDyn.dcModule.mcGraph)
    (_ => match peel
      Some src => match resultAfterArrows (listLen pats) src
        Some expected =>
          inferChecked (extendPatVars env pats (snd pr)) body expected
        None => infer (extendPatVars env pats (snd pr)) body
      None => infer (extendPatVars env pats (snd pr)) body)
  closeExistentialScope env.teDyn.dcModule scope bodyTy (exprLoc body)
  (bodyArrows params bodyEff bodyTy, bodyEff)

-- The parameters of a clause.  `add(a, b) = ...` under a signature that takes
-- two parameters one after another is reported as that, and checked as `add a b`,
-- so that nothing else is said of it.
curriedParams : TcEnv -> Option Mono -> List Pat -> List Pat
curriedParams env (Some src) (written@[only]) = match stripLocP only
  PTuple ps =>
    let count = listLen ps
    let domains = peelArrows count src
    match map headTyconNameMono domains
      (Some first) :: _ if listLen domains == count
        && first /= tupleHeadTagTc count =>
        pushTypeErrorHelpFixAt
          env.teDyn.dcModule
          TTypeMismatch
          (patLoc only)
          "this definition takes one tuple, and its signature takes \{intToString count} parameters one after another"
          "write the parameters with spaces between them and no parentheses, as in `f x y = ...`"
          None
        ps
      _ => written
  _ => written
curriedParams _ _ written = written

-- For a signed clause with params, zip-unify the peeled sig
-- domains onto the inferred param types, which are the answer.  No-op for an
-- unsigned member, a value binding (no params), or a sig with no remaining arrows.
peelOntoParams : TcEnv -> Option Mono -> List Mono -> List Pat -> List Mono
peelOntoParams _env None patTypes _ = patTypes
peelOntoParams _env (Some _) patTypes [] = patTypes
peelOntoParams env (Some src) patTypes pats =
  bindParams env pats patTypes (peelArrows (listLen pats) src)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "registry") ((mem "HeadKey" true) (mem "headKeyOfCon" false) (mem "spLookup" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "refBindingId" false) (mem "BuiltinClass" true) (mem "CDeclared" true) (mem "CDeclaredPrefix" true) (mem "ConstraintReg" true) (mem "DeclaringBinder" true) (mem "WrittenContext" true) (mem "DoCtx" true) (mem "ArgumentRead" true) (mem "DynCtx" true) (mem "EnvBinding" true) (mem "GoalKind" true) (mem "HeldFieldRead" true) (mem "JoinContext" true) (mem "NumBoundaryDisposition" true) (mem "SiteKind" true) (mem "TcEnv" true) (mem "UObligation" true) (mem "ValueScheme" true) (mem "dynFor" false) (mem "GraphCtx" false) (mem "ModuleCtx" false) (mem "RecordInfo" false) (mem "RecordSubst" false) (mem "ScopedMember" false) (mem "SigVars" false) (mem "PredicateSlot" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "oncePerVars" false) (mem "containerParamScalarArg" false) (mem "monoUnboundIds" false) (mem "containsI" false) (mem "domainIsTupleOfArity" false) (mem "expectedParamTypes" false) (mem "funArity" false) (mem "headMonoNode" false) (mem "headTyconMono" false) (mem "headTyconNameMono" false) (mem "joinCellOf" false) (mem "monoHasQualifier" false) (mem "spineHeadsClash" false) (mem "tyvarId" false) (mem "litType" false) (mem "matchCol0Type" false) (mem "monoHasArrowInSlot" false) (mem "monoIsBool" false) (mem "monoScheme" false) (mem "peelArrows" false) (mem "peelQual" false) (mem "resultAfterArrows" false) (mem "atSlots" false) (mem "slotFor" false) (mem "schemeIds" false) (mem "schemeMono" false) (mem "tconBuiltin" false) (mem "tupleMono" false) (mem "tyVarNames" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "annotationRowMsg" false) (mem "appSpineName" false) (mem "bangOnBoolHelp" false) (mem "bangOnBoolMsg" false) (mem "binderNonExhaustiveMsg" false) (mem "bindOutsideDoMsg" false) (mem "calleeSpelling" false) (mem "containerArgHint" false) (mem "containerArgMsg" false) (mem "discardedValueFix" false) (mem "discardedValueMsg" false) (mem "doBindArgHint" false) (mem "doBindArgMsg" false) (mem "thenableArgHint" false) (mem "thenableArgMsg" false) (mem "i64RangeText" false) (mem "locKey" false) (mem "nonExhaustiveMatchWarning" false) (mem "lambdaCallMeantHelp" false) (mem "lambdaWhereValueMsg" false) (mem "notAFunctionHint" false) (mem "wordOperatorHint" false) (mem "notAFunctionMsg" false) (mem "notAFunctionMsgFor" false) (mem "overAppliedMsg" false) (mem "renderCallArgs" false) (mem "tyOfMsg" false) (mem "u64RangeText" false) (mem "unknownFieldMsg" false) (mem "unreachableAltWarning" false) (mem "unreachableArmWarning" false) (mem "wideAnnotateHelp" false) (mem "writtenDiag" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "callUOblsWindow" false) (mem "currentScopeStore" false) (mem "dynAtIfSome" false) (mem "envAt" false) (mem "envAtIfSome" false) (mem "mctxAt" false) (mem "wLive" false) (mem "wMark" false) (mem "wWindow" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "extendLocalLet" false) (mem "extendLocalVar" false) (mem "extendLocalVars" false) (mem "funClausePair" false) (mem "lookupBinding" false) (mem "lookupLocalFlag" false) (mem "lookupHeadRecord" false) (mem "lookupMethodRow" false) (mem "lookupVar" false) (mem "seedAlphaLets" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "erredDuring" false) (mem "noteExprPart" false) (mem "noteTypeErrorDetected" false) (mem "pushTypeError" false) (mem "pushTypeErrorHelpFixAt" false) (mem "ppTypeHere" false) (mem "recordTypeError" false) (mem "wholeExprOf" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "openScope" false) (mem "applicationRowTyped" false) (mem "bindFrom" false) (mem "calleeArrow" false) (mem "captureScope" false) (mem "enterLevel" false) (mem "exitLevel" false) (mem "freshVar" false) (mem "instantiateValueTracked" false) (mem "joinValueTypes" false) (mem "monoHasNonCovariantSlot" false) (mem "noteNumlitCtx" false) (mem "openRow" false) (mem "operandSlot" false) (mem "optionOrFresh" false) (mem "performEffect" false) (mem "poisonMismatchVars" false) (mem "unknownAtSlot" false) (mem "predicateSlotArgs" false) (mem "predicateSlotCSlots" false) (mem "recordFileValueFlow" false) (mem "refStored" false) (mem "settleFieldReads" false) (mem "settlePatLitsSince" false) (mem "settlePendingJoins" false) (mem "unify" false) (mem "unifyIn" false) (mem "unifyIntoOrd" false) (mem "unifySourceDomains" false) (mem "valueJoinOps" false) (mem "wantSlotAuthority" false) (mem "closeScope" false) (mem "lowerToCurrent" false) (mem "monoUnboundVarLevels" false))))
(DUse false (UseGroup ("types" "tc_decls_types") ((mem "signatureSpine" false))))
(DUse false (UseGroup ("types" "tc_decls") ((mem "astTypeFreshTbl" false) (mem "declaredVarMonos" false) (mem "sigVarsIn" false) (mem "instantiateSigTracked" false) (mem "sigToSchemeTvs" false) (mem "headAnnotTy" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "determineKeeping" false) (mem "goalsMark" false) (mem "equateGoalIndices" false) (mem "improveAnnotatedGoals" false) (mem "isLocalAbsName" false) (mem "localSourceName" false) (mem "pushLocalDictApp" false) (mem "uOblArgs" false))))
(DUse false (UseGroup ("types" "tc_solve_check") ((mem "localAbsSlots" false) (mem "checkWrittenContext" false) (mem "gateRefutesSigned" false) (mem "declaredPredicateSlots" false) (mem "liveCallObls" false) (mem "numConstrainedIds" false) (mem "withKnownSupers" false))))
(DUse false (UseGroup ("types" "tc_shadow") ((mem "methodCellOf" false) (mem "standaloneValueBinding" false))))
(DUse false (UseGroup ("types" "tc_effects") ((mem "DeclaredBy" true) (mem "DeclaredContract" true) (mem "declareContract" false) (mem "instantiatedIndices" false) (mem "finishValueEffectsKeeping" false) (mem "beginEffectSummaryScope" false) (mem "collectProducedSummary" false) (mem "freshEffectSummary" false) (mem "localBindingSummary" false) (mem "notePerformSite" false) (mem "recordEffectBody" false) (mem "registerLocalAbsIf" false) (mem "registerLocalGroupAbs" false) (mem "argumentAuthority" false))))
(DUse false (UseGroup ("types" "tc_grants") ((mem "appSpineArgCount" false) (mem "grantOnlyBindingId" false) (mem "recordCallFileBound" false) (mem "recordCompositionFileBound" false) (mem "rowMayBoundCall" false) (mem "recordClauseFileBound" false) (mem "recordGrantOcc" false) (mem "recordInstanceFileBound" false) (mem "recordValueFileBound" false))))
(DUse false (UseGroup ("types" "tc_occurrence") ((mem "bindingDeclaredAt" false) (mem "inferDeclaredDictAt" false) (mem "inferDictAtFound" false) (mem "inferMethodAtCell" false) (mem "inferNumLit" false) (mem "inferWideLit" false) (mem "noteDeclaration" false) (mem "instantiateVarTrackedDeclared" false) (mem "instantiateVarTrackedWithSubst" false) (mem "isGrantOnlyEv" false) (mem "markNumlitOpTaint" false) (mem "maybeStandaloneValueMono" false) (mem "methodOmittedVars" false) (mem "recordBinopGoals" false) (mem "recordIfaceObligation" false) (mem "recordMethodObligationGuarded" false) (mem "recordMethodObligationOwned" false) (mem "recordNegatedLitRange" false) (mem "recordUnopSite" false) (mem "siteHeadCell" false) (mem "siteRouteCell" false) (mem "missedOccurrence" false) (mem "unboundVarFresh" false))))
(DUse false (UseGroup ("types" "tc_groups") ((mem "GoalMarks" true) (mem "checkAnnotTooGeneral" false) (mem "checkLetGroupCycles" false) (mem "checkRecBindNonFunction" false) (mem "checkRecursiveValue" false) (mem "constraintVarArgMonos" false) (mem "constraintVarIfaceMonos" false) (mem "exprLoc" false) (mem "genLocalBinding" false) (mem "generalizeGroup" false) (mem "isNonexpansive" false) (mem "letBindGeneralizes" false) (mem "letGroupComponents" false) (mem "localIsValue" false) (mem "deferQuantified" false) (mem "recordSchemeContext" false) (mem "refuseOpenedContext" false) (mem "residualsOf" false) (mem "inferredContext" false) (mem "sccProtectedSignatureIds" false) (mem "sigConstraintArgTys" false) (mem "sigConstraints" false))))
(DUse false (UseGroup ("types" "tc_pat") ((mem "bindParams" false) (mem "bindPat" false) (mem "closeExistentialScope" false) (mem "extendPatVars" false) (mem "inferPat" false) (mem "inferPats" false) (mem "meetingAt" false) (mem "openExistentialScope" false) (mem "patOpensExistentials" false) (mem "recordLetBindType" false) (mem "recordHoverBinder" false) (mem "recordLocalBind" false) (mem "settlePatLits" false) (mem "takeOpenedExistentials" false) (mem "takePatLits" false))))
(DUse false (UseGroup ("types" "tc_infer_records") ((mem "assignedFieldNames" false) (mem "checkMissingFields" false) (mem "checkRepeatedFields" false) (mem "fieldAssignNamePair" false) (mem "fieldReadWaits" false) (mem "fieldSelectionWellTyped" false) (mem "fieldTypeOf" false) (mem "firstFieldName" false) (mem "inferFieldOfRecord" false) (mem "instantiateRecordPacking" false) (mem "instantiateRecordUpdate" false) (mem "recordFieldMap" false) (mem "recordFieldNames" false) (mem "receiverDeclaresField" false) (mem "recordUpdateWellTyped" false) (mem "resolveFieldRecord" false) (mem "stampedRecordHead" false) (mem "substRecordField" false) (mem "unknownRecordFresh" false) (mem "valueReadWaits" false) (mem "variantUpdateBase" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "isWildPat" false) (mem "patHasOr" false) (mem "patLoc" false) (mem "stripLocP" false) (mem "OpPlace" true) (mem "stripLocE" false) (mem "noDeclLoc" false) (mem "Arm" true) (mem "BinderId" true) (mem "DoStmt" true) (mem "EvId" true) (mem "Expr" true) (mem "FieldAssign" true) (mem "Guard" true) (mem "Ident" true) (mem "LetBind" true) (mem "Lit" true) (mem "Loc" true) (mem "NameRef" true) (mem "Ns" true) (mem "Pat" true) (mem "Route" true) (mem "TabKey" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "intMinLiteralHelp" false) (mem "intMinLiteralMsg" false) (mem "isI64Head" false) (mem "isPreludeSpelling" false) (mem "preludeQualified" false) (mem "isU64Head" false) (mem "letBindName" false) (mem "orElseLoc" false) (mem "taggedFixedRange" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" true) (mem "EffRow" true) (mem "collectRows" false) (mem "effrowLabels" false) (mem "joinRows" false) (mem "pureRow" false))))
(DUse false (UseGroup ("types" "repr") ((mem "AuthResidual" true) (mem "Mono" true) (mem "Scheme" true) (mem "Tyvar" true) (mem "VecObl" false) (mem "normalize" false) (mem "ppMono" false) (mem "tupleHeadTagTc" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "authDomainTop" false))))
(DUse false (UseGroup ("types" "effect_bindings") ((mem "BindingSummary" true) (mem "bodyArrows" false) (mem "bodyRowAt" false) (mem "newBindingSummary" false))))
(DUse false (UseGroup ("types" "evidence_complete") ((mem "Inner" true))))
(DUse false (UseGroup ("types" "scopes") ((mem "ScopeOwner" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omSize" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" true) (mem "Behind" true))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "orElseOpt" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "joinWith" false) (mem "listLen" false) (mem "reverseL" false) (mem "splitOnChar" false) (mem "zipL" false) (mem "filterList" false))))
(DUse false (UseGroup ("types" "effect_infer") ((mem "captureEffects" false))))
(DUse false (UseGroup ("frontend" "exhaust") ((mem "HeadRows" true) (mem "desugarPat" false) (mem "Oracle" false) (mem "escapesHeads" false) (mem "headKey" false) (mem "noHeadRows" false) (mem "noteHeads" false) (mem "oGetCtors" false) (mem "oracleForPats" false) (mem "patHasRange" false) (mem "patUnreachable" false) (mem "renderWitness" false) (mem "respelledWitness" false) (mem "unreachableAlts" false) (mem "useful" false) (mem "usefulWitness" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "exprSpanLoc" false) (mem "joinLocs" false))))
(DUse false (UseGroup ("types" "module_interface") ((mem "forgetLocalRows" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "last" false) (mem "partition" false) (mem "somes" false))))
(DUse false (UseGroup ("types" "effect_values") ((mem "joinProducedEnvelope" false))))
(DUse false (UseAlias ("types" "scopes") "Scopes"))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "infer" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyCon "Mono"))))
(DFunDef false "infer" ((PVar "_env") (PCon "ELit" (PVar "l"))) (EApp (EVar "litType") (EVar "l")))
(DFunDef false "infer" ((PVar "env") (PCon "ENumLit" (PVar "n") (PVar "ev") PWild)) (EApp (EApp (EApp (EVar "inferNumLit") (EVar "env")) (EVar "n")) (EVar "ev")))
(DFunDef false "infer" ((PVar "env") (PCon "EWideLit" (PVar "hi") (PVar "lo") (PVar "ev") (PVar "lx"))) (EApp (EApp (EApp (EApp (EApp (EVar "inferWideLit") (EVar "env")) (EVar "hi")) (EVar "lo")) (EVar "ev")) (EVar "lx")))
(DFunDef false "infer" ((PVar "env") (PCon "EVar" (PVar "x"))) (EApp (EApp (EVar "inferVar") (EVar "env")) (EVar "x")))
(DFunDef false "infer" ((PVar "env") (PCon "ERef" (PVar "x") (PVar "r"))) (EApp (EApp (EApp (EVar "inferRef") (EVar "env")) (EVar "x")) (EVar "r")))
(DFunDef false "infer" ((PVar "env") (PCon "EApp" (PVar "f") (PVar "x"))) (EApp (EApp (EApp (EVar "inferAppExpr") (EVar "env")) (EVar "f")) (EVar "x")))
(DFunDef false "infer" ((PVar "env") (PCon "ELam" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EVar "inferLam") (EVar "env")) (EVar "pats")) (EVar "body")))
(DFunDef false "infer" ((PVar "env") (PCon "ELet" PWild (PVar "isFun") (PVar "pat") (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferLet") (EVar "env")) (EVar "None")) (EVar "isFun")) (EVar "pat")) (EVar "e1")) (EVar "e2")))
(DFunDef false "infer" ((PVar "env") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "inferLetGroup") (EVar "env")) (EVar "None")) (EVar "binds")) (EVar "body")))
(DFunDef false "infer" ((PVar "env") (PCon "EIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EApp (EApp (EVar "inferIf") (EVar "env")) (EVar "None")) (EVar "c")) (EVar "t")) (EVar "e")))
(DFunDef false "infer" ((PVar "env") (PCon "EMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EApp (EApp (EVar "inferMatch") (EVar "env")) (EVar "None")) (EVar "scrut")) (EVar "arms")))
(DFunDef false "infer" ((PVar "env") (PCon "ETuple" (PVar "es"))) (EApp (EApp (EVar "inferTuple") (EVar "env")) (EVar "es")))
(DFunDef false "infer" ((PVar "env") (PCon "EListLit" (PVar "es"))) (EApp (EApp (EVar "inferListLit") (EVar "env")) (EVar "es")))
(DFunDef false "infer" ((PVar "env") (PCon "EAnnot" (PVar "e") (PVar "ty"))) (EApp (EApp (EApp (EVar "inferAnnot") (EVar "env")) (EVar "e")) (EVar "ty")))
(DFunDef false "infer" ((PVar "env") (PCon "EBinOp" (PVar "op") (PVar "l") (PVar "r") (PCon "OpPlace" PWild (PVar "ev")))) (EApp (EApp (EApp (EApp (EApp (EVar "inferBinopE") (EVar "env")) (EVar "ev")) (EVar "op")) (EVar "l")) (EVar "r")))
(DFunDef false "infer" ((PVar "env") (PCon "EUnOp" (PVar "op") (PVar "e") (PCon "OpPlace" (PVar "at") (PVar "ev")))) (EApp (EApp (EApp (EApp (EVar "inferUnopE") (EApp (EApp (EVar "envAtIfSome") (EApp (EApp (EVar "unopSpanLoc") (EVar "at")) (EVar "e"))) (EVar "env"))) (EVar "ev")) (EVar "op")) (EVar "e")))
(DFunDef false "infer" ((PVar "env") (PCon "EInfix" (PVar "op") (PVar "l") (PVar "r"))) (EApp (EApp (EApp (EApp (EVar "inferInfix") (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r")))
(DFunDef false "infer" ((PVar "env") (PCon "ERecordCreate" (PVar "name") (PVar "org") (PVar "fields"))) (EApp (EApp (EApp (EApp (EVar "inferRecordCreate") (EVar "env")) (EVar "name")) (EVar "org")) (EVar "fields")))
(DFunDef false "infer" ((PVar "env") (PCon "EFieldAccess" (PVar "e") (PVar "fname") (PVar "ev"))) (EApp (EApp (EApp (EApp (EVar "inferFieldAccess") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "e"))) (EVar "env"))) (EVar "e")) (EVar "fname")) (EVar "ev")))
(DFunDef false "infer" ((PVar "env") (PCon "ERecordUpdate" (PVar "base") (PVar "fields") (PVar "ev"))) (EApp (EApp (EApp (EApp (EVar "inferRecordUpdate") (EVar "env")) (EVar "base")) (EVar "fields")) (EVar "ev")))
(DFunDef false "infer" ((PVar "env") (PCon "EVariantUpdate" (PVar "cname") (PVar "org") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EApp (EApp (EVar "inferVariantUpdate") (EVar "env")) (EVar "cname")) (EVar "org")) (EVar "base")) (EVar "fields")))
(DFunDef false "infer" ((PVar "env") (PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EApp (EVar "inferBlock") (EVar "env")) (EVar "None")) (EVar "stmts")))
(DFunDef false "infer" ((PVar "env") (PCon "EMethodAt" (PVar "name") PWild (PVar "ev"))) (EApp (EApp (EApp (EVar "inferMethodAtCell") (EVar "env")) (EVar "name")) (EApp (EApp (EVar "methodCellOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "ev"))))
(DFunDef false "infer" ((PVar "env") (PCon "EDictAt" (PVar "name") PWild (PVar "ev"))) (EApp (EApp (EApp (EVar "inferGrantedAt") (EVar "env")) (EVar "name")) (EVar "ev")))
(DFunDef false "infer" ((PVar "env") (PCon "EArrayLit" (PVar "es"))) (EApp (EApp (EVar "inferArrayLit") (EVar "env")) (EVar "es")))
(DFunDef false "infer" ((PVar "env") (PCon "ERangeList" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EApp (EApp (EVar "inferIntRange") (EVar "env")) (EVar "lo")) (EVar "hi")) (EApp (EVar "tconBuiltin") (ELit (LString "List")))))
(DFunDef false "infer" ((PVar "env") (PCon "ERangeArray" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EApp (EApp (EVar "inferIntRange") (EVar "env")) (EVar "lo")) (EVar "hi")) (EApp (EVar "tconBuiltin") (ELit (LString "Array")))))
(DFunDef false "infer" ((PVar "env") (PCon "EHeadAnnot" (PVar "e") (PVar "ty"))) (EApp (EApp (EApp (EVar "inferHeadAnnot") (EVar "env")) (EVar "e")) (EVar "ty")))
(DFunDef false "infer" ((PVar "env") (PCon "ELoc" (PVar "l") (PVar "e"))) (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "envAt") (EApp (EVar "Some") (EVar "l"))) (EVar "env"))) (DoLet false false (PVar "ty") (EApp (EApp (EVar "infer") (EVar "at")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "name")) (EApp (EApp (EApp (EApp (EVar "recordOccurrenceFileBound") (EVar "at")) (EApp (EApp (EVar "ELoc") (EVar "l")) (EVar "e"))) (EVar "name")) (EVar "ty")))) (EApp (EVar "occurrenceName") (EVar "e")))) (DoExpr (EVar "ty"))))
(DFunDef false "infer" ((PVar "env") (PCon "EDoOrigin" (PVar "l") (PVar "e"))) (EApp (EApp (EVar "infer") (EApp (EApp (EApp (EVar "inDoChain") (EVar "env")) (EVar "l")) (EVar "e"))) (EVar "e")))
(DFunDef false "infer" ((PVar "env") (POr (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild))) (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit)))
(DFunDef false "infer" ((PVar "_env") PWild) (EApp (EVar "panic") (ELit (LString "typecheck: unsupported expression"))))
(DTypeSig false "inDoChain" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyCon "TcEnv")))))
(DFunDef false "inDoChain" ((PVar "env") (PVar "l") (PVar "e")) (EBlock (DoExpr (EIf (EApp (EVar "isDoLoweredAndThenCalleeExpr") (EApp (EApp (EVar "EDoOrigin") (EVar "l")) (EVar "e"))) (EApp (EVar "noteDoStatement") (EFieldAccess (EVar "env") "teDyn")) (ELit LUnit))) (DoLet false false (PVar "doCtx") (ERecordCreate "DoCtx" ((fa "doLoc" (EVar "l")) (fa "doDeferred" (EApp (EVar "doChainIsDeferred") (EVar "e"))) (fa "doReported" (EApp (EVar "Ref") (EVar "False"))) (fa "doUnitReported" (EApp (EVar "Ref") (EVar "False")))))) (DoExpr (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcDo" (EApp (EVar "Some") (EVar "doCtx")))))))))))
(DTypeSig false "doChainIsDeferred" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "doChainIsDeferred" ((PCon "EApp" (PVar "f") PWild)) (EApp (EVar "doChainIsDeferred") (EVar "f")))
(DFunDef false "doChainIsDeferred" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "doChainIsDeferred") (EVar "e")))
(DFunDef false "doChainIsDeferred" ((PCon "EDoOrigin" PWild (PCon "EVar" (PVar "x")))) (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "deferThen"))) (EVar "x")))
(DFunDef false "doChainIsDeferred" ((PCon "EDoOrigin" PWild (PCon "ERef" (PVar "x") PWild))) (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "deferThen"))) (EVar "x")))
(DFunDef false "doChainIsDeferred" ((PCon "EDoOrigin" PWild (PCon "EMethodAt" (PVar "x") PWild PWild))) (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "deferThen"))) (EVar "x")))
(DFunDef false "doChainIsDeferred" ((PCon "EDoOrigin" PWild (PCon "EDictAt" (PVar "x") PWild PWild))) (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "deferThen"))) (EVar "x")))
(DFunDef false "doChainIsDeferred" (PWild) (EVar "False"))
(DTypeSig false "inferArrayLit" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Mono"))))
(DFunDef false "inferArrayLit" ((PVar "env") (PVar "es")) (EBlock (DoLet false false (PVar "produced") (EApp (EApp (EVar "inferProduced") (EVar "env")) (EVar "es"))) (DoLet false false (PVar "elem") (EApp (EApp (EApp (EVar "joinValueTypes") (EFieldAccess (EVar "env") "teDyn")) (EVar "JoinArray")) (EVar "produced"))) (DoExpr (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EApp (EApp (EVar "zipL") (EVar "es")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "produced")))) (EVar "elem"))) (DoExpr (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "Array")))) (EVar "elem")))))
(DTypeSig false "inferIntRange" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferIntRange" ((PVar "env") (PVar "lo") (PVar "hi") (PVar "container")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "lo"))) (EApp (EVar "tconBuiltin") (ELit (LString "Int"))))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "hi"))) (EApp (EVar "tconBuiltin") (ELit (LString "Int"))))) (DoExpr (EApp (EApp (EVar "TApp") (EVar "container")) (EApp (EVar "tconBuiltin") (ELit (LString "Int")))))))
(DTypeSig false "forgetLocalAbs" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "forgetLocalAbs" ((PVar "gctx") (PVar "name")) (EApp (EApp (EApp (EVar "forgetLocalRows") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "localAbs")) (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "grants")) (EVar "name")))
(DTypeSig false "openLocalScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "ScopeId"))))
(DFunDef false "openLocalScope" ((PVar "mctx") (PVar "name")) (EBlock (DoLet false false (PVar "parent") (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "sid") (EApp (EApp (EApp (EApp (EApp (EVar "Scopes.freshScope") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EApp (EVar "Some") (EVar "parent"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EFieldAccess (EApp (EApp (EVar "Scopes.scopeFrame") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EVar "parent")) "sfModuleId")) (EApp (EVar "LocalBindingOwner") (EVar "name")))) (DoExpr (EApp (EApp (EVar "openScope") (EVar "mctx")) (EVar "sid"))) (DoExpr (EVar "sid"))))
(DTypeSig false "openLocalScopeIf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ScopeId")))))
(DFunDef false "openLocalScopeIf" ((PVar "mctx") (PVar "name")) (EIf (EApp (EVar "isLocalAbsName") (EVar "name")) (EBlock (DoExpr (EApp (EApp (EVar "forgetLocalAbs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "name"))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EVar "openLocalScope") (EVar "mctx")) (EVar "name"))))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "closeLocalScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "ScopeId")) (TyCon "Unit"))))
(DFunDef false "closeLocalScope" ((PVar "mctx") (PCon "Some" PWild)) (EApp (EApp (EVar "closeScope") (EVar "mctx")) (ELit LUnit)))
(DFunDef false "closeLocalScope" ((PVar "_mctx") (PCon "None")) (ELit LUnit))
(DTypeSig false "inferLocalDictAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Mono")))))
(DFunDef false "inferLocalDictAt" ((PVar "env") (PVar "name") (PVar "ev")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph") "graphRun") "localAbs") "lasBinders") "value")) (arm (PCon "Some" (PCon "Some" (PVar "la"))) () (EMatch (EApp (EApp (EVar "lookupVar") (EVar "env")) (EVar "name")) (arm (PCon "Some" (PVar "s")) () (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EApp (EApp (EVar "instantiateVarTrackedWithSubst") (EVar "env")) (EVar "name")) (ELit (LInt 0))) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushLocalDictApp") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "ev")) (EVar "la")) (EFieldAccess (EVar "inst") "mtiSubstitution")) (EApp (EApp (EVar "captureScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcLoc")) (EFieldAccess (EVar "inst") "mtiBody"))) (DoExpr (EFieldAccess (EVar "inst") "mtiBody")))) (arm (PCon "None") () (EApp (EApp (EVar "unboundVarFresh") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name"))))) (arm (PCon "Some" (PCon "None")) () (EApp (EApp (EApp (EVar "inferVarId") (EVar "env")) (EVar "name")) (ELit (LInt 0)))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordLocalRecOcc") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "ev"))) (DoExpr (EApp (EApp (EApp (EVar "inferVarId") (EVar "env")) (EVar "name")) (ELit (LInt 0))))))))
(DTypeSig false "recordLocalRecOcc" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Unit")))))
(DFunDef false "recordLocalRecOcc" ((PVar "mctx") (PVar "name") (PVar "ev")) (EBlock (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "localAbs")) (DoLet false false (PVar "occs") (EBinOp "::" (ETuple (EVar "ev") (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit)) (EFieldAccess (EVar "mctx") "mcLoc")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "st") "lasRecOccs") "value"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "lasRecOccs")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "occs")) (EFieldAccess (EFieldAccess (EVar "st") "lasRecOccs") "value"))))))
(DTypeSig false "inferDictAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Mono")))))
(DFunDef false "inferDictAt" ((PVar "env") (PVar "name") (PVar "ev")) (EIf (EApp (EVar "isLocalAbsName") (EVar "name")) (EApp (EApp (EApp (EVar "inferLocalDictAt") (EVar "env")) (EVar "name")) (EVar "ev")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "inferGlobalDictAt") (EVar "env")) (EVar "name")) (EVar "ev")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "inferGlobalDictAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Mono")))))
(DFunDef false "inferGlobalDictAt" ((PVar "env") (PVar "name") (PVar "ev")) (EMatch (EApp (EApp (EVar "lookupVar") (EVar "env")) (EVar "name")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "missedOccurrence") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit (LString "unbound constrained fn"))) (EVar "name"))) (arm (PCon "Some" (PVar "scheme")) () (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EApp (EVar "instantiateValueTracked") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "scheme"))) (DoLet false false (PVar "occurrence") (ETuple (EFieldAccess (EVar "inst") "mtiBody") (EFieldAccess (EFieldAccess (EVar "inst") "mtiSubstitution") "misTypeSubst"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "bindingDeclaredAt") (EVar "env")) (EVar "name")) (EVar "inst")) (arm (PCon "Some" (PVar "dc")) () (EApp (EApp (EApp (EApp (EApp (EVar "inferDeclaredDictAt") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "ev")) (EVar "dc")) (EVar "occurrence"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "inferDictAtFound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "ev")) (EVar "inst")))))))))
(DTypeSig false "inferGrantedAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Mono")))))
(DFunDef false "inferGrantedAt" ((PVar "env") (PVar "name") (PVar "ev")) (EBlock (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph") "graphRun") "grants")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "gsLastInst")) (EVar "None"))) (DoLet false false (PVar "t") (EIf (EApp (EApp (EVar "isGrantOnlyEv") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "ev")) (EApp (EApp (EApp (EVar "inferVarId") (EVar "env")) (EVar "name")) (EApp (EApp (EVar "grantOnlyBindingId") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name"))) (EApp (EApp (EApp (EVar "inferDictAt") (EVar "env")) (EVar "name")) (EVar "ev")))) (DoExpr (EMatch (EFieldAccess (EFieldAccess (EVar "st") "gsLastInst") "value") (arm (PCon "Some" (PTuple (PVar "scheme") (PVar "subst") (PVar "rows"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordGrantOcc") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "ev")) (EVar "scheme")) (EVar "subst")) (EVar "rows"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EVar "t"))))
(DTypeSig false "inferBlock" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyCon "Mono")))))
(DFunDef false "inferBlock" ((PVar "_env") PWild (PList)) (EApp (EVar "tconBuiltin") (ELit (LString "Unit"))))
(DFunDef false "inferBlock" ((PVar "env") (PVar "want") (PList (PVar "s"))) (EApp (EApp (EApp (EVar "inferLastStmt") (EVar "env")) (EVar "want")) (EVar "s")))
(DFunDef false "inferBlock" ((PVar "env") (PVar "want") (PCons (PVar "s") (PVar "rest"))) (EApp (EApp (EApp (EVar "inferBlock") (EApp (EApp (EVar "inferStmt") (EVar "env")) (EVar "s"))) (EVar "want")) (EVar "rest")))
(DTypeSig false "inferLastStmt" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "DoStmt") (TyCon "Mono")))))
(DFunDef false "inferLastStmt" ((PVar "env") (PVar "want") (PCon "DoExpr" (PVar "e"))) (EApp (EApp (EApp (EVar "inferTails") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "e"))) (EVar "env"))) (EVar "want")) (EVar "e")))
(DFunDef false "inferLastStmt" ((PVar "env") PWild (PVar "s")) (EBlock (DoLet false false PWild (EApp (EApp (EVar "inferStmt") (EVar "env")) (EVar "s"))) (DoExpr (EApp (EVar "tconBuiltin") (ELit (LString "Unit"))))))
(DTypeSig false "inferStmt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "DoStmt") (TyCon "TcEnv"))))
(DFunDef false "inferStmt" ((PVar "outer") (PVar "s")) (EApp (EApp (EVar "envAt") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "outer") "teDyn") "dcModule") "mcLoc")) (EApp (EApp (EVar "inferStmtAt") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "stmtSpanLoc") (EVar "s"))) (EVar "outer"))) (EVar "s"))))
(DTypeSig false "stmtSpanLoc" (TyFun (TyCon "DoStmt") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "stmtSpanLoc" ((PCon "DoExpr" (PVar "e"))) (EApp (EVar "exprSpanLoc") (EVar "e")))
(DFunDef false "stmtSpanLoc" ((PCon "DoLet" PWild PWild PWild (PVar "e") PWild)) (EApp (EVar "exprSpanLoc") (EVar "e")))
(DFunDef false "stmtSpanLoc" ((PCon "DoAssign" PWild (PVar "e"))) (EApp (EVar "exprSpanLoc") (EVar "e")))
(DFunDef false "stmtSpanLoc" ((PCon "DoBind" PWild (PVar "e"))) (EApp (EVar "exprSpanLoc") (EVar "e")))
(DTypeSig false "inferStmtAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "DoStmt") (TyCon "TcEnv"))))
(DFunDef false "inferStmtAt" ((PVar "env") (PCon "DoExpr" (PVar "e"))) (EBlock (DoLet false false (PVar "oblN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls"))) (DoLet false false (PVar "t") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkStmtNotDiscarded") (EFieldAccess (EVar "env") "teDyn")) (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls")) (EVar "oblN0"))) (EVar "t")) (EVar "e"))) (DoExpr (EVar "env"))))
(DFunDef false "inferStmtAt" ((PVar "env") (PCon "DoLet" PWild (PCon "True") (PCon "PVar" (PVar "x") (PVar "xloc") (PVar "bid")) (PVar "e") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "blockRecLet") (EVar "env")) (EVar "x")) (EApp (EVar "Some") (EVar "xloc"))) (EVar "bid")) (EVar "e")))
(DFunDef false "inferStmtAt" ((PVar "env") (PCon "DoLet" PWild PWild (PVar "pat") (PVar "e") PWild)) (EApp (EApp (EApp (EVar "blockLet") (EVar "env")) (EVar "pat")) (EVar "e")))
(DFunDef false "inferStmtAt" ((PVar "env") (PCon "DoAssign" (PVar "x") (PVar "e"))) (EApp (EApp (EApp (EVar "extendLocalVar") (EVar "env")) (EVar "x")) (EApp (EVar "monoScheme") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e")))))
(DFunDef false "inferStmtAt" ((PVar "env") (PCon "DoBind" (PVar "pat") (PVar "e"))) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))) (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "TBindOutsideDo")) (EVar "bindOutsideDoMsg"))) (DoLet false false (PVar "lits") (EApp (EApp (EVar "takePatLits") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPat") (EVar "env")) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "bindPat") (EVar "env")) (EVar "pat")) (EApp (EVar "fst") (EVar "pr"))) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EVar "settlePatLits") (EFieldAccess (EVar "env") "teDyn")) (EApp (EVar "patLoc") (EVar "pat"))) (EVar "lits"))) (DoExpr (EApp (EApp (EApp (EVar "extendPatVars") (EVar "env")) (EListLit (EVar "pat"))) (EApp (EVar "snd") (EVar "pr"))))))
(DTypeSig false "checkStmtNotDiscarded" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyCon "Mono") (TyFun (TyCon "Expr") (TyCon "Unit"))))))
(DFunDef false "checkStmtNotDiscarded" ((PVar "dyn") (PVar "stmtObls") (PVar "t") (PVar "e")) (EIf (EApp (EApp (EVar "isInPlaceIndexAssign") (EVar "t")) (EVar "e")) (ELit LUnit) (EIf (EVar "otherwise") (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TCon" (PLit (LString "Unit")) PWild) () (ELit LUnit)) (arm (PCon "TVar" (PVar "cell")) () (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Unbound" (PVar "id") PWild) () (EIf (EApp (EApp (EVar "containsI") (EVar "id")) (EApp (EVar "numConstrainedIds") (EVar "stmtObls"))) (EApp (EApp (EApp (EVar "pushDiscardedValueDesc") (EFieldAccess (EVar "dyn") "dcModule")) (ELit (LString "a number"))) (EVar "e")) (EIf (EApp (EVar "isSetIndexMethod") (EVar "e")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "indexDiscardsHeld")) (EBinOp "::" (ETuple (EVar "t") (EFieldAccess (EVar "dyn") "dcModule") (EVar "e")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "indexDiscardsHeld") "value"))) (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "t")) (EApp (EVar "tconBuiltin") (ELit (LString "Unit"))))))) (arm (PCon "Link" PWild) () (EApp (EVar "panic") (ELit (LString "checkStmtNotDiscarded: normalize left a Link")))))) (arm (PVar "nt") () (EApp (EApp (EApp (EVar "pushDiscardedValueError") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "nt")) (EVar "e")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "settleIndexDiscards" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyCon "Unit"))))
(DFunDef false "settleIndexDiscards" ((PVar "mctx") (PVar "final")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "indexDiscardsHeld") "value") (arm (PList) () (ELit LUnit)) (arm (PVar "held") () (EBlock (DoLet false false (PTuple (PVar "due") (PVar "kept")) (EApp (EApp (EVar "partition") (ELam ((PTuple (PVar "container") PWild PWild)) (EBinOp "||" (EVar "final") (EApp (EVar "isSome") (EApp (EVar "headTyconMono") (EApp (EVar "normalize") (EVar "container"))))))) (EVar "held"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "indexDiscardsHeld")) (EVar "kept"))) (DoExpr (EApp (EApp (EVar "each") (EVar "judgeIndexDiscard")) (EApp (EVar "reverseL") (EVar "due"))))))))
(DTypeSig false "judgeIndexDiscard" (TyFun (TyTuple (TyCon "Mono") (TyCon "ModuleCtx") (TyCon "Expr")) (TyCon "Unit")))
(DFunDef false "judgeIndexDiscard" ((PTuple (PVar "container") (PVar "at") (PVar "e"))) (EMatch (EApp (EVar "normalize") (EVar "container")) (arm (PCon "TCon" (PLit (LString "Unit")) PWild) () (ELit LUnit)) (arm (PVar "nt") () (EIf (EApp (EVar "not") (EApp (EApp (EVar "isInPlaceIndexAssign") (EVar "nt")) (EVar "e"))) (EApp (EApp (EApp (EVar "pushDiscardedValueError") (EVar "at")) (EVar "nt")) (EVar "e")) (ELit LUnit)))))
(DTypeSig false "isInPlaceIndexAssign" (TyFun (TyCon "Mono") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "isInPlaceIndexAssign" ((PVar "t") (PVar "e")) (EBinOp "&&" (EApp (EVar "isSetIndexMethod") (EVar "e")) (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "headTyconMono") (EVar "t"))))) (EVar "inPlaceIndexMutTypes"))))
(DTypeSig false "inPlaceIndexMutTypes" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "HeadKey"))))
(DFunDef false "inPlaceIndexMutTypes" () (EListLit (EApp (EVar "Some") (EApp (EApp (EVar "headKeyOfCon") (EVar "OriginBuiltin")) (ELit (LString "Array")))) (EApp (EVar "Some") (EApp (EApp (EVar "headKeyOfCon") (EApp (EVar "OriginModule") (ELit (LString "vector")))) (ELit (LString "Vector"))))))
(DTypeSig false "isSetIndexMethod" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isSetIndexMethod" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "isSetIndexMethod") (EVar "e")))
(DFunDef false "isSetIndexMethod" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "isSetIndexMethod") (EVar "e")))
(DFunDef false "isSetIndexMethod" ((PCon "EAnnot" (PVar "e") PWild)) (EApp (EVar "isSetIndexMethod") (EVar "e")))
(DFunDef false "isSetIndexMethod" ((PCon "EApp" (PVar "f") PWild)) (EApp (EVar "isSetIndexMethod") (EVar "f")))
(DFunDef false "isSetIndexMethod" ((PCon "EMethodRef" (PVar "n"))) (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "setIndex"))) (EVar "n")))
(DFunDef false "isSetIndexMethod" ((PCon "EMethodAt" (PVar "n") PWild PWild)) (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "setIndex"))) (EVar "n")))
(DFunDef false "isSetIndexMethod" ((PCon "EVar" (PVar "n"))) (EBinOp "==" (EVar "n") (EApp (EVar "preludeQualified") (ELit (LString "setIndex")))))
(DFunDef false "isSetIndexMethod" ((PCon "ERef" (PVar "n") PWild)) (EBinOp "==" (EVar "n") (EApp (EVar "preludeQualified") (ELit (LString "setIndex")))))
(DFunDef false "isSetIndexMethod" ((PCon "EVarAt" (PVar "n") PWild)) (EBinOp "==" (EVar "n") (EApp (EVar "preludeQualified") (ELit (LString "setIndex")))))
(DFunDef false "isSetIndexMethod" (PWild) (EVar "False"))
(DTypeSig false "pushDiscardedValueError" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Expr") (TyCon "Unit")))))
(DFunDef false "pushDiscardedValueError" ((PVar "mctx") (PVar "nt") (PVar "e")) (EBlock (DoLet false false (PTuple (PVar "help") (PVar "fix")) (EMatch (EApp (EVar "headTyconNameMono") (EVar "nt")) (arm (PCon "Some" (PLit (LString "Result"))) () (ETuple (ELit (LString "propagate the error, or name the discard with `bestEffort \"<reason>\"`")) (EVar "None"))) (arm (PCon "Some" (PLit (LString "Option"))) () (ETuple (ELit (LString "handle the `None` case, rather than discarding the value")) (EVar "None"))) (arm PWild () (EApp (EApp (EVar "otherDiscardHelp") (EVar "nt")) (EVar "e"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TDiscardedValue")) (EApp (EVar "exprSpanLoc") (EVar "e"))) (EApp (EVar "discardedValueMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTypeHere") (EVar "mctx")) (EVar "nt")))) (ELit (LString "`"))))) (EVar "help")) (EVar "fix")))))
(DTypeSig false "otherDiscardHelp" (TyFun (TyCon "Mono") (TyFun (TyCon "Expr") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String")))))))
(DFunDef false "otherDiscardHelp" ((PVar "nt") (PVar "e")) (EIf (EApp (EVar "isTestExpectation") (EVar "nt")) (ETuple (ELit (LString "a test has one expectation, its value, so this check would be skipped; combine the checks with `expectAll [...]`")) (EVar "None")) (EIf (EBinOp "&&" (EApp (EVar "isSetIndexMethod") (EVar "e")) (EApp (EVar "isNone") (EApp (EVar "headTyconMono") (EVar "nt")))) (ETuple (ELit (LString "the container's type is not known here, and assigning to an index of one that is not changed in place loses the update; annotate it, as in `(c : Array Int)`")) (EVar "None")) (EIf (EApp (EVar "isSetIndexMethod") (EVar "e")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "assigning to an index returns the updated `")) (EApp (EVar "$core.display") (EApp (EVar "ppMono") (EVar "nt")))) (ELit (LString "`; bind it, as in `let updated = c[k] := v`"))) (EVar "None")) (EIf (EBinOp "==" (EApp (EVar "ppMono") (EVar "nt")) (ELit (LString "List Unit"))) (ETuple (ELit (LString "to run a function on each element for its effect, write `each f xs`, which has type Unit")) (EVar "None")) (EIf (EVar "otherwise") (ETuple (ELit (LString "bind it with `let _ = ...` if dropping the value is intentional")) (EApp (EVar "discardedValueFix") (EApp (EVar "exprLoc") (EVar "e")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "isTestExpectation" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "isTestExpectation" ((PVar "t")) (EMatch (EApp (EVar "headMonoNode") (EVar "t")) (arm (PCon "TCon" (PLit (LString "Expectation")) (PCon "OriginModule" (PLit (LString "test")))) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "pushDiscardedValueDesc" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Unit")))))
(DFunDef false "pushDiscardedValueDesc" ((PVar "mctx") (PVar "desc") (PVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TDiscardedValue")) (EApp (EVar "exprSpanLoc") (EVar "e"))) (EApp (EVar "discardedValueMsg") (EVar "desc"))) (ELit (LString "bind it with `let _ = ...` if dropping the value is intentional"))) (EApp (EVar "discardedValueFix") (EApp (EVar "exprLoc") (EVar "e")))))
(DTypeSig false "blockRecLet" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "BinderId") (TyFun (TyCon "Expr") (TyCon "TcEnv")))))))
(DFunDef false "blockRecLet" ((PVar "env") (PVar "x") (PVar "xloc") (PVar "bid") (PVar "e")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "checkRecBindNonFunction") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "enterLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "oblN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls"))) (DoLet false false (PVar "callN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "obls"))) (DoLet false false (PVar "dictN0") (EApp (EApp (EVar "goalsMark") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (ELit LUnit))) (DoLet false false (PVar "lscope") (EApp (EApp (EVar "openLocalScopeIf") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x"))) (DoLet false false (PTuple (PVar "t1") (PVar "residuals")) (EApp (EApp (EApp (EVar "inferRecursiveValue") (EVar "env")) (EVar "x")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "closeLocalScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "lscope"))) (DoExpr (EApp (EApp (EVar "exitLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "sch") (EApp (EApp (EApp (EApp (EApp (EVar "genLocalBinding") (EFieldAccess (EVar "env") "teDyn")) (ERecordCreate "GoalMarks" ((fa "gmGoals" (EVar "dictN0")) (fa "gmObls" (EVar "oblN0")) (fa "gmCalls" (EVar "callN0"))))) (EApp (EApp (EVar "residualsOf") (ELit (LInt 0))) (EVar "residuals"))) (EVar "True")) (EVar "t1"))) (DoLet false false (PVar "context") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerLocalScheme") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EVar "sch")) (EVar "oblN0")) (EVar "callN0")) (EVar "dictN0"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordLocalBind") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EVar "xloc")) (EVar "bid")) (EVar "t1")) (EVar "context"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "registerLocalAbsIf") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EVar "lscope")) (EVar "sch")) (EApp (EApp (EApp (EVar "localAbsSlots") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "oblN0")) (EVar "callN0")))) (DoExpr (EApp (EApp (EApp (EVar "seedAlphaLets") (EApp (EApp (EApp (EVar "extendLocalVar") (EVar "env")) (EVar "x")) (EVar "sch"))) (EVar "x")) (EVar "e")))))
(DTypeSig false "inferEvaluated" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyCon "EffRow"))))))
(DFunDef false "inferEvaluated" ((PVar "env") (PVar "e")) (EBlock (DoLet false false (PVar "ambient") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "curEffect")) (DoLet false false (PVar "before") (EUnOp "!" (EVar "ambient"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ambient")) (EListLit))) (DoLet false false (PVar "t") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))) (DoLet false false (PVar "recorded") (EUnOp "!" (EVar "ambient"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ambient")) (EApp (EApp (EVar "prependRows") (EVar "recorded")) (EVar "before")))) (DoExpr (ETuple (EVar "t") (EVar "recorded")))))
(DTypeSig false "prependRows" (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyApp (TyCon "List") (TyCon "EffRow")))))
(DFunDef false "prependRows" ((PList) (PVar "rest")) (EVar "rest"))
(DFunDef false "prependRows" ((PCons (PVar "row") (PVar "rows")) (PVar "rest")) (EBinOp "::" (EVar "row") (EApp (EApp (EVar "prependRows") (EVar "rows")) (EVar "rest"))))
(DTypeSig false "blockLet" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "TcEnv")))))
(DFunDef false "blockLet" ((PVar "env") (PCon "PVar" (PVar "x") (PVar "xloc") (PVar "bid")) (PVar "e")) (EBlock (DoExpr (EApp (EApp (EVar "enterLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "beginEffectSummaryScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "oblN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls"))) (DoLet false false (PVar "callN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "obls"))) (DoLet false false (PVar "dictN0") (EApp (EApp (EVar "goalsMark") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (ELit LUnit))) (DoLet false false (PVar "lscope") (EApp (EApp (EVar "openLocalScopeIf") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x"))) (DoLet false false (PTuple (PVar "t") (PVar "evaluated")) (EApp (EApp (EVar "inferEvaluated") (EVar "env")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "closeLocalScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "lscope"))) (DoLet false false (PVar "residuals") (EApp (EApp (EApp (EVar "finishValueEffectsKeeping") (EFieldAccess (EVar "env") "teDyn")) (EVar "NumBoundaryOwnedMember")) (EListLit (ETuple (EApp (EApp (EVar "isNonexpansive") (EVar "env")) (EVar "e")) (EVar "t"))))) (DoExpr (EApp (EApp (EVar "exitLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "marks") (ERecordCreate "GoalMarks" ((fa "gmGoals" (EVar "dictN0")) (fa "gmObls" (EVar "oblN0")) (fa "gmCalls" (EVar "callN0"))))) (DoLet false false (PVar "sch") (EApp (EApp (EApp (EApp (EApp (EVar "genLocalBinding") (EFieldAccess (EVar "env") "teDyn")) (EVar "marks")) (EApp (EApp (EVar "residualsOf") (ELit (LInt 0))) (EVar "residuals"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "localIsValue") (EVar "env")) (EVar "marks")) (EVar "x")) (EVar "bid")) (EVar "t")) (EVar "evaluated")) (EListLit (EVar "e")))) (EVar "t"))) (DoLet false false (PVar "context") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerLocalScheme") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EVar "sch")) (EVar "oblN0")) (EVar "callN0")) (EVar "dictN0"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordLocalBind") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EApp (EVar "Some") (EVar "xloc"))) (EVar "bid")) (EVar "t")) (EVar "context"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "registerLocalAbsIf") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EVar "lscope")) (EVar "sch")) (EApp (EApp (EApp (EVar "localAbsSlots") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "oblN0")) (EVar "callN0")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "extendLocalLet") (EVar "env")) (EVar "x")) (EVar "sch")) (EVar "e")))))
(DFunDef false "blockLet" ((PVar "env") (PVar "pat") (PVar "e")) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))) (DoLet false false (PVar "lits") (EApp (EApp (EVar "takePatLits") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPat") (EVar "env")) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "bindPat") (EVar "env")) (EVar "pat")) (EApp (EVar "fst") (EVar "pr"))) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EVar "settlePatLits") (EFieldAccess (EVar "env") "teDyn")) (EApp (EVar "patLoc") (EVar "pat"))) (EVar "lits"))) (DoExpr (EApp (EApp (EApp (EVar "checkBinderPat") (EVar "env")) (EApp (EVar "fst") (EVar "pr"))) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EVar "extendPatVars") (EVar "env")) (EListLit (EVar "pat"))) (EApp (EVar "snd") (EVar "pr"))))))
(DTypeSig false "inferRecordCreate" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyCon "Mono"))))))
(DFunDef false "inferRecordCreate" ((PVar "env") (PVar "name") (PVar "org") (PVar "fields")) (EMatch (EApp (EApp (EApp (EVar "lookupHeadRecord") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "org")) (arm (PCon "None") () (EApp (EApp (EVar "unknownRecordFresh") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name"))) (arm (PCon "Some" (PVar "ri")) () (EApp (EApp (EApp (EApp (EVar "inferRecordCreateWith") (EVar "env")) (EVar "name")) (EVar "ri")) (EVar "fields")))))
(DTypeSig false "inferRecordCreateWith" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyCon "Mono"))))))
(DFunDef false "inferRecordCreateWith" ((PVar "env") (PVar "rname") (PVar "ri") (PVar "fields")) (EBlock (DoLet false false (PVar "sr") (EApp (EApp (EVar "instantiateRecordPacking") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "ri"))) (DoExpr (EApp (EApp (EApp (EVar "checkRepeatedFields") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "rname")) (EVar "fields"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkMissingFields") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "rname")) (EApp (EVar "recordFieldNames") (EVar "ri"))) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (EVar "fieldAssignNamePair")) (EVar "fields"))) (EVar "omEmpty")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyFieldAssignsIdx") (EVar "env")) (EVar "rname")) (EVar "ri")) (EApp (EVar "fst") (EVar "sr"))) (EVar "fields"))) (DoExpr (EApp (EVar "snd") (EVar "sr")))))
(DTypeSig false "unifyFieldAssignsIdx" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyFun (TyCon "RecordSubst") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyCon "Unit")))))))
(DFunDef false "unifyFieldAssignsIdx" ((PVar "env") (PVar "rname") (PVar "ri") (PVar "subst") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "FieldAssign" (PVar "fn") (PVar "val")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "unifyFieldAssignIdx") (EVar "env")) (EVar "rname")) (EVar "ri")) (EVar "subst")) (EVar "fn")) (EVar "val"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "unifyFieldAssignIdx" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyFun (TyCon "RecordSubst") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Unit"))))))))
(DFunDef false "unifyFieldAssignIdx" ((PVar "env") (PVar "rname") (PVar "ri") (PVar "subst") (PVar "fn") (PVar "val")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "flowFieldAssign") (EVar "env")) (EVar "rname")) (EVar "ri")) (EVar "subst")) (EVar "fn")) (EVar "val")) (EVar "None")))
(DTypeSig false "flowFieldAssign" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyFun (TyCon "RecordSubst") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyCon "Unit")))))))))
(DFunDef false "flowFieldAssign" ((PVar "env") (PVar "rname") (PVar "ri") (PVar "subst") (PVar "fn") (PVar "val") (PVar "known")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "fn")) (EApp (EVar "recordFieldMap") (EVar "ri"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "pushTypeError") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "TUnknownField")) (EApp (EApp (EVar "unknownFieldMsg") (EVar "fn")) (EVar "rname")))) (arm (PCon "Some" (PVar "fm")) () (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "val"))) (EVar "env"))) (DoLet false false (PVar "slot") (EApp (EApp (EApp (EVar "substRecordField") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "subst")) (EVar "fm"))) (DoLet false false (PVar "vt") (EMatch (EVar "known") (arm (PCon "Some" (PVar "t")) () (EVar "t")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "inferExpected") (EVar "at")) (EVar "val")) (EVar "slot"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "argumentIntoOrd") (EVar "True")) (EVar "at")) (EApp (EVar "Some") (EVar "val"))) (EVar "slot")) (EVar "vt")))))))
(DTypeSig false "inferFieldAccess" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Mono"))))))
(DFunDef false "inferFieldAccess" ((PVar "env") (PVar "e") (PVar "fname") (PVar "ev")) (EIf (EBinOp "==" (EVar "fname") (ELit (LString "value"))) (EApp (EApp (EApp (EVar "inferValueField") (EVar "env")) (EVar "e")) (EVar "ev")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "te") (EApp (EVar "normalize") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e")))) (DoExpr (EIf (EApp (EApp (EApp (EVar "fieldReadWaits") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "te")) (EVar "fname")) (EApp (EApp (EApp (EApp (EVar "holdFieldRead") (EVar "env")) (EVar "te")) (EVar "False")) (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EVar "readFieldOf") (EVar "env")) (EVar "t")) (EVar "fname")) (EVar "ev")))) (EApp (EApp (EApp (EApp (EVar "readFieldOf") (EVar "env")) (EVar "te")) (EVar "fname")) (EVar "ev"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "readFieldOf" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Mono"))))))
(DFunDef false "readFieldOf" ((PVar "env") (PVar "te") (PVar "fname") (PVar "ev")) (EMatch (EApp (EApp (EApp (EVar "resolveFieldRecord") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "te")) (EVar "fname")) (arm (PCon "None") () (EApp (EVar "reportedRead") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule"))) (arm (PCon "Some" (PTuple (PVar "rname") (PVar "ri"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EApp (EApp (EVar "siteHeadCell") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "ev"))) (EApp (EApp (EVar "stampedRecordHead") (EVar "rname")) (EVar "ri")))) (DoLet false false (PVar "ft") (EApp (EApp (EApp (EApp (EApp (EVar "inferFieldOfRecord") (EFieldAccess (EVar "env") "teDyn")) (EVar "te")) (EVar "rname")) (EVar "ri")) (EVar "fname"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fieldSelectionWellTyped") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "te")) (EVar "rname")) (EVar "ri")) (EVar "fname")) (EVar "ft")))))))
(DTypeSig false "reportedRead" (TyFun (TyCon "ModuleCtx") (TyCon "Mono")))
(DFunDef false "reportedRead" ((PVar "mctx")) (EBlock (DoLet false false (PVar "v") (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EVar "mctx")) (EVar "v")) (EVar "v"))) (DoExpr (EVar "v"))))
(DTypeSig false "holdFieldRead" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Mono") (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "Mono") (TyCon "Mono")) (TyCon "Mono"))))))
(DFunDef false "holdFieldRead" ((PVar "env") (PVar "te") (PVar "isValue") (PVar "read")) (EBlock (DoLet false false (PVar "result") (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "settle") (EApp (EApp (EVar "settledInBinding") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELam (PWild) (EApp (EApp (EApp (EVar "bindFrom") (EFieldAccess (EVar "env") "teDyn")) (EVar "result")) (EApp (EVar "read") (EApp (EVar "normalize") (EVar "te"))))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "fieldReadsHeld")) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "HeldFieldRead") (EVar "te")) (EListLit (EVar "result"))) (EVar "isValue")) (EVar "settle")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "fieldReadsHeld") "value")))) (DoExpr (EVar "result"))))
(DTypeSig false "settledInBinding" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "Unit") (TyCon "Unit")) (TyFun (TyCon "Unit") (TyCon "Unit")))))
(DFunDef false "settledInBinding" ((PVar "mctx") (PVar "settle")) (EBlock (DoLet false false (PVar "binding") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value")) (DoExpr (ELam (PWild) (EBlock (DoLet false false (PVar "later") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn")) (EVar "binding"))) (DoExpr (EApp (EVar "settle") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn")) (EVar "later"))))))))
(DTypeSig false "inferValueField" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "EvId") (TyCon "Mono")))))
(DFunDef false "inferValueField" ((PVar "env") (PVar "e") (PVar "ev")) (EBlock (DoLet false false (PVar "te") (EApp (EVar "normalize") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e")))) (DoExpr (EIf (EApp (EApp (EVar "valueReadWaits") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "te")) (EApp (EApp (EApp (EApp (EVar "holdFieldRead") (EVar "env")) (EVar "te")) (EVar "True")) (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "readValueOf") (EVar "env")) (EVar "t")) (EVar "ev")))) (EApp (EApp (EApp (EVar "readValueOf") (EVar "env")) (EVar "te")) (EVar "ev"))))))
(DTypeSig false "readValueOf" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Mono") (TyFun (TyCon "EvId") (TyCon "Mono")))))
(DFunDef false "readValueOf" ((PVar "env") (PVar "te") (PVar "ev")) (EIf (EApp (EApp (EApp (EVar "receiverDeclaresField") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "te")) (ELit (LString "value"))) (EApp (EApp (EApp (EApp (EVar "readFieldOf") (EVar "env")) (EVar "te")) (ELit (LString "value"))) (EVar "ev")) (EApp (EApp (EVar "refStored") (EFieldAccess (EVar "env") "teDyn")) (EVar "te"))))
(DTypeSig false "inferRecordUpdate" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyFun (TyCon "EvId") (TyCon "Mono"))))))
(DFunDef false "inferRecordUpdate" ((PVar "env") (PVar "base") (PVar "fields") (PVar "ev")) (EMatch (EApp (EVar "firstFieldName") (EVar "fields")) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "empty record update")))) (arm (PCon "Some" (PVar "fn")) () (EApp (EApp (EApp (EApp (EApp (EVar "inferRecordUpdateField") (EVar "env")) (EVar "base")) (EVar "fields")) (EVar "fn")) (EVar "ev")))))
(DTypeSig false "inferVariantUpdate" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyCon "Mono")))))))
(DFunDef false "inferVariantUpdate" ((PVar "env") (PVar "cname") (PVar "org") (PVar "base") (PVar "fields")) (EMatch (EApp (EApp (EApp (EVar "lookupHeadRecord") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "cname")) (EVar "org")) (arm (PCon "None") () (EApp (EApp (EVar "unknownRecordFresh") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "cname"))) (arm (PCon "Some" (PVar "ri")) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "baseName") (EApp (EVar "stripLocE") (EVar "base")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "variantUpdateBase") (EVar "env")) (EApp (EVar "exprSpanLoc") (EVar "base"))) (EVar "name")) (EVar "cname")) (EVar "org")) (EVar "ri")) (EVar "base")) (EVar "fields"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "inferRecordUpdateWith") (EVar "env")) (EVar "cname")) (EVar "base")) (EVar "fields")) (EVar "ri")))))))
(DTypeSig false "baseName" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "baseName" ((POr (PCon "EVar" (PVar "x")) (PCon "ERef" (PVar "x") PWild))) (EApp (EVar "writtenName") (EVar "x")))
(DFunDef false "baseName" ((POr (PCon "EDictAt" (PVar "x") PWild PWild) (PCon "EMethodAt" (PVar "x") PWild PWild))) (EApp (EVar "writtenName") (EApp (EVar "localSourceName") (EVar "x"))))
(DFunDef false "baseName" (PWild) (EVar "None"))
(DTypeSig false "writtenName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "writtenName" ((PVar "x")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "$"))) (EVar "x")) (arm (PList (PVar "written")) ((GBool (EBinOp "/=" (EVar "written") (ELit (LString ""))))) (EApp (EVar "Some") (EVar "written"))) (arm PWild () (EVar "None"))))
(DTypeSig false "inferRecordUpdateField" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Mono")))))))
(DFunDef false "inferRecordUpdateField" ((PVar "env") (PVar "base") (PVar "fields") (PVar "fn") (PVar "ev")) (EBlock (DoLet false false (PVar "bt") (EApp (EVar "normalize") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "base")))) (DoExpr (EIf (EApp (EApp (EApp (EVar "fieldReadWaits") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "bt")) (EVar "fn")) (EApp (EApp (EApp (EApp (EApp (EVar "holdRecordUpdate") (EVar "env")) (EVar "bt")) (EVar "fields")) (EVar "fn")) (EVar "ev")) (EMatch (EApp (EApp (EApp (EVar "resolveFieldRecord") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "bt")) (EVar "fn")) (arm (PCon "None") () (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (arm (PCon "Some" (PTuple (PVar "rname") (PVar "ri"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EApp (EApp (EVar "siteHeadCell") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "ev"))) (EApp (EApp (EVar "stampedRecordHead") (EVar "rname")) (EVar "ri")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "inferRecordUpdatePicked") (EVar "rname")) (EVar "bt")) (EVar "env")) (EVar "fields")) (EVar "ri"))))))))))
(DTypeSig false "holdRecordUpdate" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Mono")))))))
(DFunDef false "holdRecordUpdate" ((PVar "env") (PVar "bt") (PVar "fields") (PVar "fn") (PVar "ev")) (EBlock (DoLet false false (PVar "typed") (EApp (EApp (EVar "map") (EApp (EVar "inferFieldAssign") (EVar "env"))) (EVar "fields"))) (DoLet false false (PVar "settle") (EApp (EApp (EVar "settledInBinding") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "settleRecordUpdate") (EVar "env")) (EApp (EVar "normalize") (EVar "bt"))) (EVar "typed")) (EVar "fn")) (EVar "ev"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "fieldReadsHeld")) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "HeldFieldRead") (EVar "bt")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "typed"))) (EVar "False")) (EVar "settle")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "fieldReadsHeld") "value")))) (DoExpr (EVar "bt"))))
(DTypeSig false "inferFieldAssign" (TyFun (TyCon "TcEnv") (TyFun (TyCon "FieldAssign") (TyTuple (TyCon "FieldAssign") (TyCon "Mono")))))
(DFunDef false "inferFieldAssign" ((PVar "env") (PCon "FieldAssign" (PVar "fn") (PVar "val"))) (ETuple (EApp (EApp (EVar "FieldAssign") (EVar "fn")) (EVar "val")) (EApp (EApp (EVar "infer") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "val"))) (EVar "env"))) (EVar "val"))))
(DTypeSig false "settleRecordUpdate" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "FieldAssign") (TyCon "Mono"))) (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Unit")))))))
(DFunDef false "settleRecordUpdate" ((PVar "env") (PVar "bt") (PVar "typed") (PVar "fn") (PVar "ev")) (EMatch (EApp (EApp (EApp (EVar "resolveFieldRecord") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "bt")) (EVar "fn")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PTuple (PVar "rname") (PVar "ri"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EApp (EApp (EVar "siteHeadCell") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "ev"))) (EApp (EApp (EVar "stampedRecordHead") (EVar "rname")) (EVar "ri")))) (DoLet false false (PVar "update") (EApp (EApp (EApp (EApp (EVar "instantiateRecordUpdate") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "rname")) (EVar "ri")) (EApp (EVar "assignedFieldNames") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "typed"))))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EVar "bt")) (EFieldAccess (EVar "update") "ruBase"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "recordUpdateWellTyped") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "bt")) (EVar "rname")) (EVar "ri")) (EVar "fn"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EVar "bt")) (EFieldAccess (EVar "update") "ruResult"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EApp (EApp (EVar "flowTypedAssign") (EVar "env")) (EVar "rname")) (EVar "ri")) (EFieldAccess (EVar "update") "ruFields"))) (EVar "typed")))))))
(DTypeSig false "flowTypedAssign" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyFun (TyCon "RecordSubst") (TyFun (TyTuple (TyCon "FieldAssign") (TyCon "Mono")) (TyCon "Unit")))))))
(DFunDef false "flowTypedAssign" ((PVar "env") (PVar "rname") (PVar "ri") (PVar "subst") (PTuple (PCon "FieldAssign" (PVar "fn") (PVar "val")) (PVar "vt"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "flowFieldAssign") (EVar "env")) (EVar "rname")) (EVar "ri")) (EVar "subst")) (EVar "fn")) (EVar "val")) (EApp (EVar "Some") (EVar "vt"))))
(DTypeSig false "inferRecordUpdatePicked" (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyFun (TyCon "RecordInfo") (TyCon "Mono")))))))
(DFunDef false "inferRecordUpdatePicked" ((PVar "rname") (PVar "bt") (PVar "env") (PVar "fields") (PVar "ri")) (EBlock (DoLet false false (PVar "update") (EApp (EApp (EApp (EApp (EVar "instantiateRecordUpdate") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "rname")) (EVar "ri")) (EApp (EVar "assignedFieldNames") (EVar "fields")))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EVar "bt")) (EFieldAccess (EVar "update") "ruBase"))) (DoExpr (EMatch (EApp (EVar "firstFieldName") (EVar "fields")) (arm (PCon "Some" (PVar "fn")) () (EApp (EApp (EApp (EApp (EApp (EVar "recordUpdateWellTyped") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "bt")) (EVar "rname")) (EVar "ri")) (EVar "fn"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyFieldAssignsIdx") (EVar "env")) (EVar "rname")) (EVar "ri")) (EFieldAccess (EVar "update") "ruFields")) (EVar "fields"))) (DoExpr (EFieldAccess (EVar "update") "ruResult"))))
(DTypeSig false "inferRecordUpdateWith" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyFun (TyCon "RecordInfo") (TyCon "Mono")))))))
(DFunDef false "inferRecordUpdateWith" ((PVar "env") (PVar "rname") (PVar "base") (PVar "fields") (PVar "ri")) (EBlock (DoLet false false (PVar "update") (EApp (EApp (EApp (EApp (EVar "instantiateRecordUpdate") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "rname")) (EVar "ri")) (EApp (EVar "assignedFieldNames") (EVar "fields")))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "base"))) (EFieldAccess (EVar "update") "ruBase"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyFieldAssignsIdx") (EVar "env")) (EVar "rname")) (EVar "ri")) (EFieldAccess (EVar "update") "ruFields")) (EVar "fields"))) (DoExpr (EFieldAccess (EVar "update") "ruResult"))))
(DTypeSig false "inferBinopE" (TyFun (TyCon "TcEnv") (TyFun (TyCon "EvId") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Mono")))))))
(DFunDef false "inferBinopE" ((PVar "env") (PVar "ev") (PVar "op") (PVar "l") (PVar "r")) (EBlock (DoLet false false (PVar "dref") (EApp (EApp (EVar "siteRouteCell") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "ev"))) (DoLet false false (PVar "lt") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "l"))) (DoLet false false (PVar "rt") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "binopOf") (EVar "env")) (EVar "ev")) (EVar "op")) (EVar "l")) (EVar "r")) (EVar "dref")) (EVar "lt")) (EVar "rt")))))
(DTypeSig false "binopOf" (TyFun (TyCon "TcEnv") (TyFun (TyCon "EvId") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "Ref") (TyCon "Route")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono"))))))))))
(DFunDef false "binopOf" ((PVar "env") (PVar "ev") (PVar "op") (PVar "l") (PVar "r") (PVar "dref") (PVar "lt") (PVar "rt")) (EBlock (DoLet false false (PVar "span") (EApp (EApp (EVar "binopSpanLoc") (EVar "l")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "noteChainedOp") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "span")) (EVar "l"))) (DoLet false false (PVar "at") (EApp (EApp (EVar "envAtIfSome") (EVar "span")) (EVar "env"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "recordBinopGoals") (EFieldAccess (EFieldAccess (EVar "at") "teDyn") "dcModule")) (EVar "ev")) (EVar "op")) (EVar "dref")) (EVar "lt"))) (DoExpr (EIf (EBinOp "==" (EVar "op") (ELit (LString "|>"))) (EApp (EApp (EApp (EApp (EApp (EVar "pipeOp") (EVar "at")) (EVar "l")) (EVar "r")) (EVar "lt")) (EVar "rt")) (EBlock (DoLet false false (PVar "passed") (EApp (EApp (EApp (EApp (EApp (EVar "composedSlot") (EVar "op")) (EVar "l")) (EVar "r")) (EVar "lt")) (EVar "rt"))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EApp (EVar "inferBinop") (EFieldAccess (EVar "at") "teDyn")) (EVar "op")) (EVar "lt")) (EVar "rt"))) (DoExpr (EIf (EBinOp "==" (EVar "op") (ELit (LString "::"))) (EApp (EApp (EApp (EApp (EVar "storedAtHead") (EVar "at")) (EVar "l")) (EVar "lt")) (EVar "result")) (ELit LUnit))) (DoExpr (EMatch (EVar "passed") (arm (PCon "Some" (PTuple (PVar "first") (PVar "firstType") (PVar "slot"))) () (EApp (EApp (EApp (EApp (EVar "resultStoredAt") (EVar "at")) (EVar "first")) (EVar "firstType")) (EVar "slot"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString ">>"))) (EBinOp "==" (EVar "op") (ELit (LString "<<")))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "composedCallAt") (EVar "at")) (EVar "l")) (EVar "lt"))) (DoExpr (EApp (EApp (EApp (EVar "composedCallAt") (EVar "at")) (EVar "r")) (EVar "rt"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordCompositionFileBound") (EFieldAccess (EFieldAccess (EVar "at") "teDyn") "dcModule")) (EApp (EApp (EApp (EApp (EVar "EBinOp") (EVar "op")) (EVar "l")) (EVar "r")) (EApp (EApp (EVar "OpPlace") (EVar "noDeclLoc")) (EVar "ev")))) (EListLit (EVar "lt") (EVar "rt"))) (EVar "result")))) (ELit LUnit))) (DoExpr (EVar "result")))))))
(DTypeSig false "composedCallAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "composedCallAt" ((PVar "env") (PVar "operand") (PVar "ty")) (EMatch (EApp (EVar "normalize") (EVar "ty")) (arm (PCon "TFun" PWild (PVar "row") PWild) ((GBool (EApp (EVar "rowMayBoundCall") (EVar "row")))) (EApp (EApp (EApp (EApp (EApp (EVar "recordCallFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "False")) (EVar "None")) (EVar "operand")) (EVar "row"))) (arm PWild () (ELit LUnit))))
(DTypeSig false "composedSlot" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyTuple (TyCon "Expr") (TyCon "Mono") (TyCon "Mono")))))))))
(DFunDef false "composedSlot" ((PLit (LString ">>")) (PVar "g") PWild (PVar "gt") (PVar "ht")) (EApp (EApp (EVar "map") (ELam ((PVar "slot")) (ETuple (EVar "g") (EVar "gt") (EVar "slot")))) (EApp (EVar "parameterOf") (EVar "ht"))))
(DFunDef false "composedSlot" ((PLit (LString "<<")) PWild (PVar "g") (PVar "ht") (PVar "gt")) (EApp (EApp (EVar "map") (ELam ((PVar "slot")) (ETuple (EVar "g") (EVar "gt") (EVar "slot")))) (EApp (EVar "parameterOf") (EVar "ht"))))
(DFunDef false "composedSlot" (PWild PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "parameterOf" (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Mono"))))
(DFunDef false "parameterOf" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" (PVar "dom") PWild PWild) () (EApp (EVar "Some") (EVar "dom"))) (arm PWild () (EVar "None"))))
(DTypeSig false "resultStoredAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "resultStoredAt" ((PVar "env") (PVar "first") (PVar "firstType") (PVar "slot")) (EMatch (EApp (EVar "normalize") (EVar "firstType")) (arm (PCon "TFun" (PVar "dom") (PVar "row") PWild) () (EApp (EApp (EApp (EApp (EVar "recordValueFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "first")) (EApp (EApp (EApp (EVar "TFun") (EVar "dom")) (EVar "row")) (EVar "slot"))) (EVar "firstType"))) (arm PWild () (ELit LUnit))))
(DTypeSig false "storedAtHead" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "storedAtHead" ((PVar "env") (PVar "headExpr") (PVar "headType") (PVar "list")) (EMatch (EApp (EVar "normalize") (EVar "list")) (arm (PCon "TApp" PWild (PVar "elem")) () (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EListLit (ETuple (EVar "headExpr") (EVar "headType")))) (EVar "elem"))) (arm PWild () (ELit LUnit))))
(DTypeSig false "noteChainedOp" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyCon "Unit")))))
(DFunDef false "noteChainedOp" ((PVar "mctx") (PCon "Some" (PVar "at")) (PCon "EBinOp" PWild (PVar "l") (PVar "r") PWild)) (EApp (EApp (EVar "each") (ELam ((PVar "before")) (EApp (EApp (EApp (EVar "noteExprPart") (EVar "mctx")) (EVar "at")) (EApp (EApp (EVar "wholeExprOf") (EVar "mctx")) (EVar "before"))))) (EApp (EApp (EVar "binopSpanLoc") (EVar "l")) (EVar "r"))))
(DFunDef false "noteChainedOp" (PWild PWild PWild) (ELit LUnit))
(DTypeSig false "binopSpanLoc" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "binopSpanLoc" ((PVar "l") (PVar "r")) (EMatch (ETuple (EApp (EVar "operandSpan") (EVar "l")) (EApp (EVar "operandSpan") (EVar "r"))) (arm (PTuple (PCon "Some" (PCon "Loc" (PVar "f") (PVar "sl") (PVar "sc") PWild PWild)) (PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec")))) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")))) (arm (PTuple (PCon "Some" (PVar "ll")) (PCon "None")) () (EApp (EVar "Some") (EVar "ll"))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "rr"))) () (EApp (EVar "Some") (EVar "rr"))) (arm (PTuple (PCon "None") (PCon "None")) () (EVar "None"))))
(DTypeSig false "operandSpan" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "operandSpan" ((PAs "e" (PCon "EApp" PWild PWild))) (EApp (EVar "exprSpanLoc") (EVar "e")))
(DFunDef false "operandSpan" ((PVar "e")) (EApp (EVar "exprLoc") (EVar "e")))
(DTypeSig false "unopSpanLoc" (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "unopSpanLoc" ((PVar "at") (PVar "e")) (EIf (EBinOp "==" (EVar "at") (EVar "noDeclLoc")) (EApp (EVar "exprSpanLoc") (EVar "e")) (EIf (EVar "otherwise") (EApp (EVar "joinLocs") (EBinOp "::" (EVar "at") (EApp (EVar "toList") (EApp (EVar "exprSpanLoc") (EVar "e"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "inferUnopE" (TyFun (TyCon "TcEnv") (TyFun (TyCon "EvId") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Mono"))))))
(DFunDef false "inferUnopE" ((PVar "env") (PVar "ev") (PVar "op") (PVar "e")) (EBlock (DoLet false false (PVar "dref") (EApp (EApp (EVar "siteRouteCell") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "ev"))) (DoLet false false (PVar "t") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "recordUnopSite") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "ev")) (EVar "op")) (EVar "dref")) (EVar "t"))) (DoExpr (EIf (EBinOp "==" (EVar "op") (ELit (LString "-"))) (EApp (EApp (EApp (EVar "recordNegatedLitRange") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "t")) (EVar "e")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "inferUnop") (EFieldAccess (EVar "env") "teDyn")) (EVar "op")) (EVar "t")))))
(DTypeSig false "inferBinop" (TyFun (TyCon "DynCtx") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "+")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "numArithOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "-")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "numArithOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "*")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "numArithOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "/")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "numArithOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "%")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "numArithOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "++")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "appendOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "==")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "eqCompareOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "/=")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "eqCompareOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "<")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "ordCompareOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString ">")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "ordCompareOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "<=")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "ordCompareOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString ">=")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "ordCompareOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "&&")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "boolOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "||")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "boolOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "::")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "consOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString ">>")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EApp (EVar "composeOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")) (EVar "False")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "<<")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EApp (EVar "composeOp") (EVar "dyn")) (EVar "lt")) (EVar "rt")) (EVar "True")))
(DFunDef false "inferBinop" ((PVar "_dyn") (PVar "op") PWild PWild) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "typecheck: unsupported operator ")) (EVar "op"))))
(DTypeSig false "appendOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "appendOp" ((PVar "dyn") (PVar "lt") (PVar "rt")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "noteNumlitCtx") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "lt")) (EVar "rt")) (EVar "JoinAppend"))) (DoLet false false (PVar "operands") (ERecordUpdate (EVar "dyn") ((fa "dcJoin" (EApp (EVar "Some") (EVar "JoinAppend")))))) (DoLet false false (PVar "slot") (EApp (EApp (EApp (EVar "operandSlot") (EVar "operands")) (EApp (EVar "peelQual") (EVar "lt"))) (EVar "rt"))) (DoExpr (EApp (EApp (EApp (EVar "recordIfaceObligation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "BSemigroup")) (EVar "slot"))) (DoExpr (EVar "slot"))))
(DTypeSig false "numArithOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "numArithOp" ((PVar "dyn") (PVar "lt") (PVar "rt")) (EBlock (DoExpr (EApp (EApp (EVar "markNumlitOpTaint") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "lt"))) (DoExpr (EApp (EApp (EVar "markNumlitOpTaint") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "rt"))) (DoLet false false (PVar "slot") (EApp (EApp (EApp (EVar "operandSlot") (EVar "dyn")) (EVar "lt")) (EVar "rt"))) (DoExpr (EApp (EApp (EApp (EVar "recordIfaceObligation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "BNum")) (EVar "slot"))) (DoExpr (EVar "slot"))))
(DTypeSig false "wideFitsI64" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "Bool")))))
(DFunDef false "wideFitsI64" ((PVar "hi") (PVar "lo") (PVar "negated")) (EBinOp "||" (EBinOp "<" (EVar "hi") (ELit (LInt 2147483648))) (EBinOp "&&" (EBinOp "&&" (EVar "negated") (EBinOp "==" (EVar "hi") (ELit (LInt 2147483648)))) (EBinOp "==" (EVar "lo") (ELit (LInt 0))))))
(DTypeSig true "checkWideLiterals" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "String") (TyCon "Int") (TyCon "Int") (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyCon "Unit"))))
(DFunDef false "checkWideLiterals" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "checkWideLiterals" ((PVar "mctx") (PCons (PTuple (PVar "m") (PVar "lx") (PVar "hi") (PVar "lo") (PVar "negated") (PVar "loc")) (PVar "rest"))) (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (DoLet false false (PVar "shown") (EIf (EVar "negated") (EBinOp "++" (ELit (LString "-")) (EVar "lx")) (EVar "lx"))) (DoLet false false (PVar "pow62") (EBinOp "&&" (EBinOp "==" (EVar "hi") (ELit (LInt 1073741824))) (EBinOp "==" (EVar "lo") (ELit (LInt 0))))) (DoExpr (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TCon" (PLit (LString "Int")) PWild) ((GBool (EBinOp "&&" (EVar "pow62") (EApp (EVar "not") (EVar "negated"))))) (EApp (EApp (EVar "recordTypeError") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "LIntOverflow")) (ELit (LInt 1))) (EVar "at")) (EVar "intMinLiteralMsg")) (EApp (EVar "Some") (EVar "intMinLiteralHelp"))) (EVar "None")) (EVar "TcAlone")))) (arm (PCon "TCon" (PLit (LString "Int")) PWild) ((GBool (EBinOp "&&" (EVar "pow62") (EVar "negated")))) (EApp (EApp (EVar "recordTypeError") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "LIntOverflow")) (ELit (LInt 1))) (EVar "at")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "integer literal `-(")) (EApp (EVar "$core.display") (EVar "lx"))) (ELit (LString ")` is not accepted at `Int`; write `"))) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString "` instead")))) (EVar "None")) (EVar "None")) (EVar "TcAlone")))) (arm (PCon "TCon" (PVar "tag") PWild) ((GBool (EApp (EVar "isU64Head") (EVar "tag")))) (EIf (EVar "negated") (EApp (EApp (EVar "recordTypeError") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "LIntOverflow")) (ELit (LInt 1))) (EVar "at")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "integer literal ")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString " does not fit U64 ("))) (EApp (EVar "$core.display") (EVar "u64RangeText"))) (ELit (LString ")")))) (EVar "None")) (EVar "None")) (EVar "TcAlone"))) (ELit LUnit))) (arm (PCon "TCon" (PVar "tag") PWild) ((GBool (EApp (EVar "isI64Head") (EVar "tag")))) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "wideFitsI64") (EVar "hi")) (EVar "lo")) (EVar "negated"))) (EApp (EApp (EVar "recordTypeError") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "LIntOverflow")) (ELit (LInt 1))) (EVar "at")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "integer literal ")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString " does not fit I64 ("))) (EApp (EVar "$core.display") (EVar "i64RangeText"))) (ELit (LString ")")))) (EVar "None")) (EVar "None")) (EVar "TcAlone"))) (ELit LUnit))) (arm (PCon "TCon" (PVar "tag") PWild) () (EApp (EApp (EVar "recordTypeError") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "LIntOverflow")) (ELit (LInt 1))) (EVar "at")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "integer literal ")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString " does not fit "))) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString "")))) (EApp (EVar "Some") (ELit (LString "only a `U64` or an `I64` holds a literal above 2^62")))) (EVar "None")) (EVar "TcAlone")))) (arm PWild () (EApp (EApp (EVar "recordTypeError") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "LIntOverflow")) (ELit (LInt 1))) (EVar "at")) (EBinOp "++" (EBinOp "++" (ELit (LString "integer literal ")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString " fits only `U64` or `I64`, and its type here is undetermined")))) (EApp (EVar "Some") (EApp (EApp (EVar "wideAnnotateHelp") (EVar "shown")) (EVar "negated")))) (EVar "None")) (EVar "TcAlone")))))) (DoExpr (EApp (EApp (EVar "checkWideLiterals") (EVar "mctx")) (EVar "rest")))))
(DTypeSig true "checkFixedWidthLiterals" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyCon "Unit"))))
(DFunDef false "checkFixedWidthLiterals" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "checkFixedWidthLiterals" ((PVar "mctx") (PCons (PTuple (PVar "m") (PVar "n") (PVar "loc")) (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TCon" (PVar "tag") PWild) () (EMatch (EApp (EVar "taggedFixedRange") (EVar "tag")) (arm (PCon "Some" (PTuple (PVar "lo") (PVar "hi"))) () (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (EVar "lo")) (EBinOp ">" (EVar "n") (EVar "hi"))) (EApp (EApp (EVar "recordTypeError") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "LIntOverflow")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "integer literal ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " does not fit "))) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString ".."))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString ")")))) (EVar "None")) (EVar "None")) (EVar "TcAlone"))) (ELit LUnit))) (arm (PCon "None") () (EIf (EBinOp "&&" (EApp (EVar "isU64Head") (EVar "tag")) (EBinOp "<" (EVar "n") (ELit (LInt 0)))) (EApp (EApp (EVar "recordTypeError") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "LIntOverflow")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "integer literal ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " does not fit U64 ("))) (EApp (EVar "$core.display") (EVar "u64RangeText"))) (ELit (LString ")")))) (EVar "None")) (EVar "None")) (EVar "TcAlone"))) (ELit LUnit))))) (arm PWild () (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "checkFixedWidthLiterals") (EVar "mctx")) (EVar "rest")))))
(DTypeSig false "eqCompareOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "eqCompareOp" ((PVar "dyn") (PVar "lt") (PVar "rt")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordIfaceObligation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "BEq")) (EApp (EApp (EApp (EVar "operandSlot") (EVar "dyn")) (EVar "lt")) (EVar "rt")))) (DoExpr (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))))
(DTypeSig false "ordCompareOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "ordCompareOp" ((PVar "dyn") (PVar "lt") (PVar "rt")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordIfaceObligation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "BOrd")) (EApp (EApp (EApp (EVar "operandSlot") (EVar "dyn")) (EVar "lt")) (EVar "rt")))) (DoExpr (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))))
(DTypeSig false "boolOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "boolOp" ((PVar "dyn") (PVar "lt") (PVar "rt")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "lt")) (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "rt")) (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))) (DoExpr (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))))
(DTypeSig false "consOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "consOp" ((PVar "dyn") (PVar "lt") (PVar "rt")) (EBlock (DoLet false false (PVar "tailElem") (EApp (EApp (EVar "freshVar") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "noteNumlitCtx") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "lt")) (EVar "rt")) (EVar "JoinCons"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "rt")) (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "List")))) (EVar "tailElem")))) (DoExpr (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "List")))) (EApp (EApp (EApp (EVar "joinValueTypes") (EVar "dyn")) (EVar "JoinCons")) (EListLit (ETuple (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc") (EVar "lt")) (ETuple (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc") (EVar "tailElem"))))))))
(DTypeSig false "pipeOp" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))))
(DFunDef false "pipeOp" ((PVar "env") (PVar "l") (PVar "r") (PVar "lt") (PVar "rt")) (EBlock (DoLet false false (PVar "res") (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "eff") (EApp (EApp (EApp (EApp (EApp (EVar "applicationRow") (EVar "env")) (EApp (EApp (EVar "EApp") (EVar "r")) (EVar "l"))) (EVar "rt")) (EVar "lt")) (EVar "res"))) (DoExpr (EApp (EApp (EApp (EVar "performEffect") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "curEffect")) (EVar "eff"))) (DoExpr (EApp (EApp (EVar "notePerformSite") (EVar "env")) (EVar "eff"))) (DoExpr (EVar "res"))))
(DTypeSig false "composeOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "Bool") (TyCon "Mono"))))))
(DFunDef false "composeOp" ((PVar "dyn") (PVar "gt") (PVar "ht") (PCon "False")) (EBlock (DoLet false false (PTuple (PVar "a") (PVar "first") (PVar "b")) (EApp (EApp (EVar "calleeArrow") (EVar "dyn")) (EVar "gt"))) (DoLet false false (PVar "c") (EApp (EApp (EVar "freshVar") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "second") (EApp (EApp (EApp (EApp (EVar "applicationRowTyped") (EVar "dyn")) (EVar "ht")) (EVar "b")) (EVar "c"))) (DoExpr (EApp (EApp (EApp (EVar "TFun") (EVar "a")) (EApp (EApp (EApp (EVar "joinRows") (EApp (EVar "joinCellOf") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph"))) (EVar "first")) (EVar "second"))) (EVar "c")))))
(DFunDef false "composeOp" ((PVar "dyn") (PVar "gt") (PVar "ht") (PCon "True")) (EApp (EApp (EApp (EApp (EVar "composeOp") (EVar "dyn")) (EVar "ht")) (EVar "gt")) (EVar "False")))
(DTypeSig false "inferUnop" (TyFun (TyCon "DynCtx") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "inferUnop" ((PVar "dyn") (PLit (LString "-")) (PVar "t")) (EApp (EApp (EVar "negateOp") (EVar "dyn")) (EVar "t")))
(DFunDef false "inferUnop" ((PVar "dyn") (PLit (LString "!")) (PVar "t")) (EApp (EApp (EVar "derefOp") (EVar "dyn")) (EVar "t")))
(DFunDef false "inferUnop" ((PVar "_dyn") (PVar "op") PWild) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "typecheck: unsupported unary op ")) (EVar "op"))))
(DTypeSig false "derefOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyCon "Mono"))))
(DFunDef false "derefOp" ((PVar "dyn") (PVar "t")) (EIf (EApp (EVar "monoIsBool") (EApp (EVar "normalize") (EVar "t"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "TBangOnBool")) (EVar "None")) (EVar "bangOnBoolMsg")) (EVar "bangOnBoolHelp")) (EVar "None"))) (DoExpr (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))) (EApp (EApp (EVar "refStored") (EVar "dyn")) (EVar "t"))))
(DTypeSig false "negateOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyCon "Mono"))))
(DFunDef false "negateOp" ((PVar "dyn") (PVar "t")) (EBlock (DoExpr (EApp (EApp (EVar "markNumlitOpTaint") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "t"))) (DoLet false false (PVar "slot") (EApp (EApp (EApp (EVar "operandSlot") (EVar "dyn")) (EVar "t")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EVar "recordIfaceObligation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "BNum")) (EVar "slot"))) (DoExpr (EVar "slot"))))
(DTypeSig false "inferInfix" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Mono"))))))
(DFunDef false "inferInfix" ((PVar "env") (PVar "op") (PVar "l") (PVar "r")) (EBlock (DoLet false false (PVar "ft") (EApp (EApp (EVar "inferVar") (EVar "env")) (EVar "op"))) (DoLet false false (PVar "lt") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "l"))) (DoLet false false (PVar "rt") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "r"))) (DoLet false false (PVar "inner") (EApp (EApp (EVar "EApp") (EApp (EVar "EVar") (EVar "op"))) (EVar "l"))) (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EVar "inferApp") (EVar "env")) (EApp (EApp (EVar "EApp") (EVar "inner")) (EVar "r"))) (EApp (EApp (EApp (EApp (EVar "inferApp") (EVar "env")) (EVar "inner")) (EVar "ft")) (EVar "lt"))) (EVar "rt"))) (DoExpr (EApp (EApp (EVar "settleFieldReads") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "False"))) (DoExpr (EVar "res"))))
(DTypeSig false "occurrenceName" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "occurrenceName" ((POr (PCon "EVar" (PVar "x")) (PCon "ERef" (PVar "x") PWild) (PCon "EMethodAt" (PVar "x") PWild PWild) (PCon "EDictAt" (PVar "x") PWild PWild))) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "occurrenceName" (PWild) (EVar "None"))
(DTypeSig false "recordOccurrenceFileBound" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "recordOccurrenceFileBound" ((PVar "env") (PVar "e") (PVar "x") (PVar "ty")) (EApp (EApp (EVar "each") (ELam ((PCon "Forall" PWild PWild PWild PWild PWild (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "recordInstanceFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "e")) (EVar "body")) (EVar "ty")))) (EApp (EApp (EApp (EVar "occurrenceSchemes") (EVar "env")) (EApp (EVar "stripLocE") (EVar "e"))) (EVar "x"))))
(DTypeSig false "occurrenceSchemes" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Scheme"))))))
(DFunDef false "occurrenceSchemes" ((PVar "env") (PCon "ERef" PWild (PCon "Global" (PAs "i" (PCon "Ident" (PCon "NsCtor") PWild PWild)))) (PVar "x")) (EApp (EVar "somes") (EListLit (EApp (EApp (EApp (EVar "spLookup") (EApp (EVar "Some") (EVar "i"))) (EVar "x")) (EFieldAccess (EVar "env") "teCtors")))))
(DFunDef false "occurrenceSchemes" ((PVar "env") PWild (PVar "x")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "map") (ELam ((PVar "v")) (EFieldAccess (EVar "v") "vsScheme"))) (EApp (EApp (EVar "standaloneValueBinding") (EVar "env")) (EVar "x")))) (DoExpr (EApp (EVar "somes") (EListLit (EVar "own") (EApp (EApp (EVar "lookupVar") (EVar "env")) (EVar "x")))))))
(DTypeSig false "inferVar" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyCon "Mono"))))
(DFunDef false "inferVar" ((PVar "env") (PVar "x")) (EApp (EApp (EApp (EVar "inferVarId") (EVar "env")) (EVar "x")) (ELit (LInt 0))))
(DTypeSig false "inferVarId" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Mono")))))
(DFunDef false "inferVarId" ((PVar "env") (PVar "x") (PVar "id")) (EMatch (EApp (EApp (EVar "maybeStandaloneValueMono") (EVar "env")) (EVar "x")) (arm (PCon "Some" (PVar "m")) () (EVar "m")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "inferVarPlainId") (EVar "env")) (EVar "x")) (EVar "id")))))
(DTypeSig false "inferRef" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "NameRef") (TyCon "Mono")))))
(DFunDef false "inferRef" ((PVar "env") (PVar "x") (PCon "Global" (PAs "i" (PCon "Ident" (PCon "NsCtor") PWild PWild)))) (EMatch (EApp (EApp (EApp (EVar "spLookup") (EApp (EVar "Some") (EVar "i"))) (EVar "x")) (EFieldAccess (EVar "env") "teCtors")) (arm (PCon "Some" (PVar "s")) () (EApp (EApp (EApp (EApp (EVar "inferVarSchemeId") (EVar "env")) (EVar "x")) (ELit (LInt 0))) (EVar "s"))) (arm (PCon "None") () (EApp (EApp (EVar "unboundVarFresh") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")))))
(DFunDef false "inferRef" ((PVar "env") (PVar "x") (PVar "r")) (EApp (EApp (EApp (EVar "inferVarId") (EVar "env")) (EVar "x")) (EApp (EApp (EApp (EVar "refBindingId") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EVar "r"))))
(DTypeSig false "inferVarPlainId" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Mono")))))
(DFunDef false "inferVarPlainId" ((PVar "env") (PVar "x") (PVar "id")) (EMatch (EApp (EApp (EVar "lookupBinding") (EVar "env")) (EVar "x")) (arm (PCon "Some" (PVar "b")) () (EApp (EApp (EApp (EApp (EVar "inferVarBindingId") (EVar "env")) (EVar "x")) (EVar "id")) (EVar "b"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "lookupVar") (EVar "env")) (EVar "x")) (arm (PCon "Some" (PVar "s")) () (EApp (EApp (EApp (EApp (EVar "inferVarSchemeId") (EVar "env")) (EVar "x")) (EVar "id")) (EVar "s"))) (arm (PCon "None") () (EApp (EApp (EVar "unboundVarFresh") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")))))))
(DTypeSig false "inferVarBindingId" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "EnvBinding") (TyCon "Mono"))))))
(DFunDef false "inferVarBindingId" ((PVar "env") (PVar "x") (PVar "id") (PVar "b")) (EBlock (DoLet false false (PVar "s") (EFieldAccess (EFieldAccess (EVar "b") "ebValue") "vsScheme")) (DoLet false false (PVar "inst") (EApp (EApp (EApp (EApp (EApp (EVar "instantiateVarTrackedDeclared") (EVar "env")) (EVar "x")) (EVar "id")) (EVar "s")) (EFieldAccess (EFieldAccess (EVar "b") "ebValue") "vsDeclared"))) (DoExpr (EMatch (EFieldAccess (EVar "b") "ebMethodRow") (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordMethodObligationOwned") (EVar "env")) (EVar "x")) (EVar "s")) (EFieldAccess (EVar "inst") "mtiBody")) (EFieldAccess (EVar "inst") "mtiSubstitution")) (EVar "None"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordMethodObligationGuarded") (EVar "env")) (EVar "x")) (EVar "s")) (EFieldAccess (EVar "inst") "mtiBody")) (EFieldAccess (EVar "inst") "mtiSubstitution")) (EApp (EApp (EVar "methodOmittedVars") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x"))))))))
(DTypeSig false "inferVarSchemeId" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Scheme") (TyCon "Mono"))))))
(DFunDef false "inferVarSchemeId" ((PVar "env") (PVar "x") (PVar "id") (PVar "s")) (EMatch (EApp (EApp (EVar "lookupMethodRow") (EVar "env")) (EVar "x")) (arm (PCon "Some" PWild) () (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EApp (EApp (EVar "instantiateVarTrackedWithSubst") (EVar "env")) (EVar "x")) (EVar "id")) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordMethodObligationOwned") (EVar "env")) (EVar "x")) (EVar "s")) (EFieldAccess (EVar "inst") "mtiBody")) (EFieldAccess (EVar "inst") "mtiSubstitution")) (EVar "None"))))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EApp (EApp (EVar "instantiateVarTrackedWithSubst") (EVar "env")) (EVar "x")) (EVar "id")) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordMethodObligationGuarded") (EVar "env")) (EVar "x")) (EVar "s")) (EFieldAccess (EVar "inst") "mtiBody")) (EFieldAccess (EVar "inst") "mtiSubstitution")) (EApp (EApp (EVar "methodOmittedVars") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x"))))))))
(DTypeSig true "appArgLoc" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "appArgLoc" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "appArgLoc") (EVar "e")))
(DFunDef false "appArgLoc" ((PCon "EApp" PWild (PVar "x"))) (EApp (EVar "exprSpanLoc") (EVar "x")))
(DFunDef false "appArgLoc" (PWild) (EVar "None"))
(DTypeSig false "appSpanLoc" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "appSpanLoc" ((PVar "enclosing") (PVar "app")) (EMatch (EApp (EVar "exprSpanLoc") (EVar "app")) (arm (PCon "None") () (EVar "enclosing")) (arm (PCon "Some" (PVar "own")) () (EIf (EApp (EApp (EVar "beginsWithSpan") (EVar "enclosing")) (EVar "own")) (EVar "enclosing") (EApp (EVar "Some") (EVar "own"))))))
(DTypeSig false "beginsWithSpan" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Loc") (TyCon "Bool"))))
(DFunDef false "beginsWithSpan" ((PCon "Some" (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (PCon "Loc" PWild (PVar "isl") (PVar "isc") (PVar "iel") (PVar "iec"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "sl") (EVar "isl")) (EBinOp ">=" (EBinOp "-" (EVar "isc") (EVar "sc")) (ELit (LInt 0)))) (EBinOp "<=" (EBinOp "-" (EVar "isc") (EVar "sc")) (ELit (LInt 1)))) (EBinOp "||" (EBinOp ">" (EVar "el") (EVar "iel")) (EBinOp "&&" (EBinOp "==" (EVar "el") (EVar "iel")) (EBinOp ">=" (EVar "ec") (EVar "iec"))))))
(DFunDef false "beginsWithSpan" ((PCon "None") PWild) (EVar "False"))
(DTypeSig true "inferExpected" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "inferExpected" ((PVar "env") (PAs "located" (PCon "ELoc" (PVar "l") (PVar "e"))) (PVar "expected")) (EIf (EApp (EVar "isSome") (EApp (EVar "occurrenceName") (EVar "e"))) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "located")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "inferExpected") (EApp (EApp (EVar "envAt") (EApp (EVar "Some") (EVar "l"))) (EVar "env"))) (EVar "e")) (EVar "expected")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "inferExpected" ((PVar "env") (PCon "ELam" (PVar "pats") (PVar "body")) (PVar "expected")) (EMatch (EApp (EVar "normalize") (EVar "expected")) (arm (PCon "TFun" PWild PWild PWild) () (EApp (EApp (EApp (EApp (EVar "inferLamChecked") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprLoc") (EVar "body"))) (EVar "env"))) (EApp (EVar "Some") (EApp (EVar "normalize") (EVar "expected")))) (EVar "pats")) (EVar "body"))) (arm (PVar "want") () (EMatch (EApp (EVar "headTyconNameMono") (EVar "want")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EVar "inferLamWhereValue") (EVar "env")) (EVar "pats")) (EVar "body")) (EVar "want"))) (arm (PCon "None") () (EApp (EApp (EVar "infer") (EVar "env")) (EApp (EApp (EVar "ELam") (EVar "pats")) (EVar "body"))))))))
(DFunDef false "inferExpected" ((PVar "env") (PCon "EListLit" (PVar "es")) (PVar "expected")) (EBlock (DoLet false false (PVar "elem") (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "es")) (EApp (EApp (EApp (EVar "builtAt") (EVar "env")) (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "List")))) (EVar "elem"))) (EVar "expected"))) (EApp (EApp (EApp (EVar "inferListLitAt") (EVar "env")) (EVar "es")) (EVar "elem")) (EApp (EApp (EVar "infer") (EVar "env")) (EApp (EVar "EListLit") (EVar "es")))))))
(DFunDef false "inferExpected" ((PVar "env") (PCon "EArrayLit" (PVar "es")) (PVar "expected")) (EBlock (DoLet false false (PVar "elem") (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "es")) (EApp (EApp (EApp (EVar "builtAt") (EVar "env")) (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "Array")))) (EVar "elem"))) (EVar "expected"))) (EApp (EApp (EApp (EVar "inferArrayLitAt") (EVar "env")) (EVar "es")) (EVar "elem")) (EApp (EApp (EVar "infer") (EVar "env")) (EApp (EVar "EArrayLit") (EVar "es")))))))
(DFunDef false "inferExpected" ((PVar "env") (PCon "EBinOp" (PLit (LString "::")) (PVar "h") (PVar "t") (PCon "OpPlace" (PVar "decl") (PVar "ev"))) (PVar "expected")) (EBlock (DoLet false false (PVar "elem") (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "list") (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "List")))) (EVar "elem"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "builtAt") (EVar "env")) (EVar "list")) (EVar "expected")) (EBlock (DoLet false false (PVar "dref") (EApp (EApp (EVar "siteRouteCell") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "ev"))) (DoLet false false (PVar "ht") (EApp (EApp (EApp (EVar "inferPart") (EVar "env")) (EVar "h")) (EVar "elem"))) (DoLet false false (PVar "tt") (EApp (EApp (EApp (EVar "inferExpected") (EVar "env")) (EVar "t")) (EVar "list"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "binopOf") (EVar "env")) (EVar "ev")) (ELit (LString "::"))) (EVar "h")) (EVar "t")) (EVar "dref")) (EVar "ht")) (EVar "tt")))) (EApp (EApp (EVar "infer") (EVar "env")) (EApp (EApp (EApp (EApp (EVar "EBinOp") (ELit (LString "::"))) (EVar "h")) (EVar "t")) (EApp (EApp (EVar "OpPlace") (EVar "decl")) (EVar "ev"))))))))
(DFunDef false "inferExpected" ((PVar "env") (PCon "EBinOp" (PLit (LString "|>")) (PVar "x") (PVar "f") (PCon "OpPlace" (PVar "decl") (PVar "ev"))) (PVar "expected")) (EIf (EApp (EVar "givesSlots") (EVar "expected")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "arrow") (EApp (EApp (EApp (EVar "TFun") (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit))) (EApp (EApp (EVar "openRow") (EVar "mctx")) (ELit LUnit))) (EVar "expected"))) (DoLet false false (PVar "ft") (EApp (EApp (EApp (EVar "inferExpected") (EVar "env")) (EVar "f")) (EVar "arrow"))) (DoLet false false (PVar "xt") (EApp (EApp (EApp (EApp (EVar "pipedArgument") (EVar "env")) (EVar "x")) (EVar "ft")) (EVar "expected"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "binopOf") (EVar "env")) (EVar "ev")) (ELit (LString "|>"))) (EVar "x")) (EVar "f")) (EApp (EApp (EVar "siteRouteCell") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "ev"))) (EVar "xt")) (EVar "ft")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "infer") (EVar "env")) (EApp (EApp (EApp (EApp (EVar "EBinOp") (ELit (LString "|>"))) (EVar "x")) (EVar "f")) (EApp (EApp (EVar "OpPlace") (EVar "decl")) (EVar "ev")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "inferExpected" ((PVar "env") (PCon "EDoOrigin" (PVar "l") (PVar "e")) (PVar "expected")) (EIf (EApp (EVar "isDoLoweredAndThenCalleeExpr") (EApp (EApp (EVar "EDoOrigin") (EVar "l")) (EVar "e"))) (EApp (EApp (EVar "infer") (EVar "env")) (EApp (EApp (EVar "EDoOrigin") (EVar "l")) (EVar "e"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "inferExpected") (EApp (EApp (EApp (EVar "inDoChain") (EVar "env")) (EVar "l")) (EVar "e"))) (EVar "e")) (EVar "expected")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "inferExpected" ((PVar "env") (PCon "ETuple" (PVar "es")) (PVar "expected")) (EBlock (DoLet false false (PVar "slots") (EApp (EApp (EVar "map") (ELam (PWild) (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit)))) (EVar "es"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "builtAt") (EVar "env")) (EApp (EVar "tupleMono") (EVar "slots"))) (EVar "expected")) (EApp (EApp (EApp (EVar "inferTupleAt") (EVar "env")) (EVar "es")) (EVar "slots")) (EApp (EApp (EVar "infer") (EVar "env")) (EApp (EVar "ETuple") (EVar "es")))))))
(DFunDef false "inferExpected" ((PVar "env") (PCon "EHeadAnnot" (PVar "e") (PVar "ty")) (PVar "expected")) (EApp (EApp (EApp (EApp (EVar "inferPinnedAt") (EVar "env")) (EVar "e")) (EVar "ty")) (EVar "expected")))
(DFunDef false "inferExpected" ((PVar "env") (PVar "e") (PVar "expected")) (EIf (EBinOp "&&" (EApp (EVar "isArrow") (EVar "expected")) (EApp (EVar "endsInLambda") (EVar "e"))) (EApp (EApp (EApp (EVar "inferTails") (EVar "env")) (EApp (EVar "Some") (EVar "expected"))) (EVar "e")) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "buildsValue") (EVar "e"))) (EApp (EApp (EVar "endsIn") (EVar "buildsValue")) (EVar "e"))) (EApp (EVar "givesSlots") (EVar "expected"))) (EApp (EApp (EApp (EVar "inferTails") (EVar "env")) (EApp (EVar "Some") (EVar "expected"))) (EVar "e")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "inferResultFirst") (EVar "env")) (EVar "e")) (EVar "expected")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "builtAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Bool")))))
(DFunDef false "builtAt" ((PVar "env") (PVar "built") (PVar "expected")) (EIf (EBinOp "&&" (EApp (EVar "givesSlots") (EVar "expected")) (EApp (EApp (EVar "meetsBuilt") (EVar "built")) (EVar "expected"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EVar "built")) (EVar "expected"))) (DoExpr (EVar "True"))) (EVar "False")))
(DTypeSig false "givesSlots" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "givesSlots" ((PVar "expected")) (EBinOp "||" (EApp (EVar "monoHasQualifier") (EVar "expected")) (EApp (EVar "monoHasArrowInSlot") (EVar "expected"))))
(DTypeSig false "inferListLitAt" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "inferListLitAt" ((PVar "env") (PVar "es") (PVar "elem")) (EBlock (DoLet false false (PVar "produced") (EApp (EApp (EApp (EVar "checkedEach") (EVar "env")) (EVar "es")) (EApp (EApp (EVar "map") (ELam (PWild) (EVar "elem"))) (EVar "es")))) (DoLet false false (PVar "joined") (EApp (EApp (EApp (EVar "joinValueTypes") (EFieldAccess (EVar "env") "teDyn")) (EVar "JoinList")) (EVar "produced"))) (DoExpr (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EApp (EApp (EVar "zipL") (EVar "es")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "produced")))) (EVar "joined"))) (DoExpr (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "List")))) (EVar "joined")))))
(DTypeSig false "inferArrayLitAt" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "inferArrayLitAt" ((PVar "env") (PVar "es") (PVar "elem")) (EBlock (DoLet false false (PVar "produced") (EApp (EApp (EApp (EVar "checkedEach") (EVar "env")) (EVar "es")) (EApp (EApp (EVar "map") (ELam (PWild) (EVar "elem"))) (EVar "es")))) (DoLet false false (PVar "joined") (EApp (EApp (EApp (EVar "joinValueTypes") (EFieldAccess (EVar "env") "teDyn")) (EVar "JoinArray")) (EVar "produced"))) (DoExpr (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EApp (EApp (EVar "zipL") (EVar "es")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "produced")))) (EVar "joined"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "argumentInto") (EVar "env")) (EVar "None")) (EVar "elem")) (EVar "joined"))) (DoExpr (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "Array")))) (EVar "elem")))))
(DTypeSig false "inferTupleAt" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Mono")))))
(DFunDef false "inferTupleAt" ((PVar "env") (PVar "es") (PVar "slots")) (EBlock (DoLet false false (PVar "members") (EApp (EApp (EVar "zipL") (EVar "es")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EApp (EVar "checkedEach") (EVar "env")) (EVar "es")) (EVar "slots"))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "member")) (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EListLit (EVar "member"))) (EApp (EVar "snd") (EVar "member"))))) (EVar "members"))) (DoExpr (EApp (EVar "tupleMono") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "members"))))))
(DTypeSig false "checkedEach" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono")))))))
(DFunDef false "checkedEach" ((PVar "env") (PCons (PVar "e") (PVar "es")) (PCons (PVar "slot") (PVar "slots"))) (EBinOp "::" (ETuple (EApp (EVar "exprLoc") (EVar "e")) (EApp (EApp (EApp (EVar "inferPart") (EVar "env")) (EVar "e")) (EVar "slot"))) (EApp (EApp (EApp (EVar "checkedEach") (EVar "env")) (EVar "es")) (EVar "slots"))))
(DFunDef false "checkedEach" ((PVar "_env") PWild PWild) (EListLit))
(DTypeSig false "inferPart" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "inferPart" ((PVar "env") (PVar "e") (PVar "slot")) (EBlock (DoLet false false (PVar "actual") (EIf (EApp (EApp (EVar "endsIn") (EVar "buildsValue")) (EVar "e")) (EApp (EApp (EApp (EVar "inferExpected") (EVar "env")) (EVar "e")) (EVar "slot")) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "partInto") (EVar "env")) (EVar "e")) (EVar "slot")) (EVar "actual")))))
(DTypeSig false "partInto" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "partInto" ((PVar "env") (PVar "e") (PVar "slot") (PVar "actual")) (EMatch (EApp (EVar "normalize") (EVar "actual")) (arm (POr (PCon "TQual" PWild PWild) (PCon "TVar" PWild)) () (EVar "actual")) (arm PWild () (EApp (EApp (EApp (EApp (EVar "checkedInto") (EApp (EVar "inArgumentBuilt") (EVar "env"))) (EVar "e")) (EVar "slot")) (EVar "actual")))))
(DTypeSig false "inArgumentBuilt" (TyFun (TyCon "TcEnv") (TyCon "TcEnv")))
(DFunDef false "inArgumentBuilt" ((PVar "env")) (EMatch (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcBuilding") (arm (PCon "Some" (PTuple (PVar "callee") (PVar "domain"))) () (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcCallee" (EVar "callee")) (fa "dcArgument" (EApp (EVar "Some") (EApp (EVar "PartOfArgument") (EVar "domain")))))))))) (arm (PCon "None") () (EVar "env"))))
(DTypeSig false "buildsValue" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "buildsValue" ((PCon "ELoc" PWild (PVar "inner"))) (EApp (EVar "buildsValue") (EVar "inner")))
(DFunDef false "buildsValue" ((PCon "EListLit" PWild)) (EVar "True"))
(DFunDef false "buildsValue" ((PCon "EArrayLit" PWild)) (EVar "True"))
(DFunDef false "buildsValue" ((PCon "EBinOp" (PLit (LString "::")) PWild PWild PWild)) (EVar "True"))
(DFunDef false "buildsValue" ((PCon "ETuple" PWild)) (EVar "True"))
(DFunDef false "buildsValue" ((PCon "EApp" PWild PWild)) (EVar "True"))
(DFunDef false "buildsValue" ((PCon "EBinOp" (PLit (LString "|>")) PWild PWild PWild)) (EVar "True"))
(DFunDef false "buildsValue" ((PCon "EDoOrigin" PWild (PVar "inner"))) (EApp (EVar "buildsValue") (EVar "inner")))
(DFunDef false "buildsValue" ((PCon "EHeadAnnot" (PVar "inner") PWild)) (EApp (EVar "buildsValue") (EVar "inner")))
(DFunDef false "buildsValue" (PWild) (EVar "False"))
(DTypeSig false "inferArgument" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferArgument" ((PVar "env") (PVar "f") (PVar "x") (PVar "ft")) (EMatch (EApp (EVar "normalize") (EVar "ft")) (arm (PCon "TFun" (PVar "domain") PWild PWild) () (EApp (EApp (EApp (EApp (EVar "inferArgumentAt") (EVar "env")) (EApp (EApp (EVar "calleeName") (EVar "env")) (EVar "f"))) (EVar "x")) (EVar "domain"))) (arm PWild () (EApp (EApp (EVar "infer") (EVar "env")) (EVar "x")))))
(DTypeSig false "inferArgumentAt" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferArgumentAt" ((PVar "env") (PVar "callee") (PVar "x") (PVar "domain")) (EIf (EBinOp "&&" (EApp (EApp (EVar "endsIn") (EVar "buildsValue")) (EVar "x")) (EApp (EVar "givesSlots") (EVar "domain"))) (EBlock (DoLet false false (PVar "building") (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcBuilding" (EApp (EVar "Some") (ETuple (EVar "callee") (EVar "domain"))))))) (DoExpr (EApp (EApp (EApp (EVar "inferExpected") (ERecordUpdate (EVar "env") ((fa "teDyn" (EVar "building"))))) (EVar "x")) (EVar "domain")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "x")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "calleeName" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "calleeName" ((PVar "env") (PVar "appExpr")) (EMatch (EApp (EVar "appSpineName") (EVar "appExpr")) (arm (PCon "Some" (PVar "name")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "lookupLocalFlag") (EVar "env")) (EVar "name"))))) (EApp (EVar "Some") (EVar "name"))) (arm PWild () (EVar "None"))))
(DTypeSig false "inferBuiltAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferBuiltAt" ((PVar "env") (PVar "hd") (PVar "args") (PVar "expected")) (EBlock (DoLet false false (PVar "ft") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "hd"))) (DoLet false false (PVar "built") (EMatch (EApp (EApp (EVar "resultAfterArrows") (EApp (EVar "listLen") (EVar "args"))) (EVar "ft")) (arm (PCon "Some" (PVar "res")) ((GBool (EApp (EApp (EVar "meetsBuilt") (EVar "res")) (EVar "expected")))) (EApp (EVar "Some") (EVar "res"))) (arm PWild () (EVar "None")))) (DoExpr (EApp (EVar "snd") (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EApp (EVar "builtArgument") (EVar "env")) (EVar "built")) (EVar "expected"))) (ETuple (EVar "hd") (EVar "ft"))) (EVar "args"))))))
(DTypeSig false "builtArgument" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Mono") (TyFun (TyTuple (TyCon "Expr") (TyCon "Mono")) (TyFun (TyCon "Expr") (TyTuple (TyCon "Expr") (TyCon "Mono"))))))))
(DFunDef false "builtArgument" ((PVar "env") (PVar "built") (PVar "expected") (PTuple (PVar "appSoFar") (PVar "ft")) (PVar "x")) (EBlock (DoLet false false (PVar "dom") (EApp (EApp (EVar "funDomain") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EVar "normalize") (EVar "ft")))) (DoLet false false (PVar "res") (EMatch (ETuple (EApp (EVar "lamUnderLoc") (EVar "x")) (EApp (EApp (EApp (EVar "parameterSlot") (EVar "dom")) (EVar "built")) (EVar "expected"))) (arm (PTuple (PCon "Some" (PTuple (PVar "loc") (PVar "pats") (PVar "body"))) PWild) () (EBlock (DoLet false false (PVar "want") (EApp (EApp (EApp (EVar "returningAtSlots") (EVar "built")) (EVar "expected")) (EVar "dom"))) (DoLet false false (PVar "xt") (EApp (EApp (EApp (EApp (EVar "inferLamChecked") (EApp (EApp (EVar "envAtIfSome") (EVar "loc")) (EVar "env"))) (EApp (EVar "Some") (EVar "want"))) (EVar "pats")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "inferApp") (EVar "env")) (EApp (EApp (EVar "EApp") (EVar "appSoFar")) (EVar "x"))) (EVar "ft")) (EVar "xt"))))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "slot"))) () (EApp (EApp (EApp (EApp (EApp (EVar "inferCall") (EVar "env")) (EVar "appSoFar")) (EVar "x")) (EVar "ft")) (EApp (EApp (EApp (EVar "inferPart") (EVar "env")) (EVar "x")) (EVar "slot")))) (arm (PTuple (PCon "None") (PCon "None")) () (EBlock (DoLet false false (PVar "declared") (EMatch (EVar "built") (arm (PCon "Some" (PVar "res")) () (EApp (EApp (EApp (EVar "atSlots") (EVar "res")) (EVar "expected")) (EVar "dom"))) (arm (PCon "None") () (EVar "dom")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "inferCall") (EVar "env")) (EVar "appSoFar")) (EVar "x")) (EVar "ft")) (EApp (EApp (EApp (EApp (EVar "inferArgumentAt") (EVar "env")) (EApp (EApp (EVar "calleeName") (EVar "env")) (EVar "appSoFar"))) (EVar "x")) (EVar "declared")))))))) (DoExpr (EApp (EApp (EVar "settleFieldReads") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "False"))) (DoExpr (ETuple (EApp (EApp (EVar "EApp") (EVar "appSoFar")) (EVar "x")) (EVar "res")))))
(DTypeSig false "pipedArgument" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "pipedArgument" ((PVar "env") (PVar "x") (PVar "ft") (PVar "expected")) (EMatch (EApp (EVar "normalize") (EVar "ft")) (arm (PCon "TFun" (PVar "dom") PWild (PVar "res")) ((GBool (EApp (EApp (EVar "meetsBuilt") (EVar "res")) (EVar "expected")))) (EMatch (EApp (EApp (EApp (EVar "parameterSlot") (EVar "dom")) (EApp (EVar "Some") (EVar "res"))) (EVar "expected")) (arm (PCon "Some" (PVar "slot")) () (EApp (EApp (EApp (EVar "inferPart") (EVar "env")) (EVar "x")) (EVar "slot"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "inferArgumentAt") (EVar "env")) (EVar "None")) (EVar "x")) (EApp (EApp (EApp (EVar "atSlots") (EVar "res")) (EVar "expected")) (EVar "dom")))))) (arm PWild () (EApp (EApp (EVar "infer") (EVar "env")) (EVar "x")))))
(DTypeSig false "meetsBuilt" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "meetsBuilt" ((PVar "res") (PVar "expected")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "res")) (EApp (EVar "normalize") (EVar "expected"))) (arm (PTuple (PCon "TFun" PWild PWild (PVar "a")) (PCon "TFun" PWild PWild (PVar "b"))) () (EApp (EApp (EVar "meetsBuilt") (EVar "a")) (EVar "b"))) (arm PWild () (EBinOp "&&" (EBinOp "||" (EApp (EVar "isSome") (EApp (EVar "headTyconNameMono") (EVar "expected"))) (EApp (EVar "isApplied") (EVar "expected"))) (EApp (EVar "not") (EApp (EApp (EVar "spineHeadsClash") (EVar "res")) (EVar "expected")))))))
(DTypeSig false "isApplied" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "isApplied" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TApp" PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "returningAtSlots" (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "returningAtSlots" ((PCon "None") PWild (PVar "dom")) (EVar "dom"))
(DFunDef false "returningAtSlots" ((PCon "Some" (PVar "res")) (PVar "expected") (PVar "dom")) (ELetGroup ((lgb "returning" (clause ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" (PVar "a") (PVar "row") (PVar "b")) () (EApp (EApp (EApp (EVar "TFun") (EVar "a")) (EVar "row")) (EApp (EVar "returning") (EVar "b")))) (arm (PVar "other") () (EApp (EApp (EApp (EVar "atSlots") (EVar "res")) (EVar "expected")) (EVar "other"))))))) (EMatch (EApp (EVar "normalize") (EVar "dom")) (arm (PCon "TFun" (PVar "a") (PVar "row") (PVar "b")) () (EApp (EApp (EApp (EVar "TFun") (EVar "a")) (EVar "row")) (EApp (EVar "returning") (EVar "b")))) (arm PWild () (EVar "dom")))))
(DTypeSig false "parameterSlot" (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Mono"))))))
(DFunDef false "parameterSlot" ((PVar "dom") (PVar "built") (PVar "expected")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "dom")) (EVar "built")) (arm (PTuple (PCon "TVar" (PVar "cell")) (PCon "Some" (PVar "res"))) () (EApp (EApp (EApp (EVar "slotFor") (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "res")) (EVar "expected"))) (arm PWild () (EVar "None"))))
(DTypeSig false "inferTails" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Expr") (TyCon "Mono")))))
(DFunDef false "inferTails" ((PVar "env") (PCon "None") (PVar "e")) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e")))
(DFunDef false "inferTails" ((PVar "env") (PVar "want") (PAs "located" (PCon "ELoc" (PVar "l") (PVar "e")))) (EIf (EApp (EVar "isSome") (EApp (EVar "occurrenceName") (EVar "e"))) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "located")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "inferTails") (EApp (EApp (EVar "envAt") (EApp (EVar "Some") (EVar "l"))) (EVar "env"))) (EVar "want")) (EVar "e")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "inferTails" ((PVar "env") (PCon "Some" (PVar "want")) (PCon "ELam" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EVar "inferExpected") (EVar "env")) (EApp (EApp (EVar "ELam") (EVar "pats")) (EVar "body"))) (EVar "want")))
(DFunDef false "inferTails" ((PVar "env") (PVar "want") (PCon "EIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EApp (EApp (EVar "inferIf") (EVar "env")) (EVar "want")) (EVar "c")) (EVar "t")) (EVar "e")))
(DFunDef false "inferTails" ((PVar "env") (PVar "want") (PCon "EMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EApp (EApp (EVar "inferMatch") (EVar "env")) (EVar "want")) (EVar "scrut")) (EVar "arms")))
(DFunDef false "inferTails" ((PVar "env") (PVar "want") (PCon "ELet" PWild (PVar "isFun") (PVar "pat") (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferLet") (EVar "env")) (EVar "want")) (EVar "isFun")) (EVar "pat")) (EVar "e1")) (EVar "e2")))
(DFunDef false "inferTails" ((PVar "env") (PVar "want") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "inferLetGroup") (EVar "env")) (EVar "want")) (EVar "binds")) (EVar "body")))
(DFunDef false "inferTails" ((PVar "env") (PVar "want") (PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EApp (EVar "inferBlock") (EVar "env")) (EVar "want")) (EVar "stmts")))
(DFunDef false "inferTails" ((PVar "env") (PCon "Some" (PVar "want")) (PVar "e")) (EIf (EBinOp "&&" (EApp (EVar "buildsValue") (EVar "e")) (EApp (EVar "givesSlots") (EVar "want"))) (EApp (EApp (EApp (EVar "inferExpected") (EVar "env")) (EVar "e")) (EVar "want")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "inferTails" ((PVar "env") PWild (PVar "e")) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e")))
(DTypeSig false "endsInLambda" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "endsInLambda" ((PVar "e")) (EApp (EApp (EVar "endsIn") (EVar "isLambda")) (EVar "e")))
(DTypeSig false "isLambda" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isLambda" ((PCon "ELam" PWild PWild)) (EVar "True"))
(DFunDef false "isLambda" (PWild) (EVar "False"))
(DTypeSig false "endsIn" (TyFun (TyFun (TyCon "Expr") (TyCon "Bool")) (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "endsIn" ((PVar "leaf") (PCon "ELoc" PWild (PVar "e"))) (EApp (EApp (EVar "endsIn") (EVar "leaf")) (EVar "e")))
(DFunDef false "endsIn" ((PVar "leaf") (PCon "EIf" PWild (PVar "t") (PVar "e"))) (EBinOp "||" (EApp (EApp (EVar "endsIn") (EVar "leaf")) (EVar "t")) (EApp (EApp (EVar "endsIn") (EVar "leaf")) (EVar "e"))))
(DFunDef false "endsIn" ((PVar "leaf") (PCon "EMatch" PWild (PVar "arms"))) (EApp (EApp (EVar "anyList") (ELam ((PCon "Arm" PWild PWild (PVar "body"))) (EApp (EApp (EVar "endsIn") (EVar "leaf")) (EVar "body")))) (EVar "arms")))
(DFunDef false "endsIn" ((PVar "leaf") (PCon "ELet" PWild PWild PWild PWild (PVar "body"))) (EApp (EApp (EVar "endsIn") (EVar "leaf")) (EVar "body")))
(DFunDef false "endsIn" ((PVar "leaf") (PCon "ELetGroup" PWild (PVar "body"))) (EApp (EApp (EVar "endsIn") (EVar "leaf")) (EVar "body")))
(DFunDef false "endsIn" ((PVar "leaf") (PCon "EBlock" (PVar "stmts"))) (EMatch (EApp (EVar "last") (EVar "stmts")) (arm (PCon "Some" (PCon "DoExpr" (PVar "e"))) () (EApp (EApp (EVar "endsIn") (EVar "leaf")) (EVar "e"))) (arm PWild () (EVar "False"))))
(DFunDef false "endsIn" ((PVar "leaf") (PVar "e")) (EApp (EVar "leaf") (EVar "e")))
(DTypeSig false "isArrow" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "isArrow" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" PWild PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "inferResultFirst" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "inferResultFirst" ((PVar "env") (PVar "e") (PVar "expected")) (EIf (EBinOp "&&" (EApp (EVar "monoHasArrowInSlot") (EVar "expected")) (EApp (EApp (EVar "monoHasNonCovariantSlot") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "expected"))) (EMatch (EApp (EVar "appSpineExpr") (EVar "e")) (arm (PTuple (PVar "hd") (PVar "args")) () (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "args")) (EApp (EVar "not") (EApp (EVar "plainAppHead") (EVar "hd")))) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e")) (EApp (EApp (EApp (EApp (EVar "inferAppResultFirst") (EVar "env")) (EVar "hd")) (EVar "args")) (EVar "expected"))))) (EMatch (EApp (EVar "appSpineExpr") (EVar "e")) (arm (PTuple (PVar "hd") (PVar "args")) () (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "args")) (EApp (EVar "givesSlots") (EVar "expected"))) (EApp (EApp (EApp (EApp (EVar "inferBuiltAt") (EVar "env")) (EVar "hd")) (EVar "args")) (EVar "expected")) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e")))))))
(DTypeSig false "inferLamWhereValue" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferLamWhereValue" ((PVar "env") (PVar "pats") (PVar "body") (PVar "want")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "msg") (EApp (EApp (EApp (EVar "lambdaWhereValueMsg") (EApp (EVar "plainParameters") (EVar "pats"))) (EApp (EVar "listLen") (EVar "pats"))) (EApp (EApp (EVar "ppTypeHere") (EVar "mctx")) (EVar "want")))) (DoExpr (EMatch (EApp (EApp (EVar "callMeantHelp") (EVar "env")) (EVar "pats")) (arm (PCon "Some" (PVar "help")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TTypeMismatch")) (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "msg")) (EVar "help")) (EVar "None"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TTypeMismatch")) (EVar "msg"))))) (DoLet false false PWild (EApp (EApp (EApp (EVar "inferLam") (EVar "env")) (EVar "pats")) (EVar "body"))) (DoExpr (EVar "want"))))
(DTypeSig false "plainParameters" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "plainParameters" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "plainParameters" ((PCons (PCon "PVar" (PVar "x") PWild PWild) (PVar "rest"))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "x") (EVar "$sec$s")))) (EApp (EVar "plainParameters") (EVar "rest"))))
(DFunDef false "plainParameters" (PWild) (EVar "None"))
(DTypeSig false "callMeantHelp" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "callMeantHelp" ((PVar "env") (PCons (PCon "PVar" (PVar "f") PWild PWild) (PVar "rest"))) (EMatch (ETuple (EApp (EApp (EVar "map") (EVar "functionScheme")) (EApp (EApp (EVar "lookupVar") (EVar "env")) (EVar "f"))) (EApp (EVar "plainParameters") (EVar "rest"))) (arm (PTuple (PCon "Some" (PCon "True")) (PCon "Some" (PCons (PVar "p") (PVar "ps")))) () (EApp (EVar "Some") (EApp (EApp (EVar "lambdaCallMeantHelp") (EVar "f")) (EBinOp "::" (EVar "p") (EVar "ps"))))) (arm PWild () (EVar "None"))))
(DFunDef false "callMeantHelp" (PWild PWild) (EVar "None"))
(DTypeSig false "functionScheme" (TyFun (TyCon "Scheme") (TyCon "Bool")))
(DFunDef false "functionScheme" ((PVar "s")) (EMatch (EApp (EVar "normalize") (EApp (EVar "schemeMono") (EVar "s"))) (arm (PCon "TFun" PWild PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "appSpineExpr" (TyFun (TyCon "Expr") (TyTuple (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr")))))
(DFunDef false "appSpineExpr" ((PVar "e")) (EApp (EApp (EVar "appSpineExprGo") (EVar "e")) (EListLit)))
(DTypeSig false "appSpineExprGo" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyTuple (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))))
(DFunDef false "appSpineExprGo" ((PCon "EApp" (PVar "f") (PVar "x")) (PVar "args")) (EApp (EApp (EVar "appSpineExprGo") (EVar "f")) (EBinOp "::" (EVar "x") (EVar "args"))))
(DFunDef false "appSpineExprGo" ((PCon "ELoc" PWild (PCon "EApp" (PVar "f") (PVar "x"))) (PVar "args")) (EApp (EApp (EVar "appSpineExprGo") (EApp (EApp (EVar "EApp") (EVar "f")) (EVar "x"))) (EVar "args")))
(DFunDef false "appSpineExprGo" ((PVar "e") (PVar "args")) (ETuple (EVar "e") (EVar "args")))
(DTypeSig false "plainAppHead" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "plainAppHead" ((PCon "ELoc" PWild (PVar "inner"))) (EApp (EVar "plainAppHead") (EVar "inner")))
(DFunDef false "plainAppHead" ((PCon "EVar" PWild)) (EVar "True"))
(DFunDef false "plainAppHead" ((PCon "ERef" PWild PWild)) (EVar "True"))
(DFunDef false "plainAppHead" ((PCon "EDictAt" PWild PWild PWild)) (EVar "True"))
(DFunDef false "plainAppHead" (PWild) (EVar "False"))
(DTypeSig false "inferAppResultFirst" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferAppResultFirst" ((PVar "env") (PVar "hd") (PVar "args") (PVar "expected")) (EBlock (DoLet false false (PVar "ft") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "hd"))) (DoExpr (EMatch (EApp (EApp (EVar "resultAfterArrows") (EApp (EVar "listLen") (EVar "args"))) (EVar "ft")) (arm (PCon "Some" (PVar "res")) () (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoOrd") (EFieldAccess (EVar "env") "teDyn")) (EVar "False")) (EVar "True")) (EVar "expected")) (EVar "res"))) (arm (PCon "None") () (ELit LUnit)))) (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EVar "inferAppArgsAgainst") (EVar "env")) (EVar "hd")) (EVar "ft")) (EVar "args"))) (DoExpr (EApp (EApp (EVar "settleFieldReads") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "False"))) (DoExpr (EVar "res"))))
(DTypeSig false "inferAppArgsAgainst" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Mono"))))))
(DFunDef false "inferAppArgsAgainst" ((PVar "_env") PWild (PVar "ft") (PList)) (EVar "ft"))
(DFunDef false "inferAppArgsAgainst" ((PVar "env") (PVar "appSoFar") (PVar "ft") (PCons (PVar "x") (PVar "rest"))) (EBlock (DoLet false false (PVar "xt") (EApp (EApp (EApp (EVar "argumentAgainst") (EVar "env")) (EVar "x")) (EApp (EApp (EVar "funDomain") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EVar "normalize") (EVar "ft"))))) (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EApp (EVar "inferCall") (EVar "env")) (EVar "appSoFar")) (EVar "x")) (EVar "ft")) (EVar "xt"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "inferAppArgsAgainst") (EVar "env")) (EApp (EApp (EVar "EApp") (EVar "appSoFar")) (EVar "x"))) (EVar "res")) (EVar "rest")))))
(DTypeSig false "argumentAgainst" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "argumentAgainst" ((PVar "env") (PVar "x") (PVar "dom")) (EMatch (EApp (EVar "lamUnderLoc") (EVar "x")) (arm (PCon "Some" (PTuple (PVar "loc") (PVar "pats") (PVar "body"))) () (EApp (EApp (EApp (EApp (EVar "inferLamChecked") (EApp (EApp (EVar "envAtIfSome") (EVar "loc")) (EVar "env"))) (EApp (EVar "Some") (EVar "dom"))) (EVar "pats")) (EVar "body"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "inferExpected") (EVar "env")) (EVar "x")) (EVar "dom")))))
(DTypeSig false "inferAppExpr" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Mono")))))
(DFunDef false "inferAppExpr" ((PVar "env") (PVar "f") (PVar "x")) (EMatch (EApp (EVar "lamUnderLoc") (EVar "x")) (arm (PCon "Some" (PTuple (PVar "loc") (PVar "pats") (PVar "body"))) () (EBlock (DoLet false false (PVar "ft") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "f"))) (DoLet false false (PVar "lamExpected") (EApp (EApp (EVar "funDomain") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EVar "normalize") (EVar "ft")))) (DoLet false false (PVar "xt") (EApp (EApp (EApp (EApp (EVar "inferLamChecked") (EApp (EApp (EVar "envAtIfSome") (EVar "loc")) (EVar "env"))) (EApp (EVar "Some") (EVar "lamExpected"))) (EVar "pats")) (EVar "body"))) (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EVar "inferApp") (EVar "env")) (EApp (EApp (EVar "EApp") (EVar "f")) (EVar "x"))) (EVar "ft")) (EVar "xt"))) (DoExpr (EApp (EApp (EVar "settleFieldReads") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "False"))) (DoExpr (EVar "res")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "ft") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "f"))) (DoLet false false (PVar "xt") (EApp (EApp (EApp (EApp (EVar "inferArgument") (EVar "env")) (EVar "f")) (EVar "x")) (EVar "ft"))) (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EApp (EVar "inferCall") (EVar "env")) (EVar "f")) (EVar "x")) (EVar "ft")) (EVar "xt"))) (DoExpr (EApp (EApp (EVar "settleFieldReads") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "False"))) (DoExpr (EVar "res"))))))
(DTypeSig false "inferCall" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))))
(DFunDef false "inferCall" ((PVar "env") (PVar "f") (PVar "x") (PVar "ft") (PVar "xt")) (EMatch (EApp (EApp (EApp (EVar "tupleCallShapeHint") (EVar "f")) (EVar "x")) (EVar "ft")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "inferApp") (EVar "env")) (EApp (EApp (EVar "EApp") (EVar "f")) (EVar "x"))) (EVar "ft")) (EVar "xt"))) (arm (PCon "Some" (PTuple (PVar "help") (PVar "fix"))) () (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "hinted") (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcTupleCall" (EApp (EVar "Some") (ETuple (EVar "help") (EVar "fix")))))))))) (DoLet false false (PTuple (PVar "erred") (PVar "res")) (EApp (EApp (EVar "erredDuring") (EVar "mctx")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "inferApp") (EVar "hinted")) (EApp (EApp (EVar "EApp") (EVar "f")) (EVar "x"))) (EVar "ft")) (EVar "xt"))))) (DoExpr (EIf (EVar "erred") (EBlock (DoLet false false (PVar "explained") (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EVar "mctx")) (EVar "explained")) (EVar "explained"))) (DoExpr (EVar "explained"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "tupleCallCandidates")) (EBinOp "::" (ETuple (EVar "res") (EVar "help") (EVar "fix")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "tupleCallCandidates") "value")))) (DoExpr (EVar "res")))))))))
(DTypeSig false "lamUnderLoc" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))
(DFunDef false "lamUnderLoc" ((PCon "ELam" (PVar "pats") (PVar "body"))) (EApp (EVar "Some") (ETuple (EVar "None") (EVar "pats") (EVar "body"))))
(DFunDef false "lamUnderLoc" ((PCon "ELoc" (PVar "l") (PCon "ELam" (PVar "pats") (PVar "body")))) (EApp (EVar "Some") (ETuple (EApp (EVar "Some") (EVar "l")) (EVar "pats") (EVar "body"))))
(DFunDef false "lamUnderLoc" ((PCon "ELoc" PWild (PAs "inner" (PCon "ELoc" PWild PWild)))) (EApp (EVar "lamUnderLoc") (EVar "inner")))
(DFunDef false "lamUnderLoc" (PWild) (EVar "None"))
(DTypeSig false "funDomain" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "Mono"))))
(DFunDef false "funDomain" ((PVar "_mctx") (PCon "TFun" (PVar "a") PWild PWild)) (EVar "a"))
(DFunDef false "funDomain" ((PVar "mctx") PWild) (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit)))
(DTypeSig false "inferLamChecked" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "Mono"))))))
(DFunDef false "inferLamChecked" ((PVar "env") (PVar "expected") (PVar "pats") (PVar "body")) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EApp (EVar "inferBindingChecked") (EVar "True")) (EVar "env")) (EVar "expected")) (EVar "pats")) (EVar "body"))))
(DTypeSig true "inferBindingChecked" (TyFun (TyCon "Bool") (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyTuple (TyCon "Mono") (TyCon "EffRow"))))))))
(DFunDef false "inferBindingChecked" ((PVar "judge") (PVar "outer") (PVar "expected") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "env") (EApp (EApp (EApp (EVar "inBodyOf") (EVar "pats")) (EVar "body")) (EVar "outer"))) (DoLet false false (PVar "lits") (EApp (EApp (EVar "takePatLits") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPats") (EVar "env")) (EVar "pats"))) (DoLet false false (PVar "arity") (EApp (EVar "listLen") (EVar "pats"))) (DoLet false false (PVar "params") (EMatch (EVar "expected") (arm (PCon "Some" (PVar "want")) () (EApp (EApp (EApp (EApp (EVar "bindParams") (EVar "env")) (EVar "pats")) (EApp (EVar "fst") (EVar "pr"))) (EApp (EApp (EVar "expectedParamTypes") (EVar "want")) (EVar "arity")))) (arm (PCon "None") () (EApp (EVar "fst") (EVar "pr"))))) (DoLet false false (PVar "scope") (EApp (EApp (EVar "openExistentialScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EApp (EVar "takeOpenedExistentials") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit)))) (DoExpr (EApp (EApp (EApp (EVar "settlePatLits") (EFieldAccess (EVar "env") "teDyn")) (EVar "None")) (EVar "lits"))) (DoExpr (EIf (EVar "judge") (EApp (EApp (EApp (EVar "checkBinderPats") (EVar "env")) (EVar "params")) (EVar "pats")) (ELit LUnit))) (DoLet false false (PTuple (PVar "bodyTy") (PVar "bodyEff")) (EApp (EApp (EApp (EVar "captureEffects") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "curEffect")) (EApp (EVar "joinCellOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph"))) (ELam (PWild) (EBlock (DoLet false false (PVar "bodyEnv") (EApp (EApp (EApp (EVar "extendPatVars") (EVar "env")) (EVar "pats")) (EApp (EVar "snd") (EVar "pr")))) (DoExpr (EMatch (EVar "expected") (arm (PCon "Some" (PVar "want")) () (EMatch (EApp (EApp (EVar "resultAfterArrows") (EVar "arity")) (EVar "want")) (arm (PCon "Some" (PVar "result")) () (EApp (EApp (EApp (EVar "inferChecked") (EVar "bodyEnv")) (EVar "body")) (EVar "result"))) (arm (PCon "None") () (EApp (EApp (EVar "infer") (EVar "bodyEnv")) (EVar "body"))))) (arm (PCon "None") () (EApp (EApp (EVar "infer") (EVar "bodyEnv")) (EVar "body"))))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "closeExistentialScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "scope")) (EVar "bodyTy")) (EApp (EVar "exprLoc") (EVar "body")))) (DoLet false false (PVar "force") (EIf (EApp (EVar "isEmptyL") (EVar "pats")) (EVar "bodyEff") (EVar "pureRow"))) (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "bodyArrows") (EVar "params")) (EVar "bodyEff")) (EVar "bodyTy"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordClauseFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "body")) (EVar "arity")) (EApp (EApp (EVar "optionOr") (EVar "own")) (EVar "expected")))) (DoExpr (ETuple (EVar "own") (EVar "force")))))
(DTypeSig false "isDoLoweredAndThenCallee" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isDoLoweredAndThenCallee" ((PCon "EApp" (PVar "callee") PWild)) (EApp (EVar "isDoLoweredAndThenCalleeExpr") (EVar "callee")))
(DFunDef false "isDoLoweredAndThenCallee" (PWild) (EVar "False"))
(DTypeSig false "isDoLoweredAndThenCalleeExpr" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isDoLoweredAndThenCalleeExpr" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "isDoLoweredAndThenCalleeExpr") (EVar "e")))
(DFunDef false "isDoLoweredAndThenCalleeExpr" ((PCon "EDoOrigin" PWild (PCon "EVar" (PVar "x")))) (EApp (EVar "isDoBindMethod") (EVar "x")))
(DFunDef false "isDoLoweredAndThenCalleeExpr" ((PCon "EDoOrigin" PWild (PCon "ERef" (PVar "x") PWild))) (EApp (EVar "isDoBindMethod") (EVar "x")))
(DFunDef false "isDoLoweredAndThenCalleeExpr" ((PCon "EDoOrigin" PWild (PCon "EMethodAt" (PVar "x") PWild PWild))) (EApp (EVar "isDoBindMethod") (EVar "x")))
(DFunDef false "isDoLoweredAndThenCalleeExpr" ((PCon "EDoOrigin" PWild (PCon "EDictAt" (PVar "x") PWild PWild))) (EApp (EVar "isDoBindMethod") (EVar "x")))
(DFunDef false "isDoLoweredAndThenCalleeExpr" (PWild) (EVar "False"))
(DTypeSig false "isDoBindMethod" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isDoBindMethod" ((PVar "x")) (EBinOp "||" (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "andThen"))) (EVar "x")) (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "deferThen"))) (EVar "x"))))
(DTypeSig false "tupleArgElems" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Expr")))))
(DFunDef false "tupleArgElems" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "tupleArgElems") (EVar "e")))
(DFunDef false "tupleArgElems" ((PCon "ETuple" (PVar "es"))) (EApp (EVar "Some") (EVar "es")))
(DFunDef false "tupleArgElems" (PWild) (EVar "None"))
(DTypeSig false "tupleCallSpanLoc" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "tupleCallSpanLoc" ((PVar "f") (PVar "x")) (EMatch (ETuple (EApp (EVar "exprLoc") (EVar "f")) (EApp (EVar "exprLoc") (EVar "x"))) (arm (PTuple (PCon "Some" (PCon "Loc" (PVar "file") (PVar "sl") (PVar "sc") PWild PWild)) (PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec")))) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")))) (arm PWild () (EVar "None"))))
(DTypeSig false "buildTupleCallHint" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String")))))))))
(DFunDef false "buildTupleCallHint" ((PVar "name") (PVar "es") (PVar "f") (PVar "x")) (EMatch (EApp (EVar "renderCallArgs") (EVar "es")) (arm (PCon "Some" (PVar "parts")) () (EBlock (DoLet false false (PVar "argsCsv") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "parts"))) (DoLet false false (PVar "argsSpaced") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EVar "parts"))) (DoLet false false (PVar "spread") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "argsSpaced"))) (ELit (LString "")))) (DoLet false false (PVar "help") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Medaka calls functions with spaces, not parentheses: `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "("))) (EApp (EVar "$core.display") (EVar "argsCsv"))) (ELit (LString ")` passes the single tuple `("))) (EApp (EVar "$core.display") (EVar "argsCsv"))) (ELit (LString ")`; did you mean `"))) (EApp (EVar "$core.display") (EVar "spread"))) (ELit (LString "`?")))) (DoLet false false (PVar "fix") (EApp (EApp (EVar "map") (ELam ((PVar "span")) (ETuple (EVar "span") (EVar "spread")))) (EApp (EApp (EVar "tupleCallSpanLoc") (EVar "f")) (EVar "x")))) (DoExpr (ETuple (EVar "help") (EVar "fix"))))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "n") (EApp (EVar "listLen") (EVar "es"))) (DoLet false false (PVar "help") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Medaka calls functions with spaces, not parentheses: `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "(...)` passes one "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "-tuple, not "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " arguments; separate them with spaces, as in `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " x y`")))) (DoExpr (ETuple (EVar "help") (EVar "None")))))))
(DTypeSig false "tupleCallShapeHint" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String")))))))))
(DFunDef false "tupleCallShapeHint" ((PVar "f") (PVar "x") (PVar "ft")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "tupleArgElems") (EVar "x"))) (ELam ((PVar "es")) (ELet false (PVar "n") (EApp (EVar "listLen") (EVar "es")) (ELet false (PVar "arity") (EApp (EVar "funArity") (EVar "ft")) (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (ELit (LInt 2))) (EBinOp "<" (EVar "arity") (EVar "n"))) (EVar "None") (EIf (EBinOp "&&" (EBinOp ">" (EVar "arity") (EVar "n")) (EApp (EVar "isNone") (EApp (EVar "domainHeadName") (EVar "ft")))) (EVar "None") (EIf (EApp (EApp (EVar "domainIsTupleOfArity") (EVar "ft")) (EVar "n")) (EVar "None") (EApp (EApp (EVar "map") (ELam ((PVar "name")) (EApp (EApp (EApp (EApp (EVar "buildTupleCallHint") (EVar "name")) (EVar "es")) (EVar "f")) (EVar "x")))) (EApp (EVar "appSpineName") (EVar "f")))))))))))
(DTypeSig false "domainHeadName" (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "domainHeadName" ((PVar "ft")) (EMatch (EApp (EVar "normalize") (EVar "ft")) (arm (PCon "TFun" (PVar "dom") PWild PWild) () (EApp (EVar "headTyconNameMono") (EVar "dom"))) (arm PWild () (EVar "None"))))
(DTypeSig false "containerParamIsThenable" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "containerParamIsThenable" ((PVar "env") (PVar "ft")) (EMatch (EApp (EVar "normalize") (EVar "ft")) (arm (PCon "TFun" (PVar "dom") PWild PWild) () (EMatch (EApp (EVar "normalize") (EVar "dom")) (arm (PCon "TApp" (PVar "h") PWild) () (EBlock (DoLet false false (PVar "ids") (EApp (EVar "monoUnboundIds") (EVar "h"))) (DoLet false false (PVar "thenableIds") (EApp (EApp (EVar "flatMap") (ELam ((PVar "o")) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName") (ELit (LString "Thenable"))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "args")) (EListLit)))) (EApp (EApp (EVar "callUOblsWindow") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit (LInt 0))))) (DoExpr (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "thenableIds")))) (EVar "ids"))))) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "inferApp" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferApp" ((PVar "env") (PVar "appExpr") (PVar "ft") (PVar "xt")) (EBlock (DoLet false false (PVar "r") (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EMatch (EApp (EVar "headTyconNameMono") (EVar "ft")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "inferAppNotFunction") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "appExpr")) (EVar "ft")) (EVar "xt")) (EVar "r"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "containerParamScalarArg") (EVar "ft")) (EVar "xt")) (arm (PCon "Some" (PVar "scalarTy")) () (EBlock (DoLet false false (PVar "isDoBind") (EApp (EVar "isDoLoweredAndThenCallee") (EVar "appExpr"))) (DoLet false false (PVar "isUnitDo") (EBinOp "&&" (EVar "isDoBind") (EBinOp "==" (EVar "scalarTy") (ELit (LString "Unit"))))) (DoLet false false (PVar "isDeferred") (EBinOp "&&" (EVar "isDoBind") (EApp (EVar "doChainIsDeferred") (EVar "appExpr")))) (DoLet false false (PVar "isThenable") (EApp (EApp (EVar "containerParamIsThenable") (EVar "env")) (EVar "ft"))) (DoLet false false (PVar "msg") (EIf (EVar "isDoBind") (EApp (EApp (EVar "doBindArgMsg") (EVar "isDeferred")) (EVar "scalarTy")) (EIf (EVar "isThenable") (EApp (EApp (EVar "thenableArgMsg") (EApp (EVar "appSpineName") (EVar "appExpr"))) (EVar "scalarTy")) (EApp (EApp (EVar "containerArgMsg") (EApp (EVar "appSpineName") (EVar "appExpr"))) (EVar "scalarTy"))))) (DoLet false false (PVar "hint") (EIf (EVar "isDoBind") (EApp (EApp (EVar "doBindArgHint") (EVar "isDeferred")) (EVar "scalarTy")) (EIf (EVar "isThenable") (EApp (EVar "thenableArgHint") (EVar "scalarTy")) (EApp (EApp (EVar "containerArgHint") (EApp (EVar "appSpineName") (EVar "appExpr"))) (EVar "scalarTy"))))) (DoExpr (EIf (EBinOp "&&" (EVar "isUnitDo") (EApp (EVar "doUnitAlready") (EFieldAccess (EVar "env") "teDyn"))) (EApp (EApp (EVar "noteTypeErrorDetected") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "TTypeMismatch")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "appArgLoc") (EVar "appExpr"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcLoc"))) (EVar "msg")) (EVar "hint")) (EVar "None")))) (DoExpr (EIf (EVar "isUnitDo") (EApp (EApp (EVar "each") (ELam ((PVar "doCtx")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "doCtx") "doUnitReported")) (EVar "True")))) (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcDo")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "ft")) (EVar "xt"))) (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "r")) (EVar "r"))) (DoExpr (EVar "r")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "appArgLoc") (EVar "appExpr"))) (EVar "env"))) (DoLet false false (PVar "eff") (EApp (EApp (EApp (EApp (EApp (EVar "applicationRow") (EVar "at")) (EVar "appExpr")) (EVar "ft")) (EVar "xt")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "performEffect") (EFieldAccess (EFieldAccess (EVar "at") "teDyn") "dcModule")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "at") "teDyn") "dcModule") "mcCells") "curEffect")) (EVar "eff"))) (DoExpr (EApp (EApp (EVar "notePerformSite") (EVar "env")) (EVar "eff"))) (DoExpr (EVar "r"))))))))))
(DTypeSig false "noteDoStatement" (TyFun (TyCon "DynCtx") (TyCon "Unit")))
(DFunDef false "noteDoStatement" ((PVar "dyn")) (EMatch (ETuple (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc") (EFieldAccess (EVar "dyn") "dcDo")) (arm (PTuple (PCon "Some" (PVar "at")) (PCon "Some" (PVar "block"))) () (EApp (EApp (EApp (EVar "noteExprPart") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "at")) (EFieldAccess (EVar "block") "doLoc"))) (arm PWild () (ELit LUnit))))
(DTypeSig false "doUnitAlready" (TyFun (TyCon "DynCtx") (TyCon "Bool")))
(DFunDef false "doUnitAlready" ((PVar "dyn")) (EMatch (EFieldAccess (EVar "dyn") "dcDo") (arm (PCon "Some" (PVar "doCtx")) () (EUnOp "!" (EFieldAccess (EVar "doCtx") "doUnitReported"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "argumentInto" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Expr")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "argumentInto" ((PVar "env") (PVar "arg") (PVar "dom") (PVar "xt")) (EApp (EApp (EApp (EApp (EApp (EVar "argumentIntoOrd") (EVar "False")) (EVar "env")) (EVar "arg")) (EVar "dom")) (EVar "xt")))
(DTypeSig false "argumentIntoOrd" (TyFun (TyCon "Bool") (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Expr")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "argumentIntoOrd" ((PVar "valueFirst") (PVar "env") (PVar "arg") (PVar "dom") (PVar "xt")) (EBlock (DoExpr (EMatch (EVar "arg") (arm (PCon "Some" (PVar "e")) () (EApp (EApp (EApp (EApp (EVar "recordValueFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "e")) (EVar "dom")) (EVar "xt"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EMatch (EApp (EVar "normalize") (EVar "dom")) (arm (PCon "TQual" (PVar "d") (PVar "q")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "unknownAtSlot") (EFieldAccess (EVar "env") "teDyn")) (EVar "xt")) (EVar "d")) (EVar "q"))) (DoLet false false (PTuple (PVar "mistyped") PWild) (EApp (EApp (EVar "erredDuring") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoOrd") (EFieldAccess (EVar "env") "teDyn")) (EVar "valueFirst")) (EVar "True")) (EVar "d")) (EVar "xt"))))) (DoExpr (EIf (EApp (EVar "not") (EVar "mistyped")) (EApp (EApp (EApp (EApp (EVar "wantSlotAuthority") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "xt")) (EApp (EApp (EApp (EApp (EApp (EVar "argumentAuthority") (EApp (EVar "fieldTypeOf") (EFieldAccess (EVar "env") "teDyn"))) (EVar "env")) (EApp (EVar "authDomainTop") (EVar "q"))) (EVar "arg")) (EVar "xt"))) (EVar "q")) (ELit LUnit))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoOrd") (EFieldAccess (EVar "env") "teDyn")) (EVar "valueFirst")) (EVar "True")) (EVar "dom")) (EVar "xt")))))))
(DTypeSig false "checkedInto" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "checkedInto" ((PVar "env") (PVar "e") (PVar "expected") (PVar "actual")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordValueFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "e")) (EVar "expected")) (EVar "actual"))) (DoExpr (EMatch (EApp (EVar "normalize") (EVar "expected")) (arm (PCon "TQual" PWild PWild) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "argumentInto") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprLoc") (EVar "e"))) (EVar "env"))) (EApp (EVar "Some") (EVar "e"))) (EVar "expected")) (EVar "actual"))) (DoExpr (EVar "expected")))) (arm PWild () (EVar "actual"))))))
(DTypeSig false "inferChecked" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "inferChecked" ((PVar "env") (PVar "e") (PVar "expected")) (EApp (EApp (EApp (EApp (EVar "checkedInto") (EVar "env")) (EVar "e")) (EVar "expected")) (EApp (EApp (EApp (EVar "inferExpected") (EVar "env")) (EVar "e")) (EVar "expected"))))
(DTypeSig false "appArgExpr" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))))
(DFunDef false "appArgExpr" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "appArgExpr") (EVar "e")))
(DFunDef false "appArgExpr" ((PCon "EApp" PWild (PVar "x"))) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "appArgExpr" (PWild) (EVar "None"))
(DTypeSig false "appCalleeExpr" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))))
(DFunDef false "appCalleeExpr" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "appCalleeExpr") (EVar "e")))
(DFunDef false "appCalleeExpr" ((PCon "EApp" (PVar "f") PWild)) (EApp (EVar "Some") (EVar "f")))
(DFunDef false "appCalleeExpr" (PWild) (EVar "None"))
(DTypeSig false "applicationRow" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "EffRow")))))))
(DFunDef false "applicationRow" ((PVar "env") (PVar "appExpr") (PVar "ft") (PVar "xt") (PVar "result")) (EMatch (EApp (EVar "normalize") (EVar "ft")) (arm (PCon "TFun" (PVar "dom") (PVar "row") (PVar "res")) () (EBlock (DoLet false false (PVar "calleeDyn") (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcCallee" (EApp (EApp (EVar "calleeName") (EVar "env")) (EVar "appExpr")))))) (DoLet false false (PVar "argEnv") (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EVar "calleeDyn") ((fa "dcArgument" (EApp (EVar "Some") (EApp (EApp (EApp (EVar "WholeArgument") (EVar "appExpr")) (EVar "dom")) (EVar "xt")))))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "argumentInto") (EVar "argEnv")) (EApp (EVar "appArgExpr") (EVar "appExpr"))) (EVar "dom")) (EVar "xt"))) (DoExpr (EApp (EApp (EApp (EVar "bindFrom") (EVar "calleeDyn")) (EVar "result")) (EVar "res"))) (DoExpr (EApp (EApp (EApp (EVar "recordCalleeBound") (EVar "env")) (EVar "appExpr")) (EVar "row"))) (DoExpr (EVar "row")))) (arm PWild () (EBlock (DoLet false false (PVar "unknown") (EApp (EApp (EVar "openRow") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EVar "ft")) (EApp (EApp (EApp (EVar "TFun") (EVar "xt")) (EVar "unknown")) (EVar "result")))) (DoExpr (EApp (EApp (EApp (EVar "recordCalleeBound") (EVar "env")) (EVar "appExpr")) (EVar "unknown"))) (DoExpr (EVar "unknown"))))))
(DTypeSig false "recordCalleeBound" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "recordCalleeBound" ((PVar "env") (PVar "appExpr") (PVar "row")) (EIf (EApp (EVar "not") (EApp (EVar "rowMayBoundCall") (EVar "row"))) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EVar "each") (ELam ((PVar "callee")) (EApp (EApp (EApp (EApp (EApp (EVar "recordCallFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcForcing")) (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcBody")) (EVar "callee")) (EVar "row")))) (EApp (EVar "appCalleeExpr") (EVar "appExpr"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "inBodyOf" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyFun (TyCon "TcEnv") (TyCon "TcEnv")))))
(DFunDef false "inBodyOf" ((PList) PWild (PVar "env")) (EVar "env"))
(DFunDef false "inBodyOf" (PWild (PVar "body") (PVar "env")) (EBlock (DoLet false false (PVar "dyn") (EFieldAccess (EVar "env") "teDyn")) (DoExpr (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EVar "dyn") ((fa "dcForcing" (EVar "False")) (fa "dcBody" (EApp (EVar "Some") (EVar "body")))))))))))
(DTypeSig false "inferAppNotFunction" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))))
(DFunDef false "inferAppNotFunction" ((PVar "mctx") (PVar "appExpr") (PVar "ft") (PVar "xt") (PVar "r")) (EBlock (DoLet false false (PVar "applied") (EApp (EVar "appSpineArgCount") (EVar "appExpr"))) (DoLet false false (PVar "takes") (EBinOp "-" (EVar "applied") (ELit (LInt 1)))) (DoLet false false (PVar "loc") (EApp (EApp (EVar "appSpanLoc") (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "appExpr"))) (DoExpr (EMatch (EApp (EApp (EVar "map") (EVar "calleeSpelling")) (EApp (EVar "appSpineName") (EVar "appExpr"))) (arm (PCon "Some" (PVar "name")) () (EIf (EBinOp ">=" (EVar "takes") (ELit (LInt 1))) (EApp (EApp (EApp (EVar "pushTypeError") (EApp (EApp (EVar "mctxAt") (EVar "loc")) (EVar "mctx"))) (EVar "TNotAFunction")) (EApp (EApp (EApp (EVar "overAppliedMsg") (EVar "name")) (EVar "takes")) (EVar "applied"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TNotAFunction")) (EVar "loc")) (EApp (EApp (EVar "notAFunctionMsgFor") (EApp (EVar "Some") (EVar "name"))) (EApp (EApp (EVar "ppTypeHere") (EVar "mctx")) (EVar "ft")))) (EBinOp "|>" (EApp (EVar "wordOperatorOf") (EVar "appExpr")) (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "notAFunctionHint") (EApp (EVar "Some") (EVar "name"))))))) (EVar "None")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TNotAFunction")) (EVar "loc")) (EApp (EVar "notAFunctionMsg") (EApp (EApp (EVar "ppTypeHere") (EVar "mctx")) (EVar "ft")))) (EBinOp "|>" (EApp (EVar "wordOperatorOf") (EVar "appExpr")) (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "notAFunctionHint") (EVar "None")))))) (EVar "None"))))) (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EVar "mctx")) (EVar "r")) (EVar "xt"))) (DoExpr (EVar "r"))))
(DTypeSig false "wordOperatorOf" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "wordOperatorOf" ((PVar "app")) (EMatch (EApp (EVar "stripLocE") (EVar "app")) (arm (PCon "EApp" (PVar "f") (PVar "x")) () (EMatch (EApp (EVar "stripLocE") (EVar "x")) (arm (PCon "EVar" (PVar "name")) () (EApp (EApp (EVar "orElseOpt") (EApp (EVar "wordOperatorHint") (EVar "name"))) (EApp (EVar "wordOperatorOf") (EVar "f")))) (arm PWild () (EApp (EVar "wordOperatorOf") (EVar "f"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "inferLam" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "Mono")))))
(DFunDef false "inferLam" ((PVar "env") (PVar "pats") (PVar "body")) (EApp (EApp (EApp (EApp (EVar "inferLamChecked") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprLoc") (EVar "body"))) (EVar "env"))) (EVar "None")) (EVar "pats")) (EVar "body")))
(DTypeSig false "inferLet" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Mono"))))))))
(DFunDef false "inferLet" ((PVar "env") (PVar "want") (PVar "isFun") (PVar "pat") (PVar "e1") (PVar "e2")) (EIf (EVar "isFun") (EMatch (EVar "pat") (arm (PCon "PVar" (PVar "x") (PVar "xloc") (PVar "bid")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferRecLet") (EVar "env")) (EVar "want")) (EVar "x")) (EApp (EVar "Some") (EVar "xloc"))) (EVar "bid")) (EVar "e1")) (EVar "e2"))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EVar "inferLetSimple") (EVar "env")) (EVar "want")) (EVar "pat")) (EVar "e1")) (EVar "e2")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "inferLetSimple") (EVar "env")) (EVar "want")) (EVar "pat")) (EVar "e1")) (EVar "e2")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "inferRecLet" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "BinderId") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Mono")))))))))
(DFunDef false "inferRecLet" ((PVar "outer") (PVar "want") (PVar "x") (PVar "xloc") (PVar "bid") (PVar "e1") (PVar "e2")) (EBlock (DoLet false false (PVar "env") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "e1"))) (EVar "outer"))) (DoExpr (EApp (EApp (EApp (EVar "checkRecBindNonFunction") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EVar "e1"))) (DoExpr (EApp (EApp (EVar "enterLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "oblN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls"))) (DoLet false false (PVar "callN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "obls"))) (DoLet false false (PVar "dictN0") (EApp (EApp (EVar "goalsMark") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (ELit LUnit))) (DoLet false false (PVar "lscope") (EApp (EApp (EVar "openLocalScopeIf") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x"))) (DoLet false false (PTuple (PVar "t1") (PVar "residuals")) (EApp (EApp (EApp (EVar "inferRecursiveValue") (EVar "env")) (EVar "x")) (EVar "e1"))) (DoExpr (EApp (EApp (EVar "closeLocalScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "lscope"))) (DoExpr (EApp (EApp (EVar "exitLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "sch") (EApp (EApp (EApp (EApp (EApp (EVar "genLocalBinding") (EFieldAccess (EVar "env") "teDyn")) (ERecordCreate "GoalMarks" ((fa "gmGoals" (EVar "dictN0")) (fa "gmObls" (EVar "oblN0")) (fa "gmCalls" (EVar "callN0"))))) (EApp (EApp (EVar "residualsOf") (ELit (LInt 0))) (EVar "residuals"))) (EVar "True")) (EVar "t1"))) (DoLet false false (PVar "context") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerLocalScheme") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EVar "sch")) (EVar "oblN0")) (EVar "callN0")) (EVar "dictN0"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordLocalBind") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EVar "xloc")) (EVar "bid")) (EVar "t1")) (EVar "context"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "registerLocalAbsIf") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EVar "lscope")) (EVar "sch")) (EApp (EApp (EApp (EVar "localAbsSlots") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "oblN0")) (EVar "callN0")))) (DoExpr (EApp (EApp (EApp (EVar "inferTails") (EApp (EApp (EVar "envAt") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "outer") "teDyn") "dcModule") "mcLoc")) (EApp (EApp (EApp (EVar "seedAlphaLets") (EApp (EApp (EApp (EVar "extendLocalVar") (EVar "env")) (EVar "x")) (EVar "sch"))) (EVar "x")) (EVar "e1")))) (EVar "want")) (EVar "e2")))))
(DTypeSig false "inferRecursiveValue" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyTuple (TyCon "Mono") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "AuthResidual"))))))))
(DFunDef false "inferRecursiveValue" ((PVar "env") (PVar "name") (PVar "expr")) (EBlock (DoExpr (EApp (EApp (EVar "beginEffectSummaryScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "arity") (EApp (EVar "sourceBindingArity") (EVar "expr"))) (DoLet false false (PVar "owned") (EApp (EApp (EApp (EVar "newBindingSummary") (EVar "arity")) (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule"))) (EApp (EVar "freshEffectSummary") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")))) (DoLet false false (PVar "envSelf") (EApp (EApp (EApp (EVar "extendLocalVar") (EVar "env")) (EVar "name")) (EApp (EVar "monoScheme") (EFieldAccess (EVar "owned") "bsRecursiveValue")))) (DoLet false false (PTuple (PVar "actual") (PVar "immediate")) (EApp (EApp (EApp (EVar "captureEffects") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "curEffect")) (EApp (EVar "joinCellOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph"))) (ELam (PWild) (EApp (EApp (EVar "infer") (EVar "envSelf")) (EVar "expr"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifySourceDomains") (EFieldAccess (EVar "env") "teDyn")) (EListLit)) (EVar "arity")) (EFieldAccess (EVar "owned") "bsValue")) (EVar "actual"))) (DoExpr (EApp (EApp (EApp (EVar "publishProducedResults") (EFieldAccess (EVar "env") "teDyn")) (EVar "owned")) (EListLit (ETuple (EApp (EVar "exprLoc") (EVar "expr")) (EVar "actual"))))) (DoExpr (EApp (EApp (EApp (EVar "recordEffectBody") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EVar "owned") "bsBody")) (EIf (EBinOp "==" (EVar "arity") (ELit (LInt 0))) (EVar "immediate") (EApp (EApp (EVar "bodyRowAt") (EVar "arity")) (EVar "actual"))))) (DoExpr (EApp (EApp (EVar "checkRecursiveValue") (EFieldAccess (EVar "env") "teDyn")) (EVar "owned"))) (DoLet false false (PVar "residuals") (EApp (EApp (EApp (EVar "finishValueEffectsKeeping") (EFieldAccess (EVar "env") "teDyn")) (EVar "NumBoundaryOwnedMember")) (EListLit (ETuple (EVar "True") (EFieldAccess (EVar "owned") "bsValue"))))) (DoExpr (EApp (EApp (EApp (EVar "performEffect") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "curEffect")) (EVar "immediate"))) (DoExpr (ETuple (EFieldAccess (EVar "owned") "bsValue") (EVar "residuals")))))
(DTypeSig false "sourceBindingArity" (TyFun (TyCon "Expr") (TyCon "Int")))
(DFunDef false "sourceBindingArity" ((PCon "ELoc" PWild (PVar "expr"))) (EApp (EVar "sourceBindingArity") (EVar "expr")))
(DFunDef false "sourceBindingArity" ((PCon "EDoOrigin" PWild (PVar "expr"))) (EApp (EVar "sourceBindingArity") (EVar "expr")))
(DFunDef false "sourceBindingArity" ((PCon "EAnnot" (PVar "expr") PWild)) (EApp (EVar "sourceBindingArity") (EVar "expr")))
(DFunDef false "sourceBindingArity" ((PCon "EHeadAnnot" (PVar "expr") PWild)) (EApp (EVar "sourceBindingArity") (EVar "expr")))
(DFunDef false "sourceBindingArity" ((PCon "ELetGroup" PWild (PVar "expr"))) (EApp (EVar "sourceBindingArity") (EVar "expr")))
(DFunDef false "sourceBindingArity" ((PCon "ELam" (PVar "pats") PWild)) (EApp (EVar "listLen") (EVar "pats")))
(DFunDef false "sourceBindingArity" (PWild) (ELit (LInt 0)))
(DTypeSig false "registerLocalScheme" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "VecObl")))))))))
(DFunDef false "registerLocalScheme" ((PVar "mctx") (PVar "x") (PVar "sch") (PVar "oblN0") (PVar "callN0") (PVar "_dictN0")) (EBlock (DoExpr (EApp (EApp (EVar "declareQuantified") (EVar "mctx")) (EVar "sch"))) (DoLet false false (PVar "addedObls") (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "oblN0"))) (DoLet false false (PVar "callOblsDelta") (EApp (EApp (EVar "liveCallObls") (EVar "mctx")) (EVar "callN0"))) (DoLet false false (PVar "context") (EApp (EApp (EApp (EApp (EVar "registerLocalContext") (EVar "mctx")) (EVar "x")) (EVar "sch")) (EApp (EApp (EApp (EVar "inferredContext") (EVar "mctx")) (EVar "callOblsDelta")) (EVar "addedObls")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "refuseOpenedContext") (EVar "mctx")) (EVar "callOblsDelta")) (EVar "addedObls")) (EVar "context"))) (DoExpr (EVar "context"))))
(DTypeSig false "registerLocalContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "VecObl"))) (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "registerLocalContext" ((PVar "mctx") (PVar "x") (PVar "sch") (PVar "contextOver")) (EBlock (DoExpr (EApp (EApp (EVar "deferQuantified") (EVar "mctx")) (EVar "sch"))) (DoLet false false (PVar "context") (EApp (EVar "contextOver") (EApp (EVar "schemeIds") (EVar "sch")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordSchemeContext") (EVar "mctx")) (EVar "omEmpty")) (EVar "x")) (EVar "context"))) (DoExpr (EVar "context"))))
(DTypeSig false "declareQuantified" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Scheme") (TyCon "Unit"))))
(DFunDef false "declareQuantified" ((PVar "mctx") (PVar "sch")) (EApp (EApp (EVar "declareRigidVars") (EVar "mctx")) (EApp (EApp (EVar "map") (EVar "intToString")) (EApp (EVar "schemeIds") (EVar "sch")))))
(DTypeSig false "inferLetSimple" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Mono")))))))
(DFunDef false "inferLetSimple" ((PVar "outer") (PVar "want") (PVar "pat") (PVar "e1") (PVar "e2")) (EBlock (DoLet false false (PVar "env") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "e1"))) (EVar "outer"))) (DoExpr (EApp (EApp (EVar "enterLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "beginEffectSummaryScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "oblN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls"))) (DoLet false false (PVar "callN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "obls"))) (DoLet false false (PVar "dictN0") (EApp (EApp (EVar "goalsMark") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (ELit LUnit))) (DoLet false false (PVar "lscope") (EMatch (EVar "pat") (arm (PCon "PVar" (PVar "x") PWild PWild) () (EApp (EApp (EVar "openLocalScopeIf") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x"))) (arm PWild () (EVar "None")))) (DoLet false false (PTuple (PVar "t1") (PVar "evaluated")) (EApp (EApp (EVar "inferEvaluated") (EVar "env")) (EVar "e1"))) (DoExpr (EApp (EApp (EVar "closeLocalScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "lscope"))) (DoLet false false (PVar "residuals") (EApp (EApp (EApp (EVar "finishValueEffectsKeeping") (EFieldAccess (EVar "env") "teDyn")) (EVar "NumBoundaryOwnedMember")) (EListLit (ETuple (EBinOp "&&" (EApp (EVar "patIsVar") (EVar "pat")) (EApp (EApp (EVar "isNonexpansive") (EVar "env")) (EVar "e1"))) (EVar "t1"))))) (DoExpr (EApp (EApp (EVar "exitLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferLetBody") (EVar "env")) (EVar "want")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "outer") "teDyn") "dcModule") "mcLoc")) (EVar "pat")) (EVar "t1")) (EVar "evaluated")) (EVar "residuals")) (EVar "e1")) (EVar "e2")) (EVar "oblN0")) (EVar "callN0")) (EVar "dictN0")) (EVar "lscope")))))
(DTypeSig false "patIsVar" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "patIsVar" ((PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "patIsVar" (PWild) (EVar "False"))
(DTypeSig false "inferLetBody" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Pat") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "AuthResidual"))) (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "ScopeId")) (TyCon "Mono")))))))))))))))
(DFunDef false "inferLetBody" ((PVar "env") (PVar "want") (PVar "bodyLoc") (PCon "PVar" (PVar "x") (PVar "xloc") (PVar "bid")) (PVar "t1") (PVar "evaluated") (PVar "residuals") (PVar "e1") (PVar "e2") (PVar "oblN0") (PVar "callN0") (PVar "dictN0") (PVar "lscope")) (EBlock (DoLet false false (PVar "marks") (ERecordCreate "GoalMarks" ((fa "gmGoals" (EVar "dictN0")) (fa "gmObls" (EVar "oblN0")) (fa "gmCalls" (EVar "callN0"))))) (DoLet false false (PVar "sch") (EApp (EApp (EApp (EApp (EApp (EVar "genLocalBinding") (EFieldAccess (EVar "env") "teDyn")) (EVar "marks")) (EApp (EApp (EVar "residualsOf") (ELit (LInt 0))) (EVar "residuals"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "localIsValue") (EVar "env")) (EVar "marks")) (EVar "x")) (EVar "bid")) (EVar "t1")) (EVar "evaluated")) (EListLit (EVar "e1")))) (EVar "t1"))) (DoLet false false (PVar "context") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerLocalScheme") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EVar "sch")) (EVar "oblN0")) (EVar "callN0")) (EVar "dictN0"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordLocalBind") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EApp (EVar "Some") (EVar "xloc"))) (EVar "bid")) (EVar "t1")) (EVar "context"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "registerLocalAbsIf") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EVar "lscope")) (EVar "sch")) (EApp (EApp (EApp (EVar "localAbsSlots") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "oblN0")) (EVar "callN0")))) (DoExpr (EApp (EApp (EApp (EVar "inferTails") (EApp (EApp (EVar "envAt") (EVar "bodyLoc")) (EApp (EApp (EApp (EApp (EVar "extendLocalLet") (EVar "env")) (EVar "x")) (EVar "sch")) (EVar "e1")))) (EVar "want")) (EVar "e2")))))
(DFunDef false "inferLetBody" ((PVar "env") (PVar "want") (PVar "bodyLoc") (PVar "pat") (PVar "t1") PWild PWild PWild (PVar "e2") PWild PWild PWild PWild) (EBlock (DoLet false false (PVar "lits") (EApp (EApp (EVar "takePatLits") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPat") (EVar "env")) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "bindPat") (EVar "env")) (EVar "pat")) (EApp (EVar "fst") (EVar "pr"))) (EVar "t1"))) (DoExpr (EApp (EApp (EApp (EVar "settlePatLits") (EFieldAccess (EVar "env") "teDyn")) (EApp (EVar "patLoc") (EVar "pat"))) (EVar "lits"))) (DoExpr (EApp (EApp (EApp (EVar "checkBinderPat") (EVar "env")) (EApp (EVar "fst") (EVar "pr"))) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EVar "inferTails") (EApp (EApp (EVar "envAt") (EVar "bodyLoc")) (EApp (EApp (EApp (EVar "extendPatVars") (EVar "env")) (EListLit (EVar "pat"))) (EApp (EVar "snd") (EVar "pr"))))) (EVar "want")) (EVar "e2")))))
(DTypeSig false "inferIf" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Mono")))))))
(DFunDef false "inferIf" ((PVar "env") (PVar "want") (PVar "c") (PVar "t") (PVar "e")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EApp (EApp (EVar "dynAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "c"))) (EFieldAccess (EVar "env") "teDyn"))) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "c"))) (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))) (DoLet false false (PVar "tt") (EApp (EApp (EApp (EVar "inferTails") (EVar "env")) (EVar "want")) (EVar "t"))) (DoLet false false (PVar "ee") (EApp (EApp (EApp (EVar "inferTails") (EVar "env")) (EVar "want")) (EVar "e"))) (DoLet false false (PVar "context") (EIf (EApp (EVar "isOmittedElse") (EVar "e")) (EVar "JoinElselessIf") (EVar "JoinIf"))) (DoLet false false (PVar "joined") (EApp (EApp (EApp (EVar "joinValueTypes") (EFieldAccess (EVar "env") "teDyn")) (EVar "context")) (EListLit (ETuple (EApp (EVar "exprLoc") (EVar "t")) (EVar "tt")) (ETuple (EApp (EVar "exprLoc") (EVar "e")) (EVar "ee"))))) (DoExpr (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EListLit (ETuple (EVar "t") (EVar "tt")) (ETuple (EVar "e") (EVar "ee")))) (EVar "joined"))) (DoExpr (EVar "joined"))))
(DTypeSig false "isOmittedElse" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isOmittedElse" ((PCon "ELit" (PCon "LUnit"))) (EVar "True"))
(DFunDef false "isOmittedElse" (PWild) (EVar "False"))
(DTypeSig false "publishProducedResults" (TyFun (TyCon "DynCtx") (TyFun (TyCon "BindingSummary") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono"))) (TyCon "Unit")))))
(DFunDef false "publishProducedResults" ((PVar "dyn") (PVar "owned") (PVar "values")) (EBlock (DoLet false false (PVar "results") (EApp (EApp (EVar "map") (EApp (EVar "clauseResult") (EFieldAccess (EVar "owned") "bsArity"))) (EVar "values"))) (DoLet false false (PVar "produced") (EApp (EApp (EVar "optionOrFresh") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EApp (EVar "joinProducedEnvelope") (EApp (EApp (EApp (EVar "valueJoinOps") (EVar "dyn")) (EVar "JoinClause")) (ELam (PWild) (EApp (EVar "collectProducedSummary") (EFieldAccess (EVar "dyn") "dcModule"))))) (EVar "results")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "loc") (PVar "lower"))) (EApp (EApp (EApp (EApp (EVar "recordFileValueFlow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "loc")) (EVar "produced")) (EVar "lower")))) (EVar "results"))) (DoExpr (EMatch (EApp (EApp (EVar "resultAfterArrows") (EFieldAccess (EVar "owned") "bsArity")) (EFieldAccess (EVar "owned") "bsValue")) (arm (PCon "Some" (PVar "expected")) () (EApp (EApp (EApp (EVar "bindFrom") (EVar "dyn")) (EVar "expected")) (EVar "produced"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "binding source arity differs from its allocated shape"))))))))
(DTypeSig false "clauseResult" (TyFun (TyCon "Int") (TyFun (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono")) (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono")))))
(DFunDef false "clauseResult" ((PVar "arity") (PTuple (PVar "loc") (PVar "value"))) (EMatch (EApp (EApp (EVar "resultAfterArrows") (EVar "arity")) (EVar "value")) (arm (PCon "Some" (PVar "result")) () (ETuple (EVar "loc") (EVar "result"))) (arm (PCon "None") () (ETuple (EVar "loc") (EVar "value")))))
(DTypeSig false "inferProduced" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono"))))))
(DFunDef false "inferProduced" ((PVar "_env") (PList)) (EListLit))
(DFunDef false "inferProduced" ((PVar "env") (PCons (PVar "e") (PVar "es"))) (EBlock (DoLet false false (PVar "value") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))) (DoExpr (EBinOp "::" (ETuple (EApp (EVar "exprLoc") (EVar "e")) (EVar "value")) (EApp (EApp (EVar "inferProduced") (EVar "env")) (EVar "es"))))))
(DTypeSig false "inferEach" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "inferEach" ((PVar "_env") (PList)) (EListLit))
(DFunDef false "inferEach" ((PVar "env") (PCons (PVar "e") (PVar "es"))) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))) (DoExpr (EBinOp "::" (EVar "t") (EApp (EApp (EVar "inferEach") (EVar "env")) (EVar "es"))))))
(DTypeSig false "inferTuple" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Mono"))))
(DFunDef false "inferTuple" ((PVar "env") (PVar "es")) (EBlock (DoLet false false (PVar "members") (EApp (EApp (EVar "zipL") (EVar "es")) (EApp (EApp (EVar "inferEach") (EVar "env")) (EVar "es")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "member")) (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EListLit (EVar "member"))) (EApp (EVar "snd") (EVar "member"))))) (EVar "members"))) (DoExpr (EApp (EVar "tupleMono") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "members"))))))
(DTypeSig false "inferListLit" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Mono"))))
(DFunDef false "inferListLit" ((PVar "env") (PVar "es")) (EBlock (DoLet false false (PVar "produced") (EApp (EApp (EVar "inferProduced") (EVar "env")) (EVar "es"))) (DoLet false false (PVar "elem") (EApp (EApp (EApp (EVar "joinValueTypes") (EFieldAccess (EVar "env") "teDyn")) (EVar "JoinList")) (EVar "produced"))) (DoExpr (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EApp (EApp (EVar "zipL") (EVar "es")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "produced")))) (EVar "elem"))) (DoExpr (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "List")))) (EVar "elem")))))
(DTypeSig false "storedAt" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Expr") (TyCon "Mono"))) (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "storedAt" ((PVar "env") (PVar "members") (PVar "elem")) (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "e") (PVar "ty"))) (EApp (EApp (EApp (EApp (EVar "recordValueFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "e")) (EVar "elem")) (EVar "ty")))) (EVar "members")))
(DTypeSig false "inferAnnot" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Ty") (TyCon "Mono")))))
(DFunDef false "inferAnnot" ((PVar "env") (PVar "e") (PVar "ty")) (EIf (EApp (EVar "isEmptyL") (EApp (EVar "tyVarNames") (EVar "ty"))) (EBlock (DoExpr (EApp (EApp (EVar "checkAnnotationRow") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "ty"))) (DoLet false false (PTuple (PVar "annot") PWild PWild) (EApp (EApp (EVar "astTypeFreshTbl") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "ty"))) (DoExpr (EApp (EApp (EApp (EVar "inferAscribed") (EVar "env")) (EVar "e")) (EVar "annot"))) (DoExpr (EVar "annot"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "inferAnnotOverVars") (EVar "env")) (EVar "e")) (EVar "ty")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "inferAscribed" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "inferAscribed" ((PVar "env") (PVar "e") (PVar "annot")) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EApp (EVar "inferExpected") (EVar "env")) (EVar "e")) (EVar "annot"))) (DoLet false false (PVar "apart") (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcDo" (EVar "None")))))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "argumentIntoOrd") (EVar "True")) (EVar "apart")) (EApp (EVar "Some") (EVar "e"))) (EVar "annot")) (EVar "t")))))
(DTypeSig false "inferAnnotOverVars" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Ty") (TyCon "Mono")))))
(DFunDef false "inferAnnotOverVars" ((PVar "env") (PVar "e") (PVar "ty")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "oblN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls"))) (DoLet false false (PVar "callN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls"))) (DoLet false false (PVar "lits0") (EApp (EVar "listLen") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "patLitDeferred") "value"))) (DoExpr (EApp (EApp (EVar "enterLevel") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "checkAnnotationRow") (EVar "mctx")) (EVar "ty"))) (DoLet false false (PTuple (PVar "annot") (PVar "written") (PVar "sigVars")) (EApp (EApp (EVar "astTypeFreshTbl") (EVar "mctx")) (EVar "ty"))) (DoLet false false (PVar "given") (EApp (EApp (EApp (EApp (EVar "writtenPredicates") (EVar "mctx")) (EVar "ty")) (EVar "written")) (EVar "sigVars"))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EVar "openAnnotationScope") (EVar "mctx")) (EVar "annot")) (EVar "given"))) (DoExpr (EApp (EApp (EApp (EVar "inferAscribed") (EVar "env")) (EVar "e")) (EVar "annot"))) (DoExpr (EApp (EApp (EVar "settlePendingJoins") (EFieldAccess (EVar "env") "teDyn")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value"))) (DoExpr (EApp (EApp (EVar "settleFieldReads") (EVar "mctx")) (EVar "False"))) (DoLet false false (PVar "own") (EApp (EApp (EVar "filterList") (EBinOp ">>" (EVar "snd") (EApp (EVar "standsAtLevel") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")))) (EVar "written"))) (DoExpr (EApp (EApp (EApp (EVar "settlePatLitsSince") (EFieldAccess (EVar "env") "teDyn")) (EVar "lits0")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "own")))) (DoExpr (EApp (EApp (EApp (EVar "checkAnnotTooGeneral") (EVar "mctx")) (EVar "ty")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "written")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "checkAnnotatedGoals") (EVar "env")) (ETuple (EVar "ty") (EVar "own") (EVar "given"))) (EVar "scope")) (EVar "oblN0")) (EVar "callN0"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "given")) (EApp (EApp (EVar "closeScope") (EVar "mctx")) (ELit LUnit)) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "exitLevel") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "annot"))) (DoExpr (EVar "annot"))))
(DTypeSig false "openAnnotationScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyCon "ScopeId")))))
(DFunDef false "openAnnotationScope" ((PVar "mctx") PWild (PList)) (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit)))
(DFunDef false "openAnnotationScope" ((PVar "mctx") (PVar "annot") (PVar "given")) (EBlock (DoLet false false (PVar "parent") (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "store") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EApp (EApp (EVar "Scopes.freshScope") (EVar "store")) (EApp (EVar "Some") (EVar "parent"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EFieldAccess (EApp (EApp (EVar "Scopes.scopeFrame") (EVar "store")) (EVar "parent")) "sfModuleId")) (EVar "AnnotationOwner"))) (DoLet false false PWild (EApp (EApp (EVar "declareContract") (EVar "mctx")) (ERecordCreate "DeclaredContract" ((fa "dclBy" (EVar "ByAnnotation")) (fa "dclScope" (EVar "scope")) (fa "dclHeads" (EListLit)) (fa "dclType" (EVar "annot")) (fa "dclForce" (EVar "pureRow")) (fa "dclContext" (EVar "given")))))) (DoExpr (EApp (EApp (EVar "openScope") (EVar "mctx")) (EVar "scope"))) (DoExpr (EVar "scope"))))
(DTypeSig false "checkAnnotatedGoals" (TyFun (TyCon "TcEnv") (TyFun (TyTuple (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (TyFun (TyCon "ScopeId") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))))
(DFunDef false "checkAnnotatedGoals" ((PVar "env") (PTuple (PVar "ty") (PVar "own") (PVar "given")) (PVar "scope") (PVar "oblN0") (PVar "callN0")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "annotation") (EListLit (ETuple (ELit (LString "")) (EVar "ty") (EVar "own")))) (DoLet false false (PVar "declared") (EApp (EVar "sccProtectedSignatureIds") (EVar "annotation"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "declared")) (ELit (LInt 0))) (ELit LUnit) (EBlock (DoLet false false (PVar "goals") (EBinOp "++" (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "oblN0")) (EApp (EApp (EVar "callUOblsWindow") (EVar "mctx")) (EVar "callN0")))) (DoLet false false (PVar "givens") (EApp (EApp (EVar "withKnownSupers") (EVar "mctx")) (EVar "given"))) (DoExpr (EApp (EApp (EApp (EVar "improveAnnotatedGoals") (EFieldAccess (EVar "env") "teDyn")) (EVar "declared")) (EVar "goals"))) (DoLet false true (PVar "mentionsOwn") (ELam ((PVar "args")) (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "id"))) (EVar "declared")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))) (DoExpr (EApp (EApp (EApp (EVar "equateGoalIndices") (EFieldAccess (EVar "env") "teDyn")) (EVar "declared")) (EApp (EApp (EVar "filterList") (EBinOp ">>" (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "mentionsOwn"))) (EVar "goals")))) (DoExpr (EApp (EApp (EApp (EVar "checkWrittenContext") (EVar "mctx")) (ERecordCreate "WrittenContext" ((fa "wcBinder" (EApp (EVar "DeclaredByAnnotation") (EVar "scope"))) (fa "wcVarMaps" (EVar "annotation")) (fa "wcVars" (EVar "declared")) (fa "wcRigid" (EVar "declared")) (fa "wcGivens" (EVar "givens")) (fa "wcReported" (EApp (EVar "gateRefutesSigned") (EVar "mctx")))))) (EVar "goals"))))))))
(DTypeSig false "writtenPredicates" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "SigVars") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))))
(DFunDef false "writtenPredicates" ((PVar "mctx") (PVar "ty") (PVar "tvs") (PVar "sigVars")) (EApp (EApp (EVar "declaredPredicateSlots") (EApp (EApp (EVar "constraintVarIfaceMonos") (EApp (EVar "sigConstraints") (EVar "ty"))) (EVar "tvs"))) (EApp (EApp (EApp (EApp (EVar "constraintVarArgMonos") (EVar "mctx")) (EApp (EVar "sigConstraintArgTys") (EVar "ty"))) (EVar "sigVars")) (EVar "tvs"))))
(DTypeSig false "standsAtLevel" (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "standsAtLevel" ((PVar "level") (PVar "t")) (EApp (EApp (EVar "allList") (EBinOp ">>" (EVar "snd") (ELam ((PVar "$sec$s")) (EBinOp ">=" (EVar "$sec$s") (EVar "level"))))) (EApp (EVar "monoUnboundVarLevels") (EVar "t"))))
(DTypeSig false "checkAnnotationRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Unit"))))
(DFunDef false "checkAnnotationRow" ((PVar "mctx") (PVar "ty")) (EMatch (EApp (EApp (EVar "signatureSpine") (EVar "mctx")) (EVar "ty")) (arm (POr (PCon "TyEffect" PWild PWild PWild) (PCon "TyConstrained" PWild (PCon "TyEffect" PWild PWild PWild))) () (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EApp (EVar "annotationRowMsg") (EVar "ty")))) (arm PWild () (ELit LUnit))))
(DTypeSig false "inferHeadAnnot" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Ty") (TyCon "Mono")))))
(DFunDef false "inferHeadAnnot" ((PVar "env") (PVar "e") (PVar "ty")) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))) (DoLet false false (PVar "annot") (EApp (EApp (EVar "headAnnotTy") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "ty"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EVar "t")) (EVar "annot"))) (DoExpr (EVar "t"))))
(DTypeSig false "inferPinnedAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferPinnedAt" ((PVar "env") (PVar "e") (PVar "ty") (PVar "expected")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "annot") (EApp (EApp (EVar "headAnnotTy") (EVar "mctx")) (EVar "ty"))) (DoExpr (EMatch (EApp (EVar "appSpineExpr") (EVar "e")) (arm (PTuple (PVar "hd") (PList (PVar "x"))) ((GBool (EApp (EApp (EApp (EVar "builtAt") (EVar "env")) (EVar "annot")) (EVar "expected")))) (EBlock (DoLet false false (PVar "oblN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls"))) (DoLet false false (PVar "callN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls"))) (DoLet false false (PVar "ft") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "hd"))) (DoExpr (EMatch (EApp (EApp (EVar "resultAfterArrows") (ELit (LInt 1))) (EVar "ft")) (arm (PCon "Some" (PVar "res")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EVar "res")) (EVar "annot"))) (DoExpr (EApp (EApp (EApp (EVar "determineKeeping") (EVar "mctx")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "intToString")) (EApp (EVar "monoUnboundIds") (EVar "annot")))) (EVar "omEmpty"))) (EBinOp "++" (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "oblN0")) (EApp (EApp (EVar "callUOblsWindow") (EVar "mctx")) (EVar "callN0"))))))) (arm (PCon "None") () (ELit LUnit)))) (DoLet false false (PVar "dom") (EApp (EApp (EVar "funDomain") (EVar "mctx")) (EApp (EVar "normalize") (EVar "ft")))) (DoLet false false (PVar "t") (EApp (EApp (EApp (EApp (EApp (EVar "inferCall") (EVar "env")) (EVar "hd")) (EVar "x")) (EVar "ft")) (EApp (EApp (EApp (EApp (EVar "inferArgumentAt") (EVar "env")) (EApp (EApp (EVar "calleeName") (EVar "env")) (EVar "hd"))) (EVar "x")) (EVar "dom")))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EVar "t")) (EVar "annot"))) (DoExpr (EVar "t")))) (arm PWild () (EApp (EApp (EApp (EVar "inferHeadAnnot") (EVar "env")) (EVar "e")) (EVar "ty")))))))
(DTypeSig false "inferMatch" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Mono"))))))
(DFunDef false "inferMatch" ((PVar "env") (PVar "want") (PVar "scrut") (PVar "arms")) (EBlock (DoLet false false (PVar "scrutTy") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "scrut"))) (DoLet false false (PVar "values") (EApp (EApp (EApp (EApp (EApp (EVar "inferArms") (EVar "env")) (EVar "want")) (EVar "scrut")) (EVar "scrutTy")) (EVar "arms"))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "joinValueTypes") (EFieldAccess (EVar "env") "teDyn")) (EVar "JoinMatch")) (EVar "values"))) (DoExpr (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EApp (EApp (EVar "zipL") (EApp (EApp (EVar "map") (ELam ((PCon "Arm" PWild PWild (PVar "body"))) (EVar "body"))) (EVar "arms"))) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "values")))) (EVar "result"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "scheduleMatchChecks") (EVar "env")) (EVar "scrutTy")) (EVar "arms")) (EApp (EApp (EVar "matchWarningLoc") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcLoc")) (EVar "arms")))) (DoExpr (EVar "result"))))
(DTypeSig false "scheduleMatchChecks" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit"))))))
(DFunDef false "scheduleMatchChecks" ((PVar "env") (PVar "scrutTy") (PVar "arms") (PVar "loc")) (EMatch (EApp (EVar "normalize") (EVar "scrutTy")) (arm (PCon "TVar" PWild) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "matchChecksDeferred")) (EBinOp "::" (ETuple (EVar "scrutTy") (EVar "arms") (EVar "loc")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "matchChecksDeferred") "value")))) (arm PWild () (EApp (EApp (EApp (EVar "checkMatchChecks") (EApp (EApp (EVar "mctxAt") (EVar "loc")) (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule"))) (EVar "scrutTy")) (EVar "arms")))))
(DTypeSig false "checkBinderPats" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Unit")))))
(DFunDef false "checkBinderPats" ((PVar "env") (PList (PVar "t")) (PList (PVar "p"))) (EApp (EApp (EApp (EVar "checkBinderPat") (EVar "env")) (EVar "t")) (EVar "p")))
(DFunDef false "checkBinderPats" ((PVar "env") (PVar "ts") (PVar "ps")) (EIf (EApp (EApp (EVar "allList") (EVar "patIsVar")) (EVar "ps")) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "checkBinderPat") (EVar "env")) (EApp (EVar "tupleMono") (EVar "ts"))) (EApp (EVar "PTuple") (EVar "ps"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "binderMarker" (TyCon "String"))
(DFunDef false "binderMarker" () (ELit (LString "<binder>")))
(DTypeSig false "isBinderArms" (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Bool")))
(DFunDef false "isBinderArms" ((PList (PCon "Arm" PWild (PList) (PCon "EVar" (PVar "n"))))) (EBinOp "==" (EVar "n") (EVar "binderMarker")))
(DFunDef false "isBinderArms" (PWild) (EVar "False"))
(DTypeSig false "checkBinderPat" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Mono") (TyFun (TyCon "Pat") (TyCon "Unit")))))
(DFunDef false "checkBinderPat" ((PVar "env") (PVar "ty") (PVar "pat")) (EIf (EApp (EVar "patIsVar") (EVar "pat")) (ELit LUnit) (EApp (EApp (EApp (EApp (EVar "scheduleMatchChecks") (EVar "env")) (EVar "ty")) (EListLit (EApp (EApp (EApp (EVar "Arm") (EVar "pat")) (EListLit)) (EApp (EVar "EVar") (EVar "binderMarker"))))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcLoc"))))
(DTypeSig false "binderPlace" (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "binderPlace" ((PCons (PCon "Arm" (PCon "PTuple" (PVar "ps")) PWild PWild) PWild)) (EBlock (DoLet false true (PVar "tests") (ELam ((PVar "p")) (EApp (EVar "not") (EBinOp "||" (EApp (EVar "patIsVar") (EVar "p")) (EApp (EVar "isWildPat") (EApp (EVar "stripLocP") (EVar "p"))))))) (DoExpr (EApp (EApp (EVar "findMap") (EVar "patLoc")) (EApp (EApp (EVar "filterList") (EVar "tests")) (EVar "ps"))))))
(DFunDef false "binderPlace" ((PCons (PCon "Arm" (PVar "pat") PWild PWild) PWild)) (EApp (EVar "patLoc") (EVar "pat")))
(DFunDef false "binderPlace" ((PList)) (EVar "None"))
(DTypeSig false "matchWarningLoc" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "matchWarningLoc" ((PCon "Some" (PCon "Loc" (PVar "f") (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (PVar "arms")) (EMatch (EApp (EVar "last") (EVar "arms")) (arm (PCon "Some" (PCon "Arm" PWild PWild (PVar "body"))) () (EMatch (EApp (EVar "exprSpanLoc") (EVar "body")) (arm (PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "bel") (PVar "bec"))) ((GBool (EBinOp "<" (EVar "bel") (EVar "el")))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "bel")) (EVar "bec")))) (arm PWild () (EMatch (EApp (EVar "exprLoc") (EVar "body")) (arm (PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "bel") (PVar "bec"))) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "bel") (EVar "el")) (EBinOp "<" (EVar "bec") (EVar "ec"))))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "bel")) (EVar "bec")))) (arm PWild () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")))))))) (arm (PCon "None") () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec"))))))
(DFunDef false "matchWarningLoc" ((PCon "None") PWild) (EVar "None"))
(DTypeSig false "checkMatchChecks" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Unit")))))
(DFunDef false "checkMatchChecks" ((PVar "mctx") (PVar "scrutTy") (PVar "arms")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "checkMatchExhaustive") (EVar "mctx")) (EVar "scrutTy")) (EVar "arms"))) (DoExpr (EApp (EApp (EApp (EVar "checkMatchRedundant") (EVar "mctx")) (EVar "scrutTy")) (EVar "arms")))))
(DTypeSig true "checkDeferredMatches" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Arm")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyCon "Unit"))))
(DFunDef false "checkDeferredMatches" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "checkDeferredMatches" ((PVar "mctx") (PCons (PTuple (PVar "scrutTy") (PVar "arms") (PVar "loc")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "checkMatchChecks") (EApp (EApp (EVar "mctxAt") (EVar "loc")) (EVar "mctx"))) (EVar "scrutTy")) (EVar "arms"))) (DoExpr (EApp (EApp (EVar "checkDeferredMatches") (EVar "mctx")) (EVar "rest")))))
(DTypeSig false "checkMatchExhaustive" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Unit")))))
(DFunDef false "checkMatchExhaustive" ((PVar "mctx") (PVar "scrutTy") (PVar "arms")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "nonGuardedRows") (EVar "mctx")) (EVar "arms"))) (DoLet false false (PVar "oracle") (EApp (EApp (EVar "armsOracle") (EVar "mctx")) (EVar "arms"))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EVar "useful") (EVar "oracle")) (EApp (EVar "matchCol0Type") (EVar "scrutTy"))) (EVar "rows")) (EListLit (EVar "PWild"))) (EBlock (DoLet false false (PVar "binder") (EApp (EVar "isBinderArms") (EVar "arms"))) (DoLet false false (PTuple (PVar "msg") (PVar "help")) (EApp (EApp (EApp (EApp (EApp (EVar "nonExhaustiveMsg") (EVar "mctx")) (EVar "oracle")) (EVar "scrutTy")) (EVar "rows")) (EVar "binder"))) (DoLet false false (PVar "key") (EIf (EVar "binder") (EApp (EVar "locKey") (EFieldAccess (EVar "mctx") "mcLoc")) (ELit (LString "")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "/=" (EVar "key") (ELit (LString ""))) (EApp (EApp (EVar "omHasKey") (EVar "key")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bindersWarned") "value"))) (ELit LUnit) (EBlock (DoExpr (EIf (EBinOp "/=" (EVar "key") (ELit (LString ""))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bindersWarned")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bindersWarned") "value"))) (ELit LUnit))) (DoLet false false (PVar "at") (EIf (EVar "binder") (EApp (EVar "binderPlace") (EVar "arms")) (EVar "None"))) (DoLet false false (PVar "warning") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "WNonexhaustive")) (ELit (LInt 2))) (EApp (EApp (EVar "orElseLoc") (EVar "at")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EVar "msg")) (EVar "help")) (EVar "None")) (EVar "TcAlone"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchWarnings")) (EBinOp "::" (EApp (EVar "writtenDiag") (EVar "warning")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchWarnings") "value")))))))) (ELit LUnit)))))
(DTypeSig false "checkMatchRedundant" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Unit")))))
(DFunDef false "checkMatchRedundant" ((PVar "mctx") (PVar "scrutTy") (PVar "arms")) (EBlock (DoLet false false (PVar "oracle") (EApp (EApp (EVar "armsOracle") (EVar "mctx")) (EVar "arms"))) (DoLet false false (PVar "col0") (EApp (EVar "matchCol0Type") (EVar "scrutTy"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkRedundantGo") (EVar "mctx")) (EVar "oracle")) (EVar "col0")) (EApp (EApp (EVar "map") (ELam ((PVar "t")) (EApp (EApp (EVar "map") (EVar "listLen")) (EApp (EApp (EVar "oGetCtors") (EVar "oracle")) (EVar "t"))))) (EVar "col0"))) (EListLit)) (EVar "noHeadRows")) (EVar "arms")))))
(DTypeSig false "armsOracle" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Oracle"))))
(DFunDef false "armsOracle" ((PVar "mctx") (PVar "arms")) (EApp (EApp (EVar "oracleForPats") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchOracle") "value")) (EApp (EApp (EVar "map") (ELam ((PCon "Arm" (PVar "pat") PWild PWild)) (EVar "pat"))) (EVar "arms"))))
(DTypeSig false "checkRedundantGo" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyCon "HeadRows") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Unit")))))))))
(DFunDef false "checkRedundantGo" ((PVar "mctx") (PVar "oracle") (PVar "col0") (PVar "width") (PVar "p0") (PVar "h0") (PVar "l0")) (ELetGroup ((lgb "go" (clause (PWild PWild (PList)) (ELit LUnit)) (clause ((PVar "prec") (PVar "heads") (PCons (PCon "Arm" (PVar "pat") (PVar "gs") (PVar "body")) (PVar "rest"))) (EBlock (DoLet false false (PVar "dp") (EApp (EApp (EVar "desugarPat") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchOracle") "value")) (EVar "pat"))) (DoLet false false (PVar "here") (EApp (EApp (EVar "orElseLoc") (EApp (EVar "patLoc") (EVar "pat"))) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "exprLoc") (EVar "body"))) (EFieldAccess (EVar "mctx") "mcLoc")))) (DoLet false true (PVar "warn") (ELam ((PVar "loc")) (EApp (EApp (EVar "pushMatchWarning") (EVar "mctx")) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EVar "here"))))) (DoLet false false (PVar "dead") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "armUnreachable") (EVar "oracle")) (EVar "col0")) (EVar "width")) (EVar "prec")) (EVar "heads")) (EVar "dp"))) (DoExpr (EIf (EVar "dead") (EApp (EApp (EApp (EVar "warn") (EVar "None")) (EVar "WUnreachableArm")) (EVar "unreachableArmWarning")) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "patHasRange") (EVar "pat"))) (EBinOp "||" (EFieldAccess (EVar "heads") "hrUnkeyed") (EApp (EVar "not") (EApp (EApp (EVar "eachNewHead") (EFieldAccess (EVar "heads") "hrKeys")) (EVar "dp"))))) (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "alt") (PVar "loc"))) (EApp (EApp (EApp (EVar "warn") (EVar "loc")) (EVar "WUnreachableAlt")) (EApp (EVar "unreachableAltWarning") (EVar "alt"))))) (EApp (EApp (EApp (EApp (EApp (EVar "unreachableAlts") (EVar "oracle")) (EVar "col0")) (EVar "prec")) (EApp (EVar "armIsUnguarded") (EVar "gs"))) (EVar "pat"))) (ELit LUnit)))) (DoLet false false (PVar "contributes") (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "dead")) (EApp (EVar "armIsUnguarded") (EVar "gs"))) (EApp (EVar "not") (EApp (EVar "patHasRange") (EVar "pat"))))) (DoLet false false (PVar "prec2") (EIf (EVar "contributes") (EBinOp "::" (EListLit (EVar "dp")) (EVar "prec")) (EVar "prec"))) (DoLet false false (PVar "heads2") (EIf (EVar "contributes") (EApp (EApp (EVar "noteHeads") (EVar "dp")) (EVar "heads")) (EVar "heads"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "prec2")) (EVar "heads2")) (EVar "rest"))))))) (EApp (EApp (EApp (EVar "go") (EVar "p0")) (EVar "h0")) (EVar "l0"))))
(DTypeSig false "pushMatchWarning" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "DiagCode") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "pushMatchWarning" ((PVar "mctx") (PVar "loc") (PVar "code") (PVar "msg")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchWarnings")) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (ELit (LInt 2))) (EVar "loc")) (EVar "msg")) (EVar "None")) (EVar "None")) (EVar "TcAlone")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchWarnings") "value"))))
(DTypeSig false "armUnreachable" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyCon "HeadRows") (TyFun (TyCon "Pat") (TyCon "Bool"))))))))
(DFunDef false "armUnreachable" ((PVar "oracle") (PVar "col0") (PVar "width") (PVar "prec") (PVar "heads") (PVar "dp")) (ELetGroup ((lgb "roomForWild" (clause ((PVar "rows") (PVar "p")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "rows") "hrUnkeyed")) (EApp (EVar "isWildPat") (EVar "p"))) (EApp (EApp (EVar "headsLeaveRoom") (EVar "width")) (EFieldAccess (EVar "rows") "hrKeys")))))) (EBinOp "&&" (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "roomForWild") (EVar "heads")) (EVar "dp")) (EApp (EApp (EVar "escapesHeads") (EVar "heads")) (EVar "dp")))) (EApp (EApp (EApp (EApp (EVar "patUnreachable") (EVar "oracle")) (EVar "col0")) (EVar "prec")) (EVar "dp")))))
(DTypeSig false "eachNewHead" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "HeadRows"))) (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "eachNewHead" ((PVar "heads0") (PCon "POr" (PVar "alts0"))) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EVar "True")) (clause ((PVar "heads") (PCons (PVar "alt") (PVar "alts"))) (EMatch (EApp (EVar "headKey") (EVar "alt")) (arm (PCon "Some" (PVar "key")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "heads"))))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EListLit)) (EVar "heads"))) (EVar "alts"))) (arm PWild () (EVar "False")))))) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "any") (EVar "patHasOr")) (EVar "alts0"))) (EApp (EApp (EVar "go") (EVar "heads0")) (EVar "alts0")))))
(DFunDef false "eachNewHead" (PWild PWild) (EVar "False"))
(DTypeSig false "headsLeaveRoom" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "HeadRows"))) (TyCon "Bool"))))
(DFunDef false "headsLeaveRoom" ((PCon "Some" (PCon "Some" (PVar "n"))) (PVar "heads")) (EBinOp "<" (EApp (EVar "omSize") (EVar "heads")) (EVar "n")))
(DFunDef false "headsLeaveRoom" ((PCon "Some" (PCon "None")) PWild) (EVar "True"))
(DFunDef false "headsLeaveRoom" ((PCon "None") PWild) (EVar "False"))
(DTypeSig false "armIsUnguarded" (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyCon "Bool")))
(DFunDef false "armIsUnguarded" ((PList)) (EVar "True"))
(DFunDef false "armIsUnguarded" ((PCons PWild PWild)) (EVar "False"))
(DTypeSig false "nonExhaustiveMsg" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Oracle") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyCon "Bool") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "nonExhaustiveMsg" ((PVar "mctx") (PVar "oracle") (PVar "scrutTy") (PVar "rows") (PVar "binder")) (EMatch (EApp (EApp (EApp (EApp (EVar "usefulWitness") (EVar "oracle")) (EApp (EVar "matchCol0Type") (EVar "scrutTy"))) (EVar "rows")) (ELit (LInt 1))) (arm (PCon "Some" (PCons (PVar "w") PWild)) () (EBlock (DoLet false false (PVar "witnessStr") (EApp (EVar "renderWitness") (EApp (EApp (EVar "respelledWitness") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchOracle") "value")) (EVar "w")))) (DoExpr (EIf (EVar "binder") (EBlock (DoLet false false (PTuple (PVar "msg") (PVar "hint")) (EApp (EApp (EVar "binderNonExhaustiveMsg") (EApp (EVar "matchCol0Type") (EVar "scrutTy"))) (EVar "witnessStr"))) (DoExpr (ETuple (EVar "msg") (EApp (EVar "Some") (EVar "hint"))))) (EBlock (DoLet false false (PVar "hint") (EIf (EBinOp "==" (EVar "witnessStr") (ELit (LString "_"))) (ELit (LString "add a `_ => ...` arm")) (EBinOp "++" (EBinOp "++" (ELit (LString "add a `")) (EApp (EVar "$core.display") (EVar "witnessStr"))) (ELit (LString " => ...` arm or a `_` wildcard"))))) (DoLet false false (PVar "msg") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Warning: non-exhaustive match")) (EApp (EVar "$core.display") (EApp (EVar "tyOfMsg") (EApp (EVar "matchCol0Type") (EVar "scrutTy"))))) (ELit (LString ": missing `"))) (EApp (EVar "$core.display") (EVar "witnessStr"))) (ELit (LString "`")))) (DoExpr (ETuple (EVar "msg") (EApp (EVar "Some") (EVar "hint"))))))))) (arm PWild () (ETuple (EVar "nonExhaustiveMatchWarning") (EApp (EVar "Some") (ELit (LString "add a `_ => ...` arm")))))))
(DTypeSig false "nonGuardedRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))))))
(DFunDef false "nonGuardedRows" ((PVar "_mctx") (PList)) (EListLit))
(DFunDef false "nonGuardedRows" ((PVar "mctx") (PCons (PCon "Arm" (PVar "pat") (PList) PWild) (PVar "rest"))) (EBinOp "::" (EListLit (EApp (EApp (EVar "desugarPat") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchOracle") "value")) (EVar "pat"))) (EApp (EApp (EVar "nonGuardedRows") (EVar "mctx")) (EVar "rest"))))
(DFunDef false "nonGuardedRows" ((PVar "mctx") (PCons (PCon "Arm" PWild PWild PWild) (PVar "rest"))) (EApp (EApp (EVar "nonGuardedRows") (EVar "mctx")) (EVar "rest")))
(DTypeSig false "inferArms" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono")))))))))
(DFunDef false "inferArms" ((PVar "env") (PVar "want") (PVar "scrut") (PVar "scrutTy") (PVar "arms")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "Arm" (PVar "pat") (PVar "gs") (PVar "body")) (PVar "rest"))) (EBlock (DoLet false false (PVar "value") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferArm") (EVar "env")) (EVar "want")) (EVar "scrut")) (EVar "scrutTy")) (EVar "pat")) (EVar "gs")) (EVar "body"))) (DoExpr (EBinOp "::" (ETuple (EApp (EVar "exprLoc") (EVar "body")) (EVar "value")) (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "arms"))))
(DTypeSig false "inferArm" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyFun (TyCon "Expr") (TyCon "Mono")))))))))
(DFunDef false "inferArm" ((PVar "env") (PVar "want") (PVar "scrut") (PVar "scrutTy") (PVar "pat") (PVar "gs") (PVar "body")) (EIf (EBinOp "&&" (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph") "graphRun") "anyExistentialsRef") "value") (EApp (EApp (EVar "patOpensExistentials") (EVar "env")) (EVar "pat"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferArmOpening") (EVar "env")) (EVar "want")) (EVar "scrutTy")) (EVar "pat")) (EVar "gs")) (EVar "body")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "lits") (EApp (EApp (EVar "takePatLits") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPat") (EVar "env")) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "bindPat") (EVar "env")) (EVar "pat")) (EApp (EVar "fst") (EVar "pr"))) (EVar "scrutTy"))) (DoExpr (EApp (EApp (EApp (EVar "settlePatLits") (EFieldAccess (EVar "env") "teDyn")) (EVar "None")) (EVar "lits"))) (DoLet false false (PVar "renamed") (EMatch (ETuple (EVar "pat") (EApp (EVar "snd") (EVar "pr"))) (arm (PTuple (PCon "PVar" PWild PWild PWild) (PList (PTuple (PVar "x") (PVar "sch")))) () (EApp (EApp (EApp (EApp (EVar "extendLocalLet") (EVar "env")) (EVar "x")) (EVar "sch")) (EVar "scrut"))) (arm (PTuple PWild (PVar "bound")) () (EApp (EApp (EApp (EVar "extendPatVars") (EVar "env")) (EListLit (EVar "pat"))) (EVar "bound"))))) (DoExpr (EApp (EApp (EApp (EVar "inferTails") (EApp (EApp (EVar "inferArmGuards") (EVar "renamed")) (EVar "gs"))) (EVar "want")) (EVar "body")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "inferArmOpening" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Mono") (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyFun (TyCon "Expr") (TyCon "Mono"))))))))
(DFunDef false "inferArmOpening" ((PVar "env") (PVar "want") (PVar "scrutTy") (PVar "pat") (PVar "gs") (PVar "body")) (EBlock (DoLet false false (PVar "lits") (EApp (EApp (EVar "takePatLits") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPat") (EVar "env")) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "bindPat") (EVar "env")) (EVar "pat")) (EApp (EVar "fst") (EVar "pr"))) (EVar "scrutTy"))) (DoLet false false (PVar "scope") (EApp (EApp (EVar "openExistentialScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EApp (EVar "takeOpenedExistentials") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit)))) (DoExpr (EApp (EApp (EApp (EVar "settlePatLits") (EFieldAccess (EVar "env") "teDyn")) (EVar "None")) (EVar "lits"))) (DoLet false false (PVar "envBody") (EApp (EApp (EVar "inferArmGuards") (EApp (EApp (EApp (EVar "extendPatVars") (EVar "env")) (EListLit (EVar "pat"))) (EApp (EVar "snd") (EVar "pr")))) (EVar "gs"))) (DoLet false false (PVar "t") (EApp (EApp (EApp (EVar "inferTails") (EVar "envBody")) (EVar "want")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "closeExistentialScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "scope")) (EVar "t")) (EApp (EVar "exprLoc") (EVar "body")))) (DoExpr (EVar "t"))))
(DTypeSig false "inferArmGuards" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyCon "TcEnv"))))
(DFunDef false "inferArmGuards" ((PVar "env") (PList)) (EVar "env"))
(DFunDef false "inferArmGuards" ((PVar "env") (PCons (PCon "GBool" (PVar "g")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EApp (EApp (EVar "dynAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "g"))) (EFieldAccess (EVar "env") "teDyn"))) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "g"))) (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))) (DoExpr (EApp (EApp (EVar "inferArmGuards") (EVar "env")) (EVar "rest")))))
(DFunDef false "inferArmGuards" ((PVar "env") (PCons (PCon "GBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PVar "te") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))) (DoLet false false (PVar "at") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "e"))) (EVar "env"))) (DoLet false false (PVar "lits") (EApp (EApp (EVar "takePatLits") (EFieldAccess (EFieldAccess (EVar "at") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPat") (EVar "at")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "bindPat") (EVar "at")) (EVar "p")) (EApp (EVar "fst") (EVar "pr"))) (EVar "te"))) (DoExpr (EApp (EApp (EApp (EVar "settlePatLits") (EFieldAccess (EVar "at") "teDyn")) (EApp (EVar "patLoc") (EVar "p"))) (EVar "lits"))) (DoExpr (EApp (EApp (EVar "inferArmGuards") (EApp (EApp (EApp (EVar "extendPatVars") (EVar "env")) (EListLit (EVar "p"))) (EApp (EVar "snd") (EVar "pr")))) (EVar "rest")))))
(DTypeSig false "inferLetGroup" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyCon "Expr") (TyCon "Mono"))))))
(DFunDef false "inferLetGroup" ((PVar "env") (PVar "want") (PVar "binds") (PVar "body")) (EBlock (DoExpr (EApp (EApp (EVar "checkLetGroupCycles") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "binds"))) (DoLet false false (PVar "env2") (EApp (EApp (EApp (EVar "fold") (EVar "processLetGroup")) (EVar "env")) (EApp (EVar "letGroupComponents") (EVar "binds")))) (DoExpr (EApp (EApp (EApp (EVar "inferTails") (EVar "env2")) (EVar "want")) (EVar "body")))))
(DTypeSig false "processLetGroup" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyCon "TcEnv"))))
(DFunDef false "processLetGroup" ((PVar "env") (PVar "binds")) (EBlock (DoExpr (EApp (EApp (EVar "enterLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "beginEffectSummaryScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "oblN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls"))) (DoLet false false (PVar "callN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "obls"))) (DoLet false false (PVar "dictN0") (EApp (EApp (EVar "goalsMark") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (ELit LUnit))) (DoLet false false (PVar "summaries") (EApp (EApp (EVar "map") (EApp (EVar "localBindingSummary") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule"))) (EVar "binds"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "entry")) (EApp (EApp (EVar "recordLetBindType") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "entry")))) (EApp (EApp (EVar "zipL") (EVar "binds")) (EVar "summaries")))) (DoLet false false (PVar "placeholders") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (ETuple (EApp (EVar "fst") (EVar "p")) (EApp (EVar "monoScheme") (EFieldAccess (EApp (EVar "snd") (EVar "p")) "bsValue"))))) (EVar "summaries"))) (DoLet false false (PVar "recursive") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (ETuple (EApp (EVar "fst") (EVar "p")) (EApp (EVar "monoScheme") (EFieldAccess (EApp (EVar "snd") (EVar "p")) "bsRecursiveValue"))))) (EVar "summaries"))) (DoLet false false (PVar "env2") (EApp (EApp (EVar "extendLocalVars") (EVar "env")) (EVar "recursive"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "bind")) (EApp (EApp (EVar "forgetLocalAbs") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EApp (EVar "letBindName") (EVar "bind"))))) (EVar "binds"))) (DoLet false false (PVar "inferred") (EApp (EApp (EVar "inferLetBinds") (EVar "env2")) (EApp (EApp (EVar "zipL") (EVar "binds")) (EVar "summaries")))) (DoLet false false (PVar "lscopes") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "inferred"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "entry")) (EApp (EApp (EVar "checkRecursiveValue") (EFieldAccess (EVar "env") "teDyn")) (EApp (EVar "snd") (EVar "entry"))))) (EVar "summaries"))) (DoLet false false (PVar "residuals") (EApp (EApp (EApp (EVar "finishValueEffectsKeeping") (EFieldAccess (EVar "env") "teDyn")) (EVar "NumBoundaryOwnedGroup")) (EApp (EApp (EVar "map") (EApp (EVar "letBindGeneralizes") (EVar "env"))) (EApp (EApp (EVar "zipL") (EVar "binds")) (EVar "summaries"))))) (DoExpr (EApp (EApp (EVar "exitLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "genv") (EApp (EApp (EApp (EApp (EApp (EVar "generalizeGroup") (EVar "env")) (ERecordCreate "GoalMarks" ((fa "gmGoals" (EVar "dictN0")) (fa "gmObls" (EVar "oblN0")) (fa "gmCalls" (EVar "callN0"))))) (EVar "residuals")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "inferred"))) (EApp (EApp (EVar "zipL") (EVar "binds")) (EVar "placeholders")))) (DoLet false false (PVar "addedObls") (EApp (EApp (EApp (EVar "wLive") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls")) (EVar "oblN0"))) (DoLet false false (PVar "callOblsDelta") (EApp (EApp (EVar "liveCallObls") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "callN0"))) (DoLet false false (PVar "schemes") (EApp (EApp (EVar "groupSchemesOf") (EVar "genv")) (EVar "binds"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "p")) (EApp (EApp (EVar "declareQuantified") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EVar "snd") (EVar "p"))))) (EVar "schemes"))) (DoLet false false (PVar "contextOver") (EApp (EVar "oncePerVars") (EApp (EApp (EApp (EVar "inferredContext") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "callOblsDelta")) (EVar "addedObls")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PCon "LetBind" (PVar "name") PWild (PVar "loc") PWild) (PTuple PWild (PVar "member")))) (EMatch (EApp (EApp (EVar "lookupVar") (EVar "genv")) (EVar "name")) (arm (PCon "Some" (PVar "sch")) () (EBlock (DoLet false false (PVar "context") (EApp (EApp (EApp (EApp (EVar "registerLocalContext") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "sch")) (EVar "contextOver"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "refuseOpenedContext") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "callOblsDelta")) (EVar "addedObls")) (EVar "context"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "recordHoverBinder") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EApp (EVar "Some") (EVar "loc"))) (EApp (EVar "schemeMono") (EVar "member"))) (EVar "context"))))) (arm (PCon "None") () (ELit LUnit))))) (EApp (EApp (EVar "zipL") (EVar "binds")) (EVar "placeholders")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerLocalGroupAbs") (EVar "genv")) (EVar "oblN0")) (EVar "callN0")) (EApp (EApp (EVar "zipL") (EVar "binds")) (EVar "lscopes")))) (DoExpr (EVar "genv"))))
(DTypeSig false "groupSchemesOf" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))
(DFunDef false "groupSchemesOf" ((PVar "_env") (PList)) (EListLit))
(DFunDef false "groupSchemesOf" ((PVar "genv") (PCons (PCon "LetBind" (PVar "name") PWild PWild PWild) (PVar "rest"))) (EMatch (EApp (EApp (EVar "lookupVar") (EVar "genv")) (EVar "name")) (arm (PCon "Some" (PVar "sch")) () (EBinOp "::" (ETuple (EVar "name") (EVar "sch")) (EApp (EApp (EVar "groupSchemesOf") (EVar "genv")) (EVar "rest")))) (arm (PCon "None") () (EApp (EApp (EVar "groupSchemesOf") (EVar "genv")) (EVar "rest")))))
(DTypeSig false "inferLetBinds" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "LetBind") (TyTuple (TyCon "String") (TyCon "BindingSummary")))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "ScopeId")) (TyCon "EffRow"))))))
(DFunDef false "inferLetBinds" ((PVar "_env") (PList)) (EListLit))
(DFunDef false "inferLetBinds" ((PVar "env") (PCons (PTuple (PCon "LetBind" (PVar "name") (PVar "clauses") PWild PWild) (PTuple PWild (PVar "owned"))) (PVar "rest"))) (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EVar "map") (EVar "funClausePair")) (EVar "clauses"))) (DoLet false false (PVar "lscope") (EIf (EApp (EVar "isLocalAbsName") (EVar "name")) (EApp (EVar "Some") (EApp (EApp (EVar "openLocalScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name"))) (EVar "None"))) (DoLet false false (PVar "body") (EApp (EApp (EApp (EApp (EVar "inferMemberRow") (EVar "env")) (EVar "None")) (EVar "owned")) (EVar "pairs"))) (DoExpr (EApp (EApp (EVar "closeLocalScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "lscope"))) (DoLet false false (PVar "evaluated") (EMatch (EVar "pairs") (arm (PList (PTuple (PList) PWild)) () (EVar "body")) (arm PWild () (EVar "pureRow")))) (DoExpr (EMatch (EVar "pairs") (arm (PList (PTuple (PList) PWild)) () (EApp (EApp (EApp (EVar "performEffect") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "curEffect")) (EFieldAccess (EVar "owned") "bsForce"))) (arm PWild () (ELit LUnit)))) (DoExpr (EBinOp "::" (ETuple (EVar "lscope") (EVar "evaluated")) (EApp (EApp (EVar "inferLetBinds") (EVar "env")) (EVar "rest"))))))
(DTypeSig true "declareRigidVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "declareRigidVars" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "declareRigidVars" ((PVar "mctx") (PVar "keys")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds")) (EApp (EApp (EVar "omFromNames") (EVar "keys")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value"))))
(DTypeSig true "preunifySigsEx" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "ScopedMember")) (TyTuple (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))))))))
(DFunDef false "preunifySigsEx" ((PVar "mctx") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ETuple (EListLit) (EListLit))) (clause ((PCons (PVar "member") (PVar "rest"))) (EBlock (DoLet false false (PVar "m") (EFieldAccess (EVar "member") "smName")) (DoLet false false (PVar "v") (EFieldAccess (EVar "member") "smMono")) (DoLet false false (PTuple (PVar "restRegs") (PVar "restTvs")) (EApp (EVar "go") (EVar "rest"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "m")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigTyMapRef") "value")) (arm (PCon "Some" (PVar "ty")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "member") "smSigned")) (EVar "True"))) (DoLet false false (PTuple (PVar "signedMono") (PVar "tvs") (PVar "sigVars") (PVar "forceBound")) (EApp (EApp (EVar "instantiateSigTracked") (EVar "mctx")) (EVar "ty"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "noteDeclaration") (EVar "mctx")) (EFieldAccess (EVar "member") "smScope")) (EVar "tvs")) (EVar "None"))) (DoLet false false (PVar "contextArgs") (EApp (EApp (EApp (EApp (EVar "constraintVarArgMonos") (EVar "mctx")) (EApp (EVar "sigConstraintArgTys") (EVar "ty"))) (EVar "sigVars")) (EVar "tvs"))) (DoLet false false (PVar "ifaceMonos") (EApp (EApp (EVar "constraintVarIfaceMonos") (EApp (EVar "sigConstraints") (EVar "ty"))) (EVar "tvs"))) (DoLet false false (PVar "contract") (ERecordCreate "DeclaredContract" ((fa "dclBy" (EVar "ByDeclaration")) (fa "dclScope" (EFieldAccess (EVar "member") "smScope")) (fa "dclHeads" (EListLit)) (fa "dclType" (EVar "signedMono")) (fa "dclForce" (EApp (EApp (EVar "optionOr") (EVar "pureRow")) (EVar "forceBound"))) (fa "dclContext" (EApp (EApp (EVar "declaredPredicateSlots") (EVar "ifaceMonos")) (EVar "contextArgs")))))) (DoLet false false (PVar "named") (EApp (EVar "instantiatedIndices") (EVar "contract"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "member") "smDeclaredVars")) (EApp (EApp (EVar "declaredVarMonos") (EVar "tvs")) (EApp (EApp (EApp (EVar "sigVarsIn") (EFieldAccess (EVar "named") "dxRows")) (EFieldAccess (EVar "named") "dxAuths")) (EVar "sigVars"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "member") "smDeclared")) (EApp (EApp (EVar "declareContract") (EVar "mctx")) (EVar "contract")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "member") "smForceBound")) (EVar "forceBound"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "member") "smRecursive")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "contractBinding") (EVar "mctx")) (EVar "ty")) (EIf (EApp (EVar "isSome") (EVar "forceBound")) (EVar "None") (EFieldAccess (EVar "member") "smForce")))))) (DoExpr (EApp (EApp (EApp (EVar "bindFrom") (EApp (EVar "dynFor") (EVar "mctx"))) (EVar "v")) (EVar "signedMono"))) (DoLet false false (PVar "reg") (ERecordCreate "ConstraintReg" ((fa "crName" (EVar "m")) (fa "crScope" (EFieldAccess (EVar "member") "smScope")) (fa "crSigVars" (EVar "sigVars")) (fa "crIfaceMonos" (EVar "ifaceMonos")) (fa "crArgVecs" (EVar "contextArgs"))))) (DoExpr (ETuple (EBinOp "::" (EVar "reg") (EVar "restRegs")) (EBinOp "::" (ETuple (EVar "m") (EVar "ty") (EVar "tvs")) (EVar "restTvs")))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "unify") (EVar "mctx")) (EVar "v")) (EFieldAccess (EFieldAccess (EVar "member") "smOwned") "bsValue"))) (DoExpr (ETuple (EVar "restRegs") (EVar "restTvs"))))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "contractBinding" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "Option") (TyCon "EffRow")) (TyCon "EnvBinding")))))
(DFunDef false "contractBinding" ((PVar "mctx") (PVar "ty") (PVar "inferredForce")) (EBlock (DoLet false false (PTuple (PVar "declared") (PVar "tvs") (PVar "sigVars")) (EApp (EApp (EVar "sigToSchemeTvs") (EVar "mctx")) (EVar "ty"))) (DoLet false false (PVar "slots") (EApp (EApp (EApp (EApp (EVar "writtenPredicates") (EVar "mctx")) (EVar "ty")) (EVar "tvs")) (EVar "sigVars"))) (DoLet false false (PCon "Forall" (PVar "ids") (PVar "eids") (PVar "aids") (PVar "sources") (PVar "declaredForce") (PVar "declaredValue")) (EVar "declared")) (DoExpr (ERecordCreate "EnvBinding" ((fa "ebValue" (ERecordCreate "ValueScheme" ((fa "vsScheme" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EVar "ids")) (EVar "eids")) (EVar "aids")) (EVar "sources")) (EApp (EApp (EVar "optionOr") (EVar "declaredForce")) (EVar "inferredForce"))) (EVar "declaredValue"))) (fa "vsDeclared" (EApp (EVar "Some") (ERecordCreate "CDeclared" ((fa "cdSlots" (EApp (EVar "predicateSlotCSlots") (EVar "slots"))) (fa "cdPrefix" (EApp (EVar "CDPLen") (EApp (EVar "listLen") (EVar "slots")))) (fa "cdArgs" (EApp (EVar "predicateSlotArgs") (EVar "slots")))))))))) (fa "ebMethodRow" (EVar "None")) (fa "ebStandalone" (EVar "None")) (fa "ebBuiltBy" (EVar "None")))))))
(DTypeSig true "valueSpanLoc" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "valueSpanLoc" ((PCon "ELoc" (PVar "l") PWild)) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "valueSpanLoc" ((PCon "ELet" PWild PWild PWild PWild (PVar "body"))) (EApp (EVar "valueSpanLoc") (EVar "body")))
(DFunDef false "valueSpanLoc" ((PCon "ELetGroup" PWild (PVar "body"))) (EApp (EVar "valueSpanLoc") (EVar "body")))
(DFunDef false "valueSpanLoc" ((PCon "EBlock" (PVar "stmts"))) (EMatch (EApp (EVar "last") (EVar "stmts")) (arm (PCon "Some" (PCon "DoExpr" (PVar "e"))) () (EApp (EVar "valueSpanLoc") (EVar "e"))) (arm PWild () (EApp (EVar "exprSpanLoc") (EApp (EVar "EBlock") (EVar "stmts"))))))
(DFunDef false "valueSpanLoc" ((PVar "e")) (EApp (EVar "exprSpanLoc") (EVar "e")))
(DTypeSig true "inferMemberClauses" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "BindingSummary") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyApp (TyCon "List") (TyCon "Atom")))))))
(DFunDef false "inferMemberClauses" ((PVar "env") (PVar "peel") (PVar "owned") (PVar "clauses")) (EApp (EVar "effrowLabels") (EApp (EApp (EApp (EApp (EVar "inferMemberRow") (EVar "env")) (EVar "peel")) (EVar "owned")) (EVar "clauses"))))
(DTypeSig false "inferMemberRow" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "BindingSummary") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyCon "EffRow"))))))
(DFunDef false "inferMemberRow" ((PVar "_env") PWild PWild (PList)) (EVar "pureRow"))
(DFunDef false "inferMemberRow" ((PVar "env") (PVar "peel") (PVar "owned") (PVar "clauses")) (EBlock (DoLet false false (PTuple (PVar "values") (PVar "effects")) (EApp (EApp (EApp (EApp (EVar "inferClauseValues") (EVar "env")) (EVar "peel")) (EVar "owned")) (EVar "clauses"))) (DoExpr (EApp (EApp (EApp (EVar "publishProducedResults") (EFieldAccess (EVar "env") "teDyn")) (EVar "owned")) (EVar "values"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PTuple PWild (PVar "body")) (PTuple PWild (PVar "value")))) (EApp (EApp (EApp (EApp (EApp (EVar "boundClause") (EVar "env")) (EFieldAccess (EVar "owned") "bsArity")) (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "owned") "bsValue")) (EVar "peel"))) (EVar "body")) (EVar "value")))) (EApp (EApp (EVar "zipL") (EVar "clauses")) (EVar "values")))) (DoExpr (EApp (EApp (EVar "collectRows") (EApp (EVar "joinCellOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph"))) (EVar "effects")))))
(DTypeSig false "boundClause" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "boundClause" ((PVar "env") (PVar "arity") (PVar "member") (PVar "body") (PVar "clause")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordClauseFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "body")) (EVar "arity")) (EVar "member"))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "resultAfterArrows") (EVar "arity")) (EVar "member")) (EApp (EApp (EVar "resultAfterArrows") (EVar "arity")) (EVar "clause"))) (arm (PTuple (PCon "Some" (PVar "slot")) (PCon "Some" (PVar "value"))) () (EApp (EApp (EApp (EApp (EVar "recordValueFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "body")) (EVar "slot")) (EVar "value"))) (arm PWild () (ELit LUnit))))))
(DTypeSig false "inferClauseValues" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "BindingSummary") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "EffRow"))))))))
(DFunDef false "inferClauseValues" ((PVar "env") (PVar "peel") (PVar "owned") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ETuple (EListLit) (EListLit))) (clause ((PCons (PVar "cl") (PVar "rest"))) (EBlock (DoLet false false (PVar "ce") (EApp (EApp (EApp (EVar "inferClauseEff") (EVar "env")) (EVar "peel")) (EVar "cl"))) (DoLet false false (PVar "value") (EApp (EVar "valueSpanLoc") (EApp (EVar "snd") (EVar "cl")))) (DoLet false false (PVar "dyn") (EApp (EApp (EVar "dynAtIfSome") (EVar "value")) (EFieldAccess (EVar "env") "teDyn"))) (DoLet false false (PVar "meeting") (EIf (EApp (EVar "isSome") (EVar "peel")) (EListLit) (EApp (EApp (EVar "map") (EApp (EApp (EVar "meetingAt") (EVar "env")) (EVar "dyn"))) (EApp (EVar "fst") (EVar "cl"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifySourceDomains") (EVar "dyn")) (EVar "meeting")) (EApp (EVar "listLen") (EApp (EVar "fst") (EVar "cl")))) (EFieldAccess (EVar "owned") "bsValue")) (EApp (EVar "fst") (EVar "ce")))) (DoExpr (EApp (EApp (EApp (EVar "recordEffectBody") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EVar "owned") "bsBody")) (EApp (EVar "snd") (EVar "ce")))) (DoLet false false (PTuple (PVar "values") (PVar "effects")) (EApp (EVar "go") (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (ETuple (EVar "value") (EApp (EVar "fst") (EVar "ce"))) (EVar "values")) (EBinOp "::" (EApp (EVar "snd") (EVar "ce")) (EVar "effects")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "inferClauseEff" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyTuple (TyCon "Mono") (TyCon "EffRow"))))))
(DFunDef false "inferClauseEff" ((PVar "outer") (PVar "peel") (PTuple (PVar "written") (PVar "body"))) (EBlock (DoLet false false (PVar "pats") (EApp (EApp (EApp (EVar "curriedParams") (EVar "outer")) (EVar "peel")) (EVar "written"))) (DoLet false false (PVar "env") (EApp (EApp (EApp (EVar "inBodyOf") (EVar "pats")) (EVar "body")) (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "body"))) (EVar "outer")))) (DoLet false false (PVar "lits") (EApp (EApp (EVar "takePatLits") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPats") (EVar "env")) (EVar "pats"))) (DoLet false false (PVar "params") (EApp (EApp (EApp (EApp (EVar "peelOntoParams") (EVar "env")) (EVar "peel")) (EApp (EVar "fst") (EVar "pr"))) (EVar "pats"))) (DoLet false false (PVar "scope") (EApp (EApp (EVar "openExistentialScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EApp (EVar "takeOpenedExistentials") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit)))) (DoExpr (EApp (EApp (EApp (EVar "settlePatLits") (EFieldAccess (EVar "env") "teDyn")) (EVar "None")) (EVar "lits"))) (DoLet false false (PTuple (PVar "bodyTy") (PVar "bodyEff")) (EApp (EApp (EApp (EVar "captureEffects") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "curEffect")) (EApp (EVar "joinCellOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph"))) (ELam (PWild) (EMatch (EVar "peel") (arm (PCon "Some" (PVar "src")) () (EMatch (EApp (EApp (EVar "resultAfterArrows") (EApp (EVar "listLen") (EVar "pats"))) (EVar "src")) (arm (PCon "Some" (PVar "expected")) () (EApp (EApp (EApp (EVar "inferChecked") (EApp (EApp (EApp (EVar "extendPatVars") (EVar "env")) (EVar "pats")) (EApp (EVar "snd") (EVar "pr")))) (EVar "body")) (EVar "expected"))) (arm (PCon "None") () (EApp (EApp (EVar "infer") (EApp (EApp (EApp (EVar "extendPatVars") (EVar "env")) (EVar "pats")) (EApp (EVar "snd") (EVar "pr")))) (EVar "body"))))) (arm (PCon "None") () (EApp (EApp (EVar "infer") (EApp (EApp (EApp (EVar "extendPatVars") (EVar "env")) (EVar "pats")) (EApp (EVar "snd") (EVar "pr")))) (EVar "body"))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "closeExistentialScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "scope")) (EVar "bodyTy")) (EApp (EVar "exprLoc") (EVar "body")))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "bodyArrows") (EVar "params")) (EVar "bodyEff")) (EVar "bodyTy")) (EVar "bodyEff")))))
(DTypeSig false "curriedParams" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyCon "Pat"))))))
(DFunDef false "curriedParams" ((PVar "env") (PCon "Some" (PVar "src")) (PAs "written" (PList (PVar "only")))) (EMatch (EApp (EVar "stripLocP") (EVar "only")) (arm (PCon "PTuple" (PVar "ps")) () (EBlock (DoLet false false (PVar "count") (EApp (EVar "listLen") (EVar "ps"))) (DoLet false false (PVar "domains") (EApp (EApp (EVar "peelArrows") (EVar "count")) (EVar "src"))) (DoExpr (EMatch (EApp (EApp (EVar "map") (EVar "headTyconNameMono")) (EVar "domains")) (arm (PCons (PCon "Some" (PVar "first")) PWild) ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EVar "listLen") (EVar "domains")) (EVar "count")) (EBinOp "/=" (EVar "first") (EApp (EVar "tupleHeadTagTc") (EVar "count")))))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "TTypeMismatch")) (EApp (EVar "patLoc") (EVar "only"))) (EBinOp "++" (EBinOp "++" (ELit (LString "this definition takes one tuple, and its signature takes ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "count")))) (ELit (LString " parameters one after another")))) (ELit (LString "write the parameters with spaces between them and no parentheses, as in `f x y = ...`"))) (EVar "None"))) (DoExpr (EVar "ps")))) (arm PWild () (EVar "written")))))) (arm PWild () (EVar "written"))))
(DFunDef false "curriedParams" (PWild PWild (PVar "written")) (EVar "written"))
(DTypeSig false "peelOntoParams" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "peelOntoParams" ((PVar "_env") (PCon "None") (PVar "patTypes") PWild) (EVar "patTypes"))
(DFunDef false "peelOntoParams" ((PVar "_env") (PCon "Some" PWild) (PVar "patTypes") (PList)) (EVar "patTypes"))
(DFunDef false "peelOntoParams" ((PVar "env") (PCon "Some" (PVar "src")) (PVar "patTypes") (PVar "pats")) (EApp (EApp (EApp (EApp (EVar "bindParams") (EVar "env")) (EVar "pats")) (EVar "patTypes")) (EApp (EApp (EVar "peelArrows") (EApp (EVar "listLen") (EVar "pats"))) (EVar "src"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "registry") ((mem "HeadKey" true) (mem "headKeyOfCon" false) (mem "spLookup" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "refBindingId" false) (mem "BuiltinClass" true) (mem "CDeclared" true) (mem "CDeclaredPrefix" true) (mem "ConstraintReg" true) (mem "DeclaringBinder" true) (mem "WrittenContext" true) (mem "DoCtx" true) (mem "ArgumentRead" true) (mem "DynCtx" true) (mem "EnvBinding" true) (mem "GoalKind" true) (mem "HeldFieldRead" true) (mem "JoinContext" true) (mem "NumBoundaryDisposition" true) (mem "SiteKind" true) (mem "TcEnv" true) (mem "UObligation" true) (mem "ValueScheme" true) (mem "dynFor" false) (mem "GraphCtx" false) (mem "ModuleCtx" false) (mem "RecordInfo" false) (mem "RecordSubst" false) (mem "ScopedMember" false) (mem "SigVars" false) (mem "PredicateSlot" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "oncePerVars" false) (mem "containerParamScalarArg" false) (mem "monoUnboundIds" false) (mem "containsI" false) (mem "domainIsTupleOfArity" false) (mem "expectedParamTypes" false) (mem "funArity" false) (mem "headMonoNode" false) (mem "headTyconMono" false) (mem "headTyconNameMono" false) (mem "joinCellOf" false) (mem "monoHasQualifier" false) (mem "spineHeadsClash" false) (mem "tyvarId" false) (mem "litType" false) (mem "matchCol0Type" false) (mem "monoHasArrowInSlot" false) (mem "monoIsBool" false) (mem "monoScheme" false) (mem "peelArrows" false) (mem "peelQual" false) (mem "resultAfterArrows" false) (mem "atSlots" false) (mem "slotFor" false) (mem "schemeIds" false) (mem "schemeMono" false) (mem "tconBuiltin" false) (mem "tupleMono" false) (mem "tyVarNames" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "annotationRowMsg" false) (mem "appSpineName" false) (mem "bangOnBoolHelp" false) (mem "bangOnBoolMsg" false) (mem "binderNonExhaustiveMsg" false) (mem "bindOutsideDoMsg" false) (mem "calleeSpelling" false) (mem "containerArgHint" false) (mem "containerArgMsg" false) (mem "discardedValueFix" false) (mem "discardedValueMsg" false) (mem "doBindArgHint" false) (mem "doBindArgMsg" false) (mem "thenableArgHint" false) (mem "thenableArgMsg" false) (mem "i64RangeText" false) (mem "locKey" false) (mem "nonExhaustiveMatchWarning" false) (mem "lambdaCallMeantHelp" false) (mem "lambdaWhereValueMsg" false) (mem "notAFunctionHint" false) (mem "wordOperatorHint" false) (mem "notAFunctionMsg" false) (mem "notAFunctionMsgFor" false) (mem "overAppliedMsg" false) (mem "renderCallArgs" false) (mem "tyOfMsg" false) (mem "u64RangeText" false) (mem "unknownFieldMsg" false) (mem "unreachableAltWarning" false) (mem "unreachableArmWarning" false) (mem "wideAnnotateHelp" false) (mem "writtenDiag" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "callUOblsWindow" false) (mem "currentScopeStore" false) (mem "dynAtIfSome" false) (mem "envAt" false) (mem "envAtIfSome" false) (mem "mctxAt" false) (mem "wLive" false) (mem "wMark" false) (mem "wWindow" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "extendLocalLet" false) (mem "extendLocalVar" false) (mem "extendLocalVars" false) (mem "funClausePair" false) (mem "lookupBinding" false) (mem "lookupLocalFlag" false) (mem "lookupHeadRecord" false) (mem "lookupMethodRow" false) (mem "lookupVar" false) (mem "seedAlphaLets" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "erredDuring" false) (mem "noteExprPart" false) (mem "noteTypeErrorDetected" false) (mem "pushTypeError" false) (mem "pushTypeErrorHelpFixAt" false) (mem "ppTypeHere" false) (mem "recordTypeError" false) (mem "wholeExprOf" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "openScope" false) (mem "applicationRowTyped" false) (mem "bindFrom" false) (mem "calleeArrow" false) (mem "captureScope" false) (mem "enterLevel" false) (mem "exitLevel" false) (mem "freshVar" false) (mem "instantiateValueTracked" false) (mem "joinValueTypes" false) (mem "monoHasNonCovariantSlot" false) (mem "noteNumlitCtx" false) (mem "openRow" false) (mem "operandSlot" false) (mem "optionOrFresh" false) (mem "performEffect" false) (mem "poisonMismatchVars" false) (mem "unknownAtSlot" false) (mem "predicateSlotArgs" false) (mem "predicateSlotCSlots" false) (mem "recordFileValueFlow" false) (mem "refStored" false) (mem "settleFieldReads" false) (mem "settlePatLitsSince" false) (mem "settlePendingJoins" false) (mem "unify" false) (mem "unifyIn" false) (mem "unifyIntoOrd" false) (mem "unifySourceDomains" false) (mem "valueJoinOps" false) (mem "wantSlotAuthority" false) (mem "closeScope" false) (mem "lowerToCurrent" false) (mem "monoUnboundVarLevels" false))))
(DUse false (UseGroup ("types" "tc_decls_types") ((mem "signatureSpine" false))))
(DUse false (UseGroup ("types" "tc_decls") ((mem "astTypeFreshTbl" false) (mem "declaredVarMonos" false) (mem "sigVarsIn" false) (mem "instantiateSigTracked" false) (mem "sigToSchemeTvs" false) (mem "headAnnotTy" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "determineKeeping" false) (mem "goalsMark" false) (mem "equateGoalIndices" false) (mem "improveAnnotatedGoals" false) (mem "isLocalAbsName" false) (mem "localSourceName" false) (mem "pushLocalDictApp" false) (mem "uOblArgs" false))))
(DUse false (UseGroup ("types" "tc_solve_check") ((mem "localAbsSlots" false) (mem "checkWrittenContext" false) (mem "gateRefutesSigned" false) (mem "declaredPredicateSlots" false) (mem "liveCallObls" false) (mem "numConstrainedIds" false) (mem "withKnownSupers" false))))
(DUse false (UseGroup ("types" "tc_shadow") ((mem "methodCellOf" false) (mem "standaloneValueBinding" false))))
(DUse false (UseGroup ("types" "tc_effects") ((mem "DeclaredBy" true) (mem "DeclaredContract" true) (mem "declareContract" false) (mem "instantiatedIndices" false) (mem "finishValueEffectsKeeping" false) (mem "beginEffectSummaryScope" false) (mem "collectProducedSummary" false) (mem "freshEffectSummary" false) (mem "localBindingSummary" false) (mem "notePerformSite" false) (mem "recordEffectBody" false) (mem "registerLocalAbsIf" false) (mem "registerLocalGroupAbs" false) (mem "argumentAuthority" false))))
(DUse false (UseGroup ("types" "tc_grants") ((mem "appSpineArgCount" false) (mem "grantOnlyBindingId" false) (mem "recordCallFileBound" false) (mem "recordCompositionFileBound" false) (mem "rowMayBoundCall" false) (mem "recordClauseFileBound" false) (mem "recordGrantOcc" false) (mem "recordInstanceFileBound" false) (mem "recordValueFileBound" false))))
(DUse false (UseGroup ("types" "tc_occurrence") ((mem "bindingDeclaredAt" false) (mem "inferDeclaredDictAt" false) (mem "inferDictAtFound" false) (mem "inferMethodAtCell" false) (mem "inferNumLit" false) (mem "inferWideLit" false) (mem "noteDeclaration" false) (mem "instantiateVarTrackedDeclared" false) (mem "instantiateVarTrackedWithSubst" false) (mem "isGrantOnlyEv" false) (mem "markNumlitOpTaint" false) (mem "maybeStandaloneValueMono" false) (mem "methodOmittedVars" false) (mem "recordBinopGoals" false) (mem "recordIfaceObligation" false) (mem "recordMethodObligationGuarded" false) (mem "recordMethodObligationOwned" false) (mem "recordNegatedLitRange" false) (mem "recordUnopSite" false) (mem "siteHeadCell" false) (mem "siteRouteCell" false) (mem "missedOccurrence" false) (mem "unboundVarFresh" false))))
(DUse false (UseGroup ("types" "tc_groups") ((mem "GoalMarks" true) (mem "checkAnnotTooGeneral" false) (mem "checkLetGroupCycles" false) (mem "checkRecBindNonFunction" false) (mem "checkRecursiveValue" false) (mem "constraintVarArgMonos" false) (mem "constraintVarIfaceMonos" false) (mem "exprLoc" false) (mem "genLocalBinding" false) (mem "generalizeGroup" false) (mem "isNonexpansive" false) (mem "letBindGeneralizes" false) (mem "letGroupComponents" false) (mem "localIsValue" false) (mem "deferQuantified" false) (mem "recordSchemeContext" false) (mem "refuseOpenedContext" false) (mem "residualsOf" false) (mem "inferredContext" false) (mem "sccProtectedSignatureIds" false) (mem "sigConstraintArgTys" false) (mem "sigConstraints" false))))
(DUse false (UseGroup ("types" "tc_pat") ((mem "bindParams" false) (mem "bindPat" false) (mem "closeExistentialScope" false) (mem "extendPatVars" false) (mem "inferPat" false) (mem "inferPats" false) (mem "meetingAt" false) (mem "openExistentialScope" false) (mem "patOpensExistentials" false) (mem "recordLetBindType" false) (mem "recordHoverBinder" false) (mem "recordLocalBind" false) (mem "settlePatLits" false) (mem "takeOpenedExistentials" false) (mem "takePatLits" false))))
(DUse false (UseGroup ("types" "tc_infer_records") ((mem "assignedFieldNames" false) (mem "checkMissingFields" false) (mem "checkRepeatedFields" false) (mem "fieldAssignNamePair" false) (mem "fieldReadWaits" false) (mem "fieldSelectionWellTyped" false) (mem "fieldTypeOf" false) (mem "firstFieldName" false) (mem "inferFieldOfRecord" false) (mem "instantiateRecordPacking" false) (mem "instantiateRecordUpdate" false) (mem "recordFieldMap" false) (mem "recordFieldNames" false) (mem "receiverDeclaresField" false) (mem "recordUpdateWellTyped" false) (mem "resolveFieldRecord" false) (mem "stampedRecordHead" false) (mem "substRecordField" false) (mem "unknownRecordFresh" false) (mem "valueReadWaits" false) (mem "variantUpdateBase" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "isWildPat" false) (mem "patHasOr" false) (mem "patLoc" false) (mem "stripLocP" false) (mem "OpPlace" true) (mem "stripLocE" false) (mem "noDeclLoc" false) (mem "Arm" true) (mem "BinderId" true) (mem "DoStmt" true) (mem "EvId" true) (mem "Expr" true) (mem "FieldAssign" true) (mem "Guard" true) (mem "Ident" true) (mem "LetBind" true) (mem "Lit" true) (mem "Loc" true) (mem "NameRef" true) (mem "Ns" true) (mem "Pat" true) (mem "Route" true) (mem "TabKey" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "intMinLiteralHelp" false) (mem "intMinLiteralMsg" false) (mem "isI64Head" false) (mem "isPreludeSpelling" false) (mem "preludeQualified" false) (mem "isU64Head" false) (mem "letBindName" false) (mem "orElseLoc" false) (mem "taggedFixedRange" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" true) (mem "EffRow" true) (mem "collectRows" false) (mem "effrowLabels" false) (mem "joinRows" false) (mem "pureRow" false))))
(DUse false (UseGroup ("types" "repr") ((mem "AuthResidual" true) (mem "Mono" true) (mem "Scheme" true) (mem "Tyvar" true) (mem "VecObl" false) (mem "normalize" false) (mem "ppMono" false) (mem "tupleHeadTagTc" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "authDomainTop" false))))
(DUse false (UseGroup ("types" "effect_bindings") ((mem "BindingSummary" true) (mem "bodyArrows" false) (mem "bodyRowAt" false) (mem "newBindingSummary" false))))
(DUse false (UseGroup ("types" "evidence_complete") ((mem "Inner" true))))
(DUse false (UseGroup ("types" "scopes") ((mem "ScopeOwner" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omSize" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" true) (mem "Behind" true))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "orElseOpt" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "joinWith" false) (mem "listLen" false) (mem "reverseL" false) (mem "splitOnChar" false) (mem "zipL" false) (mem "filterList" false))))
(DUse false (UseGroup ("types" "effect_infer") ((mem "captureEffects" false))))
(DUse false (UseGroup ("frontend" "exhaust") ((mem "HeadRows" true) (mem "desugarPat" false) (mem "Oracle" false) (mem "escapesHeads" false) (mem "headKey" false) (mem "noHeadRows" false) (mem "noteHeads" false) (mem "oGetCtors" false) (mem "oracleForPats" false) (mem "patHasRange" false) (mem "patUnreachable" false) (mem "renderWitness" false) (mem "respelledWitness" false) (mem "unreachableAlts" false) (mem "useful" false) (mem "usefulWitness" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "exprSpanLoc" false) (mem "joinLocs" false))))
(DUse false (UseGroup ("types" "module_interface") ((mem "forgetLocalRows" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "last" false) (mem "partition" false) (mem "somes" false))))
(DUse false (UseGroup ("types" "effect_values") ((mem "joinProducedEnvelope" false))))
(DUse false (UseAlias ("types" "scopes") "Scopes"))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "infer" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyCon "Mono"))))
(DFunDef false "infer" ((PVar "_env") (PCon "ELit" (PVar "l"))) (EApp (EVar "litType") (EVar "l")))
(DFunDef false "infer" ((PVar "env") (PCon "ENumLit" (PVar "n") (PVar "ev") PWild)) (EApp (EApp (EApp (EVar "inferNumLit") (EVar "env")) (EVar "n")) (EVar "ev")))
(DFunDef false "infer" ((PVar "env") (PCon "EWideLit" (PVar "hi") (PVar "lo") (PVar "ev") (PVar "lx"))) (EApp (EApp (EApp (EApp (EApp (EVar "inferWideLit") (EVar "env")) (EVar "hi")) (EVar "lo")) (EVar "ev")) (EVar "lx")))
(DFunDef false "infer" ((PVar "env") (PCon "EVar" (PVar "x"))) (EApp (EApp (EVar "inferVar") (EVar "env")) (EVar "x")))
(DFunDef false "infer" ((PVar "env") (PCon "ERef" (PVar "x") (PVar "r"))) (EApp (EApp (EApp (EVar "inferRef") (EVar "env")) (EVar "x")) (EVar "r")))
(DFunDef false "infer" ((PVar "env") (PCon "EApp" (PVar "f") (PVar "x"))) (EApp (EApp (EApp (EVar "inferAppExpr") (EVar "env")) (EVar "f")) (EVar "x")))
(DFunDef false "infer" ((PVar "env") (PCon "ELam" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EVar "inferLam") (EVar "env")) (EVar "pats")) (EVar "body")))
(DFunDef false "infer" ((PVar "env") (PCon "ELet" PWild (PVar "isFun") (PVar "pat") (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferLet") (EVar "env")) (EVar "None")) (EVar "isFun")) (EVar "pat")) (EVar "e1")) (EVar "e2")))
(DFunDef false "infer" ((PVar "env") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "inferLetGroup") (EVar "env")) (EVar "None")) (EVar "binds")) (EVar "body")))
(DFunDef false "infer" ((PVar "env") (PCon "EIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EApp (EApp (EVar "inferIf") (EVar "env")) (EVar "None")) (EVar "c")) (EVar "t")) (EVar "e")))
(DFunDef false "infer" ((PVar "env") (PCon "EMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EApp (EApp (EVar "inferMatch") (EVar "env")) (EVar "None")) (EVar "scrut")) (EVar "arms")))
(DFunDef false "infer" ((PVar "env") (PCon "ETuple" (PVar "es"))) (EApp (EApp (EVar "inferTuple") (EVar "env")) (EVar "es")))
(DFunDef false "infer" ((PVar "env") (PCon "EListLit" (PVar "es"))) (EApp (EApp (EVar "inferListLit") (EVar "env")) (EVar "es")))
(DFunDef false "infer" ((PVar "env") (PCon "EAnnot" (PVar "e") (PVar "ty"))) (EApp (EApp (EApp (EVar "inferAnnot") (EVar "env")) (EVar "e")) (EVar "ty")))
(DFunDef false "infer" ((PVar "env") (PCon "EBinOp" (PVar "op") (PVar "l") (PVar "r") (PCon "OpPlace" PWild (PVar "ev")))) (EApp (EApp (EApp (EApp (EApp (EVar "inferBinopE") (EVar "env")) (EVar "ev")) (EVar "op")) (EVar "l")) (EVar "r")))
(DFunDef false "infer" ((PVar "env") (PCon "EUnOp" (PVar "op") (PVar "e") (PCon "OpPlace" (PVar "at") (PVar "ev")))) (EApp (EApp (EApp (EApp (EVar "inferUnopE") (EApp (EApp (EVar "envAtIfSome") (EApp (EApp (EVar "unopSpanLoc") (EVar "at")) (EVar "e"))) (EVar "env"))) (EVar "ev")) (EVar "op")) (EVar "e")))
(DFunDef false "infer" ((PVar "env") (PCon "EInfix" (PVar "op") (PVar "l") (PVar "r"))) (EApp (EApp (EApp (EApp (EVar "inferInfix") (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r")))
(DFunDef false "infer" ((PVar "env") (PCon "ERecordCreate" (PVar "name") (PVar "org") (PVar "fields"))) (EApp (EApp (EApp (EApp (EVar "inferRecordCreate") (EVar "env")) (EVar "name")) (EVar "org")) (EVar "fields")))
(DFunDef false "infer" ((PVar "env") (PCon "EFieldAccess" (PVar "e") (PVar "fname") (PVar "ev"))) (EApp (EApp (EApp (EApp (EVar "inferFieldAccess") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "e"))) (EVar "env"))) (EVar "e")) (EVar "fname")) (EVar "ev")))
(DFunDef false "infer" ((PVar "env") (PCon "ERecordUpdate" (PVar "base") (PVar "fields") (PVar "ev"))) (EApp (EApp (EApp (EApp (EVar "inferRecordUpdate") (EVar "env")) (EVar "base")) (EVar "fields")) (EVar "ev")))
(DFunDef false "infer" ((PVar "env") (PCon "EVariantUpdate" (PVar "cname") (PVar "org") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EApp (EApp (EVar "inferVariantUpdate") (EVar "env")) (EVar "cname")) (EVar "org")) (EVar "base")) (EVar "fields")))
(DFunDef false "infer" ((PVar "env") (PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EApp (EVar "inferBlock") (EVar "env")) (EVar "None")) (EVar "stmts")))
(DFunDef false "infer" ((PVar "env") (PCon "EMethodAt" (PVar "name") PWild (PVar "ev"))) (EApp (EApp (EApp (EVar "inferMethodAtCell") (EVar "env")) (EVar "name")) (EApp (EApp (EVar "methodCellOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "ev"))))
(DFunDef false "infer" ((PVar "env") (PCon "EDictAt" (PVar "name") PWild (PVar "ev"))) (EApp (EApp (EApp (EVar "inferGrantedAt") (EVar "env")) (EVar "name")) (EVar "ev")))
(DFunDef false "infer" ((PVar "env") (PCon "EArrayLit" (PVar "es"))) (EApp (EApp (EVar "inferArrayLit") (EVar "env")) (EVar "es")))
(DFunDef false "infer" ((PVar "env") (PCon "ERangeList" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EApp (EApp (EVar "inferIntRange") (EVar "env")) (EVar "lo")) (EVar "hi")) (EApp (EVar "tconBuiltin") (ELit (LString "List")))))
(DFunDef false "infer" ((PVar "env") (PCon "ERangeArray" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EApp (EApp (EVar "inferIntRange") (EVar "env")) (EVar "lo")) (EVar "hi")) (EApp (EVar "tconBuiltin") (ELit (LString "Array")))))
(DFunDef false "infer" ((PVar "env") (PCon "EHeadAnnot" (PVar "e") (PVar "ty"))) (EApp (EApp (EApp (EVar "inferHeadAnnot") (EVar "env")) (EVar "e")) (EVar "ty")))
(DFunDef false "infer" ((PVar "env") (PCon "ELoc" (PVar "l") (PVar "e"))) (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "envAt") (EApp (EVar "Some") (EVar "l"))) (EVar "env"))) (DoLet false false (PVar "ty") (EApp (EApp (EVar "infer") (EVar "at")) (EVar "e"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "name")) (EApp (EApp (EApp (EApp (EVar "recordOccurrenceFileBound") (EVar "at")) (EApp (EApp (EVar "ELoc") (EVar "l")) (EVar "e"))) (EVar "name")) (EVar "ty")))) (EApp (EVar "occurrenceName") (EVar "e")))) (DoExpr (EVar "ty"))))
(DFunDef false "infer" ((PVar "env") (PCon "EDoOrigin" (PVar "l") (PVar "e"))) (EApp (EApp (EVar "infer") (EApp (EApp (EApp (EVar "inDoChain") (EVar "env")) (EVar "l")) (EVar "e"))) (EVar "e")))
(DFunDef false "infer" ((PVar "env") (POr (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild))) (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit)))
(DFunDef false "infer" ((PVar "_env") PWild) (EApp (EVar "panic") (ELit (LString "typecheck: unsupported expression"))))
(DTypeSig false "inDoChain" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyCon "TcEnv")))))
(DFunDef false "inDoChain" ((PVar "env") (PVar "l") (PVar "e")) (EBlock (DoExpr (EIf (EApp (EVar "isDoLoweredAndThenCalleeExpr") (EApp (EApp (EVar "EDoOrigin") (EVar "l")) (EVar "e"))) (EApp (EVar "noteDoStatement") (EFieldAccess (EVar "env") "teDyn")) (ELit LUnit))) (DoLet false false (PVar "doCtx") (ERecordCreate "DoCtx" ((fa "doLoc" (EVar "l")) (fa "doDeferred" (EApp (EVar "doChainIsDeferred") (EVar "e"))) (fa "doReported" (EApp (EVar "Ref") (EVar "False"))) (fa "doUnitReported" (EApp (EVar "Ref") (EVar "False")))))) (DoExpr (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcDo" (EApp (EVar "Some") (EVar "doCtx")))))))))))
(DTypeSig false "doChainIsDeferred" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "doChainIsDeferred" ((PCon "EApp" (PVar "f") PWild)) (EApp (EVar "doChainIsDeferred") (EVar "f")))
(DFunDef false "doChainIsDeferred" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "doChainIsDeferred") (EVar "e")))
(DFunDef false "doChainIsDeferred" ((PCon "EDoOrigin" PWild (PCon "EVar" (PVar "x")))) (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "deferThen"))) (EVar "x")))
(DFunDef false "doChainIsDeferred" ((PCon "EDoOrigin" PWild (PCon "ERef" (PVar "x") PWild))) (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "deferThen"))) (EVar "x")))
(DFunDef false "doChainIsDeferred" ((PCon "EDoOrigin" PWild (PCon "EMethodAt" (PVar "x") PWild PWild))) (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "deferThen"))) (EVar "x")))
(DFunDef false "doChainIsDeferred" ((PCon "EDoOrigin" PWild (PCon "EDictAt" (PVar "x") PWild PWild))) (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "deferThen"))) (EVar "x")))
(DFunDef false "doChainIsDeferred" (PWild) (EVar "False"))
(DTypeSig false "inferArrayLit" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Mono"))))
(DFunDef false "inferArrayLit" ((PVar "env") (PVar "es")) (EBlock (DoLet false false (PVar "produced") (EApp (EApp (EVar "inferProduced") (EVar "env")) (EVar "es"))) (DoLet false false (PVar "elem") (EApp (EApp (EApp (EVar "joinValueTypes") (EFieldAccess (EVar "env") "teDyn")) (EVar "JoinArray")) (EVar "produced"))) (DoExpr (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EApp (EApp (EVar "zipL") (EVar "es")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "produced")))) (EDictApp "elem"))) (DoExpr (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "Array")))) (EDictApp "elem")))))
(DTypeSig false "inferIntRange" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferIntRange" ((PVar "env") (PVar "lo") (PVar "hi") (PVar "container")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "lo"))) (EApp (EVar "tconBuiltin") (ELit (LString "Int"))))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "hi"))) (EApp (EVar "tconBuiltin") (ELit (LString "Int"))))) (DoExpr (EApp (EApp (EVar "TApp") (EVar "container")) (EApp (EVar "tconBuiltin") (ELit (LString "Int")))))))
(DTypeSig false "forgetLocalAbs" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "forgetLocalAbs" ((PVar "gctx") (PVar "name")) (EApp (EApp (EApp (EVar "forgetLocalRows") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "localAbs")) (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "grants")) (EVar "name")))
(DTypeSig false "openLocalScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "ScopeId"))))
(DFunDef false "openLocalScope" ((PVar "mctx") (PVar "name")) (EBlock (DoLet false false (PVar "parent") (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "sid") (EApp (EApp (EApp (EApp (EApp (EVar "Scopes.freshScope") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EApp (EVar "Some") (EVar "parent"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EFieldAccess (EApp (EApp (EVar "Scopes.scopeFrame") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EVar "parent")) "sfModuleId")) (EApp (EVar "LocalBindingOwner") (EVar "name")))) (DoExpr (EApp (EApp (EVar "openScope") (EVar "mctx")) (EVar "sid"))) (DoExpr (EVar "sid"))))
(DTypeSig false "openLocalScopeIf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ScopeId")))))
(DFunDef false "openLocalScopeIf" ((PVar "mctx") (PVar "name")) (EIf (EApp (EVar "isLocalAbsName") (EVar "name")) (EBlock (DoExpr (EApp (EApp (EVar "forgetLocalAbs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "name"))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EVar "openLocalScope") (EVar "mctx")) (EVar "name"))))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "closeLocalScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "ScopeId")) (TyCon "Unit"))))
(DFunDef false "closeLocalScope" ((PVar "mctx") (PCon "Some" PWild)) (EApp (EApp (EVar "closeScope") (EVar "mctx")) (ELit LUnit)))
(DFunDef false "closeLocalScope" ((PVar "_mctx") (PCon "None")) (ELit LUnit))
(DTypeSig false "inferLocalDictAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Mono")))))
(DFunDef false "inferLocalDictAt" ((PVar "env") (PVar "name") (PVar "ev")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph") "graphRun") "localAbs") "lasBinders") "value")) (arm (PCon "Some" (PCon "Some" (PVar "la"))) () (EMatch (EApp (EApp (EVar "lookupVar") (EVar "env")) (EVar "name")) (arm (PCon "Some" (PVar "s")) () (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EApp (EApp (EVar "instantiateVarTrackedWithSubst") (EVar "env")) (EVar "name")) (ELit (LInt 0))) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushLocalDictApp") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "ev")) (EVar "la")) (EFieldAccess (EVar "inst") "mtiSubstitution")) (EApp (EApp (EVar "captureScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcLoc")) (EFieldAccess (EVar "inst") "mtiBody"))) (DoExpr (EFieldAccess (EVar "inst") "mtiBody")))) (arm (PCon "None") () (EApp (EApp (EVar "unboundVarFresh") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name"))))) (arm (PCon "Some" (PCon "None")) () (EApp (EApp (EApp (EVar "inferVarId") (EVar "env")) (EVar "name")) (ELit (LInt 0)))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordLocalRecOcc") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "ev"))) (DoExpr (EApp (EApp (EApp (EVar "inferVarId") (EVar "env")) (EVar "name")) (ELit (LInt 0))))))))
(DTypeSig false "recordLocalRecOcc" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Unit")))))
(DFunDef false "recordLocalRecOcc" ((PVar "mctx") (PVar "name") (PVar "ev")) (EBlock (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "localAbs")) (DoLet false false (PVar "occs") (EBinOp "::" (ETuple (EVar "ev") (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit)) (EFieldAccess (EVar "mctx") "mcLoc")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "st") "lasRecOccs") "value"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "lasRecOccs")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "occs")) (EFieldAccess (EFieldAccess (EVar "st") "lasRecOccs") "value"))))))
(DTypeSig false "inferDictAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Mono")))))
(DFunDef false "inferDictAt" ((PVar "env") (PVar "name") (PVar "ev")) (EIf (EApp (EVar "isLocalAbsName") (EVar "name")) (EApp (EApp (EApp (EVar "inferLocalDictAt") (EVar "env")) (EVar "name")) (EVar "ev")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "inferGlobalDictAt") (EVar "env")) (EVar "name")) (EVar "ev")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "inferGlobalDictAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Mono")))))
(DFunDef false "inferGlobalDictAt" ((PVar "env") (PVar "name") (PVar "ev")) (EMatch (EApp (EApp (EVar "lookupVar") (EVar "env")) (EVar "name")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "missedOccurrence") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit (LString "unbound constrained fn"))) (EVar "name"))) (arm (PCon "Some" (PVar "scheme")) () (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EApp (EVar "instantiateValueTracked") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "scheme"))) (DoLet false false (PVar "occurrence") (ETuple (EFieldAccess (EVar "inst") "mtiBody") (EFieldAccess (EFieldAccess (EVar "inst") "mtiSubstitution") "misTypeSubst"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "bindingDeclaredAt") (EVar "env")) (EVar "name")) (EVar "inst")) (arm (PCon "Some" (PVar "dc")) () (EApp (EApp (EApp (EApp (EApp (EVar "inferDeclaredDictAt") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "ev")) (EVar "dc")) (EVar "occurrence"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "inferDictAtFound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "ev")) (EVar "inst")))))))))
(DTypeSig false "inferGrantedAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Mono")))))
(DFunDef false "inferGrantedAt" ((PVar "env") (PVar "name") (PVar "ev")) (EBlock (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph") "graphRun") "grants")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "gsLastInst")) (EVar "None"))) (DoLet false false (PVar "t") (EIf (EApp (EApp (EVar "isGrantOnlyEv") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "ev")) (EApp (EApp (EApp (EVar "inferVarId") (EVar "env")) (EVar "name")) (EApp (EApp (EVar "grantOnlyBindingId") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name"))) (EApp (EApp (EApp (EVar "inferDictAt") (EVar "env")) (EVar "name")) (EVar "ev")))) (DoExpr (EMatch (EFieldAccess (EFieldAccess (EVar "st") "gsLastInst") "value") (arm (PCon "Some" (PTuple (PVar "scheme") (PVar "subst") (PVar "rows"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordGrantOcc") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "ev")) (EVar "scheme")) (EVar "subst")) (EVar "rows"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EVar "t"))))
(DTypeSig false "inferBlock" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyCon "Mono")))))
(DFunDef false "inferBlock" ((PVar "_env") PWild (PList)) (EApp (EVar "tconBuiltin") (ELit (LString "Unit"))))
(DFunDef false "inferBlock" ((PVar "env") (PVar "want") (PList (PVar "s"))) (EApp (EApp (EApp (EVar "inferLastStmt") (EVar "env")) (EVar "want")) (EVar "s")))
(DFunDef false "inferBlock" ((PVar "env") (PVar "want") (PCons (PVar "s") (PVar "rest"))) (EApp (EApp (EApp (EVar "inferBlock") (EApp (EApp (EVar "inferStmt") (EVar "env")) (EVar "s"))) (EVar "want")) (EVar "rest")))
(DTypeSig false "inferLastStmt" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "DoStmt") (TyCon "Mono")))))
(DFunDef false "inferLastStmt" ((PVar "env") (PVar "want") (PCon "DoExpr" (PVar "e"))) (EApp (EApp (EApp (EVar "inferTails") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "e"))) (EVar "env"))) (EVar "want")) (EVar "e")))
(DFunDef false "inferLastStmt" ((PVar "env") PWild (PVar "s")) (EBlock (DoLet false false PWild (EApp (EApp (EVar "inferStmt") (EVar "env")) (EVar "s"))) (DoExpr (EApp (EVar "tconBuiltin") (ELit (LString "Unit"))))))
(DTypeSig false "inferStmt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "DoStmt") (TyCon "TcEnv"))))
(DFunDef false "inferStmt" ((PVar "outer") (PVar "s")) (EApp (EApp (EVar "envAt") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "outer") "teDyn") "dcModule") "mcLoc")) (EApp (EApp (EVar "inferStmtAt") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "stmtSpanLoc") (EVar "s"))) (EVar "outer"))) (EVar "s"))))
(DTypeSig false "stmtSpanLoc" (TyFun (TyCon "DoStmt") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "stmtSpanLoc" ((PCon "DoExpr" (PVar "e"))) (EApp (EVar "exprSpanLoc") (EVar "e")))
(DFunDef false "stmtSpanLoc" ((PCon "DoLet" PWild PWild PWild (PVar "e") PWild)) (EApp (EVar "exprSpanLoc") (EVar "e")))
(DFunDef false "stmtSpanLoc" ((PCon "DoAssign" PWild (PVar "e"))) (EApp (EVar "exprSpanLoc") (EVar "e")))
(DFunDef false "stmtSpanLoc" ((PCon "DoBind" PWild (PVar "e"))) (EApp (EVar "exprSpanLoc") (EVar "e")))
(DTypeSig false "inferStmtAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "DoStmt") (TyCon "TcEnv"))))
(DFunDef false "inferStmtAt" ((PVar "env") (PCon "DoExpr" (PVar "e"))) (EBlock (DoLet false false (PVar "oblN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls"))) (DoLet false false (PVar "t") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkStmtNotDiscarded") (EFieldAccess (EVar "env") "teDyn")) (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls")) (EVar "oblN0"))) (EVar "t")) (EVar "e"))) (DoExpr (EVar "env"))))
(DFunDef false "inferStmtAt" ((PVar "env") (PCon "DoLet" PWild (PCon "True") (PCon "PVar" (PVar "x") (PVar "xloc") (PVar "bid")) (PVar "e") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "blockRecLet") (EVar "env")) (EVar "x")) (EApp (EVar "Some") (EVar "xloc"))) (EVar "bid")) (EVar "e")))
(DFunDef false "inferStmtAt" ((PVar "env") (PCon "DoLet" PWild PWild (PVar "pat") (PVar "e") PWild)) (EApp (EApp (EApp (EVar "blockLet") (EVar "env")) (EVar "pat")) (EVar "e")))
(DFunDef false "inferStmtAt" ((PVar "env") (PCon "DoAssign" (PVar "x") (PVar "e"))) (EApp (EApp (EApp (EVar "extendLocalVar") (EVar "env")) (EVar "x")) (EApp (EVar "monoScheme") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e")))))
(DFunDef false "inferStmtAt" ((PVar "env") (PCon "DoBind" (PVar "pat") (PVar "e"))) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))) (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "TBindOutsideDo")) (EVar "bindOutsideDoMsg"))) (DoLet false false (PVar "lits") (EApp (EApp (EVar "takePatLits") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPat") (EVar "env")) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "bindPat") (EVar "env")) (EVar "pat")) (EApp (EVar "fst") (EVar "pr"))) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EVar "settlePatLits") (EFieldAccess (EVar "env") "teDyn")) (EApp (EVar "patLoc") (EVar "pat"))) (EVar "lits"))) (DoExpr (EApp (EApp (EApp (EVar "extendPatVars") (EVar "env")) (EListLit (EVar "pat"))) (EApp (EVar "snd") (EVar "pr"))))))
(DTypeSig false "checkStmtNotDiscarded" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyCon "Mono") (TyFun (TyCon "Expr") (TyCon "Unit"))))))
(DFunDef false "checkStmtNotDiscarded" ((PVar "dyn") (PVar "stmtObls") (PVar "t") (PVar "e")) (EIf (EApp (EApp (EVar "isInPlaceIndexAssign") (EVar "t")) (EVar "e")) (ELit LUnit) (EIf (EVar "otherwise") (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TCon" (PLit (LString "Unit")) PWild) () (ELit LUnit)) (arm (PCon "TVar" (PVar "cell")) () (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Unbound" (PVar "id") PWild) () (EIf (EApp (EApp (EVar "containsI") (EVar "id")) (EApp (EVar "numConstrainedIds") (EVar "stmtObls"))) (EApp (EApp (EApp (EVar "pushDiscardedValueDesc") (EFieldAccess (EVar "dyn") "dcModule")) (ELit (LString "a number"))) (EVar "e")) (EIf (EApp (EVar "isSetIndexMethod") (EVar "e")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "indexDiscardsHeld")) (EBinOp "::" (ETuple (EVar "t") (EFieldAccess (EVar "dyn") "dcModule") (EVar "e")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "indexDiscardsHeld") "value"))) (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "t")) (EApp (EVar "tconBuiltin") (ELit (LString "Unit"))))))) (arm (PCon "Link" PWild) () (EApp (EVar "panic") (ELit (LString "checkStmtNotDiscarded: normalize left a Link")))))) (arm (PVar "nt") () (EApp (EApp (EApp (EVar "pushDiscardedValueError") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "nt")) (EVar "e")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "settleIndexDiscards" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyCon "Unit"))))
(DFunDef false "settleIndexDiscards" ((PVar "mctx") (PVar "final")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "indexDiscardsHeld") "value") (arm (PList) () (ELit LUnit)) (arm (PVar "held") () (EBlock (DoLet false false (PTuple (PVar "due") (PVar "kept")) (EApp (EApp (EVar "partition") (ELam ((PTuple (PVar "container") PWild PWild)) (EBinOp "||" (EVar "final") (EApp (EVar "isSome") (EApp (EVar "headTyconMono") (EApp (EVar "normalize") (EVar "container"))))))) (EVar "held"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "indexDiscardsHeld")) (EVar "kept"))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "judgeIndexDiscard")) (EApp (EVar "reverseL") (EVar "due"))))))))
(DTypeSig false "judgeIndexDiscard" (TyFun (TyTuple (TyCon "Mono") (TyCon "ModuleCtx") (TyCon "Expr")) (TyCon "Unit")))
(DFunDef false "judgeIndexDiscard" ((PTuple (PVar "container") (PVar "at") (PVar "e"))) (EMatch (EApp (EVar "normalize") (EVar "container")) (arm (PCon "TCon" (PLit (LString "Unit")) PWild) () (ELit LUnit)) (arm (PVar "nt") () (EIf (EApp (EVar "not") (EApp (EApp (EVar "isInPlaceIndexAssign") (EVar "nt")) (EVar "e"))) (EApp (EApp (EApp (EVar "pushDiscardedValueError") (EVar "at")) (EVar "nt")) (EVar "e")) (ELit LUnit)))))
(DTypeSig false "isInPlaceIndexAssign" (TyFun (TyCon "Mono") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "isInPlaceIndexAssign" ((PVar "t") (PVar "e")) (EBinOp "&&" (EApp (EVar "isSetIndexMethod") (EVar "e")) (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "headTyconMono") (EVar "t"))))) (EVar "inPlaceIndexMutTypes"))))
(DTypeSig false "inPlaceIndexMutTypes" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "HeadKey"))))
(DFunDef false "inPlaceIndexMutTypes" () (EListLit (EApp (EVar "Some") (EApp (EApp (EVar "headKeyOfCon") (EVar "OriginBuiltin")) (ELit (LString "Array")))) (EApp (EVar "Some") (EApp (EApp (EVar "headKeyOfCon") (EApp (EVar "OriginModule") (ELit (LString "vector")))) (ELit (LString "Vector"))))))
(DTypeSig false "isSetIndexMethod" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isSetIndexMethod" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "isSetIndexMethod") (EVar "e")))
(DFunDef false "isSetIndexMethod" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "isSetIndexMethod") (EVar "e")))
(DFunDef false "isSetIndexMethod" ((PCon "EAnnot" (PVar "e") PWild)) (EApp (EVar "isSetIndexMethod") (EVar "e")))
(DFunDef false "isSetIndexMethod" ((PCon "EApp" (PVar "f") PWild)) (EApp (EVar "isSetIndexMethod") (EVar "f")))
(DFunDef false "isSetIndexMethod" ((PCon "EMethodRef" (PVar "n"))) (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "setIndex"))) (EVar "n")))
(DFunDef false "isSetIndexMethod" ((PCon "EMethodAt" (PVar "n") PWild PWild)) (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "setIndex"))) (EVar "n")))
(DFunDef false "isSetIndexMethod" ((PCon "EVar" (PVar "n"))) (EBinOp "==" (EVar "n") (EApp (EVar "preludeQualified") (ELit (LString "setIndex")))))
(DFunDef false "isSetIndexMethod" ((PCon "ERef" (PVar "n") PWild)) (EBinOp "==" (EVar "n") (EApp (EVar "preludeQualified") (ELit (LString "setIndex")))))
(DFunDef false "isSetIndexMethod" ((PCon "EVarAt" (PVar "n") PWild)) (EBinOp "==" (EVar "n") (EApp (EVar "preludeQualified") (ELit (LString "setIndex")))))
(DFunDef false "isSetIndexMethod" (PWild) (EVar "False"))
(DTypeSig false "pushDiscardedValueError" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Expr") (TyCon "Unit")))))
(DFunDef false "pushDiscardedValueError" ((PVar "mctx") (PVar "nt") (PVar "e")) (EBlock (DoLet false false (PTuple (PVar "help") (PVar "fix")) (EMatch (EApp (EVar "headTyconNameMono") (EVar "nt")) (arm (PCon "Some" (PLit (LString "Result"))) () (ETuple (ELit (LString "propagate the error, or name the discard with `bestEffort \"<reason>\"`")) (EVar "None"))) (arm (PCon "Some" (PLit (LString "Option"))) () (ETuple (ELit (LString "handle the `None` case, rather than discarding the value")) (EVar "None"))) (arm PWild () (EApp (EApp (EVar "otherDiscardHelp") (EVar "nt")) (EVar "e"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TDiscardedValue")) (EApp (EVar "exprSpanLoc") (EVar "e"))) (EApp (EVar "discardedValueMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppTypeHere") (EVar "mctx")) (EVar "nt")))) (ELit (LString "`"))))) (EVar "help")) (EVar "fix")))))
(DTypeSig false "otherDiscardHelp" (TyFun (TyCon "Mono") (TyFun (TyCon "Expr") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String")))))))
(DFunDef false "otherDiscardHelp" ((PVar "nt") (PVar "e")) (EIf (EApp (EVar "isTestExpectation") (EVar "nt")) (ETuple (ELit (LString "a test has one expectation, its value, so this check would be skipped; combine the checks with `expectAll [...]`")) (EVar "None")) (EIf (EBinOp "&&" (EApp (EVar "isSetIndexMethod") (EVar "e")) (EApp (EVar "isNone") (EApp (EVar "headTyconMono") (EVar "nt")))) (ETuple (ELit (LString "the container's type is not known here, and assigning to an index of one that is not changed in place loses the update; annotate it, as in `(c : Array Int)`")) (EVar "None")) (EIf (EApp (EVar "isSetIndexMethod") (EVar "e")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "assigning to an index returns the updated `")) (EApp (EVar "$core.display") (EApp (EVar "ppMono") (EVar "nt")))) (ELit (LString "`; bind it, as in `let updated = c[k] := v`"))) (EVar "None")) (EIf (EBinOp "==" (EApp (EVar "ppMono") (EVar "nt")) (ELit (LString "List Unit"))) (ETuple (ELit (LString "to run a function on each element for its effect, write `each f xs`, which has type Unit")) (EVar "None")) (EIf (EVar "otherwise") (ETuple (ELit (LString "bind it with `let _ = ...` if dropping the value is intentional")) (EApp (EVar "discardedValueFix") (EApp (EVar "exprLoc") (EVar "e")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "isTestExpectation" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "isTestExpectation" ((PVar "t")) (EMatch (EApp (EVar "headMonoNode") (EVar "t")) (arm (PCon "TCon" (PLit (LString "Expectation")) (PCon "OriginModule" (PLit (LString "test")))) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "pushDiscardedValueDesc" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Unit")))))
(DFunDef false "pushDiscardedValueDesc" ((PVar "mctx") (PVar "desc") (PVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TDiscardedValue")) (EApp (EVar "exprSpanLoc") (EVar "e"))) (EApp (EVar "discardedValueMsg") (EVar "desc"))) (ELit (LString "bind it with `let _ = ...` if dropping the value is intentional"))) (EApp (EVar "discardedValueFix") (EApp (EVar "exprLoc") (EVar "e")))))
(DTypeSig false "blockRecLet" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "BinderId") (TyFun (TyCon "Expr") (TyCon "TcEnv")))))))
(DFunDef false "blockRecLet" ((PVar "env") (PVar "x") (PVar "xloc") (PVar "bid") (PVar "e")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "checkRecBindNonFunction") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "enterLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "oblN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls"))) (DoLet false false (PVar "callN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "obls"))) (DoLet false false (PVar "dictN0") (EApp (EApp (EVar "goalsMark") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (ELit LUnit))) (DoLet false false (PVar "lscope") (EApp (EApp (EVar "openLocalScopeIf") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x"))) (DoLet false false (PTuple (PVar "t1") (PVar "residuals")) (EApp (EApp (EApp (EVar "inferRecursiveValue") (EVar "env")) (EVar "x")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "closeLocalScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "lscope"))) (DoExpr (EApp (EApp (EVar "exitLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "sch") (EApp (EApp (EApp (EApp (EApp (EVar "genLocalBinding") (EFieldAccess (EVar "env") "teDyn")) (ERecordCreate "GoalMarks" ((fa "gmGoals" (EVar "dictN0")) (fa "gmObls" (EVar "oblN0")) (fa "gmCalls" (EVar "callN0"))))) (EApp (EApp (EVar "residualsOf") (ELit (LInt 0))) (EVar "residuals"))) (EVar "True")) (EVar "t1"))) (DoLet false false (PVar "context") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerLocalScheme") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EVar "sch")) (EVar "oblN0")) (EVar "callN0")) (EVar "dictN0"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordLocalBind") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EVar "xloc")) (EVar "bid")) (EVar "t1")) (EVar "context"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "registerLocalAbsIf") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EVar "lscope")) (EVar "sch")) (EApp (EApp (EApp (EVar "localAbsSlots") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "oblN0")) (EVar "callN0")))) (DoExpr (EApp (EApp (EApp (EVar "seedAlphaLets") (EApp (EApp (EApp (EVar "extendLocalVar") (EVar "env")) (EVar "x")) (EVar "sch"))) (EVar "x")) (EVar "e")))))
(DTypeSig false "inferEvaluated" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyCon "EffRow"))))))
(DFunDef false "inferEvaluated" ((PVar "env") (PVar "e")) (EBlock (DoLet false false (PVar "ambient") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "curEffect")) (DoLet false false (PVar "before") (EUnOp "!" (EVar "ambient"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ambient")) (EListLit))) (DoLet false false (PVar "t") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))) (DoLet false false (PVar "recorded") (EUnOp "!" (EVar "ambient"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ambient")) (EApp (EApp (EVar "prependRows") (EVar "recorded")) (EVar "before")))) (DoExpr (ETuple (EVar "t") (EVar "recorded")))))
(DTypeSig false "prependRows" (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyApp (TyCon "List") (TyCon "EffRow")))))
(DFunDef false "prependRows" ((PList) (PVar "rest")) (EVar "rest"))
(DFunDef false "prependRows" ((PCons (PVar "row") (PVar "rows")) (PVar "rest")) (EBinOp "::" (EVar "row") (EApp (EApp (EVar "prependRows") (EVar "rows")) (EVar "rest"))))
(DTypeSig false "blockLet" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "TcEnv")))))
(DFunDef false "blockLet" ((PVar "env") (PCon "PVar" (PVar "x") (PVar "xloc") (PVar "bid")) (PVar "e")) (EBlock (DoExpr (EApp (EApp (EVar "enterLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "beginEffectSummaryScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "oblN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls"))) (DoLet false false (PVar "callN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "obls"))) (DoLet false false (PVar "dictN0") (EApp (EApp (EVar "goalsMark") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (ELit LUnit))) (DoLet false false (PVar "lscope") (EApp (EApp (EVar "openLocalScopeIf") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x"))) (DoLet false false (PTuple (PVar "t") (PVar "evaluated")) (EApp (EApp (EVar "inferEvaluated") (EVar "env")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "closeLocalScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "lscope"))) (DoLet false false (PVar "residuals") (EApp (EApp (EApp (EVar "finishValueEffectsKeeping") (EFieldAccess (EVar "env") "teDyn")) (EVar "NumBoundaryOwnedMember")) (EListLit (ETuple (EApp (EApp (EVar "isNonexpansive") (EVar "env")) (EVar "e")) (EVar "t"))))) (DoExpr (EApp (EApp (EVar "exitLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "marks") (ERecordCreate "GoalMarks" ((fa "gmGoals" (EVar "dictN0")) (fa "gmObls" (EVar "oblN0")) (fa "gmCalls" (EVar "callN0"))))) (DoLet false false (PVar "sch") (EApp (EApp (EApp (EApp (EApp (EVar "genLocalBinding") (EFieldAccess (EVar "env") "teDyn")) (EVar "marks")) (EApp (EApp (EVar "residualsOf") (ELit (LInt 0))) (EVar "residuals"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "localIsValue") (EVar "env")) (EVar "marks")) (EVar "x")) (EVar "bid")) (EVar "t")) (EVar "evaluated")) (EListLit (EVar "e")))) (EVar "t"))) (DoLet false false (PVar "context") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerLocalScheme") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EVar "sch")) (EVar "oblN0")) (EVar "callN0")) (EVar "dictN0"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordLocalBind") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EApp (EVar "Some") (EVar "xloc"))) (EVar "bid")) (EVar "t")) (EVar "context"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "registerLocalAbsIf") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EVar "lscope")) (EVar "sch")) (EApp (EApp (EApp (EVar "localAbsSlots") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "oblN0")) (EVar "callN0")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "extendLocalLet") (EVar "env")) (EVar "x")) (EVar "sch")) (EVar "e")))))
(DFunDef false "blockLet" ((PVar "env") (PVar "pat") (PVar "e")) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))) (DoLet false false (PVar "lits") (EApp (EApp (EVar "takePatLits") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPat") (EVar "env")) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "bindPat") (EVar "env")) (EVar "pat")) (EApp (EVar "fst") (EVar "pr"))) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EVar "settlePatLits") (EFieldAccess (EVar "env") "teDyn")) (EApp (EVar "patLoc") (EVar "pat"))) (EVar "lits"))) (DoExpr (EApp (EApp (EApp (EVar "checkBinderPat") (EVar "env")) (EApp (EVar "fst") (EVar "pr"))) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EVar "extendPatVars") (EVar "env")) (EListLit (EVar "pat"))) (EApp (EVar "snd") (EVar "pr"))))))
(DTypeSig false "inferRecordCreate" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyCon "Mono"))))))
(DFunDef false "inferRecordCreate" ((PVar "env") (PVar "name") (PVar "org") (PVar "fields")) (EMatch (EApp (EApp (EApp (EVar "lookupHeadRecord") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "org")) (arm (PCon "None") () (EApp (EApp (EVar "unknownRecordFresh") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name"))) (arm (PCon "Some" (PVar "ri")) () (EApp (EApp (EApp (EApp (EVar "inferRecordCreateWith") (EVar "env")) (EVar "name")) (EVar "ri")) (EVar "fields")))))
(DTypeSig false "inferRecordCreateWith" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyCon "Mono"))))))
(DFunDef false "inferRecordCreateWith" ((PVar "env") (PVar "rname") (PVar "ri") (PVar "fields")) (EBlock (DoLet false false (PVar "sr") (EApp (EApp (EVar "instantiateRecordPacking") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "ri"))) (DoExpr (EApp (EApp (EApp (EVar "checkRepeatedFields") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "rname")) (EVar "fields"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkMissingFields") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "rname")) (EApp (EVar "recordFieldNames") (EVar "ri"))) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (EVar "fieldAssignNamePair")) (EVar "fields"))) (EVar "omEmpty")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyFieldAssignsIdx") (EVar "env")) (EVar "rname")) (EVar "ri")) (EApp (EVar "fst") (EVar "sr"))) (EVar "fields"))) (DoExpr (EApp (EVar "snd") (EVar "sr")))))
(DTypeSig false "unifyFieldAssignsIdx" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyFun (TyCon "RecordSubst") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyCon "Unit")))))))
(DFunDef false "unifyFieldAssignsIdx" ((PVar "env") (PVar "rname") (PVar "ri") (PVar "subst") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "FieldAssign" (PVar "fn") (PVar "val")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "unifyFieldAssignIdx") (EVar "env")) (EVar "rname")) (EVar "ri")) (EVar "subst")) (EVar "fn")) (EVar "val"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "unifyFieldAssignIdx" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyFun (TyCon "RecordSubst") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Unit"))))))))
(DFunDef false "unifyFieldAssignIdx" ((PVar "env") (PVar "rname") (PVar "ri") (PVar "subst") (PVar "fn") (PVar "val")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "flowFieldAssign") (EVar "env")) (EVar "rname")) (EVar "ri")) (EVar "subst")) (EVar "fn")) (EVar "val")) (EVar "None")))
(DTypeSig false "flowFieldAssign" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyFun (TyCon "RecordSubst") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyCon "Unit")))))))))
(DFunDef false "flowFieldAssign" ((PVar "env") (PVar "rname") (PVar "ri") (PVar "subst") (PVar "fn") (PVar "val") (PVar "known")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "fn")) (EApp (EVar "recordFieldMap") (EVar "ri"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "pushTypeError") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "TUnknownField")) (EApp (EApp (EVar "unknownFieldMsg") (EVar "fn")) (EVar "rname")))) (arm (PCon "Some" (PVar "fm")) () (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "val"))) (EVar "env"))) (DoLet false false (PVar "slot") (EApp (EApp (EApp (EVar "substRecordField") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "subst")) (EVar "fm"))) (DoLet false false (PVar "vt") (EMatch (EVar "known") (arm (PCon "Some" (PVar "t")) () (EVar "t")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "inferExpected") (EVar "at")) (EVar "val")) (EVar "slot"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "argumentIntoOrd") (EVar "True")) (EVar "at")) (EApp (EVar "Some") (EVar "val"))) (EVar "slot")) (EVar "vt")))))))
(DTypeSig false "inferFieldAccess" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Mono"))))))
(DFunDef false "inferFieldAccess" ((PVar "env") (PVar "e") (PVar "fname") (PVar "ev")) (EIf (EBinOp "==" (EVar "fname") (ELit (LString "value"))) (EApp (EApp (EApp (EVar "inferValueField") (EVar "env")) (EVar "e")) (EVar "ev")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "te") (EApp (EVar "normalize") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e")))) (DoExpr (EIf (EApp (EApp (EApp (EVar "fieldReadWaits") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "te")) (EVar "fname")) (EApp (EApp (EApp (EApp (EVar "holdFieldRead") (EVar "env")) (EVar "te")) (EVar "False")) (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EVar "readFieldOf") (EVar "env")) (EVar "t")) (EVar "fname")) (EVar "ev")))) (EApp (EApp (EApp (EApp (EVar "readFieldOf") (EVar "env")) (EVar "te")) (EVar "fname")) (EVar "ev"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "readFieldOf" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Mono"))))))
(DFunDef false "readFieldOf" ((PVar "env") (PVar "te") (PVar "fname") (PVar "ev")) (EMatch (EApp (EApp (EApp (EVar "resolveFieldRecord") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "te")) (EVar "fname")) (arm (PCon "None") () (EApp (EVar "reportedRead") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule"))) (arm (PCon "Some" (PTuple (PVar "rname") (PVar "ri"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EApp (EApp (EVar "siteHeadCell") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "ev"))) (EApp (EApp (EVar "stampedRecordHead") (EVar "rname")) (EVar "ri")))) (DoLet false false (PVar "ft") (EApp (EApp (EApp (EApp (EApp (EVar "inferFieldOfRecord") (EFieldAccess (EVar "env") "teDyn")) (EVar "te")) (EVar "rname")) (EVar "ri")) (EVar "fname"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fieldSelectionWellTyped") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "te")) (EVar "rname")) (EVar "ri")) (EVar "fname")) (EVar "ft")))))))
(DTypeSig false "reportedRead" (TyFun (TyCon "ModuleCtx") (TyCon "Mono")))
(DFunDef false "reportedRead" ((PVar "mctx")) (EBlock (DoLet false false (PVar "v") (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EVar "mctx")) (EVar "v")) (EVar "v"))) (DoExpr (EVar "v"))))
(DTypeSig false "holdFieldRead" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Mono") (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "Mono") (TyCon "Mono")) (TyCon "Mono"))))))
(DFunDef false "holdFieldRead" ((PVar "env") (PVar "te") (PVar "isValue") (PVar "read")) (EBlock (DoLet false false (PVar "result") (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "settle") (EApp (EApp (EVar "settledInBinding") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELam (PWild) (EApp (EApp (EApp (EVar "bindFrom") (EFieldAccess (EVar "env") "teDyn")) (EVar "result")) (EApp (EVar "read") (EApp (EVar "normalize") (EVar "te"))))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "fieldReadsHeld")) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "HeldFieldRead") (EVar "te")) (EListLit (EVar "result"))) (EVar "isValue")) (EVar "settle")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "fieldReadsHeld") "value")))) (DoExpr (EVar "result"))))
(DTypeSig false "settledInBinding" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "Unit") (TyCon "Unit")) (TyFun (TyCon "Unit") (TyCon "Unit")))))
(DFunDef false "settledInBinding" ((PVar "mctx") (PVar "settle")) (EBlock (DoLet false false (PVar "binding") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value")) (DoExpr (ELam (PWild) (EBlock (DoLet false false (PVar "later") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn")) (EVar "binding"))) (DoExpr (EApp (EVar "settle") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn")) (EVar "later"))))))))
(DTypeSig false "inferValueField" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "EvId") (TyCon "Mono")))))
(DFunDef false "inferValueField" ((PVar "env") (PVar "e") (PVar "ev")) (EBlock (DoLet false false (PVar "te") (EApp (EVar "normalize") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e")))) (DoExpr (EIf (EApp (EApp (EVar "valueReadWaits") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "te")) (EApp (EApp (EApp (EApp (EVar "holdFieldRead") (EVar "env")) (EVar "te")) (EVar "True")) (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "readValueOf") (EVar "env")) (EVar "t")) (EVar "ev")))) (EApp (EApp (EApp (EVar "readValueOf") (EVar "env")) (EVar "te")) (EVar "ev"))))))
(DTypeSig false "readValueOf" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Mono") (TyFun (TyCon "EvId") (TyCon "Mono")))))
(DFunDef false "readValueOf" ((PVar "env") (PVar "te") (PVar "ev")) (EIf (EApp (EApp (EApp (EVar "receiverDeclaresField") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "te")) (ELit (LString "value"))) (EApp (EApp (EApp (EApp (EVar "readFieldOf") (EVar "env")) (EVar "te")) (ELit (LString "value"))) (EVar "ev")) (EApp (EApp (EVar "refStored") (EFieldAccess (EVar "env") "teDyn")) (EVar "te"))))
(DTypeSig false "inferRecordUpdate" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyFun (TyCon "EvId") (TyCon "Mono"))))))
(DFunDef false "inferRecordUpdate" ((PVar "env") (PVar "base") (PVar "fields") (PVar "ev")) (EMatch (EApp (EVar "firstFieldName") (EVar "fields")) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "empty record update")))) (arm (PCon "Some" (PVar "fn")) () (EApp (EApp (EApp (EApp (EApp (EVar "inferRecordUpdateField") (EVar "env")) (EVar "base")) (EVar "fields")) (EVar "fn")) (EVar "ev")))))
(DTypeSig false "inferVariantUpdate" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyCon "Mono")))))))
(DFunDef false "inferVariantUpdate" ((PVar "env") (PVar "cname") (PVar "org") (PVar "base") (PVar "fields")) (EMatch (EApp (EApp (EApp (EVar "lookupHeadRecord") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "cname")) (EVar "org")) (arm (PCon "None") () (EApp (EApp (EVar "unknownRecordFresh") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "cname"))) (arm (PCon "Some" (PVar "ri")) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "baseName") (EApp (EVar "stripLocE") (EVar "base")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "variantUpdateBase") (EVar "env")) (EApp (EVar "exprSpanLoc") (EVar "base"))) (EVar "name")) (EVar "cname")) (EVar "org")) (EVar "ri")) (EVar "base")) (EVar "fields"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "inferRecordUpdateWith") (EVar "env")) (EVar "cname")) (EVar "base")) (EVar "fields")) (EVar "ri")))))))
(DTypeSig false "baseName" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "baseName" ((POr (PCon "EVar" (PVar "x")) (PCon "ERef" (PVar "x") PWild))) (EApp (EVar "writtenName") (EVar "x")))
(DFunDef false "baseName" ((POr (PCon "EDictAt" (PVar "x") PWild PWild) (PCon "EMethodAt" (PVar "x") PWild PWild))) (EApp (EVar "writtenName") (EApp (EVar "localSourceName") (EVar "x"))))
(DFunDef false "baseName" (PWild) (EVar "None"))
(DTypeSig false "writtenName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "writtenName" ((PVar "x")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "$"))) (EVar "x")) (arm (PList (PVar "written")) ((GBool (EBinOp "/=" (EVar "written") (ELit (LString ""))))) (EApp (EVar "Some") (EVar "written"))) (arm PWild () (EVar "None"))))
(DTypeSig false "inferRecordUpdateField" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Mono")))))))
(DFunDef false "inferRecordUpdateField" ((PVar "env") (PVar "base") (PVar "fields") (PVar "fn") (PVar "ev")) (EBlock (DoLet false false (PVar "bt") (EApp (EVar "normalize") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "base")))) (DoExpr (EIf (EApp (EApp (EApp (EVar "fieldReadWaits") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "bt")) (EVar "fn")) (EApp (EApp (EApp (EApp (EApp (EVar "holdRecordUpdate") (EVar "env")) (EVar "bt")) (EVar "fields")) (EVar "fn")) (EVar "ev")) (EMatch (EApp (EApp (EApp (EVar "resolveFieldRecord") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "bt")) (EVar "fn")) (arm (PCon "None") () (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (arm (PCon "Some" (PTuple (PVar "rname") (PVar "ri"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EApp (EApp (EVar "siteHeadCell") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "ev"))) (EApp (EApp (EVar "stampedRecordHead") (EVar "rname")) (EVar "ri")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "inferRecordUpdatePicked") (EVar "rname")) (EVar "bt")) (EVar "env")) (EVar "fields")) (EVar "ri"))))))))))
(DTypeSig false "holdRecordUpdate" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Mono")))))))
(DFunDef false "holdRecordUpdate" ((PVar "env") (PVar "bt") (PVar "fields") (PVar "fn") (PVar "ev")) (EBlock (DoLet false false (PVar "typed") (EApp (EApp (EMethodRef "map") (EApp (EVar "inferFieldAssign") (EVar "env"))) (EVar "fields"))) (DoLet false false (PVar "settle") (EApp (EApp (EVar "settledInBinding") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "settleRecordUpdate") (EVar "env")) (EApp (EVar "normalize") (EVar "bt"))) (EVar "typed")) (EVar "fn")) (EVar "ev"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "fieldReadsHeld")) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "HeldFieldRead") (EVar "bt")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "typed"))) (EVar "False")) (EVar "settle")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "fieldReadsHeld") "value")))) (DoExpr (EVar "bt"))))
(DTypeSig false "inferFieldAssign" (TyFun (TyCon "TcEnv") (TyFun (TyCon "FieldAssign") (TyTuple (TyCon "FieldAssign") (TyCon "Mono")))))
(DFunDef false "inferFieldAssign" ((PVar "env") (PCon "FieldAssign" (PVar "fn") (PVar "val"))) (ETuple (EApp (EApp (EVar "FieldAssign") (EVar "fn")) (EVar "val")) (EApp (EApp (EVar "infer") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "val"))) (EVar "env"))) (EVar "val"))))
(DTypeSig false "settleRecordUpdate" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "FieldAssign") (TyCon "Mono"))) (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Unit")))))))
(DFunDef false "settleRecordUpdate" ((PVar "env") (PVar "bt") (PVar "typed") (PVar "fn") (PVar "ev")) (EMatch (EApp (EApp (EApp (EVar "resolveFieldRecord") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "bt")) (EVar "fn")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PTuple (PVar "rname") (PVar "ri"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EApp (EApp (EVar "siteHeadCell") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "ev"))) (EApp (EApp (EVar "stampedRecordHead") (EVar "rname")) (EVar "ri")))) (DoLet false false (PVar "update") (EApp (EApp (EApp (EApp (EVar "instantiateRecordUpdate") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "rname")) (EVar "ri")) (EApp (EVar "assignedFieldNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "typed"))))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EVar "bt")) (EFieldAccess (EVar "update") "ruBase"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "recordUpdateWellTyped") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "bt")) (EVar "rname")) (EVar "ri")) (EVar "fn"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EVar "bt")) (EFieldAccess (EVar "update") "ruResult"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EApp (EVar "flowTypedAssign") (EVar "env")) (EVar "rname")) (EVar "ri")) (EFieldAccess (EVar "update") "ruFields"))) (EVar "typed")))))))
(DTypeSig false "flowTypedAssign" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyFun (TyCon "RecordSubst") (TyFun (TyTuple (TyCon "FieldAssign") (TyCon "Mono")) (TyCon "Unit")))))))
(DFunDef false "flowTypedAssign" ((PVar "env") (PVar "rname") (PVar "ri") (PVar "subst") (PTuple (PCon "FieldAssign" (PVar "fn") (PVar "val")) (PVar "vt"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "flowFieldAssign") (EVar "env")) (EVar "rname")) (EVar "ri")) (EVar "subst")) (EVar "fn")) (EVar "val")) (EApp (EVar "Some") (EVar "vt"))))
(DTypeSig false "inferRecordUpdatePicked" (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyFun (TyCon "RecordInfo") (TyCon "Mono")))))))
(DFunDef false "inferRecordUpdatePicked" ((PVar "rname") (PVar "bt") (PVar "env") (PVar "fields") (PVar "ri")) (EBlock (DoLet false false (PVar "update") (EApp (EApp (EApp (EApp (EVar "instantiateRecordUpdate") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "rname")) (EVar "ri")) (EApp (EVar "assignedFieldNames") (EVar "fields")))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EVar "bt")) (EFieldAccess (EVar "update") "ruBase"))) (DoExpr (EMatch (EApp (EVar "firstFieldName") (EVar "fields")) (arm (PCon "Some" (PVar "fn")) () (EApp (EApp (EApp (EApp (EApp (EVar "recordUpdateWellTyped") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "bt")) (EVar "rname")) (EVar "ri")) (EVar "fn"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyFieldAssignsIdx") (EVar "env")) (EVar "rname")) (EVar "ri")) (EFieldAccess (EVar "update") "ruFields")) (EVar "fields"))) (DoExpr (EFieldAccess (EVar "update") "ruResult"))))
(DTypeSig false "inferRecordUpdateWith" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyFun (TyCon "RecordInfo") (TyCon "Mono")))))))
(DFunDef false "inferRecordUpdateWith" ((PVar "env") (PVar "rname") (PVar "base") (PVar "fields") (PVar "ri")) (EBlock (DoLet false false (PVar "update") (EApp (EApp (EApp (EApp (EVar "instantiateRecordUpdate") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "rname")) (EVar "ri")) (EApp (EVar "assignedFieldNames") (EVar "fields")))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "base"))) (EFieldAccess (EVar "update") "ruBase"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyFieldAssignsIdx") (EVar "env")) (EVar "rname")) (EVar "ri")) (EFieldAccess (EVar "update") "ruFields")) (EVar "fields"))) (DoExpr (EFieldAccess (EVar "update") "ruResult"))))
(DTypeSig false "inferBinopE" (TyFun (TyCon "TcEnv") (TyFun (TyCon "EvId") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Mono")))))))
(DFunDef false "inferBinopE" ((PVar "env") (PVar "ev") (PVar "op") (PVar "l") (PVar "r")) (EBlock (DoLet false false (PVar "dref") (EApp (EApp (EVar "siteRouteCell") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "ev"))) (DoLet false false (PVar "lt") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "l"))) (DoLet false false (PVar "rt") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "binopOf") (EVar "env")) (EVar "ev")) (EVar "op")) (EVar "l")) (EVar "r")) (EVar "dref")) (EMethodRef "lt")) (EVar "rt")))))
(DTypeSig false "binopOf" (TyFun (TyCon "TcEnv") (TyFun (TyCon "EvId") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "Ref") (TyCon "Route")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono"))))))))))
(DFunDef false "binopOf" ((PVar "env") (PVar "ev") (PVar "op") (PVar "l") (PVar "r") (PVar "dref") (PVar "lt") (PVar "rt")) (EBlock (DoLet false false (PVar "span") (EApp (EApp (EVar "binopSpanLoc") (EVar "l")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "noteChainedOp") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "span")) (EVar "l"))) (DoLet false false (PVar "at") (EApp (EApp (EVar "envAtIfSome") (EVar "span")) (EVar "env"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "recordBinopGoals") (EFieldAccess (EFieldAccess (EVar "at") "teDyn") "dcModule")) (EVar "ev")) (EVar "op")) (EVar "dref")) (EMethodRef "lt"))) (DoExpr (EIf (EBinOp "==" (EVar "op") (ELit (LString "|>"))) (EApp (EApp (EApp (EApp (EApp (EVar "pipeOp") (EVar "at")) (EVar "l")) (EVar "r")) (EMethodRef "lt")) (EVar "rt")) (EBlock (DoLet false false (PVar "passed") (EApp (EApp (EApp (EApp (EApp (EVar "composedSlot") (EVar "op")) (EVar "l")) (EVar "r")) (EMethodRef "lt")) (EVar "rt"))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EApp (EVar "inferBinop") (EFieldAccess (EVar "at") "teDyn")) (EVar "op")) (EMethodRef "lt")) (EVar "rt"))) (DoExpr (EIf (EBinOp "==" (EVar "op") (ELit (LString "::"))) (EApp (EApp (EApp (EApp (EVar "storedAtHead") (EVar "at")) (EVar "l")) (EMethodRef "lt")) (EVar "result")) (ELit LUnit))) (DoExpr (EMatch (EVar "passed") (arm (PCon "Some" (PTuple (PVar "first") (PVar "firstType") (PVar "slot"))) () (EApp (EApp (EApp (EApp (EVar "resultStoredAt") (EVar "at")) (EVar "first")) (EVar "firstType")) (EVar "slot"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString ">>"))) (EBinOp "==" (EVar "op") (ELit (LString "<<")))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "composedCallAt") (EVar "at")) (EVar "l")) (EMethodRef "lt"))) (DoExpr (EApp (EApp (EApp (EVar "composedCallAt") (EVar "at")) (EVar "r")) (EVar "rt"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordCompositionFileBound") (EFieldAccess (EFieldAccess (EVar "at") "teDyn") "dcModule")) (EApp (EApp (EApp (EApp (EVar "EBinOp") (EVar "op")) (EVar "l")) (EVar "r")) (EApp (EApp (EVar "OpPlace") (EVar "noDeclLoc")) (EVar "ev")))) (EListLit (EMethodRef "lt") (EVar "rt"))) (EVar "result")))) (ELit LUnit))) (DoExpr (EVar "result")))))))
(DTypeSig false "composedCallAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "composedCallAt" ((PVar "env") (PVar "operand") (PVar "ty")) (EMatch (EApp (EVar "normalize") (EVar "ty")) (arm (PCon "TFun" PWild (PVar "row") PWild) ((GBool (EApp (EVar "rowMayBoundCall") (EVar "row")))) (EApp (EApp (EApp (EApp (EApp (EVar "recordCallFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "False")) (EVar "None")) (EVar "operand")) (EVar "row"))) (arm PWild () (ELit LUnit))))
(DTypeSig false "composedSlot" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyTuple (TyCon "Expr") (TyCon "Mono") (TyCon "Mono")))))))))
(DFunDef false "composedSlot" ((PLit (LString ">>")) (PVar "g") PWild (PVar "gt") (PVar "ht")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "slot")) (ETuple (EVar "g") (EMethodRef "gt") (EVar "slot")))) (EApp (EVar "parameterOf") (EVar "ht"))))
(DFunDef false "composedSlot" ((PLit (LString "<<")) PWild (PVar "g") (PVar "ht") (PVar "gt")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "slot")) (ETuple (EVar "g") (EMethodRef "gt") (EVar "slot")))) (EApp (EVar "parameterOf") (EVar "ht"))))
(DFunDef false "composedSlot" (PWild PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "parameterOf" (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Mono"))))
(DFunDef false "parameterOf" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" (PVar "dom") PWild PWild) () (EApp (EVar "Some") (EVar "dom"))) (arm PWild () (EVar "None"))))
(DTypeSig false "resultStoredAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "resultStoredAt" ((PVar "env") (PVar "first") (PVar "firstType") (PVar "slot")) (EMatch (EApp (EVar "normalize") (EVar "firstType")) (arm (PCon "TFun" (PVar "dom") (PVar "row") PWild) () (EApp (EApp (EApp (EApp (EVar "recordValueFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "first")) (EApp (EApp (EApp (EVar "TFun") (EVar "dom")) (EVar "row")) (EVar "slot"))) (EVar "firstType"))) (arm PWild () (ELit LUnit))))
(DTypeSig false "storedAtHead" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "storedAtHead" ((PVar "env") (PVar "headExpr") (PVar "headType") (PVar "list")) (EMatch (EApp (EVar "normalize") (EVar "list")) (arm (PCon "TApp" PWild (PVar "elem")) () (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EListLit (ETuple (EVar "headExpr") (EVar "headType")))) (EDictApp "elem"))) (arm PWild () (ELit LUnit))))
(DTypeSig false "noteChainedOp" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyCon "Unit")))))
(DFunDef false "noteChainedOp" ((PVar "mctx") (PCon "Some" (PVar "at")) (PCon "EBinOp" PWild (PVar "l") (PVar "r") PWild)) (EApp (EApp (EDictApp "each") (ELam ((PVar "before")) (EApp (EApp (EApp (EVar "noteExprPart") (EVar "mctx")) (EVar "at")) (EApp (EApp (EVar "wholeExprOf") (EVar "mctx")) (EVar "before"))))) (EApp (EApp (EVar "binopSpanLoc") (EVar "l")) (EVar "r"))))
(DFunDef false "noteChainedOp" (PWild PWild PWild) (ELit LUnit))
(DTypeSig false "binopSpanLoc" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "binopSpanLoc" ((PVar "l") (PVar "r")) (EMatch (ETuple (EApp (EVar "operandSpan") (EVar "l")) (EApp (EVar "operandSpan") (EVar "r"))) (arm (PTuple (PCon "Some" (PCon "Loc" (PVar "f") (PVar "sl") (PVar "sc") PWild PWild)) (PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec")))) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")))) (arm (PTuple (PCon "Some" (PVar "ll")) (PCon "None")) () (EApp (EVar "Some") (EVar "ll"))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "rr"))) () (EApp (EVar "Some") (EVar "rr"))) (arm (PTuple (PCon "None") (PCon "None")) () (EVar "None"))))
(DTypeSig false "operandSpan" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "operandSpan" ((PAs "e" (PCon "EApp" PWild PWild))) (EApp (EVar "exprSpanLoc") (EVar "e")))
(DFunDef false "operandSpan" ((PVar "e")) (EApp (EVar "exprLoc") (EVar "e")))
(DTypeSig false "unopSpanLoc" (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "unopSpanLoc" ((PVar "at") (PVar "e")) (EIf (EBinOp "==" (EVar "at") (EVar "noDeclLoc")) (EApp (EVar "exprSpanLoc") (EVar "e")) (EIf (EVar "otherwise") (EApp (EVar "joinLocs") (EBinOp "::" (EVar "at") (EApp (EMethodRef "toList") (EApp (EVar "exprSpanLoc") (EVar "e"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "inferUnopE" (TyFun (TyCon "TcEnv") (TyFun (TyCon "EvId") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Mono"))))))
(DFunDef false "inferUnopE" ((PVar "env") (PVar "ev") (PVar "op") (PVar "e")) (EBlock (DoLet false false (PVar "dref") (EApp (EApp (EVar "siteRouteCell") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "ev"))) (DoLet false false (PVar "t") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "recordUnopSite") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "ev")) (EVar "op")) (EVar "dref")) (EVar "t"))) (DoExpr (EIf (EBinOp "==" (EVar "op") (ELit (LString "-"))) (EApp (EApp (EApp (EVar "recordNegatedLitRange") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "t")) (EVar "e")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "inferUnop") (EFieldAccess (EVar "env") "teDyn")) (EVar "op")) (EVar "t")))))
(DTypeSig false "inferBinop" (TyFun (TyCon "DynCtx") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "+")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "numArithOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "-")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "numArithOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "*")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "numArithOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "/")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "numArithOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "%")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "numArithOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "++")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "appendOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "==")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "eqCompareOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "/=")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "eqCompareOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "<")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "ordCompareOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString ">")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "ordCompareOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "<=")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "ordCompareOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString ">=")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "ordCompareOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "&&")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "boolOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "||")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "boolOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "::")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EVar "consOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString ">>")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EApp (EVar "composeOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")) (EVar "False")))
(DFunDef false "inferBinop" ((PVar "dyn") (PLit (LString "<<")) (PVar "lt") (PVar "rt")) (EApp (EApp (EApp (EApp (EVar "composeOp") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")) (EVar "True")))
(DFunDef false "inferBinop" ((PVar "_dyn") (PVar "op") PWild PWild) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "typecheck: unsupported operator ")) (EVar "op"))))
(DTypeSig false "appendOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "appendOp" ((PVar "dyn") (PVar "lt") (PVar "rt")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "noteNumlitCtx") (EFieldAccess (EVar "dyn") "dcModule")) (EMethodRef "lt")) (EVar "rt")) (EVar "JoinAppend"))) (DoLet false false (PVar "operands") (ERecordUpdate (EVar "dyn") ((fa "dcJoin" (EApp (EVar "Some") (EVar "JoinAppend")))))) (DoLet false false (PVar "slot") (EApp (EApp (EApp (EVar "operandSlot") (EVar "operands")) (EApp (EVar "peelQual") (EMethodRef "lt"))) (EVar "rt"))) (DoExpr (EApp (EApp (EApp (EVar "recordIfaceObligation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "BSemigroup")) (EVar "slot"))) (DoExpr (EVar "slot"))))
(DTypeSig false "numArithOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "numArithOp" ((PVar "dyn") (PVar "lt") (PVar "rt")) (EBlock (DoExpr (EApp (EApp (EVar "markNumlitOpTaint") (EFieldAccess (EVar "dyn") "dcModule")) (EMethodRef "lt"))) (DoExpr (EApp (EApp (EVar "markNumlitOpTaint") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "rt"))) (DoLet false false (PVar "slot") (EApp (EApp (EApp (EVar "operandSlot") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt"))) (DoExpr (EApp (EApp (EApp (EVar "recordIfaceObligation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "BNum")) (EVar "slot"))) (DoExpr (EVar "slot"))))
(DTypeSig false "wideFitsI64" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "Bool")))))
(DFunDef false "wideFitsI64" ((PVar "hi") (PVar "lo") (PVar "negated")) (EBinOp "||" (EBinOp "<" (EVar "hi") (ELit (LInt 2147483648))) (EBinOp "&&" (EBinOp "&&" (EVar "negated") (EBinOp "==" (EVar "hi") (ELit (LInt 2147483648)))) (EBinOp "==" (EVar "lo") (ELit (LInt 0))))))
(DTypeSig true "checkWideLiterals" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "String") (TyCon "Int") (TyCon "Int") (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyCon "Unit"))))
(DFunDef false "checkWideLiterals" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "checkWideLiterals" ((PVar "mctx") (PCons (PTuple (PVar "m") (PVar "lx") (PVar "hi") (PVar "lo") (PVar "negated") (PVar "loc")) (PVar "rest"))) (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (DoLet false false (PVar "shown") (EIf (EVar "negated") (EBinOp "++" (ELit (LString "-")) (EVar "lx")) (EVar "lx"))) (DoLet false false (PVar "pow62") (EBinOp "&&" (EBinOp "==" (EVar "hi") (ELit (LInt 1073741824))) (EBinOp "==" (EVar "lo") (ELit (LInt 0))))) (DoExpr (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TCon" (PLit (LString "Int")) PWild) ((GBool (EBinOp "&&" (EVar "pow62") (EApp (EVar "not") (EVar "negated"))))) (EApp (EApp (EVar "recordTypeError") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "LIntOverflow")) (ELit (LInt 1))) (EVar "at")) (EVar "intMinLiteralMsg")) (EApp (EVar "Some") (EVar "intMinLiteralHelp"))) (EVar "None")) (EVar "TcAlone")))) (arm (PCon "TCon" (PLit (LString "Int")) PWild) ((GBool (EBinOp "&&" (EVar "pow62") (EVar "negated")))) (EApp (EApp (EVar "recordTypeError") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "LIntOverflow")) (ELit (LInt 1))) (EVar "at")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "integer literal `-(")) (EApp (EVar "$core.display") (EVar "lx"))) (ELit (LString ")` is not accepted at `Int`; write `"))) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString "` instead")))) (EVar "None")) (EVar "None")) (EVar "TcAlone")))) (arm (PCon "TCon" (PVar "tag") PWild) ((GBool (EApp (EVar "isU64Head") (EVar "tag")))) (EIf (EVar "negated") (EApp (EApp (EVar "recordTypeError") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "LIntOverflow")) (ELit (LInt 1))) (EVar "at")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "integer literal ")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString " does not fit U64 ("))) (EApp (EVar "$core.display") (EVar "u64RangeText"))) (ELit (LString ")")))) (EVar "None")) (EVar "None")) (EVar "TcAlone"))) (ELit LUnit))) (arm (PCon "TCon" (PVar "tag") PWild) ((GBool (EApp (EVar "isI64Head") (EVar "tag")))) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "wideFitsI64") (EVar "hi")) (EVar "lo")) (EVar "negated"))) (EApp (EApp (EVar "recordTypeError") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "LIntOverflow")) (ELit (LInt 1))) (EVar "at")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "integer literal ")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString " does not fit I64 ("))) (EApp (EVar "$core.display") (EVar "i64RangeText"))) (ELit (LString ")")))) (EVar "None")) (EVar "None")) (EVar "TcAlone"))) (ELit LUnit))) (arm (PCon "TCon" (PVar "tag") PWild) () (EApp (EApp (EVar "recordTypeError") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "LIntOverflow")) (ELit (LInt 1))) (EVar "at")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "integer literal ")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString " does not fit "))) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString "")))) (EApp (EVar "Some") (ELit (LString "only a `U64` or an `I64` holds a literal above 2^62")))) (EVar "None")) (EVar "TcAlone")))) (arm PWild () (EApp (EApp (EVar "recordTypeError") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "LIntOverflow")) (ELit (LInt 1))) (EVar "at")) (EBinOp "++" (EBinOp "++" (ELit (LString "integer literal ")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString " fits only `U64` or `I64`, and its type here is undetermined")))) (EApp (EVar "Some") (EApp (EApp (EVar "wideAnnotateHelp") (EVar "shown")) (EVar "negated")))) (EVar "None")) (EVar "TcAlone")))))) (DoExpr (EApp (EApp (EVar "checkWideLiterals") (EVar "mctx")) (EVar "rest")))))
(DTypeSig true "checkFixedWidthLiterals" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyCon "Unit"))))
(DFunDef false "checkFixedWidthLiterals" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "checkFixedWidthLiterals" ((PVar "mctx") (PCons (PTuple (PVar "m") (PVar "n") (PVar "loc")) (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TCon" (PVar "tag") PWild) () (EMatch (EApp (EVar "taggedFixedRange") (EVar "tag")) (arm (PCon "Some" (PTuple (PVar "lo") (PVar "hi"))) () (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (EVar "lo")) (EBinOp ">" (EVar "n") (EVar "hi"))) (EApp (EApp (EVar "recordTypeError") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "LIntOverflow")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "integer literal ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " does not fit "))) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString ".."))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString ")")))) (EVar "None")) (EVar "None")) (EVar "TcAlone"))) (ELit LUnit))) (arm (PCon "None") () (EIf (EBinOp "&&" (EApp (EVar "isU64Head") (EVar "tag")) (EBinOp "<" (EVar "n") (ELit (LInt 0)))) (EApp (EApp (EVar "recordTypeError") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "LIntOverflow")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "integer literal ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " does not fit U64 ("))) (EApp (EVar "$core.display") (EVar "u64RangeText"))) (ELit (LString ")")))) (EVar "None")) (EVar "None")) (EVar "TcAlone"))) (ELit LUnit))))) (arm PWild () (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "checkFixedWidthLiterals") (EVar "mctx")) (EVar "rest")))))
(DTypeSig false "eqCompareOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "eqCompareOp" ((PVar "dyn") (PVar "lt") (PVar "rt")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordIfaceObligation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "BEq")) (EApp (EApp (EApp (EVar "operandSlot") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))) (DoExpr (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))))
(DTypeSig false "ordCompareOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "ordCompareOp" ((PVar "dyn") (PVar "lt") (PVar "rt")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordIfaceObligation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "BOrd")) (EApp (EApp (EApp (EVar "operandSlot") (EVar "dyn")) (EMethodRef "lt")) (EVar "rt")))) (DoExpr (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))))
(DTypeSig false "boolOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "boolOp" ((PVar "dyn") (PVar "lt") (PVar "rt")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EMethodRef "lt")) (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "rt")) (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))) (DoExpr (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))))
(DTypeSig false "consOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "consOp" ((PVar "dyn") (PVar "lt") (PVar "rt")) (EBlock (DoLet false false (PVar "tailElem") (EApp (EApp (EVar "freshVar") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "noteNumlitCtx") (EFieldAccess (EVar "dyn") "dcModule")) (EMethodRef "lt")) (EVar "rt")) (EVar "JoinCons"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "rt")) (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "List")))) (EVar "tailElem")))) (DoExpr (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "List")))) (EApp (EApp (EApp (EVar "joinValueTypes") (EVar "dyn")) (EVar "JoinCons")) (EListLit (ETuple (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc") (EMethodRef "lt")) (ETuple (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc") (EVar "tailElem"))))))))
(DTypeSig false "pipeOp" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))))
(DFunDef false "pipeOp" ((PVar "env") (PVar "l") (PVar "r") (PVar "lt") (PVar "rt")) (EBlock (DoLet false false (PVar "res") (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "eff") (EApp (EApp (EApp (EApp (EApp (EVar "applicationRow") (EVar "env")) (EApp (EApp (EVar "EApp") (EVar "r")) (EVar "l"))) (EVar "rt")) (EMethodRef "lt")) (EVar "res"))) (DoExpr (EApp (EApp (EApp (EVar "performEffect") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "curEffect")) (EVar "eff"))) (DoExpr (EApp (EApp (EVar "notePerformSite") (EVar "env")) (EVar "eff"))) (DoExpr (EVar "res"))))
(DTypeSig false "composeOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "Bool") (TyCon "Mono"))))))
(DFunDef false "composeOp" ((PVar "dyn") (PVar "gt") (PVar "ht") (PCon "False")) (EBlock (DoLet false false (PTuple (PVar "a") (PVar "first") (PVar "b")) (EApp (EApp (EVar "calleeArrow") (EVar "dyn")) (EMethodRef "gt"))) (DoLet false false (PVar "c") (EApp (EApp (EVar "freshVar") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "second") (EApp (EApp (EApp (EApp (EVar "applicationRowTyped") (EVar "dyn")) (EVar "ht")) (EVar "b")) (EVar "c"))) (DoExpr (EApp (EApp (EApp (EVar "TFun") (EVar "a")) (EApp (EApp (EApp (EVar "joinRows") (EApp (EVar "joinCellOf") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph"))) (EVar "first")) (EVar "second"))) (EVar "c")))))
(DFunDef false "composeOp" ((PVar "dyn") (PVar "gt") (PVar "ht") (PCon "True")) (EApp (EApp (EApp (EApp (EVar "composeOp") (EVar "dyn")) (EVar "ht")) (EMethodRef "gt")) (EVar "False")))
(DTypeSig false "inferUnop" (TyFun (TyCon "DynCtx") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "inferUnop" ((PVar "dyn") (PLit (LString "-")) (PVar "t")) (EApp (EApp (EVar "negateOp") (EVar "dyn")) (EVar "t")))
(DFunDef false "inferUnop" ((PVar "dyn") (PLit (LString "!")) (PVar "t")) (EApp (EApp (EVar "derefOp") (EVar "dyn")) (EVar "t")))
(DFunDef false "inferUnop" ((PVar "_dyn") (PVar "op") PWild) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "typecheck: unsupported unary op ")) (EVar "op"))))
(DTypeSig false "derefOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyCon "Mono"))))
(DFunDef false "derefOp" ((PVar "dyn") (PVar "t")) (EIf (EApp (EVar "monoIsBool") (EApp (EVar "normalize") (EVar "t"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "TBangOnBool")) (EVar "None")) (EVar "bangOnBoolMsg")) (EVar "bangOnBoolHelp")) (EVar "None"))) (DoExpr (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))) (EApp (EApp (EVar "refStored") (EVar "dyn")) (EVar "t"))))
(DTypeSig false "negateOp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyCon "Mono"))))
(DFunDef false "negateOp" ((PVar "dyn") (PVar "t")) (EBlock (DoExpr (EApp (EApp (EVar "markNumlitOpTaint") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "t"))) (DoLet false false (PVar "slot") (EApp (EApp (EApp (EVar "operandSlot") (EVar "dyn")) (EVar "t")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EVar "recordIfaceObligation") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "BNum")) (EVar "slot"))) (DoExpr (EVar "slot"))))
(DTypeSig false "inferInfix" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Mono"))))))
(DFunDef false "inferInfix" ((PVar "env") (PVar "op") (PVar "l") (PVar "r")) (EBlock (DoLet false false (PVar "ft") (EApp (EApp (EVar "inferVar") (EVar "env")) (EVar "op"))) (DoLet false false (PVar "lt") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "l"))) (DoLet false false (PVar "rt") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "r"))) (DoLet false false (PVar "inner") (EApp (EApp (EVar "EApp") (EApp (EVar "EVar") (EVar "op"))) (EVar "l"))) (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EVar "inferApp") (EVar "env")) (EApp (EApp (EVar "EApp") (EVar "inner")) (EVar "r"))) (EApp (EApp (EApp (EApp (EVar "inferApp") (EVar "env")) (EVar "inner")) (EVar "ft")) (EMethodRef "lt"))) (EVar "rt"))) (DoExpr (EApp (EApp (EVar "settleFieldReads") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "False"))) (DoExpr (EVar "res"))))
(DTypeSig false "occurrenceName" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "occurrenceName" ((POr (PCon "EVar" (PVar "x")) (PCon "ERef" (PVar "x") PWild) (PCon "EMethodAt" (PVar "x") PWild PWild) (PCon "EDictAt" (PVar "x") PWild PWild))) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "occurrenceName" (PWild) (EVar "None"))
(DTypeSig false "recordOccurrenceFileBound" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "recordOccurrenceFileBound" ((PVar "env") (PVar "e") (PVar "x") (PVar "ty")) (EApp (EApp (EDictApp "each") (ELam ((PCon "Forall" PWild PWild PWild PWild PWild (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "recordInstanceFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "e")) (EVar "body")) (EVar "ty")))) (EApp (EApp (EApp (EVar "occurrenceSchemes") (EVar "env")) (EApp (EVar "stripLocE") (EVar "e"))) (EVar "x"))))
(DTypeSig false "occurrenceSchemes" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Scheme"))))))
(DFunDef false "occurrenceSchemes" ((PVar "env") (PCon "ERef" PWild (PCon "Global" (PAs "i" (PCon "Ident" (PCon "NsCtor") PWild PWild)))) (PVar "x")) (EApp (EVar "somes") (EListLit (EApp (EApp (EApp (EVar "spLookup") (EApp (EVar "Some") (EVar "i"))) (EVar "x")) (EFieldAccess (EVar "env") "teCtors")))))
(DFunDef false "occurrenceSchemes" ((PVar "env") PWild (PVar "x")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (EFieldAccess (EVar "v") "vsScheme"))) (EApp (EApp (EVar "standaloneValueBinding") (EVar "env")) (EVar "x")))) (DoExpr (EApp (EVar "somes") (EListLit (EVar "own") (EApp (EApp (EVar "lookupVar") (EVar "env")) (EVar "x")))))))
(DTypeSig false "inferVar" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyCon "Mono"))))
(DFunDef false "inferVar" ((PVar "env") (PVar "x")) (EApp (EApp (EApp (EVar "inferVarId") (EVar "env")) (EVar "x")) (ELit (LInt 0))))
(DTypeSig false "inferVarId" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Mono")))))
(DFunDef false "inferVarId" ((PVar "env") (PVar "x") (PVar "id")) (EMatch (EApp (EApp (EVar "maybeStandaloneValueMono") (EVar "env")) (EVar "x")) (arm (PCon "Some" (PVar "m")) () (EVar "m")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "inferVarPlainId") (EVar "env")) (EVar "x")) (EVar "id")))))
(DTypeSig false "inferRef" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "NameRef") (TyCon "Mono")))))
(DFunDef false "inferRef" ((PVar "env") (PVar "x") (PCon "Global" (PAs "i" (PCon "Ident" (PCon "NsCtor") PWild PWild)))) (EMatch (EApp (EApp (EApp (EVar "spLookup") (EApp (EVar "Some") (EVar "i"))) (EVar "x")) (EFieldAccess (EVar "env") "teCtors")) (arm (PCon "Some" (PVar "s")) () (EApp (EApp (EApp (EApp (EVar "inferVarSchemeId") (EVar "env")) (EVar "x")) (ELit (LInt 0))) (EVar "s"))) (arm (PCon "None") () (EApp (EApp (EVar "unboundVarFresh") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")))))
(DFunDef false "inferRef" ((PVar "env") (PVar "x") (PVar "r")) (EApp (EApp (EApp (EVar "inferVarId") (EVar "env")) (EVar "x")) (EApp (EApp (EApp (EVar "refBindingId") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EVar "r"))))
(DTypeSig false "inferVarPlainId" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Mono")))))
(DFunDef false "inferVarPlainId" ((PVar "env") (PVar "x") (PVar "id")) (EMatch (EApp (EApp (EVar "lookupBinding") (EVar "env")) (EVar "x")) (arm (PCon "Some" (PVar "b")) () (EApp (EApp (EApp (EApp (EVar "inferVarBindingId") (EVar "env")) (EVar "x")) (EVar "id")) (EVar "b"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "lookupVar") (EVar "env")) (EVar "x")) (arm (PCon "Some" (PVar "s")) () (EApp (EApp (EApp (EApp (EVar "inferVarSchemeId") (EVar "env")) (EVar "x")) (EVar "id")) (EVar "s"))) (arm (PCon "None") () (EApp (EApp (EVar "unboundVarFresh") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")))))))
(DTypeSig false "inferVarBindingId" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "EnvBinding") (TyCon "Mono"))))))
(DFunDef false "inferVarBindingId" ((PVar "env") (PVar "x") (PVar "id") (PVar "b")) (EBlock (DoLet false false (PVar "s") (EFieldAccess (EFieldAccess (EVar "b") "ebValue") "vsScheme")) (DoLet false false (PVar "inst") (EApp (EApp (EApp (EApp (EApp (EVar "instantiateVarTrackedDeclared") (EVar "env")) (EVar "x")) (EVar "id")) (EVar "s")) (EFieldAccess (EFieldAccess (EVar "b") "ebValue") "vsDeclared"))) (DoExpr (EMatch (EFieldAccess (EVar "b") "ebMethodRow") (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordMethodObligationOwned") (EVar "env")) (EVar "x")) (EVar "s")) (EFieldAccess (EVar "inst") "mtiBody")) (EFieldAccess (EVar "inst") "mtiSubstitution")) (EVar "None"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordMethodObligationGuarded") (EVar "env")) (EVar "x")) (EVar "s")) (EFieldAccess (EVar "inst") "mtiBody")) (EFieldAccess (EVar "inst") "mtiSubstitution")) (EApp (EApp (EVar "methodOmittedVars") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x"))))))))
(DTypeSig false "inferVarSchemeId" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Scheme") (TyCon "Mono"))))))
(DFunDef false "inferVarSchemeId" ((PVar "env") (PVar "x") (PVar "id") (PVar "s")) (EMatch (EApp (EApp (EVar "lookupMethodRow") (EVar "env")) (EVar "x")) (arm (PCon "Some" PWild) () (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EApp (EApp (EVar "instantiateVarTrackedWithSubst") (EVar "env")) (EVar "x")) (EVar "id")) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordMethodObligationOwned") (EVar "env")) (EVar "x")) (EVar "s")) (EFieldAccess (EVar "inst") "mtiBody")) (EFieldAccess (EVar "inst") "mtiSubstitution")) (EVar "None"))))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EApp (EApp (EVar "instantiateVarTrackedWithSubst") (EVar "env")) (EVar "x")) (EVar "id")) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordMethodObligationGuarded") (EVar "env")) (EVar "x")) (EVar "s")) (EFieldAccess (EVar "inst") "mtiBody")) (EFieldAccess (EVar "inst") "mtiSubstitution")) (EApp (EApp (EVar "methodOmittedVars") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x"))))))))
(DTypeSig true "appArgLoc" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "appArgLoc" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "appArgLoc") (EVar "e")))
(DFunDef false "appArgLoc" ((PCon "EApp" PWild (PVar "x"))) (EApp (EVar "exprSpanLoc") (EVar "x")))
(DFunDef false "appArgLoc" (PWild) (EVar "None"))
(DTypeSig false "appSpanLoc" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "appSpanLoc" ((PVar "enclosing") (PVar "app")) (EMatch (EApp (EVar "exprSpanLoc") (EVar "app")) (arm (PCon "None") () (EVar "enclosing")) (arm (PCon "Some" (PVar "own")) () (EIf (EApp (EApp (EVar "beginsWithSpan") (EVar "enclosing")) (EVar "own")) (EVar "enclosing") (EApp (EVar "Some") (EVar "own"))))))
(DTypeSig false "beginsWithSpan" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Loc") (TyCon "Bool"))))
(DFunDef false "beginsWithSpan" ((PCon "Some" (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (PCon "Loc" PWild (PVar "isl") (PVar "isc") (PVar "iel") (PVar "iec"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "sl") (EVar "isl")) (EBinOp ">=" (EBinOp "-" (EVar "isc") (EVar "sc")) (ELit (LInt 0)))) (EBinOp "<=" (EBinOp "-" (EVar "isc") (EVar "sc")) (ELit (LInt 1)))) (EBinOp "||" (EBinOp ">" (EVar "el") (EVar "iel")) (EBinOp "&&" (EBinOp "==" (EVar "el") (EVar "iel")) (EBinOp ">=" (EVar "ec") (EVar "iec"))))))
(DFunDef false "beginsWithSpan" ((PCon "None") PWild) (EVar "False"))
(DTypeSig true "inferExpected" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "inferExpected" ((PVar "env") (PAs "located" (PCon "ELoc" (PVar "l") (PVar "e"))) (PVar "expected")) (EIf (EApp (EVar "isSome") (EApp (EVar "occurrenceName") (EVar "e"))) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "located")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "inferExpected") (EApp (EApp (EVar "envAt") (EApp (EVar "Some") (EVar "l"))) (EVar "env"))) (EVar "e")) (EVar "expected")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "inferExpected" ((PVar "env") (PCon "ELam" (PVar "pats") (PVar "body")) (PVar "expected")) (EMatch (EApp (EVar "normalize") (EVar "expected")) (arm (PCon "TFun" PWild PWild PWild) () (EApp (EApp (EApp (EApp (EVar "inferLamChecked") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprLoc") (EVar "body"))) (EVar "env"))) (EApp (EVar "Some") (EApp (EVar "normalize") (EVar "expected")))) (EVar "pats")) (EVar "body"))) (arm (PVar "want") () (EMatch (EApp (EVar "headTyconNameMono") (EVar "want")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EVar "inferLamWhereValue") (EVar "env")) (EVar "pats")) (EVar "body")) (EVar "want"))) (arm (PCon "None") () (EApp (EApp (EVar "infer") (EVar "env")) (EApp (EApp (EVar "ELam") (EVar "pats")) (EVar "body"))))))))
(DFunDef false "inferExpected" ((PVar "env") (PCon "EListLit" (PVar "es")) (PVar "expected")) (EBlock (DoLet false false (PVar "elem") (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "es")) (EApp (EApp (EApp (EVar "builtAt") (EVar "env")) (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "List")))) (EDictApp "elem"))) (EVar "expected"))) (EApp (EApp (EApp (EVar "inferListLitAt") (EVar "env")) (EVar "es")) (EDictApp "elem")) (EApp (EApp (EVar "infer") (EVar "env")) (EApp (EVar "EListLit") (EVar "es")))))))
(DFunDef false "inferExpected" ((PVar "env") (PCon "EArrayLit" (PVar "es")) (PVar "expected")) (EBlock (DoLet false false (PVar "elem") (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "es")) (EApp (EApp (EApp (EVar "builtAt") (EVar "env")) (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "Array")))) (EDictApp "elem"))) (EVar "expected"))) (EApp (EApp (EApp (EVar "inferArrayLitAt") (EVar "env")) (EVar "es")) (EDictApp "elem")) (EApp (EApp (EVar "infer") (EVar "env")) (EApp (EVar "EArrayLit") (EVar "es")))))))
(DFunDef false "inferExpected" ((PVar "env") (PCon "EBinOp" (PLit (LString "::")) (PVar "h") (PVar "t") (PCon "OpPlace" (PVar "decl") (PVar "ev"))) (PVar "expected")) (EBlock (DoLet false false (PVar "elem") (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "list") (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "List")))) (EDictApp "elem"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "builtAt") (EVar "env")) (EVar "list")) (EVar "expected")) (EBlock (DoLet false false (PVar "dref") (EApp (EApp (EVar "siteRouteCell") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "ev"))) (DoLet false false (PVar "ht") (EApp (EApp (EApp (EVar "inferPart") (EVar "env")) (EVar "h")) (EDictApp "elem"))) (DoLet false false (PVar "tt") (EApp (EApp (EApp (EVar "inferExpected") (EVar "env")) (EVar "t")) (EVar "list"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "binopOf") (EVar "env")) (EVar "ev")) (ELit (LString "::"))) (EVar "h")) (EVar "t")) (EVar "dref")) (EVar "ht")) (EVar "tt")))) (EApp (EApp (EVar "infer") (EVar "env")) (EApp (EApp (EApp (EApp (EVar "EBinOp") (ELit (LString "::"))) (EVar "h")) (EVar "t")) (EApp (EApp (EVar "OpPlace") (EVar "decl")) (EVar "ev"))))))))
(DFunDef false "inferExpected" ((PVar "env") (PCon "EBinOp" (PLit (LString "|>")) (PVar "x") (PVar "f") (PCon "OpPlace" (PVar "decl") (PVar "ev"))) (PVar "expected")) (EIf (EApp (EVar "givesSlots") (EVar "expected")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "arrow") (EApp (EApp (EApp (EVar "TFun") (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit))) (EApp (EApp (EVar "openRow") (EVar "mctx")) (ELit LUnit))) (EVar "expected"))) (DoLet false false (PVar "ft") (EApp (EApp (EApp (EVar "inferExpected") (EVar "env")) (EVar "f")) (EVar "arrow"))) (DoLet false false (PVar "xt") (EApp (EApp (EApp (EApp (EVar "pipedArgument") (EVar "env")) (EVar "x")) (EVar "ft")) (EVar "expected"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "binopOf") (EVar "env")) (EVar "ev")) (ELit (LString "|>"))) (EVar "x")) (EVar "f")) (EApp (EApp (EVar "siteRouteCell") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "ev"))) (EVar "xt")) (EVar "ft")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "infer") (EVar "env")) (EApp (EApp (EApp (EApp (EVar "EBinOp") (ELit (LString "|>"))) (EVar "x")) (EVar "f")) (EApp (EApp (EVar "OpPlace") (EVar "decl")) (EVar "ev")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "inferExpected" ((PVar "env") (PCon "EDoOrigin" (PVar "l") (PVar "e")) (PVar "expected")) (EIf (EApp (EVar "isDoLoweredAndThenCalleeExpr") (EApp (EApp (EVar "EDoOrigin") (EVar "l")) (EVar "e"))) (EApp (EApp (EVar "infer") (EVar "env")) (EApp (EApp (EVar "EDoOrigin") (EVar "l")) (EVar "e"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "inferExpected") (EApp (EApp (EApp (EVar "inDoChain") (EVar "env")) (EVar "l")) (EVar "e"))) (EVar "e")) (EVar "expected")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "inferExpected" ((PVar "env") (PCon "ETuple" (PVar "es")) (PVar "expected")) (EBlock (DoLet false false (PVar "slots") (EApp (EApp (EMethodRef "map") (ELam (PWild) (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit)))) (EVar "es"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "builtAt") (EVar "env")) (EApp (EVar "tupleMono") (EVar "slots"))) (EVar "expected")) (EApp (EApp (EApp (EVar "inferTupleAt") (EVar "env")) (EVar "es")) (EVar "slots")) (EApp (EApp (EVar "infer") (EVar "env")) (EApp (EVar "ETuple") (EVar "es")))))))
(DFunDef false "inferExpected" ((PVar "env") (PCon "EHeadAnnot" (PVar "e") (PVar "ty")) (PVar "expected")) (EApp (EApp (EApp (EApp (EVar "inferPinnedAt") (EVar "env")) (EVar "e")) (EVar "ty")) (EVar "expected")))
(DFunDef false "inferExpected" ((PVar "env") (PVar "e") (PVar "expected")) (EIf (EBinOp "&&" (EApp (EVar "isArrow") (EVar "expected")) (EApp (EVar "endsInLambda") (EVar "e"))) (EApp (EApp (EApp (EVar "inferTails") (EVar "env")) (EApp (EVar "Some") (EVar "expected"))) (EVar "e")) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "buildsValue") (EVar "e"))) (EApp (EApp (EVar "endsIn") (EVar "buildsValue")) (EVar "e"))) (EApp (EVar "givesSlots") (EVar "expected"))) (EApp (EApp (EApp (EVar "inferTails") (EVar "env")) (EApp (EVar "Some") (EVar "expected"))) (EVar "e")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "inferResultFirst") (EVar "env")) (EVar "e")) (EVar "expected")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "builtAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Bool")))))
(DFunDef false "builtAt" ((PVar "env") (PVar "built") (PVar "expected")) (EIf (EBinOp "&&" (EApp (EVar "givesSlots") (EVar "expected")) (EApp (EApp (EVar "meetsBuilt") (EVar "built")) (EVar "expected"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EVar "built")) (EVar "expected"))) (DoExpr (EVar "True"))) (EVar "False")))
(DTypeSig false "givesSlots" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "givesSlots" ((PVar "expected")) (EBinOp "||" (EApp (EVar "monoHasQualifier") (EVar "expected")) (EApp (EVar "monoHasArrowInSlot") (EVar "expected"))))
(DTypeSig false "inferListLitAt" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "inferListLitAt" ((PVar "env") (PVar "es") (PVar "elem")) (EBlock (DoLet false false (PVar "produced") (EApp (EApp (EApp (EVar "checkedEach") (EVar "env")) (EVar "es")) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EDictApp "elem"))) (EVar "es")))) (DoLet false false (PVar "joined") (EApp (EApp (EApp (EVar "joinValueTypes") (EFieldAccess (EVar "env") "teDyn")) (EVar "JoinList")) (EVar "produced"))) (DoExpr (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EApp (EApp (EVar "zipL") (EVar "es")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "produced")))) (EVar "joined"))) (DoExpr (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "List")))) (EVar "joined")))))
(DTypeSig false "inferArrayLitAt" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "inferArrayLitAt" ((PVar "env") (PVar "es") (PVar "elem")) (EBlock (DoLet false false (PVar "produced") (EApp (EApp (EApp (EVar "checkedEach") (EVar "env")) (EVar "es")) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EDictApp "elem"))) (EVar "es")))) (DoLet false false (PVar "joined") (EApp (EApp (EApp (EVar "joinValueTypes") (EFieldAccess (EVar "env") "teDyn")) (EVar "JoinArray")) (EVar "produced"))) (DoExpr (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EApp (EApp (EVar "zipL") (EVar "es")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "produced")))) (EVar "joined"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "argumentInto") (EVar "env")) (EVar "None")) (EDictApp "elem")) (EVar "joined"))) (DoExpr (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "Array")))) (EDictApp "elem")))))
(DTypeSig false "inferTupleAt" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Mono")))))
(DFunDef false "inferTupleAt" ((PVar "env") (PVar "es") (PVar "slots")) (EBlock (DoLet false false (PVar "members") (EApp (EApp (EVar "zipL") (EVar "es")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EApp (EVar "checkedEach") (EVar "env")) (EVar "es")) (EVar "slots"))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "member")) (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EListLit (EVar "member"))) (EApp (EVar "snd") (EVar "member"))))) (EVar "members"))) (DoExpr (EApp (EVar "tupleMono") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "members"))))))
(DTypeSig false "checkedEach" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono")))))))
(DFunDef false "checkedEach" ((PVar "env") (PCons (PVar "e") (PVar "es")) (PCons (PVar "slot") (PVar "slots"))) (EBinOp "::" (ETuple (EApp (EVar "exprLoc") (EVar "e")) (EApp (EApp (EApp (EVar "inferPart") (EVar "env")) (EVar "e")) (EVar "slot"))) (EApp (EApp (EApp (EVar "checkedEach") (EVar "env")) (EVar "es")) (EVar "slots"))))
(DFunDef false "checkedEach" ((PVar "_env") PWild PWild) (EListLit))
(DTypeSig false "inferPart" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "inferPart" ((PVar "env") (PVar "e") (PVar "slot")) (EBlock (DoLet false false (PVar "actual") (EIf (EApp (EApp (EVar "endsIn") (EVar "buildsValue")) (EVar "e")) (EApp (EApp (EApp (EVar "inferExpected") (EVar "env")) (EVar "e")) (EVar "slot")) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "partInto") (EVar "env")) (EVar "e")) (EVar "slot")) (EVar "actual")))))
(DTypeSig false "partInto" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "partInto" ((PVar "env") (PVar "e") (PVar "slot") (PVar "actual")) (EMatch (EApp (EVar "normalize") (EVar "actual")) (arm (POr (PCon "TQual" PWild PWild) (PCon "TVar" PWild)) () (EVar "actual")) (arm PWild () (EApp (EApp (EApp (EApp (EVar "checkedInto") (EApp (EVar "inArgumentBuilt") (EVar "env"))) (EVar "e")) (EVar "slot")) (EVar "actual")))))
(DTypeSig false "inArgumentBuilt" (TyFun (TyCon "TcEnv") (TyCon "TcEnv")))
(DFunDef false "inArgumentBuilt" ((PVar "env")) (EMatch (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcBuilding") (arm (PCon "Some" (PTuple (PVar "callee") (PVar "domain"))) () (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcCallee" (EVar "callee")) (fa "dcArgument" (EApp (EVar "Some") (EApp (EVar "PartOfArgument") (EVar "domain")))))))))) (arm (PCon "None") () (EVar "env"))))
(DTypeSig false "buildsValue" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "buildsValue" ((PCon "ELoc" PWild (PVar "inner"))) (EApp (EVar "buildsValue") (EVar "inner")))
(DFunDef false "buildsValue" ((PCon "EListLit" PWild)) (EVar "True"))
(DFunDef false "buildsValue" ((PCon "EArrayLit" PWild)) (EVar "True"))
(DFunDef false "buildsValue" ((PCon "EBinOp" (PLit (LString "::")) PWild PWild PWild)) (EVar "True"))
(DFunDef false "buildsValue" ((PCon "ETuple" PWild)) (EVar "True"))
(DFunDef false "buildsValue" ((PCon "EApp" PWild PWild)) (EVar "True"))
(DFunDef false "buildsValue" ((PCon "EBinOp" (PLit (LString "|>")) PWild PWild PWild)) (EVar "True"))
(DFunDef false "buildsValue" ((PCon "EDoOrigin" PWild (PVar "inner"))) (EApp (EVar "buildsValue") (EVar "inner")))
(DFunDef false "buildsValue" ((PCon "EHeadAnnot" (PVar "inner") PWild)) (EApp (EVar "buildsValue") (EVar "inner")))
(DFunDef false "buildsValue" (PWild) (EVar "False"))
(DTypeSig false "inferArgument" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferArgument" ((PVar "env") (PVar "f") (PVar "x") (PVar "ft")) (EMatch (EApp (EVar "normalize") (EVar "ft")) (arm (PCon "TFun" (PVar "domain") PWild PWild) () (EApp (EApp (EApp (EApp (EVar "inferArgumentAt") (EVar "env")) (EApp (EApp (EVar "calleeName") (EVar "env")) (EVar "f"))) (EVar "x")) (EVar "domain"))) (arm PWild () (EApp (EApp (EVar "infer") (EVar "env")) (EVar "x")))))
(DTypeSig false "inferArgumentAt" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferArgumentAt" ((PVar "env") (PVar "callee") (PVar "x") (PVar "domain")) (EIf (EBinOp "&&" (EApp (EApp (EVar "endsIn") (EVar "buildsValue")) (EVar "x")) (EApp (EVar "givesSlots") (EVar "domain"))) (EBlock (DoLet false false (PVar "building") (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcBuilding" (EApp (EVar "Some") (ETuple (EVar "callee") (EVar "domain"))))))) (DoExpr (EApp (EApp (EApp (EVar "inferExpected") (ERecordUpdate (EVar "env") ((fa "teDyn" (EVar "building"))))) (EVar "x")) (EVar "domain")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "x")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "calleeName" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "calleeName" ((PVar "env") (PVar "appExpr")) (EMatch (EApp (EVar "appSpineName") (EVar "appExpr")) (arm (PCon "Some" (PVar "name")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "lookupLocalFlag") (EVar "env")) (EVar "name"))))) (EApp (EVar "Some") (EVar "name"))) (arm PWild () (EVar "None"))))
(DTypeSig false "inferBuiltAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferBuiltAt" ((PVar "env") (PVar "hd") (PVar "args") (PVar "expected")) (EBlock (DoLet false false (PVar "ft") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "hd"))) (DoLet false false (PVar "built") (EMatch (EApp (EApp (EVar "resultAfterArrows") (EApp (EVar "listLen") (EVar "args"))) (EVar "ft")) (arm (PCon "Some" (PVar "res")) ((GBool (EApp (EApp (EVar "meetsBuilt") (EVar "res")) (EVar "expected")))) (EApp (EVar "Some") (EVar "res"))) (arm PWild () (EVar "None")))) (DoExpr (EApp (EVar "snd") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EApp (EVar "builtArgument") (EVar "env")) (EVar "built")) (EVar "expected"))) (ETuple (EVar "hd") (EVar "ft"))) (EVar "args"))))))
(DTypeSig false "builtArgument" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Mono") (TyFun (TyTuple (TyCon "Expr") (TyCon "Mono")) (TyFun (TyCon "Expr") (TyTuple (TyCon "Expr") (TyCon "Mono"))))))))
(DFunDef false "builtArgument" ((PVar "env") (PVar "built") (PVar "expected") (PTuple (PVar "appSoFar") (PVar "ft")) (PVar "x")) (EBlock (DoLet false false (PVar "dom") (EApp (EApp (EVar "funDomain") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EVar "normalize") (EVar "ft")))) (DoLet false false (PVar "res") (EMatch (ETuple (EApp (EVar "lamUnderLoc") (EVar "x")) (EApp (EApp (EApp (EVar "parameterSlot") (EVar "dom")) (EVar "built")) (EVar "expected"))) (arm (PTuple (PCon "Some" (PTuple (PVar "loc") (PVar "pats") (PVar "body"))) PWild) () (EBlock (DoLet false false (PVar "want") (EApp (EApp (EApp (EVar "returningAtSlots") (EVar "built")) (EVar "expected")) (EVar "dom"))) (DoLet false false (PVar "xt") (EApp (EApp (EApp (EApp (EVar "inferLamChecked") (EApp (EApp (EVar "envAtIfSome") (EVar "loc")) (EVar "env"))) (EApp (EVar "Some") (EVar "want"))) (EVar "pats")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "inferApp") (EVar "env")) (EApp (EApp (EVar "EApp") (EVar "appSoFar")) (EVar "x"))) (EVar "ft")) (EVar "xt"))))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "slot"))) () (EApp (EApp (EApp (EApp (EApp (EVar "inferCall") (EVar "env")) (EVar "appSoFar")) (EVar "x")) (EVar "ft")) (EApp (EApp (EApp (EVar "inferPart") (EVar "env")) (EVar "x")) (EVar "slot")))) (arm (PTuple (PCon "None") (PCon "None")) () (EBlock (DoLet false false (PVar "declared") (EMatch (EVar "built") (arm (PCon "Some" (PVar "res")) () (EApp (EApp (EApp (EVar "atSlots") (EVar "res")) (EVar "expected")) (EVar "dom"))) (arm (PCon "None") () (EVar "dom")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "inferCall") (EVar "env")) (EVar "appSoFar")) (EVar "x")) (EVar "ft")) (EApp (EApp (EApp (EApp (EVar "inferArgumentAt") (EVar "env")) (EApp (EApp (EVar "calleeName") (EVar "env")) (EVar "appSoFar"))) (EVar "x")) (EVar "declared")))))))) (DoExpr (EApp (EApp (EVar "settleFieldReads") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "False"))) (DoExpr (ETuple (EApp (EApp (EVar "EApp") (EVar "appSoFar")) (EVar "x")) (EVar "res")))))
(DTypeSig false "pipedArgument" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "pipedArgument" ((PVar "env") (PVar "x") (PVar "ft") (PVar "expected")) (EMatch (EApp (EVar "normalize") (EVar "ft")) (arm (PCon "TFun" (PVar "dom") PWild (PVar "res")) ((GBool (EApp (EApp (EVar "meetsBuilt") (EVar "res")) (EVar "expected")))) (EMatch (EApp (EApp (EApp (EVar "parameterSlot") (EVar "dom")) (EApp (EVar "Some") (EVar "res"))) (EVar "expected")) (arm (PCon "Some" (PVar "slot")) () (EApp (EApp (EApp (EVar "inferPart") (EVar "env")) (EVar "x")) (EVar "slot"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "inferArgumentAt") (EVar "env")) (EVar "None")) (EVar "x")) (EApp (EApp (EApp (EVar "atSlots") (EVar "res")) (EVar "expected")) (EVar "dom")))))) (arm PWild () (EApp (EApp (EVar "infer") (EVar "env")) (EVar "x")))))
(DTypeSig false "meetsBuilt" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "meetsBuilt" ((PVar "res") (PVar "expected")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "res")) (EApp (EVar "normalize") (EVar "expected"))) (arm (PTuple (PCon "TFun" PWild PWild (PVar "a")) (PCon "TFun" PWild PWild (PVar "b"))) () (EApp (EApp (EVar "meetsBuilt") (EVar "a")) (EVar "b"))) (arm PWild () (EBinOp "&&" (EBinOp "||" (EApp (EVar "isSome") (EApp (EVar "headTyconNameMono") (EVar "expected"))) (EApp (EVar "isApplied") (EVar "expected"))) (EApp (EVar "not") (EApp (EApp (EVar "spineHeadsClash") (EVar "res")) (EVar "expected")))))))
(DTypeSig false "isApplied" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "isApplied" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TApp" PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "returningAtSlots" (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "returningAtSlots" ((PCon "None") PWild (PVar "dom")) (EVar "dom"))
(DFunDef false "returningAtSlots" ((PCon "Some" (PVar "res")) (PVar "expected") (PVar "dom")) (ELetGroup ((lgb "returning" (clause ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" (PVar "a") (PVar "row") (PVar "b")) () (EApp (EApp (EApp (EVar "TFun") (EVar "a")) (EVar "row")) (EApp (EVar "returning") (EVar "b")))) (arm (PVar "other") () (EApp (EApp (EApp (EVar "atSlots") (EVar "res")) (EVar "expected")) (EVar "other"))))))) (EMatch (EApp (EVar "normalize") (EVar "dom")) (arm (PCon "TFun" (PVar "a") (PVar "row") (PVar "b")) () (EApp (EApp (EApp (EVar "TFun") (EVar "a")) (EVar "row")) (EApp (EVar "returning") (EVar "b")))) (arm PWild () (EVar "dom")))))
(DTypeSig false "parameterSlot" (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Mono"))))))
(DFunDef false "parameterSlot" ((PVar "dom") (PVar "built") (PVar "expected")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "dom")) (EVar "built")) (arm (PTuple (PCon "TVar" (PVar "cell")) (PCon "Some" (PVar "res"))) () (EApp (EApp (EApp (EVar "slotFor") (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "res")) (EVar "expected"))) (arm PWild () (EVar "None"))))
(DTypeSig false "inferTails" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Expr") (TyCon "Mono")))))
(DFunDef false "inferTails" ((PVar "env") (PCon "None") (PVar "e")) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e")))
(DFunDef false "inferTails" ((PVar "env") (PVar "want") (PAs "located" (PCon "ELoc" (PVar "l") (PVar "e")))) (EIf (EApp (EVar "isSome") (EApp (EVar "occurrenceName") (EVar "e"))) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "located")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "inferTails") (EApp (EApp (EVar "envAt") (EApp (EVar "Some") (EVar "l"))) (EVar "env"))) (EVar "want")) (EVar "e")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "inferTails" ((PVar "env") (PCon "Some" (PVar "want")) (PCon "ELam" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EVar "inferExpected") (EVar "env")) (EApp (EApp (EVar "ELam") (EVar "pats")) (EVar "body"))) (EVar "want")))
(DFunDef false "inferTails" ((PVar "env") (PVar "want") (PCon "EIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EApp (EApp (EVar "inferIf") (EVar "env")) (EVar "want")) (EVar "c")) (EVar "t")) (EVar "e")))
(DFunDef false "inferTails" ((PVar "env") (PVar "want") (PCon "EMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EApp (EApp (EVar "inferMatch") (EVar "env")) (EVar "want")) (EVar "scrut")) (EVar "arms")))
(DFunDef false "inferTails" ((PVar "env") (PVar "want") (PCon "ELet" PWild (PVar "isFun") (PVar "pat") (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferLet") (EVar "env")) (EVar "want")) (EVar "isFun")) (EVar "pat")) (EVar "e1")) (EVar "e2")))
(DFunDef false "inferTails" ((PVar "env") (PVar "want") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "inferLetGroup") (EVar "env")) (EVar "want")) (EVar "binds")) (EVar "body")))
(DFunDef false "inferTails" ((PVar "env") (PVar "want") (PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EApp (EVar "inferBlock") (EVar "env")) (EVar "want")) (EVar "stmts")))
(DFunDef false "inferTails" ((PVar "env") (PCon "Some" (PVar "want")) (PVar "e")) (EIf (EBinOp "&&" (EApp (EVar "buildsValue") (EVar "e")) (EApp (EVar "givesSlots") (EVar "want"))) (EApp (EApp (EApp (EVar "inferExpected") (EVar "env")) (EVar "e")) (EVar "want")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "inferTails" ((PVar "env") PWild (PVar "e")) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e")))
(DTypeSig false "endsInLambda" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "endsInLambda" ((PVar "e")) (EApp (EApp (EVar "endsIn") (EVar "isLambda")) (EVar "e")))
(DTypeSig false "isLambda" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isLambda" ((PCon "ELam" PWild PWild)) (EVar "True"))
(DFunDef false "isLambda" (PWild) (EVar "False"))
(DTypeSig false "endsIn" (TyFun (TyFun (TyCon "Expr") (TyCon "Bool")) (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "endsIn" ((PVar "leaf") (PCon "ELoc" PWild (PVar "e"))) (EApp (EApp (EVar "endsIn") (EVar "leaf")) (EVar "e")))
(DFunDef false "endsIn" ((PVar "leaf") (PCon "EIf" PWild (PVar "t") (PVar "e"))) (EBinOp "||" (EApp (EApp (EVar "endsIn") (EVar "leaf")) (EVar "t")) (EApp (EApp (EVar "endsIn") (EVar "leaf")) (EVar "e"))))
(DFunDef false "endsIn" ((PVar "leaf") (PCon "EMatch" PWild (PVar "arms"))) (EApp (EApp (EVar "anyList") (ELam ((PCon "Arm" PWild PWild (PVar "body"))) (EApp (EApp (EVar "endsIn") (EVar "leaf")) (EVar "body")))) (EVar "arms")))
(DFunDef false "endsIn" ((PVar "leaf") (PCon "ELet" PWild PWild PWild PWild (PVar "body"))) (EApp (EApp (EVar "endsIn") (EVar "leaf")) (EVar "body")))
(DFunDef false "endsIn" ((PVar "leaf") (PCon "ELetGroup" PWild (PVar "body"))) (EApp (EApp (EVar "endsIn") (EVar "leaf")) (EVar "body")))
(DFunDef false "endsIn" ((PVar "leaf") (PCon "EBlock" (PVar "stmts"))) (EMatch (EApp (EVar "last") (EVar "stmts")) (arm (PCon "Some" (PCon "DoExpr" (PVar "e"))) () (EApp (EApp (EVar "endsIn") (EVar "leaf")) (EVar "e"))) (arm PWild () (EVar "False"))))
(DFunDef false "endsIn" ((PVar "leaf") (PVar "e")) (EApp (EVar "leaf") (EVar "e")))
(DTypeSig false "isArrow" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "isArrow" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" PWild PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "inferResultFirst" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "inferResultFirst" ((PVar "env") (PVar "e") (PVar "expected")) (EIf (EBinOp "&&" (EApp (EVar "monoHasArrowInSlot") (EVar "expected")) (EApp (EApp (EVar "monoHasNonCovariantSlot") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "expected"))) (EMatch (EApp (EVar "appSpineExpr") (EVar "e")) (arm (PTuple (PVar "hd") (PVar "args")) () (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "args")) (EApp (EVar "not") (EApp (EVar "plainAppHead") (EVar "hd")))) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e")) (EApp (EApp (EApp (EApp (EVar "inferAppResultFirst") (EVar "env")) (EVar "hd")) (EVar "args")) (EVar "expected"))))) (EMatch (EApp (EVar "appSpineExpr") (EVar "e")) (arm (PTuple (PVar "hd") (PVar "args")) () (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "args")) (EApp (EVar "givesSlots") (EVar "expected"))) (EApp (EApp (EApp (EApp (EVar "inferBuiltAt") (EVar "env")) (EVar "hd")) (EVar "args")) (EVar "expected")) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e")))))))
(DTypeSig false "inferLamWhereValue" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferLamWhereValue" ((PVar "env") (PVar "pats") (PVar "body") (PVar "want")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "msg") (EApp (EApp (EApp (EVar "lambdaWhereValueMsg") (EApp (EVar "plainParameters") (EVar "pats"))) (EApp (EVar "listLen") (EVar "pats"))) (EApp (EApp (EVar "ppTypeHere") (EVar "mctx")) (EVar "want")))) (DoExpr (EMatch (EApp (EApp (EVar "callMeantHelp") (EVar "env")) (EVar "pats")) (arm (PCon "Some" (PVar "help")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TTypeMismatch")) (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "msg")) (EVar "help")) (EVar "None"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TTypeMismatch")) (EVar "msg"))))) (DoLet false false PWild (EApp (EApp (EApp (EVar "inferLam") (EVar "env")) (EVar "pats")) (EVar "body"))) (DoExpr (EVar "want"))))
(DTypeSig false "plainParameters" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "plainParameters" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "plainParameters" ((PCons (PCon "PVar" (PVar "x") PWild PWild) (PVar "rest"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "x") (EVar "$sec$s")))) (EApp (EVar "plainParameters") (EVar "rest"))))
(DFunDef false "plainParameters" (PWild) (EVar "None"))
(DTypeSig false "callMeantHelp" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "callMeantHelp" ((PVar "env") (PCons (PCon "PVar" (PVar "f") PWild PWild) (PVar "rest"))) (EMatch (ETuple (EApp (EApp (EMethodRef "map") (EVar "functionScheme")) (EApp (EApp (EVar "lookupVar") (EVar "env")) (EVar "f"))) (EApp (EVar "plainParameters") (EVar "rest"))) (arm (PTuple (PCon "Some" (PCon "True")) (PCon "Some" (PCons (PVar "p") (PVar "ps")))) () (EApp (EVar "Some") (EApp (EApp (EVar "lambdaCallMeantHelp") (EVar "f")) (EBinOp "::" (EVar "p") (EVar "ps"))))) (arm PWild () (EVar "None"))))
(DFunDef false "callMeantHelp" (PWild PWild) (EVar "None"))
(DTypeSig false "functionScheme" (TyFun (TyCon "Scheme") (TyCon "Bool")))
(DFunDef false "functionScheme" ((PVar "s")) (EMatch (EApp (EVar "normalize") (EApp (EVar "schemeMono") (EVar "s"))) (arm (PCon "TFun" PWild PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "appSpineExpr" (TyFun (TyCon "Expr") (TyTuple (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr")))))
(DFunDef false "appSpineExpr" ((PVar "e")) (EApp (EApp (EVar "appSpineExprGo") (EVar "e")) (EListLit)))
(DTypeSig false "appSpineExprGo" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyTuple (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))))
(DFunDef false "appSpineExprGo" ((PCon "EApp" (PVar "f") (PVar "x")) (PVar "args")) (EApp (EApp (EVar "appSpineExprGo") (EVar "f")) (EBinOp "::" (EVar "x") (EVar "args"))))
(DFunDef false "appSpineExprGo" ((PCon "ELoc" PWild (PCon "EApp" (PVar "f") (PVar "x"))) (PVar "args")) (EApp (EApp (EVar "appSpineExprGo") (EApp (EApp (EVar "EApp") (EVar "f")) (EVar "x"))) (EVar "args")))
(DFunDef false "appSpineExprGo" ((PVar "e") (PVar "args")) (ETuple (EVar "e") (EVar "args")))
(DTypeSig false "plainAppHead" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "plainAppHead" ((PCon "ELoc" PWild (PVar "inner"))) (EApp (EVar "plainAppHead") (EVar "inner")))
(DFunDef false "plainAppHead" ((PCon "EVar" PWild)) (EVar "True"))
(DFunDef false "plainAppHead" ((PCon "ERef" PWild PWild)) (EVar "True"))
(DFunDef false "plainAppHead" ((PCon "EDictAt" PWild PWild PWild)) (EVar "True"))
(DFunDef false "plainAppHead" (PWild) (EVar "False"))
(DTypeSig false "inferAppResultFirst" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferAppResultFirst" ((PVar "env") (PVar "hd") (PVar "args") (PVar "expected")) (EBlock (DoLet false false (PVar "ft") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "hd"))) (DoExpr (EMatch (EApp (EApp (EVar "resultAfterArrows") (EApp (EVar "listLen") (EVar "args"))) (EVar "ft")) (arm (PCon "Some" (PVar "res")) () (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoOrd") (EFieldAccess (EVar "env") "teDyn")) (EVar "False")) (EVar "True")) (EVar "expected")) (EVar "res"))) (arm (PCon "None") () (ELit LUnit)))) (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EVar "inferAppArgsAgainst") (EVar "env")) (EVar "hd")) (EVar "ft")) (EVar "args"))) (DoExpr (EApp (EApp (EVar "settleFieldReads") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "False"))) (DoExpr (EVar "res"))))
(DTypeSig false "inferAppArgsAgainst" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Mono"))))))
(DFunDef false "inferAppArgsAgainst" ((PVar "_env") PWild (PVar "ft") (PList)) (EVar "ft"))
(DFunDef false "inferAppArgsAgainst" ((PVar "env") (PVar "appSoFar") (PVar "ft") (PCons (PVar "x") (PVar "rest"))) (EBlock (DoLet false false (PVar "xt") (EApp (EApp (EApp (EVar "argumentAgainst") (EVar "env")) (EVar "x")) (EApp (EApp (EVar "funDomain") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EVar "normalize") (EVar "ft"))))) (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EApp (EVar "inferCall") (EVar "env")) (EVar "appSoFar")) (EVar "x")) (EVar "ft")) (EVar "xt"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "inferAppArgsAgainst") (EVar "env")) (EApp (EApp (EVar "EApp") (EVar "appSoFar")) (EVar "x"))) (EVar "res")) (EVar "rest")))))
(DTypeSig false "argumentAgainst" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "argumentAgainst" ((PVar "env") (PVar "x") (PVar "dom")) (EMatch (EApp (EVar "lamUnderLoc") (EVar "x")) (arm (PCon "Some" (PTuple (PVar "loc") (PVar "pats") (PVar "body"))) () (EApp (EApp (EApp (EApp (EVar "inferLamChecked") (EApp (EApp (EVar "envAtIfSome") (EVar "loc")) (EVar "env"))) (EApp (EVar "Some") (EVar "dom"))) (EVar "pats")) (EVar "body"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "inferExpected") (EVar "env")) (EVar "x")) (EVar "dom")))))
(DTypeSig false "inferAppExpr" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Mono")))))
(DFunDef false "inferAppExpr" ((PVar "env") (PVar "f") (PVar "x")) (EMatch (EApp (EVar "lamUnderLoc") (EVar "x")) (arm (PCon "Some" (PTuple (PVar "loc") (PVar "pats") (PVar "body"))) () (EBlock (DoLet false false (PVar "ft") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "f"))) (DoLet false false (PVar "lamExpected") (EApp (EApp (EVar "funDomain") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EVar "normalize") (EVar "ft")))) (DoLet false false (PVar "xt") (EApp (EApp (EApp (EApp (EVar "inferLamChecked") (EApp (EApp (EVar "envAtIfSome") (EVar "loc")) (EVar "env"))) (EApp (EVar "Some") (EVar "lamExpected"))) (EVar "pats")) (EVar "body"))) (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EVar "inferApp") (EVar "env")) (EApp (EApp (EVar "EApp") (EVar "f")) (EVar "x"))) (EVar "ft")) (EVar "xt"))) (DoExpr (EApp (EApp (EVar "settleFieldReads") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "False"))) (DoExpr (EVar "res")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "ft") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "f"))) (DoLet false false (PVar "xt") (EApp (EApp (EApp (EApp (EVar "inferArgument") (EVar "env")) (EVar "f")) (EVar "x")) (EVar "ft"))) (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EApp (EVar "inferCall") (EVar "env")) (EVar "f")) (EVar "x")) (EVar "ft")) (EVar "xt"))) (DoExpr (EApp (EApp (EVar "settleFieldReads") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "False"))) (DoExpr (EVar "res"))))))
(DTypeSig false "inferCall" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))))
(DFunDef false "inferCall" ((PVar "env") (PVar "f") (PVar "x") (PVar "ft") (PVar "xt")) (EMatch (EApp (EApp (EApp (EVar "tupleCallShapeHint") (EVar "f")) (EVar "x")) (EVar "ft")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "inferApp") (EVar "env")) (EApp (EApp (EVar "EApp") (EVar "f")) (EVar "x"))) (EVar "ft")) (EVar "xt"))) (arm (PCon "Some" (PTuple (PVar "help") (PVar "fix"))) () (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "hinted") (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcTupleCall" (EApp (EVar "Some") (ETuple (EVar "help") (EVar "fix")))))))))) (DoLet false false (PTuple (PVar "erred") (PVar "res")) (EApp (EApp (EVar "erredDuring") (EVar "mctx")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "inferApp") (EVar "hinted")) (EApp (EApp (EVar "EApp") (EVar "f")) (EVar "x"))) (EVar "ft")) (EVar "xt"))))) (DoExpr (EIf (EVar "erred") (EBlock (DoLet false false (PVar "explained") (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EVar "mctx")) (EVar "explained")) (EVar "explained"))) (DoExpr (EVar "explained"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "tupleCallCandidates")) (EBinOp "::" (ETuple (EVar "res") (EVar "help") (EVar "fix")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "tupleCallCandidates") "value")))) (DoExpr (EVar "res")))))))))
(DTypeSig false "lamUnderLoc" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))
(DFunDef false "lamUnderLoc" ((PCon "ELam" (PVar "pats") (PVar "body"))) (EApp (EVar "Some") (ETuple (EVar "None") (EVar "pats") (EVar "body"))))
(DFunDef false "lamUnderLoc" ((PCon "ELoc" (PVar "l") (PCon "ELam" (PVar "pats") (PVar "body")))) (EApp (EVar "Some") (ETuple (EApp (EVar "Some") (EVar "l")) (EVar "pats") (EVar "body"))))
(DFunDef false "lamUnderLoc" ((PCon "ELoc" PWild (PAs "inner" (PCon "ELoc" PWild PWild)))) (EApp (EVar "lamUnderLoc") (EVar "inner")))
(DFunDef false "lamUnderLoc" (PWild) (EVar "None"))
(DTypeSig false "funDomain" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "Mono"))))
(DFunDef false "funDomain" ((PVar "_mctx") (PCon "TFun" (PVar "a") PWild PWild)) (EVar "a"))
(DFunDef false "funDomain" ((PVar "mctx") PWild) (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit)))
(DTypeSig false "inferLamChecked" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "Mono"))))))
(DFunDef false "inferLamChecked" ((PVar "env") (PVar "expected") (PVar "pats") (PVar "body")) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EApp (EVar "inferBindingChecked") (EVar "True")) (EVar "env")) (EVar "expected")) (EVar "pats")) (EVar "body"))))
(DTypeSig true "inferBindingChecked" (TyFun (TyCon "Bool") (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyTuple (TyCon "Mono") (TyCon "EffRow"))))))))
(DFunDef false "inferBindingChecked" ((PVar "judge") (PVar "outer") (PVar "expected") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "env") (EApp (EApp (EApp (EVar "inBodyOf") (EVar "pats")) (EVar "body")) (EVar "outer"))) (DoLet false false (PVar "lits") (EApp (EApp (EVar "takePatLits") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPats") (EVar "env")) (EVar "pats"))) (DoLet false false (PVar "arity") (EApp (EVar "listLen") (EVar "pats"))) (DoLet false false (PVar "params") (EMatch (EVar "expected") (arm (PCon "Some" (PVar "want")) () (EApp (EApp (EApp (EApp (EVar "bindParams") (EVar "env")) (EVar "pats")) (EApp (EVar "fst") (EVar "pr"))) (EApp (EApp (EVar "expectedParamTypes") (EVar "want")) (EVar "arity")))) (arm (PCon "None") () (EApp (EVar "fst") (EVar "pr"))))) (DoLet false false (PVar "scope") (EApp (EApp (EVar "openExistentialScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EApp (EVar "takeOpenedExistentials") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit)))) (DoExpr (EApp (EApp (EApp (EVar "settlePatLits") (EFieldAccess (EVar "env") "teDyn")) (EVar "None")) (EVar "lits"))) (DoExpr (EIf (EVar "judge") (EApp (EApp (EApp (EVar "checkBinderPats") (EVar "env")) (EVar "params")) (EVar "pats")) (ELit LUnit))) (DoLet false false (PTuple (PVar "bodyTy") (PVar "bodyEff")) (EApp (EApp (EApp (EVar "captureEffects") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "curEffect")) (EApp (EVar "joinCellOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph"))) (ELam (PWild) (EBlock (DoLet false false (PVar "bodyEnv") (EApp (EApp (EApp (EVar "extendPatVars") (EVar "env")) (EVar "pats")) (EApp (EVar "snd") (EVar "pr")))) (DoExpr (EMatch (EVar "expected") (arm (PCon "Some" (PVar "want")) () (EMatch (EApp (EApp (EVar "resultAfterArrows") (EVar "arity")) (EVar "want")) (arm (PCon "Some" (PVar "result")) () (EApp (EApp (EApp (EVar "inferChecked") (EVar "bodyEnv")) (EVar "body")) (EVar "result"))) (arm (PCon "None") () (EApp (EApp (EVar "infer") (EVar "bodyEnv")) (EVar "body"))))) (arm (PCon "None") () (EApp (EApp (EVar "infer") (EVar "bodyEnv")) (EVar "body"))))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "closeExistentialScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "scope")) (EVar "bodyTy")) (EApp (EVar "exprLoc") (EVar "body")))) (DoLet false false (PVar "force") (EIf (EApp (EVar "isEmptyL") (EVar "pats")) (EVar "bodyEff") (EVar "pureRow"))) (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "bodyArrows") (EVar "params")) (EVar "bodyEff")) (EVar "bodyTy"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordClauseFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "body")) (EVar "arity")) (EApp (EApp (EVar "optionOr") (EVar "own")) (EVar "expected")))) (DoExpr (ETuple (EVar "own") (EVar "force")))))
(DTypeSig false "isDoLoweredAndThenCallee" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isDoLoweredAndThenCallee" ((PCon "EApp" (PVar "callee") PWild)) (EApp (EVar "isDoLoweredAndThenCalleeExpr") (EVar "callee")))
(DFunDef false "isDoLoweredAndThenCallee" (PWild) (EVar "False"))
(DTypeSig false "isDoLoweredAndThenCalleeExpr" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isDoLoweredAndThenCalleeExpr" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "isDoLoweredAndThenCalleeExpr") (EVar "e")))
(DFunDef false "isDoLoweredAndThenCalleeExpr" ((PCon "EDoOrigin" PWild (PCon "EVar" (PVar "x")))) (EApp (EVar "isDoBindMethod") (EVar "x")))
(DFunDef false "isDoLoweredAndThenCalleeExpr" ((PCon "EDoOrigin" PWild (PCon "ERef" (PVar "x") PWild))) (EApp (EVar "isDoBindMethod") (EVar "x")))
(DFunDef false "isDoLoweredAndThenCalleeExpr" ((PCon "EDoOrigin" PWild (PCon "EMethodAt" (PVar "x") PWild PWild))) (EApp (EVar "isDoBindMethod") (EVar "x")))
(DFunDef false "isDoLoweredAndThenCalleeExpr" ((PCon "EDoOrigin" PWild (PCon "EDictAt" (PVar "x") PWild PWild))) (EApp (EVar "isDoBindMethod") (EVar "x")))
(DFunDef false "isDoLoweredAndThenCalleeExpr" (PWild) (EVar "False"))
(DTypeSig false "isDoBindMethod" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isDoBindMethod" ((PVar "x")) (EBinOp "||" (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "andThen"))) (EVar "x")) (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "deferThen"))) (EVar "x"))))
(DTypeSig false "tupleArgElems" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Expr")))))
(DFunDef false "tupleArgElems" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "tupleArgElems") (EVar "e")))
(DFunDef false "tupleArgElems" ((PCon "ETuple" (PVar "es"))) (EApp (EVar "Some") (EVar "es")))
(DFunDef false "tupleArgElems" (PWild) (EVar "None"))
(DTypeSig false "tupleCallSpanLoc" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "tupleCallSpanLoc" ((PVar "f") (PVar "x")) (EMatch (ETuple (EApp (EVar "exprLoc") (EVar "f")) (EApp (EVar "exprLoc") (EVar "x"))) (arm (PTuple (PCon "Some" (PCon "Loc" (PVar "file") (PVar "sl") (PVar "sc") PWild PWild)) (PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec")))) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")))) (arm PWild () (EVar "None"))))
(DTypeSig false "buildTupleCallHint" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String")))))))))
(DFunDef false "buildTupleCallHint" ((PVar "name") (PVar "es") (PVar "f") (PVar "x")) (EMatch (EApp (EVar "renderCallArgs") (EVar "es")) (arm (PCon "Some" (PVar "parts")) () (EBlock (DoLet false false (PVar "argsCsv") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "parts"))) (DoLet false false (PVar "argsSpaced") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EVar "parts"))) (DoLet false false (PVar "spread") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "argsSpaced"))) (ELit (LString "")))) (DoLet false false (PVar "help") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Medaka calls functions with spaces, not parentheses: `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "("))) (EApp (EVar "$core.display") (EVar "argsCsv"))) (ELit (LString ")` passes the single tuple `("))) (EApp (EVar "$core.display") (EVar "argsCsv"))) (ELit (LString ")`; did you mean `"))) (EApp (EVar "$core.display") (EVar "spread"))) (ELit (LString "`?")))) (DoLet false false (PVar "fix") (EApp (EApp (EMethodRef "map") (ELam ((PVar "span")) (ETuple (EVar "span") (EVar "spread")))) (EApp (EApp (EVar "tupleCallSpanLoc") (EVar "f")) (EVar "x")))) (DoExpr (ETuple (EVar "help") (EVar "fix"))))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "n") (EApp (EVar "listLen") (EVar "es"))) (DoLet false false (PVar "help") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Medaka calls functions with spaces, not parentheses: `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "(...)` passes one "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "-tuple, not "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " arguments; separate them with spaces, as in `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " x y`")))) (DoExpr (ETuple (EVar "help") (EVar "None")))))))
(DTypeSig false "tupleCallShapeHint" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String")))))))))
(DFunDef false "tupleCallShapeHint" ((PVar "f") (PVar "x") (PVar "ft")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "tupleArgElems") (EVar "x"))) (ELam ((PVar "es")) (ELet false (PVar "n") (EApp (EVar "listLen") (EVar "es")) (ELet false (PVar "arity") (EApp (EVar "funArity") (EVar "ft")) (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (ELit (LInt 2))) (EBinOp "<" (EVar "arity") (EVar "n"))) (EVar "None") (EIf (EBinOp "&&" (EBinOp ">" (EVar "arity") (EVar "n")) (EApp (EVar "isNone") (EApp (EVar "domainHeadName") (EVar "ft")))) (EVar "None") (EIf (EApp (EApp (EVar "domainIsTupleOfArity") (EVar "ft")) (EVar "n")) (EVar "None") (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (EApp (EApp (EApp (EApp (EVar "buildTupleCallHint") (EVar "name")) (EVar "es")) (EVar "f")) (EVar "x")))) (EApp (EVar "appSpineName") (EVar "f")))))))))))
(DTypeSig false "domainHeadName" (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "domainHeadName" ((PVar "ft")) (EMatch (EApp (EVar "normalize") (EVar "ft")) (arm (PCon "TFun" (PVar "dom") PWild PWild) () (EApp (EVar "headTyconNameMono") (EVar "dom"))) (arm PWild () (EVar "None"))))
(DTypeSig false "containerParamIsThenable" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "containerParamIsThenable" ((PVar "env") (PVar "ft")) (EMatch (EApp (EVar "normalize") (EVar "ft")) (arm (PCon "TFun" (PVar "dom") PWild PWild) () (EMatch (EApp (EVar "normalize") (EVar "dom")) (arm (PCon "TApp" (PVar "h") PWild) () (EBlock (DoLet false false (PVar "ids") (EApp (EVar "monoUnboundIds") (EVar "h"))) (DoLet false false (PVar "thenableIds") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "o")) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName") (ELit (LString "Thenable"))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "args")) (EListLit)))) (EApp (EApp (EVar "callUOblsWindow") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit (LInt 0))))) (DoExpr (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "thenableIds")))) (EVar "ids"))))) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "inferApp" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferApp" ((PVar "env") (PVar "appExpr") (PVar "ft") (PVar "xt")) (EBlock (DoLet false false (PVar "r") (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EMatch (EApp (EVar "headTyconNameMono") (EVar "ft")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "inferAppNotFunction") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "appExpr")) (EVar "ft")) (EVar "xt")) (EVar "r"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "containerParamScalarArg") (EVar "ft")) (EVar "xt")) (arm (PCon "Some" (PVar "scalarTy")) () (EBlock (DoLet false false (PVar "isDoBind") (EApp (EVar "isDoLoweredAndThenCallee") (EVar "appExpr"))) (DoLet false false (PVar "isUnitDo") (EBinOp "&&" (EVar "isDoBind") (EBinOp "==" (EVar "scalarTy") (ELit (LString "Unit"))))) (DoLet false false (PVar "isDeferred") (EBinOp "&&" (EVar "isDoBind") (EApp (EVar "doChainIsDeferred") (EVar "appExpr")))) (DoLet false false (PVar "isThenable") (EApp (EApp (EVar "containerParamIsThenable") (EVar "env")) (EVar "ft"))) (DoLet false false (PVar "msg") (EIf (EVar "isDoBind") (EApp (EApp (EVar "doBindArgMsg") (EVar "isDeferred")) (EVar "scalarTy")) (EIf (EVar "isThenable") (EApp (EApp (EVar "thenableArgMsg") (EApp (EVar "appSpineName") (EVar "appExpr"))) (EVar "scalarTy")) (EApp (EApp (EVar "containerArgMsg") (EApp (EVar "appSpineName") (EVar "appExpr"))) (EVar "scalarTy"))))) (DoLet false false (PVar "hint") (EIf (EVar "isDoBind") (EApp (EApp (EVar "doBindArgHint") (EVar "isDeferred")) (EVar "scalarTy")) (EIf (EVar "isThenable") (EApp (EVar "thenableArgHint") (EVar "scalarTy")) (EApp (EApp (EVar "containerArgHint") (EApp (EVar "appSpineName") (EVar "appExpr"))) (EVar "scalarTy"))))) (DoExpr (EIf (EBinOp "&&" (EVar "isUnitDo") (EApp (EVar "doUnitAlready") (EFieldAccess (EVar "env") "teDyn"))) (EApp (EApp (EVar "noteTypeErrorDetected") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "TTypeMismatch")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "appArgLoc") (EVar "appExpr"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcLoc"))) (EVar "msg")) (EVar "hint")) (EVar "None")))) (DoExpr (EIf (EVar "isUnitDo") (EApp (EApp (EDictApp "each") (ELam ((PVar "doCtx")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "doCtx") "doUnitReported")) (EVar "True")))) (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcDo")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "ft")) (EVar "xt"))) (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "r")) (EVar "r"))) (DoExpr (EVar "r")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "appArgLoc") (EVar "appExpr"))) (EVar "env"))) (DoLet false false (PVar "eff") (EApp (EApp (EApp (EApp (EApp (EVar "applicationRow") (EVar "at")) (EVar "appExpr")) (EVar "ft")) (EVar "xt")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "performEffect") (EFieldAccess (EFieldAccess (EVar "at") "teDyn") "dcModule")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "at") "teDyn") "dcModule") "mcCells") "curEffect")) (EVar "eff"))) (DoExpr (EApp (EApp (EVar "notePerformSite") (EVar "env")) (EVar "eff"))) (DoExpr (EVar "r"))))))))))
(DTypeSig false "noteDoStatement" (TyFun (TyCon "DynCtx") (TyCon "Unit")))
(DFunDef false "noteDoStatement" ((PVar "dyn")) (EMatch (ETuple (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc") (EFieldAccess (EVar "dyn") "dcDo")) (arm (PTuple (PCon "Some" (PVar "at")) (PCon "Some" (PVar "block"))) () (EApp (EApp (EApp (EVar "noteExprPart") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "at")) (EFieldAccess (EVar "block") "doLoc"))) (arm PWild () (ELit LUnit))))
(DTypeSig false "doUnitAlready" (TyFun (TyCon "DynCtx") (TyCon "Bool")))
(DFunDef false "doUnitAlready" ((PVar "dyn")) (EMatch (EFieldAccess (EVar "dyn") "dcDo") (arm (PCon "Some" (PVar "doCtx")) () (EUnOp "!" (EFieldAccess (EVar "doCtx") "doUnitReported"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "argumentInto" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Expr")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "argumentInto" ((PVar "env") (PVar "arg") (PVar "dom") (PVar "xt")) (EApp (EApp (EApp (EApp (EApp (EVar "argumentIntoOrd") (EVar "False")) (EVar "env")) (EVar "arg")) (EVar "dom")) (EVar "xt")))
(DTypeSig false "argumentIntoOrd" (TyFun (TyCon "Bool") (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Expr")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "argumentIntoOrd" ((PVar "valueFirst") (PVar "env") (PVar "arg") (PVar "dom") (PVar "xt")) (EBlock (DoExpr (EMatch (EVar "arg") (arm (PCon "Some" (PVar "e")) () (EApp (EApp (EApp (EApp (EVar "recordValueFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "e")) (EVar "dom")) (EVar "xt"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EMatch (EApp (EVar "normalize") (EVar "dom")) (arm (PCon "TQual" (PVar "d") (PVar "q")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "unknownAtSlot") (EFieldAccess (EVar "env") "teDyn")) (EVar "xt")) (EVar "d")) (EVar "q"))) (DoLet false false (PTuple (PVar "mistyped") PWild) (EApp (EApp (EVar "erredDuring") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoOrd") (EFieldAccess (EVar "env") "teDyn")) (EVar "valueFirst")) (EVar "True")) (EVar "d")) (EVar "xt"))))) (DoExpr (EIf (EApp (EVar "not") (EVar "mistyped")) (EApp (EApp (EApp (EApp (EVar "wantSlotAuthority") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "xt")) (EApp (EApp (EApp (EApp (EApp (EVar "argumentAuthority") (EApp (EVar "fieldTypeOf") (EFieldAccess (EVar "env") "teDyn"))) (EVar "env")) (EApp (EVar "authDomainTop") (EVar "q"))) (EVar "arg")) (EVar "xt"))) (EVar "q")) (ELit LUnit))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoOrd") (EFieldAccess (EVar "env") "teDyn")) (EVar "valueFirst")) (EVar "True")) (EVar "dom")) (EVar "xt")))))))
(DTypeSig false "checkedInto" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "checkedInto" ((PVar "env") (PVar "e") (PVar "expected") (PVar "actual")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordValueFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "e")) (EVar "expected")) (EVar "actual"))) (DoExpr (EMatch (EApp (EVar "normalize") (EVar "expected")) (arm (PCon "TQual" PWild PWild) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "argumentInto") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprLoc") (EVar "e"))) (EVar "env"))) (EApp (EVar "Some") (EVar "e"))) (EVar "expected")) (EVar "actual"))) (DoExpr (EVar "expected")))) (arm PWild () (EVar "actual"))))))
(DTypeSig false "inferChecked" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "inferChecked" ((PVar "env") (PVar "e") (PVar "expected")) (EApp (EApp (EApp (EApp (EVar "checkedInto") (EVar "env")) (EVar "e")) (EVar "expected")) (EApp (EApp (EApp (EVar "inferExpected") (EVar "env")) (EVar "e")) (EVar "expected"))))
(DTypeSig false "appArgExpr" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))))
(DFunDef false "appArgExpr" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "appArgExpr") (EVar "e")))
(DFunDef false "appArgExpr" ((PCon "EApp" PWild (PVar "x"))) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "appArgExpr" (PWild) (EVar "None"))
(DTypeSig false "appCalleeExpr" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))))
(DFunDef false "appCalleeExpr" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "appCalleeExpr") (EVar "e")))
(DFunDef false "appCalleeExpr" ((PCon "EApp" (PVar "f") PWild)) (EApp (EVar "Some") (EVar "f")))
(DFunDef false "appCalleeExpr" (PWild) (EVar "None"))
(DTypeSig false "applicationRow" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "EffRow")))))))
(DFunDef false "applicationRow" ((PVar "env") (PVar "appExpr") (PVar "ft") (PVar "xt") (PVar "result")) (EMatch (EApp (EVar "normalize") (EVar "ft")) (arm (PCon "TFun" (PVar "dom") (PVar "row") (PVar "res")) () (EBlock (DoLet false false (PVar "calleeDyn") (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcCallee" (EApp (EApp (EVar "calleeName") (EVar "env")) (EVar "appExpr")))))) (DoLet false false (PVar "argEnv") (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EVar "calleeDyn") ((fa "dcArgument" (EApp (EVar "Some") (EApp (EApp (EApp (EVar "WholeArgument") (EVar "appExpr")) (EVar "dom")) (EVar "xt")))))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "argumentInto") (EVar "argEnv")) (EApp (EVar "appArgExpr") (EVar "appExpr"))) (EVar "dom")) (EVar "xt"))) (DoExpr (EApp (EApp (EApp (EVar "bindFrom") (EVar "calleeDyn")) (EVar "result")) (EVar "res"))) (DoExpr (EApp (EApp (EApp (EVar "recordCalleeBound") (EVar "env")) (EVar "appExpr")) (EVar "row"))) (DoExpr (EVar "row")))) (arm PWild () (EBlock (DoLet false false (PVar "unknown") (EApp (EApp (EVar "openRow") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EVar "ft")) (EApp (EApp (EApp (EVar "TFun") (EVar "xt")) (EVar "unknown")) (EVar "result")))) (DoExpr (EApp (EApp (EApp (EVar "recordCalleeBound") (EVar "env")) (EVar "appExpr")) (EVar "unknown"))) (DoExpr (EVar "unknown"))))))
(DTypeSig false "recordCalleeBound" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "recordCalleeBound" ((PVar "env") (PVar "appExpr") (PVar "row")) (EIf (EApp (EVar "not") (EApp (EVar "rowMayBoundCall") (EVar "row"))) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EDictApp "each") (ELam ((PVar "callee")) (EApp (EApp (EApp (EApp (EApp (EVar "recordCallFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcForcing")) (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcBody")) (EVar "callee")) (EVar "row")))) (EApp (EVar "appCalleeExpr") (EVar "appExpr"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "inBodyOf" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyFun (TyCon "TcEnv") (TyCon "TcEnv")))))
(DFunDef false "inBodyOf" ((PList) PWild (PVar "env")) (EVar "env"))
(DFunDef false "inBodyOf" (PWild (PVar "body") (PVar "env")) (EBlock (DoLet false false (PVar "dyn") (EFieldAccess (EVar "env") "teDyn")) (DoExpr (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EVar "dyn") ((fa "dcForcing" (EVar "False")) (fa "dcBody" (EApp (EVar "Some") (EVar "body")))))))))))
(DTypeSig false "inferAppNotFunction" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))))
(DFunDef false "inferAppNotFunction" ((PVar "mctx") (PVar "appExpr") (PVar "ft") (PVar "xt") (PVar "r")) (EBlock (DoLet false false (PVar "applied") (EApp (EVar "appSpineArgCount") (EVar "appExpr"))) (DoLet false false (PVar "takes") (EBinOp "-" (EVar "applied") (ELit (LInt 1)))) (DoLet false false (PVar "loc") (EApp (EApp (EVar "appSpanLoc") (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "appExpr"))) (DoExpr (EMatch (EApp (EApp (EMethodRef "map") (EVar "calleeSpelling")) (EApp (EVar "appSpineName") (EVar "appExpr"))) (arm (PCon "Some" (PVar "name")) () (EIf (EBinOp ">=" (EVar "takes") (ELit (LInt 1))) (EApp (EApp (EApp (EVar "pushTypeError") (EApp (EApp (EVar "mctxAt") (EVar "loc")) (EVar "mctx"))) (EVar "TNotAFunction")) (EApp (EApp (EApp (EVar "overAppliedMsg") (EVar "name")) (EVar "takes")) (EVar "applied"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TNotAFunction")) (EVar "loc")) (EApp (EApp (EVar "notAFunctionMsgFor") (EApp (EVar "Some") (EVar "name"))) (EApp (EApp (EVar "ppTypeHere") (EVar "mctx")) (EVar "ft")))) (EBinOp "|>" (EApp (EVar "wordOperatorOf") (EVar "appExpr")) (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "notAFunctionHint") (EApp (EVar "Some") (EVar "name"))))))) (EVar "None")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TNotAFunction")) (EVar "loc")) (EApp (EVar "notAFunctionMsg") (EApp (EApp (EVar "ppTypeHere") (EVar "mctx")) (EVar "ft")))) (EBinOp "|>" (EApp (EVar "wordOperatorOf") (EVar "appExpr")) (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "notAFunctionHint") (EVar "None")))))) (EVar "None"))))) (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EVar "mctx")) (EVar "r")) (EVar "xt"))) (DoExpr (EVar "r"))))
(DTypeSig false "wordOperatorOf" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "wordOperatorOf" ((PVar "app")) (EMatch (EApp (EVar "stripLocE") (EVar "app")) (arm (PCon "EApp" (PVar "f") (PVar "x")) () (EMatch (EApp (EVar "stripLocE") (EVar "x")) (arm (PCon "EVar" (PVar "name")) () (EApp (EApp (EVar "orElseOpt") (EApp (EVar "wordOperatorHint") (EVar "name"))) (EApp (EVar "wordOperatorOf") (EVar "f")))) (arm PWild () (EApp (EVar "wordOperatorOf") (EVar "f"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "inferLam" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "Mono")))))
(DFunDef false "inferLam" ((PVar "env") (PVar "pats") (PVar "body")) (EApp (EApp (EApp (EApp (EVar "inferLamChecked") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprLoc") (EVar "body"))) (EVar "env"))) (EVar "None")) (EVar "pats")) (EVar "body")))
(DTypeSig false "inferLet" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Mono"))))))))
(DFunDef false "inferLet" ((PVar "env") (PVar "want") (PVar "isFun") (PVar "pat") (PVar "e1") (PVar "e2")) (EIf (EVar "isFun") (EMatch (EVar "pat") (arm (PCon "PVar" (PVar "x") (PVar "xloc") (PVar "bid")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferRecLet") (EVar "env")) (EVar "want")) (EVar "x")) (EApp (EVar "Some") (EVar "xloc"))) (EVar "bid")) (EVar "e1")) (EVar "e2"))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EVar "inferLetSimple") (EVar "env")) (EVar "want")) (EVar "pat")) (EVar "e1")) (EVar "e2")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "inferLetSimple") (EVar "env")) (EVar "want")) (EVar "pat")) (EVar "e1")) (EVar "e2")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "inferRecLet" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "BinderId") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Mono")))))))))
(DFunDef false "inferRecLet" ((PVar "outer") (PVar "want") (PVar "x") (PVar "xloc") (PVar "bid") (PVar "e1") (PVar "e2")) (EBlock (DoLet false false (PVar "env") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "e1"))) (EVar "outer"))) (DoExpr (EApp (EApp (EApp (EVar "checkRecBindNonFunction") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EVar "e1"))) (DoExpr (EApp (EApp (EVar "enterLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "oblN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls"))) (DoLet false false (PVar "callN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "obls"))) (DoLet false false (PVar "dictN0") (EApp (EApp (EVar "goalsMark") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (ELit LUnit))) (DoLet false false (PVar "lscope") (EApp (EApp (EVar "openLocalScopeIf") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x"))) (DoLet false false (PTuple (PVar "t1") (PVar "residuals")) (EApp (EApp (EApp (EVar "inferRecursiveValue") (EVar "env")) (EVar "x")) (EVar "e1"))) (DoExpr (EApp (EApp (EVar "closeLocalScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "lscope"))) (DoExpr (EApp (EApp (EVar "exitLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "sch") (EApp (EApp (EApp (EApp (EApp (EVar "genLocalBinding") (EFieldAccess (EVar "env") "teDyn")) (ERecordCreate "GoalMarks" ((fa "gmGoals" (EVar "dictN0")) (fa "gmObls" (EVar "oblN0")) (fa "gmCalls" (EVar "callN0"))))) (EApp (EApp (EVar "residualsOf") (ELit (LInt 0))) (EVar "residuals"))) (EVar "True")) (EVar "t1"))) (DoLet false false (PVar "context") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerLocalScheme") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EVar "sch")) (EVar "oblN0")) (EVar "callN0")) (EVar "dictN0"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordLocalBind") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EVar "xloc")) (EVar "bid")) (EVar "t1")) (EVar "context"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "registerLocalAbsIf") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EVar "lscope")) (EVar "sch")) (EApp (EApp (EApp (EVar "localAbsSlots") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "oblN0")) (EVar "callN0")))) (DoExpr (EApp (EApp (EApp (EVar "inferTails") (EApp (EApp (EVar "envAt") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "outer") "teDyn") "dcModule") "mcLoc")) (EApp (EApp (EApp (EVar "seedAlphaLets") (EApp (EApp (EApp (EVar "extendLocalVar") (EVar "env")) (EVar "x")) (EVar "sch"))) (EVar "x")) (EVar "e1")))) (EVar "want")) (EVar "e2")))))
(DTypeSig false "inferRecursiveValue" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyTuple (TyCon "Mono") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "AuthResidual"))))))))
(DFunDef false "inferRecursiveValue" ((PVar "env") (PVar "name") (PVar "expr")) (EBlock (DoExpr (EApp (EApp (EVar "beginEffectSummaryScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "arity") (EApp (EVar "sourceBindingArity") (EVar "expr"))) (DoLet false false (PVar "owned") (EApp (EApp (EApp (EVar "newBindingSummary") (EVar "arity")) (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule"))) (EApp (EVar "freshEffectSummary") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")))) (DoLet false false (PVar "envSelf") (EApp (EApp (EApp (EVar "extendLocalVar") (EVar "env")) (EVar "name")) (EApp (EVar "monoScheme") (EFieldAccess (EVar "owned") "bsRecursiveValue")))) (DoLet false false (PTuple (PVar "actual") (PVar "immediate")) (EApp (EApp (EApp (EVar "captureEffects") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "curEffect")) (EApp (EVar "joinCellOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph"))) (ELam (PWild) (EApp (EApp (EVar "infer") (EVar "envSelf")) (EVar "expr"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifySourceDomains") (EFieldAccess (EVar "env") "teDyn")) (EListLit)) (EVar "arity")) (EFieldAccess (EVar "owned") "bsValue")) (EVar "actual"))) (DoExpr (EApp (EApp (EApp (EVar "publishProducedResults") (EFieldAccess (EVar "env") "teDyn")) (EVar "owned")) (EListLit (ETuple (EApp (EVar "exprLoc") (EVar "expr")) (EVar "actual"))))) (DoExpr (EApp (EApp (EApp (EVar "recordEffectBody") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EVar "owned") "bsBody")) (EIf (EBinOp "==" (EVar "arity") (ELit (LInt 0))) (EVar "immediate") (EApp (EApp (EVar "bodyRowAt") (EVar "arity")) (EVar "actual"))))) (DoExpr (EApp (EApp (EVar "checkRecursiveValue") (EFieldAccess (EVar "env") "teDyn")) (EVar "owned"))) (DoLet false false (PVar "residuals") (EApp (EApp (EApp (EVar "finishValueEffectsKeeping") (EFieldAccess (EVar "env") "teDyn")) (EVar "NumBoundaryOwnedMember")) (EListLit (ETuple (EVar "True") (EFieldAccess (EVar "owned") "bsValue"))))) (DoExpr (EApp (EApp (EApp (EVar "performEffect") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "curEffect")) (EVar "immediate"))) (DoExpr (ETuple (EFieldAccess (EVar "owned") "bsValue") (EVar "residuals")))))
(DTypeSig false "sourceBindingArity" (TyFun (TyCon "Expr") (TyCon "Int")))
(DFunDef false "sourceBindingArity" ((PCon "ELoc" PWild (PVar "expr"))) (EApp (EVar "sourceBindingArity") (EVar "expr")))
(DFunDef false "sourceBindingArity" ((PCon "EDoOrigin" PWild (PVar "expr"))) (EApp (EVar "sourceBindingArity") (EVar "expr")))
(DFunDef false "sourceBindingArity" ((PCon "EAnnot" (PVar "expr") PWild)) (EApp (EVar "sourceBindingArity") (EVar "expr")))
(DFunDef false "sourceBindingArity" ((PCon "EHeadAnnot" (PVar "expr") PWild)) (EApp (EVar "sourceBindingArity") (EVar "expr")))
(DFunDef false "sourceBindingArity" ((PCon "ELetGroup" PWild (PVar "expr"))) (EApp (EVar "sourceBindingArity") (EVar "expr")))
(DFunDef false "sourceBindingArity" ((PCon "ELam" (PVar "pats") PWild)) (EApp (EVar "listLen") (EVar "pats")))
(DFunDef false "sourceBindingArity" (PWild) (ELit (LInt 0)))
(DTypeSig false "registerLocalScheme" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "VecObl")))))))))
(DFunDef false "registerLocalScheme" ((PVar "mctx") (PVar "x") (PVar "sch") (PVar "oblN0") (PVar "callN0") (PVar "_dictN0")) (EBlock (DoExpr (EApp (EApp (EVar "declareQuantified") (EVar "mctx")) (EVar "sch"))) (DoLet false false (PVar "addedObls") (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "oblN0"))) (DoLet false false (PVar "callOblsDelta") (EApp (EApp (EVar "liveCallObls") (EVar "mctx")) (EVar "callN0"))) (DoLet false false (PVar "context") (EApp (EApp (EApp (EApp (EVar "registerLocalContext") (EVar "mctx")) (EVar "x")) (EVar "sch")) (EApp (EApp (EApp (EVar "inferredContext") (EVar "mctx")) (EVar "callOblsDelta")) (EVar "addedObls")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "refuseOpenedContext") (EVar "mctx")) (EVar "callOblsDelta")) (EVar "addedObls")) (EVar "context"))) (DoExpr (EVar "context"))))
(DTypeSig false "registerLocalContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "VecObl"))) (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "registerLocalContext" ((PVar "mctx") (PVar "x") (PVar "sch") (PVar "contextOver")) (EBlock (DoExpr (EApp (EApp (EVar "deferQuantified") (EVar "mctx")) (EVar "sch"))) (DoLet false false (PVar "context") (EApp (EVar "contextOver") (EApp (EVar "schemeIds") (EVar "sch")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordSchemeContext") (EVar "mctx")) (EVar "omEmpty")) (EVar "x")) (EVar "context"))) (DoExpr (EVar "context"))))
(DTypeSig false "declareQuantified" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Scheme") (TyCon "Unit"))))
(DFunDef false "declareQuantified" ((PVar "mctx") (PVar "sch")) (EApp (EApp (EVar "declareRigidVars") (EVar "mctx")) (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EApp (EVar "schemeIds") (EVar "sch")))))
(DTypeSig false "inferLetSimple" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Mono")))))))
(DFunDef false "inferLetSimple" ((PVar "outer") (PVar "want") (PVar "pat") (PVar "e1") (PVar "e2")) (EBlock (DoLet false false (PVar "env") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "e1"))) (EVar "outer"))) (DoExpr (EApp (EApp (EVar "enterLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "beginEffectSummaryScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "oblN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls"))) (DoLet false false (PVar "callN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "obls"))) (DoLet false false (PVar "dictN0") (EApp (EApp (EVar "goalsMark") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (ELit LUnit))) (DoLet false false (PVar "lscope") (EMatch (EVar "pat") (arm (PCon "PVar" (PVar "x") PWild PWild) () (EApp (EApp (EVar "openLocalScopeIf") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x"))) (arm PWild () (EVar "None")))) (DoLet false false (PTuple (PVar "t1") (PVar "evaluated")) (EApp (EApp (EVar "inferEvaluated") (EVar "env")) (EVar "e1"))) (DoExpr (EApp (EApp (EVar "closeLocalScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "lscope"))) (DoLet false false (PVar "residuals") (EApp (EApp (EApp (EVar "finishValueEffectsKeeping") (EFieldAccess (EVar "env") "teDyn")) (EVar "NumBoundaryOwnedMember")) (EListLit (ETuple (EBinOp "&&" (EApp (EVar "patIsVar") (EVar "pat")) (EApp (EApp (EVar "isNonexpansive") (EVar "env")) (EVar "e1"))) (EVar "t1"))))) (DoExpr (EApp (EApp (EVar "exitLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferLetBody") (EVar "env")) (EVar "want")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "outer") "teDyn") "dcModule") "mcLoc")) (EVar "pat")) (EVar "t1")) (EVar "evaluated")) (EVar "residuals")) (EVar "e1")) (EVar "e2")) (EVar "oblN0")) (EVar "callN0")) (EVar "dictN0")) (EVar "lscope")))))
(DTypeSig false "patIsVar" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "patIsVar" ((PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "patIsVar" (PWild) (EVar "False"))
(DTypeSig false "inferLetBody" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Pat") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "AuthResidual"))) (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "ScopeId")) (TyCon "Mono")))))))))))))))
(DFunDef false "inferLetBody" ((PVar "env") (PVar "want") (PVar "bodyLoc") (PCon "PVar" (PVar "x") (PVar "xloc") (PVar "bid")) (PVar "t1") (PVar "evaluated") (PVar "residuals") (PVar "e1") (PVar "e2") (PVar "oblN0") (PVar "callN0") (PVar "dictN0") (PVar "lscope")) (EBlock (DoLet false false (PVar "marks") (ERecordCreate "GoalMarks" ((fa "gmGoals" (EVar "dictN0")) (fa "gmObls" (EVar "oblN0")) (fa "gmCalls" (EVar "callN0"))))) (DoLet false false (PVar "sch") (EApp (EApp (EApp (EApp (EApp (EVar "genLocalBinding") (EFieldAccess (EVar "env") "teDyn")) (EVar "marks")) (EApp (EApp (EVar "residualsOf") (ELit (LInt 0))) (EVar "residuals"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "localIsValue") (EVar "env")) (EVar "marks")) (EVar "x")) (EVar "bid")) (EVar "t1")) (EVar "evaluated")) (EListLit (EVar "e1")))) (EVar "t1"))) (DoLet false false (PVar "context") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerLocalScheme") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EVar "sch")) (EVar "oblN0")) (EVar "callN0")) (EVar "dictN0"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordLocalBind") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EApp (EVar "Some") (EVar "xloc"))) (EVar "bid")) (EVar "t1")) (EVar "context"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "registerLocalAbsIf") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EVar "lscope")) (EVar "sch")) (EApp (EApp (EApp (EVar "localAbsSlots") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "oblN0")) (EVar "callN0")))) (DoExpr (EApp (EApp (EApp (EVar "inferTails") (EApp (EApp (EVar "envAt") (EVar "bodyLoc")) (EApp (EApp (EApp (EApp (EVar "extendLocalLet") (EVar "env")) (EVar "x")) (EVar "sch")) (EVar "e1")))) (EVar "want")) (EVar "e2")))))
(DFunDef false "inferLetBody" ((PVar "env") (PVar "want") (PVar "bodyLoc") (PVar "pat") (PVar "t1") PWild PWild PWild (PVar "e2") PWild PWild PWild PWild) (EBlock (DoLet false false (PVar "lits") (EApp (EApp (EVar "takePatLits") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPat") (EVar "env")) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "bindPat") (EVar "env")) (EVar "pat")) (EApp (EVar "fst") (EVar "pr"))) (EVar "t1"))) (DoExpr (EApp (EApp (EApp (EVar "settlePatLits") (EFieldAccess (EVar "env") "teDyn")) (EApp (EVar "patLoc") (EVar "pat"))) (EVar "lits"))) (DoExpr (EApp (EApp (EApp (EVar "checkBinderPat") (EVar "env")) (EApp (EVar "fst") (EVar "pr"))) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EVar "inferTails") (EApp (EApp (EVar "envAt") (EVar "bodyLoc")) (EApp (EApp (EApp (EVar "extendPatVars") (EVar "env")) (EListLit (EVar "pat"))) (EApp (EVar "snd") (EVar "pr"))))) (EVar "want")) (EVar "e2")))))
(DTypeSig false "inferIf" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Mono")))))))
(DFunDef false "inferIf" ((PVar "env") (PVar "want") (PVar "c") (PVar "t") (PVar "e")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EApp (EApp (EVar "dynAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "c"))) (EFieldAccess (EVar "env") "teDyn"))) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "c"))) (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))) (DoLet false false (PVar "tt") (EApp (EApp (EApp (EVar "inferTails") (EVar "env")) (EVar "want")) (EVar "t"))) (DoLet false false (PVar "ee") (EApp (EApp (EApp (EVar "inferTails") (EVar "env")) (EVar "want")) (EVar "e"))) (DoLet false false (PVar "context") (EIf (EApp (EVar "isOmittedElse") (EVar "e")) (EVar "JoinElselessIf") (EVar "JoinIf"))) (DoLet false false (PVar "joined") (EApp (EApp (EApp (EVar "joinValueTypes") (EFieldAccess (EVar "env") "teDyn")) (EVar "context")) (EListLit (ETuple (EApp (EVar "exprLoc") (EVar "t")) (EVar "tt")) (ETuple (EApp (EVar "exprLoc") (EVar "e")) (EVar "ee"))))) (DoExpr (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EListLit (ETuple (EVar "t") (EVar "tt")) (ETuple (EVar "e") (EVar "ee")))) (EVar "joined"))) (DoExpr (EVar "joined"))))
(DTypeSig false "isOmittedElse" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isOmittedElse" ((PCon "ELit" (PCon "LUnit"))) (EVar "True"))
(DFunDef false "isOmittedElse" (PWild) (EVar "False"))
(DTypeSig false "publishProducedResults" (TyFun (TyCon "DynCtx") (TyFun (TyCon "BindingSummary") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono"))) (TyCon "Unit")))))
(DFunDef false "publishProducedResults" ((PVar "dyn") (PVar "owned") (PVar "values")) (EBlock (DoLet false false (PVar "results") (EApp (EApp (EMethodRef "map") (EApp (EVar "clauseResult") (EFieldAccess (EVar "owned") "bsArity"))) (EVar "values"))) (DoLet false false (PVar "produced") (EApp (EApp (EVar "optionOrFresh") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EApp (EVar "joinProducedEnvelope") (EApp (EApp (EApp (EVar "valueJoinOps") (EVar "dyn")) (EVar "JoinClause")) (ELam (PWild) (EApp (EVar "collectProducedSummary") (EFieldAccess (EVar "dyn") "dcModule"))))) (EVar "results")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "loc") (PVar "lower"))) (EApp (EApp (EApp (EApp (EVar "recordFileValueFlow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "loc")) (EVar "produced")) (EVar "lower")))) (EVar "results"))) (DoExpr (EMatch (EApp (EApp (EVar "resultAfterArrows") (EFieldAccess (EVar "owned") "bsArity")) (EFieldAccess (EVar "owned") "bsValue")) (arm (PCon "Some" (PVar "expected")) () (EApp (EApp (EApp (EVar "bindFrom") (EVar "dyn")) (EVar "expected")) (EVar "produced"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "binding source arity differs from its allocated shape"))))))))
(DTypeSig false "clauseResult" (TyFun (TyCon "Int") (TyFun (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono")) (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono")))))
(DFunDef false "clauseResult" ((PVar "arity") (PTuple (PVar "loc") (PVar "value"))) (EMatch (EApp (EApp (EVar "resultAfterArrows") (EVar "arity")) (EVar "value")) (arm (PCon "Some" (PVar "result")) () (ETuple (EVar "loc") (EVar "result"))) (arm (PCon "None") () (ETuple (EVar "loc") (EVar "value")))))
(DTypeSig false "inferProduced" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono"))))))
(DFunDef false "inferProduced" ((PVar "_env") (PList)) (EListLit))
(DFunDef false "inferProduced" ((PVar "env") (PCons (PVar "e") (PVar "es"))) (EBlock (DoLet false false (PVar "value") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))) (DoExpr (EBinOp "::" (ETuple (EApp (EVar "exprLoc") (EVar "e")) (EVar "value")) (EApp (EApp (EVar "inferProduced") (EVar "env")) (EVar "es"))))))
(DTypeSig false "inferEach" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "inferEach" ((PVar "_env") (PList)) (EListLit))
(DFunDef false "inferEach" ((PVar "env") (PCons (PVar "e") (PVar "es"))) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))) (DoExpr (EBinOp "::" (EVar "t") (EApp (EApp (EVar "inferEach") (EVar "env")) (EVar "es"))))))
(DTypeSig false "inferTuple" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Mono"))))
(DFunDef false "inferTuple" ((PVar "env") (PVar "es")) (EBlock (DoLet false false (PVar "members") (EApp (EApp (EVar "zipL") (EVar "es")) (EApp (EApp (EVar "inferEach") (EVar "env")) (EVar "es")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "member")) (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EListLit (EVar "member"))) (EApp (EVar "snd") (EVar "member"))))) (EVar "members"))) (DoExpr (EApp (EVar "tupleMono") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "members"))))))
(DTypeSig false "inferListLit" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Mono"))))
(DFunDef false "inferListLit" ((PVar "env") (PVar "es")) (EBlock (DoLet false false (PVar "produced") (EApp (EApp (EVar "inferProduced") (EVar "env")) (EVar "es"))) (DoLet false false (PVar "elem") (EApp (EApp (EApp (EVar "joinValueTypes") (EFieldAccess (EVar "env") "teDyn")) (EVar "JoinList")) (EVar "produced"))) (DoExpr (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EApp (EApp (EVar "zipL") (EVar "es")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "produced")))) (EDictApp "elem"))) (DoExpr (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "List")))) (EDictApp "elem")))))
(DTypeSig false "storedAt" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Expr") (TyCon "Mono"))) (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "storedAt" ((PVar "env") (PVar "members") (PVar "elem")) (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "e") (PVar "ty"))) (EApp (EApp (EApp (EApp (EVar "recordValueFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "e")) (EDictApp "elem")) (EVar "ty")))) (EVar "members")))
(DTypeSig false "inferAnnot" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Ty") (TyCon "Mono")))))
(DFunDef false "inferAnnot" ((PVar "env") (PVar "e") (PVar "ty")) (EIf (EApp (EVar "isEmptyL") (EApp (EVar "tyVarNames") (EVar "ty"))) (EBlock (DoExpr (EApp (EApp (EVar "checkAnnotationRow") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "ty"))) (DoLet false false (PTuple (PVar "annot") PWild PWild) (EApp (EApp (EVar "astTypeFreshTbl") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "ty"))) (DoExpr (EApp (EApp (EApp (EVar "inferAscribed") (EVar "env")) (EVar "e")) (EVar "annot"))) (DoExpr (EVar "annot"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "inferAnnotOverVars") (EVar "env")) (EVar "e")) (EVar "ty")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "inferAscribed" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "inferAscribed" ((PVar "env") (PVar "e") (PVar "annot")) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EApp (EVar "inferExpected") (EVar "env")) (EVar "e")) (EVar "annot"))) (DoLet false false (PVar "apart") (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcDo" (EVar "None")))))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "argumentIntoOrd") (EVar "True")) (EVar "apart")) (EApp (EVar "Some") (EVar "e"))) (EVar "annot")) (EVar "t")))))
(DTypeSig false "inferAnnotOverVars" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Ty") (TyCon "Mono")))))
(DFunDef false "inferAnnotOverVars" ((PVar "env") (PVar "e") (PVar "ty")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "oblN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls"))) (DoLet false false (PVar "callN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls"))) (DoLet false false (PVar "lits0") (EApp (EVar "listLen") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "patLitDeferred") "value"))) (DoExpr (EApp (EApp (EVar "enterLevel") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "checkAnnotationRow") (EVar "mctx")) (EVar "ty"))) (DoLet false false (PTuple (PVar "annot") (PVar "written") (PVar "sigVars")) (EApp (EApp (EVar "astTypeFreshTbl") (EVar "mctx")) (EVar "ty"))) (DoLet false false (PVar "given") (EApp (EApp (EApp (EApp (EVar "writtenPredicates") (EVar "mctx")) (EVar "ty")) (EVar "written")) (EVar "sigVars"))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EVar "openAnnotationScope") (EVar "mctx")) (EVar "annot")) (EVar "given"))) (DoExpr (EApp (EApp (EApp (EVar "inferAscribed") (EVar "env")) (EVar "e")) (EVar "annot"))) (DoExpr (EApp (EApp (EVar "settlePendingJoins") (EFieldAccess (EVar "env") "teDyn")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value"))) (DoExpr (EApp (EApp (EVar "settleFieldReads") (EVar "mctx")) (EVar "False"))) (DoLet false false (PVar "own") (EApp (EApp (EVar "filterList") (EBinOp ">>" (EVar "snd") (EApp (EVar "standsAtLevel") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")))) (EVar "written"))) (DoExpr (EApp (EApp (EApp (EVar "settlePatLitsSince") (EFieldAccess (EVar "env") "teDyn")) (EVar "lits0")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "own")))) (DoExpr (EApp (EApp (EApp (EVar "checkAnnotTooGeneral") (EVar "mctx")) (EVar "ty")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "written")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "checkAnnotatedGoals") (EVar "env")) (ETuple (EVar "ty") (EVar "own") (EVar "given"))) (EVar "scope")) (EVar "oblN0")) (EVar "callN0"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "given")) (EApp (EApp (EVar "closeScope") (EVar "mctx")) (ELit LUnit)) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "exitLevel") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "annot"))) (DoExpr (EVar "annot"))))
(DTypeSig false "openAnnotationScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyCon "ScopeId")))))
(DFunDef false "openAnnotationScope" ((PVar "mctx") PWild (PList)) (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit)))
(DFunDef false "openAnnotationScope" ((PVar "mctx") (PVar "annot") (PVar "given")) (EBlock (DoLet false false (PVar "parent") (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "store") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EApp (EApp (EVar "Scopes.freshScope") (EVar "store")) (EApp (EVar "Some") (EVar "parent"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EFieldAccess (EApp (EApp (EVar "Scopes.scopeFrame") (EVar "store")) (EVar "parent")) "sfModuleId")) (EVar "AnnotationOwner"))) (DoLet false false PWild (EApp (EApp (EVar "declareContract") (EVar "mctx")) (ERecordCreate "DeclaredContract" ((fa "dclBy" (EVar "ByAnnotation")) (fa "dclScope" (EVar "scope")) (fa "dclHeads" (EListLit)) (fa "dclType" (EVar "annot")) (fa "dclForce" (EVar "pureRow")) (fa "dclContext" (EVar "given")))))) (DoExpr (EApp (EApp (EVar "openScope") (EVar "mctx")) (EVar "scope"))) (DoExpr (EVar "scope"))))
(DTypeSig false "checkAnnotatedGoals" (TyFun (TyCon "TcEnv") (TyFun (TyTuple (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (TyFun (TyCon "ScopeId") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))))
(DFunDef false "checkAnnotatedGoals" ((PVar "env") (PTuple (PVar "ty") (PVar "own") (PVar "given")) (PVar "scope") (PVar "oblN0") (PVar "callN0")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "annotation") (EListLit (ETuple (ELit (LString "")) (EVar "ty") (EVar "own")))) (DoLet false false (PVar "declared") (EApp (EVar "sccProtectedSignatureIds") (EVar "annotation"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "declared")) (ELit (LInt 0))) (ELit LUnit) (EBlock (DoLet false false (PVar "goals") (EBinOp "++" (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "oblN0")) (EApp (EApp (EVar "callUOblsWindow") (EVar "mctx")) (EVar "callN0")))) (DoLet false false (PVar "givens") (EApp (EApp (EVar "withKnownSupers") (EVar "mctx")) (EVar "given"))) (DoExpr (EApp (EApp (EApp (EVar "improveAnnotatedGoals") (EFieldAccess (EVar "env") "teDyn")) (EVar "declared")) (EVar "goals"))) (DoLet false true (PVar "mentionsOwn") (ELam ((PVar "args")) (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "id"))) (EVar "declared")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))) (DoExpr (EApp (EApp (EApp (EVar "equateGoalIndices") (EFieldAccess (EVar "env") "teDyn")) (EVar "declared")) (EApp (EApp (EVar "filterList") (EBinOp ">>" (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "mentionsOwn"))) (EVar "goals")))) (DoExpr (EApp (EApp (EApp (EVar "checkWrittenContext") (EVar "mctx")) (ERecordCreate "WrittenContext" ((fa "wcBinder" (EApp (EVar "DeclaredByAnnotation") (EVar "scope"))) (fa "wcVarMaps" (EVar "annotation")) (fa "wcVars" (EVar "declared")) (fa "wcRigid" (EVar "declared")) (fa "wcGivens" (EVar "givens")) (fa "wcReported" (EApp (EVar "gateRefutesSigned") (EVar "mctx")))))) (EVar "goals"))))))))
(DTypeSig false "writtenPredicates" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "SigVars") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))))
(DFunDef false "writtenPredicates" ((PVar "mctx") (PVar "ty") (PVar "tvs") (PVar "sigVars")) (EApp (EApp (EVar "declaredPredicateSlots") (EApp (EApp (EVar "constraintVarIfaceMonos") (EApp (EVar "sigConstraints") (EVar "ty"))) (EVar "tvs"))) (EApp (EApp (EApp (EApp (EVar "constraintVarArgMonos") (EVar "mctx")) (EApp (EVar "sigConstraintArgTys") (EVar "ty"))) (EVar "sigVars")) (EVar "tvs"))))
(DTypeSig false "standsAtLevel" (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "standsAtLevel" ((PVar "level") (PVar "t")) (EApp (EApp (EVar "allList") (EBinOp ">>" (EVar "snd") (ELam ((PVar "$sec$s")) (EBinOp ">=" (EVar "$sec$s") (EVar "level"))))) (EApp (EVar "monoUnboundVarLevels") (EVar "t"))))
(DTypeSig false "checkAnnotationRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Unit"))))
(DFunDef false "checkAnnotationRow" ((PVar "mctx") (PVar "ty")) (EMatch (EApp (EApp (EVar "signatureSpine") (EVar "mctx")) (EVar "ty")) (arm (POr (PCon "TyEffect" PWild PWild PWild) (PCon "TyConstrained" PWild (PCon "TyEffect" PWild PWild PWild))) () (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EApp (EVar "annotationRowMsg") (EVar "ty")))) (arm PWild () (ELit LUnit))))
(DTypeSig false "inferHeadAnnot" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Ty") (TyCon "Mono")))))
(DFunDef false "inferHeadAnnot" ((PVar "env") (PVar "e") (PVar "ty")) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))) (DoLet false false (PVar "annot") (EApp (EApp (EVar "headAnnotTy") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "ty"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EVar "t")) (EVar "annot"))) (DoExpr (EVar "t"))))
(DTypeSig false "inferPinnedAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferPinnedAt" ((PVar "env") (PVar "e") (PVar "ty") (PVar "expected")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "annot") (EApp (EApp (EVar "headAnnotTy") (EVar "mctx")) (EVar "ty"))) (DoExpr (EMatch (EApp (EVar "appSpineExpr") (EVar "e")) (arm (PTuple (PVar "hd") (PList (PVar "x"))) ((GBool (EApp (EApp (EApp (EVar "builtAt") (EVar "env")) (EVar "annot")) (EVar "expected")))) (EBlock (DoLet false false (PVar "oblN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls"))) (DoLet false false (PVar "callN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls"))) (DoLet false false (PVar "ft") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "hd"))) (DoExpr (EMatch (EApp (EApp (EVar "resultAfterArrows") (ELit (LInt 1))) (EVar "ft")) (arm (PCon "Some" (PVar "res")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EVar "res")) (EVar "annot"))) (DoExpr (EApp (EApp (EApp (EVar "determineKeeping") (EVar "mctx")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EApp (EVar "monoUnboundIds") (EVar "annot")))) (EVar "omEmpty"))) (EBinOp "++" (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "oblN0")) (EApp (EApp (EVar "callUOblsWindow") (EVar "mctx")) (EVar "callN0"))))))) (arm (PCon "None") () (ELit LUnit)))) (DoLet false false (PVar "dom") (EApp (EApp (EVar "funDomain") (EVar "mctx")) (EApp (EVar "normalize") (EVar "ft")))) (DoLet false false (PVar "t") (EApp (EApp (EApp (EApp (EApp (EVar "inferCall") (EVar "env")) (EVar "hd")) (EVar "x")) (EVar "ft")) (EApp (EApp (EApp (EApp (EVar "inferArgumentAt") (EVar "env")) (EApp (EApp (EVar "calleeName") (EVar "env")) (EVar "hd"))) (EVar "x")) (EVar "dom")))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EVar "t")) (EVar "annot"))) (DoExpr (EVar "t")))) (arm PWild () (EApp (EApp (EApp (EVar "inferHeadAnnot") (EVar "env")) (EVar "e")) (EVar "ty")))))))
(DTypeSig false "inferMatch" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Mono"))))))
(DFunDef false "inferMatch" ((PVar "env") (PVar "want") (PVar "scrut") (PVar "arms")) (EBlock (DoLet false false (PVar "scrutTy") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "scrut"))) (DoLet false false (PVar "values") (EApp (EApp (EApp (EApp (EApp (EVar "inferArms") (EVar "env")) (EVar "want")) (EVar "scrut")) (EVar "scrutTy")) (EVar "arms"))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "joinValueTypes") (EFieldAccess (EVar "env") "teDyn")) (EVar "JoinMatch")) (EVar "values"))) (DoExpr (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EApp (EApp (EVar "zipL") (EApp (EApp (EMethodRef "map") (ELam ((PCon "Arm" PWild PWild (PVar "body"))) (EVar "body"))) (EVar "arms"))) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "values")))) (EVar "result"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "scheduleMatchChecks") (EVar "env")) (EVar "scrutTy")) (EVar "arms")) (EApp (EApp (EVar "matchWarningLoc") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcLoc")) (EVar "arms")))) (DoExpr (EVar "result"))))
(DTypeSig false "scheduleMatchChecks" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit"))))))
(DFunDef false "scheduleMatchChecks" ((PVar "env") (PVar "scrutTy") (PVar "arms") (PVar "loc")) (EMatch (EApp (EVar "normalize") (EVar "scrutTy")) (arm (PCon "TVar" PWild) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "matchChecksDeferred")) (EBinOp "::" (ETuple (EVar "scrutTy") (EVar "arms") (EVar "loc")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "matchChecksDeferred") "value")))) (arm PWild () (EApp (EApp (EApp (EVar "checkMatchChecks") (EApp (EApp (EVar "mctxAt") (EVar "loc")) (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule"))) (EVar "scrutTy")) (EVar "arms")))))
(DTypeSig false "checkBinderPats" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Unit")))))
(DFunDef false "checkBinderPats" ((PVar "env") (PList (PVar "t")) (PList (PVar "p"))) (EApp (EApp (EApp (EVar "checkBinderPat") (EVar "env")) (EVar "t")) (EVar "p")))
(DFunDef false "checkBinderPats" ((PVar "env") (PVar "ts") (PVar "ps")) (EIf (EApp (EApp (EVar "allList") (EVar "patIsVar")) (EVar "ps")) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "checkBinderPat") (EVar "env")) (EApp (EVar "tupleMono") (EVar "ts"))) (EApp (EVar "PTuple") (EVar "ps"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "binderMarker" (TyCon "String"))
(DFunDef false "binderMarker" () (ELit (LString "<binder>")))
(DTypeSig false "isBinderArms" (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Bool")))
(DFunDef false "isBinderArms" ((PList (PCon "Arm" PWild (PList) (PCon "EVar" (PVar "n"))))) (EBinOp "==" (EVar "n") (EVar "binderMarker")))
(DFunDef false "isBinderArms" (PWild) (EVar "False"))
(DTypeSig false "checkBinderPat" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Mono") (TyFun (TyCon "Pat") (TyCon "Unit")))))
(DFunDef false "checkBinderPat" ((PVar "env") (PVar "ty") (PVar "pat")) (EIf (EApp (EVar "patIsVar") (EVar "pat")) (ELit LUnit) (EApp (EApp (EApp (EApp (EVar "scheduleMatchChecks") (EVar "env")) (EVar "ty")) (EListLit (EApp (EApp (EApp (EVar "Arm") (EVar "pat")) (EListLit)) (EApp (EVar "EVar") (EVar "binderMarker"))))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcLoc"))))
(DTypeSig false "binderPlace" (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "binderPlace" ((PCons (PCon "Arm" (PCon "PTuple" (PVar "ps")) PWild PWild) PWild)) (EBlock (DoLet false true (PVar "tests") (ELam ((PVar "p")) (EApp (EVar "not") (EBinOp "||" (EApp (EVar "patIsVar") (EVar "p")) (EApp (EVar "isWildPat") (EApp (EVar "stripLocP") (EVar "p"))))))) (DoExpr (EApp (EApp (EVar "findMap") (EVar "patLoc")) (EApp (EApp (EVar "filterList") (EVar "tests")) (EVar "ps"))))))
(DFunDef false "binderPlace" ((PCons (PCon "Arm" (PVar "pat") PWild PWild) PWild)) (EApp (EVar "patLoc") (EVar "pat")))
(DFunDef false "binderPlace" ((PList)) (EVar "None"))
(DTypeSig false "matchWarningLoc" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "matchWarningLoc" ((PCon "Some" (PCon "Loc" (PVar "f") (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (PVar "arms")) (EMatch (EApp (EVar "last") (EVar "arms")) (arm (PCon "Some" (PCon "Arm" PWild PWild (PVar "body"))) () (EMatch (EApp (EVar "exprSpanLoc") (EVar "body")) (arm (PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "bel") (PVar "bec"))) ((GBool (EBinOp "<" (EVar "bel") (EVar "el")))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "bel")) (EVar "bec")))) (arm PWild () (EMatch (EApp (EVar "exprLoc") (EVar "body")) (arm (PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "bel") (PVar "bec"))) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "bel") (EVar "el")) (EBinOp "<" (EVar "bec") (EVar "ec"))))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "bel")) (EVar "bec")))) (arm PWild () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")))))))) (arm (PCon "None") () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec"))))))
(DFunDef false "matchWarningLoc" ((PCon "None") PWild) (EVar "None"))
(DTypeSig false "checkMatchChecks" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Unit")))))
(DFunDef false "checkMatchChecks" ((PVar "mctx") (PVar "scrutTy") (PVar "arms")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "checkMatchExhaustive") (EVar "mctx")) (EVar "scrutTy")) (EVar "arms"))) (DoExpr (EApp (EApp (EApp (EVar "checkMatchRedundant") (EVar "mctx")) (EVar "scrutTy")) (EVar "arms")))))
(DTypeSig true "checkDeferredMatches" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Arm")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyCon "Unit"))))
(DFunDef false "checkDeferredMatches" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "checkDeferredMatches" ((PVar "mctx") (PCons (PTuple (PVar "scrutTy") (PVar "arms") (PVar "loc")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "checkMatchChecks") (EApp (EApp (EVar "mctxAt") (EVar "loc")) (EVar "mctx"))) (EVar "scrutTy")) (EVar "arms"))) (DoExpr (EApp (EApp (EVar "checkDeferredMatches") (EVar "mctx")) (EVar "rest")))))
(DTypeSig false "checkMatchExhaustive" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Unit")))))
(DFunDef false "checkMatchExhaustive" ((PVar "mctx") (PVar "scrutTy") (PVar "arms")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "nonGuardedRows") (EVar "mctx")) (EVar "arms"))) (DoLet false false (PVar "oracle") (EApp (EApp (EVar "armsOracle") (EVar "mctx")) (EVar "arms"))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EVar "useful") (EVar "oracle")) (EApp (EVar "matchCol0Type") (EVar "scrutTy"))) (EVar "rows")) (EListLit (EVar "PWild"))) (EBlock (DoLet false false (PVar "binder") (EApp (EVar "isBinderArms") (EVar "arms"))) (DoLet false false (PTuple (PVar "msg") (PVar "help")) (EApp (EApp (EApp (EApp (EApp (EVar "nonExhaustiveMsg") (EVar "mctx")) (EVar "oracle")) (EVar "scrutTy")) (EVar "rows")) (EVar "binder"))) (DoLet false false (PVar "key") (EIf (EVar "binder") (EApp (EVar "locKey") (EFieldAccess (EVar "mctx") "mcLoc")) (ELit (LString "")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "/=" (EVar "key") (ELit (LString ""))) (EApp (EApp (EVar "omHasKey") (EVar "key")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bindersWarned") "value"))) (ELit LUnit) (EBlock (DoExpr (EIf (EBinOp "/=" (EVar "key") (ELit (LString ""))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bindersWarned")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bindersWarned") "value"))) (ELit LUnit))) (DoLet false false (PVar "at") (EIf (EVar "binder") (EApp (EVar "binderPlace") (EVar "arms")) (EVar "None"))) (DoLet false false (PVar "warning") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "WNonexhaustive")) (ELit (LInt 2))) (EApp (EApp (EVar "orElseLoc") (EVar "at")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EVar "msg")) (EVar "help")) (EVar "None")) (EVar "TcAlone"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchWarnings")) (EBinOp "::" (EApp (EVar "writtenDiag") (EVar "warning")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchWarnings") "value")))))))) (ELit LUnit)))))
(DTypeSig false "checkMatchRedundant" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Unit")))))
(DFunDef false "checkMatchRedundant" ((PVar "mctx") (PVar "scrutTy") (PVar "arms")) (EBlock (DoLet false false (PVar "oracle") (EApp (EApp (EVar "armsOracle") (EVar "mctx")) (EVar "arms"))) (DoLet false false (PVar "col0") (EApp (EVar "matchCol0Type") (EVar "scrutTy"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkRedundantGo") (EVar "mctx")) (EVar "oracle")) (EVar "col0")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (EApp (EApp (EMethodRef "map") (EVar "listLen")) (EApp (EApp (EVar "oGetCtors") (EVar "oracle")) (EVar "t"))))) (EVar "col0"))) (EListLit)) (EVar "noHeadRows")) (EVar "arms")))))
(DTypeSig false "armsOracle" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Oracle"))))
(DFunDef false "armsOracle" ((PVar "mctx") (PVar "arms")) (EApp (EApp (EVar "oracleForPats") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchOracle") "value")) (EApp (EApp (EMethodRef "map") (ELam ((PCon "Arm" (PVar "pat") PWild PWild)) (EVar "pat"))) (EVar "arms"))))
(DTypeSig false "checkRedundantGo" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyCon "HeadRows") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Unit")))))))))
(DFunDef false "checkRedundantGo" ((PVar "mctx") (PVar "oracle") (PVar "col0") (PVar "width") (PVar "p0") (PVar "h0") (PVar "l0")) (ELetGroup ((lgb "go" (clause (PWild PWild (PList)) (ELit LUnit)) (clause ((PVar "prec") (PVar "heads") (PCons (PCon "Arm" (PVar "pat") (PVar "gs") (PVar "body")) (PVar "rest"))) (EBlock (DoLet false false (PVar "dp") (EApp (EApp (EVar "desugarPat") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchOracle") "value")) (EVar "pat"))) (DoLet false false (PVar "here") (EApp (EApp (EVar "orElseLoc") (EApp (EVar "patLoc") (EVar "pat"))) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "exprLoc") (EVar "body"))) (EFieldAccess (EVar "mctx") "mcLoc")))) (DoLet false true (PVar "warn") (ELam ((PVar "loc")) (EApp (EApp (EVar "pushMatchWarning") (EVar "mctx")) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EVar "here"))))) (DoLet false false (PVar "dead") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "armUnreachable") (EVar "oracle")) (EVar "col0")) (EVar "width")) (EVar "prec")) (EVar "heads")) (EVar "dp"))) (DoExpr (EIf (EVar "dead") (EApp (EApp (EApp (EVar "warn") (EVar "None")) (EVar "WUnreachableArm")) (EVar "unreachableArmWarning")) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "patHasRange") (EVar "pat"))) (EBinOp "||" (EFieldAccess (EVar "heads") "hrUnkeyed") (EApp (EVar "not") (EApp (EApp (EVar "eachNewHead") (EFieldAccess (EVar "heads") "hrKeys")) (EVar "dp"))))) (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "alt") (PVar "loc"))) (EApp (EApp (EApp (EVar "warn") (EVar "loc")) (EVar "WUnreachableAlt")) (EApp (EVar "unreachableAltWarning") (EVar "alt"))))) (EApp (EApp (EApp (EApp (EApp (EVar "unreachableAlts") (EVar "oracle")) (EVar "col0")) (EVar "prec")) (EApp (EVar "armIsUnguarded") (EVar "gs"))) (EVar "pat"))) (ELit LUnit)))) (DoLet false false (PVar "contributes") (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "dead")) (EApp (EVar "armIsUnguarded") (EVar "gs"))) (EApp (EVar "not") (EApp (EVar "patHasRange") (EVar "pat"))))) (DoLet false false (PVar "prec2") (EIf (EVar "contributes") (EBinOp "::" (EListLit (EVar "dp")) (EVar "prec")) (EVar "prec"))) (DoLet false false (PVar "heads2") (EIf (EVar "contributes") (EApp (EApp (EVar "noteHeads") (EVar "dp")) (EVar "heads")) (EVar "heads"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "prec2")) (EVar "heads2")) (EVar "rest"))))))) (EApp (EApp (EApp (EVar "go") (EVar "p0")) (EVar "h0")) (EVar "l0"))))
(DTypeSig false "pushMatchWarning" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "DiagCode") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "pushMatchWarning" ((PVar "mctx") (PVar "loc") (PVar "code") (PVar "msg")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchWarnings")) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (ELit (LInt 2))) (EVar "loc")) (EVar "msg")) (EVar "None")) (EVar "None")) (EVar "TcAlone")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchWarnings") "value"))))
(DTypeSig false "armUnreachable" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyCon "HeadRows") (TyFun (TyCon "Pat") (TyCon "Bool"))))))))
(DFunDef false "armUnreachable" ((PVar "oracle") (PVar "col0") (PVar "width") (PVar "prec") (PVar "heads") (PVar "dp")) (ELetGroup ((lgb "roomForWild" (clause ((PVar "rows") (PVar "p")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "rows") "hrUnkeyed")) (EApp (EVar "isWildPat") (EVar "p"))) (EApp (EApp (EVar "headsLeaveRoom") (EVar "width")) (EFieldAccess (EVar "rows") "hrKeys")))))) (EBinOp "&&" (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "roomForWild") (EVar "heads")) (EVar "dp")) (EApp (EApp (EVar "escapesHeads") (EVar "heads")) (EVar "dp")))) (EApp (EApp (EApp (EApp (EVar "patUnreachable") (EVar "oracle")) (EVar "col0")) (EVar "prec")) (EVar "dp")))))
(DTypeSig false "eachNewHead" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "HeadRows"))) (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "eachNewHead" ((PVar "heads0") (PCon "POr" (PVar "alts0"))) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EVar "True")) (clause ((PVar "heads") (PCons (PVar "alt") (PVar "alts"))) (EMatch (EApp (EVar "headKey") (EVar "alt")) (arm (PCon "Some" (PVar "key")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "heads"))))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EListLit)) (EVar "heads"))) (EVar "alts"))) (arm PWild () (EVar "False")))))) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EVar "patHasOr")) (EVar "alts0"))) (EApp (EApp (EVar "go") (EVar "heads0")) (EVar "alts0")))))
(DFunDef false "eachNewHead" (PWild PWild) (EVar "False"))
(DTypeSig false "headsLeaveRoom" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "HeadRows"))) (TyCon "Bool"))))
(DFunDef false "headsLeaveRoom" ((PCon "Some" (PCon "Some" (PVar "n"))) (PVar "heads")) (EBinOp "<" (EApp (EVar "omSize") (EVar "heads")) (EVar "n")))
(DFunDef false "headsLeaveRoom" ((PCon "Some" (PCon "None")) PWild) (EVar "True"))
(DFunDef false "headsLeaveRoom" ((PCon "None") PWild) (EVar "False"))
(DTypeSig false "armIsUnguarded" (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyCon "Bool")))
(DFunDef false "armIsUnguarded" ((PList)) (EVar "True"))
(DFunDef false "armIsUnguarded" ((PCons PWild PWild)) (EVar "False"))
(DTypeSig false "nonExhaustiveMsg" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Oracle") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyCon "Bool") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "nonExhaustiveMsg" ((PVar "mctx") (PVar "oracle") (PVar "scrutTy") (PVar "rows") (PVar "binder")) (EMatch (EApp (EApp (EApp (EApp (EVar "usefulWitness") (EVar "oracle")) (EApp (EVar "matchCol0Type") (EVar "scrutTy"))) (EVar "rows")) (ELit (LInt 1))) (arm (PCon "Some" (PCons (PVar "w") PWild)) () (EBlock (DoLet false false (PVar "witnessStr") (EApp (EVar "renderWitness") (EApp (EApp (EVar "respelledWitness") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchOracle") "value")) (EVar "w")))) (DoExpr (EIf (EVar "binder") (EBlock (DoLet false false (PTuple (PVar "msg") (PVar "hint")) (EApp (EApp (EVar "binderNonExhaustiveMsg") (EApp (EVar "matchCol0Type") (EVar "scrutTy"))) (EVar "witnessStr"))) (DoExpr (ETuple (EVar "msg") (EApp (EVar "Some") (EVar "hint"))))) (EBlock (DoLet false false (PVar "hint") (EIf (EBinOp "==" (EVar "witnessStr") (ELit (LString "_"))) (ELit (LString "add a `_ => ...` arm")) (EBinOp "++" (EBinOp "++" (ELit (LString "add a `")) (EApp (EVar "$core.display") (EVar "witnessStr"))) (ELit (LString " => ...` arm or a `_` wildcard"))))) (DoLet false false (PVar "msg") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Warning: non-exhaustive match")) (EApp (EVar "$core.display") (EApp (EVar "tyOfMsg") (EApp (EVar "matchCol0Type") (EVar "scrutTy"))))) (ELit (LString ": missing `"))) (EApp (EVar "$core.display") (EVar "witnessStr"))) (ELit (LString "`")))) (DoExpr (ETuple (EVar "msg") (EApp (EVar "Some") (EVar "hint"))))))))) (arm PWild () (ETuple (EVar "nonExhaustiveMatchWarning") (EApp (EVar "Some") (ELit (LString "add a `_ => ...` arm")))))))
(DTypeSig false "nonGuardedRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))))))
(DFunDef false "nonGuardedRows" ((PVar "_mctx") (PList)) (EListLit))
(DFunDef false "nonGuardedRows" ((PVar "mctx") (PCons (PCon "Arm" (PVar "pat") (PList) PWild) (PVar "rest"))) (EBinOp "::" (EListLit (EApp (EApp (EVar "desugarPat") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchOracle") "value")) (EVar "pat"))) (EApp (EApp (EVar "nonGuardedRows") (EVar "mctx")) (EVar "rest"))))
(DFunDef false "nonGuardedRows" ((PVar "mctx") (PCons (PCon "Arm" PWild PWild PWild) (PVar "rest"))) (EApp (EApp (EVar "nonGuardedRows") (EVar "mctx")) (EVar "rest")))
(DTypeSig false "inferArms" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono")))))))))
(DFunDef false "inferArms" ((PVar "env") (PVar "want") (PVar "scrut") (PVar "scrutTy") (PVar "arms")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "Arm" (PVar "pat") (PVar "gs") (PVar "body")) (PVar "rest"))) (EBlock (DoLet false false (PVar "value") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferArm") (EVar "env")) (EVar "want")) (EVar "scrut")) (EVar "scrutTy")) (EVar "pat")) (EVar "gs")) (EVar "body"))) (DoExpr (EBinOp "::" (ETuple (EApp (EVar "exprLoc") (EVar "body")) (EVar "value")) (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "arms"))))
(DTypeSig false "inferArm" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyFun (TyCon "Expr") (TyCon "Mono")))))))))
(DFunDef false "inferArm" ((PVar "env") (PVar "want") (PVar "scrut") (PVar "scrutTy") (PVar "pat") (PVar "gs") (PVar "body")) (EIf (EBinOp "&&" (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph") "graphRun") "anyExistentialsRef") "value") (EApp (EApp (EVar "patOpensExistentials") (EVar "env")) (EVar "pat"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferArmOpening") (EVar "env")) (EVar "want")) (EVar "scrutTy")) (EVar "pat")) (EVar "gs")) (EVar "body")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "lits") (EApp (EApp (EVar "takePatLits") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPat") (EVar "env")) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "bindPat") (EVar "env")) (EVar "pat")) (EApp (EVar "fst") (EVar "pr"))) (EVar "scrutTy"))) (DoExpr (EApp (EApp (EApp (EVar "settlePatLits") (EFieldAccess (EVar "env") "teDyn")) (EVar "None")) (EVar "lits"))) (DoLet false false (PVar "renamed") (EMatch (ETuple (EVar "pat") (EApp (EVar "snd") (EVar "pr"))) (arm (PTuple (PCon "PVar" PWild PWild PWild) (PList (PTuple (PVar "x") (PVar "sch")))) () (EApp (EApp (EApp (EApp (EVar "extendLocalLet") (EVar "env")) (EVar "x")) (EVar "sch")) (EVar "scrut"))) (arm (PTuple PWild (PVar "bound")) () (EApp (EApp (EApp (EVar "extendPatVars") (EVar "env")) (EListLit (EVar "pat"))) (EVar "bound"))))) (DoExpr (EApp (EApp (EApp (EVar "inferTails") (EApp (EApp (EVar "inferArmGuards") (EVar "renamed")) (EVar "gs"))) (EVar "want")) (EVar "body")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "inferArmOpening" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Mono") (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyFun (TyCon "Expr") (TyCon "Mono"))))))))
(DFunDef false "inferArmOpening" ((PVar "env") (PVar "want") (PVar "scrutTy") (PVar "pat") (PVar "gs") (PVar "body")) (EBlock (DoLet false false (PVar "lits") (EApp (EApp (EVar "takePatLits") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPat") (EVar "env")) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "bindPat") (EVar "env")) (EVar "pat")) (EApp (EVar "fst") (EVar "pr"))) (EVar "scrutTy"))) (DoLet false false (PVar "scope") (EApp (EApp (EVar "openExistentialScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EApp (EVar "takeOpenedExistentials") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit)))) (DoExpr (EApp (EApp (EApp (EVar "settlePatLits") (EFieldAccess (EVar "env") "teDyn")) (EVar "None")) (EVar "lits"))) (DoLet false false (PVar "envBody") (EApp (EApp (EVar "inferArmGuards") (EApp (EApp (EApp (EVar "extendPatVars") (EVar "env")) (EListLit (EVar "pat"))) (EApp (EVar "snd") (EVar "pr")))) (EVar "gs"))) (DoLet false false (PVar "t") (EApp (EApp (EApp (EVar "inferTails") (EVar "envBody")) (EVar "want")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "closeExistentialScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "scope")) (EVar "t")) (EApp (EVar "exprLoc") (EVar "body")))) (DoExpr (EVar "t"))))
(DTypeSig false "inferArmGuards" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyCon "TcEnv"))))
(DFunDef false "inferArmGuards" ((PVar "env") (PList)) (EVar "env"))
(DFunDef false "inferArmGuards" ((PVar "env") (PCons (PCon "GBool" (PVar "g")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EApp (EApp (EVar "dynAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "g"))) (EFieldAccess (EVar "env") "teDyn"))) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "g"))) (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))) (DoExpr (EApp (EApp (EVar "inferArmGuards") (EVar "env")) (EVar "rest")))))
(DFunDef false "inferArmGuards" ((PVar "env") (PCons (PCon "GBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PVar "te") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))) (DoLet false false (PVar "at") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "e"))) (EVar "env"))) (DoLet false false (PVar "lits") (EApp (EApp (EVar "takePatLits") (EFieldAccess (EFieldAccess (EVar "at") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPat") (EVar "at")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "bindPat") (EVar "at")) (EVar "p")) (EApp (EVar "fst") (EVar "pr"))) (EVar "te"))) (DoExpr (EApp (EApp (EApp (EVar "settlePatLits") (EFieldAccess (EVar "at") "teDyn")) (EApp (EVar "patLoc") (EVar "p"))) (EVar "lits"))) (DoExpr (EApp (EApp (EVar "inferArmGuards") (EApp (EApp (EApp (EVar "extendPatVars") (EVar "env")) (EListLit (EVar "p"))) (EApp (EVar "snd") (EVar "pr")))) (EVar "rest")))))
(DTypeSig false "inferLetGroup" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyCon "Expr") (TyCon "Mono"))))))
(DFunDef false "inferLetGroup" ((PVar "env") (PVar "want") (PVar "binds") (PVar "body")) (EBlock (DoExpr (EApp (EApp (EVar "checkLetGroupCycles") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "binds"))) (DoLet false false (PVar "env2") (EApp (EApp (EApp (EMethodRef "fold") (EVar "processLetGroup")) (EVar "env")) (EApp (EVar "letGroupComponents") (EVar "binds")))) (DoExpr (EApp (EApp (EApp (EVar "inferTails") (EVar "env2")) (EVar "want")) (EVar "body")))))
(DTypeSig false "processLetGroup" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyCon "TcEnv"))))
(DFunDef false "processLetGroup" ((PVar "env") (PVar "binds")) (EBlock (DoExpr (EApp (EApp (EVar "enterLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "beginEffectSummaryScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "oblN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls"))) (DoLet false false (PVar "callN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "obls"))) (DoLet false false (PVar "dictN0") (EApp (EApp (EVar "goalsMark") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (ELit LUnit))) (DoLet false false (PVar "summaries") (EApp (EApp (EMethodRef "map") (EApp (EVar "localBindingSummary") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule"))) (EVar "binds"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "entry")) (EApp (EApp (EVar "recordLetBindType") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "entry")))) (EApp (EApp (EVar "zipL") (EVar "binds")) (EVar "summaries")))) (DoLet false false (PVar "placeholders") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (ETuple (EApp (EVar "fst") (EVar "p")) (EApp (EVar "monoScheme") (EFieldAccess (EApp (EVar "snd") (EVar "p")) "bsValue"))))) (EVar "summaries"))) (DoLet false false (PVar "recursive") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (ETuple (EApp (EVar "fst") (EVar "p")) (EApp (EVar "monoScheme") (EFieldAccess (EApp (EVar "snd") (EVar "p")) "bsRecursiveValue"))))) (EVar "summaries"))) (DoLet false false (PVar "env2") (EApp (EApp (EVar "extendLocalVars") (EVar "env")) (EVar "recursive"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "bind")) (EApp (EApp (EVar "forgetLocalAbs") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EApp (EVar "letBindName") (EVar "bind"))))) (EVar "binds"))) (DoLet false false (PVar "inferred") (EApp (EApp (EVar "inferLetBinds") (EVar "env2")) (EApp (EApp (EVar "zipL") (EVar "binds")) (EVar "summaries")))) (DoLet false false (PVar "lscopes") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "inferred"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "entry")) (EApp (EApp (EVar "checkRecursiveValue") (EFieldAccess (EVar "env") "teDyn")) (EApp (EVar "snd") (EVar "entry"))))) (EVar "summaries"))) (DoLet false false (PVar "residuals") (EApp (EApp (EApp (EVar "finishValueEffectsKeeping") (EFieldAccess (EVar "env") "teDyn")) (EVar "NumBoundaryOwnedGroup")) (EApp (EApp (EMethodRef "map") (EApp (EVar "letBindGeneralizes") (EVar "env"))) (EApp (EApp (EVar "zipL") (EVar "binds")) (EVar "summaries"))))) (DoExpr (EApp (EApp (EVar "exitLevel") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "genv") (EApp (EApp (EApp (EApp (EApp (EVar "generalizeGroup") (EVar "env")) (ERecordCreate "GoalMarks" ((fa "gmGoals" (EVar "dictN0")) (fa "gmObls" (EVar "oblN0")) (fa "gmCalls" (EVar "callN0"))))) (EVar "residuals")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "inferred"))) (EApp (EApp (EVar "zipL") (EVar "binds")) (EVar "placeholders")))) (DoLet false false (PVar "addedObls") (EApp (EApp (EApp (EVar "wLive") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls")) (EVar "oblN0"))) (DoLet false false (PVar "callOblsDelta") (EApp (EApp (EVar "liveCallObls") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "callN0"))) (DoLet false false (PVar "schemes") (EApp (EApp (EVar "groupSchemesOf") (EVar "genv")) (EVar "binds"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "p")) (EApp (EApp (EVar "declareQuantified") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EVar "snd") (EVar "p"))))) (EVar "schemes"))) (DoLet false false (PVar "contextOver") (EApp (EVar "oncePerVars") (EApp (EApp (EApp (EVar "inferredContext") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "callOblsDelta")) (EVar "addedObls")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PCon "LetBind" (PVar "name") PWild (PVar "loc") PWild) (PTuple PWild (PVar "member")))) (EMatch (EApp (EApp (EVar "lookupVar") (EVar "genv")) (EVar "name")) (arm (PCon "Some" (PVar "sch")) () (EBlock (DoLet false false (PVar "context") (EApp (EApp (EApp (EApp (EVar "registerLocalContext") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "sch")) (EVar "contextOver"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "refuseOpenedContext") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "callOblsDelta")) (EVar "addedObls")) (EVar "context"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "recordHoverBinder") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EApp (EVar "Some") (EVar "loc"))) (EApp (EVar "schemeMono") (EVar "member"))) (EVar "context"))))) (arm (PCon "None") () (ELit LUnit))))) (EApp (EApp (EVar "zipL") (EVar "binds")) (EVar "placeholders")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerLocalGroupAbs") (EVar "genv")) (EVar "oblN0")) (EVar "callN0")) (EApp (EApp (EVar "zipL") (EVar "binds")) (EVar "lscopes")))) (DoExpr (EVar "genv"))))
(DTypeSig false "groupSchemesOf" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))
(DFunDef false "groupSchemesOf" ((PVar "_env") (PList)) (EListLit))
(DFunDef false "groupSchemesOf" ((PVar "genv") (PCons (PCon "LetBind" (PVar "name") PWild PWild PWild) (PVar "rest"))) (EMatch (EApp (EApp (EVar "lookupVar") (EVar "genv")) (EVar "name")) (arm (PCon "Some" (PVar "sch")) () (EBinOp "::" (ETuple (EVar "name") (EVar "sch")) (EApp (EApp (EVar "groupSchemesOf") (EVar "genv")) (EVar "rest")))) (arm (PCon "None") () (EApp (EApp (EVar "groupSchemesOf") (EVar "genv")) (EVar "rest")))))
(DTypeSig false "inferLetBinds" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "LetBind") (TyTuple (TyCon "String") (TyCon "BindingSummary")))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "ScopeId")) (TyCon "EffRow"))))))
(DFunDef false "inferLetBinds" ((PVar "_env") (PList)) (EListLit))
(DFunDef false "inferLetBinds" ((PVar "env") (PCons (PTuple (PCon "LetBind" (PVar "name") (PVar "clauses") PWild PWild) (PTuple PWild (PVar "owned"))) (PVar "rest"))) (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EMethodRef "map") (EVar "funClausePair")) (EVar "clauses"))) (DoLet false false (PVar "lscope") (EIf (EApp (EVar "isLocalAbsName") (EVar "name")) (EApp (EVar "Some") (EApp (EApp (EVar "openLocalScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name"))) (EVar "None"))) (DoLet false false (PVar "body") (EApp (EApp (EApp (EApp (EVar "inferMemberRow") (EVar "env")) (EVar "None")) (EVar "owned")) (EVar "pairs"))) (DoExpr (EApp (EApp (EVar "closeLocalScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "lscope"))) (DoLet false false (PVar "evaluated") (EMatch (EVar "pairs") (arm (PList (PTuple (PList) PWild)) () (EVar "body")) (arm PWild () (EVar "pureRow")))) (DoExpr (EMatch (EVar "pairs") (arm (PList (PTuple (PList) PWild)) () (EApp (EApp (EApp (EVar "performEffect") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "curEffect")) (EFieldAccess (EVar "owned") "bsForce"))) (arm PWild () (ELit LUnit)))) (DoExpr (EBinOp "::" (ETuple (EVar "lscope") (EVar "evaluated")) (EApp (EApp (EVar "inferLetBinds") (EVar "env")) (EVar "rest"))))))
(DTypeSig true "declareRigidVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "declareRigidVars" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "declareRigidVars" ((PVar "mctx") (PVar "keys")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds")) (EApp (EApp (EVar "omFromNames") (EVar "keys")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value"))))
(DTypeSig true "preunifySigsEx" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "ScopedMember")) (TyTuple (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))))))))
(DFunDef false "preunifySigsEx" ((PVar "mctx") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ETuple (EListLit) (EListLit))) (clause ((PCons (PVar "member") (PVar "rest"))) (EBlock (DoLet false false (PVar "m") (EFieldAccess (EVar "member") "smName")) (DoLet false false (PVar "v") (EFieldAccess (EVar "member") "smMono")) (DoLet false false (PTuple (PVar "restRegs") (PVar "restTvs")) (EApp (EVar "go") (EVar "rest"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "m")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigTyMapRef") "value")) (arm (PCon "Some" (PVar "ty")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "member") "smSigned")) (EVar "True"))) (DoLet false false (PTuple (PVar "signedMono") (PVar "tvs") (PVar "sigVars") (PVar "forceBound")) (EApp (EApp (EVar "instantiateSigTracked") (EVar "mctx")) (EVar "ty"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "noteDeclaration") (EVar "mctx")) (EFieldAccess (EVar "member") "smScope")) (EVar "tvs")) (EVar "None"))) (DoLet false false (PVar "contextArgs") (EApp (EApp (EApp (EApp (EVar "constraintVarArgMonos") (EVar "mctx")) (EApp (EVar "sigConstraintArgTys") (EVar "ty"))) (EVar "sigVars")) (EVar "tvs"))) (DoLet false false (PVar "ifaceMonos") (EApp (EApp (EVar "constraintVarIfaceMonos") (EApp (EVar "sigConstraints") (EVar "ty"))) (EVar "tvs"))) (DoLet false false (PVar "contract") (ERecordCreate "DeclaredContract" ((fa "dclBy" (EVar "ByDeclaration")) (fa "dclScope" (EFieldAccess (EVar "member") "smScope")) (fa "dclHeads" (EListLit)) (fa "dclType" (EVar "signedMono")) (fa "dclForce" (EApp (EApp (EVar "optionOr") (EVar "pureRow")) (EVar "forceBound"))) (fa "dclContext" (EApp (EApp (EVar "declaredPredicateSlots") (EVar "ifaceMonos")) (EVar "contextArgs")))))) (DoLet false false (PVar "named") (EApp (EVar "instantiatedIndices") (EVar "contract"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "member") "smDeclaredVars")) (EApp (EApp (EVar "declaredVarMonos") (EVar "tvs")) (EApp (EApp (EApp (EVar "sigVarsIn") (EFieldAccess (EVar "named") "dxRows")) (EFieldAccess (EVar "named") "dxAuths")) (EVar "sigVars"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "member") "smDeclared")) (EApp (EApp (EVar "declareContract") (EVar "mctx")) (EVar "contract")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "member") "smForceBound")) (EVar "forceBound"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "member") "smRecursive")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "contractBinding") (EVar "mctx")) (EVar "ty")) (EIf (EApp (EVar "isSome") (EVar "forceBound")) (EVar "None") (EFieldAccess (EVar "member") "smForce")))))) (DoExpr (EApp (EApp (EApp (EVar "bindFrom") (EApp (EVar "dynFor") (EVar "mctx"))) (EVar "v")) (EVar "signedMono"))) (DoLet false false (PVar "reg") (ERecordCreate "ConstraintReg" ((fa "crName" (EVar "m")) (fa "crScope" (EFieldAccess (EVar "member") "smScope")) (fa "crSigVars" (EVar "sigVars")) (fa "crIfaceMonos" (EVar "ifaceMonos")) (fa "crArgVecs" (EVar "contextArgs"))))) (DoExpr (ETuple (EBinOp "::" (EVar "reg") (EVar "restRegs")) (EBinOp "::" (ETuple (EVar "m") (EVar "ty") (EVar "tvs")) (EVar "restTvs")))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "unify") (EVar "mctx")) (EVar "v")) (EFieldAccess (EFieldAccess (EVar "member") "smOwned") "bsValue"))) (DoExpr (ETuple (EVar "restRegs") (EVar "restTvs"))))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "contractBinding" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "Option") (TyCon "EffRow")) (TyCon "EnvBinding")))))
(DFunDef false "contractBinding" ((PVar "mctx") (PVar "ty") (PVar "inferredForce")) (EBlock (DoLet false false (PTuple (PVar "declared") (PVar "tvs") (PVar "sigVars")) (EApp (EApp (EVar "sigToSchemeTvs") (EVar "mctx")) (EVar "ty"))) (DoLet false false (PVar "slots") (EApp (EApp (EApp (EApp (EVar "writtenPredicates") (EVar "mctx")) (EVar "ty")) (EVar "tvs")) (EVar "sigVars"))) (DoLet false false (PCon "Forall" (PVar "ids") (PVar "eids") (PVar "aids") (PVar "sources") (PVar "declaredForce") (PVar "declaredValue")) (EVar "declared")) (DoExpr (ERecordCreate "EnvBinding" ((fa "ebValue" (ERecordCreate "ValueScheme" ((fa "vsScheme" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EVar "ids")) (EVar "eids")) (EVar "aids")) (EVar "sources")) (EApp (EApp (EVar "optionOr") (EVar "declaredForce")) (EVar "inferredForce"))) (EVar "declaredValue"))) (fa "vsDeclared" (EApp (EVar "Some") (ERecordCreate "CDeclared" ((fa "cdSlots" (EApp (EVar "predicateSlotCSlots") (EVar "slots"))) (fa "cdPrefix" (EApp (EVar "CDPLen") (EApp (EVar "listLen") (EVar "slots")))) (fa "cdArgs" (EApp (EVar "predicateSlotArgs") (EVar "slots")))))))))) (fa "ebMethodRow" (EVar "None")) (fa "ebStandalone" (EVar "None")) (fa "ebBuiltBy" (EVar "None")))))))
(DTypeSig true "valueSpanLoc" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "valueSpanLoc" ((PCon "ELoc" (PVar "l") PWild)) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "valueSpanLoc" ((PCon "ELet" PWild PWild PWild PWild (PVar "body"))) (EApp (EVar "valueSpanLoc") (EVar "body")))
(DFunDef false "valueSpanLoc" ((PCon "ELetGroup" PWild (PVar "body"))) (EApp (EVar "valueSpanLoc") (EVar "body")))
(DFunDef false "valueSpanLoc" ((PCon "EBlock" (PVar "stmts"))) (EMatch (EApp (EVar "last") (EVar "stmts")) (arm (PCon "Some" (PCon "DoExpr" (PVar "e"))) () (EApp (EVar "valueSpanLoc") (EVar "e"))) (arm PWild () (EApp (EVar "exprSpanLoc") (EApp (EVar "EBlock") (EVar "stmts"))))))
(DFunDef false "valueSpanLoc" ((PVar "e")) (EApp (EVar "exprSpanLoc") (EVar "e")))
(DTypeSig true "inferMemberClauses" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "BindingSummary") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyApp (TyCon "List") (TyCon "Atom")))))))
(DFunDef false "inferMemberClauses" ((PVar "env") (PVar "peel") (PVar "owned") (PVar "clauses")) (EApp (EVar "effrowLabels") (EApp (EApp (EApp (EApp (EVar "inferMemberRow") (EVar "env")) (EVar "peel")) (EVar "owned")) (EVar "clauses"))))
(DTypeSig false "inferMemberRow" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "BindingSummary") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyCon "EffRow"))))))
(DFunDef false "inferMemberRow" ((PVar "_env") PWild PWild (PList)) (EVar "pureRow"))
(DFunDef false "inferMemberRow" ((PVar "env") (PVar "peel") (PVar "owned") (PVar "clauses")) (EBlock (DoLet false false (PTuple (PVar "values") (PVar "effects")) (EApp (EApp (EApp (EApp (EVar "inferClauseValues") (EVar "env")) (EVar "peel")) (EVar "owned")) (EVar "clauses"))) (DoExpr (EApp (EApp (EApp (EVar "publishProducedResults") (EFieldAccess (EVar "env") "teDyn")) (EVar "owned")) (EVar "values"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PTuple PWild (PVar "body")) (PTuple PWild (PVar "value")))) (EApp (EApp (EApp (EApp (EApp (EVar "boundClause") (EVar "env")) (EFieldAccess (EVar "owned") "bsArity")) (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "owned") "bsValue")) (EVar "peel"))) (EVar "body")) (EVar "value")))) (EApp (EApp (EVar "zipL") (EVar "clauses")) (EVar "values")))) (DoExpr (EApp (EApp (EVar "collectRows") (EApp (EVar "joinCellOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph"))) (EVar "effects")))))
(DTypeSig false "boundClause" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "boundClause" ((PVar "env") (PVar "arity") (PVar "member") (PVar "body") (PVar "clause")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordClauseFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "body")) (EVar "arity")) (EVar "member"))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "resultAfterArrows") (EVar "arity")) (EVar "member")) (EApp (EApp (EVar "resultAfterArrows") (EVar "arity")) (EVar "clause"))) (arm (PTuple (PCon "Some" (PVar "slot")) (PCon "Some" (PVar "value"))) () (EApp (EApp (EApp (EApp (EVar "recordValueFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "body")) (EVar "slot")) (EVar "value"))) (arm PWild () (ELit LUnit))))))
(DTypeSig false "inferClauseValues" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "BindingSummary") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "EffRow"))))))))
(DFunDef false "inferClauseValues" ((PVar "env") (PVar "peel") (PVar "owned") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ETuple (EListLit) (EListLit))) (clause ((PCons (PVar "cl") (PVar "rest"))) (EBlock (DoLet false false (PVar "ce") (EApp (EApp (EApp (EVar "inferClauseEff") (EVar "env")) (EVar "peel")) (EVar "cl"))) (DoLet false false (PVar "value") (EApp (EVar "valueSpanLoc") (EApp (EVar "snd") (EVar "cl")))) (DoLet false false (PVar "dyn") (EApp (EApp (EVar "dynAtIfSome") (EVar "value")) (EFieldAccess (EVar "env") "teDyn"))) (DoLet false false (PVar "meeting") (EIf (EApp (EVar "isSome") (EVar "peel")) (EListLit) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "meetingAt") (EVar "env")) (EVar "dyn"))) (EApp (EVar "fst") (EVar "cl"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifySourceDomains") (EVar "dyn")) (EVar "meeting")) (EApp (EVar "listLen") (EApp (EVar "fst") (EVar "cl")))) (EFieldAccess (EVar "owned") "bsValue")) (EApp (EVar "fst") (EVar "ce")))) (DoExpr (EApp (EApp (EApp (EVar "recordEffectBody") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EVar "owned") "bsBody")) (EApp (EVar "snd") (EVar "ce")))) (DoLet false false (PTuple (PVar "values") (PVar "effects")) (EApp (EVar "go") (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (ETuple (EVar "value") (EApp (EVar "fst") (EVar "ce"))) (EVar "values")) (EBinOp "::" (EApp (EVar "snd") (EVar "ce")) (EVar "effects")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "inferClauseEff" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyTuple (TyCon "Mono") (TyCon "EffRow"))))))
(DFunDef false "inferClauseEff" ((PVar "outer") (PVar "peel") (PTuple (PVar "written") (PVar "body"))) (EBlock (DoLet false false (PVar "pats") (EApp (EApp (EApp (EVar "curriedParams") (EVar "outer")) (EVar "peel")) (EVar "written"))) (DoLet false false (PVar "env") (EApp (EApp (EApp (EVar "inBodyOf") (EVar "pats")) (EVar "body")) (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "body"))) (EVar "outer")))) (DoLet false false (PVar "lits") (EApp (EApp (EVar "takePatLits") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPats") (EVar "env")) (EVar "pats"))) (DoLet false false (PVar "params") (EApp (EApp (EApp (EApp (EVar "peelOntoParams") (EVar "env")) (EVar "peel")) (EApp (EVar "fst") (EVar "pr"))) (EVar "pats"))) (DoLet false false (PVar "scope") (EApp (EApp (EVar "openExistentialScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EApp (EVar "takeOpenedExistentials") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit)))) (DoExpr (EApp (EApp (EApp (EVar "settlePatLits") (EFieldAccess (EVar "env") "teDyn")) (EVar "None")) (EVar "lits"))) (DoLet false false (PTuple (PVar "bodyTy") (PVar "bodyEff")) (EApp (EApp (EApp (EVar "captureEffects") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "curEffect")) (EApp (EVar "joinCellOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph"))) (ELam (PWild) (EMatch (EVar "peel") (arm (PCon "Some" (PVar "src")) () (EMatch (EApp (EApp (EVar "resultAfterArrows") (EApp (EVar "listLen") (EVar "pats"))) (EVar "src")) (arm (PCon "Some" (PVar "expected")) () (EApp (EApp (EApp (EVar "inferChecked") (EApp (EApp (EApp (EVar "extendPatVars") (EVar "env")) (EVar "pats")) (EApp (EVar "snd") (EVar "pr")))) (EVar "body")) (EVar "expected"))) (arm (PCon "None") () (EApp (EApp (EVar "infer") (EApp (EApp (EApp (EVar "extendPatVars") (EVar "env")) (EVar "pats")) (EApp (EVar "snd") (EVar "pr")))) (EVar "body"))))) (arm (PCon "None") () (EApp (EApp (EVar "infer") (EApp (EApp (EApp (EVar "extendPatVars") (EVar "env")) (EVar "pats")) (EApp (EVar "snd") (EVar "pr")))) (EVar "body"))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "closeExistentialScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "scope")) (EVar "bodyTy")) (EApp (EVar "exprLoc") (EVar "body")))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "bodyArrows") (EVar "params")) (EVar "bodyEff")) (EVar "bodyTy")) (EVar "bodyEff")))))
(DTypeSig false "curriedParams" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyCon "Pat"))))))
(DFunDef false "curriedParams" ((PVar "env") (PCon "Some" (PVar "src")) (PAs "written" (PList (PVar "only")))) (EMatch (EApp (EVar "stripLocP") (EVar "only")) (arm (PCon "PTuple" (PVar "ps")) () (EBlock (DoLet false false (PVar "count") (EApp (EVar "listLen") (EVar "ps"))) (DoLet false false (PVar "domains") (EApp (EApp (EVar "peelArrows") (EDictApp "count")) (EVar "src"))) (DoExpr (EMatch (EApp (EApp (EMethodRef "map") (EVar "headTyconNameMono")) (EVar "domains")) (arm (PCons (PCon "Some" (PVar "first")) PWild) ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EVar "listLen") (EVar "domains")) (EDictApp "count")) (EBinOp "/=" (EVar "first") (EApp (EVar "tupleHeadTagTc") (EDictApp "count")))))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "TTypeMismatch")) (EApp (EVar "patLoc") (EVar "only"))) (EBinOp "++" (EBinOp "++" (ELit (LString "this definition takes one tuple, and its signature takes ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EDictApp "count")))) (ELit (LString " parameters one after another")))) (ELit (LString "write the parameters with spaces between them and no parentheses, as in `f x y = ...`"))) (EVar "None"))) (DoExpr (EVar "ps")))) (arm PWild () (EVar "written")))))) (arm PWild () (EVar "written"))))
(DFunDef false "curriedParams" (PWild PWild (PVar "written")) (EVar "written"))
(DTypeSig false "peelOntoParams" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "peelOntoParams" ((PVar "_env") (PCon "None") (PVar "patTypes") PWild) (EVar "patTypes"))
(DFunDef false "peelOntoParams" ((PVar "_env") (PCon "Some" PWild) (PVar "patTypes") (PList)) (EVar "patTypes"))
(DFunDef false "peelOntoParams" ((PVar "env") (PCon "Some" (PVar "src")) (PVar "patTypes") (PVar "pats")) (EApp (EApp (EApp (EApp (EVar "bindParams") (EVar "env")) (EVar "pats")) (EVar "patTypes")) (EApp (EApp (EVar "peelArrows") (EApp (EVar "listLen") (EVar "pats"))) (EVar "src"))))
