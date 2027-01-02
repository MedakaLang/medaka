# META
source_lines=1837
stages=DESUGAR,MARK
# SOURCE
-- The inference of an expression's type: variables, application, lambda, `let`, `match`,
-- blocks, `do` binds, records and operators, each of which infers its parts through `infer`.
-- What the recursion calls and does not call back is in the modules below it (`tc_application`,
-- `tc_operators`, `tc_match_checks`, `tc_local_binding` and the others the layer table names).
--
-- Spec: DICT section 4 (the elaboration judgment); HM-CORE section 3-section 5 (owed, #2555);
-- SHADOW section 1 (S2, S4-S7), section 1.1; S2-DECL (d); EFFECTS section 3.
--
-- Placement: declarations are placed by R1-R6 of the Phase 4 module table,
-- compiler/ARCHITECTURE-PLAYBOOK.md section 6.
-- Closure rule: this module may not import `types.typecheck`, nor any of `tc_elab`, `tc_global`,
-- `tc_stamp`, `tc_module`.

import types.tc_operators.{binopOf, unopSpanLoc, inferUnop}
import types.tc_effects.{
  finishValueEffectsKeeping, beginEffectSummaryScope, collectProducedSummary,
  freshEffectSummary, localBindingSummary, recordEffectBody,
  registerLocalGroupAbs, DeclaredBy(..), DeclaredContract(..)
}
import types.tc_term_env.{
  extendLocalLet, extendLocalVar, extendLocalVars, lookupHeadRecord, lookupVar,
  seedAlphaLets
}
import types.tc_solve.{determineKeeping, isLocalAbsName, uOblArgs}
import types.tc_diag_text.{bindOutsideDoMsg, lambdaWhereValueMsg}
import types.tc_infer_names.{
  inferGrantedAt, recordOccurrenceFileBound, inferVar, inferRef
}
import types.tc_signatures.{
  openAnnotationScope, checkAnnotatedGoals, writtenPredicates, standsAtLevel,
  checkAnnotationRow
}
import types.tc_unify.{bindFrom, refStored, unifyIn}
import types.tc_goals.{GoalKind(..), SiteKind(..), UObligation(..)}
import types.tc_types.{
  CopiedBase(..), DoCtx(..), DynCtx(..), TcEnv(..), ModuleCtx, ArgumentRead(..)
}
import types.tc_diag.{pushTypeError, pushTypeErrorHelpFixAt, ppTypeHere}
import types.tc_infer_records.{
  assignedFieldNames, checkMissingFields, checkRepeatedFields,
  fieldAssignNamePair, fieldReadWaits, fieldSelectionWellTyped, firstFieldName,
  inferFieldOfRecord, instantiateRecordPacking, instantiateRecordUpdate,
  pushUnknownFieldAssigned, recordFieldMap, recordFieldNames,
  receiverDeclaresField, recordUpdateWellTyped, resolveFieldRecord,
  stampedRecordHead, substRecordField, unknownRecordFresh, valueReadWaits,
  variantUpdateBase
}
import types.tc_slots.{CDeclared(..), CDeclaredPrefix(..)}
import types.tc_discard.{checkStmtNotDiscarded, isSetIndexMethod}
import types.tc_grants.{recordClauseFileBound, recordValueFileBound}
import types.tc_shadow.{methodCellOf}
import types.tc_recording.{performEffect, recordFileValueFlow, closeScope}
import types.tc_unify_into.{OperandOrder(..), unifyIntoOrd, unifySourceDomains}
import types.tc_decl_envs.{RecordInfo, RecordSubst, BuiltinClass(..)}
import types.tc_groups.{
  GoalMarks(..), goalMarks, checkAnnotTooGeneral, checkLetGroupCycles,
  checkRecBindNonFunction, checkRecursiveValue, exprLoc, generalizeGroup,
  isNonexpansive, letBindGeneralizes, letGroupComponents, localIsValue,
  refuseOpenedContext, inferredContext, liveGoalsSince
}
import types.tc_solve_check.{refuseUnanswerable}
import types.tc_slot_variance.{monoHasNonCovariantSlot}
import types.tc_boundary_goals.{
  NumBoundaryDisposition(..), DeclaringBinder(..), WrittenContext(..)
}
import types.tc_state.{
  callUOblsWindow, dynAtIfSome, envAt, envAtIfSome, wLive, wMark, wWindow
}
import types.tc_goal_preds.{liveCallObls}
import types.tc_mono.{
  holdsIndex, oncePerVars, monoUnboundIds, tyvarId, expectedParamTypes,
  headTyconNameMono, joinCellOf, litType, monoHasArrowInSlot, monoScheme,
  peelArrows, resultAfterArrows, atSlots, schemeMono, tconBuiltin, tupleMono,
  tyVarNames
}
import types.tc_application.{
  doChainIsDeferred, plainParameters, callMeantHelp, argumentEnv, inferCall,
  isDoLoweredAndThenCalleeExpr, inferApp, noteDoStatement, inBodyOf
}
import types.tc_bodies.{ConstraintReg(..)}
import types.tc_joins.{joinValueTypes, settlePendingJoins, valueJoinOps}
import types.tc_occurrence.{
  inferMethodAtCell, inferNumLit, inferWideLit, OperatorSite(..),
  recordNegatedLitRange, recordUnopSite, siteHeadCell, siteRouteCell
}
import types.tc_expr_shape.{
  stmtSpanLoc, baseName, occurrenceName, buildsValue, calleeName,
  takesAPartsValue, endsIn, appSpineExpr, plainAppHead, lamUnderLoc,
  sourceBindingArity, isOmittedElse, valueSpanLoc
}
import types.tc_pat.{
  bindParams, bindPat, closeExistentialScope, extendPatVars, inferPat,
  inferPats, meetingAt, openExistentialScope, patOpensExistentials,
  recordLetBindType, recordHoverBinder, settlePatLits, takeOpenedExistentials,
  takePatLits
}
import types.tc_env.{funClausePair}
import types.tc_held.{HeldFieldRead(..), JoinContext(..), CheckedArms(..)}
import types.tc_match_checks.{
  scheduleMatchChecks, checkBinderPats, checkBinderPat, matchWarningLoc
}
import types.tc_decls.{
  astTypeFreshTbl, headAnnotTy, ConvertedTy(..), SigScheme(..)
}
import types.tc_bindings.{EnvBinding(..), ValueScheme(..)}
import types.tc_local_binding.{
  OpenLocal(..), openLocalBinding, generalizeLocal, forgetLocalAbs,
  openLocalScope, closeLocalScope, registerLocalContext, declareQuantified,
  groupSchemesOf, heldMember
}
import types.tc_vars.{
  enterLevel, freshVar, openRow, optionOrFresh, poisonMismatchVars,
  lowerToCurrent
}
import types.tc_value_slots.{
  builtAt, givesSlots, partInto, meetsBuilt, returningAtSlots, parameterSlot,
  funDomain, argumentInto, argumentIntoOrd, checkedInto, joinDeclared,
  returnedInto, storedAt
}
import types.tc_deferred.{exitLevel, settleFieldReads, settlePatLitsSince}
import support.diag_codes.{DiagCode(..)}
import frontend.ast.{
  patLoc, stripLocP, OpPlace(..), stripLocE, Arm(..), BinderId(..), DoStmt(..),
  EvId(..), Expr(..), FieldAssign(..), Guard(..), LetBind(..), Loc(..), Pat(..),
  Ty(..), TyConOrigin(..), isPathThrough, letBindName, sameSource
}
import types.effect_rows.{
  Atom(..), EffRow(..), collectRows, effrowLabels, pureRow
}
import types.repr.{AuthResidual(..), Mono(..), normalize, tupleHeadTagTc}
import types.effect_bindings.{
  BindingSummary(..), bodyArrows, bodyRowAt, newBindingSummary
}
import support.ordmap.{
  omEmpty,
  omFromNames,
  omFromPairs,
  omLookup,
}
import types.evidence.{ScopeId(..)}
import list.{indexed, last}
import map.{Map}
import support.util.{
  isEmptyL,
  isNonEmptyL,
  listLen,
  zipL,
  filterList,
}
import types.effect_infer.{captureEffects}
import frontend.desugar.{exprSpanLoc}
import list.{zipWith}
import types.effect_values.{joinProducedEnvelope}

-- ── expression inference ──────────────────────────────────────────────────
infer : TcEnv -> Expr -> Mono
infer _env (ELit l) = litType l
-- PLAN.md #11: a source integer literal is `Num a` for a fresh `a`.  With the
-- prelude loaded (Num registered + `fromInt` in scope), model the literal exactly
-- as `fromInt n`.  inferMethodAt
-- "fromInt" records the Num impl obligation AND a goal keyed on [dref] (the
-- node's route cell), so resolveSites later stamps [dref]: RKey when the literal's
-- type grounds to a concrete Num head, RDictFwd onto the enclosing `Num a` dict when
-- it stays polymorphic (the soundness case, `1` in `inc x = x + 1` — exactly the
-- route `fromInt 0` in `sum` gets).  Apply the `Int -> a` method type to an Int arg
-- (mirror OCaml's `unify from_int_ty (TFun t_int … a)`) to recover the result var
-- [a], and stash (a, fref, n, dref) in numlitRefs so the post-HM `setNumlitFloatsGo` can
-- decide concrete-Float / concrete-Int / still-poly.  Recording the obligation here
-- AND (when under `+`) in numArithOp is harmless: both unify the same var, both
-- demand `Num`.  Without the prelude (bare-HM oracle, `builtinClassPresent BNum` False)
-- `fromInt` is unbound: fall back to a plain fresh var, dref stays RNone (⇒ Int).
infer env (ENumLit n ev _) = inferNumLit env n ev
infer env (EWideLit hi lo ev lx) = inferWideLit env hi lo ev lx
infer env (EVar x) = inferVar env x
-- A stamped reference threads its binding id to instantiateVarTrackedWithSubst so
-- obligation lookup keys by (name, id).
infer env (ERef x r) = inferRef env x r
infer env (EApp f x) = inferAppExpr env [] f x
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
    doChain = e,
    doReported = Ref False,
    doUnitReported = Ref False,
  }
  { env | teDyn = { env.teDyn | dcDo = Some doCtx } }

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
-- A function-form block let (`let h a p = …`) parses as recursive and lands here.  The
-- binder's own location is passed on: the curried lambda carries none.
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

blockRecLet : TcEnv -> String -> Option Loc -> BinderId -> Expr -> TcEnv
blockRecLet env x xloc bid e =
  let mctx = env.teDyn.dcModule
  checkRecBindNonFunction mctx x e
  enterLevel mctx ()
  let local = openLocalBinding mctx x
  let (t, residuals) = inferRecursiveValue env x e
  closeLocalScope mctx local.olScope
  let kept = heldMember env residuals 0 (x, e, t)
  exitLevel mctx ()
  let sch = generalizeLocal env local (x, xloc, bid) kept True t
  seedAlphaLets (extendLocalVar env x sch) x e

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

-- `heldMember` over a group of bindings.
heldGroup : TcEnv ->
  List (LetBind, (String, BindingSummary)) ->
  Map Int (List AuthResidual) ->
  Map Int (List AuthResidual)
heldGroup env members residuals =
  fold
    (acc (index, (LetBind name clauses _ _, (_, owned))) =>
      match map funClausePair clauses
        [([], rhs)] => heldMember env acc index (name, rhs, owned.bsValue)
        _ => acc)
    residuals
    (indexed members)

blockLet : TcEnv -> Pat -> Expr -> TcEnv
blockLet env (PVar x xloc bid) e = inferLetVar env x xloc bid e
blockLet env pat e = bindLetPattern env pat (infer env e)

-- [env] with the variable [x] a `let` binds to [e].
inferLetVar : TcEnv -> String -> Loc -> BinderId -> Expr -> TcEnv
inferLetVar env x xloc bid e =
  let mctx = env.teDyn.dcModule
  enterLevel mctx ()
  beginEffectSummaryScope mctx ()
  let local = openLocalBinding mctx x
  let (t, evaluated) = inferEvaluated env e
  closeLocalScope mctx local.olScope
  let residuals = finishValueEffectsKeeping env.teDyn NumBoundaryOwnedMember [
    (isNonexpansive env e, t),
  ]
  let kept = heldMember env residuals 0 (x, e, t)
  exitLevel mctx ()
  let isValue = localIsValue env local.olMarks x bid t evaluated [e]
  let sch = generalizeLocal env local (x, Some xloc, bid) kept isValue t
  extendLocalLet env x sch e

-- [env] with what the pattern [pat] binds in a value of the type [t].
bindLetPattern : TcEnv -> Pat -> Mono -> TcEnv
bindLetPattern env pat t =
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

-- A construction supplies every field, so each is found by the field index: a scan of the
-- declared fields for each would be quadratic in their number.  `checkMissingFields` walks
-- the declared order, which is the order its errors are reported in.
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
      flowFieldAssign env rname ri subst fn val None
      go rest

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
      pushUnknownFieldAssigned env.teDyn.dcModule fn rname (recordFieldNames ri)
    Some fm =>
      -- A supplied field flows into its slot at the value's span.
      let at = envAtIfSome (exprSpanLoc val) env
      let slot = substRecordField env.teDyn.dcModule.mcGraph subst fm
      let vt = match known
        Some t => t
        None => inferExpected at val slot
      argumentIntoOrd ValueFirst at (Some val) slot vt

-- Receiver-directed field resolution.  Infer the
-- receiver FIRST, then pick the owning record by its head tycon when known; if
-- the receiver is still an unbound var and the field is owned by several
-- records, the read waits for the receiver's type (`holdFieldRead`).  `value`
-- is also the `Ref` read (`inferValueField`).
inferFieldAccess : TcEnv -> Expr -> String -> EvId -> Mono
inferFieldAccess env e fname ev = match env.teCopiedBase
  Some copied if sameSource copied.cbBase e =>
    readCopiedField env copied (infer env e) fname ev
  _ if fname == "value" => inferValueField env e ev
  _ =>
    let te = normalize (infer env e)
    if fieldReadWaits env.teDyn.dcModule te fname then
      holdFieldRead env te False (t => readFieldOf env t fname ev)
    else
      readFieldOf env te fname ev

-- `.fname` of a copy of a variant update's base: of the constructor the update names, so
-- what the type's other constructors declare has no say.
readCopiedField : TcEnv -> CopiedBase -> Mono -> String -> EvId -> Mono
readCopiedField env copied te fname ev =
  siteHeadCell env.teDyn.dcModule.mcGraph ev :=
    stampedRecordHead copied.cbCtor copied.cbRecord
  inferFieldOfRecord env.teDyn te copied.cbCtor copied.cbRecord fname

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
      let reading =
        if any (isPathThrough base) fields then
          { env |
            teCopiedBase = Some CopiedBase {
              cbBase = base,
              cbCtor = cname,
              cbRecord = ri,
            },
          }
        else
          env
      inferRecordUpdateWith reading cname base fields ri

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

-- The EUnOp analogue of inferBinopE: infer the single operand, record its
-- pending unop site (for `-`), then dispatch to inferUnop for the actual
-- obligation/unification work (negateOp for `-`, Bool-unify for `!`).
inferUnopE : TcEnv -> EvId -> String -> Expr -> Mono
inferUnopE env ev op e =
  let dref = siteRouteCell env.teDyn.dcModule.mcGraph ev
  -- The help for a call written `f!(x)` is for this operator alone.
  let inner = match env.teDyn.dcForeignCall
    None => env
    Some _ => { env | teDyn = { env.teDyn | dcForeignCall = None } }
  let t = infer inner e
  recordUnopSite env.teDyn.dcModule OperatorSite {
    opNode = ev,
    opSpelling = op,
    opRoute = dref,
    opOperand = t,
  }
  if op == "-" then recordNegatedLitRange env.teDyn.dcModule t e
  inferUnop env.teDyn op t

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
  | takesAPartsValue e = inferTails env (Some expected) e
  | otherwise = inferResultFirst env e expected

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
checkedEach env es slots =
  zipWith (e slot => (valueSpanLoc e, inferPart env e slot)) es slots

-- A part of a new value at its slot.  Only a part that builds a value itself is
-- read against the slot, which gives its own parts theirs; any other part is
-- read as it is anywhere (a lambda's parameters stay its own to infer, so a
-- lambda beside a named function still joins at the function's type).
inferPart : TcEnv -> Expr -> Mono -> Mono
inferPart env e slot =
  let actual =
    if endsIn buildsValue e then inferExpected env e slot else infer env e
  partInto env e slot actual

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

-- A constructor or a function applied to [args], read against [expected].  An
-- argument stored at one of the parameters of the type the application builds
-- is read against the type [expected] gives that parameter (`slotFor`) and
-- judged as a part is; any other argument is read against the type declared
-- for it, with each parameter in that type at what [expected] gives it
-- (`atSlots`): a field `List a` is read as the list [expected] says it is,
-- whichever argument would have fixed `a` first.
inferBuiltAt : TcEnv -> Expr -> List Expr -> Mono -> Mono
inferBuiltAt env hd args expected =
  let posed = goalsPosed env
  let ft = infer env hd
  let built = match resultAfterArrows (listLen args) ft
    Some res if meetsBuilt res expected => Some res
    _ => None
  builtArguments env posed built expected hd ft args

-- The type of the application once it has [args] as well, each read by
-- `builtArgument`.
builtArguments : TcEnv ->
  (Int, Int) ->
  Option Mono ->
  Mono ->
  Expr ->
  Mono ->
  List Expr ->
  Mono
builtArguments env posed built expected hd headTy args = go hd headTy args
  where
    go _ ft [] = ft
    go appSoFar ft (x :: later) =
      settleElementSlot env posed appSoFar ft
      go
        (EApp appSoFar x)
        (builtArgument env built expected later appSoFar ft x)
        later

-- One more argument of an application read against [expected]: the type of the
-- application with it, from the application so far and its type.  [later] are the
-- arguments after it.  Only an argument stored at a type parameter has a slot.  A
-- lambda is read against its parameter's type with the arguments before it applied,
-- which may alone type its parameter, and returns at what [expected] gives
-- (`returningAtSlots`); any other argument without a slot is read as `inferAppExpr`
-- reads one.
builtArgument : TcEnv ->
  Option Mono ->
  Mono ->
  List Expr ->
  Expr ->
  Mono ->
  Expr ->
  Mono
builtArgument env built expected later appSoFar ft x =
  let dom = funDomain env.teDyn.dcModule (normalize ft)
  let res = match (lamUnderLoc x, parameterSlot dom built expected)
    (Some (loc, pats, body), _) =>
      let want = returningAtSlots built expected dom
      let xt = inferLamChecked (envAtIfSome loc env) (Some want) pats body
      inferApp env (EApp appSoFar x) ft xt
    (None, Some slot) =>
      inferCall
        env
        later
        appSoFar
        x
        ft
        (inferPart (argumentEnv env appSoFar x) x slot)
    (None, None) =>
      let declared = match built
        Some res => atSlots res expected dom
        None => dom
      inferCall
        env
        later
        appSoFar
        x
        ft
        (inferArgumentAt
          (argumentEnv env appSoFar x)
          (calleeName env appSoFar)
          x
          declared)
  settleFieldReads env.teDyn.dcModule False
  res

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

-- An expression whose value is one of its parts' (EFFECTS-SEMANTICS §4.1): a
-- lambda among them meets [want], the type the whole expression is written
-- against, and a part that cannot be of that type is reported as it stands
-- (`joinDeclared`).  Any other part has its own type, which the whole
-- expression's check relates to [want].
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
  let posed = goalsPosed env
  let ft = infer env hd
  match resultAfterArrows (listLen args) ft
    Some res => unifyIntoOrd env.teDyn SlotFirst True expected res
    None => ()
  let res = inferAppArgsAgainst env posed hd ft args
  settleFieldReads env.teDyn.dcModule False
  res

inferAppArgsAgainst : TcEnv -> (Int, Int) -> Expr -> Mono -> List Expr -> Mono
inferAppArgsAgainst env posed hd headTy args = go hd headTy args
  where
    go _ ft [] = ft
    go appSoFar ft (x :: rest) =
      settleElementSlot env posed appSoFar ft
      let dom = funDomain env.teDyn.dcModule (normalize ft)
      let xt = argumentAgainst (argumentEnv env appSoFar x) x dom
      let res = inferCall env rest appSoFar x ft xt
      go (EApp appSoFar x) res rest

-- How many goals have been posed.
goalsPosed : TcEnv -> (Int, Int)
goalsPosed env =
  let cells = env.teDyn.dcModule.mcCells
  (wMark cells.implObls, wMark cells.obls)

-- `c[k] := v` is `setIndex c k v`, and [written] is that application before `v` is read,
-- of type [ft].  An element is stored at the type the container's `IndexMut` instance
-- gives it, so where the container's type holds more than a shape (a bound, an index, a
-- function), that instance is taken first and `v` meets its slot, as an entry of a
-- container literal does (`inferPinnedAt`).  The goal is among those posed since [posed].
settleElementSlot : TcEnv -> (Int, Int) -> Expr -> Mono -> Unit
settleElementSlot env (implsPosed, callsPosed) written ft
  | isElementWrite written = match normalize ft
    TFun element _ container if holdsIndex container =>
      let mctx = env.teDyn.dcModule
      let isOpenAt goal = match (
        normalize element,
        last (uOblArgs mctx.mcGraph goal),
      )
        (TVar slot, Some arg) => monoUnboundIds arg == [tyvarId slot]
        _ => False
      determineKeeping
        mctx
        (omFromNames (map intToString (monoUnboundIds container)) omEmpty)
        (filter
          isOpenAt
          (wWindow mctx.mcCells.implObls implsPosed
            ++ callUOblsWindow mctx callsPosed))
    _ => ()
  | otherwise = ()

isElementWrite : Expr -> Bool
isElementWrite (ELoc _ e) = isElementWrite e
isElementWrite (EApp (EApp hd _) _) = isSetIndexMethod hd
isElementWrite _ = False

-- An argument read against its parameter's type [dom].
argumentAgainst : TcEnv -> Expr -> Mono -> Mono
argumentAgainst env x dom = match lamUnderLoc x
  Some (loc, pats, body) =>
    inferLamChecked (envAtIfSome loc env) (Some dom) pats body
  None => inferExpected env x dom

-- [later] are the arguments the application has after [x].
inferAppExpr : TcEnv -> List Expr -> Expr -> Expr -> Mono
inferAppExpr env later f x = match lamUnderLoc x
  Some (loc, pats, body) =>
    let ft = inferWrittenHead env (x :: later) f
    -- ft is `(lamType) -> result`; its FIRST domain is the lambda's expected
    -- type.  Peel that, then peel the lambda type itself for its per-param types.
    let lamExpected = funDomain env.teDyn.dcModule (normalize ft)
    let xt = inferLamChecked (envAtIfSome loc env) (Some lamExpected) pats body
    let res = inferApp env (EApp f x) ft xt
    settleFieldReads env.teDyn.dcModule False
    res
  None =>
    let ft = inferWrittenHead env (x :: later) f
    let xt = inferArgument (argumentEnv env f x) f x ft
    let res = inferCall env later f x ft xt
    -- An argument fixes what an earlier one left open: the receiver of a field
    -- read inside a lambda takes its type from the list the lambda is mapped over.
    settleFieldReads env.teDyn.dcModule False
    res

-- `inferHead`, with the slot of an element about to be written settled.
inferWrittenHead : TcEnv -> List Expr -> Expr -> Mono
inferWrittenHead env later f =
  let posed = goalsPosed env
  let ft = inferHead env later f
  settleElementSlot env posed f ft
  ft

-- What is applied to the arguments [later].
inferHead : TcEnv -> List Expr -> Expr -> Mono
inferHead env later (EApp f x) = inferAppExpr env later f x
inferHead env _ f = infer env f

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

-- The body [e] of a signed binding, a method or a lambda, inferred against the type
-- [expected] its arrow declares for it and checked into that type.
inferChecked : TcEnv -> Expr -> Mono -> Mono
inferChecked env e expected =
  checkedInto env e expected (inferExpected env e expected)

inferLam : TcEnv -> List Pat -> Expr -> Mono
inferLam env pats body =
  -- What a pattern has no place for is located at this lambda's body.
  inferLamChecked (envAtIfSome (exprLoc body) env) None pats body

inferLet : TcEnv -> Option Mono -> Bool -> Pat -> Expr -> Expr -> Mono
inferLet env want isFun pat e1 e2
  | isFun = match pat
    PVar x xloc bid => inferRecLet env want x (Some xloc) bid e1 e2
    _ => inferLetSimple env want pat e1 e2
  | otherwise = inferLetSimple env want pat e1 e2

-- A self-recursive inline `let`: the binding is a block's (`blockRecLet`), and the body
-- stands where the `let` does.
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
  let env = blockRecLet (envAtIfSome (exprSpanLoc e1) outer) x xloc bid e1
  inferTails (envAt outer.teDyn.dcModule.mcLoc env) want e2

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

inferLetSimple : TcEnv -> Option Mono -> Pat -> Expr -> Expr -> Mono
inferLetSimple outer want pat e1 e2 =
  -- The binding's own checks are located at its right-hand side; the body is
  -- the enclosing construct's.
  let env = envAtIfSome (exprSpanLoc e1) outer
  let bodyEnv = match pat
    PVar x xloc bid => inferLetVar env x xloc bid e1
    _ => inferLetPattern env pat e1
  inferTails (envAt outer.teDyn.dcModule.mcLoc bodyEnv) want e2

-- [env] with the variables of the pattern [pat] a `let` binds to [e].  None of them
-- generalizes.
inferLetPattern : TcEnv -> Pat -> Expr -> TcEnv
inferLetPattern env pat e =
  let mctx = env.teDyn.dcModule
  enterLevel mctx ()
  beginEffectSummaryScope mctx ()
  let (t, _) = inferEvaluated env e
  let _ =
    finishValueEffectsKeeping env.teDyn NumBoundaryOwnedMember [(False, t)]
  exitLevel mctx ()
  bindLetPattern env pat t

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
  let joined = joinDeclared env.teDyn context want [
    (valueSpanLoc t, tt),
    (valueSpanLoc e, ee),
  ]
  storedAt env [(t, tt), (e, ee)] joined
  joined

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
  (valueSpanLoc e, value) :: inferProduced env es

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

inferAnnot : TcEnv -> Expr -> Ty -> Mono
inferAnnot env e ty
  | isEmptyL (tyVarNames ty) =
    checkAnnotationRow env.teDyn.dcModule ty
    let annot = (astTypeFreshTbl env.teDyn.dcModule ty).ctMono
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
  argumentIntoOrd ValueFirst apart (Some e) annot t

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
  let ConvertedTy { ctMono = annot, ctVars = written, ctSigVars = sigVars } =
    astTypeFreshTbl mctx ty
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
        inferCall
          env
          []
          hd
          x
          ft
          (inferArgumentAt (argumentEnv env hd x) (calleeName env hd) x dom)
      unifyIn env.teDyn t annot
      t
    _ => inferHeadAnnot env e ty

inferMatch : TcEnv -> Option Mono -> Expr -> List Arm -> Mono
inferMatch env want scrut arms =
  let scrutTy = infer env scrut
  let values = inferArms env want scrut scrutTy arms
  let result = joinDeclared env.teDyn JoinMatch want values
  storedAt
    env
    (zipL (map ((Arm _ _ body) => body) arms) (map snd values))
    result
  scheduleMatchChecks
    env
    scrutTy
    (MatchArms arms)
    (matchWarningLoc env.teDyn.dcModule.mcLoc arms)
  result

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
      (valueSpanLoc body, value) :: go rest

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
  let mctx = env.teDyn.dcModule
  enterLevel mctx ()
  beginEffectSummaryScope mctx ()
  let marks = goalMarks mctx
  let summaries = map (localBindingSummary mctx) binds
  each (entry => recordLetBindType mctx.mcGraph entry) (zipL binds summaries)
  let placeholders = map (p => (fst p, monoScheme (snd p).bsValue)) summaries
  let recursive =
    map (p => (fst p, monoScheme (snd p).bsRecursiveValue)) summaries
  let env2 = extendLocalVars env recursive
  each (bind => forgetLocalAbs mctx.mcGraph (letBindName bind)) binds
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
  let kept = heldGroup env (zipL binds summaries) residuals
  exitLevel mctx ()
  let genv =
    generalizeGroup env marks kept (map snd inferred) (zipL binds placeholders)
  -- Each member's scheme takes its obligations as a lone `let`'s does
  -- (`registerLocalScheme`).
  let addedObls = wLive mctx mctx.mcCells.implObls marks.gmObls
  let callOblsDelta = liveCallObls mctx marks.gmCalls
  let schemes = groupSchemesOf genv binds
  refuseUnanswerable mctx (map snd schemes) (liveGoalsSince mctx marks)
  each (p => declareQuantified mctx (snd p)) schemes
  let contextOver = oncePerVars (inferredContext mctx callOblsDelta addedObls)
  each
    ((LetBind name _ loc _, (_, member)) => match lookupVar genv name
      Some sch =>
        let context = registerLocalContext mctx name sch contextOver
        refuseOpenedContext mctx callOblsDelta addedObls context
        recordHoverBinder mctx name (Some loc) (schemeMono member) context
      None => ())
    (zipL binds placeholders)
  registerLocalGroupAbs genv marks.gmObls marks.gmCalls (zipL binds lscopes)
  genv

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
  -- `inferExpected`.
  let (bodyTy, bodyEff) = captureEffects
    env.teDyn.dcModule.mcCells.curEffect
    (joinCellOf env.teDyn.dcModule.mcGraph)
    (_ => match peel
      Some src => match resultAfterArrows (listLen pats) src
        Some expected =>
          let bodyEnv = extendPatVars env pats (snd pr)
          returnedInto
            bodyEnv
            body
            expected
            (inferExpected bodyEnv body expected)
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
(DUse false (UseGroup ("types" "tc_operators") ((mem "binopOf" false) (mem "unopSpanLoc" false) (mem "inferUnop" false))))
(DUse false (UseGroup ("types" "tc_effects") ((mem "finishValueEffectsKeeping" false) (mem "beginEffectSummaryScope" false) (mem "collectProducedSummary" false) (mem "freshEffectSummary" false) (mem "localBindingSummary" false) (mem "recordEffectBody" false) (mem "registerLocalGroupAbs" false) (mem "DeclaredBy" true) (mem "DeclaredContract" true))))
(DUse false (UseGroup ("types" "tc_term_env") ((mem "extendLocalLet" false) (mem "extendLocalVar" false) (mem "extendLocalVars" false) (mem "lookupHeadRecord" false) (mem "lookupVar" false) (mem "seedAlphaLets" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "determineKeeping" false) (mem "isLocalAbsName" false) (mem "uOblArgs" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "bindOutsideDoMsg" false) (mem "lambdaWhereValueMsg" false))))
(DUse false (UseGroup ("types" "tc_infer_names") ((mem "inferGrantedAt" false) (mem "recordOccurrenceFileBound" false) (mem "inferVar" false) (mem "inferRef" false))))
(DUse false (UseGroup ("types" "tc_signatures") ((mem "openAnnotationScope" false) (mem "checkAnnotatedGoals" false) (mem "writtenPredicates" false) (mem "standsAtLevel" false) (mem "checkAnnotationRow" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "bindFrom" false) (mem "refStored" false) (mem "unifyIn" false))))
(DUse false (UseGroup ("types" "tc_goals") ((mem "GoalKind" true) (mem "SiteKind" true) (mem "UObligation" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "CopiedBase" true) (mem "DoCtx" true) (mem "DynCtx" true) (mem "TcEnv" true) (mem "ModuleCtx" false) (mem "ArgumentRead" true))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeError" false) (mem "pushTypeErrorHelpFixAt" false) (mem "ppTypeHere" false))))
(DUse false (UseGroup ("types" "tc_infer_records") ((mem "assignedFieldNames" false) (mem "checkMissingFields" false) (mem "checkRepeatedFields" false) (mem "fieldAssignNamePair" false) (mem "fieldReadWaits" false) (mem "fieldSelectionWellTyped" false) (mem "firstFieldName" false) (mem "inferFieldOfRecord" false) (mem "instantiateRecordPacking" false) (mem "instantiateRecordUpdate" false) (mem "pushUnknownFieldAssigned" false) (mem "recordFieldMap" false) (mem "recordFieldNames" false) (mem "receiverDeclaresField" false) (mem "recordUpdateWellTyped" false) (mem "resolveFieldRecord" false) (mem "stampedRecordHead" false) (mem "substRecordField" false) (mem "unknownRecordFresh" false) (mem "valueReadWaits" false) (mem "variantUpdateBase" false))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "CDeclared" true) (mem "CDeclaredPrefix" true))))
(DUse false (UseGroup ("types" "tc_discard") ((mem "checkStmtNotDiscarded" false) (mem "isSetIndexMethod" false))))
(DUse false (UseGroup ("types" "tc_grants") ((mem "recordClauseFileBound" false) (mem "recordValueFileBound" false))))
(DUse false (UseGroup ("types" "tc_shadow") ((mem "methodCellOf" false))))
(DUse false (UseGroup ("types" "tc_recording") ((mem "performEffect" false) (mem "recordFileValueFlow" false) (mem "closeScope" false))))
(DUse false (UseGroup ("types" "tc_unify_into") ((mem "OperandOrder" true) (mem "unifyIntoOrd" false) (mem "unifySourceDomains" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "RecordInfo" false) (mem "RecordSubst" false) (mem "BuiltinClass" true))))
(DUse false (UseGroup ("types" "tc_groups") ((mem "GoalMarks" true) (mem "goalMarks" false) (mem "checkAnnotTooGeneral" false) (mem "checkLetGroupCycles" false) (mem "checkRecBindNonFunction" false) (mem "checkRecursiveValue" false) (mem "exprLoc" false) (mem "generalizeGroup" false) (mem "isNonexpansive" false) (mem "letBindGeneralizes" false) (mem "letGroupComponents" false) (mem "localIsValue" false) (mem "refuseOpenedContext" false) (mem "inferredContext" false) (mem "liveGoalsSince" false))))
(DUse false (UseGroup ("types" "tc_solve_check") ((mem "refuseUnanswerable" false))))
(DUse false (UseGroup ("types" "tc_slot_variance") ((mem "monoHasNonCovariantSlot" false))))
(DUse false (UseGroup ("types" "tc_boundary_goals") ((mem "NumBoundaryDisposition" true) (mem "DeclaringBinder" true) (mem "WrittenContext" true))))
(DUse false (UseGroup ("types" "tc_state") ((mem "callUOblsWindow" false) (mem "dynAtIfSome" false) (mem "envAt" false) (mem "envAtIfSome" false) (mem "wLive" false) (mem "wMark" false) (mem "wWindow" false))))
(DUse false (UseGroup ("types" "tc_goal_preds") ((mem "liveCallObls" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "holdsIndex" false) (mem "oncePerVars" false) (mem "monoUnboundIds" false) (mem "tyvarId" false) (mem "expectedParamTypes" false) (mem "headTyconNameMono" false) (mem "joinCellOf" false) (mem "litType" false) (mem "monoHasArrowInSlot" false) (mem "monoScheme" false) (mem "peelArrows" false) (mem "resultAfterArrows" false) (mem "atSlots" false) (mem "schemeMono" false) (mem "tconBuiltin" false) (mem "tupleMono" false) (mem "tyVarNames" false))))
(DUse false (UseGroup ("types" "tc_application") ((mem "doChainIsDeferred" false) (mem "plainParameters" false) (mem "callMeantHelp" false) (mem "argumentEnv" false) (mem "inferCall" false) (mem "isDoLoweredAndThenCalleeExpr" false) (mem "inferApp" false) (mem "noteDoStatement" false) (mem "inBodyOf" false))))
(DUse false (UseGroup ("types" "tc_bodies") ((mem "ConstraintReg" true))))
(DUse false (UseGroup ("types" "tc_joins") ((mem "joinValueTypes" false) (mem "settlePendingJoins" false) (mem "valueJoinOps" false))))
(DUse false (UseGroup ("types" "tc_occurrence") ((mem "inferMethodAtCell" false) (mem "inferNumLit" false) (mem "inferWideLit" false) (mem "OperatorSite" true) (mem "recordNegatedLitRange" false) (mem "recordUnopSite" false) (mem "siteHeadCell" false) (mem "siteRouteCell" false))))
(DUse false (UseGroup ("types" "tc_expr_shape") ((mem "stmtSpanLoc" false) (mem "baseName" false) (mem "occurrenceName" false) (mem "buildsValue" false) (mem "calleeName" false) (mem "takesAPartsValue" false) (mem "endsIn" false) (mem "appSpineExpr" false) (mem "plainAppHead" false) (mem "lamUnderLoc" false) (mem "sourceBindingArity" false) (mem "isOmittedElse" false) (mem "valueSpanLoc" false))))
(DUse false (UseGroup ("types" "tc_pat") ((mem "bindParams" false) (mem "bindPat" false) (mem "closeExistentialScope" false) (mem "extendPatVars" false) (mem "inferPat" false) (mem "inferPats" false) (mem "meetingAt" false) (mem "openExistentialScope" false) (mem "patOpensExistentials" false) (mem "recordLetBindType" false) (mem "recordHoverBinder" false) (mem "settlePatLits" false) (mem "takeOpenedExistentials" false) (mem "takePatLits" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "funClausePair" false))))
(DUse false (UseGroup ("types" "tc_held") ((mem "HeldFieldRead" true) (mem "JoinContext" true) (mem "CheckedArms" true))))
(DUse false (UseGroup ("types" "tc_match_checks") ((mem "scheduleMatchChecks" false) (mem "checkBinderPats" false) (mem "checkBinderPat" false) (mem "matchWarningLoc" false))))
(DUse false (UseGroup ("types" "tc_decls") ((mem "astTypeFreshTbl" false) (mem "headAnnotTy" false) (mem "ConvertedTy" true) (mem "SigScheme" true))))
(DUse false (UseGroup ("types" "tc_bindings") ((mem "EnvBinding" true) (mem "ValueScheme" true))))
(DUse false (UseGroup ("types" "tc_local_binding") ((mem "OpenLocal" true) (mem "openLocalBinding" false) (mem "generalizeLocal" false) (mem "forgetLocalAbs" false) (mem "openLocalScope" false) (mem "closeLocalScope" false) (mem "registerLocalContext" false) (mem "declareQuantified" false) (mem "groupSchemesOf" false) (mem "heldMember" false))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "enterLevel" false) (mem "freshVar" false) (mem "openRow" false) (mem "optionOrFresh" false) (mem "poisonMismatchVars" false) (mem "lowerToCurrent" false))))
(DUse false (UseGroup ("types" "tc_value_slots") ((mem "builtAt" false) (mem "givesSlots" false) (mem "partInto" false) (mem "meetsBuilt" false) (mem "returningAtSlots" false) (mem "parameterSlot" false) (mem "funDomain" false) (mem "argumentInto" false) (mem "argumentIntoOrd" false) (mem "checkedInto" false) (mem "joinDeclared" false) (mem "returnedInto" false) (mem "storedAt" false))))
(DUse false (UseGroup ("types" "tc_deferred") ((mem "exitLevel" false) (mem "settleFieldReads" false) (mem "settlePatLitsSince" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "patLoc" false) (mem "stripLocP" false) (mem "OpPlace" true) (mem "stripLocE" false) (mem "Arm" true) (mem "BinderId" true) (mem "DoStmt" true) (mem "EvId" true) (mem "Expr" true) (mem "FieldAssign" true) (mem "Guard" true) (mem "LetBind" true) (mem "Loc" true) (mem "Pat" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "isPathThrough" false) (mem "letBindName" false) (mem "sameSource" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" true) (mem "EffRow" true) (mem "collectRows" false) (mem "effrowLabels" false) (mem "pureRow" false))))
(DUse false (UseGroup ("types" "repr") ((mem "AuthResidual" true) (mem "Mono" true) (mem "normalize" false) (mem "tupleHeadTagTc" false))))
(DUse false (UseGroup ("types" "effect_bindings") ((mem "BindingSummary" true) (mem "bodyArrows" false) (mem "bodyRowAt" false) (mem "newBindingSummary" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omLookup" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("list") ((mem "indexed" false) (mem "last" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("support" "util") ((mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "zipL" false) (mem "filterList" false))))
(DUse false (UseGroup ("types" "effect_infer") ((mem "captureEffects" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "exprSpanLoc" false))))
(DUse false (UseGroup ("list") ((mem "zipWith" false))))
(DUse false (UseGroup ("types" "effect_values") ((mem "joinProducedEnvelope" false))))
(DTypeSig false "infer" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyCon "Mono"))))
(DFunDef false "infer" ((PVar "_env") (PCon "ELit" (PVar "l"))) (EApp (EVar "litType") (EVar "l")))
(DFunDef false "infer" ((PVar "env") (PCon "ENumLit" (PVar "n") (PVar "ev") PWild)) (EApp (EApp (EApp (EVar "inferNumLit") (EVar "env")) (EVar "n")) (EVar "ev")))
(DFunDef false "infer" ((PVar "env") (PCon "EWideLit" (PVar "hi") (PVar "lo") (PVar "ev") (PVar "lx"))) (EApp (EApp (EApp (EApp (EApp (EVar "inferWideLit") (EVar "env")) (EVar "hi")) (EVar "lo")) (EVar "ev")) (EVar "lx")))
(DFunDef false "infer" ((PVar "env") (PCon "EVar" (PVar "x"))) (EApp (EApp (EVar "inferVar") (EVar "env")) (EVar "x")))
(DFunDef false "infer" ((PVar "env") (PCon "ERef" (PVar "x") (PVar "r"))) (EApp (EApp (EApp (EVar "inferRef") (EVar "env")) (EVar "x")) (EVar "r")))
(DFunDef false "infer" ((PVar "env") (PCon "EApp" (PVar "f") (PVar "x"))) (EApp (EApp (EApp (EApp (EVar "inferAppExpr") (EVar "env")) (EListLit)) (EVar "f")) (EVar "x")))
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
(DFunDef false "inDoChain" ((PVar "env") (PVar "l") (PVar "e")) (EBlock (DoExpr (EIf (EApp (EVar "isDoLoweredAndThenCalleeExpr") (EApp (EApp (EVar "EDoOrigin") (EVar "l")) (EVar "e"))) (EApp (EVar "noteDoStatement") (EFieldAccess (EVar "env") "teDyn")) (ELit LUnit))) (DoLet false false (PVar "doCtx") (ERecordCreate "DoCtx" ((fa "doLoc" (EVar "l")) (fa "doDeferred" (EApp (EVar "doChainIsDeferred") (EVar "e"))) (fa "doChain" (EVar "e")) (fa "doReported" (EApp (EVar "Ref") (EVar "False"))) (fa "doUnitReported" (EApp (EVar "Ref") (EVar "False")))))) (DoExpr (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcDo" (EApp (EVar "Some") (EVar "doCtx")))))))))))
(DTypeSig false "inferArrayLit" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Mono"))))
(DFunDef false "inferArrayLit" ((PVar "env") (PVar "es")) (EBlock (DoLet false false (PVar "produced") (EApp (EApp (EVar "inferProduced") (EVar "env")) (EVar "es"))) (DoLet false false (PVar "elem") (EApp (EApp (EApp (EVar "joinValueTypes") (EFieldAccess (EVar "env") "teDyn")) (EVar "JoinArray")) (EVar "produced"))) (DoExpr (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EApp (EApp (EVar "zipL") (EVar "es")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "produced")))) (EVar "elem"))) (DoExpr (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "Array")))) (EVar "elem")))))
(DTypeSig false "inferIntRange" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferIntRange" ((PVar "env") (PVar "lo") (PVar "hi") (PVar "container")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "lo"))) (EApp (EVar "tconBuiltin") (ELit (LString "Int"))))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "hi"))) (EApp (EVar "tconBuiltin") (ELit (LString "Int"))))) (DoExpr (EApp (EApp (EVar "TApp") (EVar "container")) (EApp (EVar "tconBuiltin") (ELit (LString "Int")))))))
(DTypeSig false "inferBlock" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyCon "Mono")))))
(DFunDef false "inferBlock" ((PVar "_env") PWild (PList)) (EApp (EVar "tconBuiltin") (ELit (LString "Unit"))))
(DFunDef false "inferBlock" ((PVar "env") (PVar "want") (PList (PVar "s"))) (EApp (EApp (EApp (EVar "inferLastStmt") (EVar "env")) (EVar "want")) (EVar "s")))
(DFunDef false "inferBlock" ((PVar "env") (PVar "want") (PCons (PVar "s") (PVar "rest"))) (EApp (EApp (EApp (EVar "inferBlock") (EApp (EApp (EVar "inferStmt") (EVar "env")) (EVar "s"))) (EVar "want")) (EVar "rest")))
(DTypeSig false "inferLastStmt" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "DoStmt") (TyCon "Mono")))))
(DFunDef false "inferLastStmt" ((PVar "env") (PVar "want") (PCon "DoExpr" (PVar "e"))) (EApp (EApp (EApp (EVar "inferTails") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "e"))) (EVar "env"))) (EVar "want")) (EVar "e")))
(DFunDef false "inferLastStmt" ((PVar "env") PWild (PVar "s")) (EBlock (DoLet false false PWild (EApp (EApp (EVar "inferStmt") (EVar "env")) (EVar "s"))) (DoExpr (EApp (EVar "tconBuiltin") (ELit (LString "Unit"))))))
(DTypeSig false "inferStmt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "DoStmt") (TyCon "TcEnv"))))
(DFunDef false "inferStmt" ((PVar "outer") (PVar "s")) (EApp (EApp (EVar "envAt") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "outer") "teDyn") "dcModule") "mcLoc")) (EApp (EApp (EVar "inferStmtAt") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "stmtSpanLoc") (EVar "s"))) (EVar "outer"))) (EVar "s"))))
(DTypeSig false "inferStmtAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "DoStmt") (TyCon "TcEnv"))))
(DFunDef false "inferStmtAt" ((PVar "env") (PCon "DoExpr" (PVar "e"))) (EBlock (DoLet false false (PVar "oblN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls"))) (DoLet false false (PVar "t") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkStmtNotDiscarded") (EFieldAccess (EVar "env") "teDyn")) (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls")) (EVar "oblN0"))) (EVar "t")) (EVar "e"))) (DoExpr (EVar "env"))))
(DFunDef false "inferStmtAt" ((PVar "env") (PCon "DoLet" PWild (PCon "True") (PCon "PVar" (PVar "x") (PVar "xloc") (PVar "bid")) (PVar "e") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "blockRecLet") (EVar "env")) (EVar "x")) (EApp (EVar "Some") (EVar "xloc"))) (EVar "bid")) (EVar "e")))
(DFunDef false "inferStmtAt" ((PVar "env") (PCon "DoLet" PWild PWild (PVar "pat") (PVar "e") PWild)) (EApp (EApp (EApp (EVar "blockLet") (EVar "env")) (EVar "pat")) (EVar "e")))
(DFunDef false "inferStmtAt" ((PVar "env") (PCon "DoAssign" (PVar "x") (PVar "e"))) (EApp (EApp (EApp (EVar "extendLocalVar") (EVar "env")) (EVar "x")) (EApp (EVar "monoScheme") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e")))))
(DFunDef false "inferStmtAt" ((PVar "env") (PCon "DoBind" (PVar "pat") (PVar "e"))) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))) (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "TBindOutsideDo")) (EVar "bindOutsideDoMsg"))) (DoLet false false (PVar "lits") (EApp (EApp (EVar "takePatLits") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPat") (EVar "env")) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "bindPat") (EVar "env")) (EVar "pat")) (EApp (EVar "fst") (EVar "pr"))) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EVar "settlePatLits") (EFieldAccess (EVar "env") "teDyn")) (EApp (EVar "patLoc") (EVar "pat"))) (EVar "lits"))) (DoExpr (EApp (EApp (EApp (EVar "extendPatVars") (EVar "env")) (EListLit (EVar "pat"))) (EApp (EVar "snd") (EVar "pr"))))))
(DTypeSig false "blockRecLet" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "BinderId") (TyFun (TyCon "Expr") (TyCon "TcEnv")))))))
(DFunDef false "blockRecLet" ((PVar "env") (PVar "x") (PVar "xloc") (PVar "bid") (PVar "e")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoExpr (EApp (EApp (EApp (EVar "checkRecBindNonFunction") (EVar "mctx")) (EVar "x")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "enterLevel") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "local") (EApp (EApp (EVar "openLocalBinding") (EVar "mctx")) (EVar "x"))) (DoLet false false (PTuple (PVar "t") (PVar "residuals")) (EApp (EApp (EApp (EVar "inferRecursiveValue") (EVar "env")) (EVar "x")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "closeLocalScope") (EVar "mctx")) (EFieldAccess (EVar "local") "olScope"))) (DoLet false false (PVar "kept") (EApp (EApp (EApp (EApp (EVar "heldMember") (EVar "env")) (EVar "residuals")) (ELit (LInt 0))) (ETuple (EVar "x") (EVar "e") (EVar "t")))) (DoExpr (EApp (EApp (EVar "exitLevel") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "sch") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "generalizeLocal") (EVar "env")) (EVar "local")) (ETuple (EVar "x") (EVar "xloc") (EVar "bid"))) (EVar "kept")) (EVar "True")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EVar "seedAlphaLets") (EApp (EApp (EApp (EVar "extendLocalVar") (EVar "env")) (EVar "x")) (EVar "sch"))) (EVar "x")) (EVar "e")))))
(DTypeSig false "inferEvaluated" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyCon "EffRow"))))))
(DFunDef false "inferEvaluated" ((PVar "env") (PVar "e")) (EBlock (DoLet false false (PVar "ambient") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "curEffect")) (DoLet false false (PVar "before") (EUnOp "!" (EVar "ambient"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ambient")) (EListLit))) (DoLet false false (PVar "t") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))) (DoLet false false (PVar "recorded") (EUnOp "!" (EVar "ambient"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ambient")) (EApp (EApp (EVar "prependRows") (EVar "recorded")) (EVar "before")))) (DoExpr (ETuple (EVar "t") (EVar "recorded")))))
(DTypeSig false "prependRows" (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyApp (TyCon "List") (TyCon "EffRow")))))
(DFunDef false "prependRows" ((PList) (PVar "rest")) (EVar "rest"))
(DFunDef false "prependRows" ((PCons (PVar "row") (PVar "rows")) (PVar "rest")) (EBinOp "::" (EVar "row") (EApp (EApp (EVar "prependRows") (EVar "rows")) (EVar "rest"))))
(DTypeSig false "heldGroup" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "LetBind") (TyTuple (TyCon "String") (TyCon "BindingSummary")))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "AuthResidual"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "AuthResidual")))))))
(DFunDef false "heldGroup" ((PVar "env") (PVar "members") (PVar "residuals")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "index") (PTuple (PCon "LetBind" (PVar "name") (PVar "clauses") PWild PWild) (PTuple PWild (PVar "owned"))))) (EMatch (EApp (EApp (EVar "map") (EVar "funClausePair")) (EVar "clauses")) (arm (PList (PTuple (PList) (PVar "rhs"))) () (EApp (EApp (EApp (EApp (EVar "heldMember") (EVar "env")) (EVar "acc")) (EVar "index")) (ETuple (EVar "name") (EVar "rhs") (EFieldAccess (EVar "owned") "bsValue")))) (arm PWild () (EVar "acc"))))) (EVar "residuals")) (EApp (EVar "indexed") (EVar "members"))))
(DTypeSig false "blockLet" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "TcEnv")))))
(DFunDef false "blockLet" ((PVar "env") (PCon "PVar" (PVar "x") (PVar "xloc") (PVar "bid")) (PVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "inferLetVar") (EVar "env")) (EVar "x")) (EVar "xloc")) (EVar "bid")) (EVar "e")))
(DFunDef false "blockLet" ((PVar "env") (PVar "pat") (PVar "e")) (EApp (EApp (EApp (EVar "bindLetPattern") (EVar "env")) (EVar "pat")) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))))
(DTypeSig false "inferLetVar" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "BinderId") (TyFun (TyCon "Expr") (TyCon "TcEnv")))))))
(DFunDef false "inferLetVar" ((PVar "env") (PVar "x") (PVar "xloc") (PVar "bid") (PVar "e")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoExpr (EApp (EApp (EVar "enterLevel") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "beginEffectSummaryScope") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "local") (EApp (EApp (EVar "openLocalBinding") (EVar "mctx")) (EVar "x"))) (DoLet false false (PTuple (PVar "t") (PVar "evaluated")) (EApp (EApp (EVar "inferEvaluated") (EVar "env")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "closeLocalScope") (EVar "mctx")) (EFieldAccess (EVar "local") "olScope"))) (DoLet false false (PVar "residuals") (EApp (EApp (EApp (EVar "finishValueEffectsKeeping") (EFieldAccess (EVar "env") "teDyn")) (EVar "NumBoundaryOwnedMember")) (EListLit (ETuple (EApp (EApp (EVar "isNonexpansive") (EVar "env")) (EVar "e")) (EVar "t"))))) (DoLet false false (PVar "kept") (EApp (EApp (EApp (EApp (EVar "heldMember") (EVar "env")) (EVar "residuals")) (ELit (LInt 0))) (ETuple (EVar "x") (EVar "e") (EVar "t")))) (DoExpr (EApp (EApp (EVar "exitLevel") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "isValue") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "localIsValue") (EVar "env")) (EFieldAccess (EVar "local") "olMarks")) (EVar "x")) (EVar "bid")) (EVar "t")) (EVar "evaluated")) (EListLit (EVar "e")))) (DoLet false false (PVar "sch") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "generalizeLocal") (EVar "env")) (EVar "local")) (ETuple (EVar "x") (EApp (EVar "Some") (EVar "xloc")) (EVar "bid"))) (EVar "kept")) (EVar "isValue")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "extendLocalLet") (EVar "env")) (EVar "x")) (EVar "sch")) (EVar "e")))))
(DTypeSig false "bindLetPattern" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Pat") (TyFun (TyCon "Mono") (TyCon "TcEnv")))))
(DFunDef false "bindLetPattern" ((PVar "env") (PVar "pat") (PVar "t")) (EBlock (DoLet false false (PVar "lits") (EApp (EApp (EVar "takePatLits") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPat") (EVar "env")) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "bindPat") (EVar "env")) (EVar "pat")) (EApp (EVar "fst") (EVar "pr"))) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EVar "settlePatLits") (EFieldAccess (EVar "env") "teDyn")) (EApp (EVar "patLoc") (EVar "pat"))) (EVar "lits"))) (DoExpr (EApp (EApp (EApp (EVar "checkBinderPat") (EVar "env")) (EApp (EVar "fst") (EVar "pr"))) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EVar "extendPatVars") (EVar "env")) (EListLit (EVar "pat"))) (EApp (EVar "snd") (EVar "pr"))))))
(DTypeSig false "inferRecordCreate" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyCon "Mono"))))))
(DFunDef false "inferRecordCreate" ((PVar "env") (PVar "name") (PVar "org") (PVar "fields")) (EMatch (EApp (EApp (EApp (EVar "lookupHeadRecord") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "org")) (arm (PCon "None") () (EApp (EApp (EVar "unknownRecordFresh") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name"))) (arm (PCon "Some" (PVar "ri")) () (EApp (EApp (EApp (EApp (EVar "inferRecordCreateWith") (EVar "env")) (EVar "name")) (EVar "ri")) (EVar "fields")))))
(DTypeSig false "inferRecordCreateWith" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyCon "Mono"))))))
(DFunDef false "inferRecordCreateWith" ((PVar "env") (PVar "rname") (PVar "ri") (PVar "fields")) (EBlock (DoLet false false (PVar "sr") (EApp (EApp (EVar "instantiateRecordPacking") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "ri"))) (DoExpr (EApp (EApp (EApp (EVar "checkRepeatedFields") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "rname")) (EVar "fields"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkMissingFields") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "rname")) (EApp (EVar "recordFieldNames") (EVar "ri"))) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (EVar "fieldAssignNamePair")) (EVar "fields"))) (EVar "omEmpty")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyFieldAssignsIdx") (EVar "env")) (EVar "rname")) (EVar "ri")) (EApp (EVar "fst") (EVar "sr"))) (EVar "fields"))) (DoExpr (EApp (EVar "snd") (EVar "sr")))))
(DTypeSig false "unifyFieldAssignsIdx" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyFun (TyCon "RecordSubst") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyCon "Unit")))))))
(DFunDef false "unifyFieldAssignsIdx" ((PVar "env") (PVar "rname") (PVar "ri") (PVar "subst") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "FieldAssign" (PVar "fn") (PVar "val")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "flowFieldAssign") (EVar "env")) (EVar "rname")) (EVar "ri")) (EVar "subst")) (EVar "fn")) (EVar "val")) (EVar "None"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "flowFieldAssign" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyFun (TyCon "RecordSubst") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyCon "Unit")))))))))
(DFunDef false "flowFieldAssign" ((PVar "env") (PVar "rname") (PVar "ri") (PVar "subst") (PVar "fn") (PVar "val") (PVar "known")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "fn")) (EApp (EVar "recordFieldMap") (EVar "ri"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "pushUnknownFieldAssigned") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "fn")) (EVar "rname")) (EApp (EVar "recordFieldNames") (EVar "ri")))) (arm (PCon "Some" (PVar "fm")) () (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "val"))) (EVar "env"))) (DoLet false false (PVar "slot") (EApp (EApp (EApp (EVar "substRecordField") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "subst")) (EVar "fm"))) (DoLet false false (PVar "vt") (EMatch (EVar "known") (arm (PCon "Some" (PVar "t")) () (EVar "t")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "inferExpected") (EVar "at")) (EVar "val")) (EVar "slot"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "argumentIntoOrd") (EVar "ValueFirst")) (EVar "at")) (EApp (EVar "Some") (EVar "val"))) (EVar "slot")) (EVar "vt")))))))
(DTypeSig false "inferFieldAccess" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Mono"))))))
(DFunDef false "inferFieldAccess" ((PVar "env") (PVar "e") (PVar "fname") (PVar "ev")) (EMatch (EFieldAccess (EVar "env") "teCopiedBase") (arm (PCon "Some" (PVar "copied")) ((GBool (EApp (EApp (EVar "sameSource") (EFieldAccess (EVar "copied") "cbBase")) (EVar "e")))) (EApp (EApp (EApp (EApp (EApp (EVar "readCopiedField") (EVar "env")) (EVar "copied")) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))) (EVar "fname")) (EVar "ev"))) (arm PWild ((GBool (EBinOp "==" (EVar "fname") (ELit (LString "value"))))) (EApp (EApp (EApp (EVar "inferValueField") (EVar "env")) (EVar "e")) (EVar "ev"))) (arm PWild () (EBlock (DoLet false false (PVar "te") (EApp (EVar "normalize") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e")))) (DoExpr (EIf (EApp (EApp (EApp (EVar "fieldReadWaits") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "te")) (EVar "fname")) (EApp (EApp (EApp (EApp (EVar "holdFieldRead") (EVar "env")) (EVar "te")) (EVar "False")) (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EVar "readFieldOf") (EVar "env")) (EVar "t")) (EVar "fname")) (EVar "ev")))) (EApp (EApp (EApp (EApp (EVar "readFieldOf") (EVar "env")) (EVar "te")) (EVar "fname")) (EVar "ev"))))))))
(DTypeSig false "readCopiedField" (TyFun (TyCon "TcEnv") (TyFun (TyCon "CopiedBase") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Mono")))))))
(DFunDef false "readCopiedField" ((PVar "env") (PVar "copied") (PVar "te") (PVar "fname") (PVar "ev")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EApp (EApp (EVar "siteHeadCell") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "ev"))) (EApp (EApp (EVar "stampedRecordHead") (EFieldAccess (EVar "copied") "cbCtor")) (EFieldAccess (EVar "copied") "cbRecord")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "inferFieldOfRecord") (EFieldAccess (EVar "env") "teDyn")) (EVar "te")) (EFieldAccess (EVar "copied") "cbCtor")) (EFieldAccess (EVar "copied") "cbRecord")) (EVar "fname")))))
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
(DFunDef false "inferVariantUpdate" ((PVar "env") (PVar "cname") (PVar "org") (PVar "base") (PVar "fields")) (EMatch (EApp (EApp (EApp (EVar "lookupHeadRecord") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "cname")) (EVar "org")) (arm (PCon "None") () (EApp (EApp (EVar "unknownRecordFresh") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "cname"))) (arm (PCon "Some" (PVar "ri")) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "baseName") (EApp (EVar "stripLocE") (EVar "base")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "variantUpdateBase") (EVar "env")) (EApp (EVar "exprSpanLoc") (EVar "base"))) (EVar "name")) (EVar "cname")) (EVar "org")) (EVar "ri")) (EVar "base")) (EVar "fields"))) (DoLet false false (PVar "reading") (EIf (EApp (EApp (EVar "any") (EApp (EVar "isPathThrough") (EVar "base"))) (EVar "fields")) (ERecordUpdate (EVar "env") ((fa "teCopiedBase" (EApp (EVar "Some") (ERecordCreate "CopiedBase" ((fa "cbBase" (EVar "base")) (fa "cbCtor" (EVar "cname")) (fa "cbRecord" (EVar "ri")))))))) (EVar "env"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "inferRecordUpdateWith") (EVar "reading")) (EVar "cname")) (EVar "base")) (EVar "fields")) (EVar "ri")))))))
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
(DTypeSig false "inferUnopE" (TyFun (TyCon "TcEnv") (TyFun (TyCon "EvId") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Mono"))))))
(DFunDef false "inferUnopE" ((PVar "env") (PVar "ev") (PVar "op") (PVar "e")) (EBlock (DoLet false false (PVar "dref") (EApp (EApp (EVar "siteRouteCell") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "ev"))) (DoLet false false (PVar "inner") (EMatch (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcForeignCall") (arm (PCon "None") () (EVar "env")) (arm (PCon "Some" PWild) () (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcForeignCall" (EVar "None")))))))))) (DoLet false false (PVar "t") (EApp (EApp (EVar "infer") (EVar "inner")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "recordUnopSite") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ERecordCreate "OperatorSite" ((fa "opNode" (EVar "ev")) (fa "opSpelling" (EVar "op")) (fa "opRoute" (EVar "dref")) (fa "opOperand" (EVar "t")))))) (DoExpr (EIf (EBinOp "==" (EVar "op") (ELit (LString "-"))) (EApp (EApp (EApp (EVar "recordNegatedLitRange") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "t")) (EVar "e")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "inferUnop") (EFieldAccess (EVar "env") "teDyn")) (EVar "op")) (EVar "t")))))
(DTypeSig false "inferInfix" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Mono"))))))
(DFunDef false "inferInfix" ((PVar "env") (PVar "op") (PVar "l") (PVar "r")) (EBlock (DoLet false false (PVar "ft") (EApp (EApp (EVar "inferVar") (EVar "env")) (EVar "op"))) (DoLet false false (PVar "lt") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "l"))) (DoLet false false (PVar "rt") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "r"))) (DoLet false false (PVar "inner") (EApp (EApp (EVar "EApp") (EApp (EVar "EVar") (EVar "op"))) (EVar "l"))) (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EVar "inferApp") (EVar "env")) (EApp (EApp (EVar "EApp") (EVar "inner")) (EVar "r"))) (EApp (EApp (EApp (EApp (EVar "inferApp") (EVar "env")) (EVar "inner")) (EVar "ft")) (EVar "lt"))) (EVar "rt"))) (DoExpr (EApp (EApp (EVar "settleFieldReads") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "False"))) (DoExpr (EVar "res"))))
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
(DFunDef false "inferExpected" ((PVar "env") (PVar "e") (PVar "expected")) (EIf (EApp (EVar "takesAPartsValue") (EVar "e")) (EApp (EApp (EApp (EVar "inferTails") (EVar "env")) (EApp (EVar "Some") (EVar "expected"))) (EVar "e")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "inferResultFirst") (EVar "env")) (EVar "e")) (EVar "expected")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "inferListLitAt" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "inferListLitAt" ((PVar "env") (PVar "es") (PVar "elem")) (EBlock (DoLet false false (PVar "produced") (EApp (EApp (EApp (EVar "checkedEach") (EVar "env")) (EVar "es")) (EApp (EApp (EVar "map") (ELam (PWild) (EVar "elem"))) (EVar "es")))) (DoLet false false (PVar "joined") (EApp (EApp (EApp (EVar "joinValueTypes") (EFieldAccess (EVar "env") "teDyn")) (EVar "JoinList")) (EVar "produced"))) (DoExpr (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EApp (EApp (EVar "zipL") (EVar "es")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "produced")))) (EVar "joined"))) (DoExpr (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "List")))) (EVar "joined")))))
(DTypeSig false "inferArrayLitAt" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "inferArrayLitAt" ((PVar "env") (PVar "es") (PVar "elem")) (EBlock (DoLet false false (PVar "produced") (EApp (EApp (EApp (EVar "checkedEach") (EVar "env")) (EVar "es")) (EApp (EApp (EVar "map") (ELam (PWild) (EVar "elem"))) (EVar "es")))) (DoLet false false (PVar "joined") (EApp (EApp (EApp (EVar "joinValueTypes") (EFieldAccess (EVar "env") "teDyn")) (EVar "JoinArray")) (EVar "produced"))) (DoExpr (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EApp (EApp (EVar "zipL") (EVar "es")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "produced")))) (EVar "joined"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "argumentInto") (EVar "env")) (EVar "None")) (EVar "elem")) (EVar "joined"))) (DoExpr (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "Array")))) (EVar "elem")))))
(DTypeSig false "inferTupleAt" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Mono")))))
(DFunDef false "inferTupleAt" ((PVar "env") (PVar "es") (PVar "slots")) (EBlock (DoLet false false (PVar "members") (EApp (EApp (EVar "zipL") (EVar "es")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EApp (EVar "checkedEach") (EVar "env")) (EVar "es")) (EVar "slots"))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "member")) (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EListLit (EVar "member"))) (EApp (EVar "snd") (EVar "member"))))) (EVar "members"))) (DoExpr (EApp (EVar "tupleMono") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "members"))))))
(DTypeSig false "checkedEach" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono")))))))
(DFunDef false "checkedEach" ((PVar "env") (PVar "es") (PVar "slots")) (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "e") (PVar "slot")) (ETuple (EApp (EVar "valueSpanLoc") (EVar "e")) (EApp (EApp (EApp (EVar "inferPart") (EVar "env")) (EVar "e")) (EVar "slot"))))) (EVar "es")) (EVar "slots")))
(DTypeSig false "inferPart" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "inferPart" ((PVar "env") (PVar "e") (PVar "slot")) (EBlock (DoLet false false (PVar "actual") (EIf (EApp (EApp (EVar "endsIn") (EVar "buildsValue")) (EVar "e")) (EApp (EApp (EApp (EVar "inferExpected") (EVar "env")) (EVar "e")) (EVar "slot")) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "partInto") (EVar "env")) (EVar "e")) (EVar "slot")) (EVar "actual")))))
(DTypeSig false "inferArgument" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferArgument" ((PVar "env") (PVar "f") (PVar "x") (PVar "ft")) (EMatch (EApp (EVar "normalize") (EVar "ft")) (arm (PCon "TFun" (PVar "domain") PWild PWild) () (EApp (EApp (EApp (EApp (EVar "inferArgumentAt") (EVar "env")) (EApp (EApp (EVar "calleeName") (EVar "env")) (EVar "f"))) (EVar "x")) (EVar "domain"))) (arm PWild () (EApp (EApp (EVar "infer") (EVar "env")) (EVar "x")))))
(DTypeSig false "inferArgumentAt" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferArgumentAt" ((PVar "env") (PVar "callee") (PVar "x") (PVar "domain")) (EIf (EBinOp "&&" (EApp (EApp (EVar "endsIn") (EVar "buildsValue")) (EVar "x")) (EApp (EVar "givesSlots") (EVar "domain"))) (EBlock (DoLet false false (PVar "building") (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcBuilding" (EApp (EVar "Some") (ETuple (EVar "callee") (EVar "domain"))))))) (DoExpr (EApp (EApp (EApp (EVar "inferExpected") (ERecordUpdate (EVar "env") ((fa "teDyn" (EVar "building"))))) (EVar "x")) (EVar "domain")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "x")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "inferBuiltAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferBuiltAt" ((PVar "env") (PVar "hd") (PVar "args") (PVar "expected")) (EBlock (DoLet false false (PVar "posed") (EApp (EVar "goalsPosed") (EVar "env"))) (DoLet false false (PVar "ft") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "hd"))) (DoLet false false (PVar "built") (EMatch (EApp (EApp (EVar "resultAfterArrows") (EApp (EVar "listLen") (EVar "args"))) (EVar "ft")) (arm (PCon "Some" (PVar "res")) ((GBool (EApp (EApp (EVar "meetsBuilt") (EVar "res")) (EVar "expected")))) (EApp (EVar "Some") (EVar "res"))) (arm PWild () (EVar "None")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "builtArguments") (EVar "env")) (EVar "posed")) (EVar "built")) (EVar "expected")) (EVar "hd")) (EVar "ft")) (EVar "args")))))
(DTypeSig false "builtArguments" (TyFun (TyCon "TcEnv") (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Mono") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Mono")))))))))
(DFunDef false "builtArguments" ((PVar "env") (PVar "posed") (PVar "built") (PVar "expected") (PVar "hd") (PVar "headTy") (PVar "args")) (ELetGroup ((lgb "go" (clause (PWild (PVar "ft") (PList)) (EVar "ft")) (clause ((PVar "appSoFar") (PVar "ft") (PCons (PVar "x") (PVar "later"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "settleElementSlot") (EVar "env")) (EVar "posed")) (EVar "appSoFar")) (EVar "ft"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "EApp") (EVar "appSoFar")) (EVar "x"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "builtArgument") (EVar "env")) (EVar "built")) (EVar "expected")) (EVar "later")) (EVar "appSoFar")) (EVar "ft")) (EVar "x"))) (EVar "later"))))))) (EApp (EApp (EApp (EVar "go") (EVar "hd")) (EVar "headTy")) (EVar "args"))))
(DTypeSig false "builtArgument" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Expr") (TyCon "Mono")))))))))
(DFunDef false "builtArgument" ((PVar "env") (PVar "built") (PVar "expected") (PVar "later") (PVar "appSoFar") (PVar "ft") (PVar "x")) (EBlock (DoLet false false (PVar "dom") (EApp (EApp (EVar "funDomain") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EVar "normalize") (EVar "ft")))) (DoLet false false (PVar "res") (EMatch (ETuple (EApp (EVar "lamUnderLoc") (EVar "x")) (EApp (EApp (EApp (EVar "parameterSlot") (EVar "dom")) (EVar "built")) (EVar "expected"))) (arm (PTuple (PCon "Some" (PTuple (PVar "loc") (PVar "pats") (PVar "body"))) PWild) () (EBlock (DoLet false false (PVar "want") (EApp (EApp (EApp (EVar "returningAtSlots") (EVar "built")) (EVar "expected")) (EVar "dom"))) (DoLet false false (PVar "xt") (EApp (EApp (EApp (EApp (EVar "inferLamChecked") (EApp (EApp (EVar "envAtIfSome") (EVar "loc")) (EVar "env"))) (EApp (EVar "Some") (EVar "want"))) (EVar "pats")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "inferApp") (EVar "env")) (EApp (EApp (EVar "EApp") (EVar "appSoFar")) (EVar "x"))) (EVar "ft")) (EVar "xt"))))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "slot"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferCall") (EVar "env")) (EVar "later")) (EVar "appSoFar")) (EVar "x")) (EVar "ft")) (EApp (EApp (EApp (EVar "inferPart") (EApp (EApp (EApp (EVar "argumentEnv") (EVar "env")) (EVar "appSoFar")) (EVar "x"))) (EVar "x")) (EVar "slot")))) (arm (PTuple (PCon "None") (PCon "None")) () (EBlock (DoLet false false (PVar "declared") (EMatch (EVar "built") (arm (PCon "Some" (PVar "res")) () (EApp (EApp (EApp (EVar "atSlots") (EVar "res")) (EVar "expected")) (EVar "dom"))) (arm (PCon "None") () (EVar "dom")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferCall") (EVar "env")) (EVar "later")) (EVar "appSoFar")) (EVar "x")) (EVar "ft")) (EApp (EApp (EApp (EApp (EVar "inferArgumentAt") (EApp (EApp (EApp (EVar "argumentEnv") (EVar "env")) (EVar "appSoFar")) (EVar "x"))) (EApp (EApp (EVar "calleeName") (EVar "env")) (EVar "appSoFar"))) (EVar "x")) (EVar "declared")))))))) (DoExpr (EApp (EApp (EVar "settleFieldReads") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "False"))) (DoExpr (EVar "res"))))
(DTypeSig false "pipedArgument" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "pipedArgument" ((PVar "env") (PVar "x") (PVar "ft") (PVar "expected")) (EMatch (EApp (EVar "normalize") (EVar "ft")) (arm (PCon "TFun" (PVar "dom") PWild (PVar "res")) ((GBool (EApp (EApp (EVar "meetsBuilt") (EVar "res")) (EVar "expected")))) (EMatch (EApp (EApp (EApp (EVar "parameterSlot") (EVar "dom")) (EApp (EVar "Some") (EVar "res"))) (EVar "expected")) (arm (PCon "Some" (PVar "slot")) () (EApp (EApp (EApp (EVar "inferPart") (EVar "env")) (EVar "x")) (EVar "slot"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "inferArgumentAt") (EVar "env")) (EVar "None")) (EVar "x")) (EApp (EApp (EApp (EVar "atSlots") (EVar "res")) (EVar "expected")) (EVar "dom")))))) (arm PWild () (EApp (EApp (EVar "infer") (EVar "env")) (EVar "x")))))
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
(DTypeSig false "inferResultFirst" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "inferResultFirst" ((PVar "env") (PVar "e") (PVar "expected")) (EIf (EBinOp "&&" (EApp (EVar "monoHasArrowInSlot") (EVar "expected")) (EApp (EApp (EVar "monoHasNonCovariantSlot") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "expected"))) (EMatch (EApp (EVar "appSpineExpr") (EVar "e")) (arm (PTuple (PVar "hd") (PVar "args")) () (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "args")) (EApp (EVar "not") (EApp (EVar "plainAppHead") (EVar "hd")))) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e")) (EApp (EApp (EApp (EApp (EVar "inferAppResultFirst") (EVar "env")) (EVar "hd")) (EVar "args")) (EVar "expected"))))) (EMatch (EApp (EVar "appSpineExpr") (EVar "e")) (arm (PTuple (PVar "hd") (PVar "args")) () (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "args")) (EApp (EVar "givesSlots") (EVar "expected"))) (EApp (EApp (EApp (EApp (EVar "inferBuiltAt") (EVar "env")) (EVar "hd")) (EVar "args")) (EVar "expected")) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e")))))))
(DTypeSig false "inferLamWhereValue" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferLamWhereValue" ((PVar "env") (PVar "pats") (PVar "body") (PVar "want")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "msg") (EApp (EApp (EApp (EVar "lambdaWhereValueMsg") (EApp (EVar "plainParameters") (EVar "pats"))) (EApp (EVar "listLen") (EVar "pats"))) (EApp (EApp (EVar "ppTypeHere") (EVar "mctx")) (EVar "want")))) (DoExpr (EMatch (EApp (EApp (EVar "callMeantHelp") (EVar "env")) (EVar "pats")) (arm (PCon "Some" (PVar "help")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TTypeMismatch")) (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "msg")) (EVar "help")) (EVar "None"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TTypeMismatch")) (EVar "msg"))))) (DoLet false false PWild (EApp (EApp (EApp (EVar "inferLam") (EVar "env")) (EVar "pats")) (EVar "body"))) (DoExpr (EVar "want"))))
(DTypeSig false "inferAppResultFirst" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferAppResultFirst" ((PVar "env") (PVar "hd") (PVar "args") (PVar "expected")) (EBlock (DoLet false false (PVar "posed") (EApp (EVar "goalsPosed") (EVar "env"))) (DoLet false false (PVar "ft") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "hd"))) (DoExpr (EMatch (EApp (EApp (EVar "resultAfterArrows") (EApp (EVar "listLen") (EVar "args"))) (EVar "ft")) (arm (PCon "Some" (PVar "res")) () (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoOrd") (EFieldAccess (EVar "env") "teDyn")) (EVar "SlotFirst")) (EVar "True")) (EVar "expected")) (EVar "res"))) (arm (PCon "None") () (ELit LUnit)))) (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EApp (EVar "inferAppArgsAgainst") (EVar "env")) (EVar "posed")) (EVar "hd")) (EVar "ft")) (EVar "args"))) (DoExpr (EApp (EApp (EVar "settleFieldReads") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "False"))) (DoExpr (EVar "res"))))
(DTypeSig false "inferAppArgsAgainst" (TyFun (TyCon "TcEnv") (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Mono")))))))
(DFunDef false "inferAppArgsAgainst" ((PVar "env") (PVar "posed") (PVar "hd") (PVar "headTy") (PVar "args")) (ELetGroup ((lgb "go" (clause (PWild (PVar "ft") (PList)) (EVar "ft")) (clause ((PVar "appSoFar") (PVar "ft") (PCons (PVar "x") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "settleElementSlot") (EVar "env")) (EVar "posed")) (EVar "appSoFar")) (EVar "ft"))) (DoLet false false (PVar "dom") (EApp (EApp (EVar "funDomain") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EVar "normalize") (EVar "ft")))) (DoLet false false (PVar "xt") (EApp (EApp (EApp (EVar "argumentAgainst") (EApp (EApp (EApp (EVar "argumentEnv") (EVar "env")) (EVar "appSoFar")) (EVar "x"))) (EVar "x")) (EVar "dom"))) (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferCall") (EVar "env")) (EVar "rest")) (EVar "appSoFar")) (EVar "x")) (EVar "ft")) (EVar "xt"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "EApp") (EVar "appSoFar")) (EVar "x"))) (EVar "res")) (EVar "rest"))))))) (EApp (EApp (EApp (EVar "go") (EVar "hd")) (EVar "headTy")) (EVar "args"))))
(DTypeSig false "goalsPosed" (TyFun (TyCon "TcEnv") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "goalsPosed" ((PVar "env")) (EBlock (DoLet false false (PVar "cells") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells")) (DoExpr (ETuple (EApp (EVar "wMark") (EFieldAccess (EVar "cells") "implObls")) (EApp (EVar "wMark") (EFieldAccess (EVar "cells") "obls"))))))
(DTypeSig false "settleElementSlot" (TyFun (TyCon "TcEnv") (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "settleElementSlot" ((PVar "env") (PTuple (PVar "implsPosed") (PVar "callsPosed")) (PVar "written") (PVar "ft")) (EIf (EApp (EVar "isElementWrite") (EVar "written")) (EMatch (EApp (EVar "normalize") (EVar "ft")) (arm (PCon "TFun" (PVar "element") PWild (PVar "container")) ((GBool (EApp (EVar "holdsIndex") (EVar "container")))) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false true (PVar "isOpenAt") (ELam ((PVar "goal")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "element")) (EApp (EVar "last") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "goal")))) (arm (PTuple (PCon "TVar" (PVar "slot")) (PCon "Some" (PVar "arg"))) () (EBinOp "==" (EApp (EVar "monoUnboundIds") (EVar "arg")) (EListLit (EApp (EVar "tyvarId") (EVar "slot"))))) (arm PWild () (EVar "False"))))) (DoExpr (EApp (EApp (EApp (EVar "determineKeeping") (EVar "mctx")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "intToString")) (EApp (EVar "monoUnboundIds") (EVar "container")))) (EVar "omEmpty"))) (EApp (EApp (EVar "filter") (EVar "isOpenAt")) (EBinOp "++" (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "implsPosed")) (EApp (EApp (EVar "callUOblsWindow") (EVar "mctx")) (EVar "callsPosed")))))))) (arm PWild () (ELit LUnit))) (EIf (EVar "otherwise") (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isElementWrite" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isElementWrite" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "isElementWrite") (EVar "e")))
(DFunDef false "isElementWrite" ((PCon "EApp" (PCon "EApp" (PVar "hd") PWild) PWild)) (EApp (EVar "isSetIndexMethod") (EVar "hd")))
(DFunDef false "isElementWrite" (PWild) (EVar "False"))
(DTypeSig false "argumentAgainst" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "argumentAgainst" ((PVar "env") (PVar "x") (PVar "dom")) (EMatch (EApp (EVar "lamUnderLoc") (EVar "x")) (arm (PCon "Some" (PTuple (PVar "loc") (PVar "pats") (PVar "body"))) () (EApp (EApp (EApp (EApp (EVar "inferLamChecked") (EApp (EApp (EVar "envAtIfSome") (EVar "loc")) (EVar "env"))) (EApp (EVar "Some") (EVar "dom"))) (EVar "pats")) (EVar "body"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "inferExpected") (EVar "env")) (EVar "x")) (EVar "dom")))))
(DTypeSig false "inferAppExpr" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Mono"))))))
(DFunDef false "inferAppExpr" ((PVar "env") (PVar "later") (PVar "f") (PVar "x")) (EMatch (EApp (EVar "lamUnderLoc") (EVar "x")) (arm (PCon "Some" (PTuple (PVar "loc") (PVar "pats") (PVar "body"))) () (EBlock (DoLet false false (PVar "ft") (EApp (EApp (EApp (EVar "inferWrittenHead") (EVar "env")) (EBinOp "::" (EVar "x") (EVar "later"))) (EVar "f"))) (DoLet false false (PVar "lamExpected") (EApp (EApp (EVar "funDomain") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EVar "normalize") (EVar "ft")))) (DoLet false false (PVar "xt") (EApp (EApp (EApp (EApp (EVar "inferLamChecked") (EApp (EApp (EVar "envAtIfSome") (EVar "loc")) (EVar "env"))) (EApp (EVar "Some") (EVar "lamExpected"))) (EVar "pats")) (EVar "body"))) (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EVar "inferApp") (EVar "env")) (EApp (EApp (EVar "EApp") (EVar "f")) (EVar "x"))) (EVar "ft")) (EVar "xt"))) (DoExpr (EApp (EApp (EVar "settleFieldReads") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "False"))) (DoExpr (EVar "res")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "ft") (EApp (EApp (EApp (EVar "inferWrittenHead") (EVar "env")) (EBinOp "::" (EVar "x") (EVar "later"))) (EVar "f"))) (DoLet false false (PVar "xt") (EApp (EApp (EApp (EApp (EVar "inferArgument") (EApp (EApp (EApp (EVar "argumentEnv") (EVar "env")) (EVar "f")) (EVar "x"))) (EVar "f")) (EVar "x")) (EVar "ft"))) (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferCall") (EVar "env")) (EVar "later")) (EVar "f")) (EVar "x")) (EVar "ft")) (EVar "xt"))) (DoExpr (EApp (EApp (EVar "settleFieldReads") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "False"))) (DoExpr (EVar "res"))))))
(DTypeSig false "inferWrittenHead" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyCon "Mono")))))
(DFunDef false "inferWrittenHead" ((PVar "env") (PVar "later") (PVar "f")) (EBlock (DoLet false false (PVar "posed") (EApp (EVar "goalsPosed") (EVar "env"))) (DoLet false false (PVar "ft") (EApp (EApp (EApp (EVar "inferHead") (EVar "env")) (EVar "later")) (EVar "f"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "settleElementSlot") (EVar "env")) (EVar "posed")) (EVar "f")) (EVar "ft"))) (DoExpr (EVar "ft"))))
(DTypeSig false "inferHead" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyCon "Mono")))))
(DFunDef false "inferHead" ((PVar "env") (PVar "later") (PCon "EApp" (PVar "f") (PVar "x"))) (EApp (EApp (EApp (EApp (EVar "inferAppExpr") (EVar "env")) (EVar "later")) (EVar "f")) (EVar "x")))
(DFunDef false "inferHead" ((PVar "env") PWild (PVar "f")) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "f")))
(DTypeSig false "inferLamChecked" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "Mono"))))))
(DFunDef false "inferLamChecked" ((PVar "env") (PVar "expected") (PVar "pats") (PVar "body")) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EApp (EVar "inferBindingChecked") (EVar "True")) (EVar "env")) (EVar "expected")) (EVar "pats")) (EVar "body"))))
(DTypeSig true "inferBindingChecked" (TyFun (TyCon "Bool") (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyTuple (TyCon "Mono") (TyCon "EffRow"))))))))
(DFunDef false "inferBindingChecked" ((PVar "judge") (PVar "outer") (PVar "expected") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "env") (EApp (EApp (EApp (EVar "inBodyOf") (EVar "pats")) (EVar "body")) (EVar "outer"))) (DoLet false false (PVar "lits") (EApp (EApp (EVar "takePatLits") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPats") (EVar "env")) (EVar "pats"))) (DoLet false false (PVar "arity") (EApp (EVar "listLen") (EVar "pats"))) (DoLet false false (PVar "params") (EMatch (EVar "expected") (arm (PCon "Some" (PVar "want")) () (EApp (EApp (EApp (EApp (EVar "bindParams") (EVar "env")) (EVar "pats")) (EApp (EVar "fst") (EVar "pr"))) (EApp (EApp (EVar "expectedParamTypes") (EVar "want")) (EVar "arity")))) (arm (PCon "None") () (EApp (EVar "fst") (EVar "pr"))))) (DoLet false false (PVar "scope") (EApp (EApp (EVar "openExistentialScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EApp (EVar "takeOpenedExistentials") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit)))) (DoExpr (EApp (EApp (EApp (EVar "settlePatLits") (EFieldAccess (EVar "env") "teDyn")) (EVar "None")) (EVar "lits"))) (DoExpr (EIf (EVar "judge") (EApp (EApp (EApp (EVar "checkBinderPats") (EVar "env")) (EVar "params")) (EVar "pats")) (ELit LUnit))) (DoLet false false (PTuple (PVar "bodyTy") (PVar "bodyEff")) (EApp (EApp (EApp (EVar "captureEffects") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "curEffect")) (EApp (EVar "joinCellOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph"))) (ELam (PWild) (EBlock (DoLet false false (PVar "bodyEnv") (EApp (EApp (EApp (EVar "extendPatVars") (EVar "env")) (EVar "pats")) (EApp (EVar "snd") (EVar "pr")))) (DoExpr (EMatch (EVar "expected") (arm (PCon "Some" (PVar "want")) () (EMatch (EApp (EApp (EVar "resultAfterArrows") (EVar "arity")) (EVar "want")) (arm (PCon "Some" (PVar "result")) () (EApp (EApp (EApp (EVar "inferChecked") (EVar "bodyEnv")) (EVar "body")) (EVar "result"))) (arm (PCon "None") () (EApp (EApp (EVar "infer") (EVar "bodyEnv")) (EVar "body"))))) (arm (PCon "None") () (EApp (EApp (EVar "infer") (EVar "bodyEnv")) (EVar "body"))))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "closeExistentialScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "scope")) (EVar "bodyTy")) (EApp (EVar "exprLoc") (EVar "body")))) (DoLet false false (PVar "force") (EIf (EApp (EVar "isEmptyL") (EVar "pats")) (EVar "bodyEff") (EVar "pureRow"))) (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "bodyArrows") (EVar "params")) (EVar "bodyEff")) (EVar "bodyTy"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordClauseFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "body")) (EVar "arity")) (EApp (EApp (EVar "optionOr") (EVar "own")) (EVar "expected")))) (DoExpr (ETuple (EVar "own") (EVar "force")))))
(DTypeSig false "inferChecked" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "inferChecked" ((PVar "env") (PVar "e") (PVar "expected")) (EApp (EApp (EApp (EApp (EVar "checkedInto") (EVar "env")) (EVar "e")) (EVar "expected")) (EApp (EApp (EApp (EVar "inferExpected") (EVar "env")) (EVar "e")) (EVar "expected"))))
(DTypeSig false "inferLam" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "Mono")))))
(DFunDef false "inferLam" ((PVar "env") (PVar "pats") (PVar "body")) (EApp (EApp (EApp (EApp (EVar "inferLamChecked") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprLoc") (EVar "body"))) (EVar "env"))) (EVar "None")) (EVar "pats")) (EVar "body")))
(DTypeSig false "inferLet" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Mono"))))))))
(DFunDef false "inferLet" ((PVar "env") (PVar "want") (PVar "isFun") (PVar "pat") (PVar "e1") (PVar "e2")) (EIf (EVar "isFun") (EMatch (EVar "pat") (arm (PCon "PVar" (PVar "x") (PVar "xloc") (PVar "bid")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferRecLet") (EVar "env")) (EVar "want")) (EVar "x")) (EApp (EVar "Some") (EVar "xloc"))) (EVar "bid")) (EVar "e1")) (EVar "e2"))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EVar "inferLetSimple") (EVar "env")) (EVar "want")) (EVar "pat")) (EVar "e1")) (EVar "e2")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "inferLetSimple") (EVar "env")) (EVar "want")) (EVar "pat")) (EVar "e1")) (EVar "e2")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "inferRecLet" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "BinderId") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Mono")))))))))
(DFunDef false "inferRecLet" ((PVar "outer") (PVar "want") (PVar "x") (PVar "xloc") (PVar "bid") (PVar "e1") (PVar "e2")) (EBlock (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EApp (EVar "blockRecLet") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "e1"))) (EVar "outer"))) (EVar "x")) (EVar "xloc")) (EVar "bid")) (EVar "e1"))) (DoExpr (EApp (EApp (EApp (EVar "inferTails") (EApp (EApp (EVar "envAt") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "outer") "teDyn") "dcModule") "mcLoc")) (EVar "env"))) (EVar "want")) (EVar "e2")))))
(DTypeSig false "inferRecursiveValue" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyTuple (TyCon "Mono") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "AuthResidual"))))))))
(DFunDef false "inferRecursiveValue" ((PVar "env") (PVar "name") (PVar "expr")) (EBlock (DoExpr (EApp (EApp (EVar "beginEffectSummaryScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "arity") (EApp (EVar "sourceBindingArity") (EVar "expr"))) (DoLet false false (PVar "owned") (EApp (EApp (EApp (EVar "newBindingSummary") (EVar "arity")) (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule"))) (EApp (EVar "freshEffectSummary") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")))) (DoLet false false (PVar "envSelf") (EApp (EApp (EApp (EVar "extendLocalVar") (EVar "env")) (EVar "name")) (EApp (EVar "monoScheme") (EFieldAccess (EVar "owned") "bsRecursiveValue")))) (DoLet false false (PTuple (PVar "actual") (PVar "immediate")) (EApp (EApp (EApp (EVar "captureEffects") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "curEffect")) (EApp (EVar "joinCellOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph"))) (ELam (PWild) (EApp (EApp (EVar "infer") (EVar "envSelf")) (EVar "expr"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifySourceDomains") (EFieldAccess (EVar "env") "teDyn")) (EListLit)) (EVar "arity")) (EFieldAccess (EVar "owned") "bsValue")) (EVar "actual"))) (DoExpr (EApp (EApp (EApp (EVar "publishProducedResults") (EFieldAccess (EVar "env") "teDyn")) (EVar "owned")) (EListLit (ETuple (EApp (EVar "exprLoc") (EVar "expr")) (EVar "actual"))))) (DoExpr (EApp (EApp (EApp (EVar "recordEffectBody") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EVar "owned") "bsBody")) (EIf (EBinOp "==" (EVar "arity") (ELit (LInt 0))) (EVar "immediate") (EApp (EApp (EVar "bodyRowAt") (EVar "arity")) (EVar "actual"))))) (DoExpr (EApp (EApp (EVar "checkRecursiveValue") (EFieldAccess (EVar "env") "teDyn")) (EVar "owned"))) (DoLet false false (PVar "residuals") (EApp (EApp (EApp (EVar "finishValueEffectsKeeping") (EFieldAccess (EVar "env") "teDyn")) (EVar "NumBoundaryOwnedMember")) (EListLit (ETuple (EVar "True") (EFieldAccess (EVar "owned") "bsValue"))))) (DoExpr (EApp (EApp (EApp (EVar "performEffect") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "curEffect")) (EVar "immediate"))) (DoExpr (ETuple (EFieldAccess (EVar "owned") "bsValue") (EVar "residuals")))))
(DTypeSig false "inferLetSimple" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Mono")))))))
(DFunDef false "inferLetSimple" ((PVar "outer") (PVar "want") (PVar "pat") (PVar "e1") (PVar "e2")) (EBlock (DoLet false false (PVar "env") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "e1"))) (EVar "outer"))) (DoLet false false (PVar "bodyEnv") (EMatch (EVar "pat") (arm (PCon "PVar" (PVar "x") (PVar "xloc") (PVar "bid")) () (EApp (EApp (EApp (EApp (EApp (EVar "inferLetVar") (EVar "env")) (EVar "x")) (EVar "xloc")) (EVar "bid")) (EVar "e1"))) (arm PWild () (EApp (EApp (EApp (EVar "inferLetPattern") (EVar "env")) (EVar "pat")) (EVar "e1"))))) (DoExpr (EApp (EApp (EApp (EVar "inferTails") (EApp (EApp (EVar "envAt") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "outer") "teDyn") "dcModule") "mcLoc")) (EVar "bodyEnv"))) (EVar "want")) (EVar "e2")))))
(DTypeSig false "inferLetPattern" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "TcEnv")))))
(DFunDef false "inferLetPattern" ((PVar "env") (PVar "pat") (PVar "e")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoExpr (EApp (EApp (EVar "enterLevel") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "beginEffectSummaryScope") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PTuple (PVar "t") PWild) (EApp (EApp (EVar "inferEvaluated") (EVar "env")) (EVar "e"))) (DoLet false false PWild (EApp (EApp (EApp (EVar "finishValueEffectsKeeping") (EFieldAccess (EVar "env") "teDyn")) (EVar "NumBoundaryOwnedMember")) (EListLit (ETuple (EVar "False") (EVar "t"))))) (DoExpr (EApp (EApp (EVar "exitLevel") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "bindLetPattern") (EVar "env")) (EVar "pat")) (EVar "t")))))
(DTypeSig false "inferIf" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Mono")))))))
(DFunDef false "inferIf" ((PVar "env") (PVar "want") (PVar "c") (PVar "t") (PVar "e")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EApp (EApp (EVar "dynAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "c"))) (EFieldAccess (EVar "env") "teDyn"))) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "c"))) (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))) (DoLet false false (PVar "tt") (EApp (EApp (EApp (EVar "inferTails") (EVar "env")) (EVar "want")) (EVar "t"))) (DoLet false false (PVar "ee") (EApp (EApp (EApp (EVar "inferTails") (EVar "env")) (EVar "want")) (EVar "e"))) (DoLet false false (PVar "context") (EIf (EApp (EVar "isOmittedElse") (EVar "e")) (EVar "JoinElselessIf") (EVar "JoinIf"))) (DoLet false false (PVar "joined") (EApp (EApp (EApp (EApp (EVar "joinDeclared") (EFieldAccess (EVar "env") "teDyn")) (EVar "context")) (EVar "want")) (EListLit (ETuple (EApp (EVar "valueSpanLoc") (EVar "t")) (EVar "tt")) (ETuple (EApp (EVar "valueSpanLoc") (EVar "e")) (EVar "ee"))))) (DoExpr (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EListLit (ETuple (EVar "t") (EVar "tt")) (ETuple (EVar "e") (EVar "ee")))) (EVar "joined"))) (DoExpr (EVar "joined"))))
(DTypeSig false "publishProducedResults" (TyFun (TyCon "DynCtx") (TyFun (TyCon "BindingSummary") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono"))) (TyCon "Unit")))))
(DFunDef false "publishProducedResults" ((PVar "dyn") (PVar "owned") (PVar "values")) (EBlock (DoLet false false (PVar "results") (EApp (EApp (EVar "map") (EApp (EVar "clauseResult") (EFieldAccess (EVar "owned") "bsArity"))) (EVar "values"))) (DoLet false false (PVar "produced") (EApp (EApp (EVar "optionOrFresh") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EApp (EVar "joinProducedEnvelope") (EApp (EApp (EApp (EVar "valueJoinOps") (EVar "dyn")) (EVar "JoinClause")) (ELam (PWild) (EApp (EVar "collectProducedSummary") (EFieldAccess (EVar "dyn") "dcModule"))))) (EVar "results")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "loc") (PVar "lower"))) (EApp (EApp (EApp (EApp (EVar "recordFileValueFlow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "loc")) (EVar "produced")) (EVar "lower")))) (EVar "results"))) (DoExpr (EMatch (EApp (EApp (EVar "resultAfterArrows") (EFieldAccess (EVar "owned") "bsArity")) (EFieldAccess (EVar "owned") "bsValue")) (arm (PCon "Some" (PVar "expected")) () (EApp (EApp (EApp (EVar "bindFrom") (EVar "dyn")) (EVar "expected")) (EVar "produced"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "binding source arity differs from its allocated shape"))))))))
(DTypeSig false "clauseResult" (TyFun (TyCon "Int") (TyFun (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono")) (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono")))))
(DFunDef false "clauseResult" ((PVar "arity") (PTuple (PVar "loc") (PVar "value"))) (EMatch (EApp (EApp (EVar "resultAfterArrows") (EVar "arity")) (EVar "value")) (arm (PCon "Some" (PVar "result")) () (ETuple (EVar "loc") (EVar "result"))) (arm (PCon "None") () (ETuple (EVar "loc") (EVar "value")))))
(DTypeSig false "inferProduced" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono"))))))
(DFunDef false "inferProduced" ((PVar "_env") (PList)) (EListLit))
(DFunDef false "inferProduced" ((PVar "env") (PCons (PVar "e") (PVar "es"))) (EBlock (DoLet false false (PVar "value") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))) (DoExpr (EBinOp "::" (ETuple (EApp (EVar "valueSpanLoc") (EVar "e")) (EVar "value")) (EApp (EApp (EVar "inferProduced") (EVar "env")) (EVar "es"))))))
(DTypeSig false "inferEach" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "inferEach" ((PVar "_env") (PList)) (EListLit))
(DFunDef false "inferEach" ((PVar "env") (PCons (PVar "e") (PVar "es"))) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))) (DoExpr (EBinOp "::" (EVar "t") (EApp (EApp (EVar "inferEach") (EVar "env")) (EVar "es"))))))
(DTypeSig false "inferTuple" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Mono"))))
(DFunDef false "inferTuple" ((PVar "env") (PVar "es")) (EBlock (DoLet false false (PVar "members") (EApp (EApp (EVar "zipL") (EVar "es")) (EApp (EApp (EVar "inferEach") (EVar "env")) (EVar "es")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "member")) (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EListLit (EVar "member"))) (EApp (EVar "snd") (EVar "member"))))) (EVar "members"))) (DoExpr (EApp (EVar "tupleMono") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "members"))))))
(DTypeSig false "inferListLit" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Mono"))))
(DFunDef false "inferListLit" ((PVar "env") (PVar "es")) (EBlock (DoLet false false (PVar "produced") (EApp (EApp (EVar "inferProduced") (EVar "env")) (EVar "es"))) (DoLet false false (PVar "elem") (EApp (EApp (EApp (EVar "joinValueTypes") (EFieldAccess (EVar "env") "teDyn")) (EVar "JoinList")) (EVar "produced"))) (DoExpr (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EApp (EApp (EVar "zipL") (EVar "es")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "produced")))) (EVar "elem"))) (DoExpr (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "List")))) (EVar "elem")))))
(DTypeSig false "inferAnnot" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Ty") (TyCon "Mono")))))
(DFunDef false "inferAnnot" ((PVar "env") (PVar "e") (PVar "ty")) (EIf (EApp (EVar "isEmptyL") (EApp (EVar "tyVarNames") (EVar "ty"))) (EBlock (DoExpr (EApp (EApp (EVar "checkAnnotationRow") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "ty"))) (DoLet false false (PVar "annot") (EFieldAccess (EApp (EApp (EVar "astTypeFreshTbl") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "ty")) "ctMono")) (DoExpr (EApp (EApp (EApp (EVar "inferAscribed") (EVar "env")) (EVar "e")) (EVar "annot"))) (DoExpr (EVar "annot"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "inferAnnotOverVars") (EVar "env")) (EVar "e")) (EVar "ty")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "inferAscribed" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "inferAscribed" ((PVar "env") (PVar "e") (PVar "annot")) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EApp (EVar "inferExpected") (EVar "env")) (EVar "e")) (EVar "annot"))) (DoLet false false (PVar "apart") (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcDo" (EVar "None")))))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "argumentIntoOrd") (EVar "ValueFirst")) (EVar "apart")) (EApp (EVar "Some") (EVar "e"))) (EVar "annot")) (EVar "t")))))
(DTypeSig false "inferAnnotOverVars" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Ty") (TyCon "Mono")))))
(DFunDef false "inferAnnotOverVars" ((PVar "env") (PVar "e") (PVar "ty")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "oblN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls"))) (DoLet false false (PVar "callN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls"))) (DoLet false false (PVar "lits0") (EApp (EVar "listLen") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "patLitDeferred") "value"))) (DoExpr (EApp (EApp (EVar "enterLevel") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "checkAnnotationRow") (EVar "mctx")) (EVar "ty"))) (DoLet false false (PRec "ConvertedTy" ((rf "ctMono" (PVar "annot")) (rf "ctVars" (PVar "written")) (rf "ctSigVars" (PVar "sigVars"))) false) (EApp (EApp (EVar "astTypeFreshTbl") (EVar "mctx")) (EVar "ty"))) (DoLet false false (PVar "given") (EApp (EApp (EApp (EApp (EVar "writtenPredicates") (EVar "mctx")) (EVar "ty")) (EVar "written")) (EVar "sigVars"))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EVar "openAnnotationScope") (EVar "mctx")) (EVar "annot")) (EVar "given"))) (DoExpr (EApp (EApp (EApp (EVar "inferAscribed") (EVar "env")) (EVar "e")) (EVar "annot"))) (DoExpr (EApp (EApp (EVar "settlePendingJoins") (EFieldAccess (EVar "env") "teDyn")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value"))) (DoExpr (EApp (EApp (EVar "settleFieldReads") (EVar "mctx")) (EVar "False"))) (DoLet false false (PVar "own") (EApp (EApp (EVar "filterList") (EBinOp ">>" (EVar "snd") (EApp (EVar "standsAtLevel") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")))) (EVar "written"))) (DoExpr (EApp (EApp (EApp (EVar "settlePatLitsSince") (EFieldAccess (EVar "env") "teDyn")) (EVar "lits0")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "own")))) (DoExpr (EApp (EApp (EApp (EVar "checkAnnotTooGeneral") (EVar "mctx")) (EVar "ty")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "written")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "checkAnnotatedGoals") (EVar "env")) (ETuple (EVar "ty") (EVar "own") (EVar "given"))) (EVar "scope")) (EVar "oblN0")) (EVar "callN0"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "given")) (EApp (EApp (EVar "closeScope") (EVar "mctx")) (ELit LUnit)) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "exitLevel") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "annot"))) (DoExpr (EVar "annot"))))
(DTypeSig false "inferHeadAnnot" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Ty") (TyCon "Mono")))))
(DFunDef false "inferHeadAnnot" ((PVar "env") (PVar "e") (PVar "ty")) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))) (DoLet false false (PVar "annot") (EApp (EApp (EVar "headAnnotTy") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "ty"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EVar "t")) (EVar "annot"))) (DoExpr (EVar "t"))))
(DTypeSig false "inferPinnedAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferPinnedAt" ((PVar "env") (PVar "e") (PVar "ty") (PVar "expected")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "annot") (EApp (EApp (EVar "headAnnotTy") (EVar "mctx")) (EVar "ty"))) (DoExpr (EMatch (EApp (EVar "appSpineExpr") (EVar "e")) (arm (PTuple (PVar "hd") (PList (PVar "x"))) ((GBool (EApp (EApp (EApp (EVar "builtAt") (EVar "env")) (EVar "annot")) (EVar "expected")))) (EBlock (DoLet false false (PVar "oblN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls"))) (DoLet false false (PVar "callN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls"))) (DoLet false false (PVar "ft") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "hd"))) (DoExpr (EMatch (EApp (EApp (EVar "resultAfterArrows") (ELit (LInt 1))) (EVar "ft")) (arm (PCon "Some" (PVar "res")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EVar "res")) (EVar "annot"))) (DoExpr (EApp (EApp (EApp (EVar "determineKeeping") (EVar "mctx")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "intToString")) (EApp (EVar "monoUnboundIds") (EVar "annot")))) (EVar "omEmpty"))) (EBinOp "++" (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "oblN0")) (EApp (EApp (EVar "callUOblsWindow") (EVar "mctx")) (EVar "callN0"))))))) (arm (PCon "None") () (ELit LUnit)))) (DoLet false false (PVar "dom") (EApp (EApp (EVar "funDomain") (EVar "mctx")) (EApp (EVar "normalize") (EVar "ft")))) (DoLet false false (PVar "t") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferCall") (EVar "env")) (EListLit)) (EVar "hd")) (EVar "x")) (EVar "ft")) (EApp (EApp (EApp (EApp (EVar "inferArgumentAt") (EApp (EApp (EApp (EVar "argumentEnv") (EVar "env")) (EVar "hd")) (EVar "x"))) (EApp (EApp (EVar "calleeName") (EVar "env")) (EVar "hd"))) (EVar "x")) (EVar "dom")))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EVar "t")) (EVar "annot"))) (DoExpr (EVar "t")))) (arm PWild () (EApp (EApp (EApp (EVar "inferHeadAnnot") (EVar "env")) (EVar "e")) (EVar "ty")))))))
(DTypeSig false "inferMatch" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Mono"))))))
(DFunDef false "inferMatch" ((PVar "env") (PVar "want") (PVar "scrut") (PVar "arms")) (EBlock (DoLet false false (PVar "scrutTy") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "scrut"))) (DoLet false false (PVar "values") (EApp (EApp (EApp (EApp (EApp (EVar "inferArms") (EVar "env")) (EVar "want")) (EVar "scrut")) (EVar "scrutTy")) (EVar "arms"))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EApp (EVar "joinDeclared") (EFieldAccess (EVar "env") "teDyn")) (EVar "JoinMatch")) (EVar "want")) (EVar "values"))) (DoExpr (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EApp (EApp (EVar "zipL") (EApp (EApp (EVar "map") (ELam ((PCon "Arm" PWild PWild (PVar "body"))) (EVar "body"))) (EVar "arms"))) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "values")))) (EVar "result"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "scheduleMatchChecks") (EVar "env")) (EVar "scrutTy")) (EApp (EVar "MatchArms") (EVar "arms"))) (EApp (EApp (EVar "matchWarningLoc") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcLoc")) (EVar "arms")))) (DoExpr (EVar "result"))))
(DTypeSig false "inferArms" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono")))))))))
(DFunDef false "inferArms" ((PVar "env") (PVar "want") (PVar "scrut") (PVar "scrutTy") (PVar "arms")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "Arm" (PVar "pat") (PVar "gs") (PVar "body")) (PVar "rest"))) (EBlock (DoLet false false (PVar "value") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferArm") (EVar "env")) (EVar "want")) (EVar "scrut")) (EVar "scrutTy")) (EVar "pat")) (EVar "gs")) (EVar "body"))) (DoExpr (EBinOp "::" (ETuple (EApp (EVar "valueSpanLoc") (EVar "body")) (EVar "value")) (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "arms"))))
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
(DFunDef false "processLetGroup" ((PVar "env") (PVar "binds")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoExpr (EApp (EApp (EVar "enterLevel") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "beginEffectSummaryScope") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "marks") (EApp (EVar "goalMarks") (EVar "mctx"))) (DoLet false false (PVar "summaries") (EApp (EApp (EVar "map") (EApp (EVar "localBindingSummary") (EVar "mctx"))) (EVar "binds"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "entry")) (EApp (EApp (EVar "recordLetBindType") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "entry")))) (EApp (EApp (EVar "zipL") (EVar "binds")) (EVar "summaries")))) (DoLet false false (PVar "placeholders") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (ETuple (EApp (EVar "fst") (EVar "p")) (EApp (EVar "monoScheme") (EFieldAccess (EApp (EVar "snd") (EVar "p")) "bsValue"))))) (EVar "summaries"))) (DoLet false false (PVar "recursive") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (ETuple (EApp (EVar "fst") (EVar "p")) (EApp (EVar "monoScheme") (EFieldAccess (EApp (EVar "snd") (EVar "p")) "bsRecursiveValue"))))) (EVar "summaries"))) (DoLet false false (PVar "env2") (EApp (EApp (EVar "extendLocalVars") (EVar "env")) (EVar "recursive"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "bind")) (EApp (EApp (EVar "forgetLocalAbs") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EVar "letBindName") (EVar "bind"))))) (EVar "binds"))) (DoLet false false (PVar "inferred") (EApp (EApp (EVar "inferLetBinds") (EVar "env2")) (EApp (EApp (EVar "zipL") (EVar "binds")) (EVar "summaries")))) (DoLet false false (PVar "lscopes") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "inferred"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "entry")) (EApp (EApp (EVar "checkRecursiveValue") (EFieldAccess (EVar "env") "teDyn")) (EApp (EVar "snd") (EVar "entry"))))) (EVar "summaries"))) (DoLet false false (PVar "residuals") (EApp (EApp (EApp (EVar "finishValueEffectsKeeping") (EFieldAccess (EVar "env") "teDyn")) (EVar "NumBoundaryOwnedGroup")) (EApp (EApp (EVar "map") (EApp (EVar "letBindGeneralizes") (EVar "env"))) (EApp (EApp (EVar "zipL") (EVar "binds")) (EVar "summaries"))))) (DoLet false false (PVar "kept") (EApp (EApp (EApp (EVar "heldGroup") (EVar "env")) (EApp (EApp (EVar "zipL") (EVar "binds")) (EVar "summaries"))) (EVar "residuals"))) (DoExpr (EApp (EApp (EVar "exitLevel") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "genv") (EApp (EApp (EApp (EApp (EApp (EVar "generalizeGroup") (EVar "env")) (EVar "marks")) (EVar "kept")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "inferred"))) (EApp (EApp (EVar "zipL") (EVar "binds")) (EVar "placeholders")))) (DoLet false false (PVar "addedObls") (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EFieldAccess (EVar "marks") "gmObls"))) (DoLet false false (PVar "callOblsDelta") (EApp (EApp (EVar "liveCallObls") (EVar "mctx")) (EFieldAccess (EVar "marks") "gmCalls"))) (DoLet false false (PVar "schemes") (EApp (EApp (EVar "groupSchemesOf") (EVar "genv")) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EVar "refuseUnanswerable") (EVar "mctx")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "schemes"))) (EApp (EApp (EVar "liveGoalsSince") (EVar "mctx")) (EVar "marks")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "p")) (EApp (EApp (EVar "declareQuantified") (EVar "mctx")) (EApp (EVar "snd") (EVar "p"))))) (EVar "schemes"))) (DoLet false false (PVar "contextOver") (EApp (EVar "oncePerVars") (EApp (EApp (EApp (EVar "inferredContext") (EVar "mctx")) (EVar "callOblsDelta")) (EVar "addedObls")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PCon "LetBind" (PVar "name") PWild (PVar "loc") PWild) (PTuple PWild (PVar "member")))) (EMatch (EApp (EApp (EVar "lookupVar") (EVar "genv")) (EVar "name")) (arm (PCon "Some" (PVar "sch")) () (EBlock (DoLet false false (PVar "context") (EApp (EApp (EApp (EApp (EVar "registerLocalContext") (EVar "mctx")) (EVar "name")) (EVar "sch")) (EVar "contextOver"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "refuseOpenedContext") (EVar "mctx")) (EVar "callOblsDelta")) (EVar "addedObls")) (EVar "context"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "recordHoverBinder") (EVar "mctx")) (EVar "name")) (EApp (EVar "Some") (EVar "loc"))) (EApp (EVar "schemeMono") (EVar "member"))) (EVar "context"))))) (arm (PCon "None") () (ELit LUnit))))) (EApp (EApp (EVar "zipL") (EVar "binds")) (EVar "placeholders")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerLocalGroupAbs") (EVar "genv")) (EFieldAccess (EVar "marks") "gmObls")) (EFieldAccess (EVar "marks") "gmCalls")) (EApp (EApp (EVar "zipL") (EVar "binds")) (EVar "lscopes")))) (DoExpr (EVar "genv"))))
(DTypeSig false "inferLetBinds" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "LetBind") (TyTuple (TyCon "String") (TyCon "BindingSummary")))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "ScopeId")) (TyCon "EffRow"))))))
(DFunDef false "inferLetBinds" ((PVar "_env") (PList)) (EListLit))
(DFunDef false "inferLetBinds" ((PVar "env") (PCons (PTuple (PCon "LetBind" (PVar "name") (PVar "clauses") PWild PWild) (PTuple PWild (PVar "owned"))) (PVar "rest"))) (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EVar "map") (EVar "funClausePair")) (EVar "clauses"))) (DoLet false false (PVar "lscope") (EIf (EApp (EVar "isLocalAbsName") (EVar "name")) (EApp (EVar "Some") (EApp (EApp (EVar "openLocalScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name"))) (EVar "None"))) (DoLet false false (PVar "body") (EApp (EApp (EApp (EApp (EVar "inferMemberRow") (EVar "env")) (EVar "None")) (EVar "owned")) (EVar "pairs"))) (DoExpr (EApp (EApp (EVar "closeLocalScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "lscope"))) (DoLet false false (PVar "evaluated") (EMatch (EVar "pairs") (arm (PList (PTuple (PList) PWild)) () (EVar "body")) (arm PWild () (EVar "pureRow")))) (DoExpr (EMatch (EVar "pairs") (arm (PList (PTuple (PList) PWild)) () (EApp (EApp (EApp (EVar "performEffect") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "curEffect")) (EFieldAccess (EVar "owned") "bsForce"))) (arm PWild () (ELit LUnit)))) (DoExpr (EBinOp "::" (ETuple (EVar "lscope") (EVar "evaluated")) (EApp (EApp (EVar "inferLetBinds") (EVar "env")) (EVar "rest"))))))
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
(DFunDef false "inferClauseEff" ((PVar "outer") (PVar "peel") (PTuple (PVar "written") (PVar "body"))) (EBlock (DoLet false false (PVar "pats") (EApp (EApp (EApp (EVar "curriedParams") (EVar "outer")) (EVar "peel")) (EVar "written"))) (DoLet false false (PVar "env") (EApp (EApp (EApp (EVar "inBodyOf") (EVar "pats")) (EVar "body")) (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "body"))) (EVar "outer")))) (DoLet false false (PVar "lits") (EApp (EApp (EVar "takePatLits") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPats") (EVar "env")) (EVar "pats"))) (DoLet false false (PVar "params") (EApp (EApp (EApp (EApp (EVar "peelOntoParams") (EVar "env")) (EVar "peel")) (EApp (EVar "fst") (EVar "pr"))) (EVar "pats"))) (DoLet false false (PVar "scope") (EApp (EApp (EVar "openExistentialScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EApp (EVar "takeOpenedExistentials") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit)))) (DoExpr (EApp (EApp (EApp (EVar "settlePatLits") (EFieldAccess (EVar "env") "teDyn")) (EVar "None")) (EVar "lits"))) (DoLet false false (PTuple (PVar "bodyTy") (PVar "bodyEff")) (EApp (EApp (EApp (EVar "captureEffects") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "curEffect")) (EApp (EVar "joinCellOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph"))) (ELam (PWild) (EMatch (EVar "peel") (arm (PCon "Some" (PVar "src")) () (EMatch (EApp (EApp (EVar "resultAfterArrows") (EApp (EVar "listLen") (EVar "pats"))) (EVar "src")) (arm (PCon "Some" (PVar "expected")) () (EBlock (DoLet false false (PVar "bodyEnv") (EApp (EApp (EApp (EVar "extendPatVars") (EVar "env")) (EVar "pats")) (EApp (EVar "snd") (EVar "pr")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "returnedInto") (EVar "bodyEnv")) (EVar "body")) (EVar "expected")) (EApp (EApp (EApp (EVar "inferExpected") (EVar "bodyEnv")) (EVar "body")) (EVar "expected")))))) (arm (PCon "None") () (EApp (EApp (EVar "infer") (EApp (EApp (EApp (EVar "extendPatVars") (EVar "env")) (EVar "pats")) (EApp (EVar "snd") (EVar "pr")))) (EVar "body"))))) (arm (PCon "None") () (EApp (EApp (EVar "infer") (EApp (EApp (EApp (EVar "extendPatVars") (EVar "env")) (EVar "pats")) (EApp (EVar "snd") (EVar "pr")))) (EVar "body"))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "closeExistentialScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "scope")) (EVar "bodyTy")) (EApp (EVar "exprLoc") (EVar "body")))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "bodyArrows") (EVar "params")) (EVar "bodyEff")) (EVar "bodyTy")) (EVar "bodyEff")))))
(DTypeSig false "curriedParams" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyCon "Pat"))))))
(DFunDef false "curriedParams" ((PVar "env") (PCon "Some" (PVar "src")) (PAs "written" (PList (PVar "only")))) (EMatch (EApp (EVar "stripLocP") (EVar "only")) (arm (PCon "PTuple" (PVar "ps")) () (EBlock (DoLet false false (PVar "count") (EApp (EVar "listLen") (EVar "ps"))) (DoLet false false (PVar "domains") (EApp (EApp (EVar "peelArrows") (EVar "count")) (EVar "src"))) (DoExpr (EMatch (EApp (EApp (EVar "map") (EVar "headTyconNameMono")) (EVar "domains")) (arm (PCons (PCon "Some" (PVar "first")) PWild) ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EVar "listLen") (EVar "domains")) (EVar "count")) (EBinOp "/=" (EVar "first") (EApp (EVar "tupleHeadTagTc") (EVar "count")))))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "TTypeMismatch")) (EApp (EVar "patLoc") (EVar "only"))) (EBinOp "++" (EBinOp "++" (ELit (LString "this definition takes one tuple, and its signature takes ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "count")))) (ELit (LString " parameters one after another")))) (ELit (LString "write the parameters with spaces between them and no parentheses, as in `f x y = ...`"))) (EVar "None"))) (DoExpr (EVar "ps")))) (arm PWild () (EVar "written")))))) (arm PWild () (EVar "written"))))
(DFunDef false "curriedParams" (PWild PWild (PVar "written")) (EVar "written"))
(DTypeSig false "peelOntoParams" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "peelOntoParams" ((PVar "_env") (PCon "None") (PVar "patTypes") PWild) (EVar "patTypes"))
(DFunDef false "peelOntoParams" ((PVar "_env") (PCon "Some" PWild) (PVar "patTypes") (PList)) (EVar "patTypes"))
(DFunDef false "peelOntoParams" ((PVar "env") (PCon "Some" (PVar "src")) (PVar "patTypes") (PVar "pats")) (EApp (EApp (EApp (EApp (EVar "bindParams") (EVar "env")) (EVar "pats")) (EVar "patTypes")) (EApp (EApp (EVar "peelArrows") (EApp (EVar "listLen") (EVar "pats"))) (EVar "src"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_operators") ((mem "binopOf" false) (mem "unopSpanLoc" false) (mem "inferUnop" false))))
(DUse false (UseGroup ("types" "tc_effects") ((mem "finishValueEffectsKeeping" false) (mem "beginEffectSummaryScope" false) (mem "collectProducedSummary" false) (mem "freshEffectSummary" false) (mem "localBindingSummary" false) (mem "recordEffectBody" false) (mem "registerLocalGroupAbs" false) (mem "DeclaredBy" true) (mem "DeclaredContract" true))))
(DUse false (UseGroup ("types" "tc_term_env") ((mem "extendLocalLet" false) (mem "extendLocalVar" false) (mem "extendLocalVars" false) (mem "lookupHeadRecord" false) (mem "lookupVar" false) (mem "seedAlphaLets" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "determineKeeping" false) (mem "isLocalAbsName" false) (mem "uOblArgs" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "bindOutsideDoMsg" false) (mem "lambdaWhereValueMsg" false))))
(DUse false (UseGroup ("types" "tc_infer_names") ((mem "inferGrantedAt" false) (mem "recordOccurrenceFileBound" false) (mem "inferVar" false) (mem "inferRef" false))))
(DUse false (UseGroup ("types" "tc_signatures") ((mem "openAnnotationScope" false) (mem "checkAnnotatedGoals" false) (mem "writtenPredicates" false) (mem "standsAtLevel" false) (mem "checkAnnotationRow" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "bindFrom" false) (mem "refStored" false) (mem "unifyIn" false))))
(DUse false (UseGroup ("types" "tc_goals") ((mem "GoalKind" true) (mem "SiteKind" true) (mem "UObligation" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "CopiedBase" true) (mem "DoCtx" true) (mem "DynCtx" true) (mem "TcEnv" true) (mem "ModuleCtx" false) (mem "ArgumentRead" true))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeError" false) (mem "pushTypeErrorHelpFixAt" false) (mem "ppTypeHere" false))))
(DUse false (UseGroup ("types" "tc_infer_records") ((mem "assignedFieldNames" false) (mem "checkMissingFields" false) (mem "checkRepeatedFields" false) (mem "fieldAssignNamePair" false) (mem "fieldReadWaits" false) (mem "fieldSelectionWellTyped" false) (mem "firstFieldName" false) (mem "inferFieldOfRecord" false) (mem "instantiateRecordPacking" false) (mem "instantiateRecordUpdate" false) (mem "pushUnknownFieldAssigned" false) (mem "recordFieldMap" false) (mem "recordFieldNames" false) (mem "receiverDeclaresField" false) (mem "recordUpdateWellTyped" false) (mem "resolveFieldRecord" false) (mem "stampedRecordHead" false) (mem "substRecordField" false) (mem "unknownRecordFresh" false) (mem "valueReadWaits" false) (mem "variantUpdateBase" false))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "CDeclared" true) (mem "CDeclaredPrefix" true))))
(DUse false (UseGroup ("types" "tc_discard") ((mem "checkStmtNotDiscarded" false) (mem "isSetIndexMethod" false))))
(DUse false (UseGroup ("types" "tc_grants") ((mem "recordClauseFileBound" false) (mem "recordValueFileBound" false))))
(DUse false (UseGroup ("types" "tc_shadow") ((mem "methodCellOf" false))))
(DUse false (UseGroup ("types" "tc_recording") ((mem "performEffect" false) (mem "recordFileValueFlow" false) (mem "closeScope" false))))
(DUse false (UseGroup ("types" "tc_unify_into") ((mem "OperandOrder" true) (mem "unifyIntoOrd" false) (mem "unifySourceDomains" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "RecordInfo" false) (mem "RecordSubst" false) (mem "BuiltinClass" true))))
(DUse false (UseGroup ("types" "tc_groups") ((mem "GoalMarks" true) (mem "goalMarks" false) (mem "checkAnnotTooGeneral" false) (mem "checkLetGroupCycles" false) (mem "checkRecBindNonFunction" false) (mem "checkRecursiveValue" false) (mem "exprLoc" false) (mem "generalizeGroup" false) (mem "isNonexpansive" false) (mem "letBindGeneralizes" false) (mem "letGroupComponents" false) (mem "localIsValue" false) (mem "refuseOpenedContext" false) (mem "inferredContext" false) (mem "liveGoalsSince" false))))
(DUse false (UseGroup ("types" "tc_solve_check") ((mem "refuseUnanswerable" false))))
(DUse false (UseGroup ("types" "tc_slot_variance") ((mem "monoHasNonCovariantSlot" false))))
(DUse false (UseGroup ("types" "tc_boundary_goals") ((mem "NumBoundaryDisposition" true) (mem "DeclaringBinder" true) (mem "WrittenContext" true))))
(DUse false (UseGroup ("types" "tc_state") ((mem "callUOblsWindow" false) (mem "dynAtIfSome" false) (mem "envAt" false) (mem "envAtIfSome" false) (mem "wLive" false) (mem "wMark" false) (mem "wWindow" false))))
(DUse false (UseGroup ("types" "tc_goal_preds") ((mem "liveCallObls" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "holdsIndex" false) (mem "oncePerVars" false) (mem "monoUnboundIds" false) (mem "tyvarId" false) (mem "expectedParamTypes" false) (mem "headTyconNameMono" false) (mem "joinCellOf" false) (mem "litType" false) (mem "monoHasArrowInSlot" false) (mem "monoScheme" false) (mem "peelArrows" false) (mem "resultAfterArrows" false) (mem "atSlots" false) (mem "schemeMono" false) (mem "tconBuiltin" false) (mem "tupleMono" false) (mem "tyVarNames" false))))
(DUse false (UseGroup ("types" "tc_application") ((mem "doChainIsDeferred" false) (mem "plainParameters" false) (mem "callMeantHelp" false) (mem "argumentEnv" false) (mem "inferCall" false) (mem "isDoLoweredAndThenCalleeExpr" false) (mem "inferApp" false) (mem "noteDoStatement" false) (mem "inBodyOf" false))))
(DUse false (UseGroup ("types" "tc_bodies") ((mem "ConstraintReg" true))))
(DUse false (UseGroup ("types" "tc_joins") ((mem "joinValueTypes" false) (mem "settlePendingJoins" false) (mem "valueJoinOps" false))))
(DUse false (UseGroup ("types" "tc_occurrence") ((mem "inferMethodAtCell" false) (mem "inferNumLit" false) (mem "inferWideLit" false) (mem "OperatorSite" true) (mem "recordNegatedLitRange" false) (mem "recordUnopSite" false) (mem "siteHeadCell" false) (mem "siteRouteCell" false))))
(DUse false (UseGroup ("types" "tc_expr_shape") ((mem "stmtSpanLoc" false) (mem "baseName" false) (mem "occurrenceName" false) (mem "buildsValue" false) (mem "calleeName" false) (mem "takesAPartsValue" false) (mem "endsIn" false) (mem "appSpineExpr" false) (mem "plainAppHead" false) (mem "lamUnderLoc" false) (mem "sourceBindingArity" false) (mem "isOmittedElse" false) (mem "valueSpanLoc" false))))
(DUse false (UseGroup ("types" "tc_pat") ((mem "bindParams" false) (mem "bindPat" false) (mem "closeExistentialScope" false) (mem "extendPatVars" false) (mem "inferPat" false) (mem "inferPats" false) (mem "meetingAt" false) (mem "openExistentialScope" false) (mem "patOpensExistentials" false) (mem "recordLetBindType" false) (mem "recordHoverBinder" false) (mem "settlePatLits" false) (mem "takeOpenedExistentials" false) (mem "takePatLits" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "funClausePair" false))))
(DUse false (UseGroup ("types" "tc_held") ((mem "HeldFieldRead" true) (mem "JoinContext" true) (mem "CheckedArms" true))))
(DUse false (UseGroup ("types" "tc_match_checks") ((mem "scheduleMatchChecks" false) (mem "checkBinderPats" false) (mem "checkBinderPat" false) (mem "matchWarningLoc" false))))
(DUse false (UseGroup ("types" "tc_decls") ((mem "astTypeFreshTbl" false) (mem "headAnnotTy" false) (mem "ConvertedTy" true) (mem "SigScheme" true))))
(DUse false (UseGroup ("types" "tc_bindings") ((mem "EnvBinding" true) (mem "ValueScheme" true))))
(DUse false (UseGroup ("types" "tc_local_binding") ((mem "OpenLocal" true) (mem "openLocalBinding" false) (mem "generalizeLocal" false) (mem "forgetLocalAbs" false) (mem "openLocalScope" false) (mem "closeLocalScope" false) (mem "registerLocalContext" false) (mem "declareQuantified" false) (mem "groupSchemesOf" false) (mem "heldMember" false))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "enterLevel" false) (mem "freshVar" false) (mem "openRow" false) (mem "optionOrFresh" false) (mem "poisonMismatchVars" false) (mem "lowerToCurrent" false))))
(DUse false (UseGroup ("types" "tc_value_slots") ((mem "builtAt" false) (mem "givesSlots" false) (mem "partInto" false) (mem "meetsBuilt" false) (mem "returningAtSlots" false) (mem "parameterSlot" false) (mem "funDomain" false) (mem "argumentInto" false) (mem "argumentIntoOrd" false) (mem "checkedInto" false) (mem "joinDeclared" false) (mem "returnedInto" false) (mem "storedAt" false))))
(DUse false (UseGroup ("types" "tc_deferred") ((mem "exitLevel" false) (mem "settleFieldReads" false) (mem "settlePatLitsSince" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "patLoc" false) (mem "stripLocP" false) (mem "OpPlace" true) (mem "stripLocE" false) (mem "Arm" true) (mem "BinderId" true) (mem "DoStmt" true) (mem "EvId" true) (mem "Expr" true) (mem "FieldAssign" true) (mem "Guard" true) (mem "LetBind" true) (mem "Loc" true) (mem "Pat" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "isPathThrough" false) (mem "letBindName" false) (mem "sameSource" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" true) (mem "EffRow" true) (mem "collectRows" false) (mem "effrowLabels" false) (mem "pureRow" false))))
(DUse false (UseGroup ("types" "repr") ((mem "AuthResidual" true) (mem "Mono" true) (mem "normalize" false) (mem "tupleHeadTagTc" false))))
(DUse false (UseGroup ("types" "effect_bindings") ((mem "BindingSummary" true) (mem "bodyArrows" false) (mem "bodyRowAt" false) (mem "newBindingSummary" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omLookup" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("list") ((mem "indexed" false) (mem "last" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("support" "util") ((mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "zipL" false) (mem "filterList" false))))
(DUse false (UseGroup ("types" "effect_infer") ((mem "captureEffects" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "exprSpanLoc" false))))
(DUse false (UseGroup ("list") ((mem "zipWith" false))))
(DUse false (UseGroup ("types" "effect_values") ((mem "joinProducedEnvelope" false))))
(DTypeSig false "infer" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyCon "Mono"))))
(DFunDef false "infer" ((PVar "_env") (PCon "ELit" (PVar "l"))) (EApp (EVar "litType") (EVar "l")))
(DFunDef false "infer" ((PVar "env") (PCon "ENumLit" (PVar "n") (PVar "ev") PWild)) (EApp (EApp (EApp (EVar "inferNumLit") (EVar "env")) (EVar "n")) (EVar "ev")))
(DFunDef false "infer" ((PVar "env") (PCon "EWideLit" (PVar "hi") (PVar "lo") (PVar "ev") (PVar "lx"))) (EApp (EApp (EApp (EApp (EApp (EVar "inferWideLit") (EVar "env")) (EVar "hi")) (EVar "lo")) (EVar "ev")) (EVar "lx")))
(DFunDef false "infer" ((PVar "env") (PCon "EVar" (PVar "x"))) (EApp (EApp (EVar "inferVar") (EVar "env")) (EVar "x")))
(DFunDef false "infer" ((PVar "env") (PCon "ERef" (PVar "x") (PVar "r"))) (EApp (EApp (EApp (EVar "inferRef") (EVar "env")) (EVar "x")) (EVar "r")))
(DFunDef false "infer" ((PVar "env") (PCon "EApp" (PVar "f") (PVar "x"))) (EApp (EApp (EApp (EApp (EVar "inferAppExpr") (EVar "env")) (EListLit)) (EVar "f")) (EVar "x")))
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
(DFunDef false "inDoChain" ((PVar "env") (PVar "l") (PVar "e")) (EBlock (DoExpr (EIf (EApp (EVar "isDoLoweredAndThenCalleeExpr") (EApp (EApp (EVar "EDoOrigin") (EVar "l")) (EVar "e"))) (EApp (EVar "noteDoStatement") (EFieldAccess (EVar "env") "teDyn")) (ELit LUnit))) (DoLet false false (PVar "doCtx") (ERecordCreate "DoCtx" ((fa "doLoc" (EVar "l")) (fa "doDeferred" (EApp (EVar "doChainIsDeferred") (EVar "e"))) (fa "doChain" (EVar "e")) (fa "doReported" (EApp (EVar "Ref") (EVar "False"))) (fa "doUnitReported" (EApp (EVar "Ref") (EVar "False")))))) (DoExpr (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcDo" (EApp (EVar "Some") (EVar "doCtx")))))))))))
(DTypeSig false "inferArrayLit" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Mono"))))
(DFunDef false "inferArrayLit" ((PVar "env") (PVar "es")) (EBlock (DoLet false false (PVar "produced") (EApp (EApp (EVar "inferProduced") (EVar "env")) (EVar "es"))) (DoLet false false (PVar "elem") (EApp (EApp (EApp (EVar "joinValueTypes") (EFieldAccess (EVar "env") "teDyn")) (EVar "JoinArray")) (EVar "produced"))) (DoExpr (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EApp (EApp (EVar "zipL") (EVar "es")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "produced")))) (EDictApp "elem"))) (DoExpr (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "Array")))) (EDictApp "elem")))))
(DTypeSig false "inferIntRange" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferIntRange" ((PVar "env") (PVar "lo") (PVar "hi") (PVar "container")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "lo"))) (EApp (EVar "tconBuiltin") (ELit (LString "Int"))))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "hi"))) (EApp (EVar "tconBuiltin") (ELit (LString "Int"))))) (DoExpr (EApp (EApp (EVar "TApp") (EVar "container")) (EApp (EVar "tconBuiltin") (ELit (LString "Int")))))))
(DTypeSig false "inferBlock" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyCon "Mono")))))
(DFunDef false "inferBlock" ((PVar "_env") PWild (PList)) (EApp (EVar "tconBuiltin") (ELit (LString "Unit"))))
(DFunDef false "inferBlock" ((PVar "env") (PVar "want") (PList (PVar "s"))) (EApp (EApp (EApp (EVar "inferLastStmt") (EVar "env")) (EVar "want")) (EVar "s")))
(DFunDef false "inferBlock" ((PVar "env") (PVar "want") (PCons (PVar "s") (PVar "rest"))) (EApp (EApp (EApp (EVar "inferBlock") (EApp (EApp (EVar "inferStmt") (EVar "env")) (EVar "s"))) (EVar "want")) (EVar "rest")))
(DTypeSig false "inferLastStmt" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "DoStmt") (TyCon "Mono")))))
(DFunDef false "inferLastStmt" ((PVar "env") (PVar "want") (PCon "DoExpr" (PVar "e"))) (EApp (EApp (EApp (EVar "inferTails") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "e"))) (EVar "env"))) (EVar "want")) (EVar "e")))
(DFunDef false "inferLastStmt" ((PVar "env") PWild (PVar "s")) (EBlock (DoLet false false PWild (EApp (EApp (EVar "inferStmt") (EVar "env")) (EVar "s"))) (DoExpr (EApp (EVar "tconBuiltin") (ELit (LString "Unit"))))))
(DTypeSig false "inferStmt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "DoStmt") (TyCon "TcEnv"))))
(DFunDef false "inferStmt" ((PVar "outer") (PVar "s")) (EApp (EApp (EVar "envAt") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "outer") "teDyn") "dcModule") "mcLoc")) (EApp (EApp (EVar "inferStmtAt") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "stmtSpanLoc") (EVar "s"))) (EVar "outer"))) (EVar "s"))))
(DTypeSig false "inferStmtAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "DoStmt") (TyCon "TcEnv"))))
(DFunDef false "inferStmtAt" ((PVar "env") (PCon "DoExpr" (PVar "e"))) (EBlock (DoLet false false (PVar "oblN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls"))) (DoLet false false (PVar "t") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkStmtNotDiscarded") (EFieldAccess (EVar "env") "teDyn")) (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "implObls")) (EVar "oblN0"))) (EVar "t")) (EVar "e"))) (DoExpr (EVar "env"))))
(DFunDef false "inferStmtAt" ((PVar "env") (PCon "DoLet" PWild (PCon "True") (PCon "PVar" (PVar "x") (PVar "xloc") (PVar "bid")) (PVar "e") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "blockRecLet") (EVar "env")) (EVar "x")) (EApp (EVar "Some") (EVar "xloc"))) (EVar "bid")) (EVar "e")))
(DFunDef false "inferStmtAt" ((PVar "env") (PCon "DoLet" PWild PWild (PVar "pat") (PVar "e") PWild)) (EApp (EApp (EApp (EVar "blockLet") (EVar "env")) (EVar "pat")) (EVar "e")))
(DFunDef false "inferStmtAt" ((PVar "env") (PCon "DoAssign" (PVar "x") (PVar "e"))) (EApp (EApp (EApp (EVar "extendLocalVar") (EVar "env")) (EVar "x")) (EApp (EVar "monoScheme") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e")))))
(DFunDef false "inferStmtAt" ((PVar "env") (PCon "DoBind" (PVar "pat") (PVar "e"))) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))) (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "TBindOutsideDo")) (EVar "bindOutsideDoMsg"))) (DoLet false false (PVar "lits") (EApp (EApp (EVar "takePatLits") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPat") (EVar "env")) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "bindPat") (EVar "env")) (EVar "pat")) (EApp (EVar "fst") (EVar "pr"))) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EVar "settlePatLits") (EFieldAccess (EVar "env") "teDyn")) (EApp (EVar "patLoc") (EVar "pat"))) (EVar "lits"))) (DoExpr (EApp (EApp (EApp (EVar "extendPatVars") (EVar "env")) (EListLit (EVar "pat"))) (EApp (EVar "snd") (EVar "pr"))))))
(DTypeSig false "blockRecLet" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "BinderId") (TyFun (TyCon "Expr") (TyCon "TcEnv")))))))
(DFunDef false "blockRecLet" ((PVar "env") (PVar "x") (PVar "xloc") (PVar "bid") (PVar "e")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoExpr (EApp (EApp (EApp (EVar "checkRecBindNonFunction") (EVar "mctx")) (EVar "x")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "enterLevel") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "local") (EApp (EApp (EVar "openLocalBinding") (EVar "mctx")) (EVar "x"))) (DoLet false false (PTuple (PVar "t") (PVar "residuals")) (EApp (EApp (EApp (EVar "inferRecursiveValue") (EVar "env")) (EVar "x")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "closeLocalScope") (EVar "mctx")) (EFieldAccess (EVar "local") "olScope"))) (DoLet false false (PVar "kept") (EApp (EApp (EApp (EApp (EVar "heldMember") (EVar "env")) (EVar "residuals")) (ELit (LInt 0))) (ETuple (EVar "x") (EVar "e") (EVar "t")))) (DoExpr (EApp (EApp (EVar "exitLevel") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "sch") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "generalizeLocal") (EVar "env")) (EVar "local")) (ETuple (EVar "x") (EVar "xloc") (EVar "bid"))) (EVar "kept")) (EVar "True")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EVar "seedAlphaLets") (EApp (EApp (EApp (EVar "extendLocalVar") (EVar "env")) (EVar "x")) (EVar "sch"))) (EVar "x")) (EVar "e")))))
(DTypeSig false "inferEvaluated" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyCon "EffRow"))))))
(DFunDef false "inferEvaluated" ((PVar "env") (PVar "e")) (EBlock (DoLet false false (PVar "ambient") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "curEffect")) (DoLet false false (PVar "before") (EUnOp "!" (EVar "ambient"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ambient")) (EListLit))) (DoLet false false (PVar "t") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))) (DoLet false false (PVar "recorded") (EUnOp "!" (EVar "ambient"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ambient")) (EApp (EApp (EVar "prependRows") (EVar "recorded")) (EVar "before")))) (DoExpr (ETuple (EVar "t") (EVar "recorded")))))
(DTypeSig false "prependRows" (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyApp (TyCon "List") (TyCon "EffRow")))))
(DFunDef false "prependRows" ((PList) (PVar "rest")) (EVar "rest"))
(DFunDef false "prependRows" ((PCons (PVar "row") (PVar "rows")) (PVar "rest")) (EBinOp "::" (EVar "row") (EApp (EApp (EVar "prependRows") (EVar "rows")) (EVar "rest"))))
(DTypeSig false "heldGroup" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "LetBind") (TyTuple (TyCon "String") (TyCon "BindingSummary")))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "AuthResidual"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "AuthResidual")))))))
(DFunDef false "heldGroup" ((PVar "env") (PVar "members") (PVar "residuals")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "index") (PTuple (PCon "LetBind" (PVar "name") (PVar "clauses") PWild PWild) (PTuple PWild (PVar "owned"))))) (EMatch (EApp (EApp (EMethodRef "map") (EVar "funClausePair")) (EVar "clauses")) (arm (PList (PTuple (PList) (PVar "rhs"))) () (EApp (EApp (EApp (EApp (EVar "heldMember") (EVar "env")) (EVar "acc")) (EMethodRef "index")) (ETuple (EVar "name") (EVar "rhs") (EFieldAccess (EVar "owned") "bsValue")))) (arm PWild () (EVar "acc"))))) (EVar "residuals")) (EApp (EVar "indexed") (EVar "members"))))
(DTypeSig false "blockLet" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "TcEnv")))))
(DFunDef false "blockLet" ((PVar "env") (PCon "PVar" (PVar "x") (PVar "xloc") (PVar "bid")) (PVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "inferLetVar") (EVar "env")) (EVar "x")) (EVar "xloc")) (EVar "bid")) (EVar "e")))
(DFunDef false "blockLet" ((PVar "env") (PVar "pat") (PVar "e")) (EApp (EApp (EApp (EVar "bindLetPattern") (EVar "env")) (EVar "pat")) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))))
(DTypeSig false "inferLetVar" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "BinderId") (TyFun (TyCon "Expr") (TyCon "TcEnv")))))))
(DFunDef false "inferLetVar" ((PVar "env") (PVar "x") (PVar "xloc") (PVar "bid") (PVar "e")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoExpr (EApp (EApp (EVar "enterLevel") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "beginEffectSummaryScope") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "local") (EApp (EApp (EVar "openLocalBinding") (EVar "mctx")) (EVar "x"))) (DoLet false false (PTuple (PVar "t") (PVar "evaluated")) (EApp (EApp (EVar "inferEvaluated") (EVar "env")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "closeLocalScope") (EVar "mctx")) (EFieldAccess (EVar "local") "olScope"))) (DoLet false false (PVar "residuals") (EApp (EApp (EApp (EVar "finishValueEffectsKeeping") (EFieldAccess (EVar "env") "teDyn")) (EVar "NumBoundaryOwnedMember")) (EListLit (ETuple (EApp (EApp (EVar "isNonexpansive") (EVar "env")) (EVar "e")) (EVar "t"))))) (DoLet false false (PVar "kept") (EApp (EApp (EApp (EApp (EVar "heldMember") (EVar "env")) (EVar "residuals")) (ELit (LInt 0))) (ETuple (EVar "x") (EVar "e") (EVar "t")))) (DoExpr (EApp (EApp (EVar "exitLevel") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "isValue") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "localIsValue") (EVar "env")) (EFieldAccess (EVar "local") "olMarks")) (EVar "x")) (EVar "bid")) (EVar "t")) (EVar "evaluated")) (EListLit (EVar "e")))) (DoLet false false (PVar "sch") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "generalizeLocal") (EVar "env")) (EVar "local")) (ETuple (EVar "x") (EApp (EVar "Some") (EVar "xloc")) (EVar "bid"))) (EVar "kept")) (EVar "isValue")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "extendLocalLet") (EVar "env")) (EVar "x")) (EVar "sch")) (EVar "e")))))
(DTypeSig false "bindLetPattern" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Pat") (TyFun (TyCon "Mono") (TyCon "TcEnv")))))
(DFunDef false "bindLetPattern" ((PVar "env") (PVar "pat") (PVar "t")) (EBlock (DoLet false false (PVar "lits") (EApp (EApp (EVar "takePatLits") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPat") (EVar "env")) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "bindPat") (EVar "env")) (EVar "pat")) (EApp (EVar "fst") (EVar "pr"))) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EVar "settlePatLits") (EFieldAccess (EVar "env") "teDyn")) (EApp (EVar "patLoc") (EVar "pat"))) (EVar "lits"))) (DoExpr (EApp (EApp (EApp (EVar "checkBinderPat") (EVar "env")) (EApp (EVar "fst") (EVar "pr"))) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EVar "extendPatVars") (EVar "env")) (EListLit (EVar "pat"))) (EApp (EVar "snd") (EVar "pr"))))))
(DTypeSig false "inferRecordCreate" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyCon "Mono"))))))
(DFunDef false "inferRecordCreate" ((PVar "env") (PVar "name") (PVar "org") (PVar "fields")) (EMatch (EApp (EApp (EApp (EVar "lookupHeadRecord") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "org")) (arm (PCon "None") () (EApp (EApp (EVar "unknownRecordFresh") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name"))) (arm (PCon "Some" (PVar "ri")) () (EApp (EApp (EApp (EApp (EVar "inferRecordCreateWith") (EVar "env")) (EVar "name")) (EVar "ri")) (EVar "fields")))))
(DTypeSig false "inferRecordCreateWith" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyCon "Mono"))))))
(DFunDef false "inferRecordCreateWith" ((PVar "env") (PVar "rname") (PVar "ri") (PVar "fields")) (EBlock (DoLet false false (PVar "sr") (EApp (EApp (EVar "instantiateRecordPacking") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "ri"))) (DoExpr (EApp (EApp (EApp (EVar "checkRepeatedFields") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "rname")) (EVar "fields"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkMissingFields") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "rname")) (EApp (EVar "recordFieldNames") (EVar "ri"))) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (EVar "fieldAssignNamePair")) (EVar "fields"))) (EVar "omEmpty")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifyFieldAssignsIdx") (EVar "env")) (EVar "rname")) (EVar "ri")) (EApp (EVar "fst") (EVar "sr"))) (EVar "fields"))) (DoExpr (EApp (EVar "snd") (EVar "sr")))))
(DTypeSig false "unifyFieldAssignsIdx" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyFun (TyCon "RecordSubst") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyCon "Unit")))))))
(DFunDef false "unifyFieldAssignsIdx" ((PVar "env") (PVar "rname") (PVar "ri") (PVar "subst") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "FieldAssign" (PVar "fn") (PVar "val")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "flowFieldAssign") (EVar "env")) (EVar "rname")) (EVar "ri")) (EVar "subst")) (EVar "fn")) (EVar "val")) (EVar "None"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "flowFieldAssign" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyFun (TyCon "RecordSubst") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyCon "Unit")))))))))
(DFunDef false "flowFieldAssign" ((PVar "env") (PVar "rname") (PVar "ri") (PVar "subst") (PVar "fn") (PVar "val") (PVar "known")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "fn")) (EApp (EVar "recordFieldMap") (EVar "ri"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "pushUnknownFieldAssigned") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "fn")) (EVar "rname")) (EApp (EVar "recordFieldNames") (EVar "ri")))) (arm (PCon "Some" (PVar "fm")) () (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "val"))) (EVar "env"))) (DoLet false false (PVar "slot") (EApp (EApp (EApp (EVar "substRecordField") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "subst")) (EVar "fm"))) (DoLet false false (PVar "vt") (EMatch (EVar "known") (arm (PCon "Some" (PVar "t")) () (EVar "t")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "inferExpected") (EVar "at")) (EVar "val")) (EVar "slot"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "argumentIntoOrd") (EVar "ValueFirst")) (EVar "at")) (EApp (EVar "Some") (EVar "val"))) (EVar "slot")) (EVar "vt")))))))
(DTypeSig false "inferFieldAccess" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Mono"))))))
(DFunDef false "inferFieldAccess" ((PVar "env") (PVar "e") (PVar "fname") (PVar "ev")) (EMatch (EFieldAccess (EVar "env") "teCopiedBase") (arm (PCon "Some" (PVar "copied")) ((GBool (EApp (EApp (EVar "sameSource") (EFieldAccess (EVar "copied") "cbBase")) (EVar "e")))) (EApp (EApp (EApp (EApp (EApp (EVar "readCopiedField") (EVar "env")) (EVar "copied")) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))) (EVar "fname")) (EVar "ev"))) (arm PWild ((GBool (EBinOp "==" (EVar "fname") (ELit (LString "value"))))) (EApp (EApp (EApp (EVar "inferValueField") (EVar "env")) (EVar "e")) (EVar "ev"))) (arm PWild () (EBlock (DoLet false false (PVar "te") (EApp (EVar "normalize") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e")))) (DoExpr (EIf (EApp (EApp (EApp (EVar "fieldReadWaits") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "te")) (EVar "fname")) (EApp (EApp (EApp (EApp (EVar "holdFieldRead") (EVar "env")) (EVar "te")) (EVar "False")) (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EVar "readFieldOf") (EVar "env")) (EVar "t")) (EVar "fname")) (EVar "ev")))) (EApp (EApp (EApp (EApp (EVar "readFieldOf") (EVar "env")) (EVar "te")) (EVar "fname")) (EVar "ev"))))))))
(DTypeSig false "readCopiedField" (TyFun (TyCon "TcEnv") (TyFun (TyCon "CopiedBase") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Mono")))))))
(DFunDef false "readCopiedField" ((PVar "env") (PVar "copied") (PVar "te") (PVar "fname") (PVar "ev")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EApp (EApp (EVar "siteHeadCell") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "ev"))) (EApp (EApp (EVar "stampedRecordHead") (EFieldAccess (EVar "copied") "cbCtor")) (EFieldAccess (EVar "copied") "cbRecord")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "inferFieldOfRecord") (EFieldAccess (EVar "env") "teDyn")) (EVar "te")) (EFieldAccess (EVar "copied") "cbCtor")) (EFieldAccess (EVar "copied") "cbRecord")) (EVar "fname")))))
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
(DFunDef false "inferVariantUpdate" ((PVar "env") (PVar "cname") (PVar "org") (PVar "base") (PVar "fields")) (EMatch (EApp (EApp (EApp (EVar "lookupHeadRecord") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "cname")) (EVar "org")) (arm (PCon "None") () (EApp (EApp (EVar "unknownRecordFresh") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "cname"))) (arm (PCon "Some" (PVar "ri")) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "baseName") (EApp (EVar "stripLocE") (EVar "base")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "variantUpdateBase") (EVar "env")) (EApp (EVar "exprSpanLoc") (EVar "base"))) (EVar "name")) (EVar "cname")) (EVar "org")) (EVar "ri")) (EVar "base")) (EVar "fields"))) (DoLet false false (PVar "reading") (EIf (EApp (EApp (EDictApp "any") (EApp (EVar "isPathThrough") (EVar "base"))) (EVar "fields")) (ERecordUpdate (EVar "env") ((fa "teCopiedBase" (EApp (EVar "Some") (ERecordCreate "CopiedBase" ((fa "cbBase" (EVar "base")) (fa "cbCtor" (EVar "cname")) (fa "cbRecord" (EVar "ri")))))))) (EVar "env"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "inferRecordUpdateWith") (EVar "reading")) (EVar "cname")) (EVar "base")) (EVar "fields")) (EVar "ri")))))))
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
(DTypeSig false "inferUnopE" (TyFun (TyCon "TcEnv") (TyFun (TyCon "EvId") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Mono"))))))
(DFunDef false "inferUnopE" ((PVar "env") (PVar "ev") (PVar "op") (PVar "e")) (EBlock (DoLet false false (PVar "dref") (EApp (EApp (EVar "siteRouteCell") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "ev"))) (DoLet false false (PVar "inner") (EMatch (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcForeignCall") (arm (PCon "None") () (EVar "env")) (arm (PCon "Some" PWild) () (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcForeignCall" (EVar "None")))))))))) (DoLet false false (PVar "t") (EApp (EApp (EVar "infer") (EVar "inner")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "recordUnopSite") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ERecordCreate "OperatorSite" ((fa "opNode" (EVar "ev")) (fa "opSpelling" (EVar "op")) (fa "opRoute" (EVar "dref")) (fa "opOperand" (EVar "t")))))) (DoExpr (EIf (EBinOp "==" (EVar "op") (ELit (LString "-"))) (EApp (EApp (EApp (EVar "recordNegatedLitRange") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "t")) (EVar "e")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "inferUnop") (EFieldAccess (EVar "env") "teDyn")) (EVar "op")) (EVar "t")))))
(DTypeSig false "inferInfix" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Mono"))))))
(DFunDef false "inferInfix" ((PVar "env") (PVar "op") (PVar "l") (PVar "r")) (EBlock (DoLet false false (PVar "ft") (EApp (EApp (EVar "inferVar") (EVar "env")) (EVar "op"))) (DoLet false false (PVar "lt") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "l"))) (DoLet false false (PVar "rt") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "r"))) (DoLet false false (PVar "inner") (EApp (EApp (EVar "EApp") (EApp (EVar "EVar") (EVar "op"))) (EVar "l"))) (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EVar "inferApp") (EVar "env")) (EApp (EApp (EVar "EApp") (EVar "inner")) (EVar "r"))) (EApp (EApp (EApp (EApp (EVar "inferApp") (EVar "env")) (EVar "inner")) (EVar "ft")) (EMethodRef "lt"))) (EVar "rt"))) (DoExpr (EApp (EApp (EVar "settleFieldReads") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "False"))) (DoExpr (EVar "res"))))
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
(DFunDef false "inferExpected" ((PVar "env") (PVar "e") (PVar "expected")) (EIf (EApp (EVar "takesAPartsValue") (EVar "e")) (EApp (EApp (EApp (EVar "inferTails") (EVar "env")) (EApp (EVar "Some") (EVar "expected"))) (EVar "e")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "inferResultFirst") (EVar "env")) (EVar "e")) (EVar "expected")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "inferListLitAt" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "inferListLitAt" ((PVar "env") (PVar "es") (PVar "elem")) (EBlock (DoLet false false (PVar "produced") (EApp (EApp (EApp (EVar "checkedEach") (EVar "env")) (EVar "es")) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EDictApp "elem"))) (EVar "es")))) (DoLet false false (PVar "joined") (EApp (EApp (EApp (EVar "joinValueTypes") (EFieldAccess (EVar "env") "teDyn")) (EVar "JoinList")) (EVar "produced"))) (DoExpr (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EApp (EApp (EVar "zipL") (EVar "es")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "produced")))) (EVar "joined"))) (DoExpr (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "List")))) (EVar "joined")))))
(DTypeSig false "inferArrayLitAt" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "inferArrayLitAt" ((PVar "env") (PVar "es") (PVar "elem")) (EBlock (DoLet false false (PVar "produced") (EApp (EApp (EApp (EVar "checkedEach") (EVar "env")) (EVar "es")) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EDictApp "elem"))) (EVar "es")))) (DoLet false false (PVar "joined") (EApp (EApp (EApp (EVar "joinValueTypes") (EFieldAccess (EVar "env") "teDyn")) (EVar "JoinArray")) (EVar "produced"))) (DoExpr (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EApp (EApp (EVar "zipL") (EVar "es")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "produced")))) (EVar "joined"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "argumentInto") (EVar "env")) (EVar "None")) (EDictApp "elem")) (EVar "joined"))) (DoExpr (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "Array")))) (EDictApp "elem")))))
(DTypeSig false "inferTupleAt" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Mono")))))
(DFunDef false "inferTupleAt" ((PVar "env") (PVar "es") (PVar "slots")) (EBlock (DoLet false false (PVar "members") (EApp (EApp (EVar "zipL") (EVar "es")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EApp (EVar "checkedEach") (EVar "env")) (EVar "es")) (EVar "slots"))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "member")) (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EListLit (EVar "member"))) (EApp (EVar "snd") (EVar "member"))))) (EVar "members"))) (DoExpr (EApp (EVar "tupleMono") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "members"))))))
(DTypeSig false "checkedEach" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono")))))))
(DFunDef false "checkedEach" ((PVar "env") (PVar "es") (PVar "slots")) (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "e") (PVar "slot")) (ETuple (EApp (EVar "valueSpanLoc") (EVar "e")) (EApp (EApp (EApp (EVar "inferPart") (EVar "env")) (EVar "e")) (EVar "slot"))))) (EVar "es")) (EVar "slots")))
(DTypeSig false "inferPart" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "inferPart" ((PVar "env") (PVar "e") (PVar "slot")) (EBlock (DoLet false false (PVar "actual") (EIf (EApp (EApp (EVar "endsIn") (EVar "buildsValue")) (EVar "e")) (EApp (EApp (EApp (EVar "inferExpected") (EVar "env")) (EVar "e")) (EVar "slot")) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "partInto") (EVar "env")) (EVar "e")) (EVar "slot")) (EVar "actual")))))
(DTypeSig false "inferArgument" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferArgument" ((PVar "env") (PVar "f") (PVar "x") (PVar "ft")) (EMatch (EApp (EVar "normalize") (EVar "ft")) (arm (PCon "TFun" (PVar "domain") PWild PWild) () (EApp (EApp (EApp (EApp (EVar "inferArgumentAt") (EVar "env")) (EApp (EApp (EVar "calleeName") (EVar "env")) (EVar "f"))) (EVar "x")) (EVar "domain"))) (arm PWild () (EApp (EApp (EVar "infer") (EVar "env")) (EVar "x")))))
(DTypeSig false "inferArgumentAt" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferArgumentAt" ((PVar "env") (PVar "callee") (PVar "x") (PVar "domain")) (EIf (EBinOp "&&" (EApp (EApp (EVar "endsIn") (EVar "buildsValue")) (EVar "x")) (EApp (EVar "givesSlots") (EVar "domain"))) (EBlock (DoLet false false (PVar "building") (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcBuilding" (EApp (EVar "Some") (ETuple (EVar "callee") (EVar "domain"))))))) (DoExpr (EApp (EApp (EApp (EVar "inferExpected") (ERecordUpdate (EVar "env") ((fa "teDyn" (EVar "building"))))) (EVar "x")) (EVar "domain")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "x")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "inferBuiltAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferBuiltAt" ((PVar "env") (PVar "hd") (PVar "args") (PVar "expected")) (EBlock (DoLet false false (PVar "posed") (EApp (EVar "goalsPosed") (EVar "env"))) (DoLet false false (PVar "ft") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "hd"))) (DoLet false false (PVar "built") (EMatch (EApp (EApp (EVar "resultAfterArrows") (EApp (EVar "listLen") (EVar "args"))) (EVar "ft")) (arm (PCon "Some" (PVar "res")) ((GBool (EApp (EApp (EVar "meetsBuilt") (EVar "res")) (EVar "expected")))) (EApp (EVar "Some") (EVar "res"))) (arm PWild () (EVar "None")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "builtArguments") (EVar "env")) (EVar "posed")) (EVar "built")) (EVar "expected")) (EVar "hd")) (EVar "ft")) (EVar "args")))))
(DTypeSig false "builtArguments" (TyFun (TyCon "TcEnv") (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Mono") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Mono")))))))))
(DFunDef false "builtArguments" ((PVar "env") (PVar "posed") (PVar "built") (PVar "expected") (PVar "hd") (PVar "headTy") (PVar "args")) (ELetGroup ((lgb "go" (clause (PWild (PVar "ft") (PList)) (EVar "ft")) (clause ((PVar "appSoFar") (PVar "ft") (PCons (PVar "x") (PVar "later"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "settleElementSlot") (EVar "env")) (EVar "posed")) (EVar "appSoFar")) (EVar "ft"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "EApp") (EVar "appSoFar")) (EVar "x"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "builtArgument") (EVar "env")) (EVar "built")) (EVar "expected")) (EVar "later")) (EVar "appSoFar")) (EVar "ft")) (EVar "x"))) (EVar "later"))))))) (EApp (EApp (EApp (EVar "go") (EVar "hd")) (EVar "headTy")) (EVar "args"))))
(DTypeSig false "builtArgument" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Expr") (TyCon "Mono")))))))))
(DFunDef false "builtArgument" ((PVar "env") (PVar "built") (PVar "expected") (PVar "later") (PVar "appSoFar") (PVar "ft") (PVar "x")) (EBlock (DoLet false false (PVar "dom") (EApp (EApp (EVar "funDomain") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EVar "normalize") (EVar "ft")))) (DoLet false false (PVar "res") (EMatch (ETuple (EApp (EVar "lamUnderLoc") (EVar "x")) (EApp (EApp (EApp (EVar "parameterSlot") (EVar "dom")) (EVar "built")) (EVar "expected"))) (arm (PTuple (PCon "Some" (PTuple (PVar "loc") (PVar "pats") (PVar "body"))) PWild) () (EBlock (DoLet false false (PVar "want") (EApp (EApp (EApp (EVar "returningAtSlots") (EVar "built")) (EVar "expected")) (EVar "dom"))) (DoLet false false (PVar "xt") (EApp (EApp (EApp (EApp (EVar "inferLamChecked") (EApp (EApp (EVar "envAtIfSome") (EVar "loc")) (EVar "env"))) (EApp (EVar "Some") (EVar "want"))) (EVar "pats")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "inferApp") (EVar "env")) (EApp (EApp (EVar "EApp") (EVar "appSoFar")) (EVar "x"))) (EVar "ft")) (EVar "xt"))))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "slot"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferCall") (EVar "env")) (EVar "later")) (EVar "appSoFar")) (EVar "x")) (EVar "ft")) (EApp (EApp (EApp (EVar "inferPart") (EApp (EApp (EApp (EVar "argumentEnv") (EVar "env")) (EVar "appSoFar")) (EVar "x"))) (EVar "x")) (EVar "slot")))) (arm (PTuple (PCon "None") (PCon "None")) () (EBlock (DoLet false false (PVar "declared") (EMatch (EVar "built") (arm (PCon "Some" (PVar "res")) () (EApp (EApp (EApp (EVar "atSlots") (EVar "res")) (EVar "expected")) (EVar "dom"))) (arm (PCon "None") () (EVar "dom")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferCall") (EVar "env")) (EVar "later")) (EVar "appSoFar")) (EVar "x")) (EVar "ft")) (EApp (EApp (EApp (EApp (EVar "inferArgumentAt") (EApp (EApp (EApp (EVar "argumentEnv") (EVar "env")) (EVar "appSoFar")) (EVar "x"))) (EApp (EApp (EVar "calleeName") (EVar "env")) (EVar "appSoFar"))) (EVar "x")) (EVar "declared")))))))) (DoExpr (EApp (EApp (EVar "settleFieldReads") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "False"))) (DoExpr (EVar "res"))))
(DTypeSig false "pipedArgument" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "pipedArgument" ((PVar "env") (PVar "x") (PVar "ft") (PVar "expected")) (EMatch (EApp (EVar "normalize") (EVar "ft")) (arm (PCon "TFun" (PVar "dom") PWild (PVar "res")) ((GBool (EApp (EApp (EVar "meetsBuilt") (EVar "res")) (EVar "expected")))) (EMatch (EApp (EApp (EApp (EVar "parameterSlot") (EVar "dom")) (EApp (EVar "Some") (EVar "res"))) (EVar "expected")) (arm (PCon "Some" (PVar "slot")) () (EApp (EApp (EApp (EVar "inferPart") (EVar "env")) (EVar "x")) (EVar "slot"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "inferArgumentAt") (EVar "env")) (EVar "None")) (EVar "x")) (EApp (EApp (EApp (EVar "atSlots") (EVar "res")) (EVar "expected")) (EVar "dom")))))) (arm PWild () (EApp (EApp (EVar "infer") (EVar "env")) (EVar "x")))))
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
(DTypeSig false "inferResultFirst" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "inferResultFirst" ((PVar "env") (PVar "e") (PVar "expected")) (EIf (EBinOp "&&" (EApp (EVar "monoHasArrowInSlot") (EVar "expected")) (EApp (EApp (EVar "monoHasNonCovariantSlot") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "expected"))) (EMatch (EApp (EVar "appSpineExpr") (EVar "e")) (arm (PTuple (PVar "hd") (PVar "args")) () (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "args")) (EApp (EVar "not") (EApp (EVar "plainAppHead") (EVar "hd")))) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e")) (EApp (EApp (EApp (EApp (EVar "inferAppResultFirst") (EVar "env")) (EVar "hd")) (EVar "args")) (EVar "expected"))))) (EMatch (EApp (EVar "appSpineExpr") (EVar "e")) (arm (PTuple (PVar "hd") (PVar "args")) () (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "args")) (EApp (EVar "givesSlots") (EVar "expected"))) (EApp (EApp (EApp (EApp (EVar "inferBuiltAt") (EVar "env")) (EVar "hd")) (EVar "args")) (EVar "expected")) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e")))))))
(DTypeSig false "inferLamWhereValue" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferLamWhereValue" ((PVar "env") (PVar "pats") (PVar "body") (PVar "want")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "msg") (EApp (EApp (EApp (EVar "lambdaWhereValueMsg") (EApp (EVar "plainParameters") (EVar "pats"))) (EApp (EVar "listLen") (EVar "pats"))) (EApp (EApp (EVar "ppTypeHere") (EVar "mctx")) (EVar "want")))) (DoExpr (EMatch (EApp (EApp (EVar "callMeantHelp") (EVar "env")) (EVar "pats")) (arm (PCon "Some" (PVar "help")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TTypeMismatch")) (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "msg")) (EVar "help")) (EVar "None"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TTypeMismatch")) (EVar "msg"))))) (DoLet false false PWild (EApp (EApp (EApp (EVar "inferLam") (EVar "env")) (EVar "pats")) (EVar "body"))) (DoExpr (EVar "want"))))
(DTypeSig false "inferAppResultFirst" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferAppResultFirst" ((PVar "env") (PVar "hd") (PVar "args") (PVar "expected")) (EBlock (DoLet false false (PVar "posed") (EApp (EVar "goalsPosed") (EVar "env"))) (DoLet false false (PVar "ft") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "hd"))) (DoExpr (EMatch (EApp (EApp (EVar "resultAfterArrows") (EApp (EVar "listLen") (EVar "args"))) (EVar "ft")) (arm (PCon "Some" (PVar "res")) () (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoOrd") (EFieldAccess (EVar "env") "teDyn")) (EVar "SlotFirst")) (EVar "True")) (EVar "expected")) (EVar "res"))) (arm (PCon "None") () (ELit LUnit)))) (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EApp (EVar "inferAppArgsAgainst") (EVar "env")) (EVar "posed")) (EVar "hd")) (EVar "ft")) (EVar "args"))) (DoExpr (EApp (EApp (EVar "settleFieldReads") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "False"))) (DoExpr (EVar "res"))))
(DTypeSig false "inferAppArgsAgainst" (TyFun (TyCon "TcEnv") (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Mono")))))))
(DFunDef false "inferAppArgsAgainst" ((PVar "env") (PVar "posed") (PVar "hd") (PVar "headTy") (PVar "args")) (ELetGroup ((lgb "go" (clause (PWild (PVar "ft") (PList)) (EVar "ft")) (clause ((PVar "appSoFar") (PVar "ft") (PCons (PVar "x") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "settleElementSlot") (EVar "env")) (EVar "posed")) (EVar "appSoFar")) (EVar "ft"))) (DoLet false false (PVar "dom") (EApp (EApp (EVar "funDomain") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EVar "normalize") (EVar "ft")))) (DoLet false false (PVar "xt") (EApp (EApp (EApp (EVar "argumentAgainst") (EApp (EApp (EApp (EVar "argumentEnv") (EVar "env")) (EVar "appSoFar")) (EVar "x"))) (EVar "x")) (EVar "dom"))) (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferCall") (EVar "env")) (EVar "rest")) (EVar "appSoFar")) (EVar "x")) (EVar "ft")) (EVar "xt"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "EApp") (EVar "appSoFar")) (EVar "x"))) (EVar "res")) (EVar "rest"))))))) (EApp (EApp (EApp (EVar "go") (EVar "hd")) (EVar "headTy")) (EVar "args"))))
(DTypeSig false "goalsPosed" (TyFun (TyCon "TcEnv") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "goalsPosed" ((PVar "env")) (EBlock (DoLet false false (PVar "cells") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells")) (DoExpr (ETuple (EApp (EVar "wMark") (EFieldAccess (EVar "cells") "implObls")) (EApp (EVar "wMark") (EFieldAccess (EVar "cells") "obls"))))))
(DTypeSig false "settleElementSlot" (TyFun (TyCon "TcEnv") (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "settleElementSlot" ((PVar "env") (PTuple (PVar "implsPosed") (PVar "callsPosed")) (PVar "written") (PVar "ft")) (EIf (EApp (EVar "isElementWrite") (EVar "written")) (EMatch (EApp (EVar "normalize") (EVar "ft")) (arm (PCon "TFun" (PVar "element") PWild (PVar "container")) ((GBool (EApp (EVar "holdsIndex") (EVar "container")))) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false true (PVar "isOpenAt") (ELam ((PVar "goal")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "element")) (EApp (EVar "last") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "goal")))) (arm (PTuple (PCon "TVar" (PVar "slot")) (PCon "Some" (PVar "arg"))) () (EBinOp "==" (EApp (EVar "monoUnboundIds") (EVar "arg")) (EListLit (EApp (EVar "tyvarId") (EVar "slot"))))) (arm PWild () (EVar "False"))))) (DoExpr (EApp (EApp (EApp (EVar "determineKeeping") (EVar "mctx")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EApp (EVar "monoUnboundIds") (EVar "container")))) (EVar "omEmpty"))) (EApp (EApp (EMethodRef "filter") (EVar "isOpenAt")) (EBinOp "++" (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "implsPosed")) (EApp (EApp (EVar "callUOblsWindow") (EVar "mctx")) (EVar "callsPosed")))))))) (arm PWild () (ELit LUnit))) (EIf (EVar "otherwise") (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isElementWrite" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isElementWrite" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "isElementWrite") (EVar "e")))
(DFunDef false "isElementWrite" ((PCon "EApp" (PCon "EApp" (PVar "hd") PWild) PWild)) (EApp (EVar "isSetIndexMethod") (EVar "hd")))
(DFunDef false "isElementWrite" (PWild) (EVar "False"))
(DTypeSig false "argumentAgainst" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "argumentAgainst" ((PVar "env") (PVar "x") (PVar "dom")) (EMatch (EApp (EVar "lamUnderLoc") (EVar "x")) (arm (PCon "Some" (PTuple (PVar "loc") (PVar "pats") (PVar "body"))) () (EApp (EApp (EApp (EApp (EVar "inferLamChecked") (EApp (EApp (EVar "envAtIfSome") (EVar "loc")) (EVar "env"))) (EApp (EVar "Some") (EVar "dom"))) (EVar "pats")) (EVar "body"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "inferExpected") (EVar "env")) (EVar "x")) (EVar "dom")))))
(DTypeSig false "inferAppExpr" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Mono"))))))
(DFunDef false "inferAppExpr" ((PVar "env") (PVar "later") (PVar "f") (PVar "x")) (EMatch (EApp (EVar "lamUnderLoc") (EVar "x")) (arm (PCon "Some" (PTuple (PVar "loc") (PVar "pats") (PVar "body"))) () (EBlock (DoLet false false (PVar "ft") (EApp (EApp (EApp (EVar "inferWrittenHead") (EVar "env")) (EBinOp "::" (EVar "x") (EVar "later"))) (EVar "f"))) (DoLet false false (PVar "lamExpected") (EApp (EApp (EVar "funDomain") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EVar "normalize") (EVar "ft")))) (DoLet false false (PVar "xt") (EApp (EApp (EApp (EApp (EVar "inferLamChecked") (EApp (EApp (EVar "envAtIfSome") (EVar "loc")) (EVar "env"))) (EApp (EVar "Some") (EVar "lamExpected"))) (EVar "pats")) (EVar "body"))) (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EVar "inferApp") (EVar "env")) (EApp (EApp (EVar "EApp") (EVar "f")) (EVar "x"))) (EVar "ft")) (EVar "xt"))) (DoExpr (EApp (EApp (EVar "settleFieldReads") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "False"))) (DoExpr (EVar "res")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "ft") (EApp (EApp (EApp (EVar "inferWrittenHead") (EVar "env")) (EBinOp "::" (EVar "x") (EVar "later"))) (EVar "f"))) (DoLet false false (PVar "xt") (EApp (EApp (EApp (EApp (EVar "inferArgument") (EApp (EApp (EApp (EVar "argumentEnv") (EVar "env")) (EVar "f")) (EVar "x"))) (EVar "f")) (EVar "x")) (EVar "ft"))) (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferCall") (EVar "env")) (EVar "later")) (EVar "f")) (EVar "x")) (EVar "ft")) (EVar "xt"))) (DoExpr (EApp (EApp (EVar "settleFieldReads") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "False"))) (DoExpr (EVar "res"))))))
(DTypeSig false "inferWrittenHead" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyCon "Mono")))))
(DFunDef false "inferWrittenHead" ((PVar "env") (PVar "later") (PVar "f")) (EBlock (DoLet false false (PVar "posed") (EApp (EVar "goalsPosed") (EVar "env"))) (DoLet false false (PVar "ft") (EApp (EApp (EApp (EVar "inferHead") (EVar "env")) (EVar "later")) (EVar "f"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "settleElementSlot") (EVar "env")) (EVar "posed")) (EVar "f")) (EVar "ft"))) (DoExpr (EVar "ft"))))
(DTypeSig false "inferHead" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyCon "Mono")))))
(DFunDef false "inferHead" ((PVar "env") (PVar "later") (PCon "EApp" (PVar "f") (PVar "x"))) (EApp (EApp (EApp (EApp (EVar "inferAppExpr") (EVar "env")) (EVar "later")) (EVar "f")) (EVar "x")))
(DFunDef false "inferHead" ((PVar "env") PWild (PVar "f")) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "f")))
(DTypeSig false "inferLamChecked" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "Mono"))))))
(DFunDef false "inferLamChecked" ((PVar "env") (PVar "expected") (PVar "pats") (PVar "body")) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EApp (EVar "inferBindingChecked") (EVar "True")) (EVar "env")) (EVar "expected")) (EVar "pats")) (EVar "body"))))
(DTypeSig true "inferBindingChecked" (TyFun (TyCon "Bool") (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyTuple (TyCon "Mono") (TyCon "EffRow"))))))))
(DFunDef false "inferBindingChecked" ((PVar "judge") (PVar "outer") (PVar "expected") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "env") (EApp (EApp (EApp (EVar "inBodyOf") (EVar "pats")) (EVar "body")) (EVar "outer"))) (DoLet false false (PVar "lits") (EApp (EApp (EVar "takePatLits") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPats") (EVar "env")) (EVar "pats"))) (DoLet false false (PVar "arity") (EApp (EVar "listLen") (EVar "pats"))) (DoLet false false (PVar "params") (EMatch (EVar "expected") (arm (PCon "Some" (PVar "want")) () (EApp (EApp (EApp (EApp (EVar "bindParams") (EVar "env")) (EVar "pats")) (EApp (EVar "fst") (EVar "pr"))) (EApp (EApp (EVar "expectedParamTypes") (EVar "want")) (EVar "arity")))) (arm (PCon "None") () (EApp (EVar "fst") (EVar "pr"))))) (DoLet false false (PVar "scope") (EApp (EApp (EVar "openExistentialScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EApp (EVar "takeOpenedExistentials") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit)))) (DoExpr (EApp (EApp (EApp (EVar "settlePatLits") (EFieldAccess (EVar "env") "teDyn")) (EVar "None")) (EVar "lits"))) (DoExpr (EIf (EVar "judge") (EApp (EApp (EApp (EVar "checkBinderPats") (EVar "env")) (EVar "params")) (EVar "pats")) (ELit LUnit))) (DoLet false false (PTuple (PVar "bodyTy") (PVar "bodyEff")) (EApp (EApp (EApp (EVar "captureEffects") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "curEffect")) (EApp (EVar "joinCellOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph"))) (ELam (PWild) (EBlock (DoLet false false (PVar "bodyEnv") (EApp (EApp (EApp (EVar "extendPatVars") (EVar "env")) (EVar "pats")) (EApp (EVar "snd") (EVar "pr")))) (DoExpr (EMatch (EVar "expected") (arm (PCon "Some" (PVar "want")) () (EMatch (EApp (EApp (EVar "resultAfterArrows") (EVar "arity")) (EVar "want")) (arm (PCon "Some" (PVar "result")) () (EApp (EApp (EApp (EVar "inferChecked") (EVar "bodyEnv")) (EVar "body")) (EVar "result"))) (arm (PCon "None") () (EApp (EApp (EVar "infer") (EVar "bodyEnv")) (EVar "body"))))) (arm (PCon "None") () (EApp (EApp (EVar "infer") (EVar "bodyEnv")) (EVar "body"))))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "closeExistentialScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "scope")) (EVar "bodyTy")) (EApp (EVar "exprLoc") (EVar "body")))) (DoLet false false (PVar "force") (EIf (EApp (EVar "isEmptyL") (EVar "pats")) (EVar "bodyEff") (EVar "pureRow"))) (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "bodyArrows") (EVar "params")) (EVar "bodyEff")) (EVar "bodyTy"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordClauseFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "body")) (EVar "arity")) (EApp (EApp (EVar "optionOr") (EVar "own")) (EVar "expected")))) (DoExpr (ETuple (EVar "own") (EVar "force")))))
(DTypeSig false "inferChecked" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "inferChecked" ((PVar "env") (PVar "e") (PVar "expected")) (EApp (EApp (EApp (EApp (EVar "checkedInto") (EVar "env")) (EVar "e")) (EVar "expected")) (EApp (EApp (EApp (EVar "inferExpected") (EVar "env")) (EVar "e")) (EVar "expected"))))
(DTypeSig false "inferLam" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "Mono")))))
(DFunDef false "inferLam" ((PVar "env") (PVar "pats") (PVar "body")) (EApp (EApp (EApp (EApp (EVar "inferLamChecked") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprLoc") (EVar "body"))) (EVar "env"))) (EVar "None")) (EVar "pats")) (EVar "body")))
(DTypeSig false "inferLet" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Mono"))))))))
(DFunDef false "inferLet" ((PVar "env") (PVar "want") (PVar "isFun") (PVar "pat") (PVar "e1") (PVar "e2")) (EIf (EVar "isFun") (EMatch (EVar "pat") (arm (PCon "PVar" (PVar "x") (PVar "xloc") (PVar "bid")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferRecLet") (EVar "env")) (EVar "want")) (EVar "x")) (EApp (EVar "Some") (EVar "xloc"))) (EVar "bid")) (EVar "e1")) (EVar "e2"))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EVar "inferLetSimple") (EVar "env")) (EVar "want")) (EVar "pat")) (EVar "e1")) (EVar "e2")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "inferLetSimple") (EVar "env")) (EVar "want")) (EVar "pat")) (EVar "e1")) (EVar "e2")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "inferRecLet" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "BinderId") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Mono")))))))))
(DFunDef false "inferRecLet" ((PVar "outer") (PVar "want") (PVar "x") (PVar "xloc") (PVar "bid") (PVar "e1") (PVar "e2")) (EBlock (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EApp (EVar "blockRecLet") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "e1"))) (EVar "outer"))) (EVar "x")) (EVar "xloc")) (EVar "bid")) (EVar "e1"))) (DoExpr (EApp (EApp (EApp (EVar "inferTails") (EApp (EApp (EVar "envAt") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "outer") "teDyn") "dcModule") "mcLoc")) (EVar "env"))) (EVar "want")) (EVar "e2")))))
(DTypeSig false "inferRecursiveValue" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyTuple (TyCon "Mono") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "AuthResidual"))))))))
(DFunDef false "inferRecursiveValue" ((PVar "env") (PVar "name") (PVar "expr")) (EBlock (DoExpr (EApp (EApp (EVar "beginEffectSummaryScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "arity") (EApp (EVar "sourceBindingArity") (EVar "expr"))) (DoLet false false (PVar "owned") (EApp (EApp (EApp (EVar "newBindingSummary") (EVar "arity")) (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule"))) (EApp (EVar "freshEffectSummary") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")))) (DoLet false false (PVar "envSelf") (EApp (EApp (EApp (EVar "extendLocalVar") (EVar "env")) (EVar "name")) (EApp (EVar "monoScheme") (EFieldAccess (EVar "owned") "bsRecursiveValue")))) (DoLet false false (PTuple (PVar "actual") (PVar "immediate")) (EApp (EApp (EApp (EVar "captureEffects") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "curEffect")) (EApp (EVar "joinCellOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph"))) (ELam (PWild) (EApp (EApp (EVar "infer") (EVar "envSelf")) (EVar "expr"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "unifySourceDomains") (EFieldAccess (EVar "env") "teDyn")) (EListLit)) (EVar "arity")) (EFieldAccess (EVar "owned") "bsValue")) (EVar "actual"))) (DoExpr (EApp (EApp (EApp (EVar "publishProducedResults") (EFieldAccess (EVar "env") "teDyn")) (EVar "owned")) (EListLit (ETuple (EApp (EVar "exprLoc") (EVar "expr")) (EVar "actual"))))) (DoExpr (EApp (EApp (EApp (EVar "recordEffectBody") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EVar "owned") "bsBody")) (EIf (EBinOp "==" (EVar "arity") (ELit (LInt 0))) (EVar "immediate") (EApp (EApp (EVar "bodyRowAt") (EVar "arity")) (EVar "actual"))))) (DoExpr (EApp (EApp (EVar "checkRecursiveValue") (EFieldAccess (EVar "env") "teDyn")) (EVar "owned"))) (DoLet false false (PVar "residuals") (EApp (EApp (EApp (EVar "finishValueEffectsKeeping") (EFieldAccess (EVar "env") "teDyn")) (EVar "NumBoundaryOwnedMember")) (EListLit (ETuple (EVar "True") (EFieldAccess (EVar "owned") "bsValue"))))) (DoExpr (EApp (EApp (EApp (EVar "performEffect") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "curEffect")) (EVar "immediate"))) (DoExpr (ETuple (EFieldAccess (EVar "owned") "bsValue") (EVar "residuals")))))
(DTypeSig false "inferLetSimple" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Mono")))))))
(DFunDef false "inferLetSimple" ((PVar "outer") (PVar "want") (PVar "pat") (PVar "e1") (PVar "e2")) (EBlock (DoLet false false (PVar "env") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "e1"))) (EVar "outer"))) (DoLet false false (PVar "bodyEnv") (EMatch (EVar "pat") (arm (PCon "PVar" (PVar "x") (PVar "xloc") (PVar "bid")) () (EApp (EApp (EApp (EApp (EApp (EVar "inferLetVar") (EVar "env")) (EVar "x")) (EVar "xloc")) (EVar "bid")) (EVar "e1"))) (arm PWild () (EApp (EApp (EApp (EVar "inferLetPattern") (EVar "env")) (EVar "pat")) (EVar "e1"))))) (DoExpr (EApp (EApp (EApp (EVar "inferTails") (EApp (EApp (EVar "envAt") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "outer") "teDyn") "dcModule") "mcLoc")) (EVar "bodyEnv"))) (EVar "want")) (EVar "e2")))))
(DTypeSig false "inferLetPattern" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "TcEnv")))))
(DFunDef false "inferLetPattern" ((PVar "env") (PVar "pat") (PVar "e")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoExpr (EApp (EApp (EVar "enterLevel") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "beginEffectSummaryScope") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PTuple (PVar "t") PWild) (EApp (EApp (EVar "inferEvaluated") (EVar "env")) (EVar "e"))) (DoLet false false PWild (EApp (EApp (EApp (EVar "finishValueEffectsKeeping") (EFieldAccess (EVar "env") "teDyn")) (EVar "NumBoundaryOwnedMember")) (EListLit (ETuple (EVar "False") (EVar "t"))))) (DoExpr (EApp (EApp (EVar "exitLevel") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "bindLetPattern") (EVar "env")) (EVar "pat")) (EVar "t")))))
(DTypeSig false "inferIf" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Mono")))))))
(DFunDef false "inferIf" ((PVar "env") (PVar "want") (PVar "c") (PVar "t") (PVar "e")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EApp (EApp (EVar "dynAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "c"))) (EFieldAccess (EVar "env") "teDyn"))) (EApp (EApp (EVar "infer") (EVar "env")) (EVar "c"))) (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))) (DoLet false false (PVar "tt") (EApp (EApp (EApp (EVar "inferTails") (EVar "env")) (EVar "want")) (EVar "t"))) (DoLet false false (PVar "ee") (EApp (EApp (EApp (EVar "inferTails") (EVar "env")) (EVar "want")) (EVar "e"))) (DoLet false false (PVar "context") (EIf (EApp (EVar "isOmittedElse") (EVar "e")) (EVar "JoinElselessIf") (EVar "JoinIf"))) (DoLet false false (PVar "joined") (EApp (EApp (EApp (EApp (EVar "joinDeclared") (EFieldAccess (EVar "env") "teDyn")) (EVar "context")) (EVar "want")) (EListLit (ETuple (EApp (EVar "valueSpanLoc") (EVar "t")) (EVar "tt")) (ETuple (EApp (EVar "valueSpanLoc") (EVar "e")) (EVar "ee"))))) (DoExpr (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EListLit (ETuple (EVar "t") (EVar "tt")) (ETuple (EVar "e") (EVar "ee")))) (EVar "joined"))) (DoExpr (EVar "joined"))))
(DTypeSig false "publishProducedResults" (TyFun (TyCon "DynCtx") (TyFun (TyCon "BindingSummary") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono"))) (TyCon "Unit")))))
(DFunDef false "publishProducedResults" ((PVar "dyn") (PVar "owned") (PVar "values")) (EBlock (DoLet false false (PVar "results") (EApp (EApp (EMethodRef "map") (EApp (EVar "clauseResult") (EFieldAccess (EVar "owned") "bsArity"))) (EVar "values"))) (DoLet false false (PVar "produced") (EApp (EApp (EVar "optionOrFresh") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EApp (EVar "joinProducedEnvelope") (EApp (EApp (EApp (EVar "valueJoinOps") (EVar "dyn")) (EVar "JoinClause")) (ELam (PWild) (EApp (EVar "collectProducedSummary") (EFieldAccess (EVar "dyn") "dcModule"))))) (EVar "results")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "loc") (PVar "lower"))) (EApp (EApp (EApp (EApp (EVar "recordFileValueFlow") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "loc")) (EVar "produced")) (EVar "lower")))) (EVar "results"))) (DoExpr (EMatch (EApp (EApp (EVar "resultAfterArrows") (EFieldAccess (EVar "owned") "bsArity")) (EFieldAccess (EVar "owned") "bsValue")) (arm (PCon "Some" (PVar "expected")) () (EApp (EApp (EApp (EVar "bindFrom") (EVar "dyn")) (EVar "expected")) (EVar "produced"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "binding source arity differs from its allocated shape"))))))))
(DTypeSig false "clauseResult" (TyFun (TyCon "Int") (TyFun (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono")) (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono")))))
(DFunDef false "clauseResult" ((PVar "arity") (PTuple (PVar "loc") (PVar "value"))) (EMatch (EApp (EApp (EVar "resultAfterArrows") (EVar "arity")) (EVar "value")) (arm (PCon "Some" (PVar "result")) () (ETuple (EVar "loc") (EVar "result"))) (arm (PCon "None") () (ETuple (EVar "loc") (EVar "value")))))
(DTypeSig false "inferProduced" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono"))))))
(DFunDef false "inferProduced" ((PVar "_env") (PList)) (EListLit))
(DFunDef false "inferProduced" ((PVar "env") (PCons (PVar "e") (PVar "es"))) (EBlock (DoLet false false (PVar "value") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))) (DoExpr (EBinOp "::" (ETuple (EApp (EVar "valueSpanLoc") (EVar "e")) (EVar "value")) (EApp (EApp (EVar "inferProduced") (EVar "env")) (EVar "es"))))))
(DTypeSig false "inferEach" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "inferEach" ((PVar "_env") (PList)) (EListLit))
(DFunDef false "inferEach" ((PVar "env") (PCons (PVar "e") (PVar "es"))) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))) (DoExpr (EBinOp "::" (EVar "t") (EApp (EApp (EVar "inferEach") (EVar "env")) (EVar "es"))))))
(DTypeSig false "inferTuple" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Mono"))))
(DFunDef false "inferTuple" ((PVar "env") (PVar "es")) (EBlock (DoLet false false (PVar "members") (EApp (EApp (EVar "zipL") (EVar "es")) (EApp (EApp (EVar "inferEach") (EVar "env")) (EVar "es")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "member")) (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EListLit (EVar "member"))) (EApp (EVar "snd") (EVar "member"))))) (EVar "members"))) (DoExpr (EApp (EVar "tupleMono") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "members"))))))
(DTypeSig false "inferListLit" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Mono"))))
(DFunDef false "inferListLit" ((PVar "env") (PVar "es")) (EBlock (DoLet false false (PVar "produced") (EApp (EApp (EVar "inferProduced") (EVar "env")) (EVar "es"))) (DoLet false false (PVar "elem") (EApp (EApp (EApp (EVar "joinValueTypes") (EFieldAccess (EVar "env") "teDyn")) (EVar "JoinList")) (EVar "produced"))) (DoExpr (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EApp (EApp (EVar "zipL") (EVar "es")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "produced")))) (EDictApp "elem"))) (DoExpr (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "List")))) (EDictApp "elem")))))
(DTypeSig false "inferAnnot" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Ty") (TyCon "Mono")))))
(DFunDef false "inferAnnot" ((PVar "env") (PVar "e") (PVar "ty")) (EIf (EApp (EVar "isEmptyL") (EApp (EVar "tyVarNames") (EVar "ty"))) (EBlock (DoExpr (EApp (EApp (EVar "checkAnnotationRow") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "ty"))) (DoLet false false (PVar "annot") (EFieldAccess (EApp (EApp (EVar "astTypeFreshTbl") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "ty")) "ctMono")) (DoExpr (EApp (EApp (EApp (EVar "inferAscribed") (EVar "env")) (EVar "e")) (EVar "annot"))) (DoExpr (EVar "annot"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "inferAnnotOverVars") (EVar "env")) (EVar "e")) (EVar "ty")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "inferAscribed" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "inferAscribed" ((PVar "env") (PVar "e") (PVar "annot")) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EApp (EVar "inferExpected") (EVar "env")) (EVar "e")) (EVar "annot"))) (DoLet false false (PVar "apart") (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcDo" (EVar "None")))))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "argumentIntoOrd") (EVar "ValueFirst")) (EVar "apart")) (EApp (EVar "Some") (EVar "e"))) (EVar "annot")) (EVar "t")))))
(DTypeSig false "inferAnnotOverVars" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Ty") (TyCon "Mono")))))
(DFunDef false "inferAnnotOverVars" ((PVar "env") (PVar "e") (PVar "ty")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "oblN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls"))) (DoLet false false (PVar "callN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls"))) (DoLet false false (PVar "lits0") (EApp (EVar "listLen") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "patLitDeferred") "value"))) (DoExpr (EApp (EApp (EVar "enterLevel") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "checkAnnotationRow") (EVar "mctx")) (EVar "ty"))) (DoLet false false (PRec "ConvertedTy" ((rf "ctMono" (PVar "annot")) (rf "ctVars" (PVar "written")) (rf "ctSigVars" (PVar "sigVars"))) false) (EApp (EApp (EVar "astTypeFreshTbl") (EVar "mctx")) (EVar "ty"))) (DoLet false false (PVar "given") (EApp (EApp (EApp (EApp (EVar "writtenPredicates") (EVar "mctx")) (EVar "ty")) (EVar "written")) (EVar "sigVars"))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EVar "openAnnotationScope") (EVar "mctx")) (EVar "annot")) (EVar "given"))) (DoExpr (EApp (EApp (EApp (EVar "inferAscribed") (EVar "env")) (EVar "e")) (EVar "annot"))) (DoExpr (EApp (EApp (EVar "settlePendingJoins") (EFieldAccess (EVar "env") "teDyn")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value"))) (DoExpr (EApp (EApp (EVar "settleFieldReads") (EVar "mctx")) (EVar "False"))) (DoLet false false (PVar "own") (EApp (EApp (EVar "filterList") (EBinOp ">>" (EVar "snd") (EApp (EVar "standsAtLevel") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")))) (EVar "written"))) (DoExpr (EApp (EApp (EApp (EVar "settlePatLitsSince") (EFieldAccess (EVar "env") "teDyn")) (EVar "lits0")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "own")))) (DoExpr (EApp (EApp (EApp (EVar "checkAnnotTooGeneral") (EVar "mctx")) (EVar "ty")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "written")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "checkAnnotatedGoals") (EVar "env")) (ETuple (EVar "ty") (EVar "own") (EVar "given"))) (EVar "scope")) (EVar "oblN0")) (EVar "callN0"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "given")) (EApp (EApp (EVar "closeScope") (EVar "mctx")) (ELit LUnit)) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "exitLevel") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "annot"))) (DoExpr (EVar "annot"))))
(DTypeSig false "inferHeadAnnot" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Ty") (TyCon "Mono")))))
(DFunDef false "inferHeadAnnot" ((PVar "env") (PVar "e") (PVar "ty")) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "e"))) (DoLet false false (PVar "annot") (EApp (EApp (EVar "headAnnotTy") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "ty"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EVar "t")) (EVar "annot"))) (DoExpr (EVar "t"))))
(DTypeSig false "inferPinnedAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferPinnedAt" ((PVar "env") (PVar "e") (PVar "ty") (PVar "expected")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "annot") (EApp (EApp (EVar "headAnnotTy") (EVar "mctx")) (EVar "ty"))) (DoExpr (EMatch (EApp (EVar "appSpineExpr") (EVar "e")) (arm (PTuple (PVar "hd") (PList (PVar "x"))) ((GBool (EApp (EApp (EApp (EVar "builtAt") (EVar "env")) (EVar "annot")) (EVar "expected")))) (EBlock (DoLet false false (PVar "oblN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls"))) (DoLet false false (PVar "callN0") (EApp (EVar "wMark") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls"))) (DoLet false false (PVar "ft") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "hd"))) (DoExpr (EMatch (EApp (EApp (EVar "resultAfterArrows") (ELit (LInt 1))) (EVar "ft")) (arm (PCon "Some" (PVar "res")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EVar "res")) (EVar "annot"))) (DoExpr (EApp (EApp (EApp (EVar "determineKeeping") (EVar "mctx")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EApp (EVar "monoUnboundIds") (EVar "annot")))) (EVar "omEmpty"))) (EBinOp "++" (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "oblN0")) (EApp (EApp (EVar "callUOblsWindow") (EVar "mctx")) (EVar "callN0"))))))) (arm (PCon "None") () (ELit LUnit)))) (DoLet false false (PVar "dom") (EApp (EApp (EVar "funDomain") (EVar "mctx")) (EApp (EVar "normalize") (EVar "ft")))) (DoLet false false (PVar "t") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferCall") (EVar "env")) (EListLit)) (EVar "hd")) (EVar "x")) (EVar "ft")) (EApp (EApp (EApp (EApp (EVar "inferArgumentAt") (EApp (EApp (EApp (EVar "argumentEnv") (EVar "env")) (EVar "hd")) (EVar "x"))) (EApp (EApp (EVar "calleeName") (EVar "env")) (EVar "hd"))) (EVar "x")) (EVar "dom")))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EVar "t")) (EVar "annot"))) (DoExpr (EVar "t")))) (arm PWild () (EApp (EApp (EApp (EVar "inferHeadAnnot") (EVar "env")) (EVar "e")) (EVar "ty")))))))
(DTypeSig false "inferMatch" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Mono"))))))
(DFunDef false "inferMatch" ((PVar "env") (PVar "want") (PVar "scrut") (PVar "arms")) (EBlock (DoLet false false (PVar "scrutTy") (EApp (EApp (EVar "infer") (EVar "env")) (EVar "scrut"))) (DoLet false false (PVar "values") (EApp (EApp (EApp (EApp (EApp (EVar "inferArms") (EVar "env")) (EVar "want")) (EVar "scrut")) (EVar "scrutTy")) (EVar "arms"))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EApp (EVar "joinDeclared") (EFieldAccess (EVar "env") "teDyn")) (EVar "JoinMatch")) (EVar "want")) (EVar "values"))) (DoExpr (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EApp (EApp (EVar "zipL") (EApp (EApp (EMethodRef "map") (ELam ((PCon "Arm" PWild PWild (PVar "body"))) (EVar "body"))) (EVar "arms"))) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "values")))) (EVar "result"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "scheduleMatchChecks") (EVar "env")) (EVar "scrutTy")) (EApp (EVar "MatchArms") (EVar "arms"))) (EApp (EApp (EVar "matchWarningLoc") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcLoc")) (EVar "arms")))) (DoExpr (EVar "result"))))
(DTypeSig false "inferArms" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono")))))))))
(DFunDef false "inferArms" ((PVar "env") (PVar "want") (PVar "scrut") (PVar "scrutTy") (PVar "arms")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "Arm" (PVar "pat") (PVar "gs") (PVar "body")) (PVar "rest"))) (EBlock (DoLet false false (PVar "value") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inferArm") (EVar "env")) (EVar "want")) (EVar "scrut")) (EVar "scrutTy")) (EVar "pat")) (EVar "gs")) (EVar "body"))) (DoExpr (EBinOp "::" (ETuple (EApp (EVar "valueSpanLoc") (EVar "body")) (EVar "value")) (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "arms"))))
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
(DFunDef false "processLetGroup" ((PVar "env") (PVar "binds")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoExpr (EApp (EApp (EVar "enterLevel") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "beginEffectSummaryScope") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "marks") (EApp (EVar "goalMarks") (EVar "mctx"))) (DoLet false false (PVar "summaries") (EApp (EApp (EMethodRef "map") (EApp (EVar "localBindingSummary") (EVar "mctx"))) (EVar "binds"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "entry")) (EApp (EApp (EVar "recordLetBindType") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "entry")))) (EApp (EApp (EVar "zipL") (EVar "binds")) (EVar "summaries")))) (DoLet false false (PVar "placeholders") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (ETuple (EApp (EVar "fst") (EVar "p")) (EApp (EVar "monoScheme") (EFieldAccess (EApp (EVar "snd") (EVar "p")) "bsValue"))))) (EVar "summaries"))) (DoLet false false (PVar "recursive") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (ETuple (EApp (EVar "fst") (EVar "p")) (EApp (EVar "monoScheme") (EFieldAccess (EApp (EVar "snd") (EVar "p")) "bsRecursiveValue"))))) (EVar "summaries"))) (DoLet false false (PVar "env2") (EApp (EApp (EVar "extendLocalVars") (EVar "env")) (EVar "recursive"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "bind")) (EApp (EApp (EVar "forgetLocalAbs") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EVar "letBindName") (EVar "bind"))))) (EVar "binds"))) (DoLet false false (PVar "inferred") (EApp (EApp (EVar "inferLetBinds") (EVar "env2")) (EApp (EApp (EVar "zipL") (EVar "binds")) (EVar "summaries")))) (DoLet false false (PVar "lscopes") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "inferred"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "entry")) (EApp (EApp (EVar "checkRecursiveValue") (EFieldAccess (EVar "env") "teDyn")) (EApp (EVar "snd") (EVar "entry"))))) (EVar "summaries"))) (DoLet false false (PVar "residuals") (EApp (EApp (EApp (EVar "finishValueEffectsKeeping") (EFieldAccess (EVar "env") "teDyn")) (EVar "NumBoundaryOwnedGroup")) (EApp (EApp (EMethodRef "map") (EApp (EVar "letBindGeneralizes") (EVar "env"))) (EApp (EApp (EVar "zipL") (EVar "binds")) (EVar "summaries"))))) (DoLet false false (PVar "kept") (EApp (EApp (EApp (EVar "heldGroup") (EVar "env")) (EApp (EApp (EVar "zipL") (EVar "binds")) (EVar "summaries"))) (EVar "residuals"))) (DoExpr (EApp (EApp (EVar "exitLevel") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "genv") (EApp (EApp (EApp (EApp (EApp (EVar "generalizeGroup") (EVar "env")) (EVar "marks")) (EVar "kept")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "inferred"))) (EApp (EApp (EVar "zipL") (EVar "binds")) (EVar "placeholders")))) (DoLet false false (PVar "addedObls") (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EFieldAccess (EVar "marks") "gmObls"))) (DoLet false false (PVar "callOblsDelta") (EApp (EApp (EVar "liveCallObls") (EVar "mctx")) (EFieldAccess (EVar "marks") "gmCalls"))) (DoLet false false (PVar "schemes") (EApp (EApp (EVar "groupSchemesOf") (EVar "genv")) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EVar "refuseUnanswerable") (EVar "mctx")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "schemes"))) (EApp (EApp (EVar "liveGoalsSince") (EVar "mctx")) (EVar "marks")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "p")) (EApp (EApp (EVar "declareQuantified") (EVar "mctx")) (EApp (EVar "snd") (EVar "p"))))) (EVar "schemes"))) (DoLet false false (PVar "contextOver") (EApp (EVar "oncePerVars") (EApp (EApp (EApp (EVar "inferredContext") (EVar "mctx")) (EVar "callOblsDelta")) (EVar "addedObls")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PCon "LetBind" (PVar "name") PWild (PVar "loc") PWild) (PTuple PWild (PVar "member")))) (EMatch (EApp (EApp (EVar "lookupVar") (EVar "genv")) (EVar "name")) (arm (PCon "Some" (PVar "sch")) () (EBlock (DoLet false false (PVar "context") (EApp (EApp (EApp (EApp (EVar "registerLocalContext") (EVar "mctx")) (EVar "name")) (EVar "sch")) (EVar "contextOver"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "refuseOpenedContext") (EVar "mctx")) (EVar "callOblsDelta")) (EVar "addedObls")) (EVar "context"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "recordHoverBinder") (EVar "mctx")) (EVar "name")) (EApp (EVar "Some") (EVar "loc"))) (EApp (EVar "schemeMono") (EVar "member"))) (EVar "context"))))) (arm (PCon "None") () (ELit LUnit))))) (EApp (EApp (EVar "zipL") (EVar "binds")) (EVar "placeholders")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerLocalGroupAbs") (EVar "genv")) (EFieldAccess (EVar "marks") "gmObls")) (EFieldAccess (EVar "marks") "gmCalls")) (EApp (EApp (EVar "zipL") (EVar "binds")) (EVar "lscopes")))) (DoExpr (EVar "genv"))))
(DTypeSig false "inferLetBinds" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "LetBind") (TyTuple (TyCon "String") (TyCon "BindingSummary")))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "ScopeId")) (TyCon "EffRow"))))))
(DFunDef false "inferLetBinds" ((PVar "_env") (PList)) (EListLit))
(DFunDef false "inferLetBinds" ((PVar "env") (PCons (PTuple (PCon "LetBind" (PVar "name") (PVar "clauses") PWild PWild) (PTuple PWild (PVar "owned"))) (PVar "rest"))) (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EMethodRef "map") (EVar "funClausePair")) (EVar "clauses"))) (DoLet false false (PVar "lscope") (EIf (EApp (EVar "isLocalAbsName") (EVar "name")) (EApp (EVar "Some") (EApp (EApp (EVar "openLocalScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name"))) (EVar "None"))) (DoLet false false (PVar "body") (EApp (EApp (EApp (EApp (EVar "inferMemberRow") (EVar "env")) (EVar "None")) (EVar "owned")) (EVar "pairs"))) (DoExpr (EApp (EApp (EVar "closeLocalScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "lscope"))) (DoLet false false (PVar "evaluated") (EMatch (EVar "pairs") (arm (PList (PTuple (PList) PWild)) () (EVar "body")) (arm PWild () (EVar "pureRow")))) (DoExpr (EMatch (EVar "pairs") (arm (PList (PTuple (PList) PWild)) () (EApp (EApp (EApp (EVar "performEffect") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "curEffect")) (EFieldAccess (EVar "owned") "bsForce"))) (arm PWild () (ELit LUnit)))) (DoExpr (EBinOp "::" (ETuple (EVar "lscope") (EVar "evaluated")) (EApp (EApp (EVar "inferLetBinds") (EVar "env")) (EVar "rest"))))))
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
(DFunDef false "inferClauseEff" ((PVar "outer") (PVar "peel") (PTuple (PVar "written") (PVar "body"))) (EBlock (DoLet false false (PVar "pats") (EApp (EApp (EApp (EVar "curriedParams") (EVar "outer")) (EVar "peel")) (EVar "written"))) (DoLet false false (PVar "env") (EApp (EApp (EApp (EVar "inBodyOf") (EVar "pats")) (EVar "body")) (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprSpanLoc") (EVar "body"))) (EVar "outer")))) (DoLet false false (PVar "lits") (EApp (EApp (EVar "takePatLits") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPats") (EVar "env")) (EVar "pats"))) (DoLet false false (PVar "params") (EApp (EApp (EApp (EApp (EVar "peelOntoParams") (EVar "env")) (EVar "peel")) (EApp (EVar "fst") (EVar "pr"))) (EVar "pats"))) (DoLet false false (PVar "scope") (EApp (EApp (EVar "openExistentialScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EApp (EVar "takeOpenedExistentials") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit)))) (DoExpr (EApp (EApp (EApp (EVar "settlePatLits") (EFieldAccess (EVar "env") "teDyn")) (EVar "None")) (EVar "lits"))) (DoLet false false (PTuple (PVar "bodyTy") (PVar "bodyEff")) (EApp (EApp (EApp (EVar "captureEffects") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "curEffect")) (EApp (EVar "joinCellOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph"))) (ELam (PWild) (EMatch (EVar "peel") (arm (PCon "Some" (PVar "src")) () (EMatch (EApp (EApp (EVar "resultAfterArrows") (EApp (EVar "listLen") (EVar "pats"))) (EVar "src")) (arm (PCon "Some" (PVar "expected")) () (EBlock (DoLet false false (PVar "bodyEnv") (EApp (EApp (EApp (EVar "extendPatVars") (EVar "env")) (EVar "pats")) (EApp (EVar "snd") (EVar "pr")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "returnedInto") (EVar "bodyEnv")) (EVar "body")) (EVar "expected")) (EApp (EApp (EApp (EVar "inferExpected") (EVar "bodyEnv")) (EVar "body")) (EVar "expected")))))) (arm (PCon "None") () (EApp (EApp (EVar "infer") (EApp (EApp (EApp (EVar "extendPatVars") (EVar "env")) (EVar "pats")) (EApp (EVar "snd") (EVar "pr")))) (EVar "body"))))) (arm (PCon "None") () (EApp (EApp (EVar "infer") (EApp (EApp (EApp (EVar "extendPatVars") (EVar "env")) (EVar "pats")) (EApp (EVar "snd") (EVar "pr")))) (EVar "body"))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "closeExistentialScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "scope")) (EVar "bodyTy")) (EApp (EVar "exprLoc") (EVar "body")))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "bodyArrows") (EVar "params")) (EVar "bodyEff")) (EVar "bodyTy")) (EVar "bodyEff")))))
(DTypeSig false "curriedParams" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyCon "Pat"))))))
(DFunDef false "curriedParams" ((PVar "env") (PCon "Some" (PVar "src")) (PAs "written" (PList (PVar "only")))) (EMatch (EApp (EVar "stripLocP") (EVar "only")) (arm (PCon "PTuple" (PVar "ps")) () (EBlock (DoLet false false (PVar "count") (EApp (EVar "listLen") (EVar "ps"))) (DoLet false false (PVar "domains") (EApp (EApp (EVar "peelArrows") (EDictApp "count")) (EVar "src"))) (DoExpr (EMatch (EApp (EApp (EMethodRef "map") (EVar "headTyconNameMono")) (EVar "domains")) (arm (PCons (PCon "Some" (PVar "first")) PWild) ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EVar "listLen") (EVar "domains")) (EDictApp "count")) (EBinOp "/=" (EVar "first") (EApp (EVar "tupleHeadTagTc") (EDictApp "count")))))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "TTypeMismatch")) (EApp (EVar "patLoc") (EVar "only"))) (EBinOp "++" (EBinOp "++" (ELit (LString "this definition takes one tuple, and its signature takes ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EDictApp "count")))) (ELit (LString " parameters one after another")))) (ELit (LString "write the parameters with spaces between them and no parentheses, as in `f x y = ...`"))) (EVar "None"))) (DoExpr (EVar "ps")))) (arm PWild () (EVar "written")))))) (arm PWild () (EVar "written"))))
(DFunDef false "curriedParams" (PWild PWild (PVar "written")) (EVar "written"))
(DTypeSig false "peelOntoParams" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "peelOntoParams" ((PVar "_env") (PCon "None") (PVar "patTypes") PWild) (EVar "patTypes"))
(DFunDef false "peelOntoParams" ((PVar "_env") (PCon "Some" PWild) (PVar "patTypes") (PList)) (EVar "patTypes"))
(DFunDef false "peelOntoParams" ((PVar "env") (PCon "Some" (PVar "src")) (PVar "patTypes") (PVar "pats")) (EApp (EApp (EApp (EApp (EVar "bindParams") (EVar "env")) (EVar "pats")) (EVar "patTypes")) (EApp (EApp (EVar "peelArrows") (EApp (EVar "listLen") (EVar "pats"))) (EVar "src"))))
